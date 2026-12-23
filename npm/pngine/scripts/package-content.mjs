#!/usr/bin/env node
/**
 * VGPU-16 Task 2 — stage and verify the installed content subset.
 *
 *   node npm/pngine/scripts/package-content.mjs
 *   node npm/pngine/scripts/package-content.mjs --check
 *   node npm/pngine/scripts/package-content.mjs --check --cli zig-out/bin/pngine
 *   node npm/pngine/scripts/package-content.mjs --check --host-binary
 *
 * Default mode copies the exact selected source files to their package paths,
 * derives the per-example metadata through the built CLI, writes
 * `npm/pngine/content-manifest.json`, and removes previously staged files no
 * longer listed.
 *
 * `--check` writes nothing. It validates the closed manifest contract, the
 * package/version/path/byte/hash/licence/size facts, validates and compiles
 * every curated example from the pulled destination, compares the CLI
 * version (stderr, captured as `2>&1`) with the package and manifest versions,
 * and fails with a path/field-specific message.
 *
 * Two comparisons are derived evidence and therefore skippable in the release
 * cut only:
 *
 *   - plan-15's gallery metadata (needs `docs/plans/`);
 *   - committed render references (needs `tests/`).
 *
 * Each prints a named SKIP and accepts the committed manifest value. The
 * package/version/path/hash/compile half never skips.
 *
 * Dependency-free: Node built-ins only. A selected example is compiled from a
 * fresh temporary pull of its manifest file set, never beside the repository.
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const PKG_DIR = path.resolve(HERE, "..");
export const ROOT = path.resolve(PKG_DIR, "../..");
export const SCHEMA = "pngine-package-content-v1";
export const MANIFEST_PATH = "content-manifest.json";
export const MANIFEST_REL = "npm/pngine/content-manifest.json";

export const LIMITS = Object.freeze({
  docsBytes: 512 * 1024,
  examplesBytes: 64 * 1024,
  manifestBytes: 64 * 1024,
  totalBytes: 640 * 1024,
});

/** The nine surfaces plan 15 measured, in verdict order. */
export const SURFACES = Object.freeze([
  "viewer",
  "dev",
  "core",
  "mini",
  "html",
  "play",
  "inspect",
  "native",
  "node",
]);

/** The reviewed docs allowlist. */
export const DOC_SPECS = Object.freeze([
  { source: "docs/sjon-reference.md", path: "docs/sjon-reference.md", title: "SJON syntax reference", topics: ["reference", "schema", "sjon"] },
  { source: "docs/architecture.md", path: "docs/architecture.md", title: "PNGine architecture", topics: ["architecture", "engine"] },
  { source: "docs/abi.md", path: "docs/abi.md", title: "Executor WASM ABI", topics: ["abi", "executor", "wasm"] },
  { source: "docs/capabilities.md", path: "docs/capabilities.md", title: "Surface capabilities", topics: ["capabilities", "surfaces"] },
  { source: "docs/typescript.md", path: "docs/typescript.md", title: "TypeScript host declarations", topics: ["typescript", "types", "api"] },
  { source: "docs/wgsl-packages.md", path: "docs/wgsl-packages.md", title: "Plain-WGSL packages", topics: ["wgsl", "packages", "resolver"] },
  { source: "docs/debugging.md", path: "docs/debugging.md", title: "Debugging by symptom", topics: ["debugging", "diagnostics", "inspect"] },
  { source: "docs/adaptive-quality.md", path: "docs/adaptive-quality.md", title: "Adaptive quality", topics: ["adaptive", "controls", "quality"] },
  { source: "docs/agents.md", path: "docs/agents.md", title: "Guide for coding agents", topics: ["agent", "workflow", "examples"] },
  { source: "docs/verify.md", path: "docs/verify.md", title: "Verification suites", topics: ["suites", "verification", "verify"] },
  { source: "docs/measuring.md", path: "docs/measuring.md", title: "Measuring PNGine", topics: ["measuring", "metrics"] },
  { source: "docs/payload-kinds.md", path: "docs/payload-kinds.md", title: "Payload kinds", topics: ["kinds", "payloads", "registry"] },
  { source: "docs/llms.txt", path: "llms.txt", title: "LLM guide", topics: ["agent", "guide", "llms"] },
]);

/** The ten curated corpus examples (Task 2's three, Task 3's six, VGPU-18's one). */
export const EXAMPLE_SPECS = Object.freeze([
  {
    id: "simple_triangle",
    summary: "The smallest core triangle",
    topics: ["beginner", "render", "triangle"],
    entry: "examples/simple_triangle.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "pass_shader_art",
    summary: "A minimal time-driven fullscreen pass",
    topics: ["fullscreen", "pass", "time"],
    entry: "examples/pass_shader_art.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "pass_bloom",
    summary: "Two passes with feedback, a ping-pong target and target refusals",
    topics: ["feedback", "multi-pass", "pass", "targets"],
    entry: "examples/pass_bloom.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "frame_guards",
    summary: "Controls, time windows and else arms with deterministic inspect traces",
    topics: ["controls", "else", "time-window"],
    entry: "examples/frame_guards.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "play-phase",
    summary: "A static payload whose phase comes from the host's beforeDraw hook",
    topics: ["before-draw", "control-inputs", "playback"],
    entry: "examples/play-phase.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "test_wgsl_file",
    summary: "A file-backed fragment and its filled hole",
    topics: ["file", "fragment", "wgsl"],
    entry: "examples/test_wgsl_file.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "boids",
    summary: "A compute flocking simulation with init and ping-pong buffers",
    topics: ["compute", "init", "ping-pong"],
    entry: "examples/boids.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "test_data_pass",
    summary:
      "A pass coloured by a WASM data segment, a non-executed module the compiler reads and the runtime never runs",
    topics: ["data", "non-executed", "wasm"],
    entry: "examples/test_data_pass.sjon",
    // The WAT source is not returned as a compiler dependency (the runtime
    // never parses it), but it is the reviewed source of the listed module.
    extraFiles: ["examples/test_data.wat"],
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "static_texture",
    summary: "A 2x2 first-party PNG sampled through a texture, sampler and bind group",
    topics: ["asset", "sampling", "texture"],
    entry: "examples/static_texture.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
  {
    id: "adaptive_quality",
    summary:
      "Three predeclared quality tiers selected by one host control, with deterministic inspect streams",
    topics: ["adaptive", "controls", "quality"],
    entry: "examples/adaptive_quality.sjon",
    license: "CC0-1.0",
    provenance: "first-party",
    notices: [],
  },
]);

const PACKAGE_FILES = Object.freeze(["docs/", "examples/", "llms.txt", MANIFEST_PATH]);
const LICENSES = new Set(["CC0-1.0"]);
const PROVENANCES = new Set(["first-party"]);
const REFERENCE_KINDS = new Set(["render-snapshot"]);
const TOP_FIELDS = ["schema", "name", "version", "docs", "examples"];
const DOC_FIELDS = ["source", "path", "title", "topics", "bytes", "sha256"];
const EXAMPLE_FIELDS = [
  "id", "summary", "topics", "entry", "capabilities", "license", "provenance",
  "notices", "verification", "derived", "files",
];
const FILE_FIELDS = ["source", "path", "bytes", "sha256"];
const DERIVED_FIELDS = [
  "validate", "compile", "entryPoints", "pipelines", "shaders", "uniforms", "controls",
];
const PLAN_INDEX = "docs/plans/vgpu/15-gallery-index.json";
const SNAPSHOT_DIR = "tests/zig/render/snapshots";

const fail = (message) => {
  throw new Error(message);
};

const rel = (root, p) => path.relative(root, p).split(path.sep).join("/");
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const isPlainObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);

