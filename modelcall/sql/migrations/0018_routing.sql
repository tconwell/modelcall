-- ============================================================================
-- 0018: model routing
-- ============================================================================
-- Three model tiers in mod.settings: model_low, model_medium and model_high.
-- Once all three are set, work that names no model is routed: the engine asks
-- the low model, once per subject, which tier the work needs, and records the
-- answer in mod.routes. A subject is a task, a checked column, a domain, an
-- entity domain, or (for inline calls) the instructions and output schema.
-- The tier is stored, not the profile, so changing model_high moves every
-- subject routed to high. A model named on the call, the task, the check or
-- the domain always wins. mod.set_route sets or clears a decision by hand.
--
-- Evaluations, estimates, budgets and auto-approval resolve a subject's model
-- the same way the engine does, through mod._default_model.
-- ----------------------------------------------------------------------------

INSERT INTO mod.settings (key, value, description) VALUES
    ('model_low',    '', 'Model tier: a small, inexpensive profile; it also decides the tier of work that names no model'),
    ('model_medium', '', 'Model tier: a capable general profile; used while a subject has no route yet'),
    ('model_high',   '', 'Model tier: the strongest profile')
ON CONFLICT (key) DO NOTHING;
UPDATE mod.settings SET description = 'Model profile used when a call names none and the model tiers are not all set'
 WHERE key = 'default_model';

CREATE TABLE mod.routes (
    kind         text NOT NULL CHECK (kind IN ('task', 'column', 'domain', 'entity', 'spec')),
    subject      text NOT NULL,
    tier         text NOT NULL CHECK (tier IN ('low', 'medium', 'high')),
    reason       text,
    instructions text,
    task_version int,
    router_model text,
    call_id      bigint,
    decided_by   text NOT NULL DEFAULT 'router',
    decided_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (kind, subject)
);
COMMENT ON TABLE mod.routes IS 'The model tier chosen for each subject that names no model: by the low model (decided_by router) or by hand (mod.set_route)';
COMMENT ON COLUMN mod.routes.subject IS 'Task name, schema.table.column, domain or entity domain name; for inline calls a hash of the instructions and output schema';
COMMENT ON COLUMN mod.routes.instructions IS 'The start of the instructions the router read';
COMMENT ON COLUMN mod.routes.task_version IS 'For a task, the version the router read; later versions keep the route until it is cleared';
COMMENT ON COLUMN mod.routes.call_id IS 'The router''s call in mod.calls';

-- Whether routing is on: all three tiers name a profile.
CREATE FUNCTION mod._routing() RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT count(*) = 3 FROM mod.settings s
     WHERE s.key IN ('model_low', 'model_medium', 'model_high') AND s.value <> '';
$$;

