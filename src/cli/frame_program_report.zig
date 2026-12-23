//! `pngine validate`'s rendering of the compile-time frame-program table: the
//! `frameProgram` block of `--json` and the lines `--verbose` prints — two
//! renderings of one `frame_program.Table` (the Clock production-fixture plan,
//! §1 item 4).
//!
//! The JSON block is the contract a host reads; every row carries every key, so
//! a consumer never branches on a document's shape. Three things a guard's
//! inputs are stay apart in it, as they are in the table: a control's identity
//! (`name`, `type`, `default`, `slot`) has no binding range and no qualified
//! spelling; a reflected field's range is its `uniformIdentity.destinations`
//! row; the qualified-name metadata is `uniformIdentity`. A control is never
//! listed as a destination and a destination is never listed as a control.
//!
//! ## Invariants
//! - The block is emitted only for a document that compiled; a failure keeps
//!   the error envelope, which never carried a reflection.
//! - A non-finite comparand (which the emitter would have refused had a frame
//!   reached the guard) prints as JSON `null`, never as a number.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const frame_program = pngine.dsl_sjon.frame_program;

const work_report = @import("work_report.zig");
const Table = frame_program.Table;
const Step = frame_program.Step;
const work = pngine.dsl_sjon.work;

/// `"frameProgram": { … }` with its leading comma. `gpa` is borrowed for the
/// string quoting only.
pub fn writeJson(w: *std.Io.Writer, gpa: Allocator, table: *const Table) !void {
    try w.writeAll(",\"frameProgram\":{\"controls\":[");
    for (table.controls, 0..) |control, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, control.name);
        try w.writeAll(",\"type\":\"f32\",\"default\":");
        try writeF32(w, control.default);
        try w.print(",\"slot\":{d}}}", .{control.slot});
    }
    try w.writeAll("],\"guards\":[");
    for (table.guards, 0..) |guard, i| {
        if (i > 0) try w.writeByte(',');
        try writeGuardJson(w, gpa, &guard);
    }
    try w.writeAll("],\"groups\":[");
    for (table.groups, 0..) |group, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, group.name);
        try w.writeAll(",\"kind\":");
        try writeQuoted(w, gpa, group.kind.head());
        try w.writeAll(",\"perform\":");
        try writeStepsJson(w, gpa, group.perform);
        try w.writeByte('}');
    }
    try w.writeAll("],\"frames\":[");
    for (table.frames, 0..) |frame, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, frame.name);
        try w.writeAll(",\"init\":");
        try writeStepsJson(w, gpa, frame.init);
        try w.writeAll(",\"before\":");
        try writeStepsJson(w, gpa, frame.before);
        try w.writeAll(",\"perform\":");
        try writeStepsJson(w, gpa, frame.perform);
        try w.writeByte('}');
    }
    try w.writeByte(']');
    // The work description rides in the same block: the effects of the steps
    // the frames above select (the Tide plan's step 1)…
    try work_report.writeJson(w, gpa, &table.work);
    // …and every activation request with the verdict the compiler gave it
    // (step 3). Row i's verdict is request row i: both are in document order.
    try w.writeAll(",\"activations\":[");
    for (table.activations, 0..) |activation, i| {
        if (i > 0) try w.writeByte(',');
        try writeActivationJson(w, gpa, &activation, &table.work, requestOf(&table.work, i));
    }
    try w.writeAll("]}");
}

/// The verdict of the request at `index`, or null when the table carries none.
fn requestOf(table: *const work.Table, index: usize) ?*const work.Request {
    for (table.requests) |*request| {
        if (request.activation == index) return request;
    }
    return null;
}

