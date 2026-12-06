-- =============================================================================
-- 01_objects.sql — Provision: database, schema, warehouse, stage, stream
-- WI-2 Agentic Mortgage Workflow · spec R1, C1, C2, C7
--
-- Target account: staub_uswest_primary_pat (WAB74656, ACCOUNTADMIN)
-- Run with:  snow sql -c staub_uswest_primary_pat -f sql/01_objects.sql
--
-- Idempotent: every statement is CREATE OR REPLACE / IF NOT EXISTS (C7).
-- =============================================================================

CREATE DATABASE IF NOT EXISTS MORTGAGE_DEMO
  COMMENT = 'WI-2 agentic mortgage workflow mechanics demo. Synthetic data only.';

CREATE SCHEMA IF NOT EXISTS MORTGAGE_DEMO.CORE
  COMMENT = 'Single schema for the whole demo (spec C2).';

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

-- -----------------------------------------------------------------------------
-- Warehouse. XS is sufficient: the AISQL calls and the agents do the work,
-- not the warehouse. The triggered task is serverless and does NOT use this.
-- -----------------------------------------------------------------------------
CREATE WAREHOUSE IF NOT EXISTS MORTGAGE_DEMO_WH
  WAREHOUSE_SIZE = 'XSMALL'
  AUTO_SUSPEND = 60
  AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE
  COMMENT = 'Interactive + console queries for the mortgage demo.';

USE WAREHOUSE MORTGAGE_DEMO_WH;

-- The only enforceable bound on a runaway AI_EXTRACT call (spec R22).
--
-- AI_EXTRACT has no timeout argument and no retry control, and its latency is
-- per-call stochastic with a long tail (measured: 1,126ms to 77,469ms on a
-- byte-identical file; one production call reached 917s). A stored procedure
-- cannot ALTER SESSION, so the timeout cannot be set per attempt inside the
-- pipeline -- it has to live on the warehouse.
--
-- 600s as a BACKSTOP, not as the act-2 bound. An earlier attempt at 150s killed
-- agent acts: DATA_AGENT_RUN has the same heavy-tailed latency as AI_EXTRACT, and
-- when the statement was killed the task execution died, orphaning act 5 at
-- RUNNING and stranding every later run in the batch. A warehouse-wide timeout
-- cannot serve as a per-call bound because agents and extraction need different
-- ceilings. Act 2 is kept fast by extracting on arrival instead.
ALTER WAREHOUSE MORTGAGE_DEMO_WH SET STATEMENT_TIMEOUT_IN_SECONDS = 600;

-- -----------------------------------------------------------------------------
-- Landing stage (spec R1, R14).
--
-- Two non-obvious requirements:
--   1. ENCRYPTION = SNOWFLAKE_SSE — AI_PARSE_DOCUMENT cannot read from a stage
--      using the default client-side encryption. Omitting this fails later, at
--      extraction time, with an error that does not point back here.
--   2. DIRECTORY (ENABLE, AUTO_REFRESH) — the directory table is what the
--      stream watches. Without it there is nothing to stream from.
--
-- Documents are written per run to @BROKER_DROP/runs/<run_id>/ so that
-- re-dropping never collides and REMOVE on revert is safely scoped.
-- -----------------------------------------------------------------------------
CREATE STAGE IF NOT EXISTS BROKER_DROP
  DIRECTORY = (ENABLE = TRUE, AUTO_REFRESH = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')
  COMMENT = 'Broker submission drop zone. Run-scoped prefixes under runs/<run_id>/.';

-- -----------------------------------------------------------------------------
-- Fixture library — the master copy of every fixture's documents.
--
-- Deliberately a SEPARATE stage from BROKER_DROP. Two reasons:
--   1. A stored procedure cannot PUT from the local filesystem, so start_run()
--      must copy documents server-side with COPY FILES. That needs a source
--      stage that already holds them.
--   2. Keeping the library off BROKER_DROP means the submission stream only ever
--      sees real submissions. Uploading or re-uploading the library can never
--      accidentally trigger a run.
--
-- Populated once by gen/upload_library.sh.
-- -----------------------------------------------------------------------------
CREATE STAGE IF NOT EXISTS FIXTURE_LIBRARY
  DIRECTORY = (ENABLE = TRUE, AUTO_REFRESH = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')
  COMMENT = 'Master fixture documents, copied per run into BROKER_DROP. Not watched by any stream.';

-- -----------------------------------------------------------------------------
-- Stream over the stage directory table. This is the event source: a file
-- landing here is what wakes the triggered task (spec R1).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE STREAM BROKER_SUBMISSION_STREAM
  ON STAGE BROKER_DROP
  COMMENT = 'Fires the submission task on document arrival (spec R1).';

-- -----------------------------------------------------------------------------
-- A SECOND, INDEPENDENT stream over the same stage. Streams each carry their own
-- offset, so both consumers see every arrival -- one task cannot starve the
-- other. This one drives extraction the moment files land, which is what makes
-- act 2 bounded (spec R22): by the time the orchestrator reaches act 2 the rows
-- usually already exist, so act 2 takes one live draw from the AI_EXTRACT
-- latency distribution instead of three.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE STREAM BROKER_EXTRACT_STREAM
  ON STAGE BROKER_DROP
  COMMENT = 'Fires extraction on document arrival, ahead of the acts (spec R22).';

-- -----------------------------------------------------------------------------
-- Verification
-- -----------------------------------------------------------------------------
SHOW STAGES LIKE 'BROKER_DROP' IN SCHEMA MORTGAGE_DEMO.CORE;
SHOW STREAMS LIKE 'BROKER_SUBMISSION_STREAM' IN SCHEMA MORTGAGE_DEMO.CORE;
SELECT 'MORTGAGE_DEMO.CORE provisioned' AS status;
