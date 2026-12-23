-- 01_setup.sql
-- Creates the layers of the pipeline. Safe to re-run: it rebuilds from zero.
--   raw   exports exactly as received, every column stored as text
--   etl   parsing functions, batch log, and rejected rows
--   core  clean, typed, de-duplicated records
--   mart  reconciliation results

DROP SCHEMA IF EXISTS mart, core, etl, raw CASCADE;
CREATE SCHEMA raw;
CREATE SCHEMA etl;
CREATE SCHEMA core;
CREATE SCHEMA mart;

-- ---------- raw ----------
CREATE TABLE raw.invoices (
    row_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id       TEXT,          -- stamped by the ETL procedure
    vendor_id      TEXT,
    invoice_number TEXT,
    po_number      TEXT,
    invoice_date   TEXT,
    due_date       TEXT,
    amount         TEXT
);

CREATE TABLE raw.bank_payments (
    row_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id     TEXT,
    bank_txn_id  TEXT,
    payment_date TEXT,
    payee        TEXT,
    method       TEXT,
    amount       TEXT,
    memo         TEXT
);

-- ---------- core ----------
CREATE TABLE core.vendors (
    vendor_id   TEXT PRIMARY KEY,
    vendor_name TEXT NOT NULL,
    terms_days  INT  NOT NULL
);

CREATE TABLE core.purchase_orders (
    po_number  TEXT PRIMARY KEY,
    vendor_id  TEXT NOT NULL REFERENCES core.vendors,
    order_date DATE NOT NULL,
    po_amount  NUMERIC(12,2) NOT NULL CHECK (po_amount > 0)
);

-- Two vendors can use the same invoice number, so the key needs both columns.
CREATE TABLE core.invoices (
    vendor_id    TEXT NOT NULL REFERENCES core.vendors,
    invoice_no   TEXT NOT NULL,
    po_number    TEXT NOT NULL REFERENCES core.purchase_orders,
    invoice_date DATE NOT NULL,
    due_date     DATE NOT NULL,
    amount       NUMERIC(12,2) NOT NULL CHECK (amount > 0),
    batch_id     TEXT NOT NULL,
    PRIMARY KEY (vendor_id, invoice_no)
);

CREATE TABLE core.payments (
    bank_txn_id  TEXT PRIMARY KEY,
    vendor_id    TEXT NOT NULL REFERENCES core.vendors,
    payment_date DATE NOT NULL,
    method       TEXT NOT NULL,
    amount       NUMERIC(12,2) NOT NULL CHECK (amount > 0),
    invoice_ref  TEXT,            -- NULL when the bank memo has no invoice number
    batch_id     TEXT NOT NULL
);
CREATE INDEX ix_payments_vendor_ref ON core.payments (vendor_id, invoice_ref);

-- ---------- etl ----------
CREATE TABLE etl.batch_log (
    log_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id   TEXT NOT NULL,
    source     TEXT NOT NULL,
    rows_read  INT  NOT NULL,
    duplicates INT  NOT NULL,
    rejected   INT  NOT NULL,
    inserted   INT  NOT NULL,
    updated    INT  NOT NULL,
    unchanged  INT  NOT NULL,
    loaded_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    -- Every row read must be accounted for, or the whole batch rolls back
    CONSTRAINT rows_balance CHECK
        (rows_read = duplicates + rejected + inserted + updated + unchanged)
);

CREATE TABLE etl.rejected_rows (
    batch_id      TEXT NOT NULL,
    source        TEXT NOT NULL,
    row_id        BIGINT NOT NULL,
    reject_reason TEXT NOT NULL,
    vendor_id     TEXT,
    invoice_no    TEXT,
    raw_record    JSONB NOT NULL  -- the full original row, so it can be fixed
);

-- Accepts 2025-03-09 or 03/09/2025. Returns NULL for anything invalid
-- instead of stopping the load.
CREATE FUNCTION etl.parse_date(p TEXT) RETURNS DATE
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN CASE
        WHEN TRIM(p) ~ '^\d{4}-\d{2}-\d{2}$' THEN TO_DATE(TRIM(p), 'YYYY-MM-DD')
        WHEN TRIM(p) ~ '^\d{2}/\d{2}/\d{4}$' THEN TO_DATE(TRIM(p), 'MM/DD/YYYY')
    END;
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RETURN NULL;
END $$;

-- Accepts 1234.50, $1,234.50, -1234.50 and (1,234.50).
-- Bank debits arrive as negatives, so the sign is dropped.
CREATE FUNCTION etl.parse_amount(p TEXT) RETURNS NUMERIC
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN x ~ '^\d+(\.\d+)?$' THEN ROUND(x::numeric, 2) END
    FROM (SELECT REGEXP_REPLACE(p, '[$,()\s-]', '', 'g') AS x) s
$$;

-- "inv-004512", "INV 004512" and "Payment INV004512" all become INV004512.
CREATE FUNCTION etl.parse_invoice_no(p TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT 'INV' || SUBSTRING(UPPER(p) FROM 'INV[^A-Z0-9]*(\d{6})')
$$;

-- "Summit Printing, LLC." and "SUMMIT PRINTING LLC" become SUMMIT PRINTING.
CREATE FUNCTION etl.vendor_key(p TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT TRIM(REGEXP_REPLACE(
               REGEXP_REPLACE(UPPER(p), '[^A-Z0-9]+', ' ', 'g'),
               ' (LLC|INC|CORP|CO) ?$', ''))
$$;