export function canonicalManifestText(manifest) {
  return JSON.stringify(manifest, null, 2) + "\n";
}

// ============================================================================
// Strict JSON: JSON.parse accepts a duplicate key, a closed contract must not.
// ============================================================================

function duplicateJsonKeys(text) {
  let i = 0;
  const duplicates = [];
  const skipWs = () => {
    while (i < text.length && /\s/.test(text[i])) i += 1;
  };
  const parseString = () => {
    i += 1;
    let value = "";
    while (i < text.length) {
      const c = text[i];
      if (c === "\\") {
        value += text.slice(i, i + 2);
        i += 2;
        continue;
      }
      if (c === '"') {
        i += 1;
        return value;
      }
      value += c;
      i += 1;
    }
    throw new Error("unterminated string");
  };
  const parseValue = (where) => {
    skipWs();
    const c = text[i];
    if (c === "{") return parseObject(where);
    if (c === "[") return parseArray(where);
    if (c === '"') return parseString();
    while (i < text.length && !/[\s,\]}]/.test(text[i])) i += 1;
    return null;
  };
  const parseObject = (where) => {
    i += 1;
    const seen = new Set();
    skipWs();
    if (text[i] === "}") {
      i += 1;
      return null;
    }
    while (i < text.length) {
      skipWs();
      const key = parseString();
      const field = where ? `${where}.${key}` : key;
      if (seen.has(key)) duplicates.push(field);
      seen.add(key);
      skipWs();
      if (text[i] !== ":") throw new Error("expected :");
      i += 1;
      parseValue(field);
      skipWs();
      if (text[i] === ",") {
        i += 1;
        continue;
      }
      if (text[i] === "}") {
        i += 1;
        return null;
      }
      throw new Error("expected , or }");
    }
    throw new Error("unterminated object");
  };
  const parseArray = (where) => {
    i += 1;
    skipWs();
    if (text[i] === "]") {
      i += 1;
      return null;
    }
    let index = 0;
    while (i < text.length) {
      parseValue(`${where}[${index}]`);
      index += 1;
      skipWs();
      if (text[i] === ",") {
        i += 1;
        continue;
      }
      if (text[i] === "]") {
        i += 1;
        return null;
      }
      throw new Error("expected , or ]");
    }
    throw new Error("unterminated array");
  };
  try {
    skipWs();
    parseValue("");
  } catch {
    // JSON.parse already owns syntax errors; the duplicate scan is best-effort
    // only after a successful parse.
    return [];
  }
  return duplicates;
}

export function parseManifestText(text, label = MANIFEST_REL) {
  let value;
  try {
    value = JSON.parse(text);
  } catch (error) {
    return { value: null, findings: [`${label}: invalid JSON: ${error.message}`] };
  }
  const duplicates = duplicateJsonKeys(text);
  if (duplicates.length > 0) {
    return {
      value: null,
      findings: duplicates.map((key) => `duplicate JSON key: ${key}`),
    };
  }
  return { value, findings: [] };
}

// ============================================================================
// Closed contract: field sets, paths, duplicates, types, legal values.
// ============================================================================

function unknownFields(object, allowed, where, findings) {
  if (!isPlainObject(object)) {
    findings.push(`${where}: must be an object`);
    return false;
  }
  for (const key of Object.keys(object)) {
    if (!allowed.includes(key)) findings.push(`unknown field: ${where ? `${where}.` : ""}${key}`);
  }
  for (const key of allowed) {
    if (!(key in object)) findings.push(`missing field: ${where ? `${where}.` : ""}${key}`);
  }
  return true;
}

function pathFinding(value, where) {
  if (typeof value !== "string" || value.length === 0) return `unsafe path: ${where}: must be a non-empty string`;
  if (/[\0\r\n]/.test(value)) return `unsafe path: ${where}: contains a control character`;
  if (value.includes("\\")) return `unsafe path: ${where}: contains a backslash`;
  if (/^[A-Za-z][A-Za-z0-9+.-]*:/.test(value) || value.startsWith("//")) {
    return `unsafe path: ${where}: looks like a URL or absolute path`;
  }
  if (value.startsWith("/")) return `unsafe path: ${where}: is absolute`;
  const parts = value.split("/");
  if (parts.some((part) => part === "" || part === "." || part === "..")) {
    return `unsafe path: ${where}: is not a normalized POSIX-relative path`;
  }
  if (path.posix.normalize(value) !== value) return `unsafe path: ${where}: is not normalized`;
  return null;
}

function stringArray(value, where, findings, { empty = true } = {}) {
  if (!Array.isArray(value)) {
    findings.push(`${where}: must be an array`);
    return false;
  }
  if (empty && value.length === 0) findings.push(`${where}: must be a non-empty array`);
  const seen = new Set();
  for (const [index, item] of value.entries()) {
    if (typeof item !== "string" || item.length === 0) {
      findings.push(`${where}[${index}]: must be a non-empty string`);
      continue;
    }
    if (seen.has(item)) findings.push(`duplicate ${where}[${index}]: ${item}`);
    seen.add(item);
  }
  return true;
}

function nonNegativeInteger(value, where, findings, { positive = false } = {}) {
  if (!Number.isInteger(value) || value < (positive ? 1 : 0)) {
    findings.push(`${where}: must be ${positive ? "a positive" : "a non-negative"} integer`);
    return false;
  }
  return true;
}

function hashFinding(value, where) {
  if (typeof value !== "string" || !/^[0-9a-f]{64}$/.test(value)) {
    return `malformed sha256: ${where}`;
  }
  return null;
}

function validateDoc(doc, index, findings) {
  const where = `docs[${index}]`;
  if (!unknownFields(doc, DOC_FIELDS, where, findings)) return;
  for (const field of ["source", "path"]) {
    const finding = pathFinding(doc[field], `${where}.${field}`);
    if (finding) findings.push(finding);
  }
  if (typeof doc.title !== "string" || doc.title.trim().length === 0) {
    findings.push(`${where}.title: must be a non-empty string`);
  }
  stringArray(doc.topics, `${where}.topics`, findings);
  nonNegativeInteger(doc.bytes, `${where}.bytes`, findings, { positive: true });
  const hash = hashFinding(doc.sha256, `${typeof doc.path === "string" ? doc.path : where}.sha256`);
  if (hash) findings.push(hash);
}

function validateCapabilities(capabilities, where, findings) {
  if (!unknownFields(capabilities, [...SURFACES], where, findings)) return;
  for (const surface of SURFACES) {
    const verdict = capabilities[surface];
    if (!unknownFields(verdict, ["supported", "refusals"], `${where}.${surface}`, findings)) continue;
    if (typeof verdict.supported !== "boolean") {
      findings.push(`${where}.${surface}.supported: must be a boolean`);
    }
    stringArray(verdict.refusals, `${where}.${surface}.refusals`, findings, { empty: false });
  }
}

