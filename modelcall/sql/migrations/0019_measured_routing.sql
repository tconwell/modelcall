-- ============================================================================
-- 0019: routing by measurement
-- ============================================================================
-- A task, checked column or domain with labelled examples is routed by
-- measurement: it is evaluated on the low, medium and high tiers, and the
-- cheapest tier whose accuracy is within route_tolerance of the best wins.
-- The tolerance is never less than one example, so on a small set a single
-- miss does not move a subject to a dearer tier.
-- The engine starts a measurement the first time it routes a subject that has
-- at least route_min_examples examples; the low model's choice holds until
-- the measurement finishes. mod.measure_route starts one at any time (after
-- labelling more examples, changing a tier or a task). Every measurement is
-- kept in mod.route_measurements with the evaluation runs behind it. A tier
-- set by hand (mod.set_route) is never replaced.
-- ----------------------------------------------------------------------------

INSERT INTO mod.settings (key, value, description) VALUES
    ('route_min_examples', '30',
     'Labelled examples a task, checked column or domain needs before routing measures the three tiers on them; 0 turns measuring off'),
    ('route_tolerance', '0.02',
     'Measured routing picks the cheapest tier whose accuracy is at most this far below the best tier''s, or one example below if that is more')
ON CONFLICT (key) DO NOTHING;

ALTER TABLE mod.eval_runs DROP CONSTRAINT eval_runs_purpose_check;
ALTER TABLE mod.eval_runs ADD CONSTRAINT eval_runs_purpose_check
    CHECK (purpose IN ('manual', 'regression', 'model_change', 'audit', 'routing'));

CREATE TABLE mod.route_measurements (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind         text NOT NULL CHECK (kind IN ('task', 'column', 'domain')),
    subject      text NOT NULL,
    task_version int,
    models       jsonb NOT NULL,
    runs         jsonb NOT NULL,
    tolerance    numeric NOT NULL,
    state        text NOT NULL DEFAULT 'running' CHECK (state IN ('running', 'decided', 'failed')),
    accuracy     jsonb,
    tier         text CHECK (tier IN ('low', 'medium', 'high')),
    note         text,
    created_by   text NOT NULL DEFAULT session_user,
    created_at   timestamptz NOT NULL DEFAULT now(),
    decided_at   timestamptz
);
CREATE UNIQUE INDEX route_measurements_one_running_idx ON mod.route_measurements (kind, subject) WHERE state = 'running';
COMMENT ON TABLE mod.route_measurements IS 'Each evaluation of a subject on the three tiers, and the tier it chose';
COMMENT ON COLUMN mod.route_measurements.models IS '{"low": profile, "medium": ..., "high": ...} when it was measured';
COMMENT ON COLUMN mod.route_measurements.runs IS '{"low": eval run id, ...}; tiers on the same profile share one run';
COMMENT ON COLUMN mod.route_measurements.accuracy IS '{"low": 0.9167, ...} from the runs';
COMMENT ON COLUMN mod.route_measurements.tolerance IS 'route_tolerance when it started; once decided, the gap it allowed: route_tolerance or one example, whichever is more';

ALTER TABLE mod.routes ADD COLUMN measurement_id bigint REFERENCES mod.route_measurements;
COMMENT ON COLUMN mod.routes.measurement_id IS 'For decided_by evaluation: the measurement that chose the tier';
COMMENT ON COLUMN mod.routes.decided_by IS 'router (the low model), evaluation (measured on labelled examples), or the person who set it';

-- Queues one evaluation per distinct tier profile, or returns the measurement
-- already running. SECURITY DEFINER: the engine starts measurements too.
CREATE FUNCTION mod._measure_route(kind text, name text) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    tv         int;
    few        int := 0;
    use_split  text;
    models     jsonb := '{}';
    runs       jsonb := '{}';
    by_profile jsonb := '{}';
    tier_name  text;
    profile    text;
    mid        bigint;
BEGIN
    IF NOT mod._routing() THEN
        RAISE EXCEPTION 'modelcall: measuring a route needs all three model tiers'
            USING HINT = 'Set model_low, model_medium and model_high in mod.settings, or run modelcall models.';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('modelcall_measure_route'), hashtext(kind || ':' || name));
    SELECT x.id INTO mid FROM mod.route_measurements x
     WHERE x.kind = _measure_route.kind AND x.subject = _measure_route.name AND x.state = 'running';
    IF FOUND THEN
        RETURN mid;
    END IF;
    IF kind = 'task' THEN
        SELECT t.current_version, v.few_shot INTO tv, few
          FROM mod.tasks t JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
         WHERE t.name = _measure_route.name;
    END IF;
    use_split := CASE WHEN few > 0 THEN 'held_out' ELSE 'all' END;  -- as mod.evaluate does
    IF NOT EXISTS (SELECT FROM mod.examples e WHERE e.kind = _measure_route.kind AND e.subject = _measure_route.name
                      AND (use_split = 'all' OR e.held_out)) THEN
        RAISE EXCEPTION 'modelcall: % % has no % examples to measure the tiers on', kind, name,
            CASE WHEN use_split = 'held_out' THEN 'held-out' ELSE 'labelled' END;
    END IF;
    FOREACH tier_name IN ARRAY ARRAY['low', 'medium', 'high'] LOOP
        profile := mod._tier_model(tier_name);
        models := models || jsonb_build_object(tier_name, profile);
        IF NOT by_profile ? profile THEN
            by_profile := by_profile || jsonb_build_object(profile,
                mod._queue_eval(kind, name, profile, tv, use_split, 'routing', format('routing: the %s tier', tier_name)));
        END IF;
        runs := runs || jsonb_build_object(tier_name, by_profile -> profile);
    END LOOP;
    INSERT INTO mod.route_measurements (kind, subject, task_version, models, runs, tolerance)
    VALUES (kind, name, tv, models, runs,
            coalesce((SELECT nullif(s.value, '')::numeric FROM mod.settings s WHERE s.key = 'route_tolerance'), 0.02))
    RETURNING id INTO mid;
    RETURN mid;
