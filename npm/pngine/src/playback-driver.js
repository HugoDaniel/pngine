// The pure core of the playback driver: clock reduction, the before-draw hook,
// and the one draw message the two produce together.
//
// State: { playback, frameIndex, lastDrawTime }
//   playback      the existing playback-state.js machine (single owner of time)
//   frameIndex    how many draws this driver has emitted; the hook sees the
//                 value for the draw it is shaping
//   lastDrawTime  the playback time of the last draw emitted, so deltaTime is
//                 the advance in the playback clock (never wall time and never
//                 negative), including across a loop seam
//
// This core is pure with respect to its environment: no performance.now(), no
// RAF, no worker, no audio, no GPU. The clock `now` rides the action; the hook
// and pending host-write maps are inputs; the returned draw message is exactly
// what anim.js would post. anim.js remains the impure driver (step 4 wires this
// core in); the worker protocol is unchanged.

import { initialPlayback, reduce } from "./playback-state.js";
import { PngineBeforeDrawError } from "./errors.js";

/**
 * What the hook receives: exactly the reduced time, its forward advance, and
 * the draw's 0-based index. The published `BeforeDrawArgs` mirrors this object.
 * @typedef {{time: number, deltaTime: number, frameIndex: number}} BeforeDrawArgs
 */

/**
 * The top-level shape of a hook's returned patch. Its entry names and value
 * shapes are narrowed by the generated `Uniforms`/`Buffers`/`Textures` maps in
 * the published `BeforeDrawPatch`; this module validates the containers and
 * top-level keys at runtime, where the types are gone.
 * @typedef {{uniforms?: object|null, buffers?: object|null, textures?: object|null}} BeforeDrawPatch
 */

/**
 * The synchronous before-draw hook. A Promise/thenable return is not part of
 * this type (the published `BeforeDrawHook` rejects it too) and is refused at
 * runtime with the named `before-draw-async` error.
 * @callback BeforeDrawHook
 * @param {BeforeDrawArgs} args
 * @returns {BeforeDrawPatch|void|null}
 */

/** Fresh stopped driver state. A new object each call. */
export function initialPlaybackDriver() {
  return { playback: initialPlayback(), frameIndex: 0, lastDrawTime: 0 };
}

/** The patch keys the contract allows, in draw-message order. */
const PATCH_KEYS = ["uniforms", "buffers", "textures"];

/**
 * The one error a rejected hook produces. It is an Error, not a bare code, so
 * step 4 can pass it to the existing `options.onError` path unchanged; `source`
 * is the stable discriminator, `code` the machine-readable reason.
 * @typedef {import("./errors.js").PngineBeforeDrawError} BeforeDrawError
 */

/** @returns {BeforeDrawError} */
function beforeDrawError(code, message) {
  return new PngineBeforeDrawError(code, message);
}

/** A hook is a function or nothing; anything else is the caller's argument bug. */
function readHook(hook) {
  if (hook === null || hook === undefined) return null;
  if (typeof hook !== "function") throw new TypeError(`beforeDraw must be a function, got ${String(hook)}`);
  return hook;
}

/** A Promise, or any object/function with a callable `then`. */
function isThenable(value) {
  if ((typeof value !== "object" || value === null) && typeof value !== "function") return false;
  return typeof (/** @type {{then?: unknown}} */ (value)).then === "function";
}

/**
 * Validate a hook return into `{ patch, status, error }`. `undefined`/`null`
 * mean "no patch" (nothing to merge); `{}` is a valid explicit empty patch.
 * Anything else is refused before it can reach a draw message.
 */
function readPatch(result) {
  if (result === undefined || result === null) return { patch: null, status: "ran", error: null };
  if (isThenable(result)) {
    return {
      patch: null,
      status: "async",
      error: beforeDrawError(
        "before-draw-async",
        "beforeDraw: the hook returned a Promise/thenable; beforeDraw must be synchronous",
      ),
    };
  }
  if (typeof result !== "object" || Array.isArray(result)) {
    return {
      patch: null,
      status: "invalid",
      error: beforeDrawError(
        "before-draw-invalid",
        `beforeDraw must return an object with uniforms/buffers/textures, undefined, or null; got ${String(result)}`,
      ),
    };
  }
  const bag = /** @type {Record<string, unknown>} */ (result);
  for (const key of Object.keys(bag)) {
    if (!PATCH_KEYS.includes(key)) {
      return {
        patch: null,
        status: "invalid",
        error: beforeDrawError(
          "before-draw-invalid",
          `beforeDraw returned unknown key '${key}'; the patch may only carry uniforms, buffers and textures`,
        ),
      };
    }
  }
  /** @type {{uniforms?: object, buffers?: object, textures?: object}} */
  const patch = {};
  for (const key of PATCH_KEYS) {
    const map = bag[key];
    if (map === undefined || map === null) continue;
    if (typeof map !== "object" || Array.isArray(map)) {
      return {
        patch: null,
        status: "invalid",
        error: beforeDrawError(
          "before-draw-invalid",
          `beforeDraw '${key}' must be an object keyed by name, or null; got ${String(map)}`,
        ),
      };
    }
    patch[key] = map;
  }
  return { patch, status: "ran", error: null };
}

