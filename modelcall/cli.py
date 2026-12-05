"""One-shot commands: `modelcall run`, `check`, `annotate`, `classify`, `evaluate`, `models`, `export`, `review`,
`mcp`.

Everything runs in this process and exits: it installs or upgrades the schema
if needed, does the work, and prints a report. There is no service to deploy
and no bridge to install; a connection string and a model are enough. A model
is given as provider:model (anthropic:claude-opus-5-5, openai:gpt-5-mini,
ollama:llama3.2, bedrock:..., vertex:..., foundry:...) or as the name of an
existing model profile.
"""

import asyncio
import os
import re
import sys
import time
from typing import Any, Callable, Optional

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb


class CliError(SystemExit):
    def __init__(self, message: str):
        super().__init__(f"modelcall: {message}")


def database_error(exc: psycopg.Error) -> str:
    """An error the database raised, as a line (and its hint) to print instead of a traceback."""
    diag = getattr(exc, "diag", None)
    message = (diag.message_primary if diag else None) or (str(exc).strip().splitlines() or [type(exc).__name__])[0]
    hint = diag.message_hint if diag else None
    return f"modelcall: {message.removeprefix('modelcall: ')}" + (f"\n  hint: {hint}" if hint else "")


# ------------------------------------------------------------------ plumbing
def database_url(given: Optional[str]) -> str:
    if given:
        return given
    url = os.environ.get("MODELCALL_DATABASE_URL")
    if not url:
        try:
            from .settings import DatabaseSettings

            url = DatabaseSettings().database_url
        except Exception:
            url = None
    if not url:
        raise CliError("give a connection string (postgresql://...) or set MODELCALL_DATABASE_URL")
    return url


def connect(url: str) -> psycopg.Connection:
    try:
        return psycopg.connect(url, autocommit=True)
    except psycopg.OperationalError as exc:
        raise CliError(f"cannot connect: {str(exc).strip()}")


def ensure_installed(url: str, out: Callable[[str], None] = print) -> None:
    from .migrate import migrate

    try:
        ran = migrate(url)
    except psycopg.errors.InsufficientPrivilege as exc:
        raise CliError(f"installing modelcall needs CREATE on the database and CREATEROLE ({exc.diag.message_primary}); "
                       "run `modelcall migrate` once as such a role, or `modelcall doctor` for details")
    if ran:
        out(f"Installed modelcall schema mod ({', '.join(ran)}).")


def parse_model(spec: str) -> tuple[str, str, str, dict]:
    """provider:model -> (profile name, provider, model, params)."""
    if spec == "fake":
        return "cli_fake", "fake", "fake-1", {}
    provider, _, model = spec.partition(":")
    if not model:
        raise CliError(f"model {spec!r}: use provider:model, e.g. anthropic:claude-opus-5-5 or ollama:llama3.2")
    params: dict = {}
    if provider == "ollama":
        host = os.environ.get("OLLAMA_HOST", "http://localhost:11434").rstrip("/")
        if not host.startswith("http"):
            host = "http://" + host
        provider, params = "openai", {"base_url": host + "/v1", "max_concurrency": 2}
    elif provider not in ("anthropic", "openai", "bedrock", "vertex", "foundry", "fake"):
        raise CliError(f"unknown provider {provider!r}")
    name = "cli_" + re.sub(r"[^a-z0-9]+", "_", f"{spec.split(':')[0]}_{model}".lower()).strip("_")
    return name[:60], provider, model, params


def profile_for(conn: psycopg.Connection, spec: str) -> str:
    """The profile named, or one created (or updated) from provider:model."""
    if ":" not in spec and spec != "fake":
        if not conn.execute("SELECT EXISTS (SELECT FROM mod.models WHERE name = %s)", (spec,)).fetchone()[0]:
            raise CliError(f"no model profile {spec!r}; give provider:model to create one")
        return spec
    name, provider, model, params = parse_model(spec)
    conn.execute("""INSERT INTO mod.models (name, provider, model, params, description)
                    VALUES (%s, %s, %s, %s, 'created by the modelcall command line')
                    ON CONFLICT (name) DO UPDATE SET provider = EXCLUDED.provider, model = EXCLUDED.model,
                                                     params = mod.models.params || EXCLUDED.params""",
                 (name, provider, model, Jsonb(params)))
    return name


