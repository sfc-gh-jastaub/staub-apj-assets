-- =============================================================================
-- 06_orchestration.sql — the six-act walk, failure path, gates, resume
-- WI-2 · spec R2, R7, R8, R19, C3, C12
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/06_orchestration.sql
--
-- Shape:
--   SP_RUN_ACTS(run_id, start_act)   the walker. Runs acts start_act..6.
--   SP_PROCESS_SUBMISSIONS()         called by the triggered task on file arrival.
--   SP_RESUME_GATED_RUNS()           called by the gate-resume task on approval.
--   TASK_PROCESS_SUBMISSION          serverless, WHEN stream has data.
--   TASK_RESUME_GATES                serverless, WHEN RUN_STATE stream has data.
--
-- Two design decisions worth understanding before editing:
--
-- 1. FAILURE IS DETECTED BY INSPECTION, NOT BY EXCEPTION (spec R19).
--    DATA_AGENT_RUN returns {code, error_code, message} on failure and execution
--    continues normally — a WHEN OTHER handler around it never fires. So every
--    agent call checks :result:__is_error. The EXCEPTION block is retained for
--    genuine SQL errors only, and is the secondary path.
--
-- 2. THE RESUME TASK IS STATE-DRIVEN, NOT STREAM-CONTENT-DRIVEN (spec R8).
--    The stream on RUN_STATE is used only as a WAKE SIGNAL; the procedure then
--    recomputes what needs resuming from current table state. This makes a
--    replayed or duplicated stream event harmless by construction, rather than
--    relying on getting stream-consumption semantics exactly right. With two
--    gates per gated run, the replay path is the normal path, not an edge case.
--
-- Routing (spec R7): INCOMPLETE and EXTRACTION_FAILED terminate before act 4, so
-- those runs record acts 1,2,3,6 (four rows). CLEAN and FLAGGED record all six.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- Stream over RUN_STATE: the wake signal for gate approvals.
CREATE OR REPLACE STREAM RUN_STATE_STREAM
  ON TABLE RUN_STATE
  COMMENT = 'Wake signal for TASK_RESUME_GATES. Content is not authoritative (spec R8).';

-- -----------------------------------------------------------------------------
-- Small helpers, so the walker reads as the sequence of acts rather than as
-- bookkeeping.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE SP_LOG(P_RUN_ID STRING, P_LEVEL STRING, P_ACT_NO NUMBER, P_MSG STRING)
RETURNS STRING LANGUAGE SQL
AS
$$
BEGIN
  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:P_RUN_ID, :P_LEVEL, :P_ACT_NO, :P_MSG);
  RETURN 'ok';
END;
$$;

CREATE OR REPLACE PROCEDURE SP_ACT_START(P_RUN_ID STRING, P_ACT_NO NUMBER, P_INPUT VARIANT)
RETURNS STRING LANGUAGE SQL
COMMENT = 'Insert or reset an act row as RUNNING (spec C12: rows appear at act start).'
AS
$$
DECLARE
  v_kind STRING;
BEGIN
  SELECT ACT_KIND INTO :v_kind FROM ACT_DEFINITION WHERE ACT_NO = :P_ACT_NO;

  MERGE INTO RUN_STATE t
  USING (SELECT :P_RUN_ID AS RUN_ID, :P_ACT_NO AS ACT_NO) s
    ON t.RUN_ID = s.RUN_ID AND t.ACT_NO = s.ACT_NO
  WHEN MATCHED THEN UPDATE SET
    STATUS = 'RUNNING', ACT_KIND = :v_kind, STARTED_AT = CURRENT_TIMESTAMP(),
    FINISHED_AT = NULL, INPUT_PAYLOAD = :P_INPUT, OUTPUT_PAYLOAD = NULL,
    IS_GATE = FALSE
  WHEN NOT MATCHED THEN INSERT
    (RUN_ID, ACT_NO, ACT_KIND, STATUS, STARTED_AT, INPUT_PAYLOAD)
  VALUES (:P_RUN_ID, :P_ACT_NO, :v_kind, 'RUNNING', CURRENT_TIMESTAMP(), :P_INPUT);

  RETURN 'ok';
END;
$$;

CREATE OR REPLACE PROCEDURE SP_ACT_DONE(P_RUN_ID STRING, P_ACT_NO NUMBER, P_OUTPUT VARIANT)
RETURNS STRING LANGUAGE SQL
AS
$$
BEGIN
  UPDATE RUN_STATE
  SET STATUS = 'DONE', FINISHED_AT = CURRENT_TIMESTAMP(), OUTPUT_PAYLOAD = :P_OUTPUT
  WHERE RUN_ID = :P_RUN_ID AND ACT_NO = :P_ACT_NO;
  RETURN 'ok';
