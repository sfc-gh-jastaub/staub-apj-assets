# AI_EXTRACT latency skew — RESOLVED

> **Status: mitigated in the pipeline; server-side cause remains open with Snowflake.**
> The diagnosis below was confirmed by an n=56 controlled sweep. The tail is
> per-call stochastic on the Cortex backend with a time-varying failure rate.
> See "Resolution" at the end for what was changed and what to raise in support.


Handoff for an agent with direct Snowsight access. Goal: explain a 400x spread in
`AI_EXTRACT` wall time on near-identical single-page PDFs, and recommend a fix.

## Environment

- Account `SFSEEUROPE-DEMO_STAUB_US_WEST_2_PRIMARY` (WAB74656), role `ACCOUNTADMIN`
- `MORTGAGE_DEMO.CORE`, warehouse `MORTGAGE_DEMO_WH` (X-Small, auto_suspend 60)
- Stage `BROKER_DROP`: internal, `DIRECTORY = (ENABLE = TRUE, AUTO_REFRESH = TRUE)`,
  `ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')`. Files live under `runs/<run_id>/`.
- Documents are generated locally by **reportlab** — single page, real text layer,
  default Helvetica, no images, small. Three per run: `payslip.pdf`,
  `bank_statement.pdf`, `contract_of_sale.pdf`.
- Files reach the stage via `PUT` to a library stage, then server-side
  `COPY FILES` into `runs/<run_id>/`, then `ALTER STAGE ... REFRESH`.

## The statement

Called inside stored procedure `SP_EXTRACT_DOCUMENTS`, one statement per document
type, each inserting exactly **one row**:

```sql
INSERT INTO DOCUMENT_EXTRACT
  (RUN_ID, DOC_TYPE, RELATIVE_PATH, PARSED_TEXT, EXTRACTED, EXTRACT_ERROR, EXTRACT_LATENCY_MS)
SELECT
  :P_RUN_ID, 'payslip', d.RELATIVE_PATH, NULL,
  AI_EXTRACT(
    file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', d.RELATIVE_PATH),
    responseFormat => {
      'employer_name': 'The name of the employing company issuing this payslip',
      'employee_name': 'The full name of the employee',
      'gross_annual_income': 'The gross annual salary as a number, digits only, no currency symbol or commas'
    }
  ):response,
  NULL, NULL
FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP) d
WHERE d.RELATIVE_PATH = :v_prefix || 'payslip.pdf';
```

`bank_statement` and `contract_of_sale` are the same shape with 2 fields each.

## Observed latencies — same statement shape, 1 row, same warehouse

| Doc type | Fixture | Wall time |
|---|---|---|
| payslip | f01 | **2,168 ms** |
| payslip | f01 | **20.3 s** |
| payslip | f01 | **537.9 s** |
| payslip | f05 | **917 s+** (still executing when observed) |
| bank_statement | f01 | 2,262 ms |
| bank_statement | f01 | 19.8 s |
| contract_of_sale | f01 | 2,425 ms |
| contract_of_sale | f01 | 29.2 s |

Two facts that constrain any hypothesis:

1. **The same physical file was both fast and slow.** `f01/payslip.pdf` returned in
   2,168 ms on one run and 537.9 s on another. So this is not a deterministic
   property of a given document.
2. **All four extreme outliers were payslips** — the 3-field extraction. The 2-field
   extractions have never exceeded ~30 s. Suggestive, not conclusive (n is small).

## Already ruled out — please don't re-derive these

- **Warehouse contention.** On the 537.9 s query, `QUEUED_OVERLOAD_TIME`,
  `QUEUED_PROVISIONING_TIME` and `TRANSACTION_BLOCKED_TIME` were all `0.000`.
- **Row volume / fan-out.** Always exactly 1 row, every run, every doc type.
- **Result cache artifacts.** Confirmed on cold files never previously extracted.
- **Task vs interactive session.** A full task run did all three documents in 10 s
  total. There is no task-execution penalty.
- **Warehouse size.** Snowflake documents that larger warehouses do not improve
  AI-function inference.
- **Concurrency.** The 917 s case occurred with **zero** other queries running:
  single task `EXECUTING`, one `INSERT`, nothing else in `QUERY_HISTORY` as RUNNING.
  (An earlier hypothesis blamed overlapping runs plus cancelled-but-still-draining
  inference. That was disproved by this observation and should not be re-adopted.)
