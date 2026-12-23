//! Shared target-capability evaluation (VGPU-02 R66/R67).
//!
//! `validate --target`, `inspect --target` and `compile --target` must answer
//! one question the same way: can a named surface execute what this payload
//! reaches? The answer is a registry read, never a second table:
//!
//! - the reached set is a bitset over `capabilities.REQUIREMENTS`, built from
//!   the compiler's opcode set plus its selection facts (a fact-only sub-class
//!   owns no opcode), the authored limits table, or a payload's materialized
//!   requirement ids;
//! - a surface is supported only when every reached row's cell is
//!   `supported`; `unsupported` and `unknown` are both refusals;
//! - an empty reached set fails closed with the `document.empty` pseudo
//!   requirement, never a clean bill;
//! - a tainted payload (an unknown opcode, a malformed boundary, a carrier
//!   with no decodable document) reports that taint first: support cannot be
//!   established, whatever readable prefix rows it also has.
//!
//! The refusals are produced by one iterator, so the human "first actionable
//! refusal", the JSON `targets[]` arrays and the per-payload inspect output
//! cannot list different rows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const capabilities = pngine.capabilities;
const opcodes = pngine.opcodes;

/// A bitset over the registry's own row order.
pub const Bits = std.StaticBitSet(capabilities.REQUIREMENTS.len);

/// One `--target` request. The printed name is always the registry's spelling.
pub const TargetRequest = struct {
    surface: capabilities.Surface,
};

/// One refusal: the stable requirement id, the cell's verdict (`unsupported`
/// or `unknown`) and the row's reason sentence.
pub const Refusal = struct {
    requirement: []const u8,
    code: capabilities.Support,
    message: []const u8,
};

/// A payload-level reason support cannot be established even before the rows
/// are read (R65's unknown instruction stream; a non-PNGB carrier; a payload
/// that could not be decoded). `requirement` is always a stable id.
pub const Taint = struct {
    requirement: []const u8,
    message: []const u8,
};

/// The refusal every requested target gets when the payload reaches no
/// requirement. `(define …)` alone is valid input that compiles to an empty
/// payload, and an empty reached set cannot establish any surface's support —
/// `node` is `unsupported` on every row, so answering `supported` here would
/// contradict the registry. Fail closed.
pub const no_requirement_message = "the document reaches no execution requirement, so this surface's support cannot be established";

