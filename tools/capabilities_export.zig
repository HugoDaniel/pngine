//! Surface capability export golden runner (VGPU-02 item 1).
//!
//! Projects the source-owned registry in `src/capabilities.zig` into the two
//! generated artifacts:
//!
//!   - `schema/surface-capabilities.json` — the machine-readable matrix the
//!     next VGPU-02 task's `validate --target` / refusal sites will read.
//!   - `docs/capabilities.md` — the human matrix, with one row per requirement
//!     and one heading per requirement carrying its documentation anchor.
//!
//! Run modes (mirrors `tools/schema_export.zig`):
//!   - default: re-render from the registry and diff both committed files.
//!     Exits 1 on any drift — this is the build-time gate
//!     (`zig build capabilities-export`, joined to `test-standalone` and
//!     `drift`).
//!   - `--regen`: write both artifacts (`zig build capabilities-export --
//!     --regen`) after an intentional registry edit; review the diff and
//!     commit.
//!
//! The registry is imported as a module (never an `@embedFile` of generated
//! bytes), so the two artifacts can only ever be projections of the Zig
//! table. The JSON and the doc are rendered in the same pass, deliberately:
//! a matrix and a document that disagree would be worse than either missing.

const std = @import("std");
const capabilities = @import("pngine_capabilities");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const json_path = "schema/surface-capabilities.json";
const doc_path = "docs/capabilities.md";

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var regen = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--regen")) regen = true;
    }

    var stderr_buf: [4096]u8 = undefined;
    var stderr_file = Io.File.stderr();
    var stderr_writer = stderr_file.writer(io, &stderr_buf);
    defer stderr_writer.interface.flush() catch {};
    const stderr = &stderr_writer.interface;

    var json_aw: std.Io.Writer.Allocating = .init(gpa);
    defer json_aw.deinit();
    try renderJson(&json_aw.writer);

    var doc_aw: std.Io.Writer.Allocating = .init(gpa);
    defer doc_aw.deinit();
    try renderDoc(&doc_aw.writer);

    var any_diff = false;
    try handle(gpa, io, regen, stderr, json_path, json_aw.writer.buffered(), &any_diff);
    try handle(gpa, io, regen, stderr, doc_path, doc_aw.writer.buffered(), &any_diff);

    if (any_diff and !regen) {
        try stderr.writeAll(
            "capabilities-export: a committed artifact differs from src/capabilities.zig; " ++
                "run `zig build capabilities-export -- --regen` and commit the result\n",
        );
        return 1;
    }
    return 0;
}

/// The JSON key for a surface: `deep_inspect` is `deepInspect`; every other
/// name is already its own camelCase spelling.
fn surfaceJsonName(surface: capabilities.Surface) []const u8 {
    return switch (surface) {
        .deep_inspect => "deepInspect",
        else => @tagName(surface),
    };
}

/// The human label for a surface in the generated doc.
fn surfaceLabel(surface: capabilities.Surface) []const u8 {
    return switch (surface) {
        .deep_inspect => "deep inspect",
        else => @tagName(surface),
    };
}

/// Write one JSON string, escaping exactly what the generator must: quote,
/// backslash, and control characters. Mirrors
/// `cli/inspect/cmd_validator/params.zig:writeJsonEscaped`.
fn writeJsonEscaped(w: *std.Io.Writer, input: []const u8) !void {
    for (input) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\t' => try w.writeAll("\\t"),
            '\r' => try w.writeAll("\\r"),
            0x00...0x08, 0x0b...0x0c, 0x0e...0x1f => try w.print("\\u{X:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
}

fn writeJsonArray(w: *std.Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeByte('"');
        try writeJsonEscaped(w, item);
        try w.writeByte('"');
    }
    try w.writeByte(']');
}

