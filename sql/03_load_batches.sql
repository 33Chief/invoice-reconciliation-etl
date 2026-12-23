-- 03_load_batches.sql
-- Loads the reference data, then each half-year batch in order.
-- Run from the repository root so the file paths resolve.

\copy core.vendors FROM 'data/vendors.csv' WITH (FORMAT csv, HEADER)
\copy core.purchase_orders FROM 'data/purchase_orders.csv' WITH (FORMAT csv, HEADER)

-- Batch 1: January to June
\copy raw.invoices (vendor_id, invoice_number, po_number, invoice_date, due_date, amount) FROM 'data/invoices_2025_H1.csv' WITH (FORMAT csv, HEADER)
\copy raw.bank_payments (bank_txn_id, payment_date, payee, method, amount, memo) FROM 'data/bank_payments_2025_H1.csv' WITH (FORMAT csv, HEADER)
CALL etl.load_invoices('2025-H1');
CALL etl.load_payments('2025-H1');

-- Batch 2: July to December, including corrections to batch 1 invoices
\copy raw.invoices (vendor_id, invoice_number, po_number, invoice_date, due_date, amount) FROM 'data/invoices_2025_H2.csv' WITH (FORMAT csv, HEADER)
\copy raw.bank_payments (bank_txn_id, payment_date, payee, method, amount, memo) FROM 'data/bank_payments_2025_H2.csv' WITH (FORMAT csv, HEADER)
CALL etl.load_invoices('2025-H2');
CALL etl.load_payments('2025-H2');

ANALYZE;