- **Correctness.** Every run extracted correct values matching the fixture. Slow
  calls return right answers, eventually. 0 errors throughout.

## Related observation

`AI_PARSE_DOCUMENT(..., {'mode':'LAYOUT','page_split':TRUE})` **hung past 480 s** on
`f01/bank_statement.pdf`, while `AI_EXTRACT` on that same file succeeded in ~20 s.
`AI_PARSE_DOCUMENT` was removed from the pipeline for that reason. It may share a
backend path with `AI_EXTRACT` and be a useful comparison probe.

## Hypotheses worth testing (in rough priority)

1. **Stochastic inference retry with backoff.** `AI_EXTRACT` appears to absorb
   throttling or transient backend failure as silent internal retry — no error, no
   log line, just a long-running statement. If so, the tail is a server-side retry
   ladder and the client-visible duration is retries x timeout. Look for evidence
   of retry counts or multiple inference invocations for one statement.
2. **Field count / prompt complexity.** 3-field extraction may cross a threshold
   (model choice, output-token budget, or a per-field pass) that 2-field does not.
3. **PDF structure.** reportlab output may lack something the parser expects,
   pushing it to an OCR/vision fallback path non-deterministically. Worth checking
   whether the payslip PDF differs structurally (fonts, content-stream layout,
   object count) from the other two.
4. **Cross-region routing.** If `CORTEX_ENABLED_CROSS_REGION` causes occasional
   routing to a distant region, that could add a large, variable tail.
5. **Cold-start / capacity in us-west-2** for the specific model backing
   `AI_EXTRACT` at that moment.

## Requested investigation

Diagnostics available to you that I could not reach cleanly:

```sql
-- 1. Full latency distribution for these statements, with the queue/blocked
--    columns to keep confirming contention is not involved.
SELECT QUERY_ID, START_TIME, TOTAL_ELAPSED_TIME/1000 AS secs, ROWS_PRODUCED,
       QUEUED_OVERLOAD_TIME, QUEUED_PROVISIONING_TIME, TRANSACTION_BLOCKED_TIME,
       WAREHOUSE_SIZE, BYTES_SCANNED, LEFT(QUERY_TEXT, 80) AS q
FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY
WHERE DATABASE_NAME = 'MORTGAGE_DEMO'
  AND QUERY_TEXT ILIKE '%AI_EXTRACT%'
  AND START_TIME > DATEADD('day', -1, CURRENT_TIMESTAMP())
ORDER BY TOTAL_ELAPSED_TIME DESC;

-- 2. Cortex usage views: tokens and model per call. Does a slow call consume
--    MORE tokens than a fast one on the same file? If yes -> retries. If the
--    token count is identical, the time went to waiting, not to work.
SELECT * FROM SNOWFLAKE.ACCOUNT_USAGE.CORTEX_FUNCTIONS_QUERY_USAGE_HISTORY
WHERE START_TIME > DATEADD('day', -1, CURRENT_TIMESTAMP())
ORDER BY START_TIME DESC;

-- 3. Session parameters actually in effect for the AI path.
SHOW PARAMETERS LIKE 'CORTEX_ENABLED_CROSS_REGION' IN SESSION;
SHOW PARAMETERS LIKE '%AI_EXTRACT%' IN SESSION;

-- 4. File sizes, to confirm these really are trivially small documents.
SELECT RELATIVE_PATH, SIZE, LAST_MODIFIED
FROM DIRECTORY(@MORTGAGE_DEMO.CORE.BROKER_DROP)
ORDER BY RELATIVE_PATH;
```

Then a **controlled sequential sweep** — nothing else running, one call at a time:

```sql
-- Same file, 10 times in a row. Establishes the distribution for ONE document and
-- settles whether the tail is random per-call or tied to the file.
SELECT SYSTEM$WAIT(1);  -- separate statements so timings are independent
SELECT AI_EXTRACT(
         file => TO_FILE('@MORTGAGE_DEMO.CORE.BROKER_DROP', 'runs/<run_id>/payslip.pdf'),
         responseFormat => {'employer_name':'...','employee_name':'...','gross_annual_income':'...'}
       ):response;
-- repeat, then read TOTAL_ELAPSED_TIME per QUERY_ID from QUERY_HISTORY

-- And a 3-field vs 2-field comparison on the SAME file, to test hypothesis 2.
```

