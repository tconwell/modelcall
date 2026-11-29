-- ============================================================================
-- modelcall: previews of definition proposals show their violation categories.
--
-- A conformance check that judges a column against its existing description
-- proposes the list of kinds of values that do not belong in it, with the
-- description unchanged. The preview showed only the description, so the
-- reviewer saw the same text as before and after and never the list being
-- approved. Comment previews now carry the proposed categories and the
-- approved ones they would replace.
-- ============================================================================

CREATE OR REPLACE FUNCTION mod.preview(proposal_id bigint) RETURNS jsonb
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
    IF p.kind = 'comment' AND p.payload ? 'categories' THEN
        res := res || jsonb_build_object(
            'categories', p.payload -> 'categories',
            'categories_before', coalesce(
                (SELECT to_jsonb(s.categories) FROM mod.semantics s
                  WHERE s.schema_name = p.payload ->> 'schema' AND s.table_name = p.payload ->> 'table'
                    AND s.column_name IS NOT DISTINCT FROM p.payload ->> 'column'),
                '[]'::jsonb));
    END IF;
    RETURN res || jsonb_build_object('flags', to_jsonb(mod.instruction_flags(
        concat_ws(E'\n', p.payload::text, p.rationale, p.evidence::text))));
END $$;

INSERT INTO mod.migrations (id) VALUES ('0014_preview_categories');
