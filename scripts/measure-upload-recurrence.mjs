#!/usr/bin/env node
/**
 * VGPU-09 Task 1 — measure recurring uploads before changing the lifecycle.
 *
 * For each document the plan names (textured cube, MSDF, normal map, a static
 * mip chain) plus a no-upload control, this runs the REAL compiled executor
 * through the REAL JS dispatcher over the recording fake in
 * `tests/npm/helpers/mock-gpu.js`, for 60 frames, and counts the queue writes
 * at frames 1, 2 and 60.
 *
 * What a number here means:
 *   - A call/byte count is what the recorded GPU command trace carries.
 *   - `device: "mock"` and `pixelEvidence: false`: nothing was submitted to a
 *     GPU and no pixel was read.
 *   - `compileMs` / `bootMs` are host wall-clock process/boot durations. They
 *     are NOT GPU timings and never participate in `--check`.
 *
 * `--write` regenerates the JSON artifact and the docs table; `--check`
 * recomputes both in memory and fails on the first stale field/line. The
 * checked-in paths default to:
 *   tests/fixtures/vgpu-upload-recurrence-v1.json
 *   docs/plans/vgpu/09-upload-recurrence-measurement.md
 *
 * Usage:
 *   node scripts/measure-upload-recurrence.mjs --write [--cli <pngine>]
 *   node scripts/measure-upload-recurrence.mjs --check [--cli <pngine>]
 */

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

import { extractBytecode } from "../npm/pngine/src/extract.js";
import { parsePayload, preflightPayload } from "../npm/pngine/src/loader.js";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..");
const PROGRAM = "measure-upload-recurrence";
const SCHEMA = "pngine-upload-recurrence-v1";
export const FRAMES = 60;
export const CHECKPOINTS = Object.freeze([1, 2, 60]);
export const ARTIFACT_PATH = path.join(ROOT, "tests/fixtures/vgpu-upload-recurrence-v1.json");
export const DOC_PATH = path.join(ROOT, "docs/plans/vgpu/09-upload-recurrence-measurement.md");
const DEFAULT_CLI = path.join(ROOT, "zig-out/bin/pngine");
const CANVAS = Object.freeze([512, 512]);

/**
 * The documents this measurement covers, and the per-upload lifecycle
 * reasoning the plan depends on. The measured trace must issue exactly these
 * upload kinds, in this order, on every frame; a document whose queue shape
 * changes fails the run instead of being silently re-interpreted.
 *
 * `static: true` means the source bytes cannot change between frames of one
 * loaded payload: they are compile-time payload data (a `:file`/`:bytes`
 * data blob) that no frame command mutates. A runtime patch composed by the
 * dispatcher from time/canvas/frame is time-varying and must recur.
 */
export const DOCUMENTS = Object.freeze([
  {
    name: "textured_rotating_cube",
    source: "examples/textured_rotating_cube.sjon",
    uploads: [
      {
        kind: "image-copy",
        step: "copyTexture",
        source: "cubeImage <- data d3Image (examples/assets/Di-3d.png, 512x512 PNG)",
        static: true,
        reason:
          "The bitmap is decoded once from an immutable (data :file …) payload blob; no frame command can change those bytes, so the recurring copy is static.",
      },
      {
        kind: "runtime-input",
        step: "writeInputUniforms",
        source: "pngine-inputs",
        static: false,
        reason:
          "The dispatcher composes these bytes from scene time and canvas size; the values change every frame by construction, so this write must recur.",
      },
    ],
  },
  {
    name: "webgpu_text_msdf",
    source: "examples/webgpu_text_msdf.sjon",
    uploads: [
      {
        kind: "image-copy",
        step: "copyAtlas",
        source: "fontImg <- data fontAtlas (examples/assets/ya-hei-ascii.png, 512x512 PNG)",
        static: true,
        reason:
          "The MSDF atlas is decoded once from an immutable (data :file …) payload blob; the glyph buffers are separate one-time init writes, so the recurring atlas copy is static.",
      },
      {
        kind: "runtime-input",
        step: "writeInputs",
        source: "pngine-inputs",
        static: false,
        reason:
          "Scene time and canvas size produce new values every frame; the crawl and cube both read this uniform, so the write must recur.",
      },
    ],
  },
  {
    name: "normal_map",
    source: "examples/normal_map.sjon",
    uploads: [
      {
        kind: "image-copy",
        step: "upload",
        source: "albedoBm <- data albedoImg (examples/assets/normalmap/brickwall_albedo.png)",
        static: true,
        reason:
          "The albedo bitmap comes from an immutable payload data blob; no frame command can change it, so the recurring copy is static. NOTE: the file is JPEG bytes declared image/png; the mock's structural size probe cannot decode it.",
      },
      {
        kind: "image-copy",
        step: "upload",
        source: "normalBm <- data normalImg (examples/assets/normalmap/brickwall_normal.png)",
        static: true,
        reason:
          "The normal bitmap comes from an immutable payload data blob; no frame command can change it, so the recurring copy is static. NOTE: JPEG bytes declared image/png, as above.",
      },
      {
        kind: "image-copy",
        step: "upload",
        source: "heightBm <- data heightImg (examples/assets/normalmap/brickwall_height.png)",
        static: true,
        reason:
          "The height bitmap comes from an immutable payload data blob; no frame command can change it, so the recurring copy is static. NOTE: JPEG bytes declared image/png, as above.",
      },
      {
        kind: "runtime-input",
        step: "writeInputs",
        source: "pngine-inputs",
        static: false,
        reason:
          "Scene time and canvas size produce new values every frame; the model rotation and aspect depend on them, so the write must recur.",
      },
    ],
    caveat:
      "Recorded copy bytes are the mock's structural placeholder (1x1 per copy): the assets are JPEG bytes declared image/png, which the Node size probe cannot read. The browser-decoded texel bytes are not measured here.",
  },
  {
    name: "mip_chain_view",
    source: "examples/mip_chain_view.sjon",
    uploads: [
      {
        kind: "texture-write",
        step: "upload",
        source: "potLevel0 (bytes :base64, 64x64 RGBA)",
        static: true,
        reason:
          "Level 0 is a compile-time (bytes :base64) constant; the two mip chains that follow are render passes, not uploads. The write is static.",
      },
      {
        kind: "texture-write",
        step: "upload",
        source: "npotLevel0 (bytes :base64, 100x100 RGBA)",
        static: true,
        reason:
          "The NPOT level-0 source is the same compile-time constant form; the recurring upload carries identical bytes every frame.",
      },
    ],
  },
  {
    name: "simple_triangle",
    source: "examples/simple_triangle.sjon",
    uploads: [],
  },
]);

