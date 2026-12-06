-- =============================================================================
-- 03_schema.sql — run lifecycle tables, status enums, UI projection
-- WI-2 · spec R2, R9, R11, R21, C8, C11, C12
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/03_schema.sql
--
-- Design notes worth reading before changing anything here:
--
--  * Every table carrying run data has RUN_ID (C8). revert_run() enumerates these
--    tables explicitly; adding a table here without adding it there will fail the
--    A11 assertion rather than silently orphan rows. That is deliberate.
--
--  * Act rows do NOT pre-exist. A RUN_STATE row is inserted when the act starts
--    (C12), so "not yet reached" is the absence of a row. The console renders the
--    full six-act rail from ACT_DEFINITION and left-joins RUN_STATE onto it.
--
--  * Stall detection is server-side (R21). A killed task cannot write its own
--    FAILED row, so staleness is inferred from elapsed time in V_RUN_STATE_UI.
--    Doing this in the browser would violate C11 and reintroduce exactly the
--    front-end optimism the design is trying to avoid.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

-- -----------------------------------------------------------------------------
-- Demo configuration. Single-row-per-key so thresholds are not buried in view
-- definitions where a demo operator cannot find them.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE DEMO_CONFIG (
  CONFIG_KEY   STRING NOT NULL PRIMARY KEY,
  CONFIG_VALUE STRING NOT NULL,
  DESCRIPTION  STRING
);

INSERT INTO DEMO_CONFIG (CONFIG_KEY, CONFIG_VALUE, DESCRIPTION) VALUES
  ('income_variance_threshold', '0.05',
   'Scoring rule 1 (spec R4): |declared - extracted| / declared above this is FLAGGED.'),
  ('required_document_types', 'payslip,bank_statement,contract_of_sale',
   'Scoring rule 2 (spec R4): all of these must be present or the run is INCOMPLETE.'),
  ('stall_threshold_seconds', '180',
   'An act RUNNING longer than this with no completion is reported STALLED (spec R21).'),
  ('extract_poll_seconds', '10',
   'Act 2 waits up to this long for on-arrival extraction rows before extracting inline (spec R22).'),
  ('extract_attempt_seconds', '150',
   'Per-statement bound for a live AI_EXTRACT call. Enforced on MORTGAGE_DEMO_WH, not per attempt: a stored procedure cannot ALTER SESSION. Must exceed the 120s agent budget (spec R22).'),
  ('extract_max_attempts', '1',
   'Live-call attempts in act 2. One, because each attempt can cost up to the warehouse bound. Worst-case act 2 = poll + attempts x attempt_seconds (spec R22, A19).');

-- -----------------------------------------------------------------------------
-- The six acts. Static reference data, but a table rather than a hardcoded list
-- so the console rail and the orchestrator agree on names, order and kinds.
--
-- ACT_KIND drives the console's visual coding, and carries the argument the whole
-- demo makes: only two of six steps are agents.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE ACT_DEFINITION (
  ACT_NO      NUMBER NOT NULL PRIMARY KEY,
  ACT_KIND    STRING NOT NULL,
  ACT_NAME    STRING NOT NULL,
  DESCRIPTION STRING NOT NULL,
  CONSTRAINT CHK_ACT_KIND CHECK (ACT_KIND IN ('TRIGGER','AISQL','SQL','AGENT','WRITEBACK'))
);

INSERT INTO ACT_DEFINITION (ACT_NO, ACT_KIND, ACT_NAME, DESCRIPTION) VALUES
  (1, 'TRIGGER',   'Submission lands',
      'Documents arrive on the run-scoped stage prefix; the directory-table stream wakes the task.'),
  (2, 'AISQL',     'Document intelligence',
      'AI_PARSE_DOCUMENT then AI_EXTRACT per document type. Deterministic, no agent.'),
  (3, 'SQL',       'Cross-validate and score',
      'Two rules in plain SQL: income variance vs threshold, document completeness. Then route.'),
  (4, 'AGENT',     'Policy and serviceability',
      'Cortex Agent. Retrieves policy clauses via Cortex Search, returns a structured verdict.'),
  (5, 'AGENT',     'Progression',
      'Cortex Agent. Consumes act 4 verdict, composes remediation and broker communication.'),
  (6, 'WRITEBACK', 'Write back',
      'Persists the final decision to the application record and closes the run.');

