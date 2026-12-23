//! Inspect command: bytecode-level inspection via MockGPU and optional WAMR deep analysis.
//!
//! ## Usage
//! ```
//! pngine inspect shader.sjon                       # MockGPU summary (default)
//! pngine inspect shader.sjon --verbose             # Full GPU call trace
//! pngine inspect shader.sjon --deep --json         # WAMR deep analysis with JSON
//! pngine inspect shader.sjon --symptom black       # Diagnose symptom (auto-enables deep)
//! ```
//!
//! ## Design
//! Default mode runs MockGPU dispatch for a fast summary of GPU calls, entry points,
//! and buffer usage. Deep mode (--deep or auto-enabled by --json, --symptom, --phase,
//! --frames, --extract-wgsl) uses WAMR for full runtime validation with state machine
//! analysis. `--json` always emits the structured deep report to stdout.
//!
//! ## Module Organization
//!
//! - `inspect/types.zig` - Shared types (Options, ValidationResult, etc.)
//! - `inspect/args.zig` - CLI argument parsing (deep mode flags)
//! - `inspect/loader.zig` - Bytecode loading from various formats
//! - `inspect/executor.zig` - WASM execution and validation
//! - `inspect/output.zig` - JSON and human-readable output
//! - `inspect/wamr.zig` - WAMR runtime wrapper
//! - `inspect/cmd_validator.zig` - Command buffer state machine
//! - `inspect/symptom_diagnosis.zig` - Symptom-based diagnosis

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const format = pngine.format;
const mock_gpu = pngine.mock_gpu;
const MockGPU = mock_gpu.MockGPU;
const Call = mock_gpu.Call;
const Dispatcher = pngine.Dispatcher;
const DescriptorEncoder = pngine.DescriptorEncoder;
const utils = @import("utils.zig");
const stdio = @import("stdio.zig");
const arg_reader = @import("arg_reader.zig");
const control_args = @import("control_args.zig");
const capabilities = pngine.capabilities;
const target_verdicts = @import("target_verdicts.zig");

// Deep mode submodules (pub for test access via module import)
pub const types = @import("inspect/types.zig");
const args_mod = @import("inspect/args.zig");
pub const loader = @import("inspect/loader.zig");
pub const executor = @import("inspect/executor.zig");
const output = @import("inspect/output.zig");
pub const wgsl_reflect = @import("inspect/wgsl_reflect.zig");

// Re-export types for external use
pub const Phase = types.Phase;
pub const Symptom = types.Symptom;
pub const DeepOptions = types.Options;
pub const ValidationResult = types.ValidationResult;

/// Execute the inspect command.
///
/// Pre-condition: args is the slice after "inspect" command.
/// Post-condition: Returns exit code (0 = success, non-zero = error).
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    std.debug.assert(args.len <= 1024);

    // Parse arguments
    var opts = InspectOptions{};
    var deep_opts = DeepOptions.init();

    const parse_result = parseInspectArgs(args, &opts, &deep_opts);
    if (parse_result == 255) return 0; // Help was shown
    if (parse_result != 0) return parse_result;

    if (opts.input.len == 0) {
        std.debug.print("Error: no input file specified\n\n", .{});
        printHelp();
        return 1;
    }

    // Auto-enable deep mode for flags that require WAMR. `--json` is included so
    // the structured report has a single owner (the deep-mode writeReportJson);
    // the fast MockGPU summary is human-only.
    const deep = opts.deep or opts.json_output or deep_opts.symptom != .none or
        deep_opts.phase != .both or deep_opts.extract_wgsl or
        deep_opts.frame_indices.len > 1 or deep_opts.target_count > 0;

    if (deep) {
        return runDeep(gpa, io, opts, &deep_opts, args);
    }

    return runMockGpu(gpa, io, opts, deep_opts.time);
}

/// Command options parsed from arguments.
const InspectOptions = struct {
    input: []const u8 = "",
    verbose: bool = false,
    deep: bool = false,
    json_output: bool = false,
    strict: bool = false,
    quiet: bool = false,
    /// Repeatable `--control name=value` (plan §6.3). Resolved against the
    /// payload's public name block before any output, on every path.
    controls: control_args.List = .{},
};

// ============================================================================
// Default mode: MockGPU inspection (fast)
// ============================================================================

