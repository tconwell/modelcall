-- ============================================================================
-- modelcall entity resolution, "auto MDM" (design-v1 section 7).
--
--   SELECT mod.create_entity_domain('supplier',
--            sources => '{"erp.vendors": {"key": "vendor_id"}, "crm.accounts": {"key": "id"}}',
--            match_on => ARRAY['name', 'tax_id', 'country', 'postcode'],
--            identifiers => ARRAY['tax_id'],
--            survivorship => '{"name": "most_recent", "address": {"prefer": ["erp.vendors"]}}');
--   SELECT mod.match('supplier');                    -- the engine does the rest
--   SELECT * FROM mod.match_candidates('supplier');   -- proposals of kind 'match'
--   SELECT * FROM mod.golden('supplier');
--
-- Pipeline (engine): load the sources' attributes (as modelcall_agent, so policy
-- applies), normalize, block (identifier equality, name prefix), decide
-- deterministically where identifiers settle it (equal = same entity,
-- different = never merge), ask the model about the remaining pairs, and
-- propose its matches for review. Master ids are stable; merges are link
-- changes recorded in mod.entity_events, so every one can be undone.
-- Survivorship is deterministic and separate from identity.
-- ============================================================================

CREATE TABLE mod.entity_domains (
    name           text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    sources        jsonb NOT NULL,
    match_on       text[] NOT NULL,
    identifiers    text[] NOT NULL DEFAULT '{}',
    survivorship   jsonb NOT NULL DEFAULT '{}',
    model          text REFERENCES mod.models (name),
    threshold      numeric NOT NULL DEFAULT 0.35,
    max_candidates int NOT NULL DEFAULT 5 CHECK (max_candidates BETWEEN 1 AND 50),
    created_at     timestamptz NOT NULL DEFAULT now(),
    created_by     text NOT NULL DEFAULT session_user
);
COMMENT ON TABLE mod.entity_domains IS 'Entity types mastered from several sources: match attributes, identifiers and survivorship rules';
COMMENT ON COLUMN mod.entity_domains.sources IS '{"schema.table": {"key": "column", "columns": {"attribute": "column"}, "order_by": "column"}}';

CREATE TABLE mod.entity_records (
    domain      text NOT NULL REFERENCES mod.entity_domains ON DELETE CASCADE,
    source      text NOT NULL,
    source_key  text NOT NULL,
    attrs       jsonb NOT NULL,
    norm        jsonb NOT NULL,
    order_value text,
    loaded_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (domain, source, source_key)
);
COMMENT ON TABLE mod.entity_records IS 'Snapshot of each source record''s match attributes (raw and normalized), refreshed by every match run';

CREATE TABLE mod.entities (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    domain      text NOT NULL REFERENCES mod.entity_domains ON DELETE CASCADE,
    merged_into bigint REFERENCES mod.entities,
    created_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE mod.entities IS 'Stable master ids. A merged entity keeps its id and points at the survivor';

CREATE TABLE mod.entity_links (
    domain      text NOT NULL,
    source      text NOT NULL,
    source_key  text NOT NULL,
    entity_id   bigint NOT NULL REFERENCES mod.entities,
    method      text NOT NULL CHECK (method IN ('new', 'identifier', 'reviewed', 'manual', 'split', 'undo')),
    proposal_id bigint,
    linked_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (domain, source, source_key),
    FOREIGN KEY (domain, source, source_key) REFERENCES mod.entity_records ON DELETE CASCADE
);
CREATE INDEX entity_links_entity_idx ON mod.entity_links (entity_id);

CREATE TABLE mod.entity_events (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    domain          text NOT NULL,
    event           text NOT NULL CHECK (event IN ('merge', 'split', 'undo')),
    entity_id       bigint NOT NULL,
    other_entity_id bigint,
    records         jsonb NOT NULL,
    proposal_id     bigint,
    undone_by       bigint,
    actor           text NOT NULL DEFAULT session_user,
    at              timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE mod.entity_events IS 'Every merge and split with the records it moved; mod.undo_merge reverses a merge';

CREATE TABLE mod.match_pairs (
    domain      text NOT NULL REFERENCES mod.entity_domains ON DELETE CASCADE,
    a_source    text NOT NULL,
    a_key       text NOT NULL,
    b_source    text NOT NULL,
    b_key       text NOT NULL,
    score       numeric,
    method      text NOT NULL CHECK (method IN ('identifier', 'model', 'manual')),
    decision    text NOT NULL CHECK (decision IN ('match', 'different', 'unsure')),
    fields      text[] NOT NULL DEFAULT '{}',
    reason      text,
    call_id     bigint,
    proposal_id bigint,
    pair_hash   text,
    decided_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (domain, a_source, a_key, b_source, b_key)
);
COMMENT ON TABLE mod.match_pairs IS 'Decided candidate pairs; pair_hash is the normalized attributes judged, so changed records are judged again';

CREATE TABLE mod.match_runs (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    domain      text NOT NULL REFERENCES mod.entity_domains ON DELETE CASCADE,
    state       text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'running', 'done', 'failed')),
    records     int,
    pairs       int,
    linked      int,
    proposed    int,
    error       text,
    lease_token uuid,
    lease_until timestamptz,
    worker      text,
    created_at  timestamptz NOT NULL DEFAULT now(),
    started_at  timestamptz,
    finished_at timestamptz
);
CREATE INDEX match_runs_claim_idx ON mod.match_runs (created_at) WHERE state IN ('queued', 'running');

