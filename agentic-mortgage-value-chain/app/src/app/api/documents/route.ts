import { NextResponse } from 'next/server';
import { query } from '@/lib/snowflake';

/**
 * Streams a submission document.
 *
 * The bytes come from the Snowflake stage, not from the local fixtures directory, so what
 * is on screen is genuinely the staged artefact — for a completed run, literally the file
 * that triggered it. Verified: GET_PRESIGNED_URL on the SNOWFLAKE_SSE stage returns a
 * readable PDF (%PDF-1.3), because SSE decrypts on read.
 *
 * The presigned URL is resolved and consumed SERVER-side and never reaches the browser.
 * It is a bearer credential for the duration of its life, and putting one in the DOM would
 * hand out time-limited read access to a stage path — a needless erosion of C10 for no
 * gain, since the proxy costs one hop.
 *
 * Two stages, deliberately:
 *   library  @FIXTURE_LIBRARY at <fixture>/<doc>.pdf — the submission before it is run
 *   drop     @BROKER_DROP at runs/<run_id>/<doc>.pdf — the documents of an actual run
 */
export const dynamic = 'force-dynamic';

/** Whitelist. The doc name reaches a stage path, so it is never taken on trust. */
const DOC_TYPES = ['payslip', 'bank_statement', 'contract_of_sale'] as const;

const FIXTURE_RE = /^f\d{2}$/;
const RUN_RE = /^R\d{14}_f\d{2}$/;

export async function GET(req: Request) {
  const url = new URL(req.url);
  const stage = url.searchParams.get('stage');
  const doc = url.searchParams.get('doc');
  const fixture = url.searchParams.get('fixture');
  const runId = url.searchParams.get('runId');

  if (!doc || !(DOC_TYPES as readonly string[]).includes(doc)) {
    return NextResponse.json(
      { error: `doc must be one of: ${DOC_TYPES.join(', ')}` },
      { status: 400 },
    );
  }

  let stageName: string;
  let path: string;

  if (stage === 'library') {
    if (!fixture || !FIXTURE_RE.test(fixture)) {
      return NextResponse.json({ error: 'fixture must look like f01' }, { status: 400 });
    }
    stageName = 'MORTGAGE_DEMO.CORE.FIXTURE_LIBRARY';
    path = `${fixture}/${doc}.pdf`;
  } else if (stage === 'drop') {
    if (!runId || !RUN_RE.test(runId)) {
      return NextResponse.json({ error: 'runId must look like R20260819041643_f03' }, { status: 400 });
    }
    stageName = 'MORTGAGE_DEMO.CORE.BROKER_DROP';
    path = `runs/${runId}/${doc}.pdf`;
  } else {
    return NextResponse.json({ error: "stage must be 'library' or 'drop'" }, { status: 400 });
  }

  try {
    // GET_PRESIGNED_URL requires LITERAL arguments: a bound path fails with
    // "Argument 2 to function 'GET_PRESIGNED_URL' cannot be null or empty", the same
    // constraint class as COPY FILES and SEARCH_PREVIEW. So the path must be interpolated.
    //
    // That is safe here only because every component is validated against a closed set
    // before this point: `doc` is whitelisted against a fixed array, `fixture` matches
    // /^f\d{2}$/ and `runId` matches /^R\d{14}_f\d{2}$/. None of those alphabets can
    // contain a quote, a backslash or a path separator, so no input can terminate the
    // literal or escape the prefix. Loosening any of those three checks reopens an
    // injection path — they are load-bearing, not cosmetic.
    const rows = await query<{ U: string }>(
      `SELECT GET_PRESIGNED_URL(@${stageName}, '${path}', 3600) AS U`,
    );
    const signed = rows[0]?.U;
    if (!signed) {
      return NextResponse.json({ error: `No such document: ${path}` }, { status: 404 });
    }

    const upstream = await fetch(signed);
    if (!upstream.ok) {
      // Most likely the file is genuinely absent from the stage (a reverted run leaves its
      // prefix, but a never-run submission has no run prefix at all).
      return NextResponse.json(
        { error: `Stage returned ${upstream.status} for ${path}` },
        { status: 404 },
      );
    }

    const bytes = await upstream.arrayBuffer();
    return new NextResponse(bytes, {
      headers: {
        'content-type': 'application/pdf',
        'content-disposition': `inline; filename="${doc}.pdf"`,
        // The underlying object is immutable per run, but a presigned URL expires, so the
        // proxy response is not cached beyond the browsing session.
        'cache-control': 'private, max-age=300',
      },
    });
  } catch (e) {
    return NextResponse.json(
      { error: e instanceof Error ? e.message : String(e) },
      { status: 500 },
    );
  }
}
