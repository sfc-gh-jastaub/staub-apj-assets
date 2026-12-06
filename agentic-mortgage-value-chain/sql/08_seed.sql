-- =============================================================================
-- Seed genuine run history (task 11) and the evidence 99_verify.sql asserts on.
--
-- Six runs, chosen to cover all four router branches plus the gate path:
--   f01 AUTONOMOUS  -> CLEAN
--   f02 AUTONOMOUS  -> CLEAN              (A3 needs two CLEAN runs to compare)
--   f04 GATED       -> FLAGGED, parks at act 4  (A8, A9)
--   f05 AUTONOMOUS  -> FLAGGED
--   f07 AUTONOMOUS  -> INCOMPLETE         (terminal, skips agents)
--   f08 AUTONOMOUS  -> EXTRACTION_FAILED  (terminal, skips agents)
--
-- Safe to start all six at once: SP_PROCESS_SUBMISSIONS walks them in a
-- sequential FOR loop and both tasks are NO_OVERLAP, so no two AI_EXTRACT calls
-- are ever in flight together. That matters -- overlapping runs are what produced
-- the 589s inference tail that I originally misdiagnosed as a task penalty.
-- =============================================================================
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE MORTGAGE_DEMO_WH;
USE SCHEMA MORTGAGE_DEMO.CORE;

-- Clean history so the seeded set is exactly what A15 counts.
CALL SP_RESET_RUNS(TRUE);

-- Pre-warm: one throwaway AI_EXTRACT so the first seeded run does not absorb any
-- first-call overhead in its measured act 2. Result is discarded.
SELECT AI_EXTRACT(
         file => TO_FILE('@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY', 'f01/payslip.pdf'),
         responseFormat => {'employer_name': 'The employing company name'}
       ):response AS prewarm_discarded;

CALL SP_START_RUN('f01', 'AUTONOMOUS');
CALL SP_START_RUN('f02', 'AUTONOMOUS');
CALL SP_START_RUN('f04', 'GATED');
CALL SP_START_RUN('f05', 'AUTONOMOUS');
CALL SP_START_RUN('f07', 'AUTONOMOUS');
CALL SP_START_RUN('f08', 'AUTONOMOUS');

SELECT RUN_ID, FIXTURE_ID, MODE, STATUS FROM RUN ORDER BY STARTED_AT;
