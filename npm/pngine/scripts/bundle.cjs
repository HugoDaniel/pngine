#!/usr/bin/env node

/**
 * PNGine bundle script.
 *
 * Build profiles:
 * - viewer: lean production viewer API (embedded-executor payloads)
 * - dev: full-feature browser API (shared fallback + diagnostics)
 * - core: low-level runtime API
 * - executor: advanced executor helper API
 *
 * Usage:
 *   node scripts/bundle.cjs         # production build
 *   node scripts/bundle.cjs --debug # debug build
 */

const fs = require('fs');
const path = require('path');
const { execSync } = require('child_process');
const { gzipSync } = require('zlib');

const SRC_DIR = path.join(__dirname, '../src');
// PNGINE_BUNDLE_DIST_DIR is an opt-in redirect used by
// scripts/gen-play-runtime.mjs --dist so a test build never unlinks files in
// the shared npm/pngine/dist/ that other tests read concurrently. Unset means
// the historical ../dist location.
// Canonicalize to the real path: macOS temp dirs live under /var/folders, a symlink to /private/var/folders, and esbuild resolves the importer through the real path one component deeper, so relative imports computed from the symlinked path climb one ../ short.
const DIST_DIR = (() => {
  const requested = process.env.PNGINE_BUNDLE_DIST_DIR
    ? path.resolve(process.env.PNGINE_BUNDLE_DIST_DIR)
    : path.join(__dirname, '../dist');
  if (!fs.existsSync(requested)) {
    fs.mkdirSync(requested, { recursive: true });
  }
  try {
    return fs.realpathSync(requested);
  } catch {
    return requested;
  }
})();
const DEBUG = process.argv.includes('--debug');

// Resolve esbuild binary: prefer local node_modules, fall back to global
const ESBUILD = (() => {
  const localBin = path.join(__dirname, '../../../node_modules/.bin/esbuild');
  if (fs.existsSync(localBin)) return localBin;
  return 'esbuild';
})();

console.log(`Bundling PNGine (${DEBUG ? 'debug' : 'production'})...\n`);

function cleanupDist() {
  const generatedFiles = [
    'viewer.mjs',
    'viewer.mjs.map',
    'dev.mjs',
    'dev.mjs.map',
    'core.mjs',
    'core.mjs.map',
    'executor.mjs',
    'executor.mjs.map',
    'mini.mjs',
    'mini.mjs.map',
    'mini-no-audio.mjs',
    'mini-no-audio.mjs.map',
    'index.js', // pre-type:module stale artifact
    'index.cjs',
    'index.mjs',
    'index.d.ts',
    'viewer.d.ts',
    'dev.d.ts',
    'core.d.ts',
    'executor.d.ts',
    'mini.d.ts',
    'mini-no-audio.d.ts',
    // Removed compatibility outputs (keep cleaning stale artifacts).
    'browser.mjs',
    'browser.mjs.map',
    'embedded.mjs',
    'embedded.mjs.map',
    'embedded.d.ts',
  ];

  for (const file of generatedFiles) {
    const fullPath = path.join(DIST_DIR, file);
    if (fs.existsSync(fullPath)) {
      fs.unlinkSync(fullPath);
    }
  }

  for (const file of fs.readdirSync(DIST_DIR)) {
    if (/^_worker-.*\.mjs(\.map)?$/.test(file) || /^_worker-entry-.*\.js$/.test(file) || /^_.*-source\.mjs$/.test(file)) {
      fs.unlinkSync(path.join(DIST_DIR, file));
    }
  }
}

cleanupDist();

function normalizeImportPath(p) {
  const clean = p.split(path.sep).join('/');
  if (clean.startsWith('.')) return clean;
  return `./${clean}`;
}

function runEsbuild(entry, outfile, opts = {}) {
  const args = [
    ESBUILD,
    entry,
    `--outfile=${outfile}`,
    '--bundle',
    '--format=esm',
    '--target=es2020',
  ];

  if (!DEBUG) {
    args.push('--minify');
    args.push('--define:DEBUG=false');
    args.push('--drop:debugger');
  } else {
    args.push('--sourcemap');
    args.push('--define:DEBUG=true');
  }

  const embeddedOnly = opts.embeddedOnly === true ? 'true' : 'false';
  args.push(`--define:EMBEDDED_ONLY=${embeddedOnly}`);

  if (opts.define) {
    for (const [k, v] of Object.entries(opts.define)) {
      args.push(`--define:${k}=${v}`);
    }
  }

  if (opts.external) {
    for (const ext of opts.external) {
      args.push(`--external:${ext}`);
    }
  }

  try {
    execSync(args.join(' '), { stdio: 'pipe' });
    return true;
  } catch (e) {
    console.error(`esbuild failed for ${path.basename(outfile)}: ${e.message}`);
    return false;
  }
}

function sizeInfo(filepath) {
  // One gzip definition with the metrics report (scripts/report-pngine-metrics.mjs
  // and docs/measuring.md): Node's zlib at its default level. The old external
  // `gzip -c` produced a different number for the same bytes (31.9 vs 32.1 KB
  // for viewer.mjs), so a reader who built saw a size the docs denied.
  const bytes = fs.readFileSync(filepath);
  return { raw: bytes.length, gzipped: gzipSync(bytes).length };
}

