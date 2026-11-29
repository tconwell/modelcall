"""Column profiles for writing definitions: what the data holds, read before a model describes it.

Statistics come from mod._column_stats (pg_stats), which shows most common values and ranges only for columns
at policy allow. A column at allow without statistics (a view, or a table never analyzed) is profiled from its
first rows instead. Values of columns at metadata are never read here: their profile is null fraction and
distinct count only, so a profile never shares more than the data policy does.
"""

from collections import Counter
from typing import Any, Optional

import psycopg
from psycopg import sql
from psycopg.rows import dict_row

SAMPLE_ROWS = 2_000
STATEMENT_TIMEOUT = "20s"
MAX_VALUE_CHARS = 60
MOST_COMMON = 6
MIN_FREQUENCY = 0.01  # a value under 1% of rows is not "most common" in any useful sense


def relations(conn: psycopg.Connection, schemas: list[str]) -> list[dict]:
    """Tables, views and materialized views in the schemas, with their columns and policies (deny left out)."""
    rows = conn.cursor(row_factory=dict_row).execute("""
        SELECT c.oid, n.nspname AS schema, c.relname AS name,
               CASE c.relkind WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized view' ELSE 'table' END AS kind,
               CASE WHEN c.reltuples < 0 THEN NULL ELSE c.reltuples::bigint END AS rows_estimate,
               mod.policy_level(n.nspname, c.relname) AS level,
               coalesce(jsonb_agg(jsonb_build_object('name', a.attname, 'type', format_type(a.atttypid, a.atttypmod),
                                                     'not_null', a.attnotnull,
                                                     'level', mod.policy_level(n.nspname, c.relname, a.attname))
                                  ORDER BY a.attnum) FILTER (WHERE a.attnum IS NOT NULL), '[]') AS columns
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
         WHERE n.nspname = ANY (%s) AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
           AND mod.policy_level(n.nspname, c.relname) <> 'deny'
         GROUP BY c.oid, n.nspname, c.relname, c.relkind, c.reltuples
         ORDER BY n.nspname, c.relname""", (schemas,)).fetchall()
    for r in rows:
        r["columns"] = [c for c in r["columns"] if c["level"] != "deny"]
    return rows


def _short(value: Any) -> str:
    text = str(value).replace("\n", " ")
    return text if len(text) <= MAX_VALUE_CHARS else text[:MAX_VALUE_CHARS - 1] + "…"


NO_VALUES_TYPES = ("tsvector", "tsquery", "bytea")  # their values say nothing a definition needs
TEXT_TYPES = ("text", "character", "json", "xml")
WIDE_BYTES = 500  # wider columns (documents, HTML) are read from a few rows only, and cut short


def _read_rows(conn: psycopg.Connection, rel: dict, columns: list[str], limit: int) -> dict[str, list]:
    """The first rows of some columns, as text cut to 200 characters: one query per relation."""
    cols = sql.SQL(", ").join(sql.SQL("left({c}::text, 200)").format(c=sql.Identifier(c)) for c in columns)
    with conn.transaction():
        conn.execute("SET LOCAL transaction_read_only = on")
        conn.execute(f"SET LOCAL statement_timeout = '{STATEMENT_TIMEOUT}'")
        rows = conn.execute(sql.SQL("SELECT {cols} FROM {t} LIMIT {n}").format(
            cols=cols, t=sql.Identifier(rel["schema"], rel["name"]), n=sql.Literal(limit))).fetchall()
    return {c: [r[i] for r in rows] for i, c in enumerate(columns)}


def _from_values(values: list, wide: bool) -> dict:
    """Null fraction, distinct count and most common values of a column's first rows."""
    present = [v for v in values if v is not None]
    out: dict = {"rows_read": len(values), "null_fraction": 1 - len(present) / len(values) if values else None}
    if not present:
        return out
    counts = Counter(present)
    if not wide:
        out["distinct"] = len(counts)
    top = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
    frequent = [(v, n / len(present)) for v, n in top if n > 1 and n / len(present) >= MIN_FREQUENCY]
    if frequent and not wide:
        out["most_common"] = frequent[:MOST_COMMON]
    else:
        out["examples"] = [v for v, _ in top[:3]]
    return out


def _from_stats(stats: dict, column: dict) -> tuple[dict, bool]:
    """A column's profile from pg_stats, and whether its values are too wide to read in bulk."""
    out = {k: stats[k] for k in ("null_fraction", "distinct", "distinct_fraction") if k in stats}
    if column["level"] != "allow" or column["type"].startswith(NO_VALUES_TYPES):
        return out, False
    common = [(m["value"], m["frequency"]) for m in stats.get("most_common") or []]
    # Postgres leaves values over 1 kB out of its statistics, so long text can look narrow: judge by the values too
    wide = (stats.get("avg_width_bytes") or 0) > WIDE_BYTES or any(len(str(v)) > 100 for v, _ in common)
    frequent = [(v, f) for v, f in common if f >= MIN_FREQUENCY]
    if frequent and not wide:
        out["most_common"] = frequent[:MOST_COMMON]
    elif common and not wide:  # near-unique: a most-common list says nothing, a few values say what they look like
        out["examples"] = [v for v, _ in common[:3]]
    if stats.get("histogram_min") is not None and not column["type"].startswith(TEXT_TYPES):
        out["min"], out["max"] = stats["histogram_min"], stats.get("histogram_max")
    return out, wide