END;
$$;

CREATE OR REPLACE PROCEDURE SP_ACT_FAIL(P_RUN_ID STRING, P_ACT_NO NUMBER, P_ERROR VARIANT)
RETURNS STRING LANGUAGE SQL
COMMENT = 'Terminal failure for an act and its run (spec R19).'
AS
$$
DECLARE
  v_msg STRING;
BEGIN
  UPDATE RUN_STATE
  SET STATUS = 'FAILED', FINISHED_AT = CURRENT_TIMESTAMP(), OUTPUT_PAYLOAD = :P_ERROR
  WHERE RUN_ID = :P_RUN_ID AND ACT_NO = :P_ACT_NO;

  UPDATE RUN
  SET STATUS = 'FAILED', FINISHED_AT = CURRENT_TIMESTAMP(), ERROR_PAYLOAD = :P_ERROR
  WHERE RUN_ID = :P_RUN_ID;

  -- TO_JSON over a bound VARIANT is not a legal expression inside a VALUES
  -- clause ("Invalid expression ... in VALUES clause"), so the message has to be
  -- built in its own assignment statement and bound as a plain string. This was
  -- the third defect in this same failure path: the guard detected the fault, the
  -- handler could report it, and then LOGGING it threw.
  v_msg := 'Act ' || :P_ACT_NO || ' FAILED: ' || LEFT(TO_JSON(:P_ERROR), 400);

  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:P_RUN_ID, 'ERROR', :P_ACT_NO, :v_msg);
  RETURN 'failed';
END;
$$;

CREATE OR REPLACE PROCEDURE SP_ACT_GATE(P_RUN_ID STRING, P_ACT_NO NUMBER, P_INPUT VARIANT)
RETURNS STRING LANGUAGE SQL
COMMENT = 'Park an act awaiting human approval (spec R8). The approval is a table write.'
AS
$$
DECLARE
  v_kind STRING;
BEGIN
  SELECT ACT_KIND INTO :v_kind FROM ACT_DEFINITION WHERE ACT_NO = :P_ACT_NO;

  MERGE INTO RUN_STATE t
  USING (SELECT :P_RUN_ID AS RUN_ID, :P_ACT_NO AS ACT_NO) s
    ON t.RUN_ID = s.RUN_ID AND t.ACT_NO = s.ACT_NO
  WHEN MATCHED THEN UPDATE SET
    STATUS = 'GATE', IS_GATE = TRUE, ACT_KIND = :v_kind,
    STARTED_AT = COALESCE(t.STARTED_AT, CURRENT_TIMESTAMP()),
    FINISHED_AT = NULL, INPUT_PAYLOAD = :P_INPUT
  WHEN NOT MATCHED THEN INSERT
    (RUN_ID, ACT_NO, ACT_KIND, STATUS, IS_GATE, STARTED_AT, INPUT_PAYLOAD)
  VALUES (:P_RUN_ID, :P_ACT_NO, :v_kind, 'GATE', TRUE, CURRENT_TIMESTAMP(), :P_INPUT);

  UPDATE RUN SET STATUS = 'GATE' WHERE RUN_ID = :P_RUN_ID;

  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:P_RUN_ID, 'GATE', :P_ACT_NO,
          'Act ' || :P_ACT_NO || ' parked awaiting approval. Nothing further runs until a row is written.');
  RETURN 'gated';
END;
$$;

-- =============================================================================
-- SP_RUN_ACTS — the walker.
--
-- Runs acts start_act..6 for one run. Returns a summary VARIANT. Never raises:
-- failures are recorded and returned (spec R19).
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_RUN_ACTS(P_RUN_ID STRING, P_START_ACT NUMBER)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Walks the six acts from P_START_ACT. Gate-aware, failure-aware, resumable.'
AS
$$
DECLARE
  v_mode        STRING;
  v_route       STRING;
  v_docs        VARIANT;
  v_score       VARIANT;
  v_prompt      STRING;
  v_res         VARIANT;
  v_verdict     VARIANT;
  v_prog        VARIANT;
  v_ignored     STRING;
  v_terminal    BOOLEAN DEFAULT FALSE;
  v_has_ar      BOOLEAN DEFAULT FALSE;
  v_current_act NUMBER DEFAULT 1;