ALTER TABLE mod.proposals DROP CONSTRAINT proposals_kind_check;
ALTER TABLE mod.proposals ADD CONSTRAINT proposals_kind_check
    CHECK (kind IN ('comment', 'crosswalk', 'mapping', 'sensitivity', 'relationship', 'quality_rule', 'task',
                    'transform', 'match'));

CREATE OR REPLACE VIEW mod.call_references AS
SELECT call_id FROM mod.work WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.crosswalks WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.resolution_queue WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.value_judgments WHERE call_id IS NOT NULL
UNION SELECT call_id FROM mod.match_pairs WHERE call_id IS NOT NULL;

-- ----------------------------------------------------------------------------
-- Setup
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.create_entity_domain(
    name         text,
    sources      jsonb,
    match_on     text[],
    identifiers  text[] DEFAULT '{}',
    survivorship jsonb  DEFAULT '{}',
    model        text   DEFAULT NULL
) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    src  text;
    cfg  jsonb;
    rel  regclass;
    attr text;
    col  text;
BEGIN
    IF jsonb_typeof(sources) IS DISTINCT FROM 'object' OR sources = '{}' THEN
        RAISE EXCEPTION 'mod.create_entity_domain: sources must map "schema.table" to {"key": "column"}';
    END IF;
    IF match_on IS NULL OR cardinality(match_on) = 0 THEN
        RAISE EXCEPTION 'mod.create_entity_domain: match_on needs at least one attribute';
    END IF;
    IF NOT identifiers <@ match_on THEN
        RAISE EXCEPTION 'mod.create_entity_domain: identifiers must also be in match_on';
    END IF;
    FOR src, cfg IN SELECT * FROM jsonb_each(sources) LOOP
        rel := to_regclass(src);
        IF rel IS NULL OR cardinality(parse_ident(src)) <> 2 THEN
            RAISE EXCEPTION 'mod.create_entity_domain: unknown source % (use schema.table)', src;
        END IF;
        FOREACH col IN ARRAY ARRAY[cfg ->> 'key', cfg ->> 'order_by'] LOOP
            CONTINUE WHEN col IS NULL;
            IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = col AND a.attnum > 0
                              AND NOT a.attisdropped) THEN
                RAISE EXCEPTION 'mod.create_entity_domain: % has no column %', src, col;
            END IF;
        END LOOP;
        IF cfg ->> 'key' IS NULL THEN
            RAISE EXCEPTION 'mod.create_entity_domain: source % needs "key"', src;
        END IF;
        FOREACH attr IN ARRAY match_on || ARRAY(SELECT jsonb_object_keys(survivorship)) LOOP
            -- "columns": {"attr": null} says this source does not have the attribute.
            CONTINUE WHEN cfg #> ARRAY['columns', attr] = 'null'::jsonb;
            col := coalesce(cfg #>> ARRAY['columns', attr], attr);
            IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = col AND a.attnum > 0
                              AND NOT a.attisdropped) AND NOT (survivorship ? attr AND NOT attr = ANY (match_on)) THEN
                RAISE EXCEPTION 'mod.create_entity_domain: % has no column % (map it with "columns": {"%": "<column>"})',
                    src, col, attr;
            END IF;
        END LOOP;
    END LOOP;
    INSERT INTO mod.entity_domains AS d (name, sources, match_on, identifiers, survivorship, model)
    VALUES (name, sources, match_on, coalesce(identifiers, '{}'), coalesce(survivorship, '{}'), model)
    ON CONFLICT ON CONSTRAINT entity_domains_pkey DO UPDATE
       SET sources = EXCLUDED.sources, match_on = EXCLUDED.match_on, identifiers = EXCLUDED.identifiers,
           survivorship = EXCLUDED.survivorship, model = EXCLUDED.model;
END $$;

