# Guide

Every capability of modelcall, one section each. New to it? Start with the [tutorial](tutorial.md). Looking up a function, view, command or setting? See the [reference](reference.md).

- [AI functions in SQL](#ai-functions-in-sql)
- [Tasks over tables](#tasks-over-tables)
- [Definitions and the agent](#definitions-and-the-agent)
- [Semantic data quality](#semantic-data-quality)
- [Evaluation](#evaluation)
- [Review and governance](#review-and-governance)
- [Master data](#master-data)
- [Entity resolution](#entity-resolution)
- [Bronze-to-silver mappings](#bronze-to-silver-mappings)
- [Agents, dbt and BI tools](#agents-dbt-and-bi-tools)
- [Cost and throughput](#cost-and-throughput)
- [Model profiles](#model-profiles)
- [Running in production](#running-in-production)

## AI functions in SQL

Call a model from any query. These functions need the sync bridge and a running engine (see [Running in production](#running-in-production)). These examples assume the source tables already exist. The second argument supplies the allowed labels, the condition to evaluate or the extraction schema:

```sql
SELECT mod.classify(body, ARRAY['billing', 'bug', 'feature']) FROM tickets LIMIT 20;

SELECT * FROM tickets WHERE mod.filter(body, 'the customer threatens to cancel');

SELECT r.*
  FROM bronze.invoice_text t
 CROSS JOIN LATERAL jsonb_to_record(mod.extract_json(t.body, '{
   "type": "object",
   "properties": {
     "vendor":   {"type": "string"},
     "invoice_no": {"type": "string"},
     "issued":   {"type": "string", "format": "date"},
     "total":    {"type": "number"},
     "currency": {"type": "string", "enum": ["EUR", "GBP", "USD"]}
   },
   "required": ["vendor", "invoice_no", "issued", "total", "currency"],
   "additionalProperties": false
 }'::jsonb)) AS r(
   vendor text, invoice_no text, issued date, total numeric, currency text
 )
 LIMIT 20;
```

| Function | Returns |
| --- | --- |
| `mod.classify(content, labels[], instructions, allow_abstain, model, use_cache, on_error)` | One of `labels`, or NULL if the model abstained |
| `mod.filter(content, condition, ...)` | boolean |
| `mod.extract(content, NULL::some_type, instructions, ...)` | A value of `some_type`: a table row type (column types, enums and `COMMENT`s define the schema), a scalar such as `date`, or an array |
| `mod.extract_json(content, json_schema, ...)` | jsonb matching the schema |
| `mod.generate(prompt, instructions, ...)` | text |
| `mod.run(task, input, ...)` | jsonb output of a named task |
| `mod.create_task(name, instructions, output, model, allow_abstain, description, few_shot, pack, escalate_to, promote)` | A new task version (unchanged definitions reuse the current one; with examples it is a candidate until `mod.promote_task`) |
| `mod.schema_of(regtype)`, `mod.enum_of(VARIADIC text[])` | JSON Schema helpers |

All AI functions take `model => 'profile'` (defaults to `mod.settings.default_model`) and `on_error => 'raise' | 'null'`. Call `mod.extract` in `FROM` with `LATERAL` as above. `(mod.extract(...)).*` in a select list makes Postgres call it once per column.

At most 100 synchronous calls are allowed per transaction (`SET mod.max_sync_calls = n` to change), so an accidental `SELECT mod.classify(...) FROM big_table` fails fast instead of running for hours.

For whole tables, use [tasks](#tasks-over-tables) instead: they run in the background, stay current and need no bridge.

## Tasks over tables

`mod.attach` binds a named task to a table. Existing rows are queued immediately (a backfill), and with `watch => true` (the default) triggers queue inserted rows and rows whose input changed. The worker fills the output and keeps it current.

```sql
SELECT mod.create_task('ticket_category', 'Categorise the support ticket.',
                         mod.enum_of('billing', 'bug', 'feature', 'other'), model => 'fast');

SELECT mod.attach(
  task   => 'ticket_category',
  source => 'support.tickets',              -- needs a primary key
  input  => $$subject || E'\n' || body$$,   -- any expression over the row's columns, by bare name
  output => 'category',                     -- a column of the table, or a side table such as 'support.ticket_ai'
  watch  => true,
  budget => '{"max_usd": 50}'               -- or max_calls, max_tokens
);
```

| Function / view | Does |
| --- | --- |
| `mod.attach(task, source, input, output, watch, budget, mode, reprocess_on_change)` | Binds the task, creates the triggers (and the side table if needed), queues every row. Returns the attachment id. `mode => 'batch'` uses provider batch APIs; `reprocess_on_change` re-runs every row when the task gets a new current version |
| `mod.estimate(task, source, input)` | Dry run: rows, calls, tokens, cost online and in batch mode, escalation, and the columns sent to the provider. `input` defaults to the attachment's |
| `mod.correct(task, source, key, value)` | Fixes one result by hand and records it as an example |
| `mod.job_status` | Per job: state, pending/running/done/failed/abstained, calls, cache hits, tokens, cost, last error |
| `mod.backfill(task, source, reprocess)` | Queues rows without a current result (new, changed or failed). `reprocess => true` queues every row |
| `mod.set_watch(task, source, watch)` | Turns watching on or off for an attachment. Turning it on also queues rows added or changed meanwhile. `modelcall classify --watch` calls it when the column is already attached |
| `mod.pause(task, source)`, `mod.resume(task, source, budget)` | Stop and restart processing; `resume` can raise a budget that was reached |
| `mod.detach(task, source)` | Removes the triggers and the queue. Results already written stay |

How it behaves:

- **Output.** A column gets the value converted to its type (text, enums, numbers, booleans, dates, arrays, `jsonb`, composite types). A side table is keyed like the source and holds `value`, `outcome`, `task_version`, `call_id` and `updated_at`. An abstention writes NULL (side table: `outcome = 'abstain'`); a NULL input clears the result without calling a model.
- **Change capture.** Only a changed input fingerprint queues a row, so updates to other columns cost nothing, and the worker's own writes never queue anything. Deleted rows are dequeued, and their side-table results are removed.
- **Delivery.** The worker claims a batch with `FOR UPDATE SKIP LOCKED`, commits, calls the model outside any transaction, then writes each result only if the row still has the input it processed. A crashed worker's items are claimed again when their lease expires (heartbeats renew it while the worker lives). Calls it had already made come from the cache in `mod.calls`, and no result is written twice.
- **Failures.** Rate limits, timeouts and provider outages are retried with exponential backoff, up to `MODELCALL_WORKER_MAX_ATTEMPTS`. Invalid and refused outputs fail at once and are never written. `mod.backfill` queues failed rows again.
- **Budgets** cap an attachment's cumulative spend. Cache hits are free. `max_calls` counts rows answered by the model, as `mod.calls` does, so a packed request of 20 rows counts 20; it is exact. `max_tokens` and `max_usd` can be exceeded by the batch in flight when the cap is reached. Then the attachment pauses with the reason in `mod.job_status.paused_reason`. `max_usd` needs prices on the model profile: `params.pricing = {"input_per_mtok": 1.0, "output_per_mtok": 5.0}` (USD per million tokens).
- **Partitioned tables and TRUNCATE.** Attach to a partitioned table (not a partition); rows written through it are captured. `TRUNCATE` removes the queue and side-table results.
- **Policy.** An input expression that reads a column at policy `deny` (by name or as a whole row) is refused.

Attaching requires `modelcall_admin` and ownership of the table. The engine connects as a member of `modelcall_engine`; `attach` grants it `SELECT` on the table and `UPDATE` on the output column (or the side table). Writing to an attached table needs no modelcall privileges.

## Definitions and the agent

`mod.agent(goal, scope)` queues a run; the worker carries it out as a tool-use conversation with a model. The agent can only read, and its only output is **proposals**. Nothing changes until a reviewer approves and applies them.

```sql
SELECT mod.set_policy('sales', 'allow');                   -- let it see values in this schema
SELECT mod.set_policy('sales.customers.email', 'deny');    -- but never this column

SELECT mod.agent(
  goal      => 'Write business definitions for every table and column in schema sales that lacks a good one.',
  scope     => ARRAY['sales'],
  model     => 'smart',            -- any tool-capable profile; default: mod.settings.default_model
  max_steps => 40,
  budget    => '{"max_usd": 2}');  -- or max_tokens

SELECT * FROM mod.agent_status;                    -- state, steps, tokens, cost, proposals, summary
SELECT * FROM mod.agent_trace(1);                  -- every model turn and tool call
SELECT * FROM mod.proposals WHERE run_id = 1;      -- target, payload (before/after), rationale
SELECT mod.preview(17);                            -- before, after, the SQL that would run, stale?
SELECT mod.approve(17);  SELECT mod.reject(18, 'too speculative');
SELECT mod.apply(17);                              -- or mod.approve_run(1) / mod.apply_run(1)
SELECT mod.agent_cancel(1);
```

**Tools.** `list_relations`, `describe` (columns, keys, foreign keys in both directions, checks, comments), `profile` (column statistics), `check_relationship` (how many rows of a candidate foreign key have no match: counts only, on a sample of about 200,000 rows for larger tables), `sample`, `query` (one read-only SELECT, at most 50 rows, 5 s timeout), `check_mapping`, `check_transform` and `propose`. Each runs in a READ ONLY transaction as the `modelcall_agent` role, except `check_relationship`, which the engine runs through a function that returns only counts.

**Data policy** (`mod.set_policy(object, level)` for a schema, table or column; the most specific wins, and `deny` on a schema or table hides everything in it):

| Level | The agent sees |
| --- | --- |
| `allow` | Everything, including values: samples, queries, most-common values and ranges |
| `metadata` (default) | Names, types, constraints, comments, row counts, null and distinct fractions, and how many rows of a candidate relationship have no match. No values |
| `deny` | Nothing: the object does not exist for the agent |

`set_policy` grants `modelcall_agent` SELECT on exactly the allowed tables and columns, so even the agent's own SQL can't read anything else. Rerun it after adding tables to an allowed schema.

**Proposals.** The first kind is `comment`: a definition for a table or column. A proposal records the comment it replaces, and `mod.apply` refuses to overwrite a comment that changed since (`force => true` overrides). Applying runs with the reviewer's own privileges, so it must be done by the object's owner. A new proposal for the same object supersedes the open one. Every decision is logged in `mod.proposal_events`.

**Runs** are recorded step by step in `mod.agent_steps`. If a worker dies, another one resumes the run where it stopped once the lease expires, and proposals are never recorded twice. Runs stop when the model is done, at `max_steps`, at the budget, or on `mod.agent_cancel`.

Roles: `modelcall_admin` starts runs and sets policy, `modelcall_reviewer` approves, rejects and applies (`modelcall_admin` includes it), and `modelcall_user` can read runs and proposals.

**Defining by hand.** `mod.define(object, definition, categories, unit, value_format, synonyms)` sets a definition directly, as in [step 4 of the tutorial](tutorial.md#4-make-a-definition-the-test). It writes `mod.semantics` and, by default, the `COMMENT`. `modelcall annotate --schema sales` runs the agent for a whole schema in one command; `--changed` covers only objects that are new or changed since they were described (`mod.semantics_status`).

## Semantic data quality

A conformance check asks whether each value of a column belongs to what the column is defined to hold. The approved definition is the test.

```sql
SELECT mod.define('shop.orders.carrier', 'The shipping carrier that delivers the order.',
                  ARRAY['delivery_method', 'location', 'placeholder', 'other']);   -- or let the check write one
SELECT mod.set_policy('shop.orders.carrier', 'allow');                           -- values leave the database
SELECT mod.check_column('shop.orders.carrier');                                  -- the worker runs it

SELECT * FROM mod.conformance;
--  column_name | rows | conform_pct | violate_pct | unknown_pct | distinct_values | audited_precision | verification
SELECT * FROM mod.violations('shop.orders.carrier');
--  value | rows | category | rationale
SELECT mod.judge_value('shop.orders.carrier', 'Store pickup', 'violates', 'delivery_method');
```

- **Distinct values, not rows.** A million rows with 400 distinct values cost 400 judgments, weighted by row count. Above `max_distinct` the check judges a uniform sample of rows and reports the violation share with a 95% interval.
- **Verdicts** are `conforms`, `violates` with a category from the approved list, or `unsure` (reported on its own, never folded into either side). The model is told to answer `unsure` for values it does not recognise.
- **Categories that fit.** Every list ends with `placeholder` and `other`. If a full check puts none of the values that do not belong into the list's own categories, and at least two into `other`, it writes categories from those values and proposes them for review. The list in use stays until a person approves the new one. Categories are kept only for text columns.
- **Known values never call a model again.** Verdicts are kept in `mod.value_judgments` per definition; a new definition or category list makes them stale and queues a new check.
- **Reference data first.** `reference => 'carrier'` lets values that resolve in a master-data domain conform without a model.
- **Context.** `context => ARRAY['ship_country']` judges the value together with neighbouring columns.
- **Stays current.** `watch => true` judges new distinct values as rows arrive; `mod.conformance_trend` keeps the history.
- **Audited, or marked unverified.** `mod.audit_sample(column, n)` returns a sample stratified by verdict for a person to label with `mod.judge_value`; the labels override the model, become evaluation examples, and give the measured precision shown beside the metric.
- **A gate.** A `quality_rule` of type `conformance` with a threshold fails `mod.check_rules()` below it, and exports as a dbt test.
- **Policy.** Only columns at policy `allow` are read (as the `modelcall_agent` role, so the grants enforce it). Others are skipped and listed. Violations are reported, never repaired.

`mod.check_candidates(schema)` shows which columns a schema-wide check would read and why the others are skipped: identifiers (unique, every value distinct, or named like `id`, `ticker`, `symbol`, `cusip`, `isin`), free text, links, numbers and dates (including those stored as text, such as prices and ranges), columns with more than 2,000 distinct values, and policy. Name a skipped column with `modelcall check --column` or `mod.check_column` to check it anyway.

`mod.cancel_check('schema.table.column')` cancels a column's queued and running checks, and `mod.cancel_checks()` cancels all of them; a running worker stops at its next step, and values it already judged are kept. Ctrl+C on `modelcall check` cancels the checks it started.

## Evaluation

Labelled examples turn "a model wrote this" into "this task is 97% accurate on our data with the cheap model".

```sql
SELECT mod.add_example('ticket_category', input => 'Card was charged twice', expected => '"billing"');
SELECT mod.import_examples('ticket_category', 'qa.labelled_tickets', input => 'body', expected => 'label');
SELECT * FROM mod.evaluate('ticket_category', models => ARRAY['fast', 'smart', 'local']);   -- queues one run each
SELECT model, n, correct, abstained, invalid, accuracy, precision, usd_per_1k, p50_ms FROM mod.eval_summary;
SELECT * FROM mod.eval_failures(12);
```

- Subjects are tasks, master-data domains (`'domain:country'`) and checked columns (`'column:shop.orders.carrier'`). Evaluation goes through the same code path as production, so it is cached, recorded and priced.
- **Corrections feed examples**: `mod.map_value`, reviewed crosswalks, `mod.revise(proposal, changes)`, `mod.correct(task, source, key, value)` (a hand-fixed result of an attached task) and `mod.judge_value`.
- **Examples feed prompts**: a task with `few_shot => n` adds the n most similar examples to each input. About one example in five is held out and never shown; few-shot tasks are evaluated on those.
- **Auto-approval is gated on measurement.** `mod.enable_auto_approval('country', min_precision => 0.95, min_examples => 50)` succeeds only if the domain's current model profile measured that precision on at least that many answered examples, and records the run that justified it. Changing the profile switches auto-approval off and queues a new evaluation.
- **Regression check on change.** For a task with examples, `mod.create_task` adds the new version as a candidate and queues evaluations of both versions; `mod.task_regressions` shows the accuracy change and `mod.promote_task(name)` makes it current.

`modelcall evaluate <db> ticket_category --models fast,smart` does the same from the command line and prints the comparison.

## Review and governance

Everything that would change your schema, master data or pipelines is a proposal: from the agent, a check, the resolver, the matcher, an MCP client or a person (`mod.propose(kind, payload, rationale)`).

```sql
SELECT mod.preview(17);                       -- before, after, the exact SQL, its effect, flags, stale?
SELECT mod.approve(17);  SELECT mod.apply(17);
SELECT mod.reject(18, 'too speculative');
SELECT mod.revise(19, '{"comment": "..."}');  -- edit before approving
SELECT mod.approve_run(1);  SELECT * FROM mod.apply_run(1);
```

- **Proposal kinds**: `comment`, `crosswalk`, `mapping`, `sensitivity` (records a class and sets the policy), `relationship` (an undeclared foreign key with its orphan count, optionally added `NOT VALID`), `quality_rule` (run by `mod.check_rules()`), `task` (create and attach), `transform` (a standardization rule) and `match` (entity resolution).
- **Three ways to review**: `modelcall review` pages through proposals in the terminal with one key per decision (approve, approve and apply, reject, edit; filter with `--run`, `--kind`, `--domain`, `--search`). The engine serves a small web review page at `/review` (set `MODELCALL_REVIEW_DATABASE_URL` to a reviewer login). Or review in a pull request: `modelcall export --format sql --run 12` writes approved proposals as a migration file, and applying the file records them as applied, keeping edits made in review.
- **Safe to apply.** `mod.apply` runs with the reviewer's own privileges, refuses a proposal whose target changed since it was made (`force => true` overrides), and logs every decision in `mod.proposal_events`.
- **Untrusted text is flagged.** Row contents and comments are untrusted input to a model, so previews flag instruction-like text in a proposal (`flags` in `mod.preview`). The threat model is in [threat-model.md](threat-model.md).

## Master data

A **domain** is a governed code set: a table with a unique key column, plus optional label and alias columns (text or text arrays). `mod.resolve(domain, raw, context)` maps a raw value to a key:

1. An approved **crosswalk** for the normalized value in that context, else one for the global context `''`.
2. Otherwise an **exact match** of the normalized value on the key, label or an alias, if it identifies exactly one code. It is recorded as a crosswalk (method `exact`).
3. Otherwise the value is **queued** and `resolve` returns NULL. The worker's resolver asks the model to pick from the domain's codes (the whole set up to 100 codes, else the 20 most similar). The validated answer becomes a `crosswalk` proposal, or a `no_match` when the model declines. The model can also name a code outside the ranked candidates; that is accepted only if the code exists, and the proposal says so.

So known values never call a model, and repeated unknown values are asked about once per context.

```sql
SELECT mod.create_domain(
  name        => 'currency',
  target      => 'ref.currencies',
  key         => 'code',
  label       => 'name',
  aliases     => ARRAY['symbol', 'aliases'],
  description => 'ISO 4217 currencies',
  model       => 'fast',
  auto_accept => false);                       -- true records model answers without review

SELECT mod.resolve('currency', currency_raw, source_system) FROM bronze.orders;

SELECT * FROM mod.unresolved('currency');      -- pending, proposed (with the proposed key), no_match, failed
SELECT mod.preview(42);                        -- raw value, proposed code and label, candidates, current mapping
SELECT mod.approve(42);  SELECT mod.apply(42); -- or mod.reject(42, 'reason'): the value goes back to no_match
SELECT mod.map_value('currency', 'CFA franc', 'XOF', 'crm');  -- decide by hand, or correct a mapping
SELECT mod.unmap_value('currency', 'CFA franc', 'crm');
SELECT mod.retry_unresolved('currency');       -- after adding codes, ask again about no_match and failed values
```

- **Normalization** (`mod.normalize_value`): Unicode NFKC and case folding (ICU when the server has it, so every script folds), dots and apostrophes dropped, other punctuation and whitespace collapsed. Letters in any script and currency symbols are kept. It needs a UTF8 database. Accents are not stripped, because that would need the `unaccent` extension; the model handles them.
- **Context** scopes a mapping: the same raw value can mean different things in different source systems. A mapping in context `''` applies everywhere unless a context-specific one overrides it.
- **Approved mappings are durable.** Changing models never replaces them, and corrections (`map_value`) supersede both mappings and open proposals. `apply` refuses a proposal whose code no longer exists, or that would overwrite a different mapping made in the meantime (`force => true` overrides).
- **Roles:** `mod.resolve` works for any `modelcall_user` (it is `SECURITY DEFINER`, so callers need no access to the code set table). `modelcall_admin` creates domains, and `modelcall_reviewer` approves, applies and maps by hand.

## Entity resolution

```sql
SELECT mod.create_entity_domain('supplier',
         sources      => '{"erp.vendors": {"key": "vendor_id"}, "crm.accounts": {"key": "id", "columns": {"name": "company"}}}',
         match_on     => ARRAY['name', 'tax_id', 'country'],
         identifiers  => ARRAY['tax_id'],                        -- equal: same entity; different: never merged
         survivorship => '{"name": "most_recent", "address": {"prefer": ["erp.vendors"]}}');
SELECT mod.match('supplier');                        -- the worker loads, blocks, decides, proposes
SELECT * FROM mod.match_candidates('supplier');      -- model matches, as proposals of kind 'match'
SELECT mod.approve(91);  SELECT mod.apply(91);
SELECT * FROM mod.golden('supplier');                -- one row per master id, by deterministic survivorship
SELECT mod.undo_merge(5);  SELECT mod.split(42, ARRAY['crm.accounts:17']);
```

Master ids are stable, merges are link changes recorded in `mod.entity_events`, and identifier conflicts refuse a merge. Auto-approval of matches is not offered. Limits: one database, batch matching, on the order of a million records per domain.

## Bronze-to-silver mappings

A mapping says how to populate a target table from source tables. It is a JSON spec that modelcall compiles to SQL itself, so neither the agent nor anyone else hands it SQL to run:

```json
{
  "name": "crm_customers",
  "target": "silver.customers",
  "mode": "load",
  "sources": [
    {"alias": "c", "relation": "bronze.crm_contacts"},
    {"alias": "a", "relation": "bronze.crm_accounts", "join": "left",
     "on": {"op": "=", "args": ["a.id", "c.account_id"]}}
  ],
  "filter": {"op": "is not null", "args": ["c.email"]},
  "columns": {
    "customer_key": {"fn": "concat", "args": [{"value": "crm-"}, "c.id"]},
    "name":         {"fn": "initcap", "args": [{"fn": "btrim", "args": ["c.full_name"]}]},
    "country":      {"resolve": "country", "value": "c.country", "context": {"value": "crm"}},
    "signed_up":    {"fn": "to_date", "args": ["c.signup", {"value": "DD.MM.YYYY"}]},
    "credit_limit": {"cast": "a.limit", "to": "numeric"}
  },
  "key": ["customer_key"],
  "order_by": [{"expr": {"cast": "c.updated_at", "to": "timestamp"}, "desc": true}]
}
```

- **Expressions:** `"alias.column"`, `{"value": ...}`, `{"fn": ..., "args": [...]}` (a whitelist of about 35 string, number and date functions), `{"op": ..., "args": [...]}`, `{"cast": ..., "to": type}`, `{"case": [{"when", "then"}], "else": ...}`, and `{"resolve": domain, "value": ..., "context": ...}`, which maps raw values through master-data crosswalks. Identifiers are validated against the catalog and quoted, and literals are quoted. Nothing else compiles.
- **`key`** is the grain (one target row per key) and needs a primary key or unique constraint. `order_by` decides which source row wins when several map to one key.
- **`mode: "load"`** compiles to `INSERT ... ON CONFLICT (key) DO UPDATE ... WHERE (...) IS DISTINCT FROM (...)`, so a rerun changes only rows whose values changed and never creates duplicates. `mode: "view"` creates or replaces a view instead. Deletes in the source are not propagated.

`mod.check_mapping(spec)` dry-runs a spec with the caller's privileges. It returns counts (source, joined and mapped rows, distinct keys, keys already in the target, rows that would change), issues and a sample of output rows. It writes nothing: the trial run is rolled back, and `resolve` only looks values up.

| Check | Severity |
| --- | --- |
| Values that won't cast, with examples | error |
| NULLs in NOT NULL columns, NULL keys | error |
| Foreign-key values with no matching row, with examples | error |
| The trial run failed (CHECK constraints, triggers, and so on) | error |
| Values not yet mapped in a `resolve` domain, with examples | warning, or error if the column is required |
| Several rows per key: info with `order_by`, warning without | info / warning |
| A join multiplies rows (fan-out) | warning |

```sql
SELECT mod.propose_mapping(spec, 'why');   -- or the agent proposes it (kind 'mapping')
SELECT mod.preview(7);                     -- the check above, plus the exact SQL, and whether it went stale
SELECT mod.approve(7);  SELECT mod.apply(7);   -- saves version n of the mapping and runs it
SELECT mod.run_mapping('crm_customers');       -- rerun after each load: rows changed
SELECT * FROM mod.mapping_status;              -- version, last run, rows, error, drifted
```

**Drift:** each applied mapping records the shape of its sources and target. If a column is added, dropped or retyped, `mod.mapping_status.drifted` becomes true, and `run_mapping` refuses to run until someone checks the mapping and runs it with `force => true`. A mapping that no longer compiles never runs. A proposal whose relations changed before it was applied fails as stale. Applying runs with the reviewer's own privileges, and a failing load leaves nothing half-applied.

The agent gets a `check_mapping` tool and can propose mappings within its scope. It reads only what the data policy allows, so a check over metadata-only sources reports a permission error instead of reading them. Text functions such as `initcap` and `lower` follow the database's locale.

More in a spec:

- **`"delete_missing": true`** deletes target rows the mapping no longer produces; `"delete_scope": {"source": "crm"}` limits that to this source's rows. `check_mapping` reports `would_delete`.
- **`"incremental": {"expr": "c.updated_at"}`** reads only rows above the last run's highest value (kept in `mod.mappings.watermark`; `mod.reset_watermark(name)` starts over).
- **`{"transform": "phone_e164", "value": "c.phone"}`** applies an approved transform.

**Transforms** standardize values that have no code set (phone numbers, dates, units): an expression over `"$value"` in the same whitelist. `mod.check_transform(expression, 'crm.contacts.phone')` runs it on real values and counts failures; a `transform` proposal (from the agent's `check_transform` tool, or `mod.propose`) is applied with the usual review, then used in mappings and with `mod.transform(name, value)`. The model writes the rule once; the rule runs as SQL.

**Large code sets**: `mod.create_domain(..., embedding_model => 'emb', embed_threshold => 1000)` ranks candidates by embedding similarity once a domain has more codes than the threshold, in SQL with pgvector when it is installed and in the engine otherwise. Embeddings are kept in `mod.code_embeddings` and refreshed when a code's label changes.

## Agents, dbt and BI tools

Annotations are useful where people and agents read them, so modelcall puts them where they already look.

- **Comments.** Approved definitions are written as `COMMENT ON`, which `psql`, BI tools, catalogs and most SQL agents read.
- **`mod.semantics`** holds one row per described table or column: definition, synonyms, unit, value format, example values (only where policy allows), sensitivity, conformance categories and the proposal that set it. `COMMENT ON` stays the portable copy. `mod.semantics_status` lists new, changed and dropped objects; `modelcall annotate --changed` covers only those.
- **MCP.** `modelcall mcp` serves the definitions, relationships, rules, conformance, crosswalks and mappings to coding and analytics agents, marked as data, never instructions, with a `propose` tool whose output goes through the same review. See [step 10 of the tutorial](tutorial.md#10-serve-the-annotations-to-your-agents) for the configuration.
- **dbt.** `modelcall export --format dbt` writes `schema.yml` with descriptions and tests from rules and relationships, plus the `modelcall_conformance` generic test; `--sources` writes sources instead of models.
- **SQL and JSON.** `modelcall export --format sql` writes `COMMENT ON` statements; `--format json` writes everything as data.
- **Labels and tags** are ordinary columns and tables, so any dashboard or agent can join them.

## Cost and throughput

| Option | Effect |
| --- | --- |
| `mod.create_task(..., pack => 20)` | Up to 20 short inputs per call; each answer is validated alone and failures are retried singly. The cache key stays per input |
| Prompt caching | The system prompt (instructions, schema, few-shot examples) carries a cache breakpoint on Claude; OpenAI caches by itself. `mod.calls.cache_read_tokens` shows it |
| `mod.attach(..., mode => 'batch')` | Uses the Anthropic Message Batches or OpenAI Batch API: about half price, results within 24 hours, written back through the same path |
| `mod.create_task(..., escalate_to => 'smart')` | Abstentions and invalid outputs are re-run on the stronger profile (`mod.calls.escalated_from` links them) |
| [Model tiers](#model-tiers-and-routing) | Work that names no model runs on the least expensive of three tiers that does it reliably: measured on labelled examples where there are some, judged by the low model where there are none |
| `mod.estimate(task, source)` | Rows, distinct inputs, calls with packing, tokens, `est_usd`, `est_usd_batch`, escalation rate and cost, and which columns leave the database for which provider |

Every call records its cost (`mod.calls.cost_usd`, from `params.pricing`, with `cache_read_per_mtok`, `cache_write_per_mtok` and `batch_discount` optional).

## Model profiles

```sql
INSERT INTO mod.models (name, provider, model, params) VALUES
  ('fast',   'anthropic', 'claude-haiku-5-5',          '{"effort": "low", "max_tokens": 2048}'),
  ('smart',  'anthropic', 'claude-opus-5-5',           '{"effort": "medium"}'),
  ('aws',    'bedrock',   'anthropic.claude-opus-5-5', '{"aws_region": "us-east-1"}'),
  ('gcp',    'vertex',    'claude-opus-5-5',           '{"project_id": "my-project", "region": "global"}'),
  ('azure',  'foundry',   'claude-opus-5-5',           '{"resource": "my-resource", "api_key_env": "FOUNDRY_API_KEY"}'),
  ('local',  'openai',    'llama3.1',                  '{"base_url": "http://ollama:11434/v1", "structured_output": false}');

UPDATE mod.settings SET value = 'fast' WHERE key = 'default_model';
```

| Provider | Models | Credentials (engine side only) |
| --- | --- | --- |
| `anthropic` | Claude, Anthropic API | `ANTHROPIC_API_KEY`, or `params.api_key_env` |
| `bedrock` | Claude on Amazon Bedrock (`pip install "modelcall[bedrock] @ git+https://github.com/tconwell/modelcall"`) | AWS credential chain: task or instance role, profile, keys; `params.aws_region` |
| `vertex` | Claude on Google Cloud Vertex AI (`pip install "modelcall[vertex] @ git+https://github.com/tconwell/modelcall"`) | Application Default Credentials; `params.project_id`, `params.region` |
| `foundry` | Claude on Microsoft Foundry | `params.resource` and `params.api_key_env` |
| `openai` | OpenAI and any Chat Completions-compatible endpoint: Azure OpenAI (v1), Databricks model serving, Gemini's OpenAI endpoint, Mistral, Groq, OpenRouter, vLLM, Ollama | `OPENAI_API_KEY` or `params.api_key_env`; `params.base_url` |

Credentials are never stored in the database: a trigger rejects API keys, tokens and AWS keys in `params`. Every provider supports structured output and tool use (the agent). On OpenAI itself the agent uses the Responses API, since reasoning models refuse tools on Chat Completions; `params.agent_api = "chat_completions"` overrides, and `params.reasoning_effort` is passed through. Changing what a profile sends bumps its version, and the old cache entries stop matching; changing only `pricing`, `max_concurrency` or `prompt_cache` does not.

### Model tiers and routing

Set three profiles as the low, medium and high tiers, and work that names no model is routed: the first time a subject runs, the low model reads its instructions, its output schema and up to three sample inputs, and picks the least expensive tier that will do the job reliably. Every later run of that subject uses the same tier.

```bash
modelcall models --low anthropic:claude-haiku-5-5 --medium anthropic:claude-sonnet-5-5 --high anthropic:claude-opus-5-5
```

```sql
-- the same in SQL, with existing profiles
UPDATE mod.settings SET value = 'fast'  WHERE key = 'model_low';
UPDATE mod.settings SET value = 'smart' WHERE key = 'model_medium';
UPDATE mod.settings SET value = 'best'  WHERE key = 'model_high';

SELECT kind, subject, tier, reason, decided_by FROM mod.routes;
```

| Subject | Routed once for |
| --- | --- |
| A task (`mod.create_task`, `mod.attach`, `modelcall classify`) | the task; new versions keep its tier |
| A checked column | judging its values (`column:schema.table.column`) |
| Writing check definitions and categories | all columns together (`spec:check_definition`, `spec:check_categories`) |
| A domain | resolving raw values to its codes (`domain:name`) |
| An entity domain | deciding matches (`entity:name`) |
| An inline call (`mod.classify`, `mod.extract`, ...) | each distinct set of instructions and output schema (`spec:` and a hash) |

What decides:

- A model named on the call, the task, the check or the domain always wins and is never routed.
- With all three tiers set, everything else is routed. With any tier empty, routing is off and `default_model` is used as before.
- `mod.routes` stores the tier, not the profile, so pointing `model_high` at a new model moves every subject routed to high.
- `mod.set_route('ticket_type', 'high')` sets a tier by hand. `mod.set_route('ticket_type', NULL)` clears it, and the low model decides again on the next run.
- If the low model fails or gives an invalid answer, that run uses the medium tier and nothing is recorded, so the next run asks again.
- The router's calls are in `mod.calls` like any other (`caller = 'router'`, `source = 'route:<kind>:<subject>'`), with their cost. The sample inputs it reads go to the low model's provider.
- Agent runs are not routed: without a model they use `default_model`, or the medium tier when that is empty.

**Measured routing.** The low model's choice is a guess from the instructions. When a task, checked column or domain has labelled examples, modelcall measures instead: it evaluates the subject on all three tiers and routes it to the least expensive tier whose accuracy is within `route_tolerance` (default 0.02) of the best, or one example behind it if that is more, so a single miss on a small set never moves work to a dearer tier. The engine starts a measurement the first time it routes a subject with at least `route_min_examples` (default 30) examples, and the low model's guess holds until the evaluations finish. Start one yourself after labelling more examples, changing a tier or changing a task:

```bash
modelcall evaluate ticket_type --route
```

```sql
SELECT mod.measure_route('ticket_type');           -- or 'column:shop.orders.carrier', 'domain:country'
SELECT kind, subject, tier, accuracy, state, note FROM mod.route_measurements ORDER BY id DESC;
```

The route then reads `decided_by = 'evaluation'`, and its reason gives the accuracy of each tier. A measurement runs on the same examples as `mod.evaluate` (held-out ones for few-shot tasks), and tiers that share a profile share one run. It never replaces a tier set by hand; it records what it found and says it kept yours. Set `route_min_examples` to 0 to turn automatic measuring off.

Evaluations, `mod.estimate`, budgets and auto-approval see the same model the engine will use. Until a subject is routed they assume the medium tier (`mod.estimate` says so in `basis`), so run it once or set its tier before evaluating it. A `max_usd` budget on a routed task needs `params.pricing` on all three tiers. An auto-approval rule stops applying if a new route moves its domain to another model, until it is evaluated again.

## Running in production

### Install and run

Requirements: PostgreSQL 15 or later, a UTF8 database, and Python 3.12 or later for the engine. **On managed Postgres (RDS, Cloud SQL, Azure), follow [install-managed.md](install-managed.md)**: no extensions or superuser needed.

```bash
pip install git+https://github.com/tconwell/modelcall   # Claude on AWS or Google Cloud: "modelcall[bedrock,vertex] @ git+https://..."
export MODELCALL_DATABASE_URL=postgresql://...    # a role that can create schemas and roles
modelcall doctor                                  # version, encoding, privileges, LISTEN/NOTIFY, pending migrations
modelcall migrate                                 # creates or upgrades the mod schema (or: modelcall sql | psql)

export MODELCALL_DATABASE_URL=postgresql://modelcall_engine_login:...@...   # at runtime, a member of modelcall_engine
export MODELCALL_API_KEY=<random secret>
modelcall serve --worker                          # the engine on 127.0.0.1:8420, plus the worker
modelcall worker                                  # or run workers separately, as many as you like

modelcall install-bridge --engine-url http://127.0.0.1:8420   # optional: sync functions, needs plpython3u
modelcall install-bridge --engine-url ... --kind http         # or with the http extension (e.g. Supabase)
```

There is no `pg_net` bridge: pg_net sends a request only after the calling transaction commits, so a synchronous function cannot wait for its answer. On platforms with neither `plpython3u` nor `http`, use attached tasks and the one-shot commands.

To install modelcall as an extension instead (pg_tle on Amazon RDS and Aurora, database.dev, PGXN): `modelcall package --out dist/` writes `modelcall.control`, `modelcall--<version>.sql` and a `pg_tle` installer. Pick one install method per database.

Roles: callers get `modelcall_user`. Whoever manages models, tasks, domains, policy and agent runs gets `modelcall_admin`. Whoever approves and applies proposals gets `modelcall_reviewer`. Check the bridge from SQL with `SELECT mod.test_connection();`.

With Docker (local development, includes Postgres with plpython3u):

```bash
cp .env.example .env    # set MODELCALL_API_KEY, POSTGRES_PASSWORD and a provider key
docker compose up --build -d
docker compose exec engine modelcall install-bridge --engine-url http://engine:8420
docker compose exec postgres psql -U postgres -d modelcall -f /demo_db/load.sql
```

Models on the command line are `provider:model` (`anthropic:claude-opus-5-5`, `openai:gpt-5-mini`, `ollama:llama3.2`, `bedrock:...`) or a profile name; the first one used becomes the default. With an `ANTHROPIC_API_KEY` and no default, `claude-opus-5-5` is used.

Every command and its options are in the [reference](reference.md#command-line).

### Managed PostgreSQL

modelcall needs no extensions and no superuser, so it installs on Amazon RDS and Aurora, Google Cloud SQL and Azure Database for PostgreSQL. Install as the service's admin user (RDS: the master user; Cloud SQL: `postgres`; Azure: the server admin), then run the engine next to the database as an ordinary container. Without `plpython3u` or `http`, the synchronous functions are unavailable and everything else works: checks, tasks, the agent, evaluation, master data and mappings. The step-by-step guide is [install-managed.md](install-managed.md).

> **Verification status.** The managed install has run end to end on a PostgreSQL 18 cluster with only `CREATEROLE` and database ownership, as managed services grant. It has not yet been run on an actual RDS, Cloud SQL or Azure instance.

### Things to know

- **Connection poolers.** Workers wait on `LISTEN/NOTIFY`, which doesn't work through transaction pooling. Give the engine a direct or session-mode connection (Supabase port 5432, Neon's non-pooled host, RDS Proxy). Without notifications, workers poll every `MODELCALL_WORKER_POLL_SECONDS`.
- **Who owns what.** `mod.resolve`, `mod.lookup` and the agent's `profile` tool run as the installing role. `mod.attach`, `mod.set_policy` and `mod.create_domain` grant access on your tables, so run them as the tables' owner. `mod.apply` and `mod.run_mapping` write as the reviewer.
- **TLS.** Use `sslmode=require` or `verify-full` in `MODELCALL_DATABASE_URL`.
- **Upgrades.** Run `modelcall migrate` again with the installing role.

### Observability

```sql
SELECT * FROM mod.usage ORDER BY day DESC;              -- calls, failures, cache hits, tokens per model/task/day
SELECT * FROM mod.job_status;                           -- attached tasks: progress, spend, last error
SELECT * FROM mod.work WHERE state = 'failed';          -- per-row failures, with error_code and error
SELECT * FROM mod.agent_status ORDER BY id DESC;        -- agent runs: state, spend, proposals
SELECT * FROM mod.unresolved();                         -- values waiting for a mapping
SELECT * FROM mod.mapping_status;                       -- mappings: version, last run, drift
SELECT * FROM mod.calls WHERE status <> 'ok' ORDER BY id DESC LIMIT 20;
SELECT mod.purge_calls('90 days');                      -- drops old monthly partitions, keeps calls results point at
```

Raw inputs are not stored (only a hash) unless `mod.settings.store_inputs` is `true`. `mod.calls` is partitioned by month; the worker creates the coming months' partitions. `mod.usage` includes agent spend (task `(agent)`).

Costs come from `params.pricing` on the model profile. A call on a profile without prices has no cost, and every total that includes one (`mod.job_status`, `mod.agent_status`, `mod.usage`) shows the cost as unknown (`NULL`) rather than $0. The command line prints `unknown`.

The engine serves `/metrics` in Prometheus format (with the API key as a bearer token): queue depth and lag per attachment, calls, cache hits and spend over 24 hours, cumulative attachment and agent spend, unresolved values and provider batches.
