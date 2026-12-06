-- =============================================================================
-- 09_console.sql — views the React console needs that the pipeline itself does not.
--
-- Additive only. No table is recreated here: gotcha 39 (CREATE OR REPLACE TABLE
-- invalidates any stream on it) means the console must never be a reason to
-- redeploy 03_schema.sql.
--
-- Everything in this file is server-side. C11 forbids the browser deriving act
-- status or computing staleness, so anything the UI needs to *know* rather than
-- merely display is computed here.
-- =============================================================================
USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

-- -----------------------------------------------------------------------------
-- V_AGENT_ACTIVITY_LIVE — what is observable WHILE an agent act is still running.
--
-- AGENT_AUDIT is written only after DATA_AGENT_RUN returns, so during act 4's ~26s
-- and act 5's ~27s it has nothing to show. This view fills that window from
-- QUERY_HISTORY, which exposes an in-flight query within a few seconds (probe P7).
--
-- Two kinds of row, and the distinction is deliberate and load-bearing:
--
--   AGENT_CALL  the DATA_AGENT_RUN query itself, visible with EXECUTION_STATUS
--               'RUNNING' ~5.6s after it starts. Proves the agent is working; says
--               nothing about what it is doing.
--   TOOL_CALL   a genuine custom-tool invocation, visible ~300ms after it fires --
--               while the agent is still running. Only act 5 has one
--               (LOOKUP_REMEDIATION_ACTIONS): act 4's searches use the built-in
--               cortex_search tool, which emits no query row at all. See the note
--               in 05_agents.sql for why that cannot be changed without amending R5.
--
-- The console must not present an act-4 search as live on the strength of this
-- view. It has no act-4 tool rows to give, and inventing them is exactly the
-- front-end optimism C11 exists to prevent.
--
-- Cost note: the QUERY_HISTORY table function costs ~300ms per call, which is fine
-- inside a 1s poll -- but NEVER reference it in a correlated subquery. Doing so
-- re-scans per row and cost jumps to ~7s (measured, probe P7).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW V_AGENT_ACTIVITY_LIVE AS
WITH acts AS (
  -- the agent acts of any run currently mid-flight, with their wall-clock window
  SELECT rs.RUN_ID, rs.ACT_NO, rs.STARTED_AT, rs.FINISHED_AT, rs.STATUS
  FROM RUN_STATE rs
  WHERE rs.ACT_NO IN (4, 5)
    AND rs.STARTED_AT IS NOT NULL
    AND rs.STARTED_AT > DATEADD('minute', -20, CURRENT_TIMESTAMP())
),
q AS (
  SELECT
    QUERY_ID,
    QUERY_TEXT,
    EXECUTION_STATUS,
    START_TIME,
    TOTAL_ELAPSED_TIME
  FROM TABLE(MORTGAGE_DEMO.INFORMATION_SCHEMA.QUERY_HISTORY(RESULT_LIMIT => 500))
  WHERE START_TIME > DATEADD('minute', -20, CURRENT_TIMESTAMP())
    -- the console's own polling of this view must not appear in its own output
    AND QUERY_TEXT NOT ILIKE '%V_AGENT_ACTIVITY_LIVE%'
    AND QUERY_TEXT NOT ILIKE '%QUERY_HISTORY(%'
    AND (QUERY_TEXT ILIKE '%DATA_AGENT_RUN(%'
      OR QUERY_TEXT ILIKE '%LOOKUP_REMEDIATION_ACTIONS(%')
)
SELECT
  a.RUN_ID,
  a.ACT_NO,
  CASE WHEN q.QUERY_TEXT ILIKE '%DATA_AGENT_RUN(%' THEN 'AGENT_CALL'
       ELSE 'TOOL_CALL' END                              AS ACTIVITY_KIND,
  CASE WHEN q.QUERY_TEXT ILIKE '%LOOKUP_REMEDIATION_ACTIONS(%'
       THEN 'lookup_remediation_actions' END              AS TOOL_NAME,
  q.QUERY_ID,
  q.EXECUTION_STATUS,
  q.START_TIME::TIMESTAMP_NTZ                             AS OBSERVED_START,
  -- TOTAL_ELAPSED_TIME is meaningless (large and negative) while a query is still
  -- RUNNING, so derive elapsed from the clock for in-flight rows.
  CASE WHEN q.EXECUTION_STATUS = 'RUNNING'
       THEN DATEDIFF('millisecond', q.START_TIME::TIMESTAMP_NTZ, CURRENT_TIMESTAMP()::TIMESTAMP_NTZ)
       ELSE q.TOTAL_ELAPSED_TIME END                      AS ELAPSED_MS,
  q.EXECUTION_STATUS = 'RUNNING'                          AS IS_IN_FLIGHT,
  -- ordering for the UI: within an act, by the moment it was observed to start
  ROW_NUMBER() OVER (PARTITION BY a.RUN_ID, a.ACT_NO
                     ORDER BY q.START_TIME)               AS SEQ
FROM acts a
JOIN q
  ON q.START_TIME::TIMESTAMP_NTZ >= a.STARTED_AT
 AND q.START_TIME::TIMESTAMP_NTZ <= COALESCE(a.FINISHED_AT,
                                             DATEADD('second', 180, a.STARTED_AT));

-- -----------------------------------------------------------------------------
-- V_ACT_CATALOG — the six acts, so the rail renders un-started acts from the
-- backend's own definition rather than a hardcoded array in the front end.
--
-- C12: RUN_STATE rows do not pre-exist for acts not yet reached, so the console
-- needs the sequence from somewhere. That somewhere must not be JavaScript.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW V_ACT_CATALOG AS
SELECT ACT_NO, ACT_KIND, ACT_NAME, DESCRIPTION,
       ACT_NO IN (4, 5) AS IS_AGENT_ACT
FROM ACT_DEFINITION;

SELECT 'console views created' AS STATUS;
