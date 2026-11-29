-- ============================================================================
-- modelcall agent (milestone 3).
--
-- mod.agent(goal, scope) queues a run. The engine's runner works on it with
-- read-only tools (catalog, statistics, samples, read-only SQL) executed as
-- the modelcall_agent role, and records its output only as proposals. A person
-- (modelcall_reviewer) approves and applies them; applying is plain SQL run with
-- the reviewer's own privileges.
--
-- What the agent may see is set by mod.set_policy:
--   allow    - names, comments, statistics, values (samples, queries)
--   metadata - names, types, constraints, comments, value-free statistics (default)
--   deny     - hidden entirely
-- ============================================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_agent') THEN
        CREATE ROLE modelcall_agent NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_reviewer') THEN
        CREATE ROLE modelcall_reviewer NOLOGIN;
    END IF;
END $$;

-- The engine switches to modelcall_agent (SET LOCAL ROLE) for every agent tool call.
GRANT modelcall_agent TO modelcall_engine;
GRANT modelcall_reviewer TO modelcall_admin;

-- ----------------------------------------------------------------------------
-- Data policy
-- ----------------------------------------------------------------------------
CREATE TABLE mod.policies (
    schema_name text NOT NULL,
    table_name  text,
    column_name text,
    level       text NOT NULL CHECK (level IN ('allow', 'metadata', 'deny')),
    updated_at  timestamptz NOT NULL DEFAULT now(),
    updated_by  text NOT NULL DEFAULT session_user,
    UNIQUE NULLS NOT DISTINCT (schema_name, table_name, column_name),
    CHECK (column_name IS NULL OR table_name IS NOT NULL)
);
COMMENT ON TABLE mod.policies IS 'What the agent may see: allow (values too) | metadata (default) | deny (hidden), per schema, table or column';

-- Effective level: deny on a schema or table hides everything in it;
-- otherwise the most specific setting wins.
CREATE FUNCTION mod.policy_level(schema_name text, table_name text DEFAULT NULL, column_name text DEFAULT NULL)
RETURNS text
LANGUAGE sql STABLE AS $$
    WITH s AS (SELECT level FROM mod.policies p
                WHERE p.schema_name = $1 AND p.table_name IS NULL),
         t AS (SELECT level FROM mod.policies p
                WHERE $2 IS NOT NULL AND p.schema_name = $1 AND p.table_name = $2 AND p.column_name IS NULL),
         c AS (SELECT level FROM mod.policies p
                WHERE $3 IS NOT NULL AND p.schema_name = $1 AND p.table_name = $2 AND p.column_name = $3)
    SELECT CASE
        WHEN (SELECT level FROM s) = 'deny' OR (SELECT level FROM t) = 'deny' THEN 'deny'
        ELSE coalesce((SELECT level FROM c), (SELECT level FROM t), (SELECT level FROM s), 'metadata')
    END;
$$;

-- Gives modelcall_agent SELECT on exactly the tables and columns at level allow.
-- Runs with the caller's privileges, so the caller must own the tables.
CREATE FUNCTION mod._grant_agent(schema_name text) RETURNS void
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
        CONTINUE WHEN mod.policy_level(schema_name, rel.relname) <> 'allow';
        SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum),
               bool_and(mod.policy_level(schema_name, rel.relname, a.attname) = 'allow')
          INTO cols, any_allowed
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
    END IF;
END $$;