TIER_KEYS = ("model_low", "model_medium", "model_high")


def model_tiers(conn: psycopg.Connection) -> Optional[dict[str, str]]:
    """{"low": profile, "medium": ..., "high": ...} when all three are set (routing is on), else None."""
    found = dict(conn.execute("SELECT key, value FROM mod.settings WHERE key = ANY (%s) AND value <> ''",
                              (list(TIER_KEYS),)).fetchall())
    return {k.removeprefix("model_"): found[k] for k in TIER_KEYS} if len(found) == len(TIER_KEYS) else None


def ensure_model(conn: psycopg.Connection, spec: Optional[str], out: Callable[[str], None] = print) -> Optional[str]:
    """The model profile to use: the one named, one created from provider:model, or the default.
    None when no model is named and the tiers are set: the router chooses."""
    default = conn.execute("SELECT nullif(value, '') FROM mod.settings WHERE key = 'default_model'").fetchone()[0]
    if spec is None:
        if model_tiers(conn):
            return None
        if default:
            return default
        if os.environ.get("ANTHROPIC_API_KEY"):
            spec = "anthropic:claude-opus-5-5"
        else:
            raise CliError("no model: pass --model (e.g. anthropic:claude-opus-5-5, ollama:llama3.2), or set "
                           "the model tiers with `modelcall models`")
    name = profile_for(conn, spec)
    if not default and not model_tiers(conn):
        conn.execute("UPDATE mod.settings SET value = %s WHERE key = 'default_model'", (name,))
        out(f"Model profile {name} ({model_label(conn, name)}) is now the default.")
    return name


def model_label(conn: psycopg.Connection, name: Optional[str]) -> str:
    """'provider model' for a profile; for None, the three tiers the router chooses between."""
    if name is None:
        tiers = model_tiers(conn) or {}
        return "the tier the low model picks (" + ", ".join(
            f"{tier}: {model_label(conn, profile)}" for tier, profile in tiers.items()) + ")"
    row = conn.execute("SELECT provider || ' ' || model FROM mod.models WHERE name = %s", (name,)).fetchone()
    return row[0] if row else f"{name} (no such profile)"


def drain(url: str, out: Callable[[str], None] = print) -> dict:
    """Runs every queue in this process until nothing is left."""
    from .serve import loop_factory
    from .settings import Settings

    async def go() -> dict:
        from psycopg_pool import AsyncConnectionPool

        from .inference import Engine
        from .worker import drain_all

        settings = Settings(database_url=url)
        pool = AsyncConnectionPool(url, open=False, kwargs={"autocommit": True}, min_size=1, max_size=8)
        await pool.open()
        try:
            return await drain_all(Engine(settings, pool))
        finally:
            await pool.close()

    return asyncio.run(go(), loop_factory=loop_factory)


def wait_for_checks(url: str, names: list[str], out: Callable[[str], None] = print, poll_seconds: float = 2.0) -> None:
    """Waits for checks of these columns that another worker (modelcall serve --worker) is still running."""
    told = False
    while True:
        with connect(url) as conn:
            left = conn.execute("SELECT count(*) FROM mod.check_runs WHERE column_name = ANY (%s) "
                                "AND state IN ('queued', 'running')", (names,)).fetchone()[0]
        if not left:
            return
        if not told:
            out(f"Waiting for {left} check(s) another worker is running...")
            told = True
        time.sleep(poll_seconds)


def table(rows: list[dict], columns: list[str], out: Callable[[str], None] = print, empty: str = "(none)") -> None:
    if not rows:
        out(empty)
        return
    cells = [[_fmt(r.get(c)) for c in columns] for r in rows]
    widths = [max(len(c), *(len(row[i]) for row in cells)) for i, c in enumerate(columns)]
    out("  ".join(c.ljust(w) for c, w in zip(columns, widths)))
    out("  ".join("-" * w for w in widths))
    for row in cells:
        out("  ".join(v.ljust(w) for v, w in zip(row, widths)))