const COUNTERFACTUAL_ASSUMPTION =
  "A one-time treatment removes the static upload calls/bytes below from every " +
  "frame after init: the source bytes are compile-time payload data, the frame " +
  "step is unconditional, no host write targets the resource after init, and no " +
  "resize/device recovery regenerates it inside the measured window.";

const COUNTERFACTUAL_FAILURE_CASES = Object.freeze([
  "A host writeTexture/writeBuffer after init targets the same resource: one-time authored content must not overwrite (or be overwritten by) host state, and the current frameWritten guard would need distinct init-written semantics.",
  "A canvas resize rebuilds a canvas-bound resource (the plan's Slice 1 refuses canvas-bound init for this reason).",
  "Payload reload or device recovery: init must run again because the loaded payload/GPU contents are new; this is rerun-on-load, not per-frame recurrence.",
  "A guarded/conditional or multi-frame document where the upload does not run on the first eligible frame; the measurement's unconditional five documents do not cover that case.",
  "A compute or render pass mutates the destination between frames while the recurring upload is what restores the authored contents; moving the upload to init would change behavior.",
]);

const BYTE_SOURCE =
  "For write_texture and authored write_buffer, the byte count is the command " +
  "operand's data_len (the exact window the dispatcher hands to WebGPU), and the " +
  "run verifies that window lies inside the executor's data section. For " +
  "copy_external_image_to_texture the command operand is the decoded image extent " +
  "x 4 bytes/texel (WebGPU external copies are 4-byte formats); the encoded image " +
  "blob size is captured from the createImageBitmap operand and reconciled " +
  "separately. Runtime patches from write_time_uniform/write_pointer_uniform " +
  "appear as the 5-argument queue.writeBuffer window and carry only that window's " +
  "width.";

// ============================================================================
// Pure table logic
// ============================================================================

/**
 * Name one queue write and its lifecycle class.
 *
 * Unknown queue writes throw: an upload this table cannot classify must stop
 * the gate rather than be dropped from the count.
 *
 * @param {{method: string, windowed?: boolean}} record
 * @returns {{kind: "texture-write"|"buffer-write"|"image-copy"|"runtime-input", static: boolean}}
 */
export function classifyWrite(record) {
  switch (record.method) {
    case "writeTexture":
      return { kind: "texture-write", static: true };
    case "writeBuffer":
      return record.windowed === true
        ? { kind: "runtime-input", static: false }
        : { kind: "buffer-write", static: true };
    case "copyExternalImageToTexture":
      return { kind: "image-copy", static: true };
    default:
      throw new Error(
        `unclassified queue write ${JSON.stringify(record.method)} — the recurrence measurement must not drop it; teach classifyWrite about it first`,
      );
  }
}

const isStaticKind = (kind) => kind === "texture-write" || kind === "buffer-write" || kind === "image-copy";

/** One frame's totals, from its classified writes. */
function frameTotals(frame) {
  const totals = {
    frame: frame.frame,
    calls: 0,
    bytes: 0,
    staticCalls: 0,
    staticBytes: 0,
    runtimeCalls: 0,
    runtimeBytes: 0,
  };
  for (const write of frame.writes) {
    const stat = write.static ?? write.kind !== "runtime-input";
    if (typeof write.bytes !== "number" || !Number.isSafeInteger(write.bytes) || write.bytes < 0) {
      throw new Error(`frame ${frame.frame}: write ${write.kind} has no integer byte count`);
    }
    totals.calls += 1;
    totals.bytes += write.bytes;
    if (stat) {
      totals.staticCalls += 1;
      totals.staticBytes += write.bytes;
    } else {
      totals.runtimeCalls += 1;
      totals.runtimeBytes += write.bytes;
    }
  }
  return totals;
}

/** A stable identity for a frame's upload shape: order, kind, bytes, lifecycle. */
function shapeOf(frame) {
  return frame.writes.map((write) => [write.kind, write.bytes, write.static ?? write.kind !== "runtime-input"]);
}

/**
 * Check every frame repeats the same upload shape, then report checkpoints
 * 1/2/60, cumulative totals over all 60 frames, and the one-time counterfactual.
 *
 * @param {{frame: number, writes: {kind: string, bytes: number, static?: boolean}[]}[]} frames
 * @param {string[]} [expectedKinds] - the document config's upload kinds, in order
 */
