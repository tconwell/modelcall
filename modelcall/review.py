"""Reviewing proposals outside psql.

* Web review (`/review` on the engine): queues per kind and domain, preview,
  approve, reject, apply, bulk approve and search, for stewards who do not use
  a terminal. It acts through MODELCALL_REVIEW_DATABASE_URL, a login that is a
  member of modelcall_reviewer (and owns the objects that comment and constraint
  proposals change), never through the engine's own role. The reviewer's name
  from the X-Modelcall-Reviewer header is recorded in every event note.
* Terminal review (`modelcall review`): page through proposals with before, after,
  evidence and flags; approve, apply, reject or edit with one key.
"""

import json
import sys
import textwrap
from typing import Any, Callable, Optional

import psycopg
from fastapi import Body, Depends, FastAPI, Header, HTTPException, Query
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row

LIST_SQL = """
SELECT p.id, p.kind, p.target, p.status, p.rationale, p.created_at, p.run_id, p.payload ->> 'domain' AS domain,
       p.payload, p.error
  FROM mod.proposals p
 WHERE (%(status)s::text IS NULL OR p.status = %(status)s)
   AND (%(kind)s::text IS NULL OR p.kind = %(kind)s)
   AND (%(domain)s::text IS NULL OR p.payload ->> 'domain' = %(domain)s)
   AND (%(run)s::bigint IS NULL OR p.run_id = %(run)s)
   AND (%(q)s::text IS NULL OR p.target ILIKE '%%' || %(q)s || '%%' OR p.payload::text ILIKE '%%' || %(q)s || '%%'
        OR p.rationale ILIKE '%%' || %(q)s || '%%')
 ORDER BY p.id
 LIMIT %(limit)s
"""

QUEUES_SQL = """
SELECT kind, coalesce(payload ->> 'domain', '') AS domain, status, count(*) AS n
  FROM mod.proposals WHERE status IN ('proposed', 'approved', 'failed')
 GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
"""


def list_proposals(conn: psycopg.Connection, status: Optional[str] = "proposed", kind: Optional[str] = None,
                   domain: Optional[str] = None, run: Optional[int] = None, q: Optional[str] = None,
                   limit: int = 500) -> list[dict]:
    cur = conn.cursor(row_factory=dict_row)
    cur.execute(LIST_SQL, {"status": status, "kind": kind, "domain": domain, "run": run, "q": q, "limit": limit})
    return cur.fetchall()


def act(conn: psycopg.Connection, proposal_id: int, action: str, note: Optional[str] = None,
        force: bool = False, changes: Optional[dict] = None) -> Any:
    """approve | reject | apply | approve_apply | revise. Each runs in its own transaction."""
    with conn.transaction():
        if action == "approve":
            conn.execute("SELECT mod.approve(%s, %s)", (proposal_id, note))
            return "approved"
        if action == "reject":
            conn.execute("SELECT mod.reject(%s, %s)", (proposal_id, note))
            return "rejected"
        if action == "apply":
            return conn.execute("SELECT mod.apply(%s, %s)", (proposal_id, force)).fetchone()[0]
        if action == "approve_apply":
            status = conn.execute("SELECT status FROM mod.proposals WHERE id = %s", (proposal_id,)).fetchone()[0]
            if status == "proposed":
                conn.execute("SELECT mod.approve(%s, %s)", (proposal_id, note))
            return conn.execute("SELECT mod.apply(%s, %s)", (proposal_id, force)).fetchone()[0]
        if action == "revise":
            return conn.execute("SELECT mod.revise(%s, %s::jsonb, %s)",
                                (proposal_id, json.dumps(changes or {}), note)).fetchone()[0]
    raise ValueError(f"unknown action {action!r}")


def preview(conn: psycopg.Connection, proposal_id: int) -> dict:
    return conn.execute("SELECT mod.preview(%s)", (proposal_id,)).fetchone()[0]


