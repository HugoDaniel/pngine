//! The verification runner (VGPU-04 Task 2).
//!
//! This is the production seam a future `pngine verify` execution uses. It
//! takes an already-validated suite and an already-loaded module, then drives
//! ONE run in suite order:
//!
//!     suite → validate → for each case: N draws → one capture
//!
//! The draws go through the REAL reference dispatcher
//! (`executor.dispatcher.Dispatcher`), not a hand-rolled loop: `execute_init`
//! once, then per draw `set_time` / `set_control` / `select_frame_pc` /
//! `execute_frame_body`. The capture is a separate host operation after the
//! case's last draw; it is never interleaved with the draws. The frame counter
//! is the dispatcher's own counter, pushed to the backend before each body so
//! the `pngine-frame-inputs` window and the ping-pong pool phase agree.
//!
//! The first device that can satisfy this seam is the deterministic MockGPU
//! (its `set_time` / `set_canvas_size` / `set_frame_counter` / `capture`
//! methods). Its results are labelled `device: "mock"`, `pixelEvidence: false`
//! everywhere they surface. Capture bytes are command/capture-contract
//! evidence, never pixels.
//!
//! Version 1 resolves each suite `uniforms` key through the artifact's declared
//! control block (`UniformTable.controlSlotByName`). A name the artifact does
//! not declare is refused (`unknown-uniform`) rather than silently ignored; a
//! draw with no `uniforms` sends no control update at all. Applying arbitrary
//! typed uniform-buffer writes is a later execution concern, not this fake
//! contract.

const std = @import("std");
const Allocator = std.mem.Allocator;

const bytecode = @import("bytecode");
const format = bytecode.format;
const executor = @import("executor");
const Dispatcher = executor.dispatcher.Dispatcher;

pub const suite = @import("suite.zig");

pub const device_label = "mock";
pub const pixel_evidence = false;

pub const Code = struct {
    pub const readback_unavailable = "readback-unavailable";
    pub const unknown_uniform = "unknown-uniform";
    pub const invalid_uniform_value = "invalid-uniform-value";
    pub const invalid_draw_time = "invalid-draw-time";
    pub const no_frame = "no-frame";
    pub const execution_failed = "execution-failed";
};

pub const ControlUpdate = struct {
    name: []const u8,
    slot: u16,
    value: f32,
};

pub const Draw = struct {
    case_index: usize,
    draw_index: usize,
    time: f32,
    frame_counter: u32,
    updates: []const ControlUpdate,
};