BEGIN
  v_current_act := COALESCE(P_START_ACT, 1);
  SELECT MODE INTO :v_mode FROM RUN WHERE RUN_ID = :P_RUN_ID;

  -- ---------------------------------------------------------------- ACT 1 ----
  IF (:P_START_ACT <= 1) THEN
    CALL SP_ACT_START(:P_RUN_ID, 1, (
      SELECT OBJECT_CONSTRUCT('stage_prefix', STAGE_PREFIX, 'fixture_id', FIXTURE_ID, 'mode', MODE)
      FROM RUN WHERE RUN_ID = :P_RUN_ID)) INTO :v_ignored;

    CALL SP_ACT_DONE(:P_RUN_ID, 1, (
      SELECT OBJECT_CONSTRUCT(
        'documents_landed', COUNT(*),
        'paths', ARRAY_AGG(d.RELATIVE_PATH))
      FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
      JOIN RUN r ON r.RUN_ID = :P_RUN_ID
      WHERE d.RELATIVE_PATH LIKE r.STAGE_PREFIX || '%')) INTO :v_ignored;

    CALL SP_LOG(:P_RUN_ID, 'INFO', 1, 'Submission detected on stage; stream fired the task.') INTO :v_ignored;
  END IF;

  -- ---------------------------------------------------------------- ACT 2 ----
  IF (:P_START_ACT <= 2) THEN
    v_current_act := 2;
    CALL SP_ACT_START(:P_RUN_ID, 2, (
      SELECT OBJECT_CONSTRUCT('stage_prefix', STAGE_PREFIX) FROM RUN WHERE RUN_ID = :P_RUN_ID)) INTO :v_ignored;

    CALL SP_ENSURE_EXTRACTED(:P_RUN_ID) INTO :v_docs;

    -- Extraction genuinely unavailable after bounded attempts. Fail rather than
    -- proceed with zero documents, which would route a complete submission to
    -- INCOMPLETE and present that as a correct decision.
    IF (:v_docs:error IS NOT NULL) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 2, :v_docs) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_2',
                              'error', :v_docs:error::STRING);
    END IF;

    CALL SP_ACT_DONE(:P_RUN_ID, 2, :v_docs) INTO :v_ignored;
    CALL SP_LOG(:P_RUN_ID, 'INFO', 2,
      'Extracted ' || COALESCE(:v_docs:documents_found::STRING, '0') ||
      ' documents with AI_EXTRACT (' ||
      IFF(:v_docs:live_call_ok = TRUE,
          'live call on the payslip succeeded',
          'live call exceeded its bound; on-arrival values retained') ||
      '). No agent involved.') INTO :v_ignored;
  END IF;

  -- ---------------------------------------------------------------- ACT 3 ----
  IF (:P_START_ACT <= 3) THEN
    v_current_act := 3;
    CALL SP_ACT_START(:P_RUN_ID, 3, :v_docs) INTO :v_ignored;
    CALL SP_SCORE_AND_ROUTE(:P_RUN_ID) INTO :v_score;

    -- Act 3 now reports a zero-row update instead of returning phantom success.
    IF (:v_score:error IS NOT NULL) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 3, :v_score) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_3',
                              'error', :v_score:error::STRING);
    END IF;

    CALL SP_ACT_DONE(:P_RUN_ID, 3, :v_score) INTO :v_ignored;

    v_route := :v_score:route_outcome::STRING;
    CALL SP_LOG(:P_RUN_ID, 'INFO', 3,
      'Two SQL rules applied. Score ' || COALESCE(:v_score:submission_score::STRING, '?') ||
      ', routed ' || COALESCE(:v_route::STRING, '?') || ' by CASE statement, not by a model.') INTO :v_ignored;
  ELSE
    SELECT ROUTE_OUTCOME INTO :v_route FROM RUN WHERE RUN_ID = :P_RUN_ID;
  END IF;

  -- Terminal routes skip the agents entirely (spec R7).
  IF (:v_route IN ('INCOMPLETE', 'EXTRACTION_FAILED')) THEN
    v_terminal := TRUE;
    CALL SP_LOG(:P_RUN_ID, 'WARN', 3,
      'Route ' || :v_route || ' terminates before act 4: no credit assessment on an unusable file.') INTO :v_ignored;
  END IF;

  -- ---------------------------------------------------------------- ACT 4 ----
  IF (:P_START_ACT <= 4 AND NOT :v_terminal) THEN
    v_current_act := 4;
    -- Recover act 3's score if we resumed INTO act 4 rather than running act 3.
    -- v_score is only assigned inside the act-3 block, so on a gate resume it is
    -- NULL, and act 4 would then record a NULL input_payload -- losing the record of
    -- what the agent was actually given, on the one act whose inputs a reviewer is
    -- most likely to be asked to justify. Symmetric with act 5's verdict recovery.
    IF (:v_score IS NULL) THEN
      SELECT OUTPUT_PAYLOAD INTO :v_score
      FROM RUN_STATE WHERE RUN_ID = :P_RUN_ID AND ACT_NO = 3;
    END IF;

    -- Gate BEFORE the agent runs, so a gated run spends nothing on inference
    -- until a human has released it.
    IF (:v_mode = 'GATED' AND :P_START_ACT <= 4) THEN
      SELECT COUNT(*) > 0 INTO :v_terminal
      FROM RUN_STATE WHERE RUN_ID = :P_RUN_ID AND ACT_NO = 4 AND STATUS = 'APPROVED';
      IF (NOT :v_terminal) THEN
        CALL SP_ACT_GATE(:P_RUN_ID, 4, :v_score) INTO :v_ignored;
        RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'GATED_AT_4');
      END IF;
      v_terminal := FALSE;
    END IF;

    CALL SP_ACT_START(:P_RUN_ID, 4, :v_score) INTO :v_ignored;

    -- Guard the prompt build. v_prompt concatenates a SCALAR SUBQUERY over
    -- APPLICATION_RECORD; if that row is absent the subquery yields NULL and
    -- 'text' || NULL || 'text' collapses the ENTIRE prompt to NULL, which then
    -- violates AGENT_AUDIT.PROMPT NOT NULL. COALESCE on each column does not help
    -- -- it guards null columns, not a missing row.
    --
    -- A run whose state has vanished must fail loudly here rather than send a
    -- truncated prompt to the agent.
    SELECT COUNT(*) > 0 INTO :v_has_ar
    FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID;

    IF (NOT :v_has_ar) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 4, OBJECT_CONSTRUCT(
        'error', 'APPLICATION_RECORD row missing for run',
        'likely_cause', 'run state deleted mid-flight (e.g. SP_RESET_RUNS from another session)'
      )) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_4',
                              'error', 'NO_APPLICATION_RECORD');
    END IF;

    v_prompt := 'Assess this home loan submission against credit policy.\n\n'
      || (SELECT 'Applicant: ' || COALESCE(ar.APPLICANT_NAME, '?')
              || '\nDeclared annual income: ' || COALESCE(ar.DECLARED_ANNUAL_INCOME::STRING, 'not supplied')
              || '\nIncome evidenced on payslip: ' || COALESCE(ar.EXTRACTED_ANNUAL_INCOME::STRING, 'NOT EVIDENCED')
              || '\nEmployer evidenced: ' || COALESCE(ar.EXTRACTED_EMPLOYER, 'NOT EVIDENCED')
              || '\nIncome variance: ' || COALESCE(ROUND(ar.INCOME_VARIANCE_PCT * 100, 1)::STRING, 'n/a') || ' percent'
              || '\nDocuments present: ' || COALESCE(ar.DOCUMENTS_PRESENT::STRING, '0')
              || ' of ' || COALESCE(ar.DOCUMENTS_REQUIRED::STRING, '3') || ' required'
              || '\nPurchase price on contract: ' || COALESCE(ar.EXTRACTED_PURCHASE_PRICE::STRING, 'NOT EVIDENCED')
              || '\nSubmission score: ' || COALESCE(ar.SUBMISSION_SCORE::STRING, '?')
              || '\nValidation outcome: ' || COALESCE(ar.ROUTE_OUTCOME, '?')
         FROM APPLICATION_RECORD ar WHERE ar.RUN_ID = :P_RUN_ID)
      || '\n\nRetrieve the applicable policy clauses and return your structured verdict.';

    CALL SP_CALL_AGENT(:P_RUN_ID, 4, 'POLICY_AGENT', 'LIVE', :v_prompt) INTO :v_res;

    -- Response inspection, not exception handling (spec R19).
    IF (:v_res:__is_error::BOOLEAN) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 4, :v_res) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_4', 'error', :v_res:__error_code);
    END IF;

    v_verdict := (SELECT FN_AGENT_JSON(:v_res:text::STRING));
    IF (:v_verdict IS NULL) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 4,
        OBJECT_CONSTRUCT('error', 'Policy Agent returned unparseable JSON',
                         'text', :v_res:text)) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_4', 'error', 'BAD_JSON');
    END IF;

    UPDATE APPLICATION_RECORD
    SET POLICY_VERDICT    = :v_verdict:verdict::STRING,
        POLICY_CLAUSES    = :v_verdict:clauses,
        POLICY_CONFIDENCE = :v_verdict:confidence::FLOAT
    WHERE RUN_ID = :P_RUN_ID;

    CALL SP_ACT_DONE(:P_RUN_ID, 4, :v_verdict) INTO :v_ignored;
    CALL SP_LOG(:P_RUN_ID, 'AGENT', 4,
      'Policy Agent verdict ' || COALESCE(:v_verdict:verdict::STRING, '?')
      || ' citing ' || COALESCE(ARRAY_SIZE(:v_verdict:clauses)::STRING, '0') || ' clauses.') INTO :v_ignored;
  END IF;

  -- ---------------------------------------------------------------- ACT 5 ----
  IF (:P_START_ACT <= 5 AND NOT :v_terminal) THEN
    v_current_act := 5;
    -- Recover act 4's verdict if we resumed into act 5 rather than running act 4.
    IF (:v_verdict IS NULL) THEN
      SELECT OUTPUT_PAYLOAD INTO :v_verdict
      FROM RUN_STATE WHERE RUN_ID = :P_RUN_ID AND ACT_NO = 4;
    END IF;

    IF (:v_mode = 'GATED') THEN
      SELECT COUNT(*) > 0 INTO :v_terminal
      FROM RUN_STATE WHERE RUN_ID = :P_RUN_ID AND ACT_NO = 5 AND STATUS = 'APPROVED';
      IF (NOT :v_terminal) THEN
        CALL SP_ACT_GATE(:P_RUN_ID, 5,
          OBJECT_CONSTRUCT('upstream_verdict', :v_verdict)) INTO :v_ignored;
        RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'GATED_AT_5');
      END IF;
      v_terminal := FALSE;
    END IF;

    -- Same scalar-subquery hazard as act 4, plus TO_JSON(NULL) returns NULL and
    -- would collapse the prompt on its own.
    SELECT COUNT(*) > 0 INTO :v_has_ar
    FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID;

    IF (NOT :v_has_ar OR :v_verdict IS NULL) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 5, OBJECT_CONSTRUCT(
        'error', IFF(:v_has_ar, 'Upstream verdict is NULL', 'APPLICATION_RECORD row missing for run'),
        'likely_cause', 'run state deleted mid-flight, or act 4 output not readable'
      )) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_5',
                              'error', IFF(:v_has_ar, 'NULL_VERDICT', 'NO_APPLICATION_RECORD'));
    END IF;

    -- The handoff (spec R6): act 4's structured verdict IS act 5's input, and it
    -- is recorded as such so A5 can assert the match by query.
    CALL SP_ACT_START(:P_RUN_ID, 5,
      OBJECT_CONSTRUCT('upstream_verdict', :v_verdict)) INTO :v_ignored;

    v_prompt := 'An upstream policy assessor agent has returned the following verdict for this submission. Decide what happens next.\n\n'
      || (SELECT 'Route outcome from validation: ' || COALESCE(ar.ROUTE_OUTCOME, '?')
              || '\nApplicant: ' || COALESCE(ar.APPLICANT_NAME, '?')
              || '\nDeclared income: ' || COALESCE(ar.DECLARED_ANNUAL_INCOME::STRING, '?')
              || '   Evidenced income: ' || COALESCE(ar.EXTRACTED_ANNUAL_INCOME::STRING, 'NOT EVIDENCED')
              || '   Variance: ' || COALESCE(ROUND(ar.INCOME_VARIANCE_PCT * 100, 1)::STRING, 'n/a') || ' percent'
         FROM APPLICATION_RECORD ar WHERE ar.RUN_ID = :P_RUN_ID)
      || '\n\nUPSTREAM VERDICT JSON:\n' || TO_JSON(:v_verdict);

    CALL SP_CALL_AGENT(:P_RUN_ID, 5, 'PROGRESSION_AGENT', 'LIVE', :v_prompt) INTO :v_res;

    IF (:v_res:__is_error::BOOLEAN) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 5, :v_res) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_5', 'error', :v_res:__error_code);
    END IF;

    v_prog := (SELECT FN_AGENT_JSON(:v_res:text::STRING));
    IF (:v_prog IS NULL) THEN
      CALL SP_ACT_FAIL(:P_RUN_ID, 5,
        OBJECT_CONSTRUCT('error', 'Progression Agent returned unparseable JSON',
                         'text', :v_res:text)) INTO :v_ignored;
      RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_AT_5', 'error', 'BAD_JSON');
    END IF;

    UPDATE APPLICATION_RECORD
    SET REMEDIATION  = :v_prog:actions,
        BROKER_COMMS = :v_prog:broker_message::STRING
    WHERE RUN_ID = :P_RUN_ID;

    CALL SP_ACT_DONE(:P_RUN_ID, 5, :v_prog) INTO :v_ignored;
    CALL SP_LOG(:P_RUN_ID, 'AGENT', 5,
      'Progression Agent produced ' || COALESCE(ARRAY_SIZE(:v_prog:actions)::STRING, '0')
      || ' actions; escalate=' || COALESCE(:v_prog:escalate::STRING, '?')
      || '. It echoed the upstream verdict, which is the audit link.') INTO :v_ignored;
  END IF;

  -- ---------------------------------------------------------------- ACT 6 ----
  v_current_act := 6;
  CALL SP_ACT_START(:P_RUN_ID, 6,
    OBJECT_CONSTRUCT('route_outcome', :v_route, 'terminal_route', :v_terminal)) INTO :v_ignored;

  UPDATE APPLICATION_RECORD
  SET FINAL_DECISION = COALESCE(POLICY_VERDICT, 'RETURN_TO_BROKER'),
      CLOSED_AT      = CURRENT_TIMESTAMP()
  WHERE RUN_ID = :P_RUN_ID;

  CALL SP_ACT_DONE(:P_RUN_ID, 6, (
    SELECT OBJECT_CONSTRUCT(
      'final_decision',   FINAL_DECISION,
      'route_outcome',    ROUTE_OUTCOME,
      'submission_score', SUBMISSION_SCORE,
      'policy_verdict',   POLICY_VERDICT,
      'closed_at',        CLOSED_AT)
    FROM APPLICATION_RECORD WHERE RUN_ID = :P_RUN_ID)) INTO :v_ignored;

  UPDATE RUN SET STATUS = 'DONE', FINISHED_AT = CURRENT_TIMESTAMP()
  WHERE RUN_ID = :P_RUN_ID;

  UPDATE FIXTURE SET STATUS = 'USED'
  WHERE FIXTURE_ID = (SELECT FIXTURE_ID FROM RUN WHERE RUN_ID = :P_RUN_ID)
    AND STATUS = 'CLAIMED';

  CALL SP_LOG(:P_RUN_ID, 'INFO', 6, 'Run complete. Decision written back and record closed.') INTO :v_ignored;

  RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'DONE', 'route', :v_route);

