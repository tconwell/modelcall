# Demo database

A small `demo` schema for trying modelcall: customer feedback to classify, invoices and addresses to extract into typed tables, contact notes, 10-K passages, company-name variants, country/currency code sets with messy customer records from three source systems, and CRM/ERP extracts for a silver customer model.

| File | Contents |
| --- | --- |
| [001_schema.sql](001_schema.sql) | `demo` schema and tables, including the typed `demo.invoices` and `demo.address_targets` extraction targets |
| [002_seed.sql](002_seed.sql) | Sample rows |
| [003_demo_queries.sql](003_demo_queries.sql) | Runnable examples of every function |
| [004_agent_walkthrough.sql](004_agent_walkthrough.sql) | Step-by-step: set a data policy, let the agent propose definitions, review and apply them |
| [005_master_data_walkthrough.sql](005_master_data_walkthrough.sql) | Step-by-step: map messy country and currency values from three source systems to code sets |
| [006_bronze_to_silver_walkthrough.sql](006_bronze_to_silver_walkthrough.sql) | Step-by-step: load one silver customer table from CRM and ERP extracts with reviewed, rerunnable mappings |
| [007_conformance_walkthrough.sql](007_conformance_walkthrough.sql) | Step-by-step: check that a shipping carrier column holds carriers, audit the result, keep it current and gate on it |
| [008_entities_walkthrough.sql](008_entities_walkthrough.sql) | Step-by-step: one master record per customer across CRM and ERP, with reviewed matches, golden records and undo |
| [load.sql](load.sql) | Loads schema and seed data |

```bash
psql -d modelcall -f demo_db/load.sql
psql -d modelcall -f demo_db/003_demo_queries.sql
```

The queries need the sync bridge and a default model profile; see the top of `003_demo_queries.sql`.