pub const CaptureReport = struct {
    case_index: usize,
    case_name: []const u8,
    capture: suite.Capture,
    after_draws: usize,
    /// Null on a failed readback: the report must not borrow another case's
    /// bytes, and fake bytes are never pixels.
    bytes_len: ?usize,
    sha256: ?[32]u8,
};

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
    case_index: usize,
    case_name: []const u8,
    draw_index: ?usize = null,
    capture: ?suite.Capture = null,
    after_draws: usize = 0,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrows the validated `suite.Result`'s strings; keep that Result alive
    /// for the report's lifetime.
    suite: suite.Suite,
    draws: []const Draw,
    captures: []const CaptureReport,
    failure: ?Failure,
    /// A deterministic, host-neutral text log of the run's draw/capture
    /// sequence and control updates. Two runs of the same suite through the
    /// same fake must produce identical bytes.
    command_log: []const u8,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn ok(self: *const Report) bool {
        return self.failure == null;
    }

    pub fn writeJson(self: *const Report, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"command\":\"verify\",\"device\":");
        try writeQuoted(writer, device_label);
        try writer.print(",\"pixelEvidence\":{},\"status\":", .{pixel_evidence});
        try writeQuoted(writer, if (self.ok()) "ok" else "error");

        try writer.writeAll(",\"suite\":{\"version\":");
        try writer.print("{d},\"artifact\":", .{self.suite.version});
        try writeQuoted(writer, self.suite.artifact);
        try writer.print(",\"size\":[{d},{d}],\"cases\":{d}}}", .{
            self.suite.width,
            self.suite.height,
            self.suite.case_count,
        });

        try writer.writeAll(",\"draws\":[");
        for (self.draws, 0..) |draw, i| {
            if (i != 0) try writer.writeByte(',');
            try writer.print(
                "{{\"case\":{d},\"index\":{d},\"time\":{d},\"frameCounter\":{d},\"updates\":[",
                .{ draw.case_index, draw.draw_index, draw.time, draw.frame_counter },
            );
            for (draw.updates, 0..) |update, j| {
                if (j != 0) try writer.writeByte(',');
                try writer.writeAll("{\"name\":");
                try writeQuoted(writer, update.name);
                try writer.print(",\"slot\":{d},\"value\":{d}}}", .{ update.slot, update.value });
            }
            try writer.writeAll("]}");
        }
        try writer.writeByte(']');

        try writer.writeAll(",\"captures\":[");
        for (self.captures, 0..) |capture, i| {
            if (i != 0) try writer.writeByte(',');
            try writer.writeAll("{\"case\":");
            try writer.print("{d},\"caseName\":", .{capture.case_index});
            try writeQuoted(writer, capture.case_name);
            try writer.writeAll(",\"capture\":{\"texture\":");
            try writeQuoted(writer, capture.capture.texture);
            try writer.print(",\"mipLevel\":{d},\"format\":", .{capture.capture.mip_level});
            try writeQuoted(writer, @tagName(capture.capture.format));
            try writer.print("}},\"afterDraws\":{d},\"mockBytes\":", .{capture.after_draws});
            if (capture.bytes_len) |len| {
                try writer.print("{d},\"sha256\":", .{len});
                try writeHash(writer, capture.sha256.?);
            } else {
                try writer.writeAll("null,\"sha256\":null");
            }
            try writer.writeByte('}');
        }
        try writer.writeByte(']');

        try writer.writeAll(",\"failure\":");
        if (self.failure) |failure| {
            try writer.writeAll("{\"code\":");
            try writeQuoted(writer, failure.code);
            try writer.print(",\"case\":{d},\"caseName\":", .{failure.case_index});
            try writeQuoted(writer, failure.case_name);
            if (failure.draw_index) |draw_index| {
                try writer.print(",\"draw\":{d}", .{draw_index});
            }
            if (failure.capture) |capture| {
                try writer.writeAll(",\"capture\":{\"texture\":");
                try writeQuoted(writer, capture.texture);
                try writer.print(",\"mipLevel\":{d},\"format\":", .{capture.mip_level});
                try writeQuoted(writer, @tagName(capture.format));
                try writer.writeByte('}');
            }
            try writer.print(",\"afterDraws\":{d},\"message\":", .{failure.after_draws});
            try writeQuoted(writer, failure.message);
            try writer.writeByte('}');
        } else {
            try writer.writeAll("null");
        }

        try writer.writeAll(",\"commandLog\":");
        try writeQuoted(writer, self.command_log);
        try writer.writeAll("}\n");
    }
};

fn writeQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.value(value, .{}, writer);
}

fn writeHash(writer: *std.Io.Writer, hash: [32]u8) !void {
    try writer.writeByte('"');
    for (hash) |byte| try writer.print("{x:0>2}", .{byte});
    try writer.writeByte('"');
}

