"""The resolver: turns values that mod.resolve could not map into crosswalk proposals.

Each round claims a batch from mod.resolution_queue (FOR UPDATE SKIP LOCKED,
with a lease), ranks the domain's codes against each raw value, and asks the
model to pick one of the closest candidates or none, through Engine.run, so the
answer is schema-validated and recorded in mod.calls. mod.complete_resolutions
then records a proposal (or, under a measured auto-approval rule, the
crosswalk) or marks the value as having no match.

Candidate ranking happens here rather than in SQL so that the core needs no
extensions (pg_trgm): character trigrams over accent-stripped, case-folded
names, plus whole-token overlap. A domain with an embedding model and a large
code set (above embed_threshold codes) is ranked by embeddings instead:
in SQL with pgvector when it is installed, otherwise in the engine for code
sets up to MAX_ENGINE_EMBEDDINGS.
"""

import asyncio
import hashlib
import logging
import math
import os
import socket
from collections import defaultdict
from typing import Any, Optional

import psycopg
from psycopg import sql
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .agent import _sleep_unless, _wait_for_notify
from .inference import Engine, RequestError, Spec
from .text import fold, similarity  # noqa: F401  (re-exported for callers and tests)
from .worker import RETRYABLE

log = logging.getLogger("modelcall.resolver")

CHANNEL = "modelcall_resolve"
WHOLE_SET_LIMIT = 100  # code sets up to this size are sent whole
MAX_CANDIDATES = 20    # otherwise, this many closest codes
MAX_CODES = 100_000
MAX_ENGINE_EMBEDDINGS = 50_000
EMBED_BATCH = 100

INSTRUCTIONS = """\
Map a raw value from a source system to the code it refers to in the "{domain}" code set.{description}
The input gives the raw value, its context (the source system or field, when known) and the candidate codes \
closest to it. Choose a candidate only if it clearly means the same thing as the raw value: an abbreviation, \
alternative name, translation, misspelling or different formatting of it. If no candidate does, or the value is \
ambiguous, answer null for key. In reason, say briefly why."""


class CodeSet:
    def __init__(self, codes: list[dict]):
        self.codes = codes  # {"key", "label", "aliases"}
        self.folded = [[fold(n) for n in [c["key"], c["label"], *c["aliases"]] if n] for c in codes]
        self.keys = {c["key"] for c in codes}
        self.by_key = {c["key"]: c for c in codes}

    def candidates(self, raw: str, limit: int = MAX_CANDIDATES, whole_set_limit: int = WHOLE_SET_LIMIT) -> list[dict]:
        if len(self.codes) <= max(limit, whole_set_limit):
            return self.codes
        target = fold(raw)
        scored = sorted(((max((similarity(target, n) for n in names), default=0.0), i)
                         for i, names in enumerate(self.folded)), reverse=True)
        return [self.codes[i] for _, i in scored[:limit]]


def code_text(code: dict) -> str:
    """What is embedded for a code: its label (or key) and aliases."""
    return " | ".join(x for x in [code["label"] or code["key"], *code["aliases"]] if x)


def cosine(a: list[float], b: list[float]) -> float:
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a)) or 1.0
    nb = math.sqrt(sum(y * y for y in b)) or 1.0
    return dot / (na * nb)


