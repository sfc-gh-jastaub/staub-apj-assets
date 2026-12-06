-- Persist one probe response to a real table so the structure can be inspected
-- repeatedly without re-invoking (and re-paying for) the agent.
--
-- NOTE: the anonymous block is wrapped in EXECUTE IMMEDIATE $$...$$ because the
-- snow CLI splits input on semicolons and would otherwise truncate the block at
-- the first internal `;`. Same pattern applies to every procedure in this build.
USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

CREATE OR REPLACE TABLE PROBE_RAW (captured_at TIMESTAMP_NTZ, latency_ms NUMBER, resp VARIANT);

EXECUTE IMMEDIATE $$
DECLARE
  t0 TIMESTAMP_NTZ;
  r  STRING;
BEGIN
  t0 := CURRENT_TIMESTAMP();
  r := SNOWFLAKE.CORTEX.DATA_AGENT_RUN(
         'MORTGAGE_DEMO.CORE.PROBE_AGENT!LIVE',
         '{"messages":[{"role":"user","content":[{"type":"text","text":"What is the declared income for applicant Sharma?"}]}]}',
         TRUE
       );
  INSERT INTO PROBE_RAW (captured_at, latency_ms, resp)
    SELECT :t0, DATEDIFF('millisecond', :t0, CURRENT_TIMESTAMP()), TRY_PARSE_JSON(:r);
  RETURN 'captured';
END;
$$;

SELECT captured_at, latency_ms, resp:status::STRING AS status FROM PROBE_RAW;
