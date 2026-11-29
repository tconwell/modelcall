# Case study: modelcall on 8.5 million rows of public market data

*November 2026. Every figure below comes from the `mod` schema of the database it describes; the queries that produce them are at the end.*

`findata` is a research database on PostgreSQL 18 (79 GB): 22,682 SEC filings with their XBRL facts and 10-K text, the Nasdaq listing of about 7,400 securities with company profiles and quote summaries, 8.5 million daily prices, and 44 FRED macro series. It was built by hand-written loaders and checked by hand-written tests. modelcall was installed fresh and run against it with one inexpensive model, OpenAI `gpt-6-luna` ($0.10 per million input tokens, $0.50 per million output), and a stronger one, `gpt-6.2-sol` ($2 and $10), only to write column definitions.

| Job | What modelcall did | Scale | Model cost |
| --- | --- | --- | --- |
| Definitions | Wrote a definition and a list of violation categories for each checked column (`gpt-6.2-sol`), approved unedited | 17 columns | $0.04 |
| Semantic data quality | Checked those columns against their definitions | 23,006 distinct values in 1,156 requests | $0.55 |
| Classification | Labelled every Nasdaq security name with its security type | 7,382 names in 443 requests | $0.08 |
| Tagging | Tagged the risk factors of 10-K Item 1A with a standard list of 82 categories | 8,761 risk factors from 202 10-Ks in 526 requests | $0.70 |
| Agent | Read the catalog and proposed undeclared relationships and quality rules for review | 2 runs; 52 proposals, not yet reviewed | $0.04 |
| **Total** | | | **$1.42** |

## 1. Columns that pass every test and are still wrong

`modelcall check` judged each distinct value of 17 text columns of the `nasdaq` schema against the column's definition and weighted the verdicts by how many rows hold the value. Six of the columns (tickers, security names, price ranges stored as text) are ones a schema-wide check now skips by default, so they were named on the command line. `nasdaq.key_executives` is empty in this copy of findata, which leaves 14 columns with data. None of the columns below fails a NOT NULL, type, format or foreign key test.

| Column | Defined as | Rows that do not belong | What they are |
| --- | --- | --- | --- |
| `nasdaq.company_profile.company_name` | The name of the company or other issuer associated with the ticker | 10.5% (95% interval 9.7–11.4%) | The name of a security, not a company: "AA Mission Acquisition Corp. II Class A Ordinary Shares", warrant terms, ETF share classes |
| `nasdaq.company_summary.sector` | The broad economic sector assigned to the company, such as Finance, Health Care or Technology | 1.1% | "Miscellaneous" (145 rows), which the model calls a catch-all rather than a sector |
| `nasdaq.historical_quotes.ticker` | The trading symbol of the security, with any share-class or series suffix | 0.06% of 8.5 million price rows (0.02–0.18%) | "EURKR", a currency-pair style code; "LEGO", read as a company name |
| `nasdaq.tickers.name` | The display name of the listed security; may include the security type, class or series | 0.02% | A name with a trading-date notice inside it |

The other ten columns conform completely: sectors, industries, region, country, exchange, and the 52-week and daily price ranges.

**A check tests the definition you give it.** `gpt-6.2-sol` defined the ticker and security-name columns as covering any listed security, so warrants, units and preferred shares conform there. Measured against "a company's common stock" instead, the same columns would look very different: by the security types in section 2, 1,792 of the 7,368 labelled names, and 18.5% of the price rows, are not common stock. Either is worth knowing before a column is joined or averaged; which one is the error depends on what the column is meant to hold, and that is the definition a person approves.

**How far to trust it.** These figures are unverified: the verdicts are the model's, and nobody has yet labelled an audit sample (`mod.audit_sample`), which is what turns them into a measured precision. Some flagged values look doubtful at a glance ("Miscellaneous" is Nasdaq's own sector name). Five columns with many distinct values were checked on a sample of about 5,000 rows, hence the intervals. A value the model does not recognise is reported as unknown, never as conforming; across the 17 columns that was 303 of 23,006 values.

## 2. A second opinion on hand-written rules

`findata` assigns a security type to each listing with rules on the security name. modelcall labelled all 7,382 names with a type (`mod.attach` on `nasdaq.tickers`, task `ticker_security_type`) for $0.08, and abstained on 14 whose names give only the company. The labels disagreed with the rules on 49 names. Reading each name, the model was right on 43:

- 17 SPAC units ("one Class A ordinary share and one-half of one redeemable warrant") that the rules call warrants or rights;
- 13 American depositary receipts named only by the company or "Common Stock" (Taiwan Semiconductor, Novo Nordisk, Honda) that the rules call common stock;
- 6 exchange-traded notes (iPath VXX and VXZ, UBS ETRACS) and 6 junior subordinated debentures and corporate-backed trust certificates that the rules call common or preferred stock;
- 1 Flagstar unit the rules call preferred.

