CREATE SCHEMA IF NOT EXISTS demo;

DROP TABLE IF EXISTS demo.company_name_variants CASCADE;
DROP TABLE IF EXISTS demo.customer_feedback CASCADE;
DROP TABLE IF EXISTS demo.contact_notes CASCADE;
DROP TABLE IF EXISTS demo.address_texts CASCADE;
DROP TABLE IF EXISTS demo.address_targets CASCADE;
DROP TABLE IF EXISTS demo.invoice_texts CASCADE;
DROP TABLE IF EXISTS demo.filing_chunks CASCADE;
DROP TABLE IF EXISTS demo.invoices CASCADE;
DROP TABLE IF EXISTS demo.customer_sources CASCADE;
DROP TABLE IF EXISTS demo.silver_customers CASCADE;
DROP TABLE IF EXISTS demo.crm_contacts CASCADE;
DROP TABLE IF EXISTS demo.erp_customers CASCADE;
DROP TABLE IF EXISTS demo.countries CASCADE;
DROP TABLE IF EXISTS demo.currencies CASCADE;
DROP TYPE IF EXISTS demo.currency CASCADE;

CREATE TABLE demo.company_name_variants (
    id            BIGSERIAL PRIMARY KEY,
    company_group TEXT NOT NULL,
    raw_name      TEXT NOT NULL
);

CREATE TABLE demo.customer_feedback (
    id            BIGSERIAL PRIMARY KEY,
    customer_name TEXT NOT NULL,
    submitted_at  DATE NOT NULL,
    feedback_text TEXT NOT NULL
);

CREATE TABLE demo.contact_notes (
    id        BIGSERIAL PRIMARY KEY,
    source    TEXT NOT NULL,
    note_text TEXT NOT NULL
);

CREATE TABLE demo.address_texts (
    id            BIGSERIAL PRIMARY KEY,
    source_system TEXT NOT NULL,
    address_text  TEXT NOT NULL
);

CREATE TABLE demo.address_targets (
    id            BIGSERIAL PRIMARY KEY,
    street_number TEXT,
    street_name   TEXT,
    unit          TEXT,
    po_box        TEXT,
    city          TEXT,
    state         TEXT,
    postal_code   TEXT,
    country       TEXT
);

COMMENT ON TABLE demo.address_targets IS 'Structured mailing address target table for parsing one-line addresses into distinct components';
COMMENT ON COLUMN demo.address_targets.street_number IS 'Street or building number portion of the address';
COMMENT ON COLUMN demo.address_targets.street_name IS 'Street name including street type when applicable';
COMMENT ON COLUMN demo.address_targets.unit IS 'Apartment, suite, floor, or other secondary unit designator';
COMMENT ON COLUMN demo.address_targets.po_box IS 'Post office box identifier when present';
COMMENT ON COLUMN demo.address_targets.city IS 'City or locality name';
COMMENT ON COLUMN demo.address_targets.state IS 'State or province code or name';
COMMENT ON COLUMN demo.address_targets.postal_code IS 'Postal or ZIP code';
COMMENT ON COLUMN demo.address_targets.country IS 'Country name';

CREATE TABLE demo.invoice_texts (
    id           BIGSERIAL PRIMARY KEY,
    source_file  TEXT NOT NULL,
    invoice_text TEXT NOT NULL
);

CREATE TABLE demo.filing_chunks (
    id             BIGSERIAL PRIMARY KEY,
    cik            TEXT NOT NULL,
    company_name   TEXT NOT NULL,
    filing_year    INTEGER NOT NULL,
    section_name   TEXT NOT NULL,
    chunk_text     TEXT NOT NULL
);

CREATE TYPE demo.currency AS ENUM ('USD', 'EUR', 'GBP');

-- Target for typed extraction: column types, enums and comments become the output schema.
CREATE TABLE demo.invoices (
    id             BIGSERIAL PRIMARY KEY,
    invoice_number TEXT NOT NULL,
    supplier       TEXT,
    invoice_date   DATE,
    total          NUMERIC(12, 2),
    currency       demo.currency
);

COMMENT ON TABLE demo.invoices IS 'Supplier invoices parsed from free text';
COMMENT ON COLUMN demo.invoices.invoice_number IS 'Invoice identifier without the leading # sign';
COMMENT ON COLUMN demo.invoices.supplier IS 'Legal name of the company that issued the invoice';
COMMENT ON COLUMN demo.invoices.total IS 'Total amount due, as a number without currency symbols';

-- Master data: governed code sets, and customer records from three source
-- systems whose country and currency values need mapping to them.
CREATE TABLE demo.countries (
    iso2    TEXT PRIMARY KEY,
    name    TEXT NOT NULL,
    iso3    TEXT NOT NULL UNIQUE,
    aliases TEXT[] NOT NULL DEFAULT '{}'
);
COMMENT ON TABLE demo.countries IS 'ISO 3166-1 country code set';

CREATE TABLE demo.currencies (
    code    TEXT PRIMARY KEY,
    name    TEXT NOT NULL,
    symbol  TEXT,
    aliases TEXT[] NOT NULL DEFAULT '{}'
);
COMMENT ON TABLE demo.currencies IS 'ISO 4217 currency code set';

CREATE TABLE demo.customer_sources (
    id            BIGSERIAL PRIMARY KEY,
    source_system TEXT NOT NULL,
    customer      TEXT NOT NULL,
    country_raw   TEXT,
    currency_raw  TEXT
);
COMMENT ON TABLE demo.customer_sources IS 'Customer records as delivered by the crm, erp and web systems';

-- Bronze-to-silver: two source extracts (all text, as delivered) and the
-- silver model they should populate.
CREATE TABLE demo.crm_contacts (
    contact_id  TEXT,
    full_name   TEXT,
    email       TEXT,
    country     TEXT,
    signup_date TEXT,
    updated_at  TEXT
);
COMMENT ON TABLE demo.crm_contacts IS 'CRM contact extract; may contain several versions of a contact';

CREATE TABLE demo.erp_customers (
    cust_no      TEXT,
    company_name TEXT,
    country_code TEXT,
    created      TEXT,
    credit_limit TEXT
);
COMMENT ON TABLE demo.erp_customers IS 'ERP customer master extract; dates are DD.MM.YYYY, amounts use thousands separators';

CREATE TABLE demo.silver_customers (
    customer_key TEXT PRIMARY KEY,
    source       TEXT NOT NULL CHECK (source IN ('crm', 'erp')),
    name         TEXT NOT NULL,
    email        TEXT,
    country      TEXT REFERENCES demo.countries (iso2),
    since        DATE,
    credit_limit NUMERIC(14, 2)
);
COMMENT ON TABLE demo.silver_customers IS 'One row per customer per source system';
COMMENT ON COLUMN demo.silver_customers.customer_key IS 'Source system prefix and the source''s customer id, e.g. crm-17';
COMMENT ON COLUMN demo.silver_customers.country IS 'ISO 3166-1 alpha-2 code';
