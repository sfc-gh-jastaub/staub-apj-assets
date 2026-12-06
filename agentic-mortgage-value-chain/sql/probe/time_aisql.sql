USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- Which call is slow: AI_PARSE_DOCUMENT (LAYOUT) or AI_EXTRACT?
-- Timed separately on the bank statement, which is the document act 2 stalled on.
EXECUTE IMMEDIATE $$
DECLARE
  t0 TIMESTAMP_NTZ;
  parse_ms NUMBER;
  extract_ms NUMBER;
  p STRING;
  e VARIANT;
  v_path STRING;
BEGIN
  SELECT RELATIVE_PATH INTO :v_path
  FROM DIRECTORY(@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY)
  WHERE RELATIVE_PATH = 'f01/bank_statement.pdf';

  t0 := CURRENT_TIMESTAMP();
  SELECT AI_PARSE_DOCUMENT(
           TO_FILE('@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY', :v_path),
           {'mode': 'LAYOUT'}):content::STRING
  INTO :p;
  parse_ms := DATEDIFF('millisecond', :t0, CURRENT_TIMESTAMP());

  t0 := CURRENT_TIMESTAMP();
  SELECT AI_EXTRACT(
           file => TO_FILE('@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY', :v_path),
           responseFormat => {
             'account_holder': 'The full name of the account holder',
             'closing_balance': 'The closing balance as a number, digits only'
           }):response
  INTO :e;
  extract_ms := DATEDIFF('millisecond', :t0, CURRENT_TIMESTAMP());

  RETURN OBJECT_CONSTRUCT(
    'path', :v_path,
    'parse_ms', :parse_ms,
    'parse_chars', LENGTH(:p),
    'extract_ms', :extract_ms,
    'extracted', :e);
END;
$$;
