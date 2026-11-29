"""Model routing: with model_low, model_medium and model_high set, work that names no model runs on the tier
the low model picks for it, once per subject (mod.routes)."""

import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb

from modelcall.inference import Spec, sha256
from tests.test_cli import CARRIERS, run_cli

LABELS = {"type": "string", "enum": ["billing", "bug", "other"]}
TIER_KEYS = ("model_low", "model_medium", "model_high")


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


def name():
    return f"r_{uuid.uuid4().hex[:8]}"


def models_used(db, source):
    return {r[0] for r in db.execute("SELECT DISTINCT model FROM mod.calls WHERE source = %s", (source,))}


@pytest.fixture
def tiers(db, add_model):
    """Sets three fake tiers. `router` maps a substring of the routed instructions to the low model's
    {"tier", "reason"} answer; without a match the low model answers low."""

    def setup(router: dict | None = None, low: dict | None = None, medium: dict | None = None,
              high: dict | None = None) -> dict:
        made = {}
        for tier, responses in (("low", {**(low or {}), **(router or {})}), ("medium", medium), ("high", high)):
            made[tier] = add_model(name(), {"responses": responses or {}})
            db.execute("UPDATE mod.settings SET value = %s WHERE key = %s", (made[tier], f"model_{tier}"))
        return made

    default = one(db, "SELECT value FROM mod.settings WHERE key = 'default_model'")
    yield setup
    db.execute("UPDATE mod.settings SET value = '' WHERE key = ANY (%s)", (list(TIER_KEYS),))
    db.execute("UPDATE mod.settings SET value = %s WHERE key = 'default_model'", (default,))


async def test_the_low_model_picks_a_tier_once_and_every_row_runs_on_it(db, engine, tiers):
    task = name()
    t = tiers(router={f"Sort {task}": {"tier": "high", "reason": "needs judgment"}}, high={"refund": "billing"})
    db.execute("SELECT mod.create_task(%s, %s, %s)", (task, f"Sort {task} tickets by team.", Jsonb(LABELS)))
    spec = await engine.load_task(task)
    first = await engine.run(spec, ["refund please", "the app crashed"], source=task)
    await engine.run(spec, ["refund again"], source=task)

    assert first[0].output == "billing"
    assert models_used(db, task) == {t["high"]}
    route = db.execute("""SELECT tier, reason, router_model, task_version, decided_by FROM mod.routes
                           WHERE kind = 'task' AND subject = %s""", (task,)).fetchone()
    assert route == ("high", "needs judgment", t["low"], 1, "router")
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"route:task:{task}") == 1
    # SQL resolves the task's model the same way (evaluations, estimates, budgets).
    assert one(db, "SELECT mod._default_model('task', %s)", task) == t["high"]


async def test_a_named_model_is_never_routed(db, engine, tiers, add_model):
    tiers()
    own = add_model(name(), {"responses": {"refund": "bug"}})
    tag = name()
    [named_on_spec] = await engine.run(Spec(instructions=f"Classify {tag}.", output_schema=LABELS, model=own),
                                       ["refund"], source=tag)
    [named_on_call] = await engine.run(Spec(instructions=f"Classify {tag}.", output_schema=LABELS),
                                       ["refund 2"], model=own, source=tag)
    assert (named_on_spec.output, named_on_call.output) == ("bug", "bug")
    assert models_used(db, tag) == {own}
    assert one(db, "SELECT count(*) FROM mod.routes WHERE instructions = %s", f"Classify {tag}.") == 0


async def test_inline_calls_are_routed_by_their_instructions_and_schema(db, engine, tiers):
    tag = name()
    t = tiers(router={tag: {"tier": "medium", "reason": "several labels"}}, medium={"x": "bug"})
    for value in ("x 1", "x 2"):
        [result] = await engine.run(Spec(instructions=f"Classify {tag}.", output_schema=LABELS), [value], source=tag)
        assert result.output == "bug"
    assert models_used(db, tag) == {t["medium"]}
    subject = sha256({"instructions": f"Classify {tag}.", "output_schema": LABELS, "allow_abstain": False})
    assert one(db, "SELECT tier FROM mod.routes WHERE kind = 'spec' AND subject = %s", subject) == "medium"
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"route:spec:{subject}") == 1