-- -----------------------------------------------------------------------------
-- RUN — one row per demo run.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE RUN (
  RUN_ID        STRING       NOT NULL PRIMARY KEY,
  FIXTURE_ID    STRING       NOT NULL,
  MODE          STRING       NOT NULL,
  STATUS        STRING       NOT NULL,
  ROUTE_OUTCOME STRING,                       -- set by act 3 (spec R7)
  STAGE_PREFIX  STRING       NOT NULL,        -- runs/<run_id>/ (spec R14)
  STARTED_AT    TIMESTAMP_NTZ NOT NULL,
  FINISHED_AT   TIMESTAMP_NTZ,
  ERROR_PAYLOAD VARIANT,                      -- populated on FAILED (spec R19)
  CONSTRAINT CHK_RUN_MODE   CHECK (MODE IN ('AUTONOMOUS','GATED')),
  CONSTRAINT CHK_RUN_STATUS CHECK (STATUS IN ('RUNNING','GATE','DONE','FAILED')),
  CONSTRAINT CHK_RUN_ROUTE  CHECK (
    ROUTE_OUTCOME IS NULL
    OR ROUTE_OUTCOME IN ('CLEAN','FLAGGED','INCOMPLETE','EXTRACTION_FAILED')
  )
)
COMMENT = 'One row per run. Keyed by RUN_ID like everything else (spec C8).';

-- -----------------------------------------------------------------------------
-- RUN_STATE — one row per act per run (spec R2). This is the spine: the console
-- reads it, the gate writes to it, and the gate-resume task streams off it.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE RUN_STATE (
  RUN_ID         STRING        NOT NULL,
  ACT_NO         NUMBER        NOT NULL,
  ACT_KIND       STRING        NOT NULL,
  STATUS         STRING        NOT NULL,
  IS_GATE        BOOLEAN       NOT NULL DEFAULT FALSE,
  STARTED_AT     TIMESTAMP_NTZ NOT NULL,
  FINISHED_AT    TIMESTAMP_NTZ,
  INPUT_PAYLOAD  VARIANT,
  OUTPUT_PAYLOAD VARIANT,
  -- Gate audit: who released it and when. Null unless this act was a gate.
  APPROVED_AT    TIMESTAMP_NTZ,
  APPROVED_BY    STRING,
  CONSTRAINT PK_RUN_STATE PRIMARY KEY (RUN_ID, ACT_NO),
  CONSTRAINT CHK_RS_STATUS CHECK (
    STATUS IN ('PENDING','RUNNING','GATE','APPROVED','DONE','FAILED')
  )
)
COMMENT = 'One row per act per run. Inserted at act start, never pre-created (spec C12).';

-- -----------------------------------------------------------------------------
-- AGENT_AUDIT — the observability substrate (spec R9). Richer than strictly
-- needed for the pipeline to work, because this table IS the console window.
--
-- Probe-derived field notes:
--   TOOL_CALLS  ordered array, each tool_use paired to its tool_result on
--               tool_use_id. Reconstructed from response content by index.
--   TOKENS_*    SUM over metadata.usage.tokens_consumed, which has one element
--               per model (orchestrator + guard model). Element [0] undercounts.
--   LATENCY_MS  measured around the call; the response does not carry it.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE AGENT_AUDIT (
  RUN_ID        STRING        NOT NULL,
  ACT_NO        NUMBER        NOT NULL,
  AGENT_NAME    STRING        NOT NULL,
  AGENT_VERSION STRING        NOT NULL,
  PROMPT        STRING        NOT NULL,
  TOOL_CALLS    VARIANT,
  RAW_RESPONSE  VARIANT,
  TOKENS_IN     NUMBER,
  TOKENS_OUT    NUMBER,
  LATENCY_MS    NUMBER,
  MODEL_NAMES   STRING,        -- which models actually ran, from tokens_consumed
  AGENT_RUN_ID  STRING,        -- Snowflake's own run id, for cross-referencing
  THREAD_ID     STRING,
  IS_ERROR      BOOLEAN       NOT NULL DEFAULT FALSE,
  ERROR_CODE    STRING,
  CREATED_AT    TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
  CONSTRAINT PK_AGENT_AUDIT PRIMARY KEY (RUN_ID, ACT_NO)
)
COMMENT = 'Full agent trace per invocation. Data source for the console AgentTrace panel.';

