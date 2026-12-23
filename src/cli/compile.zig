//! Compile command: compile SJON source to PNGB bytecode.
//!
//! Usage:
//!   pngine compile input.sjon [-o output.pngb]
//!
//! Shows detected plugins and selected executor variant for the embedded
//! executor feature.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const capabilities = pngine.capabilities;
const utils = @import("utils.zig");
const stdio = @import("stdio.zig");
const arg_reader = @import("arg_reader.zig");
const target_verdicts = @import("target_verdicts.zig");
const types_gen = @import("types_gen.zig");
const manifest_mod = @import("manifest.zig");
const attempt = @import("attempt.zig");
const build_options = @import("build_options");
const embedded_wasm: []const u8 = if (build_options.has_embedded_wasm) @embedFile("embedded_wasm") else &.{};

/// Compile result with optional plugin/variant info for DSL files.
pub const CompileOutput = struct {
    bytecode: []u8,
    variant_name: ?[]const u8 = null,
    variant_size: u32 = 0,
    plugins: ?pngine.PluginSet = null,
};

pub const usage =
    \\pngine compile - Compile SJON source to PNGB bytecode
    \\
    \\Usage: pngine compile <input.sjon|-> [options]
    \\
    \\Options:
    \\  -o, --output <path>    Output .pngb path (default: <input>.pngb; stdout if
    \\                         the input is `-`). Use `-` to write stdout.
    \\  -m, --minify           Minify WGSL shaders (~30% smaller shader text
    \\                         after compression; no effect on mesh data)
    \\      --embed-executor   Embed the executor WASM in the payload
    \\      --executors-dir    Directory to load executor variants from
    \\                         (default: zig-out/executors)
    \\      --validate         Validate WGSL shaders (default)
    \\      --no-validate      Skip WGSL shader validation
    \\      --types            Write a .d.ts sidecar beside -o (Uniforms, Buffers)
    \\      --manifest <path>  Write a JSON manifest of every input this compile
    \\                         read, the options, compiler version and output
    \\                         (`-` writes the manifest to stdout)
    \\      --target <name>    Check a named surface before writing; repeatable
    \\                         (viewer, dev, core, mini, html, play, inspect,
    \\                         deep-inspect, native, node)
    \\  -h, --help             Show this help
    \\
;

/// Compile command options parsed from CLI arguments.
const Options = struct {
    input_path: []const u8 = "",
    output_path: ?[]const u8 = null,
    embed_executor: bool = false,
    executors_dir: ?[]const u8 = null,
    minify_shaders: bool = false,
    /// R3: the CLI validates shaders by default; --no-validate opts out.
    validate_shaders: bool = true,
    /// VGPU-07 Task 2: the compatibility spelling of `pngine types`; the
    /// sidecar is written beside the named output and never to stdout.
    generate_types: bool = false,
    /// VGPU-12: write the compile manifest here (`-` = stdout). The artifact
    /// and the manifest are each replaced atomically; a reader never sees a
    /// half-written file.
    manifest_path: ?[]const u8 = null,
    /// VGPU-02 R67: `--target` is repeatable and checked after a successful
    /// compile but before any output is written. Bounded by `max_args`, so no
    /// allocation.
    targets: [arg_reader.max_args]target_verdicts.TargetRequest = undefined,
    target_count: usize = 0,
};

/// The root's path as a manifest spells it: null for a stream, which has no
/// path a watcher could watch.
fn manifestRootPath(input: []const u8) ?[]const u8 {
    return if (stdio.isStd(input)) null else input;
}

/// This invocation's options in the manifest envelope's vocabulary. The same
/// mapping serves the success manifest and the failed-attempt record, so the
/// two describe one invocation the same way.
fn manifestOptions(opts: Options) manifest_mod.Options {
    return .{
        .embed_executor = opts.embed_executor,
        .minify_shaders = opts.minify_shaders,
        .validate_shaders = opts.validate_shaders,
        .executors_dir = opts.executors_dir,
    };
}

