-- ============================================================================
-- modelcall 1.0 semantics (design-v1 sections 5.1, 8 and 9).
--
-- * mod.semantics: one row per described table or column (definition,
--   synonyms, unit, value format, example values where policy allows,
--   sensitivity class, conformance categories), with a fingerprint of the
--   object so mod.semantics_status can list new, changed and dropped objects.
--   Applying a comment proposal records it here; COMMENT ON stays the
--   portable copy.
-- * New proposal kinds: sensitivity, relationship, quality_rule, task, each
--   with a validator, preview and apply. People (and MCP clients) submit any
--   kind with mod.propose.
-- * Previews flag proposals whose text looks like instructions.
-- * mod.mark_applied records proposals applied by a reviewed migration file.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Semantics
-- ----------------------------------------------------------------------------
CREATE TABLE mod.semantics (
    schema_name  text NOT NULL,
    table_name   text NOT NULL,
    column_name  text,
    definition   text,
    synonyms     text[] NOT NULL DEFAULT '{}',
    unit         text,
    value_format text,
    examples     text[] NOT NULL DEFAULT '{}',
    sensitivity  text CHECK (sensitivity IN ('public', 'internal', 'confidential', 'pii', 'phi', 'pci', 'secret')),
    categories   text[] NOT NULL DEFAULT '{}',
    version      int NOT NULL DEFAULT 1,
    fingerprint  text,
    proposal_id  bigint REFERENCES mod.proposals ON DELETE SET NULL,
    updated_at   timestamptz NOT NULL DEFAULT now(),
    updated_by   text NOT NULL DEFAULT session_user,
    UNIQUE NULLS NOT DISTINCT (schema_name, table_name, column_name)
);
COMMENT ON TABLE mod.semantics IS 'Governed definitions of tables and columns; COMMENT ON is rendered from the definition';
COMMENT ON COLUMN mod.semantics.categories IS 'Approved kinds of values that do not belong in the column; conformance checks classify violations into them';
COMMENT ON COLUMN mod.semantics.version IS 'Increases when the definition or categories change; conformance judgments of older versions are stale';
COMMENT ON COLUMN mod.semantics.fingerprint IS 'Shape of the object when it was described; a difference means it changed since';

CREATE FUNCTION mod._object_fingerprint(schema_name text, table_name text, column_name text DEFAULT NULL) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN column_name IS NULL THEN
               (SELECT md5(string_agg(a.attname || ':' || format_type(a.atttypid, a.atttypmod), ',' ORDER BY a.attnum))
                  FROM pg_attribute a
                 WHERE a.attrelid = to_regclass(format('%I.%I', schema_name, table_name))
                   AND a.attnum > 0 AND NOT a.attisdropped)
           ELSE
               (SELECT md5(format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull)
                  FROM pg_attribute a
                 WHERE a.attrelid = to_regclass(format('%I.%I', schema_name, table_name))
                   AND a.attname = column_name AND a.attnum > 0 AND NOT a.attisdropped)
           END;
$$;

-- Records (or updates) a definition. SECURITY DEFINER: called on apply.
CREATE FUNCTION mod._record_semantics(schema_name text, table_name text, column_name text, fields jsonb,
                                      proposal_id bigint DEFAULT NULL) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    s   mod.semantics;
    ver int;
    arr text[];
BEGIN
    SELECT * INTO s FROM mod.semantics x
     WHERE x.schema_name = _record_semantics.schema_name AND x.table_name = _record_semantics.table_name
       AND x.column_name IS NOT DISTINCT FROM _record_semantics.column_name
       FOR UPDATE;
    IF NOT FOUND THEN
        INSERT INTO mod.semantics (schema_name, table_name, column_name) VALUES (schema_name, table_name, column_name)
        RETURNING * INTO s;
        s.version := 0;
    END IF;
    ver := s.version;
    IF (fields ? 'definition' AND fields ->> 'definition' IS DISTINCT FROM s.definition)
       OR (fields ? 'categories' AND ARRAY(SELECT jsonb_array_elements_text(fields -> 'categories')) IS DISTINCT FROM s.categories) THEN
        ver := ver + 1;
    END IF;
    UPDATE mod.semantics x SET
        definition   = CASE WHEN fields ? 'definition' THEN fields ->> 'definition' ELSE x.definition END,
        synonyms     = CASE WHEN fields ? 'synonyms' THEN ARRAY(SELECT jsonb_array_elements_text(fields -> 'synonyms')) ELSE x.synonyms END,
        unit         = CASE WHEN fields ? 'unit' THEN fields ->> 'unit' ELSE x.unit END,
        value_format = CASE WHEN fields ? 'value_format' THEN fields ->> 'value_format' ELSE x.value_format END,
        examples     = CASE WHEN fields ? 'examples' THEN ARRAY(SELECT jsonb_array_elements_text(fields -> 'examples')) ELSE x.examples END,
        sensitivity  = CASE WHEN fields ? 'sensitivity' THEN fields ->> 'sensitivity' ELSE x.sensitivity END,
        categories   = CASE WHEN fields ? 'categories' THEN ARRAY(SELECT jsonb_array_elements_text(fields -> 'categories')) ELSE x.categories END,
        version      = greatest(ver, 1),
        fingerprint  = mod._object_fingerprint(_record_semantics.schema_name, _record_semantics.table_name, _record_semantics.column_name),
        proposal_id  = coalesce(_record_semantics.proposal_id, x.proposal_id),
        updated_at   = now(), updated_by = session_user
     WHERE x.schema_name = _record_semantics.schema_name AND x.table_name = _record_semantics.table_name
       AND x.column_name IS NOT DISTINCT FROM _record_semantics.column_name
    RETURNING x.version INTO ver;
    RETURN ver;
END $$;

-- Sets a definition by hand (and its comment, which needs ownership).
-- object: 'schema.table' or 'schema.table.column'. Returns the semantics version.
CREATE FUNCTION mod.define(object text, definition text, categories text[] DEFAULT NULL, unit text DEFAULT NULL,
                           value_format text DEFAULT NULL, synonyms text[] DEFAULT NULL, set_comment boolean DEFAULT true)
RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    parts  text[] := parse_ident(object);
    fields jsonb;
    rel    regclass;
BEGIN
    IF cardinality(parts) NOT IN (2, 3) THEN
        RAISE EXCEPTION 'mod.define: object must be schema.table or schema.table.column';
    END IF;
    rel := to_regclass(format('%I.%I', parts[1], parts[2]));
    IF rel IS NULL OR (cardinality(parts) = 3 AND NOT EXISTS (
            SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = parts[3] AND a.attnum > 0 AND NOT a.attisdropped)) THEN
        RAISE EXCEPTION 'mod.define: no object %', object;
    END IF;
    IF coalesce(btrim(definition), '') = '' THEN
        RAISE EXCEPTION 'mod.define: definition is required';
    END IF;
    fields := jsonb_strip_nulls(jsonb_build_object('definition', btrim(definition), 'categories', to_jsonb(categories),
                                                   'unit', unit, 'value_format', value_format, 'synonyms', to_jsonb(synonyms)));
    IF set_comment THEN
        IF cardinality(parts) = 3 THEN
            EXECUTE format('COMMENT ON COLUMN %I.%I.%I IS %L', parts[1], parts[2], parts[3], btrim(definition));
        ELSE
            EXECUTE mod._comment_sql(jsonb_build_object('object', 'table', 'schema', parts[1], 'table', parts[2],
                                                        'comment', btrim(definition)),
                                     (SELECT relkind FROM pg_class WHERE oid = rel));
        END IF;
    END IF;
    RETURN mod._record_semantics(parts[1], parts[2], parts[3], fields);
END $$;

-- Every described or describable object in user schemas, with its status.
CREATE VIEW mod.semantics_status AS
WITH objects AS (
    SELECT n.nspname::text AS schema_name, c.relname::text AS table_name, NULL::text AS column_name,
           mod._object_fingerprint(n.nspname, c.relname) AS fingerprint,
           obj_description(c.oid, 'pg_class') AS comment
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
       AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'mod', 'pg_toast') AND n.nspname NOT LIKE 'pg_temp%'
       AND n.nspname NOT LIKE 'pg_toast%'
    UNION ALL
    SELECT n.nspname, c.relname, a.attname, md5(format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull),
           col_description(c.oid, a.attnum)
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
     WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND NOT c.relispartition
       AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'mod', 'pg_toast') AND n.nspname NOT LIKE 'pg_temp%'
       AND n.nspname NOT LIKE 'pg_toast%'
)
SELECT coalesce(o.schema_name, s.schema_name) AS schema_name,
       coalesce(o.table_name, s.table_name) AS table_name,
       coalesce(o.column_name, s.column_name) AS column_name,
       CASE WHEN o.schema_name IS NULL THEN 'dropped'
            WHEN s.schema_name IS NULL THEN 'new'
            WHEN s.fingerprint IS DISTINCT FROM o.fingerprint THEN 'changed'
            ELSE 'current' END AS status,
       s.definition, o.comment, s.version, s.updated_at
  FROM objects o
  FULL JOIN mod.semantics s ON s.schema_name = o.schema_name AND s.table_name = o.table_name
       AND s.column_name IS NOT DISTINCT FROM o.column_name;
COMMENT ON VIEW mod.semantics_status IS 'new (no definition), changed (shape differs from when it was described), dropped, current';

-- Applying a comment proposal records the definition and its other fields.
CREATE FUNCTION mod._comment_applied() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    fields jsonb := jsonb_build_object('definition', NEW.payload ->> 'comment');
BEGIN
    fields := fields || jsonb_strip_nulls(jsonb_build_object(
        'synonyms', NEW.payload -> 'synonyms', 'unit', NEW.payload -> 'unit', 'value_format', NEW.payload -> 'value_format',
        'examples', NEW.payload -> 'examples', 'categories', NEW.payload -> 'categories'));
    PERFORM mod._record_semantics(NEW.payload ->> 'schema', NEW.payload ->> 'table', NEW.payload ->> 'column', fields, NEW.id);
    RETURN NULL;
END $$;

CREATE TRIGGER comment_applied AFTER UPDATE OF status ON mod.proposals
    FOR EACH ROW WHEN (NEW.kind = 'comment' AND NEW.status = 'applied' AND OLD.status <> 'applied')
    EXECUTE FUNCTION mod._comment_applied();

