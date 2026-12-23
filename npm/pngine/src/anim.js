// Animation and playback control
// Runs on main thread, posts draw commands to worker.
//
// This is the thin impure DRIVER over the pure playback reducer
// (playback-state.js): every play/pause/time transition is computed by
// reduce(); this file only reads the clock, stores i.pb = reduce(i.pb, action),
// and performs the effects the transition implies (audio, worker draw,
// requestAnimationFrame). No playback field is written outside reduce().

import { reduce } from "./playback-state.js";
import { drive } from "./playback-driver.js";
import { initialPacing, paceFrame } from "./playback-pacing.js";
import { PngineReadbackError, PngineRestartError } from "./errors.js";

/** @typedef {import("./init-core.js").Pngine} Pngine */

/**
 * One entry of a draw's `buffers` map: bytes for a buffer, by its SJON name.
 * @typedef {ArrayBufferView|ArrayBuffer} Bytes
 * @typedef {{ bytes: Bytes, offset?: number, poolIndex?: number|"active" }} BufferWrite
 */

/**
 * One entry of a draw's `textures` map (all `writeTexture` options except the
 * pending scheduler's `redraw`): bytes for a texture, by its SJON name.
 * @typedef {ArrayBufferView|ArrayBuffer} TextureBytes
 * @typedef {{
 *   bytes: TextureBytes,
 *   offset?: number,
 *   bytesPerRow?: number,
 *   rowsPerImage?: number,
 *   origin?: ArrayLike<number>,
 *   mipLevel?: number,
 *   aspect?: "all"|"depth-only"|"stencil-only",
 *   size?: ArrayLike<number>,
 *   poolIndex?: number|"active",
 * }} TextureWrite
 */

/**
 * Take the host state stored for "the next draw, whoever posts it"
 * (setUniform/setUniforms/writeBuffer/writeTexture with `redraw: false`) and
 * merge the draw's own map over it — the draw's entry wins on a shared name,
 * being the later intent. The store is cleared: it rode this message.
 * @param {any} i
 * @param {"pendingUniforms"|"pendingBuffers"|"pendingTextures"} key
 * @param {object|undefined} own
 */
function takePending(i, key, own) {
  const pending = i[key];
  i[key] = null;
  if (!pending) return own ?? null;
  return own ? { ...pending, ...own } : pending;
}

/**
 * A frame reference is a `(frame :name …)` string, or null for the
 * executor's own choice (its first frame).
 * Anything else is the caller's bug: a TypeError here, before anything
 * posts, the way writeBuffer treats bytes that are not bytes.
 * @param {unknown} frame
 * @returns {string|null}
 */
function checkFrame(frame) {
  if (frame !== null && typeof frame !== "string") throw new TypeError(`frame must be a (frame :name …) string or null, got ${String(frame)}`);
  return frame;
}

/**
 * A time is a finite number of seconds — zero and negative included. NaN,
 * an Infinity or a string would reach the executor as an f32 nobody meant,
 * so it is the caller's bug, refused the way a bad frame is.
 * @param {unknown} time
 * @returns {number}
 */
function checkTime(time) {
  if (typeof time !== "number" || !Number.isFinite(time)) throw new TypeError(`time must be a finite number of seconds, got ${String(time)}`);
  return time;
}

/**
 * A loop length is null (the unbounded clock) or a finite number of seconds
 * greater than zero. Zero, a negative length, NaN, an Infinity or a string
 * would divide the clock into a range nobody meant, so it is the caller's bug,
 * refused before anything changes the way a bad `time` is.
 * @param {unknown} loop
 * @returns {number|null}
 */
function checkLoop(loop) {
  if (loop === null) return loop;
  if (typeof loop !== "number" || !Number.isFinite(loop) || loop <= 0) {
    throw new TypeError(`loop must be null or a finite number of seconds greater than zero, got ${String(loop)}`);
  }
  return loop;
}

/**
 * A target draw rate is null (no cap, draw every display frame) or a finite
 * number of frames per second greater than zero. Zero, a negative rate, NaN,
 * an Infinity or a string is the caller's bug, refused before playback starts.
 * @param {unknown} fps
 * @returns {number|null}
 */
function checkFps(fps) {
  if (fps === null) return null;
  if (typeof fps !== "number" || !Number.isFinite(fps) || fps <= 0) {
    throw new TypeError(`fps must be null or a finite number of frames per second greater than zero, got ${String(fps)}`);
  }
  return fps;
}

/**
 * The before-draw registration is a function, null/undefined (no hook), or a
 * caller bug. Validated at the play() call boundary so a bad registration is a
 * synchronous argument error rather than a RAF-time loop failure.
 * @param {unknown} hook
 * @returns {Function|null}
 */
function checkHook(hook) {
  if (hook === null || hook === undefined) return null;
  if (typeof hook !== "function") throw new TypeError(`beforeDraw must be a function, got ${String(hook)}`);
  return /** @type {Function} */ (hook);
}

/**
 * The trailing options of setUniform/setUniforms/writeBuffer: an object or
 * nothing. The positional boolean setUniform once took (a no-op in every
 * release that had it) is refused by name, so a caller still passing it
 * learns the spelling rather than getting a draw it asked not to have.
 * @param {string} verb
 * @param {unknown} opts
 * @returns {{ redraw?: boolean, offset?: number, poolIndex?: number|"active" }}
 */
function checkOptions(verb, opts) {
  if (opts === undefined) return {};
  if (opts === null || typeof opts !== "object") throw new TypeError(`${verb}: the trailing argument is an options object, { redraw: false }, got ${String(opts)}`);
  return opts;
}

/** The aspects the wire contract and the host driver share, in wire tag order. */
const TEXTURE_ASPECTS = ["all", "depth-only", "stencil-only"];
/** Every numeric texture option is a u32 in the wire/calculator contract. */
const U32_MAX = 0xffffffff;

/** @param {unknown} v @returns {boolean} */
function isU32(v) {
  return typeof v === "number" && Number.isSafeInteger(v) && v >= 0 && v <= U32_MAX;
}

/** @param {unknown} v @returns {boolean} */
function isArrayLike(v) {
  return Array.isArray(v) || ArrayBuffer.isView(v);
}

/** @param {unknown} b @returns {b is TextureBytes} */
function isBytes(b) {
  return ArrayBuffer.isView(b) || b instanceof ArrayBuffer;
}

/**
 * D13's source-state refusal: host bytes are never transferred, and a source
 * that has already been detached — or whose resizable/growable backing could
 * move under the post/clone read — is refused by name instead of read stale or
 * out-of-window. Returns the refusal message, or null for an ordinary source.
 *
 * @param {string} verb
 * @param {string} name
 * @param {TextureBytes} bytes
 * @returns {string|null}
 */
function textureSourceRefusal(verb, name, bytes) {
  const buffer = /** @type {ArrayBuffer} */ (ArrayBuffer.isView(bytes) ? bytes.buffer : bytes);
  if (!buffer) return null;
  if (/** @type {any} */ (buffer).detached === true) {
    return `${verb} '${name}': detached-source — the source buffer has been detached; nothing can be read from it`;
  }
  if (/** @type {any} */ (buffer).resizable === true || /** @type {any} */ (buffer).growable === true) {
    return `${verb} '${name}': resizable-source — a resizable/growable backing buffer is refused; pass a fixed-length view`;
  }
  return null;
}

