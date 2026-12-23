# Invoice Reconciliation ETL (PostgreSQL)

**Business question:** Did we pay the right amount, to the right vendor, one time? If not, how much can we get back?

This project loads messy invoice and bank exports through a SQL ETL pipeline, matches about 11,700 payments to 12,100 invoices, and finds the money paid in error.

> The company and data are fictional. [A script](data/generate_data.py) generates the files and plants the errors. The findings show the method, not results from a real employer.

## Results

| Finding | Evidence |
|---|---|
| **$724,178 is recoverable**, about 2% of all payments | 385 invoices with a payment or billing error |
| **Duplicate payments are the biggest problem** | $463,119, or 64% of the recoverable total |
| **Checks are the weak point** | 2.78% of invoices paid by check were paid twice, against 0.48% by ACH |
| **Some payments have no invoice at all** | 45 payments worth $145,696 need investigation |

## ETL pipeline

```mermaid
flowchart LR
    A[CSV exports] --> B[raw<br/>all text]
    B --> C[Parse and<br/>standardize]
    C -->|invalid| D[Rejected rows<br/>with reason]
    C -->|valid| E[Remove<br/>duplicates]
    E --> F[core<br/>upsert]
    F --> G[mart<br/>reconciliation]
    C --> H[Batch log<br/>row counts]
```

| Step | What the SQL does |
|---|---|
| **Extract** | Loads each half-year batch into `raw` as text, so a bad value never stops the load |
| **Transform** | Parses two date formats and four amount formats, standardizes invoice numbers, and matches bank payee names to vendors |
| **Reject** | Sets aside invalid rows with a reason and the full original record |
| **De-duplicate** | Removes rows exported twice, using the business key |
| **Load** | Upserts into `core`. Corrections update the old record, and an older batch can't overwrite a newer one |
| **Audit** | Logs row counts. A database constraint rolls back the batch if they don't add up |

| Batch | Source | Read | Duplicates | Rejected | Inserted | Updated |
|---|---|---:|---:|---:|---:|---:|
| 2025-H1 | Invoices | 6,302 | 62 | 15 | 6,225 | 0 |
| 2025-H1 | Bank payments | 5,473 | 55 | 6 | 5,412 | 0 |
| 2025-H2 | Invoices | 6,006 | 52 | 14 | 5,917 | 23 |
| 2025-H2 | Bank payments | 6,355 | 64 | 6 | 6,285 | 0 |

**Why the ETL matters:** without it, 119 bank rows exported twice would look like $338,304 in double payments, and 427 payments with no invoice number would make paid invoices look unpaid.

## Selected SQL

**An upsert that is safe to run again.** Only real changes are written, and old batches can't replace newer corrections.

```sql
ON CONFLICT (vendor_id, invoice_no) DO UPDATE
    SET amount   = EXCLUDED.amount,
        batch_id = EXCLUDED.batch_id
        -- other columns omitted here
    WHERE c.batch_id <= EXCLUDED.batch_id
      AND (c.po_number, c.invoice_date, c.due_date, c.amount)
          IS DISTINCT FROM
          (EXCLUDED.po_number, EXCLUDED.invoice_date, EXCLUDED.due_date, EXCLUDED.amount)
```

**Two-pass matching.** Payments are matched on invoice number first. If the bank memo has none, the query tries vendor, exact amount, and date, and accepts a match only when there is one possible answer.

| Match method | Payments | Share |
|---|---:|---:|
| Invoice number | 11,199 | 95.74% |
| Vendor, amount, and date | 427 | 3.65% |
| Unmatched | 71 | 0.61% |

## Testing

The generator writes an [answer key](tests/answer_key.csv) of the planted errors. The pipeline never reads it. [validate.sql](tests/validate.sql) uses a `FULL OUTER JOIN` to compare it with the results.

- All 728 planted errors were found, with no false alarms.
- The data includes traps that should *not* be flagged: installment payments, orders billed in two halves, and bank rows exported twice.
- Loading batch 1 a second time leaves every core record unchanged.

I set both the rules and the data, so a perfect score shows the logic works as designed. Real data would have errors nobody planned for.

## Recommendations

1. **Recover the $463,119 in duplicate payments first**, starting with the vendors in Q6 of the analysis.
2. **Block a payment when the invoice is already paid**, and start with checks.
3. **Match invoices to purchase orders before paying.** This would catch duplicate invoices and overbilling, worth $221,384.
4. **Require an invoice number in every payment memo.**
5. **Investigate the 45 payments with no invoice.**

## Repository guide

| File | Purpose |
|---|---|
| [docs/etl_design.md](docs/etl_design.md) | Business rules, source-to-target mapping, and requirements |
| [sql/01_setup.sql](sql/01_setup.sql) | Schemas, tables, constraints, and parsing functions |
| [sql/02_etl_procedures.sql](sql/02_etl_procedures.sql) | The ETL: parse, reject, de-duplicate, upsert, and log |
| [sql/03_load_batches.sql](sql/03_load_batches.sql) | Loads both batches in order |
| [sql/04_reconciliation.sql](sql/04_reconciliation.sql) | Payment matching and error detection |
| [sql/05_analysis.sql](sql/05_analysis.sql) | Ten business questions |
| [tests/validate.sql](tests/validate.sql) | Accuracy and rerun tests |
| [results/analysis_output.txt](results/analysis_output.txt) | Full output |

**SQL used:** stored procedures, functions, upserts, `FULL OUTER JOIN`, anti-joins, window functions, CTEs, regular expressions, JSONB, materialized views, constraints, and indexes.

## Run it

Requires PostgreSQL 13 or later. From the repository root:

```bash
createdb invoice_recon
psql -d invoice_recon -f run_all.sql
```

It ends with `ALL TESTS PASSED`. To regenerate the files, run `python3 data/generate_data.py`.

## Assumptions and limits

- Results are as of December 31, 2025.
- Payments within $1 of the invoice count as paid in full. Billing within 2% of the purchase order is accepted.
- "Recoverable" is the amount paid above what was owed. How much a vendor would return is not known.
- 29 invoice rows were rejected for missing or invalid values. They are not in the totals until someone corrects them.
