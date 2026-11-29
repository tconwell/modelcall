"""Cost and throughput: several inputs per call, few-shot examples, model cascade, cost per call, batch mode."""

import uuid

import pytest
from psycopg.types.json import Jsonb

from modelcall.inference import Spec

LABELS = {"type": "string", "enum": ["billing", "bug", "other"]}


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


def name():
    return f"x_{uuid.uuid4().hex[:8]}"


async def test_packed_calls_share_one_request_and_keep_per_item_cache_keys(db, engine, add_model):
    model = add_model(name(), {"responses": {"refund": "billing", "crash": "bug"},
                               "pricing": {"input_per_mtok": 2, "output_per_mtok": 10}})
    tag = name()
    spec = Spec(instructions="Classify.", output_schema=LABELS, model=model, pack=5)
    inputs = [f"refund {i} {tag}" for i in range(7)] + [f"crash {i} {tag}" for i in range(3)]
    results = await engine.run(spec, inputs, source=tag)
    assert [r.status for r in results] == ["ok"] * 10
    assert [r.output for r in results] == ["billing"] * 7 + ["bug"] * 3
    rows = db.execute("SELECT pack_id, pack_size, input_tokens, cost_usd FROM mod.calls WHERE source = %s", (tag,)).fetchall()
    assert len(rows) == 10 and len({r[0] for r in rows}) == 2  # two calls of five
    assert all(r[1] == 5 for r in rows) and all(r[3] > 0 for r in rows)

    # Each item is cached under its own single-item key: a single call is a cache hit.
    [again] = await engine.run(Spec(instructions="Classify.", output_schema=LABELS, model=model), [inputs[0]], source=tag)
    assert again.cached and again.output == "billing"


async def test_items_missing_from_a_packed_answer_are_retried_singly(db, engine, add_model):
    model = add_model(name(), {"responses": {"refund": "billing"}, "pack_drop": ["drop-me"]})
    tag = name()
    spec = Spec(instructions="Classify.", output_schema=LABELS, model=model, pack=10)
    results = await engine.run(spec, [f"refund 1 {tag}", f"refund drop-me {tag}", f"refund 3 {tag}"], source=tag)
    assert [r.output for r in results] == ["billing", "billing", "billing"]
    packs = db.execute("SELECT pack_id IS NULL, count(*) FROM mod.calls WHERE source = %s GROUP BY 1 ORDER BY 1",
                       (tag,)).fetchall()
    assert packs == [(False, 2), (True, 1)]  # two answered in the pack, one retried alone


async def test_long_inputs_are_not_packed(db, engine, add_model):
    model = add_model(name(), {"responses": {"refund": "billing"}})
    tag = name()
    spec = Spec(instructions="Classify.", output_schema=LABELS, model=model, pack=10)
    await engine.run(spec, [f"refund {tag} " + "x" * 2000, f"refund {tag} b", f"refund {tag} c"], source=tag)
    assert one(db, "SELECT count(*) FILTER (WHERE pack_id IS NULL) FROM mod.calls WHERE source = %s", tag) == 1


async def test_few_shot_adds_similar_examples_but_never_held_out_ones(db, engine, add_model):
    model = add_model(name())
    task = name()
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s, few_shot => 2)", (task, Jsonb(LABELS), model))
    db.execute("SELECT mod.add_example(%s, 'Charged twice for my plan', '\"billing\"', held_out => false)", (task,))
    db.execute("SELECT mod.add_example(%s, 'App crashes on start', '\"bug\"', held_out => false)", (task,))
    db.execute("SELECT mod.add_example(%s, 'Charged twice, secret test', '\"billing\"', held_out => true)", (task,))
    spec = await engine.load_task(task)
    assert len(spec.examples) == 2  # the held-out one is not a candidate
    prepared = engine.prepare(spec, await engine.load_model(model), "I was charged twice this month")
    assert "Charged twice for my plan" in prepared.system and "secret test" not in prepared.system
    # The example equal to the input is never shown for that input.
    own = engine.prepare(spec, await engine.load_model(model), "Charged twice for my plan")
    assert own.system.count("Charged twice for my plan") == 0


async def test_cascade_escalates_abstentions_to_the_stronger_profile(db, engine, add_model):
    cheap = add_model(name(), {"responses": {"hard": None, "easy": "billing"}})
    strong = add_model(name(), {"responses": {"hard": "bug"}})
    tag = name()
    spec = Spec(instructions="Classify.", output_schema=LABELS, allow_abstain=True, model=cheap, escalate_to=strong)
    results = await engine.run(spec, [f"easy {tag}", f"hard {tag}"], source=tag)
    assert [(r.output, r.escalated) for r in results] == [("billing", False), ("bug", True)]
    first, second = db.execute(
        "SELECT id, model, escalated_from FROM mod.calls WHERE source = %s AND input_hash IN "
        "(SELECT input_hash FROM mod.calls WHERE source = %s AND status = 'abstain') ORDER BY id", (tag, tag)).fetchall()
    assert first[1] == cheap and second[1] == strong and second[2] == first[0]


async def test_cost_and_cache_read_tokens_are_recorded_per_call(db, engine, add_model):
    model = add_model(name(), {"responses": {}, "cache_read": 300,
                               "pricing": {"input_per_mtok": 1, "output_per_mtok": 1, "cache_read_per_mtok": 0.5}})
    tag = name()
    [r] = await engine.run(Spec(instructions="Classify.", output_schema=LABELS, model=model), [f"x {tag}"], source=tag)
    inp, out, cached, cost = db.execute(
        "SELECT input_tokens, output_tokens, cache_read_tokens, cost_usd FROM mod.calls WHERE id = %s",
        (r.call_id,)).fetchone()
    assert cached == 300 and float(cost) == pytest.approx((inp + out + 300 * 0.5) / 1e6)


