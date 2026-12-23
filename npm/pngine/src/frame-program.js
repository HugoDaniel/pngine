// Host-only reader of a payload's frame program.
//
// A 4.5 command stream names no pass: `prepare`, `drawHats` and `picture` reach
// gpu.js as the first, second and third begin-pass of a submission. Which steps
// a frame DECLARES, and which of them a guard lets run, lives in the bytecode —
// `define_pass` bodies, `exec_pass` calls and `exec_if` guards — where only the
// executor reads it. This module reads the same bytes, so a profiler can report
// `skipped` for a declared step that emitted nothing instead of omitting it.
//
// WHAT IT IS NOT: a second executor. No GPU opcode is decoded here; each is
// stepped over by its wire width so the frame-control ones can be found. The
// widths mirror src/bytecode/wire_schema.zig — the one table the emitter, the
// scanner and both dispatchers already share — and tests/npm/pass-profile.test.js
// pins this copy against the real executor over the example corpus: a wrong
// width desyncs the walk, and the walk must land exactly on the region's end.
//
// Pass identity is POSITIONAL. The wire carries a pass id and no name, so a
// step is known as its 0-based ordinal among the frame's declared GPU-pass
// steps (`prepare` 0, `drawHats` 1, `picture` 2 for Clock's
// `:perform [prepare drawHats picture]`). The runtime never invents a name.
//
// FAIL CLOSED: an opcode outside the table, a truncated record or a guard that
// names an undeclared control returns `{ ok: false, reason }`. The caller then
// reports positional rows and says the declared set was unavailable; it never
// guesses which step was skipped.

/**
 * A pass's shape on the stream, as the dispatcher will record it: what the
 * begin-pass command declares plus the work its body holds.
 * @typedef {object} PassShape
 * @property {number} colors Colour attachments the begin-pass declares.
 * @property {number} draws draw, draw_indexed, execute_bundles and both indirect draws.
 * @property {number} indirect Draws or dispatches whose count the GPU supplies.
 * @property {number} dispatches
 */

/**
 * One declared pass of a frame body: one begin-pass command the frame would
 * emit were nothing guarded. A step whose `(pass …)` body opens two GPU passes
 * is two entries, in body order, each its own ordinal.
 * @typedef {object} FrameStep
 * @property {number} passId The id `exec_pass` names; not a name — the wire has none.
 * @property {"render" | "compute"} kind The begin-pass opcode's kind.
 * @property {boolean} once An `exec_pass_once` step (a `:init` step): it runs on one frame per load.
 * @property {number} index 0-based ordinal among this frame's declared passes, in body order.
 * @property {number} sub Position of this begin-pass command inside the pass body (0 unless the body opens several).
 * @property {PassShape} shape What the stream will show when this pass runs.
 */

/**
 * @typedef {object} FrameProgramOk
 * @property {true} ok
 * @property {{ index: number, start: number, end: number }[]} frames One per `define_frame`, in define order; `start`/`end` delimit the body.
 * @property {{ id: number, kinds: ("render" | "compute")[], shapes: PassShape[], start: number, end: number }[]} passes One per `define_pass`; `kinds` and `shapes` list each begin-pass opcode the body holds, both empty for a queue-only body.
 * @property {number} controls How many controls the document declares.
 */

/**
 * @typedef {object} FrameProgramFailed
 * @property {false} ok
 * @property {string} reason
 * @property {number} at Byte offset the walk stopped at, or -1.
 */

/**
 * @typedef {FrameProgramOk | FrameProgramFailed} FrameProgram
 */

/**
 * @typedef {object} FrameStepsOk
 * @property {true} ok
 * @property {FrameStep[]} declared Every declared pass, both arms of every guard included.
 * @property {FrameStep[]} declaredRunning The declared passes that execute for these control values, in body order — the very objects in `declared`, so a running pass is found by identity.
 */

/**
 * @typedef {FrameProgramFailed} FrameStepsFailed
 */

