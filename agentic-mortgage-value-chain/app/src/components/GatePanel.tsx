'use client';

import { useState } from 'react';
import { SAMPLE } from '@/lib/sample';
import { SampleAiLabel } from '@/lib/sample-ui';
import type { ActRow, ApplicationRecord, DocumentRow } from '@/lib/types';
import { cleanExtracted } from '@/lib/types';

/**
 * The gate.
 *
 * A human approving an LLM output only satisfies a regulator if they could genuinely
 * DISAGREE. A verdict plus an Approve button is rubber-stamping, and a bank's risk
 * function will say so. So both gates show the evidence needed to dissent, and
 * "disagree" is a first-class action rather than an afterthought.
 *
 * TWO GATES, TWO DIFFERENT SCREENS -- and this is not a styling choice.
 * In GATED mode the gate row is written BEFORE the agent runs. Verified on
 * R20260819034954_f04: act 4 sits at GATE with output_payload NULL, no AGENT_AUDIT
 * row, and act 5 PENDING. So at the act-4 gate there is no verdict and no clause
 * citation to review -- they do not exist yet.
 *
 *   act 4 gate   authorise the assessment. Shows the deterministic score, which of
 *                the two SQL rules fired, and the extracted evidence with its
 *                provenance. All of it exists; none of it came from a model verdict.
 *   act 5 gate   review the verdict. Act 4 has completed, so this shows its verdict,
 *                surplus, confidence and clause citations, plus the same evidence and
 *                score underneath it.
 *
 * Presenting an empty "verdict" panel at act 4 would be worse than showing a
 * different screen: it would imply the model had spoken when it had not.
 */
