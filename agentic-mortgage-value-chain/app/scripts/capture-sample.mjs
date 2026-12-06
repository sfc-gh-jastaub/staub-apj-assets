// Records what the static sample replays, by driving the live app (connected to Snowflake) through a
// story written in capture.config.mjs. Copied from the staub-asset-hub-add-new-project skill.
//
//   npm run dev                                    (another terminal, live app with its Snowflake env)
//   APP_URL=http://localhost:3000 node scripts/capture-sample.mjs [capture.config.mjs]
//
// The story is a list of scenes. Scene 0 is what the app shows when it opens. Every later scene starts
// with the action that moves the story on (approve, start a run, ask the agent); the steps after it are
// what the app reads in that scene. sample.ts replays the same story: an action moves the browser to its
// scene, and reads return what the live app returned there.
//
// Step types (paths and bodies can be functions of `ctx`, which holds every response saved with `save`):
//   { get: '/api/x', save?: 'name' }                       JSON read
//   { post|put|patch|delete: '/api/x', body?, save? }      write
//   { stream: '/api/ask', method?: 'POST', body?, text? }  streamed response (SSE / chunked), chunk by chunk with timings
//   { poll: '/api/runs/1/state', everyMs?: 1000, until: (body) => bool, timeoutMs?, with?: ['/api/list'] }   polled endpoint, as a timeline
//       `with`: other GETs the UI re-reads while the poll runs (e.g. a run list). Each is read at every tick and
//       recorded as its own timeline on the poll's clock, so a list and a run never disagree during replay.
//   { file: '/api/documents?doc=a', ext?: 'pdf' }          bytes the browser opens directly (<a>, <img>, <iframe>)
//   { wait: 5000 }                                         pause (e.g. let a background task finish)
// Any step: allowStatus: [404] to record an expected error. `text` (stream/write) is the free text the
// request is about, e.g. (body) => body.question; sample.ts uses it to answer off-script input.
//
// Writes sample-data/ (manifest.json, entries/, files/). build-try.mjs copies it into the static site.
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const configPath = resolve(process.argv[2] ?? 'capture.config.mjs');
const config = (await import(pathToFileURL(configPath).href)).default;
const APP = (process.env.APP_URL ?? config.appUrl ?? 'http://localhost:3000').replace(/\/$/, '');
const OUT = resolve(config.out ?? 'sample-data');
const TZ = config.timeZone ?? Intl.DateTimeFormat().resolvedOptions().timeZone;

/* ---------------- Shared with sample.ts: keep identical ---------------- */

function fnv1a(text) {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return (h >>> 0).toString(16).padStart(8, '0');
}

function normalizePath(input) {
  const url = new URL(input, 'http://sample.local');
  const params = [...url.searchParams.entries()].sort(([a, x], [b, y]) => (a === b ? x.localeCompare(y) : a.localeCompare(b)));
  const query = new URLSearchParams(params).toString();
  return query ? `${url.pathname}?${query}` : url.pathname;
}

