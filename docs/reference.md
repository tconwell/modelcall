# Reference

Every public SQL function, view, command, setting and role. For how the pieces fit together, see the [guide](guide.md); for a first run, the [tutorial](tutorial.md).

- [SQL functions](#sql-functions)
- [Views and tables](#views-and-tables)
- [Command line](#command-line)
- [Settings](#settings)
- [Roles and policy](#roles-and-policy)
- [Kinds, outcomes and verdicts](#kinds-outcomes-and-verdicts)

## SQL functions

Every public function in the `mod` schema, with its parameters in order. Pass them by name with `=>`; most have defaults.

### AI functions

Synchronous calls from SQL. They need the sync bridge and count against mod.max_sync_calls.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.classify(content, labels, instructions, allow_abstain, model, use_cache, on_error)` | `text` | One of the labels, or NULL if the model abstained. |
| `mod.filter(content, condition, model, use_cache, on_error)` | `boolean` | true or false: does the content meet the condition? |
| `mod.extract(content, target, instructions, model, use_cache, on_error)` | `anyelement` | A value of the target's type: a table row type (its column types, enums and comments define the schema), a scalar or an array. Call it in FROM with LATERAL. |
| `mod.extract_json(content, schema, instructions, model, use_cache, on_error)` | `jsonb` | jsonb that matches a JSON Schema. |
| `mod.generate(prompt, instructions, model, use_cache, on_error)` | `text` | Free text. |
| `mod.run(task, input, model, use_cache, on_error)` | `jsonb` | The jsonb output of a named task. |
| `mod.schema_of(typ)` | `jsonb` | The JSON Schema of a type. |
| `mod.enum_of(VARIADIC labels)` | `jsonb` | A JSON Schema that allows only the given labels. |
| `mod.test_connection()` | `jsonb` | Checks the bridge from SQL. |

### Tasks over tables

Named tasks that a worker runs over a table's rows and keeps current.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.create_task(name, instructions, output, model, allow_abstain, description, few_shot, pack, escalate_to, promote)` | `integer` | Creates a task or a new version of it. With examples, a new version is a candidate until promoted. |
| `mod.promote_task(name, version, force)` | `integer` | Makes a task version current. |
| `mod.attach(task, source, input, output, watch, budget, mode, reprocess_on_change)` | `bigint` | Binds a task to a table: queues every row, and with watch, new and changed rows. Writes to a column or a side table. |
| `mod.estimate(task, source, input, mode)` | `rows` | Dry run: rows, distinct inputs, calls, tokens, cost online and in batch mode, and the columns that leave the database. |
| `mod.backfill(task, source, reprocess)` | `bigint` | Queues rows without a current result; reprocess queues every row. |
| `mod.set_watch(task, source, watch)` | `boolean` | Turns watching on or off for an attachment; true when it changed. Turning it on also queues rows added or changed meanwhile. |
| `mod.pause(task, source)` | `void` | Stops processing an attachment. |
| `mod.resume(task, source, budget)` | `void` | Restarts it, optionally with a higher budget. |
| `mod.correct(task, source, key, value, note)` | `void` | Fixes one result by hand and records it as an example. |
| `mod.detach(task, source)` | `void` | Removes the triggers and the queue. Results already written stay. |

### Definitions and the agent

What your data means, and the agent that proposes it.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.define(object, definition, categories, unit, value_format, synonyms, set_comment)` | `integer` | Sets a table or column definition by hand, with violation categories, unit, format and synonyms. |
| `mod.set_policy(object, level)` | `void` | allow, metadata or deny for a schema, table or column; grants the agent role exactly what is allowed. |
| `mod.policy_level(schema_name, table_name, column_name)` | `text` | The effective policy of a schema, table or column. |
| `mod.agent(goal, scope, model, max_steps, budget)` | `bigint` | Queues an agent run with a goal and a scope. Its only output is proposals. |
| `mod.agent_cancel(run_id)` | `text` | Stops a run. |
| `mod.agent_trace(run_id)` | `rows` | Every model turn and tool call of a run. |
| `mod.instruction_flags(content)` | `text[]` | Instruction-like phrases found in a text (shown in previews). |

### Proposals and review

Every change to your schema, master data or pipelines goes through these.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.propose(kind, payload, rationale, evidence)` | `bigint` | Submits a proposal of any kind with a rationale. |
| `mod.preview(proposal_id)` | `jsonb` | Before, after, the SQL that would run, its effect, flags, and whether it went stale. |
| `mod.approve(proposal_id, note)` | `void` | Approves one proposal. |
| `mod.approve_run(run_id, note)` | `integer` | Approves every open proposal of an agent run. |
| `mod.reject(proposal_id, reason)` | `void` | Rejects a proposal with a reason. |
| `mod.revise(proposal_id, changes, note)` | `bigint` | Edits a proposal before approving it; the edit becomes an example. |
| `mod.apply(proposal_id, force)` | `text` | Applies an approved proposal with the caller's own privileges. |
| `mod.apply_run(run_id)` | `rows` | Applies every approved proposal of a run. |
| `mod.mark_applied(proposal_id, note)` | `text` | Records that a migration file of approved proposals was applied, keeping edits made in review. |

### Semantic data quality

Does each column hold what it is defined to hold?

| Function | Returns | Does |
| --- | --- | --- |
| `mod.check_column(column_name, reference, context, watch, model, max_distinct, sample_rows)` | `bigint` | Queues a conformance check of one column, with an optional reference domain, context columns, watch, model and sampling. |
| `mod.check_schema(schema_name, model, watch)` | `rows` | Queues checks of every candidate column of a schema. |
| `mod.check_candidates(schema_name)` | `rows` | Which columns a schema check would read, and why the others are skipped. |
| `mod.violations(column_name)` | `rows` | The values that don't belong, with rows, category and rationale. |
| `mod.judge_value(column_name, value, verdict, category, context)` | `void` | A person's verdict on a value; it overrides the model and becomes an example. |
| `mod.audit_sample(column_name, n)` | `rows` | A sample stratified by verdict for a person to label. |
| `mod.cancel_check(column_name)` | `integer` | Cancels a column's queued and running checks. |
| `mod.cancel_checks()` | `integer` | Cancels every check. |
| `mod.check_rules(schema_name)` | `rows` | Runs the approved quality rules, including conformance thresholds. |

### Evaluation

Measure accuracy and cost per model on labelled examples.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.add_example(subject, input, expected, held_out, note)` | `bigint` | Adds a labelled example to a task, domain or checked column. |
| `mod.import_examples(subject, relation, input, expected, held_out)` | `bigint` | Imports labelled examples from a table. |
| `mod.evaluate(subject, models, version, split)` | `rows` | Queues one evaluation run per model. |
| `mod.eval_failures(run_id)` | `rows` | The examples a run got wrong. |
| `mod.enable_auto_approval(domain, min_precision, min_examples, eval_run)` | `bigint` | Lets a domain's model answers apply without review, only if the measured precision is high enough. |
| `mod.disable_auto_approval(domain, reason)` | `void` | Switches auto-approval off. |

### Master data

Governed code sets, crosswalks and value resolution.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.create_domain(name, target, key, label, aliases, description, model, auto_accept, embedding_model, embed_threshold)` | `void` | Registers a code-set table as a domain, with label and alias columns, a model and optional embeddings. |
| `mod.resolve(domain, raw, context)` | `text` | Maps a raw value to a code: approved crosswalk, exact match, or NULL while the value waits for the worker. |
| `mod.lookup(domain, raw, context)` | `text` | resolve without queueing anything, for previews. |
| `mod.unresolved(domain)` | `rows` | Values waiting, proposed, without a match or failed. |
| `mod.map_value(domain, raw, key, context)` | `text` | Maps a value by hand, or corrects a mapping. |
| `mod.unmap_value(domain, raw, context)` | `boolean` | Removes a mapping. |
| `mod.retry_unresolved(domain, include_no_match)` | `integer` | Asks again about values without a match, after codes were added. |
| `mod.normalize_value(raw)` | `text` | The normalization resolve uses: NFKC, case folding, punctuation and whitespace. |

### Mappings and transforms

Bronze-to-silver loads compiled from a spec, and standardization rules.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.check_mapping(spec, try_insert)` | `jsonb` | Dry-runs a mapping spec: counts, issues and a sample, writing nothing. |
| `mod.propose_mapping(spec, rationale)` | `bigint` | Submits a mapping spec for review. |
| `mod.run_mapping(name, force)` | `bigint` | Runs an applied mapping; refuses after drift unless forced. |
| `mod.reset_watermark(name)` | `void` | Makes an incremental mapping read everything again. |
| `mod.check_transform(expression, column_name, output_type, sample)` | `jsonb` | Runs a transform expression on a column's real values and counts failures. |
| `mod.transform(name, value)` | `text` | Applies an approved transform to a value. |

### Entity resolution

One master record per real-world entity across sources.

| Function | Returns | Does |
| --- | --- | --- |
| `mod.create_entity_domain(name, sources, match_on, identifiers, survivorship, model)` | `void` | Declares the sources, match fields, identifiers and survivorship rules. |
| `mod.match(domain)` | `bigint` | Queues a matching run. |
| `mod.match_candidates(domain, status)` | `rows` | Model-proposed matches, as proposals of kind match. |
| `mod.golden(domain)` | `rows` | One row per master id, by deterministic survivorship. |
| `mod.entity_members(entity_id)` | `rows` | The records linked to a master id. |
| `mod.merge_records(domain, a, b, force)` | `bigint` | Merges two records' entities by hand. |
| `mod.undo_merge(event_id)` | `bigint` | Reverses a merge. |
| `mod.split(entity_id, records)` | `bigint` | Moves records out of an entity into a new one. |

### Operations

| Function | Returns | Does |
| --- | --- | --- |
| `mod.metrics()` | `rows` | The values the engine serves at /metrics. |
| `mod.purge_calls(older_than)` | `bigint` | Drops old monthly partitions of the ledger, keeping calls that results point at. |
| `mod.maintain_calls()` | `integer` | Creates the coming months' ledger partitions (the worker does this hourly). |
| `mod.measure_route(subject)` | `bigint` | Evaluates a task, `column:` or `domain:` subject on the three tiers; when the runs finish, routes it to the least expensive tier within `route_tolerance` (at least one example) of the best. Returns the measurement. |
| `mod.set_route(subject, tier, reason)` | `text` | Sets the model tier of a task, `column:`, `domain:`, `entity:` or `spec:` subject by hand; with `tier => NULL`, clears it so the low model decides again on the next run. |

## Views and tables

| Name | Holds |
| --- | --- |
| `mod.semantics` | One row per described table or column: definition, synonyms, unit, value format, examples, sensitivity, violation categories and the proposal that set it. |
| `mod.semantics_status` | Objects that are new, changed or dropped since they were described. |
| `mod.conformance` | Per checked column: rows, conform, violate and unknown shares, distinct values, audited precision, verification. |
| `mod.conformance_trend` | Conformance over time. |
| `mod.value_judgments` | Every judged value, per definition: verdict, category, rationale, method. |
| `mod.proposals`, `mod.proposal_events` | Proposals with target, payload, rationale and status; every decision on them. |
| `mod.job_status` | Per attachment: state, pending, done, failed, abstained, calls, cache hits, tokens, cost, last error, pause reason. Cost is `NULL` (unknown) when a call was made on a profile without prices, here and in `mod.agent_status` and `mod.usage`. |
| `mod.work` | The row-level queue of attached tasks, with failures. |
| `mod.agent_status`, `mod.agent_steps` | Agent runs and their steps. |
| `mod.calls` | The ledger: every call's model, task version, outcome, tokens, latency, cost and result. Partitioned by month. |
| `mod.usage` | Calls, failures, cache hits, tokens and cost per day, model and task. |
| `mod.routes` | The model tier chosen for each subject that names no model, with the reason and who decided: `router` (the low model), `evaluation` (measured) or a person. |
| `mod.route_measurements` | Each measurement of a subject on the three tiers: the evaluation runs, the accuracy of each tier, and the tier it chose. |
| `mod.eval_summary`, `mod.task_evaluations`, `mod.task_regressions` | Evaluation results per run and model; accuracy change between task versions. |
| `mod.examples` | Labelled examples, with held-out flags. |
| `mod.models`, `mod.settings` | Model profiles; global settings. |
| `mod.tasks`, `mod.task_versions`, `mod.attachments` | Named tasks, their versions, and where they're attached. |
| `mod.domains`, `mod.crosswalks` | Master-data domains and their approved mappings. |
| `mod.mappings`, `mod.mapping_status` | Applied mappings; their version, last run and drift. |
| `mod.rules`, `mod.relationships`, `mod.transforms` | Approved quality rules, relationships and transforms. |
| `mod.entity_status`, `mod.entity_events` | Entity domains; every merge, split and undo. |
| `mod.policies` | Data policy settings per schema, table and column. |

## Command line

Commands take the database as an optional first argument, or read `MODELCALL_DATABASE_URL`. `--model` takes a profile name or `provider:model`; without it, work runs on the tier the low model picks when the [tiers](guide.md#model-tiers-and-routing) are set, else on `default_model`.

| Command | Does | Options |
| --- | --- | --- |
| `modelcall check` | Semantic data quality report; installs if needed and asks before sharing values. | `--schema`, `--table`, `--column`, `--reference`, `--allow-values`, `--yes`, `--top`, `--fail-under`, `--model` |
| `modelcall annotate` | The agent proposes definitions for a schema. | `--schema`, `--changed`, `--max-steps`, `--export sql\|dbt\|json`, `--out`, `--model` |
| `modelcall classify` | Labels every row into a column or side table. Run again with `--watch` to start watching a column it already fills. | `--table`, `--input`, `--labels`, `--output`, `--task`, `--instructions`, `--pack`, `--watch`, `--batch`, `--model` |
| `modelcall evaluate SUBJECT` | Accuracy, precision, cost and latency per model; with `--route`, on the three tiers, and routes the subject by the result. | `--models`, `--route` |
| `modelcall models` | Sets the default model and the low, medium and high tiers; shows profiles, tiers and recent routes. | `--low`, `--medium`, `--high`, `--default`, `--no-tiers` |
| `modelcall run` | Installs if needed, runs SQL, processes every queue to completion, exits. Lists rows that failed or will retry, with the last error, and then exits with 2. | `--sql` (repeatable), `--model` |
| `modelcall review` | Pages through proposals in the terminal. | `--run`, `--kind`, `--status`, `--domain`, `--search` |
| `modelcall export` | Definitions, rules and proposals as SQL, dbt or JSON. | `--format sql\|dbt\|json`, `--schema`, `--run`, `--approved`, `--sources`, `--out` |
| `modelcall mcp` | MCP server (stdio) for coding and analytics agents. |  |
| `modelcall serve` | The engine's HTTP API. | `--worker` also processes every queue |
| `modelcall worker` | Processes every queue until stopped. | `--once` |
| `modelcall migrate` | Creates or upgrades the `mod` schema. |  |
| `modelcall doctor` | Checks a database before or after installing. |  |
| `modelcall sql` | Prints the install SQL. | `--bridge`, `--tle VERSION` |
| `modelcall package` | Writes an extension package and a `pg_tle` installer. | `--out`, `--version` |
| `modelcall install-bridge` | Installs the sync bridge. | `--engine-url`, `--kind plpython3u\|http` |

## Settings

### In the database: `mod.settings`

| Key | Default | Meaning |
| --- | --- | --- |
| `default_model` | empty | The profile used when a call names none and the three tiers are not all set; with them set, only agent runs that name no model use it. |
| `model_low` | empty | The low tier: a small, inexpensive profile. It also decides which tier work that names no model needs. |
| `model_medium` | empty | The medium tier: a capable general profile. Used until a subject is routed, when routing fails, and by agent runs when `default_model` is empty. |
| `model_high` | empty | The high tier: the strongest profile. |
| `route_min_examples` | `30` | Labelled examples a task, checked column or domain needs before routing measures the tiers on them; `0` turns automatic measuring off. |
| `route_tolerance` | `0.02` | Measured routing picks the least expensive tier whose accuracy is at most this far below the best tier's, or one example below if that is more. |
| `max_sync_calls` | `100` | Synchronous AI calls allowed per transaction; `SET mod.max_sync_calls` overrides it per session. |
| `store_inputs` | `false` | Store raw inputs in `mod.calls`, not only their hash. |

### For the engine and worker: environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `MODELCALL_DATABASE_URL` | required | The database. At runtime, a login that is a member of `modelcall_engine`. |
| `MODELCALL_API_KEY` |  | Key callers and the SQL bridge present to the engine; at least 16 characters. Required to serve, not for one-shot commands. |
| `MODELCALL_HOST`, `MODELCALL_PORT` | `127.0.0.1`, `8420` | Where the engine listens. |
| `MODELCALL_REQUEST_TIMEOUT` | `120` | Seconds per provider request. |
| `MODELCALL_MAX_RETRIES` | `2` | Retries after the first attempt. |
| `MODELCALL_DEFAULT_CONCURRENCY` | `8` | Concurrent requests per model profile. |
| `MODELCALL_MAX_INPUTS` | `1000` | Most inputs in one request to the engine's API. |
| `MODELCALL_WORKER_BATCH_SIZE` | `50` | Work items a worker claims per round. |
| `MODELCALL_WORKER_LEASE_SECONDS` | `300` | Lease on claimed items; heartbeats renew it. |
| `MODELCALL_WORKER_POLL_SECONDS` | `5` | Longest wait between rounds without a notification. |
| `MODELCALL_WORKER_RETRY_BASE_SECONDS` | `10` | First retry delay; doubles per attempt. |
| `MODELCALL_WORKER_MAX_ATTEMPTS` | `5` | Attempts per item before it fails. |
| `MODELCALL_WORKER_BATCH_POLL_SECONDS` | `60` | How often provider batches are polled. |
| `MODELCALL_REVIEW_DATABASE_URL` |  | Login (member of `modelcall_reviewer`) that the web review page acts through. |

Provider credentials are read from their usual variables (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, the AWS and Google credential chains) or the variable a profile names in `params.api_key_env`. The engine also reads a `.env` file in its working directory.

## Roles and policy

| Role | Can |
| --- | --- |
| `modelcall_user` | Call AI functions, resolve values, check mappings, read results, runs and proposals, and propose. |
| `modelcall_admin` | Manage models, tasks, attachments, domains, checks, evaluations, agent runs and policy. Includes `modelcall_reviewer`. |
| `modelcall_reviewer` | Approve, reject, revise and apply proposals; map values and judge values by hand. |
| `modelcall_engine` | What the engine and workers connect as (through a login that is a member). |
| `modelcall_agent` | What the agent's tools and checks read as: only what the data policy grants. |

| Policy | The agent and checks see |
| --- | --- |
| `allow` | Everything, including values: samples, queries, most common values and ranges. |
| `metadata` (default) | Names, types, constraints, comments, row counts, null and distinct fractions, and orphan counts of a candidate relationship. No values. |
| `deny` | Nothing: the object doesn't exist for them. |

`mod.set_policy(object, level)` takes a schema, table or column; the most specific setting wins, and `deny` on a schema or table hides everything in it. It grants `modelcall_agent` exactly the allowed tables and columns, so even the agent's own SQL can't read anything else. Rerun it after adding tables to an allowed schema.

## Kinds, outcomes and verdicts

| Proposal kind | Applying it |
| --- | --- |
| `comment` | Sets a table or column definition: `mod.semantics` and `COMMENT ON`. |
| `relationship` | Records an undeclared foreign key with its orphan count, optionally adding it `NOT VALID`. |
| `quality_rule` | Adds a rule that `mod.check_rules()` runs. |
| `sensitivity` | Records a sensitivity class and sets the policy. |
| `crosswalk` | Maps a raw value to a code in a master-data domain. |
| `mapping` | Saves a mapping version and runs it. |
| `transform` | Adds a standardization rule. |
| `task` | Creates a task and attaches it. |
| `match` | Merges two records' entities. |

| Call outcome | Meaning |
| --- | --- |
| `ok` | A valid answer. |
| `abstain` | The model said the input doesn't contain the answer. |
| `invalid` | The answer failed validation, after one repair attempt. Never returned as a success. |
| `refused` | The model refused. |
| `error` | The provider failed. |

| Check verdict | Meaning |
| --- | --- |
| `conforms` | The value is what the column is defined to hold. |
| `violates` | It isn't, with a category from the definition. |
| `unsure` | The model doesn't recognise it. Reported separately, never counted as either. |
