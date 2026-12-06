'use client';

/**
 * Static sample layer: lets the app run on GitHub Pages with no Snowflake account.
 *
 * Every browser call to the app's own API goes through `apiFetch` (a drop-in for `fetch`). In the live
 * build it IS fetch. In the static build (NEXT_PUBLIC_SAMPLE=true) it answers from `sample/`, which
 * scripts/capture-sample.mjs recorded from the live app on Snowflake, and returns a real `Response`, so the
 * app's own code (res.ok, res.json(), an SSE reader, a polling loop) runs unchanged.
 *
 *   json    the recorded body, after a short wait so it feels like a network call
 *   stream  the recorded chunks re-emitted on their recorded timeline, sped up (SSE / chunked text)
 *   poll    the recorded snapshots of a polled endpoint, chosen by time since polling began
 *   file    the recorded bytes (PDF, image, CSV); `assetUrl` gives a link for <a>, <img>, <iframe>
 *
 * Writes (approve, start a run, reset) move the demo to the "scene" the capture recorded after them,
 * kept in localStorage, so later reads return what the live app returned at that point in the story.
 * Anything not recorded answers 501 and logs a warning, so a click-through finds the gaps.
 *
 * Copied from the staub-asset-hub-add-new-project skill. Keep `fnv1a` and `normalizePath` identical to
 * scripts/capture-sample.mjs: both sides compute the same file names.
 */

export const SAMPLE = process.env.NEXT_PUBLIC_SAMPLE === 'true';
export const BASE_PATH = (process.env.NEXT_PUBLIC_BASE_PATH ?? '').replace(/\/$/, '');
/** The guide page one level above the sample (…/try/ → …/). */
export const GUIDE_URL = process.env.NEXT_PUBLIC_GUIDE_URL ?? `${BASE_PATH.replace(/\/try$/, '')}/`;
/** The day the sample was captured (YYYY-MM-DD). Show it instead of "today" so dates in the data line up. */
export const DEMO_DATE = process.env.NEXT_PUBLIC_DEMO_DATE;
/** Set by build-try.mjs when SAMPLE_PASSWORD is used: the fixtures are encrypted and need `unlock()`. */
export const LOCKED = process.env.NEXT_PUBLIC_SAMPLE_LOCKED === 'true';
/** Optional YYYY-MM-DD after which the gate says the demo has expired (a courtesy, not a control). */
export const EXPIRES = process.env.NEXT_PUBLIC_SAMPLE_EXPIRES;

/** Recorded streams and polls replay SPEED times faster than live, and never take longer than MAX_REPLAY_MS. */
const SPEED = Number(process.env.NEXT_PUBLIC_SAMPLE_SPEED ?? 3);
const MAX_REPLAY_MS = Number(process.env.NEXT_PUBLIC_SAMPLE_MAX_REPLAY_MS ?? 30_000);
/** A JSON answer waits its recorded latency, capped here. */
const MAX_JSON_WAIT_MS = 2_500;

type Kind = 'json' | 'stream' | 'poll' | 'file';

export interface SampleEntry {
  id: number;
  method: string;
  /** Path plus sorted query string, without origin or base path. */
  path: string;
  /** Request body, when the same path was recorded with different bodies. */
  body?: unknown;
  /** Free text the request is about (e.g. a question), for closest-match answers to off-script input. */
  text?: string;
  scene: number;
  /** Set on writes: the scene the demo moves to after this call. */
  next?: number;
  kind: Kind;
  status: number;
  contentType: string;
  /** Under sample/: the raw body (json, file), { events } (stream) or { snapshots } (poll). */
  file: string;
  /** How long the live call took. */
  ms: number;
  /** Poll companions only: the id of the poll whose clock this timeline shares. */
  clockOf?: number;
}

interface Manifest {
  capturedAt: string;
  demoDate?: string;
  entries: SampleEntry[];
}

interface StreamFixture {
  events: { t: number; chunk: string }[];
}
interface PollFixture {
  snapshots: { t: number; status: number; body: string }[];
}

/* ---------------- Shared with capture-sample.mjs ---------------- */

