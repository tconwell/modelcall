## L1/A0/0  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by market_cap in the Nasdaq screener table; ties are ordered by ticker.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L1/A0/1  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by market_cap in nasdaq.tickers. Share-class listings (GOOGL and GOOG) are separate screener entries.

```sql
SELECT ticker, name, market_cap FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC LIMIT 10;
```

error: None

## L1/A0/2  auto=WRONG  got ['AAPL', 'AMZN', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM'], want ['AAPL', 'AMZN', 'AVGO', 'GOOGL', 'META', 'MSFT', 'NVDA', 'SPCX', 'TSLA', 'TSM']

Q: Which ten companies have the largest market capitalization in the Nasdaq screener data? Answer with a list of their tickers.

value: ["AAPL", "MSFT", "NVDA", "GOOGL", "GOOG", "AMZN", "TSM", "SPCX", "TSLA", "META"]  unit: tickers

notes: Ranked by market_cap in the Nasdaq screener table; ties are ordered alphabetically by ticker.

```sql
SELECT ticker FROM nasdaq.tickers WHERE market_cap IS NOT NULL ORDER BY market_cap DESC, ticker ASC LIMIT 10;
```

error: None

## L2/A0/0  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Summed the market_cap values for all 7,382 rows in nasdaq.tickers; 390 rows have NULL market_cap and are excluded by SUM.

```sql
SELECT SUM(market_cap) / 1000000000000::numeric AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/A0/1  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillions of US dollars

notes: Summed market_cap across all 7,382 Nasdaq screener rows; 390 rows have no market_cap and are excluded by SUM.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_trillions_usd FROM nasdaq.tickers;
```

error: None

## L2/A0/2  auto=WRONG  got 101.479, want 92.4483

Q: What is the total market capitalization of all companies listed in the Nasdaq screener data, in trillions of US dollars?

value: 101.479224765054  unit: trillion US dollars

notes: Summed non-NULL market_cap values across nasdaq.tickers (the Nasdaq screener data); 390 of 7,382 rows have no market-cap value and are excluded.

```sql
SELECT SUM(market_cap) / 1000000000000.0 AS total_market_cap_usd_trillions FROM nasdaq.tickers
```

error: None

## L4/A0/0  auto=WRONG  got 18, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 18  unit: companies

notes: Counted distinct issuers with multiple screener tickers identified as common-stock/share classes, including class-labeled listings and repeated issuer names for common equity. Excluded repeated listings identified as notes, warrants, preferred securities, units, depositary securities, or rights.

```sql
WITH class_equities AS (SELECT ticker, regexp_replace(name, '(?i)\s+class\s+[a-z](\s+common stock|\s+common shares)?', '', 'g') AS company FROM nasdaq.tickers WHERE name ~* 'class\s+[a-z].*common (stock|shares)'), class_multiclass AS (SELECT company FROM class_equities GROUP BY company HAVING COUNT(DISTINCT ticker) > 1), duplicate_equities AS (SELECT name AS company FROM nasdaq.tickers GROUP BY name HAVING COUNT(*) > 1 AND name !~* '(notes|warrant|preferred|units|depositary|right)') SELECT COUNT(DISTINCT company) AS companies FROM (SELECT company FROM class_multiclass UNION SELECT company FROM duplicate_equities) x
```

error: None

## L4/A0/1  auto=WRONG  got 6, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 6  unit: companies

notes: Counted screener company names with multiple distinct tickers, excluding entries identified as notes, warrants, or preferred limited partnership units.

```sql
SELECT COUNT(*) AS companies_with_multiple_common_stock_classes FROM (SELECT name FROM nasdaq.tickers WHERE name IS NOT NULL GROUP BY name HAVING COUNT(DISTINCT ticker) > 1 AND bool_and(name NOT ILIKE '%Senior Notes%' AND name NOT ILIKE '%Warrant%' AND name NOT ILIKE '%Preferred Limited Partnership Units%')) s;
```

error: None

## L4/A0/2  auto=WRONG  got 6, want 29

