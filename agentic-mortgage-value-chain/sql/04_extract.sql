-- =============================================================================
-- 04_extract.sql — acts 2 and 3: document intelligence, scoring, routing
-- WI-2 · spec R3, R4, R7
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/04_extract.sql
--
-- No agent is involved in either act. That is the point: extraction, arithmetic
-- and threshold checks are deterministic and belong in SQL where anyone can read
-- and audit them. A4 asserts the absence of an AGENT_AUDIT row for act 3.
--
-- Two probe-derived rules govern the null handling here, and both caused silent
-- failures in testing before they were understood:
--
--   1. AI_EXTRACT returns the LITERAL STRING 'None' for a value it cannot find,
--      not SQL NULL. An IS NULL test passes straight through and an unreadable
--      document scores as a clean one.
--   2. Numbers come back as strings ('148000.00'), so everything numeric goes
--      through TRY_TO_NUMBER — which conveniently also maps 'None' to NULL.
--
-- FN_CLEAN_STR below is the single place that knowledge lives.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- -----------------------------------------------------------------------------
-- Normalise an AI_EXTRACT string field to a real NULL when it carries no value.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION FN_CLEAN_STR(v STRING)
RETURNS STRING
LANGUAGE SQL
COMMENT = 'AI_EXTRACT returns the string ''None'' for missing values, not NULL. Normalise it.'
AS
$$
  NULLIF(NULLIF(NULLIF(TRIM(COALESCE(v, '')), 'None'), 'null'), '')
$$;

CREATE OR REPLACE FUNCTION FN_CLEAN_NUM(v STRING)
RETURNS FLOAT
LANGUAGE SQL
COMMENT = 'Numeric variant of FN_CLEAN_STR. TRY_TO_NUMBER also nulls ''None''.'
AS
$$
  TRY_TO_DOUBLE(FN_CLEAN_STR(v))
$$;

-- =============================================================================
-- ACT 2 — document intelligence (spec R3)
--
-- AI_EXTRACT ONLY. AI_PARSE_DOCUMENT WAS REMOVED, AND THAT WAS MEASURED.
--
-- The first end-to-end run hung in act 2. Isolating the two calls showed
-- AI_PARSE_DOCUMENT(..., {'mode':'LAYOUT'}) hanging indefinitely on
-- f01/bank_statement.pdf (>480s, task still EXECUTING), while AI_EXTRACT on the
-- very same file returned in about a second with correct values
-- ({"account_holder":"Priya Sharma","closing_balance":"62400.00"}).
-- AI_PARSE_DOCUMENT had only ever been probed against the payslips, which is why
-- this surfaced late.
--
-- Dropping it is a deviation from spec R3, which names both functions. The
-- substance of R3 survives: extraction is still live, still from real PDFs, and
-- still fixture-specific. AI_EXTRACT parses internally, so nothing is lost except
-- the markdown rendering of the page -- and the console shows AI_EXTRACT's full
-- response envelope instead, which is better evidence anyway. It also halves the
-- AISQL calls per run from six to three.
--
-- Set-based per document type, one statement each, because responseFormat differs
-- by type. A document that is absent simply yields zero rows -- which is exactly
-- how INCOMPLETE is detected downstream (presence, not field nullity).
-- =============================================================================
-- =============================================================================
-- SP_EXTRACT_ARRIVED — extract all three documents in ONE statement.
--
-- One statement, three UNION ALL branches. It must be one statement so the three
-- inference calls proceed concurrently rather than summing; it must be UNION ALL
-- rather than a LIKE prefix because responseFormat differs per document type, and
-- a superset format would raise the median (measured: 3-field 20.1s vs 2-field
-- 1.7s) even though field count does not drive the tail.
--
-- MERGE, not INSERT: the declared PK on (RUN_ID, DOC_TYPE) is NOT enforced by
-- Snowflake, and act 2 may later re-extract the payslip live.
-- =============================================================================
ALTER TABLE RUN ADD COLUMN IF NOT EXISTS EXTRACT_LOCK_VERSION NUMBER DEFAULT 0;

