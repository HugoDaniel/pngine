#!/usr/bin/env node
/**
 * VGPU-15 Task 1 — measure what a gallery entry can honestly show today.
 *
 *   node scripts/measure-gallery-facts.mjs --regen --cli zig-out/bin/pngine
 *   node scripts/measure-gallery-facts.mjs --check --cli zig-out/bin/pngine
 *   node scripts/measure-gallery-facts.mjs --print
 *
 * This is a MEASUREMENT, not the gallery. For every valid `examples/**\/*.sjon`
 * (the authoring corpus: `examples/invalid/` is the negative corpus and is
 * counted separately) it runs the freshly built CLI and records:
 *
 *   - source bytes, plain PNGB bytes, embedded-executor PNGB bytes and the
 *     executor delta, plus the executor variant the compiler chose;
 *   - whether it compiles, and the `validate --target` verdict for the nine
 *     surfaces the plan names (viewer, dev, core, mini, html, play, inspect,
 *     native, node);
 *   - the reflected uniforms from the generated `.types.ts` joined to
 *     `types --json`'s counts, the declared controls and their authored
 *     defaults (the only CLI surface that prints defaults is `inspect`);
 *   - the entry points and instantiated pipeline count from `inspect --json`;
 *   - whether a plain payload carries an executor, and what embedding one costs.
 *
 * It then measures the thumbnail question by trying the available paths:
 * `--frame` on this build, the committed native render snapshots, the committed
 * site sample posters, and every committed PNG that carries a `pNGb` payload.
 * The browser/SwiftShader probe is a manual observation recorded in the task
 * report; it is not re-run by this generator because it needs a running Vite
 * server and Playwright.
 *
 * `--regen` rewrites `docs/plans/vgpu/15-gallery-facts.md`; `--check` measures
 * again and fails on the first changed byte. The table is deterministic: no
 * timings, no temporary paths, no host name. A known-count assertion pins the
 * valid corpus at 230, so a document cannot disappear without a reviewed edit
 * here and a regenerated table.
 *
 * Dependency-free: Node built-ins only. Every compile/types output goes to a
 * fresh temporary directory, never beside the examples.
 */

import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const ROOT = path.resolve(HERE, "..");
export const ARTIFACT_PATH = path.join(ROOT, "docs/plans/vgpu/15-gallery-facts.md");
export const INDEX_PATH = path.join(ROOT, "docs/plans/vgpu/15-gallery-index.json");
export const PAGE_PATH = path.join(ROOT, "tools/gallery/gallery.html");
export const SCHEMA = "pngine-gallery-facts-v1";
export const INDEX_SCHEMA = "pngine-gallery-index-v1";

/**
 * The live valid-corpus count at the commit this measurement was written for.
 * `buildReport` refuses any other count, in `--regen` as well as `--check`, so
 * deleting a document (or adding one) fails until this number and the table
 * are reviewed together.
 */
export const KNOWN_VALID_DOCUMENTS = 230;

/**
 * The live thumbnail-coverage count at the commit this index was written for:
 * 56 valid documents have a committed native render snapshot in
 * `tests/zig/render/snapshots/`, 23 have a committed site sample poster in
 * `site/src/samples/`, and 3 documents have both. 56 + 23 - 3 = 76 distinct
 * documents with a real, committed image. The Task 2 brief's "56" is the
 * snapshot-only count; the index measures the union the brief asks for. Like
 * KNOWN_VALID_DOCUMENTS, `--regen`/`--check` refuse any other count so an image
 * cannot quietly disappear without a reviewed edit and a regenerated index.
 */
export const KNOWN_THUMBNAIL_DOCUMENTS = 76;

/** The nine surfaces the VGPU-15 brief names, in verdict order. */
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

/** The eight things plan 15 wants to show. The gap-table order is this order. */
export const GAP_NEEDS = Object.freeze([
  "live playback",
  "source WGSL",
  "assembled WGSL",
  "capabilities",
  "size",
  "reflected controls",
  "thumbnail",
  "provenance/licence",
]);

const DEFAULT_CLI = path.join(ROOT, "zig-out/bin/pngine");
const DEFAULT_EXECUTORS = path.join(ROOT, "zig-out/executors");
const SNAPSHOT_DIR = "tests/zig/render/snapshots";
const SITE_SAMPLE_DIR = "site/src/samples";
const COVERAGE_PATH = "tests/zig/render/coverage.txt";
const SITE_BUILD_SCRIPT = "site/scripts/build-samples.sh";
const REPRESENTATIVE = "examples/simple_triangle.sjon";
const FRAGMENT_REPRESENTATIVE = "examples/pass_fbm_noise_fragments.sjon";

const fail = (message) => {
  throw new Error(message);
};

// ============================================================================
// CLI plumbing
// ============================================================================

function run(cli, args, cwd, timeout = 120_000) {
  const result = spawnSync(cli, args, {
    cwd,
    encoding: "utf8",
    timeout,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.error) fail(`running ${cli} ${args.join(" ")}: ${result.error.message}`);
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
    fail(`${what}: expected JSON on stdout, got: ${text.slice(0, 400)}`);
  }
}

function firstLine(text) {
  return (
    text
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find((line) => line.length > 0) ?? ""
  );
}

function slugOf(document) {
  return document.replace(/^examples\//, "").replace(/[/.]+/g, "__");
}

// ============================================================================
// SJON reader (only enough to find authored (control …) forms)
// ============================================================================

function tokenize(source) {
  const tokens = [];
  const n = source.length;
  let i = 0;
  while (i < n) {
    const c = source[i];
    if (c === ";") {
      while (i < n && source[i] !== "\n") i += 1;
      continue;
    }
    if (c === " " || c === "\t" || c === "\r" || c === "\n") {
      i += 1;
      continue;
    }
    if (c === "(" || c === ")" || c === "[" || c === "]") {
      tokens.push({ kind: c, text: c });
      i += 1;
      continue;
    }
    if (c === '"') {
      const start = i;
      const triple = source.startsWith('"""', i);
      i += triple ? 3 : 1;
      while (i < n) {
        if (triple) {
          if (source.startsWith('"""', i)) {
            i += 3;
            break;
          }
        } else if (source[i] === '"') {
          i += 1;
          break;
        }
        i += source[i] === "\\" && i + 1 < n ? 2 : 1;
      }
      tokens.push({ kind: "string", text: source.slice(start, i) });
      continue;
    }
    const start = i;
    while (i < n && !" \t\r\n()[];\"".includes(source[i])) i += 1;
    tokens.push({ kind: "atom", text: source.slice(start, i) });
  }
  return tokens;
}

function parseForms(source) {
  const tokens = tokenize(source);
  let at = 0;
  const parse = () => {
    const token = tokens[at];
    if (!token) fail("unexpected end of input");
    at += 1;
    if (token.kind === "(") {
      const form = { kind: "form", head: null, items: [] };
      while (at < tokens.length && tokens[at].kind !== ")") form.items.push(parse());
      if (at >= tokens.length) fail("unclosed form");
      at += 1;
      if (form.items[0]?.kind === "atom") form.head = form.items[0].text;
      return form;
    }
    if (token.kind === "[") {
      const vector = { kind: "vector", items: [] };
      while (at < tokens.length && tokens[at].kind !== "]") vector.items.push(parse());
      if (at >= tokens.length) fail("unclosed vector");
      at += 1;
      return vector;
    }
    if (token.kind === ")" || token.kind === "]") fail(`unexpected ${token.text}`);
    return { kind: token.kind, text: token.text };
  };
  const forms = [];
  while (at < tokens.length) {
    const node = parse();
    if (node.kind === "form") forms.push(node);
  }
  return forms;
}

const atomText = (node) => (node?.kind === "atom" ? node.text : null);

function keyNode(form, key) {
  for (let i = 1; i < form.items.length; i += 1) {
    if (form.items[i]?.kind === "atom" && form.items[i].text === key) return form.items[i + 1] ?? null;
  }
  return null;
}

function walkForms(node, visit) {
  if (!node) return;
  if (node.kind !== "form") {
    if (node.items) for (const item of node.items) walkForms(item, visit);
    return;
  }
  visit(node);
  for (const item of node.items) walkForms(item, visit);
}

function declaredControlNames(source) {
  const names = [];
  for (const form of parseForms(source)) {
    walkForms(form, (node) => {
      if (node.head !== "control") return;
      const name = atomText(keyNode(node, ":name"));
      if (name) names.push(name);
    });
  }
  return names;
}

/**
 * The source-WGSL forms a document actually declares. `shader-module`, `wgsl`
 * and `pass` all carry authored WGSL either inline (`:code`, a string token) or
 * in a file (`:file`, which also appears in `validate --json` dependencies with
 * kind "wgsl"). A texture-only document declares none.
 */
const WGSL_HEADS = new Set(["shader-module", "wgsl", "pass"]);

function declaredWgslForms(source) {
  const forms = [];
  for (const form of parseForms(source)) {
    walkForms(form, (node) => {
      if (!WGSL_HEADS.has(node.head)) return;
      const code = keyNode(node, ":code");
      const file = keyNode(node, ":file");
      if (code?.kind !== "string" && !file) return;
      forms.push({
        head: node.head,
        name: atomText(keyNode(node, ":name")),
        kind: file ? "file" : "code",
      });
    });
  }
  return forms;
}

// ============================================================================
// Corpus and PNG facts
// ============================================================================

function walkFiles(dir, predicate, out = []) {
  if (!existsSync(dir)) return out;
  for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkFiles(full, predicate, out);
    else if (predicate(entry.name)) out.push(full);
  }
  return out;
}

