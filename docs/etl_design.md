# ETL Design and Requirements

*Fictional scenario written for a portfolio project.*

## Problem

Accounts payable tracks invoices in one system and the bank reports payments in another. The two use different formats and share no common ID. Staff compare them by hand, so payment errors are found late or not at all.

## Stakeholders

| Stakeholder | Needs to decide |
|---|---|
| Controller | How much was paid in error, and which control to fix |
| Accounts payable lead | Which vendors to contact, and which invoices to pay |
| Internal audit | Whether the numbers can be traced to the source |

## Source-to-target mapping

### Invoices

| Source column | Example of source value | Rule | Target in `core.invoices` |
|---|---|---|---|
| vendor_id | ` v0042 ` | Trim, uppercase, must exist in vendors | vendor_id |
| invoice_number | `inv-004512`, `INV 004512` | Take the six digits, add `INV` | invoice_no |
| po_number | `PO000123` | Trim, uppercase, must exist in purchase orders | po_number |
| invoice_date, due_date | `2025-03-09`, `03/09/2025` | Parse both formats, reject impossible dates | invoice_date, due_date |
| amount | `$1,234.50` | Remove symbols, must be above zero | amount |

### Bank payments

| Source column | Example of source value | Rule | Target in `core.payments` |
|---|---|---|---|
| bank_txn_id | `TXN0000123` | Unique key, repeats are export errors | bank_txn_id |
| payee | `SUMMIT PRINTING LLC` | Remove punctuation and legal suffix, match to vendor name | vendor_id |
| payment_date | `03/09/2025` | Parse both formats | payment_date |
| amount | `-1234.50`, `(1,234.50)` | Remove symbols and the debit sign | amount |
| memo | `Inv pmt - INV-004512` | Extract the invoice number, or leave empty | invoice_ref |

## Business rules

| ID | Rule |
|---|---|
| BR-1 | An invoice is identified by vendor and invoice number together, because vendors can reuse each other's numbers. |
| BR-2 | A later batch can correct an earlier record. An earlier batch never replaces a later one. |
| BR-3 | A row that fails a check is set aside with a reason. It is never silently dropped. |
| BR-4 | A payment with no invoice number is matched on vendor, amount, and date only if there is exactly one possible invoice. |
| BR-5 | Two payments that each cover the full invoice are a duplicate. Installments that add up to the invoice are not. |
| BR-6 | A second invoice for the same vendor, order, and amount is a duplicate only if it takes the order over its approved total. |

## User stories

**US-1.** As the controller, I want payment errors totaled by type, so that I know which control to fix first.
- Given an error, when it is reported, then its dollar amount is counted once.
- *Delivered by:* Q5, Q7

**US-2.** As the accounts payable lead, I want a list of vendors ranked by recoverable amount, so that I can contact the largest first.
- *Delivered by:* Q6

**US-3.** As an auditor, I want every source row accounted for, so that I can trust the totals.
- Given a batch, when it loads, then rows read must equal duplicates, rejections, inserts, updates, and unchanged rows combined.
- Given a batch that doesn't balance, when it loads, then the whole batch is rolled back.
- *Delivered by:* `etl.batch_log`, Q1, Q2

**US-4.** As a data analyst, I want to load a batch again safely, so that a failed run can be repeated.
- Given a batch that is already loaded, when I run it again, then no core record changes.
- *Delivered by:* test T2

## Open questions for stakeholders

1. Is $1 the right tolerance for small payment differences?
2. Who corrects rejected rows, and how quickly?
3. Are vendor credits handled in another system? They would lower the recoverable total.