CREATE OR REPLACE PROCEDURE SP_EXTRACT_ARRIVED(P_RUN_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Extracts every document present in a run prefix, one statement, three concurrent AI_EXTRACT calls (spec R22).'
AS
$$
DECLARE
  v_prefix STRING;
  v_t0     TIMESTAMP_NTZ;
  v_ms     NUMBER DEFAULT 0;
  v_found  NUMBER DEFAULT 0;
  v_locked NUMBER DEFAULT 0;
BEGIN
  BEGIN TRANSACTION;
  UPDATE RUN SET EXTRACT_LOCK_VERSION = COALESCE(EXTRACT_LOCK_VERSION, 0) + 1
  WHERE RUN_ID = :P_RUN_ID AND STATUS = 'RUNNING';
  v_locked := SQLROWCOUNT;
  IF (:v_locked <> 1) THEN
    ROLLBACK;
    RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'documents', 0, 'skipped', TRUE);
  END IF;

  SELECT COUNT(*) INTO :v_found FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;
  IF (:v_found > 0) THEN
    COMMIT;
    RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'documents', :v_found, 'reused', TRUE);
  END IF;

  SELECT STAGE_PREFIX INTO :v_prefix FROM RUN WHERE RUN_ID = :P_RUN_ID;
  v_t0 := CURRENT_TIMESTAMP();

  MERGE INTO DOCUMENT_EXTRACT t
  USING (
    SELECT 'payslip' AS DOC_TYPE, d.RELATIVE_PATH,
           AI_EXTRACT(
             file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', d.RELATIVE_PATH),
             responseFormat => {
               'employer_name': 'The name of the employing company issuing this payslip',
               'employee_name': 'The full name of the employee',
               'gross_annual_income': 'The gross annual salary as a number, digits only, no currency symbol or commas'
             }):response AS EXTRACTED
    FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
    WHERE d.RELATIVE_PATH = :v_prefix || 'payslip.pdf'
    UNION ALL
    SELECT 'bank_statement', d.RELATIVE_PATH,
           AI_EXTRACT(
             file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', d.RELATIVE_PATH),
             responseFormat => {
               'account_holder': 'The full name of the account holder',
               'closing_balance': 'The closing balance as a number, digits only, no currency symbol or commas'
             }):response
    FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
    WHERE d.RELATIVE_PATH = :v_prefix || 'bank_statement.pdf'
    UNION ALL
    SELECT 'contract_of_sale', d.RELATIVE_PATH,
           AI_EXTRACT(
             file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', d.RELATIVE_PATH),
             responseFormat => {
               'property_address': 'The full street address of the property being sold',
               'purchase_price': 'The purchase price as a number, digits only, no currency symbol or commas'
             }):response
    FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
    WHERE d.RELATIVE_PATH = :v_prefix || 'contract_of_sale.pdf'
  ) s
  ON t.RUN_ID = :P_RUN_ID AND t.DOC_TYPE = s.DOC_TYPE
  WHEN MATCHED THEN UPDATE SET
    RELATIVE_PATH = s.RELATIVE_PATH, EXTRACTED = s.EXTRACTED,
    EXTRACT_SOURCE = 'ON_ARRIVAL', EXTRACTED_AT = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT
    (RUN_ID, DOC_TYPE, RELATIVE_PATH, EXTRACTED, EXTRACT_SOURCE, EXTRACTED_AT)
  VALUES
    (:P_RUN_ID, s.DOC_TYPE, s.RELATIVE_PATH, s.EXTRACTED, 'ON_ARRIVAL', CURRENT_TIMESTAMP());

  -- Timed in a separate statement: CURRENT_TIMESTAMP() is a statement-level
  -- constant, so a DATEDIFF inside the MERGE would measure its own start time.
  -- This is BATCH wall time across three documents, not per-document latency,
  -- and V_DOCUMENTS_UI labels it as such.
  v_ms := DATEDIFF('millisecond', :v_t0, CURRENT_TIMESTAMP());
  UPDATE DOCUMENT_EXTRACT SET EXTRACT_LATENCY_MS = :v_ms
   WHERE RUN_ID = :P_RUN_ID AND EXTRACT_SOURCE = 'ON_ARRIVAL';

  SELECT COUNT(*) INTO :v_found FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;
  COMMIT;
  RETURN OBJECT_CONSTRUCT('run_id', :P_RUN_ID, 'documents', :v_found, 'batch_ms', :v_ms);