fn runMockGpu(gpa: Allocator, io: std.Io, opts: InspectOptions, time: f32) !u8 {
    // Load or compile bytecode (shared format dispatcher)
    const bytecode = loader.loadBytecode(gpa, io, opts.input) catch |err| {
        return handleLoadError(err, opts.input);
    };
    defer gpa.free(bytecode);

    // Validate and deserialize
    var module = validateAndDeserialize(gpa, bytecode) catch |err| {
        return handleDeserializeError(err);
    };
    defer module.deinit(gpa);

    // Execute with MockGPU to validate bytecode
    var gpu: MockGPU = .empty;
    defer gpu.deinit(gpa);

    var dispatcher = Dispatcher(MockGPU).init(gpa, &gpu, &module);
    defer dispatcher.deinit();

    // Resolve `--control` BEFORE anything is printed (plan §6.3): an unknown
    // name, or a slot the payload never declares, must not leave a partial
    // report on the terminal. The name comes from the library's public
    // control-name block — the CLI keeps no private copy of the list.
    var resolved_controls: control_args.ResolvedList = .{};
    if (control_args.resolve(&module, &opts.controls, &resolved_controls)) |unknown| {
        control_args.printUnknown(&module, unknown);
        return 1;
    }

    // The declaration phase loads the authored defaults, which the listing
    // below prints; `execute_init` runs it again on the split execution path.
    dispatcher.scan_control_declarations() catch |err| {
        std.debug.print("Error: execution failed: {}\n", .{err});
        return 5;
    };

    // Print module info (skip in verbose mode - we'll show call trace instead)
    if (!opts.verbose) {
        printModuleInfo(stdio.displayName(opts.input), &module);
    }
    printControls(&dispatcher, &module);

    // `--verbose` records every guard the reference dispatcher evaluates.
    // The hook is debug-only and never exists in the browser executor; a
    // release build prunes the reporter at the call site (see guard_trace).
    const previous_observer = pngine.dispatcher.guard_trace.observer;
    defer pngine.dispatcher.guard_trace.observer = previous_observer;
    if (opts.verbose) {
        if (comptime pngine.dispatcher.guard_trace.enabled) {
            pngine.dispatcher.guard_trace.observer = printGuardTrace;
        }
    }

    // The split path is the contract order (§5, §6.6): init first, then the
    // frame's time and the host's controls, then the frame bodies.
    dispatcher.execute_init(gpa) catch |err| {
        std.debug.print("\nExecution error: {}\n", .{err});
        return 5;
    };
    dispatcher.set_time(time);
    if (!control_args.applyToDispatcher(&dispatcher, resolved_controls.slice())) return 1;
    dispatcher.execute_from_pc(gpa) catch |err| {
        std.debug.print("\nExecution error: {}\n", .{err});
        return 5;
    };

    // Print execution summary and validate
    const calls = gpu.get_calls();

    // Verbose mode: print each GPU call with [GPU] prefix
    if (opts.verbose) {
        printVerboseTrace(calls);
    }

    return printExecutionSummary(calls, &module, gpu.pass_state_violations, opts.verbose, opts.strict);
}

/// Print the controls the document declares, in slot (declaration) order, with
/// the authored defaults the declaration phase read. A document with no
/// controls prints nothing at all — no empty heading.
fn printControls(dispatcher: *const Dispatcher(MockGPU), module: *const format.Module) void {
    const count = dispatcher.declaredControlCount();
    if (count == 0) return;

    std.debug.print("Controls:\n", .{});
    var slot: u32 = 1;
    while (slot <= count) : (slot += 1) {
        const name = module.uniforms.controlNameBySlot(&module.strings, @intCast(slot)) orelse "<unnamed>";
        // The declaration phase loaded every declared slot, so the default is
        // present; 0 keeps the print total if a hostile payload skipped one.
        const default = dispatcher.controlDefault(@intCast(slot)) orelse 0;
        std.debug.print("  {s} = {d}\n", .{ name, default });
    }
    std.debug.print("\n", .{});
}

/// The author-facing spelling of a comparison tag (`at_least` → `at-least`),
/// so the trace reads like the document's own keys.
fn comparisonName(comparison: pngine.opcodes.ControlComparison) []const u8 {
    return switch (comparison) {
        .is => "is",
        .is_not => "is-not",
        .below => "below",
        .above => "above",
        .at_least => "at-least",
        .at_most => "at-most",
        _ => "unknown",
    };
}

