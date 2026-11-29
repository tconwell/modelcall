"""The agent: runs, tools under the data policy, proposals and their review."""

import asyncio
import json
import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


@pytest.fixture
def runner(engine):
    from modelcall.agent import AgentRunner

    r = AgentRunner(engine, name="test-agent")
    r.lease_seconds = 30
    r.poll_seconds = 0.2
    return r


@pytest.fixture
def shop(db):
    """A schema with orders (allow, email denied), customers (metadata) and secrets (deny)."""
    s = f"shop_{uuid.uuid4().hex[:8]}"
    db.execute(f"""
        CREATE SCHEMA {s};
        CREATE TABLE {s}.customers (id int PRIMARY KEY, name text NOT NULL, segment text);
        CREATE TABLE {s}.orders (
            id int PRIMARY KEY,
            customer_id int REFERENCES {s}.customers,
            status text CHECK (status IN ('open', 'shipped', 'cancelled')),
            total numeric(10, 2),
            email text);
        CREATE TABLE {s}.secrets (id int, token text);
        COMMENT ON TABLE {s}.customers IS 'Existing comment';
        INSERT INTO {s}.customers SELECT g, 'Customer ' || g, CASE WHEN g % 2 = 0 THEN 'retail' ELSE 'b2b' END
          FROM generate_series(1, 20) g;
        INSERT INTO {s}.orders SELECT g, 1 + g % 20, (ARRAY['open', 'shipped', 'cancelled'])[1 + g % 3],
                                     g * 2.5, 'person' || g || '@example.com'
          FROM generate_series(1, 120) g;
        ANALYZE {s}.customers, {s}.orders;
    """)
    db.execute("SELECT mod.set_policy(%s, 'allow')", (s,))
    db.execute("SELECT mod.set_policy(%s, 'metadata')", (f"{s}.customers",))
    db.execute("SELECT mod.set_policy(%s, 'deny')", (f"{s}.orders.email",))
    db.execute("SELECT mod.set_policy(%s, 'deny')", (f"{s}.secrets",))
    return s


@pytest.fixture
def start(db, add_model):
    def make(scope: str, script: list, goal: str = "Document the schema.", **params) -> int:
        model = add_model(f"agent_{uuid.uuid4().hex[:8]}", {"script": script, **params})
        extra = params.pop("run", {})
        return one(db, "SELECT mod.agent(%s, ARRAY[%s], %s, %s, %s)",
                   goal, scope, model, extra.get("max_steps", 40), Jsonb(extra.get("budget", {})))
    return make


def run_row(db, run_id):
    cur = db.execute("SELECT * FROM mod.agent_runs WHERE id = %s", (run_id,))
    return dict(zip([c.name for c in cur.description], cur.fetchone()))


def tool_results(db, run_id):
    return [r[0] for r in db.execute(
        "SELECT content FROM mod.agent_steps WHERE run_id = %s AND kind = 'tool_result' ORDER BY seq", (run_id,))]


def call(name, **arguments):
    return {"name": name, "input": arguments}


def comment(s, table, text, column=None):
    payload = {"object": "column" if column else "table", "schema": s, "table": table, "comment": text}
    if column:
        payload["column"] = column
    return call("propose", kind="comment", payload=payload, rationale="observed")


