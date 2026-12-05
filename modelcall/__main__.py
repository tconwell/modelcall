import argparse
import logging
import sys
from typing import Optional

from . import __version__
from .settings import DatabaseSettings, Settings


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="modelcall", description="modelcall: AI functions for PostgreSQL")
    parser.add_argument("--version", action="version", version=f"modelcall {__version__}")
    commands = parser.add_subparsers(dest="command", required=True)

    def with_db(p: argparse.ArgumentParser) -> argparse.ArgumentParser:
        p.add_argument("database", nargs="?", help="postgresql://... (default: MODELCALL_DATABASE_URL)")
        return p

    def with_model(p: argparse.ArgumentParser) -> argparse.ArgumentParser:
        p.add_argument("--model", help="provider:model (anthropic:claude-opus-5-5, ollama:llama3.2, openai:..., "
                                       "fake) or a model profile name; default: the tier the low model picks "
                                       "when the tiers are set (see `modelcall models`), else mod.settings.default_model")
        return p

    # --- one-shot commands -------------------------------------------------
    run = with_model(with_db(commands.add_parser(
        "run", help="install or upgrade if needed, run SQL, then process every queue to completion and exit")))
    run.add_argument("--sql", action="append", help="SQL to run first, e.g. \"SELECT mod.check_column('s.t.c')\" "
                                                    "(repeatable)")

    check = with_model(with_db(commands.add_parser(
        "check", help="semantic data quality: does each column hold what it is defined to hold?")))
    check.add_argument("--schema", required=True)
    check.add_argument("--table", action="append", help="limit to these tables (repeatable)")
    check.add_argument("--column", action="append", help="limit to these columns (repeatable)")
    check.add_argument("--reference", help="a master-data domain whose values conform without a model call")
    check.add_argument("--allow-values", action="store_true",
                       help="share the checked columns' values with the model (sets policy allow on them)")
    check.add_argument("--yes", action="store_true", help="do not ask before sharing values")
    check.add_argument("--top", type=int, default=5, help="violating values shown per column")
    check.add_argument("--fail-under", type=float, help="exit 1 if a column conforms below this percentage")

    annotate = with_model(with_db(commands.add_parser(
        "annotate", help="have the agent propose definitions for a schema's tables and columns")))
    annotate.add_argument("--schema", required=True, action="append")
    annotate.add_argument("--changed", action="store_true", help="only objects that are new or changed")
    annotate.add_argument("--max-steps", type=int, default=60, help="per agent run (one per batch of tables)")
    annotate.add_argument("--allow-values", action="store_true",
                          help="let modelcall read values in the schemas it describes (sets policy allow on them)")
    annotate.add_argument("--yes", action="store_true", help="do not ask before sharing values")
    annotate.add_argument("--export", choices=["sql", "dbt", "json"], help="write the result in this format")
    annotate.add_argument("--out", help="file to write the export to (default: stdout)")

    classify = with_model(with_db(commands.add_parser(
        "classify", help="label every row of a table into one of a few labels, written to a column")))
    classify.add_argument("--table", required=True, help="schema.table")
    classify.add_argument("--input", required=True, help="SQL expression over the table's columns, e.g. body")
    classify.add_argument("--labels", required=True, help="comma-separated labels")
    classify.add_argument("--output", required=True, help="column to write (or schema.table for a side table)")
    classify.add_argument("--task", help="task name (default: derived from table and output)")
    classify.add_argument("--instructions", help="extra guidance for the model")
    classify.add_argument("--pack", type=int, default=20, help="short inputs per model call (default 20)")
    classify.add_argument("--watch", action="store_true", help="keep the column current as rows change")
    classify.add_argument("--batch", action="store_true", help="use the provider's batch API (about half price)")

    evaluate = with_db(commands.add_parser("evaluate", help="measure a task, domain or checked column on its examples"))
    evaluate.add_argument("subject", help="task name, domain:<name> or column:<schema.table.column>")
    evaluate.add_argument("--models", help="comma-separated model profiles or provider:model specs")
    evaluate.add_argument("--route", action="store_true",
                          help="evaluate on the low, medium and high tiers and route the subject to the least "
                               "expensive one within route_tolerance of the best")

    models = with_db(commands.add_parser(
        "models", help="set the default model and the low, medium and high tiers; show profiles, tiers and routes"))
    for tier, example in (("low", "anthropic:claude-haiku-5-5"), ("medium", "anthropic:claude-sonnet-5-5"),
                          ("high", "anthropic:claude-opus-5-5")):
        models.add_argument(f"--{tier}", metavar="MODEL",
                            help=f"the {tier} tier: a profile name or provider:model (e.g. {example})")
    models.add_argument("--default", metavar="MODEL", help="mod.settings.default_model (used while routing is off)")
    models.add_argument("--no-tiers", action="store_true", help="clear the three tiers, which turns routing off")

    export = with_db(commands.add_parser("export", help="export definitions, rules and proposals"))
    export.add_argument("--format", choices=["sql", "dbt", "json"], required=True)
    export.add_argument("--schema", action="append")
    export.add_argument("--run", type=int, help="sql: the approved proposals of this agent run, as a migration file")
    export.add_argument("--approved", action="store_true", help="sql: every approved proposal, as a migration file")
    export.add_argument("--sources", action="store_true", help="dbt: write sources instead of models")
    export.add_argument("--out", help="file (default: stdout)")

    review = with_db(commands.add_parser("review", help="page through proposals in the terminal"))
    review.add_argument("--run", type=int)
    review.add_argument("--kind")
    review.add_argument("--status", default="proposed", choices=["proposed", "approved", "failed"])
    review.add_argument("--domain", help="only proposals of this master-data or entity domain")
    review.add_argument("--search", help="only proposals whose target, payload or rationale mention this")

    with_db(commands.add_parser("mcp", help="serve definitions, crosswalks and mappings to agents over MCP (stdio)"))

    # --- service and install -----------------------------------------------
    serve_cmd = commands.add_parser("serve", help="run the engine HTTP API")
    serve_cmd.add_argument("--worker", action="store_true",
                           help="also process every queue (tasks, values, agent runs, evaluations, checks, matching)")
    worker_cmd = commands.add_parser("worker", help="process every queue until stopped")
    worker_cmd.add_argument("--once", action="store_true", help="process what is ready, then exit")
    commands.add_parser("migrate", help="apply pending SQL migrations to MODELCALL_DATABASE_URL")
    commands.add_parser("doctor", help="check that MODELCALL_DATABASE_URL can run modelcall")
    sql_cmd = commands.add_parser("sql", help="print the install SQL (for psql where modelcall migrate cannot run)")
    sql_cmd.add_argument("--bridge", action="store_true", help="include the plpython3u sync bridge")
    sql_cmd.add_argument("--tle", metavar="VERSION", help="print a pg_tle installer (RDS, Aurora) instead")
    package = commands.add_parser("package", help="write an extension package (control file, SQL, pg_tle installer)")
    package.add_argument("--out", required=True, help="directory")
    package.add_argument("--version", dest="pkg_version", default=__version__)
    bridge = commands.add_parser("install-bridge", help="install the synchronous SQL bridge")
    bridge.add_argument("--engine-url", required=True,
                        help="engine URL as seen from the Postgres server, e.g. http://localhost:8420")
    bridge.add_argument("--kind", default="plpython3u", choices=["plpython3u", "http", "pg_net"],
                        help="plpython3u (self-hosted) or http (pgsql-http, e.g. Supabase); pg_net cannot work, see docs")
    return parser