EXCEPTION
  -- Secondary path only: genuine SQL errors. Agent failures never reach here
  -- because DATA_AGENT_RUN does not raise (spec R19).
  --
  -- SQLCODE / SQLERRM / SQLSTATE MUST be colon-prefixed when referenced inside a
  -- SQL expression. Without the colon, Snowflake Scripting parses them as column
  -- identifiers and the handler itself throws `invalid identifier 'SQLCODE'`,
  -- destroying the original error. That defect made every genuine SQL fault in
  -- this procedure unreportable and cost hours of misdirected diagnosis.
  WHEN OTHER THEN
    CALL SP_ACT_FAIL(:P_RUN_ID, :v_current_act,
      OBJECT_CONSTRUCT('sqlcode', :SQLCODE, 'sqlerrm', :SQLERRM,
                       'source', 'sql_exception')) INTO :v_ignored;
    RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'state', 'FAILED_SQL', 'sqlerrm', :SQLERRM);
END;
$$;

-- =============================================================================
-- SP_PROCESS_SUBMISSIONS — target of the file-arrival task.
--
-- Consumes the stage stream (which advances its offset) and derives the distinct
-- run ids from the landed paths, then walks each from act 1.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_PROCESS_SUBMISSIONS()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Triggered-task entry point. Consumes the stage stream and runs each new submission.'
AS
$$
DECLARE
  v_runs    ARRAY;
  v_res     VARIANT;
  v_out     ARRAY DEFAULT ARRAY_CONSTRUCT();
  v_run_id  STRING;
  v_ignored STRING;
  i         NUMBER DEFAULT 0;
