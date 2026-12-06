# Agentic mortgage value chain (BankRed)

A home-loan application that **walks itself through assessment** on Snowflake. A broker uploads three PDFs (payslip, bank statement, contract of sale). The upload is the trigger: no button, no batch window, no scheduler. About 90 seconds later the application comes out the other side as a governed record that a human can audit and a downstream system can consume.

Six acts, of which **only two are agents**. That ratio is the point:

| # | Act | Kind | What happens |
|---|---|---|---|
| 1 | Submission | trigger | Three PDFs land on a stage. A stream on the directory table fires a triggered task |
| 2 | Extraction | AISQL | `AI_EXTRACT` reads the documents into typed fields: income, employer, purchase price |
| 3 | Validation | **SQL** | Two rules and a four-way router (`CLEAN`, `FLAGGED`, `INCOMPLETE`, `EXTRACTION_FAILED`). **No model involved** |
| 4 | Serviceability | **agent** | A Cortex Agent applies credit policy through Cortex Search and cites only the clauses it retrieved |
| 5 | Progression | **agent** | A second Cortex Agent consumes act 4's verdict and decides what happens next |
| 6 | Write back | SQL | Closes the governed record |

Runs are **autonomous** (straight through) or **gated** (parks at acts 4 and 5 for a human approval that is a durable table write, not a browser action). A Next.js console shows the acts advancing live, each agent's prompt, tool calls, tokens and latency, and the gate screen a reviewer needs to genuinely disagree.

BankRed is fictional. The applicants, documents, employers and policy clauses are all generated; no customer data is involved. The full scenario and talking points are in [`docs/demo-scenario.md`](docs/demo-scenario.md).