function toRel(root, full) {
  return path.relative(root, full).split(path.sep).join("/");
}

function validDocuments(root) {
  const examples = path.join(root, "examples");
  if (!existsSync(examples)) fail(`no examples/ directory under ${root}`);
  return walkFiles(examples, (name) => name.endsWith(".sjon"))
    .map((full) => toRel(root, full))
    .filter((document) => !document.startsWith("examples/invalid/"))
    .sort();
}

function invalidDocuments(root) {
  return walkFiles(path.join(root, "examples"), (name) => name.endsWith(".sjon"))
    .map((full) => toRel(root, full))
    .filter((document) => document.startsWith("examples/invalid/"))
    .sort();
}

function pngInfo(root, relative) {
  const full = path.join(root, relative);
  const bytes = readFileSync(full);
  if (bytes.length < 24 || bytes.toString("latin1", 1, 4) !== "PNG") return null;
  return {
    path: relative,
    width: bytes.readUInt32BE(16),
    height: bytes.readUInt32BE(20),
    bytes: bytes.length,
    sha256: createHash("sha256").update(bytes).digest("hex"),
    hasPayload: bytes.includes(Buffer.from("pNGb")) || bytes.includes(Buffer.from("pNGx")),
  };
}

function committedPngs(root) {
  // `git ls-files` keeps the scan on committed artifacts; a checkout without
  // git (a temporary test root) simply has none.
  const listed = spawnSync("git", ["ls-files", "*.png"], { cwd: root, encoding: "utf8" });
  if (listed.status !== 0) return [];
  return listed.stdout
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .filter((relative) => existsSync(path.join(root, relative)))
    .sort();
}

function dimensionLabel(infos) {
  const sizes = new Set(infos.map((info) => `${info.width}x${info.height}`));
  return [...sizes].sort().join(", ");
}

function sumBytes(infos) {
  return infos.reduce((total, info) => total + info.bytes, 0);
}

function mapSnapshotToDocument(stem, documents) {
  const candidates = [];
  if (stem.startsWith("sample_")) candidates.push(`examples/samples/${stem.slice("sample_".length)}.sjon`);
  candidates.push(`examples/${stem}.sjon`);
  const withoutTime = stem.replace(/_t\d+$/, "");
  if (withoutTime !== stem) candidates.push(`examples/${withoutTime}.sjon`);
  return candidates.find((document) => documents.has(document)) ?? null;
}

// ============================================================================
// One document
// ============================================================================

function compileVariant(cli, executorsDir, root, document, tmp, embed) {
  const out = path.join(tmp, `${slugOf(document)}${embed ? "-embedded" : ""}.pngb`);
  const args = ["compile", document, "-o", out, "--executors-dir", executorsDir];
  if (embed) args.push("--embed-executor");
  const result = run(cli, args, root);
  const wrote = result.exit === 0 && existsSync(out);
  const payload = wrote ? readFileSync(out) : null;
  const executor = /Executor:\s+(\S+)\s+\((embedded|not embedded)\)/.exec(result.stderr);
  return {
    exit: result.exit,
    bytes: payload?.length ?? null,
    sha256: payload ? createHash("sha256").update(payload).digest("hex") : null,
    executorVariant: executor?.[1] ?? null,
    embedded: executor?.[2] === "embedded",
    error: result.exit === 0 ? null : firstLine(result.stderr),
  };
}

function validateDocument(cli, root, document) {
  const args = ["validate", document];
  for (const surface of SURFACES) args.push("--target", surface);
  args.push("--json");
  const result = run(cli, args, root);
  const json = parseJson(result.stdout, `validate ${document} --json`);
  const byName = new Map((json.targets ?? []).map((target) => [target.name, target]));
  const surfaces = {};
  const surfaceRefusals = {};
  for (const surface of SURFACES) {
    const verdict = byName.get(surface);
    if (!verdict) fail(`validate ${document}: no verdict for target ${surface}`);
    surfaces[surface] = verdict.supported === true;
    surfaceRefusals[surface] = (verdict.refusals ?? []).map((refusal) => refusal.message).filter(Boolean);
  }
  return {
    status: json.status,
    diagnostics: json.diagnostics?.length ?? 0,
    dependencies: json.dependencies ?? [],
    surfaces,
    surfaceRefusals,
  };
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
    .filter(Boolean);
}

function typesDocument(cli, root, document, tmp) {
  const out = path.join(tmp, `${slugOf(document)}.types.ts`);
  const result = run(cli, ["types", document, "-o", out, "--json"], root);
  if (result.exit !== 0) fail(`types ${document} failed: ${firstLine(result.stderr)}`);
  const summary = parseJson(result.stdout, `types ${document} --json`);
  const declaration = existsSync(out) ? readFileSync(out, "utf8") : "";
  const names = parseUniformNames(declaration);
  return { summary, names };
}

function inspectDocument(cli, root, document) {
  const result = run(cli, ["inspect", document, "--json"], root);
  const json = parseJson(result.stdout, `inspect ${document} --json`);
  const shaders = json.wgsl_shaders ?? [];
  const entryPoints = [];
  for (const shader of shaders) {
    for (const entry of shader.entry_points ?? []) entryPoints.push({ name: entry.name, stage: entry.stage });
  }
  const commands = [
    ...(json.initialization?.commands ?? []),
    ...(json.first_frame?.commands ?? []),
  ];
  const pipelineCount = commands.filter(
    (command) => command.cmd === "create_render_pipeline" || command.cmd === "create_compute_pipeline",
  ).length;
  return {
    status: json.status ?? null,
    errors: (json.errors ?? []).map((error) => error.message).filter(Boolean),
    entryPoints,
    pipelineCount,
    shaderCount: shaders.length,
  };
}

function inspectControls(cli, root, document) {
  const result = run(cli, ["inspect", document], root);
  const lines = `${result.stdout}\n${result.stderr}`.split(/\r?\n/);
  const at = lines.findIndex((line) => line.trim() === "Controls:");
  if (at < 0) return [];
  const controls = [];
  for (let i = at + 1; i < lines.length; i += 1) {
    const line = lines[i];
    if (line.trim() === "") break;
    const match = /^\s+(.+?)\s+=\s+(.+?)\s*$/.exec(line);
    if (match) controls.push({ name: match[1], value: match[2] });
  }
  return controls;
}

