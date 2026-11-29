INSERT INTO demo.company_name_variants (company_group, raw_name) VALUES
('acme', 'Acme Inc'),
('acme', 'ACME Incorporated'),
('acme', 'Acme Corp'),
('beta', 'Beta LLC'),
('beta', 'Beta Limited'),
('gamma', 'Gamma Holdings'),
('gamma', 'Gamma Hldgs.'),
('gamma', 'Gamma Holding Company');

INSERT INTO demo.customer_feedback (customer_name, submitted_at, feedback_text) VALUES
('Jane Doe', '2026-02-03', 'The support team responded quickly and solved the issue in one call.'),
('Tim Lee', '2026-02-04', 'Billing was confusing and the refund process took too long.'),
('Maria Chen', '2026-02-05', 'The product works well overall, but onboarding documentation is incomplete.'),
('Omar Smith', '2026-02-06', 'Excellent account management and fast implementation.'),
('Alicia Brown', '2026-02-07', 'The service is acceptable, but reliability needs improvement.');

INSERT INTO demo.contact_notes (source, note_text) VALUES
('crm', 'Call John Smith at john.smith@example.com or 555-123-4567 about the renewal.'),
('support', 'Escalate to Sarah Jones, email sarah.jones@vendor.com, if the issue reoccurs.'),
('sales', 'Primary buyer is Michael Adams. Reach him at (312) 555-8899 next week.');

INSERT INTO demo.address_texts (source_system, address_text) VALUES
('erp', '123 Main St, Suite 400, Chicago, IL 60601'),
('crm', '742 Evergreen Terrace, Springfield, IL 62704'),
('vendor_portal', '1600 Amphitheatre Parkway, Mountain View, CA 94043'),
('legacy_mdm', 'PO Box 125, Albany, NY 12207'),
('legacy_mdm', '455 Market Street Apt 12B, San Francisco, CA 94105'),
('partner_feed', '1 Infinite Loop, Cupertino, CA 95014-2083'),
('intl_vendor', '221B Baker Street, London NW1 6XE, United Kingdom');

INSERT INTO demo.invoice_texts (source_file, invoice_text) VALUES
('invoice_1001.txt', 'Invoice #1001 from Acme Incorporated dated 2026-01-15. Total due: $12,450.25.'),
('invoice_1002.txt', 'Invoice #1002 from Beta Limited on 2026-02-01 for $8,199.99.'),
('invoice_1003.txt', 'Invoice #1003 issued by Gamma Holdings, dated 2026-02-18. Amount due is $4,025.00.');

INSERT INTO demo.filing_chunks (cik, company_name, filing_year, section_name, chunk_text) VALUES
('0000123456', 'Acme Inc', 2025, 'Risk Factors', 'Our annual revenue depends on a limited number of enterprise customers and contract renewals.'),
('0000123456', 'Acme Inc', 2025, 'Liquidity', 'We may require additional capital to fund operations and strategic investments.'),
('0000789012', 'Beta Limited', 2025, 'Risk Factors', 'Operations rely heavily on third-party cloud infrastructure providers.'),
('0000789012', 'Beta Limited', 2025, 'Legal Proceedings', 'The company is involved in routine litigation arising in the ordinary course of business.'),
('0000456789', 'Gamma Holdings', 2025, 'Business', 'Gamma delivers industrial software to logistics and manufacturing customers across North America.');

INSERT INTO demo.countries (iso2, name, iso3, aliases) VALUES
('US', 'United States', 'USA', '{America,U.S.}'),
('GB', 'United Kingdom', 'GBR', '{U.K.}'),
('DE', 'Germany', 'DEU', '{Deutschland}'),
('FR', 'France', 'FRA', '{}'),
('NL', 'Netherlands', 'NLD', '{}'),
('CH', 'Switzerland', 'CHE', '{}'),
('ES', 'Spain', 'ESP', '{España}'),
('IT', 'Italy', 'ITA', '{Italia}'),
('JP', 'Japan', 'JPN', '{}'),
('CN', 'China', 'CHN', '{}'),
('IN', 'India', 'IND', '{}'),
('BR', 'Brazil', 'BRA', '{}'),
('MX', 'Mexico', 'MEX', '{}'),
('CA', 'Canada', 'CAN', '{}'),
('CI', 'Côte d''Ivoire', 'CIV', '{}');

INSERT INTO demo.currencies (code, name, symbol, aliases) VALUES
('USD', 'US Dollar', '$', '{US$}'),
('EUR', 'Euro', '€', '{}'),
('GBP', 'Pound Sterling', '£', '{}'),
('JPY', 'Yen', '¥', '{}'),
('CHF', 'Swiss Franc', NULL, '{}'),
('CAD', 'Canadian Dollar', NULL, '{C$}'),
('BRL', 'Brazilian Real', 'R$', '{}'),
('INR', 'Indian Rupee', '₹', '{}'),
('MXN', 'Mexican Peso', NULL, '{}'),
('CNY', 'Yuan Renminbi', NULL, '{RMB}');

INSERT INTO demo.customer_sources (source_system, customer, country_raw, currency_raw) VALUES
('crm', 'Acme', 'U.S.A.', 'usd'),
('crm', 'Beta', 'Deutschland', 'eur'),
('crm', 'Gamma', 'UK', '£'),
('crm', 'Delta', 'Holland', 'Euro'),
('crm', 'Epsilon', 'Brasil', 'R$'),
('crm', 'Zeta', 'Ivory Coast', 'CFA franc'),
('erp', 'Acme Inc', 'USA', 'US$'),
('erp', 'Beta GmbH', 'Germany', 'EUR'),
('erp', 'Gamma Ltd', 'Great Britain', 'Pound sterling'),
('erp', 'Eta KK', 'Nippon', 'Yen'),
('erp', 'Theta AG', 'Suisse', 'sfr'),
('erp', 'Iota SA', 'España', 'eur'),
('web', 'acme', 'united states of america', 'dollars'),
('web', 'beta', 'DE', '€'),
('web', 'gamma', 'England', 'GBP'),
('web', 'theta', 'Schweiz', 'Swiss francs'),
('web', 'kappa', 'México', 'MXN'),
('web', 'lambda', 'P.R.C.', 'RMB');

INSERT INTO demo.crm_contacts VALUES
('17', ' alice SMITH ', 'Alice.Smith@Example.com', 'U.S.A.', '2024-01-05', '2024-02-01 10:00'),
('18', 'Bob Jones', 'bob@example.com', 'Deutschland', '2024-01-06', '2024-01-06 09:00'),
('18', 'Robert Jones', 'robert.jones@example.com', 'Germany', '2024-01-06', '2024-03-15 16:30'),
('19', 'Carla Díaz', 'carla@example.es', 'España', '2024-02-11', '2024-02-11 12:00'),
('20', 'Dan Okafor', NULL, 'UK', '2024-03-02', '2024-03-02 08:15');

INSERT INTO demo.erp_customers VALUES
('A-100', 'ACME LTD', 'GB', '01.02.2024', '1,500.00'),
('A-101', 'BETA GMBH', 'DE', '15.03.2024', '20,000'),
('A-102', 'GAMMA SA', 'ES', '30.04.2024', '7,250.50');
