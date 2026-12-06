'use client';

import type { ActCatalogRow, ActRow } from '@/lib/types';

/**
 * The six-act rail.
 *
 * Every status shown here is DISPLAY_STATUS straight from V_RUN_STATE_UI. Nothing on
 * this component derives, infers or animates a status from timings (C11/R11/R21) --
 * including STALLED, which the database computes from AGE_SECONDS against
 * STALL_THRESHOLD_SECONDS. The pulse on a RUNNING badge is styling applied to a
 * server-supplied status, not a status of its own.
 *
 * With no run selected the rail renders from V_ACT_CATALOG, because RUN_STATE rows do
 * not pre-exist for acts not yet reached (C12) and the sequence must still come from
 * the backend rather than a hardcoded array.
 */
export function ActRail({
  catalog,
  acts,
  selectedAct,
  onSelect,
}: {
  catalog: ActCatalogRow[];
  acts: ActRow[];
  selectedAct: number | null;
  onSelect: (actNo: number) => void;
}) {
  const byNo = new Map(acts.map((a) => [a.ACT_NO, a]));

  const rows = catalog.map((c) => {
    const act = byNo.get(c.ACT_NO);
    return {
      actNo: c.ACT_NO,
      name: act?.ACT_NAME ?? c.ACT_NAME,
      kind: act?.ACT_KIND ?? c.ACT_KIND,
      description: act?.ACT_DESCRIPTION ?? c.DESCRIPTION,
      status: act?.DISPLAY_STATUS ?? 'PENDING',
      elapsedMs: act?.ELAPSED_MS ?? null,
      ageSeconds: act?.AGE_SECONDS ?? null,
      isAgent: c.IS_AGENT_ACT,
    };
  });

  return (
    <div className="rail">
      {rows.map((r) => (
        <button
          key={r.actNo}
          className={`act${selectedAct === r.actNo ? ' selected' : ''}`}
          data-status={r.status}
          onClick={() => onSelect(r.actNo)}
        >
          <span className="no">{r.actNo}</span>
          <span>
            <span className="name">{r.name}</span>{' '}
            <span className={`kind${r.isAgent ? ' agent' : ''}`}>{r.kind}</span>
            {r.description ? <div className="desc">{r.description}</div> : null}
          </span>
          <span style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
            <span className="elapsed">{formatElapsed(r.status, r.elapsedMs, r.ageSeconds)}</span>
            <span className="badge" data-status={r.status}>
              {r.status}
            </span>
          </span>
        </button>
      ))}
    </div>
  );
}

/**
 * A finished act shows its measured duration; an act still going shows how long it
 * has been going, which the view supplies as AGE_SECONDS. Both numbers come from the
 * database -- the browser never starts its own timer, because a client-side clock is
 * exactly how a killed task ends up looking like healthy progress.
 */
function formatElapsed(status: string, elapsedMs: number | null, ageSeconds: number | null): string {
  if (status === 'RUNNING' || status === 'STALLED') {
    return ageSeconds == null ? '' : `${Math.round(ageSeconds)}s`;
  }
  if (elapsedMs == null) return '';
  return elapsedMs < 1000 ? `${elapsedMs}ms` : `${(elapsedMs / 1000).toFixed(1)}s`;
}