# ------------------------------------------------------------------ web review
def mount_review(app: FastAPI, settings: Any, authenticate: Callable) -> None:
    def reviewer_conn() -> psycopg.Connection:
        url = getattr(settings, "review_database_url", None)
        if not url:
            raise HTTPException(status_code=503, detail={
                "code": "review_not_configured",
                "message": "set MODELCALL_REVIEW_DATABASE_URL to a login that is a member of modelcall_reviewer"})
        return psycopg.connect(url, autocommit=True)

    def note_for(reviewer: Optional[str], note: Optional[str]) -> Optional[str]:
        parts = [p for p in (note, f"via web review by {reviewer}" if reviewer else "via web review") if p]
        return "; ".join(parts)

    @app.get("/review", response_class=HTMLResponse, include_in_schema=False)
    async def review_page() -> str:
        return REVIEW_PAGE

    @app.get("/v1/review/queues", dependencies=[Depends(authenticate)])
    def queues() -> dict:
        with reviewer_conn() as conn:
            rows = conn.cursor(row_factory=dict_row).execute(QUEUES_SQL).fetchall()
        return {"queues": rows}

    @app.get("/v1/proposals", dependencies=[Depends(authenticate)])
    def proposals(status: Optional[str] = Query("proposed"), kind: Optional[str] = None, domain: Optional[str] = None,
                  run: Optional[int] = None, q: Optional[str] = None, limit: int = Query(200, le=2000)) -> dict:
        with reviewer_conn() as conn:
            rows = list_proposals(conn, None if status == "all" else status, kind, domain, run, q, limit)
        return {"proposals": json.loads(json.dumps(rows, default=str))}

    @app.get("/v1/proposals/{proposal_id}", dependencies=[Depends(authenticate)])
    def proposal(proposal_id: int) -> dict:
        with reviewer_conn() as conn:
            try:
                return {"preview": preview(conn, proposal_id)}
            except psycopg.Error as exc:
                raise HTTPException(status_code=404, detail={"code": "not_found", "message": str(exc).strip()})

    @app.post("/v1/proposals/{proposal_id}/{action}", dependencies=[Depends(authenticate)])
    def decide(proposal_id: int, action: str, body: dict = Body(default={}),
               x_modelcall_reviewer: Optional[str] = Header(default=None)) -> dict:
        if action not in ("approve", "reject", "apply", "approve_apply", "revise"):
            raise HTTPException(status_code=404, detail={"code": "not_found", "message": f"no action {action}"})
        with reviewer_conn() as conn:
            try:
                result = act(conn, proposal_id, action, note_for(x_modelcall_reviewer, body.get("note")),
                             bool(body.get("force")), body.get("changes"))
            except psycopg.Error as exc:
                raise HTTPException(status_code=409, detail={"code": "refused",
                                                             "message": exc.diag.message_primary or str(exc)})
        return {"id": proposal_id, "result": result}

    @app.post("/v1/proposals:bulk", dependencies=[Depends(authenticate)])
    def bulk(body: dict = Body(...), x_modelcall_reviewer: Optional[str] = Header(default=None)) -> dict:
        action = body.get("action")
        if action not in ("approve", "reject", "apply", "approve_apply"):
            raise HTTPException(status_code=422, detail={"code": "invalid", "message": "action must be approve, "
                                                                                     "reject, apply or approve_apply"})
        out = []
        with reviewer_conn() as conn:
            for pid in body.get("ids", []):
                try:
                    out.append({"id": pid, "result": act(conn, int(pid), action,
                                                         note_for(x_modelcall_reviewer, body.get("note")))})
                except psycopg.Error as exc:
                    out.append({"id": pid, "error": exc.diag.message_primary or str(exc)})
        return {"results": out}


