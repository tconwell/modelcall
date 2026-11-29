"""Entity resolution: blocking, identifier rules, model matches as proposals, golden records, splits and undo."""

import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


@pytest.fixture
def matcher(engine):
    from modelcall.matcher import Matcher

    return Matcher(engine, name="test-matcher")


@pytest.fixture
def suppliers(db, add_model):
    schema = f"mdm_{uuid.uuid4().hex[:8]}"
    db.execute(f"""CREATE SCHEMA {schema};
        CREATE TABLE {schema}.vendors (vendor_id int PRIMARY KEY, name text, tax_id text, country text,
                                       address text, updated_at timestamptz);
        CREATE TABLE {schema}.accounts (id text PRIMARY KEY, company text, vat text, country text, address text,
                                        modified timestamptz);
        INSERT INTO {schema}.vendors VALUES
          (1, 'Acme GmbH', 'DE123', 'DE', 'Hauptstr. 1, Berlin', '2026-01-01'),
          (2, 'Globex Corporation', NULL, 'US', '1 Main St', '2026-01-01'),
          (3, 'Initech', 'US999', 'US', NULL, '2026-01-01');
        INSERT INTO {schema}.accounts VALUES
          ('a', 'ACME G.m.b.H.', 'DE123', 'DE', 'Hauptstrasse 1, 10115 Berlin', '2026-03-01'),
          ('b', 'Globex Corp', NULL, 'US', NULL, '2026-02-01'),
          ('c', 'Initech LLC', 'US111', 'US', NULL, '2026-02-01')""")
    db.execute("SELECT mod.set_policy(%s, 'allow')", (schema,))
    model = add_model(f"mm_{schema}", {"responses": {
        "Globex": {"decision": "match", "fields": ["name", "country"], "reason": "same company, abbreviated"}}})
    name = schema
    db.execute("SELECT mod.create_entity_domain(%s, %s, ARRAY['name', 'tax_id', 'country'], ARRAY['tax_id'], %s, %s)",
               (name, Jsonb({f"{schema}.vendors": {"key": "vendor_id", "order_by": "updated_at"},
                             f"{schema}.accounts": {"key": "id", "order_by": "modified",
                                                    "columns": {"name": "company", "tax_id": "vat"}}}),
                Jsonb({"name": "most_recent", "address": {"prefer": [f"{schema}.vendors"]}}), model))
    return name


async def test_identifiers_decide_and_the_model_proposes(db, matcher, suppliers):
    name = suppliers
    db.execute("SELECT mod.match(%s)", (name,))
    assert await matcher.drain() == 1
    state, records, linked, proposed = db.execute(
        "SELECT state, records, linked, proposed FROM mod.match_runs WHERE domain = %s", (name,)).fetchone()
    assert (state, records, linked, proposed) == ("done", 6, 1, 1)
    # Same tax id: one entity at once. Different tax ids: never merged, never asked.
    acme = one(db, "SELECT count(DISTINCT entity_id) FROM mod.entity_links WHERE domain = %s "
                   "AND source_key IN ('1', 'a')", name)
    assert acme == 1
    initech = db.execute("SELECT decision, method FROM mod.match_pairs WHERE domain = %s AND reason LIKE 'different%%'",
                         (name,)).fetchone()
    assert initech == ("different", "identifier")
    [cand] = db.execute("SELECT proposal_id, a, b, fields FROM mod.match_candidates(%s)", (name,)).fetchall()
    assert {cand[1].split(":")[1], cand[2].split(":")[1]} == {"2", "b"} and cand[3] == ["name", "country"]
    assert one(db, "SELECT entities FROM mod.entity_status WHERE domain = %s", name) == 5


async def test_reviewed_matches_merge_and_golden_records_survive(db, matcher, suppliers):
    name = suppliers
    db.execute("SELECT mod.match(%s)", (name,))
    await matcher.drain()
    pid = one(db, "SELECT proposal_id FROM mod.match_candidates(%s)", name)
    preview = one(db, "SELECT mod.preview(%s)", pid)
    assert preview["stale"] is False and preview["conflicts"] is None
    db.execute("SELECT mod.approve(%s)", (pid,))
    assert one(db, "SELECT mod.apply(%s)", pid) == "applied"
    acme_id = one(db, "SELECT entity_id FROM mod.entity_links WHERE domain = %s AND source_key = '1'", name)
    golden = {r[0]: (r[1], r[2]) for r in db.execute("SELECT entity_id, attributes, records FROM mod.golden(%s)",
                                                     (name,)).fetchall()}
    acme, records = golden[acme_id]
    assert records == 2
    assert acme["name"] == "ACME G.m.b.H."  # most recent record wins
    assert acme["address"] == "Hauptstr. 1, Berlin"  # the preferred source wins
    assert sum(1 for _, n in golden.values() if n == 2) == 2  # Acme (identifier) and Globex (reviewed)


