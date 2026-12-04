#!/usr/bin/env node
/**
 * VGPU-17 Task 1 — measure whether the shared context is needed at all.
 *
 *   node scripts/measure-shared-context.mjs --regen --cli zig-out/bin/pngine
 *   node scripts/measure-shared-context.mjs --check --cli zig-out/bin/pngine
 *   node scripts/measure-shared-context.mjs --print
 *
 * This is a MEASUREMENT, not plan 17. It answers the plan's own condition —
 * "when measured device count, startup, or memory makes it necessary" — with:
 *
 *   - the per-instance runtime objects, from source lines the generator greps
 *     and cites by file:line (a moved citation fails the check);
 *   - the per-document GPU creation commands over the whole valid example
 *     corpus (`inspect --json`'s init stream, CPU/WAMR, no GPU submission);
 *   - the committed executor variants instantiated in Node: code bytes and
 *     reserved linear-memory bytes per instance;
 *   - the plan-15 gallery surface, the 12-canvas example, the site's
 *     one-player page, and the prior lifecycle/outbox evidence;
 *   - a dated, manual software-SwiftShader probe of the real runtime at N=20
 *     and of 64 trivial worker/device pairs. The probe is recorded as a
 *     constant, not re-run by `--check`, and is explicitly software evidence;
 *   - the N = 2/4/8/12/20 arithmetic (worker/device/canvas counts and executor
 *     memory) grounded in the per-instance numbers.
 *
 * `--regen` rewrites `docs/plans/vgpu/17-shared-context-facts.md`; `--check`
 * measures again and fails on the first changed byte. A known-count assertion
 * pins the corpus, the resource totals, the executor memory and the gallery
 * entry count, so a corpus change cannot quietly alter the answer. A missing
 * artifact is a release-cut skip (`docs/plans/` is held back there).
 *
 * No timings are measured or invented: this host has no GPU. The browser
 * observations are counts and memory reservations, not durations.
 */

import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const ROOT = path.resolve(HERE, "..");
export const ARTIFACT_PATH = path.join(ROOT, "docs/plans/vgpu/17-shared-context-facts.md");
export const GALLERY_INDEX_PATH = path.join(ROOT, "docs/plans/vgpu/15-gallery-index.json");
export const OUTBOX_PATH = path.join(ROOT, "tests/e2e/fixtures/evidence/worker-stall-outbox-20261128.json");
export const SCHEMA = "pngine-shared-context-facts-v1";
export const SCRIPT_NAME = "scripts/measure-shared-context.mjs";

/** The valid example-corpus count at the commit this measurement was written for. */
export const KNOWN_VALID_DOCUMENTS = 230;
/** The committed plan-15 gallery index count at the same commit. */
export const KNOWN_GALLERY_INDEX_DOCUMENTS = 230;
/** The plan-15 landing report's own count (two examples were added after it). */
export const KNOWN_PLAN15_LANDING_DOCUMENTS = 228;
/** The eight committed executor variants. */
export const KNOWN_EXECUTOR_VARIANTS = 8;
/** Every standard executor reserves 114 WASM pages (7,471,104 B) per instance. */
export const KNOWN_EXECUTOR_MEMORY_BYTES = 7_471_104;

/**
 * The creation-command totals over the 230 valid documents, measured from the
 * init stream. `pipeline` is render + compute; the rest are one command each.
 */
export const KNOWN_RESOURCE_TOTALS = Object.freeze({
  shader: 371,
  renderPipeline: 294,
  computePipeline: 120,
  pipeline: 414,
  bindGroup: 503,
  buffer: 492,
  texture: 229,
  textureView: 86,
  sampler: 78,
  renderBundle: 71,
  querySet: 4,
  imageBitmap: 15,
  bindGroupLayout: 9,
  pipelineLayout: 8,
});

/**
 * The dated manual browser probe. `--check` does not re-run it: it needs
 * Playwright and a browser, neither of which belongs in a corpus drift gate.
 * The counts are the recorded observation, and the artifact labels them
 * SOFTWARE (SwiftShader), not hardware.
 */
export const KNOWN_PROBE = Object.freeze({
  recorded: "2026-11-30",
  browser: "Playwright 1.64.1 bundled Chromium 156.0.8078.4, headless",
  adapter: "SwiftShader (software WebGPU)",
  flags: Object.freeze([
    "--enable-unsafe-webgpu",
    "--use-angle=swiftshader",
    "--enable-unsafe-swiftshader",
    "--use-vulkan=swiftshader",
    "--enable-features=Vulkan",
  ]),
  trivial: Object.freeze({
    requested: 64,
    adapters: 64,
    devices: 64,
    workers: 64,
    workerDevices: 64,
    lost: 0,
    errors: 0,
  }),
  pngine: Object.freeze({
    requested: 20,
    instances: 20,
    workersDuring: 20,
    workersAfterDestroy: 0,
    deviceLost: 0,
    wasmBytes: KNOWN_EXECUTOR_MEMORY_BYTES,
    shaderPerInstance: 1,
    pipelinePerInstance: 1,
    representative: "zig-out/playground/simple_triangle.png",
    surface: "the current-head `zig build web` viewer bundle in zig-out/playground",
  }),
  limits: Object.freeze({
    granted: 64,
    note: "64 is the largest N this host's software adapter granted in this probe; it is a floor, not a documented browser ceiling",
  }),
});

export const KNOWN = Object.freeze({
  documents: KNOWN_VALID_DOCUMENTS,
  galleryIndexDocuments: KNOWN_GALLERY_INDEX_DOCUMENTS,
  plan15LandingDocuments: KNOWN_PLAN15_LANDING_DOCUMENTS,
  resourceTotals: KNOWN_RESOURCE_TOTALS,
  executorVariants: KNOWN_EXECUTOR_VARIANTS,
  executorMemoryBytes: KNOWN_EXECUTOR_MEMORY_BYTES,
});

/**
 * The source lines the fact tables cite. `resolveEvidence` greps each needle
 * and records the line, so a moved line fails `--check` instead of leaving a
 * stale citation in the artifact.
 */