async def test_a_failed_routing_runs_on_medium_and_is_asked_again(db, engine, tiers):
    t = tiers(medium={"x": "billing"})
    db.execute("""UPDATE mod.models SET params = params || '{"raw": "not json"}' WHERE name = %s""", (t["low"],))
    tag = name()
    spec = Spec(instructions=f"Classify {tag}.", output_schema=LABELS)
    subject = sha256({"instructions": spec.instructions, "output_schema": LABELS, "allow_abstain": False})
    [result] = await engine.run(spec, ["x"], source=tag)
    assert result.output == "billing" and models_used(db, tag) == {t["medium"]}
    assert one(db, "SELECT count(*) FROM mod.routes WHERE kind = 'spec' AND subject = %s", subject) == 0
    asked = one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"route:spec:{subject}")
    await engine.run(spec, ["x again"], source=tag)
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"route:spec:{subject}") > asked


async def test_set_route_pins_a_tier_and_clearing_it_asks_the_router_again(db, engine, tiers):
    task = name()
    t = tiers(low={"refund": "billing"})
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s)", (task, Jsonb(LABELS)))
    assert one(db, "SELECT mod.set_route(%s, 'low', 'cheap is fine')", task) == "low"
    [result] = await engine.run(await engine.load_task(task), ["refund"], source=task)
    assert result.output == "billing" and models_used(db, task) == {t["low"]}
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"route:task:{task}") == 0
    assert db.execute("SELECT reason, decided_by FROM mod.routes WHERE subject = %s", (task,)).fetchone() == (
        "cheap is fine", one(db, "SELECT session_user"))

    assert one(db, "SELECT mod.set_route(%s, NULL)", f"task:{task}") is None
    assert one(db, "SELECT count(*) FROM mod.routes WHERE subject = %s", task) == 0
    with pytest.raises(psycopg.errors.RaiseException, match="low, medium or high"):
        db.execute("SELECT mod.set_route(%s, 'huge')", (task,))
    with pytest.raises(psycopg.errors.RaiseException, match="unknown task"):
        db.execute("SELECT mod.set_route('no_such_task_here', 'low')")


def test_estimate_and_budgets_follow_the_route(db, tiers, add_model):
    t = tiers()
    table = name()
    db.execute(f"CREATE TABLE {table} (id int PRIMARY KEY, body text, label text)")
    db.execute(f"INSERT INTO {table} VALUES (1, 'refund', NULL), (2, 'crash', NULL)")
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s)", (table, Jsonb(LABELS)))

    def estimate():
        return db.execute("SELECT model, basis FROM mod.estimate(%s, %s, input => 'body')", (table, table)).fetchone()

    model, basis = estimate()
    assert model == t["medium"] and "not routed yet, so estimated on the medium tier" in basis
    db.execute("SELECT mod.set_route(%s, 'high')", (table,))
    model, basis = estimate()
    assert model == t["high"] and "routed to the high tier" in basis

    # A routed task may run on any tier, so a max_usd budget needs prices on all three.
    with pytest.raises(psycopg.errors.RaiseException, match="max_usd needs prices on model profile"):
        db.execute("""SELECT mod.attach(%s, %s, 'body', 'label', budget => '{"max_usd": 1}')""", (table, table))
    for profile in t.values():
        db.execute("""UPDATE mod.models SET params = params || '{"pricing": {"input_per_mtok": 1, "output_per_mtok": 1}}'
                       WHERE name = %s""", (profile,))
    db.execute("""SELECT mod.attach(%s, %s, 'body', 'label', watch => false, budget => '{"max_usd": 1}')""",
               (table, table))


def test_a_subjects_own_model_wins_and_routing_needs_all_three_tiers(db, tiers, add_model):
    t = tiers()
    own, task, routed = add_model(name()), name(), name()
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s)", (task, Jsonb(LABELS), own))
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s)", (routed, Jsonb(LABELS)))
    assert one(db, "SELECT mod._default_model('task', %s)", task) == own
    assert one(db, "SELECT mod._default_model('task', %s)", routed) == t["medium"]

    fallback = add_model(name())
    db.execute("UPDATE mod.settings SET value = %s WHERE key = 'default_model'", (fallback,))
    db.execute("UPDATE mod.settings SET value = '' WHERE key = 'model_medium'")  # two tiers: routing is off
    assert one(db, "SELECT mod._routing()") is False
    assert one(db, "SELECT mod._default_model('task', %s)", routed) == fallback


async def test_agents_and_other_unrouted_work_fall_back_to_the_medium_tier(engine, tiers):
    t = tiers()
    assert (await engine.load_model(None)).name == t["medium"]