# ----------------------------------------------------------------------------- end to end
async def test_run_proposes_definitions_that_a_reviewer_applies(db, shop, start, runner):
    run_id = start(shop, [
        {"text": "Looking around.", "tool_calls": [call("list_relations")]},
        {"tool_calls": [call("describe", relation=f"{shop}.orders")]},
        {"tool_calls": [call("profile", relation=f"{shop}.orders", column="status"),
                        call("sample", relation=f"{shop}.orders", limit=3)]},
        {"tool_calls": [comment(shop, "orders", "One row per customer order."),
                        comment(shop, "orders", "Order value in the store currency, including tax.", "total")]},
    ], final="Proposed 2 definitions.")

    assert await runner.drain() == 1
    run = run_row(db, run_id)
    assert (run["state"], run["stop_reason"], run["summary"]) == ("done", "finished", "Proposed 2 definitions.")
    assert run["steps"] == 5 and run["input_tokens"] == 500 and run["output_tokens"] == 100
    assert not any(r["is_error"] for r in tool_results(db, run_id))

    listing = tool_results(db, run_id)[0]["content"]
    assert f"{shop}.orders" in listing and f"{shop}.secrets" not in listing
    profile = tool_results(db, run_id)[2]["content"]
    assert "most_common" in profile and "shipped" in profile

    proposals = db.execute("SELECT id, target, status, payload FROM mod.proposals WHERE run_id = %s ORDER BY id",
                           (run_id,)).fetchall()
    assert [(p[1], p[2]) for p in proposals] == [(f"table:{shop}.orders", "proposed"),
                                                 (f"column:{shop}.orders.total", "proposed")]
    preview = one(db, "SELECT mod.preview(%s)", proposals[1][0])
    assert preview["before"] is None and preview["stale"] is False
    assert preview["sql"] == f"COMMENT ON COLUMN {shop}.orders.total IS 'Order value in the store currency, including tax.'"

    assert one(db, "SELECT mod.approve_run(%s)", run_id) == 2
    applied = db.execute("SELECT status FROM mod.apply_run(%s)", (run_id,)).fetchall()
    assert applied == [("applied",), ("applied",)]
    assert one(db, "SELECT obj_description(%s::regclass, 'pg_class')", f"{shop}.orders") == "One row per customer order."
    assert one(db, "SELECT col_description(%s::regclass, 4)", f"{shop}.orders").startswith("Order value")
    events = [e[0] for e in db.execute(
        "SELECT event FROM mod.proposal_events WHERE proposal_id = %s ORDER BY id", (proposals[0][0],))]
    assert events == ["proposed", "approved", "applied"]

    trace = db.execute("SELECT kind, tool, summary FROM mod.agent_trace(%s)", (run_id,)).fetchall()
    assert trace[0][0] == "assistant" and "list_relations" in trace[0][2]
    assert one(db, "SELECT proposals FROM mod.agent_status WHERE id = %s", run_id) == 2


# ---------------------------------------------------------------------------- tools & policy
@pytest.fixture
def toolbox(engine, shop):
    from modelcall.agent_tools import Toolbox

    return Toolbox(engine.pool, {"id": 0, "lease_token": None, "scope": [shop]})


async def test_denied_objects_do_not_exist_for_the_agent(toolbox, shop):
    content, error = await toolbox.call("describe", {"relation": f"{shop}.secrets"})
    assert error and "no relation" in content
    content, error = await toolbox.call("describe", {"relation": f"{shop}.orders"})
    assert not error and '"email"' not in content and '"hidden_columns": 1' in content
    content, error = await toolbox.call("profile", {"relation": f"{shop}.orders", "column": "email"})
    assert error


async def test_metadata_tables_share_structure_but_no_values(toolbox, shop):
    content, error = await toolbox.call("sample", {"relation": f"{shop}.customers"})
    assert error and "not shared" in content
    content, error = await toolbox.call("profile", {"relation": f"{shop}.customers", "column": "segment"})
    assert not error and "null_fraction" in content and "retail" not in content
    content, error = await toolbox.call("query", {"sql": f"SELECT segment FROM {shop}.customers"})
    assert error and "not shared" in content
    content, error = await toolbox.call("describe", {"relation": f"{shop}.customers"})
    assert not error and "Existing comment" in content and "PRIMARY KEY" in content


@pytest.fixture
def ledger(db):
    """A schema left at the default policy, metadata: modelcall_agent has no USAGE on it."""
    s = f"ledger_{uuid.uuid4().hex[:8]}"
    db.execute(f"""
        CREATE SCHEMA {s};
        CREATE TABLE {s}.accounts (id int PRIMARY KEY, name text);
        CREATE TABLE {s}.entries (id int PRIMARY KEY, account_id int, amount numeric, secret text);
        COMMENT ON COLUMN {s}.entries.account_id IS 'joins to accounts';
        INSERT INTO {s}.accounts SELECT g, 'a' || g FROM generate_series(1, 10) g;
        INSERT INTO {s}.entries SELECT g, CASE WHEN g <= 45 THEN 1 + g % 10 ELSE 99 END, g, 'x'
          FROM generate_series(1, 50) g;
        ANALYZE {s}.accounts, {s}.entries;
    """)
    db.execute("SELECT mod.set_policy(%s, 'metadata')", (s,))
    db.execute("SELECT mod.set_policy(%s, 'deny')", (f"{s}.entries.secret",))
    yield s
    db.execute("DELETE FROM mod.policies WHERE schema_name = %s", (s,))