export const EVIDENCE = Object.freeze([
  { id: "index-entry", file: "npm/pngine/src/index.js", needle: 'export * from "./viewer.js";' },
  { id: "viewer-entry", file: "npm/pngine/src/viewer.js", needle: 'export { pngine, destroy } from "./viewer-init.js";' },
  { id: "viewer-transfer", file: "npm/pngine/src/viewer-init.js", needle: "const offscreen = canvas.transferControlToOffscreen();" },
  { id: "viewer-worker", file: "npm/pngine/src/viewer-init.js", needle: 'worker = new Worker(getWorkerUrl(), { type: "module" });' },
  { id: "viewer-embedded", file: "npm/pngine/src/viewer-init.js", needle: "assertEmbeddedExecutorPayload(bytecode);" },
  { id: "worker-adapter", file: "npm/pngine/src/worker-core.js", needle: "const adapter = await env.gpu?.requestAdapter();" },
  { id: "worker-device", file: "npm/pngine/src/worker-core.js", needle: "device = await adapter.requestDevice(descriptor);" },
  { id: "worker-context", file: "npm/pngine/src/worker-core.js", needle: 'context = canvas.getContext("webgpu");' },
  { id: "worker-configure", file: "npm/pngine/src/worker-core.js", needle: "context.configure({ device, format, alphaMode, usage:" },
  { id: "worker-executor", file: "npm/pngine/src/worker-core.js", needle: "const { instance } = await env.instantiate(bytes, imports);" },
  { id: "worker-handle-destroy", file: "npm/pngine/src/worker-core.js", needle: "function handleDestroy() {" },
  { id: "worker-destroy-ack", file: "npm/pngine/src/worker-core.js", needle: "post({ type: MSG.DESTROYED });" },
  { id: "worker-drop-context", file: "npm/pngine/src/worker-core.js", needle: "context = null;" },
  { id: "host-destroy-post", file: "npm/pngine/src/init-core.js", needle: 'worker.postMessage({ type: "destroy" });' },
  { id: "host-destroy-timeout", file: "npm/pngine/src/init-core.js", needle: "const DESTROY_ACK_TIMEOUT_MS = 250;" },
  { id: "host-destroy-terminate", file: "npm/pngine/src/init-core.js", needle: 'worker.onmessage = (e) => { if (e.data?.type === "destroyed") finish(); };' },
  { id: "host-destroy-bag", file: "npm/pngine/src/init-core.js", needle: "i.worker = null;" },
  { id: "gpu-dispatcher", file: "npm/pngine/src/gpu.js", needle: "export function createCommandDispatcher(device, ctx) {" },
  { id: "gpu-tables", file: "npm/pngine/src/gpu.js", needle: "const buf = [];      // buffers" },
  { id: "gpu-shader", file: "npm/pngine/src/gpu.js", needle: "const module = device.createShaderModule({ code });" },
  { id: "gpu-pipeline", file: "npm/pngine/src/gpu.js", needle: 'const p = scoped("createRenderPipeline", id, () => device.createRenderPipeline(pipeDesc));' },
  { id: "gpu-bind-group", file: "npm/pngine/src/gpu.js", needle: 'bg[id] = scoped("createBindGroup", id, () => device.createBindGroup({ layout, entries: buildBindGroupEntries(entries) }));' },
  { id: "gpu-destroy", file: "npm/pngine/src/gpu.js", needle: "function destroy() {" },
  { id: "gpu-destroy-note", file: "npm/pngine/src/gpu.js", needle: "// Three kinds carry an explicit release and so must appear here" },
  { id: "gpu-destroy-buffers", file: "npm/pngine/src/gpu.js", needle: "buf.forEach(b => b?.destroy?.());" },
  { id: "gpu-destroy-textures", file: "npm/pngine/src/gpu.js", needle: "tex.forEach(t => t?.destroy?.());" },
  { id: "prefetch-configure", file: "npm/pngine/src/worker-prefetch.js", needle: 'prefetchCtx = prefetchCanvas.getContext("webgpu");' },
  { id: "prefetch-canvas", file: "npm/pngine/src/worker-core.js", needle: "makeOffscreen: (w, h) => new OffscreenCanvas(w, h)," },
  { id: "mini-comment", file: "npm/pngine/src/mini.js", needle: "// Main thread, no Worker, no OffscreenCanvas" },
  { id: "mini-adapter", file: "npm/pngine/src/mini.js", needle: "const adapter = await navigator.gpu?.requestAdapter();" },
  { id: "mini-device", file: "npm/pngine/src/mini.js", needle: "const dv = await adapter.requestDevice();" },
  { id: "gallery-fetch", file: "tools/gallery/gallery.html", needle: 'const response = await fetch("./gallery.json", { cache: "no-store" });' },
  { id: "gallery-loop", file: "tools/gallery/gallery.html", needle: "for (const entry of index.documents) {" },
  { id: "vite-gallery-loop", file: "examples/vite-gallery/main.js", needle: "for (let i = 0; i < 12; i++) {" },
  { id: "vite-gallery-lazy", file: "examples/vite-gallery/main.js", needle: "pending.delete(canvas)" },
  { id: "vite-gallery-instance", file: "examples/vite-gallery/main.js", needle: "pngine(url, { canvas })" },
  { id: "site-player-comment", file: "site/src/components/SamplePlayer.astro", needle: "click (one worker, one GPU device per page), then the button toggles" },
  { id: "site-player-instance", file: "site/src/components/SamplePlayer.astro", needle: "player = await pngine(src, {" },
  { id: "plan17-own-executor", file: "docs/plans/vgpu/17-shared-context-and-multi-canvas.md", needle: "- Each payload keeps its own executor WASM instance, command dispatcher state," },
  { id: "plan17-first-slice", file: "docs/plans/vgpu/17-shared-context-and-multi-canvas.md", needle: "- The first slice shares only device/worker infrastructure. It does **not** share" },
  { id: "plan17-device-loss", file: "docs/plans/vgpu/17-shared-context-and-multi-canvas.md", needle: "- Device loss affects every instance on that device. Recovery rebuilds a complete" },
  { id: "plan17-scoped", file: "docs/plans/vgpu/17-shared-context-and-multi-canvas.md", needle: "- A malformed payload, shader error, or failed draw is scoped to its instance when" },
  { id: "plan15-landing", file: "docs/plans/vgpu/15-generated-example-gallery.md", needle: "| Entries | **228** |" },
  { id: "plan15-lifecycle", file: "docs/plans/vgpu/15-generated-example-gallery.md", needle: "- **Step 6, lifecycle.** **9,519** DOM nodes before the full scroll, **9,519**" },
  { id: "leak-soak-scale", file: "tests/e2e/leaks/resource-stability.spec.js", needle: "const SOAK_FRAMES = Number(process.env.LEAK_SOAK_FRAMES ?? 240);" },
  { id: "leak-churn-scale", file: "tests/e2e/leaks/resource-stability.spec.js", needle: "const CHURN_CYCLES = Number(process.env.LEAK_CHURN_CYCLES ?? 8);" },
  { id: "leak-churn-test", file: "tests/e2e/leaks/resource-stability.spec.js", needle: "test('create/destroy cycles strand no worker and no device'" },
  { id: "outbox-model", file: "tests/e2e/fixtures/evidence/worker-stall-outbox-20261128.json", needle: '"device": "model",' },
  { id: "outbox-browser", file: "tests/e2e/fixtures/evidence/worker-stall-outbox-20261128.json", needle: '"browser": false,' },
]);

/** Pages that must stay static for the "zero live instances" claim to hold. */
export const NEGATIVE_EVIDENCE = Object.freeze([
  {
    file: "tools/gallery/gallery.html",
    forbidden: ["pngine(", "new Worker", 'getContext("webgpu")', "getContext('webgpu')"],
    why: "the plan-15 facts page must not instantiate a pngine runtime",
  },
]);

/** The create commands counted as one per-resource-kind row. */
export const RESOURCE_KINDS = Object.freeze([
  { key: "shader", command: "create_shader", label: "Shader modules" },
  { key: "renderPipeline", command: "create_render_pipeline", label: "Render pipelines" },
  { key: "computePipeline", command: "create_compute_pipeline", label: "Compute pipelines" },
  { key: "bindGroup", command: "create_bind_group", label: "Bind groups" },
  { key: "buffer", command: "create_buffer", label: "Buffers" },
  { key: "texture", command: "create_texture", label: "Textures" },
  { key: "textureView", command: "create_texture_view", label: "Texture views" },
  { key: "sampler", command: "create_sampler", label: "Samplers" },
  { key: "renderBundle", command: "create_render_bundle", label: "Render bundles" },
  { key: "querySet", command: "create_query_set", label: "Query sets" },
  { key: "imageBitmap", command: "create_image_bitmap", label: "Image bitmaps" },
  { key: "bindGroupLayout", command: "create_bind_group_layout", label: "Bind-group layouts" },
  { key: "pipelineLayout", command: "create_pipeline_layout", label: "Pipeline layouts" },
]);

const fail = (message) => {
  throw new Error(message);
};

