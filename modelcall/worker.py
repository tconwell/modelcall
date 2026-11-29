"""The task worker: processes mod.work for tasks attached to tables.

Each round claims a batch in one short transaction (mod.claim_work, FOR
UPDATE SKIP LOCKED), commits the claim, runs the model through Engine.run
outside any transaction while a heartbeat extends the lease, then hands the
results to mod.complete_work, which writes each one back only if the source
row still has the input that was processed. Delivery is at-least-once: a
crashed worker's items are reclaimed when their lease expires, and the calls
it already made are served from the mod.calls cache.

LISTEN/NOTIFY only wakes the worker; it also polls, so a lost notification
costs at most one poll interval.
"""

import asyncio
import logging
import os
import socket
from collections import defaultdict
from typing import Any, Optional

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .inference import Engine, RequestError, Result

log = logging.getLogger("modelcall.worker")
MAINTENANCE_SECONDS = 3600

CHANNEL = "modelcall_work"
# Errors that may go away by themselves. config_error and quota_exceeded are
# included so that a missing key, or an account out of credit, can be fixed
# without losing the queued work (retries back off up to an hour apart).
RETRYABLE = {"rate_limited", "timeout", "provider_unavailable", "config_error", "quota_exceeded"}


class Worker:
    def __init__(self, engine: Engine, name: Optional[str] = None):
        settings = engine.settings
        self.engine = engine
        self.name = name or f"{socket.gethostname()}:{os.getpid()}"
        self.batch_size = settings.worker_batch_size
        self.lease_seconds = settings.worker_lease_seconds
        self.poll_seconds = settings.worker_poll_seconds
        self.retry_base_seconds = settings.worker_retry_base_seconds
        self.max_attempts = settings.worker_max_attempts
        from .batches import BatchManager

        self.batches = BatchManager(engine, self.name, settings.worker_batch_poll_seconds)
        self._maintained_at = 0.0

    # ------------------------------------------------------------------ rounds
    async def run_once(self) -> int:
        """Claim, process and complete one batch. Returns the number of items claimed."""
        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute(
                "SELECT * FROM mod.claim_work(%s, make_interval(secs => %s), %s, %s)",
                (self.batch_size, self.lease_seconds, self.name, self.max_attempts),
            )
            items = await cur.fetchall()
        if not items:
            return 0
        token = items[0]["lease_token"]
        self._claim_token = token
        heartbeat = asyncio.create_task(self._heartbeat(token))
        try:
            results = await self._process(items)
        except asyncio.CancelledError:
            await asyncio.shield(self._release(token))
            raise
        finally:
            heartbeat.cancel()
        async with self.engine.pool.connection() as conn:
            await conn.execute(
                "CALL mod.complete_work(%s, %s, make_interval(secs => %s), %s)",
                (token, Jsonb(results), self.retry_base_seconds, self.max_attempts),
            )
        return len(items)

    async def drain(self, wait_for_leases: bool = True, timeout: float = 300.0) -> int:
        """Process until no claimable work is left (used by `worker --once` and tests).

        With wait_for_leases, also waits for items held by other workers'
        leases, for at most `timeout` seconds without progress: the clock
        restarts whenever this worker processes something.
        """
        total = 0
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while loop.time() < deadline:
            claimed = await self.run_once()
            total += claimed
            if claimed:
                deadline = loop.time() + timeout
                continue
            if await self.batches.poll(force=True):
                deadline = loop.time() + timeout
                continue
            if not (wait_for_leases and await self._outstanding()):
                return total
            await asyncio.sleep(min(1.0, self.poll_seconds))
        raise TimeoutError(f"work still held by other workers' leases after {timeout}s without progress")

    async def run(self, stop: Optional[asyncio.Event] = None) -> None:
        """Process work until `stop` is set."""
        stop = stop or asyncio.Event()
        log.info("worker %s started", self.name)
        listener: Optional[psycopg.AsyncConnection] = None
        while not stop.is_set():
            try:
                if listener is None or listener.closed:
                    listener = await psycopg.AsyncConnection.connect(
                        self.engine.settings.database_url, autocommit=True)
                    await listener.execute(f"LISTEN {CHANNEL}")
                await self._maintain()
                if await self.run_once():
                    continue
                if await self.batches.poll():
                    continue
                await self._wait(listener, stop)
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("worker round failed; retrying in %ss", self.poll_seconds)
                if listener is not None:
                    await listener.close()
                    listener = None
                await _sleep_unless(stop, self.poll_seconds)
        if listener is not None:
            await listener.close()
        log.info("worker %s stopped", self.name)

    # ----------------------------------------------------------------- helpers
    async def _maintain(self) -> None:
        """Hourly: make sure the calls ledger has partitions for the coming months."""
        loop = asyncio.get_running_loop()
        if loop.time() - self._maintained_at < MAINTENANCE_SECONDS:
            return
        self._maintained_at = loop.time()
        try:
            async with self.engine.pool.connection() as conn:
                await conn.execute("SELECT mod.maintain_calls()")
        except Exception:
            log.exception("calls ledger maintenance failed")

    async def _process(self, items: list[dict]) -> list[dict]:
        token = getattr(self, "_claim_token", None)
        groups: dict[tuple[int, str], list[dict]] = defaultdict(list)
        for item in items:
            groups[(item["attachment_id"], item["task"])].append(item)
        async with self.engine.pool.connection() as conn:
            cur = await conn.execute("SELECT id, mode FROM mod.attachments WHERE id = ANY (%s)",
                                     ([a for a, _ in groups],))
            modes = dict(await cur.fetchall())
        processed = await asyncio.gather(
            *(self._process_group(attachment, task, group, modes.get(attachment, "online"), token)
              for (attachment, task), group in groups.items()))
        return [result for group in processed for result in group]

    async def _process_group(self, attachment: int, task: str, items: list[dict], mode: str = "online",
                             token: Any = None) -> list[dict]:
        to_run = [item for item in items if item["input"] is not None]
        skipped = [_result(item, attachment, Result(status="skipped")) for item in items if item["input"] is None]
        if not to_run:
            return skipped
        if mode == "batch" and token is not None:
            return skipped + await self.batches.submit(token, attachment, task, to_run, _result)
        try:
            spec = await self.engine.load_task(task)
            results = await self.engine.run(spec, [item["input"] for item in to_run],
                                            caller=f"worker:{self.name}", source=f"attachment:{attachment}")
        except RequestError as exc:
            failure = Result(status="error", error_code=exc.code, error=exc.message)
            return skipped + [_result(item, attachment, failure) for item in to_run]
        return skipped + [_result(item, attachment, result, spec.task_version)
                          for item, result in zip(to_run, results)]

    async def _heartbeat(self, token: Any) -> None:
        interval = max(1.0, self.lease_seconds / 3)
        while True:
            await asyncio.sleep(interval)
            try:
                async with self.engine.pool.connection() as conn:
                    await conn.execute("SELECT mod.heartbeat(%s, make_interval(secs => %s))",
                                       (token, self.lease_seconds))
            except Exception:
                log.exception("heartbeat failed")

    async def _release(self, token: Any) -> None:
        try:
            async with self.engine.pool.connection() as conn:
                await conn.execute("SELECT mod.release_work(%s)", (token,))
        except Exception:
            log.exception("could not release claimed work; it is retried when the lease expires")

    async def _outstanding(self) -> bool:
        async with self.engine.pool.connection() as conn:
            cur = await conn.execute(
                """SELECT EXISTS (SELECT FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id
                                   WHERE a.state = 'active' AND w.state IN ('pending', 'running')
                                     -- items in a provider batch finish when it is polled, not by waiting
                                     AND NOT EXISTS (SELECT FROM mod.provider_batches b
                                                      WHERE b.lease_token = w.lease_token AND b.state = 'submitted'))""")
            return (await cur.fetchone())[0]

    async def _wait(self, listener: psycopg.AsyncConnection, stop: asyncio.Event) -> None:
        """Wait for a notification, the poll interval, or stop, whichever comes first."""

        async def notified() -> None:
            async for _ in listener.notifies(timeout=self.poll_seconds, stop_after=1):
                pass

        waiters = [asyncio.create_task(notified()), asyncio.create_task(stop.wait())]
        try:
            await asyncio.wait(waiters, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for waiter in waiters:
                waiter.cancel()
            await asyncio.gather(*waiters, return_exceptions=True)


def _result(item: dict, attachment: int, result: Result, task_version: Optional[int] = None) -> dict:
    return {
        "id": item["work_id"],
        "attachment_id": attachment,
        "input_hash": item["input_hash"],
        "status": result.status,
        "output": result.output,
        "error_code": result.error_code,
        "error": result.error,
        "call_id": result.call_id,
        "task_version": task_version,
        "retryable": result.status == "error" and result.error_code in RETRYABLE,
    }


async def _sleep_unless(stop: asyncio.Event, seconds: float) -> None:
    try:
        await asyncio.wait_for(stop.wait(), timeout=seconds)
    except asyncio.TimeoutError:
        pass


async def run_worker(settings, once: bool = False) -> None:
    """Entry point for `python -m modelcall worker`: the task worker, the resolver and the agent runner."""
    import signal

    from psycopg_pool import AsyncConnectionPool

    pool = AsyncConnectionPool(settings.database_url, open=False, kwargs={"autocommit": True})
    await pool.open()
    try:
        engine = Engine(settings, pool)
        if once:
            counts = await drain_all(engine)
            log.info("processed %s", ", ".join(f"{n} {what}" for what, n in counts.items()))
            return
        stop = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, stop.set)
            except (NotImplementedError, RuntimeError):  # Windows: Ctrl+C raises KeyboardInterrupt instead
                pass
        await asyncio.gather(*(runner.run(stop) for runner in runners(engine)))
    finally:
        await pool.close()


