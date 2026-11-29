import json
from typing import Optional

import openai

from .base import Completion, ProviderError, ToolCall, Turn, api_key_from_env


class OpenAICompatProvider:
    """OpenAI or any Chat Completions-compatible endpoint (vLLM, Ollama, Azure,
    Databricks, ...).

    Profile params: base_url, api_key_env, max_tokens or max_completion_tokens,
    temperature, reasoning_effort, structured_output (default true: send strict
    json_schema when the schema allows it; set false for endpoints without
    support), json_mode (default true: otherwise ask for a JSON object),
    extra_headers / extra_body. OpenAI caches long prompt prefixes by itself;
    cached tokens are reported separately. Provider batch mode uses the OpenAI
    Batch API (not offered by most compatible servers). An embeddings profile
    names its model the same way.

    The agent (tool use) goes through the Responses API on OpenAI itself,
    because reasoning models reject function tools on Chat Completions unless
    reasoning is off. Compatible servers (params.base_url) keep Chat
    Completions; params.agent_api ("responses" or "chat_completions") overrides.
    """

    name = "openai"

    def __init__(self, model: str, params: dict, timeout: float):
        self.model = model
        self.params = params
        try:
            self.client = openai.AsyncOpenAI(
                api_key=api_key_from_env(params) or ("unused" if params.get("base_url") else None),
                base_url=params.get("base_url"),
                max_retries=0,
                timeout=timeout,
            )
        except openai.OpenAIError as exc:  # no OPENAI_API_KEY: a configuration problem, not a crash
            raise ProviderError("config_error", str(exc)) from exc

    def _base_kwargs(self, system: str, messages: list) -> dict:
        kwargs: dict = {
            "model": self.model,
            "messages": [{"role": "system", "content": system}, *messages],
        }
        for key in ("max_tokens", "max_completion_tokens", "temperature", "reasoning_effort"):
            if key in self.params:
                kwargs[key] = self.params[key]
        if self.params.get("extra_headers"):
            kwargs["extra_headers"] = self.params["extra_headers"]
        if self.params.get("extra_body"):
            kwargs["extra_body"] = self.params["extra_body"]
        return kwargs

    def _completion_kwargs(self, system: str, messages: list, schema: Optional[dict], strict: bool) -> dict:
        kwargs = self._base_kwargs(system, messages)
        if schema is not None:
            if strict and self.params.get("structured_output", True):
                kwargs["response_format"] = {
                    "type": "json_schema",
                    "json_schema": {"name": "output", "schema": schema, "strict": True},
                }
            elif self.params.get("json_mode", True):
                kwargs["response_format"] = {"type": "json_object"}
        return kwargs

    async def _create(self, kwargs: dict):
        response = await self._call(self.client.chat.completions.create, **kwargs)
        if not response.choices:
            raise ProviderError("provider_unavailable", "response contained no choices", retryable=True)
        return response

    async def _call(self, fn, **kwargs):
        try:
            return await fn(**kwargs)
        except openai.APITimeoutError as exc:
            raise ProviderError("timeout", str(exc), retryable=True) from exc
        except openai.APIConnectionError as exc:
            raise ProviderError("provider_unavailable", str(exc), retryable=True) from exc
        except openai.RateLimitError as exc:
            if _error_code(exc) in QUOTA_CODES:
                # Out of credit is not a rate limit: retrying at once cannot help.
                raise ProviderError("quota_exceeded", f"the API account has no credit left: {_error_message(exc)}") from exc
            raise ProviderError("rate_limited", _error_message(exc), retryable=True) from exc
        except (openai.AuthenticationError, openai.PermissionDeniedError) as exc:
            raise ProviderError("auth_error", exc.message) from exc
        except openai.NotFoundError as exc:
            raise ProviderError("config_error", f"model or endpoint not found: {exc.message}") from exc
        except openai.BadRequestError as exc:
            raise ProviderError("bad_request", exc.message) from exc
        except openai.APIStatusError as exc:
            if exc.status_code >= 500 or exc.status_code in (408, 409):
                raise ProviderError("provider_unavailable", exc.message, retryable=True) from exc
            raise ProviderError("bad_request", exc.message) from exc
        except openai.OpenAIError as exc:
            raise ProviderError("bad_request", str(exc)) from exc

    async def complete(
        self, *, system: str, messages: list[dict], schema: Optional[dict], strict: bool
    ) -> Completion:
        response = await self._create(self._completion_kwargs(system, messages, schema, strict))
        return _completion(response)

    async def embed(self, texts: list[str]) -> list[list[float]]:
        kwargs: dict = {"model": self.model, "input": texts}
        if self.params.get("dimensions"):
            kwargs["dimensions"] = int(self.params["dimensions"])
        response = await self._call(self.client.embeddings.create, **kwargs)
        return [list(d.embedding) for d in sorted(response.data, key=lambda d: d.index)]

    # ------------------------------------------------------------- batches
    async def submit_batch(self, requests: list[dict]) -> str:
        lines = []
        for r in requests:
            body = self._completion_kwargs(r["system"], r["messages"], r["schema"], r["strict"])
            body.pop("extra_headers", None)
            body.update(body.pop("extra_body", None) or {})
            lines.append(json.dumps({"custom_id": r["custom_id"], "method": "POST",
                                     "url": "/v1/chat/completions", "body": body}))
        upload = await self._call(self.client.files.create,
                                  file=("modelcall-batch.jsonl", "\n".join(lines).encode("utf-8")), purpose="batch")
        batch = await self._call(self.client.batches.create, input_file_id=upload.id,
                                 endpoint="/v1/chat/completions", completion_window="24h")
        return batch.id

    async def batch_status(self, batch_id: str) -> str:
        batch = await self._call(self.client.batches.retrieve, batch_id=batch_id)
        return "ended" if batch.status in ("completed", "failed", "expired", "cancelled") else "in_progress"

    async def batch_results(self, batch_id: str) -> dict:
        batch = await self._call(self.client.batches.retrieve, batch_id=batch_id)
        out: dict = {}
        for file_id in (batch.output_file_id, batch.error_file_id):
            if not file_id:
                continue
            content = await self._call(self.client.files.content, file_id=file_id)
            for line in content.text.splitlines():
                if not line.strip():
                    continue
                entry = json.loads(line)
                response, error = entry.get("response") or {}, entry.get("error")
                if error or response.get("status_code") != 200:
                    message = (error or {}).get("message") or json.dumps(response.get("body"))[:500]
                    status = response.get("status_code") or 0
                    out[entry["custom_id"]] = ProviderError(
                        "rate_limited" if status == 429 else "bad_request" if 400 <= status < 500 else
                        "provider_unavailable", f"batch request failed: {message}",
                        retryable=status == 429 or status >= 500 or status == 0)
                else:
                    out[entry["custom_id"]] = _completion(_Obj(response["body"]))
        return out

    def _agent_api(self) -> str:
        api = self.params.get("agent_api") or ("chat_completions" if self.params.get("base_url") else "responses")
        if api not in ("responses", "chat_completions"):
            raise ProviderError("config_error", "params.agent_api must be responses or chat_completions")
        return api

    async def chat(self, *, system: str, messages: list[dict], tools: list[dict]) -> Turn:
        if self._agent_api() == "responses":
            return await self._chat_responses(system, messages, tools)
        kwargs = self._base_kwargs(system, to_openai_messages(messages))
        kwargs["tools"] = [
            {"type": "function",
             "function": {"name": t["name"], "description": t["description"], "parameters": t["input_schema"]}}
            for t in tools
        ]
        response = await self._create(kwargs)
        choice = response.choices[0]
        usage = response.usage
        calls = []
        for call in choice.message.tool_calls or []:
            try:
                arguments = json.loads(call.function.arguments or "{}")
            except ValueError:
                arguments = None
            # Unparseable arguments become a validation error for the agent to fix.
            calls.append(ToolCall(id=call.id, name=call.function.name,
                                  input=arguments if isinstance(arguments, dict)
                                  else {"_unparsed": call.function.arguments}))
        details = getattr(usage, "prompt_tokens_details", None) if usage else None
        cached = (getattr(details, "cached_tokens", None) or 0) if details else 0
        return Turn(
            text=choice.message.content or "",
            tool_calls=calls,
            # input_tokens counts uncached prompt tokens, as for completions
            input_tokens=(usage.prompt_tokens - cached) if usage and usage.prompt_tokens is not None else None,
            output_tokens=usage.completion_tokens if usage else None,
            cache_read_tokens=cached or None,
            refused=bool(getattr(choice.message, "refusal", None)),
            truncated=choice.finish_reason == "length",
        )

    async def _chat_responses(self, system: str, messages: list[dict], tools: list[dict]) -> Turn:
        kwargs: dict = {
            "model": self.model,
            "instructions": system,
            "input": to_responses_input(messages),
            "tools": [{"type": "function", "name": t["name"], "description": t["description"],
                       "parameters": t["input_schema"], "strict": False} for t in tools],
            # Nothing is kept at OpenAI; reasoning comes back encrypted and is passed back on the next turn.
            "store": False,
            "include": ["reasoning.encrypted_content"],
        }
        max_tokens = self.params.get("max_completion_tokens", self.params.get("max_tokens"))
        if max_tokens:
            kwargs["max_output_tokens"] = max_tokens
        if "temperature" in self.params:
            kwargs["temperature"] = self.params["temperature"]
        if self.params.get("reasoning_effort"):
            kwargs["reasoning"] = {"effort": self.params["reasoning_effort"]}
        if self.params.get("extra_headers"):
            kwargs["extra_headers"] = self.params["extra_headers"]
        if self.params.get("extra_body"):
            kwargs["extra_body"] = self.params["extra_body"]
        response = await self._call(self.client.responses.create, **kwargs)
        if getattr(response, "error", None):
            raise ProviderError("provider_unavailable", getattr(response.error, "message", None) or str(response.error),
                                retryable=True)

        text, calls, refused = [], [], False
        for item in response.output or []:
            if item.type == "message":
                for part in item.content or []:
                    if part.type == "output_text":
                        text.append(part.text)
                    elif part.type == "refusal":
                        refused = True
            elif item.type == "function_call":
                try:
                    arguments = json.loads(item.arguments or "{}")
                except ValueError:
                    arguments = None
                calls.append(ToolCall(id=item.call_id, name=item.name,
                                      input=arguments if isinstance(arguments, dict) else {"_unparsed": item.arguments}))
        usage = response.usage
        details = getattr(usage, "input_tokens_details", None) if usage else None
        cached = (getattr(details, "cached_tokens", None) or 0) if details else 0
        incomplete = getattr(response, "incomplete_details", None)
        return Turn(
            text="".join(text),
            tool_calls=calls,
            # Every output item (reasoning included) goes back unchanged on the next request.
            raw={"responses": [_dump(item) for item in response.output or []]},
            input_tokens=(usage.input_tokens - cached) if usage and usage.input_tokens is not None else None,
            output_tokens=usage.output_tokens if usage else None,
            cache_read_tokens=cached or None,
            refused=refused or getattr(incomplete, "reason", None) == "content_filter",
            truncated=response.status == "incomplete" and getattr(incomplete, "reason", None) == "max_output_tokens",
        )


