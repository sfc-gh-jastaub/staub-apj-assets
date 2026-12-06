import type { FixtureRow, RunSummary } from './types';

/**
 * THE DEMO SCRIPT.
 *
 * The one place the demo's shape is defined. Everything the control surface shows —
 * button labels, which submission each beat claims, what "reset to start" preserves,
 * whether the demo is ready to run — derives from here.
 *
 * Two rules this file exists to enforce:
 *
 * 1. **Beats select by RULE, never by hardcoded id.** A button labelled
 *    "Run Daniel Okafor" must actually run Daniel Okafor. If beat 2 hardcoded `f04` and
 *    `f04` had been consumed, the label would lie or the button would dead-end. Selecting
 *    "the first available submission whose expected outcome is FLAGGED" keeps the label
 *    truthful as the pool changes.
 * 2. **The seed set is membership, not a schema change.** No column marks a run as
 *    pre-seeded, so "reset to start" is defined as "revert every run whose submission is
 *    outside the seed set". Declaring that set here avoids touching RUN.
 */

/** Router outcomes, in the order R7 evaluates them (presence before field absence). */
export const ROUTE_ORDER = ['INCOMPLETE', 'EXTRACTION_FAILED', 'FLAGGED', 'CLEAN'] as const;
export type RouteOutcome = (typeof ROUTE_ORDER)[number];

/**
 * Submissions reserved for pre-seeded history — one per router branch, so the portfolio
 * table shows all four outcomes without any of them being spent live.
 *
 * INCOMPLETE and EXTRACTION_FAILED are single-instance in the pool, which is the reason
 * they are reserved rather than demonstrated: they are the "the router refused to assess
 * an unusable file, and spent nothing on inference" evidence, and that reads better as a
 * row in a table than as a live beat that looks like a failure.
 */
export const SEED_SET = ['f01', 'f05', 'f07', 'f08'] as const;

export function isSeedSubmission(fixtureId: string | null | undefined): boolean {
  return fixtureId != null && (SEED_SET as readonly string[]).includes(fixtureId);
}

/**
 * Submissions a full demo consumes: autonomous single (1) + gated single (1) + multi (2).
 * With four reserved for seeded history, an eight-submission pool covers exactly one full
 * demo — which is why Reset to start exists rather than a larger pool.
 */
export const DEMO_SUBMISSIONS_NEEDED = 4;

export interface Beat {
  id: 'solo' | 'gated' | 'queue';
  /** Ordinal shown to the presenter. */
  n: number;
  title: string;
  /** What this beat is meant to prove — shown as the button's subtitle. */
  proves: string;
  mode: 'AUTONOMOUS' | 'GATED';
  /** How many submissions this beat claims. */
  count: number;
  /** Preferred expected outcomes, most preferred first. */
  prefer: RouteOutcome[];
}

/**
 * Choose the submissions a beat would claim right now.
 *
 * Never returns a seed-set submission: those are reserved for history. Falls back to any
 * available non-seed submission if the preferred outcome is exhausted, so a beat degrades
 * to "still runnable, different outcome" rather than to a dead button — but the caller is
 * told, via `exact`, whether it got what the beat wanted.
 *
 * `alreadyClaimed` excludes submissions another beat has been allocated. Without it every
 * beat resolves independently against the same pool and they all pick the same first
 * available submission — which showed up as three buttons naming two people, beat 3
 * claiming to re-run what beats 1 and 2 had already consumed. Prefer `planRun`, which
 * resolves what the two switches would start.
 */
export function selectForBeat(
  beat: Beat,
  fixtures: FixtureRow[],
  alreadyClaimed: ReadonlySet<string> = new Set(),
): { chosen: FixtureRow[]; exact: boolean } {
  const pool = fixtures.filter(
    (f) =>
      f.STATUS === 'AVAILABLE' &&
      !isSeedSubmission(f.FIXTURE_ID) &&
      !alreadyClaimed.has(f.FIXTURE_ID),
  );

  const chosen: FixtureRow[] = [];
  let exact = true;

  for (let i = 0; i < beat.count; i += 1) {
    const want = beat.prefer[Math.min(i, beat.prefer.length - 1)];
    const remaining = pool.filter((f) => !chosen.includes(f));
    const match = remaining.find((f) => f.EXPECTED_OUTCOME === want);
    if (match) {
      chosen.push(match);
    } else if (remaining.length) {
      chosen.push(remaining[0]);
      exact = false;
    }
  }

  return { chosen, exact };
}