BEGIN
  -- Consume the stream into a temp table. Reading a stream inside DML is what
  -- advances its offset; a bare SELECT would leave the rows to be seen again.
  CREATE OR REPLACE TEMPORARY TABLE _landed AS
  SELECT DISTINCT
    SPLIT_PART(RELATIVE_PATH, '/', 2) AS RUN_ID,
    RELATIVE_PATH
  FROM BROKER_SUBMISSION_STREAM
  WHERE METADATA$ACTION = 'INSERT'
    AND RELATIVE_PATH LIKE 'runs/%';

  SELECT ARRAY_AGG(DISTINCT RUN_ID) INTO :v_runs
  FROM _landed
  WHERE RUN_ID IN (SELECT RUN_ID FROM RUN WHERE STATUS = 'RUNNING');

  IF (:v_runs IS NULL OR ARRAY_SIZE(:v_runs) = 0) THEN
    RETURN OBJECT_CONSTRUCT('processed', 0, 'note', 'stream had no runnable submissions');
  END IF;

  -- Each run is isolated. The stream offset has ALREADY advanced for every run in
  -- this batch, so if one run raises and the loop unwinds, the remaining runs are
  -- stranded permanently -- their wake signal is spent and nothing retries them.
  -- Observed: one run's agent act was killed by a statement timeout and the three
  -- runs behind it in the batch never executed at all.
  FOR i IN 0 TO ARRAY_SIZE(:v_runs) - 1 DO
    v_run_id := GET(:v_runs, :i)::STRING;
    BEGIN
      CALL SP_RUN_ACTS(:v_run_id, 1) INTO :v_res;
      v_out := ARRAY_APPEND(:v_out, :v_res);
    EXCEPTION
      WHEN OTHER THEN
        -- Record it against the run and keep going to the next one.
        CALL SP_ACT_FAIL(:v_run_id, 1, OBJECT_CONSTRUCT(
          'sqlcode', :SQLCODE, 'sqlerrm', :SQLERRM,
          'source', 'batch_isolated')) INTO :v_ignored;
        v_out := ARRAY_APPEND(:v_out,
          OBJECT_CONSTRUCT('run_id', :v_run_id, 'state', 'FAILED_SQL'));
    END;
  END FOR;

  RETURN OBJECT_CONSTRUCT('processed', ARRAY_SIZE(:v_runs), 'results', :v_out);
