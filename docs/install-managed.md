# Installing modelcall on managed PostgreSQL

modelcall needs no extensions and no superuser, so it installs on Amazon RDS and Aurora, Google Cloud SQL, Azure Database for PostgreSQL (Flexible Server), and other hosted Postgres services. The engine runs next to the database as an ordinary container.

> **Verification status:** the steps below ran end to end on a fresh PostgreSQL 18 cluster where the installing role had only `CREATEROLE` and database ownership, which is how managed services work. The engine connected as a role that was only a member of `modelcall_engine`. Attached tasks, the agent, master data and mappings all worked. They have not yet been run on an actual RDS, Cloud SQL or Azure instance.

## Fastest path: one command, nothing deployed

```bash
pip install git+https://github.com/tconwell/modelcall
modelcall check "postgresql://admin@mydb.xxxx.rds.amazonaws.com/app?sslmode=require" --schema shop       --model anthropic:claude-opus-5-5          # or bedrock:anthropic.claude-opus-5-5, ollama:llama3.2
```

`modelcall check` (and `modelcall run`, `modelcall annotate`, `modelcall classify`) install the `mod` schema if needed, do the work in one process and exit. The role needs what `modelcall migrate` needs the first time (below). For a service that keeps tasks and checks current, deploy the engine as described in the rest of this guide.

## What works without the sync bridge

Managed services don't allow `plpython3u`, so the synchronous functions (`mod.generate`, `mod.classify`, `mod.filter`, `mod.extract`, `mod.extract_json` and `mod.run`) need the `http` extension instead, where the service offers it (Supabase does): `modelcall install-bridge --kind http --engine-url ...`. Without either, they raise an error saying so. There is no `pg_net` bridge: pg_net sends a request only after the calling transaction commits, so a function cannot wait for the answer. Everything else works without a bridge:

| Feature | How |
| --- | --- |
| Semantic data quality | `modelcall check`, or `mod.check_column(...)` with the engine's worker |
| Evaluation | `mod.evaluate(...)`, `modelcall evaluate` |
| Classification, extraction, labelling over tables | `mod.attach(task, table, ...)`: the engine's worker fills the column and keeps it current |
| Table and column definitions | `mod.agent(goal, scope)`, then review the proposals |
| Master data / code sets | `mod.resolve(domain, raw)`: plain SQL, with unknown values handled by the worker |
| Bronze-to-silver mappings | `mod.check_mapping`, `mod.propose_mapping`, `mod.run_mapping`: plain SQL |

## Requirements

- **PostgreSQL 15 or later.**
- **A UTF8 database** (the default on every major service).
- **An installing role that can create roles and schemas:**

  | Service | Role to install with |
  | --- | --- |
  | RDS / Aurora | The master user (member of `rds_superuser`) |
  | Cloud SQL | The `postgres` user, or any member of `cloudsqlsuperuser` |
  | Azure Flexible Server | The server admin (member of `azure_pg_admin`) |
- **Network access from the engine to the database.** No access is needed from the database to the engine.

`modelcall doctor` checks all of this:

```bash
pip install git+https://github.com/tconwell/modelcall   # Claude on AWS or Google Cloud: "modelcall[bedrock] @ git+https://..."
export MODELCALL_DATABASE_URL='postgresql://admin:...@db.example.com:5432/app?sslmode=require'
modelcall doctor
```

```
[  ok] version      PostgreSQL 16
[  ok] encoding     UTF8
[  ok] icu          ICU collations available
[  ok] privileges   admin can create schemas and roles (enough for modelcall migrate)
[warn] schema       modelcall is not installed yet: run modelcall migrate
[  ok] sync bridge  neither plpython3u nor http available (usual on managed Postgres): use modelcall check, tasks, ...
[  ok] pgvector     pgvector not installed: large code sets with an embedding model are ranked in the engine
[  ok] notify       LISTEN/NOTIFY works
```

## Install

1. **Create the schema and roles** as the installing role:

   ```bash
   modelcall migrate
   ```

   If you can't run Python where the database is reachable, print the SQL and run it with any client:

   ```bash
   modelcall sql > modelcall.sql
   psql "$MODELCALL_DATABASE_URL" -1 -f modelcall.sql
   ```

   This creates the schema `mod` and the roles `modelcall_user`, `modelcall_admin`, `modelcall_reviewer`, `modelcall_engine` and `modelcall_agent`, all `NOLOGIN`.

2. **Create a login for the engine.** It needs nothing beyond `modelcall_engine`:

   ```sql
   CREATE ROLE modelcall_engine_login LOGIN PASSWORD '...' IN ROLE modelcall_engine;
   ```

3. **Grant people their roles:**

   ```sql
   GRANT modelcall_user     TO analysts;      -- resolve, check mappings, read results
   GRANT modelcall_admin    TO data_eng;      -- models, tasks, attach, domains, agent runs, policy
   GRANT modelcall_reviewer TO data_stewards; -- approve, reject and apply proposals
   ```