export function summarizeFrames(frames, expectedKinds = null) {
  if (!Array.isArray(frames) || frames.length !== FRAMES) {
    throw new Error(`expected ${FRAMES} measured frames, got ${Array.isArray(frames) ? frames.length : typeof frames}`);
  }
  const counted = frames.map((frame, index) => {
    if (!frame || frame.frame !== index + 1) {
      throw new Error(`frame ${index + 1} is labelled ${JSON.stringify(frame?.frame)}; frames must be 1..${FRAMES}`);
    }
    if (!Array.isArray(frame.writes)) throw new Error(`frame ${frame.frame}: writes is not an array`);
    for (const write of frame.writes) {
      if (!["texture-write", "buffer-write", "image-copy", "runtime-input"].includes(write.kind)) {
        throw new Error(`frame ${frame.frame}: unknown upload kind ${JSON.stringify(write.kind)}`);
      }
    }
    if (expectedKinds !== null) {
      const actual = frame.writes.map((write) => write.kind);
      if (actual.length !== expectedKinds.length || actual.some((kind, i) => kind !== expectedKinds[i])) {
        throw new Error(
          `frame ${frame.frame} issues [${actual.join(", ")}] but the document config declares [${expectedKinds.join(", ")}] — update the measurement config before trusting the table`,
        );
      }
    }
    return { ...frameTotals(frame), shape: shapeOf(frame) };
  });

  const first = counted[0];
  for (const frame of counted.slice(1)) {
    if (JSON.stringify(frame.shape) !== JSON.stringify(first.shape)) {
      throw new Error(
        `frame ${frame.frame} differs from frame 1 in its upload shape (${JSON.stringify(frame.shape)} vs ${JSON.stringify(first.shape)}) — the upload shape is not steady; refusing to summarise`,
      );
    }
  }

  const cumulative = {
    calls: 0,
    bytes: 0,
    staticCalls: 0,
    staticBytes: 0,
    runtimeCalls: 0,
    runtimeBytes: 0,
  };
  for (const frame of counted) {
    cumulative.calls += frame.calls;
    cumulative.bytes += frame.bytes;
    cumulative.staticCalls += frame.staticCalls;
    cumulative.staticBytes += frame.staticBytes;
    cumulative.runtimeCalls += frame.runtimeCalls;
    cumulative.runtimeBytes += frame.runtimeBytes;
  }

  const checkpointFrames = CHECKPOINTS.map((number) => {
    const totals = counted[number - 1];
    return {
      frame: totals.frame,
      calls: totals.calls,
      bytes: totals.bytes,
      staticCalls: totals.staticCalls,
      staticBytes: totals.staticBytes,
      runtimeCalls: totals.runtimeCalls,
      runtimeBytes: totals.runtimeBytes,
    };
  });

  return {
    steady: true,
    checkpoints: [...CHECKPOINTS],
    frames: checkpointFrames,
    cumulative,
    counterfactual: {
      removedCallsOver60: cumulative.staticCalls,
      removedBytesOver60: cumulative.staticBytes,
    },
  };
}

// ============================================================================
// Artifact comparison
// ============================================================================

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);

function show(value) {
  if (value === undefined) return "(absent)";
  return typeof value === "string" ? JSON.stringify(value) : JSON.stringify(value);
}

/** Compare two JSON values, naming every differing path. */
function diffValue(expected, actual, at, findings, prefix) {
  if (expected === undefined && actual === undefined) return;
  if (isObject(expected) && isObject(actual)) {
    const keys = [...new Set([...Object.keys(expected), ...Object.keys(actual)])].sort();
    for (const key of keys) {
      diffValue(expected[key], actual[key], at ? `${at}.${key}` : key, findings, prefix);
    }
    return;
  }
  if (Array.isArray(expected) && Array.isArray(actual)) {
    const length = Math.max(expected.length, actual.length);
    for (let index = 0; index < length; index += 1) {
      diffValue(expected[index], actual[index], `${at}[${index}]`, findings, prefix);
    }
    return;
  }
  if (JSON.stringify(expected) !== JSON.stringify(actual)) {
    findings.push(`${prefix}${at}: artifact ${show(expected)}, measured ${show(actual)}`);
  }
}

/**
 * Compare the committed artifact with a fresh measurement. The machine-
 * dependent `provenance` block (timestamps, toolchain, host wall-clock
 * compile/boot durations) is deliberately excluded.
 *
 * @returns {{findings: string[], comparedDocuments: number}}
 */
export function compareArtifacts(expected, actual) {
  const findings = [];
  if (!isObject(expected)) {
    return { findings: ["artifact: the committed artifact is not a JSON object"], comparedDocuments: 0 };
  }
  if (!isObject(actual)) {
    return { findings: ["measurement: the fresh measurement is not a JSON object"], comparedDocuments: 0 };
  }
  if (expected.schema !== actual.schema) {
    findings.push(`schema: artifact ${show(expected.schema)}, measured ${show(actual.schema)}`);
  }

  for (const key of [...new Set([...Object.keys(expected), ...Object.keys(actual)])].sort()) {
    if (key === "provenance" || key === "documents" || key === "schema") continue;
    diffValue(expected[key], actual[key], key, findings, "");
  }

  if (!Array.isArray(expected.documents)) {
    findings.push("artifact.documents: not an array");
    return { findings, comparedDocuments: 0 };
  }
  if (!Array.isArray(actual.documents)) {
    findings.push("measurement.documents: not an array");
    return { findings, comparedDocuments: 0 };
  }
  const actualByName = new Map(actual.documents.map((doc) => [doc?.name, doc]));
  const expectedNames = new Set();
  for (const doc of expected.documents) {
    const name = doc?.name;
    if (typeof name !== "string") {
      findings.push("artifact.documents: an entry has no name");
      continue;
    }
    expectedNames.add(name);
    const measured = actualByName.get(name);
    if (!measured) {
      findings.push(`document "${name}": missing from the fresh measurement`);
      continue;
    }
    diffValue(doc, measured, "", findings, `document "${name}": `);
  }
  for (const doc of actual.documents) {
    if (!expectedNames.has(doc?.name)) {
      findings.push(`document ${JSON.stringify(doc?.name)}: present in the fresh measurement but not in the artifact`);
    }
  }
  return { findings, comparedDocuments: expected.documents.length };
}

// ============================================================================
// Measurement
// ============================================================================

