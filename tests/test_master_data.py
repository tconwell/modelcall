"""Master data: domains, crosswalks, mod.resolve, the resolver and crosswalk review."""

import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb

from modelcall.resolver import CodeSet, fold, similarity


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


def calls(db):
    return one(db, "SELECT count(*) FROM mod.calls")


@pytest.fixture
def resolver(engine):
    from modelcall.resolver import Resolver

    r = Resolver(engine, name="test-resolver")
    r.lease_seconds = 30
    r.retry_base_seconds = 0
    return r


@pytest.fixture
def domain(db, add_model):
    """Creates a country code set and a domain over it, with a fake model answering `responses`."""

    def make(responses: dict | None = None, auto_accept: bool = False, extra_codes: list | None = None,
             **model_params) -> str:
        suffix = uuid.uuid4().hex[:8]
        schema, name = f"ref_{suffix}", f"country_{suffix}"
        db.execute(f"""
            CREATE SCHEMA {schema};
            CREATE TABLE {schema}.country (iso2 text PRIMARY KEY, name text NOT NULL, iso3 text, aliases text[]);
            INSERT INTO {schema}.country VALUES
              ('DE', 'Germany', 'DEU', '{{Deutschland}}'),
              ('US', 'United States', 'USA', '{{America,U.S.}}'),
              ('CI', 'Côte d''Ivoire', 'CIV', '{{}}'),
              ('NL', 'Netherlands', 'NLD', '{{}}'),
              ('CD', 'Congo, Democratic Republic', 'COD', '{{Congo}}'),
              ('CG', 'Congo, Republic', 'COG', '{{Congo}}');
        """)
        for code in extra_codes or []:
            db.execute(f"INSERT INTO {schema}.country VALUES (%s, %s, NULL, '{{}}')", code)
        model = add_model(f"md_{suffix}", {"responses": responses or {}, **model_params})
        db.execute("SELECT mod.create_domain(%s, %s::regclass, 'iso2', 'name', ARRAY['iso3', 'aliases'], "
                   "'ISO 3166 countries', %s, %s)", (name, f"{schema}.country", model, auto_accept))
        return name

    return make


def resolve(db, name, raw, context=""):
    return one(db, "SELECT mod.resolve(%s, %s, %s)", name, raw, context)


def queue(db, name):
    return {(r[0], r[1]): r[2:] for r in db.execute(
        "SELECT context, raw_value, occurrences, state, proposed_key, error FROM mod.unresolved(%s)", (name,))}


# ------------------------------------------------------------------------- deterministic
def test_normalization_keeps_every_script(db):
    rows = dict(db.execute("""SELECT x, mod.normalize_value(x) FROM (VALUES
        ('  U.S.A. '), ('Bosnia-Herzegovina'), ('株式会社トヨタ'), ('Côte d’Ivoire'), (''), ('...')) v(x)""").fetchall())
    assert rows["  U.S.A. "] == "usa" and rows["Bosnia-Herzegovina"] == "bosnia herzegovina"
    assert rows["株式会社トヨタ"] == "株式会社トヨタ" and rows["Côte d’Ivoire"] == "côte divoire"
    assert rows[""] is None and rows["..."] is None
    if one(db, "SELECT EXISTS (SELECT FROM pg_collation WHERE collname = 'und-x-icu')"):
        assert one(db, "SELECT mod.normalize_value('MÜLLER')") == "müller"


def test_exact_matches_resolve_without_a_model(db, domain):
    name = domain()
    before = calls(db)
    got = [resolve(db, name, raw, "crm") for raw in ("germany", "DEU", "Deutschland", "u.s.", " Côte d'Ivoire ")]
    assert got == ["DE", "DE", "DE", "US", "CI"]
    assert calls(db) == before and queue(db, name) == {}
    methods = {r[0] for r in db.execute("SELECT method FROM mod.crosswalks WHERE domain = %s", (name,))}
    assert methods == {"exact"}


def test_ambiguous_exact_matches_are_not_guessed(db, domain):
    name = domain()
    assert resolve(db, name, "Congo") is None
    assert ("", "Congo") in queue(db, name)


def test_unknown_values_are_queued_once_per_context(db, domain):
    name = domain()
    for context in ("crm", "crm", "crm", "erp"):
        assert resolve(db, name, "Merica", context) is None
    q = queue(db, name)
    assert q[("crm", "Merica")][:2] == (3, "pending") and q[("erp", "Merica")][:2] == (1, "pending")
    assert resolve(db, name, None) is None and resolve(db, name, "  ") is None


def test_create_domain_validates_the_target(db):
    db.execute("CREATE TABLE IF NOT EXISTS public.md_loose (code text, name text)")
    with pytest.raises(psycopg.errors.RaiseException, match="must be unique"):
        db.execute("SELECT mod.create_domain('loose', 'public.md_loose', 'code')")
    with pytest.raises(psycopg.errors.RaiseException, match="no column"):
        db.execute("SELECT mod.create_domain('loose', 'public.md_loose', 'nope')")
    with pytest.raises(psycopg.errors.RaiseException, match="unknown domain"):
        db.execute("SELECT mod.resolve('no_such_domain', 'x')")


