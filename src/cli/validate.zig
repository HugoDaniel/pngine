//! Validate command: upfront source-level validation of `.sjon` files.
//!
//! ## Usage
//! ```
//! pngine validate shader.sjon             # Human-readable error/warning report
//! pngine validate shader.sjon --json      # Structured JSON output
//! pngine validate shader.sjon --verbose   # Show each validation phase
//! ```
//!
//! ## Design
//! Compiles the source with WGSL validation always enabled, then discards the
//! bytecode output. The SJON host runs parse → lower → materialize-defaults →
//! validate → WGSL-validate → emit (catching schema, cross-reference, and
//! shader errors).
//!
//! The legacy `.pngine` macro DSL and `.pbsf` assembler frontends were
//! retired. For bytecode-level inspection (MockGPU, WAMR), use `pngine
//! inspect`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const capabilities = pngine.capabilities;
const utils = @import("utils.zig");
const stdio = @import("stdio.zig");
const arg_reader = @import("arg_reader.zig");
const target_verdicts = @import("target_verdicts.zig");

/// The shared capability evaluator's spelling, so this command's target logic
/// and `compile`/`inspect` read one implementation (VGPU-02 R66/R67). The
/// behavior is unchanged from 2a: opcodes plus selection facts plus authored
/// limits, then the registry's first refused cell in row order.
const TargetVerdict = target_verdicts.TargetVerdict;
const printUnknownTarget = target_verdicts.printUnknownTarget;
/// The compile-time uniform identity table (VGPU-05 Task 1), read from the
/// `pngine.dsl_sjon` package root. Named here so `--json` and `--verbose` are
/// two renderings of one type, not two re-imports.
const identity = pngine.dsl_sjon.identity;
const IdentityTable = identity.Table;
/// The compile-time frame-program table (the Clock production-fixture plan, §1
/// item 4), and the one module that renders it for both output modes.
const frame_program = pngine.dsl_sjon.frame_program;
const frame_program_report = @import("frame_program_report.zig");

/// Execute the validate command.
///
/// Pre-condition: args is the slice after "validate" command.
/// Post-condition: Returns exit code (0 = success; 1 = invalid arguments,
/// source errors, a refused target or a `--strict` failure; 2 = file I/O;
/// 4 = an input that `-` sniffed as neither SJON nor a known binary — empty or
/// NUL-bearing stdin — and 2 for that same input under `--json`).
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    std.debug.assert(args.len <= 1024);

    // Parse arguments (shared plumbing via ArgReader).
    var opts = Options{};
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            opts.json_output = true;
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--strict")) {
            opts.strict = true;
        } else if (std.mem.eql(u8, arg, "--target")) {
            const name = reader.value() catch return arg_reader.missingValue("--target");
            const surface = capabilities.surfaceFromName(name) orelse return printUnknownTarget(name);
            std.debug.assert(opts.target_count < opts.targets.len);
            opts.targets[opts.target_count] = .{ .surface = surface };
            opts.target_count += 1;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            return 0;
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            return arg_reader.unknownOption(arg);
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }
    if (reader.positional) |p| opts.input = p;

    if (opts.input.len == 0) {
        std.debug.print("Error: no input file specified\n\n", .{});
        printHelp();
        return 1;
    }

    // Only accept source files (legacy `.pngine`/`.pbsf` frontends retired).
    // `-` is checked after the read instead — stdin's kind comes from its bytes.
    if (!stdio.isSjonPath(opts.input)) {
        std.debug.print("Error: validate only accepts .sjon source files\n", .{});
        std.debug.print("  For bytecode inspection, use: pngine inspect {s}\n", .{opts.input});
        return 1;
    }

    return runValidation(gpa, io, opts);
}

const Options = struct {
    input: []const u8 = "",
    json_output: bool = false,
    verbose: bool = false,
    /// Exit 1 when a VALID document still carried warnings (for CI). Off by
    /// default: advisory findings are advisory, and a lint pack that failed
    /// builds by default would be a lint pack people turn off.
    strict: bool = false,
    /// `--target` is repeatable; order is preserved in output. Bounded by
    /// `arg_reader.max_args` (the parser's own bound), so no allocation.
    targets: [arg_reader.max_args]target_verdicts.TargetRequest = undefined,
    target_count: usize = 0,
};

/// Read the source and run the SJON validator. `run()` has already
/// restricted the extension to `.sjon`.
fn runValidation(gpa: Allocator, io: std.Io, opts: Options) !u8 {
    const in = stdio.readInput(gpa, io, opts.input) catch |err| {
        if (opts.json_output) {
            // The JSON envelope is the contract for `--json`; a read failure
            // has to arrive in it too, or a consumer sees an empty stdout and
            // an exit code with no explanation it can parse.
            const line = std.fmt.allocPrint(
                gpa,
                "{{\"status\":\"error\",\"registryVersion\":\"{s}\",\"message\":\"failed to read input: {s}\"}}\n",
                .{ capabilities.REGISTRY_VERSION, @errorName(err) },
            ) catch {
                std.debug.print("Error: failed to read input: {s}; could not build the JSON error envelope\n", .{@errorName(err)});
                return 2;
            };
            defer gpa.free(line);
            utils.writeStdout(io, line) catch {
                std.debug.print("Error: failed to read input: {s}; could not write the JSON error envelope\n", .{@errorName(err)});
                return 2;
            };
            return 2;
        }
        return stdio.reportReadError(err, opts.input);
    };
    defer in.deinit(gpa);

    if (in.kind != .sjon) {
        std.debug.print("Error: validate expects SJON source, got {t} on stdin\n", .{in.kind});
        std.debug.print("  For bytecode inspection, use: pngine inspect -\n", .{});
        return 1;
    }
    const source = in.bytes;

    if (opts.verbose) {
        std.debug.print("Read: {d} bytes\n", .{source.len});
    }

    return runSjonValidation(gpa, io, opts, source);
}

