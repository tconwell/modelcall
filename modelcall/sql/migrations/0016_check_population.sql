-- Conformance figures disappeared after a definition was approved.
--
-- mod._semantics_changed queues a full check when a column's definition changes.
-- It inserted the run and set the run's population_run_id in one statement, but
-- an UPDATE cannot see rows inserted by a CTE of the same statement, so the
-- population stayed NULL. The recheck then recorded every value of the column
-- against no run, and mod.conformance and mod.violations showed nothing until the
-- column was checked again by hand.
--
-- A full run is now its own population from the moment it is inserted, whatever
-- inserts it, and the runs and verdicts the old trigger left behind are repaired.

CREATE FUNCTION mod._check_run_population() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.kind = 'full' AND NEW.population_run_id IS NULL THEN
        NEW.population_run_id := NEW.id;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER check_run_population BEFORE INSERT ON mod.check_runs
    FOR EACH ROW EXECUTE FUNCTION mod._check_run_population();

CREATE OR REPLACE FUNCTION mod._semantics_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    col text := NEW.schema_name || '.' || NEW.table_name || '.' || NEW.column_name;
BEGIN
    IF NEW.column_name IS NOT NULL AND EXISTS (SELECT FROM mod.checks c WHERE c.column_name = col)
       AND NOT EXISTS (SELECT FROM mod.check_runs r WHERE r.column_name = col AND r.state = 'queued' AND r.kind = 'full') THEN
        INSERT INTO mod.check_runs (column_name, kind) VALUES (col, 'full');  -- check_run_population sets its population
        PERFORM pg_notify('modelcall_check', col);
    END IF;
    RETURN NULL;
END $$;

-- Repair: every full run gets its population, and the latest finished run of each
-- affected column gets back the verdicts it recorded and the figures it should have had.
DO $$
DECLARE
    r     record;
    st    jsonb;
    total numeric;
    ci    record;
BEGIN
    FOR r IN
        SELECT x.id, x.column_name, x.definition_hash,
               x.state = 'done' AND x.id = (SELECT y.id FROM mod.check_runs y
                                             WHERE y.column_name = x.column_name AND y.kind = 'full' AND y.state = 'done'
                                             ORDER BY y.finished_at DESC NULLS LAST LIMIT 1) AS latest
          FROM mod.check_runs x
         WHERE x.kind = 'full' AND x.population_run_id IS NULL
         ORDER BY x.id
    LOOP
        UPDATE mod.check_runs x SET population_run_id = x.id WHERE x.id = r.id;
        CONTINUE WHEN NOT r.latest;
        UPDATE mod.value_judgments v SET last_run_id = r.id
         WHERE v.column_name = r.column_name AND v.last_run_id IS NULL;
        st := mod._conformance_stats(r.column_name, r.id, r.definition_hash);
        total := nullif((st ->> 'total')::numeric, 0);
        ci := mod._wilson((st ->> 'violate')::numeric, (st ->> 'total')::numeric);
        UPDATE mod.check_runs x
           SET distinct_values = (st ->> 'distinct')::bigint,
               conform_rows = (st ->> 'conform')::numeric, violate_rows = (st ->> 'violate')::numeric,
               unsure_rows = (st ->> 'unsure')::numeric, unjudged_rows = (st ->> 'unjudged')::numeric,
               conform_pct = round(100 * (st ->> 'conform')::numeric / total, 2),
               violate_pct = round(100 * (st ->> 'violate')::numeric / total, 2),
               unknown_pct = round(100 * ((st ->> 'unsure')::numeric + (st ->> 'unjudged')::numeric) / total, 2),
               violate_ci_low = CASE WHEN x.sampled THEN round(100 * ci.low, 2) END,
               violate_ci_high = CASE WHEN x.sampled THEN round(100 * ci.high, 2) END,
               by_category = st -> 'by_category'
         WHERE x.id = r.id;
        UPDATE mod.conformance_history h
           SET conform_pct = x.conform_pct, violate_pct = x.violate_pct, unknown_pct = x.unknown_pct,
               distinct_values = x.distinct_values
          FROM mod.check_runs x
         WHERE h.run_id = r.id AND x.id = r.id;
    END LOOP;
END $$;

INSERT INTO mod.migrations (id) VALUES ('0016_check_population');