function measureDocument(cli, executorsDir, root, document, tmp) {
  const source = readFileSync(path.join(root, document), "utf8");
  const compiled = compileVariant(cli, executorsDir, root, document, tmp, false);
  const embedded = compileVariant(cli, executorsDir, root, document, tmp, true);
  const validated = validateDocument(cli, root, document);
  const typed = typesDocument(cli, root, document, tmp);
  const inspected = inspectDocument(cli, root, document);
  const declared = declaredControlNames(source);
  const wgslForms = declaredWgslForms(source);
  const wgslDependencies = validated.dependencies.filter((dependency) => dependency.kind === "wgsl");

  const typesSummary = typed.summary;
  const controlCount = typesSummary.controls ?? 0;
  const controls = controlCount > 0 ? inspectControls(cli, root, document) : [];
  const uniformsAgree = (typesSummary.uniforms ?? 0) === typed.names.length;
  const controlsAgree = controls.length === controlCount;

  return {
    document,
    sourceBytes: Buffer.byteLength(source),
    payloadBytes: compiled.bytes,
    payloadSha256: compiled.sha256,
    embeddedPayloadBytes: embedded.bytes,
    executorDeltaBytes:
      compiled.bytes !== null && embedded.bytes !== null ? embedded.bytes - compiled.bytes : null,
    executorVariant: compiled.executorVariant ?? embedded.executorVariant,
    compiles: compiled.exit === 0,
    compileError: compiled.error,
    embeddedCompileError: embedded.exit === 0 ? null : embedded.error,
    selfContainedWithoutEmbedding: compiled.exit === 0 ? compiled.embedded : null,
    surfaces: validated.surfaces,
    surfaceRefusals: validated.surfaceRefusals,
    validateStatus: validated.status,
    diagnostics: validated.diagnostics,
    dependencies: validated.dependencies.length,
    dependencyFiles: validated.dependencies,
    sourceWgsl: {
      available: wgslForms.length > 0 || wgslDependencies.length > 0,
      forms: wgslForms,
      files: wgslDependencies.map((dependency) => dependency.path),
    },
    uniforms: { count: typesSummary.uniforms ?? 0, names: typed.names, agree: uniformsAgree },
    controls: {
      count: controlCount,
      defaults: controls,
      declaredByControlForm: declared,
      agree: controlsAgree,
    },
    identities: typesSummary.identityRows ?? 0,
    conflicts: typesSummary.conflicts ?? 0,
    ambiguities: (typesSummary.ambiguities ?? []).length,
    entryPoints: inspected.entryPoints,
    pipelineCount: inspected.pipelineCount,
    shaderCount: inspected.shaderCount,
    inspectStatus: inspected.status,
    inspectErrors: inspected.errors,
  };
}

// ============================================================================
// Probes over the whole checkout
// ============================================================================

function frameProbe(cli, root, tmp) {
  const out = path.join(tmp, "frame-probe.png");
  const result = run(cli, [REPRESENTATIVE, "--frame", "-s", "64x64", "-t", "0", "-o", out], root);
  return {
    document: REPRESENTATIVE,
    exit: result.exit,
    message: firstLine(result.stderr),
    wroteImage: existsSync(out),
    bytes: existsSync(out) ? statSync(out).size : null,
  };
}

function playProbe(cli, root, tmp) {
  const out = path.join(tmp, "play-probe.html");
  const result = run(cli, ["play", REPRESENTATIVE, "-o", out], root);
  return {
    document: REPRESENTATIVE,
    exit: result.exit,
    message: firstLine(result.stderr),
    bytes: result.exit === 0 && existsSync(out) ? statSync(out).size : null,
  };
}

function manifestProbe(cli, executorsDir, root, tmp) {
  const payload = path.join(tmp, "manifest-probe.pngb");
  const manifest = path.join(tmp, "manifest-probe.json");
  const result = run(
    cli,
    ["compile", REPRESENTATIVE, "-o", payload, "--executors-dir", executorsDir, "--manifest", manifest],
    root,
  );
  if (result.exit !== 0) {
    return { document: REPRESENTATIVE, exit: result.exit, message: firstLine(result.stderr) };
  }
  const json = parseJson(readFileSync(manifest, "utf8"), "compile --manifest");
  return {
    document: REPRESENTATIVE,
    exit: result.exit,
    compilerVersion: json.compilerVersion ?? null,
    outputSize: json.output?.size ?? null,
    outputSha256: json.output?.sha256 ?? null,
    inputSha256: json.inputs?.[0]?.sha256 ?? null,
  };
}

function assembledProbe(cli, root) {
  const result = run(cli, ["inspect", FRAGMENT_REPRESENTATIVE, "--extract-wgsl", "--json"], root);
  const json = parseJson(result.stdout, "inspect --extract-wgsl --json");
  const shaders = json.wgsl_shaders ?? [];
  return {
    document: FRAGMENT_REPRESENTATIVE,
    exit: result.exit,
    shaders: shaders.length,
    sourceBytes: shaders.reduce((total, shader) => total + Buffer.byteLength(shader.source ?? ""), 0),
  };
}

function versionProbe(cli, root) {
  const result = run(cli, ["version"], root);
  return { exit: result.exit, version: firstLine(result.stdout) || firstLine(result.stderr) };
}

function thumbnailFacts(root, documents) {
  const snapshotPaths = walkFiles(path.join(root, SNAPSHOT_DIR), (name) => name.endsWith(".png")).map((full) =>
    toRel(root, full),
  );
  const snapshots = snapshotPaths.map((relative) => pngInfo(root, relative)).filter(Boolean);
  const snapshotDocs = new Set();
  for (const snapshot of snapshots) {
    const stem = path.basename(snapshot.path, ".png");
    const document = mapSnapshotToDocument(stem, documents);
    if (document) snapshotDocs.add(document);
  }

  const posterPaths = walkFiles(path.join(root, SITE_SAMPLE_DIR), (name) => name.endsWith(".png")).map((full) =>
    toRel(root, full),
  );
  const posters = posterPaths.map((relative) => pngInfo(root, relative)).filter(Boolean);
  const posterDocs = new Set();
  for (const poster of posters) {
    const stem = path.basename(poster.path, ".png");
    const document = `examples/samples/${stem}.sjon`;
    if (documents.has(document)) posterDocs.add(document);
  }

  const allPngs = committedPngs(root).map((relative) => pngInfo(root, relative)).filter(Boolean);
  const payloadPngs = allPngs.filter((info) => info.hasPayload);
  const renderSizedPayloads = payloadPngs.filter((info) => info.width > 1 || info.height > 1);

  // One selected real image per document, as the index states it. A poster
  // wins over a snapshot when a document has both: it is the larger site-facing
  // render. Ties inside a family are broken by sorted path, so the choice is
  // deterministic. `unavailable` is the only alternative; there is no
  // placeholder state and no generated stand-in.
  const snapshotByDocument = new Map();
  for (const snapshot of snapshots) {
    const document = mapSnapshotToDocument(path.basename(snapshot.path, ".png"), documents);
    if (!document) continue;
    const chosen = snapshotByDocument.get(document);
    if (!chosen || snapshot.path < chosen.path) {
      snapshotByDocument.set(document, {
        path: snapshot.path,
        kind: "render-snapshot",
        width: snapshot.width,
        height: snapshot.height,
        sha256: snapshot.sha256,
        provenance: COVERAGE_PATH,
      });
    }
  }
  const posterByDocument = new Map();
  for (const poster of posters) {
    const document = `examples/samples/${path.basename(poster.path, ".png")}.sjon`;
    if (!documents.has(document)) continue;
    const chosen = posterByDocument.get(document);
    if (!chosen || poster.path < chosen.path) {
      posterByDocument.set(document, {
        path: poster.path,
        kind: "sample-poster",
        width: poster.width,
        height: poster.height,
        sha256: poster.sha256,
        provenance: SITE_BUILD_SCRIPT,
      });
    }
  }
  const selected = new Map();
  for (const [document, poster] of posterByDocument) selected.set(document, poster);
  for (const [document, snapshot] of snapshotByDocument) {
    if (!selected.has(document)) selected.set(document, snapshot);
  }
  const selectedEntries = [...selected.entries()]
    .map(([document, thumbnail]) => ({ document, ...thumbnail }))
    .sort((a, b) => a.document.localeCompare(b.document));

  return {
    snapshots: {
      count: snapshots.length,
      dimensions: dimensionLabel(snapshots),
      bytes: sumBytes(snapshots),
      documents: snapshotDocs.size,
      provenance: COVERAGE_PATH,
    },
    posters: {
      count: posters.length,
      dimensions: dimensionLabel(posters),
      bytes: sumBytes(posters),
      payloadCarriers: posters.filter((info) => info.hasPayload).length,
      documents: posterDocs.size,
      provenance: SITE_BUILD_SCRIPT,
    },
    payloadPngs: {
      totalPngs: allPngs.length,
      carrying: payloadPngs.length,
      onePixel: payloadPngs.length - renderSizedPayloads.length,
      renderSized: renderSizedPayloads.length,
      renderSizedPaths: renderSizedPayloads.map((info) => info.path),
    },
    coverage: {
      documents: selected.size,
      of: documents.size,
      percent: documents.size === 0 ? 0 : Math.round((selected.size / documents.size) * 1000) / 10,
      selected: selectedEntries,
    },
  };
}

