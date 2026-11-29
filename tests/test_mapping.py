"""Bronze-to-silver mappings: the compiler, previews, proposals, reruns and drift."""

import copy
import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


@pytest.fixture
def env(db):
    """Bronze sources from two systems and a silver customers table, in fresh schemas."""
    s = uuid.uuid4().hex[:8]
    bronze, silver = f"bronze_{s}", f"silver_{s}"
    db.execute(f"""
        CREATE SCHEMA {bronze}; CREATE SCHEMA {silver};
        CREATE TABLE {silver}.countries (iso2 char(2) PRIMARY KEY, name text NOT NULL);
        INSERT INTO {silver}.countries VALUES ('US', 'United States'), ('DE', 'Germany'), ('GB', 'United Kingdom');
        CREATE TABLE {silver}.customers (
            customer_key text PRIMARY KEY,
            source       text NOT NULL,
            name         text NOT NULL,
            email        text,
            country      char(2) REFERENCES {silver}.countries,
            signed_up    date,
            credit_limit numeric(12, 2));
        CREATE TABLE {bronze}.crm_contacts (id text, full_name text, email text, country text, signup text, updated_at text);
        INSERT INTO {bronze}.crm_contacts VALUES
            ('1', ' alice smith ', 'ALICE@EX.COM', 'US', '2024-01-05', '2024-02-01'),
            ('2', 'Bob Jones', 'bob@ex.com', 'DE', '2024-01-06', '2024-02-01'),
            ('2', 'Bob Jones (old)', 'bob@old.com', 'DE', '2023-01-01', '2023-01-01'),
            ('3', 'Carla Díaz', 'c@ex.com', 'GB', '2024-03-01', '2024-03-01');
        CREATE TABLE {bronze}.erp_customers (cust_no text, name text, country_code text, created text, credit text);
        INSERT INTO {bronze}.erp_customers VALUES
            ('A-100', 'ACME LTD', 'GB', '01.02.2024', '1,500.00'),
            ('A-101', 'Beta GmbH', 'DE', '15.03.2024', '20000');
        CREATE TABLE {bronze}.crm_tags (contact_id text, tag text);
        INSERT INTO {bronze}.crm_tags VALUES ('1', 'vip'), ('1', 'newsletter'), ('2', 'vip');
    """)
    return {"bronze": bronze, "silver": silver}


def crm_spec(env, **overrides):
    spec = {
        "name": f"crm_{env['silver']}",
        "target": f"{env['silver']}.customers",
        "sources": [{"alias": "c", "relation": f"{env['bronze']}.crm_contacts"}],
        "columns": {
            "customer_key": {"fn": "concat", "args": [{"value": "crm-"}, "c.id"]},
            "source": {"value": "crm"},
            "name": {"fn": "initcap", "args": [{"fn": "btrim", "args": ["c.full_name"]}]},
            "email": {"fn": "lower", "args": ["c.email"]},
            "country": "c.country",
            "signed_up": {"cast": "c.signup", "to": "date"},
        },
        "key": ["customer_key"],
        "order_by": [{"expr": {"cast": "c.updated_at", "to": "date"}, "desc": True}],
    }
    spec.update(overrides)
    return spec


def erp_spec(env):
    return {
        "name": f"erp_{env['silver']}",
        "target": f"{env['silver']}.customers",
        "sources": [{"alias": "e", "relation": f"{env['bronze']}.erp_customers"}],
        "columns": {
            "customer_key": {"fn": "concat", "args": [{"value": "erp-"}, "e.cust_no"]},
            "source": {"value": "erp"},
            "name": {"fn": "initcap", "args": ["e.name"]},
            "country": "e.country_code",
            "signed_up": {"fn": "to_date", "args": ["e.created", {"value": "DD.MM.YYYY"}]},
            "credit_limit": {"cast": {"fn": "replace", "args": ["e.credit", {"value": ","}, {"value": ""}]}, "to": "numeric"},
        },
        "key": ["customer_key"],
    }