/// Execute the compile command.
///
/// Pre-condition: args is the slice after "compile" command.
/// Post-condition: Returns exit code (0 = success, non-zero = error).
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (arg_reader.wantsHelp(args)) return arg_reader.printHelp(usage);

    var opts = Options{};
    const parse_result = parseArgs(args, &opts);
    if (parse_result != 0) return parse_result;
    std.debug.assert(opts.input_path.len > 0);

    const input = opts.input_path;

    // Derive output path if not specified. Piped input has no name to derive
    // from, so it defaults to stdout — otherwise `pngine compile -` would
    // write a file literally called `-.pngb`.
    const dest: stdio.Output = if (opts.output_path) |p|
        .borrowed(p)
    else if (stdio.isStd(input))
        .borrowed(stdio.std_path)
    else
        .owned(utils.deriveSiblingPath(gpa, input, ".pngb") catch |err| {
            std.debug.print("Error: failed to derive output path: {}\n", .{err});
            return 2;
        });
    defer dest.deinit(gpa);
    const output = dest.path;

    // The sidecar is named after the artifact; a stream has no place to hang
    // one. Reject before compiling so no artifact is written and then failed.
    if (opts.generate_types and stdio.isStd(output)) {
        std.debug.print("Error: --types needs a named output file (-o <path>); it cannot accompany stdout\n", .{});
        return 1;
    }
    if (opts.manifest_path) |mp| {
        if (stdio.isStd(mp) and stdio.isStd(output)) {
            std.debug.print("Error: --manifest - and -o - both own stdout; name one of them\n", .{});
            return 1;
        }
    }

    // The compile info is observational and only requested when a target was
    // named or a manifest was asked for: `target_verdicts` reads its opcode
    // set plus selection facts, the manifest its read seam. It is declared
    // before the root is read, so even an unreadable root can be recorded.
    var info: pngine.dsl_sjon.Compiler.CompileInfo = .{};
    defer info.deinit(gpa);

    // Read input (a real path by extension, stdin by content).
    const in = stdio.readInput(gpa, io, input) catch |err| {
        if (opts.manifest_path != null)
            attempt.reportRootUnreadable(gpa, io, build_options.version, manifestRootPath(input), stdio.baseDir(input), manifestOptions(opts), err);
        return stdio.reportReadError(err, input);
    };
    defer in.deinit(gpa);

    if (in.kind != .sjon) {
        std.debug.print("Error: compile expects SJON source, got {t} ({s})\n", .{ in.kind, stdio.displayName(input) });
        return 4;
    }

    // Compile using appropriate compiler based on file extension.
    const fallback_wasm: ?[]const u8 = if (embedded_wasm.len > 0) embedded_wasm else null;
    const result = compileSourceWithPlugins(gpa, io, input, in.bytes, .{
        .embed_executor = opts.embed_executor,
        .executors_dir = opts.executors_dir,
        .minify_shaders = opts.minify_shaders,
        .validate_shaders = opts.validate_shaders,
        .embedded_executor_wasm = fallback_wasm,
        .compile_info = if (opts.target_count > 0 or opts.manifest_path != null) &info else null,
    }) catch |err| {
        std.debug.print("Error: compilation failed: {}\n", .{err});
        // A host that asked for a manifest asked for dependency evidence; a
        // failure still owes it the files to watch.
        if (opts.manifest_path != null) attempt.report(gpa, io, .{
            .compiler_version = build_options.version,
            .root_path = manifestRootPath(input),
            .base_dir = stdio.baseDir(input),
            .root_bytes = in.bytes,
            .dependencies = &info.dependencies,
            .unresolved = &info.unresolved,
            .options = manifestOptions(opts),
            .error_name = @errorName(err),
        });
        return 3;
    };
    defer gpa.free(result.bytecode);

    // Post-condition: valid PNGB output
    std.debug.assert(result.bytecode.len >= pngine.format.HEADER_SIZE);
    std.debug.assert(std.mem.eql(u8, result.bytecode[0..4], pngine.format.MAGIC));

    // R67: structural target analysis runs on a successful compile even under
    // `--no-validate`, and BEFORE any output path is created or truncated.
    if (opts.target_count > 0) {
        const target_code = try checkTargets(gpa, &opts, result.bytecode, &info);
        if (target_code != 0) return target_code;
    }

    // Pre-read the previous manifest BEFORE writing either artifact. Its
    // inputs are the watcher's current set; a file that has vanished since
    // then is a refusal that names it, because dropping it silently would stop
    // watching a dependency that may come back.
    var previous: ?manifest_mod.Manifest = null;
    defer if (previous) |*p| p.deinit(gpa);
    if (opts.manifest_path) |mp| {
        if (!stdio.isStd(mp)) {
            const previous_bytes: ?[]u8 = utils.readBinaryFileBounded(gpa, io, mp, 16 * 1024 * 1024) catch |err| switch (err) {
                error.FileNotFound => null,
                else => {
                    std.debug.print("Error: failed to read previous manifest '{s}': {}\n", .{ mp, err });
                    return 2;
                },
            };
            if (previous_bytes) |pb| {
                defer gpa.free(pb);
                previous = manifest_mod.Manifest.parse(gpa, pb) catch |err| {
                    std.debug.print("Error: previous manifest '{s}' is not a v{d} compile manifest: {}\n", .{ mp, manifest_mod.manifest_version, err });
                    return 1;
                };
            }
        }
        if (previous) |*prev| {
            if (try manifest_mod.vanishedInput(io, prev)) |gone| {
                std.debug.print("Error: manifest input '{s}' no longer exists; refusing to write a manifest that would stop watching it\n", .{gone});
                return 1;
            }
        }
    }

    // Assemble the next manifest from the bytes this compile actually read,
    // before either file is replaced. A file that vanished between its read
    // and publication is named and refused.
    var built: ?manifest_mod.Manifest = null;
    defer if (built) |*m| m.deinit(gpa);
    if (opts.manifest_path) |mp| {
        const reported = info.dependencies.items.items;
        const deps = try gpa.alloc(manifest_mod.Dependency, reported.len);
        defer gpa.free(deps);
        for (reported, 0..) |d, i| {
            deps[i] = .{
                .kind = switch (d.kind) {
                    .import => .import,
                    .wgsl => .wgsl,
                    .data => .data,
                },
                .path = d.path,
                .sha256 = d.sha256,
                .size = d.size,
                .package = if (d.package_name) |name| .{
                    .name = name,
                    .version = d.package_version.?,
                    .path = d.package_path.?,
                } else null,
            };
        }
        const spec: manifest_mod.Spec = .{
            .compiler_version = build_options.version,
            .root_path = if (stdio.isStd(input)) null else input,
            .base_dir = stdio.baseDir(input),
            .root_bytes = in.bytes,
            .dependencies = deps,
            .options = .{
                .embed_executor = opts.embed_executor,
                .minify_shaders = opts.minify_shaders,
                .validate_shaders = opts.validate_shaders,
                .executors_dir = opts.executors_dir,
            },
            .output_path = if (stdio.isStd(output)) null else output,
            .output_bytes = result.bytecode,
        };
        switch (try manifest_mod.build(gpa, io, spec)) {
            .manifest => |m| built = m,
            .missing_input => |mi| {
                var missing = mi;
                defer missing.deinit(gpa);
                std.debug.print("Error: manifest input '{s}' no longer exists; no output was written\n", .{missing.path});
                return 1;
            },
        }
        std.debug.assert(built != null);
        std.debug.assert(mp.len > 0);
    }

    if (built != null) {
        // The manifest naming an output only means something if the output is
        // there when a reader looks, so the artifact is written first, through
        // the same atomic replacement. A stdout artifact has no path to race.
        if (stdio.isStd(output)) {
            stdio.writeOutput(io, output, result.bytecode, true) catch |err| return stdio.reportWriteError(err, output);
        } else {
            manifest_mod.writeFileAtomic(io, output, result.bytecode) catch |err| return stdio.reportWriteError(err, output);
        }
        if (built) |*m| {
            const json = try m.toJson(gpa);
            defer gpa.free(json);
            const mp = opts.manifest_path.?;
            if (stdio.isStd(mp)) {
                utils.writeStdout(io, json) catch |err| {
                    std.debug.print("Error: failed to write manifest to stdout: {}\n", .{err});
                    return 2;
                };
            } else {
                manifest_mod.writeFileAtomic(io, mp, json) catch |err| {
                    std.debug.print("Error: failed to write manifest '{s}': {}\n", .{ mp, err });
                    return 2;
                };
            }
        }
    } else {
        // Write output (file, or stdout for `-o -`). PNGB is binary, so a bare
        // terminal is refused rather than filled with control bytes.
        stdio.writeOutput(io, output, result.bytecode, true) catch |err| return stdio.reportWriteError(err, output);
    }

    if (opts.generate_types) {
        const types_code = types_gen.writeTypesSidecar(gpa, io, input, output, result.bytecode);
        if (types_code != 0) return types_code;
    }

    reportResult(input, output, result, opts.embed_executor);
    return 0;
}

