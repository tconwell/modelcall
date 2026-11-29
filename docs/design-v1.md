# modelcall design: from built milestones to 1.0

Status: proposed, 2026-11-15; implemented the same day, see [Implementation status](#implementation-status). It follows six milestones that are already built. This document covers what the design still lacks, what 1.0 contains, and what waits.

## 1. Where the design stands

Built and tested against the fake provider: the engine and SQL functions, tasks attached to tables, the agent with `comment` proposals, code-set crosswalks, bronze-to-silver mappings, packaging.

Three things the design does not yet answer:

1. **Why would someone pick this over the function their cloud already ships?** AlloyDB has `ai.generate`, `ai.if` and `ai.rank` generally available and previewed `ai.classify` and `ai.extract` on 2026-11-12. Azure Database for PostgreSQL has `azure_ai` semantic operators in preview. The functions layer alone is a commodity, so the design has to make the governed layer the product.
2. **How does anyone know the answers are right?** There is no way to measure a task's accuracy, compare models, or justify auto-approval. Every other feature depends on this.
3. **How does a first-time user get value in ten minutes?** Today they must deploy a service, run migrations, create roles and set a key before the first result.

Sections 2 to 4 answer these. Sections 5 to 9 complete the feature areas you listed. Section 10 is the scope cut.

## 2. Evaluation (new, required for 1.0)

Evaluation is what turns "an LLM wrote this" into "this task is 97% accurate on our data with the cheap model". It is also the part of the product that accumulates value the longer it is used.

```sql
-- Labelled examples for a task. Reviewer corrections are added automatically.
SELECT mod.add_example('ticket_category', input => 'Card was charged twice', expected => '"billing"');
SELECT mod.import_examples('ticket_category', 'qa.labelled_tickets', input => 'body', expected => 'label');

-- Run the examples against one or more model profiles.
SELECT * FROM mod.evaluate('ticket_category', models => ARRAY['fast', 'smart', 'local']);
--  model | n | correct | abstained | invalid | accuracy | usd_per_1k | p50_ms

SELECT * FROM mod.eval_failures(run_id);     -- input, expected, got
```

Design:

- `mod.examples` (task, input, expected, source: `manual | correction | import`, held_out) and `mod.eval_runs` / `mod.eval_results`. Evaluation calls go through `Engine.run`, so they are cached, recorded in `mod.calls` and budgeted like any other call.
- **Corrections feed examples.** When a reviewer rejects a proposal and supplies the right answer (`mod.map_value`, a `mod.revise`, or an edit to an attached output column made through `mod.correct`), the pair is stored as an example.
- **Examples feed prompts.** A task can set `few_shot => n`: the engine adds the n examples most similar to the input, never ones marked `held_out`. Held-out examples are the test set.
- **Auto-approval is gated on measurement.** A rule such as "auto-accept `crosswalk` proposals for domain `country`" can only be enabled with a minimum measured precision on at least N examples, and it records the eval run that justified it. Model self-reported confidence is never the gate.
- **Regression check on change.** Creating a new task version or changing a model profile with examples present reports the accuracy difference before the new version becomes current.

This closes the "Not yet: auto-approval rules, `mod.revise`" items from M3.

## 3. Cost and throughput (required for 1.0)

One call per row is the wrong default for bulk work, and it is where the cloud-native functions are ahead (AlloyDB batches calls inside the executor).

| Change | Effect | Where |
| --- | --- | --- |
| **Several inputs per call** for short inputs (classification, filter, crosswalks): pack up to k items, return an array keyed by item id, validate per item, retry only the failed items singly | Typically several times fewer tokens, because instructions are sent once per batch | `Engine.run`; the cache key stays per item |
| **Prompt caching** of instructions, schema and few-shot examples | Lower input cost and latency on providers that support it | provider adapters |
| **Provider batch APIs** (Anthropic Message Batches, OpenAI Batch) as a job mode: `mod.attach(..., mode => 'batch')` | About half price, results within hours; right for backfills | worker: submit, poll, write back through the same `complete_work` path |
| **Model cascade**: run the cheap profile, escalate abstentions and invalid outputs to a stronger one | Cheap-model cost on easy rows | task option `escalate_to` |
| **Model routing**: low, medium and high tiers in `mod.settings`; the low model picks a tier once per task, checked column, domain or inline spec that names no model, and a subject with labelled examples is then measured on all three tiers and routed to the cheapest within a tolerance of the best | Each job runs on the least expensive tier that does it reliably, without the user choosing a model per task | `Engine.choose_model`, `mod.routes`, `mod.measure_route`, `mod.route_measurements` |
| **`mod.estimate` reports all of the above** | The user sees the cost before spending it | SQL |

Batched answers must be measured against single-item answers in the evaluation harness before batching becomes a default, because packing items can lower accuracy.

## 4. First ten minutes (required for 1.0)

| Problem | Design |
| --- | --- |
| A service to deploy before any result | `modelcall run <command>`: one process that migrates if needed, runs the work to completion and exits. `modelcall check postgresql://... --schema shop` (section 5.2), `modelcall annotate ...` and `modelcall classify ...` are thin wrappers. No long-running engine, no bridge, nothing but a connection string and a model key |
| The sync functions need `plpython3u` | Add bridge variants selected by `modelcall install-bridge`: `http` (pgsql-http) and `pg_net`, for platforms that offer them (Supabase has both). The functions and the 100-call cap stay identical. On platforms with neither, the functions raise the existing "use a task" error |
| Install is a CLI migration only | Also package the SQL as a Trusted Language Extension (`pg_tle`), which RDS and Aurora support, and publish it on database.dev for Supabase. To verify: whether role creation and `SECURITY DEFINER` objects install cleanly under `pg_tle` |
| No model key to try it | The quickstart works with a local model through the `openai` provider (Ollama), and the Docker Compose file gains an optional Ollama profile |
| Reviewing proposals in psql | See section 8 |

## 5. Semantics, annotations and semantic data quality (extend M3)

### 5.1 Semantics and annotations

Comments are the right first output because every tool reads them, but a comment is one free-text field. Agents and BI tools writing SQL against the database need more than that.

- **`mod.semantics`**: one row per table or column with definition, synonyms, unit, value format, example values (only where policy is `allow`), sensitivity class, and the proposal that set it. `COMMENT ON` is rendered from it, so comments stay the portable copy.
- **New proposal kinds**, each with a validator, preview and apply like `comment`:

  | Kind | Apply does |
  | --- | --- |
  | `sensitivity` | Records a PII or sensitivity class, and sets data policy to `metadata` or `deny` |
  | `relationship` | Records an undeclared foreign key the agent verified with a query (orphan count in the evidence). Optionally adds the constraint `NOT VALID` |
  | `quality_rule` | Records a check (not null, accepted values, range, uniqueness) as a row in `mod.rules`; `mod.check_rules()` runs them. Never adds a constraint by itself |
  | `task` | `mod.create_task` + `mod.attach`, already built |

- **Staleness.** Each row stores a fingerprint of the object it describes. `mod.semantics_status` lists new, changed and dropped objects, and `modelcall annotate --changed` covers only those. This is polling, not an event trigger, so it works without superuser.
- **Exports.** `modelcall export --format dbt` (schema.yml with descriptions and tests from `quality_rule`), `--format sql` (a migration file of `COMMENT ON` statements for teams that review through pull requests), and `--format json`.
- **MCP server.** `modelcall mcp` serves the semantics, crosswalks and mapping specs to coding and analytics agents as read-only context, plus a `propose` tool that writes proposals. An agent connected this way gets governed definitions, and anything it wants to change goes through the same review. This is the main integration for distribution.

### 5.2 Semantic data quality (the lead feature)

Existing data-quality checks test form: nulls, types, ranges, uniqueness, accepted values. A column `carrier` in which 30% of rows say "Store pickup" or "Express" passes all of them. Semantic conformance asks a different question: **does each value belong to what the column is defined to hold?** The approved definition from 5.1 is the test.

```sql
SELECT mod.check_column('shop.orders.carrier');                      -- queue a check; the worker runs it
SELECT * FROM mod.conformance;
--  column | rows | conform_pct | violate_pct | unknown_pct | distinct_values | audited_precision | checked_at
SELECT * FROM mod.violations('shop.orders.carrier');
--  value | rows | category ('delivery_method', 'location', 'placeholder') | rationale
SELECT mod.judge_value('shop.orders.carrier', 'Store pickup', 'violates', 'delivery_method');
```

`modelcall check postgresql://... --schema shop` does the same from the command line, proposing definitions first for columns that have none.

- **Judge distinct values, not rows.** The check reads `SELECT value, count(*) ... GROUP BY value`, sends each distinct normalized value once, and weights the verdicts by row count. A million rows with 400 distinct values cost 400 judgments. Above a configurable number of distinct values the check judges a frequency-weighted sample and reports the metric with a confidence interval.
- **Verdicts:** `conforms`, `violates` with a category, or `unsure`. Categories come from a first pass over a sample and are approved together with the definition, so later runs classify into a fixed list. `unsure` is reported as its own share and never folded into either side.
- **Storage:** `mod.value_judgments` (column, normalized value, verdict, category, definition version, call id), the same shape as a crosswalk. Known values never call a model again, and a reviewer's `mod.judge_value` overrides the model and is stored as an evaluation example (section 2).
- **Reference data first.** `mod.check_column(..., reference => 'carrier')` treats values that resolve in a master-data domain as conforming without a model. The model judges only what the reference does not settle.
- **Context.** `context => ARRAY['ship_country']` judges value and context together when meaning depends on a neighbouring column. Checks that span whole rows (cross-field contradictions) wait.
- **Stays current.** With `watch => true`, triggers queue new distinct values as they arrive, as in M2. A new definition version marks the judgments stale and re-queues them.
- **History and gates.** Each run writes a row to `mod.conformance_history`. A `quality_rule` of type `conformance` with a threshold makes `mod.check_rules()` fail below it, and the dbt export turns it into a test.
- **Policy.** Values leave the database, so the column must have data policy `allow`. Columns under `metadata` or `deny` are skipped and listed as such.
- **Which columns.** Text and enum-like columns whose definition names a kind of thing (an organisation, a place, a product, a status). Identifiers, free text and numeric measures are skipped by default.

**Accuracy.** The judgment depends on what the model knows about the world, and it will be wrong about obscure values. Three controls:

1. `mod.audit_sample(column, n)` returns a sample stratified by verdict for a person to label. The labels become examples, and `mod.conformance` shows the measured precision beside the metric. Until a column has been audited its metric is marked `unverified`.
2. The model is told to answer `unsure` when it does not recognise a value, and the evaluation harness measures how often it guesses instead.
3. Violations are reported, never repaired automatically. A remedy (map the values to a reference list, or move them to another column) is the user's change to make.

Prior work exists in research (Cocoon's semantic profiling, llmclean), but a review of six major data-quality tools in 2026 found none that validate values with a model. The contribution here is making the check repeatable, incremental, audited and tied to an approved definition.

## 6. Mapping and standardization (extend M4)

- **Large code sets.** Above a few thousand codes, candidate ranking in the engine is too slow and too weak. Use `pgvector` when installed (embeddings of code labels, stored in a side table) and fall back to the current ranking when not. This is the only place the product uses embeddings; retrieval and RAG stay out of scope.
- **Pattern standardization** for values that have no code set (phone numbers, dates, units, addresses): the agent proposes a `transform` (an expression in the mapping compiler's whitelist), `preview` shows before and after on real values with the failures counted, and apply stores it for use in mappings. The model writes the rule once; the rule runs as SQL.
- **Hierarchies and many-to-one** (a raw value that maps to a code plus a qualifier) wait for demand.

## 7. Entity resolution: "auto MDM" (v1.1, designed now)

Code-set mapping is done. Mastering entities (customers, suppliers, products) is a different problem: the target set is not given, and a false merge is costly and hard to see.

```sql
SELECT mod.create_entity_domain('supplier',
         sources   => '{"erp.vendors": {"key": "vendor_id"}, "crm.accounts": {"key": "id"}}',
         match_on  => ARRAY['name', 'tax_id', 'country', 'postcode'],
         identifiers => ARRAY['tax_id'],                       -- equal => same entity, different => never merge
         survivorship => '{"name": "most_recent", "address": {"prefer": ["erp.vendors"]}}');

SELECT mod.match('supplier');                 -- queue matching; the worker does the rest
SELECT * FROM mod.match_candidates('supplier');   -- pairs with evidence, as proposals of kind 'match'
SELECT mod.approve(91);  SELECT mod.apply(91);
SELECT * FROM mod.golden('supplier');         -- one row per master id, attributes chosen by survivorship
SELECT mod.split(master_id, ARRAY[...]);      -- always reversible
```

- **Pipeline:** normalize, then block (exact identifier, normalized-name prefix, `pg_trgm` or `pgvector` if installed, otherwise engine-side ranking), then deterministic rules (identifier equality decides without a model), then the model judges the remaining pairs with their attributes and answers `match | different | unsure` with the fields it relied on, then clusters are formed from approved matches.
- **Stable master ids** in `mod.entities`, source links in `mod.entity_links`, every merge and split in `mod.proposal_events`. Merges are link changes, never row deletions, so every one can be undone.
- **Survivorship is deterministic** and separate from identity: per-field rules choose the value; no model is involved.
- **Limits stated up front:** one database, batch matching, on the order of a million records per domain. No real-time match-on-write, no cross-database sources.
- **Release gate:** measured false-merge and missed-match rates on a labelled public dataset, published. Auto-approval for matches stays off until section 2's gate is met for the domain.

This is the area where specialist vendors have ten years' lead. Ship it after 1.0, and only if design partners ask for it.

## 8. Review experience

Reviewing in SQL works for the engineer who installed the product and for nobody else.

1. **Pull-request review (1.0).** `modelcall export --format sql --run 12` writes approved-pending proposals as a migration file. Teams review it like any schema change, and applying it marks the proposals applied. This needs no UI and fits how the target user already works.
2. **Terminal review (1.0).** `modelcall review`: page through proposals with before, after and evidence; approve, reject or edit with one key.
3. **Web review (after 1.0).** A small page served by the engine for stewards who don't use a terminal: queues per domain, bulk approve, search. This is the natural boundary of a paid edition (SSO, per-domain reviewers, audit export).

## 9. Trust, security and operations

- **Threat model, written down.** Row contents are untrusted input to the model. The agent can only read what policy allows and can only write proposals, so the worst outcome of an injected instruction is a bad proposal, which a reviewer sees. Two additions: proposals whose text contains instruction-like content are flagged in `preview`, and semantics served over MCP are marked as data so a downstream agent does not treat a column comment as an instruction.
- **Policy applies to tasks too.** `mod.attach` refuses an input expression that reads a column with policy `deny`, and `mod.estimate` lists which columns leave the database and to which provider.
- **Ledger growth.** Partition `mod.calls` by month, and have `mod.purge_calls` drop partitions. Keep cache entries referenced by current results.
- **Metrics.** `/metrics` in Prometheus format: queue depth, lag, calls, failures, spend. Agent spend added to `mod.usage`.
- **Gaps from M2 and M5:** partitioned source tables, `TRUNCATE` capture, delete propagation in mappings, watermark-based incremental reads, automatic reprocessing when a task version changes (opt-in per attachment).
- **Compatibility promise from 1.0:** the SQL surface in the README is stable within a major version, migrations only move forward, and CI covers PostgreSQL 15 to 18.

## 10. Scope

| Release | Contains | Gate |
| --- | --- | --- |
| **0.2 "true"** | Nothing new. Verify what is not yet verified: a real RDS, Cloud SQL, Azure, Supabase and Neon instance; real calls to each provider; Docker images; CI; PostgreSQL 18. Licence and repository rename | The demo passes on each platform, with the results in the docs |
| **0.3 "ten minutes"** | Section 4 (`modelcall run`, `modelcall check`, `modelcall annotate`, `http`/`pg_net` bridges, local-model quickstart), section 5.2 one-shot checks with `mod.conformance` and `mod.violations`, section 8 items 1 and 2, section 5.1 staleness and dbt/sql export | A new user gets a conformance report on their own schema in under ten minutes |
| **0.4 "measured"** | Section 2 (evaluation, corrections as examples, gated auto-approval), section 5.2 audit samples, reference domains, watch mode and history, section 3 (multi-input calls, prompt caching, batch mode, cascade) | Published precision and recall of conformance checks on public datasets with known contamination, and accuracy and cost per 1,000 rows for classify, extract and resolve, across at least three models including a local one |
| **1.0** | Section 5.1 (`mod.semantics`, new proposal kinds, MCP server), section 6, section 9, `pg_tle` packaging | Three design partners running attached tasks or crosswalks in production for 30 days |
| **1.1** | Entity resolution (section 7), web review | Published false-merge and missed-match rates |
| **Not planned** | Embeddings and RAG pipelines, vector search, chat or text-to-SQL, connectors to other databases, a pipeline scheduler, LLM-based masking | These are owned by pgvector, pgai, the warehouses and orchestrators. modelcall integrates with them |

## 11. Decisions needed

1. **Public name.** Decided 2026-11-28: **modelcall**, open source on GitHub, with `mod` kept as the schema.
2. **Licence.** Decided 2026-11-28: Apache-2.0 ([LICENSE](../LICENSE)).
3. **Launch wedge.** Decided 2026-11-15: lead with semantic data quality (`modelcall check`, section 5.2). Annotation is its first step, and attached tasks and crosswalks are what people stay for. The decision is provisional until the accuracy experiment in release 0.4 confirms the checks hold up on real data.

## Implementation status

Built on 2026-11-15 in migrations `0007_ledger` to `0012_entities` and the engine, with tests against a real PostgreSQL (18 locally; CI covers 15 to 18) and the fake provider. 220 tests pass.

| Section | Built | Notes |
| --- | --- | --- |
| 2 Evaluation | `mod.examples`, `add_example`, `import_examples`, `evaluate` (tasks, domains, checked columns), `eval_summary`, `eval_failures`; corrections from `map_value`, reviewed crosswalks, `revise`, `correct`, `judge_value`; `few_shot` with held-out examples; `enable_auto_approval` with the justifying run recorded on the rule and on every crosswalk it accepts; candidate task versions with `task_regressions` and `promote_task`; re-evaluation and auto-approval shut-off when a model profile changes | `mod.evaluate` queues runs and returns their ids rather than the table itself, since the core has no synchronous path to the engine; `modelcall evaluate` prints the table |
| 3 Cost and throughput | `pack`, prompt caching (Claude breakpoint on the system prompt, OpenAI cached tokens recorded), `mode => 'batch'` (Message Batches, OpenAI Batch), `escalate_to`, model routing over three tiers (migrations 0018, 0019: measured when there are labelled examples), cost per call, `estimate` v2 | Batched answers are validated per item; measuring packed against single-item accuracy is done with `mod.evaluate` on a task with and without `pack` |
| 4 First ten minutes | `modelcall run`, `check`, `annotate`, `classify`, `evaluate`, `export`, `review`, `mcp`; `http` bridge; `modelcall package` and `modelcall sql --tle`; `--model ollama:...`; Ollama in Docker Compose | **pg_net bridge: not possible.** pg_net sends requests only after the calling transaction commits, so a function cannot wait for its answer. `install-bridge --kind pg_net` explains this; Supabase has `http` |
| 5.1 Semantics | `mod.semantics`, `define`, `semantics_status`, kinds `sensitivity`, `relationship`, `quality_rule`, `task` (plus `transform`, `match`), `mod.propose`, exports (dbt, sql, json), MCP server | `comment` proposals carry the richer fields (synonyms, unit, format, examples, categories) rather than a separate kind |
| 5.2 Semantic data quality | `check_column`, `check_schema`, `check_candidates`, `conformance`, `violations`, `judge_value`, `audit_sample`, reference domains, context columns, watch mode, `conformance_history` and `conformance_trend`, conformance rules, policy skip, sampling with a Wilson interval | Audited precision is the precision of the model's `violates` verdicts on labelled values |
| 6 Mapping and standardization | Embedding ranking for large code sets (pgvector in SQL, else in the engine), `transform` proposals with `check_transform`, `{"transform": ...}` in mappings, `mod.transform()` | Hierarchies and many-to-one wait, as designed |
| 7 Entity resolution | `create_entity_domain`, `match`, `match_candidates`, `golden`, `split`, `undo_merge`, `merge_records`, `entity_status` | Built ahead of 1.1. The release gate (published false-merge and missed-match rates on a public dataset) is not met |
| 8 Review | Migration-file export with `mark_applied`, `modelcall review`, web review at `/review` | The web page has queues, search, preview, decisions and bulk approve; SSO and per-domain reviewers are the paid-edition boundary and are not built |
| 9 Trust and operations | [Threat model](threat-model.md), instruction flags, MCP data marking, deny check on `attach`, columns listed in `estimate`, partitioned `mod.calls` with reference-safe purge, `/metrics`, agent spend in `mod.usage`, partitioned sources, `TRUNCATE` capture, delete propagation and watermarks in mappings, `reprocess_on_change` | Column-level `allow` now grants the column even when its table is at the default `metadata` (it did not before) |

Not verified here, and needed before the release gates in section 10:

- Real calls to any provider (Anthropic, OpenAI, Bedrock, Vertex, Foundry, Ollama), including prompt-cache hits and the Message Batches and OpenAI Batch APIs. Only the fake provider and stubbed SDK calls are tested.
- The `http` bridge (pgsql-http was not installed on the test server; its test skips), pgvector ranking in SQL, and installing through `pg_tle` (whether role creation and `SECURITY DEFINER` objects install cleanly there remains the open question from section 4).
- Managed instances (RDS, Cloud SQL, Azure, Supabase, Neon), the Docker images (including the pinned Ollama image tag) and the CI workflow.
- The accuracy experiment that the launch wedge depends on (section 11.3).
- The public name and the licence were decided on 2026-11-28 (modelcall, Apache-2.0).
