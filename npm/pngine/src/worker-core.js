// Shared worker orchestration for the dev (worker.js) and viewer
// (worker-viewer.js) worker threads. Both own WebGPU + the WASM executor + GPU
// resources; this module holds the message-handling spine they share. The thin
// entry files supply the browser environment (`env`) and pick which
// capabilities are active (`opts`).
//
// The worker profiles are esbuild --bundle entries (scripts/bundle.js
// buildWorkerBundle imports gpu.js + loader.js + the worker file), so this
// import is resolved at bundle time — no textual-concatenation caveat like the
// main-thread init inlining.
//
// Every browser / non-deterministic surface is injected through `env` so the
// spine is unit-testable in node (tests/npm/worker-core.test.js):
//   postMessage(msg, transfer?)         — self.postMessage
//   gpu                                 — navigator.gpu (requestAdapter, getPreferredCanvasFormat)
//   makeDispatcher(device, context)     — createCommandDispatcher (a recording fake in tests)
//   instantiate(bytes, imports)         — WebAssembly.instantiate
//   instantiateStreaming(resp, imports) — WebAssembly.instantiateStreaming (allowWasmUrl only)
//   fetchWasm(url)                      — fetch (allowWasmUrl only)
//   makeOffscreen(w, h)                 — new OffscreenCanvas (prefetch only)
//   grabBitmap(source, opts)            — createImageBitmap (prefetch only)
//   now()                               — Date.now (selfRecover cooldown)
//   defer(fn)                           — setTimeout(fn, 0) yield (prefetch only)
//   gpuTextureUsage                     — GPUTextureUsage bit constants
//
// `opts`:
//   allowWasmUrl — handleInit accepts a shared wasmUrl executor fallback (dev);
//                  else only embedded-executor payloads are accepted (viewer).
//   selfRecover  — a device loss self-recovers with a cooldown (viewer); else
//                  the worker stays passive and the host orchestrates the
//                  restart via MSG.RESTART or the next load (dev).
//   makePrefetch — factory (worker-prefetch.createPrefetch) enabling timeline
//                  thumbnail prefetch + the editor-only prefetch / setPlaying /
//                  thumb-spacing messages (dev). Omitted for the viewer so the
//                  whole block is dropped from its bundle. (RESIZE is NOT
//                  gated — both profiles react to a canvas resize.)
//   makePassProfile — factory (pass-profile.createPassProfile) for the opt-in
//                  pass-profile collector and its passProfile / getPassProfile
//                  messages (dev). Omitted for the viewer.

import { createCommandDispatcher, parseUniformTable, parseDeviceLimits, requiredFeaturesFor, canvasAlphaMode, payloadHasGuards } from "./gpu.js";
import { addUniformIdentities, parseUniformIdentities } from "./uniform-identities.js";
import { createUniformLayouts } from "./layout-runtime.js";
import { describeUniforms } from "./uniform-convert.js";
import { parsePayload, preflightPayload, getExecutorImports } from "./loader.js";
import { PngineInitError } from "./errors.js";

// Build flag — read below to gate the wasmUrl fallback branch. The value
// normally arrives from loader.js's module-scope guard, which ESM guarantees has
// evaluated by the time this body runs (we import it above). This restates it
// locally so the coupling is a belt-and-braces detail rather than a load-bearing
// import side-effect: dropping the loader.js import for any reason would
// otherwise turn a build flag into a ReferenceError at message-handling time.
if (typeof EMBEDDED_ONLY === "undefined") globalThis.EMBEDDED_ONLY = false;

// Message types (superset of both workers; the viewer never wires the editor-
// only ones — they fall through to the "Unknown message" throw).
export const MSG = {
  INIT: "init",
  DRAW: "draw",
  LOAD: "load",
  DESTROY: "destroy",
  GET_UNIFORMS: "getUniforms",
  // Host buffer writes ride DRAW (`buffers` beside `uniforms`); this pair is
  // only the listing. docs/plans/public-write-buffer.md.
  GET_BUFFERS: "getBuffers",
  BUFFERS: "buffers",
  // Host texture writes ride DRAW too (`textures`); this pair is the listing
  // (docs/plans/texture-write/04-live-host-api.md D12/D13).
  GET_TEXTURES: "getTextures",
  TEXTURES: "textures",
  GET_STATS: "getStats",
  STATS: "stats",
  RESIZE: "resize",
  READY: "ready",
  ERROR: "error",
  UNIFORMS: "uniforms",
  // Texture→buffer bytes (plan 05, readback contract): the payload is the
  // plan's exact record, posted with its owned byte buffer in the transfer
  // list. Query numbers keep arriving as "queryResult".
  TEXTURE_READBACK: "textureReadback",
  PREFETCH: "prefetch",
  SET_PLAYING: "setPlaying",
  THUMB_SPACING: "thumb-spacing",
  RESTART: "restart",
  // The correlated restart's ack: restartSettled(p) on the host posts
  // {type:"restart", rid} and settles only on the restart-done that echoes
  // the same rid. A ridless restart (the legacy verb, the viewer's
  // self-recovery) is never acked — no ack it could trigger may settle an
  // awaiting host.
  RESTART_DONE: "restart-done",
  // The awaited capture (host captureFrame): {type:"capture", rid, …a draw's
  // own fields} draws, copies the canvas in the same task, waits for the
  // staging map, and answers with one capture-done echoing the rid, the
  // canvas's backing size and format, and the unpadded pixels in the transfer
  // list.
  CAPTURE: "capture",
  CAPTURE_DONE: "capture-done",
  DEVICE_LOST: "device-lost",
  DEVICE_RESTORED: "device-restored",
  // Posted once handleDestroy has released the device. The host terminates on
  // it (init-core.js destroy()), which is what keeps handleDestroy reachable.
  DESTROYED: "destroyed",
};

const NO_EMBEDDED_EXECUTOR_ERROR =
  "No embedded executor in payload. Use an embedded-executor PNG payload, or use pngine/dev with wasmUrl fallback.";

// §9's load-time handshake: a payload whose header says has_guards carries
// frame-program instructions, and an executor that predates them treats each
// as a no-op and reads its OPERANDS as instructions — garbage, silently. The
// executor that runs it must export getControlPtr; refuse the load naming the
// two fixes. A guarded payload that EMBEDS its executor carries a current one
// (the same compiler set the bit), so it passes; an old RUNTIME rendering it
// never reaches this check and the guards run inside the embedded executor.
const GUARDED_PAYLOAD_ERROR =
  "payload uses frame-program guards, but this executor predates them (no getControlPtr export) — re-embed the executor with a current pngine, or run the payload on a newer runtime";

// The default browser environment, wired from worker globals. Only called from
// the worker entries (never node), so the global references are safe here.
export function browserEnv() {
  return {
    postMessage: (msg, transfer) => (transfer ? self.postMessage(msg, transfer) : self.postMessage(msg)),
    gpu: navigator.gpu,
    makeDispatcher: createCommandDispatcher,
    instantiate: (bytes, imports) => WebAssembly.instantiate(bytes, imports),
    instantiateStreaming: (resp, imports) => WebAssembly.instantiateStreaming(resp, imports),
    fetchWasm: (url) => fetch(url),
    makeOffscreen: (w, h) => new OffscreenCanvas(w, h),
    grabBitmap: (source, opts) => createImageBitmap(source, opts),
    now: () => Date.now(),
    defer: (fn) => setTimeout(fn, 0),
    gpuTextureUsage: GPUTextureUsage,
  };
}

/**
 * The spine's pass-profile hook (Clock production-fixture plan §4; dev only,
 * opt-in, off by default). One per spine: it holds the host's options and the
 * collector, puts a fresh collector on every dispatcher the spine wires (a
 * reload or a device-loss recovery builds one) and forwards each report
 * verbatim. Nothing here routes a GPU result into a control (VGPU-18).
 *
 * MODULE-level on purpose: esbuild keeps an unreferenced function that is
 * nested in the spine, so a hook declared inside createWorkerHandlers would
 * ride inert in the viewer's bundle. Out here it is unreferenced under
 * EMBEDDED_ONLY and is dropped whole.
 *
 * @param {typeof import("./pass-profile.js").createPassProfile} make the entry's factory
 * @param {{ device: () => GPUDevice | null, dispatcher: () => { setPassProfile(collector: object | null): void } | null, post: (message: object) => void }} ctx
 *   Accessors, because the spine reassigns `device` and `gpu` as it recovers.
 */