/** A PNG or JPEG header dimension probe — a size probe, never pixel decode. */
export function probeEncodedExtent(bytes) {
  if (
    bytes.length >= 24 &&
    bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47 &&
    bytes[4] === 0x0d && bytes[5] === 0x0a && bytes[6] === 0x1a && bytes[7] === 0x0a
  ) {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    return { format: "png", width: view.getUint32(16, false), height: view.getUint32(20, false) };
  }
  if (bytes.length >= 4 && bytes[0] === 0xff && bytes[1] === 0xd8) {
    let offset = 2;
    while (offset + 9 < bytes.length) {
      while (offset < bytes.length && bytes[offset] !== 0xff) offset += 1;
      while (offset < bytes.length && bytes[offset] === 0xff) offset += 1;
      if (offset >= bytes.length) break;
      const marker = bytes[offset];
      offset += 1;
      if (marker === 0xd8 || marker === 0xd9 || (marker >= 0xd0 && marker <= 0xd7) || marker === 0x01) continue;
      if (offset + 1 >= bytes.length) break;
      const length = (bytes[offset] << 8) | bytes[offset + 1];
      if (length < 2) break;
      const isSof =
        marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc;
      if (isSof && offset + 7 < bytes.length) {
        return {
          format: "jpeg",
          height: (bytes[offset + 3] << 8) | bytes[offset + 4],
          width: (bytes[offset + 5] << 8) | bytes[offset + 6],
        };
      }
      offset += length;
    }
    return { format: "jpeg", width: null, height: null };
  }
  return { format: "unknown", width: null, height: null };
}

function sha256File(file) {
  return createHash("sha256").update(fs.readFileSync(file)).digest("hex");
}

function gitHead() {
  try {
    return execFileSync("git", ["rev-parse", "HEAD"], { cwd: ROOT, encoding: "utf8" }).trim();
  } catch {
    return "unavailable";
  }
}

function compileFailure(source, error) {
  const stderr = typeof error.stderr === "string" ? error.stderr : "";
  const tail = stderr.trim().split("\n").filter(Boolean).slice(-8).join("\n");
  return new Error(
    `${source}: pngine compile failed (exit ${error.status ?? "unknown"})${tail ? ` — stderr tail:\n${tail}` : ""}`,
  );
}

/**
 * Compile one document with the current CLI, boot its embedded executor
 * through the real dispatcher, run 60 frames, and return the measured row.
 *
 * @param {{name: string, source: string, uploads: {kind: string, static: boolean, step: string, source: string, reason: string}[], caveat?: string}} config
 * @param {{cli: string, workDir: string, root?: string}} options
 */
