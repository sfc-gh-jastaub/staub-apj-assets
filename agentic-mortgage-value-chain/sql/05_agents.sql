-- =============================================================================
-- 05_agents.sql — policy corpus, Cortex Search, and the two Cortex Agents
-- WI-2 · spec R5, R6, R9, C4, C5, C6, C14
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/05_agents.sql
--
-- Exactly two agents (C4). Everything deterministic stays in 04_extract.sql.
--
-- SP_CALL_AGENT at the bottom is the single most important procedure in the build:
-- it is the only path by which an agent is invoked, and it is what populates
-- AGENT_AUDIT — the table the console's window reads from. Three probe findings
-- are encoded in it and none of them are optional:
--
--   * DATA_AGENT_RUN NEVER RAISES. A failure returns {code, error_code, message}
--     and execution continues. Failure is detected by inspecting the response;
--     an exception handler alone would be dead code (spec R19).
--   * tokens_consumed is an ARRAY with one element per model (orchestrator plus a
--     guard model). Reading element [0] undercounts (spec R9).
--   * Tool calls are ordered in resp:content by array index, with tool_use and
--     tool_result as SEPARATE items linked on tool_use_id.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- -----------------------------------------------------------------------------
-- Probe cleanup (owed from Provision). Dropped here so a full rebuild leaves no
-- throwaway objects behind.
-- -----------------------------------------------------------------------------
DROP AGENT IF EXISTS PROBE_AGENT;
DROP FUNCTION IF EXISTS PROBE_LOOKUP_INCOME(STRING);
DROP TABLE IF EXISTS PROBE_RAW;
REMOVE @MORTGAGE_DEMO.CORE.BROKER_DROP/probe_extract/;
REMOVE @MORTGAGE_DEMO.CORE.BROKER_DROP/runs/probe0001/;
REMOVE @MORTGAGE_DEMO.CORE.BROKER_DROP/runs/T04/;

-- =============================================================================
-- Policy corpus. Six clauses, versioned.
--
-- HL-4.2.1 exists at both v11 (buffer 3.00%) and v12 (3.25%) so that clause
-- versioning is visible in the citations rather than merely asserted. Only v11 is
-- ACTIVE for this build; v12 is the seed for a future policy-change scenario
-- (spec NG4 keeps the portfolio re-underwrite out of scope).
-- =============================================================================
CREATE OR REPLACE TABLE POLICY_CLAUSE (
  CLAUSE_KEY     STRING NOT NULL,   -- e.g. HL-4.2.1
  CLAUSE_VERSION STRING NOT NULL,   -- e.g. v11
  IS_ACTIVE      BOOLEAN NOT NULL,
  EFFECTIVE_FROM DATE   NOT NULL,
  TITLE          STRING NOT NULL,
  CATEGORY       STRING NOT NULL,
  BODY           STRING NOT NULL,
  CONSTRAINT PK_POLICY_CLAUSE PRIMARY KEY (CLAUSE_KEY, CLAUSE_VERSION)
)
COMMENT = 'Synthetic credit policy corpus. Indexed by Cortex Search for the Policy Agent.';

INSERT INTO POLICY_CLAUSE
  (CLAUSE_KEY, CLAUSE_VERSION, IS_ACTIVE, EFFECTIVE_FROM, TITLE, CATEGORY, BODY)
