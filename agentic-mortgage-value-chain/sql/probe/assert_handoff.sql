USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

-- A5 in miniature: prove act 5 consumed act 4's exact verdict and clauses.
WITH act4 AS (
  SELECT FN_AGENT_JSON(MAX(f.value:text::STRING)) AS v
  FROM AGENT_AUDIT a, LATERAL FLATTEN(input => a.RAW_RESPONSE:content) f
  WHERE a.RUN_ID = 'T04' AND a.ACT_NO = 4 AND f.value:type::STRING = 'text'
),
act5_in AS (
  SELECT INPUT_PAYLOAD:upstream_verdict AS v
  FROM RUN_STATE WHERE RUN_ID = 'T04' AND ACT_NO = 5
),
act5_out AS (
  SELECT FN_AGENT_JSON(MAX(f.value:text::STRING)) AS v
  FROM AGENT_AUDIT a, LATERAL FLATTEN(input => a.RAW_RESPONSE:content) f
  WHERE a.RUN_ID = 'T04' AND a.ACT_NO = 5 AND f.value:type::STRING = 'text'
)
SELECT
  act4.v:verdict::STRING                       AS act4_verdict,
  act5_in.v:verdict::STRING                    AS act5_input_verdict,
  act5_out.v:acknowledged_verdict::STRING      AS act5_echoed_verdict,
  ARRAY_SIZE(act4.v:clauses)                   AS act4_clauses,
  ARRAY_SIZE(act5_out.v:acknowledged_clauses)  AS act5_echoed_clauses,
  -- The assertions themselves
  (act4.v:verdict::STRING = act5_in.v:verdict::STRING)          AS PASS_input_matches_act4,
  (act4.v:verdict::STRING = act5_out.v:acknowledged_verdict::STRING) AS PASS_echo_matches_act4,
  (TO_JSON(act4.v:clauses) = TO_JSON(act5_in.v:clauses))        AS PASS_clauses_passed_through,
  (ARRAY_SIZE(act4.v:clauses) = ARRAY_SIZE(act5_out.v:acknowledged_clauses)) AS PASS_clause_count_echoed,
  ARRAY_SIZE(act5_out.v:actions)               AS act5_action_count,
  act5_out.v:escalate::BOOLEAN                 AS act5_escalate
FROM act4, act5_in, act5_out;
