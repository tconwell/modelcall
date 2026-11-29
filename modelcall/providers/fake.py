import asyncio
import hashlib
import json
import math
import re
import uuid
from typing import Optional

from ..schema import ENVELOPE_KEY, synthesize
from ..text import fold, trigrams
from .base import Completion, ProviderError, ToolCall, Turn

_UNMATCHED = object()
_PACKED_INPUT = re.compile(r'<input id="(\d+)">\n(.*?)\n</input>', re.DOTALL)
# Batches submitted to fake providers, shared across instances (a worker restart keeps them).
BATCHES: dict[str, dict] = {}


class FakeProvider:
    """Deterministic provider for tests and demos without credentials.

    Profile params:
      responses: {"substring": value}. The longest key found in the input wins.
      text:      reply for free-text calls (default "ok").
      fail:      error code to raise on every call (retryable if it is rate_limited/timeout).
      fail_times: raise `fail` only for this many calls, then succeed.
      raw:       return this string verbatim (to exercise invalid-output handling).
      delay:     seconds to wait before answering.
      pack_drop: in a packed call, leave out the answers of inputs containing these substrings.
      cache_read: report this many cache-read input tokens per call.
      batch_polls: how many status checks a submitted batch stays in progress (default 0).
    Otherwise it returns a minimal value that satisfies the schema.

    For the agent (chat), params.script is a list of turns played in order,
    each {"text": ..., "tool_calls": [{"name": ..., "input": {...}}]}; after the
    script it answers params.final (default "Done."). Each turn reports 100
    input and 20 output tokens.

    embed() returns deterministic 64-dimension vectors of character trigrams,
    so similar strings get similar vectors.
    """

    name = "fake"

    def __init__(self, model: str, params: dict, timeout: float):
        self.params = params
        self.calls = 0

    async def _maybe_fail(self) -> None:
        self.calls += 1
        if self.params.get("delay"):
            await asyncio.sleep(self.params["delay"])
        fail = self.params.get("fail")
        if fail and self.calls <= self.params.get("fail_times", float("inf")):
            raise ProviderError(fail, f"fake failure: {fail}", retryable=fail in ("rate_limited", "timeout"))

    async def chat(self, *, system: str, messages: list[dict], tools: list[dict]) -> Turn:
        await self._maybe_fail()
        self.last_messages = messages
        turn_index = sum(1 for m in messages if m["role"] == "assistant")
        script = self.params.get("script", [])
        if turn_index >= len(script):
            return Turn(text=self.params.get("final", "Done."), input_tokens=100, output_tokens=20)
        step = script[turn_index]
        calls = [ToolCall(id=f"call_{turn_index}_{i}", name=c["name"], input=c.get("input", {}))
                 for i, c in enumerate(step.get("tool_calls", []))]
        return Turn(text=step.get("text", ""), tool_calls=calls, raw={"turn": turn_index},
                    input_tokens=100, output_tokens=20)

    def _answer(self, text: str, value_schema: Optional[dict]):
        # The longest matching key wins (profile params are jsonb, which does not keep key order).
        for needle, answer in sorted(self.params.get("responses", {}).items(), key=lambda kv: -len(kv[0])):
            if needle in text:
                return answer
        if value_schema is None:
            return _UNMATCHED
        return synthesize(value_schema)

    def _respond(self, system: str, user: str, schema: Optional[dict]) -> Completion:
        tokens = {"input_tokens": len(system + user) // 4, "output_tokens": 1,
                  "cache_read_tokens": self.params.get("cache_read")}
        if "raw" in self.params:
            return Completion(text=self.params["raw"], **tokens)
        if schema is not None and "items" in schema.get("properties", {}):
            item_schema = schema["properties"]["items"]["items"]["properties"][ENVELOPE_KEY]
            items = []
            for number, text in _PACKED_INPUT.findall(user):
                if any(needle in text for needle in self.params.get("pack_drop", [])):
                    continue
                items.append({"id": int(number), ENVELOPE_KEY: self._answer(text, item_schema)})
            tokens["output_tokens"] = max(1, len(items))
            return Completion(text=json.dumps({"items": items}), **tokens)
        if schema is None:
            value = self._answer(user, None)
            return Completion(text=self.params.get("text", "ok") if value is _UNMATCHED else value, **tokens)
        value = self._answer(user, schema["properties"][ENVELOPE_KEY])
        return Completion(text=json.dumps({ENVELOPE_KEY: value}), **tokens)

    async def complete(
        self, *, system: str, messages: list[dict], schema: Optional[dict], strict: bool
    ) -> Completion:
        await self._maybe_fail()
        self.last_system = system
        return self._respond(system, messages[0]["content"], schema)  # later turns are repair prompts

    async def embed(self, texts: list[str]) -> list[list[float]]:
        await self._maybe_fail()
        vectors = []
        for text in texts:
            vector = [0.0] * 64
            for gram in trigrams(fold(text)):
                vector[int(hashlib.md5(gram.encode("utf-8")).hexdigest(), 16) % 64] += 1.0
            norm = math.sqrt(sum(v * v for v in vector)) or 1.0
            vectors.append([v / norm for v in vector])
        return vectors

    # ------------------------------------------------------------- batches
    async def submit_batch(self, requests: list[dict]) -> str:
        await self._maybe_fail()
        batch_id = f"fakebatch_{uuid.uuid4().hex[:12]}"
        results = {}
        for r in requests:
            if any(needle in r["messages"][0]["content"] for needle in self.params.get("batch_errors", [])):
                results[r["custom_id"]] = ProviderError("provider_unavailable", "fake batch item error", retryable=True)
            else:
                results[r["custom_id"]] = self._respond(r["system"], r["messages"][0]["content"], r["schema"])
        BATCHES[batch_id] = {"polls_left": int(self.params.get("batch_polls", 0)), "results": results}
        return batch_id

    async def batch_status(self, batch_id: str) -> str:
        batch = BATCHES.get(batch_id)
        if batch is None:
            raise ProviderError("config_error", f"unknown batch {batch_id}")
        if batch["polls_left"] > 0:
            batch["polls_left"] -= 1
            return "in_progress"
        return "ended"

    async def batch_results(self, batch_id: str) -> dict:
        return dict(BATCHES[batch_id]["results"])