pub fn run(
    gpa: Allocator,
    validated: *const suite.Result,
    module: *const format.Module,
    device: anytype,
) !Report {
    const Device = @TypeOf(device.*);
    const D = Dispatcher(Device);

    const result_suite = validated.suite orelse return error.SuiteInvalid;
    if (!validated.ok()) return error.SuiteInvalid;
    if (validated.cases.len != result_suite.case_count) return error.SuiteInvalid;
    for (validated.cases) |case_result| {
        if (!case_result.ok or case_result.case == null) return error.SuiteInvalid;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    var committed = false;
    defer if (!committed) arena.deinit();
    const a = arena.allocator();

    // The log is written AS the run happens: each draw's record is appended
    // when its frame body returns and each capture's record when the device
    // capture returns, so the log is the execution order. A summary assembled
    // afterwards (all draws, then all captures) would misstate when case 0's
    // capture happened relative to case 1's draws.
    var log: std.Io.Writer.Allocating = .init(a);
    try writeCommandLogHeader(&log.writer);

    // The dispatcher and every backend call use the CALLER's allocator: a
    // backend records calls with the same allocator the dispatcher hands it,
    // and must later free them with that allocator. The report arena is for
    // report-owned data only.
    // The init region may already emit runtime windows; give the backend the
    // suite's canvas before it runs, as the native render path does.
    device.set_canvas_size(result_suite.width, result_suite.height);
    var dispatcher = D.init(gpa, device, module);
    defer dispatcher.deinit();

    dispatcher.execute_init(gpa) catch return error.ExecutionFailed;

    var draws: std.ArrayList(Draw) = .empty;
    var captures: std.ArrayList(CaptureReport) = .empty;

    var failure_case: ?usize = null;
    var failure_draw: ?usize = null;
    var failure_capture: ?suite.Capture = null;
    var failure_code: ?[]const u8 = null;
    var failure_message: ?[]const u8 = null;
    var failure_after_draws: usize = 0;

    case_loop: for (validated.cases, 0..) |case_result, case_index| {
        const case = case_result.case.?;

        for (case.draws, 0..) |draw, draw_index| {
            if (!std.math.isFinite(draw.time) or draw.time < 0 or draw.time > std.math.floatMax(f32)) {
                failure_case = case_index;
                failure_draw = draw_index;
                failure_code = Code.invalid_draw_time;
                failure_after_draws = draw_index;
                failure_message = try std.fmt.allocPrint(
                    a,
                    "case '{s}' draw {d}: time {d} is outside the f32 range the dispatcher can run",
                    .{ case.name, draw_index, draw.time },
                );
                break :case_loop;
            }
            const time: f32 = @floatCast(draw.time);

            // Host writes land after init and before the frame body, exactly
            // as the native API does (plan §6.6). A draw with no `uniforms`
            // writes NOTHING: no default is re-applied and no previous value
            // is re-sent.
            device.set_time(time);
            dispatcher.set_time(time);
            var updates: std.ArrayList(ControlUpdate) = .empty;
            if (draw.uniforms) |uniforms| {
                if (uniforms != .object) {
                    failure_case = case_index;
                    failure_draw = draw_index;
                    failure_code = Code.invalid_uniform_value;
                    failure_after_draws = draw_index;
                    failure_message = try std.fmt.allocPrint(
                        a,
                        "case '{s}' draw {d}: uniforms must be an object",
                        .{ case.name, draw_index },
                    );
                    break :case_loop;
                }
                var it = uniforms.object.iterator();
                while (it.next()) |entry| {
                    const name = entry.key_ptr.*;
                    const slot = module.uniforms.controlSlotByName(&module.strings, name) orelse {
                        failure_case = case_index;
                        failure_draw = draw_index;
                        failure_code = Code.unknown_uniform;
                        failure_after_draws = draw_index;
                        failure_message = try std.fmt.allocPrint(
                            a,
                            "case '{s}' draw {d}: uniform '{s}' is not a control the artifact declares; no frame was run for this draw",
                            .{ case.name, draw_index, name },
                        );
                        break :case_loop;
                    };
                    const value = scalar(entry.value_ptr.*) orelse {
                        failure_case = case_index;
                        failure_draw = draw_index;
                        failure_code = Code.invalid_uniform_value;
                        failure_after_draws = draw_index;
                        failure_message = try std.fmt.allocPrint(
                            a,
                            "case '{s}' draw {d}: uniform '{s}' must be one finite number",
                            .{ case.name, draw_index, name },
                        );
                        break :case_loop;
                    };
                    if (!std.math.isFinite(value)) {
                        failure_case = case_index;
                        failure_draw = draw_index;
                        failure_code = Code.invalid_uniform_value;
                        failure_after_draws = draw_index;
                        failure_message = try std.fmt.allocPrint(
                            a,
                            "case '{s}' draw {d}: uniform '{s}' must be finite",
                            .{ case.name, draw_index, name },
                        );
                        break :case_loop;
                    }
                    dispatcher.set_control(slot, value);
                    try updates.append(a, .{ .name = name, .slot = slot, .value = value });
                }
            }

            // The counter the body is ABOUT to run at: `end_frame` advances
            // it once per executed body, so reading it after would be one
            // frame ahead of the windows the body just wrote.
            const frame_counter = dispatcher.frame_counter;
            device.set_frame_counter(frame_counter);

            const frame_pc = dispatcher.select_frame_pc(time) orelse {
                failure_case = case_index;
                failure_draw = draw_index;
                failure_code = Code.no_frame;
                failure_after_draws = draw_index;
                failure_message = try std.fmt.allocPrint(
                    a,
                    "case '{s}' draw {d}: the artifact defines no frame to run",
                    .{ case.name, draw_index },
                );
                break :case_loop;
            };
            dispatcher.pc = frame_pc;
            dispatcher.execute_frame_body(gpa) catch |err| {
                failure_case = case_index;
                failure_draw = draw_index;
                failure_code = Code.execution_failed;
                failure_after_draws = draw_index;
                failure_message = try std.fmt.allocPrint(
                    a,
                    "case '{s}' draw {d}: the dispatcher refused the frame ({s})",
                    .{ case.name, draw_index, @errorName(err) },
                );
                break :case_loop;
            };

            const draw_report: Draw = .{
                .case_index = case_index,
                .draw_index = draw_index,
                .time = time,
                .frame_counter = frame_counter,
                .updates = try updates.toOwnedSlice(a),
            };
            try draws.append(a, draw_report);
            try writeDrawLog(&log.writer, draw_report);
        }

        // The case's ONE capture point: after every declared draw, never
        // before the last one. A capture is a host operation; it does not run
        // another frame body and does not advance the counter.
        const capture = case.capture orelse return error.SuiteInvalid;
        failure_after_draws = case.draws.len;
        const bytes = device.capture(
            gpa,
            case_index,
            case.name,
            capture.texture,
            capture.mip_level,
            @intFromEnum(capture.format),
        ) catch |err| {
            failure_case = case_index;
            failure_capture = capture;
            failure_code = Code.readback_unavailable;
            failure_message = try std.fmt.allocPrint(
                a,
                "case '{s}': the map/readback failed ({s}); no pixels were read and no previous case's bytes were reused",
                .{ case.name, @errorName(err) },
            );
            const capture_report: CaptureReport = .{
                .case_index = case_index,
                .case_name = case.name,
                .capture = capture,
                .after_draws = case.draws.len,
                .bytes_len = null,
                .sha256 = null,
            };
            try captures.append(a, capture_report);
            try writeCaptureLog(&log.writer, capture_report);
            break :case_loop;
        };

        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        const capture_report: CaptureReport = .{
            .case_index = case_index,
            .case_name = case.name,
            .capture = capture,
            .after_draws = case.draws.len,
            .bytes_len = bytes.len,
            .sha256 = hash,
        };
        try captures.append(a, capture_report);
        try writeCaptureLog(&log.writer, capture_report);
        gpa.free(bytes);
    }

    const draws_slice = try draws.toOwnedSlice(a);
    const captures_slice = try captures.toOwnedSlice(a);

    const failure: ?Failure = if (failure_code) |code| .{
        .code = code,
        .message = failure_message.?,
        .case_index = failure_case.?,
        .case_name = validated.cases[failure_case.?].case.?.name,
        .draw_index = failure_draw,
        .capture = failure_capture,
        .after_draws = failure_after_draws,
    } else null;

    const command_log = try log.toOwnedSlice();
    committed = true;
    return .{
        .arena = arena,
        .suite = result_suite,
        .draws = draws_slice,
        .captures = captures_slice,
        .failure = failure,
        .command_log = command_log,
    };
}

fn scalar(value: std.json.Value) ?f32 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => null,
    };
}

