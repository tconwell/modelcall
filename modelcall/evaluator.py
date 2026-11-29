"""The evaluation runner: works through runs queued by mod.evaluate.

A run is one subject's examples (a task, a master-data domain or a checked
column) against one model profile. Every example goes through the same code
path as production (Engine.run for tasks, the resolver's decide for domains,
the checker's judge for columns), so evaluation calls are cached, recorded in
mod.calls and priced like any other. Results are compared with the expected
answers here and summarised by mod._eval_finish.
"""

import asyncio
import logging
import os
import socket
from typing import Any, Optional

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .agent import _sleep_unless, _wait_for_notify
from .inference import Engine, RequestError
from .text import fold

log = logging.getLogger("modelcall.evaluator")

CHANNEL = "modelcall_eval"
CHUNK = 200


def same(a: Any, b: Any) -> bool:
    """Equality of a result and an expected answer: strings compare folded
    (case, accents, punctuation), numbers by value, objects field by field."""
    if isinstance(a, str) and isinstance(b, str):
        return a == b or fold(a) == fold(b)
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(a - b) <= 1e-9 * max(1.0, abs(a), abs(b))
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


class EvalRunner:
    def __init__(self, engine: Engine, name: Optional[str] = None):
        from .checker import Checker
        from .resolver import Resolver

        settings = engine.settings
        self.engine = engine
        self.name = name or f"{socket.gethostname()}:{os.getpid()}:eval"
        self.lease_seconds = settings.worker_lease_seconds
        self.poll_seconds = settings.worker_poll_seconds
        self.resolver = Resolver(engine, name=self.name)
        self.checker = Checker(engine, name=self.name)

    async def run_once(self) -> bool:
        async with self.engine.pool.connection() as conn:
            cur = conn.cursor(row_factory=dict_row)
            await cur.execute("SELECT * FROM mod.claim_eval_run(make_interval(secs => %s), %s)",
                              (self.lease_seconds, self.name))
            run = await cur.fetchone()
        if run is None:
            return False
        try:
            await self._process(run)
        except psycopg.errors.LockNotAvailable:
            log.warning("eval run %s: lease lost", run["id"])
        except Exception as exc:
            log.exception("eval run %s failed", run["id"])
            await self._finish(run, f"{type(exc).__name__}: {exc}")
        return True

    async def drain(self) -> int:
        count = 0
        while await self.run_once():
            count += 1
        return count

    async def run(self, stop: Optional[asyncio.Event] = None) -> None:
        stop = stop or asyncio.Event()
        listener: Optional[psycopg.AsyncConnection] = None
        while not stop.is_set():
            try:
                if listener is None or listener.closed:
                    listener = await psycopg.AsyncConnection.connect(self.engine.settings.database_url, autocommit=True)
                    await listener.execute(f"LISTEN {CHANNEL}")
                if await self.run_once():
                    continue
                await _wait_for_notify(listener, stop, self.poll_seconds)
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("evaluation round failed; retrying in %ss", self.poll_seconds)
                if listener is not None:
                    await listener.close()
                    listener = None
                await _sleep_unless(stop, self.poll_seconds)
        if listener is not None:
            await listener.close()

    async def _finish(self, run: dict, error: Optional[str] = None) -> None:
        async with self.engine.pool.connection() as conn:
            await conn.execute("SELECT mod._eval_finish(%s, %s, %s)", (run["id"], run["lease_token"], error))

    async def _process(self, run: dict) -> None:
        pending = await self.engine._fetchall(
            """SELECT example_id, input, expected FROM mod.eval_results
                WHERE run_id = %s AND status IS NULL ORDER BY example_id""", run["id"])
        for start in range(0, len(pending), CHUNK):
            chunk = pending[start:start + CHUNK]
            try:
                results = await self._evaluate(run, chunk)
            except RequestError as exc:
                await self._finish(run, exc.message)
                return
            async with self.engine.pool.connection() as conn:
                await conn.execute("SELECT mod._eval_record(%s, %s, %s)",
                                   (run["id"], run["lease_token"], Jsonb(results)))
        await self._finish(run)

    async def _evaluate(self, run: dict, rows: list[dict]) -> list[dict]:
        source = f"eval:{run['id']}"
        if run["kind"] == "task":
            spec = await self.engine.load_task(run["subject"], run["task_version"])
            results = await self.engine.run(spec, [r["input"] for r in rows], model=run["model"],
                                            caller=f"eval:{self.name}", source=source)
            out = []
            for row, result in zip(rows, results):
                expected = row["expected"]
                got = result.output if result.status == "ok" else None
                if expected is None:
                    correct = result.status == "abstain" or (result.status == "ok" and got is None)
                else:
                    correct = result.status == "ok" and same(got, expected)
                out.append(_row(row, result.status, got, correct, result.call_id, result.error))
            return out

        if run["kind"] == "domain":
            info, codes = await self.resolver.load_domain(run["subject"])
            decided = await asyncio.gather(*(
                self.resolver.decide(info, codes, r["input"].get("value") or "", r["input"].get("context") or None,
                                     model=run["model"], source=source) for r in rows))
            out = []
            for row, d in zip(rows, decided):
                got = d.get("key") if d["status"] == "ok" else None
                expected = row["expected"]
                status = d["status"]
                correct = status in ("ok", "abstain") and (got == expected if expected is not None else got is None)
                out.append(_row(row, status, got, correct, d.get("call_id"), d.get("error") or d.get("reason")))
            return out

        if run["kind"] == "column":
            values = [{"value": r["input"].get("value"), "context": r["input"].get("context")} for r in rows]
            verdicts = await self.checker.judge_examples(run["subject"], values, run["model"], source)
            out = []
            for row, v in zip(rows, verdicts):
                if v["status"] != "ok":
                    out.append(_row(row, v["status"], None, False, v.get("call_id"), v.get("error")))
                    continue
                got = {"verdict": v["verdict"], "category": v.get("category")}
                status = "abstain" if v["verdict"] == "unsure" else "ok"
                correct = v["verdict"] == row["expected"].get("verdict")
                out.append(_row(row, status, got, correct, v.get("call_id"), v.get("rationale")))
            return out
        raise RequestError(400, "config_error", f"unknown subject kind {run['kind']!r}")


def _row(row: dict, status: str, got: Any, correct: bool, call_id: Optional[int], detail: Optional[str]) -> dict:
    return {"example_id": row["example_id"], "status": status, "got": got, "correct": bool(correct),
            "call_id": call_id, "detail": None if correct else detail}