function validateVerification(verification, where, findings) {
  if (!isPlainObject(verification)) {
    findings.push(`${where}: must be an object`);
    return;
  }
  for (const key of Object.keys(verification)) {
    if (key !== "pixels" && key !== "reference") findings.push(`unknown field: ${where}.${key}`);
  }
  if (!("pixels" in verification)) {
    findings.push(`missing field: ${where}.pixels`);
    return;
  }
  if (verification.pixels !== "unverified" && verification.pixels !== "reference-only") {
    findings.push(`${where}.pixels: must be "unverified" or "reference-only"`);
  }
  if (verification.pixels === "unverified") {
    if ("reference" in verification) findings.push(`${where}.reference: must be absent when pixels is unverified`);
    return;
  }
  if (!("reference" in verification)) {
    findings.push(`${where}.reference: is required when pixels is reference-only`);
    return;
  }
  const ref = verification.reference;
  if (!unknownFields(ref, ["kind", "path", "sha256", "width", "height"], `${where}.reference`, findings)) return;
  if (!REFERENCE_KINDS.has(ref.kind)) findings.push(`${where}.reference.kind: unknown kind ${ref.kind}`);
  const pathIssue = pathFinding(ref.path, `${where}.reference.path`);
  if (pathIssue) findings.push(pathIssue);
  const hash = hashFinding(ref.sha256, `${where}.reference.sha256`);
  if (hash) findings.push(hash);
  nonNegativeInteger(ref.width, `${where}.reference.width`, findings, { positive: true });
  nonNegativeInteger(ref.height, `${where}.reference.height`, findings, { positive: true });
}

function validateDerived(derived, where, findings) {
  if (!unknownFields(derived, DERIVED_FIELDS, where, findings)) return;
  if (unknownFields(derived.validate, ["status", "diagnostics"], `${where}.validate`, findings)) {
    if (derived.validate.status !== "ok") findings.push(`${where}.validate.status: must be "ok"`);
    nonNegativeInteger(derived.validate.diagnostics, `${where}.validate.diagnostics`, findings);
  }
  if (unknownFields(derived.compile, ["status", "bytes", "sha256"], `${where}.compile`, findings)) {
    if (derived.compile.status !== "ok") findings.push(`${where}.compile.status: must be "ok"`);
    nonNegativeInteger(derived.compile.bytes, `${where}.compile.bytes`, findings, { positive: true });
    const hash = hashFinding(derived.compile.sha256, `${where}.compile.sha256`);
    if (hash) findings.push(hash);
  }
  for (const field of ["entryPoints", "pipelines", "shaders"]) {
    nonNegativeInteger(derived[field], `${where}.${field}`, findings);
  }
  for (const field of ["uniforms", "controls"]) {
    const counts = derived[field];
    if (!unknownFields(counts, ["count", "names"], `${where}.${field}`, findings)) continue;
    nonNegativeInteger(counts.count, `${where}.${field}.count`, findings);
    stringArray(counts.names, `${where}.${field}.names`, findings, { empty: false });
    if (Array.isArray(counts.names) && counts.names.length !== counts.count) {
      findings.push(`${where}.${field}.names: ${counts.names.length} names != count ${counts.count}`);
    }
  }
}

function validateFile(file, where, findings) {
  if (!unknownFields(file, FILE_FIELDS, where, findings)) return;
  for (const field of ["source", "path"]) {
    const finding = pathFinding(file[field], `${where}.${field}`);
    if (finding) findings.push(finding);
  }
  nonNegativeInteger(file.bytes, `${where}.bytes`, findings, { positive: true });
  const hash = hashFinding(file.sha256, `${typeof file.path === "string" ? file.path : where}.sha256`);
  if (hash) findings.push(hash);
}

export function validateManifest(manifest) {
  const findings = [];
  if (!unknownFields(manifest, TOP_FIELDS, "", findings)) return findings;
  if (manifest.schema !== SCHEMA) findings.push(`schema: ${manifest.schema} != ${SCHEMA}`);
  if (typeof manifest.name !== "string" || manifest.name.length === 0) findings.push("name: must be a non-empty string");
  if (typeof manifest.version !== "string" || !/^\d+\.\d+\.\d+(?:[-+].*)?$/.test(manifest.version)) {
    findings.push("version: must be a semantic version string");
  }

  if (!Array.isArray(manifest.docs)) {
    findings.push("docs must be a non-empty array");
  } else if (manifest.docs.length === 0) {
    findings.push("docs must be a non-empty array");
  } else {
    const sources = new Map();
    const paths = new Map();
    manifest.docs.forEach((doc, index) => {
      validateDoc(doc, index, findings);
      if (isPlainObject(doc) && typeof doc.source === "string") {
        if (sources.has(doc.source)) findings.push(`duplicate doc source: ${doc.source}`);
        sources.set(doc.source, true);
      }
      if (isPlainObject(doc) && typeof doc.path === "string") {
        if (paths.has(doc.path)) findings.push(`duplicate doc path: ${doc.path}`);
        paths.set(doc.path, true);
      }
    });
  }

  if (!Array.isArray(manifest.examples)) {
    findings.push("examples must be a non-empty array");
  } else if (manifest.examples.length === 0) {
    findings.push("examples must be a non-empty array");
  } else {
    const ids = new Map();
    const entries = new Map();
    manifest.examples.forEach((example, index) => {
      const where = `examples[${index}]`;
      if (!unknownFields(example, EXAMPLE_FIELDS, where, findings)) return;
      if (typeof example.id !== "string" || !/^[a-z0-9][a-z0-9_-]*$/.test(example.id)) {
        findings.push(`${where}.id: must be a stable lowercase id`);
      } else if (ids.has(example.id)) {
        findings.push(`duplicate example id: ${example.id}`);
      } else {
        ids.set(example.id, true);
      }
      if (typeof example.summary !== "string" || example.summary.trim().length === 0) {
        findings.push(`${where}.summary: must be a non-empty string`);
      }
      stringArray(example.topics, `${where}.topics`, findings);
      const entryFinding = pathFinding(example.entry, `${where}.entry`);
      if (entryFinding) findings.push(entryFinding);
      if (entries.has(example.entry)) findings.push(`duplicate example entry: ${example.entry}`);
      entries.set(example.entry, true);
      if (!LICENSES.has(example.license)) findings.push(`unknown licence: ${example.license}`);
      if (!PROVENANCES.has(example.provenance)) findings.push(`unknown provenance: ${example.provenance}`);
      stringArray(example.notices, `${where}.notices`, findings, { empty: false });
      validateCapabilities(example.capabilities, `${where}.capabilities`, findings);
      validateVerification(example.verification, `${where}.verification`, findings);
      validateDerived(example.derived, `${where}.derived`, findings);

      if (!Array.isArray(example.files)) {
        findings.push(`${where}.files must be a non-empty array`);
      } else if (example.files.length === 0) {
        findings.push(`${where}.files must be a non-empty array`);
      } else {
        const filePaths = new Map();
        example.files.forEach((file, fileIndex) => {
          validateFile(file, `${where}.files[${fileIndex}]`, findings);
          if (isPlainObject(file) && typeof file.path === "string") {
            if (filePaths.has(file.path)) findings.push(`duplicate file path: ${file.path}`);
            filePaths.set(file.path, true);
          }
        });
        if (!filePaths.has(example.entry)) {
          findings.push(`${where}.files: missing the entry ${example.entry}`);
        }
        if (Array.isArray(example.notices)) {
          for (const notice of example.notices) {
            if (typeof notice === "string" && !filePaths.has(notice)) {
              findings.push(`${where}.notices: ${notice} is not a listed file`);
            }
          }
        }
      }
    });
  }
  return findings;
}

