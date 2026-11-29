"""Does modelcall make an LLM agent more accurate on findata? A two-arm benchmark.

Arm A (baseline): the catalog an agent gets without modelcall (schemas, tables, views, columns, types and the
existing Postgres comments) and read-only SQL.
Arm B: the same prompt and SQL, plus the modelcall MCP tools (list_tables, describe_table, search_definitions,
conformance; the code of `modelcall/mcp_server.py`, called in process) and the modelcall label tables.

    python -m bench.agent_bench run   --name luna-1 --reps 3      # costs money: model calls
    python -m bench.agent_bench score --name luna-1               # free: reads the results

Connection: BENCH_DATABASE_URL, or --pg-env FILE (a dotenv file with LOCAL_DATABASE or PGDATABASE, PGHOST,
PGPORT, PGUSER, PGPASSWORD). Every statement runs in a READ ONLY transaction with a timeout. The model key
comes from OPENAI_API_KEY, or --key-env FILE (a dotenv file that sets it).
"""

import argparse
import asyncio
import hashlib
import json
import math
import os
import random
import re
import sys
import time
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path
from typing import Any, Optional

import psycopg

from modelcall.mcp_server import TOOLS as MCP_TOOLS, Server as McpServer
from modelcall.providers import ProviderError, create_provider

from .questions import QUESTIONS

HERE = Path(__file__).resolve().parent
RESULTS = HERE / "results"

# What arm A may not see: the modelcall schema and the tables modelcall wrote. labels.risk_factors_pilot is not
# among them: it is the source text a person split out of sec.filingItemSections for tagging, and an
# analyst without modelcall would have it too (it makes the baseline stronger on the risk questions).
MODELCALL_TABLES = ("labels.ticker_security_type", "labels.risk_factor_categories_pilot",
                "labels.risk_filing_categories_pilot", "labels.risk_factor_audit_pilot")
BASE_SCHEMAS = ("nasdaq", "market", "sec", "portfolio", "ops")
SHARED_LABEL_TABLES = ("labels.risk_factors_pilot",)
MCP_TOOL_NAMES = ("list_tables", "describe_table", "search_definitions", "conformance")

DENY_ALWAYS = re.compile(
    r"\b(pg_terminate_backend|pg_cancel_backend|pg_sleep\w*|pg_reload_conf|pg_read_\w+|pg_ls_\w+|pg_stat_file|"
    r"dblink\w*|lo_\w+|set_config|pg_advisory\w*|pg_notify|txid_current|copy)\b", re.I)
DENY_ARM_A = re.compile(r"(\bmod\s*\.|\"mod\"\s*\.|ticker_security_type|risk_factor_categories_pilot|"
                        r"risk_filing_categories_pilot|risk_factor_audit_pilot)", re.I)
# Arms without findata's comments (A0, M) must not read them back from the catalog with SQL.
DENY_COMMENTS = re.compile(r"\b(col_description|obj_description|shobj_description|pg_description)\b", re.I)

# Each arm: where the catalog's comments come from, and whether it gets the modelcall tools and label tables.
#   A   findata's own comments (written by its owner)          B   A plus the modelcall MCP tools and labels
#   A0  no comments at all                                    M   the definitions modelcall wrote in a copy of
#                                                                 findata without comments (bench/blind_copy.py)
#   MP  as M, from a copy where modelcall could read every value (bench/modelcall_blind.py setup --allow-values)
#   MV  the same kind of arm as MP, kept as a second label for another copy
ARMS = {"A": {"comments": "source", "modelcall": False}, "B": {"comments": "source", "modelcall": True},
        "A0": {"comments": None, "modelcall": False}, "M": {"comments": "blind", "modelcall": False},
        "MV": {"comments": "blind", "modelcall": False}, "MP": {"comments": "blind", "modelcall": False}}
READ_STATEMENT = re.compile(r"^\s*(\(\s*)*(select|with|table|values|explain|show)\b", re.I | re.S)

MAX_ROWS = 50
MAX_CELL = 300
MAX_RESULT_CHARS = 12000
STATEMENT_TIMEOUT = "60s"

SYSTEM_PROMPT = """\
You are a data analyst. Answer the question about findata, a PostgreSQL 18 research database of SEC filings, \
Nasdaq listings and prices, market analytics and FRED macro series.

Use the tools to look at the data and run read-only SQL (one statement per call; results show at most 50 rows, \
so aggregate in SQL). Check your answer against the data before giving it. When you have it, call the answer \
tool once with the value (a number, a string, or a list of strings, as the question asks), its unit, the SQL \
that produced it, and short notes. Give numbers in the unit the question asks for, as plain numbers. If the \
data cannot answer the question exactly, give your best answer and say why in the notes.

The catalog of the database follows: schemas, tables and views, columns with their types, and the comments \
the database's owner wrote on them.

{catalog}"""

