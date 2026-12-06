import { NextResponse } from 'next/server';
import { callProcedure, query } from '@/lib/snowflake';
import { SEED_SET, planRun, isSeedSubmission } from '@/lib/demoScript';
import type { FixtureRow, RunSummary } from '@/lib/types';

/**
 * Demo-level actions: the compound operations a presenter needs, which are not single
 * procedure calls.
 *
 *   preseed        run the four branch-representative submissions, so the portfolio shows
 *                  all four router outcomes
 *   resetToStart   revert only the runs outside the seed set — seconds, keeps history
 *   runBeat        start the submissions a beat calls for
 *
 * Full reset stays on /api/reset because it is a single call to SP_RESET_RUNS.
 */

type Action = 'preseed' | 'resetToStart' | 'runNow';

async function pool(): Promise<FixtureRow[]> {
  return query<FixtureRow>(
    `SELECT FIXTURE_ID, STATUS, EXPECTED_OUTCOME, APPLICANT_NAME, EMPLOYER,
            PROPERTY_ADDRESS, DECLARED_ANNUAL_INCOME, DECLARED_PURCHASE_PRICE,
            DOCUMENT_COUNT, DOCUMENT_TYPES
       FROM FIXTURE ORDER BY FIXTURE_ID`,
  );
}

export async function POST(req: Request) {
  let body: { action?: Action; mode?: string; count?: number };
  try {
    body = await req.json();
  } catch {
    body = {};
  }

  try {
    switch (body.action) {
      case 'preseed':
        return NextResponse.json(await preseed());
      case 'resetToStart':
        return NextResponse.json(await resetToStart());
      case 'runNow':
        return NextResponse.json(
          await runNow(body.mode === 'GATED' ? 'GATED' : 'AUTONOMOUS', body.count === 2 ? 2 : 1),
        );
      default:
        return NextResponse.json({ error: `Unknown action: ${body.action}` }, { status: 400 });
    }
  } catch (e) {
    return NextResponse.json(
      { error: e instanceof Error ? e.message : String(e) },
      { status: 500 },
    );
  }
}

/**
 * Start the seed set autonomously.
 *
 * Always AUTONOMOUS: a GATED seed run would park at act 4 and never finish unattended,
 * leaving the portfolio permanently incomplete.
 *
 * These are started, not awaited. SP_PROCESS_SUBMISSIONS walks pending runs serially in a
 * single task execution, so the four proceed one after another — roughly 6-15 minutes
 * depending on the AI_EXTRACT tail. The caller polls the run list to watch them land.
 */
async function preseed() {
  const fixtures = await pool();
  const started: unknown[] = [];
  const skipped: { fixtureId: string; reason: string }[] = [];

  for (const id of SEED_SET) {
    const f = fixtures.find((x) => x.FIXTURE_ID === id);
    if (!f) {
      skipped.push({ fixtureId: id, reason: 'not in the pool' });
      continue;
    }
    if (f.STATUS !== 'AVAILABLE') {
      skipped.push({ fixtureId: id, reason: `already ${f.STATUS}` });
      continue;
    }
    const out = await callProcedure('SP_START_RUN', [id, 'AUTONOMOUS']);
    if (out.ok) started.push(out.result);
    else skipped.push({ fixtureId: id, reason: out.error });
  }

  return {
    action: 'preseed',
    started: started.length,
    runs: started,
    skipped,
    note:
      'Submissions queue and are processed one at a time by a single task execution, so ' +
      'expect roughly 6-15 minutes for four. The run list fills in as each completes.',
  };
}

/**
 * Revert every run whose submission is outside the seed set.
 *
 * This is the fast demo reset: it returns the demo submissions to AVAILABLE and leaves the
 * pre-seeded history and its portfolio intact.
 *
 * A RUNNING run cannot be reverted — SP_REVERT_RUN refuses by design (R17), because
 * deleting rows from under a live task orphans it. A STALLED act still reads RUNNING, so
 * it refuses there too. Those are reported rather than forced; full reset is the escape
 * hatch. Reporting the refusal is the honest outcome: the run really is still live.
 */
async function resetToStart() {
  const runs = await query<RunSummary>(
    `SELECT RUN_ID, FIXTURE_ID, STATUS FROM V_RUN_SUMMARY ORDER BY STARTED_AT DESC`,
  );

  const targets = runs.filter((r) => !isSeedSubmission(r.FIXTURE_ID));
  const reverted: string[] = [];
  const refused: { runId: string; reason: string }[] = [];

  for (const r of targets) {
    const out = await callProcedure('SP_REVERT_RUN', [r.RUN_ID]);
    if (out.ok) {
      const result = out.result as { reverted?: boolean; reason?: string } | null;
      if (result?.reverted) reverted.push(r.RUN_ID);
      else refused.push({ runId: r.RUN_ID, reason: result?.reason ?? `status ${r.STATUS}` });
    } else {
      refused.push({ runId: r.RUN_ID, reason: out.error });
    }
  }

  return {
    action: 'resetToStart',
    reverted,
    refused,
    seedRunsKept: runs.filter((r) => isSeedSubmission(r.FIXTURE_ID)).length,
    note: refused.length
      ? 'Runs still in flight were left alone — revert refuses on a live run by design. ' +
        'Wait for them to finish or stall, or use Full reset.'
      : 'Demo submissions returned to the pool. Pre-seeded history untouched.',
  };
}

/**
 * Start what the two switches ask for.
 *
 * The submission choice is not "next available": planRun prefers a FLAGGED submission for
 * a gated run (a gate needs a discrepancy to be a real control) and one CLEAN plus one
 * FLAGGED for a multi run (so the queue visibly routes them differently).
 */
async function runNow(mode: 'AUTONOMOUS' | 'GATED', count: 1 | 2) {
  const fixtures = await pool();
  const { chosen, exact } = planRun(mode, count, fixtures);

  if (chosen.length < count) {
    return {
      error:
        `Need ${count} submission(s) but only ${chosen.length} available outside the seed ` +
        'set. Use Reset to start on the Setup tab to return them.',
    };
  }

  const started: unknown[] = [];
  for (const f of chosen) {
    const out = await callProcedure('SP_START_RUN', [f.FIXTURE_ID, mode]);
    if (!out.ok) return { error: out.error, startedBefore: started };
    started.push(out.result);
  }

  return {
    action: 'runNow',
    mode,
    count,
    exact,
    submissions: chosen.map((f) => ({
      fixtureId: f.FIXTURE_ID,
      applicant: f.APPLICANT_NAME,
      expected: f.EXPECTED_OUTCOME,
    })),
    runs: started,
    note: buildNote(mode, count, exact),
  };
}

function buildNote(mode: 'AUTONOMOUS' | 'GATED', count: number, exact: boolean): string | null {
  const parts: string[] = [];

  if (!exact) {
    parts.push(
      'The preferred submission type was unavailable, so a different one was used — the ' +
        'run will still work but may not show the outcome you intended.',
    );
  }

  // Submissions are consumed by a single task execution that walks them serially, so a
  // multi run genuinely queues rather than running in parallel. Worth stating, because it
  // is the honest behaviour and it is also the point of the multi demo.
  if (count > 1) {
    parts.push(
      'Both submissions are queued and drain one at a time through a single task ' +
        'execution — that serialisation is real, not staged.',
    );
  }

  if (mode === 'GATED' && count > 1) {
    parts.push(
      'Two gated runs will each park at their own gates, so you will have more than one ' +
        'approval waiting. Gated plus single is usually the clearer story.',
    );
  }

  return parts.length ? parts.join(' ') : null;
}