VALUES
  ('HL-3.1.2', 'v4', TRUE, '2025-07-01',
   'Verification of PAYG income', 'income',
   'PAYG income must be evidenced by a payslip issued within the last 60 days showing employer name, employee name and gross annual salary. Where the gross annual salary evidenced on the payslip differs from the amount declared on the application by more than 5 percent, the lower of the two figures must be used for assessment and the application must be referred to an assessor. A variance exceeding 15 percent must additionally be recorded as an income discrepancy exception.'),

  ('HL-3.1.9', 'v3', TRUE, '2025-07-01',
   'Incomplete or unverifiable income evidence', 'income',
   'Where income evidence is absent, illegible, or cannot be verified from the document supplied, assessable income is nil for the affected component. An application whose primary income cannot be verified must not proceed to serviceability assessment and must be returned to the broker with a specific request for compliant evidence. Estimating income in the absence of evidence is not permitted under any circumstance.'),

  ('HL-4.2.1', 'v11', TRUE, '2026-03-01',
   'Serviceability assessment buffer', 'serviceability',
   'All home loan applications must be assessed at the higher of the product floor rate or the applicant rate plus an assessment buffer of 3.00 percentage points, in accordance with APRA prudential guidance. Net monthly surplus after assessed commitments, living expenses and the buffered repayment must be greater than zero for the application to be deemed to service. An application returning a negative surplus does not service and must not be approved without an approved policy exception.'),

  ('HL-4.2.1', 'v12', FALSE, '2026-09-01',
   'Serviceability assessment buffer', 'serviceability',
   'All home loan applications must be assessed at the higher of the product floor rate or the applicant rate plus an assessment buffer of 3.25 percentage points. Net monthly surplus after assessed commitments, living expenses and the buffered repayment must be greater than zero for the application to be deemed to service.'),

  ('HL-4.4.2', 'v6', TRUE, '2025-10-01',
   'Living expenses floor', 'serviceability',
   'Assessed living expenses must be the higher of the applicant declared expenses and the applicable Household Expenditure Measure benchmark for the household composition. Declared expenses below the benchmark must not be accepted without documented justification.'),

  ('HL-5.1.3', 'v2', TRUE, '2025-07-01',
   'Required documents for a purchase application', 'documentation',
   'A purchase application is not complete until the lender holds a current payslip, three months of transaction account statements, and a signed contract of sale identifying the security property and the purchase price. An application missing any required document must not proceed to credit assessment and must be returned to the broker specifying precisely which documents are outstanding.'),

  ('HL-6.2.1', 'v5', TRUE, '2025-07-01',
   'Loan to value ratio and mortgage insurance', 'security',
   'Where the loan to value ratio exceeds 80 percent, lenders mortgage insurance is required and the application must be assessed against the insurer policy in addition to lender policy. Loan to value ratio is calculated on the lower of the contract of sale purchase price and the valuation assessed value.');

-- -----------------------------------------------------------------------------
-- Searchable projection. Concatenating key, version and title into the indexed
-- text lets the agent cite a clause id it has actually seen, rather than
-- reconstructing one from memory.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE VIEW V_POLICY_SEARCH AS
SELECT
  CLAUSE_KEY || ' ' || CLAUSE_VERSION AS CLAUSE_REF,
  CLAUSE_KEY,
  CLAUSE_VERSION,
  CATEGORY,
  TITLE,
  CLAUSE_KEY || ' (' || CLAUSE_VERSION || ') ' || TITLE || CHAR(10) || BODY AS SEARCH_TEXT
FROM POLICY_CLAUSE
WHERE IS_ACTIVE;

CREATE OR REPLACE CORTEX SEARCH SERVICE POLICY_SEARCH
  ON SEARCH_TEXT
  ATTRIBUTES CLAUSE_REF, CLAUSE_KEY, CLAUSE_VERSION, CATEGORY, TITLE
  WAREHOUSE = MORTGAGE_DEMO_WH
  TARGET_LAG = '1 hour'
  COMMENT = 'Credit policy corpus for the Policy Agent (spec R5).'
  AS SELECT SEARCH_TEXT, CLAUSE_REF, CLAUSE_KEY, CLAUSE_VERSION, CATEGORY, TITLE
     FROM V_POLICY_SEARCH;

