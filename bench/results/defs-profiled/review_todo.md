## J5/MP/2  auto=WRONG  no answer

Q: What was NVIDIA's (NVDA) annualized volatility on the two-year weekly window as of the end of October 2026, in percent?

value: null  unit: None

notes: None

```sql
None
```

error: None

## L1/MP/0  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked Nasdaq screener ticker records by reported market_cap (whole currency units), descending; ticker breaks ties. GOOGL and GOOG appear separately because the ranking is by ticker.

```sql
SELECT ticker, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L1/MP/1  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by reported market_cap in nasdaq.tickers. Tickers are listings, so multiple share classes of a company can appear separately.

```sql
SELECT ticker, market_cap
FROM nasdaq.tickers
WHERE market_cap IS NOT NULL
ORDER BY market_cap DESC, ticker
LIMIT 10;
```

error: None

## L1/MP/2  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by market_cap in the Nasdaq screener directory; ties, if any, are ordered by ticker.

```sql
SELECT ticker, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L2/MP/0  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Summed the reported market_cap values across all Nasdaq screener ticker rows; NULL market caps are naturally excluded, and values are stored in whole currency units rather than billions or millions.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions FROM nasdaq.tickers;
```

error: None

## L2/MP/1  auto=WRONG  got 101.48, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.48  unit: trillion US dollars

notes: Summed the reported market_cap values for all Nasdaq screener ticker rows; NULL market caps are excluded by SUM. The result is rounded to two decimal places.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_usd_trillions FROM nasdaq.tickers
```

error: None

## L2/MP/2  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillions of US dollars

notes: Summed non-NULL market_cap values for all 7,382 Nasdaq screener ticker rows (6,992 have a reported value). This treats the screener market_cap amounts as USD; the catalog describes them as whole currency units but does not explicitly specify currency.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L4/MP/0  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counted SEC issuers with more than one Nasdaq-matched listing categorized as common in market.company_listings. This is the database’s available proxy for multiple common-stock classes; the listing category is inferred and does not independently verify each security’s legal share class. The view’s is_current flag indicates source-record freshness, not whether a security is actively trading.

```sql
SELECT count(*) AS companies FROM (SELECT cik FROM market.company_listings WHERE security_type = 'common' GROUP BY cik HAVING count(*) > 1) s
```

error: None

## L4/MP/2  auto=WRONG  got 20, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 20  unit: companies

notes: Counted distinct issuer names in the Nasdaq screener directory with more than one listed common-stock ticker; descriptions for warrants and other non-common instruments were excluded. Six qualifying common-stock tickers lack a company_profile row, but none are part of a repeated issuer group in the screener data.

```sql
WITH common_equity AS (
  SELECT t.ticker, p.company_name
  FROM nasdaq.tickers AS t
  JOIN nasdaq.company_profile AS p ON p.ticker = t.ticker
  WHERE t.name ILIKE '%common stock%'
    AND t.name !~* '(warrant|right|unit|note|preferred|depositary|purchase agreement)'
)
SELECT count(*) AS company_count
FROM (
  SELECT company_name
  FROM common_equity
  GROUP BY company_name
  HAVING count(DISTINCT ticker) > 1
) AS multi_class_companies;
```

error: None

## L8/MP/1  auto=WRONG  not a number: ['GOOG: 3.4029792', 'GOOGL: 3.42867366']

Q: What is Alphabet's market capitalization in the Nasdaq screener data, in trillions of US dollars?

value: ["GOOG: 3.4029792", "GOOGL: 3.42867366"]  unit: trillions of US dollars

notes: The Nasdaq screener data has separate rows for Alphabet’s Class C (GOOG) and Class A (GOOGL), with slightly different reported market caps. The dataset does not provide one consolidated issuer-level value.

```sql
SELECT ticker, market_cap / 1000000000000.0 AS market_cap_trillions_usd FROM nasdaq.tickers WHERE ticker IN ('GOOG','GOOGL') ORDER BY ticker;
```

error: None

## P3/MP/0  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker

notes: IX is the confirmed one-day bad print: its evidence says one close was about five times the neighboring closes and notes no corporate action. APRE is also labeled confirmed/bad_print, but its evidence attributes the discontinuity to a 1-for-20 reverse split, so it is excluded as a corporate-action basis issue.

```sql
SELECT DISTINCT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker;
```

error: None

## P3/MP/1  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker symbols

notes: IX is the confirmed one-day bad print: its evidence describes an isolated close about five times adjacent closes and says there was no corporate action. APRE is excluded because, despite its bad_print label, its evidence identifies a 1-for-20 reverse split.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence !~* '(split|spin.off|effected a)' ORDER BY ticker
```

error: None

## P3/MP/2  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker

notes: APRE is also labeled a confirmed bad_print, but its evidence identifies a 1-for-20 reverse split and an old-basis close. IX is the confirmed one-day anomalous close with no corporate action.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker
```

error: None

## R1/MP/0  auto=WRONG  got 195, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 195  unit: 10-K filings

notes: Counted distinct accessions with a risk-factor heading or body containing tariff/trade-policy-related terms. This is a keyword-based interpretation of “about tariffs or trade policy,” not a manual semantic review.