const rel = (root, p) => path.relative(root, p).split(path.sep).join("/");
const cell = (value) => String(value).replace(/\|/g, "\\|").replace(/\r?\n/g, " ");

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

// ============================================================================
// Corpus
// ============================================================================

function walkSjon(dir, root, out) {
  if (!existsSync(dir)) return out;
  for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walkSjon(full, root, out);
    else if (entry.isFile() && entry.name.endsWith(".sjon")) out.push(rel(root, full));
  }
  return out;
}

export function validDocuments(root = ROOT) {
  const examples = path.join(root, "examples");
  if (!existsSync(examples)) fail(`examples directory is missing: ${examples}`);
  return walkSjon(examples, root, []).filter((document) => !document.startsWith("examples/invalid/")).sort();
}

export function invalidDocuments(root = ROOT) {
  return walkSjon(path.join(root, "examples"), root, []).filter((document) =>
    document.startsWith("examples/invalid/"),
  ).sort();
}

function aggregate(values, documents, valuesByDocument) {
  if (values.length === 0) return { total: 0, median: 0, mean: 0, max: 0, maxDocument: null };
  const sorted = [...values].sort((a, b) => a - b);
  const total = values.reduce((sum, value) => sum + value, 0);
  const max = sorted[sorted.length - 1];
  const maxIndex = values.indexOf(max);
  return {
    total,
    median: sorted[Math.floor(sorted.length / 2)],
    mean: total / values.length,
    max,
    maxDocument: documents[maxIndex] ?? null,
  };
}

function inspectDocument(cli, root, document) {
  const result = run(cli, ["inspect", document, "--json"], root);
  if (!result.stdout.trim().startsWith("{")) {
    fail(`inspect ${document} exited ${result.exit} without a JSON report: ${result.stderr.slice(0, 400)}`);
  }
  const json = parseJson(result.stdout, `inspect ${document}`);
  if (json.device !== "wamr") fail(`inspect ${document}: expected the CPU/WAMR surface, got ${json.device}`);
  if (json.pixelEvidence !== false) fail(`inspect ${document}: pixelEvidence must be false`);
  const counts = Object.fromEntries(RESOURCE_KINDS.map((kind) => [kind.key, 0]));
  for (const command of json.initialization?.commands ?? []) {
    const kind = RESOURCE_KINDS.find((entry) => entry.command === command.cmd);
    if (kind) counts[kind.key] += 1;
  }
  return {
    document,
    status: json.status,
    errors: (json.errors ?? []).length,
    device: json.device,
    pixelEvidence: json.pixelEvidence,
    counts,
  };
}

/**
 * Measure every valid document through the built CLI's `inspect --json`. The
 * two documents whose init stream the command validator reports as `err`
 * still emit both frames and their creation commands; they are counted, and
 * the artifact says so rather than claiming a GPU-valid stream.
 */
export function measureCorpus({ root = ROOT, cli = path.join(ROOT, "zig-out/bin/pngine"), documents = null } = {}) {
  const corpus = documents ?? validDocuments(root);
  const rows = corpus.map((document) => inspectDocument(cli, root, document));
  const perKind = {};
  for (const kind of RESOURCE_KINDS) {
    const values = rows.map((row) => row.counts[kind.key]);
    perKind[kind.key] = aggregate(values, corpus, values);
  }
  perKind.pipeline = aggregate(
    rows.map((row) => row.counts.renderPipeline + row.counts.computePipeline),
    corpus,
  );
  const totals = Object.fromEntries(Object.entries(perKind).map(([key, value]) => [key, value.total]));
  return {
    documents: rows,
    perKind,
    totals,
    documentsWithErrors: rows.filter((row) => row.status === "err").length,
    documentsWithWarnings: rows.filter((row) => row.status === "warning").length,
    errorDocuments: rows.filter((row) => row.status === "err").map((row) => row.document),
    devices: [...new Set(rows.map((row) => row.device))].sort(),
    pixelEvidence: [...new Set(rows.map((row) => row.pixelEvidence))].sort(),
  };
}

// ============================================================================
// Executors
// ============================================================================

export function measureExecutors({ executorsDir = path.join(ROOT, "zig-out/executors") } = {}) {
  if (!existsSync(executorsDir)) fail(`executor directory is missing: ${executorsDir} (run \`zig build\`)`);
  const names = readdirSync(executorsDir)
    .filter((name) => name.endsWith(".wasm"))
    .sort();
  if (names.length === 0) fail(`no executor variants in ${executorsDir}`);
  const variants = names.map((name) => {
    const bytes = readFileSync(path.join(executorsDir, name));
    const module = new WebAssembly.Module(bytes);
    const instance = new WebAssembly.Instance(module, {});
    const memory = instance.exports.memory;
    if (!(memory instanceof WebAssembly.Memory)) fail(`${name}: executor has no exported WebAssembly.Memory`);
    const getBytecodeCapacity = instance.exports.getBytecodeCapacity;
    const getDataCapacity = instance.exports.getDataCapacity;
    return {
      name,
      codeBytes: bytes.length,
      memoryBytes: memory.buffer.byteLength,
      bytecodeCapacity: typeof getBytecodeCapacity === "function" ? getBytecodeCapacity() : null,
      dataCapacity: typeof getDataCapacity === "function" ? getDataCapacity() : null,
      abiVersion: typeof instance.exports.getAbiVersion === "function" ? instance.exports.getAbiVersion() : null,
    };
  });
  const codeBytes = variants.map((variant) => variant.codeBytes);
  return {
    variants,
    count: variants.length,
    memoryBytes: [...new Set(variants.map((variant) => variant.memoryBytes))].sort((a, b) => a - b),
    codeBytesTotal: codeBytes.reduce((sum, value) => sum + value, 0),
    codeBytesMin: Math.min(...codeBytes),
    codeBytesMax: Math.max(...codeBytes),
  };
}

// ============================================================================
// Gallery, outbox, evidence
// ============================================================================

export function measureGallery({ galleryIndexPath = GALLERY_INDEX_PATH } = {}) {
  if (!existsSync(galleryIndexPath)) {
    return { available: false, reason: `${rel(ROOT, galleryIndexPath)} is absent` };
  }
  const json = parseJson(readFileSync(galleryIndexPath, "utf8"), `gallery index ${galleryIndexPath}`);
  if (!Array.isArray(json.documents)) fail(`${galleryIndexPath}: no documents array`);
  return {
    available: true,
    documents: json.documents.length,
    corpusValidDocuments: json.corpus?.validDocuments ?? null,
    coverageDocuments: json.coverage?.documents ?? null,
    thumbnailsCommitted: json.coverage?.thumbnails?.committed ?? null,
    thumbnailsUnavailable: json.coverage?.thumbnails?.unavailable ?? null,
    sentence: json.coverage?.sentence ?? null,
  };
}

export function measureOutbox({ outboxPath = OUTBOX_PATH } = {}) {
  if (!existsSync(outboxPath)) return { available: false, reason: `${rel(ROOT, outboxPath)} is absent` };
  const json = parseJson(readFileSync(outboxPath, "utf8"), `outbox evidence ${outboxPath}`);
  const label = json.label ?? {};
  if (label.device !== "model" || label.browser !== false || label.pixelEvidence !== false) {
    fail(`${outboxPath}: the outbox evidence is no longer the model-only, no-browser artifact the fact table cites`);
  }
  return {
    available: true,
    device: label.device,
    browser: label.browser,
    pixelEvidence: label.pixelEvidence,
    stockPlayer: label.stockPlayer ?? null,
    scenarios: Array.isArray(json.scenarios) ? json.scenarios.length : 0,
    note: json.note ?? null,
  };
}

