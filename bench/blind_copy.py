"""Build findata_blind: findata's schemas without a single comment, for modelcall to describe from scratch.

    python -m bench.blind_copy --pg-env C:\\sec-etl\\.env [--target findata_blind]

findata is only read (pg_dump and COPY TO in read-only transactions). The target database is created on the
same server. Structure comes from pg_dump --no-comments (tables, views, functions, keys, indexes, triggers);
the two foreign keys are created NOT VALID because the data is partly sampled. Tables up to FULL_BYTES are
copied whole; larger ones get a repeatable block sample of at most SAMPLE_ROWS rows and SAMPLE_BYTES.
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import psycopg

from .agent_bench import load_env_file

SCHEMAS = ("sec", "nasdaq", "market", "portfolio", "ops")
EXTRA_TABLES = ("labels.risk_factors_pilot",)
FULL_BYTES = 400 * 2 ** 20
SAMPLE_ROWS = 200_000
SAMPLE_BYTES = 100 * 2 ** 20
PG_BIN = Path(os.environ.get("PG_BIN", r"C:\Program Files\PostgreSQL\18\bin"))


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--pg-env", required=True)
    p.add_argument("--source", default=None, help="source database (default: LOCAL_DATABASE from --pg-env)")
    p.add_argument("--target", default="findata_blind")
    args = p.parse_args()
    env = load_env_file(args.pg_env)
    source = args.source or env.get("LOCAL_DATABASE") or env.get("PGDATABASE")
    if args.target == source:
        sys.exit("target must differ from the source")
    common = dict(host=env.get("PGHOST", "localhost"), port=env.get("PGPORT", "5432"), user=env.get("PGUSER"),
                  password=env.get("PGPASSWORD"), application_name="modelcall-bench-blind-copy")
    read_only = "-c default_transaction_read_only=on"
    src_info = psycopg.conninfo.make_conninfo(dbname=source, options=read_only, **common)
    dst_info = psycopg.conninfo.make_conninfo(dbname=args.target, **common)
    proc_env = {**os.environ, "PGPASSWORD": env.get("PGPASSWORD") or os.environ.get("PGPASSWORD", ""), "PGHOST": common["host"],
                "PGPORT": str(common["port"]), "PGUSER": env.get("PGUSER", "")}

    with psycopg.connect(psycopg.conninfo.make_conninfo(dbname="postgres", **common), autocommit=True) as admin:
        if admin.execute("SELECT 1 FROM pg_database WHERE datname = %s", (args.target,)).fetchone():
            sys.exit(f"{args.target} exists already; drop it first to rebuild")
        admin.execute(f'CREATE DATABASE "{args.target}"')
    print(f"created {args.target}", flush=True)

    with tempfile.TemporaryDirectory() as tmp:
        def dump(section: str, selectors: list[str]) -> Path:
            out = Path(tmp) / f"{section}-{len(selectors)}.sql"
            subprocess.run([str(PG_BIN / "pg_dump"), "-d", source, "--schema-only", f"--section={section}",
                            "--no-comments", "--no-owner", "--no-privileges", "--no-security-labels",
                            "--no-publications", "--no-subscriptions", *selectors, "-f", str(out)],
                           env=proc_env, check=True)
            return out

        def load(path: Path) -> None:
            subprocess.run([str(PG_BIN / "psql"), "-q", "-v", "ON_ERROR_STOP=1", "-d", args.target, "-f", str(path)],
                           env=proc_env, check=True, stdout=subprocess.DEVNULL)

        schema_sel = [a for s in SCHEMAS for a in ("-n", s)]
        table_sel = [a for t in EXTRA_TABLES for a in ("-t", t)]
        pre, pre_extra = dump("pre-data", schema_sel), dump("pre-data", table_sel)
        post, post_extra = dump("post-data", schema_sel), dump("post-data", table_sel)
        with psycopg.connect(dst_info, autocommit=True) as dst:
            for schema in {t.split(".")[0] for t in EXTRA_TABLES}:
                dst.execute(f'CREATE SCHEMA IF NOT EXISTS "{schema}"')
        load(pre)
        load(pre_extra)
        print("structure loaded", flush=True)

        with psycopg.connect(src_info) as src, psycopg.connect(dst_info) as dst:
            tables = src.execute("""
                SELECT n.nspname, c.relname, greatest(c.reltuples, 0)::bigint, pg_total_relation_size(c.oid),
                       array_agg(quote_ident(a.attname) ORDER BY a.attnum)
                  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                 WHERE c.relkind = 'r' AND (n.nspname = ANY(%s) OR n.nspname || '.' || c.relname = ANY(%s))
                 GROUP BY 1, 2, 3, 4 ORDER BY 4""", (list(SCHEMAS), list(EXTRA_TABLES))).fetchall()
            for schema, table, est_rows, size, cols in tables:
                name, collist = f'"{schema}"."{table}"', ", ".join(cols)
                if size <= FULL_BYTES or est_rows == 0:
                    query, how = f"SELECT {collist} FROM {name}", "all"
                else:
                    rows = min(SAMPLE_ROWS, int(SAMPLE_BYTES / (size / est_rows)))
                    pct = min(100.0, 1.5 * 100.0 * rows / est_rows)
                    query = (f"SELECT {collist} FROM {name} TABLESAMPLE SYSTEM ({pct:.6f}) REPEATABLE (42) "
                             f"LIMIT {rows}")
                    how = f"sample of {rows:,}"
                t0, copied = time.time(), 0
                with src.cursor().copy(f"COPY ({query}) TO STDOUT (FORMAT BINARY)") as cin, \
                        dst.cursor().copy(f"COPY {name} ({collist}) FROM STDIN (FORMAT BINARY)") as cout:
                    for block in cin:
                        cout.write(block)
                dst.commit()
                copied = dst.execute(f"SELECT count(*) FROM {name}").fetchone()[0]
                print(f"{schema}.{table}: {how}, {copied:,} rows in {time.time() - t0:.0f}s", flush=True)
            src.rollback()

        for path in (post, post_extra):  # keys, indexes, triggers; foreign keys NOT VALID (sampled data)
            text = path.read_text(encoding="utf-8")
            text = re.sub(r"(FOREIGN KEY [^;]*?);", r"\1 NOT VALID;", text)
            path.write_text(text, encoding="utf-8")
            load(path)
        print("keys, indexes and triggers loaded", flush=True)

    with psycopg.connect(dst_info, autocommit=True) as dst:
        for (mv,) in dst.execute("""SELECT format('%%I.%%I', schemaname, matviewname) FROM pg_matviews
                                     WHERE schemaname = ANY(%s)""", (list(SCHEMAS),)).fetchall():
            dst.execute(f"REFRESH MATERIALIZED VIEW {mv}")
        dst.execute("ANALYZE")
        comments = dst.execute("SELECT count(*) FROM pg_description d JOIN pg_class c ON c.oid = d.objoid "
                               "JOIN pg_namespace n ON n.oid = c.relnamespace "
                               "WHERE n.nspname <> 'pg_catalog' AND n.nspname <> 'information_schema'").fetchone()[0]
        print(f"done: {comments} comments on tables and columns in {args.target}", flush=True)


if __name__ == "__main__":
    main()
