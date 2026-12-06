USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- Clear leftovers from manual testing (T04 etc), then start one autonomous run.
CALL SP_RESET_RUNS();
CALL SP_START_RUN('f01', 'AUTONOMOUS');