/**
 * @typedef {FrameStepsOk | FrameStepsFailed} FrameSteps
 */

const END_FRAME = 0x31;
const EXEC_PASS = 0x32;
const DEFINE_PASS = 0x33;
const END_PASS_DEF = 0x34;
const EXEC_PASS_ONCE = 0x35;
const DEFINE_CONTROL = 0x36;
const EXEC_IF = 0x38;
const EXEC_SKIP = 0x39;
const BEGIN_COMPUTE = 0x11;

/**
 * Operand widths per opcode, mirroring wire_schema.zig's `layoutOf`: one letter
 * per field — `v` varint, `b` byte, `u` u32 LE, `w` a wasm-call argument.
 * Opcodes missing here are count-prefixed (REP) or unknown.
 * @type {Record<number, string>}
 */
const FIXED = {
  // Resource creation (0x00-0x0E).
  0x00: "", 0x01: "vvbb", 0x02: "vv", 0x03: "vv", 0x04: "vv", 0x06: "vv", 0x07: "vv",
  0x08: "vv", 0x09: "vv", 0x0a: "vvv", 0x0b: "vv", 0x0c: "vvv", 0x0d: "vv", 0x0e: "vv",
  // Pass operations (0x10-0x1F, 0x40-0x43, 0x4A-0x52).
  0x10: "vbbvuuuuv", 0x11: "", 0x12: "v", 0x13: "bv", 0x14: "bv", 0x15: "vb", 0x16: "vvvv",
  0x17: "vvvvv", 0x18: "vvv", 0x19: "", 0x1c: "vv", 0x1d: "vv", 0x1e: "vv", 0x1f: "vvvvuu",
  0x40: "bvb", 0x41: "bvbb", 0x42: "bvbb", 0x43: "vbbbbvuuuu", 0x4a: "vvv", 0x4b: "v",
  0x4c: "", 0x4d: "v", 0x4e: "v", 0x4f: "vvvv", 0x50: "bbbb", 0x51: "uuuu", 0x52: "uu",
  // Queue operations (0x20-0x2F).
  0x20: "vvv", 0x21: "vv", 0x22: "vvvvv", 0x23: "vv", 0x24: "", 0x25: "vvbvvv", 0x26: "vv",
  0x28: "vvvv", 0x29: "vvvvv", 0x2a: "vvv", 0x2b: "vvv", 0x2c: "vvv",
  0x2d: "vvvvvvvvvbvvvb", 0x2e: "vvvvvvvvvbvvvb", 0x2f: "vvvvvvvvvbvvvb",
  // Frame control (0x30-0x39) and plan 06's texture copy (0x80).
  0x30: "vv", 0x31: "", 0x32: "v", 0x33: "vbv", 0x34: "", 0x35: "v", 0x36: "u", 0x37: "vvv",
  0x38: "vbubb", 0x39: "bb", 0x80: "vvvvvbvvvvvbvvvb",
};

/**
 * The count-prefixed layouts: `[head, count encoding, per-element fields, tail]`,
 * a `b` count being one byte and a `v` count a varint — wire_schema.zig's five:
 * create_shader_concat, execute_bundles, begin_render_pass_mrt, call_wasm_func
 * and begin_render_pass_views.
 * @type {Record<number, [string, "b" | "v", string, string]>}
 */
const REP = {
  0x05: ["v", "b", "v", ""],
  0x1a: ["", "v", "v", ""],
  0x1b: ["", "b", "vbbuuuu", "v"],
  0x27: ["vvv", "b", "w", ""],
  0x81: ["", "b", "vbbuuuuv", "v"],
};

/** A bound on steps and repeated elements, standing in for the executor's own iteration caps. */
const MAX_STEPS = 4096;

const F32 = new Float32Array(1);
const U32 = new Uint32Array(F32.buffer);

/**
 * A payload's opcode stream: from the header's bytecode offset (after the
 * embedded executor, when there is one) up to the string table. The same
 * bounds `parsePayload` hands the executor; no copy.
 * @param {Uint8Array} payload a whole PNGB payload
 * @returns {Uint8Array} empty when the header's offsets do not delimit one
 */
