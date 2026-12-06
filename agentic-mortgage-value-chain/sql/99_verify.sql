-- =============================================================================
-- sql/99_verify.sql — the acceptance criteria as executable assertions.
--
-- Run AFTER sql/08_seed.sql has completed (all six runs terminal, except the
-- GATED f04 run which parks at act 4 by design).
--
-- Every row lands in VERIFY_RESULT with PASS true/false and a DETAIL string.
-- SELFTEST is deliberately false: if it ever reports PASS, the harness itself is
-- broken and no other green row can be trusted. Guard code that has never failed
-- is indistinguishable from no guard code -- that lesson cost most of a day.
--
-- Criteria not assertable in SQL are recorded as MANUAL rather than quietly
-- omitted or fudged into a pass.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

CREATE OR REPLACE TABLE VERIFY_RESULT (
  ID      STRING,
  TITLE   STRING,
  PASS    BOOLEAN,
  KIND    STRING,          -- ASSERT | MANUAL
  DETAIL  STRING,
  RUN_AT  TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Handles for the seeded runs, by route rather than by hardcoded id.
CREATE OR REPLACE TEMPORARY VIEW _H AS
SELECT
  MAX(IFF(FIXTURE_ID='f01', RUN_ID, NULL)) AS r_clean1,
  MAX(IFF(FIXTURE_ID='f02', RUN_ID, NULL)) AS r_clean2,
  MAX(IFF(FIXTURE_ID='f04', RUN_ID, NULL)) AS r_gated,
  MAX(IFF(FIXTURE_ID='f05', RUN_ID, NULL)) AS r_flagged,
  MAX(IFF(FIXTURE_ID='f07', RUN_ID, NULL)) AS r_incomplete,
  MAX(IFF(FIXTURE_ID='f08', RUN_ID, NULL)) AS r_extfail
FROM RUN;

-- ---------------------------------------------------------------- SELFTEST ---
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'SELFTEST', 'Harness can report FAIL', (1 = 0), 'ASSERT',
       'Must read FAIL. A PASS here invalidates every other row in this table.';

-- ---- A1 the task fired from the stream, not from a manual call --------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A1', 'Run starts from file arrival with no manual invocation',
       COUNT(*) > 0, 'ASSERT',
       'SUCCEEDED TASK_PROCESS_SUBMISSION executions in the seed window: ' || COUNT(*)
FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
        TASK_NAME => 'TASK_PROCESS_SUBMISSION',
        SCHEDULED_TIME_RANGE_START => DATEADD('hour', -3, CURRENT_TIMESTAMP())))
WHERE STATE = 'SUCCEEDED';

-- ---- A2 autonomous pass completes unattended -------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A2', 'Autonomous pass completes unattended (6 acts, no gates)',
       COUNT(*) = 6
   AND COUNT(DISTINCT ACT_NO) = 6
   AND COUNT_IF(STATUS = 'DONE') = 6
   AND COUNT_IF(IS_GATE) = 0
   AND COUNT_IF(FINISHED_AT IS NULL) = 0, 'ASSERT',
       'acts=' || COUNT(*) || ' distinct=' || COUNT(DISTINCT ACT_NO) ||
       ' done=' || COUNT_IF(STATUS='DONE') || ' gates=' || COUNT_IF(IS_GATE) ||
       ' unfinished=' || COUNT_IF(FINISHED_AT IS NULL)
FROM RUN_STATE WHERE RUN_ID = (SELECT r_clean1 FROM _H);

-- ---- A3 extraction is live and fixture-specific ----------------------------
-- Two different fixtures must yield DIFFERENT extracted income. Identical values
-- would mean caching or a hardcoded path rather than real extraction.
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
WITH inc AS (
  SELECT ar.RUN_ID, ar.EXTRACTED_ANNUAL_INCOME AS v
  FROM APPLICATION_RECORD ar, _H h
  WHERE ar.RUN_ID IN (h.r_clean1, h.r_clean2)
)
SELECT 'A3', 'Extraction is live and fixture-specific',
       COUNT(*) = 2 AND COUNT(DISTINCT v) = 2 AND COUNT_IF(v IS NULL) = 0, 'ASSERT',
       'incomes=' || COALESCE(LISTAGG(v::STRING, ' vs '), 'none')
