"""Provider adapters with the SDK call stubbed: request shape and error mapping."""

import uuid
from types import SimpleNamespace

import anthropic
import httpx2
import openai
import pytest

from modelcall.providers import ProviderError, create_provider
from modelcall.schema import envelope

SCHEMA = envelope({"type": "string", "enum": ["a", "b"]}, allow_abstain=False)
MESSAGES = [{"role": "user", "content": "<input>x</input>"}]


def stub(target, response=None, error=None):
    calls = []

    async def create(**kwargs):
        calls.append(kwargs)
        if error:
            raise error
        return response

    target.create = create
    return calls


def anthropic_message(text, stop_reason="end_turn"):
    return SimpleNamespace(
        content=[SimpleNamespace(type="thinking", thinking=""), SimpleNamespace(type="text", text=text)],
        usage=SimpleNamespace(input_tokens=10, output_tokens=3),
        model="claude-test", _request_id="req_1", stop_reason=stop_reason,
    )


async def test_anthropic_request_shape(monkeypatch):
    monkeypatch.setenv("MY_KEY", "sk-test")
    provider = create_provider("anthropic", "claude-opus-5-5",
                               {"api_key_env": "MY_KEY", "effort": "low", "max_tokens": 512}, timeout=5)
    assert provider.client.max_retries == 0
    calls = stub(provider.client.messages, anthropic_message('{"value": "a"}'))
    result = await provider.complete(system="sys", messages=MESSAGES, schema=SCHEMA, strict=True)
    assert result.text == '{"value": "a"}' and result.input_tokens == 10 and result.request_id == "req_1"
    sent = calls[0]
    assert sent["model"] == "claude-opus-5-5" and sent["max_tokens"] == 512
    # The system prompt (instructions, schema, few-shot examples) carries a cache breakpoint.
    assert sent["system"] == [{"type": "text", "text": "sys", "cache_control": {"type": "ephemeral"}}]
    assert sent["output_config"] == {"effort": "low", "format": {"type": "json_schema", "schema": SCHEMA}}


async def test_anthropic_non_strict_schema_is_not_sent_as_format():
    provider = create_provider("anthropic", "m", {}, timeout=5)
    calls = stub(provider.client.messages, anthropic_message("{}"))
    await provider.complete(system="s", messages=MESSAGES, schema=SCHEMA, strict=False)
    assert "output_config" not in calls[0]


async def test_anthropic_refusal_and_truncation():
    provider = create_provider("anthropic", "m", {}, timeout=5)
    stub(provider.client.messages, anthropic_message("", stop_reason="refusal"))
    assert (await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)).refused
    stub(provider.client.messages, anthropic_message("{", stop_reason="max_tokens"))
    assert (await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)).truncated


def http_error(cls, status):
    request = httpx2.Request("POST", "https://example.invalid")
    return cls("boom", response=httpx2.Response(status, request=request), body=None)


@pytest.mark.parametrize("status, cls, code, retryable", [
    (429, anthropic.RateLimitError, "rate_limited", True),
    (401, anthropic.AuthenticationError, "auth_error", False),
    (404, anthropic.NotFoundError, "config_error", False),
    (400, anthropic.BadRequestError, "bad_request", False),
    (529, anthropic.InternalServerError, "provider_unavailable", True),
])
async def test_anthropic_error_mapping(status, cls, code, retryable):
    provider = create_provider("anthropic", "m", {}, timeout=5)
    stub(provider.client.messages, error=http_error(cls, status))
    with pytest.raises(ProviderError) as exc:
        await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)
    assert (exc.value.code, exc.value.retryable) == (code, retryable)


def test_missing_key_env_is_a_config_error(monkeypatch):
    monkeypatch.delenv("NOT_SET_KEY", raising=False)
    with pytest.raises(ProviderError, match="NOT_SET_KEY"):
        create_provider("anthropic", "m", {"api_key_env": "NOT_SET_KEY"}, timeout=5)