async def test_metadata_schemas_are_described_and_joins_counted_without_values(engine, db, ledger):
    from modelcall.agent_tools import Toolbox

    box = Toolbox(engine.pool, {"id": 0, "lease_token": None, "scope": [ledger]})
    assert not one(db, "SELECT has_schema_privilege('modelcall_agent', %s, 'USAGE')", ledger)
    content, error = await box.call("describe", {"relation": f"{ledger}.entries"})
    assert not error and "joins to accounts" in content and '"hidden_columns": 1' in content
    content, error = await box.call("profile", {"relation": f"{ledger}.entries", "column": "account_id"})
    assert not error and '"policy": "metadata"' in content

    relationship = {"from": f"{ledger}.entries", "columns": ["account_id"], "to": f"{ledger}.accounts",
                    "ref_columns": ["id"]}
    content, error = await box.call("check_relationship", relationship)
    assert not error
    assert json.loads(content) == {"from": f"{ledger}.entries", "to": f"{ledger}.accounts", "rows_checked": 50,
                                   "orphans": 5, "distinct_orphan_keys": 1, "sampled": False}
    content, error = await box.call("query", {"sql": f"SELECT count(*) FROM {ledger}.entries"})
    assert error and "permission denied" in content and "check_relationship" in content
    # The counting function is the engine's: the agent's own SQL cannot reach it.
    content, error = await box.call("query", {"sql": "SELECT mod._agent_relationship_check('{}', ARRAY['x'])"})
    assert error and "permission denied" in content
    # Deny and scope still hold.
    content, error = await box.call("check_relationship", {**relationship, "columns": ["secret"]})
    assert error and "unknown column" in content
    content, error = await box.call("check_relationship", {**relationship, "to": "pg_catalog.pg_class",
                                                           "ref_columns": ["oid"]})
    assert error and "outside this run" in content


async def test_allowed_tables_can_be_sampled_and_queried(toolbox, shop):
    content, error = await toolbox.call("sample", {"relation": f"{shop}.orders", "limit": 2})
    assert not error and "email" not in content and '"status"' in content
    content, error = await toolbox.call("query", {"sql": f"SELECT status, count(*) FROM {shop}.orders GROUP BY 1;"})
    assert not error and "shipped" in content
    content, error = await toolbox.call("query", {"sql": f"SELECT email FROM {shop}.orders"})
    assert error and "permission denied" in content
    content, error = await toolbox.call("query", {"sql": "SELECT g FROM generate_series(1, 500) g"})
    assert not error and '"truncated": true' in content


async def test_query_is_read_only_and_single_statement(toolbox, shop):
    for statement in (f"DELETE FROM {shop}.orders", f"SELECT 1; DELETE FROM {shop}.orders",
                      f"WITH d AS (DELETE FROM {shop}.orders RETURNING 1) SELECT * FROM d"):
        content, error = await toolbox.call("query", {"sql": statement})
        assert error, statement
    content, error = await toolbox.call("query", {"sql": "SELECT pg_sleep(30)"})
    assert error and "cancelled" in content


async def test_scope_is_enforced(toolbox, db):
    content, error = await toolbox.call("describe", {"relation": "mod.calls"})
    assert error
    content, error = await toolbox.call("list_relations", {"schema": "mod"})
    assert error and "not in scope" in content
    content, error = await toolbox.call("describe", {"relation": "orders"})
    assert error  # unqualified names are not resolved through search_path


async def test_tool_arguments_are_validated(toolbox, shop):
    content, error = await toolbox.call("sample", {"relation": f"{shop}.orders", "limit": 500})
    assert error and "invalid arguments" in content
    content, error = await toolbox.call("drop_table", {})
    assert error and "unknown tool" in content


# ------------------------------------------------------------------------------- proposals
async def test_invalid_proposals_are_reported_to_the_agent(db, shop, start, runner):
    run_id = start(shop, [{"tool_calls": [
        comment("public", "anything", "Out of scope."),
        comment(shop, "orders", "No such column.", "nope"),
        comment(shop, "customers", "Existing comment"),
        comment(shop, "secrets", "Denied table."),
        comment(shop, "orders", "First take.", "status"),
    ]}, {"tool_calls": [comment(shop, "orders", "Second take.", "status")]}])
    await runner.drain()

    results = tool_results(db, run_id)
    assert [r["is_error"] for r in results] == [True, True, True, True, False, False]
    assert "outside this run's scope" in results[0]["content"]
    assert "already the current comment" in results[2]["content"]
    assert "no such object" in results[3]["content"]
    statuses = db.execute("SELECT payload ->> 'comment', status FROM mod.proposals WHERE run_id = %s ORDER BY id",
                          (run_id,)).fetchall()
    assert statuses == [("First take.", "superseded"), ("Second take.", "proposed")]