def check(db, spec, try_insert=True):
    return one(db, "SELECT mod.check_mapping(%s, %s)", Jsonb(spec), try_insert)


def issues(result):
    return {i["check"]: i for i in result["issues"]}


def propose_and_apply(db, spec):
    pid = one(db, "SELECT mod.propose_mapping(%s, 'test')", Jsonb(spec))
    db.execute("SELECT mod.approve(%s)", (pid,))
    return pid, one(db, "SELECT mod.apply(%s)", pid)


def customers(db, env):
    return db.execute(f"SELECT customer_key, source, name, email, country, signed_up::text, credit_limit::text "
                      f"FROM {env['silver']}.customers ORDER BY 1").fetchall()


# ------------------------------------------------------------------------------- compiler
@pytest.mark.parametrize("mutate, message", [
    (lambda s: s["columns"].update(name={"fn": "pg_sleep", "args": [1]}), "function pg_sleep is not allowed"),
    (lambda s: s["columns"].update(name="c.nope"), "has no column nope"),
    (lambda s: s["columns"].update(name="x.full_name"), "unknown alias x"),
    (lambda s: s["columns"].update(name={"cast": "c.id", "to": "nosuchtype"}), "unknown type"),
    (lambda s: s["columns"].pop("name"), "required target column(s) not mapped: name"),
    (lambda s: s.update(key=["email"]), "needs a primary key or unique constraint on (email)"),
    (lambda s: s["columns"].update(nope="c.id"), "no writable column nope"),
    (lambda s: s["columns"].update(name="c.id; DROP TABLE x"), "has no column id; DROP TABLE x"),
    (lambda s: s["columns"].update(name={"op": "; drop", "args": ["c.id", "c.id"]}), "operator ; drop is not allowed"),
    (lambda s: s["sources"].append({"alias": "c", "relation": s["sources"][0]["relation"], "on": True}), "alias c is used twice"),
    (lambda s: s.update(name="Bad Name"), "name must be"),
    (lambda s: s.pop("key"), "mode load needs key"),
])
def test_compiler_rejects_bad_specs(db, env, mutate, message):
    spec = crm_spec(env)
    mutate(spec)
    result = check(db, spec)
    assert result["ok"] is False and message in result["issues"][0]["message"]


def test_literals_are_quoted(db, env):
    spec = crm_spec(env)
    spec["columns"]["name"] = {"value": "O'Brien'); DROP TABLE x; --"}
    result = check(db, spec)
    assert result["ok"] and "'O''Brien''); DROP TABLE x; --'" in result["sql"]
    assert {r["name"] for r in result["sample"]} == {"O'Brien'); DROP TABLE x; --"}


# -------------------------------------------------------------------------------- preview
def test_a_clean_mapping_previews_ok(db, env):
    result = check(db, crm_spec(env))
    assert result["ok"], result["issues"]
    assert result["counts"] == {"source_rows": 4, "joined_rows": 4, "mapped_rows": 4, "distinct_keys": 3,
                                "existing_keys": 0, "would_change": 3}
    assert issues(result)["duplicate_keys"]["severity"] == "info"  # settled by order_by
    bob = next(r for r in result["sample"] if r["customer_key"] == "crm-2")
    assert bob["name"] == "Bob Jones"  # the most recent row wins
    assert one(db, f"SELECT count(*) FROM {env['silver']}.customers") == 0  # the trial run was rolled back


