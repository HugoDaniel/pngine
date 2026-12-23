//! Frame Control Handler
//!
//! Handles frame control and pass definition opcodes:
//! - define_frame, end_frame
//! - define_pass, end_pass_def, exec_pass
//!
//! ## Design
//!
//! Frame control opcodes are structural and don't generate GPU calls directly.
//! They manage the execution flow and pass definitions.
//!
//! Unlike the other handlers, these read operands INLINE rather than through
//! `wire_schema.readOperands`: they discard most operands (define_frame keeps
//! neither id; define_pass keeps only pass_id) and their "effect" is control
//! flow — frame counting, pass-range scanning via OpcodeScanner, deferred
//! exec_pass — not a backend call. The decode/effect split doesn't apply, so
//! there is no typed operand struct to build. The wire schema still governs
//! the widths the inline reads consume (define_pass's scan delegates to it).
//!
//! ## Invariants
//!
//! - define_frame must be followed by end_frame
//! - define_pass must be followed by end_pass_def
//! - exec_pass must reference a previously defined pass

const std = @import("std");
const Allocator = std.mem.Allocator;

const bytecode_mod = @import("bytecode");
const opcodes = bytecode_mod.opcodes;
const OpCode = opcodes.OpCode;
const wire = bytecode_mod.wire_schema;

const scanner_mod = @import("scanner.zig");
const OpcodeScanner = scanner_mod.OpcodeScanner;

/// The reference dispatcher's debug-only guard trace (`inspect --verbose`).
/// Not imported by the browser executor: its report never ships there.
const guard_trace = @import("guard_trace.zig");

/// Maximum iterations for pass execution loop.
const PASS_MAX_ITERATIONS = @import("../dispatcher.zig").PASS_MAX_ITERATIONS;

/// Maximum iterations for scanning within define_pass.
/// Bound for the pass-body scan: one op more than the body may execute, so a
/// body at the per-pass cap still finds its `end_pass_def`. Exhausting it is a
/// refusal (below) — the old silent fall-through left a >10,000-op body HALF
/// scanned: no range recorded, and the rest of the body then ran as top-level
/// opcodes outside any pass.
const SCAN_MAX_ITERATIONS: u32 = PASS_MAX_ITERATIONS + 1;

/// Maximum nesting depth of executePass. Passes legitimately nest (a frame runs
/// several passes, and a pass body may exec_pass another), but a cyclic
/// exec_pass — a pass that runs itself directly or through a cycle — recurses
/// without bound and overflows the stack. This cap turns that into a clean
/// error. Real documents nest only a handful deep. (Arc-3 §2.2b)
const PASS_MAX_DEPTH: u32 = 64;

/// Handle frame control opcodes.
///
/// Returns true if the opcode was handled, false if it should be handled elsewhere.
pub fn handle(
    comptime Self: type,
    self: *Self,
    op: OpCode,
    gpa: Allocator,
) !bool {
    switch (op) {
        .define_frame => {
            _ = try self.read_varint(); // frame_id
            _ = try self.read_varint(); // name_string_id
            self.in_frame_def = true;
        },

        .end_frame => {
            self.in_frame_def = false;
            self.frame_counter += 1;
        },

        .exec_pass => {
            const pass_id: u16 = try wire.narrowU16(try self.read_varint());
            try executePass(Self, self, pass_id, gpa);
        },

        .exec_pass_once => {
            const pass_id: u16 = try wire.narrowU16(try self.read_varint());
            // Only execute if not already executed
            if (self.executed_once.get(pass_id) == null) {
                try executePass(Self, self, pass_id, gpa);
                try self.executed_once.put(pass_id, {});
            }
        },

        .define_pass => {
            const pass_id: u16 = try wire.narrowU16(try self.read_varint());
            _ = try self.read_byte(); // pass_type
            _ = try self.read_varint(); // descriptor_data_id

            // Record pass start position
            const pass_start = self.pc;

            // Skip ahead to find end_pass_def - don't execute pass body during definition
            try scanToEndPassDef(Self, self, pass_id, pass_start);
        },

        .end_pass_def => {
            // Should not be reached - handled by define_pass scanning
        },

        .define_control => {
            // Declaration, not execution: the declaration phase
            // (`scan_control_declarations`) already read this default into
            // the table before any frame ran, on every entry path. Stepping
            // over the instruction just consumes its one u32 operand — the
            // scan is the single reader, so re-walking the stream cannot
            // declare a control twice.
            _ = try self.read_raw_u32();
        },

        .exec_if => {
            // Comparison semantics (plan §4.2): `is` is exact f32 equality,
            // so +0 and -0 are equal and NaN `is` anything is false. `is_not`
            // is its negation — the ONLY comparison that holds against NaN;
            // below/above/at_least/at_most are <, >, >=, <=, all false for
            // NaN. A slot out of range is a payload error, never a zero.
            const p = try wire.readOperands(wire.layoutOf(.exec_if), self);
            if (p.slot > self.declared_controls) return error.InvalidControlSlot;
            const comparison: opcodes.ControlComparison = @fromBackingInt(@intCast(p.comparison));
            const value = self.controls[p.slot];
            const constant: f32 = @bitCast(p.constant_bits);

            const holds = switch (comparison) {
                .is => value == constant,
                .is_not => value != constant,
                .below => value < constant,
                .above => value > constant,
                .at_least => value >= constant,
                .at_most => value <= constant,
                // An unknown tag is malformed input (the enum is deliberately
                // non-exhaustive so @fromBackingInt above is not UB): refuse,
                // never guess a comparison.
                _ => return error.InvalidControlComparison,
            };

            // `inspect --verbose`'s guard trace (plan §6.3). The whole block
            // is pruned outside Debug builds; a normal run installs no
            // observer, so this is one null check in Debug and nothing in
            // release. Reported BEFORE the skip: a guard whose comparison
            // fails (and so skips its arm) is exactly the line a debugger
            // needs, not a silence.
            if (comptime guard_trace.enabled) {
                guard_trace.report(.{
                    .frame = self.frame_counter,
                    .slot = @intCast(p.slot),
                    .name = if (p.slot == 0)
                        "time"
                    else
                        (self.module.uniforms.controlNameBySlot(
                            &self.module.strings,
                            @intCast(p.slot),
                        ) orelse "<unnamed>"),
                    .comparison = comparison,
                    .constant = constant,
                    .value = value,
                    .holds = holds,
                });
            }

            // The comparison FALSE moves the pc forward by `skip` bytes
            // counted from the end of this instruction; TRUE falls through.
            if (!holds) {
                const skip = @as(u16, p.skip_lo) | (@as(u16, p.skip_hi) << 8);
                self.pc += skip;
            }
        },

        .exec_skip => {
            // Unconditional forward skip over an else arm. Same skip encoding
            // as exec_if; the load-time validation already proved the target
            // is an instruction boundary inside the frame.
            const p = try wire.readOperands(wire.layoutOf(.exec_skip), self);
            const skip = @as(u16, p.skip_lo) | (@as(u16, p.skip_hi) << 8);
            self.pc += skip;
        },

        else => return false,
    }

    return true;
}

