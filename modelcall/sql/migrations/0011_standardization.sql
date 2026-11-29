-- ============================================================================
-- modelcall 1.0 mapping and standardization (design-v1 sections 6 and 9).
--
-- * Large code sets: a domain may name an embedding model; the resolver then
--   ranks candidates by embedding similarity (pgvector when installed) and
--   stores the code embeddings in mod.code_embeddings.
-- * Pattern standardization: a 'transform' proposal is an expression over
--   "$value" in the mapping compiler's whitelist. Its preview runs it on real
--   values and counts failures; applied transforms are used in mappings as
--   {"transform": "name", "value": <expr>} and ad hoc with mod.transform().
-- * Mappings: delete propagation (delete_missing, delete_scope) and
--   watermark-based incremental reads (incremental: {"expr": <expr>}).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Embeddings for large code sets
-- ----------------------------------------------------------------------------
ALTER TABLE mod.domains
    ADD COLUMN embedding_model text REFERENCES mod.models (name),
    ADD COLUMN embed_threshold int NOT NULL DEFAULT 1000 CHECK (embed_threshold > 0);
COMMENT ON COLUMN mod.domains.embedding_model IS 'Model profile with embeddings (provider openai or fake); used to rank candidates in large code sets';
COMMENT ON COLUMN mod.domains.embed_threshold IS 'Code sets larger than this are ranked by embeddings when embedding_model is set';

CREATE TABLE mod.code_embeddings (
    domain     text NOT NULL REFERENCES mod.domains ON DELETE CASCADE ON UPDATE CASCADE,
    key        text NOT NULL,
    text_hash  text NOT NULL,
    embedding  real[] NOT NULL,
    model      text NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (domain, key)
);
COMMENT ON TABLE mod.code_embeddings IS 'Embeddings of code labels and aliases, kept in step with the code set by the resolver';