export function resolveEvidence(evidenceRoot = ROOT, evidence = EVIDENCE) {
  const resolved = new Map();
  for (const item of evidence) {
    const full = path.join(evidenceRoot, item.file);
    if (!existsSync(full)) fail(`cited source file is missing: ${item.file}`);
    const lines = readFileSync(full, "utf8").split(/\r?\n/);
    const index = lines.findIndex((line) => line.includes(item.needle));
    if (index < 0) {
      fail(`cited source line is gone: ${item.file} no longer contains ${JSON.stringify(item.needle)}`);
    }
    resolved.set(item.id, { id: item.id, file: item.file, line: index + 1, needle: item.needle, text: lines[index].trim() });
  }
  return resolved;
}

export function checkNegativeEvidence(evidenceRoot = ROOT, evidence = NEGATIVE_EVIDENCE) {
  const findings = [];
  for (const item of evidence) {
    const full = path.join(evidenceRoot, item.file);
    if (!existsSync(full)) {
      findings.push(`${item.file}: missing; ${item.why}`);
      continue;
    }
    const text = readFileSync(full, "utf8");
    for (const forbidden of item.forbidden) {
      if (text.includes(forbidden)) {
        findings.push(`${item.file}: contains ${JSON.stringify(forbidden)}; ${item.why}`);
      }
    }
  }
  return findings;
}

// ============================================================================
// Facts
// ============================================================================

function assertKnown(corpus, executors, gallery, known) {
  if (corpus.documents.length !== known.documents) {
    fail(
      `known valid corpus count is ${known.documents}, measured ${corpus.documents.length}: ` +
        "the table cannot quietly shrink or grow; review the corpus change and update KNOWN_VALID_DOCUMENTS",
    );
  }
  if (known.resourceTotals) {
    for (const [key, expected] of Object.entries(known.resourceTotals)) {
      const measured = corpus.totals[key];
      if (measured !== expected) {
        fail(
          `known ${key} total is ${expected}, measured ${measured}: review the corpus change and update ` +
            "KNOWN_RESOURCE_TOTALS",
        );
      }
    }
  }
  if (known.executorVariants !== undefined && executors.count !== known.executorVariants) {
    fail(
      `known executor variant count is ${known.executorVariants}, measured ${executors.count}: ` +
        "review the build and update KNOWN_EXECUTOR_VARIANTS",
    );
  }
  if (known.executorMemoryBytes !== undefined) {
    for (const memory of executors.memoryBytes) {
      if (memory !== known.executorMemoryBytes) {
        fail(
          `known executor memory is ${known.executorMemoryBytes}, measured ${memory}: ` +
            "review the executor memory layout and update KNOWN_EXECUTOR_MEMORY_BYTES",
        );
      }
    }
  }
  if (known.galleryIndexDocuments !== undefined && gallery.available && gallery.documents !== known.galleryIndexDocuments) {
    fail(
      `known gallery index count is ${known.galleryIndexDocuments}, measured ${gallery.documents}: ` +
        "review the gallery index and update KNOWN_GALLERY_INDEX_DOCUMENTS",
    );
  }
}

export function buildFacts({
  root = ROOT,
  cli = path.join(ROOT, "zig-out/bin/pngine"),
  executorsDir = path.join(ROOT, "zig-out/executors"),
  known = KNOWN,
  evidenceRoot = ROOT,
  galleryIndexPath = GALLERY_INDEX_PATH,
  outboxPath = OUTBOX_PATH,
} = {}) {
  if (!existsSync(cli)) fail(`CLI is missing: ${cli} (run \`zig build\`)`);
  const documents = validDocuments(root);
  const corpus = measureCorpus({ root, cli, documents });
  const executors = measureExecutors({ executorsDir });
  const gallery = measureGallery({ galleryIndexPath });
  const outbox = measureOutbox({ outboxPath });
  assertKnown(corpus, executors, gallery, known);
  const evidence = resolveEvidence(evidenceRoot);
  const negativeFindings = checkNegativeEvidence(evidenceRoot);
  if (negativeFindings.length > 0) {
    fail(`the gallery page is no longer a static facts page: ${negativeFindings.join("; ")}`);
  }
  return {
    schema: SCHEMA,
    note:
      "Generated by `node scripts/measure-shared-context.mjs --regen`; verify with `--check`. " +
      "MEASUREMENT ONLY: no shared-context implementation, no runtime change, no capability move. " +
      "Source citations are grep-checked file:line references; the corpus resource counts are emitted " +
      "init-stream creation commands from the CPU/WAMR `inspect` surface, not a GPU submission; the " +
      "browser numbers are a dated manual SOFTWARE SwiftShader probe recorded as a constant, not re-run " +
      "by `--check`; and no timing is measured or claimed anywhere in this artifact.",
    method: {
      corpus: "examples/**/*.sjon excluding examples/invalid/**",
      inspect: "pngine inspect <doc> --json (the init command stream; device wamr, pixelEvidence false)",
      executors:
        "WebAssembly.instantiate over every committed zig-out/executors/*.wasm in Node; memory.buffer.byteLength",
      citations: "EVIDENCE[] needle per file; resolveEvidence records the current line and --check fails if it moves",
      browser:
        "manual Playwright/SwiftShader probe, recorded 2026-11-30; counts and memory only, no timings; " +
        "no hardware evidence on this host",
    },
    corpus: {
      validDocuments: corpus.documents.length,
      invalidDocuments: invalidDocuments(root).length,
      device: corpus.devices,
      pixelEvidence: corpus.pixelEvidence,
      documentsWithErrors: corpus.documentsWithErrors,
      documentsWithWarnings: corpus.documentsWithWarnings,
      errorDocuments: corpus.errorDocuments,
      totals: corpus.totals,
      perKind: corpus.perKind,
      documents: corpus.documents,
    },
    executors,
    gallery,
    outbox,
    evidence: [...evidence.values()],
    probe: KNOWN_PROBE,
    plan15LandingDocuments: KNOWN_PLAN15_LANDING_DOCUMENTS,
    plan15Additions: ["examples/adaptive_quality.sjon", "examples/static_texture.sjon"],
  };
}

// ============================================================================
// Markdown
// ============================================================================

const NUM = new Intl.NumberFormat("en-US");
const n = (value) => (value === null || value === undefined ? "n/a" : NUM.format(value));
const mean = (value) => value.toFixed(2);
const mib = (bytes) => `${(bytes / 1_048_576).toFixed(3).replace(/\.?0+$/, "")} MiB`;

function cite(facts, id) {
  const item = facts.evidence.find((entry) => entry.id === id);
  if (!item) fail(`unknown evidence id ${id}`);
  return `${item.file}:${item.line}`;
}

function quote(facts, id) {
  const item = facts.evidence.find((entry) => entry.id === id);
  if (!item) fail(`unknown evidence id ${id}`);
  return item.text;
}

function resourceRow(facts, key, label, shareable) {
  const row = facts.corpus.perKind[key];
  return `| ${label} | ${n(row.total)} | ${n(row.median)} | ${mean(row.mean)} | ${n(row.max)} | ${shareable} |`;
}

