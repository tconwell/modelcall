-- ============================================================================
-- modelcall bronze-to-silver mappings (milestone 5).
--
-- A mapping is a structured spec, never SQL text:
--   {
--     "name":     "crm_customers",
--     "target":   "silver.customers",
--     "mode":     "load" | "view",                       (default load)
--     "sources":  [{"alias": "c", "relation": "bronze.crm_contacts"},
--                  {"alias": "a", "relation": "bronze.crm_accounts", "join": "left",
--                   "on": {"op": "=", "args": ["c.account_id", "a.id"]}}],
--     "filter":   <expr>,                                  (optional)
--     "columns":  {"customer_key": <expr>, ...},          (target column -> expression)
--     "key":      ["customer_key"],                       (the grain; required for load)
--     "order_by": [{"expr": <expr>, "desc": true}]         (which row wins per key)
--   }
-- Expressions: "alias.column" | {"column": "alias.column"} | {"value": literal} |
--   {"fn": name, "args": [...]} (whitelisted functions) | {"op": op, "args": [...]} |
--   {"cast": <expr>, "to": "type"} | {"case": [{"when": <expr>, "then": <expr>}], "else": <expr>} |
--   {"resolve": "domain", "value": <expr>, "context": <expr>} (master-data crosswalks).
--
-- mod._compile_mapping turns a spec into quoted SQL: an idempotent upsert
-- (load) or a view. mod.check_mapping previews it. Mappings go through the
-- proposal review like everything else, and applied ones are versioned in
-- mod.mappings and rerun with mod.run_mapping, which refuses to run when a
-- source or target changed shape (drift) unless forced.
-- Cast checks use pg_input_is_valid on PostgreSQL 16+ and mod._input_is_valid
-- (which tries the cast) on 15.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Cast checks on every supported version.
-- ----------------------------------------------------------------------------
-- pg_input_is_valid arrived in PostgreSQL 16. On 15 this tries the cast instead.
CREATE FUNCTION mod._input_is_valid(value text, type_name text) RETURNS boolean
LANGUAGE plpgsql STABLE STRICT AS $$
BEGIN
    EXECUTE format('SELECT %L::%s', value, type_name);
    RETURN true;
EXCEPTION WHEN data_exception THEN
    RETURN false;
END $$;

-- The function generated cast checks call: the built-in where there is one.
CREATE FUNCTION mod._input_check_fn() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN current_setting('server_version_num')::int >= 160000
                THEN 'pg_input_is_valid' ELSE 'mod._input_is_valid' END
$$;

-- ----------------------------------------------------------------------------
-- Read-only crosswalk lookup (mod.resolve without the queueing), for previews.
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod.lookup(domain text, raw text, context text DEFAULT '') RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    n   text := mod.normalize_value(raw);
    d   mod.domains;
    key text;
BEGIN
    IF n IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT c.target_key INTO key FROM mod.crosswalks c
     WHERE c.domain = lookup.domain AND c.normalized = n AND c.context IN (coalesce(lookup.context, ''), '')
     ORDER BY c.context = coalesce(lookup.context, '') DESC
     LIMIT 1;
    IF FOUND THEN
        RETURN key;
    END IF;
    SELECT * INTO d FROM mod.domains WHERE name = lookup.domain;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.lookup: unknown domain %', lookup.domain;
    END IF;
    RETURN mod._exact_match(d, n);
END $$;

-- ----------------------------------------------------------------------------
-- Compiler
-- ----------------------------------------------------------------------------
-- Allowed functions and their argument counts.
CREATE FUNCTION mod._mapping_fn_arity(fn text) RETURNS int[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE lower(fn)
        WHEN 'lower' THEN '{1,1}' WHEN 'upper' THEN '{1,1}' WHEN 'initcap' THEN '{1,1}'
        WHEN 'btrim' THEN '{1,2}' WHEN 'ltrim' THEN '{1,2}' WHEN 'rtrim' THEN '{1,2}'
        WHEN 'length' THEN '{1,1}' WHEN 'left' THEN '{2,2}' WHEN 'right' THEN '{2,2}'
        WHEN 'substr' THEN '{2,3}' WHEN 'replace' THEN '{3,3}' WHEN 'translate' THEN '{3,3}'
        WHEN 'regexp_replace' THEN '{3,4}' WHEN 'split_part' THEN '{3,3}' WHEN 'strpos' THEN '{2,2}'
        WHEN 'lpad' THEN '{2,3}' WHEN 'rpad' THEN '{2,3}' WHEN 'reverse' THEN '{1,1}' WHEN 'md5' THEN '{1,1}'
        WHEN 'concat' THEN '{1,50}' WHEN 'concat_ws' THEN '{2,50}'
        WHEN 'coalesce' THEN '{1,50}' WHEN 'nullif' THEN '{2,2}' WHEN 'greatest' THEN '{1,50}' WHEN 'least' THEN '{1,50}'
        WHEN 'round' THEN '{1,2}' WHEN 'trunc' THEN '{1,2}' WHEN 'abs' THEN '{1,1}' WHEN 'ceil' THEN '{1,1}'
        WHEN 'floor' THEN '{1,1}'
        WHEN 'to_date' THEN '{2,2}' WHEN 'to_timestamp' THEN '{1,2}' WHEN 'to_number' THEN '{2,2}'
        WHEN 'to_char' THEN '{2,2}' WHEN 'date_trunc' THEN '{2,2}' WHEN 'make_date' THEN '{3,3}'
    END::int[];
$$;

CREATE FUNCTION mod._compile_column(ref text, rels jsonb) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    alias text;
    col   text;
BEGIN
    IF position('.' IN ref) > 0 THEN
        alias := split_part(ref, '.', 1);
        col := substr(ref, length(alias) + 2);
    ELSIF (SELECT count(*) FROM jsonb_object_keys(rels)) = 1 THEN
        alias := (SELECT k FROM jsonb_object_keys(rels) k);
        col := ref;
    ELSE
        RAISE EXCEPTION 'mapping: column reference % needs an alias (alias.column)', ref;
    END IF;
    IF NOT rels ? alias THEN
        RAISE EXCEPTION 'mapping: unknown alias % in %', alias, ref;
    END IF;
    IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = (rels ->> alias)::oid AND a.attname = col
                      AND a.attnum > 0 AND NOT a.attisdropped) THEN
        RAISE EXCEPTION 'mapping: % has no column %', (rels ->> alias)::oid::regclass, col;
    END IF;
    RETURN format('%I.%I', alias, col);