-- -----------------------------------------------------------------------------
-- DOCUMENT_EXTRACT — act 2 output, one row per document (spec R3).
-- PARSED_TEXT is kept because showing what the model actually read is a large
-- part of the "window into the process".
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE DOCUMENT_EXTRACT (
  RUN_ID          STRING        NOT NULL,
  DOC_TYPE        STRING        NOT NULL,
  RELATIVE_PATH   STRING        NOT NULL,
  PARSED_TEXT     STRING,
  EXTRACTED       VARIANT,
  EXTRACT_ERROR   STRING,
  PARSE_LATENCY_MS   NUMBER,
  EXTRACT_LATENCY_MS NUMBER,
  -- Provenance (spec C15). The console must SAY where a value came from rather
  -- than implying the model parsed the document at the instant act 2 rendered.
  -- 'ON_ARRIVAL' = extracted when the file landed; 'LIVE' = extracted by a call
  -- made inside act 2 while the demo was watching.
  EXTRACT_SOURCE     STRING,
  EXTRACT_ATTEMPTS   NUMBER DEFAULT 0,
  LIVE_LATENCY_MS    NUMBER,
  EXTRACTED_AT       TIMESTAMP_NTZ,
  CREATED_AT      TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
  -- Declared for intent and for the console's per-document join. Snowflake does
  -- NOT enforce primary keys, so writes must still use MERGE on this key --
  -- an on-arrival insert plus a live re-call would otherwise leave two rows.
  CONSTRAINT PK_DOCUMENT_EXTRACT PRIMARY KEY (RUN_ID, DOC_TYPE)
)
COMMENT = 'Per-document extract results and provenance for one run (spec R3, R22, C15).';

-- -----------------------------------------------------------------------------
-- APPLICATION_RECORD — the governed record that accretes across the run.
-- Columns fill in act by act; that accretion is the architectural claim the
-- console is meant to make visible.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE APPLICATION_RECORD (
  RUN_ID                  STRING        NOT NULL PRIMARY KEY,
  APP_ID                  STRING        NOT NULL,
  FIXTURE_ID              STRING        NOT NULL,
  -- act 1
  APPLICANT_NAME          STRING,
  DECLARED_ANNUAL_INCOME  NUMBER,
  DECLARED_PURCHASE_PRICE NUMBER,
  -- act 2
  EXTRACTED_ANNUAL_INCOME NUMBER,
  EXTRACTED_EMPLOYER      STRING,
  EXTRACTED_PURCHASE_PRICE NUMBER,
  DOCUMENTS_PRESENT       NUMBER,
  DOCUMENTS_REQUIRED      NUMBER,
  -- act 3
  INCOME_VARIANCE_PCT     FLOAT,
  COMPLETENESS_OK         BOOLEAN,
  SUBMISSION_SCORE        NUMBER,
  ROUTE_OUTCOME           STRING,
  -- act 4
  POLICY_VERDICT          STRING,
  POLICY_CLAUSES          VARIANT,
  POLICY_CONFIDENCE       FLOAT,
  -- act 5
  REMEDIATION             VARIANT,
  BROKER_COMMS            STRING,
  -- act 6
  FINAL_DECISION          STRING,
  CLOSED_AT               TIMESTAMP_NTZ
)
COMMENT = 'One governed record per run, accreting columns act by act.';

