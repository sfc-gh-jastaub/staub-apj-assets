// Builds the static sample for GitHub Pages: the app on the recordings in sample-data/, no Snowflake.
// Copied from the staub-asset-hub-add-new-project skill.
//
//   PAGES_BASE_PATH=/<repo>/try OUT_DIR=../docs/try node scripts/build-try.mjs
//
//   PAGES_BASE_PATH  required: the URL path the sample is served from, e.g.
//                      /teal-agentic-operations/try                (own repo, Pages from main /docs)
//                      /staub-apj-assets/my-demo/try               (folder of the hub repo, Pages from main /)
//   OUT_DIR          where the export goes (default docs/try). Replaced on every build.
//   SAMPLE_SRC       the recordings (default sample-data)
//   SITE_ROOT        the folder GitHub Pages publishes; gets .nojekyll (default: parent of OUT_DIR)
//   SAMPLE_PASSWORD  optional: encrypt every recording (AES-GCM, PBKDF2 key) and show a password gate
//   SAMPLE_EXPIRES   optional YYYY-MM-DD shown by the gate (a courtesy; the files stay readable to anyone with the password)
//
// next.config switches to a static export when NEXT_PUBLIC_SAMPLE=true (see the skill's Step 4), so API
// route handlers are left out and the export goes to .next-try/, leaving `next dev` and the live build alone.
import { execSync } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { randomBytes, pbkdf2Sync, createCipheriv } from 'node:crypto';

const basePath = (process.env.PAGES_BASE_PATH ?? '').replace(/\/$/, '');
if (!basePath.startsWith('/')) throw new Error('Set PAGES_BASE_PATH, e.g. /my-repo/try (see the header of this file)');
const outDir = resolve(process.env.OUT_DIR ?? 'docs/try');
const src = resolve(process.env.SAMPLE_SRC ?? 'sample-data');
const siteRoot = resolve(process.env.SITE_ROOT ?? dirname(outDir));
const password = process.env.SAMPLE_PASSWORD;
const built = resolve('.next-try');

const manifestPath = join(src, 'manifest.json');
if (!existsSync(manifestPath)) throw new Error(`No recordings at ${src}. Run scripts/capture-sample.mjs first.`);
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));

rmSync(built, { recursive: true, force: true });
execSync('npx next build', {
  stdio: 'inherit',
  env: {
    ...process.env,
    NEXT_PUBLIC_SAMPLE: 'true',
    NEXT_PUBLIC_BASE_PATH: basePath,
    NEXT_PUBLIC_DEMO_DATE: manifest.demoDate ?? '',
    NEXT_PUBLIC_SAMPLE_LOCKED: password ? 'true' : 'false',
    NEXT_PUBLIC_SAMPLE_EXPIRES: process.env.SAMPLE_EXPIRES ?? '',
    NEXT_TELEMETRY_DISABLED: '1',
  },
});
if (!existsSync(join(built, 'index.html'))) {
  throw new Error(`next build did not write ${built}/index.html. Is the NEXT_PUBLIC_SAMPLE branch in next.config set to output: 'export' with distDir '.next-try'?`);
}

rmSync(outDir, { recursive: true, force: true });
mkdirSync(dirname(outDir), { recursive: true });
cpSync(built, outDir, { recursive: true });
rmSync(built, { recursive: true, force: true });

// The recordings go in after the build so `next build` never copies a plaintext version into the export.
const sampleOut = join(outDir, 'sample');
cpSync(src, sampleOut, { recursive: true });

if (password) {
  // 12-byte IV + AES-256-GCM ciphertext (+ tag) per file; sample.ts derives the same key in the browser.
  const salt = randomBytes(16);
  const iterations = 310_000;
  const key = pbkdf2Sync(password, salt, iterations, 32, 'sha256');
  const walk = (dir) => readdirSync(dir).flatMap((n) => (statSync(join(dir, n)).isDirectory() ? walk(join(dir, n)) : [join(dir, n)]));
  for (const file of walk(sampleOut)) {
    const iv = randomBytes(12);
    const cipher = createCipheriv('aes-256-gcm', key, iv);
    const body = Buffer.concat([cipher.update(readFileSync(file)), cipher.final(), cipher.getAuthTag()]);
    writeFileSync(file, Buffer.concat([iv, body]));
  }
  writeFileSync(join(sampleOut, 'lock.json'), JSON.stringify({ salt: salt.toString('base64'), iterations }));
}

// GitHub Pages runs Jekyll on the published folder unless its root has .nojekyll, and Jekyll drops _next/.
writeFileSync(join(siteRoot, '.nojekyll'), '');

console.log(
  `Static sample → ${outDir}\n  base path ${basePath}\n  ${manifest.entries.length} recordings from ${manifest.capturedAt}` +
    (password ? '\n  recordings encrypted: the gate needs the password' : ''),
);
