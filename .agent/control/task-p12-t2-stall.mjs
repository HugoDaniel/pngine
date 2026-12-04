/**
 * VGPU-12 Task 2 — the same 5 ms timer the Task 1 characterisation used,
 * against the vite-plugin-pngine cold compile path.
 *
 * Run from the repository root, after `zig build` and after the plugin build:
 *
 *   node .agent/control/task-p12-t2-stall.mjs before > .agent/control/task-p12-t2-stall-before.json
 *   node .agent/control/task-p12-t2-stall.mjs after  > .agent/control/task-p12-t2-stall-after.json
 *
 * The measured number is `ticksDuringCompile`: timer callbacks that ran while
 * the plugin's `load()` was outstanding. A synchronous `execFileSync` blocks
 * the loop, so every queued tick runs only after `load()` returns and this is
 * zero; an asynchronous spawn yields the loop and it is non-zero.
 *
 * The harness passes `pngineBin: <built CLI>` so the post-change launcher uses
 * the local build. The pre-change plugin ignores that unknown option and takes
 * its broken `npx` fallback, so a fake `npx` on PATH execs the same built CLI:
 * both sides compile the same bytes with the same command shape (plus the
 * change from a temp output file to `-o -`). All timings are host wall clock.
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const CLI = path.join(REPO, "zig-out/bin/pngine");
const PLUGIN = path.join(REPO, "npm/vite-plugin-pngine/dist/cjs/index.js");
const require = createRequire(import.meta.url);
const label = process.argv[2] ?? "unlabelled";

if (!existsSync(CLI)) {
  console.error("zig-out/bin/pngine is absent; run `zig build` first");
  process.exit(2);
}
if (!existsSync(PLUGIN)) {
  console.error(`${PLUGIN} is absent; build the plugin first`);
  process.exit(2);
}

const nowMs = () => Number(process.hrtime.bigint() / 1_000_000n);
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");

const tmpRoot = mkdtempSync(path.join(os.tmpdir(), "pngine-p12-t2-stall-"));
const fixture = path.join(tmpRoot, "project");
mkdirSync(fixture);
// A real document with no imports; copied so the root path is unique (the
// plugin's cache is per absolute path) and mtime-independent of the checkout.
const root = path.join(fixture, "stall.sjon");
copyFileSync(path.join(REPO, "examples/simple_triangle.sjon"), root);
const rootStat = statSync(root);

// The pre-change plugin resolves `bin/pngine`, fails, and falls back to npx.
// A fake npx that execs the built CLI keeps the pre and post compiles honest.
const fakeBin = path.join(tmpRoot, "bin");
mkdirSync(fakeBin);
const fakeNpx = path.join(fakeBin, "npx");
writeFileSync(fakeNpx, `#!/bin/sh\nexec "${CLI}" "$@"\n`);
chmodSync(fakeNpx, 0o755);
const originalPath = process.env.PATH;
process.env.PATH = `${fakeBin}:${process.env.PATH}`;

const leakedBefore = new Set(
  readdirSync(os.tmpdir()).filter((f) => f.startsWith("pngine-") && f.endsWith(".png")),
);

const { pnginePlugin } = require(PLUGIN);
const [, build] = pnginePlugin({
  compile: true,
  pngineBin: CLI,
  compileOptions: { embed: true, minify: true },
});
const id = build.resolveId(`${root}?png`);
const ctx = {
  error(msg) {
    throw new Error(msg);
  },
};

let last = nowMs();
let maxTimerGapMs = 0;
let totalTicks = 0;
let ticksDuringCompile = 0;
let settled = false;
const timer = setInterval(() => {
  const t = nowMs();
  maxTimerGapMs = Math.max(maxTimerGapMs, t - last);
  last = t;
  totalTicks++;
  if (!settled) ticksDuringCompile++;
}, 5);

const started = nowMs();
const pending = build.load.call(ctx, id);
if (!(pending instanceof Promise)) {
  // Keep measuring the synchronous path, but record the shape so the JSON
  // says which implementation produced the stall.
  console.error("warning: load() returned a non-Promise (synchronous implementation)");
}
await Promise.resolve(pending);
const loadMs = nowMs() - started;
settled = true;
// Let the first post-load timer callback run so the gap it measures is the
// gap the compile occupied (Task 1's harness did the same).
await new Promise((resolve) => setTimeout(resolve, 30));
clearInterval(timer);

const code = await Promise.resolve(pending);
const b64 = /base64,([^"]+)"/.exec(code)?.[1];
if (!b64) throw new Error("load() did not return a data URL");
const bytes = Buffer.from(b64, "base64");

const leakedAfter = readdirSync(os.tmpdir()).filter(
  (f) => f.startsWith("pngine-") && f.endsWith(".png") && !leakedBefore.has(f),
);
for (const f of leakedAfter) rmSync(path.join(os.tmpdir(), f), { force: true });

const pluginSource = readFileSync(PLUGIN, "utf8");
const result = {
  label,
  pluginImplementation: pluginSource.includes("execFileSync") ? "synchronous execFileSync" : "asynchronous spawn",
  cli: CLI,
  loadReturnsPromise: pending instanceof Promise,
  loadMs,
  maxTimerGapMs,
  ticksDuringCompile,
  totalTicks,
  artifact: { sha256: sha(bytes), size: bytes.length, png: bytes.subarray(0, 8).toString("hex") },
  rootMtimeUnchanged: statSync(root).mtimeMs === rootStat.mtimeMs,
  leakedTempPngs: leakedAfter,
  tmpRoot,
};

rmSync(tmpRoot, { recursive: true, force: true });
process.env.PATH = originalPath;
console.log(JSON.stringify(result, null, 2));
