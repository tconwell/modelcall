-- ============================================================================
-- modelcall: fixes from running the agent, the rules and a large tagging job on
-- a real database.
--
-- * A model profile's version (which queues re-evaluations and disables
--   auto-approval) changes only when something that affects answers changes,
--   not prices, max_concurrency or prompt_cache.
-- * Quality rules: unique can cover several columns (columns: [...]). A rule
--   that a NOT NULL, primary key or unique constraint already enforces is
--   refused, and so is a rule on a column that policy denies.
-- * Previews of relationships and rules count on a sample of large tables,
--   so they return in seconds; rule previews now show the failing rows.
-- * The agent can count the unmatched rows of a candidate relationship at the
--   default policy (metadata): counts only, never values.
-- * max_calls counts rows answered by the model, as mod.calls does; the
--   comments now say so.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Model profile versions
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mod._models_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    -- Settings that do not change what the model returns (modelcall.inference.NON_SEMANTIC_PARAMS).
    non_semantic text[] := ARRAY['max_concurrency', 'pricing', 'prompt_cache'];
BEGIN
    IF NEW.params ?| ARRAY['api_key', 'apiKey', 'token', 'secret', 'password', 'access_token', 'credentials',
                            'aws_access_key', 'aws_secret_key', 'aws_session_token', 'aws_access_key_id',
                            'aws_secret_access_key'] THEN
        RAISE EXCEPTION 'mod.models must not contain secrets'
            USING HINT = 'Put credentials in the engine environment (or the platform''s credential chain) and set params.api_key_env to a variable name where a key is needed.';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.provider, NEW.model, NEW.params) IS DISTINCT FROM (OLD.provider, OLD.model, OLD.params) THEN
        NEW.updated_at := now();
        IF (NEW.provider, NEW.model, NEW.params - non_semantic)
           IS DISTINCT FROM (OLD.provider, OLD.model, OLD.params - non_semantic) THEN
            NEW.version := OLD.version + 1;
        END IF;
    END IF;
    RETURN NEW;
END $$;

COMMENT ON COLUMN mod.attachments.spent_calls IS
    'Model calls made, one per row answered as in mod.calls (a packed request of 20 rows counts 20); cache hits are free and not counted';
COMMENT ON COLUMN mod.attachments.budget IS
    'Caps on cumulative spend: max_calls (rows answered by the model, as spent_calls), max_tokens, max_usd (needs params.pricing on the model profile)';

-- ----------------------------------------------------------------------------
-- Rules over several columns, and rules that could never fail
-- ----------------------------------------------------------------------------
ALTER TABLE mod.rules ADD COLUMN columns text[];
COMMENT ON COLUMN mod.rules.columns IS 'A unique rule over several columns (column_name is then NULL)';

