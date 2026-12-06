import { NextResponse } from 'next/server';
import { callProcedure } from '@/lib/snowflake';

/**
 * Revert a run.
 *
 * SP_REVERT_RUN refuses while the run is RUNNING (R17) and returns the fixture to
 * AVAILABLE otherwise. Its refusal is surfaced verbatim: "it refused because the run
 * is still going" is the correct thing for the operator to read, and translating it
 * into a generic failure would hide a working safeguard.
 *
 * Staged documents are deliberately left behind -- REMOVE cannot run inside a
 * stored procedure, and run-scoped prefixes make the leftovers inert (R15).
 */
type Params = { params: Promise<{ id: string }> };

export async function POST(_req: Request, { params }: Params) {
  const { id } = await params;
  const outcome = await callProcedure('SP_REVERT_RUN', [id]);
  if (!outcome.ok) {
    return NextResponse.json({ error: outcome.error }, { status: 400 });
  }
  return NextResponse.json(outcome.result);
}