/// One line per guard the reference dispatcher evaluated (`inspect --verbose`).
/// The fields are the plan's four: control, comparison, constant, outcome; the
/// current value and frame are included because they are what makes a trace
/// readable, and "skip" is printed for a FALSE comparison (the arm that did not
/// run is the one being debugged).
fn printGuardTrace(event: pngine.dispatcher.guard_trace.Event) void {
    std.debug.print(
        "[guard] frame {d}: {s} {s} {d} (value {d}) -> {s}\n",
        .{
            event.frame,
            event.name,
            comparisonName(event.comparison),
            event.constant,
            event.value,
            if (event.holds) "run" else "skip",
        },
    );
}

// ============================================================================
// Deep mode: WAMR runtime validation
// ============================================================================

fn runDeep(gpa: Allocator, io: std.Io, opts: InspectOptions, deep_opts: *DeepOptions, args: []const []const u8) !u8 {
    // Copy shared flags into deep opts
    deep_opts.input_path = opts.input;
    deep_opts.json_output = opts.json_output;
    deep_opts.verbose = opts.verbose;
    deep_opts.strict = opts.strict;
    deep_opts.quiet = opts.quiet;

    // Parse --frames argument (needs allocator, so done after arg parsing)
    var owned_frame_indices: ?[]u32 = null;
    defer if (owned_frame_indices) |fi| gpa.free(fi);

    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--frames") and i + 1 < args.len) {
            owned_frame_indices = args_mod.parseFrameIndices(gpa, args[i + 1]) catch |err| {
                std.debug.print("Error: invalid --frames format: {s}\n", .{@errorName(err)});
                return 1;
            };
            deep_opts.frame_indices = owned_frame_indices.?;
            break;
        }
    }

    // Pre-condition: valid options after parsing
    std.debug.assert(deep_opts.input_path.len > 0);
    std.debug.assert(deep_opts.width > 0 and deep_opts.height > 0);
    std.debug.assert(deep_opts.frame_indices.len > 0);

    // Load and compile source to bytecode. A PNG also yields every payload it
    // carries, so a multi-payload container can report each payload's
    // requirements rather than only the first PNGB chunk.
    var loaded = loader.load(gpa, io, deep_opts.input_path) catch |err| {
        if (deep_opts.json_output) {
            try output.outputJsonError(io, gpa, "compile_error", @errorName(err));
        } else {
            std.debug.print("Error: failed to load '{s}': {s}\n", .{ stdio.displayName(deep_opts.input_path), @errorName(err) });
        }
        return 3;
    };
    defer loaded.deinit(gpa);
    const bytecode = loaded.bytecode;

    // Resolve `--control` against the payload's public name block BEFORE the
    // deep run prints anything (plan §6.3). The WAMR executor only ever sees
    // slots, so this is the one place the CLI turns a name into one; the
    // same lookup feeds the reference-dispatcher paths. With no flag there is
    // nothing to resolve, and deep's existing report path is untouched.
    if (opts.controls.len > 0) {
        var deep_module = format.deserialize(gpa, bytecode) catch |err| {
            std.debug.print("Error: failed to deserialize bytecode: {}\n", .{err});
            return 3;
        };
        defer deep_module.deinit(gpa);

        var resolved_controls: control_args.ResolvedList = .{};
        if (control_args.resolve(&deep_module, &opts.controls, &resolved_controls)) |unknown| {
            control_args.printUnknown(&deep_module, unknown);
            return 1;
        }
        deep_opts.controls = resolved_controls;
    }

    // Run validation
    var result = ValidationResult.init();
    defer result.deinit(gpa);

    executor.validateBytecode(gpa, bytecode, &result, deep_opts, loaded.payloads) catch |err| {
        if (deep_opts.json_output) {
            try output.outputJsonError(io, gpa, "validation_error", @errorName(err));
        } else {
            std.debug.print("Error: validation failed: {s}\n", .{@errorName(err)});
        }
        return 3;
    };

    // Output results. The writer returns whether a requested target refused:
    // a target refusal is a failed check even when the document itself is
    // `status: "ok"` (the same separation `validate --target` keeps).
    const target_failed = if (deep_opts.json_output)
        try output.outputJson(io, gpa, &result, deep_opts)
    else
        try output.outputHuman(&result, deep_opts);

    // Return exit code based on result
    if (result.status == .err) return 1;
    if (result.status == .warning and deep_opts.strict) return 1;
    if (target_failed) return 1;
    return 0;
}

