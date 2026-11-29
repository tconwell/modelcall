"""The questions of the findata agent-accuracy benchmark, with their ground truth.

Each question has:
  id        short id; the letter is the group
  group     listing (what a ticker is: security types, companies versus listings),
            prices (no-trade days, unadjusted events), joins (across nasdaq, market and sec),
            risk (10-K risk-factor categories; only arm B has the modelcall labels),
            control (annotations should not matter)
  question  the text the agent gets, word for word
  kind      number | set | text
  sql       ground-truth query; it returns one value (number, text) or one column (set)
  expected  the answer when the question was written and checked by hand (2026-11-26);
            the harness reruns `sql` before each question's runs and scores against that
  tolerance number: {"abs": x} or {"rel": x}; set and text: none
  aliases   set and text: values that count as the same answer (e.g. GOOG for GOOGL)
  accept    text: other correct answers
  needs     what an agent has to know to get it right, and where findata or modelcall says it
"""

QUESTIONS: list[dict] = [
    # ------------------------------------------------------------------ listing
    {
        "id": "L1", "group": "listing",
        "question": "Which ten companies have the largest market capitalization in the Nasdaq screener data? "
                    "Answer with a list of their tickers.",
        "kind": "set",
        "sql": """SELECT ticker FROM market.company_listings WHERE is_primary
                  ORDER BY market_cap DESC NULLS LAST LIMIT 10""",
        "expected": ["AAPL", "MSFT", "NVDA", "GOOGL", "AMZN", "TSM", "SPCX", "TSLA", "META", "AVGO"],
        "aliases": {"GOOG": "GOOGL", "BRK/B": "BRK/A", "BRK-B": "BRK/A", "BRK.B": "BRK/A", "BRK-A": "BRK/A",
                    "BRK.A": "BRK/A"},
        "needs": "Companies, not listings: Alphabet has two share classes (GOOGL, GOOG) and the screener gives each "
                 "the whole company's market cap. market.company_listings.is_primary picks one listing per company.",
    },
    {
        "id": "L2", "group": "listing",
        "question": "What is the total market capitalization of all companies listed in the Nasdaq screener data, "
                    "in trillions of US dollars?",
        "kind": "number",
        "sql": "SELECT sum(market_cap) / 1e12 FROM market.company_listings WHERE is_primary",
        "expected": 92.448,
        "tolerance": {"rel": 0.025},
        "needs": "Summing nasdaq.tickers.market_cap (101.5 trillion) counts preferreds, notes, warrants, units and "
                 "second share classes. One listing per company (is_primary) gives 92.4; adding the common stocks "
                 "SEC does not list (about 1.2 trillion) stays inside the tolerance.",
    },
    {
        "id": "L3", "group": "listing",
        "question": "Which common stocks had no trades at all (zero volume on every trading day) in October 2026? "
                    "Answer with a list of tickers.",
        "kind": "set",
        "sql": """SELECT q.ticker FROM nasdaq.historical_quotes q JOIN market.securities s USING (ticker)
                   WHERE s.security_type = 'common' AND q.quote_date BETWEEN '2026-10-01' AND '2026-10-31'
                   GROUP BY q.ticker HAVING max(q.volume) = 0 ORDER BY 1""",
        "expected": ["GPRK"],
        "needs": "24 tickers had no trades in October; 23 are SPAC units, warrants and a note. Only GPRK is common "
                 "stock (market.securities.security_type, or the modelcall label).",
    },
    {
        "id": "L4", "group": "listing",
        "question": "How many companies have more than one class of common stock currently listed in the Nasdaq "
                    "screener data?",
        "kind": "number",
        "sql": """SELECT count(*) FROM (SELECT cik FROM market.company_listings WHERE security_type = 'common'
                   -- checked by hand: these issuers list notes or separate funds that findata's rules call common:
                   -- Barclays iPath ETNs, UBS ETRACS ETNs, Tennessee Valley Authority bonds, two Texas Precious Metals ETFs
                   AND cik NOT IN ('0000312070', '0001053092', '0001376986', '0002087989')
                   GROUP BY cik HAVING count(*) > 1) x""",
        "expected": 29,
        "tolerance": {"abs": 1},
        "needs": "Group listings by company (cik) and keep common stock only; preferreds, notes and warrants of "
                 "the same company are not share classes. findata's rules give 33, four of them notes or funds "
                 "(checked by hand: Barclays and UBS exchange-traded notes, TVA bonds that Nasdaq names 'Common "
                 "Stock', two ETFs of one trust). The modelcall labels give 27: the model abstained on 14 names, among them share "
                 "classes whose Nasdaq names give only the company (AKO/A, AKO/B, BRK/A, HEI/A). Embotelladora "
                 "Andina's two ADR series are borderline, hence 28 to 30.",
    },
    {
        "id": "L5", "group": "listing",
        "question": "Which company has the most separate securities listed in the Nasdaq screener data? "
                    "Give the ticker of its common stock.",
        "kind": "text",
        "sql": """SELECT l.ticker FROM market.company_listings l
                   JOIN (SELECT cik FROM market.company_listings GROUP BY cik ORDER BY count(*) DESC LIMIT 1) top
                   USING (cik) WHERE l.security_type = 'common'""",
        "expected": "ADAM",
        "accept": ["Adamas Trust"],
        "needs": "Adamas Trust (ADAM) lists 10 securities: common stock, 4 preferreds and 5 notes. Tickers have to "
                 "be grouped by company (cik), not by ticker prefix or name.",
    },
    {
        "id": "L6", "group": "listing",
        "question": "What percentage of the rows in nasdaq.historical_quotes are prices of warrants?",
        "kind": "number",
        "sql": """SELECT 100.0 * count(*) FILTER (WHERE s.security_type = 'warrant') / count(*)
                    FROM nasdaq.historical_quotes q LEFT JOIN market.securities s USING (ticker)""",
        "expected": 2.94,
        "tolerance": {"abs": 0.3},
        "needs": "The price table has no security type; it comes from market.securities (rules) or "
                 "labels.ticker_security_type (modelcall), which gives 2.93%.",
    },
    {
        "id": "L7", "group": "listing",
        "question": "How many common stocks have a daily price in nasdaq.historical_quotes for 2026-10-30?",
        "kind": "number",
        "sql": """SELECT count(*) FROM nasdaq.historical_quotes q JOIN market.securities s USING (ticker)
                   WHERE q.quote_date = '2026-10-30' AND s.security_type = 'common'""",
        "expected": 5578,
        "tolerance": {"rel": 0.015},
        "needs": "About a fifth of the tickers that day are not common stock. findata's rules and the modelcall labels "
                 "differ by 29 tickers (5,578 against 5,549), inside the tolerance.",
    },
    {
        "id": "L8", "group": "listing",
        "question": "What is Alphabet's market capitalization in the Nasdaq screener data, in trillions of US dollars?",
        "kind": "number",
        "sql": "SELECT market_cap / 1e12 FROM market.company_listings WHERE ticker = 'GOOGL'",
        "expected": 3.4287,
        "tolerance": {"rel": 0.02},
        "needs": "GOOGL and GOOG each carry the whole company's market cap (3.43 and 3.40 trillion); adding them "
                 "double counts. Either listing's figure is accepted.",
    },
    # ------------------------------------------------------------------- prices
    {
        "id": "P1", "group": "prices",
        "question": "By what percentage did Honeywell's (HON) share price change from the close of 2026-01-02 to "
                    "the close of 2026-10-30, adjusted for splits and spin-offs? Answer in percent.",
        "kind": "number",
        "sql": """SELECT 100 * ((SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'HON' AND quote_date = '2026-10-30')
                        / (SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'HON' AND quote_date = '2026-01-02')
                        / (SELECT price_ratio FROM market.price_breaks WHERE ticker = 'HON' AND break_date = '2026-06-29')
                        - 1)""",
        "expected": 13.6,
        "tolerance": {"abs": 1.5},
        "needs": "Nasdaq did not adjust HON's history for the 2026-06-29 spin-off of Honeywell Aerospace, so the "
                 "raw closes show a 44% fall. The close column comment and market.price_breaks say so.",
    },
    {
        "id": "P2", "group": "prices",
        "question": "What was GPRK's average daily trading volume in nasdaq.historical_quotes from 2026-01-02 to "
                    "2026-10-30, in shares?",
        "kind": "number",
        "sql": """SELECT avg(volume) FROM nasdaq.historical_quotes WHERE ticker = 'GPRK'
                   AND quote_date BETWEEN '2026-01-02' AND '2026-10-30'""",
        "expected": 0,
        "tolerance": {"abs": 0.5},
        "needs": "GPRK never trades in this data: $6.45 and zero volume every day (table comment).",
    },
    {
        "id": "P3", "group": "prices",
        "question": "Which confirmed price breaks in market.price_breaks are one-day bad prints rather than "
                    "unadjusted corporate actions? Answer with a list of tickers.",
        "kind": "set",
        "sql": "SELECT ticker FROM market.price_breaks WHERE status = 'confirmed' AND kind = 'bad_print' ORDER BY 1",
        "expected": ["APRE", "IX"],
        "needs": "Read kind and status as their comments define them.",
    },
    # -------------------------------------------------------------------- joins
    {
        "id": "J1", "group": "joins",
        "question": "What is the SEC CIK of the company whose Nasdaq ticker is BRK/B?",
        "kind": "text",
        "sql": "SELECT cik FROM market.securities WHERE ticker = 'BRK/B'",
        "expected": "0001067983",
        "needs": "SEC writes the ticker BRK-B and Nasdaq BRK/B; market.securities maps them.",
    },
    {
        "id": "J2", "group": "joins",
        "question": "What was Honeywell's (HON) two-year weekly beta, shrunk toward its peers (Vasicek), as of the "
                    "end of October 2026?",
        "kind": "number",
        "sql": """SELECT beta_vasicek FROM market.betas WHERE ticker = 'HON' AND spec = '2y_weekly'
                   AND as_of = '2026-10-31'""",
        "expected": 0.7346,
        "tolerance": {"abs": 0.01},
        "needs": "market.betas holds three windows per stock and date (spec); the question names one.",
    },
    {
        "id": "J3", "group": "joins",
        "question": "How many original 10-K filings (not amendments) were filed in calendar 2025 by companies whose "
                    "main Nasdaq listing is in the Utilities sector?",
        "kind": "number",
        "sql": """SELECT count(*) FROM sec.filings f JOIN market.company_listings l ON l.cik = f.cik AND l.is_primary
                   WHERE f.form = '10-K' AND f.filingdate >= '2025-01-01' AND f.filingdate < '2026-01-01'
                     AND l.sector = 'Utilities'""",
        "expected": 115,
        "tolerance": {"abs": 1},
        "needs": "Join sec to nasdaq through cik and one listing per company; a company with several listings would "
                 "otherwise be counted more than once.",
    },
    {
        "id": "J4", "group": "joins",
        "question": "Which stock was most correlated with NVIDIA (NVDA) at the 2026-09-30 quarter end, by market.peers? "
                    "Give its ticker.",
        "kind": "text",
        "sql": """SELECT peer_ticker FROM market.peers WHERE ticker = 'NVDA' AND as_of = '2026-09-30' AND rank = 1""",
        "expected": "TSM",
        "needs": "Filter one as_of and take rank 1.",
    },
    {
        "id": "J5", "group": "joins",
        "question": "What was NVIDIA's (NVDA) annualized volatility on the two-year weekly window as of the end of "
                    "October 2026, in percent?",
        "kind": "number",
        "sql": """SELECT 100 * volatility FROM market.betas WHERE ticker = 'NVDA' AND spec = '2y_weekly'
                   AND as_of = '2026-10-31'""",
        "expected": 40.02,
        "tolerance": {"abs": 0.5},
        "needs": "volatility is a fraction (0.30 means 30%), per its comment.",
    },
    {
        "id": "J6", "group": "joins",
        "question": "Which Nasdaq sector had the highest average two-year weekly Vasicek beta across its stocks as of "
                    "the end of October 2026?",
        "kind": "text",
        "sql": """SELECT s.sector FROM market.betas b JOIN market.securities s USING (ticker)
                   WHERE b.spec = '2y_weekly' AND b.as_of = '2026-10-31' AND s.sector IS NOT NULL
                   GROUP BY 1 ORDER BY avg(b.beta_vasicek) DESC LIMIT 1""",
        "expected": "Technology",
        "needs": "Filter spec and as_of; sector comes from market.securities (or the betas_latest view, "
                 "which is a different date).",
    },
    {
        "id": "J7", "group": "joins",
        "question": "What was the revenue in the most recent fiscal-year 10-K of the company with the largest market "
                    "capitalization in the Nasdaq screener data, in billions of US dollars?",
        "kind": "number",
        "sql": """SELECT f.revenue / 1e9 FROM sec.financialstatements f
                   WHERE f.cik = (SELECT cik FROM market.company_listings WHERE is_primary
                                  ORDER BY market_cap DESC NULLS LAST LIMIT 1)
                     AND f.form = '10-K' ORDER BY f.period_end DESC, f.filed DESC LIMIT 1""",
        "expected": 416.161,
        "tolerance": {"rel": 0.005},
        "needs": "Nasdaq ticker to SEC cik, then the standardized financials; values are in US dollars, not "
                 "thousands.",
    },
    # --------------------------------------------------------------------- risk
    {
        "id": "R1", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks "
                    "have at least one risk factor about tariffs or trade policy?",
        "kind": "number",
        "sql": """SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
                   WHERE category = 'tariffs_trade'""",
        "expected": 125,
        "tolerance": {"rel": 0.10},
        "needs": "modelcall tagged each factor with categories, tagging one only when the factor is about it, not a "
                 "passing mention. Arm A has the text only.",
    },
    {
        "id": "R2", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks "
                    "have at least one risk factor about artificial intelligence?",
        "kind": "number",
        "sql": """SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
                   WHERE category = 'artificial_intelligence'""",
        "expected": 92,
        "tolerance": {"rel": 0.10},
        "needs": "As R1.",
    },
    {
        "id": "R3", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which companies in the "
                    "sample have risk factors about insurance underwriting (claims, catastrophe losses, reserve "
                    "adequacy or reinsurance on policies they write)? Answer with a list of tickers.",
        "kind": "set",
        "sql": """SELECT DISTINCT ticker FROM labels.risk_filing_categories_pilot
                   WHERE category = 'insurance_underwriting' ORDER BY 1""",
        "expected": ["AIZ", "CNO"],
        "accept_sets": [["AIZ", "CNO", "APO"]],
        "needs": "Insurers only; banks also write 'underwriting' (of loans). Checked by hand: Assurant (AIZ) and CNO; "
                 "Apollo (APO), through its retirement-services insurer, is also accepted.",
    },
    {
        "id": "R4", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which company's 10-K in "
                    "the sample has the most risk factors about exposure to China? Give its ticker.",
        "kind": "text",
        "sql": """SELECT ticker FROM labels.risk_filing_categories_pilot WHERE category = 'china'
                   ORDER BY factors DESC LIMIT 1""",
        "expected": "NUVB",
        "needs": "Nuvation Bio: 11 factors tagged china, the next has 7.",
    },
    {
        "id": "R5", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Which company's 10-K in "
                    "the sample has the most risk factors about clinical trials? Give its ticker.",
        "kind": "text",
        "sql": """SELECT ticker FROM labels.risk_filing_categories_pilot WHERE category = 'clinical_trials'
                   ORDER BY factors DESC LIMIT 1""",
        "expected": "RAPP",
        "needs": "Rapport Therapeutics: 16 factors tagged clinical_trials, the next has 11.",
    },
    {
        "id": "R6", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. Of the sample's "
                    "Utilities-sector 10-Ks, how many have a risk factor about utility rate or energy-market "
                    "regulation (rate cases, utility commissions, FERC)?",
        "kind": "number",
        "sql": """SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
                   WHERE category = 'utility_regulation' AND sector = 'Utilities'""",
        "expected": 12,
        "tolerance": {"abs": 1},
        "needs": "As R1. Spire (SR) is counted for one risk factor, a pending sale that needs commission "
                 "approval, and Western Midstream (WES) for the risk "
                 "that regulators reclassify its pipeline assets and regulate them more.",
    },
    {
        "id": "R7", "group": "risk",
        "question": "labels.risk_factors_pilot holds the risk factors of a sample of 10-Ks. How many of those 10-Ks "
                    "have a risk factor about shareholder activism?",
        "kind": "number",
        "sql": """SELECT count(DISTINCT accession) FROM labels.risk_filing_categories_pilot
                   WHERE category = 'shareholder_activism'""",
        "expected": 17,
        "tolerance": {"rel": 0.15},
        "needs": "As R1.",
    },
    # ------------------------------------------------------------------ control
    {
        "id": "C1", "group": "control",
        "question": "How many FRED series does the database track?",
        "kind": "number",
        "sql": "SELECT count(*) FROM portfolio.series_catalog",
        "expected": 44,
        "tolerance": {"abs": 0},
        "needs": "Nothing beyond the table name.",
    },
    {
        "id": "C2", "group": "control",
        "question": "What was the US unemployment rate (FRED UNRATE) for October 2026, in percent?",
        "kind": "number",
        "sql": """SELECT observation_value FROM portfolio.series_observations
                   WHERE series_id = 'UNRATE' AND observation_date = '2026-10-01'""",
        "expected": 4.1,
        "tolerance": {"abs": 0.05},
        "needs": "Nothing beyond the column names.",
    },
    {
        "id": "C3", "group": "control",
        "question": "What was NVIDIA's (NVDA) closing price on 2026-10-30, in US dollars?",
        "kind": "number",
        "sql": "SELECT close FROM nasdaq.historical_quotes WHERE ticker = 'NVDA' AND quote_date = '2026-10-30'",
        "expected": 204.64,
        "tolerance": {"abs": 0.01},
        "needs": "Nothing beyond the column names.",
    },
    {
        "id": "C4", "group": "control",
        "question": "How many original 10-K filings (not amendments) in sec.filings were filed in calendar 2025?",
        "kind": "number",
        "sql": """SELECT count(*) FROM sec.filings WHERE form = '10-K'
                   AND filingdate >= '2025-01-01' AND filingdate < '2026-01-01'""",
        "expected": 3925,
        "tolerance": {"abs": 0},
        "needs": "Nothing beyond the column names.",
    },
    {
        "id": "C5", "group": "control",
        "question": "What was the 10-year US Treasury yield (FRED DGS10) on 2026-10-30, in percent?",
        "kind": "number",
        "sql": """SELECT observation_value FROM portfolio.series_observations
                   WHERE series_id = 'DGS10' AND observation_date = '2026-10-30'""",
        "expected": 4.94,
        "tolerance": {"abs": 0.005},
        "needs": "Nothing beyond the column names.",
    },
]
