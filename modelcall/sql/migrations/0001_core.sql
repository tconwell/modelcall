-- ============================================================================
-- modelcall core schema.
--
-- Needs no extensions. Synchronous functions (mod.classify, mod.extract,
-- ...) additionally need the sync bridge (modelcall install-bridge); without it they raise a
-- clear error.
-- ============================================================================

CREATE SCHEMA mod;
COMMENT ON SCHEMA mod IS 'modelcall: AI functions, tasks and the inference ledger';

CREATE TABLE mod.migrations (
    id         text PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- Roles (cluster-wide, so only created when missing)
-- ----------------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_user') THEN
        CREATE ROLE modelcall_user NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_admin') THEN
        CREATE ROLE modelcall_admin NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'modelcall_engine') THEN
        CREATE ROLE modelcall_engine NOLOGIN;
    END IF;
END $$;

GRANT modelcall_user TO modelcall_admin;

-- ----------------------------------------------------------------------------
-- Settings
-- ----------------------------------------------------------------------------
CREATE TABLE mod.settings (
    key         text PRIMARY KEY,
    value       text NOT NULL,
    description text
);

INSERT INTO mod.settings (key, value, description) VALUES
    ('default_model',  '',      'Model profile used when a call names none'),
    ('max_sync_calls', '100',   'Max synchronous AI calls per transaction; override with SET mod.max_sync_calls'),
    ('store_inputs',   'false', 'Store raw inputs in mod.calls (otherwise only their hash)');

-- Bridge connection details. Readable only by the schema owner; ordinary
-- callers reach the engine through the SECURITY DEFINER mod._post.
CREATE TABLE mod.bridge_config (
    key   text PRIMARY KEY,
    value text NOT NULL
);
REVOKE ALL ON mod.bridge_config FROM PUBLIC;

-- ----------------------------------------------------------------------------
-- Model profiles. No secrets: credentials stay in the engine's environment
-- and are referenced by env-var name (params.api_key_env).
-- ----------------------------------------------------------------------------
CREATE TABLE mod.models (
    name        text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    provider    text NOT NULL CHECK (provider IN ('anthropic', 'openai', 'fake')),
    model       text NOT NULL,
    params      jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(params) = 'object'),
    description text,
    version     int NOT NULL DEFAULT 1,
    updated_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON COLUMN mod.models.provider IS 'anthropic | openai (any OpenAI-compatible endpoint via params.base_url) | fake (tests)';

CREATE FUNCTION mod._models_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.params ?| ARRAY['api_key', 'apiKey', 'token', 'secret', 'password'] THEN
        RAISE EXCEPTION 'mod.models must not contain secrets'
            USING HINT = 'Put the key in the engine environment and set params.api_key_env to its variable name.';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.provider, NEW.model, NEW.params) IS DISTINCT FROM (OLD.provider, OLD.model, OLD.params) THEN
        NEW.version    := OLD.version + 1;
        NEW.updated_at := now();
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER models_guard BEFORE INSERT OR UPDATE ON mod.models
    FOR EACH ROW EXECUTE FUNCTION mod._models_guard();

