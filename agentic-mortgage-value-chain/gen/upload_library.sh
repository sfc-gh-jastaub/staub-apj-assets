#!/usr/bin/env bash
# =============================================================================
# upload_library.sh — push the generated fixture PDFs to @FIXTURE_LIBRARY.
#
# Run once after gen/generate.py, and again whenever the fixtures are regenerated.
#
#   ./gen/upload_library.sh
#
# start_run() then copies from this library into a run-scoped prefix on
# BROKER_DROP with COPY FILES, entirely server-side. A stored procedure cannot PUT
# from the local filesystem, which is why the library has to exist at all.
#
# All PUTs are emitted into ONE SQL file and executed in a single `snow sql` call.
# Invoking the CLI per file costs several seconds of connection setup each and
# turned a 20-second job into a two-minute one.
# =============================================================================
set -euo pipefail

CONN="${SNOW_CONN:-staub_uswest_primary_pat}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURES="$ROOT/fixtures"
SQL="$ROOT/.upload_library.generated.sql"

if [ ! -d "$FIXTURES" ]; then
  echo "No fixtures directory at $FIXTURES — run: .venv/bin/python gen/generate.py" >&2
  exit 1
fi

{
  echo "USE DATABASE MORTGAGE_DEMO;"
  echo "USE SCHEMA CORE;"
  for dir in "$FIXTURES"/f*/; do
    fid="$(basename "$dir")"
    for pdf in "$dir"*.pdf; do
      [ -e "$pdf" ] || continue
      echo "PUT file://$pdf @MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY/$fid/ OVERWRITE=TRUE AUTO_COMPRESS=FALSE;"
    done
  done
  echo "ALTER STAGE MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY REFRESH;"
} > "$SQL"

n=$(grep -c '^PUT ' "$SQL")
echo "Uploading $n fixture documents to @FIXTURE_LIBRARY (connection: $CONN)"

snow sql -c "$CONN" -f "$SQL" > /dev/null
rm -f "$SQL"

snow sql -c "$CONN" --format csv -q \
  "SELECT SPLIT_PART(RELATIVE_PATH,'/',1) AS fixture, COUNT(*) AS docs
   FROM DIRECTORY(@MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY)
   GROUP BY 1 ORDER BY 1;"