END;
$$;

-- =============================================================================
-- SP_RESUME_GATED_RUNS — target of the gate-approval task.
--
-- Idempotent by construction (spec R8). The stream is only a wake signal: this
-- procedure recomputes from current state which runs have an APPROVED gate whose
-- successor act has not yet started. A replayed stream event therefore finds
-- nothing to do rather than re-running an act.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_RESUME_GATED_RUNS()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Resumes runs whose gate has been approved. Safe to re-execute on the same stream contents.'
AS
$$
DECLARE
  v_res      VARIANT;
  v_out      ARRAY DEFAULT ARRAY_CONSTRUCT();
  v_run_id   STRING;
  v_act      NUMBER;
  c_pending  CURSOR FOR
    -- An approved gate is resumable only if no LATER act has started. That check
    -- is what makes a duplicate wake harmless, and it is also what stops act-4
    -- approval being confused with act-5 approval: we take the HIGHEST approved
    -- act per run and resume from THAT act.
    --
    -- Resume from the approved act ITSELF, not act+1. The gate is written BEFORE
    -- its act runs (see the act-4 block: it gates, returns, and only proceeds to
    -- SP_ACT_START once it finds the act APPROVED), so the approved act is exactly
    -- the work the human has just released. Resuming from act+1 skipped it: a gated
    -- run reached act 4 APPROVED with no AGENT_AUDIT row and no verdict, then gated
    -- at act 5 asking a human to review an assessment that had never been produced.
    -- Both agents were skipped and the run wrote back an empty decision.
    --
    -- This self-clears rather than looping: SP_ACT_START flips the row from APPROVED
    -- to RUNNING, so a re-wake no longer matches STATUS = 'APPROVED'.
    SELECT s.RUN_ID, MAX(s.ACT_NO) AS ACT_NO
    FROM RUN_STATE s
    JOIN RUN r ON r.RUN_ID = s.RUN_ID
    WHERE s.STATUS = 'APPROVED'
      AND r.STATUS = 'GATE'
      AND NOT EXISTS (
        SELECT 1 FROM RUN_STATE later
        WHERE later.RUN_ID = s.RUN_ID
          AND later.ACT_NO > s.ACT_NO
          AND later.STATUS IN ('RUNNING', 'DONE', 'FAILED')
      )
    GROUP BY s.RUN_ID;
