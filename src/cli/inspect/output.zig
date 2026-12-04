//! Output formatting for validate command.
//!
//! Handles JSON and human-readable output of validation results.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const capabilities = pngine.capabilities;
const types = @import("types.zig");
const wgsl_reflect = @import("wgsl_reflect.zig");
const params = @import("cmd_validator/params.zig");
const utils = @import("../utils.zig");
const target_verdicts = @import("../target_verdicts.zig");
const Options = types.Options;
const ValidationResult = types.ValidationResult;
const CommandInfo = types.CommandInfo;

/// JSON string escaper, shared with the cmd_validator serializers.
const writeJsonEscaped = params.writeJsonEscaped;

/// Write a quoted, JSON-escaped string (`"…"`). Every free-text field routes
/// through here so the emitted document is valid JSON regardless of content.
fn jsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    try writeJsonEscaped(writer, s);
    try writer.writeByte('"');
}

/// Output validation result as JSON to stdout (so `--json` is pipeable; human
/// diagnostics stay on stderr).
///
/// Thin wrapper: buffers `writeReportJson` into an allocating writer, then emits
/// the finished document in one go.
pub fn outputJson(io: std.Io, gpa: Allocator, result: *const ValidationResult, opts: *const Options) !bool {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeReportJson(&aw.writer, result, opts);
    utils.writeStdout(io, aw.writer.buffered()) catch {};
    return targetsRefused(result, opts);
}

/// Render the inspect validation report as JSON to `writer`.
///
/// Pure: writes only to `writer` (no globals), so it is unit-testable. All
/// free-text fields (messages, summaries, causes, WGSL source, input path) are
/// escaped via `jsonString`, guaranteeing valid JSON regardless of content.
pub fn writeReportJson(writer: *std.Io.Writer, result: *const ValidationResult, opts: *const Options) !void {
    try writer.writeAll("{\n");
    try writer.print("  \"status\": \"{s}\",\n", .{@tagName(result.status)});
    // The capability registry version travels with every report, success or
    // failure: a consumer that stores an inspect report can always name the
    // matrix its requirement ids were resolved against.
    try writer.print("  \"registryVersion\": \"{s}\",\n", .{capabilities.REGISTRY_VERSION});
    try writer.writeAll("  \"input\": ");
    try jsonString(writer, opts.input_path);
    try writer.writeAll(",\n");
    // Evidence label (VGPU-03 Task 1; decider's ruling §1/§3). The value names
    // the path that actually produced this report: "wamr" is the deep CPU
    // executor, "none" means nothing executed. The recording fake's own result
    // is the human MockGPU summary, which says "mock"; no deep JSON report may
    // claim it. Every JSON report disclaims pixels: no WebGPU adapter/device was
    // acquired, no frame was submitted and no readback happened.
    try writer.print("  \"device\": \"{s}\",\n", .{@tagName(result.device)});
    try writer.writeAll("  \"pixelEvidence\": false,\n");
    // R65: the main payload's instruction stream could not be fully decoded.
    // Present only when true, so every shape that existed before is additive.
    if (result.unknown) try writer.writeAll("  \"unknown\": true,\n");

    if (result.module_info) |info| try writeModuleSection(writer, info);

    // Requirements are payload facts, not validation issues: they sit beside
    // the module summary and are present even when the header check failed (a
    // `document.empty` pseudo requirement with its reason), never `null`.
    if (result.requirements) |requirements| try writeRequirementsSection(writer, requirements);
    if (result.payloads) |payloads| try writePayloadsSection(writer, payloads, opts);
    if (opts.target_count > 0) {
        if (result.payloads) |payloads| {
            try writeContainerSection(writer, payloads, opts);
        } else {
            try writeTargetsSection(writer, result.requirements orelse &.{}, result.unknown, opts);
        }
    }

    try writeIssueArray(writer, "errors", "error", result.errors.items);
    try writer.writeAll(",\n");
    try writeIssueArray(writer, "warnings", "warning", result.warnings.items);

    if (opts.verbose or opts.phase == .init or opts.phase == .both) {
        try writePhaseSection(writer, "initialization", "init", null, result.init_commands, result);
    }

    // Multiple frames replace the single-frame section rather than joining it,
    // so `first_frame` stays exactly what it was before multi-frame existed.
    if (result.frame_results.items.len > 1) {
        try writeFramesSection(writer, result);
    } else if (opts.verbose or opts.phase == .frame or opts.phase == .both) {
        try writePhaseSection(writer, "first_frame", "frame", opts, result.frame_commands, result);
    }

    if (result.diagnosis) |diag| try writeDiagnosisSection(writer, diag);
    if (result.likely_causes) |causes| try writeLikelyCausesSection(writer, causes);

    const wgsl_shaders = result.getWgslShaders();
    if (wgsl_shaders.len > 0) try writeWgslSection(writer, wgsl_shaders);

    try writer.writeAll("\n}\n");
}

