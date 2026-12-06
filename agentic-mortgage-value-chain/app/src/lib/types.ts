/**
 * Shapes returned by the API routes. Kept in one file so the client never invents a
 * field the database does not supply.
 *
 * Note what is absent: there is no client-side act status type. Status is whatever
 * DISPLAY_STATUS says (C11), so it is a string union mirroring the database's own
 * enumeration and nothing more.
 */

/** Server-derived. STALLED is computed in SQL from AGE_SECONDS, never in the browser. */
export type DisplayStatus =
  | 'PENDING'
  | 'RUNNING'
  | 'STALLED'
  | 'GATE'
  | 'APPROVED'
  | 'DONE'
  | 'FAILED';

export interface ActRow {
  ACT_NO: number;
  ACT_KIND: string;
  ACT_NAME: string;
  ACT_DESCRIPTION: string | null;
  RAW_STATUS: string | null;
  DISPLAY_STATUS: DisplayStatus;
  IS_GATE: boolean;
  STARTED_AT: string | null;
  FINISHED_AT: string | null;
  ELAPSED_MS: number | null;
  AGE_SECONDS: number | null;
  STALL_THRESHOLD_SECONDS: number | null;
  INPUT_PAYLOAD: Record<string, unknown> | null;
  OUTPUT_PAYLOAD: Record<string, unknown> | null;
  APPROVED_AT: string | null;
  APPROVED_BY: string | null;
  AGENT_NAME: string | null;
  AGENT_VERSION: string | null;
  PROMPT: string | null;
  TOOL_CALLS: ToolCallEntry[] | null;
  RAW_RESPONSE: unknown;
  TOKENS_IN: number | null;
  TOKENS_OUT: number | null;
  LATENCY_MS: number | null;
  MODEL_NAMES: string | null;
  AGENT_IS_ERROR: boolean | null;
  AGENT_ERROR_CODE: string | null;
}

/**
 * One entry of AGENT_AUDIT.TOOL_CALLS. The array holds tool_use and tool_result as
 * SEPARATE items linked on TOOL_USE_ID -- the Policy Agent fires ~4 searches in
 * parallel and their results return OUT OF ORDER, so pairing by adjacency is wrong.
 */
export interface ToolCallEntry {
  seq?: number;
  tool_name?: string;
  tool_use_id?: string;
  tool_type?: string;
  input?: Record<string, unknown> | null;
  status?: string | null;
  result?: unknown;
}

/** A tool_use joined to its tool_result on tool_use_id. */
export interface PairedToolCall {
  toolUseId: string;
  name: string;
  type: string;
  input: Record<string, unknown> | null;
  requestSeq: number;
  resultSeq: number | null;
  status: string | null;
  result: unknown;
  /** True when the result came back in a different position than the request. */
  returnedOutOfOrder: boolean;
}

/** A row of V_AGENT_ACTIVITY_LIVE: what is observable while an agent act runs. */
export interface LiveActivityRow {
  ACT_NO: number;
  ACTIVITY_KIND: 'AGENT_CALL' | 'TOOL_CALL';
  TOOL_NAME: string | null;
  QUERY_ID: string;
  EXECUTION_STATUS: string;
  OBSERVED_START: string;
  ELAPSED_MS: number | null;
  IS_IN_FLIGHT: boolean;
  SEQ: number;
}

export interface DocumentRow {
  DOC_TYPE: string;
  RELATIVE_PATH: string | null;
  EXTRACTED: Record<string, unknown> | null;
  EXTRACT_ERROR: string | null;
  EXTRACT_SOURCE: string | null;
  EXTRACT_ATTEMPTS: number | null;
  EXTRACTED_AT: string | null;
  INFERENCE_MS: number | null;
  /** Rendered verbatim (C15). Never re-worded, never inferred in the front end. */
  PROVENANCE_LABEL: string | null;
  LIVE_CALL_FELL_BACK: boolean | null;
}

export interface ApplicationRecord {
  APP_ID: string | null;
  FIXTURE_ID: string | null;
  APPLICANT_NAME: string | null;
  DECLARED_ANNUAL_INCOME: number | null;
  DECLARED_PURCHASE_PRICE: number | null;
  EXTRACTED_ANNUAL_INCOME: number | null;
  EXTRACTED_EMPLOYER: string | null;
  EXTRACTED_PURCHASE_PRICE: number | null;
  DOCUMENTS_PRESENT: number | null;
  DOCUMENTS_REQUIRED: number | null;
  INCOME_VARIANCE_PCT: number | null;
  COMPLETENESS_OK: boolean | null;
  SUBMISSION_SCORE: number | null;
  ROUTE_OUTCOME: string | null;
  POLICY_VERDICT: string | null;
  POLICY_CLAUSES: unknown;
  POLICY_CONFIDENCE: number | null;
  REMEDIATION: unknown;
  BROKER_COMMS: string | null;
  FINAL_DECISION: string | null;
  CLOSED_AT: string | null;
}

export interface RunSummary {
  RUN_ID: string;
  FIXTURE_ID: string | null;
  APPLICANT_NAME: string | null;
  EXPECTED_OUTCOME: string | null;
  MODE: string | null;
  STATUS: string;
  ROUTE_OUTCOME: string | null;
  STARTED_AT: string | null;
  FINISHED_AT: string | null;
  ELAPSED_MS: number | null;
  ACTS_DONE: number | null;
  ACTS_TOTAL: number | null;
  GATES_OPEN: number | null;
  TOTAL_TOKENS: number | null;
  TOTAL_AGENT_MS: number | null;
  ERROR_PAYLOAD?: unknown;
}

export interface EventRow {
  SEQ: number;
  LOGGED_AT: string;
  LEVEL: string;
  ACT_NO: number | null;
  MESSAGE: string;
}

