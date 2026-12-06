'use client';

import { useEffect, useState } from 'react';
import type { ActRow, LiveActivityRow } from '@/lib/types';
import { pairToolCalls } from '@/lib/types';
import { SAMPLE } from '@/lib/sample';
import { SampleAiLabel } from '@/lib/sample-ui';

/**
 * Everything recorded about one act, and for the two agent acts the full AGENT_AUDIT
 * internals (R10): prompt, ordered tool calls each paired to its result, raw
 * response, tokens in/out, latency, model names and agent version.
 *
 * THE HONESTY RULE THIS COMPONENT ENFORCES
 * While an agent act runs there is genuinely live material and there is material that
 * does not exist yet, and the two are never blurred:
 *
 *   live now   the prompt (built before the call), the agent query observable as
 *              RUNNING, elapsed time from the server, and -- for act 5 only -- its
 *              custom tool call, which appears in QUERY_HISTORY ~300ms after firing.
 *   not yet    act 4's Cortex Search calls. The built-in cortex_search tool emits no
 *              query row, so nothing about them is knowable until DATA_AGENT_RUN
 *              returns. They are revealed in sequence on arrival and labelled as
 *              recorded during the call -- never dressed up as arriving live.
 *
 * Inventing act-4 search activity from a timer would be the exact front-end optimism
 * C11 exists to forbid, and it would also be the first thing a bank's risk function
 * would catch.
 */