function totals(documents) {
  const total = {
    sourceBytes: 0,
    payloadBytes: 0,
    embeddedPayloadBytes: 0,
    executorDeltaBytes: 0,
    compiles: 0,
    documentsWithUniforms: 0,
    uniformCount: 0,
    documentsWithControls: 0,
    controlCount: 0,
    entryPoints: 0,
    pipelines: 0,
    identities: 0,
    conflicts: 0,
    ambiguities: 0,
    dependencies: 0,
  };
  for (const row of documents) {
    total.sourceBytes += row.sourceBytes;
    total.payloadBytes += row.payloadBytes ?? 0;
    total.embeddedPayloadBytes += row.embeddedPayloadBytes ?? 0;
    total.executorDeltaBytes += row.executorDeltaBytes ?? 0;
    if (row.compiles) total.compiles += 1;
    if (row.uniforms.count > 0) total.documentsWithUniforms += 1;
    total.uniformCount += row.uniforms.count;
    if (row.controls.count > 0) total.documentsWithControls += 1;
    total.controlCount += row.controls.count;
    total.entryPoints += row.entryPoints.length;
    total.pipelines += row.pipelineCount;
    total.identities += row.identities;
    total.conflicts += row.conflicts;
    total.ambiguities += row.ambiguities;
    total.dependencies += row.dependencies;
  }
  return total;
}

function capabilityTotals(documents) {
  const supported = {};
  const refused = {};
  for (const surface of SURFACES) {
    supported[surface] = documents.filter((row) => row.surfaces[surface]).length;
    refused[surface] = documents.length - supported[surface];
  }
  return { surfaces: [...SURFACES], supported, refused };
}

// ============================================================================
// Report
// ============================================================================

