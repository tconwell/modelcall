-- modelcall demo queries. Needs the sync bridge and a default model, e.g.:
--   INSERT INTO mod.models (name, provider, model, params)
--   VALUES ('fast', 'anthropic', 'claude-haiku-5-5', '{"effort": "low", "max_tokens": 2048}');
--   UPDATE mod.settings SET value = 'fast' WHERE key = 'default_model';

-- 1. Classify feedback. NULL means the model abstained.
SELECT id, customer_name,
       mod.classify(feedback_text, ARRAY['positive', 'negative', 'neutral', 'mixed']) AS sentiment
  FROM demo.customer_feedback
 ORDER BY id;

-- 2. Filter rows by meaning.
SELECT id, feedback_text
  FROM demo.customer_feedback
 WHERE mod.filter(feedback_text, 'the customer reports a problem with billing or refunds');

-- 3. Typed extraction: the target table's types, enum and comments define the output.
--    Call it in FROM (LATERAL): `(mod.extract(...)).*` in the select list would
--    make Postgres call the function once per column.
SELECT t.source_file, r.*
  FROM demo.invoice_texts t
 CROSS JOIN LATERAL mod.extract(t.invoice_text, NULL::demo.invoices) r
 ORDER BY t.id;

-- 3b. ... and loading the results (id is assigned by the table, not extracted).
INSERT INTO demo.invoices (invoice_number, supplier, invoice_date, total, currency)
SELECT r.invoice_number, r.supplier, r.invoice_date, r.total, r.currency
  FROM demo.invoice_texts t
 CROSS JOIN LATERAL mod.extract(t.invoice_text, NULL::demo.invoices) r;

-- 4. Parse one-line addresses into the address_targets row type.
SELECT a.address_text, r.*
  FROM demo.address_texts a
 CROSS JOIN LATERAL mod.extract(a.address_text, NULL::demo.address_targets) r
 ORDER BY a.id;

-- 5. Extract a single typed value.
SELECT invoice_text, mod.extract(invoice_text, NULL::date) AS invoice_date
  FROM demo.invoice_texts;

-- 6. Ad hoc JSON with an explicit schema.
SELECT note_text,
       mod.extract_json(note_text, '{
           "type": "object",
           "properties": {
               "name":  {"type": ["string", "null"]},
               "email": {"type": ["string", "null"]},
               "phone": {"type": ["string", "null"]}
           },
           "required": ["name", "email", "phone"],
           "additionalProperties": false
       }') AS contact
  FROM demo.contact_notes;

-- 7. A named, versioned task, reusable from SQL and the API.
SELECT mod.create_task(
    name         => 'filing_section',
    instructions => 'Classify which 10-K section this passage belongs to.',
    output       => mod.enum_of('Business', 'Risk Factors', 'Liquidity', 'Legal Proceedings', 'Other'));

SELECT company_name, section_name AS actual, mod.run('filing_section', chunk_text) #>> '{}' AS predicted
  FROM demo.filing_chunks;

-- 8. Free text.
SELECT mod.generate('Rewrite for an internal analyst note, one sentence: ' || chunk_text)
  FROM demo.filing_chunks
 LIMIT 2;

-- What happened: every call, cache hit and failure is in the ledger.
SELECT * FROM mod.usage ORDER BY day DESC;
SELECT id, task, model, status, error_code, cached_from, latency_ms
  FROM mod.calls ORDER BY id DESC LIMIT 20;
