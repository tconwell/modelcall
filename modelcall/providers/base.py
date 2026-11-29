import os
from dataclasses import dataclass, field
from typing import Any, Optional, Protocol


@dataclass
class Completion:
    text: str
    input_tokens: Optional[int] = None
    output_tokens: Optional[int] = None
    reported_model: Optional[str] = None
    request_id: Optional[str] = None
    refused: bool = False
    truncated: bool = False
    cache_read_tokens: Optional[int] = None
    cache_write_tokens: Optional[int] = None


@dataclass
class ToolCall:
    id: str
    name: str
    input: dict


@dataclass
class Turn:
    """One assistant turn of a tool-using conversation (the agent).

    `raw` is the provider's own representation of the turn, passed back
    unchanged on later requests (Claude requires its thinking blocks back).
    """

    text: str
    tool_calls: list[ToolCall] = field(default_factory=list)
    raw: Any = None
    input_tokens: Optional[int] = None
    output_tokens: Optional[int] = None
    refused: bool = False
    truncated: bool = False
    cache_read_tokens: Optional[int] = None
    cache_write_tokens: Optional[int] = None


# Conversations are kept provider-neutral, as a list of:
#   {"role": "user", "content": str}
#   {"role": "assistant", "text": str, "tool_calls": [{"id", "name", "input"}], "provider": str, "raw": ...}
#   {"role": "tool", "results": [{"id", "name", "content": str, "is_error": bool}]}
# Tools are {"name", "description", "input_schema"}.


class ProviderError(Exception):
    """A provider failure, normalised. `retryable` failures may succeed on retry."""

    def __init__(self, code: str, message: str, retryable: bool = False):
        super().__init__(message)
        self.code = code
        self.retryable = retryable


class Provider(Protocol):
    async def complete(
        self,
        *,
        system: str,
        messages: list[dict],
        schema: Optional[dict],
        strict: bool,
    ) -> Completion: ...

    async def chat(self, *, system: str, messages: list[dict], tools: list[dict]) -> Turn: ...


# Optional capabilities, checked with hasattr:
#   async submit_batch(requests: [{custom_id, system, messages, schema, strict}]) -> batch id
#   async batch_status(batch_id) -> "in_progress" | "ended"
#   async batch_results(batch_id) -> {custom_id: Completion | ProviderError}
#   async embed(texts: list[str]) -> list[list[float]]


def api_key_from_env(params: dict) -> Optional[str]:
    """The key named by params.api_key_env, or None to let the SDK use its default variable."""
    var = params.get("api_key_env")
    if not var:
        return None
    key = os.environ.get(var)
    if not key:
        raise ProviderError("config_error", f"environment variable {var} (params.api_key_env) is not set")
    return key