-- object: 'schema', 'schema.table' or 'schema.table.column'
CREATE FUNCTION mod.set_policy(object text, level text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    parts text[] := parse_ident(object);
BEGIN
    IF cardinality(parts) NOT BETWEEN 1 AND 3 THEN
        RAISE EXCEPTION 'mod.set_policy: object must be schema, schema.table or schema.table.column';
    END IF;
    IF level NOT IN ('allow', 'metadata', 'deny') THEN
        RAISE EXCEPTION 'mod.set_policy: level must be allow, metadata or deny';
    END IF;
    INSERT INTO mod.policies (schema_name, table_name, column_name, level)
    VALUES (parts[1], parts[2], parts[3], set_policy.level)
    ON CONFLICT (schema_name, table_name, column_name)
    DO UPDATE SET level = EXCLUDED.level, updated_at = now(), updated_by = session_user;
    PERFORM mod._grant_agent(parts[1]);
END $$;

-- Value-free (or, at level allow, full) column statistics. SECURITY DEFINER
-- because pg_stats only shows tables the current role can read.
CREATE FUNCTION mod._column_stats(rel regclass, col text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    nsp   text;
    tbl   text;
    s     pg_stats;
    level text;
BEGIN
    SELECT n.nspname, c.relname INTO nsp, tbl
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = rel;
    level := mod.policy_level(nsp, tbl, col);
    IF level = 'deny' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO s FROM pg_stats WHERE schemaname = nsp AND tablename = tbl AND attname = col;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('analyzed', false);
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object(
        'analyzed', true,
        'null_fraction', s.null_frac,
        'distinct', CASE WHEN s.n_distinct < 0 THEN NULL ELSE s.n_distinct END,
        'distinct_fraction', CASE WHEN s.n_distinct < 0 THEN -s.n_distinct END,
        'avg_width_bytes', s.avg_width,
        'most_common', CASE WHEN level = 'allow' THEN
            (SELECT jsonb_agg(jsonb_build_object('value', v, 'frequency', f))
               FROM unnest(s.most_common_vals::text::text[], s.most_common_freqs) WITH ORDINALITY u(v, f, i)
              WHERE i <= 10) END,
        'histogram_min', CASE WHEN level = 'allow' THEN (s.histogram_bounds::text::text[])[1] END,
        'histogram_max', CASE WHEN level = 'allow' THEN
            (s.histogram_bounds::text::text[])[cardinality(s.histogram_bounds::text::text[])] END));
END $$;

-- ----------------------------------------------------------------------------
-- Agent runs and their transcripts
-- ----------------------------------------------------------------------------
CREATE TABLE mod.agent_runs (
    id               bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    goal             text NOT NULL,
    scope            text[] NOT NULL,
    model            text REFERENCES mod.models (name),
    state            text NOT NULL DEFAULT 'queued'
                         CHECK (state IN ('queued', 'running', 'done', 'failed', 'cancelled')),
    stop_reason      text,
    cancel_requested boolean NOT NULL DEFAULT false,
    max_steps        int NOT NULL DEFAULT 40 CHECK (max_steps BETWEEN 1 AND 500),
    budget           jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(budget) = 'object'),
    steps            int NOT NULL DEFAULT 0,
    input_tokens     bigint NOT NULL DEFAULT 0,
    output_tokens    bigint NOT NULL DEFAULT 0,
    cost_usd         numeric NOT NULL DEFAULT 0,
    summary          text,
    error            text,
    lease_token      uuid,
    lease_until      timestamptz,
    worker           text,
    created_by       text NOT NULL DEFAULT session_user,
    created_at       timestamptz NOT NULL DEFAULT now(),
    started_at       timestamptz,
    finished_at      timestamptz
);
COMMENT ON TABLE mod.agent_runs IS 'Agent runs: goal, scope, state, spend and final summary';
COMMENT ON COLUMN mod.agent_runs.steps IS 'Model turns taken';
COMMENT ON COLUMN mod.agent_runs.stop_reason IS 'finished | max_steps | budget | cancelled | error';
COMMENT ON COLUMN mod.agent_runs.budget IS 'max_tokens (input + output) and/or max_usd (needs params.pricing on the model profile)';
CREATE INDEX agent_runs_claim_idx ON mod.agent_runs (created_at) WHERE state IN ('queued', 'running');

-- The transcript, append-only. A resumed run is rebuilt from these rows.
CREATE TABLE mod.agent_steps (
    run_id        bigint NOT NULL REFERENCES mod.agent_runs ON DELETE CASCADE,
    seq           int NOT NULL,
    kind          text NOT NULL CHECK (kind IN ('assistant', 'tool_result')),
    content       jsonb NOT NULL,
    input_tokens  int,
    output_tokens int,
    created_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (run_id, seq)
);
COMMENT ON TABLE mod.agent_steps IS 'Each model turn (text and tool calls) and each tool result of an agent run';

CREATE FUNCTION mod.agent(
    goal      text,
    scope     text[],
    model     text  DEFAULT NULL,
    max_steps int   DEFAULT 40,
    budget    jsonb DEFAULT '{}'
) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    missing text;
    run_id  bigint;
BEGIN
    IF goal IS NULL OR btrim(goal) = '' THEN
        RAISE EXCEPTION 'mod.agent: goal is required';
    END IF;
    IF scope IS NULL OR cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'mod.agent: scope must name at least one schema';
    END IF;
    SELECT string_agg(s, ', ') INTO missing FROM unnest(scope) s WHERE to_regnamespace(quote_ident(s)) IS NULL;
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'mod.agent: unknown schema(s): %', missing;
    END IF;
    INSERT INTO mod.agent_runs (goal, scope, model, max_steps, budget)
    VALUES (goal, scope, model, max_steps, coalesce(budget, '{}'))
    RETURNING id INTO run_id;
    PERFORM pg_notify('modelcall_agent', run_id::text);
    RETURN run_id;