def test_models_command_sets_and_clears_the_tiers(database_url, db, add_model, tiers):
    low, medium, high = add_model(name()), add_model(name()), add_model(name())
    code, output = run_cli(["models", database_url, "--low", low, "--medium", medium, "--high", "fake"])
    assert code == 0, output
    assert "Routing is on" in output and low in output
    assert [one(db, "SELECT value FROM mod.settings WHERE key = %s", k) for k in TIER_KEYS] == [low, medium, "cli_fake"]

    from modelcall.cli import ensure_model
    assert ensure_model(db, None, lambda _: None) is None  # no --model: the router chooses

    code, output = run_cli(["models", database_url, "--no-tiers", "--high", high])
    assert code == 0 and "Routing is off" in output
    assert [one(db, "SELECT value FROM mod.settings WHERE key = %s", k) for k in TIER_KEYS] == ["", "", high]
    assert "Set the low and medium tiers as well" in output


def test_a_check_without_a_model_judges_on_the_routed_tier(database_url, db, tiers):
    schema = name()
    t = tiers(router={"The shipping carrier that delivers": {"tier": "low", "reason": "a short list"}}, low=CARRIERS)
    db.execute(f"""CREATE SCHEMA {schema};
        CREATE TABLE {schema}.orders (id serial PRIMARY KEY, carrier text);
        INSERT INTO {schema}.orders (carrier) SELECT 'DHL' FROM generate_series(1, 8);
        INSERT INTO {schema}.orders (carrier) VALUES ('Store pickup'), ('N/A')""")
    column = f"{schema}.orders.carrier"
    db.execute("SELECT mod.define(%s, 'The shipping carrier that delivers the order.', "
               "ARRAY['delivery_method', 'placeholder', 'other'])", (column,))
    code, output = run_cli(["check", database_url, "--schema", schema, "--allow-values", "--yes"])
    assert code == 0, output
    assert "the tier the low model picks" in output and "80.00" in output
    assert db.execute("SELECT tier, reason FROM mod.routes WHERE kind = 'column' AND subject = %s",
                      (column,)).fetchone() == ("low", "a short list")
    assert models_used(db, f"check:{column}") == {t["low"]}


# ------------------------------------------------------------------ measured
@pytest.fixture
def evals(engine):
    from modelcall.evaluator import EvalRunner

    return EvalRunner(engine, name="route-eval")


@pytest.fixture
def measured_task(db, tiers):
    """A task with ten labelled examples. Low gets `low_wrong` of them wrong; medium and high get all right.
    `router` is the low model's (provisional) choice when the engine routes the task."""

    def make(low_wrong: int = 3, router: str = "low"):
        task = name()
        cases = [(f"case{i} {task}", "billing" if i % 2 else "bug") for i in range(10)]
        right = dict(cases)
        wrong = {x: ("other" if i < low_wrong else y) for i, (x, y) in enumerate(cases)}
        t = tiers(router={f"Classify {task} tickets": {"tier": router, "reason": "a guess"}}, low=wrong,
                  medium=right, high=right)
        db.execute("SELECT mod.create_task(%s, %s, %s)", (task, f"Classify {task} tickets.", Jsonb(LABELS)))
        for text, label in cases:
            db.execute("SELECT mod.add_example(%s, %s, %s)", (task, text, Jsonb(label)))
        return task, t, [x for x, _ in cases]

    return make


def route_of(db, task):
    return db.execute("SELECT tier, decided_by, measurement_id, reason FROM mod.routes WHERE kind = 'task' "
                      "AND subject = %s", (task,)).fetchone()


async def test_measuring_routes_to_the_cheapest_tier_that_matches_the_best(db, evals, measured_task):
    task, t, _ = measured_task(low_wrong=3)
    mid = one(db, "SELECT mod.measure_route(%s)", task)
    assert one(db, "SELECT mod.measure_route(%s)", f"task:{task}") == mid  # one measurement at a time
    await evals.drain()
    state, tier, accuracy = db.execute("SELECT state, tier, accuracy FROM mod.route_measurements WHERE id = %s",
                                       (mid,)).fetchone()
    assert (state, tier, accuracy) == ("decided", "medium", {"low": 0.7, "medium": 1.0, "high": 1.0})
    tier, decided_by, measurement, reason = route_of(db, task)
    assert (tier, decided_by, measurement) == ("medium", "evaluation", mid)
    assert reason == "measured on 10 examples: low 70.0%, medium 100.0%, high 100.0%"
    assert one(db, "SELECT mod._default_model('task', %s)", task) == t["medium"]


