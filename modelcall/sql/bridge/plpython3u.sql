-- ============================================================================
-- modelcall sync bridge over PL/Python (self-hosted Postgres only).
--
-- Replaces the stub mod._post so mod.classify/extract/... can call the
-- engine synchronously. Run as a superuser after the core migrations, then:
--   SELECT mod.configure_bridge('http://localhost:8420', '<MODELCALL_API_KEY>');
--
-- Limitation: a statement blocked in an HTTP call cannot be cancelled until
-- the call returns or times out (timeout_seconds in mod.bridge_config).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plpython3u;

CREATE OR REPLACE FUNCTION mod._post(method text, path text, body jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpython3u SECURITY DEFINER SET search_path = pg_catalog AS $$
import json
import urllib.error
import urllib.request

if path not in ('/v1/run', '/v1/health'):
    plpy.error('modelcall: path not allowed: %s' % path)

cfg = {r['key']: r['value'] for r in plpy.execute('SELECT key, value FROM mod.bridge_config')}
url = cfg.get('engine_url')
key = cfg.get('engine_key')
if not url or not key:
    plpy.error('modelcall: sync bridge is not configured',
               hint="SELECT mod.configure_bridge('http://<engine-host>:8420', '<MODELCALL_API_KEY>');")

request = urllib.request.Request(
    url.rstrip('/') + path,
    data=body.encode('utf-8') if body is not None else None,
    method=method,
    headers={
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'Bearer ' + key,
    },
)
try:
    with urllib.request.urlopen(request, timeout=float(cfg.get('timeout_seconds') or 120)) as response:
        status, raw = response.status, response.read()
except urllib.error.HTTPError as e:
    status, raw = e.code, e.read()
except (urllib.error.URLError, OSError) as e:
    plpy.error('modelcall: engine unreachable at %s: %s' % (url, getattr(e, 'reason', e)))

try:
    parsed = json.loads(raw.decode('utf-8')) if raw else None
except ValueError:
    parsed = {'raw': raw.decode('utf-8', 'replace')[:2000]}
return json.dumps({'http_status': status, 'body': parsed})
$$;

REVOKE ALL ON FUNCTION mod._post(text, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mod._post(text, text, jsonb) TO modelcall_user;