END $$;

CREATE FUNCTION mod._compile_literal(v jsonb) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN CASE jsonb_typeof(v)
        WHEN 'null' THEN 'NULL'
        WHEN 'string' THEN quote_literal(v #>> '{}')
        WHEN 'number' THEN '(' || (v #>> '{}')::numeric::text || ')'
        WHEN 'boolean' THEN CASE WHEN (v #>> '{}')::boolean THEN 'true' ELSE 'false' END
    END;
END $$;

-- mode 'apply' compiles what runs; mode 'check' makes casts safe (invalid -> NULL)
-- and uses mod.lookup instead of mod.resolve, so previews never fail or write.
CREATE FUNCTION mod._compile_expr(e jsonb, rels jsonb, mode text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t     text := jsonb_typeof(e);
    arity int[];
    args  text[];
    n     int;
    op    text;
    typ   regtype;
    inner_sql text;
    branch jsonb;
    out   text;
BEGIN
    IF e IS NULL OR t = 'null' THEN
        RETURN 'NULL';
    ELSIF t IN ('number', 'boolean') THEN
        RETURN mod._compile_literal(e);
    ELSIF t = 'string' THEN
        RETURN mod._compile_column(e #>> '{}', rels);
    ELSIF t <> 'object' THEN
        RAISE EXCEPTION 'mapping: cannot compile expression %', e;
    END IF;

    IF e ? 'column' THEN
        RETURN mod._compile_column(e ->> 'column', rels);
    ELSIF e ? 'value' AND NOT e ? 'resolve' THEN  -- {resolve, value, context} has a value too
        IF jsonb_typeof(e -> 'value') NOT IN ('null', 'string', 'number', 'boolean') THEN
            RAISE EXCEPTION 'mapping: value must be a string, number, boolean or null';
        END IF;
        RETURN mod._compile_literal(e -> 'value');
    END IF;

    IF e ? 'args' AND jsonb_typeof(e -> 'args') <> 'array' THEN
        RAISE EXCEPTION 'mapping: args must be an array in %', e;
    END IF;
    SELECT array_agg(mod._compile_expr(a, rels, mode) ORDER BY i), count(*)
      INTO args, n
      FROM jsonb_array_elements(coalesce(e -> 'args', '[]')) WITH ORDINALITY u(a, i);

    IF e ? 'fn' THEN
        arity := mod._mapping_fn_arity(e ->> 'fn');
        IF arity IS NULL THEN
            RAISE EXCEPTION 'mapping: function % is not allowed', e ->> 'fn'
                USING HINT = 'Allowed: lower, upper, initcap, btrim, ltrim, rtrim, length, left, right, substr, replace, '
                             'translate, regexp_replace, split_part, strpos, lpad, rpad, reverse, md5, concat, concat_ws, '
                             'coalesce, nullif, greatest, least, round, trunc, abs, ceil, floor, to_date, to_timestamp, '
                             'to_number, to_char, date_trunc, make_date';
        END IF;
        IF n NOT BETWEEN arity[1] AND arity[2] THEN
            RAISE EXCEPTION 'mapping: % takes % to % arguments, not %', e ->> 'fn', arity[1], arity[2], n;
        END IF;
        RETURN format('%s(%s)', lower(e ->> 'fn'), array_to_string(args, ', '));
    ELSIF e ? 'op' THEN
        op := lower(e ->> 'op');
        IF op IN ('+', '-', '*', '/', '%', '||', '=', '<>', '!=', '<', '<=', '>', '>=', 'like', 'ilike') THEN
            IF n <> 2 THEN
                RAISE EXCEPTION 'mapping: operator % takes 2 arguments', op;
            END IF;
            RETURN format('(%s %s %s)', args[1], upper(op), args[2]);
        ELSIF op IN ('and', 'or') THEN
            IF n < 2 THEN
                RAISE EXCEPTION 'mapping: % takes at least 2 arguments', op;
            END IF;
            RETURN '(' || array_to_string(args, ' ' || upper(op) || ' ') || ')';
        ELSIF op = 'not' AND n = 1 THEN
            RETURN format('(NOT %s)', args[1]);
        ELSIF op = 'is null' AND n = 1 THEN
            RETURN format('(%s IS NULL)', args[1]);
        ELSIF op = 'is not null' AND n = 1 THEN
            RETURN format('(%s IS NOT NULL)', args[1]);
        ELSIF op = 'in' AND n >= 2 THEN
            RETURN format('(%s IN (%s))', args[1], array_to_string(args[2:], ', '));
        END IF;
        RAISE EXCEPTION 'mapping: operator % is not allowed (or has the wrong number of arguments)', e ->> 'op';
    ELSIF e ? 'cast' THEN
        typ := to_regtype(e ->> 'to');
        IF typ IS NULL THEN
            RAISE EXCEPTION 'mapping: unknown type %', e ->> 'to';
        END IF;
        inner_sql := mod._compile_expr(e -> 'cast', rels, mode);
        IF mode = 'check' THEN
            RETURN format('(CASE WHEN %3$s((%1$s)::text, %2$L) THEN (%1$s)::%2$s END)',
                          inner_sql, format_type(typ, NULL), mod._input_check_fn());
        END IF;
        RETURN format('((%s)::%s)', inner_sql, format_type(typ, NULL));
    ELSIF e ? 'case' THEN
        IF jsonb_typeof(e -> 'case') <> 'array' OR jsonb_array_length(e -> 'case') = 0 THEN
            RAISE EXCEPTION 'mapping: case needs a non-empty array of {when, then}';
        END IF;
        out := 'CASE';
        FOR branch IN SELECT * FROM jsonb_array_elements(e -> 'case') LOOP
            out := out || format(' WHEN %s THEN %s', mod._compile_expr(branch -> 'when', rels, mode),
                                 mod._compile_expr(branch -> 'then', rels, mode));
        END LOOP;
        IF e ? 'else' THEN
            out := out || ' ELSE ' || mod._compile_expr(e -> 'else', rels, mode);
        END IF;
        RETURN '(' || out || ' END)';
    ELSIF e ? 'resolve' THEN
        IF NOT EXISTS (SELECT FROM mod.domains WHERE name = e ->> 'resolve') THEN
            RAISE EXCEPTION 'mapping: unknown domain %', e ->> 'resolve';
        END IF;
        RETURN format('%s(%L, (%s)::text, coalesce((%s)::text, %L))',
                      CASE WHEN mode = 'check' THEN 'mod.lookup' ELSE 'mod.resolve' END, e ->> 'resolve',
                      mod._compile_expr(e -> 'value', rels, mode),
                      CASE WHEN e ? 'context' THEN mod._compile_expr(e -> 'context', rels, mode) ELSE 'NULL' END, '');
    END IF;
    RAISE EXCEPTION 'mapping: unknown expression %', e
        USING HINT = 'Use "alias.column", {value}, {fn, args}, {op, args}, {cast, to}, {case, else} or {resolve, value, context}';
END $$;

-- All sub-expressions of `e` that are objects with key `k`.
CREATE FUNCTION mod._expr_nodes(e jsonb, k text) RETURNS SETOF jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v jsonb;
BEGIN
    IF jsonb_typeof(e) = 'object' THEN
        IF e ? k THEN
            RETURN NEXT e;
        END IF;
        FOR v IN SELECT value FROM jsonb_each(e) LOOP
            RETURN QUERY SELECT * FROM mod._expr_nodes(v, k);
        END LOOP;
    ELSIF jsonb_typeof(e) = 'array' THEN
        FOR v IN SELECT value FROM jsonb_array_elements(e) LOOP
            RETURN QUERY SELECT * FROM mod._expr_nodes(v, k);
        END LOOP;
    END IF;
END $$;

-- Shape of the relations a mapping reads and writes; a change means drift.
CREATE FUNCTION mod._relations_fingerprint(rels oid[]) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT md5(coalesce(string_agg(format('%s:%s:%s:%s', a.attrelid::regclass, a.attname,
                                          format_type(a.atttypid, a.atttypmod), a.attnotnull),
                                   ',' ORDER BY a.attrelid::regclass::text, a.attnum), ''))
      FROM pg_attribute a
     WHERE a.attrelid = ANY (rels) AND a.attnum > 0 AND NOT a.attisdropped;
$$;

-- Validates and compiles a spec. Raises on any problem. Returns:
--   name, mode, target, select (the deduplicated SELECT), rows_select (without
--   dedup), from_sql (FROM ... JOIN ...), where_sql, apply (the statement to
--   run), columns, key, required (NOT NULL target columns), relations (oids),
--   casts / resolves (per column: compiled check expressions), fingerprint.
CREATE FUNCTION mod._compile_mapping(spec jsonb, mode text DEFAULT 'apply') RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    name      text := spec ->> 'name';
    kind      text := coalesce(spec ->> 'mode', 'load');
    target    regclass;
    target_name text[];
    rels      jsonb := '{}';
    oids      oid[] := '{}';
    src       jsonb;
    rel       regclass;
    alias     text;
    i         int := 0;
    from_sql  text := '';
    where_sql text := '';
    col       text;
    expr      jsonb;
    exprs     jsonb := '{}';    -- target column -> compiled SQL
    select_list text[] := '{}';
    columns   text[] := '{}';
    key       text[] := '{}';
    key_exprs text[] := '{}';
    order_sql text[] := '{}';
    required  text[] := '{}';
    missing   text;
    casts     jsonb := '[]';
    resolves  jsonb := '[]';
    node      jsonb;
    select_sql text;
    rows_sql  text;
    apply_sql text;
    updates   text[];
BEGIN
    IF jsonb_typeof(spec) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'mapping: the spec must be a JSON object';
    END IF;
    IF name IS NULL OR name !~ '^[a-z][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'mapping: name must be lower-case letters, digits and underscores';
    END IF;
    IF kind NOT IN ('load', 'view') THEN
        RAISE EXCEPTION 'mapping: mode must be load or view';
    END IF;

    -- Target
    target_name := parse_ident(coalesce(spec ->> 'target', ''));
    IF cardinality(target_name) <> 2 THEN
        RAISE EXCEPTION 'mapping: target must be schema.table';
    END IF;
    target := to_regclass(spec ->> 'target');
    IF kind = 'load' THEN
        IF target IS NULL OR (SELECT relkind FROM pg_class WHERE oid = target) NOT IN ('r', 'p') THEN
            RAISE EXCEPTION 'mapping: target % must be an existing table for mode load', spec ->> 'target';
        END IF;
        oids := oids || target::oid;
    ELSIF target IS NOT NULL AND (SELECT relkind FROM pg_class WHERE oid = target) <> 'v' THEN
        RAISE EXCEPTION 'mapping: % exists and is not a view', target;
    END IF;

    -- Sources and joins
    IF jsonb_typeof(spec -> 'sources') IS DISTINCT FROM 'array' OR jsonb_array_length(spec -> 'sources') = 0 THEN
        RAISE EXCEPTION 'mapping: sources must be a non-empty array';
    END IF;
    FOR src IN SELECT * FROM jsonb_array_elements(spec -> 'sources') LOOP
        i := i + 1;
        alias := src ->> 'alias';
        IF alias IS NULL OR alias !~ '^[a-z_][a-z0-9_]*$' THEN
            RAISE EXCEPTION 'mapping: source % needs an alias of lower-case letters, digits and underscores', i;
        END IF;
        IF rels ? alias THEN
            RAISE EXCEPTION 'mapping: alias % is used twice', alias;
        END IF;
        rel := to_regclass(src ->> 'relation');
        IF rel IS NULL OR cardinality(parse_ident(src ->> 'relation')) <> 2 THEN
            RAISE EXCEPTION 'mapping: unknown source relation % (use schema.table)', src ->> 'relation';
        END IF;
        IF rel = target THEN
            RAISE EXCEPTION 'mapping: the target cannot also be a source';
        END IF;
        rels := rels || jsonb_build_object(alias, rel::oid);
        oids := oids || rel::oid;
        IF i = 1 THEN
            IF src ? 'join' OR src ? 'on' THEN
                RAISE EXCEPTION 'mapping: the first source is the base table and takes no join';
            END IF;
            from_sql := format('%s AS %I', rel, alias);
        ELSE
            IF coalesce(src ->> 'join', 'inner') NOT IN ('inner', 'left') OR NOT src ? 'on' THEN
                RAISE EXCEPTION 'mapping: source % needs join (inner or left) and on', alias;
            END IF;
            from_sql := from_sql || format(' %s JOIN %s AS %I ON %s', upper(coalesce(src ->> 'join', 'inner')),
                                           rel, alias, mod._compile_expr(src -> 'on', rels, mode));
        END IF;
    END LOOP;

    IF spec ? 'filter' AND spec -> 'filter' <> 'null' THEN
        where_sql := ' WHERE ' || mod._compile_expr(spec -> 'filter', rels, mode);
    END IF;

    -- Columns, in target order when the target exists
    IF jsonb_typeof(spec -> 'columns') IS DISTINCT FROM 'object' OR spec -> 'columns' = '{}' THEN
        RAISE EXCEPTION 'mapping: columns must map at least one target column';
    END IF;
    FOR col, expr IN
        SELECT c.key, c.value FROM jsonb_each(spec -> 'columns') c
          LEFT JOIN pg_attribute a ON a.attrelid = target AND a.attname = c.key
         ORDER BY a.attnum NULLS LAST, c.key
    LOOP
        IF kind = 'load' AND NOT EXISTS (
                SELECT FROM pg_attribute a WHERE a.attrelid = target AND a.attname = col AND a.attnum > 0
                   AND NOT a.attisdropped AND a.attgenerated = '' AND a.attidentity <> 'a') THEN
            RAISE EXCEPTION 'mapping: % has no writable column %', target, col;
        END IF;
        exprs := exprs || jsonb_build_object(col, mod._compile_expr(expr, rels, mode));
        select_list := select_list || format('%s AS %I', exprs ->> col, col);
        columns := columns || col;
        FOR node IN SELECT * FROM mod._expr_nodes(expr, 'cast') LOOP
            casts := casts || jsonb_build_object('column', col, 'type', format_type(to_regtype(node ->> 'to'), NULL),
                                                 'sql', mod._compile_expr(node -> 'cast', rels, 'check'));
        END LOOP;
        FOR node IN SELECT * FROM mod._expr_nodes(expr, 'resolve') LOOP
            resolves := resolves || jsonb_build_object('column', col, 'domain', node ->> 'resolve',
                'value_sql', mod._compile_expr(node -> 'value', rels, 'check'),
                'sql', mod._compile_expr(node, rels, 'check'));
        END LOOP;
    END LOOP;

    IF kind = 'load' THEN
        SELECT array_agg(a.attname::text ORDER BY a.attnum) INTO required
          FROM pg_attribute a
         WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull;
        SELECT string_agg(a.attname, ', ') INTO missing
          FROM pg_attribute a
         WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull
           AND NOT a.atthasdef AND a.attidentity = '' AND a.attgenerated = '' AND NOT a.attname = ANY (columns);
        IF missing IS NOT NULL THEN
            RAISE EXCEPTION 'mapping: required target column(s) not mapped: %', missing;
        END IF;
    END IF;

    -- Key (grain) and which row wins
    IF spec ? 'key' THEN
        SELECT array_agg(k ORDER BY ord) INTO key FROM jsonb_array_elements_text(spec -> 'key') WITH ORDINALITY u(k, ord);
    END IF;
    key := coalesce(key, '{}');
    FOREACH col IN ARRAY key LOOP
        IF NOT col = ANY (columns) THEN
            RAISE EXCEPTION 'mapping: key column % is not mapped', col;
        END IF;
        key_exprs := key_exprs || (exprs ->> col);
    END LOOP;
    IF kind = 'load' THEN
        IF cardinality(key) = 0 THEN
            RAISE EXCEPTION 'mapping: mode load needs key (the target columns that identify a row)';
        END IF;
        IF NOT EXISTS (
            SELECT FROM pg_index ix
             WHERE ix.indrelid = target AND ix.indisunique AND ix.indpred IS NULL AND ix.indexprs IS NULL
               AND ix.indnkeyatts = cardinality(key)
               AND (SELECT array_agg(a.attname::text ORDER BY a.attname) FROM pg_attribute a
                     WHERE a.attrelid = target AND a.attnum = ANY (ix.indkey::int2[]))
                   = (SELECT array_agg(k ORDER BY k) FROM unnest(key) k)) THEN
            RAISE EXCEPTION 'mapping: % needs a primary key or unique constraint on (%) to load by that key',
                target, array_to_string(key, ', ');
        END IF;
    END IF;
    IF spec ? 'order_by' THEN
        IF cardinality(key) = 0 THEN
            RAISE EXCEPTION 'mapping: order_by needs key';
        END IF;
        SELECT array_agg(mod._compile_expr(o -> 'expr', rels, mode)
                         || CASE WHEN (o ->> 'desc')::boolean THEN ' DESC NULLS LAST' ELSE ' ASC NULLS LAST' END ORDER BY ord)
          INTO order_sql FROM jsonb_array_elements(spec -> 'order_by') WITH ORDINALITY u(o, ord);
    END IF;

    rows_sql := 'SELECT ' || array_to_string(select_list, ', ') || ' FROM ' || from_sql || where_sql;
    select_sql := 'SELECT '
        || CASE WHEN cardinality(key) > 0 THEN 'DISTINCT ON (' || array_to_string(key_exprs, ', ') || ') ' ELSE '' END
        || array_to_string(select_list, ', ') || ' FROM ' || from_sql || where_sql
        || CASE WHEN cardinality(key) > 0
                THEN ' ORDER BY ' || array_to_string(key_exprs || coalesce(order_sql, '{}'), ', ') ELSE '' END;

    IF kind = 'view' THEN
        apply_sql := format('CREATE OR REPLACE VIEW %I.%I AS %s', target_name[1], target_name[2], select_sql);
    ELSE
        SELECT array_agg(format('%I = EXCLUDED.%I', c, c)) INTO updates FROM unnest(columns) c WHERE NOT c = ANY (key);
        apply_sql := format('INSERT INTO %s AS t (%s) %s ON CONFLICT (%s) ',
                            target, (SELECT string_agg(quote_ident(c), ', ') FROM unnest(columns) c), select_sql,
                            (SELECT string_agg(quote_ident(k), ', ') FROM unnest(key) k))
            || CASE WHEN updates IS NULL THEN 'DO NOTHING'
                    ELSE format('DO UPDATE SET %s WHERE (%s) IS DISTINCT FROM (%s)', array_to_string(updates, ', '),
                                (SELECT string_agg('t.' || quote_ident(c), ', ') FROM unnest(columns) c WHERE NOT c = ANY (key)),
                                (SELECT string_agg('EXCLUDED.' || quote_ident(c), ', ') FROM unnest(columns) c WHERE NOT c = ANY (key)))
               END;
    END IF;

    RETURN jsonb_build_object(
        'name', name, 'mode', kind, 'target', spec ->> 'target', 'target_oid', target::oid,
        'select', select_sql, 'rows_select', rows_sql, 'from_sql', from_sql, 'where_sql', where_sql,
        'apply', apply_sql, 'columns', to_jsonb(columns), 'key', to_jsonb(key), 'key_sql', to_jsonb(key_exprs),
        'required', to_jsonb(coalesce(required, '{}')), 'relations', to_jsonb(oids),
        'base', (rels ->> (spec #>> '{sources,0,alias}'))::oid::regclass::text,
        'casts', casts, 'resolves', resolves, 'fingerprint', mod._relations_fingerprint(oids));
END $$;

-- ----------------------------------------------------------------------------
-- Preview
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._issue(severity text, check_name text, message text, details jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_strip_nulls(jsonb_build_object('severity', severity, 'check', check_name, 'message', message,
                                                'details', details));
$$;

-- Dry run of a spec: counts, data-quality checks, a sample, and (with
-- try_insert, mode load) a real run of the statement inside a subtransaction
-- that is rolled back. Never raises for a bad spec; ok is false instead.
CREATE FUNCTION mod.check_mapping(spec jsonb, try_insert boolean DEFAULT true) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    c        jsonb;
    a        jsonb;
    issues   jsonb := '[]';
    counts   jsonb := '{}';
    sample   jsonb;
    n        bigint;
    m        bigint;
    v        jsonb;
    q        text;
    fk       record;
    changed  bigint;
BEGIN
    BEGIN
        c := mod._compile_mapping(spec, 'check');
        a := mod._compile_mapping(spec, 'apply');
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('ok', false, 'issues', jsonb_build_array(mod._issue('error', 'compile', SQLERRM)));
    END;

    BEGIN
        EXECUTE format('SELECT count(*) FROM %s', c ->> 'base') INTO n;
        counts := counts || jsonb_build_object('source_rows', n);
        EXECUTE format('SELECT count(*) FROM %s', c ->> 'from_sql') INTO m;
        counts := counts || jsonb_build_object('joined_rows', m);
        IF m > n THEN
            issues := issues || mod._issue('warning', 'fan_out',
                format('joins turn %s source rows into %s; a join is not one-to-one', n, m));
        END IF;
        EXECUTE format('SELECT count(*) FROM (%s) s', c ->> 'rows_select') INTO n;
        counts := counts || jsonb_build_object('mapped_rows', n);

        IF jsonb_array_length(c -> 'key') > 0 THEN
            EXECUTE format('SELECT count(*) FROM (SELECT DISTINCT %s FROM (%s) s) d',
                           (SELECT string_agg('s.' || quote_ident(k), ', ') FROM jsonb_array_elements_text(c -> 'key') k),
                           c ->> 'rows_select') INTO m;
            counts := counts || jsonb_build_object('distinct_keys', m);
            IF m < n THEN
                issues := issues || mod._issue(CASE WHEN spec ? 'order_by' THEN 'info' ELSE 'warning' END, 'duplicate_keys',
                    format('%s rows share a key with another row; one row per key is kept%s', n - m,
                           CASE WHEN spec ? 'order_by' THEN ' (by order_by)' ELSE ', chosen arbitrarily: add order_by' END));
            END IF;
            EXECUTE format('SELECT count(*) FROM (SELECT s.* FROM (%s) s WHERE s.%s IS NULL) d',
                           c ->> 'select', (SELECT string_agg(quote_ident(k), ' IS NULL OR s.') FROM jsonb_array_elements_text(c -> 'key') k))
               INTO m;
            IF m > 0 THEN
                issues := issues || mod._issue('error', 'null_key', format('%s rows have a NULL key', m));
            END IF;
        END IF;

        -- Values that will not cast
        FOR v IN SELECT * FROM jsonb_array_elements(c -> 'casts') LOOP
            EXECUTE format('SELECT count(*), (array_agg(DISTINCT (%1$s)::text))[1:3] FROM %2$s%3$s
                             WHERE (%1$s) IS NOT NULL AND NOT %5$s((%1$s)::text, %4$L)',
                           v ->> 'sql', c ->> 'from_sql', c ->> 'where_sql', v ->> 'type', mod._input_check_fn())
               INTO n, q;
            IF n > 0 THEN
                issues := issues || mod._issue('error', 'cast', format('%s rows of %s are not valid %s', n, v ->> 'column', v ->> 'type'),
                                               jsonb_build_object('column', v ->> 'column', 'examples', q::text[]));
            END IF;
        END LOOP;

        -- Values with no master-data mapping yet
        FOR v IN SELECT * FROM jsonb_array_elements(c -> 'resolves') LOOP
            EXECUTE format('SELECT count(*), (array_agg(DISTINCT (%1$s)::text))[1:5] FROM %2$s%3$s
                             WHERE (%1$s) IS NOT NULL AND %4$s IS NULL',
                           v ->> 'value_sql', c ->> 'from_sql', c ->> 'where_sql', v ->> 'sql')
               INTO n, q;
            IF n > 0 THEN
                issues := issues || mod._issue(
                    CASE WHEN v ->> 'column' = ANY (ARRAY(SELECT jsonb_array_elements_text(c -> 'required'))) THEN 'error' ELSE 'warning' END,
                    'unresolved', format('%s rows of %s have values not yet mapped in domain %s; they load as NULL until mapped',
                                         n, v ->> 'column', v ->> 'domain'),
                    jsonb_build_object('column', v ->> 'column', 'examples', q::text[]));
            END IF;
        END LOOP;

        IF c ->> 'mode' = 'load' THEN
            -- NULLs in NOT NULL columns
            FOR v IN SELECT to_jsonb(x) FROM jsonb_array_elements_text(c -> 'required') x
                      WHERE x = ANY (ARRAY(SELECT jsonb_array_elements_text(c -> 'columns'))) LOOP
                EXECUTE format('SELECT count(*) FROM (%s) s WHERE s.%I IS NULL', c ->> 'select', v #>> '{}') INTO n;
                IF n > 0 THEN
                    issues := issues || mod._issue('error', 'not_null', format('%s rows have no value for required column %s', n, v #>> '{}'),
                                                   jsonb_build_object('column', v #>> '{}'));
                END IF;
            END LOOP;

            -- Foreign keys with no matching row
            FOR fk IN
                SELECT k.conname, k.confrelid::regclass AS ref,
                       array_agg(a.attname::text ORDER BY u.i) AS cols, array_agg(r.attname::text ORDER BY u.i) AS ref_cols
                  FROM pg_constraint k
                 CROSS JOIN LATERAL unnest(k.conkey, k.confkey) WITH ORDINALITY u(ck, rk, i)
                  JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = u.ck
                  JOIN pg_attribute r ON r.attrelid = k.confrelid AND r.attnum = u.rk
                 WHERE k.conrelid = (c ->> 'target_oid')::oid AND k.contype = 'f'
                 GROUP BY k.conname, k.confrelid
            LOOP
                CONTINUE WHEN NOT fk.cols <@ ARRAY(SELECT jsonb_array_elements_text(c -> 'columns'));
                EXECUTE format('SELECT count(*), (array_agg(DISTINCT concat_ws(%L, %s)))[1:3] FROM (%s) s
                                 WHERE %s AND NOT EXISTS (SELECT FROM %s r WHERE %s)',
                               ', ', (SELECT string_agg('s.' || quote_ident(x), ', ') FROM unnest(fk.cols) x),
                               c ->> 'select',
                               (SELECT string_agg('s.' || quote_ident(x) || ' IS NOT NULL', ' AND ') FROM unnest(fk.cols) x),
                               fk.ref,
                               (SELECT string_agg(format('r.%I = s.%I', fk.ref_cols[j], fk.cols[j]), ' AND ')
                                  FROM generate_subscripts(fk.cols, 1) j))
                   INTO n, q;
                IF n > 0 THEN
                    issues := issues || mod._issue('error', 'foreign_key',
                        format('%s rows reference %s values that do not exist (%s)', n, fk.ref, fk.conname),
                        jsonb_build_object('columns', fk.cols, 'examples', q::text[]));
                END IF;
            END LOOP;

            -- New keys vs existing ones
            EXECUTE format('SELECT count(*) FROM (%s) s WHERE EXISTS (SELECT FROM %s t WHERE %s)',
                           c ->> 'select', c ->> 'target',
                           (SELECT string_agg(format('t.%I = s.%I', k, k), ' AND ') FROM jsonb_array_elements_text(c -> 'key') k))
               INTO n;
            counts := counts || jsonb_build_object('existing_keys', n);
        END IF;

        EXECUTE format('SELECT jsonb_agg(to_jsonb(s)) FROM (SELECT * FROM (%s) x LIMIT 5) s', c ->> 'select') INTO sample;
    EXCEPTION WHEN OTHERS THEN
        issues := issues || mod._issue('error', 'query', SQLERRM);
    END;

    -- A real run, rolled back: catches what the checks above cannot (CHECK
    -- constraints, triggers, assignment casts, mapping resolution side effects).
    IF try_insert AND c ->> 'mode' = 'load' AND NOT EXISTS (
            SELECT FROM jsonb_array_elements(issues) i WHERE i ->> 'check' IN ('compile', 'query')) THEN
        BEGIN
            EXECUTE a ->> 'apply';
            GET DIAGNOSTICS changed = ROW_COUNT;
            RAISE EXCEPTION USING ERRCODE = 'P0M01', MESSAGE = 'modelcall preview rollback';
        EXCEPTION
            WHEN SQLSTATE 'P0M01' THEN
                counts := counts || jsonb_build_object('would_change', changed);
            WHEN OTHERS THEN
                issues := issues || mod._issue('error', 'trial_run', SQLERRM);
        END;
    END IF;

    RETURN jsonb_build_object(
        'ok', NOT EXISTS (SELECT FROM jsonb_array_elements(issues) i WHERE i ->> 'severity' = 'error'),
        'name', c ->> 'name', 'mode', c ->> 'mode', 'target', c ->> 'target',
        'counts', counts, 'issues', issues, 'sample', coalesce(sample, '[]'), 'sql', a ->> 'apply');
END $$;

-- ----------------------------------------------------------------------------
-- Applied mappings (versioned) and reruns
-- ----------------------------------------------------------------------------
CREATE TABLE mod.mappings (
    name           text PRIMARY KEY,
    target         text NOT NULL,
    mode           text NOT NULL,
    spec           jsonb NOT NULL,
    fingerprint    text NOT NULL,
    version        int NOT NULL DEFAULT 1,
    proposal_id    bigint REFERENCES mod.proposals ON DELETE SET NULL,
    updated_at     timestamptz NOT NULL DEFAULT now(),
    updated_by     text NOT NULL DEFAULT session_user,
    last_run_at    timestamptz,
    last_run_rows  bigint,
    last_run_error text
);
COMMENT ON TABLE mod.mappings IS 'Applied bronze-to-silver mappings; rerun with mod.run_mapping';

CREATE TABLE mod.mapping_versions (
    name        text NOT NULL,
    version     int NOT NULL,
    spec        jsonb NOT NULL,
    proposal_id bigint,
    created_at  timestamptz NOT NULL DEFAULT now(),
    created_by  text NOT NULL DEFAULT session_user,
    PRIMARY KEY (name, version)
);

CREATE VIEW mod.mapping_status AS
SELECT m.name, m.target, m.mode, m.version, m.last_run_at, m.last_run_rows, m.last_run_error,
       mod._relations_fingerprint(ARRAY(
           SELECT to_regclass(x)::oid FROM (
               SELECT m.target AS x WHERE m.mode = 'load'
               UNION ALL SELECT s ->> 'relation' FROM jsonb_array_elements(m.spec -> 'sources') s) r)) <> m.fingerprint AS drifted,
       m.updated_at, m.updated_by
  FROM mod.mappings m;

-- Runs an applied mapping again (idempotent: unchanged rows are not touched).
-- Refuses if a source or the target changed shape since it was applied.
CREATE FUNCTION mod.run_mapping(name text, force boolean DEFAULT false) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    m mod.mappings;
    c jsonb;
    n bigint;
BEGIN
    SELECT * INTO m FROM mod.mappings WHERE mappings.name = run_mapping.name FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.run_mapping: no mapping %', run_mapping.name;
    END IF;
    BEGIN
        c := mod._compile_mapping(m.spec, 'apply');
    EXCEPTION WHEN OTHERS THEN
        UPDATE mod.mappings SET last_run_error = 'drift: ' || SQLERRM WHERE mappings.name = m.name;
        RAISE EXCEPTION 'mod.run_mapping: % no longer compiles (drift): %', m.name, SQLERRM;
    END;
    IF c ->> 'fingerprint' <> m.fingerprint AND NOT force THEN
        RAISE EXCEPTION 'mod.run_mapping: a source or the target of % changed shape since it was applied (drift)', m.name
            USING HINT = 'Check it with mod.check_mapping((SELECT spec FROM mod.mappings WHERE name = ...)), then run with force => true.';
    END IF;
    EXECUTE c ->> 'apply';
    GET DIAGNOSTICS n = ROW_COUNT;
    UPDATE mod.mappings
       SET last_run_at = now(), last_run_rows = n, last_run_error = NULL,
           fingerprint = CASE WHEN force THEN c ->> 'fingerprint' ELSE fingerprint END
     WHERE mappings.name = m.name;
    RETURN n;
END $$;

-- ----------------------------------------------------------------------------
-- Proposals of kind mapping
-- ----------------------------------------------------------------------------
ALTER TABLE mod.proposals DROP CONSTRAINT proposals_kind_check;
ALTER TABLE mod.proposals ADD CONSTRAINT proposals_kind_check CHECK (kind IN ('comment', 'crosswalk', 'mapping'));

CREATE FUNCTION mod._mapping_proposal(run_id bigint, spec jsonb, rationale text, evidence jsonb, note text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    c jsonb := mod._compile_mapping(spec, 'apply');
BEGIN
    RETURN mod._new_proposal(run_id, 'mapping', 'mapping:' || (c ->> 'name'),
        jsonb_build_object('spec', spec, 'fingerprint', c ->> 'fingerprint', 'sql', c ->> 'apply',
                           'target', c ->> 'target', 'mode', c ->> 'mode'),
        rationale, evidence, note);
END $$;

-- People can submit mappings for review the same way the agent does.
CREATE FUNCTION mod.propose_mapping(spec jsonb, rationale text DEFAULT NULL) RETURNS bigint
LANGUAGE sql AS $$
    SELECT mod._mapping_proposal(NULL, spec, rationale, NULL, 'proposed by ' || session_user);
$$;

ALTER FUNCTION mod._propose(bigint, uuid, text, jsonb, text, jsonb) RENAME TO _propose_comment;

CREATE FUNCTION mod._propose(run_id bigint, token uuid, kind text, payload jsonb,
                               rationale text DEFAULT NULL, evidence jsonb DEFAULT NULL) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE
    run mod.agent_runs;
    c   jsonb;
    rel text;
BEGIN
    IF kind IS DISTINCT FROM 'mapping' THEN
        RETURN mod._propose_comment(run_id, token, kind, payload, rationale, evidence);
    END IF;
    SELECT * INTO run FROM mod.agent_runs r WHERE r.id = run_id AND r.lease_token = token AND r.state = 'running';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'agent run % lease lost', run_id USING ERRCODE = 'lock_not_available';
    END IF;
    c := mod._compile_mapping(payload, 'apply');
    FOR rel IN SELECT c ->> 'target' UNION ALL SELECT s ->> 'relation' FROM jsonb_array_elements(payload -> 'sources') s LOOP
        IF NOT (parse_ident(rel))[1] = ANY (run.scope)
           OR mod.policy_level((parse_ident(rel))[1], (parse_ident(rel))[2]) = 'deny' THEN
            RAISE EXCEPTION '% is outside this run''s scope', rel;
        END IF;
    END LOOP;
    RETURN mod._mapping_proposal(run_id, payload, rationale, evidence, format('run %s', run_id));
END $$;

CREATE FUNCTION mod._preview_mapping(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p mod.proposals;
    check_result jsonb;
    fingerprint  text;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    check_result := mod.check_mapping(p.payload -> 'spec', true);
    BEGIN
        fingerprint := mod._compile_mapping(p.payload -> 'spec', 'apply') ->> 'fingerprint';
    EXCEPTION WHEN OTHERS THEN
        fingerprint := NULL;
    END;
    RETURN check_result || jsonb_build_object(
        'id', p.id, 'kind', p.kind, 'status', p.status, 'rationale', p.rationale,
        'stale', fingerprint IS DISTINCT FROM p.payload ->> 'fingerprint',
        'current_version', (SELECT version FROM mod.mappings m WHERE m.name = p.payload #>> '{spec,name}'));
END $$;

-- Applies with the reviewer's own privileges: saves the mapping version and runs it.
CREATE FUNCTION mod._apply_mapping(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p      mod.proposals;
    c      jsonb;
    n      bigint;
    reason text;
    ver    int;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id FOR UPDATE;
    IF p.status NOT IN ('approved', 'failed') THEN
        RAISE EXCEPTION 'proposal % is %; approve it first', proposal_id, p.status;
    END IF;
    BEGIN
        c := mod._compile_mapping(p.payload -> 'spec', 'apply');
        IF c ->> 'fingerprint' <> p.payload ->> 'fingerprint' AND NOT force THEN
            reason := 'stale: a source or the target changed shape after the proposal; check mod.preview and apply with force => true';
        ELSE
            INSERT INTO mod.mappings AS m (name, target, mode, spec, fingerprint, proposal_id)
            VALUES (c ->> 'name', c ->> 'target', c ->> 'mode', p.payload -> 'spec', c ->> 'fingerprint', p.id)
            ON CONFLICT (name) DO UPDATE
               SET target = EXCLUDED.target, mode = EXCLUDED.mode, spec = EXCLUDED.spec,
                   fingerprint = EXCLUDED.fingerprint, proposal_id = EXCLUDED.proposal_id,
                   version = m.version + 1, updated_at = now(), updated_by = session_user
            RETURNING version INTO ver;
            INSERT INTO mod.mapping_versions (name, version, spec, proposal_id)
            VALUES (c ->> 'name', ver, p.payload -> 'spec', p.id);
            n := mod.run_mapping(c ->> 'name', false);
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
    PERFORM mod._proposal_event(proposal_id, 'applied',
        format('mapping %s version %s: %s rows %s', c ->> 'name', ver, n,
               CASE WHEN c ->> 'mode' = 'view' THEN '(view created)' ELSE 'inserted or updated' END));
    RETURN 'applied';
END $$;

CREATE OR REPLACE FUNCTION mod.preview(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    k text;
BEGIN
    SELECT kind INTO k FROM mod.proposals WHERE id = proposal_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mod.preview: no proposal %', proposal_id;
    END IF;
    RETURN CASE k WHEN 'crosswalk' THEN mod._preview_crosswalk(proposal_id)
                  WHEN 'mapping' THEN mod._preview_mapping(proposal_id)
                  ELSE mod._preview_comment(proposal_id) END;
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
                  ELSE mod._apply_comment(proposal_id, force) END;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text) TO PUBLIC;

-- The compiler reads only the catalog; checking runs the queries with the
-- caller's privileges, so anyone may check a spec over data they can read.
GRANT SELECT ON mod.mappings, mod.mapping_versions, mod.mapping_status TO modelcall_user;
GRANT EXECUTE ON FUNCTION
    mod._input_is_valid(text, text), mod._input_check_fn(),
    mod.check_mapping(jsonb, boolean), mod.lookup(text, text, text), mod._compile_mapping(jsonb, text),
    mod._compile_expr(jsonb, jsonb, text), mod._compile_column(text, jsonb), mod._compile_literal(jsonb),
    mod._mapping_fn_arity(text), mod._expr_nodes(jsonb, text), mod._relations_fingerprint(oid[]),
    mod._issue(text, text, text, jsonb), mod._preview_mapping(bigint), mod.preview(bigint)
TO modelcall_user, modelcall_agent;

GRANT EXECUTE ON FUNCTION mod.propose_mapping(jsonb, text), mod._mapping_proposal(bigint, jsonb, text, jsonb, text),
                          mod._new_proposal(bigint, text, text, jsonb, text, jsonb, text), mod._proposal_event(bigint, text, text)
TO modelcall_admin;
GRANT INSERT, UPDATE ON mod.proposals TO modelcall_admin;
GRANT INSERT ON mod.proposal_events TO modelcall_admin;

GRANT INSERT, UPDATE ON mod.mappings TO modelcall_reviewer;
GRANT INSERT ON mod.mapping_versions TO modelcall_reviewer;
GRANT EXECUTE ON FUNCTION mod.apply(bigint, boolean), mod._apply_mapping(bigint, boolean), mod.run_mapping(text, boolean)
TO modelcall_reviewer;

GRANT EXECUTE ON FUNCTION mod._propose(bigint, uuid, text, jsonb, text, jsonb),
                          mod._mapping_proposal(bigint, jsonb, text, jsonb, text)
TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0005_mappings');