/// `"module": { … }`, the PNGB header summary. Trailing comma included: every
/// section after it is unconditional or supplies its own leading separator.
fn writeModuleSection(writer: *std.Io.Writer, info: anytype) !void {
    try writer.writeAll("  \"module\": {\n");
    try writer.print("    \"version\": {d},\n", .{info.version});
    try writer.print("    \"has_executor\": {s},\n", .{if (info.has_executor) "true" else "false"});
    try writer.print("    \"executor_size\": {d},\n", .{info.executor_size});
    try writer.print("    \"bytecode_size\": {d},\n", .{info.bytecode_size});
    try writer.print("    \"strings_count\": {d},\n", .{info.strings_count});
    try writer.print("    \"data_blobs_count\": {d},\n", .{info.data_blobs_count});
    try writer.print("    \"wgsl_entries_count\": {d},\n", .{info.wgsl_entries_count});
    try writer.print("    \"uniform_entries_count\": {d},\n", .{info.uniform_entries_count});
    try writer.print("    \"has_animation\": {s},\n", .{if (info.has_animation) "true" else "false"});
    try writer.print("    \"scene_count\": {d}\n", .{info.scene_count});
    try writer.writeAll("  },\n");
}

/// `"requirements": [ … ]` — the registry rows the payload reaches, in the
/// same `{id, features, limits, plugins, abi}` shape `validate --json` emits
/// so the two commands can be compared by id.
fn writeRequirementsSection(writer: *std.Io.Writer, requirements: []const types.RequirementInfo) !void {
    try writer.writeAll("  \"requirements\": ");
    try writeRequirementArray(writer, requirements);
    // Always followed by errors (or payloads), which write no leading comma.
    try writer.writeAll(",\n");
}

/// `"payloads": [ {kind, version, requirements, reason?, targets?, supported?,
/// refusals?} ]` — one entry per payload a PNG carries. Present only for a PNG
/// input; a bare `.pngb`/`.sjon` reports its own `requirements` and no
/// container list.
///
/// The target keys are written only when `--target` was given (R66): `targets`
/// is the per-target detail, while `supported`/`refusals` are the flattened
/// aggregate a consumer can read without choosing a target. A payload with no
/// readable requirement (a non-PNGB carrier, a skipped carrier, an undecodable
/// PNGB) is refused with `document.empty`, never treated as supported.
fn writePayloadsSection(
    writer: *std.Io.Writer,
    payloads: []const types.PayloadInfo,
    opts: *const Options,
) !void {
    try writer.writeAll("  \"payloads\": [");
    for (payloads, 0..) |payload, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\"kind\": ");
        try jsonString(writer, &payload.kind);
        try writer.print(", \"version\": {d}, \"requirements\": ", .{payload.version});
        try writeRequirementArray(writer, payload.requirements);
        if (payload.unknown) try writer.writeAll(", \"unknown\": true");
        if (payload.reason) |reason| {
            try writer.writeAll(", \"reason\": ");
            try jsonString(writer, reason);
        }
        if (opts.target_count > 0) {
            const bits = payloadBits(payload);
            const taint = payloadTaint(payload);
            try writer.writeAll(", \"targets\": ");
            try writeTargetArray(writer, bits, taint, opts);
            try writer.writeAll(", \"supported\": ");
            try writer.writeAll(if (payloadSupported(bits, taint, opts)) "true" else "false");
            try writer.writeAll(", \"refusals\": [");
            try writeFlattenedRefusals(writer, bits, taint, opts, @intCast(i));
            try writer.writeAll("]");
        }
        try writer.writeAll("}");
    }
    if (payloads.len > 0) try writer.writeAll("\n  ");
    try writer.writeAll("],\n");
}

