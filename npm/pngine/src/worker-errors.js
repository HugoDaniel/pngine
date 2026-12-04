// Worker error message → Error mapping, shared by init.js and viewer-init.js
// so the dev and viewer profiles route errors to options.onError identically.
//
// Worker error message types:
//   "error"        — fatal worker exception (init/load/draw)
//   "shader-error" — WGSL compilation error from getCompilationInfo()
//   "gpu-error"    — WebGPU uncaptured error (validation/out-of-memory)
//   "device-lost"  — the GPUDevice was lost (driver reset, TDR, eviction)

import { PngineGPUError, PngineInitError, PngineShaderError } from "./errors.js";

/**
 * @typedef {object} WorkerErrorMessage
 * @property {string} type
 * @property {string} [message]
 * @property {number} [lineNum]   WGSL line, shader-error only
 * @property {number} [linePos]   WGSL column, shader-error only
 * @property {string} [context]   offending source line, shader-error only
 * @property {string} [source]    "validation" | "out-of-memory" | "device-lost" | "init" | …
 * @property {string} [code]      the underlying refusal's stable code (e.g. "malformed-image")
 */

/**
 * An Error carrying the extra fields the host contract promises: a
 * PngineShaderError has lineNum/linePos/context, a PngineGPUError has source.
 * They are part of the documented onError surface (see viewer-init.js), not
 * incidental — hence a named type rather than loose property writes.
 *
 * @typedef {Error & {lineNum?: number, linePos?: number, context?: string, source?: string, code?: string}} PngineError
 */

/**
 * Convert a worker message into an Error for the onError callback.
 * Returns null for non-error messages.
 *
 * @param {WorkerErrorMessage} data - Worker message data
 * @returns {PngineError|null}
 */
export function workerErrorFromMessage(data) {
  if (!data) return null;
  if (data.type === "error") {
    // A worker "error" is the fatal path (init/load/draw). Preserve the typed
    // halves worker-core now attaches: an INIT failure carries source "init"
    // and the underlying code (a decoder's "malformed-image", …), so the host
    // can tell a refused init from a generic worker exception.
    if (data.source === "init") {
      return new PngineInitError(/** @type {string} */ (data.message), { code: data.code });
    }
    const err = /** @type {PngineError} */ (new Error(data.message));
    if (data.source !== undefined) err.source = data.source;
    if (data.code !== undefined) err.code = data.code;
    return err;
  }
  if (data.type === "shader-error") {
    return new PngineShaderError(
      `Shader compilation error at line ${data.lineNum}:${data.linePos}: ${data.message}`,
      {
        lineNum: /** @type {number} */ (data.lineNum),
        linePos: /** @type {number} */ (data.linePos),
        context: /** @type {string} */ (data.context),
      },
    );
  }
  if (data.type === "gpu-error") {
    return new PngineGPUError(/** @type {string} */ (data.message), {
      source: /** @type {string} */ (data.source),
    });
  }
  // A device loss is a runtime GPU fault the host must be told about: the viewer
  // self-recovers (informational), but the dev profile stays passive until the
  // host calls restart(), so it must not stay console-only. Same shape as the
  // mini tier's device-lost surface (source "device-lost").
  if (data.type === "device-lost") {
    return new PngineGPUError(data.message || "GPU device lost", { source: "device-lost" });
  }
  return null;
}
