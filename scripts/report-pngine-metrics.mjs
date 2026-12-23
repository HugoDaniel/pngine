#!/usr/bin/env node
/**
 * Collect the VGPU evidence report (plan 01, Tasks 1–2).
 *
 * `--write` collects the contract's sections from the real repository and
 * writes them; `--check` collects the same way in memory and prints one line
 * per semantic difference against a committed report. Provenance (`commit`,
 * `generatedAt`, `toolchain`) never participates in the comparison.
 *
 * Everything machine-dependent that cannot be measured is an
 * `{ "unavailable": "<reason>" }` record, never zero. A missing CLI, a
 * malformed `--json` reply, or a failed compile is a hard error: the report
 * must fail rather than silently omitting a row.
 *
 * Collection never writes inside the repository tree; every artifact lands in
 * an OS temp directory that is removed at the end of the run.
 */

import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs, { readFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { gzipSync } from "node:zlib";

import {
  COMMAND_KEYS,
  ENVIRONMENT_FIELDS,
  compareReports,
  loadExecutorVariants,
  loadRuntimeBudgets,
  loadRuntimeProfiles,
  summarizeReport,
  validateReport,
} from "./lib/pngine-metrics.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..");
const PROGRAM = "report-pngine-metrics";
const DEFAULT_CLI = "zig-out/bin/pngine";
const BUILD_COMMAND = "zig build --cache-dir /var/tmp/zigcache-pngine";
const DEFAULT_EXAMPLES = ["simple_triangle", "frame_controls", "boids"];
const DEFAULT_CORPUS_DIR = path.join(ROOT, "examples");
const DEFAULT_EXECUTORS_DIR = path.join(ROOT, "zig-out/executors");
const RUNTIME_DIST_DIR = path.join(ROOT, "npm/pngine/dist");
const GALLERY_REASON = "no gallery measurement exists yet (plan 15)";

/**
 * The committed PNGs that carry more than one payload. The museum inventory in
 * `tests/npm/payloads.test.js` names both (PNGB + SNTU each); they are the
 * multi-payload artifacts this report can measure without inventing a corpus
 * document. Each row keeps the payloads separate — no total folds PNGB and
 * SNTU bytes into one number.
 */
const MULTI_PAYLOAD_ARTIFACTS = Object.freeze([
  "examples/audio-demo/triangle.png",
  "examples/audio-demo/public/sceneR.png",
]);

/** `pngine ls`'s documented header and payload row shapes (02:108). */
const LS_HEADER = /^(.+): ([0-9]+) payload\(s\)$/;
const LS_PAYLOAD = /^  ([A-Z0-9]{4})  v([0-9]+)  flags 0x([0-9a-fA-F]{2})  body ([0-9]+)  stored ([0-9]+)  carrier (\S+)$/;

/**
 * Every command the collector runs, as an argv template plus the builder used
 * to invoke it. The report's `commands` object is generated from the same
 * entries, so "exactly what the collector runs" cannot drift from the prose.
 * `pngine` stands for the binary whose path and digest `environment` records.
 */
const COMMANDS = Object.freeze({
  compile: {
    template: "pngine compile <example> -o <out>",
    argv: (example, out) => ["compile", example, "-o", out],
  },
  compileMinified: {
    template: "pngine compile <example> --minify -o <out>",
    argv: (example, out) => ["compile", example, "--minify", "-o", out],
  },
  render: {
    template: "pngine <example> -o <out>",
    argv: (example, out) => [example, "-o", out],
  },
  renderNoExecutor: {
    template: "pngine <example> -o <out> --no-executor",
    argv: (example, out) => [example, "-o", out, "--no-executor"],
  },
  html: {
    template: "pngine <example> -o <out> --html",
    argv: (example, out) => [example, "-o", out, "--html"],
  },
  play: {
    template: "pngine play <example> -o <out>",
    argv: (example, out) => ["play", example, "-o", out],
  },
  flat: {
    template: "pngine <example> -o <out> --flat",
    argv: (example, out) => [example, "-o", out, "--flat"],
  },
  inspect: {
    template: "pngine inspect <example> --json",
    argv: (example) => ["inspect", example, "--json"],
  },
  inspectFrames: {
    template: "pngine inspect <example> --json --frames 0,1,2",
    argv: (example) => ["inspect", example, "--json", "--frames", "0,1,2"],
  },
  inspectWgsl: {
    template: "pngine inspect <out> --json --extract-wgsl",
    argv: (artifact) => ["inspect", artifact, "--json", "--extract-wgsl"],
  },
  validate: {
    template: "pngine validate <example> --json",
    argv: (example) => ["validate", example, "--json"],
  },
  ls: {
    template: "pngine ls <artifact>",
    argv: (artifact) => ["ls", artifact],
  },
});

/** The report's `commands` object, checked against the contract's key list. */
function commandTemplates() {
  for (const key of COMMAND_KEYS) {
    if (!Object.hasOwn(COMMANDS, key)) {
      throw new Error(
        `collector: the contract lists command ${JSON.stringify(key)} but the collector has no argv for it`,
      );
    }
  }
  for (const key of Object.keys(COMMANDS)) {
    if (!COMMAND_KEYS.includes(key)) {
      throw new Error(
        `collector: command ${JSON.stringify(key)} is not declared in the contract's COMMAND_KEYS`,
      );
    }
  }
  return Object.fromEntries(COMMAND_KEYS.map((key) => [key, COMMANDS[key].template]));
}

/**
 * The committed reports the public docs render from. History accumulates as
 * `pngine-metrics-baseline-YYYYMMDD.json`, and the gate follows the newest by
 * the date embedded in the filename — never a filename frozen into this
 * script. A release cut removes `tests/`, so the absence of a report is a skip
 * (printed) rather than a failure; the marker structure is still checked so a
 * typo cannot read green.
 */
export const METRICS_BASELINE_DIR = path.join("tests", "e2e", "fixtures", "evidence");
const METRICS_BASELINE_NAME = /^pngine-metrics-baseline-(\d{8})\.json$/;
const METRICS_BASELINE_FALLBACK = path.join(METRICS_BASELINE_DIR, "pngine-metrics-baseline.json");

/** The newest dated metrics baseline under `root`, or the absent fallback path. */
export function latestMetricsBaseline(root = ROOT) {
  const dir = path.join(root, METRICS_BASELINE_DIR);
  let names;
  try {
    names = fs.readdirSync(dir);
  } catch {
    return METRICS_BASELINE_FALLBACK;
  }
  const dated = names
    .map((name) => {
      const match = METRICS_BASELINE_NAME.exec(name);
      return match ? { name, date: match[1] } : null;
    })
    .filter((entry) => entry !== null)
    .sort((a, b) => a.date.localeCompare(b.date) || a.name.localeCompare(b.name));
  return dated.length === 0
    ? METRICS_BASELINE_FALLBACK
    : path.join(METRICS_BASELINE_DIR, dated[dated.length - 1].name);
}

/** Backwards-compatible relative fallback; consumers should ask `latestMetricsBaseline`. */
export const DEFAULT_METRICS_REPORT = METRICS_BASELINE_FALLBACK;

const METRICS_OPEN = /^<!-- METRICS:([A-Za-z0-9_-]+) -->$/;
const METRICS_CLOSE = /^<!-- \/METRICS:([A-Za-z0-9_-]+) -->$/;
const METRICS_ANY = /METRICS:/;

/**
 * The prose columns the generated blocks keep. Only size cells come from the
 * report; the row order is the report's (which emits `SIZE_BUDGETS` order).
 * The prose set and the reported profile set must match exactly in both
 * directions: a new bundle without prose would silently lose its import and
 * usage description, and prose for a bundle the report no longer carries would
 * render a table over a profile that was not measured. Executor notes are
 * optional (a new variant still renders).
 */
const RUNTIME_PROSE = Object.freeze({
  "viewer.mjs": {
    label: "Viewer (default)",
    import: "`pngine`",
    usage: "Production playback — worker + WASM inlined, zero external deps",
  },
  "mini.mjs": {
    label: "Mini",
    import: "`pngine/mini`",
    usage: "Tiny main-thread player for flat (pNGf) payloads — no Worker, no WASM",
  },
  "mini-no-audio.mjs": {
    label: "Mini (no audio)",
    import: "`pngine/mini-no-audio`",
    usage: "Mini with the audio path dead-code-eliminated",
  },
  "dev.mjs": {
    label: "Dev",
    import: "`pngine/dev`",
    usage: "Full feature browser runtime (selectors, image init, shared fallback)",
  },
  "core.mjs": {
    label: "Core",
    import: "`pngine/core`",
    usage: "Low-level dispatcher integration",
  },
  "executor.mjs": {
    label: "Executor",
    import: "`pngine/executor`",
    usage: "Payload/executor helper utilities",
  },
});
const ARCHITECTURE_RUNTIME_NOTES = Object.freeze({
  "viewer.mjs": "Worker + WASM inlined; default profile",
  "dev.mjs": "Full feature browser runtime",
  "core.mjs": "Low-level dispatcher",
  "executor.mjs": "Payload/executor helpers",
  "mini.mjs": "pNGf, main thread, no WASM",
  "mini-no-audio.mjs": "Mini with the audio path DCE'd",
});
const ARCHITECTURE_EXECUTOR_NOTES = Object.freeze({
  core: "Smallest variant",
  render: "Render plugins",
  compute: "Compute plugins",
  "render-compute": "Render + compute",
  "render-anim": "Render + animation",
  "render-compute-anim": "Render + compute + animation",
  "render-wasm": "Render + WASM calls",
  full: "All plugins",
});