export function GatePanel({
  gateAct,
  acts,
  record,
  documents,
  varianceThreshold,
  onApprove,
  busy,
}: {
  gateAct: ActRow;
  acts: ActRow[];
  record: ApplicationRecord | null;
  documents: DocumentRow[];
  /** income_variance_threshold from DEMO_CONFIG, as a fraction. Null if unavailable. */
  varianceThreshold: number | null;
  onApprove: (actNo: number, approvedBy: string) => void;
  busy: boolean;
}) {
  const [who, setWho] = useState('');
  const [dissent, setDissent] = useState(false);

  const priorAgentAct = acts.find((a) => a.ACT_NO === gateAct.ACT_NO - 1 && a.ACT_KIND === 'AGENT');
  const verdict = priorAgentAct?.OUTPUT_PAYLOAD ?? null;
  const isPreInference = gateAct.ACT_NO === 4;

  return (
    <div className="gate">
      <h2>
        {isPreInference
          ? `Gate — act ${gateAct.ACT_NO}: authorise the policy assessment`
          : `Gate — act ${gateAct.ACT_NO}: review the assessment before progression`}
      </h2>
      <div className="sub">
        {isPreInference ? (
          <>
            The Policy Agent has <strong>not run yet</strong> — in GATED mode this gate is written
            before it is invoked, so there is no verdict to review. What you are authorising is the
            assessment itself, on the deterministic evidence below.
          </>
        ) : (
          <>
            The Policy Agent has returned. Review its verdict and citations against the evidence
            before the Progression Agent acts on them.
            <SampleAiLabel
              source="Policy & Serviceability agent"
              edited={(priorAgentAct as { SAMPLE_EDITED?: boolean } | undefined)?.SAMPLE_EDITED}
            />
          </>
        )}
      </div>

      {/* ---- the verdict, only where one exists ---- */}
      {!isPreInference && verdict ? (
        <section style={{ marginBottom: 16 }}>
          <div className="evidence" style={{ marginBottom: 10 }}>
            <div className="card">
              <div className="lbl">verdict</div>
              <div className="big" style={{ color: 'var(--agent)' }}>
                {String(verdict.verdict ?? '—')}
              </div>
              <div className="prov">from act {gateAct.ACT_NO - 1} output_payload</div>
            </div>
            <div className="card">
              <div className="lbl">est. monthly surplus</div>
              <div className="big">
                {verdict.surplus == null ? 'not determinable' : `$${Number(verdict.surplus).toLocaleString('en-AU')}`}
              </div>
            </div>
            <div className="card">
              <div className="lbl">agent confidence</div>
              <div className="big">
                {verdict.confidence == null ? '—' : Number(verdict.confidence).toFixed(2)}
              </div>
              <div className="prov">the agent&apos;s own number, not a measurement</div>
            </div>
          </div>

          <div className="lbl" style={{ color: 'var(--muted)', fontSize: 11, marginBottom: 6 }}>
            CLAUSES CITED — retrieved by the agent, not recalled from memory
          </div>
          {clauseList(verdict.clauses).length ? (
            clauseList(verdict.clauses).map((c) => (
              <div className="clause" key={c}>
                {c}
              </div>
            ))
          ) : (
            <div className="empty">No clauses recorded on the verdict.</div>
          )}

          {typeof verdict.reasoning === 'string' ? (
            <details style={{ marginTop: 8 }}>
              <summary style={{ cursor: 'pointer', color: 'var(--muted)', fontSize: 12 }}>
                agent reasoning
              </summary>
              <pre>{verdict.reasoning}</pre>
            </details>
          ) : null}
        </section>
      ) : null}

      {/* ---- the deterministic score and which rules fired ---- */}
      <section style={{ marginBottom: 16 }}>
        <div className="lbl" style={{ color: 'var(--muted)', fontSize: 11, marginBottom: 6 }}>
          DETERMINISTIC SCORE — act 3, two SQL rules, no model involved
        </div>
        <div className="evidence" style={{ marginBottom: 10 }}>
          <div className="card">
            <div className="lbl">submission score</div>
            <div className="big">{record?.SUBMISSION_SCORE ?? '—'}</div>
          </div>
          <div className="card">
            <div className="lbl">route outcome</div>
            <div className="big">{record?.ROUTE_OUTCOME ?? '—'}</div>
            <div className="prov">deterministic CASE, evaluated presence-first</div>
          </div>
        </div>

        <div className="rule">
          <span className={`fired ${varianceFired(record) ? 'yes' : 'no'}`}>
            {varianceFired(record) ? 'FIRED' : 'not fired'}
          </span>
          <span className="body">
            Income variance: declared versus extracted
            <div className="detail">
              declared {fmtMoney(record?.DECLARED_ANNUAL_INCOME)} against extracted{' '}
              {fmtMoney(record?.EXTRACTED_ANNUAL_INCOME)} —{' '}
              {record?.INCOME_VARIANCE_PCT == null
                ? 'variance not computed'
                : `${fmtVariance(record.INCOME_VARIANCE_PCT)} variance`}
              {/* The threshold is what makes the FIRED badge judgeable. Shown from
                  DEMO_CONFIG, or stated as unavailable -- never guessed. */}
              {varianceThreshold == null
                ? ' (configured threshold unavailable)'
                : `, against a ${fmtVariance(varianceThreshold)} threshold`}
            </div>
          </span>
        </div>
        <div className="rule">
          <span className={`fired ${record?.COMPLETENESS_OK === false ? 'yes' : 'no'}`}>
            {record?.COMPLETENESS_OK === false ? 'FIRED' : 'not fired'}
          </span>
          <span className="body">
            Document completeness against the required list
            <div className="detail">
              {record?.DOCUMENTS_PRESENT ?? '—'} of {record?.DOCUMENTS_REQUIRED ?? '—'} required
              document types present
            </div>
          </span>
        </div>
      </section>

      {/* ---- extracted evidence with honest provenance ---- */}
      <section>
        <div className="lbl" style={{ color: 'var(--muted)', fontSize: 11, marginBottom: 6 }}>
          EXTRACTED EVIDENCE — provenance shown as recorded, per document
        </div>
        <div className="evidence">
          {documents.length === 0 ? (
            <div className="empty">No documents recorded for this run.</div>
          ) : (
            documents.map((d) => (
              <div className="card" key={d.DOC_TYPE}>
                <div className="lbl">{d.DOC_TYPE.replace(/_/g, ' ')}</div>
                <div className="big" style={{ fontSize: 13 }}>
                  {summariseExtract(d)}
                </div>
                {/* PROVENANCE_LABEL is rendered verbatim (C15). It already states whether
                    the value came from a live act-2 call or an on-arrival call, and when.
                    Re-wording it here is how a UI ends up implying inference happened at a
                    moment it did not. */}
                <div className="prov">{d.PROVENANCE_LABEL ?? 'provenance not recorded'}</div>
                {d.LIVE_CALL_FELL_BACK ? (
                  <div className="warn">
                    The live extraction call was attempted but did not return; this value is the
                    on-arrival extraction.
                  </div>
                ) : null}
                {d.EXTRACT_ERROR ? <div className="warn">error: {d.EXTRACT_ERROR}</div> : null}
              </div>
            ))
          )}
        </div>
      </section>

      <div className="actions">
        <input
          type="text"
          placeholder={SAMPLE ? 'approver (the recorded run was approved as “console”)' : 'your name (recorded as approver)'}
          value={who}
          onChange={(e) => setWho(e.target.value)}
          style={{ minWidth: 240 }}
        />
        <button
          className="approve"
          disabled={busy}
          onClick={() => onApprove(gateAct.ACT_NO, who || 'console')}
        >
          {isPreInference ? 'Authorise assessment' : 'Approve verdict'}
        </button>
        <button className="dissent" disabled={busy} onClick={() => setDissent((v) => !v)}>
          I disagree
        </button>
        <span style={{ color: 'var(--muted)', fontSize: 11.5 }}>
          {SAMPLE
            ? 'In the live demo approval is a table write: you could close the browser and the chain would still continue. Here it replays the recorded approval.'
            : 'Approval is a table write. You can close the browser and the chain still continues.'}
        </span>
      </div>

      {dissent ? (
        <div className="note" style={{ marginTop: 12 }}>
          Nothing is approved and the run stays parked at this gate — which is the correct
          end state for a disagreement, and the reason this gate is a genuine control rather
          than a formality. Recording the dissent itself is not yet modelled: it needs a
          column on the gate row, and inventing one in the front end would put a compliance
          record somewhere it cannot be audited. Use <code>SP_REVERT_RUN</code> to clear the
          run, and raise the missing field as backend work.
        </div>
      ) : null}
    </div>
  );
}