-- -----------------------------------------------------------------------------
-- Why the Policy Agent keeps the BUILT-IN cortex_search tool (probed 2026-08-19)
--
-- The built-in tool runs inside the search service, so it emits no query row:
-- act 4's ~4 searches are invisible in QUERY_HISTORY until DATA_AGENT_RUN returns
-- and AGENT_AUDIT is written. A *custom* tool would be visible within ~300ms of
-- firing, mid-flight (probe P7). Making the searches stream live therefore means
-- replacing this tool -- and both routes to that were tested and rejected:
--
--   1. Procedure-backed tool: REJECTED BY THE PLATFORM. The tool executor resolves
--      the identifier as a UDF only -- "Unknown user-defined function
--      MORTGAGE_DEMO.CORE.SEARCH_CREDIT_POLICY" -- even though the procedure itself
--      worked when called directly.
--   2. UDF-backed tool over the search service: IMPOSSIBLE. SEARCH_PREVIEW's query
--      argument must be constant ("argument 2 to function
--      SYSTEM$CORTEX_SEARCH_QUERY needs to be constant"); a UDF parameter compiles
--      to CORRELATION(null) and the function is rejected. The same applies inside
--      TABLE(FLATTEN(...)) and nested TO_JSON(OBJECT_CONSTRUCT(...)).
--
-- A UDF doing AI_EMBED + VECTOR_COSINE_SIMILARITY over POLICY_CLAUSE *does* work
-- with a dynamic query (verified: same top clause, HL-4.2.1, sim 0.54), but it
-- bypasses the Cortex Search service and so would amend spec R5. Operator chose to
-- keep R5 intact and have the console stream what is genuinely live instead.
-- -----------------------------------------------------------------------------

-- =============================================================================
-- Remediation catalogue + lookup tool for the Progression Agent.
--
-- Giving act 5 a real tool matters for the demo: without one its trace would show
-- reasoning but no tool calls, and the console's AgentTrace panel would look empty
-- for half the agents on screen.
-- =============================================================================
CREATE OR REPLACE TABLE REMEDIATION_ACTION (
  ROUTE_OUTCOME STRING NOT NULL,
  ACTION_CODE   STRING NOT NULL,
  OWNER         STRING NOT NULL,
  ACTION_TEXT   STRING NOT NULL,
  CONSTRAINT PK_REMEDIATION PRIMARY KEY (ROUTE_OUTCOME, ACTION_CODE)
);

INSERT INTO REMEDIATION_ACTION (ROUTE_OUTCOME, ACTION_CODE, OWNER, ACTION_TEXT) VALUES
  ('FLAGGED','REQ_INCOME_EVIDENCE','broker','Request two most recent payslips plus an employer letter confirming gross annual salary.'),
  ('FLAGGED','CONFIRM_DECLARED','broker','Ask the broker to confirm or correct the declared income figure on the application.'),
  ('FLAGGED','OPEN_ASSESSOR_TASK','assessor','Open an assessment task with the income discrepancy attached for delegated review.'),
  ('INCOMPLETE','REQ_MISSING_DOCS','broker','Request the outstanding required documents, naming each one explicitly.'),
  ('INCOMPLETE','HOLD_ASSESSMENT','ops','Hold the application out of the assessment queue until the document set is complete.'),
  ('EXTRACTION_FAILED','REQ_LEGIBLE_COPY','broker','Request a legible copy of the unreadable document; do not estimate the missing figures.'),
  ('EXTRACTION_FAILED','FLAG_DOC_QUALITY','ops','Record a document quality exception against the submitting broker.'),
  ('CLEAN','PROCEED_ASSESSMENT','ops','Advance the application to credit assessment; no remediation required.'),
  ('CLEAN','NOTIFY_BROKER_PROGRESS','broker','Notify the broker that the submission passed validation and is progressing.');

CREATE OR REPLACE FUNCTION LOOKUP_REMEDIATION_ACTIONS(route_outcome STRING)
RETURNS STRING
LANGUAGE SQL
COMMENT = 'Custom tool for the Progression Agent: standard actions for a route outcome.'
AS
$$
  -- Three traps here, all found by reading the agent's own tool_result errors:
  --
  -- 1. The parameter name is NOT free. The agent invokes this UDF with a NAMED
  --    argument taken from the tool's input_schema property, so the parameter
  --    must be called route_outcome, or the call fails with
  --    "named arguments [ROUTE_OUTCOME] do not match any signature".
  -- 2. That name collides with REMEDIATION_ACTION.ROUTE_OUTCOME. Unqualified,
  --    `WHERE ROUTE_OUTCOME = route_outcome` resolves BOTH sides to the column,
  --    so the predicate is always true and every row returns for every input --
  --    silently. The table alias `ra` is what disambiguates it.
  -- 3. LISTAGG's delimiter must be a CONSTANT: CHAR(10) is rejected and Snowflake
  --    has no E'' prefix, so '\n' it is. LISTAGG over zero rows also returns ''
  --    rather than NULL, so NULLIF is needed for the fallback to be reachable.
  SELECT COALESCE(
    NULLIF(
      LISTAGG(ra.ACTION_CODE || ' [' || ra.OWNER || '] ' || ra.ACTION_TEXT, '\n')
        WITHIN GROUP (ORDER BY ra.ACTION_CODE),
      ''),
    'No catalogued actions for outcome: ' || route_outcome
  )
  FROM REMEDIATION_ACTION ra
  WHERE ra.ROUTE_OUTCOME = route_outcome
$$;

-- =============================================================================
-- AGENT 4 — Policy and serviceability.
--
-- Must return structured JSON (spec R5). The response instruction is emphatic
-- about that because act 5 consumes these exact fields and A5 asserts the match;
-- prose here would break the handoff.
-- =============================================================================
CREATE OR REPLACE AGENT POLICY_AGENT
  COMMENT = 'Act 4. Applies credit policy to a validated submission and returns a structured verdict.'
  PROFILE = '{"display_name": "Policy & Serviceability", "color": "blue"}'
  FROM SPECIFICATION
$$
models:
  orchestration: auto

orchestration:
  budget:
    seconds: 120
    tokens: 32000

instructions:
  response: |
    You are a mortgage credit policy assessor. You do not make approval decisions;
    you produce a recommendation with citations for a human with delegated authority.

    You MUST reply with a single JSON object and nothing else. No preamble, no
    markdown fence, no commentary. The object must have exactly these keys:

      "verdict"     one of: SERVICES, DOES_NOT_SERVICE, REFER, RETURN_TO_BROKER
      "surplus"     estimated net monthly surplus as a number, or null if it
                    cannot be determined from the evidence supplied
      "clauses"     array of clause references you actually retrieved, each in the
                    form "HL-4.2.1 v11". Never invent a clause reference.
      "confidence"  number between 0 and 1
      "reasoning"   one short paragraph, plain text

    Choose RETURN_TO_BROKER when required documents or income evidence are missing
    or unreadable. Choose REFER when the evidence is complete but a discrepancy
    needs delegated judgement. Never estimate income that is not evidenced.
  orchestration: |
    Always call the policy_search tool before forming a verdict, and cite only
    clauses returned by it. Search for the policy areas relevant to the submission:
    income verification, serviceability buffer, required documents, and LVR.

tools:
  - tool_spec:
      type: "cortex_search"
      name: "policy_search"
      description: "Searches the lender's credit policy corpus. Use for any question about income verification, serviceability buffers, assessment rates, required documents, living expenses or LVR. Returns clause text with its clause reference and version. Query with the policy topic, not with applicant details."

tool_resources:
  policy_search:
    name: "MORTGAGE_DEMO.CORE.POLICY_SEARCH"
    max_results: "4"
    title_column: "TITLE"
    id_column: "CLAUSE_REF"
$$;

-- =============================================================================
-- AGENT 5 — Progression.
--
-- Consumes act 4's verdict JSON. The handoff is the thing being demonstrated
-- (spec R6), so the input is passed explicitly in the prompt and asserted by A5.
-- =============================================================================
CREATE OR REPLACE AGENT PROGRESSION_AGENT
  COMMENT = 'Act 5. Turns a policy verdict into remediation actions and broker communication.'
  PROFILE = '{"display_name": "Progression", "color": "green"}'
  FROM SPECIFICATION
$$
models:
  orchestration: auto

orchestration:
  budget:
    seconds: 120
    tokens: 32000

instructions:
  response: |
    You are a mortgage operations coordinator. You receive a credit policy verdict
    that has already been produced by an upstream assessor agent, and you decide
    what happens next. You do not re-assess credit policy and you do not overturn
    the verdict.

    You MUST reply with a single JSON object and nothing else. No preamble, no
    markdown fence. The object must have exactly these keys:

      "actions"        array of objects, each with "code", "owner", "text"
      "broker_message" a short professional message to the submitting broker,
                       plain text, no greeting or signature
      "escalate"       boolean, true if a human assessor must review before
                       anything is sent to the customer
      "acknowledged_verdict" the verdict string you were given, echoed back
      "acknowledged_clauses" the clause references you were given, echoed back

    Echo the verdict and clauses back exactly as supplied. They are the audit link
    between your decision and the assessment it was based on.
  orchestration: |
    Always call lookup_remediation_actions with the route outcome you are given,
    and base your actions on the catalogue it returns rather than inventing them.

tools:
  - tool_spec:
      type: "generic"
      name: "lookup_remediation_actions"
      description: "Returns the catalogued standard remediation actions for a submission route outcome. Call this before composing actions. Input must be exactly one of: CLEAN, FLAGGED, INCOMPLETE, EXTRACTION_FAILED."
      input_schema:
        type: "object"
        properties:
          route_outcome:
            type: "string"
            description: "One of CLEAN, FLAGGED, INCOMPLETE, EXTRACTION_FAILED"
        required:
          - route_outcome

tool_resources:
  lookup_remediation_actions:
    type: "function"
    identifier: "MORTGAGE_DEMO.CORE.LOOKUP_REMEDIATION_ACTIONS"
    execution_environment:
      type: "warehouse"
      warehouse: "MORTGAGE_DEMO_WH"
      query_timeout: 30
$$;

-- =============================================================================
-- SP_CALL_AGENT — the ONLY way an agent is invoked in this build.
--
-- Returns the parsed response as VARIANT and writes the full trace to
-- AGENT_AUDIT (spec R9). Callers must check :result:__is_error rather than
-- relying on an exception, because DATA_AGENT_RUN does not raise.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_CALL_AGENT(
  P_RUN_ID     STRING,
  P_ACT_NO     NUMBER,
  P_AGENT_NAME STRING,     -- unqualified, e.g. POLICY_AGENT
  P_VERSION    STRING,     -- version suffix, e.g. LIVE or VERSION$1
  P_PROMPT     STRING
)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Invokes a Cortex Agent, records the full trace to AGENT_AUDIT, and reports failure by inspecting the response (spec R9, R19).'
AS
$$
DECLARE
  v_fqn        STRING;
  v_body       STRING;
  v_raw        STRING;
  v_resp       VARIANT;
  v_t0         TIMESTAMP_NTZ;
  v_latency    NUMBER;
  v_is_error   BOOLEAN;
  v_error_code STRING;
  v_tool_calls VARIANT;
  v_tokens_in  NUMBER;
  v_tokens_out NUMBER;
  v_models     STRING;
  v_text          STRING;
  v_agent_run_id  STRING;
  v_thread_id     STRING;
BEGIN
  v_fqn  := 'MORTGAGE_DEMO.CORE.' || :P_AGENT_NAME || '!' || :P_VERSION;

  -- Build the request body. TO_JSON on an OBJECT_CONSTRUCT keeps the prompt safely
  -- escaped; hand-concatenating JSON around free text would break on any quote.
  v_body := (
    SELECT TO_JSON(OBJECT_CONSTRUCT(
      'messages', ARRAY_CONSTRUCT(
        OBJECT_CONSTRUCT(
          'role', 'user',
          'content', ARRAY_CONSTRUCT(
            OBJECT_CONSTRUCT('type', 'text', 'text', :P_PROMPT)
          )
        )
      )
    ))
  );

  v_t0 := CURRENT_TIMESTAMP();
  v_raw := SNOWFLAKE.CORTEX.DATA_AGENT_RUN(:v_fqn, :v_body, TRUE);
  v_latency := DATEDIFF('millisecond', :v_t0, CURRENT_TIMESTAMP());

  v_resp := TRY_PARSE_JSON(:v_raw);

  -- ---- failure detection by inspection, NOT by exception (spec R19) ---------
  -- Note: variant path navigation happens inside SQL statements against the raw
  -- string bind (:v_raw). Navigating a VARIANT *scripting variable* with a path
  -- (:v_resp:code) does not resolve inside SQL — the variable is invisible to the
  -- FLATTEN/relational context. Re-parsing the string is cheap and unambiguous.
  SELECT
    (r IS NULL
     OR r:code IS NOT NULL
     OR r:error_code IS NOT NULL
     OR COALESCE(r:status::STRING, 'error') <> 'completed'),
    COALESCE(r:code::STRING, r:error_code::STRING)
  INTO :v_is_error, :v_error_code
  FROM (SELECT TRY_PARSE_JSON(:v_raw) AS r);

  -- ---- ordered tool calls, tool_use paired to tool_result on tool_use_id ----
  SELECT ARRAY_AGG(OBJECT_CONSTRUCT(
           'seq',         f.index,
           'kind',        f.value:type::STRING,
           'tool_name',   COALESCE(f.value:tool_use:name::STRING,
                                   f.value:tool_result:name::STRING),
           'tool_use_id', COALESCE(f.value:tool_use:tool_use_id::STRING,
                                   f.value:tool_result:tool_use_id::STRING),
           'tool_type',   COALESCE(f.value:tool_use:type::STRING,
                                   f.value:tool_result:type::STRING),
           'input',       f.value:tool_use:input,
           'status',      f.value:tool_result:status::STRING,
           'result',      f.value:tool_result:content
         )) WITHIN GROUP (ORDER BY f.index)
  INTO :v_tool_calls
  FROM LATERAL FLATTEN(input => TRY_PARSE_JSON(:v_raw):content) f
  WHERE f.value:type::STRING IN ('tool_use', 'tool_result');

  -- ---- tokens: SUM across models, never element [0] (spec R9) ---------------
  SELECT
    SUM(tc.value:input_tokens:total::NUMBER),
    SUM(tc.value:output_tokens:total::NUMBER),
    LISTAGG(DISTINCT tc.value:model_name::STRING, ', ')
  INTO :v_tokens_in, :v_tokens_out, :v_models
  FROM LATERAL FLATTEN(input => TRY_PARSE_JSON(:v_raw):metadata:usage:tokens_consumed) tc;

  -- ---- final assistant text and Snowflake's own ids ------------------------
  SELECT
    MAX(CASE WHEN f.value:type::STRING = 'text' THEN f.value:text::STRING END)
  INTO :v_text
  FROM LATERAL FLATTEN(input => TRY_PARSE_JSON(:v_raw):content) f;

  SELECT r:metadata:run_id::STRING, r:metadata:thread_id::STRING
  INTO :v_agent_run_id, :v_thread_id
  FROM (SELECT TRY_PARSE_JSON(:v_raw) AS r);

  MERGE INTO AGENT_AUDIT t
  USING (SELECT :P_RUN_ID AS RUN_ID, :P_ACT_NO AS ACT_NO) s
    ON t.RUN_ID = s.RUN_ID AND t.ACT_NO = s.ACT_NO
  WHEN MATCHED THEN UPDATE SET
    AGENT_NAME = :P_AGENT_NAME, AGENT_VERSION = :P_VERSION, PROMPT = :P_PROMPT,
    TOOL_CALLS = :v_tool_calls, RAW_RESPONSE = :v_resp,
    TOKENS_IN = :v_tokens_in, TOKENS_OUT = :v_tokens_out, LATENCY_MS = :v_latency,
    MODEL_NAMES = :v_models, AGENT_RUN_ID = :v_agent_run_id,
    THREAD_ID = :v_thread_id,
    IS_ERROR = :v_is_error, ERROR_CODE = :v_error_code,
    CREATED_AT = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT
    (RUN_ID, ACT_NO, AGENT_NAME, AGENT_VERSION, PROMPT, TOOL_CALLS, RAW_RESPONSE,
     TOKENS_IN, TOKENS_OUT, LATENCY_MS, MODEL_NAMES, AGENT_RUN_ID, THREAD_ID,
     IS_ERROR, ERROR_CODE)
  VALUES
    (:P_RUN_ID, :P_ACT_NO, :P_AGENT_NAME, :P_VERSION, :P_PROMPT, :v_tool_calls, :v_resp,
     :v_tokens_in, :v_tokens_out, :v_latency, :v_models, :v_agent_run_id,
     :v_thread_id, :v_is_error, :v_error_code);

  -- Surface the assistant's final text alongside the flags so callers do not have
  -- to re-walk the content array.
  RETURN OBJECT_CONSTRUCT(
    '__is_error',   :v_is_error,
    '__error_code', :v_error_code,
    '__latency_ms', :v_latency,
    '__tokens_in',  :v_tokens_in,
    '__tokens_out', :v_tokens_out,
    'text', :v_text,
    'raw', :v_resp
  );
END;
$$;

-- -----------------------------------------------------------------------------
-- FN_AGENT_JSON — pull the JSON object out of an agent's text reply.
-- Models occasionally wrap JSON in a markdown fence despite instructions, so the
-- object is located by brace span rather than assuming a bare payload.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION FN_AGENT_JSON(txt STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Extracts the first JSON object from an agent text reply, tolerating markdown fences.'
AS
$$
  -- Greedy match from the first brace to the last, with 's' so '.' spans newlines.
  -- Tolerates ```json fences and any stray preamble the model adds despite
  -- being told not to.
  TRY_PARSE_JSON(REGEXP_SUBSTR(txt, '\\{.*\\}', 1, 1, 's'))
$$;

SHOW AGENTS LIKE '%_AGENT' IN SCHEMA MORTGAGE_DEMO.CORE;
SELECT 'agents created' AS status;
