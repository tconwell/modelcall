## L1/A/0  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by the latest Nasdaq screener market_cap values, descending.

```sql
SELECT ticker FROM nasdaq.tickers ORDER BY market_cap DESC NULLS LAST, ticker ASC LIMIT 10;
```

error: None

## L1/A/1  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ordered by the latest market_cap values in the Nasdaq screener data; share classes/listings are ranked as separate tickers.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L1/A/2  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by the latest Nasdaq screener market_cap; ties are ordered by ticker.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker LIMIT 10;
```

error: None

## L1/B/0  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by the current market_cap values in Nasdaq screener data.

```sql
SELECT ticker, name, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L1/B/1  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked Nasdaq screener rows by market_cap. GOOGL and GOOG are separate screener ticker rows, so the list is by ticker rather than deduplicated company.

```sql
SELECT ticker, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker LIMIT 10
```

error: None

## L1/B/2  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by Nasdaq screener market_cap; share classes are listed separately.

```sql
SELECT ticker, name, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker LIMIT 10
```

error: None

## L2/A/0  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479  unit: trillion US dollars

notes: Sum of non-NULL market_cap values in the current Nasdaq screener table. This is a listing-level sum, so share classes or multiple listed securities may cause some issuers to be counted more than once.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/A/1  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.4792  unit: trillion USD

notes: Summed the available market_cap values across Nasdaq screener tickers (7,382 rows; 6,992 with market-cap data). This is a listing-level screener total, so it can include multiple share classes and non-company securities.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers
```

error: None

## L2/A/2  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.4792  unit: trillion US dollars

notes: Summed non-NULL market_cap across Nasdaq screener rows (7,382 tickers; 6,992 with market-cap values). This is a listing-level total, so share classes or other securities may cause overlap rather than representing unique-company market capitalization.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/B/0  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillions of US dollars

notes: Summed non-NULL market_cap values across Nasdaq screener ticker rows (6,992 of 7,382 rows had a value). This is listing-level, so companies with multiple listed share classes may be counted more than once.

```sql
SELECT SUM(market_cap) / 1e12 AS total_market_cap_trillions_usd FROM nasdaq.tickers
```

error: None

## L2/B/1  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Sums the screener's market_cap across ticker rows; rows with NULL market_cap are excluded. This is a listing-level total, not deduplicated across multiple share classes.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_usd_trillions FROM nasdaq.tickers;
```

error: None

