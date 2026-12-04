#!/usr/bin/env node
/**
 * VGPU-16 Task 5 — deterministic agent smoke eval (plan 16, step 7).
 *
 * A task an agent would actually attempt, run end to end from a clean temporary
 * project, using only the documentation the installed package ships:
 *
 *   1. find the minimal `(pass …)` fullscreen program in the staged
 *      `llms.txt` and the `(pass …)` sugar contract in the staged
 *      `docs/sjon-reference.md`;
 *   2. write that program and validate it;
 *   3. compile it, require an artifact and check the size the compiler
 *      reported against the bytes on disk;
 *   4. inspect it and require `validate` and `inspect` to report the same
 *      requirements — the same program — with no errors or warnings;
 *   5. inspect it again with `--extract-wgsl --json`, require the assembled
 *      WGSL to contain the prelude the docs promise (PngineInputs at group 0
 *      binding 0, the fragment the guide wrote, `pngine.time`), and require
 *      `pixelEvidence:false` in every report. This host has no renderer; the
 *      eval must not pretend it produced pixels.
 *
 * The documentation is the input, not a comment: the program is extracted from
 * the fence, so a doc edit that stops the fence from compiling turns this eval
 * red (tests/npm/agent-smoke-eval.test.js proves that with temporary copies).
 *
 * Every assertion is named; the process exits 1 if any fails. It writes nothing
 * into the repository and removes its temporary project.
 *
 * Usage:
 *   node scripts/agent-evals.mjs
 *   node scripts/agent-evals.mjs --package npm/pngine --cli zig-out/bin/pngine
 *   node scripts/agent-evals.mjs --package /tmp/perturbed-package
 */

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const DEFAULT_PACKAGE = "npm/pngine";
const DEFAULT_CLI = "zig-out/bin/pngine";

function usage(message) {
  console.error(`agent-evals: ${message}`);
  console.error(
    "usage: node scripts/agent-evals.mjs [--package <dir>] [--cli <path>]",
  );
  process.exit(2);
}

function parseArgs(argv) {
  const options = { package: DEFAULT_PACKAGE, cli: DEFAULT_CLI };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      console.log("usage: node scripts/agent-evals.mjs [--package <dir>] [--cli <path>]");
      process.exit(0);
    }
    if (arg === "--package" || arg === "--cli") {
      const value = argv[i + 1];
      if (!value) usage(`${arg} needs a value`);
      options[arg.slice(2)] = value;
      i += 1;
      continue;
    }
    usage(`unknown argument ${arg}`);
  }
  return options;
}

/** True when `child` is `parent` or below it. */
function isInside(parent, child) {
  const relative = path.relative(parent, child);
  return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative));
}

/**
 * Every fenced block with the given info string, in file order.
 * A fence with no closing marker is ignored, so a truncated guide fails the
 * caller's exact-count check rather than silently using a prefix.
 */
function fencedBlocks(text, info) {
  const marker = "```" + info + "\n";
  const blocks = [];
  let from = 0;
  for (;;) {
    const start = text.indexOf(marker, from);
    if (start === -1) break;
    const bodyStart = start + marker.length;
    const end = text.indexOf("\n```", bodyStart);
    if (end === -1) break;
    blocks.push(text.slice(bodyStart, end));
    from = end + 4;
  }
  return blocks;
}