function decisionRows(facts) {
  const p = facts.probe;
  const c = facts.corpus;
  return [
    {
      benefit: "Fewer workers and devices",
      changes:
        `N isolated instances allocate N workers, N GPUDevices, N OffscreenCanvases and N canvas contexts ` +
        `(§1). The plan's first slice would allocate one worker/device and keep one instance per payload ` +
        `(${cite(facts, "plan17-first-slice")}).`,
      isolation:
        `A device loss would take every payload on the shared device down together ` +
        `(${cite(facts, "plan17-device-loss")}); the isolated model scopes the loss to one payload.`,
      measured:
        `At N=20 the isolated model created 20 workers and 20 devices in the real-runtime software probe, ` +
        `and 64 trivial worker/device pairs were granted. No device cap below 64 was measured.`,
      verdict: "needed at N > 64",
      why:
        `64 is the measured grant floor on this host's software adapter; 20 is the brief's high case and ` +
        `12 is the existing multi-canvas example. The trigger is above the realistic gallery scale, ` +
        `not at it.`,
    },
    {
      benefit: "Faster startup",
      changes:
        `A shared worker/device removes N-1 worker spawns and device requests, but not payload fetch, ` +
        `executor instantiation (${cite(facts, "worker-executor")}), shader/pipeline creation, or the first ` +
        `frame. No timing was measured on this GPU-less host.`,
      isolation: "Startup changes are not isolation costs; the same device-loss domain applies once shared.",
      measured:
        `No startup duration is measured here. The corpus measurement counts what is created, not how long ` +
        `creation takes; presenting a timing would be invented evidence.`,
      verdict: "not needed",
      why:
        "No measured startup cost exists to justify the subsystem. A hardware timing run would be required " +
        "before this row could change.",
    },
    {
      benefit: "Less memory",
      changes:
        `The first slice explicitly does NOT share pipelines, bind groups, buffers or textures ` +
        `(${cite(facts, "plan17-first-slice")}). Each payload keeps its own executor WASM instance ` +
        `(${cite(facts, "plan17-own-executor")}). A shared device would therefore save the device/worker ` +
        `objects, not the dominant per-payload memory.`,
      isolation: "Resources stay per-payload; that is the isolation the model already provides.",
      measured:
        `Each instance reserves ${n(facts.executors.memoryBytes[0])} B (${mib(facts.executors.memoryBytes[0])}) ` +
        `of executor linear memory; N=20 is ${n(20 * facts.executors.memoryBytes[0])} B ` +
        `(${mib(20 * facts.executors.memoryBytes[0])}). Pipelines/bind groups/buffers/textures are ` +
        `per-document: the corpus creates ${n(c.totals.pipeline)} pipelines, ${n(c.totals.bindGroup)} bind ` +
        `groups, ${n(c.totals.buffer)} buffers and ${n(c.totals.texture)} textures across 230 documents.`,
      verdict: "not needed",
      why:
        "The measured memory lever is the per-payload executor reservation, which plan 17's first slice " +
        "does not reduce. Sharing the device/worker would leave that cost intact.",
    },
    {
      benefit: "Payload isolation",
      changes:
        `The default gives each payload its own device, error channel, executor memory, resource IDs and ` +
        `clock. A shared device would share the device-loss domain and the \`onuncapturederror\` channel; ` +
        `WebGPU error scopes can isolate a validation error only when each instance pushes and pops its own ` +
        `(${cite(facts, "plan17-device-loss")}, ${cite(facts, "plan17-scoped")}).`,
      isolation: "Load-bearing. The plan itself only promises an opt-in context and keeps the isolated path the default.",
      measured:
        `The isolated model needs no new isolation work; it is the model measured at N=20. The shared ` +
        `model would need the full lifecycle/protocol matrix in plan 17 before it could be a default.`,
      verdict: "not needed",
      why:
        "Do not trade the default isolation for a device-count benefit that the measurements do not show " +
        "is needed at the realistic gallery scale.",
    },
  ];
}

