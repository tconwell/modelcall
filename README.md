# modelcall

**AI functions for PostgreSQL. Your database, your model.**

modelcall lets you classify text, extract structured fields, check data quality and reconcile entities with SQL, using the model you choose: Claude, GPT, Gemini or a local model through Ollama or vLLM. Every answer is typed and validated, every call is recorded in the database, and anything that would change your schema or master data is a proposal that a person reviews first.

```sql
SELECT mod.classify(body, ARRAY['billing', 'bug', 'feature']) FROM support.tickets LIMIT 20;
```

Snowflake ([Cortex AISQL](https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql)), Databricks ([AI Functions](https://docs.databricks.com/aws/en/large-language-models/ai-functions)) and BigQuery ([generative AI functions](https://docs.cloud.google.com/bigquery/docs/generative-ai-overview)) offer the same kind of functions inside their platforms. modelcall brings them to the PostgreSQL you already run, adds the work around the calls (estimates, budgets, evaluation, review), and extends them to enrichment, data quality and master data. See [how it compares](https://github.com/tconwell/modelcall/blob/main/docs/comparison.md).

- **Any PostgreSQL, 15 to 18.** Self-hosted or managed: it needs no superuser, and the `mod` schema and the worker need no database extensions. Inline calls such as `SELECT mod.classify(...)` additionally need a sync bridge using `plpython3u` or `http`.
- **Any model.** Anthropic, Amazon Bedrock, Google Vertex AI, Microsoft Foundry, OpenAI, and any OpenAI-compatible endpoint, including local models. Different tasks can use different model profiles.
- **Work you can manage.** Estimate a job before it runs, cap it with a budget, measure accuracy on labelled examples, and query the ledger of every call for cost and latency.

## Features

| | What you get |
| --- | --- |
| **AI functions in SQL** | `mod.classify`, `mod.filter`, `mod.extract` (into a table's row type), `mod.extract_json`, `mod.generate` and named tasks with `mod.run`, callable from any query. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#ai-functions-in-sql) |
| **Enrichment that stays current** | Attach a task to a table and a worker fills a column (or a side table) for every row, then keeps it current as rows are inserted or changed. Only changed inputs cost a call. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#tasks-over-tables) |
| **Definitions** | An agent reads the catalog and, where you allow it, the data, and proposes a business definition for every table and column. Approved definitions become `COMMENT`s, dbt docs and context for your agents. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#definitions-and-the-agent) |
| **Semantic data quality** | Checks whether each column holds what its definition says, judging distinct values instead of rows, and reports what the other values are. A `carrier` column where a fifth of the rows say "Store pickup" or "TBD" passes every not-null and format test, but not this one. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#semantic-data-quality) |
| **Master data** | Maps raw values to your code sets through approved crosswalks. Known values never call a model; each unknown value is asked about once, and the answer is a proposal. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#master-data) |
| **Entity resolution** | One master record per real-world entity across sources, with reviewed matches, golden records by survivorship rules, and undo. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#entity-resolution) |
| **Bronze-to-silver mappings** | A JSON spec, never model-written SQL, compiled to an idempotent upsert, previewed against the real data, reviewed, and rerun on every load. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#bronze-to-silver-mappings) |
| **Evaluation** | Accuracy, precision, cost and latency per model on your labelled examples. Corrections become examples, and auto-approval is allowed only on measured precision. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#evaluation) |
| **Review and governance** | Proposals reviewed in the terminal, on a web page or as a migration file in a pull request, and a data policy that decides which columns a model may see. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#review-and-governance) |
| **For agents and tools** | `modelcall mcp` serves definitions, quality results and mappings to coding and analytics agents; `modelcall export` writes dbt `schema.yml`, SQL or JSON. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#agents-dbt-and-bi-tools) |
| **Cost control** | Model routing, where a small model picks the least expensive tier each task needs; short inputs packed many to a call, prompt caching, provider batch APIs at about half price, cascades from a cheap model to a stronger one, and a cache that serves repeated calls for free. [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#cost-and-throughput) |

## How it works

- **The `mod` schema** holds model profiles, named tasks, definitions, proposals, checks and the ledger of every call, as tables, views and functions.
- **The engine** (`modelcall serve`) is a small Python service. It holds provider credentials, calls the model, validates every answer against a JSON Schema, and records the call in `mod.calls`.
- **The worker** (`modelcall worker`, or `modelcall serve --worker`) processes the queues: attached tasks, values waiting for a mapping, agent runs, evaluations, checks and matching. Run as many as you like; they coordinate through the database.
- **One-shot commands** (`modelcall check`, `annotate`, `classify`, `run`) install the schema if needed, do the work in one process and exit. Nothing to deploy.
- **The sync bridge** (optional, `plpython3u` or the `http` extension) lets SQL functions such as `mod.classify` call the engine directly. Without it, use attached tasks and the one-shot commands.

What it guarantees:

- **Typed, validated outputs.** Every call has an output schema. Answers are validated locally, with one repair attempt, and an invalid answer is never returned as a success.
- **Explicit outcomes.** Every call ends `ok`, `abstain` (the input doesn't contain the answer), `invalid`, `refused` or `error`.
- **A ledger that is also the cache.** `mod.calls` records model, task version, outcome, tokens, latency and cost on its own connection, so the record survives a rollback. A repeated identical call is served from it.
- **No secrets in the database.** A model profile names an environment variable, and a trigger rejects keys in its settings.
- **People decide.** The agent can only read. Anything that would change your schema, master data or pipelines is a proposal, applied by plain SQL with the reviewer's own privileges.

## Install

Requirements: PostgreSQL 15 or later, a UTF8 database, and Python 3.12 or later where the engine runs. The installing role must be able to create schemas and roles; on managed services that's the admin user (see [installing on managed PostgreSQL](https://github.com/tconwell/modelcall/blob/main/docs/install-managed.md)).

```bash
pip install modelcall
export MODELCALL_DATABASE_URL=postgresql://admin@localhost/app
modelcall doctor      # checks version, encoding, privileges and notifications
modelcall migrate     # creates or upgrades the mod schema
```

`modelcall migrate` creates the schema `mod` and five `NOLOGIN` roles: `modelcall_user` (call functions, read results), `modelcall_admin` (models, tasks, policy, agent runs), `modelcall_reviewer` (approve and apply proposals), `modelcall_engine` (what the engine connects as) and `modelcall_agent` (what the agent reads as). Can't run Python next to the database? `modelcall sql > install.sql` prints the same SQL for any client.

For Claude on Amazon Bedrock or Google Vertex AI, install the extras: `pip install "modelcall[bedrock,vertex]"`.

To keep tasks and checks current, run the engine with its worker as a login that is a member of `modelcall_engine`:

```bash
psql -c "CREATE ROLE modelcall_engine_login LOGIN PASSWORD '...' IN ROLE modelcall_engine"
export MODELCALL_DATABASE_URL=postgresql://modelcall_engine_login:...@localhost/app
export MODELCALL_API_KEY=$(openssl rand -hex 24)   # protects the engine's HTTP API
modelcall serve --worker                           # the engine on 127.0.0.1:8420, plus a worker
```

Optional: `modelcall install-bridge --engine-url http://127.0.0.1:8420` installs the sync bridge where `plpython3u` is available (add `--kind http` for the `http` extension, as on Supabase). Check it with `SELECT mod.test_connection();`.

With Docker, for local development (Postgres with `plpython3u`, the engine, and Ollama with `--profile local`):

```bash
git clone https://github.com/tconwell/modelcall && cd modelcall
cp .env.example .env    # set MODELCALL_API_KEY, POSTGRES_PASSWORD and a provider key
docker compose up --build -d
docker compose exec engine modelcall install-bridge --engine-url http://engine:8420
```

## Connect a model

A model profile is a row in `mod.models`. Calls and tasks can name a profile; the rest run on a routed tier (below) or on `mod.settings.default_model`.

```sql
INSERT INTO mod.models (name, provider, model, params) VALUES
  ('fast',  'anthropic', 'claude-haiku-5-5', '{"effort": "low", "max_tokens": 2048}'),
  ('smart', 'anthropic', 'claude-opus-5-5',  '{"effort": "medium"}'),
  ('local', 'openai',    'llama3.1',         '{"base_url": "http://localhost:11434/v1", "structured_output": false}');

UPDATE mod.settings SET value = 'fast' WHERE key = 'default_model';
```

| Provider | Models | Credentials (engine side only) |
| --- | --- | --- |
| `anthropic` | Claude on the Anthropic API | `ANTHROPIC_API_KEY`, or the variable named in `params.api_key_env` |
| `bedrock` | Claude on Amazon Bedrock | The AWS credential chain; `params.aws_region` |
| `vertex` | Claude on Google Cloud Vertex AI | Application Default Credentials; `params.project_id`, `params.region` |
| `foundry` | Claude on Microsoft Foundry | `params.resource` and `params.api_key_env` |
| `openai` | OpenAI, and any compatible endpoint: Azure OpenAI, Databricks model serving, Gemini, Mistral, Groq, OpenRouter, vLLM, Ollama | `OPENAI_API_KEY` or `params.api_key_env`; `params.base_url` |

Add `params.pricing` (`{"input_per_mtok": 1.0, "output_per_mtok": 5.0}`, USD per million tokens) and every call records what it cost. On the command line, `--model` takes a profile name or `provider:model` (`anthropic:claude-opus-5-5`, `openai:gpt-5-mini`, `ollama:llama3.2`); while no tiers are set, the first one you use becomes the default. More in the [guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#model-profiles).

**Model tiers.** Give modelcall a low, medium and high model, and work that names no model is routed. The first time a task, checked column or inline call runs, the low model reads its instructions, output schema and a few sample inputs and picks the least expensive tier that will do it reliably. Every row after that runs on that tier. Once a subject has labelled examples, the guess is replaced by measurement: modelcall evaluates it on all three tiers and keeps the cheapest one that scores as well as the best (`modelcall evaluate task_name --route`). The decisions and their reasons are in `mod.routes`, and `mod.set_route('task_name', 'high')` overrides one. A model named on the call or the task always wins. More in the [guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md#model-tiers-and-routing).

```bash
modelcall models --low anthropic:claude-haiku-5-5 --medium anthropic:claude-sonnet-5-5 --high anthropic:claude-opus-5-5
```

## Usage

**Check a schema's data quality** in one command. It lists the columns whose values it would send to the model and asks first. The output below is illustrative:

```bash
modelcall check postgresql://localhost/shop --schema shop --model anthropic:claude-opus-5-5
#   shop.orders.carrier: 22% of rows violate (delivery_method 17%, placeholder 5%)
#   value         rows  category         rationale
#   Store pickup  2104  delivery_method  a way to receive the order, not a carrier
```

**Write definitions** for a schema. The agent proposes; you review:

```bash
modelcall annotate --schema sales
modelcall review --kind comment      # one key per decision: approve, apply, reject, edit
```

**Label every row of a table**, and keep the labels current as rows change (with a worker running):

```sql
ALTER TABLE support.tickets ADD COLUMN category text;
SELECT mod.create_task('ticket_category', 'Categorise the support ticket.',
                       mod.enum_of('billing', 'bug', 'feature', 'other'));
SELECT * FROM mod.estimate('ticket_category', 'support.tickets', input => $$subject || E'\n' || body$$);
SELECT mod.attach('ticket_category', 'support.tickets',
                  input  => $$subject || E'\n' || body$$,
                  output => 'category',
                  budget => '{"max_calls": 50000}');
SELECT * FROM mod.job_status;
```

**Call a model inline** (with the sync bridge installed), for example to extract typed fields from text:

```sql
SELECT r.*
  FROM bronze.invoice_text t
 CROSS JOIN LATERAL mod.extract(t.body, NULL::silver.invoice) r;   -- the row type's columns, types and comments are the schema
```

**Map messy values to a code set**, asking a model only about values it hasn't seen:

```sql
SELECT mod.create_domain('country', 'ref.countries', key => 'iso2', label => 'name', aliases => ARRAY['iso3']);
SELECT mod.resolve('country', country_raw, context => source_system) FROM bronze.customers;
```

**See what it cost:**

```sql
SELECT * FROM mod.usage ORDER BY day DESC;   -- calls, cache hits, tokens and cost per day, model and task
```

The [tutorial](https://github.com/tconwell/modelcall/blob/main/docs/tutorial.md) walks through all of this on a small sample database, with real output, in about twenty minutes.

## Command line

| Command | Does |
| --- | --- |
| `modelcall check` | Semantic data quality report for a schema |
| `modelcall annotate` | The agent proposes definitions for a schema |
| `modelcall classify` | Labels every row of a table into a column |
| `modelcall evaluate` | Accuracy, precision, cost and latency per model |
| `modelcall models` | Sets the default model and the low, medium and high tiers; shows the routes |
| `modelcall review` | Reviews proposals in the terminal |
| `modelcall export` | Definitions, rules and proposals as SQL, dbt or JSON |
| `modelcall mcp` | MCP server (stdio) for coding and analytics agents |
| `modelcall run` | Runs SQL, then processes every queue to completion |
| `modelcall serve`, `modelcall worker` | The engine and the worker |
| `modelcall migrate`, `modelcall doctor` | Installs or upgrades the schema; checks a database |

Commands take the database as an optional first argument or read `MODELCALL_DATABASE_URL`. Every command and option is in the [reference](https://github.com/tconwell/modelcall/blob/main/docs/reference.md#command-line).

## Documentation

- [Tutorial](https://github.com/tconwell/modelcall/blob/main/docs/tutorial.md): enrich a small shop database, step by step, with real output.
- [Guide](https://github.com/tconwell/modelcall/blob/main/docs/guide.md): every capability, from AI functions in SQL to entity resolution, plus running in production.
- [Reference](https://github.com/tconwell/modelcall/blob/main/docs/reference.md): every SQL function, view, command, setting and role.
- [Managed PostgreSQL](https://github.com/tconwell/modelcall/blob/main/docs/install-managed.md): installing on RDS, Aurora, Cloud SQL and Azure without extensions or a superuser.
- [How it compares](https://github.com/tconwell/modelcall/blob/main/docs/comparison.md): the AI functions of Snowflake, Databricks, BigQuery, Azure, AlloyDB and Aurora beside modelcall's.
- [Threat model](https://github.com/tconwell/modelcall/blob/main/docs/threat-model.md): what a model can see, and how untrusted text in your data is handled.
- [Case study](https://github.com/tconwell/modelcall/blob/main/docs/case-study-findata.md): modelcall on 8.5 million rows of public market data, with every figure and the query behind it.
- [Agent-accuracy benchmark](https://github.com/tconwell/modelcall/blob/main/docs/agent-accuracy-findata.md): does an agent answer more questions right with modelcall's labels and definitions?
- [demo_db/](https://github.com/tconwell/modelcall/tree/main/demo_db): sample data with runnable queries and walkthroughs for every feature.

## Status

modelcall is young: version 0.1. Everything described here is built and covered by tests that run against a real PostgreSQL (15 to 18 in CI) with a deterministic fake model provider. The tutorial, case study and benchmark were run with OpenAI models. Calls through the other providers, installation on actual managed services, and the Docker images are implemented but not yet verified end to end; [design-v1.md](https://github.com/tconwell/modelcall/blob/main/docs/design-v1.md#implementation-status) tracks what is.

Issues and pull requests are welcome.

## Development

```bash
git clone https://github.com/tconwell/modelcall && cd modelcall
pip install -e ".[dev]"
MODELCALL_TEST_ADMIN_URL=postgresql://postgres@localhost:5432/postgres pytest
```

The tests need a PostgreSQL superuser connection with `plpython3u` available, and no API keys. Each run creates and drops its own database. CI ([.github/workflows/test.yml](https://github.com/tconwell/modelcall/blob/main/.github/workflows/test.yml)) runs the suite on PostgreSQL 15, 16, 17 and 18 with Python 3.12 and 3.13, builds the wheel, and builds the Docker images. Pushing a tag such as `v0.1.0` runs the same checks and then publishes that version to PyPI ([release.yml](https://github.com/tconwell/modelcall/blob/main/.github/workflows/release.yml)).

## License

[Apache-2.0](https://github.com/tconwell/modelcall/blob/main/LICENSE).