/// R67: answer every requested surface from the compiler's own reach facts
/// (opcodes, selection facts, authored-limits table), before the output path is
/// touched. One line per refused target, the same ids `validate --target` and
/// the refusal golden use.
fn checkTargets(
    gpa: Allocator,
    opts: *const Options,
    bytecode: []const u8,
    info: *const pngine.dsl_sjon.Compiler.CompileInfo,
) !u8 {
    std.debug.assert(opts.target_count > 0);
    std.debug.assert(bytecode.len >= pngine.format.HEADER_SIZE);

    // The limits table is frontend-only payload data, exactly as `validate`
    // reads it back: a limit-bearing document reaches `device.limits` even
    // though that row owns no opcode.
    var module = pngine.format.deserialize(gpa, bytecode) catch |err| {
        std.debug.print("Error: target analysis could not read the compiled payload: {}\n", .{err});
        return 3;
    };
    defer module.deinit(gpa);

    const bits = target_verdicts.reachedRows(
        info.opcodes,
        info.selection_facts,
        module.limits.count() > 0,
    );

    var failed = false;
    for (opts.targets[0..opts.target_count]) |target| {
        const verdict = target_verdicts.verdictFor(target.surface, bits, null);
        if (verdict.supported) continue;
        failed = true;
        std.debug.assert(verdict.requirement != null and verdict.message != null);
        std.debug.print("Error: target {s}: {s} — {s}: {s}\n", .{
            capabilities.surfaceName(target.surface),
            @tagName(verdict.code),
            verdict.requirement.?,
            verdict.message.?,
        });
    }
    if (failed) {
        std.debug.print("  (a requested target cannot execute this document; no output was written)\n", .{});
        return 1;
    }
    return 0;
}

