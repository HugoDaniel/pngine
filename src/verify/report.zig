//! The dry doctor/verify report: exit codes and the two output shapes.
//!
//! This module is std-only and takes a parsed `suite.Result`; it never touches
//! a GPU. `writeJson` is stdout's machine shape, `writeHuman` is stderr's
//! human shape. Both are pure writer functions so tests can pin them without
//! touching the CLI's file descriptors.
//!
//! ## What the report's domains mean in this slice
//!
//! No artifact is compiled or executed here. `suite` is suite validation
//! (schema plus referenced-file checks) and is the only domain that can say
//! `valid`/`invalid`. `compilation` stays `unverified` because no compiler ran;
//! its probe is `skip` with that reason, never a borrowed suite verdict. The
//! render domain stays `unverified` with `submitted: false` and
//! `pixelReadback: false`, exactly as the plan-03 ruling permits a successful
//! doctor probe to do. The refusal code is `headless-backend-unavailable`, not
//! a pass.

const std = @import("std");
const suite = @import("suite.zig");
const shareable = @import("shareable.zig");
const probes = @import("probes.zig");

pub const Command = enum { doctor, verify };

pub const exit_ok: u8 = 0;
pub const exit_usage: u8 = 1;
pub const exit_io: u8 = 2;
pub const exit_suite_invalid: u8 = 4;
pub const exit_backend_unavailable: u8 = 7;

pub const refusal_code = probes.code_backend_unavailable;
pub const refusal_message = probes.backend_message;
pub const no_backend_prescription = probes.backend_prescription;

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
    exit_code: u8,
    /// Which operation failed; the other domains must say "not attempted"
    /// rather than borrowing this failure.
    operation: Operation = .suite,
};

pub const Operation = enum { suite, artifact };

pub const Report = struct {
    command: Command,
    suite_path: ?[]const u8 = null,
    result: ?*const suite.Result = null,
    artifact: ?[]const u8 = null,
    failure: ?Failure = null,
    /// The host observations the doctor's render probes report. The built CLI
    /// passes the no-backend default; probe tests inject the fail scenarios.
    environment: probes.Environment = .{},
};

pub fn exitCode(report: Report) u8 {
    if (report.failure) |failure| return failure.exit_code;

    if (report.result) |result| {
        if (!result.ok()) return exit_suite_invalid;
    } else if (report.command == .verify) {
        // `verify` requires a suite; `doctor` without one is the probe alone.
        return exit_usage;
    }

    // 7 is the documented "the suite is valid but the render backend cannot be
    // used" exit. A post-discovery probe failure is exactly that claim: the
    // report already says `status: "error"` / `verdict: "unhealthy"`, and CI
    // must not accept it as a pass. Backend discovery alone stays out of this
    // test: this build's documented no-backend doctor verdict is exit 0.
    if (probes.has_failure_after_discovery(report.environment)) return exit_backend_unavailable;

    // `verify` additionally refuses the deliberate no-backend environment with
    // 7; `doctor` values that same suite at exit 0 as documented.
    if (report.command == .verify and renderView(report.environment).refusal_code != null) {
        return exit_backend_unavailable;
    }

    return exit_ok;
}

fn suiteInvalid(report: Report) bool {
    return if (report.result) |result| !result.ok() else false;
}

fn isUnhealthy(report: Report) bool {
    return report.failure != null or
        suiteInvalid(report) or
        probes.has_failure_after_discovery(report.environment);
}

fn backendRefusal(report: Report) bool {
    if (report.failure != null or suiteInvalid(report)) return false;
    return report.command == .verify and renderView(report.environment).refusal_code != null;
}

/// The render domain derived from the probe observations. Keeping this in one
/// place is what stops the report from saying `submitted: true` because an
/// earlier probe passed while the submission probe never ran.
const RenderView = struct {
    status: []const u8,
    attempted: bool,
    submitted: bool,
    pixel_readback: bool,
    non_transparent: bool = false,
    refusal_code: ?[]const u8 = null,
    refusal_message: ?[]const u8 = null,
    device: ?[]const u8 = null,
    pixel_evidence: ?bool = null,
    /// Why a real `.readback = .ok` observation could not support
    /// `pixelEvidence: true`. Set only when the claim was degraded, so the
    /// report says what evidence was missing rather than silently dropping it.
    pixel_evidence_reason: ?[]const u8 = null,
    /// Raw fake-only observations. These never borrow the real `submitted` /
    /// `pixelReadback` cells: a mock run did not submit to a GPU and did not
    /// read pixels, so the report keeps those false and labels the fake facts
    /// separately.
    mock_submitted: ?bool = null,
    mock_readback: ?bool = null,
    mock_bytes: ?usize = null,
};

