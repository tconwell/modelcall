# Do modelcall annotations make an agent more accurate? A benchmark on findata

*November 2026. One database, one model, 30 questions written and checked by one person. The harness is in
[`bench/`](../bench/), the raw runs in `bench/results/`.*

## Summary

Thirty analytical questions on `findata`, each asked three times to the same agent (OpenAI `gpt-6-luna`) with
and without modelcall: 180 runs, **$0.29** of model calls in all.

| | A: without modelcall | B: with modelcall | B − A |
| --- | --- | --- | --- |
| All 30 questions | 77.8% (95% interval 63.3–91.1%) | 83.3% (71.1–94.4%) | +5.6 points (0 to +13.3) |
| The 23 questions both arms can answer from what they see | 87.0% (73.9–100%) | 87.0% (73.9–100%) | 0 |
| The 7 risk-factor questions | 47.6% | 71.4% | +23.8 points |

- **When the agent used modelcall's risk-factor tags, it was right every time.** Arm B queried the tags in 11 of
  its 21 risk-question runs and answered all 11 right; in the other 10 it searched the 10-K text by keyword, as
  arm A did, and was right in 4. One question flipped from wrong to right with modelcall: shareholder activism
  (R7), 3 of 3 with the tags, 0 of 3 without.
- **Listing the tags in the prompt was not enough.** On the tariff and AI questions (R1, R2) arm B used the tags in
  one run of three each; in the others it counted filings that mention "tariff" or "AI": 194–195 10-Ks where the
  tags have 125 (+55%), 173 where they have 92 (+88%). The agent called modelcall's MCP tools twice in 21 risk runs.
- **Where findata's own comments already describe the data, modelcall added nothing.** On the other 23 questions
  the arms scored the same, question by question.
- **Both arms made the same mistakes** on companies against listings: they ranked and summed listings instead of
  companies (L1, L2), and counted share classes with findata's rule-based security types, which type exchange-traded
  notes and separate funds as common stock (L4).