EXCEPTION
  WHEN OTHER THEN
    ROLLBACK;
    RAISE;
END;
$$;

-- =============================================================================
-- SP_PROCESS_ARRIVALS — task entry point for the extract-on-arrival stream.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_PROCESS_ARRIVALS()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Consumes BROKER_EXTRACT_STREAM and extracts each arriving submission ahead of the acts.'
AS
$$
DECLARE
  v_runs   ARRAY;
  v_res    VARIANT;
  v_out    ARRAY DEFAULT ARRAY_CONSTRUCT();
  v_run_id STRING;
  i        NUMBER DEFAULT 0;
BEGIN
  -- Reading the stream inside DML is what advances its offset.
  CREATE OR REPLACE TEMPORARY TABLE _arrived AS
  SELECT DISTINCT SPLIT_PART(RELATIVE_PATH, '/', 2) AS RUN_ID
  FROM BROKER_EXTRACT_STREAM
  WHERE METADATA$ACTION = 'INSERT' AND RELATIVE_PATH LIKE 'runs/%';

  SELECT ARRAY_AGG(DISTINCT RUN_ID) INTO :v_runs
  FROM _arrived WHERE RUN_ID IN (SELECT RUN_ID FROM RUN);

  IF (:v_runs IS NULL OR ARRAY_SIZE(:v_runs) = 0) THEN
    RETURN OBJECT_CONSTRUCT('extracted', 0, 'note', 'stream had no known runs');
  END IF;

  FOR i IN 0 TO ARRAY_SIZE(:v_runs) - 1 DO
    v_run_id := GET(:v_runs, :i)::STRING;
    CALL SP_EXTRACT_ARRIVED(:v_run_id) INTO :v_res;
    v_out := ARRAY_APPEND(:v_out, :v_res);
  END FOR;

  RETURN OBJECT_CONSTRUCT('extracted', ARRAY_SIZE(:v_runs), 'results', :v_out);
END;
$$;