-- -----------------------------------------------------------------------------
-- EVENT_LOG — append-only narration for the console log pane.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE EVENT_LOG (
  RUN_ID     STRING        NOT NULL,
  SEQ        NUMBER        NOT NULL AUTOINCREMENT START 1 INCREMENT 1,
  LOGGED_AT  TIMESTAMP_NTZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
  LEVEL      STRING        NOT NULL,
  ACT_NO     NUMBER,
  MESSAGE    STRING        NOT NULL,
  CONSTRAINT CHK_LOG_LEVEL CHECK (LEVEL IN ('INFO','AGENT','GATE','WARN','ERROR'))
)
COMMENT = 'Append-only run narration for the console EventLog.';

-- =============================================================================
-- V_RUN_STATE_UI — the single projection the console polls (spec C11).
--
-- Left-joins ACT_DEFINITION so all six acts are always returned, including those
-- not yet reached. DISPLAY_STATUS is the only status the console should render:
--
--   PENDING   no row yet — act not reached
--   RUNNING   in progress, within the stall threshold
--   STALLED   in progress, past the threshold, no completion (spec R21)
--   GATE      parked awaiting approval
--   APPROVED  approved, successor not yet started
--   DONE      complete
--   FAILED    terminal failure (spec R19)
--
-- STALLED is computed here rather than in the client so that a killed task
-- surfaces as stalled no matter what is polling.
-- =============================================================================
CREATE OR REPLACE VIEW V_RUN_STATE_UI AS
WITH cfg AS (
  SELECT TRY_TO_NUMBER(CONFIG_VALUE) AS stall_seconds
  FROM DEMO_CONFIG
  WHERE CONFIG_KEY = 'stall_threshold_seconds'
),
runs AS (
  SELECT RUN_ID FROM RUN
)
SELECT
  r.RUN_ID,
  a.ACT_NO,
  a.ACT_KIND,
  a.ACT_NAME,
  a.DESCRIPTION                                        AS ACT_DESCRIPTION,
  COALESCE(s.STATUS, 'PENDING')                        AS RAW_STATUS,
  CASE
    WHEN s.RUN_ID IS NULL THEN 'PENDING'
    WHEN s.STATUS = 'RUNNING'
     AND DATEDIFF('second', s.STARTED_AT, CURRENT_TIMESTAMP()) > c.stall_seconds
      THEN 'STALLED'
    ELSE s.STATUS
  END                                                  AS DISPLAY_STATUS,
  s.IS_GATE,
  s.STARTED_AT,
  s.FINISHED_AT,
  DATEDIFF('millisecond', s.STARTED_AT,
           COALESCE(s.FINISHED_AT, CURRENT_TIMESTAMP())) AS ELAPSED_MS,
  DATEDIFF('second', s.STARTED_AT, CURRENT_TIMESTAMP()) AS AGE_SECONDS,
  c.stall_seconds                                      AS STALL_THRESHOLD_SECONDS,
  s.INPUT_PAYLOAD,
  s.OUTPUT_PAYLOAD,
  s.APPROVED_AT,
  s.APPROVED_BY,
  -- Agent trace, joined so the console gets act detail in one read.
  aa.AGENT_NAME,
  aa.AGENT_VERSION,
  aa.PROMPT,
  aa.TOOL_CALLS,
  aa.RAW_RESPONSE,
  aa.TOKENS_IN,
  aa.TOKENS_OUT,
  aa.LATENCY_MS,
  aa.MODEL_NAMES,
  aa.IS_ERROR                                          AS AGENT_IS_ERROR,
  aa.ERROR_CODE                                        AS AGENT_ERROR_CODE
FROM runs r
CROSS JOIN ACT_DEFINITION a
CROSS JOIN cfg c
LEFT JOIN RUN_STATE   s  ON s.RUN_ID  = r.RUN_ID AND s.ACT_NO  = a.ACT_NO
LEFT JOIN AGENT_AUDIT aa ON aa.RUN_ID = r.RUN_ID AND aa.ACT_NO = a.ACT_NO;