The rules were right on 6: a depositary warrant (ADW) the model called a depositary receipt, Bank of Nova Scotia's common stock, and four ADRs over preferred shares that the model typed by the underlying share.

The model did not replace the rules. It found where they were wrong, cheaply enough to run on every listing.

## 3. Risk factors tagged for a third of a cent per 10-K

A pilot took 204 recent 10-Ks, 17 from each Nasdaq sector, and split Item 1A into individual risk factors (202 filings split; two use layouts the splitter cannot read). A task attached to that table (`mod.attach`, 20 factors per request) tagged each factor with one or more of 82 standard categories in 13 groups.

- 8,761 risk factors, 1.50 categories each; only 0.7% fell into "other".
- $0.70 in all: about $0.0035 per 10-K.
- Rolled up per filing (`labels.risk_filing_categories_pilot`): 125 of the 202 10-Ks have a risk about tariffs or trade policy, 92 about artificial intelligence, 17 about shareholder activism.
- Not yet audited: `labels.risk_factor_audit_pilot` holds 100 random tagged factors for a person to mark right, partly right or wrong.
- What did not work: a flag for generic versus company-specific risks called 78.5% of factors specific, boilerplate included. It will be dropped or redesigned.

For all 21,670 10-Ks in the database the estimate is $10–20, reusing tags for headings that repeat from year to year (82% do) and using batch pricing.

## 4. What running it for real fixed in modelcall

Running modelcall on this 79 GB database during development found problems that the test suite, built on a small fake provider, did not:

- **Approving a definition erased a check's figures.** The trigger that queues a recheck after a definition changes left the run without its population, so every column whose definition was approved showed no figures. Fixed in migration `0016_check_population`.
- **Category shares were understated for sampled columns** in `modelcall check` output (counted against all rows instead of the sample). Fixed.
- **The agent on OpenAI models** now uses the Responses API, so it reasons and calls tools; it can describe objects at the `metadata` policy without schema access.
- **Previews of large tables** took 200–415 seconds; they now sample and take about 9.
- **Quality rules** that a constraint already enforces are refused, and rules can span several columns.
- **Schema-wide checks** now skip identifiers, numbers stored as text and columns with thousands of distinct values unless they are named, which is why section 1 names its columns.

## Reproduce

```bash
modelcall migrate
# definitions for the 17 columns, written by the conformance check's definition step with the sol profile, then approved
modelcall check --schema nasdaq --column nasdaq.company_profile.company_name --column nasdaq.tickers.name ... --model default --yes
modelcall run      # after mod.attach of the two tasks, and mod.agent for the two agent runs
```

```sql
-- Section 1
SELECT * FROM mod.conformance ORDER BY violate_pct DESC NULLS LAST;
SELECT * FROM mod.violations('nasdaq.company_profile.company_name') LIMIT 20;
SELECT count(*) AS values_judged, count(*) FILTER (WHERE verdict = 'unsure') AS unknown FROM mod.value_judgments;
SELECT count(DISTINCT pack_id) AS requests, round(sum(cost_usd), 2) AS usd FROM mod.calls WHERE source LIKE 'check:%' AND model = 'default';

-- Section 2
SELECT value #>> '{}' AS security_type, count(*) FROM labels.ticker_security_type WHERE outcome = 'ok' GROUP BY 1 ORDER BY 2 DESC;
SELECT s.ticker, l.value #>> '{}' AS label, s.security_type AS rule, s.name
  FROM labels.ticker_security_type l JOIN market.securities s USING (ticker)
 WHERE l.outcome = 'ok' AND l.value #>> '{}' <> s.security_type ORDER BY 2, 3;

-- Section 3
SELECT count(*), round(avg(jsonb_array_length(value -> 'categories')), 2) FROM labels.risk_factor_categories_pilot WHERE outcome = 'ok';
SELECT count(DISTINCT pack_id) AS requests, round(sum(cost_usd), 3) AS usd FROM mod.calls WHERE task = 'risk_factor_categories';

-- Cost of everything
SELECT task, model, sum(calls) AS calls, round(sum(cost_usd), 3) AS usd FROM mod.usage GROUP BY 1, 2 ORDER BY 4 DESC;
```

The sources are public (SEC EDGAR, Nasdaq's website, FRED), so the same database can be rebuilt from them; the database itself is private.

## What this is not

One database, two models and one person's research data: a demonstration, not a benchmark. The planned accuracy experiment, precision and recall on public datasets with known contamination, has not been run yet, and no accuracy claim should go further than this page until it has.
