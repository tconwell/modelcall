-- ============================================================================
-- modelcall: tighter column selection for schema-wide checks, and cancelling checks.
--
-- A first check of a market-data schema spent most of its calls on columns the
-- check cannot judge usefully: a non-unique ticker column, price ranges stored
-- as text ("$12.50 - $15.20") and company names with thousands of distinct
-- values. Schema-wide checks now skip them; naming a column still checks it.
--
--   SELECT mod.cancel_check('nasdaq.tickers.name');   -- its queued and running runs
--   SELECT mod.cancel_checks();                       -- every queued and running run
-- ============================================================================

ALTER TABLE mod.check_runs DROP CONSTRAINT check_runs_state_check;
ALTER TABLE mod.check_runs ADD CONSTRAINT check_runs_state_check
    CHECK (state IN ('queued', 'running', 'done', 'failed', 'skipped', 'cancelled'));

-- True when most of the values PostgreSQL sampled for a column are numbers, prices,
-- percentages, ranges or dates written as text.
CREATE FUNCTION mod._numeric_text(sample text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT count(*) >= 5
           AND count(*) FILTER (WHERE v ~ '^[[:space:]$€£¥%+()\-–—.,:/0-9]*[0-9][[:space:]$€£¥%+()\-–—.,:/0-9]*$')
               >= 0.9 * count(*)
      FROM unnest(sample) AS v
     WHERE v IS NOT NULL AND btrim(v) <> '';
$$;

-- Same signature and columns as before; three more reasons to skip a column.
CREATE OR REPLACE FUNCTION mod.check_candidates(schema_name text)
RETURNS TABLE (column_name text, data_type text, policy text, distinct_estimate numeric, included boolean, reason text)
LANGUAGE sql STABLE AS $$
    WITH cols AS (
        SELECT n.nspname::text AS sch, c.relname::text AS tbl, a.attname::text AS col, c.oid AS rel, a.attnum,
               format_type(a.atttypid, a.atttypmod) AS typ, t.typtype, t.typcategory,
               mod.policy_level(n.nspname, c.relname, a.attname) AS level,
               s.n_distinct, s.avg_width, c.reltuples,
               CASE WHEN n_distinct_estimate.v >= 0 THEN n_distinct_estimate.v END AS est,
               -- PostgreSQL's own sample of the column: its most common values and histogram bounds.
               CASE WHEN t.typcategory = 'S'
                    THEN coalesce(s.most_common_vals::text::text[], '{}') || coalesce(s.histogram_bounds::text::text[], '{}')
               END AS sample
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
          JOIN pg_type t ON t.oid = a.atttypid
          LEFT JOIN pg_stats s ON s.schemaname = n.nspname AND s.tablename = c.relname AND s.attname = a.attname
          CROSS JOIN LATERAL (SELECT CASE WHEN s.n_distinct >= 0 THEN s.n_distinct
                                          WHEN s.n_distinct < 0 THEN round(-s.n_distinct * greatest(c.reltuples, 0))
                                     END AS v) n_distinct_estimate
         WHERE n.nspname = check_candidates.schema_name AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
           AND NOT c.relispartition
    )
    SELECT sch || '.' || tbl || '.' || col, typ, level, est,
           r.reason IS NULL, coalesce(r.reason, 'text values judged against the column definition')
      FROM cols
      CROSS JOIN LATERAL (SELECT CASE
          WHEN level = 'deny' THEN 'policy deny: hidden'
          WHEN typtype <> 'e' AND typcategory <> 'S' THEN 'not text (' || typ || ')'
          WHEN EXISTS (SELECT FROM pg_index ix WHERE ix.indrelid = cols.rel AND ix.indisunique AND ix.indnkeyatts = 1
                          AND ix.indkey[0] = cols.attnum) THEN 'identifier (unique)'
          WHEN col ~* '(^id$|_id$|^uuid$|_uuid$|_key$|^key$|_hash$|^hash$|_token$)'
            OR col ~* '(^|_)(ticker|symbol|cusip|isin|sedol|cik|lei|figi)s?($|_)' THEN 'identifier (by name)'
          WHEN n_distinct = -1 THEN 'identifier (every value distinct)'
          WHEN avg_width > 80 OR col ~* '(description|comment|notes?|body|text|message|summary|remarks?|address)' THEN 'free text'
          WHEN col ~* '(email|phone|url|website|uri)' THEN 'contact or link (check formats with rules instead)'
          WHEN mod._numeric_text(sample) THEN 'numbers or dates stored as text (check formats with rules instead)'
          WHEN est > 2000 THEN 'many distinct values (about ' || est || '): a check judges a sample of them, '
                               'so name the column to check it (modelcall check --column, or mod.check_column)'
          WHEN level <> 'allow' THEN 'policy metadata: values are not shared (allow with mod.set_policy)'
          END AS reason) r
     ORDER BY 1;
$$;

-- Cancels the queued and running runs of one column. A running worker loses its lease
-- and stops at its next record or heartbeat; values it already judged stay cached.
CREATE FUNCTION mod.cancel_check(column_name text) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    n int;
BEGIN
    UPDATE mod.check_runs r
       SET state = 'cancelled', reason = 'cancelled by ' || session_user, finished_at = now(),
           lease_token = NULL, lease_until = NULL
     WHERE r.column_name = mod._column_name(cancel_check.column_name) AND r.state IN ('queued', 'running');
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;
COMMENT ON FUNCTION mod.cancel_check(text) IS 'Cancels the queued and running conformance checks of one column; returns how many';

-- Cancels every queued and running conformance check.
CREATE FUNCTION mod.cancel_checks() RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    n int;
BEGIN
    UPDATE mod.check_runs r
       SET state = 'cancelled', reason = 'cancelled by ' || session_user, finished_at = now(),
           lease_token = NULL, lease_until = NULL
     WHERE r.state IN ('queued', 'running');
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;
COMMENT ON FUNCTION mod.cancel_checks() IS 'Cancels every queued and running conformance check; returns how many';

GRANT EXECUTE ON FUNCTION mod._numeric_text(text[]) TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.cancel_check(text), mod.cancel_checks() TO modelcall_admin;

INSERT INTO mod.migrations (id) VALUES ('0013_check_controls');
