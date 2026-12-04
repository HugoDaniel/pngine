//! `pngine types` — generate TypeScript declarations without rendering.
//!
//! ## Usage
//! ```
//! pngine types input.sjon  -o input.types.ts
//! pngine types artifact.png -o artifact.types.ts
//! pngine types artifact.pngb -o artifact.types.ts
//! pngine types input.sjon --json
//! ```
//!
//! ## Design
//! Source is compiled with the ordinary SJON compiler (no executor, no GPU);
//! an artifact is read through its own payload blocks and is never recompiled.
//! Both paths end in `types_gen.generateFromBytecodeWithDiagnostics`, the one
//! generator `render --types` and `compile --types` also call.
//!
//! Output is text, so it may go to a terminal; `-o -` writes stdout. A real
//! input path defaults to `<stem>.types.ts`. `--json` puts the report on
//! stdout and suppresses the declaration text there; a requested/default file
//! is still written, while stdin input with no `-o` produces the report alone.
//!
//! Exit codes follow the CLI's table: 0 success, 1 invalid arguments, 2 file
//! I/O, 3 compilation, 4 malformed/unsupported artifact (including a PNGB
//! container or table this build cannot read), 5 generation failure (including
//! a present-but-unreadable identity/layout block).

const std = @import("std");
const Allocator = std.mem.Allocator;

const pngine = @import("pngine");
const format = pngine.format;

const utils = @import("utils.zig");
const stdio = @import("stdio.zig");
const arg_reader = @import("arg_reader.zig");
const types_gen = @import("types_gen.zig");

pub const usage =
    \\pngine types - Generate TypeScript declarations for a source or artifact
    \\
    \\Usage: pngine types <input.sjon|input.png|input.pngb|-> [options]
    \\
    \\Options:
    \\  -o, --output <path>    Output path (default: <input>.types.ts; stdout
    \\                         for `-`). Use `-` to write stdout.
    \\      --json             Report counts and the identity/ambiguity summary
    \\                         as JSON on stdout; no declaration text there
    \\  -h, --help             Show this help
    \\
;

const Options = struct {
    input: []const u8 = "",
    output: ?[]const u8 = null,
    json: bool = false,
};