/// Validate `.sjon` source through the SJON host pipeline. `compileWithOptions`
/// runs parse → lower → materialize-defaults → validate → WGSL-validate → emit;
/// a `Compiler.Diag` sink collects every diagnostic (structural + emit-time) with
/// its source location, and — because the sink owns rendering — the pipeline emits
/// NO stderr dump, so `--json` writes clean structured output to stdout and the
/// human path prints one domain-labeled line. The bytecode is discarded;
/// validation only cares that emission succeeds.
fn runSjonValidation(gpa: Allocator, io: std.Io, opts: Options, source: [:0]const u8) !u8 {
    const base_dir = stdio.baseDir(opts.input);
    // Requirements/dependencies are payload facts, so only a caller that can
    // observe them pays for deserializing the payload. A plain human run with
    // no flags takes the untouched path below.
    const wants_details = opts.json_output or opts.verbose or opts.target_count > 0;

    var diag: pngine.dsl_sjon.Compiler.Diag = .{};
    var info: pngine.dsl_sjon.Compiler.CompileInfo = .{};
    defer info.deinit(gpa);
    // The frame-program reflection is asked for only by the two modes that
    // print it; `--target` alone reads the payload's requirements instead, and
    // a plain human run compiles exactly as it did before this table existed.
    const wants_program = opts.json_output or opts.verbose;
    var program: frame_program.Table = .{};
    defer program.deinit();
    const bytecode = pngine.dsl_sjon.Compiler.compileWithOptions(gpa, source, .{
        .base_dir = base_dir,
        .validate_shaders = true,
        // `validate` is the one command where a human is explicitly asking for a
        // report, so it is the one that pays for lint. Findings stay advisory by
        // DEFAULT — they change the exit code only under `--strict`.
        .lint_shaders = true,
        .io = io,
        .diag = &diag,
        .compile_info = if (wants_details) &info else null,
        .frame_program = if (wants_program) &program else null,
    }) catch |err| return reportFailure(gpa, io, opts, &diag, err);
    defer gpa.free(bytecode);

    if (!wants_details) return reportSuccess(gpa, io, opts, &diag, null);

    // The authored device limits ride the payload's frontend-only table. Read
    // them back from the bytes the compiler actually produced rather than
    // re-parsing the form: the envelope then describes the payload, not a
    // second interpretation of the source.
    var module = pngine.format.deserialize(gpa, bytecode) catch |err| {
        return reportUnreadablePayload(io, opts, err);
    };
    defer module.deinit(gpa);

    const limit_count = module.limits.count();
    var limits: [max_reported_limits]LimitView = undefined;
    for (0..limit_count) |i| {
        const entry = module.limits.entries.items[i];
        limits[i] = .{
            .name = module.strings.get(@fromBackingInt(@intCast(entry.name_string_id))),
            .value = entry.value,
        };
    }

    return reportSuccess(gpa, io, opts, &diag, .{
        .info = &info,
        .limits = limits[0..limit_count],
        .frame_program = if (wants_program) &program else null,
    });
}

/// `uniformIdentity.destinations`: one row per identity row, with the facts
/// the bare `rows` list of names leaves out. This is a reflected field's
/// BINDING RANGE and its WGSL type — the half a host compares with a viewer's
/// `getUniforms()` — kept apart from the control table, which has no range,
/// and from the qualified-name grammar above. Provenance a host cannot act on
/// (the layout hash, the internal buffer id) is left out on purpose; the type
/// is the wire tag's own name, which is how WGSL and the runtime both spell it.
fn writeDestinationsJson(w: *std.Io.Writer, gpa: Allocator, table: *const IdentityTable) !void {
    try w.writeAll("[");
    for (table.rows, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        // A tag the compiler never writes reads as `unknown`, the wire's own
        // word for a type it could not reflect — never an unchecked cast.
        const leaf_type = std.enums.fromInt(pngine.uniform_table.UniformType, row.uniform_type) orelse .unknown;
        try w.writeAll("{\"qualifiedName\":");
        try writeQuoted(w, gpa, row.qualified_name);
        try w.writeAll(",\"legacyName\":");
        try writeQuoted(w, gpa, row.legacy_name);
        try w.writeAll(",\"buffer\":");
        try writeQuoted(w, gpa, row.buffer_name);
        try w.writeAll(",\"path\":");
        try writeQuoted(w, gpa, row.path);
        try w.writeAll(",\"type\":");
        try writeQuoted(w, gpa, @tagName(leaf_type));
        try w.print(",\"elemCount\":{d},\"offset\":{d},\"size\":{d},\"sliceOffset\":{d},\"sliceSize\":{d},\"pool\":", .{
            row.elem_count, row.offset, row.size, row.slice_offset, row.slice_size,
        });
        switch (row.pool) {
            .none => try w.writeAll("null"),
            .pooled => |members| try w.print("{{\"kind\":\"pooled\",\"members\":{d}}}", .{members}),
        }
        try w.writeAll(",\"lowerer\":");
        try writeQuoted(w, gpa, @tagName(row.lowerer));
        try w.writeAll(",\"module\":");
        try writeQuoted(w, gpa, row.module);
        try w.writeAll(",\"bindingVariable\":");
        try writeQuoted(w, gpa, row.binding_variable);
        try w.print(",\"group\":{d},\"binding\":{d}}}", .{ row.group, row.binding });
    }
    try w.writeByte(']');
}