export function AgentInspector({
  act,
  live,
  isRunNow,
}: {
  act: ActRow;
  live: LiveActivityRow[];
  isRunNow: boolean;
}) {
  const paired = pairToolCalls(act.TOOL_CALLS);
  const isAgentAct = act.ACT_KIND === 'AGENT';
  const running = act.DISPLAY_STATUS === 'RUNNING';
  const actLive = live.filter((l) => l.ACT_NO === act.ACT_NO);

  // Staggered reveal of the RECORDED tool calls once they exist. This is a
  // presentation choice on already-complete data, so it is labelled as such below.
  const revealed = useStaggeredReveal(paired.length, act.ACT_NO, isRunNow && paired.length > 0);

  return (
    <div>
      <div className="kv">
        <div className="k">act</div>
        <div className="v">
          {act.ACT_NO} — {act.ACT_NAME}
        </div>
        <div className="k">kind</div>
        <div className="v">{act.ACT_KIND}</div>
        <div className="k">display status</div>
        <div className="v">{act.DISPLAY_STATUS}</div>
        <div className="k">raw status</div>
        <div className="v" style={{ color: 'var(--dim)' }}>
          {act.RAW_STATUS ?? '—'}
        </div>
        <div className="k">started</div>
        <div className="v">{ts(act.STARTED_AT)}</div>
        <div className="k">finished</div>
        <div className="v">{ts(act.FINISHED_AT)}</div>
        <div className="k">elapsed</div>
        <div className="v">{act.ELAPSED_MS == null ? '—' : `${act.ELAPSED_MS} ms`}</div>
        {act.APPROVED_AT ? (
          <>
            <div className="k">approved</div>
            <div className="v">
              {ts(act.APPROVED_AT)} by {act.APPROVED_BY ?? '—'}
            </div>
          </>
        ) : null}
      </div>

      {act.DISPLAY_STATUS === 'STALLED' ? (
        <div className="err">
          Stalled. This act has been at {act.RAW_STATUS} for {Math.round(act.AGE_SECONDS ?? 0)}s
          against a {act.STALL_THRESHOLD_SECONDS}s threshold, with no finish recorded. The
          threshold comparison is made in the polling query, not here — a killed task cannot
          write its own failure, so staleness has to be inferred server-side.
        </div>
      ) : null}

      {act.AGENT_IS_ERROR ? (
        <div className="err">
          Agent returned an error payload{act.AGENT_ERROR_CODE ? ` (${act.AGENT_ERROR_CODE})` : ''}.
          DATA_AGENT_RUN does not raise on failure — it returns a code in the response — so this
          was detected by inspecting the response, not by an exception handler.
        </div>
      ) : null}

      {/* ---- what is observable RIGHT NOW, while the act is still executing ---- */}
      {isAgentAct && running ? (
        <>
          <h3 style={{ fontSize: 12, color: 'var(--muted)', margin: '14px 0 6px' }}>
            {SAMPLE ? 'RECORDED WHILE RUNNING' : 'LIVE — OBSERVED WHILE RUNNING'}
          </h3>
          {actLive.length ? (
            <div className="live">
              {actLive.map((l) => (
                <div className="row" key={`${l.QUERY_ID}-${l.SEQ}`}>
                  <span className={`dot${l.IS_IN_FLIGHT ? '' : ' done'}`} />
                  <span>
                    {l.ACTIVITY_KIND === 'AGENT_CALL'
                      ? 'agent call in flight'
                      : `tool call: ${l.TOOL_NAME}`}
                  </span>
                  <span className="qid">{l.QUERY_ID.slice(0, 8)}</span>
                  <span style={{ color: 'var(--muted)' }}>
                    {l.ELAPSED_MS == null ? '' : `${(l.ELAPSED_MS / 1000).toFixed(1)}s`}
                  </span>
                </div>
              ))}
            </div>
          ) : (
            <div className="empty">Agent call not yet observable in query history.</div>
          )}

          {act.ACT_NO === 4 ? (
            <div className="note">
              The Policy Agent&apos;s searches are <strong>not visible yet</strong>. Act 4 uses the
              built-in <code>cortex_search</code> tool, which runs inside the search service and
              emits no query row, so nothing about the individual searches is knowable until the
              agent call returns. They appear below the moment it does. Act 5&apos;s tool is a
              custom function, so that one does stream live.
            </div>
          ) : null}
        </>
      ) : null}

      {/* ---- agent internals, once the call has returned ---- */}
      {isAgentAct && act.AGENT_NAME ? (
        <>
          <h3 style={{ fontSize: 12, color: 'var(--muted)', margin: '16px 0 6px' }}>
            AGENT INTERNALS
            <SampleAiLabel
              source={act.ACT_NO === 4 ? 'Policy & Serviceability agent' : 'Progression agent'}
              edited={(act as { SAMPLE_EDITED?: boolean }).SAMPLE_EDITED}
            />
          </h3>
          <div className="kv">
            <div className="k">agent</div>
            <div className="v">
              {act.AGENT_NAME} {act.AGENT_VERSION ? `(${act.AGENT_VERSION})` : ''}
            </div>
            <div className="k">models</div>
            <div className="v">{modelNames(act.MODEL_NAMES)}</div>
            <div className="k">tokens in / out</div>
            <div className="v">
              {act.TOKENS_IN ?? '—'} / {act.TOKENS_OUT ?? '—'}
              <span style={{ color: 'var(--dim)' }}> (summed over all models)</span>
            </div>
            <div className="k">latency</div>
            <div className="v">
              {act.LATENCY_MS == null ? '—' : `${(act.LATENCY_MS / 1000).toFixed(1)}s`}
            </div>
          </div>

          <h3 style={{ fontSize: 12, color: 'var(--muted)', margin: '14px 0 6px' }}>
            TOOL CALLS ({paired.length})
            {paired.some((p) => p.returnedOutOfOrder) ? (
              <span style={{ color: 'var(--gate)', marginLeft: 8, fontWeight: 400 }}>
                results returned out of order
              </span>
            ) : null}
          </h3>

          {paired.length === 0 ? (
            <div className="empty">No tool calls recorded for this act.</div>
          ) : (
            <>
              {isRunNow && revealed < paired.length ? (
                <div className="note">
                  Revealing the tool calls in sequence. All {paired.length} were{' '}
                  <strong>recorded during the agent call</strong> and read back together when it
                  returned — this is a replay of what happened, not calls arriving now.
                </div>
              ) : null}
              {paired.slice(0, isRunNow ? revealed : paired.length).map((p) => (
                <div className="toolcall" key={p.toolUseId}>
                  <div className="head">
                    <span className="seq">#{p.requestSeq}</span>
                    <span className="tname">{p.name}</span>
                    <span className="kind">{p.type}</span>
                    {p.status ? (
                      <span
                        className="badge"
                        data-status={p.status === 'error' ? 'FAILED' : 'DONE'}
                      >
                        {p.status}
                      </span>
                    ) : null}
                    {p.returnedOutOfOrder ? (
                      <span className="ooo">out of order — paired on tool_use_id</span>
                    ) : null}
                  </div>
                  {p.input ? (
                    <div className="q">
                      <em>query: </em>
                      {describeInput(p.input)}
                    </div>
                  ) : null}
                  <details style={{ marginTop: 6 }}>
                    <summary style={{ cursor: 'pointer', color: 'var(--muted)', fontSize: 11.5 }}>
                      result
                    </summary>
                    <pre>{JSON.stringify(p.result, null, 2)}</pre>
                  </details>
                </div>
              ))}
              <div className="note">
                Each <code>tool_use</code> is paired to its <code>tool_result</code> on{' '}
                <code>tool_use_id</code>, never by position. The Policy Agent fires its searches in
                parallel and the results come back in a different order — pairing by adjacency would
                silently attach the wrong result to the wrong query.
              </div>
            </>
          )}

          {act.PROMPT ? (
            <details style={{ marginTop: 10 }}>
              <summary style={{ cursor: 'pointer', color: 'var(--muted)' }}>prompt sent</summary>
              <pre>{act.PROMPT}</pre>
            </details>
          ) : null}

          {act.RAW_RESPONSE ? (
            <details style={{ marginTop: 8 }}>
              <summary style={{ cursor: 'pointer', color: 'var(--muted)' }}>raw response</summary>
              <pre>{JSON.stringify(act.RAW_RESPONSE, null, 2)}</pre>
            </details>
          ) : null}
        </>
      ) : null}

      {/* ---- payloads, for every act ---- */}
      <h3 style={{ fontSize: 12, color: 'var(--muted)', margin: '16px 0 6px' }}>PAYLOADS</h3>
      <details open={!isAgentAct}>
        <summary style={{ cursor: 'pointer', color: 'var(--muted)' }}>input_payload</summary>
        <pre>{act.INPUT_PAYLOAD ? JSON.stringify(act.INPUT_PAYLOAD, null, 2) : '—'}</pre>
      </details>
      <details open={!isAgentAct} style={{ marginTop: 8 }}>
        <summary style={{ cursor: 'pointer', color: 'var(--muted)' }}>output_payload</summary>
        <pre>{act.OUTPUT_PAYLOAD ? JSON.stringify(act.OUTPUT_PAYLOAD, null, 2) : '—'}</pre>
      </details>
    </div>
  );
}