// ============================================================================
// Argument parsing
// ============================================================================

fn parseInspectArgs(args: []const []const u8, opts: *InspectOptions, deep_opts: *DeepOptions) u8 {
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printHelp();
            return 255;
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            opts.verbose = true;
            deep_opts.phase = .both;
        } else if (std.mem.eql(u8, arg, "--deep")) {
            opts.deep = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json_output = true;
        } else if (std.mem.eql(u8, arg, "--strict")) {
            opts.strict = true;
        } else if (std.mem.eql(u8, arg, "--target")) {
            const name = reader.value() catch return arg_reader.missingValue("--target");
            const surface = capabilities.surfaceFromName(name) orelse
                return target_verdicts.printUnknownTarget(name);
            std.debug.assert(deep_opts.target_count < deep_opts.targets.len);
            deep_opts.targets[deep_opts.target_count] = .{ .surface = surface };
            deep_opts.target_count += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            opts.quiet = true;
        } else if (std.mem.eql(u8, arg, "--phase")) {
            const phase_str = reader.value() catch return arg_reader.missingValue(arg);
            deep_opts.phase = args_mod.parsePhase(phase_str) orelse {
                std.debug.print("Error: invalid phase '{s}' (use init, frame, or both)\n", .{phase_str});
                return 1;
            };
        } else if (std.mem.eql(u8, arg, "--frames")) {
            // Value validated here; indices are parsed in runDeep() (needs allocator).
            _ = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--symptom")) {
            const symptom_str = reader.value() catch return arg_reader.missingValue(arg);
            deep_opts.symptom = args_mod.parseSymptom(symptom_str);
        } else if (std.mem.eql(u8, arg, "--time") or std.mem.eql(u8, arg, "-t")) {
            const time_str = reader.value() catch return arg_reader.missingValue(arg);
            deep_opts.time = std.fmt.parseFloat(f32, time_str) catch {
                std.debug.print("Error: invalid time value\n", .{});
                return 1;
            };
        } else if (std.mem.eql(u8, arg, "--control")) {
            const control_str = reader.value() catch return arg_reader.missingValue(arg);
            if (!control_args.addFlag(control_str, &opts.controls)) return 1;
        } else if (std.mem.eql(u8, arg, "--time-step")) {
            const step_str = reader.value() catch return arg_reader.missingValue(arg);
            deep_opts.time_step = std.fmt.parseFloat(f32, step_str) catch {
                std.debug.print("Error: invalid time-step value\n", .{});
                return 1;
            };
        } else if (std.mem.eql(u8, arg, "--size") or std.mem.eql(u8, arg, "-s")) {
            const size_str = reader.value() catch return arg_reader.missingValue(arg);
            const size = args_mod.parseSize(size_str) orelse {
                std.debug.print("Error: invalid size format (use WxH)\n", .{});
                return 1;
            };
            deep_opts.width = size[0];
            deep_opts.height = size[1];
        } else if (std.mem.eql(u8, arg, "--extract-wgsl")) {
            deep_opts.extract_wgsl = true;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            return arg_reader.unknownOption(arg);
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }

    if (reader.positional) |p| opts.input = p;
    return 0;
}

// ============================================================================
// Help
// ============================================================================