/// Parse compile command arguments.
///
/// Returns 0 on success, >0 on error (the message is already printed).
fn parseArgs(args: []const []const u8, opts: *Options) u8 {
    std.debug.assert(opts.input_path.len == 0);
    std.debug.assert(opts.validate_shaders);

    // Shared cursor/value/positional plumbing via ArgReader.
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            opts.output_path = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--embed-executor")) {
            opts.embed_executor = true;
        } else if (std.mem.eql(u8, arg, "--executors-dir")) {
            opts.executors_dir = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--minify") or std.mem.eql(u8, arg, "-m")) {
            opts.minify_shaders = true;
        } else if (std.mem.eql(u8, arg, "--validate")) {
            opts.validate_shaders = true;
        } else if (std.mem.eql(u8, arg, "--no-validate")) {
            opts.validate_shaders = false;
        } else if (std.mem.eql(u8, arg, "--types")) {
            opts.generate_types = true;
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            opts.manifest_path = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--target")) {
            const name = reader.value() catch return arg_reader.missingValue("--target");
            const surface = capabilities.surfaceFromName(name) orelse
                return target_verdicts.printUnknownTarget(name);
            std.debug.assert(opts.target_count < opts.targets.len);
            opts.targets[opts.target_count] = .{ .surface = surface };
            opts.target_count += 1;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            return arg_reader.unknownOption(arg);
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }

    if (reader.positional == null) {
        std.debug.print("Error: no input file specified\n\n", .{});
        std.debug.print("Usage: pngine compile <input.sjon|-> [-o output.pngb|-] [--embed-executor] [--no-validate]\n", .{});
        return 1;
    }
    opts.input_path = reader.positional.?;

    // Default executors dir for development.
    if (opts.embed_executor and opts.executors_dir == null) {
        opts.executors_dir = "zig-out/executors";
    }

    std.debug.assert(opts.input_path.len > 0);
    return 0;
}