/**
 * One `textures` map entry, shape-checked and defaulted. Every check runs
 * before the caller's map is posted or a pending entry changes, so a malformed
 * write is a TypeError with no half-applied state (the same contract
 * writeBuffer's bytes/offset/poolIndex checks carry).
 *
 * @param {string} verb
 * @param {string} name
 * @param {TextureBytes|TextureWrite} spec
 * @returns {TextureWrite}
 */
function textureEntry(verb, name, spec) {
  if (typeof name !== "string" || name.length === 0) {
    throw new TypeError(`${verb}: texture names must be nonempty strings, got ${String(name)}`);
  }
  const w = isBytes(spec) ? { bytes: spec } : /** @type {TextureWrite} */ (spec);
  if (!w || typeof w !== "object" || Array.isArray(w) || !isBytes(w.bytes)) {
    throw new TypeError(`${verb} '${name}': bytes must be an ArrayBufferView or an ArrayBuffer`);
  }
  const source = textureSourceRefusal(verb, name, w.bytes);
  if (source) throw new TypeError(source);

  const offset = w.offset === undefined ? 0 : w.offset;
  if (!isU32(offset)) throw new TypeError(`${verb} '${name}': offset must be a non-negative u32 integer, got ${offset}`);
  const mipLevel = w.mipLevel === undefined ? 0 : w.mipLevel;
  if (!isU32(mipLevel)) throw new TypeError(`${verb} '${name}': mipLevel must be a non-negative u32 integer, got ${mipLevel}`);
  if (w.bytesPerRow !== undefined && !isU32(w.bytesPerRow)) {
    throw new TypeError(`${verb} '${name}': bytesPerRow must be a non-negative u32 integer, got ${w.bytesPerRow}`);
  }
  if (w.rowsPerImage !== undefined && !isU32(w.rowsPerImage)) {
    throw new TypeError(`${verb} '${name}': rowsPerImage must be a non-negative u32 integer, got ${w.rowsPerImage}`);
  }

  const aspect = w.aspect === undefined ? "all" : w.aspect;
  if (!TEXTURE_ASPECTS.includes(/** @type {any} */ (aspect))) {
    throw new TypeError(`${verb} '${name}': aspect must be one of ${TEXTURE_ASPECTS.join(", ")}, got ${aspect}`);
  }

  const origin = w.origin === undefined ? [] : w.origin;
  if (!isArrayLike(origin) || origin.length > 3) {
    throw new TypeError(`${verb} '${name}': origin must be an array of 0-3 numbers`);
  }
  for (const v of Array.from(origin)) {
    if (!isU32(v)) throw new TypeError(`${verb} '${name}': origin members must be non-negative u32 integers, got ${v}`);
  }

  if (w.size !== undefined) {
    if (!isArrayLike(w.size) || w.size.length < 1 || w.size.length > 3) {
      throw new TypeError(`${verb} '${name}': size must be an array of 1-3 numbers`);
    }
    for (const v of Array.from(w.size)) {
      if (!isU32(v)) throw new TypeError(`${verb} '${name}': size members must be non-negative u32 integers, got ${v}`);
    }
  }

  if (w.poolIndex !== undefined && w.poolIndex !== "active" && !isU32(w.poolIndex)) {
    throw new TypeError(`${verb} '${name}': poolIndex must be a non-negative integer or "active", got ${w.poolIndex}`);
  }

  /** @type {TextureWrite} */
  const entry = { bytes: w.bytes };
  if (w.offset !== undefined) entry.offset = offset;
  if (w.bytesPerRow !== undefined) entry.bytesPerRow = w.bytesPerRow;
  if (w.rowsPerImage !== undefined) entry.rowsPerImage = w.rowsPerImage;
  if (w.origin !== undefined) entry.origin = w.origin;
  if (w.mipLevel !== undefined) entry.mipLevel = mipLevel;
  if (w.aspect !== undefined) entry.aspect = /** @type {"all"|"depth-only"|"stencil-only"} */ (aspect);
  if (w.size !== undefined) entry.size = w.size;
  if (w.poolIndex !== undefined) entry.poolIndex = w.poolIndex;
  return entry;
}

/**
 * Validate and normalize every entry of a `textures` map (a shorthand bytes
 * value becomes `{ bytes }`). The map itself and every record are checked
 * before the draw posts it, so a malformed map cannot replace a pending entry
 * or reach the worker half-applied.
 * @param {string} verb
 * @param {Record<string, TextureBytes|TextureWrite>|null|undefined} textures
 * @returns {Record<string, TextureWrite>|null}
 */
function textureMap(verb, textures) {
  if (textures === null || textures === undefined) return null;
  if (typeof textures !== "object" || Array.isArray(textures)) {
    throw new TypeError(`${verb}: textures must be an object keyed by texture name`);
  }
  /** @type {Record<string, TextureWrite>} */
  const out = {};
  for (const [name, spec] of Object.entries(textures)) out[name] = textureEntry(verb, name, spec);
  return out;
}

/**
 * One `uniforms` map entry: a shorthand value, or the long form
 * `{ value, poolIndex }` used by a pooled destination. The selector shape is
 * an argument error here, before anything posts (the existing non-negative
 * integer / `"active"` wording).
 * @param {string} verb
 * @param {string} name
 * @param {unknown} spec
 * @returns {{value: unknown, poolIndex?: number|"active"}}
 */
function uniformEntry(verb, name, spec) {
  if (spec !== null && typeof spec === "object" && !Array.isArray(spec)) {
    if (!Object.hasOwn(spec, "value")) {
      throw new TypeError(`${verb} '${name}': a uniform entry object must be { value, poolIndex }`);
    }
    const poolIndex = /** @type {{poolIndex?: unknown}} */ (spec).poolIndex;
    if (poolIndex !== undefined && poolIndex !== "active" && !(Number.isInteger(/** @type {number} */ (poolIndex)) && /** @type {number} */ (poolIndex) >= 0)) {
      throw new TypeError(`${verb} '${name}': poolIndex must be a non-negative integer or "active", got ${poolIndex}`);
    }
    return { value: /** @type {{value: unknown}} */ (spec).value, poolIndex: /** @type {number|"active"|undefined} */ (poolIndex) };
  }
  return { value: spec };
}

/**
 * Validate a draw/setUniforms `uniforms` map completely, normalizing each
 * long-form entry and leaving a shorthand value as-is. Returns null for an
 * absent map, exactly like the other host-state maps.
 * @param {string} verb
 * @param {Object|null|undefined} uniforms
 * @returns {Record<string, unknown>|null}
 */
function uniformMap(verb, uniforms) {
  if (uniforms === null || uniforms === undefined) return null;
  if (typeof uniforms !== "object" || Array.isArray(uniforms)) {
    throw new TypeError(`${verb}: uniforms must be an object keyed by uniform name`);
  }
  /** @type {Record<string, unknown>} */
  const out = {};
  for (const [name, spec] of Object.entries(uniforms)) {
    const { value, poolIndex } = uniformEntry(verb, name, spec);
    // Define, not assign: `__proto__` must become an own data key (M7), and a
    // plain object (not null-prototype) keeps the message's map shape.
    Object.defineProperty(out, name, {
      value: poolIndex === undefined ? value : { value, poolIndex },
      enumerable: true,
      configurable: true,
      writable: true,
    });
  }
  return out;
}