fn writeRequirementArray(writer: *std.Io.Writer, requirements: []const types.RequirementInfo) !void {
    try writer.writeByte('[');
    for (requirements, 0..) |requirement, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\"id\": ");
        try jsonString(writer, requirement.id);
        try writer.writeAll(", \"features\": ");
        try writeStringArray(writer, requirement.features);
        try writer.writeAll(", \"limits\": [");
        for (requirement.limits, 0..) |limit, j| {
            if (j > 0) try writer.writeAll(",");
            try writer.writeAll("{\"name\": ");
            try jsonString(writer, limit.name);
            try writer.print(", \"value\": {d}}}", .{limit.value});
        }
        if (requirement.conflicts.len > 0) {
            try writer.writeAll("], \"conflicts\": [");
            for (requirement.conflicts, 0..) |conflict, j| {
                if (j > 0) try writer.writeAll(",");
                try writer.writeAll("{\"limit\": ");
                try jsonString(writer, conflict.limit);
                try writer.writeAll(", \"values\": [");
                for (conflict.values, 0..) |value, k| {
                    if (k > 0) try writer.writeAll(",");
                    try writer.print("{d}", .{value});
                }
                try writer.writeAll("], \"payloads\": [");
                for (conflict.payloads, 0..) |payload, k| {
                    if (k > 0) try writer.writeAll(",");
                    try writer.print("{d}", .{payload});
                }
                try writer.writeAll("]}");
            }
            try writer.writeAll("]");
        } else {
            try writer.writeAll("]");
        }
        try writer.writeAll(", \"plugins\": ");
        try writeStringArray(writer, requirement.plugins);
        try writer.writeAll(", \"abi\": ");
        try writeStringArray(writer, requirement.abi);
        if (requirement.reason) |reason| {
            try writer.writeAll(", \"reason\": ");
            try jsonString(writer, reason);
        }
        try writer.writeAll("}");
    }
    if (requirements.len > 0) try writer.writeAll("\n  ");
    try writer.writeByte(']');
}

// ============================================================================
// Target verdicts (VGPU-02 R66/R70)
// ============================================================================

/// The registry rows a materialized payload report reaches. `document.empty`
/// is a pseudo requirement, never a row; a taint carries that state instead.
fn payloadBits(payload: types.PayloadInfo) target_verdicts.Bits {
    var bits: target_verdicts.Bits = .initEmpty();
    for (payload.requirements) |requirement| {
        if (capabilities.requirementIndexForId(requirement.id)) |row_index| bits.set(row_index);
    }
    return bits;
}

fn requirementsBits(requirements: []const types.RequirementInfo) target_verdicts.Bits {
    var bits: target_verdicts.Bits = .initEmpty();
    for (requirements) |requirement| {
        if (capabilities.requirementIndexForId(requirement.id)) |row_index| bits.set(row_index);
    }
    return bits;
}

/// Why this payload's support cannot be established before the rows are read.
/// A decodable payload that legitimately reaches no row has no reason and no
/// marker: the evaluator's empty-set fallback handles it. A non-PNGB, skipped,
/// undecodable or unknown-opcode payload always carries a reason/marker, and
/// that marker is the refusal (R65/R66).
fn payloadTaint(payload: types.PayloadInfo) ?target_verdicts.Taint {
    for (payload.requirements) |requirement| {
        if (std.mem.eql(u8, requirement.id, capabilities.EMPTY_REQUIREMENT_ID)) {
            return .{
                .requirement = requirement.id,
                .message = requirement.reason orelse payload.reason orelse
                    "the payload could not be decoded",
            };
        }
    }
    if (payload.requirements.len == 0) {
        if (payload.reason) |reason| {
            return .{ .requirement = capabilities.EMPTY_REQUIREMENT_ID, .message = reason };
        }
    }
    return null;
}

fn requirementsTaint(
    requirements: []const types.RequirementInfo,
    unknown: bool,
) ?target_verdicts.Taint {
    for (requirements) |requirement| {
        if (std.mem.eql(u8, requirement.id, capabilities.EMPTY_REQUIREMENT_ID)) {
            return .{
                .requirement = requirement.id,
                .message = requirement.reason orelse
                    "the payload's support cannot be established",
            };
        }
    }
    if (unknown) {
        return .{
            .requirement = capabilities.EMPTY_REQUIREMENT_ID,
            .message = "the payload's instruction stream could not be fully decoded",
        };
    }
    return null;
}

fn payloadSupported(
    bits: target_verdicts.Bits,
    taint: ?target_verdicts.Taint,
    opts: *const Options,
) bool {
    for (opts.targets[0..opts.target_count]) |target| {
        if (!target_verdicts.verdictFor(target.surface, bits, taint).supported) return false;
    }
    return true;
}

fn writeTargetArray(
    writer: *std.Io.Writer,
    bits: target_verdicts.Bits,
    taint: ?target_verdicts.Taint,
    opts: *const Options,
) !void {
    // The entry shape (including both refusal writers) is the shared
    // evaluator's, so this report and `validate --json` cannot drift.
    try writer.writeByte('[');
    for (opts.targets[0..opts.target_count], 0..) |target, i| {
        if (i > 0) try writer.writeByte(',');
        try target_verdicts.writeTargetJson(
            writer,
            capabilities.surfaceName(target.surface),
            target.surface,
            bits,
            taint,
        );
    }
    try writer.writeByte(']');
}

