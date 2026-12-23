-- 02_etl_procedures.sql
-- One procedure per source. Each one follows the same steps:
--   1. stamp the new raw rows with the batch id (replacing an earlier load)
--   2. parse text into dates, amounts, and standard keys
--   3. reject rows that cannot be trusted, keeping the original record
--   4. remove rows that were exported twice
--   5. upsert into core, so running a batch again never creates duplicates
--   6. log the counts, which must add up to the number of rows read

CREATE PROCEDURE etl.load_invoices(p_batch TEXT)
LANGUAGE plpgsql AS $$
DECLARE
    v_read INT; v_rejected INT; v_valid INT; v_unique INT; v_inserted INT; v_updated INT;
BEGIN
    DELETE FROM raw.invoices WHERE batch_id = p_batch;
    UPDATE raw.invoices SET batch_id = p_batch WHERE batch_id IS NULL;
    GET DIAGNOSTICS v_read = ROW_COUNT;
    DELETE FROM etl.rejected_rows WHERE batch_id = p_batch AND source = 'invoices';

    DROP TABLE IF EXISTS stg_invoices;
    CREATE TEMP TABLE stg_invoices AS
    WITH parsed AS (
        SELECT r.row_id,
               UPPER(TRIM(r.vendor_id))               AS vendor_id,
               etl.parse_invoice_no(r.invoice_number) AS invoice_no,
               UPPER(TRIM(r.po_number))               AS po_number,
               etl.parse_date(r.invoice_date)         AS invoice_date,
               etl.parse_date(r.due_date)             AS due_date,
               etl.parse_amount(r.amount)             AS amount,
               TO_JSONB(r)                            AS raw_record
        FROM raw.invoices r
        WHERE r.batch_id = p_batch
    )
    SELECT p.*,
           CASE
               WHEN v.vendor_id IS NULL                      THEN 'Unknown vendor'
               WHEN p.invoice_no IS NULL                     THEN 'Unreadable invoice number'
               WHEN p.invoice_date IS NULL OR p.due_date IS NULL THEN 'Invalid date'
               WHEN p.amount IS NULL OR p.amount <= 0        THEN 'Invalid amount'
               WHEN po.po_number IS NULL                     THEN 'Unknown purchase order'
           END AS reject_reason
    FROM parsed p
    LEFT JOIN core.vendors v          USING (vendor_id)
    LEFT JOIN core.purchase_orders po USING (po_number);

    INSERT INTO etl.rejected_rows
    SELECT p_batch, 'invoices', row_id, reject_reason, vendor_id, invoice_no, raw_record
    FROM stg_invoices
    WHERE reject_reason IS NOT NULL;
    GET DIAGNOSTICS v_rejected = ROW_COUNT;

    SELECT COUNT(*), COUNT(DISTINCT (vendor_id, invoice_no))
    INTO v_valid, v_unique
    FROM stg_invoices
    WHERE reject_reason IS NULL;

    WITH upserted AS (
        INSERT INTO core.invoices AS c
            (vendor_id, invoice_no, po_number, invoice_date, due_date, amount, batch_id)
        SELECT DISTINCT ON (vendor_id, invoice_no)
               vendor_id, invoice_no, po_number, invoice_date, due_date, amount, p_batch
        FROM stg_invoices
        WHERE reject_reason IS NULL
        ORDER BY vendor_id, invoice_no, row_id DESC          -- keep the latest copy
        ON CONFLICT (vendor_id, invoice_no) DO UPDATE
            SET po_number    = EXCLUDED.po_number,
                invoice_date = EXCLUDED.invoice_date,
                due_date     = EXCLUDED.due_date,
                amount       = EXCLUDED.amount,
                batch_id     = EXCLUDED.batch_id
            -- an old batch must never overwrite a newer correction
            WHERE c.batch_id <= EXCLUDED.batch_id
              AND (c.po_number, c.invoice_date, c.due_date, c.amount)
                  IS DISTINCT FROM
                  (EXCLUDED.po_number, EXCLUDED.invoice_date, EXCLUDED.due_date, EXCLUDED.amount)
        RETURNING (xmax = 0) AS is_insert
    )
    SELECT COUNT(*) FILTER (WHERE is_insert), COUNT(*) FILTER (WHERE NOT is_insert)
    INTO v_inserted, v_updated
    FROM upserted;

    INSERT INTO etl.batch_log
        (batch_id, source, rows_read, duplicates, rejected, inserted, updated, unchanged)
    VALUES (p_batch, 'invoices', v_read, v_valid - v_unique, v_rejected,
            v_inserted, v_updated, v_unique - v_inserted - v_updated);
