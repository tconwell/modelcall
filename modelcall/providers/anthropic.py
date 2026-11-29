import inspect
from typing import Any, Awaitable, Callable, Optional

import anthropic

from .base import Completion, ProviderError, ToolCall, Turn, api_key_from_env


CLAUDE_PLATFORMS = ("anthropic", "bedrock", "vertex", "foundry")  # same Messages API content blocks


def _client(platform: str, params: dict, timeout: float) -> Any:
    """The SDK client for a platform. The engine owns retries, so SDK retries are off."""
    common = {"max_retries": 0, "timeout": timeout}
    try:
        if platform == "bedrock":
            # Amazon Bedrock's Messages API (Mantle). Credentials: the AWS chain
            # (environment, profile, instance or task role), or a Bedrock API key.
            return anthropic.AsyncAnthropicBedrockMantle(
                aws_region=params.get("aws_region"), aws_profile=params.get("aws_profile"),
                api_key=api_key_from_env(params), base_url=params.get("base_url"), **common)
        if platform == "vertex":
            # Google Cloud Vertex AI. Credentials: Application Default Credentials.
            return anthropic.AsyncAnthropicVertex(
                project_id=params.get("project_id"), region=params.get("region", "global"),
                base_url=params.get("base_url"), **common)
        if platform == "foundry":
            # Microsoft Foundry: resource name (or base_url) and an API key.
            return anthropic.AsyncAnthropicFoundry(
                resource=params.get("resource"), api_key=api_key_from_env(params),
                base_url=params.get("base_url"), **common)
        return anthropic.AsyncAnthropic(api_key=api_key_from_env(params), base_url=params.get("base_url"), **common)
    except ProviderError:
        raise
    except Exception as exc:  # missing region, project or credentials libraries
        raise ProviderError("config_error", f"cannot set up the {platform} client: {exc}") from exc