export interface ActCatalogRow {
  ACT_NO: number;
  ACT_KIND: string;
  ACT_NAME: string;
  DESCRIPTION: string | null;
  IS_AGENT_ACT: boolean;
}

export interface FixtureRow {
  FIXTURE_ID: string;
  STATUS: string;
  EXPECTED_OUTCOME: string;
  APPLICANT_NAME: string | null;
  EMPLOYER: string | null;
  PROPERTY_ADDRESS: string | null;
  DECLARED_ANNUAL_INCOME: number | null;
  DECLARED_PURCHASE_PRICE: number | null;
  DOCUMENT_COUNT: number | null;
  DOCUMENT_TYPES: string | null;
}

/** A DEMO_CONFIG row. Thresholds are read from here, never restated in the client. */
export interface ConfigRow {
  CONFIG_KEY: string;
  CONFIG_VALUE: string;
  DESCRIPTION: string | null;
}

export interface RunState {
  run: RunSummary;
  acts: ActRow[];
  live: LiveActivityRow[];
  documents: DocumentRow[];
  record: ApplicationRecord | null;
  events: EventRow[];
  /**
   * An approval has been recorded but the gate-resume task has not picked it up yet.
   * RUN.STATUS still reads 'GATE' during this window (~30s worst case), so this is
   * what distinguishes "waiting to continue" from "finished".
   */
  resumePending: boolean;
  /** Server-decided. The client does not work out whether to keep polling. */
  pollAgain: boolean;
}

export interface Bootstrap {
  acts: ActCatalogRow[];
  fixtures: FixtureRow[];
  runs: RunSummary[];
  config: ConfigRow[];
  /** Corpus sizes, counted server-side so the architecture diagram cannot drift. */
  stats: {
    POLICY_CLAUSES: number;
    POLICY_CATEGORIES: number;
    REMEDIATION_ACTIONS: number;
    REMEDIATION_OUTCOMES: number;
  } | null;
}

/**
 * Look up a DEMO_CONFIG value. Returns null rather than a default when the key is
 * absent: a silently-defaulted threshold shown next to a FIRED badge would be a
 * fabricated compliance claim.
 */
export function configValue(config: ConfigRow[] | undefined, key: string): string | null {
  return config?.find((c) => c.CONFIG_KEY === key)?.CONFIG_VALUE ?? null;
}

/**
 * Pair tool_use items to their tool_result on tool_use_id.
 *
 * Never pair by adjacency. The Policy Agent issues its searches in parallel and the
 * results come back in a different order -- which is itself the most convincing
 * evidence in the demo that the tool use is real, so it is surfaced rather than
 * smoothed over.
 */
export function pairToolCalls(entries: ToolCallEntry[] | null): PairedToolCall[] {
  if (!entries?.length) return [];

  const requests = entries.filter((e) => e.tool_type !== 'tool_result' && e.input !== undefined);
  const results = new Map<string, ToolCallEntry>();
  const resultOrder = new Map<string, number>();

  entries.forEach((e, i) => {
    // A result entry is one carrying a status/result for an id we also saw requested.
    if (e.tool_use_id && (e.status != null || e.result != null) && e.input == null) {
      results.set(e.tool_use_id, e);
      resultOrder.set(e.tool_use_id, i);
    }
  });

  /**
   * Ordering comparison, restricted to requests that actually have a result.
   *
   * The earlier version ranked a result among ALL results and compared that to the
   * request's index among ALL requests. Those two sequences are only comparable when
   * every request has a paired result: given requests [A,B,C] with results for A and C
   * only, C's result rank is 1 but its request index is 2, so C was reported as
   * out-of-order when the results had in fact arrived in order.
   *
   * That badge is cited in the demo as evidence the tool use is genuine, so a
   * false positive there is worse than showing nothing. Both sequences are now built
   * over the same id set.
   */
  const answeredRequestIds = requests
    .map((r) => r.tool_use_id ?? '')
    .filter((id) => resultOrder.has(id));

  const resultArrivalIds = [...resultOrder.entries()]
    .sort((a, b) => a[1] - b[1])
    .map(([id]) => id)
    .filter((id) => answeredRequestIds.includes(id));

  return requests.map((req, idx) => {
    const id = req.tool_use_id ?? '';
    const res = results.get(id);
    const resIdx = resultOrder.get(id) ?? null;

    const emitted = answeredRequestIds.indexOf(id);
    const arrived = resultArrivalIds.indexOf(id);

    return {
      toolUseId: id,
      name: req.tool_name ?? 'unknown',
      type: req.tool_type ?? 'unknown',
      input: req.input ?? null,
      requestSeq: idx + 1,
      resultSeq: resIdx,
      status: res?.status ?? null,
      result: res?.result ?? null,
      // Only claim reordering when this request has a result and its arrival position
      // differs from its emission position within the answered set.
      returnedOutOfOrder: emitted >= 0 && arrived >= 0 && emitted !== arrived,
    };
  });
}

/**
 * AI_EXTRACT returns the literal string 'None' for a value it could not find, not
 * SQL NULL. FN_CLEAN_STR / FN_CLEAN_NUM handle this server-side for the
 * APPLICATION_RECORD columns, but V_DOCUMENTS_UI.EXTRACTED is the raw response
 * envelope, so anything read straight out of it must come through here.
 *
 * This is the single copy. It was previously duplicated as a local helper in
 * GatePanel, which is how two spellings of the same rule drift apart.
 */
export function cleanExtracted(value: unknown): string | null {
  if (value == null) return null;
  const s = String(value).trim();
  if (s === '' || s === 'None') return null;
  return s;
}