def load_env_file(path: str = ".env") -> None:
    """Makes provider keys in ./.env (OPENAI_API_KEY, ANTHROPIC_API_KEY, ...) visible to the provider SDKs,
    which read the process environment. Variables already set win."""
    try:
        from dotenv import load_dotenv
    except ImportError:  # pragma: no cover - python-dotenv comes with pydantic-settings
        return
    load_dotenv(path, override=False)


def main(argv: Optional[list[str]] = None) -> None:
    args = build_parser().parse_args(argv)
    load_env_file()

    one_shot = {"run", "check", "annotate", "classify", "evaluate", "models", "export", "review", "mcp"}
    if args.command in one_shot:
        from . import cli

        import psycopg

        logging.basicConfig(level=logging.WARNING, format="%(levelname)s %(name)s: %(message)s")
        try:
            sys.exit(getattr(cli, f"cmd_{args.command}")(args))
        except psycopg.Error as exc:  # e.g. mod.attach refusing a missing column: one line, not a traceback
            raise SystemExit(cli.database_error(exc)) from None

    if args.command == "sql":
        from .migrate import install_script, tle_install_sql

        text = tle_install_sql(args.tle) if args.tle else install_script(include_bridge=args.bridge)
        sys.stdout.buffer.write(text.encode("utf-8"))
        return
    if args.command == "package":
        from .migrate import write_package

        for path in write_package(args.out, args.pkg_version):
            print(path)
        return
    if args.command in ("migrate", "doctor"):
        database_url = DatabaseSettings().database_url
        if args.command == "doctor":
            from .doctor import main as doctor

            sys.exit(doctor(database_url))
        from .migrate import migrate

        ran = migrate(database_url)
        print("applied: " + ", ".join(ran) if ran else "up to date")
        return

    if args.command == "install-bridge" and args.kind == "pg_net":
        from .migrate import PG_NET_EXPLANATION

        raise SystemExit(PG_NET_EXPLANATION)
    settings = Settings()
    if args.command == "serve":
        from .app import create_app
        from .serve import serve

        serve(create_app(settings, with_worker=args.worker), settings.host, settings.port)
    elif args.command == "worker":
        import asyncio

        from .serve import loop_factory
        from .worker import run_worker

        logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
        try:
            asyncio.run(run_worker(settings, once=args.once), loop_factory=loop_factory)
        except KeyboardInterrupt:
            pass
    elif args.command == "install-bridge":
        from .migrate import install_bridge

        if args.kind != "pg_net" and settings.api_key is None:
            raise SystemExit("modelcall: set MODELCALL_API_KEY (the key the bridge presents to the engine)")
        install_bridge(settings.database_url, args.engine_url,
                       settings.api_key.get_secret_value() if settings.api_key else "", args.kind)
        print(f"{args.kind} bridge installed; engine at {args.engine_url}")


if __name__ == "__main__":
    main()
