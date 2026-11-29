-- ============================================================================
-- modelcall semantic data quality (design-v1 section 5.2).
--
-- A conformance check asks whether each value of a column belongs to what
-- the column is defined to hold. The engine reads the column's distinct
-- values (as modelcall_agent, so only columns at policy allow), judges each
-- distinct normalized value once against the approved definition, and weights
-- the verdicts by row count. Known values never call a model again; values a
-- reference domain resolves conform without a model; a reviewer's
-- mod.judge_value overrides the model and becomes an evaluation example.
--
--   SELECT mod.check_column('shop.orders.carrier');
--   SELECT * FROM mod.conformance;
--   SELECT * FROM mod.violations('shop.orders.carrier');
-- ============================================================================

-- A column at policy allow is readable even when its table is at the default
-- (metadata): the most specific setting wins, as in mod.policy_level. Deny on
-- the schema or table still hides everything in it.
CREATE OR REPLACE FUNCTION mod._grant_agent(schema_name text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    rel  record;
    cols text;
    any_allowed boolean := false;
BEGIN
    IF to_regnamespace(quote_ident(schema_name)) IS NULL THEN
        RETURN;
    END IF;
    EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA %I FROM modelcall_agent', schema_name);
    FOR rel IN
        SELECT c.oid, c.relname
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = schema_name AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
    LOOP
        CONTINUE WHEN mod.policy_level(schema_name, rel.relname) = 'deny';
        SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum) INTO cols
          FROM pg_attribute a
         WHERE a.attrelid = rel.oid AND a.attnum > 0 AND NOT a.attisdropped
           AND mod.policy_level(schema_name, rel.relname, a.attname) = 'allow';
        IF cols IS NOT NULL THEN
            EXECUTE format('GRANT SELECT (%s) ON %I.%I TO modelcall_agent', cols, schema_name, rel.relname);
            any_allowed := true;
        END IF;
    END LOOP;
    IF any_allowed THEN
        EXECUTE format('GRANT USAGE ON SCHEMA %I TO modelcall_agent', schema_name);
    ELSE
        EXECUTE format('REVOKE USAGE ON SCHEMA %I FROM modelcall_agent', schema_name);
    END IF;
END $$;

CREATE TABLE mod.checks (
    column_name     text PRIMARY KEY,
    rel             regclass NOT NULL,
    attname         text NOT NULL,
    reference       text REFERENCES mod.domains (name) ON DELETE SET NULL ON UPDATE CASCADE,
    context_columns text[] NOT NULL DEFAULT '{}',
    watch           boolean NOT NULL DEFAULT false,
    max_distinct    int NOT NULL DEFAULT 2000 CHECK (max_distinct > 0),
    sample_rows     int NOT NULL DEFAULT 5000 CHECK (sample_rows > 0),
    model           text REFERENCES mod.models (name),
    pack            int NOT NULL DEFAULT 20 CHECK (pack BETWEEN 1 AND 100),
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      text NOT NULL DEFAULT session_user
);
COMMENT ON TABLE mod.checks IS 'Columns with a conformance check: reference domain, context columns, watch mode, sampling limits';

CREATE TABLE mod.check_runs (
    id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    column_name        text NOT NULL REFERENCES mod.checks ON DELETE CASCADE,
    kind               text NOT NULL DEFAULT 'full' CHECK (kind IN ('full', 'incremental')),
    population_run_id  bigint,
    state              text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'running', 'done', 'failed', 'skipped')),
    reason             text,
    definition         text,
    definition_status  text CHECK (definition_status IN ('approved', 'comment', 'proposed')),
    definition_version int,
    definition_hash    text,
    categories         text[],
    proposal_id        bigint,
    rows               bigint,
    null_rows          bigint,
    distinct_values    bigint,
    sampled            boolean,
    sample_rows        bigint,
    conform_rows       numeric,
    violate_rows       numeric,
    unsure_rows        numeric,
    unjudged_rows      numeric,
    conform_pct        numeric,
    violate_pct        numeric,
    unknown_pct        numeric,
    violate_ci_low     numeric,
    violate_ci_high    numeric,
    by_category        jsonb,
    model              text,
    judged_values      int,
    cost_usd           numeric,
    error              text,
    lease_token        uuid,
    lease_until        timestamptz,
    worker             text,
    created_by         text NOT NULL DEFAULT session_user,
    created_at         timestamptz NOT NULL DEFAULT now(),
    started_at         timestamptz,
    finished_at        timestamptz
);
COMMENT ON TABLE mod.check_runs IS 'Conformance check runs; full runs recount the column, incremental runs judge values that arrived in watch mode';
CREATE INDEX check_runs_claim_idx ON mod.check_runs (created_at) WHERE state IN ('queued', 'running');
CREATE INDEX check_runs_column_idx ON mod.check_runs (column_name, finished_at DESC);