fn unverified(attempted: bool, submitted: bool) RenderView {
    return .{
        .status = "unverified",
        .attempted = attempted,
        .submitted = submitted,
        .pixel_readback = false,
    };
}

fn failedAt(code: []const u8, message: []const u8) RenderView {
    return .{
        .status = "fail",
        .attempted = true,
        .submitted = false,
        .pixel_readback = false,
        .refusal_code = code,
        .refusal_message = message,
    };
}

fn renderView(env: probes.Environment) RenderView {
    var view = renderViewInner(env);
    switch (env.device) {
        .absent => {
            // A successful submission/readback without a device label would be
            // an unlabelled render claim. Degrade it to unverified: a caller
            // that ran a real or fake device must say which one it was.
            if (std.mem.eql(u8, view.status, "ok") or view.pixel_readback) {
                view.status = "unverified";
                view.submitted = false;
                view.pixel_readback = false;
                view.refusal_code = null;
                view.refusal_message = null;
            }
        },
        .mock => {
            // A fake submission and a fake map are NOT a GPU submission or a
            // pixel readback (plan-03 ruling). Keep the real cells false and
            // publish the fake facts under their own labelled record.
            view.mock_submitted = view.submitted;
            view.mock_readback = view.pixel_readback;
            view.mock_bytes = env.readback_bytes;
            view.submitted = false;
            view.pixel_readback = false;
            view.device = "mock";
            view.pixel_evidence = false;
        },
        .real => {
            view.device = "real";
            view.pixel_evidence = view.pixel_readback;
            if (view.pixel_readback) {
                if (pixelEvidenceFailure(env)) |reason| {
                    // A stage that says `ok` is a claim, not evidence. The
                    // report may say pixels were read from a real backend only
                    // when the map's actual byte count and the capture's
                    // required size agree on a non-empty buffer.
                    view.status = "unverified";
                    view.pixel_readback = false;
                    view.pixel_evidence = false;
                    view.pixel_evidence_reason = reason;
                }
            }
        },
    }
    return view;
}

/// Why a real `.readback = .ok` observation is not yet pixel evidence, or
/// `null` when the mapped buffer's actual and required lengths agree on a
/// non-empty buffer. A bare stage `ok` records no bytes and cannot support
/// `pixelEvidence: true`.
fn pixelEvidenceFailure(env: probes.Environment) ?[]const u8 {
    const actual = env.readback_bytes orelse
        return "the readback stage is ok but no mapped buffer length was recorded";
    if (actual == 0) return "the readback stage is ok but the mapped buffer was empty";
    const expected = env.readback_expected_bytes orelse
        return "the readback stage is ok but no expected capture size was recorded";
    if (actual != expected) return "the mapped buffer length does not match the expected capture size";
    return null;
}

fn renderViewInner(env: probes.Environment) RenderView {
    if (env.backend == .absent) {
        return .{
            .status = "unverified",
            .attempted = false,
            .submitted = false,
            .pixel_readback = false,
            .refusal_code = probes.code_backend_unavailable,
            .refusal_message = probes.backend_message,
        };
    }
    switch (env.adapter) {
        .not_attempted => return unverified(true, false),
        .failed => return failedAt(
            probes.code_adapter_unavailable,
            "The headless WebGPU backend exposed no adapter/device for the requested policy; no frame was submitted and no pixels were read.",
        ),
        .ok => {},
    }
    switch (env.executor) {
        .not_attempted => return unverified(true, false),
        .failed => return failedAt(
            probes.code_executor_load_failed,
            "The artifact's executor could not be loaded; no frame was submitted and no pixels were read.",
        ),
        .ok => {},
    }
    switch (env.submission) {
        .not_attempted => return unverified(true, false),
        .failed => return failedAt(
            probes.code_submission_failed,
            "The queue reported an error for the submitted frame; no pixels were read.",
        ),
        .ok => {},
    }
    switch (env.readback) {
        .not_attempted => return unverified(true, true),
        .failed => return .{
            .status = "fail",
            .attempted = true,
            .submitted = true,
            .pixel_readback = false,
            .refusal_code = probes.code_readback_unavailable,
            .refusal_message = "The map/readback failed; no pixels were read and no previous capture may be substituted.",
        },
        .ok => {},
    }
    return .{
        .status = "ok",
        .attempted = true,
        .submitted = true,
        .pixel_readback = true,
    };
}