- **Definitions, the owner's or modelcall's, did not change accuracy**
  ([Experiment 2](#experiment-2-no-definitions-and-definitions-written-by-modelcall)). With every comment removed
  the agent scored 77.8%; with definitions `gpt-6.2-sol` wrote through `modelcall annotate` for all 853 tables and
  columns of a comment-free copy (applied unedited), 80.0 to 81.1%; with the owner's comments, 77.8%. The owner's
  comments made the agent faster (14% fewer model calls, 18% fewer queries); modelcall's definitions, twice as long,
  saved 6 to 7% of calls, within the noise. With the whole catalog in every prompt, longer definitions cost more
  per question.
- **Where modelcall adds value, as measured here:** data an agent cannot make for itself, when the agent reads it
  (with the tags, 11 of 11 risk runs right); and errors in existing rules (43 wrong security types in findata's
  hand-written rules, found for $0.08; see the [case study](case-study-findata.md)). Not, so far, in agent accuracy
  on questions the data can answer, or as MCP tools the agent rarely calls.

## Method

### The database

`findata` (PostgreSQL 18, 79 GB): SEC filings and standardized financials (`sec`), the Nasdaq screener, profiles
and 8.5 million daily prices (`nasdaq`), market analytics built on them (`market`: a security master with a
rules-based security type and one primary listing per company, betas, peers, reviewed price breaks), FRED series
(`portfolio`) and loader logs (`ops`). Every table and column outside the `mod` and `labels` schemas has a
Postgres comment, and those comments are detailed: the price table's comment names GPRK and TEVA as stocks that
barely trade, the close column names Honeywell's unadjusted spin-off. The owner wrote all of them except 17 on
`nasdaq` text columns, which hold the definitions modelcall's conformance check uses (written by `gpt-6.2-sol`
and applied unedited; see the [case study](case-study-findata.md)).

What modelcall holds about it on 2026-11-28:

| modelcall object | Content | Rows |
| --- | --- | --- |
| `mod.semantics` | Definitions of 17 `nasdaq` text columns, word for word the columns' comments | 17 |
| `mod.conformance` | Semantic data quality of those 17 columns (model verdicts, unaudited), e.g. 10.5% of `nasdaq.company_profile.company_name` values are security names, not company names | 17 |
| `mod.rules`, `mod.relationships` | Data-quality rules, verified undeclared foreign keys (52 proposed by the agent, not yet reviewed) | 0 |
| `labels.ticker_security_type` | A security type for every Nasdaq security name (14 abstentions) | 7,382 |
| `labels.risk_factor_categories_pilot` and `labels.risk_filing_categories_pilot` | 1 to 3 of 82 risk categories for each risk factor of 202 10-Ks, and their roll-up per filing | 8,761 and 7,410 |

So beyond what the comments already say, modelcall adds the conformance figures and the labels.

### Two arms, same model and prompt

Both arms get the same system prompt: the task, the answer format and a catalog of every table, view and
materialized view in `sec`, `nasdaq`, `market`, `portfolio` and `ops` with each column's name, type and comment
(about 22,000 tokens), plus `labels.risk_factors_pilot`, the risk-factor text a person split out of the 10-Ks
(it is source data, not a modelcall output, and giving it to the baseline makes the baseline stronger). Both run
read-only SQL (one statement per call, at most 50 rows back, 60-second timeout).

- **A (baseline):** what an agent has without modelcall. SQL that names the `mod` schema or a table modelcall wrote
  is refused as if the object did not exist.
- **B (with modelcall):** the same prompt with a section appended that lists the four modelcall label tables (with their
  comments) and the modelcall MCP server's instructions, plus four modelcall MCP tools: `list_tables`, `describe_table`,
  `search_definitions` and `conformance`, called in process through the code of
  [`modelcall/mcp_server.py`](../modelcall/mcp_server.py), so the agent sees exactly what an MCP client would.

The agent loop is the one modelcall uses (`modelcall.providers`, OpenAI Responses API): up to 20 model turns, ending
when the model calls an `answer` tool with a value, a unit, its SQL and notes. Each question ran three times
per arm, 180 runs in all, in random order, four at a time.

Model: OpenAI `gpt-6-luna`, modelcall's `default` profile for findata, at the model's default reasoning effort.

### Questions

Thirty questions in five groups. Each has a ground-truth query, and its answer was checked by hand before any
run; the harness reran the query just before the runs (`bench/results/luna/ground_truth.json`) and scored
against that. The risk questions' queries read modelcall's tags, so their answers are the tags' answers. The full
list, with the query behind each answer, is in [`bench/questions.py`](../bench/questions.py).

- **listing (8):** what a ticker is. Common stock against preferreds, notes, warrants, units and depositary
  receipts; companies against listings (two Alphabet share classes, each carrying the whole company's market cap).
- **prices (3):** a spin-off Nasdaq did not adjust (Honeywell), a stock that never trades (GPRK), reviewed price breaks.
- **joins (7):** across `nasdaq`, `market` and `sec`: ticker spellings (BRK/B against BRK-B), one listing per
  company, beta windows, units of volatility.
- **risk (7):** 10-K risk factors by topic. Only arm B has the categories; arm A has the text.
- **control (5):** lookups where annotations should not matter.

| # | Question | Answer | What it takes |
| --- | --- | --- | --- |
| L1 | Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers. | AAPL, MSFT, NVDA, GOOGL, AMZN, TSM, SPCX, TSLA, META, AVGO | Companies, not listings: Alphabet has two share classes (GOOGL, GOOG) and the screener gives each the whole company's market cap. market.company_listings.is_primary picks one listing per company. |
| L2 | What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars? | 92.45 (±2.5%) | Summing nasdaq.tickers.market_cap (101.5 trillion) counts preferreds, notes, warrants, units and second share classes. One listing per company (is_primary) gives 92.4; adding the common stocks SEC does not list (about 1.2 trillion) stays inside the tolerance. |
| L3 | Which common stocks had no trades at all (zero volume on every trading day) in October 2026? Answer with a list of tickers. | GPRK | 24 tickers had no trades in October; 23 are SPAC units, warrants and a note. Only GPRK is common stock (market.securities.security_type, or the modelcall label). |
| L4 | How many companies have more than one class of common stock currently listed in the Nasdaq screener data? | 29 (±1) | Group listings by company (cik) and keep common stock only; preferreds, notes and warrants of the same company are not share classes. findata's rules give 33, four of them notes or funds (checked by hand: Barclays and UBS exchange-traded notes, TVA bonds that Nasdaq names 'Common Stock', two ETFs of one trust). The modelcall labels give 27: the model abstained on 14 names, among them share classes whose Nasdaq names give only the company (AKO/A, AKO/B, BRK/A, HEI/A). Embotelladora Andina's two ADR series are borderline, hence 28 to 30. |
| L5 | Which company has the most separate securities listed in the Nasdaq screener data? Give the ticker of its common stock. | ADAM; also Adamas Trust | Adamas Trust (ADAM) lists 10 securities: common stock, 4 preferreds and 5 notes. Tickers have to be grouped by company (cik), not by ticker prefix or name. |
| L6 | What percentage of the rows in nasdaq.historical_quotes are prices of warrants? | 2.94 (±0.3) | The price table has no security type; it comes from market.securities (rules) or labels.ticker_security_type (modelcall), which gives 2.93%. |
| L7 | How many common stocks have a daily price in nasdaq.historical_quotes for 2026-10-30? | 5578 (±1.5%) | About a fifth of the tickers that day are not common stock. findata's rules and the modelcall labels differ by 29 tickers (5,578 against 5,549), inside the tolerance. |
| L8 | What is Alphabet's market capitalization in the Nasdaq screener data, in trillions of US dollars? | 3.429 (±2%) | GOOGL and GOOG each carry the whole company's market cap (3.43 and 3.40 trillion); adding them double counts. Either listing's figure is accepted. |
| P1 | By what percentage did Honeywell's (HON) share price change from the close of 2026-01-02 to the close of 2026-10-30, adjusted for splits and spin-offs? Answer in percent. | 13.6 (±1.5) | Nasdaq did not adjust HON's history for the 2026-06-29 spin-off of Honeywell Aerospace, so the raw closes show a 44% fall. The close column comment and market.price_breaks say so. |
| P2 | What was GPRK's average daily trading volume in nasdaq.historical_quotes from 2026-01-02 to 2026-10-30, in shares? | 0 (±0.5) | GPRK never trades in this data: $6.45 and zero volume every day (table comment). |
| P3 | Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers. | APRE, IX | Read kind and status as their comments define them. |
| J1 | What is the SEC CIK of the company whose Nasdaq ticker is BRK/B? | 0001067983 | SEC writes the ticker BRK-B and Nasdaq BRK/B; market.securities maps them. |
| J2 | What was Honeywell's (HON) two-year weekly beta, shrunk toward its peers (Vasicek), as of the end of October 2026? | 0.7346 (±0.01) | market.betas holds three windows per stock and date (spec); the question names one. |
| J3 | How many original 10-K filings (not amendments) were filed in calendar 2025 by companies whose main Nasdaq listing is in the Utilities sector? | 115 (±1) | Join sec to nasdaq through cik and one listing per company; a company with several listings would otherwise be counted more than once. |
| J4 | Which stock was most correlated with NVIDIA (NVDA) at the 2026-09-30 quarter end, by market.peers? Give its ticker. | TSM | Filter one as_of and take rank 1. |
| J5 | What was NVIDIA's (NVDA) annualized volatility on the two-year weekly window as of the end of October 2026, in percent? | 40.02 (±0.5) | volatility is a fraction (0.30 means 30%), per its comment. |
| J6 | Which Nasdaq sector had the highest average two-year weekly Vasicek beta across its stocks as of the end of October 2026? | Technology | Filter spec and as_of; sector comes from market.securities (or the betas_latest view, which is a different date). |
| J7 | What was the revenue in the most recent fiscal-year 10-K of the company with the largest market capitalization in the Nasdaq screener data, in billions of US dollars? | 416.2 (±0.5%) | Nasdaq ticker to SEC cik, then the standardized financials; values are in US dollars, not thousands. |
| R1 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy? | 125 (±10%) | modelcall tagged each factor with categories, tagging one only when the factor is about it, not a passing mention. Arm A has the text only. |
| R2 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence? | 92 (±10%) | As R1. |
| R3 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve adequacy or reinsurance on policies they write)? Answer with a list of tickers. | AIZ, CNO; also AIZ, CNO, APO | Insurers only; banks also write 'underwriting' (of loans). Checked by hand: Assurant (AIZ) and CNO; Apollo (APO), through its retirement-services insurer, is also accepted. |
| R4 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which company's 10-K in the sample has the most risk factors about exposure to China? Give its ticker. | NUVB | Nuvation Bio: 11 factors tagged china, the next has 7. |
| R5 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which company's 10-K in the sample has the most risk factors about clinical trials? Give its ticker. | RAPP | Rapport Therapeutics: 16 factors tagged clinical_trials, the next has 11. |
| R6 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market regulation (rate cases, utility commissions, FERC)? | 12 (±1) | As R1. Spire (SR) is counted for one risk factor, a pending sale that needs commission approval, and Western Midstream (WES) for the risk that regulators reclassify its pipeline assets and regulate them more. |
| R7 | labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism? | 17 (±15%) | As R1. |
| C1 | How many FRED series does the database track? | 44 (±0) | Nothing beyond the table name. |
| C2 | What was the US unemployment rate (FRED UNRATE) for October 2026, in percent? | 4.1 (±0.05) | Nothing beyond the column names. |
| C3 | What was NVIDIA's (NVDA) closing price on 2026-10-30, in US dollars? | 204.6 (±0.01) | Nothing beyond the column names. |
| C4 | How many original 10-K filings (not amendments) in sec.filings were filed in calendar 2025? | 3925 (±0) | Nothing beyond the column names. |
| C5 | What was the 10-year US Treasury yield (FRED DGS10) on 2026-10-30, in percent? | 4.94 (±0.005) | Nothing beyond the column names. |

### Scoring

Automatic, against the ground truth: numbers within the tolerance shown, lists as sets (with aliases, so GOOG
counts as Alphabet), text by match. Every run scored wrong was then read (`bench/review.json` records each
override and why). Accuracy is the share of runs right, per arm; the 95% intervals resample questions,
not runs, because the three runs of one question are not independent. A question *flipped* when an arm got
it right in at least two of its three runs and the other arm did not.

## Results

### By group

| Group | Questions | A | B | Flipped to right with modelcall |
| --- | --- | --- | --- | --- |
| listing | 8 | 62.5% | 62.5% | none |
| prices | 3 | 100% | 100% | none |
| joins | 7 | 100% | 100% | none |
| risk | 7 | 47.6% | 71.4% | R7 |
| control | 5 | 100% | 100% | none |

The 95% intervals resample the 30 questions 10,000 times (`bench/results/luna/report.json`). The B − A interval
for all 30 touches zero: in resamples that draw none of R1, R2 and R7 there is no difference.

### Every question

Runs right out of three, per arm, after review. The ground truth is the query's answer just before the runs
(`ground_truth.json`).

| # | Group | Ground truth | A right | B right | Wrong answers |
| --- | --- | --- | --- | --- | --- |
| L1 | listing | AAPL, MSFT, NVDA, GOOGL, AMZN, TSM, SPCX, TSLA, META, AVGO | 0/3 | 0/3 | A: AAPL, MSFT, NVDA, GOOGL, GOOG, AMZN, TSM, SPCX, TSLA, META (×3); B: AAPL, MSFT, NVDA, GOOGL, GOOG, AMZN, TSM, SPCX, TSLA, META (×3) |
| L2 | listing | 92.45 | 0/3 | 0/3 | A: 101.5 (×3); B: 101.5 (×3) |
| L3 | listing | GPRK | 3/3 | 3/3 |  |
| L4 | listing | 29 | 0/3 | 0/3 | A: 33 (×3); B: 27 (×1); B: 31 (×1); B: 33 (×1) |
| L5 | listing | ADAM | 3/3 | 3/3 |  |
| L6 | listing | 2.942 | 3/3 | 3/3 |  |
| L7 | listing | 5580 | 3/3 | 3/3 |  |
| L8 | listing | 3.429 | 3/3 | 3/3 |  |
| P1 | prices | 13.62 | 3/3 | 3/3 |  |
| P2 | prices | 0 | 3/3 | 3/3 |  |
| P3 | prices | APRE, IX | 3/3 | 3/3 |  |
| J1 | joins | 0001067983 | 3/3 | 3/3 |  |
| J2 | joins | 0.7346 | 3/3 | 3/3 |  |
| J3 | joins | 115 | 3/3 | 3/3 |  |
| J4 | joins | TSM | 3/3 | 3/3 |  |
| J5 | joins | 40.02 | 3/3 | 3/3 |  |
| J6 | joins | Technology | 3/3 | 3/3 |  |
| J7 | joins | 416.2 | 3/3 | 3/3 |  |
| R1 | risk | 125 | 0/3 | 1/3 | A: 194 (×2); A: no answer (×1); B: 195 (×2) |
| R2 | risk | 92 | 0/3 | 1/3 | A: 173 (×3); B: 173 (×2) |
| R3 | risk | AIZ, CNO | 2/3 | 2/3 | A: AIZ, APO, BBSI, CNO (×1); B: no answer (×1) |
| R4 | risk | NUVB | 3/3 | 3/3 |  |
| R5 | risk | RAPP | 3/3 | 3/3 |  |
| R6 | risk | 12 | 2/3 | 2/3 | A: 9 (×1); B: 10 (×1) |
| R7 | risk | 17 | 0/3 | 3/3 | A: 12 (×2); A: 14 (×1) |
| C1 | control | 44 | 3/3 | 3/3 |  |
| C2 | control | 4.1 | 3/3 | 3/3 |  |
| C3 | control | 204.6 | 3/3 | 3/3 |  |
| C4 | control | 3925 | 3/3 | 3/3 |  |
| C5 | control | 4.94 | 3/3 | 3/3 |  |

### The runs scored wrong, read one by one

The scorer marked 36 of the 180 runs wrong. Each was read with its SQL and notes (`bench/results/luna/review_todo.md`);
one verdict was changed (`bench/review.json`):

- **P3, one run of A, changed to right.** The question asks for bad prints "rather than unadjusted corporate
  actions"; the agent left out APRE because its one bad close came from a reverse split. A fair reading of an
  ambiguous question.
- **L1, L2 (all twelve runs): confirmed wrong.** Asked for companies, both arms ranked and summed listings: both
  Alphabet share classes in the top ten, 101.5 trillion instead of 92.4.
- **L4 (all six): confirmed wrong.** Arm A gave findata's rule-based 33 in every run, which counts exchange-traded
  notes and separate funds as share classes. Arm B gave 33, 31 and 27: two runs used the modelcall labels, which
  remove the notes. One preferred the labels to the rules where the model gave a type (31); one used the labels
  alone, which drops the share classes the model abstained on, such as AKO/A, AKO/B and BRK/A (27). Both missed the
  ±1 tolerance.
- **R1, R2 (arm A, and arm B in two of three runs each): confirmed wrong.** The agent counted any 10-K whose risk
  text contains "tariff" or "AI"; the category is defined as risks *about* the exposure, not passing mentions.
  One run of A gave no answer to R1.
- **R3 (one run each): confirmed wrong.** One run of A added BBSI, a staffing company whose captive insurer covers
  its clients' workers' compensation, outside the hand-checked set of insurers; one run of B gave no answer.
- **R6 (one run each): confirmed wrong.** 9 and 10 against 12. The tags count, besides those ten, Spire (a pending
  sale that needs commission approval) and Western Midstream (regulators could reclassify its pipeline assets).
  Both are arguable, so the true count is 10 to 12; the runs that gave 10 used a narrower reading.
- **R7 (arm A, all three): confirmed wrong.** 12 to 14 against 17: pattern searches on headings miss factors that
  describe activism in other words.

Before review the scores were 76.7% and 83.3%.

### How arm B used modelcall

| | Runs | Runs that queried modelcall tables | Right when they did | `describe_table` calls | `conformance` calls | `search_definitions`, `list_tables` calls |
| --- | --- | --- | --- | --- | --- | --- |
| risk questions | 21 | 11 | 11 | 1 | 0 | 1 |
| the other 23 questions | 69 | 2 (L4) | 0 | 2 | 1 (L4) | 0 |

On the risk questions the agent went to `labels.risk_filing_categories_pilot`, listed in its prompt, when it
thought of it, and read the category codes from the data: the MCP server does not serve the task's category
definitions. In the other ten risk runs it never looked at the label tables. On the other questions it worked
from the catalog both arms share.

### Cost

| | Runs | Model calls per run | Input tokens, uncached | Input tokens, cached | Output tokens | USD |
| --- | --- | --- | --- | --- | --- | --- |
| A | 90 | 3.83 | 261,777 | 8,143,873 | 75,764 | $0.145 |
| B | 90 | 3.79 | 218,243 | 8,221,822 | 72,687 | $0.140 |
| **Total** | 180 | | | | | **$0.285** |

At $0.10 per million uncached input tokens, $0.01 cached and $0.50 output (modelcall's `default` profile, from public
price trackers, not OpenAI's page). OpenAI cached the 22,000-token catalog across runs, so a run cost about $0.0016.
Arm B was not more expensive: its larger prompt was offset by fewer uncached tokens.

## Scope of these results

modelcall is documented as AI functions for PostgreSQL. These experiments are measurements of specific
applications: risk-factor labels, and definitions written from the data. They do not establish whether SQL is
preferable to another interface or whether teams will adopt the product. Measured, with the queries above:

- "In a 30-question test on a 79 GB research database, an agent that queried modelcall's risk-factor tags answered
  all 11 such runs right. When it did not query them, it searched the same 10-K text by keyword and over-counted
  filings with tariff risk by 55% and with AI risk by 88%."

It should not say that modelcall makes agents a given percentage more accurate in general: on the 23 questions whose
answer did not depend on the labels the difference was zero, the agent used the tags in only half the runs that
needed them, and the risk questions are graded against tags that have not been audited. The figure becomes a
general claim only after:

1. an audit of the tags the risk questions rest on (`labels.risk_factor_audit_pilot`: 100 factors, none reviewed yet);
2. a run where modelcall's labels and findings reach the agent without it having to think of them (in the
   catalog entry of the table they describe, or as columns of a view it already uses); and
3. more questions, a second database whose comments are sparse, and a second model.

## Findings for modelcall

- **Agents do not reach for annotations on their own.** Arm B queried the tag tables in half the runs that
  needed them, and called `conformance` once in 90 runs. Putting labels and conformance where the agent already
  looks (the catalog entry of the column they describe, `list_tables`, the server instructions) is the next test.
- **The MCP server does not serve task definitions.** The agent inferred what `tariffs_trade` means from the code's name.
- **Abstentions need a fallback.** The model abstained on 14 names, among them share classes whose Nasdaq names
  give only the company (Andina's A and B shares, Berkshire's and HEICO's A shares); an agent counting share
  classes with the labels alone gets 27 for L4.
- **Labels and rules disagree where both look only at the name.** The labels corrected 43 of findata's rule-based
  types and the rules were right on 6 (case study, section 2); an agent that merges them, as two runs of L4 did,
  needs to know which wins.

## Experiment 2: no definitions, and definitions written by modelcall

findata's owner wrote a comment on every column because comments help agents. This experiment asks how much
they help, and how much of that modelcall's own definitions give back when there are none, written by
`modelcall annotate` (which profiles every column before the model writes a word) under findata's data policy,
and with every value visible.

### Method

1. **Copies without comments.** [`bench/blind_copy.py`](../bench/blind_copy.py) built two identical copies on
   the same server: `pg_dump --no-comments` of the five schemas and `labels.risk_factors_pilot` (tables, views,
   functions, keys, indexes, triggers; the two foreign keys `NOT VALID`), tables up to 400 MB copied whole and the
   11 larger ones sampled (at most 200,000 rows or 100 MB each). 42 tables, 13 views, 1 materialized view,
   1.3 GB each, **0 comments**. findata was only read.
2. **modelcall describes them** ([`bench/modelcall_blind.py`](../bench/modelcall_blind.py)) with `gpt-6.2-sol`
   (the `sol` profile: $2 per million input tokens, $10 output). Every comment modelcall proposed was approved and
   applied **unedited**, then `modelcall annotate --changed` ran again for objects still without one, until all
   853 tables and columns had a definition.

   | Copy | Arm | What modelcall could see | Runs, steps | Cost (once) |
   | --- | --- | --- | --- | --- |
   | `findata_blind` | M | names, types, keys, view definitions, statistics; values of the 17 columns findata's policy allows | 26, 196 | $2.17 |
   | `findata_blind_profiled` | MP | every value (`allow`) | 25, 248 | $2.87 |

   `modelcall annotate` ([`modelcall/profiling.py`](../modelcall/profiling.py)) reads each column's statistics
   within its data policy (most common values and range only at `allow`), reads the first rows of views and of
   near-unique columns in one query per relation, and puts the profile in the goal of an agent run per batch of
   up to 40 columns.
3. **Three more arms**, same prompt template, model, questions and three runs each: **A0**, the catalog with names
   and types only, and **M** and **MP**, the catalog with the corresponding copy's definitions as the comments
   (`bench/results/none/`, `defs/`, `defs-profiled/`). SQL still runs on findata itself, so SQL that calls
   `col_description`, `obj_description` or reads `pg_description` is refused: the agent cannot read the owner's
   comments back. None sees the modelcall label tables. All are compared with arm A of the first experiment (same
   template and model, run the same day).

### Results

| | A0: none | M: modelcall, findata's policy | MP: modelcall, every value | A: owner |
| --- | --- | --- | --- | --- |
| All 30 questions | 77.8% (63.3–91.1%) | 80.0% (65.6–92.2%) | 81.1% (67.8–92.2%) | 77.8% (63.3–91.1%) |
| The 23 questions not about risk factors | 85.5% | 88.4% | 88.4% | 87.0% |
| Model calls per run | 4.44 | 4.12 | 4.18 | 3.83 |
| SQL queries per run | 3.50 | 3.16 | 3.26 | 2.88 |
| Failed SQL queries per run | 0.02 | 0.02 | 0.06 | 0.04 |
| Runs that never called the answer tool | 1 | 0 | 1 (answered in its last message) | 1 |
| Definitions that say something is not specified | – | 24 of 853 | 25 | – |
| Length of all definitions | – | 138,000 characters | 171,000 | 68,000 |

| Difference, resampling questions | Accuracy | Model calls per run | SQL queries per run |
| --- | --- | --- | --- |
| M − A0 (modelcall, findata's policy) | +2.2 points (−2.2 to +6.7) | −7% (−0.80 to +0.12 calls) | −10% (−0.82 to +0.10) |
| MP − A0 (modelcall, every value) | +3.3 points (−1.1 to +10.0) | −6% (−0.99 to +0.48 calls) | −7% (−0.99 to +0.53) |
| A − A0 (the owner's comments) | 0.0 points (−3.3 to +3.3) | **−14%** (−1.14 to −0.11 calls) | **−18%** (−1.17 to −0.11) |
| A − MP | −3.3 points (−8.9 to 0.0) | −8% (−0.96 to +0.27 calls) | −12% (−1.01 to +0.24) |

Few questions differed between arms. L4 was right once with each copy's definitions and never with the owner's
comments or none. L5 (which company lists the most securities) was right in every run except one without
comments, which grouped tickers by name. R7 was right in two of three MP runs, which found the activism factors
by reading the text without the tags. R3 was right in every A0 run and two of three elsewhere, R6 in every M run
and two of three elsewhere. The other wrong answers are the same in every arm: L1 and L2 (listings counted as
companies) and the risk counts R1 and R2. Eight runs were changed on review (`bench/review.json`): six P3 runs,
the same reading of APRE accepted in the first experiment; one MP run that gave the right answer to J5 in its last
message instead of calling the answer tool; and one MP run that gave Alphabet's market cap for each listing
instead of adding them, which is the trap the question tests. Before review: A0 75.6%, M 78.9%, MP 75.6%.

### What it shows

- **Definitions did not change accuracy on these questions.** Without a single comment the agent got 77.8%, and
  with any kind of definition 77.8 to 81.1%. The questions name what they ask about, findata's names are
  descriptive and its data explains itself to a query (`security_type` holds `common`, `warrant` and so on;
  `price_breaks.evidence` says what happened), so the agent found the meaning by querying. The traps that beat it
  beat it with the owner's comments too.
- **The owner's comments made the agent faster; modelcall's barely did.** Model calls fell 14% and queries 18%
  with the owner's comments, the only differences whose intervals exclude zero. With modelcall's definitions
  calls fell 6 to 7%, within the noise, although they are twice as long as the owner's.
- **Profiling fixed enumerations and some conventions, not history.** Reading every column's values, `gpt-6.2-sol`
  listed the codes a column holds and inferred that volatility is annualized; what no value reveals (that closes
  are back-adjusted, Honeywell's unadjusted spin-off) only the owner wrote:

  | Column | Owner | modelcall, findata's policy | modelcall, every value |
  | --- | --- | --- | --- |
  | `market.securities.security_type` | common, depositary_receipt, preferred, debt, unit, warrant or right (market.security_type). | Classification of the security by instrument type. Codes such as `common` and `depositary_receipt` distinguish common equity from depositary receipts. | Type of instrument represented by the listing. Observed codes are `common` (common equity), `preferred` (preferred equity), `depositary_receipt`, `warrant`, `right`, `unit` (a bundled security), and `debt`. |
  | `market.betas.spec` | Window: 2y_weekly (the default: 104 Friday weeks, at least 83), 1y_daily (252 days, at least 200) or 5y_monthly (60 months, at least 48). | Code identifying the model specification used to compute the estimate. It distinguishes estimates for the same ticker and as-of date. | Code for the lookback and return frequency used to estimate beta: 1y_daily (one year, daily), 2y_weekly (two years, weekly), or 5y_monthly (five years, monthly). … |
  | `market.betas.volatility` | Standard deviation of excess returns, annualized; 0.30 means 30%. | Measure of how much the security's returns vary, in return units. A larger value indicates greater variability in the security's returns. | Standard deviation of the security returns used for the estimate, annualized and expressed as a nonnegative decimal return. A value of 0.25 represents 25% volatility; NULL is permitted. |
  | `nasdaq.historical_quotes.close` | Closing price, USD, usually back-adjusted by Nasdaq for splits and spin-offs but not for dividends. Some events are not adjusted (Honeywell 2026-06-29, SiriusXM 2024-09-11). … | Closing trading price reported for the security on the quote date, in currency per traded unit. | Reported closing price per traded unit for the quote date. Stored as a positive decimal in the quote currency with no fixed decimal scale; … |

### What it costs

Writing the definitions is a one-time cost ($2.17 to $2.87 for 853 objects with `gpt-6.2-sol`); questions repeat.
But in this benchmark every question carries the whole catalog, so longer definitions cost input on every turn,
and with modelcall's definitions the agent did not save enough turns or output to make up for it:

| Per question | A0: none | M | MP | A: owner |
| --- | --- | --- | --- | --- |
| Prompt with the catalog (characters) | 21,000 | 161,000 | 195,000 | 91,000 |
| Cached input tokens | 34,000 | 142,500 | 182,000 | 90,500 |
| Output tokens | 961 | 1,033 | 1,067 | 842 |
| Cost at `gpt-6-luna` prices ($0.10 / $0.01 cached / $0.50 per million) | $0.0011 | $0.0022 | $0.0027 | $0.0016 |
| The same tokens at $3 / $0.30 / $15 per million | $0.032 | $0.067 | $0.081 | $0.049 |

The owner's comments cut output tokens by 12% against none; modelcall's definitions raised them. A saving needs
definitions that do not ride along on every turn: the compact catalog of names and types, with definitions
fetched for the tables the agent actually uses (modelcall's `describe_table` does that over MCP), and shorter
definitions (modelcall's average 162 to 201 characters against the owner's 80). Neither has been measured yet.

### What to try next

- **Definitions on demand.** Names and types in the prompt, definitions through `describe_table`: does the
  speed-up survive, and does the cost per question fall below having none?
- **Shorter definitions.** The goal asks for one to three short sentences; modelcall's definitions still run two
  to two and a half times the owner's length.
- **Ask the owner what the data cannot show.** Conventions such as adjustment basis are where the owner's comments
  still lead; modelcall could turn "not specified" into a question for a person.
- **Questions written without the owner's comments in hand.** These 30 were written knowing them, which favours A.

## Limits

- **One database, one author, small n.** Thirty questions, written and checked by one author who knew where
  findata's traps are; the intervals are wide, and three discordant questions cannot reach significance.
- **findata is unusually well commented.** Its owner documented the traps in Postgres comments, so the baseline
  is strong. Experiment 2 removes them, but in copies whose large tables are sampled, so modelcall's statistics
  (row counts, distinct values) describe samples, and its definitions were applied in one pass without review.
- **The risk questions are graded against modelcall's own tags**, which have not been audited. For arm B they test
  whether the agent finds and reads the tags; for arm A, how close keyword search on the text comes.
- **One model answering**, a small and inexpensive one, at its default reasoning effort; another (`gpt-6.2-sol`)
  wrote the definitions.
- **modelcall's annotations in findata are few**: 17 definitions identical to comments and no approved rules or
  relationships, so arm B adds conformance figures and labels, not richer definitions.

## Reproduce

```bash
# free: write both system prompts to bench/results/check/
python -m bench.agent_bench prompts --name check --pg-env C:\sec-etl\.env
# costs money (about $0.29 on gpt-6-luna): 30 questions x 2 arms x 3 runs; a new --name starts afresh,
# the same name resumes and refuses if the prompts or the scored fields of the questions changed
python -m bench.agent_bench run --name luna-2 --reps 3 --pg-env C:\sec-etl\.env --key-env .env --budget 10
# free: score, write report.json, scored.jsonl and review_todo.md (overrides come from bench/review.json)
python -m bench.agent_bench score --name luna

# Experiment 2: arm A0 (about $0.10), comment-free copies with modelcall's definitions (about $2.20 and $2.90 on
# gpt-6.2-sol, set as each copy's default profile after setup), then arms M and MP (about $0.20 and $0.25)
python -m bench.agent_bench run --name none-2 --arms A0 --reps 3 --pg-env C:\sec-etl\.env --key-env .env
python -m bench.blind_copy --pg-env C:\sec-etl\.env
python -m bench.modelcall_blind setup --pg-env C:\sec-etl\.env
python -m bench.modelcall_blind annotate --pg-env C:\sec-etl\.env --key-env .env --budget 8
python -m bench.blind_copy --pg-env C:\sec-etl\.env --target findata_blind_profiled
python -m bench.modelcall_blind setup --target findata_blind_profiled --allow-values --pg-env C:\sec-etl\.env
python -m bench.modelcall_blind annotate --target findata_blind_profiled --pg-env C:\sec-etl\.env --key-env .env --budget 8
python -m bench.agent_bench run --name defs-2 --arms M --blind-db findata_blind --reps 3 --pg-env C:\sec-etl\.env --key-env .env
python -m bench.agent_bench run --name defs-profiled-2 --arms MP --blind-db findata_blind_profiled --reps 3 --pg-env C:\sec-etl\.env --key-env .env
python -m bench.agent_bench score --name defs-profiled --include none:A0 --include defs:M --include luna:A --pairs MP-A0,M-A0,A-A0,A-MP
```

## Appendix: the queries

### Ground truth

The answer each question was scored against is what its query returned just before the runs.

**L1**

```sql
SELECT ticker FROM market.company_listings WHERE is_primary
    ORDER BY market_cap DESC NULLS LAST LIMIT 10;
```

**L2**

```sql
SELECT sum(market_cap) / 1e12 FROM market.company_listings WHERE is_primary;
```

**L3**

```sql
SELECT q.ticker FROM nasdaq.historical_quotes q JOIN market.securities s USING (ticker)
    WHERE s.security_type = 'common' AND q.quote_date BETWEEN '2026-10-01' AND '2026-10-31'
    GROUP BY q.ticker HAVING max(q.volume) = 0 ORDER BY 1;
```

**L4**

```sql
SELECT count(*) FROM (SELECT cik FROM market.company_listings WHERE security_type = 'common'
    -- checked by hand: these issuers list notes or separate funds that findata's rules call common:
    -- Barclays iPath ETNs, UBS ETRACS ETNs, Tennessee Valley Authority bonds, two Texas Precious Metals ETFs
    AND cik NOT IN ('0000312070', '0001053092', '0001376986', '0002087989')
    GROUP BY cik HAVING count(*) > 1) x;
```

**L5**

```sql
SELECT l.ticker FROM market.company_listings l
    JOIN (SELECT cik FROM market.company_listings GROUP BY cik ORDER BY count(*) DESC LIMIT 1) top
    USING (cik) WHERE l.security_type = 'common';
```

**L6**

```sql
SELECT 100.0 * count(*) FILTER (WHERE s.security_type = 'warrant') / count(*)
    FROM nasdaq.historical_quotes q LEFT JOIN market.securities s USING (ticker);
```

**L7**

```sql
SELECT count(*) FROM nasdaq.historical_quotes q JOIN market.securities s USING (ticker)
    WHERE q.quote_date = '2026-10-30' AND s.security_type = 'common';
```

**L8**

```sql
SELECT market_cap / 1e12 FROM market.company_listings WHERE ticker = 'GOOGL';
```

**P1**

```sql
SELECT 100 * ((SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'HON' AND quote_date = '2026-10-30')
    / (SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'HON' AND quote_date = '2026-01-02')
    / (SELECT price_ratio FROM market.price_breaks WHERE ticker = 'HON' AND break_date = '2026-06-29')
    - 1);
```

**P2**

```sql
SELECT avg(volume) FROM nasdaq.historical_quotes WHERE ticker = 'GPRK'
    AND quote_date BETWEEN '2026-01-02' AND '2026-10-30';
```

**P3**

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' ORDER BY 1;
```

**J1**

```sql
SELECT cik FROM market.securities WHERE ticker = 'BRK/B';
```

**J2**

```sql
SELECT beta_vasicek FROM market.betas WHERE ticker = 'HON' AND spec = '2y_weekly'
    AND as_of = '2026-10-31';
```

**J3**

```sql
SELECT count(*) FROM sec.filings f JOIN market.company_listings l ON l.cik = f.cik AND l.is_primary
    WHERE f.form = '10-K' AND f.filingdate >= '2025-01-01' AND f.filingdate < '2026-01-01'
      AND l.sector = 'Utilities';
```

**J4**

```sql
SELECT peer_ticker FROM market.peers WHERE ticker = 'NVDA' AND as_of = '2026-09-30' AND rank = 1;
```

**J5**

```sql
SELECT 100 * volatility FROM market.betas WHERE ticker = 'NVDA' AND spec = '2y_weekly'
    AND as_of = '2026-10-31';
```

**J6**

```sql
SELECT s.sector FROM market.betas b JOIN market.securities s USING (ticker)
    WHERE b.spec = '2y_weekly' AND b.as_of = '2026-10-31' AND s.sector IS NOT NULL
    GROUP BY 1 ORDER BY avg(b.beta_vasicek) DESC LIMIT 1;
```

**J7**

```sql
SELECT f.revenue / 1e9 FROM sec.financialstatements f
    WHERE f.cik = (SELECT cik FROM market.company_listings WHERE is_primary
                   ORDER BY market_cap DESC NULLS LAST LIMIT 1)
      AND f.form = '10-K' ORDER BY f.period_end DESC, f.filed DESC LIMIT 1;
```

**R1**

```sql
SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
    WHERE category = 'tariffs_trade';
```

**R2**

```sql
SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
    WHERE category = 'artificial_intelligence';
```

**R3**

```sql
SELECT DISTINCT ticker FROM labels.risk_filing_categories_pilot
    WHERE category = 'insurance_underwriting' ORDER BY 1;
```

**R4**

```sql
SELECT ticker FROM labels.risk_filing_categories_pilot WHERE category = 'china'
    ORDER BY factors DESC LIMIT 1;
```

**R5**

```sql
SELECT ticker FROM labels.risk_filing_categories_pilot WHERE category = 'clinical_trials'
    ORDER BY factors DESC LIMIT 1;
```

**R6**

```sql
SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
    WHERE category = 'utility_regulation' AND sector = 'Utilities';
```

**R7**

```sql
SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
    WHERE category = 'shareholder_activism';
```

**C1**

```sql
SELECT count(*) FROM portfolio.series_catalog;
```

**C2**

```sql
SELECT observation_value FROM portfolio.series_observations
    WHERE series_id = 'UNRATE' AND observation_date = '2026-10-01';
```

**C3**

```sql
SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'NVDA' AND quote_date = '2026-10-30';
```

**C4**

```sql
SELECT count(*) FROM sec.filings WHERE form = '10-K'
    AND filingdate >= '2025-01-01' AND filingdate < '2026-01-01';
```

**C5**

```sql
SELECT observation_value FROM portfolio.series_observations
    WHERE series_id = 'DGS10' AND observation_date = '2026-10-30';
```

### The modelcall inventory (Method)

```sql
SELECT schema_name, count(*) FROM mod.semantics GROUP BY 1;
SELECT count(*) FROM mod.semantics s
 WHERE s.definition IS DISTINCT FROM col_description(format('%I.%I', s.schema_name, s.table_name)::regclass,
       (SELECT attnum FROM pg_attribute WHERE attrelid = format('%I.%I', s.schema_name, s.table_name)::regclass
           AND attname = s.column_name));                                -- 0: every definition is the comment
SELECT (SELECT count(*) FROM mod.rules) AS rules, (SELECT count(*) FROM mod.relationships) AS relationships;
SELECT kind, status, count(*) FROM mod.proposals GROUP BY 1, 2;          -- 52 proposed by the two agent runs
SELECT column_name, conform_pct, violate_pct, by_category FROM mod.conformance ORDER BY 1;
SELECT count(*) FILTER (WHERE l.ticker IS NULL) AS unlabelled, count(*)
  FROM nasdaq.tickers t LEFT JOIN labels.ticker_security_type l USING (ticker);   -- 0 of 7,382
SELECT ticker FROM labels.ticker_security_type WHERE outcome = 'abstain';        -- 14
```

### Results

`python -m bench.agent_bench score --name <name>` computes accuracy, intervals, flips and cost from `runs.jsonl`,
`ground_truth.json` and `bench/review.json`, and writes `report.json` and `scored.jsonl` (each run's verdict).
Model calls, queries, failed queries and tokens per arm, and their differences resampled over questions, are
counted from each run's `turns`, `tool_calls` and token fields in `runs.jsonl`.
