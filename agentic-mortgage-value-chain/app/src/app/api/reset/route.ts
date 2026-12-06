import { NextResponse } from 'next/server';
import { callProcedure } from '@/lib/snowflake';

/**
 * Reset all runs.
 *
 * The zero-argument form refuses if a run is live. `force: true` calls the overload
 * that proceeds anyway -- Snowflake SQL procedures have no default argument values,
 * so this is two overloads rather than one optional flag.
 *
 * Destructive: this deletes the seeded run history, which R18 requires to be real
 * pipeline runs. Rebuilding it means re-running six fixtures, so the UI asks first.
 */
export async function POST(req: Request) {
  let body: { force?: boolean };
  try {
    body = await req.json();
  } catch {
    body = {};
  }

  const outcome = body.force
    ? await callProcedure('SP_RESET_RUNS', [true])
    : await callProcedure('SP_RESET_RUNS', []);

  if (!outcome.ok) {
    return NextResponse.json({ error: outcome.error }, { status: 400 });
  }
  return NextResponse.json(outcome.result);
}
