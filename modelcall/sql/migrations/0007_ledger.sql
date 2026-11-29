-- ============================================================================
-- modelcall 0.4 ledger and throughput (design-v1 sections 3 and 9).
--
-- * mod.calls becomes partitioned by month (mod.maintain_calls adds
--   partitions; mod.purge_calls drops old ones but keeps every call a current
--   result points at), and records cost, cache tokens, packing, batch and
--   escalation per call.
-- * Task options: few_shot, pack (several inputs per call), escalate_to
--   (model cascade). Attachments gain mode 'batch' (provider batch APIs) and
--   reprocess_on_change.
-- * mod.attach refuses input expressions that read a column at policy deny,
--   accepts partitioned tables, and captures TRUNCATE.
-- * mod.estimate reports packing, batch prices, escalation and which columns
--   leave the database for which provider. mod.usage includes agent spend.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Partitioned calls ledger
-- ----------------------------------------------------------------------------
DROP VIEW mod.usage;
ALTER TABLE mod.calls RENAME TO calls_m1;
ALTER INDEX mod.calls_pkey RENAME TO calls_m1_pkey;
ALTER INDEX mod.calls_cache_idx RENAME TO calls_m1_cache_idx;
ALTER INDEX mod.calls_created_idx RENAME TO calls_m1_created_idx;

CREATE SEQUENCE mod.call_ids;

