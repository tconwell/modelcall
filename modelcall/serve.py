import asyncio
import sys

import uvicorn
from fastapi import FastAPI


def loop_factory():
    """psycopg's async driver needs a selector event loop, not Windows' default Proactor loop."""
    return asyncio.SelectorEventLoop() if sys.platform == "win32" else asyncio.new_event_loop()


def serve(app: FastAPI, host: str, port: int, log_level: str = "info", server: uvicorn.Server | None = None) -> None:
    server = server or uvicorn.Server(uvicorn.Config(app, host=host, port=port, log_level=log_level))
    asyncio.run(server.serve(), loop_factory=loop_factory)
