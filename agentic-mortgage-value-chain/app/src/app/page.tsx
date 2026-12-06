'use client';

import { useCallback, useEffect, useRef, useState } from 'react';
import { ActRail } from '@/components/ActRail';
import { GovernedRecord } from '@/components/GovernedRecord';
import { AgentInspector } from '@/components/AgentInspector';
import { GatePanel } from '@/components/GatePanel';
import { SubmissionCard } from '@/components/SubmissionCard';
import { PortfolioTable } from '@/components/PortfolioTable';
import { ArchitectureFlow } from '@/components/ArchitectureFlow';
import type { Bootstrap, RunState } from '@/lib/types';
import { configValue } from '@/lib/types';
import { planRun, assessReadiness, isSeedSubmission } from '@/lib/demoScript';
import { apiFetch, nextRecordedWrites, resetSample, SAMPLE } from '@/lib/sample';
import { SampleRibbon } from '@/lib/sample-ui';

/**
 * The console.
 *
 * POLLING CONTRACT (spec C11, verified by A17)
 * One endpoint, /api/runs/[id]/state, polled at 1s while the run is RUNNING. Polling
 * stops on GATE, DONE and FAILED -- and the decision to stop is the server's
 * (`pollAgain`), read from the run's own status, not a client-side guess about whether
 * anything is still moving.
 *
 * No act status is computed here. Every status rendered is DISPLAY_STATUS from
 * V_RUN_STATE_UI, including STALLED, which the database derives from AGE_SECONDS
 * against a configured threshold. There is deliberately no timer in this file that
 * decides anything.
 */