/// Write every refusal for every requested target, attributing each to its
/// target (and, when `payload_index` is non-null, to that container payload).
fn writeFlattenedRefusals(
    writer: *std.Io.Writer,
    bits: target_verdicts.Bits,
    taint: ?target_verdicts.Taint,
    opts: *const Options,
    payload_index: ?u32,
) !void {
    var first = true;
    for (opts.targets[0..opts.target_count]) |target| {
        var it = target_verdicts.refusals(target.surface, bits, taint);
        while (it.next()) |refusal| {
            if (!first) try writer.writeByte(',');
            first = false;
            try target_verdicts.writeAttributedRefusalJson(
                writer,
                target.surface,
                refusal,
                payload_index,
            );
        }
    }
}

fn containerSupported(payloads: []const types.PayloadInfo, opts: *const Options) bool {
    for (payloads) |payload| {
        const bits = payloadBits(payload);
        if (!payloadSupported(bits, payloadTaint(payload), opts)) return false;
    }
    return true;
}

/// `"container": {supported, refusals, targets}` — the aggregate across every
/// payload. `refusals` is flattened for a consumer that only wants the failed
/// requirements; `targets` keeps each requested surface's own verdict.
fn writeContainerSection(
    writer: *std.Io.Writer,
    payloads: []const types.PayloadInfo,
    opts: *const Options,
) !void {
    try writer.writeAll("  \"container\": {\n    \"supported\": ");
    try writer.writeAll(if (containerSupported(payloads, opts)) "true" else "false");
    try writer.writeAll(",\n    \"refusals\": [");
    var first = true;
    for (payloads, 0..) |payload, i| {
        for (opts.targets[0..opts.target_count]) |target| {
            var it = target_verdicts.refusals(target.surface, payloadBits(payload), payloadTaint(payload));
            while (it.next()) |refusal| {
                if (!first) try writer.writeByte(',');
                first = false;
                try writer.writeAll("\n      ");
                try target_verdicts.writeAttributedRefusalJson(writer, target.surface, refusal, @intCast(i));
            }
        }
    }
    if (!first) try writer.writeAll("\n    ");
    try writer.writeAll("],\n    \"targets\": [");
    for (opts.targets[0..opts.target_count], 0..) |target, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("\n      {\"name\": ");
        try jsonString(writer, capabilities.surfaceName(target.surface));
        try writer.writeAll(", \"supported\": ");
        var supported = true;
        for (payloads) |payload| {
            if (!target_verdicts.verdictFor(
                target.surface,
                payloadBits(payload),
                payloadTaint(payload),
            ).supported) supported = false;
        }
        try writer.writeAll(if (supported) "true" else "false");
        try writer.writeAll(", \"refusals\": [");
        var first_target_refusal = true;
        for (payloads, 0..) |payload, payload_index| {
            var it = target_verdicts.refusals(
                target.surface,
                payloadBits(payload),
                payloadTaint(payload),
            );
            while (it.next()) |refusal| {
                if (!first_target_refusal) try writer.writeByte(',');
                first_target_refusal = false;
                try writer.writeAll("\n        ");
                try target_verdicts.writeAttributedRefusalJson(writer, target.surface, refusal, @intCast(payload_index));
            }
        }
        if (!first_target_refusal) try writer.writeAll("\n      ");
        try writer.writeAll("]}");
    }
    if (opts.target_count > 0) try writer.writeAll("\n    ");
    try writer.writeAll("]\n  },\n");
}

/// A bare payload has no container: its `targets` array sits at the top level,
/// exactly `validate --json`'s shape.
fn writeTargetsSection(
    writer: *std.Io.Writer,
    requirements: []const types.RequirementInfo,
    unknown: bool,
    opts: *const Options,
) !void {
    try writer.writeAll("  \"targets\": ");
    try writeTargetArray(writer, requirementsBits(requirements), requirementsTaint(requirements, unknown), opts);
    try writer.writeAll(",\n");
}

fn targetsRefused(result: *const ValidationResult, opts: *const Options) bool {
    if (opts.target_count == 0) return false;
    if (result.payloads) |payloads| return !containerSupported(payloads, opts);
    const bits = requirementsBits(result.requirements orelse &.{});
    const taint = requirementsTaint(result.requirements orelse &.{}, result.unknown);
    for (opts.targets[0..opts.target_count]) |target| {
        if (!target_verdicts.verdictFor(target.surface, bits, taint).supported) return true;
    }
    return false;
}

fn writeStringArray(writer: *std.Io.Writer, values: []const []const u8) !void {
    try writer.writeByte('[');
    for (values, 0..) |value, i| {
        if (i > 0) try writer.writeAll(", ");
        try jsonString(writer, value);
    }
    try writer.writeByte(']');
}