/// The compiler just produced these bytes, so an unreadable payload is a
/// compiler bug, not a user error. It still must not read as success. Under
/// `--json` the envelope contract holds with a valid error object on stdout;
/// the human path prints the same sentence to stderr. Either way: exit 1.
fn reportUnreadablePayload(io: std.Io, opts: Options, err: anyerror) u8 {
    if (opts.json_output) {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(
            &buf,
            "{{\"status\":\"error\",\"registryVersion\":\"{s}\",\"message\":\"the compiled payload is unreadable ({s}); requirements cannot be reported\"}}\n",
            .{ capabilities.REGISTRY_VERSION, @errorName(err) },
        ) catch {
            std.debug.print("Error: the compiled payload is unreadable ({s}); requirements cannot be reported\n", .{@errorName(err)});
            return 1;
        };
        utils.writeStdout(io, line) catch {
            std.debug.print("Error: the compiled payload is unreadable ({s}); requirements cannot be reported\n", .{@errorName(err)});
            return 1;
        };
        return 1;
    }
    std.debug.print("Error: the compiled payload is unreadable ({s}); requirements cannot be reported\n", .{@errorName(err)});
    return 1;
}

/// Mirror of `bytecode/limits_table.MAX_LIMITS` for the stack view below. The
/// deserializer refuses a larger table, so the buffer cannot be overrun — and
/// taking the bound from the table itself means a future increase cannot leave
/// this mirror silently smaller.
const max_reported_limits: usize = pngine.limits_table.MAX_LIMITS;

/// One authored device limit, as the JSON envelope prints it.
const LimitView = struct { name: []const u8, value: u64 };

/// One line per resolved package instance, dependency post-order.
fn printPackages(list: pngine.dsl_sjon.Compiler.PackageList) void {
    if (list.items.items.len == 0) return;
    std.debug.print("  packages:\n", .{});
    for (list.items.items) |pkg| {
        std.debug.print("    {s}@{s} {s} ({s})\n", .{ pkg.name, pkg.version, pkg.integrity, pkg.path });
    }
}

/// The payload facts both output modes read. `info` lives until the caller's
/// compile-info teardown; `limits` points into the deserialized module, which
/// outlives the report call.
const Details = struct {
    info: *const pngine.dsl_sjon.Compiler.CompileInfo,
    limits: []const LimitView,
    /// The frame-program table, when the caller asked `--json` or `--verbose`
    /// (the two modes that print it); null for a `--target`-only run.
    frame_program: ?*const frame_program.Table = null,
};

/// The class of a compile failure, for the JSON envelope's `message`.
fn genericMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.ParseError => "parse failed",
        error.ValidationError => "validation failed",
        error.EmitError => "emit failed",
        error.FileReadError => "failed to read referenced file",
        error.OutOfMemory => "out of memory",
        else => "validation failed",
    };
}

/// Render a failed validation. Always exit 1.
fn reportFailure(
    gpa: Allocator,
    io: std.Io,
    opts: Options,
    diag: *const pngine.dsl_sjon.Compiler.Diag,
    err: anyerror,
) u8 {
    const msg = failureMessage(diag, genericMessage(err));

    if (opts.json_output) {
        // `diagnostics` is the structured, located array: SJON structural
        // rejects AND Emitter cross-validation checks both carry real line/col
        // (+ a code / WGSL-module tag), one entry per offending form — a
        // multi-shader document reports every broken shader, not just the first.
        // A genuinely unlocatable check — a used-but-unbound binding with no
        // SJON node, an unreadable file behind a hook-lowered form — stays an
        // unlocated headline and is omitted from the array, so `message` is
        // that refusal's whole report and carries the headline, not the class
        // string. (It used to carry the class string, and a document whose
        // only fault was a missing file answered `"emit failed"` with an
        // empty array — indistinguishable, to a gate, from having no answer.)
        var jbuf: [32 * 1024]u8 = undefined;
        const n = diag.writeJson(&jbuf);
        const quoted = std.json.Stringify.valueAlloc(gpa, msg, .{}) catch {
            std.debug.print("{s}: {s} (the JSON report could not be built)\n", .{ stdio.displayName(opts.input), msg });
            return 1;
        };
        defer gpa.free(quoted);
        var ubuf: [32 * 1024]u8 = undefined;
        const un = diag.writeJsonUnlocated(&ubuf);
        const line = std.fmt.allocPrint(
            gpa,
            "{{\"status\":\"error\",\"registryVersion\":\"{s}\",\"message\":{s},\"diagnostics\":{s},\"unlocated\":{s}}}\n",
            .{ capabilities.REGISTRY_VERSION, quoted, jbuf[0..n], ubuf[0..un] },
        ) catch {
            std.debug.print("{s}: {s} (the JSON report could not be built)\n", .{ stdio.displayName(opts.input), msg });
            return 1;
        };
        defer gpa.free(line);
        utils.writeStdout(io, line) catch {
            std.debug.print("{s}: {s} (the JSON report could not be written)\n", .{ stdio.displayName(opts.input), msg });
            return 1;
        };
    } else {
        std.debug.print("{s}: {s}\n", .{ stdio.displayName(opts.input), msg });
        printLocatedErrors(diag);
    }
    return 1;
}

/// The headline of a failed validation, for BOTH output modes: the Emitter's
/// domain-labeled message when it captured one (a WGSL error, an unreadable
/// file, an unbound binding), else the error class string. Located entries
/// are the detail; this is the one line that must never say less than the
/// terminal does.
fn failureMessage(diag: *const pngine.dsl_sjon.Compiler.Diag, generic: []const u8) []const u8 {
    std.debug.assert(generic.len > 0);
    return if (diag.set) diag.message() else generic;
}

