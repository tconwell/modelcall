-- ============================================================================
-- modelcall tasks over tables (milestone 2).
--
-- mod.attach binds a task to a table. Triggers enqueue inserted rows and
-- rows whose input changed into mod.work; the engine's worker claims work in
-- short transactions, calls the model outside any transaction, and writes the
-- result back only if the source row still has the input it processed.
-- Delivery is at-least-once; result writes are idempotent. No extensions.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Tables
-- ----------------------------------------------------------------------------
CREATE TABLE mod.attachments (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    task                text NOT NULL REFERENCES mod.tasks (name),
    source              regclass NOT NULL,
    key_columns         text[] NOT NULL,
    input               text NOT NULL,
    output_column       text,
    output_table        regclass,
    watch               boolean NOT NULL,
    budget              jsonb NOT NULL DEFAULT '{}',
    state               text NOT NULL DEFAULT 'active' CHECK (state IN ('active', 'paused')),
    paused_reason       text,
    spent_calls         bigint NOT NULL DEFAULT 0,
    spent_input_tokens  bigint NOT NULL DEFAULT 0,
    spent_output_tokens bigint NOT NULL DEFAULT 0,
    spent_usd           numeric NOT NULL DEFAULT 0,
    created_at          timestamptz NOT NULL DEFAULT now(),
    created_by          text NOT NULL DEFAULT current_user,
    UNIQUE (task, source),
    CHECK ((output_column IS NULL) <> (output_table IS NULL))
);
COMMENT ON TABLE mod.attachments IS 'A task bound to a table: input expression, output column or side table, budget and spend';
COMMENT ON COLUMN mod.attachments.input IS 'SQL expression over the source row''s columns (by bare name), cast to text';
COMMENT ON COLUMN mod.attachments.budget IS 'Caps on cumulative spend: max_calls, max_tokens, max_usd (needs params.pricing on the model profile)';
COMMENT ON COLUMN mod.attachments.spent_calls IS 'Model calls made (cache hits are free and not counted)';

CREATE TABLE mod.jobs (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    attachment_id bigint NOT NULL REFERENCES mod.attachments ON DELETE CASCADE,
    kind          text NOT NULL CHECK (kind IN ('backfill', 'watch')),
    calls         bigint NOT NULL DEFAULT 0,
    cache_hits    bigint NOT NULL DEFAULT 0,
    input_tokens  bigint NOT NULL DEFAULT 0,
    output_tokens bigint NOT NULL DEFAULT 0,
    cost_usd      numeric NOT NULL DEFAULT 0,
    created_at    timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE mod.jobs IS 'Runs of an attachment: one per backfill, plus one long-lived job for trigger-enqueued rows';
CREATE UNIQUE INDEX jobs_one_watch_idx ON mod.jobs (attachment_id) WHERE kind = 'watch';

-- One row per (attachment, source row), reused when the row changes again.
CREATE TABLE mod.work (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    attachment_id bigint NOT NULL REFERENCES mod.attachments ON DELETE CASCADE,
    job_id        bigint NOT NULL REFERENCES mod.jobs ON DELETE CASCADE,
    source_key    jsonb NOT NULL,
    input_hash    text NOT NULL,
    state         text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'running', 'done', 'failed')),
    outcome       text CHECK (outcome IN ('ok', 'abstain', 'skipped', 'invalid', 'refused', 'error')),
    attempts      int NOT NULL DEFAULT 0,
    available_at  timestamptz NOT NULL DEFAULT now(),
    lease_token   uuid,
    lease_until   timestamptz,
    worker        text,
    task_version  int,
    call_id       bigint,
    error_code    text,
    error         text,
    enqueued_at   timestamptz NOT NULL DEFAULT now(),
    updated_at    timestamptz NOT NULL DEFAULT now(),
    UNIQUE (attachment_id, source_key)
);
COMMENT ON TABLE mod.work IS 'Claimable work items: one per source row of an attachment, with lease, attempts and input fingerprint';
COMMENT ON COLUMN mod.work.input_hash IS 'Fingerprint of the input the item was enqueued (or claimed) with; results are written only if the source row still matches';
COMMENT ON COLUMN mod.work.outcome IS 'ok | abstain | skipped (input was NULL) | invalid | refused | error';

CREATE INDEX work_pending_idx ON mod.work (attachment_id, available_at) WHERE state = 'pending';
CREATE INDEX work_running_idx ON mod.work (attachment_id, lease_until) WHERE state = 'running';
CREATE INDEX work_job_idx ON mod.work (job_id);
CREATE INDEX work_lease_token_idx ON mod.work (lease_token) WHERE lease_token IS NOT NULL;

