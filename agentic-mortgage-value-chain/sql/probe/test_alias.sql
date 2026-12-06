USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

-- Can a table alias disambiguate a parameter that shares the column's name?
-- The agent calls this UDF with a NAMED argument taken from the tool input_schema
-- property, so the parameter name is not free to change: it must stay
-- route_outcome. That collides with REMEDIATION_ACTION.ROUTE_OUTCOME.
CREATE OR REPLACE FUNCTION LOOKUP_TEST_ALIAS(route_outcome STRING)
RETURNS STRING
LANGUAGE SQL
AS
$$
  SELECT COALESCE(
    NULLIF(LISTAGG(ra.ACTION_CODE, ', ') WITHIN GROUP (ORDER BY ra.ACTION_CODE), ''),
    'none for ' || route_outcome
  )
  FROM REMEDIATION_ACTION ra
  WHERE ra.ROUTE_OUTCOME = route_outcome
$$;

SELECT 'FLAGGED'    AS input, LOOKUP_TEST_ALIAS('FLAGGED')    AS out
UNION ALL SELECT 'INCOMPLETE', LOOKUP_TEST_ALIAS('INCOMPLETE')
UNION ALL SELECT 'BOGUS',      LOOKUP_TEST_ALIAS('BOGUS');