CREATE TABLE mod.value_judgments (
    column_name     text NOT NULL REFERENCES mod.checks ON DELETE CASCADE,
    normalized      text NOT NULL,
    context_hash    text NOT NULL DEFAULT '',
    context         jsonb,
    raw_value       text NOT NULL,
    occurrences     bigint NOT NULL DEFAULT 0,
    last_run_id     bigint,
    verdict         text CHECK (verdict IN ('conforms', 'violates', 'unsure')),
    category        text,
    rationale       text,
    method          text CHECK (method IN ('model', 'reference', 'manual')),
    model_verdict   text CHECK (model_verdict IN ('conforms', 'violates', 'unsure')),
    definition_hash text,
    call_id         bigint,
    judged_at       timestamptz,
    judged_by       text,
    PRIMARY KEY (column_name, normalized, context_hash)
);
COMMENT ON TABLE mod.value_judgments IS 'One verdict per distinct normalized value (and context) of a checked column; NULL verdict = not judged yet';
COMMENT ON COLUMN mod.value_judgments.occurrences IS 'Rows with this value in the population of the last full run (a sample when sampled), plus rows seen since in watch mode';
COMMENT ON COLUMN mod.value_judgments.model_verdict IS 'What the model said, kept when a reviewer overrides it (for audited precision)';
COMMENT ON COLUMN mod.value_judgments.definition_hash IS 'Definition and categories the verdict was made against; a model verdict of another definition is stale';

CREATE TABLE mod.conformance_history (
    run_id            bigint PRIMARY KEY REFERENCES mod.check_runs ON DELETE CASCADE,
    column_name       text NOT NULL,
    checked_at        timestamptz NOT NULL DEFAULT now(),
    rows              bigint,
    conform_pct       numeric,
    violate_pct       numeric,
    unknown_pct       numeric,
    distinct_values   bigint,
    definition_hash   text,
    audited_precision numeric
);
CREATE INDEX conformance_history_column_idx ON mod.conformance_history (column_name, checked_at);

CREATE OR REPLACE VIEW mod.call_references AS
SELECT call_id FROM mod.work WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.crosswalks WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.resolution_queue WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.value_judgments WHERE call_id IS NOT NULL;