/**
 * Draw a frame (sync, post-and-forget)
 *
 * Host state rides the message: `uniforms` (reflected struct fields, by bare
 * name or by the qualified `<buffer>:<path>` spelling), `buffers` (raw bytes
 * for a `(buffer :name …)`, by name) and
 * `textures` (raw bytes or a TextureWrite for a `(texture :name …)`, by
 * name). All are applied inside the worker's render lock at the head of the
 * frame this draw renders — uniforms, then buffers, then textures — before
 * the frame's own commands, and the worker never collapses a draw that
 * carries any of them (a superseded rAF draw is dropped; one with host state
 * is not).
 *
 * `frame` names which `(frame …)` this ONE draw renders; it does not move
 * the pin setFrame holds. Absent, the draw carries the pin (null when none,
 * which is the executor's own choice).
 *
 * Every verb here has the one shape: arguments that are the wrong kind are a
 * TypeError before anything else happens (the call is the bug, whatever the
 * handle's state); a destroyed handle returns `p` and posts nothing; the
 * verb returns `p`. draw used to be the one exception on both counts.
 *
 * @param {Pngine} p
 * @param {Object} [opts]
 * @param {number} [opts.time]
 * @param {string|null} [opts.frame] - The frame this draw renders, or null
 *   for the executor's choice; absent → the pin from setFrame
 * @param {Object} [opts.uniforms]
 * @param {Record<string, Bytes|BufferWrite>} [opts.buffers]
 * @param {Record<string, TextureBytes|TextureWrite>} [opts.textures]
 * @returns {Pngine}
 */
export function draw(p, opts = {}) {
  if (opts.time !== undefined) checkTime(opts.time);
  if (opts.frame !== undefined) checkFrame(opts.frame);
  const message = composeDraw(p, opts, "draw");
  if (message === null) return p;
  p._.worker.postMessage({ type: "draw", ...message });
  // Reset pointer deltas and scroll after each frame
  drainPointer(p._);
  return p;
}

/**
 * Everything a draw message carries besides its type: host state at the head
 * of the frame, the time, the frame and the pointer lanes. Null for a
 * destroyed handle. Arguments are already checked; the caller names the verb
 * in the maps' own refusals.
 *
 * @param {Pngine} p
 * @param {Object} opts
 * @param {string} verb
 * @returns {Object|null}
 */
function composeDraw(p, opts, verb) {
  // The draw's own maps are shape-checked before anything else changes; a
  // deferred texture write is checked again after the merge, so one detached
  // between its call and this post is refused at the posting boundary (D13).
  const ownUniforms = uniformMap(verb, opts.uniforms);
  const ownTextures = textureMap(verb, opts.textures);
  const i = p._;
  if (!i) return null;

  const time = opts.time ?? i.pb.time;
  const frame = opts.frame !== undefined ? opts.frame : i.pb.frame;

  // An explicit time is recorded as the instance's time (what p.time reads).
  if (opts.time !== undefined) i.pb = reduce(i.pb, { type: "DRAW", record: opts.time });

  const pendingTextures = takePending(i, "pendingTextures", ownTextures);
  return {
    time,
    frame,
    pointer: i.pointer ?? null,
    uniforms: takePending(i, "pendingUniforms", ownUniforms),
    buffers: takePending(i, "pendingBuffers", opts.buffers),
    textures: textureMap(verb, pendingTextures),
  };
}

/** Reset pointer deltas and scroll after each frame that carried them. */
function drainPointer(i) {
  if (i.pointer) { i.pointer[4] = 0; i.pointer[5] = 0; i.pointer[9] = 0; i.pointer[10] = 0; }
}

/**
 * Draw one frame at a fixed time and read the canvas back: the pixels that
 * frame produced, with the canvas's backing size, format and alpha mode.
 *
 * Accepts the same overrides as `draw` (`time`, `frame`, `uniforms`, `buffers`,
 * `textures`), applied at the head of the frame inside the render lock. The
 * worker submits the frame and copies the canvas texture to a staging buffer
 * in the same event-loop task; queue order guarantees the bytes belong to this
 * frame. Failure rejects with a PngineReadbackError (`source: "readback"`)
 * whose `code` is `"capture-failed"`, `"capture-timeout"`, `"destroyed"` or
 * `"worker-error"`. An invalid argument throws a TypeError synchronously
 * before anything posts.
 *
 * @param {Pngine} p
 * @param {Object} [opts]
 * @returns {Promise<{width: number, height: number, format: string, alphaMode: string, data: Uint8Array}>}
 */
export function captureFrame(p, opts = {}) {
  if (opts.time !== undefined) checkTime(opts.time);
  if (opts.frame !== undefined) checkFrame(opts.frame);
  const message = composeDraw(p, opts, "captureFrame");
  const i = p._;
  // Fail closed, as restartSettled does: the product is the pixels, and a
  // resolved capture on a dead renderer would hand back nothing as an image.
  if (message === null || !i) return Promise.reject(captureRefusal("destroyed", "captureFrame: the instance is destroyed", 0));
  // Monotonic per instance: a rid is never reused, so a late reply to an
  // earlier capture can never land on a later one.
  const rid = (i.captureRid = (i.captureRid ?? 0) + 1);
  return captureRequest(i, { type: "capture", rid, ...message }, rid);
}

// How long a capture waits for its reply before it rejects. Longer than the
// get* budget on purpose: a capture is a draw, a copy and a mapped read, and
// the first one on a payload pays for its pipelines.
const CAPTURE_TIMEOUT_MS = 10000;

/**
 * One capture's round trip with the worker: rejects on a failed reply, on a
 * crash, on destroy and on the budget; resolves only on the capture-done
 * that echoes THIS request's id and carries valid pixels.
 *
 * @param {any} i - instance internals
 * @param {object} request - the capture message (carries the rid)
 * @param {number} rid - the request id the reply must echo
 * @returns {Promise<{width: number, height: number, format: string, alphaMode: string, data: Uint8Array}>}
 */
function captureRequest(i, request, rid) {
  const worker = i.worker;
  const pending = (i.pendingRequests ??= new Set());
  return new Promise((resolve, reject) => {
    let settled = false;
    const finish = (settle, value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      pending.delete(abandon);
      worker.removeEventListener("message", handler);
      worker.removeEventListener("error", crash);
      worker.removeEventListener("messageerror", crash);
      settle(value);
    };
    const abandon = () => finish(reject, captureRefusal("destroyed", "capture request abandoned: the instance was destroyed", rid));
    const handler = (e) => {
      const d = e.data;
      if (d?.type !== "capture-done" || d.rid !== rid) return;
      if (d.ok !== true) {
        finish(reject, captureRefusal("capture-failed", d.message || "the worker reported a failed capture without a message", rid));
        return;
      }
      const sized = Number.isInteger(d.width) && Number.isInteger(d.height) && d.width >= 0 && d.height >= 0;
      if (!sized || !(d.pixels instanceof Uint8Array) || d.pixels.length !== d.width * d.height * 4) {
        finish(reject, captureRefusal("capture-failed", "the worker's capture reply does not describe its pixels", rid));
        return;
      }
      finish(resolve, { width: d.width, height: d.height, format: d.format, alphaMode: d.alphaMode, data: d.pixels });
    };
    const crash = (e) => finish(reject, captureRefusal("worker-error", (e && e.message) || "worker error", rid));
    const timer = setTimeout(
      () => finish(reject, captureRefusal("capture-timeout", `capture round trip exceeded ${CAPTURE_TIMEOUT_MS} ms (post to reply, FIFO predecessors included)`, rid)),
      CAPTURE_TIMEOUT_MS,
    );
    worker.addEventListener("message", handler);
    worker.addEventListener("error", crash);
    worker.addEventListener("messageerror", crash);
    pending.add(abandon);
    try {
      worker.postMessage(request);
    } catch (err) {
      finish(reject, err);
      return;
    }
    drainPointer(i);
  });
}