## What I need back

1. Is the tail **per-call stochastic** or correlated with something measurable
   (field count, file, time of day, model, region)?
2. Do slow calls show **higher token consumption or repeat inference invocations**
   than fast calls on the same input? That distinguishes retry from waiting.
3. Is there a **supported way to bound it** — a timeout, a model pin, disabling
   cross-region, or a documented retry/latency SLO for `AI_EXTRACT` on files?
4. A recommended shape for a **demo-safe** pipeline: p99 under ~60 s for three
   single-page PDFs, while still doing genuine extraction (pre-computing the
   answers defeats the purpose).

## Why this matters

This backs a live multi-agent demo where a document-extraction act must complete in
seconds for an audience. Correctness is fine; predictability is not. A 15-minute
act 2 makes the demo unusable, and the variance is currently unexplained.

---

# Resolution

## Confirmed cause

Per-call stochastic tail on the Cortex inference backend, with degraded windows
lasting minutes (tail rate 73% in one window, 20% in the next on the identical
file). Refuted: file corruption, field count, PDF structure, warehouse size,
concurrency, execution context. Field count raises the median (3-field 20.1s vs
2-field 1.7s) but does not cause the tail.

## What was changed

1. **Extract on arrival.** A second, independent stream on the stage directory
   table drives a task that extracts all three documents in ONE statement with
   three `UNION ALL` branches -- one statement so the calls run concurrently,
   `UNION ALL` rather than a `LIKE` prefix because responseFormat differs per
   document type and a superset format would raise the median.
2. **Act 2 takes one draw, not three.** It polls for the on-arrival rows, then
   makes exactly one live `AI_EXTRACT` call so genuine inference still happens on
   screen, and falls back to the stored row otherwise.
3. **The fallback writes nothing on failure.** Required for correctness, not
   tidiness: the router's `payslip_fields_ok` test is how a genuinely empty
   payslip is detected, so a NULL-writing timeout would misroute a sound
   application as `EXTRACTION_FAILED` and present it as a correct decision.
4. **Provenance is stored and displayed**, so the UI never implies live inference
   that did not happen.

## Result

Six seeded runs, all four router branches: act 2 min 5s, **median 7.5s**, max 14s
(previously 589s). Live call 1,642-2,301 ms. All 18 automated acceptance
assertions pass.

## Two things that did NOT work — worth knowing

- **Per-attempt `STATEMENT_TIMEOUT_IN_SECONDS` inside a stored procedure.** Not
  possible: a procedure cannot `ALTER SESSION`, even via `EXECUTE IMMEDIATE`
  (`Unsupported statement type 'ALTER_SESSION'`). The commonly cited retry pattern
  works only in an anonymous block.
- **A warehouse-level timeout as a per-call bound.** At 150s it killed an agent
  act, because `DATA_AGENT_RUN` shares the same heavy tail and agents need up to
  120s. It also killed the task execution, which orphaned an act row at RUNNING
  and stranded the remaining runs in the batch.

## For the support case

Ask about `arctic-extract` capacity and internal retry behaviour in AWS US West 2,
and whether the `AI_EXTRACT_PREVIEW` path is expected for a GA function. Note that
`AI_PARSE_DOCUMENT` shows the same pathology more severely, suggesting a shared
backend path.

Query IDs, correctly attributed:

| Query ID | What it is |
|---|---|
| `01c67ce4-020a-ccaf-000c-b9cb062dc7d2` | 537.9s, `AI_EXTRACT` only, 1 row |
| `01c67da7-020a-9951-000c-b9cb062e4cb6` | 917s+, `AI_EXTRACT` only, 1 row, zero concurrency |
| `01c67dcd-020a-8c14-000c-b9cb062e9b42` | >753s batched `AI_EXTRACT`, cancelled |
| `01c67cd4-020a-ccf2-000c-b9cb062bef76` | 923s FAIL, `AI_PARSE_DOCUMENT` co-located with `AI_EXTRACT` |

Still open: token-per-call comparison to distinguish internal retry from a single
slow inference, blocked on `CORTEX_FUNCTIONS_QUERY_USAGE_HISTORY` staleness (582
rows, nothing in the last 3 days). Note that view has no `START_TIME` column --
join to `QUERY_HISTORY` for time. Also use `ROWS_INSERTED`, not `ROWS_PRODUCED`,
when checking fan-out on an INSERT.
