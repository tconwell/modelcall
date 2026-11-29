-- modelcall agent walkthrough: let the agent propose definitions for the demo
-- schema, then review and apply them. Run the steps one at a time; the agent
-- works in the engine's worker (modelcall serve --worker, or modelcall worker).
--
-- Needs a tool-capable model profile, e.g.:
--   INSERT INTO mod.models (name, provider, model, params)
--   VALUES ('smart', 'anthropic', 'claude-opus-5-5', '{"effort": "medium"}');

-- 1. Decide what the agent may see. The default for everything is metadata:
--    names, types, constraints, comments and value-free statistics.
--    Allow values for the demo schema, but keep contact details hidden.
SELECT mod.set_policy('demo', 'allow');
SELECT mod.set_policy('demo.contact_notes', 'deny');
SELECT * FROM mod.policies;

-- 2. Start a run. It returns a run id; the worker picks it up.
SELECT mod.agent(
    goal   => 'Write business definitions for every table and column in schema demo that lacks a good one.',
    scope  => ARRAY['demo'],
    model  => 'smart',
    budget => '{"max_usd": 2}');

-- 3. Follow it.
SELECT id, state, stop_reason, steps, input_tokens, output_tokens, proposals, summary
  FROM mod.agent_status ORDER BY id DESC LIMIT 1;

SELECT seq, kind, tool, summary
  FROM mod.agent_trace((SELECT max(id) FROM mod.agent_runs));

-- 4. Review the proposals: what changes, and why.
SELECT id, target, payload ->> 'before' AS current, payload ->> 'comment' AS proposed, rationale
  FROM mod.proposals
 WHERE run_id = (SELECT max(id) FROM mod.agent_runs) AND status = 'proposed'
 ORDER BY target;

SELECT mod.preview(id) FROM mod.proposals
 WHERE run_id = (SELECT max(id) FROM mod.agent_runs) ORDER BY id LIMIT 1;

-- 5. Decide. Reject what is wrong, approve the rest, then apply as the tables' owner.
-- SELECT mod.reject(<id>, 'too speculative');
SELECT mod.approve_run((SELECT max(id) FROM mod.agent_runs));
SELECT * FROM mod.apply_run((SELECT max(id) FROM mod.agent_runs));

-- The definitions are now ordinary comments, which typed extraction also uses:
SELECT c.relname, a.attname, col_description(c.oid, a.attnum)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
 WHERE n.nspname = 'demo' AND c.relkind IN ('r', 'v', 'm')
 ORDER BY 1, a.attnum;
