-- modelcall master-data walkthrough: map messy country and currency values from
-- three source systems to governed code sets. Run the steps one at a time;
-- the resolver runs in the engine's worker (modelcall serve --worker, or modelcall worker).
-- Needs a default model profile (see 003_demo_queries.sql).

-- 1. Declare the code sets. Key, label and alias columns are matched exactly
--    (after normalization) without any model.
SELECT mod.create_domain('country', 'demo.countries', 'iso2', 'name', ARRAY['iso3', 'aliases'],
                         'ISO 3166-1 countries');
SELECT mod.create_domain('currency', 'demo.currencies', 'code', 'name', ARRAY['symbol', 'aliases'],
                         'ISO 4217 currencies');

-- 2. Resolve. Known values map at once; the rest return NULL and are queued,
--    scoped by source system (the same raw value can mean different things
--    in different systems).
SELECT source_system, customer,
       country_raw,  mod.resolve('country',  country_raw,  source_system) AS country,
       currency_raw, mod.resolve('currency', currency_raw, source_system) AS currency
  FROM demo.customer_sources
 ORDER BY source_system, id;

SELECT domain, context, raw_value, occurrences, state FROM mod.unresolved();

-- 3. The resolver asks the model to pick from the closest codes, and records a
--    proposal for each value (or "no_match"). Wait a moment, then review:
SELECT p.id, p.payload ->> 'domain' AS domain, p.payload ->> 'context' AS source,
       p.payload ->> 'raw' AS raw, p.payload ->> 'target_key' AS proposed,
       p.payload ->> 'target_label' AS label, p.rationale
  FROM mod.proposals p
 WHERE p.kind = 'crosswalk' AND p.status = 'proposed'
 ORDER BY 2, 3, 4;

SELECT domain, context, raw_value, error FROM mod.unresolved() WHERE state = 'no_match';

-- 4. Decide. Reject anything wrong, approve the rest, apply. Fix the
--    leftovers by hand (here: West African CFA franc is not in the code set).
-- SELECT mod.reject(<id>, 'reason');
SELECT mod.approve(id) FROM mod.proposals WHERE kind = 'crosswalk' AND status = 'proposed';
SELECT mod.apply(id)   FROM mod.proposals WHERE kind = 'crosswalk' AND status = 'approved';
-- SELECT mod.map_value('currency', 'CFA franc', '<code>', 'crm');

-- 5. Resolve again: everything mapped is answered from the crosswalks, with
--    no model calls.
SELECT count(*) AS model_calls_before FROM mod.calls;
SELECT source_system, customer,
       mod.resolve('country',  country_raw,  source_system) AS country,
       mod.resolve('currency', currency_raw, source_system) AS currency
  FROM demo.customer_sources
 ORDER BY source_system, id;
SELECT count(*) AS model_calls_after FROM mod.calls;

SELECT domain, context, raw_value, target_key, method FROM mod.crosswalks ORDER BY 1, 2, 3;