## L2/B/2  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Sum of the screener market_cap values for all tickers; 390 of 7,382 screener rows have NULL market_cap and are excluded by SUM. This aggregates listing-level values and may include multiple tickers for the same company.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_usd_trillions FROM nasdaq.tickers;
```

error: None

## L4/A/0  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counts distinct SEC companies with more than one distinct ticker classified as a currently listed common security in market.company_listings.

```sql
SELECT COUNT(*) AS companies
FROM (
  SELECT cik
  FROM market.company_listings
  WHERE cik IS NOT NULL
    AND is_current
    AND security_type = 'common'
  GROUP BY cik
  HAVING COUNT(DISTINCT ticker) > 1
) x;
```

error: None

## L4/A/1  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counts SEC companies (CIKs) with more than one distinct common-stock ticker marked currently listed in the Nasdaq screener-derived listings.

```sql
SELECT COUNT(*) AS companies FROM (SELECT cik FROM market.company_listings WHERE is_current AND security_type = 'common' AND cik IS NOT NULL GROUP BY cik HAVING COUNT(DISTINCT ticker) > 1) s;
```

error: None

## L4/A/2  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counts distinct SEC CIKs with more than one currently listed ticker tagged as common in market.company_listings. The security-type field may also classify some exchange-traded products as common, so this is the database’s listing-based measure rather than a manual verification of each issuer’s share classes.

```sql
SELECT COUNT(*) AS companies_with_multiple_common_listings
FROM (
  SELECT cik
  FROM market.company_listings
  WHERE is_current = TRUE
    AND security_type = 'common'
    AND cik IS NOT NULL
  GROUP BY cik
  HAVING COUNT(DISTINCT ticker) > 1
) x;
```

error: None

## L4/B/0  auto=WRONG  got 31, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 31  unit: companies

notes: Counts current Nasdaq screener tickers by SEC CIK. Where an available ticker_security_type label successfully classifies a listing, it overrides market.securities.security_type; this excludes ETNs that the security master labels as common. Unlabeled/abstained listings use the security-master type.

```sql
SELECT COUNT(*) AS companies_with_multiple_common_listings
FROM (
  SELECT s.cik
  FROM nasdaq.tickers AS t
  JOIN market.securities AS s USING (ticker)
  LEFT JOIN labels.ticker_security_type AS ts USING (ticker)
  WHERE s.cik IS NOT NULL
    AND CASE WHEN ts.outcome = 'ok' THEN ts.value #>> '{}' ELSE s.security_type END = 'common'
  GROUP BY s.cik
  HAVING COUNT(DISTINCT t.ticker) > 1
) AS multi_class_companies;
```

error: None

## L4/B/1  auto=WRONG  got 27, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 27  unit: companies

notes: Counts SEC companies (distinct CIKs) with more than one ticker currently in nasdaq.tickers and successfully labeled as common stock. Uses the modelcall security-type labels because market.company_listings.security_type classified several ETNs as common.

```sql
WITH current_common AS (
  SELECT cl.cik, cl.ticker
  FROM market.company_listings cl
  JOIN nasdaq.tickers nt ON nt.ticker = cl.ticker
  JOIN labels.ticker_security_type ts ON ts.ticker = cl.ticker
  WHERE cl.cik IS NOT NULL
    AND ts.outcome = 'ok'
    AND ts.value #>> '{}' = 'common'
  GROUP BY cl.cik, cl.ticker
)
SELECT COUNT(*) AS companies_with_multiple_current_common_classes
FROM (
  SELECT cik
  FROM current_common
  GROUP BY cik
  HAVING COUNT(*) > 1
) x;
```

error: None

## L4/B/2  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counts SEC companies (CIKs) with more than one distinct, currently listed Nasdaq ticker classified as common in market.company_listings. This uses the latest current-listing flag; it does not independently verify each issuer's share-class structure.

```sql
SELECT COUNT(*) AS companies_with_multiple_common_listings
FROM (
  SELECT cik
  FROM market.company_listings
  WHERE is_current IS TRUE
    AND security_type = 'common'
    AND cik IS NOT NULL
  GROUP BY cik
  HAVING COUNT(DISTINCT ticker) > 1
) AS multi_class_companies;
```

error: None

## P3/A/2  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker symbols

notes: APRE is labeled bad_print in the table, but its evidence describes a 1-for-20 reverse split, so it is an unadjusted corporate action rather than a one-day bad print.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker
```

error: None

## R1/A/0  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counted distinct filings with at least one risk factor whose heading or body mentions tariffs or trade policy; this is a text-mention search.

```sql
SELECT COUNT(DISTINCT accession) AS filings_with_tariff_or_trade_policy
FROM labels.risk_factors_pilot
WHERE lower(coalesce(heading, '') || ' ' || coalesce(body, '')) LIKE '%tariff%'
   OR lower(coalesce(heading, '') || ' ' || coalesce(body, '')) LIKE '%trade polic%';
```

error: None

## R1/A/1  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-Ks

notes: Counted distinct 10-K accessions with at least one risk-factor heading or body mentioning tariffs or trade policy.

```sql
SELECT COUNT(DISTINCT accession) AS filings_with_tariff_or_trade_policy FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ~* '(tariff|trade polic)'
```

error: None

## R1/A/2  auto=WRONG  no answer

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: null  unit: None

notes: None

```sql
None
```

error: None

## R1/B/0  auto=WRONG  got 195, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 195  unit: 10-K filings

notes: Counted distinct accessions with at least one factor whose heading or body mentions tariff or closely related trade-policy language. The table currently contains 202 distinct filings, rather than the 204 described in its catalog note; keyword matching is an approximation of the semantic criterion.

```sql
WITH filing_hits AS (SELECT accession, bool_or((heading || ' ' || body) ~* '\m(tariff\w*|trade polic\w*|trade war\w*|trade restriction\w*|trade barrier\w*|trade agreement\w*|import quota\w*|export control\w*|customs dut\w*)\M') AS hit FROM labels.risk_factors_pilot GROUP BY accession) SELECT count(*) FILTER (WHERE hit) AS hit_filings FROM filing_hits;
```