/// `"errors"` and `"warnings"` — the same array shape with a different literal
/// severity, which is why they share one writer rather than two near-copies.
fn writeIssueArray(
    writer: *std.Io.Writer,
    key: []const u8,
    severity: []const u8,
    issues: anytype,
) !void {
    try writer.print("  \"{s}\": [", .{key});
    for (issues, 0..) |issue, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\"code\": ");
        try jsonString(writer, issue.code);
        try writer.print(", \"severity\": \"{s}\", \"message\": ", .{severity});
        try jsonString(writer, issue.message);
        if (issue.command_index) |idx| {
            try writer.print(", \"command_index\": {d}", .{idx});
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("\n  ]");
}

/// `"initialization"` and `"first_frame"` — one command list plus its summary.
///
/// `opts` non-null adds the frame-only `time` and `canvas_size` keys; the init
/// section has neither.
fn writePhaseSection(
    writer: *std.Io.Writer,
    key: []const u8,
    phase: []const u8,
    opts: ?*const Options,
    commands: []const CommandInfo,
    result: *const ValidationResult,
) !void {
    try writer.print(",\n  \"{s}\": {{\n", .{key});
    try writer.print("    \"phase\": \"{s}\",\n", .{phase});
    if (opts) |o| {
        try writer.print("    \"time\": {d},\n", .{o.time});
        try writer.print("    \"canvas_size\": [{d}, {d}],\n", .{ o.width, o.height });
    }
    try writer.writeAll("    \"commands\": [");
    for (commands, 0..) |cmd_info, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.print("\n      {{\"index\": {d}, \"cmd\": \"{s}\"}}", .{ cmd_info.index, @tagName(cmd_info.cmd) });
    }
    if (commands.len > 0) try writer.writeAll("\n    ");
    try writer.writeAll("],\n");
    try writer.writeAll("    \"summary\": {\n");
    try writer.print("      \"total_commands\": {d},\n", .{commands.len});
    try writeCommandSummary(writer, commands, result);
    try writer.writeAll("    }\n");
    try writer.writeAll("  }");
}

/// `"frames"` plus the `"frame_diff"` that only exists alongside it.
fn writeFramesSection(writer: *std.Io.Writer, result: *const ValidationResult) !void {
    try writer.writeAll(",\n  \"frames\": [\n");
    for (result.frame_results.items, 0..) |fr, i| {
        if (i > 0) try writer.writeAll(",\n");
        try writer.writeAll("    {\n");
        try writer.print("      \"frame_index\": {d},\n", .{fr.frame_index});
        try writer.print("      \"time\": {d:.4},\n", .{fr.time});
        try writer.print("      \"command_count\": {d},\n", .{fr.commands.len});
        try writer.print("      \"draw_count\": {d},\n", .{fr.draw_count});
        try writer.print("      \"dispatch_count\": {d},\n", .{fr.dispatch_count});
        // Additive field: each frame's own command names, spelled exactly as
        // `first_frame.commands[].cmd`. Consumers that only know the counts
        // ignore it; the metrics collector uses it to verify frame 1 against
        // frame 2 instead of inferring a recurring slice from a count delta.
        try writer.writeAll("      \"commands\": [");
        for (fr.commands, 0..) |cmd_info, j| {
            if (j > 0) try writer.writeAll(",");
            try writer.writeAll("\n        ");
            try jsonString(writer, @tagName(cmd_info.cmd));
        }
        if (fr.commands.len > 0) try writer.writeAll("\n      ");
        try writer.writeAll("]\n");
        try writer.writeAll("    }");
    }
    try writer.writeAll("\n  ]");

    if (result.frame_diff) |diff| {
        try writer.writeAll(",\n  \"frame_diff\": {\n");
        try writer.print("    \"static_command_count\": {d},\n", .{diff.static_command_count});
        try writer.print("    \"varying_command_count\": {d},\n", .{diff.varying_command_count});
        try writer.print("    \"time_is_varying\": {s},\n", .{if (diff.time_is_varying) "true" else "false"});
        try writer.print("    \"draw_counts_consistent\": {s},\n", .{if (diff.draw_counts_consistent) "true" else "false"});
        try writer.writeAll("    \"summary\": ");
        try jsonString(writer, diff.summary);
        try writer.writeAll("\n  }");
    }
}