/// The exact shape in the VGPU-02 brief: stable key order, 2-space indent,
/// trailing newline. `surfaces` keys follow the `Surface` enum's order.
fn renderJson(w: *std.Io.Writer) !void {
    try w.writeAll("{\n");
    try w.writeAll("  \"schemaVersion\": 1,\n");
    try w.writeAll("  \"registryVersion\": \"");
    try writeJsonEscaped(w, capabilities.REGISTRY_VERSION);
    try w.writeAll("\",\n");

    try w.writeAll("  \"surfaces\": [");
    inline for (@typeInfo(capabilities.Surface).@"enum".field_names, 0..) |field_name, i| {
        const surface: capabilities.Surface = @fromBackingInt(@intCast(i));
        if (i > 0) try w.writeAll(", ");
        try w.writeByte('"');
        try w.writeAll(surfaceJsonName(surface));
        try w.writeByte('"');
        _ = field_name;
    }
    try w.writeAll("],\n");

    try w.writeAll("  \"requirements\": [\n");
    for (capabilities.REQUIREMENTS, 0..) |row, row_i| {
        try w.writeAll("    {\n");
        try w.writeAll("      \"id\": \"");
        try writeJsonEscaped(w, row.id);
        try w.writeAll("\",\n");
        try w.writeAll("      \"summary\": \"");
        try writeJsonEscaped(w, row.summary);
        try w.writeAll("\",\n");
        try w.writeAll("      \"forms\": ");
        try writeJsonArray(w, row.forms);
        try w.writeAll(",\n");
        try w.writeAll("      \"opcodes\": ");
        try writeJsonArray(w, row.opcodes);
        try w.writeAll(",\n");
        try w.writeAll("      \"plugins\": ");
        try writeJsonArray(w, row.plugins);
        try w.writeAll(",\n");
        try w.writeAll("      \"abiRequirements\": ");
        try writeJsonArray(w, row.abi_requirements);
        try w.writeAll(",\n");

        try w.writeAll("      \"surfaces\": {\n");
        for (0..capabilities.surface_count) |i| {
            const surface: capabilities.Surface = @fromBackingInt(@intCast(i));
            try w.writeAll("        \"");
            try w.writeAll(surfaceJsonName(surface));
            try w.writeAll("\": \"");
            try w.writeAll(@tagName(row.surfaces[i]));
            try w.writeByte('"');
            if (i + 1 < capabilities.surface_count) try w.writeByte(',');
            try w.writeByte('\n');
        }
        try w.writeAll("      },\n");

        try w.writeAll("      \"reasonBySurface\": {\n");
        for (0..capabilities.surface_count) |i| {
            const surface: capabilities.Surface = @fromBackingInt(@intCast(i));
            try w.writeAll("        \"");
            try w.writeAll(surfaceJsonName(surface));
            try w.writeAll("\": \"");
            try writeJsonEscaped(w, row.reason_by_surface[i]);
            try w.writeByte('"');
            if (i + 1 < capabilities.surface_count) try w.writeByte(',');
            try w.writeByte('\n');
        }
        try w.writeAll("      },\n");

        try w.writeAll("      \"documentationAnchor\": \"#");
        try writeJsonEscaped(w, row.documentation_anchor);
        try w.writeAll("\"\n");
        try w.writeAll("    }");
        if (row_i + 1 < capabilities.REQUIREMENTS.len) try w.writeByte(',');
        try w.writeByte('\n');
    }
    try w.writeAll("  ],\n");

    try w.writeAll("  \"authoringOnly\": [\n");
    for (capabilities.AUTHORING_ONLY, 0..) |entry, i| {
        try w.writeAll("    {\n      \"form\": \"");
        try writeJsonEscaped(w, entry.form);
        try w.writeAll("\",\n      \"reason\": \"");
        try writeJsonEscaped(w, entry.reason);
        try w.writeAll("\"\n    }");
        if (i + 1 < capabilities.AUTHORING_ONLY.len) try w.writeByte(',');
        try w.writeByte('\n');
    }
    try w.writeAll("  ]\n");
    try w.writeAll("}\n");
}

fn writeDocCell(w: *std.Io.Writer, support: capabilities.Support) !void {
    try w.writeAll(switch (support) {
        .supported => "yes",
        .unsupported => "no",
        .unknown => "?",
    });
}

