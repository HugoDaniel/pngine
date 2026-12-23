// Pass-profile collector: per-submission, per-pass rows from the dispatcher
// (Clock production-fixture plan §4; VGPU-18's report contract).
//
// OPT-IN AND OFF BY DEFAULT. gpu.js holds one nullable reference — `profile` —
// and pays a falsy check per pass and per submission while it is null. Nothing
// here runs unless a host asked for it, and the viewer profile never carries
// this module: only the dev worker imports it (VGPU-18 keeps diagnostic
// profiling out of the default viewer).
//
// THE NO-GPU-FEEDBACK CONTRACT. Timestamps leave through `sink` and stop
// there. Nothing in this module writes a control, a uniform or a queue write,
// and no consumer may route a report into a quality decision: that is the
// host's own, separate decision (VGPU-18).
//
// WHAT A ROW SAYS, and what it never says.
//
//   sequence      The dispatcher's own 1-based count of command buffers
//                 executed — `getStats().gpu.executed` after its increment. A
//                 load's init stream is sequence 1; its first frame is 2.
//   generation    The dispatcher's creation ordinal in its thread. A reload or
//                 a device-loss recovery builds a new dispatcher, so a row
//                 names the stack that submitted it.
//   passIndex     With the frame program read: the pass's 0-based ordinal among
//                 the frame's DECLARED GPU-pass steps — stable across
//                 submissions, so a skipped step keeps its number. Without it
//                 (no frame program, or prediction and stream disagree): the
//                 pass's position among the submission's passes.
//   streamIndex   The pass's position among the submission's begin-pass
//                 commands; null for a skipped step, which opened none.
//   state         "selected" — the pass was encoded — or "skipped": a declared
//                 step that emitted no commands in this submission.
//   cpuEncodeMs   The pass's own encode span, begin-pass to end-pass, on the
//                 worker's performance.now() clock. Null for a skipped step.
//   cpuSubmitMs   The submission's `queue.submit` call (finish included), the
//                 same on every row of one sequence. Null when nothing was
//                 submitted, and for a skipped step.
//   gpu           One of five statuses, and ZERO IS NEVER THE PLACEHOLDER:
//                 "measured" (begin, end and durationMs are numbers — a real
//                 zero reads begin === end !== 0), "unsupported" (the device
//                 lacks timestamp-query, or the implementation wrote no
//                 timestamp for this pass), "expired" (the result could not be
//                 kept), "device-lost", "not-requested" (a skipped pass, an
//                 authored timestampWrites the collector must not overwrite, or
//                 the in-flight cap). Unmeasured fields are null, never 0.
//
// Identity is POSITIONAL because the 4.5 wire names no pass: frame-program.js
// reads which passes a frame declares and predicts what each will put on the
// stream (kind, colour attachments, draws, dispatches); the collector matches
// that to the begin-pass commands the executor actually emitted, and a
// disagreement is REPORTED (`steps.status: "mismatch"`) rather than resolved by
// guesswork.
//
// GPU timestamps resolve asynchronously in bounded batches: each batch is one
// GPUQuerySet and two small buffers, resolved into the submission it timed,
// completed through queue.onSubmittedWorkDone, and reused. The pool is capped,
// so retained query sets and in-flight batches are bounded; a pass the cap
// turns away is "not-requested", a batch that does not complete in time is
// "expired", and every device loss is "device-lost".
//
// A report is posted ONCE per submission, when every row in it is final:
// at once when no row waits on the GPU, otherwise when its batch completes. A
// late report still names the sequence it belongs to, and reports of
// different sequences may therefore arrive out of order.

import { bytecodeOf, describeShape, readFrameProgram, readFrameSteps } from "./frame-program.js";

/**
 * @typedef {"measured" | "unsupported" | "expired" | "device-lost" | "not-requested"} GpuStatus
 */

/**
 * @typedef {object} GpuTiming
 * @property {GpuStatus} status
 * @property {number | null} begin GPU timestamp in nanoseconds, or null.
 * @property {number | null} end GPU timestamp in nanoseconds, or null.
 * @property {number | null} durationMs (end - begin) / 1e6, or null.
 * @property {string | null} reason Why the status is not "measured"; null when it is.
 */