CREATE FUNCTION mod.match(domain text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    rid bigint;
BEGIN
    IF NOT EXISTS (SELECT FROM mod.entity_domains d WHERE d.name = match.domain) THEN
        RAISE EXCEPTION 'mod.match: unknown entity domain %', domain;
    END IF;
    SELECT r.id INTO rid FROM mod.match_runs r WHERE r.domain = match.domain AND r.state = 'queued';
    IF rid IS NULL THEN
        INSERT INTO mod.match_runs (domain) VALUES (domain) RETURNING id INTO rid;
    END IF;
    PERFORM pg_notify('modelcall_match', domain);
    RETURN rid;
END $$;

-- ----------------------------------------------------------------------------
-- Links, merges and splits
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._entity_of(domain text, source text, source_key text) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT l.entity_id FROM mod.entity_links l
     WHERE l.domain = _entity_of.domain AND l.source = _entity_of.source AND l.source_key = _entity_of.source_key;
$$;

-- Identifier values that would conflict if two entities were merged.
CREATE FUNCTION mod._identifier_conflicts(domain text, a bigint, b bigint) RETURNS text[]
LANGUAGE sql STABLE AS $$
    WITH d AS (SELECT * FROM mod.entity_domains x WHERE x.name = _identifier_conflicts.domain),
    vals AS (
        SELECT l.entity_id, i.attr, r.norm ->> i.attr AS v
          FROM mod.entity_links l
          JOIN mod.entity_records r USING (domain, source, source_key)
          CROSS JOIN d CROSS JOIN LATERAL unnest(d.identifiers) i(attr)
         WHERE l.domain = _identifier_conflicts.domain AND l.entity_id IN (a, b) AND r.norm ->> i.attr IS NOT NULL)
    SELECT array_agg(DISTINCT x.attr)
      FROM vals x JOIN vals y ON x.attr = y.attr AND x.entity_id = a AND y.entity_id = b AND x.v <> y.v;
$$;

-- Moves every record of `loser` to `survivor`. Refuses if identifiers conflict.
CREATE FUNCTION mod._merge(domain text, survivor bigint, loser bigint, method text, proposal_id bigint DEFAULT NULL,
                           force boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    conflicts text[];
    moved     jsonb;
    keep      bigint := least(survivor, loser);
    gone      bigint := greatest(survivor, loser);
BEGIN
    IF survivor = loser THEN
        RETURN survivor;
    END IF;
    conflicts := mod._identifier_conflicts(domain, keep, gone);
    IF conflicts IS NOT NULL AND NOT force THEN
        RAISE EXCEPTION 'modelcall: entities % and % have different % (identifiers never merge)', keep, gone,
            array_to_string(conflicts, ', ');
    END IF;
    WITH m AS (
        UPDATE mod.entity_links l SET entity_id = keep, method = _merge.method, proposal_id = _merge.proposal_id,
               linked_at = now()
         WHERE l.domain = _merge.domain AND l.entity_id = gone
        RETURNING l.source, l.source_key)
    SELECT coalesce(jsonb_agg(jsonb_build_object('source', m.source, 'key', m.source_key)), '[]') INTO moved FROM m;
    UPDATE mod.entities e SET merged_into = keep WHERE e.id = gone;
    INSERT INTO mod.entity_events (domain, event, entity_id, other_entity_id, records, proposal_id)
    VALUES (domain, 'merge', keep, gone, moved, proposal_id);
    RETURN keep;
END $$;

-- Moves the given records ("schema.table:key") of an entity to a new entity.
CREATE FUNCTION mod.split(entity_id bigint, records text[]) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    e      mod.entities;
    fresh  bigint;
    moved  jsonb;
BEGIN
    SELECT * INTO e FROM mod.entities x WHERE x.id = split.entity_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.split: no entity %', entity_id;
    END IF;
    INSERT INTO mod.entities (domain) VALUES (e.domain) RETURNING id INTO fresh;
    WITH m AS (
        UPDATE mod.entity_links l SET entity_id = fresh, method = 'split', proposal_id = NULL, linked_at = now()
          FROM unnest(records) r(ref)
         WHERE l.domain = e.domain AND l.entity_id = split.entity_id
           AND l.source = split_part(r.ref, ':', 1) AND l.source_key = substr(r.ref, length(split_part(r.ref, ':', 1)) + 2)
        RETURNING l.source, l.source_key)
    SELECT coalesce(jsonb_agg(jsonb_build_object('source', m.source, 'key', m.source_key)), '[]') INTO moved FROM m;
    IF jsonb_array_length(moved) = 0 THEN
        RAISE EXCEPTION 'mod.split: none of % belong to entity %', records, entity_id
            USING HINT = 'Name records as schema.table:key; see mod.entity_members(entity_id).';
    END IF;
    INSERT INTO mod.entity_events (domain, event, entity_id, other_entity_id, records)
    VALUES (e.domain, 'split', entity_id, fresh, moved);
    -- A split pair must not be proposed again as a match by the same evidence.
    INSERT INTO mod.match_pairs AS p (domain, a_source, a_key, b_source, b_key, method, decision, reason)
    SELECT e.domain, least(x.s, y.s), CASE WHEN x.s < y.s OR (x.s = y.s AND x.k < y.k) THEN x.k ELSE y.k END,
           greatest(x.s, y.s), CASE WHEN x.s < y.s OR (x.s = y.s AND x.k < y.k) THEN y.k ELSE x.k END,
           'manual', 'different', 'split by ' || session_user
      FROM (SELECT j ->> 'source' AS s, j ->> 'key' AS k FROM jsonb_array_elements(moved) j) x
      CROSS JOIN (SELECT l.source AS s, l.source_key AS k FROM mod.entity_links l
                   WHERE l.domain = e.domain AND l.entity_id = split.entity_id) y
    ON CONFLICT ON CONSTRAINT match_pairs_pkey DO UPDATE SET method = 'manual', decision = 'different',
       reason = EXCLUDED.reason, decided_at = now();
    RETURN fresh;
END $$;

-- Reverses a merge: the records it moved go back to the entity they came from.
CREATE FUNCTION mod.undo_merge(event_id bigint) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    ev  mod.entity_events;
    eid bigint;
BEGIN
    SELECT * INTO ev FROM mod.entity_events x WHERE x.id = event_id FOR UPDATE;
    IF NOT FOUND OR ev.event <> 'merge' THEN
        RAISE EXCEPTION 'mod.undo_merge: % is not a merge event', event_id;
    END IF;
    IF ev.undone_by IS NOT NULL THEN
        RAISE EXCEPTION 'mod.undo_merge: merge % was already undone by event %', event_id, ev.undone_by;
    END IF;
    UPDATE mod.entities e SET merged_into = NULL WHERE e.id = ev.other_entity_id;
    UPDATE mod.entity_links l SET entity_id = ev.other_entity_id, method = 'undo', linked_at = now()
      FROM jsonb_array_elements(ev.records) r
     WHERE l.domain = ev.domain AND l.source = r ->> 'source' AND l.source_key = r ->> 'key'
       AND l.entity_id = ev.entity_id;
    INSERT INTO mod.entity_events (domain, event, entity_id, other_entity_id, records)
    VALUES (ev.domain, 'undo', ev.other_entity_id, ev.entity_id, ev.records)
    RETURNING id INTO eid;
    UPDATE mod.entity_events SET undone_by = eid WHERE id = event_id;
    UPDATE mod.proposals p SET status = 'superseded' WHERE p.id = ev.proposal_id AND p.status = 'applied';
    PERFORM mod._proposal_event(ev.proposal_id, 'undone', format('merge undone (event %s)', eid))
       WHERE ev.proposal_id IS NOT NULL;
    INSERT INTO mod.match_pairs AS p (domain, a_source, a_key, b_source, b_key, method, decision, reason)
    SELECT ev.domain, p0.a_source, p0.a_key, p0.b_source, p0.b_key, 'manual', 'different', 'merge undone'
      FROM mod.match_pairs p0 WHERE p0.proposal_id = ev.proposal_id
    ON CONFLICT ON CONSTRAINT match_pairs_pkey DO UPDATE SET method = 'manual', decision = 'different',
       reason = 'merge undone', decided_at = now();
    RETURN ev.other_entity_id;
END $$;

-- Merges two records' entities by hand (records as "schema.table:key").
CREATE FUNCTION mod.merge_records(domain text, a text, b text, force boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    ea bigint := mod._entity_of(domain, split_part(a, ':', 1), substr(a, length(split_part(a, ':', 1)) + 2));
    eb bigint := mod._entity_of(domain, split_part(b, ':', 1), substr(b, length(split_part(b, ':', 1)) + 2));
BEGIN
    IF ea IS NULL OR eb IS NULL THEN
        RAISE EXCEPTION 'mod.merge_records: unknown record (run mod.match first; name records as schema.table:key)';
    END IF;
    RETURN mod._merge(domain, ea, eb, 'manual', NULL, force);
END $$;

-- ----------------------------------------------------------------------------
-- Proposals of kind match
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._preview_match(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p  mod.proposals;
    ea bigint;
    eb bigint;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    ea := mod._entity_of(p.payload ->> 'domain', p.payload #>> '{a,source}', p.payload #>> '{a,key}');
    eb := mod._entity_of(p.payload ->> 'domain', p.payload #>> '{b,source}', p.payload #>> '{b,key}');
    RETURN jsonb_build_object(
        'id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status,
        'before', jsonb_build_object('a', p.payload -> 'a', 'b', p.payload -> 'b',
                                     'a_entity', ea, 'b_entity', eb,
                                     'a_records', (SELECT count(*) FROM mod.entity_links l WHERE l.entity_id = ea),
                                     'b_records', (SELECT count(*) FROM mod.entity_links l WHERE l.entity_id = eb)),
        'after', jsonb_build_object('entity', least(ea, eb), 'fields', p.payload -> 'fields', 'score', p.payload -> 'score'),
        'conflicts', to_jsonb(mod._identifier_conflicts(p.payload ->> 'domain', ea, eb)),
        'stale', ea IS NULL OR eb IS NULL OR ea = eb,
        'rationale', p.rationale, 'evidence', p.evidence);
END $$;

CREATE FUNCTION mod._apply_match(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p      mod.proposals;
    ea     bigint;
    eb     bigint;
    reason text;
    kept   bigint;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    ea := mod._entity_of(p.payload ->> 'domain', p.payload #>> '{a,source}', p.payload #>> '{a,key}');
    eb := mod._entity_of(p.payload ->> 'domain', p.payload #>> '{b,source}', p.payload #>> '{b,key}');
    IF ea IS NULL OR eb IS NULL THEN
        reason := 'a record no longer exists';
    ELSE
        BEGIN
            kept := mod._merge(p.payload ->> 'domain', ea, eb, 'reviewed', p.id, force);
        EXCEPTION WHEN OTHERS THEN
            reason := SQLERRM;
        END;
    END IF;
    IF reason IS NOT NULL THEN
        UPDATE mod.proposals SET status = 'failed', error = reason WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', reason);
        RETURN 'failed';
    END IF;
    UPDATE mod.proposals SET status = 'applied', applied_at = now(), error = NULL WHERE id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied', format('entities %s and %s merged into %s', ea, eb, kept));
    RETURN 'applied';
END $$;

ALTER FUNCTION mod._preview_other(bigint) RENAME TO _preview_other_v11;
CREATE FUNCTION mod._preview_other(proposal_id bigint) RETURNS jsonb
LANGUAGE sql AS $$
    SELECT CASE WHEN (SELECT kind FROM mod.proposals WHERE id = proposal_id) = 'match'
                THEN mod._preview_match(proposal_id) ELSE mod._preview_other_v11(proposal_id) END;
$$;

ALTER FUNCTION mod._apply_other(bigint, boolean) RENAME TO _apply_other_v11;
CREATE FUNCTION mod._apply_other(proposal_id bigint, force boolean) RETURNS text
LANGUAGE sql AS $$
    SELECT CASE WHEN (SELECT kind FROM mod.proposals WHERE id = proposal_id) = 'match'
                THEN mod._apply_match(proposal_id, force) ELSE mod._apply_other_v11(proposal_id, force) END;
$$;

CREATE FUNCTION mod.match_candidates(domain text, status text DEFAULT 'proposed')
RETURNS TABLE (proposal_id bigint, a text, b text, a_attrs jsonb, b_attrs jsonb, score numeric, fields text[],
               reason text, status text)
LANGUAGE sql STABLE AS $$
    SELECT p.id, (p.payload #>> '{a,source}') || ':' || (p.payload #>> '{a,key}'),
           (p.payload #>> '{b,source}') || ':' || (p.payload #>> '{b,key}'),
           p.payload #> '{a,attrs}', p.payload #> '{b,attrs}', (p.payload ->> 'score')::numeric,
           ARRAY(SELECT jsonb_array_elements_text(p.payload -> 'fields')), p.rationale, p.status
      FROM mod.proposals p
     WHERE p.kind = 'match' AND p.payload ->> 'domain' = match_candidates.domain
       AND (match_candidates.status IS NULL OR p.status = match_candidates.status)
     ORDER BY (p.payload ->> 'score')::numeric DESC NULLS LAST, p.id;
$$;

-- ----------------------------------------------------------------------------
-- Golden records: deterministic survivorship per attribute
--   "most_recent"          the value of the record with the highest order_by
--   {"prefer": [sources]}  the first listed source that has a value
--   "most_common"          the most frequent value (ties: most recent)
--   "longest"              the longest value
--   default                the most recent non-null value
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.golden(domain text)
RETURNS TABLE (entity_id bigint, attributes jsonb, records bigint, sources text[])
LANGUAGE plpgsql STABLE AS $$
#variable_conflict use_column
DECLARE
    d mod.entity_domains;
BEGIN
    SELECT * INTO d FROM mod.entity_domains x WHERE x.name = golden.domain;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.golden: unknown entity domain %', domain;
    END IF;
    RETURN QUERY
    WITH recs AS (
        SELECT l.entity_id, r.source, r.source_key, r.attrs, r.order_value, r.loaded_at
          FROM mod.entity_links l JOIN mod.entity_records r USING (domain, source, source_key)
         WHERE l.domain = golden.domain),
    vals AS (
        SELECT x.entity_id, a.key AS attr, a.value #>> '{}' AS v, x.source, x.order_value
          FROM recs x CROSS JOIN LATERAL jsonb_each(x.attrs) a
         WHERE a.value IS NOT NULL AND a.value <> 'null'::jsonb AND btrim(a.value #>> '{}') <> ''),
    counted AS (
        SELECT v.*, count(*) OVER (PARTITION BY v.entity_id, v.attr, v.v) AS freq FROM vals v),
    ranked AS (
        SELECT v.entity_id, v.attr, v.v,
               row_number() OVER (PARTITION BY v.entity_id, v.attr ORDER BY
                   CASE WHEN jsonb_typeof(d.survivorship -> v.attr) = 'object'
                        THEN coalesce(array_position(ARRAY(SELECT jsonb_array_elements_text(d.survivorship #> ARRAY[v.attr, 'prefer'])),
                                                     v.source), 1000) END NULLS LAST,
                   CASE WHEN d.survivorship ->> v.attr = 'most_common' THEN v.freq END DESC NULLS LAST,
                   CASE WHEN d.survivorship ->> v.attr = 'longest' THEN length(v.v) END DESC NULLS LAST,
                   v.order_value DESC NULLS LAST, v.source, v.v) AS rk
          FROM counted v)
    SELECT x.entity_id,
           (SELECT jsonb_object_agg(r.attr, r.v) FROM ranked r WHERE r.entity_id = x.entity_id AND r.rk = 1),
           count(*), array_agg(DISTINCT x.source ORDER BY x.source)
      FROM recs x
     GROUP BY x.entity_id
     ORDER BY x.entity_id;
END $$;

CREATE FUNCTION mod.entity_members(entity_id bigint)
RETURNS TABLE (record text, attrs jsonb, method text, linked_at timestamptz)
LANGUAGE sql STABLE AS $$
    SELECT l.source || ':' || l.source_key, r.attrs, l.method, l.linked_at
      FROM mod.entity_links l JOIN mod.entity_records r USING (domain, source, source_key)
     WHERE l.entity_id = entity_members.entity_id
     ORDER BY 1;
$$;

-- ----------------------------------------------------------------------------
-- Engine side
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.claim_match_run(lease interval, worker_name text) RETURNS SETOF mod.match_runs
LANGUAGE sql AS $$
    UPDATE mod.match_runs r
       SET state = 'running', lease_token = gen_random_uuid(), lease_until = now() + lease, worker = worker_name,
           started_at = coalesce(r.started_at, now())
     WHERE r.id = (SELECT id FROM mod.match_runs
                    WHERE state = 'queued' OR (state = 'running' AND lease_until < now())
                    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED)
    RETURNING r.*;
$$;

CREATE FUNCTION mod._match_lease(run_id bigint, token uuid) RETURNS mod.match_runs
LANGUAGE plpgsql AS $$
DECLARE
    r mod.match_runs;
BEGIN
    UPDATE mod.match_runs x SET lease_until = now() + interval '10 minutes'
     WHERE x.id = run_id AND x.lease_token = token AND x.state = 'running'
    RETURNING x.* INTO r;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'match run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    RETURN r;
END $$;

-- records: [{source, key, attrs, order_value}]; normalizes and upserts them.
CREATE FUNCTION mod._entity_load(run_id bigint, token uuid, records jsonb) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    r mod.match_runs := mod._match_lease(run_id, token);
    n int;
BEGIN
    INSERT INTO mod.entity_records AS e (domain, source, source_key, attrs, norm, order_value, loaded_at)
    SELECT DISTINCT ON (x ->> 'source', x ->> 'key')
           r.domain, x ->> 'source', x ->> 'key', x -> 'attrs',
           coalesce((SELECT jsonb_object_agg(a.key, mod.normalize_value(a.value #>> '{}'))
                       FROM jsonb_each(x -> 'attrs') a WHERE a.value <> 'null'::jsonb), '{}'),
           x ->> 'order_value', r.started_at
      FROM jsonb_array_elements(records) x
     ORDER BY x ->> 'source', x ->> 'key', x ->> 'order_value' DESC NULLS LAST
    ON CONFLICT ON CONSTRAINT entity_records_pkey DO UPDATE
       SET attrs = EXCLUDED.attrs, norm = EXCLUDED.norm, order_value = EXCLUDED.order_value, loaded_at = EXCLUDED.loaded_at;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;

-- Drops records that were not loaded by this run, and gives every unlinked
-- record its own new entity. Returns the number of records.
CREATE FUNCTION mod._entity_settle(run_id bigint, token uuid) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    r   mod.match_runs := mod._match_lease(run_id, token);
    rec record;
    eid bigint;
    n   int;
BEGIN
    DELETE FROM mod.entity_records e WHERE e.domain = r.domain AND e.loaded_at < r.started_at;
    FOR rec IN
        SELECT e.source, e.source_key FROM mod.entity_records e
         WHERE e.domain = r.domain
           AND NOT EXISTS (SELECT FROM mod.entity_links l WHERE l.domain = e.domain AND l.source = e.source
                              AND l.source_key = e.source_key)
    LOOP
        INSERT INTO mod.entities (domain) VALUES (r.domain) RETURNING id INTO eid;
        INSERT INTO mod.entity_links (domain, source, source_key, entity_id, method)
        VALUES (r.domain, rec.source, rec.source_key, eid, 'new');
    END LOOP;
    SELECT count(*) INTO n FROM mod.entity_records e WHERE e.domain = r.domain;
    UPDATE mod.match_runs x SET records = n WHERE x.id = run_id;
    RETURN n;
END $$;

-- pairs: [{a_source, a_key, b_source, b_key, score, method, decision, fields, reason, call_id, pair_hash}]
-- Identifier matches merge at once; model matches become proposals.
CREATE FUNCTION mod._entity_decide(run_id bigint, token uuid, pairs jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    r        mod.match_runs := mod._match_lease(run_id, token);
    x        jsonb;
    ea       bigint;
    eb       bigint;
    pid      bigint;
    n_linked   int := 0;
    n_proposed int := 0;
    ra       mod.entity_records;
    rb       mod.entity_records;
BEGIN
    FOR x IN SELECT * FROM jsonb_array_elements(_entity_decide.pairs) LOOP
        INSERT INTO mod.match_pairs AS p (domain, a_source, a_key, b_source, b_key, score, method, decision, fields,
                                          reason, call_id, pair_hash)
        VALUES (r.domain, x ->> 'a_source', x ->> 'a_key', x ->> 'b_source', x ->> 'b_key', (x ->> 'score')::numeric,
                x ->> 'method', x ->> 'decision', ARRAY(SELECT jsonb_array_elements_text(coalesce(x -> 'fields', '[]'))),
                x ->> 'reason', (x ->> 'call_id')::bigint, x ->> 'pair_hash')
        ON CONFLICT ON CONSTRAINT match_pairs_pkey DO UPDATE
           SET score = EXCLUDED.score, method = EXCLUDED.method, decision = EXCLUDED.decision, fields = EXCLUDED.fields,
               reason = EXCLUDED.reason, call_id = EXCLUDED.call_id, pair_hash = EXCLUDED.pair_hash, decided_at = now()
         WHERE p.method <> 'manual';
        CONTINUE WHEN x ->> 'decision' <> 'match';
        ea := mod._entity_of(r.domain, x ->> 'a_source', x ->> 'a_key');
        eb := mod._entity_of(r.domain, x ->> 'b_source', x ->> 'b_key');
        CONTINUE WHEN ea IS NULL OR eb IS NULL OR ea = eb;
        IF x ->> 'method' = 'identifier' THEN
            BEGIN
                PERFORM mod._merge(r.domain, ea, eb, 'identifier');
                n_linked := n_linked + 1;
            EXCEPTION WHEN OTHERS THEN
                NULL;  -- a conflicting identifier elsewhere in the clusters: leave it apart
            END;
        ELSE
            SELECT * INTO ra FROM mod.entity_records e WHERE e.domain = r.domain AND e.source = x ->> 'a_source' AND e.source_key = x ->> 'a_key';
            SELECT * INTO rb FROM mod.entity_records e WHERE e.domain = r.domain AND e.source = x ->> 'b_source' AND e.source_key = x ->> 'b_key';
            pid := mod._new_proposal(NULL, 'match',
                format('match:%s:%s:%s|%s:%s', r.domain, x ->> 'a_source', x ->> 'a_key', x ->> 'b_source', x ->> 'b_key'),
                jsonb_build_object('domain', r.domain,
                                   'a', jsonb_build_object('source', ra.source, 'key', ra.source_key, 'attrs', ra.attrs),
                                   'b', jsonb_build_object('source', rb.source, 'key', rb.source_key, 'attrs', rb.attrs),
                                   'fields', coalesce(x -> 'fields', '[]'), 'score', x -> 'score', 'call_id', x -> 'call_id'),
                x ->> 'reason', jsonb_build_object('call_id', x -> 'call_id', 'score', x -> 'score'),
                format('match run %s', run_id));
            UPDATE mod.match_pairs p SET proposal_id = pid
             WHERE p.domain = r.domain AND p.a_source = x ->> 'a_source' AND p.a_key = x ->> 'a_key'
               AND p.b_source = x ->> 'b_source' AND p.b_key = x ->> 'b_key';
            n_proposed := n_proposed + 1;
        END IF;
    END LOOP;
    UPDATE mod.match_runs m SET linked = coalesce(m.linked, 0) + n_linked,
           proposed = coalesce(m.proposed, 0) + n_proposed,
           pairs = coalesce(m.pairs, 0) + jsonb_array_length(_entity_decide.pairs)
     WHERE m.id = run_id;
    RETURN jsonb_build_object('linked', n_linked, 'proposed', n_proposed);
END $$;

CREATE FUNCTION mod._match_finish(run_id bigint, token uuid, error text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM mod._match_lease(run_id, token);
    UPDATE mod.match_runs r
       SET state = CASE WHEN _match_finish.error IS NULL THEN 'done' ELSE 'failed' END, error = _match_finish.error,
           finished_at = now(), lease_token = NULL, lease_until = NULL
     WHERE r.id = run_id;
END $$;

CREATE VIEW mod.entity_status AS
SELECT d.name AS domain,
       (SELECT count(*) FROM mod.entity_records r WHERE r.domain = d.name) AS records,
       (SELECT count(DISTINCT l.entity_id) FROM mod.entity_links l WHERE l.domain = d.name) AS entities,
       (SELECT count(*) FROM mod.proposals p WHERE p.kind = 'match' AND p.payload ->> 'domain' = d.name
           AND p.status = 'proposed') AS pending_matches,
       (SELECT count(*) FROM mod.entity_events e WHERE e.domain = d.name AND e.event = 'merge' AND e.undone_by IS NULL) AS merges,
       (SELECT max(r.finished_at) FROM mod.match_runs r WHERE r.domain = d.name AND r.state = 'done') AS last_match
  FROM mod.entity_domains d;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint),
                          mod._check_capture(), mod._check_enqueue(text, jsonb), mod._value_key(text),
                          mod._context_hash(jsonb) TO PUBLIC;

GRANT SELECT ON mod.entity_domains, mod.entity_records, mod.entities, mod.entity_links, mod.entity_events,
                mod.match_pairs, mod.match_runs, mod.entity_status TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod.golden(text), mod.entity_members(bigint), mod.match_candidates(text, text),
                          mod._entity_of(text, text, text), mod._identifier_conflicts(text, bigint, bigint),
                          mod._preview_match(bigint), mod._preview_other(bigint), mod._preview_other_v11(bigint)
TO modelcall_user;

GRANT INSERT, UPDATE, DELETE ON mod.entity_domains TO modelcall_admin;
GRANT INSERT ON mod.match_runs TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.create_entity_domain(text, jsonb, text[], text[], jsonb, text), mod.match(text)
TO modelcall_admin;

GRANT INSERT, UPDATE ON mod.entities, mod.entity_links, mod.entity_events, mod.match_pairs TO modelcall_reviewer;
GRANT EXECUTE ON FUNCTION mod._apply_match(bigint, boolean), mod._apply_other(bigint, boolean),
                          mod._apply_other_v11(bigint, boolean), mod._merge(text, bigint, bigint, text, bigint, boolean),
                          mod.split(bigint, text[]), mod.undo_merge(bigint), mod.merge_records(text, text, text, boolean)
TO modelcall_reviewer;

GRANT SELECT ON mod.entity_domains TO modelcall_engine;
GRANT SELECT, INSERT, UPDATE, DELETE ON mod.entity_records TO modelcall_engine;
GRANT SELECT, INSERT, UPDATE ON mod.entities, mod.entity_links, mod.entity_events, mod.match_pairs TO modelcall_engine;
GRANT SELECT, UPDATE ON mod.match_runs TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.claim_match_run(interval, text), mod._match_lease(bigint, uuid),
                          mod._entity_load(bigint, uuid, jsonb), mod._entity_settle(bigint, uuid),
                          mod._entity_decide(bigint, uuid, jsonb), mod._match_finish(bigint, uuid, text),
                          mod._merge(text, bigint, bigint, text, bigint, boolean), mod._entity_of(text, text, text),
                          mod._identifier_conflicts(text, bigint, bigint)
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0012_entities');