/// Device requirements are the plugin set plus any ABI export the payload
/// needs. Kept in its own column, never merged into surface support.
fn writeDeviceRequirements(w: *std.Io.Writer, row: capabilities.Requirement) !void {
    var wrote = false;
    for (row.plugins) |plugin| {
        if (wrote) try w.writeAll(", ");
        try w.writeAll(plugin);
        wrote = true;
    }
    if (row.abi_requirements.len > 0) {
        if (wrote) try w.writeAll("; ");
        try w.writeAll("ABI ");
        for (row.abi_requirements, 0..) |abi, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(abi);
        }
        wrote = true;
    }
    if (!wrote) try w.writeAll("none");
}

fn writeDocList(w: *std.Io.Writer, label: []const u8, items: []const []const u8) !void {
    try w.writeAll("- ");
    try w.writeAll(label);
    try w.writeAll(": ");
    if (items.len == 0) {
        try w.writeAll("(none)");
    } else {
        for (items, 0..) |item, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(item);
        }
    }
    try w.writeByte('\n');
}

/// The generated matrix. The preamble names the three separate concepts the
/// plan insists on: surface verdict, device verdict, and `unknown`.
fn renderDoc(w: *std.Io.Writer) !void {
    try w.print(
        \\# Surface capabilities
        \\
        \\Generated from `src/capabilities.zig` by `zig build capabilities-export -- --regen`.
        \\Do not edit this file by hand; edit the registry and regenerate.
        \\
        \\Registry version: **{s}**.
        \\
        \\A **surface verdict** answers "can this named pngine surface execute
        \\this requirement?". It is not a **device verdict**: the two are
        \\independent. A capable surface on a weak adapter can still refuse a
        \\device feature, a limit, or a texture format; a capable adapter does
        \\not make an exporter emit a command it cannot express. The
        \\**Device requirements** column is what the compiled payload asks of
        \\the adapter (plugins and ABI exports); it is never merged into the
        \\surface cells.
        \\
        \\A row is an **execution requirement**, and its `forms` list the
        \\forms that require it. A form-level claim therefore needs the
        \\requirement that form emits: `(buffer :data …)` appearing under a
        \\mini-supported row does not make `write_buffer` mini-supported —
        \\`queue.write-buffer` is the row that decides that, and mini refuses
        \\it.
        \\
        \\`yes` means the surface can execute the requirement; `no` means it
        \\refuses or cannot express it (the reason is on the requirement's
        \\section); `?` means the verdict has not been established from the
        \\code — never read it as support.
        \\
        \\`node` is `no` for every row: no headless renderer exists. The Node
        \\surface refuses `load`/`draw`/`readTexture` with
        \\`PngineCapabilityError` / `headless-backend-unavailable`.
        \\
        \\## Matrix
        \\
        \\
    , .{capabilities.REGISTRY_VERSION});

    try w.writeAll("| Requirement |");
    inline for (@typeInfo(capabilities.Surface).@"enum".field_values) |field_value| {
        const surface: capabilities.Surface = @fromBackingInt(@intCast(field_value));
        _ = surface;
        try w.writeAll(" ");
        try w.writeAll(surfaceLabel(@fromBackingInt(@intCast(field_value))));
        try w.writeAll(" |");
    }
    try w.writeAll(" Device requirements |\n");
    try w.writeAll("|---|");
    inline for (@typeInfo(capabilities.Surface).@"enum".field_names) |field_name| {
        _ = field_name;
        try w.writeAll("---|");
    }
    try w.writeAll("---|\n");

    for (capabilities.REQUIREMENTS) |row| {
        try w.writeAll("| [`");
        try w.writeAll(row.id);
        try w.writeAll("`](#");
        try w.writeAll(row.documentation_anchor);
        try w.writeAll(") |");
        for (0..capabilities.surface_count) |i| {
            try w.writeByte(' ');
            try writeDocCell(w, row.surfaces[i]);
            try w.writeAll(" |");
        }
        try w.writeByte(' ');
        try writeDeviceRequirements(w, row);
        try w.writeAll(" |\n");
    }
    try w.writeAll("\n## Requirements\n\n");

    for (capabilities.REQUIREMENTS) |row| {
        try w.writeAll("### <a id=\"");
        try w.writeAll(row.documentation_anchor);
        try w.writeAll("\"></a>");
        try w.writeAll(row.id);
        try w.writeAll("\n\n");
        try w.writeAll(row.summary);
        try w.writeAll("\n\n");
        try writeDocList(w, "Forms", row.forms);
        try writeDocList(w, "Opcodes", row.opcodes);
        try writeDocList(w, "Plugins", row.plugins);
        try writeDocList(w, "ABI exports", row.abi_requirements);
        try w.writeAll("\n| Surface | Verdict | Reason |\n|---|---|---|\n");
        for (0..capabilities.surface_count) |i| {
            const surface: capabilities.Surface = @fromBackingInt(@intCast(i));
            try w.writeAll("| ");
            try w.writeAll(surfaceLabel(surface));
            try w.writeAll(" | ");
            try w.writeAll(@tagName(row.surfaces[i]));
            try w.writeAll(" | ");
            try w.writeAll(row.reason_by_surface[i]);
            try w.writeAll(" |\n");
        }
        try w.writeByte('\n');
    }

    try w.writeAll(
        \\## Authoring-only forms
        \\
        \\These forms emit nothing of their own: constants, imports, descriptor
        \\fragments, data carriers, and sugar that lowers to a classified row.
        \\
        \\| Form | Reason |
        \\|---|---|
        \\
    );
    for (capabilities.AUTHORING_ONLY) |entry| {
        try w.writeAll("| `");
        try w.writeAll(entry.form);
        try w.writeAll("` | ");
        try w.writeAll(entry.reason);
        try w.writeAll(" |\n");
    }

    try w.writeAll(
        \\
        \\## Not-emitted opcodes
        \\
        \\Reserved wire slots with no requirement row. They are listed here so
        \\the inventory gate can prove every `OpCode` member is accounted for.
        \\
        \\| Opcode | Why it is not a requirement |
        \\|---|---|
        \\
    );
    for (capabilities.NOT_EMITTED) |entry| {
        try w.writeAll("| `");
        try w.writeAll(entry.name);
        try w.writeAll("` | ");
        try w.writeAll(entry.reason);
        try w.writeAll(" |\n");
    }
}