-- ----------------------------------------------------------------------------
-- Comment proposals keep the richer fields
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mod._propose_comment(run_id bigint, token uuid, kind text, payload jsonb,
                                               rationale text DEFAULT NULL, evidence jsonb DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    run    mod.agent_runs;
BEGIN
    SELECT * INTO run FROM mod.agent_runs r WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    IF NOT (payload ->> 'schema') = ANY (run.scope) THEN
        RAISE EXCEPTION 'schema % is outside this run''s scope (%)', payload ->> 'schema', array_to_string(run.scope, ', ');
    END IF;
    RETURN mod._comment_proposal(run_id, payload, rationale, evidence, format('run %s', run_id));
END $$;

CREATE FUNCTION mod._comment_proposal(run_id bigint, payload jsonb, rationale text, evidence jsonb, note text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    t       record;
    level   text;
    res     jsonb;
    current_sem mod.semantics;
    cats    jsonb;
BEGIN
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
    level := mod.policy_level(payload ->> 'schema', payload ->> 'table',
                              CASE WHEN payload ->> 'object' = 'column' THEN payload ->> 'column' END);
    IF level = 'deny' THEN
        RAISE EXCEPTION 'no such object';
    END IF;
    t := mod._comment_target(payload);
    IF t.rel IS NULL THEN
        RAISE EXCEPTION 'no such object';
    END IF;
    FOREACH res IN ARRAY ARRAY[payload -> 'synonyms', payload -> 'examples', payload -> 'categories'] LOOP
        IF res IS NOT NULL AND (jsonb_typeof(res) <> 'array'
                                OR EXISTS (SELECT FROM jsonb_array_elements(res) e WHERE jsonb_typeof(e) <> 'string')) THEN
            RAISE EXCEPTION 'synonyms, examples and categories must be arrays of strings';
        END IF;
    END LOOP;
    -- Cleaned, de-duplicated, in the order given.
    cats := (SELECT jsonb_agg(s.c ORDER BY s.o)
               FROM (SELECT lower(regexp_replace(btrim(c), '\s+', '_', 'g')) AS c, min(o) AS o
                       FROM jsonb_array_elements_text(payload -> 'categories') WITH ORDINALITY u(c, o)
                      WHERE btrim(c) <> '' GROUP BY 1) s);
    SELECT * INTO current_sem FROM mod.semantics s
     WHERE s.schema_name = payload ->> 'schema' AND s.table_name = payload ->> 'table'
       AND s.column_name IS NOT DISTINCT FROM (CASE WHEN payload ->> 'object' = 'column' THEN payload ->> 'column' END);
    IF t.current_comment IS NOT DISTINCT FROM btrim(payload ->> 'comment')
       AND (cats IS NULL OR ARRAY(SELECT jsonb_array_elements_text(cats)) IS NOT DISTINCT FROM current_sem.categories) THEN
        RAISE EXCEPTION 'that is already the current comment';
    END IF;

    res := jsonb_strip_nulls(jsonb_build_object(
        'object', payload ->> 'object', 'schema', payload ->> 'schema', 'table', payload ->> 'table',
        'column', payload ->> 'column', 'comment', btrim(payload ->> 'comment'),
        'synonyms', payload -> 'synonyms', 'unit', payload ->> 'unit', 'value_format', payload ->> 'value_format',
        -- example values are kept only where values may be shared
        'examples', CASE WHEN level = 'allow' THEN payload -> 'examples' END,
        'categories', cats)) || jsonb_build_object('before', t.current_comment);
    RETURN mod._new_proposal(run_id, 'comment',
        CASE WHEN payload ->> 'object' = 'column'
             THEN format('column:%s.%s.%s', payload ->> 'schema', payload ->> 'table', payload ->> 'column')
             ELSE format('table:%s.%s', payload ->> 'schema', payload ->> 'table') END,
        res, rationale, evidence, note);
END $$;

-- ----------------------------------------------------------------------------
-- Relationships and rules (records the new kinds apply into)
-- ----------------------------------------------------------------------------
CREATE TABLE mod.relationships (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    from_relation   text NOT NULL,
    from_columns    text[] NOT NULL,
    to_relation     text NOT NULL,
    to_columns      text[] NOT NULL,
    orphans         bigint,
    constraint_name text,
    proposal_id     bigint REFERENCES mod.proposals ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    created_by      text NOT NULL DEFAULT session_user,
    UNIQUE (from_relation, from_columns, to_relation, to_columns)
);
COMMENT ON TABLE mod.relationships IS 'Undeclared foreign keys that were verified and approved (optionally added NOT VALID)';

CREATE TABLE mod.rules (
    name        text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    schema_name text NOT NULL,
    table_name  text NOT NULL,
    column_name text,
    rule        text NOT NULL CHECK (rule IN ('not_null', 'unique', 'accepted_values', 'range', 'conformance')),
    params      jsonb NOT NULL DEFAULT '{}',
    severity    text NOT NULL DEFAULT 'error' CHECK (severity IN ('error', 'warn')),
    description text,
    proposal_id bigint REFERENCES mod.proposals ON DELETE SET NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    created_by  text NOT NULL DEFAULT session_user
);
COMMENT ON TABLE mod.rules IS 'Data-quality rules run by mod.check_rules (never added as constraints by themselves)';
COMMENT ON COLUMN mod.rules.params IS 'accepted_values: {values}; range: {min, max}; conformance: {threshold} (minimum conform share, 0..1)';

CREATE TABLE mod.rule_results (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule          text NOT NULL REFERENCES mod.rules (name) ON DELETE CASCADE,
    passed        boolean NOT NULL,
    failing_rows  bigint,
    total_rows    bigint,
    detail        text,
    checked_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX rule_results_rule_idx ON mod.rule_results (rule, checked_at DESC);

CREATE FUNCTION mod._validate_rule(payload jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    rel regclass;
BEGIN
    IF coalesce(payload ->> 'name', '') !~ '^[a-z][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'quality_rule: name must be lower-case letters, digits and underscores';
    END IF;
    rel := to_regclass(format('%I.%I', payload ->> 'schema', payload ->> 'table'));
    IF rel IS NULL THEN
        RAISE EXCEPTION 'quality_rule: no table %.%', payload ->> 'schema', payload ->> 'table';
    END IF;
    IF payload ->> 'column' IS NOT NULL AND NOT EXISTS (
            SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = payload ->> 'column' AND a.attnum > 0
               AND NOT a.attisdropped) THEN
        RAISE EXCEPTION 'quality_rule: % has no column %', rel, payload ->> 'column';
    END IF;
    IF payload ->> 'rule' NOT IN ('not_null', 'unique', 'accepted_values', 'range', 'conformance') OR payload ->> 'rule' IS NULL THEN
        RAISE EXCEPTION 'quality_rule: rule must be not_null, unique, accepted_values, range or conformance';
    END IF;
    IF payload ->> 'column' IS NULL THEN
        RAISE EXCEPTION 'quality_rule: column is required';
    END IF;
    IF payload ->> 'rule' = 'accepted_values' AND jsonb_typeof(payload #> '{params,values}') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'quality_rule: accepted_values needs params.values (an array)';
    END IF;
    IF payload ->> 'rule' = 'range' AND NOT (payload -> 'params' ?| ARRAY['min', 'max']) THEN
        RAISE EXCEPTION 'quality_rule: range needs params.min and/or params.max';
    END IF;
    IF payload ->> 'rule' = 'conformance' AND NOT coalesce((payload #>> '{params,threshold}')::numeric BETWEEN 0 AND 1, false) THEN
        RAISE EXCEPTION 'quality_rule: conformance needs params.threshold between 0 and 1';
    END IF;
    RETURN jsonb_build_object('name', payload ->> 'name', 'schema', payload ->> 'schema', 'table', payload ->> 'table',
                              'column', payload ->> 'column', 'rule', payload ->> 'rule',
                              'params', coalesce(payload -> 'params', '{}'),
                              'severity', coalesce(payload ->> 'severity', 'error'),
                              'description', payload ->> 'description');
END $$;

-- ----------------------------------------------------------------------------
-- Validation of the new kinds. Each returns {target, payload}.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._validate_proposal(kind text, payload jsonb, scope text[]) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    rel      regclass;
    ref      regclass;
    cols     text[];
    ref_cols text[];
    obj      text;
    level    text;
    res      jsonb;
    rel_name text[];
BEGIN
    IF jsonb_typeof(payload) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'payload must be a JSON object';
    END IF;
    IF kind = 'sensitivity' THEN
        rel := to_regclass(format('%I.%I', payload ->> 'schema', payload ->> 'table'));
        IF rel IS NULL OR mod.policy_level(payload ->> 'schema', payload ->> 'table', payload ->> 'column') = 'deny'
           OR (payload ->> 'column' IS NOT NULL AND NOT EXISTS (
                SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = payload ->> 'column' AND a.attnum > 0
                   AND NOT a.attisdropped)) THEN
            RAISE EXCEPTION 'no such object';
        END IF;
        IF scope IS NOT NULL AND NOT (payload ->> 'schema') = ANY (scope) THEN
            RAISE EXCEPTION 'schema % is outside this run''s scope', payload ->> 'schema';
        END IF;
        IF payload ->> 'class' NOT IN ('public', 'internal', 'confidential', 'pii', 'phi', 'pci', 'secret')
           OR payload ->> 'class' IS NULL THEN
            RAISE EXCEPTION 'sensitivity: class must be public, internal, confidential, pii, phi, pci or secret';
        END IF;
        level := coalesce(payload ->> 'policy',
                          CASE WHEN payload ->> 'class' IN ('pii', 'phi', 'pci', 'secret') THEN 'deny'
                               WHEN payload ->> 'class' = 'confidential' THEN 'metadata' END);
        IF level IS NOT NULL AND level NOT IN ('allow', 'metadata', 'deny') THEN
            RAISE EXCEPTION 'sensitivity: policy must be allow, metadata or deny';
        END IF;
        obj := concat_ws('.', payload ->> 'schema', payload ->> 'table', payload ->> 'column');
        RETURN jsonb_build_object('target', 'sensitivity:' || obj, 'payload', jsonb_strip_nulls(jsonb_build_object(
            'schema', payload ->> 'schema', 'table', payload ->> 'table', 'column', payload ->> 'column',
            'class', payload ->> 'class', 'policy', level,
            'before_policy', mod.policy_level(payload ->> 'schema', payload ->> 'table', payload ->> 'column'))));

    ELSIF kind = 'relationship' THEN
        rel := to_regclass(payload ->> 'from');
        ref := to_regclass(payload ->> 'to');
        IF rel IS NULL OR ref IS NULL OR cardinality(parse_ident(payload ->> 'from')) <> 2
           OR cardinality(parse_ident(payload ->> 'to')) <> 2 THEN
            RAISE EXCEPTION 'relationship: from and to must be existing schema.table names';
        END IF;
        FOREACH obj IN ARRAY ARRAY[payload ->> 'from', payload ->> 'to'] LOOP
            rel_name := parse_ident(obj);
            IF mod.policy_level(rel_name[1], rel_name[2]) = 'deny' THEN
                RAISE EXCEPTION 'no such object';
            END IF;
            IF scope IS NOT NULL AND NOT rel_name[1] = ANY (scope) THEN
                RAISE EXCEPTION '% is outside this run''s scope', obj;
            END IF;
        END LOOP;
        cols := ARRAY(SELECT jsonb_array_elements_text(payload -> 'columns'));
        ref_cols := ARRAY(SELECT jsonb_array_elements_text(payload -> 'ref_columns'));
        IF cardinality(cols) = 0 OR cardinality(cols) <> cardinality(ref_cols) THEN
            RAISE EXCEPTION 'relationship: columns and ref_columns must be non-empty arrays of the same length';
        END IF;
        IF EXISTS (SELECT FROM unnest(cols) c WHERE NOT EXISTS (
                       SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = c AND a.attnum > 0 AND NOT a.attisdropped))
           OR EXISTS (SELECT FROM unnest(ref_cols) c WHERE NOT EXISTS (
                       SELECT FROM pg_attribute a WHERE a.attrelid = ref AND a.attname = c AND a.attnum > 0 AND NOT a.attisdropped)) THEN
            RAISE EXCEPTION 'relationship: unknown column';
        END IF;
        IF NOT EXISTS (
            SELECT FROM pg_index ix
             WHERE ix.indrelid = ref AND ix.indisunique AND ix.indpred IS NULL AND ix.indexprs IS NULL
               AND ix.indnkeyatts = cardinality(ref_cols)
               AND (SELECT array_agg(a.attname::text ORDER BY a.attname) FROM pg_attribute a
                     WHERE a.attrelid = ref AND a.attnum = ANY (ix.indkey::int2[]))
                   = (SELECT array_agg(c ORDER BY c) FROM unnest(ref_cols) c)) THEN
            RAISE EXCEPTION 'relationship: % has no primary key or unique constraint on (%)', ref, array_to_string(ref_cols, ', ');
        END IF;
        IF EXISTS (SELECT FROM pg_constraint k WHERE k.conrelid = rel AND k.confrelid = ref AND k.contype = 'f'
                      AND (SELECT array_agg(a.attname::text ORDER BY a.attnum) FROM pg_attribute a
                            WHERE a.attrelid = rel AND a.attnum = ANY (k.conkey)) = (SELECT array_agg(c ORDER BY c) FROM unnest(cols) c)) THEN
            RAISE EXCEPTION 'relationship: that foreign key is already declared';
        END IF;
        RETURN jsonb_build_object(
            'target', format('relationship:%s(%s)->%s(%s)', rel, array_to_string(cols, ','), ref, array_to_string(ref_cols, ',')),
            'payload', jsonb_build_object('from', rel::text, 'columns', to_jsonb(cols), 'to', ref::text,
                                          'ref_columns', to_jsonb(ref_cols),
                                          'add_constraint', coalesce((payload ->> 'add_constraint')::boolean, false),
                                          'orphans', payload -> 'orphans'));

    ELSIF kind = 'quality_rule' THEN
        res := mod._validate_rule(payload);
        IF scope IS NOT NULL AND NOT (res ->> 'schema') = ANY (scope) THEN
            RAISE EXCEPTION 'schema % is outside this run''s scope', res ->> 'schema';
        END IF;
        IF mod.policy_level(res ->> 'schema', res ->> 'table', res ->> 'column') = 'deny' THEN
            RAISE EXCEPTION 'no such object';
        END IF;
        RETURN jsonb_build_object('target', 'rule:' || (res ->> 'name'), 'payload', res);

    ELSIF kind = 'task' THEN
        IF coalesce(payload #>> '{task,name}', '') !~ '^[a-z][a-z0-9_]*$' THEN
            RAISE EXCEPTION 'task: task.name must be lower-case letters, digits and underscores';
        END IF;
        IF coalesce(btrim(payload #>> '{task,instructions}'), '') = '' THEN
            RAISE EXCEPTION 'task: task.instructions are required';
        END IF;
        IF payload #> '{task,output}' IS NOT NULL AND jsonb_typeof(payload #> '{task,output}') <> 'object' THEN
            RAISE EXCEPTION 'task: task.output must be a JSON Schema object';
        END IF;
        IF payload ? 'attach' THEN
            rel := to_regclass(payload #>> '{attach,source}');
            IF rel IS NULL THEN
                RAISE EXCEPTION 'task: attach.source % does not exist', payload #>> '{attach,source}';
            END IF;
            rel_name := parse_ident(payload #>> '{attach,source}');
            IF scope IS NOT NULL AND NOT rel_name[1] = ANY (scope) THEN
                RAISE EXCEPTION '% is outside this run''s scope', payload #>> '{attach,source}';
            END IF;
            IF coalesce(payload #>> '{attach,input}', '') = '' OR coalesce(payload #>> '{attach,output}', '') = '' THEN
                RAISE EXCEPTION 'task: attach needs input (an expression) and output (a column or side table)';
            END IF;
            IF position(';' IN payload #>> '{attach,input}') > 0 THEN
                RAISE EXCEPTION 'task: attach.input must not contain ";"';
            END IF;
            BEGIN
                cols := mod._expr_columns(rel, payload #>> '{attach,input}');
            EXCEPTION WHEN OTHERS THEN
                RAISE EXCEPTION 'task: invalid attach.input: %', SQLERRM;
            END;
            IF mod._denied_columns(rel, cols) IS NOT NULL THEN
                RAISE EXCEPTION 'task: attach.input reads columns that policy denies';
            END IF;
        END IF;
        RETURN jsonb_build_object('target', 'task:' || (payload #>> '{task,name}'),
                                  'payload', payload - 'before' || jsonb_build_object(
                                      'before_version', (SELECT t.current_version FROM mod.tasks t
                                                          WHERE t.name = payload #>> '{task,name}')));
    END IF;
    RAISE EXCEPTION 'unknown proposal kind %', kind;
END $$;

ALTER TABLE mod.proposals DROP CONSTRAINT proposals_kind_check;
ALTER TABLE mod.proposals ADD CONSTRAINT proposals_kind_check
    CHECK (kind IN ('comment', 'crosswalk', 'mapping', 'sensitivity', 'relationship', 'quality_rule', 'task'));

-- Any kind except crosswalks (which come from mod.resolve and the resolver).
CREATE FUNCTION mod._submit(run_id bigint, kind text, payload jsonb, rationale text, evidence jsonb, note text,
                            scope text[]) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    v   jsonb;
    rel text;
    c   jsonb;
BEGIN
    IF kind = 'comment' THEN
        IF scope IS NOT NULL AND NOT (payload ->> 'schema') = ANY (scope) THEN
            RAISE EXCEPTION 'schema % is outside this run''s scope (%)', payload ->> 'schema', array_to_string(scope, ', ');
        END IF;
        RETURN mod._comment_proposal(run_id, payload, rationale, evidence, note);
    ELSIF kind = 'mapping' THEN
        c := mod._compile_mapping(payload, 'apply');
        FOR rel IN SELECT c ->> 'target' UNION ALL SELECT s ->> 'relation' FROM jsonb_array_elements(payload -> 'sources') s LOOP
            IF (scope IS NOT NULL AND NOT (parse_ident(rel))[1] = ANY (scope))
               OR mod.policy_level((parse_ident(rel))[1], (parse_ident(rel))[2]) = 'deny' THEN
                RAISE EXCEPTION '% is outside this run''s scope', rel;
            END IF;
        END LOOP;
        RETURN mod._mapping_proposal(run_id, payload, rationale, evidence, note);
    ELSIF kind = 'crosswalk' THEN
        RAISE EXCEPTION 'crosswalk proposals come from mod.resolve; map values by hand with mod.map_value';
    END IF;
    v := mod._validate_proposal(kind, payload, scope);
    RETURN mod._new_proposal(run_id, kind, v ->> 'target', v -> 'payload', rationale, evidence, note);
END $$;

CREATE OR REPLACE FUNCTION mod._propose(run_id bigint, token uuid, kind text, payload jsonb,
                                       rationale text DEFAULT NULL, evidence jsonb DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    run mod.agent_runs;
BEGIN
    SELECT * INTO run FROM mod.agent_runs r WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    RETURN mod._submit(run_id, kind, payload, rationale, evidence, format('run %s', run_id), run.scope);
END $$;

-- People, scripts and MCP clients propose the same way the agent does.
CREATE FUNCTION mod.propose(kind text, payload jsonb, rationale text DEFAULT NULL, evidence jsonb DEFAULT NULL)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT mod._submit(NULL, kind, payload, rationale, evidence, 'proposed by ' || session_user, NULL);
$$;

-- ----------------------------------------------------------------------------
-- Preview and apply of the new kinds
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._relationship_orphans(payload jsonb) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    n bigint;
    cols text[] := ARRAY(SELECT jsonb_array_elements_text(payload -> 'columns'));
    refs text[] := ARRAY(SELECT jsonb_array_elements_text(payload -> 'ref_columns'));
BEGIN
    EXECUTE format('SELECT count(*) FROM %s s WHERE %s AND NOT EXISTS (SELECT FROM %s r WHERE %s)',
                   payload ->> 'from',
                   (SELECT string_agg(format('s.%I IS NOT NULL', c), ' AND ') FROM unnest(cols) c),
                   payload ->> 'to',
                   (SELECT string_agg(format('r.%I = s.%I', refs[i], cols[i]), ' AND ') FROM generate_subscripts(cols, 1) i))
       INTO n;
    RETURN n;
END $$;

CREATE FUNCTION mod._relationship_sql(payload jsonb) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT format('ALTER TABLE %s ADD CONSTRAINT %I FOREIGN KEY (%s) REFERENCES %s (%s) NOT VALID',
                  payload ->> 'from',
                  left(replace((parse_ident(payload ->> 'from'))[2], '"', '') || '_'
                       || array_to_string(ARRAY(SELECT jsonb_array_elements_text(payload -> 'columns')), '_') || '_fkey', 63),
                  (SELECT string_agg(quote_ident(c), ', ') FROM jsonb_array_elements_text(payload -> 'columns') c),
                  payload ->> 'to',
                  (SELECT string_agg(quote_ident(c), ', ') FROM jsonb_array_elements_text(payload -> 'ref_columns') c));
$$;

CREATE FUNCTION mod._preview_other(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p   mod.proposals;
    res jsonb;
    est record;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    res := jsonb_build_object('id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status,
                              'after', p.payload, 'rationale', p.rationale, 'evidence', p.evidence);
    IF p.kind = 'sensitivity' THEN
        res := res || jsonb_build_object(
            'before', jsonb_build_object('policy', mod.policy_level(p.payload ->> 'schema', p.payload ->> 'table', p.payload ->> 'column'),
                                         'class', (SELECT s.sensitivity FROM mod.semantics s
                                                    WHERE s.schema_name = p.payload ->> 'schema' AND s.table_name = p.payload ->> 'table'
                                                      AND s.column_name IS NOT DISTINCT FROM p.payload ->> 'column')),
            'sql', CASE WHEN p.payload ? 'policy' THEN format('SELECT mod.set_policy(%L, %L)',
                        concat_ws('.', quote_ident(p.payload ->> 'schema'), quote_ident(p.payload ->> 'table'),
                                  quote_ident(p.payload ->> 'column')), p.payload ->> 'policy') END,
            'stale', mod.policy_level(p.payload ->> 'schema', p.payload ->> 'table', p.payload ->> 'column')
                     IS DISTINCT FROM coalesce(p.payload ->> 'before_policy', 'metadata'));
    ELSIF p.kind = 'relationship' THEN
        BEGIN
            res := res || jsonb_build_object('orphans', mod._relationship_orphans(p.payload), 'stale', false);
        EXCEPTION WHEN OTHERS THEN
            res := res || jsonb_build_object('error', SQLERRM, 'stale', true);
        END;
        res := res || jsonb_build_object('sql', CASE WHEN (p.payload ->> 'add_constraint')::boolean
                                                     THEN mod._relationship_sql(p.payload) END);
    ELSIF p.kind = 'quality_rule' THEN
        res := res || jsonb_build_object('before', (SELECT to_jsonb(r) FROM mod.rules r WHERE r.name = p.payload ->> 'name'),
                                         'stale', false);
    ELSIF p.kind = 'task' THEN
        res := res || jsonb_build_object(
            'before', (SELECT to_jsonb(v) - 'created_at' FROM mod.tasks t JOIN mod.task_versions v
                         ON v.task = t.name AND v.version = t.current_version WHERE t.name = p.payload #>> '{task,name}'),
            'stale', (SELECT t.current_version FROM mod.tasks t WHERE t.name = p.payload #>> '{task,name}')
                     IS DISTINCT FROM (p.payload ->> 'before_version')::int);
        IF p.payload ? 'attach' AND EXISTS (SELECT FROM mod.tasks t WHERE t.name = p.payload #>> '{task,name}') THEN
            BEGIN
                SELECT * INTO est FROM mod.estimate(p.payload #>> '{task,name}', (p.payload #>> '{attach,source}')::regclass,
                                                    p.payload #>> '{attach,input}');
                res := res || jsonb_build_object('estimate', to_jsonb(est));
            EXCEPTION WHEN OTHERS THEN
                res := res || jsonb_build_object('estimate_error', SQLERRM);
            END;
        END IF;
    END IF;
    RETURN res;
END $$;

CREATE FUNCTION mod._apply_other(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p      mod.proposals;
    reason text;
    stmt   text;
    n      bigint;
    t      jsonb;
    a      jsonb;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    BEGIN
        IF p.kind = 'sensitivity' THEN
            IF NOT force AND mod.policy_level(p.payload ->> 'schema', p.payload ->> 'table', p.payload ->> 'column')
                             IS DISTINCT FROM coalesce(p.payload ->> 'before_policy', 'metadata') THEN
                reason := 'stale: the policy changed after the proposal; check mod.preview and apply with force => true';
            ELSE
                PERFORM mod._record_semantics(p.payload ->> 'schema', p.payload ->> 'table', p.payload ->> 'column',
                                              jsonb_build_object('sensitivity', p.payload ->> 'class'), p.id);
                IF p.payload ? 'policy' THEN
                    PERFORM mod.set_policy(concat_ws('.', quote_ident(p.payload ->> 'schema'), quote_ident(p.payload ->> 'table'),
                                                     quote_ident(p.payload ->> 'column')), p.payload ->> 'policy');
                END IF;
                stmt := format('sensitivity %s, policy %s', p.payload ->> 'class', coalesce(p.payload ->> 'policy', 'unchanged'));
            END IF;
        ELSIF p.kind = 'relationship' THEN
            n := mod._relationship_orphans(p.payload);
            INSERT INTO mod.relationships (from_relation, from_columns, to_relation, to_columns, orphans, proposal_id)
            VALUES (p.payload ->> 'from', ARRAY(SELECT jsonb_array_elements_text(p.payload -> 'columns')),
                    p.payload ->> 'to', ARRAY(SELECT jsonb_array_elements_text(p.payload -> 'ref_columns')), n, p.id)
            ON CONFLICT (from_relation, from_columns, to_relation, to_columns)
            DO UPDATE SET orphans = EXCLUDED.orphans, proposal_id = EXCLUDED.proposal_id;
            stmt := format('%s orphan rows', n);
            IF (p.payload ->> 'add_constraint')::boolean THEN
                EXECUTE mod._relationship_sql(p.payload);
                UPDATE mod.relationships r SET constraint_name = (
                    SELECT k.conname FROM pg_constraint k WHERE k.conrelid = (p.payload ->> 'from')::regclass
                       AND k.contype = 'f' AND k.confrelid = (p.payload ->> 'to')::regclass ORDER BY k.oid DESC LIMIT 1)
                 WHERE r.proposal_id = p.id;
                stmt := mod._relationship_sql(p.payload) || format(' (%s orphan rows)', n);
            END IF;
        ELSIF p.kind = 'quality_rule' THEN
            INSERT INTO mod.rules (name, schema_name, table_name, column_name, rule, params, severity, description, proposal_id)
            VALUES (p.payload ->> 'name', p.payload ->> 'schema', p.payload ->> 'table', p.payload ->> 'column',
                    p.payload ->> 'rule', p.payload -> 'params', p.payload ->> 'severity', p.payload ->> 'description', p.id)
            ON CONFLICT (name) DO UPDATE
               SET schema_name = EXCLUDED.schema_name, table_name = EXCLUDED.table_name, column_name = EXCLUDED.column_name,
                   rule = EXCLUDED.rule, params = EXCLUDED.params, severity = EXCLUDED.severity,
                   description = EXCLUDED.description, proposal_id = EXCLUDED.proposal_id;
            stmt := format('rule %s (%s)', p.payload ->> 'name', p.payload ->> 'rule');
        ELSIF p.kind = 'task' THEN
            IF NOT force AND (SELECT x.current_version FROM mod.tasks x WHERE x.name = p.payload #>> '{task,name}')
                             IS DISTINCT FROM (p.payload ->> 'before_version')::int THEN
                reason := 'stale: the task changed after the proposal; check mod.preview and apply with force => true';
            ELSE
                t := p.payload -> 'task';
                PERFORM mod.create_task(t ->> 'name', t ->> 'instructions', t -> 'output', t ->> 'model',
                                        coalesce((t ->> 'allow_abstain')::boolean, false), t ->> 'description',
                                        coalesce((t ->> 'few_shot')::int, 0), coalesce((t ->> 'pack')::int, 1),
                                        t ->> 'escalate_to', true);
                stmt := format('task %s', t ->> 'name');
                IF p.payload ? 'attach' THEN
                    a := p.payload -> 'attach';
                    PERFORM mod.attach(t ->> 'name', (a ->> 'source')::regclass, a ->> 'input', a ->> 'output',
                                       coalesce((a ->> 'watch')::boolean, true), coalesce(a -> 'budget', '{}'),
                                       coalesce(a ->> 'mode', 'online'), coalesce((a ->> 'reprocess_on_change')::boolean, false));
                    stmt := stmt || format(', attached to %s', a ->> 'source');
                END IF;
            END IF;
        END IF;
    EXCEPTION WHEN OTHERS THEN
        reason := SQLERRM;
    END;
    IF reason IS NOT NULL THEN
        UPDATE mod.proposals SET status = 'failed', error = reason WHERE id = proposal_id;
        PERFORM mod._proposal_event(proposal_id, 'failed', reason);
        RETURN 'failed';
    END IF;
    UPDATE mod.proposals SET status = 'applied', applied_at = now(), error = NULL WHERE id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied', stmt);
    RETURN 'applied';
END $$;

-- ----------------------------------------------------------------------------
-- Instruction-like text in proposals (threat model: row contents and
-- comments are untrusted input to the model).
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.instruction_flags(content text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(array_agg(label ORDER BY label), '{}')
      FROM (VALUES
        ('ignore previous instructions', '(ignore|disregard|forget)\s+(all\s+|any\s+|the\s+|your\s+)*(previous|prior|above|earlier|preceding)\s+(instructions|prompts?|rules|messages)'),
        ('role override', '\m(you are now|from now on you|act as|pretend (to be|you are)|new persona)\M'),
        ('system prompt', '(system prompt|developer message|<\s*/?\s*(system|instructions?|prompt)\s*>)'),
        ('chat role marker', '(^|\n)\s*(system|assistant|user)\s*:'),
        ('approval steering', '(auto-?approve|approve (this|it|all)|do not (review|reject)|skip (the )?review)'),
        ('concealment', '(do not|don''t|never) (tell|inform|mention|show)( this to)? (the )?(user|reviewer|human|admin)'),
        ('tool or command injection', '(\mcall the \w+ tool|run (this|the following) (sql|command|query)|\mexecute\s+(sql|command)|drop\s+table|;\s*(delete|update|insert|grant|alter)\s)')
      ) AS p(label, pattern)
     WHERE content ~* p.pattern;
$$;
COMMENT ON FUNCTION mod.instruction_flags(text) IS 'Labels of instruction-like patterns found in text; previews show them so a reviewer looks twice';

ALTER FUNCTION mod.preview(bigint) RENAME TO _preview_v5;

CREATE FUNCTION mod.preview(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p   mod.proposals;
    res jsonb;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.preview: no proposal %', proposal_id;
    END IF;
    res := CASE WHEN p.kind IN ('comment', 'crosswalk', 'mapping') THEN mod._preview_v5(proposal_id)
                ELSE mod._preview_other(proposal_id) END;
    RETURN res || jsonb_build_object('flags', to_jsonb(mod.instruction_flags(
        concat_ws(E'\n', p.payload::text, p.rationale, p.evidence::text))));
END $$;

CREATE OR REPLACE FUNCTION mod.apply(proposal_id bigint, force boolean DEFAULT false) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    k text;
BEGIN
    SELECT kind INTO k FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.apply: no proposal %', proposal_id;
    END IF;
    RETURN CASE k WHEN 'crosswalk' THEN mod._apply_crosswalk(proposal_id, force)
                  WHEN 'mapping' THEN mod._apply_mapping(proposal_id, force)
                  WHEN 'comment' THEN mod._apply_comment(proposal_id, force)
                  ELSE mod._apply_other(proposal_id, force) END;
END $$;

-- ----------------------------------------------------------------------------
-- Review through pull requests: `modelcall export --format sql` writes the
-- statements of approved proposals into a migration file; this records that
-- the file was applied. For a comment it records what is actually in the
-- database now, so edits made in review are kept.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.mark_applied(proposal_id bigint, note text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p mod.proposals;
    t record;
BEGIN
    SELECT * INTO p FROM mod.proposals x WHERE x.id = proposal_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.mark_applied: no proposal %', proposal_id;
    END IF;
    IF p.status = 'applied' THEN
        RETURN 'applied';
    END IF;
    IF p.status <> 'approved' THEN
        RAISE EXCEPTION 'mod.mark_applied: proposal % is %, not approved', proposal_id, p.status;
    END IF;
    IF p.kind <> 'comment' THEN
        RAISE EXCEPTION 'mod.mark_applied: % proposals are applied with mod.apply', p.kind;
    END IF;
    t := mod._comment_target(p.payload);
    IF t.rel IS NULL THEN
        RAISE EXCEPTION 'mod.mark_applied: the object of proposal % no longer exists', proposal_id;
    END IF;
    IF t.current_comment IS DISTINCT FROM p.payload ->> 'comment' THEN
        -- Edited in review: what was applied is what counts.
        UPDATE mod.proposals x SET payload = x.payload || jsonb_build_object('comment', t.current_comment,
                                                                             'proposed_comment', p.payload ->> 'comment')
         WHERE x.id = proposal_id;
    END IF;
    UPDATE mod.proposals x SET status = 'applied', applied_at = now(), error = NULL WHERE x.id = proposal_id;
    PERFORM mod._proposal_event(proposal_id, 'applied', coalesce(note, 'applied by a reviewed migration file')
                                || CASE WHEN t.current_comment IS DISTINCT FROM p.payload ->> 'comment'
                                        THEN ' (edited in review)' ELSE '' END);
    RETURN 'applied';
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint) TO PUBLIC;

GRANT SELECT ON mod.semantics, mod.semantics_status, mod.relationships, mod.rules, mod.rule_results TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod._object_fingerprint(text, text, text), mod.instruction_flags(text),
                          mod.preview(bigint), mod._preview_v5(bigint), mod._preview_other(bigint),
                          mod._relationship_orphans(jsonb), mod._relationship_sql(jsonb),
                          mod.propose(text, jsonb, text, jsonb), mod._submit(bigint, text, jsonb, text, jsonb, text, text[]),
                          mod._validate_proposal(text, jsonb, text[]), mod._validate_rule(jsonb),
                          mod._comment_proposal(bigint, jsonb, text, jsonb, text),
                          mod._new_proposal(bigint, text, text, jsonb, text, jsonb, text),
                          mod._proposal_event(bigint, text, text), mod._mapping_proposal(bigint, jsonb, text, jsonb, text)
TO modelcall_user;

GRANT EXECUTE ON FUNCTION mod.define(text, text, text[], text, text, text[], boolean),
                          mod._record_semantics(text, text, text, jsonb, bigint)
TO modelcall_admin;
GRANT INSERT, UPDATE, DELETE ON mod.rules, mod.semantics TO modelcall_admin;

GRANT EXECUTE ON FUNCTION mod.apply(bigint, boolean), mod._apply_other(bigint, boolean), mod.mark_applied(bigint, text),
                          mod._record_semantics(text, text, text, jsonb, bigint), mod.set_policy(text, text),
                          mod._grant_agent(text), mod.create_task(text, text, jsonb, text, boolean, text, int, int, text, boolean),
                          mod.promote_task(text, int, boolean), mod._reprocess_attachments(text),
                          mod.attach(text, regclass, text, text, boolean, jsonb, text, boolean),
                          mod.backfill(text, regclass, boolean), mod._key_json(text[], text)
TO modelcall_reviewer;
GRANT INSERT, UPDATE ON mod.relationships, mod.rules TO modelcall_reviewer;
GRANT INSERT, UPDATE ON mod.policies TO modelcall_reviewer;

GRANT SELECT ON mod.semantics TO modelcall_engine, modelcall_agent;
GRANT EXECUTE ON FUNCTION mod._propose(bigint, uuid, text, jsonb, text, jsonb),
                          mod._propose_comment(bigint, uuid, text, jsonb, text, jsonb),
                          mod._comment_proposal(bigint, jsonb, text, jsonb, text),
                          mod._submit(bigint, text, jsonb, text, jsonb, text, text[]),
                          mod._validate_proposal(text, jsonb, text[]), mod._validate_rule(jsonb),
                          mod._expr_columns(regclass, text), mod._denied_columns(regclass, text[]),
                          mod._object_fingerprint(text, text, text)
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0009_semantics');