/**
 * What a pass recorded, read off the command stream and the pass descriptor.
 * @typedef {object} PassWork
 * @property {number} draws draw, drawIndexed, executeBundles and both indirect draws.
 * @property {number} indirect Draws or dispatches whose count the GPU supplies.
 * @property {number} dispatches
 * @property {number} colors Colour attachments (render passes).
 * @property {boolean} depth A depth-stencil attachment is present.
 * @property {boolean} resolve At least one colour attachment resolves.
 * @property {number} clears Attachments whose loadOp is clear.
 * @property {number} discards Attachments whose storeOp is discard.
 */

/**
 * One pass of one submission.
 * @typedef {object} PassProfileRow
 * @property {number} sequence
 * @property {number} generation
 * @property {number} passIndex
 * @property {number | null} streamIndex
 * @property {"render" | "compute"} kind
 * @property {"selected" | "skipped"} state
 * @property {boolean} once A `:init` step, reported on the frame that runs it.
 * @property {number | null} cpuEncodeMs
 * @property {number | null} cpuSubmitMs
 * @property {PassWork | null} work
 * @property {GpuTiming} gpu
 */

/**
 * The declared steps of the frame a submission rendered.
 * @typedef {object} PassProfileSteps
 * @property {"matched" | "mismatch" | "unavailable" | "not-a-frame"} status "matched": every begin-pass command equals the frame program's prediction in kind, colour attachments, draws and dispatches.
 * @property {string | null} reason
 * @property {number} declared How many passes the frame declares.
 */

/**
 * One submission.
 * @typedef {object} PassProfileReport
 * @property {1} schema
 * @property {"submission"} type
 * @property {number} sequence
 * @property {number} generation
 * @property {{ index: number, counter: number, time: number | null } | null} frame The `(frame …)` by define order, the executor's frame counter and the frame's time argument (control slot 0); null for a stream that is not a frame (a load's init stream).
 * @property {PassProfileSteps | null} steps Null in "summary" mode.
 * @property {{ encodeMs: number, submitMs: number | null, encodeStart: number, submitEnd: number | null, submits: number, commands: number }} cpu Submission totals on the worker's performance.now() clock; time awaiting an async command is not encode time.
 * @property {PassProfileRow[] | null} rows Null in "summary" mode.
 * @property {{ status: "estimated" | "unavailable", ms: number | null, samples: number, method: string } | null} queueDelay An estimate, only when this submission timed its first pass.
 * @property {number | null} delayMs How long after the submit this report was posted; 0 for an immediate one.
 */

/**
 * @typedef {object} PassProfileOptions
 * @property {"summary" | "cpu" | "gpu"} [mode] "summary": submission totals only, no rows — the
 *   collection-disabled baseline, a few clock reads per submission. "cpu": rows without GPU
 *   timestamps. "gpu" (the default): rows, and begin/end timestamps where the device can write them.
 * @property {number} [maxInFlight] The cap on retained query sets and in-flight batches. Default 4.
 * @property {number} [passesPerBatch] Begin/end pairs one query set holds. Default 16.
 * @property {number} [expiryMs] A submitted batch not complete after this is "expired". Default 1000.
 * @property {number} [queueDelayWindow] Samples the queue-delay minimum is taken over. Default 64.
 * @property {() => number} [now] The clock. Defaults to performance.now().
 * @property {boolean} [firstFrame] True (the default) when no frame has rendered yet on this
 *   dispatcher, so its next frame is the one that runs the `:init` steps.
 */

/**
 * @typedef {object} PassProfileSummary
 * @property {"summary" | "cpu" | "gpu"} mode
 * @property {boolean} timestamps Whether begin/end queries are being collected.
 * @property {string | null} timestampReason Why not, when they are not.
 * @property {number} generation
 * @property {number} retained Query sets and buffer pairs held right now.
 * @property {number} inFlight Batches submitted and not yet complete.
 * @property {number} maxInFlight
 * @property {number} passesPerBatch
 * @property {number} expiryMs
 * @property {{ submissions: number, rows: number, measured: number, expired: number, deviceLost: number, sinkErrors: number }} counts Submissions and rows reported; measured, expired and deviceLost count ROWS by their gpu.status; sinkErrors, calls to sink that threw.
 * @property {boolean} deviceLost
 * @property {boolean} disposed
 * @property {number} clockOrigin performance.timeOrigin() of the clock the rows use.
 */

