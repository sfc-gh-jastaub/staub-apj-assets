import { NextResponse } from 'next/server';
import { callProcedure } from '@/lib/snowflake';

/**
 * Start a run.
 *
 * `fixtureId` may be null, in which case SP_START_RUN auto-claims the next
 * AVAILABLE fixture via the atomic conditional update required by R13. A claim that
 * affects zero rows fails the start rather than proceeding, so a contended fixture
 * cannot produce two runs.
 */
export async function POST(req: Request) {
  let body: { fixtureId?: string | null; mode?: string };
  try {
    body = await req.json();
  } catch {
    body = {};
  }

  const fixtureId = body.fixtureId ?? null;
  const mode = body.mode === 'GATED' ? 'GATED' : 'AUTONOMOUS';

  const outcome = await callProcedure('SP_START_RUN', [fixtureId, mode]);
  if (!outcome.ok) {
    return NextResponse.json({ error: outcome.error }, { status: 400 });
  }
  return NextResponse.json(outcome.result);
}