class AnthropicProvider:
    """Claude via the Messages API, first-party or on Amazon Bedrock, Google Cloud
    Vertex AI or Microsoft Foundry. Structured output uses output_config.format.

    Profile params, all platforms: max_tokens (default 16000), effort,
    prompt_cache (default true: the system prompt, which holds the
    instructions, schema and few-shot examples, carries a cache breakpoint),
    extra_headers / extra_body (passed through, e.g. to enable refusal fallbacks).
      anthropic: api_key_env, base_url
      bedrock:   aws_region, aws_profile, api_key_env (a Bedrock API key; else the AWS credential chain)
      vertex:    project_id, region (default global); Application Default Credentials
      foundry:   resource (or base_url), api_key_env
    Provider batch mode (mod.attach mode => 'batch') uses the Message Batches API.
    """

    def __init__(self, model: str, params: dict, timeout: float, platform: str = "anthropic"):
        self.name = platform
        self.model = model
        self.params = params
        self.client = _client(platform, params, timeout)

    def _system(self, system: str) -> Any:
        if self.params.get("prompt_cache", True):
            return [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}]
        return system

    def _base_kwargs(self, system: str, messages: list) -> dict:
        kwargs: dict = {
            "model": self.model,
            "max_tokens": int(self.params.get("max_tokens", 16000)),
            "system": self._system(system),
            "messages": messages,
        }
        if self.params.get("effort"):
            kwargs["output_config"] = {"effort": self.params["effort"]}
        if self.params.get("extra_headers"):
            kwargs["extra_headers"] = self.params["extra_headers"]
        if self.params.get("extra_body"):
            kwargs["extra_body"] = self.params["extra_body"]
        return kwargs

    def _completion_kwargs(self, system: str, messages: list, schema: Optional[dict], strict: bool) -> dict:
        kwargs = self._base_kwargs(system, messages)
        if schema is not None and strict:
            kwargs.setdefault("output_config", {})["format"] = {"type": "json_schema", "schema": schema}
        return kwargs

    async def _call(self, fn: Callable[..., Awaitable[Any]], **kwargs: Any) -> Any:
        try:
            return await fn(**kwargs)
        except anthropic.APITimeoutError as exc:
            raise ProviderError("timeout", str(exc), retryable=True) from exc
        except anthropic.APIConnectionError as exc:
            raise ProviderError("provider_unavailable", str(exc), retryable=True) from exc
        except anthropic.RateLimitError as exc:
            raise ProviderError("rate_limited", exc.message, retryable=True) from exc
        except (anthropic.AuthenticationError, anthropic.PermissionDeniedError) as exc:
            raise ProviderError("auth_error", exc.message) from exc
        except anthropic.NotFoundError as exc:
            raise ProviderError("config_error", f"model or endpoint not found: {exc.message}") from exc
        except anthropic.BadRequestError as exc:
            if "credit balance" in str(exc.message).lower():
                raise ProviderError("quota_exceeded", f"the API account has no credit left: {exc.message}") from exc
            raise ProviderError("bad_request", exc.message) from exc
        except anthropic.APIStatusError as exc:
            if exc.status_code >= 500 or exc.status_code in (408, 409):
                raise ProviderError("provider_unavailable", exc.message, retryable=True) from exc
            raise ProviderError("bad_request", exc.message) from exc
        except anthropic.AnthropicError as exc:
            raise ProviderError("bad_request", str(exc)) from exc
        except ProviderError:
            raise
        except Exception as exc:
            # Raised by platform auth before any request is sent, e.g. botocore's
            # NoCredentialsError or google.auth's DefaultCredentialsError.
            raise ProviderError("config_error", f"{self.name}: {type(exc).__name__}: {exc}") from exc

    async def _create(self, kwargs: dict):
        return await self._call(self.client.messages.create, **kwargs)

    @staticmethod
    def _completion(response: Any) -> Completion:
        usage = response.usage
        return Completion(
            text="".join(block.text for block in response.content if block.type == "text"),
            input_tokens=usage.input_tokens,
            output_tokens=usage.output_tokens,
            cache_read_tokens=getattr(usage, "cache_read_input_tokens", None),
            cache_write_tokens=getattr(usage, "cache_creation_input_tokens", None),
            reported_model=response.model,
            request_id=getattr(response, "_request_id", None),
            refused=response.stop_reason == "refusal",
            truncated=response.stop_reason == "max_tokens",
        )

    async def complete(
        self, *, system: str, messages: list[dict], schema: Optional[dict], strict: bool
    ) -> Completion:
        response = await self._create(self._completion_kwargs(system, messages, schema, strict))
        return self._completion(response)

    async def chat(self, *, system: str, messages: list[dict], tools: list[dict]) -> Turn:
        kwargs = self._base_kwargs(system, to_anthropic_messages(messages))
        kwargs["tools"] = [
            {"name": t["name"], "description": t["description"], "input_schema": t["input_schema"]} for t in tools
        ]
        response = await self._create(kwargs)
        return Turn(
            text="".join(block.text for block in response.content if block.type == "text"),
            tool_calls=[ToolCall(id=b.id, name=b.name, input=b.input if isinstance(b.input, dict) else {})
                        for b in response.content if b.type == "tool_use"],
            # Every block, thinking included, goes back unchanged on the next request.
            raw=[block.model_dump(mode="json", exclude_none=True) for block in response.content],
            input_tokens=response.usage.input_tokens,
            output_tokens=response.usage.output_tokens,
            cache_read_tokens=getattr(response.usage, "cache_read_input_tokens", None),
            cache_write_tokens=getattr(response.usage, "cache_creation_input_tokens", None),
            refused=response.stop_reason == "refusal",
            truncated=response.stop_reason == "max_tokens",
        )

    # ------------------------------------------------------------- batches
    async def submit_batch(self, requests: list[dict]) -> str:
        """Message Batches API: about half price, results within 24 hours."""
        batch_requests = []
        for r in requests:
            params = self._completion_kwargs(r["system"], r["messages"], r["schema"], r["strict"])
            params.pop("extra_headers", None)
            params.update(params.pop("extra_body", None) or {})
            batch_requests.append({"custom_id": r["custom_id"], "params": params})
        batch = await self._call(self.client.messages.batches.create, requests=batch_requests)
        return batch.id

    async def batch_status(self, batch_id: str) -> str:
        batch = await self._call(self.client.messages.batches.retrieve, message_batch_id=batch_id)
        return "ended" if batch.processing_status == "ended" else "in_progress"

    async def batch_results(self, batch_id: str) -> dict:
        async def fetch(**kwargs: Any) -> dict:
            stream = self.client.messages.batches.results(**kwargs)
            if inspect.isawaitable(stream):
                stream = await stream
            out: dict = {}
            async for item in stream:
                result = item.result
                if result.type == "succeeded":
                    out[item.custom_id] = self._completion(result.message)
                elif result.type == "errored":
                    error = getattr(result, "error", None)
                    inner = getattr(error, "error", error)
                    kind = getattr(inner, "type", "error")
                    message = getattr(inner, "message", str(error))
                    out[item.custom_id] = ProviderError(
                        "bad_request" if kind == "invalid_request_error" or kind == "invalid_request" else
                        "provider_unavailable", f"batch request errored: {kind}: {message}",
                        retryable=kind not in ("invalid_request_error", "invalid_request"))
                else:  # canceled or expired
                    out[item.custom_id] = ProviderError("provider_unavailable", f"batch request {result.type}",
                                                        retryable=True)
            return out

        return await self._call(fetch, message_batch_id=batch_id)


def to_anthropic_messages(messages: list[dict]) -> list[dict]:
    out: list[dict] = []
    for m in messages:
        if m["role"] == "user":
            out.append({"role": "user", "content": m["content"]})
        elif m["role"] == "assistant":
            if m.get("provider") in CLAUDE_PLATFORMS and m.get("raw"):
                content = m["raw"]
            else:  # produced by another provider: rebuild from the neutral form
                content = ([{"type": "text", "text": m["text"]}] if m.get("text") else []) + [
                    {"type": "tool_use", "id": c["id"], "name": c["name"], "input": c["input"]}
                    for c in m.get("tool_calls", [])
                ]
            out.append({"role": "assistant", "content": content or [{"type": "text", "text": "(no output)"}]})
        elif m["role"] == "tool":
            # All results of one turn go back in a single user message.
            out.append({"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": r["id"], "content": r["content"], "is_error": r["is_error"]}
                for r in m["results"]
            ]})
    return out