/**
 * A captureFrame rejection: a PngineReadbackError carrying the machine-readable
 * `code` its contract names and the request id it was for.
 *
 * @param {string} code
 * @param {string} message
 * @param {number} rid
 */
function captureRefusal(code, message, rid) {
  return new PngineReadbackError(code, message, { requestId: rid, operation: "captureFrame" });
}

/** The pure driver's state, assembled from the instance's stored fields. */
function driverState(i) {
  return {
    playback: i.pb,
    frameIndex: i.frameIndex ?? 0,
    lastDrawTime: i.lastDrawTime ?? i.pb.time,
  };
}

/** Write one driver transition back into the instance. */
function commitDriver(i, state) {
  i.pb = state.playback;
  i.frameIndex = state.frameIndex;
  i.lastDrawTime = state.lastDrawTime;
}

/** A fresh target-cadence schedule, or none when no fps is registered. */
function resetPace(i, now) {
  i.pace = i.fps == null ? null : initialPacing(now);
}

/** Whether this display frame crosses a target slot (always true without fps). */
function paceDue(i, now) {
  if (i.fps == null) return true;
  const pacing = i.pace ?? initialPacing(now);
  const out = paceFrame(pacing, now, i.fps);
  i.pace = out.pacing;
  return out.due;
}

/**
 * Post one driver-composed draw message. The shape is exactly the one
 * `draw()` posts (same key order), and the pointer drain is the same
 * lifecycle. A deferred texture source is re-checked here (D13), because it
 * may have detached between the writeTexture call and this post.
 */
function postDriverDraw(i, message) {
  const textures = textureMap("draw", message.textures);
  i.worker.postMessage({ ...message, textures });
  if (i.pointer) {
    i.pointer[4] = 0;
    i.pointer[5] = 0;
    i.pointer[9] = 0;
    i.pointer[10] = 0;
  }
}

/**
 * Stop the loop and report through the instance's error path. A driver failure
 * has already paused the reducer (the failed transition paused the clock); a
 * listener failure (D13 post refusal) is paused here so a torn loop cannot
 * keep a live `playing` flag with no scheduled frame.
 */
function failLoop(i, error) {
  if (i.animationId) {
    cancelAnimationFrame(i.animationId);
    i.animationId = null;
  }
  i.loopGeneration = (i.loopGeneration ?? 0) + 1;
  if (i.pb?.playing) i.pb = reduce(i.pb, { type: "PAUSE", now: performance.now() });
  if (i.audio) i.audio.pause();
  if (i.onError) i.onError(error);
}

/**
 * One impure driver transition: reduce, run the registered hook, merge the
 * pending host writes, post the one draw, and store the resulting driver
 * state. `beforePost` runs after the clock transition and hook but before the
 * draw posts, which is where the audio seam effect belongs.
 *
 * A lifecycle verb called from inside the hook replaces `i.pb` synchronously.
 * That verb has already performed its own effect; the interrupted transition
 * must not overwrite the state or post a second draw.
 */
function driveOnce(p, action, beforePost) {
  const i = p._;
  if (!i || !i.pb) return { aborted: true };
  const before = i.pb;
  const state = driverState(i);
  const pending = {
    uniforms: i.pendingUniforms ?? null,
    buffers: i.pendingBuffers ?? null,
    textures: i.pendingTextures ?? null,
  };
  const nested = i.inBeforeDraw === true;
  i.inBeforeDraw = true;
  let out;
  try {
    // A lifecycle verb called from inside the hook re-enters the driver with
    // the flag still set: it must not run the host hook a second time for the
    // same tick. The outer transition will not post its own draw either.
    const hook = nested ? null : (i.beforeDraw ?? null);
    out = drive(state, action, { hook, pending, pointer: i.pointer ?? null });
  } finally {
    // Restore, not clear: the outer transition is still in its hook.
    i.inBeforeDraw = nested;
  }
  if (p._ !== i || !i.pb) return { ...out, aborted: true };
  if (i.hookFrameChanged) {
    // setFrame from inside the hook only moved the pin; absorb it into the
    // transition that is running so its one draw carries the new frame. If
    // anything else about the playback machine moved too, the verb owns the
    // transition and the branch below leaves it untouched.
    const framed = i.pb;
    i.hookFrameChanged = false;
    if (framed.playing === before.playing && framed.time === before.time) {
      out.state.playback = { ...out.state.playback, frame: framed.frame };
      if (out.draw) out.draw.frame = framed.frame;
      i.pb = before;
    }
  }
  if (i.pb !== before) {
    // A hook-called pause/stop/seek/setFrame/destroy owns the transition.
    if (out.error) failLoop(i, out.error);
    return { ...out, applied: false, interrupted: true };
  }
  commitDriver(i, out.state);
  if (out.error) {
    failLoop(i, out.error);
    return { ...out, applied: false };
  }
  if (out.draw) {
    // The draw consumed the pending store; a failed hook above left it alone.
    i.pendingUniforms = null;
    i.pendingBuffers = null;
    i.pendingTextures = null;
    if (beforePost) beforePost(out.draw);
    postDriverDraw(i, out.draw);
  }
  return { ...out, applied: true };
}

/**
 * Start (or resume) the animation loop.
 *
 * `loop` is the clock length in seconds, or null for the unbounded clock.
 * Absent, the length already set (if any) stays, so a pause and resume keeps
 * it. The option applies to an instance that is already playing too — the
 * PLAY transition returns early there, but the length still lands.
 *
 * `fps` is an optional target cadence: display frames that land before the
 * next `1/fps` slot draw nothing and run no hook. Absent keeps the rate already
 * registered; null removes the cap. `beforeDraw` registers the synchronous
 * hook for every draw the playback driver intends (tick, seek, stop,
 * setFrame); absent keeps the registered hook, null removes it. Pause and
 * resume preserve both registrations.
 *
 * A hook exception, thenable return or malformed patch stops playback, posts
 * no draw and reports a `PngineBeforeDrawError` through the instance's
 * `options.onError` handler (the existing worker-error channel).
 *
 * @param {Pngine} p
 * @param {{ loop?: number|null, fps?: number|null, beforeDraw?: Function|null }} [opts]
 * @returns {Pngine}
 */