fn printHelp() void {
    std.debug.print(
        \\PNGine Inspect - Bytecode inspection and runtime analysis
        \\
        \\Usage: pngine inspect <input> [options]
        \\
        \\Default mode (MockGPU):
        \\  -v, --verbose          Full GPU call trace (like browser debug mode)
        \\  --json                 Output JSON
        \\  -t, --time <seconds>   Seed the time control (slot 0) before the frames
        \\  --control <name=value> Set a declared control (repeatable)
        \\  --strict               Exit code 1 on warnings (for CI)
        \\  -q, --quiet            Only output errors
        \\
        \\Deep mode (WAMR runtime analysis):
        \\  --deep                 Enable WAMR execution (auto-enabled by flags below)
        \\  --phase <phase>        Show specific phase: init, frame, or both
        \\  --frames <list>        Test multiple frames (e.g., 0,1,10,60)
        \\  --symptom <desc>       Focus diagnosis: black, colors, blend, flicker, geometry
        \\  --time, -t <seconds>   Base time for frame 0 (default: 0.0)
        \\  --control <name=value> Write a declared control after init, before frames (repeatable)
        \\  --time-step <seconds>  Time between frames (default: 1/60)
        \\  --size, -s <WxH>       Canvas size (default: 512x512)
        \\  --extract-wgsl         Include WGSL source in output
        \\  --target <name>        Check a named surface; repeatable. Answers per
        \\                         payload plus the container (implies deep mode)
        \\
        \\  -h, --help             Show this help
        \\
        \\Supported formats: .sjon, .pngb, .png, .zip
        \\
        \\Examples:
        \\  pngine inspect shader.sjon                    # Quick MockGPU summary
        \\  pngine inspect shader.sjon --verbose          # Full GPU call trace
        \\  pngine inspect shader.sjon --deep --json      # WAMR runtime analysis
        \\  pngine inspect shader.sjon --symptom black    # Diagnose black screen
        \\  pngine inspect output.png --frames 0,30,60      # Multi-frame analysis
        \\
    , .{});
}

// ============================================================================
// MockGPU helpers (from check.zig)
// ============================================================================

/// Print verbose GPU call trace (matches gpu.js debug output format).
fn printVerboseTrace(calls: []const Call) void {
    // The log is bounded by MockGPU's own `CALL_BUDGET` (a refusal, not an
    // assert); stating a SMALLER bound here was an assert on input — a
    // 70,000-call stream inside the budget panicked `--verbose` in Debug.
    std.debug.assert(calls.len <= MockGPU.CALL_BUDGET);

    // 512: an 8-attachment begin_render_pass_views trace names every target
    // and every resolve; 256 truncated it to the detail-free fallback.
    var buf: [512]u8 = undefined;
    for (calls) |call| {
        const desc = call.describe(&buf);
        std.debug.print("[GPU] {s}\n", .{desc});
    }
}

fn handleLoadError(err: anyerror, input: []const u8) u8 {
    switch (err) {
        error.FileNotFound, error.AccessDenied, error.FileTooLarge => {
            std.debug.print("Error: failed to read '{s}': {}\n", .{ stdio.displayName(input), err });
            return 2;
        },
        // Input-side rejections (unrecognized stdin, over-cap, bad extension)
        // are not compilation failures and must not be reported as one — the
        // shared renderer names the cause and the accepted formats.
        stdio.Error.UnrecognizedFormat,
        stdio.Error.StdinTooLarge,
        error.UnsupportedFormat,
        => return stdio.reportReadError(err, input),
        // A PNG that carries no payload, or a payload that is not PNGB, is a
        // FORMAT error (exit 4, like `extract`), not a compilation failure —
        // nothing was compiled.
        error.NoPngbChunk => {
            std.debug.print("Error: '{s}' has no embedded bytecode (missing pNGb chunk)\n", .{stdio.displayName(input)});
            return 4;
        },
        error.InvalidPng, error.InvalidPngbVersion, error.InvalidPngbFormat, error.DecompressionFailed => {
            std.debug.print("Error: '{s}' is not a valid PNGine PNG: {s}\n", .{ stdio.displayName(input), @errorName(err) });
            return 4;
        },
        else => {
            std.debug.print("Error: compilation failed: {}\n", .{err});
            return 3;
        },
    }
}

fn validateAndDeserialize(gpa: Allocator, bytecode: []const u8) !format.Module {
    std.debug.assert(bytecode.len > 0);

    if (bytecode.len < format.HEADER_SIZE) {
        std.debug.print("Error: file too small to be valid PNGB\n", .{});
        return error.InvalidFormat;
    }
    if (!std.mem.eql(u8, bytecode[0..4], format.MAGIC)) {
        std.debug.print("Error: invalid PNGB magic bytes\n", .{});
        return error.InvalidFormat;
    }

    const module = try format.deserialize(gpa, bytecode);
    // A payload with no bytecode is a document that declared nothing the
    // emitter walks — `(define …)` alone, say. Reachable from valid input, so
    // a refusal with a sentence, not an assertion (audit 09 C3: this was a
    // panic, and a `(pass …)` outside its graph reached it until the emitter
    // learned to refuse stray root forms).
    if (module.bytecode.len == 0) {
        std.debug.print("Error: the payload carries no bytecode — the document declares no resource, pass or frame for the executor to run\n", .{});
        var m = module;
        m.deinit(gpa);
        return error.InvalidFormat;
    }
    return module;
}