async def test_merges_can_be_undone_and_split(db, matcher, suppliers):
    name = suppliers
    db.execute("SELECT mod.match(%s)", (name,))
    await matcher.drain()
    acme = one(db, "SELECT entity_id FROM mod.entity_links WHERE domain = %s AND source_key = '1'", name)
    event = one(db, "SELECT id FROM mod.entity_events WHERE domain = %s AND event = 'merge'", name)
    restored = one(db, "SELECT mod.undo_merge(%s)", event)
    assert restored != acme
    assert one(db, "SELECT entity_id FROM mod.entity_links WHERE domain = %s AND source_key = 'a'", name) == restored
    with pytest.raises(psycopg.errors.RaiseException, match="already undone"):
        db.execute("SELECT mod.undo_merge(%s)", (event,))
    # Merging by hand again, then splitting.
    kept = one(db, "SELECT mod.merge_records(%s, %s, %s)", name, f"{name}.vendors:1", f"{name}.accounts:a")
    fresh = one(db, "SELECT mod.split(%s, ARRAY[%s])", kept, f"{name}.accounts:a")
    assert one(db, "SELECT count(*) FROM mod.entity_members(%s)", fresh) == 1
    # A split pair is not proposed again, and identifier conflicts refuse a merge.
    with pytest.raises(psycopg.errors.RaiseException, match="identifiers never merge"):
        db.execute("SELECT mod.merge_records(%s, %s, %s)", (name, f"{name}.vendors:3", f"{name}.accounts:c"))


async def test_rerunning_judges_only_changed_pairs(db, matcher, suppliers):
    name = suppliers
    db.execute("SELECT mod.match(%s)", (name,))
    await matcher.drain()
    calls = one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"entity:{name}")
    db.execute("SELECT mod.match(%s)", (name,))
    await matcher.drain()
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"entity:{name}") == calls
    db.execute(f"UPDATE {name}.accounts SET company = 'Globex Corp.' WHERE id = 'b'")
    db.execute(f"DELETE FROM {name}.vendors WHERE vendor_id = 3")
    db.execute("SELECT mod.match(%s)", (name,))
    await matcher.drain()
    assert one(db, "SELECT records FROM mod.match_runs WHERE domain = %s ORDER BY id DESC LIMIT 1", name) == 5


def test_entity_domains_are_validated(db, suppliers):
    with pytest.raises(psycopg.errors.RaiseException, match="has no column"):
        db.execute("SELECT mod.create_entity_domain('bad', %s, ARRAY['nope'])",
                   (Jsonb({f"{suppliers}.vendors": {"key": "vendor_id"}}),))
    with pytest.raises(psycopg.errors.RaiseException, match="identifiers must also be in match_on"):
        db.execute("SELECT mod.create_entity_domain('bad', %s, ARRAY['name'], ARRAY['tax_id'])",
                   (Jsonb({f"{suppliers}.vendors": {"key": "vendor_id"}}),))


async def test_duplicate_keys_and_missing_attributes(db, matcher, add_model):
    schema = f"dup_{uuid.uuid4().hex[:8]}"
    db.execute(f"""CREATE SCHEMA {schema};
        CREATE TABLE {schema}.crm (id text, name text, email text, updated_at text);
        CREATE TABLE {schema}.erp (no text PRIMARY KEY, company text);
        INSERT INTO {schema}.crm VALUES ('1', 'Old Name', 'a@x.com', '2025-01-01'), ('1', 'New Name', 'a@x.com', '2026-01-01');
        INSERT INTO {schema}.erp VALUES ('E1', 'New Name')""")
    db.execute("SELECT mod.set_policy(%s, 'allow')", (schema,))
    add_model(f"dm_{schema}")
    db.execute("SELECT mod.create_entity_domain(%s, %s, ARRAY['name', 'email'], ARRAY['email'], '{}', %s)",
               (schema, Jsonb({f"{schema}.crm": {"key": "id", "order_by": "updated_at"},
                               f"{schema}.erp": {"key": "no", "columns": {"name": "company", "email": None}}}),
                f"dm_{schema}"))
    db.execute("SELECT mod.match(%s)", (schema,))
    await matcher.drain()
    assert one(db, "SELECT records FROM mod.match_runs WHERE domain = %s", schema) == 2
    assert one(db, "SELECT attrs ->> 'name' FROM mod.entity_records WHERE domain = %s AND source_key = '1'",
               schema) == "New Name"
