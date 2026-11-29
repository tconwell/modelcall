"""Applies modelcall/sql/migrations/*.sql in order, each in its own transaction.

Each migration records itself in mod.migrations, so installing with psql
(modelcall/sql/install.sql, or `modelcall sql | psql`) and upgrading with
`modelcall migrate` agree.

Also: the optional synchronous bridges (plpython3u, http) and packaging as an
extension (pg_tle on RDS and Aurora, database.dev, PGXN).
"""

from pathlib import Path

import psycopg

SQL_DIR = Path(__file__).resolve().parent / "sql"

PG_NET_EXPLANATION = (
    "The pg_net bridge is not offered: pg_net sends a request only after the calling transaction commits, so a "
    "function such as mod.classify cannot wait for the answer inside the statement that asked for it. On Supabase "
    "use --kind http (the http extension is available there), or tasks attached with mod.attach, which need no "
    "bridge at all."
)
BRIDGES = ("plpython3u", "http")
TLE_DELIMITER = "$_modelcall_tle_$"


def applied(conn: psycopg.Connection) -> set[str]:
    if conn.execute("SELECT to_regclass('mod.migrations')").fetchone()[0] is None:
        return set()
    return {row[0] for row in conn.execute("SELECT id FROM mod.migrations")}


def migrate(database_url: str) -> list[str]:
    ran = []
    with psycopg.connect(database_url) as conn:
        done = applied(conn)
        for path in sorted((SQL_DIR / "migrations").glob("*.sql")):
            if path.stem in done:
                continue
            with conn.transaction():
                conn.execute(path.read_text(encoding="utf-8"))
            ran.append(path.stem)
    return ran


def install_bridge(database_url: str, engine_url: str, engine_key: str, kind: str = "plpython3u") -> None:
    if kind == "pg_net":
        raise SystemExit(PG_NET_EXPLANATION)
    path = SQL_DIR / "bridge" / f"{kind}.sql"
    if kind not in BRIDGES or not path.exists():
        raise SystemExit(f"unknown bridge {kind!r}; choose one of {', '.join(BRIDGES)}")
    script = path.read_text(encoding="utf-8")
    with psycopg.connect(database_url) as conn:
        with conn.transaction():
            if kind == "http":
                conn.execute("CREATE EXTENSION IF NOT EXISTS http")
                schema = conn.execute("SELECT quote_ident(extnamespace::regnamespace::text) FROM pg_extension "
                                      "WHERE extname = 'http'").fetchone()[0]
                script = script.replace("@extschema@", schema)
            conn.execute(script)
            conn.execute("SELECT mod.configure_bridge(%s, %s)", (engine_url, engine_key))


def install_script(include_bridge: bool = False) -> str:
    """Every migration as one script, for psql on hosts where `modelcall migrate` cannot run."""
    parts = ["\\set ON_ERROR_STOP on\n"]
    for path in sorted((SQL_DIR / "migrations").glob("*.sql")):
        parts.append(f"-- {path.name}\n" + path.read_text(encoding="utf-8"))
    if include_bridge:
        parts.append("-- bridge/plpython3u.sql\n" + (SQL_DIR / "bridge" / "plpython3u.sql").read_text(encoding="utf-8"))
    return "\n".join(parts)


def extension_script() -> str:
    """The migrations as one extension script (no psql meta-commands)."""
    body = "\n".join(f"-- {p.name}\n" + p.read_text(encoding="utf-8")
                     for p in sorted((SQL_DIR / "migrations").glob("*.sql")))
    if TLE_DELIMITER in body:
        raise RuntimeError("a migration contains the TLE delimiter")
    return body


def tle_install_sql(version: str) -> str:
    """Installs modelcall as a Trusted Language Extension (pg_tle: Amazon RDS and Aurora, and others).

    Run as a member of pgtle_admin, then CREATE EXTENSION modelcall. Choose one install method per
    database: objects created by an extension belong to it, so later versions come as TLE update
    paths, not `modelcall migrate`.
    """
    return (
        "-- modelcall as a Trusted Language Extension. Run as a member of pgtle_admin, then: CREATE EXTENSION modelcall;\n"
        "SELECT pgtle.install_extension(\n"
        "  'modelcall',\n"
        f"  '{version}',\n"
        "  'modelcall: AI functions for PostgreSQL',\n"
        f"  {TLE_DELIMITER}\n{extension_script()}\n{TLE_DELIMITER},\n"
        "  ARRAY['plpgsql']\n"
        ");\n"
    )


def write_package(out_dir: str, version: str) -> list[str]:
    """Writes an extension package: modelcall.control, modelcall--<version>.sql (database.dev, PGXN) and a pg_tle installer."""
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    control = out / "modelcall.control"
    control.write_text(
        "comment = 'modelcall: AI functions for PostgreSQL'\n"
        f"default_version = '{version}'\n"
        "relocatable = false\n"
        "requires = 'plpgsql'\n"
        "superuser = false\n"
        "trusted = true\n", encoding="utf-8")
    script = out / f"modelcall--{version}.sql"
    script.write_text("-- complain if script is sourced in psql, rather than via CREATE EXTENSION\n"
                      '\\echo Use "CREATE EXTENSION modelcall" to load this file. \\quit\n'
                      + extension_script(), encoding="utf-8")
    tle = out / f"modelcall--{version}.pg_tle.sql"
    tle.write_text(tle_install_sql(version), encoding="utf-8")
    return [str(control), str(script), str(tle)]