/**
 * One timestamp batch: a query set, its resolve and read-back buffers.
 * @typedef {object} Batch
 * @property {GPUQuerySet} querySet
 * @property {GPUBuffer} resolve
 * @property {GPUBuffer} read
 * @property {number} used Timestamps written this cycle.
 * @property {ProfilePass[]} passes The passes holding indices this cycle.
 * @property {"idle" | "open" | "ready" | "in-flight"} state "open": encoded, not yet resolved; "ready": resolved into an unsubmitted encoder.
 * @property {number} submittedAt
 */

/**
 * @typedef {object} ProfilePass
 * @property {Submission | null} owner Null only for a pass encoded outside any submission, which is recorded nowhere.
 * @property {"render" | "compute"} kind
 * @property {number} streamIndex
 * @property {number} startedAt
 * @property {number} endedAt
 * @property {PassWork} work
 * @property {GpuTiming} gpu
 * @property {Batch | null} batch
 * @property {number} index
 * @property {boolean} pending True while a GPU result is awaited.
 */

/**
 * @typedef {object} FrameInfo
 * @property {number} index
 * @property {number} counter
 * @property {number | null} time The frame's time argument (control slot 0).
 * @property {PassProfileSteps["status"]} status
 * @property {string | null} reason
 * @property {number} declared
 * @property {import("./frame-program.js").FrameStep[]} declaredSteps
 * @property {import("./frame-program.js").FrameStep[]} running
 */

/**
 * @typedef {object} Submission
 * @property {number} sequence
 * @property {number} generation
 * @property {number} startedAt
 * @property {number} encodeMs
 * @property {number} suspendedMs
 * @property {number} submitMs
 * @property {number} submits
 * @property {number} submittedAt
 * @property {number} commands
 * @property {ProfilePass[]} passes
 * @property {FrameInfo | null} frame
 * @property {boolean} final
 * @property {number} waiting
 * @property {{ pass: ProfilePass | null, step: import("./frame-program.js").FrameStep }[]} plan One entry per row, in row order; a null pass is a skipped step. A step the frame program could not name is a positional stand-in.
 * @property {PassProfileSteps | null} steps
 */

/** How the queue delay is estimated, repeated in every report that carries one. */
const QUEUE_DELAY_METHOD =
  "(first measured pass begin, GPU ns / 1e6 - submit time, CPU ms) minus the minimum of that " +
  "difference over the last N timed submissions, both clocks assumed to advance at one rate: the " +
  "extra wait beyond the window's fastest submission, not an absolute queue time (the clock " +
  "offset itself is not observable without a calibration the runtime does not perform)";

const USAGE = typeof GPUBufferUsage === "undefined"
  ? { MAP_READ: 0x0001, COPY_SRC: 0x0004, COPY_DST: 0x0008, QUERY_RESOLVE: 0x0200 }
  : GPUBufferUsage;
const MAP_READ = typeof GPUMapMode === "undefined" ? 0x0001 : GPUMapMode.READ;

/**
 * A GpuTiming that is not a measurement.
 * @param {GpuStatus} status
 * @param {string} reason
 * @returns {GpuTiming}
 */
function unmeasured(status, reason) {
  return { status, begin: null, end: null, durationMs: null, reason };
}

/** A rejection's message, whatever shape it arrives in. */
function why(e) {
  return /** @type {{ message?: string } | undefined} */ (e)?.message || String(e);
}

/**
 * @returns {PassWork}
 */
function noWork() {
  return { draws: 0, indirect: 0, dispatches: 0, colors: 0, depth: false, resolve: false, clears: 0, discards: 0 };
}

/**
 * Count one command into an open pass's work record (command-buffer opcodes,
 * as gpu-resource-pass-commands.js dispatches them).
 * @param {PassWork} work
 * @param {number} cmd
 */
function tally(work, cmd) {
  if (cmd === 0x15 || cmd === 0x16 || cmd === 0x1a) work.draws++;
  else if (cmd === 0x1c || cmd === 0x1d) { work.draws++; work.indirect++; }
  else if (cmd === 0x18) work.dispatches++;
  else if (cmd === 0x1e) { work.dispatches++; work.indirect++; }
}

