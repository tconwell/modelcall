-- ============================================================================
-- modelcall sync bridge over the http extension (pgsql-http), for platforms that
-- offer it (Supabase, many self-hosted builds) but not plpython3u.
--
-- Installed by: modelcall install-bridge --kind http --engine-url <url>
-- which creates the extension if needed and replaces @extschema@ with the
-- schema it lives in. Same allow-list of engine paths and the same per-
-- transaction call cap as the plpython3u bridge.
-- ============================================================================

CREATE OR REPLACE FUNCTION mod._post(method text, path text, body jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    url     text;
    key     text;
    timeout text;
    resp    @extschema@.http_response;
    parsed  jsonb;
BEGIN
    IF path NOT IN ('/v1/run', '/v1/health') THEN
        RAISE EXCEPTION 'modelcall: path not allowed: %', path;
    END IF;
    SELECT max(value) FILTER (WHERE c.key = 'engine_url'), max(value) FILTER (WHERE c.key = 'engine_key'),
           max(value) FILTER (WHERE c.key = 'timeout_seconds')
      INTO url, key, timeout
      FROM mod.bridge_config c;
    IF url IS NULL OR key IS NULL THEN
        RAISE EXCEPTION 'modelcall: sync bridge is not configured'
            USING HINT = 'SELECT mod.configure_bridge(''http://<engine-host>:8420'', ''<MODELCALL_API_KEY>'');';
    END IF;
    PERFORM @extschema@.http_set_curlopt('CURLOPT_TIMEOUT', coalesce(timeout, '120'));
    BEGIN
        resp := @extschema@.http((
            method,
            rtrim(url, '/') || path,
            ARRAY[@extschema@.http_header('Authorization', 'Bearer ' || key),
                  @extschema@.http_header('Accept', 'application/json')],
            'application/json',
            coalesce(body::text, '')
        )::@extschema@.http_request);
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'modelcall: engine unreachable at %: %', url, SQLERRM;
    END;
    BEGIN
        parsed := resp.content::jsonb;
    EXCEPTION WHEN OTHERS THEN
        parsed := jsonb_build_object('raw', left(resp.content, 2000));
    END;
    RETURN jsonb_build_object('http_status', resp.status, 'body', parsed);
END $$;

REVOKE ALL ON FUNCTION mod._post(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._post(text, text, jsonb) TO modelcall_user;
