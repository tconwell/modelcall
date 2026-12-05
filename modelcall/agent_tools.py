"""The agent's tools. All of them read; the only way to produce output is `propose`.

Every tool runs in a READ ONLY transaction as the modelcall_agent role, with a
statement timeout. What modelcall_agent can read is set by mod.set_policy:
tables and columns at level `allow` are granted to it, everything else is
catalog-only, and objects at `deny` are reported as not existing. The one
exception is check_relationship, which returns counts only and runs through
mod._agent_relationship_check (the engine may call it; modelcall_agent may not).
"""

import asyncio
import json
from contextlib import asynccontextmanager
from typing import Any, AsyncIterator, Optional

import psycopg
from psycopg import sql
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .schema import validation_errors

MAX_RESULT_CHARS = 8000
MAX_CELL_CHARS = 200
QUERY_ROW_LIMIT = 50
STATEMENT_TIMEOUT_MS = 5000
RELATIONSHIP_TIMEOUT_MS = 10000

MAPPING_FORMAT = """Spec: {"name": "lower_snake_name", "target": "schema.table", "mode": "load",
 "sources": [{"alias": "c", "relation": "schema.table"},
             {"alias": "a", "relation": "schema.other", "join": "left", "on": {"op": "=", "args": ["c.account_id", "a.id"]}}],
 "filter": <expr, optional>,
 "columns": {"target_column": <expr>, ...},
 "key": ["target columns that identify a row (must have a unique constraint)"],
 "order_by": [{"expr": <expr>, "desc": true}]   (which source row wins when several map to one key)}
Expressions: "alias.column" | {"value": literal} | {"fn": name, "args": [...]} | {"op": "=", "args": [a, b]} |
 {"cast": <expr>, "to": "numeric"} | {"case": [{"when": <expr>, "then": <expr>}], "else": <expr>} |
 {"resolve": "domain", "value": <expr>, "context": <expr>} (maps raw values to a master-data code set) |
 {"transform": "name", "value": <expr>} (an approved standardization transform).
Optional: "delete_missing": true deletes target rows the mapping no longer produces (with "delete_scope":
 {"target_column": literal} to limit it to this source's rows); "incremental": {"expr": "c.updated_at"} reads only
 rows above the last run's highest value (not with delete_missing).
Functions: lower upper initcap btrim ltrim rtrim length left right substr replace translate regexp_replace
 split_part strpos lpad rpad reverse md5 concat concat_ws coalesce nullif greatest least round trunc abs ceil
 floor to_date to_timestamp to_number to_char date_trunc make_date.
Operators: + - * / % || = <> < <= > >= like ilike and or not "is null" "is not null" in.
Parse text dates with to_date(value, 'format') and an explicit format, not a cast, unless the format is ISO."""