/// Write `bytes` to `path` (regen), or diff it against the committed file
/// (default), flagging `any_diff` and naming the first divergence.
fn handle(
    gpa: Allocator,
    io: Io,
    regen: bool,
    stderr: *Io.Writer,
    path: []const u8,
    bytes: []const u8,
    any_diff: *bool,
) !void {
    if (regen) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        try stderr.print("wrote {s} ({d} bytes)\n", .{ path, bytes.len });
        return;
    }
    const existing = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| {
        try stderr.print("capabilities-export: cannot read {s}: {s} (run with --regen)\n", .{ path, @errorName(err) });
        any_diff.* = true;
        return;
    };
    defer gpa.free(existing);
    if (std.mem.eql(u8, existing, bytes)) return;
    any_diff.* = true;
    try stderr.print(
        "capabilities-export: {s} differs (committed {d} bytes, fresh {d} bytes)\n",
        .{ path, existing.len, bytes.len },
    );
    try printFirstDiffLine(stderr, existing, bytes);
}

fn printFirstDiffLine(stderr: *Io.Writer, expected: []const u8, actual: []const u8) !void {
    var line: usize = 1;
    var col: usize = 1;
    const n = @min(expected.len, actual.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (expected[i] != actual[i]) break;
        if (expected[i] == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    try stderr.print("  first diff at line {d} col {d}\n", .{ line, col });
    const ctx: usize = 60;
    const lo: usize = if (i >= ctx) i - ctx else 0;
    const hi_e: usize = @min(expected.len, i + ctx);
    const hi_a: usize = @min(actual.len, i + ctx);
    try stderr.print("  expected: {s}\n", .{expected[lo..hi_e]});
    try stderr.print("  actual:   {s}\n", .{actual[lo..hi_a]});
}