FROM inc;

-- A genuine live AI_EXTRACT call must have run inside act 2 (spec R3 amended):
-- extracting on arrival is legitimate, but the demo must not merely READ a stored
-- row while implying the model just parsed the document.
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A3b', 'A real live call ran inside act 2, with provenance recorded',
       COUNT(*) >= 6 AND COUNT_IF(LIVE_LATENCY_MS IS NULL) = 0, 'ASSERT',
       'runs with a LIVE payslip extraction: ' || COUNT(*) ||
       ', live latency ' || COALESCE(MIN(LIVE_LATENCY_MS)::STRING, '?') || '-' ||
       COALESCE(MAX(LIVE_LATENCY_MS)::STRING, '?') || 'ms'
FROM DOCUMENT_EXTRACT WHERE EXTRACT_SOURCE = 'LIVE';

-- ---- A19 act 2 is bounded and predictably fast ------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
WITH b AS (
  SELECT
    (SELECT TRY_TO_NUMBER(CONFIG_VALUE) FROM DEMO_CONFIG WHERE CONFIG_KEY='extract_poll_seconds')
  + (SELECT TRY_TO_NUMBER(CONFIG_VALUE) FROM DEMO_CONFIG WHERE CONFIG_KEY='extract_max_attempts')
  * (SELECT TRY_TO_NUMBER(CONFIG_VALUE) FROM DEMO_CONFIG WHERE CONFIG_KEY='extract_attempt_seconds') AS worst_s
), a AS (
  SELECT DATEDIFF('second', STARTED_AT, FINISHED_AT) AS secs
  FROM RUN_STATE WHERE ACT_NO = 2 AND STATUS = 'DONE'
)
SELECT 'A19', 'Act 2 is bounded and predictably fast',
       (SELECT COUNT(*) FROM a) >= 6
   AND (SELECT MAX(secs) FROM a) <= (SELECT worst_s FROM b), 'ASSERT',
       'act 2 across ' || (SELECT COUNT(*) FROM a) || ' runs: min ' ||
       (SELECT MIN(secs) FROM a) || 's, median ' ||
       (SELECT MEDIAN(secs) FROM a) || 's, max ' || (SELECT MAX(secs) FROM a) ||
       's, computed worst case ' || (SELECT worst_s FROM b) || 's';

-- ---- A4 act 3 is agent-free ------------------------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A4', 'Act 3 scoring involves no agent',
       COUNT(*) = 0, 'ASSERT',
       'AGENT_AUDIT rows at act 3 (must be 0): ' || COUNT(*)
FROM AGENT_AUDIT WHERE ACT_NO = 3;

-- ---- A5 agent 2 consumed agent 1's output ----------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
WITH pair AS (
  SELECT
    a4.OUTPUT_PAYLOAD:verdict::STRING                 AS v4,
    a5.INPUT_PAYLOAD:upstream_verdict:verdict::STRING  AS v5,
    ARRAY_SIZE(a4.OUTPUT_PAYLOAD:clauses)             AS c4,
    ARRAY_SIZE(a5.INPUT_PAYLOAD:upstream_verdict:clauses) AS c5
  FROM RUN_STATE a4
  JOIN RUN_STATE a5 ON a5.RUN_ID = a4.RUN_ID AND a5.ACT_NO = 5
  WHERE a4.ACT_NO = 4 AND a4.RUN_ID = (SELECT r_clean1 FROM _H)
)
SELECT 'A5', 'Agent 2 consumed agent 1 output unaltered (R6 handoff)',
       COUNT(*) = 1 AND MAX(IFF(v4 = v5 AND c4 = c5, 1, 0)) = 1, 'ASSERT',
       'act4 verdict=' || COALESCE(MAX(v4),'null') || ' clauses=' || COALESCE(MAX(c4)::STRING,'?') ||
       ' | act5 saw verdict=' || COALESCE(MAX(v5),'null') || ' clauses=' || COALESCE(MAX(c5)::STRING,'?')
FROM pair;