def test_preview_finds_data_problems(db, env):
    db.execute(f"""INSERT INTO {env['bronze']}.crm_contacts VALUES
        ('4', NULL, 'd@ex.com', 'FR', 'not a date', '2024-01-01'),
        ('5', 'Eve', 'e@ex.com', 'US', '2024-13-45', '2024-01-01')""")
    spec = crm_spec(env)
    del spec["order_by"]
    found = issues(check(db, spec))
    assert found["cast"]["severity"] == "error" and set(found["cast"]["details"]["examples"]) == {"not a date", "2024-13-45"}
    assert "2 rows of signed_up" in found["cast"]["message"]
    assert found["not_null"]["details"]["column"] == "name"
    assert found["foreign_key"]["details"]["examples"] == ["FR"]
    assert found["duplicate_keys"]["severity"] == "warning" and "add order_by" in found["duplicate_keys"]["message"]
    assert found["trial_run"]["severity"] == "error"


def test_preview_detects_join_fan_out(db, env):
    spec = crm_spec(env)
    spec["sources"].append({"alias": "t", "relation": f"{env['bronze']}.crm_tags", "join": "left",
                            "on": {"op": "=", "args": ["t.contact_id", "c.id"]}})
    result = check(db, spec)
    assert result["counts"]["joined_rows"] == 5 and issues(result)["fan_out"]["severity"] == "warning"


# ------------------------------------------------------------------------- review and runs
def test_two_sources_load_one_target_idempotently(db, env):
    crm_pid, status = propose_and_apply(db, crm_spec(env))
    assert status == "applied"
    erp_pid, status = propose_and_apply(db, erp_spec(env))
    assert status == "applied", one(db, "SELECT error FROM mod.proposals WHERE id = %s", erp_pid)
    rows = customers(db, env)
    assert [r[0] for r in rows] == ["crm-1", "crm-2", "crm-3", "erp-A-100", "erp-A-101"]
    assert rows[0][2:4] == ("Alice Smith", "alice@ex.com")
    assert rows[3][5:] == ("2024-02-01", "1500.00")

    # Rerunning changes nothing; a source change updates exactly that row.
    assert one(db, "SELECT mod.run_mapping(%s)", erp_spec(env)["name"]) == 0
    assert one(db, "SELECT mod.run_mapping(%s)", crm_spec(env)["name"]) == 0
    db.execute(f"UPDATE {env['bronze']}.crm_contacts SET email = 'alice@new.com' WHERE id = '1'")
    assert one(db, "SELECT mod.run_mapping(%s)", crm_spec(env)["name"]) == 1
    assert len(customers(db, env)) == 5
    status = db.execute("SELECT version, last_run_rows, drifted FROM mod.mapping_status WHERE name = %s",
                        (crm_spec(env)["name"],)).fetchone()
    assert status == (1, 1, False)
    events = [e[0] for e in db.execute("SELECT note FROM mod.proposal_events WHERE proposal_id = %s ORDER BY id", (crm_pid,))]
    assert "3 rows inserted or updated" in events[-1]


def test_preview_of_a_proposal(db, env):
    pid = one(db, "SELECT mod.propose_mapping(%s, 'test')", Jsonb(crm_spec(env)))
    preview = one(db, "SELECT mod.preview(%s)", pid)
    assert preview["ok"] and preview["stale"] is False and preview["current_version"] is None
    assert preview["sql"].startswith(f"INSERT INTO {env['silver']}.customers")


def test_reapplying_creates_a_new_version(db, env):
    propose_and_apply(db, crm_spec(env))
    changed = crm_spec(env)
    changed["columns"]["email"] = "c.email"
    propose_and_apply(db, changed)
    assert one(db, "SELECT version FROM mod.mappings WHERE name = %s", changed["name"]) == 2
    assert one(db, "SELECT count(*) FROM mod.mapping_versions WHERE name = %s", changed["name"]) == 2
    assert customers(db, env)[0][3] == "ALICE@EX.COM"


