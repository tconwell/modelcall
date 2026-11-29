"""Tasks attached to tables: capture triggers, the worker, leases, retries and budgets."""

import asyncio
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path

import psycopg
import pytest
from psycopg.types.json import Jsonb

ROOT = Path(__file__).resolve().parent.parent
LABELS = "mod.enum_of('billing', 'bug')"


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


@pytest.fixture
def worker(engine):
    from modelcall.worker import Worker

    w = Worker(engine, name="test")
    w.lease_seconds = 30
    w.poll_seconds = 0.2
    w.retry_base_seconds = 0
    return w


@pytest.fixture
def tickets(db, add_model):
    """Creates a tickets table and a task on a fake model; detaches everything afterwards.

Row bodies include the table name, so other tests' identical inputs are not cache hits.

    Every write to `category` is logged in <table>_writes, to count result writes.
    """
    made = []

    def make(rows: int = 0, params: dict | None = None, labels: str = LABELS) -> tuple[str, str]:
        name = f"t_{uuid.uuid4().hex[:8]}"
        model = add_model(f"m_{name}", params or {"responses": {"refund": "billing", "crash": "bug"}})
        db.execute(f"SELECT mod.create_task('{name}', 'Classify the ticket.', {labels}, '{model}')")
        db.execute(f"""
            CREATE TABLE {name} (id int PRIMARY KEY, body text, note text, category text);
            CREATE TABLE {name}_writes (id int, category text);
            CREATE FUNCTION {name}_log() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN INSERT INTO {name}_writes VALUES (NEW.id, NEW.category); RETURN NULL; END $$;
            CREATE TRIGGER log_writes AFTER UPDATE OF category ON {name}
                FOR EACH ROW EXECUTE FUNCTION {name}_log();
        """)
        if rows:
            db.execute(f"""INSERT INTO {name} (id, body)
                           SELECT g, CASE WHEN mod(g, 2) = 0 THEN 'refund ' ELSE 'crash ' END || g || ' ' || %s::text
                             FROM generate_series(1, %s) g""", (name, rows))
        made.append(name)
        return name, model

    yield make
    for name in made:
        for (attachment,) in db.execute("SELECT id FROM mod.attachments WHERE source = %s::regclass", (name,)):
            db.execute("SELECT mod.detach(task, source) FROM mod.attachments WHERE id = %s", (attachment,))


def attach(db, table, output="category", **kwargs):
    args = "".join(f", {k} => %s" for k in kwargs)
    values = [Jsonb(v) if isinstance(v, dict) else v for v in kwargs.values()]
    return one(db, f"SELECT mod.attach(%s, %s, 'body', %s{args})", table, table, output, *values)


def work_states(db, attachment):
    return dict(db.execute(
        "SELECT state, count(*) FROM mod.work WHERE attachment_id = %s GROUP BY state", (attachment,)).fetchall())


def spent_calls(db, attachment):
    return one(db, "SELECT count(*) FROM mod.calls WHERE source = %s AND cached_from IS NULL",
               f"attachment:{attachment}")


# --------------------------------------------------------------------- backfill
async def test_drain_keeps_going_while_it_makes_progress(worker, monkeypatch):
    # `worker --once` used to give up after a fixed time even while it was still processing.
    rounds = []

    async def run_once():
        rounds.append(1)
        await asyncio.sleep(0.05)
        return 1 if len(rounds) <= 6 else 0

    monkeypatch.setattr(worker, "run_once", run_once)
    assert await worker.drain(wait_for_leases=False, timeout=0.2) == 6


async def test_backfill_fills_every_row_once(db, tickets, worker):
    table, _ = tickets(rows=300)
    attachment = attach(db, table)
    assert work_states(db, attachment) == {"pending": 300}

    assert await worker.drain() == 300
    assert one(db, f"SELECT count(*) FROM {table} WHERE category = CASE WHEN mod(id, 2) = 0 THEN 'billing' ELSE 'bug' END") == 300
    assert one(db, f"SELECT count(*) FROM {table}_writes") == 300  # one write per row
    assert work_states(db, attachment) == {"done": 300}
    status = db.execute("""SELECT state, items, done, calls, cache_hits FROM mod.job_status
                            WHERE source = %s AND kind = 'backfill'""", (table,)).fetchone()
    assert status == ("done", 300, 300, 300, 0)
    task_version = one(db, "SELECT DISTINCT task_version FROM mod.work WHERE attachment_id = %s", attachment)
    assert task_version == 1


