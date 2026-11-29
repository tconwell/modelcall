"""Evaluation: examples, eval runs, regression checks, gated auto-approval, corrections as examples."""

import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb

LABELS = {"type": "string", "enum": ["billing", "bug", "other"]}


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


def uid():
    return uuid.uuid4().hex[:8]


@pytest.fixture
def evals(engine):
    from modelcall.evaluator import EvalRunner

    return EvalRunner(engine, name="test-eval")


@pytest.fixture
def labelled_task(db, add_model):
    """A task with six labelled examples; the fake model gets one wrong."""

    def make(responses: dict | None = None, **task_args):
        task = f"ev_{uid()}"
        model = add_model(f"m_{task}", {"responses": responses or {
            "refund": "billing", "charged": "billing", "crash": "bug", "error": "bug", "hello": "billing",
            "ambiguous": None}, "pricing": {"input_per_mtok": 1, "output_per_mtok": 1}})
        args = ", ".join(f"{k} => %s" for k in task_args)
        db.execute(f"SELECT mod.create_task(%s, 'Classify the ticket.', %s, %s, allow_abstain => true"
                   f"{', ' + args if args else ''})", (task, Jsonb(LABELS), model, *task_args.values()))
        for text, label in [("refund please", "billing"), ("charged twice", "billing"), ("app crash", "bug"),
                            ("error 500", "bug"), ("hello there", "other"), ("ambiguous thing", None)]:
            db.execute("SELECT mod.add_example(%s, %s, %s)", (task, f"{text} {task}", Jsonb(label)))
        return task, model

    return make


async def test_evaluate_reports_accuracy_precision_and_cost(db, evals, labelled_task):
    task, model = labelled_task()
    [(run_id, m)] = db.execute("SELECT * FROM mod.evaluate(%s)", (task,)).fetchall()
    assert m == model
    assert await evals.drain() >= 1
    row = db.execute("SELECT state, n, correct, abstained, answered, accuracy, precision, usd_per_1k, p50_ms "
                     "FROM mod.eval_summary WHERE run_id = %s", (run_id,)).fetchone()
    state, n, correct, abstained, answered, accuracy, precision, usd, p50 = row
    assert (state, n, correct, abstained, answered) == ("done", 6, 5, 1, 5)
    assert float(accuracy) == pytest.approx(5 / 6, abs=1e-4) and float(precision) == pytest.approx(4 / 5, abs=1e-4)
    assert usd > 0 and p50 is not None
    [failure] = db.execute("SELECT input, expected, got FROM mod.eval_failures(%s)", (run_id,)).fetchall()
    assert failure[1] == "other" and failure[2] == "billing"

    # Re-running is served from the cache, and still reports what the calls cost.
    [(again, _)] = db.execute("SELECT * FROM mod.evaluate(%s)", (task,)).fetchall()
    before = one(db, "SELECT count(*) FROM mod.calls WHERE cached_from IS NULL")
    await evals.drain()
    assert one(db, "SELECT count(*) FROM mod.calls WHERE cached_from IS NULL") == before
    assert one(db, "SELECT usd_per_1k FROM mod.eval_summary WHERE run_id = %s", again) == usd


async def test_several_models_are_compared(db, evals, labelled_task, add_model):
    task, model = labelled_task()
    perfect = add_model(f"p_{uid()}", {"responses": {"refund": "billing", "charged": "billing", "crash": "bug",
                                                     "error": "bug", "hello": "other", "ambiguous": None}})
    runs = db.execute("SELECT * FROM mod.evaluate(%s, ARRAY[%s, %s])", (task, model, perfect)).fetchall()
    await evals.drain()
    acc = dict(db.execute("SELECT model, accuracy FROM mod.eval_summary WHERE run_id = ANY (%s)",
                          ([r[0] for r in runs],)).fetchall())
    assert float(acc[perfect]) == 1.0 and float(acc[model]) < 1.0


def test_examples_validate_and_import(db, labelled_task):
    task, _ = labelled_task()
    with pytest.raises(psycopg.errors.RaiseException, match="unknown task"):
        db.execute("SELECT mod.add_example('no_such_task', 'x', '\"bug\"')")
    with pytest.raises(psycopg.errors.RaiseException, match="has no labelled examples|unknown"):
        db.execute("SELECT mod.evaluate('no_such_task')")
    table = f"lab_{uid()}"
    db.execute(f"CREATE TABLE {table} (body text, label text)")
    db.execute(f"INSERT INTO {table} VALUES ('imported one', 'bug'), ('imported two', 'billing'), (NULL, 'bug')")
    assert one(db, "SELECT mod.import_examples(%s, %s, 'body', 'label')", task, table) == 2
    assert one(db, "SELECT count(*) FROM mod.examples WHERE subject = %s AND source = 'import'", task) == 2
    # Adding the same input again updates the label instead of duplicating it.
    db.execute("SELECT mod.add_example(%s, 'imported one', '\"other\"')", (task,))
    assert one(db, "SELECT expected FROM mod.examples WHERE subject = %s AND input = '\"imported one\"'", task) == "other"