END $$;

CREATE FUNCTION mod.agent_cancel(run_id bigint) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    st text;
BEGIN
    UPDATE mod.agent_runs r
       SET state = CASE WHEN r.state = 'queued' THEN 'cancelled' ELSE r.state END,
           stop_reason = CASE WHEN r.state = 'queued' THEN 'cancelled' ELSE r.stop_reason END,
           finished_at = CASE WHEN r.state = 'queued' THEN now() ELSE r.finished_at END,
           cancel_requested = r.state IN ('queued', 'running')
     WHERE r.id = run_id
    RETURNING r.state INTO st;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.agent_cancel: no run %', run_id;
    END IF;
    RETURN st;
END $$;

-- A readable trace of what the agent did.
CREATE FUNCTION mod.agent_trace(run_id bigint)
RETURNS TABLE (seq int, kind text, tool text, summary text, content jsonb, created_at timestamptz)
LANGUAGE sql STABLE AS $$
    SELECT s.seq, s.kind,
           CASE WHEN s.kind = 'tool_result' THEN s.content ->> 'name' END,
           CASE s.kind
               WHEN 'assistant' THEN concat_ws(' | ',
                   nullif(left(s.content ->> 'text', 200), ''),
                   (SELECT 'calls: ' || string_agg((c ->> 'name') || '(' || left(c ->> 'input', 120) || ')', ', ')
                      FROM jsonb_array_elements(s.content -> 'tool_calls') c))
               ELSE CASE WHEN (s.content ->> 'is_error')::boolean THEN 'ERROR: ' ELSE '' END
                    || left(s.content ->> 'content', 200)
           END,
           s.content - 'raw', s.created_at
      FROM mod.agent_steps s
     WHERE s.run_id = agent_trace.run_id
     ORDER BY s.seq;
$$;

-- Engine side: claim, heartbeat, record steps, finish. Every write checks the
-- lease token, so a worker that lost its lease cannot write.
CREATE FUNCTION mod.claim_agent_run(lease interval, worker_name text) RETURNS SETOF mod.agent_runs
LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY
    UPDATE mod.agent_runs r
       SET state = 'running', lease_token = gen_random_uuid(), lease_until = now() + lease,
           worker = worker_name, started_at = coalesce(r.started_at, now())
     WHERE r.id = (SELECT id FROM mod.agent_runs
                    WHERE (state = 'queued' OR (state = 'running' AND lease_until < now()))
                    ORDER BY created_at
                    LIMIT 1
                    FOR UPDATE SKIP LOCKED)
    RETURNING r.*;
END $$;

CREATE FUNCTION mod._agent_lease(run_id bigint, token uuid, lease interval) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
    cancel boolean;
BEGIN
    UPDATE mod.agent_runs r SET lease_until = now() + lease
     WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running'
    RETURNING r.cancel_requested INTO cancel;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    RETURN cancel;
END $$;

