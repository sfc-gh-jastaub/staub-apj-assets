-- Can EXECUTE TASK be issued (a) from a session against a TRIGGERED task, and
-- (b) from inside a stored procedure? ALTER SESSION and REMOVE are both barred
-- inside procedures, so this cannot be assumed.
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

-- (a) session-level, against a triggered task with a WHEN condition
EXECUTE TASK TASK_PROCESS_SUBMISSION;

-- (b) inside a procedure, via EXECUTE IMMEDIATE
CREATE OR REPLACE PROCEDURE SP_TEST_KICK()
RETURNS STRING
LANGUAGE SQL
AS
$$
BEGIN
  EXECUTE IMMEDIATE 'EXECUTE TASK MORTGAGE_DEMO.CORE.TASK_PROCESS_SUBMISSION';
  RETURN 'kick_ok';
EXCEPTION
  WHEN OTHER THEN
    RETURN 'kick_failed: ' || :SQLERRM;
END;
$$;

CALL SP_TEST_KICK();
