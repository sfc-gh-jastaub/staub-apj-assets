USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- Test the R6 handoff: act 5 receives act 4's verdict JSON verbatim.
EXECUTE IMMEDIATE $$
DECLARE
  v_verdict VARIANT;
  v_prompt  STRING;
  v_res     VARIANT;
BEGIN
  -- Pull act 4's structured output straight out of the audit trail.
  SELECT FN_AGENT_JSON(MAX(f.value:text::STRING))
  INTO :v_verdict
  FROM AGENT_AUDIT a, LATERAL FLATTEN(input => a.RAW_RESPONSE:content) f
  WHERE a.RUN_ID = 'T04' AND a.ACT_NO = 4 AND f.value:type::STRING = 'text';

  v_prompt := 'An upstream policy assessor agent has returned the following verdict for this submission. '
           || 'Decide what happens next.' || CHAR(10) || CHAR(10)
           || 'Route outcome from validation: FLAGGED' || CHAR(10)
           || 'Applicant: Ravi & Anjali Patel' || CHAR(10)
           || 'Declared income: 148000   Evidenced income: 120620   Variance: 18.5 percent' || CHAR(10) || CHAR(10)
           || 'UPSTREAM VERDICT JSON:' || CHAR(10)
           || TO_JSON(:v_verdict);

  CALL SP_CALL_AGENT('T04', 5, 'PROGRESSION_AGENT', 'LIVE', :v_prompt) INTO :v_res;

  -- Record act 5's input payload so the handoff is provable by query (A5).
  MERGE INTO RUN_STATE t
  USING (SELECT 'T04' AS RUN_ID, 5 AS ACT_NO) s
    ON t.RUN_ID = s.RUN_ID AND t.ACT_NO = s.ACT_NO
  WHEN MATCHED THEN UPDATE SET
    INPUT_PAYLOAD = OBJECT_CONSTRUCT('upstream_verdict', :v_verdict),
    STATUS = 'DONE', FINISHED_AT = CURRENT_TIMESTAMP()
  WHEN NOT MATCHED THEN INSERT
    (RUN_ID, ACT_NO, ACT_KIND, STATUS, STARTED_AT, FINISHED_AT, INPUT_PAYLOAD)
  VALUES ('T04', 5, 'AGENT', 'DONE', CURRENT_TIMESTAMP(), CURRENT_TIMESTAMP(),
          OBJECT_CONSTRUCT('upstream_verdict', :v_verdict));

  RETURN OBJECT_CONSTRUCT(
    'act4_verdict', :v_verdict:verdict::STRING,
    'act4_clause_count', ARRAY_SIZE(:v_verdict:clauses),
    'act5_is_error', :v_res:__is_error,
    'act5_latency_ms', :v_res:__latency_ms,
    'act5_text', :v_res:text
  );
END;
$$;
