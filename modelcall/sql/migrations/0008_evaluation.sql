-- ============================================================================
-- modelcall 0.4 evaluation (design-v1 section 2).
--
-- Labelled examples per subject: a task ('ticket_category'), a master-data
-- domain ('domain:country') or a checked column ('column:shop.orders.carrier').
-- mod.evaluate queues runs of those examples against model profiles; the
-- engine runs them through Engine.run (cached, recorded in mod.calls, priced)
-- and mod.eval_summary reports accuracy, precision, cost and latency.
--
-- Corrections feed examples (mod.map_value, mod.revise, mod.correct, and
-- reviewed crosswalks). Examples feed prompts (task option few_shot; held-out
-- examples never do). Auto-approval of crosswalks is enabled only with a
-- measured precision (mod.enable_auto_approval). A new task version, or a
-- changed model profile, is evaluated before it becomes current when examples
-- exist (mod.promote_task, mod.task_regressions).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Examples
-- ----------------------------------------------------------------------------
CREATE TABLE mod.examples (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind        text NOT NULL CHECK (kind IN ('task', 'domain', 'column')),
    subject     text NOT NULL,
    input       jsonb NOT NULL,
    input_hash  text NOT NULL,
    expected    jsonb NOT NULL,
    source      text NOT NULL CHECK (source IN ('manual', 'import', 'correction', 'review', 'audit')),
    held_out    boolean NOT NULL,
    note        text,
    created_at  timestamptz NOT NULL DEFAULT now(),
    created_by  text NOT NULL DEFAULT session_user,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    UNIQUE (kind, subject, input_hash)
);
COMMENT ON TABLE mod.examples IS 'Labelled examples: the test set for mod.evaluate and, unless held out, few-shot examples for prompts';
COMMENT ON COLUMN mod.examples.expected IS 'task: the output (JSON null = should abstain) | domain: the key (null = no match) | column: {"verdict", "category"}';
COMMENT ON COLUMN mod.examples.held_out IS 'Test-only: never shown to the model as a few-shot example. About one in five by default';
CREATE INDEX examples_subject_idx ON mod.examples (kind, subject);

CREATE FUNCTION mod._subject(subject text, OUT kind text, OUT name text)
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF subject LIKE 'domain:%' THEN
        kind := 'domain';
        name := substr(subject, 8);
    ELSIF subject LIKE 'column:%' THEN
        kind := 'column';
        name := substr(subject, 8);
    ELSE
        kind := 'task';
        name := subject;
    END IF;
END $$;

-- 'schema.table.column' as stored (catalog spelling), or an error.
CREATE FUNCTION mod._column_name(col text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    parts text[];
    rel   regclass;
BEGIN
    BEGIN
        parts := parse_ident(col);
    EXCEPTION WHEN OTHERS THEN
        parts := NULL;
    END;
    IF cardinality(parts) IS DISTINCT FROM 3 THEN
        RAISE EXCEPTION 'modelcall: % is not schema.table.column', col;
    END IF;
    rel := to_regclass(format('%I.%I', parts[1], parts[2]));
    IF rel IS NULL OR NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = parts[3]
                                     AND a.attnum > 0 AND NOT a.attisdropped) THEN
        RAISE EXCEPTION 'modelcall: no column %', col;
    END IF;
    RETURN parts[1] || '.' || parts[2] || '.' || parts[3];
END $$;