UNPRICED_NOTE = ("Cost unknown: the model profile has no prices. Add params.pricing to it to record costs "
                 "(`modelcall models` shows which profiles have them).")


def money(value: Any, digits: int = 4) -> str:
    """Dollars, or "unknown" when a call was made on a model profile without prices."""
    return "unknown" if value is None else f"${float(value):.{digits}f}"


def report_unfinished(conn: psycopg.Connection, since: Any, out: Callable[[str], None] = print) -> int:
    """Prints, per task, the work items processed since `since` that did not finish, with the latest error.
    Returns how many there were."""
    problems = rows(conn, """
        SELECT a.task, a.source::text AS source,
               count(*) FILTER (WHERE w.state = 'failed') AS failed,
               count(*) FILTER (WHERE w.state = 'pending') AS retrying,
               (array_agg(w.error_code || ': ' || w.error ORDER BY w.updated_at DESC))[1] AS error
          FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id
         WHERE w.updated_at >= %s AND w.error IS NOT NULL AND w.state IN ('failed', 'pending')
         GROUP BY 1, 2 ORDER BY 1, 2""", (since,))
    for p in problems:
        parts = [f"{p['failed']} failed"] * bool(p["failed"]) + [f"{p['retrying']} will retry"] * bool(p["retrying"])
        out(f"{p['task']} on {p['source']}: {' and '.join(parts)}. Last error: {p['error']}")
    return sum(p["failed"] + p["retrying"] for p in problems)


def _fmt(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, float):
        return f"{value:.4g}"
    text = str(value)
    return text if len(text) <= 60 else text[:57] + "..."


def category_shares(violate_pct: Any, by_category: Optional[dict]) -> list[tuple[str, float]]:
    """Each category's share of all rows, largest first. by_category counts rows of the checked
    population (a sample when the column was sampled), so it is scaled to violate_pct."""
    counts = {k: float(v) for k, v in (by_category or {}).items() if v}
    total = sum(counts.values())
    if not total or violate_pct is None:
        return []
    return sorted(((k, float(violate_pct) * v / total) for k, v in counts.items()), key=lambda kv: -kv[1])


def rows(conn: psycopg.Connection, query: str, params: Any = None) -> list[dict]:
    return conn.cursor(row_factory=dict_row).execute(query, params).fetchall()


# ------------------------------------------------------------------ commands
def cmd_run(args, out: Callable[[str], None] = print) -> int:
    url = database_url(args.database)
    ensure_installed(url, out)
    with connect(url) as conn:
        if args.model:
            ensure_model(conn, args.model, out)
        for statement in args.sql or []:
            cur = conn.execute(statement)
            if cur.description:
                result = [dict(zip([d.name for d in cur.description], r)) for r in cur.fetchall()]
                table(result, [d.name for d in cur.description], out)
        since = conn.execute("SELECT clock_timestamp()").fetchone()[0]
    counts = drain(url, out)
    with connect(url) as conn:
        unfinished = report_unfinished(conn, since, out)
    processed = ", ".join(f"{n} {what}" for what, n in counts.items() if n)
    if unfinished:
        out(f"Processed {processed}; {unfinished} work item(s) did not finish (above).")
        return 2
    out(f"Done: {processed}" if processed else "Done: nothing was queued.")
    return 0


