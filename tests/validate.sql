-- validate.sql
-- Grades the pipeline. Any failure raises an error.

DROP TABLE IF EXISTS answer_key;
CREATE TEMP TABLE answer_key (vendor_id TEXT, invoice_no TEXT, issue TEXT);
\copy answer_key FROM 'tests/answer_key.csv' WITH (FORMAT csv, HEADER)

DROP TABLE IF EXISTS found;
CREATE TEMP TABLE found AS
SELECT vendor_id, invoice_no,
       CASE payment_status
           WHEN 'Duplicate payment' THEN 'duplicate_payment'
           WHEN 'Overpaid'          THEN 'overpaid'
           WHEN 'Short paid'        THEN 'short_paid'
           WHEN 'Unpaid, overdue'   THEN 'unpaid_overdue'
       END AS issue
FROM mart.invoice_reconciliation
WHERE payment_status NOT IN ('Paid in full', 'Unpaid, not yet due')
UNION ALL
SELECT vendor_id, invoice_no,
       CASE billing_status WHEN 'Duplicate invoice' THEN 'duplicate_invoice' ELSE 'over_po' END
FROM mart.invoice_reconciliation
WHERE billing_status <> 'OK';

\echo '--- T1. Planted errors compared with errors found'
SELECT issue,
       COUNT(k.invoice_no)                                AS planted,
       COUNT(*) FILTER (WHERE k.invoice_no IS NOT NULL
                          AND f.invoice_no IS NOT NULL)   AS found,
       COUNT(*) FILTER (WHERE f.invoice_no IS NULL)       AS missed,
       COUNT(*) FILTER (WHERE k.invoice_no IS NULL)       AS false_alarms
FROM answer_key k
FULL OUTER JOIN found f USING (vendor_id, invoice_no, issue)
GROUP BY issue
ORDER BY issue;

\echo '--- T2. Load batch 1 again: nothing in core should change'
DROP TABLE IF EXISTS before_rerun;
CREATE TEMP TABLE before_rerun AS
SELECT (SELECT MD5(STRING_AGG(i::text, '|' ORDER BY vendor_id, invoice_no)) FROM core.invoices i) AS invoices_hash,
       (SELECT MD5(STRING_AGG(p::text, '|' ORDER BY bank_txn_id)) FROM core.payments p)           AS payments_hash;

\copy raw.invoices (vendor_id, invoice_number, po_number, invoice_date, due_date, amount) FROM 'data/invoices_2025_H1.csv' WITH (FORMAT csv, HEADER)
\copy raw.bank_payments (bank_txn_id, payment_date, payee, method, amount, memo) FROM 'data/bank_payments_2025_H1.csv' WITH (FORMAT csv, HEADER)
CALL etl.load_invoices('2025-H1');
CALL etl.load_payments('2025-H1');

SELECT source, rows_read, duplicates, rejected, inserted, updated, unchanged
FROM etl.batch_log
ORDER BY log_id DESC
LIMIT 2;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM answer_key k
               FULL OUTER JOIN found f USING (vendor_id, invoice_no, issue)
               WHERE k.ctid IS NULL OR f.ctid IS NULL) THEN
        RAISE EXCEPTION 'FAILED: results do not match the answer key';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM before_rerun
        WHERE invoices_hash = (SELECT MD5(STRING_AGG(i::text, '|' ORDER BY vendor_id, invoice_no)) FROM core.invoices i)
          AND payments_hash = (SELECT MD5(STRING_AGG(p::text, '|' ORDER BY bank_txn_id)) FROM core.payments p)
    ) THEN
        RAISE EXCEPTION 'FAILED: loading a batch twice changed the data';
    END IF;
    RAISE NOTICE 'ALL TESTS PASSED';
END $$;
