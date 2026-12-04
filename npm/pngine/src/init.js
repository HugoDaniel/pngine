// Main thread initialization
// Spawns worker, creates POJO

import { extractBytecode, extractAudio } from "./extract.js";
import { createAudioPlayer } from "./audio.js";
// routeWorkerMessages is NOT called here: awaitWorkerReady installs it at the
// instant `ready` arrives, so no window exists in which neither owns the
// worker's messages (the audio phase below used to be exactly that window).
import { attachPointerTracking, attachAutoResize, awaitWorkerReady, createPngine, destroy, sizeCanvasForInit } from "./init-core.js";
import { initialPlayback } from "./playback-state.js";

/** @typedef {import("./init-core.js").Pngine} Pngine */

// Worker URL (will be replaced with blob URL by bundler)
let workerUrl = null;

/**
 * Initialize PNGine from various sources
 * @param {string|ArrayBuffer|Blob|Uint8Array|HTMLImageElement} source
 * @param {Object} [options]
 * @param {HTMLCanvasElement} [options.canvas]
 * @param {boolean} [options.debug]
 * @param {number} [options.dpr]
 * @param {boolean} [options.autoResize] - Leave the canvas CSS size to the page
 *   and keep the backing store synced to its rendered size (responsive). Off by
 *   default (fixed size); a DPR change re-sharpens the backing store either way.
 * @param {string} [options.wasmUrl]
 * @param {(err: Error) => void} [options.onError] - Receives worker errors,
 *   WGSL compilation errors (name "PngineShaderError", with lineNum/linePos/context),
 *   and WebGPU uncaptured errors (name "PngineGPUError")
 * @param {(values: number[]) => void} [options.onQueryResult] - Receives the
 *   contents of every `map-read` buffer the frame copies into, once per submit,
 *   as one number per 64-bit lane. Written for timestamp and occlusion query
 *   results; a compute readback has to write 64-bit lanes to survive it.
 * @param {(readback: import("./init-core.js").TextureReadback) => void} [options.onTextureReadback] -
 *   Receives the bytes of every `copy-texture-to-buffer` into a MAP_READ|COPY_DST
 *   buffer, once per submit, as an owned Uint8Array plus the padded layout and
 *   subresource metadata that describe exactly what those bytes contain.
 * @returns {Promise<Pngine>}
 */
