-- Probe query: run the probe agent and dump the raw response for inspection.
-- Kept as a file because `!LIVE` triggers zsh history expansion on the CLI.
USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

SET t0 = CURRENT_TIMESTAMP();

CREATE OR REPLACE TEMPORARY TABLE PROBE_RESULT AS
SELECT
  TRY_PARSE_JSON(
    SNOWFLAKE.CORTEX.DATA_AGENT_RUN(
      'MORTGAGE_DEMO.CORE.PROBE_AGENT!LIVE',
      '{"messages":[{"role":"user","content":[{"type":"text","text":"What is the declared income for applicant Sharma?"}]}]}',
      TRUE
    )
  ) AS resp;

-- P1: is the content array ordered, and what types appear in what order?
SELECT
  idx                          AS content_index,
  item:type::STRING            AS item_type,
  COALESCE(
    item:tool_use:name::STRING,
    item:tool_result:name::STRING
  )                            AS tool_name,
  COALESCE(
    item:tool_use:tool_use_id::STRING,
    item:tool_result:tool_use_id::STRING
  )                            AS tool_use_id,
  item:tool_result:status::STRING AS tool_status
FROM PROBE_RESULT,
     LATERAL FLATTEN(input => resp:content) f(seq, key, path, idx, item, this)
ORDER BY idx;

-- P2: where do tokens live?
SELECT
  resp:metadata:run_id::STRING AS run_id,
  resp:metadata:thread_id      AS thread_id,
  tc.value:model_name::STRING  AS model_name,
  tc.value:input_tokens:total  AS tokens_in,
  tc.value:output_tokens:total AS tokens_out,
  tc.value:context_window      AS context_window
FROM PROBE_RESULT,
     LATERAL FLATTEN(input => resp:metadata:usage:tokens_consumed) tc;

-- Full response, for the record.
SELECT resp AS full_response FROM PROBE_RESULT;