pub const TargetVerdict = struct {
    supported: bool,
    code: capabilities.Support = .supported,
    requirement: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

/// The registry rows a compiler payload actually reaches, in registry order.
///
/// Opcodes come from the emitter's write chokepoint (`OpcodeSet`), mapped
/// through the registry's own accessor. A sub-class row that owns no opcode is
/// reached by the selection FACT that chose it (R63): the emitter records
/// those in `CompileInfo.selection_facts`. The authored-limits row is reached
/// when the payload carries a limits table; it has no opcode of its own
/// either.
pub fn reachedRows(
    used: pngine.emitter.OpcodeSet,
    facts: pngine.types.SelectionFactSet,
    has_limits: bool,
) Bits {
    var bits: Bits = .empty;
    var it = used.iterator();
    while (it.next()) |op| {
        if (capabilities.requirementIndexForOpcode(op)) |row_index| bits.set(row_index);
    }
    var fact_it = facts.iterator();
    while (fact_it.next()) |fact| bits.set(capabilities.requirementIndexForFact(fact));
    if (has_limits) bits.set(capabilities.device_limits_index);
    return bits;
}

/// Iterate a surface's refusals in the registry order the JSON arrays use.
/// A taint is emitted first; then every reached row whose cell is not
/// `supported`; an empty reached set yields the `document.empty` pseudo
/// requirement unless a taint already named that state.
pub const RefusalIterator = struct {
    surface: capabilities.Surface,
    bits: Bits,
    taint: ?Taint = null,
    next_row: usize = 0,
    emitted_taint: bool = false,
    emitted_empty: bool = false,

    pub fn next(self: *RefusalIterator) ?Refusal {
        if (self.taint) |taint| {
            if (!self.emitted_taint) {
                self.emitted_taint = true;
                return .{
                    .requirement = taint.requirement,
                    .code = .unknown,
                    .message = taint.message,
                };
            }
        }

        if (self.bits.count() == 0) {
            if (self.emitted_taint or self.emitted_empty) return null;
            self.emitted_empty = true;
            return .{
                .requirement = capabilities.EMPTY_REQUIREMENT_ID,
                .code = .unknown,
                .message = no_requirement_message,
            };
        }

        while (self.next_row < capabilities.REQUIREMENTS.len) {
            const row_index = self.next_row;
            self.next_row += 1;
            if (!self.bits.isSet(row_index)) continue;
            const row = capabilities.REQUIREMENTS[row_index];
            switch (row.support(self.surface)) {
                .supported => {},
                else => |support| return .{
                    .requirement = row.id,
                    .code = support,
                    .message = row.reason(self.surface),
                },
            }
        }
        return null;
    }
};

pub fn refusals(surface: capabilities.Surface, bits: Bits, taint: ?Taint) RefusalIterator {
    return .{ .surface = surface, .bits = bits, .taint = taint };
}

/// The first refusal (the actionable one a default human run prints), or
/// `supported`. Callers that need every refusal use `refusals(…)` directly.
pub fn verdictFor(surface: capabilities.Surface, bits: Bits, taint: ?Taint) TargetVerdict {
    var it = refusals(surface, bits, taint);
    if (it.next()) |refusal| {
        return .{
            .supported = false,
            .code = refusal.code,
            .requirement = refusal.requirement,
            .message = refusal.message,
        };
    }
    return .{ .supported = true };
}

/// Print the unknown-target refusal and its exit code, shared by `validate`,
/// `compile` and `inspect`: exit 1, the same code as a target refusal and as
/// every other usage error. Stdout stays empty, so a `--json` consumer sees
/// no partial envelope; the three cases are separated by that envelope, not
/// by the exit code.
pub fn printUnknownTarget(name: []const u8) u8 {
    std.debug.print("Error: unknown target '{s}'\n", .{name});
    std.debug.print("  valid targets: ", .{});
    inline for (@typeInfo(capabilities.Surface).@"enum".field_names, 0..) |field_name, i| {
        if (i > 0) std.debug.print(", ", .{});
        const surface: capabilities.Surface = @field(capabilities.Surface, field_name);
        std.debug.print("{s}", .{capabilities.surfaceName(surface)});
    }
    std.debug.print("\n", .{});
    return 1;
}

/// One `targets[].refusals` entry. `requirement` is always a stable id: a
/// registry row, or `EMPTY_REQUIREMENT_ID` for the one refusal with no row (a
/// payload that reaches none), so the entry never carries `null`.
pub fn writeRefusalJson(
    writer: *std.Io.Writer,
    refusal: Refusal,
    include_span: bool,
) !void {
    try writer.writeAll("{\"requirement\":");
    try writeQuoted(writer, refusal.requirement);
    try writer.writeAll(",\"code\":");
    try writeQuoted(writer, @tagName(refusal.code));
    try writer.writeAll(",\"message\":");
    try writeQuoted(writer, refusal.message);
    if (include_span) try writer.writeAll(",\"span\":null");
    try writer.writeByte('}');
}

/// One flattened refusal: the `targets[].refusals` entry plus the surface (and,
/// for a container aggregate, the offending payload index). The inspect report
/// is the only caller, but the shape lives beside `writeRefusalJson` so the two
/// cannot drift.
pub fn writeAttributedRefusalJson(
    writer: *std.Io.Writer,
    surface: capabilities.Surface,
    refusal: Refusal,
    payload_index: ?u32,
) !void {
    try writer.writeAll("{\"target\":");
    try writeQuoted(writer, capabilities.surfaceName(surface));
    if (payload_index) |index| try writer.print(",\"payload\":{d}", .{index});
    try writer.writeAll(",\"requirement\":");
    try writeQuoted(writer, refusal.requirement);
    try writer.writeAll(",\"code\":");
    try writeQuoted(writer, @tagName(refusal.code));
    try writer.writeAll(",\"message\":");
    try writeQuoted(writer, refusal.message);
    try writer.writeAll(",\"span\":null}");
}

/// Write one JSON `targets[]` entry (`{name, supported, refusals}`). Shared by
/// `validate`'s and `inspect`'s targets arrays, so the two reports cannot list
/// different rows or a different entry shape.
pub fn writeTargetJson(
    writer: *std.Io.Writer,
    name: []const u8,
    surface: capabilities.Surface,
    bits: Bits,
    taint: ?Taint,
) !void {
    const verdict = verdictFor(surface, bits, taint);
    try writer.writeAll("{\"name\":");
    try writeQuoted(writer, name);
    try writer.print(",\"supported\":{},\"refusals\":[", .{verdict.supported});
    var it = refusals(surface, bits, taint);
    var first = true;
    while (it.next()) |refusal| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writeRefusalJson(writer, refusal, true);
    }
    try writer.writeAll("]}");
}

/// A JSON string literal, escaped without allocation. `std.json.Stringify`
/// writes to the caller's writer directly, so the shared writers need no `gpa`
/// just to quote a requirement id.
fn writeQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.value(value, .{}, writer);
}