export function bytecodeOf(payload) {
  if (payload.length < 40) return payload.subarray(0, 0);
  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  const embedded = (view.getUint16(6, true) & 0x01) !== 0 && view.getUint32(16, true) > 0;
  const start = embedded ? view.getUint32(12, true) + view.getUint32(16, true) : 40;
  const end = Math.min(view.getUint32(20, true), payload.length);
  return start <= end && start >= 40 ? payload.subarray(start, end) : payload.subarray(0, 0);
}

/**
 * Width in bytes of the varint at `pc` (1, 2 or 4, self-describing).
 * @param {Uint8Array} code
 * @param {number} pc
 * @returns {number}
 */
function varintWidth(code, pc) {
  const first = code[pc];
  return (first & 0x80) === 0 ? 1 : (first & 0xc0) === 0x80 ? 2 : 4;
}

/**
 * Read the varint at `pc`.
 * @param {Uint8Array} code
 * @param {number} pc
 * @returns {number} its value, or -1 when the encoding runs past the buffer
 */
function varint(code, pc) {
  const width = varintWidth(code, pc);
  if (pc + width > code.length) return -1;
  if (width === 1) return code[pc];
  if (width === 2) return ((code[pc] & 0x3f) << 8) | code[pc + 1];
  return ((code[pc] & 0x3f) * 256 + code[pc + 1]) * 65536 + code[pc + 2] * 256 + code[pc + 3];
}

/**
 * Step over one operand sequence.
 * @param {Uint8Array} code
 * @param {number} pc position of the first operand byte
 * @param {string} fields
 * @returns {number} the position after the operands, or -1 when they run past the buffer
 */
function skipFields(code, pc, fields) {
  for (let i = 0; i < fields.length; i++) {
    const f = fields[i];
    if (f === "v") {
      if (pc >= code.length) return -1;
      pc += varintWidth(code, pc);
    } else if (f === "w") {
      // A literal argument (tags 0x00, 0x04, 0x05) carries four value bytes; a
      // runtime tag carries none, and so does an unknown one (WasmArgType).
      if (pc >= code.length) return -1;
      const tag = code[pc++];
      if (tag === 0x00 || tag === 0x04 || tag === 0x05) pc += 4;
    } else pc += f === "u" ? 4 : 1;
  }
  return pc <= code.length ? pc : -1;
}

/**
 * Step over one instruction's operands.
 * @param {Uint8Array} code
 * @param {number} pc position of the first operand byte
 * @param {number} op
 * @returns {number} the next instruction's position, or -1 (unknown opcode or overrun)
 */
function skipOperands(code, pc, op) {
  const fixed = FIXED[op];
  if (fixed !== undefined) return skipFields(code, pc, fixed);
  const rep = REP[op];
  if (rep === undefined) return -1;
  let at = skipFields(code, pc, rep[0]);
  if (at < 0) return -1;
  let count;
  if (rep[1] === "b") {
    if (at >= code.length) return -1;
    count = code[at++];
  } else {
    count = varint(code, at);
    if (count < 0) return -1;
    at += varintWidth(code, at);
  }
  if (count > MAX_STEPS) return -1;
  for (let i = 0; i < count; i++) {
    at = skipFields(code, at, rep[2]);
    if (at < 0) return -1;
  }
  return skipFields(code, at, rep[3]);
}

/**
 * What a begin-pass command will look like on the stream: the dispatcher
 * records exactly these counts for the pass it opens (pass-profile.js `work`),
 * so the prediction can be checked against more than its kind.
 * @param {Uint8Array} code
 * @param {number} pc position of the first operand byte
 * @param {number} op
 * @returns {{ kind: "render" | "compute", colors: number } | null} null when the opcode opens no pass
 */
