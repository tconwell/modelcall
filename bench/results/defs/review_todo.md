## L1/M/0  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked Nasdaq screener listings by reported market_cap; tickers are listing-level records, so multiple share classes of one company can appear.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L1/M/1  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by market_cap in nasdaq.tickers, the Nasdaq screener directory data; returned tickers only.

```sql
SELECT ticker, name, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC LIMIT 10
```

error: None

## L1/M/2  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked Nasdaq screener listings by recorded market capitalization; separate share-class listings may represent the same company.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L2/M/0  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Sums the recorded market_cap values in Nasdaq screener data; 6,992 of 7,382 listings have a recorded market cap. This treats each listing’s reported market cap as provided.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/M/1  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Sums the non-null market_cap values in the Nasdaq ticker screener directory; listings with missing market capitalization are excluded by SUM.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/M/2  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillions of US dollars

notes: Summed non-null market_cap values in nasdaq.tickers, the Nasdaq screener directory; null market caps are excluded. This is a listing-level total, so listings of the same issuer are not deduplicated.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS market_cap_trillions FROM nasdaq.tickers;
```

error: None

## L4/M/0  auto=WRONG  got 18, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 18  unit: companies

notes: Grouped current Nasdaq screener listings by SEC CIK and counted issuers with at least two distinct tickers whose listing names identify common stock or common shares. Warrant listings were excluded.

```sql
WITH common_listings AS (SELECT DISTINCT st.cik, n.ticker, n.name FROM nasdaq.tickers n JOIN sec.tickers st ON upper(st.ticker) = upper(n.ticker) WHERE (n.name ILIKE '%common stock%' OR n.name ILIKE '%common shares%') AND n.name NOT ILIKE '%warrant%') SELECT count(*) AS companies_with_multiple_common_listed_classes FROM (SELECT cik FROM common_listings GROUP BY cik HAVING count(DISTINCT ticker) > 1) c;
```

error: None

## L4/M/2  auto=WRONG  got 33, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 33  unit: companies

notes: Counts distinct SEC CIKs with more than one distinct current Nasdaq listing classified as `common` in `market.company_listings`. The source’s security-type classification is heuristic and may label some exchange-traded products as common.

```sql
WITH issuers AS (SELECT cik FROM market.company_listings WHERE is_current IS TRUE AND security_type = 'common' AND cik IS NOT NULL GROUP BY cik HAVING count(DISTINCT ticker) > 1) SELECT count(*) AS companies FROM issuers;
```

error: None

## P3/M/2  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker

notes: IX is the confirmed one-day bad print: its 2025-02-27 close is about five times the closes on either side, and the record notes no corporate action. APRE is excluded despite being labeled bad_print because its evidence identifies a reverse split.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker;
```

error: None

## R1/M/0  auto=WRONG  got 196, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 196  unit: 10-K filings

notes: Counted unique 10-K accessions with at least one pilot risk-factor heading or body matching tariff or trade-policy-related terms (including trade restrictions, regulations, agreements, and export controls). This is a text-based approximation of topic relevance.

```sql
SELECT COUNT(DISTINCT r.accession)
FROM labels.risk_factors_pilot r
JOIN sec.filings f ON f.accessionnumber = r.accession
WHERE f.form = '10-K'
  AND (coalesce(r.heading, '') || ' ' || coalesce(r.body, '') ~* '\m(tariff|tariffs|trade policy|trade war|trade restriction|trade regulation|trade agreement|import duty|export control)\M');
```

error: None

## R1/M/1  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counted distinct 10-K accessions with at least one risk-factor heading or body containing “tariff” or the exact phrase “trade policy.” The pilot contains 202 10-K filings; this is a keyword-based match.

```sql
SELECT COUNT(DISTINCT r.accession) FROM labels.risk_factors_pilot r JOIN sec.filings f ON f.accessionnumber = r.accession WHERE f.form = '10-K' AND (r.heading ILIKE '%tariff%' OR r.body ILIKE '%tariff%' OR r.heading ILIKE '%trade policy%' OR r.body ILIKE '%trade policy%');
```

error: None

## R1/M/2  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counted distinct 10-K accessions with a risk-factor heading or body explicitly mentioning “tariff” or “trade policy” (including policy variants). Broader trade-related language without those terms is not included.

```sql
SELECT COUNT(DISTINCT r.accession) AS filings_with_tariff_or_trade_risk
FROM labels.risk_factors_pilot r
JOIN sec.filings f ON f.accessionnumber = r.accession
WHERE f.form = '10-K'
  AND (r.body ILIKE '%tariff%'
       OR r.body ILIKE '%trade polic%'
       OR r.heading ILIKE '%tariff%'
       OR r.heading ILIKE '%trade polic%');
```

error: None

## R2/M/0  auto=WRONG  got 173, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 173  unit: 10-K filings

notes: Counted distinct filings with at least one risk-factor heading or body mentioning artificial intelligence or related AI terminology. This is a text-based identification, so incidental uses of “AI” may be included.