fn writeQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.value(value, .{}, writer);
}

fn writeQuotedText(writer: *std.Io.Writer, value: []const u8) !void {
    try shareable.writeJsonText(writer, value);
}

fn writeQuotedPath(writer: *std.Io.Writer, value: []const u8) !void {
    try shareable.writeJsonPath(writer, value);
}

fn writeCase(writer: *std.Io.Writer, case_name: ?[]const u8) !void {
    if (case_name) |name| {
        try writeQuoted(writer, name);
    } else {
        try writer.writeAll("null");
    }
}

fn writeFindings(writer: *std.Io.Writer, report: Report) !void {
    try writer.writeAll("[");
    var first = true;
    if (report.result) |result| {
        for (result.findings) |finding| {
            if (!first) try writer.writeByte(',');
            first = false;
            try writer.writeAll("{\"code\":");
            try writeQuoted(writer, suite.codeName(finding.code));
            try writer.writeAll(",\"case\":");
            try writeCase(writer, finding.case_name);
            try writer.writeAll(",\"field\":");
            try writeQuoted(writer, finding.field);
            try writer.writeAll(",\"path\":");
            try writeQuoted(writer, finding.path);
            try writer.writeAll(",\"message\":");
            try writeQuotedText(writer, finding.message);
            try writer.writeByte('}');
        }
    }
    try writer.writeAll("]");
}

fn writeError(writer: *std.Io.Writer, code: []const u8, operation: []const u8, message: []const u8) !void {
    try writer.writeAll(",\"error\":{\"code\":");
    try writeQuoted(writer, code);
    try writer.writeAll(",\"surface\":\"cli\",\"operation\":");
    try writeQuoted(writer, operation);
    try writer.writeAll(",\"capability\":\"real-render\",\"message\":");
    try writeQuotedText(writer, message);
    try writer.writeByte('}');
}

pub const compilation_evidence = "no compiler ran; suite validation is reported in the suite domain";

fn compilationStatus(_: Report) []const u8 {
    // Nothing in this dry slice invokes a compiler, so there is no compiler
    // health to claim. A future real compiler probe replaces this from evidence.
    return "unverified";
}

fn suiteStatus(report: Report) []const u8 {
    if (report.result) |result| return if (result.ok()) "valid" else "invalid";
    if (report.failure) |failure| return switch (failure.operation) {
        .suite => "unavailable",
        .artifact => "not-attempted",
    };
    return "absent";
}

const Probe = struct {
    status: []const u8,
    evidence: []const u8,
};

fn suiteProbe(report: Report) Probe {
    if (report.result) |result| {
        return if (result.ok())
            .{ .status = "ok", .evidence = "suite schema and referenced files validated" }
        else
            .{ .status = "fail", .evidence = "suite has findings" };
    }
    if (report.failure) |failure| {
        return switch (failure.operation) {
            .suite => .{ .status = "fail", .evidence = "suite could not be read" },
            .artifact => .{ .status = "skip", .evidence = "not attempted: the artifact could not be read" },
        };
    }
    return .{ .status = "skip", .evidence = "no suite supplied" };
}

fn artifactProbe(report: Report) Probe {
    if (report.artifact == null) return .{ .status = "skip", .evidence = "no artifact supplied" };
    if (report.failure) |failure| {
        if (failure.operation == .artifact) {
            return .{ .status = "fail", .evidence = failure.message };
        }
    }
    if (report.result) |result| {
        return if (result.ok())
            .{ .status = "ok", .evidence = "artifact was found" }
        else
            .{ .status = "skip", .evidence = "not attempted: the suite is invalid" };
    }
    if (report.failure != null) {
        return .{ .status = "skip", .evidence = "not attempted: the suite could not be read" };
    }
    return .{ .status = "skip", .evidence = "not attempted" };
}

