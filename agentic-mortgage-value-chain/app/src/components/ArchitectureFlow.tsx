'use client';

import type { Bootstrap } from '@/lib/types';
import { configValue } from '@/lib/types';

/**
 * The data-flow architecture, as a DATA flow rather than a process flow.
 *
 * The distinction matters for this audience. A boxes-and-arrows process diagram would say
 * "validate, then assess, then decide", which tells a banker nothing they could not guess.
 * What earns credibility is naming the artefact at each hop — the stage, the extract table,
 * the governed record, the search service, the audit table — because that is what makes the
 * claim inspectable rather than asserted.
 *
 * Three things it is built to make obvious:
 *
 *   1. **Only two of six acts are agents.** That is the whole thesis, so the two agent rows
 *      are visually distinct and everything else is deliberately plain.
 *   2. **Act 3 is the branch point, and two of its four routes skip both agents.** A run
 *      that terminates early is the router doing its job, not a failure — and it means the
 *      expensive inference is never spent on an unusable file.
 *   3. **Act 5 consumes act 4's actual output.** The handoff is drawn as a labelled edge
 *      carrying `verdict` + `clauses`, because "multi-agent" is otherwise an unfalsifiable
 *      claim.
 *
 * Every count is read from the account (bootstrap `stats`, `DEMO_CONFIG`), never typed in
 * here. A number written into a diagram is a number that goes stale silently.
 */
