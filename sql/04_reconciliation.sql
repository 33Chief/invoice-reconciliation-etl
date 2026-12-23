-- 04_reconciliation.sql
-- Matches payments to invoices, then gives every invoice a result.

-- Pass 1 matches on vendor and invoice number.
-- Pass 2 handles payments with no invoice number in the memo. It accepts a match
-- on vendor, exact amount, and date only when there is one possible answer.
CREATE MATERIALIZED VIEW mart.payment_match AS
WITH by_reference AS (
    SELECT p.bank_txn_id, i.vendor_id, i.invoice_no
    FROM core.payments p
    JOIN core.invoices i
      ON i.vendor_id = p.vendor_id
     AND i.invoice_no = p.invoice_ref
),
candidates AS (
    SELECT p.bank_txn_id,
           i.vendor_id,
           i.invoice_no,
           COUNT(*) OVER (PARTITION BY p.bank_txn_id)             AS invoices_for_payment,
           COUNT(*) OVER (PARTITION BY i.vendor_id, i.invoice_no) AS payments_for_invoice
    FROM core.payments p
    JOIN core.invoices i
      ON i.vendor_id = p.vendor_id
     AND i.amount = p.amount
     AND p.payment_date BETWEEN i.invoice_date AND i.due_date + 30
    WHERE p.invoice_ref IS NULL
      AND NOT EXISTS (
          SELECT 1 FROM by_reference r
          WHERE r.vendor_id = i.vendor_id AND r.invoice_no = i.invoice_no
      )
),
matched AS (
    SELECT bank_txn_id, invoice_no, 'Invoice number' AS match_method
    FROM by_reference
    UNION ALL
    SELECT bank_txn_id, invoice_no, 'Vendor, amount, and date'
    FROM candidates
    WHERE invoices_for_payment = 1 AND payments_for_invoice = 1
)
SELECT p.bank_txn_id,
       p.vendor_id,
       m.invoice_no,
       p.payment_date,
       p.method,
       p.amount,
       p.invoice_ref,
       COALESCE(m.match_method, 'Unmatched') AS match_method
FROM core.payments p
LEFT JOIN matched m USING (bank_txn_id);

CREATE UNIQUE INDEX ux_payment_match ON mart.payment_match (bank_txn_id);

-- One row per invoice. Tolerance: $1 on payments, 2% on purchase orders.
CREATE MATERIALIZED VIEW mart.invoice_reconciliation AS
WITH paid AS (
    SELECT vendor_id,
           invoice_no,
           COUNT(*)          AS payment_count,
           SUM(amount)       AS paid_amount,
           MIN(amount)       AS smallest_payment,
           MAX(payment_date) AS last_payment_date
    FROM mart.payment_match
    WHERE invoice_no IS NOT NULL
    GROUP BY vendor_id, invoice_no
),
billing AS (
    SELECT i.*,
           po.po_amount,
           -- Same vendor, order, and amount billed more than once
           ROW_NUMBER() OVER (
               PARTITION BY i.vendor_id, i.po_number, i.amount
               ORDER BY i.invoice_date, i.invoice_no
           ) AS copy_no,
           -- Total billed on the order so far, including this invoice
           SUM(i.amount) OVER (
               PARTITION BY i.po_number
               ORDER BY i.invoice_date, i.invoice_no
           ) AS billed_to_date
    FROM core.invoices i
    JOIN core.purchase_orders po USING (po_number)
),
flags AS (
    SELECT b.vendor_id,
           b.invoice_no,
           b.po_number,
           b.invoice_date,
           b.due_date,
           b.amount,
           b.po_amount,
           b.billed_to_date,
           COALESCE(p.payment_count, 0) AS payment_count,
           COALESCE(p.paid_amount, 0)   AS paid_amount,
           p.last_payment_date,
           CASE
               WHEN p.paid_amount IS NULL AND b.due_date < DATE '2025-12-31' THEN 'Unpaid, overdue'
               WHEN p.paid_amount IS NULL                                    THEN 'Unpaid, not yet due'
               -- Installments add up to the invoice, so they are not duplicates
               WHEN p.payment_count > 1
                AND p.smallest_payment >= b.amount - 1                       THEN 'Duplicate payment'
               WHEN p.paid_amount > b.amount + 1                             THEN 'Overpaid'
               WHEN p.paid_amount < b.amount - 1                             THEN 'Short paid'
               ELSE 'Paid in full'
           END AS payment_status,
           CASE
               WHEN b.billed_to_date <= b.po_amount * 1.02 THEN 'OK'
               WHEN b.copy_no > 1                          THEN 'Duplicate invoice'
               ELSE 'Billed over PO'
           END AS billing_status
    FROM billing b
    LEFT JOIN paid p USING (vendor_id, invoice_no)
)
SELECT f.*,
       -- Money already paid out that should come back
       CASE WHEN payment_status IN ('Duplicate payment', 'Overpaid')
            THEN paid_amount - amount ELSE 0 END
     + CASE WHEN billing_status = 'Duplicate invoice' THEN LEAST(paid_amount, amount)
            WHEN billing_status = 'Billed over PO' AND paid_amount > 0
            THEN LEAST(billed_to_date - po_amount, paid_amount)
            ELSE 0 END AS recoverable_amount
FROM flags f;

CREATE UNIQUE INDEX ux_invoice_reconciliation
    ON mart.invoice_reconciliation (vendor_id, invoice_no);