MODELCALL_SECTION = """

## modelcall

This database is governed by modelcall. Its tools (list_tables, describe_table, search_definitions, conformance) \
serve reviewed definitions, relationships, data-quality rules and conformance: the share of a column's rows \
that hold what the column is defined to hold, with the most common violations. modelcall also wrote these tables \
of model-made labels, which you can query with SQL:

{labels}

modelcall server instructions: {instructions}"""

ANSWER_TOOL = {
    "name": "answer",
    "description": "Give the final answer. Call it once, at the end.",
    "input_schema": {
        "type": "object",
        "properties": {
            "value": {"description": "The answer: a number, a string, or a list of strings.",
                      "anyOf": [{"type": "number"}, {"type": "string"},
                                {"type": "array", "items": {"type": "string"}}]},
            "unit": {"type": "string", "description": "Unit of a numeric answer, e.g. percent, USD billions."},
            "sql": {"type": "string", "description": "The SQL that produced the answer."},
            "notes": {"type": "string", "description": "Assumptions and caveats, briefly."},
        },
        "required": ["value"],
    },
}
SQL_TOOL = {
    "name": "run_sql",
    "description": "Run one read-only SQL statement on findata and return up to 50 rows.",
    "input_schema": {"type": "object", "properties": {"sql": {"type": "string"}}, "required": ["sql"]},
}


# --------------------------------------------------------------------------- connection
def load_env_file(path: str) -> dict:
    from dotenv import dotenv_values
    return {k: v for k, v in dotenv_values(path).items() if v is not None}


def conninfo(args, dbname: Optional[str] = None) -> str:
    """Read-only connection to findata, or to another database on the same server (dbname)."""
    url = os.environ.get("BENCH_DATABASE_URL")
    options = "-c default_transaction_read_only=on -c statement_timeout=120000"
    if url and not args.pg_env:
        extra = {"dbname": dbname} if dbname else {}
        return psycopg.conninfo.make_conninfo(url, options=options, application_name="modelcall-bench", **extra)
    if not args.pg_env:
        sys.exit("set BENCH_DATABASE_URL or pass --pg-env")
    env = load_env_file(args.pg_env)
    return psycopg.conninfo.make_conninfo(
        dbname=dbname or env.get("LOCAL_DATABASE") or env.get("PGDATABASE"), host=env.get("PGHOST", "localhost"),
        port=env.get("PGPORT", "5432"), user=env.get("PGUSER"), password=env.get("PGPASSWORD"),
        options=options, application_name="modelcall-bench")


def jsonable(value: Any) -> Any:
    if isinstance(value, Decimal):
        return float(value)
    if isinstance(value, (list, tuple)):
        return [jsonable(v) for v in value]
    return value


# ------------------------------------------------------------------------------ catalog
def catalog(conn: psycopg.Connection, relations: Optional[tuple] = None, schemas: tuple = (),
            comments: bool = True) -> str:
    """Tables, views and materialized views with columns, types and (unless comments=False) comments."""
    rows = conn.execute("""
        SELECT n.nspname || '.' || c.relname AS rel,
               CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' ELSE 'table' END AS kind,
               obj_description(c.oid, 'pg_class') AS comment,
               a.attname, format_type(a.atttypid, a.atttypmod) AS type, col_description(c.oid, a.attnum) AS col_comment
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
         WHERE c.relkind IN ('r', 'p', 'v', 'm') AND NOT c.relispartition
           AND (n.nspname = ANY(%s) OR n.nspname || '.' || c.relname = ANY(%s))
         ORDER BY n.nspname, c.relname, a.attnum""", (list(schemas), list(relations or ()))).fetchall()
    out, current = [], None
    for rel, kind, comment, col, typ, col_comment in rows:
        if not comments:
            comment = col_comment = None
        if rel != current:
            current = rel
            out.append(f"\n{rel} ({kind})" + (f": {comment}" if comment else ""))
        out.append(f"  {col} {typ}" + (f": {col_comment}" if col_comment else ""))
    return "\n".join(out).strip()


