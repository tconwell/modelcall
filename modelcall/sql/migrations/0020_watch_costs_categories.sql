-- ============================================================================
-- 0020: watching an existing attachment, unknown costs, a warning when work
--       has no model, and violation categories for text columns only
-- ============================================================================
-- mod.set_watch turns watching on (or off) for a task already attached to a
-- table, so `modelcall classify --watch` on a column it already fills keeps
-- that column current from then on.
--
-- A call made on a profile without prices has no cost (NULL in mod.calls).
-- Jobs, agent runs and mod.usage used to add those calls in as $0; they now
-- count them, and report the cost as unknown (NULL) while there are any.
--
-- mod.estimate and mod.attach warn when a task has nothing to run on: no
-- model of its own, no default_model and no model tiers. Its work would fail
-- with config_error until one is set.
--
-- Violation categories serve conformance checks, which judge text columns. A
-- proposed definition of any other column keeps its text and drops them.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- Watching an existing attachment
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.set_watch(task text, source regclass, watch boolean DEFAULT true) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
    a       mod.attachments := mod._attachment(task, source);
    key_sql text;
    op      text;
BEGIN
    IF a.watch = set_watch.watch THEN
        RETURN false;
    END IF;
    IF set_watch.watch THEN
        key_sql := mod._key_json(a.key_columns, 'modelcall_rows');
        EXECUTE format('CREATE TRIGGER %I AFTER INSERT ON %s REFERENCING NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_insert', a.id), a.source, a.id, a.input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER UPDATE ON %s REFERENCING OLD TABLE AS modelcall_old NEW TABLE AS modelcall_rows '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_update', a.id), a.source, a.id, a.input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER DELETE ON %s REFERENCING OLD TABLE AS modelcall_old '
                       'FOR EACH STATEMENT EXECUTE FUNCTION mod._capture(%L, %L, %L)',
                       format('modelcall_%s_delete', a.id), a.source, a.id, a.input, key_sql);
        EXECUTE format('CREATE TRIGGER %I AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION mod._capture_truncate(%L)',
                       format('modelcall_%s_truncate', a.id), a.source, a.id);
        IF NOT EXISTS (SELECT FROM mod.jobs j WHERE j.attachment_id = a.id AND j.kind = 'watch') THEN
            INSERT INTO mod.jobs (attachment_id, kind) VALUES (a.id, 'watch');
        END IF;
    ELSE
        FOREACH op IN ARRAY ARRAY['insert', 'update', 'delete', 'truncate'] LOOP
            EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', format('modelcall_%s_%s', a.id, op), a.source);
        END LOOP;
    END IF;
    UPDATE mod.attachments x SET watch = set_watch.watch WHERE x.id = a.id;
    IF set_watch.watch THEN
        PERFORM mod.backfill(a.task, a.source);  -- rows added or changed while nothing watched them
    END IF;
    RETURN true;
END $$;
COMMENT ON FUNCTION mod.set_watch(text, regclass, boolean) IS
    'Turns watching on or off for an attached task; true when it changed. Turning it on also queues rows added or changed meanwhile';

-- ----------------------------------------------------------------------------
-- Unknown costs: calls on a profile without prices
-- ----------------------------------------------------------------------------
ALTER TABLE mod.jobs ADD COLUMN unpriced_calls bigint NOT NULL DEFAULT 0;
COMMENT ON COLUMN mod.jobs.unpriced_calls IS
    'Calls made on a profile without prices; while there are any, the job''s cost is unknown';
ALTER TABLE mod.agent_runs ADD COLUMN unpriced_steps int NOT NULL DEFAULT 0;
COMMENT ON COLUMN mod.agent_runs.unpriced_steps IS
    'Model turns taken on a profile without prices; while there are any, the run''s cost is unknown';