export function buildReport({
  root = ROOT,
  cli = DEFAULT_CLI,
  executorsDir = DEFAULT_EXECUTORS,
  knownCount = KNOWN_VALID_DOCUMENTS,
  probeFrame = true,
} = {}) {
  if (!existsSync(cli)) fail(`CLI is missing: ${cli} (run \`zig build\`)`);
  if (!existsSync(executorsDir)) fail(`executor variants are missing: ${executorsDir} (run \`zig build\`)`);
  const documents = validDocuments(root);
  if (documents.length !== knownCount) {
    fail(
      `known valid corpus count is ${knownCount}, measured ${documents.length}: ` +
        "the table cannot quietly shrink or grow; review the corpus change and update KNOWN_VALID_DOCUMENTS",
    );
  }
  const invalid = invalidDocuments(root);
  const tmp = mkdtempSync(path.join(os.tmpdir(), "pngine-gallery-facts-"));
  let rows;
  let probes;
  try {
    rows = documents.map((document) => measureDocument(cli, executorsDir, root, document, tmp));
    probes = {
      version: versionProbe(cli, root),
      frame: probeFrame ? frameProbe(cli, root, tmp) : null,
      play: playProbe(cli, root, tmp),
      manifest: manifestProbe(cli, executorsDir, root, tmp),
      assembled: assembledProbe(cli, root),
    };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  const corpus = {
    knownCount,
    validDocuments: documents.length,
    invalidDocuments: invalid.length,
    totals: totals(rows),
  };
  return {
    schema: SCHEMA,
    note:
      "Generated by `node scripts/measure-gallery-facts.mjs --regen --cli <pngine>`; verify with `--check`. " +
      "MEASUREMENT ONLY: every fact is produced by running the built CLI over the valid example corpus. " +
      "It is not a gallery, page, HTML, schema form, capability change or GPU render. " +
      "`examples/invalid/` is the negative corpus and never enters the valid totals. " +
      "Payload sizes are files on disk; `types --json` carries counts and the identity summary, so uniform " +
      "names are read from the generated `.types.ts` and control defaults from `inspect` (the only CLI " +
      "surface that prints them), and that join is stated as `derive` in the gap table.",
    method: {
      corpus: "examples/**/*.sjon excluding examples/invalid/**",
      surfaces: [...SURFACES],
      commands: [
        "validate <doc> --target <surface> (nine, --json)",
        "compile <doc> -o <tmp>.pngb --executors-dir <dir>",
        "compile <doc> -o <tmp>-embedded.pngb --executors-dir <dir> --embed-executor",
        "types <doc> -o <tmp>.types.ts --json",
        "inspect <doc> --json",
        "inspect <doc> (human control/default lines, only when types counts a control)",
      ],
      deterministic:
        "No timings, temporary paths, host names or GPU facts enter the artifact. " +
        "One probe is a property of the built CLI (`--frame`); a -Dgpu-native build changes its verdict and " +
        "`--check` will say so.",
    },
    corpus,
    capabilities: capabilityTotals(rows),
    documents: rows,
    probes,
    thumbnail: thumbnailFacts(root, new Set(documents)),
  };
}

// ============================================================================
// Gallery index
// ============================================================================

function displayName(document) {
  return path.basename(document, ".sjon");
}

/**
 * The slug rule, stated once: the document path inside `examples/` with the
 * `.sjon` suffix removed, percent-encoded (`/` becomes `%2F`, `%` becomes
 * `%25`). The encoding is reversible, so distinct documents cannot share a
 * slug: a repeated basename in another directory keeps that directory in its
 * slug, and a literal percent in a filename cannot forge a separator.
 * `buildIndex` additionally refuses a duplicate path or a duplicate slug by
 * name as a second net.
 */
export const SLUG_RULE =
  "slug = encodeURIComponent(document path without the leading `examples/` and the `.sjon` suffix); " +
  "reversible, so duplicate basenames in different directories get distinct slugs, and a duplicate path or slug is refused by name";

export function slugFor(document) {
  const relative = document.replace(/^examples\//, "").replace(/\.sjon$/, "");
  return encodeURIComponent(relative);
}

function capabilityRecord(row, surface) {
  const supported = row.surfaces[surface] === true;
  if (supported) return { supported: true };
  return {
    supported: false,
    refusals: [...new Set(row.surfaceRefusals[surface] ?? [])].filter(Boolean),
  };
}

/**
 * The page's data source: one record per valid document, derived entirely from
 * the same report the Markdown fact table renders. `knownThumbnails` pins the
 * covered-document count; pass null only for a deliberately small fixture.
 */
export function buildIndex(report, { knownThumbnails = KNOWN_THUMBNAIL_DOCUMENTS } = {}) {
  const documents = report.documents;
  const coverage = report.thumbnail.coverage;
  const total = documents.length;
  const seenPaths = new Set();
  const slugOwners = new Map();
  for (const row of documents) {
    if (seenPaths.has(row.document)) {
      fail(`duplicate document in the gallery report: ${row.document}`);
    }
    seenPaths.add(row.document);
    const slug = slugFor(row.document);
    const owner = slugOwners.get(slug);
    if (owner !== undefined && owner !== row.document) {
      fail(`slug collision: ${owner} and ${row.document} both derive ${slug}`);
    }
    slugOwners.set(slug, row.document);
  }
  if (total !== report.corpus.validDocuments) {
    fail(
      `gallery report has ${total} entries but the corpus measured ${report.corpus.validDocuments} valid documents; ` +
        "an example was silently dropped or duplicated",
    );
  }
  if (knownThumbnails !== null && coverage.documents !== knownThumbnails) {
    fail(
      `known thumbnail coverage is ${knownThumbnails}, measured ${coverage.documents}: ` +
        "an image cannot quietly appear or disappear; review the committed thumbnails and update " +
        "KNOWN_THUMBNAIL_DOCUMENTS and the index together",
    );
  }
  if (coverage.of !== total) {
    fail(`thumbnail coverage is over ${coverage.of} documents but the report has ${total}`);
  }
  const thumbnails = new Map(coverage.selected.map((entry) => [entry.document, entry]));
  const unavailable = total - coverage.documents;
  return {
    schema: INDEX_SCHEMA,
    note:
      "Generated by `node scripts/measure-gallery-facts.mjs --regen`; verify with `--check`. " +
      "One record per valid document, derived from the built CLI and the committed images; " +
      "`slug` is the reversible percent-encoded path rule stated in `slugRule`, and a committed `thumbnail` " +
      "records the sha256 of the committed bytes. " +
      "`thumbnail.state` is `committed` only when a real PNG exists in the repository; " +
      "`unavailable` means exactly that and is never a placeholder. No pixels, timings or host facts enter this file.",
    corpus: {
      knownDocuments: report.corpus.knownCount,
      validDocuments: report.corpus.validDocuments,
      invalidDocuments: report.corpus.invalidDocuments,
    },
    slugRule: SLUG_RULE,
    surfaces: [...SURFACES],
    coverage: {
      documents: total,
      thumbnails: { committed: coverage.documents, unavailable },
      sentence:
        `real renders available for ${coverage.documents} of ${total} documents; ` +
        "the rest show their payload facts without a picture",
    },
    documents: documents.map((row) => {
      const thumbnail = thumbnails.get(row.document);
      return {
        slug: slugFor(row.document),
        name: displayName(row.document),
        path: row.document,
        sourceBytes: row.sourceBytes,
        payloadBytes: row.payloadBytes,
        payloadSha256: row.payloadSha256,
        capabilities: Object.fromEntries(SURFACES.map((surface) => [surface, capabilityRecord(row, surface)])),
        entryPoints: row.entryPoints,
        pipelineCount: row.pipelineCount,
        shaderCount: row.shaderCount,
        uniforms: { count: row.uniforms.count, names: row.uniforms.names },
        controls: {
          count: row.controls.count,
          items: row.controls.defaults.map((control) => ({ name: control.name, value: control.value })),
        },
        thumbnail: thumbnail
          ? {
              state: "committed",
              path: thumbnail.path,
              kind: thumbnail.kind,
              width: thumbnail.width,
              height: thumbnail.height,
              sha256: thumbnail.sha256,
              provenance: thumbnail.provenance,
            }
          : {
              state: "unavailable",
              reason:
                "no committed real render in tests/zig/render/snapshots or poster in site/src/samples",
            },
        wgsl: {
          source: row.sourceWgsl.available
            ? {
                available: true,
                producer:
                  "the document's shader forms (shader-module/wgsl/pass :code or :file) and " +
                  "validate <doc> --json wgsl dependencies",
                forms: row.sourceWgsl.forms,
                files: row.sourceWgsl.files,
              }
            : {
                available: false,
                producer:
                  "the document's shader forms (shader-module/wgsl/pass :code or :file) and " +
                  "validate <doc> --json wgsl dependencies",
                forms: row.sourceWgsl.forms,
                files: row.sourceWgsl.files,
                reason: "the document declares no authored WGSL source or wgsl dependency",
              },
          assembled: row.shaderCount > 0
            ? {
                available: true,
                producer: "inspect <doc> --extract-wgsl --json",
                shaders: row.shaderCount,
              }
            : {
                available: false,
                producer: "inspect <doc> --extract-wgsl --json",
                shaders: 0,
                reason: "the document declares no WGSL shader module to assemble",
              },
        },
      };
    }),
  };
}

export function renderIndex(report, options = {}) {
  return `${JSON.stringify(buildIndex(report, options), null, 2)}\n`;
}

// ============================================================================
// Gap table
// ============================================================================

function n(value) {
  return value === null || value === undefined ? "n/a" : String(value);
}

export function gapRows(report) {
  const total = report.corpus.totals;
  const thumb = report.thumbnail;
  const frame = report.probes.frame;
  const nativeFrameWorks = Boolean(frame && frame.exit === 0 && frame.wroteImage);
  const nativeFrameNote = nativeFrameWorks
    ? `Native CLI \`--frame\` works on this build (${frame.bytes} B); `
    : `Native CLI thumbnails are CANNOT on this host: there is no GPU (\`--frame\` exit ${frame?.exit ?? "n/a"}). `;
  const controls = report.documents
    .filter((row) => row.controls.count > 0)
    .map((row) => `${row.document} (${row.controls.defaults.map((control) => `${control.name}=${control.value}`).join(", ")})`);
  return [
    {
      need: "live playback",
      exists:
        `\`npm/pngine/src/index.js\` (worker + WebGPU runtime), \`pngine play\` (offline HTML: ` +
        `${n(report.probes.play.bytes)} B for ${report.probes.play.document}, exit ${report.probes.play.exit}), ` +
        `\`site/src/components/SamplePlayer.astro\` and ${thumb.posters.count} committed 640x400 sample posters ` +
        `that carry the same payload they play. The manual SwiftShader probe drew ${REPRESENTATIVE} in a browser.`,
      build:
        "A gallery manifest/selection and the multi-canvas lifecycle policy (plan 17 stays conditional); " +
        "the runtime and offline player themselves exist.",
      decision: "have",
    },
    {
      need: "source WGSL",
      exists:
        `${report.corpus.validDocuments} \`.sjon\` sources (inline \`(shader-module :code …)\`, \`(wgsl …)\` and ` +
        `\`(pass …)\` text) plus \`examples/lib/*.wgsl\` fragments; \`validate --json\` lists ` +
        `${total.dependencies} file dependencies across the corpus.`,
      build:
        "A source inventory/tab that reads the document and its dependency list; no compiler work is missing.",
      decision: "have",
    },
    {
      need: "assembled WGSL",
      exists:
        `\`inspect <doc> --extract-wgsl --json\` returns each shader's assembled \`source\` ` +
        `(${report.probes.assembled.shaders} shader(s), ${report.probes.assembled.sourceBytes} source bytes on ` +
        `${report.probes.assembled.document}).`,
      build: "Nothing compiler-side; a gallery tab that renders the returned text.",
      decision: "have",
    },
    {
      need: "capabilities",
      exists:
        `\`validate --target <surface> --json\` returns a supported/refused verdict and refusal messages for all ` +
        `${SURFACES.length} named surfaces; measured distribution: ` +
        SURFACES.map((surface) => `${surface} ${report.capabilities.supported[surface]}/${report.corpus.validDocuments}`).join(", ") +
        ".",
      build: "A badge/unsupported-message mapping from the existing verdicts; no new capability check.",
      decision: "have",
    },
    {
      need: "size",
      exists:
        `\`compile\` writes the PNGB and reports its size; \`compile --manifest\` records ` +
        `${n(report.probes.manifest.outputSize)} B and sha256 ${report.probes.manifest.outputSha256 ?? "n/a"} for ` +
        `${report.probes.manifest.document}. Corpus: ${total.payloadBytes} B plain, ` +
        `${total.embeddedPayloadBytes} B embedded.`,
      build: "A manifest field that copies the measured bytes/hash; the measurement already exists.",
      decision: "have",
    },
    {
      need: "reflected controls",
      exists:
        `\`types --json\` reports counts (${total.documentsWithControls} documents / ${total.controlCount} controls) ` +
        `and the identity/conflict summary; uniform names are in the generated \`.types.ts\`; ` +
        `\`validate --json uniformIdentity.controls\` names the declared controls; \`inspect\` prints defaults ` +
        `(${controls.join("; ") || "none"}). No single JSON command carries name + type + default together.`,
      build:
        "A manifest join over the existing facts (name, type, default), plus editorial display ranges/options. " +
        "Defaults are only on the human `inspect` surface today, so a stable JSON field or a parser is part of the work.",
      decision: "derive",
    },
    {
      need: "thumbnail",
      exists:
        `${thumb.snapshots.count} committed ${thumb.snapshots.dimensions} native-GPU render snapshots ` +
        `(\`${thumb.snapshots.provenance}\`, ${thumb.snapshots.documents} documents), ` +
        `${thumb.posters.count} committed ${thumb.posters.dimensions} sample posters that embed a payload ` +
        `(\`${thumb.posters.provenance}\`, ${thumb.posters.documents} documents); together they cover ` +
        `${thumb.coverage.documents}/${thumb.coverage.of} valid documents (${thumb.coverage.percent}%). ` +
        `On this build \`<doc> --frame\` exits ${frame?.exit ?? "n/a"}: ` +
        `"${frame?.message ?? "probe skipped"}". A manual browser/SwiftShader probe rendered ` +
        `${REPRESENTATIVE} from a current-head compile to a real 512x512 image (centre pixel red).`,
      build:
        "BUILD a browser capture pipeline (Playwright + SwiftShader or a hardware host) that compiles each entry, " +
        "chooses time/frame/controls, captures, and records backend/case/hash; or curate a labeled subset. " +
        `${nativeFrameNote}No thumbnail manifest or general capture script exists in the repo today.`,
      decision: "build",
    },
    {
      need: "provenance/licence",
      exists:
        `\`compile --manifest\` gives compilerVersion ${n(report.probes.manifest.compilerVersion)}, input/output ` +
        `sha256 and output size; \`pngine version\` reports ${report.probes.version.version}; \`LICENSE\` is ` +
        "CC0-1.0; the site sample and render-snapshot provenance is in their scripts/coverage files. " +
        "The CLI manifest has no renderBackend or licence field.",
      build:
        "A per-artifact provenance record joining the compiler manifest, the repo licence, and the capture " +
        "backend/case from the thumbnail pipeline.",
      decision: "derive",
    },
  ];
}

// ============================================================================
// Markdown
// ============================================================================

const cell = (value) => String(value).replace(/\|/g, "\\|").replace(/\r?\n/g, " ");

function surfaceFlags(row) {
  return SURFACES.map((surface) => `${surface}${row.surfaces[surface] ? "+" : "-"}`).join(" ");
}

function uniformCell(row) {
  if (row.uniforms.count === 0) return "0";
  const names = row.uniforms.names.length > 0 ? row.uniforms.names.join(", ") : "names unavailable";
  return `${row.uniforms.count}: ${names}${row.uniforms.agree ? "" : " (types count disagrees)"}`;
}

function controlCell(row) {
  if (row.controls.count === 0) return "-";
  const defaults = row.controls.defaults.map((control) => `${control.name}=${control.value}`).join(", ");
  const declared = row.controls.declaredByControlForm.length > 0 ? " (control)" : "";
  return `${defaults || `${row.controls.count} unnamed`}${declared}${row.controls.agree ? "" : " (inspect count disagrees)"}`;
}

function entryCell(row) {
  if (row.entryPoints.length === 0) return "-";
  return row.entryPoints.map((entry) => `${entry.name}:${entry.stage}`).join(", ");
}

export function renderArtifact(report) {
  const total = report.corpus.totals;
  const lines = [];
  const push = (...values) => lines.push(...values);

  push(
    "# VGPU-15 Task 1 — what a gallery entry can honestly show today",
    "",
    "> **Generated artifact.** Regenerate with `node scripts/measure-gallery-facts.mjs --regen`; verify with " +
      "`--check`. Do not edit by hand.",
    ">",
    "> **Measurement only.** No gallery page, no generated HTML, no schema form, no capability change. Every " +
      "per-document fact below was measured by running the built CLI over the valid corpus.",
    "",
    "## Method",
    "",
    `- Valid corpus: \`${report.method.corpus}\` — **${report.corpus.validDocuments} documents**. ` +
      `The ${report.corpus.invalidDocuments} documents under \`examples/invalid/\` are the negative corpus and are excluded.`,
    `- Surfaces asked per document: ${SURFACES.map((surface) => `\`${surface}\``).join(", ")}. ` +
      "The CLI also knows `deep-inspect`; the plan's nine named surfaces are the ones measured here.",
    "- Commands per document:",
    ...report.method.commands.map((command) => `  - \`${command}\``),
    `- ${report.method.deterministic}`,
    "- **What is not measured:** pixels, GPU timings, command counts, memory, or a browser run. The manual " +
      "SwiftShader probe is named in the thumbnail section and in the task report; it is not part of `--check`.",
    "",
    "## Headline numbers",
    "",
    "| Measure | Value |",
    "| --- | --- |",
    `| Known valid documents | ${report.corpus.knownCount} |`,
    `| Valid documents measured | ${report.corpus.validDocuments} |`,
    `| Invalid documents (excluded) | ${report.corpus.invalidDocuments} |`,
    `| Source bytes | ${total.sourceBytes} |`,
    `| Plain PNGB bytes | ${total.payloadBytes} |`,
    `| Embedded-executor PNGB bytes | ${total.embeddedPayloadBytes} |`,
    `| Executor delta bytes | ${total.executorDeltaBytes} |`,
    `| Documents that compile | ${total.compiles} / ${report.corpus.validDocuments} |`,
    `| Documents with reflected uniforms | ${total.documentsWithUniforms} |`,
    `| Reflected uniforms | ${total.uniformCount} |`,
    `| Documents with declared controls | ${total.documentsWithControls} |`,
    `| Declared controls | ${total.controlCount} |`,
    `| Entry points | ${total.entryPoints} |`,
    `| Instantiated pipelines | ${total.pipelines} |`,
    `| Executor variants observed | ${[...new Set(report.documents.map((row) => row.executorVariant).filter(Boolean))].sort().join(", ") || "n/a"} |`,
    "",
    "## Capability distribution",
    "",
    "The verdict is `validate --target <surface> --json` on every valid document. `supported` counts documents " +
      "the surface accepts; `refused` counts documents with at least one refusal for that surface.",
    "",
    "| Surface | Supported | Refused |",
    "| --- | --- | --- |",
    ...SURFACES.map(
      (surface) => `| ${surface} | ${report.capabilities.supported[surface]} | ${report.capabilities.refused[surface]} |`,
    ),
    "",
    "## Per-document facts",
    "",
    "`Surfaces` is the nine-surface verdict in the order above: `+` supported, `-` refused. `PNGB` is the plain " +
      "payload. `Plain self-contained` is whether that plain payload carries an executor (`no` means a host must " +
      "supply one); `+Executor` embeds the compiler-selected variant; `Δ` is their byte difference. " +
      "`Controls` prints the authored defaults that `inspect` reports and marks the `(control …)` declaration. " +
      "Entry points and pipeline count are `inspect --json`: the pipeline count is the instantiated " +
      "`create_render_pipeline`/`create_compute_pipeline` commands, not an authored form count.",
    "",
    "| Document | Source B | PNGB B | +Executor B | Δ Exec B | Executor | Plain self-contained | Compiles | Surfaces | Uniforms | Controls | Entry points | Pipelines |",
    "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ...report.documents.map(
      (row) =>
        `| ${cell(row.document)} | ${row.sourceBytes} | ${n(row.payloadBytes)} | ${n(row.embeddedPayloadBytes)} | ` +
        `${n(row.executorDeltaBytes)} | ${cell(row.executorVariant ?? "-")} | ` +
        `${row.selfContainedWithoutEmbedding === null ? "n/a" : row.selfContainedWithoutEmbedding ? "yes" : "no"} | ` +
        `${row.compiles ? "yes" : "no"} | ${surfaceFlags(row)} | ${cell(uniformCell(row))} | ${cell(controlCell(row))} | ` +
        `${cell(entryCell(row))} | ${row.pipelineCount} |`,
    ),
    "",
    "## Reflected controls",
    "",
    "Only the documents below declare controls. The default is the authored value the declaration phase loaded; " +
      "the `(control …)` column is the source declaration, not a guess.",
    "",
    "| Document | Types count | Inspect defaults | (control …) names | Uniform members |",
    "| --- | --- | --- | --- | --- |",
    ...report.documents
      .filter((row) => row.controls.count > 0)
      .map(
        (row) =>
          `| ${cell(row.document)} | ${row.controls.count} | ${cell(controlCell(row))} | ` +
          `${cell(row.controls.declaredByControlForm.join(", ") || "-")} | ${cell(uniformCell(row))} |`,
      ),
    "",
    "## Gap table — what plan 15 can show, and the four-way decision",
    "",
    "The last column is the decision, and it is exactly one of **have / derive / build / cannot**.",
    "",
    "- `have` — an artifact or command already returns the thing itself, not something adjacent.",
    "- `derive` — the facts exist, but a manifest generator must join/parse more than one command or a human output.",
    "- `build` — a capability (a capture pipeline, a page, a lifecycle policy) does not exist yet.",
    "- `cannot` — it needs a real GPU or a browser this host lacks; the row must say which.",
    "",
    "| Plan 15 surface | What exists today | What would have to be built | Decision |",
    "| --- | --- | --- | --- |",
    ...gapRows(report).map(
      (row) => `| ${cell(row.need)} | ${cell(row.exists)} | ${cell(row.build)} | \`${row.decision}\` |`,
    ),
    "",
    `Four-way split: **have ${gapRows(report).filter((row) => row.decision === "have").length}**, ` +
      `**derive ${gapRows(report).filter((row) => row.decision === "derive").length}**, ` +
      `**build ${gapRows(report).filter((row) => row.decision === "build").length}**, ` +
      `**cannot ${gapRows(report).filter((row) => row.decision === "cannot").length}**. ` +
      (report.probes.frame && report.probes.frame.exit === 0
        ? "No row is `cannot` on this GPU-capable build; the honest decision for a general thumbnail is `build`, not `cannot`."
        : "No row is `cannot`: the thumbnail's native-CLI arm needs a GPU (`--frame` exit " +
          `${report.probes.frame?.exit ?? "n/a"}, named in the row), but the browser + software WebGPU path exists, ` +
          "so the honest decision for a general thumbnail is `build`, not `cannot`."),
    "",
    "## Thumbnail measurement",
    "",
    "A thumbnail means rendering, so this section asks what real image evidence exists and what a GPU-less host can " +
      "produce. The committed counts below are measured from the checkout; the `--frame` probe is the built CLI.",
    "",
    "| Evidence | Count | Dimensions | Bytes | Documents | Payload | Provenance |",
    "| --- | --- | --- | --- | --- | --- | --- |",
    `| Native render snapshots | ${report.thumbnail.snapshots.count} | ${report.thumbnail.snapshots.dimensions} | ` +
      `${report.thumbnail.snapshots.bytes} | ${report.thumbnail.snapshots.documents} | no | ` +
      `\`${report.thumbnail.snapshots.provenance}\` |`,
    `| Site sample posters | ${report.thumbnail.posters.count} | ${report.thumbnail.posters.dimensions} | ` +
      `${report.thumbnail.posters.bytes} | ${report.thumbnail.posters.documents} | ` +
      `${report.thumbnail.posters.payloadCarriers} carry pNGb | \`${report.thumbnail.posters.provenance}\` |`,
    `| Committed PNGs carrying a payload | ${report.thumbnail.payloadPngs.carrying} | ` +
      `${report.thumbnail.payloadPngs.onePixel} are 1x1, ${report.thumbnail.payloadPngs.renderSized} are render-sized | ` +
      "n/a | n/a | yes | `pngine ls` / the PNG chunk |",
    "",
    `Unique valid documents with a committed real image: **${report.thumbnail.coverage.documents} / ` +
      `${report.thumbnail.coverage.of} (${report.thumbnail.coverage.percent}%)**. The rest have no image in the repo.`,
    "",
    "### `--frame` attempt",
    "",
    `- Command: \`pngine ${report.probes.frame?.document ?? REPRESENTATIVE} --frame -s 64x64 -t 0 -o <tmp>.png\``,
    `- Exit: **${report.probes.frame?.exit ?? "skipped"}**${report.probes.frame?.wroteImage ? ` (wrote ${report.probes.frame.bytes} B)` : " (no image written)"}`,
    `- Output: \`${report.probes.frame?.message || "(none)"}\``,
    "",
    "### Manual browser / SwiftShader probe (not re-run by `--check`)",
    "",
    "On this `ai-linux` host, which has no passed-through GPU, a manual Playwright probe launched Chromium with " +
      "`--use-angle=swiftshader --enable-unsafe-webgpu --enable-unsafe-swiftshader --use-vulkan=swiftshader`, " +
      "loaded a current-head compile of `examples/simple_triangle.sjon` through the existing playground, and " +
      "screenshotted the canvas. Result: **exit 0**, a 512x512 image, centre pixel `[255, 0, 0, 255]`, " +
      "262,144 non-black pixels, 5 unique colours, screenshot " +
      "`.agent/control/task-p15-t1-thumbnail-swiftshader.png`. Two consecutive loads produced byte-identical " +
      "screenshots (SHA-256 `316121eccc0bf7c775bc84865159bf280891ad3f3fa28eb983d2290f25c9d248`), so the software " +
      "capture was deterministic for this case. This is **software** WebGPU evidence, not real-GPU evidence; it " +
      "proves a GPU-less host can produce a real image through an existing browser harness. It does not produce a " +
      "thumbnail for the other 227 documents, and the playground is not a gallery capture pipeline.",
    "",
    "### What exists, and what does not",
    "",
    `- Exists: \`${report.thumbnail.snapshots.provenance}\` (${report.thumbnail.snapshots.count} native-GPU snapshots, ` +
      `256x256, generated by \`zig build gen-render-snapshots -- --regen\` on a \`-Dgpu-native\` host).`,
    `- Exists: \`${report.thumbnail.posters.provenance}\` (${report.thumbnail.posters.count} 640x400 posters, each a ` +
      "real `--frame` render at `t=2.5` with the compiled payload and executor embedded in the same PNG; " +
      "generated on a macOS/Metal host).",
    "- Exists: `pngine play` (offline HTML) and `pngine <doc> -o <file>.png` (1x1 transparent PNG carrying the payload). " +
      "Neither is a thumbnail.",
    "- Exists: a software WebGPU path through the existing browser harness (manual probe above).",
    "- Does **not** exist: a Node surface. `validate --target node` refuses all " +
      `${report.corpus.validDocuments} documents (\"no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable\"). ` +
      (report.probes.frame && report.probes.frame.exit === 0
        ? `The native CLI \`--frame\` works on this build (${report.probes.frame.bytes} B, 64x64), but no per-entry ` +
          "capture/provenance pipeline exists."
        : `This build's \`--frame\` exits ${report.probes.frame?.exit ?? "n/a"} because it has no native GPU backend.`),
    `- Does **not** exist: a committed real image for ${report.thumbnail.coverage.of - report.thumbnail.coverage.documents} ` +
      "of the valid documents, a thumbnail manifest, or a general capture script with per-artifact provenance.",
    "",
    "## Known-count gate",
    "",
    `\`KNOWN_VALID_DOCUMENTS = ${report.corpus.knownCount}\`. \`--regen\` and \`--check\` both refuse a measured corpus ` +
      "count that differs, so the table cannot quietly shrink (or grow) without a reviewed edit to the generator " +
      "and a regenerated artifact. The invalid corpus is counted separately and never enters the valid totals.",
    "",
  );
  return `${lines.join("\n")}\n`;
}