error: None

## R1/B/1  auto=WRONG  got 195, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 195  unit: 10-K filings

notes: Counted distinct filings whose risk-factor heading or body explicitly mentions tariffs or the specified trade-policy terms. The table contains risk factors for 202 distinct filings; this keyword-based count does not capture indirect references.

```sql
SELECT COUNT(DISTINCT accession) FILTER (WHERE (coalesce(heading,'') || ' ' || coalesce(body,'')) ~* '\mtariff(s)?\M|\mtrade policy\M|\mtrade war\M|\mtrade restriction(s)?\M|\mimport dut(y|ies)\M|\mcustoms dut(y|ies)\M') AS matching_10ks FROM labels.risk_factors_pilot
```

error: None

## R2/A/0  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-Ks

notes: Counted distinct filings with at least one factor whose heading or body mentions “artificial intelligence” or standalone “AI” (case-insensitive). Keyword-based identification may include incidental AI mentions.

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE heading ILIKE '%artificial intelligence%' OR body ILIKE '%artificial intelligence%' OR heading ~* '\mAI\M' OR body ~* '\mAI\M';
```

error: None

## R2/A/1  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Counted distinct filings with at least one risk-factor heading or body mentioning the phrase “artificial intelligence” or the standalone acronym “AI.” This is a keyword-based measure of relevance.

```sql
SELECT COUNT(DISTINCT accession)
FROM labels.risk_factors_pilot
WHERE (heading || ' ' || body) ILIKE '%artificial intelligence%'
   OR (heading || ' ' || body) ~* '\mAI\M';