CREATE FUNCTION mod._check_subject(kind text, name text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF kind = 'task' AND NOT EXISTS (SELECT FROM mod.tasks t WHERE t.name = _check_subject.name) THEN
        RAISE EXCEPTION 'modelcall: unknown task %', name;
    ELSIF kind = 'domain' AND NOT EXISTS (SELECT FROM mod.domains d WHERE d.name = _check_subject.name) THEN
        RAISE EXCEPTION 'modelcall: unknown domain %', name;
    ELSIF kind = 'column' THEN
        RETURN mod._column_name(name);
    END IF;
    RETURN name;
END $$;

-- Stores (or updates) one example. SECURITY DEFINER so that corrections made
-- through other modelcall functions can record them.
CREATE FUNCTION mod._add_example(kind text, subject text, input jsonb, expected jsonb, source text,
                                 held_out boolean DEFAULT NULL, note text DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    h   text;
    eid bigint;
BEGIN
    IF input IS NULL OR expected IS NULL THEN
        RAISE EXCEPTION 'modelcall: an example needs input and expected (use JSON null for "no answer")';
    END IF;
    IF kind = 'domain' AND jsonb_typeof(input) = 'string' THEN
        input := jsonb_build_object('value', input #>> '{}', 'context', '');
    ELSIF kind = 'domain' THEN
        input := jsonb_build_object('value', input ->> 'value', 'context', coalesce(input ->> 'context', ''));
    ELSIF kind = 'column' AND jsonb_typeof(input) = 'string' THEN
        input := jsonb_build_object('value', input #>> '{}');
    END IF;
    IF kind = 'column' AND (jsonb_typeof(expected) <> 'object' OR expected ->> 'verdict' NOT IN ('conforms', 'violates', 'unsure')) THEN
        RAISE EXCEPTION 'modelcall: a column example expects {"verdict": "conforms" | "violates" | "unsure", "category": ...}';
    END IF;
    h := mod._fp(input::text);
    INSERT INTO mod.examples AS e (kind, subject, input, input_hash, expected, source, held_out, note)
    VALUES (kind, subject, input, h, expected, source,
            coalesce(held_out, ('x' || left(h, 7))::bit(28)::int % 5 = 0), note)
    ON CONFLICT ON CONSTRAINT examples_kind_subject_input_hash_key DO UPDATE
       SET expected = EXCLUDED.expected, source = EXCLUDED.source, note = coalesce(EXCLUDED.note, e.note),
           held_out = coalesce(_add_example.held_out, e.held_out), updated_at = now()
    RETURNING e.id INTO eid;
    RETURN eid;
END $$;

CREATE FUNCTION mod.add_example(subject text, input jsonb, expected jsonb, held_out boolean DEFAULT NULL,
                                note text DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    s record := mod._subject(subject);
BEGIN
    RETURN mod._add_example(s.kind, mod._check_subject(s.kind, s.name), input, expected, 'manual', held_out, note);
END $$;

CREATE FUNCTION mod.add_example(subject text, input text, expected jsonb, held_out boolean DEFAULT NULL,
                                note text DEFAULT NULL) RETURNS bigint
LANGUAGE sql AS $$
    SELECT mod.add_example(subject, to_jsonb(input), expected, held_out, note);
$$;

-- Imports labelled rows: `input` and `expected` are expressions over `relation`.
CREATE FUNCTION mod.import_examples(subject text, relation regclass, input text, expected text,
                                    held_out boolean DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    s   record := mod._subject(subject);
    nm  text;
    r   record;
    n   bigint := 0;
BEGIN
    nm := mod._check_subject(s.kind, s.name);
    IF position(';' IN input) > 0 OR position(';' IN expected) > 0 THEN
        RAISE EXCEPTION 'mod.import_examples: expressions must not contain ";"';
    END IF;
    FOR r IN EXECUTE format('SELECT to_jsonb((%s)::text) AS i, to_jsonb(%s) AS e FROM %s AS modelcall_rows',
                            input, expected, relation) LOOP
        CONTINUE WHEN r.i IS NULL OR r.i = 'null'::jsonb;
        PERFORM mod._add_example(s.kind, nm, r.i, coalesce(r.e, 'null'::jsonb), 'import', held_out, NULL);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ----------------------------------------------------------------------------
-- Evaluation runs
-- ----------------------------------------------------------------------------
CREATE TABLE mod.eval_runs (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind          text NOT NULL,
    subject       text NOT NULL,
    model         text NOT NULL REFERENCES mod.models (name) ON DELETE CASCADE,
    model_version int NOT NULL,
    task_version  int,
    split         text NOT NULL CHECK (split IN ('all', 'held_out')),
    purpose       text NOT NULL DEFAULT 'manual' CHECK (purpose IN ('manual', 'regression', 'model_change', 'audit')),
    state         text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'running', 'done', 'failed')),
    n             int,
    correct       int,
    abstained     int,
    invalid       int,
    errors        int,
    answered      int,
    accuracy      numeric,
    precision     numeric,
    input_tokens  bigint,
    output_tokens bigint,
    cost_usd      numeric,
    p50_ms        int,
    error         text,
    note          text,
    lease_token   uuid,
    lease_until   timestamptz,
    worker        text,
    created_by    text NOT NULL DEFAULT session_user,
    created_at    timestamptz NOT NULL DEFAULT now(),
    finished_at   timestamptz
);
COMMENT ON TABLE mod.eval_runs IS 'A run of a subject''s examples against one model profile (and, for tasks, one task version)';
COMMENT ON COLUMN mod.eval_runs.precision IS 'Correct answers among the answers given (abstentions, unsure verdicts and "no match" excluded)';
COMMENT ON COLUMN mod.eval_runs.cost_usd IS 'What the calls cost when first made (cache hits count at the original call''s price)';
CREATE INDEX eval_runs_claim_idx ON mod.eval_runs (created_at) WHERE state IN ('queued', 'running');
CREATE INDEX eval_runs_subject_idx ON mod.eval_runs (kind, subject, model, finished_at);

CREATE TABLE mod.eval_results (
    run_id     bigint NOT NULL REFERENCES mod.eval_runs ON DELETE CASCADE,
    example_id bigint NOT NULL REFERENCES mod.examples ON DELETE CASCADE,
    input      jsonb NOT NULL,
    expected   jsonb NOT NULL,
    status     text,
    got        jsonb,
    correct    boolean,
    call_id    bigint,
    detail     text,
    PRIMARY KEY (run_id, example_id)
);

CREATE FUNCTION mod._default_model(kind text, name text, task_version int DEFAULT NULL) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        CASE kind
            WHEN 'task' THEN (SELECT v.model FROM mod.tasks t JOIN mod.task_versions v
                                ON v.task = t.name AND v.version = coalesce(task_version, t.current_version)
                               WHERE t.name = _default_model.name)
            WHEN 'domain' THEN (SELECT d.model FROM mod.domains d WHERE d.name = _default_model.name)
        END,
        (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
$$;

-- Queues one run. SECURITY DEFINER: also called from triggers on behalf of admins.
CREATE FUNCTION mod._queue_eval(kind text, subject text, model text, task_version int, split text,
                                purpose text, note text DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    mv  int;
    rid bigint;
BEGIN
    SELECT m.version INTO mv FROM mod.models m WHERE m.name = _queue_eval.model;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.evaluate: unknown model profile %', coalesce(model, '(none: set mod.settings.default_model)');
    END IF;
    INSERT INTO mod.eval_runs (kind, subject, model, model_version, task_version, split, purpose, note)
    VALUES (kind, subject, model, mv, task_version, split, purpose, note)
    RETURNING id INTO rid;
    INSERT INTO mod.eval_results (run_id, example_id, input, expected)
    SELECT rid, e.id, e.input, e.expected FROM mod.examples e
     WHERE e.kind = _queue_eval.kind AND e.subject = _queue_eval.subject AND (split = 'all' OR e.held_out);
    UPDATE mod.eval_runs SET n = (SELECT count(*) FROM mod.eval_results r WHERE r.run_id = rid) WHERE id = rid;
    PERFORM pg_notify('modelcall_eval', rid::text);
    RETURN rid;
END $$;

-- Queues an evaluation of a subject's examples against each model profile
-- (default: the subject's own model). The engine runs it; read the results in
-- mod.eval_summary and mod.eval_failures(run_id).
CREATE FUNCTION mod.evaluate(subject text, models text[] DEFAULT NULL, version int DEFAULT NULL, split text DEFAULT 'auto')
RETURNS TABLE (run_id bigint, model text)
LANGUAGE plpgsql AS $$
#variable_conflict use_variable
DECLARE
    s       record := mod._subject(subject);
    nm      text;
    m       text;
    tv      int;
    use_split text := split;
    few     int := 0;
BEGIN
    nm := mod._check_subject(s.kind, s.name);
    IF s.kind = 'task' THEN
        SELECT coalesce(version, t.current_version) INTO tv FROM mod.tasks t WHERE t.name = nm;
        IF NOT EXISTS (SELECT FROM mod.task_versions v WHERE v.task = nm AND v.version = tv) THEN
            RAISE EXCEPTION 'mod.evaluate: task % has no version %', nm, tv;
        END IF;
        SELECT v.few_shot INTO few FROM mod.task_versions v WHERE v.task = nm AND v.version = tv;
    END IF;
    IF use_split = 'auto' THEN
        use_split := CASE WHEN few > 0 THEN 'held_out' ELSE 'all' END;
    END IF;
    IF use_split NOT IN ('all', 'held_out') THEN
        RAISE EXCEPTION 'mod.evaluate: split must be auto, all or held_out';
    END IF;
    IF NOT EXISTS (SELECT FROM mod.examples e WHERE e.kind = s.kind AND e.subject = nm
                      AND (use_split = 'all' OR e.held_out)) THEN
        RAISE EXCEPTION 'mod.evaluate: % has no % examples', subject, CASE WHEN use_split = 'held_out' THEN 'held-out' ELSE 'labelled' END
            USING HINT = 'Add some with mod.add_example or mod.import_examples (few-shot tasks are tested on held-out examples).';
    END IF;
    FOREACH m IN ARRAY coalesce(models, ARRAY[mod._default_model(s.kind, nm, tv)]) LOOP
        run_id := mod._queue_eval(s.kind, nm, m, tv, use_split, 'manual');
        model := m;
        RETURN NEXT;
    END LOOP;
END $$;

CREATE VIEW mod.eval_summary AS
SELECT r.id AS run_id, r.kind, r.subject, r.model, r.model_version, r.task_version, r.split, r.purpose, r.state,
       r.n, r.correct, r.abstained, r.invalid, r.errors, r.answered,
       round(r.accuracy, 4) AS accuracy, round(r.precision, 4) AS precision,
       round(r.cost_usd / nullif(r.n, 0) * 1000, 4) AS usd_per_1k, r.p50_ms,
       r.error, r.note, r.created_at, r.finished_at
  FROM mod.eval_runs r;
COMMENT ON VIEW mod.eval_summary IS 'Accuracy, precision, cost per 1,000 inputs and median latency per evaluation run';

CREATE FUNCTION mod.eval_failures(run_id bigint)
RETURNS TABLE (example_id bigint, input jsonb, expected jsonb, got jsonb, status text, detail text)
LANGUAGE sql STABLE AS $$
    SELECT r.example_id, r.input, r.expected, r.got, r.status, r.detail
      FROM mod.eval_results r
     WHERE r.run_id = eval_failures.run_id AND r.correct IS NOT TRUE
     ORDER BY r.example_id;
$$;

-- Engine side --------------------------------------------------------------
CREATE FUNCTION mod.claim_eval_run(lease interval, worker_name text) RETURNS SETOF mod.eval_runs
LANGUAGE sql AS $$
    UPDATE mod.eval_runs r
       SET state = 'running', lease_token = gen_random_uuid(), lease_until = now() + lease, worker = worker_name
     WHERE r.id = (SELECT id FROM mod.eval_runs
                    WHERE state = 'queued' OR (state = 'running' AND lease_until < now())
                    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED)
    RETURNING r.*;
$$;

-- results: [{example_id, status, got, correct, call_id, detail}]
CREATE FUNCTION mod._eval_record(run_id bigint, token uuid, results jsonb) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE mod.eval_runs r SET lease_until = now() + interval '10 minutes'
     WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'eval run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    UPDATE mod.eval_results e
       SET status = x ->> 'status', got = x -> 'got', correct = (x ->> 'correct')::boolean,
           call_id = (x ->> 'call_id')::bigint, detail = x ->> 'detail'
      FROM jsonb_array_elements(results) x
     WHERE e.run_id = _eval_record.run_id AND e.example_id = (x ->> 'example_id')::bigint;
END $$;

CREATE FUNCTION mod._eval_finish(run_id bigint, token uuid, error text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE mod.eval_runs r
       SET state = CASE WHEN _eval_finish.error IS NULL THEN 'done' ELSE 'failed' END,
           error = _eval_finish.error, finished_at = now(), lease_token = NULL, lease_until = NULL,
           n = s.n, correct = s.correct, abstained = s.abstained, invalid = s.invalid, errors = s.errors,
           answered = s.answered,
           accuracy = s.correct::numeric / nullif(s.n, 0),
           precision = s.correct_answered::numeric / nullif(s.answered, 0),
           input_tokens = s.input_tokens, output_tokens = s.output_tokens, cost_usd = s.cost, p50_ms = s.p50
      FROM (SELECT count(*) AS n,
                   count(*) FILTER (WHERE e.correct) AS correct,
                   count(*) FILTER (WHERE e.status = 'abstain') AS abstained,
                   count(*) FILTER (WHERE e.status IN ('invalid', 'refused')) AS invalid,
                   count(*) FILTER (WHERE e.status = 'error') AS errors,
                   count(*) FILTER (WHERE e.status = 'ok' AND e.got IS NOT NULL AND e.got <> 'null'::jsonb) AS answered,
                   count(*) FILTER (WHERE e.correct AND e.status = 'ok' AND e.got IS NOT NULL AND e.got <> 'null'::jsonb) AS correct_answered,
                   sum(coalesce(o.input_tokens, c.input_tokens)) AS input_tokens,
                   sum(coalesce(o.output_tokens, c.output_tokens)) AS output_tokens,
                   sum(coalesce(o.cost_usd, c.cost_usd)) AS cost,
                   percentile_cont(0.5) WITHIN GROUP (ORDER BY coalesce(o.latency_ms, c.latency_ms))::int AS p50
              FROM mod.eval_results e
              LEFT JOIN mod.calls c ON c.id = e.call_id
              LEFT JOIN mod.calls o ON o.id = c.cached_from
             WHERE e.run_id = _eval_finish.run_id) s
     WHERE r.id = _eval_finish.run_id AND r.lease_token = token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'eval run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Task versions: candidates, regression checks, promotion
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._reprocess_attachments(task text) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    a mod.attachments;
    n int := 0;
BEGIN
    FOR a IN SELECT * FROM mod.attachments x WHERE x.task = _reprocess_attachments.task AND x.reprocess_on_change LOOP
        PERFORM mod.backfill(a.task, a.source, true);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

DROP FUNCTION mod.create_task(text, text, jsonb, text, boolean, text);
CREATE FUNCTION mod.create_task(
    name          text,
    instructions  text,
    output        jsonb   DEFAULT NULL,
    model         text    DEFAULT NULL,
    allow_abstain boolean DEFAULT false,
    description   text    DEFAULT NULL,
    few_shot      int     DEFAULT 0,
    pack          int     DEFAULT 1,
    escalate_to   text    DEFAULT NULL,
    promote       boolean DEFAULT NULL
) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    cur         mod.task_versions;
    latest      mod.task_versions;
    new_version int;
    examples    boolean;
    runs        bigint[];
BEGIN
    IF instructions IS NULL OR btrim(instructions) = '' THEN
        RAISE EXCEPTION 'mod.create_task: instructions are required';
    END IF;

    SELECT v.* INTO cur
      FROM mod.tasks t JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
     WHERE t.name = create_task.name
       FOR UPDATE OF t;

    IF NOT FOUND THEN
        INSERT INTO mod.tasks (name, description, current_version)
        VALUES (create_task.name, create_task.description, 1);
        INSERT INTO mod.task_versions (task, version, instructions, output_schema, allow_abstain, model,
                                       few_shot, pack, escalate_to)
        VALUES (create_task.name, 1, create_task.instructions, create_task.output, create_task.allow_abstain,
                create_task.model, create_task.few_shot, create_task.pack, create_task.escalate_to);
        RETURN 1;
    END IF;

    SELECT v.* INTO latest FROM mod.task_versions v WHERE v.task = create_task.name ORDER BY v.version DESC LIMIT 1;
    IF (cur.instructions, cur.output_schema, cur.allow_abstain, cur.model, cur.few_shot, cur.pack, cur.escalate_to)
       IS NOT DISTINCT FROM (create_task.instructions, create_task.output, create_task.allow_abstain,
                             create_task.model, create_task.few_shot, create_task.pack, create_task.escalate_to) THEN
        RETURN cur.version;
    END IF;
    IF latest.version > cur.version
       AND (latest.instructions, latest.output_schema, latest.allow_abstain, latest.model, latest.few_shot,
            latest.pack, latest.escalate_to)
           IS NOT DISTINCT FROM (create_task.instructions, create_task.output, create_task.allow_abstain,
                                 create_task.model, create_task.few_shot, create_task.pack, create_task.escalate_to) THEN
        new_version := latest.version;  -- the same candidate again
    ELSE
        new_version := latest.version + 1;
        INSERT INTO mod.task_versions (task, version, instructions, output_schema, allow_abstain, model,
                                       few_shot, pack, escalate_to)
        VALUES (create_task.name, new_version, create_task.instructions, create_task.output,
                create_task.allow_abstain, create_task.model, create_task.few_shot, create_task.pack,
                create_task.escalate_to);
    END IF;
    UPDATE mod.tasks t SET description = coalesce(create_task.description, t.description), updated_at = now()
     WHERE t.name = create_task.name;

    examples := EXISTS (SELECT FROM mod.examples e WHERE e.kind = 'task' AND e.subject = create_task.name);
    IF promote IS TRUE OR (promote IS NULL AND NOT examples) THEN
        PERFORM mod.promote_task(create_task.name, new_version, true);
        RETURN new_version;
    END IF;
    IF examples THEN
        runs := ARRAY[
            mod._queue_eval('task', create_task.name, mod._default_model('task', create_task.name, cur.version),
                            cur.version, 'all', 'regression', format('current version %s', cur.version)),
            mod._queue_eval('task', create_task.name, mod._default_model('task', create_task.name, new_version),
                            new_version, 'all', 'regression', format('candidate version %s', new_version))];
        RAISE NOTICE 'task % version % is a candidate; version % stays current', create_task.name, new_version, cur.version
            USING DETAIL = format('Evaluation runs %s and %s compare them on %s examples.', runs[1], runs[2],
                                  (SELECT count(*) FROM mod.examples e WHERE e.kind = 'task' AND e.subject = create_task.name)),
                  HINT = format('See mod.task_regressions, then SELECT mod.promote_task(%L);', create_task.name);
    END IF;
    RETURN new_version;
END $$;

-- Makes a version current (default: the newest). Without force, a pending
-- regression evaluation of that version must have finished.
CREATE FUNCTION mod.promote_task(name text, version int DEFAULT NULL, force boolean DEFAULT false) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    v       int := version;
    pending bigint;
    cur     int;
BEGIN
    SELECT t.current_version INTO cur FROM mod.tasks t WHERE t.name = promote_task.name FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.promote_task: unknown task %', name;
    END IF;
    IF v IS NULL THEN
        SELECT max(tv.version) INTO v FROM mod.task_versions tv WHERE tv.task = promote_task.name;
    END IF;
    IF NOT EXISTS (SELECT FROM mod.task_versions tv WHERE tv.task = promote_task.name AND tv.version = v) THEN
        RAISE EXCEPTION 'mod.promote_task: task % has no version %', name, v;
    END IF;
    IF v = cur THEN
        RETURN v;
    END IF;
    IF NOT force THEN
        SELECT r.id INTO pending FROM mod.eval_runs r
         WHERE r.kind = 'task' AND r.subject = promote_task.name AND r.task_version = v AND r.state IN ('queued', 'running')
         LIMIT 1;
        IF pending IS NOT NULL THEN
            RAISE EXCEPTION 'mod.promote_task: evaluation run % of version % has not finished', pending, v
                USING HINT = 'Wait for the engine (see mod.task_regressions), or promote with force => true.';
        END IF;
    END IF;
    UPDATE mod.tasks t SET current_version = v, updated_at = now() WHERE t.name = promote_task.name;
    PERFORM mod._reprocess_attachments(name);
    RETURN v;
END $$;

-- The latest finished evaluation per task version and model.
CREATE VIEW mod.task_evaluations AS
SELECT DISTINCT ON (r.subject, r.task_version, r.model)
       r.subject AS task, r.task_version, r.model, r.model_version, r.id AS run_id, r.n, r.accuracy, r.precision,
       round(r.cost_usd / nullif(r.n, 0) * 1000, 4) AS usd_per_1k, r.p50_ms, r.finished_at
  FROM mod.eval_runs r
 WHERE r.kind = 'task' AND r.state = 'done'
 ORDER BY r.subject, r.task_version, r.model, r.finished_at DESC;

-- Candidates (newer than current) and model changes compared with what is current.
CREATE VIEW mod.task_regressions AS
SELECT t.name AS task, t.current_version, v.version AS candidate_version,
       coalesce(v.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model')) AS model,
       round(cur.accuracy, 4) AS current_accuracy, round(cand.accuracy, 4) AS candidate_accuracy,
       round(cand.accuracy - cur.accuracy, 4) AS accuracy_change,
       CASE WHEN EXISTS (SELECT FROM mod.eval_runs r WHERE r.kind = 'task' AND r.subject = t.name
                            AND r.task_version IN (t.current_version, v.version) AND r.state IN ('queued', 'running'))
            THEN 'evaluating'
            WHEN cand.run_id IS NULL THEN 'not evaluated'
            WHEN cand.accuracy < cur.accuracy THEN 'worse'
            WHEN cand.accuracy > cur.accuracy THEN 'better'
            ELSE 'same' END AS verdict
  FROM mod.tasks t
  JOIN mod.task_versions v ON v.task = t.name AND v.version > t.current_version
  LEFT JOIN mod.task_evaluations cur ON cur.task = t.name AND cur.task_version = t.current_version
       AND cur.model = coalesce(v.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'))
  LEFT JOIN mod.task_evaluations cand ON cand.task = t.name AND cand.task_version = v.version
       AND cand.model = cur.model;
COMMENT ON VIEW mod.task_regressions IS 'Candidate task versions with their measured accuracy against the current version';

-- A changed model profile is re-evaluated for every task and domain that uses
-- it and has examples, and auto-approval measured on the old version stops.
CREATE FUNCTION mod._model_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    r record;
    dflt text := (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model');
BEGIN
    FOR r IN
        SELECT t.name, t.current_version FROM mod.tasks t
          JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
         WHERE coalesce(v.model, dflt) = NEW.name
           AND EXISTS (SELECT FROM mod.examples e WHERE e.kind = 'task' AND e.subject = t.name)
    LOOP
        PERFORM mod._queue_eval('task', r.name, NEW.name, r.current_version, 'all', 'model_change',
                                format('model profile %s changed to version %s', NEW.name, NEW.version));
    END LOOP;
    FOR r IN
        SELECT d.name FROM mod.domains d
         WHERE coalesce(d.model, dflt) = NEW.name
           AND EXISTS (SELECT FROM mod.examples e WHERE e.kind = 'domain' AND e.subject = d.name)
    LOOP
        PERFORM mod._queue_eval('domain', r.name, NEW.name, NULL, 'all', 'model_change',
                                format('model profile %s changed to version %s', NEW.name, NEW.version));
    END LOOP;
    UPDATE mod.auto_approval_rules a
       SET enabled = false, disabled_reason = format('model profile %s changed to version %s; re-evaluate', NEW.name, NEW.version)
     WHERE a.enabled AND a.model = NEW.name AND a.model_version <> NEW.version;
    UPDATE mod.domains d SET auto_accept = false
     WHERE d.auto_accept AND NOT EXISTS (SELECT FROM mod.auto_approval_rules a
                                           WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = d.name);
    RETURN NULL;
END $$;

-- ----------------------------------------------------------------------------
-- Auto-approval, gated on measured precision
-- ----------------------------------------------------------------------------
CREATE TABLE mod.auto_approval_rules (
    id                 bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind               text NOT NULL CHECK (kind IN ('crosswalk')),
    subject            text NOT NULL,
    min_precision      numeric NOT NULL CHECK (min_precision > 0 AND min_precision <= 1),
    min_examples       int NOT NULL CHECK (min_examples > 0),
    eval_run_id        bigint NOT NULL REFERENCES mod.eval_runs,
    measured_precision numeric NOT NULL,
    measured_n         int NOT NULL,
    model              text NOT NULL,
    model_version      int NOT NULL,
    enabled            boolean NOT NULL DEFAULT true,
    disabled_reason    text,
    created_by         text NOT NULL DEFAULT session_user,
    created_at         timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE mod.auto_approval_rules IS 'Auto-approval is enabled only on a measured precision; each rule records the evaluation run that justified it';
CREATE UNIQUE INDEX auto_approval_one_enabled_idx ON mod.auto_approval_rules (kind, subject) WHERE enabled;

ALTER TABLE mod.crosswalks ADD COLUMN rule_id bigint REFERENCES mod.auto_approval_rules;
COMMENT ON COLUMN mod.crosswalks.rule_id IS 'The auto-approval rule that accepted a model-chosen mapping (method model)';

CREATE TRIGGER models_changed AFTER UPDATE ON mod.models
    FOR EACH ROW WHEN (NEW.version <> OLD.version) EXECUTE FUNCTION mod._model_changed();

CREATE FUNCTION mod._domains_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.auto_accept AND NOT EXISTS (SELECT FROM mod.auto_approval_rules a
                                         WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = NEW.name) THEN
        RAISE EXCEPTION 'modelcall: auto-approval for domain % needs a measured precision', NEW.name
            USING HINT = format('Label examples (mod.map_value records them), run mod.evaluate(%L), then mod.enable_auto_approval(%L).',
                                'domain:' || NEW.name, NEW.name);
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER domains_guard BEFORE INSERT OR UPDATE OF auto_accept ON mod.domains
    FOR EACH ROW EXECUTE FUNCTION mod._domains_guard();

CREATE FUNCTION mod.enable_auto_approval(domain text, min_precision numeric DEFAULT 0.95, min_examples int DEFAULT 50,
                                         eval_run bigint DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    d   mod.domains;
    m   text;
    mv  int;
    r   mod.eval_runs;
    rid bigint;
BEGIN
    SELECT * INTO d FROM mod.domains x WHERE x.name = enable_auto_approval.domain FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.enable_auto_approval: unknown domain %', domain;
    END IF;
    m := mod._default_model('domain', d.name);
    SELECT x.version INTO mv FROM mod.models x WHERE x.name = m;
    SELECT * INTO r FROM mod.eval_runs x
     WHERE x.kind = 'domain' AND x.subject = d.name AND x.state = 'done'
       AND (x.id = eval_run OR (eval_run IS NULL AND x.model = m AND x.model_version = mv))
     ORDER BY x.finished_at DESC LIMIT 1;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.enable_auto_approval: no finished evaluation of domain % with model % (version %)', d.name, m, mv
            USING HINT = format('SELECT mod.evaluate(%L);', 'domain:' || d.name);
    END IF;
    IF r.model <> m OR r.model_version <> mv THEN
        RAISE EXCEPTION 'mod.enable_auto_approval: run % measured % version %, but the domain now uses % version %',
            r.id, r.model, r.model_version, m, mv;
    END IF;
    IF coalesce(r.answered, 0) < min_examples THEN
        RAISE EXCEPTION 'mod.enable_auto_approval: run % has % answered examples; at least % are required', r.id,
            coalesce(r.answered, 0), min_examples;
    END IF;
    IF r.precision < min_precision THEN
        RAISE EXCEPTION 'mod.enable_auto_approval: measured precision % is below %', round(r.precision, 4), min_precision;
    END IF;
    UPDATE mod.auto_approval_rules a SET enabled = false, disabled_reason = 'replaced'
     WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = d.name;
    INSERT INTO mod.auto_approval_rules (kind, subject, min_precision, min_examples, eval_run_id, measured_precision,
                                         measured_n, model, model_version)
    VALUES ('crosswalk', d.name, min_precision, min_examples, r.id, r.precision, r.answered, m, mv)
    RETURNING id INTO rid;
    UPDATE mod.domains x SET auto_accept = true WHERE x.name = d.name;
    RETURN rid;
END $$;

CREATE FUNCTION mod.disable_auto_approval(domain text, reason text DEFAULT NULL) RETURNS void
LANGUAGE sql AS $$
    UPDATE mod.domains x SET auto_accept = false WHERE x.name = disable_auto_approval.domain;
    UPDATE mod.auto_approval_rules a SET enabled = false, disabled_reason = coalesce(reason, 'disabled by ' || session_user)
     WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = disable_auto_approval.domain;
$$;

-- The rule that may accept a model's mapping for a domain right now, if any.
CREATE FUNCTION mod._active_rule(domain text) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT a.id FROM mod.auto_approval_rules a
      JOIN mod.domains d ON d.name = a.subject AND d.auto_accept
      JOIN mod.models m ON m.name = a.model AND m.version = a.model_version
     WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = _active_rule.domain
       AND a.model = coalesce(d.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
$$;

CREATE OR REPLACE PROCEDURE mod.complete_resolutions(token uuid, results jsonb, retry_base interval, max_attempts int)
LANGUAGE plpgsql AS $$
DECLARE
    r    jsonb;
    q    mod.resolution_queue;
    d    mod.domains;
    pid  bigint;
    rule bigint;
BEGIN
    FOR r IN SELECT * FROM jsonb_array_elements(results) LOOP
        SELECT * INTO q FROM mod.resolution_queue
         WHERE id = (r ->> 'id')::bigint AND lease_token = token FOR UPDATE;
        CONTINUE WHEN NOT FOUND;  -- lease lost, or resolved by hand meanwhile
        SELECT * INTO d FROM mod.domains WHERE name = q.domain;

        IF EXISTS (SELECT FROM mod.crosswalks c WHERE c.domain = q.domain AND c.normalized = q.normalized
                      AND c.context IN (q.context, '')) THEN
            DELETE FROM mod.resolution_queue WHERE id = q.id;
        ELSIF r ->> 'status' = 'ok' AND r ->> 'key' IS NOT NULL AND mod._key_exists(d, r ->> 'key') THEN
            rule := CASE WHEN d.auto_accept THEN mod._active_rule(d.name) END;
            IF rule IS NOT NULL THEN
                INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method, call_id, rule_id)
                VALUES (q.domain, q.context, q.normalized, q.raw_value, r ->> 'key', 'model', (r ->> 'call_id')::bigint, rule)
                ON CONFLICT (domain, context, normalized) DO NOTHING;
                DELETE FROM mod.resolution_queue WHERE id = q.id;
            ELSE
                pid := mod._new_proposal(NULL, 'crosswalk', mod._crosswalk_target(q.domain, q.context, q.normalized),
                    jsonb_build_object('domain', q.domain, 'context', q.context, 'raw', q.raw_value,
                                       'normalized', q.normalized, 'target_key', r ->> 'key',
                                       'target_label', mod._key_label(d, r ->> 'key'),
                                       'candidates', r -> 'candidates', 'call_id', r -> 'call_id',
                                       'occurrences', q.occurrences),
                    r ->> 'reason', jsonb_build_object('call_id', r -> 'call_id'),
                    format('resolver, %s occurrence(s)', q.occurrences));
                UPDATE mod.resolution_queue
                   SET state = 'proposed', proposal_id = pid, call_id = (r ->> 'call_id')::bigint,
                       error_code = NULL, error = NULL, lease_token = NULL, lease_until = NULL, updated_at = now()
                 WHERE id = q.id;
            END IF;
        ELSIF r ->> 'status' IN ('ok', 'abstain') THEN
            UPDATE mod.resolution_queue
               SET state = 'no_match', call_id = (r ->> 'call_id')::bigint, error_code = NULL,
                   error = coalesce(r ->> 'reason', 'no candidate fits'), lease_token = NULL, lease_until = NULL,
                   updated_at = now()
             WHERE id = q.id;
        ELSIF (r ->> 'retryable')::boolean AND q.attempts < max_attempts THEN
            UPDATE mod.resolution_queue
               SET state = 'pending', available_at = now() + retry_base * power(2, q.attempts - 1),
                   error_code = r ->> 'error_code', error = r ->> 'error', lease_token = NULL, lease_until = NULL,
                   updated_at = now()
             WHERE id = q.id;
        ELSE
            UPDATE mod.resolution_queue
               SET state = 'failed', call_id = (r ->> 'call_id')::bigint, error_code = r ->> 'error_code',
                   error = r ->> 'error', lease_token = NULL, lease_until = NULL, updated_at = now()
             WHERE id = q.id;
        END IF;
    END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Corrections become examples
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mod.map_value(domain text, raw text, key text, context text DEFAULT '') RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    d   mod.domains;
    n   text := mod.normalize_value(raw);
    ctx text := coalesce(context, '');
    pid bigint;
    corrected boolean := false;
BEGIN
    SELECT * INTO d FROM mod.domains WHERE name = map_value.domain;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.map_value: unknown domain %', map_value.domain;
    END IF;
    IF n IS NULL THEN
        RAISE EXCEPTION 'mod.map_value: raw value is empty';
    END IF;
    IF NOT mod._key_exists(d, key) THEN
        RAISE EXCEPTION 'mod.map_value: % is not a key of %', key, d.target;
    END IF;
    corrected := EXISTS (SELECT FROM mod.resolution_queue q WHERE q.domain = d.name AND q.context = ctx AND q.normalized = n)
              OR EXISTS (SELECT FROM mod.crosswalks c WHERE c.domain = d.name AND c.context = ctx AND c.normalized = n
                            AND c.target_key <> key);
    INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method)
    VALUES (d.name, ctx, n, raw, key, 'manual')
    ON CONFLICT (domain, context, normalized)
    DO UPDATE SET target_key = EXCLUDED.target_key, method = 'manual', proposal_id = NULL, call_id = NULL,
                  rule_id = NULL, created_at = now(), created_by = session_user;
    FOR pid IN
        UPDATE mod.proposals p SET status = 'superseded'
         WHERE p.kind = 'crosswalk' AND p.target = mod._crosswalk_target(d.name, ctx, n)
           AND p.status IN ('proposed', 'approved', 'failed')
        RETURNING p.id
    LOOP
        corrected := true;
        PERFORM mod._proposal_event(pid, 'superseded', 'mapped by hand to ' || key);
    END LOOP;
    DELETE FROM mod.resolution_queue q WHERE q.domain = d.name AND q.context = ctx AND q.normalized = n;
    PERFORM mod._add_example('domain', d.name, jsonb_build_object('value', raw, 'context', ctx), to_jsonb(key),
                             CASE WHEN corrected THEN 'correction' ELSE 'manual' END);
    RETURN key;
END $$;

-- A reviewed crosswalk is a labelled example too.
CREATE FUNCTION mod._crosswalk_reviewed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM mod._add_example('domain', NEW.payload ->> 'domain',
                             jsonb_build_object('value', NEW.payload ->> 'raw', 'context', coalesce(NEW.payload ->> 'context', '')),
                             to_jsonb(NEW.payload ->> 'target_key'),
                             CASE WHEN NEW.payload ? 'revised_from' THEN 'correction' ELSE 'review' END);
    RETURN NULL;
END $$;

CREATE TRIGGER crosswalk_reviewed AFTER UPDATE OF status ON mod.proposals
    FOR EACH ROW WHEN (NEW.kind = 'crosswalk' AND NEW.status = 'applied' AND OLD.status <> 'applied')
    EXECUTE FUNCTION mod._crosswalk_reviewed();

-- A reviewer's corrected version of a proposal: the new proposal (approved)
-- supersedes the old one. `changes` is merged into the payload; for a
-- mapping, pass {"spec": <the whole corrected spec>}.
CREATE FUNCTION mod.revise(proposal_id bigint, changes jsonb, note text DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    p   mod.proposals;
    d   mod.domains;
    pl  jsonb;
    pid bigint;
BEGIN
    SELECT * INTO p FROM mod.proposals x WHERE x.id = proposal_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.revise: no proposal %', proposal_id;
    END IF;
    IF p.status NOT IN ('proposed', 'approved', 'failed', 'rejected') THEN
        RAISE EXCEPTION 'mod.revise: proposal % is %', proposal_id, p.status;
    END IF;
    IF jsonb_typeof(changes) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'mod.revise: changes must be a JSON object';
    END IF;
    IF p.kind = 'mapping' THEN
        IF NOT changes ? 'spec' THEN
            RAISE EXCEPTION 'mod.revise: for a mapping, pass {"spec": <the corrected spec>}';
        END IF;
        UPDATE mod.proposals x SET status = 'superseded' WHERE x.id = p.id;
        PERFORM mod._proposal_event(p.id, 'superseded', 'revised by ' || session_user);
        pid := mod._mapping_proposal(p.run_id, changes -> 'spec', coalesce(note, p.rationale),
                                     coalesce(p.evidence, '{}') || jsonb_build_object('revised_from', p.id),
                                     'revised by ' || session_user);
        UPDATE mod.proposals x SET payload = x.payload || jsonb_build_object('revised_from', p.id) WHERE x.id = pid;
    ELSE
        pl := p.payload || changes || jsonb_build_object('revised_from', p.id);
        IF p.kind = 'crosswalk' THEN
            SELECT * INTO d FROM mod.domains x WHERE x.name = pl ->> 'domain';
            IF NOT mod._key_exists(d, pl ->> 'target_key') THEN
                RAISE EXCEPTION 'mod.revise: % is not a key of %', pl ->> 'target_key', d.target;
            END IF;
            pl := pl || jsonb_build_object('target_label', mod._key_label(d, pl ->> 'target_key'));
        ELSIF p.kind = 'comment' AND coalesce(btrim(pl ->> 'comment'), '') = '' THEN
            RAISE EXCEPTION 'mod.revise: comment must be non-empty';
        END IF;
        UPDATE mod.proposals x SET status = 'superseded' WHERE x.id = p.id;
        PERFORM mod._proposal_event(p.id, 'superseded', 'revised by ' || session_user);
        pid := mod._new_proposal(p.run_id, p.kind, p.target, pl, coalesce(note, p.rationale),
                                 coalesce(p.evidence, '{}') || jsonb_build_object('revised_from', p.id),
                                 'revised by ' || session_user);
    END IF;
    UPDATE mod.resolution_queue q SET proposal_id = pid WHERE q.proposal_id = p.id;
    PERFORM mod.approve(pid, coalesce(note, 'revised'));
    RETURN pid;
END $$;

-- Corrects one result of an attached task by hand: writes the value into the
-- output column (or side table), marks the work item corrected and stores
-- the pair as an example. `key` is the source row's primary key as JSON.
CREATE FUNCTION mod.correct(task text, source regclass, key jsonb, value jsonb, note text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    a     mod.attachments := mod._attachment(task, source);
    inp   text;
    hit   boolean;
    tv    int;
BEGIN
    EXECUTE format('SELECT true, (%s)::text FROM %s AS modelcall_rows WHERE %s', a.input, a.source,
                   mod._key_match(a.key_columns, a.source, 'modelcall_rows', '$1'))
       INTO hit, inp USING key;
    IF hit IS NULL THEN
        RAISE EXCEPTION 'mod.correct: no row of % with key %', source, key;
    END IF;
    SELECT t.current_version INTO tv FROM mod.tasks t WHERE t.name = a.task;
    PERFORM set_config('mod.applying', a.id::text, true);
    PERFORM mod._write_output(a, key, 'ok', value, NULL, tv);
    PERFORM set_config('mod.applying', '', true);
    UPDATE mod.work w
       SET state = 'done', outcome = 'corrected', error_code = NULL, error = NULL, call_id = NULL,
           lease_token = NULL, lease_until = NULL, input_hash = mod._fp(inp), updated_at = now()
     WHERE w.attachment_id = a.id AND w.source_key = key;
    IF inp IS NOT NULL THEN
        PERFORM mod._add_example('task', a.task, to_jsonb(inp), value, 'correction', NULL, note);
    END IF;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint) TO PUBLIC;

GRANT SELECT ON mod.examples, mod.eval_runs, mod.eval_results, mod.eval_summary, mod.task_evaluations,
                mod.task_regressions, mod.auto_approval_rules TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.eval_failures(bigint), mod._subject(text), mod._column_name(text),
                          mod._check_subject(text, text), mod._default_model(text, text, int)
TO modelcall_user;

GRANT EXECUTE ON FUNCTION
    mod.add_example(text, jsonb, jsonb, boolean, text), mod.add_example(text, text, jsonb, boolean, text),
    mod.import_examples(text, regclass, text, text, boolean), mod._add_example(text, text, jsonb, jsonb, text, boolean, text),
    mod.evaluate(text, text[], int, text), mod._queue_eval(text, text, text, int, text, text, text),
    mod.create_task(text, text, jsonb, text, boolean, text, int, int, text, boolean),
    mod.promote_task(text, int, boolean), mod._reprocess_attachments(text),
    mod.enable_auto_approval(text, numeric, int, bigint), mod.disable_auto_approval(text, text)
TO modelcall_admin;
GRANT UPDATE, DELETE ON mod.examples TO modelcall_admin;
GRANT UPDATE ON mod.auto_approval_rules TO modelcall_admin;
GRANT INSERT ON mod.auto_approval_rules TO modelcall_admin;

GRANT EXECUTE ON FUNCTION mod.revise(bigint, jsonb, text), mod.correct(text, regclass, jsonb, jsonb, text),
                          mod._add_example(text, text, jsonb, jsonb, text, boolean, text),
                          mod._write_output(mod.attachments, jsonb, text, jsonb, bigint, int),
                          mod._attachment(text, regclass), mod._key_match(text[], regclass, text, text),
                          mod._from_json(regtype, text), mod._new_proposal(bigint, text, text, jsonb, text, jsonb, text),
                          mod._mapping_proposal(bigint, jsonb, text, jsonb, text), mod._key_exists(mod.domains, text),
                          mod._key_label(mod.domains, text), mod._crosswalk_target(text, text, text)
TO modelcall_reviewer;
GRANT INSERT ON mod.proposals TO modelcall_reviewer;
GRANT UPDATE ON mod.resolution_queue, mod.work TO modelcall_reviewer;

GRANT SELECT ON mod.examples TO modelcall_engine;
GRANT SELECT, UPDATE ON mod.eval_runs, mod.eval_results TO modelcall_engine;
GRANT SELECT ON mod.auto_approval_rules TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.claim_eval_run(interval, text), mod._eval_record(bigint, uuid, jsonb),
                          mod._eval_finish(bigint, uuid, text), mod._active_rule(text)
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0008_evaluation');
