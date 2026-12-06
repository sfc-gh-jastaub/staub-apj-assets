'use client';

import type { RunSummary } from '@/lib/types';
import { ROUTE_ORDER, isSeedSubmission } from '@/lib/demoScript';

/**
 * Every run, grouped by router branch.
 *
 * This is where the deterministic-routing claim becomes visible. Clicking through four
 * runs one at a time and narrating "and that one came out INCOMPLETE" asks the audience to
 * hold four things in their head. Seeing all four outcomes at once, each with expected
 * matching actual, makes the point in one glance.
 *
 * Groups are ordered as R7 evaluates them — INCOMPLETE and EXTRACTION_FAILED first —
 * because that ordering is itself load-bearing: presence is checked before field absence,
 * and reversing them would make INCOMPLETE unreachable. The two terminating branches sit
 * at the top where they read as "the router refused to assess an unusable file, and spent
 * nothing on inference", which is the rigour argument rather than a failure story.
 */
export function PortfolioTable({
  runs,
  selectedRunId,
  onSelect,
}: {
  runs: RunSummary[];
  selectedRunId: string | null;
  onSelect: (runId: string, live: boolean) => void;
}) {
  const grouped = ROUTE_ORDER.map((outcome) => ({
    outcome,
    runs: runs.filter((r) => r.ROUTE_OUTCOME === outcome),
  }));

  // A run that has not reached act 3 yet has no route outcome. It still belongs on screen.
  const unrouted = runs.filter((r) => !r.ROUTE_OUTCOME);

  return (
    <div>
      {grouped.map((g) => (
        <div key={g.outcome} style={{ marginBottom: 14 }}>
          <div className="sep" style={{ marginBottom: 6 }}>
            {g.outcome.replace(/_/g, ' ')} · {g.runs.length}
            {g.outcome === 'INCOMPLETE' || g.outcome === 'EXTRACTION_FAILED' ? (
              <span style={{ textTransform: 'none', letterSpacing: 0, marginLeft: 8 }}>
                {/* Verified on R20260819035011_f07: acts 1, 2, 3 and 6 are DONE and acts 4
                    and 5 have no row at all. So the run did not "terminate" -- it skipped
                    both agents and still closed the governed record, which is the stronger
                    claim and also why the count reads 4 of 6 rather than 3. */}
                acts 4 and 5 skipped — no agent invoked, record still closed
              </span>
            ) : null}
          </div>
          {g.runs.length === 0 ? (
            <div className="empty">none</div>
          ) : (
            g.runs.map((r) => (
              <Row
                key={r.RUN_ID}
                run={r}
                selected={selectedRunId === r.RUN_ID}
                onSelect={onSelect}
              />
            ))
          )}
        </div>
      ))}

      {unrouted.length ? (
        <div>
          <div className="sep" style={{ marginBottom: 6 }}>
            not yet routed · {unrouted.length}
          </div>
          {unrouted.map((r) => (
            <Row key={r.RUN_ID} run={r} selected={selectedRunId === r.RUN_ID} onSelect={onSelect} />
          ))}
        </div>
      ) : null}
    </div>
  );
}

function Row({
  run,
  selected,
  onSelect,
}: {
  run: RunSummary;
  selected: boolean;
  onSelect: (runId: string, live: boolean) => void;
}) {
  const mismatch =
    run.EXPECTED_OUTCOME && run.ROUTE_OUTCOME && run.EXPECTED_OUTCOME !== run.ROUTE_OUTCOME;

  return (
    <button
      className={`runrow${selected ? ' selected' : ''}`}
      onClick={() => onSelect(run.RUN_ID, run.STATUS === 'RUNNING')}
    >
      <span>
        <span style={{ fontSize: 13 }}>{run.APPLICANT_NAME ?? run.FIXTURE_ID}</span>{' '}
        {isSeedSubmission(run.FIXTURE_ID) ? (
          <span className="kind" title="Pre-seeded history — kept by Reset to start">
            seed
          </span>
        ) : null}{' '}
        <span className="kind">{run.MODE}</span>
      </span>
      <span className="badge" data-status={run.STATUS}>
        {run.STATUS}
      </span>
      <span className="meta">
        {run.ACTS_DONE ?? 0}/{run.ACTS_TOTAL ?? 6} acts
        {mismatch ? (
          <span className="mismatch"> · expected {run.EXPECTED_OUTCOME}</span>
        ) : run.EXPECTED_OUTCOME ? (
          <span> · matched expectation</span>
        ) : null}
        {run.ELAPSED_MS ? ` · ${(run.ELAPSED_MS / 1000).toFixed(0)}s` : ''}
        {run.TOTAL_TOKENS ? ` · ${run.TOTAL_TOKENS.toLocaleString('en-AU')} tokens` : ''}
        <span className="rid" style={{ display: 'block', color: 'var(--dim)' }}>
          {run.RUN_ID}
        </span>
      </span>
    </button>
  );
}
