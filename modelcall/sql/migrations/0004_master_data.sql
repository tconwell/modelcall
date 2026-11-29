-- ============================================================================
-- modelcall master data (milestone 4): domains, crosswalks and mod.resolve.
--
-- A domain is a governed code set: a target table with a key column (and
-- optionally label and alias columns). mod.resolve(domain, raw) maps a raw
-- value to a key with no AI in the path:
--   1. an approved crosswalk for (domain, context, normalized value), else
--      one for the global context '';
--   2. an exact match of the normalized value on the key, label or alias
--      columns (unique matches only), recorded as a crosswalk;
--   3. otherwise the value is queued in mod.resolution_queue and NULL is
--      returned. The engine's resolver asks a model to pick from the closest
--      candidates and records a 'crosswalk' proposal for review (or, with
--      auto_accept, the crosswalk itself).
-- Approved mappings and corrections are durable; a model change never
-- replaces them.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Normalization: Unicode NFKC, case folding (ICU when available, so non-Latin
-- scripts fold too), dots and apostrophes dropped, other punctuation and
-- whitespace collapsed to single spaces. Letters in every script are kept.
-- Needs a UTF8 database.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
    fold text := CASE WHEN EXISTS (SELECT FROM pg_collation WHERE collname = 'und-x-icu')
                      THEN 'lower(normalize(raw, NFKC) COLLATE "und-x-icu")'
                      ELSE 'lower(normalize(raw, NFKC))' END;