def test_drift_pauses_reruns_until_forced(db, env):
    spec = crm_spec(env)
    propose_and_apply(db, spec)
    db.execute(f"ALTER TABLE {env['bronze']}.crm_contacts ADD COLUMN phone text")
    assert one(db, "SELECT drifted FROM mod.mapping_status WHERE name = %s", spec["name"]) is True
    with pytest.raises(psycopg.errors.RaiseException, match="changed shape"):
        db.execute("SELECT mod.run_mapping(%s)", (spec["name"],))
    assert one(db, "SELECT mod.run_mapping(%s, force => true)", spec["name"]) == 0
    assert one(db, "SELECT drifted FROM mod.mapping_status WHERE name = %s", spec["name"]) is False

    db.execute(f"ALTER TABLE {env['bronze']}.crm_contacts DROP COLUMN full_name")
    with pytest.raises(psycopg.errors.RaiseException, match="no longer compiles"):
        db.execute("SELECT mod.run_mapping(%s, force => true)", (spec["name"],))


def test_a_proposal_goes_stale_when_a_source_changes(db, env):
    pid = one(db, "SELECT mod.propose_mapping(%s, 'test')", Jsonb(crm_spec(env)))
    db.execute("SELECT mod.approve(%s)", (pid,))
    db.execute(f"ALTER TABLE {env['silver']}.customers ADD COLUMN segment text")
    assert one(db, "SELECT mod.preview(%s)", pid)["stale"] is True
    assert one(db, "SELECT mod.apply(%s)", pid) == "failed"
    assert one(db, "SELECT error FROM mod.proposals WHERE id = %s", pid).startswith("stale")
    assert one(db, "SELECT mod.apply(%s, force => true)", pid) == "applied"


def test_a_failing_load_is_recorded_not_half_applied(db, env):
    db.execute(f"INSERT INTO {env['bronze']}.crm_contacts VALUES ('9', 'Zed', 'z@ex.com', 'FR', '2024-01-01', '2024-01-01')")
    pid, status = propose_and_apply(db, crm_spec(env))
    assert status == "failed" and "foreign key" in one(db, "SELECT error FROM mod.proposals WHERE id = %s", pid)
    assert customers(db, env) == [] and one(db, "SELECT count(*) FROM mod.mappings WHERE name = %s",
                                            crm_spec(env)["name"]) == 0


def test_view_mode(db, env):
    spec = crm_spec(env, name=f"v_{env['silver']}", target=f"{env['silver']}.crm_customers_v", mode="view")
    pid, status = propose_and_apply(db, spec)
    assert status == "applied"
    assert one(db, f"SELECT count(*) FROM {env['silver']}.crm_customers_v") == 3
    bad = crm_spec(env, name="v2", target=f"{env['silver']}.customers", mode="view")
    assert "is not a view" in check(db, bad)["issues"][0]["message"]


def test_resolve_uses_master_data(db, env, add_model):
    domain = f"ctry_{env['silver']}"
    db.execute(f"INSERT INTO {env['bronze']}.crm_contacts VALUES ('7', 'Max', 'm@ex.com', 'Deutschland', '2024-01-01', '2024-01-01'),"
               f" ('8', 'Lu', 'l@ex.com', 'Atlantis', '2024-01-01', '2024-01-01')")
    db.execute(f"ALTER TABLE {env['silver']}.countries ADD COLUMN aliases text[]")
    db.execute(f"UPDATE {env['silver']}.countries SET aliases = '{{Deutschland}}' WHERE iso2 = 'DE'")
    db.execute("SELECT mod.create_domain(%s, %s::regclass, 'iso2', 'name', ARRAY['aliases'])",
               (domain, f"{env['silver']}.countries"))
    spec = crm_spec(env)
    spec["columns"]["country"] = {"resolve": domain, "value": "c.country", "context": {"value": "crm"}}
    found = issues(check(db, spec, try_insert=False))
    assert found["unresolved"]["severity"] == "warning" and found["unresolved"]["details"]["examples"] == ["Atlantis"]
    assert one(db, "SELECT count(*) FROM mod.resolution_queue WHERE domain = %s", domain) == 0  # checks never queue

    pid, status = propose_and_apply(db, spec)
    assert status == "applied"
    assert dict((r[0], r[4]) for r in customers(db, env))["crm-7"] == "DE"
    assert one(db, "SELECT raw_value FROM mod.resolution_queue WHERE domain = %s", domain) == "Atlantis"