-- The key a value is judged under: normalized text, or the trimmed raw text
-- for values that normalize to nothing (punctuation-only placeholders).
CREATE FUNCTION mod._value_key(raw text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT coalesce(mod.normalize_value(raw), btrim(raw));
$$;

CREATE FUNCTION mod._context_hash(context jsonb) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE WHEN context IS NULL OR context = '{}'::jsonb THEN '' ELSE md5(context::text) END;
$$;

-- ----------------------------------------------------------------------------
-- Which columns to check
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.check_candidates(schema_name text)
RETURNS TABLE (column_name text, data_type text, policy text, distinct_estimate numeric, included boolean, reason text)
LANGUAGE sql STABLE AS $$
    WITH cols AS (
        SELECT n.nspname::text AS sch, c.relname::text AS tbl, a.attname::text AS col, c.oid AS rel, a.attnum,
               format_type(a.atttypid, a.atttypmod) AS typ, t.typtype, t.typcategory,
               mod.policy_level(n.nspname, c.relname, a.attname) AS level,
               s.n_distinct, s.avg_width, c.reltuples
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
          JOIN pg_type t ON t.oid = a.atttypid
          LEFT JOIN pg_stats s ON s.schemaname = n.nspname AND s.tablename = c.relname AND s.attname = a.attname
         WHERE n.nspname = check_candidates.schema_name AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
           AND NOT c.relispartition
    )
    SELECT sch || '.' || tbl || '.' || col, typ, level,
           CASE WHEN n_distinct >= 0 THEN n_distinct WHEN n_distinct < 0 THEN round(-n_distinct * greatest(reltuples, 0)) END,
           r.reason IS NULL, coalesce(r.reason, 'text values judged against the column definition')
      FROM cols
      CROSS JOIN LATERAL (SELECT CASE
          WHEN level = 'deny' THEN 'policy deny: hidden'
          WHEN typtype <> 'e' AND typcategory <> 'S' THEN 'not text (' || typ || ')'
          WHEN EXISTS (SELECT FROM pg_index ix WHERE ix.indrelid = cols.rel AND ix.indisunique AND ix.indnkeyatts = 1
                          AND ix.indkey[0] = cols.attnum) THEN 'identifier (unique)'
          WHEN col ~* '(^id$|_id$|^uuid$|_uuid$|_key$|^key$|_hash$|^hash$|_token$)' THEN 'identifier (by name)'
          WHEN n_distinct = -1 THEN 'identifier (every value distinct)'
          WHEN avg_width > 80 OR col ~* '(description|comment|notes?|body|text|message|summary|remarks?|address)' THEN 'free text'
          WHEN col ~* '(email|phone|url|website|uri)' THEN 'contact or link (check formats with rules instead)'
          WHEN level <> 'allow' THEN 'policy metadata: values are not shared (allow with mod.set_policy)'
          END AS reason) r
     ORDER BY 1;
$$;

-- ----------------------------------------------------------------------------
-- Queueing checks
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._check_capture() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    vals jsonb;
BEGIN
    EXECUTE format('SELECT jsonb_agg(jsonb_build_array(k, raw, ctx, n)) FROM (
                       SELECT mod._value_key(v) AS k, min(v) AS raw, ctx,
                              CASE WHEN %L = ''INSERT'' THEN count(*) ELSE 0 END AS n
                         FROM (SELECT (%s)::text AS v, %s AS ctx FROM modelcall_rows) s
                        WHERE v IS NOT NULL GROUP BY 1, 3) g', TG_OP, TG_ARGV[1], TG_ARGV[2])
       INTO vals;
    IF vals IS NOT NULL THEN
        PERFORM mod._check_enqueue(TG_ARGV[0], vals);
    END IF;
    RETURN NULL;
END $$;

-- vals: [[key, raw, context, count], ...]. Called only from the capture trigger.
CREATE FUNCTION mod._check_enqueue(column_name text, vals jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    population bigint;
    fresh      bigint;
BEGIN
    IF pg_trigger_depth() = 0 THEN
        RAISE EXCEPTION 'mod._check_enqueue is called only by modelcall triggers';
    END IF;
    SELECT r.id INTO population FROM mod.check_runs r
     WHERE r.column_name = _check_enqueue.column_name AND r.kind = 'full' AND r.state = 'done'
     ORDER BY r.finished_at DESC LIMIT 1;
    IF population IS NULL THEN
        RETURN;  -- the first full run counts everything
    END IF;
    WITH ins AS (
        INSERT INTO mod.value_judgments AS v (column_name, normalized, context_hash, context, raw_value, occurrences, last_run_id)
        SELECT _check_enqueue.column_name, x ->> 0, mod._context_hash(x -> 2), nullif(x -> 2, '{}'::jsonb), x ->> 1,
               (x ->> 3)::bigint, population
          FROM jsonb_array_elements(vals) x
         WHERE x ->> 0 IS NOT NULL
        ON CONFLICT ON CONSTRAINT value_judgments_pkey DO UPDATE
           SET occurrences = CASE WHEN v.last_run_id = population THEN v.occurrences ELSE 0 END + EXCLUDED.occurrences,
               last_run_id = population
        RETURNING v.verdict IS NULL AS pending)
    SELECT count(*) FILTER (WHERE pending) INTO fresh FROM ins;
    IF fresh > 0 AND NOT EXISTS (SELECT FROM mod.check_runs r WHERE r.column_name = _check_enqueue.column_name
                                    AND r.state IN ('queued', 'running')) THEN
        INSERT INTO mod.check_runs (column_name, kind, population_run_id)
        VALUES (_check_enqueue.column_name, 'incremental', population);
        PERFORM pg_notify('modelcall_check', _check_enqueue.column_name);
    END IF;
END $$;

-- Queues a conformance check of one column. Returns the run id.
CREATE FUNCTION mod.check_column(
    column_name  text,
    reference    text    DEFAULT NULL,
    context      text[]  DEFAULT NULL,
    watch        boolean DEFAULT NULL,
    model        text    DEFAULT NULL,
    max_distinct int     DEFAULT NULL,
    sample_rows  int     DEFAULT NULL
) RETURNS bigint
LANGUAGE plpgsql AS $$
#variable_conflict use_variable
DECLARE
    col   text := mod._column_name(column_name);
    parts text[] := parse_ident(col);
    rel   regclass := to_regclass(format('%I.%I', parts[1], parts[2]));
    c     text;
    cfg   mod.checks;
    rid   bigint;
    level text;
BEGIN
    FOREACH c IN ARRAY coalesce(context, '{}') LOOP
        IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = c AND a.attnum > 0 AND NOT a.attisdropped) THEN
            RAISE EXCEPTION 'mod.check_column: % has no column %', rel, c;
        END IF;
    END LOOP;
    IF reference IS NOT NULL AND NOT EXISTS (SELECT FROM mod.domains d WHERE d.name = reference) THEN
        RAISE EXCEPTION 'mod.check_column: unknown domain %', reference;
    END IF;
    IF model IS NOT NULL AND NOT EXISTS (SELECT FROM mod.models m WHERE m.name = model) THEN
        RAISE EXCEPTION 'mod.check_column: unknown model profile %', model;
    END IF;

    INSERT INTO mod.checks AS x (column_name, rel, attname, reference, context_columns, watch, max_distinct, sample_rows, model)
    VALUES (col, rel, parts[3], reference, coalesce(context, '{}'), coalesce(watch, false), coalesce(max_distinct, 2000),
            coalesce(sample_rows, 5000), model)
    ON CONFLICT ON CONSTRAINT checks_pkey DO UPDATE
       SET reference = coalesce(check_column.reference, x.reference),
           context_columns = coalesce(check_column.context, x.context_columns),
           watch = coalesce(check_column.watch, x.watch),
           max_distinct = coalesce(check_column.max_distinct, x.max_distinct),
           sample_rows = coalesce(check_column.sample_rows, x.sample_rows),
           model = coalesce(check_column.model, x.model)
    RETURNING * INTO cfg;

    -- Watch mode: triggers record new distinct values as they arrive.
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', 'modelcall_check_' || md5(col), rel);
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', 'modelcall_check_' || md5(col) || '_u', rel);
    IF cfg.watch THEN
        EXECUTE format('CREATE TRIGGER %I AFTER INSERT ON %s REFERENCING NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._check_capture(%L, %L, %L)',
                       'modelcall_check_' || md5(col), rel, col, quote_ident(cfg.attname),
                       CASE WHEN cardinality(cfg.context_columns) = 0 THEN '''{}''::jsonb'
                            ELSE 'jsonb_build_object(' || (SELECT string_agg(format('%L, (%I)::text', x, x), ', ')
                                                             FROM unnest(cfg.context_columns) x) || ')' END);
        EXECUTE format('CREATE TRIGGER %I AFTER UPDATE ON %s REFERENCING NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._check_capture(%L, %L, %L)',
                       'modelcall_check_' || md5(col) || '_u', rel, col, quote_ident(cfg.attname),
                       CASE WHEN cardinality(cfg.context_columns) = 0 THEN '''{}''::jsonb'
                            ELSE 'jsonb_build_object(' || (SELECT string_agg(format('%L, (%I)::text', x, x), ', ')
                                                             FROM unnest(cfg.context_columns) x) || ')' END);
    END IF;

    level := mod.policy_level(parts[1], parts[2], parts[3]);
    IF level <> 'allow' THEN
        RAISE NOTICE 'column % is at policy %: its values are not shared, so the check will be skipped', col, level
            USING HINT = format('To check it: SELECT mod.set_policy(%L, ''allow'');', col);
    END IF;

    SELECT r.id INTO rid FROM mod.check_runs r WHERE r.column_name = col AND r.kind = 'full' AND r.state = 'queued';
    IF rid IS NULL THEN
        INSERT INTO mod.check_runs (column_name, kind) VALUES (col, 'full') RETURNING id INTO rid;
        UPDATE mod.check_runs SET population_run_id = rid WHERE id = rid;
    END IF;
    PERFORM pg_notify('modelcall_check', col);
    RETURN rid;
END $$;

-- Queues checks of every candidate column of a schema (mod.check_candidates).
CREATE FUNCTION mod.check_schema(schema_name text, model text DEFAULT NULL, watch boolean DEFAULT NULL)
RETURNS TABLE (column_name text, run_id bigint, included boolean, reason text)
LANGUAGE plpgsql AS $$
DECLARE
    c record;
BEGIN
    FOR c IN SELECT * FROM mod.check_candidates(schema_name) LOOP
        column_name := c.column_name;
        included := c.included;
        reason := c.reason;
        run_id := CASE WHEN c.included THEN mod.check_column(c.column_name, watch => watch, model => model) END;
        RETURN NEXT;
    END LOOP;
END $$;

-- A new definition (or category list) makes the column's verdicts stale: check again.
CREATE FUNCTION mod._semantics_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    col text := NEW.schema_name || '.' || NEW.table_name || '.' || NEW.column_name;
BEGIN
    IF NEW.column_name IS NOT NULL AND EXISTS (SELECT FROM mod.checks c WHERE c.column_name = col)
       AND NOT EXISTS (SELECT FROM mod.check_runs r WHERE r.column_name = col AND r.state = 'queued' AND r.kind = 'full') THEN
        WITH r AS (INSERT INTO mod.check_runs (column_name, kind) VALUES (col, 'full') RETURNING id)
        UPDATE mod.check_runs x SET population_run_id = r.id FROM r WHERE x.id = r.id;
        PERFORM pg_notify('modelcall_check', col);
    END IF;
    RETURN NULL;
END $$;

CREATE TRIGGER semantics_changed AFTER INSERT OR UPDATE OF version ON mod.semantics
    FOR EACH ROW WHEN (NEW.column_name IS NOT NULL) EXECUTE FUNCTION mod._semantics_changed();

-- ----------------------------------------------------------------------------
-- Engine side
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.claim_check_run(lease interval, worker_name text) RETURNS SETOF mod.check_runs
LANGUAGE sql AS $$
    UPDATE mod.check_runs r
       SET state = 'running', lease_token = gen_random_uuid(), lease_until = now() + lease, worker = worker_name,
           started_at = coalesce(r.started_at, now())
     WHERE r.id = (SELECT id FROM mod.check_runs
                    WHERE state = 'queued' OR (state = 'running' AND lease_until < now())
                    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED)
    RETURNING r.*;
$$;

CREATE FUNCTION mod._check_lease(run_id bigint, token uuid) RETURNS mod.check_runs
LANGUAGE plpgsql AS $$
DECLARE
    r mod.check_runs;
BEGIN
    UPDATE mod.check_runs x SET lease_until = now() + interval '10 minutes'
     WHERE x.id = run_id AND x.lease_token = token AND x.state = 'running'
    RETURNING x.* INTO r;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'check run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    RETURN r;
END $$;

-- Records the definition a run uses (before judging).
CREATE FUNCTION mod._check_start(run_id bigint, token uuid, info jsonb) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM mod._check_lease(run_id, token);
    UPDATE mod.check_runs r
       SET definition = info ->> 'definition', definition_status = info ->> 'definition_status',
           definition_version = (info ->> 'definition_version')::int, definition_hash = info ->> 'definition_hash',
           categories = ARRAY(SELECT jsonb_array_elements_text(coalesce(info -> 'categories', '[]'))),
           proposal_id = (info ->> 'proposal_id')::bigint, model = info ->> 'model',
           rows = coalesce((info ->> 'rows')::bigint, r.rows), null_rows = coalesce((info ->> 'null_rows')::bigint, r.null_rows),
           sampled = coalesce((info ->> 'sampled')::boolean, r.sampled),
           sample_rows = coalesce((info ->> 'sample_rows')::bigint, r.sample_rows)
     WHERE r.id = run_id;
END $$;

-- items: [{normalized, context_hash, context, raw_value, occurrences, verdict, category, rationale, method,
--          call_id, definition_hash, count_only}]
CREATE FUNCTION mod._check_record(run_id bigint, token uuid, items jsonb) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    r mod.check_runs := mod._check_lease(run_id, token);
BEGIN
    INSERT INTO mod.value_judgments AS v (column_name, normalized, context_hash, context, raw_value, occurrences,
                                          last_run_id, verdict, category, rationale, method, model_verdict,
                                          definition_hash, call_id, judged_at, judged_by)
    SELECT r.column_name, x ->> 'normalized', coalesce(x ->> 'context_hash', ''), nullif(x -> 'context', 'null'::jsonb),
           x ->> 'raw_value', coalesce((x ->> 'occurrences')::bigint, 0), r.population_run_id,
           x ->> 'verdict', x ->> 'category', x ->> 'rationale', x ->> 'method',
           CASE WHEN x ->> 'method' = 'model' THEN x ->> 'verdict' END,
           x ->> 'definition_hash', (x ->> 'call_id')::bigint,
           CASE WHEN x ->> 'verdict' IS NOT NULL THEN now() END,
           CASE WHEN x ->> 'verdict' IS NOT NULL THEN 'engine' END
      FROM jsonb_array_elements(items) x
    ON CONFLICT ON CONSTRAINT value_judgments_pkey DO UPDATE SET
        occurrences   = EXCLUDED.occurrences,
        last_run_id   = EXCLUDED.last_run_id,
        raw_value     = EXCLUDED.raw_value,
        verdict       = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.verdict ELSE EXCLUDED.verdict END,
        category      = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.category ELSE EXCLUDED.category END,
        rationale     = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.rationale ELSE EXCLUDED.rationale END,
        method        = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.method ELSE EXCLUDED.method END,
        model_verdict = CASE WHEN EXCLUDED.method = 'model' THEN EXCLUDED.verdict ELSE v.model_verdict END,
        definition_hash = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.definition_hash
                               ELSE EXCLUDED.definition_hash END,
        call_id       = CASE WHEN EXCLUDED.verdict IS NULL THEN v.call_id ELSE EXCLUDED.call_id END,
        judged_at     = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.judged_at ELSE now() END,
        judged_by     = CASE WHEN v.method = 'manual' OR EXCLUDED.verdict IS NULL THEN v.judged_by ELSE 'engine' END;
END $$;

-- Live metrics of a column from its stored verdicts (the population of its latest full run).
CREATE FUNCTION mod._conformance_stats(column_name text, population bigint, definition_hash text) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    WITH j AS (
        SELECT v.*, (v.verdict IS NOT NULL AND (v.method <> 'model' OR v.definition_hash = _conformance_stats.definition_hash)) AS fresh
          FROM mod.value_judgments v
         WHERE v.column_name = _conformance_stats.column_name AND v.last_run_id = population AND v.occurrences > 0
    )
    SELECT jsonb_build_object(
        'total', coalesce(sum(occurrences), 0),
        'distinct', count(*),
        'conform', coalesce(sum(occurrences) FILTER (WHERE fresh AND verdict = 'conforms'), 0),
        'violate', coalesce(sum(occurrences) FILTER (WHERE fresh AND verdict = 'violates'), 0),
        'unsure', coalesce(sum(occurrences) FILTER (WHERE fresh AND verdict = 'unsure'), 0),
        'unjudged', coalesce(sum(occurrences) FILTER (WHERE NOT fresh), 0),
        'by_category', coalesce((SELECT jsonb_object_agg(cat, n) FROM (
                          SELECT coalesce(category, 'uncategorized') AS cat, sum(occurrences) AS n
                            FROM j WHERE fresh AND verdict = 'violates' GROUP BY 1) c), '{}'))
      FROM j;
$$;

-- Wilson score interval for a proportion (95%).
CREATE FUNCTION mod._wilson(successes numeric, n numeric, OUT low numeric, OUT high numeric)
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN n > 0 THEN greatest(0, (p + z*z/(2*n) - z * sqrt(p*(1-p)/n + z*z/(4*n*n))) / (1 + z*z/n)) END,
           CASE WHEN n > 0 THEN least(1, (p + z*z/(2*n) + z * sqrt(p*(1-p)/n + z*z/(4*n*n))) / (1 + z*z/n)) END
      FROM (SELECT successes / nullif(n, 0) AS p, 1.96::numeric AS z) s;
$$;

-- Audited precision of the model's "violates" verdicts on a column, from
-- reviewer labels (examples of kind column).
CREATE FUNCTION mod._audited(column_name text, OUT audited bigint, OUT flagged bigint, OUT violate_precision numeric,
                             OUT agreement numeric)
LANGUAGE sql STABLE AS $$
    SELECT count(*),
           count(*) FILTER (WHERE v.model_verdict = 'violates'),
           (count(*) FILTER (WHERE v.model_verdict = 'violates' AND e.expected ->> 'verdict' = 'violates'))::numeric
               / nullif(count(*) FILTER (WHERE v.model_verdict = 'violates'), 0),
           (count(*) FILTER (WHERE v.model_verdict = e.expected ->> 'verdict'))::numeric / nullif(count(*), 0)
      FROM mod.examples e
      JOIN mod.value_judgments v ON v.column_name = _audited.column_name
           AND v.normalized = mod._value_key(e.input ->> 'value')
           AND v.context_hash = mod._context_hash(e.input -> 'context')
     WHERE e.kind = 'column' AND e.subject = _audited.column_name AND v.model_verdict IS NOT NULL;
$$;

CREATE FUNCTION mod._check_finish(run_id bigint, token uuid, info jsonb DEFAULT '{}') RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    r     mod.check_runs := mod._check_lease(run_id, token);
    pop   mod.check_runs;
    st    jsonb;
    total numeric;
    ci    record;
    aud   record;
BEGIN
    IF info ->> 'state' IN ('skipped', 'failed') THEN
        UPDATE mod.check_runs x SET state = info ->> 'state', reason = info ->> 'reason', error = info ->> 'error',
               finished_at = now(), lease_token = NULL, lease_until = NULL
         WHERE x.id = run_id;
        RETURN;
    END IF;
    SELECT * INTO pop FROM mod.check_runs x WHERE x.id = r.population_run_id;
    st := mod._conformance_stats(r.column_name, r.population_run_id, r.definition_hash);
    total := nullif((st ->> 'total')::numeric, 0);
    -- With a sample, the shares are estimated from sampled rows; report a 95% interval.
    ci := mod._wilson((st ->> 'violate')::numeric, (st ->> 'total')::numeric);
    aud := mod._audited(r.column_name);
    UPDATE mod.check_runs x
       SET state = 'done', finished_at = now(), lease_token = NULL, lease_until = NULL,
           rows = coalesce(x.rows, pop.rows), null_rows = coalesce(x.null_rows, pop.null_rows),
           sampled = coalesce(x.sampled, pop.sampled), sample_rows = coalesce(x.sample_rows, pop.sample_rows),
           distinct_values = (st ->> 'distinct')::bigint,
           conform_rows = (st ->> 'conform')::numeric, violate_rows = (st ->> 'violate')::numeric,
           unsure_rows = (st ->> 'unsure')::numeric, unjudged_rows = (st ->> 'unjudged')::numeric,
           conform_pct = round(100 * (st ->> 'conform')::numeric / total, 2),
           violate_pct = round(100 * (st ->> 'violate')::numeric / total, 2),
           unknown_pct = round(100 * ((st ->> 'unsure')::numeric + (st ->> 'unjudged')::numeric) / total, 2),
           violate_ci_low = CASE WHEN coalesce(x.sampled, pop.sampled) THEN round(100 * ci.low, 2) END,
           violate_ci_high = CASE WHEN coalesce(x.sampled, pop.sampled) THEN round(100 * ci.high, 2) END,
           by_category = st -> 'by_category',
           judged_values = (info ->> 'judged_values')::int, cost_usd = (info ->> 'cost_usd')::numeric
     WHERE x.id = run_id;
    INSERT INTO mod.conformance_history (run_id, column_name, rows, conform_pct, violate_pct, unknown_pct, distinct_values,
                                         definition_hash, audited_precision)
    SELECT x.id, x.column_name, x.rows, x.conform_pct, x.violate_pct, x.unknown_pct, x.distinct_values, x.definition_hash,
           aud.violate_precision
      FROM mod.check_runs x WHERE x.id = run_id;
END $$;

-- ----------------------------------------------------------------------------
-- Reporting
-- ----------------------------------------------------------------------------
CREATE VIEW mod.conformance AS
WITH latest AS (
    SELECT DISTINCT ON (r.column_name) r.*
      FROM mod.check_runs r
     WHERE r.state IN ('done', 'skipped', 'failed') AND r.kind = 'full'
     ORDER BY r.column_name, r.finished_at DESC
), last_any AS (
    SELECT DISTINCT ON (r.column_name) r.column_name, r.definition_hash, r.finished_at
      FROM mod.check_runs r WHERE r.state = 'done'
     ORDER BY r.column_name, r.finished_at DESC
)
SELECT l.column_name,
       l.rows,
       round(100 * (s.st ->> 'conform')::numeric / nullif((s.st ->> 'total')::numeric, 0), 2) AS conform_pct,
       round(100 * (s.st ->> 'violate')::numeric / nullif((s.st ->> 'total')::numeric, 0), 2) AS violate_pct,
       round(100 * ((s.st ->> 'unsure')::numeric + (s.st ->> 'unjudged')::numeric)
             / nullif((s.st ->> 'total')::numeric, 0), 2) AS unknown_pct,
       (s.st ->> 'distinct')::bigint AS distinct_values,
       round(a.violate_precision, 4) AS audited_precision,
       a.audited AS audited_values,
       CASE WHEN coalesce(a.audited, 0) = 0 THEN 'unverified' ELSE 'audited' END AS verification,
       l.sampled,
       CASE WHEN l.sampled THEN round(100 * w.low, 2) END AS violate_ci_low,
       CASE WHEN l.sampled THEN round(100 * w.high, 2) END AS violate_ci_high,
       s.st -> 'by_category' AS by_category,
       l.definition_status,
       CASE WHEN l.state <> 'done' THEN l.state
            WHEN EXISTS (SELECT FROM mod.check_runs q WHERE q.column_name = l.column_name AND q.state IN ('queued', 'running'))
            THEN 'checking' ELSE 'checked' END AS state,
       coalesce(l.reason, l.error) AS reason,
       coalesce(la.finished_at, l.finished_at) AS checked_at
  FROM latest l
  LEFT JOIN last_any la ON la.column_name = l.column_name
  CROSS JOIN LATERAL (SELECT mod._conformance_stats(l.column_name, l.id, coalesce(la.definition_hash, l.definition_hash)) AS st) s
  CROSS JOIN LATERAL mod._audited(l.column_name) a
  CROSS JOIN LATERAL mod._wilson((s.st ->> 'violate')::numeric, (s.st ->> 'total')::numeric) w;
COMMENT ON VIEW mod.conformance IS 'Share of rows whose value belongs to what the column is defined to hold; unverified until audited';

CREATE FUNCTION mod.violations(column_name text)
RETURNS TABLE (value text, rows bigint, category text, rationale text, method text, context jsonb)
LANGUAGE sql STABLE AS $$
    WITH latest AS (
        SELECT r.id, (SELECT x.definition_hash FROM mod.check_runs x WHERE x.column_name = r.column_name AND x.state = 'done'
                       ORDER BY x.finished_at DESC LIMIT 1) AS definition_hash
          FROM mod.check_runs r
         WHERE r.column_name = mod._column_name(violations.column_name) AND r.kind = 'full' AND r.state = 'done'
         ORDER BY r.finished_at DESC LIMIT 1)
    SELECT v.raw_value, v.occurrences, v.category, v.rationale, v.method, v.context
      FROM mod.value_judgments v, latest l
     WHERE v.column_name = mod._column_name(violations.column_name) AND v.last_run_id = l.id
       AND v.verdict = 'violates' AND (v.method <> 'model' OR v.definition_hash = l.definition_hash)
     ORDER BY v.occurrences DESC, v.raw_value;
$$;

CREATE VIEW mod.conformance_trend AS
SELECT h.column_name, h.checked_at, h.rows, h.conform_pct, h.violate_pct, h.unknown_pct, h.distinct_values,
       h.audited_precision,
       h.violate_pct - lag(h.violate_pct) OVER (PARTITION BY h.column_name ORDER BY h.checked_at) AS violate_change
  FROM mod.conformance_history h;

-- A reviewer's verdict on one value. Overrides the model and is stored as an
-- evaluation example (subject column:<schema.table.column>).
CREATE FUNCTION mod.judge_value(column_name text, value text, verdict text, category text DEFAULT NULL,
                                context jsonb DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_variable
DECLARE
    col  text := mod._column_name(column_name);
    k    text := mod._value_key(value);
    h    text := mod._context_hash(context);
    pop  bigint;
    had  text;
BEGIN
    IF verdict NOT IN ('conforms', 'violates', 'unsure') THEN
        RAISE EXCEPTION 'mod.judge_value: verdict must be conforms, violates or unsure';
    END IF;
    IF NOT EXISTS (SELECT FROM mod.checks c WHERE c.column_name = col) THEN
        RAISE EXCEPTION 'mod.judge_value: % has no check yet; run mod.check_column first', col;
    END IF;
    SELECT r.id INTO pop FROM mod.check_runs r WHERE r.column_name = col AND r.kind = 'full' AND r.state = 'done'
     ORDER BY r.finished_at DESC LIMIT 1;
    SELECT v.model_verdict INTO had FROM mod.value_judgments v
     WHERE v.column_name = col AND v.normalized = k AND v.context_hash = h;
    INSERT INTO mod.value_judgments AS v (column_name, normalized, context_hash, context, raw_value, occurrences,
                                          last_run_id, verdict, category, rationale, method, judged_at, judged_by)
    VALUES (col, k, h, nullif(context, '{}'::jsonb), value, 0, pop, verdict, category, 'judged by ' || session_user,
            'manual', now(), session_user)
    ON CONFLICT ON CONSTRAINT value_judgments_pkey DO UPDATE
       SET verdict = EXCLUDED.verdict, category = EXCLUDED.category, rationale = EXCLUDED.rationale,
           method = 'manual', judged_at = now(), judged_by = session_user;
    -- Without a context, the verdict holds for the value in every context it appears in.
    IF h = '' THEN
        UPDATE mod.value_judgments v
           SET model_verdict = coalesce(v.model_verdict, CASE WHEN v.method = 'model' THEN v.verdict END),
               verdict = judge_value.verdict, category = judge_value.category,
               rationale = 'judged by ' || session_user, method = 'manual', judged_at = now(), judged_by = session_user
         WHERE v.column_name = col AND v.normalized = k AND v.context_hash <> '';
    END IF;
    PERFORM mod._add_example('column', col, jsonb_strip_nulls(jsonb_build_object('value', value, 'context', context)),
                             jsonb_build_object('verdict', verdict, 'category', category),
                             CASE WHEN had IS NOT NULL THEN 'audit' ELSE 'manual' END);
END $$;

-- A sample of the model's verdicts for a person to label with mod.judge_value,
-- stratified by verdict (about a third each), skipping values already labelled.
CREATE FUNCTION mod.audit_sample(column_name text, n int DEFAULT 30)
RETURNS TABLE (value text, context jsonb, verdict text, category text, rationale text, rows bigint)
LANGUAGE sql VOLATILE AS $$
    WITH col AS (SELECT mod._column_name(audit_sample.column_name) AS name),
    pool AS (
        SELECT v.*, row_number() OVER (PARTITION BY v.verdict ORDER BY random()) AS rk
          FROM mod.value_judgments v, col
         WHERE v.column_name = col.name AND v.method = 'model' AND v.verdict IS NOT NULL
           AND NOT EXISTS (SELECT FROM mod.examples e WHERE e.kind = 'column' AND e.subject = col.name
                              AND mod._value_key(e.input ->> 'value') = v.normalized
                              AND mod._context_hash(e.input -> 'context') = v.context_hash)
    )
    SELECT p.raw_value, p.context, p.verdict, p.category, p.rationale, p.occurrences
      FROM pool p
     WHERE p.rk <= ceil(audit_sample.n / 3.0)
     ORDER BY p.verdict, p.rk
     LIMIT audit_sample.n;
$$;

-- ----------------------------------------------------------------------------
-- Rules (mod.rules from quality_rule proposals)
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.check_rules(schema_name text DEFAULT NULL)
RETURNS TABLE (rule text, object text, rule_type text, severity text, passed boolean, failing_rows bigint,
               total_rows bigint, detail text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    r    mod.rules;
    rel  text;
    col  text;
    conf record;
BEGIN
    FOR r IN SELECT * FROM mod.rules x WHERE check_rules.schema_name IS NULL OR x.schema_name = check_rules.schema_name
              ORDER BY x.name LOOP
        rel := format('%I.%I', r.schema_name, r.table_name);
        col := quote_ident(r.column_name);
        rule := r.name;
        object := r.schema_name || '.' || r.table_name || '.' || r.column_name;
        rule_type := r.rule;
        severity := r.severity;
        detail := NULL;
        BEGIN
            CASE r.rule
            WHEN 'not_null' THEN
                EXECUTE format('SELECT count(*) FILTER (WHERE %s IS NULL), count(*) FROM %s', col, rel)
                   INTO failing_rows, total_rows;
                passed := failing_rows = 0;
            WHEN 'unique' THEN
                EXECUTE format('SELECT coalesce(sum(n) FILTER (WHERE n > 1), 0), coalesce(sum(n), 0)
                                  FROM (SELECT count(*) AS n FROM %s WHERE %s IS NOT NULL GROUP BY %s) g', rel, col, col)
                   INTO failing_rows, total_rows;
                passed := failing_rows = 0;
            WHEN 'accepted_values' THEN
                EXECUTE format('SELECT count(*) FILTER (WHERE %s IS NOT NULL AND NOT (%s)::text = ANY ($1)), count(*) FROM %s',
                               col, col, rel)
                   INTO failing_rows, total_rows
                  USING ARRAY(SELECT jsonb_array_elements_text(r.params -> 'values'));
                passed := failing_rows = 0;
            WHEN 'range' THEN
                EXECUTE format('SELECT count(*) FILTER (WHERE %s), count(*) FROM %s',
                               concat_ws(' OR ',
                                   CASE WHEN r.params ? 'min' THEN format('%s < %L', col, r.params ->> 'min') END,
                                   CASE WHEN r.params ? 'max' THEN format('%s > %L', col, r.params ->> 'max') END), rel)
                   INTO failing_rows, total_rows;
                passed := failing_rows = 0;
            WHEN 'conformance' THEN
                SELECT * INTO conf FROM mod.conformance c WHERE c.column_name = object;
                IF conf.column_name IS NULL OR conf.conform_pct IS NULL THEN
                    failing_rows := NULL;
                    total_rows := NULL;
                    detail := 'not checked yet: run mod.check_column';
                    passed := false;
                ELSE
                    total_rows := conf.rows;
                    failing_rows := round(conf.violate_pct / 100 * conf.rows);
                    detail := format('%s%% conform (threshold %s%%), %s', conf.conform_pct,
                                     round((r.params ->> 'threshold')::numeric * 100, 2), conf.verification);
                    passed := conf.conform_pct / 100 >= (r.params ->> 'threshold')::numeric;
                END IF;
            END CASE;
        EXCEPTION WHEN OTHERS THEN
            passed := false;
            failing_rows := NULL;
            total_rows := NULL;
            detail := 'error: ' || SQLERRM;
        END;
        INSERT INTO mod.rule_results (rule, passed, failing_rows, total_rows, detail)
        VALUES (r.name, passed, failing_rows, total_rows, detail);
        RETURN NEXT;
    END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint),
                          mod._check_capture(), mod._check_enqueue(text, jsonb), mod._value_key(text),
                          mod._context_hash(jsonb) TO PUBLIC;

GRANT SELECT ON mod.checks, mod.check_runs, mod.value_judgments, mod.conformance_history, mod.conformance,
                mod.conformance_trend TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.check_candidates(text), mod.violations(text), mod.audit_sample(text, int),
                          mod._conformance_stats(text, bigint, text), mod._wilson(numeric, numeric), mod._audited(text),
                          mod.check_rules(text)
TO modelcall_user;
GRANT INSERT ON mod.rule_results TO modelcall_user;

GRANT INSERT, UPDATE, DELETE ON mod.checks TO modelcall_admin;
GRANT INSERT, UPDATE ON mod.check_runs TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.check_column(text, text, text[], boolean, text, int, int),
                          mod.check_schema(text, text, boolean)
TO modelcall_admin;

GRANT EXECUTE ON FUNCTION mod.judge_value(text, text, text, text, jsonb) TO modelcall_reviewer;

GRANT SELECT ON mod.checks, mod.domains TO modelcall_engine;
GRANT SELECT, UPDATE ON mod.check_runs TO modelcall_engine;
GRANT SELECT, INSERT, UPDATE ON mod.value_judgments, mod.conformance_history TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.claim_check_run(interval, text), mod._check_lease(bigint, uuid),
                          mod._check_start(bigint, uuid, jsonb), mod._check_record(bigint, uuid, jsonb),
                          mod._check_finish(bigint, uuid, jsonb), mod._conformance_stats(text, bigint, text),
                          mod._wilson(numeric, numeric), mod._audited(text), mod.lookup(text, text, text),
                          mod._exact_match(mod.domains, text), mod._domain_terms(mod.domains)
TO modelcall_engine;
-- The checker reads values as modelcall_agent (policy grants), normalizing them on the way.
GRANT EXECUTE ON FUNCTION mod._value_key(text), mod._context_hash(jsonb), mod.policy_level(text, text, text)
TO modelcall_agent;

INSERT INTO mod.migrations (id) VALUES ('0010_conformance');