4. **Run the engine** with the engine login (container image `docker/engine/Dockerfile`):

   ```bash
   MODELCALL_DATABASE_URL='postgresql://modelcall_engine_login:...@db.example.com:5432/app?sslmode=require'
   MODELCALL_API_KEY='<a random secret>'      # protects the engine's HTTP API
   modelcall serve --worker                   # API plus worker; or `modelcall worker` alone, as many as you like
   ```

   Workers coordinate through the database (`FOR UPDATE SKIP LOCKED` with leases), so you can run several, and any of them can die safely.

5. **Add a model profile** as a `modelcall_admin`, and make it the default:

   ```sql
   INSERT INTO mod.models (name, provider, model, params) VALUES (...);  -- see below
   UPDATE mod.settings SET value = '<name>' WHERE key = 'default_model';
   ```

Upgrades: run `modelcall migrate` again with the installing role.

## Models on each cloud

Credentials never go into the database. The engine gets them from its environment or from the platform's own identity.

**AWS: Claude on Amazon Bedrock.** Uses the task or instance role, or any AWS credential chain. Install `"modelcall[bedrock] @ git+https://github.com/tconwell/modelcall"`.

```sql
INSERT INTO mod.models (name, provider, model, params)
VALUES ('claude', 'bedrock', 'anthropic.claude-opus-5-5', '{"aws_region": "us-east-1", "effort": "medium"}');
```

**Google Cloud: Claude on Vertex AI.** Uses the service account, via Application Default Credentials. Install `"modelcall[vertex] @ git+https://github.com/tconwell/modelcall"`.

```sql
INSERT INTO mod.models (name, provider, model, params)
VALUES ('claude', 'vertex', 'claude-opus-5-5', '{"project_id": "my-project", "region": "global", "effort": "medium"}');
```

**Azure: Claude on Microsoft Foundry.** Uses an API key, passed through the engine's environment.

```sql
INSERT INTO mod.models (name, provider, model, params)
VALUES ('claude', 'foundry', 'claude-opus-5-5', '{"resource": "my-foundry-resource", "api_key_env": "FOUNDRY_API_KEY"}');
```

**Other OpenAI-compatible endpoints** (Azure OpenAI v1, Databricks model serving, vLLM and others) use provider `openai` with `base_url` and `api_key_env`:

```sql
INSERT INTO mod.models (name, provider, model, params)
VALUES ('dbx', 'openai', '<serving-endpoint-name>',
        '{"base_url": "https://<workspace>.cloud.databricks.com/serving-endpoints", "api_key_env": "DATABRICKS_TOKEN"}');
```

Entra ID sign-in for Foundry or Azure OpenAI isn't supported yet; use an API key.

## Things to know

- **Connection poolers.** Workers wait on `LISTEN/NOTIFY`, which doesn't work through transaction-mode pooling. Give the engine a direct or session-mode connection: Supabase's port 5432 rather than 6543, Neon's non-pooled host, or RDS Proxy (it pins LISTEN sessions, which works). Without notifications, workers still poll every `MODELCALL_WORKER_POLL_SECONDS`. `modelcall doctor` checks for this.
- **Who owns what.** A few functions run with the installing role's privileges (`SECURITY DEFINER`):
  - **`mod.resolve` and `mod.lookup`** read domain code-set tables, so the installing role must be able to read them.
  - **The agent's `profile` tool** reads `pg_stats` as that role.

  Everything else runs with the caller's own privileges:
  - **`mod.attach`, `mod.set_policy` and `mod.create_domain`** grant access on your tables, so run them as the tables' owner.
  - **`mod.apply` and `mod.run_mapping`** write as the reviewer.
- **Data the agent can see** is set with `mod.set_policy`. The default is metadata only, so no row values leave the database until you allow it per schema, table or column.
- **TLS.** Use `sslmode=require` (or `verify-full`) in `MODELCALL_DATABASE_URL`.
- **As an extension.** On RDS and Aurora with `pg_tle`, `modelcall package --out dist/` writes a `pg_tle` installer (`modelcall--<version>.pg_tle.sql`, run as a member of `pgtle_admin`, then `CREATE EXTENSION modelcall`), and the same directory has `modelcall.control` and `modelcall--<version>.sql` for database.dev or PGXN. Choose one install method per database: an extension's objects belong to it, so upgrades come as new extension versions, not `modelcall migrate`. Not yet verified: whether role creation and the `SECURITY DEFINER` functions install cleanly under `pg_tle` on RDS.
- **Conformance checks and entity matching read values** as `modelcall_agent`, so a column must be at policy `allow` to be checked or matched. A column-level `allow` is enough; the table can stay at the default.
- **Timeouts.** Agent tool queries run with a 5-second statement timeout as `modelcall_agent`. Your own `statement_timeout` settings apply to everything else.
