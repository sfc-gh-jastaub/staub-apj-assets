USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- COLD direct-call test. The previous DIAG1 measurement (8.9s for 3 docs) may have
-- been a result-cache hit, because the task had extracted those same files minutes
-- earlier. f02 has never been extracted, so this is a genuine cold measurement.
--
-- The task is suspended first so SP_START_RUN stages the documents WITHOUT the
-- pipeline running, letting us call the extractor directly and time it.
ALTER TASK TASK_PROCESS_SUBMISSION SUSPEND;

CALL SP_START_RUN('f02', 'AUTONOMOUS');

EXECUTE IMMEDIATE $$
DECLARE
  v_run STRING;
  t0 TIMESTAMP_NTZ;
  v_docs VARIANT;
  ms NUMBER;
BEGIN
  SELECT RUN_ID INTO :v_run FROM RUN WHERE FIXTURE_ID = 'f02' ORDER BY STARTED_AT DESC LIMIT 1;

  t0 := CURRENT_TIMESTAMP();
  CALL SP_EXTRACT_DOCUMENTS(:v_run) INTO :v_docs;
  ms := DATEDIFF('millisecond', :t0, CURRENT_TIMESTAMP());

  RETURN OBJECT_CONSTRUCT(
    'run_id', :v_run,
    'cold_direct_total_ms', :ms,
    'documents_found', :v_docs:documents_found,
    'extracted_income', (SELECT EXTRACTED:gross_annual_income::STRING
                         FROM DOCUMENT_EXTRACT
                         WHERE RUN_ID = :v_run AND DOC_TYPE = 'payslip'));
END;
$$;