def build_prompts(conn: psycopg.Connection, blind: Optional[psycopg.Connection] = None) -> dict:
    """The system prompt of each arm: one template, the catalog's comments from where the arm says."""
    base = SYSTEM_PROMPT.format(catalog=catalog(conn, SHARED_LABEL_TABLES, BASE_SCHEMAS))
    labels = catalog(conn, MODELCALL_TABLES)
    instructions = McpServer(conn).handle({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                           "params": {}})["result"]["instructions"]
    prompts = {"A": base, "B": base + MODELCALL_SECTION.format(labels=labels, instructions=instructions),
               "A0": SYSTEM_PROMPT.format(catalog=catalog(conn, SHARED_LABEL_TABLES, BASE_SCHEMAS, comments=False))}
    if blind is not None:  # M, MV or MP, whichever copy --blind-db names
        prompts["M"] = prompts["MV"] = prompts["MP"] = SYSTEM_PROMPT.format(catalog=catalog(blind, SHARED_LABEL_TABLES, BASE_SCHEMAS))
    return prompts


def tools_for(arm: str) -> list[dict]:
    tools = [SQL_TOOL]
    if ARMS[arm]["modelcall"]:
        tools += [{"name": t["name"], "description": t["description"], "input_schema": t["inputSchema"]}
                  for t in MCP_TOOLS if t["name"] in MCP_TOOL_NAMES]
    return tools + [ANSWER_TOOL]


# -------------------------------------------------------------------------------- tools
def run_sql(conn: psycopg.Connection, arm: str, sql: str) -> tuple[str, bool, Optional[str]]:
    """(result text, is_error, blocked reason)."""
    sql = (sql or "").strip().rstrip(";").strip()
    if not READ_STATEMENT.match(sql):
        return "error: only one read-only statement (SELECT, WITH, TABLE, VALUES, EXPLAIN, SHOW) is allowed", True, None
    if DENY_ALWAYS.search(sql):
        return "error: that function or command is not allowed here", True, "deny_always"
    if ARMS[arm]["comments"] != "source" and DENY_COMMENTS.search(sql):
        return "error: reading comments from the catalog is not available here", True, "comments"
    if not ARMS[arm]["modelcall"] and DENY_ARM_A.search(sql):
        # What the agent would see if the object did not exist: it is not part of the baseline.
        return "error: relation does not exist (not available in this database)", True, "modelcall_object"
    try:
        conn.execute("BEGIN READ ONLY")
        conn.execute(f"SET LOCAL statement_timeout = '{STATEMENT_TIMEOUT}'")
        cur = conn.execute(sql)
        if cur.description is None:
            return "ok (no rows)", False, None
        cols = [d.name for d in cur.description]
        rows = cur.fetchmany(MAX_ROWS + 1)
        more = len(rows) > MAX_ROWS
        rows = rows[:MAX_ROWS]
        lines = ["\t".join(cols)]
        for r in rows:
            cells = []
            for v in r:
                text = "NULL" if v is None else (json.dumps(v, default=str) if isinstance(v, (dict, list)) else str(v))
                cells.append(text if len(text) <= MAX_CELL else text[:MAX_CELL] + "...")
            lines.append("\t".join(cells).replace("\n", " "))
        text = "\n".join(lines)
        if len(text) > MAX_RESULT_CHARS:
            text = text[:MAX_RESULT_CHARS] + "\n... (output truncated)"
        footer = f"\n({len(rows)} rows shown; more rows exist)" if more else f"\n({len(rows)} rows)"
        return text + footer, False, None
    except psycopg.Error as exc:
        message = exc.diag.message_primary if exc.diag.message_primary else str(exc)
        return f"error: {message}", True, None
    finally:
        conn.execute("ROLLBACK")


def call_tool(conn: psycopg.Connection, mcp: Optional[McpServer], arm: str, name: str, args: dict
              ) -> tuple[str, bool, Optional[str]]:
    if name == "run_sql":
        return run_sql(conn, arm, args.get("sql", ""))
    if ARMS[arm]["modelcall"] and name in MCP_TOOL_NAMES and mcp is not None:
        result = mcp.call_tool(name, {k: v for k, v in args.items() if not k.startswith("_")})
        text = result["content"][0]["text"]
        if len(text) > MAX_RESULT_CHARS * 2:
            text = text[:MAX_RESULT_CHARS * 2] + "... (output truncated)"
        return text, bool(result.get("isError")), None
    return f"error: unknown tool {name}", True, None