export function play(p, opts = {}) {
  if (opts === null || typeof opts !== "object") throw new TypeError(`play: the second argument is an options object, { loop: 60 }, got ${String(opts)}`);
  if (opts.loop !== undefined) checkLoop(opts.loop);
  const fps = opts.fps !== undefined ? checkFps(opts.fps) : undefined;
  const hook = opts.beforeDraw !== undefined ? checkHook(opts.beforeDraw) : undefined;
  const i = p._;
  if (!i) return p;

  const now = performance.now();
  if (hook !== undefined) {
    if (hook !== (i.beforeDraw ?? null)) {
      // A hook registered on an already-running player starts its delta from
      // the clock's current time, not from the previous (unhooked) draw.
      if (i.pb.playing) i.lastDrawTime = i.pb.time;
      i.beforeDraw = hook;
    }
  }
  if (fps !== undefined) {
    i.fps = fps;
    resetPace(i, now);
  }

  if (opts.loop !== undefined) {
    const before = i.pb.time;
    const out = driveOnce(p, { type: "SET_LOOP", loop: opts.loop, now });
    if (p._ !== i) return p;
    if (out.aborted) return p;
    // Setting the loop can wrap a running clock backward (t=61 → 1 under a
    // 60s length). The TICK seam below cannot catch that one: the next tick
    // moves FORWARD from the wrapped time, so audio would keep playing from
    // 61 while the video restarts at 1. Seek here, before the early return.
    if (i.audio && i.pb.playing && i.pb.time < before) i.audio.seek(i.pb.time);
  }
  if (i.pb.playing) return p;

  const started = driveOnce(p, { type: "PLAY", now });
  if (p._ !== i || started.aborted) return p;

  // Start audio synced with visual time
  if (i.audio) i.audio.play(i.pb.time);

  resetPace(i, now);
  startLoop(p);
  return p;
}

/**
 * Schedule the one loop for this playback run. `loopGeneration` invalidates an
 * older callback after pause/destroy or a pause→play from inside a hook, so a
 * torn transition can never leave two loops or a stale frame behind.
 */
function startLoop(p) {
  const i = p._;
  if (!i) return;
  const generation = (i.loopGeneration = (i.loopGeneration ?? 0) + 1);
  const loop = () => {
    if (i.loopGeneration !== generation) return;
    // The callback that is running now is consumed: a pause from inside the
    // hook has no id to cancel and needs none.
    i.animationId = null;
    if (!p._ || p._ !== i || !i.pb?.playing) return;
    const now = performance.now();
    if (!paceDue(i, now)) {
      i.animationId = requestAnimationFrame(loop);
      return;
    }
    const beforeTime = i.pb.time;
    let out;
    try {
      out = driveOnce(p, { type: "TICK", now }, () => {
        // Same wrapped time for hook and audio; the draw follows this effect.
        if (i.audio && i.pb.time < beforeTime) i.audio.seek(i.pb.time);
      });
    } catch (err) {
      failLoop(i, err);
      return;
    }
    if (!p._ || p._ !== i || !i.pb) return;
    if (out.aborted) return;
    if (i.pb.playing) i.animationId = requestAnimationFrame(loop);
  };
  i.animationId = requestAnimationFrame(loop);
}

/**
 * Pause animation
 * @param {Pngine} p
 * @returns {Pngine}
 */
export function pause(p) {
  const i = p._;
  if (!i || !i.pb.playing) return p;

  i.pb = reduce(i.pb, { type: "PAUSE", now: performance.now() });
  // The running callback (if pause is called from inside it) is already
  // consumed; this invalidates it and any queued one, so it cannot reschedule.
  i.loopGeneration = (i.loopGeneration ?? 0) + 1;

  if (i.audio) i.audio.pause();

  if (i.animationId) {
    cancelAnimationFrame(i.animationId);
    i.animationId = null;
  }

  return p;
}

/**
 * Stop animation and reset to start
 * @param {Pngine} p
 * @returns {Pngine}
 */
export function stop(p) {
  pause(p);

  const i = p._;
  if (!i) return p;

  if (i.audio) i.audio.stop();

  const now = performance.now();
  try {
    driveOnce(p, { type: "STOP", now });
  } catch (err) {
    failLoop(i, err);
    return p;
  }
  if (p._ === i) resetPace(i, now);
  return p;
}

/**
 * Seek to specific time
 *
 * With a loop length set, a time past it wraps into the range (the floor form
 * from frame-program §6.5) and the wrapped time is what the draw carries, what
 * `p.time` reads and what the song seeks to. An explicit `draw(p, { time })`
 * still sends the time it was given, unwrapped.
 *
 * @param {Pngine} p
 * @param {number} time - Time in seconds
 * @returns {Pngine}
 */
export function seek(p, time) {
  checkTime(time);
  const i = p._;
  if (!i) return p;

  const now = performance.now();
  try {
    driveOnce(p, { type: "SEEK", now, time }, () => {
      if (i.audio) i.audio.seek(i.pb.time);
    });
  } catch (err) {
    failLoop(i, err);
    return p;
  }
  if (p._ === i) resetPace(i, now);
  return p;
}

/**
 * Pin which `(frame :name …)` renders, by name, and draw it.
 *
 * The pin rides every later draw from anywhere — the play loop's, a seek's,
 * a host draw() — until `setFrame(p, null)` releases it, which hands the
 * choice back to the executor (its first frame). A name the payload does not
 * define is refused on the worker through options.onError as a PngineGPUError
 * with source "set-frame", naming the frames it does define; the draw still
 * renders. A PNG whose embedded executor predates the pin reports that
 * instead, once. `p.currentFrame` reads the pin back. A frame that is not a
 * string or null is a TypeError here, before anything posts.
 *
 * @param {Pngine} p
 * @param {string|null} frame - Frame name, or null to release the pin
 * @returns {Pngine}
 */
export function setFrame(p, frame) {
  checkFrame(frame);
  const i = p._;
  if (!i) return p;

  // A hook that selects a frame defers to the transition that is running: the
  // pin lands, and the one draw that transition composes carries it. Posting
  // here too would submit the tick twice (the plan's long-tail rule).
  if (i.inBeforeDraw) {
    i.pb = reduce(i.pb, { type: "SET_FRAME", frame });
    i.hookFrameChanged = true;
    return p;
  }

  const now = performance.now();
  try {
    driveOnce(p, { type: "SET_FRAME", frame, now });
  } catch (err) {
    failLoop(i, err);
    return p;
  }
  if (p._ === i) resetPace(i, now);
  return p;
}

/**
 * Set a uniform value and redraw.
 *
 * `name` is a control, a bare reflected field name, or a qualified
 * `<buffer>:<path>` spelling (`cameraBuffer:viewPos`). A bare name shared by
 * more than one destination is refused through options.onError (source
 * `set-uniform`) with the qualified spellings; an old payload keeps its
 * last-parsed routing and reports the ambiguity instead.
 *
 * With `redraw: false` the value is stored and rides the NEXT draw from
 * anywhere — the play loop's, a seek's, a host draw() — which clears the
 * store. That is how a host batches several writes into one frame, or writes
 * every frame during play() without a before-draw hook. The option is
 * spelled as writeBuffer spells it; the positional boolean that stood here
 * was a documented no-op in every release that had it, and is now refused.
 *
 * A qualified pooled name takes `poolIndex` in the trailing options: `k` for
 * member `k`, `"active"` for the member the coming frame reads at ping-pong
 * offset zero, or omitted for every member (the `writeBuffer` vocabulary). A
 * bare name refuses a selector and keeps its base-member routing.
 *
 * @param {Pngine} p - PNGine instance
 * @param {string} name - Control, bare uniform field, or `<buffer>:<path>`
 * @param {number|number[]|number[][]} value - Value to set
 * @param {{ redraw?: boolean, poolIndex?: number|"active" }} [opts]
 * @returns {Pngine}
 */