/// `"diagnosis"` — the `--symptom` report: ranked causes plus the checks run.
fn writeDiagnosisSection(writer: *std.Io.Writer, diag: anytype) !void {
    try writer.writeAll(",\n  \"diagnosis\": {\n");
    try writer.print("    \"symptom\": \"{s}\",\n", .{@tagName(diag.symptom)});
    try writer.writeAll("    \"summary\": ");
    try jsonString(writer, diag.summary);
    try writer.writeAll(",\n");

    try writer.writeAll("    \"likely_causes\": [");
    for (diag.likelyCauses(), 0..) |cause, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n      {\n");
        try writer.writeAll("        \"probability\": ");
        try jsonString(writer, cause.probability);
        try writer.writeAll(",\n        \"cause\": ");
        try jsonString(writer, cause.cause);
        try writer.writeAll(",\n        \"evidence\": ");
        try jsonString(writer, cause.evidence);
        try writer.writeAll(",\n        \"fix\": ");
        try jsonString(writer, cause.fix);
        try writer.writeAll("\n      }");
    }
    if (diag.likelyCauses().len > 0) try writer.writeAll("\n    ");
    try writer.writeAll("],\n");

    try writer.writeAll("    \"checks\": [");
    for (diag.checks(), 0..) |check, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n      {\n");
        try writer.writeAll("        \"check\": ");
        try jsonString(writer, check.check_name);
        try writer.print(",\n        \"passed\": {s},\n", .{if (check.passed) "true" else "false"});
        try writer.print("        \"severity\": \"{s}\",\n", .{@tagName(check.severity)});
        try writer.writeAll("        \"message\": ");
        try jsonString(writer, check.message);
        if (check.suggestion.len > 0) {
            try writer.writeAll(",\n        \"suggestion\": ");
            try jsonString(writer, check.suggestion);
        }
        try writer.writeAll("\n      }");
    }
    if (diag.checks().len > 0) try writer.writeAll("\n    ");
    try writer.writeAll("]\n");
    try writer.writeAll("  }");
}

/// `"likely_causes"` — the state-machine analysis, emitted whenever it has
/// anything to say (no `--symptom` required).
fn writeLikelyCausesSection(writer: *std.Io.Writer, causes: anytype) !void {
    if (causes.count == 0) return;

    try writer.writeAll(",\n  \"likely_causes\": [");
    const sorted = causes.sortedByProbability();
    for (sorted[0..causes.count], 0..) |cause, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\"name\": ");
        try jsonString(writer, cause.name);
        try writer.print(", \"probability\": {d}, ", .{cause.probability});
        try writer.writeAll("\"description\": ");
        try jsonString(writer, cause.description);
        try writer.print(", \"category\": \"{s}\"", .{cause.category.toString()});
        if (cause.related_code) |code| {
            try writer.writeAll(", \"related_code\": ");
            try jsonString(writer, code);
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("\n  ");
    try writer.writeAll("]");
}

/// `"wgsl_shaders"` — reflected entry points and bindings, plus the source
/// itself under `--extract-wgsl`.
fn writeWgslSection(writer: *std.Io.Writer, shaders: anytype) !void {
    try writer.writeAll(",\n  \"wgsl_shaders\": [");
    for (shaders, 0..) |shader, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\n");
        try writer.print("      \"shader_id\": {d},\n", .{shader.shader_id});

        try writer.writeAll("      \"entry_points\": [");
        const entry_points = shader.getEntryPoints();
        for (entry_points, 0..) |ep, j| {
            if (j > 0) try writer.writeAll(",");
            try writer.writeAll("\n        {\"name\": ");
            try jsonString(writer, ep.name);
            try writer.print(", \"stage\": \"{s}\"", .{@tagName(ep.stage)});
            if (ep.stage == .compute and (ep.workgroup_size[0] > 0 or ep.workgroup_size[1] > 0 or ep.workgroup_size[2] > 0)) {
                try writer.print(", \"workgroup_size\": [{d}, {d}, {d}]", .{
                    ep.workgroup_size[0],
                    ep.workgroup_size[1],
                    ep.workgroup_size[2],
                });
            }
            try writer.writeAll("}");
        }
        if (entry_points.len > 0) try writer.writeAll("\n      ");
        try writer.writeAll("],\n");

        try writer.writeAll("      \"bindings\": [");
        const bindings = shader.getBindings();
        for (bindings, 0..) |binding, j| {
            if (j > 0) try writer.writeAll(",");
            try writer.print("\n        {{\"group\": {d}, \"binding\": {d}, \"address_space\": \"{s}\"", .{
                binding.group,
                binding.binding,
                @tagName(binding.address_space),
            });
            const type_name = binding.type_name;
            if (type_name.len > 0) {
                try writer.writeAll(", \"type\": ");
                try jsonString(writer, type_name);
            }
            try writer.writeAll("}");
        }
        if (bindings.len > 0) try writer.writeAll("\n      ");
        try writer.writeAll("]");

        if (shader.source) |src| {
            try writer.print(",\n      \"source_length\": {d}", .{src.len});
            // Long sources are summarised by length only, to keep the report
            // pipeable into a terminal.
            if (src.len <= 4096) {
                try writer.writeAll(",\n      \"source\": ");
                try jsonString(writer, src);
            }
        }
        try writer.writeAll("\n    }");
    }
    try writer.writeAll("\n  ]");
}

