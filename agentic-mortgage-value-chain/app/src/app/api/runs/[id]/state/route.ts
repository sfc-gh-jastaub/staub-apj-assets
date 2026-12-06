import { NextResponse } from 'next/server';
import { query, parseVariant } from '@/lib/snowflake';

/**
 * THE SINGLE POLLING ENDPOINT (spec C11).
 *
 * One request per tick returns everything the console renders for a run, and it does
 * so in ONE round trip. There is deliberately no second polling route: C11 requires
 * all console state to derive from database rows through one endpoint at a 1s
 * interval, and A17 verifies that by code review.
 *
 * WHY ONE QUERY AND NOT SIX
 * The first version issued six statements in parallel and took 1.3-2.7s warm, mostly
 * round-trip latency to a US-West account. Self-scheduling a 1s timer after a 2.7s
 * response gives an effective interval near 4s, which is not the contract and is
 * visibly laggy on a 90s run. Collapsing to a single statement that returns one JSON
 * document removes the multiplier.
 *
 * Two rules this handler exists to enforce, both of which would otherwise leak into
 * the browser:
 *
 *   1. Act status is NOT computed here or in the client. It is read from
 *      V_RUN_STATE_UI.DISPLAY_STATUS, which the database derives -- including
 *      STALLED, which comes from AGE_SECONDS vs STALL_THRESHOLD_SECONDS server-side
 *      (R21). RAW_STATUS is passed through for the inspector but never drives render.
 *   2. `pollAgain` is decided here from the run's own status, not from a client-side
 *      guess about whether anything is still moving.
 */
export const dynamic = 'force-dynamic';

type Params = { params: Promise<{ id: string }> };

/**
 * One statement, one JSON document.
 *
 * Every subquery is UNCORRELATED and aggregated once. That matters for the live
 * activity branch in particular: V_AGENT_ACTIVITY_LIVE reads the QUERY_HISTORY table
 * function, which costs ~300ms per call but re-scans per row if it is ever pulled
 * into a correlated position -- measured at ~7s when that happened during probing.
 */
const SNAPSHOT_SQL = `
SELECT OBJECT_CONSTRUCT(
  'run', (
    SELECT OBJECT_CONSTRUCT(*) FROM V_RUN_SUMMARY WHERE RUN_ID = ?
  ),
  'acts', (
    SELECT ARRAY_AGG(OBJECT_CONSTRUCT(*)) WITHIN GROUP (ORDER BY ACT_NO)
    FROM V_RUN_STATE_UI WHERE RUN_ID = ?
  ),
  'live', (
    SELECT ARRAY_AGG(OBJECT_CONSTRUCT(*)) WITHIN GROUP (ORDER BY ACT_NO, SEQ)
    FROM V_AGENT_ACTIVITY_LIVE WHERE RUN_ID = ?
  ),
  'documents', (
    SELECT ARRAY_AGG(OBJECT_CONSTRUCT(*)) WITHIN GROUP (ORDER BY DOC_TYPE)
    FROM V_DOCUMENTS_UI WHERE RUN_ID = ?
  ),
  'record', (
    SELECT OBJECT_CONSTRUCT(*) FROM APPLICATION_RECORD WHERE RUN_ID = ?
  ),
  'events', (
    SELECT ARRAY_AGG(OBJECT_CONSTRUCT(*)) WITHIN GROUP (ORDER BY SEQ)
    FROM EVENT_LOG WHERE RUN_ID = ?
  ),
  -- Is an approved gate waiting for the resume task to pick it up?
  --
  -- This is why polling must not stop on RUN.STATUS alone. SP_APPROVE_GATE writes
  -- APPROVED on the act row and returns; RUN.STATUS stays 'GATE' until the
  -- gate-resume task wakes, which is a ~30s poll cycle away. A client that stopped
  -- at the first non-RUNNING status therefore stopped watching a run that was about
  -- to continue, and the console froze on the gate screen while the backend ran the
  -- agent and parked at the next gate.
  --
  -- An 'APPROVED' status is transient by construction: SP_ACT_START flips the row to
  -- RUNNING when it picks it up (the approver is preserved separately in
  -- APPROVED_BY), so this flag clears itself once the act actually starts.
  'resume_pending', (
    SELECT COUNT(*) > 0 FROM RUN_STATE WHERE RUN_ID = ? AND STATUS = 'APPROVED'
  )
) AS SNAPSHOT
`;

export async function GET(_req: Request, { params }: Params) {
  const { id } = await params;

  try {
    // Bound as parameters, never interpolated: the id arrives from the URL.
    const rows = await query<{ SNAPSHOT: unknown }>(SNAPSHOT_SQL, [id, id, id, id, id, id, id]);
    const snap = parseVariant<{
      run: Record<string, unknown> | null;
      acts: Record<string, unknown>[] | null;
      live: Record<string, unknown>[] | null;
      documents: Record<string, unknown>[] | null;
      record: Record<string, unknown> | null;
      events: Record<string, unknown>[] | null;
      resume_pending: boolean | null;
    }>(rows[0]?.SNAPSHOT);

    if (!snap?.run) {
      return NextResponse.json({ error: `No such run: ${id}` }, { status: 404 });
    }

    const run = snap.run;
    // Polling stops on a genuinely terminal state (C11) -- but an approved gate
    // awaiting its resume task is NOT terminal, even though RUN.STATUS still reads
    // 'GATE'. Both halves of this decision stay server-side; the client only obeys.
    const resumePending = Boolean(snap.resume_pending);
    const pollAgain = String(run.STATUS ?? '') === 'RUNNING' || resumePending;

    return NextResponse.json({
      run: { ...run, ERROR_PAYLOAD: parseVariant(run.ERROR_PAYLOAD) },
      acts: (snap.acts ?? []).map((a) => ({
        ...a,
        INPUT_PAYLOAD: parseVariant(a.INPUT_PAYLOAD),
        OUTPUT_PAYLOAD: parseVariant(a.OUTPUT_PAYLOAD),
        TOOL_CALLS: parseVariant(a.TOOL_CALLS),
        RAW_RESPONSE: parseVariant(a.RAW_RESPONSE),
        // MODEL_NAMES is a plain comma-separated STRING, not JSON --
        // "cygnal-8b-ipi, claude-opus-4-8" -- so it is passed through untouched.
        // Running it through parseVariant silently nulled it and the inspector
        // showed a dash where the models should be.
      })),
      live: snap.live ?? [],
      documents: (snap.documents ?? []).map((d) => ({
        ...d,
        EXTRACTED: parseVariant(d.EXTRACTED),
      })),
      record: snap.record
        ? {
            ...snap.record,
            POLICY_CLAUSES: parseVariant(snap.record.POLICY_CLAUSES),
            REMEDIATION: parseVariant(snap.record.REMEDIATION),
          }
        : null,
      events: snap.events ?? [],
      resumePending,
      pollAgain,
    });
  } catch (e) {
    return NextResponse.json(
      { error: e instanceof Error ? e.message : String(e) },
      { status: 500 },
    );
  }
}
