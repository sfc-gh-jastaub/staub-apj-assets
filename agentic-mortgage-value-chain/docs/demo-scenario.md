# BankRed — agentic mortgage assessment

A working demo of a multi-agent, event-driven workflow on Snowflake. Six acts, of which
**only two are agents**. That ratio is the point.

---

## The scenario

A customer applies for a home loan through BankRed's broker portal. They upload three
documents: a payslip, a bank statement, and the contract of sale.

Nothing else happens by hand. The documents landing is the trigger — no one presses a
button, no batch window, no scheduler. From that moment the application walks itself
through assessment and comes out the other side as a governed record a human can audit and
a downstream system can consume.

**Total wall clock: about 90 seconds.** A measured run: 107 seconds, 66,433 tokens.

---

## The six acts

| # | Act | Kind | What happens |
|---|-----|------|--------------|
| 1 | Submission | trigger | Three PDFs land on a stage. A stream on the directory table fires a triggered task. |
| 2 | Extraction | AISQL | `AI_EXTRACT` reads the documents into typed fields — income, employer, purchase price. |
| 3 | Validation | **SQL** | Two rules and a four-way router. **No model involved.** |
| 4 | Serviceability | **agent** | Applies credit policy, cites the clauses it retrieved. |
| 5 | Progression | **agent** | Consumes act 4's verdict and decides what happens next. |
| 6 | Write back | SQL | Closes the governed record. |

### Act 3 is where the credit decision gets routed — and it is deterministic SQL

Two rules:

1. **Income variance** — `|declared − extracted| ÷ declared` against a 5% threshold.
2. **Completeness** — are all three required document types present?

Four outcomes, evaluated in this order:

| Route | Condition | Result |
|---|---|---|
| `INCOMPLETE` | a required document type is absent | **stops — no agent runs** |
| `EXTRACTION_FAILED` | documents present, a required field unreadable | **stops — no agent runs** |
| `FLAGGED` | complete, but variance exceeds 5% | continues, marked for an assessor |
| `CLEAN` | complete and within tolerance | continues |

The ordering is load-bearing. An application missing a document also has empty fields, so
checking extraction first would make `INCOMPLETE` unreachable.

Both stopping routes still reach act 6, so the record is closed properly. They skip the
agents; they do not abandon the application — which means **inference is never spent on an
unusable file**.

### Act 4 — the serviceability agent

Receives the applicant, declared income, the income evidenced on the payslip, the employer,
the variance, documents present, the price on the contract, the submission score and the
validation outcome.

It searches BankRed's credit policy corpus — 6 active clauses across 4 categories — through
a Cortex Search service. It chooses its own queries, issues them **in parallel**, and cites
only clauses it actually retrieved.

Returns: `verdict` (`SERVICES` | `DOES_NOT_SERVICE` | `REFER` | `RETURN_TO_BROKER`),
estimated surplus, the clause citations, a confidence, and its reasoning.

### Act 5 — the progression agent

Receives **act 4's actual verdict and clause citations**. This is the multi-agent handoff,
and it is provable by query rather than asserted: act 5's recorded input contains act 4's
exact output.

It calls a catalogue function for the standard remediation actions of this route outcome
(9 actions across 4 outcomes), then composes what happens next — actions with owners, a
message to the broker, and whether a human assessor must review before anything reaches the
customer. It does not re-assess credit policy and does not overturn the verdict.

---

## Two ways to run it

**Autonomous** — straight through, no human touch, about 90 seconds.

**Gated** — parks at acts 4 and 5 awaiting human approval. Paced by the presenter, not by
inference.

### The gate is the compliance argument

A human approving an LLM output only satisfies a regulator if they could **genuinely
disagree**. A verdict plus an Approve button is rubber-stamping, and a bank's risk function
will say so.

So the gate screen shows what a reviewer would need to dissent:

- the **clause citations** the agent retrieved,
- the **extracted evidence** and where each value came from,
- the **deterministic score**, which of the two rules fired, and the threshold it was
  measured against.

The two gates are deliberately different, because the run genuinely knows different things
at each point. At act 4 the agent has not run yet — there is no verdict to review, so that
screen authorises the assessment on the deterministic evidence. At act 5 the verdict exists,
so that screen is the review of an LLM output.

Approval is a **table write**, not a client action. You can approve it, close the browser,
and the chain continues — a serverless task picks it up from the approved row.

---

## What the console shows

Two tabs.

**Run** — switches for `Autonomous | Gated` and `Single | Multiple submissions`, then
`Run now`. Below: the six acts advancing live, and for either agent act its full internals —
the prompt sent, every tool call paired to its result, tokens in and out, latency, model and
agent version.

**Setup & context** — the incoming submission with its three documents openable as real
PDFs read from the stage, the submission pool, every prior run grouped by router outcome,
and the data-flow architecture.

Three things the console is built to be honest about:

- **No status is computed in the browser.** Every act state is read from the database,
  including "stalled" — a killed task cannot write its own failure, so staleness is derived
  server-side from elapsed time. The front end cannot make a dead run look healthy.
- **Tool calls are paired by id, never by position.** The agent fires its policy searches in
  parallel and the results come back out of order. That is shown rather than smoothed over,
  because it is the strongest on-screen evidence that the tool use is real.
- **Extraction provenance is stated, not implied.** Extraction begins when the documents
  arrive, and act 2 makes one further live call. Each value records which it came from, and
  the UI says so rather than implying the model parsed a document at an instant it did not.

---

## Suggested demo flow

**Before the room:** pre-seed the history so the portfolio shows all four router outcomes.

1. **One submission, autonomous.** Open the submission, click a document, note the expected
   outcome out loud. Press Run now. Six acts in ~90 seconds, unattended.
2. **One submission, gated.** Use a flagged application, so there is a real discrepancy to
   weigh. Walk the gate screen. Point out that you could say no.
3. **Two submissions, autonomous.** They queue and drain one at a time, and the router sends
   each a different way.

Close on the portfolio: four router outcomes, expected matching actual on every run.

---

## What this is and is not

**Is:** proof that the mechanics work — event-driven triggering, real inference on real PDFs,
two Cortex Agents genuinely handing off, a human gate that is a durable table write, full
observability of agent internals, and runs that can be reverted and repeated.

**Is not:** mortgage-domain fidelity. No income shading by component, no living-expense
benchmarking, no fraud screen, no portfolio re-underwriting. The credit policy corpus is six
clauses, not a real one.

All data is synthetic. The applicants, documents, employers and policy clauses were
generated for this demo. No customer data of any kind is involved.