async def test_one_miss_is_always_within_the_tolerance(db, evals, measured_task):
    task, _, _ = measured_task(low_wrong=1)
    mid = one(db, "SELECT mod.measure_route(%s)", task)
    await evals.drain()
    # 90% is 10 points below the best, more than route_tolerance (2), but only one example: low keeps it.
    assert route_of(db, task)[0] == "low"
    assert float(one(db, "SELECT tolerance FROM mod.route_measurements WHERE id = %s", mid)) == 0.1


async def test_route_tolerance_widens_the_gap_allowed(db, evals, measured_task):
    task, _, _ = measured_task(low_wrong=2)
    one(db, "SELECT mod.measure_route(%s)", task)
    await evals.drain()
    assert route_of(db, task)[0] == "medium"  # two examples behind
    db.execute("UPDATE mod.settings SET value = '0.25' WHERE key = 'route_tolerance'")
    try:
        one(db, "SELECT mod.measure_route(%s)", task)
        await evals.drain()
    finally:
        db.execute("UPDATE mod.settings SET value = '0.02' WHERE key = 'route_tolerance'")
    assert route_of(db, task)[0] == "low"


async def test_routing_a_labelled_task_measures_it_and_replaces_the_guess(db, engine, evals, measured_task):
    task, t, inputs = measured_task(low_wrong=3, router="low")
    spec = await engine.load_task(task)
    db.execute("UPDATE mod.settings SET value = '10' WHERE key = 'route_min_examples'")  # the task has ten
    try:
        assert await engine.choose_model(spec, None, inputs) == t["low"]  # the low model's guess, for now
    finally:
        db.execute("UPDATE mod.settings SET value = '30' WHERE key = 'route_min_examples'")
    assert route_of(db, task)[:2] == ("low", "router")
    assert one(db, "SELECT state FROM mod.route_measurements WHERE subject = %s", task) == "running"
    await evals.drain()
    assert route_of(db, task)[:2] == ("medium", "evaluation")
    assert await engine.choose_model(spec, None, inputs) == t["medium"]


async def test_too_few_examples_leave_the_low_models_choice(db, engine, evals, measured_task):
    task, t, inputs = measured_task(router="high")
    assert one(db, "SELECT value FROM mod.settings WHERE key = 'route_min_examples'") == "30"
    assert await engine.choose_model(await engine.load_task(task), None, inputs) == t["high"]  # ten are too few
    assert one(db, "SELECT count(*) FROM mod.route_measurements WHERE subject = %s", task) == 0


async def test_a_tier_set_by_hand_is_kept(db, evals, measured_task):
    task, _, _ = measured_task(low_wrong=0)
    db.execute("SELECT mod.set_route(%s, 'high', 'contract review')", (task,))
    mid = one(db, "SELECT mod.measure_route(%s)", task)
    await evals.drain()
    assert db.execute("SELECT tier, note FROM mod.route_measurements WHERE id = %s", (mid,)).fetchone() == (
        "low", "kept the tier set by hand")
    assert route_of(db, task)[:2] == ("high", one(db, "SELECT session_user"))


async def test_tiers_on_the_same_profile_share_one_run(db, evals, measured_task):
    task, t, _ = measured_task()
    db.execute("UPDATE mod.settings SET value = %s WHERE key = 'model_high'", (t["medium"],))
    mid = one(db, "SELECT mod.measure_route(%s)", task)
    runs = one(db, "SELECT runs FROM mod.route_measurements WHERE id = %s", mid)
    assert runs["medium"] == runs["high"] != runs["low"]
    assert one(db, "SELECT count(*) FROM mod.eval_runs WHERE subject = %s AND purpose = 'routing'", task) == 2
    await evals.drain()
    assert route_of(db, task)[0] == "medium"


def test_measuring_needs_the_tiers_and_examples(db, add_model, tiers):
    task = name()
    db.execute("SELECT mod.create_task(%s, 'Classify.', %s, %s)", (task, Jsonb(LABELS), add_model(name())))
    with pytest.raises(psycopg.errors.RaiseException, match="needs all three model tiers"):
        db.execute("SELECT mod.measure_route(%s)", (task,))
    tiers()
    with pytest.raises(psycopg.errors.RaiseException, match="no labelled examples"):
        db.execute("SELECT mod.measure_route(%s)", (task,))


def test_evaluate_route_command(database_url, db, measured_task):
    task, t, _ = measured_task(low_wrong=3)
    code, output = run_cli(["evaluate", database_url, task, "--route"])
    assert code == 0, output
    assert t["low"] in output and t["high"] in output
    assert f"Routed to the medium tier ({t['medium']})" in output
    from modelcall.cli import CliError

    with pytest.raises(CliError, match="leave out --models"):
        run_cli(["evaluate", database_url, task, "--route", "--models", "x"])
