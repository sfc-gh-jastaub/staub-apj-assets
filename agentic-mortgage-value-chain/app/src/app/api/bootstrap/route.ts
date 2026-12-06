import { NextResponse } from 'next/server';
import { query } from '@/lib/snowflake';

/**
 * Loaded once when the console opens: the act sequence, the fixture pool and the
 * run history. None of it changes during a run, so it is deliberately NOT part of
 * the 1s poll.
 */
export const dynamic = 'force-dynamic';

export async function GET() {
  try {
    const [acts, fixtures, runs, config, stats] = await Promise.all([
      query(`SELECT ACT_NO, ACT_KIND, ACT_NAME, DESCRIPTION, IS_AGENT_ACT
               FROM V_ACT_CATALOG ORDER BY ACT_NO`),
      query(`SELECT FIXTURE_ID, STATUS, EXPECTED_OUTCOME, APPLICANT_NAME, EMPLOYER,
                    PROPERTY_ADDRESS, DECLARED_ANNUAL_INCOME, DECLARED_PURCHASE_PRICE,
                    DOCUMENT_COUNT, DOCUMENT_TYPES
               FROM FIXTURE ORDER BY FIXTURE_ID`),
      query(`SELECT RUN_ID, FIXTURE_ID, APPLICANT_NAME, EXPECTED_OUTCOME, MODE,
                    STATUS, ROUTE_OUTCOME, STARTED_AT, FINISHED_AT, ELAPSED_MS,
                    ACTS_DONE, ACTS_TOTAL, GATES_OPEN, TOTAL_TOKENS, TOTAL_AGENT_MS
               FROM V_RUN_SUMMARY ORDER BY STARTED_AT DESC`),
      // The gate must show the threshold a rule was measured against, or a reviewer
      // cannot judge whether they would disagree with it. Read from DEMO_CONFIG rather
      // than hardcoded in the client: a duplicated threshold is a threshold that drifts.
      query(`SELECT CONFIG_KEY, CONFIG_VALUE, DESCRIPTION FROM DEMO_CONFIG`),
      // Corpus sizes for the architecture diagram. Counted rather than written into the
      // component, for the same reason: a number typed into a diagram is a number that
      // will be wrong the first time the corpus changes.
      query(`SELECT
               (SELECT COUNT(*) FROM POLICY_CLAUSE WHERE IS_ACTIVE)        AS POLICY_CLAUSES,
               (SELECT COUNT(DISTINCT CATEGORY) FROM POLICY_CLAUSE
                 WHERE IS_ACTIVE)                                          AS POLICY_CATEGORIES,
               (SELECT COUNT(*) FROM REMEDIATION_ACTION)                   AS REMEDIATION_ACTIONS,
               (SELECT COUNT(DISTINCT ROUTE_OUTCOME) FROM REMEDIATION_ACTION) AS REMEDIATION_OUTCOMES`),
    ]);
    return NextResponse.json({ acts, fixtures, runs, config, stats: stats[0] ?? null });
  } catch (e) {
    return NextResponse.json(
      { error: e instanceof Error ? e.message : String(e) },
      { status: 500 },
    );
  }
}