/// Execute the types command.
///
/// Pre-condition: args is the slice after "types".
/// Post-condition: returns an exit code; a successful run has written the
/// declarations and/or the JSON report named by the options.
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    var opts = Options{};
    const parsed = parseArgs(args, &opts);
    if (parsed == 255) return 0; // explicit --help
    if (parsed != 0) return parsed;
    std.debug.assert(opts.input.len > 0);

    // Output defaults: a named input derives its sibling; stdin goes to
    // stdout, which is the `-` convention every other command follows.
    const dest: stdio.Output = if (opts.output) |path|
        .borrowed(path)
    else if (stdio.isStd(opts.input))
        .borrowed(stdio.std_path)
    else
        .owned(utils.deriveSiblingPath(gpa, opts.input, ".types.ts") catch |err| {
            std.debug.print("Error: failed to derive output path: {}\n", .{err});
            return 2;
        });
    defer dest.deinit(gpa);

    // `--json` owns stdout; an EXPLICIT `-o -` cannot also take it. A stdin
    // input's implicit stdout default is fine: the report replaces the text.
    if (opts.json and opts.output != null and stdio.isStd(dest.path)) {
        std.debug.print("Error: --json writes its report to stdout, so -o - cannot also take it\n", .{});
        return 1;
    }

    const in = stdio.readInput(gpa, io, opts.input) catch |err| return stdio.reportReadError(err, opts.input);
    defer in.deinit(gpa);

    // A compiled artifact is read from its blocks exactly as the generator
    // reads any payload; only source is compiled here. `owned_bytecode` is the
    // one allocation either path may create.
    var owned_bytecode: ?[]u8 = null;
    defer if (owned_bytecode) |bytes| gpa.free(bytes);
    const bytecode: []const u8 = switch (in.kind) {
        .sjon => blk: {
            const compiled = pngine.dsl_sjon.compileWithPlugins(gpa, in.bytes, .{
                .base_dir = stdio.baseDir(opts.input),
                .file_path = opts.input,
                .validate_shaders = true,
                .io = io,
            }) catch |err| {
                std.debug.print("Error: compilation failed: {}\n", .{err});
                return 3;
            };
            owned_bytecode = compiled.pngb;
            break :blk compiled.pngb;
        },
        .pngb => blk: {
            if (!isPngb(in.bytes)) {
                std.debug.print("Error: '{s}' is not valid PNGB\n", .{stdio.displayName(opts.input)});
                return 4;
            }
            break :blk in.bytes;
        },
        .png => blk: {
            const payload = carvePngPayload(gpa, in.bytes) catch |err| {
                if (err == error.OutOfMemory) return err;
                return reportPayloadError(err, opts.input);
            };
            owned_bytecode = payload;
            break :blk payload;
        },
        else => {
            std.debug.print(
                "Error: types expects SJON source, a .pngb payload, or a .png artifact; '{s}' is {t}\n",
                .{ stdio.displayName(opts.input), in.kind },
            );
            return 4;
        },
    };

    var generated = types_gen.generateFromBytecodeWithDiagnostics(gpa, bytecode) catch |err| {
        // A present-but-unreadable identity/layout block is generation
        // metadata, not a container failure: it keeps the documented exit 5.
        const message = types_gen.identityReadFailureMessage(gpa, opts.input, dest.path, err) catch null;
        if (message) |text| {
            defer gpa.free(text);
            std.debug.print("{s}", .{text});
            return 5;
        }
        // A malformed container read from an artifact file is an artifact
        // defect and exits 4 with a diagnosis, as the command documents. A
        // compiled source's payload is not an input artifact; its failure is
        // a compiler/generator problem and keeps exit 5.
        if (in.kind != .sjon) {
            if (reportArtifactFormatError(opts.input, bytecode, err)) |code| return code;
        }
        std.debug.print("Error: failed to generate types for '{s}': {}\n", .{ stdio.displayName(opts.input), err });
        return 5;
    };
    defer generated.deinit(gpa);

    if (generated.diagnostics.len > 0) std.debug.print("{s}", .{generated.diagnostics});

    // With `--json`, stdin input and no `-o` has nowhere to put the text; a
    // real path still gets its default sidecar, and `-o <file>` always writes.
    const write_text = !opts.json or opts.output != null or !stdio.isStd(opts.input);
    if (write_text) {
        stdio.writeOutput(io, dest.path, generated.source, false) catch |err| {
            return stdio.reportWriteError(err, dest.path);
        };
    }

    if (opts.json) {
        const report = try summaryJson(gpa, opts.input, in.kind, if (write_text) dest.path else null, generated);
        defer gpa.free(report);
        try std.Io.File.stdout().writeStreamingAll(io, report);
    } else {
        std.debug.print("Generated: {s}\n", .{stdio.outName(dest.path)});
    }
    return 0;
}

/// Parse `types` arguments. Returns 0 on success, or the exit code of the
/// first usage error (the message is already printed).
fn parseArgs(args: []const []const u8, opts: *Options) u8 {
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            opts.output = reader.value() catch return arg_reader.missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 255;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            return arg_reader.unknownOption(arg);
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }

    if (reader.positional == null) {
        std.debug.print("Error: no input file specified\n\n", .{});
        std.debug.print("{s}", .{usage});
        return 1;
    }
    opts.input = reader.positional.?;
    return 0;
}

fn isPngb(bytes: []const u8) bool {
    return bytes.len >= format.HEADER_SIZE and std.mem.eql(u8, bytes[0..4], format.MAGIC);
}

/// The container-format errors `format.deserialize` can return for a payload
/// whose header passed `isPngb`. Anything else from generation — identity or
/// layout metadata, allocation — is not a container failure and keeps exit 5.
fn isContainerFormatError(err: anyerror) bool {
    return switch (err) {
        error.InvalidFormat,
        error.InvalidMagic,
        error.UnsupportedVersion,
        error.InvalidOffset,
        error.InvalidStringTable,
        error.InvalidDataSection,
        error.InvalidWgslTable,
        error.InvalidUniformTable,
        error.InvalidAnimationTable,
        error.InvalidLimitsTable,
        => true,
        else => false,
    };
}