const groupDigits = (value) => String(value).replace(/\B(?=(\d{3})+(?!\d))/g, ",");

/** A measured byte count as exact bytes, with digit grouping. */
const formatBytes = (value) => `${groupDigits(value)} B`;

/** A measured byte count as binary kilobytes; the docs' transport estimate. */
const formatKiB = (value) => `${(value / 1024).toFixed(1)} KB`;

function metricsRows(report, collection) {
  const rows = report?.[collection];
  if (!Array.isArray(rows) || rows.length === 0) {
    throw new Error(`metrics report has no ${collection} rows — refusing to render a table over nothing`);
  }
  return rows;
}

function metricNumber(row, field) {
  const value = row?.[field];
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
    throw new Error(
      `the report's ${JSON.stringify(row?.profile ?? row?.variant ?? "?")} row has no measured ${field} (got ${JSON.stringify(value)})`,
    );
  }
  return value;
}

function tableRow(cells) {
  return `| ${cells.join(" | ")} |`;
}

/**
 * README.md: Profile / Import / Raw / Size (gzip) / Usage, prose kept verbatim
 * and rows in the report's order. Raw sits beside the gzip transport estimate
 * (measurement rule 3). The prose map is the only hand-kept part; it is
 * required to cover exactly the profiles the report carries, so neither a new
 * bundle nor a removed one can disappear from this table silently.
 */
function renderReadmeRuntimes(report) {
  const rows = metricsRows(report, "runtimes");
  const profiles = new Set(rows.map((row) => row.profile));
  for (const profile of profiles) {
    if (!Object.hasOwn(RUNTIME_PROSE, profile)) {
      throw new Error(
        `the report carries runtime profile ${JSON.stringify(profile)} but the README renderer declares no prose for it`,
      );
    }
  }
  for (const profile of Object.keys(RUNTIME_PROSE)) {
    if (!profiles.has(profile)) {
      throw new Error(
        `the README renderer declares prose for runtime profile ${JSON.stringify(profile)} but the report carries no row for it`,
      );
    }
  }
  const lines = [
    tableRow(["Profile", "Import", "Raw", "Size (gzip)", "Usage"]),
    "|---------|--------|-------------|-------------|-------|",
  ];
  for (const row of rows) {
    const meta = RUNTIME_PROSE[row.profile];
    lines.push(
      tableRow([
        meta.label,
        meta.import,
        formatBytes(metricNumber(row, "rawBytes")),
        formatKiB(metricNumber(row, "gzipBytes")),
        meta.usage,
      ]),
    );
  }
  lines.push(
    "",
    "Gzip is a transport estimate; the raw byte count beside it is the measurement.",
  );
  return lines.join("\n");
}

/**
 * npm/pngine/README.md and docs/publishing.md: File / Raw / Gzip, in the
 * report's profile order.
 */
function renderFileRuntimes(report) {
  const lines = [
    tableRow(["File", "Raw", "Gzip"]),
    "| --- | --- | --- |",
  ];
  for (const row of metricsRows(report, "runtimes")) {
    lines.push(
      tableRow([`\`${row.profile}\``, formatBytes(metricNumber(row, "rawBytes")), formatKiB(metricNumber(row, "gzipBytes"))]),
    );
  }
  return lines.join("\n");
}

/** docs/architecture.md: one executor table, every variant the report measured. */
function renderArchitectureExecutors(report) {
  const lines = [
    tableRow(["Variant", "Raw", "Gzip", "Cap", "Notes"]),
    "| --- | --- | --- | --- | --- |",
  ];
  for (const row of metricsRows(report, "executors")) {
    lines.push(
      tableRow([
        `\`${row.variant}\``,
        formatBytes(metricNumber(row, "rawBytes")),
        formatBytes(metricNumber(row, "gzipBytes")),
        formatBytes(metricNumber(row, "budgetBytes")),
        ARCHITECTURE_EXECUTOR_NOTES[row.variant] ?? "",
      ]),
    );
  }
  return lines.join("\n");
}

/** docs/architecture.md: one runtime table, raw beside the gzip estimate. */
function renderArchitectureRuntimes(report) {
  const lines = [
    tableRow(["Profile", "Raw", "Gzip", "Notes"]),
    "| --- | --- | --- | --- |",
  ];
  for (const row of metricsRows(report, "runtimes")) {
    lines.push(
      tableRow([
        `\`${row.profile}\``,
        formatBytes(metricNumber(row, "rawBytes")),
        formatKiB(metricNumber(row, "gzipBytes")),
        ARCHITECTURE_RUNTIME_NOTES[row.profile] ?? "",
      ]),
    );
  }
  return lines.join("\n");
}

/**
 * The docs and their marked blocks. `optional` means `.mirrorignore` strips
 * the file from a release cut, so its absence is a skip rather than a failure.
 * The marker family is shared; the renderer is per doc because the columns
 * (and the prose around them) are per doc.
 */
export const METRICS_DOCS = Object.freeze([
  {
    file: "README.md",
    optional: false,
    blocks: Object.freeze([{ name: "runtimes", render: renderReadmeRuntimes }]),
  },
  {
    file: "npm/pngine/README.md",
    optional: false,
    blocks: Object.freeze([{ name: "runtimes", render: renderFileRuntimes }]),
  },
  {
    file: "docs/publishing.md",
    optional: true,
    blocks: Object.freeze([{ name: "runtimes", render: renderFileRuntimes }]),
  },
  {
    file: "docs/architecture.md",
    optional: true,
    blocks: Object.freeze([
      { name: "executors", render: renderArchitectureExecutors },
      { name: "runtimes", render: renderArchitectureRuntimes },
    ]),
  },
]);

const KNOWN_BLOCKS = new Set(
  METRICS_DOCS.flatMap((doc) => doc.blocks.map((block) => block.name)),
);

/**
 * Locate every METRICS block in one doc and reject anything the table above
 * does not declare. Returns Map<name, { start, end, lines }> with line indexes
 * into `text.split("\n")`.
 */
function parseMetricsBlocks(file, text, doc) {
  const lines = text.split("\n");
  const blocks = new Map();
  let open = null;
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    const openMatch = METRICS_OPEN.exec(line);
    const closeMatch = METRICS_CLOSE.exec(line);
    if (openMatch) {
      const name = openMatch[1];
      if (open) {
        throw new Error(`${file}:${index + 1}: METRICS:${name} opens inside METRICS:${open.name}`);
      }
      if (!KNOWN_BLOCKS.has(name)) {
        throw new Error(
          `${file}:${index + 1}: unknown METRICS:${name} block — the metrics gate declares no renderer for it`,
        );
      }
      if (!doc.blocks.some((block) => block.name === name)) {
        throw new Error(`${file}:${index + 1}: METRICS:${name} is not declared for this file`);
      }
      if (blocks.has(name)) {
        throw new Error(`${file}:${index + 1}: duplicate METRICS:${name} block`);
      }
      open = { name, start: index, lines: [] };
      continue;
    }
    if (closeMatch) {
      const name = closeMatch[1];
      if (!open) {
        throw new Error(`${file}:${index + 1}: METRICS:${name} closes without an opening marker`);
      }
      if (open.name !== name) {
        throw new Error(
          `${file}:${index + 1}: METRICS:${name} closes METRICS:${open.name} — markers must pair by name`,
        );
      }
      blocks.set(name, { start: open.start, end: index, lines: open.lines });
      open = null;
      continue;
    }
    if (METRICS_ANY.test(line)) {
      throw new Error(`${file}:${index + 1}: malformed METRICS marker ${JSON.stringify(line)}`);
    }
    if (open) open.lines.push(line);
  }
  if (open) throw new Error(`${file}: METRICS:${open.name} has no closing marker`);
  for (const block of doc.blocks) {
    if (!blocks.has(block.name)) {
      throw new Error(`${file}: declared METRICS:${block.name} block is missing`);
    }
  }
  return blocks;
}

/** A short label for the row a stale line belongs to. */
function rowLabel(line, index) {
  if (typeof line === "string" && line.startsWith("|")) {
    const cell = line.split("|")[1]?.trim();
    if (cell) return `row ${JSON.stringify(cell.replaceAll("`", ""))}`;
  }
  return `line ${index + 1}`;
}

/** First differing line, with the row label the failure names. */
function firstDifference(actual, expected) {
  const length = Math.max(actual.length, expected.length);
  for (let index = 0; index < length; index += 1) {
    if (actual[index] === expected[index]) continue;
    return {
      index,
      row: rowLabel(expected[index] ?? actual[index], index),
      expected: expected[index] ?? "(no line)",
      actual: actual[index] ?? "(no line)",
    };
  }
  return null;
}

/** How a parsed but non-object report value is named in a finding. */
function describeJsonValue(value) {
  if (value === null) return "null";
  if (Array.isArray(value)) return "an array";
  return `a ${typeof value}`;
}

/**
 * Render every declared block and compare it byte-for-byte with the doc.
 * Structural marker mistakes fail even when the report is absent; only the
 * size comparison is skipped in a release cut, and the reason is returned in
 * `notes` so the caller can print it.
 *
 * Only an absent file may skip. A report that exists but cannot be read,
 * parsed or used as an object is a finding: treating present-but-invalid
 * content like "no report" would let the gate read green over nothing.
 *
 * @returns {{ findings: string[], notes: string[], checked: number }}
 */
