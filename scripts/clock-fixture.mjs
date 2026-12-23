#!/usr/bin/env node
/**
 * Clock as a production fixture: pin the 4.5 compile contract against a real
 * show instead of the small committed examples.
 *
 * Clock (the released `pikatchoina` demo) renders a scored fullscreen
 * composition, prepares wave geometry in compute, draws an indirect
 * multisampled mesh and samples image atlases. It lives in its author's
 * checkout, so this lane takes that checkout as an explicit argument and is
 * UNRUN on a host that does not supply one — reported as unrun, never as
 * passed.
 *
 * What it checks, in order, all against the built CLI:
 *
 *   1. `render --manifest` from the Clock root writes every generated file to
 *      a fresh scratch directory outside it; the manifest's output digest is
 *      the PNG on disk, and every input row's hash and size are the file's.
 *   2. Copying ONLY the manifest's inputs into the same relative layout and
 *      compiling there reproduces the artifact byte for byte, with the same
 *      input rows. That is the whole input boundary: nothing outside the
 *      manifest is needed to build the show.
 *   3. In that copy (never in the author's tree): a file nothing reads changes
 *      no generation; a deleted shader is named by the failed attempt as an
 *      absolute path with its referrer; restoring it returns to the same
 *      generation.
 *   4. The graphics digest is compared with the pinned release baseline.
 *      A difference is REPORTED, not failed: the author migrates the piece,
 *      and this records what the current source produces.
 *
 * The record it can write holds digests, sizes and counts only — no shader
 * text, no audio, and no absolute host path (`<clock>` and `<scratch>` stand
 * in), so two runs on two machines compare equal when the bytes do.
 *
 * Exit codes:
 *   0  every check held, or the lane was not requested (unrun)
 *   1  a check failed
 *   2  bad arguments, the CLI is absent, or the Clock root has no program
 *
 * Run with:
 *   node scripts/clock-fixture.mjs --root <clock-dir> [--pngine <cli>] [--json] [--write <record>]
 *   PNGINE_CLOCK_ROOT=<clock-dir> node scripts/clock-fixture.mjs
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

/** The piece-level files Animader consumes beside the graphics inputs. */
const PIECE_FILES = ["animader.json", "timeline.piece.sjon", "soundtrack.ogg"];

/**
 * The release baseline, 7 December 2026 (Animader's Clock migration plan):
 * the embedded graphics PNG and the selected soundtrack of the released
 * `pikatchoina.html`. Graphics only is this lane's to reproduce; the packed
 * score is Pacer's.
 */
const PINNED = {
  graphics: { sha256: "0cdd04578b8094812b83e1e76b320b186d233598273ea3cc75cbb5d00fbfe820", size: 115774 },
  soundtrack: { sha256: "24ff261f95e6161699831413415524df1d0f884e4c8b1eaa50361d87f5e6a0a5", size: 1609653 },
  inputs: { count: 17, bytes: 226374, byKind: { "sjon-root": 1, "wgsl-fragment": 13, "data-blob": 3 } },
};

function usage(message) {
  if (message) process.stderr.write(`clock-fixture: ${message}\n`);
  process.stderr.write("usage: node scripts/clock-fixture.mjs --root <clock-dir> [--pngine <cli>] [--json] [--write <record>]\n");
  return 2;
}

function parseArgs(argv) {
  const opts = { root: process.env.PNGINE_CLOCK_ROOT ?? null, pngine: path.join(REPO, "zig-out/bin/pngine"), json: false, write: null };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const value = () => {
      i += 1;
      if (i >= argv.length) throw new Error(`${arg} needs a value`);
      return argv[i];
    };
    if (arg === "--root") opts.root = value();
    else if (arg === "--pngine") opts.pngine = path.resolve(value());
    else if (arg === "--json") opts.json = true;
    else if (arg === "--write") opts.write = path.resolve(value());
    else throw new Error(`unknown option ${arg}`);
  }
  return opts;
}