export async function measureDocument(config, options) {
  const root = options.root ?? ROOT;
  const cli = options.cli;
  const workDir = options.workDir;
  if (!fs.existsSync(cli)) throw new Error(`cli not found at ${cli} — run zig build`);
  fs.mkdirSync(workDir, { recursive: true });

  const sourceFile = path.resolve(root, config.source);
  if (!fs.existsSync(sourceFile)) throw new Error(`${config.source}: document not found at ${sourceFile}`);
  const artifactFile = path.join(workDir, `${config.name}.png`);

  const compileStart = process.hrtime.bigint();
  try {
    execFileSync(cli, [sourceFile, "-o", artifactFile], {
      cwd: root,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      maxBuffer: 64 * 1024 * 1024,
    });
  } catch (error) {
    throw compileFailure(config.source, error);
  }
  const compileMs = Number(process.hrtime.bigint() - compileStart) / 1e6;

  const artifactBytes = fs.statSync(artifactFile).size;
  const payload = await extractBytecode(new Uint8Array(fs.readFileSync(artifactFile)));
  const info = parsePayload(payload);

  // Loaded lazily: tests/ is stripped in a release cut, where `--check` must
  // be able to report the absent artifact and skip without importing the
  // recording fake or the boot harness.
  const [{ bootPayload }, { installGlobals }] = await Promise.all([
    import("../tests/npm/helpers/boot-payload.js"),
    import("../tests/npm/helpers/mock-gpu.js"),
  ]);
  installGlobals();
  const restoreCreateImageBitmap = globalThis.createImageBitmap;
  const imageByBitmap = new WeakMap();
  const capturedImages = [];
  globalThis.createImageBitmap = async function measureImage(blob) {
    const bytes = new Uint8Array(await blob.arrayBuffer());
    const bitmap = await restoreCreateImageBitmap(blob);
    const meta = {
      id: capturedImages.length,
      mime: blob.type,
      encodedBytes: bytes.length,
      probe: probeEncodedExtent(bytes),
    };
    capturedImages.push(meta);
    imageByBitmap.set(bitmap, meta);
    return bitmap;
  };

  try {
    const bootStart = process.hrtime.bigint();
    const h = await bootPayload(payload);
    const bootMs = Number(process.hrtime.bigint() - bootStart) / 1e6;

    const plan = preflightPayload(info, h.wasm);
    const dataSectionBytes = plan.dataLen;
    const dataBase = h.wasm.getDataPtr();

    const initLines = h.recorder.lines.filter(
      (line) => line.startsWith("queue.writeTexture(") || line.startsWith("queue.copyExternalImageToTexture("),
    );
    if (initLines.length > 0) {
      throw new Error(
        `${config.name}: init phase issued ${initLines.length} texture upload(s); this generator only accounts for recurring texture writes and must be extended before the table is trusted`,
      );
    }
    const initBufferWrites = h.recorder.queueWrites().slice();
    const init = {
      calls: initBufferWrites.length,
      bytes: initBufferWrites.reduce((total, write) => total + write.bytes.byteLength, 0),
    };

    const queue = h.recorder.device.queue;
    const original = {
      writeBuffer: queue.writeBuffer,
      writeTexture: queue.writeTexture,
      copyExternalImageToTexture: queue.copyExternalImageToTexture,
    };
    let records = [];
    queue.writeBuffer = function measuredWriteBuffer(buffer, offset, data, dataOffset, size) {
      const windowed = dataOffset !== undefined && size !== undefined;
      const bytes = windowed ? size * (data.BYTES_PER_ELEMENT ?? 1) : data.byteLength;
      records.push({
        method: "writeBuffer",
        windowed,
        bytes,
        sourceOffset: data?.byteOffset ?? null,
      });
      return original.writeBuffer.apply(this, arguments);
    };
    queue.writeTexture = function measuredWriteTexture(destination, data, layout, size) {
      records.push({
        method: "writeTexture",
        bytes: data.byteLength,
        sourceOffset: data.byteOffset,
        extent: [...size],
        mipLevel: destination.mipLevel,
      });
      return original.writeTexture.apply(this, arguments);
    };
    queue.copyExternalImageToTexture = function measuredCopyExternal(sourceDescriptor, destination, size) {
      // WebGPU's call shape is ({ source: bitmap }, destination, size); the
      // recording mock records the whole descriptor. Accept the bare bitmap
      // too so a future direct caller is still measured.
      const bitmap = sourceDescriptor?.source ?? sourceDescriptor;
      const image = imageByBitmap.get(bitmap) ?? null;
      records.push({
        method: "copyExternalImageToTexture",
        bytes: size[0] * size[1] * 4,
        extent: [...size],
        mipLevel: destination.mipLevel,
        image,
        mockExtent: [bitmap?.width, bitmap?.height],
      });
      return original.copyExternalImageToTexture.apply(this, arguments);
    };
    for (const method of ["copyBufferToTexture", "copyTextureToTexture", "copyBufferToBuffer"]) {
      const fn = queue[method];
      if (typeof fn !== "function") continue;
      queue[method] = function measuredOther() {
        records.push({ method, bytes: 0 });
        return fn.apply(this, arguments);
      };
    }

    const measuredFrames = [];
    for (let frame = 1; frame <= FRAMES; frame += 1) {
      records = [];
      await h.render(frame / FRAMES);
      const writes = records.map((record) => {
        const classification = classifyWrite(record);
        const sourceOffset = record.sourceOffset;
        const inDataSection =
          classification.kind === "texture-write" || classification.kind === "buffer-write"
            ? sourceOffset !== null &&
              sourceOffset >= dataBase &&
              sourceOffset + record.bytes <= dataBase + dataSectionBytes
            : false;
        return {
          ...record,
          ...classification,
          dataSectionOffset: inDataSection ? sourceOffset - dataBase : null,
          dataInSection: inDataSection,
        };
      });
      measuredFrames.push({ frame, writes });
    }

    const expectedKinds = config.uploads.map((upload) => upload.kind);
    const summary = summarizeFrames(measuredFrames, expectedKinds);
    const firstFrame = measuredFrames[0];

    const uploads = config.uploads.map((upload, index) => {
      const write = firstFrame.writes[index];
      if (!write) throw new Error(`${config.name}: config declares more uploads than frame 1 issued`);
      const expectedStatic = upload.static ?? upload.kind !== "runtime-input";
      if (write.static !== expectedStatic) {
        throw new Error(
          `${config.name}: ${upload.step} ${upload.kind} was classified ${write.static ? "static" : "time-varying"} but the config says ${expectedStatic ? "static" : "time-varying"}`,
        );
      }
      const record = {
        kind: upload.kind,
        step: upload.step,
        source: upload.source,
        static: expectedStatic,
        bytesPerFrame: write.bytes,
        reason: upload.reason,
      };
      if (upload.kind === "image-copy") {
        record.extent = write.extent;
        record.mockExtent = write.mockExtent;
        record.encoded = write.image
          ? {
              mime: write.image.mime,
              bytes: write.image.encodedBytes,
              probe: write.image.probe,
            }
          : null;
      } else if (upload.kind === "texture-write") {
        record.extent = write.extent;
        record.mipLevel = write.mipLevel;
        record.dataSectionOffset = write.dataSectionOffset;
      } else if (upload.kind === "buffer-write") {
        record.dataSectionOffset = write.dataSectionOffset;
      }
      return record;
    });

    const dataSectionReferencedBytes = firstFrame.writes
      .filter((write) => isStaticKind(write.kind) && write.dataInSection)
      .reduce((total, write) => total + write.bytes, 0);
    const encodedImageBlobBytes = capturedImages.reduce((total, image) => total + image.encodedBytes, 0);
    const dataSectionUnreferencedBytes =
      dataSectionBytes - dataSectionReferencedBytes - encodedImageBlobBytes - init.bytes;
    if (dataSectionUnreferencedBytes < 0) {
      throw new Error(
        `${config.name}: data section is ${dataSectionBytes} bytes but referenced windows (${dataSectionReferencedBytes}) + encoded images (${encodedImageBlobBytes}) + init writes (${init.bytes}) exceed it`,
      );
    }

    const first = summary.frames[0];
    const encodedExtentBytesPerFrame = uploads
      .filter((upload) => upload.kind === "image-copy" && upload.encoded?.probe?.width)
      .reduce(
        (total, upload) => total + upload.encoded.probe.width * upload.encoded.probe.height * 4,
        0,
      );
    const row = {
      name: config.name,
      source: config.source,
      artifactBytes,
      payloadBytes: payload.length,
      executorBytes: info.executor?.length ?? 0,
      dataSectionBytes,
      dataSectionReferencedBytes,
      encodedImageBlobBytes,
      encodedExtentBytesPerFrame,
      dataSectionUnreferencedBytes,
      init,
      steady: summary.steady,
      frames: summary.frames,
      cumulative: summary.cumulative,
      static: { calls: first.staticCalls, bytes: first.staticBytes },
      runtime: { calls: first.runtimeCalls, bytes: first.runtimeBytes },
      counterfactual: summary.counterfactual,
      uploads,
      images: capturedImages,
    };
    if (config.caveat) row.caveat = config.caveat;
    row.timings = {
      kind: "host-wall-clock",
      gpuTiming: false,
      compileMs: Math.round(compileMs * 1000) / 1000,
      bootMs: Math.round(bootMs * 1000) / 1000,
    };
    return row;
  } finally {
    globalThis.createImageBitmap = restoreCreateImageBitmap;
  }
}

// ============================================================================
// Report assembly and rendering
// ============================================================================

