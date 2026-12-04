//! `pngine doctor` and the dry `pngine verify` surface (VGPU-04 Task 1).
//!
//! Both commands validate a declarative verification suite and report without
//! rendering. `doctor` values a valid suite at exit 0 while its render domain
//! stays unverified; `verify` is the plan-named command and refuses the absent
//! headless backend with exit 7 instead of claiming the suite passed.
//!
//! No backend, artifact execution, golden write or pixel readback is reachable
//! from this file. The parser and report live in `src/verify/`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const suite = @import("../verify/suite.zig");
const report = @import("../verify/report.zig");
const utils = @import("utils.zig");
const arg_reader = @import("arg_reader.zig");

pub fn runDoctor(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (arg_reader.wantsHelp(args)) return arg_reader.printHelp(doctor_help);

    var suite_path: ?[]const u8 = null;
    var json = false;
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "--suite")) {
            suite_path = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            _ = arg_reader.unknownOption(arg);
            return report.exit_usage;
        } else {
            std.debug.print("Error: doctor takes no positional arguments\n\n", .{});
            std.debug.print("Usage: pngine doctor [--suite <file>] [--json]\n", .{});
            return report.exit_usage;
        }
    }

    return runDry(gpa, io, .doctor, suite_path, null, json);
}

pub fn runVerify(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (arg_reader.wantsHelp(args)) return arg_reader.printHelp(verify_help);

    var suite_path: ?[]const u8 = null;
    var artifact: ?[]const u8 = null;
    var json = false;
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "--suite")) {
            suite_path = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--update")) {
            std.debug.print(
                "Error: verify --update is not implemented in this dry slice; no golden was written.\n",
                .{},
            );
            return report.exit_usage;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            _ = arg_reader.unknownOption(arg);
            return report.exit_usage;
        } else if (artifact == null) {
            artifact = arg;
        } else {
            std.debug.print("Error: verify takes exactly one artifact argument\n\n", .{});
            std.debug.print("Usage: pngine verify <artifact> --suite <file> [--json]\n", .{});
            return report.exit_usage;
        }
    }

    if (artifact == null or suite_path == null) {
        std.debug.print("Error: verify requires an artifact and --suite <file>\n\n", .{});
        std.debug.print("Usage: pngine verify <artifact> --suite <file> [--json]\n", .{});
        return report.exit_usage;
    }

    return runDry(gpa, io, .verify, suite_path, artifact, json);
}

fn runDry(
    gpa: Allocator,
    io: std.Io,
    command: report.Command,
    suite_path: ?[]const u8,
    artifact: ?[]const u8,
    json: bool,
) !u8 {
    // `doctor` without a suite is the probe alone: the compiler command is
    // available, but no suite was supplied to validate. That is unverified,
    // not healthy.
    const path = suite_path orelse {
        return emit(gpa, io, .{
            .command = command,
            .artifact = artifact,
        }, json);
    };

    const bytes = utils.readBinaryFileBounded(gpa, io, path, suite.max_suite_bytes) catch |err| {
        if (err == error.FileTooLarge) {
            // The parser's cap is the read's cap. Report the documented
            // limit refusal as a suite finding (exit 4), not as an I/O error.
            var oversized = try suite.oversized(gpa);
            defer oversized.deinit();
            return emit(gpa, io, .{
                .command = command,
                .suite_path = path,
                .artifact = artifact,
                .result = &oversized,
            }, json);
        }
        const message = try std.fmt.allocPrint(
            gpa,
            "could not read suite '{s}' ({s})",
            .{ path, @errorName(err) },
        );
        defer gpa.free(message);
        return emitFailure(
            gpa,
            io,
            command,
            path,
            artifact,
            "suite-read-failed",
            message,
            report.exit_io,
            json,
        );
    };
    defer gpa.free(bytes);

    const dir_path = std.fs.path.dirname(path) orelse ".";
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| {
        const message = try std.fmt.allocPrint(
            gpa,
            "could not open suite directory '{s}' ({s})",
            .{ dir_path, @errorName(err) },
        );
        defer gpa.free(message);
        return emitFailure(
            gpa,
            io,
            command,
            path,
            artifact,
            "suite-directory-unreadable",
            message,
            report.exit_io,
            json,
        );
    };
    defer dir.close(io);

    var result = suite.parse(gpa, bytes, .{
        .io = io,
        .dir = dir,
        .suite_path = path,
    }) catch |err| {
        const message = try std.fmt.allocPrint(
            gpa,
            "internal suite-parser failure ({s})",
            .{@errorName(err)},
        );
        defer gpa.free(message);
        return emitFailure(
            gpa,
            io,
            command,
            path,
            artifact,
            "suite-parse-failed",
            message,
            report.exit_usage,
            json,
        );
    };
    defer result.deinit();

    // The suite is validated first: a suite failure is not a backend or
    // artifact failure, and an untouched artifact says "not attempted". Only
    // after a valid suite does the positional artifact's own read run.
    if (artifact) |artifact_path| {
        if (result.ok()) {
            _ = std.Io.Dir.cwd().statFile(io, artifact_path, .{}) catch |err| {
                const message = try std.fmt.allocPrint(
                    gpa,
                    "could not read artifact '{s}' ({s})",
                    .{ artifact_path, @errorName(err) },
                );
                defer gpa.free(message);
                return emit(gpa, io, .{
                    .command = command,
                    .suite_path = path,
                    .result = &result,
                    .artifact = artifact,
                    .failure = .{
                        .code = "artifact-read-failed",
                        .message = message,
                        .exit_code = report.exit_io,
                        .operation = .artifact,
                    },
                }, json);
            };
        }
    }

    return emit(gpa, io, .{
        .command = command,
        .suite_path = path,
        .result = &result,
        .artifact = artifact,
    }, json);
}

