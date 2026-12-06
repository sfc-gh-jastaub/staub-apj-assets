'use client';

/**
 * The two pieces of UI every static sample needs. Copied from the staub-asset-hub-add-new-project skill:
 * restyle them with the app's own components and tokens (these inline styles are a neutral fallback).
 *
 *   <SampleGate>   wrap the app's root content (layout.tsx). Live build or no password: renders children.
 *   <SampleRibbon> on every screen, near the top: says the data and AI answers are recorded, links the guide.
 *
 * Label the AI parts too, where the app shows them: "Sample AI response" instead of "Live", and when a
 * response header says x-sample-match: closest, "This is the recorded answer to <x-sample-recorded-text>".
 */
import { useEffect, useState, type ReactNode } from 'react';
import { capturedAt, EXPIRES, GUIDE_URL, LOCKED, resetSample, resumeUnlock, SAMPLE, unlock } from './sample';

const ink = '#0b1726';
const muted = '#5b6b7c';
const accent = '#0a66b0';

export function SampleRibbon({ onReset }: { onReset?: () => void }) {
  const [when, setWhen] = useState<string | null>(null);
  useEffect(() => {
    if (SAMPLE) void capturedAt().then(setWhen);
  }, []);
  if (!SAMPLE) return null;
  const date = when ? new Date(when).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' }) : null;
  return (
    <div role="note" className="sample-ribbon">
      <strong>Static sample</strong>
      <span className="what">
        Runs, documents and AI answers were recorded from live runs on Snowflake{date ? ` on ${date}` : ''} and replay in
        your browser, sped up. Where AI_EXTRACT misread a figure, the document&apos;s own value is shown, and agent answers
        that depended on it are marked edited. Nothing you do leaves this browser, and no Snowflake account is involved.
      </span>
      <button
        type="button"
        onClick={() => {
          resetSample();
          onReset?.();
          location.reload();
        }}
      >
        Start over
      </button>
      <a href={GUIDE_URL}>About this demo ↗</a>
    </div>
  );
}

/**
 * Replaces "live" wording on anything an agent produced. Renders nothing in the live build. `edited` marks an
 * answer rewritten for the document's true figures after AI_EXTRACT misread one (scripts/correct_sample.py).
 */
export function SampleAiLabel({ source, edited }: { source: string; edited?: boolean }) {
  if (!SAMPLE) return null;
  return (
    <span className="sample-ai" title={edited ? 'Rewritten for the true document figures: the recorded run read the payslip with a dropped decimal point' : undefined}>
      Sample AI response · {source}
      {edited ? ' · edited to match the documents' : ''}
    </span>
  );
}

export function SampleGate({ children, title = 'This demo is password protected' }: { children: ReactNode; title?: string }) {
  const [state, setState] = useState<'checking' | 'locked' | 'open'>(SAMPLE && LOCKED ? 'checking' : 'open');
  const [password, setPassword] = useState('');
  const [error, setError] = useState('');

  useEffect(() => {
    if (state === 'checking') void resumeUnlock().then((ok) => setState(ok ? 'open' : 'locked'));
  }, [state]);

  if (state === 'open') return <>{children}</>;
  if (state === 'checking') return null;

  const expired = EXPIRES ? new Date(`${EXPIRES}T23:59:59`) < new Date() : false;
  return (
    <main style={{ minHeight: '100vh', display: 'grid', placeItems: 'center', background: '#f3f6f9', color: ink, fontFamily: 'system-ui, sans-serif' }}>
      <form
        onSubmit={async (e) => {
          e.preventDefault();
          setError('');
          if (await unlock(password)) setState('open');
          else setError('That password did not open the demo.');
        }}
        style={{ width: 380, padding: 28, borderRadius: 12, background: '#fff', boxShadow: '0 8px 30px rgb(11 23 38 / 0.12)' }}
      >
        <h1 style={{ margin: 0, fontSize: 20 }}>{title}</h1>
        <p style={{ color: muted, fontSize: 14 }}>
          {expired ? 'This demo link has expired. Ask the person who shared it for a new one.' : 'Enter the password you were given.'}
        </p>
        <label style={{ display: 'block', fontSize: 13, fontWeight: 600, marginTop: 14 }}>
          Password
          <input
            type="password"
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            autoFocus
            disabled={expired}
            style={{ display: 'block', width: '100%', marginTop: 6, height: 38, padding: '0 10px', borderRadius: 8, border: '1px solid #cfd8e1' }}
          />
        </label>
        {error ? <p style={{ color: '#b42318', fontSize: 13 }}>{error}</p> : null}
        <button
          type="submit"
          disabled={expired || !password}
          style={{ marginTop: 16, height: 38, padding: '0 16px', borderRadius: 8, border: 0, background: accent, color: '#fff', fontWeight: 600, cursor: 'pointer' }}
        >
          Open the demo
        </button>
      </form>
    </main>
  );
}
