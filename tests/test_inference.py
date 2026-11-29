import pytest

from modelcall.inference import RequestError, Spec

CLASSIFY = Spec(
    instructions="Classify the ticket.",
    output_schema={"type": "string", "enum": ["billing", "bug"]},
    allow_abstain=True,
)


def call_row(db, call_id):
    cur = db.execute("SELECT * FROM mod.calls WHERE id = %s", (call_id,))
    columns = [c.name for c in cur.description]
    return dict(zip(columns, cur.fetchone()))


async def test_valid_output_is_ok_and_recorded(engine, add_model, db):
    model = add_model("classify_ok", {"responses": {"refund": "billing", "crash": "bug"}})
    results = await engine.run(CLASSIFY, ["I want a refund", "app crash on start"], model=model, use_cache=False)
    assert [(r.status, r.output) for r in results] == [("ok", "billing"), ("ok", "bug")]
    row = call_row(db, results[0].call_id)
    assert row["status"] == "ok" and row["model"] == model and row["attempts"] == 1
    assert row["input"] is None and len(row["input_hash"]) == 64  # inputs not stored by default


async def test_null_answer_is_abstain(engine, add_model):
    model = add_model("classify_abstain", {"responses": {"???": None}})
    [result] = await engine.run(CLASSIFY, ["???"], model=model, use_cache=False)
    assert result.status == "abstain" and result.output is None


async def test_label_outside_the_set_is_invalid_not_ok(engine, add_model, db):
    model = add_model("classify_bad", {"responses": {"hello": "feature"}})
    [result] = await engine.run(CLASSIFY, ["hello"], model=model, use_cache=False)
    assert result.status == "invalid" and result.error_code == "invalid_output"
    assert call_row(db, result.call_id)["attempts"] == 2  # one repair round


async def test_non_json_output_is_invalid(engine, add_model):
    model = add_model("raw_prose", {"raw": "I think it's billing."})
    [result] = await engine.run(CLASSIFY, ["x"], model=model, use_cache=False)
    assert result.status == "invalid" and "not JSON" in result.error


async def test_retryable_errors_are_retried(engine, add_model, db):
    model = add_model("flaky", {"fail": "rate_limited", "fail_times": 1, "responses": {"x": "bug"}})
    [result] = await engine.run(CLASSIFY, ["x"], model=model, use_cache=False)
    assert result.status == "ok"
    assert call_row(db, result.call_id)["attempts"] == 2


async def test_zero_retries_still_makes_one_attempt(engine, add_model, db, monkeypatch):
    monkeypatch.setattr(engine.settings, "max_retries", 0)
    model = add_model("always_limited", {"fail": "rate_limited"})
    [result] = await engine.run(CLASSIFY, ["x"], model=model, use_cache=False)
    assert result.status == "error" and result.error_code == "rate_limited"
    assert call_row(db, result.call_id)["attempts"] == 1


async def test_permanent_errors_are_not_retried(engine, add_model, db):
    model = add_model("bad_auth", {"fail": "auth_error"})
    [result] = await engine.run(CLASSIFY, ["x"], model=model, use_cache=False)
    assert (result.status, result.error_code) == ("error", "auth_error")
    assert call_row(db, result.call_id)["attempts"] == 1


async def test_cache_hits_are_served_from_the_ledger(engine, add_model, db):
    model = add_model("cached", {"responses": {"refund": "billing"}})
    [first] = await engine.run(CLASSIFY, ["refund please"], model=model)
    [second] = await engine.run(CLASSIFY, ["refund please"], model=model)
    [fresh] = await engine.run(CLASSIFY, ["refund please"], model=model, use_cache=False)
    assert not first.cached and second.cached and not fresh.cached
    assert second.output == "billing"
    assert call_row(db, second.call_id)["cached_from"] == first.call_id


async def test_changing_the_model_profile_changes_the_cache_key(engine, add_model):
    model = add_model("versioned", {"responses": {"refund": "billing"}})
    await engine.run(CLASSIFY, ["refund"], model=model)
    add_model("versioned", {"responses": {"refund": "bug"}})
    [result] = await engine.run(CLASSIFY, ["refund"], model=model)
    assert not result.cached and result.output == "bug"


async def test_free_text_output(engine, add_model):
    model = add_model("texter", {"text": "  a summary  "})
    [result] = await engine.run(Spec(instructions="Summarise."), ["long text"], model=model, use_cache=False)
    assert (result.status, result.output) == ("ok", "a summary")


async def test_unknown_model_and_missing_default(engine, db):
    with pytest.raises(RequestError, match="unknown model profile"):
        await engine.run(CLASSIFY, ["x"], model="nope")
    with pytest.raises(RequestError, match="default_model"):
        await engine.run(CLASSIFY, ["x"])


async def test_default_model_setting(engine, add_model, db):
    add_model("default_one", {"responses": {"x": "bug"}})
    db.execute("UPDATE mod.settings SET value = 'default_one' WHERE key = 'default_model'")
    try:
        [result] = await engine.run(CLASSIFY, ["x"], use_cache=False)
        assert result.output == "bug"
    finally:
        db.execute("UPDATE mod.settings SET value = '' WHERE key = 'default_model'")


async def test_named_task_records_its_version(engine, add_model, db):
    model = add_model("task_model", {"responses": {"refund": "billing"}})
    db.execute("SELECT mod.create_task('ticket_type', 'Classify.', mod.enum_of('billing', 'bug'), %s)", (model,))
    spec = await engine.load_task("ticket_type")
    [result] = await engine.run(spec, ["refund"], use_cache=False)
    row = call_row(db, result.call_id)
    assert (result.output, row["task"], row["task_version"]) == ("billing", "ticket_type", 1)


async def test_invalid_output_schema_is_rejected(engine, add_model):
    model = add_model("any_model")
    with pytest.raises(RequestError) as exc:
        await engine.run(Spec(instructions="x", output_schema={"type": "nope"}), ["x"], model=model)
    assert exc.value.status == 422


def test_secrets_cannot_be_stored_in_profiles(db):
    with pytest.raises(Exception, match="must not contain secrets"):
        db.execute("""INSERT INTO mod.models (name, provider, model, params)
                      VALUES ('leaky', 'openai', 'x', '{"api_key": "sk-123"}')""")