export function checkMetricsDocs({ root = ROOT, reportPath = null } = {}) {
  const resolvedReportPath = reportPath ?? path.join(root, latestMetricsBaseline(root));
  const findings = [];
  const notes = [];
  let report = null;
  try {
    const parsed = JSON.parse(fs.readFileSync(resolvedReportPath, "utf8"));
    if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
      findings.push(
        `${displayPath(resolvedReportPath)}: the metrics report is not a JSON object (found ${describeJsonValue(parsed)})`,
      );
    } else {
      report = parsed;
    }
  } catch (error) {
    if (error.code === "ENOENT") {
      notes.push(
        `metrics report ${displayPath(resolvedReportPath)} is absent — skipping the size comparison (the release cut strips tests/); marker structure is still checked.`,
      );
    } else if (error instanceof SyntaxError) {
      findings.push(`${displayPath(resolvedReportPath)}: cannot parse the metrics report — ${error.message}`);
    } else {
      findings.push(`${displayPath(resolvedReportPath)}: cannot read the metrics report — ${error.message}`);
    }
  }

  let checked = 0;
  for (const doc of METRICS_DOCS) {
    const file = path.join(root, doc.file);
    if (!exists(file)) {
      if (doc.optional) {
        notes.push(`${doc.file} absent — skipping (stripped by .mirrorignore in a release clone).`);
        continue;
      }
      findings.push(`${doc.file}: missing, but the metrics gate declares it`);
      continue;
    }
    let blocks;
    try {
      blocks = parseMetricsBlocks(doc.file, fs.readFileSync(file, "utf8"), doc);
    } catch (error) {
      findings.push(error.message);
      continue;
    }
    if (report === null) continue;
    for (const block of doc.blocks) {
      let expected;
      try {
        expected = block.render(report).split("\n");
      } catch (error) {
        findings.push(`${doc.file}: METRICS:${block.name}: ${error.message}`);
        continue;
      }
      const difference = firstDifference(blocks.get(block.name).lines, expected);
      checked += 1;
      if (difference) {
        findings.push(
          `${doc.file}: METRICS:${block.name} is stale at ${difference.row}: expected ${JSON.stringify(difference.expected)}, found ${JSON.stringify(difference.actual)}`,
        );
      }
    }
  }
  return { findings, notes, checked };
}

/**
 * Rewrite every declared block in place. Throws (rather than skipping) on a
 * marker the table does not declare, so a typo cannot be silently ignored.
 *
 * @returns {{ file: string, block: string, changed: boolean }[]}
 */
export function writeMetricsDocs({ root = ROOT, report } = {}) {
  if (report === null || typeof report !== "object" || Array.isArray(report)) {
    throw new Error("metrics docs: a report object is required");
  }
  const rewrites = [];
  for (const doc of METRICS_DOCS) {
    const file = path.join(root, doc.file);
    if (!exists(file)) {
      if (doc.optional) continue;
      throw new Error(`${doc.file}: missing, but the metrics renderer declares it`);
    }
    const text = fs.readFileSync(file, "utf8");
    const blocks = parseMetricsBlocks(doc.file, text, doc);
    const rendered = doc.blocks.map((block) => {
      const content = block.render(report).split("\n");
      const actual = blocks.get(block.name).lines;
      return {
        name: block.name,
        content,
        changed: firstDifference(actual, content) !== null,
      };
    });
    const lines = text.split("\n");
    const replacements = [...rendered]
      .map((block) => ({ ...block, ...blocks.get(block.name) }))
      .sort((a, b) => b.start - a.start);
    for (const replacement of replacements) {
      lines.splice(replacement.start + 1, replacement.end - replacement.start - 1, ...replacement.content);
    }
    const next = lines.join("\n");
    if (next !== text) fs.writeFileSync(file, next);
    rewrites.push(...rendered.map(({ name, changed }) => ({ file: doc.file, block: name, changed })));
  }
  return rewrites;
}

const DATA_UNAVAILABLE =
  "inspect --json reports the data blob count, not its bytes; texture formats are not part of the artifact row";
const WGSL_UNAVAILABLE =
  "inspect --json --extract-wgsl did not report a source_length for every WGSL shader";
const PEAK_UNAVAILABLE = "no allocator instrumentation exists";
const BYTES_WRITTEN_UNAVAILABLE = "inspect --json reports command names, not operand sizes";

/**
 * A named byte field that measures a different surface than this row. The flat
 * row has its own wording: its pNGf command buffer is a real measured size, but
 * it is not a PNGB artifact, and folding one into the other would be the
 * substitution the plan forbids.
 */
function surfaceFieldUnavailable(mode, field) {
  if (mode === "flat" && field === "pngbBytes") {
    return "a pNGf command buffer is not PNGB; the flat row's size is in bytes";
  }
  const surface = field === "pngbBytes" ? "PNGB" : field === "pngBytes" ? "a PNG" : "HTML";
  return `the ${mode} row's artifact is not ${surface}; its size is in bytes`;
}

/** `inspect` cannot read HTML/player/flat artifacts, so these fields are unmeasured. */
const unreadableExecutor = (mode) =>
  `inspect cannot read a ${mode} artifact, so the executor bytes it carries cannot be measured separately`;
const unreadableWgsl = (mode) =>
  `inspect cannot read a ${mode} artifact; wgslBytes is measured on the pngb and png rows`;
const unreadableData = (mode) =>
  `inspect cannot read a ${mode} artifact; dataBytes is measured on the pngb and png rows`;

const USAGE = `usage: ${PROGRAM} --write --out <path> [--examples a,b,c | --corpus]
       ${PROGRAM} --check --out <path> [--examples a,b,c | --corpus]
       ${PROGRAM} --docs --write --report <path>

  --write             collect and write the report
  --check             collect and compare against the report at --out
  --out <path>        report path; \`-\` writes to stdout (--write only)
  --examples a,b,c    examples to measure, by name under examples/ or path
  --corpus            measure every valid examples/**/*.sjon (no examples/invalid)
  --cli <path>        pngine binary (default: ${DEFAULT_CLI}; PNGINE_BIN also works)
  --executors-dir <path>  executor wasm directory (default: zig-out/executors)
  --corpus-dir <path>     corpus root (default: examples)
  --docs              rewrite the marked size-table blocks in the public docs
  --report <path>     report to render the docs from (--docs only)`;

class UsageError extends Error {
  constructor(message) {
    super(message);
    this.exitCode = 2;
  }
}

/** Parse argv. A bare invocation is a usage error, so it can never write. */
function parseArgs(argv) {
  const options = {
    mode: null,
    out: null,
    examples: null,
    corpus: false,
    cli: null,
    executorsDir: null,
    corpusDir: null,
    docs: false,
    report: null,
    help: false,
  };
  const value = (index, flag) => {
    if (index + 1 >= argv.length) throw new UsageError(`${flag} needs a value`);
    return argv[index + 1];
  };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    switch (arg) {
      case "--write":
      case "--check":
        if (options.mode && options.mode !== arg.slice(2)) {
          throw new UsageError("--write and --check are mutually exclusive");
        }
        options.mode = arg.slice(2);
        break;
      case "--out":
        options.out = value(index, arg);
        index += 1;
        break;
      case "--examples":
        options.examples = value(index, arg);
        index += 1;
        break;
      case "--corpus":
        options.corpus = true;
        break;
      case "--cli":
        options.cli = value(index, arg);
        index += 1;
        break;
      case "--executors-dir":
        options.executorsDir = value(index, arg);
        index += 1;
        break;
      case "--corpus-dir":
        options.corpusDir = value(index, arg);
        index += 1;
        break;
      case "--docs":
        options.docs = true;
        break;
      case "--report":
        options.report = value(index, arg);
        index += 1;
        break;
      case "--help":
      case "-h":
        options.help = true;
        break;
      default:
        throw new UsageError(`unknown argument ${JSON.stringify(arg)}`);
    }
  }
  if (options.help) return options;
  if (options.docs) {
    if (options.mode !== "write") throw new UsageError("--docs requires --write");
    if (!options.report) throw new UsageError("--docs requires --report <path>");
    if (options.out) throw new UsageError("--docs does not take --out");
    if (options.examples || options.corpus) {
      throw new UsageError("--docs renders the committed report and cannot collect examples");
    }
    return options;
  }
  if (options.report) throw new UsageError("--report is only valid with --docs");
  if (!options.mode) throw new UsageError("one of --write or --check is required");
  if (!options.out) throw new UsageError("--out <path> is required");
  if (options.mode === "check" && options.out === "-") {
    throw new UsageError("--check cannot read the report from stdout");
  }
  if (options.corpus && options.examples) {
    throw new UsageError("--corpus and --examples are mutually exclusive");
  }
  if (options.corpus === false && options.examples === null) {
    options.examples = DEFAULT_EXAMPLES.join(",");
  }
  return options;
}

const exists = (file) => {
  try {
    return fs.existsSync(file);
  } catch {
    return false;
  }
};

/** Repo-relative when under the root, absolute otherwise. */
function displayPath(file) {
  const relative = path.relative(ROOT, file);
  return relative.startsWith("..") ? file : relative;
}

function readText(file, label) {
  try {
    return fs.readFileSync(file, "utf8");
  } catch {
    throw new Error(`${label} is missing at ${displayPath(file)}`);
  }
}

/**
 * A `.version = "x"` field from a sibling package's build.zig.zon. The
 * documented layout is one directory up; this worktree nests the checkout one
 * more level, so both are tried before declaring the sibling missing.
 */