export async function pngine(source, options = {}) {
  // Resolve source to canvas + bytecode + raw PNG data
  let canvas, bytecode, rawData;
  // True when initFromImage created the placeholder canvas itself — then it is
  // ours to remove on destroy (a host-supplied canvas is the host's).
  let createdCanvas = false;

  if (typeof source === "string") {
    // Check for CSS selector (# or . but not relative paths like ./ or ../)
    const isSelector = source.startsWith("#") || (source.startsWith(".") && !source.startsWith("./") && !source.startsWith(".."));
    if (isSelector) {
      const el = document.querySelector(source);
      if (!el) throw new Error(`Element not found: ${source}`);

      // A wrong kind of source or option is a TypeError, as a wrong kind of
      // argument is on every verb; a selector that matches nothing is a plain
      // Error, the lookup having failed rather than the call being malformed.
      if (el instanceof HTMLImageElement) {
        ({ canvas, bytecode, rawData, createdCanvas } = await initFromImage(el, options));
      } else if (el instanceof HTMLCanvasElement) {
        throw new TypeError("A canvas selector is not a source: pass the URL or bytes, with the canvas in options.canvas");
      } else {
        throw new TypeError(`Element ${source} is not an <img>`);
      }
    } else {
      canvas = options.canvas;
      if (!canvas) throw new TypeError("Canvas required for URL source");
      const resp = await fetch(source);
      if (!resp.ok) throw new Error(`Fetch failed: ${resp.status}`);
      rawData = await resp.arrayBuffer();
      bytecode = await extractBytecode(rawData);
    }
  } else if (source instanceof HTMLImageElement) {
    ({ canvas, bytecode, rawData, createdCanvas } = await initFromImage(source, options));
  } else if (
    source instanceof ArrayBuffer ||
    source instanceof Uint8Array ||
    source instanceof Blob
  ) {
    canvas = options.canvas;
    if (!canvas) throw new TypeError("Canvas required for data source");
    rawData = source instanceof Blob ? await source.arrayBuffer() : source;
    bytecode = await extractBytecode(rawData);
  } else {
    throw new TypeError("source must be a URL, a selector, an <img>, or bytes (ArrayBuffer, Uint8Array, Blob)");
  }

  // Size the HiDPI backing store (fixed by default; responsive with autoResize).
  const { logicalW, logicalH, deviceW, deviceH } = sizeCanvasForInit(canvas, options);

  // Pointer/keyboard tracking — must attach before transferControlToOffscreen.
  const { pointer: ptr, detach: detachListeners } = attachPointerTracking(canvas);

  // From here until the handle exists, the listeners are ours to release: a
  // worker that fails to come up (WebGPU unsupported, a refused payload, the
  // 15 s timeout, `new Worker` throwing under CSP) rejects from inside this
  // block, and the seven listeners — two of them on `document` — used to
  // outlive the rejection for the page's life. LEAK-06-C closed the audio
  // phase one await later; this is the await before it.
  let worker, result;
  try {
    // Get OffscreenCanvas
    const offscreen = canvas.transferControlToOffscreen();

    // Spawn worker
    worker = new Worker(getWorkerUrl(), { type: "module" });

    // Compute WASM URL - must be absolute for worker blob context.
    // ../wasm/ resolves from both src/ (repo dev) and dist/ (published bundle)
    // to the package's wasm/pngine.wasm fallback.
    const wasmUrl = options.wasmUrl
      ? new URL(options.wasmUrl, window.location.href).href
      : new URL("../wasm/pngine.wasm", import.meta.url).href;

    // Wait for ready — slice bytecode so the original buffer stays alive for
    // extractAudio below.
    const bc = bytecode.slice();
    result = await awaitWorkerReady(
      worker,
      {
        type: "init",
        canvas: offscreen,
        bytecode: bc,
        wasmUrl,
        debug: options.debug || false,
      },
      [offscreen, bc.buffer],
      options
    );
  } catch (err) {
    detachListeners();
    if (createdCanvas) canvas.remove?.();
    throw err;
  }

  // The instance exists BEFORE the audio phase, because the audio phase is the
  // first thing that can fail after the worker reports ready — and by then the
  // GPUDevice is live, the canvas has been transferred, the bytecode went with
  // it, and seven listeners are attached through an AbortController that only
  // this handle can reach. A truncated pNGa is enough: createAudioPlayer's
  // first act is WebAssembly.instantiate. Rejecting from here without a handle
  // stranded every one of those for the page's life.
  //
  // (Report logical/CSS dimensions, not physical.)
  const p = createPngine({
    canvas,
    createdCanvas,
    worker,
    pointer: ptr,
    // The live tracking array, kept for the instance's whole life so
    // setPointer(p, null) can hand the lanes back to it.
    trackingPointer: ptr,
    detachListeners,
    width: logicalW,
    height: logicalH,
    frameCount: result.frameCount,
    pb: initialPlayback(),
    animationId: null,
    audio: null,
    // The hook-failure channel: a PngineBeforeDrawError from the playback
    // driver is delivered here, like every other runtime error.
    onError: options.onError,
  });

  // Extract and initialize audio from PNG (pNGa chunk) on main thread. A
  // failed setup and a host teardown are the same release, so they are the
  // same call — destroy() acks the worker's device release before terminating.
  try {
    if (rawData) {
      const audioWasm = await extractAudio(rawData);
      if (audioWasm) p._.audio = await createAudioPlayer(audioWasm);
    }
  } catch (err) {
    destroy(p);
    throw err;
  }

  // Keep the backing store synced to the canvas's rendered size / DPR.
  p._.disconnectResize = attachAutoResize(canvas, worker, deviceW, deviceH, (w, h) => {
    p._.width = w;
    p._.height = h;
  });

  return p;
}

/**
 * Initialize from image element
 */
async function initFromImage(img, options) {
  // Wait for image to load if needed. Both handlers are CLEARED once settled:
  // each closes over the promise's continuation — i.e. the rest of pngine() —
  // and they are pinned to an element the host owns, so leaving them attached
  // keeps the whole init alive for as long as the page keeps the <img>.
  if (!img.complete) {
    try {
      await new Promise((resolve, reject) => {
        img.onload = resolve;
        img.onerror = reject;
      });
    } finally {
      img.onload = img.onerror = null;
    }
  }

  const { naturalWidth: w, naturalHeight: h } = img;
  if (w === 0 || h === 0) throw new Error("Image has no dimensions");

  // Create canvas — set logical dimensions (DPR scaling happens in pngine())
  const canvas = options.canvas || document.createElement("canvas");
  canvas.width = w;
  canvas.height = h;

  // Position canvas over image if not provided
  if (!options.canvas) {
    const parent = img.parentElement;
    if (parent && getComputedStyle(parent).position === "static") {
      parent.style.position = "relative";
    }

    Object.assign(canvas.style, {
      position: "absolute",
      top: img.offsetTop + "px",
      left: img.offsetLeft + "px",
      width: img.offsetWidth + "px",
      height: img.offsetHeight + "px",
      pointerEvents: "none",
    });

    if (parent) parent.appendChild(canvas);
  }

  // Fetch bytecode from image src
  const resp = await fetch(img.src);
  if (!resp.ok) throw new Error(`Failed to fetch image: ${resp.status}`);
  const rawData = await resp.arrayBuffer();
  const bytecode = await extractBytecode(rawData);

  return { canvas, bytecode, rawData, createdCanvas: !options.canvas };
}

// createPngine + destroy are shared with the viewer profile (init-core.js).
export { destroy };

/**
 * Get worker URL (inline or separate file)
 */
function getWorkerUrl() {
  if (workerUrl) return workerUrl;

  // For development: use separate file
  // For production: bundler replaces this with blob URL
  return new URL("./worker.js", import.meta.url);
}

/**
 * Set worker URL (called by bundler)
 */
export function setWorkerUrl(url) {
  workerUrl = url;
}