-- ----------------------------------------------------------------------------
-- Tasks: named, versioned AI functions (instructions + output schema + model)
-- ----------------------------------------------------------------------------
CREATE TABLE mod.tasks (
    name            text PRIMARY KEY CHECK (name ~ '^[a-z][a-z0-9_]*$'),
    description     text,
    current_version int NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE mod.task_versions (
    task          text NOT NULL REFERENCES mod.tasks (name) ON DELETE CASCADE,
    version       int NOT NULL,
    instructions  text NOT NULL,
    output_schema jsonb,
    allow_abstain boolean NOT NULL DEFAULT false,
    model         text REFERENCES mod.models (name),
    created_at    timestamptz NOT NULL DEFAULT now(),
    created_by    text NOT NULL DEFAULT session_user,
    PRIMARY KEY (task, version)
);

-- ----------------------------------------------------------------------------
-- Calls: the ledger of every inference, and the cache.
-- Written by the engine on its own connection, so entries survive a rollback
-- of the calling transaction.
-- ----------------------------------------------------------------------------
CREATE TABLE mod.calls (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    created_at     timestamptz NOT NULL DEFAULT now(),
    fingerprint    text NOT NULL,
    task           text,
    task_version   int,
    model          text NOT NULL,
    model_version  int NOT NULL,
    provider       text NOT NULL,
    provider_model text NOT NULL,
    reported_model text,
    status         text NOT NULL CHECK (status IN ('ok', 'abstain', 'invalid', 'refused', 'error')),
    output         jsonb,
    error_code     text,
    error_message  text,
    cached_from    bigint,
    attempts       int NOT NULL DEFAULT 0,
    input_tokens   int,
    output_tokens  int,
    latency_ms     int,
    input_hash     text NOT NULL,
    input          jsonb,
    request_id     text,
    caller         text,
    source         text
);
COMMENT ON TABLE mod.calls IS 'One row per AI call, including cache hits (cached_from points at the original call)';

CREATE INDEX calls_cache_idx ON mod.calls (fingerprint, id DESC)
    WHERE status IN ('ok', 'abstain') AND cached_from IS NULL;
CREATE INDEX calls_created_idx ON mod.calls (created_at);

CREATE VIEW mod.usage AS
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
       round(avg(latency_ms) FILTER (WHERE cached_from IS NULL))::int AS avg_latency_ms
  FROM mod.calls
 GROUP BY 1, 2, 3;

CREATE FUNCTION mod.purge_calls(older_than interval) RETURNS bigint
LANGUAGE sql AS $$
    WITH d AS (DELETE FROM mod.calls WHERE created_at < now() - older_than RETURNING 1)
    SELECT count(*) FROM d;
$$;

-- ----------------------------------------------------------------------------
-- JSON Schema from a Postgres type. Composite types become objects whose
-- fields are all present and nullable (a missing value is null, not absent),
-- which keeps the schema compatible with strict structured-output modes.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._json_type(typ oid, typmod int) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t      pg_type;
    schema jsonb;
    props  jsonb := '{}';
    req    text[] := '{}';
    a      record;
BEGIN
    SELECT * INTO t FROM pg_type WHERE oid = typ;

    IF t.typtype = 'd' THEN
        RETURN mod._json_type(t.typbasetype, t.typtypmod);
    END IF;

    IF t.typtype = 'e' THEN
        RETURN jsonb_build_object('type', 'string', 'enum',
            (SELECT jsonb_agg(enumlabel ORDER BY enumsortorder) FROM pg_enum WHERE enumtypid = typ));
    END IF;

    IF t.typcategory = 'A' AND t.typelem <> 0 THEN
        RETURN jsonb_build_object('type', 'array', 'items', mod._json_type(t.typelem, -1));
    END IF;

    IF t.typtype = 'c' THEN
        FOR a IN
            SELECT att.attname, att.atttypid, att.atttypmod,
                   col_description(t.typrelid, att.attnum) AS comment
              FROM pg_attribute att
             WHERE att.attrelid = t.typrelid AND att.attnum > 0 AND NOT att.attisdropped
               -- values the database assigns itself are not extracted
               AND att.attidentity = '' AND att.attgenerated = ''
               AND NOT EXISTS (SELECT FROM pg_attrdef d
                                WHERE d.adrelid = att.attrelid AND d.adnum = att.attnum
                                  AND pg_get_expr(d.adbin, d.adrelid) LIKE 'nextval(%')
             ORDER BY att.attnum
        LOOP
            schema := mod._nullable(mod._json_type(a.atttypid, a.atttypmod));
            IF a.comment IS NOT NULL AND btrim(a.comment) <> '' THEN
                schema := schema || jsonb_build_object('description', a.comment);
            END IF;
            props := props || jsonb_build_object(a.attname, schema);
            req   := req || a.attname::text;
        END LOOP;
        schema := jsonb_build_object('type', 'object', 'properties', props,
                                     'required', to_jsonb(req), 'additionalProperties', false);
        IF obj_description(t.typrelid, 'pg_class') IS NOT NULL THEN
            schema := schema || jsonb_build_object('description', obj_description(t.typrelid, 'pg_class'));
        END IF;
        RETURN schema;
    END IF;

    RETURN CASE t.typname
        WHEN 'int2'        THEN '{"type": "integer"}'
        WHEN 'int4'        THEN '{"type": "integer"}'
        WHEN 'int8'        THEN '{"type": "integer"}'
        WHEN 'numeric'     THEN '{"type": "number"}'
        WHEN 'float4'      THEN '{"type": "number"}'
        WHEN 'float8'      THEN '{"type": "number"}'
        WHEN 'money'       THEN '{"type": "number"}'
        WHEN 'bool'        THEN '{"type": "boolean"}'
        WHEN 'date'        THEN '{"type": "string", "format": "date"}'
        WHEN 'timestamp'   THEN '{"type": "string", "format": "date-time"}'
        WHEN 'timestamptz' THEN '{"type": "string", "format": "date-time"}'
        WHEN 'time'        THEN '{"type": "string", "format": "time"}'
        WHEN 'uuid'        THEN '{"type": "string", "format": "uuid"}'
        WHEN 'json'        THEN '{}'
        WHEN 'jsonb'       THEN '{}'
        WHEN 'varchar'     THEN CASE WHEN typmod > 4
                                     THEN jsonb_build_object('type', 'string', 'maxLength', typmod - 4)
                                     ELSE '{"type": "string"}' END
        WHEN 'bpchar'      THEN CASE WHEN typmod > 4
                                     THEN jsonb_build_object('type', 'string', 'maxLength', typmod - 4)
                                     ELSE '{"type": "string"}' END
        ELSE '{"type": "string"}'
    END::jsonb;
END $$;

CREATE FUNCTION mod._nullable(schema jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN schema = '{}'::jsonb THEN schema
        WHEN schema ? 'enum' THEN jsonb_set(schema, '{enum}', (schema -> 'enum') || 'null'::jsonb)
                                  || '{"type": ["string", "null"]}'
        WHEN jsonb_typeof(schema -> 'type') = 'string'
             AND schema ->> 'type' NOT IN ('object', 'array')
            THEN jsonb_set(schema, '{type}', jsonb_build_array(schema ->> 'type', 'null'))
        ELSE jsonb_build_object('anyOf', jsonb_build_array(schema, '{"type": "null"}'::jsonb))
    END;
$$;

CREATE FUNCTION mod.schema_of(typ regtype) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT mod._json_type(typ, -1);
$$;

CREATE FUNCTION mod.enum_of(VARIADIC labels text[]) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('type', 'string', 'enum', to_jsonb(labels));
$$;

-- ----------------------------------------------------------------------------
-- Tasks API
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.create_task(
    name          text,
    instructions  text,
    output        jsonb   DEFAULT NULL,
    model         text    DEFAULT NULL,
    allow_abstain boolean DEFAULT false,
    description   text    DEFAULT NULL
) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    cur  mod.task_versions;
    new_version int;
BEGIN
    IF instructions IS NULL OR btrim(instructions) = '' THEN
        RAISE EXCEPTION 'mod.create_task: instructions are required';
    END IF;

    SELECT v.* INTO cur
      FROM mod.tasks t JOIN mod.task_versions v ON v.task = t.name AND v.version = t.current_version
     WHERE t.name = create_task.name
       FOR UPDATE OF t;

    IF FOUND THEN
        IF (cur.instructions, cur.output_schema, cur.allow_abstain, cur.model)
           IS NOT DISTINCT FROM (create_task.instructions, create_task.output, create_task.allow_abstain, create_task.model) THEN
            RETURN cur.version;
        END IF;
        new_version := cur.version + 1;
        UPDATE mod.tasks t
           SET current_version = new_version, updated_at = now(),
               description = coalesce(create_task.description, t.description)
         WHERE t.name = create_task.name;
    ELSE
        new_version := 1;
        INSERT INTO mod.tasks (name, description, current_version)
        VALUES (create_task.name, create_task.description, new_version);
    END IF;

    INSERT INTO mod.task_versions (task, version, instructions, output_schema, allow_abstain, model)
    VALUES (create_task.name, new_version, create_task.instructions, create_task.output,
            create_task.allow_abstain, create_task.model);
    RETURN new_version;
END $$;

-- ----------------------------------------------------------------------------
-- Sync bridge. This stub is replaced by modelcall install-bridge (sql/bridge/).
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._post(method text, path text, body jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    RAISE EXCEPTION 'modelcall sync bridge is not installed'
        USING ERRCODE = 'feature_not_supported',
              HINT = 'On self-hosted Postgres run: modelcall install-bridge --engine-url <url>. Elsewhere use mod.attach (tasks over tables).';
END $$;

CREATE FUNCTION mod.configure_bridge(engine_url text, engine_key text, timeout_seconds int DEFAULT 120)
RETURNS void
LANGUAGE sql AS $$
    INSERT INTO mod.bridge_config (key, value) VALUES
        ('engine_url', engine_url), ('engine_key', engine_key), ('timeout_seconds', timeout_seconds::text)
    ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
$$;

CREATE FUNCTION mod.test_connection() RETURNS jsonb
LANGUAGE sql AS $$
    SELECT mod._post('GET', '/v1/health');
$$;

-- Sends one input to the engine. Returns the result object, or NULL when the
-- call failed and on_error = 'null'.
CREATE FUNCTION mod._run(payload jsonb, on_error text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    n      int;
    cap    int;
    resp   jsonb;
    result jsonb;
BEGIN
    IF on_error NOT IN ('raise', 'null') THEN
        RAISE EXCEPTION 'on_error must be ''raise'' or ''null''';
    END IF;

    n   := coalesce(nullif(current_setting('mod.sync_calls', true), ''), '0')::int + 1;
    cap := coalesce(nullif(current_setting('mod.max_sync_calls', true), ''),
                    (SELECT value FROM mod.settings WHERE key = 'max_sync_calls'), '100')::int;
    IF n > cap THEN
        RAISE EXCEPTION 'modelcall: more than % synchronous AI calls in one transaction', cap
            USING HINT = 'For bulk work attach a task to the table instead. To raise the limit: SET mod.max_sync_calls = <n>;';
    END IF;
    PERFORM set_config('mod.sync_calls', n::text, true);

    resp := mod._post('POST', '/v1/run',
                        payload || jsonb_build_object('caller', session_user, 'source', 'sql'));

    IF (resp ->> 'http_status')::int IS DISTINCT FROM 200 THEN
        RAISE EXCEPTION 'modelcall: engine returned HTTP %: %', resp ->> 'http_status',
            coalesce(resp #>> '{body,detail,message}', resp #>> '{body,detail}', resp ->> 'body');
    END IF;

    result := resp #> '{body,results,0}';
    IF result ->> 'status' IN ('ok', 'abstain') THEN
        RETURN result;
    END IF;
    IF on_error = 'null' THEN
        RETURN NULL;
    END IF;
    RAISE EXCEPTION 'modelcall: % (%): %', result ->> 'status', result ->> 'error_code', result ->> 'error'
        USING DETAIL = format('call_id=%s', result ->> 'call_id');
END $$;

-- ----------------------------------------------------------------------------
-- Functions
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.generate(
    prompt       text,
    instructions text    DEFAULT NULL,
    model        text    DEFAULT NULL,
    use_cache    boolean DEFAULT true,
    on_error     text    DEFAULT 'raise'
) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    IF prompt IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN mod._run(jsonb_build_object(
        'spec', jsonb_build_object(
            'instructions', coalesce(instructions, 'Carry out the request in the input.')),
        'inputs', jsonb_build_array(prompt),
        'model', model, 'use_cache', use_cache), on_error) ->> 'output';
END $$;

CREATE FUNCTION mod.classify(
    content       text,
    labels        text[],
    instructions  text    DEFAULT NULL,
    allow_abstain boolean DEFAULT true,
    model         text    DEFAULT NULL,
    use_cache     boolean DEFAULT true,
    on_error      text    DEFAULT 'raise'
) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    IF labels IS NULL OR cardinality(labels) < 2 OR array_position(labels, NULL) IS NOT NULL
       OR cardinality(labels) <> (SELECT count(DISTINCT l) FROM unnest(labels) l) THEN
        RAISE EXCEPTION 'mod.classify: labels must be at least two distinct, non-null values';
    END IF;
    IF content IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN mod._run(jsonb_build_object(
        'spec', jsonb_build_object(
            'instructions', 'Classify the input into exactly one of the allowed labels.'
                            || coalesce(E'\n' || instructions, ''),
            'output_schema', mod.enum_of(VARIADIC labels),
            'allow_abstain', allow_abstain),
        'inputs', jsonb_build_array(content),
        'model', model, 'use_cache', use_cache), on_error) ->> 'output';
END $$;

CREATE FUNCTION mod.filter(
    content   text,
    condition text,
    model     text    DEFAULT NULL,
    use_cache boolean DEFAULT true,
    on_error  text    DEFAULT 'raise'
) RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
    IF condition IS NULL OR btrim(condition) = '' THEN
        RAISE EXCEPTION 'mod.filter: condition is required';
    END IF;
    IF content IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN (mod._run(jsonb_build_object(
        'spec', jsonb_build_object(
            'instructions', 'Answer true if the condition holds for the input, otherwise false.'
                            || E'\nCondition: ' || condition,
            'output_schema', '{"type": "boolean"}'::jsonb),
        'inputs', jsonb_build_array(content),
        'model', model, 'use_cache', use_cache), on_error) ->> 'output')::boolean;
END $$;

CREATE FUNCTION mod.extract_json(
    content      text,
    schema       jsonb,
    instructions text    DEFAULT NULL,
    model        text    DEFAULT NULL,
    use_cache    boolean DEFAULT true,
    on_error     text    DEFAULT 'raise'
) RETURNS jsonb
LANGUAGE plpgsql AS $$
BEGIN
    IF schema IS NULL THEN
        RAISE EXCEPTION 'mod.extract_json: schema is required';
    END IF;
    IF content IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN mod._run(jsonb_build_object(
        'spec', jsonb_build_object(
            'instructions', 'Extract the requested information from the input. Use null for anything the input does not state.'
                            || coalesce(E'\n' || instructions, ''),
            'output_schema', schema),
        'inputs', jsonb_build_array(content),
        'model', model, 'use_cache', use_cache), on_error) -> 'output';
END $$;

-- Typed extraction: the type of `target` (usually NULL::some_table) is the
-- output schema, and the result comes back as that type.
CREATE FUNCTION mod.extract(
    content      text,
    target       anyelement,
    instructions text    DEFAULT NULL,
    model        text    DEFAULT NULL,
    use_cache    boolean DEFAULT true,
    on_error     text    DEFAULT 'raise'
) RETURNS anyelement
LANGUAGE plpgsql AS $$
DECLARE
    typ    regtype := pg_typeof(target);
    t      pg_type;
    output jsonb;
    result ALIAS FOR $0;  -- the return value, as the resolved type (target%TYPE needs PostgreSQL 17)
BEGIN
    IF content IS NULL THEN
        RETURN NULL;
    END IF;
    output := mod.extract_json(content, mod.schema_of(typ), instructions, model, use_cache, on_error);
    IF output IS NULL OR output = 'null'::jsonb THEN
        RETURN NULL;
    END IF;

    SELECT * INTO t FROM pg_type WHERE oid = typ;
    IF t.typtype = 'c' THEN
        RETURN jsonb_populate_record(target, output);
    ELSIF t.typname IN ('json', 'jsonb') THEN
        EXECUTE format('SELECT $1::%s', typ) INTO result USING output;
    ELSIF t.typcategory = 'A' THEN
        EXECUTE format('SELECT array(SELECT jsonb_array_elements_text($1))::%s', typ) INTO result USING output;
    ELSE
        EXECUTE format('SELECT ($1 #>> ''{}'')::%s', typ) INTO result USING output;
    END IF;
    RETURN result;
END $$;

CREATE FUNCTION mod.run(
    task      text,
    input     jsonb,
    model     text    DEFAULT NULL,
    use_cache boolean DEFAULT true,
    on_error  text    DEFAULT 'raise'
) RETURNS jsonb
LANGUAGE plpgsql AS $$
BEGIN
    IF input IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN mod._run(jsonb_build_object(
        'task', task, 'inputs', jsonb_build_array(input),
        'model', model, 'use_cache', use_cache), on_error) -> 'output';
END $$;

CREATE FUNCTION mod.run(
    task      text,
    input     text,
    model     text    DEFAULT NULL,
    use_cache boolean DEFAULT true,
    on_error  text    DEFAULT 'raise'
) RETURNS jsonb
LANGUAGE sql AS $$
    SELECT mod.run(task, to_jsonb(input), model, use_cache, on_error);
$$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA mod FROM PUBLIC;

GRANT USAGE ON SCHEMA mod TO modelcall_user, modelcall_engine;

GRANT SELECT ON mod.models, mod.tasks, mod.task_versions, mod.settings,
                mod.calls, mod.usage TO modelcall_user;
GRANT EXECUTE ON FUNCTION
    mod.generate(text, text, text, boolean, text),
    mod.classify(text, text[], text, boolean, text, boolean, text),
    mod.filter(text, text, text, boolean, text),
    mod.extract_json(text, jsonb, text, text, boolean, text),
    mod.extract(text, anyelement, text, text, boolean, text),
    mod.run(text, jsonb, text, boolean, text),
    mod.run(text, text, text, boolean, text),
    mod.schema_of(regtype),
    mod.enum_of(text[]),
    mod._json_type(oid, int),
    mod._nullable(jsonb),
    mod._run(jsonb, text),
    mod._post(text, text, jsonb),
    mod.test_connection()
TO modelcall_user;

GRANT INSERT, UPDATE, DELETE ON mod.models, mod.tasks, mod.task_versions, mod.settings TO modelcall_admin;
GRANT DELETE ON mod.calls TO modelcall_admin;
GRANT EXECUTE ON FUNCTION mod.create_task(text, text, jsonb, text, boolean, text),
                          mod.purge_calls(interval) TO modelcall_admin;
-- configure_bridge stays owner-only: it writes the engine key.

GRANT SELECT ON mod.models, mod.tasks, mod.task_versions, mod.settings TO modelcall_engine;
GRANT SELECT, INSERT ON mod.calls TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0001_core');