function siblingVersion(label, packageName) {
  const candidates = [
    path.resolve(ROOT, `../${packageName}/build.zig.zon`),
    path.resolve(ROOT, `../../${packageName}/build.zig.zon`),
  ];
  const file = candidates.find(exists);
  if (!file) {
    return `unavailable: ${label}'s build.zig.zon is missing beside the checkout`;
  }
  const match = /\.version\s*=\s*"([^"]+)"/.exec(readFileSync(file, "utf8"));
  return match
    ? match[1]
    : `unavailable: ${label}'s .version field is missing from ${packageName}/build.zig.zon`;
}

function sha256File(file) {
  return `sha256:${createHash("sha256").update(fs.readFileSync(file)).digest("hex")}`;
}

function toolchain() {
  let zig;
  try {
    zig = execFileSync("zig", ["version"], { encoding: "utf8" }).trim();
  } catch {
    zig = "unavailable: zig is not on PATH";
  }
  return {
    zig,
    sjon: siblingVersion("SJON", "SJON"),
    wgslender: siblingVersion("wgslender", "wgslender"),
    webgpuEnums: exists(path.join(ROOT, "schema/webgpu-enums.json"))
      ? sha256File(path.join(ROOT, "schema/webgpu-enums.json"))
      : "unavailable: schema/webgpu-enums.json is missing",
    node: process.version,
  };
}

function commit() {
  return execFileSync("git", ["rev-parse", "HEAD"], {
    cwd: ROOT,
    encoding: "utf8",
  }).trim();
}

/**
 * The optimize mode this repository's `zig build` produces by default. Read
 * from build.zig's `standardOptimizeOption` call, not guessed: Zig's default
 * with no `preferred_optimize_mode` is Debug, and a future preferred mode is
 * recorded here rather than silently mislabelling the binary.
 */
function buildMode() {
  const text = readText(path.join(ROOT, "build.zig"), "build.zig");
  const call = /standardOptimizeOption\s*\(([\s\S]*?)\)\s*;/.exec(text);
  if (!call) {
    throw new Error(
      "build.zig: no standardOptimizeOption(...) call found — the build mode cannot be stated",
    );
  }
  const preferred = /\.preferred_optimize_mode\s*=\s*\.([A-Za-z]+)/.exec(call[1]);
  return preferred ? preferred[1] : "Debug";
}

/**
 * The zig cache the documented build uses. BUILD_COMMAND is the one build
 * command this repository states for the collector's binary (the NFS worktree
 * cannot use the default cache); provenance records its `--cache-dir`.
 */
function buildCacheDir() {
  const match = /--cache-dir\s+(\S+)/.exec(BUILD_COMMAND);
  if (!match) {
    throw new Error(`the documented build command carries no --cache-dir: ${BUILD_COMMAND}`);
  }
  return match[1];
}

/** Per-measurement environment provenance, excluded from `--check`. */
function environment(cli, zig) {
  const env = {
    os: os.platform(),
    arch: os.arch(),
    node: process.version,
    zig,
    cli,
    cliSha256: sha256File(cli),
    buildMode: buildMode(),
    cacheDir: buildCacheDir(),
    // The run reads the prebuilt executor artifacts once and reuses them for
    // every example; it never builds an executor per measurement.
    executorsReused: true,
  };
  for (const field of ENVIRONMENT_FIELDS) {
    if (!Object.hasOwn(env, field)) {
      throw new Error(`collector: the contract lists environment field ${JSON.stringify(field)} but no producer fills it`);
    }
  }
  for (const field of Object.keys(env)) {
    if (!ENVIRONMENT_FIELDS.includes(field)) {
      throw new Error(`collector: environment field ${JSON.stringify(field)} is not declared in ENVIRONMENT_FIELDS`);
    }
  }
  return env;
}

function executorRows(executorsDir) {
  const variants = loadExecutorVariants(readText(path.join(ROOT, "build.zig"), "build.zig"));
  const rows = [];
  for (const [variant, budgetBytes] of variants) {
    const file = path.join(executorsDir, `pngine-${variant}.wasm`);
    if (!exists(file)) {
      const reason = `pngine-${variant}.wasm is absent from the executors directory; run zig build`;
      rows.push({
        variant,
        rawBytes: { unavailable: reason },
        gzipBytes: { unavailable: reason },
        budgetBytes,
      });
      continue;
    }
    const bytes = fs.readFileSync(file);
    rows.push({
      variant,
      rawBytes: bytes.length,
      gzipBytes: gzipSync(bytes).length,
      budgetBytes,
    });
  }
  return { rows, variants };
}

function runtimeRows() {
  const budgets = loadRuntimeBudgets(
    readText(path.join(ROOT, "npm/pngine/scripts/bundle.cjs"), "npm/pngine/scripts/bundle.cjs"),
  );
  const rows = [];
  for (const [profile, budgetBytes] of budgets) {
    const file = path.join(RUNTIME_DIST_DIR, profile);
    if (!exists(file)) {
      const reason = `runtime bundle ${profile} is missing — run node npm/pngine/scripts/bundle.cjs`;
      rows.push({
        profile,
        rawBytes: { unavailable: reason },
        gzipBytes: { unavailable: reason },
        budgetBytes,
      });
      continue;
    }
    const bytes = fs.readFileSync(file);
    rows.push({
      profile,
      rawBytes: bytes.length,
      gzipBytes: gzipSync(bytes).length,
      budgetBytes,
    });
  }
  return { rows, budgets };
}

function galleries() {
  return [
    {
      payloads: { unavailable: GALLERY_REASON },
      embeddedExecutorBytes: { unavailable: GALLERY_REASON },
      sharedExecutorBytes: { unavailable: GALLERY_REASON },
      workers: { unavailable: GALLERY_REASON },
      devices: { unavailable: GALLERY_REASON },
      lazyLoadedBytes: { unavailable: GALLERY_REASON },
    },
  ];
}

/** A `pngine ls` decimal token, with overflow refused rather than rounded. */
function lsInteger(artifact, label, digits) {
  const value = Number(digits);
  if (!Number.isSafeInteger(value)) {
    throw new Error(`${artifact}: pngine ls ${label} ${JSON.stringify(digits)} is not a safe integer`);
  }
  return value;
}

/**
 * Parse `pngine ls <artifact>`'s stderr. The documented shape is:
 *
 *   <artifact>: N payload(s)
 *     <KIND>  v<version>  flags 0x<hh>  body <body bytes>  stored <stored bytes>  carrier <name>
 *
 * Every line must match: a format change throws instead of silently dropping a
 * payload. The header count must equal the printed rows, and a collected
 * container may not parse to zero payloads.
 *
 * @returns {{kind: string, bytes: number}[]} one entry per payload, `bytes` =
 *   the STORED bytes (the carrier's chunk data), not the decoded body
 */
function parseLsReply(artifact, stderr) {
  const lines = String(stderr ?? "").split(/\r?\n/);
  if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
  if (lines.length === 0) {
    throw new Error(`${artifact}: pngine ls printed no payload inventory`);
  }
  const header = LS_HEADER.exec(lines[0]);
  if (!header) {
    throw new Error(
      `${artifact}: pngine ls header does not match the documented shape: ${JSON.stringify(lines[0])}`,
    );
  }
  if (header[1] !== artifact) {
    throw new Error(
      `${artifact}: pngine ls header names ${JSON.stringify(header[1])} instead of ${JSON.stringify(artifact)}`,
    );
  }
  const announced = lsInteger(artifact, "payload count", header[2]);
  const rows = lines.slice(1);
  if (rows.length !== announced) {
    throw new Error(
      `${artifact}: pngine ls announced ${announced} payload(s) but printed ${rows.length} row(s)`,
    );
  }
  if (announced === 0) {
    throw new Error(`${artifact}: pngine ls reports no payloads — a container row cannot be empty`);
  }
  const payloads = [];
  for (const line of rows) {
    const match = LS_PAYLOAD.exec(line);
    if (!match) {
      throw new Error(
        `${artifact}: pngine ls payload row does not match the documented shape: ${JSON.stringify(line)}`,
      );
    }
    lsInteger(artifact, "payload body", match[4]);
    payloads.push({
      kind: match[1],
      bytes: lsInteger(artifact, "payload stored bytes", match[5]),
    });
  }
  return payloads;
}

/** Run `pngine ls` on one committed artifact and parse its inventory. */
function runLs(cli, artifact) {
  const result = spawnSync(cli, COMMANDS.ls.argv(artifact), {
    cwd: ROOT,
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
  });
  if (result.error) {
    throw new Error(`${artifact}: pngine ls failed — ${result.error.message}`);
  }
  if (result.status !== 0) {
    const tail = String(result.stderr ?? "")
      .trim()
      .split("\n")
      .filter(Boolean)
      .slice(-8)
      .join("\n");
    throw new Error(
      `${artifact}: pngine ls failed (exit ${result.status ?? "unknown"})${tail ? ` — stderr tail:\n${tail}` : ""}`,
    );
  }
  return parseLsReply(artifact, result.stderr ?? "");
}

/**
 * The optional top-level `containers` rows for the committed multi-payload
 * PNGs. `overheadBytes` is defined as the container file's own size minus the
 * sum of every payload's STORED bytes, so `containerBytes` is always exactly
 * `payloads.bytes` total plus the framing/PNG chunks `overheadBytes`.
 */