// ============================================================================
// Drift check and CLI
// ============================================================================

function firstDifference(committed, measured) {
  const a = committed.split("\n");
  const b = measured.split("\n");
  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
    if (a[i] !== b[i]) return { line: i + 1, committed: a[i] ?? "(no line)", measured: b[i] ?? "(no line)" };
  }
  return null;
}

/**
 * The page is static, but it is part of the generated artifact pair: it must
 * read the index at runtime (never embed a copy), provide the slots the index
 * is rendered into, and carry no hand-typed coverage count. `--check` runs this
 * after the index comparison, so `zig build drift` covers the page too.
 */
function checkPage(pagePath, root) {
  const findings = [];
  const relative = path.relative(root, pagePath);
  if (!existsSync(pagePath)) {
    findings.push(`${relative}: gallery page is missing; it is the consumer of the generated index`);
    return findings;
  }
  const page = readFileSync(pagePath, "utf8");
  const required = [
    ['fetch("./gallery.json"', "reads ./gallery.json at runtime"],
    ["id=\"coverage\"", "has the coverage slot"],
    ["id=\"summary\"", "has the summary slot"],
    ["id=\"entries\"", "has the entries slot"],
    ["id=\"entry-template\"", "has the entry template"],
    ["index.coverage.sentence", "states its coverage from the index"],
    ["entry-error", "renders a failed entry instead of blanking the list"],
  ];
  for (const [needle, description] of required) {
    if (!page.includes(needle)) findings.push(`${relative}: ${description} (missing ${JSON.stringify(needle)})`);
  }
  if (/real renders available for \d+ of \d+/.test(page)) {
    findings.push(
      `${relative}: coverage count is hand-typed; render index.coverage.sentence so the index remains the only source`,
    );
  }
  return findings;
}