/// Whether `--strict` turns a SUCCESSFUL validation into exit 1.
///
/// `dropped` counts as a failure on its own: the entries array is capped at
/// `Diag.MAX_ENTRIES`, so a non-zero `dropped` means what we can see is a
/// PREFIX. Reading zero warnings off a truncated list and reporting clean is
/// green-over-nothing — the flag exists to refuse exactly that.
fn strictFailure(strict: bool, warnings: u32, dropped: u32) bool {
    return strict and (warnings > 0 or dropped > 0);
}

/// Count the warning-severity entries the sink collected.
fn warningCount(diag: *const pngine.dsl_sjon.Compiler.Diag) u32 {
    std.debug.assert(diag.count <= pngine.dsl_sjon.Compiler.Diag.MAX_ENTRIES);
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < diag.count) : (i += 1) {
        if (diag.entries[i].severity == .warning) n += 1;
    }
    return n;
}

/// Render a successful validation — which can still carry advisory warnings
/// and a requested-target refusal. Exit 0 only when the document is clean (or
/// `--strict` is off) AND every requested target supports it.
///
/// Why `--strict` exists at all: a warning here is not always cosmetic. A
/// reflection-INFRA failure (realistically OOM inside wgslender) warns and
/// proceeds, and the emitted payload is complete but its uniform table is
/// missing that module's bindings — so `setUniform` silently no-ops at runtime,
/// far from the cause. Without this flag there was no way for the one command
/// whose job is answering "is this document sound?" to answer "I could not
/// check". `inspect` had `--strict` for the same reason; `validate` did not.
fn reportSuccess(
    gpa: Allocator,
    io: std.Io,
    opts: Options,
    diag: *const pngine.dsl_sjon.Compiler.Diag,
    details: ?Details,
) u8 {
    // A document is strictly clean only when nothing was reported AND nothing
    // was dropped. `dropped > 0` means the entries array is a PREFIX, so
    // "no warnings visible" cannot be told apart from "the sink filled up" —
    // and certifying clean off a truncated list is exactly the kind of
    // green-over-nothing this flag is meant to prevent.
    const warnings = warningCount(diag);
    const strict_fail = strictFailure(opts.strict, warnings, diag.dropped);
    var target_failed = false;

    if (opts.json_output) {
        // `--json` always asks for details in `runSjonValidation`; the assert is
        // the invariant, not a branch a caller can reach.
        std.debug.assert(details != null);
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        writeSuccessJson(&aw.writer, gpa, opts, diag, details.?) catch |err| {
            std.debug.print("Error: failed to serialize the validation report: {s}\n", .{@errorName(err)});
            return 1;
        };
        aw.writer.writeByte('\n') catch |err| {
            std.debug.print("Error: failed to finish the validation report: {s}\n", .{@errorName(err)});
            return 1;
        };
        utils.writeStdout(io, aw.writer.buffered()) catch |err| {
            std.debug.print("Error: failed to write the validation report: {s}\n", .{@errorName(err)});
            return 1;
        };
        // `--strict` changes ONLY the exit code; the envelope keeps `status:
        // "ok"` because the document IS valid — the warnings are already in
        // `diagnostics`, and a target refusal is a separate verdict. Making the
        // shape depend on a flag would cost every consumer more than it buys the
        // one running CI.
        {
            const d = details.?;
            const bits = reachedRows(d);
            for (opts.targets[0..opts.target_count]) |t| {
                if (!verdictFor(t.surface, bits).supported) target_failed = true;
            }
        }
        return if (strict_fail or target_failed) 1 else 0;
    }

    std.debug.print("{s}: OK\n", .{stdio.displayName(opts.input)});
    // The sink owns rendering (the compiler printed nothing), so surface
    // any collected warnings for the human too. Bounded by MAX_ENTRIES.
    var i: u32 = 0;
    while (i < diag.count) : (i += 1) {
        const e = diag.entries[i];
        if (e.severity != .warning) continue;
        std.debug.print("  warning: {s}\n", .{diag.entryMessage(e)});
    }
    if (diag.dropped > 0) {
        std.debug.print(
            "  ({d} further diagnostic(s) dropped — the sink caps at {d})\n",
            .{ diag.dropped, pngine.dsl_sjon.Compiler.Diag.MAX_ENTRIES },
        );
    }
    // Suppressed advisories are NOT warnings and must not read as any: they are
    // findings about an imported library, not about this document, and the
    // whole point is that a clean document reports clean. `--verbose` is where
    // someone asking what the linter did gets told; `--json` always carries the
    // count. Deliberately outside the `--strict` tally below.
    if (opts.verbose and diag.suppressed > 0) {
        std.debug.print(
            "  ({d} advisory finding(s) inside imported fragments not reported — " ++
                "a library declaration this document does not reach is not a finding about it)\n",
            .{diag.suppressed},
        );
    }

    if (details) |d| {
        if (opts.verbose) {
            // Every requirement the payload reaches, then every requested
            // target verdict. The default (non-verbose) failure output stays a
            // single line per refused target.
            printRequirements(d);
            printPackages(d.info.packages);
            // The identity table is what replaced the old ambiguity warning:
            // --verbose prints one line per row/ambiguity/conflict so the
            // deterministic last-parsed-wins behaviour stays visible instead
            // of silent. These lines report facts; they make no routing claim.
            printUniformIdentity(&d.info.identity);
            if (d.frame_program) |program| frame_program_report.printHuman(program);
        }
        if (opts.target_count > 0) {
            const bits = reachedRows(d);
            for (opts.targets[0..opts.target_count]) |t| {
                const name = capabilities.surfaceName(t.surface);
                const verdict = verdictFor(t.surface, bits);
                if (verdict.supported) {
                    if (opts.verbose) std.debug.print("  target {s}: supported\n", .{name});
                    continue;
                }
                target_failed = true;
                // Every refusal cites a stable id: a registry row, or the
                // `document.empty` pseudo requirement when the reached set is
                // empty. `verdictFor` sets both fields on every refusal.
                std.debug.assert(verdict.requirement != null and verdict.message != null);
                std.debug.print(
                    "  target {s}: {s} — {s}: {s}\n",
                    .{ name, @tagName(verdict.code), verdict.requirement.?, verdict.message.? },
                );
            }
        }
    }

    // Say WHY the exit code disagrees with the "OK" above — a CI log showing a
    // successful report and a failing command, with nothing joining them, is
    // how a flag like this gets blamed for flakiness.
    if (strict_fail) {
        std.debug.print(
            "  (--strict: {d} warning(s){s} → exit 1)\n",
            .{ warnings, if (diag.dropped > 0) " plus dropped diagnostics" else "" },
        );
    }
    if (target_failed) {
        std.debug.print("  (a requested target cannot execute this document → exit 1)\n", .{});
    }
    return if (strict_fail or target_failed) 1 else 0;
}