fn handleDeserializeError(err: anyerror) u8 {
    if (err == error.InvalidFormat) return 4;
    std.debug.print("Error: failed to deserialize PNGB: {}\n", .{err});
    return 4;
}

fn printModuleInfo(input: []const u8, module: *const format.Module) void {
    std.debug.assert(input.len > 0);
    std.debug.print("PNGB: {s}\n", .{input});
    std.debug.print("  Bytecode:     {d} bytes\n", .{module.bytecode.len});
    std.debug.print("  Strings:      {d} entries\n", .{module.strings.count()});
    std.debug.print("  Data section: {d} entries\n", .{module.data.count()});
}

const CallCounts = struct {
    shader: u32 = 0,
    pipeline: u32 = 0,
    draw: u32 = 0,
    dispatch: u32 = 0,
    texture: u32 = 0,
    sampler: u32 = 0,
    buffer: u32 = 0,
    bind_group: u32 = 0,
};

fn countCallTypes(calls: []const Call) CallCounts {
    var counts: CallCounts = .{};
    for (calls) |call| {
        switch (call.call_type) {
            .create_shader_module => counts.shader += 1,
            .create_render_pipeline, .create_compute_pipeline => counts.pipeline += 1,
            .draw, .draw_indexed => counts.draw += 1,
            .dispatch => counts.dispatch += 1,
            .create_texture => counts.texture += 1,
            .create_sampler => counts.sampler += 1,
            .create_buffer => counts.buffer += 1,
            .create_bind_group => counts.bind_group += 1,
            else => {},
        }
    }
    return counts;
}

fn printCallCounts(counts: CallCounts) void {
    if (counts.shader > 0) std.debug.print("  Shaders:     {d}\n", .{counts.shader});
    if (counts.pipeline > 0) std.debug.print("  Pipelines:   {d}\n", .{counts.pipeline});
    if (counts.buffer > 0) std.debug.print("  Buffers:     {d}\n", .{counts.buffer});
    if (counts.texture > 0) std.debug.print("  Textures:    {d}\n", .{counts.texture});
    if (counts.sampler > 0) std.debug.print("  Samplers:    {d}\n", .{counts.sampler});
    if (counts.bind_group > 0) std.debug.print("  Bind groups: {d}\n", .{counts.bind_group});
    if (counts.draw > 0) std.debug.print("  Draw calls:  {d}\n", .{counts.draw});
    if (counts.dispatch > 0) std.debug.print("  Dispatches:  {d}\n", .{counts.dispatch});
}

fn printExecutionSummary(
    calls: []const Call,
    module: *const format.Module,
    pass_state_violations: u32,
    verbose: bool,
    strict: bool,
) u8 {
    // In verbose mode, print a separator before summary
    // In non-verbose mode, add newline after module info
    if (verbose) {
        std.debug.print("\n--- Summary ---\n", .{});
    } else {
        std.debug.print("\n", .{});
    }

    // Evidence label (VGPU-03 Task 1; decider's ruling §1/§3): this summary is
    // the recording fake's call log. It is command evidence, never a render.
    std.debug.print("Evidence: device: \"mock\", pixelEvidence: false (recording fake; no GPU submission)\n", .{});
    std.debug.print("Execution OK: {d} GPU calls\n", .{calls.len});

    const counts = countCallTypes(calls);
    printCallCounts(counts);

    // The backend's pass-sequencing verdict. Reported rather than asserted
    // because `inspect` runs arbitrary PNGB — see MockGPU.pass_state_violations.
    // Reaching this at all means the payload issued a draw or setter with no
    // pass open, nested a begin, or left a pass open at submit; the offending
    // calls are in the trace above (`--verbose`), recorded on purpose.
    if (pass_state_violations > 0) {
        std.debug.print("\nWarning: {d} pass-state violation(s) in the bytecode\n", .{pass_state_violations});
        std.debug.print("  A draw/setter outside a pass, a nested begin, or a pass left open\n", .{});
        std.debug.print("  Run with --verbose to see where in the call trace\n", .{});
        if (strict) return 1;
    }

    const desc_errors = validateDescriptors(calls, module);
    if (desc_errors > 0) {
        std.debug.print("\nWarning: {d} invalid descriptor(s) detected\n", .{desc_errors});
        std.debug.print("  These may cause errors in the web runtime\n", .{});
        return if (strict) 1 else 6;
    }

    // Skip detailed reports in verbose mode (trace already shows everything)
    if (!verbose) {
        reportEntryPoints(calls, module);
        reportBufferUsage(calls);
    }

    const bind_group_warnings = validateBindGroupSetup(calls);
    if (bind_group_warnings > 0) {
        std.debug.print("\nWarning: {d} draw call(s) may have missing bind groups\n", .{bind_group_warnings});
        std.debug.print("  Ensure the (render-pass …) lists its :bind-groups [name …]\n", .{});
        if (strict) return 1;
    }

    return 0;
}

