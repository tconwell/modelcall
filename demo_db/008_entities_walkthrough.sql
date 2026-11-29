-- modelcall entity resolution walkthrough: one master record per customer across CRM and ERP.
-- Run after 006_bronze_to_silver_walkthrough.sql's tables are loaded (demo.crm_contacts,
-- demo.erp_customers). Matching runs in the engine (modelcall worker, or: modelcall run).
-- Needs a default model profile (see 003_demo_queries.sql).

-- 1. The attributes are read under the data policy, like everything the model sees.
SELECT mod.set_policy('demo.crm_contacts', 'allow');
SELECT mod.set_policy('demo.erp_customers', 'allow');

-- 2. Declare the entity: sources, match attributes, identifiers (equal = same customer,
--    different = never merged) and survivorship (which value the golden record keeps).
--    Attribute names map to each source's columns; null means the source lacks it. Several
--    versions of one CRM contact count once (the latest by order_by).
SELECT mod.create_entity_domain('customer',
         sources => '{"demo.crm_contacts":  {"key": "contact_id", "order_by": "updated_at",
                                             "columns": {"name": "full_name", "country": "country"}},
                      "demo.erp_customers": {"key": "cust_no",
                                             "columns": {"name": "company_name", "email": null, "country": "country_code"}}}',
         match_on => ARRAY['name', 'email', 'country'],
         identifiers => ARRAY['email'],
         survivorship => '{"name": "most_recent", "country": {"prefer": ["demo.erp_customers"]}}');

-- 3. Match: identifier equality merges at once; the model judges the remaining candidate
--    pairs, and its matches become proposals.
SELECT mod.match('customer');
SELECT * FROM mod.entity_status;
SELECT proposal_id, a, b, score, fields, reason FROM mod.match_candidates('customer');

-- 4. Review like any proposal (modelcall review --kind match).
SELECT mod.approve(proposal_id) FROM mod.match_candidates('customer') WHERE score > 0.6;
SELECT mod.apply(id) FROM mod.proposals WHERE kind = 'match' AND status = 'approved';

-- 5. Golden records: deterministic survivorship, no model involved.
SELECT * FROM mod.golden('customer');

-- 6. Every merge can be undone, and an entity can be split.
SELECT id, event, entity_id, other_entity_id, records FROM mod.entity_events WHERE domain = 'customer' ORDER BY id;
-- SELECT mod.undo_merge(<event id>);
-- SELECT mod.split(<entity id>, ARRAY['demo.crm_contacts:<key>']);