export function setUniform(p, name, value, opts) {
  const { poolIndex, redraw } = checkOptions("setUniform", opts);
  if (poolIndex !== undefined && poolIndex !== "active" && !(Number.isInteger(poolIndex) && poolIndex >= 0)) {
    throw new TypeError(`setUniform '${name}': poolIndex must be a non-negative integer or "active", got ${poolIndex}`);
  }
  const entry = poolIndex === undefined ? value : { value, poolIndex };
  return setUniforms(p, { [name]: entry }, { redraw });
}

/**
 * Set multiple uniforms at once. Each name follows setUniform's resolution
 * (control, bare field, or `<buffer>:<path>`); an ambiguous bare name is
 * refused for that entry while the rest of the map applies. An entry is a
 * shorthand value or `{ value, poolIndex }`; the selector belongs to that
 * entry, not the call, so one map can write several pools differently.
 * `redraw: false`: see setUniform.
 *
 * @param {Pngine} p - PNGine instance
 * @param {Object} uniforms - Map of name -> value | { value, poolIndex }
 * @param {{ redraw?: boolean }} [opts]
 * @returns {Pngine}
 */
export function setUniforms(p, uniforms, opts) {
  const { redraw = true } = checkOptions("setUniforms", opts);
  const map = uniformMap("setUniforms", uniforms);
  const i = p._;
  if (!i) return p;

  if (redraw) {
    draw(p, { time: i.pb.time, uniforms: map });
  } else {
    // Spread, not Object.assign: a `__proto__` entry must become an own key,
    // not run the setter on the pending map (M7).
    i.pendingUniforms = { ...(i.pendingUniforms ?? {}), ...map };
  }

  return p;
}

/**
 * Put bytes in a buffer, by the `(buffer :name …)` the document declares.
 *
 * The one seam is the draw message: with `redraw` true (the default) this is
 * exactly `draw(p, { time, buffers: { [name]: { bytes, offset, poolIndex } } })`,
 * so the write lands at the head of the frame it draws. With `redraw` false
 * it is stored for the next draw from anywhere (see setUniform), and the
 * bytes are read when THAT draw is posted, not now. Every write is a copy:
 * structured clone, once, on the way to the worker — a slice out of an arena
 * is fine and the arena stays yours.
 *
 * A pooled name (`:pool N`) takes `poolIndex`: `k` for member k, `"active"`
 * for the member the coming frame reads at `:ping-pong 0`, absent for every
 * member (seeding a ping-pong state). What the runtime cannot honour — an
 * unknown name, a buffer the frame itself writes every draw, a bad pool
 * member, no `copy-dst` in its `:usage`, a misaligned or out-of-range write —
 * reaches options.onError as a PngineGPUError with source "write-buffer";
 * getBuffers(p) says which names are writable and why not. Bytes that are
 * not bytes are a TypeError here, before anything is posted.
 *
 * @param {Pngine} p
 * @param {string} name
 * @param {Bytes} bytes
 * @param {{ offset?: number, poolIndex?: number|"active", redraw?: boolean }} [opts]
 * @returns {Pngine}
 */
export function writeBuffer(p, name, bytes, opts) {
  const { offset, poolIndex, redraw = true } = checkOptions("writeBuffer", opts);
  if (!(ArrayBuffer.isView(bytes) || bytes instanceof ArrayBuffer)) throw new TypeError(`writeBuffer '${name}': bytes must be an ArrayBufferView or an ArrayBuffer`);
  if (offset !== undefined && !(Number.isInteger(offset) && offset >= 0)) throw new TypeError(`writeBuffer '${name}': offset must be a non-negative integer, got ${offset}`);
  if (poolIndex !== undefined && poolIndex !== "active" && !(Number.isInteger(poolIndex) && poolIndex >= 0)) {
    throw new TypeError(`writeBuffer '${name}': poolIndex must be a non-negative integer or "active", got ${poolIndex}`);
  }
  const i = p._;
  if (!i) return p;
  /** @type {BufferWrite} */
  const entry = { bytes };
  if (offset !== undefined) entry.offset = offset;
  if (poolIndex !== undefined) entry.poolIndex = poolIndex;

  if (redraw) {
    draw(p, { time: i.pb.time, buffers: { [name]: entry } });
  } else {
    (i.pendingBuffers ??= {})[name] = entry;
  }
  return p;
}

/**
 * Put bytes in a texture, by the `(texture :name …)` the document declares.
 *
 * The seam is the draw message: with `redraw` true (the default) this is one
 * `draw(p, { time, textures: { [name]: entry } })`, so the write lands at the
 * head of the frame that draw renders, after its uniforms and buffers and
 * before the frame's own queue operations. With `redraw: false` the entry is
 * stored for the next draw from anywhere (see setUniform), and its bytes are
 * read when THAT draw is posted, not now.
 *
 * Every write is a copy: structured clone, once, on the way to the worker —
 * and no transfer list, so the caller's arena, view window and lifetime are
 * untouched. Only the view's own `byteOffset`/`byteLength` is read. A source
 * whose backing buffer is already detached, or is resizable/growable, is a
 * named TypeError (`detached-source` / `resizable-source`) before anything
 * posts or is stored; never a stale or out-of-window read (D13).
 *
 * What the runtime cannot honour — an unknown name, a texture the frame
 * itself writes every draw, a bad pool member, no `copy-dst`, a multisampled
 * or 1D destination, a bad mip/origin/extent/stride/aspect, too little data —
 * reaches options.onError as a PngineGPUError with source "write-texture";
 * getTextures(p) says which names are writable and why not. Options are
 * `offset` (default 0; unaligned allowed), `bytesPerRow`, `rowsPerImage`
 * (presence preserved: absent stays absent at the WebGPU boundary, D26),
 * `origin` ([x,y,z]; 0-3 members, missing are 0), `mipLevel` (0), `aspect`
 * ("all"), `size` ([w], [w h] or [w h d]; default the remaining physical mip
 * extent), and `poolIndex` (`k` for member k, `"active"` for the coming
 * frame's member, absent for every member).
 *
 * @param {Pngine} p
 * @param {string} name
 * @param {TextureBytes} bytes
 * @param {{
 *   offset?: number,
 *   bytesPerRow?: number,
 *   rowsPerImage?: number,
 *   origin?: ArrayLike<number>,
 *   mipLevel?: number,
 *   aspect?: "all"|"depth-only"|"stencil-only",
 *   size?: ArrayLike<number>,
 *   poolIndex?: number|"active",
 *   redraw?: boolean,
 * }} [opts]
 * @returns {Pngine}
 */