export function ArchitectureFlow({ boot }: { boot: Bootstrap | null }) {
  const s = boot?.stats;
  const threshold = configValue(boot?.config, 'income_variance_threshold');
  const requiredDocs = configValue(boot?.config, 'required_document_types');
  const docCount = requiredDocs ? requiredDocs.split(',').length : null;

  const pct = threshold != null ? `${(Number(threshold) * 100).toFixed(0)}%` : 'the configured threshold';

  const acts: {
    no: number;
    name: string;
    kind: string;
    agent?: boolean;
    input: string;
    does: string;
    out: string;
    artefact: string;
  }[] = [
    {
      no: 1,
      name: 'Submission',
      kind: 'TRIGGER',
      input: `${docCount ?? 3} PDFs land on an internal stage`,
      does:
        'A stream on the stage directory table fires a triggered task. No one presses a ' +
        'button in the pipeline — file arrival is the trigger.',
      out: 'A run row, claimed against one submission',
      artefact: '@BROKER_DROP → stream → task → RUN',
    },
    {
      no: 2,
      name: 'Extraction',
      kind: 'AISQL',
      input: `${docCount ?? 3} PDFs (payslip, bank statement, contract of sale)`,
      does:
        'AI_EXTRACT reads the documents into typed fields. Extraction starts when the files ' +
        'arrive; act 2 additionally makes one live call, so real inference happens on screen ' +
        'and each value records which it came from.',
      out: 'Income, employer, purchase price — with per-document provenance',
      artefact: 'DOCUMENT_EXTRACT → APPLICATION_RECORD',
    },
    {
      no: 3,
      name: 'Validation',
      kind: 'SQL',
      input: 'Declared figures vs extracted figures',
      does:
        `Two rules, no model. (1) Income variance: |declared − extracted| ÷ declared against ` +
        `${pct}. (2) Completeness: all ${docCount ?? 3} required document types present. ` +
        'A score and a route come out of a deterministic CASE.',
      out: 'Submission score + one of four routes',
      artefact: 'V_SUBMISSION_SCORE → APPLICATION_RECORD',
    },
    {
      no: 4,
      name: 'Serviceability',
      kind: 'AGENT',
      agent: true,
      input:
        'Applicant, declared income, income evidenced on the payslip, employer evidenced, ' +
        'variance, documents present, price on the contract, score, validation outcome',
      does:
        `Searches the credit policy corpus — ${s?.POLICY_CLAUSES ?? '—'} active clauses across ` +
        `${s?.POLICY_CATEGORIES ?? '—'} categories — via a Cortex Search service, choosing its own ` +
        'queries and issuing them in parallel. Cites only clauses it retrieved.',
      out: 'verdict · surplus · clauses[] · confidence · reasoning',
      artefact: 'POLICY_SEARCH (top 4 per query) → AGENT_AUDIT',
    },
    {
      no: 5,
      name: 'Progression',
      kind: 'AGENT',
      agent: true,
      input: "Act 4's verdict and clause citations, passed forward explicitly",
      does:
        `Calls a catalogue function for the standard actions of this route outcome ` +
        `(${s?.REMEDIATION_ACTIONS ?? '—'} actions across ${s?.REMEDIATION_OUTCOMES ?? '—'} outcomes), then ` +
        'composes what happens next. It does not re-assess credit policy or overturn the verdict.',
      out: 'actions[] · broker message · escalate · the verdict echoed back',
      artefact: 'LOOKUP_REMEDIATION_ACTIONS → AGENT_AUDIT',
    },
    {
      no: 6,
      name: 'Write back',
      kind: 'WRITEBACK',
      input: 'Everything the previous five acts wrote',
      does:
        'Closes the governed record: final decision set, closed timestamp stamped. One row ' +
        'per application carrying the decision and the evidence it rests on.',
      out: 'An auditable record a downstream system can consume',
      artefact: 'APPLICATION_RECORD (closed) + RUN_STATE + AGENT_AUDIT',
    },
  ];

  return (
    <div className="panel">
      <h2>How the data flows</h2>

      <div className="note" style={{ marginBottom: 14 }}>
        Six acts. <strong>Only acts 4 and 5 are agents</strong> — extraction is AISQL, and the
        credit routing decision is deterministic SQL. Every act writes one row, so the run is
        inspectable act by act rather than being a single opaque call.
      </div>

      <div className="flow">
        {acts.map((a, i) => (
          <div key={a.no}>
            <div className={`flownode${a.agent ? ' agent' : ''}`}>
              <div className="fhead">
                <span className="fno">{a.no}</span>
                <span className="fname">{a.name}</span>
                <span className={`kind${a.agent ? ' agent' : ''}`}>{a.kind}</span>
              </div>

              <div className="fgrid">
                <div className="flbl">in</div>
                <div className="fval">{a.input}</div>
                <div className="flbl">does</div>
                <div className="fval">{a.does}</div>
                <div className="flbl">out</div>
                <div className="fval out">{a.out}</div>
                <div className="flbl">where</div>
                <div className="fval mono" style={{ color: 'var(--dim)' }}>
                  {a.artefact}
                </div>
              </div>
            </div>

            {/* The branch point. Drawn between acts 3 and 4 because that is where two of
                the four routes stop, and the fact that they stop BEFORE any inference is
                the cost and governance argument. */}
            {a.no === 3 ? (
              <div className="fbranch">
                <div className="farrow">▼ four routes, evaluated in this order</div>
                <div className="froutes">
                  <div className="froute stop">
                    <strong>INCOMPLETE</strong>
                    <span>a required document type is absent</span>
                    <em>stops — no agent runs</em>
                  </div>
                  <div className="froute stop">
                    <strong>EXTRACTION_FAILED</strong>
                    <span>documents present, a required field unreadable</span>
                    <em>stops — no agent runs</em>
                  </div>
                  <div className="froute go">
                    <strong>FLAGGED</strong>
                    <span>complete, but variance exceeds {pct}</span>
                    <em>continues, marked for an assessor</em>
                  </div>
                  <div className="froute go">
                    <strong>CLEAN</strong>
                    <span>complete and within tolerance</span>
                    <em>continues</em>
                  </div>
                </div>
                <div className="fnote">
                  Presence is checked before field absence, and that order is load-bearing: a
                  submission missing a document also has empty fields, so checking extraction
                  first would make INCOMPLETE unreachable. Both stopping routes still reach act
                  6, so the record is closed properly — they skip the agents, they do not
                  abandon the application.
                </div>
              </div>
            ) : i < acts.length - 1 ? (
              <div className="farrow">
                {a.no === 4
                  ? '▼ verdict + clauses[] passed forward — this edge is the multi-agent handoff'
                  : '▼'}
              </div>
            ) : null}
          </div>
        ))}
      </div>

      <div className="note" style={{ marginTop: 14 }}>
        <strong>Where the wall clock goes.</strong> The two agent acts are roughly 50 of the
        ~90 seconds and are the floor — that time is real inference against a real policy
        corpus, not a progress bar. Acts 1, 3 and 6 are a couple of seconds each.
      </div>
    </div>
  );
}