function run(cli, cwd, args) {
  const r = spawnSync(cli, args, { cwd, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  return { status: r.status, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}

/** Render `program.sjon` into `out`, returning the manifest and the run. */
function render(cli, root, out, extra = []) {
  mkdirSync(out, { recursive: true });
  const run_ = run(cli, root, ["render", "program.sjon", "-o", path.join(out, "show.png"), "--manifest", path.join(out, "graphics.json"), ...extra]);
  const manifest = existsSync(path.join(out, "graphics.json")) ? JSON.parse(readFileSync(path.join(out, "graphics.json"), "utf8")) : null;
  return { run: run_, manifest };
}

/** The portable half of a manifest: what two machines must agree on. */
function portable(manifest) {
  return {
    version: manifest.version,
    compilerVersion: manifest.compilerVersion,
    options: manifest.options,
    optionsHash: manifest.optionsHash,
    inputs: manifest.inputs.map((i) => ({ kind: i.kind, displayPath: i.displayPath, sha256: i.sha256, size: i.size })),
    output: { sha256: manifest.output.sha256, size: manifest.output.size },
  };
}

class Checks {
  constructor() {
    this.results = [];
  }

  hold(name, ok, detail) {
    this.results.push({ name, ok: Boolean(ok), ...(detail ? { detail } : {}) });
    return Boolean(ok);
  }

  get failed() {
    return this.results.filter((r) => !r.ok);
  }
}

function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (error) {
    return usage(error.message);
  }

  const unrun = (reason) => {
    const report = { schema: "pngine-clock-fixture/1", status: "unrun", reason };
    process.stdout.write(opts.json ? `${JSON.stringify(report)}\n` : `Clock production fixture: UNRUN (${reason}). Pass --root <clock-dir> or PNGINE_CLOCK_ROOT to run it.\n`);
    return 0;
  };
  if (!opts.root) return unrun("clock-root-not-supplied");
  const clock = path.resolve(opts.root);
  if (!existsSync(path.join(clock, "program.sjon"))) return unrun("clock-root-has-no-program");
  if (!existsSync(opts.pngine)) return usage(`the CLI is absent at ${opts.pngine} — run \`zig build\``);

  const scratch = mkdtempSync(path.join(os.tmpdir(), "pngine-clock-fixture-"));
  try {
    return lane(opts, clock, scratch);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

function lane(opts, clock, scratch) {
  const checks = new Checks();
  const out = path.join(scratch, "out");
  const first = render(opts.pngine, clock, out);
  if (first.run.status !== 0 || !first.manifest) {
    // The compile itself failed: the attempt record is the evidence.
    const attempt = first.run.stdout ? JSON.parse(first.run.stdout) : null;
    const report = { schema: "pngine-clock-fixture/1", status: "failed", stage: "render", exit: first.run.status, attempt };
    process.stdout.write(opts.json ? `${JSON.stringify(report, null, 2)}\n` : `Clock production fixture: render failed (exit ${first.run.status}).\n${first.run.stderr}`);
    return 1;
  }
  const manifest = first.manifest;
  const warnings = first.run.stderr.split("\n").filter((line) => line.startsWith("warning:")).map((line) => line.trim());

  // 1. The manifest describes the bytes on disk. The details go into the
  // record, so they carry digests and sizes, never the scratch tree's paths.
  const png = readFileSync(path.join(out, "show.png"));
  checks.hold("outputDigestMatches", sha256(png) === manifest.output.sha256 && png.length === manifest.output.size, portable(manifest).output);
  const mismatched = manifest.inputs.filter((row) => {
    const bytes = readFileSync(row.path);
    return sha256(bytes) !== row.sha256 || bytes.length !== row.size;
  });
  checks.hold("inputHashesMatch", mismatched.length === 0, mismatched.map((row) => row.displayPath));
  const inputs = manifest.inputs;
  const totals = {
    count: inputs.length,
    bytes: inputs.reduce((sum, row) => sum + row.size, 0),
    byKind: Object.fromEntries([...new Set(inputs.map((row) => row.kind))].map((kind) => [kind, inputs.filter((row) => row.kind === kind).length])),
  };

  // 2. Only the manifest's inputs, in the same layout, reproduce the artifact.
  const copy = path.join(scratch, "clock");
  for (const row of inputs) {
    const relative = path.relative(clock, row.path);
    if (relative.startsWith("..") || path.isAbsolute(relative)) {
      checks.hold("copyReproducesArtifact", false, `input outside the Clock root: ${row.displayPath}`);
      break;
    }
    const target = path.join(copy, relative);
    mkdirSync(path.dirname(target), { recursive: true });
    copyFileSync(row.path, target);
  }
  const copyOut = path.join(scratch, "copy-out");
  const second = render(opts.pngine, copy, copyOut);
  const reproduced = second.run.status === 0 && second.manifest !== null;
  checks.hold("copyReproducesArtifact", reproduced && second.manifest.output.sha256 === manifest.output.sha256, reproduced ? portable(second.manifest).output : second.run.stderr.trim());
  checks.hold("copyListsSameInputs", reproduced && JSON.stringify(portable(second.manifest).inputs) === JSON.stringify(portable(manifest).inputs));
  const baseline = reproduced ? portable(second.manifest) : null;

  // 3. In the copy: a file nothing reads, and a shader that goes missing.
  if (reproduced) {
    mkdirSync(path.join(copy, "tmp"), { recursive: true });
    writeFileSync(path.join(copy, "tmp/profile-trace.json"), Buffer.alloc(256 * 1024, 1));
    writeFileSync(path.join(copyOut, "profile.json"), '{"passes":[]}');
    const untouched = render(opts.pngine, copy, path.join(scratch, "trace-out"));
    checks.hold(
      "nonInputFileChangesNothing",
      untouched.run.status === 0 && JSON.stringify(portable(untouched.manifest)) === JSON.stringify(baseline),
    );
  }

  const gone = inputs.find((row) => row.kind === "wgsl-fragment") ?? inputs[inputs.length - 1];
  if (reproduced && gone) {
    const relative = path.relative(clock, gone.path);
    const file = path.join(copy, relative);
    const kept = path.join(scratch, "kept.wgsl");
    copyFileSync(file, kept);
    rmSync(file);
    const failed = render(opts.pngine, copy, path.join(scratch, "failed-out"));
    let row = null;
    try {
      const attempt = JSON.parse(failed.run.stdout);
      row = attempt.status === "failed"
        ? attempt.unresolved.find((u) => u.displayPath === gone.displayPath) ?? null
        : null;
    } catch {
      row = null;
    }
    checks.hold(
      "missingImportNamed",
      failed.run.status === 3 && row !== null && row.code === "file_not_found" && path.isAbsolute(row.path),
      row ? { code: row.code, displayPath: row.displayPath, referrer: row.referrer?.displayPath ?? null } : failed.run.stderr.trim(),
    );
    checks.hold("failedAttemptPublishesNothing", !existsSync(path.join(scratch, "failed-out/show.png")) && !existsSync(path.join(scratch, "failed-out/graphics.json")));
    copyFileSync(kept, file);
    const recovered = render(opts.pngine, copy, path.join(scratch, "recovered-out"));
    checks.hold(
      "recoveryIsSameGeneration",
      recovered.run.status === 0 && JSON.stringify(portable(recovered.manifest)) === JSON.stringify(baseline),
    );
  }

  // 4. The pinned release baseline. Reported; a migrated piece differs on purpose.
  const matchesPinned = {
    graphics: manifest.output.sha256 === PINNED.graphics.sha256,
    inputs: totals.count === PINNED.inputs.count && totals.bytes === PINNED.inputs.bytes,
    soundtrack: null,
  };
  const pieceFiles = PIECE_FILES.map((name) => {
    const file = path.join(clock, name);
    if (!existsSync(file)) return { name, present: false };
    const bytes = readFileSync(file);
    const digest = sha256(bytes);
    if (name === "soundtrack.ogg") matchesPinned.soundtrack = digest === PINNED.soundtrack.sha256;
    return { name, present: true, sha256: digest, size: bytes.length };
  });

  const record = {
    schema: "pngine-clock-fixture/1",
    status: "ran",
    observedAt: new Date().toISOString().slice(0, 10),
    host: { platform: process.platform, arch: process.arch },
    pngine: {
      version: manifest.compilerVersion,
      binarySha256: sha256(readFileSync(opts.pngine)),
    },
    clock: {
      program: { displayPath: "program.sjon", sha256: inputs[0].sha256, size: inputs[0].size },
      pieceFiles,
    },
    render: {
      command: "render program.sjon -o <scratch>/out/show.png --manifest <scratch>/out/graphics.json",
      options: manifest.options,
      optionsHash: manifest.optionsHash,
      warnings,
      inputs: { ...totals, rows: portable(manifest).inputs },
      output: portable(manifest).output,
    },
    checks: checks.results,
    pinned: PINNED,
    matchesPinned,
  };

  if (opts.write) {
    mkdirSync(path.dirname(opts.write), { recursive: true });
    writeFileSync(opts.write, `${JSON.stringify(record, null, 2)}\n`);
  }

  const failed = checks.failed;
  const exit = failed.length === 0 ? 0 : 1;
  if (opts.json) {
    process.stdout.write(`${JSON.stringify(record, null, 2)}\n`);
  } else {
    process.stdout.write(`Clock production fixture: ${failed.length === 0 ? "every check held" : `${failed.length} check(s) failed`}\n`);
    process.stdout.write(`  compiler ${record.pngine.version}; ${totals.count} inputs, ${totals.bytes} bytes (${Object.entries(totals.byKind).map(([k, v]) => `${v} ${k}`).join(", ")})\n`);
    process.stdout.write(`  graphics ${manifest.output.size} bytes, sha256 ${manifest.output.sha256}\n`);
    for (const check of checks.results) process.stdout.write(`  ${check.ok ? "ok  " : "FAIL"} ${check.name}\n`);
    process.stdout.write(`  pinned baseline: graphics ${matchesPinned.graphics ? "matches" : "DIFFERS"}, inputs ${matchesPinned.inputs ? "match" : "DIFFER"}, soundtrack ${matchesPinned.soundtrack === null ? "absent" : matchesPinned.soundtrack ? "matches" : "DIFFERS"}\n`);
    for (const warning of warnings) process.stdout.write(`  ${warning}\n`);
    for (const check of failed) process.stdout.write(`  ${check.name}: ${JSON.stringify(check.detail ?? null)}\n`);
    if (opts.write) process.stdout.write(`  record written to ${path.relative(REPO, opts.write)}\n`);
  }
  return exit;
}

process.exit(main());
