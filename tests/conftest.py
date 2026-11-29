"""Tests run against a real PostgreSQL. Each session creates and drops its own database.

Set MODELCALL_TEST_ADMIN_URL to a superuser connection (default: localhost:55432).
"""

import asyncio
import os
import socket
import sys
import threading
import time
import uuid

import psycopg
import pytest
from psycopg.types.json import Jsonb

ADMIN_URL = os.environ.get("MODELCALL_TEST_ADMIN_URL", "postgresql://postgres@localhost:55432/postgres")
API_KEY = "test-key-0123456789abcdef"

if sys.platform == "win32":  # psycopg async needs a selector loop
    asyncio.set_event_loop_policy(asyncio.WindowsSelectorEventLoopPolicy())


def _replace_dbname(url: str, dbname: str) -> str:
    return url.rsplit("/", 1)[0] + "/" + dbname


@pytest.fixture(scope="session")
def database_url():
    try:
        admin = psycopg.connect(ADMIN_URL, autocommit=True)
    except psycopg.OperationalError as exc:
        pytest.skip(f"PostgreSQL not reachable at {ADMIN_URL}: {exc}")
    name = f"modelcall_test_{uuid.uuid4().hex[:8]}"
    admin.execute(f'CREATE DATABASE "{name}"')
    url = _replace_dbname(ADMIN_URL, name)
    os.environ["MODELCALL_DATABASE_URL"] = url
    os.environ["MODELCALL_API_KEY"] = API_KEY

    from modelcall.migrate import SQL_DIR, migrate

    assert migrate(url) == [p.stem for p in sorted((SQL_DIR / "migrations").glob("*.sql"))]
    assert migrate(url) == []  # idempotent
    yield url
    admin.execute(f'DROP DATABASE "{name}" WITH (FORCE)')
    admin.close()


@pytest.fixture(scope="session")
def db(database_url):
    with psycopg.connect(database_url, autocommit=True) as conn:
        yield conn


@pytest.fixture
def add_model(db):
    """Create (or replace) a fake-provider model profile."""

    def add(name: str, params: dict | None = None, provider: str = "fake") -> str:
        db.execute(
            """INSERT INTO mod.models (name, provider, model, params) VALUES (%s, %s, 'fake-1', %s)
               ON CONFLICT (name) DO UPDATE SET provider = EXCLUDED.provider, params = EXCLUDED.params""",
            (name, provider, Jsonb(params or {})),
        )
        return name

    return add


@pytest.fixture(scope="session")
def settings(database_url):
    from modelcall.settings import Settings

    return Settings()


@pytest.fixture(scope="session")
async def engine(settings):
    from psycopg_pool import AsyncConnectionPool

    from modelcall.inference import Engine

    pool = AsyncConnectionPool(settings.database_url, open=False, kwargs={"autocommit": True})
    await pool.open()
    eng = Engine(settings, pool)
    eng.retry_base_delay = 0.01
    yield eng
    await pool.close()


@pytest.fixture(scope="session")
def live_engine(database_url, settings):
    """The engine served over HTTP, with the plpython3u bridge pointed at it."""
    import uvicorn

    from modelcall.app import create_app
    from modelcall.migrate import install_bridge
    from modelcall.serve import serve

    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = uvicorn.Server(uvicorn.Config(create_app(settings), host="127.0.0.1", port=port, log_level="warning"))
    thread = threading.Thread(target=serve, args=(None, "", 0), kwargs={"server": server}, daemon=True)
    thread.start()
    deadline = time.time() + 15
    while not server.started:
        if time.time() > deadline:
            raise RuntimeError("engine did not start")
        time.sleep(0.05)
    try:
        install_bridge(database_url, f"http://127.0.0.1:{port}", API_KEY)
    except psycopg.Error as exc:
        server.should_exit = True
        pytest.skip(f"plpython3u bridge unavailable: {exc}")
    yield f"http://127.0.0.1:{port}"
    server.should_exit = True
    thread.join(timeout=5)
