# Handoff brief — React console for the agentic mortgage demo

You are picking up a working Snowflake backend and building the React console on
top of it. The backend is complete, deployed and verified; do not rebuild it.

Read this file, then `notes/2026-08/agentic-mortgage-value-chain-wi2-spec.md`
(rev 7) in the XO vault at `/Users/jacksonstaub/xocortex`. You do NOT need the
prior session's history.

---

## 1. Hard rules

- **Build and deploy ONLY on connection `staub_uswest_primary_pat`.** The session
  default is `snowhouse_default`, which is READ-ONLY research and must never be a
  build target.
- Objects live in `MORTGAGE_DEMO.CORE`, warehouse `MORTGAGE_DEMO_WH`.
- Run SQL as: `snow sql -c staub_uswest_primary_pat -f path.sql --format csv > /tmp/out.csv 2>&1`
  then read the file. Piped stdout is unreliable in this terminal; avoid globs
  (zsh aborts the whole command line on a failed glob).

## 2. What the demo argues

A mortgage application flows through **six acts**, of which **only two are
agents**. That ratio is the entire thesis: the credit decision is deterministic
SQL, and the agents do assessment and recommendation with citations. The console
exists to make that visible and inspectable.

| Act | Kind | What it does | Typical |
|---|---|---|---|
| 1 | TRIGGER | File arrival wakes a task | 2s |
| 2 | AISQL | `AI_EXTRACT` over 3 PDFs | 5-14s |
| 3 | SQL | Two rules, four-branch router. **No agent.** | 4s |
| 4 | AGENT | `POLICY_AGENT` -> verdict + clause citations | ~26s |
| 5 | AGENT | `PROGRESSION_AGENT` consumes act 4's verdict | ~27s |
| 6 | WRITEBACK | Close the governed record | 2s |

Autonomous run: **~90s wall**. Agents are 53s of that and are the floor.

### Two demo phases (both already work, one config flag)

- `SP_START_RUN('f01', 'AUTONOMOUS')` — straight-through, no human touch.
- `SP_START_RUN('f04', 'GATED')` — parks at act 4 **and** act 5 awaiting human
  approval. Paced by the presenter, not by inference.

## 3. The polling contract — read this before designing state

**`V_RUN_STATE_UI` is the single polling endpoint.** It already joins
`AGENT_AUDIT`, so one query per tick gives you act state *and* full agent
internals. Spec C11 requires: one endpoint, 1s interval while `RUNNING`, polling
ceases on `GATE` / `DONE` / `FAILED`, and **no act status computed client-side**.

```
V_RUN_STATE_UI:
  RUN_ID, ACT_NO, ACT_KIND, ACT_NAME, ACT_DESCRIPTION,
  RAW_STATUS, DISPLAY_STATUS, IS_GATE,
  STARTED_AT, FINISHED_AT, ELAPSED_MS, AGE_SECONDS, STALL_THRESHOLD_SECONDS,
  INPUT_PAYLOAD, OUTPUT_PAYLOAD, APPROVED_AT, APPROVED_BY,
  AGENT_NAME, AGENT_VERSION, PROMPT, TOOL_CALLS, RAW_RESPONSE,
  TOKENS_IN, TOKENS_OUT, LATENCY_MS, MODEL_NAMES,
  AGENT_IS_ERROR, AGENT_ERROR_CODE
```

**Use `DISPLAY_STATUS`, never `RAW_STATUS`, to render.** `DISPLAY_STATUS` is
`PENDING | RUNNING | STALLED | GATE | APPROVED | DONE | FAILED`. `STALLED` is
computed **server-side** from `AGE_SECONDS` vs `STALL_THRESHOLD_SECONDS` (180s,
from `DEMO_CONFIG`). Do not reimplement staleness in the browser — that is
explicitly what spec R21/C11 forbid, and A18 tests it.

Supporting views/tables:

- `V_RUN_SUMMARY` — one row per run for the history list: `MODE, STATUS,
  ROUTE_OUTCOME, ELAPSED_MS, ACTS_DONE, ACTS_TOTAL, GATES_OPEN, TOTAL_TOKENS,
  TOTAL_AGENT_MS, EXPECTED_OUTCOME, ERROR_PAYLOAD`.
- `V_DOCUMENTS_UI` — per-document extraction: `DOC_TYPE, EXTRACTED,
  EXTRACT_SOURCE, INFERENCE_MS, PROVENANCE_LABEL, LIVE_CALL_FELL_BACK`.
- `APPLICATION_RECORD` — the governed record that accretes act by act. Showing
  columns filling in over time is the architectural claim; worth rendering.
- `EVENT_LOG` — narration (`RUN_ID, SEQ, LOGGED_AT, LEVEL, ACT_NO, MESSAGE`).
- `ACT_DEFINITION` — the six acts, so the rail and backend agree on names/order.

Procedures the UI calls:

```
SP_START_RUN(P_FIXTURE_ID STRING, P_MODE STRING)        -- pass NULL fixture to auto-claim
SP_APPROVE_GATE(P_RUN_ID STRING, P_ACT_NO NUMBER, P_APPROVED_BY STRING)
SP_REVERT_RUN(P_RUN_ID STRING)                          -- refuses while RUNNING
SP_RESET_RUNS()                                         -- refuses if a run is live
SP_RESET_RUNS(TRUE)                                     -- forced
```