QUOTA_CODES = {"insufficient_quota", "credit_balance_exhausted", "billing_hard_limit_reached"}


def _error_code(exc: openai.APIStatusError) -> Optional[str]:
    body = exc.body if isinstance(getattr(exc, "body", None), dict) else {}
    inner = body.get("error") if isinstance(body.get("error"), dict) else body
    return getattr(exc, "code", None) or inner.get("code") or inner.get("type")


def _error_message(exc: openai.APIStatusError) -> str:
    """The provider's own message, without the status line and JSON dump."""
    body = exc.body if isinstance(getattr(exc, "body", None), dict) else {}
    inner = body.get("error") if isinstance(body.get("error"), dict) else body
    return inner.get("message") or exc.message


class _Obj:
    """Attribute access over a JSON response body (batch results)."""

    def __init__(self, data):
        self._data = data

    def __getattr__(self, name):
        value = self._data.get(name) if isinstance(self._data, dict) else None
        if isinstance(value, dict):
            return _Obj(value)
        if isinstance(value, list):
            return [_Obj(v) if isinstance(v, dict) else v for v in value]
        return value


def _completion(response) -> Completion:
    choice = response.choices[0]
    usage = response.usage
    details = getattr(usage, "prompt_tokens_details", None) if usage else None
    cached = (getattr(details, "cached_tokens", None) or 0) if details else 0
    return Completion(
        text=choice.message.content or "",
        # input_tokens counts uncached prompt tokens, as with the Anthropic API
        input_tokens=(usage.prompt_tokens - cached) if usage and usage.prompt_tokens is not None else None,
        output_tokens=usage.completion_tokens if usage else None,
        cache_read_tokens=cached or None,
        reported_model=response.model,
        request_id=response.id,
        refused=bool(getattr(choice.message, "refusal", None)),
        truncated=choice.finish_reason == "length",
    )