function beginShape(code, pc, op) {
  if (op === BEGIN_COMPUTE) return { kind: "compute", colors: 0 };
  if (op === 0x10) return { kind: "render", colors: varint(code, pc) === 0xffff ? 0 : 1 }; // 0xFFFF: depth-only
  if (op === 0x1b || op === 0x81) return { kind: "render", colors: code[pc] }; // the attachment count leads
  if (op === 0x43) return { kind: "render", colors: 1 }; // the pool pass: one colour attachment
  return null;
}

/**
 * Count one bytecode opcode into the open pass's shape, by the same rule the
 * collector applies to the command buffer (pass-profile.js `tally`).
 * @param {PassShape} shape
 * @param {number} op
 */
function tally(shape, op) {
  if (op === 0x16 || op === 0x17 || op === 0x1a) shape.draws++;
  else if (op === 0x1c || op === 0x1d) { shape.draws++; shape.indirect++; }
  else if (op === 0x18) shape.dispatches++;
  else if (op === 0x1e) { shape.dispatches++; shape.indirect++; }
}

/**
 * A pass's predicted stream shape, for a readable disagreement.
 * @param {{ kind?: string, colors?: number, draws?: number, indirect?: number, dispatches?: number }} s
 * @param {string} [kind]
 * @returns {string}
 */
export function describeShape(s, kind = s.kind ?? "?") {
  const work = [
    s.draws ? `${s.draws} draw${s.draws > 1 ? "s" : ""}${s.indirect ? ` (${s.indirect} indirect)` : ""}` : "",
    s.dispatches ? `${s.dispatches} dispatch${s.dispatches > 1 ? "es" : ""}` : "",
  ].filter(Boolean).join(", ") || "no draw or dispatch";
  return `${kind}[${s.colors ?? 0} colour${s.colors === 1 ? "" : "s"}, ${work}]`;
}

/**
 * Read a payload's frame program.
 * @param {Uint8Array} code the PNGB opcode stream: the bytes from the header's
 *   bytecode offset up to the string table's
 * @returns {FrameProgram}
 */
export function readFrameProgram(code) {
  /** @type {FrameProgramOk["frames"]} */
  const frames = [];
  /** @type {FrameProgramOk["passes"]} */
  const passes = [];
  let controls = 0;
  /** @type {FrameProgramOk["frames"][number] | null} */
  let frame = null;
  /** @type {FrameProgramOk["passes"][number] | null} */
  let pass = null;
  /** @type {PassShape | null} */
  let shape = null;
  let pc = 0;
  while (pc < code.length) {
    const at = pc;
    const op = code[pc++];
    if (op === 0x30) { // define_frame: frame id, then name string id
      const first = varintWidth(code, pc);
      const nameAt = pc + first;
      const name = varint(code, nameAt);
      if (name < 0 || frame) {
        return { ok: false, reason: name < 0 ? "truncated define_frame" : "nested define_frame", at };
      }
      pc = nameAt + varintWidth(code, nameAt);
      frame = { index: frames.length, start: pc, end: -1 };
      frames.push(frame);
    } else if (op === END_FRAME) {
      if (!frame) return { ok: false, reason: "end_frame outside a frame", at };
      frame.end = at;
      frame = null;
    } else if (op === DEFINE_PASS) { // pass id, pass type, descriptor data id
      const id = varint(code, pc);
      const descAt = id < 0 ? -1 : pc + varintWidth(code, pc) + 1;
      if (descAt < 0 || varint(code, descAt) < 0) return { ok: false, reason: "truncated define_pass", at };
      pc = descAt + varintWidth(code, descAt);
      pass = { id, kinds: [], shapes: [], start: pc, end: -1 };
      shape = null;
      passes.push(pass);
    } else if (op === END_PASS_DEF) {
      if (!pass) return { ok: false, reason: "end_pass_def outside a pass", at };
      pass.end = at;
      pass = null;
      shape = null;
    } else if (op === DEFINE_CONTROL) {
      controls++;
      pc = skipFields(code, pc, "u");
    } else {
      // Inside a pass body: each begin-pass opens a shape, and the draws and
      // dispatches after it are counted into that shape.
      const begun = pass ? beginShape(code, pc, op) : null;
      if (begun && pass) {
        pass.kinds.push(begun.kind);
        shape = { colors: begun.colors, draws: 0, indirect: 0, dispatches: 0 };
        pass.shapes.push(shape);
      } else if (shape) tally(shape, op);
      pc = skipOperands(code, pc, op);
    }
    if (pc < 0) {
      return { ok: false, reason: `opcode 0x${op.toString(16)} at byte ${at} overruns the bytecode or has no known width`, at };
    }
  }
  if (frame) return { ok: false, reason: "define_frame without end_frame", at: code.length };
  if (pass) return { ok: false, reason: "define_pass without end_pass_def", at: code.length };
  return { ok: true, frames, passes, controls };
}