/// One `(activate …)`: what a host asked for, where the compiler wrapped it,
/// and whether it was applied. A request kept unconditional has no sites and
/// carries the hazards that kept it.
fn writeActivationJson(w: *std.Io.Writer, gpa: Allocator, activation: *const frame_program.Activation, described: *const work.Table, request: ?*const work.Request) !void {
    try w.writeAll("{\"name\":");
    try writeQuoted(w, gpa, activation.name);
    try w.writeAll(",\"control\":");
    try writeQuoted(w, gpa, activation.control);
    try w.writeAll(",\"slot\":");
    if (activation.slot) |slot| try w.print("{d}", .{slot}) else try w.writeAll("null");
    try w.writeAll(",\"when\":");
    try writeComparisonsJson(w, gpa, activation.when);
    try w.writeAll(",\"perform\":");
    try writeStepsJson(w, gpa, activation.perform);
    try w.writeAll(",\"applied\":");
    if (request) |r| try w.print("{}", .{r.applied}) else try w.writeAll("null");
    try w.writeAll(",\"verdict\":");
    if (request) |r| {
        try w.print("\"{s}\"", .{@tagName(r.verdict)});
    } else try w.writeAll("null");
    try w.writeAll(",\"sites\":[");
    var written: usize = 0;
    // The frame as emitted: a site the emitter wrapped stands under the
    // request's own `:perform` arm.
    for (described.occurrences) |o| {
        var under_it = false;
        for (o.under) |arm| {
            if (arm.arm == .perform and std.mem.eql(u8, arm.guard, activation.name)) under_it = true;
        }
        if (!under_it) continue;
        if (written > 0) try w.writeByte(',');
        try w.writeAll("{\"frame\":");
        try writeQuoted(w, gpa, o.frame);
        try w.writeAll(",\"list\":");
        try writeQuoted(w, gpa, @tagName(o.list));
        try w.print(",\"order\":{d}}}", .{o.order});
        written += 1;
    }
    try w.writeAll("],\"hazards\":[");
    if (request) |r| try work_report.writeHazards(w, gpa, r.hazards);
    try w.writeAll("],\"foldedInto\":");
    if (request) |r| try writeOptional(w, gpa, r.folded_into) else try w.writeAll("null");
    try w.writeByte('}');
}

fn writeOptional(w: *std.Io.Writer, gpa: Allocator, value: ?[]const u8) !void {
    if (value) |v| return writeQuoted(w, gpa, v);
    try w.writeAll("null");
}

/// One guard row. Every key is present whatever the kind: a `step-group` fills
/// `when` and `perform` and leaves `cases` empty, a `select` fills `cases` and
/// leaves the other two empty.
fn writeGuardJson(w: *std.Io.Writer, gpa: Allocator, guard: *const frame_program.Guard) !void {
    std.debug.assert(guard.when.len == 0 or guard.cases.len == 0); // pre: a row is one kind or the other
    try w.writeAll("{\"name\":");
    try writeQuoted(w, gpa, guard.name);
    try w.writeAll(",\"kind\":");
    try writeQuoted(w, gpa, guard.kind.head());
    try w.writeAll(",\"control\":");
    try writeQuoted(w, gpa, guard.control);
    try w.writeAll(",\"slot\":");
    if (guard.slot) |slot| try w.print("{d}", .{slot}) else try w.writeAll("null");
    try w.writeAll(",\"when\":");
    try writeComparisonsJson(w, gpa, guard.when);
    try w.writeAll(",\"perform\":");
    try writeStepsJson(w, gpa, guard.perform);
    try w.writeAll(",\"cases\":[");
    for (guard.cases, 0..) |case, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"when\":");
        try writeComparisonsJson(w, gpa, case.when);
        try w.writeAll(",\"perform\":");
        try writeStepsJson(w, gpa, case.perform);
        try w.writeByte('}');
    }
    try w.writeAll("],\"else\":");
    try writeStepsJson(w, gpa, guard.else_);
    try w.writeByte('}');
}