/// Render an error envelope as JSON to `writer` (escaped, valid-JSON guaranteed).
pub fn writeReportJsonError(writer: *std.Io.Writer, err_type: []const u8, message: []const u8) !void {
    try writer.writeAll("{\n  \"status\": \"error\",\n  \"registryVersion\": \"");
    try writer.writeAll(capabilities.REGISTRY_VERSION);
    try writer.writeAll("\",\n  \"errors\": [\n    {\"code\": \"E000\", \"type\": ");
    try jsonString(writer, err_type);
    try writer.writeAll(", \"message\": ");
    try jsonString(writer, message);
    try writer.writeAll("}\n  ]\n}\n");
}

/// Output an error envelope as JSON to stdout. Thin wrapper over `writeReportJsonError`.
pub fn outputJsonError(io: std.Io, gpa: Allocator, err_type: []const u8, message: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeReportJsonError(&aw.writer, err_type, message);
    utils.writeStdout(io, aw.writer.buffered()) catch {};
}

/// Write command summary statistics (command counts by category) to `writer`.
fn writeCommandSummary(writer: *std.Io.Writer, commands: []const CommandInfo, result: *const ValidationResult) !void {
    var resource_count: u32 = 0;
    var pass_count: u32 = 0;
    var queue_count: u32 = 0;
    var draw_count: u32 = 0;
    var compute_count: u32 = 0;

    for (commands) |cmd_info| {
        const tag: u8 = @intFromEnum(cmd_info.cmd);
        if (tag >= 0x01 and tag <= 0x0F) {
            resource_count += 1;
        } else if (tag >= 0x10 and tag <= 0x1F) {
            pass_count += 1;
            if (cmd_info.cmd == .draw or cmd_info.cmd == .draw_indexed) {
                draw_count += 1;
            } else if (cmd_info.cmd == .dispatch) {
                compute_count += 1;
            }
        } else if (tag >= 0x20 and tag <= 0x2F) {
            queue_count += 1;
        }
    }

    // Use validated counts if available
    if (result.draw_count > 0) draw_count = result.draw_count;
    if (result.dispatch_count > 0) compute_count = result.dispatch_count;

    try writer.print("      \"resources_created\": {d},\n", .{resource_count});
    try writer.print("      \"draw_calls\": {d},\n", .{draw_count});
    try writer.print("      \"compute_dispatches\": {d},\n", .{compute_count});
    try writer.print("      \"queue_operations\": {d}\n", .{queue_count});
}

/// Output validation result as human-readable text.
pub fn outputHuman(result: *const ValidationResult, opts: *const Options) !bool {
    // Header
    std.debug.print("Validating: {s}\n", .{opts.input_path});
    std.debug.print("Canvas size: {d}x{d}, Time: {d:.2}s\n\n", .{ opts.width, opts.height, opts.time });

    // Module info
    if (result.module_info) |info| {
        std.debug.print("Module Info:\n", .{});
        std.debug.print("  Format version: v{d}\n", .{info.version});
        std.debug.print("  Bytecode size: {d} bytes\n", .{info.bytecode_size});
        std.debug.print("  WGSL entries: {d}\n", .{info.wgsl_entries_count});
        std.debug.print("  Data blobs: {d}\n", .{info.data_blobs_count});
        std.debug.print("  Strings: {d}\n", .{info.strings_count});
        std.debug.print("  Uniforms: {d}\n", .{info.uniform_entries_count});
        if (info.has_executor) {
            std.debug.print("  Embedded executor: {d} bytes\n", .{info.executor_size});
        }
        if (info.has_animation) {
            std.debug.print("  Animation scenes: {d}\n", .{info.scene_count});
        }
        std.debug.print("\n", .{});
    }

    // Init commands (if verbose or phase includes init)
    if ((opts.verbose or opts.phase == .init or opts.phase == .both) and result.init_commands.len > 0) {
        std.debug.print("Initialization ({d} commands):\n", .{result.init_commands.len});
        outputHumanCommandList(result.init_commands, opts.verbose, result);
        std.debug.print("\n", .{});
    }

    // Frame commands (if verbose or phase includes frame)
    if ((opts.verbose or opts.phase == .frame or opts.phase == .both) and result.frame_commands.len > 0) {
        std.debug.print("Frame ({d} commands):\n", .{result.frame_commands.len});
        outputHumanCommandList(result.frame_commands, opts.verbose, result);
        std.debug.print("\n", .{});
    }

    // Errors
    if (result.errors.items.len > 0) {
        std.debug.print("Errors:\n", .{});
        for (result.errors.items) |err| {
            std.debug.print("  [{s}] {s}\n", .{ err.code, err.message });
        }
        std.debug.print("\n", .{});
    }

    // Warnings
    if (result.warnings.items.len > 0) {
        std.debug.print("Warnings:\n", .{});
        for (result.warnings.items) |warn| {
            std.debug.print("  [{s}] {s}\n", .{ warn.code, warn.message });
        }
        std.debug.print("\n", .{});
    }

    // Status
    const status_symbol: []const u8 = switch (result.status) {
        .ok => "OK",
        .warning => "WARNING",
        .err => "ERROR",
    };
    std.debug.print("Status: {s}\n", .{status_symbol});

    if (opts.target_count > 0) printHumanTargets(result, opts);
    return targetsRefused(result, opts);
}