TOOLS: list[dict] = [
    {
        "name": "list_relations",
        "description": "List the tables and views in scope with their kind, estimated row count, comment and "
                       "data policy (allow: values visible; metadata: structure and value-free statistics only).",
        "input_schema": {
            "type": "object",
            "properties": {"schema": {"type": "string", "description": "Limit to one schema in scope"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "describe",
        "description": "Columns (type, nullability, default, comment, policy), keys, foreign keys in both "
                       "directions, check constraints and the comment of one table or view.",
        "input_schema": {
            "type": "object",
            "properties": {"relation": {"type": "string", "description": "schema.table"}},
            "required": ["relation"],
            "additionalProperties": False,
        },
    },
    {
        "name": "profile",
        "description": "Statistics for one column: null fraction, distinct values, and (when its policy is allow) "
                       "the most common values and range.",
        "input_schema": {
            "type": "object",
            "properties": {"relation": {"type": "string"}, "column": {"type": "string"}},
            "required": ["relation", "column"],
            "additionalProperties": False,
        },
    },
    {
        "name": "sample",
        "description": "A few rows of a table whose policy is allow (only the columns you may see).",
        "input_schema": {
            "type": "object",
            "properties": {
                "relation": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 20},
            },
            "required": ["relation"],
            "additionalProperties": False,
        },
    },
    {
        "name": "query",
        "description": f"Run one read-only SELECT to check a hypothesis (joins, cardinality, formats). Returns at "
                       f"most {QUERY_ROW_LIMIT} rows; times out after {STATEMENT_TIMEOUT_MS // 1000}s. Only "
                       "tables and columns with policy allow are readable. Prefer aggregates over raw rows.",
        "input_schema": {
            "type": "object",
            "properties": {"sql": {"type": "string"}},
            "required": ["sql"],
            "additionalProperties": False,
        },
    },
    {
        "name": "check_relationship",
        "description": "Count the rows of one table whose key has no match in another (a candidate foreign key). "
                       "Works at any policy and returns counts only, never values. A table of more than 200,000 rows "
                       "is counted on a sample of about that many (sampled: true, with estimated_orphans). The "
                       "referenced columns need a primary key or unique constraint. Run it before proposing a "
                       "relationship, and put the counts in the evidence.",
        "input_schema": {
            "type": "object",
            "properties": {
                "from": {"type": "string", "description": "schema.table that holds the reference"},
                "columns": {"type": "array", "items": {"type": "string"}, "minItems": 1},
                "to": {"type": "string", "description": "schema.table that is referenced"},
                "ref_columns": {"type": "array", "items": {"type": "string"}, "minItems": 1},
            },
            "required": ["from", "columns", "to", "ref_columns"],
            "additionalProperties": False,
        },
    },
    {
        "name": "check_mapping",
        "description": (
            "Dry-run a mapping spec that loads a target table from source tables. Compiles it and returns "
            "counts (source, joined and mapped rows, distinct keys, existing keys), issues (cast failures with "
            "examples, NULLs in required columns, missing foreign-key targets, duplicate keys, join fan-out, "
            "values not yet mapped in a master-data domain) and a sample of output rows. Only data you may "
            "read is used. Fix every error before proposing the mapping.\n" + MAPPING_FORMAT
        ),
        "input_schema": {
            "type": "object",
            "properties": {"spec": {"type": "object", "description": "The mapping spec"}},
            "required": ["spec"],
            "additionalProperties": False,
        },
    },
    {
        "name": "check_transform",
        "description": (
            "Dry-run a standardization transform on real values of a column: an expression over \"$value\" in the "
            "mapping expression language (functions and operators as for check_mapping). Returns how many values it "
            "changes, failures (NULL results, or values not valid for output_type) with examples, and before/after "
            "pairs. Use it before proposing a transform, e.g. to normalize phone numbers, dates or units."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "expression": {"description": "Expression over \"$value\", e.g. {\"fn\": \"regexp_replace\", "
                                              "\"args\": [\"$value\", {\"value\": \"[^0-9+]\"}, {\"value\": \"\"}, "
                                              "{\"value\": \"g\"}]}"},
                "column": {"type": "string", "description": "schema.table.column whose values to test"},
                "output_type": {"type": "string", "description": "Optional: values must be valid for this type, e.g. date"},
            },
            "required": ["expression", "column"],
            "additionalProperties": False,
        },
    },
    {
        "name": "propose",
        "description": (
            "Record a proposed change for a person to review. This is your only way to change anything. "
            "A new proposal for the same object replaces your earlier one.\n"
            "kind 'comment': a business definition for a table or column; payload "
            "{object: 'table'|'column', schema, table, column (for columns), comment, and optionally synonyms [..], "
            "unit, value_format, examples [..] (a few typical values), categories [..] (for a text column: lower_snake_case "
            "kinds of wrong values found in its values, such as placeholder or location, ending with placeholder and "
            "other; never other columns' names; used by conformance checks)}.\n"
            "kind 'mapping': a mapping spec (see check_mapping) that loads a target table from sources; check it first.\n"
            "kind 'sensitivity': {schema, table, column, class: public|internal|confidential|pii|phi|pci|secret, "
            "policy: allow|metadata|deny (optional; pii/phi/pci/secret default to deny)}. Only with evidence from "
            "names, comments or values.\n"
            "kind 'relationship': an undeclared foreign key {from: schema.table, columns [..], to: schema.table, "
            "ref_columns [..], orphans: <count from check_relationship>, add_constraint: false}. Verify it with "
            "check_relationship first and put the counts in evidence.\n"
            "kind 'quality_rule': {name, schema, table, column, rule: not_null|unique|accepted_values|range|"
            "conformance, params {values | min, max | threshold}, severity: error|warn, description}. A unique rule "
            "over several columns gives columns [..] instead of column. A rule that a NOT NULL, primary key or unique "
            "constraint already enforces is refused: it could never fail.\n"
            "kind 'task': {task: {name, instructions, output (JSON Schema), model?, allow_abstain?}, attach?: "
            "{source: schema.table, input: <SQL expression over its columns>, output: <column or schema.table>}}.\n"
            "kind 'transform': {name, description, expression (over \"$value\"), column (schema.table.column it was "
            "checked on), output_type?}; run check_transform first."
        ),
        "input_schema": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "enum": ["comment", "mapping", "sensitivity", "relationship",
                                                     "quality_rule", "task", "transform"]},
                "payload": {"type": "object"},
                "rationale": {"type": "string", "description": "Why, and how confident you are"},
                "evidence": {"type": "string", "description": "What you observed that supports it"},
            },
            "required": ["kind", "payload", "rationale"],
            "additionalProperties": False,
        },
    },
]
TOOL_SCHEMAS = {t["name"]: t["input_schema"] for t in TOOLS}