-- ---- A6 router reaches all four branches -----------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A6', 'Router reaches all four branches',
       COUNT(DISTINCT ROUTE_OUTCOME) = 4, 'ASSERT',
       'outcomes seen: ' || COALESCE(LISTAGG(DISTINCT ROUTE_OUTCOME, ', '), 'none')
FROM RUN WHERE ROUTE_OUTCOME IS NOT NULL;

-- ---- A7 agent audit is complete --------------------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A7a', 'Agent audit fields all populated',
       COUNT(*) > 0 AND COUNT_IF(
            PROMPT IS NULL OR TOOL_CALLS IS NULL OR RAW_RESPONSE IS NULL
         OR TOKENS_IN IS NULL OR TOKENS_OUT IS NULL OR LATENCY_MS IS NULL
         OR AGENT_VERSION IS NULL) = 0, 'ASSERT',
       'agent rows=' || COUNT(*) || ' incomplete=' || COUNT_IF(
            PROMPT IS NULL OR TOOL_CALLS IS NULL OR RAW_RESPONSE IS NULL
         OR TOKENS_IN IS NULL OR TOKENS_OUT IS NULL OR LATENCY_MS IS NULL
         OR AGENT_VERSION IS NULL)
FROM AGENT_AUDIT WHERE IS_ERROR = FALSE;

-- Every tool_use must pair to a tool_result on tool_use_id. Results can return
-- OUT OF ORDER (the Policy Agent fires Cortex Search in parallel), so pairing is
-- by id, never by adjacency.
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
WITH tc AS (
  SELECT a.RUN_ID, a.ACT_NO, f.value:tool_use_id::STRING AS tid, f.value:kind::STRING AS kind
  FROM AGENT_AUDIT a, LATERAL FLATTEN(input => a.TOOL_CALLS) f
  WHERE a.IS_ERROR = FALSE
), agg AS (
  SELECT tid, COUNT_IF(kind = 'tool_use') AS uses, COUNT_IF(kind = 'tool_result') AS results
  FROM tc WHERE tid IS NOT NULL GROUP BY tid
)
SELECT 'A7b', 'Every tool_use pairs to a tool_result on tool_use_id',
       COUNT(*) > 0 AND COUNT_IF(uses <> 1 OR results <> 1) = 0, 'ASSERT',
       'tool_use_ids=' || COUNT(*) || ' unpaired=' || COUNT_IF(uses <> 1 OR results <> 1)
FROM agg;

-- ---- A9 no double-fire ------------------------------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
WITH d AS (
  SELECT RUN_ID, ACT_NO, COUNT(*) AS n FROM RUN_STATE GROUP BY 1,2 HAVING COUNT(*) > 1
), e AS (
  SELECT RUN_ID, ACT_NO, COUNT(*) AS n FROM AGENT_AUDIT GROUP BY 1,2 HAVING COUNT(*) > 1
)
SELECT 'A9', 'Gate resume and stream replay do not double-fire',
       (SELECT COUNT(*) FROM d) = 0 AND (SELECT COUNT(*) FROM e) = 0, 'ASSERT',
       'duplicate RUN_STATE keys=' || (SELECT COUNT(*) FROM d) ||
       ' duplicate AGENT_AUDIT keys=' || (SELECT COUNT(*) FROM e);

-- ---- A10 no act recorded DONE while carrying an error payload --------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A10', 'No act is DONE while its payload contains an error code',
       COUNT(*) = 0, 'ASSERT',
       'DONE acts carrying a code key (must be 0): ' || COUNT(*)
FROM RUN_STATE
WHERE STATUS = 'DONE' AND OUTPUT_PAYLOAD:code IS NOT NULL;

-- Terminal routes must never have invoked an agent (R7).
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A6b', 'Terminal routes skip the agents entirely',
       COUNT(*) = 0, 'ASSERT',
       'agent calls on terminal-route runs (must be 0): ' || COUNT(*)
FROM AGENT_AUDIT a
JOIN RUN r ON r.RUN_ID = a.RUN_ID
WHERE r.ROUTE_OUTCOME IN ('INCOMPLETE', 'EXTRACTION_FAILED');