function createPassProfileHook(make, ctx) {
  /** @type {import("./pass-profile.js").PassProfileOptions | null} */
  let options = null;
  /** @type {import("./pass-profile.js").PassProfile | null} */
  let collector = null;
  /**
   * The frame counter as it stood before frame(). The executor runs the frame
   * body at the counter's pre-increment value and advances it on the way out,
   * so the number must be read before — see render().
   */
  let pendingCounter = -1;
  return {
    /**
     * Put a collector on the dispatcher the spine just wired. `firstFrame`:
     * no frame has rendered on it yet, so its next frame runs the `:init` steps.
     * @param {boolean} firstFrame
     */
    attach(firstFrame) {
      const gpu = ctx.dispatcher();
      if (!options || !gpu || !ctx.device()) return;
      // A new collector per dispatcher: its batches belong to one device, and
      // its rows name the generation that submitted them.
      collector = make(/** @type {GPUDevice} */ (ctx.device()), { ...options, firstFrame }, (report) =>
        ctx.post({ type: "passProfileReport", data: report }));
      gpu.setPassProfile(collector);
    },
    /**
     * Take the host's new options, or stop with null. The stopped collector is
     * flushed (its pending rows go out as "expired"), never dropped.
     * @param {import("./pass-profile.js").PassProfileOptions | null} next
     */
    set(next) {
      options = next ?? null;
      const stopped = collector;
      collector = null;
      ctx.dispatcher()?.setPassProfile(null);
      stopped?.dispose("collection switched off");
    },
    /** Called just before wasm.frame(): remembers the counter this frame runs at. */
    before(wasm) {
      pendingCounter = typeof wasm.getFrameCounter === "function" ? wasm.getFrameCounter() : -1;
    },
    /** Just after wasm.frame(): the frame execute() is about to run — its payload, index and controls. */
    frame(payload, frameIndex, controls) {
      if (collector && pendingCounter >= 0) collector.frame(payload, frameIndex, pendingCounter, controls);
      pendingCounter = -1;
    },
    /** The running collector, or null. */
    get: () => collector,
  };
}