// ============================================================================
// Requirements and target verdicts
// ============================================================================

/// The registry rows this payload actually reaches, in registry order.
///
/// This command never reads arbitrary payload bytes: it compiles `.sjon`
/// through `compileWithOptions`, whose opcode set and selection facts come
/// from the emitter's one chokepoint. An unnamed/reserved opcode cannot arise
/// on this path, so the fail-closed taint R65 adds lives in the payload
/// reader (`inspect`), which does walk hostile bytes. If that changes, this
/// walk must collect the same unknown marker before claiming a verdict.
///
/// The union itself lives in `target_verdicts.zig` so `compile --target` and
/// `inspect --target` read the same rule (VGPU-02 R67).
fn reachedRows(details: Details) target_verdicts.Bits {
    return target_verdicts.reachedRows(
        details.info.opcodes,
        details.info.selection_facts,
        details.limits.len > 0,
    );
}

/// The first refusal in registry order, for the human line and the exit code.
fn verdictFor(surface: capabilities.Surface, bits: target_verdicts.Bits) TargetVerdict {
    return target_verdicts.verdictFor(surface, bits, null);
}

/// The payload facts one requirement row OWNS, for both output modes. WGSL
/// `enable` features are the shader module's payload, the authored limits
/// table is `device.limits`' payload, and every other row owns neither and
/// reports empty arrays rather than repeating a payload-wide fact it does not
/// use. One helper, so `--verbose` and `--json` cannot disagree.
const RowAttribution = struct {
    features: []const []const u8 = &.{},
    limits: []const LimitView = &.{},
};

fn attributionFor(row_index: usize, details: Details) RowAttribution {
    return .{
        .features = if (row_index == capabilities.resource_shader_index) details.info.features.items.items else &.{},
        .limits = if (row_index == capabilities.device_limits_index) details.limits else &.{},
    };
}

fn printRequirements(details: Details) void {
    const bits = reachedRows(details);
    var it = bits.iterator(.{});
    while (it.next()) |row_index| {
        const row = capabilities.REQUIREMENTS[row_index];
        const facts = attributionFor(row_index, details);
        std.debug.print("  requirement {s} (plugins: ", .{row.id});
        for (row.plugins, 0..) |plugin, i| {
            if (i > 0) std.debug.print(", ", .{});
            std.debug.print("{s}", .{plugin});
        }
        std.debug.print("; abi: ", .{});
        for (row.abi_requirements, 0..) |abi, i| {
            if (i > 0) std.debug.print(", ", .{});
            std.debug.print("{s}", .{abi});
        }
        if (facts.features.len > 0) {
            std.debug.print("; features: ", .{});
            for (facts.features, 0..) |feature, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}", .{feature});
            }
        }
        if (facts.limits.len > 0) {
            std.debug.print("; limits: ", .{});
            for (facts.limits, 0..) |limit, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}={d}", .{ limit.name, limit.value });
            }
        }
        std.debug.print(")\n", .{});
    }
}

fn writeQuoted(w: *std.Io.Writer, gpa: Allocator, value: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(quoted);
    try w.writeAll(quoted);
}

fn writeStringArray(w: *std.Io.Writer, gpa: Allocator, values: []const []const u8) !void {
    try w.writeByte('[');
    for (values, 0..) |value, i| {
        if (i > 0) try w.writeByte(',');
        try writeQuoted(w, gpa, value);
    }
    try w.writeByte(']');
}