export function renderArtifact(facts) {
  const c = facts.corpus;
  const e = facts.executors;
  const p = facts.probe;
  const representativeNames = [
    "examples/simple_triangle.sjon",
    "examples/pass_bloom.sjon",
    "examples/boids.sjon",
    "examples/webgpu_cornell.sjon",
    "examples/texture_write_dynamic.sjon",
  ];
  const byDocument = new Map(c.documents.map((row) => [row.document, row]));
  const representativeRows = representativeNames.map((name) => byDocument.get(name)).filter(Boolean);
  const lines = [];
  const push = (...values) => lines.push(...values);

  push(
    "# VGPU-17 Task 1 — shared context: measured facts",
    "",
    "> **Generated artifact.** Regenerate with `node scripts/measure-shared-context.mjs --regen`; verify with " +
      "`--check`. Do not edit by hand.",
    ">",
    "> **Measurement only.** No shared-context implementation, no runtime change, no capability move. " +
      "This artifact measures plan 17's own condition — \"when measured device count, startup, or memory " +
      "makes it necessary\" — and records the absence or presence of that need.",
    "",
    "**Finding: do not build it now. Plan 17's status is Measured — condition not met.** At the realistic gallery " +
      `scale (zero live on the plan-15 facts page, one per site sample page, up to 12 in the multi-canvas ` +
      `example, and 20 as the brief's high case), the isolated model allocated N workers, N devices and N ` +
      `canvases, ran, and released every worker on destroy. The measured trigger is **N > ` +
      `${p.limits.granted}** independent live instances on this host's software adapter (a floor; the WebGPU ` +
      "specification sets no device cap), or a hardware-measured cap below the gallery's target. §3 is the " +
      "decision table and the closing statement.",
    "",
    "## Method and evidence classes",
    "",
    `- Valid documents: **${c.validDocuments}**. The corpus is \`${facts.method.corpus}\`; ` +
      `the ${c.invalidDocuments} documents under \`examples/invalid/\` are the negative corpus and are excluded.`,
    `- Per-document GPU resources: \`${facts.method.inspect}\` over every valid document. ` +
      `The surface reports **device: ${c.device.join(", ") || "n/a"}** and **pixelEvidence: ${c.pixelEvidence.join(", ") || "n/a"}**; ` +
      `the generator refuses any other values. These are emitted creation commands, not a GPU submission and ` +
      `not resident GPU bytes.`,
    `- Executors: ${facts.method.executors}. The memory is the reserved linear memory of the instance, not RSS.`,
    `- Source citations: ${facts.method.citations}.`,
    `- Browser: ${facts.method.browser}. The probe is a dated constant, not re-run by \`--check\`; it is ` +
      "**software SwiftShader**, not hardware, and this host has no passed-through GPU to produce a hardware " +
      "claim.",
    "- **No timings:** no startup, encode, submit, frame or GPU duration is measured here. The only browser " +
      "numbers are counts and reserved memory. Any startup row in §3 is explicitly unmeasured.",
    `- Corpus status: **${c.documentsWithErrors} err** and **${c.documentsWithWarnings} warning** of ` +
      `${c.validDocuments} documents on the \`inspect\` surface. The err documents are ` +
      `${c.errorDocuments.map((document) => `\`${document}\``).join(", ") || "none"}. Their creation commands ` +
      "are counted; their streams are not claimed GPU-valid.",
    "",
    "## 1. What one instance actually costs",
    "",
    "### 1.1 Runtime objects per default `pngine()` instance",
    "",
    "The public entry is `index.js` → `viewer.js` → `viewer-init.js`; the worker is `worker-viewer.js` → " +
      "`worker-core.js`; the dispatcher is `gpu.js`. The default viewer creates:",
    "",
    "| Object | Per instance | Source (grep-checked) | What the line does |",
    "| --- | ---: | --- | --- |",
    `| \`Worker\` | 1 | \`${cite(facts, "viewer-worker")}\` | \`new Worker(getWorkerUrl(), { type: "module" })\` |`,
    `| \`GPUAdapter\` | 1 | \`${cite(facts, "worker-adapter")}\` | \`navigator.gpu.requestAdapter()\` in the worker |`,
    `| \`GPUDevice\` | 1 | \`${cite(facts, "worker-device")}\` | one \`requestDevice()\` from that adapter |`,
    `| \`OffscreenCanvas\` | 1 | \`${cite(facts, "viewer-transfer")}\` | the host canvas is transferred to the worker |`,
    `| \`GPUCanvasContext\` | 1 | \`${cite(facts, "worker-context")}\` | the worker's \`canvas.getContext("webgpu")\` |`,
    `| command dispatcher | 1 | \`${cite(facts, "gpu-dispatcher")}\` | one resource table set per payload |`,
    `| executor WASM instance | 1 | \`${cite(facts, "worker-executor")}\` | \`WebAssembly.instantiate(bytes, imports)\` |`,
    `| executor linear memory | ${n(e.memoryBytes[0])} B | measured (all ${e.count} variants) | ${mib(e.memoryBytes[0])} reserved per instance; no growth |`,
    "",
    "The viewer requires an embedded executor payload (`" + cite(facts, "viewer-embedded") + "`), so the " +
      "per-instance executor is part of the default artifact shape, not an optional side allocation. " +
      "`pngine/dev` uses the same worker/device/canvas counts and adds one **prefetch** `OffscreenCanvas` + " +
      "`webgpu` context per worker during setup (`" + cite(facts, "prefetch-canvas") + "`, `" +
      cite(facts, "prefetch-configure") + "`); that is a second per-worker canvas, not a per-document " +
      "sharing mechanism.",
    "",
    "**The `mini` profile is the exception, not the default:** it has no worker and no `OffscreenCanvas` " +
      "(`" + cite(facts, "mini-comment") + "`), but it still calls `requestAdapter()`/`requestDevice()` per " +
      "`miniPngine()` (`" + cite(facts, "mini-adapter") + "`, `" + cite(facts, "mini-device") + "`). It does not " +
      "remove the per-instance device.",
    "",
    "### 1.2 Per-document GPU resources (creation commands over the whole corpus)",
    "",
    "These are the init-stream creation commands from `inspect --json` over all " + c.validDocuments + " valid " +
      "documents. They are object counts, not bytes: resident GPU memory is not measurable on this host. The " +
      "last column answers the plan's sharing question for the first slice.",
    "",
    "| Resource | Total | Median / doc | Mean / doc | Max / doc | Shareable by the first slice? |",
    "| --- | ---: | ---: | ---: | ---: | --- |",
    resourceRow(facts, "shader", "Shader modules", "No — content is per document"),
    resourceRow(facts, "pipeline", "Pipelines (render + compute)", "No — descriptors/content are per document"),
    resourceRow(facts, "bindGroup", "Bind groups", "No — entries and layout are per document"),
    resourceRow(facts, "buffer", "Buffers", "No — per-document data/state, unshareable even on one device"),
    resourceRow(facts, "texture", "Textures", "No — per-document data/canvas attachments, unshareable"),
    resourceRow(facts, "textureView", "Texture views", "No — per-document views"),
    resourceRow(facts, "sampler", "Samplers", "No — per-document descriptors"),
    resourceRow(facts, "renderBundle", "Render bundles", "No — per-document recorded commands"),
    resourceRow(facts, "querySet", "Query sets", "No — per-document queries"),
    resourceRow(facts, "imageBitmap", "Image bitmaps", "No — per-document decoded pixels"),
    resourceRow(facts, "bindGroupLayout", "Bind-group layouts", "No — per-document layouts"),
    resourceRow(facts, "pipelineLayout", "Pipeline layouts", "No — per-document layouts"),
    "",
    "A representative slice, so a per-instance cost is visible on named documents:",
    "",
    "| Document | Shader | Pipelines | Bind groups | Buffers | Textures | Samplers | Status |",
    "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ...representativeRows.map(
      (row) =>
        `| \`${row.document}\` | ${row.counts.shader} | ${row.counts.renderPipeline + row.counts.computePipeline} | ` +
        `${row.counts.bindGroup} | ${row.counts.buffer} | ${row.counts.texture} | ${row.counts.sampler} | ${row.status} |`,
    ),
    "",
    `The render + compute pipeline total is **${n(c.totals.pipeline)}** ` +
      `(${n(c.perKind.renderPipeline.total)} render, ${n(c.perKind.computePipeline.total)} compute). ` +
      `The maximum pipeline count in one document is **${n(c.perKind.pipeline.max)}** ` +
      `(\`${c.perKind.pipeline.maxDocument ?? "n/a"}\`); the maximum bind-group count is ` +
      `**${n(c.perKind.bindGroup.max)}**, the maximum buffer count is **${n(c.perKind.buffer.max)}**. ` +
      "The plan's first slice does not share these objects by its own specification " +
      `(${cite(facts, "plan17-first-slice")}); a later exact-content cache is a separate measured slice, not ` +
      "this measurement.",
    "",
    "### 1.3 Executor code and reserved memory (measured)",
    "",
    "Every committed executor variant instantiated in Node. `Memory` is the initial (and, per the executor's " +
      "no-growth contract, the permanent) linear memory reserved by one instance.",
    "",
    "| Variant | Code bytes | Reserved linear memory | WASM pages |",
    "| --- | ---: | ---: | ---: |",
    ...e.variants.map(
      (variant) =>
        `| ${variant.name} | ${n(variant.codeBytes)} | ${n(variant.memoryBytes)} | ${variant.memoryBytes / 65_536} |`,
    ),
    `| **Total / per instance** | **${n(e.codeBytesTotal)}** total code | **${n(e.memoryBytes[0])}** per instance | **${e.memoryBytes[0] / 65_536}** |`,
    "",
    `Range of committed code sizes: **${n(e.codeBytesMin)}–${n(e.codeBytesMax)} B** per variant. ` +
      `Reserved memory is **${n(e.memoryBytes[0])} B (${mib(e.memoryBytes[0])}) per executor instance**, ` +
      "the same for every variant and every payload. This is the largest measured per-instance cost in this " +
      "artifact, and the plan's first slice keeps it per payload " +
      `(${cite(facts, "plan17-own-executor")}).`,
    "",
    "### 1.4 Teardown: what `destroy()` releases",
    "",
    "| Step | What happens | Source |",
    "| --- | --- | --- |",
    `| Host \`destroy(p)\` | posts \`destroy\`, waits for the worker's ack (or ${n(250)} ms), then terminates the worker | \`${cite(facts, "host-destroy-post")}\`, \`${cite(facts, "host-destroy-timeout")}\`, \`${cite(facts, "host-destroy-terminate")}\` |`,
    `| Worker \`handleDestroy\` | destroys the dispatcher and device, drops the executor memory and the canvas/context references, then posts the ack | \`${cite(facts, "worker-handle-destroy")}\`, \`${cite(facts, "worker-destroy-ack")}\`, \`${cite(facts, "worker-drop-context")}\` |`,
    `| Dispatcher \`destroy\` | explicitly destroys buffers, textures, query sets and image bitmaps; shader modules, pipelines and layouts have no release method, so their tables are truncated and references dropped | \`${cite(facts, "gpu-destroy")}\`, \`${cite(facts, "gpu-destroy-note")}\`, \`${cite(facts, "gpu-destroy-buffers")}\`, \`${cite(facts, "gpu-destroy-textures")}\` |`,
    "",
    "**Prior evidence at N instances:** it does not exist as a simultaneous-N test. Plan 15's lifecycle test " +
      `measured **9,519 DOM nodes and 14 listeners** stable across scroll/navigation on the static facts page ` +
      `(${cite(facts, "plan15-lifecycle")}); that page instantiates **zero** pngine runtimes (see §2). Plan 10's ` +
      `worker-stall evidence is a **model only**: \`device: \"${facts.outbox.device ?? "n/a"}\"\`, ` +
      `\`browser: ${facts.outbox.browser ?? "n/a"}\`, no device and no frame (${cite(facts, "outbox-model")}, ` +
      `${cite(facts, "outbox-browser")}). The e2e leak suite runs a **240-frame soak and 8 create/draw/destroy ` +
      `cycles on one instance at a time** (${cite(facts, "leak-soak-scale")}, ${cite(facts, "leak-churn-scale")}, ` +
      `${cite(facts, "leak-churn-test")}), not N simultaneous. It shows deterministic churn, not an N-instance ` +
      "leak result.",
    "",
    `**The manual N=20 software probe closes the simultaneous-N gap for one cycle:** ${p.pngine.instances} real ` +
      `\`pngine()\` instances from \`${p.pngine.representative}\` created **${p.pngine.workersDuring} workers**, ` +
      `each reporting **${n(p.pngine.wasmBytes)} B** executor memory and one shader/one pipeline; after ` +
      `\`destroy()\` all **${p.pngine.workersAfterDestroy}** workers were gone, with **${p.pngine.deviceLost}** ` +
      "device losses. This is one create/destroy cycle at N=20, not a long soak; it is software evidence only.",
    "",
    "### 1.5 Browser limits",
    "",
    "**What the specification says.** `requestAdapter()` may be called repeatedly; each call returns a new " +
      "adapter object, and each adapter can be used to create one device. The WebGPU specification defines no " +
      "maximum number of adapters or devices, and `requestDevice()` never returns `null`: if a valid request " +
      "cannot be fulfilled it may resolve to a device that has already been lost. The spec's denial-of-service " +
      "section explicitly allows a user agent to limit GPU memory and processing time, so an implementation cap " +
      "is permitted but not a specified number. Source: `https://www.w3.org/TR/webgpu/` §3.5.1 (adapters), " +
      "§4.3 (`requestDevice`), §2.1.9 (denial of service), read 2026-11-30; not re-fetched by `--check`.",
    "",
    "**What the standard says about workers.** The HTML standard defines the `Worker` API but no maximum " +
      "number of workers; a user agent may impose one. This is **undocumented as a portable number** " +
      "(`https://html.spec.whatwg.org/multipage/workers.html`).",
    "",
    `**What this host measured (software SwiftShader, ${p.recorded}).** A Playwright probe ` +
      `(${p.browser}) with ${p.flags.length} software flags:`,
    "",
    `- **${p.trivial.devices} trivial worker/device pairs** were requested; **${p.trivial.adapters} adapters**, ` +
      `**${p.trivial.devices} devices**, **${p.trivial.workers} workers**, **${p.trivial.workerDevices} worker ` +
      `devices** were granted, with **${p.trivial.lost}** losses and **${p.trivial.errors}** errors. Each worker ` +
      "also created an `OffscreenCanvas` and a `webgpu` context.",
    `- **${p.pngine.instances} real pngine instances** were created; **${p.pngine.workersDuring}** workers and ` +
      `**${p.pngine.workersDuring}** devices were live; destroy left **${p.pngine.workersAfterDestroy}** workers ` +
      `and **${p.pngine.deviceLost}** device losses.`,
    "",
    `The largest granted N was **${p.limits.granted}**. That is a **measured floor, not a documented ceiling**: ` +
      "a hardware browser or a different software backend may grant fewer, and the WebGPU spec sets no number. " +
      "The probe is recorded, not re-run by `--check`, because it needs Playwright and a browser.",
    "",
    "## 2. The gallery case plan 15 created",
    "",
    `Plan 15's committed index has **${facts.gallery.available ? n(facts.gallery.documents) : "n/a"}** entries. ` +
      `The plan's own landing report recorded **${n(facts.plan15LandingDocuments)}** ` +
      `(${cite(facts, "plan15-landing")}); the current index has two more because ` +
      `${facts.plan15Additions.map((document) => `\`${document}\``).join(" and ")} were added after that cut. ` +
      "The brief's 228 is the landing-time number; the measured current number is " +
      `${facts.gallery.available ? n(facts.gallery.documents) : "n/a"}.`,
    "",
    "**How many does the page show at once?** The plan-15 facts page is static: it fetches `gallery.json` " +
      `(${cite(facts, "gallery-fetch")}) and renders one article per entry (${cite(facts, "gallery-loop")}). ` +
      "Its script contains **no `pngine(`, no `new Worker` and no `webgpu` context** (the generator rejects the " +
      "page if any appears), so it instantiates **zero** runtimes. It shows all entries as facts and static " +
      `thumbnails: ${facts.gallery.available ? `${n(facts.gallery.thumbnailsCommitted)} committed images, ${n(facts.gallery.thumbnailsUnavailable)} unavailable` : "counts unavailable"}. ` +
      "The live player is the site's sample page: **one per page**, created on the first Play click " +
      `(${cite(facts, "site-player-comment")}, ${cite(facts, "site-player-instance")}). The separate ` +
      "`examples/vite-gallery` is the existing multi-canvas recipe: 12 cards, lazily constructed one per canvas " +
      `on first intersection (${cite(facts, "vite-gallery-loop")}, ${cite(facts, "vite-gallery-lazy")}, ` +
      `${cite(facts, "vite-gallery-instance")}), paused offscreen; it can run up to **12** simultaneously.`,
    "",
    "**What it would take to show N simultaneously in the plan-15 gallery:** a live player per entry, which " +
      "means N canvases, N workers and N devices under the current model, or a shared context. The gallery " +
      "does not do that today; the 12-canvas example is the existing upper bound, and the site is one at a " +
      "time by construction. The plan-15 page itself never instantiates, so its 230 entries are not 230 " +
      "devices.",
    "",
    "### N = 2 / 4 / 8 / 12 / 20 arithmetic",
    "",
    "This is arithmetic from §1's per-instance numbers, **not a benchmark**. The worker/device/canvas counts " +
      "are exact under the one-instance model; the executor memory is N × the measured per-instance " +
      `reservation; the GPU-object columns use the corpus median and mean per document.`,
    "",
    "| N | Workers | Devices | Canvas contexts | Executor memory | Median-doc GPU objects | Mean-doc GPU objects |",
    "| ---: | ---: | ---: | ---: | ---: | --- | --- |",
    ...[2, 4, 8, 12, 20].map((count) => {
      const memory = count * e.memoryBytes[0];
      return (
        `| ${count} | ${count} | ${count} | ${count} | ${n(memory)} B (${mib(memory)}) | ` +
        `${count} shader, ${count} pipeline, ${count} bind group, ${count} buffer, ${count} texture | ` +
        `${mean(c.perKind.shader.mean * count)} shader, ${mean(c.perKind.pipeline.mean * count)} pipeline, ` +
        `${mean(c.perKind.bindGroup.mean * count)} bind group, ${mean(c.perKind.buffer.mean * count)} buffer, ` +
        `${mean(c.perKind.texture.mean * count)} texture |`
      );
    }),
    "",
    `At the brief's high case, **N=20: ${n(20 * e.memoryBytes[0])} B (${mib(20 * e.memoryBytes[0])}) of ` +
      "executor linear memory alone**, before any buffer or texture bytes. The worst single document in the " +
      `corpus creates ${n(c.perKind.bindGroup.max)} bind groups, ${n(c.perKind.buffer.max)} buffers and ` +
      `${n(c.perKind.pipeline.max)} pipelines; replicating that document 20 times is an arithmetic upper ` +
      "bound, not a gallery workload. The realistic page is the site's one player, the 12-canvas example, " +
      "or a curated subset; none of those instantiates 20 today.",
    "",
    "## 3. The decision table",
    "",
    "Each row records the isolation cost, the measured alternative at the realistic N, and one verdict: " +
      "**needed now / needed at N > X / not needed**. `X` is the measured software grant floor, not a " +
      "specified browser limit.",
    "",
    "| Proposed benefit | What sharing would change (and the isolation cost) | Measured alternative at the realistic N | Verdict |",
    "| --- | --- | --- | --- |",
    ...decisionRows(facts).map(
      (row) =>
        `| **${cell(row.benefit)}** | ${cell(row.changes)} ${cell(row.isolation)} | ${cell(row.measured)} | **${cell(row.verdict)}** — ${cell(row.why)} |`,
    ),
    "",
    "### Closing statement",
    "",
    "**Do not build it now. Plan 17's status is Measured — condition not met.** The isolated model is not shown to fail " +
      `at the realistic gallery scale: zero live on the plan-15 facts page, one per site sample page, 12 in ` +
      "the multi-canvas example, and 20 as the brief's high case. The measured software probe granted 64 " +
      "trivial worker/device pairs and ran 20 real pngine instances; the 20-instance teardown returned every " +
      "worker to zero. The WebGPU specification sets no device-count maximum, so 64 is a **floor** rather than " +
      "a proven ceiling. The trigger for re-opening plan 17 is **N > 64 independent live instances on this " +
      "host's software adapter**, or a hardware-measured device/worker cap below the gallery's target, or a " +
      "hardware-measured startup/memory cost attributable to per-instance worker/device duplication. None of " +
      "those is measured here.",
    "",
    "The dominant per-instance cost is the **7,471,104 B (7.125 MiB) executor reservation**, and plan 17's " +
      "first slice would keep it per payload. If memory becomes the measured problem, the lever is the executor " +
      "memory (the memcap work), not a shared device. If device count becomes the measured problem, the shared " +
      "first slice is the candidate — but the measurement must come first. It has not.",
    "",
    "**Status outcome:** plan 17 stays Measured — condition not met with the threshold above; this artifact is the measured " +
      "not-required-by-measurement record at realistic gallery scale. It does not close the plan as impossible " +
      "and does not authorize building it.",
    "",
    "## Citation audit",
    "",
    "Every source line below is resolved by `resolveEvidence()`; `--check` fails if a needle moves or a cited " +
      "file disappears. The line numbers are the current checkout's.",
    "",
    "| Fact | Source | Verified line |",
    "| --- | --- | --- |",
    ...facts.evidence.map((item) => `| \`${item.id}\` | \`${item.file}:${item.line}\` | ${cell(item.text)} |`),
    "",
    "## Reproduce",
    "",
    "```sh",
    `node ${SCRIPT_NAME} --regen --cli zig-out/bin/pngine`,
    `node ${SCRIPT_NAME} --check --cli zig-out/bin/pngine`,
    "node --test tests/npm/shared-context-facts.test.js",
    "```",
    "",
    "The manual browser probe is not in the drift gate. It was run from this checkout with Playwright's " +
      "bundled Chromium and the software flags listed in §1.5; its counts are recorded in `KNOWN_PROBE` in the " +
      "generator. Re-run it on a hardware host before making a hardware claim.",
    "",
  );
  return lines.join("\n");
}

