"""Provider batch mode for attached tasks (mod.attach(..., mode => 'batch')).

Claimed items of a batch-mode attachment are answered from the cache where
possible; the rest are submitted to the provider's batch API (Anthropic
Message Batches, OpenAI Batch) at about half price. The items move to a new
lease token with a 25-hour lease, recorded with the batch in
mod.provider_batches, so any worker can poll it later. When the batch has
ended, its results are interpreted and recorded like any other call and go
through the same mod.complete_work path, so the source-version checks,
retries and budgets are unchanged. If the batch never ends, the lease expires
and the items are claimed (and submitted) again.
"""

import logging
from typing import Any

from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .inference import Engine, Prepared, RequestError, Result, sha256
from .providers import ProviderError

log = logging.getLogger("modelcall.batches")

BATCH_LEASE_SECONDS = 25 * 3600


class BatchManager:
    def __init__(self, engine: Engine, worker_name: str, poll_seconds: float = 60.0):
        self.engine = engine
        self.name = worker_name
        self.poll_seconds = poll_seconds

    async def submit(self, token: Any, attachment: int, task: str, items: list[dict],
                     result_row) -> list[dict]:
        """Returns results to complete now (cache hits and failures); submits the rest."""
        try:
            spec = await self.engine.load_task(task)
            profile = await self.engine.load_model(
                await self.engine.choose_model(spec, None, [item["input"] for item in items]))
            provider = self.engine.provider_for(profile)
        except (RequestError, ProviderError) as exc:
            code = getattr(exc, "code", "config_error")
            failure = Result(status="error", error_code=code, error=str(getattr(exc, "message", exc)))
            return [result_row(item, attachment, failure) for item in items]
        if not hasattr(provider, "submit_batch"):
            failure = Result(status="error", error_code="unsupported",
                             error=f"provider {profile.provider} has no batch API; attach with mode => 'online'")
            return [result_row(item, attachment, failure) for item in items]

        prepared = {item["work_id"]: self.engine.prepare(spec, profile, item["input"]) for item in items}
        hits = await self.engine.cache_lookup([p.fingerprint for p in prepared.values()])
        cached = [item for item in items if prepared[item["work_id"]].fingerprint in hits]
        submit = [item for item in items if prepared[item["work_id"]].fingerprint not in hits]
        now: list[dict] = []
        if cached:  # answered from the cache right away, through the normal path
            results = await self.engine.run(spec, [item["input"] for item in cached], caller=f"worker:{self.name}",
                                            source=f"attachment:{attachment}")
            now = [result_row(item, attachment, result, spec.task_version) for item, result in zip(cached, results)]
        if not submit:
            return now
        requests = [{"custom_id": f"w{item['work_id']}", "system": prepared[item["work_id"]].system,
                     "messages": [{"role": "user", "content": prepared[item["work_id"]].user}],
                     "schema": prepared[item["work_id"]].schema, "strict": prepared[item["work_id"]].strict}
                    for item in submit]
        try:
            batch_id = await provider.submit_batch(requests)
        except ProviderError as exc:
            failure = Result(status="error", error_code=exc.code, error=str(exc))
            return now + [result_row(item, attachment, failure) for item in submit]

        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute("SELECT mod.transfer_lease(%s, %s, make_interval(secs => %s)) AS token",
                              (token, [i["work_id"] for i in submit], BATCH_LEASE_SECONDS))
            fresh = (await cur.fetchone())["token"]
            await cur.execute(
                """INSERT INTO mod.provider_batches (provider_batch_id, provider, model, model_version, task, task_version,
                                                     attachment_id, lease_token, items, next_poll_at)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, now() + make_interval(secs => %s))""",
                (batch_id, profile.provider, profile.name, profile.version, task, spec.task_version, attachment, fresh,
                 Jsonb([{"work_id": i["work_id"], "input_hash": i["input_hash"], "custom_id": f"w{i['work_id']}",
                         "fingerprint": prepared[i["work_id"]].fingerprint,
                         "input_sha": sha256(i["input"])} for i in submit]),
                 self.poll_seconds))
        log.info("attachment %s: submitted %s items as provider batch %s", attachment, len(submit), batch_id)
        return now

    async def poll(self, force: bool = False, max_batches: int = 5) -> int:
        """Checks submitted batches; completes the items of those that ended. Returns items completed."""
        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute("SELECT * FROM mod.claim_batch_polls(%s, make_interval(secs => %s), %s, %s)",
                              (max_batches, self.poll_seconds, self.name, force))
            batches = await cur.fetchall()
        done = 0
        for batch in batches:
            try:
                done += await self._poll_one(batch)
            except Exception:
                log.exception("provider batch %s: poll failed; retrying later", batch["provider_batch_id"])
        return done

    async def _poll_one(self, batch: dict) -> int:
        profile = await self.engine.load_model(batch["model"])
        provider = self.engine.provider_for(profile)
        if await provider.batch_status(batch["provider_batch_id"]) != "ended":
            return 0
        outcomes = await provider.batch_results(batch["provider_batch_id"])
        spec = await self.engine.load_task(batch["task"], batch["task_version"])
        results = []
        for item in batch["items"]:
            outcome = outcomes.get(item["custom_id"])
            prepared = Prepared(input_value=None, system="", user="", fingerprint=item["fingerprint"],
                                schema=self.engine.prepare(spec, profile, "").schema, strict=False, shots=[],
                                input_sha=item["input_sha"])
            result = await self.engine.record_completion(
                prepared, outcome if not isinstance(outcome, ProviderError) else None,
                outcome if isinstance(outcome, ProviderError) else None,
                profile=profile, spec=spec, caller=f"batch:{self.name}", source=f"attachment:{batch['attachment_id']}",
                batch=True)
            from .worker import _result  # the same row shape the online path sends

            results.append(_result({"work_id": item["work_id"], "input_hash": item["input_hash"]},
                                   batch["attachment_id"], result, spec.task_version))
        async with self.engine.pool.connection() as conn:
            await conn.execute("CALL mod.complete_work(%s, %s, make_interval(secs => %s), %s)",
                               (batch["lease_token"], Jsonb(results), self.engine.settings.worker_retry_base_seconds,
                                self.engine.settings.worker_max_attempts))
            await conn.execute("UPDATE mod.provider_batches SET state = 'done', finished_at = now() WHERE id = %s",
                               (batch["id"],))
        log.info("provider batch %s ended: %s items", batch["provider_batch_id"], len(results))
        return len(results)

