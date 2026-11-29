import asyncio
import hmac
from contextlib import asynccontextmanager
from typing import Any, Optional

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from psycopg_pool import AsyncConnectionPool
from pydantic import BaseModel, Field, model_validator

from . import __version__
from .inference import Engine, RequestError, Spec
from .settings import Settings


class SpecIn(BaseModel):
    instructions: str = Field(min_length=1)
    output_schema: Optional[dict[str, Any]] = None
    allow_abstain: bool = False
    model: Optional[str] = None


class RunRequest(BaseModel):
    task: Optional[str] = None
    spec: Optional[SpecIn] = None
    inputs: list[Any] = Field(min_length=1)
    model: Optional[str] = None
    use_cache: bool = True
    caller: Optional[str] = None
    source: Optional[str] = None

    @model_validator(mode="after")
    def task_or_spec(self) -> "RunRequest":
        if (self.task is None) == (self.spec is None):
            raise ValueError("provide exactly one of 'task' or 'spec'")
        return self


def create_app(settings: Optional[Settings] = None, with_worker: bool = False) -> FastAPI:
    settings = settings or Settings()
    if settings.api_key is None:
        raise RuntimeError("MODELCALL_API_KEY must be set to serve the engine over HTTP")
    expected_key = settings.api_key.get_secret_value().encode()

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        pool = AsyncConnectionPool(settings.database_url, open=False, kwargs={"autocommit": True})
        await pool.open()
        app.state.engine = Engine(settings, pool)
        stop = asyncio.Event()
        background = []
        if with_worker:
            from .worker import runners

            background = [asyncio.create_task(runner.run(stop)) for runner in runners(app.state.engine)]
        try:
            yield
        finally:
            stop.set()
            await asyncio.gather(*background)
            await pool.close()

    app = FastAPI(title="modelcall engine", version=__version__, lifespan=lifespan)

    @app.exception_handler(RequestError)
    async def request_error(_request: Request, exc: RequestError) -> JSONResponse:
        return JSONResponse(status_code=exc.status, content={"detail": {"code": exc.code, "message": exc.message}})

    def authenticate(request: Request) -> None:
        header = request.headers.get("authorization", "")
        key = header[7:] if header.lower().startswith("bearer ") else request.headers.get("x-api-key", "")
        if not key or not hmac.compare_digest(key.encode(), expected_key):
            raise HTTPException(status_code=401, detail={"code": "unauthorized", "message": "missing or invalid API key"})

    @app.get("/v1/health")
    async def health(request: Request) -> dict:
        try:
            await request.app.state.engine.setting("default_model")
            database = True
        except Exception:
            database = False
        return {"status": "ok" if database else "degraded", "database": database, "version": __version__}

    @app.get("/metrics", dependencies=[Depends(authenticate)], response_class=PlainTextResponse)
    async def metrics(request: Request) -> str:
        """Prometheus text format: queue depth and lag, calls, failures, spend."""
        engine: Engine = request.app.state.engine
        rows = await engine._fetchall("SELECT name, labels, value FROM mod.metrics() ORDER BY name")
        return render_metrics(rows)

    @app.post("/v1/run", dependencies=[Depends(authenticate)])
    async def run(body: RunRequest, request: Request) -> dict:
        if len(body.inputs) > settings.max_inputs:
            raise RequestError(422, "too_many_inputs", f"at most {settings.max_inputs} inputs per request")
        engine: Engine = request.app.state.engine
        spec = await engine.load_task(body.task) if body.task else Spec(**body.spec.model_dump())
        results = await engine.run(spec, body.inputs, model=body.model, use_cache=body.use_cache,
                                   caller=body.caller, source=body.source or "api")
        return {"results": [r.to_dict() for r in results]}

    from .review import mount_review

    mount_review(app, settings, authenticate)
    return app


HELP = {
    "modelcall_queue_items": ("gauge", "Work items of attached tasks by state"),
    "modelcall_queue_lag_seconds": ("gauge", "Age of the oldest pending work item"),
    "modelcall_attachment_spend_usd_total": ("counter", "Cumulative spend of an attachment"),
    "modelcall_attachment_calls_total": ("counter", "Cumulative model calls of an attachment"),
    "modelcall_calls_24h": ("gauge", "Model calls in the last 24 hours by status"),
    "modelcall_cache_hits_24h": ("gauge", "Cache hits in the last 24 hours"),
    "modelcall_spend_usd_24h": ("gauge", "Spend in the last 24 hours"),
    "modelcall_agent_runs": ("gauge", "Agent runs by state"),
    "modelcall_agent_spend_usd_total": ("counter", "Cumulative agent spend"),
    "modelcall_unresolved_values": ("gauge", "Values waiting in the resolution queue by state"),
    "modelcall_provider_batches": ("gauge", "Provider batches by state"),
}


def render_metrics(rows: list[dict]) -> str:
    lines: list[str] = []
    seen: set[str] = set()
    for row in rows:
        name = row["name"]
        if name not in seen:
            seen.add(name)
            kind, text = HELP.get(name, ("gauge", name))
            lines += [f"# HELP {name} {text}", f"# TYPE {name} {kind}"]
        labels = ",".join(f'{k}="{_escape_label(v)}"' for k, v in sorted((row["labels"] or {}).items()))
        lines.append(f"{name}{{{labels}}} {float(row['value'])}" if labels else f"{name} {float(row['value'])}")
    return "\n".join(lines) + "\n"


def _escape_label(value: Any) -> str:
    return str(value).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')