/** POLICY_CLAUSES / verdict.clauses is a VARIANT array of clause refs. */
function clauseList(v: unknown): string[] {
  if (Array.isArray(v)) return v.map((c) => (typeof c === 'string' ? c : JSON.stringify(c)));
  return [];
}

/**
 * The variance rule's threshold lives in DEMO_CONFIG, and the fired/not-fired judgment
 * is already made server-side: ROUTE_OUTCOME 'FLAGGED' IS the outcome of this rule. So
 * this reads the outcome rather than re-deriving it against a threshold copied into
 * the browser -- a duplicated threshold is a threshold that will drift.
 */
function varianceFired(record: ApplicationRecord | null): boolean {
  return record?.ROUTE_OUTCOME === 'FLAGGED';
}

function fmtMoney(v: number | null | undefined): string {
  if (v == null) return '—';
  return `$${Number(v).toLocaleString('en-AU')}`;
}

/**
 * INCOME_VARIANCE_PCT is a FRACTION despite the column name: 0.185 means 18.5%, and
 * the DEMO_CONFIG threshold it is measured against is 0.05 for 5%. Printing the raw
 * value with a percent sign would present an 18.5% income discrepancy as 0.2% -- on
 * the one screen whose entire purpose is letting a human disagree with the assessment.
 */
function fmtVariance(v: number): string {
  return `${(Number(v) * 100).toFixed(1)}%`;
}

/**
 * EXTRACTED is the raw AI_EXTRACT response envelope, so 'None' appears as a literal
 * string rather than as NULL. Values pulled out of it go through the shared
 * cleanExtracted from lib/types -- there was previously a second local copy of that
 * rule here, and a comment claiming this function called the shared one when it did not.
 */
function summariseExtract(d: DocumentRow): string {
  const e = d.EXTRACTED;
  if (!e) return d.EXTRACT_ERROR ? 'extraction failed' : 'not extracted';

  const interesting = ['annual_income', 'employer', 'purchase_price', 'gross_income'];
  const parts: string[] = [];
  for (const [k, v] of Object.entries(e)) {
    const s = cleanExtracted(v);
    if (s && (interesting.includes(k) || parts.length < 2)) parts.push(`${k}: ${s}`);
  }
  return parts.length ? parts.slice(0, 3).join(' · ') : 'no fields extracted';
}