export function fnv1a(text: string): string {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return (h >>> 0).toString(16).padStart(8, '0');
}

/** "/api/x?b=2&a=1" (or a full URL, or one under the base path) → "/api/x?a=1&b=2". */
export function normalizePath(input: string): string {
  const url = new URL(input, 'http://sample.local');
  let path = url.pathname;
  if (BASE_PATH && path.startsWith(BASE_PATH + '/')) path = path.slice(BASE_PATH.length);
  const params = [...url.searchParams.entries()].sort(([a, x], [b, y]) => (a === b ? x.localeCompare(y) : a.localeCompare(b)));
  const query = new URLSearchParams(params).toString();
  return query ? `${path}?${query}` : path;
}

function stable(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stable).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value as object)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${stable((value as Record<string, unknown>)[k])}`)
      .join(',')}}`;
  }
  return JSON.stringify(value ?? null);
}

/* ---------------- Fixtures (optionally encrypted) ---------------- */

const STATE_KEY = `sample:${BASE_PATH || '/'}`;
let key: CryptoKey | null = null;
let manifest: Promise<Manifest> | null = null;
const blobUrls = new Map<string, string>();

async function deriveKey(password: string, salt: Uint8Array<ArrayBuffer>, iterations: number): Promise<CryptoKey> {
  const material = await crypto.subtle.importKey('raw', new TextEncoder().encode(password), 'PBKDF2', false, ['deriveKey']);
  return crypto.subtle.deriveKey({ name: 'PBKDF2', hash: 'SHA-256', salt, iterations }, material, { name: 'AES-GCM', length: 256 }, false, ['decrypt']);
}

const b64 = (s: string): Uint8Array<ArrayBuffer> => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

async function readFixture(name: string): Promise<ArrayBuffer> {
  const res = await fetch(`${BASE_PATH}/sample/${name}`);
  if (!res.ok) throw new Error(`The sample has no ${name}`);
  const bytes = await res.arrayBuffer();
  if (!LOCKED) return bytes;
  if (!key) throw new Error('The sample is locked');
  // build-try.mjs writes 12 bytes of IV, then AES-GCM ciphertext.
  return crypto.subtle.decrypt({ name: 'AES-GCM', iv: bytes.slice(0, 12) }, key, bytes.slice(12));
}

const readText = async (name: string) => new TextDecoder().decode(await readFixture(name));

function loadManifest(): Promise<Manifest> {
  manifest ??= readText('manifest.json').then((t) => JSON.parse(t) as Manifest);
  return manifest;
}

/**
 * Password gate only. Derives the key, proves it by decrypting the manifest, then decrypts every recorded
 * file into a blob URL so `assetUrl` can stay synchronous. Returns false for a wrong password.
 */
export async function unlock(password: string): Promise<boolean> {
  if (!LOCKED) return true;
  const lock = (await (await fetch(`${BASE_PATH}/sample/lock.json`)).json()) as { salt: string; iterations: number };
  key = await deriveKey(password, b64(lock.salt), lock.iterations);
  manifest = null;
  try {
    const m = await loadManifest();
    for (const e of m.entries.filter((x) => x.kind === 'file')) {
      blobUrls.set(e.file, URL.createObjectURL(new Blob([await readFixture(e.file)], { type: e.contentType })));
    }
    sessionStorage.setItem(`${STATE_KEY}:pw`, password);
    return true;
  } catch {
    key = null;
    manifest = null;
    return false;
  }
}

/** Password gate only: unlock again with the password kept for this tab. */
export async function resumeUnlock(): Promise<boolean> {
  const pw = sessionStorage.getItem(`${STATE_KEY}:pw`);
  return pw ? unlock(pw) : false;
}

/* ---------------- Scenes and timelines ---------------- */

function scene(): number {
  return Number(localStorage.getItem(`${STATE_KEY}:scene`) ?? 0);
}

/** Polls restart their timeline whenever the demo moves on. */
const pollStarted = new Map<number, number>();

function setScene(n: number) {
  localStorage.setItem(`${STATE_KEY}:scene`, String(n));
  pollStarted.clear();
}