/**
 * Describe a render-pass descriptor's attachments.
 * @param {GPURenderPassDescriptor} pd
 * @returns {PassWork}
 */
function workOf(pd) {
  const work = noWork();
  for (const a of pd.colorAttachments ?? []) {
    if (!a) continue;
    work.colors++;
    if (a.resolveTarget) work.resolve = true;
    if (a.loadOp === "clear") work.clears++;
    if (a.storeOp === "discard") work.discards++;
  }
  const d = pd.depthStencilAttachment;
  if (d) {
    work.depth = true;
    if (d.depthLoadOp === "clear") work.clears++;
    if (d.depthStoreOp === "discard") work.discards++;
  }
  return work;
}

/**
 * The collector's hooks, as gpu.js calls them.
 * @typedef {object} PassProfile
 * @property {(sequence: number, generation: number) => void} begin execute() entry.
 * @property {() => void} end execute() exit.
 * @property {(payload: Uint8Array, frameIndex: number, frameCounter: number, controls: ArrayLike<number>) => void} frame The frame execute() is about to run; `controls[0]` is its time.
 * @property {(pd: GPURenderPassDescriptor) => void} renderPass Last act of applyPendingPassState.
 * @property {() => { timestampWrites: GPUComputePassTimestampWrites } | undefined} computePass The descriptor beginComputePass takes.
 * @property {() => void} passEnd
 * @property {(cmd: number) => void} command
 * @property {() => void} suspend Before an async command is awaited.
 * @property {() => void} resume After it.
 * @property {(enc: GPUCommandEncoder) => void} beforeFinish submit, before the encoder finishes.
 * @property {() => void} submitted submit, after queue.submit returned.
 * @property {(why: string) => void} dispose
 * @property {() => PassProfileSummary} summary
 */

/**
 * Build one collector for one dispatcher.
 *
 * @param {GPUDevice} device
 * @param {PassProfileOptions} [options]
 * @param {(report: PassProfileReport) => void} [sink] receives one report per submission
 * @returns {PassProfile}
 */