export function checkArtifact({
  root = ROOT,
  cli = DEFAULT_CLI,
  executorsDir = DEFAULT_EXECUTORS,
  knownCount = KNOWN_VALID_DOCUMENTS,
  knownThumbnails = KNOWN_THUMBNAIL_DOCUMENTS,
  artifactPath = ARTIFACT_PATH,
  indexPath = null,
  pagePath = null,
} = {}) {
  const findings = [];
  const notes = [];
  if (!existsSync(artifactPath)) {
    notes.push(
      `${path.relative(root, artifactPath)} is absent — skipping the gallery-facts measurement (docs/plans is held back from the release cut).`,
    );
    return { findings, notes };
  }
  const report = buildReport({ root, cli, executorsDir, knownCount });
  const committed = readFileSync(artifactPath, "utf8");
  const measured = renderArtifact(report);
  if (committed !== measured) {
    const difference = firstDifference(committed, measured);
    findings.push(
      `${path.relative(root, artifactPath)}: stale${difference ? ` at line ${difference.line} (committed ${JSON.stringify(difference.committed)}, measured ${JSON.stringify(difference.measured)})` : ""}; regenerate with node scripts/measure-gallery-facts.mjs --regen`,
    );
  }
  if (indexPath) {
    if (!existsSync(indexPath)) {
      findings.push(
        `${path.relative(root, indexPath)}: gallery index is missing; regenerate with node scripts/measure-gallery-facts.mjs --regen`,
      );
    } else {
      const committedIndex = readFileSync(indexPath, "utf8");
      const measuredIndex = renderIndex(report, { knownThumbnails });
      if (committedIndex !== measuredIndex) {
        const difference = firstDifference(committedIndex, measuredIndex);
        findings.push(
          `${path.relative(root, indexPath)}: stale${difference ? ` at line ${difference.line} (committed ${JSON.stringify(difference.committed)}, measured ${JSON.stringify(difference.measured)})` : ""}; regenerate with node scripts/measure-gallery-facts.mjs --regen`,
        );
      }
    }
  }
  if (pagePath) findings.push(...checkPage(pagePath, root));
  return { findings, notes };
}

