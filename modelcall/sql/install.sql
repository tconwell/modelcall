-- Fresh install with psql:  psql -d yourdb -1 -f modelcall/sql/install.sql   (or: modelcall sql | psql -d yourdb -1)
-- Upgrades:                 modelcall migrate
-- Optional sync bridge:     modelcall install-bridge --engine-url ... [--kind http]
-- As an extension (pg_tle on RDS/Aurora, database.dev): modelcall package --out dir
\set ON_ERROR_STOP on

\ir migrations/0001_core.sql
\ir migrations/0002_tasks.sql
\ir migrations/0003_agent.sql
\ir migrations/0004_master_data.sql
\ir migrations/0005_mappings.sql
\ir migrations/0006_providers.sql
\ir migrations/0007_ledger.sql
\ir migrations/0008_evaluation.sql
\ir migrations/0009_semantics.sql
\ir migrations/0010_conformance.sql
\ir migrations/0011_standardization.sql
\ir migrations/0012_entities.sql
\ir migrations/0013_check_controls.sql
\ir migrations/0014_preview_categories.sql
\ir migrations/0015_agent_and_rules.sql
\ir migrations/0016_check_population.sql
\ir migrations/0017_rename_to_modelcall.sql
\ir migrations/0018_routing.sql
\ir migrations/0019_measured_routing.sql
\ir migrations/0020_watch_costs_categories.sql