-- ----------------------------------------------------------------------------
-- SQL-building helpers. Every dynamic statement evaluates the input
-- expression over the source (or a transition table) aliased as modelcall_rows.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._fp(input text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT coalesce(encode(sha256(convert_to(input, 'UTF8')), 'hex'), 'null');
$$;
COMMENT ON FUNCTION mod._fp(text) IS 'Input fingerprint used to detect changed source rows';

-- jsonb_build_object('id', alias."id", ...): the source key as jsonb
CREATE FUNCTION mod._key_json(cols text[], alias text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT 'jsonb_build_object(' || string_agg(format('%L, %I.%I', c, alias, c), ', ' ORDER BY i) || ')'
      FROM unnest(cols) WITH ORDINALITY u(c, i);
$$;

-- (alias."id", ...) = (the same columns of the key held in key_expr), typed by the source's columns
CREATE FUNCTION mod._key_match(cols text[], source regclass, alias text, key_expr text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT format('(%s) = (SELECT %s FROM jsonb_populate_record(NULL::%s, %s) modelcall_key)',
                  string_agg(format('%I.%I', alias, c), ', ' ORDER BY i),
                  string_agg(format('modelcall_key.%I', c), ', ' ORDER BY i),
                  source, key_expr)
      FROM unnest(cols) WITH ORDINALITY u(c, i);
$$;

-- An expression converting the jsonb expression `val` to type `typ`
CREATE FUNCTION mod._from_json(typ regtype, val text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t pg_type;
BEGIN
    SELECT * INTO t FROM pg_type WHERE oid = typ;
    IF t.typtype = 'd' THEN
        RETURN format('(%s)::%s', mod._from_json(t.typbasetype, val), typ);
    ELSIF typ IN ('jsonb'::regtype, 'json'::regtype) THEN
        RETURN format('(%s)::%s', val, typ);
    ELSIF t.typtype = 'c' THEN
        RETURN format('jsonb_populate_record(NULL::%s, %s)', typ, val);
    ELSIF t.typcategory = 'A' AND t.typelem <> 0 THEN
        RETURN format('ARRAY(SELECT jsonb_array_elements_text(%s))::%s', val, typ);
    END IF;
    RETURN format('(%s #>> ''{}'')::%s', val, typ);
END $$;

CREATE FUNCTION mod._attachment(task text, source regclass) RETURNS mod.attachments
LANGUAGE plpgsql STABLE AS $$
DECLARE
    a mod.attachments;
BEGIN
    SELECT * INTO a FROM mod.attachments x WHERE x.task = _attachment.task AND x.source = _attachment.source;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'modelcall: task % is not attached to %', task, source;
    END IF;
    RETURN a;
END $$;

-- ----------------------------------------------------------------------------
-- Capture: statement-level triggers on the source enqueue changed rows.
--
-- The trigger function runs as the writing user and evaluates the input
-- expression over the transition tables; only mod._enqueue (SECURITY
-- DEFINER) touches mod.work. Arguments: attachment id, input expression,
-- key expression.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._capture() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    attachment text := TG_ARGV[0];
    input      text := TG_ARGV[1];
    key        text := TG_ARGV[2];
    changed    jsonb;
    removed    jsonb;
BEGIN
    -- The worker writing this attachment's results must not re-enqueue them.
    IF current_setting('mod.applying', true) = attachment THEN
        RETURN NULL;
    END IF;
    IF TG_OP = 'INSERT' THEN
        EXECUTE format('SELECT jsonb_agg(jsonb_build_array(%s, mod._fp((%s)::text))) FROM modelcall_rows',
                       key, input)
           INTO changed;
    ELSIF TG_OP = 'UPDATE' THEN
        -- Only rows whose input fingerprint changed (writes to other columns are ignored)
        EXECUTE format($q$
            WITH n AS (SELECT %1$s AS k, mod._fp((%2$s)::text) AS fp FROM modelcall_rows),
                 o AS (SELECT %1$s AS k, mod._fp((%2$s)::text) AS fp FROM modelcall_old AS modelcall_rows)
            SELECT (SELECT jsonb_agg(jsonb_build_array(n.k, n.fp))
                      FROM n LEFT JOIN o ON o.k = n.k
                     WHERE o.fp IS DISTINCT FROM n.fp),
                   (SELECT jsonb_agg(o.k) FROM o WHERE NOT EXISTS (SELECT FROM n WHERE n.k = o.k))
        $q$, key, input) INTO changed, removed;
    ELSE
        EXECUTE format('SELECT jsonb_agg(%s) FROM modelcall_old AS modelcall_rows', key) INTO removed;
    END IF;
    IF changed IS NOT NULL OR removed IS NOT NULL THEN
        PERFORM mod._enqueue(attachment::bigint, changed, removed);
    END IF;
    RETURN NULL;
END $$;

-- changed: [[key, input_hash], ...]; removed: [key, ...]
CREATE FUNCTION mod._enqueue(attachment bigint, changed jsonb, removed jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    a   mod.attachments;
    job bigint;
BEGIN
    -- Only modelcall's triggers call this. A forged call can at most make the
    -- worker re-check real rows of an attachment.
    IF pg_trigger_depth() = 0 THEN
        RAISE EXCEPTION 'mod._enqueue is called only by modelcall triggers';
    END IF;
    SELECT * INTO a FROM mod.attachments WHERE id = attachment;
    IF NOT FOUND THEN
        RETURN;  -- detached concurrently
    END IF;

    IF removed IS NOT NULL THEN
        DELETE FROM mod.work w
         USING jsonb_array_elements(removed) r(k)
         WHERE w.attachment_id = attachment AND w.source_key = r.k;
        IF a.output_table IS NOT NULL THEN
            EXECUTE format('DELETE FROM %s AS modelcall_rows USING jsonb_array_elements($1) r(k) WHERE %s',
                           a.output_table, mod._key_match(a.key_columns, a.source, 'modelcall_rows', 'r.k'))
              USING removed;
        END IF;
    END IF;

    IF changed IS NOT NULL THEN
        SELECT id INTO job FROM mod.jobs WHERE attachment_id = attachment AND kind = 'watch';
        IF job IS NULL THEN
            INSERT INTO mod.jobs (attachment_id, kind) VALUES (attachment, 'watch') RETURNING id INTO job;
        END IF;
        INSERT INTO mod.work AS w (attachment_id, job_id, source_key, input_hash)
        SELECT attachment, job, c -> 0, c ->> 1 FROM jsonb_array_elements(changed) c
        ON CONFLICT (attachment_id, source_key) DO UPDATE
           SET job_id = EXCLUDED.job_id, input_hash = EXCLUDED.input_hash, state = 'pending',
               attempts = 0, available_at = now(), lease_token = NULL, lease_until = NULL,
               outcome = NULL, error_code = NULL, error = NULL, enqueued_at = now(), updated_at = now()
         WHERE w.input_hash IS DISTINCT FROM EXCLUDED.input_hash;
        PERFORM pg_notify('modelcall_work', attachment::text);
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Attach / detach / backfill
-- ----------------------------------------------------------------------------

-- Enqueue rows of an attachment that have no current result: new rows, rows
-- whose input changed since it was processed, and failed rows. With
-- reprocess => true, every row. Returns the number of rows enqueued.
CREATE FUNCTION mod.backfill(task text, source regclass, reprocess boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    a   mod.attachments := mod._attachment(task, source);
    job bigint;
    n   bigint;
BEGIN
    INSERT INTO mod.jobs (attachment_id, kind) VALUES (a.id, 'backfill') RETURNING id INTO job;
    EXECUTE format($q$
        INSERT INTO mod.work AS w (attachment_id, job_id, source_key, input_hash)
        SELECT $1, $2, %s, mod._fp((%s)::text) FROM %s AS modelcall_rows
        ON CONFLICT (attachment_id, source_key) DO UPDATE
           SET job_id = EXCLUDED.job_id, input_hash = EXCLUDED.input_hash, state = 'pending',
               attempts = 0, available_at = now(), lease_token = NULL, lease_until = NULL,
               outcome = NULL, error_code = NULL, error = NULL, enqueued_at = now(), updated_at = now()
         WHERE $3 OR w.state = 'failed' OR w.input_hash IS DISTINCT FROM EXCLUDED.input_hash
    $q$, mod._key_json(a.key_columns, 'modelcall_rows'), a.input, a.source)
      USING a.id, job, reprocess;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n = 0 THEN
        DELETE FROM mod.jobs WHERE id = job;
    ELSE
        PERFORM pg_notify('modelcall_work', a.id::text);
    END IF;
    RETURN n;
END $$;

CREATE FUNCTION mod.attach(
    task   text,
    source regclass,
    input  text,
    output text,
    watch  boolean DEFAULT true,
    budget jsonb   DEFAULT '{}'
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
BEGIN
    IF NOT EXISTS (SELECT FROM mod.tasks t WHERE t.name = attach.task) THEN
        RAISE EXCEPTION 'mod.attach: unknown task %', task;
    END IF;
    SELECT * INTO rel FROM pg_class WHERE oid = source;
    IF rel.relkind IS DISTINCT FROM 'r' THEN
        RAISE EXCEPTION 'mod.attach: % is not a table', source;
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

    INSERT INTO mod.attachments (task, source, key_columns, input, output_column, output_table, watch, budget)
    VALUES (task, source, keys, input, CASE WHEN side IS NULL THEN output END, side, watch, budget)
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

-- Stops processing and removes the triggers, jobs and work items. Results
-- already written (the output column or side table) are kept.
CREATE FUNCTION mod.detach(task text, source regclass) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    a mod.attachments := mod._attachment(task, source);
    op text;
BEGIN
    FOREACH op IN ARRAY ARRAY['insert', 'update', 'delete'] LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', format('modelcall_%s_%s', a.id, op), a.source);
    END LOOP;
    DELETE FROM mod.attachments WHERE id = a.id;
END $$;

CREATE FUNCTION mod.pause(task text, source regclass) RETURNS void
LANGUAGE sql AS $$
    UPDATE mod.attachments SET state = 'paused', paused_reason = 'paused by ' || current_user
     WHERE id = (mod._attachment(pause.task, pause.source)).id;
$$;

-- Resumes processing; pass a new budget to raise a cap that was reached.
-- Budgets cap cumulative spend, so the new caps must exceed what was spent.
CREATE FUNCTION mod.resume(task text, source regclass, budget jsonb DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    a mod.attachments := mod._attachment(task, source);
BEGIN
    IF budget IS NOT NULL AND (jsonb_typeof(budget) <> 'object' OR EXISTS (
           SELECT FROM jsonb_each(budget) b
            WHERE b.key NOT IN ('max_calls', 'max_tokens', 'max_usd')
               OR jsonb_typeof(b.value) <> 'number' OR (b.value #>> '{}')::numeric <= 0)) THEN
        RAISE EXCEPTION 'mod.resume: budget takes positive numbers for max_calls, max_tokens and max_usd';
    END IF;
    UPDATE mod.attachments x
       SET state = 'active', paused_reason = NULL, budget = coalesce(resume.budget, x.budget)
     WHERE x.id = a.id;
    PERFORM pg_notify('modelcall_work', a.id::text);
END $$;

-- ----------------------------------------------------------------------------
-- Worker protocol (called by the engine; see modelcall/worker.py)
-- ----------------------------------------------------------------------------

-- Why an attachment may not make more calls, or NULL.
CREATE FUNCTION mod._budget_exhausted(a mod.attachments) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE
        WHEN (a.budget ->> 'max_calls')::numeric <= a.spent_calls
            THEN format('budget: max_calls %s reached', a.budget ->> 'max_calls')
        WHEN (a.budget ->> 'max_tokens')::numeric <= a.spent_input_tokens + a.spent_output_tokens
            THEN format('budget: max_tokens %s reached', a.budget ->> 'max_tokens')
        WHEN (a.budget ->> 'max_usd')::numeric <= a.spent_usd
            THEN format('budget: max_usd %s reached', a.budget ->> 'max_usd')
    END;
$$;

-- Removes the work item and any side-table result of a source row that no longer exists.
CREATE FUNCTION mod._forget(a mod.attachments, work_id bigint, key jsonb) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM mod.work WHERE id = work_id;
    IF a.output_table IS NOT NULL THEN
        EXECUTE format('DELETE FROM %s AS modelcall_rows WHERE %s',
                       a.output_table, mod._key_match(a.key_columns, a.source, 'modelcall_rows', '$1'))
          USING key;
    END IF;
END $$;

-- Claims up to batch_size items across active attachments, in one short
-- transaction. Returns each item with its current input; the caller commits
-- (autocommit) before calling any model. Items whose source row is gone are
-- dropped here. Expired leases are reclaimed; items whose lease expired
-- max_attempts times fail.
CREATE FUNCTION mod.claim_work(
    batch_size   int      DEFAULT 50,
    lease        interval DEFAULT '5 minutes',
    worker       text     DEFAULT NULL,
    max_attempts int      DEFAULT 5
) RETURNS TABLE (work_id bigint, attachment_id bigint, task text, input text, input_hash text, lease_token uuid)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    token     uuid := gen_random_uuid();
    a         mod.attachments;
    remaining int := batch_size;
    want      bigint;
    got       bigint;
    in_flight bigint;
    reason    text;
    r         record;
BEGIN
    UPDATE mod.work w
       SET state = 'failed', outcome = 'error', error_code = 'lease_expired',
           error = format('the lease expired %s times without a result', w.attempts),
           lease_token = NULL, lease_until = NULL, updated_at = now()
     WHERE w.state = 'running' AND w.lease_until < now() AND w.attempts >= claim_work.max_attempts;

    FOR a IN
        SELECT x.* FROM mod.attachments x
         WHERE x.state = 'active' AND EXISTS (SELECT FROM pg_class c WHERE c.oid = x.source)
         ORDER BY random()
    LOOP
        EXIT WHEN remaining <= 0;
        want := remaining;
        reason := mod._budget_exhausted(a);
        IF reason IS NULL AND a.budget ? 'max_calls' THEN
            -- Never have more calls in flight than the call budget has left.
            SELECT count(*) INTO in_flight FROM mod.work w
             WHERE w.attachment_id = a.id AND w.state = 'running' AND w.lease_until >= now();
            want := least(want, (a.budget ->> 'max_calls')::numeric - a.spent_calls - in_flight);
        END IF;
        IF reason IS NOT NULL THEN
            UPDATE mod.attachments x SET state = 'paused', paused_reason = reason
             WHERE x.id = a.id AND x.state = 'active'
               AND EXISTS (SELECT FROM mod.work w WHERE w.attachment_id = a.id AND w.state = 'pending');
            CONTINUE;
        END IF;
        CONTINUE WHEN want <= 0;

        -- Expired leases first, then pending items in order of availability.
        WITH c AS (
            SELECT w.id FROM mod.work w
             WHERE w.attachment_id = a.id AND w.state = 'running' AND w.lease_until < now()
             ORDER BY w.lease_until LIMIT want
             FOR UPDATE SKIP LOCKED)
        UPDATE mod.work w
           SET attempts = w.attempts + 1, lease_token = token, lease_until = now() + claim_work.lease,
               worker = claim_work.worker, updated_at = now()
          FROM c WHERE w.id = c.id;
        GET DIAGNOSTICS got = ROW_COUNT;
        IF got < want THEN
            WITH c AS (
                SELECT w.id FROM mod.work w
                 WHERE w.attachment_id = a.id AND w.state = 'pending' AND w.available_at <= now()
                 ORDER BY w.available_at LIMIT want - got
                 FOR UPDATE SKIP LOCKED)
            UPDATE mod.work w
               SET state = 'running', attempts = w.attempts + 1, lease_token = token,
                   lease_until = now() + claim_work.lease, worker = claim_work.worker, updated_at = now()
              FROM c WHERE w.id = c.id;
        END IF;

        FOR r IN EXECUTE format($q$
            SELECT w.id, w.source_key, w.input_hash AS stored, s.found, s.input
              FROM mod.work w
              LEFT JOIN LATERAL (SELECT true AS found, (%s)::text AS input
                                   FROM %s AS modelcall_rows WHERE %s) s ON true
             WHERE w.lease_token = $1 AND w.attachment_id = $2
             ORDER BY w.id
        $q$, a.input, a.source, mod._key_match(a.key_columns, a.source, 'modelcall_rows', 'w.source_key'))
          USING token, a.id
        LOOP
            IF r.found IS NULL THEN
                PERFORM mod._forget(a, r.id, r.source_key);
                CONTINUE;
            END IF;
            remaining := remaining - 1;
            work_id := r.id;
            attachment_id := a.id;
            task := a.task;
            input := r.input;
            input_hash := mod._fp(r.input);
            lease_token := token;
            IF input_hash <> r.stored THEN
                UPDATE mod.work w SET input_hash = claim_work.input_hash WHERE w.id = r.id;
            END IF;
            RETURN NEXT;
        END LOOP;
    END LOOP;
END $$;

-- Extends the lease of every item claimed with `token` that is still held.
CREATE FUNCTION mod.heartbeat(token uuid, lease interval DEFAULT '5 minutes') RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    n int;
BEGIN
    UPDATE mod.work SET lease_until = now() + lease
     WHERE lease_token = token AND state = 'running';
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Returns claimed items to the queue without counting the attempt (graceful shutdown).
CREATE FUNCTION mod.release_work(token uuid) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    n int;
BEGIN
    UPDATE mod.work
       SET state = 'pending', attempts = greatest(attempts - 1, 0), lease_token = NULL,
           lease_until = NULL, available_at = now(), updated_at = now()
     WHERE lease_token = token AND state = 'running';
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Writes one result to the output column or side table.
CREATE FUNCTION mod._write_output(a mod.attachments, key jsonb, status text, value jsonb,
                                    call_id bigint, task_version int) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    typ regtype;
    conv text;
    match text := mod._key_match(a.key_columns, a.source, 'modelcall_rows', '$1');
BEGIN
    IF status <> 'ok' THEN
        value := NULL;  -- abstain, or skipped because the input was NULL
    END IF;
    IF a.output_column IS NOT NULL THEN
        SELECT atttypid INTO typ FROM pg_attribute
         WHERE attrelid = a.source AND attname = a.output_column AND NOT attisdropped;
        conv := format('CASE WHEN $2 IS NULL OR $2 = ''null''::jsonb THEN NULL ELSE %s END',
                       mod._from_json(typ, '$2'));
        EXECUTE format('UPDATE %s AS modelcall_rows SET %I = %s WHERE %s%s',
                       a.source, a.output_column, conv, match,
                       CASE WHEN status = 'skipped' THEN format(' AND %I IS NOT NULL', a.output_column) ELSE '' END)
          USING key, value;
    ELSIF status = 'skipped' THEN
        EXECUTE format('DELETE FROM %s AS modelcall_rows WHERE %s', a.output_table, match) USING key;
    ELSE
        SELECT atttypid INTO typ FROM pg_attribute
         WHERE attrelid = a.output_table AND attname = 'value' AND NOT attisdropped;
        conv := format('CASE WHEN $2 IS NULL OR $2 = ''null''::jsonb THEN NULL ELSE %s END',
                       mod._from_json(typ, '$2'));
        EXECUTE format($q$
            INSERT INTO %1$s AS modelcall_rows (%2$s, value, outcome, task_version, call_id, updated_at)
            SELECT %3$s, %4$s, $3, $4, $5, now() FROM jsonb_populate_record(NULL::%5$s, $1) modelcall_key
            ON CONFLICT (%2$s) DO UPDATE
               SET value = EXCLUDED.value, outcome = EXCLUDED.outcome, task_version = EXCLUDED.task_version,
                   call_id = EXCLUDED.call_id, updated_at = EXCLUDED.updated_at
        $q$, a.output_table,
             (SELECT string_agg(format('%I', c), ', ') FROM unnest(a.key_columns) c),
             (SELECT string_agg(format('modelcall_key.%I', c), ', ') FROM unnest(a.key_columns) c),
             conv, a.source)
          USING key, value, status, task_version, call_id;
    END IF;
END $$;

-- Applies one result. Returns what happened: done | retry | failed | stale |
-- lost (lease no longer held) | deleted.
--
-- Lock order is source row, then work row, the same order as a user's write
-- (row, then the capture trigger's upsert), so the two cannot deadlock.
CREATE FUNCTION mod._apply_result(token uuid, r jsonb, retry_base interval, max_attempts int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    item    bigint := (r ->> 'id')::bigint;
    w       mod.work;
    a       mod.attachments;
    status  text := r ->> 'status';
    cur_fp  text;
    n       int;
BEGIN
    SELECT * INTO w FROM mod.work WHERE id = item;
    IF NOT FOUND OR w.lease_token IS DISTINCT FROM token OR w.state <> 'running' THEN
        RETURN 'lost';
    END IF;
    SELECT * INTO a FROM mod.attachments WHERE id = w.attachment_id;
    PERFORM set_config('mod.applying', a.id::text, true);

    -- The source row as it is now; locked when the result goes into it.
    EXECUTE format('SELECT mod._fp((%s)::text) FROM %s AS modelcall_rows WHERE %s%s',
                   a.input, a.source, mod._key_match(a.key_columns, a.source, 'modelcall_rows', '$1'),
                   CASE WHEN a.output_column IS NOT NULL THEN ' FOR UPDATE' ELSE '' END)
       INTO cur_fp USING w.source_key;
    GET DIAGNOSTICS n = ROW_COUNT;

    SELECT * INTO w FROM mod.work
     WHERE id = item AND lease_token = token AND state = 'running' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'lost';  -- re-enqueued by a source change, reclaimed after lease expiry, or detached
    END IF;
    IF n = 0 THEN
        PERFORM mod._forget(a, w.id, w.source_key);
        RETURN 'deleted';
    END IF;
    IF cur_fp IS DISTINCT FROM r ->> 'input_hash' THEN
        -- The input changed and no trigger re-enqueued it (watch off): process it again.
        UPDATE mod.work
           SET state = 'pending', input_hash = cur_fp, available_at = now(), lease_token = NULL,
               lease_until = NULL, updated_at = now()
         WHERE id = item;
        RETURN 'stale';
    END IF;

    IF status IN ('ok', 'abstain', 'skipped') THEN
        BEGIN
            PERFORM mod._write_output(a, w.source_key, status, r -> 'output',
                                        (r ->> 'call_id')::bigint, (r ->> 'task_version')::int);
        EXCEPTION WHEN OTHERS THEN
            UPDATE mod.work
               SET state = 'failed', outcome = 'invalid', error_code = 'apply_error', error = SQLERRM,
                   call_id = (r ->> 'call_id')::bigint, task_version = (r ->> 'task_version')::int,
                   lease_token = NULL, lease_until = NULL, updated_at = now()
             WHERE id = item;
            RETURN 'failed';
        END;
        UPDATE mod.work
           SET state = 'done', outcome = status, error_code = NULL, error = NULL,
               call_id = (r ->> 'call_id')::bigint, task_version = (r ->> 'task_version')::int,
               lease_token = NULL, lease_until = NULL, updated_at = now()
         WHERE id = item;
        RETURN 'done';
    END IF;

    IF status = 'error' AND coalesce((r ->> 'retryable')::boolean, false) AND w.attempts < max_attempts THEN
        UPDATE mod.work
           SET state = 'pending', outcome = 'error', error_code = r ->> 'error_code', error = r ->> 'error',
               call_id = (r ->> 'call_id')::bigint, lease_token = NULL, lease_until = NULL,
               available_at = now() + least(interval '1 hour', retry_base * 2 ^ (w.attempts - 1))
                                      * (0.5 + random()),
               updated_at = now()
         WHERE id = item;
        RETURN 'retry';
    END IF;

    UPDATE mod.work
       SET state = 'failed', outcome = CASE WHEN status IN ('invalid', 'refused') THEN status ELSE 'error' END,
           error_code = r ->> 'error_code', error = r ->> 'error',
           call_id = (r ->> 'call_id')::bigint, task_version = (r ->> 'task_version')::int,
           lease_token = NULL, lease_until = NULL, updated_at = now()
     WHERE id = item;
    RETURN 'failed';
END $$;

-- Adds a call's tokens and cost to its attachment and job (whatever became of
-- the result: the call was made and paid for).
CREATE FUNCTION mod._account(attachment bigint, job bigint, call_id bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    c       record;
    cost    numeric;
BEGIN
    SELECT k.input_tokens, k.output_tokens, k.cached_from IS NOT NULL AS cached, m.params -> 'pricing' AS pricing
      INTO c
      FROM mod.calls k LEFT JOIN mod.models m ON m.name = k.model
     WHERE k.id = call_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    cost := (coalesce(c.input_tokens, 0) * coalesce((c.pricing ->> 'input_per_mtok')::numeric, 0)
           + coalesce(c.output_tokens, 0) * coalesce((c.pricing ->> 'output_per_mtok')::numeric, 0)) / 1e6;
    UPDATE mod.attachments
       SET spent_calls = spent_calls + (NOT c.cached)::int,
           spent_input_tokens = spent_input_tokens + coalesce(c.input_tokens, 0),
           spent_output_tokens = spent_output_tokens + coalesce(c.output_tokens, 0),
           spent_usd = spent_usd + cost
     WHERE id = attachment;
    UPDATE mod.jobs
       SET calls = calls + (NOT c.cached)::int, cache_hits = cache_hits + c.cached::int,
           input_tokens = input_tokens + coalesce(c.input_tokens, 0),
           output_tokens = output_tokens + coalesce(c.output_tokens, 0),
           cost_usd = cost_usd + cost
     WHERE id = job;
END $$;

-- Applies a batch of results, committing after each item so a write never
-- waits on locks held for other items. Call it outside a transaction block.
-- results: [{id, attachment_id, input_hash, status, output, error_code, error,
--            call_id, task_version, retryable}, ...]
-- Commits are asynchronous: a crash can only lose completions, and lost
-- completions are redone from the cache when their leases expire.
CREATE PROCEDURE mod.complete_work(
    token        uuid,
    results      jsonb,
    retry_base   interval DEFAULT '10 seconds',
    max_attempts int      DEFAULT 5
)
LANGUAGE plpgsql AS $$
DECLARE
    r   jsonb;
    job bigint;
BEGIN
    FOR r IN SELECT value FROM jsonb_array_elements(results) LOOP
        PERFORM set_config('synchronous_commit', 'off', true);
        SELECT w.job_id INTO job FROM mod.work w WHERE w.id = (r ->> 'id')::bigint;
        PERFORM mod._apply_result(token, r, retry_base, max_attempts);
        IF r ->> 'call_id' IS NOT NULL THEN
            PERFORM mod._account((r ->> 'attachment_id')::bigint, job, (r ->> 'call_id')::bigint);
        END IF;
        COMMIT;
    END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Observability and planning
-- ----------------------------------------------------------------------------
CREATE VIEW mod.job_status AS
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
       round(j.cost_usd, 6)                                    AS cost_usd,
       a.budget,
       (array_agg(w.error_code || ': ' || w.error ORDER BY w.updated_at DESC)
            FILTER (WHERE w.error IS NOT NULL))[1]             AS last_error,
       j.created_at                                            AS started_at,
       max(w.updated_at)                                       AS updated_at
  FROM mod.jobs j
  JOIN mod.attachments a ON a.id = j.attachment_id
  LEFT JOIN mod.work w ON w.job_id = j.id
 GROUP BY j.id, a.id;
COMMENT ON VIEW mod.job_status IS 'Progress, spend and errors per job';

-- Dry-run estimate of what processing every row of `source` with `task`
-- would cost. `input` defaults to the attachment's input expression. Output
-- tokens come from the task's past calls when there are any, otherwise from
-- a heuristic on the output schema. Cache hits would make it cheaper.
CREATE FUNCTION mod.estimate(task text, source regclass, input text DEFAULT NULL)
RETURNS TABLE (rows bigint, input_tokens bigint, output_tokens bigint, est_usd numeric, model text, basis text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v        mod.task_versions;
    expr     text := input;
    avg_len  numeric;
    overhead numeric;
    per_out  numeric;
    pricing  jsonb;
BEGIN
    SELECT tv.* INTO v FROM mod.tasks t
      JOIN mod.task_versions tv ON tv.task = t.name AND tv.version = t.current_version
     WHERE t.name = estimate.task;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.estimate: unknown task %', task;
    END IF;
    IF expr IS NULL THEN
        SELECT x.input INTO expr FROM mod.attachments x WHERE x.task = estimate.task AND x.source = estimate.source;
        IF expr IS NULL THEN
            RAISE EXCEPTION 'mod.estimate: pass input => ''<expression>'' (task % is not attached to %)', task, source;
        END IF;
    END IF;
    IF position(';' IN expr) > 0 THEN
        RAISE EXCEPTION 'mod.estimate: the input expression must not contain ";"';
    END IF;

    EXECUTE format('SELECT count(v), avg(length(v)) FROM (SELECT (%s)::text AS v FROM %s AS modelcall_rows) s',
                   expr, source)
       INTO rows, avg_len;

    model := coalesce(v.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
    SELECT m.params -> 'pricing' INTO pricing FROM mod.models m WHERE m.name = estimate.model;

    -- About four characters per token; the prompt adds a preamble, the
    -- instructions and the schema to every input.
    overhead := 400 + length(v.instructions) + coalesce(length(v.output_schema::text), 0);
    input_tokens := ceil(rows * (overhead + coalesce(avg_len, 0)) / 4.0);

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
    output_tokens := ceil(rows * per_out);
    est_usd := round((input_tokens * (pricing ->> 'input_per_mtok')::numeric
                    + output_tokens * (pricing ->> 'output_per_mtok')::numeric) / 1e6, 4);
    IF est_usd IS NULL THEN
        basis := basis || '; no params.pricing on the model profile, so no cost';
    END IF;
    RETURN NEXT;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;

-- Anyone who writes to an attached table fires the capture trigger, which
-- calls mod._fp and mod._enqueue.
GRANT USAGE ON SCHEMA mod TO PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text) TO PUBLIC;

GRANT SELECT ON mod.attachments, mod.jobs, mod.work, mod.job_status TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.estimate(text, regclass, text) TO modelcall_user;

-- Attaching needs ownership of the source table (to create triggers and grant
-- the engine access) on top of modelcall_admin.
GRANT INSERT, UPDATE, DELETE ON mod.attachments, mod.jobs, mod.work TO modelcall_admin;
GRANT EXECUTE ON FUNCTION
    mod.attach(text, regclass, text, text, boolean, jsonb),
    mod.detach(text, regclass),
    mod.backfill(text, regclass, boolean),
    mod.pause(text, regclass),
    mod.resume(text, regclass, jsonb),
    mod._attachment(text, regclass),
    mod._key_json(text[], text),
    mod._key_match(text[], regclass, text, text)
TO modelcall_admin;

GRANT SELECT, UPDATE ON mod.attachments, mod.jobs TO modelcall_engine;
GRANT SELECT, UPDATE, DELETE ON mod.work TO modelcall_engine;
GRANT EXECUTE ON FUNCTION
    mod.claim_work(int, interval, text, int),
    mod.heartbeat(uuid, interval),
    mod.release_work(uuid),
    mod._budget_exhausted(mod.attachments),
    mod._forget(mod.attachments, bigint, jsonb),
    mod._write_output(mod.attachments, jsonb, text, jsonb, bigint, int),
    mod._apply_result(uuid, jsonb, interval, int),
    mod._account(bigint, bigint, bigint),
    mod._key_match(text[], regclass, text, text),
    mod._from_json(regtype, text)
TO modelcall_engine;
GRANT EXECUTE ON PROCEDURE mod.complete_work(uuid, jsonb, interval, int) TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0002_tasks');
