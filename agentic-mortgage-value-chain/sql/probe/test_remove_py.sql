USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
USE WAREHOUSE MORTGAGE_DEMO_WH;

-- SQL procedures cannot execute REMOVE at all ("Unsupported statement type
-- 'REMOVE_FILES'"), even through EXECUTE IMMEDIATE. Can a Snowpark Python
-- procedure do it? If yes, revert stays a single server-side call as the spec
-- requires; if no, file deletion has to move to the caller.
CREATE OR REPLACE PROCEDURE SP_TEST_REMOVE_PY(P_PATH STRING)
RETURNS STRING
LANGUAGE PYTHON
RUNTIME_VERSION = '3.11'
PACKAGES = ('snowflake-snowpark-python')
HANDLER = 'run'
AS
$$
def run(session, p_path):
    try:
        rows = session.sql(f"REMOVE @MORTGAGE_DEMO.CORE.BROKER_DROP/{p_path}").collect()
        return f"PY REMOVE: OK — {len(rows)} file(s) removed"
    except Exception as e:
        return f"PY REMOVE: FAILED — {e}"
$$;

CALL SP_TEST_REMOVE_PY('nonexistent_probe/');