def profile_relation(conn: psycopg.Connection, rel: dict) -> dict[str, dict]:
    """What the data says about each column of one relation, within its policy."""
    profiles, wide, unanalyzed, need_rows = {}, set(), False, []
    for col in rel["columns"]:
        stats = conn.execute("SELECT mod._column_stats(%s, %s)", (rel["oid"], col["name"])).fetchone()[0] or {}
        profiles[col["name"]], is_wide = _from_stats(stats, col)
        if is_wide:
            wide.add(col["name"])
        if col["level"] != "allow" or col["type"].startswith(NO_VALUES_TYPES):
            continue
        p = profiles[col["name"]]
        if not stats.get("analyzed"):
            unanalyzed = True
            need_rows.append(col["name"])
        elif not (p.get("most_common") or p.get("examples") or p.get("min") is not None):
            need_rows.append(col["name"])
    if need_rows:  # a view, a table never analyzed, or values too varied for statistics: read a few rows
        try:
            read = _read_rows(conn, rel, need_rows, SAMPLE_ROWS if unanalyzed else 20)
        except psycopg.Error as exc:  # a slow view: describe it without values
            for c in need_rows:
                profiles[c]["error"] = exc.diag.message_primary or str(exc)
        else:
            for c, values in read.items():
                got = _from_values(values, c in wide or not unanalyzed)
                if not unanalyzed:  # statistics already gave the counts; keep only what they lacked
                    got = {k: v for k, v in got.items() if k == "examples"}
                profiles[c].update(got)
    return profiles


def describe_profile(rel: dict, profiles: dict[str, dict]) -> str:
    """One relation as plain text for a prompt: a line per column with what its values show."""
    head = f"{rel['schema']}.{rel['name']} ({rel['kind']}" + (
        f", about {rel['rows_estimate']:,} rows" if rel.get("rows_estimate") else "") + ")"
    lines = [head]
    for col in rel["columns"]:
        p = profiles.get(col["name"], {})
        parts = [col["type"] + (", not null" if col["not_null"] else "")]
        if p.get("null_fraction"):
            nf = 100 * p["null_fraction"]
            parts.append(f"{nf:.0f}% null" if nf >= 1 else f"{nf:.1g}% null")
        if p.get("distinct") is not None:
            parts.append(f"{int(p['distinct']):,} distinct" +
                         (f" in its first {p['rows_read']:,} rows" if p.get("rows_read") else ""))
        elif p.get("distinct_fraction") is not None:
            parts.append(f"distinct in {100 * p['distinct_fraction']:.0f}% of rows")
        if p.get("most_common"):
            parts.append("most common: " + ", ".join(f"{_short(v)} ({100 * f:.0f}%)" for v, f in p["most_common"]))
        if p.get("error"):
            parts.append(f"values not read ({_short(p['error'])})")
        if p.get("min") is not None:
            parts.append(f"range {_short(p['min'])} to {_short(p['max'])}")
        if p.get("examples"):
            parts.append("e.g. " + "; ".join(_short(v) for v in p["examples"]))
        if col["level"] != "allow":
            parts.append("values not shared (policy metadata)")
        lines.append(f"  {col['name']}: " + "; ".join(parts))
    return "\n".join(lines)


def profile_relations(conn: psycopg.Connection, schemas: list[str],
                      only: Optional[set] = None) -> list[tuple[dict, str]]:
    """(relation, its profile as text) for every relation in the schemas, or those in `only` (schema.table)."""
    out = []
    for rel in relations(conn, schemas):
        if only is not None and f"{rel['schema']}.{rel['name']}" not in only:
            continue
        out.append((rel, describe_profile(rel, profile_relation(conn, rel))))
    return out


def batches(profiled: list[tuple[dict, str]], max_columns: int = 40) -> list[list[tuple[dict, str]]]:
    """Relations grouped for one agent run each: small ones together, up to max_columns columns per run."""
    groups: list[list[tuple[dict, str]]] = []
    size = 0
    for item in profiled:
        n = len(item[0]["columns"]) + 1
        if groups and size + n <= max_columns and groups[-1][0][0]["schema"] == item[0]["schema"]:
            groups[-1].append(item)
            size += n
        else:
            groups.append([item])
            size = n
    return groups