BEGIN
    EXECUTE format($f$
        CREATE FUNCTION mod.normalize_value(raw text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $body$
            SELECT nullif(btrim(regexp_replace(regexp_replace(%s, '[.''’`]', '', 'g'),
                                               '[[:punct:][:space:]]+', ' ', 'g')), '')
        $body$ $f$, fold);
END $$;
COMMENT ON FUNCTION mod.normalize_value(text) IS
    'Normalization used for crosswalk keys: NFKC, case-folded, punctuation and spacing collapsed';

-- ----------------------------------------------------------------------------
-- Tables
-- ----------------------------------------------------------------------------
CREATE TABLE mod.domains (
    name          text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    target        regclass NOT NULL,
    key_column    text NOT NULL,
    label_column  text,
    alias_columns text[] NOT NULL DEFAULT '{}',
    description   text,
    model         text REFERENCES mod.models (name),
    auto_accept   boolean NOT NULL DEFAULT false,
    created_at    timestamptz NOT NULL DEFAULT now(),
    created_by    text NOT NULL DEFAULT session_user
);
COMMENT ON TABLE mod.domains IS 'Governed code sets that raw values are resolved to';
COMMENT ON COLUMN mod.domains.auto_accept IS 'Record model-chosen mappings directly instead of as proposals (off by default)';

CREATE TABLE mod.crosswalks (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    domain      text NOT NULL REFERENCES mod.domains ON DELETE CASCADE ON UPDATE CASCADE,
    context     text NOT NULL DEFAULT '',
    normalized  text NOT NULL,
    raw_value   text NOT NULL,
    target_key  text NOT NULL,
    method      text NOT NULL CHECK (method IN ('exact', 'reviewed', 'manual', 'model')),
    proposal_id bigint REFERENCES mod.proposals ON DELETE SET NULL,
    call_id     bigint,
    created_at  timestamptz NOT NULL DEFAULT now(),
    created_by  text NOT NULL DEFAULT session_user,
    UNIQUE (domain, context, normalized)
);
COMMENT ON TABLE mod.crosswalks IS 'Approved mappings from normalized raw values to domain keys. context '''' applies to every context';
COMMENT ON COLUMN mod.crosswalks.method IS 'exact (deterministic match) | reviewed (approved proposal) | manual (mod.map_value) | model (auto_accept)';

CREATE TABLE mod.resolution_queue (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    domain       text NOT NULL REFERENCES mod.domains ON DELETE CASCADE ON UPDATE CASCADE,
    context      text NOT NULL DEFAULT '',
    normalized   text NOT NULL,
    raw_value    text NOT NULL,
    occurrences  bigint NOT NULL DEFAULT 1,
    first_seen   timestamptz NOT NULL DEFAULT now(),
    last_seen    timestamptz NOT NULL DEFAULT now(),
    state        text NOT NULL DEFAULT 'pending'
                     CHECK (state IN ('pending', 'running', 'proposed', 'no_match', 'failed')),
    attempts     int NOT NULL DEFAULT 0,
    available_at timestamptz NOT NULL DEFAULT now(),
    lease_token  uuid,
    lease_until  timestamptz,
    worker       text,
    proposal_id  bigint REFERENCES mod.proposals ON DELETE SET NULL,
    call_id      bigint,
    error_code   text,
    error        text,
    updated_at   timestamptz NOT NULL DEFAULT now(),
    UNIQUE (domain, context, normalized)
);
COMMENT ON TABLE mod.resolution_queue IS 'Raw values that mod.resolve could not map yet; removed once a crosswalk exists';
CREATE INDEX resolution_queue_claim_idx ON mod.resolution_queue (available_at) WHERE state IN ('pending', 'running');

ALTER TABLE mod.proposals DROP CONSTRAINT proposals_kind_check;
ALTER TABLE mod.proposals ADD CONSTRAINT proposals_kind_check CHECK (kind IN ('comment', 'crosswalk'));

-- ----------------------------------------------------------------------------
-- Domain helpers
-- ----------------------------------------------------------------------------
-- The target's matchable columns as SQL expressions yielding text values.
CREATE FUNCTION mod._domain_terms(d mod.domains) RETURNS text[]
LANGUAGE plpgsql STABLE AS $$
DECLARE
    cols  text[] := ARRAY[d.key_column] || CASE WHEN d.label_column IS NULL THEN '{}'::text[] ELSE ARRAY[d.label_column] END
                    || d.alias_columns;
    col   text;
    terms text[] := '{}';
BEGIN
    FOREACH col IN ARRAY cols LOOP
        IF (SELECT t.typcategory FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
             WHERE a.attrelid = d.target AND a.attname = col) = 'A' THEN
            terms := terms || format('unnest(%I)::text', col);
        ELSE
            terms := terms || format('%I::text', col);
        END IF;
    END LOOP;
    RETURN terms;
END $$;

-- The unique key whose key, label or an alias normalizes to `normalized`; NULL if none or ambiguous.
CREATE FUNCTION mod._exact_match(d mod.domains, normalized text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    keys text[];
    term text;
    parts text[] := '{}';
BEGIN
    FOREACH term IN ARRAY mod._domain_terms(d) LOOP
        parts := parts || format('SELECT %I::text AS k, %s AS v FROM %s', d.key_column, term, d.target);
    END LOOP;
    EXECUTE format('SELECT array_agg(DISTINCT k) FROM (%s) s WHERE mod.normalize_value(v) = $1',
                   array_to_string(parts, ' UNION ALL '))
       INTO keys USING normalized;
    RETURN CASE WHEN cardinality(keys) = 1 THEN keys[1] END;
END $$;

CREATE FUNCTION mod._key_exists(d mod.domains, key text) RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
DECLARE
    found boolean;
BEGIN
    EXECUTE format('SELECT EXISTS (SELECT FROM %s WHERE %I::text = $1)', d.target, d.key_column)
       INTO found USING key;
    RETURN found;
END $$;

CREATE FUNCTION mod._key_label(d mod.domains, key text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    label text;
BEGIN
    IF d.label_column IS NULL THEN
        RETURN NULL;
    END IF;
    EXECUTE format('SELECT %I::text FROM %s WHERE %I::text = $1', d.label_column, d.target, d.key_column)
       INTO label USING key;
    RETURN label;
END $$;

CREATE FUNCTION mod.create_domain(
    name        text,
    target      regclass,
    key         text,
    label       text    DEFAULT NULL,
    aliases     text[]  DEFAULT '{}',
    description text    DEFAULT NULL,
    model       text    DEFAULT NULL,
    auto_accept boolean DEFAULT false
) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    col     text;
    key_num int2;
BEGIN
    FOREACH col IN ARRAY ARRAY[key, label] || coalesce(aliases, '{}') LOOP
        CONTINUE WHEN col IS NULL;
        IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = target AND a.attname = col
                          AND a.attnum > 0 AND NOT a.attisdropped) THEN
            RAISE EXCEPTION 'mod.create_domain: % has no column %', target, col;
        END IF;
    END LOOP;
    SELECT a.attnum INTO key_num FROM pg_attribute a WHERE a.attrelid = target AND a.attname = key;
    IF NOT EXISTS (SELECT FROM pg_index i WHERE i.indrelid = target AND i.indisunique
                      AND i.indnkeyatts = 1 AND i.indkey[0] = key_num AND i.indpred IS NULL) THEN
        RAISE EXCEPTION 'mod.create_domain: % must be unique in % (a primary key or unique constraint)', key, target;
    END IF;

    INSERT INTO mod.domains (name, target, key_column, label_column, alias_columns, description, model, auto_accept)
    VALUES (name, target, key, label, coalesce(aliases, '{}'), description, model, auto_accept)
    ON CONFLICT ON CONSTRAINT domains_pkey DO UPDATE
       SET target = EXCLUDED.target, key_column = EXCLUDED.key_column, label_column = EXCLUDED.label_column,
           alias_columns = EXCLUDED.alias_columns, description = EXCLUDED.description,
           model = EXCLUDED.model, auto_accept = EXCLUDED.auto_accept;
    -- The resolver reads the code set to rank candidates.
    EXECUTE format('GRANT SELECT ON %s TO modelcall_engine', target);
END $$;

-- ----------------------------------------------------------------------------
-- Resolving
-- ----------------------------------------------------------------------------
-- SECURITY DEFINER: callers need neither access to the target table nor
-- write access to the crosswalks and queue.
CREATE FUNCTION mod.resolve(domain text, raw text, context text DEFAULT '') RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    n   text := mod.normalize_value(raw);
    ctx text := coalesce(context, '');
    d   mod.domains;
    key text;
BEGIN
    IF n IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT c.target_key INTO key FROM mod.crosswalks c
     WHERE c.domain = resolve.domain AND c.normalized = n AND c.context IN (ctx, '')
     ORDER BY c.context = ctx DESC
     LIMIT 1;
    IF FOUND THEN
        RETURN key;
    END IF;

    SELECT * INTO d FROM mod.domains WHERE name = resolve.domain;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.resolve: unknown domain %', resolve.domain;
    END IF;
    key := mod._exact_match(d, n);
    IF key IS NOT NULL THEN
        INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method)
        VALUES (d.name, '', n, raw, key, 'exact')
        ON CONFLICT (domain, context, normalized) DO NOTHING;
        RETURN key;
    END IF;

    INSERT INTO mod.resolution_queue AS q (domain, context, normalized, raw_value)
    VALUES (d.name, ctx, n, raw)
    ON CONFLICT (domain, context, normalized)
    DO UPDATE SET occurrences = q.occurrences + 1, last_seen = now();
    PERFORM pg_notify('modelcall_resolve', d.name);
    RETURN NULL;
END $$;

-- What still needs a decision.
CREATE FUNCTION mod.unresolved(domain text DEFAULT NULL)
RETURNS TABLE (domain text, context text, raw_value text, normalized text, occurrences bigint, state text,
               proposal_id bigint, proposed_key text, proposed_label text, error text, last_seen timestamptz)
LANGUAGE sql STABLE AS $$
    SELECT q.domain, q.context, q.raw_value, q.normalized, q.occurrences, q.state, q.proposal_id,
           p.payload ->> 'target_key', p.payload ->> 'target_label', q.error, q.last_seen
      FROM mod.resolution_queue q
      LEFT JOIN mod.proposals p ON p.id = q.proposal_id AND p.status IN ('proposed', 'approved')
     WHERE unresolved.domain IS NULL OR q.domain = unresolved.domain
     ORDER BY q.domain, q.occurrences DESC, q.normalized;
$$;

-- ----------------------------------------------------------------------------
-- Proposals (shared helper) and corrections
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._new_proposal(run_id bigint, kind text, target text, payload jsonb,
                                    rationale text, evidence jsonb, note text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    old bigint;
    pid bigint;
BEGIN
    FOR old IN
        UPDATE mod.proposals p SET status = 'superseded'
         WHERE p.kind = _new_proposal.kind AND p.target = _new_proposal.target AND p.status IN ('proposed', 'approved')
        RETURNING p.id
    LOOP
        PERFORM mod._proposal_event(old, 'superseded', note);
    END LOOP;
    INSERT INTO mod.proposals (run_id, kind, target, payload, rationale, evidence)
    VALUES (run_id, kind, target, payload, rationale, evidence)
    RETURNING id INTO pid;
    PERFORM mod._proposal_event(pid, 'proposed', note);
    RETURN pid;
END $$;

CREATE FUNCTION mod._crosswalk_target(domain text, context text, normalized text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT format('crosswalk:%s:%s:%s', domain, context, normalized) $$;

-- Sets (or corrects) a mapping by hand. Closes the queue item and any open proposal.
CREATE FUNCTION mod.map_value(domain text, raw text, key text, context text DEFAULT '') RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    d   mod.domains;
    n   text := mod.normalize_value(raw);
    ctx text := coalesce(context, '');
    pid bigint;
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
    INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method)
    VALUES (d.name, ctx, n, raw, key, 'manual')
    ON CONFLICT (domain, context, normalized)
    DO UPDATE SET target_key = EXCLUDED.target_key, method = 'manual', proposal_id = NULL, call_id = NULL,
                  created_at = now(), created_by = session_user;
    FOR pid IN
        UPDATE mod.proposals p SET status = 'superseded'
         WHERE p.kind = 'crosswalk' AND p.target = mod._crosswalk_target(d.name, ctx, n)
           AND p.status IN ('proposed', 'approved', 'failed')
        RETURNING p.id
    LOOP
        PERFORM mod._proposal_event(pid, 'superseded', 'mapped by hand to ' || key);
    END LOOP;
    DELETE FROM mod.resolution_queue q WHERE q.domain = d.name AND q.context = ctx AND q.normalized = n;
    RETURN key;
END $$;

CREATE FUNCTION mod.unmap_value(domain text, raw text, context text DEFAULT '') RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    WITH d AS (DELETE FROM mod.crosswalks c
                WHERE c.domain = unmap_value.domain AND c.context = coalesce(unmap_value.context, '')
                  AND c.normalized = mod.normalize_value(raw)
               RETURNING 1)
    SELECT EXISTS (SELECT FROM d);
$$;

-- A rejected crosswalk proposal sends its value back for a manual decision.
CREATE FUNCTION mod._crosswalk_rejected() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE mod.resolution_queue q
       SET state = 'no_match', error = format('proposal %s rejected; map it with mod.map_value', NEW.id),
           updated_at = now()
     WHERE q.proposal_id = NEW.id;
    RETURN NULL;
END $$;

CREATE TRIGGER crosswalk_rejected AFTER UPDATE OF status ON mod.proposals
    FOR EACH ROW WHEN (NEW.kind = 'crosswalk' AND NEW.status = 'rejected' AND OLD.status <> 'rejected')
    EXECUTE FUNCTION mod._crosswalk_rejected();

-- ----------------------------------------------------------------------------
-- Preview / apply now dispatch on the proposal kind
-- ----------------------------------------------------------------------------
ALTER FUNCTION mod.preview(bigint) RENAME TO _preview_comment;
ALTER FUNCTION mod.apply(bigint, boolean) RENAME TO _apply_comment;

CREATE FUNCTION mod._preview_crosswalk(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    p       mod.proposals;
    d       mod.domains;
    current text;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    SELECT * INTO d FROM mod.domains WHERE name = p.payload ->> 'domain';
    SELECT c.target_key INTO current FROM mod.crosswalks c
     WHERE c.domain = d.name AND c.context = p.payload ->> 'context' AND c.normalized = p.payload ->> 'normalized';
    RETURN jsonb_build_object(
        'id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status,
        'domain', d.name, 'context', p.payload ->> 'context', 'raw', p.payload ->> 'raw',
        'normalized', p.payload ->> 'normalized',
        'after', p.payload ->> 'target_key', 'after_label', p.payload ->> 'target_label',
        'current', current,
        'stale', d.name IS NULL OR NOT mod._key_exists(d, p.payload ->> 'target_key')
                 OR (current IS NOT NULL AND current <> p.payload ->> 'target_key'),
        'candidates', p.payload -> 'candidates', 'rationale', p.rationale);
END $$;

CREATE FUNCTION mod._apply_crosswalk(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    p       mod.proposals;
    d       mod.domains;
    current text;
    reason  text;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    SELECT * INTO d FROM mod.domains WHERE name = p.payload ->> 'domain';
    IF NOT FOUND THEN
        reason := 'the domain no longer exists';
    ELSIF NOT mod._key_exists(d, p.payload ->> 'target_key') THEN
        reason := format('%s is no longer a key of %s', p.payload ->> 'target_key', d.target);
    ELSE
        SELECT c.target_key INTO current FROM mod.crosswalks c
         WHERE c.domain = d.name AND c.context = p.payload ->> 'context' AND c.normalized = p.payload ->> 'normalized';
        IF current IS NOT NULL AND current <> p.payload ->> 'target_key' AND NOT force THEN
            reason := format('stale: the value is already mapped to %s; apply with force => true to replace it', current);
        END IF;
    END IF;
    IF reason IS NOT NULL THEN
        UPDATE mod.proposals SET status = 'failed', error = reason WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', reason);
        RETURN 'failed';
    END IF;

    INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method, proposal_id, call_id)
    VALUES (d.name, p.payload ->> 'context', p.payload ->> 'normalized', p.payload ->> 'raw',
            p.payload ->> 'target_key', 'reviewed', p.id, (p.payload ->> 'call_id')::bigint)
    ON CONFLICT (domain, context, normalized)
    DO UPDATE SET target_key = EXCLUDED.target_key, method = 'reviewed', proposal_id = EXCLUDED.proposal_id,
                  call_id = EXCLUDED.call_id, created_at = now(), created_by = session_user;
    DELETE FROM mod.resolution_queue q
     WHERE q.domain = d.name AND q.context = p.payload ->> 'context' AND q.normalized = p.payload ->> 'normalized';
    UPDATE mod.proposals SET status = 'applied', applied_at = now(), error = NULL WHERE id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied',
                                format('%s -> %s', p.payload ->> 'raw', p.payload ->> 'target_key'));
    RETURN 'applied';
END $$;

CREATE FUNCTION mod.preview(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    k text;
BEGIN
    SELECT kind INTO k FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.preview: no proposal %', proposal_id;
    END IF;
    RETURN CASE k WHEN 'crosswalk' THEN mod._preview_crosswalk(proposal_id) ELSE mod._preview_comment(proposal_id) END;
END $$;

CREATE FUNCTION mod.apply(proposal_id bigint, force boolean DEFAULT false) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    k text;
BEGIN
    SELECT kind INTO k FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.apply: no proposal %', proposal_id;
    END IF;
    RETURN CASE k WHEN 'crosswalk' THEN mod._apply_crosswalk(proposal_id, force)
                  ELSE mod._apply_comment(proposal_id, force) END;
END $$;

-- ----------------------------------------------------------------------------
-- Engine side: claim and complete unresolved values
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.claim_resolutions(batch int, lease interval, worker_name text, max_attempts int)
RETURNS TABLE (id bigint, domain text, context text, raw_value text, normalized text, lease_token uuid)
LANGUAGE plpgsql AS $$
DECLARE
    token uuid := gen_random_uuid();
BEGIN
    -- Values mapped in the meantime need no work.
    DELETE FROM mod.resolution_queue q USING mod.crosswalks c
     WHERE q.state IN ('pending', 'running') AND c.domain = q.domain AND c.normalized = q.normalized
       AND c.context IN (q.context, '');
    -- Items whose lease expired after too many attempts give up.
    UPDATE mod.resolution_queue q
       SET state = 'failed', error = coalesce(q.error, 'lease expired too many times'), lease_token = NULL, updated_at = now()
     WHERE q.state = 'running' AND q.lease_until < now() AND q.attempts >= max_attempts;
    RETURN QUERY
    UPDATE mod.resolution_queue q
       SET state = 'running', lease_token = token, lease_until = now() + lease, worker = worker_name,
           attempts = q.attempts + 1, updated_at = now()
     WHERE q.id IN (SELECT r.id FROM mod.resolution_queue r
                     WHERE (r.state = 'pending' AND r.available_at <= now())
                        OR (r.state = 'running' AND r.lease_until < now())
                     ORDER BY r.occurrences DESC, r.id
                     LIMIT batch
                     FOR UPDATE SKIP LOCKED)
    RETURNING q.id, q.domain, q.context, q.raw_value, q.normalized, q.lease_token;
END $$;

-- results: [{id, status, key, reason, candidates, call_id, error_code, error, retryable}]
CREATE PROCEDURE mod.complete_resolutions(token uuid, results jsonb, retry_base interval, max_attempts int)
LANGUAGE plpgsql AS $$
DECLARE
    r   jsonb;
    q   mod.resolution_queue;
    d   mod.domains;
    pid bigint;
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
            IF d.auto_accept THEN
                INSERT INTO mod.crosswalks (domain, context, normalized, raw_value, target_key, method, call_id)
                VALUES (q.domain, q.context, q.normalized, q.raw_value, r ->> 'key', 'model', (r ->> 'call_id')::bigint)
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

-- Retries failed and unmatched values (e.g. after adding codes to the domain).
CREATE FUNCTION mod.retry_unresolved(domain text, include_no_match boolean DEFAULT true) RETURNS int
LANGUAGE sql AS $$
    WITH u AS (
        UPDATE mod.resolution_queue q
           SET state = 'pending', attempts = 0, available_at = now(), error = NULL, error_code = NULL, updated_at = now()
         WHERE q.domain = retry_unresolved.domain
           AND (q.state = 'failed' OR (include_no_match AND q.state = 'no_match'))
        RETURNING 1)
    SELECT count(*)::int FROM u;
$$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text) TO PUBLIC;
GRANT EXECUTE ON FUNCTION mod.normalize_value(text) TO PUBLIC;

GRANT SELECT ON mod.domains, mod.crosswalks, mod.resolution_queue TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.resolve(text, text, text), mod.unresolved(text), mod._crosswalk_target(text, text, text)
TO modelcall_user;
-- preview dispatches to both kinds
GRANT EXECUTE ON FUNCTION mod.preview(bigint), mod._preview_comment(bigint), mod._preview_crosswalk(bigint)
TO modelcall_user;

GRANT INSERT, UPDATE, DELETE ON mod.domains TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.create_domain(text, regclass, text, text, text[], text, text, boolean),
                          mod.retry_unresolved(text, boolean)
TO modelcall_admin;
GRANT UPDATE ON mod.resolution_queue TO modelcall_admin;

GRANT EXECUTE ON FUNCTION mod.apply(bigint, boolean), mod._apply_comment(bigint, boolean),
                          mod._apply_crosswalk(bigint, boolean),
                          mod.map_value(text, text, text, text), mod.unmap_value(text, text, text)
TO modelcall_reviewer;

GRANT SELECT ON mod.domains, mod.crosswalks TO modelcall_engine;
GRANT INSERT ON mod.crosswalks TO modelcall_engine;
GRANT SELECT, UPDATE, DELETE ON mod.resolution_queue TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.claim_resolutions(int, interval, text, int),
                          mod._new_proposal(bigint, text, text, jsonb, text, jsonb, text),
                          mod._crosswalk_target(text, text, text), mod._key_exists(mod.domains, text),
                          mod._key_label(mod.domains, text), mod._domain_terms(mod.domains)
TO modelcall_engine;
GRANT EXECUTE ON PROCEDURE mod.complete_resolutions(uuid, jsonb, interval, int) TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0004_master_data');
