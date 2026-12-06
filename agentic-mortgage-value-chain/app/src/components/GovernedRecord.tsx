'use client';

import type { ReactNode } from 'react';
import type { ApplicationRecord } from '@/lib/types';
import { SampleAiLabel } from '@/lib/sample-ui';

/**
 * APPLICATION_RECORD, grouped by the act that fills each field in.
 *
 * This is the architectural claim made visible: one governed row accreting act by
 * act, rather than six disconnected steps. Empty fields are shown as empty, so the
 * audience watches them populate -- which is the point, and also why nothing here is
 * hidden until it has a value.
 */
export function GovernedRecord({ record }: { record: ApplicationRecord | null }) {
  const groups: { label: string; ai?: string; fields: [string, unknown][] }[] = [
    {
      label: 'act 1 — submission',
      fields: [
        ['app_id', record?.APP_ID],
        ['applicant', record?.APPLICANT_NAME],
        ['declared income', money(record?.DECLARED_ANNUAL_INCOME)],
        ['declared price', money(record?.DECLARED_PURCHASE_PRICE)],
      ],
    },
    {
      label: 'act 2 — extraction',
      fields: [
        ['extracted income', money(record?.EXTRACTED_ANNUAL_INCOME)],
        ['extracted employer', record?.EXTRACTED_EMPLOYER],
        ['extracted price', money(record?.EXTRACTED_PURCHASE_PRICE)],
        ['documents', docs(record)],
      ],
    },
    {
      label: 'act 3 — validate (SQL, no agent)',
      fields: [
        ['income variance', pct(record?.INCOME_VARIANCE_PCT)],
        ['completeness ok', bool(record?.COMPLETENESS_OK)],
        ['submission score', num(record?.SUBMISSION_SCORE)],
        ['route outcome', record?.ROUTE_OUTCOME],
      ],
    },
    {
      label: 'act 4 — policy agent',
      ai: 'Policy & Serviceability agent',
      fields: [
        ['policy verdict', record?.POLICY_VERDICT],
        ['clauses cited', count(record?.POLICY_CLAUSES)],
        ['confidence', num(record?.POLICY_CONFIDENCE)],
      ],
    },
    {
      label: 'act 5 — progression agent',
      ai: 'Progression agent',
      fields: [
        ['remediation actions', count(record?.REMEDIATION)],
        ['broker comms', record?.BROKER_COMMS ? 'drafted' : null],
      ],
    },
    {
      label: 'act 6 — write back',
      fields: [
        ['final decision', record?.FINAL_DECISION],
        ['closed at', shortTime(record?.CLOSED_AT)],
      ],
    },
  ];

  return (
    <div className="record">
      {groups.map((g) => (
        <Group
          key={g.label}
          label={
            g.ai ? (
              <>
                {g.label}
                <SampleAiLabel source={g.ai} edited={(record as { SAMPLE_EDITED?: boolean } | null)?.SAMPLE_EDITED} />
              </>
            ) : (
              g.label
            )
          }
          fields={g.fields}
        />
      ))}
    </div>
  );
}

function Group({ label, fields }: { label: ReactNode; fields: [string, unknown][] }) {
  return (
    <>
      <div className="sep">{label}</div>
      {fields.map(([k, v]) => {
        const filled = v != null && v !== '';
        return (
          <div key={k} style={{ display: 'contents' }}>
            <div className="k">{k}</div>
            <div className={`v ${filled ? 'filled' : 'empty'}`}>{filled ? String(v) : '—'}</div>
          </div>
        );
      })}
    </>
  );
}

function money(v: unknown): string | null {
  if (v == null) return null;
  const n = Number(v);
  return Number.isFinite(n) ? `$${n.toLocaleString('en-AU')}` : null;
}
/**
 * INCOME_VARIANCE_PCT is stored as a FRACTION despite the column name -- 0.185 means
 * 18.5%, and the threshold it is compared against (income_variance_threshold in
 * DEMO_CONFIG) is likewise 0.05 for 5%. Rendering it as-is with a percent sign would
 * report an 18.5% discrepancy as 0.2% and make a flagged application look clean.
 */
function pct(v: unknown): string | null {
  if (v == null) return null;
  const n = Number(v);
  return Number.isFinite(n) ? `${(n * 100).toFixed(1)}%` : null;
}
function num(v: unknown): string | null {
  if (v == null) return null;
  const n = Number(v);
  return Number.isFinite(n) ? String(n) : null;
}
function bool(v: unknown): string | null {
  if (v == null) return null;
  return v ? 'yes' : 'no';
}
function docs(r: ApplicationRecord | null | undefined): string | null {
  if (r?.DOCUMENTS_PRESENT == null || r?.DOCUMENTS_REQUIRED == null) return null;
  return `${r.DOCUMENTS_PRESENT} of ${r.DOCUMENTS_REQUIRED}`;
}
/** POLICY_CLAUSES and REMEDIATION are VARIANT arrays; count them without assuming shape. */
function count(v: unknown): string | null {
  if (v == null) return null;
  if (Array.isArray(v)) return `${v.length}`;
  return null;
}
function shortTime(v: unknown): string | null {
  if (!v) return null;
  return String(v).replace('T', ' ').slice(0, 19);
}
