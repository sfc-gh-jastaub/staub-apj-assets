-- =============================================================================
-- 07_lifecycle.sql — start_run, revert_run, reset_runs
-- WI-2 · spec R13, R14, R15, R16, R17, R20, C8, C13
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/07_lifecycle.sql
--
-- This file is where re-runnability is enforced. Four things matter:
--
-- 1. THE FIXTURE CLAIM IS ATOMIC (spec R13, C13). A conditional UPDATE guarded on
--    STATUS='AVAILABLE'; if it affects zero rows the claim lost a race and the
--    start fails rather than proceeding. No advisory locks, no application mutex.
--
-- 2. STAGE PATHS MUST BE LITERALS, SO PATH-BUILDING NEEDS DYNAMIC SQL.
--    Both COPY FILES and REMOVE require literal constants for their locations —
--    "The values cannot be SQL variables" per the COPY FILES reference. Every
--    per-run path here is therefore assembled into a string and run through
--    EXECUTE IMMEDIATE. This is not stylistic; the direct form does not compile.
--
-- 3. THE STAGE REFRESH IS LOAD-BEARING (spec R14). AUTO_REFRESH does not fire for
--    internal-stage writes, so without the explicit ALTER STAGE ... REFRESH the
--    directory table never changes, the stream never has data, and the task never
--    fires — with no error anywhere. The refresh is what makes the run start.
--
-- 4. REVERT DELETES ROWS ONLY; STAGED FILES ARE LEFT IN PLACE (spec R15, rev 5).
--    REMOVE cannot execute inside ANY stored procedure — confirmed for a direct
--    statement, for EXECUTE IMMEDIATE, and for a Snowpark Python proc calling
--    session.sql(): all fail with "Unsupported statement type 'REMOVE_FILES'".
--    (COPY FILES and ALTER STAGE ... REFRESH are both fine; it is specifically
--    file deletion.) Leaving the files is safe rather than merely expedient:
--      * every run writes to its own runs/<run_id>/ prefix, so a re-run of the
--        same fixture cannot collide with a reverted run's files;
--      * SP_EXTRACT_DOCUMENTS reads only the current run's prefix;
--      * SP_PROCESS_SUBMISSIONS ignores stream rows whose run_id has no RUNNING
--        RUN row, so a reverted run's files can never restart anything.
--    Sweep them with gen/clean_stage.sh when the stage gets untidy.
--
-- 5. REVERT ENUMERATES EVERY RUN-SCOPED TABLE (spec R15, C8). The list below and
--    the A11 assertion in 99_verify.sql must stay in step. If a table is added
--    later and missed here, the assertion fails loudly rather than leaving
--    orphaned rows that quietly corrupt the next run.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- =============================================================================
-- SP_START_RUN — claim a fixture, stage its documents, let the stream do the rest.
--
-- Deliberately does NOT run the pipeline. Dropping the documents is what starts
-- it (spec R1); calling the walker directly here would make the whole
-- event-driven claim a fiction.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_START_RUN(P_FIXTURE_ID STRING, P_MODE STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Claims a fixture atomically, copies its documents to a run-scoped prefix, refreshes the stage.'
AS
$$
DECLARE
  v_fixture STRING;
  v_run_id  STRING;
  v_prefix  STRING;
  v_claimed NUMBER;
  v_docs    NUMBER;
BEGIN
  IF (:P_MODE NOT IN ('AUTONOMOUS', 'GATED')) THEN
    RETURN OBJECT_CONSTRUCT('started', FALSE, 'reason', 'mode must be AUTONOMOUS or GATED');
  END IF;

  -- Pick the fixture: the named one, or the next available.
  IF (:P_FIXTURE_ID IS NULL OR :P_FIXTURE_ID = '') THEN
    SELECT MIN(FIXTURE_ID) INTO :v_fixture FROM FIXTURE WHERE STATUS = 'AVAILABLE';
    IF (:v_fixture IS NULL) THEN
      RETURN OBJECT_CONSTRUCT('started', FALSE,
        'reason', 'No AVAILABLE fixture. Revert a run, or call SP_RESET_RUNS().');
    END IF;
  ELSE
    v_fixture := :P_FIXTURE_ID;
  END IF;

  -- Run id embeds the fixture so a stage path is self-describing during a demo.
  v_run_id := 'R' || TO_CHAR(CURRENT_TIMESTAMP(), 'YYYYMMDDHH24MISS') || '_' || :v_fixture;
  v_prefix := 'runs/' || :v_run_id || '/';

  -- ---- the atomic claim (spec R13, C13) ------------------------------------
  UPDATE FIXTURE
  SET STATUS = 'CLAIMED', CLAIMED_BY_RUN_ID = :v_run_id
  WHERE FIXTURE_ID = :v_fixture AND STATUS = 'AVAILABLE';

  v_claimed := SQLROWCOUNT;

  IF (:v_claimed = 0) THEN
    -- Either the fixture is unknown, or a concurrent session claimed it first.
    -- Failing here is the point (spec R20): two runs must not share a fixture.
    RETURN OBJECT_CONSTRUCT('started', FALSE, 'fixture_id', :v_fixture,
      'reason', 'Fixture is not AVAILABLE — already claimed, already used, or unknown.');
  END IF;

  INSERT INTO RUN (RUN_ID, FIXTURE_ID, MODE, STATUS, STAGE_PREFIX, STARTED_AT)
  VALUES (:v_run_id, :v_fixture, :P_MODE, 'RUNNING', :v_prefix, CURRENT_TIMESTAMP());

  INSERT INTO APPLICATION_RECORD
    (RUN_ID, APP_ID, FIXTURE_ID, APPLICANT_NAME,
     DECLARED_ANNUAL_INCOME, DECLARED_PURCHASE_PRICE, DOCUMENTS_REQUIRED)
  SELECT
    :v_run_id,
    'APP-' || SUBSTR(:v_run_id, 10, 10),
    f.FIXTURE_ID,
    f.APPLICANT_NAME,
    f.DECLARED_ANNUAL_INCOME,
    f.DECLARED_PURCHASE_PRICE,
    (SELECT ARRAY_SIZE(SPLIT(CONFIG_VALUE, ',')) FROM DEMO_CONFIG
      WHERE CONFIG_KEY = 'required_document_types')
  FROM FIXTURE f WHERE f.FIXTURE_ID = :v_fixture;

  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:v_run_id, 'INFO', NULL,
          'Run created for fixture ' || :v_fixture || ' in ' || :P_MODE
          || ' mode. Copying documents to ' || :v_prefix);

  -- ---- server-side document copy (spec R14) --------------------------------
  -- COPY FILES rather than PUT: a stored procedure has no local filesystem.
  -- Dynamic SQL because stage locations must be literals.
  EXECUTE IMMEDIATE
    'COPY FILES INTO @MORTGAGE_DEMO.CORE.BROKER_DROP/' || :v_prefix ||
    ' FROM @MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY/' || :v_fixture || '/';

  -- ---- the refresh that actually starts the workflow -----------------------
  ALTER STAGE MORTGAGE_DEMO.CORE.BROKER_DROP REFRESH;

  SELECT COUNT(*) INTO :v_docs
  FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP)
  WHERE RELATIVE_PATH LIKE :v_prefix || '%';

  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:v_run_id, 'INFO', 1,
          :v_docs || ' documents landed. Directory table refreshed; the stream now has data '
          || 'and the triggered task will fire.');

  -- ---- kick the tasks so the demo does not wait on the poll cycle ------------
  -- A triggered task evaluates its WHEN condition on a ~30s cycle, which is dead
  -- air in front of an audience. EXECUTE TASK runs it now.
  --
  -- This does NOT bypass the event-driven mechanism (spec R1): the stream is still
  -- the trigger and the task is still the executor. This only removes the polling
  -- delay. If the kick fails for any reason -- including a task already executing
  -- under ALLOW_OVERLAPPING_EXECUTION = FALSE -- it is swallowed, and the run
  -- simply starts on the normal poll cycle instead. The accelerator must never be
  -- able to break the thing it accelerates.
  --
  -- Extraction is kicked first so its rows are landing while act 1 runs, which is
  -- what keeps act 2's poll short.
  BEGIN
    EXECUTE IMMEDIATE 'EXECUTE TASK MORTGAGE_DEMO.CORE.TASK_EXTRACT_ON_ARRIVAL';
  EXCEPTION
    WHEN OTHER THEN NULL;
  END;

  BEGIN
    EXECUTE IMMEDIATE 'EXECUTE TASK MORTGAGE_DEMO.CORE.TASK_PROCESS_SUBMISSION';
  EXCEPTION
    WHEN OTHER THEN NULL;
  END;

  RETURN OBJECT_CONSTRUCT(
    'started',        TRUE,
    'run_id',         :v_run_id,
    'fixture_id',     :v_fixture,
    'mode',           :P_MODE,
    'stage_prefix',   :v_prefix,
    'documents_staged', :v_docs);