fn reportEntryPoints(calls: []const Call, module: *const format.Module) void {
    var reported_any = false;

    for (calls) |call| {
        switch (call.call_type) {
            .create_render_pipeline => {
                const data_id = call.params.create_render_pipeline.descriptor_data_id;
                const data = module.data.get(@fromBackingInt(@intCast(data_id)));

                if (findJsonString(data, "\"vertex\"") != null) {
                    if (!reported_any) {
                        std.debug.print("\nEntry points (verify these match shader functions):\n", .{});
                        reported_any = true;
                    }

                    if (findEntryPointForStage(data, "\"vertex\"")) |ep| {
                        const pid = call.params.create_render_pipeline.pipeline_id;
                        std.debug.print("  Pipeline {d} vertex: {s}\n", .{ pid, ep });
                    }
                    if (findEntryPointForStage(data, "\"fragment\"")) |ep| {
                        const pid = call.params.create_render_pipeline.pipeline_id;
                        std.debug.print("  Pipeline {d} fragment: {s}\n", .{ pid, ep });
                    }
                }
            },
            .create_compute_pipeline => {
                const data_id = call.params.create_compute_pipeline.descriptor_data_id;
                const data = module.data.get(@fromBackingInt(@intCast(data_id)));

                if (findJsonString(data, "\"compute\"") != null) {
                    if (!reported_any) {
                        std.debug.print("\nEntry points (verify these match shader functions):\n", .{});
                        reported_any = true;
                    }

                    if (findEntryPointForStage(data, "\"compute\"")) |ep| {
                        const pid = call.params.create_compute_pipeline.pipeline_id;
                        std.debug.print("  Pipeline {d} compute: {s}\n", .{ pid, ep });
                    }
                }
            },
            else => {},
        }
    }
}

fn reportBufferUsage(calls: []const Call) void {
    var flags_buf: [128]u8 = undefined;
    var reported_any = false;

    for (calls) |call| {
        if (call.call_type == .create_buffer) {
            if (!reported_any) {
                std.debug.print("\nBuffer usage (verify these match shader bindings):\n", .{});
                reported_any = true;
            }

            const buffer_id = call.params.create_buffer.buffer_id;
            const size = call.params.create_buffer.size;
            const usage: pngine.opcodes.BufferUsage = @bitCast(call.params.create_buffer.usage);

            var flags_len: usize = 0;
            const flags_to_check = [_]struct { flag: bool, name: []const u8 }{
                .{ .flag = usage.uniform, .name = "UNIFORM" },
                .{ .flag = usage.storage, .name = "STORAGE" },
                .{ .flag = usage.vertex, .name = "VERTEX" },
                .{ .flag = usage.index, .name = "INDEX" },
                .{ .flag = usage.copy_src, .name = "COPY_SRC" },
                .{ .flag = usage.copy_dst, .name = "COPY_DST" },
                .{ .flag = usage.map_read, .name = "MAP_READ" },
                .{ .flag = usage.map_write, .name = "MAP_WRITE" },
                .{ .flag = usage.indirect, .name = "INDIRECT" },
            };

            for (flags_to_check) |f| {
                if (f.flag) {
                    if (flags_len > 0) {
                        flags_buf[flags_len] = '|';
                        flags_len += 1;
                    }
                    @memcpy(flags_buf[flags_len..][0..f.name.len], f.name);
                    flags_len += f.name.len;
                }
            }

            const flags_str = if (flags_len > 0) flags_buf[0..flags_len] else "(none)";
            std.debug.print("  Buffer {d}: size={d}, usage={s}\n", .{ buffer_id, size, flags_str });
        }
    }
}

