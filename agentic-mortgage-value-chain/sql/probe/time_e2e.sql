-- Measures wall-clock from SP_START_RUN to terminal state, which is what the
-- audience actually experiences. Uses f03 so the seeded six stay intact.
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

EXECUTE IMMEDIATE $$
DECLARE
  v_t0     TIMESTAMP_NTZ;
  v_start  VARIANT;
  v_run    STRING;
  v_status STRING;
  v_i      NUMBER DEFAULT 0;
  v_d      STRING;
BEGIN
  v_t0 := CURRENT_TIMESTAMP();
  CALL SP_START_RUN('f03', 'AUTONOMOUS') INTO :v_start;
  v_run := :v_start:run_id::STRING;

  LOOP
    SELECT STATUS INTO :v_status FROM RUN WHERE RUN_ID = :v_run;
    IF (:v_status IN ('DONE', 'FAILED', 'GATE') OR :v_i > 120) THEN BREAK; END IF;
    SELECT SYSTEM$WAIT(2) INTO :v_d;
    v_i := :v_i + 1;
  END LOOP;

  RETURN OBJECT_CONSTRUCT(
    'run_id', :v_run,
    'status', :v_status,
    'total_wall_seconds', DATEDIFF('second', :v_t0, CURRENT_TIMESTAMP()));
END;
$$;

SELECT s.ACT_NO, s.ACT_KIND, s.STATUS,
       DATEDIFF('second', s.STARTED_AT, s.FINISHED_AT) AS secs
FROM RUN_STATE s
WHERE s.RUN_ID = (SELECT RUN_ID FROM RUN WHERE FIXTURE_ID = 'f03')
ORDER BY s.ACT_NO;