def openai_completion(content, finish_reason="stop", refusal=None):
    return SimpleNamespace(
        choices=[SimpleNamespace(message=SimpleNamespace(content=content, refusal=refusal), finish_reason=finish_reason)],
        usage=SimpleNamespace(prompt_tokens=7, completion_tokens=2), model="gpt-test", id="chatcmpl-1",
    )


async def test_openai_compatible_request_shape():
    provider = create_provider("openai", "llama3", {"base_url": "http://localhost:11434/v1", "temperature": 0}, timeout=5)
    assert provider.client.max_retries == 0
    calls = stub(provider.client.chat.completions, openai_completion('{"value": "b"}'))
    result = await provider.complete(system="sys", messages=MESSAGES, schema=SCHEMA, strict=True)
    assert result.text == '{"value": "b"}' and result.output_tokens == 2
    sent = calls[0]
    assert sent["messages"][0] == {"role": "system", "content": "sys"} and sent["temperature"] == 0
    assert sent["response_format"]["type"] == "json_schema" and sent["response_format"]["json_schema"]["strict"]


async def test_openai_falls_back_to_json_mode():
    provider = create_provider("openai", "m", {"base_url": "http://x/v1", "structured_output": False}, timeout=5)
    calls = stub(provider.client.chat.completions, openai_completion("{}"))
    await provider.complete(system="s", messages=MESSAGES, schema=SCHEMA, strict=True)
    assert calls[0]["response_format"] == {"type": "json_object"}


async def test_openai_refusal_and_rate_limit():
    provider = create_provider("openai", "m", {"base_url": "http://x/v1"}, timeout=5)
    stub(provider.client.chat.completions, openai_completion(None, refusal="no"))
    assert (await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)).refused
    stub(provider.client.chat.completions, error=http_error(openai.RateLimitError, 429))
    with pytest.raises(ProviderError) as exc:
        await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)
    assert exc.value.retryable


# ----------------------------------------------------------------- tool use (the agent)
TOOLS = [{"name": "describe", "description": "d", "input_schema": {"type": "object", "properties": {}}}]


def transcript(provider_name, raw):
    return [
        {"role": "user", "content": "Goal: document"},
        {"role": "assistant", "text": "", "provider": provider_name, "raw": raw,
         "tool_calls": [{"id": "t1", "name": "describe", "input": {"relation": "s.a"}},
                        {"id": "t2", "name": "describe", "input": {"relation": "s.b"}}]},
        {"role": "tool", "results": [{"id": "t1", "name": "describe", "content": "A", "is_error": False},
                                     {"id": "t2", "name": "describe", "content": "nope", "is_error": True}]},
    ]


async def test_anthropic_chat_round_trips_raw_blocks():
    provider = create_provider("anthropic", "claude-opus-5-5", {}, timeout=5)
    tool_use = SimpleNamespace(type="tool_use", id="t3", name="describe", input={"relation": "s.c"})
    tool_use.model_dump = lambda **_: {"type": "tool_use", "id": "t3", "name": "describe", "input": {"relation": "s.c"}}
    thinking = SimpleNamespace(type="thinking", thinking="", signature="sig")
    thinking.model_dump = lambda **_: {"type": "thinking", "thinking": "", "signature": "sig"}
    response = SimpleNamespace(content=[thinking, tool_use], usage=SimpleNamespace(input_tokens=50, output_tokens=5),
                               stop_reason="tool_use")
    calls = stub(provider.client.messages, response)
    raw = [{"type": "thinking", "thinking": "", "signature": "earlier"},
           {"type": "tool_use", "id": "t1", "name": "describe", "input": {"relation": "s.a"}},
           {"type": "tool_use", "id": "t2", "name": "describe", "input": {"relation": "s.b"}}]
    turn = await provider.chat(system="sys", messages=transcript("anthropic", raw), tools=TOOLS)

    sent = calls[0]
    assert sent["tools"] == [{"name": "describe", "description": "d", "input_schema": {"type": "object", "properties": {}}}]
    assert "tool_choice" not in sent  # forced tool choice is rejected by current models
    assert sent["messages"][1] == {"role": "assistant", "content": raw}  # thinking passed back unchanged
    assert sent["messages"][2]["role"] == "user" and [b["tool_use_id"] for b in sent["messages"][2]["content"]] == ["t1", "t2"]
    assert sent["messages"][2]["content"][1]["is_error"] is True
    assert [(c.id, c.input) for c in turn.tool_calls] == [("t3", {"relation": "s.c"})]
    assert turn.raw[0]["signature"] == "sig" and turn.input_tokens == 50