function stable(value) {
  if (Array.isArray(value)) return `[${value.map(stable).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((k) => `${JSON.stringify(k)}:${stable(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value ?? null);
}

/* ---------------- Recording ---------------- */

const t0 = Date.now();
const log = (msg) => console.log(`[${String(Math.round((Date.now() - t0) / 1000)).padStart(4)}s] ${msg}`);
const entries = new Map();
let nextId = 1;
const ctx = {};

const EXT = { 'application/pdf': 'pdf', 'image/png': 'png', 'image/jpeg': 'jpg', 'image/svg+xml': 'svg', 'image/webp': 'webp', 'text/csv': 'csv' };
const extOf = (contentType) => EXT[(contentType ?? '').split(';')[0].trim()] ?? 'bin';
const resolveValue = (v) => (typeof v === 'function' ? v(ctx) : v);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function write(rel, data) {
  const file = join(OUT, rel);
  mkdirSync(join(file, '..'), { recursive: true });
  writeFileSync(file, data);
}

/** One entry per method + path + body + scene; a later recording replaces an earlier one. Returns its id. */
function addEntry(entry, payload) {
  const key = `${entry.method} ${entry.path} ${stable(entry.body)} ${entry.scene}`;
  const id = entries.get(key)?.id ?? nextId++;
  const file = entry.kind === 'file' ? entry.file : `entries/${id}.${entry.kind === 'json' ? 'json' : `${entry.kind}.json`}`;
  write(file, payload);
  entries.set(key, { id, ...entry, file });
  return id;
}

async function call(method, path, body) {
  const started = Date.now();
  const res = await fetch(APP + path, {
    method,
    headers: body === undefined ? {} : { 'content-type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { res, started };
}

function check(res, step, path) {
  if (res.ok || (step.allowStatus ?? []).includes(res.status)) return;
  throw new Error(`${path} returned ${res.status}. Fix the live app or add allowStatus: [${res.status}] if that is part of the story.`);
}

const METHODS = ['get', 'post', 'put', 'patch', 'delete'];

async function runStep(step, scene, isAction) {
  const where = isAction ? { scene: scene - 1, next: scene } : { scene };

  if (step.wait) {
    log(`  wait ${step.wait} ms`);
    return sleep(step.wait);
  }

  const verb = METHODS.find((m) => step[m] !== undefined);
  if (verb) {
    const path = normalizePath(resolveValue(step[verb]));
    const body = resolveValue(step.body);
    const method = verb.toUpperCase();
    log(`  ${method} ${path}`);
    const { res, started } = await call(method, path, body);
    const text = await res.text();
    check(res, step, path);
    if (step.save) ctx[step.save] = safeJson(text);
    addEntry(
      { method, path, body: method === 'GET' ? undefined : body, text: step.text?.(body), kind: 'json', status: res.status,
        contentType: res.headers.get('content-type') ?? 'application/json', ms: Date.now() - started, ...where },
      text,
    );
    return;
  }

  if (step.stream) {
    const path = normalizePath(resolveValue(step.stream));
    const body = resolveValue(step.body);
    const method = (step.method ?? (body === undefined ? 'GET' : 'POST')).toUpperCase();
    log(`  stream ${method} ${path}`);
    const { res, started } = await call(method, path, body);
    check(res, step, path);
    const events = [];
    const decoder = new TextDecoder();
    const reader = res.body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      events.push({ t: Date.now() - started, chunk: decoder.decode(value, { stream: true }) });
    }
    const all = events.map((e) => e.chunk).join('');
    if (step.save) ctx[step.save] = all;
    if (/"type"\s*:\s*"error"|^event:\s*error/m.test(all)) log(`  ⚠ the stream contains an error event; check it before publishing`);
    addEntry(
      { method, path, body, text: step.text?.(body), kind: 'stream', status: res.status,
        contentType: res.headers.get('content-type') ?? 'text/event-stream', ms: Date.now() - started, ...where },
      JSON.stringify({ events }),
    );
    log(`  → ${events.length} chunks in ${((Date.now() - started) / 1000).toFixed(1)} s`);
    return;
  }

  if (step.poll) {
    const path = normalizePath(resolveValue(step.poll));
    const every = step.everyMs ?? 1000;
    const timeout = step.timeoutMs ?? 10 * 60_000;
    const started = Date.now();
    const snapshots = [];
    const companions = (step.with ?? []).map((p) => ({ path: normalizePath(resolveValue(p)), snapshots: [] }));
    log(`  poll ${path} every ${every} ms${companions.length ? ` with ${companions.map((c) => c.path).join(', ')}` : ''}`);
    let last = 0;
    for (;;) {
      // Companions are read in parallel with the poll: sequential reads would stretch every tick, and a slow
      // tick merges state changes the UI would have shown.
      const [res, ...extra] = await Promise.all([
        fetch(APP + path, { cache: 'no-store' }),
        ...companions.map((c) => fetch(APP + c.path, { cache: 'no-store' })),
      ]);
      const text = await res.text();
      check(res, step, path);
      // Companions share this tick's time, so replay shows them changing together.
      const t = Date.now() - started;
      last = t;
      // Keep only changes: replay holds each snapshot until the next one is due.
      if (snapshots.at(-1)?.body !== text) snapshots.push({ t, status: res.status, body: text });
      for (const [i, c] of companions.entries()) {
        const r = extra[i];
        const b = await r.text();
        check(r, step, c.path);
        if (c.snapshots.at(-1)?.body !== b) c.snapshots.push({ t, status: r.status, body: b });
      }
      const done = step.until ? step.until(safeJson(text), ctx) : true;
      if (done) break;
      if (Date.now() - started > timeout) throw new Error(`${path} never met its until() within ${timeout} ms`);
      await sleep(every);
    }
    if (step.save) ctx[step.save] = safeJson(snapshots.at(-1).body);
    const primary = addEntry(
      { method: 'GET', path, kind: 'poll', status: snapshots.at(-1).status, contentType: 'application/json',
        ms: Date.now() - started, ...where },
      JSON.stringify({ snapshots }),
    );
    for (const c of companions) {
      // End on the poll's last tick so both timelines are scaled over the same span.
      const end = c.snapshots.at(-1);
      if (end.t !== last) c.snapshots.push({ ...end, t: last });
      addEntry(
        { method: 'GET', path: c.path, kind: 'poll', status: end.status, contentType: 'application/json',
          ms: Date.now() - started, clockOf: primary, ...where },
        JSON.stringify({ snapshots: c.snapshots }),
      );
    }
    log(`  → ${snapshots.length} distinct states in ${((Date.now() - started) / 1000).toFixed(1)} s`);
    return;
  }

  if (step.file) {
    const path = normalizePath(resolveValue(step.file));
    log(`  file ${path}`);
    const { res, started } = await call('GET', path);
    check(res, step, path);
    const bytes = Buffer.from(await res.arrayBuffer());
    const contentType = res.headers.get('content-type') ?? 'application/octet-stream';
    // Same name sample.ts's assetUrl() computes, so <a href> / <img src> can point straight at it.
    const file = `files/${fnv1a(`GET ${path}`)}.${step.ext ?? extOf(contentType)}`;
    addEntry({ method: 'GET', path, kind: 'file', status: res.status, contentType, file, ms: Date.now() - started, ...where }, bytes);
    return;
  }

  throw new Error(`Unknown step: ${JSON.stringify(step)}`);
}

function safeJson(text) {
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}

/* ---------------- Run the story ---------------- */

rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });
log(`capturing ${config.scenes.length} scenes from ${APP} → ${OUT}`);

for (const [i, scene] of config.scenes.entries()) {
  log(`scene ${i}: ${scene.name}`);
  for (const [j, step] of scene.steps.entries()) await runStep(step, i, i > 0 && j === 0);
}

// `after` puts the live app back (e.g. reset) for the next rehearsal. Not recorded.
if (config.after) {
  log('after: putting the live app back (not recorded)');
  for (const step of config.after) {
    const verb = METHODS.find((m) => step[m] !== undefined);
    if (!verb) throw new Error(`after: only get/post/put/patch/delete steps, not ${JSON.stringify(step)}`);
    const path = normalizePath(resolveValue(step[verb]));
    log(`  ${verb.toUpperCase()} ${path}`);
    const { res } = await call(verb.toUpperCase(), path, resolveValue(step.body));
    check(res, step, path);
  }
}

const now = new Date();
const manifest = {
  capturedAt: now.toISOString(),
  demoDate: now.toLocaleDateString('en-CA', { timeZone: TZ }),
  scenes: config.scenes.map((s) => s.name),
  entries: [...entries.values()].sort((a, b) => a.id - b.id),
};
writeFileSync(join(OUT, 'manifest.json'), JSON.stringify(manifest, null, 1));
log(`done: ${manifest.entries.length} recordings in ${OUT}/ (demo date ${manifest.demoDate}, ${TZ})`);