END $$;

-- Subjects: 'task_name' (or 'task:name'), 'column:schema.table.column', 'domain:name'.
CREATE FUNCTION mod.measure_route(subject text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    k  text;
    nm text;
BEGIN
    SELECT s.kind, s.name INTO k, nm FROM mod._subject(regexp_replace(subject, '^task:', '')) s;
    RETURN mod._measure_route(k, mod._check_subject(k, nm));
END $$;

-- When a measurement's last run finishes: the cheapest tier within the
-- tolerance of the best becomes the route, unless a person set the tier.
CREATE FUNCTION mod._route_measured() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    m         mod.route_measurements;
    acc       jsonb := '{}';
    hits      jsonb := '{}';
    best      int;
    slack     numeric;
    pick      text;
    pending   int;
    failed    text;
    n         int;
    tier_name text;
    changed   int;
BEGIN
    SELECT x.* INTO m FROM mod.route_measurements x
     WHERE x.state = 'running' AND EXISTS (SELECT FROM jsonb_each_text(x.runs) r WHERE r.value::bigint = NEW.id)
       FOR UPDATE;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    SELECT count(*) FILTER (WHERE r.state IN ('queued', 'running')),
           string_agg(format('run %s: %s', r.id, coalesce(r.error, 'no examples scored')), '; ')
               FILTER (WHERE r.state = 'failed' OR r.accuracy IS NULL),
           max(r.n)
      INTO pending, failed, n
      FROM mod.eval_runs r
     WHERE r.id IN (SELECT x.value::bigint FROM jsonb_each_text(m.runs) x);
    IF pending > 0 THEN
        RETURN NULL;
    END IF;
    IF failed IS NOT NULL THEN
        UPDATE mod.route_measurements x SET state = 'failed', note = failed, decided_at = now() WHERE x.id = m.id;
        RETURN NULL;
    END IF;
    FOREACH tier_name IN ARRAY ARRAY['low', 'medium', 'high'] LOOP
        SELECT acc || jsonb_build_object(tier_name, round(r.accuracy, 4)),
               hits || jsonb_build_object(tier_name, r.correct)
          INTO acc, hits
          FROM mod.eval_runs r WHERE r.id = (m.runs ->> tier_name)::bigint;
    END LOOP;
    -- Counted in examples, so that rounding cannot tip it: the tolerance, or one example if that is more.
    SELECT max(x.value::int) INTO best FROM jsonb_each_text(hits) x;
    slack := greatest(m.tolerance * n, 1);
    FOREACH tier_name IN ARRAY ARRAY['low', 'medium', 'high'] LOOP
        IF best - (hits ->> tier_name)::int <= slack THEN
            pick := tier_name;
            EXIT;
        END IF;
    END LOOP;

    INSERT INTO mod.routes AS r (kind, subject, tier, reason, task_version, decided_by, measurement_id)
    VALUES (m.kind, m.subject, pick,
            format('measured on %s examples: low %s%%, medium %s%%, high %s%%', n,
                   round((acc ->> 'low')::numeric * 100, 1), round((acc ->> 'medium')::numeric * 100, 1),
                   round((acc ->> 'high')::numeric * 100, 1)),
            m.task_version, 'evaluation', m.id)
    ON CONFLICT ON CONSTRAINT routes_pkey DO UPDATE
       SET tier = EXCLUDED.tier, reason = EXCLUDED.reason, task_version = EXCLUDED.task_version,
           decided_by = EXCLUDED.decided_by, measurement_id = EXCLUDED.measurement_id, decided_at = now(),
           router_model = NULL, call_id = NULL, instructions = NULL
     WHERE r.decided_by IN ('router', 'evaluation');
    GET DIAGNOSTICS changed = ROW_COUNT;
    UPDATE mod.route_measurements x
       SET state = 'decided', accuracy = acc, tier = pick, decided_at = now(), tolerance = round(slack / n, 4),
           note = CASE WHEN changed = 0 THEN 'kept the tier set by hand' END
     WHERE x.id = m.id;
    RETURN NULL;
END $$;

CREATE TRIGGER eval_runs_route AFTER UPDATE OF state ON mod.eval_runs
    FOR EACH ROW WHEN (NEW.purpose = 'routing' AND NEW.state IN ('done', 'failed') AND OLD.state IS DISTINCT FROM NEW.state)
    EXECUTE FUNCTION mod._route_measured();

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint),
                          mod._check_capture(), mod._check_enqueue(text, jsonb), mod._value_key(text),
                          mod._context_hash(jsonb), mod._route_measured() TO PUBLIC;

GRANT SELECT ON mod.route_measurements TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod._measure_route(text, text) TO modelcall_engine, modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.measure_route(text) TO modelcall_admin;

INSERT INTO mod.migrations (id) VALUES ('0019_measured_routing');