/** Assemble the checked-in JSON shape; per-document timings move to provenance. */
export function assembleReport(rows, provenance) {
  const documents = rows.map(({ timings, ...row }) => row);
  const timings = Object.fromEntries(rows.map((row) => [row.name, row.timings]));
  return {
    schema: SCHEMA,
    measurement: {
      what: "Queue-write commands and scheduled bytes for the VGPU-09 upload-recurrence decision.",
      whatItIsNot: "Not a GPU timing and not pixel evidence.",
      device: "mock",
      pixelEvidence: false,
      runtime:
        "The real compiled executor of each document driven through the real JS dispatcher (npm/pngine/src/gpu.js) over tests/npm/helpers/mock-gpu.js.",
      frames: FRAMES,
      checkpoints: [...CHECKPOINTS],
      canvas: [...CANVAS],
      frameTime: "t = frame / 60 seconds, frames numbered 1..60 after init",
      byteSource: BYTE_SOURCE,
      counterfactualAssumption: COUNTERFACTUAL_ASSUMPTION,
      counterfactualFailureCases: [...COUNTERFACTUAL_FAILURE_CASES],
      timingPolicy:
        "compileMs is the host wall clock of `pngine <document> -o <artifact>` (compile + export); bootMs is the host wall clock of init + first execute. Neither is a GPU timing, and both are excluded from --check.",
      scheduledBytesNote:
        "Bytes are scheduled upload bytes from the recorded command operands, not a host heap-allocation measurement.",
    },
    provenance: {
      ...provenance,
      timings,
    },
    documents,
  };
}

const group = (value) => String(value).replace(/\B(?=(\d{3})+(?!\d))/g, ",");

function renderUpload(upload) {
  const where = upload.source ? `, source ${upload.source}` : "";
  const lifecycle = upload.static ? "static" : "time-varying";
  let detail = "";
  if (upload.encoded) {
    const encoded = upload.encoded;
    const probe = encoded.probe;
    const probeText =
      probe && probe.width !== null && probe.height !== null
        ? `; encoded ${probe.format} probe ${probe.width}x${probe.height}`
        : probe
          ? `; encoded ${probe.format} extent unreadable`
          : "";
    detail = ` Encoded image: ${group(encoded.bytes)} B ${JSON.stringify(encoded.mime)}${probeText}.`;
  } else if (upload.dataSectionOffset !== null && upload.dataSectionOffset !== undefined) {
    detail = ` Operand window starts at data-section offset ${group(upload.dataSectionOffset)}.`;
  }
  return `- **${upload.kind}** (\`${upload.step}\`${where}, ${group(upload.bytesPerFrame)} B/frame): ${lifecycle}. ${upload.reason}${detail}`;
}

/**
 * Render the checked-in Markdown table. Deterministic: no timestamps, no
 * host wall-clock values, no absolute paths.
 */