def test_context_specific_mappings_override_global_ones(db, domain):
    name = domain()
    db.execute("SELECT mod.map_value(%s, 'Holland', 'NL')", (name,))
    db.execute("SELECT mod.map_value(%s, 'Holland', 'DE', 'legacy')", (name,))
    assert resolve(db, name, "HOLLAND", "crm") == "NL"
    assert resolve(db, name, "holland", "legacy") == "DE"
    with pytest.raises(psycopg.errors.RaiseException, match="not a key"):
        db.execute("SELECT mod.map_value(%s, 'Holland', 'XX')", (name,))
    assert one(db, "SELECT mod.unmap_value(%s, 'Holland', 'legacy')", name) is True
    assert resolve(db, name, "holland", "legacy") == "NL"


# ---------------------------------------------------------------------------- resolver
async def test_resolver_proposes_and_review_applies(db, domain, resolver):
    name = domain({"Merica": {"key": "US", "other_key": None, "reason": "colloquial name for the United States"}})
    assert resolve(db, name, "Merica", "crm") is None
    assert await resolver.drain() >= 1  # values queued by other tests' domains are processed too

    assert queue(db, name)[("crm", "Merica")][1:3] == ("proposed", "US")
    pid, payload, rationale = db.execute(
        "SELECT id, payload, rationale FROM mod.proposals WHERE kind = 'crosswalk' AND payload ->> 'domain' = %s",
        (name,)).fetchone()
    assert payload["target_label"] == "United States" and payload["context"] == "crm"
    assert "US" in payload["candidates"] and rationale.startswith("colloquial")
    preview = one(db, "SELECT mod.preview(%s)", pid)
    assert (preview["after"], preview["current"], preview["stale"]) == ("US", None, False)

    db.execute("SELECT mod.approve(%s)", (pid,))
    assert one(db, "SELECT mod.apply(%s)", pid) == "applied"
    assert one(db, "SELECT method FROM mod.crosswalks WHERE domain = %s AND normalized = 'merica'", name) == "reviewed"
    assert queue(db, name) == {}

    before = calls(db)
    assert resolve(db, name, "MERICA", "crm") == "US"
    assert calls(db) == before  # known values never call a model


async def test_no_fitting_candidate_waits_for_a_person(db, domain, resolver):
    name = domain({"Atlantis": {"key": None, "other_key": None, "reason": "not a real country"}})
    resolve(db, name, "Atlantis")
    await resolver.drain()
    state = queue(db, name)[("", "Atlantis")]
    assert state[1] == "no_match" and "not a real country" in state[3]
    db.execute("SELECT mod.map_value(%s, 'Atlantis', 'NL')", (name,))
    assert queue(db, name) == {} and resolve(db, name, "atlantis") == "NL"


def test_auto_accept_needs_a_measured_precision(db, domain):
    # Model self-reported confidence is never the gate: see test_evaluation for the measured path.
    with pytest.raises(psycopg.errors.RaiseException, match="needs a measured precision"):
        domain({"Merica": {"key": "US", "other_key": None, "reason": "slang"}}, auto_accept=True)


async def test_large_code_sets_send_only_the_closest_candidates(db, domain, resolver):
    extra = [(f"P{i:03d}", f"Province number {i}") for i in range(200)]
    name = domain({"Federal Republic of Germny": {"key": "DE", "other_key": None, "reason": "misspelt"}}, extra_codes=extra)
    resolve(db, name, "Federal Republic of Germny")
    await resolver.drain()
    candidates = one(db, "SELECT payload -> 'candidates' FROM mod.proposals WHERE payload ->> 'domain' = %s", name)
    assert len(candidates) == 20 and "DE" in candidates


async def test_a_code_outside_the_candidates_is_accepted_only_if_it_exists(db, domain, resolver):
    extra = [(f"P{i:03d}", f"Province number {i}") for i in range(200)]
    name = domain({"Oranje": {"key": None, "other_key": "NL", "reason": "the Dutch national colour"},
                   "Lilliput": {"key": None, "other_key": "LP", "reason": "a made-up code"}}, extra_codes=extra)
    resolve(db, name, "Oranje")
    resolve(db, name, "Lilliput")
    await resolver.drain()
    rationale = one(db, "SELECT rationale FROM mod.proposals WHERE payload ->> 'domain' = %s AND payload ->> 'raw' = 'Oranje'",
                    name)
    assert rationale.startswith("[chosen outside the ranked candidates]")
    assert one(db, "SELECT payload ->> 'target_key' FROM mod.proposals WHERE payload ->> 'domain' = %s", name) == "NL"
    state = queue(db, name)[("", "Lilliput")]
    assert state[1] == "no_match" and "not a code" in state[3]


async def test_rejected_proposals_send_the_value_back(db, domain, resolver):
    name = domain({"Merica": {"key": "US", "other_key": None, "reason": "slang"}})
    resolve(db, name, "Merica")
    await resolver.drain()
    pid = one(db, "SELECT proposal_id FROM mod.resolution_queue WHERE domain = %s", name)
    db.execute("SELECT mod.reject(%s, 'we do not map slang')", (pid,))
    state = queue(db, name)[("", "Merica")]
    assert state[1] == "no_match" and "rejected" in state[3]