export function writeTexture(p, name, bytes, opts) {
  const { redraw = true, ...write } = checkOptions("writeTexture", opts);
  if (typeof redraw !== "boolean") throw new TypeError(`writeTexture: redraw must be a boolean, got ${String(redraw)}`);
  const entry = textureEntry("writeTexture", name, { ...write, bytes });
  const i = p._;
  if (!i) return p;

  if (redraw) {
    draw(p, { time: i.pb.time, textures: { [name]: entry } });
  } else {
    (i.pendingTextures ??= {})[name] = entry;
  }
  return p;
}

/**
 * The pointer source every draw posts: an ArrayLike of exactly twelve
 * numbers (the pointer-inputs layout), or null to hand the lanes back to the
 * instance's live tracking array. A wrong kind or a wrong length is a
 * TypeError before anything changes, the way every verb refuses a bad call.
 * @param {unknown} lanes
 */
function checkPointerLanes(lanes) {
  if (lanes === null) return;
  const length = typeof lanes === "object" ? /** @type {{ length?: unknown }} */ (lanes).length : undefined;
  if (typeof length !== "number") {
    throw new TypeError(`lanes must be an ArrayLike<number> of 12 numbers (pointer-inputs), or null, got ${String(lanes)}`);
  }
  if (length !== 12) throw new TypeError(`lanes must carry exactly 12 numbers (pointer-inputs), got length ${length}`);
}

/**
 * Set the pointer array every draw posts, by reference.
 *
 * `lanes` is an ArrayLike of exactly twelve numbers (the pointer-inputs
 * layout), or null to hand the lanes back to the instance's live tracking
 * array, which the listeners kept writing while a host array was installed.
 * The instance posts the array's current values on every draw and drains
 * lanes 4, 5, 9 and 10 in place after each one, the lifecycle the tracking
 * array already had: a host that writes its lanes between draws never calls
 * this again, and a later call replaces the source (there is no stack). The
 * verb does not draw, so the next draw from anywhere carries the new lanes.
 * A wrong kind or a wrong length is a TypeError before anything changes; a
 * destroyed handle returns `p` and changes nothing.
 *
 * @param {Pngine} p
 * @param {ArrayLike<number>|null} lanes
 * @returns {Pngine}
 */
export function setPointer(p, lanes) {
  checkPointerLanes(lanes);
  const i = p._;
  if (!i) return p;

  i.pointer = lanes === null ? (i.trackingPointer ?? null) : lanes;
  return p;
}

/**
 * Rebuild the GPU device and replay the current shader after a device loss.
 *
 * The device can be lost out from under a running instance (driver reset, TDR,
 * GPU eviction). A "PngineGPUError" with source "device-lost" is delivered to
 * options.onError when this happens. The viewer profile self-recovers; the dev
 * profile stays passive — draws become no-ops — until the host calls restart().
 * The worker acquires a fresh device and replays the last-loaded bytecode, so
 * playback (still driven by the main-thread RAF loop) resumes on its own.
 *
 * A no-op recovery is harmless: on a live device the worker simply rebuilds the
 * GPU stack from the retained bytecode.
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Pngine}
 */
export function restart(p) {
  const i = p._;
  if (!i) return p;

  i.worker.postMessage({ type: "restart" });
  return p;
}

/**
 * Restart, awaited: resolves with the instance once the worker's `restart-done`
 * echoing this call's rid says the rebuild ran — the same destroy-and-rebuild
 * `restart(p)` fires and forgets, with the answer attached.
 *
 * The use is the restart that must not overlap anything: a host re-arming a
 * piece can await this and know the renderer's reset is done before it starts
 * something of its own. `ok: true` means the worker released the old GPU
 * stack, acquired a fresh device and reloaded the bytecode — the reset is
 * complete, and draws submitted after it render on the new stack. It is NOT a
 * presentation claim: nothing here says a frame has become visible.
 *
 * The reply is correlated: each call carries a per-instance request id, and
 * only the `restart-done` echoing THAT id settles it — ridless acks (the
 * legacy restart, the viewer's self-recovery) and other requests' acks pass
 * it by. A reply that never comes rejects `restart-timeout` after the shared
 * request budget (2000 ms, post to ack, the worker's FIFO predecessors
 * included — restarts queued behind a long load pay for the queue too); a
 * late ack after that lands nowhere, on this call or a later one.
 *
 * Failure rejects with a PngineRestartError whose `code` names the case:
 * "restart-failed" — the worker skipped the rebuild (nothing initialized,
 * nothing retained) or the rebuild threw; `message` is the worker's reason.
 * "destroyed" — the instance was destroyed before the call, or by teardown
 * mid-request: a destroyed handle does not resolve vacuously the way the
 * sync verbs return `p`, because a resolved restart on a dead renderer would
 * re-create the false-READY this API exists to close. "worker-error" — the
 * worker fired an error event mid-request. A postMessage that throws rejects
 * with that error itself. Every outcome detaches the listeners, clears the
 * timer and drops the pending entry exactly once.
 *
 * The Node stubs (dist/index.cjs, dist/index.mjs) throw the browser-only
 * refusal like every other verb: there is no worker to await in Node.
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Promise<Pngine>}
 */
export function restartSettled(p) {
  const i = p._;
  // Fail closed, the one deliberate break with the sync verbs' "a destroyed
  // handle returns p": restartSettled's whole product is the settle, and a
  // resolved restart on a dead renderer would re-create the false-READY this
  // API exists to close.
  if (!i) return Promise.reject(restartRefusal("destroyed", "restartSettled: the instance is destroyed"));
  // Monotonic per instance: a rid is never reused, so a late ack of an
  // earlier request can never land on a later one.
  const rid = (i.restartRid = (i.restartRid ?? 0) + 1);
  return correlatedRequest(i, { type: "restart", rid }, "restart-done", rid, p);
}

// How long a request waits for its reply before the get* queries resolve
// with their fallback — and restartSettled rejects with restart-timeout. For
// the awaited restart it is a post→ack round-trip budget: the worker handles
// one message at a time, so whatever is queued ahead of the restart is part
// of its cost.
const REQUEST_TIMEOUT_MS = 2000;

/**
 * One request/reply round-trip with the worker.
 *
 * Both the listener and the promise are guaranteed to settle. The hand-rolled
 * version of this removed its listener ONLY when the reply arrived, so a
 * destroy (or a device loss, or a worker that threw) between the post and the
 * reply orphaned the listener and left the promise pending forever — an awaiting
 * caller's whole continuation, retained. A player torn down mid-request leaked
 * one of these per request.
 *
 * The worker reference is captured locally rather than read back through `i`,
 * because destroy() nulls that field — cleanup has to reach the same worker the
 * listener was installed on.
 *
 * @template T
 * @param {any} i - instance internals
 * @param {object} request - message to post
 * @param {string} replyType - `type` of the reply to wait for
 * @param {(data: any) => T} read - extract the result from the reply
 * @param {T} fallback - resolved value if no reply arrives
 * @returns {Promise<T>}
 */