function stripImports(code) {
  return code.replace(/^import\s+.*?from\s+['"].*?['"];?\s*$/gm, '');
}

function stripExports(code) {
  let out = code;
  out = out.replace(/^export\s+(const|let|var|function|class|async\s+function)/gm, '$1');
  out = out.replace(/^export\s+default\s+/gm, '');
  out = out.replace(/^export\s+\{[^}]*\};?\s*$/gm, '');
  return out;
}

// Assert the inlined profile bundle is import-CLOSED: every `./x.js` a
// concatenated module imports is itself concatenated.
//
// stripImports() deletes each `import … from './x.js'` line on the assumption
// that x.js appears in the same concatenation. When it does not, the imported
// names survive as FREE IDENTIFIERS — and nothing downstream objects: esbuild
// treats an undefined identifier as a global, warns nothing, and (being unable
// to prove it local) leaves it unmangled. The bundle builds clean and throws
// ReferenceError at runtime, only on the path that reaches the call.
//
// That shipped. audio.js and worker-errors.js were imported by init.js and
// viewer-init.js but never listed here, so in every published viewer/dev bundle
// the post-init `worker.onmessage` threw on the first message it handled —
// taking out onError delivery (shader errors, GPU errors) and onQueryResult —
// while any pNGa-audio payload failed init outright. src/ was fine throughout;
// only the bundle was broken, which is exactly what the node tests don't load.
//
// So: check the closure rather than trusting the hand-maintained read list.
function assertInlineClosure(profile, modules) {
  const missing = [];
  for (const [file, code] of Object.entries(modules)) {
    for (const m of code.matchAll(/^import\s+.*?from\s+['"]\.\/([\w-]+\.js)['"]/gm)) {
      if (!(m[1] in modules)) missing.push(`${file} imports ./${m[1]}`);
    }
  }
  if (missing.length) {
    console.error(`\n=== INLINE CLOSURE FAILED (${profile}) ===`);
    for (const m of missing) console.error(`  x ${m}, which is not concatenated into the bundle`);
    console.error(
      '\nIts imported names would survive as undefined globals and throw\n' +
      'ReferenceError at runtime. Read the module in buildInlinedProfileBundle\n' +
      'and add it to the concatenation (before the block that uses it).',
    );
    process.exit(1);
  }
}

function inlineWorkerInit(code) {
  return stripImports(stripExports(code))
    .replace(
      /new\s+Worker\s*\(\s*getWorkerUrl\s*\(\s*\)\s*,\s*\{\s*type:\s*["']module["']\s*\}\s*\)/g,
      'new Worker(createWorkerBlobUrl())'
    )
    .replace(
      /function\s+getWorkerUrl\s*\(\s*\)\s*\{[\s\S]*?return[^}]+\}/,
      'function getWorkerUrl() { return createWorkerBlobUrl(); }'
    );
}

function buildWorkerBundle(name, embeddedOnly, workerFile) {
  const workerEntry = path.join(DIST_DIR, `_worker-entry-${name}.js`);
  const workerOut = path.join(DIST_DIR, `_worker-${name}.mjs`);

  const relGpu = normalizeImportPath(path.relative(DIST_DIR, path.join(SRC_DIR, 'gpu.js')));
  const relLoader = normalizeImportPath(path.relative(DIST_DIR, path.join(SRC_DIR, 'loader.js')));
  const relWorker = normalizeImportPath(path.relative(DIST_DIR, path.join(SRC_DIR, workerFile)));

  fs.writeFileSync(workerEntry, `import '${relGpu}';\nimport '${relLoader}';\nimport '${relWorker}';\n`);

  if (!runEsbuild(workerEntry, workerOut, { embeddedOnly })) {
    process.exit(1);
  }

  const workerCode = fs.readFileSync(workerOut, 'utf-8');
  fs.unlinkSync(workerEntry);
  fs.unlinkSync(workerOut);
  return workerCode;
}

function buildInlinedProfileBundle(config) {
  const {
    name,
    title,
    embeddedOnly,
    workerFile,
    initFile,
    includeLoader,
    includePassProfile,
    exportBlock,
  } = config;

  const workerCode = buildWorkerBundle(name, embeddedOnly, workerFile);
  const pngChunksCode = fs.readFileSync(path.join(SRC_DIR, 'png-chunks.js'), 'utf-8');
  const envelopeCode = fs.readFileSync(path.join(SRC_DIR, 'envelope.js'), 'utf-8');
  const payloadsCode = fs.readFileSync(path.join(SRC_DIR, 'payloads.js'), 'utf-8');
  const inflateCode = fs.readFileSync(path.join(SRC_DIR, 'inflate.js'), 'utf-8');
  const detectCode = fs.readFileSync(path.join(SRC_DIR, 'detect.js'), 'utf-8');
  const extractCode = fs.readFileSync(path.join(SRC_DIR, 'extract.js'), 'utf-8');
  const errorsCode = fs.readFileSync(path.join(SRC_DIR, 'errors.js'), 'utf-8');
  const playbackCode = fs.readFileSync(path.join(SRC_DIR, 'playback-state.js'), 'utf-8');
  const pacingCode = fs.readFileSync(path.join(SRC_DIR, 'playback-pacing.js'), 'utf-8');
  const driverCode = fs.readFileSync(path.join(SRC_DIR, 'playback-driver.js'), 'utf-8');
  const animCode = fs.readFileSync(path.join(SRC_DIR, 'anim.js'), 'utf-8');
  const audioCode = fs.readFileSync(path.join(SRC_DIR, 'audio.js'), 'utf-8');
  const workerErrorsCode = fs.readFileSync(path.join(SRC_DIR, 'worker-errors.js'), 'utf-8');
  const initCoreCode = fs.readFileSync(path.join(SRC_DIR, 'init-core.js'), 'utf-8');
  const initCode = fs.readFileSync(path.join(SRC_DIR, initFile), 'utf-8');
  // The host half of pass profiling (Clock plan §4): dev only. The collector
  // itself reaches the viewer through no path at all — worker-viewer.js never
  // imports pass-profile.js — so the default viewer stays free of it (VGPU-18).
  const passProfileCode = includePassProfile
    ? fs.readFileSync(path.join(SRC_DIR, 'pass-profile-host.js'), 'utf-8')
    : '';
  const loaderCode = includeLoader
    ? fs.readFileSync(path.join(SRC_DIR, 'loader.js'), 'utf-8')
    : '';

  assertInlineClosure(name, {
    'png-chunks.js': pngChunksCode,
    'envelope.js': envelopeCode,
    'payloads.js': payloadsCode,
    'inflate.js': inflateCode,
    'detect.js': detectCode,
    'extract.js': extractCode,
    'errors.js': errorsCode,
    'playback-state.js': playbackCode,
    'playback-pacing.js': pacingCode,
    'playback-driver.js': driverCode,
    'anim.js': animCode,
    'audio.js': audioCode,
    'worker-errors.js': workerErrorsCode,
    'init-core.js': initCoreCode,
    [initFile]: initCode,
    ...(includeLoader ? { 'loader.js': loaderCode } : {}),
    ...(includePassProfile ? { 'pass-profile-host.js': passProfileCode } : {}),
  });

  const source = `
/**
 * PNGine ${title} Bundle
 * ${DEBUG ? 'Debug build' : 'Production build'}
 * Generated by bundle.cjs (deterministic — do not edit)
 */

const WORKER_CODE = ${JSON.stringify(workerCode)};

// One blob URL per document, shared by every instance. A blob URL is rooted in
// the document's URL registry until it is revoked, and the blob it names holds
// the whole worker source — so minting one per pngine() call (with no
// revokeObjectURL anywhere) grew without bound in an SPA or a multi-embed page.
// Memoizing beats revoke-after-construct: there is no timing argument to get
// wrong, and the worker source is identical for every instance anyway.
let WORKER_URL = null;
function createWorkerBlobUrl() {
  return WORKER_URL ??= URL.createObjectURL(new Blob([WORKER_CODE], { type: 'application/javascript' }));
}

// === png-chunks.js ===
${stripImports(stripExports(pngChunksCode))}

// === envelope.js ===
${stripImports(stripExports(envelopeCode))}

// === payloads.js ===
${stripImports(stripExports(payloadsCode))}

// === inflate.js ===
${stripImports(stripExports(inflateCode))}

// === detect.js ===
${stripImports(stripExports(detectCode))}

// === extract.js ===
${stripImports(stripExports(extractCode))}

${includeLoader ? `// === loader.js ===\n${stripImports(stripExports(loaderCode))}\n` : ''}
// === errors.js ===
${stripImports(stripExports(errorsCode))}

// === playback-state.js ===
${stripImports(stripExports(playbackCode))}

// === playback-pacing.js ===
${stripImports(stripExports(pacingCode))}

// === playback-driver.js ===
${stripImports(stripExports(driverCode))}

// === anim.js ===
${stripImports(stripExports(animCode))}

// === audio.js ===
${stripImports(stripExports(audioCode))}

// === worker-errors.js ===
${stripImports(stripExports(workerErrorsCode))}

// === init-core.js ===
${stripImports(stripExports(initCoreCode))}

// === ${initFile} ===
${inlineWorkerInit(initCode)}

${includePassProfile ? `// === pass-profile-host.js ===\n${stripImports(stripExports(passProfileCode))}\n` : ''}
// === Exports ===
${exportBlock}
`;

  const sourcePath = path.join(DIST_DIR, `_${name}-source.mjs`);
  const outPath = path.join(DIST_DIR, `${name}.mjs`);

  fs.writeFileSync(sourcePath, source);
  if (!runEsbuild(sourcePath, outPath, { embeddedOnly })) {
    process.exit(1);
  }
  fs.unlinkSync(sourcePath);

  return outPath;
}

function writeNodeStubs() {
  console.log('5. Creating Node.js stubs...');

  // The format detectors are single-sourced from src/detect.js — inline its
  // source (CJS: strip the `export ` keywords; ESM: verbatim) so the stubs
  // can't drift from extract.js the way the old hand-copied checks did.
  const detectSource = fs.readFileSync(path.join(SRC_DIR, 'detect.js'), 'utf-8');
  const detectCjs = stripExports(detectSource);
  // The error family is single-sourced from src/errors.js the same way: the
  // Node stubs inline the real classes instead of a second hand-written copy,
  // so `instanceof` and every field agree with the browser bundles.
  const errorsSource = fs.readFileSync(path.join(SRC_DIR, 'errors.js'), 'utf-8');
  const errorsCjs = stripExports(errorsSource);

  const nodeStub = `
${detectCjs}

${errorsCjs}

// The refusal surface of the Node entry points that mean REAL headless
// rendering (VGPU-03, the decider's ruling §4). A missing backend is a named
// host-capability failure, not an "unsupported media" hint and not a fake
// success; the exact fields are the public contract, so keep them here rather
// than in each verb.
const HEADLESS_REFUSAL_MESSAGE =
  'No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read.';

const headlessRefusal = (operation) => () =>
  Promise.reject(new PngineCapabilityError({
    code: 'headless-backend-unavailable',
    operation,
    message: HEADLESS_REFUSAL_MESSAGE,
  }));

const browserOnly = () => { throw new Error('PNGine requires browser with WebGPU'); };

// close() is cleanup, not rendering: it settles even though no instance was
// ever created. A successful close is not a successful render (ruling §4).
const close = () => Promise.resolve();

module.exports = {
  PngineError,
  PngineCapabilityError,
  PngineReadbackError,
  PngineBackpressureError,
  PngineBeforeDrawError,
  PngineGPUError,
  PngineInitError,
  PngineRestartError,
  PngineShaderError,
  pngine: headlessRefusal('load'),
  load: headlessRefusal('load'),
  destroy: browserOnly,
  draw: headlessRefusal('draw'),
  readTexture: headlessRefusal('readTexture'),
  close,
  play: browserOnly,
  pause: browserOnly,
  stop: browserOnly,
  seek: browserOnly,
  setFrame: browserOnly,
  setUniform: browserOnly,
  setUniforms: browserOnly,
  getUniforms: browserOnly,
  writeBuffer: browserOnly,
  setPointer: browserOnly,
  getBuffers: browserOnly,
  writeTexture: browserOnly,
  getTextures: browserOnly,
  getStats: browserOnly,
  restart: browserOnly,
  restartSettled: browserOnly,
  captureFrame: browserOnly,
  extractBytecode: browserOnly,
  isPng,
  isZip,
  isPngb,
  detectFormat,
};
`;

  const nodeStubEsm = `
${detectSource}

${errorsSource}

const HEADLESS_REFUSAL_MESSAGE =
  'No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read.';

const headlessRefusal = (operation) => () =>
  Promise.reject(new PngineCapabilityError({
    code: 'headless-backend-unavailable',
    operation,
    message: HEADLESS_REFUSAL_MESSAGE,
  }));

const browserOnly = () => { throw new Error('PNGine requires browser with WebGPU'); };

export const load = headlessRefusal('load');
export const pngine = load;
export const destroy = browserOnly;
export const draw = headlessRefusal('draw');
export const readTexture = headlessRefusal('readTexture');
export const close = () => Promise.resolve();
export const play = browserOnly;
export const pause = browserOnly;
export const stop = browserOnly;
export const seek = browserOnly;
export const setFrame = browserOnly;
export const setUniform = browserOnly;
export const setUniforms = browserOnly;
export const getUniforms = browserOnly;
export const writeBuffer = browserOnly;
export const setPointer = browserOnly;
export const getBuffers = browserOnly;
export const writeTexture = browserOnly;
export const getTextures = browserOnly;
export const getStats = browserOnly;
export const restart = browserOnly;
export const restartSettled = browserOnly;
export const captureFrame = browserOnly;
export const extractBytecode = browserOnly;
`;

  fs.writeFileSync(path.join(DIST_DIR, 'index.cjs'), nodeStub);
  fs.writeFileSync(path.join(DIST_DIR, 'index.mjs'), nodeStubEsm);
}

// The .d.ts strings live in scripts/type-defs.cjs — the published API surface
// for TypeScript callers, gated against the runtime by
// tests/npm/types-surface.test.js (module exports, dispatcher methods,
// instance getters, the init files' documented options, the worker's reply
// keys). An option missing there is an option an object literal cannot pass,
// because excess-property checks reject it.
function writeTypeDefs() {
  console.log('6. Creating TypeScript definitions...');
  const { viewerTypes, devTypes, coreTypes, executorTypes, miniTypes } = require('./type-defs.cjs');

  fs.writeFileSync(path.join(DIST_DIR, 'index.d.ts'), viewerTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'viewer.d.ts'), viewerTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'dev.d.ts'), devTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'core.d.ts'), coreTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'executor.d.ts'), executorTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'mini.d.ts'), miniTypes);
  fs.writeFileSync(path.join(DIST_DIR, 'mini-no-audio.d.ts'), miniTypes);
}

console.log('1. Building viewer profile...');
const viewerOut = buildInlinedProfileBundle({
  name: 'viewer',
  title: 'Viewer',
  embeddedOnly: true,
  workerFile: 'worker-viewer.js',
  initFile: 'viewer-init.js',
  includeLoader: false,
  exportBlock: `
export { pngine, destroy };
export { draw, captureFrame, play, pause, stop, seek, setFrame, setUniform, setUniforms, getUniforms, writeBuffer, setPointer, getBuffers, writeTexture, getTextures, getStats, restart, restartSettled };
export { extractBytecode, detectFormat, isPng, isZip, isPngb };
export { PngineError, PngineCapabilityError, PngineReadbackError, PngineBackpressureError, PngineBeforeDrawError, PngineGPUError, PngineInitError, PngineRestartError, PngineShaderError };
export { payloadsOf };`,
});

console.log('2. Building dev profile...');
const devOut = buildInlinedProfileBundle({
  name: 'dev',
  title: 'Dev',
  embeddedOnly: false,
  workerFile: 'worker.js',
  initFile: 'init.js',
  includeLoader: true,
  includePassProfile: true,
  exportBlock: `
export { pngine, destroy };
export { draw, captureFrame, play, pause, stop, seek, setFrame, setUniform, setUniforms, getUniforms, writeBuffer, setPointer, getBuffers, writeTexture, getTextures, getStats, restart, restartSettled };
export { setPassProfile, getPassProfile };
export { extractBytecode, detectFormat, isPng, isZip, isPngb };
export { parsePayload, preflightPayload, createExecutor, getExecutorImports, getExecutorVariantName };
export { PngineError, PngineCapabilityError, PngineReadbackError, PngineBackpressureError, PngineBeforeDrawError, PngineGPUError, PngineInitError, PngineRestartError, PngineShaderError };
export { payloadsOf };`,
});

console.log('3. Building core/executor profiles...');
const coreOut = path.join(DIST_DIR, 'core.mjs');
if (!runEsbuild(path.join(SRC_DIR, 'core.js'), coreOut, { embeddedOnly: true })) {
  process.exit(1);
}

const executorOut = path.join(DIST_DIR, 'executor.mjs');
if (!runEsbuild(path.join(SRC_DIR, 'executor.js'), executorOut, { embeddedOnly: false })) {
  process.exit(1);
}

console.log('4. Building mini profile...');
const miniOut = path.join(DIST_DIR, 'mini.mjs');
if (!runEsbuild(path.join(SRC_DIR, 'mini.js'), miniOut, { embeddedOnly: true, define: { AUDIO: 'true' } })) {
  process.exit(1);
}

console.log('4b. Building mini-no-audio profile...');
const miniNoAudioOut = path.join(DIST_DIR, 'mini-no-audio.mjs');
if (!runEsbuild(path.join(SRC_DIR, 'mini.js'), miniNoAudioOut, { embeddedOnly: true, define: { AUDIO: 'false' } })) {
  process.exit(1);
}

writeNodeStubs();
writeTypeDefs();

console.log('\n=== Bundle Sizes ===\n');

const files = [
  ['viewer.mjs', viewerOut],
  ['dev.mjs', devOut],
  ['core.mjs', coreOut],
  ['executor.mjs', executorOut],
  ['mini.mjs', miniOut],
  ['mini-no-audio.mjs', miniNoAudioOut],
  ['index.cjs (node stub)', path.join(DIST_DIR, 'index.cjs')],
];

for (const [label, file] of files) {
  const info = sizeInfo(file);
  const rawKb = (info.raw / 1024).toFixed(1);
  const gzKb = (info.gzipped / 1024).toFixed(1);
  if (label.includes('node stub')) {
    console.log(`${label}: ${rawKb} KB`);
  } else {
    console.log(`${label}: ${rawKb} KB (${gzKb} KB gzipped)`);
  }
}

if (DEBUG) {
  console.log('\n[Debug build - includes source maps]');
}

// Size gates (item 4.2 / A8): production bundles must stay under budget.
// A budget is the label's exact measured final raw size after a deliberate
// runtime change — no rounding and no headroom. Only an implementer of that
// change may propose the move, in the same reviewed change; the durable rule
// is CONTRIBUTING.md §20. A bundle growing past its budget is either a
// regression or a deliberate feature cost — both should be a conscious,
// measured budget bump here, not a silent creep. Skipped for --debug builds
// (source maps + no minify make the sizes meaningless as a gate).
// Sibling to the executor budget guard in build.zig (item 4.2 / C7b).
if (!DEBUG) {
  const SIZE_BUDGETS = {
    // viewer/dev bumped 2026-07-19 (+1.2 KB): audio.js and worker-errors.js are
    // now actually concatenated into them. The bundles were previously UNDER
    // budget only because they were missing code they call — see
    // assertInlineClosure. Paying for it is the fix, not a regression.
    // viewer/core nudged again same-day (+200/+100): decodeWasmArgs replaced a
    // decode loop that was wrong in four ways and gave every runtime-arg
    // #wasmCall zero arguments. The feature did not work before; this is the
    // first build in which it costs anything.
    // Bumped 2026-07-19 (+600/+400/+700) for the gpu-queue-commands.js split.
    // This one buys NO runtime feature — it is spent on the ops-bag accessors
    // the extracted module reads closure state through. What it buys instead is
    // testability: with dispatch() inside the gpu.js closure, opcodes 0x20-0xFF
    // could not be driven from a test at all, so command-buffer-widths.test.js
    // now pins all 49 commands against the Zig emitter rather than the 37 that
    // happened to already live in a module. Judged worth ~1% of the viewer.
    // core/viewer/dev bumped 2026-07-20 (+200 each): set_pass_clear_values
    // (0x52) — authored depth/stencil clear values reach the runtime
    // (docs/plans/spec/02). A real feature cost, partly offset by deleting the
    // dead BLEND_FACTOR/BLEND_OPERATION tables (spec/08 item 1).
    // viewer/dev +200 again same day: canvasAlphaMode() — the (canvas
    // :alpha-mode …) header flag reaches every configure site (spec/04).
    // core +200 same day: canvasAlphaMode re-exported from the core profile —
    // configureCanvas's doc says "pass canvasAlphaMode(bytecode)", so the
    // bundle that doc ships in must actually export it.
    // viewer/dev/core bumped 2026-08-07 (+1400/+1400/+800) for the browser
    // resource-lifetime work. What it buys, in rough order of bytes: the
    // acknowledged worker teardown (destroy() waits for MSG.DESTROYED so
    // handleDestroy's device.destroy() actually runs — it was dead code),
    // destroy() emptying the instance's internal bag, the AbortController the
    // seven pointer/key listeners now register through, the per-(bind group,
    // pipeline) auto-layout cache, guards on the five unguarded create
    // handlers, and the extra release work in gpu.destroy(). All of it is
    // teardown and lifetime correctness, none of it runs per frame.
    // +1000/+1000/+300 again, same day, for the stats channel: getStats(p) and
    // the worker's MSG.STATS reply. That is observability rather than
    // correctness, and it is the deliverable for long-running sessions —
    // `gpu.live.*` flat while `gpu.executed` climbs is a property a soak can
    // assert, where heap size cannot (a GPU object is a few bytes of JS wrapper
    // over driver memory the heap never sees).
    // viewer/dev/core bumped 2026-08-14 (+400/+400/+100) for LEAK-06: the
    // dispatch queue in worker-core (one Worker message at a time, superseded
    // rAF draws dropped) and the `alive` flag gpu.js's execute loop and its two
    // async creates check. Both are ordering correctness rather than features —
    // pre-§350, eight reloads of a textured payload overlapped NINE handler
    // bodies, stranded seven decoded ImageBitmaps in replaced dispatchers, and
    // desynced the shared WASM command buffer ("unknown GPU command 0x0").
    // viewer/dev/core +600 and mini +100 on 2026-08-16 for spec/09 step D: the
    // render-pass clear value widened from 4×u8 to 4×f32, which means two new
    // command opcodes (0x53/0x54) decoded alongside the two they replace. The
    // legacy pair stays because docs/abi.md clause 1 makes opcode layouts
    // append-only and this runtime decodes every executor ever shipped — so
    // most of these bytes are the price of NOT breaking old payloads, not the
    // price of the feature. mini pays less: pNGf is versioned rather than
    // frozen, so it carries the f32 arm alone and refuses a v1 chunk outright.
    // viewer/dev +400 each on 2026-08-19 (third leak pass): recovery releases
    // the stack it replaces, a failed load's dispatcher is not inherited
    // (`gpuDirty`), self-recovery rides the dispatch FIFO, `scoped()` pops its
    // error scope in a `finally`, and a failed worker bring-up detaches its
    // listeners. Lifecycle correctness, ~100–230 B minified.
    // viewer/dev/core bumped 2026-09-02 (+3400/+3500/+3700 over two commits)
    // for two things found together. First, the gate was already RED on a
    // clean tree at 6a29562 by +285/+406/+500 (esbuild 0.24.2) — the blind
    // spot this comment block records twice already: nothing in `npm test`
    // runs it. Second, host buffer writes (gpu-host-write.js,
    // docs/plans/public-write-buffer.md): ~2.9 KB minified per bundle. The
    // name map, pools (one member, the active member, every member), the
    // getBuffers listing, and the eight refusal messages a host hears instead
    // of a silent no-op — unknown name, frame-written, bad pool member, no
    // copy-dst (with the fix spelled out), misaligned, out of range. About
    // 1.1 KB of it is the messages, which are the feature. core also gains
    // setOnError, without which its writeBuffers would have been exactly the
    // silent no-op the plan's D6 forbids. viewer/dev +400 more, same day, for
    // the worker seam: `buffers` on the draw message (applied inside the
    // render lock, with the frame counter), the supersession exemption, and
    // the GET_BUFFERS/BUFFERS pair. All three +300 on 2026-09-03 for the
    // block reader: parseUniformTable's third key, `buffers`, read behind
    // header flag bit 4 and bounded by the section end. viewer/dev +1000 the
    // same day for the public surface: writeBuffer(p, name, bytes, opts) and
    // getBuffers(p) in anim.js, `buffers` on the draw message, and the
    // `redraw: false` store both APIs now share (setUniform's doc promised it
    // from the first commit; the branch was a no-op). ~1 KB minified, a third
    // of it the three TypeErrors a malformed call gets before anything posts.
    // core +300 2026-09-03 (measured +80): setUniform's refusals reach onError
    // (source "set-uniform") instead of a DEBUG-gated console.warn — the same
    // route writeBuffer's take. Three message strings, no per-frame cost; a
    // typo in a uniform name used to ship a write that never landed with no
    // signal to the host (docs/plans/archive/api-audit-2026-09.md finding 5).
    // dev +200 on 2026-09-05 (measured +235 on all three; viewer and core had
    // the room): getUniforms speaks names — each field's type as WGSL spells
    // it and its buffer by its `(buffer :name …)` — where the reply carried
    // the wire tag and the dispatcher id, neither of which anything public
    // accepts. The 14-name table, indexed by tag, is also what setUniform's
    // "could not be packed" refusal names the type with.
    // viewer/dev bumped 2026-10-05 (+2900/+2800) for payloads.js, the 02.C2
    // payload walker: legacy-letter mapping, pNGx envelope records, continued
    // chains, the CRC/bounds framing preflight (finding 2) and the PNG
    // signature gate (finding 7). It was concatenated into both profiles at
    // f3d7f4cd but never built. The same blind spot is recorded twice above:
    // nothing in `npm test` runs the bundler, so the bundles were UNDER
    // budget only because they were missing the code they export. Paying for
    // it is the fix, not a regression.
    // +500 each 2026-10-05: setPointer(p, lanes), the posted-pointer seam (ask
    // 05). The verb, its two refusals before anything changes, and the export
    // line are +443 B minified on both profiles (59112 -> 59555 viewer,
    // 63954 -> 64397 dev), a real feature cost, not a regression.
    // viewer/dev +2000/+2000 on 2026-10-17 for restartSettled(p), the awaited
    // restart (the animader demo's restart-while-audio-starts bug): the
    // rid-correlated request/reply in anim.js (listener-before-post, the
    // shared-budget timer, the destroy abandon, the crash listeners, the
    // four refusal codes) and the worker's restart-done echo with its skip
    // and failure arms. Measured 59987 -> 61496 viewer and 64831 -> 66340 dev
    // (+1509 each; the baseline was rebuilt at 57f5f379 for the comparison).
    // Two things this bump records beyond the feature: first, the gate was
    // already RED on that clean tree (+287/+331 — the blind spot this
    // comment has recorded twice before: nothing in `npm test` runs the
    // bundler), so +287/+331 of the raise is pre-existing creep being paid
    // for here rather than silently carried; second, the headroom is the
    // same small margin the setPointer entry set, not a new cushion.
    // viewer/dev/core bumped 2026-11-12 for the frame-program host
    // (docs/plans/frame-program README §6.1/§6.2/§9): measured +1423/+1585/+739
    // minified (61496→62919 viewer, 66340→67925 dev, 31522→32261 core). What
    // it buys: the control-name block's reader in parseUniformTable, controls
    // inside the uniforms map with `control`/`slot`, setUniform's routing into
    // the executor's control table (getControlPtr view, the one-finite-number
    // refusal), payloadHasGuards + the §9 handshake refusal (viewer/dev only —
    // core has no load path), the uniform apply moved inside the render lock,
    // and the preview control snapshot (dev only). Roughly a third of each is
    // the refusal messages, which are the feature. Headroom unchanged
    // (204/160/78), the margins the setPointer and restartSettled entries set.
    // viewer/dev +931 on 2026-11-12 for the stock player's loop (§6.7):
    // measured 62919→63850 viewer and 67925→68856 dev (the same inlined code
    // in both; core has no play loop and stayed 32261). What it buys: `loop`
    // on the reducer state, the floor-form wrap in TICK/PAUSE/SEEK/SET_LOOP
    // with its startedAtMs rebase, play's option and TypeError, the wrapped
    // seek, and the driver's audio.seek at the seam. Headroom unchanged
    // (204/160/78) on the same margins.
    // viewer/dev/core bumped 2026-11-19 for plan 02 Task 3b: command 0x28's
    // runtime decoder calls plan 01's `calculateWrite` (texture-layout.js),
    // which the bundler's export closure had never pulled into a shipped
    // bundle because only tests imported it. Measured 63850→78190 viewer
    // (+14340), 68856→83202 dev (+14346), 32261→46477 core (+14216); mini is
    // untouched (it has no texture stack). This is the D1/D5 calculator the
    // compiler, reference backend and browser must share — the bytes ARE the
    // runtime validation, not optional diagnostics. Budgets are the measured
    // sizes plus the same margins the previous entries carried (204/160/78),
    // leaving 200/156/74 B of headroom.
    // viewer/dev/core bumped 2026-11-20 for plan 04's texture-name block
    // (D14): parseUniformTable's fourth key, `textures`, read behind header
    // flag bit 7 after the buffer- and control-name blocks. Measured
    // 78248→78515 viewer (+267), 83260→83527 dev (+267), 46535→46806 core
    // (+271) minified — the reader plus its format comment, ~270 B of code in
    // each bundle. Budgets are the measured sizes plus 185/173/94 B, the same
    // tight-margin shape the previous entries used rather than a cushion.
    'viewer.mjs': 78700,
    'dev.mjs': 83700,
    'core.mjs': 46900,
    // viewer/dev/core bumped again 2026-11-20 for plan 04 Task 2's host
    // texture driver (gpu-host-texture.js): setTextureNames/writeTextures/
    // getTextures, plan 01's calculateWrite over the retained descriptor, the
    // whole-map TypeError pass, pool resolution, the public reflection record,
    // and the refusal messages. Measured 78515→83617 viewer (+5102),
    // 83527→88626 dev (+5099), 46806→51988 core (+5182) minified. The driver
    // had to be a real module (D24): folded into gpu.js it would have cost the
    // same bytes and pushed the hand-authored source cap twice. Budgets are
    // the measured sizes plus 183/174/112 B.
    // viewer/dev bumped 2026-11-20 for plan 04 Task 3's worker seam: the
    // `textures` map on DRAW (applied inside the render lock after buffers),
    // the supersession exemption, the GET_TEXTURES/TEXTURES pair, and the
    // texture-name install beside the buffer names. Measured 83617→83994
    // viewer (+377) and 88626→89005 dev (+379) minified; core does not include
    // worker-core and stayed at 51988. Budgets are the measured sizes plus
    // 206/195 B, the same tight-margin shape the previous entries used.
    // viewer/dev/core bumped 2026-11-20 for plan 04 Task 4's public surface:
    // writeTexture/getTextures in anim.js, the `textures` map on draw (with
    // its whole-map TypeError pass and D13 source refusals), and the same
    // source-state refusal in the host driver core also carries. Measured
    // 83994→87785 viewer (+3791), 89005→92797 dev (+3792), 51988→52245 core
    // (+257) minified. The main-thread wrapper is the bulk; core pays only the
    // driver's two refusal branches. Budgets are the measured sizes plus
    // 215/203/155 B.
    // viewer/dev/core bumped 2026-11-20 for plan 05 slice 1's shared aligned
    // buffer-copy policy in texture-layout.js: CopyPolicy (writeTexture stays
    // aligned=false), the 256-byte bytesPerRow rule, the block-footprint /
    // depth-stencil-4 buffer-offset rule, and `calculateCopy`. Measured
    // 87785→88649 viewer (+864), 92797→93659 dev (+862), 52245→53107 core
    // (+862) minified. The policy rides the one calculator `calculateWrite`
    // already calls, so it cannot be tree-shaken out without forking the
    // pipeline the plan forbids; this is the feature's real byte cost. Budgets
    // are the measured sizes plus 215/203/155 B, the same tight-margin shape
    // the previous entries used.
    // viewer/dev/core bumped 2026-11-20 for plan 05 slice 3's browser encoder
    // execution: 0x29 copy_buffer_to_texture and 0x2A copy_texture_to_buffer
    // decode their 46-byte records, resolve the retained texture/buffer, and
    // validate through the shared directional `calculateCopy` before one
    // encoder call. Measured 88649→90260 viewer (+1611), 93659→95271 dev
    // (+1612), 53107→54711 core (+1604) minified. It lives in the already-
    // bundled gpu-queue-commands.js, so a split would not remove the bytes
    // (the export closure reaches it); this is the feature's real cost.
    // Budgets are the measured sizes plus 215/203/155 B, the same tight-margin
    // shape the previous entries used.
    // viewer/dev/core bumped 2026-11-20 for plan 05 slice 4's byte readback:
    // 0x2A's MAP_READ|COPY_DST destination now schedules a record, `submit`
    // maps the enclosing aligned window after the encoder copy, slices exactly
    // the copied span into an owned Uint8Array, and posts onTextureReadback
    // with the padded layout metadata; failures unmap in `finally` and report
    // readback-unavailable. Measured 90260→91982 viewer (+1722),
    // 95271→96991 dev (+1720), 54711→56223 core (+1512) minified. The
    // delivered bytes do not run through the query path. Budgets are the
    // measured sizes plus 215/203/155 B, the same tight-margin shape the
    // previous entries used.
    // viewer/dev/core bumped 2026-11-20 for plan 06 slice 3's browser encoder
    // execution: 0x2B copy_texture_subresource decodes both endpoints and the
    // size-presence flag, resolves the retained descriptors, re-validates
    // through `calculateTextureCopy`, and records one
    // `encoder.copyTextureToTexture` — plus that calculator itself in
    // texture-layout.js (usage, sample equality, copy-compatible formats,
    // per-role aspect copyability, both endpoint ranges, the depth-stencil/
    // MSAA full-subresource rule and the same-texture disjoint-subresource
    // rule). Measured 91982→97334 viewer (+5352), 96991→102343 dev (+5352),
    // 56223→61569 core (+5346) minified. HTML and --flat/mini still refuse the
    // two new-key copy forms before output; the viewer runtime is the only
    // player that executes them, so this is its real feature cost. Budgets are
    // the measured sizes plus 215/203/155 B, the same tight-margin shape the
    // previous entries used.
    // viewer/dev/core bumped 2026-11-20 for plan 07 tranche A's BC uploads and
    // pre-create feature policy. Measured 97334→100586 viewer (+3252),
    // 102343→105595 dev (+3252), 61569→64799 core (+3230) minified. What the
    // bytes buy: the fourteen BC names in the JS decoder and block table, the
    // packed 52-row compressed table (`compressedFacts` and its ASTC shape
    // byte array), `missingFormatFeature`/`formatCreationRefusal`, and the
    // create/host-write call sites. What was tried: the 52-row table was packed
    // to codes + one nibble-packed ASTC shape array instead of 52 row objects;
    // removing the not-yet-exposed ETC2/ASTC branches entirely measured only
    // 321 B less at the same code point, so the future arithmetic is not the
    // cost and was kept for the plan's arithmetic-once rule. The feature
    // policy was moved out of gpu.js into texture-layout.js rather than
    // duplicated. Budgets are the measured sizes plus the same 215/203/155 B
    // margins.
    // Bumped 2026-11-20 for plan 07 tranche B's ETC2/EAC names. Measured
    // 100586→101070 viewer (+484), 105595→106079 dev (+484),
    // 64799→65283 core (+484) minified. What the bytes buy: the ten ETC2/EAC
    // names in the byte→name decoder (enums.js) and in the name→block-facts
    // table (texture-layout.js), plus the `texture-compression-etc2` request.
    // That duplication is by design — one table decodes wire bytes, the other
    // resolves authored names — and the names are WebGPU spellings, not
    // derivable from the block shape. What was tried: none of the names can be
    // dropped (the schema offers all ten), and folding the ETC2 list into the
    // BC one only moved the same strings. Budgets are the measured sizes plus
    // the same 215/203/155 B margins.
    // Bumped 2026-11-20 for plan 07 tranche C's ASTC names. Measured
    // 101070→101939 viewer (+869), 106079→106948 dev (+869),
    // 65283→66152 core (+869) minified. What the bytes buy: the 28 ASTC
    // spellings in enums.js's byte decoder, the two ASTC feature names, and
    // the name→block-facts resolver. What was tried: the 28 names in
    // texture-layout.js are DERIVED from the existing fourteen-shape packed
    // table (`ASTC_NAMES`) instead of a second literal list; enums.js still
    // needs all 28 literals because it decodes a wire byte to the WebGPU
    // spelling. Budgets are the measured sizes plus the same 215/203/155 B
    // margins.
    // Bumped 2026-11-21 for plan 09 slice 2's command 0x55 execution:
    // begin_render_pass_views' JS decoder (bounds, truncation, 22-byte record),
    // the one target resolver shared by colour/resolve/depth, the depth
    // attachment builder shared with the legacy begin-passes, and the new
    // command's entry in the dispatcher. Measured 101939→103955 viewer
    // (+2016), 106948→108966 dev (+2018), 66152→68161 core (+2009) minified.
    // Every profile includes gpu.js, so the resolver is paid for three times;
    // extracting the record into gpu-resource-pass-commands.js is what keeps
    // gpu.js's share to the closure state it already owns. Budgets are the
    // measured sizes plus the same 215/203/155 B margins.
    // dev bumped 2026-11-23 for task 02.1's geometry guard in loader.js:
    // parsePayload now rejects non-ascending or out-of-buffer sections before
    // any subtraction or slice, so a hostile head can never reach the host
    // write. Measured 103955→104088 viewer (+133) and 108966→109231 dev
    // (+265; dev carries the loader twice, main thread and worker), while core
    // has no loader and stayed 68161 and executor went 1955→2087. Only dev
    // breached, by 62 B, so only dev moves: 109169→109231. The viewer keeps
    // 82 B and executor 113 B of headroom, the same measured-plus-margin shape
    // as the entries above, no rounding.
    // dev and executor bumped 2026-11-23 for task 02.2's capacity exports in
    // loader.js: createExecutor forwards getBytecodeCapacity()/getDataCapacity()
    // when the binary exports them and otherwise returns the legacy standard
    // 262,144/524,288 pair (raw `exports` still reveals absence). Measured
    // 104088→104092 viewer (+4), 109231→109367 dev (+136; the loader is inlined
    // twice), 68161 core (no loader, unchanged), executor 2087→2215 (+128).
    // Only dev and executor breached, by 136 and 15 B, so only they move:
    // 109231→109367 and 2200→2215. No rounding, no sibling move.
    // viewer and dev bumped 2026-11-23 for task 02.3's fail-before-write load
    // guard: loader.js's preflightPayload refuses an over-capacity head/data
    // section (exact byte text) before any destination write, and
    // worker-core.js runs it before executor adoption and before its reload /
    // recovery teardown. Measured 104092→105284 viewer (+1192) and
    // 109367→110534 dev (+1167); core has no loader and stayed 68161, and
    // executor.mjs does not re-export the helper and stayed 2215. Only viewer
    // and dev breached, by 1114 and 1167 B, so only they move:
    // 104170→105284 and 109367→110534. No rounding, no sibling move.
    // dev and executor bumped 2026-11-23 for task 02.6's reachable preflight:
    // executor.js and dev.js re-export loader.js's preflightPayload beside
    // parsePayload, and the dev bundle's export block was the surface that
    // actually needed the fifth name. Measured 110534→111186 dev (+652) and
    // 2215→2861 executor (+646); viewer (no role in the export list) stayed
    // 105284 and core stayed 68161. Only the two breached labels move, by
    // exactly their measured delta: 110534→111186 and 2215→2861. No rounding.
    // 2026-11-26, VGPU-05 Task 2b's C pass. Before: viewer 107,666 / 33,663
    // gzip, dev 113,568 / 35,601, core 68,161 / 20,330 (the Task 2a reader).
    // The structural change moved the identity block into the uniform table's
    // tail, turned its names into main-string ids interned after every legacy
    // name, replaced the local name pool and stored/derived aliases with a
    // 43-byte row carrying type + element count, and made the JS reader a
    // retained section view with lazy public rows. Measured after: viewer
    // 106,750 / 33,433 gzip, dev 112,652 / 35,364, core 68,269 / 20,385.
    // Saving: 916 B on viewer and dev (core +108 because parseUniformTable
    // returns the identity cursor). Residue over the old caps: viewer and dev
    // 1,466 B each — the bytes buy the identity block's parser, its
    // three-state view, and the qualified-name merge. Only those two labels
    // move, to their exact final measured raw sizes; core stays 68,316 (47 B
    // under) and every sibling is untouched. `play`'s mirrored MAX_BYTES in
    // tests/npm/play-runtime.test.js moves to 112,652 because the committed
    // asset is dev byte-for-byte.
    // 2026-11-26, VGPU-05 Task 3's one resolver. Immediately before this change
    // the tree measured viewer 106,934 / 33,547 gzip, dev 112,836 / 35,472,
    // core 68,269 / 20,385 — viewer and dev were already 184 B over their
    // Task-2b caps (the Task 2b fix-1 commit added the tagged facts and
    // bare-path index without a cap move), so that residue is recorded here
    // rather than hidden in this delta. The resolver adds the measured runtime
    // bytes: uniform-resolver.js's resolution order, the typed refusals with
    // both conflict sides and both qualified spellings, the absent-payload
    // deprecation, and the destroyed/malformed guards — plus the dispatcher's
    // duplicate evidence and identity install. After: viewer 112,101 /
    // 35,178 gzip, dev 118,003 / 37,095, core 73,499 / 22,087. Deltas over the
    // immediately-before tree: +5,167 viewer, +5,167 dev, +5,230 core. Only
    // the three labels still over their old caps move, each to its exact final
    // measured raw size: 106,750→112,101, 112,652→118,003, 68,316→73,499. No
    // rounding, no sibling move. `play`'s mirrored MAX_BYTES moves to 118,003
    // because the committed asset is dev byte-for-byte.
    // 2026-11-26, VGPU-05 Task 3b's D1 pool vocabulary. D2 is Zig-only (the
    // serializer carries the compiler's PNID bytes), so no bundle pays for it.
    // Immediately before D1: viewer 112,101 / 35,178 gzip, dev 118,003 /
    // 37,095, core 73,499 / 22,087 — the Task-3 caps above. After: viewer
    // 113,640 / 35,523, dev 119,545 / 37,416, core 73,990 / 22,267. Deltas
    // +1,539 / +1,542 / +491. What the bytes buy, by shadow build attribution:
    // uniform-resolver.js's selector arm and four exact refusals +167; the
    // dispatcher's one-pack-to-each-member write +314; the worker's
    // out-of-band counter read +22; anim.js's per-entry long-form validation
    // +1,039 (viewer/dev only); core pays only the resolver + dispatcher.
    // Tried and not adopted: inlining uniform-resolver.js into gpu.js measured
    // the same raw bundle (113,640) with worse gzip (+16 viewer / +32 dev) and
    // pushed gpu.js source to 79,870 B. Only the three labels still over their
    // old caps move, to their exact final measured raw sizes. `play`'s mirrored
    // MAX_BYTES moves to 119,545 with a regenerated committed asset.
    // 2026-11-27, VGPU-05 Task 3c's shared selector boundary and one conflict
    // vocabulary. Immediately before: viewer 113,640 / 35,523 gzip, dev
    // 119,545 / 37,416, core 73,990 / 22,267 — the Task-3b caps above. After:
    // viewer 113,916 / 35,582, dev 119,821 / 37,465, core 74,364 / 22,329.
    // Deltas +276 / +276 / +374. What the bytes buy: the dispatcher's
    // `checkPoolIndex` call at both selector entry points and setUniforms'
    // validating pre-pass (the helper itself lives in uniform-resolver.js), so
    // a negative index can never reach the member arithmetic; the conflict
    // ladder lost its different_size/provenance/slot/pool arms and gained the
    // leaf-equal dedupe, so the identity reader got slightly smaller; and the
    // leaf-equal pair's first-row offset is read for routing, so a payload
    // compiled before the leaf-fact fix writes its first destination. Only the
    // three labels over their old caps move, to their exact final measured raw
    // sizes. `play`'s mirrored MAX_BYTES and committed asset follow dev.
    // 2026-11-27, VGPU-05 Task 3d's all-rows identity fold. Immediately
    // before: viewer 113,916 / 35,582 gzip, dev 119,821 / 37,465, core 74,364
    // / 22,329. After: viewer 113,929 / 35,599, dev 119,834 / 37,473, core
    // 74,357 / 22,337. Deltas +13 / +13 / −7 raw. What the bytes buy: every
    // later identity row is folded against the retained row, so a legacy
    // payload's third row can no longer hide a genuine conflict behind a
    // provenance repeat (the compile-time ladder's exact rule); the reader's
    // pair check and the shorter `conflictKind` signature net the core −7.
    // `play`'s mirrored MAX_BYTES and committed asset follow dev.
    // 2026-11-27, VGPU-06 Task 4's runtime layout packing. Immediately before:
    // viewer 113,929 / 35,599 gzip, dev 119,834 / 37,473, core 74,357 / 22,337,
    // executor 2,861, mini 7,264 / mini-no-audio 6,576 (the last two already
    // 36/24 B under their caps; this change does not reach them). After:
    // viewer 141,935 / 43,752 gzip, dev 147,841 / 45,650, core 102,247 / 30,475.
    // Deltas +28,006 / +28,007 / +27,890 raw. What the bytes buy: the general
    // layout decoder (`layout-block.js`), the plain layout model with its
    // bounds/natural-shape validation (`layout-model.js`), the scalar/vector/
    // matrix/array/struct packer with the hand-derived f16 encoder
    // (`layout-pack.js`), and the host bridge (`layout-runtime.js`) that maps a
    // resolved name to its binding, packs through the block's type node,
    // refuses unsupported/torn metadata, and routes layout-only paths (a
    // binding root, a leaf past the legacy 64 KiB table). Core pays the whole
    // decoder as well: it now exports createUniformLayouts beside
    // parseUniformTable, because a direct core host is a real runtime and must
    // be able to read a block it receives rather than silently legacy-packing
    // it. Old payloads pay the bytes but keep the legacy converter byte for
    // byte; the cost is inherent to shipping the general representation in
    // every runtime that can load a new payload. What was tried: the block
    // reader and packer already live in
    // their own modules (rather than gpu.js) so the minifier can drop the test-
    // only serializer and the unused validation exports; extracting just the
    // setUniform call sites into layout-runtime.js changed neither bundle total
    // (the same code is still reachable) and was not adopted as a size move.
    // These are the exact measured final raw sizes; `play`'s mirrored
    // MAX_BYTES moves to 147,841 and the committed asset is regenerated from
    // these final dev bytes.
    // 2026-11-27, VGPU-06 Task 3 fix 2: the block reader reconstructs an
    // element only for a KNOWN array kind and carries a visited-set/64-depth
    // guard, so an unknown row's self-link yields a typed unsupported node
    // instead of unbounded recursion. The guard costs +140 B on viewer/dev and
    // +138 B on core (measured by the production bundler); these are the exact
    // final raw sizes. `play`'s mirrored MAX_BYTES moves to 147,981 and the
    // committed asset is regenerated from final dev bytes.
    // 2026-11-27, VGPU-06 Task 4 shrink: one structural pass, no wire change.
    // Immediately before: viewer 142,075 / 43,805 gzip, dev 147,981 / 45,711,
    // core 102,385 / 30,532 (the fix-2 caps above). After: viewer 136,260 /
    // 42,344 gzip, dev 142,165 / 44,236, core 96,593 / 29,047. Savings -5,815 /
    // -5,816 / -5,792 raw and -1,461 / -1,475 / -1,485 gzip. What changed: the
    // block parser now proves every layout-model invariant the packer reads
    // once, at decode (natural scalar/vector/matrix/array shape, struct member
    // order/alignment/extent and max alignment, attribute restatements, cycle
    // and depth bounds). The runtime materialises a path lazily and packs it
    // through the internal `packValidated` entry, which skips the redundant
    // per-write `validateLayout` tree walk; the public `packValue` still
    // validates any caller-built layout and is not reachable from a bundle
    // entry, so the model validator is no longer shipped. Core attribution:
    // layout-model.js 6,127 → 48 B, layout-pack.js 7,780 → 7,736, and
    // layout-block.js 9,558 → 9,894 for the parse-time shape checks. The
    // materialiser's visited-set/depth guard was removed because the graph
    // validation already proves known links acyclic and ≤64 deep; unknown
    // links are still never followed. Residue over the pre-Task-4 tree:
    // +22,331 viewer/dev and +22,236 core raw, +6,745 / +6,763 / +6,710 gzip.
    // A shadow alternative that cached one canonical plain layout per type
    // node measured +84 B and was rejected. These are the exact final measured
    // raw sizes; only the three labels over their old caps move, and they move
    // down. `play`'s mirrored MAX_BYTES follows the final dev size.
    // 2026-11-27, VGPU-07 Task 3's runtime/type agreement gate: +22 B on
    // viewer/dev/core (136,260 → 136,282, 142,165 → 142,187, 96,593 → 96,615).
    // What the bytes buy: the identity resolver's refusal is now authoritative
    // over the layout fallback. Only an `unknown` name may fall through to the
    // block (a nested destination, a binding root, a leaf the legacy 64 KiB
    // table dropped); a conflicted pair, an ambiguous bare name, a torn
    // identity block or a pool policy is not retried through the block, and
    // the resolver's code now rides the refusal to onError. Before this, a
    // qualified sliced conflict (`params:cube`) fell through and wrote one
    // slice while the generated declarations refused the name — the table's
    // one initial runtime/type disagreement. Exact final measured raw sizes;
    // `play`'s mirrored MAX_BYTES follows the final dev size.
    // 2026-11-28, VGPU-09 Task 6: +874 B on viewer, +873 on dev (136,282 →
    // 137,156, 142,187 → 143,060; core untouched, because that tier has no
    // worker/init handshake). What the bytes buy: a failed INIT now unwinds
    // the half-built dispatcher/device/executor and leaves `initialized`
    // false, so a later INIT re-runs the list instead of lying "Already
    // initialized" (the partial state Task 2 found); a device loss between
    // init commands is reported as an INIT failure instead of `ready`; and the
    // worker's fatal error message keeps its typed `source`/`code`, which the
    // host handshake now maps to PngineInitError. Exact final measured raw
    // sizes; `play`'s mirrored MAX_BYTES follows the final dev size.
    // 2026-11-28, VGPU-10 Task 3: +6,037 B on viewer, +6,038 on dev
    // (137,156 → 143,193, 143,060 → 149,098; core untouched — it has no
    // playback driver). What the bytes buy, measured on the final tree: the
    // pure playback driver is now actually concatenated (`playback-driver.js`,
    // previously a src-only module the bundle never needed), the fps pacing
    // schedule (`playback-pacing.js`), and anim.js's wiring of both — the
    // driver transition, hook registration/error path, pace gate, generation
    // guard, and the seek/stop/setFrame paths. The bundle had been paying for
    // none of the hook code it now runs. Gzip: 41.4 → 43.3 KB viewer,
    // 43.2 → 45.2 KB dev (the same +1.9/+2.0 KB). Exact final measured raw
    // sizes; the committed play runtime follows dev.
    // 2026-11-28, VGPU-10 Task 3 fix 1: +12 B on viewer and dev
    // (143,193 → 143,205, 149,098 → 149,110; core untouched). What the bytes
    // buy: the worker's supersession exemption now also keeps a draw that
    // carries `pointer`, because anim.js/playback-driver.js drain the one-shot
    // delta/scroll lanes after the post — a superseded pointer message would be
    // the only copy of those inputs. Exact final measured raw sizes; the
    // committed play runtime follows dev.
    // 2026-11-30, error-family export: viewer 143205 → 145385 (+2180), dev
    // 149110 → 151293 (+2183), mini 7300 → 7766 (+466), mini-no-audio
    // 6600 → 7071 (+471); core/executor untouched. What the bytes buy: one
    // src/errors.js module (the PngineError base plus all eight constructible
    // identities) is now actually concatenated into the viewer/dev bundles,
    // and the mini bundle pays only the base + PngineGPUError it raises. A
    // consumer can import and `instanceof` what the runtime has always named;
    // the six former string-only identities keep their old name/code/source
    // and extras. Exact final measured raw sizes.
    // 2026-12-08, Clock production-fixture plan §4 (pass-level performance
    // evidence): dev 151293 → 169636 (+18,343 measured; gzip 46,895 →
    // 54,121 B), viewer 145385 → 145428 (+43) and core 96615 → 96618 (+3);
    // executor and mini untouched. What the dev bytes buy: pass-profile.js
    // (the opt-in collector — per-submission, per-pass rows, bounded timestamp
    // batches with expiry and device loss), frame-program.js (the host-side
    // reader it matches command streams against), the worker hook, and the
    // setPassProfile / getPassProfile verbs. It is a DEV capability and off by
    // default (VGPU-18): under EMBEDDED_ONLY the dispatcher's seam is a
    // module-level factory that esbuild drops whole, and tests/npm/
    // pass-profile.test.js pins that viewer, core and mini carry none of its
    // marks. The viewer's +43 is therefore no feature: 17 B of minifier rename
    // ordering plus 26 B for the inert `makePassProfile = null` default in the
    // spine's capability destructuring (tests/npm/profile-contract.test.js
    // pins that key list); core's +3 is the same rename ordering (compared
    // token by token with the baseline build, core differs only in
    // esbuild-assigned names, viewer only in those names and that default).
    // CPU encode overhead of the collector, measured in Node on a silent
    // device (real dispatcher, real Clock payload, WebGPU calls as no-ops; 7
    // interleaved runs x 30,000 three-pass frames, medians): 1.76 µs/frame
    // with collection disabled, +0.37 µs in "summary", +1.28 µs in "cpu",
    // +3.08 µs in "gpu" — the last WITHOUT the GPU-side cost of the timestamp
    // writes, which only a real device can show. dev.mjs is also the committed
    // play runtime, so every `pngine play` page grows by the same +18,343 B.
    // Exact final measured raw sizes; `play`'s mirrored MAX_BYTES follows the
    // final dev size.
    // 2026-12-08, captureFrame (fixed-time browser canvas capture): viewer
    // 145428 → 148504 (+3,076 measured; 44.8 KB gzipped), dev 169636 → 172725
    // (+3,089 measured; 53.7 KB gzipped); core, executor, mini, mini-no-audio
    // and src/gpu.js untouched. What the bytes buy: the worker's MSG.CAPTURE /
    // MSG.CAPTURE_DONE path (shared locked host-state apply + render, same-task
    // copyTextureToBuffer into a 256-aligned staging buffer, mapAsync + row
    // trim + staging cleanup in finally) and anim.js's captureFrame(p, opts)
    // (rid-correlated request/reply with 10 s timeout, backing-shape check,
    // destroy/crash abandonment, and PngineReadbackError refusals). Exact final
    // measured raw sizes; the committed play runtime follows dev.
    'viewer.mjs': 148504,
    'dev.mjs': 172725,
    'core.mjs': 96618,
    'executor.mjs': 2861,
    'mini.mjs': 7766,
    'mini-no-audio.mjs': 7071,
  };
  // src/gpu.js hand-authored source ceiling. Briefly raised to 42500 on
  // 2026-07-19 to record creep that had already crossed it (42120 B on a clean
  // tree — this gate was red and unnoticed, since nothing runs it but
  // `zig build web-bundle`), then extracting uniform-convert.js took gpu.js to
  // 37.8 KB. Set to 39000 (below the original 40000) so the split's headroom
  // couldn't be banked as silent slack — then the error-scope attribution landed
  // in the very next commit and spent 1.2 KB of it, leaving 15 B of margin. Back
  // to 40000: a ceiling one comment can breach is noise, not a gate. The split
  // still bought ~1 KB of real headroom against where this started. Then
  // decodeWasmArgs (the #wasmCall arg fix) spent another 311 B on top: 40500.
  // 2026-07-19: extracting gpu-queue-commands.js took gpu.js to 33.5 KB.
  // LOWERED to 34500 rather than left at 40500 — the whole point of the split
  // is headroom that stays visible, and a ceiling 7 KB above the file is not a
  // gate. Same reasoning as the 39000 step above.
  // +2000 2026-08-07: gpu.destroy() now releases the kinds it skipped
  // (GPUQuerySet destroy, ImageBitmap close) and clears the closure state a
  // dispatcher can outlive its device holding — `mem` most of all, which pins
  // the executor's entire WASM memory. Most of the delta is the comment
  // explaining WHY each of those has to be there, which is the part that stops
  // the next reader deleting them as ceremony.
  // +700 same day: getStats() + the per-frame execute counter.
  // 2026-08-14 (§351): 37800 → 45000. Two things worth saying rather than a
  // silent bump. First, this gate had been RED on a clean tree since §349
  // (39396 B) and nobody saw it, because nothing runs it but `zig build
  // web-bundle` — the same blind spot its own comment history records twice
  // already. Second, what it measures is source INCLUDING comments, so it
  // taxes the explanations this codebase asks for; the shipping cost of the
  // same work was 36/76/128 B on the three bundle budgets above, which is what
  // a user actually pays. Kept (a module that needs 45 KB of source is worth a
  // second look) but set with the ~3% headroom its own "a ceiling one comment
  // can breach is noise" rule implies, not to the current size.
  // 2026-08-19: 45000 → 46500 — the `scoped()` try/finally and the bind-group
  // write-order comments of the third leak pass crossed it by 127 B of prose;
  // re-set at the same ~3% headroom over today's 45.1 KB.
  // 2026-09-02: 46500 → 48000. The host write path went into its own module
  // (gpu-host-write.js) precisely so this file would not pay for it; gpu.js's
  // share is four lines (the import, `bufSize`, its clear, the forward) and
  // one ops-bag entry, 356 B, and the gate was 344 B from its ceiling. Re-set
  // at the same ~3% headroom over today's 46.5 KB.
  // 2026-09-03: 48000 → 49500. The buffer-name block's reader lives in
  // parseUniformTable — gpu.js's parse territory, beside the bindings it
  // follows, not the write module's — and its doc comment says what the block
  // is and when it is read. ~1.3 KB, most of it that comment. Re-set at ~3%
  // headroom over today's 48.3 KB.
  // 2026-11-12: 49500 → 55500. The frame-program host (§6.1/§9): the
  // control-name block's reader beside the buffer-name one, payloadHasGuards,
  // and setUniform's control routing with setControlTable. Source grew
  // 48781→53803 (+5.0 KB), again mostly the explanations — the same work
  // ships as +739 B on core.mjs, which is what a user pays. Re-set at the
  // same ~3% headroom over today's size.
  // 2026-11-20: 55500 → 58000. Plan 04's texture-name block reader (D14) in
  // parseUniformTable: the measured source grew 54720→56288 (+1,568 B). The
  // reader itself is ~400 B; the rest is the block's format comment and the
  // bounded-read/empty-name explanation the buffer block's reader already
  // carries. No new hand-authored module was justified for one map beside the
  // two it already parses; re-set at the same ~3% headroom over today's size
  // (56288 × 1.03 = 57,977). D24 dated measured bump, not a silent raise.
  // 2026-11-20: 58000 → 59000 for plan 07 tranche A's create-time BC feature
  // policy. gpu.js gained one import and the refusal call sites: the feature
  // decision itself lives in texture-layout.js (`formatCreationRefusal` /
  // `missingFormatFeature`), so this file did not grow a second table. Measured
  // 56996 → 58493 B (+1497). 59000 leaves 507 B, not the 3% pad earlier entries
  // used: the next compressed tranche will measure again, and the BC/ETC2/ASTC
  // block table is already paid for. What was tried: moving the policy body to
  // texture-layout.js (kept); trimming the explanatory comment block (rejected —
  // it is the reason the pre-create check exists at all).
  // 2026-11-20: tranche B (ETC2/EAC) measured 58493 → 58666 B (+173): one
  // feature-name string in OPTIONAL_DEVICE_FEATURES and its comment; the
  // format names and policy live in texture-layout.js as above. 59000 still
  // holds with 334 B headroom, so no cap move.
  // 2026-11-20: tranche C (ASTC) measured 58666 → 58847 B (+181): the two ASTC
  // feature-name strings and their comment. 59000 still holds with 153 B.
  // 2026-11-21: 59000 → 64800 for plan 09 slice 2's command 0x55 browser
  // execution. Measured 58847 → 62919 B (+4072): the one target resolver
  // (canvas / tagged explicit view / default texture view) shared by colour,
  // resolve and depth, the depth-attachment builder now shared with the legacy
  // begin-passes, and the beginRenderPassViews assembly that uses them. The
  // 0x55 record decoder itself lives in gpu-resource-pass-commands.js and is
  // not charged here. What was tried: moving the resolver to that module
  // (rejected — it reads five closure tables plus the canvas context, so the
  // accessors would cost more than the move); trimming the explanatory
  // comments (rejected, the same reason tranches A–C record). 64800 is the
  // measured size plus this file's ~3% headroom rule.
  // 2026-11-26: 64800 → 68100 for VGPU-05 Task 3b's D1 pool vocabulary. The
  // source grew 64,747 → 66,101 B (+1,354): the resolver call now carries
  // `poolIndex` and the counter, the dispatcher's one-pack-to-each-member
  // write, and the comments explaining the selector policy. The shipping cost
  // is +314 B on viewer/dev/core (the resolver itself lives in its own module
  // so this file pays only its call sites); 68100 was ~3% headroom over
  // today's measured source, not a new cushion — a headroom CONTRIBUTING §20
  // forbids; corrected below.
  // 2026-11-27, VGPU-05 Task 3c: 68100 → 66760, the EXACT measured final
  // source size (no rounding, no headroom). The source grew 66,101 → 66,760 B
  // (+659): the shared `checkPoolIndex` call at setUniform and setUniforms
  // (the helper, its one refusal message and the shape rule live in
  // uniform-resolver.js) plus setUniforms' validating pre-pass, so a malformed
  // selector can never follow a valid write in one map or reach the member
  // arithmetic. The shipping cost is the +276/+276/+374 on viewer/dev/core
  // recorded beside SIZE_BUDGETS.
  // 2026-11-27, VGPU-06 Task 4: 66760 → 70573, the EXACT measured final source
  // size. The source grew 66,760 → 70,573 B (+3,813): the layout-runtime import
  // and the dispatcher's state/setter, the resolver-miss fallback for a
  // qualified path the block describes, and the block-owned packing branch.
  // The decoder/packer themselves live in layout-block.js/layout-pack.js, so
  // this file pays only the routing. Shipping cost is the +28,006/+28,007/
  // +27,890 on viewer/dev/core recorded beside SIZE_BUDGETS. What was tried:
  // moving the routing body into layout-runtime.js (not adopted for size — the
  // bundles were byte-identical because the code is still reachable; the only
  // effect was a lower gpu.js count, which is bookkeeping, not bytes). The
  // Task 4 shrink changed layout-block/layout-pack only; this source and its
  // exact cap are unchanged.
  // 2026-11-27, VGPU-07 Task 3: 70573 → 70501, the EXACT measured final source
  // size. The layout fallback's guard and the forwarded refusal code cost the
  // source a few bytes; the comment explaining the guard was tightened by
  // more, so the cap moves down with it.
  // 2026-12-08, Clock production-fixture plan §4: 70501 → 76221, the EXACT
  // measured final source size (+5,720): the dispatcher's pass-profile seam —
  // createPassProfileSeam (the collector slot, the dispatcher's generation and
  // the hooks the execute loop and the pass begin functions call),
  // passProfileMethods, the EMBEDDED_ONLY fallback, and the guarded call sites
  // in the three begin-pass functions, the execute loop, destroy and (in
  // gpu-queue-commands.js) submit. A module-level factory on purpose: the
  // EMBEDDED_ONLY bundles drop it whole, so viewer and core ship none of it.
  // What was tried: the same state as closure `let`s inside
  // createCommandDispatcher — esbuild 0.24.2 keeps a function's unused
  // locals, and about 680 B of inert hook rode in the viewer and 392 B in core.
  const GPU_SOURCE_BUDGET = 76221;

  const violations = [];
  for (const [label, file] of files) {
    const budget = SIZE_BUDGETS[label];
    if (budget === undefined) continue;
    const raw = fs.statSync(file).size;
    if (raw > budget) {
      violations.push(`${label}: ${raw} B exceeds budget ${budget} B (+${raw - budget})`);
    }
  }
  const gpuRaw = fs.statSync(path.join(SRC_DIR, 'gpu.js')).size;
  if (gpuRaw > GPU_SOURCE_BUDGET) {
    violations.push(`src/gpu.js: ${gpuRaw} B exceeds budget ${GPU_SOURCE_BUDGET} B (+${gpuRaw - GPU_SOURCE_BUDGET})`);
  }

  if (violations.length > 0) {
    console.error('\n=== SIZE GATE FAILED (item 4.2 / A8) ===');
    for (const v of violations) console.error(`  x ${v}`);
    console.error('\nA bundle grew past its budget. If deliberate, bump it in scripts/bundle.cjs.');
    process.exit(1);
  }
  console.log('\nSize gates OK (all production bundles + gpu.js within budget).');
}

console.log('\nDone!');
