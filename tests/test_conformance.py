"""Semantic data quality: conformance checks of column values against their definitions."""

import uuid

import psycopg
import pytest

CARRIERS = {
    "Store pickup": {"verdict": "violates", "category": "delivery_method", "rationale": "pickup, not a carrier"},
    "Express": {"verdict": "violates", "category": "delivery_method", "rationale": "a delivery speed"},
    "N/A": {"verdict": "violates", "category": "placeholder", "rationale": "placeholder"},
    "Zeta Couriers": {"verdict": "unsure", "category": None, "rationale": "not a carrier I know"},
}
DEFAULT_VERDICT = {"verdict": "conforms", "category": None, "rationale": "a shipping carrier"}


def one(db, query, *params):
    return db.execute(query, params).fetchone()[0]


@pytest.fixture
def checker(engine):
    from modelcall.checker import Checker

    return Checker(engine, name="test-checker")


@pytest.fixture
def orders(db, add_model):
    """A shop.orders table whose carrier column is shared with modelcall (policy allow)."""

    def make(rows: list[tuple[str, int]] | None = None, define: bool = True, responses: dict | None = None,
             policy: str = "allow"):
        schema = f"shop_{uuid.uuid4().hex[:8]}"
        responses = responses or {**CARRIERS}
        model = add_model(f"cm_{schema}", {"responses": responses, "pricing": {"input_per_mtok": 1, "output_per_mtok": 1}})
        db.execute(f"""CREATE SCHEMA {schema};
            CREATE TABLE {schema}.orders (id serial PRIMARY KEY, carrier text, ship_country text,
                                          total numeric, notes text)""")
        rows = rows or [("DHL", 40), ("UPS", 25), ("Store pickup", 20), ("Express", 5), ("N/A", 5),
                        ("Zeta Couriers", 3), ("dhl", 2)]
        for value, count in rows:
            db.execute(f"INSERT INTO {schema}.orders (carrier, ship_country) "
                       f"SELECT %s, 'GB' FROM generate_series(1, %s)", (value, count))
        db.execute(f"INSERT INTO {schema}.orders (carrier) VALUES (NULL)")
        if define:
            db.execute("SELECT mod.define(%s, 'The shipping carrier that delivers the order.', "
                       "ARRAY['delivery_method', 'location', 'placeholder', 'other'])",
                       (f"{schema}.orders.carrier",))
        db.execute("SELECT mod.set_policy(%s, %s)", (f"{schema}.orders.carrier", policy))
        return f"{schema}.orders.carrier", model

    return make


async def test_check_judges_distinct_values_and_weights_by_rows(db, checker, orders):
    column, model = orders()
    run = one(db, "SELECT mod.check_column(%s, model => %s)", column, model)
    assert await checker.drain() >= 1
    state, judged, rows, nulls = db.execute(
        "SELECT state, judged_values, rows, null_rows FROM mod.check_runs WHERE id = %s", (run,)).fetchone()
    assert (state, rows, nulls) == ("done", 100, 1)
    assert judged == 6  # "DHL" and "dhl" normalize to one value
    c = db.execute("SELECT conform_pct, violate_pct, unknown_pct, distinct_values, verification, by_category "
                   "FROM mod.conformance WHERE column_name = %s", (column,)).fetchone()
    assert [float(x) for x in c[:3]] == [67.0, 30.0, 3.0]
    assert c[3] == 6 and c[4] == "unverified" and c[5] == {"delivery_method": 25, "placeholder": 5}
    violations = db.execute("SELECT value, rows, category FROM mod.violations(%s)", (column,)).fetchall()
    assert violations[0] == ("Store pickup", 20, "delivery_method") and len(violations) == 3


async def test_known_values_never_call_a_model_again(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    calls = one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"check:{column}")
    schema = column.split(".")[0]
    db.execute(f"INSERT INTO {schema}.orders (carrier) VALUES ('UPS'), ('FedEx')")
    db.execute("SELECT mod.check_column(%s)", (column,))
    await checker.drain()
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"check:{column}") == calls + 1  # only FedEx
    assert one(db, "SELECT rows FROM mod.conformance WHERE column_name = %s", column) == 102