# ----------------------------------------------------------------------------- the agent
async def chat_with_retry(provider, system: str, messages: list, tools: list, attempts: int = 4):
    for attempt in range(attempts):
        try:
            return await provider.chat(system=system, messages=messages, tools=tools)
        except ProviderError as exc:
            if not exc.retryable or attempt == attempts - 1:
                raise
            await asyncio.sleep(5 * 2 ** attempt + random.random())


def turn_cost(pricing: dict, turn) -> float:
    return ((turn.input_tokens or 0) * pricing["input_per_mtok"] + (turn.output_tokens or 0) * pricing["output_per_mtok"]
            + (turn.cache_read_tokens or 0) * pricing["cache_read_per_mtok"]) / 1e6


async def run_one(cfg: dict, prompts: dict, q: dict, arm: str, rep: int, ci: str) -> dict:
    provider = create_provider(cfg["provider"], cfg["model"], cfg["params"], cfg["timeout"])
    system, tools = prompts[arm], tools_for(arm)
    messages: list[dict] = [{"role": "user", "content": q["question"]}]
    record: dict = {"qid": q["id"], "arm": arm, "rep": rep, "model": cfg["model"], "started": now(),
                    "turns": 0, "input_tokens": 0, "cache_read_tokens": 0, "output_tokens": 0, "cost_usd": 0.0,
                    "tool_calls": [], "answer": None, "final_text": None, "error": None, "blocked": []}
    t0 = time.time()
    conn = await asyncio.to_thread(psycopg.connect, ci, autocommit=True)
    mcp = McpServer(conn) if ARMS[arm]["modelcall"] else None
    nudged = False
    try:
        while record["turns"] < cfg["max_turns"]:
            turn = await chat_with_retry(provider, system, messages, tools)
            record["turns"] += 1
            record["input_tokens"] += turn.input_tokens or 0
            record["cache_read_tokens"] += turn.cache_read_tokens or 0
            record["output_tokens"] += turn.output_tokens or 0
            record["cost_usd"] += turn_cost(cfg["pricing"], turn)
            messages.append({"role": "assistant", "text": turn.text, "provider": provider.name, "raw": turn.raw,
                             "tool_calls": [{"id": c.id, "name": c.name, "input": c.input} for c in turn.tool_calls]})
            if turn.text:
                record["final_text"] = turn.text
            if not turn.tool_calls:
                if nudged:
                    break
                nudged = True
                messages.append({"role": "user", "content": "Call the answer tool with your final answer."})
                continue
            results = []
            for call in turn.tool_calls:
                if call.name == "answer":
                    record["answer"] = call.input
                    results.append({"id": call.id, "name": call.name, "content": "recorded", "is_error": False})
                    continue
                text, is_error, blocked = await asyncio.to_thread(call_tool, conn, mcp, arm, call.name, call.input)
                if blocked:
                    record["blocked"].append({"reason": blocked, "input": call.input})
                record["tool_calls"].append({"name": call.name, "input": call.input, "is_error": is_error,
                                             "result": text[:1500]})
                results.append({"id": call.id, "name": call.name, "content": text, "is_error": is_error})
            messages.append({"role": "tool", "results": results})
            if record["answer"] is not None:
                break
    except Exception as exc:  # a failed run is recorded, scored wrong, and can be rerun with --retry-errors
        record["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        await asyncio.to_thread(conn.close)
    record["seconds"] = round(time.time() - t0, 1)
    return record


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def sha(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]


SCORED_FIELDS = ("id", "group", "question", "kind", "sql", "tolerance", "aliases", "accept", "accept_sets")


def questions_sha() -> str:
    """Fingerprint of what the agent sees and what scoring uses; notes (needs, expected) can change."""
    return sha(json.dumps([{k: q.get(k) for k in SCORED_FIELDS} for q in QUESTIONS], sort_keys=True, default=str))


async def run_all(args) -> None:
    if args.key_env:
        os.environ.update({k: v for k, v in load_env_file(args.key_env).items() if k == "OPENAI_API_KEY"})
    out = RESULTS / args.name
    out.mkdir(parents=True, exist_ok=True)
    ci = conninfo(args)
    questions = [q for q in QUESTIONS if not args.only or q["id"] in args.only.split(",")]
    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    if unknown := [a for a in arms if a not in ARMS]:
        sys.exit(f"unknown arms {unknown}; choose from {list(ARMS)}")
    if {"M", "MV", "MP"} & set(arms) and not args.blind_db:
        sys.exit("arm M needs --blind-db (the database modelcall described, see bench/blind_copy.py)")
    with psycopg.connect(ci, autocommit=True) as conn:
        if args.blind_db:
            with psycopg.connect(conninfo(args, args.blind_db), autocommit=True) as blind:
                prompts = build_prompts(conn, blind)
        else:
            prompts = build_prompts(conn)
        prompts = {arm: prompts[arm] for arm in arms}
        gt_path = out / "ground_truth.json"
        gt = json.loads(gt_path.read_text()) if gt_path.exists() else {}
        for q in questions:  # the ground truth as of the run, so later loads cannot shift it
            if q["id"] not in gt:
                rows = conn.execute(q["sql"]).fetchall()
                value = [r[0] for r in rows] if q["kind"] == "set" else (rows[0][0] if rows else None)
                gt[q["id"]] = {"value": jsonable(value), "computed_at": now()}
        gt_path.write_text(json.dumps(gt, indent=1))
    for arm, text in prompts.items():
        (out / f"prompt_{arm}.txt").write_text(text, encoding="utf-8")
    cfg = {"provider": args.provider, "model": args.model, "timeout": 180.0, "max_turns": args.max_turns,
           "params": {"max_completion_tokens": 16000, **({"reasoning_effort": args.reasoning} if args.reasoning else {}),
                      **({"api_key_env": "OPENAI_API_KEY"} if args.provider == "openai" else {})},
           "pricing": {"input_per_mtok": args.price_in, "output_per_mtok": args.price_out,
                       "cache_read_per_mtok": args.price_cached}}
    meta_path = out / "meta.json"
    meta = {"name": args.name, "created": now(), "config": cfg, "reps": args.reps, "arms": arms,
            **({"blind_db": args.blind_db} if args.blind_db else {}),
            "prompt_sha": {k: sha(v) for k, v in prompts.items()},
            "prompt_tokens_estimate": {k: len(v) // 4 for k, v in prompts.items()},
            "questions_sha": questions_sha()}
    if meta_path.exists():  # a resumed run: keep when it started, record the latest settings
        old = json.loads(meta_path.read_text())
        if old["prompt_sha"] != meta["prompt_sha"] or old["questions_sha"] != meta["questions_sha"]:
            sys.exit(f"{args.name} was started with other prompts or questions; use a new --name")
        meta["created"], meta["reps"] = old["created"], max(old["reps"], args.reps)
    meta_path.write_text(json.dumps(meta, indent=1))

    runs_path = out / "runs.jsonl"
    done = set()
    if runs_path.exists():
        for line in runs_path.read_text(encoding="utf-8").splitlines():
            r = json.loads(line)
            if not (args.retry_errors and r.get("error")):
                done.add((r["qid"], r["arm"], r["rep"]))
    jobs = [(q, arm, rep) for rep in range(args.reps) for q in questions for arm in arms
            if (q["id"], arm, rep) not in done]
    random.Random(args.seed).shuffle(jobs)
    spent = sum(json.loads(l)["cost_usd"] for l in runs_path.read_text(encoding="utf-8").splitlines()) \
        if runs_path.exists() else 0.0
    print(f"{len(jobs)} runs to do; ${spent:.3f} spent so far in {args.name}", flush=True)
    sem = asyncio.Semaphore(args.concurrency)
    lock = asyncio.Lock()
    state = {"spent": spent, "stopped": False}

    async def worker(q, arm, rep):
        async with sem:
            if state["spent"] >= args.budget:
                state["stopped"] = True
                return
            record = await run_one(cfg, prompts, q, arm, rep, ci)
            async with lock:
                state["spent"] += record["cost_usd"]
                with runs_path.open("a", encoding="utf-8") as f:
                    f.write(json.dumps(record, default=str) + "\n")
                print(f"{q['id']} {arm} rep{rep}: {record['turns']} turns, ${record['cost_usd']:.4f}, "
                      f"{record['seconds']}s, answer={json.dumps((record['answer'] or {}).get('value'), default=str)[:80]}"
                      f"{' ERROR ' + record['error'][:120] if record['error'] else ''}  [total ${state['spent']:.3f}]",
                      flush=True)

    await asyncio.gather(*(worker(*j) for j in jobs))
    if state["stopped"]:
        print(f"stopped at the budget of ${args.budget}", flush=True)


# ------------------------------------------------------------------------------ scoring
NUMBER = re.compile(r"-?\d[\d,]*\.?\d*(?:[eE][-+]?\d+)?|-?\.\d+")


def to_number(value: Any) -> Optional[float]:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        m = NUMBER.search(value.replace("−", "-"))
        if m:
            try:
                return float(m.group(0).replace(",", ""))
            except ValueError:
                return None
    if isinstance(value, list) and len(value) == 1:
        return to_number(value[0])
    return None


def norm_text(value: Any) -> str:
    text = str(value).strip().upper()
    text = re.sub(r"[\"'`]", "", text)
    if re.fullmatch(r"0*\d+", text):
        text = text.lstrip("0") or "0"
    return text


def to_set(value: Any, aliases: dict) -> set:
    if isinstance(value, str):
        items = [v for v in re.split(r"[,;\s]+", value) if v]
    elif isinstance(value, list):
        items = [str(v) for v in value]
    else:
        items = [str(value)] if value is not None else []
    out = set()
    for item in items:
        t = norm_text(item).strip(".()[]")
        out.add(norm_text(aliases.get(t, t)))
    return out


def score_run(q: dict, gt_value: Any, answer: Optional[dict]) -> tuple[bool, str]:
    if not answer or "value" not in answer:
        return False, "no answer"
    value = answer["value"]
    kind = q["kind"]
    if kind == "number":
        got, want = to_number(value), to_number(gt_value)
        if got is None or want is None:
            return False, f"not a number: {value!r}"
        tol = q.get("tolerance", {})
        if "rel" in tol:
            ok = abs(got - want) <= tol["rel"] * abs(want)
        else:
            ok = abs(got - want) <= tol.get("abs", 0) + 1e-9
        return ok, f"got {got:g}, want {want:g}"
    if kind == "set":
        aliases = {norm_text(k): norm_text(v) for k, v in (q.get("aliases") or {}).items()}
        got = to_set(value, aliases)
        targets = [to_set(gt_value, aliases)] + [to_set(s, aliases) for s in q.get("accept_sets", [])]
        ok = any(got == t for t in targets)
        return ok, f"got {sorted(got)}, want {sorted(targets[0])}"
    if kind == "text":
        got = norm_text(value[0] if isinstance(value, list) and len(value) == 1 else value)
        targets = [norm_text(gt_value)] + [norm_text(a) for a in q.get("accept", [])]
        ok = any(got == t or re.search(r"(^|[^A-Z0-9])" + re.escape(t) + r"($|[^A-Z0-9])", got) for t in targets)
        return ok, f"got {got!r}, want {targets[0]!r}"
    return False, f"unknown kind {kind}"


def bootstrap(per_q: dict, arms: list, pairs: list, n: int = 10000, seed: int = 7) -> dict:
    """Percentile intervals, resampling questions (runs of one question are not independent)."""
    qids = sorted(per_q)
    rng = random.Random(seed)
    draws = {k: [] for k in [*arms, *(f"{x}-{y}" for x, y in pairs)]}
    for _ in range(n):
        sample = [rng.choice(qids) for _ in qids]
        means = {arm: sum(per_q[s][arm] for s in sample) / len(sample) for arm in arms}
        for arm in arms:
            draws[arm].append(means[arm])
        for x, y in pairs:
            draws[f"{x}-{y}"].append(means[x] - means[y])

    def interval(xs):
        xs = sorted(xs)
        return [xs[int(0.025 * len(xs))], xs[int(0.975 * len(xs)) - 1]]
    return {k: interval(v) for k, v in draws.items()}


def sign_test(wins: int, losses: int) -> float:
    """Two-sided exact sign test p-value on questions where the arms differ."""
    n = wins + losses
    if n == 0:
        return 1.0
    k = min(wins, losses)
    p = sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n
    return min(1.0, 2 * p)


def load_scored(name: str, arms: Optional[set] = None) -> list[dict]:
    """The runs of one result set, scored against its own ground truth and the overrides in review.json."""
    out = RESULTS / name
    gt = json.loads((out / "ground_truth.json").read_text())
    runs = [json.loads(l) for l in (out / "runs.jsonl").read_text(encoding="utf-8").splitlines()]
    review_path = HERE / "review.json"
    review = json.loads(review_path.read_text(encoding="utf-8")).get(name, {}) if review_path.exists() else {}
    qs = {q["id"]: q for q in QUESTIONS}
    rows = []
    for r in runs:
        if arms is not None and r["arm"] not in arms:
            continue
        ok, detail = score_run(qs[r["qid"]], gt[r["qid"]]["value"], r["answer"])
        verdict = review.get(f"{r['qid']}/{r['arm']}/{r['rep']}")
        rows.append({**r, "source": name, "auto": ok, "correct": verdict["correct"] if verdict else ok,
                     "detail": detail, "review": verdict["reason"] if verdict else None})
    return rows


def score_all(args) -> None:
    out = RESULTS / args.name
    meta = json.loads((out / "meta.json").read_text())
    rows = load_scored(args.name)
    for spec in args.include or []:  # an arm of another result set, e.g. luna:A
        other, arm = spec.split(":")
        rows += load_scored(other, {arm})
    arms = sorted({x["arm"] for x in rows}, key=lambda a: list(ARMS).index(a))
    pairs = [tuple(p.split("-")) for p in (args.pairs or "").split(",") if p] or \
        [(arms[i], arms[0]) for i in range(1, len(arms))]
    qs = {q["id"]: q for q in QUESTIONS}
    per_q: dict = {}
    for qid in qs:
        per_q[qid] = {}
        for arm in arms:
            rs = [x for x in rows if x["qid"] == qid and x["arm"] == arm]
            per_q[qid][arm] = sum(x["correct"] for x in rs) / len(rs) if rs else float("nan")
    per_q = {k: v for k, v in per_q.items() if not any(math.isnan(x) for x in v.values())}

    def summary(subset: list[str], label: str) -> dict:
        sub = {k: per_q[k] for k in subset if k in per_q}
        if not sub:
            return {}
        acc = {arm: sum(v[arm] for v in sub.values()) / len(sub) for arm in arms}
        ci = bootstrap(sub, arms, pairs)
        maj = {k: {arm: v[arm] > 0.5 for arm in arms} for k, v in sub.items()}
        comparisons = {}
        for x, y in pairs:
            to_right = sorted(k for k, v in maj.items() if v[x] and not v[y])
            to_wrong = sorted(k for k, v in maj.items() if v[y] and not v[x])
            comparisons[f"{x}-{y}"] = {"difference": acc[x] - acc[y], "ci95": ci[f"{x}-{y}"],
                                       f"right_in_{x}_only": to_right, f"right_in_{y}_only": to_wrong,
                                       "sign_test_p": sign_test(len(to_right), len(to_wrong))}
        return {"label": label, "questions": len(sub), "accuracy": acc,
                "ci95": {arm: ci[arm] for arm in arms}, "comparisons": comparisons}

    groups = {}
    for q in QUESTIONS:
        groups.setdefault(q["group"], []).append(q["id"])
    non_risk = [q["id"] for q in QUESTIONS if q["group"] != "risk"]
    report = {"name": args.name, "model": meta["config"]["model"], "reps": meta["reps"], "arms": arms,
              "included": args.include or [], "runs": len(rows),
              "all": summary(list(qs), "all 30 questions"),
              "without_risk": summary(non_risk, "the 23 questions not about risk factors"),
              "groups": {g: summary(ids, g) for g, ids in groups.items()},
              "per_question": per_q}
    cost = {}
    for arm in arms:
        rs = [x for x in rows if x["arm"] == arm]
        cost[arm] = {"runs": len(rs), "usd": round(sum(x["cost_usd"] for x in rs), 4),
                     "input_tokens": sum(x["input_tokens"] for x in rs),
                     "cache_read_tokens": sum(x["cache_read_tokens"] for x in rs),
                     "output_tokens": sum(x["output_tokens"] for x in rs),
                     "mean_turns": round(sum(x["turns"] for x in rs) / max(1, len(rs)), 2),
                     "errors": sum(1 for x in rs if x["error"]),
                     "no_answer": sum(1 for x in rs if not x["answer"]),
                     "blocked_queries": sum(len(x["blocked"]) for x in rs),
                     "tool_use": {}}
        for x in rs:
            for c in x["tool_calls"]:
                cost[arm]["tool_use"][c["name"]] = cost[arm]["tool_use"].get(c["name"], 0) + 1
    report["cost"] = cost
    report["auto_vs_reviewed"] = {"overridden": sum(1 for x in rows if x["review"] is not None),
                                  "auto_accuracy": {arm: round(sum(x["auto"] for x in rows if x["arm"] == arm)
                                                               / max(1, sum(1 for x in rows if x["arm"] == arm)), 4)
                                                    for arm in arms}}
    (out / "report.json").write_text(json.dumps(report, indent=1, default=str))
    own = [x for x in rows if x["source"] == args.name]
    with (out / "scored.jsonl").open("w", encoding="utf-8") as f:
        for x in own:
            f.write(json.dumps({k: x[k] for k in ("qid", "arm", "rep", "auto", "correct", "detail", "review",
                                                  "turns", "cost_usd", "error")}, default=str) + "\n")
    # Disagreements to review by hand: every wrong run of this result set, with the answer and its SQL
    with (out / "review_todo.md").open("w", encoding="utf-8") as f:
        for x in sorted(own, key=lambda x: (x["qid"], x["arm"], x["rep"])):
            if x["auto"] and not args.all_runs:
                continue
            a = x["answer"] or {}
            f.write(f"## {x['qid']}/{x['arm']}/{x['rep']}  auto={'right' if x['auto'] else 'WRONG'}  {x['detail']}\n\n"
                    f"Q: {qs[x['qid']]['question']}\n\nvalue: {json.dumps(a.get('value'), default=str)}  "
                    f"unit: {a.get('unit')}\n\nnotes: {a.get('notes')}\n\n```sql\n{a.get('sql')}\n```\n\n"
                    f"error: {x['error']}\n\n")

    def pct(v):
        return f"{100 * v:.1f}%"
    for key in ("all", "without_risk"):
        sm = report[key]
        print(sm["label"] + ": " + ", ".join(f"{arm} {pct(sm['accuracy'][arm])} [{pct(sm['ci95'][arm][0])}, "
                                            f"{pct(sm['ci95'][arm][1])}]" for arm in arms))
        for name, c in sm["comparisons"].items():
            print(f"  {name}: {100 * c['difference']:+.1f} pts [{100 * c['ci95'][0]:+.1f}, {100 * c['ci95'][1]:+.1f}] "
                  + ", ".join(f"{k}={v}" for k, v in c.items() if k.startswith("right_in")) + f", p={c['sign_test_p']:.3g}")
    for g, sm in report["groups"].items():
        print(g, {arm: pct(v) for arm, v in sm["accuracy"].items()},
              {n: {k: v for k, v in c.items() if k.startswith("right_in")} for n, c in sm["comparisons"].items()})
    print("cost", {arm: c["usd"] for arm, c in cost.items()}, "| overrides", report["auto_vs_reviewed"]["overridden"])


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--name", required=True)
    r.add_argument("--provider", default="openai")
    r.add_argument("--model", default="gpt-6-luna")
    r.add_argument("--reasoning", default=None, help="reasoning effort (default: the model's own)")
    r.add_argument("--price-in", type=float, default=0.10, help="USD per million uncached input tokens")
    r.add_argument("--price-cached", type=float, default=0.01, help="USD per million cached input tokens")
    r.add_argument("--price-out", type=float, default=0.50, help="USD per million output tokens")
    r.add_argument("--reps", type=int, default=3)
    r.add_argument("--arms", default="A,B", help=f"comma-separated, from {', '.join(ARMS)}")
    r.add_argument("--blind-db", help="database on the same server whose comments arm M uses")
    r.add_argument("--only", default="", help="comma-separated question ids")
    r.add_argument("--concurrency", type=int, default=4)
    r.add_argument("--max-turns", type=int, default=20)
    r.add_argument("--budget", type=float, default=10.0, help="stop starting runs past this many USD")
    r.add_argument("--seed", type=int, default=1)
    r.add_argument("--retry-errors", action="store_true")
    r.add_argument("--pg-env")
    r.add_argument("--key-env")
    s = sub.add_parser("score")
    s.add_argument("--name", required=True)
    s.add_argument("--all-runs", action="store_true", help="write every run to review_todo.md, not only wrong ones")
    s.add_argument("--include", action="append", help="add an arm of another result set, e.g. luna:A")
    s.add_argument("--pairs", help="comparisons, e.g. M-A0,M-A (default: every arm against the first)")
    c = sub.add_parser("prompts", help="write both system prompts to results/<name>/ without calling a model")
    c.add_argument("--name", required=True)
    c.add_argument("--pg-env")
    c.add_argument("--blind-db", help="also write arm M's prompt from this database's comments")
    args = p.parse_args()
    if args.cmd == "run":
        asyncio.run(run_all(args))
    elif args.cmd == "score":
        score_all(args)
    else:
        out = RESULTS / args.name
        out.mkdir(parents=True, exist_ok=True)
        with psycopg.connect(conninfo(args), autocommit=True) as conn:
            if args.blind_db:
                with psycopg.connect(conninfo(args, args.blind_db), autocommit=True) as blind:
                    prompts = build_prompts(conn, blind)
            else:
                prompts = build_prompts(conn)
        for arm, text in prompts.items():
            (out / f"prompt_{arm}.txt").write_text(text, encoding="utf-8")
            print(arm, len(text), "chars, about", len(text) // 4, "tokens")


if __name__ == "__main__":
    main()