-- =============================================================================
-- SP_EXTRACT_ONE_LIVE — exactly one live AI_EXTRACT call. Returns the value, and
-- deliberately WRITES NOTHING.
--
-- Not writing is the whole point. If this procedure wrote on failure it could
-- leave NULL extracted fields, and `payslip_fields_ok` is defined as
-- `extracted_income IS NOT NULL AND extracted_employer IS NOT NULL` -- so a
-- timeout would be indistinguishable from fixture f08's genuinely empty payslip
-- and would misroute a sound application to EXTRACTION_FAILED. The caller writes
-- only on success, which makes the fallback non-destructive by construction
-- rather than by remembering to be careful (spec R22).
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_EXTRACT_ONE_LIVE(P_RUN_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'One live payslip AI_EXTRACT call. Returns the value; writes nothing (spec R22).'
AS
$$
DECLARE
  v_prefix STRING;
  v_t0     TIMESTAMP_NTZ;
  v_ms     NUMBER;
  v_val    VARIANT;
BEGIN
  SELECT STAGE_PREFIX INTO :v_prefix FROM RUN WHERE RUN_ID = :P_RUN_ID;
  v_t0 := CURRENT_TIMESTAMP();

  SELECT AI_EXTRACT(
           file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', d.RELATIVE_PATH),
           responseFormat => {
             'employer_name': 'The name of the employing company issuing this payslip',
             'employee_name': 'The full name of the employee',
             'gross_annual_income': 'The gross annual salary as a number, digits only, no currency symbol or commas'
           }):response
    INTO :v_val
  FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
  WHERE d.RELATIVE_PATH = :v_prefix || 'payslip.pdf';

  v_ms := DATEDIFF('millisecond', :v_t0, CURRENT_TIMESTAMP());
  RETURN OBJECT_CONSTRUCT('extracted', :v_val, 'live_latency_ms', :v_ms);
END;
$$;

-- =============================================================================
-- ACT 2 — SP_ENSURE_EXTRACTED (spec R3 amended, R22)
--
-- Poll for the on-arrival rows, then make ONE genuine live call so real
-- inference happens while the demo is watching, bounded by
-- STATEMENT_TIMEOUT_IN_SECONDS with a bounded retry count.
--
-- Worst case = poll_seconds + (max_attempts x attempt_seconds), which is what
-- A19 asserts. AI_EXTRACT has no timeout argument and no retry control, so this
-- is the only supported bound.
--
-- WHERE THE BOUND LIVES: a stored procedure CANNOT execute ALTER SESSION -- not
-- directly and not via EXECUTE IMMEDIATE ('Unsupported statement type
-- ALTER_SESSION'), the same restriction class as REMOVE. The commonly cited
-- set-timeout-then-retry pattern works only in an ANONYMOUS BLOCK, which is
-- session-level. So STATEMENT_TIMEOUT_IN_SECONDS is set on MORTGAGE_DEMO_WH at
-- deploy time (see 01_objects.sql) and every statement here inherits it.
--
-- That bound cannot be tight: agents have a 120s budget (spec R9), so a 20s cap
-- would kill acts 4 and 5. It is therefore set to 150s, and act 2 makes a single
-- live attempt whose failure is caught and falls back. Worst case act 2 =
-- poll_seconds + 150s; the median is a few seconds because the rows are usually
-- already there.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_ENSURE_EXTRACTED(P_RUN_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Act 2: poll on-arrival rows, then one live bounded AI_EXTRACT with non-destructive fallback (spec R22).'
AS
$$
DECLARE
  v_poll_s   NUMBER;
  v_att_s    NUMBER;
  v_max_att  NUMBER;
  v_waited   NUMBER DEFAULT 0;
  v_rows     NUMBER DEFAULT 0;
  v_att      NUMBER DEFAULT 0;
  v_live_ok  BOOLEAN DEFAULT FALSE;
  v_live     VARIANT;
  v_found    NUMBER DEFAULT 0;
  v_dummy    STRING;
  v_result   VARIANT;
BEGIN
  SELECT MAX(IFF(CONFIG_KEY='extract_poll_seconds',    TRY_TO_NUMBER(CONFIG_VALUE), NULL)),
         MAX(IFF(CONFIG_KEY='extract_attempt_seconds', TRY_TO_NUMBER(CONFIG_VALUE), NULL)),
         MAX(IFF(CONFIG_KEY='extract_max_attempts',    TRY_TO_NUMBER(CONFIG_VALUE), NULL))
    INTO :v_poll_s, :v_att_s, :v_max_att
  FROM DEMO_CONFIG;

  -- 1. Wait briefly for the on-arrival task to land its rows.
  SELECT COUNT(*) INTO :v_rows FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;
  WHILE (:v_rows = 0 AND :v_waited < :v_poll_s) DO
    SELECT SYSTEM$WAIT(1) INTO :v_dummy;
    v_waited := :v_waited + 1;
    SELECT COUNT(*) INTO :v_rows FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;
  END WHILE;

  -- 2. Nothing arrived: extract inline, still bounded.
  IF (:v_rows = 0) THEN
    v_att := 0;
    WHILE (:v_att < :v_max_att AND :v_rows = 0) DO
      v_att := :v_att + 1;
      BEGIN
        CALL SP_EXTRACT_ARRIVED(:P_RUN_ID) INTO :v_result;
      EXCEPTION
        WHEN OTHER THEN NULL;   -- timed out at the warehouse bound; try again
      END;
      SELECT COUNT(*) INTO :v_rows FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;
    END WHILE;
  END IF;

  -- Still nothing: fail the act loudly. Returning zero documents would route a
  -- complete submission to INCOMPLETE and present that as a correct decision.
  IF (:v_rows = 0) THEN
    RETURN OBJECT_CONSTRUCT('error', 'EXTRACTION_UNAVAILABLE', 'run_id', :P_RUN_ID,
      'detail', 'No extraction rows after ' || :v_max_att || ' bounded attempts.',
      'attempts', :v_att);
  END IF;

  -- 3. One genuine live call on the payslip (spec R3: real inference on screen).
  v_att := 0;
  WHILE (:v_att < :v_max_att AND NOT :v_live_ok) DO
    v_att := :v_att + 1;
    BEGIN
      CALL SP_EXTRACT_ONE_LIVE(:P_RUN_ID) INTO :v_live;
      SELECT :v_live:extracted IS NOT NULL INTO :v_live_ok;
    EXCEPTION
      WHEN OTHER THEN NULL;   -- timed out or errored; the on-arrival row stands
    END;
  END WHILE;

  -- 4. Write ONLY on success. On failure record the attempt count and nothing
  --    else -- never NULL over a good row (spec R22).
  IF (:v_live_ok) THEN
    UPDATE DOCUMENT_EXTRACT
       SET EXTRACTED       = :v_live:extracted,
           EXTRACT_SOURCE  = 'LIVE',
           LIVE_LATENCY_MS = :v_live:live_latency_ms::NUMBER,
           EXTRACT_ATTEMPTS = :v_att,
           EXTRACTED_AT    = CURRENT_TIMESTAMP()
     WHERE RUN_ID = :P_RUN_ID AND DOC_TYPE = 'payslip';
  ELSE
    UPDATE DOCUMENT_EXTRACT SET EXTRACT_ATTEMPTS = :v_att
     WHERE RUN_ID = :P_RUN_ID AND DOC_TYPE = 'payslip';
  END IF;

  SELECT COUNT(*) INTO :v_found FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID;

  -- Fold act-2 results into the accreting application record.
  UPDATE APPLICATION_RECORD ar
  SET
    EXTRACTED_ANNUAL_INCOME = (
      SELECT FN_CLEAN_NUM(de.EXTRACTED:gross_annual_income::STRING)
      FROM DOCUMENT_EXTRACT de
      WHERE de.RUN_ID = :P_RUN_ID AND de.DOC_TYPE = 'payslip'),
    EXTRACTED_EMPLOYER = (
      SELECT FN_CLEAN_STR(de.EXTRACTED:employer_name::STRING)
      FROM DOCUMENT_EXTRACT de
      WHERE de.RUN_ID = :P_RUN_ID AND de.DOC_TYPE = 'payslip'),
    EXTRACTED_PURCHASE_PRICE = (
      SELECT FN_CLEAN_NUM(de.EXTRACTED:purchase_price::STRING)
      FROM DOCUMENT_EXTRACT de
      WHERE de.RUN_ID = :P_RUN_ID AND de.DOC_TYPE = 'contract_of_sale'),
    DOCUMENTS_PRESENT = :v_found,
    DOCUMENTS_REQUIRED = (
      SELECT ARRAY_SIZE(SPLIT(CONFIG_VALUE, ','))
      FROM DEMO_CONFIG WHERE CONFIG_KEY = 'required_document_types')
  WHERE ar.RUN_ID = :P_RUN_ID;

  v_result := (
    SELECT OBJECT_CONSTRUCT(
      'documents_found', :v_found,
      'live_call_ok',    :v_live_ok,
      'live_attempts',   :v_att,
      'documents',       ARRAY_AGG(OBJECT_CONSTRUCT(
                            'doc_type',   DOC_TYPE,
                            'path',       RELATIVE_PATH,
                            'extracted',  EXTRACTED,
                            'source',     EXTRACT_SOURCE,
                            'latency_ms', COALESCE(LIVE_LATENCY_MS, EXTRACT_LATENCY_MS)))
    )
    FROM DOCUMENT_EXTRACT WHERE RUN_ID = :P_RUN_ID
  );

  RETURN :v_result;
END;
$$;

-- Superseded by SP_ENSURE_EXTRACTED.
DROP PROCEDURE IF EXISTS SP_EXTRACT_DOCUMENTS(STRING);

-- =============================================================================
-- ACT 3 — cross-validation and scoring (spec R4)
--
-- Exactly two rules. Deliberately small: the demo's claim is that this work is
-- deterministic and inspectable, and fifteen rules would obscure that.
--
--   Rule 1  income variance = |declared - extracted| / declared, vs threshold
--   Rule 2  completeness    = every required document type present
--
-- SUBMISSION_SCORE starts at 100 and is docked by each failing rule, so the
-- number is trivially explainable on a projector.
-- =============================================================================
CREATE OR REPLACE VIEW V_SUBMISSION_SCORE AS
WITH cfg AS (
  SELECT
    MAX(CASE WHEN CONFIG_KEY = 'income_variance_threshold'
             THEN TRY_TO_DOUBLE(CONFIG_VALUE) END)              AS variance_threshold,
    MAX(CASE WHEN CONFIG_KEY = 'required_document_types'
             THEN ARRAY_SIZE(SPLIT(CONFIG_VALUE, ',')) END)      AS required_docs
  FROM DEMO_CONFIG
),
base AS (
  SELECT
    r.RUN_ID,
    r.FIXTURE_ID,
    f.DECLARED_ANNUAL_INCOME,
    f.DECLARED_PURCHASE_PRICE,
    -- Extracted values, already normalised for the 'None' trap.
    MAX(CASE WHEN de.DOC_TYPE = 'payslip'
             THEN FN_CLEAN_NUM(de.EXTRACTED:gross_annual_income::STRING) END) AS extracted_income,
    MAX(CASE WHEN de.DOC_TYPE = 'payslip'
             THEN FN_CLEAN_STR(de.EXTRACTED:employer_name::STRING) END)       AS extracted_employer,
    MAX(CASE WHEN de.DOC_TYPE = 'contract_of_sale'
             THEN FN_CLEAN_NUM(de.EXTRACTED:purchase_price::STRING) END)      AS extracted_price,
    MAX(CASE WHEN de.DOC_TYPE = 'bank_statement'
             THEN FN_CLEAN_NUM(de.EXTRACTED:closing_balance::STRING) END)     AS extracted_balance,
    -- Presence is counted from rows, i.e. from documents that were actually on
    -- the stage. This is what separates INCOMPLETE from EXTRACTION_FAILED.
    COUNT(DISTINCT de.DOC_TYPE)                                              AS docs_present
  FROM RUN r
  JOIN FIXTURE f            ON f.FIXTURE_ID = r.FIXTURE_ID
  LEFT JOIN DOCUMENT_EXTRACT de ON de.RUN_ID = r.RUN_ID
  GROUP BY r.RUN_ID, r.FIXTURE_ID, f.DECLARED_ANNUAL_INCOME, f.DECLARED_PURCHASE_PRICE
),
scored AS (
  SELECT
    b.*,
    c.variance_threshold,
    c.required_docs,
    -- Rule 2: completeness by document presence.
    (b.docs_present >= c.required_docs)                          AS completeness_ok,
    -- Rule 1: income variance. NULL when income could not be extracted.
    CASE
      WHEN b.extracted_income IS NULL OR b.DECLARED_ANNUAL_INCOME IS NULL
        OR b.DECLARED_ANNUAL_INCOME = 0 THEN NULL
      ELSE ABS(b.DECLARED_ANNUAL_INCOME - b.extracted_income)
           / b.DECLARED_ANNUAL_INCOME
    END                                                          AS income_variance_pct,
    -- Are the fields we require actually present on documents that WERE supplied?
    (b.extracted_income IS NOT NULL AND b.extracted_employer IS NOT NULL) AS payslip_fields_ok,
    (b.docs_present < c.required_docs OR b.extracted_price IS NOT NULL)   AS contract_fields_ok
  FROM base b CROSS JOIN cfg c
)
SELECT
  RUN_ID,
  FIXTURE_ID,
  DECLARED_ANNUAL_INCOME,
  extracted_income                AS EXTRACTED_ANNUAL_INCOME,
  extracted_employer              AS EXTRACTED_EMPLOYER,
  DECLARED_PURCHASE_PRICE,
  extracted_price                 AS EXTRACTED_PURCHASE_PRICE,
  extracted_balance               AS EXTRACTED_CLOSING_BALANCE,
  docs_present                    AS DOCUMENTS_PRESENT,
  required_docs                   AS DOCUMENTS_REQUIRED,
  completeness_ok                 AS COMPLETENESS_OK,
  income_variance_pct             AS INCOME_VARIANCE_PCT,
  variance_threshold              AS VARIANCE_THRESHOLD,
  (income_variance_pct IS NOT NULL AND income_variance_pct > variance_threshold)
                                  AS VARIANCE_EXCEEDED,
  payslip_fields_ok               AS PAYSLIP_FIELDS_OK,
  contract_fields_ok              AS CONTRACT_FIELDS_OK,
  -- Score: 100 less 40 for incompleteness, less 38 for variance breach.
  GREATEST(0,
    100
    - IFF(completeness_ok, 0, 40)
    - IFF(income_variance_pct IS NOT NULL AND income_variance_pct > variance_threshold, 38, 0)
    - IFF(payslip_fields_ok, 0, 25)
  )                               AS SUBMISSION_SCORE,
  -- ---------------------------------------------------------------------------
  -- The router (spec R7). A CASE statement, and it should stay one.
  --
  -- Order is load-bearing: INCOMPLETE is tested FIRST, on document presence.
  -- If EXTRACTION_FAILED were tested first, a fixture missing a document would
  -- also have null fields and would route to EXTRACTION_FAILED, making the
  -- INCOMPLETE branch unreachable and collapsing two branches into one.
  -- ---------------------------------------------------------------------------
  CASE
    WHEN NOT completeness_ok                                     THEN 'INCOMPLETE'
    WHEN NOT payslip_fields_ok OR NOT contract_fields_ok         THEN 'EXTRACTION_FAILED'
    WHEN income_variance_pct > variance_threshold                THEN 'FLAGGED'
    ELSE 'CLEAN'
  END                             AS ROUTE_OUTCOME
FROM scored;

-- =============================================================================
-- Act 3 procedure: persist the score and route, then fold into the record.
-- =============================================================================
CREATE OR REPLACE PROCEDURE SP_SCORE_AND_ROUTE(P_RUN_ID STRING)
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Act 3: apply the two scoring rules and set ROUTE_OUTCOME. No agent involved.'
AS
$$
DECLARE
  v_out  VARIANT;
  v_rows NUMBER DEFAULT 0;
BEGIN
  UPDATE APPLICATION_RECORD ar
  SET
    INCOME_VARIANCE_PCT = s.INCOME_VARIANCE_PCT,
    COMPLETENESS_OK     = s.COMPLETENESS_OK,
    SUBMISSION_SCORE    = s.SUBMISSION_SCORE,
    ROUTE_OUTCOME       = s.ROUTE_OUTCOME
  FROM V_SUBMISSION_SCORE s
  WHERE ar.RUN_ID = :P_RUN_ID AND s.RUN_ID = ar.RUN_ID;

  -- An act that MUST mutate the run's row has to prove it did. Previously this
  -- returned SUCCESS after updating zero rows, so a run whose APPLICATION_RECORD
  -- had been deleted sailed through act 3 and only detonated at act 4 with an
  -- unrelated-looking NOT NULL violation. Fail here, where the cause is legible.
  v_rows := SQLROWCOUNT;
  IF (:v_rows = 0) THEN
    RETURN OBJECT_CONSTRUCT('error', 'NO_APPLICATION_RECORD', 'run_id', :P_RUN_ID,
      'detail', 'Act 3 matched zero rows in APPLICATION_RECORD; run state is missing.');
  END IF;

  UPDATE RUN SET ROUTE_OUTCOME = (
    SELECT ROUTE_OUTCOME FROM V_SUBMISSION_SCORE WHERE RUN_ID = :P_RUN_ID
  )
  WHERE RUN_ID = :P_RUN_ID;

  v_out := (
    SELECT OBJECT_CONSTRUCT(
      'declared_income',      DECLARED_ANNUAL_INCOME,
      'extracted_income',     EXTRACTED_ANNUAL_INCOME,
      'income_variance_pct',  INCOME_VARIANCE_PCT,
      'variance_threshold',   VARIANCE_THRESHOLD,
      'variance_exceeded',    VARIANCE_EXCEEDED,
      'documents_present',    DOCUMENTS_PRESENT,
      'documents_required',   DOCUMENTS_REQUIRED,
      'completeness_ok',      COMPLETENESS_OK,
      'payslip_fields_ok',    PAYSLIP_FIELDS_OK,
      'submission_score',     SUBMISSION_SCORE,
      'route_outcome',        ROUTE_OUTCOME
    )
    FROM V_SUBMISSION_SCORE WHERE RUN_ID = :P_RUN_ID
  );

  RETURN v_out;
END;
$$;

SELECT 'acts 2-3 created' AS status;