function printSummary(report) {
  const total = report.corpus.totals;
  process.stdout.write(
    `gallery-facts: ${report.corpus.validDocuments} valid docs / ${report.corpus.invalidDocuments} invalid; ` +
      `${total.payloadBytes} B plain, ${total.embeddedPayloadBytes} B embedded; ` +
      `controls=${total.documentsWithControls} docs/${total.controlCount}, uniforms=${total.documentsWithUniforms} docs; ` +
      `thumbnail coverage=${report.thumbnail.coverage.documents}/${report.thumbnail.coverage.of}; ` +
      `gap build=${gapRows(report).filter((row) => row.decision === "build").length}\n`,
  );
}

const USAGE = `usage: measure-gallery-facts (--regen | --check | --print) [--cli <pngine>] [--executors-dir <dir>]

  --regen   measure the corpus and rewrite ${path.relative(ROOT, ARTIFACT_PATH)} and ${path.relative(ROOT, INDEX_PATH)}
  --check   measure again and fail if the committed fact table or gallery index is stale, or the page is detached (missing = release cut)
  --print   print the measured fact table to stdout`;

function main(argv = process.argv.slice(2)) {
  const modes = [];
  let cli = DEFAULT_CLI;
  let executorsDir = DEFAULT_EXECUTORS;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--regen" || arg === "--check" || arg === "--print") modes.push(arg);
    else if (arg === "--cli") cli = argv[++i] ?? fail(`--cli needs a value\n${USAGE}`);
    else if (arg === "--executors-dir") executorsDir = argv[++i] ?? fail(`--executors-dir needs a value\n${USAGE}`);
    else if (arg.startsWith("--")) fail(`unknown option: ${arg}\n${USAGE}`);
    else fail(`unexpected argument: ${arg}\n${USAGE}`);
  }
  if (modes.length !== 1) fail(USAGE);
  const mode = modes[0];
  if (mode === "--check") {
    const result = checkArtifact({ cli, executorsDir, indexPath: INDEX_PATH, pagePath: PAGE_PATH });
    for (const note of result.notes) process.stdout.write(`${note}\n`);
    if (result.findings.length > 0) {
      for (const finding of result.findings) process.stderr.write(`${finding}\n`);
      process.exitCode = 1;
      return;
    }
    process.stdout.write("gallery-facts table and gallery index are current; gallery page is attached\n");
    return;
  }
  const report = buildReport({ cli, executorsDir });
  const text = renderArtifact(report);
  if (mode === "--print") {
    process.stdout.write(text);
    return;
  }
  mkdirSync(path.dirname(ARTIFACT_PATH), { recursive: true });
  writeFileSync(ARTIFACT_PATH, text);
  writeFileSync(INDEX_PATH, renderIndex(report));
  printSummary(report);
  process.stdout.write(`wrote ${path.relative(ROOT, ARTIFACT_PATH)}\n`);
  process.stdout.write(`wrote ${path.relative(ROOT, INDEX_PATH)}\n`);
}

const invoked = process.argv[1] ? pathToFileURL(process.argv[1]).href : null;
if (invoked === import.meta.url) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`measure-gallery-facts: ${error.message}\n`);
    process.exitCode = 2;
  }
}