# ---------------------------------------------------------------------------------- agent
async def test_the_agent_checks_and_proposes_mappings(db, env, add_model, engine):
    from modelcall.agent import AgentRunner

    db.execute("SELECT mod.set_policy(%s, 'allow')", (env["bronze"],))
    db.execute("SELECT mod.set_policy(%s, 'allow')", (env["silver"],))
    spec = crm_spec(env)
    db.execute(f"CREATE TABLE public.customers_{env['silver']} (LIKE {env['silver']}.customers INCLUDING ALL)")
    outside = crm_spec(env, target=f"public.customers_{env['silver']}")
    model = add_model(f"mapper_{env['silver']}", {"script": [
        {"tool_calls": [{"name": "check_mapping", "input": {"spec": spec}}]},
        {"tool_calls": [{"name": "propose", "input": {"kind": "mapping", "payload": outside, "rationale": "x"}},
                        {"name": "propose", "input": {"kind": "mapping", "payload": spec,
                                                      "rationale": "one row per CRM contact; latest update wins"}}]},
    ], "final": "Proposed the CRM mapping."})
    run_id = one(db, "SELECT mod.agent('Load silver customers from the CRM', ARRAY[%s, %s], %s)",
                 env["bronze"], env["silver"], model)
    runner = AgentRunner(engine, name="mapper")
    runner.lease_seconds = 30
    await runner.drain()

    results = [r[0] for r in db.execute(
        "SELECT content FROM mod.agent_steps WHERE run_id = %s AND kind = 'tool_result' ORDER BY seq", (run_id,))]
    assert '"ok": true' in results[0]["content"] and '"would_change"' not in results[0]["content"]  # no trial run
    assert results[1]["is_error"] and "outside this run's scope" in results[1]["content"]
    assert not results[2]["is_error"]
    pid = one(db, "SELECT id FROM mod.proposals WHERE run_id = %s AND kind = 'mapping'", run_id)
    db.execute("SELECT mod.approve(%s)", (pid,))
    assert one(db, "SELECT mod.apply(%s)", pid) == "applied"
    assert len(customers(db, env)) == 3


async def test_the_agent_cannot_read_metadata_only_sources(db, env, engine):
    from modelcall.agent_tools import Toolbox

    db.execute("SELECT mod.set_policy(%s, 'metadata')", (env["bronze"],))
    toolbox = Toolbox(engine.pool, {"id": 0, "lease_token": None, "scope": [env["bronze"], env["silver"]]})
    content, error = await toolbox.call("check_mapping", {"spec": crm_spec(env)})
    assert not error and '"ok": false' in content and "permission denied" in content


def test_roles(db, env):
    db.execute("""DO $$ BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'map_test_user') THEN CREATE ROLE map_test_user; END IF;
        END $$""")
    db.execute("GRANT modelcall_user TO map_test_user")
    db.execute(f"GRANT USAGE ON SCHEMA {env['bronze']}, {env['silver']} TO map_test_user")
    db.execute(f"GRANT SELECT ON ALL TABLES IN SCHEMA {env['bronze']} TO map_test_user")
    db.execute(f"GRANT SELECT ON ALL TABLES IN SCHEMA {env['silver']} TO map_test_user")
    with db.transaction():
        db.execute("SET LOCAL ROLE map_test_user")
        assert check(db, crm_spec(env), try_insert=False)["ok"]
        for statement, params in (("SELECT mod.propose_mapping(%s)", (Jsonb(crm_spec(env)),)),
                                  ("SELECT mod.run_mapping('anything')", None)):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                with db.transaction():
                    db.execute(statement, params)