async def test_anthropic_chat_rebuilds_turns_from_other_providers():
    provider = create_provider("anthropic", "m", {}, timeout=5)
    calls = stub(provider.client.messages, SimpleNamespace(
        content=[], usage=SimpleNamespace(input_tokens=1, output_tokens=1), stop_reason="end_turn"))
    await provider.chat(system="s", messages=transcript("openai", None), tools=TOOLS)
    assistant = calls[0]["messages"][1]["content"]
    assert [b["type"] for b in assistant] == ["tool_use", "tool_use"] and assistant[0]["id"] == "t1"


async def test_openai_chat_message_format():
    provider = create_provider("openai", "gpt", {"base_url": "http://x/v1"}, timeout=5)
    tool_call = SimpleNamespace(id="c9", function=SimpleNamespace(name="describe", arguments='{"relation": "s.c"}'))
    bad_call = SimpleNamespace(id="c10", function=SimpleNamespace(name="describe", arguments="{not json"))
    response = SimpleNamespace(
        choices=[SimpleNamespace(message=SimpleNamespace(content=None, refusal=None, tool_calls=[tool_call, bad_call]),
                                 finish_reason="tool_calls")],
        usage=SimpleNamespace(prompt_tokens=9, completion_tokens=3, prompt_tokens_details=SimpleNamespace(cached_tokens=4)),
        model="gpt", id="x")
    calls = stub(provider.client.chat.completions, response)
    turn = await provider.chat(system="sys", messages=transcript("openai", None), tools=TOOLS)
    assert (turn.input_tokens, turn.cache_read_tokens) == (5, 4)  # cached tokens are not counted twice

    sent = calls[0]
    assert sent["tools"][0] == {"type": "function", "function": {"name": "describe", "description": "d",
                                                                 "parameters": {"type": "object", "properties": {}}}}
    roles = [m["role"] for m in sent["messages"]]
    assert roles == ["system", "user", "assistant", "tool", "tool"]
    assert sent["messages"][2]["tool_calls"][0]["function"]["arguments"] == '{"relation": "s.a"}'
    assert sent["messages"][4] == {"role": "tool", "tool_call_id": "t2", "content": "nope"}
    assert turn.tool_calls[0].input == {"relation": "s.c"}
    assert turn.tool_calls[1].input == {"_unparsed": "{not json"}  # becomes a validation error for the agent


def item(dump, **attrs):
    obj = SimpleNamespace(**attrs)
    obj.model_dump = lambda **_: dump
    return obj