/** Back to the start of the recorded story (wire this to the app's own reset, or call it from the ribbon). */
export function resetSample() {
  setScene(0);
}

function wait(ms: number, signal?: AbortSignal | null): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) return reject(new DOMException('Aborted', 'AbortError'));
    const t = setTimeout(resolve, ms);
    signal?.addEventListener('abort', () => {
      clearTimeout(t);
      reject(new DOMException('Aborted', 'AbortError'));
    });
  });
}

/** Recorded time t (ms) → replay time, so the whole recording lasts at most MAX_REPLAY_MS. */
function scaler(total: number): (t: number) => number {
  const k = Math.min(1 / SPEED, total > 0 ? MAX_REPLAY_MS / total : 1);
  return (t) => t * k;
}

/* ---------------- Matching ---------------- */

const STOP = new Set('a an and are as at be by do does for from has have how i in is it me of on or our show the to was we what when where which who why will with'.split(' '));
const words = (s: string) => new Set(s.toLowerCase().replace(/[^a-z0-9 ]/g, ' ').split(/\s+/).filter((w) => w && !STOP.has(w)));

function similarity(a: string, b: string): number {
  const x = words(a);
  const y = words(b);
  const shared = [...x].filter((w) => y.has(w)).length;
  return shared / (new Set([...x, ...y]).size || 1);
}

interface Match {
  entry: SampleEntry;
  /** True when the request body differed and the closest recording was used. */
  closest: boolean;
}

function pick(m: Manifest, method: string, path: string, body: unknown): Match | null {
  const same = m.entries.filter((e) => e.method === method && e.path === path);
  if (!same.length) return null;
  const now = scene();
  // Prefer what the live app returned at this point in the story: the latest scene not after the current one.
  const byScene = (list: SampleEntry[]) =>
    [...list].sort((a, b) => {
      const ra = a.scene <= now ? now - a.scene : 1e6 + a.scene;
      const rb = b.scene <= now ? now - b.scene : 1e6 + b.scene;
      return ra - rb;
    })[0];

  const withBody = same.filter((e) => e.body !== undefined);
  if (body === undefined || !withBody.length) return { entry: byScene(same), closest: false };

  const exact = withBody.filter((e) => stable(e.body) === stable(body));
  if (exact.length) return { entry: byScene(exact), closest: false };

  const asked = typeof body === 'string' ? body : JSON.stringify(body);
  let best = withBody[0];
  let score = -1;
  for (const e of withBody) {
    const s = similarity(asked, e.text ?? JSON.stringify(e.body));
    if (s > score) [best, score] = [e, s];
  }
  return { entry: best, closest: true };
}

/* ---------------- Responses ---------------- */

function headersFor(match: Match): Headers {
  const h = new Headers({ 'content-type': match.entry.contentType, 'x-sample': 'recorded' });
  h.set('x-sample-recorded-ms', String(match.entry.ms));
  if (match.closest) {
    // Lets the UI say "this is the recorded answer to …" instead of pretending it answered the new input.
    h.set('x-sample-match', 'closest');
    if (match.entry.text) h.set('x-sample-recorded-text', encodeURIComponent(match.entry.text));
  }
  return h;
}

function notRecorded(method: string, path: string): Response {
  console.warn(`[sample] not recorded: ${method} ${path}`);
  return new Response(JSON.stringify({ error: 'That is not part of the static sample.' }), {
    status: 501,
    headers: { 'content-type': 'application/json', 'x-sample': 'missing' },
  });
}

function replayStream(fx: StreamFixture, match: Match, signal?: AbortSignal | null): Response {
  const encoder = new TextEncoder();
  const at = scaler(fx.events.at(-1)?.t ?? 0);
  const body = new ReadableStream<Uint8Array>({
    async start(controller) {
      const started = Date.now();
      try {
        for (const { t, chunk } of fx.events) {
          const due = at(t) - (Date.now() - started);
          if (due > 0) await wait(due, signal);
          controller.enqueue(encoder.encode(chunk));
        }
        controller.close();
      } catch (e) {
        controller.error(e);
      }
    },
  });
  return new Response(body, { status: match.entry.status, headers: headersFor(match) });
}