/// Explain a container-format failure and return its exit code (4), or null
/// when `err` is not a container failure so the caller keeps the generation
/// path (exit 5).
///
/// Messages name the defect and the next step. A version this build does not
/// support says so and suggests recompiling; a table that does not parse
/// names the header offset it starts at.
fn reportArtifactFormatError(input: []const u8, bytecode: []const u8, err: anyerror) ?u8 {
    if (!isContainerFormatError(err)) return null;
    const name = stdio.displayName(input);

    if (err == error.InvalidFormat or bytecode.len < format.HEADER_SIZE) {
        std.debug.print(
            "Error: the PNGB artifact in '{s}' is shorter than the {d}-byte PNGB header; " ++
                "recompile the artifact with this pngine\n",
            .{ name, format.HEADER_SIZE },
        );
        return 4;
    }
    if (err == error.InvalidMagic) {
        std.debug.print(
            "Error: the PNGB artifact in '{s}' does not start with the PNGB magic; " ++
                "recompile the artifact with this pngine\n",
            .{name},
        );
        return 4;
    }

    // Every remaining container error is located by a header field, and
    // `isPngb` already established that the header is present.
    std.debug.assert(bytecode.len >= format.HEADER_SIZE);
    const header: format.Header = std.mem.bytesToValue(format.Header, bytecode[0..format.HEADER_SIZE]);

    if (err == error.UnsupportedVersion) {
        std.debug.print(
            "Error: the PNGB artifact in '{s}' has unsupported version {d} " ++
                "(this pngine reads versions 0 and 1); recompile the artifact with this pngine\n",
            .{ name, header.version },
        );
        return 4;
    }

    if (err == error.InvalidOffset) {
        std.debug.print(
            "Error: the PNGB artifact in '{s}' is malformed: its section offsets do not fit its {d} bytes " ++
                "(executor {d}+{d}, string {d}, data {d}, wgsl {d}, uniforms {d}, animation {d}); " ++
                "recompile the artifact with this pngine\n",
            .{
                name,                          bytecode.len,
                header.executor_offset,        header.executor_length,
                header.string_table_offset,    header.data_section_offset,
                header.wgsl_table_offset,      header.uniform_table_offset,
                header.animation_table_offset,
            },
        );
        return 4;
    }

    const section: struct { name: []const u8, offset: u32 } = switch (err) {
        error.InvalidStringTable => .{ .name = "string table", .offset = header.string_table_offset },
        error.InvalidDataSection => .{ .name = "data section", .offset = header.data_section_offset },
        error.InvalidWgslTable => .{ .name = "WGSL table", .offset = header.wgsl_table_offset },
        error.InvalidUniformTable => .{ .name = "uniform table", .offset = header.uniform_table_offset },
        error.InvalidAnimationTable => .{ .name = "animation table", .offset = header.animation_table_offset },
        error.InvalidLimitsTable => .{ .name = "device-limits table", .offset = header.limitsTableOffset() },
        else => unreachable,
    };
    std.debug.print(
        "Error: the PNGB artifact in '{s}' is malformed: its {s} at offset {d} does not parse ({s}); " ++
            "recompile the artifact with this pngine\n",
        .{ name, section.name, section.offset, @errorName(err) },
    );
    return 4;
}

/// Extract the one logical PNGB payload from a PNG, in either carrier: the
/// legacy `pNGb` chunk or a `pNGx` envelope record. Other payload kinds are
/// ignored, matching `play`'s reader. The returned body is validated PNGB.
fn carvePngPayload(gpa: Allocator, png_bytes: []const u8) ![]u8 {
    var walk = pngine.png.walkPng(gpa, png_bytes) catch |err| switch (err) {
        error.InvalidPng => return error.InvalidPng,
        error.ChunkTooLarge => return error.InvalidPnginePayload,
        error.OutOfMemory => return error.OutOfMemory,
        else => return err,
    };
    defer walk.deinit(gpa);

    var found: ?pngine.png.WalkPayload = null;
    var count: usize = 0;
    for (walk.payloads) |payload| {
        if (!std.mem.eql(u8, &payload.kind, "PNGB")) continue;
        found = payload;
        count += 1;
    }
    if (count == 0) return error.MissingPnginePayload;
    if (count > 1) return error.MultiplePnginePayloads;

    const payload = found.?;
    if (payload.version != pngine.png.embed.PNGB_VERSION) return error.UnsupportedPayloadVersion;
    const body: []u8 = if (payload.flags & pngine.payload.envelope.FLAG_COMPRESSED != 0)
        pngine.png.inflatePayload(gpa, payload.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidPnginePayload,
        }
    else
        try gpa.dupe(u8, payload.body);
    errdefer gpa.free(body);

    if (!isPngb(body)) return error.InvalidPnginePayload;
    return body;
}