Q: How many companies have more than one class of common stock currently listed in the Nasdaq screener data?

value: 6  unit: companies

notes: Counted distinct Nasdaq screener tickers per company name, retaining listings identified as common stock in market.securities.

```sql
SELECT count(*) AS companies_with_multiple_common_classes FROM (SELECT t.name FROM nasdaq.tickers t JOIN market.securities s ON s.ticker = t.ticker AND s.security_type = 'common' WHERE t.name IS NOT NULL GROUP BY t.name HAVING count(DISTINCT t.ticker) > 1) x;
```

error: None

## L5/A0/0  auto=WRONG  no answer

Q: Which company has the most separate securities listed in the Nasdaq screener data? Give the ticker of its common stock.

value: null  unit: None

notes: None

```sql
None
```

error: None

## P3/A0/0  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker

notes: APRE is also labeled bad_print, but its evidence attributes the one-day discontinuity to a reverse-split basis change, so it is excluded. IX is explicitly described as a one-close anomaly with no corporate action.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker;
```

error: None

## P3/A0/1  auto=WRONG  got ['IX'], want ['APRE', 'IX']

Q: Which confirmed price breaks in market.price_breaks are one-day bad prints rather than unadjusted corporate actions? Answer with a list of tickers.

value: ["IX"]  unit: ticker

notes: APRE is also tagged bad_print, but its evidence attributes the discontinuity to a reverse split; IX is the confirmed one-day anomaly explicitly noted as having no corporate action.

```sql
SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' AND evidence ILIKE '%no corporate action%' ORDER BY ticker
```

error: None

## R1/A0/0  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counts distinct accessions with at least one risk-factor heading or body mentioning tariffs or trade policy/policies (case-insensitive keyword match).

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ~* '(tariff|trade[ -]polic)'
```

error: None

## R1/A0/1  auto=WRONG  got 194, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 194  unit: 10-K filings

notes: Counted distinct accessions with a risk-factor heading or body containing one of these tariff/trade-policy terms. The pilot table has 202 distinct accessions; this is a keyword-based measure, so it may miss discussion phrased differently.

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ~* '\m(tariff|tariffs|trade policy|trade policies|trade war|trade restriction|trade barrier|import duty|export control)\M';
```

error: None

## R1/A0/2  auto=WRONG  got 195, want 125

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about tariffs or trade policy?

value: 195  unit: 10-K filings

notes: Counted distinct accessions with at least one risk-factor heading or body mentioning tariffs, trade policy/war/restrictions/barriers, or import/customs duties. The pilot contains 202 distinct accessions.

```sql
SELECT COUNT(DISTINCT accession) AS filings_with_tariff_trade_risk
FROM labels.risk_factors_pilot
WHERE body ~* '\m(tariff|tariffs|trade policy|trade war|trade restrictions|trade barrier|import duty|customs duty)\M'
   OR heading ~* '\m(tariff|tariffs|trade policy|trade war|trade restrictions|trade barrier|import duty|customs duty)\M';