export function createWorkerHandlers(env, opts = {}) {
  const { allowWasmUrl = false, selfRecover = false, makePrefetch = null, makePassProfile = null } = opts;
  const post = env.postMessage;

  let canvas, device, context, gpu, wasm, memory;
  let initialized = false;
  let moduleLoaded = false;
  // True from the first statement of handleInit to its READY post. A device
  // loss in that window is an INIT failure, not the loss of a loaded
  // instance; watchDeviceLost records it in `initLost` so handleInit can
  // refuse to report ready. Recovery's loadBytecode runs with this false.
  let initializing = false;
  let initLost = false;
  // True once the current dispatcher has executed a command stream — the
  // reset key for loadBytecode (a FAILED init leaves it dirty too).
  let gpuDirty = false;
  let frameCount = 0;
  let debugMode = false;
  // The bytes of the embedded executor this worker currently runs. Each
  // payload embeds the smallest variant covering its own bytecode
  // (executor/variant.zig selectVariant), so a reload can bring a DIFFERENT
  // one; handleLoad compares against these to decide whether to adopt it.
  let executorBytes = null;
  // Executor↔host ABI version (docs/abi.md); binaries without the export are v1.
  let abiVersion = 1;
  // Last WebGPU uncaptured-error message; dedupes per-frame repeats so the
  // editor's panel gets one postMessage per distinct failure. Reset on load.
  let lastUncapturedError = null;
  // Last command-stream error (gpu.js onError: unknown opcode / empty descriptor)
  // OR a non-zero frame() status. Same per-frame dedupe as lastUncapturedError so
  // a persistently-malformed stream posts one message per distinct fault, not one
  // every RAF. Reset on device setup + load.
  let lastCommandError = null;
  // True while the GPUDevice is lost: draws/prefetch become no-ops so we stop
  // submitting to a dead device. Cleared when a fresh device is acquired.
  let deviceLost = false;
  // Most recent bytecode, retained so device-loss recovery can rebuild every
  // GPU resource on a fresh device without the host re-sending it.
  let lastBytecode = null;
  let uniformMap = null;
  // The EXECUTOR's control table as a host view (65 f32 over getControlPtr;
  // slot 0 is `time`), rebuilt whenever an executor is adopted, and handed to
  // whichever dispatcher then owns rendering — controls are written through
  // gpu.setUniform (§6.1), so the dispatcher needs the view the executor
  // reads. Null on an executor that predates the export; a payload that
  // actually uses controls is refused at load (§9) rather than limping.
  let controlTable = null;
  // The payload's buffer-name block, kept beside the uniform table so
  // getUniforms can name each field's buffer the way writeBuffer speaks it.
  let bufferNames = new Map();
  // The payload's canonical identity view (VGPU-05 Task 2b): a retained
  // section view plus a name → row-offset (or conflicting pair) map.
  // IDENTITY_ABSENT for a payload minted before the block — the getUniforms
  // reply then gains no keys. A malformed state survives the message boundary
  // as the string `malformed`, never collapsing to `absent`. Rebuilt on load.
  let uniformIdentities = { state: 0 };
  // The payload's parsed general layout block (VGPU-06 Task 4). ABSENT for a
  // pre-block payload; a malformed/unsupported block survives as its typed
  // state, so the dispatcher refuses rather than falling back to legacy.
  let uniformLayouts = { state: 0 };
  // The payload's frames by name → index in define order, read out of the
  // executor at load (getFrameCount / getFrameNameId through the string
  // table). Empty on an executor that predates those exports.
  let frameNames = new Map();
  // The `frame` the executor currently holds, as the last draw applied it (a
  // name, or null for unpinned — what init() leaves). The pin is a change,
  // not a per-draw call: a draw whose frame equals this sends nothing.
  let appliedFrame = null;
  // The time of the last frame the worker rendered to the MAIN canvas (the
  // load's first frame, then every draw's), or null before one exists. A
  // resize repaints THIS time (handleResize), so the clock stands still
  // while the presented image catches up with the new backing size.
  let lastFrameTime = null;
  // What the canvas context was configured with. A capture reports them beside
  // its pixels: the format fixes a texel's byte order, and the alpha mode what
  // its fourth byte means.
  let canvasFormat = null;
  let canvasAlpha = null;

  // Normalize a posted payload (ArrayBuffer or view) to a Uint8Array for parsing.
  const toU8 = (b) => (b instanceof Uint8Array ? b : new Uint8Array(b));

  // Self-recovery cooldown (selfRecover capability only) so a shader that
  // re-kills the GPU on reload can't loop lost↔recover.
  let lastRecoverAt = 0;
  const RECOVER_COOLDOWN_MS = 4000;

  // Timeline thumbnail prefetch (dev only) — a separately-bundled capability the
  // viewer never imports. Built below once the spine functions exist.
  let prefetch = null;

  // Pass-profile hook (dev only): absent in the viewer and wherever the entry
  // supplies no factory. The spine reaches it at four guarded sites, each
  // behind the build-time test, so the viewer keeps only the option's default.
  const passProfile = !EMBEDDED_ONLY && makePassProfile
    ? createPassProfileHook(makePassProfile, { device: () => device, dispatcher: () => gpu, post })
    : null;

  // Serializes every render()-and-render-target-sensitive section. handleDraw
  // (the live playhead) and worker-prefetch's drain() (offscreen thumbnails)
  // both call the shared render() → gpu.execute(), which resolves gpu.js's
  // single mutable `targetCtx` (set via setRenderTargetContext). Each incoming
  // Worker message is its own task, so a live 'draw' can be dispatched WHILE a
  // prefetch render is still suspended awaiting the GPU — landing its commands
  // on whichever context drain() last set, and vice versa. This FIFO lock
  // ensures only one of {live draw, prefetch render} ever holds the render
  // target at a time.
  let renderLock = Promise.resolve();
  /**
   * @template T
   * @param {() => Promise<T>} fn
   * @returns {Promise<T>}
   */
  function withRenderLock(fn) {
    const run = renderLock.then(fn, fn);
    renderLock = run.then(
      () => {},
      () => {},
    );
    return run;
  }

  // Build a fresh command dispatcher and (re)apply the 5 setters. Shared by
  // setupGpuStack and loadBytecode's reload reset — the block that was copied
  // four times across the two workers.
  function wireDispatcher() {
    gpu = env.makeDispatcher(device, context);
    gpu.setDebug(debugMode);
    if (memory) gpu.setMemory(memory); // null at first init; handleInit binds it post-executor
    if (controlTable) gpu.setControlTable(controlTable); // re-adopted on a reload's fresh dispatcher
    gpu.setCanvasSize(canvas.width, canvas.height);
    gpu.setOnShaderError((err) => { post({ type: "shader-error", ...err }); });
    gpu.setOnError((err) => reportCommandError(err.message, err.source));
    gpu.setOnQueryResult((results) => { post({ type: "queryResult", data: results }); });
    gpu.setOnTextureReadback((readback) => {
      // The byte array is an owned copy whose buffer nothing else aliases, so
      // the worker message transfers it rather than doubling the pixel bytes.
      post({ type: MSG.TEXTURE_READBACK, data: readback }, [readback.bytes.buffer]);
    });
    // A fresh dispatcher is about to load: its first frame is the payload's.
    // Behind the build-time test, so the viewer bundle drops the call.
    if (!EMBEDDED_ONLY) passProfile?.attach(true);
  }

  // Instantiate `bytes` as a candidate executor WITHOUT binding it. The
  // capacity preflight needs the incoming binary's own exports before any
  // closure state changes, so a refusal can discard the candidate and leave
  // the running engine alone (D6/G0-5). The debug log reads the candidate's
  // memory, not the closure's: nothing is bound yet.
  async function prepareExecutor(bytes, debug) {
    let candidateMemory = null;
    const imports = getExecutorImports({
      log: (ptr, len) => {
        if (debug && candidateMemory) {
          const str = new TextDecoder().decode(new Uint8Array(candidateMemory.buffer, ptr, len));
          console.log("[Executor]", str);
        }
      },
    });

    const { instance } = await env.instantiate(bytes, imports);
    const exports = instance.exports;
    candidateMemory = exports.memory;
    // The control-table view follows the executor it reads: rebuilt on every
    // adoption (a reload can swap executors), valid for the instance's life
    // (the executor never grows its memory). Pushed to the dispatcher on
    // commit — a kept dispatcher (gpuDirty false) must not keep the OLD
    // memory's view.
    const controlTable = typeof exports.getControlPtr === "function"
      ? new Float32Array(candidateMemory.buffer, exports.getControlPtr(), 65)
      : null;
    const abiVersion = exports.getAbiVersion?.() ?? 1;
    if (debug) console.log("[Worker] Executor ABI version:", abiVersion);
    return { bytes, exports, memory: candidateMemory, abiVersion, controlTable };
  }

  // Bind a prepared candidate: wasm/memory/abiVersion are closure state every
  // handler reads at call time, so the swap is picked up everywhere. The
  // dispatcher decodes every command stream out of the EXECUTOR's memory; a
  // swap without this rebind reads the new payload's stream from the old
  // executor's bytes. loadBytecode's dirty-reset re-wires the whole dispatcher
  // (rebinding memory again); this covers a load whose previous init stream
  // was empty (gpuDirty false, dispatcher kept).
  function commitExecutor(prepared) {
    wasm = prepared.exports;
    memory = prepared.memory;
    abiVersion = prepared.abiVersion;
    executorBytes = prepared.bytes;
    controlTable = prepared.controlTable;
    gpu?.setMemory(memory);
    gpu?.setControlTable?.(controlTable);
  }

  // The embedded executor a payload carries, or null when it has none. A
  // payload too malformed to parse reports nothing here: loadBytecode's own
  // parsePayload surfaces that as the load's error, on the same path as
  // before this helper existed.
  function embeddedExecutorOf(bytecode) {
    try {
      return parsePayload(toU8(bytecode)).executor;
    } catch {
      return null;
    }
  }

  // Byte identity, not variant-name equality: two payloads compiled for the
  // same variant embed byte-identical executors, and byte identity is the
  // only comparison that cannot mistake "covers the same plugins" for "is
  // the same build".
  function sameExecutorBytes(a, b) {
    if (a === b) return true;
    if (!a || !b || a.length !== b.length) return false;
    return a.every((byte, i) => byte === b[i]);
  }

  // Parse + §9 handshake + capacity preflight, in that order, against the
  // executor that will run the payload. Every load calls this BEFORE changing
  // closure state or writing memory; it returns the parsed geometry so a
  // caller never repeats the parser. A refusal is an ordinary load error: the
  // dispatch catch posts it and the running engine is untouched.
  function preflightBytecode(bytecodeArray, exports) {
    const parsed = parsePayload(bytecodeArray);
    if (payloadHasGuards(bytecodeArray) && typeof exports?.getControlPtr !== "function") {
      throw new Error(GUARDED_PAYLOAD_ERROR);
    }
    const { headLen, dataLen } = preflightPayload(parsed, exports);
    return { parsed, headLen, dataLen };
  }

  // One command-stream fault to the host, deduped per distinct message so a
  // fault that repeats every RAF (a persistently-bad stream, a frame that
  // keeps refusing, a pin that keeps naming nothing) posts once. Reset on
  // device setup and load, beside lastUncapturedError.
  function reportCommandError(message, source) {
    if (message === lastCommandError) return;
    lastCommandError = message;
    console.error("[Worker] GPU command error:", message);
    post({ type: "gpu-error", message, source });
  }

  // Pin the frame `frame()` renders, by the name the draw message carries
  // (null releases). The executor keys frames by index; the name resolves
  // through `frameNames`. A name the payload does not define, or an executor
  // that predates the export, is refused through the same channel every other
  // command fault takes — and the draw still renders, on whatever was pinned
  // before, the way a refused host write does not skip the frame.
  const NO_FRAME = 0xffffffff;
  function applyFrame(name) {
    appliedFrame = name;
    if (typeof wasm.setFrame !== "function") {
      if (name !== null) reportCommandError(`setFrame: '${name}' cannot be pinned — this embedded executor predates the setFrame export; re-embed with a current pngine`, "set-frame");
      return;
    }
    if (name === null) {
      wasm.setFrame(NO_FRAME);
      return;
    }
    const index = frameNames.get(name);
    if (index === undefined) {
      const defined = [...frameNames.keys()].join(", ") || "none";
      reportCommandError(`setFrame: no frame named '${name}' (the payload defines: ${defined})`, "set-frame");
      return;
    }
    const status = wasm.setFrame(index);
    if (status !== 0) reportCommandError(`setFrame: '${name}' refused by the executor (status ${status})`, "set-frame");
  }

  // Acquire a GPUDevice, wire its error/lost handlers, configure the visible
  // (+ prefetch) contexts, and build a fresh dispatcher. Shared by first init
  // and device-loss recovery: the executor + OffscreenCanvas survive a loss.
  async function setupGpuStack(bytecode) {
    const adapter = await env.gpu?.requestAdapter();
    if (!adapter) throw new Error("WebGPU not supported");

    // Opportunistically request every optional feature the adapter supports so a
    // bytecode using a feature-gated value (tier1 16-bit formats, bgra8 srgb,
    // depth32float-stencil8, dual-source blend) renders wherever hardware allows.
    const descriptor = { requiredFeatures: requiredFeaturesFor(adapter) };

    // Authored device limits (flags bit 2) are REQUIREMENTS, unlike the
    // opportunistic features above — pass them VERBATIM into requestDevice. An
    // unsatisfiable limit rejects requestDevice → the loud error surface (dispatch
    // catch → MSG.ERROR). No clamping to the adapter (§5.3b fail-loud).
    const limits = bytecode ? parseDeviceLimits(toU8(bytecode)) : null;
    if (limits) descriptor.requiredLimits = limits;

    device = await adapter.requestDevice(descriptor);
    deviceLost = false;
    lastUncapturedError = null;
    lastCommandError = null;

    // Surface WebGPU validation / OOM / internal errors to the main thread.
    // Dedupe identical consecutive messages — a single bad draw fires per-frame.
    device.onuncapturederror = (event) => {
      const message = event.error.message;
      if (message === lastUncapturedError) return;
      lastUncapturedError = message;
      console.error("[Worker] WebGPU uncaptured error:", message);
      post({ type: "gpu-error", message, source: "uncaptured" });
    };
    watchDeviceLost(device);

    context = canvas.getContext("webgpu");
    const format = env.gpu.getPreferredCanvasFormat();
    // Header flag bit 3 → "premultiplied"; no payload → the spec default.
    const alphaMode = bytecode ? canvasAlphaMode(toU8(bytecode)) : "opaque";
    context.configure({ device, format, alphaMode, usage: env.gpuTextureUsage.RENDER_ATTACHMENT | env.gpuTextureUsage.COPY_SRC });
    canvasFormat = format;
    canvasAlpha = alphaMode;

    prefetch?.configure(device, format, alphaMode);

    wireDispatcher();
    gpuDirty = false;
  }

  // Attach a one-shot lost handler. `reason === 'destroyed'` is our own
  // device.destroy() (teardown) — ignore it. A genuine loss stops draws and
  // notifies the host. With selfRecover the worker rebuilds itself once (cooldown
  // guarded); otherwise it stays passive and the host decides when to restart.
  function watchDeviceLost(dev) {
    dev.lost
      .then((info) => {
        if (dev !== device) return; // superseded by a newer device (already recovered)
        if (info.reason === "destroyed") return; // intentional teardown
        deviceLost = true;
        if (initializing) initLost = true;
        console.error("[Worker] WebGPU device lost:", info.message);
        post({ type: MSG.DEVICE_LOST, message: info.message || "GPU device lost", reason: info.reason });
        if (selfRecover) {
          const nowMs = env.now();
          if (nowMs - lastRecoverAt > RECOVER_COOLDOWN_MS) {
            lastRecoverAt = nowMs;
            // Through the FIFO, like every other state change: a direct call
            // ran recovery beside the dispatch chain, and a LOAD landing while
            // it awaited its device saw `deviceLost` still true and began a
            // second one — two devices for one loss, one never destroyed.
            dispatch({ type: MSG.RESTART });
          }
        }
      })
      .catch(() => {});
  }

  // Rebuild the GPU stack on a fresh device and reload a shader — the new one if
  // supplied, else the last good bytecode — then report ready.
  //
  // The stack being replaced is RELEASED first, not abandoned: the old
  // dispatcher's destroy() closes its bitmaps, drops its tables and flips
  // `alive` so a create still suspended in it lands nowhere; the old device's
  // destroy() is a spec no-op on a lost device and frees a LIVE one — the
  // limits-exceed reload replaces a device nothing lost, and every buffer and
  // texture of the previous payload stayed allocated with it until GC.
  // `watchDeviceLost` ignores the resulting `destroyed` reason. (Third leak
  // pass, LEAK-06's edge)
  //
  // Returns `true` once a real rebuild ran, or a string naming the state that
  // made it a no-op — the caller with a rid reports that as an ok:false ack
  // rather than certifying a rebuild that never happened.
  async function recoverDevice(bytecode) {
    if (!initialized) return "not initialized";
    const bc = bytecode ?? lastBytecode;
    // selfRecover fires auto-recovery, which can race a loss before the first
    // load lands a bytecode — the viewer bails then; the passive (dev) path
    // rebuilds an empty stack unconditionally, matching the original workers.
    if (!bc && selfRecover) return "no bytecode retained to rebuild from";
    // A recovery destroys the live device and dispatcher it is about to
    // replace, so prove the payload fits the running executor BEFORE that
    // release: a refusal leaves the prior executor, payload and control view
    // intact (D6).
    if (bc) preflightBytecode(toU8(bc), wasm);
    moduleLoaded = false;
    gpu?.destroy();
    gpuDirty = false;
    device?.destroy();
    await setupGpuStack(bc); // fresh device clears deviceLost; re-applies authored limits
    if (bc) await loadBytecode(bc);
    post({ type: MSG.DEVICE_RESTORED });
    post({ type: MSG.READY, frameCount, abiVersion });
    return true;
  }

  /**
   * An Error raised inside the worker may carry the typed halves the host
   * contract promises across the worker boundary. `source` names the phase or
   * seam (an INIT failure is "init", a dispatcher fault "validation" or
   * "set-uniform"), `code` the underlying operation's stable refusal (a
   * decoder's "malformed-image", a loss marker, …), and `operation` the
   * operation that refused (e.g. "createImageBitmap"). Errors reach the worker
   * as plain Error, so these are optional and set only by the code that
   * refines the error; a reader narrows on the field rather than assuming
   * every Error carries it.
   *
   * @typedef {Error & {source?: string, code?: string, operation?: string}} WorkerFailure
   */

  // Turn a failure during INIT into the typed error the host contract carries:
  // the phase is `init`, and the underlying typed code (a decoder's
  // `malformed-image`, a loss marker, …) survives the worker boundary. The
  // wire carries no authored step names, so the message names the failing
  // operation/resource — never the SJON spelling, which the runtime does not
  // receive.
  function initFailure(err) {
    /** @type {WorkerFailure} */
    const cause = err instanceof Error ? err : new Error(String(err));
    return new PngineInitError(cause.message, {
      code: cause.code,
      operation: cause.operation,
    });
  }

  // Release everything a failed INIT half-built, leaving `initialized` false
  // and no dispatcher/device/executor behind. The canvas and the prefetch
  // capability are kept: a later INIT on the same worker re-acquires the stack
  // on the host's canvas. Task 2 found a rejected init stream latched
  // `initialized = true` before `loadBytecode` ran, so that later INIT answered
  // "Already initialized" for an instance that was never initialised; this
  // unwind is what lets it try again instead.
  function releaseFailedInit() {
    moduleLoaded = false;
    initialized = false;
    gpuDirty = false;
    uniformMap = null;
    bufferNames = new Map();
    uniformIdentities = { state: 0 };
    uniformLayouts = { state: 0 };
    frameNames = new Map();
    appliedFrame = null;
    frameCount = 0;
    lastFrameTime = null;
    canvasFormat = null;
    canvasAlpha = null;
    lastBytecode = null;
    executorBytes = null;
    abiVersion = 1;
    controlTable = null;
    gpu?.destroy();
    gpu = null;
    if (device) {
      device.destroy();
      device = null;
    }
    wasm = null;
    memory = null;
    prefetch?.reset();
  }

  async function handleInit(data) {
    if (initialized) throw new Error("Already initialized");

    canvas = data.canvas;
    debugMode = data.debug;
    initializing = true;
    initLost = false;
    try {
      // Parse, then instantiate the executor the payload will run on and
      // preflight against ITS OWN capacities — all before acquiring a GPU
      // device, building a dispatcher, or binding any closure state. A refusal
      // therefore leaves the worker uninitialized, with no half-built stack.
      let payloadInfo = null;
      let hasEmbeddedExecutor = false;
      if (data.bytecode) {
        try {
          payloadInfo = parsePayload(new Uint8Array(data.bytecode));
          hasEmbeddedExecutor = payloadInfo.hasEmbeddedExecutor;
        } catch (e) {
          // Viewer refuses anything but a valid embedded payload; dev falls back.
          const why = e instanceof Error ? e.message : String(e);
          if (!allowWasmUrl) throw new Error(`Invalid payload for viewer: ${why}`);
          if (data.debug) console.log("[Worker] Bytecode parse failed, using shared executor:", why);
        }
      } else if (!allowWasmUrl) {
        throw new Error("No payload data provided");
      }

      let prepared = null;
      if (hasEmbeddedExecutor && payloadInfo.executor) {
        // Use embedded executor from PNG payload
        prepared = await prepareExecutor(payloadInfo.executor, data.debug);
        preflightBytecode(payloadInfo.payload, prepared.exports);
      } else if (!EMBEDDED_ONLY && allowWasmUrl) {
        // Use shared executor from wasmUrl fallback (dev only). The EMBEDDED_ONLY
        // guard lets esbuild drop this whole branch (and getWasmImports) from the
        // viewer worker bundle, which is built --define:EMBEDDED_ONLY=true — the
        // same per-profile define loader.js already uses. `allowWasmUrl` still
        // gates it at runtime for the raw (un-defined) module path.
        if (!data.wasmUrl) throw new Error("wasmUrl required (no embedded executor)");

        const resp = await env.fetchWasm(data.wasmUrl);
        if (!resp.ok) throw new Error(`Failed to fetch WASM: ${resp.status}`);

        const { instance } = await env.instantiateStreaming(resp, getWasmImports());
        if (data.bytecode) preflightBytecode(toU8(data.bytecode), instance.exports);
        const exports = instance.exports;
        prepared = {
          bytes: null, // a shared executor is not this worker's embedded one
          exports,
          memory: exports.memory,
          abiVersion: exports.getAbiVersion?.() ?? 1,
          // Same view the embedded path builds: the shared executor's own table,
          // handed to the dispatcher for setUniform routing.
          controlTable: typeof exports.getControlPtr === "function"
            ? new Float32Array(exports.memory.buffer, exports.getControlPtr(), 65)
            : null,
        };
      } else {
        throw new Error(NO_EMBEDDED_EXECUTOR_ERROR);
      }

      // The executor is instantiated and proven loadable; only now acquire the
      // GPU device + contexts + dispatcher (shared with device-loss recovery).
      // Memory isn't bound yet — the commits below do that. The raw PNGB carries
      // any authored requiredLimits, applied at device creation.
      await setupGpuStack(data.bytecode);
      if (initLost) throw new Error("GPU device lost during init");

      if (prepared.bytes) {
        if (data.debug) console.log("[Worker] Using embedded executor from payload");
        commitExecutor(prepared);
        await loadBytecode(payloadInfo.payload);
      } else {
        wasm = prepared.exports;
        memory = prepared.memory;
        abiVersion = prepared.abiVersion;
        controlTable = prepared.controlTable;
        if (data.debug) console.log("[Worker] Executor ABI version:", abiVersion);
        gpu.setMemory(memory);
        gpu.setControlTable?.(controlTable);

        if (data.bytecode) await loadBytecode(data.bytecode);
      }

      // A loss that resolved while the first frame's stream was in flight is
      // still an INIT failure: the device the instance would draw on is dead.
      if (initLost) throw new Error("GPU device lost during init");

      // Only now is the instance initialised. The old code set this before
      // loadBytecode, which is exactly the partial state Task 2 found.
      initialized = true;
    } catch (err) {
      releaseFailedInit();
      throw initFailure(err);
    } finally {
      initializing = false;
    }

    post({ type: MSG.READY, width: canvas.width, height: canvas.height, frameCount, abiVersion });
  }

  async function handleLoad(data) {
    if (!initialized) throw new Error("Not initialized");

    // A reload can embed a DIFFERENT executor than the one this worker runs.
    // Every payload embeds the smallest variant covering its own bytecode
    // (executor/variant.zig selectVariant), and a variant compiled without a
    // plugin emits NO command for that plugin's opcodes (wasm_entry.zig's
    // comptime-gated handlers take the skipOpcodeParams branch). Running the
    // new bytecode on the first payload's variant silently drops resource
    // creation: rotating_cube after simple_triangle never created its depth
    // texture, gpu.js applyPendingPassState dropped the depth attachment it
    // could not resolve, and the pass then mismatched the very pipeline the
    // same stream built ("setPipeline: color and depth targets from pass do
    // not match pipeline" — the reuse path's cross-payload failure, both
    // engines). Adopt the payload's own executor FIRST — before the
    // device-lost and limits rebuilds, whose loadBytecode must also run on
    // it. Byte-identical executors (same variant, the common reload chain)
    // keep the running instance; a payload without one keeps it too.
    const incoming = embeddedExecutorOf(data.bytecode);
    if (incoming && !sameExecutorBytes(incoming, executorBytes)) {
      if (debugMode) console.log("[Worker] Reload embeds a different executor; adopting it");
      // G0-5: preflight against the INCOMING executor before its swap is
      // committed. A payload that does not fit the executor it embeds must
      // leave this worker on the previous executor and payload — D6 has no
      // exemption for "different executor".
      const prepared = await prepareExecutor(incoming, debugMode);
      preflightBytecode(toU8(data.bytecode), prepared.exports);
      commitExecutor(prepared);
    }

    // A load arriving while the device is lost (the user edited past the crash)
    // rebuilds the device first, then loads the NEW shader — the natural restart.
    if (deviceLost) {
      await recoverDevice(data.bytecode);
      return;
    }
    // A reload whose authored limits exceed the LIVE device's limits can't run on
    // the existing device (its pipelines would fail validation with no
    // explanation) — rebuild a fresh device with the higher requiredLimits.
    // recoverDevice → setupGpuStack re-reads the limits from this same bytecode.
    const wanted = parseDeviceLimits(toU8(data.bytecode));
    if (wanted && exceedsDeviceLimits(wanted, device.limits)) {
      await recoverDevice(data.bytecode);
      return;
    }
    // New bytecode → new failure surface; don't let a stale dedupe key silence
    // the first uncaptured / command error produced by the reloaded shader.
    lastUncapturedError = null;
    lastCommandError = null;
    await loadBytecode(data.bytecode);
    post({ type: MSG.READY, frameCount, abiVersion });
  }

  // True if any authored limit exceeds what the live device grants (undefined =
  // a name this device doesn't expose → not comparable, treated as non-exceeding;
  // it never applied to the live device and requestDevice would have rejected it).
  function exceedsDeviceLimits(wanted, deviceLimits) {
    for (const name in wanted) {
      const have = deviceLimits[name];
      if (typeof have === "number" && wanted[name] > have) return true;
    }
    return false;
  }

  // Load bytecode via the wasm_entry.zig interface: getBytecodePtr/setBytecodeLen
  // for input, init() to emit resource-creation commands, frame() to render,
  // getCommandPtr/getCommandLen for the command-buffer output.
  async function loadBytecode(bytecode) {
    // Normalize once, before every consumer below.
    const bytecodeArray = bytecode instanceof Uint8Array ? bytecode : new Uint8Array(bytecode);

    // Parse (02.1's geometry guard), then the §9 handshake, then the capacity
    // preflight — all BEFORE any closure state changes or memory write. A
    // refusal here leaves the running engine exactly as it was: no dispatcher
    // reset, no byte writes, and `lastBytecode` still the prior payload. init()
    // has not run, so there is no half-loaded state to unwind.
    const { headLen, dataLen } = preflightBytecode(bytecodeArray, wasm);

    // Reset GPU state if the dispatcher has executed anything. Keyed on
    // `gpuDirty`, not `moduleLoaded`: the latter is set only on SUCCESS, so a
    // load whose init stream rejected midway (an undecodable image blob, a
    // refused wasm module) left its half-filled dispatcher in place and the
    // next load ran on it — every create guard then skipped the new payload's
    // resources for ids the failed one had filled. (Third leak pass)
    if (gpuDirty) {
      gpu.destroy();
      wireDispatcher();
      gpuDirty = false;
    }
    moduleLoaded = false;
    uniformMap = null;
    bufferNames = new Map();
    uniformIdentities = { state: 0 };
    uniformLayouts = { state: 0 };

    // Split PNGB: bytecode (small) → bytecodePtr, data section (large) → dataPtr
    lastBytecode = bytecodeArray; // retain so device-loss recovery can rebuild resources

    // Header + executor + opcodes + strings → bytecode buffer
    const bytecodePtr = wasm.getBytecodePtr();
    new Uint8Array(memory.buffer, bytecodePtr, headLen).set(bytecodeArray.subarray(0, headLen));
    wasm.setBytecodeLen(headLen);

    // Data section → separate data buffer (avoids bytecode buffer overflow for large payloads).
    // setDataLen is called EVERY load — with 0 for an empty section, which the
    // ABI defines as single-buffer mode — so a reload never inherits the
    // previous payload's data length.
    if (dataLen > 0) {
      const dataPtr = wasm.getDataPtr();
      new Uint8Array(memory.buffer, dataPtr, dataLen).set(bytecodeArray.subarray(headLen, headLen + dataLen));
    }
    wasm.setDataLen(dataLen);

    // Parse uniform table from bytecode before init (for runtime reflection).
    // The same section carries the buffer- and texture-name blocks, when the
    // payload has them; a payload without one names nothing, and every host
    // write by that kind of name is refused as unknown rather than guessed.
    const { uniforms, buffers, textures, strings, identity, duplicates, layout } = parseUniformTable(bytecodeArray);
    uniformMap = uniforms;
    bufferNames = buffers ?? new Map();
    uniformIdentities = parseUniformIdentities(bytecodeArray, identity, strings);
    uniformLayouts = createUniformLayouts(bytecodeArray, layout);
    const textureNames = textures ?? new Map();
    if (debugMode && uniforms.size > 0) {
      console.log(`[Worker] Parsed ${uniforms.size} uniform fields:`, [...uniforms.keys()]);
    }

    // Initialize: parse bytecode and emit resource creation commands
    const initResult = wasm.init();
    if (initResult !== 0) {
      throw new Error(`Init failed: ${initResult}`);
    }

    // Execute the init command buffer (creates GPU resources). The dispatcher
    // is dirty from here on, whether or not the stream completes.
    const initPtr = wasm.getCommandPtr();
    const initLen = wasm.getCommandLen();
    if (initPtr && initLen > 0) {
      gpuDirty = true;
      await gpu.execute(initPtr);
      // The loss handler resolves during an async init command (a bitmap
      // decode, a wasm compile). Stop before the first frame runs the one-time
      // list on a dead device; handleInit reports the init failure, not ready.
      if (initLost) throw new Error("GPU device lost during init");
    }

    // Set uniform table after resources are created (buffers/textures exist now)
    gpu.setUniformTable(uniformMap, duplicates);
    gpu.setUniformIdentities?.(uniformIdentities);
    gpu.setUniformLayouts?.(uniformLayouts);
    gpu.setBufferNames(bufferNames);
    gpu.setTextureNames(textureNames);

    // The payload's frames, by name, out of the executor that just indexed
    // them. init() cleared any pin on the executor side, so the tracker says
    // so (null: unpinned) and the next draw re-applies whatever the host
    // still holds. An executor that predates getFrameCount cannot say, so
    // the count stays at the historical 1.
    frameNames = new Map();
    const frames = wasm.getFrameCount?.() ?? 1;
    if (wasm.getFrameNameId) {
      for (let i = 0; i < frames; i++) frameNames.set(strings[wasm.getFrameNameId(i)] ?? `frame_${i}`, i);
    }
    appliedFrame = null;

    moduleLoaded = true;
    frameCount = frames;
    prefetch?.reset();

    // First frame render
    await render(0, canvas.width, canvas.height);
    lastFrameTime = 0;
  }

  async function render(time, width, height) {
    gpu.setTime(time);
    // BEFORE frame(), not after: the executor runs the frame body at the
    // counter's pre-increment value and advances it on the way out, so the
    // number this frame's pooled bindings were selected with is the one
    // readable here. Reading it after would jitter one frame ahead of the
    // history buffer it is supposed to match.
    if (wasm.getFrameCounter) gpu.setFrameCounter(wasm.getFrameCounter());
    // The pass-profile hook reads the frame counter here, before frame()
    // (the build-time test keeps the viewer free of the hook).
    if (!EMBEDDED_ONLY && passProfile) passProfile.before(wasm);

    const result = wasm.frame(time, width, height);
    if (result !== 0) {
      // The executor refused to build this frame's command buffer — the host was
      // never told before (console-only). Surface it as a gpu-error (deduped so a
      // persistently-failing frame posts once, not every RAF).
      reportCommandError(`frame() returned status ${result}`, "frame");
      return result;
    }

    const ptr = wasm.getCommandPtr();
    const len = wasm.getCommandLen();
    if (!ptr || len === 0) return 0;

    // Which frame this is and which controls it reads, for the declared-pass match.
    if (!EMBEDDED_ONLY && passProfile) {
      passProfile.frame(lastBytecode, appliedFrame === null ? 0 : frameNames.get(appliedFrame) ?? 0, controlTable);
    }
    await gpu.execute(ptr);
    return 0;
  }

  // A render that leaves the executor exactly where it found it. The frame
  // counter IS the ping-pong pool phase, and wasm.frame() advances it, so an
  // extra render between live frames would invert every pooled binding. Callers
  // that must not disturb the animation (the timeline thumbnails, and the
  // resize repaint below) save and restore the counter around the render;
  // executors older than the additive setFrameCounter export keep the
  // historical drift (`wasm` is read at call time; it is null while the
  // prefetch capability is being built).
  async function renderEphemeral(t, w, h) {
    const save = typeof wasm?.setFrameCounter === "function" ? wasm.getFrameCounter() : undefined;
    try {
      await render(t, w, h);
    } finally {
      if (save !== undefined) wasm.setFrameCounter(save);
    }
  }

  // The control table gets the same save/restore around a preview — at most
  // 64 floats (§6.2). The SNAPSHOT is the prefetch's to take, inside its own
  // locked section BEFORE it applies the thumbnail's uniforms: one taken
  // here, inside renderEphemeral, would capture the thumbnail's values, and
  // the resize repaint never changes controls at all. Restoring writes every
  // slot back; slot 0 is the frame's own time and frame() overwrites it
  // before the next body runs. A preview still cannot undo GPU work — the
  // uniform writes that went to buffers stay.
  function snapshotControls() {
    return controlTable ? controlTable.slice() : null;
  }
  function restoreControls(saved) {
    if (controlTable && saved) controlTable.set(saved);
  }

  // The locked section every draw shares: the host state it carries at the
  // head of the frame, the frame itself, and the clock it leaves behind. A
  // plain draw runs it and moves on; a capture runs it and then reads the
  // canvas from inside the same lock before anything else can draw over it.
  async function applyHostStateAndRender(data, t) {
    // Host inputs land INSIDE the render lock (§6.2), at the head of the
    // frame that carries them: uniforms and controls first, host buffer
    // writes beside them, then the frame. Applied before the lock was
    // taken, a thumbnail render could run between a draw's writes and its
    // frame — overwriting the draw's control values with the thumbnail's
    // `scene` lane, or leaking the draw's into the thumbnail, depending on
    // the interleave. A control rides this same `uniforms` map (§6.1), so
    // it inherits the ordering for free.
    if (data.uniforms && typeof data.uniforms === "object") {
      // The counter is read inside the lock and BEFORE frame(), the same
      // render() read the buffer writes use: a `poolIndex: "active"` uniform
      // must select the member this frame's pooled bindings read, and a
      // preview moves/restores the counter under this same lock. Passing it
      // out-of-band keeps "active" off the main thread and out of PNID;
      // undefined on an executor that predates the export, which the
      // resolver refuses rather than guessing member zero.
      const count = gpu.setUniforms(data.uniforms, wasm.getFrameCounter?.());
      if (debugMode && count > 0) {
        console.log(`[Worker] Set ${count} uniforms`);
      }
    }
    // Host buffer writes ride the draw message and land at the head of the
    // frame that carries them — INSIDE the render lock, like the uniforms
    // above, because a `poolIndex: "active"` write resolves against the
    // executor's frame counter, and a prefetch thumbnail render moves and
    // restores that counter under this same lock (renderEphemeral). Read
    // outside it, the counter could be a thumbnail's. The read is the one
    // render() makes: BEFORE frame(), the value this frame's pooled
    // bindings are selected with; undefined on an executor that predates
    // the export, which the dispatcher reports rather than guessing 0.
    if (data.buffers && typeof data.buffers === "object") {
      const n = gpu.writeBuffers(data.buffers, wasm.getFrameCounter?.());
      if (debugMode && n > 0) console.log(`[Worker] Wrote ${n} host buffers`);
    }
    // Host texture writes follow the buffers in the same locked section
    // (D12: uniforms → buffers → textures), so the frame's own static queue
    // operations, which run after this section, may overwrite them. The
    // counter is read here, inside the lock and before frame(): `"active"`
    // must resolve the member this frame's pooled bindings read, not a
    // post-frame value (a preview moves and restores the counter under the
    // same lock, so an outside read could be a thumbnail's).
    if (data.textures && typeof data.textures === "object") {
      const n = gpu.writeTextures(data.textures, wasm.getFrameCounter?.());
      if (debugMode && n > 0) console.log(`[Worker] Wrote ${n} host textures`);
    }
    // The frame this draw renders: a name, or null for the executor's own
    // choice (its first frame; the animation-table scheduler is retired).
    // Applied only when it differs from what the executor already holds; a
    // draw from a main thread that never sends `frame` reads as null.
    const frame = data.frame ?? null;
    if (frame !== appliedFrame) applyFrame(frame);
    const status = await render(t, canvas.width, canvas.height);
    // Inside the lock, so a resize queued behind this draw repaints the
    // frame this draw presented, not the one before it.
    lastFrameTime = t;
    return status;
  }

  async function handleDraw(data) {
    if (!initialized || !moduleLoaded || deviceLost) return;

    // Apply pointer state before rendering (if provided)
    if (data.pointer) gpu.setPointer(data.pointer);

    const t = data.time ?? 0;
    await withRenderLock(() => applyHostStateAndRender(data, t));

    // Opportunistic thumbnail emission + prefetch drain (dev capability).
    prefetch?.afterDraw(t);
  }

  // A draw the host awaits and reads back: captureFrame. Runs the same locked
  // section as a plain draw, then copies the canvas out before the lock opens.
  async function handleCapture(data) {
    if (!initialized || !moduleLoaded || deviceLost) {
      throw new Error(deviceLost ? "the device is lost: restart the instance before capturing" : "nothing is loaded to capture");
    }
    if (data.pointer) gpu.setPointer(data.pointer);
    const t = data.time ?? 0;
    return withRenderLock(async () => {
      const status = await applyHostStateAndRender(data, t);
      if (status !== 0) throw new Error(`frame() returned status ${status}`);
      if (deviceLost) throw new Error("the device is lost: restart the instance before capturing");
      return captureCanvas();
    });
  }

  // Copy the canvas texture left by the just-submitted frame into an owned,
  // unpadded byte array.
  //
  // The copy is submitted in the SAME event-loop task as the frame's own submit
  // because a canvas's current texture expires when the task ends. Queue order
  // guarantees the copy observes the frame's writes, so `mapAsync` completion
  // is itself the GPU-completion signal. `getPreferredCanvasFormat()` is always
  // 4 bytes per texel (bgra8unorm or rgba8unorm); `bytesPerRow` is padded to a
  // 256-byte multiple as WebGPU requires for multi-row copies, then trimmed to
  // `width * 4` so callers receive tightly packed rows.
  async function captureCanvas() {
    const width = canvas.width;
    const height = canvas.height;
    const shape = { width, height, format: canvasFormat, alphaMode: canvasAlpha };
    if (width === 0 || height === 0) return { ...shape, pixels: new Uint8Array(0) };
    const rowBytes = width * 4;
    const bytesPerRow = Math.ceil(rowBytes / 256) * 256;
    // GPUBufferUsage.MAP_READ (0x0001) | COPY_DST (0x0008); GPUMapMode.READ (1).
    const staging = device.createBuffer({ size: bytesPerRow * height, usage: 0x0001 | 0x0008 });
    try {
      const encoder = device.createCommandEncoder();
      encoder.copyTextureToBuffer(
        { texture: context.getCurrentTexture() },
        { buffer: staging, bytesPerRow, rowsPerImage: height },
        { width, height, depthOrArrayLayers: 1 },
      );
      device.queue.submit([encoder.finish()]);
      await staging.mapAsync(1);
      const mapped = new Uint8Array(staging.getMappedRange());
      const pixels = new Uint8Array(rowBytes * height);
      for (let y = 0; y < height; y++) {
        pixels.set(mapped.subarray(y * bytesPerRow, y * bytesPerRow + rowBytes), y * rowBytes);
      }
      staging.unmap();
      return { ...shape, pixels };
    } finally {
      staging.destroy();
    }
  }

  // A resize is applied the moment it arrives, then the frame the player is
  // paused on is repainted at the new size. The backing store the PAGE reads
  // (the placeholder canvas's attributes) and the visible image both heal only
  // when a frame is PRESENTED; without the repaint a paused clock kept the old
  // frame stretched into the new CSS box and the reported backing stale until
  // the next draw. The repaint is not a draw the host asked for and not a
  // tick: renderEphemeral restores the executor's frame counter (the
  // ping-pong pool phase) and the time is the last presented frame's own, so
  // the animation state stands still while the image catches up. With nothing
  // presented yet (init not complete, or a load that never rendered) there is
  // no current frame to repaint, and a lost device has nothing to present on.
  async function handleResize(data) {
    if (canvas) {
      canvas.width = data.width;
      canvas.height = data.height;
    }
    prefetch?.resize(data.width, data.height);
    // Rebuild canvas-bound textures (e.g. depth attachments sized to the canvas)
    // so they stay in sync with the swap chain.
    gpu?.resizeCanvasBound?.(data.width, data.height);
    if (lastFrameTime === null || !moduleLoaded || deviceLost || !canvas || !gpu) return;
    const t = lastFrameTime;
    await withRenderLock(() => renderEphemeral(t, canvas.width, canvas.height));
  }

  // Release everything this worker owns and tell the host it may terminate us.
  //
  // The ack is what makes this run at all: destroy() used to post `destroy` and
  // terminate on the very next line, which discards the undelivered message —
  // so this function was dead code on the normal path and the GPUDevice was
  // left to the browser's reclamation of the worker agent. Now the host waits
  // for MSG.DESTROYED (or a 250ms fallback), which also means the nulling below
  // is load-bearing rather than ceremony: between the ack and the terminate
  // this worker genuinely outlives its device.
  function handleDestroy() {
    moduleLoaded = false;
    initialized = false;
    uniformMap = null;
    controlTable = null;
    bufferNames = new Map();
    uniformIdentities = { state: 0 };
    uniformLayouts = { state: 0 };
    frameNames = new Map();
    appliedFrame = null;
    prefetch?.destroy();
    gpu?.destroy();
    if (device) {
      device.destroy();
      device = null;
    }
    // Drop the big retained references: the executor's WASM memory (its .bss
    // arrays are the executor's entire state), the last payload, and the
    // canvas/context pair holding the OffscreenCanvas.
    gpu = null;
    wasm = null;
    memory = null;
    lastBytecode = null;
    context = null;
    canvas = null;
    canvasFormat = null;
    canvasAlpha = null;
    prefetch = null;
    // The lock's tail retains the last render closure (canvas, dims) on a
    // worker that the destroy ack deliberately lets outlive its device.
    renderLock = Promise.resolve();
    post({ type: MSG.DESTROYED });
  }

  // Return every reflected uniform field by name: its type by its WGSL name
  // and its buffer by its `(buffer :name …)`. The wire's tag and dispatcher
  // id, which the reply carried through 3.0.1, are nothing a host can hand
  // back to anything public (describeUniforms). (Uniform WRITES have no
  // message of their own: they ride DRAW's `uniforms`, and the `setUniform`
  // message that once sat here had no sender anywhere — audit finding 3.)
  function handleGetUniforms() {
    const uniforms = uniformMap ? describeUniforms(uniformMap, bufferNames) : {};
    // VGPU-05 Task 2b: additive canonical identities, keyed by
    // `<buffer>:<path>`. An old payload's view is absent, so the reply gains
    // no keys. Qualified keys cannot collide with a reflected field name
    // (WGSL paths have no colon). The identity STATE crosses the message
    // boundary beside `uniforms`: a flagged-but-malformed payload stays
    // `malformed`, never `absent`, so a host-side resolver cannot fall back
    // to last-parsed-wins for it.
    if (uniformMap) addUniformIdentities(uniforms, uniformIdentities);
    post({ type: MSG.UNIFORMS, uniforms, identity: { state: ["absent", "valid"][uniformIdentities.state] || "malformed" } });
  }

  // Report the payload's named buffers — what a host may write, by name, and
  // why not (`writable`, `frameWritten`). Empty before init and after destroy.
  function handleGetBuffers() {
    post({ type: MSG.BUFFERS, buffers: gpu?.getBuffers?.() ?? {} });
  }

  // Report the payload's named textures — what a host may write, by name, and
  // why not (`writable`, `frameWritten`), from the current descriptors. Empty
  // before init, after destroy, and while the device is lost: the dispatcher's
  // listing would be the dead device's stale resources (plan 04 D13).
  function handleGetTextures() {
    const textures = initialized && !deviceLost && gpu ? gpu.getTextures?.() ?? {} : {};
    post({ type: MSG.TEXTURES, textures });
  }

  // Report live GPU-resource counts + the executor's WASM memory size.
  //
  // The instrument for a long-running session: everything else the host can see
  // (heap size, frame rate) is downstream of GC timing, while these are what
  // the runtime believes it still owns. Two properties are worth asserting in a
  // soak, and both are stated here rather than inferred:
  //   • `gpu.live.*` flat across frames — the runtime creates nothing per frame.
  //   • `wasmBytes` constant — the shipped executor has NO allocator (its state
  //     is static .bss arrays, and nothing in src/ calls @wasmMemoryGrow), so a
  //     growing WASM memory is itself a bug signal, not normal churn.
  function handleGetStats() {
    post({
      type: MSG.STATS,
      gpu: gpu?.getStats?.() ?? null,
      wasmBytes: memory?.buffer?.byteLength ?? 0,
      frameCount,
      moduleLoaded,
      deviceLost,
    });
  }

  // WASM imports for the shared wasmUrl executor path (dev only).
  function getWasmImports() {
    return {
      env: {
        log: (ptr, len) => {
          const str = new TextDecoder().decode(new Uint8Array(memory.buffer, ptr, len));
          console.log("[Executor]", str);
        },
      },
    };
  }

  // Editor-only messages, active only under the prefetch capability. Returns
  // true when handled so the viewer (prefetch off) still throws on them.
  // (RESIZE is handled in the main dispatch switch for both profiles.)
  function dispatchEditorMessage(type, data) {
    switch (type) {
      case MSG.PREFETCH:
        prefetch.handlePrefetch(data);
        return true;
      case MSG.SET_PLAYING:
        // Kept for protocol compatibility; prefetch now runs during playback.
        prefetch.drain();
        return true;
      case MSG.THUMB_SPACING:
        prefetch.setSpacing(data);
        return true;
      default:
        return false;
    }
  }

  async function dispatchOne(message) {
    const { type, ...data } = message;
    try {
      switch (type) {
        case MSG.INIT:
          await handleInit(data);
          break;
        case MSG.DRAW:
          await handleDraw(data);
          break;
        case MSG.CAPTURE: {
          // Correlated by rid like the awaited restart. A fault answers the
          // caller and is not rethrown: the frame's own errors are reported
          // once through gpu-error, and the awaiting host rejects on this reply.
          const rid = data.rid;
          try {
            const captured = await handleCapture(data);
            post({ type: MSG.CAPTURE_DONE, rid, ok: true, ...captured }, [captured.pixels.buffer]);
          } catch (err) {
            post({ type: MSG.CAPTURE_DONE, rid, ok: false, message: err instanceof Error ? err.message : String(err) });
          }
          break;
        }
        case MSG.LOAD:
          await handleLoad(data);
          break;
        case MSG.RESTART: {
          // A correlated restart (host restartSettled) carries a rid and is
          // acked with its own restart-done; the legacy fire-and-forget verb
          // and the viewer's self-recovery dispatch carry none and are acked
          // by nothing.
          const rid = data.rid;
          try {
            const rebuilt = await recoverDevice(data.bytecode);
            if (rid !== undefined) {
              post(rebuilt === true
                ? { type: MSG.RESTART_DONE, rid, ok: true }
                : { type: MSG.RESTART_DONE, rid, ok: false, message: `restart skipped: ${rebuilt}` });
            }
          } catch (err) {
            // The correlated caller hears the fault as its own rejection
            // BEFORE the throw becomes the shared error post below, so
            // onError still fires exactly once for the same failure.
            if (rid !== undefined) {
              post({ type: MSG.RESTART_DONE, rid, ok: false, message: `GPU recovery failed: ${err instanceof Error ? err.message : String(err)}` });
            }
            throw new Error(`GPU recovery failed: ${err instanceof Error ? err.message : String(err)}`);
          }
          break;
        }
        case MSG.DESTROY:
          handleDestroy();
          break;
        case MSG.GET_UNIFORMS:
          handleGetUniforms();
          break;
        case MSG.GET_BUFFERS:
          handleGetBuffers();
          break;
        case MSG.GET_TEXTURES:
          handleGetTextures();
          break;
        case MSG.GET_STATS:
          handleGetStats();
          break;
        case MSG.RESIZE:
          // Awaited: a draw posted after the resize must render at the new
          // size, not race the repaint that presents it.
          await handleResize(data);
          break;
        default:
          // The pass-profile pair (dev only; EMBEDDED_ONLY prunes it from the viewer).
          if (!EMBEDDED_ONLY && type === "passProfile" && makePassProfile) {
            passProfile?.set(data.options);
            passProfile?.attach(!moduleLoaded || lastFrameTime === null);
            break;
          }
          if (!EMBEDDED_ONLY && type === "getPassProfile" && makePassProfile) {
            post({ type: "passProfileSummary", data: passProfile?.get()?.summary() ?? null });
            break;
          }
          if (prefetch && dispatchEditorMessage(type, data)) break;
          throw new Error(`Unknown message: ${type}`);
      }
    } catch (err) {
      /** @type {WorkerFailure} */
      const cause = err instanceof Error ? err : new Error(String(err));
      /** @type {import("./worker-errors.js").WorkerErrorMessage} */
      const failure = { type: MSG.ERROR, message: cause.message };
      // Preserve the typed halves across the worker boundary: `source` names
      // the phase (an INIT failure carries "init"), `code` the refusal the
      // underlying operation raised (e.g. a decoder's "malformed-image").
      if (cause.source !== undefined) failure.source = cause.source;
      if (cause.code !== undefined) failure.code = cause.code;
      post(failure);
    }
  }

  // One message at a time.
  //
  // Each Worker message is delivered as its own task, and both entries wire
  // `onmessage = (e) => dispatch(e.data)` — so two handler BODIES overlap
  // whenever the first is suspended when the second arrives. The window is
  // narrower than "any two messages" and worth naming precisely: a chain of
  // awaits that all settle as microtasks finishes before the next task is even
  // delivered, so overlap needs a genuinely async step. gpu.execute() has two
  // (create_image_bitmap 0x0B, init_wasm_module 0x30), which means any payload
  // carrying a `(texture … :data …)` suspends its load across tasks — where the
  // editor's compile-per-keystroke meets its own rAF draw loop.
  //
  // Overlap is not a scheduling nicety there. `load` runs
  // `gpu.destroy(); wireDispatcher()` underneath a suspended `await
  // gpu.execute()`, and the resumed execute keeps driving the dispatcher just
  // released — creating GPU objects into tables nothing will walk again. The
  // mirror case is quieter and worse: a second load arriving while the first
  // holds `moduleLoaded` false skips the reset branch entirely and inherits a
  // LIVE dispatcher's tables, so the payload it replaced is never released at
  // all. `withRenderLock` serializes only draw-vs-prefetch and cannot see any
  // of this.
  //
  // FIFO, and the chain never rejects — dispatchOne reports its own errors —
  // mirroring withRenderLock's shape.
  let chain = Promise.resolve();
  // Superseded rAF draws are dropped rather than rendered back-to-back once the
  // stall clears: a frame whose time has already been overtaken is work nobody
  // will see. A draw carrying `uniforms`, `buffers` or `textures` is NEVER
  // dropped — that state is host-supplied (anim.js draw(p, {uniforms,
  // buffers, textures})) and the next frame does not re-send it, so collapsing
  // it would silently lose a write. The same holds for a `pointer` array: the
  // host posts the live lanes and then drains the delta/scroll accumulators
  // (lanes 4, 5, 9, 10) in place, so a later draw carries zeros where the
  // dropped message held the only copy. A bare draw with no pointer is the only
  // reconstructible shape.
  let queuedDraws = 0;
  function dispatch(message) {
    const supersedable =
      message.type === MSG.DRAW &&
      !message.uniforms &&
      !message.buffers &&
      !message.textures &&
      !message.pointer;
    if (supersedable) queuedDraws++;
    const run = () => {
      if (supersedable && --queuedDraws > 0) return;
      return dispatchOne(message);
    };
    const done = chain.then(run, run);
    chain = done.then(
      () => {},
      () => {},
    );
    return done;
  }

  // Build the prefetch capability now that the spine it layers over exists.
  if (makePrefetch) {
    prefetch = makePrefetch({
      env,
      post,
      render,
      // Thumbnails must be side-effect-free: wasm.frame() advances the
      // executor's frame_counter, which IS the ping-pong pool phase, so an
      // odd number of thumbnail renders between live frames would invert
      // every pooled binding. renderEphemeral (shared with the resize
      // repaint) saves and restores the counter around the render.
      renderEphemeral,
      // The control-table half of the same side-effect-freeness: drain()
      // snapshots the live values before applying a thumbnail's uniforms and
      // restores them after (§6.2).
      snapshotControls,
      restoreControls,
      getCanvas: () => canvas,
      getGpu: () => gpu,
      loaded: () => moduleLoaded,
      debug: () => debugMode,
      withRenderLock,
    });
  }

  return { dispatch };
}