/// Render one artifact-read failure. Every arm is a format error (exit 4),
/// except OOM which propagates as the CLI's internal failure.
fn reportPayloadError(err: anyerror, input: []const u8) u8 {
    switch (err) {
        error.MissingPnginePayload => std.debug.print(
            "Error: '{s}' has no embedded PNGB payload (missing pNGb chunk or pNGx record)\n",
            .{stdio.displayName(input)},
        ),
        error.MultiplePnginePayloads => std.debug.print(
            "Error: '{s}' carries more than one PNGB payload; types describes one artifact\n",
            .{stdio.displayName(input)},
        ),
        error.UnsupportedPayloadVersion => std.debug.print(
            "Error: '{s}' carries an unsupported PNG payload envelope version; " ++
                "recompile the artifact with this pngine\n",
            .{stdio.displayName(input)},
        ),
        error.InvalidPng => std.debug.print(
            "Error: '{s}' is not a valid PNG\n",
            .{stdio.displayName(input)},
        ),
        else => std.debug.print(
            "Error: '{s}' does not carry a valid PNGB payload ({s})\n",
            .{ stdio.displayName(input), @errorName(err) },
        ),
    }
    return 4;
}

/// Build the `--json` object: what was generated (counts) and the identity
/// table's ambiguity summary. All strings are JSON-escaped through std.json;
/// the declaration text is deliberately absent.
fn summaryJson(
    gpa: Allocator,
    input: []const u8,
    input_kind: stdio.Kind,
    output: ?[]const u8,
    generated: types_gen.GeneratedTypes,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "{\"status\":\"ok\",\"input\":");
    try appendJsonString(gpa, &out, input);
    try out.appendSlice(gpa, ",\"inputKind\":");
    try appendJsonString(gpa, &out, @tagName(input_kind));
    try out.appendSlice(gpa, ",\"output\":");
    if (output) |path| {
        try appendJsonString(gpa, &out, path);
    } else {
        try out.appendSlice(gpa, "null");
    }

    const counts = try std.fmt.allocPrint(
        gpa,
        ",\"bytes\":{d},\"uniforms\":{d},\"identityRows\":{d},\"buffers\":{d}," ++
            "\"textures\":{d},\"controls\":{d},\"conflicts\":{d},\"ambiguities\":[",
        .{
            generated.source.len,
            generated.summary.uniform_members,
            generated.summary.identity_rows,
            generated.summary.buffer_names,
            generated.summary.texture_names,
            generated.summary.controls,
            generated.summary.conflicts,
        },
    );
    defer gpa.free(counts);
    try out.appendSlice(gpa, counts);

    for (generated.summary.ambiguities, 0..) |ambiguity, index| {
        if (index > 0) try out.appendSlice(gpa, ",");
        try out.appendSlice(gpa, "{\"path\":");
        try appendJsonString(gpa, &out, ambiguity.path);
        try out.appendSlice(gpa, ",\"qualifiedNames\":[");
        for (ambiguity.qualified_names, 0..) |name, name_index| {
            if (name_index > 0) try out.appendSlice(gpa, ",");
            try appendJsonString(gpa, &out, name);
        }
        try out.appendSlice(gpa, "]}");
    }
    try out.appendSlice(gpa, "]}\n");
    return out.toOwnedSlice(gpa);
}

fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(quoted);
    try out.appendSlice(gpa, quoted);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