fn emitFailure(
    gpa: Allocator,
    io: std.Io,
    command: report.Command,
    suite_path: ?[]const u8,
    artifact: ?[]const u8,
    code: []const u8,
    message: []const u8,
    exit_code: u8,
    json: bool,
) !u8 {
    return emit(gpa, io, .{
        .command = command,
        .suite_path = suite_path,
        .artifact = artifact,
        .failure = .{ .code = code, .message = message, .exit_code = exit_code },
    }, json);
}

fn emit(gpa: Allocator, io: std.Io, rep: report.Report, json: bool) !u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    if (json) {
        try report.writeJson(rep, &output.writer);
        utils.writeStdout(io, output.writer.buffered()) catch {};
    } else {
        try report.writeHuman(rep, &output.writer);
        std.debug.print("{s}", .{output.writer.buffered()});
    }
    return report.exitCode(rep);
}

const doctor_help =
    \\pngine doctor - validate an optional verification suite and report the host's domains
    \\
    \\Usage: pngine doctor [--suite <file>] [--json]
    \\
    \\Options:
    \\  --suite <file>  Validate a versioned verification suite (JSON)
    \\  --json          Emit the structured report on stdout (human stays off)
    \\  -h, --help      Show this help
    \\
    \\Exit codes:
    \\  0  the suite is valid (or none was supplied); render stays unverified
    \\  1  invalid arguments
    \\  2  the suite file could not be read
    \\  4  the suite is invalid; its findings say why
    \\  7  a probe after backend discovery failed (adapter/device, executor,
    \\     submission, readback, cleanup); a missing backend alone stays 0
    \\
    \\Suite schema and authoring rules: docs/verify.md (version 1).
    \\
    \\This build has no runnable headless WebGPU backend. The report's render
    \\domain is therefore "unverified" with submitted=false and pixelReadback=false,
    \\and names the refusal code "headless-backend-unavailable". Compilation stays
    \\"unverified" too: no compiler runs in this slice. Suite schema and
    \\referenced-file validation is reported in its own "suite" domain. No
    \\artifact is compiled, submitted, or read back.
    \\
;

const verify_help =
    \\pngine verify - dry validation of an artifact's verification suite
    \\
    \\Usage: pngine verify <artifact> --suite <file> [--json]
    \\
    \\Options:
    \\  --suite <file>  Versioned verification suite (JSON)
    \\  --json          Emit the structured report on stdout
    \\  -h, --help      Show this help
    \\
    \\Exit codes:
    \\  1  invalid arguments (including --update, which this slice does not implement)
    \\  2  the artifact or suite could not be read
    \\  4  the suite is invalid; its findings say why
    \\  7  the suite is valid but no headless WebGPU backend is available
    \\
    \\Suite schema and authoring rules: docs/verify.md (version 1).
    \\
    \\This is the no-GPU subset. A valid suite is never reported as verified: the
    \\render domain is "unverified", submitted=false and pixelReadback=false, with
    \\the refusal code "headless-backend-unavailable". Compilation is "unverified"
    \\because no compiler ran; suite validation is its own domain. No artifact is
    \\rendered, no golden is written, and no pixels are read.
    \\
;