async def test_new_versions_with_examples_are_candidates_until_promoted(db, evals, labelled_task):
    task, model = labelled_task()
    assert one(db, "SELECT current_version FROM mod.tasks WHERE name = %s", task) == 1
    version = one(db, "SELECT mod.create_task(%s, 'Classify the support ticket carefully.', %s, %s, allow_abstain => true)",
                  task, Jsonb(LABELS), model)
    assert version == 2 and one(db, "SELECT current_version FROM mod.tasks WHERE name = %s", task) == 1
    verdict = one(db, "SELECT verdict FROM mod.task_regressions WHERE task = %s", task)
    assert verdict == "evaluating"
    with pytest.raises(psycopg.errors.RaiseException, match="has not finished"):
        db.execute("SELECT mod.promote_task(%s)", (task,))
    await evals.drain()
    row = db.execute("SELECT current_accuracy, candidate_accuracy, verdict FROM mod.task_regressions WHERE task = %s",
                     (task,)).fetchone()
    assert row[0] is not None and row[1] is not None and row[2] in ("same", "better", "worse")
    assert one(db, "SELECT mod.promote_task(%s)", task) == 2
    assert one(db, "SELECT current_version FROM mod.tasks WHERE name = %s", task) == 2
    assert one(db, "SELECT count(*) FROM mod.task_regressions WHERE task = %s", task) == 0


def test_tasks_without_examples_change_at_once(db, add_model):
    model = add_model(f"m_{uid()}")
    task = f"plain_{uid()}"
    db.execute("SELECT mod.create_task(%s, 'A', %s, %s)", (task, Jsonb(LABELS), model))
    assert one(db, "SELECT mod.create_task(%s, 'B', %s, %s)", task, Jsonb(LABELS), model) == 2
    assert one(db, "SELECT current_version FROM mod.tasks WHERE name = %s", task) == 2


def test_reprocess_on_change_backfills_after_promotion(db, add_model):
    model = add_model(f"m_{uid()}")
    task = f"rp_{uid()}"
    db.execute("SELECT mod.create_task(%s, 'A', %s, %s)", (task, Jsonb(LABELS), model))
    db.execute(f"CREATE TABLE {task} (id int PRIMARY KEY, body text, out text)")
    db.execute(f"INSERT INTO {task} VALUES (1, 'x'), (2, 'y')")
    db.execute("SELECT mod.attach(%s, %s, 'body', 'out', reprocess_on_change => true)", (task, task))
    db.execute("UPDATE mod.work SET state = 'done' WHERE attachment_id = (SELECT id FROM mod.attachments WHERE task = %s)",
               (task,))
    db.execute("SELECT mod.create_task(%s, 'B', %s, %s)", (task, Jsonb(LABELS), model))
    assert one(db, "SELECT count(*) FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id "
                   "WHERE a.task = %s AND w.state = 'pending'", task) == 2
    db.execute("SELECT mod.detach(%s, %s)", (task, task))


def test_changing_a_model_profile_queues_reevaluation(db, labelled_task):
    task, model = labelled_task()
    db.execute("UPDATE mod.models SET params = params || '{\"effort\": \"low\"}' WHERE name = %s", (model,))
    assert one(db, "SELECT count(*) FROM mod.eval_runs WHERE subject = %s AND purpose = 'model_change'", task) == 1


# ------------------------------------------------------------------ auto-approval
@pytest.fixture
def country(db, add_model):
    def make(responses: dict):
        suffix = uid()
        db.execute(f"""CREATE SCHEMA ref_{suffix};
            CREATE TABLE ref_{suffix}.country (iso2 text PRIMARY KEY, name text NOT NULL);
            INSERT INTO ref_{suffix}.country VALUES ('DE', 'Germany'), ('US', 'United States'), ('NL', 'Netherlands')""")
        model = add_model(f"cm_{suffix}", {"responses": responses})
        name = f"c_{suffix}"
        db.execute("SELECT mod.create_domain(%s, %s::regclass, 'iso2', 'name', model => %s)",
                   (name, f"ref_{suffix}.country", model))
        return name, model

    return make