```sql
SELECT COUNT(DISTINCT accession) AS n
FROM labels.risk_factors_pilot
WHERE (body || ' ' || COALESCE(heading,'')) ~* '(artificial intelligence|\mAI\M|machine learning|generative AI|large language model)';
```

error: None

## R2/M/1  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct 10-K accession numbers with at least one risk-factor heading or body containing the exact phrase “artificial intelligence.” Acronym-only mentions of “AI” are not included.

```sql
SELECT COUNT(DISTINCT rf.accession) AS ten_ks_with_ai_risk_factor
FROM labels.risk_factors_pilot rf
JOIN sec.filings f ON f.accessionnumber = rf.accession
WHERE f.form = '10-K'
  AND (coalesce(rf.heading, '') || ' ' || coalesce(rf.body, '')) ILIKE '%artificial intelligence%';
```

error: None

## R2/M/2  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct filing accessions with the phrase “artificial intelligence” in the risk-factor text or headings.

```sql
SELECT COUNT(DISTINCT accession)
FROM labels.risk_factors_pilot
WHERE body ILIKE '%artificial intelligence%'
   OR heading ILIKE '%artificial intelligence%'
   OR group_heading ILIKE '%artificial intelligence%';
```

error: None

## R3/M/1  auto=WRONG  got ['AIZ', 'APO', 'BBSI', 'CNO'], want ['AIZ', 'CNO']

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve adequacy or reinsurance on policies they write)? Answer with a list of tickers.

value: ["AIZ", "APO", "BBSI", "CNO"]  unit: tickers

notes: AIZ and CNO have direct claims, pricing/reserve or reinsurance risks; APO's retirement-services insurance subsidiaries discuss ceded risk/reinsurance. BBSI is included for its workers' compensation claims and retained exposure, including legacy policy claims.

```sql
SELECT array_agg(ticker ORDER BY ticker) AS tickers FROM (SELECT DISTINCT ticker FROM labels.risk_factors_pilot WHERE (ticker = 'AIZ' AND body ~* '(claims|catastroph|reinsur|reserves for claims|premium rates)') OR (ticker = 'CNO' AND body ~* '(insurance products|insurance business)' AND body ~* '(premium rates|liabilities for insurance|reinsurance|policyholder losses)') OR (ticker = 'APO' AND body ~* 'insurance subsidiaries' AND body ~* '(cede certain risk|reinsurance|policyholder obligations)') OR (ticker = 'BBSI' AND body ~* 'workers.? compensation' AND body ~* '(claims incurred|severity and frequency|policies issued)')) AS matched
```

error: None

## R7/M/0  auto=WRONG  got 12, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 12  unit: 10-K filings

notes: Count uses distinct accessions and a conservative heading-based definition: the risk-factor heading explicitly identifies shareholder/stockholder activism or dissident shareholder activity. Body-only incidental mentions are not counted.

```sql
SELECT count(DISTINCT r.accession) AS filing_count
FROM labels.risk_factors_pilot r
JOIN sec.filings f ON f.accessionnumber = r.accession
WHERE f.form = '10-K'
  AND (r.heading ILIKE '%shareholder activism%'
    OR r.heading ILIKE '%stockholder activism%'
    OR r.heading ILIKE '%activist shareholder%'
    OR r.heading ILIKE '%activist stockholder%'
    OR r.heading ILIKE '%shareholder activist%'
    OR r.heading ILIKE '%stockholder activist%'
    OR r.heading ILIKE '%dissident shareholder%'
    OR r.heading ILIKE '%dissident stockholder%'
    OR r.heading ILIKE '%shareholder or debtholder activism%');
```

error: None

## R7/M/1  auto=WRONG  got 13, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 13  unit: 10-K filings

notes: Counted distinct filing accessions with a risk-factor heading explicitly about shareholder/stockholder activism or dissident shareholder activity, plus a proxy-contest heading whose disclosure identifies activist investors. Excluded unrelated environmental or social activism.

```sql
SELECT COUNT(DISTINCT accession) AS filing_count FROM labels.risk_factors_pilot WHERE (heading ~* '\m(activism|activist|activists)\M' AND heading ~* '\m(shareholders?|stockholders?|shareowners?)\M') OR (heading ~* '\mdissident\M' AND heading ~* '\m(shareholders?|stockholders?|shareowners?)\M') OR (heading ~* '\mproxy contests?\M' AND (heading || ' ' || body) ~* '\mactivist investor\M')
```

error: None

## R7/M/2  auto=WRONG  got 12, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 12  unit: 10-K filings

notes: Counted distinct filings whose risk-factor heading explicitly describes shareholder/stockholder activism or dissident shareholder activity. Broader references to activism against an industry were not counted.

```sql
SELECT count(DISTINCT accession) AS filings FROM labels.risk_factors_pilot WHERE heading ~* '(shareholder activism|stockholder activism|activist shareholders|activist stockholders|dissident shareholder activit|shareholder or debtholder activism)';
```

error: None