fn writeComparisonsJson(w: *std.Io.Writer, gpa: Allocator, comparisons: []const frame_program.Comparison) !void {
    try w.writeByte('[');
    for (comparisons, 0..) |comparison, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"op\":");
        try writeQuoted(w, gpa, comparison.op);
        try w.writeAll(",\"value\":");
        try writeF32(w, comparison.value);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeStepsJson(w: *std.Io.Writer, gpa: Allocator, steps: []const Step) !void {
    try w.writeByte('[');
    for (steps, 0..) |step, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try writeQuoted(w, gpa, step.id);
        try w.writeAll(",\"kind\":");
        try writeQuoted(w, gpa, step.kind.head());
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// One f32 as a JSON number. An integral value prints without a fraction
/// (`1`, not `1.0` — both are the same JSON number); zero prints unsigned, so
/// a `-0` default never fails a consumer's strict equality with `0`; a value
/// that is not finite, or absent, is `null`.
fn writeF32(w: *std.Io.Writer, value: ?f32) !void {
    const x = value orelse return w.writeAll("null");
    if (!std.math.isFinite(x)) return w.writeAll("null");
    if (x == 0) return w.writeAll("0");
    try w.print("{d}", .{x});
}

fn writeQuoted(w: *std.Io.Writer, gpa: Allocator, value: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(quoted);
    try w.writeAll(quoted);
}

/// `--verbose`'s lines: one per control, one per guard and group, one per
/// frame with its lists — the same facts as the block above, for a human
/// reading a terminal beside the identity rows. A select's cases are indented
/// under it, in source order.
pub fn printHuman(table: *const Table) void {
    for (table.controls) |control| {
        std.debug.print("  control {d} '{s}' f32 default {d}\n", .{ control.slot, control.name, control.default });
    }
    // Each request and what became of it; its guard row below says what it wraps.
    for (table.work.requests) |request| {
        if (request.applied) {
            std.debug.print("  activation '{s}' applied ({s})\n", .{ request.name, @tagName(request.verdict) });
        } else {
            std.debug.print("  activation '{s}' kept unconditional ({s}): its passes run every frame\n", .{ request.name, @tagName(request.verdict) });
        }
    }
    for (table.guards) |guard| {
        printGuard(&guard);
    }
    for (table.groups) |group| {
        std.debug.print("  {s} '{s}' perform ", .{ group.kind.head(), group.name });
        printSteps(group.perform);
        std.debug.print("\n", .{});
    }
    for (table.frames) |frame| {
        std.debug.print("  frame '{s}'", .{frame.name});
        if (frame.init.len > 0) {
            std.debug.print(" init ", .{});
            printSteps(frame.init);
        }
        if (frame.before.len > 0) {
            std.debug.print(" before ", .{});
            printSteps(frame.before);
        }
        std.debug.print(" perform ", .{});
        printSteps(frame.perform);
        std.debug.print("\n", .{});
    }
}

fn printGuard(guard: *const frame_program.Guard) void {
    std.debug.print("  {s} '{s}' on '{s}' (slot ", .{ guard.kind.head(), guard.name, guard.control });
    if (guard.slot) |slot| std.debug.print("{d}", .{slot}) else std.debug.print("none", .{});
    std.debug.print(")", .{});
    if (guard.when.len > 0) {
        std.debug.print(" when ", .{});
        printComparisons(guard.when);
        std.debug.print(" perform ", .{});
        printSteps(guard.perform);
        if (guard.else_.len > 0) {
            std.debug.print(" else ", .{});
            printSteps(guard.else_);
        }
        std.debug.print("\n", .{});
        return;
    }
    std.debug.print("\n", .{});
    for (guard.cases) |case| {
        std.debug.print("    case when ", .{});
        printComparisons(case.when);
        std.debug.print(" perform ", .{});
        printSteps(case.perform);
        std.debug.print("\n", .{});
    }
    if (guard.else_.len > 0) {
        std.debug.print("    else ", .{});
        printSteps(guard.else_);
        std.debug.print("\n", .{});
    }
}

fn printComparisons(comparisons: []const frame_program.Comparison) void {
    for (comparisons, 0..) |comparison, i| {
        if (i > 0) std.debug.print(" and ", .{});
        if (comparison.value) |value| {
            std.debug.print("{s} {d}", .{ comparison.op, value });
        } else {
            std.debug.print("{s} ?", .{comparison.op});
        }
    }
}

/// The steps of one list on the current line, comma-separated; the caller owns
/// the line's end.
fn printSteps(steps: []const Step) void {
    for (steps, 0..) |step, i| {
        if (i > 0) std.debug.print(", ", .{});
        std.debug.print("{s}({s})", .{ step.id, step.kind.head() });
    }
}

// ============================================================================
// Tests
// ============================================================================