function main() {
  const options = parseArgs(process.argv.slice(2));
  const pkgDir = path.resolve(REPO, options.package);
  const cli = path.resolve(REPO, options.cli);
  const llmsPath = path.join(pkgDir, "llms.txt");
  const referencePath = path.join(pkgDir, "docs/sjon-reference.md");

  const results = [];
  const check = (name, fn) => {
    try {
      const detail = fn();
      results.push({ name, ok: true });
      console.log(`PASS ${name}${detail ? ` — ${detail}` : ""}`);
    } catch (error) {
      results.push({ name, ok: false, error: error.message });
      console.log(`FAIL ${name}: ${error.message}`);
    }
  };

  const project = mkdtempSync(path.join(tmpdir(), "pngine-agent-eval-"));
  const sourceName = "minimal_pass.sjon";
  const artifactName = "minimal_pass.pngb";
  const sourcePath = path.join(project, sourceName);
  const artifactPath = path.join(project, artifactName);

  const run = (args) => {
    const result = spawnSync(cli, args, {
      cwd: project,
      encoding: "utf8",
      timeout: 120_000,
    });
    if (result.error) {
      throw new Error(`could not run ${cli}: ${result.error.message}`);
    }
    return {
      status: result.status,
      stdout: result.stdout ?? "",
      stderr: result.stderr ?? "",
    };
  };

  let llms = null;
  let reference = null;
  let program = null;
  let validateReport = null;
  let inspectReport = null;
  let extractReport = null;
  let artifactBytes = null;

  console.log(`agent-smoke-eval: package ${pkgDir}`);
  console.log(`agent-smoke-eval: cli     ${cli}`);

  try {
    check("staged-docs", () => {
      assert.ok(existsSync(llmsPath), `missing staged doc: ${llmsPath}`);
      assert.ok(existsSync(referencePath), `missing staged doc: ${referencePath}`);
      const repoDocs = path.join(REPO, "docs");
      assert.ok(
        !isInside(repoDocs, llmsPath),
        `llms.txt must come from the installed package, not ${repoDocs}`,
      );
      assert.ok(
        !isInside(repoDocs, referencePath),
        `sjon-reference.md must come from the installed package, not ${repoDocs}`,
      );
      llms = readFileSync(llmsPath, "utf8");
      reference = readFileSync(referencePath, "utf8");
      return `${path.relative(REPO, llmsPath)} + ${path.relative(REPO, referencePath)}`;
    });

    check("guide-minimal-pass", () => {
      assert.ok(llms, "staged llms.txt was not read");
      const heading = "## `(pass …)` sugar";
      const start = llms.indexOf(heading);
      assert.notEqual(start, -1, "the guide has a `(pass …)` sugar section");
      const next = llms.indexOf("\n## ", start + heading.length);
      const section = llms.slice(start, next === -1 ? undefined : next);
      const blocks = fencedBlocks(section, "sjon");
      assert.equal(
        blocks.length,
        1,
        `the (pass …) sugar section must contain exactly one sjon fence, found ${blocks.length}`,
      );
      const block = blocks[0];
      assert.ok(block.includes("pass-graph"), "the fence uses pass-graph");
      assert.match(block, /\(pass\s+:name\b/, "the fence uses (pass :name …)");
      assert.ok(block.includes("pngine.time"), "the fence uses pngine.time");
      program = `${block.trimEnd()}\n`;
      return `${program.split("\n").length} lines from the guide's (pass …) sugar section`;
    });

    check("reference-pass-sugar", () => {
      assert.ok(reference, "staged sjon-reference.md was not read");
      assert.match(reference, /### `\(pass …\)` Sugar/, "the (pass …) sugar section is documented");
      assert.ok(reference.includes("(pass-graph"), "pass-graph is documented");
      assert.match(reference, /\(pass :name <name>/, "the pass form's :name key is documented");
      assert.match(reference, /:code "<WGSL shader code>"/, "the pass form's :code key is documented");
      assert.match(
        reference,
        /\|\s*Uniform buf\s*\|\s*Code names `pngine`\s*\|\s*0\s*\|/,
        "the uniform-buffer rule names `pngine` at binding 0",
      );
      assert.match(
        reference,
        /\|\s*`pngine-inputs`\s*\|\s*16 bytes\s*\|\s*time\(f32\), width\(f32\), height\(f32\), aspect\(f32\)/,
        "the pngine-inputs layout is the documented 16-byte time/width/height/aspect record",
      );
      return "pass-graph/pass/:code + pngine uniform at binding 0 + 16-byte inputs";
    });

    check("doc-program-validates", () => {
      assert.ok(program, "the guide's minimal pass fence was not found");
      writeFileSync(sourcePath, program);
      const result = run(["validate", sourceName, "--json"]);
      assert.equal(result.status, 0, `validate exited ${result.status}: ${result.stderr.trim()}`);
      assert.equal(result.stderr, "", `validate --json wrote diagnostics to stderr: ${result.stderr}`);
      validateReport = JSON.parse(result.stdout);
      assert.equal(validateReport.status, "ok", "validate status is ok");
      assert.deepEqual(validateReport.diagnostics, [], "validate reports no diagnostics");
      return "exit 0, status ok, 0 diagnostics";
    });

    check("doc-program-compiles", () => {
      assert.ok(program, "the guide's minimal pass fence was not found");
      const result = run(["compile", sourceName, "-o", artifactName]);
      assert.equal(result.status, 0, `compile exited ${result.status}: ${result.stderr.trim()}`);
      assert.ok(existsSync(artifactPath), "compile wrote the artifact");
      assert.ok(statSync(artifactPath).size > 0, "the artifact is not empty");
      return `${artifactName} written`;
    });

    check("payload-size", () => {
      assert.ok(existsSync(artifactPath), "the compiled artifact is missing");
      artifactBytes = statSync(artifactPath).size;
      assert.ok(artifactBytes > 0, "the payload is empty");
      const result = run(["compile", sourceName, "-o", artifactName]);
      assert.equal(result.status, 0, `compile exited ${result.status}: ${result.stderr.trim()}`);
      const reported = result.stderr.match(/\((\d+) bytes\)/);
      assert.ok(reported, `compile did not state a byte size: ${result.stderr.trim()}`);
      assert.equal(
        Number(reported[1]),
        statSync(artifactPath).size,
        `compile reported ${reported[1]} bytes but wrote ${statSync(artifactPath).size}`,
      );
      return `${artifactBytes} bytes, matches the compiler's own report`;
    });

    check("validate-inspect-agree", () => {
      assert.ok(validateReport, "the validate report is missing");
      const result = run(["inspect", sourceName, "--json"]);
      assert.equal(result.status, 0, `inspect exited ${result.status}: ${result.stderr.trim()}`);
      assert.equal(result.stderr, "", `inspect --json wrote diagnostics to stderr: ${result.stderr}`);
      inspectReport = JSON.parse(result.stdout);
      assert.equal(inspectReport.status, "ok", "inspect status is ok");
      assert.deepEqual(inspectReport.errors, [], "inspect reports no errors");
      assert.deepEqual(inspectReport.warnings, [], "inspect reports no warnings");
      const validated = validateReport.requirements.map((row) => row.id);
      const inspected = inspectReport.requirements.map((row) => row.id);
      assert.ok(validated.length > 0, "validate reported no requirements");
      assert.deepEqual(
        inspected,
        validated,
        "validate and inspect must report the same requirements for the same program",
      );
      return `${validated.length} requirements agree`;
    });

    check("inspect-payload", () => {
      assert.ok(inspectReport, "the inspect report is missing");
      assert.equal(inspectReport.input, sourceName, "inspect names the program it read");
      assert.equal(inspectReport.device, "wamr", "inspect ran the WAMR analysis");
      assert.equal(inspectReport.pixelEvidence, false, "inspect does not claim pixels");
      assert.equal(typeof inspectReport.module, "object", "inspect reports module facts");
      assert.ok(
        Number.isInteger(inspectReport.module.bytecode_size) && inspectReport.module.bytecode_size > 0,
        "the bytecode size is a positive integer",
      );
      assert.equal(inspectReport.module.wgsl_entries_count, 1, "one WGSL shader module");
      assert.equal(inspectReport.module.has_executor, false, "the artifact carries no executor");
      return `device wamr, bytecode ${inspectReport.module.bytecode_size} B, pixelEvidence false`;
    });

    check("wgsl-prelude", () => {
      const result = run(["inspect", sourceName, "--extract-wgsl", "--json"]);
      assert.equal(result.status, 0, `extract-wgsl exited ${result.status}: ${result.stderr.trim()}`);
      extractReport = JSON.parse(result.stdout);
      assert.equal(extractReport.status, "ok", "extract-wgsl status is ok");
      assert.equal(extractReport.pixelEvidence, false, "extract-wgsl does not claim pixels");
      assert.ok(Array.isArray(extractReport.wgsl_shaders), "wgsl_shaders is a list");
      assert.equal(extractReport.wgsl_shaders.length, 1, "the program assembles one shader");
      const shader = extractReport.wgsl_shaders[0];
      assert.equal(typeof shader.source, "string", "the shader source is a string");
      assert.equal(shader.source_length, shader.source.length, "source_length matches the source");
      assert.match(
        shader.source,
        /struct PngineInputs\s*\{[^}]*\btime:\s*f32\b[^}]*\bwidth:\s*f32\b[^}]*\bheight:\s*f32\b[^}]*\baspect:\s*f32\b[^}]*\}/s,
        "the prelude declares the documented 16-byte PngineInputs record",
      );
      assert.match(
        shader.source,
        /@group\(0\)\s*@binding\(0\)\s*var<uniform>\s*pngine:\s*PngineInputs;/,
        "the prelude binds pngine to group 0 binding 0",
      );
      assert.match(
        shader.source,
        /@fragment fn fs\(@builtin\(position\) pos: vec4f\)/,
        "the guide's fragment is assembled",
      );
      for (const field of ["pngine.time", "pngine.width", "pngine.height"]) {
        assert.ok(shader.source.includes(field), `the assembled WGSL uses ${field}`);
      }
      assert.ok(
        shader.entry_points.some((entry) => entry.name === "fs" && entry.stage === "fragment"),
        "the fragment entry point is fs",
      );
      return "1 shader, PngineInputs/group 0 binding 0, @fragment fs, pngine.time/width/height";
    });

    check("no-pixels", () => {
      assert.ok(inspectReport, "the inspect --json report is missing");
      assert.equal(inspectReport.pixelEvidence, false, "inspect --json says pixelEvidence:false");
      assert.ok(extractReport, "the extract-wgsl report is missing");
      assert.equal(extractReport.pixelEvidence, false, "extract-wgsl says pixelEvidence:false");
      const text = run(["inspect", sourceName]);
      assert.equal(text.status, 0, `inspect text exited ${text.status}: ${text.stderr.trim()}`);
      assert.equal(text.stdout, "", "the text report does not mix into stdout");
      assert.match(text.stderr, /pixelEvidence: false/, "the text report says pixelEvidence:false");
      return "both inspect forms say pixelEvidence:false; no render is claimed";
    });
  } finally {
    rmSync(project, { recursive: true, force: true });
  }

  const failed = results.filter((result) => !result.ok);
  console.log(
    `agent-smoke-eval: ${results.length - failed.length} passed, ${failed.length} failed`,
  );
  if (failed.length > 0) process.exitCode = 1;
}

main();