## 4. What to build

1. **Run console** — the six-act rail driven by `DISPLAY_STATUS`, live during a
   run, with the governed record accreting alongside.
2. **Agent-internals inspector** — for acts 4 and 5: prompt, ordered `TOOL_CALLS`,
   raw response, tokens in/out, latency, model names, agent version.
3. **Gate approval UI** — see the compliance constraint below.
4. **Run history** — six seeded runs already exist; clicking one shows its full
   trace.
5. **Buttons** — start a run, revert a run, reset.

### The compliance constraint (do not treat this as decoration)

A human approving an LLM output only satisfies a regulator if they could
**genuinely disagree**. A verdict plus an Approve button is rubber-stamping, and a
bank's risk function will say so. The gate screen must show:

- the **clause citations** from `OUTPUT_PAYLOAD:clauses` (act 4 returns ~6),
- the **extracted evidence** and its provenance,
- the **deterministic score** and which of the two rules fired.

Corollary for pacing: 90s of *visible progress* — acts advancing, tool calls
appearing as they arrive — reads nothing like 90s of dead air. Prefer streaming
detail into act 4 while it runs over revealing it only on completion.

### Provenance must be honest (spec C15)

Extraction happens **on file arrival** (a task fires off a second stream), and act
2 then makes exactly **one live `AI_EXTRACT` call** on the payslip. So some
displayed values were extracted seconds earlier and one was extracted live.

Render `V_DOCUMENTS_UI.PROVENANCE_LABEL` verbatim — it already says which. Never
imply the model parsed a document at an instant it did not. `LIVE_CALL_FELL_BACK`
is true when the live call was attempted but did not return, and the UI should say
so rather than hide it.

## 5. Current state

- Six seeded runs covering **all four router branches**: f01 CLEAN, f02 CLEAN,
  f04 FLAGGED (**sitting at a GATE** — good for building the gate UI), f05
  FLAGGED, f07 INCOMPLETE, f08 EXTRACTION_FAILED.
- f03 was used for a timing test and is also DONE.
- Agents: `POLICY_AGENT`, `PROGRESSION_AGENT` (`orchestration: auto`, resolving to
  `claude-opus-4-8`). Cortex Search service `POLICY_SEARCH`.
- `sql/99_verify.sql`: **18 automated assertions pass, 0 fail, 6 manual.** It
  includes a `SELFTEST` row that MUST read `FAIL` — if it ever reads PASS the
  harness is broken and no other green row means anything.

## 6. Remaining work besides the console

- **A11, A12, A13** (revert complete / re-run equivalent / revert refuses
  mid-flight) — deferred to a `99b` script; they need a throwaway run so reverting
  does not destroy the seeded history.
- **A8, A16, A17, A18** are manual/code-review and mostly need the console to
  exist: A8 = park at a gate, close the browser, approve via SQL, confirm act 5
  runs; A17 = code review that state is DB-derived; A18 = kill a task mid-run and
  confirm it renders STALLED.

## 7. Back-pocket item, deliberately not done

Pinning a smaller model instead of `orchestration: auto` could roughly halve agent
time (53s of the 90s). The operator parked it. It needs an **A/B test, not an
assumption** — opus quality is probably why the clause citations look as good as
they do, and degrading them would cost more than 25s is worth.

## 8. Landmines that cost real time in the last session

Full list is in the task file (`tasks/current/agentic-mortgage-value-chain-wi2-*`,
"Implementation gotchas" 1-39). The ones that could bite a console build:

1. `V_RUN_STATE_UI.TOOL_CALLS` is an ordered array where every `tool_use` pairs to
   a `tool_result` on **`tool_use_id`**. The Policy Agent fires ~4 Cortex Search
   calls **in parallel and results return OUT OF ORDER** — pair by id, never by
   adjacency. (This is also the most convincing evidence in the demo that the tool
   use is genuine, so surface it.)
2. `AI_EXTRACT` returns the literal string `'None'`, not NULL, for a missing field.
   `FN_CLEAN_STR` / `FN_CLEAN_NUM` handle it server-side; if you read `EXTRACTED`
   raw in the UI, handle `'None'` yourself.
3. `TOKENS_IN` is a SUM over a per-model array, not element `[0]`.
4. Snowflake does not enforce PRIMARY KEY. Don't assume single rows from raw
   tables; the provided views already aggregate correctly.
5. `AI_EXTRACT` latency is per-call stochastic with a long tail (measured 1,126ms
   to 77,469ms on a byte-identical file). Act 2 is now bounded by design, but if
   you add any new inference call, assume the tail exists.

## 9. Process

This runs under the XO harness. Vault: `/Users/jacksonstaub/xocortex`. The work
item is WI-2 (`tasks/current/agentic-mortgage-value-chain-wi2-*`) — read its task
file and notes, not the whole task index. Save progress per the `save-protocol`
reference, and offer a cold Critic after producing a substantial artifact: skipping
that gate is how four defects reached the deployed failure path last session.