/// Execute a pass by its ID using the pass_ranges map.
fn executePass(
    comptime Self: type,
    self: *Self,
    pass_id: u16,
    gpa: Allocator,
) !void {
    // Pre-condition: pass must exist in pass_ranges
    const range = self.pass_ranges.get(pass_id) orelse return;

    // Guard against a cyclic exec_pass (a pass body that runs itself). The
    // per-pass loop below is bounded, but the recursion through step is not.
    if (self.pass_exec_depth >= PASS_MAX_DEPTH) return error.PassRecursionTooDeep;
    self.pass_exec_depth += 1;
    defer self.pass_exec_depth -= 1;

    // Debug logging for WASM builds
    if (@import("builtin").target.cpu.arch == .wasm32) {
        const debug_log = @import("debug_log.zig");
        debug_log.gpuDebugLog(10, pass_id);
        debug_log.gpuDebugLog(11, @intCast(range.start));
        debug_log.gpuDebugLog(12, @intCast(range.end));
    }

    // Save/restore the PC around the nested execution via defer: a step inside
    // the pass body can fail (e.g. PassRecursionTooDeep unwinding a cyclic
    // exec_pass), and restoring on error too keeps step()'s monotonic-pc
    // post-condition intact all the way up the stack. (Arc-3 §2.2b)
    const saved_pc = self.pc;
    defer self.pc = saved_pc;

    // Execute pass bytecode. The per-pass bound is a REFUSAL when reached:
    // this loop used to fall out of `for (0..1000)` silently, and a valid
    // document with 1001 ops in one pass (the compiler allows 2048) rendered
    // its first 1000 and left the pass open — on native `--frame` and in
    // `pngine inspect`, while the browser executor ran it whole. (LEAK-09 B
    // bounds the product across levels; this is the per-level cap.)
    self.pc = range.start;
    for (0..PASS_MAX_ITERATIONS) |_| {
        if (self.pc >= range.end) break;
        try self.step(gpa);
    } else {
        if (self.pc < range.end) return error.InstructionBudgetExhausted;
    }
}

/// Scan from current position to end_pass_def and record the pass range.
fn scanToEndPassDef(
    comptime Self: type,
    self: *Self,
    pass_id: u16,
    pass_start: u32,
) !void {
    const bytecode = self.module.bytecode;
    var scanner = OpcodeScanner.init(bytecode, self.pc);

    for (0..SCAN_MAX_ITERATIONS) |_| {
        const scan_op = scanner.read_opcode() orelse break;

        if (scan_op == .end_pass_def) {
            // Store the pass range (excluding end_pass_def).
            //
            // Dev/reference path: `pass_ranges` is an UNBOUNDED heap map, so this
            // interpreter (native `--frame`, MockGPU tests) executes any number
            // of passes. The shipping browser executor (wasm_entry.zig) instead
            // keeps a FIXED table of bytecode.DEFAULT_MAX_PASSES entries and
            // silently drops passes beyond it — the item-1.5 divergence. The
            // frontend rejects over-cap documents up front (Emitter.allocPassId),
            // so a compiled PNG never reaches that drop; this map stays unbounded
            // deliberately (dev tooling analyses arbitrary bytecode).
            //
            // OOM propagates rather than being swallowed: a dropped range makes
            // the pass's later exec_pass a silent no-op, i.e. a wrong render with
            // a zero exit code. Failing the execution is the honest outcome.
            try self.pass_ranges.put(pass_id, .{
                .start = pass_start,
                .end = scanner.pc - 1,
            });
            break;
        }

        scanner.skip_params(scan_op);
    } else {
        // The body outran the scan bound without an `end_pass_def`: refuse,
        // never leave the pc mid-body for the top level to execute.
        return error.InstructionBudgetExhausted;
    }

    // Update dispatcher's pc to match scanner
    self.pc = scanner.pc;
}