**No account? [Try it in your browser](https://sfc-gh-jastaub.github.io/staub-apj-assets/agentic-mortgage-value-chain/try/)**: the console as a static site, replaying runs recorded on Snowflake. The [guide](https://sfc-gh-jastaub.github.io/staub-apj-assets/agentic-mortgage-value-chain/) walks through it.

## What's in this folder

| Path | What it is |
|---|---|
| `sql/01_objects.sql` … `sql/09_console.sql` | The backend, run in order: database, stages and streams, fixture pool, run lifecycle, extraction and routing, policy corpus + Cortex Search + both agents, orchestration tasks, start/revert/reset procedures, seed runs, console views |
| `sql/99_verify.sql` | The acceptance criteria as executable assertions, written to `VERIFY_RESULT` |
| `sql/probe/` | Diagnostic and probe scripts used while building. Not needed to run the demo |
| `fixtures/` | The eight synthetic applications (`f01`–`f08`) as PDFs, covering all four router outcomes |
| `gen/` | `generate.py` regenerates the fixtures and `sql/02_fixtures.sql`; `upload_library.sh` pushes the PDFs to the fixture stage; `clean_stage.sh` sweeps old run files |
| `app/` | The Next.js presenter console (port 3100), plus the static-sample tooling in `app/scripts/` |
| `docs/` | Demo scenario and flow diagram, plus the build briefs on AISQL latency and the console |
| `index.html`, `images/`, `try/` | The browser guide and the static sample published on GitHub Pages (built, do not hand-edit) |

## Before you start

- **ACCOUNTADMIN** (setup creates a database, a warehouse, stream-triggered tasks, a Cortex Search service and two agents)
- **Cortex** `AI_EXTRACT`, Cortex Search and Cortex Agents in your account. The agents use `orchestration: auto`; if models are not available in your region, enable cross-region inference:
  `ALTER ACCOUNT SET CORTEX_ENABLED_CROSS_REGION = 'ANY_REGION';`
- **Snowflake CLI** (`snow`) with a connection to the account. The shell scripts default to the author's connection name, so set `SNOW_CONN` to yours
- **Node.js 20.9+** for the console
- A **programmatic access token (PAT)** for the console, saved to a file
- Python 3 with `reportlab`, **only** if you want to regenerate the fixtures (the generated PDFs and SQL are already here)

## Quick start

### 1. Build the backend

From this folder, with your connection name:

```bash
export SNOW_CONN=<your connection>

snow sql -c $SNOW_CONN --enable-templating NONE -f sql/01_objects.sql
snow sql -c $SNOW_CONN --enable-templating NONE -f sql/02_fixtures.sql
./gen/upload_library.sh      # PUTs the fixture PDFs to @FIXTURE_LIBRARY

for f in 03_schema 04_extract 05_agents 06_orchestration 07_lifecycle 09_console; do
  snow sql -c $SNOW_CONN --enable-templating NONE -f sql/$f.sql
done
```

`--enable-templating NONE` stops the CLI treating characters such as the `&` in `02_fixtures.sql` as template syntax. To change one layer later, re-run from `03_schema.sql` onward rather than `03_schema.sql` alone: it recreates the run tables, which invalidates the streams `06_orchestration.sql` builds on them.

### 2. Run the console

```bash
cd app
npm install
SNOWFLAKE_ACCOUNT=<org-account> \
SNOWFLAKE_USER=<user> \
SNOWFLAKE_TOKEN_FILE=<path to your PAT file> \
npm run dev
```

Open http://localhost:3100. The console is the only thing that talks to Snowflake, and it does so from its own API routes; no credential reaches the browser. All connection settings live in `app/src/lib/snowflake.ts`, whose defaults point at the author's account, so always set the three variables above. `SNOWFLAKE_ROLE` (default `ACCOUNTADMIN`), `SNOWFLAKE_WAREHOUSE`, `SNOWFLAKE_DATABASE` and `SNOWFLAKE_SCHEMA` can be overridden the same way.

### 3. Prepare and present

On the **Setup & context** tab:

- **Pre-seed history** runs the four branch submissions so the portfolio shows every router outcome. It takes 6-15 minutes, so do it before the room.
- **Reset to start** returns the demo submissions in seconds and keeps the pre-seeded history. Use it between rehearsals.
- **Full reset** deletes all run history.

Then follow the suggested flow in [`docs/demo-scenario.md`](docs/demo-scenario.md): one submission autonomous, one flagged submission gated (walk the gate screen), then two submissions together.

### 4. Optional: prove it works

`sql/08_seed.sql` starts six runs covering all four router branches plus the gate path. When they have finished (the gated `f04` run parks at act 4 by design), run `sql/99_verify.sql` and check `VERIFY_RESULT`. Its `SELFTEST` row is meant to fail; if it ever passes, the harness itself is broken.

## Good to know

- **Latency has a long tail.** `AI_EXTRACT` and agent calls are per-call stochastic. Extraction starts the moment documents land, ahead of act 2, which is what keeps a run near 90 seconds. `MORTGAGE_DEMO_WH` carries a 600-second statement timeout as a backstop. `docs/aisql-latency-brief.md` has the measurements.
- **Revert deletes rows, not staged files.** `REMOVE` cannot run inside a stored procedure, so old run files stay under `@BROKER_DROP/runs/`. They are harmless; `./gen/clean_stage.sh` sweeps them.
- **Network policies apply to the console.** If your account restricts IPs, the machine running `npm run dev` must be allowed, or every API route returns "IP … is not allowed to access Snowflake".
- **What this is not:** mortgage-domain fidelity. No income shading, living-expense benchmarking or fraud screen, and the credit policy corpus is six clauses. It proves the mechanics: event-driven triggering, real inference on real PDFs, a genuine agent-to-agent handoff, a durable human gate and full observability of agent internals.
- **AI_EXTRACT can drop a decimal point.** In the 6 Dec 2026 recording it read `120620.00` as `12062000` on one payslip and inflated every bank-statement balance 100×. `TRY_TO_NUMBER` accepts either, so act 3 scores whatever it was given (the Policy agent did flag the payslip as implausible). A plausibility bound on extracted income, or a currency-format hint in the extraction prompt, would catch it.

## Refreshing the browser demo

The static sample in `try/` is the console built with `NEXT_PUBLIC_SAMPLE=true`: no API routes, no credentials, every call answered from `app/sample-data/`. To re-record it, start from a pre-seeded live demo with `POLICY_SEARCH` serving and `TASK_RESUME_GATES` resumed, then from `app/`:

```bash
npm run dev -- -p 3101                                     # another terminal, live console
APP_URL=http://localhost:3101 npm run capture:sample       # drives capture.config.mjs: 2 live runs, 2 gate approvals
npm run correct:sample                                     # puts AI_EXTRACT misreads back to the documents' true values
PAGES_BASE_PATH=/staub-apj-assets/agentic-mortgage-value-chain/try OUT_DIR=../try SITE_ROOT=../.. npm run build:try
uv run --with playwright python scripts/click_through.py --site-root ../.. --repo staub-apj-assets --path agentic-mortgage-value-chain/try --images ../images
python3 scripts/scrub_check.py ../try sample-data --term <account locator> --term <connection name>
```

`correct_sample.py` restores extracted values from `gen/generate.py` and rewrites only the agent answers that reacted to a misread; those are marked `SAMPLE_EDITED` and labelled "edited to match the documents" in the UI.

## Clean up

```sql
USE ROLE ACCOUNTADMIN;
DROP DATABASE IF EXISTS MORTGAGE_DEMO;    -- stages, streams, tasks, search service and agents go with it
DROP WAREHOUSE IF EXISTS MORTGAGE_DEMO_WH;
```
