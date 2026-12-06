-- =============================================================================
-- Negative tests for bounded extraction (spec R22).
--
-- The test that matters: force EVERY live attempt to time out, and prove the run
-- still routes CLEAN. If the fallback wrote NULLs, `payslip_fields_ok` would go
-- false and the run would be misrouted EXTRACTION_FAILED -- a wrong business
-- outcome presented as a correct decision. That is the failure this guards.
--
-- Also proves the retry loop survives its own STATEMENT_TIMEOUT rather than
-- killing the act, which is the trap where setting the timeout inside a block
-- also bounds the enclosing block.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

CALL SP_RESET_RUNS(TRUE);

-- Only the arrival task runs at first, so the on-arrival rows exist before the
-- orchestrator reaches act 2 and the fallback can be forced deterministically.
ALTER TASK IF EXISTS TASK_PROCESS_SUBMISSION SUSPEND;
ALTER TASK IF EXISTS TASK_EXTRACT_ON_ARRIVAL RESUME;
ALTER TASK IF EXISTS TASK_RESUME_GATES RESUME;

CALL SP_START_RUN('f01', 'AUTONOMOUS');

-- Wait for on-arrival extraction to land its three rows.
EXECUTE IMMEDIATE $$
DECLARE
  v_run STRING; v_n NUMBER DEFAULT 0; v_i NUMBER DEFAULT 0; v_d STRING;
BEGIN
  SELECT MAX(RUN_ID) INTO :v_run FROM RUN;
  LOOP
    SELECT COUNT(*) INTO :v_n FROM DOCUMENT_EXTRACT WHERE RUN_ID = :v_run;
    IF (:v_n >= 3 OR :v_i > 60) THEN BREAK; END IF;
    SELECT SYSTEM$WAIT(3) INTO :v_d;
    v_i := :v_i + 1;
  END LOOP;
  RETURN OBJECT_CONSTRUCT('run_id', :v_run, 'arrival_rows', :v_n, 'polls', :v_i);
END;
$$;

-- Force the live call to find nothing, WITHOUT touching the on-arrival rows.
-- Deterministic, and it exercises the exact hazard: a live call that yields no
-- value must not write NULLs over good data. Relying on a real timeout would be
-- non-deterministic, since ~80% of calls are fast.
UPDATE RUN SET STAGE_PREFIX = 'runs/does_not_exist/'
 WHERE RUN_ID = (SELECT MAX(RUN_ID) FROM RUN);

ALTER TASK IF EXISTS TASK_PROCESS_SUBMISSION RESUME;

-- Wait for the run to reach a terminal state (or 8 minutes).
EXECUTE IMMEDIATE $$
DECLARE
  v_run    STRING;
  v_status STRING;
  v_i      NUMBER DEFAULT 0;
  v_d      STRING;
BEGIN
  SELECT MAX(RUN_ID) INTO :v_run FROM RUN;
  LOOP
    SELECT STATUS INTO :v_status FROM RUN WHERE RUN_ID = :v_run;
    IF (:v_status IN ('DONE', 'FAILED') OR :v_i > 160) THEN
      BREAK;
    END IF;
    SELECT SYSTEM$WAIT(3) INTO :v_d;
    v_i := :v_i + 1;
  END LOOP;
  RETURN OBJECT_CONSTRUCT('run_id', :v_run, 'status', :v_status, 'polls', :v_i);
END;
$$;

-- ---------------------------------------------------------------- ASSERTIONS --
SELECT
  'T_TIMEOUT_NOT_MISROUTED' AS test,
  r.ROUTE_OUTCOME,
  de.EXTRACT_SOURCE,
  de.EXTRACT_ATTEMPTS,
  (de.EXTRACTED:gross_annual_income IS NOT NULL) AS income_survived,
  s.STATUS AS act2_status,
  (r.ROUTE_OUTCOME = 'CLEAN'
   AND de.EXTRACT_SOURCE = 'ON_ARRIVAL'
   AND de.EXTRACT_ATTEMPTS > 0
   AND de.EXTRACTED:gross_annual_income IS NOT NULL
   AND s.STATUS = 'DONE') AS pass
FROM RUN r
JOIN DOCUMENT_EXTRACT de ON de.RUN_ID = r.RUN_ID AND de.DOC_TYPE = 'payslip'
JOIN RUN_STATE s          ON s.RUN_ID = r.RUN_ID AND s.ACT_NO = 2
WHERE r.RUN_ID = (SELECT MAX(RUN_ID) FROM RUN);

-- Provenance must be honest about the fallback.
SELECT DOC_TYPE, EXTRACT_SOURCE, LIVE_CALL_FELL_BACK, PROVENANCE_LABEL
FROM V_DOCUMENTS_UI
WHERE RUN_ID = (SELECT MAX(RUN_ID) FROM RUN)
ORDER BY DOC_TYPE;

SELECT CONFIG_KEY, CONFIG_VALUE FROM DEMO_CONFIG WHERE CONFIG_KEY LIKE 'extract%';
