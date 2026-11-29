# How modelcall compares

Snowflake, Databricks and BigQuery made calling a model from SQL a standard feature of a data platform, and Azure, AlloyDB and Aurora now let their own PostgreSQL services call a model. modelcall brings the same functions to the PostgreSQL you already run. This page sets them side by side.

What it says about other products is what their documentation said on the date given. Those products change, so check the linked page before relying on a detail.

## AI functions in SQL

| | Classify | Yes or no | Extract to a schema | Generate | Models | Runs on |
| --- | --- | --- | --- | --- | --- | --- |
| **modelcall** | `mod.classify` | `mod.filter` | `mod.extract`, `mod.extract_json` | `mod.generate` | Anthropic, Bedrock, Vertex AI, Foundry, OpenAI and any OpenAI-compatible endpoint, including local models | PostgreSQL 15 to 18, self-hosted or managed¹ |
| Snowflake Cortex | `AI_CLASSIFY` | `AI_FILTER` | `AI_EXTRACT` | `AI_COMPLETE` | Models hosted in Snowflake | Snowflake |
| Databricks | `ai_classify` | `ai_decide` (beta) | `ai_extract` | `ai_query`, `ai_gen` | Hosted in Databricks, or Model Serving endpoints | Databricks |
| BigQuery | `AI.CLASSIFY` | `AI.IF` | `AI.GENERATE` with a schema | `AI.GENERATE` | Gemini and other supported models | BigQuery |
| Azure Database for PostgreSQL | — | `azure_ai.is_true` | `azure_ai.extract` | `azure_ai.generate` | Models deployed in Microsoft Foundry | Azure, with the `azure_ai` extension (preview) |
| AlloyDB AI | `ai.classify` (preview) | `ai.if` | `ai.extract` (preview) | `ai.generate` | Gemini by default, or other registered models | AlloyDB, with the `google_ml_integration` extension |
| Aurora PostgreSQL | Sentiment only (`aws_comprehend.detect_sentiment`) | — | — | `aws_bedrock.invoke_model`: a request body in, the raw response out | Amazon Bedrock models and SageMaker endpoints | Aurora, with the `aws_ml` extension |

¹ Called inline, modelcall's functions use the optional sync bridge (`plpython3u` or the `http` extension). Without it, attach the same task to a table and the worker fills the column, with no extension in the database.

The functions are where modelcall starts. The rest is what running them over whole tables takes: tasks attached to a table that keep a column current as rows change, an estimate of rows, calls and cost before a job starts, budgets, a ledger of every call that doubles as a cache, evaluation on your own labelled examples across models, routing to the least expensive model tier that does the job, and data policies with reviewed proposals. The [guide](guide.md) covers each.

Sources, as checked on 27 November 2026: [Snowflake](https://docs.snowflake.com/en/user-guide/snowflake-cortex/aisql), [Databricks](https://docs.databricks.com/aws/en/large-language-models/ai-functions), [BigQuery](https://cloud.google.com/blog/products/data-analytics/sql-reimagined-for-the-ai-era-with-bigquery-ai-functions), [Azure](https://learn.microsoft.com/en-us/azure/postgresql/azure-ai/generative-ai-azure-ai-functions), [AlloyDB](https://docs.cloud.google.com/alloydb/docs/ai) and [its previews](https://cloud.google.com/blog/products/databases/ai-classify-and-ai-extract-functions-in-alloydb-ai/). On 29 November 2026: [Aurora](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/postgresql-ml.html), and Databricks' [`ai_decide`](https://docs.databricks.com/aws/en/sql/language-manual/functions/ai_decide).