function replayPoll(fx: PollFixture, match: Match): Response {
  // A companion (e.g. a run list re-read during a run) shares its poll's clock, so the two never disagree.
  const id = match.entry.clockOf ?? match.entry.id;
  if (!pollStarted.has(id)) pollStarted.set(id, Date.now());
  const elapsed = Date.now() - pollStarted.get(id)!;
  const at = scaler(fx.snapshots.at(-1)?.t ?? 0);
  let snap = fx.snapshots[0];
  for (const s of fx.snapshots) if (at(s.t) <= elapsed) snap = s;
  return new Response(snap.body, { status: snap.status, headers: headersFor(match) });
}

function requestBody(init?: RequestInit): unknown {
  if (init?.body == null) return undefined;
  if (typeof init.body !== 'string') return undefined;
  try {
    return JSON.parse(init.body);
  } catch {
    return init.body;
  }
}

/** Drop-in for `fetch` on the app's own API routes. Live build: plain fetch. Static build: the recording. */
export async function apiFetch(input: string | URL, init?: RequestInit): Promise<Response> {
  if (!SAMPLE) return fetch(input, init);
  const method = (init?.method ?? 'GET').toUpperCase();
  const path = normalizePath(String(input));
  const m = await loadManifest();
  const match = pick(m, method, path, requestBody(init));
  if (!match) return notRecorded(method, path);
  const { entry } = match;
  if (entry.next !== undefined) setScene(entry.next);

  if (entry.kind === 'stream') return replayStream(JSON.parse(await readText(entry.file)) as StreamFixture, match, init?.signal);
  if (entry.kind === 'poll') return replayPoll(JSON.parse(await readText(entry.file)) as PollFixture, match);

  await wait(Math.min(entry.ms, MAX_JSON_WAIT_MS), init?.signal);
  return new Response(await readFixture(entry.file), { status: entry.status, headers: headersFor(match) });
}

/**
 * For API URLs the browser opens itself (<a href>, <img src>, <iframe src>): the recorded file in the
 * static build. Pass the extension so GitHub Pages serves the right content type (e.g. 'pdf').
 */
export function assetUrl(apiUrl: string, ext: string): string {
  if (!SAMPLE) return apiUrl;
  const file = `files/${fnv1a(`GET ${normalizePath(apiUrl)}`)}.${ext}`;
  return blobUrls.get(file) ?? `${BASE_PATH}/sample/${file}`;
}

/** When the recording was made, for the ribbon ("Recorded 6 Dec 2026"). */
export async function capturedAt(): Promise<string | null> {
  if (!SAMPLE) return null;
  try {
    return (await loadManifest()).capturedAt;
  } catch {
    return null;
  }
}

/**
 * The writes to `path` that the recording continues with from the current scene, each with how long the
 * scene it leads to took live (its main poll) and that poll's final body, so the UI can quote the app's own
 * recorded numbers (e.g. a run's wall time). Lets the UI offer only what was recorded next, named truthfully.
 */
export async function nextRecordedWrites(path: string): Promise<{ body: unknown; liveMs: number; final: unknown }[]> {
  if (!SAMPLE) return [];
  const m = await loadManifest();
  const now = scene();
  const target = normalizePath(path);
  const writes = m.entries.filter((e) => e.path === target && e.next !== undefined && e.scene === now);
  return Promise.all(
    writes.map(async (e) => {
      const poll = m.entries
        .filter((x) => x.scene === e.next && x.kind === 'poll' && x.clockOf === undefined)
        .sort((a, b) => b.ms - a.ms)[0];
      let final: unknown = null;
      if (poll) {
        const fx = JSON.parse(await readText(poll.file)) as PollFixture;
        try {
          final = JSON.parse(fx.snapshots.at(-1)?.body ?? 'null');
        } catch {
          final = null;
        }
      }
      return { body: e.body, liveMs: poll?.ms ?? 0, final };
    }),
  );
}
