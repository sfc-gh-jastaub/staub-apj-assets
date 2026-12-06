import { NextResponse } from 'next/server';
import { callProcedure } from '@/lib/snowflake';

/**
 * Approve a gate.
 *
 * The approval is a durable table write, not a client-side resume (R8/A8): this
 * writes status APPROVED and a gate-resume task consuming a stream over RUN_STATE
 * picks the run up and continues from act_no + 1. That is why the browser can be
 * closed between approving and the next act running, and why re-approving an
 * already-approved act is a no-op rather than a double-fire.
 */
type Params = { params: Promise<{ id: string }> };

export async function POST(req: Request, { params }: Params) {
  const { id } = await params;

  let body: { actNo?: number; approvedBy?: string };
  try {
    body = await req.json();
  } catch {
    body = {};
  }

  if (typeof body.actNo !== 'number') {
    return NextResponse.json({ error: 'actNo is required' }, { status: 400 });
  }

  const approvedBy = body.approvedBy?.trim() || 'console';
  const outcome = await callProcedure('SP_APPROVE_GATE', [id, body.actNo, approvedBy]);
  if (!outcome.ok) {
    return NextResponse.json({ error: outcome.error }, { status: 400 });
  }
  return NextResponse.json(outcome.result);
}
