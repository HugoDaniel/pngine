#!/usr/bin/env node
/**
 * Generate or verify `tests/fixtures/capabilities/refusals.json` (VGPU-02
 * task 3: characterize every current refusal).
 *
 * The golden is a behavioural snapshot, never hand-written: every row is made
 * by running the real CLI (`zig-out/bin/pngine`) on the smallest committed
 * document that reaches the refusal. Each row records the whole observable
 * contract — `exit`, `stdout`, `stderr`, `outputWritten` — plus a `sibling`:
 * the same document on a surface that supports it, so every negative row has
 * its positive control (exit 0, a real non-empty artifact).
 *
 * Placeholders keep the file machine-independent:
 *
 *   <input>  the case's input path (repo-relative, or `<tmp>/…` for a
 *            generated input)
 *   <out>    the artifact path inside the run's temporary directory
 *   <tmp>    the run's temporary directory itself
 *
 * Inputs are passed to the CLI repo-relative (it runs with `cwd: REPO`), so a
 * committed example never turns into an absolute host path. `normalize`
 * substitutes both the temp directory and the repository root before a row is
 * written or compared.
 *
 * Exit codes:
 *   0  verify matched (or `--regen` wrote the golden)
 *   1  a case differs from the golden (verify), or a case could not be
 *      characterized (a sibling failed, a preserved sentinel was overwritten)
 *   2  the CLI is absent, the golden is absent in verify mode, or a bad flag
 *
 * Needs `zig-out/bin/pngine`; without it the script refuses to write or verify
 * a golden from nothing.
 *
 * Run with: node scripts/gen-capability-refusals.mjs [--regen]
 */

import { spawnSync } from "node:child_process";
import {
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
import { fileURLToPath, pathToFileURL } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { crc32 } from "node:zlib";

export const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
export const CLI = path.join(REPO, "zig-out/bin/pngine");
export const GOLDEN = path.join(REPO, "tests", "fixtures", "capabilities", "refusals.json");
export const REGISTRY = path.join(REPO, "schema", "surface-capabilities.json");

/**
 * A valid 1x1 transparent PNG with no `pNGb`/`pNGx` chunk. `play` accepts PNG
 * input and refuses this container because it carries no PNGB payload.
 */
export const EMPTY_PNG = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==",
  "base64",
);

/** Planted before a `preserved` case; the refusal must leave it byte-identical. */
export const PRESERVED_SENTINEL = "pngine capability-refusal sentinel\n";

const PNG_OUT = "out.png";
const HTML_OUT = "out.html";

/**
 * Requirement markers that are not registry row ids (the test allowlists all
 * three):
 *
 * - `document.empty` — the pseudo requirement for a payload that reaches no
 *   registry row at all (`src/capabilities.zig:138-146`, the constant at
 *   `:181`). It is used only by play's payload/container refusals, which stop
 *   before any document requirement exists.
 * - `usage` — the CLI rejected its flags or input kind before any document
 *   requirement existed. A usage error is not a capability refusal.
 * - `container` — the PNG holds more than one decodable payload, so the
 *   refused thing is the container's cardinality, not a document requirement:
 *   both payloads have real rows of their own, and no registry id names "this
 *   PNG carries several documents". The CLI prints no suffix for it.
 */
const DOCUMENT_EMPTY_REQUIREMENT = "document.empty";
const USAGE_REQUIREMENT = "usage";
const CONTAINER_REQUIREMENT = "container";

/**
 * The play PNG cases are built in the temp dir, never committed:
 *
 * - the positive control is a payload-bearing PNG built from a committed
 *   document with `pngine compile` + `pngine embed` (the `.png` branch of
 *   `preparePage`'s switch);
 * - the multi-payload case appends a second PNGB payload with `pngine pack`;
 * - the invalid case packs bytes that are not a serialized PNGB body;
 * - the version case builds the valid payload PNG, then corrupts the pNGb
 *   version byte and fixes that chunk's CRC — the smallest corrupt case.
 */
const VALID_PAYLOAD_DOCUMENT = "examples/simple_triangle.sjon";
const VALID_PAYLOAD_PATH = "<tmp>/valid-payload.png";
const SECOND_PAYLOAD_BODY = "examples/test_data_base64.sjon";
/** The smallest committed payload-free PNG: the carrier for the embed/pack cases. */
const PLAIN_PNG = "examples/invalid/pixel.png";
const INVALID_PAYLOAD_BODY = "examples/test_data_base64.sjon";

