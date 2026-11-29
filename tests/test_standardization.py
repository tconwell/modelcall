"""Mapping and standardization: transforms, delete propagation, incremental mappings, embeddings, partitioned sources."""

import uuid

import pytest
from psycopg.types.json import Jsonb


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


PHONE = {"fn": "regexp_replace", "args": ["$value", {"value": "[^0-9+]"}, {"value": ""}, {"value": "g"}]}


@pytest.fixture
def crm(db):
    schema = f"crm_{uuid.uuid4().hex[:8]}"
    db.execute(f"""CREATE SCHEMA {schema};
        CREATE TABLE {schema}.contacts (id int PRIMARY KEY, name text, phone text, signup text, updated_at timestamptz,
                                        source text DEFAULT 'crm');
        CREATE TABLE {schema}.people (person_id int PRIMARY KEY, name text, phone text, source text);
        INSERT INTO {schema}.contacts (id, name, phone, signup, updated_at) VALUES
          (1, 'Ann', '+49 (30) 123-45', '2024-01-05', '2026-01-01'),
          (2, 'Bo', '(212) 555 0101', '2024-02-07', '2026-01-02'),
          (3, 'Cy', NULL, 'not a date', '2026-01-03')""")
    return schema


def approve_apply(db, pid):
    db.execute("SELECT mod.approve(%s)", (pid,))
    return one(db, "SELECT mod.apply(%s)", pid)


def test_check_transform_previews_real_values(db, crm):
    result = one(db, "SELECT mod.check_transform(%s, %s)", Jsonb(PHONE), f"{crm}.contacts.phone")
    assert result["ok"] is True and result["checked"] == 2 and result["changed"] == 2
    assert {"before": "+49 (30) 123-45", "after": "+493012345"} in result["changed_examples"]
    dates = one(db, "SELECT mod.check_transform(%s, %s, 'date')",
                Jsonb({"fn": "to_char", "args": [{"cast": "$value", "to": "date"}, {"value": "YYYY-MM-DD"}]}),
                f"{crm}.contacts.signup")
    assert dates["ok"] is False and dates["failures"] == 1 and dates["failure_examples"] == ["not a date"]
    bad = one(db, "SELECT mod.check_transform(%s, %s)", Jsonb({"fn": "pg_sleep", "args": ["$value"]}),
              f"{crm}.contacts.phone")
    assert bad["ok"] is False and "not allowed" in bad["error"]


def test_transform_proposals_apply_and_run_in_mappings_and_sql(db, crm):
    pid = one(db, "SELECT mod.propose('transform', %s)",
              Jsonb({"name": f"{crm}_phone", "description": "Digits and + only", "expression": PHONE,
                     "column": f"{crm}.contacts.phone"}))
    preview = one(db, "SELECT mod.preview(%s)", pid)
    assert preview["check"]["changed"] == 2 and preview["stale"] is False
    assert approve_apply(db, pid) == "applied"
    assert one(db, "SELECT mod.transform(%s, '(030) 99-1')", f"{crm}_phone") == "03099-1".replace("-", "")

    spec = {"name": f"{crm}_people", "target": f"{crm}.people",
            "sources": [{"alias": "c", "relation": f"{crm}.contacts"}],
            "columns": {"person_id": "c.id", "name": "c.name",
                        "phone": {"transform": f"{crm}_phone", "value": "c.phone"}, "source": "c.source"},
            "key": ["person_id"]}
    check = one(db, "SELECT mod.check_mapping(%s)", Jsonb(spec))
    assert check["ok"] is True, check["issues"]
    mp = one(db, "SELECT mod.propose_mapping(%s)", Jsonb(spec))
    assert approve_apply(db, mp) == "applied"
    assert one(db, f"SELECT phone FROM {crm}.people WHERE person_id = 1") == "+493012345"


def test_mappings_propagate_deletes_within_their_scope(db, crm):
    db.execute(f"INSERT INTO {crm}.people VALUES (99, 'From ERP', NULL, 'erp')")
    spec = {"name": f"{crm}_del", "target": f"{crm}.people",
            "sources": [{"alias": "c", "relation": f"{crm}.contacts"}],
            "columns": {"person_id": "c.id", "name": "c.name", "source": "c.source"},
            "key": ["person_id"], "delete_missing": True, "delete_scope": {"source": "crm"}}
    mp = one(db, "SELECT mod.propose_mapping(%s)", Jsonb(spec))
    assert approve_apply(db, mp) == "applied"
    assert one(db, f"SELECT count(*) FROM {crm}.people") == 4
    db.execute(f"DELETE FROM {crm}.contacts WHERE id = 3")
    check = one(db, "SELECT mod.check_mapping(%s)", Jsonb(spec))
    assert check["counts"]["would_delete"] == 1
    db.execute("SELECT mod.run_mapping(%s)", (f"{crm}_del",))
    rows = {r[0] for r in db.execute(f"SELECT person_id FROM {crm}.people").fetchall()}
    assert rows == {1, 2, 99}  # the ERP row is outside the scope
    assert one(db, "SELECT last_run_deleted FROM mod.mappings WHERE name = %s", f"{crm}_del") == 1