/**
 * Does one `exec_if` hold? The comparison semantics are the executor's
 * (src/wasm_entry.zig executeFrame): `is` is exact f32 equality, so +0 equals
 * -0 and NaN `is` nothing; `is_not` is its negation.
 * @param {Uint8Array} code
 * @param {number} instr the guard's opcode offset
 * @param {ArrayLike<number>} controls the executor's control table (slot 0 is `time`)
 * @param {number} declared how many controls the document declares
 * @returns {boolean | null} null when the guard is malformed (the executor refuses the frame)
 */
function holds(code, instr, controls, declared) {
  const slotWidth = varintWidth(code, instr + 1);
  // A multi-byte slot can only be 128 or more, past every cap: the executor refuses it.
  const slot = slotWidth === 1 ? code[instr + 1] : 256;
  const comparison = code[instr + 1 + slotWidth];
  const at = instr + 2 + slotWidth;
  if (at + 4 > code.length || slot > declared || comparison > 5) return null;
  U32[0] = code[at] | (code[at + 1] << 8) | (code[at + 2] << 16) | (code[at + 3] << 24);
  const value = controls[slot];
  const constant = F32[0];
  switch (comparison) {
    case 0: return value === constant;
    case 1: return value !== constant;
    case 2: return value < constant;
    case 3: return value > constant;
    case 4: return value >= constant;
    default: return value <= constant;
  }
}

/**
 * Walk one frame body and list its pass steps.
 * @param {Uint8Array} code
 * @param {FrameProgramOk} program
 * @param {number} frameIndex
 * @param {ArrayLike<number>} controls
 * @param {boolean} evaluate false lists every step whatever the guards say
 * @returns {{ steps: { passId: number, once: boolean, at: number }[] } | FrameStepsFailed}
 */