CREATE FUNCTION mod._tier_model(tier text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'model_' || tier;
$$;

-- The profile a subject runs on: its own model, else (with routing on) its
-- tier's profile, medium until routed, else default_model.
CREATE OR REPLACE FUNCTION mod._default_model(kind text, name text, task_version int DEFAULT NULL) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        CASE kind
            WHEN 'task' THEN (SELECT v.model FROM mod.tasks t JOIN mod.task_versions v
                                ON v.task = t.name AND v.version = coalesce(task_version, t.current_version)
                               WHERE t.name = _default_model.name)
            WHEN 'domain' THEN (SELECT d.model FROM mod.domains d WHERE d.name = _default_model.name)
            WHEN 'column' THEN (SELECT c.model FROM mod.checks c WHERE c.column_name = _default_model.name)
        END,
        CASE WHEN mod._routing() THEN mod._tier_model(coalesce(
            (SELECT r.tier FROM mod.routes r WHERE r.kind = _default_model.kind AND r.subject = _default_model.name),
            'medium')) END,
        (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
$$;

-- Every profile a task may run on, for checks that must hold for all of them
-- (prices for a max_usd budget). {NULL} when there is none.
CREATE FUNCTION mod._task_profiles(task text) RETURNS text[]
LANGUAGE sql STABLE AS $$
    SELECT CASE
               WHEN v.model IS NOT NULL THEN ARRAY[v.model]
               WHEN mod._routing() THEN ARRAY[mod._tier_model('low'), mod._tier_model('medium'), mod._tier_model('high')]
               ELSE ARRAY[(SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model')]
           END
      FROM mod.tasks t JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
     WHERE t.name = _task_profiles.task;
$$;

-- For mod.estimate: how routing chose (or will choose) the model.
CREATE FUNCTION mod._route_note(task text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE
               WHEN NOT mod._routing()
                 OR (SELECT v.model FROM mod.tasks t JOIN mod.task_versions v
                       ON v.task = t.name AND v.version = t.current_version WHERE t.name = _route_note.task) IS NOT NULL
               THEN ''
               WHEN r.tier IS NULL THEN '; not routed yet, so estimated on the medium tier'
               ELSE format('; routed to the %s tier', r.tier)
           END
      FROM (SELECT) one LEFT JOIN mod.routes r ON r.kind = 'task' AND r.subject = _route_note.task;
$$;

-- Sets a subject's tier by hand, or with tier NULL clears it so the low model
-- decides again on the next run. Subjects: 'task_name' (or 'task:name'),
-- 'column:schema.table.column', 'domain:name', 'entity:name', 'spec:hash'.
CREATE FUNCTION mod.set_route(subject text, tier text DEFAULT NULL, reason text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $$
#variable_conflict use_variable
DECLARE
    k  text;
    nm text;
BEGIN
    IF tier IS NOT NULL AND tier NOT IN ('low', 'medium', 'high') THEN
        RAISE EXCEPTION 'mod.set_route: tier is low, medium or high (or NULL to clear the route)';
    END IF;
    IF subject LIKE 'entity:%' THEN
        k := 'entity';
        nm := substr(subject, 8);
        IF NOT EXISTS (SELECT FROM mod.entity_domains e WHERE e.name = nm) THEN
            RAISE EXCEPTION 'modelcall: unknown entity domain %', nm;
        END IF;
    ELSIF subject LIKE 'spec:%' THEN
        k := 'spec';
        nm := substr(subject, 6);
    ELSE
        SELECT s.kind, s.name INTO k, nm FROM mod._subject(regexp_replace(subject, '^task:', '')) s;
        nm := mod._check_subject(k, nm);
    END IF;
    IF tier IS NULL THEN
        DELETE FROM mod.routes r WHERE r.kind = k AND r.subject = nm;
        RETURN NULL;
    END IF;
    INSERT INTO mod.routes (kind, subject, tier, reason, decided_by)
    VALUES (k, nm, tier, coalesce(reason, 'set by hand'), session_user)
    ON CONFLICT ON CONSTRAINT routes_pkey DO UPDATE
       SET tier = EXCLUDED.tier, reason = EXCLUDED.reason, decided_by = EXCLUDED.decided_by,
           decided_at = now(), router_model = NULL, call_id = NULL;
    RETURN tier;
END $$;

-- ----------------------------------------------------------------------------
-- Everything that resolved a task's or domain's model now goes through
-- mod._default_model.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW mod.task_regressions AS
SELECT t.name AS task, t.current_version, v.version AS candidate_version,
       mod._default_model('task', t.name, v.version) AS model,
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
       AND cur.model = mod._default_model('task', t.name, v.version)
  LEFT JOIN mod.task_evaluations cand ON cand.task = t.name AND cand.task_version = v.version
       AND cand.model = cur.model;

CREATE OR REPLACE FUNCTION mod._model_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    r record;
BEGIN
    FOR r IN
        SELECT t.name, t.current_version FROM mod.tasks t
         WHERE mod._default_model('task', t.name, t.current_version) = NEW.name
           AND EXISTS (SELECT FROM mod.examples e WHERE e.kind = 'task' AND e.subject = t.name)
    LOOP
        PERFORM mod._queue_eval('task', r.name, NEW.name, r.current_version, 'all', 'model_change',
                                format('model profile %s changed to version %s', NEW.name, NEW.version));
    END LOOP;
    FOR r IN
        SELECT d.name FROM mod.domains d
         WHERE mod._default_model('domain', d.name) = NEW.name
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

-- An auto-approval rule applies only while the domain still runs on the model
-- it was measured on (a new route or tier profile stops it).
CREATE OR REPLACE FUNCTION mod._active_rule(domain text) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT a.id FROM mod.auto_approval_rules a
      JOIN mod.domains d ON d.name = a.subject AND d.auto_accept
      JOIN mod.models m ON m.name = a.model AND m.version = a.model_version
     WHERE a.enabled AND a.kind = 'crosswalk' AND a.subject = _active_rule.domain
       AND a.model = mod._default_model('domain', d.name);
$$;

-- mod.estimate and mod.attach are long; only the lines that chose the model
-- change, so they are edited in place rather than restated. Line endings are
-- compared as \n: psql keeps a file's CRLF in a function body, so a body and
-- this file can differ there (modelcall migrate reads both as \n).
DO $$
DECLARE
    f   record;
    def text;
    old text;
BEGIN
    FOR f IN SELECT * FROM (VALUES
        ('mod.estimate(text, regclass, text, text)'::regprocedure,
         $old$    model := coalesce(v.model, (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));$old$,
         $new$    model := mod._default_model('task', estimate.task);$new$),
        ('mod.estimate(text, regclass, text, text)'::regprocedure,
         $old$    IF est_usd IS NULL THEN$old$,
         $new$    basis := basis || mod._route_note(estimate.task);
    IF est_usd IS NULL THEN$new$),
        ('mod.attach(text, regclass, text, text, boolean, jsonb, text, boolean)'::regprocedure,
         $old$        profile := coalesce(
            (SELECT v.model FROM mod.tasks t
               JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
              WHERE t.name = attach.task),
            (SELECT nullif(s.value, '') FROM mod.settings s WHERE s.key = 'default_model'));
        IF NOT EXISTS (SELECT FROM mod.models m WHERE m.name = profile AND m.params ? 'pricing') THEN$old$,
         $new$        -- Every profile the task may run on (all three tiers when it is routed) needs prices.
        SELECT p INTO profile FROM unnest(coalesce(mod._task_profiles(attach.task), ARRAY[NULL::text])) p
         WHERE NOT EXISTS (SELECT FROM mod.models m WHERE m.name = p AND m.params ? 'pricing') LIMIT 1;
        IF FOUND THEN$new$)
    ) AS x(fn, old, new)
    LOOP
        def := replace(pg_get_functiondef(f.fn), E'\r\n', E'\n');
        old := replace(f.old, E'\r\n', E'\n');
        IF position(old IN def) = 0 THEN
            RAISE EXCEPTION 'migration 0018: % does not contain the text it replaces: %', f.fn, left(old, 60);
        END IF;
        EXECUTE replace(def, old, replace(f.new, E'\r\n', E'\n'));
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

GRANT SELECT ON mod.routes TO modelcall_user;
GRANT SELECT, INSERT, UPDATE ON mod.routes TO modelcall_engine;
GRANT INSERT, UPDATE, DELETE ON mod.routes TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod._routing(), mod._tier_model(text), mod._task_profiles(text), mod._route_note(text),
                          mod._default_model(text, text, int)
TO modelcall_user, modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.set_route(text, text, text) TO modelcall_admin;

INSERT INTO mod.migrations (id) VALUES ('0018_routing');