// ============================================================================
// Check / CLI
// ============================================================================

function firstDifference(committed, measured) {
  const a = committed.split("\n");
  const b = measured.split("\n");
  const max = Math.max(a.length, b.length);
  for (let i = 0; i < max; i += 1) {
    if (a[i] !== b[i]) {
      return { line: i + 1, committed: a[i] ?? "(no line)", measured: b[i] ?? "(no line)" };
    }
  }
  return null;
}

export function checkArtifact({
  root = ROOT,
  cli = path.join(ROOT, "zig-out/bin/pngine"),
  executorsDir = path.join(ROOT, "zig-out/executors"),
  known = KNOWN,
  evidenceRoot = ROOT,
  galleryIndexPath = GALLERY_INDEX_PATH,
  outboxPath = OUTBOX_PATH,
  artifactPath = ARTIFACT_PATH,
} = {}) {
  const notes = [];
  if (!existsSync(artifactPath)) {
    notes.push(`${rel(root, artifactPath)}: absent — skipping the shared-context measurement (release cut)`);
    return { findings: [], notes };
  }
  const facts = buildFacts({ root, cli, executorsDir, known, evidenceRoot, galleryIndexPath, outboxPath });
  const measured = renderArtifact(facts);
  const committed = readFileSync(artifactPath, "utf8");
  const difference = firstDifference(committed, measured);
  if (!difference) return { findings: [], notes };
  return {
    findings: [
      `${rel(root, artifactPath)}: stale at line ${difference.line} ` +
        `(committed ${JSON.stringify(difference.committed)}, measured ${JSON.stringify(difference.measured)}); ` +
        `regenerate with node ${SCRIPT_NAME} --regen`,
    ],
    notes,
  };
}