export function renderMarkdown(report) {
  const docs = report.documents;
  const lines = [];
  lines.push("# VGPU-09 upload recurrence measurement");
  lines.push("");
  lines.push(
    "**What this is:** the queue-write calls and scheduled bytes the compiled document issues at frames 1, 2 and 60, measured from the recorded mock/dispatch command trace. **What this is not:** command counts and scheduled bytes only — not a GPU timing, not a submission, and not pixel evidence. No frame reached a GPU and no pixel was read; wall-clock compile/boot durations live only in the JSON provenance and are excluded from the drift comparison.",
  );
  lines.push("");
  lines.push(`- Device: \`${report.measurement.device}\` (\`pixelEvidence: ${report.measurement.pixelEvidence}\`)`);
  lines.push(`- Frames: 1..${report.measurement.frames}, canvas ${(report.measurement.canvas ?? CANVAS)[0]}x${(report.measurement.canvas ?? CANVAS)[1]}, \`t = frame / 60\` seconds`);
  lines.push(`- Checkpoints: ${report.measurement.checkpoints.join(", ")} (1-based \`frame()\` calls after \`init\`)`);
  lines.push(
    "- Counted: queue writes only — `write_texture`, authored `write_buffer`, the 5-argument runtime-input `write_buffer` window, and `copy_external_image_to_texture`. Render passes (including mip generation) are not uploads and are not counted.",
  );
  lines.push(`- Byte source: ${report.measurement.byteSource ?? BYTE_SOURCE}`);
  if (report.measurement.scheduledBytesNote) lines.push(`- ${report.measurement.scheduledBytesNote}`);
  lines.push("");
  lines.push("## Uploads at the requested frames");
  lines.push("");
  lines.push(
    "The totals include the time-varying runtime patches; the static/time-varying split follows. Frames 1, 2 and 60 are the same shape or the run refuses to produce a table.",
  );
  lines.push("");
  lines.push("| Document | Calls @1 | Bytes @1 | Calls @2 | Bytes @2 | Calls @60 | Bytes @60 | Steady |");
  lines.push("| --- | --- | --- | --- | --- | --- | --- | --- |");
  for (const doc of docs) {
    const byFrame = new Map(doc.frames.map((frame) => [frame.frame, frame]));
    const [one, two, sixty] = report.measurement.checkpoints.map((number) => byFrame.get(number));
    lines.push(
      `| ${doc.name} | ${one.calls} | ${group(one.bytes)} | ${two.calls} | ${group(two.bytes)} | ${sixty.calls} | ${group(sixty.bytes)} | ${doc.steady ? "yes" : "no"} |`,
    );
  }
  lines.push("");
  lines.push("## Static versus time-varying");
  lines.push("");
  lines.push(
    "A static upload's source bytes are compile-time payload data that no frame command mutates. A time-varying upload is composed per frame by the dispatcher (scene time/canvas/frame inputs) or could be changed by a host write; it must recur.",
  );
  lines.push("");
  lines.push(
    "| Document | Static calls/frame | Static bytes/frame | Time-varying calls/frame | Time-varying bytes/frame | Static calls/60 | Static bytes/60 | Time-varying calls/60 | Time-varying bytes/60 |",
  );
  lines.push("| --- | --- | --- | --- | --- | --- | --- | --- | --- |");
  for (const doc of docs) {
    lines.push(
      `| ${doc.name} | ${doc.static.calls} | ${group(doc.static.bytes)} | ${doc.runtime.calls} | ${group(doc.runtime.bytes)} | ${group(doc.cumulative.staticCalls)} | ${group(doc.cumulative.staticBytes)} | ${group(doc.cumulative.runtimeCalls)} | ${group(doc.cumulative.runtimeBytes)} |`,
    );
  }
  lines.push("");
  lines.push("## Payload and startup");
  lines.push("");
  lines.push(
    "Artifact/payload/executor/data-section bytes are exact file or section sizes. `Init queue writes` are the one-time buffer uploads `init()` already issues today (for `:data` buffers); the table's point is which writes still recur.",
  );
  lines.push("");
  lines.push("| Document | PNG artifact (B) | PNGB payload (B) | Embedded executor (B) | Data section (B) | Init queue writes | Init bytes |");
  lines.push("| --- | --- | --- | --- | --- | --- | --- |");
  for (const doc of docs) {
    lines.push(
      `| ${doc.name} | ${group(doc.artifactBytes)} | ${group(doc.payloadBytes)} | ${group(doc.executorBytes)} | ${group(doc.dataSectionBytes)} | ${doc.init.calls} | ${group(doc.init.bytes)} |`,
    );
  }
  lines.push("");
  lines.push("## Data-section reconciliation");
  lines.push("");
  lines.push(
    "Static `write_texture`/`write_buffer` operands are windows inside the executor's data section; the run verifies each window's bounds and records its offset. Encoded image blobs are the `createImageBitmap` operands (`copy_external_image_to_texture` carries a bitmap, not a data-section pointer). What remains is data-section framing/other payload data no recorded upload reads.",
  );
  lines.push("");
  lines.push(
    "| Document | Data section (B) | Static data-section windows (B) | Encoded image blobs (B) | Init upload bytes (B) | Unreferenced (B) |",
  );
  lines.push("| --- | --- | --- | --- | --- | --- |");
  for (const doc of docs) {
    lines.push(
      `| ${doc.name} | ${group(doc.dataSectionBytes)} | ${group(doc.dataSectionReferencedBytes)} | ${group(doc.encodedImageBlobBytes ?? 0)} | ${group(doc.init.bytes)} | ${group(doc.dataSectionUnreferencedBytes)} |`,
    );
  }
  lines.push("");
  lines.push("## Per-upload lifecycle reasoning");
  lines.push("");
  for (const doc of docs) {
    lines.push(`### ${doc.name}`);
    lines.push("");
    lines.push(`Source: \`${doc.source}\``);
    lines.push("");
    if (doc.uploads.length === 0) {
      lines.push("- No uploads: this is the zero row (control). Every measured frame issues zero queue writes.");
    } else {
      for (const upload of doc.uploads) lines.push(renderUpload(upload));
    }
    lines.push("");
  }
  lines.push("## Counterfactual over 60 frames");
  lines.push("");
  lines.push(
    "The arithmetic is `static calls/bytes per frame x 60`, taken from the 60 measured frames (not an estimate). A one-time treatment removes exactly the static uploads below; it does not remove the time-varying patches.",
  );
  lines.push("");
  lines.push(`Assumption: ${report.measurement.counterfactualAssumption ?? COUNTERFACTUAL_ASSUMPTION}`);
  lines.push("");
  for (const failureCase of report.measurement.counterfactualFailureCases ?? COUNTERFACTUAL_FAILURE_CASES) {
    lines.push(`- Failure case: ${failureCase}`);
  }
  lines.push("");
  lines.push("| Document | Static calls/frame | Static bytes/frame | Removed calls/60 | Removed bytes/60 |");
  lines.push("| --- | --- | --- | --- | --- |");
  for (const doc of docs) {
    lines.push(
      `| ${doc.name} | ${doc.static.calls} | ${group(doc.static.bytes)} | ${group(doc.counterfactual.removedCallsOver60)} | ${group(doc.counterfactual.removedBytesOver60)} |`,
    );
  }
  lines.push("");
  for (const doc of docs) {
    if (doc.caveat) {
      lines.push(`> **${doc.name} byte caveat.** ${doc.caveat}`);
      const mismatched = doc.uploads.filter(
        (upload) =>
          upload.kind === "image-copy" &&
          upload.encoded?.probe?.width &&
          upload.encoded.probe.width * upload.encoded.probe.height * 4 !== upload.bytesPerFrame,
      );
      if (mismatched.length > 0) {
        const extents = [...new Set(mismatched.map((upload) => `${upload.encoded.probe.width}x${upload.encoded.probe.height}`))].join(", ");
        const formats = [...new Set(mismatched.map((upload) => upload.encoded.probe.format))].join(", ");
        const mimes = [...new Set(mismatched.map((upload) => JSON.stringify(upload.encoded.mime)))].join(", ");
        lines.push(
          `> The encoded ${formats} headers say ${extents} (declared mime ${mimes}), so a browser decode would carry ${group(doc.encodedExtentBytesPerFrame ?? 0)} B/frame; that is a header-size estimate, not a measured upload.`,
        );
      }
      lines.push("");
    }
  }
  while (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
  return `${lines.join("\n")}\n`;
}

// ============================================================================
// CLI
// ============================================================================

const USAGE = `usage: ${PROGRAM} (--write | --check) [--cli <pngine>] [--artifact <json>] [--doc <md>]

  --write           measure and rewrite the JSON artifact and Markdown table
  --check           measure in memory and fail on the first stale field/line
  --cli <path>      pngine CLI (default: zig-out/bin/pngine)
  --artifact <path> JSON artifact (default: ${path.relative(ROOT, ARTIFACT_PATH)})
  --doc <path>      Markdown table (default: ${path.relative(ROOT, DOC_PATH)})`;

class UsageError extends Error {}

function parseArgs(argv) {
  const options = { mode: null, cli: DEFAULT_CLI, artifact: ARTIFACT_PATH, doc: DOC_PATH, help: false };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--write" || arg === "--check") {
      if (options.mode && options.mode !== arg.slice(2)) throw new UsageError("--write and --check are mutually exclusive");
      options.mode = arg.slice(2);
    } else if (arg === "--cli" || arg === "--artifact" || arg === "--doc") {
      if (index + 1 >= argv.length) throw new UsageError(`${arg} needs a value`);
      options[arg.slice(2)] = argv[index + 1];
      index += 1;
    } else if (arg === "--help" || arg === "-h") {
      options.help = true;
    } else {
      throw new UsageError(`unknown argument ${JSON.stringify(arg)}`);
    }
  }
  if (options.help) return options;
  if (!options.mode) throw new UsageError("one of --write or --check is required");
  return options;
}

