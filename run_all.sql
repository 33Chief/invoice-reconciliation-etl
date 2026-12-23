-- Builds and tests the whole project. From the repository root:
--   createdb invoice_recon
--   psql -d invoice_recon -f run_all.sql
\set ON_ERROR_STOP on
\pset pager off
\i sql/01_setup.sql
\i sql/02_etl_procedures.sql
\i sql/03_load_batches.sql
\i sql/04_reconciliation.sql
\i sql/05_analysis.sql
\i tests/validate.sql