/// One identity row, enough to see WHY a qualified name is disputed (range,
/// layout fingerprint, slot and provenance) without exposing raw pointers.
/// `layoutSignature` is a HEX STRING: it is a hash of the full 64-bit width
/// (real values exceed 2^53), and a JSON number would be rounded by
/// `JSON.parse` before any consumer could compare it. `offset` is physical;
/// `sliceOffset`/`sliceSize` are the bind-group entry's slice (0/0 = whole).
fn writeIdentityRowJson(
    w: *std.Io.Writer,
    gpa: Allocator,
    row: *const identity.IdentityRow,
) !void {
    try w.writeAll("{\"qualifiedName\":");
    try writeQuoted(w, gpa, row.qualified_name);
    try w.writeAll(",\"bufferName\":");
    try writeQuoted(w, gpa, row.buffer_name);
    try w.writeAll(",\"path\":");
    try writeQuoted(w, gpa, row.path);
    try w.writeAll(",\"module\":");
    try writeQuoted(w, gpa, row.module);
    try w.print(",\"group\":{d},\"binding\":{d},\"offset\":{d},\"size\":{d},\"sliceOffset\":{d},\"sliceSize\":{d},\"layoutSignature\":\"0x{x}\",\"pool\":", .{
        row.group, row.binding, row.offset, row.size, row.slice_offset, row.slice_size, row.layout_signature,
    });
    switch (row.pool) {
        .none => try w.writeAll("null"),
        .pooled => |members| try w.print("{{\"kind\":\"pooled\",\"members\":{d}}}", .{members}),
    }
    try w.writeAll(",\"lowerer\":");
    try writeQuoted(w, gpa, @tagName(row.lowerer));
    try w.writeByte('}');
}

/// The `uniformIdentity` block: every row's qualified name, the separate
/// control namespace, the pooled buffers (name + member count — a fact, not a
/// selection), every bare-name ambiguity, and every typed conflict. This is the
/// inspectable form of what replaced the old cross-buffer warning; it
/// deliberately makes no claim about which destination a bare name writes
/// (today's runtime is last-parsed-wins).
fn writeUniformIdentityJson(
    w: *std.Io.Writer,
    gpa: Allocator,
    table: *const IdentityTable,
) !void {
    try w.writeAll("{\"rows\":");
    try w.writeByte('[');
    for (table.rows, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        try writeQuoted(w, gpa, row.qualified_name);
    }
    try w.writeAll("],\"controls\":");
    try writeStringArray(w, gpa, table.controls);
    // One entry per pooled BUFFER (not per field), in first-row order. The
    // resolver slice picks the member; the table reports only that the
    // destination is pooled and how many members exist.
    try w.writeAll(",\"pools\":[");
    var first_pool = true;
    for (table.rows, 0..) |row, i| {
        switch (row.pool) {
            .none => continue,
            .pooled => |members| {
                var seen = false;
                for (table.rows[0..i]) |prev| {
                    if (prev.pool == .pooled and
                        std.mem.eql(u8, prev.buffer_name, row.buffer_name))
                    {
                        seen = true;
                        break;
                    }
                }
                if (seen) continue;
                if (!first_pool) try w.writeByte(',');
                first_pool = false;
                try w.writeAll("{\"bufferName\":");
                try writeQuoted(w, gpa, row.buffer_name);
                try w.print(",\"members\":{d}}}", .{members});
            },
        }
    }
    try w.writeAll("],\"ambiguities\":[");
    for (table.ambiguities, 0..) |amb, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"path\":");
        try writeQuoted(w, gpa, amb.path);
        try w.writeAll(",\"qualifiedNames\":");
        try writeStringArray(w, gpa, amb.qualified_names);
        try w.writeByte('}');
    }
    try w.writeAll("],\"conflicts\":[");
    for (table.conflicts, 0..) |conflict, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try writeQuoted(w, gpa, @tagName(conflict.kind));
        try w.writeAll(",\"left\":");
        try writeIdentityRowJson(w, gpa, &conflict.left);
        try w.writeAll(",\"right\":");
        try writeIdentityRowJson(w, gpa, &conflict.right);
        try w.writeByte('}');
    }
    try w.writeAll("],\"destinations\":");
    try writeDestinationsJson(w, gpa, table);
    try w.writeByte('}');
}

/// `--verbose`'s one-line-each rendering of the same table.
fn printUniformIdentity(table: *const IdentityTable) void {
    for (table.rows) |row| {
        std.debug.print("  identity row {s} (buffer '{s}', path '{s}', module '{s}')\n", .{
            row.qualified_name, row.buffer_name, row.path, row.module,
        });
    }
    for (table.ambiguities) |amb| {
        std.debug.print("  identity ambiguity {s}:", .{amb.path});
        for (amb.qualified_names, 0..) |name, i| {
            std.debug.print("{s}{s}", .{ if (i > 0) ", " else " ", name });
        }
        std.debug.print("\n", .{});
    }
    for (table.conflicts) |conflict| {
        std.debug.print("  identity conflict {s}: {s} vs {s} (offset {d}/{d}, size {d}/{d})\n", .{
            @tagName(conflict.kind),
            conflict.left.qualified_name,
            conflict.right.qualified_name,
            conflict.left.offset,
            conflict.right.offset,
            conflict.left.size,
            conflict.right.size,
        });
    }
}