// ============================================================================
// Process plumbing
// ============================================================================

function run(cmd, args, cwd, timeout = 120_000) {
  const result = spawnSync(cmd, args, {
    cwd,
    encoding: "utf8",
    timeout,
    maxBuffer: 64 * 1024 * 1024,
    env: { ...process.env, NO_COLOR: "1" },
  });
  if (result.error) fail(`running ${cmd} ${args.join(" ")}: ${result.error.message}`);
  return {
    exit: result.status ?? 1,
    stdout: result.stdout ?? "",
    stderr: result.stderr ?? "",
  };
}

function parseJson(text, what) {
  try {
    return JSON.parse(text);
  } catch {
    fail(`${what}: expected JSON on stdout, got: ${text.slice(0, 300)}`);
  }
}

const firstLine = (text) =>
  text.split(/\r?\n/).map((line) => line.trim()).find((line) => line.length > 0) ?? "";

function cliVersion(cli) {
  const result = run(cli, ["version"], ROOT);
  const combined = `${result.stdout}${result.stderr}`;
  const match = /^pngine\s+(\S+)\s*$/m.exec(combined);
  return { exit: result.exit, version: match?.[1] ?? null, combined: combined.trim() };
}

function packageJson(root) {
  const file = path.join(root, "npm/pngine/package.json");
  if (!existsSync(file)) fail("npm/pngine/package.json is missing");
  return JSON.parse(readFileSync(file, "utf8"));
}

// ============================================================================
// .mirrorignore (rsync exclude semantics, reduced to the forms used here)
// ============================================================================

function mirrorPatterns(root) {
  const file = path.join(root, ".mirrorignore");
  if (!existsSync(file)) return null;
  return readFileSync(file, "utf8")
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith("#"));
}

function heldBackBy(p, patterns) {
  return patterns?.find((pattern) => {
    const bare = pattern.replace(/\/$/, "");
    if (!bare.includes("/")) return p === bare || p.split("/").includes(bare);
    if (pattern.endsWith("/")) return p === bare || p.startsWith(bare + "/");
    return p === bare;
  });
}

// ============================================================================
// Files
// ============================================================================

function walkFiles(root, dir, out = [], findings = []) {
  const abs = path.join(root, dir);
  if (!existsSync(abs)) return out;
  for (const entry of readdirSync(abs, { withFileTypes: true })) {
    const relPath = path.posix.join(dir.split(path.sep).join("/"), entry.name);
    const full = path.join(root, relPath);
    const stat = lstatSync(full);
    if (stat.isSymbolicLink()) {
      findings.push(`symlink: ${relPath}`);
      continue;
    }
    if (stat.isDirectory()) {
      walkFiles(root, relPath, out, findings);
    } else if (stat.isFile()) {
      out.push(relPath);
    }
  }
  return out;
}

function lstatFile(root, relPath, where, findings, display = relPath) {
  const abs = path.join(root, relPath);
  if (!existsSync(abs)) {
    findings.push(`${where}: ${display}: missing`);
    return null;
  }
  const stat = lstatSync(abs);
  if (stat.isSymbolicLink()) {
    findings.push(`symlink: ${display}`);
    return null;
  }
  if (!stat.isFile()) {
    findings.push(`${where}: ${display}: not a regular file`);
    return null;
  }
  return stat;
}

function readPngInfo(file) {
  const bytes = readFileSync(file);
  if (bytes.length < 24 || bytes.toString("latin1", 1, 4) !== "PNG") return null;
  return {
    width: bytes.readUInt32BE(16),
    height: bytes.readUInt32BE(20),
    sha256: sha256(bytes),
  };
}

// ============================================================================
// Derivation through the built CLI
// ============================================================================

function resolveLocalDependency(entry, dependencyPath, root) {
  if (typeof dependencyPath !== "string" || dependencyPath.length === 0) return null;
  if (path.isAbsolute(dependencyPath) || dependencyPath.includes("\\")) return null;
  const rootRelative = path.posix.normalize(dependencyPath);
  if (existsSync(path.join(root, rootRelative))) return rootRelative;
  const besideEntry = path.posix.normalize(path.posix.join(path.posix.dirname(entry), dependencyPath));
  if (existsSync(path.join(root, besideEntry))) return besideEntry;
  return besideEntry;
}

function parseUniformNames(declaration) {
  const match = /export interface Uniforms \{([\s\S]*?)\n?\}/.exec(declaration);
  if (!match) return [];
  return match[1]
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith("//"))
    .map((line) => /^(?:"([^"]+)"|'([^']+)'|([A-Za-z_$][\w$]*))\s*:/.exec(line))
    .map((found) => found?.[1] ?? found?.[2] ?? found?.[3] ?? null)
    .filter(Boolean)
    .sort();
}

function planIndex(root) {
  const file = path.join(root, PLAN_INDEX);
  if (!existsSync(file)) return null;
  const parsed = JSON.parse(readFileSync(file, "utf8"));
  if (!Array.isArray(parsed.documents)) return null;
  return parsed;
}

function referenceForExample(id, committedManifest, index) {
  if (index) {
    const record = index.documents.find((doc) => doc.slug === id);
    const thumbnail = record?.thumbnail;
    if (thumbnail?.state === "committed" && thumbnail.path?.startsWith(SNAPSHOT_DIR + "/")) {
      return {
        pixels: "reference-only",
        reference: {
          kind: thumbnail.kind,
          path: thumbnail.path,
          sha256: thumbnail.sha256,
          width: thumbnail.width,
          height: thumbnail.height,
        },
      };
    }
    return { pixels: "unverified" };
  }
  const committed = committedManifest?.examples?.find((example) => example.id === id);
  if (committed?.verification?.pixels === "reference-only" && committed.verification.reference) {
    const ref = committed.verification.reference;
    return {
      pixels: "reference-only",
      reference: {
        kind: ref.kind,
        path: ref.path,
        sha256: ref.sha256,
        width: ref.width,
        height: ref.height,
      },
    };
  }
  return { pixels: "unverified" };
}