async def test_backfill_skips_rows_already_done_and_reprocess(db, tickets, worker):
    table, _ = tickets(rows=10)
    attach(db, table)
    await worker.drain()
    assert one(db, "SELECT mod.backfill(%s, %s)", table, table) == 0
    assert one(db, "SELECT mod.backfill(%s, %s, reprocess => true)", table, table) == 10
    await worker.drain()
    # Reprocessed results come from the cache and rewrite the same values.
    assert one(db, f"SELECT count(*) FROM {table} WHERE category IS NULL") == 0
    assert one(db, "SELECT cache_hits FROM mod.job_status WHERE source = %s ORDER BY job DESC LIMIT 1", table) == 10


# --------------------------------------------------------------- kill and resume
async def test_resume_after_killing_the_worker_without_duplicate_writes(db, tickets, worker, database_url):
    table, model = tickets(rows=300, params={
        "responses": {"refund": "billing", "crash": "bug"}, "delay": 0.05, "max_concurrency": 4})
    attachment = attach(db, table)

    env = dict(os.environ, MODELCALL_WORKER_LEASE_SECONDS="2", MODELCALL_WORKER_BATCH_SIZE="20",
               MODELCALL_WORKER_POLL_SECONDS="0.5")
    proc = subprocess.Popen([sys.executable, "-m", "modelcall", "worker"], cwd=ROOT, env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        deadline = time.time() + 60
        # Stop it mid-batch: some results written, some items claimed and in flight.
        while (one(db, f"SELECT count(*) FROM {table}_writes") < 60
               or one(db, "SELECT count(*) FROM mod.work WHERE attachment_id = %s AND state = 'running'", attachment) == 0):
            if proc.poll() is not None:
                pytest.fail("worker exited early: " + proc.stderr.read().decode(errors="replace"))
            if time.time() > deadline:
                pytest.fail("worker made no progress")
            await asyncio.sleep(0.05)
    finally:
        proc.kill()  # abrupt: no release, no completion of the batch in flight
        proc.wait()
        proc.stderr.close()

    written_before = one(db, f"SELECT count(*) FROM {table}_writes")
    assert written_before < 300, "the worker finished before it was killed"
    assert one(db, "SELECT count(*) FROM mod.work WHERE attachment_id = %s AND state = 'running'", attachment) > 0

    await worker.drain()  # reclaims the dead worker's items once their 2 s leases expire

    assert one(db, f"SELECT count(*) FROM {table} WHERE category IS NULL") == 0
    duplicates = db.execute(f"SELECT id FROM {table}_writes GROUP BY id HAVING count(*) > 1").fetchall()
    assert duplicates == []
    assert one(db, f"SELECT count(*) FROM {table}_writes") == 300
    assert work_states(db, attachment) == {"done": 300}
    # Delivery is at-least-once: items in flight at the kill were claimed again,
    # and calls the dead worker finished were served from the cache.
    assert one(db, "SELECT count(*) FROM mod.work WHERE attachment_id = %s AND attempts > 1", attachment) > 0
    assert spent_calls(db, attachment) <= 300 + 20


async def test_an_expired_lease_holder_cannot_write(db, tickets, worker):
    table, _ = tickets(rows=1)
    attachment = attach(db, table)
    [(work_id, input_hash, token)] = db.execute(
        "SELECT work_id, input_hash, lease_token FROM mod.claim_work(10, '200 milliseconds', 'slow')").fetchall()
    await asyncio.sleep(0.4)
    await worker.drain()
    assert one(db, f"SELECT category FROM {table}") == "bug"

    # The first claimant comes back late with a different answer: it is dropped.
    db.execute("CALL mod.complete_work(%s, %s)", (token, Jsonb([{
        "id": work_id, "attachment_id": attachment, "input_hash": input_hash, "status": "ok", "output": "billing"}])))
    assert one(db, f"SELECT category FROM {table}") == "bug"
    assert one(db, f"SELECT count(*) FROM {table}_writes") == 1


# ------------------------------------------------------------- change capture
async def test_source_updates_reenqueue_but_other_columns_do_not(db, tickets, worker):
    table, _ = tickets(rows=4)
    attachment = attach(db, table)
    await worker.drain()
    calls = spent_calls(db, attachment)

    db.execute(f"UPDATE {table} SET note = 'seen' WHERE id = 1")
    assert work_states(db, attachment) == {"done": 4}

    db.execute(f"UPDATE {table} SET body = 'refund for ticket 1' WHERE id = 1")
    assert work_states(db, attachment) == {"done": 3, "pending": 1}
    assert await worker.drain() == 1
    assert one(db, f"SELECT category FROM {table} WHERE id = 1") == "billing"
    assert spent_calls(db, attachment) == calls + 1

    db.execute(f"INSERT INTO {table} (id, body) VALUES (99, 'crash on save')")
    assert await worker.drain() == 1
    assert one(db, f"SELECT category FROM {table} WHERE id = 99") == "bug"


async def test_worker_writes_do_not_reenqueue(db, tickets, worker):
    table, _ = tickets(rows=20)
    # The input reads the output column, so the worker's own write changes it.
    attachment = one(db, "SELECT mod.attach(%s, %s, $$body || coalesce(category, '')$$, 'category')", table, table)
    assert await worker.drain() == 20
    assert work_states(db, attachment) == {"done": 20}
    assert await worker.run_once() == 0
    assert spent_calls(db, attachment) == 20

    # A user writing the same column is a real change and is processed again.
    db.execute(f"UPDATE {table} SET category = 'billing' WHERE id = 1")
    assert work_states(db, attachment) == {"done": 19, "pending": 1}


async def test_a_change_during_processing_wins(db, tickets, worker, monkeypatch):
    table, _ = tickets(rows=1)  # 'crash 1'
    attachment = attach(db, table)
    process = worker._process

    async def edit_while_processing(items):
        results = await process(items)
        db.execute(f"UPDATE {table} SET body = 'refund please' WHERE id = 1")
        return results

    monkeypatch.setattr(worker, "_process", edit_while_processing)
    await worker.run_once()
    assert one(db, f"SELECT category FROM {table}") is None  # stale result not written
    monkeypatch.undo()
    await worker.drain()
    assert one(db, f"SELECT category FROM {table}") == "billing"
    assert one(db, f"SELECT count(*) FROM {table}_writes") == 1


async def test_without_watch_a_stale_result_is_redone(db, tickets, worker, monkeypatch):
    table, _ = tickets(rows=1)
    attachment = attach(db, table, watch=False)
    process = worker._process

    async def edit_while_processing(items):
        results = await process(items)
        db.execute(f"UPDATE {table} SET body = 'refund please' WHERE id = 1")
        return results

    monkeypatch.setattr(worker, "_process", edit_while_processing)
    await worker.run_once()
    monkeypatch.undo()
    assert work_states(db, attachment) == {"pending": 1}
    await worker.drain()
    assert one(db, f"SELECT category FROM {table}") == "billing"

    db.execute(f"INSERT INTO {table} (id, body) VALUES (2, 'crash')")  # not watched
    assert await worker.run_once() == 0
    assert one(db, "SELECT mod.backfill(%s, %s)", table, table) == 1


# --------------------------------------------------------------------- deletes
async def test_deleted_source_rows(db, tickets, worker, monkeypatch):
    table, _ = tickets(rows=6)
    attachment = attach(db, table, output=f"public.{table}_results")
    results = f"public.{table}_results"

    db.execute(f"DELETE FROM {table} WHERE id = 1")  # before processing: dequeued, never called
    assert work_states(db, attachment) == {"pending": 5}

    process = worker._process

    async def delete_while_processing(items):
        out = await process(items)
        db.execute(f"DELETE FROM {table} WHERE id = 2")
        return out

    monkeypatch.setattr(worker, "_process", delete_while_processing)
    await worker.run_once()
    monkeypatch.undo()
    assert sorted(r[0] for r in db.execute(f"SELECT id FROM {results}")) == [3, 4, 5, 6]
    assert spent_calls(db, attachment) == 5

    db.execute(f"DELETE FROM {table} WHERE id = 3")  # after processing: result removed
    assert sorted(r[0] for r in db.execute(f"SELECT id FROM {results}")) == [4, 5, 6]
    assert work_states(db, attachment) == {"done": 3}


async def test_deleted_rows_without_watch_are_dropped_at_claim(db, tickets, worker):
    table, _ = tickets(rows=3)
    attachment = attach(db, table, watch=False)
    db.execute(f"DELETE FROM {table} WHERE id = 1")
    assert work_states(db, attachment) == {"pending": 3}
    assert await worker.drain() == 2
    assert work_states(db, attachment) == {"done": 2}
    assert spent_calls(db, attachment) == 2


# ----------------------------------------------------------------------- budgets
async def test_budget_stops_processing(db, tickets, worker):
    table, _ = tickets(rows=100)
    attachment = attach(db, table, budget={"max_calls": 20})
    await worker.drain()
    assert spent_calls(db, attachment) == 20
    assert one(db, f"SELECT count(*) FROM {table} WHERE category IS NOT NULL") == 20
    state, reason = db.execute("SELECT state, paused_reason FROM mod.job_status WHERE source = %s AND kind = 'backfill'",
                               (table,)).fetchone()
    assert (state, reason) == ("paused", "budget: max_calls 20 reached")
    assert await worker.run_once() == 0

    db.execute("SELECT mod.resume(%s, %s, budget => '{\"max_calls\": 30}')", (table, table))
    await worker.drain()
    assert spent_calls(db, attachment) == 30
    assert one(db, "SELECT state FROM mod.attachments WHERE id = %s", attachment) == "paused"


async def test_usd_budget(db, tickets, worker):
    # The fake model reports about 150 input tokens per call: about $1.50 per call at this price.
    table, model = tickets(rows=50, params={"responses": {"refund": "billing", "crash": "bug"},
                                            "pricing": {"input_per_mtok": 10000, "output_per_mtok": 0}})
    worker.batch_size = 5
    attachment = attach(db, table, budget={"max_usd": 10})
    await worker.drain()
    calls, usd = db.execute("SELECT spent_calls, spent_usd FROM mod.attachments WHERE id = %s", (attachment,)).fetchone()
    assert usd >= 10 and calls < 50
    assert usd - 10 <= 5 * usd / calls  # overshoot is bounded by one batch in flight
    assert one(db, "SELECT state FROM mod.attachments WHERE id = %s", attachment) == "paused"


def test_usd_budget_needs_pricing(db, tickets):
    table, _ = tickets(rows=1)
    with pytest.raises(psycopg.errors.RaiseException, match="max_usd needs prices"):
        attach(db, table, budget={"max_usd": 5})


# ----------------------------------------------------------- retries and errors
async def test_retryable_errors_back_off_and_retry(db, tickets, worker, monkeypatch):
    monkeypatch.setattr(worker.engine.settings, "max_retries", 0)
    table, _ = tickets(rows=1, params={"fail": "rate_limited", "fail_times": 3, "responses": {"crash": "bug"}})
    attachment = attach(db, table)
    await worker.drain()
    assert one(db, f"SELECT category FROM {table}") == "bug"
    assert db.execute("SELECT state, attempts FROM mod.work WHERE attachment_id = %s",
                      (attachment,)).fetchone() == ("done", 4)


async def test_attempts_are_capped(db, tickets, worker, monkeypatch):
    monkeypatch.setattr(worker.engine.settings, "max_retries", 0)
    worker.max_attempts = 2
    table, _ = tickets(rows=1, params={"fail": "timeout"})
    attachment = attach(db, table)
    await worker.drain()
    assert db.execute("SELECT state, outcome, error_code, attempts FROM mod.work WHERE attachment_id = %s",
                      (attachment,)).fetchone() == ("failed", "error", "timeout", 2)


async def test_invalid_output_fails_without_writing(db, tickets, worker):
    table, _ = tickets(rows=2, params={"responses": {"refund": "billing", "crash": "feature"}})
    attachment = attach(db, table)
    await worker.drain()
    assert db.execute(f"SELECT id, category FROM {table} ORDER BY id").fetchall() == [(1, None), (2, "billing")]
    row = db.execute("SELECT state, outcome, error_code, attempts FROM mod.work WHERE attachment_id = %s AND state = 'failed'",
                     (attachment,)).fetchone()
    assert row == ("failed", "invalid", "invalid_output", 1)
    failed, last_error = db.execute("SELECT failed, last_error FROM mod.job_status WHERE source = %s AND kind = 'backfill'",
                                    (table,)).fetchone()
    assert failed == 1 and last_error.startswith("invalid_output:")
    # Failed rows are retried by the next backfill.
    assert one(db, "SELECT mod.backfill(%s, %s)", table, table) == 1


# --------------------------------------------------------------------- outputs
async def test_typed_column_and_side_table_outputs(db, tickets, worker, add_model):
    table, _ = tickets(rows=0)
    model = add_model(f"m_{table}_flag", {"responses": {"cancel": True, "thanks": False, "???": None}})
    db.execute(f"""SELECT mod.create_task('{table}_flag', 'Does the customer want to cancel?',
                                           '{{"type": "boolean"}}', '{model}', allow_abstain => true)""")
    db.execute(f"ALTER TABLE {table} ADD COLUMN wants_cancel boolean")
    db.execute(f"INSERT INTO {table} (id, body) VALUES (1, 'I will cancel'), (2, 'thanks!'), (3, '???'), (4, NULL)")
    db.execute(f"""SELECT mod.create_task('{table}_flag2', 'Does the customer want to cancel?',
                                           '{{"type": "boolean"}}', '{model}', allow_abstain => true)""")
    flag = one(db, "SELECT mod.attach(%s, %s, 'body', 'wants_cancel')", f"{table}_flag", table)
    await worker.drain()
    side = one(db, "SELECT mod.attach(%s, %s, 'body', %s)", f"{table}_flag2", table, f"public.{table}_flags")
    await worker.drain()

    assert db.execute(f"SELECT id, wants_cancel FROM {table} ORDER BY id").fetchall() == [
        (1, True), (2, False), (3, None), (4, None)]
    assert db.execute(f"SELECT id, value, outcome FROM {table}_flags ORDER BY id").fetchall() == [
        (1, True, "ok"), (2, False, "ok"), (3, None, "abstain")]
    outcomes = dict(db.execute("SELECT outcome, count(*) FROM mod.work WHERE attachment_id = %s GROUP BY 1",
                               (flag,)).fetchall())
    assert outcomes == {"ok": 2, "abstain": 1, "skipped": 1}
    assert spent_calls(db, side) == 0  # the second attachment was served from the cache

    db.execute(f"UPDATE {table} SET body = NULL WHERE id = 1")  # NULL input clears the result
    await worker.drain()
    assert one(db, f"SELECT wants_cancel FROM {table} WHERE id = 1") is None
    assert one(db, f"SELECT count(*) FROM {table}_flags WHERE id = 1") == 0


# --------------------------------------------------------------- notifications
async def test_notify_wakes_a_waiting_worker(db, tickets, worker):
    table, _ = tickets(rows=0)
    attach(db, table)
    worker.poll_seconds = 30
    stop = asyncio.Event()
    running = asyncio.create_task(worker.run(stop))
    try:
        await asyncio.sleep(0.5)  # let it go idle and LISTEN
        db.execute(f"INSERT INTO {table} (id, body) VALUES (1, 'refund')")
        deadline = time.time() + 10
        while one(db, f"SELECT category FROM {table}") is None:
            assert time.time() < deadline, "the worker did not wake up"
            await asyncio.sleep(0.05)
    finally:
        stop.set()
        await asyncio.wait_for(running, 5)


# ----------------------------------------------------- attach, privileges, estimate
def test_attach_validates_its_arguments(db, tickets):
    table, _ = tickets()
    cases = [
        ("SELECT mod.attach(%s, %s, 'nope', 'category')", "invalid input expression"),
        ("SELECT mod.attach(%s, %s, 'body; DROP TABLE x', 'category')", 'must not contain ";"'),
        ("SELECT mod.attach(%s, %s, 'body', 'missing')", "has no column missing"),
        ("SELECT mod.attach(%s, %s, 'body', 'id')", "cannot be part of the primary key"),
        ("SELECT mod.attach(%s, %s, 'body', 'category', budget => '{\"max_dollars\": 1}')", "budget takes"),
    ]
    for query, message in cases:
        with pytest.raises(psycopg.errors.RaiseException, match=message):
            db.execute(query, (table, table))
    db.execute("CREATE TABLE IF NOT EXISTS no_pk (body text, category text)")
    with pytest.raises(psycopg.errors.RaiseException, match="no primary key"):
        db.execute("SELECT mod.attach(%s, 'no_pk', 'body', 'category')", (table,))


async def test_unprivileged_writers_enqueue_through_the_trigger(db, tickets, worker):
    table, _ = tickets(rows=0)
    attachment = attach(db, table)
    db.execute("DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_test_writer') "
               "THEN CREATE ROLE modelcall_test_writer; END IF; END $$")
    db.execute(f"GRANT INSERT, UPDATE ON {table} TO modelcall_test_writer")
    with db.transaction():
        db.execute("SET LOCAL ROLE modelcall_test_writer")
        db.execute(f"INSERT INTO {table} (id, body) VALUES (1, 'refund')")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            with db.transaction():
                db.execute("SELECT * FROM mod.work")
        with pytest.raises(psycopg.errors.RaiseException, match="only by modelcall triggers"):
            with db.transaction():
                db.execute("SELECT mod._enqueue(%s, '[]', NULL)", (attachment,))
    assert work_states(db, attachment) == {"pending": 1}
    await worker.drain()
    assert one(db, f"SELECT category FROM {table}") == "billing"


def test_estimate(db, tickets, add_model):
    table, model = tickets(rows=40)
    est = db.execute("SELECT * FROM mod.estimate(%s, %s, input => 'body')", (table, table),
                     ).fetchone()
    names = [d.name for d in db.execute("SELECT * FROM mod.estimate(%s, %s, input => 'body')", (table, table)).description]
    est = dict(zip(names, est))
    rows, input_tokens, output_tokens = est["rows"], est["input_tokens"], est["output_tokens"]
    assert (rows, est["model"], est["est_usd"]) == (40, model, None)
    assert input_tokens > 40 * 100 and output_tokens == est["distinct_inputs"] * 10
    assert "no params.pricing" in est["basis"]
    assert est["provider"] == "fake" and est["sends_columns"] == ["body"]

    add_model(model, {"responses": {}, "pricing": {"input_per_mtok": 1, "output_per_mtok": 5}})
    attach(db, table, watch=False)
    usd = one(db, "SELECT est_usd FROM mod.estimate(%s, %s)", table, table)  # input from the attachment
    assert float(usd) == pytest.approx((input_tokens * 1 + output_tokens * 5) / 1e6, abs=1e-4)


def test_detach_removes_triggers_and_keeps_results(db, tickets):
    table, _ = tickets(rows=2)
    attachment = attach(db, table)
    db.execute(f"UPDATE {table} SET category = 'bug'")
    db.execute("SELECT mod.detach(%s, %s)", (table, table))
    assert one(db, "SELECT count(*) FROM pg_trigger WHERE tgrelid = %s::regclass AND tgname LIKE 'modelcall%%'", table) == 0
    assert one(db, "SELECT count(*) FROM mod.work WHERE attachment_id = %s", attachment) == 0
    db.execute(f"INSERT INTO {table} (id, body) VALUES (3, 'x')")
    assert one(db, f"SELECT count(*) FROM {table} WHERE category = 'bug'") == 2