DROP FUNCTION mod.create_domain(text, regclass, text, text, text[], text, text, boolean);
CREATE FUNCTION mod.create_domain(
    name            text,
    target          regclass,
    key             text,
    label           text    DEFAULT NULL,
    aliases         text[]  DEFAULT '{}',
    description     text    DEFAULT NULL,
    model           text    DEFAULT NULL,
    auto_accept     boolean DEFAULT false,
    embedding_model text    DEFAULT NULL,
    embed_threshold int     DEFAULT 1000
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

    INSERT INTO mod.domains (name, target, key_column, label_column, alias_columns, description, model, auto_accept,
                             embedding_model, embed_threshold)
    VALUES (name, target, key, label, coalesce(aliases, '{}'), description, model, auto_accept,
            embedding_model, coalesce(embed_threshold, 1000))
    ON CONFLICT ON CONSTRAINT domains_pkey DO UPDATE
       SET target = EXCLUDED.target, key_column = EXCLUDED.key_column, label_column = EXCLUDED.label_column,
           alias_columns = EXCLUDED.alias_columns, description = EXCLUDED.description,
           model = EXCLUDED.model, auto_accept = EXCLUDED.auto_accept,
           embedding_model = EXCLUDED.embedding_model, embed_threshold = EXCLUDED.embed_threshold;
    -- The resolver reads the code set to rank candidates.
    EXECUTE format('GRANT SELECT ON %s TO modelcall_engine', target);
END $$;

-- ----------------------------------------------------------------------------
-- Transforms
-- ----------------------------------------------------------------------------
CREATE TYPE mod.transform_input AS (value text);

CREATE TABLE mod.transforms (
    name          text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    description   text,
    expression    jsonb NOT NULL,
    output_type   text,
    sample_column text,
    version       int NOT NULL DEFAULT 1,
    proposal_id   bigint REFERENCES mod.proposals ON DELETE SET NULL,
    updated_at    timestamptz NOT NULL DEFAULT now(),
    updated_by    text NOT NULL DEFAULT session_user
);
COMMENT ON TABLE mod.transforms IS 'Approved standardization rules: a mapping expression over "$value", run as plain SQL';

-- Replaces every string node equal to `needle` with `replacement`.
CREATE FUNCTION mod._substitute(e jsonb, needle text, replacement jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE jsonb_typeof(e)
        WHEN 'string' THEN CASE WHEN e #>> '{}' = needle THEN replacement ELSE e END
        WHEN 'array' THEN coalesce((SELECT jsonb_agg(mod._substitute(x, needle, replacement) ORDER BY i)
                                      FROM jsonb_array_elements(e) WITH ORDINALITY u(x, i)), '[]'::jsonb)
        WHEN 'object' THEN coalesce((SELECT jsonb_object_agg(k, CASE WHEN k = 'value' AND jsonb_typeof(v) <> 'object'
                                                                       AND e ?| ARRAY['resolve', 'transform'] = false
                                                                  THEN v  -- {"value": literal} stays literal
                                                                  ELSE mod._substitute(v, needle, replacement) END)
                                       FROM jsonb_each(e) x(k, v)), '{}'::jsonb)
        ELSE e END;
$$;

-- Replaces {"transform": name, "value": <expr>} nodes with the stored expressions.
CREATE FUNCTION mod._expand_transforms(e jsonb, depth int DEFAULT 0) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t mod.transforms;
BEGIN
    IF depth > 10 THEN
        RAISE EXCEPTION 'mapping: transforms nest too deeply';
    END IF;
    IF jsonb_typeof(e) = 'object' AND e ? 'transform' THEN
        SELECT * INTO t FROM mod.transforms x WHERE x.name = e ->> 'transform';
        IF NOT FOUND THEN
            RAISE EXCEPTION 'mapping: unknown transform %', e ->> 'transform';
        END IF;
        IF NOT e ? 'value' THEN
            RAISE EXCEPTION 'mapping: transform % needs value', e ->> 'transform';
        END IF;
        RETURN mod._expand_transforms(mod._substitute(t.expression, '$value', mod._expand_transforms(e -> 'value', depth + 1)),
                                      depth + 1);
    ELSIF jsonb_typeof(e) = 'object' THEN
        RETURN (SELECT jsonb_object_agg(k, mod._expand_transforms(v, depth)) FROM jsonb_each(e) x(k, v));
    ELSIF jsonb_typeof(e) = 'array' THEN
        RETURN coalesce((SELECT jsonb_agg(mod._expand_transforms(x, depth) ORDER BY i)
                           FROM jsonb_array_elements(e) WITH ORDINALITY u(x, i)), '[]'::jsonb);
    END IF;
    RETURN e;
END $$;

-- The SQL of an expression over "$value", reading the column `ref` (alias.column) of `rels`.
CREATE FUNCTION mod._compile_transform(expression jsonb, rels jsonb, ref text, mode text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF jsonb_typeof(expression) IS DISTINCT FROM 'object' AND jsonb_typeof(expression) IS DISTINCT FROM 'string' THEN
        RAISE EXCEPTION 'transform: expression must be a mapping expression over "$value"';
    END IF;
    IF position('"$value"' IN expression::text) = 0 THEN
        RAISE EXCEPTION 'transform: the expression never uses "$value"';
    END IF;
    RETURN mod._compile_expr(mod._expand_transforms(mod._substitute(expression, '$value', to_jsonb(ref))), rels, mode);
END $$;

-- Runs a transform expression on real values of a column: before and after,
-- with failures (NULL results, or values not valid for output_type) counted.
CREATE FUNCTION mod.check_transform(expression jsonb, column_name text, output_type text DEFAULT NULL,
                                    sample int DEFAULT 200) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    col      text;
    parts    text[];
    rel      regclass;
    expr_sql text;
    typ      regtype;
    res      jsonb;
BEGIN
    BEGIN
        col := mod._column_name(column_name);
        parts := parse_ident(col);
        rel := to_regclass(format('%I.%I', parts[1], parts[2]));
        expr_sql := mod._compile_transform(expression, jsonb_build_object('t', rel::oid), 't.' || parts[3], 'check');
        IF output_type IS NOT NULL THEN
            typ := to_regtype(output_type);
            IF typ IS NULL THEN
                RAISE EXCEPTION 'transform: unknown type %', output_type;
            END IF;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'error', SQLERRM);
    END;
    EXECUTE format($q$
        WITH r AS (SELECT (t.%1$I)::text AS before, (%4$s)::text AS after
                     FROM (SELECT DISTINCT %1$I FROM %2$s WHERE %1$I IS NOT NULL LIMIT %3$s) AS t),
             f AS (SELECT r.*, (r.after IS NULL %5$s) AS failed FROM r)
        SELECT jsonb_build_object(
            'checked', count(*),
            'changed', count(*) FILTER (WHERE NOT failed AND after IS DISTINCT FROM before),
            'unchanged', count(*) FILTER (WHERE NOT failed AND after = before),
            'failures', count(*) FILTER (WHERE failed),
            'examples', coalesce((jsonb_agg(jsonb_build_object('before', before, 'after', after))
                                  FILTER (WHERE NOT failed AND after IS DISTINCT FROM before)) -> 0, 'null'::jsonb),
            'changed_examples', coalesce(jsonb_path_query_array(
                jsonb_agg(jsonb_build_object('before', before, 'after', after)) FILTER (WHERE NOT failed AND after IS DISTINCT FROM before),
                '$[0 to 9]'), '[]'),
            'failure_examples', coalesce(jsonb_path_query_array(
                jsonb_agg(before) FILTER (WHERE failed), '$[0 to 9]'), '[]'))
          FROM f
    $q$, parts[3], rel, greatest(1, least(sample, 10000)), expr_sql,
         CASE WHEN typ IS NOT NULL THEN format('OR NOT %s(r.after, %L)', mod._input_check_fn(), format_type(typ, NULL)) ELSE '' END)
       INTO res;
    RETURN res - 'examples' || jsonb_build_object('ok', (res ->> 'failures')::int = 0, 'column', col, 'sql', expr_sql);
END $$;

-- Applies an approved transform to one value (ad hoc use, views).
CREATE FUNCTION mod.transform(name text, value text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t   mod.transforms;
    out_value text;
BEGIN
    SELECT * INTO t FROM mod.transforms x WHERE x.name = transform.name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.transform: unknown transform %', name;
    END IF;
    EXECUTE format('SELECT (%s)::text FROM (SELECT ($1)::text AS value) AS v',
                   mod._compile_transform(t.expression, jsonb_build_object('v', 'mod.transform_input'::regclass::oid),
                                          'v.value', 'apply'))
       INTO out_value USING value;
    RETURN out_value;
END $$;

-- ----------------------------------------------------------------------------
-- Proposal kind transform
-- ----------------------------------------------------------------------------
ALTER TABLE mod.proposals DROP CONSTRAINT proposals_kind_check;
ALTER TABLE mod.proposals ADD CONSTRAINT proposals_kind_check
    CHECK (kind IN ('comment', 'crosswalk', 'mapping', 'sensitivity', 'relationship', 'quality_rule', 'task', 'transform'));

ALTER FUNCTION mod._validate_proposal(text, jsonb, text[]) RENAME TO _validate_proposal_v9;
CREATE FUNCTION mod._validate_proposal(kind text, payload jsonb, scope text[]) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    col   text;
    parts text[];
    chk   jsonb;
BEGIN
    IF kind <> 'transform' THEN
        RETURN mod._validate_proposal_v9(kind, payload, scope);
    END IF;
    IF coalesce(payload ->> 'name', '') !~ '^[a-z][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'transform: name must be lower-case letters, digits and underscores';
    END IF;
    IF payload ->> 'column' IS NULL THEN
        RAISE EXCEPTION 'transform: column (schema.table.column) is required: the preview runs on its values';
    END IF;
    col := mod._column_name(payload ->> 'column');
    parts := parse_ident(col);
    IF scope IS NOT NULL AND NOT parts[1] = ANY (scope) THEN
        RAISE EXCEPTION 'schema % is outside this run''s scope', parts[1];
    END IF;
    IF mod.policy_level(parts[1], parts[2], parts[3]) = 'deny' THEN
        RAISE EXCEPTION 'no such object';
    END IF;
    PERFORM mod._compile_transform(payload -> 'expression', jsonb_build_object('t', to_regclass(format('%I.%I', parts[1], parts[2]))::oid),
                                   't.' || parts[3], 'check');
    IF payload ->> 'output_type' IS NOT NULL AND to_regtype(payload ->> 'output_type') IS NULL THEN
        RAISE EXCEPTION 'transform: unknown output_type %', payload ->> 'output_type';
    END IF;
    RETURN jsonb_build_object('target', 'transform:' || (payload ->> 'name'), 'payload', jsonb_strip_nulls(jsonb_build_object(
        'name', payload ->> 'name', 'description', payload ->> 'description', 'expression', payload -> 'expression',
        'column', col, 'output_type', payload ->> 'output_type',
        'before_version', (SELECT t.version FROM mod.transforms t WHERE t.name = payload ->> 'name'))));
END $$;

ALTER FUNCTION mod._preview_other(bigint) RENAME TO _preview_other_v9;
CREATE FUNCTION mod._preview_other(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p mod.proposals;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    IF p.kind <> 'transform' THEN
        RETURN mod._preview_other_v9(proposal_id);
    END IF;
    RETURN jsonb_build_object('id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status, 'after', p.payload,
                              'rationale', p.rationale, 'evidence', p.evidence,
                              'before', (SELECT to_jsonb(t) FROM mod.transforms t WHERE t.name = p.payload ->> 'name'),
                              'stale', (SELECT t.version FROM mod.transforms t WHERE t.name = p.payload ->> 'name')
                                       IS DISTINCT FROM (p.payload ->> 'before_version')::int,
                              'check', mod.check_transform(p.payload -> 'expression', p.payload ->> 'column',
                                                           p.payload ->> 'output_type'));
END $$;

ALTER FUNCTION mod._apply_other(bigint, boolean) RENAME TO _apply_other_v9;
CREATE FUNCTION mod._apply_other(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p      mod.proposals;
    reason text;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF p.kind <> 'transform' THEN
        RETURN mod._apply_other_v9(proposal_id, force);
    END IF;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    IF NOT force AND (SELECT t.version FROM mod.transforms t WHERE t.name = p.payload ->> 'name')
                     IS DISTINCT FROM (p.payload ->> 'before_version')::int THEN
        reason := 'stale: the transform changed after the proposal; check mod.preview and apply with force => true';
    ELSE
        INSERT INTO mod.transforms AS t (name, description, expression, output_type, sample_column, proposal_id)
        VALUES (p.payload ->> 'name', p.payload ->> 'description', p.payload -> 'expression', p.payload ->> 'output_type',
                p.payload ->> 'column', p.id)
        ON CONFLICT (name) DO UPDATE
           SET description = EXCLUDED.description, expression = EXCLUDED.expression, output_type = EXCLUDED.output_type,
               sample_column = EXCLUDED.sample_column, proposal_id = EXCLUDED.proposal_id, version = t.version + 1,
               updated_at = now(), updated_by = session_user;
    END IF;
    IF reason IS NOT NULL THEN
        UPDATE mod.proposals SET status = 'failed', error = reason WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', reason);
        RETURN 'failed';
    END IF;
    UPDATE mod.proposals SET status = 'applied', applied_at = now(), error = NULL WHERE id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied', format('transform %s', p.payload ->> 'name'));
    RETURN 'applied';
END $$;

-- ----------------------------------------------------------------------------
-- Mapping compiler v2: transforms, delete propagation, incremental reads
-- ----------------------------------------------------------------------------
ALTER FUNCTION mod._compile_mapping(jsonb, text) RENAME TO _compile_mapping_v1;

CREATE FUNCTION mod._compile_mapping(spec jsonb, mode text DEFAULT 'apply', watermark_from text DEFAULT NULL,
                                     watermark_to text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    expanded  jsonb;
    c         jsonb;
    rels      jsonb := '{}';
    src       jsonb;
    inc_sql   text;
    bounds    jsonb := '[]';
    scope_sql text := '';
    k         text;
    v         jsonb;
    target    regclass;
BEGIN
    IF jsonb_typeof(spec) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'mapping: the spec must be a JSON object';
    END IF;
    expanded := mod._expand_transforms(spec);
    IF spec ? 'incremental' THEN
        IF jsonb_typeof(spec -> 'incremental') <> 'object' OR NOT spec -> 'incremental' ? 'expr' THEN
            RAISE EXCEPTION 'mapping: incremental must be {"expr": <a column or expression that only grows, e.g. "c.updated_at">}';
        END IF;
        IF coalesce((spec ->> 'delete_missing')::boolean, false) THEN
            RAISE EXCEPTION 'mapping: delete_missing needs every source row, so it cannot be combined with incremental';
        END IF;
        IF watermark_from IS NOT NULL THEN
            bounds := bounds || jsonb_build_object('op', '>', 'args', jsonb_build_array(expanded #> '{incremental,expr}',
                                                                                         jsonb_build_object('value', watermark_from)));
        END IF;
        IF watermark_to IS NOT NULL THEN
            bounds := bounds || jsonb_build_object('op', '<=', 'args', jsonb_build_array(expanded #> '{incremental,expr}',
                                                                                          jsonb_build_object('value', watermark_to)));
        END IF;
        IF jsonb_array_length(bounds) > 0 THEN
            IF expanded ? 'filter' AND expanded -> 'filter' <> 'null' THEN
                bounds := bounds || jsonb_build_array(expanded -> 'filter');
            END IF;
            expanded := jsonb_set(expanded, '{filter}', CASE WHEN jsonb_array_length(bounds) = 1 THEN bounds -> 0
                                                             ELSE jsonb_build_object('op', 'and', 'args', bounds) END);
        END IF;
    END IF;

    c := mod._compile_mapping_v1(expanded, mode);

    FOR src IN SELECT * FROM jsonb_array_elements(spec -> 'sources') LOOP
        rels := rels || jsonb_build_object(src ->> 'alias', to_regclass(src ->> 'relation')::oid);
    END LOOP;
    IF spec ? 'incremental' THEN
        inc_sql := mod._compile_expr(expanded #> '{incremental,expr}', rels, mode);
        c := c || jsonb_build_object('incremental', true,
            'watermark_sql', format('SELECT max(%s)::text FROM %s%s', inc_sql, c ->> 'from_sql',
                                    -- the spec's own filter, without the watermark bounds
                                    (mod._compile_mapping_v1(mod._expand_transforms(spec), mode)) ->> 'where_sql'));
    END IF;

    IF coalesce((spec ->> 'delete_missing')::boolean, false) THEN
        IF c ->> 'mode' <> 'load' THEN
            RAISE EXCEPTION 'mapping: delete_missing applies to mode load';
        END IF;
        target := (c ->> 'target_oid')::oid::regclass;
        IF spec ? 'delete_scope' THEN
            IF jsonb_typeof(spec -> 'delete_scope') <> 'object' THEN
                RAISE EXCEPTION 'mapping: delete_scope must be {"target_column": literal, ...}';
            END IF;
            FOR k, v IN SELECT * FROM jsonb_each(spec -> 'delete_scope') LOOP
                IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = target AND a.attname = k AND a.attnum > 0
                                  AND NOT a.attisdropped) THEN
                    RAISE EXCEPTION 'mapping: delete_scope: % has no column %', target, k;
                END IF;
                scope_sql := scope_sql || format(' AND t.%I = %s', k, mod._compile_literal(v));
            END LOOP;
        END IF;
        c := c || jsonb_build_object('delete_sql', format(
            'DELETE FROM %s AS t WHERE true%s AND NOT EXISTS (SELECT FROM (%s) s WHERE %s)',
            target, scope_sql, c ->> 'select',
            (SELECT string_agg(format('t.%I = s.%I', x, x), ' AND ') FROM jsonb_array_elements_text(c -> 'key') x)));
    END IF;
    RETURN c;
END $$;

ALTER TABLE mod.mappings
    ADD COLUMN watermark        text,
    ADD COLUMN last_run_deleted bigint;
COMMENT ON COLUMN mod.mappings.watermark IS 'Highest value of incremental.expr loaded so far; the next run reads rows above it';

CREATE OR REPLACE FUNCTION mod.run_mapping(name text, force boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    m       mod.mappings;
    c       jsonb;
    n       bigint;
    d       bigint;
    high    text;
BEGIN
    SELECT * INTO m FROM mod.mappings WHERE mappings.name = run_mapping.name FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.run_mapping: no mapping %', run_mapping.name;
    END IF;
    BEGIN
        c := mod._compile_mapping(m.spec, 'apply');
        IF c ? 'watermark_sql' THEN
            EXECUTE c ->> 'watermark_sql' INTO high;
            c := mod._compile_mapping(m.spec, 'apply', m.watermark, high);
        END IF;
    EXCEPTION WHEN OTHERS THEN
        UPDATE mod.mappings SET last_run_error = 'drift: ' || SQLERRM WHERE mappings.name = m.name;
        RAISE EXCEPTION 'mod.run_mapping: % no longer compiles (drift): %', m.name, SQLERRM;
    END;
    IF c ->> 'fingerprint' <> m.fingerprint AND NOT force THEN
        RAISE EXCEPTION 'mod.run_mapping: a source or the target of % changed shape since it was applied (drift)', m.name
            USING HINT = 'Check it with mod.check_mapping((SELECT spec FROM mod.mappings WHERE name = ...)), then run with force => true.';
    END IF;
    n := 0;
    IF NOT (c ? 'watermark_sql') OR high IS NOT NULL THEN
        EXECUTE c ->> 'apply';
        GET DIAGNOSTICS n = ROW_COUNT;
    END IF;
    IF c ? 'delete_sql' THEN
        EXECUTE c ->> 'delete_sql';
        GET DIAGNOSTICS d = ROW_COUNT;
    END IF;
    UPDATE mod.mappings
       SET last_run_at = now(), last_run_rows = n, last_run_deleted = d, last_run_error = NULL,
           watermark = coalesce(high, watermark),
           fingerprint = CASE WHEN force THEN c ->> 'fingerprint' ELSE fingerprint END
     WHERE mappings.name = m.name;
    RETURN n + coalesce(d, 0);
END $$;

-- Resets an incremental mapping so its next run reads every source row again.
CREATE FUNCTION mod.reset_watermark(name text) RETURNS void
LANGUAGE sql AS $$
    UPDATE mod.mappings SET watermark = NULL WHERE mappings.name = reset_watermark.name;
$$;

-- check_mapping also reports what a delete would remove.
ALTER FUNCTION mod.check_mapping(jsonb, boolean) RENAME TO _check_mapping_v1;
CREATE FUNCTION mod.check_mapping(spec jsonb, try_insert boolean DEFAULT true) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    res jsonb := mod._check_mapping_v1(mod._expand_transforms_safe(spec), try_insert);
    c   jsonb;
    n   bigint;
BEGIN
    BEGIN
        c := mod._compile_mapping(spec, 'check');
    EXCEPTION WHEN OTHERS THEN
        RETURN res || CASE WHEN res ->> 'ok' = 'true'
                           THEN jsonb_build_object('ok', false, 'issues', (res -> 'issues')
                                || jsonb_build_array(mod._issue('error', 'compile', SQLERRM)))
                           ELSE '{}'::jsonb END;
    END;
    IF c ? 'delete_sql' THEN
        BEGIN
            EXECUTE format('SELECT count(*) FROM %s AS t WHERE %s', c ->> 'target',
                           substr(c ->> 'delete_sql', position(' WHERE ' IN c ->> 'delete_sql') + 7))
               INTO n;
            res := jsonb_set(res, '{counts,would_delete}', to_jsonb(n));
            IF n > 0 THEN
                res := jsonb_set(res, '{issues}', (res -> 'issues') || jsonb_build_array(
                    mod._issue('info', 'delete', format('%s target rows no longer produced by the mapping would be deleted', n))));
            END IF;
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
    END IF;
    RETURN res;
END $$;

CREATE FUNCTION mod._expand_transforms_safe(spec jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN mod._expand_transforms(spec);
EXCEPTION WHEN OTHERS THEN
    RETURN spec;  -- the compile step reports the problem
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint),
                          mod._check_capture(), mod._check_enqueue(text, jsonb), mod._value_key(text),
                          mod._context_hash(jsonb) TO PUBLIC;

GRANT SELECT ON mod.code_embeddings, mod.transforms TO modelcall_user;
GRANT USAGE ON TYPE mod.transform_input TO modelcall_user, modelcall_agent, modelcall_engine;
GRANT EXECUTE ON FUNCTION mod.check_transform(jsonb, text, text, int), mod.transform(text, text),
                          mod._compile_transform(jsonb, jsonb, text, text), mod._substitute(jsonb, text, jsonb),
                          mod._expand_transforms(jsonb, int), mod._expand_transforms_safe(jsonb),
                          mod._compile_mapping(jsonb, text, text, text), mod._compile_mapping_v1(jsonb, text),
                          mod.check_mapping(jsonb, boolean), mod._check_mapping_v1(jsonb, boolean),
                          mod._validate_proposal(text, jsonb, text[]), mod._validate_proposal_v9(text, jsonb, text[]),
                          mod._preview_other(bigint), mod._preview_other_v9(bigint), mod._column_name(text),
                          mod._input_is_valid(text, text), mod._input_check_fn()
TO modelcall_user, modelcall_agent;
GRANT SELECT ON mod.transforms TO modelcall_agent;

GRANT EXECUTE ON FUNCTION mod.create_domain(text, regclass, text, text, text[], text, text, boolean, text, int)
TO modelcall_admin;

GRANT INSERT, UPDATE ON mod.transforms TO modelcall_reviewer;
GRANT UPDATE ON mod.mappings TO modelcall_reviewer;
GRANT EXECUTE ON FUNCTION mod._apply_other(bigint, boolean), mod._apply_other_v9(bigint, boolean),
                          mod.run_mapping(text, boolean), mod.reset_watermark(text)
TO modelcall_reviewer;

GRANT SELECT, INSERT, UPDATE, DELETE ON mod.code_embeddings TO modelcall_engine;
GRANT EXECUTE ON FUNCTION mod._validate_proposal(text, jsonb, text[]), mod._validate_proposal_v9(text, jsonb, text[]),
                          mod._compile_transform(jsonb, jsonb, text, text), mod._substitute(jsonb, text, jsonb),
                          mod._expand_transforms(jsonb, int), mod._compile_mapping(jsonb, text, text, text),
                          mod._compile_mapping_v1(jsonb, text), mod._column_name(text)
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0011_standardization');