/// The success envelope, additively extended (VGPU-02): the pre-existing keys
/// keep their shape, `requirements`/`dependencies` always describe a compiled
/// document, and `targets` is present only when the caller requested one.
fn writeSuccessJson(
    w: *std.Io.Writer,
    gpa: Allocator,
    opts: Options,
    diag: *const pngine.dsl_sjon.Compiler.Diag,
    details: Details,
) !void {
    var jbuf: [32 * 1024]u8 = undefined;
    const n = diag.writeJson(&jbuf);
    var ubuf: [32 * 1024]u8 = undefined;
    const un = diag.writeJsonUnlocated(&ubuf);
    try w.writeAll("{\"status\":\"ok\",\"registryVersion\":\"");
    try w.writeAll(capabilities.REGISTRY_VERSION);
    try w.writeAll("\",\"diagnostics\":");
    try w.writeAll(jbuf[0..n]);
    try w.writeAll(",\"unlocated\":");
    try w.writeAll(ubuf[0..un]);
    try w.print(",\"dropped\":{d},\"suppressed\":{d}", .{ diag.dropped, diag.suppressed });

    const bits = reachedRows(details);
    try w.writeAll(",\"requirements\":[");
    var first_row = true;
    var row_it = bits.iterator(.{});
    while (row_it.next()) |row_index| {
        const row = capabilities.REQUIREMENTS[row_index];
        if (!first_row) try w.writeByte(',');
        first_row = false;
        try w.writeAll("{\"id\":");
        try writeQuoted(w, gpa, row.id);
        // One attribution helper owns the "which row owns which payload fact"
        // rule, so this envelope and `--verbose` cannot disagree. Every row
        // but `resource.shader` reports no features; every row but
        // `device.limits` reports no limits.
        const facts = attributionFor(row_index, details);
        try w.writeAll(",\"features\":");
        try writeStringArray(w, gpa, facts.features);
        try w.writeAll(",\"limits\":[");
        for (facts.limits, 0..) |limit, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try writeQuoted(w, gpa, limit.name);
            try w.print(",\"value\":{d}}}", .{limit.value});
        }
        try w.writeAll("],\"plugins\":");
        try writeStringArray(w, gpa, row.plugins);
        try w.writeAll(",\"abi\":");
        try writeStringArray(w, gpa, row.abi_requirements);
        try w.writeByte('}');
    }
    try w.writeAll("],\"dependencies\":[");
    for (details.info.dependencies.items.items, 0..) |dep, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try writeQuoted(w, gpa, @tagName(dep.kind));
        try w.writeAll(",\"path\":");
        try writeQuoted(w, gpa, dep.path);
        // The digest of the bytes this read handed over, recorded at the read
        // seam — the same value the manifest carries, so a host can name a
        // document's input revision BEFORE baking (the Tide plan's step 1)
        // instead of hashing the files again and maybe seeing a later state.
        try w.writeAll(",\"sha256\":\"");
        for (dep.sha256) |byte| try w.print("{x:0>2}", .{byte});
        try w.print("\",\"size\":{d}", .{dep.size});
        if (dep.package_name) |pn| {
            try w.writeAll(",\"package\":{\"name\":");
            try writeQuoted(w, gpa, pn);
            try w.writeAll(",\"version\":");
            try writeQuoted(w, gpa, dep.package_version orelse "");
            try w.writeAll(",\"integrity\":");
            try writeQuoted(w, gpa, dep.package_integrity orelse "");
            try w.writeAll(",\"path\":");
            try writeQuoted(w, gpa, dep.package_path orelse "");
            try w.writeByte('}');
        }
        try w.writeByte('}');
    }
    // One name for the document and everything it read (the Tide plan's step
    // 1): a host records it with a description and compares it on a later run,
    // so a description made before an input moved cannot pass for a current one.
    try w.writeAll("],\"inputRevision\":\"");
    for (try details.info.dependencies.revision(gpa, details.info.document_sha256)) |byte| try w.print("{x:0>2}", .{byte});
    try w.writeAll("\",\"packages\":[");
    for (details.info.packages.items.items, 0..) |pkg, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, pkg.name);
        try w.writeAll(",\"version\":");
        try writeQuoted(w, gpa, pkg.version);
        try w.writeAll(",\"integrity\":");
        try writeQuoted(w, gpa, pkg.integrity);
        try w.writeAll(",\"path\":");
        try writeQuoted(w, gpa, pkg.path);
        try w.writeByte('}');
    }
    try w.writeByte(']');

    try w.writeAll(",\"uniformIdentity\":");
    try writeUniformIdentityJson(w, gpa, &details.info.identity);

    // The frame program (Clock production-fixture plan, §1 item 4): controls
    // with slot and default, guards with the work each arm selects, and each
    // frame's ordered steps — read off the document, nothing executed. It sits
    // beside the identity table it complements and never inside it.
    if (details.frame_program) |program| try frame_program_report.writeJson(w, gpa, program);

    if (opts.target_count > 0) {
        try w.writeAll(",\"targets\":[");
        for (opts.targets[0..opts.target_count], 0..) |target, target_i| {
            if (target_i > 0) try w.writeByte(',');
            try target_verdicts.writeTargetJson(w, capabilities.surfaceName(target.surface), target.surface, bits, null);
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

/// What a located entry's `line`:`col` is measured against, or empty when that
/// is the document the user named on the command line.
///
/// Two entry fields can answer, and they are not interchangeable. `shader` is a
/// WGSL module TAG and comes with a message that already spells the fragment
/// path ("WGSL error in './lib/x.wgsl' at 12:3 (assembled into …)"), so it wins
/// when both are set. `file` is a real path, and until `(import …)` it was only
/// ever set on entries of that first kind — which is why nothing printed it and
/// nothing missed it.
///
/// An imported document broke that: its diagnostics are SJON's own, worded
/// without any path, so an unlabelled `3:32` was printed under a headline
/// naming the ROOT — pointing at line 3 of a file that has two lines. The
/// location was right and the filename it implied was wrong, which is worse
/// than either alone (§411, verified by probe — no gate reads a line number).
fn locationPrefix(shader: []const u8, file: []const u8) []const u8 {
    return if (shader.len != 0) shader else file;
}

/// Whether an entry that repeats the headline word for word is still worth
/// printing, because it names a file the headline does not.
///
/// The refusals `(import …)` raises are written by the composer, which is the
/// FIRST writer, so the headline is that sentence and the entry is a duplicate
/// of it. Ordinarily that means "skip". But a refusal about an import nested
/// two documents deep is reported under a headline naming the ROOT — "top.sjon:
/// cannot read './ghost.sjon'" when it is `mid.sjon` that asks for it — and the
/// entry is the only thing that knows which document to open.
///
/// A shader tag disqualifies the repeat: on that path the message already reads
/// "WGSL error in './lib/x.wgsl' at 12:3", so reprinting adds a second copy of
/// what the reader just read. So does an empty file: the position is in the
/// document the headline already named.
fn repeatAddsAFile(shader: []const u8, file: []const u8) bool {
    return shader.len == 0 and file.len != 0;
}

/// Print the collected LOCATED error entries under the headline.
///
/// Without this a structural reject printed two words — "validation failed" —
/// while every diagnostic explaining it sat in the sink, reachable only
/// through `--json`. That is not an oversight in `diag.zig`: a structural
/// reject deliberately never claims the first-writer headline (`.set` is the
/// Emitter's WGSL-vs-SJON channel, and a negative test pins `!diag.set` for a
/// schema reject), so for those rejects the ENTRIES, not the headline, are the
/// human's whole report. The success path already prints its warnings this
/// way; the failure path just never printed its errors.
///
/// An entry repeating the headline is skipped — the WGSL path fills both, and
/// its message already spells its own file and line. The exception is
/// `repeatAddsAFile` below.
fn printLocatedErrors(diag: *const pngine.dsl_sjon.Compiler.Diag) void {
    std.debug.assert(diag.count <= pngine.dsl_sjon.Compiler.Diag.MAX_ENTRIES);
    var i: u32 = 0;
    while (i < diag.count) : (i += 1) {
        const e = diag.entries[i];
        if (e.severity != .err or e.line == 0) continue;
        const m = diag.entryMessage(e);
        const shader = diag.entryShader(e);
        const file = diag.entryFile(e);
        const path = diag.entryPath(e);
        if (diag.set and std.mem.eql(u8, m, diag.message()) and
            !repeatAddsAFile(shader, file)) continue;
        const where = locationPrefix(shader, file);
        if (where.len != 0) {
            if (path.len != 0) {
                std.debug.print("  {s}:{d}:{d}: {s} [{s}]\n", .{ where, e.line, e.col, m, path });
            } else {
                std.debug.print("  {s}:{d}:{d}: {s}\n", .{ where, e.line, e.col, m });
            }
        } else if (path.len != 0) {
            std.debug.print("  {d}:{d}: {s} [{s}]\n", .{ e.line, e.col, m, path });
        } else {
            std.debug.print("  {d}:{d}: {s}\n", .{ e.line, e.col, m });
        }
    }
    if (diag.dropped > 0) {
        std.debug.print(
            "  ({d} further diagnostic(s) dropped — the sink caps at {d})\n",
            .{ diag.dropped, pngine.dsl_sjon.Compiler.Diag.MAX_ENTRIES },
        );
    }
}

// ============================================================================
// Help
// ============================================================================

fn printHelp() void {
    // Derived from the registry, not hand-copied: adding or renaming a surface
    // cannot leave this listing stale.
    const surface_names = comptime blk: {
        var names: []const u8 = "";
        for (0..capabilities.surface_count) |i| {
            const surface: capabilities.Surface = @fromBackingInt(@intCast(i));
            if (i > 0) names = names ++ ", ";
            names = names ++ capabilities.surfaceName(surface);
        }
        break :blk names;
    };
    std.debug.print(
        \\PNGine Validate - Source-level validation
        \\
        \\Usage: pngine validate <input.sjon|-> [options]
        \\
        \\Validates source for correctness. Runs the full compiler pipeline with
        \\WGSL validation enabled, catching:
        \\  - Syntax errors (malformed forms, invalid tokens)
        \\  - Semantic errors (undefined references, schema violations, cycles)
        \\  - Shader errors (WGSL type errors, undefined symbols, uniformity)
        \\
        \\Also reports ADVISORY WGSL lint findings (wgslender's
        \\@wgslender/recommended pack: unused vars and bindings, dead and
        \\unreachable code, constant conditions, for-direction, duplicate cases,
        \\self-assignment, redundant casts). Advisory means advisory — findings
        \\print as warnings and, by default, never change the exit code — pass
        \\--strict to turn any warning into exit 1 (for CI).
        \\
        \\  An unused BINDING is the one worth acting on: `:layout auto` strips
        \\  bindings no entry point uses, which desyncs any (bind-group ...) that
        \\  binds them and otherwise surfaces only as an opaque abort at render
        \\  time.
        \\
        \\
        \\Options:
        \\  --json                 Output structured JSON
        \\  --target <name>        Check whether a named surface can execute the
        \\                         document. Repeatable. Names: {s}.
        \\                         A refusal is not a source error: status stays
        \\                         "ok" and the exit code is 1. An unknown name is
        \\                         a usage error, also exit 1.
        \\  --strict               Exit code 1 on warnings (for CI). Changes only
        \\                         the exit code — --json still reports status "ok"
        \\                         for a valid document, with the warnings in
        \\                         "diagnostics".
        \\  -v, --verbose          Show each validation phase
        \\  -h, --help             Show this help
        \\
        \\For bytecode-level inspection, use: pngine inspect <input>
        \\
        \\Examples:
        \\  pngine validate shader.sjon
        \\  pngine validate shader.sjon --json
        \\  pngine validate shader.sjon --verbose
        \\  pngine validate shader.sjon --strict     # fail CI on advisory findings
        \\  curl -s $url | pngine validate - --json
        \\
    , .{surface_names});
}

// ============================================================================
// Tests
// ============================================================================
//
// Discovered via `src/cli.zig`'s `test { _ = @import("cli/validate.zig"); }`
// block, so they run under the full `zig build test` (not `test-standalone`).