-- =============================================================================
-- V_RUN_SUMMARY — run list for the console history pane (spec R12).
-- =============================================================================
CREATE OR REPLACE VIEW V_RUN_SUMMARY AS
SELECT
  r.RUN_ID,
  r.FIXTURE_ID,
  f.APPLICANT_NAME,
  f.EXPECTED_OUTCOME,
  r.MODE,
  r.STATUS,
  r.ROUTE_OUTCOME,
  r.STARTED_AT,
  r.FINISHED_AT,
  DATEDIFF('millisecond', r.STARTED_AT,
           COALESCE(r.FINISHED_AT, CURRENT_TIMESTAMP()))       AS ELAPSED_MS,
  (SELECT COUNT(*) FROM RUN_STATE s
    WHERE s.RUN_ID = r.RUN_ID AND s.STATUS = 'DONE')           AS ACTS_DONE,
  (SELECT COUNT(*) FROM ACT_DEFINITION)                        AS ACTS_TOTAL,
  (SELECT COUNT(*) FROM RUN_STATE s
    WHERE s.RUN_ID = r.RUN_ID AND s.STATUS = 'GATE')           AS GATES_OPEN,
  (SELECT COALESCE(SUM(TOKENS_IN + TOKENS_OUT), 0) FROM AGENT_AUDIT aa
    WHERE aa.RUN_ID = r.RUN_ID)                                AS TOTAL_TOKENS,
  (SELECT COALESCE(SUM(LATENCY_MS), 0) FROM AGENT_AUDIT aa
    WHERE aa.RUN_ID = r.RUN_ID)                                AS TOTAL_AGENT_MS,
  r.ERROR_PAYLOAD
FROM RUN r
LEFT JOIN FIXTURE f ON f.FIXTURE_ID = r.FIXTURE_ID;

-- -----------------------------------------------------------------------------
-- V_DOCUMENTS_UI — per-document extraction with honest provenance (spec C15).
--
-- The console renders PROVENANCE_LABEL verbatim. It exists so the front end has
-- no reason to invent a claim about when inference happened: an on-arrival read
-- must not be presented as though the model parsed the PDF at that instant.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW V_DOCUMENTS_UI AS
SELECT
  de.RUN_ID,
  de.DOC_TYPE,
  de.RELATIVE_PATH,
  de.EXTRACTED,
  de.EXTRACT_ERROR,
  de.EXTRACT_SOURCE,
  de.EXTRACT_ATTEMPTS,
  de.EXTRACTED_AT,
  COALESCE(de.LIVE_LATENCY_MS, de.EXTRACT_LATENCY_MS)      AS INFERENCE_MS,
  CASE
    WHEN de.EXTRACT_SOURCE = 'LIVE'
      THEN 'Extracted live during act 2 (' ||
           COALESCE(de.LIVE_LATENCY_MS::STRING, '?') || 'ms, AI_EXTRACT)'
    WHEN de.EXTRACT_SOURCE = 'ON_ARRIVAL'
      THEN 'Extracted on arrival at ' ||
           COALESCE(TO_VARCHAR(de.EXTRACTED_AT, 'HH24:MI:SS'), '?') ||
           ' (AI_EXTRACT, ' || COALESCE(de.EXTRACT_LATENCY_MS::STRING, '?') ||
           'ms for the batch of 3 documents)'
    ELSE 'Extraction provenance unrecorded'
  END                                                       AS PROVENANCE_LABEL,
  -- True when a live call was attempted but every attempt exceeded its cap, so
  -- the displayed value is the on-arrival one. The console should say so.
  (de.EXTRACT_SOURCE = 'ON_ARRIVAL' AND COALESCE(de.EXTRACT_ATTEMPTS, 0) > 0)
                                                            AS LIVE_CALL_FELL_BACK
FROM DOCUMENT_EXTRACT de;

-- -----------------------------------------------------------------------------
-- Verification
-- -----------------------------------------------------------------------------
SELECT ACT_NO, ACT_KIND, ACT_NAME FROM ACT_DEFINITION ORDER BY ACT_NO;
SELECT CONFIG_KEY, CONFIG_VALUE FROM DEMO_CONFIG ORDER BY CONFIG_KEY;
SELECT 'schema created' AS status;