-- ---- A14 fixture pool transitions ------------------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A14a', 'Seeded fixtures left the AVAILABLE pool',
       COUNT_IF(STATUS = 'AVAILABLE') = 0 AND COUNT(*) = 6, 'ASSERT',
       'seeded fixtures=' || COUNT(*) || ' still AVAILABLE=' || COUNT_IF(STATUS='AVAILABLE') ||
       ' states: ' || COALESCE(LISTAGG(DISTINCT STATUS, ', '), 'none')
FROM FIXTURE WHERE FIXTURE_ID IN ('f01','f02','f04','f05','f07','f08');

INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A14b', 'Claimed fixtures point at their own run',
       COUNT_IF(CLAIMED_BY_RUN_ID IS NULL) = 0, 'ASSERT',
       'seeded fixtures with no claiming run: ' || COUNT_IF(CLAIMED_BY_RUN_ID IS NULL)
FROM FIXTURE WHERE FIXTURE_ID IN ('f01','f02','f04','f05','f07','f08');

-- ---- A15 history is genuine -------------------------------------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A15', 'At least six prior runs exist with real agent traces',
       (SELECT COUNT(*) FROM RUN) >= 6
   AND (SELECT COUNT(DISTINCT RUN_ID) FROM AGENT_AUDIT WHERE IS_ERROR = FALSE) >= 3, 'ASSERT',
       'runs=' || (SELECT COUNT(*) FROM RUN) ||
       ' runs with agent traces=' || (SELECT COUNT(DISTINCT RUN_ID) FROM AGENT_AUDIT WHERE IS_ERROR=FALSE);

-- ---- A18 stall detection is server-side and configurable -------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A18a', 'Stall threshold is server-side config, not client logic',
       COUNT(*) = 1, 'ASSERT',
       'stall_threshold_seconds = ' || COALESCE(MAX(CONFIG_VALUE), 'MISSING')
FROM DEMO_CONFIG WHERE CONFIG_KEY = 'stall_threshold_seconds';

INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT 'A18b', 'The UI view exposes a STALLED display status',
       COUNT(*) > 0, 'ASSERT',
       'V_RUN_STATE_UI definition references STALLED: ' || COUNT(*)
FROM INFORMATION_SCHEMA.VIEWS
WHERE TABLE_SCHEMA = 'CORE' AND TABLE_NAME = 'V_RUN_STATE_UI'
  AND VIEW_DEFINITION ILIKE '%STALLED%';

-- ---- Recorded honestly as manual, not silently passed ----------------------
INSERT INTO VERIFY_RESULT (ID, TITLE, PASS, KIND, DETAIL)
SELECT * FROM VALUES
  ('A8',  'Gates are durable table writes', NULL, 'MANUAL',
   'Close the browser at act 4, approve via SQL, confirm act 5 runs with no client. Needs the console.'),
  ('A11', 'Revert is complete', NULL, 'MANUAL',
   'Deferred to 99b: needs a throwaway run so reverting does not destroy seeded history.'),
  ('A12', 'Re-run after revert is materially equivalent', NULL, 'MANUAL', 'Deferred to 99b.'),
  ('A13', 'Revert refuses mid-flight only', NULL, 'MANUAL', 'Deferred to 99b.'),
  ('A16', 'Full rebuild from scratch works', NULL, 'MANUAL',
   'Run 00_reset then the numbered scripts on a clean schema.'),
  ('A17', 'Console state is database-derived', NULL, 'MANUAL',
   'Code review of the console: one polling endpoint, no client-side status derivation.');

-- ---------------------------------------------------------------- RESULTS ----
SELECT ID, TITLE,
       CASE WHEN KIND = 'MANUAL' THEN 'MANUAL' WHEN PASS THEN 'PASS' ELSE 'FAIL' END AS RESULT,
       DETAIL
FROM VERIFY_RESULT ORDER BY ID;

SELECT
  COUNT_IF(KIND='ASSERT' AND PASS)                          AS passed,
  COUNT_IF(KIND='ASSERT' AND NOT PASS AND ID <> 'SELFTEST')  AS failed,
  COUNT_IF(KIND='MANUAL')                                    AS manual,
  IFF(COUNT_IF(ID='SELFTEST' AND NOT PASS) = 1,
      'harness verified: it can report FAIL',
      'HARNESS BROKEN - selftest did not fail')              AS harness
FROM VERIFY_RESULT;