/**
 * Resolve what a Run now press would actually run, from the two switches.
 *
 * The switches are deliberately coarse — mode and one-or-many — because that is how the
 * capability reads to an audience. The *choice of submission* still matters and is made
 * here rather than left to "next available":
 *
 *   GATED prefers a FLAGGED submission. A gate is only a real control if there is a
 *   discrepancy to weigh; approving a clean file is theatre, and an audience notices.
 *   AUTONOMOUS prefers CLEAN for a single run — the uninterrupted happy path.
 *   MULTI prefers one CLEAN and one FLAGGED, so the queue visibly routes them differently
 *   rather than looking like the same thing twice.
 */
export function planRun(
  mode: 'AUTONOMOUS' | 'GATED',
  count: 1 | 2,
  fixtures: FixtureRow[],
): { chosen: FixtureRow[]; exact: boolean; mode: 'AUTONOMOUS' | 'GATED' } {
  const prefer: RouteOutcome[] =
    count === 2 ? ['CLEAN', 'FLAGGED'] : mode === 'GATED' ? ['FLAGGED'] : ['CLEAN'];

  const synthetic: Beat = {
    id: count === 2 ? 'queue' : mode === 'GATED' ? 'gated' : 'solo',
    n: 0,
    title: '',
    proves: '',
    mode,
    count,
    prefer,
  };

  const { chosen, exact } = selectForBeat(synthetic, fixtures);
  return { chosen, exact, mode };
}

export type Readiness = {
  state: 'READY' | 'NOT_SEEDED' | 'PARTLY_CONSUMED' | 'EMPTY';
  /** One line the presenter can act on. */
  message: string;
  seededBranches: string[];
  missingBranches: string[];
  demoAvailable: number;
};

/**
 * Is the demo in a state you could walk into a room with?
 *
 * Computed from the pool and the run history, not tracked as a flag — so it cannot go
 * stale, and it tells the truth after someone has clicked around.
 */
export function assessReadiness(fixtures: FixtureRow[], runs: RunSummary[]): Readiness {
  const seededBranches = [
    ...new Set(
      runs
        .filter((r) => isSeedSubmission(r.FIXTURE_ID) && r.ROUTE_OUTCOME)
        .map((r) => r.ROUTE_OUTCOME as string),
    ),
  ];
  const missingBranches = ROUTE_ORDER.filter((b) => !seededBranches.includes(b));

  const demoAvailable = fixtures.filter(
    (f) => f.STATUS === 'AVAILABLE' && !isSeedSubmission(f.FIXTURE_ID),
  ).length;

  // How many the full demo consumes: one autonomous single, one gated single, and two for
  // the multi run. Four, which is exactly the non-seed half of an eight-submission pool.
  const needed = DEMO_SUBMISSIONS_NEEDED;

  if (demoAvailable === 0 && !seededBranches.length) {
    return {
      state: 'EMPTY',
      message: 'Nothing seeded and no submissions available. Full reset, then pre-seed.',
      seededBranches,
      missingBranches,
      demoAvailable,
    };
  }

  if (missingBranches.length) {
    return {
      state: 'NOT_SEEDED',
      message:
        `History is missing ${missingBranches.join(', ')}. Pre-seed to fill the portfolio ` +
        'with all four router outcomes.',
      seededBranches,
      missingBranches,
      demoAvailable,
    };
  }

  if (demoAvailable < needed) {
    return {
      state: 'PARTLY_CONSUMED',
      message:
        `${demoAvailable} of ${needed} demo submissions available. Reset to start to return ` +
        'them without touching seeded history.',
      seededBranches,
      missingBranches,
      demoAvailable,
    };
  }

  return {
    state: 'READY',
    message: `All four outcomes in history, ${demoAvailable} submissions ready for the three beats.`,
    seededBranches,
    missingBranches,
    demoAvailable,
  };
}