END;
$$;

-- =============================================================================
-- SP_REVERT_RUN — remove a run entirely so its fixture can be run again.
--
-- Refuses while RUNNING (spec R17): deleting rows from under a live task would
-- leave the walker writing into a run that no longer exists. GATE, FAILED and
-- DONE are all revertable.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_REVERT_RUN(P_RUN_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Deletes a run across every run-scoped table and removes its stage prefix (spec R15).'
AS
$$
DECLARE
  v_status  STRING;
  v_fixture STRING;
  v_prefix  STRING;
  v_before  NUMBER;
  v_after   NUMBER;
BEGIN
  SELECT STATUS, FIXTURE_ID, STAGE_PREFIX
  INTO :v_status, :v_fixture, :v_prefix
  FROM RUN WHERE RUN_ID = :P_RUN_ID;

  IF (:v_status IS NULL) THEN
    RETURN OBJECT_CONSTRUCT('reverted', FALSE, 'reason', 'No such run: ' || :P_RUN_ID);
  END IF;

  -- ---- the mid-flight guard (spec R17) -------------------------------------
  IF (:v_status = 'RUNNING') THEN
    RETURN OBJECT_CONSTRUCT('reverted', FALSE, 'run_id', :P_RUN_ID, 'status', :v_status,
      'reason', 'Run is RUNNING. Nothing deleted. Wait for it to reach DONE, GATE or FAILED.');
  END IF;

  -- Count first so the caller gets evidence rather than a bare success.
  -- Written as one COUNT(*) over a UNION ALL rather than a sum of scalar
  -- subqueries: Snowflake Scripting rejects INTO when the select list is built
  -- from subquery expressions ('INTO clause is not allowed in this context').
  SELECT COUNT(*) INTO :v_before FROM (
    SELECT RUN_ID FROM RUN                WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM RUN_STATE          WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM AGENT_AUDIT        WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM DOCUMENT_EXTRACT   WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM EVENT_LOG          WHERE RUN_ID = :P_RUN_ID
  ) AS all_rows;

  -- ---- staged documents are deliberately NOT removed --------------------
  -- REMOVE cannot run inside a stored procedure (see header note 4). The files
  -- are inert: the prefix is unique to this run_id and nothing reads it once the
  -- RUN row is gone.

  -- ---- cascade delete, every run-scoped table enumerated (spec C8) --------
  -- Keep this list in step with the A11 assertion in 99_verify.sql.
  DELETE FROM RUN_STATE          WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM AGENT_AUDIT        WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM DOCUMENT_EXTRACT   WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM EVENT_LOG          WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM RUN                WHERE RUN_ID = :P_RUN_ID;

  SELECT COUNT(*) INTO :v_after FROM (
    SELECT RUN_ID FROM RUN                WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM RUN_STATE          WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM AGENT_AUDIT        WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM DOCUMENT_EXTRACT   WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID
    UNION ALL SELECT RUN_ID FROM EVENT_LOG          WHERE RUN_ID = :P_RUN_ID
  ) AS all_rows;

  -- ---- release the fixture (spec R15) -------------------------------------
  UPDATE FIXTURE
  SET STATUS = 'AVAILABLE', CLAIMED_BY_RUN_ID = NULL
  WHERE FIXTURE_ID = :v_fixture;

  RETURN OBJECT_CONSTRUCT(
    'reverted',          TRUE,
    'run_id',            :P_RUN_ID,
    'prior_status',      :v_status,
    'fixture_released',  :v_fixture,
    'rows_deleted',      :v_before,
    'rows_remaining',    :v_after,
    'stage_prefix_left', :v_prefix,
    'note',              'Rows removed and fixture released. Staged files left in place — REMOVE is not permitted inside a stored procedure. They are inert; sweep with gen/clean_stage.sh.');
EXCEPTION
  WHEN OTHER THEN
    RETURN OBJECT_CONSTRUCT('reverted', FALSE, 'run_id', :P_RUN_ID,
      'sqlerrm', SQLERRM,
      'reason', 'Revert aborted. Inspect before retrying — the run may be partially removed.');
END;
$$;

-- =============================================================================
-- SP_RESET_RUNS — clear every run, keep objects and fixtures. Between demos.
-- =============================================================================
-- Takes P_FORCE because an unguarded reset mid-flight is genuinely destructive:
-- it deletes the APPLICATION_RECORD row out from under a task that is still
-- walking acts, which then fails at act 4 building a prompt from a row that no
-- longer exists. Snowflake SQL procedures do not support default argument
-- values, so the zero-arg form below delegates with FALSE.
CREATE OR REPLACE PROCEDURE SP_RESET_RUNS(P_FORCE BOOLEAN)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Clears all runs and returns every fixture to AVAILABLE. Refuses while a run is in flight unless P_FORCE.'
AS
$$
DECLARE
  v_runs NUMBER;
  v_live NUMBER;
BEGIN
  SELECT COUNT(*) INTO :v_live FROM RUN WHERE STATUS NOT IN ('DONE', 'FAILED');

  IF (:v_live > 0 AND NOT COALESCE(:P_FORCE, FALSE)) THEN
    RETURN OBJECT_CONSTRUCT('reset', FALSE, 'live_runs', :v_live,
      'reason', 'Run in flight. Wait for it, or re-call as SP_RESET_RUNS(TRUE) to override.');
  END IF;

  SELECT COUNT(*) INTO :v_runs FROM RUN;

  -- No REMOVE here either (see header note 4). Files under runs/ are left; use
  -- gen/clean_stage.sh to sweep the stage between demos if desired.

  DELETE FROM RUN_STATE;
  DELETE FROM AGENT_AUDIT;
  DELETE FROM DOCUMENT_EXTRACT;
  DELETE FROM APPLICATION_RECORD;
  DELETE FROM EVENT_LOG;
  DELETE FROM RUN;

  UPDATE FIXTURE SET STATUS = 'AVAILABLE', CLAIMED_BY_RUN_ID = NULL;

  -- Drain both streams so a reset does not leave a stale wake pending, which
  -- would otherwise fire the task against runs that no longer exist.
  CREATE OR REPLACE TEMPORARY TABLE _drain_a AS SELECT * FROM BROKER_SUBMISSION_STREAM;
  CREATE OR REPLACE TEMPORARY TABLE _drain_b AS SELECT * FROM RUN_STATE_STREAM;
  CREATE OR REPLACE TEMPORARY TABLE _drain_c AS SELECT * FROM BROKER_EXTRACT_STREAM;

  RETURN OBJECT_CONSTRUCT('reset', TRUE, 'runs_cleared', :v_runs,
                          'forced', COALESCE(:P_FORCE, FALSE),
                          'fixtures_available', (SELECT COUNT(*) FROM FIXTURE),
                          'note', 'Staged files under runs/ left in place; sweep with gen/clean_stage.sh.');
END;
$$;

-- Zero-arg overload keeps existing callers working, safely (non-forcing).
CREATE OR REPLACE PROCEDURE SP_RESET_RUNS()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Non-forcing reset. Delegates to SP_RESET_RUNS(FALSE).'
AS
$$
DECLARE
  v_out VARIANT;
BEGIN
  CALL SP_RESET_RUNS(FALSE) INTO :v_out;
  RETURN :v_out;
END;
$$;

-- Probe procedures are no longer needed.
DROP PROCEDURE IF EXISTS SP_TEST_REMOVE();
DROP PROCEDURE IF EXISTS SP_TEST_REMOVE_PY(STRING);

SHOW PROCEDURES LIKE 'SP_%RUN%' IN SCHEMA MORTGAGE_DEMO.CORE;
SELECT 'lifecycle created' AS status;