def cmd_check(args, out: Callable[[str], None] = print, confirm: Callable[[str], bool] = None) -> int:
    url = database_url(args.database)
    ensure_installed(url, out)
    with connect(url) as conn:
        model = ensure_model(conn, args.model, out)
        provider = model_label(conn, model)
        candidates = rows(conn, "SELECT * FROM mod.check_candidates(%s)", (args.schema,))
        if not candidates and not conn.execute("SELECT to_regnamespace(%s) IS NOT NULL", (args.schema,)).fetchone()[0]:
            raise CliError(f"no schema {args.schema}")
        if args.table:
            candidates = [c for c in candidates if c["column_name"].split(".")[1] in args.table]
        if args.column:
            wanted = set(args.column)
            candidates = [c for c in candidates if c["column_name"].split(".")[-1] in wanted or c["column_name"] in wanted]
            for c in candidates:  # named explicitly: check text columns even if the heuristics would skip them
                if not c["included"] and not c["reason"].startswith(("policy", "not text")):
                    c["included"], c["reason"] = True, "named on the command line"
        shareable = [c for c in candidates if not c["included"] and c["reason"].startswith("policy metadata")]
        chosen = [c for c in candidates if c["included"]]
        skipped = [c for c in candidates if not c["included"] and c not in shareable]

        if shareable:
            out(f"These columns' values are not shared with modelcall yet (policy metadata). Checking them sends their "
                f"distinct values to {provider}:")
            for c in shareable:
                distinct = (f"about {_fmt(c['distinct_estimate'])} distinct values" if c["distinct_estimate"] is not None
                            else "distinct values not known until the table is analyzed")
                out(f"  {c['column_name']}  ({c['data_type']}, {distinct})")
            ask = confirm or (lambda q: input(q).strip().lower() in ("y", "yes"))
            if args.allow_values or args.yes or (sys.stdin.isatty() and ask("Share them for this check? [y/N] ")):
                for c in shareable:
                    conn.execute("SELECT mod.set_policy(%s, 'allow')", (c["column_name"],))
                chosen += shareable
            else:
                skipped += shareable
                out("Not shared: rerun with --allow-values to include them.")
        if skipped:
            out("\nSkipped:")
            table([{"column": c["column_name"], "why": c["reason"]} for c in skipped], ["column", "why"], out)
        if not chosen:
            out("\nNothing to check.")
            return 0
        out(f"\nChecking {len(chosen)} column(s) with {provider}: " + ", ".join(c["column_name"] for c in chosen))
        out("Ctrl+C cancels these checks; from SQL, SELECT mod.cancel_checks() stops them (a running engine "
            "worker processes the same queue).")
        for c in chosen:
            conn.execute("SELECT mod.check_column(%s, reference => %s, model => %s)", (c["column_name"], args.reference, model))

    names = [c["column_name"] for c in chosen]
    try:
        drain(url, out)
        wait_for_checks(url, names, out)
    except KeyboardInterrupt:
        with connect(url) as conn:
            cancelled = sum(conn.execute("SELECT mod.cancel_check(%s)", (c["column_name"],)).fetchone()[0]
                            for c in chosen)
        out(f"\nCancelled {cancelled} check(s). Values already judged are kept and reused by the next check.")
        return 130

    with connect(url) as conn:
        report = rows(conn, """SELECT column_name AS "column", rows, conform_pct, violate_pct, unknown_pct,
                                      distinct_values AS "distinct", definition_status AS definition, verification,
                                      state, reason
                                 FROM mod.conformance WHERE column_name = ANY (%s) ORDER BY violate_pct DESC NULLS LAST""",
                      (names,))
        out("\nConformance (share of rows whose value belongs to what the column is defined to hold):")
        table(report, ["column", "rows", "conform_pct", "violate_pct", "unknown_pct", "distinct", "definition",
                       "verification"], out)
        for r in report:
            if r["state"] in ("skipped", "failed"):
                out(f"  {r['column']}: {r['state']}: {r['reason']}")
        for r in report:
            if r["violate_pct"]:
                cats = conn.execute("SELECT by_category FROM mod.conformance WHERE column_name = %s",
                                    (r["column"],)).fetchone()[0] or {}
                summary = ", ".join(f"{k} {round(share)}%" for k, share in category_shares(r["violate_pct"], cats))
                out(f"\n{r['column']}: {r['violate_pct']}% of rows violate ({summary})")
                table(rows(conn, "SELECT value, rows, category, rationale FROM mod.violations(%s) LIMIT %s",
                           (r["column"], args.top)), ["value", "rows", "category", "rationale"], out)
        written, categorized = conn.execute(
            """SELECT count(*) FILTER (WHERE coalesce(payload ->> 'before', '') = ''),
                      count(*) FILTER (WHERE coalesce(payload ->> 'before', '') <> '')
                 FROM mod.proposals WHERE kind = 'comment' AND status = 'proposed' AND target = ANY (%s)""",
            (["column:" + n for n in names],)).fetchone()
        if written:
            out(f"\n{written} definition(s) were written for columns that had none; the results above use them "
                f"provisionally. Review them with: modelcall review --kind comment")
        if categorized:
            out(f"\n{categorized} column(s) were judged against their existing descriptions, with proposed lists of "
                f"what does not belong in them. Review them with: modelcall review --kind comment")
        out("\nResults are unverified until audited: SELECT * FROM mod.audit_sample('<column>'), then "
            "mod.judge_value(...) to label them.")
        if any(r["state"] == "failed" for r in report):
            return 2  # a check could not run (no credit, no definition, model errors)
        if args.fail_under is not None and any((r["conform_pct"] or 0) < args.fail_under for r in report
                                               if r["state"] != "skipped"):
            return 1
    return 0