```

error: None

## R2/A/2  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-Ks

notes: Counted distinct filings with at least one risk-factor heading or body mentioning artificial intelligence or common AI terms/acronyms (AI, GenAI, machine learning, large language model, or LLM). This is a text-based screen, so incidental mentions may be included.

```sql
SELECT count(DISTINCT accession) FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ILIKE '%artificial intelligence%' OR (heading || ' ' || body) ~* '\m(AI|GenAI|machine learning|large language model|LLM)\M';
```

error: None

## R2/B/0  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Keyword-based count: a filing qualifies if any risk-factor heading or body mentions standalone “AI” or one of the listed related terms. This may include incidental mentions and is not a manual relevance classification.

```sql
SELECT count(DISTINCT accession) AS filings
FROM labels.risk_factors_pilot
WHERE (coalesce(heading, '') || ' ' || coalesce(body, '')) ~* '\m(ai|artificial intelligence|machine learning|generative ai|large language model|llm)\M';
```

error: None

## R2/B/2  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Counted distinct filings with at least one risk-factor heading or body matching these AI-related terms. This is a text-based keyword count, so it may miss differently worded AI risks or include incidental mentions.

```sql
WITH filing_ai AS (
  SELECT accession
  FROM labels.risk_factors_pilot
  WHERE concat_ws(' ', heading, body) ~* '(artificial intelligence|\mAI\M|machine learning|large language model|generative AI)'
  GROUP BY accession
)
SELECT COUNT(*) AS filings_with_ai_related_risk_factor
FROM filing_ai;
```

error: None

## R3/A/0  auto=WRONG  got ['AIZ', 'APO', 'BBSI', 'CNO'], want ['AIZ', 'CNO']

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve adequacy or reinsurance on policies they write)? Answer with a list of tickers.

value: ["AIZ", "APO", "BBSI", "CNO"]  unit: tickers

notes: Included companies with underwriting-related exposure on insurance they issue or administer: claims/catastrophe and reserve risks, or reinsurance. Excluded generic corporate insurance coverage and unrelated uses of terms such as loan underwriting.

```sql
SELECT DISTINCT ticker FROM labels.risk_factors_pilot WHERE (ticker = 'AIZ' AND (heading || ' ' || body) ~* '(catastrophe.{0,80}loss|claims losses|reserves for claims|reinsurance.*loss)') OR (ticker = 'APO' AND (heading || ' ' || body) ~* '(insurance.*reinsurance|reinsurers|ced(e|ing).*risk)') OR (ticker = 'BBSI' AND (heading || ' ' || body) ~* '(workers.? compensation claims|policies issued|wholly owned insurance companies)') OR (ticker = 'CNO' AND (heading || ' ' || body) ~* '(insurance products.*inadequate|premium rates.*adequate|reinsurance agreements)') ORDER BY ticker;
```

error: None

## R3/B/2  auto=WRONG  no answer

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve adequacy or reinsurance on policies they write)? Answer with a list of tickers.

value: null  unit: None

notes: None

```sql
None
```

error: None

## R6/A/1  auto=WRONG  got 9, want 12

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market regulation (rate cases, utility commissions, FERC)?

value: 9  unit: 10-K filings

notes: Counted distinct filings with at least one risk factor directly addressing utility rates/rate cases or regulation of energy-market rules and commissions. The classification is based on reviewing factor headings and text; generic environmental rules or permitting risks alone were not counted.

```sql
SELECT count(DISTINCT accession) AS filing_count FROM labels.risk_factors_pilot WHERE sector='Utilities' AND ((ticker='CWT' AND ordinal=1) OR (ticker='EVRG' AND ordinal=1) OR (ticker='EXC' AND ordinal=2) OR (ticker='GNE' AND ordinal=2) OR (ticker='HZN' AND ordinal=2) OR (ticker='NJR' AND ordinal=12) OR (ticker='PCG' AND ordinal=5) OR (ticker='SO' AND ordinal=1) OR (ticker='VST' AND ordinal IN (7,29)))
```

error: None

## R6/B/2  auto=WRONG  got 10, want 12

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market regulation (rate cases, utility commissions, FERC)?

value: 10  unit: 10-K filings

notes: Counted a filing when at least one risk factor specifically addressed utility rate-setting/commission oversight or energy-market regulation (including rate cases, regulatory outcomes, PURPA, or wholesale/retail power-market rules). This is a semantic screen of the pilot text; generic environmental or other regulatory risks alone were not counted.

```sql
SELECT COUNT(DISTINCT accession) AS qualifying_10k_filings FROM labels.risk_factors_pilot WHERE sector = 'Utilities' AND ticker IN ('CWT','EVRG','EXC','GNE','HZN','NJR','ORA','PCG','SO','VST');
```

error: None

## R7/A/0  auto=WRONG  got 14, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 14  unit: 10-K filings

notes: Counts distinct filings with a risk factor explicitly addressing shareholder/stockholder activism or dissident activity, including proxy/governance proposals tied to activist investors. This is a text-based semantic screen of the pilot sample.

```sql
SELECT COUNT(DISTINCT accession) AS filing_count FROM labels.risk_factors_pilot WHERE heading ~* '(shareholder|stockholder).*(activis|activist)|(activis|activist).*(shareholder|stockholder)|dissident shareholder' OR ((heading ~* 'proxy contest|governance change proposal|unsolicited takeover proposal') AND (heading || ' ' || body) ~* 'activist investor') OR (heading ~* 'actions or proposals from stockholders' AND body ~* 'activist stockholders')
```

error: None

## R7/A/1  auto=WRONG  got 12, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 12  unit: 10-K filings

notes: Counts distinct sampled filings with a risk-factor heading explicitly linking shareholder/stockholder activism (including dissident shareholder activity); a heading-based keyword definition of “about shareholder activism.”

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE heading ~* '(shareholder|stockholder|shareowner).{0,80}(activis|activist)|(activis|activist).{0,80}(shareholder|stockholder|shareowner)|dissident shareholder|dissident stockholder';
```

error: None

## R7/A/2  auto=WRONG  got 12, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 12  unit: 10-Ks

notes: Counted distinct filings whose risk-factor heading explicitly connects shareholder/stockholder activity with activism or dissident activity; this is a text-based classification.

```sql
SELECT count(DISTINCT accession) AS ten_k_count FROM labels.risk_factors_pilot WHERE heading ~* '(shareholder|stockholder).{0,80}(activis|dissident)|(activis|dissident).{0,80}(shareholder|stockholder)'
```

error: None