/**
 * One case per reachable refusal, in the plan's table order.
 *
 * `argv`/`input`/`sibling.argv` are templates; `output` names the destination
 * inside the temp dir (never part of the golden). `setup` builds a generated
 * input. `preserved`, when present, is the sentinel planted at the destination
 * first — a separate preserved twin for the no-write guarantee.
 */
export const CASES = [
  {
    id: "mini.frame-guards",
    surface: "mini",
    requirement: "frame.controls",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/frame_guards.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.frame-guards-preserved",
    surface: "mini",
    requirement: "frame.controls",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/frame_guards.sjon",
    output: PNG_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.required-limits",
    surface: "mini",
    requirement: "device.limits",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/webgpu_compute_512.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.frame-inputs",
    surface: "mini",
    requirement: "queue.runtime-uniforms.frame-indexes",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/frame_index.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.unsupported-command",
    surface: "mini",
    requirement: "queue.write-buffer",
    argv: ["<input>", "-o", "<out>", "--flat"],
    // The smallest self-contained committed document that reaches the
    // generic command arm (the shadow-mapping example is smaller on disk but
    // only imports the scene that really carries the command).
    input: "examples/test_data_base64.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.unsupported-command-preserved",
    surface: "mini",
    requirement: "queue.write-buffer",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/test_data_base64.sjon",
    output: PNG_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.render-pool",
    surface: "mini",
    requirement: "pass.render-pool",
    // `pass_bloom`'s feedback pass selects its bind group by frame_counter.
    // The capture runs every frame, but pNGf cannot select a pool member at
    // run time, so the pre-capture scan refuses before flattening.
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/pass_bloom.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.render-pool-preserved",
    surface: "mini",
    requirement: "pass.render-pool",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "examples/pass_bloom.sjon",
    output: PNG_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.multi-frame",
    surface: "mini",
    requirement: "frame.structure.multi",
    // The fact-only witness: the capture records both frames back to back,
    // but pNGf has no frame switching to select one at run time.
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "tests/fixtures/capabilities/two_frames.sjon",
    output: PNG_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "mini.multi-frame-preserved",
    surface: "mini",
    requirement: "frame.structure.multi",
    argv: ["<input>", "-o", "<out>", "--flat"],
    input: "tests/fixtures/capabilities/two_frames.sjon",
    output: PNG_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.frame-guards",
    surface: "html",
    requirement: "frame.controls",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "examples/frame_guards.sjon",
    output: HTML_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.unsupported-command",
    surface: "html",
    requirement: "resource.image",
    argv: ["<input>", "-o", "<out>", "--html"],
    // `create_image_bitmap` is the smallest committed example's first
    // command the HTML codegen cannot emit (js_codegen.zig:1164).
    input: "examples/texture_write_dynamic.sjon",
    output: HTML_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.unsupported-command-preserved",
    surface: "html",
    requirement: "resource.image",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "examples/texture_write_dynamic.sjon",
    output: HTML_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.write-texture-dynamic-extent",
    surface: "html",
    requirement: "queue.write-texture-dynamic-extent",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "tests/fixtures/capabilities/write_texture_dynamic_extent.sjon",
    output: HTML_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.render-pool",
    surface: "html",
    requirement: "pass.render-pool",
    // The HTML writer has the same pre-capture scan as --flat; see
    // mini.render-pool.
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "examples/pass_bloom.sjon",
    output: HTML_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.render-pool-preserved",
    surface: "html",
    requirement: "pass.render-pool",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "examples/pass_bloom.sjon",
    output: HTML_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.multi-frame",
    surface: "html",
    requirement: "frame.structure.multi",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "tests/fixtures/capabilities/two_frames.sjon",
    output: HTML_OUT,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "html.multi-frame-preserved",
    surface: "html",
    requirement: "frame.structure.multi",
    argv: ["<input>", "-o", "<out>", "--html"],
    input: "tests/fixtures/capabilities/two_frames.sjon",
    output: HTML_OUT,
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["<input>", "-o", "<out>"], output: PNG_OUT },
  },
  {
    id: "play.not-a-payload",
    surface: "play",
    requirement: DOCUMENT_EMPTY_REQUIREMENT,
    // No PNGB payload: the PNG itself is the refusal's subject, so the input
    // is generated in the temp dir rather than committed.
    argv: ["play", "<input>", "-o", "<out>"],
    input: "<tmp>/not-a-payload.png",
    output: HTML_OUT,
    setup: "png-without-payload",
    // The positive control is the `.png` branch itself: a payload-bearing
    // PNG built in the temp dir and played. There is no surface neighbour for
    // a container with no payload at all.
    sibling: { argv: ["play", VALID_PAYLOAD_PATH, "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.bad-duration",
    surface: "play",
    requirement: USAGE_REQUIREMENT,
    argv: ["play", "<input>", "--duration", "0", "-o", "<out>"],
    input: "examples/simple_triangle.sjon",
    output: HTML_OUT,
    sibling: { argv: ["play", "<input>", "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.multiple-payloads",
    surface: "play",
    requirement: CONTAINER_REQUIREMENT,
    argv: ["play", "<input>", "-o", "<out>"],
    input: "<tmp>/multiple-payloads.png",
    output: HTML_OUT,
    setup: "multiple-payloads",
    sibling: { argv: ["play", VALID_PAYLOAD_PATH, "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.unsupported-payload-version",
    surface: "play",
    requirement: DOCUMENT_EMPTY_REQUIREMENT,
    argv: ["play", "<input>", "-o", "<out>"],
    input: "<tmp>/unsupported-payload-version.png",
    output: HTML_OUT,
    setup: "unsupported-payload-version",
    sibling: { argv: ["play", VALID_PAYLOAD_PATH, "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.invalid-payload",
    surface: "play",
    requirement: DOCUMENT_EMPTY_REQUIREMENT,
    argv: ["play", "<input>", "-o", "<out>"],
    input: "<tmp>/invalid-payload.png",
    output: HTML_OUT,
    setup: "invalid-payload",
    sibling: { argv: ["play", VALID_PAYLOAD_PATH, "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.invalid-payload-preserved",
    surface: "play",
    requirement: DOCUMENT_EMPTY_REQUIREMENT,
    argv: ["play", "<input>", "-o", "<out>"],
    input: "<tmp>/invalid-payload.png",
    output: HTML_OUT,
    setup: "invalid-payload",
    preserved: PRESERVED_SENTINEL,
    sibling: { argv: ["play", VALID_PAYLOAD_PATH, "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "play.wrong-input-kind",
    surface: "play",
    requirement: USAGE_REQUIREMENT,
    argv: ["play", "<input>", "-o", "<out>"],
    // A recognized non-SJON, non-PNG kind reaches the `.sjon`/`.png`-only
    // switch instead of readInput's extension gate.
    input: "tests/npm/fixtures/abi/v1/payloads/simple_triangle.pngb",
    output: HTML_OUT,
    sibling: { argv: ["play", "examples/simple_triangle.sjon", "-o", "<out>"], output: HTML_OUT },
  },
  {
    id: "validate.unknown-target",
    surface: "validate",
    requirement: USAGE_REQUIREMENT,
    argv: ["validate", "<input>", "--target", "bogus", "--json"],
    input: "examples/simple_triangle.sjon",
    output: null,
    // The positive control is `validate` itself on the same document without
    // the bad flag: exit 0, machine-readable stdout, and no artifact.
    sibling: { argv: ["validate", "<input>", "--json"], output: null },
  },
];

/** Run the CLI from the repo root so relative fixture paths are stable. */
function runCli(argv) {
  const result = spawnSync(CLI, argv, { cwd: REPO, encoding: "utf8" });
  if (result.error) throw result.error;
  if (result.status === null) {
    throw new Error(`pngine terminated by signal ${result.signal}: ${argv.join(" ")}`);
  }
  return {
    status: result.status,
    stdout: result.stdout ?? "",
    stderr: result.stderr ?? "",
  };
}

/**
 * Substitute the run's temp directory and the repository root before either
 * can enter the golden. Inputs are passed repo-relative, so `<repo>` is a
 * defensive substitution, not the normal spelling.
 */
export function normalize(text, tmpDir) {
  return text.split(tmpDir).join("<tmp>").split(REPO).join("<repo>");
}

/**
 * Resolve a template input. Committed inputs stay repo-relative (the CLI runs
 * with `cwd: REPO`), so no host path can reach the golden; generated inputs
 * resolve into the run's temp directory.
 */
function resolveInput(input, tmpDir) {
  if (input.startsWith("<tmp>/")) return path.join(tmpDir, input.slice("<tmp>/".length));
  return input;
}

function resolveArgv(argv, { inputPath, outPath, tmpDir }) {
  return argv.map((arg) =>
    arg
      .split("<input>")
      .join(inputPath)
      .split("<out>")
      .join(outPath ?? "")
      .split("<tmp>")
      .join(tmpDir),
  );
}

/** Run one CLI command whose only job is to build a case input. */
function runSetup(argv, what) {
  const result = runCli(argv);
  if (result.status !== 0) {
    throw new Error(`${what} exited ${result.status} (expected 0)\n${result.stderr}`);
  }
  return result;
}

/** The positive-control PNG: a committed document compiled and embedded. */
function buildValidPayloadPng(tmpDir) {
  const out = path.join(tmpDir, "valid-payload.png");
  const bytecode = path.join(tmpDir, "valid-payload.pngb");
  mkdirSync(path.dirname(out), { recursive: true });
  runSetup(["compile", VALID_PAYLOAD_DOCUMENT, "-o", bytecode], "compile the valid payload");
  runSetup(["embed", PLAIN_PNG, bytecode, "-o", out], "embed the valid payload");
  return out;
}

/**
 * Set a PNG legacy `pNGb` chunk's version byte and repair that chunk's CRC.
 * `pngine pack`/`embed` expose no version flag; this is the smallest corrupt
 * case that reaches `inspectPng`'s version check.
 */
function setPngbVersion(pngPath, version) {
  const bytes = readFileSync(pngPath);
  let offset = 8;
  while (offset + 12 <= bytes.length) {
    const length = bytes.readUInt32BE(offset);
    const type = bytes.toString("ascii", offset + 4, offset + 8);
    const dataStart = offset + 8;
    const crcStart = dataStart + length;
    if (crcStart + 4 > bytes.length) break;
    if (type === "pNGb") {
      if (length < 1) throw new Error(`${pngPath}: pNGb chunk has no version byte`);
      bytes[dataStart] = version;
      bytes.writeUInt32BE(crc32(bytes.subarray(offset + 4, crcStart)) >>> 0, crcStart);
      writeFileSync(pngPath, bytes);
      return;
    }
    offset = crcStart + 4;
  }
  throw new Error(`${pngPath}: no pNGb chunk to corrupt`);
}

/** Build a generated input before the refused CLI invocation runs. */
function prepareInput(caseDef, tmpDir, inputPath) {
  switch (caseDef.setup) {
    case undefined:
      return;
    case "png-without-payload": {
      mkdirSync(path.dirname(inputPath), { recursive: true });
      writeFileSync(inputPath, EMPTY_PNG);
      buildValidPayloadPng(tmpDir);
      return;
    }
    case "multiple-payloads": {
      const base = buildValidPayloadPng(tmpDir);
      mkdirSync(path.dirname(inputPath), { recursive: true });
      runSetup(
        ["pack", base, "--add", `PNGB=${SECOND_PAYLOAD_BODY}`, "-o", inputPath],
        "pack a second PNGB payload",
      );
      return;
    }
    case "unsupported-payload-version": {
      const base = buildValidPayloadPng(tmpDir);
      mkdirSync(path.dirname(inputPath), { recursive: true });
      writeFileSync(inputPath, readFileSync(base));
      setPngbVersion(inputPath, 2);
      return;
    }
    case "invalid-payload": {
      buildValidPayloadPng(tmpDir);
      mkdirSync(path.dirname(inputPath), { recursive: true });
      runSetup(
        ["pack", PLAIN_PNG, "--add", `PNGB=${INVALID_PAYLOAD_BODY}`, "-o", inputPath],
        "pack a non-PNGB body",
      );
      return;
    }
    default:
      throw new Error(`${caseDef.id}: unknown setup '${caseDef.setup}'`);
  }
}

/**
 * Execute one case in `tmpDir` and return every observable fact, normalized.
 *
 * Throws when the sibling (the positive control) does not really succeed: a
 * golden whose neighbour is broken would pin the wrong thing.
 */
export function executeCase(caseDef, tmpDir) {
  const caseDir = path.join(tmpDir, caseDef.id);
  mkdirSync(caseDir, { recursive: true });

  const inputPath = resolveInput(caseDef.input, tmpDir);
  prepareInput(caseDef, tmpDir, inputPath);

  const outPath = caseDef.output ? path.join(caseDir, caseDef.output) : null;
  if (caseDef.preserved !== undefined && outPath !== null) {
    mkdirSync(path.dirname(outPath), { recursive: true });
    writeFileSync(outPath, caseDef.preserved);
  }

  const argv = resolveArgv(caseDef.argv, { inputPath, outPath, tmpDir });
  const result = runCli(argv);
  const outputWritten = outPath === null ? false : existsSync(outPath);
  const preservedBytes =
    caseDef.preserved !== undefined
      ? existsSync(outPath)
        ? readFileSync(outPath, "utf8")
        : null
      : undefined;

  const siblingInput = caseDef.sibling.input
    ? resolveInput(caseDef.sibling.input, tmpDir)
    : inputPath;
  const siblingOut =
    caseDef.sibling.output == null ? null : path.join(caseDir, "sibling", caseDef.sibling.output);
  if (siblingOut !== null) mkdirSync(path.dirname(siblingOut), { recursive: true });
  const siblingArgv = resolveArgv(caseDef.sibling.argv, {
    inputPath: siblingInput,
    outPath: siblingOut,
    tmpDir,
  });
  const sibling = runCli(siblingArgv);
  const siblingBytes =
    siblingOut !== null && existsSync(siblingOut) ? statSync(siblingOut).size : null;
  if (sibling.status !== 0) {
    throw new Error(
      `${caseDef.id}: sibling exited ${sibling.status} (expected 0)\n${sibling.stderr}`,
    );
  }
  if (siblingOut !== null && siblingBytes === 0) {
    throw new Error(`${caseDef.id}: sibling wrote no bytes to ${caseDef.sibling.output}`);
  }

  const observed = {
    id: caseDef.id,
    surface: caseDef.surface,
    requirement: caseDef.requirement,
    argv: caseDef.argv,
    input: caseDef.input,
    exit: result.status,
    stdout: normalize(result.stdout, tmpDir),
    stderr: normalize(result.stderr, tmpDir),
    outputWritten,
    sibling: {
      argv: caseDef.sibling.argv,
      exit: sibling.status,
      outputWritten: siblingOut === null ? false : existsSync(siblingOut),
    },
    siblingBytes,
  };
  if (caseDef.preserved !== undefined) {
    observed.preserved = caseDef.preserved;
    observed.preservedBytes = preservedBytes;
  }
  return observed;
}

/** The golden's row for one case, without the runner's transient fields. */
export function goldenRow(observed) {
  const row = {
    id: observed.id,
    surface: observed.surface,
    requirement: observed.requirement,
    argv: observed.argv,
    input: observed.input,
    exit: observed.exit,
    stdout: observed.stdout,
    stderr: observed.stderr,
    outputWritten: observed.outputWritten,
  };
  if ("preserved" in observed) row.preserved = observed.preserved;
  row.sibling = {
    argv: observed.sibling.argv,
    exit: observed.sibling.exit,
    outputWritten: observed.sibling.outputWritten,
  };
  return row;
}

/**
 * Run every case and build the whole golden document plus the raw observations
 * the behavioural tests use. Exported so the test can compare the whole
 * document instead of a fixed field list.
 */
export function buildGolden() {
  const registry = JSON.parse(readFileSync(REGISTRY, "utf8"));
  const tmpDir = mkdtempSync(path.join(os.tmpdir(), "pngine-capability-refusals-"));
  try {
    const observations = [];
    const cases = CASES.map((caseDef) => {
      const observed = executeCase(caseDef, tmpDir);
      if (caseDef.preserved !== undefined && observed.preservedBytes !== caseDef.preserved) {
        throw new Error(
          `${caseDef.id}: the refusal did not preserve the planted sentinel ` +
            `(expected ${JSON.stringify(caseDef.preserved)}, got ${JSON.stringify(observed.preservedBytes)})`,
        );
      }
      observations.push(observed);
      return goldenRow(observed);
    });
    return { golden: { registryVersion: registry.registryVersion, cases }, observations };
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
}

function diffRows(actual, expected) {
  const diffs = [];
  const check = (field, a, e) => {
    if (!isDeepStrictEqual(a, e)) diffs.push({ field, actual: a, expected: e });
  };
  check("surface", actual.surface, expected.surface);
  check("requirement", actual.requirement, expected.requirement);
  check("argv", actual.argv, expected.argv);
  check("input", actual.input, expected.input);
  check("exit", actual.exit, expected.exit);
  check("stdout", actual.stdout, expected.stdout);
  check("stderr", actual.stderr, expected.stderr);
  check("outputWritten", actual.outputWritten, expected.outputWritten);
  if ("preserved" in expected) {
    check("preserved", actual.preservedBytes, expected.preserved);
  }
  check("sibling.argv", actual.sibling?.argv, expected.sibling?.argv);
  check("sibling.exit", actual.sibling?.exit, expected.sibling?.exit);
  check("sibling.outputWritten", actual.sibling?.outputWritten, expected.sibling?.outputWritten);
  return diffs;
}

function show(value) {
  return JSON.stringify(value, null, 2);
}

function canonicalGoldenText(golden) {
  return `${JSON.stringify(golden, null, 2)}\n`;
}

function verifyGolden() {
  if (!existsSync(GOLDEN)) {
    console.error(
      `Error: ${path.relative(REPO, GOLDEN)} is absent; run ` +
        "`node scripts/gen-capability-refusals.mjs --regen` to create it.",
    );
    return 2;
  }
  const committedText = readFileSync(GOLDEN, "utf8");
  const committed = JSON.parse(committedText);
  let actual;
  try {
    actual = buildGolden();
  } catch (err) {
    // Same contract as --regen: a broken sibling is a reported error, not a
    // stack trace that hides which case could not be characterized.
    console.error(`Error: ${err.message}`);
    return 1;
  }
  const committedGolden = committed;
  const actualGolden = actual.golden;
  let failures = 0;

  // Whole-document comparison. A hand-added key or a removed/renamed row is a
  // diff even though the per-case field list above cannot see it. Key order
  // and whitespace are caught by comparing the canonical serialization too.
  const documentsEqual = isDeepStrictEqual(committedGolden, actualGolden);
  if (!documentsEqual) {
    if (committedGolden.registryVersion !== actualGolden.registryVersion) {
      console.error(
        `golden: field registryVersion differs\n  expected: ${show(committedGolden.registryVersion)}\n` +
          `  actual:   ${show(actualGolden.registryVersion)}`,
      );
      failures += 1;
    }

    const committedIds = (committedGolden.cases ?? []).map((row) => row.id);
    const actualIds = actualGolden.cases.map((row) => row.id);
    if (!isDeepStrictEqual(committedIds, actualIds)) {
      console.error(
        `golden: case list differs\n  expected: ${show(committedIds)}\n  actual:   ${show(actualIds)}`,
      );
      failures += 1;
    }

    const committedById = new Map((committedGolden.cases ?? []).map((row) => [row.id, row]));
    for (const observed of actual.observations) {
      const expected = committedById.get(observed.id);
      if (!expected) {
        console.error(`case ${observed.id}: missing from the golden; run --regen`);
        failures += 1;
        continue;
      }
      for (const diff of diffRows(observed, expected)) {
        console.error(
          `case ${observed.id}: field ${diff.field} differs\n` +
            `  expected: ${show(diff.expected)}\n  actual:   ${show(diff.actual)}`,
        );
        failures += 1;
      }
    }
    // A key, row or document shape outside the field list: still a failure.
    if (failures === 0) {
      console.error("golden: the document differs outside the tracked fields; run --regen");
      failures += 1;
    }
  }

  if (documentsEqual && committedText !== canonicalGoldenText(actualGolden)) {
    console.error(
      "golden: not in canonical form (key order or whitespace differs); run --regen",
    );
    failures += 1;
  }

  if (failures === 0) console.log(`capability refusals: ${actualGolden.cases.length} cases match`);
  return failures === 0 ? 0 : 1;
}

function main(argv) {
  let regen = false;
  for (const arg of argv) {
    if (arg === "--regen") {
      regen = true;
    } else {
      console.error(`Error: unknown argument '${arg}'\nusage: node scripts/gen-capability-refusals.mjs [--regen]`);
      return 2;
    }
  }

  if (!existsSync(CLI)) {
    console.error(
      "Error: zig-out/bin/pngine is not built — run `zig build` first. " +
        "Refusing to write or verify a refusal golden without the real CLI.",
    );
    return 2;
  }

  if (!regen) return verifyGolden();

  let golden;
  try {
    golden = buildGolden().golden;
  } catch (err) {
    console.error(`Error: ${err.message}`);
    return 1;
  }
  mkdirSync(path.dirname(GOLDEN), { recursive: true });
  writeFileSync(GOLDEN, canonicalGoldenText(golden));
  console.log(`wrote ${path.relative(REPO, GOLDEN)} (${golden.cases.length} cases)`);
  return 0;
}

const invokedAsScript =
  process.argv[1] !== undefined &&
  import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href;

if (invokedAsScript) process.exit(main(process.argv.slice(2)));