ANNOTATE_GOAL = (
    "Write business definitions for {relations} and every one of their columns{only}. For text columns that hold "
    "a kind of thing, include conformance categories.\n\n"
    "Below is a profile of each, computed from the data before this run; values appear only where the data policy "
    "shares them. Read it before you write. State the units, scales, allowed values, formats and conventions the "
    "values show, and what a value means. Use describe, sample or query for what the profile leaves open. Keep "
    "each definition to one to three short sentences, meaning first. Where the data cannot settle a meaning, say "
    "so in the rationale rather than in the definition.\n\n"
    "{profiles}")


def cmd_annotate(args, out: Callable[[str], None] = print, confirm: Callable[[str], bool] = None) -> int:
    from . import profiling

    url = database_url(args.database)
    ensure_installed(url, out)
    with connect(url) as conn:
        # The agent is not routed: without --model it runs on default_model, else the medium tier.
        model = ensure_model(conn, args.model, out) or conn.execute(
            """SELECT coalesce((SELECT nullif(value, '') FROM mod.settings WHERE key = 'default_model'),
                               (SELECT value FROM mod.settings WHERE key = 'model_medium'))""").fetchone()[0]
        provider = model_label(conn, model)
        rels = profiling.relations(conn, args.schema)
        if not rels:
            raise CliError(f"no tables or views in schema(s) {', '.join(args.schema)}")
        only: dict = {}  # relation -> objects still to describe, with --changed
        if args.changed:
            for c in rows(conn, """SELECT schema_name || '.' || table_name AS relation,
                                          coalesce(column_name, '(table)') AS object, status FROM mod.semantics_status
                                    WHERE schema_name = ANY (%s) AND status IN ('new', 'changed') ORDER BY 1, 2""",
                          (args.schema,)):
                only.setdefault(c["relation"], []).append(f"{c['object']} ({c['status']})")
            if not only:
                out("Every object already has a current definition.")
                return 0

        hidden = sorted({r["schema"] for r in rels for c in r["columns"] if c["level"] == "metadata"})
        if hidden:
            out(f"Values in {', '.join(hidden)} are not shared with modelcall (policy metadata), so definitions there are "
                f"written from names, types and statistics. Reading the values sends a profile of each column (its most "
                f"common values and range) and a few sample rows to {provider}.")
            ask = confirm or (lambda q: input(q).strip().lower() in ("y", "yes"))
            if args.allow_values or args.yes or (sys.stdin.isatty() and ask("Share values for these definitions? [y/N] ")):
                for schema in hidden:
                    conn.execute("SELECT mod.set_policy(%s, 'allow')", (schema,))
                rels = profiling.relations(conn, args.schema)
            else:
                out("Not shared: rerun with --allow-values to let modelcall read them.")

        profiled = profiling.profile_relations(conn, args.schema, set(only) if args.changed else None)
        runs = []
        for batch in profiling.batches(profiled):
            names = [f"{r['schema']}.{r['name']}" for r, _ in batch]
            listed = [o for n in names for o in (f"{n}.{x}" for x in only.get(n, []))]
            goal = ANNOTATE_GOAL.format(
                relations=", ".join(names), profiles="\n\n".join(text for _, text in batch),
                only=(" that are new or changed since they were described: " + "; ".join(listed[:200])) if listed else "")
            scope = sorted({r["schema"] for r, _ in batch})
            runs.append(conn.execute("SELECT mod.agent(%s, %s, %s, %s)", (goal, scope, model, args.max_steps)).fetchone()[0])
        out(f"Profiled {len(profiled)} tables and views; {len(runs)} agent run(s) queued with {model}.")
    drain(url, out)
    with connect(url) as conn:
        status = rows(conn, """SELECT id AS run, state, stop_reason, steps, proposals, round(cost_usd, 4) AS usd, error
                                 FROM mod.agent_status WHERE id = ANY (%s) ORDER BY id""", (runs,))
        unpriced = any(r["usd"] is None and r["steps"] for r in status)
        table([{**r, "usd": "unknown" if r["usd"] is None and r["steps"] else r["usd"]} for r in status],
              ["run", "state", "stop_reason", "steps", "proposals", "usd"], out)
        for r in status:
            if r["error"]:
                out(f"  run {r['run']}: {r['error']}")
        total = None if unpriced else sum(float(r["usd"] or 0) for r in status)
        out(f"{sum(r['proposals'] or 0 for r in status)} proposals, {money(total)}")
        if unpriced:
            out(UNPRICED_NOTE)
        if args.export:
            from . import export

            text = "\n".join(export.export_sql_proposals(conn, run) for run in runs) if args.export == "sql" else \
                export.export_dbt(conn, args.schema) if args.export == "dbt" else export.export_json(conn, args.schema)
            write_output(text, args.out, out)
        else:
            out("\nReview with: modelcall review --kind comment   (or modelcall export --format sql --run <run> for a pull request)")
    return 0