function containerRows(cli) {
  const rows = [];
  for (const artifact of MULTI_PAYLOAD_ARTIFACTS) {
    const file = path.join(ROOT, artifact);
    if (!exists(file)) {
      throw new Error(
        `${artifact}: committed multi-payload artifact is missing — the container row cannot be measured`,
      );
    }
    const payloads = runLs(cli, artifact);
    const containerBytes = fs.statSync(file).size;
    const stored = payloads.reduce((sum, payload) => sum + payload.bytes, 0);
    const overheadBytes = containerBytes - stored;
    if (overheadBytes < 0) {
      throw new Error(
        `${artifact}: pngine ls's stored payload bytes (${stored}) exceed the container's ${containerBytes} bytes`,
      );
    }
    rows.push({ artifact, containerBytes, payloads, overheadBytes });
  }
  return rows;
}

/** Resolve one `--examples` entry to an absolute `.sjon` path. */
function resolveExample(entry) {
  const candidates = [
    path.join(ROOT, "examples", `${entry}.sjon`),
    path.join(ROOT, "examples", entry),
    path.join(ROOT, entry),
    path.resolve(entry),
  ];
  for (const candidate of candidates) {
    if (exists(candidate) && fs.statSync(candidate).isFile()) return candidate;
  }
  throw new Error(
    `example ${JSON.stringify(entry)} not found — looked for examples/${entry}.sjon and ${entry}`,
  );
}

/** Walk the corpus root, excluding `examples/invalid/**`, in sorted order. */
function enumerateCorpus(corpusDir) {
  const files = [];
  const walk = (dir) => {
    for (const name of fs.readdirSync(dir).sort()) {
      const file = path.join(dir, name);
      const stat = fs.statSync(file);
      if (stat.isDirectory()) {
        walk(file);
      } else if (name.endsWith(".sjon")) {
        const relative = path.relative(corpusDir, file);
        if (relative.split(path.sep)[0] === "invalid") continue;
        files.push(file);
      }
    }
  };
  if (!exists(corpusDir)) {
    throw new Error(`--corpus root ${displayPath(corpusDir)} does not exist`);
  }
  walk(corpusDir);
  return files.sort();
}

/** The examples this run measures, as absolute paths. Fails on an empty set. */
function resolveExamples(options) {
  if (options.corpus) {
    const corpusDir = options.corpusDir ? path.resolve(options.corpusDir) : DEFAULT_CORPUS_DIR;
    const files = enumerateCorpus(corpusDir);
    if (files.length === 0) {
      throw new Error(
        `--corpus found no valid examples under ${displayPath(corpusDir)} — refusing to gate over nothing`,
      );
    }
    return files;
  }
  const entries = options.examples
    .split(",")
    .map((entry) => entry.trim())
    .filter(Boolean);
  if (entries.length === 0) {
    throw new Error("--examples named no examples — refusing to gate over nothing");
  }
  return entries.map(resolveExample);
}

function cliFailure(error, example, what) {
  const stderr = typeof error.stderr === "string" ? error.stderr : "";
  const tail = stderr
    .trim()
    .split("\n")
    .filter(Boolean)
    .slice(-8)
    .join("\n");
  return new Error(
    `${example}: ${what} failed (exit ${error.status ?? "unknown"})${tail ? ` — stderr tail:\n${tail}` : ""}`,
  );
}

