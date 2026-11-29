-- modelcall bronze-to-silver walkthrough: populate demo.silver_customers from two
-- source extracts with reviewed, rerunnable mappings. Run the steps one at a
-- time. Uses the country domain from 005_master_data_walkthrough.sql.

SELECT mod.create_domain('country', 'demo.countries', 'iso2', 'name', ARRAY['iso3', 'aliases'], 'ISO 3166-1 countries');

-- 1. Either let the agent draft the mappings (it profiles both sides, dry-runs
--    its specs with check_mapping and proposes them)...
-- SELECT mod.set_policy('demo', 'allow');
-- SELECT mod.agent('Load demo.silver_customers from demo.crm_contacts and demo.erp_customers',
--                  ARRAY['demo'], model => 'smart');
--
--    ...or write a spec yourself and dry-run it. Nothing is written by a check.
SELECT jsonb_pretty(mod.check_mapping($spec${
  "name": "crm_customers",
  "target": "demo.silver_customers",
  "sources": [{"alias": "c", "relation": "demo.crm_contacts"}],
  "columns": {
    "customer_key": {"fn": "concat", "args": [{"value": "crm-"}, "c.contact_id"]},
    "source":       {"value": "crm"},
    "name":         {"fn": "initcap", "args": [{"fn": "btrim", "args": ["c.full_name"]}]},
    "email":        {"fn": "lower", "args": ["c.email"]},
    "country":      {"resolve": "country", "value": "c.country", "context": {"value": "crm"}},
    "since":        {"cast": "c.signup_date", "to": "date"}
  },
  "key": ["customer_key"],
  "order_by": [{"expr": {"cast": "c.updated_at", "to": "timestamp"}, "desc": true}]
}$spec$));

-- 2. Submit both mappings for review (the agent's proposals land in the same place).
SELECT mod.propose_mapping($spec${
  "name": "crm_customers",
  "target": "demo.silver_customers",
  "sources": [{"alias": "c", "relation": "demo.crm_contacts"}],
  "columns": {
    "customer_key": {"fn": "concat", "args": [{"value": "crm-"}, "c.contact_id"]},
    "source":       {"value": "crm"},
    "name":         {"fn": "initcap", "args": [{"fn": "btrim", "args": ["c.full_name"]}]},
    "email":        {"fn": "lower", "args": ["c.email"]},
    "country":      {"resolve": "country", "value": "c.country", "context": {"value": "crm"}},
    "since":        {"cast": "c.signup_date", "to": "date"}
  },
  "key": ["customer_key"],
  "order_by": [{"expr": {"cast": "c.updated_at", "to": "timestamp"}, "desc": true}]
}$spec$, 'One row per CRM contact; the most recently updated version wins.');

SELECT mod.propose_mapping($spec${
  "name": "erp_customers",
  "target": "demo.silver_customers",
  "sources": [{"alias": "e", "relation": "demo.erp_customers"}],
  "columns": {
    "customer_key": {"fn": "concat", "args": [{"value": "erp-"}, "e.cust_no"]},
    "source":       {"value": "erp"},
    "name":         {"fn": "initcap", "args": ["e.company_name"]},
    "country":      {"resolve": "country", "value": "e.country_code", "context": {"value": "erp"}},
    "since":        {"fn": "to_date", "args": ["e.created", {"value": "DD.MM.YYYY"}]},
    "credit_limit": {"cast": {"fn": "replace", "args": ["e.credit_limit", {"value": ","}, {"value": ""}]}, "to": "numeric"}
  },
  "key": ["customer_key"]
}$spec$, 'One row per ERP customer; DD.MM.YYYY dates and comma thousands separators.');

-- 3. Review: counts, issues, a sample and the exact SQL that will run.
SELECT id, payload ->> 'target' AS target, mod.preview(id) -> 'counts' AS counts,
       mod.preview(id) -> 'issues' AS issues, mod.preview(id) ->> 'sql' AS sql
  FROM mod.proposals WHERE kind = 'mapping' AND status = 'proposed' ORDER BY id;

-- 4. Approve and apply (as a role that may write the target).
SELECT mod.approve(id) FROM mod.proposals WHERE kind = 'mapping' AND status = 'proposed';
SELECT mod.apply(id)   FROM mod.proposals WHERE kind = 'mapping' AND status = 'approved';

SELECT * FROM demo.silver_customers ORDER BY customer_key;

-- 5. Rerun (e.g. after each load, from cron or pg_cron): unchanged rows are not touched.
SELECT mod.run_mapping('crm_customers') AS crm_rows_changed, mod.run_mapping('erp_customers') AS erp_rows_changed;
SELECT * FROM mod.mapping_status;

-- A source change updates exactly the affected rows; a schema change pauses
-- the mapping (drifted = true) until someone checks it and runs it with force.
UPDATE demo.erp_customers SET credit_limit = '25,000' WHERE cust_no = 'A-101';
SELECT mod.run_mapping('erp_customers') AS erp_rows_changed;
