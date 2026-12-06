'use client';

import { useState } from 'react';
import type { DocumentRow, FixtureRow } from '@/lib/types';
import { assetUrl } from '@/lib/sample';

/**
 * The scenario, before anything runs.
 *
 * The demo's story starts before act 1: three documents arrived from a broker, and that
 * arrival is what wakes the pipeline. Without this panel the presenter has to describe
 * that from memory while looking at an empty rail.
 *
 * Documents are streamed from the Snowflake stage through /api/documents. Pre-run they
 * come from FIXTURE_LIBRARY; for a run that has happened they come from that run's own
 * prefix, so what is on screen is the file that actually triggered it.
 *
 * The expected outcome is shown deliberately. Saying "this should come out FLAGGED, let's
 * see" before pressing start turns the run into a prediction the audience can check,
 * rather than a black box producing an unfalsifiable answer.
 */
export function SubmissionCard({
  submission,
  runId,
  documents,
  onRevert,
  busy,
}: {
  submission: FixtureRow;
  /** When set, documents resolve from this run's stage prefix instead of the library. */
  runId?: string | null;
  /** Per-document extraction detail, once a run exists. */
  documents?: DocumentRow[];
  onRevert?: () => void;
  busy?: boolean;
}) {
  const [open, setOpen] = useState<string | null>(null);

  const docTypes = (submission.DOCUMENT_TYPES ?? '')
    .split(',')
    .map((d) => d.trim())
    .filter(Boolean);

  const docUrl = (doc: string) =>
    assetUrl(
      runId
        ? `/api/documents?stage=drop&runId=${encodeURIComponent(runId)}&doc=${encodeURIComponent(doc)}`
        : `/api/documents?stage=library&fixture=${encodeURIComponent(submission.FIXTURE_ID)}&doc=${encodeURIComponent(doc)}`,
      'pdf',
    );

  const byType = new Map((documents ?? []).map((d) => [d.DOC_TYPE, d]));

  return (
    <div className="panel">
      <h2>
        Incoming submission
        <span style={{ float: 'right', fontWeight: 400, textTransform: 'none' }}>
          <span className="mono" style={{ color: 'var(--dim)' }}>
            {submission.FIXTURE_ID}
          </span>
          {onRevert ? (
            <button
              onClick={onRevert}
              disabled={busy}
              style={{ marginLeft: 10, padding: '3px 9px', fontSize: 12 }}
            >
              Return to pool
            </button>
          ) : null}
        </span>
      </h2>

      <div style={{ display: 'flex', gap: 26, flexWrap: 'wrap', marginBottom: 14 }}>
        <div>
          <div style={{ fontSize: 19, fontWeight: 500 }}>{submission.APPLICANT_NAME}</div>
          <div style={{ color: 'var(--muted)', fontSize: 12.5 }}>{submission.EMPLOYER}</div>
          <div style={{ color: 'var(--muted)', fontSize: 12.5 }}>
            {submission.PROPERTY_ADDRESS}
          </div>
        </div>
        <div className="evidence" style={{ flex: 1, minWidth: 260 }}>
          <div className="card">
            <div className="lbl">declared income</div>
            <div className="big">{money(submission.DECLARED_ANNUAL_INCOME)}</div>
            <div className="prov">as stated on the application</div>
          </div>
          <div className="card">
            <div className="lbl">purchase price</div>
            <div className="big">{money(submission.DECLARED_PURCHASE_PRICE)}</div>
          </div>
        </div>
      </div>

      <div className="lbl" style={{ color: 'var(--muted)', fontSize: 11, marginBottom: 6 }}>
        DOCUMENTS ON THE STAGE — {docTypes.length} of {submission.DOCUMENT_COUNT ?? docTypes.length}
        {runId ? ' (from this run\u2019s own prefix)' : ' (not yet submitted)'}
      </div>

      <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 10 }}>
        {docTypes.map((doc) => {
          const d = byType.get(doc);
          const isOpen = open === doc;
          return (
            <button
              key={doc}
              onClick={() => setOpen(isOpen ? null : doc)}
              className="act"
              style={{
                display: 'block',
                width: 'auto',
                borderLeftColor: isOpen ? 'var(--running)' : 'var(--line)',
                padding: '9px 13px',
              }}
            >
              <span style={{ fontSize: 12.5 }}>{doc.replace(/_/g, ' ')}</span>
              <div style={{ color: 'var(--dim)', fontSize: 11 }}>
                {isOpen ? 'hide' : 'open PDF'}
                {/* Provenance verbatim (C15) once a run exists. Never reworded. */}
                {d?.PROVENANCE_LABEL ? ` · ${d.PROVENANCE_LABEL}` : ''}
              </div>
              {d?.LIVE_CALL_FELL_BACK ? (
                <div style={{ color: 'var(--gate)', fontSize: 11 }}>
                  live call attempted, did not return
                </div>
              ) : null}
            </button>
          );
        })}
      </div>

      {open ? (
        <div style={{ border: '1px solid var(--line)', borderRadius: 7, overflow: 'hidden' }}>
          <object data={docUrl(open)} type="application/pdf" width="100%" height="520">
            {/* Fallback: some browsers refuse to embed. The link still proves the file. */}
            <div className="note" style={{ margin: 12 }}>
              This browser will not embed the PDF.{' '}
              <a href={docUrl(open)} target="_blank" rel="noreferrer" style={{ color: 'var(--running)' }}>
                Open {open.replace(/_/g, ' ')} in a new tab
              </a>
              .
            </div>
          </object>
        </div>
      ) : null}

      <div className="note" style={{ marginTop: 10 }}>
        <strong>Expected outcome: {submission.EXPECTED_OUTCOME}.</strong> Stated up front so
        the run is a prediction you can check, not a black box. Nothing about this
        expectation is given to the pipeline — the route is computed by SQL from what the
        model actually extracts.
      </div>
    </div>
  );
}

function money(v: number | null): string {
  if (v == null) return '—';
  return `$${Number(v).toLocaleString('en-AU')}`;
}