def runners(engine: Engine, name: Optional[str] = None) -> list:
    """Every background runner: attached tasks, unresolved values, agent runs, evaluations, conformance checks,
    entity matching."""
    from .agent import AgentRunner
    from .checker import Checker
    from .evaluator import EvalRunner
    from .matcher import Matcher
    from .resolver import Resolver

    return [Worker(engine, name), Resolver(engine), AgentRunner(engine), EvalRunner(engine), Checker(engine),
            Matcher(engine)]


async def drain_all(engine: Engine, wait_for_leases: bool = False, max_rounds: int = 20) -> dict[str, int]:
    """Runs every queue until nothing is claimable (one-shot commands and `worker --once`).

    Agent runs and checks can queue more work (proposals, resolutions), so the
    queues are drained in rounds until a round finds nothing to do.
    """
    worker, resolver, agents, evals, checker, matcher = runners(engine)
    totals = {"work items": 0, "unresolved values": 0, "agent runs": 0, "evaluations": 0, "conformance checks": 0,
              "match runs": 0}
    for _ in range(max_rounds):
        round_counts = {
            "agent runs": await agents.drain(),
            "conformance checks": await checker.drain(),
            "match runs": await matcher.drain(),
            "work items": await worker.drain(wait_for_leases=wait_for_leases),
            "unresolved values": await resolver.drain(),
            "evaluations": await evals.drain(),
        }
        for key, n in round_counts.items():
            totals[key] += n
        if not any(round_counts.values()):
            break
    return totals