CREATE OR REPLACE FUNCTION mod._account(attachment bigint, job bigint, call_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    c record;
BEGIN
    SELECT k.input_tokens, k.output_tokens, k.cached_from IS NOT NULL AS cached, coalesce(k.cost_usd, 0) AS cost,
           k.cost_usd IS NULL AND k.cached_from IS NULL
               AND coalesce(k.input_tokens, 0) + coalesce(k.output_tokens, 0) > 0 AS unpriced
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
           cost_usd = cost_usd + c.cost,
           unpriced_calls = unpriced_calls + c.unpriced::int
     WHERE id = job;
END $$;

CREATE OR REPLACE FUNCTION mod._agent_step(run_id bigint, token uuid, kind text, content jsonb,
                                             input_tokens int DEFAULT NULL, output_tokens int DEFAULT NULL,
                                             cost_usd numeric DEFAULT 0) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    next_seq int;
BEGIN
    PERFORM 1 FROM mod.agent_runs r
     WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running'
       FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    SELECT coalesce(max(s.seq), 0) + 1 INTO next_seq FROM mod.agent_steps s WHERE s.run_id = _agent_step.run_id;
    INSERT INTO mod.agent_steps (run_id, seq, kind, content, input_tokens, output_tokens)
    VALUES (run_id, next_seq, kind, content, input_tokens, output_tokens);
    UPDATE mod.agent_runs r
       SET steps = r.steps + CASE WHEN kind = 'assistant' THEN 1 ELSE 0 END,
           input_tokens = r.input_tokens + coalesce(_agent_step.input_tokens, 0),
           output_tokens = r.output_tokens + coalesce(_agent_step.output_tokens, 0),
           cost_usd = r.cost_usd + coalesce(_agent_step.cost_usd, 0),
           unpriced_steps = r.unpriced_steps
               + (kind = 'assistant' AND _agent_step.cost_usd IS NULL
                  AND coalesce(_agent_step.input_tokens, 0) + coalesce(_agent_step.output_tokens, 0) > 0)::int
     WHERE r.id = run_id;
    RETURN next_seq;
END $$;

CREATE OR REPLACE VIEW mod.job_status AS
SELECT j.id                                                    AS job,
       a.task,
       a.source::text                                          AS source,
       coalesce(a.output_column, a.output_table::text)         AS output,
       j.kind,
       CASE WHEN count(w.id) FILTER (WHERE w.state IN ('pending', 'running')) = 0 THEN 'done'
            WHEN a.state = 'paused' THEN 'paused'
            ELSE 'running' END                                 AS state,
       a.paused_reason,
       count(w.id)                                             AS items,
       count(w.id) FILTER (WHERE w.state = 'pending')          AS pending,
       count(w.id) FILTER (WHERE w.state = 'running')          AS running,
       count(w.id) FILTER (WHERE w.state = 'done')             AS done,
       count(w.id) FILTER (WHERE w.state = 'failed')           AS failed,
       count(w.id) FILTER (WHERE w.outcome = 'abstain')        AS abstained,
       count(w.id) FILTER (WHERE w.outcome = 'error' AND w.state = 'pending') AS retrying,
       j.calls,
       j.cache_hits,
       j.input_tokens,
       j.output_tokens,
       CASE WHEN j.unpriced_calls = 0 THEN round(j.cost_usd, 6) END AS cost_usd,
       a.budget,
       (array_agg(w.error_code || ': ' || w.error ORDER BY w.updated_at DESC)
            FILTER (WHERE w.error IS NOT NULL))[1]             AS last_error,
       j.created_at                                            AS started_at,
       max(w.updated_at)                                       AS updated_at
  FROM mod.jobs j
  JOIN mod.attachments a ON a.id = j.attachment_id
  LEFT JOIN mod.work w ON w.job_id = j.id
 GROUP BY j.id, a.id;
COMMENT ON VIEW mod.job_status IS 'Progress, spend and errors per job; cost_usd is NULL (unknown) when a call had no price';

CREATE OR REPLACE VIEW mod.agent_status AS
SELECT r.id, r.state, r.stop_reason, r.goal, r.scope, r.model, r.steps, r.max_steps,
       r.input_tokens, r.output_tokens, CASE WHEN r.unpriced_steps = 0 THEN r.cost_usd END AS cost_usd,
       (SELECT count(*) FROM mod.proposals p WHERE p.run_id = r.id) AS proposals,
       r.summary, r.error, r.created_by, r.created_at, r.started_at, r.finished_at
  FROM mod.agent_runs r;

CREATE OR REPLACE VIEW mod.usage AS
SELECT day, model, task,
       sum(calls)::bigint AS calls, sum(ok)::bigint AS ok, sum(abstained)::bigint AS abstained,
       sum(failed)::bigint AS failed, sum(cache_hits)::bigint AS cache_hits,
       sum(input_tokens)::bigint AS input_tokens, sum(output_tokens)::bigint AS output_tokens,
       sum(cache_read_tokens)::bigint AS cache_read_tokens,
       CASE WHEN bool_or(cost_usd IS NULL) THEN NULL ELSE round(sum(cost_usd), 6) END AS cost_usd,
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
           CASE WHEN bool_or(cost_usd IS NULL AND cached_from IS NULL
                             AND coalesce(input_tokens, 0) + coalesce(output_tokens, 0) > 0)
                THEN NULL ELSE coalesce(sum(cost_usd), 0) END AS cost_usd,
           avg(latency_ms) FILTER (WHERE cached_from IS NULL) AS avg_latency_ms
      FROM mod.calls
     GROUP BY 1, 2, 3
    UNION ALL
    SELECT date_trunc('day', coalesce(r.started_at, r.created_at))::date,
           coalesce(r.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'), '(default)'),
           '(agent)',
           sum(r.steps), count(*) FILTER (WHERE r.state = 'done'), 0,
           count(*) FILTER (WHERE r.state = 'failed'), 0,
           sum(r.input_tokens), sum(r.output_tokens), 0,
           CASE WHEN sum(r.unpriced_steps) > 0 THEN NULL ELSE sum(r.cost_usd) END, NULL
      FROM mod.agent_runs r
     WHERE r.steps > 0
     GROUP BY 1, 2
  ) u
 GROUP BY day, model, task;
COMMENT ON VIEW mod.usage IS
    'Calls, tokens and spend per day, model and task; agent runs appear as task (agent). cost_usd is NULL (unknown) when a call had no price';

-- ----------------------------------------------------------------------------
-- A warning when a task has nothing to run on, and categories for text
-- columns only. Edited in place, as in 0018: the texts are compared as \n,
-- since psql keeps a file's CRLF in a function body.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    f   record;
    def text;
    old text;
BEGIN
    FOR f IN SELECT * FROM (VALUES
        ('mod.estimate(text, regclass, text, text)'::regprocedure,
         $old$    model := mod._default_model('task', estimate.task);$old$,
         $new$    model := mod._default_model('task', estimate.task);
    IF model IS NULL THEN
        RAISE WARNING 'mod.estimate: task % has no model to run on, so its calls would fail', estimate.task
            USING DETAIL = 'The task names no model profile, and neither mod.settings.default_model nor the model tiers (model_low, model_medium, model_high) are set.',
                  HINT = 'Set the tiers with `modelcall models`, or set default_model to a model profile.';
    END IF;$new$),
        ('mod.attach(text, regclass, text, text, boolean, jsonb, text, boolean)'::regprocedure,
         $old$    PERFORM mod.backfill(task, source);
    RETURN new_id;$old$,
         $new$    IF mod._default_model('task', attach.task) IS NULL THEN
        RAISE WARNING 'mod.attach: task % has no model to run on; its rows wait and retry until one is set', attach.task
            USING DETAIL = 'The task names no model profile, and neither mod.settings.default_model nor the model tiers (model_low, model_medium, model_high) are set.',
                  HINT = 'Set the tiers with `modelcall models`, or set default_model to a model profile.';
    END IF;
    PERFORM mod.backfill(task, source);
    RETURN new_id;$new$),
        ('mod._comment_proposal(bigint, jsonb, text, jsonb, text)'::regprocedure,
         $old$                      WHERE btrim(c) <> '' GROUP BY 1) s);$old$,
         $new$                      WHERE btrim(c) <> '' GROUP BY 1) s);
    -- Violation categories serve conformance checks, which judge text columns only.
    IF cats IS NOT NULL AND NOT EXISTS (
           SELECT FROM pg_attribute a JOIN pg_type ty ON ty.oid = a.atttypid
            WHERE a.attrelid = to_regclass(format('%I.%I', payload ->> 'schema', payload ->> 'table'))
              AND a.attname = payload ->> 'column' AND a.attnum > 0 AND NOT a.attisdropped
              AND ty.typcategory = 'S') THEN
        cats := NULL;
    END IF;$new$)
    ) AS x(fn, old, new)
    LOOP
        def := replace(pg_get_functiondef(f.fn), E'\r\n', E'\n');
        old := replace(f.old, E'\r\n', E'\n');
        IF position(old IN def) = 0 THEN
            RAISE EXCEPTION 'migration 0020: % does not contain the text it replaces: %', f.fn, left(old, 60);
        END IF;
        EXECUTE replace(def, old, replace(f.new, E'\r\n', E'\n'));
    END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION mod.set_watch(text, regclass, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod.set_watch(text, regclass, boolean) TO modelcall_admin, modelcall_reviewer;

INSERT INTO mod.migrations (id) VALUES ('0020_watch_costs_categories');