async def test_auto_approval_needs_a_measured_precision(db, engine, evals, country):
    from modelcall.resolver import Resolver

    name, model = country({"Merica": {"key": "US", "other_key": None, "reason": "slang"},
                           "Deutschland": {"key": "DE", "other_key": None, "reason": "German name"},
                           "Holland": {"key": "NL", "other_key": None, "reason": "common name"}})
    with pytest.raises(psycopg.errors.RaiseException, match="needs a measured precision"):
        db.execute("UPDATE mod.domains SET auto_accept = true WHERE name = %s", (name,))
    with pytest.raises(psycopg.errors.RaiseException, match="no finished evaluation"):
        db.execute("SELECT mod.enable_auto_approval(%s)", (name,))

    # Reviewer decisions are the labels: map_value records examples.
    for raw, key in [("Deutschland", "DE"), ("Holland", "NL"), ("Merica", "US")]:
        db.execute("SELECT mod.map_value(%s, %s, %s)", (name, raw, key))
    assert one(db, "SELECT count(*) FROM mod.examples WHERE kind = 'domain' AND subject = %s", name) == 3
    db.execute("SELECT mod.evaluate(%s)", (f"domain:{name}",))
    await evals.drain()
    precision, answered = db.execute("SELECT precision, answered FROM mod.eval_summary WHERE subject = %s", (name,)).fetchone()
    assert float(precision) == 1.0 and answered == 3

    with pytest.raises(psycopg.errors.RaiseException, match="at least 50 are required"):
        db.execute("SELECT mod.enable_auto_approval(%s)", (name,))
    rule = one(db, "SELECT mod.enable_auto_approval(%s, min_precision => 0.9, min_examples => 3)", name)
    assert one(db, "SELECT auto_accept FROM mod.domains WHERE name = %s", name) is True

    # Unknown values are now mapped by the model under the rule, which is recorded.
    db.execute("SELECT mod.unmap_value(%s, 'Merica')", (name,))
    assert one(db, "SELECT mod.resolve(%s, 'Merica')", name) is None
    await Resolver(engine, name="t").drain()
    method, rule_id = db.execute("SELECT method, rule_id FROM mod.crosswalks WHERE domain = %s AND normalized = 'merica'",
                                 (name,)).fetchone()
    assert (method, rule_id) == ("model", rule)

    # A changed model profile stops auto-approval until it is measured again.
    db.execute("UPDATE mod.models SET params = params || '{\"effort\": \"high\"}' WHERE name = %s", (model,))
    assert one(db, "SELECT auto_accept FROM mod.domains WHERE name = %s", name) is False
    assert "changed" in one(db, "SELECT disabled_reason FROM mod.auto_approval_rules WHERE id = %s", rule)


async def test_reviews_and_revisions_become_examples(db, engine, country):
    from modelcall.resolver import Resolver

    name, _ = country({"Merica": {"key": "US", "other_key": None, "reason": "slang"},
                       "Nederland": {"key": "DE", "other_key": None, "reason": "wrong"}})
    for raw in ("Merica", "Nederland"):
        db.execute("SELECT mod.resolve(%s, %s)", (name, raw))
    await Resolver(engine, name="t2").drain()
    good = one(db, "SELECT id FROM mod.proposals WHERE kind = 'crosswalk' AND payload ->> 'domain' = %s "
                   "AND payload ->> 'raw' = 'Merica'", name)
    bad = one(db, "SELECT id FROM mod.proposals WHERE kind = 'crosswalk' AND payload ->> 'domain' = %s "
                  "AND payload ->> 'raw' = 'Nederland'", name)
    db.execute("SELECT mod.approve(%s)", (good,))
    db.execute("SELECT mod.apply(%s)", (good,))
    fixed = one(db, "SELECT mod.revise(%s, '{\"target_key\": \"NL\"}')", bad)
    assert one(db, "SELECT status FROM mod.proposals WHERE id = %s", bad) == "superseded"
    assert one(db, "SELECT status FROM mod.proposals WHERE id = %s", fixed) == "approved"
    db.execute("SELECT mod.apply(%s)", (fixed,))
    examples = dict(db.execute("SELECT input ->> 'value', expected #>> '{}' || ':' || source FROM mod.examples "
                               "WHERE kind = 'domain' AND subject = %s", (name,)).fetchall())
    assert examples == {"Merica": "US:review", "Nederland": "NL:correction"}
    assert one(db, "SELECT mod.resolve(%s, 'nederland')", name) == "NL"


async def test_correct_fixes_an_attached_result_and_records_it(db, engine, add_model):
    from modelcall.worker import Worker

    model = add_model(f"m_{uid()}", {"responses": {"refund": "bug"}})
    task = f"cr_{uid()}"
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s)", (task, Jsonb(LABELS), model))
    db.execute(f"CREATE TABLE {task} (id int PRIMARY KEY, body text, category text)")
    db.execute(f"INSERT INTO {task} VALUES (1, 'refund {task}')")
    db.execute("SELECT mod.attach(%s, %s, 'body', 'category')", (task, task))
    await Worker(engine, name="cr").drain()
    assert one(db, f"SELECT category FROM {task}") == "bug"
    db.execute("SELECT mod.correct(%s, %s, '{\"id\": 1}', '\"billing\"')", (task, task))
    assert one(db, f"SELECT category FROM {task}") == "billing"
    assert one(db, "SELECT outcome FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id "
                   "WHERE a.task = %s", task) == "corrected"
    assert one(db, "SELECT expected #>> '{}' FROM mod.examples WHERE subject = %s AND source = 'correction'", task) == "billing"
    # The correction did not re-enqueue the row.
    assert one(db, "SELECT count(*) FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id "
                   "WHERE a.task = %s AND w.state = 'pending'", task) == 0
    db.execute("SELECT mod.detach(%s, %s)", (task, task))