CREATE TABLE mod.calls (
    id                 bigint NOT NULL DEFAULT nextval('mod.call_ids'),
    created_at         timestamptz NOT NULL DEFAULT now(),
    fingerprint        text NOT NULL,
    task               text,
    task_version       int,
    model              text NOT NULL,
    model_version      int NOT NULL,
    provider           text NOT NULL,
    provider_model     text NOT NULL,
    reported_model     text,
    status             text NOT NULL CHECK (status IN ('ok', 'abstain', 'invalid', 'refused', 'error')),
    output             jsonb,
    error_code         text,
    error_message      text,
    cached_from        bigint,
    attempts           int NOT NULL DEFAULT 0,
    input_tokens       int,
    output_tokens      int,
    cache_read_tokens  int,
    cache_write_tokens int,
    cost_usd           numeric,
    latency_ms         int,
    input_hash         text NOT NULL,
    input              jsonb,
    request_id         text,
    caller             text,
    source             text,
    escalated_from     bigint,
    pack_id            uuid,
    pack_size          int,
    batch              boolean NOT NULL DEFAULT false,
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
ALTER SEQUENCE mod.call_ids OWNED BY mod.calls.id;
COMMENT ON TABLE mod.calls IS 'One row per AI call, including cache hits (cached_from points at the original call). Partitioned by month';
COMMENT ON COLUMN mod.calls.input_tokens IS 'Uncached input tokens; cache_read_tokens and cache_write_tokens are counted separately';
COMMENT ON COLUMN mod.calls.cost_usd IS 'From params.pricing on the model profile at call time; 0 for cache hits; NULL without prices';
COMMENT ON COLUMN mod.calls.pack_id IS 'Calls that answered several inputs at once share a pack_id; tokens are shared out between them';
COMMENT ON COLUMN mod.calls.escalated_from IS 'The cheaper call whose abstention or invalid output was escalated to this one';

CREATE INDEX calls_cache_idx ON mod.calls (fingerprint, id DESC)
    WHERE status IN ('ok', 'abstain') AND cached_from IS NULL;
CREATE INDEX calls_created_idx ON mod.calls (created_at);
CREATE INDEX calls_task_idx ON mod.calls (task, created_at) WHERE task IS NOT NULL;

CREATE TABLE mod.calls_default PARTITION OF mod.calls DEFAULT;

-- Creates the partition for `month` if missing, moving any of its rows out of
-- the default partition first. SECURITY DEFINER: the engine calls it.
CREATE FUNCTION mod._ensure_call_partition(month date) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    start date := date_trunc('month', month)::date;
    stop  date := (date_trunc('month', month) + interval '1 month')::date;
    part  text := 'calls_' || to_char(start, 'YYYY_MM');
BEGIN
    IF to_regclass('mod.' || part) IS NOT NULL THEN
        RETURN false;
    END IF;
    EXECUTE format('CREATE TABLE mod.%I (LIKE mod.calls INCLUDING DEFAULTS INCLUDING CONSTRAINTS)', part);
    EXECUTE format('WITH m AS (DELETE FROM mod.calls_default WHERE created_at >= %L AND created_at < %L RETURNING *) '
                   'INSERT INTO mod.%I SELECT * FROM m', start, stop, part);
    EXECUTE format('ALTER TABLE mod.calls ATTACH PARTITION mod.%I FOR VALUES FROM (%L) TO (%L)', part, start, stop);
    RETURN true;
END $$;

-- Ensures partitions for this month and the next two. The worker calls it hourly.
CREATE FUNCTION mod.maintain_calls() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    n int := 0;
    m int;
BEGIN
    FOR m IN 0..2 LOOP
        IF mod._ensure_call_partition((date_trunc('month', now()) + make_interval(months => m))::date) THEN
            n := n + 1;
        END IF;
    END LOOP;
    RETURN n;
END $$;

DO $$
DECLARE
    month date;
BEGIN
    FOR month IN SELECT DISTINCT date_trunc('month', created_at)::date FROM mod.calls_m1 LOOP
        PERFORM mod._ensure_call_partition(month);
    END LOOP;
    PERFORM mod.maintain_calls();
END $$;

INSERT INTO mod.calls (id, created_at, fingerprint, task, task_version, model, model_version, provider, provider_model,
                       reported_model, status, output, error_code, error_message, cached_from, attempts, input_tokens,
                       output_tokens, cost_usd, latency_ms, input_hash, input, request_id, caller, source)
SELECT c.id, c.created_at, c.fingerprint, c.task, c.task_version, c.model, c.model_version, c.provider, c.provider_model,
       c.reported_model, c.status, c.output, c.error_code, c.error_message, c.cached_from, c.attempts, c.input_tokens,
       c.output_tokens,
       CASE WHEN c.cached_from IS NOT NULL THEN 0
            ELSE (coalesce(c.input_tokens, 0) * (m.params #>> '{pricing,input_per_mtok}')::numeric
                + coalesce(c.output_tokens, 0) * (m.params #>> '{pricing,output_per_mtok}')::numeric) / 1e6 END,
       c.latency_ms, c.input_hash, c.input, c.request_id, c.caller, c.source
  FROM mod.calls_m1 c LEFT JOIN mod.models m ON m.name = c.model;
SELECT setval('mod.call_ids', coalesce((SELECT max(id) FROM mod.calls_m1), 0) + 1, false);
DROP TABLE mod.calls_m1;

-- Every place a current result points at a call. Later migrations add to it.
CREATE VIEW mod.call_references AS
SELECT call_id FROM mod.work WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.crosswalks WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.resolution_queue WHERE call_id IS NOT NULL;

-- Drops month partitions older than `older_than` and deletes old rows from
-- the others, keeping every call a current result points at (and the call it
-- was served from). Returns the number of calls removed.
CREATE OR REPLACE FUNCTION mod.purge_calls(older_than interval) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    cutoff timestamptz := now() - older_than;
    keep   bigint[];
    part   record;
    upper_bound timestamptz;
    n      bigint := 0;
    m      bigint;
    has_kept boolean;
BEGIN
    SELECT coalesce(array_agg(DISTINCT x), '{}') INTO keep
      FROM (SELECT k.id AS x FROM mod.calls k WHERE k.id IN (SELECT call_id FROM mod.call_references)
            UNION SELECT k.cached_from FROM mod.calls k
             WHERE k.id IN (SELECT call_id FROM mod.call_references) AND k.cached_from IS NOT NULL) s;

    FOR part IN
        SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
         WHERE i.inhparent = 'mod.calls'::regclass ORDER BY c.relname
    LOOP
        IF part.relname ~ '^calls_\d{4}_\d{2}$' THEN
            upper_bound := to_date(substr(part.relname, 7), 'YYYY_MM') + interval '1 month';
            IF upper_bound <= cutoff THEN
                EXECUTE format('SELECT count(*), bool_or(id = ANY ($1)) FROM mod.%I', part.relname)
                   INTO m, has_kept USING keep;
                IF NOT coalesce(has_kept, false) THEN
                    EXECUTE format('DROP TABLE mod.%I', part.relname);
                    n := n + m;
                ELSE
                    EXECUTE format('DELETE FROM mod.%I WHERE NOT id = ANY ($1)', part.relname) USING keep;
                    GET DIAGNOSTICS m = ROW_COUNT;
                    n := n + m;
                END IF;
                CONTINUE;
            END IF;
        END IF;
        EXECUTE format('DELETE FROM mod.%I WHERE created_at < $1 AND NOT id = ANY ($2)', part.relname)
          USING cutoff, keep;
        GET DIAGNOSTICS m = ROW_COUNT;
        n := n + m;
    END LOOP;
    RETURN n;
END $$;

CREATE VIEW mod.usage AS
SELECT day, model, task,
       sum(calls)::bigint AS calls, sum(ok)::bigint AS ok, sum(abstained)::bigint AS abstained,
       sum(failed)::bigint AS failed, sum(cache_hits)::bigint AS cache_hits,
       sum(input_tokens)::bigint AS input_tokens, sum(output_tokens)::bigint AS output_tokens,
       sum(cache_read_tokens)::bigint AS cache_read_tokens, round(sum(cost_usd), 6) AS cost_usd,
       round(avg(avg_latency_ms))::int AS avg_latency_ms
  FROM (
    SELECT date_trunc('day', created_at)::date                AS day,
           model,
           task,
           count(*)                                           AS calls,
           count(*) FILTER (WHERE status = 'ok')              AS ok,
           count(*) FILTER (WHERE status = 'abstain')         AS abstained,
           count(*) FILTER (WHERE status IN ('invalid', 'refused', 'error')) AS failed,
           count(*) FILTER (WHERE cached_from IS NOT NULL)    AS cache_hits,
           coalesce(sum(input_tokens), 0)                     AS input_tokens,
           coalesce(sum(output_tokens), 0)                    AS output_tokens,
           coalesce(sum(cache_read_tokens), 0)                AS cache_read_tokens,
           coalesce(sum(cost_usd), 0)                         AS cost_usd,
           avg(latency_ms) FILTER (WHERE cached_from IS NULL) AS avg_latency_ms
      FROM mod.calls
     GROUP BY 1, 2, 3
    UNION ALL
    SELECT date_trunc('day', coalesce(r.started_at, r.created_at))::date,
           coalesce(r.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'), '(default)'),
           '(agent)',
           sum(r.steps), count(*) FILTER (WHERE r.state = 'done'), 0,
           count(*) FILTER (WHERE r.state = 'failed'), 0,
           sum(r.input_tokens), sum(r.output_tokens), 0, sum(r.cost_usd), NULL
      FROM mod.agent_runs r
     WHERE r.steps > 0
     GROUP BY 1, 2
  ) u
 GROUP BY day, model, task;
COMMENT ON VIEW mod.usage IS 'Calls, tokens and spend per day, model and task; agent runs appear as task (agent)';

-- ----------------------------------------------------------------------------
-- Task options and attachment modes
-- ----------------------------------------------------------------------------
ALTER TABLE mod.task_versions
    ADD COLUMN few_shot    int NOT NULL DEFAULT 0 CHECK (few_shot BETWEEN 0 AND 20),
    ADD COLUMN pack        int NOT NULL DEFAULT 1 CHECK (pack BETWEEN 1 AND 100),
    ADD COLUMN escalate_to text REFERENCES mod.models (name);
COMMENT ON COLUMN mod.task_versions.few_shot IS 'Add this many labelled examples (mod.examples, never held-out ones) most similar to each input';
COMMENT ON COLUMN mod.task_versions.pack IS 'Send up to this many short inputs in one call; each is validated alone, failures are retried singly';
COMMENT ON COLUMN mod.task_versions.escalate_to IS 'Model profile that abstentions and invalid outputs are re-run on (model cascade)';

ALTER TABLE mod.attachments
    ADD COLUMN mode                text NOT NULL DEFAULT 'online' CHECK (mode IN ('online', 'batch')),
    ADD COLUMN reprocess_on_change boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN mod.attachments.mode IS 'online: calls as rows arrive | batch: provider batch APIs, about half price, results within hours';
COMMENT ON COLUMN mod.attachments.reprocess_on_change IS 'Re-run every row when the task gets a new current version';

ALTER TABLE mod.work DROP CONSTRAINT work_outcome_check;
ALTER TABLE mod.work ADD CONSTRAINT work_outcome_check
    CHECK (outcome IN ('ok', 'abstain', 'skipped', 'invalid', 'refused', 'error', 'corrected'));

-- ----------------------------------------------------------------------------
-- Provider batches (attachments in mode batch)
-- ----------------------------------------------------------------------------
CREATE TABLE mod.provider_batches (
    id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_batch_id text NOT NULL,
    provider          text NOT NULL,
    model             text NOT NULL,
    model_version     int NOT NULL,
    task              text NOT NULL,
    task_version      int NOT NULL,
    attachment_id     bigint REFERENCES mod.attachments ON DELETE CASCADE,
    lease_token       uuid NOT NULL,
    items             jsonb NOT NULL,
    state             text NOT NULL DEFAULT 'submitted' CHECK (state IN ('submitted', 'done', 'failed')),
    error             text,
    submitted_at      timestamptz NOT NULL DEFAULT now(),
    next_poll_at      timestamptz NOT NULL DEFAULT now(),
    polled_at         timestamptz,
    poller            text,
    finished_at       timestamptz
);
COMMENT ON TABLE mod.provider_batches IS 'Requests submitted to a provider batch API; the worker polls them and writes results back';
COMMENT ON COLUMN mod.provider_batches.items IS '[{work_id, input_hash, input_sha, fingerprint, custom_id}]';
CREATE INDEX provider_batches_poll_idx ON mod.provider_batches (next_poll_at) WHERE state = 'submitted';

-- Moves claimed items to a new lease token with a long lease (batch submission).
CREATE FUNCTION mod.transfer_lease(token uuid, ids bigint[], lease interval) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
    fresh uuid := gen_random_uuid();
BEGIN
    UPDATE mod.work SET lease_token = fresh, lease_until = now() + lease, updated_at = now()
     WHERE id = ANY (ids) AND lease_token = token AND state = 'running';
    RETURN fresh;
END $$;

CREATE FUNCTION mod.claim_batch_polls(max_batches int, poll_every interval, worker_name text, force boolean DEFAULT false)
RETURNS SETOF mod.provider_batches
LANGUAGE sql AS $$
    UPDATE mod.provider_batches b
       SET next_poll_at = now() + poll_every, polled_at = now(), poller = worker_name
     WHERE b.id IN (SELECT id FROM mod.provider_batches
                     WHERE state = 'submitted' AND (force OR next_poll_at <= now())
                     ORDER BY next_poll_at LIMIT max_batches
                     FOR UPDATE SKIP LOCKED)
    RETURNING b.*;
$$;

-- ----------------------------------------------------------------------------
-- Accounting from the recorded cost
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mod._account(attachment bigint, job bigint, call_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    c record;
BEGIN
    SELECT k.input_tokens, k.output_tokens, k.cached_from IS NOT NULL AS cached, coalesce(k.cost_usd, 0) AS cost
      INTO c
      FROM mod.calls k
     WHERE k.id = call_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    UPDATE mod.attachments
       SET spent_calls = spent_calls + (NOT c.cached)::int,
           spent_input_tokens = spent_input_tokens + coalesce(c.input_tokens, 0),
           spent_output_tokens = spent_output_tokens + coalesce(c.output_tokens, 0),
           spent_usd = spent_usd + c.cost
     WHERE id = attachment;
    UPDATE mod.jobs
       SET calls = calls + (NOT c.cached)::int, cache_hits = cache_hits + c.cached::int,
           input_tokens = input_tokens + coalesce(c.input_tokens, 0),
           output_tokens = output_tokens + coalesce(c.output_tokens, 0),
           cost_usd = cost_usd + c.cost
     WHERE id = job;
END $$;

-- ----------------------------------------------------------------------------
-- Which source columns an expression reads (from the dependencies of a
-- throwaway view). A whole-row reference counts as every column.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._expr_columns(source regclass, expr text) RETURNS text[]
LANGUAGE plpgsql AS $$
DECLARE
    v     text := 'modelcall_expr_' || md5(random()::text || clock_timestamp()::text);
    cols  text[];
    whole boolean;
BEGIN
    EXECUTE format('CREATE TEMP VIEW %I AS SELECT (%s)::text AS v FROM %s AS modelcall_rows', v, expr, source);
    SELECT array_agg(DISTINCT a.attname::text ORDER BY a.attname::text) FILTER (WHERE d.refobjsubid > 0),
           bool_or(d.refobjsubid = 0)
      INTO cols, whole
      FROM pg_depend d
      JOIN pg_rewrite r ON r.oid = d.objid
      LEFT JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
     WHERE d.classid = 'pg_rewrite'::regclass AND r.ev_class = format('pg_temp.%I', v)::regclass
       AND d.refobjid = source;
    EXECUTE format('DROP VIEW pg_temp.%I', v);
    IF whole THEN
        SELECT array_agg(a.attname::text ORDER BY a.attnum) INTO cols
          FROM pg_attribute a WHERE a.attrelid = source AND a.attnum > 0 AND NOT a.attisdropped;
    END IF;
    RETURN coalesce(cols, '{}');
END $$;

CREATE FUNCTION mod._denied_columns(source regclass, cols text[]) RETURNS text[]
LANGUAGE sql STABLE AS $$
    SELECT array_agg(c ORDER BY c)
      FROM unnest(cols) c, pg_class r JOIN pg_namespace n ON n.oid = r.relnamespace
     WHERE r.oid = source AND mod.policy_level(n.nspname, r.relname, c) = 'deny';
$$;

-- ----------------------------------------------------------------------------
-- Estimate v2
-- ----------------------------------------------------------------------------
DROP FUNCTION mod.estimate(text, regclass, text);
CREATE FUNCTION mod.estimate(task text, source regclass, input text DEFAULT NULL, mode text DEFAULT NULL)
RETURNS TABLE (rows bigint, distinct_inputs bigint, calls bigint, input_tokens bigint, output_tokens bigint,
               est_usd numeric, est_usd_batch numeric, escalation_rate numeric, est_usd_escalation numeric,
               model text, provider text, sends_columns text[], basis text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v         mod.task_versions;
    expr      text := input;
    avg_len   numeric;
    short_n   bigint;
    overhead  numeric;
    per_out   numeric;
    pricing   jsonb;
    esc_price jsonb;
    shots     numeric := 0;
    att_mode  text;
BEGIN
    SELECT tv.* INTO v FROM mod.tasks t
      JOIN mod.task_versions tv ON tv.task = t.name AND tv.version = t.current_version
     WHERE t.name = estimate.task;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.estimate: unknown task %', task;
    END IF;
    SELECT x.input, x.mode INTO expr, att_mode FROM mod.attachments x
     WHERE x.task = estimate.task AND x.source = estimate.source AND estimate.input IS NULL;
    expr := coalesce(estimate.input, expr);
    IF expr IS NULL THEN
        RAISE EXCEPTION 'mod.estimate: pass input => ''<expression>'' (task % is not attached to %)', task, source;
    END IF;
    IF position(';' IN expr) > 0 THEN
        RAISE EXCEPTION 'mod.estimate: the input expression must not contain ";"';
    END IF;

    EXECUTE format('SELECT count(v), count(DISTINCT v), avg(length(v)), count(DISTINCT v) FILTER (WHERE length(v) <= 1400)
                      FROM (SELECT (%s)::text AS v FROM %s AS modelcall_rows) s', expr, source)
       INTO rows, distinct_inputs, avg_len, short_n;

    model := coalesce(v.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
    SELECT m.params -> 'pricing', m.provider INTO pricing, provider FROM mod.models m WHERE m.name = estimate.model;
    sends_columns := mod._expr_columns(source, expr);

    IF v.few_shot > 0 THEN
        SELECT coalesce(avg(length(e.input::text) + length(e.expected::text)), 0) * v.few_shot INTO shots
          FROM mod.examples e WHERE e.kind = 'task' AND e.subject = estimate.task AND NOT e.held_out;
    END IF;

    -- About four characters per token; every call carries a preamble, the
    -- instructions, the schema and any few-shot examples. Identical inputs
    -- are answered once (the cache), and packed calls share that overhead.
    overhead := 400 + length(v.instructions) + coalesce(length(v.output_schema::text), 0) + shots;
    calls := CASE WHEN v.pack > 1 AND v.output_schema IS NOT NULL
                  THEN ceil(short_n::numeric / v.pack) + (distinct_inputs - short_n)
                  ELSE distinct_inputs END;
    input_tokens := ceil((calls * overhead + distinct_inputs * (coalesce(avg_len, 0) + 20)) / 4.0);

    SELECT avg(c.output_tokens) INTO per_out FROM mod.calls c
     WHERE c.task = estimate.task AND c.cached_from IS NULL AND c.output_tokens > 0;
    IF per_out IS NOT NULL THEN
        basis := 'output tokens from past calls of this task';
    ELSE
        per_out := CASE
            WHEN v.output_schema IS NULL THEN 200
            WHEN v.output_schema ? 'enum' OR v.output_schema ->> 'type' IN ('boolean', 'integer', 'number') THEN 10
            WHEN v.output_schema ? 'properties' THEN 15 + 20 * (SELECT count(*) FROM jsonb_object_keys(v.output_schema -> 'properties'))
            ELSE 50 END;
        basis := 'output tokens estimated from the output schema';
    END IF;
    output_tokens := ceil(distinct_inputs * per_out);
    est_usd := round((input_tokens * (pricing ->> 'input_per_mtok')::numeric
                    + output_tokens * (pricing ->> 'output_per_mtok')::numeric) / 1e6, 4);
    est_usd_batch := round(est_usd * coalesce((pricing ->> 'batch_discount')::numeric, 0.5), 4);
    IF v.pack > 1 THEN
        basis := basis || format('; %s inputs per call for inputs under 1,400 characters', v.pack);
    END IF;

    IF v.escalate_to IS NOT NULL THEN
        SELECT round(avg((c.status IN ('abstain', 'invalid'))::int), 4) INTO escalation_rate FROM mod.calls c
         WHERE c.task = estimate.task AND c.cached_from IS NULL AND c.escalated_from IS NULL;
        SELECT m.params -> 'pricing' INTO esc_price FROM mod.models m WHERE m.name = v.escalate_to;
        escalation_rate := coalesce(escalation_rate, 0.1);
        est_usd_escalation := round(escalation_rate * distinct_inputs
                                    * ((overhead + coalesce(avg_len, 0)) / 4.0 * (esc_price ->> 'input_per_mtok')::numeric
                                       + per_out * (esc_price ->> 'output_per_mtok')::numeric) / 1e6, 4);
        basis := basis || '; escalation rate from past calls (10% when there are none)';
    END IF;
    IF est_usd IS NULL THEN
        basis := basis || '; no params.pricing on the model profile, so no cost';
    END IF;
    IF coalesce(estimate.mode, att_mode) = 'batch' THEN
        basis := basis || '; attachment runs in batch mode: est_usd_batch applies';
    END IF;
    RETURN NEXT;
END $$;

-- ----------------------------------------------------------------------------
-- Attach v3
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._capture_truncate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('mod.applying', true) = TG_ARGV[0] THEN
        RETURN NULL;
    END IF;
    PERFORM mod._enqueue_truncate(TG_ARGV[0]::bigint);
    RETURN NULL;
END $$;

CREATE FUNCTION mod._enqueue_truncate(attachment bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    a mod.attachments;
BEGIN
    IF pg_trigger_depth() = 0 THEN
        RAISE EXCEPTION 'mod._enqueue_truncate is called only by modelcall triggers';
    END IF;
    SELECT * INTO a FROM mod.attachments WHERE id = attachment;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    DELETE FROM mod.work WHERE attachment_id = attachment;
    IF a.output_table IS NOT NULL THEN
        EXECUTE format('DELETE FROM %s', a.output_table);
    END IF;
END $$;

DROP FUNCTION mod.attach(text, regclass, text, text, boolean, jsonb);
CREATE FUNCTION mod.attach(
    task                text,
    source              regclass,
    input               text,
    output              text,
    watch               boolean DEFAULT true,
    budget              jsonb   DEFAULT '{}',
    mode                text    DEFAULT 'online',
    reprocess_on_change boolean DEFAULT false
) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    rel       pg_class;
    keys      text[];
    out_att   pg_attribute;
    side      regclass;
    side_name text[];
    missing   text[];
    profile   text;
    new_id    bigint;
    key_sql   text;
    denied    text[];
BEGIN
    IF NOT EXISTS (SELECT FROM mod.tasks t WHERE t.name = attach.task) THEN
        RAISE EXCEPTION 'mod.attach: unknown task %', task;
    END IF;
    SELECT * INTO rel FROM pg_class WHERE oid = source;
    IF rel.relkind IS DISTINCT FROM 'r' AND rel.relkind IS DISTINCT FROM 'p' THEN
        RAISE EXCEPTION 'mod.attach: % is not a table', source;
    END IF;
    IF rel.relispartition THEN
        RAISE EXCEPTION 'mod.attach: % is a partition; attach to its partitioned table', source;
    END IF;
    IF mode NOT IN ('online', 'batch') THEN
        RAISE EXCEPTION 'mod.attach: mode must be online or batch';
    END IF;
    IF EXISTS (SELECT FROM mod.attachments x WHERE x.task = attach.task AND x.source = attach.source) THEN
        RAISE EXCEPTION 'mod.attach: task % is already attached to %', task, source
            USING HINT = 'Use mod.detach first, or mod.backfill to process rows again.';
    END IF;

    SELECT array_agg(att.attname::text ORDER BY k.ord) INTO keys
      FROM pg_index i
     CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY k(attnum, ord)
      JOIN pg_attribute att ON att.attrelid = i.indrelid AND att.attnum = k.attnum
     WHERE i.indrelid = source AND i.indisprimary;
    IF keys IS NULL THEN
        RAISE EXCEPTION 'mod.attach: % has no primary key', source
            USING HINT = 'Results are written back by key, so the source needs a primary key.';
    END IF;

    -- The input expression is spliced into SQL; one expression, no statements.
    IF input IS NULL OR btrim(input) = '' THEN
        RAISE EXCEPTION 'mod.attach: input expression is required';
    END IF;
    IF position(';' IN input) > 0 THEN
        RAISE EXCEPTION 'mod.attach: the input expression must not contain ";"'
            USING HINT = 'Use chr(59) for a literal semicolon.';
    END IF;
    BEGIN
        EXECUTE format('SELECT (%s)::text FROM %s AS modelcall_rows LIMIT 0', input, source);
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'mod.attach: invalid input expression: %', SQLERRM
            USING HINT = 'Refer to the source''s columns by bare name, e.g. subject || E''\n'' || body';
    END;
    -- Values of columns at policy deny never leave the database.
    denied := mod._denied_columns(source, mod._expr_columns(source, input));
    IF denied IS NOT NULL THEN
        RAISE EXCEPTION 'mod.attach: the input reads column(s) % of %, which policy denies', array_to_string(denied, ', '), source
            USING HINT = 'Change the input expression, or the policy with mod.set_policy.';
    END IF;

    IF jsonb_typeof(budget) IS DISTINCT FROM 'object' OR EXISTS (
           SELECT FROM jsonb_each(budget) b
            WHERE b.key NOT IN ('max_calls', 'max_tokens', 'max_usd')
               OR jsonb_typeof(b.value) <> 'number' OR (b.value #>> '{}')::numeric <= 0) THEN
        RAISE EXCEPTION 'mod.attach: budget takes positive numbers for max_calls, max_tokens and max_usd';
    END IF;
    IF budget ? 'max_usd' THEN
        profile := coalesce(
            (SELECT v.model FROM mod.tasks t
               JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
              WHERE t.name = attach.task),
            (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
        IF NOT EXISTS (SELECT FROM mod.models m WHERE m.name = profile AND m.params ? 'pricing') THEN
            RAISE EXCEPTION 'mod.attach: max_usd needs prices on model profile %', coalesce(profile, '(none)')
                USING HINT = 'Set params.pricing = {"input_per_mtok": ..., "output_per_mtok": ...} (USD per million tokens), or budget with max_calls / max_tokens.';
        END IF;
    END IF;

    -- Output: a column of the source, or a side table keyed like the source.
    SELECT * INTO out_att FROM pg_attribute
     WHERE attrelid = source AND attname = output AND attnum > 0 AND NOT attisdropped;
    IF FOUND THEN
        IF output = ANY (keys) THEN
            RAISE EXCEPTION 'mod.attach: the output column cannot be part of the primary key';
        END IF;
        IF out_att.attgenerated <> '' THEN
            RAISE EXCEPTION 'mod.attach: output column % is generated', output;
        END IF;
    ELSIF output IS NOT NULL AND (position('.' IN output) > 0 OR to_regclass(output) IS NOT NULL) THEN
        side := to_regclass(output);
        IF side IS NULL THEN
            side_name := parse_ident(output);
            IF cardinality(side_name) = 1 THEN
                side_name := ARRAY[(SELECT nspname::text FROM pg_namespace WHERE oid = rel.relnamespace), side_name[1]];
            END IF;
            EXECUTE format(
                'CREATE TABLE %I.%I (%s, value jsonb, outcome text NOT NULL, task_version int, call_id bigint, '
                'updated_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (%s))',
                side_name[1], side_name[2],
                (SELECT string_agg(format('%I %s NOT NULL', att.attname, format_type(att.atttypid, att.atttypmod)),
                                   ', ' ORDER BY array_position(keys, att.attname::text))
                   FROM pg_attribute att WHERE att.attrelid = source AND att.attname = ANY (keys)),
                (SELECT string_agg(format('%I', c), ', ') FROM unnest(keys) c));
            side := to_regclass(format('%I.%I', side_name[1], side_name[2]));
            EXECUTE format('COMMENT ON TABLE %s IS %L', side,
                           format('modelcall results of task %s on %s', task, source));
        ELSE
            SELECT array_agg(c) INTO missing
              FROM unnest(keys || ARRAY['value', 'outcome', 'task_version', 'call_id', 'updated_at']) c
             WHERE NOT EXISTS (SELECT FROM pg_attribute att
                                WHERE att.attrelid = side AND att.attname = c AND NOT att.attisdropped);
            IF missing IS NOT NULL THEN
                RAISE EXCEPTION 'mod.attach: side table % lacks columns %', side, missing;
            END IF;
        END IF;
    ELSE
        RAISE EXCEPTION 'mod.attach: % has no column %', source, coalesce(output, 'NULL')
            USING HINT = 'To write results to a side table, give a schema-qualified name such as myschema.results.';
    END IF;

    INSERT INTO mod.attachments (task, source, key_columns, input, output_column, output_table, watch, budget,
                                 mode, reprocess_on_change)
    VALUES (task, source, keys, input, CASE WHEN side IS NULL THEN output END, side, watch, budget,
            mode, reprocess_on_change)
    RETURNING id INTO new_id;

    IF watch THEN
        key_sql := mod._key_json(keys, 'modelcall_rows');
        EXECUTE format('CREATE TRIGGER %I AFTER INSERT ON %s REFERENCING NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_insert', new_id), source, new_id, input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER UPDATE ON %s REFERENCING OLD TABLE AS modelcall_old NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_update', new_id), source, new_id, input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER DELETE ON %s REFERENCING OLD TABLE AS modelcall_old '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_delete', new_id), source, new_id, input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION mod._capture_truncate(%L)',
                       format('modelcall_%s_truncate', new_id), source, new_id);
        INSERT INTO mod.jobs (attachment_id, kind) VALUES (new_id, 'watch');
    END IF;

    -- The worker connects as (a member of) modelcall_engine and needs no other access.
    IF side IS NULL THEN
        EXECUTE format('GRANT SELECT, UPDATE (%I) ON %s TO modelcall_engine', output, source);
    ELSE
        EXECUTE format('GRANT SELECT ON %s TO modelcall_engine', source);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO modelcall_engine', side);
    END IF;

    PERFORM mod.backfill(task, source);
    RETURN new_id;
END $$;

CREATE OR REPLACE FUNCTION mod.detach(task text, source regclass) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    a mod.attachments := mod._attachment(task, source);
    op text;
BEGIN
    FOREACH op IN ARRAY ARRAY['insert', 'update', 'delete', 'truncate'] LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', format('modelcall_%s_%s', a.id, op), a.source);
    END LOOP;
    DELETE FROM mod.attachments WHERE id = a.id;
END $$;

-- ----------------------------------------------------------------------------
-- Metrics (served at /metrics by the engine)
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.metrics() RETURNS TABLE (name text, labels jsonb, value numeric)
LANGUAGE sql STABLE AS $$
    SELECT 'modelcall_queue_items', jsonb_build_object('task', a.task, 'source', a.source::text, 'state', w.state), count(*)
      FROM mod.work w JOIN mod.attachments a ON a.id = w.attachment_id
     WHERE w.state IN ('pending', 'running', 'failed')
     GROUP BY a.task, a.source, w.state
    UNION ALL
    SELECT 'modelcall_queue_lag_seconds', jsonb_build_object('task', a.task, 'source', a.source::text),
           coalesce(extract(epoch FROM now() - min(w.enqueued_at)), 0)::numeric
      FROM mod.attachments a LEFT JOIN mod.work w ON w.attachment_id = a.id AND w.state = 'pending'
     GROUP BY a.task, a.source
    UNION ALL
    SELECT 'modelcall_attachment_spend_usd_total', jsonb_build_object('task', a.task, 'source', a.source::text), a.spent_usd
      FROM mod.attachments a
    UNION ALL
    SELECT 'modelcall_attachment_calls_total', jsonb_build_object('task', a.task, 'source', a.source::text), a.spent_calls
      FROM mod.attachments a
    UNION ALL
    SELECT 'modelcall_calls_24h', jsonb_build_object('model', c.model, 'status', c.status), count(*)
      FROM mod.calls c WHERE c.created_at > now() - interval '24 hours' AND c.cached_from IS NULL
     GROUP BY c.model, c.status
    UNION ALL
    SELECT 'modelcall_cache_hits_24h', jsonb_build_object('model', c.model), count(*)
      FROM mod.calls c WHERE c.created_at > now() - interval '24 hours' AND c.cached_from IS NOT NULL
     GROUP BY c.model
    UNION ALL
    SELECT 'modelcall_spend_usd_24h', jsonb_build_object('model', c.model), coalesce(sum(c.cost_usd), 0)
      FROM mod.calls c WHERE c.created_at > now() - interval '24 hours'
     GROUP BY c.model
    UNION ALL
    SELECT 'modelcall_agent_runs', jsonb_build_object('state', r.state), count(*) FROM mod.agent_runs r GROUP BY r.state
    UNION ALL
    SELECT 'modelcall_agent_spend_usd_total', '{}'::jsonb, coalesce(sum(r.cost_usd), 0) FROM mod.agent_runs r
    UNION ALL
    SELECT 'modelcall_unresolved_values', jsonb_build_object('domain', q.domain, 'state', q.state), count(*)
      FROM mod.resolution_queue q GROUP BY q.domain, q.state
    UNION ALL
    SELECT 'modelcall_provider_batches', jsonb_build_object('state', b.state), count(*)
      FROM mod.provider_batches b GROUP BY b.state;
$$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint) TO PUBLIC;

GRANT SELECT ON mod.calls, mod.usage, mod.provider_batches, mod.call_references TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.estimate(text, regclass, text, text), mod._expr_columns(regclass, text),
                          mod._denied_columns(regclass, text[]), mod.metrics() TO modelcall_user;
GRANT DELETE ON mod.calls TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.attach(text, regclass, text, text, boolean, jsonb, text, boolean),
                          mod.detach(text, regclass), mod.purge_calls(interval), mod.maintain_calls()
TO modelcall_admin;

GRANT SELECT, INSERT ON mod.calls TO modelcall_engine;
GRANT USAGE ON SEQUENCE mod.call_ids TO modelcall_engine;
GRANT SELECT, INSERT, UPDATE ON mod.provider_batches TO modelcall_engine;
GRANT SELECT ON mod.agent_runs, mod.resolution_queue, mod.call_references TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.transfer_lease(uuid, bigint[], interval),
                          mod.claim_batch_polls(int, interval, text, boolean), mod.maintain_calls(),
                          mod._account(bigint, bigint, bigint), mod.metrics()
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0007_ledger');