class ToolError(Exception):
    """Reported back to the agent as a failed tool call."""


def _json(value: Any) -> str:
    text = json.dumps(value, ensure_ascii=False, default=str)
    if len(text) > MAX_RESULT_CHARS:
        text = text[:MAX_RESULT_CHARS] + f"... [truncated at {MAX_RESULT_CHARS} characters]"
    return text


def _cell(value: Any) -> Any:
    if value is None or isinstance(value, (bool, int, float)):
        return value
    text = value if isinstance(value, str) else json.dumps(value, default=str) if isinstance(value, (dict, list)) else str(value)
    return text if len(text) <= MAX_CELL_CHARS else text[:MAX_CELL_CHARS] + "..."


class Toolbox:
    def __init__(self, pool, run: dict):
        self.pool = pool
        self.run_id = run["id"]
        self.token = run["lease_token"]
        self.scope = list(run["scope"])

    # ------------------------------------------------------------ plumbing
    @asynccontextmanager
    async def _readonly(self) -> AsyncIterator[psycopg.AsyncCursor]:
        async with self.pool.connection() as conn:
            async with conn.transaction():
                await conn.execute("SET TRANSACTION READ ONLY")
                await conn.execute("SET LOCAL ROLE modelcall_agent")
                await conn.execute(f"SET LOCAL statement_timeout = {STATEMENT_TIMEOUT_MS}")
                yield conn.cursor(row_factory=dict_row)

    async def _fetch(self, query: Any, params: Any = None) -> list[dict]:
        async with self._readonly() as cur:
            await cur.execute(query, params)
            return await cur.fetchall()

    async def _relation(self, name: str) -> dict:
        """Resolve schema.table within scope; denied or out-of-scope objects do not exist."""
        # Resolved in the catalogs, not with to_regclass, which needs USAGE on the schema: at policy
        # metadata modelcall_agent has none, yet may still see the structure.
        rows = await self._fetch(
            """SELECT c.oid, n.nspname AS schema, c.relname AS name, c.relkind,
                      mod.policy_level(n.nspname, c.relname) AS level
                 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace,
                      parse_ident(%s) AS ident
                WHERE cardinality(ident) = 2 AND n.nspname = ident[1] AND c.relname = ident[2]
                  AND c.relkind IN ('r', 'p', 'v', 'm', 'f')""",
            (name,),
        )
        if not rows or rows[0]["schema"] not in self.scope or rows[0]["level"] == "deny":
            raise ToolError(f"no relation {name!r} in scope; use list_relations (names are schema.table)")
        return rows[0]

    async def _column(self, rel: dict, column: str) -> str:
        rows = await self._fetch(
            """SELECT mod.policy_level(%s, %s, a.attname) AS level FROM pg_attribute a
                WHERE a.attrelid = %s AND a.attname = %s AND a.attnum > 0 AND NOT a.attisdropped""",
            (rel["schema"], rel["name"], rel["oid"], column),
        )
        if not rows or rows[0]["level"] == "deny":
            raise ToolError(f"no column {column!r} in {rel['schema']}.{rel['name']}")
        return rows[0]["level"]

    # --------------------------------------------------------------- tools
    async def call(self, name: str, arguments: dict) -> tuple[str, bool]:
        """Run a tool. Returns (content, is_error)."""
        if name not in TOOL_SCHEMAS or name == "propose":  # propose goes through record_proposal
            return f"unknown tool {name!r}", True
        errors = validation_errors(arguments, TOOL_SCHEMAS[name])
        if errors:
            return "invalid arguments: " + "; ".join(errors), True
        try:
            result = await asyncio.wait_for(getattr(self, name)(**arguments),
                                            timeout=max(STATEMENT_TIMEOUT_MS * 3, RELATIONSHIP_TIMEOUT_MS * 1.5) / 1000)
        except ToolError as exc:
            return str(exc), True
        except asyncio.TimeoutError:
            return "the tool timed out", True
        except psycopg.errors.InsufficientPrivilege as exc:
            return (f"permission denied ({exc.diag.message_primary or exc}): the rows of tables at policy metadata "
                    "are not shared with you. describe, profile and check_relationship work at any policy; sample, "
                    "query, check_mapping and check_transform need policy allow, which a person can set."), True
        except psycopg.errors.QueryCanceled:
            return "the query was cancelled at its time limit; narrow it", True
        except psycopg.errors.ReadOnlySqlTransaction:
            return "only read-only queries are allowed", True
        except psycopg.Error as exc:
            return f"database error: {exc.diag.message_primary or exc}", True
        return result if isinstance(result, str) else _json(result), False

    async def list_relations(self, schema: Optional[str] = None) -> Any:
        if schema is not None and schema not in self.scope:
            raise ToolError(f"schema {schema!r} is not in scope ({', '.join(self.scope)})")
        rows = await self._fetch(
            """SELECT n.nspname || '.' || c.relname AS relation,
                      CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'table' WHEN 'v' THEN 'view'
                                     WHEN 'm' THEN 'materialized view' WHEN 'f' THEN 'foreign table' END AS kind,
                      CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS rows_estimate,
                      obj_description(c.oid, 'pg_class') AS comment,
                      mod.policy_level(n.nspname, c.relname) AS policy
                 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = ANY (%s) AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
                  AND mod.policy_level(n.nspname, c.relname) <> 'deny'
                ORDER BY 1 LIMIT 300""",
            ([schema] if schema else self.scope,),
        )
        return rows or "no tables or views in scope"

    async def describe(self, relation: str) -> Any:
        rel = await self._relation(relation)
        columns = await self._fetch(
            """SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type,
                      NOT a.attnotnull AS nullable, pg_get_expr(d.adbin, d.adrelid) AS default,
                      col_description(a.attrelid, a.attnum) AS comment,
                      mod.policy_level(%s, %s, a.attname) AS policy,
                      (SELECT array_agg(e.enumlabel ORDER BY e.enumsortorder) FROM pg_enum e
                        WHERE e.enumtypid = a.atttypid) AS enum_values
                 FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                WHERE a.attrelid = %s AND a.attnum > 0 AND NOT a.attisdropped
                ORDER BY a.attnum""",
            (rel["schema"], rel["name"], rel["oid"]),
        )
        visible = [{k: v for k, v in c.items() if v is not None} for c in columns if c["policy"] != "deny"]
        constraints = await self._fetch(
            """SELECT CASE contype WHEN 'p' THEN 'primary_key' WHEN 'u' THEN 'unique'
                                   WHEN 'f' THEN 'foreign_key' WHEN 'c' THEN 'check' END AS type,
                      pg_get_constraintdef(oid) AS definition
                 FROM pg_constraint WHERE conrelid = %s AND contype IN ('p', 'u', 'f', 'c')
                ORDER BY contype, conname""",
            (rel["oid"],),
        )
        referenced_by = await self._fetch(
            """SELECT n.nspname || '.' || c.relname AS relation, pg_get_constraintdef(k.oid) AS definition
                 FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
                 JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE k.confrelid = %s AND k.contype = 'f' AND n.nspname = ANY (%s)
                  AND mod.policy_level(n.nspname, c.relname) <> 'deny'""",
            (rel["oid"], self.scope),
        )
        info = await self._fetch(
            """SELECT obj_description(%s, 'pg_class') AS comment,
                      CASE WHEN reltuples < 0 THEN NULL ELSE reltuples::bigint END AS rows_estimate,
                      CASE WHEN relkind = 'v' THEN pg_get_viewdef(%s) END AS view_definition
                 FROM pg_class WHERE oid = %s""",
            (rel["oid"], rel["oid"], rel["oid"]),
        )
        result = {"relation": f"{rel['schema']}.{rel['name']}", "policy": rel["level"],
                  **{k: v for k, v in info[0].items() if v is not None},
                  "columns": visible, "constraints": constraints, "referenced_by": referenced_by}
        hidden = len(columns) - len(visible)
        if hidden:
            result["hidden_columns"] = hidden
        return result

    async def profile(self, relation: str, column: str) -> Any:
        rel = await self._relation(relation)
        level = await self._column(rel, column)
        rows = await self._fetch("SELECT mod._column_stats(%s, %s) AS stats", (rel["oid"], column))
        stats = rows[0]["stats"] or {}
        if stats.get("analyzed"):
            return {"relation": relation, "column": column, "policy": level, **stats}
        if level != "allow":
            return {"relation": relation, "column": column, "policy": level,
                    "note": "no statistics yet (the table has not been analyzed), and its values are not shared"}
        ident, table = sql.Identifier(column), sql.Identifier(rel["schema"], rel["name"])
        sample = sql.SQL("(SELECT {c} AS v FROM {t} LIMIT 10000) s").format(c=ident, t=table)
        counts = await self._fetch(sql.SQL(
            "SELECT count(*) AS rows_sampled, count(v) AS non_null, count(DISTINCT v) AS distinct FROM {s}"
        ).format(s=sample))
        top = await self._fetch(sql.SQL(
            "SELECT v::text AS value, count(*) AS count FROM {s} WHERE v IS NOT NULL GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 10"
        ).format(s=sample))
        return {"relation": relation, "column": column, "policy": level, "analyzed": False,
                "computed_from_first_rows": True, **counts[0],
                "most_common": [{"value": _cell(r["value"]), "count": r["count"]} for r in top]}

    async def sample(self, relation: str, limit: int = 10) -> Any:
        rel = await self._relation(relation)
        if rel["level"] != "allow":
            raise ToolError(f"{relation} is at policy {rel['level']}: its rows are not shared. Use describe and profile.")
        cols = await self._fetch(
            """SELECT a.attname FROM pg_attribute a
                WHERE a.attrelid = %s AND a.attnum > 0 AND NOT a.attisdropped
                  AND mod.policy_level(%s, %s, a.attname) = 'allow'
                ORDER BY a.attnum""",
            (rel["oid"], rel["schema"], rel["name"]),
        )
        if not cols:
            raise ToolError(f"no columns of {relation} are shared")
        names = [c["attname"] for c in cols]
        rows = await self._fetch(sql.SQL("SELECT {cols} FROM {t} LIMIT {n}").format(
            cols=sql.SQL(", ").join(sql.Identifier(n) for n in names),
            t=sql.Identifier(rel["schema"], rel["name"]), n=sql.Literal(limit)))
        return {"relation": relation, "columns": names, "rows": [[_cell(r[n]) for n in names] for r in rows]}

    async def query(self, **arguments: Any) -> Any:  # the argument is named "sql"
        text = arguments["sql"].strip().rstrip(";").strip()
        if not text:
            raise ToolError("sql is empty")
        # Wrapping in a subquery admits exactly one SELECT/VALUES/WITH...SELECT statement.
        wrapped = sql.SQL("SELECT * FROM ({q}) AS modelcall_query LIMIT {n}").format(
            q=sql.SQL(text), n=sql.Literal(QUERY_ROW_LIMIT + 1))
        async with self._readonly() as cur:
            await cur.execute(wrapped)
            rows = await cur.fetchall()
            names = [d.name for d in cur.description or []]
        return {"columns": names, "rows": [[_cell(r[n]) for n in names] for r in rows[:QUERY_ROW_LIMIT]],
                "truncated": len(rows) > QUERY_ROW_LIMIT}

    async def check_relationship(self, **arguments: Any) -> Any:  # one argument is named "from"
        payload = {k: arguments[k] for k in ("from", "columns", "to", "ref_columns")}
        # Not as modelcall_agent: the function reads the tables with its owner's privileges and returns counts only.
        async with self.pool.connection() as conn:
            async with conn.transaction():
                await conn.execute("SET TRANSACTION READ ONLY")
                await conn.execute(f"SET LOCAL statement_timeout = {RELATIONSHIP_TIMEOUT_MS}")
                cur = await conn.execute("SELECT mod._agent_relationship_check(%s::jsonb, %s::text[])",
                                         (Jsonb(payload), self.scope))
                result = (await cur.fetchone())[0]
        return {"from": payload["from"], "to": payload["to"], **result}

    async def check_transform(self, expression: Any, column: str, output_type: Optional[str] = None) -> Any:
        parts = column.split(".")
        if len(parts) != 3 or parts[0] not in self.scope:
            raise ToolError(f"column must be schema.table.column in scope ({', '.join(self.scope)})")
        rows = await self._fetch("SELECT mod.check_transform(%s::jsonb, %s, %s) AS result",
                                 (Jsonb(expression), column, output_type))
        result = rows[0]["result"]
        result.pop("sql", None)
        return result

    async def check_mapping(self, spec: dict) -> Any:
        rows = await self._fetch("SELECT mod.check_mapping(%s::jsonb, false) AS result", (Jsonb(spec),))
        result = rows[0]["result"]
        result.pop("sql", None)  # the compiled statement is for reviewers
        return result

    async def record_proposal(self, conn: psycopg.AsyncConnection, arguments: dict) -> tuple[str, bool]:
        """Insert the proposal on `conn` (inside the caller's transaction, together with its step)."""
        errors = validation_errors(arguments, TOOL_SCHEMAS["propose"])
        if errors:
            return "invalid arguments: " + "; ".join(errors), True
        evidence = arguments.get("evidence")
        try:
            async with conn.transaction():  # a savepoint: a rejected proposal does not abort the step
                cur = await conn.execute(
                    "SELECT mod._propose(%s::bigint, %s::uuid, %s::text, %s::jsonb, %s::text, %s::jsonb)",
                    (self.run_id, self.token, arguments["kind"], Jsonb(arguments["payload"]),
                     arguments["rationale"], Jsonb({"notes": evidence}) if evidence else None),
                )
                proposal_id = (await cur.fetchone())[0]
        except psycopg.errors.LockNotAvailable:
            raise
        except psycopg.Error as exc:
            return f"proposal not recorded: {exc.diag.message_primary or exc}", True
        return f"proposal {proposal_id} recorded for review", False