export default function Console() {
  const [boot, setBoot] = useState<Bootstrap | null>(null);
  const [runId, setRunId] = useState<string | null>(null);
  const [state, setState] = useState<RunState | null>(null);
  const [selectedAct, setSelectedAct] = useState<number | null>(null);
  /** Which tab is showing. Run is the default because that is the demo surface. */
  const [tab, setTab] = useState<'run' | 'setup'>('run');
  /** The two switches on the Run tab. */
  const [mode, setMode] = useState<'AUTONOMOUS' | 'GATED'>('AUTONOMOUS');
  const [count, setCount] = useState<1 | 2>(1);
  const [error, setError] = useState<string | null>(null);
  /** Non-error information from a compound action (what it did, what it skipped). */
  const [notice, setNotice] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  /** True only while the currently-selected run is the one executing now. */
  const [isRunNow, setIsRunNow] = useState(false);

  /** Static sample only: the Run now presses the recording continues with from here. */
  const [recordedNext, setRecordedNext] = useState<{ body: unknown; liveMs: number; final: unknown }[]>([]);

  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  /** Consecutive failed polls, for backoff. Reset on any success. */
  const failures = useRef(0);
  /** When the current resume wait began, so it can be bounded rather than polled forever. */
  const resumeWaitSince = useRef<number | null>(null);

  const loadBootstrap = useCallback(async () => {
    const res = await apiFetch('/api/bootstrap', { cache: 'no-store' });
    const json = await res.json();
    if (!res.ok) {
      setError(json.error ?? 'bootstrap failed');
      return;
    }
    setBoot(json);
  }, []);

  useEffect(() => {
    void loadBootstrap();
  }, [loadBootstrap]);

  // Every scene change in the sample reloads bootstrap, so re-read what the recording offers next.
  useEffect(() => {
    if (SAMPLE) void nextRecordedWrites('/api/demo').then(setRecordedNext);
  }, [boot]);

  /**
   * One tick of the single polling endpoint.
   *
   * A failed tick MUST still reschedule. The first version returned on any error without
   * setting a new timer, so a single 500 or dropped request stopped the live view
   * permanently while the pipeline kept running -- the audience watches a frozen screen.
   * That is the precise failure mode C11 exists to prevent, arrived at through poor
   * resilience rather than front-end optimism, and A17 (rev 8) now requires surviving it.
   *
   * On failure the last good state is retained rather than cleared: a stale rail with a
   * visible warning is honest and useful, whereas blanking it destroys what the operator
   * was reading mid-sentence.
   */
  const POLL_MS = 1000;
  const MAX_BACKOFF_MS = 8000;
  /** A resume wait longer than this means the gate-resume task is not running. */
  const RESUME_WAIT_LIMIT_MS = 150000;

  const poll = useCallback(async (id: string) => {
    const again = (ms: number) => {
      timer.current = setTimeout(() => void poll(id), ms);
    };

    try {
      const res = await apiFetch(`/api/runs/${encodeURIComponent(id)}/state`, { cache: 'no-store' });
      const json = await res.json();

      if (!res.ok) {
        // A 404 is definitive -- the run was reverted or reset from elsewhere. Anything
        // else is treated as transient and retried with backoff.
        if (res.status === 404) {
          timer.current = null;
          setError(json.error ?? 'run no longer exists');
          setIsRunNow(false);
          void loadBootstrap();
          return;
        }
        failures.current += 1;
        const wait = Math.min(POLL_MS * 2 ** failures.current, MAX_BACKOFF_MS);
        setError(
          `Polling failed ${failures.current}x (${json.error ?? res.status}). Showing the last ` +
            `known state and retrying in ${Math.round(wait / 1000)}s — the run itself is ` +
            `unaffected, this is the console's read of it.`,
        );
        again(wait);
        return;
      }

      failures.current = 0;
      setState(json as RunState);
      setError(null);

      // Bound the resume wait. resume_pending stays true for as long as an act row sits
      // at APPROVED, which is normally seconds -- but if TASK_RESUME_GATES is suspended
      // it never clears, and polling forever would hide a genuinely stuck demo.
      if (json.resumePending) {
        resumeWaitSince.current ??= Date.now();
        if (Date.now() - resumeWaitSince.current > RESUME_WAIT_LIMIT_MS) {
          timer.current = null;
          resumeWaitSince.current = null;
          setError(
            'The approval was recorded but the gate-resume task has not picked it up in ' +
              '2.5 minutes. TASK_RESUME_GATES is most likely suspended — check ' +
              "SHOW TASKS IN SCHEMA MORTGAGE_DEMO.CORE. The approval is not lost; it will " +
              'resume as soon as the task runs.',
          );
          return;
        }
      } else {
        resumeWaitSince.current = null;
      }

      if (json.pollAgain) {
        again(POLL_MS);
      } else {
        // Terminal. Stop polling and refresh the history list once.
        timer.current = null;
        setIsRunNow(false);
        void loadBootstrap();
      }
    } catch (e) {
      // Network-level failure. Same rule: retain state, back off, keep going.
      failures.current += 1;
      const wait = Math.min(POLL_MS * 2 ** failures.current, MAX_BACKOFF_MS);
      setError(
        `${e instanceof Error ? e.message : String(e)} — retrying in ` +
          `${Math.round(wait / 1000)}s, last known state retained.`,
      );
      again(wait);
    }
  }, [loadBootstrap]);

  /** Select a run: stop any existing poll, then start a fresh one. */
  const selectRun = useCallback(
    (id: string, live: boolean) => {
      if (timer.current) clearTimeout(timer.current);
      timer.current = null;
      setRunId(id);
      setState(null);
      setSelectedAct(null);
      setIsRunNow(live);
      void poll(id);
    },
    [poll],
  );

  useEffect(() => () => {
    if (timer.current) clearTimeout(timer.current);
  }, []);

  async function approve(actNo: number, approvedBy: string) {
    if (!runId) return;
    setBusy(true);
    try {
      const res = await apiFetch(`/api/runs/${encodeURIComponent(runId)}/approve`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ actNo, approvedBy }),
      });
      const json = await res.json();
      if (!res.ok) {
        setError(json.error ?? 'approve failed');
        return;
      }
      // The gate-resume task picks the run up from the APPROVED row, so resume polling.
      setIsRunNow(true);
      void poll(runId);
    } finally {
      setBusy(false);
    }
  }

  async function revert(targetRunId?: string) {
    const id = targetRunId ?? runId;
    if (!id) return;
    // The static sample cannot un-run a recorded run; returning it to the pool is Start over.
    if (SAMPLE) return startOverSample();
    setBusy(true);
    try {
      const res = await apiFetch(`/api/runs/${encodeURIComponent(id)}/revert`, { method: 'POST' });
      const json = await res.json();
      if (!res.ok) {
        // SP_REVERT_RUN refuses on a RUNNING run (R17). Show its own words.
        setError(json.error ?? 'revert failed');
        return;
      }
      if (id === runId) {
        setRunId(null);
        setState(null);
      }
      await loadBootstrap();
    } finally {
      setBusy(false);
    }
  }

  /** Static sample only: back to the opening scene of the recording. */
  function startOverSample() {
    resetSample();
    location.reload();
  }

  async function reset() {
    if (SAMPLE) return startOverSample();
    const ok = window.confirm(
      'FULL RESET deletes every run, including the pre-seeded history. The portfolio will ' +
        'be empty and re-seeding takes roughly 6-15 minutes of live agent runs.\n\n' +
        'If you only want the demo submissions back, use "Reset to start" instead — that ' +
        'keeps the seeded history and takes seconds.\n\nContinue with the full reset?',
    );
    if (!ok) return;
    setBusy(true);
    try {
      const res = await apiFetch('/api/reset', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ force: false }),
      });
      const json = await res.json();
      if (!res.ok) {
        setError(json.error ?? 'reset failed');
        return;
      }
      setRunId(null);
      setState(null);
      await loadBootstrap();
    } finally {
      setBusy(false);
    }
  }

  /** Compound demo actions: pre-seed, reset-to-start, run now. */
  async function demoAction(action: 'preseed' | 'resetToStart' | 'runNow') {
    if (SAMPLE && action === 'resetToStart') return startOverSample();
    if (SAMPLE && action === 'preseed') {
      setNotice('The pre-seeded history is already part of this recording: one run for each router outcome.');
      return;
    }
    setBusy(true);
    setNotice(null);
    try {
      const res = await apiFetch('/api/demo', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        // mode and count are only meaningful for runNow; the API ignores them otherwise.
        body: JSON.stringify({ action, mode, count }),
      });
      const json = await res.json();
      if (!res.ok || json.error) {
        setError(json.error ?? `${action} failed`);
        return;
      }

      setError(null);
      if (json.note) setNotice(json.note);

      await loadBootstrap();

      // Follow the first run of a beat, so pressing a beat button lands you on the rail
      // rather than requiring a second click.
      const first = Array.isArray(json.runs) && json.runs.length ? json.runs[0] : null;
      if (first?.run_id) {
        selectRun(first.run_id, true);
      } else if (action === 'resetToStart') {
        setRunId(null);
        setState(null);
      }
    } finally {
      setBusy(false);
    }
  }

  const acts = state?.acts ?? [];
  const gateAct = acts.find((a) => a.DISPLAY_STATUS === 'GATE') ?? null;
  const shownAct = selectedAct != null ? acts.find((a) => a.ACT_NO === selectedAct) : undefined;

  // Threshold comes from DEMO_CONFIG so the gate can show what a rule was measured
  // against. Parsed here rather than restated: null if absent, never defaulted.
  const rawThreshold = configValue(boot?.config, 'income_variance_threshold');
  const varianceThreshold =
    rawThreshold != null && Number.isFinite(Number(rawThreshold)) ? Number(rawThreshold) : null;

  const readiness = assessReadiness(boot?.fixtures ?? [], boot?.runs ?? []);

  // What "Run now" would actually start, from the two switches. Named on the button so the
  // presenter always knows who is about to go through.
  const plan = planRun(mode, count, boot?.fixtures ?? []);
  const canRun = plan.chosen.length >= count;

  // The sample can only replay what was recorded: the button is live for exactly that press.
  const recordedRun = recordedNext.find((w) => {
    const b = w.body as { action?: string; mode?: string; count?: number } | undefined;
    return b?.action === 'runNow' && b.mode === mode && b.count === count;
  });
  const recordedChoices = recordedNext
    .map((w) => w.body as { action?: string; mode?: string; count?: number } | undefined)
    .filter((b) => b?.action === 'runNow')
    .map((b) => `${b!.mode === 'GATED' ? 'Gated' : 'Autonomous'} · ${b!.count === 2 ? 'Multiple' : 'Single'} submission`);
  // The run's own recorded wall time (as the rail shows it), not the replay's sped-up one.
  const recordedFinal = recordedRun?.final as { run?: { ELAPSED_MS?: number; STATUS?: string } } | null | undefined;
  const recordedWallS = recordedFinal?.run?.ELAPSED_MS ? Math.round(recordedFinal.run.ELAPSED_MS / 1000) : null;
  const recordedDuration =
    recordedWallS == null ? '' : recordedFinal?.run?.STATUS === 'GATE' ? ` (${recordedWallS} s live to the first gate)` : ` (${recordedWallS} s live)`;

  /** The submission shown as context: the selected run's, or the next one up. */
  const scenario = runId
    ? (boot?.fixtures.find((f) => f.FIXTURE_ID === state?.run.FIXTURE_ID) ?? null)
    : (plan.chosen[0] ?? null);

  return (
    <div className="shell">
      <div className="topbar">
        <h1>Agentic mortgage value chain</h1>
        <span className="thesis">
          Six acts. Only two are agents — the credit decision is deterministic SQL.
        </span>
        <span className="spacer" />
        <span
          className="badge"
          data-status={readiness.state === 'READY' ? 'DONE' : 'GATE'}
          title={readiness.message}
        >
          {readiness.state === 'READY' ? 'demo ready' : readiness.state.replace(/_/g, ' ')}
        </span>
        {SAMPLE ? (
          <span className="badge" data-status="RUNNING" title="Recorded responses, replayed in the browser">
            sample
          </span>
        ) : null}
      </div>

      <SampleRibbon />

      <div className="tabs" role="tablist">
        <button role="tab" aria-selected={tab === 'run'} onClick={() => setTab('run')}>
          Run
          <span className="hint">start a submission and watch it</span>
        </button>
        <button role="tab" aria-selected={tab === 'setup'} onClick={() => setTab('setup')}>
          Setup &amp; context
          <span className="hint">prepare the demo, inspect the submissions</span>
        </button>
      </div>

      {error ? <div className="err">{error}</div> : null}
      {notice ? <div className="note">{notice}</div> : null}

      {tab === 'run' ? (
        <>
          {/* ---- the control surface: two switches, run, reset ---- */}
          <div className="panel">
            <div className="control">
              <div className="field">
                <span className="lbl">Processing</span>
                <div className="switch">
                  <button
                    aria-pressed={mode === 'AUTONOMOUS'}
                    onClick={() => setMode('AUTONOMOUS')}
                    disabled={busy}
                  >
                    Autonomous
                  </button>
                  <button
                    aria-pressed={mode === 'GATED'}
                    onClick={() => setMode('GATED')}
                    disabled={busy}
                  >
                    Gated
                  </button>
                </div>
              </div>

              <div className="field">
                <span className="lbl">Volume</span>
                <div className="switch">
                  <button aria-pressed={count === 1} onClick={() => setCount(1)} disabled={busy}>
                    Single submission
                  </button>
                  <button aria-pressed={count === 2} onClick={() => setCount(2)} disabled={busy}>
                    Multiple submissions
                  </button>
                </div>
              </div>

              <div className="field">
                <span className="lbl">&nbsp;</span>
                <div style={{ display: 'flex', gap: 9 }}>
                  <button
                    className="runbtn"
                    onClick={() => demoAction('runNow')}
                    disabled={busy || !canRun || (SAMPLE && !recordedRun)}
                  >
                    {SAMPLE ? `Replay the recorded run${recordedDuration}` : 'Run now'}
                  </button>
                  <button onClick={() => revert()} disabled={busy || !runId}>
                    Reset run
                  </button>
                </div>
              </div>
            </div>

            <div className="note" style={{ marginTop: 12 }}>
              {canRun ? (
                <>
                  <strong>
                    {mode === 'AUTONOMOUS' ? 'Straight through' : 'Pausing at acts 4 and 5'} ·{' '}
                    {plan.chosen.map((f) => f.APPLICANT_NAME ?? f.FIXTURE_ID).join(' + ')}
                  </strong>{' '}
                  {mode === 'GATED'
                    ? 'Each agent act parks for human approval, showing the citations, evidence and score a reviewer would need to disagree.'
                    : 'Six acts end to end with no human involvement, about 90 seconds.'}
                  {count === 2
                    ? ' Both are queued and drain one at a time — the serialisation is real.'
                    : ''}
                  {/* Warned BEFORE running, not after. The API returns the same caution in
                      its response, but by then both runs have already started. */}
                  {mode === 'GATED' && count === 2
                    ? ' Note: two gated runs will each park at their own gates, so you will have more than one approval waiting. Gated with a single submission is usually the clearer story.'
                    : ''}
                  {!plan.exact
                    ? ' Note: the preferred submission type was unavailable, so the outcome may not be the one this setting usually shows.'
                    : ''}
                  {SAMPLE && !recordedRun && !isRunNow ? (
                    <>
                      {' '}
                      <strong style={{ color: 'var(--agent)' }}>
                        {recordedChoices.length
                          ? `This sample recorded ${recordedChoices.join(' or ')} next: set the switches to match.`
                          : gateAct
                            ? 'The recording continues at the gate below.'
                            : 'That is the end of the recording. Use Start over in the banner to replay it.'}
                      </strong>
                    </>
                  ) : null}
                </>
              ) : (
                <>
                  <strong>No submissions available.</strong> {readiness.message} Use Setup &amp;
                  context to reset.
                </>
              )}
            </div>
          </div>

          {gateAct ? (
            <GatePanel
              gateAct={gateAct}
              acts={acts}
              record={state?.record ?? null}
              documents={state?.documents ?? []}
              varianceThreshold={varianceThreshold}
              onApprove={approve}
              busy={busy}
            />
          ) : null}

          {/* Approval recorded, resume task not yet awake. Without this the screen goes
              quiet for up to ~30s and reads as a hang -- the gate panel has gone but no
              act has started. The wait is real and server-reported, so it is stated. */}
          {state?.resumePending ? (
            <div className="note" style={{ borderLeftColor: 'var(--gate)' }}>
              <strong>Approved — waiting for the resume task.</strong> The approval is
              committed as a table row. A serverless task consuming a stream over{' '}
              <code>RUN_STATE</code> picks it up on a ~30s evaluation cycle, so there is a
              short pause before the next act starts.{' '}
              {SAMPLE
                ? 'In the live demo nothing drives this from the browser; here the recorded run replays it, sped up.'
                : 'Nothing is driving this from the browser; you could close it and the chain would still continue.'}
            </div>
          ) : null}
        </>
      ) : null}

      <div className="columns" style={{ display: tab === 'run' ? 'grid' : 'none' }}>
        <div>
          <div className="panel">
            <h2>
              Acts
              {state ? (
                <span style={{ float: 'right', fontWeight: 400, textTransform: 'none' }}>
                  {state.run.RUN_ID} · {state.run.MODE} ·{' '}
                  <span className="badge" data-status={state.run.STATUS}>
                    {state.run.STATUS}
                  </span>
                  {state.run.ELAPSED_MS
                    ? ` · ${(state.run.ELAPSED_MS / 1000).toFixed(1)}s wall`
                    : ''}
                </span>
              ) : null}
            </h2>
            <ActRail
              catalog={boot?.acts ?? []}
              acts={acts}
              selectedAct={selectedAct}
              onSelect={setSelectedAct}
            />
            {!runId ? (
              <div className="note">
                Press Run now above, or pick a run from Setup &amp; context. Un-started acts are
                rendered from the act catalog, because RUN_STATE rows do not exist for acts a
                run has not reached.
              </div>
            ) : null}
          </div>

          {shownAct ? (
            <div className="panel">
              <h2>Act {shownAct.ACT_NO} detail</h2>
              <AgentInspector act={shownAct} live={state?.live ?? []} isRunNow={isRunNow} />
            </div>
          ) : runId ? (
            <div className="panel">
              <h2>Act detail</h2>
              <div className="empty">Select an act above to inspect its inputs and internals.</div>
            </div>
          ) : null}

          {state?.events?.length ? (
            <div className="panel">
              <h2>Event log</h2>
              <div className="events">
                {state.events.map((e) => (
                  <div className={`e ${e.LEVEL}`} key={e.SEQ}>
                    <span className="t">{String(e.LOGGED_AT).slice(11, 19)}</span>
                    <span className="a">{e.ACT_NO ?? ''}</span>
                    <span className="m">{e.MESSAGE}</span>
                  </div>
                ))}
              </div>
            </div>
          ) : null}
        </div>

        <div>
          <div className="panel">
            <h2>Governed record</h2>
            <GovernedRecord record={state?.record ?? null} />
            {state?.documents?.length ? (
              <>
                <h2 style={{ marginTop: 18 }}>Documents</h2>
                {state.documents.map((d) => (
                  <div key={d.DOC_TYPE} style={{ marginBottom: 9 }}>
                    <div style={{ fontSize: 12.5 }}>{d.DOC_TYPE.replace(/_/g, ' ')}</div>
                    {/* verbatim, per C15 */}
                    <div style={{ color: 'var(--dim)', fontSize: 11 }}>
                      {d.PROVENANCE_LABEL ?? 'provenance not recorded'}
                    </div>
                    {d.LIVE_CALL_FELL_BACK ? (
                      <div style={{ color: 'var(--gate)', fontSize: 11 }}>
                        live call attempted, did not return
                      </div>
                    ) : null}
                  </div>
                ))}
              </>
            ) : null}
          </div>

          <div className="panel">
            <h2>Runs by router outcome</h2>
            <PortfolioTable
              runs={boot?.runs ?? []}
              selectedRunId={runId}
              onSelect={(id, live) => {
                selectRun(id, live);
                setTab('run');
              }}
            />
          </div>
        </div>
      </div>

      {/* ---- Setup & context tab ---- */}
      {tab === 'setup' ? (
        <>
          <div className="panel">
            <h2>Prepare the demo</h2>
            {/* Each control is grouped with its own description. Laid out as one flat row,
                the descriptions wrapped independently and detached from their buttons. */}
            <div style={{ display: 'flex', gap: 16, flexWrap: 'wrap' }}>
              {[
                {
                  label: 'Reset to start',
                  onClick: () => demoAction('resetToStart'),
                  desc: 'Seconds. Returns the demo submissions and keeps the pre-seeded history.',
                },
                {
                  label: 'Pre-seed history',
                  onClick: () => demoAction('preseed'),
                  desc: 'Runs the four branch submissions. 6–15 min; leave it going.',
                },
                {
                  label: 'Full reset',
                  onClick: reset,
                  desc: 'Deletes everything, history included. The escape hatch.',
                },
              ].map((c) => (
                <div key={c.label} style={{ flex: '1 1 220px', minWidth: 200 }}>
                  <button onClick={c.onClick} disabled={busy} style={{ width: '100%' }}>
                    {c.label}
                  </button>
                  <div style={{ color: 'var(--muted)', fontSize: 11.5, marginTop: 5 }}>
                    {c.desc}
                  </div>
                </div>
              ))}
            </div>
            <div className="note" style={{ marginTop: 12 }}>
              {readiness.message}
            </div>
          </div>

          {/* The scenario. Before a run this is what is about to be submitted; during and
              after, it is what was submitted, with documents read from that run's own
              stage prefix. */}
          {scenario ? (
            <SubmissionCard
              submission={scenario}
              runId={runId}
              documents={state?.documents ?? []}
              onRevert={runId ? () => revert() : undefined}
              busy={busy}
            />
          ) : null}

          <div className="panel">
            <h2>Submission pool</h2>
            <div className="record">
              {(boot?.fixtures ?? []).map((f) => (
                <div key={f.FIXTURE_ID} style={{ display: 'contents' }}>
                  <div className="k">
                    {f.APPLICANT_NAME ?? f.FIXTURE_ID}{' '}
                    <span className="kind">{f.EXPECTED_OUTCOME}</span>
                    {isSeedSubmission(f.FIXTURE_ID) ? (
                      <span className="kind" title="Reserved for pre-seeded history">
                        seed
                      </span>
                    ) : null}
                  </div>
                  <div className={`v ${f.STATUS === 'AVAILABLE' ? 'filled' : 'empty'}`}>
                    {f.STATUS}
                  </div>
                </div>
              ))}
            </div>
          </div>

          {/* Last on the page: the architecture, for orienting someone who has just been
              shown the submission and is about to watch it run. */}
          <ArchitectureFlow boot={boot} />
        </>
      ) : null}
    </div>
  );
}