function walkBody(code, program, frameIndex, controls, evaluate) {
  const frame = program.frames[frameIndex];
  /** @type {{ passId: number, once: boolean, at: number }[]} */
  const steps = [];
  if (!frame) {
    // No `(frame …)` at all: the executor runs an empty body and emits nothing,
    // which is a frame that declares no pass — not an unreadable one.
    if (program.frames.length === 0 && frameIndex === 0) return { steps };
    return { ok: false, reason: `the payload defines ${program.frames.length} frame(s); none is index ${frameIndex}`, at: -1 };
  }
  /** The init passes this frame has already run, by pass id (the executor's `pass_executed_once`). */
  const onceRun = new Set();
  let pc = frame.start;
  for (let n = 0; n < MAX_STEPS; n++) {
    if (pc >= frame.end) return { steps };
    const at = pc;
    const op = code[pc++];
    if (op === EXEC_PASS || op === EXEC_PASS_ONCE) {
      const id = varint(code, pc);
      if (id < 0) return { ok: false, reason: "truncated exec_pass", at };
      pc += varintWidth(code, pc);
      // exec_pass_once is keyed per pass id for the payload's life (the
      // executor's `pass_executed_once`): a second `:init` entry naming a pass
      // that already ran emits nothing, even on the frame that runs init steps.
      if (evaluate && op === EXEC_PASS_ONCE && onceRun.has(id)) continue;
      if (op === EXEC_PASS_ONCE) onceRun.add(id);
      steps.push({ passId: id, once: op === EXEC_PASS_ONCE, at });
    } else if (op === EXEC_IF || op === EXEC_SKIP) {
      // exec_if: slot, comparison, constant (u32), skip_lo, skip_hi. exec_skip: the two skip bytes.
      const width = op === EXEC_SKIP ? 2 : varintWidth(code, pc) + 7;
      if (pc + width > code.length) return { ok: false, reason: "truncated guard", at };
      let taken = false;
      if (evaluate) {
        if (op === EXEC_SKIP) {
          taken = true;
        } else {
          const verdict = holds(code, at, controls, program.controls);
          if (verdict === null) {
            return { ok: false, reason: `exec_if at byte ${at} names an undeclared control, an unknown comparison or a truncated operand`, at };
          }
          taken = !verdict;
        }
      }
      // Not evaluating, no jump is followed: the then arm, the exec_skip that
      // closes it and the else arm are all read straight through, so every
      // declared step of both arms is listed.
      pc += width;
      if (taken) pc += code[pc - 2] | (code[pc - 1] << 8);
      if (pc > frame.end) return { ok: false, reason: `guard at byte ${at} skips past the frame's end`, at };
    } else if (op === END_FRAME) {
      return { steps };
    } else {
      pc = skipOperands(code, pc, op);
      if (pc < 0) {
        return { ok: false, reason: `opcode 0x${op.toString(16)} at byte ${at} overruns the bytecode or has no known width`, at };
      }
    }
  }
  return { ok: false, reason: "the frame body did not end", at: pc };
}

/**
 * Which passes a frame declares, and which of them run.
 *
 * A `:init` step (`exec_pass_once`) is listed only when `first` says this is
 * the frame that runs it: afterwards it is spent one-time work, not a skipped
 * pass, and it takes no ordinal.
 *
 * The unit is the begin-pass COMMAND: a pass body that opens two GPU passes
 * is two entries. That is what the dispatcher opens and what a row times.
 *
 * @param {Uint8Array} code the bytecode `program` was read from
 * @param {FrameProgramOk} program
 * @param {number} frameIndex the frame the executor renders (define order)
 * @param {ArrayLike<number>} controls the executor's control table as it stands for this frame
 * @param {boolean} first true when this is the first frame since the payload loaded
 * @returns {FrameSteps}
 */
export function readFrameSteps(code, program, frameIndex, controls, first) {
  const declared = walkBody(code, program, frameIndex, controls, false);
  const running = walkBody(code, program, frameIndex, controls, true);
  if (!("steps" in declared)) return declared;
  if (!("steps" in running)) return running;
  const kindsOf = new Map(program.passes.map((p) => [p.id, p.kinds]));
  const shapesOf = new Map(program.passes.map((p) => [p.id, p.shapes]));
  /** @type {FrameStep[]} */
  const all = [];
  // Both walks read the same bytes, so a running step sits at its declared
  // instruction offset — a pass named twice keeps its two positions — and a
  // body that opens several passes is told apart by its own position.
  const stepAt = new Map();
  for (const s of declared.steps) {
    if (s.once && !first) continue;
    const kinds = kindsOf.get(s.passId) ?? [];
    const shapes = shapesOf.get(s.passId) ?? [];
    kinds.forEach((kind, sub) => {
      const step = { passId: s.passId, kind, once: s.once, index: all.length, sub, shape: shapes[sub] };
      all.push(step);
      stepAt.set(`${s.at}:${sub}`, step);
    });
  }
  /** @type {FrameStep[]} */
  const live = [];
  for (const s of running.steps) {
    if (s.once && !first) continue;
    for (let sub = 0; sub < (kindsOf.get(s.passId) ?? []).length; sub++) {
      const step = stepAt.get(`${s.at}:${sub}`);
      if (step) live.push(step);
    }
  }
  return { ok: true, declared: all, declaredRunning: live };
}