async def test_a_new_definition_makes_verdicts_stale(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    db.execute("SELECT mod.define(%s, 'The carrier or delivery method named on the order.', ARRAY['placeholder', 'other'])",
               (column,))
    # The trigger queued a fresh full check; every model verdict is judged again.
    assert one(db, "SELECT count(*) FROM mod.check_runs WHERE column_name = %s AND state = 'queued'", column) == 1
    before = one(db, "SELECT count(*) FROM mod.calls WHERE source = %s AND cached_from IS NULL", f"check:{column}")
    await checker.drain()
    after = one(db, "SELECT count(*) FROM mod.calls WHERE source = %s AND cached_from IS NULL", f"check:{column}")
    assert after > before
    assert one(db, "SELECT distinct_values FROM mod.conformance WHERE column_name = %s", column) == 6


async def test_reference_domains_settle_values_without_a_model(db, checker, orders):
    column, model = orders()
    ref = f"ref_{uuid.uuid4().hex[:8]}"
    db.execute(f"CREATE TABLE public.{ref} (code text PRIMARY KEY, name text)")
    db.execute(f"INSERT INTO public.{ref} VALUES ('DHL', 'DHL'), ('UPS', 'UPS')")
    db.execute("SELECT mod.create_domain(%s, %s::regclass, 'code', 'name')", (ref, f"public.{ref}"))
    db.execute("SELECT mod.check_column(%s, reference => %s, model => %s)", (column, ref, model))
    await checker.drain()
    methods = dict(db.execute("SELECT normalized, method FROM mod.value_judgments WHERE column_name = %s",
                              (column,)).fetchall())
    assert methods["dhl"] == "reference" and methods["ups"] == "reference" and methods["express"] == "model"


async def test_judge_value_overrides_the_model_and_feeds_the_audit(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    sample = db.execute("SELECT value, verdict FROM mod.audit_sample(%s, 9)", (column,)).fetchall()
    assert {v for _, v in sample} == {"conforms", "violates", "unsure"}
    # The reviewer agrees about Express and disagrees about Store pickup.
    db.execute("SELECT mod.judge_value(%s, 'Express', 'violates', 'delivery_method')", (column,))
    db.execute("SELECT mod.judge_value(%s, 'Store pickup', 'conforms')", (column,))
    row = db.execute("SELECT violate_pct, audited_precision, audited_values, verification FROM mod.conformance "
                     "WHERE column_name = %s", (column,)).fetchone()
    assert float(row[0]) == 10.0 and float(row[1]) == 0.5 and row[2] == 2 and row[3] == "audited"
    assert one(db, "SELECT count(*) FROM mod.examples WHERE kind = 'column' AND subject = %s AND source = 'audit'",
               column) == 2
    # A full rerun keeps the reviewer's verdicts.
    db.execute("SELECT mod.check_column(%s)", (column,))
    await checker.drain()
    assert one(db, "SELECT verdict FROM mod.value_judgments WHERE column_name = %s AND raw_value = "
                   "'Store pickup'", column) == "conforms"


async def test_columns_not_shared_are_skipped_and_listed(db, checker, orders):
    column, model = orders(policy="metadata")
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    state, reason = db.execute("SELECT state, reason FROM mod.conformance WHERE column_name = %s", (column,)).fetchone()
    assert state == "skipped" and "not shared" in reason
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"check:{column}") == 0


async def test_columns_without_a_definition_get_one_proposed(db, checker, orders):
    column, model = orders(define=False, responses={
        "\"sample_values\":[{\"rows\":": {"definition": "The company that delivers the order.",
                          "categories": ["delivery_method", "location"]}, **CARRIERS})
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    status, categories = db.execute("SELECT definition_status, categories FROM mod.check_runs WHERE column_name = %s",
                                    (column,)).fetchone()
    assert status == "proposed" and categories == ["delivery_method", "location", "placeholder", "other"]
    pid, payload = db.execute("SELECT id, payload FROM mod.proposals WHERE kind = 'comment' AND target = %s",
                              (f"column:{column}",)).fetchone()
    assert payload["comment"].startswith("The company") and payload["categories"][0] == "delivery_method"
    assert one(db, "SELECT definition_status FROM mod.conformance WHERE column_name = %s", column) == "proposed"
    # Approving it records the definition and its categories, and the column is checked again.
    db.execute("SELECT mod.approve(%s)", (pid,))
    db.execute("SELECT mod.apply(%s)", (pid,))
    assert one(db, "SELECT categories FROM mod.semantics WHERE column_name = 'carrier' AND definition LIKE 'The company%%'") \
        == ["delivery_method", "location", "placeholder", "other"]
    await checker.drain()
    assert one(db, "SELECT definition_status FROM mod.conformance WHERE column_name = %s", column) == "approved"
    # The recheck the approval queued counts its own population, so the figures survive it.
    assert one(db, "SELECT count(*) FROM mod.check_runs WHERE column_name = %s AND kind = 'full' "
                   "AND population_run_id IS DISTINCT FROM id", column) == 0
    c = db.execute("SELECT conform_pct, violate_pct, distinct_values FROM mod.conformance WHERE column_name = %s",
                   (column,)).fetchone()
    assert [float(x) for x in c[:2]] == [67.0, 30.0] and c[2] == 6
    assert len(db.execute("SELECT * FROM mod.violations(%s)", (column,)).fetchall()) == 3


async def test_large_columns_are_sampled_with_an_interval(db, checker, orders):
    rows = [(f"Carrier {i}", 3) for i in range(300)] + [("Store pickup", 100)]
    column, model = orders(rows=rows)
    db.execute("UPDATE mod.checks SET max_distinct = 50, sample_rows = 400 WHERE column_name = %s", (column,)) \
        if one(db, "SELECT count(*) FROM mod.checks WHERE column_name = %s", column) else None
    db.execute("SELECT mod.check_column(%s, model => %s, max_distinct => 50, sample_rows => 400)", (column, model))
    await checker.drain()
    sampled, low, high, pct = db.execute(
        "SELECT sampled, violate_ci_low, violate_ci_high, violate_pct FROM mod.conformance WHERE column_name = %s",
        (column,)).fetchone()
    assert sampled is True and low <= pct <= high
    assert 5 < float(pct) < 25  # about 100 of 1000 rows violate


async def test_watch_mode_judges_new_values_as_they_arrive(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.check_column(%s, model => %s, watch => true)", (column, model))
    await checker.drain()
    schema = column.split(".")[0]
    db.execute(f"INSERT INTO {schema}.orders (carrier) VALUES ('Royal Mail'), ('Royal Mail'), ('UPS')")
    assert one(db, "SELECT kind FROM mod.check_runs WHERE column_name = %s AND state = 'queued'", column) == "incremental"
    await checker.drain()
    verdict, occurrences = db.execute("SELECT verdict, occurrences FROM mod.value_judgments WHERE column_name = %s "
                                      "AND raw_value = 'Royal Mail'", (column,)).fetchone()
    assert verdict == "conforms" and occurrences == 2
    assert one(db, "SELECT rows FROM mod.conformance WHERE column_name = %s", column) == 100
    assert one(db, "SELECT count(*) FROM mod.conformance_history WHERE column_name = %s", column) == 2


async def test_context_columns_are_judged_with_the_value(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.set_policy(%s, 'allow')", (column.rsplit(".", 1)[0] + ".ship_country",))
    db.execute("SELECT mod.check_column(%s, model => %s, context => ARRAY['ship_country'])", (column, model))
    await checker.drain()
    ctx = one(db, "SELECT context FROM mod.value_judgments WHERE column_name = %s AND raw_value = 'UPS'", column)
    assert ctx == {"ship_country": "GB"}


def test_candidates_skip_identifiers_free_text_and_numbers(db, orders):
    column, _ = orders()
    schema = column.split(".")[0]
    rows = {r[0].split(".")[-1]: (r[1], r[2]) for r in db.execute(
        "SELECT column_name, included, reason FROM mod.check_candidates(%s)", (schema,)).fetchall()}
    assert rows["carrier"][0] is True
    assert rows["id"] == (False, "not text (integer)")
    assert rows["total"][0] is False and rows["notes"] == (False, "free text")
    assert rows["ship_country"][0] is False and "policy metadata" in rows["ship_country"][1]


def test_candidates_skip_tickers_numbers_as_text_and_large_columns(db, orders):
    column, _ = orders()
    schema = column.split(".")[0]
    db.execute(f"""CREATE TABLE {schema}.quotes (quote_date date, ticker text, day_range text, issuer_name text);
        INSERT INTO {schema}.quotes
        SELECT DATE '2026-01-01' + (i % 30), 'TK' || (i % 40),
               '$' || (10 + i % 50) || '.50 - $' || (12 + i % 50) || '.25', 'Issuer ' || (i % 2500)
          FROM generate_series(1, 5000) i;
        ANALYZE {schema}.quotes""")
    for name in ("ticker", "day_range", "issuer_name"):
        db.execute("SELECT mod.set_policy(%s, 'allow')", (f"{schema}.quotes.{name}",))
    rows = {r[0].split(".", 1)[1]: (r[1], r[2], r[3]) for r in db.execute(
        "SELECT column_name, included, reason, distinct_estimate FROM mod.check_candidates(%s)", (schema,)).fetchall()}
    assert rows["quotes.ticker"][:2] == (False, "identifier (by name)")
    assert rows["quotes.day_range"][0] is False and rows["quotes.day_range"][1].startswith("numbers or dates stored as text")
    assert rows["quotes.issuer_name"][0] is False
    assert rows["quotes.issuer_name"][1].startswith("many distinct values (about 2")
    assert "name the column" in rows["quotes.issuer_name"][1]
    assert rows["orders.carrier"][0] is True


async def test_cancelling_a_queued_check_stops_it_before_any_call(db, checker, orders):
    column, model = orders()
    run_id = one(db, "SELECT mod.check_column(%s, model => %s)", column, model)
    assert one(db, "SELECT mod.cancel_check(%s)", column) == 1
    assert one(db, "SELECT mod.cancel_check(%s)", column) == 0  # nothing left to cancel
    await checker.drain()
    state, reason, finished = db.execute(
        "SELECT state, reason, finished_at IS NOT NULL FROM mod.check_runs WHERE id = %s", (run_id,)).fetchone()
    assert state == "cancelled" and reason.startswith("cancelled by") and finished
    assert one(db, "SELECT count(*) FROM mod.calls WHERE source = %s", f"check:{column}") == 0
    assert one(db, "SELECT count(*) FROM mod.conformance WHERE column_name = %s", column) == 0
    # A cancelled run does not block the next check.
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    assert one(db, "SELECT state FROM mod.conformance WHERE column_name = %s", column) == "checked"


def test_cancelling_a_running_check_takes_its_lease(db, orders):
    column, model = orders()
    db.execute("SELECT mod.cancel_checks()")  # clear runs other tests left queued
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    run_id, token = db.execute("SELECT id, lease_token FROM mod.claim_check_run(interval '5 minutes', 'test')").fetchone()
    assert one(db, "SELECT state FROM mod.check_runs WHERE id = %s", run_id) == "running"
    assert one(db, "SELECT mod.cancel_checks()") == 1
    assert one(db, "SELECT state FROM mod.check_runs WHERE id = %s", run_id) == "cancelled"
    with pytest.raises(psycopg.errors.LockNotAvailable):  # the worker stops at its next record or heartbeat
        db.execute("SELECT mod._check_record(%s, %s, '[]')", (run_id, token))
    assert db.execute("SELECT * FROM mod.claim_check_run(interval '5 minutes', 'test')").fetchone() is None


async def test_conformance_rules_gate_on_a_threshold(db, checker, orders):
    column, model = orders()
    schema, table, col = column.split(".")
    db.execute("SELECT mod.check_column(%s, model => %s)", (column, model))
    await checker.drain()
    pid = one(db, "SELECT mod.propose('quality_rule', %s::jsonb)",
              f'{{"name": "{schema}_carrier_conforms", "schema": "{schema}", "table": "{table}", "column": "{col}", '
              f'"rule": "conformance", "params": {{"threshold": 0.9}}}}')
    db.execute("SELECT mod.approve(%s)", (pid,))
    assert one(db, "SELECT mod.apply(%s)", pid) == "applied"
    passed, detail = db.execute("SELECT passed, detail FROM mod.check_rules(%s)", (schema,)).fetchone()
    assert passed is False and "67" in detail


def test_judge_value_needs_a_check(db, orders):
    column, _ = orders()
    with pytest.raises(psycopg.errors.RaiseException, match="no check yet"):
        db.execute("SELECT mod.judge_value(%s, 'X', 'violates')", (column,))


async def test_a_judgment_without_context_holds_in_every_context(db, checker, orders):
    column, model = orders()
    db.execute("SELECT mod.set_policy(%s, 'allow')", (column.rsplit(".", 1)[0] + ".ship_country",))
    db.execute("SELECT mod.check_column(%s, model => %s, context => ARRAY['ship_country'])", (column, model))
    db.execute("SELECT mod.judge_value(%s, 'UPS', 'violates', 'other')", (column,))  # before the first run
    await checker.drain()
    db.execute("SELECT mod.judge_value(%s, 'DHL', 'violates', 'other')", (column,))  # after it
    verdicts = dict(db.execute("SELECT normalized, verdict FROM mod.value_judgments WHERE column_name = %s "
                               "AND context_hash <> ''", (column,)).fetchall())
    assert verdicts["ups"] == "violates" and verdicts["dhl"] == "violates"