def cmd_classify(args, out: Callable[[str], None] = print) -> int:
    url = database_url(args.database)
    ensure_installed(url, out)
    labels = [x.strip() for x in args.labels.split(",") if x.strip()]
    if len(labels) < 2:
        raise CliError("--labels needs at least two labels, comma-separated")
    task = args.task or re.sub(r"[^a-z0-9_]+", "_", f"classify_{args.table}_{args.output}".lower())[:60]
    notes: list[str] = []  # printed once the setup below has committed
    with connect(url) as conn:
        with conn.transaction():  # all of the setup or, if a step fails, none of it
            model = ensure_model(conn, args.model, notes.append)
            conn.execute("SELECT mod.create_task(%s, %s, mod.enum_of(VARIADIC %s), %s, true, pack => %s, promote => true)",
                         (task, args.instructions or "Classify the input into exactly one of the labels.", labels, model,
                          args.pack))
            attached = conn.execute("SELECT watch FROM mod.attachments WHERE task = %s AND source = %s::regclass",
                                    (task, args.table)).fetchone()
            if attached is None:
                est = rows(conn, "SELECT rows, calls, est_usd, sends_columns, provider FROM mod.estimate(%s, %s::regclass, %s)",
                           (task, args.table, args.input))[0]
                notes.append(f"{est['rows']} rows in {est['calls']} calls to {est['provider']}"
                             + (f", about ${est['est_usd']}" if est["est_usd"] is not None else "")
                             + f"; sends columns: {', '.join(est['sends_columns'])}")
                conn.execute("SELECT mod.attach(%s, %s::regclass, %s, %s, watch => %s, mode => %s)",
                             (task, args.table, args.input, args.output, args.watch, "batch" if args.batch else "online"))
            elif args.watch and not attached[0]:  # attached earlier without --watch; also queues rows changed since
                conn.execute("SELECT mod.set_watch(%s, %s::regclass)", (task, args.table))
                notes.append(f"Now watching {args.table}: new and changed rows are queued for the worker.")
            else:
                conn.execute("SELECT mod.backfill(%s, %s::regclass)", (task, args.table))
        since = conn.execute("SELECT clock_timestamp()").fetchone()[0]
    for note in notes:
        out(note)
    if args.batch:
        out("Submitted to the provider's batch API; results arrive within 24 hours. Run `modelcall run` later "
            "(or keep `modelcall worker` running) to collect them.")
    drain(url, out)
    with connect(url) as conn:
        if "." not in args.output:
            from psycopg import sql

            query = sql.SQL("SELECT {c}::text AS label, count(*) AS rows FROM {t} GROUP BY 1 ORDER BY 2 DESC").format(
                c=sql.Identifier(args.output), t=sql.Identifier(*args.table.split(".", 1)))
            table(conn.cursor(row_factory=dict_row).execute(query).fetchall(), ["label", "rows"], out)
        job = rows(conn, "SELECT items, done, failed, abstained, calls, cache_hits, cost_usd FROM mod.job_status "
                         "WHERE task = %s ORDER BY job DESC LIMIT 1", (task,))
        unpriced = any(j["cost_usd"] is None and j["calls"] for j in job)
        table([{**j, "cost_usd": "unknown" if j["cost_usd"] is None else j["cost_usd"]} for j in job],
              ["items", "done", "failed", "abstained", "calls", "cache_hits", "cost_usd"], out)
        if unpriced:
            out(UNPRICED_NOTE)
        unfinished = report_unfinished(conn, since, out)
    return 2 if unfinished else 0