async def test_openai_agent_uses_the_responses_api(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test")
    # Reasoning models refuse function tools on Chat Completions, so OpenAI itself gets the Responses API.
    provider = create_provider("openai", "gpt-6-luna", {"max_tokens": 900, "reasoning_effort": "low"}, timeout=5)
    reasoning = item({"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "enc"}, type="reasoning")
    message = item({"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Next."}]},
                   type="message", content=[SimpleNamespace(type="output_text", text="Next.")])
    function_call = item({"type": "function_call", "call_id": "c9", "name": "describe", "arguments": '{"relation": "s.c"}'},
                         type="function_call", call_id="c9", name="describe", arguments='{"relation": "s.c"}')
    response = SimpleNamespace(
        output=[reasoning, message, function_call], status="completed", incomplete_details=None, error=None,
        usage=SimpleNamespace(input_tokens=1000, output_tokens=40,
                              input_tokens_details=SimpleNamespace(cached_tokens=800)))
    calls = stub(provider.client.responses, response)
    earlier = {"responses": [{"type": "reasoning", "id": "rs_0", "summary": [], "encrypted_content": "e0"},
                             {"type": "function_call", "call_id": "t1", "name": "describe", "arguments": "{}"},
                             {"type": "function_call", "call_id": "t2", "name": "describe", "arguments": "{}"}]}
    turn = await provider.chat(system="sys", messages=transcript("openai", earlier), tools=TOOLS)

    sent = calls[0]
    assert sent["instructions"] == "sys" and sent["store"] is False
    assert sent["include"] == ["reasoning.encrypted_content"]
    assert sent["reasoning"] == {"effort": "low"} and sent["max_output_tokens"] == 900
    assert sent["tools"] == [{"type": "function", "name": "describe", "description": "d",
                              "parameters": {"type": "object", "properties": {}}, "strict": False}]
    assert sent["input"][0] == {"role": "user", "content": "Goal: document"}
    assert sent["input"][1:4] == earlier["responses"]  # reasoning goes back unchanged
    assert sent["input"][4:] == [{"type": "function_call_output", "call_id": "t1", "output": "A"},
                                 {"type": "function_call_output", "call_id": "t2", "output": "nope"}]
    assert turn.text == "Next." and [(c.id, c.input) for c in turn.tool_calls] == [("c9", {"relation": "s.c"})]
    assert turn.raw == {"responses": [reasoning.model_dump(), message.model_dump(), function_call.model_dump()]}
    assert (turn.input_tokens, turn.cache_read_tokens, turn.output_tokens) == (200, 800, 40)


async def test_openai_agent_rebuilds_other_turns_and_reports_truncation(monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test")
    provider = create_provider("openai", "gpt", {}, timeout=5)
    calls = stub(provider.client.responses, SimpleNamespace(
        output=[], status="incomplete", incomplete_details=SimpleNamespace(reason="max_output_tokens"), error=None,
        usage=SimpleNamespace(input_tokens=5, output_tokens=5, input_tokens_details=None)))
    turn = await provider.chat(system="s", messages=transcript("anthropic", [{"type": "thinking"}]), tools=TOOLS)
    assert calls[0]["input"][1] == {"type": "function_call", "call_id": "t1", "name": "describe",
                                    "arguments": '{"relation": "s.a"}'}
    assert "reasoning" not in calls[0]
    assert turn.truncated and not turn.tool_calls

    monkeypatch.delenv("OPENAI_API_KEY")
    with pytest.raises(ProviderError) as exc:  # fails the run instead of crashing the runner
        create_provider("openai", "gpt", {}, timeout=5)
    assert exc.value.code == "config_error"
    monkeypatch.setenv("OPENAI_API_KEY", "sk-test")
    chat = create_provider("openai", "gpt", {"agent_api": "chat_completions"}, timeout=5)
    assert chat._agent_api() == "chat_completions"
    with pytest.raises(ProviderError, match="agent_api"):
        create_provider("openai", "gpt", {"agent_api": "assistants"}, timeout=5)._agent_api()


def test_prices_and_concurrency_do_not_change_the_profile_version(db, add_model):
    name = add_model(f"ver_{uuid.uuid4().hex[:6]}")

    def version():
        return db.execute("SELECT version FROM mod.models WHERE name = %s", (name,)).fetchone()[0]

    before = version()
    db.execute("""UPDATE mod.models SET params = params || '{"pricing": {"input_per_mtok": 1, "output_per_mtok": 2},
                  "max_concurrency": 3, "prompt_cache": false}' WHERE name = %s""", (name,))
    assert version() == before  # no re-evaluation, auto-approval stays on
    db.execute("""UPDATE mod.models SET params = params || '{"temperature": 0}' WHERE name = %s""", (name,))
    assert version() == before + 1


# ------------------------------------------------------------- Claude on cloud platforms
@pytest.mark.parametrize("platform, params, client_class", [
    ("bedrock", {"aws_region": "us-east-1"}, "AsyncAnthropicBedrockMantle"),
    ("vertex", {"project_id": "my-project", "region": "global"}, "AsyncAnthropicVertex"),
    ("foundry", {"resource": "my-resource", "api_key_env": "FOUNDRY_KEY"}, "AsyncAnthropicFoundry"),
])
async def test_cloud_platform_clients(monkeypatch, platform, params, client_class):
    monkeypatch.setenv("FOUNDRY_KEY", "k")
    provider = create_provider(platform, "claude-opus-5-5", {**params, "effort": "low"}, timeout=5)
    assert type(provider.client).__name__ == client_class and provider.client.max_retries == 0
    calls = stub(provider.client.messages, anthropic_message('{"value": "a"}'))
    result = await provider.complete(system="s", messages=MESSAGES, schema=SCHEMA, strict=True)
    assert result.text == '{"value": "a"}'
    assert calls[0]["output_config"]["format"]["type"] == "json_schema"


async def test_platform_auth_failures_are_config_errors():
    provider = create_provider("bedrock", "anthropic.claude-opus-5-5", {"aws_region": "us-east-1"}, timeout=5)
    stub(provider.client.messages, error=RuntimeError("Unable to locate credentials"))
    with pytest.raises(ProviderError) as exc:
        await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)
    assert exc.value.code == "config_error" and "credentials" in str(exc.value)


async def test_thinking_blocks_round_trip_on_bedrock():
    provider = create_provider("bedrock", "anthropic.claude-opus-5-5", {"aws_region": "us-east-1"}, timeout=5)
    calls = stub(provider.client.messages, SimpleNamespace(
        content=[], usage=SimpleNamespace(input_tokens=1, output_tokens=1), stop_reason="end_turn"))
    raw = [{"type": "thinking", "thinking": "", "signature": "s"},
           {"type": "tool_use", "id": "t1", "name": "describe", "input": {}},
           {"type": "tool_use", "id": "t2", "name": "describe", "input": {}}]
    await provider.chat(system="s", messages=transcript("bedrock", raw), tools=TOOLS)
    assert calls[0]["messages"][1]["content"] == raw


def test_cloud_credentials_cannot_be_stored_in_profiles(db):
    import psycopg

    with pytest.raises(psycopg.errors.RaiseException, match="must not contain secrets"):
        db.execute("""INSERT INTO mod.models (name, provider, model, params)
                      VALUES ('leaky_aws', 'bedrock', 'x', '{"aws_secret_key": "abc"}')""")
    db.execute("""INSERT INTO mod.models (name, provider, model, params)
                  VALUES ('ok_bedrock', 'bedrock', 'anthropic.claude-opus-5-5', '{"aws_region": "eu-west-1"}')
                  ON CONFLICT DO NOTHING""")


async def test_out_of_credit_is_not_retried_as_a_rate_limit():
    import httpx

    provider = create_provider("openai", "gpt-6-luna", {"base_url": "http://x/v1"}, timeout=5)
    body = {"message": "You have no credits remaining.", "type": "insufficient_quota", "param": None,
            "code": "credit_balance_exhausted"}
    request = httpx.Request("POST", "https://example.invalid")
    stub(provider.client.chat.completions,
         error=openai.RateLimitError("Error code: 429 - ...", response=httpx.Response(429, request=request), body=body))
    with pytest.raises(ProviderError) as exc:
        await provider.complete(system="s", messages=MESSAGES, schema=None, strict=False)
    assert exc.value.code == "quota_exceeded" and not exc.value.retryable
    assert str(exc.value) == "the API account has no credit left: You have no credits remaining."

    claude = create_provider("anthropic", "m", {}, timeout=5)
    low = anthropic.BadRequestError("Your credit balance is too low to access the Anthropic API.",
                                    response=httpx2.Response(400, request=httpx2.Request("POST", "https://x")), body=None)
    stub(claude.client.messages, error=low)
    with pytest.raises(ProviderError) as exc:
        await claude.complete(system="s", messages=MESSAGES, schema=None, strict=False)
    assert exc.value.code == "quota_exceeded"