CREATE FUNCTION mod._agent_step(run_id bigint, token uuid, kind text, content jsonb,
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
           cost_usd = r.cost_usd + coalesce(_agent_step.cost_usd, 0)
     WHERE r.id = run_id;
    RETURN next_seq;
END $$;

CREATE FUNCTION mod._agent_finish(run_id bigint, token uuid, final_state text, reason text,
                                    summary text DEFAULT NULL, error text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE mod.agent_runs r
       SET state = final_state, stop_reason = reason, summary = _agent_finish.summary,
           error = _agent_finish.error, finished_at = now(), lease_token = NULL, lease_until = NULL
     WHERE r.id = run_id AND r.lease_token = token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Proposals
-- ----------------------------------------------------------------------------
CREATE TABLE mod.proposals (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id      bigint REFERENCES mod.agent_runs ON DELETE SET NULL,
    kind        text NOT NULL CHECK (kind IN ('comment')),
    target      text NOT NULL,
    payload     jsonb NOT NULL,
    rationale   text,
    evidence    jsonb,
    status      text NOT NULL DEFAULT 'proposed'
                    CHECK (status IN ('proposed', 'approved', 'rejected', 'applied', 'superseded', 'failed')),
    error       text,
    created_at  timestamptz NOT NULL DEFAULT now(),
    decided_by  text,
    decided_at  timestamptz,
    applied_at  timestamptz
);
COMMENT ON TABLE mod.proposals IS 'Changes proposed by the agent; nothing is applied until a reviewer approves and applies it';
COMMENT ON COLUMN mod.proposals.target IS 'What the proposal changes, e.g. table:sales.orders or column:sales.orders.total';
COMMENT ON COLUMN mod.proposals.payload IS 'Kind-specific. comment: object, schema, table, column, comment, before (the comment at proposal time)';
CREATE UNIQUE INDEX proposals_one_open_idx ON mod.proposals (kind, target) WHERE status IN ('proposed', 'approved');
CREATE INDEX proposals_run_idx ON mod.proposals (run_id);

CREATE TABLE mod.proposal_events (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    proposal_id bigint NOT NULL REFERENCES mod.proposals ON DELETE CASCADE,
    event       text NOT NULL,
    actor       text NOT NULL DEFAULT session_user,
    note        text,
    at          timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION mod._proposal_event(proposal_id bigint, event text, note text DEFAULT NULL) RETURNS void
LANGUAGE sql AS $$
    INSERT INTO mod.proposal_events (proposal_id, event, note) VALUES (proposal_id, event, note);
$$;

-- Resolves a comment proposal's object; NULL if it no longer exists.
CREATE FUNCTION mod._comment_target(payload jsonb, OUT rel regclass, OUT relkind "char", OUT current_comment text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    attnum int2;
BEGIN
    rel := to_regclass(format('%I.%I', payload ->> 'schema', payload ->> 'table'));
    IF rel IS NULL THEN
        RETURN;
    END IF;
    SELECT c.relkind INTO relkind FROM pg_class c WHERE c.oid = rel;
    IF payload ->> 'object' = 'column' THEN
        SELECT a.attnum INTO attnum FROM pg_attribute a
         WHERE a.attrelid = rel AND a.attname = payload ->> 'column' AND a.attnum > 0 AND NOT a.attisdropped;
        IF attnum IS NULL THEN
            rel := NULL;
            RETURN;
        END IF;
        current_comment := col_description(rel, attnum);
    ELSE
        current_comment := obj_description(rel, 'pg_class');
    END IF;
END $$;

CREATE FUNCTION mod._comment_sql(payload jsonb, relkind "char") RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN payload ->> 'object' = 'column' THEN
               format('COMMENT ON COLUMN %I.%I.%I IS %L', payload ->> 'schema', payload ->> 'table',
                      payload ->> 'column', payload ->> 'comment')
           ELSE
               format('COMMENT ON %s %I.%I IS %L',
                      CASE relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW'
                                   WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END,
                      payload ->> 'schema', payload ->> 'table', payload ->> 'comment')
           END;
$$;

-- Called by the engine for the agent's propose tool. Errors are returned to
-- the agent as tool errors.
CREATE FUNCTION mod._propose(run_id bigint, token uuid, kind text, payload jsonb,
                               rationale text DEFAULT NULL, evidence jsonb DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    run    mod.agent_runs;
    t      record;
    new_target text;
    pid    bigint;
    old    bigint;
BEGIN
    SELECT * INTO run FROM mod.agent_runs r WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    IF kind IS DISTINCT FROM 'comment' THEN
        RAISE EXCEPTION 'unknown proposal kind %; supported: comment', kind;
    END IF;

    IF payload ->> 'object' NOT IN ('table', 'column') OR payload ->> 'object' IS NULL THEN
        RAISE EXCEPTION 'payload.object must be "table" or "column"';
    END IF;
    IF payload ->> 'schema' IS NULL OR payload ->> 'table' IS NULL
       OR (payload ->> 'object' = 'column' AND payload ->> 'column' IS NULL) THEN
        RAISE EXCEPTION 'payload needs schema, table (and column for a column comment)';
    END IF;
    IF coalesce(btrim(payload ->> 'comment'), '') = '' THEN
        RAISE EXCEPTION 'payload.comment must be non-empty text';
    END IF;
    IF NOT (payload ->> 'schema') = ANY (run.scope) THEN
        RAISE EXCEPTION 'schema % is outside this run''s scope (%)', payload ->> 'schema', array_to_string(run.scope, ', ');
    END IF;
    IF mod.policy_level(payload ->> 'schema', payload ->> 'table', payload ->> 'column') = 'deny' THEN
        RAISE EXCEPTION 'no such object';
    END IF;
    t := mod._comment_target(payload);
    IF t.rel IS NULL THEN
        RAISE EXCEPTION 'no such object';
    END IF;
    IF t.current_comment IS NOT DISTINCT FROM payload ->> 'comment' THEN
        RAISE EXCEPTION 'that is already the current comment';
    END IF;

    payload := jsonb_build_object(
        'object', payload ->> 'object', 'schema', payload ->> 'schema', 'table', payload ->> 'table',
        'column', payload ->> 'column', 'comment', btrim(payload ->> 'comment'), 'before', t.current_comment);
    new_target := CASE WHEN payload ->> 'object' = 'column'
                   THEN format('column:%s.%s.%s', payload ->> 'schema', payload ->> 'table', payload ->> 'column')
                   ELSE format('table:%s.%s', payload ->> 'schema', payload ->> 'table') END;

    FOR old IN
        UPDATE mod.proposals p SET status = 'superseded'
         WHERE p.kind = $3 AND p.target = new_target AND p.status IN ('proposed', 'approved')
        RETURNING p.id
    LOOP
        PERFORM mod._proposal_event(old, 'superseded', format('by a proposal from run %s', run_id));
    END LOOP;

    INSERT INTO mod.proposals (run_id, kind, target, payload, rationale, evidence)
    VALUES (run_id, kind, new_target, payload, rationale, evidence)
    RETURNING id INTO pid;
    PERFORM mod._proposal_event(pid, 'proposed', format('run %s', run_id));
    RETURN pid;
END $$;

-- Reviewer API ---------------------------------------------------------------
CREATE FUNCTION mod.preview(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    p mod.proposals;
    t record;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.preview: no proposal %', proposal_id;
    END IF;
    t := mod._comment_target(p.payload);
    RETURN jsonb_build_object(
        'id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status,
        'before', p.payload -> 'before', 'after', p.payload -> 'comment',
        'current', t.current_comment,
        'stale', t.rel IS NULL OR t.current_comment IS DISTINCT FROM p.payload ->> 'before',
        'sql', CASE WHEN t.rel IS NOT NULL THEN mod._comment_sql(p.payload, t.relkind) END,
        'rationale', p.rationale, 'evidence', p.evidence);
END $$;

CREATE FUNCTION mod._decide(proposal_id bigint, from_status text[], to_status text, note text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    st text;
BEGIN
    UPDATE mod.proposals p
       SET status = to_status, decided_by = session_user, decided_at = now()
     WHERE p.id = proposal_id AND p.status = ANY (from_status)
    RETURNING p.status INTO st;
    IF NOT FOUND THEN
        SELECT p.status INTO st FROM mod.proposals p WHERE p.id = proposal_id;
        RAISE EXCEPTION 'proposal % is %, not %', proposal_id, coalesce(st, 'missing'), array_to_string(from_status, ' or ');
    END IF;
    PERFORM mod._proposal_event(proposal_id, to_status, note);
END $$;

CREATE FUNCTION mod.approve(proposal_id bigint, note text DEFAULT NULL) RETURNS void
LANGUAGE sql AS $$ SELECT mod._decide(proposal_id, ARRAY['proposed'], 'approved', note) $$;

CREATE FUNCTION mod.reject(proposal_id bigint, reason text DEFAULT NULL) RETURNS void
LANGUAGE sql AS $$ SELECT mod._decide(proposal_id, ARRAY['proposed', 'approved', 'failed'], 'rejected', reason) $$;

-- Applies an approved proposal with the caller's own privileges (COMMENT
-- needs ownership of the object). Refuses if the object changed since the
-- proposal was made, unless force. Returns the new status.
CREATE FUNCTION mod.apply(proposal_id bigint, force boolean DEFAULT false) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p mod.proposals;
    t record;
    stmt text;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.apply: no proposal %', proposal_id;
    END IF;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    BEGIN
        t := mod._comment_target(p.payload);
    EXCEPTION WHEN insufficient_privilege THEN
        UPDATE mod.proposals SET status = 'failed', error = SQLERRM || ' (apply as the object''s owner)' WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', SQLERRM);
        RETURN 'failed';
    END;
    IF t.rel IS NULL THEN
        UPDATE mod.proposals SET status = 'failed', error = 'the object no longer exists' WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', 'the object no longer exists');
        RETURN 'failed';
    END IF;
    IF t.current_comment IS DISTINCT FROM p.payload ->> 'before' AND NOT force THEN
        UPDATE mod.proposals SET status = 'failed',
               error = 'stale: the comment changed after the proposal was made; review mod.preview and apply with force => true'
         WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', 'stale');
        RETURN 'failed';
    END IF;
    stmt := mod._comment_sql(p.payload, t.relkind);
    BEGIN
        EXECUTE stmt;
    EXCEPTION WHEN insufficient_privilege THEN
        UPDATE mod.proposals SET status = 'failed', error = SQLERRM || ' (apply as the object''s owner)' WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', SQLERRM);
        RETURN 'failed';
    END;
    UPDATE mod.proposals SET status = 'applied', applied_at = now(), error = NULL WHERE id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied', stmt);
    RETURN 'applied';
END $$;

CREATE FUNCTION mod.approve_run(run_id bigint, note text DEFAULT NULL) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    pid bigint;
    n   int := 0;
BEGIN
    FOR pid IN SELECT id FROM mod.proposals p WHERE p.run_id = approve_run.run_id AND p.status = 'proposed' ORDER BY id LOOP
        PERFORM mod.approve(pid, note);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

CREATE FUNCTION mod.apply_run(run_id bigint)
RETURNS TABLE (proposal_id bigint, target text, status text)
LANGUAGE plpgsql AS $$
DECLARE
    pid bigint;
BEGIN
    FOR pid IN SELECT id FROM mod.proposals p WHERE p.run_id = apply_run.run_id AND p.status = 'approved' ORDER BY id LOOP
        proposal_id := pid;
        status := mod.apply(pid);
        SELECT p.target INTO target FROM mod.proposals p WHERE p.id = pid;
        RETURN NEXT;
    END LOOP;
END $$;

CREATE VIEW mod.agent_status AS
SELECT r.id, r.state, r.stop_reason, r.goal, r.scope, r.model, r.steps, r.max_steps,
       r.input_tokens, r.output_tokens, r.cost_usd,
       (SELECT count(*) FROM mod.proposals p WHERE p.run_id = r.id) AS proposals,
       r.summary, r.error, r.created_by, r.created_at, r.started_at, r.finished_at
  FROM mod.agent_runs r;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
-- Restore what 0002 grants to PUBLIC for capture triggers.
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text) TO PUBLIC;

GRANT SELECT ON mod.policies, mod.agent_runs, mod.agent_status, mod.proposals, mod.proposal_events TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.policy_level(text, text, text), mod.agent_trace(bigint), mod.preview(bigint),
                          mod._comment_target(jsonb), mod._comment_sql(jsonb, "char")
TO modelcall_user;

GRANT INSERT, UPDATE, DELETE ON mod.policies TO modelcall_admin;
GRANT INSERT, UPDATE ON mod.agent_runs TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.set_policy(text, text), mod._grant_agent(text),
                          mod.agent(text, text[], text, int, jsonb), mod.agent_cancel(bigint)
TO modelcall_admin;

GRANT UPDATE ON mod.proposals TO modelcall_reviewer;
GRANT INSERT ON mod.proposal_events TO modelcall_reviewer;
GRANT EXECUTE ON FUNCTION mod.approve(bigint, text), mod.reject(bigint, text), mod.apply(bigint, boolean),
                          mod.approve_run(bigint, text), mod.apply_run(bigint),
                          mod._decide(bigint, text[], text, text), mod._proposal_event(bigint, text, text)
TO modelcall_reviewer;

GRANT SELECT, UPDATE ON mod.agent_runs TO modelcall_engine;
GRANT SELECT, INSERT ON mod.agent_steps TO modelcall_engine;
GRANT SELECT, INSERT, UPDATE ON mod.proposals TO modelcall_engine;
GRANT INSERT ON mod.proposal_events TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.claim_agent_run(interval, text), mod._agent_lease(bigint, uuid, interval),
                          mod._agent_step(bigint, uuid, text, jsonb, int, int, numeric),
                          mod._agent_finish(bigint, uuid, text, text, text, text),
                          mod._propose(bigint, uuid, text, jsonb, text, jsonb),
                          mod._proposal_event(bigint, text, text), mod._comment_target(jsonb),
                          mod.policy_level(text, text, text)
TO modelcall_engine;

-- The agent's tools run as modelcall_agent: catalog and policy lookups, plus
-- value-free statistics. Table data only where mod.set_policy granted it.
GRANT SELECT ON mod.policies TO modelcall_agent;
GRANT EXECUTE ON FUNCTION mod.policy_level(text, text, text), mod._column_stats(regclass, text) TO modelcall_agent;

INSERT INTO mod.migrations (id) VALUES ('0003_agent');