def cmd_evaluate(args, out: Callable[[str], None] = print) -> int:
    url = database_url(args.database)
    ensure_installed(url, out)
    measurement = None
    with connect(url) as conn:
        if args.route:  # the three tiers, and the subject's route from the result
            if args.models:
                raise CliError("--route evaluates the low, medium and high tiers; leave out --models")
            try:
                measurement = conn.execute("SELECT mod.measure_route(%s)", (args.subject,)).fetchone()[0]
            except psycopg.errors.RaiseException as exc:
                raise CliError(exc.diag.message_primary.removeprefix("modelcall: "))
            runs = sorted({int(r) for r in conn.execute(
                "SELECT runs FROM mod.route_measurements WHERE id = %s", (measurement,)).fetchone()[0].values()})
        else:
            models = [ensure_model(conn, m, out) for m in args.models.split(",")] if args.models else None
            runs = [r["run_id"] for r in rows(conn, "SELECT * FROM mod.evaluate(%s, %s)", (args.subject, models))]
    drain(url, out)
    with connect(url) as conn:
        table(rows(conn, """SELECT model, n, correct, abstained, invalid, accuracy, precision, usd_per_1k, p50_ms, state
                              FROM mod.eval_summary WHERE run_id = ANY (%s) ORDER BY accuracy DESC NULLS LAST""", (runs,)),
              ["model", "n", "correct", "abstained", "invalid", "accuracy", "precision", "usd_per_1k", "p50_ms", "state"],
              out)
        out("Failures: SELECT * FROM mod.eval_failures(<run_id>);  runs: " + ", ".join(map(str, runs)))
        if measurement is not None:
            m = rows(conn, """SELECT m.state, m.tier, m.note, m.tolerance, m.models, r.tier AS route, r.decided_by
                                FROM mod.route_measurements m
                                LEFT JOIN mod.routes r ON r.kind = m.kind AND r.subject = m.subject
                               WHERE m.id = %s""", (measurement,))[0]
            if m["state"] == "decided" and m["note"]:
                out(f"\nMeasured best: the {m['tier']} tier ({m['models'][m['tier']]}), but {m['decided_by']} set the "
                    f"{m['route']} tier by hand, which is kept. Clear it with SELECT mod.set_route('{args.subject}', NULL).")
            elif m["state"] == "decided":
                out(f"\nRouted to the {m['tier']} tier ({m['models'][m['tier']]}): the least expensive within "
                    f"{float(m['tolerance']) * 100:g} points of the best accuracy.")
            else:
                out(f"\nThe measurement {m['state']}: {m['note'] or 'still running in another worker'}; the route is unchanged.")
    return 0