REVIEW_PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>modelcall review</title>
<style>
:root { --bg:#fbfbfa; --fg:#1d1d1b; --muted:#6b6b66; --line:#e3e2dc; --accent:#2f5d50; --bad:#9b2c2c; --chip:#efeee8; }
@media (prefers-color-scheme: dark) { :root { --bg:#161615; --fg:#ecebe6; --muted:#9a9993; --line:#2c2c29; --accent:#7fb8a4; --bad:#e08a8a; --chip:#232321; } }
* { box-sizing: border-box; } body { margin:0; font:15px/1.45 system-ui, sans-serif; background:var(--bg); color:var(--fg); }
header { display:flex; gap:12px; align-items:center; padding:12px 16px; border-bottom:1px solid var(--line); flex-wrap:wrap; }
header h1 { font-size:17px; margin:0 12px 0 0; } input, select, button { font:inherit; padding:6px 10px; border:1px solid var(--line);
 border-radius:6px; background:var(--bg); color:var(--fg); } button { cursor:pointer; } button.primary { background:var(--accent); color:var(--bg); border-color:var(--accent); }
main { display:grid; grid-template-columns: minmax(260px, 380px) 1fr; min-height: calc(100vh - 58px); }
@media (max-width: 760px) { main { grid-template-columns: 1fr; } }
#list { border-right:1px solid var(--line); overflow:auto; } #list .item { padding:10px 16px; border-bottom:1px solid var(--line); cursor:pointer; }
#list .item.sel { background:var(--chip); } .meta { color:var(--muted); font-size:13px; } .chip { display:inline-block; padding:1px 7px; border-radius:10px; background:var(--chip); font-size:12px; margin-right:6px; }
#detail { padding:16px; overflow:auto; } pre { white-space:pre-wrap; word-break:break-word; background:var(--chip); padding:10px; border-radius:6px; }
.flag { color:var(--bad); font-weight:600; } .actions { display:flex; gap:8px; flex-wrap:wrap; margin:12px 0; } #queues { font-size:13px; color:var(--muted); }
</style></head><body>
<header><h1>modelcall review</h1>
<input id="key" type="password" placeholder="Engine API key" size="18">
<input id="who" placeholder="Your name" size="12">
<select id="status"><option>proposed</option><option>approved</option><option>failed</option><option value="all">all</option></select>
<select id="kind"><option value="">all kinds</option><option>comment</option><option>crosswalk</option><option>mapping</option>
<option>sensitivity</option><option>relationship</option><option>quality_rule</option><option>task</option><option>transform</option><option>match</option></select>
<input id="q" placeholder="Search" size="14"><button id="load">Load</button><button id="bulk">Approve all shown</button>
<span id="queues"></span></header>
<main><div id="list"></div><div id="detail"><p class="meta">Choose a proposal.</p></div></main>
<script>
const $ = (id) => document.getElementById(id);
try { $('key').value = sessionStorage.getItem('modelcall_key') || ''; $('who').value = localStorage.getItem('modelcall_who') || ''; } catch (e) {}
let shown = [], current = null;
function headers() { try { sessionStorage.setItem('modelcall_key', $('key').value); localStorage.setItem('modelcall_who', $('who').value); } catch (e) {}
  return {'Authorization': 'Bearer ' + $('key').value, 'Content-Type': 'application/json', 'X-Modelcall-Reviewer': $('who').value}; }
async function api(path, opts = {}) { const r = await fetch(path, {...opts, headers: headers()}); const j = await r.json();
  if (!r.ok) throw new Error((j.detail && j.detail.message) || r.statusText); return j; }
function esc(s) { return String(s ?? '').replace(/[&<>]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;'}[c])); }
async function load() {
  const p = new URLSearchParams({status: $('status').value}); if ($('kind').value) p.set('kind', $('kind').value); if ($('q').value) p.set('q', $('q').value);
  try { const j = await api('/v1/proposals?' + p); shown = j.proposals;
    $('list').innerHTML = shown.map(x => `<div class="item" data-id="${x.id}"><div><span class="chip">${esc(x.kind)}</span>#${x.id} ${esc(x.status)}</div>
      <div>${esc(x.target)}</div><div class="meta">${esc((x.rationale || '').slice(0, 120))}</div></div>`).join('') || '<p class="meta" style="padding:16px">Nothing here.</p>';
    document.querySelectorAll('.item').forEach(el => el.onclick = () => show(+el.dataset.id));
    const q = await api('/v1/review/queues'); $('queues').textContent = q.queues.map(r => `${r.kind}${r.domain ? ':' + r.domain : ''} ${r.status} ${r.n}`).join(' · ');
  } catch (e) { $('list').innerHTML = `<p class="flag" style="padding:16px">${esc(e.message)}</p>`; } }
async function show(id) { current = id; document.querySelectorAll('.item').forEach(el => el.classList.toggle('sel', +el.dataset.id === id));
  const j = await api('/v1/proposals/' + id); const p = j.preview;
  $('detail').innerHTML = `<h2>#${id} ${esc(p.kind)} · ${esc(p.status)}</h2><div class="meta">${esc(p.target || '')}</div>
   ${(p.flags || []).length ? `<p class="flag">Flagged: ${esc(p.flags.join(', '))}</p>` : ''}
   ${p.stale ? '<p class="flag">Stale: the object changed after this was proposed.</p>' : ''}
   <div class="actions"><button class="primary" data-a="approve_apply">Approve and apply</button><button data-a="approve">Approve</button>
   <button data-a="apply">Apply</button><button data-a="reject">Reject</button></div>
   <h3>Before</h3><pre>${esc(JSON.stringify(p.before ?? p.current ?? null, null, 2))}</pre>
   <h3>After</h3><pre>${esc(JSON.stringify(p.after ?? null, null, 2))}</pre>
   ${p.categories ? `<h3>Values that do not belong (categories)</h3><pre>before: ${esc((p.categories_before || []).join(', ') || '(none)')}\nafter:  ${esc(p.categories.join(', ') || '(none)')}</pre>` : ''}
   <h3>Rationale</h3><pre>${esc(p.rationale || '')}</pre><h3>Evidence and checks</h3><pre>${esc(JSON.stringify({evidence: p.evidence, issues: p.issues, counts: p.counts, check: p.check, orphans: p.orphans, orphan_check: p.orphan_check, rule_check: p.rule_check}, null, 2))}</pre>`;
  document.querySelectorAll('[data-a]').forEach(b => b.onclick = () => decide(id, b.dataset.a)); }
async function decide(id, action) { let note = null; if (action === 'reject') { note = prompt('Reason for rejecting?'); if (note === null) return; }
  try { const j = await api(`/v1/proposals/${id}/${action}`, {method: 'POST', body: JSON.stringify({note})}); await load(); show(id); }
  catch (e) { alert(e.message); } }
$('load').onclick = load; $('bulk').onclick = async () => { if (!shown.length || !confirm(`Approve ${shown.length} proposals?`)) return;
  const j = await api('/v1/proposals:bulk', {method: 'POST', body: JSON.stringify({action: 'approve', ids: shown.map(x => x.id)})});
  const bad = j.results.filter(r => r.error); if (bad.length) alert(bad.map(r => `#${r.id}: ${r.error}`).join('\\n')); load(); };
</script></body></html>
"""


# ---------------------------------------------------------------- terminal review
def _getch() -> str:
    try:
        import msvcrt  # Windows

        return msvcrt.getwch()
    except ImportError:
        import termios
        import tty

        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        try:
            tty.setraw(fd)
            return sys.stdin.read(1)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)


def _show(value: Any) -> str:
    if value is None:
        return "(none)"
    if isinstance(value, str):
        return textwrap.fill(value, 100, subsequent_indent="    ")
    return json.dumps(value, indent=2, ensure_ascii=False, default=str)


def describe(p: dict) -> str:
    lines = [f"#{p['id']} {p['kind']}  {p.get('target') or ''}  [{p.get('status')}]"]
    if p.get("flags"):
        lines.append(f"  FLAGGED: {', '.join(p['flags'])}  (text that looks like instructions; read it carefully)")
    if p.get("stale"):
        lines.append("  STALE: the object changed after this was proposed")
    before = p.get("before", p.get("current"))
    if p["kind"] == "crosswalk":
        lines.append(f"  {p.get('raw')!r} ({p.get('context') or 'any context'}) -> {p.get('after')} "
                     f"{p.get('after_label') or ''}   currently: {p.get('current') or 'unmapped'}")
    elif p.get("categories") is not None and before == p.get("after"):
        # The definition stays; what is proposed is the list of values that do not belong.
        lines.append("  description: " + _show(before) + " (unchanged)")
    else:
        lines.append("  before: " + _show(before))
        lines.append("  after:  " + _show(p.get("after")))
    if p.get("categories") is not None:
        lines.append("  categories before: " + (", ".join(p.get("categories_before") or []) or "(none)"))
        lines.append("  categories after:  " + (", ".join(p["categories"]) or "(none)"))
    if p.get("issues"):
        lines.append("  checks: " + "; ".join(f"{i['severity']} {i['check']}: {i['message']}" for i in p["issues"]))
    if p.get("check"):
        c = p["check"]
        lines.append(f"  preview: {c.get('changed')} changed, {c.get('failures')} failures of {c.get('checked')} values")
        for ex in c.get("changed_examples", [])[:5]:
            lines.append(f"    {ex['before']!r} -> {ex['after']!r}")
    oc = p.get("orphan_check") or {}
    if oc.get("sampled"):
        lines.append(f"  orphan rows: about {oc.get('estimated_orphans')} of {oc.get('rows_estimate')} "
                     f"({oc.get('orphans')} in a sample of {oc.get('rows_checked')} rows)")
    elif p.get("orphans") is not None:
        lines.append(f"  orphan rows: {p['orphans']}" + (f" of {oc['rows_checked']}" if oc.get("rows_checked") else ""))
    rc = p.get("rule_check")
    if rc:
        if rc.get("error") or rc.get("note"):
            lines.append("  failing rows: " + (rc.get("error") or rc.get("note")))
        elif rc.get("sampled"):
            lines.append(f"  failing rows: about {rc.get('estimated_failing_rows')} of {rc.get('rows_estimate')} "
                         f"({rc.get('failing_rows')} in a sample of {rc.get('rows_checked')} rows)")
        else:
            lines.append(f"  failing rows: {rc.get('failing_rows')} of {rc.get('rows_checked')}")
    lines.append("  why: " + _show(p.get("rationale")))
    if p.get("evidence"):
        lines.append("  evidence: " + _show(p["evidence"]))
    return "\n".join(lines)


def terminal_review(conn: psycopg.Connection, run: Optional[int] = None, kind: Optional[str] = None,
                    status: str = "proposed", read_key: Callable[[], str] = _getch,
                    read_line: Callable[[str], str] = input, write: Callable[[str], None] = print,
                    search: Optional[str] = None, domain: Optional[str] = None) -> dict:
    """Pages through proposals. Keys: a approve, x approve and apply, r reject, e edit, s skip, q quit."""
    rows = list_proposals(conn, status, kind, domain, run, search, 2000)
    counts = {"approved": 0, "applied": 0, "rejected": 0, "revised": 0, "skipped": 0, "failed": 0}
    if not rows:
        write("Nothing to review.")
        return counts
    write(f"{len(rows)} proposals. Keys: a approve · x approve and apply · r reject · e edit · s skip · q quit")
    for i, row in enumerate(rows, 1):
        p = preview(conn, row["id"])
        write(f"\n[{i}/{len(rows)}] " + describe(p))
        while True:
            key = read_key().lower()
            try:
                if key == "a":
                    act(conn, row["id"], "approve")
                    counts["approved"] += 1
                elif key == "x":
                    result = act(conn, row["id"], "approve_apply")
                    counts["applied" if result == "applied" else "failed"] += 1
                    if result != "applied":
                        err = conn.execute("SELECT error FROM mod.proposals WHERE id = %s", (row["id"],)).fetchone()[0]
                        write(f"  apply failed: {err}")
                elif key == "r":
                    act(conn, row["id"], "reject", read_line("  reason: ") or None)
                    counts["rejected"] += 1
                elif key == "e":
                    changes = _edit(p, read_line)
                    if changes is None:
                        write("  no change")
                        continue
                    new_id = act(conn, row["id"], "revise", "edited in modelcall review", changes=changes)
                    write(f"  revised as #{new_id} (approved)")
                    counts["revised"] += 1
                elif key == "s":
                    counts["skipped"] += 1
                elif key in ("q", "\x03", "\x1b"):
                    write("")
                    return counts
                else:
                    write("  a approve · x approve and apply · r reject · e edit · s skip · q quit")
                    continue
            except psycopg.Error as exc:
                write(f"  refused: {exc.diag.message_primary or exc}")
                continue
            break
    return counts


def _edit(p: dict, read_line: Callable[[str], str]) -> Optional[dict]:
    if p["kind"] == "comment":
        text = read_line("  new definition: ").strip()
        return {"comment": text} if text else None
    if p["kind"] == "crosswalk":
        key = read_line("  correct key: ").strip()
        return {"target_key": key} if key else None
    raw = read_line("  JSON changes to merge into the payload: ").strip()
    if not raw:
        return None
    try:
        value = json.loads(raw)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None