async def test_apply_checks_the_code_still_exists_and_is_not_overwritten(db, domain, resolver):
    name = domain({"Merica": {"key": "US", "other_key": None, "reason": "slang"}, "Hollandia": {"key": "NL", "other_key": None, "reason": "Latin"}})
    resolve(db, name, "Merica")
    resolve(db, name, "Hollandia")
    await resolver.drain()
    pids = dict(db.execute("SELECT payload ->> 'raw', id FROM mod.proposals WHERE payload ->> 'domain' = %s",
                           (name,)).fetchall())
    for pid in pids.values():
        db.execute("SELECT mod.approve(%s)", (pid,))

    schema = one(db, "SELECT target::text FROM mod.domains WHERE name = %s", name)
    db.execute(f"DELETE FROM {schema} WHERE iso2 = 'US'")
    assert one(db, "SELECT mod.apply(%s)", pids["Merica"]) == "failed"
    assert "no longer a key" in one(db, "SELECT error FROM mod.proposals WHERE id = %s", pids["Merica"])

    db.execute("SELECT mod.map_value(%s, 'Hollandia', 'DE')", (name,))  # a person decided meanwhile
    assert one(db, "SELECT status FROM mod.proposals WHERE id = %s", pids["Hollandia"]) == "superseded"
    assert resolve(db, name, "hollandia") == "DE"


async def test_corrections_replace_reviewed_mappings(db, domain, resolver):
    name = domain({"Merica": {"key": "US", "other_key": None, "reason": "slang"}})
    resolve(db, name, "Merica")
    await resolver.drain()
    pid = one(db, "SELECT proposal_id FROM mod.resolution_queue WHERE domain = %s", name)
    db.execute("SELECT mod.approve(%s)", (pid,))
    db.execute("SELECT mod.apply(%s)", (pid,))
    db.execute("SELECT mod.map_value(%s, 'Merica', 'CI')", (name,))
    assert resolve(db, name, "merica") == "CI"
    assert one(db, "SELECT method FROM mod.crosswalks WHERE domain = %s AND normalized = 'merica'", name) == "manual"


async def test_provider_errors_retry_then_fail(db, domain, resolver):
    flaky = domain(fail="rate_limited")
    broken = domain(fail="auth_error")
    resolve(db, flaky, "Merica")
    resolve(db, broken, "Merica")
    resolver.max_attempts = 2
    await resolver.drain()
    assert queue(db, flaky)[("", "Merica")][1] == "failed"  # retried until max_attempts
    assert one(db, "SELECT attempts FROM mod.resolution_queue WHERE domain = %s", flaky) == 2
    assert queue(db, broken)[("", "Merica")][1] == "failed"
    assert one(db, "SELECT attempts FROM mod.resolution_queue WHERE domain = %s", broken) == 1
    assert one(db, "SELECT mod.retry_unresolved(%s)", broken) == 1
    assert queue(db, broken)[("", "Merica")][1] == "pending"


def test_roles(db, domain):
    name = domain()
    db.execute("""DO $$ BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'md_test_user') THEN CREATE ROLE md_test_user; END IF;
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'md_test_reviewer') THEN CREATE ROLE md_test_reviewer; END IF;
        END $$""")
    db.execute("GRANT modelcall_user TO md_test_user, md_test_reviewer")
    db.execute("GRANT modelcall_reviewer TO md_test_reviewer")
    with db.transaction():
        db.execute("SET LOCAL ROLE md_test_user")
        assert resolve(db, name, "Deutschland") == "DE"  # no access to the code set table needed
        assert resolve(db, name, "Narnia") is None
        assert ("", "Narnia") in queue(db, name)
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            with db.transaction():
                db.execute("SELECT mod.map_value(%s, 'Narnia', 'NL')", (name,))
    with db.transaction():
        db.execute("SET LOCAL ROLE md_test_reviewer")
        db.execute("SELECT mod.map_value(%s, 'Narnia', 'NL')", (name,))
    assert resolve(db, name, "narnia") == "NL"


# ------------------------------------------------------------------------ ranking (no DB)
def test_fold_and_similarity():
    assert fold("COTE D'IVOIRE") == fold("Côte d’Ivoire") == "cote divoire"
    assert similarity(fold("Germny"), fold("Germany")) > similarity(fold("Germny"), fold("Guernsey"))


def test_candidates():
    codes = [{"key": f"K{i}", "label": f"Item {i}", "aliases": []} for i in range(50)]
    codes.append({"key": "SS", "label": "Stainless steel bolt", "aliases": ["inox bolt"]})
    picked = CodeSet(codes).candidates("stainless bolt", limit=5, whole_set_limit=0)
    assert picked[0]["key"] == "SS" and len(picked) == 5
    assert CodeSet(codes).candidates("anything") == codes  # sets up to WHOLE_SET_LIMIT go whole