/**
 * Reveals n items one at a time, ~700ms apart, so a batch of tool calls reads as a
 * sequence rather than appearing all at once. Purely cosmetic and applied only to
 * data that is already complete — it never implies anything about arrival times, and
 * the surrounding copy says so.
 */
function useStaggeredReveal(total: number, key: number, enabled: boolean): number {
  const [n, setN] = useState(enabled ? 0 : total);

  useEffect(() => {
    if (!enabled) {
      setN(total);
      return;
    }
    setN(0);
    let i = 0;
    const t = setInterval(() => {
      i += 1;
      setN(i);
      if (i >= total) clearInterval(t);
    }, 700);
    return () => clearInterval(t);
  }, [total, key, enabled]);

  return n;
}

function describeInput(input: Record<string, unknown>): string {
  // Cortex Search tool inputs carry `query`; the custom function tool carries its own
  // named property. Show whichever is present rather than assuming one shape.
  const preferred = ['query', 'policy_query', 'route_outcome'];
  for (const k of preferred) {
    if (typeof input[k] === 'string') return input[k] as string;
  }
  return JSON.stringify(input);
}

function modelNames(v: unknown): string {
  if (v == null) return '—';
  if (Array.isArray(v)) return v.join(', ');
  return String(v);
}

function ts(v: string | null): string {
  if (!v) return '—';
  return String(v).replace('T', ' ').slice(0, 19);
}