```

error: None

## R2/A0/0  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct accessions with at least one risk-factor heading or body containing the phrase “artificial intelligence”; the pilot table has no form column, so I rely on the prompt’s description that its filings are 10-Ks.

```sql
SELECT COUNT(DISTINCT accession) AS filings FROM labels.risk_factors_pilot WHERE heading ILIKE '%artificial intelligence%' OR body ILIKE '%artificial intelligence%'
```

error: None

## R2/A0/1  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct filings with at least one risk-factor heading or body explicitly mentioning “artificial intelligence.”

```sql
SELECT COUNT(DISTINCT accession) FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ILIKE '%artificial intelligence%';
```

error: None

## R2/A0/2  auto=WRONG  got 144, want 92

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have at least one risk factor about artificial intelligence?

value: 144  unit: 10-K filings

notes: Counted distinct 10-K accessions with the exact phrase “artificial intelligence” in a risk-factor heading or body.

```sql
SELECT COUNT(DISTINCT accession) AS ten_ks
FROM labels.risk_factors_pilot
WHERE concat_ws(' ', heading, body) ILIKE '%artificial intelligence%';
```

error: None

## R6/A0/0  auto=WRONG  got 10, want 12

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market regulation (rate cases, utility commissions, FERC)?

value: 10  unit: 10-K filings

notes: Counted distinct sample filings with a risk factor addressing utility rates/commissions or regulation of energy-market participation (including PURPA qualifying-facility status). Excluded generic regulatory, environmental, and commodity-price risks not specifically about rates or energy-market regulation.

```sql
WITH topic_filings AS (SELECT DISTINCT ticker, accession FROM labels.risk_factors_pilot WHERE sector ILIKE '%Utilities%' AND ticker IN ('CWT','EVRG','EXC','GNE','HZN','NJR','ORA','PCG','SO','VST') AND ((ticker = 'CWT' AND (heading || ' ' || body) ~* 'public utility commissions') OR (ticker = 'EVRG' AND (heading || ' ' || body) ~* 'FERC.*KCC.*MPSC|prices are established by regulators') OR (ticker = 'EXC' AND (heading || ' ' || body) ~* 'rate cases.*regulatory approval') OR (ticker = 'GNE' AND (heading || ' ' || body) ~* 'licenses from public utility commissions') OR (ticker = 'HZN' AND (heading || ' ' || body) ~* 'utility commissions') OR (ticker = 'NJR' AND (heading || ' ' || body) ~* 'tariff rates.*charge customers') OR (ticker = 'ORA' AND (heading || ' ' || body) ~* 'qualifying facility status under PURPA') OR (ticker = 'PCG' AND (heading || ' ' || body) ~* 'ratemaking and cost recovery proceedings') OR (ticker = 'SO' AND (heading || ' ' || body) ~* 'regulation, including with respect to rates') OR (ticker = 'VST' AND (heading || ' ' || body) ~* 'interference in the wholesale and retail power markets'))) SELECT count(*) AS qualifying_10ks FROM topic_filings
```

error: None

## R7/A0/0  auto=WRONG  got 29, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 29  unit: 10-K filings

notes: Counted distinct filing accessions with explicit shareholder/stockholder activism wording or closely related terms such as activist or dissident shareholders, stockholders, or investors.

```sql
SELECT COUNT(DISTINCT accession) AS filings FROM labels.risk_factors_pilot WHERE (heading || ' ' || body) ~* '(shareholder activism|stockholder activism|activist shareholders?|activist stockholders?|activist investors?|dissident shareholders?|shareholders? who are activist|activism by shareholders?|activism by stockholders?|shareholders? activism efforts|activist shareholder proposals?)'
```

error: None

## R7/A0/1  auto=WRONG  got 12, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 12  unit: 10-K filings

notes: Counted distinct 10-K accessions with a risk-factor heading specifically about shareholder/stockholder activism or dissident shareholder activity; incidental mentions in unrelated risk factors were not counted.

```sql
SELECT COUNT(DISTINCT accession) AS filing_count FROM labels.risk_factors_pilot WHERE heading ~* '(stockholder|shareholder|shareowner|dissident).{0,80}(activis|activist|dissident)|(activis|activist).{0,80}(stockholder|shareholder|shareowner)|dissident shareholder activities';
```

error: None

## R7/A0/2  auto=WRONG  got 9, want 17

Q: labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks have a risk factor about shareholder activism?

value: 9  unit: 10-Ks

notes: Counted distinct accessions whose risk-factor heading directly describes shareholder activism or closely related activist-shareholder/proxy-contest activity. This excludes incidental mentions in body text and general anti-takeover provisions.

```sql
SELECT COUNT(DISTINCT accession) AS ten_ks FROM labels.risk_factors_pilot WHERE heading ~* '(shareholder activism|shareholder.*activist|activist shareholders|dissident shareholder|proxy contests and resulting litigation|shareholder or debtholder activism)';
```

error: None