def _dump(item) -> dict:
    return item.model_dump(mode="json", exclude_none=True) if hasattr(item, "model_dump") else dict(item)


def to_responses_input(messages: list[dict]) -> list[dict]:
    """The neutral transcript as Responses API input items."""
    out: list[dict] = []
    for m in messages:
        if m["role"] == "user":
            out.append({"role": "user", "content": m["content"]})
        elif m["role"] == "assistant":
            raw = m.get("raw")
            if m.get("provider") == "openai" and isinstance(raw, dict) and isinstance(raw.get("responses"), list):
                out.extend(raw["responses"])
            else:  # produced by another provider or API: rebuild from the neutral form
                if m.get("text"):
                    out.append({"role": "assistant", "content": m["text"]})
                out.extend({"type": "function_call", "call_id": c["id"], "name": c["name"],
                            "arguments": json.dumps(c["input"])} for c in m.get("tool_calls", []))
        elif m["role"] == "tool":
            out.extend({"type": "function_call_output", "call_id": r["id"], "output": r["content"]}
                       for r in m["results"])
    return out


def to_openai_messages(messages: list[dict]) -> list[dict]:
    out: list[dict] = []
    for m in messages:
        if m["role"] == "user":
            out.append({"role": "user", "content": m["content"]})
        elif m["role"] == "assistant":
            message: dict = {"role": "assistant", "content": m.get("text") or None}
            if m.get("tool_calls"):
                message["tool_calls"] = [
                    {"id": c["id"], "type": "function",
                     "function": {"name": c["name"], "arguments": json.dumps(c["input"])}}
                    for c in m["tool_calls"]
                ]
            out.append(message)
        elif m["role"] == "tool":
            out.extend({"role": "tool", "tool_call_id": r["id"], "content": r["content"]} for r in m["results"])
    return out