function workerRequest(i, request, replyType, read, fallback) {
  const worker = i.worker;
  const pending = (i.pendingRequests ??= new Set());
  return new Promise((resolve) => {
    let settled = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      pending.delete(abandon);
      worker.removeEventListener("message", handler);
      resolve(value);
    };
    // destroy() calls this for every request still in flight, so teardown
    // settles them at once rather than leaving each to time out.
    const abandon = () => finish(fallback);
    const handler = (e) => {
      if (e.data?.type === replyType) finish(read(e.data));
    };
    // Backstop for a worker that is wedged but NOT destroyed — a device loss
    // mid-request, or a handler that threw before replying.
    const timer = setTimeout(abandon, REQUEST_TIMEOUT_MS);
    pending.add(abandon);
    worker.addEventListener("message", handler);
    worker.postMessage(request);
  });
}

/**
 * The rejecting counterpart of workerRequest: a request whose ANSWER is the
 * product, correlated by a request id instead of matched on reply type alone.
 *
 * workerRequest resolves a fallback when its reply never comes — right for the
 * get* queries, wrong for a restart a caller awaits, whose only honest
 * non-answer is a rejection. This variant matches the reply's `type` AND its
 * `rid`, so ridless acks (the legacy restart, the viewer's self-recovery)
 * and acks of other requests pass it by, and it rejects an `ok: false` reply
 * with the worker's own message.
 *
 * @param {any} i - instance internals
 * @param {object} request - message to post (carries the rid)
 * @param {string} replyType - `type` of the reply to wait for
 * @param {number} rid - the request id the reply must echo
 * @param {Pngine} resolvesWith - what the promise resolves with on ok:true
 * @returns {Promise<Pngine>}
 */
function correlatedRequest(i, request, replyType, rid, resolvesWith) {
  const worker = i.worker;
  const pending = (i.pendingRequests ??= new Set());
  return new Promise((resolve, reject) => {
    let settled = false;
    const finish = (settle, value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      pending.delete(abandon);
      worker.removeEventListener("message", handler);
      worker.removeEventListener("error", crash);
      worker.removeEventListener("messageerror", crash);
      settle(value);
    };
    // destroy() drives this for every request still in flight, the same
    // registry workerRequest's abandons live in. Where those answer the
    // fallback, an awaited restart's only honest destroy answer is a
    // rejection: no reply can arrive once the worker is terminated.
    const abandon = () => finish(reject, restartRefusal("destroyed", `${request.type} request abandoned: the instance was destroyed`));
    const handler = (e) => {
      const d = e.data;
      if (d?.type !== replyType || d.rid !== rid) return;
      if (d.ok === true) finish(resolve, resolvesWith);
      else finish(reject, restartRefusal("restart-failed", d.message || `${replyType} reported failure without a message`));
    };
    // A worker that died mid-request can never ack it. These port-level
    // listeners fire beside routeWorkerMessages' onerror property — hearing
    // the crash here rejects the awaiting caller now instead of at the
    // budget.
    const crash = (e) => finish(reject, restartRefusal("worker-error", (e && e.message) || "worker error"));
    // The budget the get* requests share, rejecting here instead of resolving
    // a fallback: an awaited restart has no honest default answer.
    const timer = setTimeout(
      () => finish(reject, restartRefusal("restart-timeout", `${request.type} round trip exceeded ${REQUEST_TIMEOUT_MS} ms (post to ack, FIFO predecessors included)`)),
      REQUEST_TIMEOUT_MS,
    );
    worker.addEventListener("message", handler);
    worker.addEventListener("error", crash);
    worker.addEventListener("messageerror", crash);
    pending.add(abandon);
    try {
      worker.postMessage(request);
    } catch (err) {
      // The post itself refused (an uncloneable payload, a closed port):
      // the caller hears that error, and nothing of the request survives.
      finish(reject, err);
    }
  });
}

/**
 * A restartSettled rejection: an Error carrying the machine-readable `code`
 * its contract names, so a host can switch on the failure rather than parse
 * the message.
 *
 * @typedef {import("./errors.js").PngineRestartError} RestartRefusal
 * @param {import("./errors.js").PngineRestartErrorCode} code
 * @param {string} message
 */
function restartRefusal(code, message) {
  return new PngineRestartError(code, message);
}

/**
 * Every reflected uniform field by name: its type as WGSL spells it, the
 * `(buffer :name …)` it lives in (null for a payload minted before the
 * buffer-name block), its byte offset and size, and its array length (0 for
 * a scalar/vector/matrix field).
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Promise<Object>} - Map of name -> {type, size, buffer, offset, elemCount}
 */
export function getUniforms(p) {
  const i = p._;
  if (!i) return Promise.resolve({});
  return workerRequest(i, { type: "getUniforms" }, "uniforms", (d) => d.uniforms || {}, {});
}

/**
 * The document's buffers, by name: `{ size, usage, writable, pool,
 * frameWritten }` each. `writable` is whether `:usage` has `copy-dst`, which
 * is what a queue write requires; `frameWritten` means the frame's own
 * queue ops write it every draw, so writeBuffer refuses it — give the host a
 * dedicated buffer instead. Empty before the payload is loaded.
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Promise<Record<string, {size: number, usage: number, writable: boolean, pool: number, frameWritten: boolean}>>}
 */
export function getBuffers(p) {
  const i = p._;
  if (!i) return Promise.resolve({});
  return workerRequest(i, { type: "getBuffers" }, "buffers", (d) => d.buffers || {}, {});
}

/**
 * Every currently created named texture, by SJON name: `{ size, dimension,
 * format, mipLevelCount, arrayDepth, usage, sampleCount, sizeSource, pool,
 * frameWritten, writable, writableAspects }` each. Raw ids are never exposed.
 * `writable` is the current host-write verdict (created, copy-dst, one
 * sample, 2D/3D, not frameWritten, at least one legal aspect);
 * `writableAspects` is format/aspect legality alone. The reply observes the
 * same FIFO position as the other reflection queries, reports the current
 * descriptor after a resize, and is `{}` before load, after device loss and
 * after destroy.
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Promise<Record<string, import("./gpu-host-texture.js").TextureInfo>>}
 */
export function getTextures(p) {
  const i = p._;
  if (!i) return Promise.resolve({});
  return workerRequest(i, { type: "getTextures" }, "textures", (d) => d.textures || {}, {});
}

/**
 * Live resource counts for this instance — the instrument for a long-running
 * session.
 *
 * Resolves to `{gpu: {live, total, cachedBindGroups, executed}, wasmBytes,
 * frameCount, moduleLoaded, deviceLost}`, or nulls if the instance is torn down.
 * `gpu.live` counts the GPU objects the dispatcher is holding right now, by
 * kind; `wasmBytes` is the executor's WASM memory size.
 *
 * The two properties worth asserting over a soak: `gpu.live.*` stays flat as
 * `gpu.executed` climbs (nothing is created per frame), and `wasmBytes` never
 * changes (the shipped executor has no allocator at all, so growth there would
 * itself be a bug).
 *
 * @param {Pngine} p - PNGine instance
 * @returns {Promise<Object>}
 */
export function getStats(p) {
  const i = p._;
  const empty = { gpu: null, wasmBytes: 0, frameCount: 0, moduleLoaded: false, deviceLost: false };
  if (!i) return Promise.resolve(empty);
  return workerRequest(i, { type: "getStats" }, "stats", (d) => d, empty);
}