function deriveExample({ root, cli, spec, committedManifest, index, findings, notes }) {
  const entry = spec.entry;
  const repoValidation = run(cli, ["validate", entry, "--json"], root);
  let dependencies = [];
  if (repoValidation.exit !== 0) {
    findings.push(
      `example ${spec.id}: source validate failed: ${firstLine(repoValidation.stderr || repoValidation.stdout)}`,
    );
  } else {
    try {
      const json = JSON.parse(repoValidation.stdout);
      dependencies = json.dependencies ?? [];
      if (json.status !== "ok") findings.push(`example ${spec.id}: source validate status ${json.status}`);
    } catch {
      findings.push(`example ${spec.id}: source validate did not return JSON`);
    }
  }

  const sources = new Set([entry]);
  for (const dependency of dependencies) {
    const resolved = resolveLocalDependency(entry, dependency.path, root);
    if (!resolved) {
      findings.push(`example ${spec.id}: dependency path ${JSON.stringify(dependency.path)} is not local`);
      continue;
    }
    if (!existsSync(path.join(root, resolved))) {
      findings.push(`example ${spec.id}: missing transitive asset: ${resolved}`);
    }
    sources.add(resolved);
  }
  // Reviewed local files the compiler records no dependency for (for example
  // the WAT source of an embedded WASM data module that is never executed).
  for (const extra of spec.extraFiles ?? []) {
    if (!existsSync(path.join(root, extra))) {
      findings.push(`example ${spec.id}: missing local file: ${extra}`);
    }
    sources.add(extra);
  }
  const fileSources = [...sources].sort();

  const files = [];
  for (const source of fileSources) {
    const abs = path.join(root, source);
    if (!existsSync(abs)) {
      continue;
    }
    const stat = lstatSync(abs);
    if (stat.isSymbolicLink()) {
      findings.push(`symlink: ${source}`);
      continue;
    }
    const bytes = readFileSync(abs);
    files.push({ source, path: source, bytes: bytes.length, sha256: sha256(bytes) });
  }

  const tmp = mkdtempSync(path.join(os.tmpdir(), "pngine-content-pull-"));
  try {
    for (const file of files) {
      const destination = path.join(tmp, file.path);
      mkdirSync(path.dirname(destination), { recursive: true });
      copyFileSync(path.join(root, file.source), destination);
    }

    const targets = SURFACES.flatMap((surface) => ["--target", surface]);
    const validated = run(cli, ["validate", entry, ...targets, "--json"], tmp);
    let validation = null;
    try {
      validation = JSON.parse(validated.stdout);
    } catch {
      findings.push(
        `example ${spec.id}: validate from pulled destination did not return JSON: ` +
          firstLine(validated.stderr || validated.stdout),
      );
    }
    if (validation && validation.status !== "ok") {
      findings.push(`example ${spec.id}: validate from pulled destination status ${validation.status}`);
    }
    if (validation && (validation.diagnostics?.length ?? 0) !== 0) {
      findings.push(
        `example ${spec.id}: validate from pulled destination has ${validation.diagnostics.length} diagnostic(s)`,
      );
    }

    const capabilities = {};
    for (const surface of SURFACES) {
      const verdict = validation?.targets?.find((target) => target.name === surface);
      if (!verdict) {
        findings.push(`example ${spec.id}: no target verdict for ${surface}`);
        capabilities[surface] = { supported: false, refusals: [] };
        continue;
      }
      const refusals = [
        ...new Set((verdict.refusals ?? []).map((refusal) => refusal.message).filter(Boolean)),
      ];
      capabilities[surface] = { supported: verdict.supported === true, refusals };
    }

    const payloadPath = path.join(tmp, "payload.pngb");
    const compiled = run(cli, ["compile", entry, "-o", payloadPath], tmp);
    let compile = null;
    if (compiled.exit !== 0 || !existsSync(payloadPath)) {
      findings.push(
        `example ${spec.id}: compile from pulled destination failed: ${firstLine(compiled.stderr || compiled.stdout)}`,
      );
    } else {
      const payload = readFileSync(payloadPath);
      compile = { status: "ok", bytes: payload.length, sha256: sha256(payload) };
    }

    const typesPath = path.join(tmp, "types.ts");
    const typed = run(cli, ["types", entry, "-o", typesPath, "--json"], tmp);
    let typesSummary = null;
    try {
      typesSummary = JSON.parse(typed.stdout);
    } catch {
      findings.push(`example ${spec.id}: types from pulled destination did not return JSON`);
    }
    if (typed.exit !== 0) {
      findings.push(`example ${spec.id}: types from pulled destination failed: ${firstLine(typed.stderr)}`);
    }
    const declaration = existsSync(typesPath) ? readFileSync(typesPath, "utf8") : "";
    const uniformNames = parseUniformNames(declaration);
    const controlNames = [...(validation?.uniformIdentity?.controls ?? [])].sort();

    const inspected = run(cli, ["inspect", entry, "--json"], tmp);
    let inspect = null;
    try {
      inspect = JSON.parse(inspected.stdout);
    } catch {
      findings.push(`example ${spec.id}: inspect from pulled destination did not return JSON`);
    }
    if (inspected.exit !== 0) {
      findings.push(`example ${spec.id}: inspect from pulled destination failed: ${firstLine(inspected.stderr)}`);
    }
    const shaders = inspect?.wgsl_shaders ?? [];
    const entryPoints = shaders.reduce((total, shader) => total + (shader.entry_points?.length ?? 0), 0);
    const traceAvailable =
      inspect !== null &&
      inspect.device !== "none" &&
      Array.isArray(inspect.initialization?.commands) &&
      Array.isArray(inspect.first_frame?.commands);
    let pipelines;
    if (traceAvailable) {
      const commands = [
        ...inspect.initialization.commands,
        ...inspect.first_frame.commands,
      ];
      pipelines = commands.filter(
        (command) => command.cmd === "create_render_pipeline" || command.cmd === "create_compute_pipeline",
      ).length;
    } else {
      pipelines =
        committedManifest?.examples?.find((example) => example.id === spec.id)?.derived?.pipelines ?? 0;
      notes.push(
        `SKIP example ${spec.id}: pipelines accepted from the committed manifest (inspect device ${inspect?.device ?? "unavailable"})`,
      );
    }

    return {
      id: spec.id,
      summary: spec.summary,
      topics: [...spec.topics].sort(),
      entry,
      capabilities,
      license: spec.license,
      provenance: spec.provenance,
      notices: [...spec.notices],
      verification: referenceForExample(spec.id, committedManifest, index),
      derived: {
        validate: {
          status: validation?.status === "ok" ? "ok" : "failed",
          diagnostics: validation?.diagnostics?.length ?? 0,
        },
        compile: compile ?? { status: "failed", bytes: 0, sha256: "0".repeat(64) },
        entryPoints,
        pipelines,
        shaders: shaders.length,
        uniforms: { count: typesSummary?.uniforms ?? 0, names: uniformNames },
        controls: { count: typesSummary?.controls ?? 0, names: controlNames },
      },
      files,
    };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

export function deriveManifest({ root = ROOT, cli = path.join(ROOT, "zig-out/bin/pngine"), committedManifest = null }) {
  const findings = [];
  const notes = [];
  const pkg = packageJson(root);
  const cliPath = path.isAbsolute(cli) ? cli : path.join(root, cli);
  if (!existsSync(cliPath)) {
    return {
      manifest: null,
      findings: [`CLI: no executable at ${cliPath}`],
      notes,
    };
  }
  const version = cliVersion(cliPath);
  if (version.exit !== 0 || !version.version) {
    findings.push(`CLI version did not report a version: ${version.combined || `exit ${version.exit}`}`);
  }
  const index = planIndex(root);

  const docs = [];
  for (const spec of DOC_SPECS) {
    const abs = path.join(root, spec.source);
    if (!existsSync(abs)) {
      findings.push(`source: ${spec.source}: missing`);
      continue;
    }
    if (lstatSync(abs).isSymbolicLink()) {
      findings.push(`symlink: ${spec.source}`);
      continue;
    }
    const bytes = readFileSync(abs);
    docs.push({
      source: spec.source,
      path: spec.path,
      title: spec.title,
      topics: [...spec.topics].sort(),
      bytes: bytes.length,
      sha256: sha256(bytes),
    });
  }

  const examples = [];
  for (const spec of EXAMPLE_SPECS) {
    examples.push(
      deriveExample({ root, cli: cliPath, spec, committedManifest, index, findings, notes }),
    );
  }

  const manifest = {
    schema: SCHEMA,
    name: pkg.name,
    version: pkg.version,
    docs,
    examples,
  };

  const manifestText = canonicalManifestText(manifest);
  for (const finding of validateManifest(manifest)) findings.push(`generated manifest: ${finding}`);
  const budgets = budgetFindings({
    docsBytes: docs.reduce((total, doc) => total + doc.bytes, 0),
    examplesBytes: examples.reduce(
      (total, example) => total + example.files.reduce((sum, file) => sum + file.bytes, 0),
      0,
    ),
    manifestBytes: Buffer.byteLength(manifestText),
  });
  findings.push(...budgets);

  return { manifest, findings, notes };
}

function budgetFindings({ docsBytes, examplesBytes, manifestBytes }) {
  const findings = [];
  if (docsBytes > LIMITS.docsBytes) {
    findings.push(`budget: packaged docs are ${docsBytes} bytes, cap ${LIMITS.docsBytes}`);
  }
  if (examplesBytes > LIMITS.examplesBytes) {
    findings.push(`budget: curated example content is ${examplesBytes} bytes, cap ${LIMITS.examplesBytes}`);
  }
  if (manifestBytes > LIMITS.manifestBytes) {
    findings.push(`budget: content-manifest.json is ${manifestBytes} bytes, cap ${LIMITS.manifestBytes}`);
  }
  const total = docsBytes + examplesBytes + manifestBytes;
  if (total > LIMITS.totalBytes) {
    findings.push(`budget: total added raw content is ${total} bytes, cap ${LIMITS.totalBytes}`);
  }
  return findings;
}

// ============================================================================
// Plan-15 metadata comparison (derived evidence; skipped without docs/plans)
// ============================================================================

function refusalMessages(capability) {
  return [...new Set(capability?.refusals ?? [])].sort();
}

function comparePlanMetadata({ root, manifest, findings }) {
  const file = path.join(root, PLAN_INDEX);
  if (!existsSync(file)) return false;
  let index;
  try {
    index = JSON.parse(readFileSync(file, "utf8"));
  } catch (error) {
    findings.push(`plan-15 metadata: ${PLAN_INDEX} is not JSON: ${error.message}`);
    return true;
  }
  for (const example of manifest.examples) {
    const record = index.documents?.find((doc) => doc.slug === example.id);
    if (!record) {
      findings.push(`plan-15 metadata: ${example.id}: no record in ${PLAN_INDEX}`);
      continue;
    }
    const entry = example.files.find((fileEntry) => fileEntry.path === example.entry);
    const checks = [
      ["sourceBytes", record.sourceBytes, entry?.bytes],
      ["payloadBytes", record.payloadBytes, example.derived.compile.bytes],
      ["payloadSha256", record.payloadSha256, example.derived.compile.sha256],
      ["entryPoints", record.entryPoints?.length, example.derived.entryPoints],
      ["pipelines", record.pipelineCount, example.derived.pipelines],
      ["shaders", record.shaderCount, example.derived.shaders],
      ["uniforms", record.uniforms?.count, example.derived.uniforms.count],
      ["controls", record.controls?.count, example.derived.controls.count],
    ];
    for (const [field, planValue, manifestValue] of checks) {
      if (planValue !== manifestValue) {
        findings.push(
          `plan-15 metadata: ${example.id}.${field}: committed ${manifestValue} != plan-15 ${planValue}`,
        );
      }
    }
    for (const surface of SURFACES) {
      const planSurface = record.capabilities?.[surface];
      const manifestSurface = example.capabilities[surface];
      if ((planSurface?.supported === true) !== manifestSurface.supported) {
        findings.push(
          `plan-15 metadata: ${example.id}.capabilities.${surface}.supported: ` +
            `committed ${manifestSurface.supported} != plan-15 ${planSurface?.supported === true}`,
        );
      }
      const planRefusals = refusalMessages(planSurface);
      const manifestRefusals = refusalMessages(manifestSurface);
      if (JSON.stringify(planRefusals) !== JSON.stringify(manifestRefusals)) {
        findings.push(
          `plan-15 metadata: ${example.id}.capabilities.${surface}.refusals differ from plan-15`,
        );
      }
    }
    const thumbnail = record.thumbnail;
    const reference = example.verification.reference;
    if (thumbnail?.state === "committed" && thumbnail.path?.startsWith(SNAPSHOT_DIR + "/")) {
      if (!reference) {
        findings.push(`plan-15 metadata: ${example.id}.verification.reference: plan-15 has ${thumbnail.path}`);
      } else {
        for (const field of ["kind", "path", "sha256", "width", "height"]) {
          if (reference[field] !== thumbnail[field]) {
            findings.push(
              `plan-15 metadata: ${example.id}.verification.reference.${field}: ` +
                `committed ${reference[field]} != plan-15 ${thumbnail[field]}`,
            );
          }
        }
      }
    } else if (reference) {
      findings.push(
        `plan-15 metadata: ${example.id}.verification.reference: plan-15 has no committed render snapshot`,
      );
    }
  }
  return true;
}

// ============================================================================
// The check
// ============================================================================

function compareDocs(expected, actual, findings) {
  const expectedByPath = new Map(expected.map((doc) => [doc.path, doc]));
  const actualByPath = new Map(actual.map((doc) => [doc.path, doc]));
  for (const [docPath] of expectedByPath) {
    if (!actualByPath.has(docPath)) findings.push(`manifest docs: missing ${docPath}`);
  }
  for (const [docPath] of actualByPath) {
    if (!expectedByPath.has(docPath)) findings.push(`manifest docs: unexpected ${docPath}`);
  }
  for (const [docPath, expectedDoc] of expectedByPath) {
    const actualDoc = actualByPath.get(docPath);
    if (!actualDoc) continue;
    for (const field of DOC_FIELDS) {
      if (JSON.stringify(expectedDoc[field]) !== JSON.stringify(actualDoc[field])) {
        findings.push(
          `manifest docs[${docPath}].${field}: committed ${JSON.stringify(actualDoc[field])} != derived ${JSON.stringify(expectedDoc[field])}`,
        );
      }
    }
  }
}

function compareExamples(expected, actual, findings) {
  const expectedById = new Map(expected.map((example) => [example.id, example]));
  const actualById = new Map(actual.map((example) => [example.id, example]));
  for (const [id] of expectedById) {
    if (!actualById.has(id)) findings.push(`manifest examples: missing ${id}`);
  }
  for (const [id] of actualById) {
    if (!expectedById.has(id)) findings.push(`manifest examples: unexpected ${id}`);
  }
  for (const [id, expectedExample] of expectedById) {
    const actualExample = actualById.get(id);
    if (!actualExample) continue;
    for (const field of ["summary", "topics", "entry", "capabilities", "license", "provenance", "notices", "verification", "derived"]) {
      if (JSON.stringify(expectedExample[field]) !== JSON.stringify(actualExample[field])) {
        if (field === "derived") {
          for (const key of DERIVED_FIELDS) {
            if (JSON.stringify(expectedExample.derived[key]) !== JSON.stringify(actualExample.derived[key])) {
              findings.push(
                `manifest examples[${id}].derived.${key}: committed ${JSON.stringify(actualExample.derived[key])} != derived ${JSON.stringify(expectedExample.derived[key])}`,
              );
            }
          }
        } else {
          findings.push(
            `manifest examples[${id}].${field}: committed ${JSON.stringify(actualExample[field])} != derived ${JSON.stringify(expectedExample[field])}`,
          );
        }
      }
    }
    const expectedFiles = new Map(expectedExample.files.map((file) => [file.path, file]));
    const actualFiles = new Map((actualExample.files ?? []).map((file) => [file.path, file]));
    for (const [filePath] of expectedFiles) {
      if (!actualFiles.has(filePath)) findings.push(`manifest examples[${id}].files: missing ${filePath}`);
    }
    for (const [filePath] of actualFiles) {
      if (!expectedFiles.has(filePath)) findings.push(`manifest examples[${id}].files: unexpected ${filePath}`);
    }
    for (const [filePath, expectedFile] of expectedFiles) {
      const actualFile = actualFiles.get(filePath);
      if (!actualFile) continue;
      for (const field of FILE_FIELDS) {
        if (JSON.stringify(expectedFile[field]) !== JSON.stringify(actualFile[field])) {
          findings.push(
            `manifest examples[${id}].files[${filePath}].${field}: committed ${JSON.stringify(actualFile[field])} != derived ${JSON.stringify(expectedFile[field])}`,
          );
        }
      }
    }
  }
}

function coverageOf(packagePath, files) {
  return files.some((entry) => {
    if (entry.endsWith("/")) return packagePath === entry.slice(0, -1) || packagePath.startsWith(entry);
    return packagePath === entry;
  });
}

export function checkPackageContent({ root = ROOT, cli = path.join(ROOT, "zig-out/bin/pngine"), manifestPath = null } = {}) {
  const findings = [];
  const notes = [];
  const pkg = packageJson(root);
  const file = manifestPath ?? path.join(root, MANIFEST_REL);
  if (!existsSync(file)) {
    return { findings: [`manifest: ${rel(root, file)} is missing`], notes, manifest: null };
  }
  if (lstatSync(file).isSymbolicLink()) {
    return { findings: [`symlink: ${rel(root, file)}`], notes, manifest: null };
  }
  const text = readFileSync(file, "utf8");
  const parsed = parseManifestText(text);
  if (parsed.findings.length > 0) return { findings: parsed.findings, notes, manifest: null };
  const manifest = parsed.value;

  const shape = validateManifest(manifest);
  if (shape.length > 0) return { findings: shape, notes, manifest };

  if (text !== canonicalManifestText(manifest)) {
    findings.push("manifest: not canonical JSON (run node npm/pngine/scripts/package-content.mjs)");
  }

  // Version: package is the source of truth; the manifest and the built CLI
  // must both agree with it.
  if (manifest.version !== pkg.version) {
    findings.push(`manifest version ${manifest.version} != package version ${pkg.version}`);
  }
  const cliPath = path.isAbsolute(cli) ? cli : path.join(root, cli);
  if (!existsSync(cliPath)) {
    findings.push(`CLI: no executable at ${cliPath}`);
  } else {
    const version = cliVersion(cliPath);
    if (version.exit !== 0 || !version.version) {
      findings.push(`CLI version did not report a version: ${version.combined || `exit ${version.exit}`}`);
    } else if (version.version !== pkg.version) {
      findings.push(`CLI version ${version.version} != package version ${pkg.version}`);
    }
    if (version.version && manifest.version !== version.version) {
      findings.push(`manifest version ${manifest.version} != CLI version ${version.version}`);
    }
  }

  // The four approved files[] additions, and a coverage check for every
  // staged content path.
  const packageFiles = Array.isArray(pkg.files) ? pkg.files : [];
  for (const required of PACKAGE_FILES) {
    if (!packageFiles.includes(required)) findings.push(`package files[] missing ${JSON.stringify(required)}`);
  }

  // Re-derive the metadata BEFORE the tree comparison. A manifest that dropped
  // a transitive file then fails as "manifest ... files: missing <path>", not
  // merely as the extra staged copy that remains on disk.
  const derived = deriveManifest({ root, cli: cliPath, committedManifest: manifest });
  findings.push(...derived.findings);
  notes.push(...derived.notes);
  if (derived.manifest) {
    compareDocs(derived.manifest.docs, manifest.docs, findings);
    compareExamples(derived.manifest.examples, manifest.examples, findings);
  }

  const docPaths = new Set(manifest.docs.map((doc) => doc.path));
  const examplePaths = new Set(
    manifest.examples.flatMap((example) => example.files.map((entry) => entry.path)),
  );
  const expectedStaged = new Set([...docPaths, ...examplePaths]);
  const stagedFindings = [];
  const staged = [
    ...walkFiles(root, "npm/pngine/docs", [], stagedFindings),
    ...walkFiles(root, "npm/pngine/examples", [], stagedFindings),
  ];
  if (existsSync(path.join(root, "npm/pngine/llms.txt"))) staged.push("npm/pngine/llms.txt");
  findings.push(...stagedFindings.map((finding) => finding.replace(/^symlink: npm\/pngine\//, "symlink: ")));
  for (const stagedPath of staged) {
    const packagePath = stagedPath.replace(/^npm\/pngine\//, "");
    if (!expectedStaged.has(packagePath)) findings.push(`extra staged file: ${packagePath}`);
    if (!coverageOf(packagePath, packageFiles)) {
      findings.push(`package files[] does not cover: ${packagePath}`);
    }
  }

  const patterns = mirrorPatterns(root);
  if (!patterns) notes.push("note: .mirrorignore is absent (release cut); no source can be held back here.");

  const sourceFiles = [
    ...manifest.docs.map((doc) => ({ source: doc.source, path: doc.path, bytes: doc.bytes, sha256: doc.sha256 })),
    ...manifest.examples.flatMap((example) =>
      example.files.map((entry) => ({ source: entry.source, path: entry.path, bytes: entry.bytes, sha256: entry.sha256 })),
    ),
  ];
  let docsBytes = 0;
  let examplesBytes = 0;
  for (const item of sourceFiles) {
    const stagedRel = `npm/pngine/${item.path}`;
    const sourceStat = lstatFile(root, item.source, "source", findings);
    const stagedStat = lstatFile(root, stagedRel, "staged", findings, item.path);
    if (patterns) {
      const pattern = heldBackBy(item.source, patterns);
      if (pattern) findings.push(`mirrorignore: ${item.source} is held back by ${pattern}`);
    }
    if (!sourceStat || !stagedStat) continue;
    const sourceBytes = readFileSync(path.join(root, item.source));
    const stagedBytes = readFileSync(path.join(root, stagedRel));
    if (!sourceBytes.equals(stagedBytes)) {
      findings.push(
        `source / staged mismatch: ${item.source} (source ${sha256(sourceBytes)} != staged ${sha256(stagedBytes)})`,
      );
    }
    if (stagedBytes.length !== item.bytes) {
      findings.push(`bytes: ${item.path}: manifest ${item.bytes} != actual ${stagedBytes.length}`);
    }
    const actualHash = sha256(stagedBytes);
    if (actualHash !== item.sha256) {
      findings.push(`sha256: ${item.path}: manifest ${item.sha256} != actual ${actualHash}`);
    }
    if (docPaths.has(item.path)) docsBytes += stagedBytes.length;
    else examplesBytes += stagedBytes.length;
  }
  const manifestBytes = Buffer.byteLength(text);
  findings.push(...budgetFindings({ docsBytes, examplesBytes, manifestBytes }));

  if (comparePlanMetadata({ root, manifest: derived.manifest ?? manifest, findings })) {
    // present and compared
  } else {
    notes.push("SKIP plan-15 metadata comparison: docs/plans is absent (release cut); committed values accepted.");
  }

  if (!existsSync(path.join(root, "tests"))) {
    notes.push("SKIP render reference check: tests/ is absent (release cut); committed values accepted.");
  } else {
    for (const example of (derived.manifest ?? manifest).examples) {
      const ref = example.verification.reference;
      if (!ref) continue;
      const abs = path.join(root, ref.path);
      if (!existsSync(abs)) {
        findings.push(`reference ${example.id}: ${ref.path}: missing`);
        continue;
      }
      if (lstatSync(abs).isSymbolicLink()) {
        findings.push(`symlink: ${ref.path}`);
        continue;
      }
      const info = readPngInfo(abs);
      if (!info) {
        findings.push(`reference ${example.id}: ${ref.path}: not a PNG`);
        continue;
      }
      if (info.sha256 !== ref.sha256) {
        findings.push(`reference ${example.id}: ${ref.path} sha256: manifest ${ref.sha256} != actual ${info.sha256}`);
      }
      if (info.width !== ref.width || info.height !== ref.height) {
        findings.push(
          `reference ${example.id}: ${ref.path} dimensions: manifest ${ref.width}x${ref.height} != actual ${info.width}x${info.height}`,
        );
      }
    }
  }

  return { findings, notes, manifest: derived.manifest ?? manifest };
}

// ============================================================================
// Staging
// ============================================================================

export function stagePackageContent({ root = ROOT, cli = path.join(ROOT, "zig-out/bin/pngine") } = {}) {
  const committedPath = path.join(root, MANIFEST_REL);
  const committed = existsSync(committedPath)
    ? parseManifestText(readFileSync(committedPath, "utf8")).value
    : null;
  const derived = deriveManifest({ root, cli, committedManifest: committed });
  if (derived.findings.length > 0) {
    return { findings: derived.findings, notes: derived.notes, written: [], removed: [], manifest: null };
  }
  const manifest = derived.manifest;
  const expected = new Map();
  for (const doc of manifest.docs) expected.set(doc.path, doc.source);
  for (const example of manifest.examples) {
    for (const file of example.files) expected.set(file.path, file.source);
  }

  const written = [];
  for (const [packagePath, source] of expected) {
    const destination = path.join(root, "npm/pngine", packagePath);
    mkdirSync(path.dirname(destination), { recursive: true });
    copyFileSync(path.join(root, source), destination);
    written.push(`npm/pngine/${packagePath}`);
  }
  writeFileSync(committedPath, canonicalManifestText(manifest));
  written.push(`npm/pngine/${MANIFEST_PATH}`);

  const removed = [];
  const sweepFindings = [];
  const staged = [
    ...walkFiles(root, "npm/pngine/docs", [], sweepFindings),
    ...walkFiles(root, "npm/pngine/examples", [], sweepFindings),
  ];
  if (existsSync(path.join(root, "npm/pngine/llms.txt"))) staged.push("npm/pngine/llms.txt");
  for (const stagedPath of staged) {
    const packagePath = stagedPath.replace(/^npm\/pngine\//, "");
    if (expected.has(packagePath)) continue;
    rmSync(path.join(root, stagedPath), { force: true });
    removed.push(stagedPath);
  }
  for (const finding of sweepFindings) derived.findings.push(finding);

  return {
    findings: derived.findings,
    notes: derived.notes,
    written,
    removed,
    manifest,
  };
}

// ============================================================================
// CLI
// ============================================================================

function hostBinary(root) {
  const binary = process.platform === "win32" ? "pngine.exe" : "pngine";
  return path.join(root, `npm/pngine-${process.platform}-${process.arch}/bin/${binary}`);
}

function usage(message) {
  if (message) console.error(`package-content: ${message}`);
  console.error(
    "usage: node npm/pngine/scripts/package-content.mjs [--check] [--cli <path> | --host-binary]",
  );
  process.exit(2);
}

function main() {
  let check = false;
  let cli = path.join(ROOT, "zig-out/bin/pngine");
  let useHost = false;
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--check") {
      check = true;
    } else if (arg === "--cli") {
      cli = argv[++i];
      if (!cli) usage("--cli needs a path");
    } else if (arg === "--host-binary") {
      useHost = true;
    } else {
      usage(`unknown argument ${arg}`);
    }
  }
  if (useHost) {
    cli = hostBinary(ROOT);
    if (!existsSync(cli)) {
      console.error(
        `package-content: staged host binary is missing: ${rel(ROOT, cli)}\n` +
          "run ./npm/publish.sh --prepare (or zig build npm + prepare-publish.sh) first",
      );
      process.exit(2);
    }
  }

  if (check) {
    const result = checkPackageContent({ root: ROOT, cli });
    for (const note of result.notes) console.log(`package-content: ${note}`);
    if (result.findings.length > 0) {
      console.error(`package-content: ${result.findings.length} problem(s):`);
      for (const finding of result.findings) console.error(`  - ${finding}`);
      process.exit(1);
    }
    const manifest = result.manifest;
    console.log(
      `package-content: OK — ${manifest.docs.length} docs, ${manifest.examples.length} examples, ` +
        `${manifest.examples.reduce((total, example) => total + example.files.length, 0)} example files at ${manifest.version}`,
    );
    process.exit(0);
  }

  const result = stagePackageContent({ root: ROOT, cli });
  for (const note of result.notes) console.log(`package-content: ${note}`);
  if (result.findings.length > 0) {
    console.error(`package-content: cannot stage, ${result.findings.length} problem(s):`);
    for (const finding of result.findings) console.error(`  - ${finding}`);
    process.exit(1);
  }
  for (const written of result.written) console.log(`  staged ${written}`);
  for (const removed of result.removed) console.log(`  removed ${removed}`);
  console.log(
    `package-content: staged ${result.manifest.docs.length} docs and ${result.manifest.examples.length} examples at ${result.manifest.version}`,
  );
  process.exit(0);
}

// Compared as the files they name: node resolves a main module's symbolic
// links before `import.meta.url` is formed, and `process.argv[1]` stays as typed.
if (process.argv[1]) {
  try {
    if (realpathSync(path.resolve(process.argv[1])) === fileURLToPath(import.meta.url)) main();
  } catch {
    // A first argument that names no file is not this script.
  }
}
