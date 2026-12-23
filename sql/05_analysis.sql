-- 05_analysis.sql
-- Each query answers one business question.

\echo '--- Q1. Did every row get accounted for in the ETL?'
SELECT batch_id, source, rows_read, duplicates, rejected, inserted, updated, unchanged
FROM etl.batch_log
ORDER BY log_id;

\echo '--- Q2. What was rejected, and why?'
SELECT source, reject_reason, COUNT(*) AS rejected_rows
FROM etl.rejected_rows
GROUP BY source, reject_reason
ORDER BY source, rejected_rows DESC;

\echo '--- Q3. How were payments matched to invoices?'
SELECT match_method,
       COUNT(*)                                           AS payments,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct_of_payments,
       SUM(amount)                                        AS amount
FROM mart.payment_match
GROUP BY match_method
ORDER BY payments DESC;

\echo '--- Q4. What is the payment status of every invoice?'
SELECT payment_status,
       COUNT(*)                                           AS invoices,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1) AS pct_of_invoices,
       SUM(amount)                                        AS invoiced,
       SUM(paid_amount)                                   AS paid
FROM mart.invoice_reconciliation
GROUP BY payment_status
ORDER BY invoices DESC;

\echo '--- Q5. How much money can we recover, and from which error?'
WITH errors AS (
    SELECT CASE WHEN billing_status <> 'OK' THEN billing_status ELSE payment_status END AS error_type,
           recoverable_amount
    FROM mart.invoice_reconciliation
    WHERE recoverable_amount > 0
)
SELECT error_type,
       COUNT(*)                                                                    AS invoices,
       SUM(recoverable_amount)                                                     AS recoverable,
       ROUND(100.0 * SUM(recoverable_amount) / SUM(SUM(recoverable_amount)) OVER (), 1) AS pct_of_total,
       SUM(SUM(recoverable_amount)) OVER (ORDER BY SUM(recoverable_amount) DESC)   AS running_total
FROM errors
GROUP BY error_type
ORDER BY recoverable DESC;

\echo '--- Q6. Are the errors concentrated in a few vendors?'
WITH vendor_totals AS (
    SELECT v.vendor_id,
           v.vendor_name,
           COUNT(*) FILTER (WHERE r.recoverable_amount > 0) AS error_invoices,
           SUM(r.recoverable_amount)                        AS recoverable
    FROM mart.invoice_reconciliation r
    JOIN core.vendors v USING (vendor_id)
    GROUP BY v.vendor_id, v.vendor_name
),
ranked AS (
    SELECT *,
           ROW_NUMBER() OVER (ORDER BY recoverable DESC)    AS vendor_rank,
           SUM(recoverable) OVER (ORDER BY recoverable DESC, vendor_id) AS running_total,
           SUM(recoverable) OVER ()                         AS grand_total
    FROM vendor_totals
)
SELECT vendor_rank,
       vendor_name,
       error_invoices,
       recoverable,
       ROUND(100.0 * running_total / grand_total, 1)        AS cumulative_pct
FROM ranked
WHERE vendor_rank <= 15
ORDER BY vendor_rank;

\echo '--- Q7. Which payment method produces the most duplicate payments?'
WITH invoice_method AS (
    SELECT DISTINCT ON (vendor_id, invoice_no) vendor_id, invoice_no, method
    FROM mart.payment_match
    WHERE invoice_no IS NOT NULL
    ORDER BY vendor_id, invoice_no, payment_date
)
SELECT m.method,
       COUNT(*)                                                                     AS paid_invoices,
       COUNT(*) FILTER (WHERE r.payment_status = 'Duplicate payment')               AS paid_twice,
       ROUND(100.0 * AVG((r.payment_status = 'Duplicate payment')::int), 2)         AS paid_twice_pct,
       SUM(r.paid_amount - r.amount) FILTER (WHERE r.payment_status = 'Duplicate payment') AS recoverable
FROM mart.invoice_reconciliation r
JOIN invoice_method m USING (vendor_id, invoice_no)
GROUP BY m.method
ORDER BY paid_twice_pct DESC;

\echo '--- Q8. How old are the unpaid, overdue invoices?'
SELECT CASE
           WHEN DATE '2025-12-31' - due_date <= 30 THEN '01-30 days'
           WHEN DATE '2025-12-31' - due_date <= 60 THEN '31-60 days'
           WHEN DATE '2025-12-31' - due_date <= 90 THEN '61-90 days'
           ELSE 'Over 90 days'
       END         AS days_overdue,
       COUNT(*)    AS invoices,
       SUM(amount) AS amount_owed
FROM mart.invoice_reconciliation
WHERE payment_status = 'Unpaid, overdue'
GROUP BY 1
ORDER BY 1;

\echo '--- Q9. Why do some payments have no invoice?'
-- Separates a data problem (we rejected the invoice) from a control problem
-- (there is no invoice at all).
SELECT CASE
           WHEN pm.invoice_ref IS NULL THEN 'No reference, needs manual review'
           WHEN EXISTS (
               SELECT 1 FROM etl.rejected_rows x
               WHERE x.source = 'invoices'
                 AND x.invoice_no = pm.invoice_ref
                 AND (x.vendor_id = pm.vendor_id OR x.reject_reason = 'Unknown vendor')
           )                           THEN 'Invoice was rejected in the ETL'
           ELSE                             'No invoice on file'
       END            AS reason,
       COUNT(*)       AS payments,
       SUM(pm.amount) AS amount
FROM mart.payment_match pm
WHERE pm.match_method = 'Unmatched'
GROUP BY 1
ORDER BY payments DESC;

\echo '--- Q10. What false alarms did the ETL prevent?'
WITH repeated AS (
    SELECT etl.parse_amount(amount) AS amount,
           ROW_NUMBER() OVER (PARTITION BY bank_txn_id ORDER BY row_id) AS copy_no
    FROM raw.bank_payments
)
SELECT 'Bank rows exported twice, which look like double payments' AS false_alarm,
       COUNT(*) AS records, SUM(amount) AS amount
FROM repeated WHERE copy_no > 1
UNION ALL
SELECT 'Payments with no invoice number, which make invoices look unpaid',
       COUNT(*), SUM(amount)
FROM mart.payment_match WHERE match_method = 'Vendor, amount, and date'
UNION ALL
SELECT 'Installments, which look like more than one payment',
       COUNT(*), SUM(amount)
FROM mart.invoice_reconciliation WHERE payment_count > 1 AND payment_status = 'Paid in full';