BEGIN
  -- Advance the stream offset. Contents are deliberately not used for control
  -- flow; see the header note on state-driven resume.
  CREATE OR REPLACE TEMPORARY TABLE _gate_wake AS
  SELECT RUN_ID, ACT_NO, STATUS FROM RUN_STATE_STREAM;

  FOR rec IN c_pending DO
    v_run_id := rec.RUN_ID;
    v_act    := rec.ACT_NO;

    UPDATE RUN SET STATUS = 'RUNNING' WHERE RUN_ID = :v_run_id;
    INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
    VALUES (:v_run_id, 'GATE', :v_act,
            'Approval detected for act ' || :v_act || '. Resuming AT act ' || :v_act
            || ' — the gate precedes the act, so approval releases that act itself.');

    CALL SP_RUN_ACTS(:v_run_id, :v_act) INTO :v_res;
    v_out := ARRAY_APPEND(:v_out, :v_res);
  END FOR;

  RETURN OBJECT_CONSTRUCT('resumed', ARRAY_SIZE(:v_out), 'results', :v_out);
END;
$$;

-- =============================================================================
-- SP_APPROVE_GATE — what the console's approve button calls.
-- A write, not a resume (spec R8). There is no paused process to restart.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_APPROVE_GATE(P_RUN_ID STRING, P_ACT_NO NUMBER, P_APPROVED_BY STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Approves a parked gate by writing a row. A task watching RUN_STATE does the rest.'
AS
$$
DECLARE
  v_n NUMBER;
BEGIN
  UPDATE RUN_STATE
  SET STATUS = 'APPROVED', APPROVED_AT = CURRENT_TIMESTAMP(), APPROVED_BY = :P_APPROVED_BY
  WHERE RUN_ID = :P_RUN_ID AND ACT_NO = :P_ACT_NO AND STATUS = 'GATE';

  v_n := SQLROWCOUNT;

  IF (:v_n = 0) THEN
    RETURN OBJECT_CONSTRUCT('approved', FALSE,
      'reason', 'No act in GATE status at that run/act. Already approved, or not gated.');
  END IF;

  INSERT INTO EVENT_LOG (RUN_ID, LEVEL, ACT_NO, MESSAGE)
  VALUES (:P_RUN_ID, 'GATE', :P_ACT_NO,
          'Gate approved by ' || :P_APPROVED_BY || '. Row written; the resume task will fire.');

  RETURN OBJECT_CONSTRUCT('approved', TRUE, 'run_id', :P_RUN_ID, 'act_no', :P_ACT_NO);
END;
$$;

-- =============================================================================
-- Tasks.
--
-- WAREHOUSE MODE, NOT SERVERLESS — and this was measured, not assumed.
--
-- The first end-to-end run used serverless tasks (no WAREHOUSE clause, per the
-- blueprint's example). Act 2 took over 350 seconds and was still going: roughly
-- 95s per AISQL call against ~8s for the same call run interactively, about a 10x
-- slowdown. Serverless task compute is too small for AI_PARSE_DOCUMENT and
-- AI_EXTRACT, and a six-minute extraction act would make the demo unwatchable.
--
-- Naming a warehouse costs very little of the event-driven claim: MORTGAGE_DEMO_WH
-- auto-suspends after 60s, so there is still no compute held between events. The
-- trigger is still the stream; only the executor changed.
--
-- Also measured: a serverless triggered task evaluates its WHEN condition on a
-- ~30 second cycle (observed SKIPPED at 22:38:57, EXECUTING at 22:39:27), so
-- expect up to ~30s between the button press and the task waking. Warehouse-mode
-- triggered tasks behave the same way.
-- =============================================================================
CREATE OR REPLACE TASK TASK_PROCESS_SUBMISSION
  WAREHOUSE = MORTGAGE_DEMO_WH
  ALLOW_OVERLAPPING_EXECUTION = FALSE
  WHEN SYSTEM$STREAM_HAS_DATA('MORTGAGE_DEMO.CORE.BROKER_SUBMISSION_STREAM')
AS
  CALL MORTGAGE_DEMO.CORE.SP_PROCESS_SUBMISSIONS();

CREATE OR REPLACE TASK TASK_RESUME_GATES
  WAREHOUSE = MORTGAGE_DEMO_WH
  ALLOW_OVERLAPPING_EXECUTION = FALSE
  WHEN SYSTEM$STREAM_HAS_DATA('MORTGAGE_DEMO.CORE.RUN_STATE_STREAM')
AS
  CALL MORTGAGE_DEMO.CORE.SP_RESUME_GATED_RUNS();

-- Extraction fires from its own stream, in parallel with the submission task, so
-- the rows are usually waiting by the time the orchestrator reaches act 2. This
-- is what converts act 2 from three unbounded inference draws into one bounded
-- one (spec R22). Overlap is disallowed so a batch extracts serially rather than
-- stacking concurrent inference.
CREATE OR REPLACE TASK TASK_EXTRACT_ON_ARRIVAL
  WAREHOUSE = MORTGAGE_DEMO_WH
  ALLOW_OVERLAPPING_EXECUTION = FALSE
  WHEN SYSTEM$STREAM_HAS_DATA('MORTGAGE_DEMO.CORE.BROKER_EXTRACT_STREAM')
AS
  CALL MORTGAGE_DEMO.CORE.SP_PROCESS_ARRIVALS();

ALTER TASK TASK_PROCESS_SUBMISSION RESUME;
ALTER TASK TASK_RESUME_GATES RESUME;
ALTER TASK TASK_EXTRACT_ON_ARRIVAL RESUME;

SHOW TASKS IN SCHEMA MORTGAGE_DEMO.CORE;
SELECT 'orchestration created' AS status;