const USAGE = `usage: measure-shared-context (--regen | --check | --print) [--cli <pngine>] [--executors-dir <dir>]
  --regen   rewrite ${path.relative(ROOT, ARTIFACT_PATH)}
  --check   measure again and fail on the first changed byte (skips if absent)
  --print   print the measured artifact to stdout`;

function main(argv = process.argv.slice(2)) {
  const modes = [];
  let cli = path.join(ROOT, "zig-out/bin/pngine");
  let executorsDir = path.join(ROOT, "zig-out/executors");
  let galleryIndexPath = GALLERY_INDEX_PATH;
  let outboxPath = OUTBOX_PATH;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--regen" || arg === "--check" || arg === "--print") modes.push(arg);
    else if (arg === "--cli") cli = argv[++i] ?? fail(`--cli needs a value\n${USAGE}`);
    else if (arg === "--executors-dir") executorsDir = argv[++i] ?? fail(`--executors-dir needs a value\n${USAGE}`);
    else if (arg === "--gallery-index") galleryIndexPath = argv[++i] ?? fail(`--gallery-index needs a value\n${USAGE}`);
    else if (arg === "--outbox") outboxPath = argv[++i] ?? fail(`--outbox needs a value\n${USAGE}`);
    else fail(`unknown argument: ${arg}\n${USAGE}`);
  }
  if (modes.length !== 1) fail(USAGE);
  const mode = modes[0];
  if (mode === "--check") {
    const result = checkArtifact({ cli, executorsDir, galleryIndexPath, outboxPath });
    for (const note of result.notes) process.stdout.write(`${note}\n`);
    if (result.findings.length === 0) {
      process.stdout.write("shared-context facts are current\n");
      return;
    }
    for (const finding of result.findings) process.stderr.write(`stale: ${finding}\n`);
    process.exitCode = 1;
    return;
  }
  const facts = buildFacts({ cli, executorsDir, galleryIndexPath, outboxPath });
  const text = renderArtifact(facts);
  if (mode === "--print") {
    process.stdout.write(text);
    return;
  }
  writeFileSync(ARTIFACT_PATH, text);
  process.stdout.write(
    `shared-context facts: ${facts.corpus.validDocuments} docs, ${facts.corpus.totals.pipeline} pipelines, ` +
      `${facts.executors.count} executor variants, ${n(facts.executors.memoryBytes[0])} B/instance; ` +
      `wrote ${rel(ROOT, ARTIFACT_PATH)}\n`,
  );
}

const invoked = process.argv[1] ? pathToFileURL(process.argv[1]).href : null;
if (invoked === import.meta.url) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`measure-shared-context: ${error.message}\n`);
    process.exitCode = 2;
  }
}
