-- =============================================================================
-- probe_agent.sql — Provision probe (spec: R9 finalisation gate)
--
-- NOT part of the numbered production sequence. This exists only to answer
-- three questions before the real schema is written:
--
--   P1. Does DATA_AGENT_RUN's response expose tool calls IN ORDER?
--       -> decides the shape of AGENT_AUDIT.tool_calls (spec R9)
--   P2. Where do token counts live in the response?
--       -> decides tokens_in / tokens_out extraction
--   P3. How does a failed agent call surface inside a stored procedure?
--       -> decides what R19's exception handler must catch
--
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/probe/probe_agent.sql
-- The agent and UDF created here are dropped in 05_agents.sql.
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- -----------------------------------------------------------------------------
-- A trivial UDF to attach as a custom tool. We need the agent to ACTUALLY
-- call a tool, otherwise the probe tells us nothing about tool_use ordering.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION PROBE_LOOKUP_INCOME(applicant STRING)
RETURNS STRING
LANGUAGE SQL
AS
$$
  'Applicant ' || applicant || ' has declared annual income of 148000 AUD.'
$$;

-- -----------------------------------------------------------------------------
-- Probe agent: one custom tool, tight budget, forced tool use.
-- tool_choice type=required makes the tool call deterministic for the probe.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE AGENT PROBE_AGENT
  COMMENT = 'Throwaway probe agent for the R9 gate. Dropped in 05_agents.sql.'
  PROFILE = '{"display_name": "Probe Agent"}'
  FROM SPECIFICATION
$$
models:
  orchestration: auto

orchestration:
  budget:
    seconds: 60
    tokens: 8000

instructions:
  response: "Answer in one short sentence. Always use the income lookup tool before answering."
  orchestration: "You must call lookup_income to obtain the applicant's income. Never guess it."

tools:
  - tool_spec:
      type: "generic"
      name: "lookup_income"
      description: "Returns the declared annual income for a named mortgage applicant. Use this whenever asked about an applicant's income."
      input_schema:
        type: "object"
        properties:
          applicant:
            type: "string"
            description: "The applicant surname, e.g. Sharma"
        required:
          - applicant

tool_resources:
  lookup_income:
    type: "function"
    identifier: "MORTGAGE_DEMO.CORE.PROBE_LOOKUP_INCOME"
    execution_environment:
      type: "warehouse"
      warehouse: "MORTGAGE_DEMO_WH"
      query_timeout: 30
$$;

SHOW AGENTS LIKE 'PROBE_AGENT' IN SCHEMA MORTGAGE_DEMO.CORE;