/// Print the compilation summary, with plugin/variant detail when the SJON
/// path reported one.
fn reportResult(input: []const u8, output: []const u8, result: CompileOutput, embed_executor: bool) void {
    std.debug.assert(input.len > 0);
    std.debug.assert(result.bytecode.len > 0);

    std.debug.print("Compiled {s} -> {s} ({d} bytes)\n", .{ stdio.displayName(input), stdio.outName(output), result.bytecode.len });

    const variant = result.variant_name orelse return;
    var plugins_buf: [128]u8 = undefined;
    const plugins_desc = if (result.plugins) |p|
        pngine.variant.describePlugins(p, &plugins_buf)
    else
        "(none)";

    std.debug.print("  Plugins: {s}\n", .{plugins_desc});
    if (embed_executor) {
        std.debug.print("  Executor: pngine-{s}.wasm (embedded)\n", .{variant});
    } else {
        std.debug.print("  Executor: pngine-{s}.wasm (not embedded)\n", .{variant});
    }
}

/// Options for compiling with plugins.
pub const CompileOptions = struct {
    embed_executor: bool = false,
    executors_dir: ?[]const u8 = null,
    /// Minify WGSL shaders for smaller payload size.
    /// Uses wgslender for WGSL shader minification.
    minify_shaders: bool = false,
    /// Validate WGSL shaders at compile time.
    validate_shaders: bool = false,
    /// Fallback executor WASM bytes when variant file not found on disk.
    embedded_executor_wasm: ?[]const u8 = null,
    /// Optional caller-owned reach facts, for `--target` (R67). Null keeps the
    /// compile byte-identical and allocation-free for every other caller.
    compile_info: ?*pngine.dsl_sjon.Compiler.CompileInfo = null,
};

/// Compile source using appropriate compiler based on file extension.
///
/// - `.sjon` files use the SJON host (PNGine as a SJON host) with plugin detection
///
/// The legacy `.pngine` macro DSL was removed in Phase 5 (Stage B2) and the
/// legacy `.pbsf` S-expression assembler was retired after it; any other
/// extension is rejected with `error.UnsupportedFormat`.
pub fn compileSourceWithPlugins(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    source: [:0]const u8,
    options: CompileOptions,
) !CompileOutput {
    // `-` is source too: its kind came from sniffing rather than a name, and
    // its relative references resolve against the cwd (see stdio.baseDir).
    if (stdio.isSjonPath(path)) {
        // SJON format - PNGine as a SJON host; same plugin/variant + executor
        // embedding path as the DSL branch (identical CompileOutput shape).
        const base_dir = stdio.baseDir(path);

        const result = try pngine.dsl_sjon.compileWithPlugins(gpa, source, .{
            .base_dir = base_dir,
            .file_path = path,
            .minify_shaders = options.minify_shaders,
            .validate_shaders = options.validate_shaders,
            .embed_executor = options.embed_executor,
            .executors_dir = options.executors_dir,
            .embedded_executor_wasm = options.embedded_executor_wasm,
            .io = io,
            .compile_info = options.compile_info,
        });

        return .{
            .bytecode = result.pngb,
            .variant_name = result.variant_name,
            .variant_size = result.variant_size,
            .plugins = result.plugins,
        };
    } else {
        // Legacy `.pngine` and `.pbsf` (and any other extension) are no longer
        // supported — use `.sjon`.
        return error.UnsupportedFormat;
    }
}

/// Legacy compile function for backwards compatibility.
///
/// Caller owns the returned bytecode.
pub fn compileSource(gpa: Allocator, io: std.Io, path: []const u8, source: [:0]const u8) ![]u8 {
    const result = try compileSourceWithPlugins(gpa, io, path, source, .{});
    return result.bytecode;
}