CREATE OR REPLACE FUNCTION mod._validate_rule(payload jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE
    rel  regclass;
    cols text[];
    c    text;
BEGIN
    IF coalesce(payload ->> 'name', '') !~ '^[a-z][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'quality_rule: name must be lower-case letters, digits and underscores';
    END IF;
    rel := to_regclass(format('%I.%I', payload ->> 'schema', payload ->> 'table'));
    IF rel IS NULL THEN
        RAISE EXCEPTION 'quality_rule: no table %.%', payload ->> 'schema', payload ->> 'table';
    END IF;
    IF payload ->> 'rule' NOT IN ('not_null', 'unique', 'accepted_values', 'range', 'conformance') OR payload ->> 'rule' IS NULL THEN
        RAISE EXCEPTION 'quality_rule: rule must be not_null, unique, accepted_values, range or conformance';
    END IF;
    IF jsonb_typeof(payload -> 'columns') = 'array' THEN
        IF payload ->> 'rule' <> 'unique' THEN
            RAISE EXCEPTION 'quality_rule: only unique takes several columns; give the other rules one column';
        END IF;
        IF payload ->> 'column' IS NOT NULL THEN
            RAISE EXCEPTION 'quality_rule: give column or columns, not both';
        END IF;
        cols := ARRAY(SELECT x FROM jsonb_array_elements_text(payload -> 'columns') WITH ORDINALITY t(x, i)
                       GROUP BY x ORDER BY min(i));
    ELSIF payload ->> 'column' IS NOT NULL THEN
        cols := ARRAY[payload ->> 'column'];
    END IF;
    IF coalesce(cardinality(cols), 0) = 0 THEN
        RAISE EXCEPTION 'quality_rule: column is required (a unique rule may give columns: [...] instead)';
    END IF;
    FOREACH c IN ARRAY cols LOOP
        IF NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = c AND a.attnum > 0
                          AND NOT a.attisdropped)
           OR mod.policy_level(payload ->> 'schema', payload ->> 'table', c) = 'deny' THEN
            RAISE EXCEPTION 'quality_rule: % has no column %', rel, c;
        END IF;
    END LOOP;
    IF payload ->> 'rule' = 'accepted_values' AND jsonb_typeof(payload #> '{params,values}') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'quality_rule: accepted_values needs params.values (an array)';
    END IF;
    IF payload ->> 'rule' = 'range' AND NOT (payload -> 'params' ?| ARRAY['min', 'max']) THEN
        RAISE EXCEPTION 'quality_rule: range needs params.min and/or params.max';
    END IF;
    IF payload ->> 'rule' = 'conformance' AND NOT coalesce((payload #>> '{params,threshold}')::numeric BETWEEN 0 AND 1, false) THEN
        RAISE EXCEPTION 'quality_rule: conformance needs params.threshold between 0 and 1';
    END IF;
    -- A rule that the table definition already enforces could never fail.
    IF payload ->> 'rule' = 'not_null' AND EXISTS (
            SELECT FROM pg_attribute a WHERE a.attrelid = rel AND a.attname = cols[1] AND a.attnotnull) THEN
        RAISE EXCEPTION 'quality_rule: %.% is already NOT NULL in the table definition, so the rule could never fail',
            rel, cols[1];
    END IF;
    IF payload ->> 'rule' = 'unique' AND EXISTS (
            SELECT FROM pg_index ix
             WHERE ix.indrelid = rel AND ix.indisunique AND ix.indpred IS NULL AND ix.indexprs IS NULL
               AND (SELECT array_agg(a.attname::text) FROM pg_attribute a
                     WHERE a.attrelid = rel AND a.attnum = ANY ((ix.indkey::int2[])[0:ix.indnkeyatts - 1])) <@ cols) THEN
        RAISE EXCEPTION 'quality_rule: a primary key or unique constraint of % already enforces this, so the rule could never fail',
            rel;
    END IF;
    RETURN jsonb_build_object('name', payload ->> 'name', 'schema', payload ->> 'schema', 'table', payload ->> 'table',
                              'column', CASE WHEN cardinality(cols) = 1 THEN cols[1] END, 'rule', payload ->> 'rule',
                              'params', coalesce(payload -> 'params', '{}'),
                              'severity', coalesce(payload ->> 'severity', 'error'),
                              'description', payload ->> 'description')
        || CASE WHEN cardinality(cols) > 1 THEN jsonb_build_object('columns', to_jsonb(cols)) ELSE '{}' END;
END $$;

-- Failing rows of one rule (a quality_rule payload or a mod.rules row as JSON).
-- With max_rows, a table estimated to be larger is counted on a sample of
-- about that many rows; duplicates cannot be counted that way.
CREATE FUNCTION mod._rule_counts(r jsonb, max_rows bigint DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    rel     regclass := to_regclass(format('%I.%I', r ->> 'schema', r ->> 'table'));
    cols    text[] := CASE WHEN jsonb_typeof(r -> 'columns') = 'array'
                           THEN ARRAY(SELECT jsonb_array_elements_text(r -> 'columns')) ELSE ARRAY[r ->> 'column'] END;
    col     text := quote_ident(cols[1]);
    est     double precision;
    src     text;
    sampled boolean := false;
    failing bigint;
    total   bigint;
BEGIN
    IF rel IS NULL THEN
        RAISE EXCEPTION 'no table %.%', r ->> 'schema', r ->> 'table';
    END IF;
    IF r ->> 'rule' NOT IN ('not_null', 'unique', 'accepted_values', 'range') THEN
        RETURN NULL;  -- conformance is measured by mod.check_column
    END IF;
    SELECT CASE WHEN c.relkind IN ('r', 'm') AND c.reltuples > 0 THEN c.reltuples END INTO est
      FROM pg_class c WHERE c.oid = rel;
    src := rel::text;
    IF max_rows IS NOT NULL AND est > max_rows THEN
        IF r ->> 'rule' = 'unique' THEN
            RETURN jsonb_build_object('rows_estimate', est::bigint, 'note',
                'duplicates are not counted on a sample; mod.check_rules counts them once the rule is applied');
        END IF;
        src := format('%s TABLESAMPLE SYSTEM (%s)', rel, greatest(0.0001, round((100.0 * max_rows / est)::numeric, 4)));
        sampled := true;
    END IF;
    CASE r ->> 'rule'
    WHEN 'not_null' THEN
        EXECUTE format('SELECT count(*) FILTER (WHERE %s IS NULL), count(*) FROM %s', col, src)
           INTO failing, total;
    WHEN 'unique' THEN
        EXECUTE format('SELECT coalesce(sum(n) FILTER (WHERE n > 1), 0), coalesce(sum(n), 0)
                          FROM (SELECT count(*) AS n FROM %s WHERE %s GROUP BY %s) g',
                       src, (SELECT string_agg(format('%I IS NOT NULL', c), ' AND ') FROM unnest(cols) c),
                       (SELECT string_agg(quote_ident(c), ', ') FROM unnest(cols) c))
           INTO failing, total;
    WHEN 'accepted_values' THEN
        EXECUTE format('SELECT count(*) FILTER (WHERE %s IS NOT NULL AND NOT (%s)::text = ANY ($1)), count(*) FROM %s',
                       col, col, src)
           INTO failing, total
          USING ARRAY(SELECT jsonb_array_elements_text(r #> '{params,values}'));
    WHEN 'range' THEN
        EXECUTE format('SELECT count(*) FILTER (WHERE %s), count(*) FROM %s',
                       concat_ws(' OR ',
                           CASE WHEN r -> 'params' ? 'min' THEN format('%s < %L', col, r #>> '{params,min}') END,
                           CASE WHEN r -> 'params' ? 'max' THEN format('%s > %L', col, r #>> '{params,max}') END), src)
           INTO failing, total;
    END CASE;
    RETURN jsonb_build_object('failing_rows', failing, 'rows_checked', total, 'sampled', sampled)
        || CASE WHEN sampled THEN jsonb_build_object(
               'rows_estimate', est::bigint,
               'estimated_failing_rows', CASE WHEN total > 0 THEN (failing * est / total)::bigint END)
           ELSE '{}' END;
END $$;

CREATE OR REPLACE FUNCTION mod.check_rules(schema_name text DEFAULT NULL)
RETURNS TABLE (rule text, object text, rule_type text, severity text, passed boolean, failing_rows bigint,
               total_rows bigint, detail text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    r      mod.rules;
    conf   record;
    counts jsonb;
BEGIN
    FOR r IN SELECT * FROM mod.rules x WHERE check_rules.schema_name IS NULL OR x.schema_name = check_rules.schema_name
              ORDER BY x.name LOOP
        rule := r.name;
        object := r.schema_name || '.' || r.table_name
                  || coalesce('.' || r.column_name, '(' || array_to_string(r.columns, ', ') || ')', '');
        rule_type := r.rule;
        severity := r.severity;
        detail := NULL;
        BEGIN
            IF r.rule = 'conformance' THEN
                SELECT * INTO conf FROM mod.conformance c WHERE c.column_name = object;
                IF conf.column_name IS NULL OR conf.conform_pct IS NULL THEN
                    failing_rows := NULL;
                    total_rows := NULL;
                    detail := 'not checked yet: run mod.check_column';
                    passed := false;
                ELSE
                    total_rows := conf.rows;
                    failing_rows := round(conf.violate_pct / 100 * conf.rows);
                    detail := format('%s%% conform (threshold %s%%), %s', conf.conform_pct,
                                     round((r.params ->> 'threshold')::numeric * 100, 2), conf.verification);
                    passed := conf.conform_pct / 100 >= (r.params ->> 'threshold')::numeric;
                END IF;
            ELSE
                counts := mod._rule_counts(jsonb_build_object(
                    'schema', r.schema_name, 'table', r.table_name, 'column', r.column_name,
                    'columns', to_jsonb(r.columns), 'rule', r.rule, 'params', r.params));
                failing_rows := (counts ->> 'failing_rows')::bigint;
                total_rows := (counts ->> 'rows_checked')::bigint;
                passed := failing_rows = 0;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            passed := false;
            failing_rows := NULL;
            total_rows := NULL;
            detail := 'error: ' || SQLERRM;
        END;
        INSERT INTO mod.rule_results (rule, passed, failing_rows, total_rows, detail)
        VALUES (r.name, passed, failing_rows, total_rows, detail);
        RETURN NEXT;
    END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- Unmatched rows of a relationship, exactly or on a sample
-- ----------------------------------------------------------------------------
CREATE FUNCTION mod._orphan_counts(payload jsonb, max_rows bigint DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    rel     regclass := to_regclass(payload ->> 'from');
    ref     regclass := to_regclass(payload ->> 'to');
    cols    text[] := ARRAY(SELECT jsonb_array_elements_text(payload -> 'columns'));
    refs    text[] := ARRAY(SELECT jsonb_array_elements_text(payload -> 'ref_columns'));
    est     double precision;
    sample  text := '';
    total   bigint;
    orphans bigint;
    keys    bigint;
BEGIN
    IF rel IS NULL OR ref IS NULL OR cardinality(cols) = 0 OR cardinality(cols) <> cardinality(refs) THEN
        RAISE EXCEPTION 'relationship: from and to must be existing tables, with as many columns as ref_columns';
    END IF;
    SELECT CASE WHEN c.relkind IN ('r', 'm') AND c.reltuples > 0 THEN c.reltuples END INTO est
      FROM pg_class c WHERE c.oid = rel;
    IF max_rows IS NOT NULL AND est > max_rows THEN
        sample := format('TABLESAMPLE SYSTEM (%s)', greatest(0.0001, round((100.0 * max_rows / est)::numeric, 4)));
    END IF;
    EXECUTE format(
        'SELECT count(*), count(*) FILTER (WHERE o), count(DISTINCT (%s)) FILTER (WHERE o)
           FROM (SELECT %s, NOT EXISTS (SELECT FROM %s r WHERE %s) AS o FROM %s s %s WHERE %s) x',
        (SELECT string_agg(format('x.k%s', i), ', ') FROM generate_subscripts(cols, 1) i),
        (SELECT string_agg(format('s.%I AS k%s', cols[i], i), ', ') FROM generate_subscripts(cols, 1) i),
        ref,
        (SELECT string_agg(format('r.%I = s.%I', refs[i], cols[i]), ' AND ') FROM generate_subscripts(cols, 1) i),
        rel, sample,
        (SELECT string_agg(format('s.%I IS NOT NULL', c), ' AND ') FROM unnest(cols) c))
      INTO total, orphans, keys;
    RETURN jsonb_build_object('rows_checked', total, 'orphans', orphans, 'distinct_orphan_keys', keys,
                              'sampled', sample <> '')
        || CASE WHEN sample <> '' THEN jsonb_build_object(
               'rows_estimate', est::bigint,
               'estimated_orphans', CASE WHEN total > 0 THEN (orphans * est / total)::bigint END)
           ELSE '{}' END;
END $$;

-- For the agent's check_relationship tool, called by the engine (never by
-- modelcall_agent, which could otherwise reach it through its query tool). Runs
-- with the owner's privileges so that it works at policy metadata, and
-- returns counts only: the same checks as a relationship proposal (scope,
-- deny, a key on the target), plus column-level deny.
CREATE FUNCTION mod._agent_relationship_check(payload jsonb, scope text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    p     jsonb;
    names text[];
    c     text;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'a scope is required';
    END IF;
    p := mod._validate_proposal('relationship', payload, scope) -> 'payload';
    names := parse_ident(p ->> 'from');
    FOR c IN SELECT jsonb_array_elements_text(p -> 'columns') LOOP
        IF mod.policy_level(names[1], names[2], c) = 'deny' THEN
            RAISE EXCEPTION 'relationship: unknown column';
        END IF;
    END LOOP;
    names := parse_ident(p ->> 'to');
    FOR c IN SELECT jsonb_array_elements_text(p -> 'ref_columns') LOOP
        IF mod.policy_level(names[1], names[2], c) = 'deny' THEN
            RAISE EXCEPTION 'relationship: unknown column';
        END IF;
    END LOOP;
    RETURN mod._orphan_counts(p, 200000);
END $$;

-- ----------------------------------------------------------------------------
-- Previews and apply
-- ----------------------------------------------------------------------------
ALTER FUNCTION mod._preview_other(bigint) RENAME TO _preview_other_v12;
CREATE FUNCTION mod._preview_other(proposal_id bigint) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    p      mod.proposals;
    res    jsonb;
    counts jsonb;
BEGIN
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    IF p.kind = 'relationship' THEN
        res := jsonb_build_object('id', p.id, 'kind', p.kind, 'target', p.target, 'status', p.status,
                                  'after', p.payload, 'rationale', p.rationale, 'evidence', p.evidence, 'stale', false,
                                  'sql', CASE WHEN (p.payload ->> 'add_constraint')::boolean
                                              THEN mod._relationship_sql(p.payload) END);
        BEGIN
            counts := mod._orphan_counts(p.payload, 500000);
            res := res || jsonb_build_object(
                'orphan_check', counts,
                'orphans', CASE WHEN (counts ->> 'sampled')::boolean THEN counts -> 'estimated_orphans'
                                ELSE counts -> 'orphans' END);
        EXCEPTION WHEN OTHERS THEN
            res := res || jsonb_build_object('error', SQLERRM, 'stale', true);
        END;
        RETURN res;
    END IF;
    res := mod._preview_other_v12(proposal_id);
    IF p.kind = 'quality_rule' THEN
        BEGIN
            res := res || jsonb_build_object('rule_check', mod._rule_counts(p.payload, 500000));
        EXCEPTION WHEN OTHERS THEN
            res := res || jsonb_build_object('rule_check', jsonb_build_object('error', SQLERRM));
        END;
    END IF;
    RETURN res;
END $$;

ALTER FUNCTION mod._apply_other(bigint, boolean) RENAME TO _apply_other_v12;
CREATE FUNCTION mod._apply_other(proposal_id bigint, force boolean) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    p   mod.proposals;
    res text;
BEGIN
    res := mod._apply_other_v12(proposal_id, force);
    SELECT * INTO p FROM mod.proposals WHERE id = proposal_id;
    IF res = 'applied' AND p.kind = 'quality_rule' THEN
        UPDATE mod.rules r
           SET columns = CASE WHEN jsonb_typeof(p.payload -> 'columns') = 'array'
                              THEN ARRAY(SELECT jsonb_array_elements_text(p.payload -> 'columns')) END
         WHERE r.name = p.payload ->> 'name';
    END IF;
    RETURN res;
END $$;

-- ----------------------------------------------------------------------------
-- Privileges
-- ----------------------------------------------------------------------------
REVOKE ALL ON ALL ROUTINES IN SCHEMA mod FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._capture(), mod._enqueue(bigint, jsonb, jsonb), mod._fp(text),
                          mod.normalize_value(text), mod._capture_truncate(), mod._enqueue_truncate(bigint),
                          mod._check_capture(), mod._check_enqueue(text, jsonb), mod._value_key(text),
                          mod._context_hash(jsonb) TO PUBLIC;

GRANT EXECUTE ON FUNCTION mod._preview_other(bigint), mod._preview_other_v12(bigint), mod._rule_counts(jsonb, bigint),
                          mod._orphan_counts(jsonb, bigint)
TO modelcall_user;
GRANT EXECUTE ON FUNCTION mod._apply_other(bigint, boolean), mod._apply_other_v12(bigint, boolean) TO modelcall_reviewer;
GRANT EXECUTE ON FUNCTION mod._agent_relationship_check(jsonb, text[]) TO modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0015_agent_and_rules');