async def test_apply_refuses_stale_proposals_unless_forced(db, shop, start, runner):
    run_id = start(shop, [{"tool_calls": [comment(shop, "customers", "One row per customer account.")]}])
    await runner.drain()
    pid = one(db, "SELECT id FROM mod.proposals WHERE run_id = %s", run_id)
    with pytest.raises(psycopg.errors.RaiseException, match="approve it first"):
        db.execute("SELECT mod.apply(%s)", (pid,))
    db.execute("SELECT mod.approve(%s)", (pid,))
    db.execute(f"COMMENT ON TABLE {shop}.customers IS 'Edited by a person meanwhile'")
    assert one(db, "SELECT mod.apply(%s)", pid) == "failed"
    assert one(db, "SELECT error FROM mod.proposals WHERE id = %s", pid).startswith("stale")
    assert one(db, "SELECT mod.apply(%s, force => true)", pid) == "applied"
    assert one(db, "SELECT obj_description(%s::regclass, 'pg_class')", f"{shop}.customers") == "One row per customer account."


async def test_rejected_proposals_cannot_be_applied(db, shop, start, runner):
    run_id = start(shop, [{"tool_calls": [comment(shop, "orders", "Some text.")]}])
    await runner.drain()
    pid = one(db, "SELECT id FROM mod.proposals WHERE run_id = %s", run_id)
    db.execute("SELECT mod.reject(%s, 'too vague')", (pid,))
    with pytest.raises(psycopg.errors.RaiseException, match="rejected"):
        db.execute("SELECT mod.apply(%s)", (pid,))


# ------------------------------------------------------------------------------ run control
async def test_max_steps_stops_the_run(db, shop, start, runner):
    run_id = start(shop, [{"text": f"look {i}", "tool_calls": [call("list_relations")]} for i in range(10)],
                   run={"max_steps": 2})
    await runner.drain()
    run = run_row(db, run_id)
    assert (run["state"], run["stop_reason"], run["steps"]) == ("done", "max_steps", 2)


async def test_budget_stops_the_run(db, shop, start, runner):
    run_id = start(shop, [{"tool_calls": [call("list_relations")]} for _ in range(10)], run={"budget": {"max_tokens": 150}})
    await runner.drain()
    run = run_row(db, run_id)
    assert (run["state"], run["stop_reason"], run["steps"]) == ("done", "budget", 2)
    assert "budget reached" in run["error"]


async def test_cancel_a_queued_run(db, shop, start, runner):
    run_id = start(shop, [])
    assert one(db, "SELECT mod.agent_cancel(%s)", run_id) == "cancelled"
    assert await runner.drain() == 0
    assert run_row(db, run_id)["stop_reason"] == "cancelled"


async def test_cancel_a_running_run(db, shop, start, runner):
    run_id = start(shop, [{"tool_calls": [call("list_relations")]} for _ in range(50)], delay=0.2)
    task = asyncio.create_task(runner.run_once())
    while one(db, "SELECT steps FROM mod.agent_runs WHERE id = %s", run_id) < 1:
        await asyncio.sleep(0.05)
    db.execute("SELECT mod.agent_cancel(%s)", (run_id,))
    await asyncio.wait_for(task, 10)
    run = run_row(db, run_id)
    assert (run["state"], run["stop_reason"]) == ("cancelled", "cancelled") and run["steps"] < 5


async def test_a_crashed_run_resumes_without_duplicating_proposals(db, shop, start, engine):
    from modelcall.agent import AgentRunner

    run_id = start(shop, [
        {"tool_calls": [comment(shop, "orders", "One row per order.")]},
        {"tool_calls": [comment(shop, "orders", "Order status.", "status")]},
    ], final="Finished.", delay=0.3)
    crashed = AgentRunner(engine, name="crashes")
    task = asyncio.create_task(crashed.run_once())
    while one(db, "SELECT count(*) FROM mod.proposals WHERE run_id = %s", run_id) < 1:
        await asyncio.sleep(0.05)
    task.cancel()  # the worker dies while waiting for the model's second turn
    await asyncio.gather(task, return_exceptions=True)
    db.execute("UPDATE mod.agent_runs SET lease_until = now() - interval '1 second' WHERE id = %s", (run_id,))

    survivor = AgentRunner(engine, name="survivor")
    assert await survivor.drain() == 1
    run = run_row(db, run_id)
    assert (run["state"], run["summary"], run["worker"]) == ("done", "Finished.", "survivor")
    targets = [r[0] for r in db.execute("SELECT target FROM mod.proposals WHERE run_id = %s ORDER BY id", (run_id,))]
    assert targets == [f"table:{shop}.orders", f"column:{shop}.orders.status"]
    seqs = [r[0] for r in db.execute("SELECT seq FROM mod.agent_steps WHERE run_id = %s ORDER BY seq", (run_id,))]
    assert seqs == list(range(1, len(seqs) + 1)) and len(seqs) == 5  # 3 turns + 2 results


