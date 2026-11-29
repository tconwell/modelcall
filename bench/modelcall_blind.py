"""Have modelcall describe findata_blind from scratch, and approve what it proposes, unedited.

    python -m bench.modelcall_blind setup    --pg-env C:\\sec-etl\\.env
    python -m bench.modelcall_blind annotate --pg-env C:\\sec-etl\\.env --key-env .env [--budget 3]
    python -m bench.modelcall_blind status   --pg-env C:\\sec-etl\\.env
    python -m bench.modelcall_blind export   --pg-env C:\\sec-etl\\.env --out definitions.jsonl

setup installs modelcall in findata_blind and copies findata's model profile and data policies (so the agent sees
what it would see on findata: names, types, statistics, and values only of the columns findata allows).
With --allow-values every schema is set to allow, so the agent can also sample and query values.
Every command takes --target to work on another copy (e.g. findata_blind_profiled).
annotate runs `modelcall annotate` schema by schema; after each run every comment proposal is approved and applied
as is, which writes it as a Postgres comment in findata_blind. Then `modelcall annotate --changed` repeats for the
objects still without a definition, up to --rounds times. Nothing else is approved. findata is only read.
"""

import argparse
import json
import os
import sys
from types import SimpleNamespace

import psycopg

from .agent_bench import load_env_file

SCHEMAS = ("ops", "portfolio", "labels", "nasdaq", "market", "sec")  # small first


def conninfo(env: dict, dbname: str, read_only: bool = False) -> str:
    return psycopg.conninfo.make_conninfo(
        dbname=dbname, host=env.get("PGHOST", "localhost"), port=env.get("PGPORT", "5432"), user=env.get("PGUSER"),
        password=env.get("PGPASSWORD"), application_name="modelcall-bench-blind",
        **({"options": "-c default_transaction_read_only=on"} if read_only else {}))


def coverage(conn: psycopg.Connection, schema: str) -> tuple[int, int]:
    """(objects with a definition, objects) in one schema."""
    return conn.execute("""SELECT count(*) FILTER (WHERE status = 'current'), count(*) FROM mod.semantics_status
                            WHERE schema_name = %s AND status <> 'dropped'""", (schema,)).fetchone()


def spent(conn: psycopg.Connection) -> float:
    return float(conn.execute("SELECT coalesce(sum(cost_usd), 0) FROM mod.agent_status").fetchone()[0])


def setup(env: dict, source: str, target: str, allow_values: bool = False) -> None:
    from modelcall.migrate import migrate

    ran = migrate(conninfo(env, target))
    print(f"installed modelcall in {target}: {', '.join(ran) or 'already current'}")
    with psycopg.connect(conninfo(env, source, read_only=True)) as src, \
            psycopg.connect(conninfo(env, target), autocommit=True) as dst:
        name, provider, model, params, description = src.execute(
            "SELECT m.name, m.provider, m.model, m.params, m.description FROM mod.models m "
            "JOIN mod.settings s ON s.key = 'default_model' AND s.value = m.name").fetchone()
        dst.execute("""INSERT INTO mod.models (name, provider, model, params, description) VALUES (%s, %s, %s, %s, %s)
                       ON CONFLICT (name) DO UPDATE SET provider = EXCLUDED.provider, model = EXCLUDED.model,
                                                        params = EXCLUDED.params""",
                    (name, provider, model, psycopg.types.json.Jsonb(params), description))
        dst.execute("UPDATE mod.settings SET value = %s WHERE key = 'default_model'", (name,))
        print(f"model profile {name}: {provider} {model}")
        policies = src.execute("SELECT concat_ws('.', schema_name, table_name, column_name), level "
                               "FROM mod.policies ORDER BY 1").fetchall()
        for obj, level in policies:
            dst.execute("SELECT mod.set_policy(%s, %s)", (obj, level))
        print(f"{len(policies)} data policies copied from {source}; everything else stays at the default")
        if allow_values:  # the agent may sample and query values of every column it describes
            for schema in SCHEMAS:
                dst.execute("SELECT mod.set_policy(%s, 'allow')", (schema,))
            print(f"values allowed in {', '.join(SCHEMAS)}")


def approve_comments(conn: psycopg.Connection, run_id: int) -> tuple[int, int]:
    """Approve and apply every comment proposal of a run, unedited. (applied, other proposals left alone)."""
    applied = 0
    for (pid,) in conn.execute("SELECT id FROM mod.proposals WHERE run_id = %s AND kind = 'comment' "
                               "AND status = 'proposed' ORDER BY id", (run_id,)).fetchall():
        conn.execute("SELECT mod.approve(%s, %s)", (pid, "benchmark: approved unedited"))
        conn.execute("SELECT mod.apply(%s)", (pid,))
        applied += 1
    other = conn.execute("SELECT count(*) FROM mod.proposals WHERE run_id = %s AND kind <> 'comment'",
                         (run_id,)).fetchone()[0]
    return applied, other