/**
 * Measure every configured document.
 * @returns {Promise<{report: object, rows: object[]}>}
 */
export async function measureAll({ cli, root = ROOT, workDir = null } = {}) {
  const dir = workDir ?? fs.mkdtempSync(path.join(os.tmpdir(), "pngine-upload-recurrence-"));
  const cleanup = workDir === null;
  try {
    const rows = [];
    for (const config of DOCUMENTS) {
      rows.push(await measureDocument(config, { cli, root, workDir: dir }));
    }
    const report = assembleReport(rows, {
      generatedAt: new Date().toISOString(),
      node: process.version,
      gitHead: gitHead(),
      cli,
      cliSha256: sha256File(cli),
    });
    return { report, rows };
  } finally {
    if (cleanup) fs.rmSync(dir, { recursive: true, force: true });
  }
}

function firstDifference(actual, expected) {
  const length = Math.max(actual.length, expected.length);
  for (let index = 0; index < length; index += 1) {
    if (actual[index] === expected[index]) continue;
    return {
      line: index + 1,
      actual: actual[index] ?? "(no line)",
      expected: expected[index] ?? "(no line)",
    };
  }
  return null;
}

/**
 * The drift gate: compare both committed artifacts with a fresh measurement.
 * Missing-both is the release cut (tests/ and docs/plans are stripped); a
 * half-present pair is a failure.
 */
export async function checkArtifacts({ cli = DEFAULT_CLI, artifactPath = ARTIFACT_PATH, docPath = DOC_PATH, root = ROOT } = {}) {
  const findings = [];
  const notes = [];
  const artifactPresent = fs.existsSync(artifactPath);
  const docPresent = fs.existsSync(docPath);
  if (!artifactPresent && !docPresent) {
    notes.push(
      `upload-recurrence artifact and table are both absent — skipping the measurement (the release cut strips tests/ and docs/plans/).`,
    );
    return { findings, notes };
  }
  if (!artifactPresent) findings.push(`${path.relative(root, artifactPath)}: missing while the Markdown table is present`);
  if (!docPresent) findings.push(`${path.relative(root, docPath)}: missing while the JSON artifact is present`);
  if (findings.length > 0) return { findings, notes };

  const { report } = await measureAll({ cli, root });
  let committed = null;
  try {
    committed = JSON.parse(fs.readFileSync(artifactPath, "utf8"));
  } catch (error) {
    findings.push(`${path.relative(root, artifactPath)}: cannot read/parse the committed artifact — ${error.message}`);
  }
  if (committed !== null) {
    findings.push(...compareArtifacts(committed, report).findings);
  }

  const expectedText = renderMarkdown(report).split("\n");
  const actualText = fs.readFileSync(docPath, "utf8").split("\n");
  const difference = firstDifference(actualText, expectedText);
  if (difference) {
    findings.push(
      `${path.relative(root, docPath)}: table is stale at line ${difference.line}: expected ${JSON.stringify(difference.expected)}, found ${JSON.stringify(difference.actual)}`,
    );
  }
  return { findings, notes };
}

async function main(argv = process.argv.slice(2)) {
  let options;
  try {
    options = parseArgs(argv);
  } catch (error) {
    console.error(`Error: ${error.message}`);
    console.error(USAGE);
    process.exitCode = 2;
    return;
  }
  if (options.help) {
    console.log(USAGE);
    return;
  }
  if (options.mode === "check") {
    let result;
    try {
      result = await checkArtifacts({
        cli: options.cli,
        artifactPath: options.artifact,
        docPath: options.doc,
      });
    } catch (error) {
      console.error(`Error: ${error.message}`);
      process.exitCode = 1;
      return;
    }
    for (const note of result.notes) console.log(note);
    if (result.findings.length > 0) {
      for (const finding of result.findings) console.error(finding);
      console.error(`${result.findings.length} stale field(s)/line(s) — regenerate with: node scripts/${PROGRAM}.mjs --write`);
      process.exitCode = 1;
      return;
    }
    console.log(
      `upload-recurrence artifact is current (${DOCUMENTS.length} documents, frames ${CHECKPOINTS.join("/")}, ${FRAMES}-frame totals).`,
    );
    return;
  }

  let measured;
  try {
    measured = await measureAll({ cli: options.cli });
  } catch (error) {
    console.error(`Error: ${error.message}`);
    process.exitCode = 1;
    return;
  }
  fs.mkdirSync(path.dirname(options.artifact), { recursive: true });
  fs.mkdirSync(path.dirname(options.doc), { recursive: true });
  fs.writeFileSync(options.artifact, `${JSON.stringify(measured.report, null, 2)}\n`);
  fs.writeFileSync(options.doc, renderMarkdown(measured.report));
  for (const row of measured.rows) {
    const first = row.frames[0];
    console.log(
      `${row.name}: ${first.calls} upload calls (${first.staticCalls} static) / ${group(first.bytes)} B at frame 1; ` +
        `${group(row.counterfactual.removedCallsOver60)} calls / ${group(row.counterfactual.removedBytesOver60)} B removable over 60 frames`,
    );
  }
  console.log(`wrote ${path.relative(ROOT, options.artifact)}`);
  console.log(`wrote ${path.relative(ROOT, options.doc)}`);
}

const invoked = process.argv[1] ? pathToFileURL(process.argv[1]).href : null;
if (invoked === import.meta.url) {
  main().catch((error) => {
    console.error(`Error: ${error.stack ?? error.message}`);
    process.exitCode = 1;
  });
}