export function createPassProfile(device, options = {}, sink = () => {}) {
  const mode = options.mode ?? "gpu";
  const rowsOn = mode !== "summary";
  const hasFeature = typeof device?.features?.has === "function" && device.features.has("timestamp-query");
  const timestamps = mode === "gpu" && hasFeature;
  const timestampReason = hasFeature
    ? (timestamps ? null : `mode "${mode}" does not collect timestamps`)
    : 'the device does not have the "timestamp-query" feature';
  const maxInFlight = Math.min(64, Math.max(1, options.maxInFlight ?? 4));
  const passesPerBatch = Math.min(256, Math.max(1, options.passesPerBatch ?? 16));
  const expiryMs = Math.max(1, options.expiryMs ?? 1000);
  const windowSize = Math.max(1, options.queueDelayWindow ?? 64);
  const now = options.now ?? (() => performance.now());
  let firstFrame = options.firstFrame ?? true;

  /** @type {Batch[]} */
  const batches = [];
  /** @type {number[]} */
  const offsets = [];
  const counts = { submissions: 0, rows: 0, measured: 0, expired: 0, deviceLost: 0, sinkErrors: 0 };
  /** @type {Submission | null} */
  let sub = null;
  /** @type {ProfilePass | null} */
  let open = null;
  /** @type {FrameInfo | null} */
  let pendingFrame = null;
  /** @type {Uint8Array | null} */
  let programPayload = null;
  /** @type {Uint8Array} */
  let programCode = new Uint8Array(0);
  /** @type {import("./frame-program.js").FrameProgramOk | null} */
  let program = null;
  let programReason = "";
  let generation = 0;
  let suspendStart = 0;
  let submitStart = 0;
  let lost = false;
  let disposed = false;

  function emit(report) {
    try {
      sink(report);
    } catch {
      counts.sinkErrors++;
    }
  }

  // A device loss ends every measurement in flight; the rows still go out, as
  // "device-lost", so nothing waits on a dead device. The worker destroys its
  // dispatcher before its device, so a "destroyed" loss meets a disposed
  // collector and changes nothing.
  if (device?.lost && typeof device.lost.then === "function") {
    device.lost.then((info) => {
      if (disposed) return;
      lost = info?.reason !== "destroyed";
      const status = lost ? "device-lost" : "expired";
      const reason = lost
        ? `the device was lost: ${info?.message || info?.reason || "no reason given"}`
        : "the device was destroyed before the result arrived";
      for (const b of [...batches]) failBatch(b, status, reason);
    }).catch(() => {});
  }

  /**
   * A batch with room, from the pool or new — or null at the cap. Never after
   * a loss: nothing new is created on a dead device.
   * @returns {Batch | null}
   */
  function acquireBatch() {
    if (lost) return null;
    // "open" is the batch this submission is filling: it takes more passes
    // until it is full. "ready" and "in-flight" belong to a submitted encoder.
    let b = batches.find((x) => (x.state === "idle" || x.state === "open") && x.used + 2 <= passesPerBatch * 2);
    if (!b && batches.length < maxInFlight) {
      const bytes = passesPerBatch * 16;
      b = {
        querySet: device.createQuerySet({ type: "timestamp", count: passesPerBatch * 2 }),
        resolve: device.createBuffer({ size: bytes, usage: USAGE.QUERY_RESOLVE | USAGE.COPY_SRC }),
        read: device.createBuffer({ size: bytes, usage: USAGE.MAP_READ | USAGE.COPY_DST }),
        used: 0, passes: [], state: "idle", submittedAt: 0,
      };
      batches.push(b);
    }
    if (!b) return null;
    if (b.used === 0) b.passes = [];
    b.state = "open";
    return b;
  }

  /**
   * Reserve a begin/end pair for `pass`.
   * @param {ProfilePass} pass
   * @returns {{ querySet: GPUQuerySet, beginningOfPassWriteIndex: number, endOfPassWriteIndex: number } | null}
   */
  function instrument(pass) {
    if (!pass.owner) return null;
    if (!timestamps) {
      pass.gpu = unmeasured("unsupported", timestampReason ?? "");
      return null;
    }
    if (lost) {
      counts.deviceLost++;
      pass.gpu = unmeasured("device-lost", "the device was lost");
      return null;
    }
    const b = acquireBatch();
    if (!b) {
      pass.gpu = unmeasured("not-requested", `the in-flight cap (${maxInFlight} batches) is reached`);
      return null;
    }
    pass.batch = b;
    pass.index = b.used;
    pass.pending = true;
    /** @type {Submission} */ (pass.owner).waiting++;
    b.used += 2;
    b.passes.push(pass);
    return { querySet: b.querySet, beginningOfPassWriteIndex: pass.index, endOfPassWriteIndex: pass.index + 1 };
  }

  /**
   * @param {"render" | "compute"} kind
   * @param {PassWork} work
   * @returns {ProfilePass}
   */
  function openPass(kind, work) {
    if (open) open.endedAt = now();
    const t = now();
    // The hooks run inside execute(), where a submission is always open; the
    // orphan branch only keeps a stray call from throwing.
    const owner = sub;
    open = { owner, kind, streamIndex: owner ? owner.passes.length : 0, startedAt: t, endedAt: 0, work, gpu: unmeasured("not-requested", "the pass was not timed"), batch: null, index: 0, pending: false };
    if (owner) owner.passes.push(open);
    return open;
  }

  // ── the hooks gpu.js calls ────────────────────────────────────────────────

  function begin(sequence, gen) {
    generation = gen;
    expire();
    sub = {
      sequence, generation: gen, startedAt: now(), encodeMs: 0, suspendedMs: 0, submitMs: 0, submits: 0,
      submittedAt: 0, commands: 0, passes: [], frame: pendingFrame, final: false, waiting: 0, plan: [], steps: null,
    };
    pendingFrame = null;
    counts.submissions++;
  }

  function frame(payload, frameIndex, frameCounter, controls) {
    if (!rowsOn || !payload) return;
    if (payload !== programPayload) {
      programPayload = payload;
      programCode = bytecodeOf(payload);
      // A payload with no bytecode region predicts nothing; saying "matched"
      // over that would be a guess, so it is reported as unreadable.
      const read = /** @type {import("./frame-program.js").FrameProgram} */ (
        programCode.length ? readFrameProgram(programCode) : { ok: false, reason: "the payload carries no bytecode", at: -1 });
      program = read.ok ? read : null;
      programReason = read.ok ? "" : read.reason;
    }
    // Slot 0 is the frame's time argument: the executor stores it before the
    // body runs, and nothing rewrites it. It is what a host joins a report to
    // its own timeline with (score ticks are piece time).
    const base = { index: frameIndex, counter: frameCounter, time: Number.isFinite(controls[0]) ? controls[0] : null };
    if (!program) {
      pendingFrame = { ...base, status: "unavailable", reason: `frame program unreadable: ${programReason}`, declared: 0, declaredSteps: [], running: [] };
      return;
    }
    const steps = readFrameSteps(programCode, program, frameIndex, controls, firstFrame);
    firstFrame = false;
    pendingFrame = steps.ok
      ? { ...base, status: "matched", reason: null, declared: steps.declared.length, declaredSteps: steps.declared, running: steps.declaredRunning }
      : { ...base, status: "unavailable", reason: `frame steps unreadable: ${steps.reason}`, declared: 0, declaredSteps: [], running: [] };
  }

  function renderPass(pd) {
    const pass = openPass("render", workOf(pd));
    // An authored (set_pass_timestamp_writes …) is never overwritten: the
    // payload owns its query indices (VGPU-18).
    if (pd.timestampWrites) {
      pass.gpu = unmeasured("not-requested", "the payload authors this pass's timestampWrites, which the collector never overwrites");
      return;
    }
    const writes = instrument(pass);
    if (writes) pd.timestampWrites = writes;
  }

  function computePass() {
    const writes = instrument(openPass("compute", noWork()));
    return writes ? { timestampWrites: writes } : undefined;
  }

  function passEnd() {
    if (!open) return;
    open.endedAt = now();
    open = null;
  }

  function command(cmd) {
    if (!sub) return;
    sub.commands++;
    if (open) tally(open.work, cmd);
  }

  function suspend() {
    suspendStart = now();
  }

  function resume() {
    if (sub) sub.suspendedMs += now() - suspendStart;
  }

  function beforeFinish(enc) {
    const s = sub;
    const t = now();
    if (s) {
      s.encodeMs = t - s.startedAt - s.suspendedMs;
      s.passes.forEach((p) => { if (p.endedAt === 0) p.endedAt = t; });
    }
    submitStart = t;
    // Every open batch was encoded into the encoder being finished: resolve
    // the whole set, then copy it where the worker can map it.
    for (const b of batches) {
      if (b.state !== "open") continue;
      enc.resolveQuerySet(b.querySet, 0, b.used, b.resolve, 0);
      enc.copyBufferToBuffer(b.resolve, 0, b.read, 0, b.used * 8);
      b.state = "ready";
    }
  }

  function submitted() {
    const s = sub;
    const t = now();
    if (s) {
      s.submitMs += t - submitStart;
      s.submits++;
      s.submittedAt = t;
    }
    const ready = batches.filter((b) => b.state === "ready");
    if (ready.length === 0) return;
    for (const b of ready) { b.state = "in-flight"; b.submittedAt = t; }
    const done = device.queue.onSubmittedWorkDone?.() ?? Promise.resolve();
    Promise.resolve(done).then(() => { for (const b of ready) settle(b); }, (e) => {
      for (const b of ready) failBatch(b, lost ? "device-lost" : "expired", `the GPU never reported the submission done: ${why(e)}`);
    });
  }

  function end() {
    const s = sub;
    sub = null;
    if (!s || s.final) return;
    const t = now();
    if (open) { open.endedAt = t; open = null; }
    s.passes.forEach((p) => { if (p.endedAt === 0) p.endedAt = t; });
    if (s.submits === 0) s.encodeMs = t - s.startedAt - s.suspendedMs;
    s.final = true;
    if (rowsOn) plan(s);
    maybePost(s, t);
  }

  // ── resolution ────────────────────────────────────────────────────────────

  function resolvePass(pass, begin, end) {
    if (begin === 0 && end === 0) {
      // A timestamp the implementation did not write reads 0 (a query set is
      // zero-initialized). That is not a measurement of zero.
      pass.gpu = unmeasured("unsupported", pass.work.draws + pass.work.dispatches === 0
        ? "no timestamp was written for a pass that records no draw or dispatch (the pair resolved to 0/0)"
        : "the implementation wrote no timestamp for this pass (the pair resolved to 0/0)");
    } else if (end < begin) {
      pass.gpu = unmeasured("unsupported", `the end timestamp (${end}) precedes the begin (${begin})`);
    } else {
      counts.measured++;
      pass.gpu = { status: "measured", begin, end, durationMs: (end - begin) / 1e6, reason: null };
    }
  }

  function settle(b) {
    if (disposed || b.state !== "in-flight") return;
    const size = b.used * 8;
    b.read.mapAsync(MAP_READ, 0, size).then(() => {
      if (b.state !== "in-flight") return;
      /** @type {number[]} */
      let values = [];
      try {
        values = Array.from(new BigUint64Array(b.read.getMappedRange(0, size)), Number);
        b.read.unmap();
      } catch (e) {
        failBatch(b, lost ? "device-lost" : "expired", `the timestamp buffer could not be read: ${why(e)}`);
        return;
      }
      const passes = b.passes;
      b.state = "idle";
      b.used = 0;
      b.passes = [];
      const owners = new Set();
      for (const p of passes) {
        resolvePass(p, values[p.index], values[p.index + 1]);
        p.pending = false;
        if (p.owner) { p.owner.waiting--; owners.add(p.owner); }
      }
      for (const s of owners) maybePost(s, now());
    }, (e) => failBatch(b, lost ? "device-lost" : "expired", `the timestamp buffer could not be mapped: ${why(e)}`));
  }

  /**
   * End a batch without its values: every pass awaiting it gets `status`.
   * An "open" or "ready" batch may still be referenced by an unsubmitted
   * encoder, where a destroyed object would invalidate the next real submit;
   * those are dropped for the collector, never destroyed.
   * @param {Batch} b
   * @param {"expired" | "device-lost"} status
   * @param {string} reason
   */
  function failBatch(b, status, reason) {
    const passes = b.passes;
    const submitted = b.state === "in-flight";
    b.passes = [];
    b.used = 0;
    const i = batches.indexOf(b);
    if (i >= 0) batches.splice(i, 1);
    if (submitted || b.state === "idle") destroyBatch(b);
    b.state = "idle";
    const owners = new Set();
    for (const p of passes) {
      counts[status === "expired" ? "expired" : "deviceLost"]++;
      p.gpu = unmeasured(status, reason);
      p.pending = false;
      p.batch = null;
      if (p.owner) { p.owner.waiting--; owners.add(p.owner); }
    }
    for (const s of owners) maybePost(s, now());
  }

  function destroyBatch(b) {
    b.querySet?.destroy?.();
    b.resolve?.destroy?.();
    b.read?.destroy?.();
  }

  /** A submitted batch that did not complete in time is expired. */
  function expire() {
    const t = now();
    for (const b of [...batches]) {
      if (b.state === "in-flight" && t - b.submittedAt > expiryMs) {
        failBatch(b, "expired", `no completion within ${expiryMs} ms of the submit`);
      }
    }
  }

  // ── reports ───────────────────────────────────────────────────────────────

  /**
   * Decide the rows: which pass is which declared step, and what was skipped.
   * @param {Submission} s
   */
  function plan(s) {
    // A positional stand-in for a pass the frame program could not name: its
    // shape is what the stream showed.
    const positional = (/** @type {ProfilePass} */ p) =>
      ({ passId: -1, kind: p.kind, once: false, index: p.streamIndex, sub: 0, shape: p.work });
    const f = s.frame;
    const info = f && f.status === "matched" ? f : null;
    if (!info) {
      s.steps = { status: f ? f.status : "not-a-frame", reason: f ? f.reason : null, declared: f ? f.declared : 0 };
      s.plan = s.passes.map((p) => ({ pass: p, step: positional(p) }));
      return;
    }
    // The prediction is one entry per begin-pass command the executor should
    // emit. A stream agrees when every command matches its prediction in kind,
    // colour attachments, draws (indirect ones counted apart) and dispatches —
    // the stream names no pass, so this shape is all it has to be recognised by.
    const exp = info.running;
    const agree = exp.length === s.passes.length && exp.every((e, i) => sameShape(e, s.passes[i].work));
    if (!agree) {
      const predicted = exp.map((e) => describeShape(e.shape, e.kind)).join("; ") || "none";
      const opened = s.passes.map((p) => describeShape(p.work, p.kind)).join("; ") || "none";
      s.steps = {
        status: "mismatch",
        reason: `the frame program predicts ${exp.length} pass(es) [${predicted}]; the submission opened ${s.passes.length} [${opened}]`,
        declared: info.declared,
      };
      s.plan = s.passes.map((p) => ({ pass: p, step: positional(p) }));
      return;
    }
    s.steps = { status: "matched", reason: null, declared: info.declared };
    s.plan = info.declaredSteps.map((d) => {
      const i = exp.indexOf(d);
      return { pass: i < 0 ? null : s.passes[i], step: d };
    });
  }

  /**
   * Does an opened pass look like the pass the frame program predicted for it?
   * @param {import("./frame-program.js").FrameStep} step
   * @param {PassWork} work
   * @returns {boolean}
   */
  function sameShape(step, work) {
    const e = step.shape;
    return e.colors === work.colors && e.draws === work.draws && e.indirect === work.indirect && e.dispatches === work.dispatches;
  }

  /**
   * Post the report once every row is final.
   * @param {Submission} s
   * @param {number} t
   */
  function maybePost(s, t) {
    if (!s.final || s.waiting > 0 || s.steps === null && rowsOn) return;
    /** @type {PassProfileRow[] | null} */
    let rows = null;
    if (rowsOn) {
      rows = s.plan.map(({ pass, step }) => {
        counts.rows++;
        const skipped = pass === null;
        return {
          sequence: s.sequence,
          generation: s.generation,
          passIndex: step.index,
          streamIndex: skipped ? null : /** @type {ProfilePass} */ (pass).streamIndex,
          kind: step.kind,
          state: skipped ? "skipped" : "selected",
          once: step.once,
          cpuEncodeMs: skipped ? null : Math.max(0, /** @type {ProfilePass} */ (pass).endedAt - /** @type {ProfilePass} */ (pass).startedAt),
          cpuSubmitMs: skipped || s.submits === 0 ? null : s.submitMs,
          work: skipped ? null : /** @type {ProfilePass} */ (pass).work,
          gpu: skipped ? unmeasured("not-requested", "skipped: a declared step that emitted no commands in this submission") : /** @type {ProfilePass} */ (pass).gpu,
        };
      });
    }
    let queueDelay = null;
    if (rows && s.submits > 0) {
      const first = rows.find((r) => r.state === "selected" && r.gpu.status === "measured");
      if (first && first.gpu.begin !== null) {
        const offset = first.gpu.begin / 1e6 - s.submittedAt;
        offsets.push(offset);
        if (offsets.length > windowSize) offsets.shift();
        queueDelay = { status: "estimated", ms: Math.max(0, offset - Math.min(...offsets)), samples: offsets.length, method: QUEUE_DELAY_METHOD };
      }
    }
    emit({
      schema: 1, type: "submission", sequence: s.sequence, generation: s.generation,
      frame: s.frame ? { index: s.frame.index, counter: s.frame.counter, time: s.frame.time } : null,
      steps: rowsOn ? s.steps : null,
      rows,
      cpu: {
        encodeMs: Math.max(0, s.encodeMs), submitMs: s.submits > 0 ? s.submitMs : null,
        encodeStart: s.startedAt, submitEnd: s.submits > 0 ? s.submittedAt : null, submits: s.submits, commands: s.commands,
      },
      queueDelay,
      delayMs: s.submits > 0 ? Math.max(0, t - s.submittedAt) : null,
    });
    s.final = false; // posted: never twice
  }

  function dispose(why) {
    if (disposed) return;
    end();
    const status = lost ? "device-lost" : "expired";
    for (const b of [...batches]) failBatch(b, status, `collection stopped (${why}) before the result arrived`);
    disposed = true;
  }

  /** @returns {PassProfileSummary} */
  function summary() {
    return {
      mode, timestamps, timestampReason, generation,
      retained: batches.length,
      inFlight: batches.filter((b) => b.state === "in-flight" || b.state === "ready").length,
      maxInFlight, passesPerBatch, expiryMs,
      counts: { ...counts },
      deviceLost: lost, disposed,
      clockOrigin: typeof performance !== "undefined" ? performance.timeOrigin : 0,
    };
  }

  return { begin, end, frame, renderPass, computePass, passEnd, command, suspend, resume, beforeFinish, submitted, dispose, summary };
}