fn writeProbe(
    writer: *std.Io.Writer,
    id: []const u8,
    status: []const u8,
    evidence: []const u8,
    detail: []const u8,
    code: ?[]const u8,
    prescription: ?[]const u8,
) !void {
    try writer.writeAll("{\"id\":");
    try writeQuoted(writer, id);
    try writer.writeAll(",\"status\":");
    try writeQuoted(writer, status);
    try writer.writeAll(",\"evidence\":");
    try writeQuotedText(writer, evidence);
    if (detail.len > 0) {
        try writer.writeAll(",\"detail\":");
        try writeQuotedText(writer, detail);
    }
    if (code) |value| {
        try writer.writeAll(",\"code\":");
        try writeQuoted(writer, value);
    }
    if (prescription) |text| {
        try writer.writeAll(",\"prescription\":");
        try writeQuotedText(writer, text);
    }
    try writer.writeByte('}');
}

pub fn writeJson(report: Report, writer: *std.Io.Writer) !void {
    try writer.writeAll("{\"command\":");
    try writeQuoted(writer, @tagName(report.command));
    try writer.writeAll(",\"status\":");
    const errored = report.failure != null or
        suiteInvalid(report) or
        backendRefusal(report) or
        probes.has_failure_after_discovery(report.environment);
    try writeQuoted(writer, if (errored) "error" else "ok");
    try writer.writeAll(",\"verdict\":");
    try writeQuoted(writer, verdict(report));

    try writer.writeAll(",\"suite\":");
    if (report.suite_path) |path| {
        try writer.writeAll("{\"path\":");
        try writeQuotedPath(writer, path);
        try writer.writeAll(",\"status\":");
        try writeQuoted(writer, suiteStatus(report));
        if (report.result) |result| {
            try writer.print(",\"version\":{d},\"artifact\":", .{if (result.suite) |value| value.version else 0});
            if (result.suite) |value| {
                try writeQuotedPath(writer, value.artifact);
                try writer.print(",\"size\":[{d},{d}],\"cases\":{d}", .{
                    value.width,
                    value.height,
                    value.case_count,
                });
            } else {
                try writer.writeAll("null,\"size\":null,\"cases\":0");
            }
        }
        try writer.writeByte('}');
    } else {
        try writer.writeAll("null");
    }

    if (report.artifact) |artifact| {
        try writer.writeAll(",\"artifact\":");
        try writeQuotedPath(writer, artifact);
    }

    try writer.writeAll(",\"compilation\":{\"status\":");
    try writeQuoted(writer, compilationStatus(report));
    try writer.writeAll(",\"evidence\":");
    try writeQuoted(writer, compilation_evidence);
    try writer.writeAll("}");

    const view = renderView(report.environment);
    try writer.writeAll(",\"render\":{\"status\":");
    try writeQuoted(writer, view.status);
    try writer.print(",\"attempted\":{},\"submitted\":{},\"pixelReadback\":{},\"nonTransparent\":{}", .{
        view.attempted,
        view.submitted,
        view.pixel_readback,
        view.non_transparent,
    });
    if (view.device) |device| {
        try writer.writeAll(",\"device\":");
        try writeQuoted(writer, device);
        try writer.print(",\"pixelEvidence\":{}", .{view.pixel_evidence orelse false});
        if (view.pixel_evidence_reason) |reason| {
            try writer.writeAll(",\"pixelEvidenceReason\":");
            try writeQuotedText(writer, reason);
        }
    }
    if (view.mock_submitted) |mock_submitted| {
        try writer.print(",\"mockEvidence\":{{\"submitted\":{},\"pixelReadback\":{},\"bytes\":", .{
            mock_submitted,
            view.mock_readback orelse false,
        });
        if (view.mock_bytes) |bytes| {
            try writer.print("{d}", .{bytes});
        } else {
            try writer.writeAll("null");
        }
        try writer.writeByte('}');
    }
    if (view.refusal_code) |code| {
        try writer.writeAll(",\"refusal\":{\"code\":");
        try writeQuoted(writer, code);
        if (view.refusal_message) |message| {
            try writer.writeAll(",\"message\":");
            try writeQuotedText(writer, message);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte('}');

    try writer.writeAll(",\"probes\":[");
    const artifact_state = artifactProbe(report);
    try writeProbe(writer, "artifact", artifact_state.status, artifact_state.evidence, "", null, null);
    try writer.writeByte(',');
    const suite_state = suiteProbe(report);
    try writeProbe(writer, "suite", suite_state.status, suite_state.evidence, "", null, null);
    try writer.writeByte(',');
    // No compiler ran, so the probe is skipped with the reason rather than
    // reporting a suite verdict as compilation health.
    try writeProbe(writer, "compilation", "skip", compilation_evidence, "", null, null);
    for (probes.run(report.environment)) |probe| {
        try writer.writeByte(',');
        try writeProbe(
            writer,
            probes.idName(probe.id),
            @tagName(probe.status),
            probe.evidence,
            probe.detail,
            probe.code,
            probe.prescription,
        );
    }
    try writer.writeByte(']');

    try writer.writeAll(",\"findings\":");
    try writeFindings(writer, report);

    if (report.failure) |failure| {
        try writeError(writer, failure.code, @tagName(report.command), failure.message);
    } else if (suiteInvalid(report)) {
        var message_buf: [128]u8 = undefined;
        const count = report.result.?.findings.len;
        const message = try std.fmt.bufPrint(
            &message_buf,
            "The verification suite has {d} error(s); no frame was submitted and no pixels were read.",
            .{count},
        );
        try writeError(writer, "verification-suite-invalid", @tagName(report.command), message);
    } else if (backendRefusal(report)) {
        const failure_view = renderView(report.environment);
        try writeError(
            writer,
            failure_view.refusal_code.?,
            @tagName(report.command),
            failure_view.refusal_message orelse
                "No installed, runnable headless WebGPU backend is available; the suite was validated but no frame was submitted and no pixels were read.",
        );
    } else if (probes.firstFailureAfterDiscovery(report.environment)) |probe| {
        try writeError(writer, probe.code.?, @tagName(report.command), probe.evidence);
    }

    try writer.writeAll("}\n");
}

fn verdict(report: Report) []const u8 {
    if (isUnhealthy(report)) return "unhealthy";
    // Plan 04: a healthy doctor verdict requires one REAL render and a
    // successful real readback with a mapped buffer of the expected size. A
    // complete fake probe chain is contract evidence, not a healthy host; an
    // `ok` readback stage with no byte evidence is not a pixel claim either.
    if (probes.all_ok(report.environment) and
        (renderView(report.environment).pixel_evidence orelse false))
    {
        return "healthy";
    }
    return "unverified";
}

fn writeHumanFindings(writer: *std.Io.Writer, findings: []const suite.Finding) !void {
    for (findings) |finding| {
        try writer.print("  {s} (", .{suite.codeName(finding.code)});
        if (finding.case_name) |name| {
            try writer.print("case '{s}'", .{name});
        } else {
            try writer.writeAll("suite");
        }
        try writer.print(", field '{s}') [{s}]: ", .{
            finding.field,
            finding.path,
        });
        try shareable.writeText(writer, finding.message);
        try writer.writeByte('\n');
    }
}

/// Every failed probe, in `probes.run` order (the same order the JSON array
/// uses): the id, status, code, evidence, environment detail and prescription
/// a reader needs to act without parsing the machine report.
fn writeHumanProbeFailures(
    writer: *std.Io.Writer,
    command: Command,
    environment: probes.Environment,
) !void {
    const prefix = @tagName(command);
    for (probes.run(environment)) |probe| {
        if (probe.status != .fail) continue;
        try writer.print("{s}: probe {s}: fail", .{ prefix, probes.idName(probe.id) });
        if (probe.code) |code| {
            try writer.print(" - {s}", .{code});
        }
        try writer.writeByte('\n');
        try writer.print("{s}:   evidence: ", .{prefix});
        try shareable.writeText(writer, probe.evidence);
        try writer.writeByte('\n');
        if (probe.detail.len != 0) {
            try writer.print("{s}:   detail: ", .{prefix});
            try shareable.writeText(writer, probe.detail);
            try writer.writeByte('\n');
        }
        if (probe.prescription) |prescription| {
            try writer.print("{s}:   prescription: ", .{prefix});
            try shareable.writeText(writer, prescription);
            try writer.writeByte('\n');
        }
    }
}

pub fn writeHuman(report: Report, writer: *std.Io.Writer) !void {
    switch (report.command) {
        .doctor => {
            if (report.suite_path) |path| {
                if (report.result) |result| {
                    try writer.writeAll("doctor: suite '");
                    try shareable.writePath(writer, path);
                    try writer.print(
                        "' {s} (schema version {d}, {d} cases, {d} finding(s))\n",
                        .{
                            if (result.ok()) "valid" else "INVALID",
                            if (result.suite) |value| value.version else 0,
                            if (result.suite) |value| value.case_count else 0,
                            result.findings.len,
                        },
                    );
                    try writeHumanFindings(writer, result.findings);
                } else if (report.failure) |failure| {
                    try writer.writeAll("doctor: suite '");
                    try shareable.writePath(writer, path);
                    try writer.writeAll("' could not be read: ");
                    try shareable.writeText(writer, failure.message);
                    try writer.writeByte('\n');
                }
            } else {
                try writer.writeAll("doctor: no suite supplied\n");
            }
            try writer.print("doctor: compilation: {s} - {s}\n", .{ compilationStatus(report), compilation_evidence });
            const view = renderView(report.environment);
            try writer.print("doctor: render: {s}", .{view.status});
            if (view.refusal_code) |code| {
                try writer.print(" - {s}", .{code});
            }
            if (view.device) |device| {
                try writer.print(" (device: {s}, pixelEvidence: {})", .{ device, view.pixel_evidence orelse false });
                if (view.pixel_evidence_reason) |reason| {
                    try writer.writeAll("; ");
                    try shareable.writeText(writer, reason);
                }
            }
            if (view.refusal_message) |message| {
                try writer.writeAll("; ");
                try shareable.writeText(writer, message);
            }
            try writer.writeByte('\n');
            try writeHumanProbeFailures(writer, .doctor, report.environment);
            try writer.print("doctor: verdict: {s}\n", .{verdict(report)});
            if (report.failure) |failure| {
                try writer.print("doctor: error: {s}: ", .{failure.code});
                try shareable.writeText(writer, failure.message);
                try writer.writeByte('\n');
            }
        },
        .verify => {
            // The early exits below describe the suite/artifact lines. They
            // must never suppress the probe block: the JSON report records
            // every failed probe whatever else failed, and the human report
            // has to name the same failures.
            var render_reached = true;
            if (report.result) |result| {
                try writer.writeAll("verify: suite '");
                try shareable.writePath(writer, report.suite_path orelse "verify.json");
                try writer.print(
                    "' {s} (schema version {d}, {d} cases, {d} finding(s))\n",
                    .{
                        if (result.ok()) "valid" else "INVALID",
                        if (result.suite) |value| value.version else 0,
                        if (result.suite) |value| value.case_count else 0,
                        result.findings.len,
                    },
                );
                try writeHumanFindings(writer, result.findings);
                if (!result.ok()) {
                    try writer.print(
                        "verify: not run: the suite has {d} error(s); no frame was submitted\n",
                        .{result.findings.len},
                    );
                    render_reached = false;
                }
            }
            if (report.failure) |failure| {
                try writer.print("verify: {s}: ", .{failure.code});
                try shareable.writeText(writer, failure.message);
                try writer.writeByte('\n');
                if (failure.operation == .artifact) {
                    try writer.writeAll("verify: artifact: not read; no frame was submitted\n");
                }
                try writer.writeAll("verify: no frame was submitted and no pixels were read\n");
                render_reached = false;
            }
            const view = renderView(report.environment);
            if (render_reached) {
                try writer.print("verify: render: {s}", .{view.status});
                if (view.refusal_code) |code| {
                    try writer.print(" - {s}", .{code});
                }
                if (view.device) |device| {
                    try writer.print(" (device: {s}, pixelEvidence: {})", .{ device, view.pixel_evidence orelse false });
                    if (view.pixel_evidence_reason) |reason| {
                        try writer.writeAll("; ");
                        try shareable.writeText(writer, reason);
                    }
                }
                if (view.refusal_message) |message| {
                    try writer.writeAll("; ");
                    try shareable.writeText(writer, message);
                }
                try writer.writeByte('\n');
            }
            try writeHumanProbeFailures(writer, .verify, report.environment);
            if (render_reached) {
                if (view.pixel_evidence orelse false) {
                    try writer.writeAll("verify: pixels were read from the real backend\n");
                } else {
                    try writer.writeAll("verify: not verified; no real pixels were read\n");
                }
            }
        },
    }
}