END $$;


CREATE PROCEDURE etl.load_payments(p_batch TEXT)
LANGUAGE plpgsql AS $$
DECLARE
    v_read INT; v_rejected INT; v_valid INT; v_unique INT; v_inserted INT; v_updated INT;
BEGIN
    DELETE FROM raw.bank_payments WHERE batch_id = p_batch;
    UPDATE raw.bank_payments SET batch_id = p_batch WHERE batch_id IS NULL;
    GET DIAGNOSTICS v_read = ROW_COUNT;
    DELETE FROM etl.rejected_rows WHERE batch_id = p_batch AND source = 'bank_payments';

    DROP TABLE IF EXISTS stg_payments;
    CREATE TEMP TABLE stg_payments AS
    WITH vendor_names AS (
        SELECT vendor_id, etl.vendor_key(vendor_name) AS vendor_key
        FROM core.vendors
    ),
    parsed AS (
        SELECT r.row_id,
               TRIM(r.bank_txn_id)            AS bank_txn_id,
               etl.vendor_key(r.payee)        AS vendor_key,
               etl.parse_date(r.payment_date) AS payment_date,
               r.method,
               etl.parse_amount(r.amount)     AS amount,
               etl.parse_invoice_no(r.memo)   AS invoice_ref,
               TO_JSONB(r)                    AS raw_record
        FROM raw.bank_payments r
        WHERE r.batch_id = p_batch
    )
    -- The bank has no vendor id, so the payee name is matched to the vendor list
    SELECT p.*,
           v.vendor_id,
           CASE
               WHEN v.vendor_id IS NULL               THEN 'Payee is not a vendor'
               WHEN p.payment_date IS NULL            THEN 'Invalid date'
               WHEN p.amount IS NULL OR p.amount <= 0 THEN 'Invalid amount'
           END AS reject_reason
    FROM parsed p
    LEFT JOIN vendor_names v USING (vendor_key);

    INSERT INTO etl.rejected_rows
    SELECT p_batch, 'bank_payments', row_id, reject_reason, vendor_id, invoice_ref, raw_record
    FROM stg_payments
    WHERE reject_reason IS NOT NULL;
    GET DIAGNOSTICS v_rejected = ROW_COUNT;

    SELECT COUNT(*), COUNT(DISTINCT bank_txn_id)
    INTO v_valid, v_unique
    FROM stg_payments
    WHERE reject_reason IS NULL;

    -- A repeated transaction id is an export error, not a second payment
    WITH upserted AS (
        INSERT INTO core.payments AS c
            (bank_txn_id, vendor_id, payment_date, method, amount, invoice_ref, batch_id)
        SELECT DISTINCT ON (bank_txn_id)
               bank_txn_id, vendor_id, payment_date, method, amount, invoice_ref, p_batch
        FROM stg_payments
        WHERE reject_reason IS NULL
        ORDER BY bank_txn_id, row_id DESC
        ON CONFLICT (bank_txn_id) DO UPDATE
            SET vendor_id    = EXCLUDED.vendor_id,
                payment_date = EXCLUDED.payment_date,
                method       = EXCLUDED.method,
                amount       = EXCLUDED.amount,
                invoice_ref  = EXCLUDED.invoice_ref,
                batch_id     = EXCLUDED.batch_id
            WHERE c.batch_id <= EXCLUDED.batch_id
              AND (c.vendor_id, c.payment_date, c.method, c.amount, c.invoice_ref)
                  IS DISTINCT FROM
                  (EXCLUDED.vendor_id, EXCLUDED.payment_date, EXCLUDED.method,
                   EXCLUDED.amount, EXCLUDED.invoice_ref)
        RETURNING (xmax = 0) AS is_insert
    )
    SELECT COUNT(*) FILTER (WHERE is_insert), COUNT(*) FILTER (WHERE NOT is_insert)
    INTO v_inserted, v_updated
    FROM upserted;

    INSERT INTO etl.batch_log
        (batch_id, source, rows_read, duplicates, rejected, inserted, updated, unchanged)
    VALUES (p_batch, 'bank_payments', v_read, v_valid - v_unique, v_rejected,
            v_inserted, v_updated, v_unique - v_inserted - v_updated);
END $$;
