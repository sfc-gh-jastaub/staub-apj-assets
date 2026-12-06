// The demo story the static sample replays: capture-sample.mjs drives the live console through it once and
// records every response into sample-data/. Scenes follow the README's demo flow (docs/demo-scenario.md).
//
//   npm run dev -- -p 3101          (live console with its Snowflake env; history pre-seeded first)
//   APP_URL=http://localhost:3101 npm run capture:sample
//
// Before capturing, the live demo must be at "Reset to start" with the pre-seeded history in place: one run
// per router outcome for the seed set (f01, f05, f07, f08) and the demo submissions AVAILABLE.

const SEED = ['f01', 'f05', 'f07', 'f08'];
const DOCS = { f07: ['payslip', 'bank_statement'] };
const docsOf = (fixture) => DOCS[fixture] ?? ['payslip', 'bank_statement', 'contract_of_sale'];

const state = (id) => `/api/runs/${encodeURIComponent(id)}/state`;
const seedRun = (fixture) => (ctx) => {
  const run = ctx.boot.runs.find((r) => r.FIXTURE_ID === fixture);
  if (!run) throw new Error(`No pre-seeded run for ${fixture}: pre-seed the live demo before capturing`);
  return run.RUN_ID;
};
const startedRun = (name) => (ctx) => ctx[name].runs[0].run_id;

/** The PDFs the submission card opens: from the library before a run, from the run's own stage prefix after. */
const libraryDocs = (fixture) =>
  docsOf(fixture).map((doc) => ({ file: `/api/documents?stage=library&fixture=${fixture}&doc=${doc}`, ext: 'pdf' }));
const runDocs = (runIdOf, fixture) =>
  docsOf(fixture).map((doc) => ({
    file: (ctx) => `/api/documents?stage=drop&runId=${encodeURIComponent(runIdOf(ctx))}&doc=${doc}`,
    ext: 'pdf',
  }));

/** A run, start to the point the console stops polling, with the run list on the same clock. */
const watch = (runIdOf) => ({
  poll: (ctx) => state(runIdOf(ctx)),
  everyMs: 1000,
  until: (body) => body && body.pollAgain === false,
  timeoutMs: 15 * 60_000,
  with: ['/api/bootstrap'],
});

export default {
  scenes: [
    {
      name: 'Opening: pre-seeded history, one run per router outcome',
      steps: [
        { get: '/api/bootstrap', save: 'boot' },
        ...SEED.map((f) => ({ get: (ctx) => state(seedRun(f)(ctx)) })),
        ...SEED.flatMap((f) => runDocs(seedRun(f), f)),
        // The next submissions up, as the Setup tab shows them before each run.
        ...['f02', 'f03', 'f04', 'f06'].flatMap(libraryDocs),
      ],
    },
    {
      name: 'Run now: autonomous, single submission',
      steps: [
        { post: '/api/demo', body: { action: 'runNow', mode: 'AUTONOMOUS', count: 1 }, save: 'solo' },
        watch(startedRun('solo')),
        ...runDocs(startedRun('solo'), 'f02'),
      ],
    },
    {
      name: 'Run now: gated, single submission (parks at act 4)',
      steps: [
        { post: '/api/demo', body: { action: 'runNow', mode: 'GATED', count: 1 }, save: 'gated' },
        watch(startedRun('gated')),
        // The autonomous run, finished, for anyone who clicks it in the portfolio from here on.
        { get: (ctx) => state(startedRun('solo')(ctx)) },
        ...runDocs(startedRun('gated'), 'f04'),
      ],
    },
    {
      name: 'Approve act 4 (parks at act 5)',
      steps: [
        {
          post: (ctx) => `/api/runs/${encodeURIComponent(startedRun('gated')(ctx))}/approve`,
          body: { actNo: 4, approvedBy: 'console' },
          text: (b) => `approve act ${b.actNo}`,
        },
        watch(startedRun('gated')),
      ],
    },
    {
      name: 'Approve act 5 (run completes)',
      steps: [
        {
          post: (ctx) => `/api/runs/${encodeURIComponent(startedRun('gated')(ctx))}/approve`,
          body: { actNo: 5, approvedBy: 'console' },
          text: (b) => `approve act ${b.actNo}`,
        },
        watch(startedRun('gated')),
      ],
    },
  ],
  // Put the live demo back for the next rehearsal: demo submissions returned, seeded history kept.
  after: [{ post: '/api/demo', body: { action: 'resetToStart' } }],
};
