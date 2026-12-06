USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- Decisive test: AI_EXTRACT alone (no AI_PARSE_DOCUMENT) on the document that
-- act 2 hangs on. If this returns promptly, AI_PARSE_DOCUMENT is the culprit and
-- can be dropped from the pipeline.
SELECT
  CURRENT_TIMESTAMP() AS started_at,
  AI_EXTRACT(
    file => TO_FILE('@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY', 'f01/bank_statement.pdf'),
    responseFormat => {
      'account_holder': 'The full name of the account holder',
      'closing_balance': 'The closing balance as a number, digits only, no currency symbol or commas'
    }
  ):response AS extracted,
  CURRENT_TIMESTAMP() AS finished_at;