def write_output(text: str, path: Optional[str], out: Callable[[str], None] = print) -> None:
    if path and path != "-":
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        out(f"Wrote {path}")
    else:
        sys.stdout.write(text)


def cmd_models(args, out: Callable[[str], None] = print) -> int:
    """Sets the default model and the low, medium and high tiers, then shows profiles, tiers and routes."""
    url = database_url(args.database)
    ensure_installed(url, out)
    with connect(url) as conn:
        given = {"default_model": args.default, "model_low": args.low, "model_medium": args.medium,
                 "model_high": args.high}
        if args.no_tiers:  # tiers given on the same line are kept
            given.update({key: "" for key in TIER_KEYS if given[key] is None})
        for key, spec in given.items():
            if spec is not None:
                conn.execute("UPDATE mod.settings SET value = %s WHERE key = %s",
                             (profile_for(conn, spec) if spec else "", key))
        out("Model profiles:")
        table(rows(conn, """SELECT name, provider, model, CASE WHEN params ? 'pricing' THEN 'yes' ELSE '' END AS priced
                              FROM mod.models ORDER BY name"""), ["name", "provider", "model", "priced"], out)
        settings = dict(conn.execute("SELECT key, value FROM mod.settings WHERE key = ANY (%s)",
                                     (["default_model", *TIER_KEYS],)).fetchall())
        tiers = model_tiers(conn)
        out("")
        if tiers:
            out("Routing is on: work that names no model runs on the tier the low model picks for it.")
            table([{"tier": t, "profile": p, "model": model_label(conn, p)} for t, p in tiers.items()],
                  ["tier", "profile", "model"], out)
            if settings.get("default_model"):
                out(f"default_model {settings['default_model']} is used only by agent runs that name no model.")
            routes = rows(conn, """SELECT kind, subject, tier, decided_by, left(reason, 80) AS reason FROM mod.routes
                                    ORDER BY decided_at DESC LIMIT 25""")
            out("\nRoutes (newest first; clear one with SELECT mod.set_route('<subject>', NULL)):")
            table(routes, ["kind", "subject", "tier", "decided_by", "reason"], out, empty="(none yet)")
        else:
            default = settings.get("default_model")
            out(f"Routing is off. Work that names no model runs on default_model: {default or '(not set)'}.")
            missing = [k.removeprefix("model_") for k in TIER_KEYS if not settings.get(k)]
            if len(missing) < len(TIER_KEYS):
                out(f"Set the {' and '.join(missing)} tier{'s' if len(missing) > 1 else ''} as well to turn it on.")
            else:
                out("Turn it on with --low, --medium and --high.")
    return 0


def cmd_export(args, out: Callable[[str], None] = print) -> int:
    from . import export

    url = database_url(args.database)
    schemas = args.schema or None
    with connect(url) as conn:
        if args.format == "sql":
            text = export.export_sql_proposals(conn, args.run) if args.run or args.approved \
                else export.export_sql_semantics(conn, schemas)
        elif args.format == "dbt":
            text = export.export_dbt(conn, schemas, as_sources=args.sources)
            if args.out and args.out != "-":
                macro = os.path.join(os.path.dirname(os.path.abspath(args.out)), "modelcall_conformance.sql")
                with open(macro, "w", encoding="utf-8", newline="\n") as f:
                    f.write(export.CONFORMANCE_TEST)
                out(f"Wrote {macro} (the generic test behind conformance rules; put it in tests/generic/)")
        else:
            text = export.export_json(conn, schemas)
    write_output(text, args.out, out)
    return 0


def cmd_review(args, out: Callable[[str], None] = print) -> int:
    from .review import terminal_review

    url = database_url(args.database)
    with connect(url) as conn:
        counts = terminal_review(conn, run=args.run, kind=args.kind, status=args.status, write=out,
                                 search=args.search, domain=args.domain)
    out("Reviewed: " + ", ".join(f"{n} {k}" for k, n in counts.items() if n))
    return 0


def cmd_mcp(args, out: Callable[[str], None] = print) -> int:
    from .mcp_server import serve

    serve(database_url(args.database))
    return 0