fn printVerdict(prefix: []const u8, surface: capabilities.Surface, verdict: target_verdicts.TargetVerdict) void {
    const name = capabilities.surfaceName(surface);
    if (verdict.supported) {
        std.debug.print("  {s}target {s}: supported\n", .{ prefix, name });
        return;
    }
    std.debug.assert(verdict.requirement != null and verdict.message != null);
    std.debug.print("  {s}target {s}: {s} — {s}: {s}\n", .{
        prefix,
        name,
        @tagName(verdict.code),
        verdict.requirement.?,
        verdict.message.?,
    });
}

/// Human mirror of the JSON target sections. Only refused verdicts print by
/// default; `--verbose` also says which targets passed. The per-payload lines
/// are what keeps a mixed container from collapsing to one boolean.
fn printHumanTargets(result: *const ValidationResult, opts: *const Options) void {
    std.debug.print("\nTargets:\n", .{});
    if (result.payloads) |payloads| {
        for (payloads, 0..) |payload, i| {
            for (opts.targets[0..opts.target_count]) |target| {
                const verdict = target_verdicts.verdictFor(
                    target.surface,
                    payloadBits(payload),
                    payloadTaint(payload),
                );
                if (!verdict.supported or opts.verbose) {
                    var buf: [64]u8 = undefined;
                    const prefix = std.fmt.bufPrint(
                        &buf,
                        "payload {d} ({s}) ",
                        .{ i, std.mem.trim(u8, &payload.kind, " ") },
                    ) catch "payload ";
                    printVerdict(prefix, target.surface, verdict);
                }
            }
        }
        for (opts.targets[0..opts.target_count]) |target| {
            var first: ?target_verdicts.TargetVerdict = null;
            for (payloads) |payload| {
                const verdict = target_verdicts.verdictFor(
                    target.surface,
                    payloadBits(payload),
                    payloadTaint(payload),
                );
                if (!verdict.supported and first == null) first = verdict;
            }
            if (first) |verdict| {
                printVerdict("container ", target.surface, verdict);
            } else if (opts.verbose) {
                printVerdict("container ", target.surface, .{ .supported = true });
            }
        }
    } else {
        const bits = requirementsBits(result.requirements orelse &.{});
        const taint = requirementsTaint(result.requirements orelse &.{}, result.unknown);
        for (opts.targets[0..opts.target_count]) |target| {
            const verdict = target_verdicts.verdictFor(target.surface, bits, taint);
            if (!verdict.supported or opts.verbose) printVerdict("", target.surface, verdict);
        }
    }
}

/// Output human-readable command list.
fn outputHumanCommandList(commands: []const CommandInfo, verbose: bool, result: *const ValidationResult) void {
    // Count commands by category
    var resource_count: u32 = 0;
    var draw_count: u32 = 0;
    var compute_count: u32 = 0;

    for (commands) |cmd_info| {
        const tag: u8 = @intFromEnum(cmd_info.cmd);
        if (tag >= 0x01 and tag <= 0x0F) {
            resource_count += 1;
        } else if (cmd_info.cmd == .draw or cmd_info.cmd == .draw_indexed) {
            draw_count += 1;
        } else if (cmd_info.cmd == .dispatch) {
            compute_count += 1;
        }
    }

    // Use validated counts if available
    if (result.draw_count > 0) draw_count = result.draw_count;
    if (result.dispatch_count > 0) compute_count = result.dispatch_count;

    std.debug.print("  Resources: {d}, Draws: {d}, Computes: {d}\n", .{ resource_count, draw_count, compute_count });

    // If verbose, list all commands
    if (verbose) {
        for (commands) |cmd_info| {
            std.debug.print("  [{d:3}] {s}\n", .{ cmd_info.index, @tagName(cmd_info.cmd) });
        }
    }
}

// ============================================================================
// Tests
// ============================================================================
