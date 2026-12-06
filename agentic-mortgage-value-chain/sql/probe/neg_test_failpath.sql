-- Negative tests for the act-4 failure-path fixes.
-- Proves: (a) a genuine SQL fault is now REPORTABLE rather than being destroyed
-- by the exception handler's own `invalid identifier 'SQLCODE'`, and (b) a reset
-- refuses to wipe a live run.
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

-- Clean slate. Forced, because prior test runs may be left mid-flight.
CALL SP_RESET_RUNS(TRUE);

-- ---------------------------------------------------------------- TEST 1 ----
-- Missing APPLICATION_RECORD row must yield FAILED_AT_4 / NO_APPLICATION_RECORD,
-- NOT a NOT NULL violation on AGENT_AUDIT.PROMPT and NOT an SQLCODE error.
EXECUTE IMMEDIATE $$
DECLARE
  v_start VARIANT;
  v_run   STRING;
  v_res   VARIANT;
BEGIN
  CALL SP_START_RUN('f01', 'AUTONOMOUS') INTO :v_start;
  v_run := :v_start:run_id::STRING;

  DELETE FROM APPLICATION_RECORD WHERE RUN_ID = :v_run;

  CALL SP_RUN_ACTS(:v_run, 4) INTO :v_res;

  RETURN OBJECT_CONSTRUCT(
    'test', 'T1_missing_application_record',
    'run_id', :v_run,
    'result', :v_res,
    'pass', (:v_res:state::STRING = 'FAILED_AT_4'
             AND :v_res:error::STRING = 'NO_APPLICATION_RECORD')
  );
END;
$$;

-- The failure must also be recorded legibly in the audit trail, not swallowed.
SELECT ACT_NO, STATUS, LEFT(TO_JSON(OUTPUT_PAYLOAD), 220) AS err
FROM RUN_STATE
WHERE RUN_ID = (SELECT MAX(RUN_ID) FROM RUN)
ORDER BY ACT_NO;

-- ---------------------------------------------------------------- TEST 2 ----
-- Act 3 must refuse to report success on a zero-row update.
EXECUTE IMMEDIATE $$
DECLARE
  v_start VARIANT;
  v_run   STRING;
  v_res   VARIANT;
BEGIN
  CALL SP_RESET_RUNS(TRUE) INTO :v_res;
  CALL SP_START_RUN('f02', 'AUTONOMOUS') INTO :v_start;
  v_run := :v_start:run_id::STRING;

  DELETE FROM APPLICATION_RECORD WHERE RUN_ID = :v_run;

  CALL SP_RUN_ACTS(:v_run, 3) INTO :v_res;

  RETURN OBJECT_CONSTRUCT(
    'test', 'T2_act3_zero_row_noop',
    'result', :v_res,
    'pass', (:v_res:state::STRING = 'FAILED_AT_3')
  );
END;
$$;

-- ---------------------------------------------------------------- TEST 3 ----
-- A reset must refuse while a run is in flight, and comply when forced.
EXECUTE IMMEDIATE $$
DECLARE
  v_start  VARIANT;
  v_soft   VARIANT;
  v_forced VARIANT;
BEGIN
  CALL SP_RESET_RUNS(TRUE) INTO :v_soft;
  CALL SP_START_RUN('f03', 'AUTONOMOUS') INTO :v_start;

  CALL SP_RESET_RUNS()     INTO :v_soft;    -- expect reset = FALSE
  CALL SP_RESET_RUNS(TRUE) INTO :v_forced;  -- expect reset = TRUE

  RETURN OBJECT_CONSTRUCT(
    'test', 'T3_reset_guard',
    'soft', :v_soft, 'forced', :v_forced,
    'pass', (:v_soft:reset = FALSE AND :v_forced:reset = TRUE)
  );
END;
$$;
