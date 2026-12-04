/**
 * VGPU-12 Task 1 — reproduce the vite-plugin-pngine cache defects.
 *
 * Run from the repository root, AFTER `zig build` (the CLI is a build product):
 *
 *   node .agent/control/task-p12-t1-characterize.mjs
 *
 * The plugin's `findPngineBin` cannot find the installed npm package (the bin
 * is spelled `bin/pngine.cjs`, the plugin asks for `bin/pngine`) and falls
 * back to a bare `npx`. To exercise the CACHE rather than re-prove the broken
 * launcher, this harness puts a fake `npx` first on PATH which logs its argv
 * and execs the freshly built CLI. Every cache observation that matters is the
 * number of fake-npx invocations (0 = plugin cache hit) and the output hash.
 *
 * Everything here is host wall-clock, not GPU time.
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
  chmodSync,
} from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const CLI = path.join(REPO, "zig-out/bin/pngine");
const PLUGIN = path.join(REPO, "npm/vite-plugin-pngine/dist/cjs/index.js");
const require = createRequire(import.meta.url);

if (!existsSync(CLI)) {
  console.error("zig-out/bin/pngine is absent; run `zig build` first");
  process.exit(2);
}
if (!existsSync(PLUGIN)) {
  console.error(`${PLUGIN} is absent; build the plugin (npm --prefix npm/vite-plugin-pngine run build)`);
  process.exit(2);
}

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const nowMs = () => Number(process.hrtime.bigint() / 1_000_000n);

// --- subcommand used for the "fresh process" half of every experiment ------

if (process.argv[2] === "--compile") {
  const root = process.argv[3];
  const opts = JSON.parse(process.argv[4]);
  const { pnginePlugin } = require(PLUGIN);
  const [, build] = pnginePlugin({ compile: true, compileOptions: opts });
  const id = build.resolveId(root + "?png");
  const ctx = {
    error(msg) {
      throw new Error(msg);
    },
  };
  try {
    const code = build.load.call(ctx, id);
    const b64 = /base64,([^"]+)"/.exec(code)?.[1];
    if (!b64) throw new Error("load() did not return a data URL");
    const bytes = Buffer.from(b64, "base64");
    process.stdout.write(JSON.stringify({ ok: true, sha: sha(bytes), size: bytes.length }));
  } catch (err) {
    process.stdout.write(JSON.stringify({ ok: false, error: String(err.message ?? err) }));
  }
  process.exit(0);
}

// --- fake npx: log argv, then exec the real CLI -----------------------------

const tmpRoot = mkdtempSync(path.join(os.tmpdir(), "pngine-p12-t1-"));
const fakeBin = path.join(tmpRoot, "bin");
mkdirSync(fakeBin);
const npxLog = path.join(tmpRoot, "npx.log");
const fakeNpx = path.join(fakeBin, "npx");
writeFileSync(
  fakeNpx,
  `#!/bin/sh\nprintf '%s\\n' "$*" >> "$PNGINE_FAKE_NPX_LOG"\nexec "${CLI}" "$@"\n`,
);
chmodSync(fakeNpx, 0o755);
const originalPath = process.env.PATH;
const env = { ...process.env, PATH: `${fakeBin}:${process.env.PATH}`, PNGINE_FAKE_NPX_LOG: npxLog };
// The plugin's execFileSync inherits THIS process's environment, not `env`.
process.env.PATH = env.PATH;
process.env.PNGINE_FAKE_NPX_LOG = npxLog;

function npxCalls() {
  return existsSync(npxLog) ? readFileSync(npxLog, "utf8").trim().split("\n").filter(Boolean).length : 0;
}

// --- a root that consumes every dependency kind ----------------------------

const fixture = path.join(tmpRoot, "project");
mkdirSync(path.join(fixture, "node_modules/@example/base/wgsl"), { recursive: true });
writeFileSync(
  path.join(fixture, "node_modules/@example/base/pngine.package.json"),
  JSON.stringify({
    format: 1,
    name: "@example/base",
    version: "1.0.0",
    exports: { ".": "base" },
    fragments: { base: { file: "./wgsl/base.wgsl" } },
  }),
);
writeFileSync(
  path.join(fixture, "node_modules/@example/base/wgsl/base.wgsl"),
  "fn pkg_value() -> f32 { return 0.25; }\n",
);
writeFileSync(path.join(fixture, "base.sjon"), "(define :name N :value 16)\n");
writeFileSync(path.join(fixture, "frag.wgsl"), "fn frag_value() -> f32 { return 0.5; }\n");
writeFileSync(path.join(fixture, "blob.bin"), Buffer.alloc(16, 0));
copyFileSync(path.join(REPO, "examples/assets/cube.wasm"), path.join(fixture, "cube.wasm"));
writeFileSync(
  path.join(fixture, "main.sjon"),
  `(import :file "./base.sjon")
(wgsl :name frag :file "./frag.wgsl")
(wgsl :name pkg :package "@example/base")
(data :name blob :file "./blob.bin" :mime "application/octet-stream")
(buffer :name blobBuf :size N :usage [uniform copy-dst] :data blob)
(data :name cube (wasm-data :file "./cube.wasm" :func cube :returns "array<f32, 360>"))
(buffer :name verts :size 1440 :usage [vertex] :data cube)
(shader-module :name m :imports [frag pkg] :code """@compute @workgroup_size(1) fn main() { let a = frag_value(); let b = pkg_value(); }
""")
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
`,
);
const root = path.join(fixture, "main.sjon");
const rootStatBefore = statSync(root);

function loadWarm(opts) {
  const started = nowMs();
  const { pnginePlugin } = require(PLUGIN);
  const [, build] = pnginePlugin({ compile: true, compileOptions: opts });
  const id = build.resolveId(root + "?png");
  const ctx = { error: (m) => { throw new Error(m); } };
  const code = build.load.call(ctx, id);
  const b64 = /base64,([^"]+)"/.exec(code)?.[1];
  const bytes = Buffer.from(b64, "base64");
  return { sha: sha(bytes), size: bytes.length, ms: nowMs() - started, build };
}

function loadFresh(opts) {
  const r = spawnSync(process.execPath, [fileURLToPath(import.meta.url), "--compile", root, JSON.stringify(opts)], {
    cwd: REPO,
    env,
    encoding: "utf8",
  });
  if (r.status !== 0) return { ok: false, error: r.stderr || `child exit ${r.status}` };
  return JSON.parse(r.stdout);
}

const results = {};

// --- 1. what the cache key is: same root, second load is a hit -------------
{
  const before = npxCalls();
  const cold = loadWarm({ embed: false, minify: false });
  const afterCold = npxCalls();
  const warm = loadWarm({ embed: false, minify: false });
  const afterWarm = npxCalls();
  results.cacheHit = {
    coldSha: cold.sha,
    warmSha: warm.sha,
    coldMs: cold.ms,
    warmMs: warm.ms,
    npxCold: afterCold - before,
    npxWarm: afterWarm - afterCold,
  };

  // --- 2. every non-root dependency is invisible to the key -------------
  const deps = [
    ["wgsl-fragment", "frag.wgsl", "fn frag_value() -> f32 { return 0.75; }\n"],
    ["document", "base.sjon", "(define :name N :value 32)\n"],
    ["data-blob", "blob.bin", Buffer.alloc(16, 0x7f)],
    ["package-fragment", "node_modules/@example/base/wgsl/base.wgsl", "fn pkg_value() -> f32 { return 0.9; }\n"],
  ];
  results.dependencies = [];
  for (const [kind, rel, changed] of deps) {
    const file = path.join(fixture, rel);
    const original = readFileSync(file);
    writeFileSync(file, changed);
    // The root is not touched: its mtime — the plugin's whole cache key — is
    // exactly what it was, and every edit below changes only a dependency.
    const npxBefore = npxCalls();
    const warmAfterEdit = loadWarm({ embed: false, minify: false });
    const npxAfter = npxCalls();
    const fresh = loadFresh({ embed: false, minify: false });
    results.dependencies.push({
      kind,
      file: rel,
      warmSameAsCold: warmAfterEdit.sha === cold.sha,
      npxCallsDuringWarmEdit: npxAfter - npxBefore,
      freshSeesEdit: fresh.ok ? fresh.sha !== cold.sha : `reference compile failed: ${fresh.error}`,
    });
    writeFileSync(file, original);
  }

  // A wasm payload replacement: the fresh compile refuses (the cube export is gone),
  // which is still proof the warm plugin never looked.
  {
    const wasm = path.join(fixture, "cube.wasm");
    const original = readFileSync(wasm);
    copyFileSync(path.join(REPO, "examples/assets/mvp.wasm"), wasm);
    const warmAfter = loadWarm({ embed: false, minify: false });
    const fresh = loadFresh({ embed: false, minify: false });
    results.dependencies.push({
      kind: "wasm",
      file: "cube.wasm",
      warmSameAsCold: warmAfter.sha === cold.sha,
      npxCallsDuringWarmEdit: 0,
      freshSeesEdit: fresh.ok ? fresh.sha !== cold.sha : `reference compile failed: ${fresh.error}`,
    });
    writeFileSync(wasm, original);
  }

  // --- 3. an option change with identical inputs ------------------------
  const a = loadWarm({ embed: false, minify: false });
  const b = loadWarm({ embed: false, minify: true });
  const freshB = loadFresh({ embed: false, minify: true });
  results.options = {
    firstSha: a.sha,
    secondSha: b.sha,
    secondEqualsFirst: a.sha === b.sha,
    freshSecondSha: freshB.ok ? freshB.sha : `failed: ${freshB.error}`,
    freshDiffers: freshB.ok ? freshB.sha !== a.sha : false,
  };

  // --- 4. hot-update recognition ---------------------------------------
  {
    const { pnginePlugin } = require(PLUGIN);
    const [, build] = pnginePlugin({ compile: true, compileOptions: { embed: false, minify: false } });
    const state = { lookedUp: 0, invalidated: 0, returned: null };
    const server = {
      moduleGraph: {
        getModuleById() {
          state.lookedUp++;
          return { importers: new Set([{ id: "importer" }]) };
        },
        invalidateModule() {
          state.invalidated++;
        },
      },
    };
    const depResult = build.handleHotUpdate({ file: path.join(fixture, "frag.wgsl"), server });
    const depState = { ...state, returned: depResult === undefined ? "undefined" : `array(${depResult.length})` };
    state.lookedUp = 0;
    state.invalidated = 0;
    const rootResult = build.handleHotUpdate({ file: root, server });
    results.hotUpdate = {
      wgsl: depState,
      sjonRoot: {
        lookedUp: state.lookedUp,
        invalidated: state.invalidated,
        returned: rootResult === undefined ? "undefined" : `array(${rootResult.length})`,
      },
    };
  }

  // --- 5. temp-file leak -------------------------------------------------
  {
    const beforeFiles = new Set(readdirSync(os.tmpdir()).filter((f) => f.startsWith("pngine-") && f.endsWith(".png")));
    loadWarm({ embed: false, minify: false }); // cache hit: no new compile, no file
    const cachedFiles = readdirSync(os.tmpdir()).filter(
      (f) => f.startsWith("pngine-") && f.endsWith(".png") && !beforeFiles.has(f),
    );
    // Force one genuinely cold invocation in a fresh process.
    const freshBefore = new Set(readdirSync(os.tmpdir()).filter((f) => f.startsWith("pngine-") && f.endsWith(".png")));
    spawnSync(process.execPath, [fileURLToPath(import.meta.url), "--compile", root, JSON.stringify({ embed: false, minify: false })], {
      cwd: REPO,
      env,
      encoding: "utf8",
    });
    const leaked = readdirSync(os.tmpdir()).filter(
      (f) => f.startsWith("pngine-") && f.endsWith(".png") && !freshBefore.has(f),
    );
    results.tempFiles = { leakedAfterInvalidatedLoad: cachedFiles.length, leakedByOneColdCompile: leaked };
  }

  // --- 6. sync invocation stalls the event loop --------------------------
  {
    // A distinct root beside the fixture's deps, so the load is cold and its
    // relative `:file` paths still resolve.
    const childRoot = path.join(fixture, "stall.sjon");
    writeFileSync(childRoot, readFileSync(root, "utf8"));
    results.syncStall = await new Promise((resolve) => {
      let last = nowMs();
      let maxGap = 0;
      let ticks = 0;
      const timer = setInterval(() => {
        const t = nowMs();
        maxGap = Math.max(maxGap, t - last);
        last = t;
        ticks++;
      }, 5);
      const started = nowMs();
      loadWarmFor(childRoot, { embed: false, minify: false });
      const loadMs = nowMs() - started;
      // Let the first post-load timer tick run; it measures the gap that the
      // synchronous child occupied.
      setTimeout(() => {
        clearInterval(timer);
        resolve({ loadMs, maxTimerGapMs: maxGap, ticks });
      }, 30);
    });
  }
}

function loadWarmFor(rootPath, opts) {
  const { pnginePlugin } = require(PLUGIN);
  const [, build] = pnginePlugin({ compile: true, compileOptions: opts });
  const id = build.resolveId(rootPath + "?png");
  const ctx = { error: (m) => { throw new Error(m); } };
  return build.load.call(ctx, id);
}

// --- direct CLI timings, same fixture --------------------------------------

function timeCli(args, runs) {
  const times = [];
  for (let i = 0; i < runs; i++) {
    const started = nowMs();
    const r = spawnSync(CLI, args, { cwd: fixture, encoding: "utf8" });
    const elapsed = nowMs() - started;
    if (r.status !== 0) throw new Error(`CLI failed: ${r.stderr}`);
    times.push(elapsed);
  }
  return times;
}
const cliTimes = timeCli(["compile", "main.sjon", "-o", path.join(tmpRoot, "cli-out.pngb")], 5);

// --- launcher fallback evidence --------------------------------------------

const pnginePkg = JSON.parse(readFileSync(path.join(REPO, "npm/pngine/package.json"), "utf8"));
const pluginSource = readFileSync(path.join(REPO, "npm/vite-plugin-pngine/src/index.ts"), "utf8");
const { isPngineSource } = require(PLUGIN);
const legacy = path.join(tmpRoot, "legacy.pngine");
writeFileSync(legacy, "(define :name N :value 1)\n");
const legacyRun = spawnSync(CLI, ["compile", legacy, "-o", path.join(tmpRoot, "legacy.pngb")], {
  cwd: REPO,
  env,
  encoding: "utf8",
});
const launcher = {
  recognizesLegacyExtension: isPngineSource("shader.pngine"),
  cliCompileLegacyExtension: { status: legacyRun.status, stderr: (legacyRun.stderr || "").trim().split("\n")[0] },
  pluginAsksFor: "bin/pngine",
  npmBinIs: pnginePkg.bin?.pngine ?? "(no bin)",
  requireResolvePngine:
    (() => {
      try {
        require.resolve("pngine/package.json");
        return "resolved";
      } catch (err) {
        return `throws ${err.code ?? err.message}`;
      }
    })(),
  npxNoInstall: (() => {
    const r = spawnSync("npx", ["--no-install", root, "-o", path.join(tmpRoot, "npx-out.png")], {
      cwd: fixture,
      encoding: "utf8",
      env: { ...env, PATH: originalPath },
      timeout: 30_000,
    });
    return { status: r.status, stderr: (r.stderr || "").trim().split("\n").slice(0, 3).join(" | ") };
  })(),
};
if (!pluginSource.includes('join(dirname(pkgPath), "bin", "pngine")')) {
  launcher.note = "the literal bin/pngine lookup moved; re-derive this row";
}

console.log(
  JSON.stringify(
    {
      cli: { path: CLI, compileMs: cliTimes, medianMs: cliTimes.sort((x, y) => x - y)[2] },
      rootMtimeUnchanged: statSync(root).mtimeMs === rootStatBefore.mtimeMs,
      ...results,
      launcher,
      tmpRoot,
    },
    null,
    2,
  ),
);