def annotate(env: dict, target: str, args) -> None:
    from modelcall import cli

    url = conninfo(env, target)
    for schema in args.schema or SCHEMAS:
        for round_ in range(args.rounds):
            with psycopg.connect(url, autocommit=True) as conn:
                done, total = coverage(conn, schema)
                cost = spent(conn)
            if done >= total:
                break
            if cost >= args.budget:
                sys.exit(f"stopped: ${cost:.3f} spent, budget ${args.budget}")
            print(f"\n== {schema}, round {round_ + 1}: {done}/{total} objects have a definition; ${cost:.3f} so far",
                  flush=True)
            with psycopg.connect(url, autocommit=True) as conn:
                before = conn.execute("SELECT coalesce(max(id), 0) FROM mod.agent_runs").fetchone()[0]
            # The values policy is set by setup (--allow-values), so annotate is not asked to change it.
            cli.cmd_annotate(SimpleNamespace(database=url, schema=[schema], changed=round_ > 0, model=None,
                                             max_steps=args.max_steps, export=None, out=None,
                                             allow_values=False, yes=False),
                              confirm=lambda question: False)
            with psycopg.connect(url, autocommit=True) as conn:
                for (run_id,) in conn.execute("SELECT id FROM mod.agent_runs WHERE id > %s ORDER BY id",
                                              (before,)).fetchall():
                    applied, other = approve_comments(conn, run_id)
                    print(f"run {run_id}: applied {applied} definitions unedited; {other} other proposals left "
                          f"for review", flush=True)
    status(env, target)


def export(env: dict, source: str, target: str, path: str) -> None:
    """Every definition modelcall recorded, beside the source database's own comment on the same object."""
    with (psycopg.connect(conninfo(env, target, read_only=True)) as dst,
          psycopg.connect(conninfo(env, source, read_only=True)) as src):
        rows = dst.execute("""SELECT schema_name, table_name, column_name, definition, unit, value_format, synonyms,
                                     categories FROM mod.semantics ORDER BY 1, 2, 3 NULLS FIRST""").fetchall()
        owner = {(s, t, c): d for s, t, c, d in src.execute("""
            SELECT n.nspname, c.relname, NULL::text, obj_description(c.oid, 'pg_class') FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'v', 'm') AND NOT c.relispartition
            UNION ALL
            SELECT n.nspname, c.relname, a.attname, col_description(c.oid, a.attnum) FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
              JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
             WHERE c.relkind IN ('r', 'v', 'm') AND NOT c.relispartition""").fetchall()}
    with open(path, "w", encoding="utf-8") as f:
        for s, t, c, d, unit, fmt, syn, cats in rows:
            extra = {k: v for k, v in (("unit", unit), ("value_format", fmt), ("synonyms", syn), ("categories", cats)) if v}
            f.write(json.dumps({"object": ".".join(x for x in (s, t, c) if x), "modelcall": d, "owner": owner.get((s, t, c)),
                                **extra}, ensure_ascii=False, default=str) + "\n")
    hedges = sum(1 for r in rows if r[3] and ("not specified" in r[3] or "does not" in r[3]))
    print(f"{len(rows)} definitions to {path}; {sum(len(r[3] or '') for r in rows):,} characters; "
          f"{hedges} say something is not specified")


def status(env: dict, target: str) -> None:
    with psycopg.connect(conninfo(env, target), autocommit=True) as conn:
        for schema in SCHEMAS:
            done, total = coverage(conn, schema)
            print(f"{schema}: {done}/{total} objects defined")
        runs = conn.execute("SELECT id, state, stop_reason, steps, proposals, round(cost_usd, 4) FROM mod.agent_status "
                            "ORDER BY id").fetchall()
        for r in runs:
            print("run", *r)
        print(f"total ${spent(conn):.4f}; proposals by kind and status:",
              json.dumps(conn.execute("SELECT jsonb_object_agg(kind || '/' || status, n) FROM (SELECT kind, status, "
                                      "count(*) n FROM mod.proposals GROUP BY 1, 2) x").fetchone()[0]))


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["setup", "annotate", "status", "export"])
    p.add_argument("--allow-values", action="store_true", help="setup: let the agent see values in every schema")
    p.add_argument("--out", help="export: the JSON lines file to write")
    p.add_argument("--pg-env", required=True)
    p.add_argument("--key-env", help="dotenv file with OPENAI_API_KEY (annotate)")
    p.add_argument("--target", default="findata_blind")
    p.add_argument("--schema", action="append", help="only these schemas (default: all, small first)")
    p.add_argument("--rounds", type=int, default=3, help="annotate runs per schema, the later ones --changed")
    p.add_argument("--max-steps", type=int, default=80)
    p.add_argument("--budget", type=float, default=3.0, help="stop starting runs past this many USD")
    args = p.parse_args()
    env = load_env_file(args.pg_env)
    source = env.get("LOCAL_DATABASE") or env.get("PGDATABASE")
    if args.target == source:
        sys.exit("the target must not be findata itself")
    if args.key_env:
        os.environ.update({k: v for k, v in load_env_file(args.key_env).items() if k == "OPENAI_API_KEY"})
    os.environ["MODELCALL_DATABASE_URL"] = conninfo(env, args.target)  # anything that falls back to it gets the copy
    if args.command == "setup":
        setup(env, source, args.target, args.allow_values)
    elif args.command == "export":
        export(env, source, args.target, args.out or "definitions.jsonl")
    elif args.command == "annotate":
        annotate(env, args.target, args)
    else:
        status(env, args.target)


if __name__ == "__main__":
    main()
