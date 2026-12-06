#!/usr/bin/env bash
# =============================================================================
# clean_stage.sh — sweep stale run files off @BROKER_DROP.
#
#   ./gen/clean_stage.sh            # remove everything under runs/
#   ./gen/clean_stage.sh R2026..._f01   # remove one run's prefix
#
# Why this exists as a shell script rather than part of SP_REVERT_RUN:
# REMOVE cannot execute inside a stored procedure — confirmed for a direct
# statement, EXECUTE IMMEDIATE, and a Snowpark Python proc. All three fail with
# "Unsupported statement type 'REMOVE_FILES'". So revert deletes rows only and
# leaves the files, which is safe because every run writes to its own
# runs/<run_id>/ prefix and nothing reads a prefix once its RUN row is gone.
#
# This is housekeeping, not correctness. Nothing breaks if you never run it.
# =============================================================================
set -euo pipefail

CONN="${SNOW_CONN:-staub_uswest_primary_pat}"
TARGET="${1:-}"

if [ -n "$TARGET" ]; then
  PREFIX="runs/${TARGET}/"
else
  PREFIX="runs/"
fi

echo "Removing @MORTGAGE_DEMO.CORE.BROKER_DROP/$PREFIX (connection: $CONN)"

snow sql -c "$CONN" -q "
USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;
REMOVE @MORTGAGE_DEMO.CORE.BROKER_DROP/$PREFIX;
ALTER STAGE MORTGAGE_DEMO.CORE.BROKER_DROP REFRESH;
SELECT COUNT(*) AS files_remaining_under_runs
  FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP)
  WHERE RELATIVE_PATH LIKE 'runs/%';
"