fn findJsonString(data: []const u8, needle: []const u8) ?usize {
    return std.mem.indexOf(u8, data, needle);
}

fn findEntryPointForStage(data: []const u8, stage_pattern: []const u8) ?[]const u8 {
    const stage_start = std.mem.indexOf(u8, data, stage_pattern) orelse return null;
    const entry_pattern = "\"entryPoint\":\"";
    const ep_start = std.mem.indexOfPos(u8, data, stage_start, entry_pattern) orelse return null;
    const name_start = ep_start + entry_pattern.len;
    if (name_start >= data.len) return null;
    const name_end = std.mem.indexOfPos(u8, data, name_start, "\"") orelse return null;
    return data[name_start..name_end];
}

fn validateDescriptors(calls: []const Call, module: *const format.Module) u32 {
    var error_count: u32 = 0;

    for (calls) |call| {
        switch (call.call_type) {
            .create_texture => {
                const data_id = call.params.create_texture.descriptor_data_id;
                const data = module.data.get(@fromBackingInt(@intCast(data_id)));

                if (data.len < 2) {
                    std.debug.print("  Error: texture descriptor too short ({d} bytes)\n", .{data.len});
                    error_count += 1;
                    continue;
                }

                const type_tag = data[0];
                if (type_tag != @backingInt(DescriptorEncoder.DescriptorType.texture)) {
                    std.debug.print("  Error: texture descriptor has invalid type tag 0x{X:0>2}\n", .{type_tag});
                    error_count += 1;
                }
            },
            .create_sampler => {
                const data_id = call.params.create_sampler.descriptor_data_id;
                const data = module.data.get(@fromBackingInt(@intCast(data_id)));

                if (data.len < 2) {
                    std.debug.print("  Error: sampler descriptor too short ({d} bytes)\n", .{data.len});
                    error_count += 1;
                    continue;
                }

                const type_tag = data[0];
                if (type_tag != @backingInt(DescriptorEncoder.DescriptorType.sampler)) {
                    std.debug.print("  Error: sampler descriptor has invalid type tag 0x{X:0>2}\n", .{type_tag});
                    error_count += 1;
                }
            },
            .create_bind_group => {
                const data_id = call.params.create_bind_group.entry_data_id;
                const data = module.data.get(@fromBackingInt(@intCast(data_id)));

                if (data.len < 2) {
                    std.debug.print("  Error: bind group descriptor too short ({d} bytes)\n", .{data.len});
                    error_count += 1;
                    continue;
                }

                const type_tag = data[0];
                if (type_tag != @backingInt(DescriptorEncoder.DescriptorType.bind_group)) {
                    std.debug.print("  Error: bind group descriptor has invalid type tag 0x{X:0>2}\n", .{type_tag});
                    error_count += 1;
                    continue;
                }

                const field_count = data[1];
                if (field_count < 2) {
                    std.debug.print("  Error: bind group has invalid field count {d} (expected >= 2)\n", .{field_count});
                    error_count += 1;
                }
            },
            else => {},
        }
    }

    return error_count;
}

fn validateBindGroupSetup(calls: []const Call) u32 {
    var warning_count: u32 = 0;
    var in_render_pass = false;
    var pipeline_set = false;
    var bind_group_set = false;

    for (calls) |call| {
        switch (call.call_type) {
            .begin_render_pass => {
                in_render_pass = true;
                pipeline_set = false;
                bind_group_set = false;
            },
            .end_pass => in_render_pass = false,
            .set_pipeline => if (in_render_pass) {
                pipeline_set = true;
            },
            .set_bind_group => if (in_render_pass) {
                bind_group_set = true;
            },
            .draw, .draw_indexed => {
                if (in_render_pass and pipeline_set and !bind_group_set) {
                    warning_count += 1;
                    std.debug.print("  Warning: draw call without set_bind_group\n", .{});
                }
            },
            else => {},
        }
    }

    return warning_count;
}

// ============================================================================
// Tests (reference submodule tests for discovery)
// ============================================================================