function runCli(cli, args, example, what) {
  try {
    return execFileSync(cli, args, {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch (error) {
    throw cliFailure(error, example, what);
  }
}

/**
 * The two exit-4 refusal forms the exporters document (`src/cli/render.zig`):
 * a line naming the surface with its reason, immediately followed by the
 * remedy line. Exit 4 is also the channel for internal generation failures
 * (`failed to generate HTML`, `failed to flatten bytecode`, `failed to pack
 * payloads`), so a bare exit code is never evidence of a target refusal.
 */
const REFUSAL_FORMS = Object.freeze([
  {
    line: "Error: cannot export a single-file (--html) player — ",
    remedy: /^\s+Re-export (?:without --html:|with an embedded executor\b)/,
  },
  {
    line: "Error: cannot export a flat (--flat) pNGf — ",
    remedy: /^\s+Re-export (?:without --flat:|with an embedded executor\b)/,
  },
]);

/**
 * The documented refusal reason in an exit-4 stderr, or null when the stderr
 * carries neither refusal form with its remedy. Warnings printed before the
 * refusal are skipped: the row must carry the refusal line, not whichever
 * line the exporter happened to print first.
 */
function refusalReason(stderr) {
  const lines = String(stderr ?? "").split(/\r?\n/);
  for (let index = 0; index < lines.length; index += 1) {
    for (const form of REFUSAL_FORMS) {
      if (!lines[index].startsWith(form.line)) continue;
      const reason = lines[index].slice("Error: ".length).trim();
      if (reason === "") continue;
      const remedy = lines.slice(index + 1).find((line) => line.trim() !== "");
      if (remedy && form.remedy.test(remedy)) return reason;
    }
  }
  return null;
}

/**
 * Run an artifact-writing command whose surface may legitimately not apply to
 * a document. The HTML codegen and the flat/mini exporter both record one
 * MockGPU run, so a guarded frame or a command the minimal runtime cannot play
 * is refused with exit 4 and one of `REFUSAL_FORMS`; that refusal is the
 * surface's own `unavailable` reason, never a missing row and never a zero.
 *
 * Exit 4 with any other stderr — an internal `failed to generate HTML` /
 * `failed to flatten bytecode` / `failed to pack payloads`, or no reason at
 * all — is a hard failure naming the example, the exit code and the stderr
 * tail, exactly like every other non-zero exit.
 *
 * @returns {string | null} the refusal reason, or null when the artifact was written
 */
function runArtifact(cli, args, example, what) {
  try {
    execFileSync(cli, args, {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
    });
    return null;
  } catch (error) {
    if (error.status === 4) {
      const reason = refusalReason(error.stderr);
      if (reason !== null) return reason;
    }
    throw cliFailure(error, example, what);
  }
}

/**
 * Run a `--json` command. A non-zero exit is not itself a failure: `inspect`
 * exits 1 when it records a document error but still emits complete command
 * summaries, and those are real structural measurements. What is a failure is
 * a stdout that does not parse — the malformed-reply path — or a phase that
 * never ran (`E010`/`E011`), which the callers reject after parsing because
 * its empty command list would otherwise land as a measured zero.
 */
function runJson(cli, args, example, what) {
  let stdout = "";
  let exitStatus = 0;
  try {
    stdout = execFileSync(cli, args, {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch (error) {
    if (typeof error.stdout !== "string") {
      throw cliFailure(error, example, what);
    }
    stdout = error.stdout;
    exitStatus = error.status ?? "signal";
  }
  try {
    return JSON.parse(stdout);
  } catch {
    const firstLine = stdout.trim().split("\n")[0].slice(0, 160);
    throw new Error(
      `${example}: ${what} returned JSON that failed to parse (exit ${exitStatus}) — ${firstLine || "(empty stdout)"}`,
    );
  }
}

function measured(commandMs) {
  return Math.round(commandMs * 1000) / 1000;
}

function compileOnce(cli, exampleFile, outFile, example) {
  const start = process.hrtime.bigint();
  runCli(cli, COMMANDS.compile.argv(exampleFile, outFile), example, "compile");
  return measured(Number(process.hrtime.bigint() - start) / 1e6);
}

function artifactRow(example, mode, minified, fields) {
  return {
    example,
    mode,
    minified,
    // Additive: the artifact file's own size, in bytes. For a refused surface
    // there is no file to measure, so `bytes` is unavailable with that
    // surface's reason rather than a missing key or a fabricated zero.
    bytes: fields.bytes,
    pngbBytes: fields.pngbBytes,
    pngBytes: fields.pngBytes,
    htmlBytes: fields.htmlBytes,
    executorBytes: fields.executorBytes,
    dataBytes: fields.dataBytes ?? { unavailable: DATA_UNAVAILABLE },
    wgslBytes: fields.wgslBytes,
  };
}

/** One unavailable artifact row: every measured field carries the refusal reason. */
function refusedArtifactRow(example, mode, minified, reason) {
  const unavailable = () => ({ unavailable: reason });
  return artifactRow(example, mode, minified, {
    bytes: unavailable(),
    pngbBytes: unavailable(),
    pngBytes: unavailable(),
    htmlBytes: unavailable(),
    executorBytes: unavailable(),
    dataBytes: unavailable(),
    wgslBytes: unavailable(),
  });
}

/**
 * Sum `wgsl_shaders[].source_length` from an `--extract-wgsl` reply. The
 * section is omitted when the CLI reports no WGSL at all, which is a real
 * zero; a module that carries WGSL entries but no lengths is unmeasured
 * (`{unavailable}`), never zero.
 */
function wgslSize(info, example) {
  const entries = info?.module?.wgsl_entries_count;
  const shaders = info?.wgsl_shaders;
  if (!Array.isArray(shaders) || shaders.length === 0) {
    if (entries === 0) return 0;
    return { unavailable: WGSL_UNAVAILABLE };
  }
  if (typeof entries !== "number" || entries !== shaders.length) {
    return { unavailable: WGSL_UNAVAILABLE };
  }
  let total = 0;
  for (const shader of shaders) {
    const length = shader?.source_length;
    if (typeof length !== "number" || !Number.isInteger(length) || length < 0) {
      return { unavailable: WGSL_UNAVAILABLE };
    }
    total += length;
  }
  return total;
}

function executorSize(info, example) {
  const size = info?.module?.executor_size;
  if (typeof size !== "number" || !Number.isInteger(size) || size < 0) {
    throw new Error(`${example}: inspect --json did not report a non-negative module.executor_size`);
  }
  return size;
}

/**
 * The executor bytes an artifact carries, with the artifact's stated shape
 * enforced: the default render embeds one, `--no-executor` must not. A missing
 * `has_executor` flag is a malformed reply, not a zero.
 */
function artifactExecutorSize(info, example, what, expectation) {
  const has = info?.module?.has_executor;
  if (typeof has !== "boolean") {
    throw new Error(`${example}: ${what} did not report module.has_executor as a boolean`);
  }
  const size = executorSize(info, example);
  if (expectation === "embedded" && has !== true) {
    throw new Error(`${example}: ${what} did not embed an executor (module.has_executor is false)`);
  }
  if (expectation === "absent" && (has !== false || size !== 0)) {
    throw new Error(
      `${example}: ${what} was expected to carry no executor, but inspect reports has_executor=${has} and executor_size=${size}`,
    );
  }
  return size;
}

function summaryCount(info, section, field, example) {
  const value = info?.[section]?.summary?.[field];
  if (typeof value !== "number" || !Number.isInteger(value) || value < 0) {
    throw new Error(`${example}: inspect --json did not report an integer ${section}.summary.${field}`);
  }
  return value;
}

/**
 * A phase that never executed (`E010` init, `E011` frame) still prints an
 * empty command list with `total_commands: 0`, which would otherwise land as a
 * measured zero. Validator errors with complete summaries (`E006`, status
 * `err`) are real measurements and stay.
 */
function assertInspectMeasured(info, example, what) {
  const errors = Array.isArray(info?.errors) ? info.errors : [];
  for (const issue of errors) {
    if (issue?.code === "E010" || issue?.code === "E011") {
      throw new Error(
        `${example}: ${what} reported ${issue.code}${typeof issue.message === "string" ? ` (${issue.message})` : ""} — that phase did not collect commands; refusing to record a measured zero`,
      );
    }
  }
  if (!["ok", "warning", "err"].includes(info?.status)) {
    throw new Error(
      `${example}: ${what} reported status ${JSON.stringify(info?.status ?? null)} — expected \"ok\", \"warning\" or \"err\" from inspect`,
    );
  }
}

/** A phase's command names, cross-checked against its reported total. */
function phaseCommandNames(info, section, example) {
  const commands = info?.[section]?.commands;
  if (!Array.isArray(commands)) {
    throw new Error(`${example}: inspect --json did not report ${section}.commands as an array`);
  }
  const names = [];
  for (const command of commands) {
    if (typeof command?.cmd !== "string" || command.cmd === "") {
      throw new Error(`${example}: inspect --json ${section}.commands carries an entry without a command name`);
    }
    names.push(command.cmd);
  }
  const total = summaryCount(info, section, "total_commands", example);
  if (total !== names.length) {
    throw new Error(
      `${example}: inspect --json ${section}.summary.total_commands is ${total} but ${section}.commands has ${names.length} — refusing a partial parse`,
    );
  }
  return names;
}

const DRAW_COMMANDS = new Set(["draw", "draw_indexed", "draw_indirect", "draw_indexed_indirect"]);
const isDrawCommand = (name) => DRAW_COMMANDS.has(name);
// The CLI's per-frame counters use exactly these two classifications
// (`src/cli/inspect/executor.zig` `countDrawCalls`/`countDispatchCalls`).
const isDirectDrawCommand = (name) => name === "draw" || name === "draw_indexed";
const isDirectDispatchCommand = (name) => name === "dispatch";
const isDispatchCommand = (name) => name.startsWith("dispatch");
const isPassCommand = (name) => name.startsWith("begin_") && name.includes("pass");
const isWriteCommand = (name) => name.startsWith("write_") || name.startsWith("copy_");

/** One frame's command-name list, validated as printed by `inspect --json`. */
function frameCommandNames(frame, index) {
  const commands = frame?.commands;
  if (!Array.isArray(commands)) {
    throw new Error(
      `frames[${index}].commands is ${JSON.stringify(commands)} (not an array of command names); the recurring frame cannot be derived`,
    );
  }
  const names = [];
  for (const command of commands) {
    if (typeof command !== "string" || command === "") {
      throw new Error(
        `frames[${index}].commands carries an entry that is not a command name (${JSON.stringify(command)}); the recurring frame cannot be derived`,
      );
    }
    names.push(command);
  }
  return names;
}

/**
 * The recurring frame's counts and input time, read from frame 1's own command
 * names. Frame 0 is the first `frame()` call, so it also carries the document's
 * one-shot `:init` work; it is never a slice source. Frame 1 is the first
 * recurring frame, and frame 2 must repeat its exact command sequence before
 * the shape counts as steady.
 *
 * Comparing the names is what distinguishes a genuine steady frame from a body
 * that changed shape after t=0. A count-only rule cannot see a write, pass or
 * indirect command substituted for another of the same count. The CLI's
 * `draw_count`/`dispatch_count` count only the direct commands
 * (`draw`/`draw_indexed`, `dispatch`), not the indirect variants this
 * collector's `draws`/`dispatches` include, so that cross-check compares the
 * direct subset of frame 1's own list. Every disagreement throws a specific
 * reason; the caller records the five count fields as unavailable, never a
 * guess and never a whole-run abort.
 */
function recurringFrame(frameInfo) {
  const frames = frameInfo?.frames;
  if (!Array.isArray(frames)) {
    throw new Error(
      "inspect --json --frames 0,1,2 did not report a frames array; exactly three frames (0, 1 and 2) are required; the recurring frame cannot be derived",
    );
  }
  if (frames.length !== 3) {
    throw new Error(
      `inspect --json --frames 0,1,2 reported ${frames.length} frame(s); exactly three frames (0, 1 and 2) are required; the recurring frame cannot be derived`,
    );
  }
  for (const [index, frame] of frames.entries()) {
    for (const field of ["command_count", "draw_count", "dispatch_count"]) {
      const value = frame?.[field];
      if (typeof value !== "number" || !Number.isInteger(value)) {
        throw new Error(
          `frames[${index}].${field} is ${JSON.stringify(value)} (not an integer); the recurring frame cannot be derived`,
        );
      }
    }
  }

  const recurring = frames[1];
  const names = frameCommandNames(recurring, 1);
  if (names.length !== recurring.command_count) {
    throw new Error(
      `frames[1].command_count is ${recurring.command_count} but frames[1].commands has ${names.length}; the recurring frame cannot be derived`,
    );
  }
  const nextNames = frameCommandNames(frames[2], 2);
  const sequenceLength = Math.max(names.length, nextNames.length);
  for (let index = 0; index < sequenceLength; index += 1) {
    if (names[index] !== nextNames[index]) {
      throw new Error(
        `frame 1 and frame 2 differ at command ${index} (${names[index] ?? "no command"} vs ${nextNames[index] ?? "no command"}); the frame is not yet steady`,
      );
    }
  }

  const time = recurring.time;
  if (typeof time !== "number" || !Number.isFinite(time) || time < 0) {
    throw new Error(
      `frames[1].time is ${JSON.stringify(time)} (not a finite non-negative number); the recurring frame cannot be derived`,
    );
  }

  const counts = {
    frameCommands: names.length,
    passes: names.filter(isPassCommand).length,
    writes: names.filter(isWriteCommand).length,
    draws: names.filter(isDrawCommand).length,
    dispatches: names.filter(isDispatchCommand).length,
  };
  const directDraws = names.filter(isDirectDrawCommand).length;
  const directDispatches = names.filter(isDirectDispatchCommand).length;
  if (directDraws !== recurring.draw_count) {
    throw new Error(
      `the recurring frame's direct draws are ${directDraws} but frame 1 counts ${recurring.draw_count}; the recurring frame cannot be derived`,
    );
  }
  if (directDispatches !== recurring.dispatch_count) {
    throw new Error(
      `the recurring frame's direct dispatches are ${directDispatches} but frame 1 counts ${recurring.dispatch_count}; the recurring frame cannot be derived`,
    );
  }
  return { counts, time };
}

/** Collect one example's four row families into `report`. */
function collectExample(report, { example, exampleFile, cli, tempDir }) {
  const stem = example.replace(/[^a-zA-Z0-9._-]+/g, "_");
  const pngbFile = path.join(tempDir, `${stem}.pngb`);
  const minPngbFile = path.join(tempDir, `${stem}.min.pngb`);
  const pngFile = path.join(tempDir, `${stem}.png`);
  const noExecutorPngFile = path.join(tempDir, `${stem}.noexec.png`);
  const htmlFile = path.join(tempDir, `${stem}.html`);
  const playerFile = path.join(tempDir, `${stem}.player.html`);
  const flatFile = path.join(tempDir, `${stem}.flat`);

  fs.rmSync(pngbFile, { force: true });
  const coldMs = compileOnce(cli, exampleFile, pngbFile, example);
  const warmMs = compileOnce(cli, exampleFile, pngbFile, example);
  const pngbBytes = fs.readFileSync(pngbFile);
  const outputHash = `sha256:${createHash("sha256").update(pngbBytes).digest("hex")}`;

  runCli(cli, COMMANDS.compileMinified.argv(exampleFile, minPngbFile), example, "compile --minify");
  runCli(cli, COMMANDS.render.argv(exampleFile, pngFile), example, "render PNG");
  runCli(
    cli,
    COMMANDS.renderNoExecutor.argv(exampleFile, noExecutorPngFile),
    example,
    "render PNG --no-executor",
  );
  // The recorded one-run surfaces may refuse a document (guarded frames, a
  // command the minimal runtime cannot play). A refusal is that surface's own
  // unavailable row; every other failure aborts the run by example name.
  const htmlRefusal = runArtifact(
    cli,
    COMMANDS.html.argv(exampleFile, htmlFile),
    example,
    "HTML export",
  );
  const playRefusal = runArtifact(
    cli,
    COMMANDS.play.argv(exampleFile, playerFile),
    example,
    "play export",
  );
  const flatRefusal = runArtifact(
    cli,
    COMMANDS.flat.argv(exampleFile, flatFile),
    example,
    "flat export",
  );

  const pngbInfo = runJson(
    cli,
    COMMANDS.inspectWgsl.argv(pngbFile),
    example,
    "inspect --json --extract-wgsl",
  );
  assertInspectMeasured(pngbInfo, example, "inspect --json --extract-wgsl");
  const minPngbInfo = runJson(
    cli,
    COMMANDS.inspectWgsl.argv(minPngbFile),
    example,
    "inspect --json --extract-wgsl",
  );
  assertInspectMeasured(minPngbInfo, example, "inspect --json --extract-wgsl");
  const pngInfo = runJson(
    cli,
    COMMANDS.inspectWgsl.argv(pngFile),
    example,
    "inspect --json --extract-wgsl",
  );
  assertInspectMeasured(pngInfo, example, "inspect --json --extract-wgsl");
  const noExecutorPngInfo = runJson(
    cli,
    COMMANDS.inspectWgsl.argv(noExecutorPngFile),
    example,
    "inspect --json --extract-wgsl",
  );
  assertInspectMeasured(noExecutorPngInfo, example, "inspect --json --extract-wgsl");
  const documentInfo = runJson(
    cli,
    COMMANDS.inspect.argv(exampleFile),
    example,
    "inspect --json",
  );
  assertInspectMeasured(documentInfo, example, "inspect --json");
  // Frame 0 carries the one-shot `:init` work; frame 1 is the recurring
  // program and frame 2 proves the recurring shape is steady.
  const frameInfo = runJson(
    cli,
    COMMANDS.inspectFrames.argv(exampleFile),
    example,
    "inspect --json --frames 0,1,2",
  );
  assertInspectMeasured(frameInfo, example, "inspect --json --frames 0,1,2");
  const validation = runJson(
    cli,
    COMMANDS.validate.argv(exampleFile),
    example,
    "validate --json",
  );

  phaseCommandNames(documentInfo, "initialization", example);
  phaseCommandNames(documentInfo, "first_frame", example);
  const initCommands = summaryCount(documentInfo, "initialization", "total_commands", example);

  // Every frame count describes frame 1 (the recurring frame) except
  // `initCommands`: counts come from frame 1's own command names, and frame 2
  // must repeat that sequence. A document whose frame changes shape after t=0
  // cannot be derived safely; its five count fields say so instead of landing a
  // guess or aborting the corpus. `time` is frame 1's own input time; when
  // there is no usable frame 1, the same reason is recorded rather than a
  // fabricated 0 (the contract allows a label as `time`).
  let frameCounts;
  let frameTime;
  try {
    const derived = recurringFrame(frameInfo);
    frameCounts = derived.counts;
    frameTime = derived.time;
  } catch (error) {
    const reason = error.message;
    report.frameScopeFailures.push({ example, reason });
    const candidate = frameInfo?.frames?.[1]?.time;
    frameTime =
      typeof candidate === "number" && Number.isFinite(candidate) && candidate >= 0
        ? candidate
        : reason;
    frameCounts = {
      frameCommands: { unavailable: reason },
      passes: { unavailable: reason },
      writes: { unavailable: reason },
      draws: { unavailable: reason },
      dispatches: { unavailable: reason },
    };
  }

  const pngbSize = pngbBytes.length;
  const minPngbSize = fs.statSync(minPngbFile).size;
  const pngSize = fs.statSync(pngFile).size;
  const noExecutorPngSize = fs.statSync(noExecutorPngFile).size;
  const unavailable = (reason) => ({ unavailable: reason });

  report.artifacts.push(
    artifactRow(example, "pngb", false, {
      bytes: pngbSize,
      pngbBytes: pngbSize,
      pngBytes: unavailable(surfaceFieldUnavailable("pngb", "pngBytes")),
      htmlBytes: unavailable(surfaceFieldUnavailable("pngb", "htmlBytes")),
      executorBytes: executorSize(pngbInfo, example),
      wgslBytes: wgslSize(pngbInfo, example),
    }),
    artifactRow(example, "pngb-minified", true, {
      bytes: minPngbSize,
      pngbBytes: minPngbSize,
      pngBytes: unavailable(surfaceFieldUnavailable("pngb-minified", "pngBytes")),
      htmlBytes: unavailable(surfaceFieldUnavailable("pngb-minified", "htmlBytes")),
      executorBytes: executorSize(minPngbInfo, example),
      wgslBytes: wgslSize(minPngbInfo, example),
    }),
    artifactRow(example, "png", false, {
      bytes: pngSize,
      pngbBytes: unavailable(surfaceFieldUnavailable("png", "pngbBytes")),
      pngBytes: pngSize,
      htmlBytes: unavailable(surfaceFieldUnavailable("png", "htmlBytes")),
      executorBytes: artifactExecutorSize(pngInfo, example, "inspect --json", "embedded"),
      wgslBytes: wgslSize(pngInfo, example),
    }),
    artifactRow(example, "png-no-executor", false, {
      bytes: noExecutorPngSize,
      pngbBytes: unavailable(surfaceFieldUnavailable("png-no-executor", "pngbBytes")),
      pngBytes: noExecutorPngSize,
      htmlBytes: unavailable(surfaceFieldUnavailable("png-no-executor", "htmlBytes")),
      executorBytes: artifactExecutorSize(
        noExecutorPngInfo,
        example,
        "inspect --json",
        "absent",
      ),
      wgslBytes: wgslSize(noExecutorPngInfo, example),
    }),
    htmlRefusal === null
      ? artifactRow(example, "html", false, {
          bytes: fs.statSync(htmlFile).size,
          pngbBytes: unavailable(surfaceFieldUnavailable("html", "pngbBytes")),
          pngBytes: unavailable(surfaceFieldUnavailable("html", "pngBytes")),
          htmlBytes: fs.statSync(htmlFile).size,
          dataBytes: unavailable(unreadableData("html")),
          executorBytes: unavailable(unreadableExecutor("html")),
          wgslBytes: unavailable(unreadableWgsl("html")),
        })
      : refusedArtifactRow(example, "html", false, htmlRefusal),
    playRefusal === null
      ? artifactRow(example, "play-html", false, {
          bytes: fs.statSync(playerFile).size,
          pngbBytes: unavailable(surfaceFieldUnavailable("play-html", "pngbBytes")),
          pngBytes: unavailable(surfaceFieldUnavailable("play-html", "pngBytes")),
          htmlBytes: fs.statSync(playerFile).size,
          dataBytes: unavailable(unreadableData("play-html")),
          executorBytes: unavailable(unreadableExecutor("play-html")),
          wgslBytes: unavailable(unreadableWgsl("play-html")),
        })
      : refusedArtifactRow(example, "play-html", false, playRefusal),
    flatRefusal === null
      ? artifactRow(example, "flat", false, {
          bytes: fs.statSync(flatFile).size,
          pngbBytes: unavailable(surfaceFieldUnavailable("flat", "pngbBytes")),
          pngBytes: unavailable(surfaceFieldUnavailable("flat", "pngBytes")),
          htmlBytes: unavailable(surfaceFieldUnavailable("flat", "htmlBytes")),
          dataBytes: unavailable(unreadableData("flat")),
          executorBytes: unavailable(unreadableExecutor("flat")),
          wgslBytes: unavailable(unreadableWgsl("flat")),
        })
      : refusedArtifactRow(example, "flat", false, flatRefusal),
  );

  report.compile.push({
    example,
    coldMs,
    warmMs,
    peakBytes: { unavailable: PEAK_UNAVAILABLE },
    outputHash,
  });

  report.frames.push({
    example,
    time: frameTime,
    // The collection passes no `--control`, so this frame ran with the
    // document's authored control defaults and the row's list is empty by
    // construction — not an unmeasured value.
    controls: [],
    initCommands,
    frameCommands: frameCounts.frameCommands,
    writes: frameCounts.writes,
    bytesWritten: { unavailable: BYTES_WRITTEN_UNAVAILABLE },
    passes: frameCounts.passes,
    draws: frameCounts.draws,
    dispatches: frameCounts.dispatches,
  });

  if (!Array.isArray(validation?.diagnostics)) {
    throw new Error(`${example}: validate --json did not return a diagnostics array`);
  }
  const dropped = validation?.dropped;
  if (typeof dropped !== "number" || !Number.isInteger(dropped) || dropped < 0) {
    throw new Error(
      `${example}: validate --json did not report a non-negative integer dropped count (got ${JSON.stringify(dropped)}); a missing or fractional count is not zero`,
    );
  }
  if (dropped > 0) {
    throw new Error(
      `${example}: validate --json dropped ${dropped} diagnostic(s) — the array is a prefix, so a dropped warning cannot be distinguished from no warning`,
    );
  }
  for (const diagnostic of validation.diagnostics) {
    // Most diagnostics carry `code`; the advisory WGSL lint rows carry the
    // code only in their message's trailing `(W0001)` / `(:prune-unused)`.
    // Group by that token rather than dropping the row; an untagged message
    // gets the stable `UNCODED` bucket.
    const code =
      typeof diagnostic?.code === "string" && diagnostic.code.trim() !== ""
        ? diagnostic.code
        : /\(([A-Za-z0-9:_-]+)\)\s*$/.exec(String(diagnostic?.message ?? ""))?.[1] ?? "UNCODED";
    let row = report.diagnostics.find((candidate) => candidate.code === code);
    if (!row) {
      row = { code, count: 0, examples: [] };
      report.diagnostics.push(row);
    }
    row.count += 1;
    if (!row.examples.includes(example)) row.examples.push(example);
  }
}

/**
 * Collect a report in memory. Throws on any hard failure; writes nothing.
 *
 * @param {{
 *   examples?: string[] | null,
 *   corpus?: boolean,
 *   cli?: string | null,
 *   executorsDir?: string | null,
 *   corpusDir?: string | null,
 *   command?: string | null,
 *   onProgress?: ((done: number, total: number, example: string) => void) | null,
 * }} [options]
 */
export function collectReport(options = {}) {
  const corpus = options.corpus === true;
  const cli = path.resolve(
    options.cli ?? process.env.PNGINE_BIN ?? path.join(ROOT, DEFAULT_CLI),
  );
  if (!exists(cli)) {
    throw new Error(`pngine CLI not found at ${cli} — build it with: ${BUILD_COMMAND}`);
  }
  const executorsDir = options.executorsDir
    ? path.resolve(options.executorsDir)
    : DEFAULT_EXECUTORS_DIR;
  const requestedExamples =
    options.examples === undefined || options.examples === null
      ? DEFAULT_EXAMPLES
      : options.examples;
  const corpusDir = options.corpusDir ? path.resolve(options.corpusDir) : DEFAULT_CORPUS_DIR;
  const examples = resolveExamples({
    corpus,
    examples: requestedExamples.join(","),
    corpusDir: options.corpusDir ? corpusDir : null,
  });
  const progress = options.onProgress ?? null;
  const generatedAt = new Date().toISOString();

  const tools = toolchain();
  const report = {
    schemaVersion: 1,
    commit: commit(),
    generatedAt,
    // The dated command that produced this run. It is provenance: the
    // date/corpus/command answer "what is this file" without a reader having
    // to infer them from the path, and `--check` ignores the block.
    ...(options.command
      ? {
          provenance: {
            date: generatedAt.slice(0, 10),
            corpus: {
              mode: corpus ? "corpus" : "examples",
              root: displayPath(corpusDir),
              documents: examples.length,
            },
            command: options.command,
          },
        }
      : {}),
    toolchain: tools,
    environment: environment(cli, tools.zig),
    commands: commandTemplates(),
    executors: [],
    runtimes: [],
    containers: [],
    artifacts: [],
    compile: [],
    frames: [],
    galleries: galleries(),
    diagnostics: [],
  };
  // Run output, not report content: one line per example whose recurring frame
  // could not be derived, printed before the summary exclusions.
  Object.defineProperty(report, "frameScopeFailures", { value: [] });

  const executors = executorRows(executorsDir);
  report.executors = executors.rows;
  const runtimes = runtimeRows();
  report.runtimes = runtimes.rows;
  report.containers = containerRows(cli);

  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "pngine-metrics-"));
  try {
    const total = examples.length;
    for (let index = 0; index < examples.length; index += 1) {
      const exampleFile = examples[index];
      const example = displayPath(exampleFile);
      if (progress) progress(index + 1, total, example);
      collectExample(report, { example, exampleFile, cli, tempDir });
    }
  } finally {
    fs.rmSync(tempDir, { recursive: true, force: true });
  }

  const { summary, excluded } = summarizeReport(report);
  report.summary = summary;
  // A frame-scope failure is an excluded row too: the five recurring-frame
  // counts are not measured, so the run output must count them beside the
  // summary-series exclusions.
  if (report.frameScopeFailures.length > 0) {
    excluded.frames = report.frameScopeFailures.length;
  }
  // Not report content: the stderr count is run output, so it must not enter
  // the JSON (and must not be compared by --check).
  Object.defineProperty(report, "excludedSummaryRows", { value: excluded, enumerable: false });

  const validation = validateReport(report, {
    executorVariants: executors.variants,
    runtimeProfiles: new Set(runtimes.budgets.keys()),
  });
  if (!validation.ok) {
    throw new Error(`collected report fails its own validator:\n${validation.findings.join("\n")}`);
  }
  return report;
}

/**
 * `--check` compares a report a human can gate on, not a machine's speed:
 * plan 01's measurement rule keeps machine-dependent timings out of
 * byte-exact goldens, so the two `*Ms` compile rows and their summary series
 * are removed from both sides before `compareReports`. Byte counts, hashes,
 * command counts and the stable summary statistics still compare exactly.
 */
function withoutMachineTimings(report) {
  const copy = structuredClone(report);
  for (const row of Array.isArray(copy.compile) ? copy.compile : []) {
    delete row.coldMs;
    delete row.warmMs;
  }
  if (copy.summary) {
    delete copy.summary.compileColdMs;
    delete copy.summary.compileWarmMs;
  }
  return copy;
}

function printFrameScopeFailures(report) {
  for (const failure of report.frameScopeFailures ?? []) {
    process.stderr.write(`frames: ${failure.example}: ${failure.reason}\n`);
  }
}

function printSummaryExclusions(report) {
  const excluded = report.excludedSummaryRows ?? {};
  const total = Object.values(excluded).reduce((sum, count) => sum + count, 0);
  const detail = Object.entries(excluded)
    .filter(([, count]) => count > 0)
    .map(([series, count]) => `${series}: ${count}`)
    .join(", ");
  process.stderr.write(
    `summary: excluded ${total} unavailable row(s)${detail ? ` (${detail})` : ""}\n`,
  );
}

/** The CLI command that produced a run, repo-relative where possible. */
function producingCommand(argv) {
  const script = process.argv[1]
    ? displayPath(path.resolve(process.argv[1]))
    : path.join("scripts", `${PROGRAM}.mjs`);
  return ["node", script, ...argv].join(" ");
}

function main(argv) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (error) {
    if (error instanceof UsageError) {
      process.stderr.write(`${PROGRAM}: ${error.message}\n\n${USAGE}\n`);
      process.exitCode = 2;
      return;
    }
    throw error;
  }
  if (options.help) {
    process.stdout.write(`${USAGE}\n`);
    return;
  }
  if (options.docs) {
    const reportPath = path.resolve(options.report);
    let report;
    try {
      report = JSON.parse(fs.readFileSync(reportPath, "utf8"));
    } catch (error) {
      throw new Error(`cannot read the metrics report at ${options.report}: ${error.message}`);
    }
    if (report === null || typeof report !== "object" || Array.isArray(report)) {
      throw new Error(`the metrics report at ${options.report} is not a JSON object`);
    }
    const rewrites = writeMetricsDocs({ root: ROOT, report });
    const changed = rewrites.filter((rewrite) => rewrite.changed);
    for (const rewrite of changed) {
      process.stdout.write(`rewrote ${rewrite.file} METRICS:${rewrite.block}\n`);
    }
    if (changed.length === 0) {
      process.stdout.write(
        `report-pngine-metrics: docs already current (${rewrites.length} block(s))\n`,
      );
    }
    return;
  }

  const corpus = options.corpus;
  const examples = options.examples
    ? options.examples.split(",").map((entry) => entry.trim()).filter(Boolean)
    : null;
  const onProgress = corpus
    ? (done, total, example) => process.stderr.write(`[${done}/${total}] ${example}\n`)
    : null;

  const report = collectReport({
    examples,
    corpus,
    cli: options.cli,
    executorsDir: options.executorsDir,
    corpusDir: options.corpusDir,
    command: producingCommand(argv),
    onProgress,
  });
  printFrameScopeFailures(report);
  printSummaryExclusions(report);
  if (corpus) {
    process.stderr.write(`corpus: ${report.compile.length} valid example(s) measured\n`);
  }

  const text = `${JSON.stringify(report, null, 2)}\n`;
  if (options.mode === "write") {
    if (options.out === "-") {
      process.stdout.write(text);
    } else {
      fs.writeFileSync(path.resolve(options.out), text);
    }
    return;
  }

  let committed;
  try {
    committed = JSON.parse(fs.readFileSync(path.resolve(options.out), "utf8"));
  } catch (error) {
    throw new Error(`cannot read the report at ${options.out}: ${error.message}`);
  }
  if (committed === null || typeof committed !== "object" || Array.isArray(committed)) {
    const found =
      committed === null ? "null" : Array.isArray(committed) ? "an array" : `a ${typeof committed}`;
    throw new Error(`report at ${options.out} is ${found}, not a JSON object`);
  }
  const differences = compareReports(
    withoutMachineTimings(committed),
    withoutMachineTimings(report),
  );
  for (const difference of differences) process.stdout.write(`${difference}\n`);
  if (differences.length > 0) process.exitCode = 1;
}

// Compared as the files they name: node resolves a main module's symbolic
// links before `import.meta.url` is formed, and `process.argv[1]` stays as typed.
const invokedPath = (() => {
  if (!process.argv[1]) return null;
  try {
    return pathToFileURL(fs.realpathSync(path.resolve(process.argv[1]))).href;
  } catch {
    return null;
  }
})();
if (invokedPath === import.meta.url) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    process.stderr.write(`${PROGRAM}: ${error.message}\n`);
    process.exitCode = error.exitCode ?? 1;
  }
}