async def test_a_stale_runner_cannot_write(db, shop, start, runner):
    run_id = start(shop, [])
    token = one(db, "SELECT lease_token FROM mod.claim_agent_run('1 minute', 'a')")
    db.execute("UPDATE mod.agent_runs SET lease_until = now() - interval '1 second' WHERE id = %s", (run_id,))
    one(db, "SELECT lease_token FROM mod.claim_agent_run('1 minute', 'b')")
    with pytest.raises(psycopg.errors.LockNotAvailable):
        db.execute("SELECT mod._agent_step(%s, %s, 'assistant', '{}')", (run_id, token))
    db.execute("SELECT mod.agent_cancel(%s)", (run_id,))


async def test_provider_errors_fail_the_run(db, shop, start, runner):
    run_id = start(shop, [], fail="auth_error")
    await runner.drain()
    run = run_row(db, run_id)
    assert (run["state"], run["stop_reason"]) == ("failed", "error") and "auth_error" in run["error"]


def test_agent_validates_its_arguments(db, shop):
    with pytest.raises(psycopg.errors.RaiseException, match="unknown schema"):
        db.execute("SELECT mod.agent('x', ARRAY['no_such_schema'])")
    with pytest.raises(psycopg.errors.RaiseException, match="scope"):
        db.execute("SELECT mod.agent('x', ARRAY[]::text[])")


def test_only_admins_start_runs_and_only_reviewers_decide(db, shop):
    db.execute("""DO $$ BEGIN
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'agent_test_user') THEN CREATE ROLE agent_test_user; END IF;
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'agent_test_reviewer') THEN CREATE ROLE agent_test_reviewer; END IF;
        END $$""")
    db.execute("GRANT modelcall_user TO agent_test_user, agent_test_reviewer")
    db.execute("GRANT modelcall_reviewer TO agent_test_reviewer")
    pid = one(db, """INSERT INTO mod.proposals (kind, target, payload)
                     VALUES ('comment', %s, %s) RETURNING id""",
              f"table:{shop}.orders", Jsonb({"object": "table", "schema": shop, "table": "orders", "comment": "x"}))
    with db.transaction():
        db.execute("SET LOCAL ROLE agent_test_user")
        for statement in ("SELECT mod.agent('x', ARRAY['public'])", f"SELECT mod.approve({pid})",
                          f"SELECT mod.set_policy('public', 'allow')"):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                with db.transaction():
                    db.execute(statement)
        assert one(db, "SELECT count(*) FROM mod.proposals WHERE id = %s", pid) == 1  # but can read them
    with db.transaction():
        db.execute("SET LOCAL ROLE agent_test_reviewer")
        db.execute("SELECT mod.approve(%s)", (pid,))
        # applying runs with the reviewer's own privileges: not the table owner, so it fails cleanly
        assert one(db, "SELECT mod.apply(%s)", pid) == "failed"
    assert "owner" in one(db, "SELECT error FROM mod.proposals WHERE id = %s", pid)


async def test_agent_checks_transforms_and_proposes_new_kinds(db, runner, start, shop):
    phone = {"fn": "upper", "args": ["$value"]}
    run_id = start(shop, [
        {"tool_calls": [call("check_transform", expression=phone, column=f"{shop}.orders.status"),
                        call("check_transform", expression=phone, column=f"{shop}.orders.email")]},
        {"tool_calls": [
            call("propose", kind="transform", rationale="statuses in upper case",
                 payload={"name": f"{shop}_upper", "expression": phone, "column": f"{shop}.orders.status"}),
            call("propose", kind="quality_rule", rationale="three statuses",
                 payload={"name": f"{shop}_status", "schema": shop, "table": "orders", "column": "status",
                          "rule": "accepted_values", "params": {"values": ["open", "shipped", "cancelled"]}}),
            call("propose", kind="sensitivity", rationale="names a person",
                 payload={"schema": shop, "table": "customers", "column": "name", "class": "pii"})]},
    ])
    await runner.drain()
    checked, denied, *proposed = tool_results(db, run_id)
    assert not checked["is_error"] and '"changed": 3' in checked["content"]
    assert denied["is_error"] or '"ok": false' in denied["content"]  # email is denied by policy
    assert all(not p["is_error"] for p in proposed), proposed
    kinds = {r[0] for r in db.execute("SELECT kind FROM mod.proposals WHERE run_id = %s", (run_id,)).fetchall()}
    assert kinds == {"transform", "quality_rule", "sensitivity"}
