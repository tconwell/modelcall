"""`modelcall doctor`: checks that a database can run modelcall, before or after installing."""

import time

import psycopg

from .migrate import SQL_DIR, applied

OK, WARN, FAIL = "ok", "warn", "FAIL"


def run_checks(database_url: str) -> list[tuple[str, str, str]]:
    results: list[tuple[str, str, str]] = []

    def add(status: str, check: str, message: str) -> None:
        results.append((status, check, message))

    try:
        conn = psycopg.connect(database_url, autocommit=True)
    except psycopg.Error as exc:
        add(FAIL, "connect", str(exc).strip())
        return results

    with conn:
        one = lambda q, *p: conn.execute(q, p).fetchone()[0]  # noqa: E731
        version = one("SHOW server_version_num")
        version = int(version)
        if version < 150000:
            add(FAIL, "version", f"PostgreSQL {version // 10000} found; modelcall needs 15 or later")
        else:
            add(OK, "version", f"PostgreSQL {version // 10000}")

        encoding = one("SHOW server_encoding")
        add(OK if encoding == "UTF8" else FAIL, "encoding",
            "UTF8" if encoding == "UTF8" else f"{encoding}: master-data normalization needs a UTF8 database")

        icu = one("SELECT EXISTS (SELECT FROM pg_collation WHERE collname = 'und-x-icu')")
        add(OK if icu else WARN, "icu",
            "ICU collations available" if icu
            else "no ICU collations: normalization folds case with the database locale only")

        user, superuser, createrole = conn.execute(
            "SELECT current_user, rolsuper, rolcreaterole FROM pg_roles WHERE rolname = current_user").fetchone()
        can_create = one("SELECT has_database_privilege(current_database(), 'CREATE')")
        if superuser:
            add(OK, "privileges", f"{user} is a superuser")
        elif createrole and can_create:
            add(OK, "privileges", f"{user} can create schemas and roles (enough for modelcall migrate)")
        else:
            missing = [x for x, have in (("CREATEROLE", createrole), ("CREATE on the database", can_create)) if not have]
            add(WARN, "privileges", f"{user} lacks {' and '.join(missing)}: fine for running the engine, "
                                    "but modelcall migrate needs them")

        try:
            done = applied(conn)
        except psycopg.errors.InsufficientPrivilege:
            add(WARN, "schema", f"{user} cannot read mod.migrations; run doctor as the installing role")
            done = None
        available = [p.stem for p in sorted((SQL_DIR / "migrations").glob("*.sql"))]
        pending = [m for m in available if m not in done]
        if done is None:
            pass
        elif not done:
            add(WARN, "schema", "modelcall is not installed yet: run modelcall migrate")
        elif pending:
            add(WARN, "schema", f"pending migrations: {', '.join(pending)} (run modelcall migrate)")
        else:
            add(OK, "schema", f"installed, up to date ({available[-1]})")
            member = one("SELECT pg_has_role(current_user, 'modelcall_engine', 'MEMBER')")
            add(OK if member else WARN, "engine role",
                f"{user} is a member of modelcall_engine" if member
                else f"{user} is not a member of modelcall_engine: the engine should connect as a role that is "
                     "(GRANT modelcall_engine TO <engine login>)")

        available = {r[0] for r in conn.execute(
            "SELECT name FROM pg_available_extensions WHERE name IN ('plpython3u', 'http', 'pg_tle', 'vector')")}
        if "plpython3u" in available:
            add(OK, "sync bridge", "plpython3u available: modelcall install-bridge enables mod.classify and friends")
        elif "http" in available:
            add(OK, "sync bridge", "http extension available: modelcall install-bridge --kind http enables mod.classify "
                                   "and friends")
        else:
            add(OK, "sync bridge", "neither plpython3u nor http available (usual on managed Postgres): use modelcall check, "
                                   "tasks, the agent, master data and mappings; the synchronous functions raise a clear error")
        if "pg_tle" in available:
            add(OK, "pg_tle", "pg_tle available: modelcall can also be installed as an extension (modelcall package)")
        add(OK, "pgvector", "pgvector installed: large code sets are ranked in SQL" if one(
                "SELECT EXISTS (SELECT FROM pg_extension WHERE extname = 'vector')")
            else "pgvector not installed: large code sets with an embedding model are ranked in the engine")

        # The worker waits on LISTEN/NOTIFY; transaction-pooling proxies drop notifications.
        try:
            conn.execute("LISTEN modelcall_doctor")
            conn.execute("NOTIFY modelcall_doctor, 'ping'")
            deadline = time.time() + 2
            received = False
            while time.time() < deadline and not received:
                received = any(True for _ in conn.notifies(timeout=0.5, stop_after=1))
            add(OK if received else WARN, "notify",
                "LISTEN/NOTIFY works" if received
                else "no notification came back: if you connect through a transaction-pooling proxy, give the "
                     "engine a direct (or session-pooled) connection; workers still poll, just later")
        except psycopg.Error as exc:
            add(WARN, "notify", f"LISTEN failed: {exc}")
    return results


def main(database_url: str) -> int:
    results = run_checks(database_url)
    width = max(len(c) for _, c, _ in results)
    for status, check, message in results:
        print(f"[{status:>4}] {check:<{width}}  {message}")
    return 1 if any(status == FAIL for status, _, _ in results) else 0