fn writeCommandLogHeader(writer: *std.Io.Writer) !void {
    try writer.print("device={s} pixelEvidence={}\n", .{ device_label, pixel_evidence });
}

fn writeDrawLog(writer: *std.Io.Writer, draw: Draw) !void {
    try writer.print("draw case={d} index={d} time=0x{X:0>8} frame={d} updates={d}\n", .{
        draw.case_index,
        draw.draw_index,
        @as(u32, @bitCast(draw.time)),
        draw.frame_counter,
        draw.updates.len,
    });
    for (draw.updates) |update| {
        try writer.writeAll("  control name=");
        try std.json.Stringify.value(update.name, .{}, writer);
        try writer.print(" slot={d} value=0x{X:0>8}\n", .{
            update.slot,
            @as(u32, @bitCast(update.value)),
        });
    }
}

fn writeCaptureLog(writer: *std.Io.Writer, capture: CaptureReport) !void {
    try writer.writeAll("capture case=");
    try writer.print("{d} name=", .{capture.case_index});
    try std.json.Stringify.value(capture.case_name, .{}, writer);
    try writer.writeAll(" texture=");
    try std.json.Stringify.value(capture.capture.texture, .{}, writer);
    try writer.print(" mip={d} format={s} afterDraws={d} mockBytes=", .{
        capture.capture.mip_level,
        @tagName(capture.capture.format),
        capture.after_draws,
    });
    if (capture.bytes_len) |len| {
        try writer.print("{d} sha256=", .{len});
        for (capture.sha256.?) |byte| try writer.print("{x:0>2}", .{byte});
    } else {
        try writer.writeAll("failed");
    }
    try writer.writeByte('\n');
}