class Resolver:
    def __init__(self, engine: Engine, name: Optional[str] = None):
        settings = engine.settings
        self.engine = engine
        self.name = name or f"{socket.gethostname()}:{os.getpid()}:resolver"
        self.batch_size = settings.worker_batch_size
        self.lease_seconds = settings.worker_lease_seconds
        self.poll_seconds = settings.worker_poll_seconds
        self.retry_base_seconds = settings.worker_retry_base_seconds
        self.max_attempts = settings.worker_max_attempts
        self._pgvector: Optional[bool] = None

    async def run_once(self) -> int:
        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute("SELECT * FROM mod.claim_resolutions(%s, make_interval(secs => %s), %s, %s)",
                              (self.batch_size, self.lease_seconds, self.name, self.max_attempts))
            items = await cur.fetchall()
        if not items:
            return 0
        by_domain: dict[str, list[dict]] = defaultdict(list)
        for item in items:
            by_domain[item["domain"]].append(item)
        groups = await asyncio.gather(*(self._resolve_domain(d, group) for d, group in by_domain.items()))
        results = [r for group in groups for r in group]
        async with self.engine.pool.connection() as conn:
            await conn.execute("CALL mod.complete_resolutions(%s, %s, make_interval(secs => %s), %s)",
                               (items[0]["lease_token"], Jsonb(results), self.retry_base_seconds, self.max_attempts))
        return len(items)

    async def drain(self) -> int:
        total = 0
        while True:
            claimed = await self.run_once()
            if not claimed:
                return total
            total += claimed

    async def run(self, stop: Optional[asyncio.Event] = None) -> None:
        stop = stop or asyncio.Event()
        listener: Optional[psycopg.AsyncConnection] = None
        while not stop.is_set():
            try:
                if listener is None or listener.closed:
                    listener = await psycopg.AsyncConnection.connect(
                        self.engine.settings.database_url, autocommit=True)
                    await listener.execute(f"LISTEN {CHANNEL}")
                if await self.run_once():
                    continue
                await _wait_for_notify(listener, stop, self.poll_seconds)
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("resolver round failed; retrying in %ss", self.poll_seconds)
                if listener is not None:
                    await listener.close()
                    listener = None
                await _sleep_unless(stop, self.poll_seconds)
        if listener is not None:
            await listener.close()

    # ---------------------------------------------------------------------
    async def _resolve_domain(self, domain: str, items: list[dict]) -> list[dict]:
        try:
            info, codes = await self.load_domain(domain)
        except (psycopg.Error, LookupError) as exc:
            error = {"status": "error", "error_code": "config_error", "error": f"cannot read domain {domain}: {exc}",
                     "retryable": True}
            return [{"id": item["id"], **error} for item in items]
        decided = await asyncio.gather(*(self.decide(info, codes, item["raw_value"], item["context"])
                                         for item in items))
        return [{"id": item["id"], **result} for item, result in zip(items, decided)]

    async def load_domain(self, domain: str) -> tuple[dict, CodeSet]:
        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                """SELECT name, target::text AS target, key_column, label_column, alias_columns, description, model,
                          embedding_model, embed_threshold
                     FROM mod.domains WHERE name = %s""", (domain,))
            info = await cur.fetchone()
            if info is None:
                raise LookupError("no such domain")
            await cur.execute(sql.SQL("SELECT to_jsonb(t) AS row FROM {} t LIMIT {}").format(
                sql.SQL(info["target"]), sql.Literal(MAX_CODES + 1)))
            rows = [r["row"] for r in await cur.fetchall()]
        if len(rows) > MAX_CODES:
            log.warning("domain %s has more than %s codes; only the first are ranked", domain, MAX_CODES)
        codes = []
        for row in rows[:MAX_CODES]:
            aliases: list[str] = []
            for column in info["alias_columns"]:
                value = row.get(column)
                if isinstance(value, list):
                    aliases.extend(str(v) for v in value if v is not None)
                elif value is not None:
                    aliases.append(str(value))
            label = row.get(info["label_column"]) if info["label_column"] else None
            codes.append({"key": str(row[info["key_column"]]), "label": None if label is None else str(label),
                          "aliases": aliases})
        return info, CodeSet(codes)

    # ------------------------------------------------------------ ranking
    async def candidates(self, info: dict, codes: CodeSet, raw: str) -> list[dict]:
        if info.get("embedding_model") and len(codes.codes) > (info.get("embed_threshold") or 1000):
            try:
                ranked = await self._embedding_candidates(info, codes, raw)
                if ranked:
                    return ranked
            except (RequestError, psycopg.Error, Exception) as exc:  # fall back to trigrams
                log.warning("domain %s: embedding ranking failed (%s); using trigram ranking", info["name"], exc)
        return codes.candidates(raw)

    async def _has_pgvector(self) -> bool:
        if self._pgvector is None:
            row = await self.engine._fetchone("SELECT EXISTS (SELECT FROM pg_extension WHERE extname = 'vector') AS ok")
            self._pgvector = bool(row and row["ok"])
        return self._pgvector

    async def _embed(self, model: str, texts: list[str]) -> list[list[float]]:
        profile = await self.engine.load_model(model)
        provider = self.engine.provider_for(profile)
        if not hasattr(provider, "embed"):
            raise RequestError(400, "config_error", f"provider {profile.provider} has no embeddings")
        vectors: list[list[float]] = []
        for start in range(0, len(texts), EMBED_BATCH):
            vectors.extend(await provider.embed(texts[start:start + EMBED_BATCH]))
        return vectors

    async def sync_embeddings(self, info: dict, codes: CodeSet) -> int:
        """Embeds codes whose text changed (or is new) and drops codes that are gone. Returns codes embedded."""
        stored = {r["key"]: r["text_hash"] for r in await self.engine._fetchall(
            "SELECT key, text_hash FROM mod.code_embeddings WHERE domain = %s", info["name"])}
        texts = {c["key"]: code_text(c) for c in codes.codes}
        hashes = {k: hashlib.md5(t.encode("utf-8")).hexdigest() for k, t in texts.items()}
        todo = [k for k in texts if stored.get(k) != hashes[k]]
        gone = [k for k in stored if k not in texts]
        if todo:
            vectors = await self._embed(info["embedding_model"], [texts[k] for k in todo])
            async with self.engine.pool.connection() as conn:
                async with conn.transaction():
                    for key, vector in zip(todo, vectors):
                        await conn.execute(
                            """INSERT INTO mod.code_embeddings (domain, key, text_hash, embedding, model)
                               VALUES (%s, %s, %s, %s, %s)
                               ON CONFLICT (domain, key) DO UPDATE
                                  SET text_hash = EXCLUDED.text_hash, embedding = EXCLUDED.embedding,
                                      model = EXCLUDED.model, updated_at = now()""",
                            (info["name"], key, hashes[key], vector, info["embedding_model"]))
        if gone:
            async with self.engine.pool.connection() as conn:
                await conn.execute("DELETE FROM mod.code_embeddings WHERE domain = %s AND key = ANY (%s)",
                                   (info["name"], gone))
        return len(todo)

    async def _embedding_candidates(self, info: dict, codes: CodeSet, raw: str) -> list[dict]:
        await self.sync_embeddings(info, codes)
        [vector] = await self._embed(info["embedding_model"], [raw])
        if await self._has_pgvector():
            rows = await self.engine._fetchall(
                """SELECT key FROM mod.code_embeddings WHERE domain = %s
                    ORDER BY embedding::text::vector <=> %s::text::vector LIMIT %s""",
                info["name"], "[" + ",".join(str(x) for x in vector) + "]", MAX_CANDIDATES)
            keys = [r["key"] for r in rows]
        elif len(codes.codes) <= MAX_ENGINE_EMBEDDINGS:
            rows = await self.engine._fetchall(
                "SELECT key, embedding FROM mod.code_embeddings WHERE domain = %s", info["name"])
            scored = sorted(((cosine(vector, r["embedding"]), r["key"]) for r in rows), reverse=True)
            keys = [k for _, k in scored[:MAX_CANDIDATES]]
        else:
            return []
        # Exact lexical neighbours still count: merge the best trigram matches in.
        lexical = codes.candidates(raw, limit=5, whole_set_limit=0)
        merged = [codes.by_key[k] for k in keys if k in codes.by_key]
        for code in lexical:
            if code not in merged:
                merged.append(code)
        return merged[:MAX_CANDIDATES + 5]

    # ------------------------------------------------------------ decide
    async def decide(self, info: dict, codes: CodeSet, raw: str, context: Optional[str],
                     model: Optional[str] = None, source: Optional[str] = None) -> dict:
        """Asks the model which code `raw` means. Returns {status, key, reason, candidates, call_id, ...}."""
        candidates = await self.candidates(info, codes, raw)
        if not candidates:
            return {"status": "abstain", "reason": "the code set is empty"}
        keys = [c["key"] for c in candidates]
        description = f" {info['description'].strip()}" if info.get("description") else ""
        spec = Spec(
            instructions=INSTRUCTIONS.format(domain=info["name"], description=description),
            output_schema={
                "type": "object",
                "properties": {"key": {"type": ["string", "null"], "enum": [*keys, None]},
                               "other_key": {"type": ["string", "null"]},
                               "reason": {"type": "string"}},
                "required": ["key", "other_key", "reason"],
                "additionalProperties": False,
            },
        )
        value = {"value": raw, "context": context or None,
                 "candidates": [{k: v for k, v in c.items() if v} for c in candidates]}
        try:
            [result] = await self.engine.run(spec, [value], model=model or info["model"],
                                             caller=f"resolver:{self.name}", source=source or f"domain:{info['name']}",
                                             subject=("domain", info["name"]))
        except RequestError as exc:
            return {"status": "error", "error_code": exc.code, "error": exc.message,
                    "retryable": exc.code in RETRYABLE}
        out: dict[str, Any] = {"status": result.status, "call_id": result.call_id, "candidates": keys}
        if result.status == "ok":
            key, other, reason = result.output["key"], result.output.get("other_key"), result.output.get("reason")
            if key is None and other:
                # A code outside the ranked candidates is accepted only if it exists.
                if other in codes.keys:
                    key, reason = other, f"[chosen outside the ranked candidates] {reason}"
                else:
                    reason = f"suggested {other!r}, which is not a code in the domain. {reason}"
            out.update(key=key, reason=reason)
        else:
            out.update(error_code=result.error_code, error=result.error,
                       retryable=result.status == "error" and result.error_code in RETRYABLE)
        return out