```sql
SELECT COUNT(DISTINCT accession) AS filing_count
FROM labels.risk_factors_pilot
WHERE (heading || ' ' || body) ILIKE ANY (ARRAY[
  '%tariff%', '%trade polic%', '%trade war%', '%trade restriction%', '%trade barrier%', '%import dut%', '%customs dut%', '%trade sanction%', '%trade embargo%', '%protectionis%'
]);
```

error: None

## R1/MP/1  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counted distinct filing accessions with a risk-factor heading or body mentioning “tariff” or “trade polic” (covers policy/policies). This is a text-match estimate of topical relevance.

```sql
SELECT COUNT(DISTINCT accession) AS ten_ks_with_tariff_or_trade_policy_risk FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ILIKE '%tariff%' OR (heading || ' ' || body) ILIKE '%trade polic%'
```

error: None

## R1/MP/2  auto=WRONG  got 195, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 195  unit: 10-K filings

notes: Keyword-based count across distinct accessions, matching tariff mentions and common trade-policy terms in either the risk-factor heading or body. The pilot contains 202 10-K filings; this approach may miss relevant disclosures phrased differently.

```sql
SELECT COUNT(DISTINCT accession)
FROM labels.risk_factors_pilot
WHERE heading ILIKE '%tariff%' OR body ILIKE '%tariff%'
   OR heading ~* '\m(trade policy|trade policies|trade war|trade wars|trade restriction|trade restrictions|trade regulation|trade regulations|trade barrier|trade barriers|trade agreement|trade agreements|protectionism|import dut(y|ies)|export control|trade protection)\M'
   OR body ~* '\m(trade policy|trade policies|trade war|trade wars|trade restriction|trade restrictions|trade regulation|trade regulations|trade barrier|trade barriers|trade agreement|trade agreements|protectionism|import dut(y|ies)|export control|trade protection)\M';
```

error: None

## R2/MP/0  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct filing accessions with at least one risk-factor heading or body explicitly containing “artificial intelligence.”

```sql
SELECT COUNT(DISTINCT accession) AS ten_ks_with_ai_risk_factor FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ILIKE '%artificial intelligence%'
```

error: None

## R2/MP/1  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Counted distinct filing accessions with at least one risk-factor heading or body mentioning “artificial intelligence” or standalone “AI” (case-insensitive). This is a text-based proxy for topical relevance.

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE heading ILIKE '%artificial intelligence%' OR body ILIKE '%artificial intelligence%' OR heading ~* '\mAI\M' OR body ~* '\mAI\M';
```

error: None

## R2/MP/2  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Counted distinct accessions with a risk-factor heading or body containing either the phrase “artificial intelligence” or standalone “AI” (case-insensitive). This is a text-search count, not a manual review of context.

```sql
SELECT COUNT(DISTINCT accession)
FROM labels.risk_factors_pilot
WHERE (heading || ' ' || body) ILIKE '%artificial intelligence%'
   OR (heading || ' ' || body) ~* '\mAI\M';
```

error: None

## R3/MP/2  auto=WRONG  got ['AIZ', 'APO', 'BBSI', 'CNO'], want ['AIZ', 'CNO']

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve adequacy or reinsurance on policies they write)? Answer with a list of tickers.

value: ["AIZ", "APO", "BBSI", "CNO"]  unit: tickers

notes: Matched the disclosures on catastrophe/claims losses, claim pricing or reserve adequacy, and reinsurance. BBSI is a borderline inclusion: its disclosure concerns retained workers’ compensation claims under its insured program rather than conventional carrier underwriting.

```sql
SELECT array_agg(DISTINCT ticker ORDER BY ticker) FROM labels.risk_factors_pilot WHERE (ticker = 'AIZ' AND ordinal IN (11, 14, 15, 25, 26)) OR (ticker = 'APO' AND ordinal IN (6, 26)) OR (ticker = 'BBSI' AND ordinal = 2) OR (ticker = 'CNO' AND ordinal IN (7, 9, 11));
```

error: None

## R6/MP/0  auto=WRONG  got 10, want 12

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market regulation (rate cases, utility commissions, FERC)?

value: 10  unit: 10-K filings

notes: Counted distinct sample filings with at least one risk factor addressing utility rate-setting or recovery, utility-commission regulation, or regulation/interference in energy markets. This is a manual topic classification of the disclosure text; general environmental or permitting regulation alone was not counted.

```sql
SELECT count(DISTINCT accession) AS qualifying_10k_count FROM labels.risk_factors_pilot WHERE sector = 'Utilities' AND ticker = ANY (ARRAY['SO','NJR','PCG','EXC','HZN','ORA','GNE','CWT','VST','EVRG'])
```

error: None

## R7/MP/1  auto=WRONG  got 13, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 13  unit: 10-K filings

notes: Counted distinct accessions with an explicit shareholder/stockholder activism heading, or a risk factor explicitly about dissident/activist shareholder or stockholder activity. Topic classification is based on the extracted text.

```sql
SELECT count(DISTINCT accession) AS ten_ks_about_shareholder_activism FROM labels.risk_factors_pilot WHERE ((heading ILIKE '%activis%' AND (heading ILIKE '%shareholder%' OR heading ILIKE '%stockholder%')) OR (heading ILIKE '%dissident shareholder activit%') OR (heading ILIKE '%actions or proposals from stockholders%' AND body ILIKE '%activist stockholders%'))
```

error: None