def test_estimate_reports_packing_batch_price_and_columns(db, add_model):
    model = add_model(name(), {"pricing": {"input_per_mtok": 1, "output_per_mtok": 5}})
    table = name()
    db.execute(f"CREATE TABLE {table} (id int PRIMARY KEY, body text, secret text)")
    db.execute(f"INSERT INTO {table} SELECT g, 'refund ' || g, 's' FROM generate_series(1, 100) g")
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s, pack => 20)", (table, Jsonb(LABELS), model))
    cur = db.execute("SELECT * FROM mod.estimate(%s, %s, input => 'body')", (table, table))
    est = dict(zip([d.name for d in cur.description], cur.fetchone()))
    assert est["calls"] == 5 and est["distinct_inputs"] == 100
    assert float(est["est_usd_batch"]) == pytest.approx(float(est["est_usd"]) * 0.5, abs=1e-4)
    assert est["sends_columns"] == ["body"] and est["provider"] == "fake"


def test_attach_refuses_inputs_that_read_denied_columns(db, add_model):
    model = add_model(name())
    schema = name()
    db.execute(f"CREATE SCHEMA {schema}; CREATE TABLE {schema}.t (id int PRIMARY KEY, body text, ssn text, out text)")
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s)", (schema, Jsonb(LABELS), model))
    db.execute("SELECT mod.set_policy(%s, 'deny')", (f"{schema}.t.ssn",))
    with pytest.raises(Exception, match="policy denies"):
        db.execute("SELECT mod.attach(%s, %s, 'body || ssn', 'out')", (schema, f"{schema}.t"))
    with pytest.raises(Exception, match="policy denies"):
        db.execute("SELECT mod.attach(%s, %s, 'to_jsonb(modelcall_rows)::text', 'out')", (schema, f"{schema}.t"))
    assert one(db, "SELECT mod.attach(%s, %s, 'body', 'out')", schema, f"{schema}.t") > 0
    db.execute("SELECT mod.detach(%s, %s)", (schema, f"{schema}.t"))


# --------------------------------------------------------------------- batch mode
@pytest.fixture
def batch_table(db, add_model):
    made = []

    def make(params: dict | None = None, rows: int = 6):
        table = name()
        model = add_model(f"m_{table}", params or {"responses": {"refund": "billing", "crash": "bug"}})
        db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s)", (table, Jsonb(LABELS), model))
        db.execute(f"CREATE TABLE {table} (id int PRIMARY KEY, body text, category text)")
        db.execute(f"""INSERT INTO {table} SELECT g, CASE WHEN g % 2 = 0 THEN 'refund ' ELSE 'crash ' END || g || '{table}'
                       FROM generate_series(1, {rows}) g""")
        db.execute("SELECT mod.attach(%s, %s, 'body', 'category', mode => 'batch')", (table, table))
        made.append(table)
        return table

    yield make
    for table in made:  # leave no work behind for other tests' workers
        db.execute("SELECT mod.detach(%s, %s)", (table, table))


async def test_batch_mode_submits_polls_and_writes_back(db, engine, batch_table):
    from modelcall.worker import Worker

    table = batch_table({"responses": {"refund": "billing", "crash": "bug"}, "batch_polls": 1,
                         "pricing": {"input_per_mtok": 1, "output_per_mtok": 1}})
    worker = Worker(engine, name="batch-test")
    worker.retry_base_seconds = 0
    assert await worker.run_once() > 0
    batch = db.execute("SELECT state, jsonb_array_length(items) FROM mod.provider_batches WHERE task = %s",
                       (table,)).fetchone()
    assert batch == ("submitted", 6)
    assert one(db, f"SELECT count(category) FROM {table}") == 0
    assert await worker.batches.poll(force=True) == 0  # still in progress
    assert await worker.batches.poll(force=True) == 6
    assert dict(db.execute(f"SELECT category, count(*) FROM {table} GROUP BY 1").fetchall()) == {"billing": 3, "bug": 3}
    assert one(db, "SELECT bool_and(batch) FROM mod.calls WHERE source = %s",
               f"attachment:{one(db, 'SELECT id FROM mod.attachments WHERE task = %s', table)}") is True
    cost_batch = one(db, "SELECT sum(cost_usd) FROM mod.calls WHERE task = %s", table)
    tokens = one(db, "SELECT sum(input_tokens + output_tokens) FROM mod.calls WHERE task = %s", table)
    assert float(cost_batch) == pytest.approx(tokens / 1e6 * 0.5)


async def test_batch_item_errors_go_back_to_the_queue(db, engine, batch_table):
    from modelcall.worker import Worker

    table = batch_table({"responses": {"refund": "billing", "crash": "bug"}, "batch_errors": ["crash 1"]}, rows=2)
    worker = Worker(engine, name="batch-test-2")
    worker.retry_base_seconds = 0
    await worker.run_once()
    await worker.batches.poll(force=True)
    states = dict(db.execute(
        "SELECT w.source_key ->> 'id', w.state FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id "
        "WHERE a.task = %s", (table,)).fetchall())
    assert states == {"1": "pending", "2": "done"}


async def test_providers_without_a_batch_api_fail_clearly(db, engine, batch_table, monkeypatch):
    from modelcall.providers.fake import FakeProvider
    from modelcall.worker import Worker

    monkeypatch.delattr(FakeProvider, "submit_batch")
    table = batch_table(rows=1)
    worker = Worker(engine, name="batch-test-3")
    await worker.run_once()
    assert one(db, "SELECT error_code FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id "
                   "WHERE a.task = %s", table) == "unsupported"
