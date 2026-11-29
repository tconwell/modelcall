"""The checked-in psql installer. `modelcall migrate` and `modelcall sql` read the migrations directory, but
`psql -f modelcall/sql/install.sql` only runs what the file lists, and psql passes a file's line endings through
to the database, where `modelcall migrate` reads them as \\n."""

import re
import shutil
import subprocess
import uuid

import psycopg
import pytest

from modelcall.migrate import SQL_DIR
from tests.conftest import ADMIN_URL, _replace_dbname

MIGRATIONS = sorted(p.name for p in (SQL_DIR / "migrations").glob("*.sql"))


def test_install_sql_includes_every_migration_in_order():
    listed = re.findall(r"^\\ir migrations/(\S+)\s*$", (SQL_DIR / "install.sql").read_text(encoding="utf-8"), re.M)
    assert listed == MIGRATIONS


@pytest.mark.skipif(shutil.which("psql") is None, reason="psql is not installed")
def test_psql_installs_every_migration_whatever_the_line_endings(tmp_path):
    # A copy with every other migration in CRLF, as a Windows checkout can leave them.
    (tmp_path / "migrations").mkdir()
    shutil.copy(SQL_DIR / "install.sql", tmp_path / "install.sql")
    for i, name in enumerate(MIGRATIONS):
        text = (SQL_DIR / "migrations" / name).read_bytes().replace(b"\r\n", b"\n")
        (tmp_path / "migrations" / name).write_bytes(text.replace(b"\n", b"\r\n") if i % 2 else text)
    try:
        admin = psycopg.connect(ADMIN_URL, autocommit=True)
    except psycopg.OperationalError as exc:
        pytest.skip(f"PostgreSQL not reachable at {ADMIN_URL}: {exc}")
    name = f"modelcall_psql_{uuid.uuid4().hex[:8]}"
    admin.execute(f'CREATE DATABASE "{name}"')
    try:
        url = _replace_dbname(ADMIN_URL, name)
        run = subprocess.run(["psql", url, "-q", "-1", "-v", "ON_ERROR_STOP=1", "-f", str(tmp_path / "install.sql")],
                             capture_output=True, text=True)
        assert run.returncode == 0, run.stderr
        with psycopg.connect(url) as conn:
            installed = [r[0] for r in conn.execute("SELECT id FROM mod.migrations ORDER BY id")]
            patched = conn.execute("SELECT pg_get_functiondef('mod.estimate(text, regclass, text, text)'::regprocedure)"
                                   " LIKE '%mod._route_note%'").fetchone()[0]
        assert installed == [m.removesuffix(".sql") for m in MIGRATIONS] and patched
    finally:
        admin.execute(f'DROP DATABASE "{name}" WITH (FORCE)')
        admin.close()
