-- modelcall semantic data quality walkthrough: does a column hold what it is defined to hold?
-- Run the steps one at a time. The checks run in the engine (modelcall serve --worker or
-- modelcall worker), or all at once from the command line:
--     modelcall check postgresql://.../modelcall --schema demo --column carrier --allow-values
-- Needs a default model profile (see 003_demo_queries.sql).

-- 0. An orders table whose carrier column passes every form-based check (not null, text,
--    no odd characters) and still holds delivery methods, locations and placeholders.
CREATE TABLE IF NOT EXISTS demo.orders (
    order_id     serial PRIMARY KEY,
    carrier      text NOT NULL,
    ship_country text NOT NULL,
    total        numeric(12, 2)
);
INSERT INTO demo.orders (carrier, ship_country, total)
SELECT carrier, country, 20 + (g * 37) % 400
  FROM (VALUES ('DHL', 'DE', 12), ('UPS', 'US', 10), ('FedEx', 'US', 9),
               ('Royal Mail', 'GB', 7), ('DPD', 'FR', 4), ('La Poste', 'FR', 3),
               ('Store pickup', 'GB', 4), ('Express', 'US', 3), ('Next day', 'GB', 3),
               ('Warehouse 3', 'DE', 2), ('N/A', 'US', 2), ('TBD', 'FR', 1))
       AS c(carrier, country, n),
       generate_series(1, 100) g
 WHERE g <= c.n * 5;

-- 1. The definition is the test. Give one (with the kinds of values that would not belong),
--    or let the check write one and propose it for review.
SELECT mod.define('demo.orders.carrier',
                  'The shipping carrier that delivers the order, such as UPS, DHL or Royal Mail.',
                  ARRAY['delivery_method', 'location', 'placeholder', 'other']);

-- 2. Values leave the database, so the column must be shared with modelcall (policy allow).
--    The ship-to country is context: "Post" names a different carrier in each country.
SELECT mod.set_policy('demo.orders.carrier', 'allow');
SELECT mod.set_policy('demo.orders.ship_country', 'allow');
SELECT mod.check_column('demo.orders.carrier', context => ARRAY['ship_country'], watch => true);

-- 3. After the engine has run it: one distinct value is one judgment, weighted by rows.
SELECT column_name, rows, conform_pct, violate_pct, unknown_pct, distinct_values, verification, by_category
  FROM mod.conformance;
SELECT * FROM mod.violations('demo.orders.carrier');

-- 4. Until a person has audited a sample, the metric is "unverified". Label a stratified
--    sample; each label overrides the model and becomes an evaluation example.
SELECT * FROM mod.audit_sample('demo.orders.carrier', 9);
SELECT mod.judge_value('demo.orders.carrier', 'Express', 'violates', 'delivery_method');
SELECT mod.judge_value('demo.orders.carrier', 'Warehouse 3', 'violates', 'location');
SELECT column_name, violate_pct, audited_precision, audited_values, verification FROM mod.conformance;

-- 5. Keep it current: new values are judged as they arrive (watch => true); known values
--    never call a model again.
INSERT INTO demo.orders (carrier, ship_country, total) VALUES ('Post', 'DE', 90);
SELECT * FROM mod.conformance_trend WHERE column_name = 'demo.orders.carrier';

-- 6. Make it a gate: a conformance rule fails mod.check_rules (and the exported dbt test)
--    below a threshold.
SELECT mod.approve(mod.propose('quality_rule', '{"name": "carrier_conforms", "schema": "demo", "table": "orders",
    "column": "carrier", "rule": "conformance", "params": {"threshold": 0.95}}'));
SELECT mod.apply(id) FROM mod.proposals WHERE kind = 'quality_rule' AND target = 'rule:carrier_conforms' AND status = 'approved';
SELECT * FROM mod.check_rules('demo');

-- 7. How accurate is the check? The audited labels are examples; compare models on them.
SELECT * FROM mod.evaluate('column:demo.orders.carrier');
SELECT model, n, accuracy, precision, usd_per_1k FROM mod.eval_summary
 WHERE subject = 'demo.orders.carrier' ORDER BY run_id DESC;

-- Violations are reported, never repaired automatically. The usual remedy is a crosswalk to a
-- reference list of carriers (crosswalks: 005_master_data_walkthrough.sql), after which
-- mod.check_column(..., reference => 'carrier') settles known carriers without a model.