/** The pending host-write maps, normalized to the three draw fields. */
function readPending(pending) {
  const source = pending && typeof pending === "object" ? pending : {};
  return {
    uniforms: source.uniforms ?? null,
    buffers: source.buffers ?? null,
    textures: source.textures ?? null,
  };
}

/**
 * The forward advance in the playback clock, in [0, loop) when a loop is set.
 *
 * A negative difference is a loop seam, with one caveat: wrapping an EXACT
 * multiple leaves floating-point dust (190/60 wraps to 9.999999999999998, whose
 * difference from a previous 10 is -1.8e-15). Adding the loop would turn that
 * dust into a phantom 60 s step, so a difference within the clock's epsilon is
 * "no visible movement" instead.
 */
function forwardDelta(previous, time, loop) {
  const delta = time - previous;
  if (loop === null || loop === undefined) return delta < 0 ? 0 : delta;
  const epsilon = 1e-9 * Math.max(1, Math.abs(loop));
  if (delta < 0) {
    if (-delta <= epsilon) return 0;
    const wrapped = delta + loop;
    return wrapped <= epsilon ? 0 : wrapped;
  }
  return delta;
}

/**
 * Merge one name-keyed map from the pending store and the hook patch. The hook
 * is the later intent and wins a shared name; a pending name the hook does not
 * name rides. `null` is "no map", while `{}` is a present, empty map — exactly
 * the distinction anim.js's takePending already makes for a draw's own maps.
 */
function mergeMap(pending, own) {
  if (pending === null || pending === undefined) {
    if (own === null || own === undefined) return null;
    return { ...own };
  }
  if (own === null || own === undefined) return pending;
  return { ...pending, ...own };
}

/** The playback actions that intend a draw in today's anim.js driver. */
function emitsDraw(action) {
  switch (action.type) {
    case "TICK":
    case "SEEK":
    case "STOP":
    case "SET_FRAME":
      return true;
    default:
      return false;
  }
}

/**
 * One driver transition.
 * @param {{playback: object, frameIndex: number, lastDrawTime: number}} state
 * @param {{type: string, now?: number, time?: number, loop?: number|null, frame?: string|null, record?: number}} action
 * @param {{
 *   hook?: BeforeDrawHook|null,
 *   pending?: {uniforms?: object|null, buffers?: object|null, textures?: object|null},
 *   pointer?: ArrayLike<number>|null,
 * }} [options]
 */
export function drive(state, action, options = {}) {
  const hook = readHook(options.hook);
  const pending = readPending(options.pending);
  const before = state.playback;

  // A tick while paused is not an intended draw: an already-queued RAF callback
  // must not move the clock or run the hook after pause. (The impure driver
  // checks `playing` too; this core makes the callback itself harmless.)
  if (action.type === "TICK" && !before.playing) {
    return { state, draw: null, hook: null, pending, error: null };
  }

  const next = reduce(before, action);
  if (!emitsDraw(action)) {
    return { state: { ...state, playback: next }, draw: null, hook: null, pending, error: null };
  }

  const time = next.time;
  const deltaTime = action.type === "TICK" ? forwardDelta(state.lastDrawTime, time, next.loop) : 0;
  const frameIndex = state.frameIndex;
  const args = { time, deltaTime, frameIndex };
  // A host may keep and mutate the argument object. The draw's time comes from
  // the reduced state, and the trace records the arguments as they were passed.
  const traceArgs = { time, deltaTime, frameIndex };

  /**
   * A failed hook emits no draw: the clock stops where the transition put it,
   * the pending writes stay for the next draw, and the frame counter does not
   * advance because no frame was submitted.
   */
  const fail = (status, error) => {
    const now = action.now === undefined ? next.startedAtMs + next.time * 1000 : action.now;
    return {
      state: { ...state, playback: next.playing ? reduce(next, { type: "PAUSE", now }) : next },
      draw: null,
      hook: { status, args: traceArgs, patch: null },
      pending,
      error,
    };
  };

  let patch = null;
  if (hook) {
    let result;
    try {
      result = hook(args);
    } catch (cause) {
      const err = beforeDrawError(
        "before-draw-threw",
        `beforeDraw: the hook threw: ${cause instanceof Error ? cause.message : String(cause)}`,
      );
      err.cause = cause;
      return fail("threw", err);
    }
    const read = readPatch(result);
    if (read.error) return fail(read.status, read.error);
    patch = read.patch;
  }

  const draw = {
    type: "draw",
    time,
    frame: next.frame ?? null,
    pointer: options.pointer ?? null,
    uniforms: mergeMap(pending.uniforms, patch?.uniforms),
    buffers: mergeMap(pending.buffers, patch?.buffers),
    textures: mergeMap(pending.textures, patch?.textures),
  };
  return {
    state: { playback: next, frameIndex: frameIndex + 1, lastDrawTime: time },
    draw,
    hook: hook ? { status: "ran", args: traceArgs, patch } : null,
    pending: { uniforms: null, buffers: null, textures: null },
    error: null,
  };
}