def test_incremental_mappings_read_only_new_rows(db, crm):
    spec = {"name": f"{crm}_inc", "target": f"{crm}.people",
            "sources": [{"alias": "c", "relation": f"{crm}.contacts"}],
            "columns": {"person_id": "c.id", "name": "c.name", "source": "c.source"},
            "key": ["person_id"], "incremental": {"expr": "c.updated_at"}}
    mp = one(db, "SELECT mod.propose_mapping(%s)", Jsonb(spec))
    assert approve_apply(db, mp) == "applied"
    watermark = one(db, "SELECT watermark FROM mod.mappings WHERE name = %s", f"{crm}_inc")
    assert watermark.startswith("2026-01-03")
    # An edit below the watermark is not read again; a new row above it is.
    db.execute(f"UPDATE {crm}.contacts SET name = 'Ann B' WHERE id = 1")
    db.execute(f"INSERT INTO {crm}.contacts (id, name, updated_at) VALUES (4, 'Di', '2026-02-01')")
    assert one(db, "SELECT mod.run_mapping(%s)", f"{crm}_inc") == 1
    assert one(db, f"SELECT name FROM {crm}.people WHERE person_id = 1") == "Ann"
    assert one(db, f"SELECT count(*) FROM {crm}.people") == 4
    db.execute("SELECT mod.reset_watermark(%s)", (f"{crm}_inc",))
    db.execute("SELECT mod.run_mapping(%s)", (f"{crm}_inc",))
    assert one(db, f"SELECT name FROM {crm}.people WHERE person_id = 1") == "Ann B"
    bad = dict(spec, name=f"{crm}_bad", delete_missing=True)
    assert one(db, "SELECT mod.check_mapping(%s)", Jsonb(bad))["ok"] is False


async def test_large_code_sets_rank_candidates_by_embedding(db, engine, add_model):
    from modelcall.resolver import Resolver

    schema = f"emb_{uuid.uuid4().hex[:8]}"
    db.execute(f"CREATE SCHEMA {schema}; CREATE TABLE {schema}.products (sku text PRIMARY KEY, name text)")
    db.execute(f"INSERT INTO {schema}.products SELECT 'SKU' || g, 'Generic widget model ' || g "
               f"FROM generate_series(1, 300) g")
    db.execute(f"INSERT INTO {schema}.products VALUES ('BOLT', 'Stainless steel hex bolt M8')")
    embedder = add_model(f"e_{schema}")
    chooser = add_model(f"c_{schema}", {"responses": {"hex bolt": {"key": "BOLT", "other_key": None, "reason": "same"}}})
    db.execute("SELECT mod.create_domain(%s, %s::regclass, 'sku', 'name', model => %s, embedding_model => %s, "
               "embed_threshold => 100)", (schema, f"{schema}.products", chooser, embedder))
    db.execute("SELECT mod.resolve(%s, 'stainless hex bolt m8, steel')", (schema,))
    resolver = Resolver(engine, name="emb")
    await resolver.drain()
    assert one(db, "SELECT count(*) FROM mod.code_embeddings WHERE domain = %s", schema) == 301
    candidates = one(db, "SELECT payload -> 'candidates' FROM mod.proposals WHERE payload ->> 'domain' = %s", schema)
    assert "BOLT" in candidates and len(candidates) <= 25
    # Unchanged codes are not embedded again; a renamed one is.
    db.execute(f"UPDATE {schema}.products SET name = 'Hex bolt M8 (stainless)' WHERE sku = 'BOLT'")
    info, codes = await resolver.load_domain(schema)
    assert await resolver.sync_embeddings(info, codes) == 1


async def test_partitioned_sources_and_truncate_are_captured(db, engine, add_model):
    from modelcall.worker import Worker

    model = add_model(f"pm_{uuid.uuid4().hex[:6]}", {"responses": {"refund": "billing"}})
    table = f"pt_{uuid.uuid4().hex[:8]}"
    db.execute(f"""CREATE TABLE {table} (id int, region text, body text, category text, PRIMARY KEY (id, region))
                   PARTITION BY LIST (region);
                   CREATE TABLE {table}_eu PARTITION OF {table} FOR VALUES IN ('eu');
                   CREATE TABLE {table}_us PARTITION OF {table} FOR VALUES IN ('us')""")
    db.execute("SELECT mod.create_task(%s, 'Classify.', mod.enum_of('billing', 'bug'), %s)", (table, model))
    db.execute(f"INSERT INTO {table} VALUES (1, 'eu', 'refund a', NULL), (2, 'us', 'refund b', NULL)")
    attachment = one(db, "SELECT mod.attach(%s, %s, 'body', 'category')", table, table)
    db.execute(f"INSERT INTO {table} VALUES (3, 'eu', 'refund c', NULL)")
    await Worker(engine, name="pt").drain()
    assert one(db, f"SELECT count(*) FROM {table} WHERE category = 'billing'") == 3
    db.execute(f"TRUNCATE {table}")
    assert one(db, "SELECT count(*) FROM mod.work WHERE attachment_id = %s", attachment) == 0
    with pytest.raises(Exception, match="is a partition"):
        db.execute("SELECT mod.attach(%s, %s, 'body', 'category')", (table, f"{table}_eu"))
    db.execute("SELECT mod.detach(%s, %s)", (table, table))
