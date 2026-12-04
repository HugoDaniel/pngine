//! `pngine docs` and `pngine examples`: discovery of the installed content.
//!
//! The manifest is `content-manifest.json`, resolved in one order:
//!
//! 1. an explicit content root (the npm wrapper passes its own package root),
//!    reported as `source: installed`;
//! 2. the checkout's `npm/pngine/content-manifest.json`, found from the cwd
//!    upward, reported as `source: checkout`.
//!
//! Listing and show read only manifest-named files beneath the chosen root.
//! `docs --check` shells out to the shipped `bin/content.mjs` checker, the same
//! implementation the packed-consumer tier imports. The show path verifies a
//! listed file through one `verifyListedFile` comparator that mirrors the
//! checker's `verifyFile`: the same symlink/non-regular refusals and the same
//! byte/sha256 order, so show cannot accept what `--check` refuses.
//!
//! stdout carries only the artifact (`docs <name>`'s text, `examples <id>`'s
//! entry source, or a `--json` report). Text diagnostics and the source line go
//! to stderr, so `pngine docs sjon-reference | less` is clean.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const utils = @import("utils.zig");
const arg_reader = @import("arg_reader.zig");

pub const MANIFEST_NAME = "content-manifest.json";
pub const CONTENT_SCHEMA = "pngine-package-content-v1";
pub const DOCS_SCHEMA = "pngine-docs-v1";
pub const DOC_SCHEMA = "pngine-doc-v1";
pub const EXAMPLES_SCHEMA = "pngine-examples-v1";
pub const EXAMPLE_SCHEMA = "pngine-example-v1";

/// The manifest cap the package checker already enforces.
pub const max_manifest_bytes: usize = 64 * 1024;

pub const exit_usage: u8 = 1;
pub const exit_unavailable: u8 = 2;
pub const exit_manifest: u8 = 4;
pub const exit_mismatch: u8 = 8;
pub const exit_example_file: u8 = 9;

/// The nine surfaces the manifest records, in report order.
pub const SURFACES = [_][]const u8{
    "viewer", "dev", "core", "mini", "html", "play", "inspect", "native", "node",
};

const Source = enum { installed, checkout };

fn sourceLabel(source: Source) []const u8 {
    return @tagName(source);
}

const Resolved = struct {
    root: []const u8,
    source: Source,
};

const Refusal = struct {
    code: []const u8,
    message: []const u8,
    exit: u8,
};

const ResolveResult = union(enum) {
    ok: Resolved,
    refuse: Refusal,
};

const LoadResult = union(enum) {
    ok: Loaded,
    refuse: Refusal,
};

const Loaded = struct {
    root: []const u8,
    source: Source,
    manifest: std.json.Value,
};

pub const docs_help =
    \\Usage: pngine docs [--json] [--check] [--content-root <path>] [<name>]
    \\
    \\List the installed document set, print one document, or verify the
    \\installed content against content-manifest.json.
    \\
    \\  pngine docs                     list title, path, topics and bytes
    \\  pngine docs <name>              print one document to stdout
    \\  pngine docs docs/abi.md         the listed package path is accepted too
    \\  pngine docs --check             verify every listed file's bytes and sha256
    \\  pngine docs --json              the listing as a JSON report
    \\  pngine docs --check --json      the check as a JSON report
    \\
    \\--content-root <path> reads that package root instead of resolving the
    \\installed root/checkout. The npm wrapper passes it from its own location.
    \\
    \\Exit codes: 0 ok; 1 unknown name or bad arguments; 2 content unavailable;
    \\4 malformed manifest or unknown schema; 8 content mismatch.
    \\
;

pub const examples_help =
    \\Usage: pngine examples [--json] [--content-root <path>] [<id>]
    \\
    \\List the curated examples or print one example's entry source.
    \\
    \\  pngine examples                 list id, summary, topics, entry, files,
    \\                                  payload bytes, pixels and capabilities
    \\  pngine examples <id>            print the entry source to stdout
    \\  pngine examples <id> --json     that example's manifest record and files[]
    \\  pngine examples --json          the listing as a JSON report
    \\
    \\--content-root <path> reads that package root instead of resolving the
    \\installed root/checkout. The npm wrapper passes it from its own location.
    \\
    \\Exit codes: 0 ok; 1 unknown id or bad arguments; 2 content unavailable;
    \\4 malformed manifest or unknown schema; 8 content mismatch;
    \\9 a listed example file is missing.
    \\
;

pub fn runDocs(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (arg_reader.wantsHelp(args)) return arg_reader.printHelp(docs_help);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var json = false;
    var check = false;
    var content_root: ?[]const u8 = null;
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--content-root")) {
            content_root = reader.value() catch return arg_reader.missingValue(arg);
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            _ = arg_reader.unknownOption(arg);
            return exit_usage;
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }
    const name = reader.positional;

    if (check and name != null) {
        std.debug.print("Error: docs --check takes no document name\n", .{});
        return exit_usage;
    }
    if (check) return runCheck(arena, io, content_root, json);

    const loaded = switch (try loadManifest(arena, io, content_root)) {
        .ok => |loaded| loaded,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            DOCS_SCHEMA,
            null,
            null,
            refusal,
            json,
        ),
    };

    if (name) |doc_name| return showDoc(arena, io, loaded, doc_name, json);
    return listDocs(arena, io, loaded, json);
}

pub fn runExamples(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (arg_reader.wantsHelp(args)) return arg_reader.printHelp(examples_help);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var json = false;
    var content_root: ?[]const u8 = null;
    var reader = arg_reader.ArgReader.init(args);
    while (reader.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--content-root")) {
            content_root = reader.value() catch return arg_reader.missingValue(arg);
        } else if (arg_reader.ArgReader.isFlag(arg)) {
            _ = arg_reader.unknownOption(arg);
            return exit_usage;
        } else {
            reader.addPositional(arg) catch return arg_reader.duplicateInput();
        }
    }
    const id = reader.positional;

    const loaded = switch (try loadManifest(arena, io, content_root)) {
        .ok => |loaded| loaded,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            EXAMPLES_SCHEMA,
            null,
            null,
            refusal,
            json,
        ),
    };

    if (id) |example_id| return showExample(arena, io, loaded, example_id, json);
    return listExamples(arena, io, loaded, json);
}

// ============================================================================
// Resolution and loading
// ============================================================================

fn manifestExists(io: std.Io, root: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const manifest_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, MANIFEST_NAME }) catch return false;
    std.Io.Dir.accessAbsolute(io, manifest_path, .{}) catch return false;
    return true;
}

fn resolveContent(arena: Allocator, io: std.Io, explicit: ?[]const u8) !ResolveResult {
    if (explicit) |given| {
        const absolute = if (std.fs.path.isAbsolute(given))
            try arena.dupe(u8, given)
        else blk: {
            const cwd = try std.process.currentPathAlloc(io, arena);
            break :blk try std.fs.path.resolve(arena, &.{ cwd, given });
        };
        if (!manifestExists(io, absolute)) {
            return .{ .refuse = .{
                .code = "package-content-unavailable",
                .message = try std.fmt.allocPrint(
                    arena,
                    "no {s} at '{s}'; this package predates the content subset — reinstall pngine",
                    .{ MANIFEST_NAME, absolute },
                ),
                .exit = exit_unavailable,
            } };
        }
        return .{ .ok = .{ .root = absolute, .source = .installed } };
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    var dir: []const u8 = cwd;
    while (true) {
        const candidate = try std.fs.path.join(arena, &.{ dir, "npm", "pngine" });
        if (manifestExists(io, candidate)) {
            return .{ .ok = .{ .root = candidate, .source = .checkout } };
        }
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }

    return .{ .refuse = .{
        .code = "package-content-unavailable",
        .message = "no content-manifest.json in the installed package or a checkout; " ++
            "this package predates the content subset — reinstall pngine or run from the repository root",
        .exit = exit_unavailable,
    } };
}

fn loadManifest(arena: Allocator, io: std.Io, explicit: ?[]const u8) !LoadResult {
    const resolved = switch (try resolveContent(arena, io, explicit)) {
        .ok => |resolved| resolved,
        .refuse => |refusal| return .{ .refuse = refusal },
    };

    var dir = std.Io.Dir.openDirAbsolute(io, resolved.root, .{}) catch |err| {
        return .{ .refuse = .{
            .code = "package-content-unavailable",
            .message = try std.fmt.allocPrint(
                arena,
                "cannot open content root '{s}': {s}",
                .{ resolved.root, @errorName(err) },
            ),
            .exit = exit_unavailable,
        } };
    };
    defer dir.close(io);

    const text = dir.readFileAlloc(io, MANIFEST_NAME, arena, .limited(max_manifest_bytes)) catch |err| {
        return .{ .refuse = .{
            .code = if (err == error.StreamTooLong) "manifest-invalid" else "package-content-unavailable",
            .message = switch (err) {
                error.StreamTooLong => try std.fmt.allocPrint(
                    arena,
                    "{s} exceeds the {d}-byte manifest cap",
                    .{ MANIFEST_NAME, max_manifest_bytes },
                ),
                else => try std.fmt.allocPrint(
                    arena,
                    "cannot read {s} at '{s}': {s}",
                    .{ MANIFEST_NAME, resolved.root, @errorName(err) },
                ),
            },
            .exit = if (err == error.StreamTooLong) exit_manifest else exit_unavailable,
        } };
    };

    const parsed = std.json.parseFromSlice(std.json.Value, arena, text, .{}) catch |err| {
        return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: invalid JSON: {s}",
                .{ MANIFEST_NAME, @errorName(err) },
            ),
            .exit = exit_manifest,
        } };
    };
    const manifest = parsed.value;
    switch (manifest) {
        .object => {},
        else => return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s} is not a JSON object", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        } },
    }

    const schema = fieldString(manifest, "schema") orelse "<missing>";
    if (!std.mem.eql(u8, schema, CONTENT_SCHEMA)) {
        return .{ .refuse = .{
            .code = "manifest-schema-unknown",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: unknown schema '{s}' (expected '{s}')",
                .{ MANIFEST_NAME, schema, CONTENT_SCHEMA },
            ),
            .exit = exit_manifest,
        } };
    }

    return .{ .ok = .{
        .root = resolved.root,
        .source = resolved.source,
        .manifest = manifest,
    } };
}

// ============================================================================
// JSON-value helpers
// ============================================================================

fn fieldString(value: std.json.Value, key: []const u8) ?[]const u8 {
    switch (value) {
        .object => |object| {
            const field = object.get(key) orelse return null;
            return switch (field) {
                .string => |text| text,
                else => null,
            };
        },
        else => return null,
    }
}

fn fieldInteger(value: std.json.Value, key: []const u8) ?i64 {
    switch (value) {
        .object => |object| {
            const field = object.get(key) orelse return null;
            return switch (field) {
                .integer => |number| number,
                else => null,
            };
        },
        else => return null,
    }
}

fn fieldValue(value: std.json.Value, key: []const u8) ?std.json.Value {
    switch (value) {
        .object => |object| return object.get(key),
        else => return null,
    }
}

fn fieldArray(value: std.json.Value, key: []const u8) ?[]const std.json.Value {
    const field = fieldValue(value, key) orelse return null;
    return switch (field) {
        .array => |array| array.items,
        else => null,
    };
}

fn fieldObject(value: std.json.Value, key: []const u8) ?std.json.Value {
    const field = fieldValue(value, key) orelse return null;
    return switch (field) {
        .object => field,
        else => null,
    };
}

fn versionOf(manifest: std.json.Value) []const u8 {
    return fieldString(manifest, "version") orelse "";
}

fn isSafePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, '\\') != null) {
        return false;
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// The stable name used by `docs <name>`: the path below `docs/` without its
/// `.md` suffix, or `llms` for the package-root `llms.txt`.
fn docName(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, "llms.txt")) return "llms";
    if (std.mem.startsWith(u8, path, "docs/") and std.mem.endsWith(u8, path, ".md")) {
        return path["docs/".len .. path.len - ".md".len];
    }
    return path;
}

// ============================================================================
// Manifest shape validation (shared by list and show)
// ============================================================================

fn validateDocs(arena: Allocator, docs: []const std.json.Value) !?[]const u8 {
    for (docs, 0..) |doc, index| {
        const path = fieldString(doc, "path") orelse
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].path must be a string", .{ MANIFEST_NAME, index });
        if (!isSafePath(path)) {
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].path is unsafe", .{ MANIFEST_NAME, index });
        }
        if (fieldString(doc, "title") == null) {
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].title must be a string", .{ MANIFEST_NAME, index });
        }
        const topics = fieldArray(doc, "topics") orelse
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].topics must be an array", .{ MANIFEST_NAME, index });
        for (topics, 0..) |topic, topic_index| {
            switch (topic) {
                .string => {},
                else => return try std.fmt.allocPrint(
                    arena,
                    "{s}: docs[{d}].topics[{d}] must be a string",
                    .{ MANIFEST_NAME, index, topic_index },
                ),
            }
        }
        const bytes = fieldInteger(doc, "bytes") orelse
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].bytes must be an integer", .{ MANIFEST_NAME, index });
        if (bytes < 0) {
            return try std.fmt.allocPrint(arena, "{s}: docs[{d}].bytes must not be negative", .{ MANIFEST_NAME, index });
        }
    }
    return null;
}

fn validateStringList(arena: Allocator, values: []const std.json.Value, where: []const u8) !?[]const u8 {
    for (values, 0..) |value, index| {
        switch (value) {
            .string => {},
            else => return try std.fmt.allocPrint(
                arena,
                "{s}: {s}[{d}] must be a string",
                .{ MANIFEST_NAME, where, index },
            ),
        }
    }
    return null;
}

fn validateExamples(arena: Allocator, examples: []const std.json.Value) !?[]const u8 {
    for (examples, 0..) |example, index| {
        if (fieldString(example, "id") == null) {
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].id must be a string", .{ MANIFEST_NAME, index });
        }
        if (fieldString(example, "summary") == null) {
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].summary must be a string", .{ MANIFEST_NAME, index });
        }
        const topics = fieldArray(example, "topics") orelse
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].topics must be an array", .{ MANIFEST_NAME, index });
        if (try validateStringList(arena, topics, try std.fmt.allocPrint(arena, "examples[{d}].topics", .{index}))) |problem| {
            return problem;
        }
        const entry = fieldString(example, "entry") orelse
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].entry must be a string", .{ MANIFEST_NAME, index });
        if (!isSafePath(entry)) {
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].entry is unsafe", .{ MANIFEST_NAME, index });
        }
        const files = fieldArray(example, "files") orelse
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].files must be an array", .{ MANIFEST_NAME, index });
        if (files.len == 0) {
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].files must not be empty", .{ MANIFEST_NAME, index });
        }
        var entry_listed = false;
        for (files, 0..) |file, file_index| {
            const path = fieldString(file, "path") orelse
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].files[{d}].path must be a string",
                    .{ MANIFEST_NAME, index, file_index },
                );
            if (!isSafePath(path)) {
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].files[{d}].path is unsafe",
                    .{ MANIFEST_NAME, index, file_index },
                );
            }
            if (std.mem.eql(u8, path, entry)) entry_listed = true;
            const file_bytes = fieldInteger(file, "bytes") orelse
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].files[{d}].bytes must be an integer",
                    .{ MANIFEST_NAME, index, file_index },
                );
            if (file_bytes < 0) {
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].files[{d}].bytes must not be negative",
                    .{ MANIFEST_NAME, index, file_index },
                );
            }
            if (fieldString(file, "sha256") == null) {
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].files[{d}].sha256 must be a string",
                    .{ MANIFEST_NAME, index, file_index },
                );
            }
        }
        if (!entry_listed) {
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].entry '{s}' is not in files[]",
                .{ MANIFEST_NAME, index, entry },
            );
        }
        const derived = fieldObject(example, "derived") orelse
            return try std.fmt.allocPrint(arena, "{s}: examples[{d}].derived must be an object", .{ MANIFEST_NAME, index });
        const compile = fieldObject(derived, "compile") orelse
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].derived.compile must be an object",
                .{ MANIFEST_NAME, index },
            );
        const payload_bytes = fieldInteger(compile, "bytes") orelse
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].derived.compile.bytes must be an integer",
                .{ MANIFEST_NAME, index },
            );
        if (payload_bytes < 0) {
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].derived.compile.bytes must not be negative",
                .{ MANIFEST_NAME, index },
            );
        }
        const verification = fieldObject(example, "verification") orelse
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].verification must be an object",
                .{ MANIFEST_NAME, index },
            );
        const pixels = fieldString(verification, "pixels") orelse
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].verification.pixels must be a string",
                .{ MANIFEST_NAME, index },
            );
        if (!std.mem.eql(u8, pixels, "reference-only") and !std.mem.eql(u8, pixels, "unverified")) {
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].verification.pixels has an unknown value",
                .{ MANIFEST_NAME, index },
            );
        }
        const capabilities = fieldObject(example, "capabilities") orelse
            return try std.fmt.allocPrint(
                arena,
                "{s}: examples[{d}].capabilities must be an object",
                .{ MANIFEST_NAME, index },
            );
        for (SURFACES) |surface| {
            const verdict = fieldObject(capabilities, surface) orelse
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].capabilities.{s} is missing",
                    .{ MANIFEST_NAME, index, surface },
                );
            const supported = fieldValue(verdict, "supported") orelse
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].capabilities.{s}.supported is missing",
                    .{ MANIFEST_NAME, index, surface },
                );
            switch (supported) {
                .bool => {},
                else => return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].capabilities.{s}.supported must be a boolean",
                    .{ MANIFEST_NAME, index, surface },
                ),
            }
            const refusals = fieldArray(verdict, "refusals") orelse
                return try std.fmt.allocPrint(
                    arena,
                    "{s}: examples[{d}].capabilities.{s}.refusals must be an array",
                    .{ MANIFEST_NAME, index, surface },
                );
            if (try validateStringList(
                arena,
                refusals,
                try std.fmt.allocPrint(arena, "examples[{d}].capabilities.{s}.refusals", .{ index, surface }),
            )) |problem| {
                return problem;
            }
        }
    }
    return null;
}

fn docsOf(arena: Allocator, loaded: Loaded) !union(enum) { docs: []const std.json.Value, refuse: Refusal } {
    const docs = fieldArray(loaded.manifest, "docs") orelse {
        return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: docs must be an array", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        } };
    };
    if (docs.len == 0) {
        return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: docs must not be empty", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        } };
    }
    if (try validateDocs(arena, docs)) |problem| {
        return .{ .refuse = .{ .code = "manifest-invalid", .message = problem, .exit = exit_manifest } };
    }
    return .{ .docs = docs };
}

fn examplesOf(arena: Allocator, loaded: Loaded) !union(enum) { examples: []const std.json.Value, refuse: Refusal } {
    const examples = fieldArray(loaded.manifest, "examples") orelse {
        return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: examples must be an array", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        } };
    };
    if (examples.len == 0) {
        return .{ .refuse = .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: examples must not be empty", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        } };
    }
    if (try validateExamples(arena, examples)) |problem| {
        return .{ .refuse = .{ .code = "manifest-invalid", .message = problem, .exit = exit_manifest } };
    }
    return .{ .examples = examples };
}

// ============================================================================
// Listing
// ============================================================================

fn writeTopics(writer: *std.Io.Writer, topics: []const std.json.Value) !void {
    for (topics, 0..) |topic, index| {
        if (index != 0) try writer.writeAll(", ");
        switch (topic) {
            .string => |text| try writer.writeAll(text),
            else => unreachable,
        }
    }
}

fn listDocs(arena: Allocator, io: std.Io, loaded: Loaded, json: bool) !u8 {
    const docs = switch (try docsOf(arena, loaded)) {
        .docs => |docs| docs,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            DOCS_SCHEMA,
            loaded.source,
            versionOf(loaded.manifest),
            refusal,
            json,
        ),
    };
    const version = versionOf(loaded.manifest);
    if (version.len == 0) {
        return emitRefusal(arena, io, DOCS_SCHEMA, loaded.source, null, .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: version must be a string", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        }, json);
    }

    var output: std.Io.Writer.Allocating = .init(arena);
    defer output.deinit();

    if (json) {
        var stringify: std.json.Stringify = .{
            .writer = &output.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try stringify.beginObject();
        try stringify.objectField("schema");
        try stringify.write(DOCS_SCHEMA);
        try stringify.objectField("status");
        try stringify.write("ok");
        try stringify.objectField("source");
        try stringify.write(sourceLabel(loaded.source));
        try stringify.objectField("version");
        try stringify.write(version);
        try stringify.objectField("count");
        try stringify.write(docs.len);
        try stringify.objectField("docs");
        try stringify.beginArray();
        for (docs) |doc| {
            const path = fieldString(doc, "path").?;
            try stringify.beginObject();
            try stringify.objectField("name");
            try stringify.write(docName(path));
            try stringify.objectField("path");
            try stringify.write(path);
            try stringify.objectField("title");
            try stringify.write(fieldString(doc, "title").?);
            try stringify.objectField("topics");
            try stringify.beginArray();
            for (fieldArray(doc, "topics").?) |topic| {
                switch (topic) {
                    .string => |text| try stringify.write(text),
                    else => unreachable,
                }
            }
            try stringify.endArray();
            try stringify.objectField("bytes");
            try stringify.write(fieldInteger(doc, "bytes").?);
            try stringify.endObject();
        }
        try stringify.endArray();
        try stringify.endObject();
        try output.writer.writeAll("\n");
    } else {
        try output.writer.print("docs {d} at {s} (source: {s})\n", .{ docs.len, version, sourceLabel(loaded.source) });
        for (docs) |doc| {
            const path = fieldString(doc, "path").?;
            try output.writer.print("  {s}  {s}  {s}  {d} bytes  [", .{
                docName(path),
                fieldString(doc, "title").?,
                path,
                fieldInteger(doc, "bytes").?,
            });
            try writeTopics(&output.writer, fieldArray(doc, "topics").?);
            try output.writer.writeAll("]\n");
        }
    }

    utils.writeStdout(io, output.written()) catch {};
    return 0;
}

fn capabilityVerdict(capabilities: std.json.Value, surface: []const u8) []const u8 {
    const verdict = fieldObject(capabilities, surface) orelse return "unknown";
    const supported = fieldValue(verdict, "supported") orelse return "unknown";
    return switch (supported) {
        .bool => |value| if (value) "supported" else "refused",
        else => "unknown",
    };
}

fn listExamples(arena: Allocator, io: std.Io, loaded: Loaded, json: bool) !u8 {
    const examples = switch (try examplesOf(arena, loaded)) {
        .examples => |examples| examples,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            EXAMPLES_SCHEMA,
            loaded.source,
            versionOf(loaded.manifest),
            refusal,
            json,
        ),
    };
    const version = versionOf(loaded.manifest);
    if (version.len == 0) {
        return emitRefusal(arena, io, EXAMPLES_SCHEMA, loaded.source, null, .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(arena, "{s}: version must be a string", .{MANIFEST_NAME}),
            .exit = exit_manifest,
        }, json);
    }

    var output: std.Io.Writer.Allocating = .init(arena);
    defer output.deinit();

    if (json) {
        var stringify: std.json.Stringify = .{
            .writer = &output.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try stringify.beginObject();
        try stringify.objectField("schema");
        try stringify.write(EXAMPLES_SCHEMA);
        try stringify.objectField("status");
        try stringify.write("ok");
        try stringify.objectField("source");
        try stringify.write(sourceLabel(loaded.source));
        try stringify.objectField("version");
        try stringify.write(version);
        try stringify.objectField("count");
        try stringify.write(examples.len);
        try stringify.objectField("examples");
        try stringify.beginArray();
        for (examples) |example| {
            const entry = fieldString(example, "entry").?;
            const files = fieldArray(example, "files").?;
            const derived = fieldObject(example, "derived").?;
            const compile = fieldObject(derived, "compile").?;
            const verification = fieldObject(example, "verification").?;
            try stringify.beginObject();
            try stringify.objectField("id");
            try stringify.write(fieldString(example, "id").?);
            try stringify.objectField("summary");
            try stringify.write(fieldString(example, "summary").?);
            try stringify.objectField("topics");
            try stringify.beginArray();
            for (fieldArray(example, "topics").?) |topic| {
                switch (topic) {
                    .string => |text| try stringify.write(text),
                    else => unreachable,
                }
            }
            try stringify.endArray();
            try stringify.objectField("entry");
            try stringify.write(entry);
            try stringify.objectField("fileCount");
            try stringify.write(files.len);
            try stringify.objectField("payloadBytes");
            try stringify.write(fieldInteger(compile, "bytes").?);
            try stringify.objectField("pixels");
            try stringify.write(fieldString(verification, "pixels").?);
            try stringify.objectField("capabilities");
            try stringify.write(fieldObject(example, "capabilities").?);
            try stringify.endObject();
        }
        try stringify.endArray();
        try stringify.endObject();
        try output.writer.writeAll("\n");
    } else {
        try output.writer.print("examples {d} at {s} (source: {s})\n", .{
            examples.len,
            version,
            sourceLabel(loaded.source),
        });
        for (examples) |example| {
            const entry = fieldString(example, "entry").?;
            const files = fieldArray(example, "files").?;
            const derived = fieldObject(example, "derived").?;
            const compile = fieldObject(derived, "compile").?;
            const verification = fieldObject(example, "verification").?;
            const capabilities = fieldObject(example, "capabilities").?;
            try output.writer.print("  {s}  {s}\n", .{
                fieldString(example, "id").?,
                fieldString(example, "summary").?,
            });
            try output.writer.print(
                "    entry={s}  files={d}  payload={d} bytes  pixels={s}\n",
                .{ entry, files.len, fieldInteger(compile, "bytes").?, fieldString(verification, "pixels").? },
            );
            try output.writer.writeAll("    topics: ");
            try writeTopics(&output.writer, fieldArray(example, "topics").?);
            try output.writer.writeAll("\n    capabilities:");
            for (SURFACES) |surface| {
                try output.writer.print(" {s}={s}", .{ surface, capabilityVerdict(capabilities, surface) });
            }
            try output.writer.writeAll("\n");
        }
    }

    utils.writeStdout(io, output.written()) catch {};
    return 0;
}

// ============================================================================
// Show
// ============================================================================

/// The single listed-file comparator shared by `docs <name>` and
/// `examples <id>`. It mirrors `verifyFile` in `bin/content.mjs`: a symlink, any
/// other non-regular file, and a byte/hash mismatch are all refusals, and the
/// refusal order is the checker's. `ok` carries the verified bytes.
const ListedFile = union(enum) {
    ok: []const u8,
    missing,
    refuse: Refusal,
};

fn kindName(kind: std.Io.File.Kind) []const u8 {
    return @tagName(kind);
}

/// The kind a symlink target resolves to; `missing` for a dangling link.
fn symlinkTargetKind(dir: std.Io.Dir, io: std.Io, path: []const u8) []const u8 {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound => return "missing",
        else => return "unknown",
    };
    return kindName(stat.kind);
}

fn verifyListedFile(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
    expected_bytes: i64,
    expected_hash: []const u8,
    label: []const u8,
) !ListedFile {
    std.debug.assert(isSafePath(path));
    std.debug.assert(expected_bytes >= 0);

    var dir = std.Io.Dir.openDirAbsolute(io, root, .{}) catch |err| {
        return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot open content root '{s}': {s}",
                .{ label, root, @errorName(err) },
            ),
            .exit = exit_mismatch,
        } };
    };
    defer dir.close(io);

    const listed = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot stat '{s}': {s}",
                .{ label, path, @errorName(err) },
            ),
            .exit = exit_mismatch,
        } },
    };
    if (listed.kind == .sym_link) {
        return .{ .refuse = .{
            .code = "content-symlink",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: symlink {s} -> {s}",
                .{ label, path, symlinkTargetKind(dir, io, path) },
            ),
            .exit = exit_mismatch,
        } };
    }
    if (listed.kind != .file) {
        return .{ .refuse = .{
            .code = "content-not-regular",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: not a regular file {s} -> {s}",
                .{ label, path, kindName(listed.kind) },
            ),
            .exit = exit_mismatch,
        } };
    }

    var file = dir.openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop => return .{ .refuse = .{
            .code = "content-symlink",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: symlink {s} -> {s}",
                .{ label, path, symlinkTargetKind(dir, io, path) },
            ),
            .exit = exit_mismatch,
        } },
        else => return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot open '{s}': {s}",
                .{ label, path, @errorName(err) },
            ),
            .exit = exit_mismatch,
        } },
    };
    defer file.close(io);

    const opened = file.stat(io) catch |err| {
        return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot stat '{s}': {s}",
                .{ label, path, @errorName(err) },
            ),
            .exit = exit_mismatch,
        } };
    };
    if (opened.kind != .file) {
        return .{ .refuse = .{
            .code = "content-not-regular",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: not a regular file {s} -> {s}",
                .{ label, path, kindName(opened.kind) },
            ),
            .exit = exit_mismatch,
        } };
    }

    var file_reader = file.reader(io, &.{});
    const bytes = file_reader.interface.allocRemaining(arena, .limited(utils.max_file_size)) catch |err| switch (err) {
        error.ReadFailed => return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot read '{s}': {s}",
                .{ label, path, @errorName(file_reader.err orelse error.ReadFailed) },
            ),
            .exit = exit_mismatch,
        } },
        else => return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: cannot read '{s}': {s}",
                .{ label, path, @errorName(err) },
            ),
            .exit = exit_mismatch,
        } },
    };

    if (bytes.len != @as(usize, @intCast(expected_bytes))) {
        return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: bytes: {s}: manifest {d} != actual {d}",
                .{ label, path, expected_bytes, bytes.len },
            ),
            .exit = exit_mismatch,
        } };
    }
    const actual = actualHash(bytes);
    if (!std.mem.eql(u8, &actual, expected_hash)) {
        return .{ .refuse = .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(
                arena,
                "sha256: {s}: manifest {s} != actual {s}",
                .{ path, expected_hash, actual },
            ),
            .exit = exit_mismatch,
        } };
    }
    return .{ .ok = bytes };
}

fn actualHash(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn levenshtein(a: []const u8, b: []const u8) usize {
    const max = 256;
    if (a.len >= max or b.len >= max) return @max(a.len, b.len);
    var previous: [max]usize = undefined;
    var current: [max]usize = undefined;
    for (0..b.len + 1) |index| previous[index] = index;
    for (a, 0..) |left, i| {
        current[0] = i + 1;
        for (b, 0..) |right, j| {
            const cost: usize = if (left == right) 0 else 1;
            current[j + 1] = @min(
                @min(current[j] + 1, previous[j + 1] + 1),
                previous[j] + cost,
            );
        }
        @memcpy(previous[0 .. b.len + 1], current[0 .. b.len + 1]);
    }
    return previous[b.len];
}

const Closest = struct {
    name: []const u8,
    distance: usize,
};

fn closestDoc(docs: []const std.json.Value, name: []const u8) ?Closest {
    var best: ?Closest = null;
    for (docs) |doc| {
        const path = fieldString(doc, "path") orelse continue;
        const candidate = docName(path);
        const distance = @min(levenshtein(candidate, name), levenshtein(path, name));
        if (best == null or distance < best.?.distance) {
            best = .{ .name = candidate, .distance = distance };
        }
    }
    return best;
}

fn closestExample(examples: []const std.json.Value, id: []const u8) ?Closest {
    var best: ?Closest = null;
    for (examples) |example| {
        const candidate = fieldString(example, "id") orelse continue;
        const distance = levenshtein(candidate, id);
        if (best == null or distance < best.?.distance) {
            best = .{ .name = candidate, .distance = distance };
        }
    }
    return best;
}

fn showDoc(arena: Allocator, io: std.Io, loaded: Loaded, name: []const u8, json: bool) !u8 {
    const docs = switch (try docsOf(arena, loaded)) {
        .docs => |docs| docs,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            DOCS_SCHEMA,
            loaded.source,
            versionOf(loaded.manifest),
            refusal,
            json,
        ),
    };

    var found: ?std.json.Value = null;
    for (docs) |doc| {
        const path = fieldString(doc, "path") orelse continue;
        if (std.mem.eql(u8, name, path) or
            std.mem.eql(u8, name, docName(path)) or
            std.mem.eql(u8, name, fieldString(doc, "title") orelse ""))
        {
            found = doc;
            break;
        }
    }
    if (found == null) {
        const closest = closestDoc(docs, name);
        const message = if (closest) |match|
            try std.fmt.allocPrint(arena, "unknown doc '{s}'; closest match: '{s}'", .{ name, match.name })
        else
            try std.fmt.allocPrint(arena, "unknown doc '{s}'; the manifest lists no documents", .{name});
        return emitRefusal(arena, io, DOCS_SCHEMA, loaded.source, versionOf(loaded.manifest), .{
            .code = "unknown-doc",
            .message = message,
            .exit = exit_usage,
        }, json);
    }

    const doc = found.?;
    const path = fieldString(doc, "path").?;
    const expected_bytes = fieldInteger(doc, "bytes").?;
    const expected_hash = fieldString(doc, "sha256") orelse "";
    const bytes = switch (try verifyListedFile(
        arena,
        io,
        loaded.root,
        path,
        expected_bytes,
        expected_hash,
        "doc",
    )) {
        .ok => |bytes| bytes,
        .missing => return emitRefusal(arena, io, DOCS_SCHEMA, loaded.source, versionOf(loaded.manifest), .{
            .code = "content-mismatch",
            .message = try std.fmt.allocPrint(arena, "doc: missing {s}", .{path}),
            .exit = exit_mismatch,
        }, json),
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            DOCS_SCHEMA,
            loaded.source,
            versionOf(loaded.manifest),
            refusal,
            json,
        ),
    };

    if (json) {
        var output: std.Io.Writer.Allocating = .init(arena);
        defer output.deinit();
        var stringify: std.json.Stringify = .{
            .writer = &output.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try stringify.beginObject();
        try stringify.objectField("schema");
        try stringify.write(DOC_SCHEMA);
        try stringify.objectField("status");
        try stringify.write("ok");
        try stringify.objectField("source");
        try stringify.write(sourceLabel(loaded.source));
        try stringify.objectField("version");
        try stringify.write(versionOf(loaded.manifest));
        try stringify.objectField("doc");
        try stringify.beginObject();
        try stringify.objectField("name");
        try stringify.write(docName(path));
        try stringify.objectField("record");
        try stringify.write(doc);
        try stringify.objectField("text");
        try stringify.write(bytes);
        try stringify.endObject();
        try stringify.endObject();
        try output.writer.writeAll("\n");
        utils.writeStdout(io, output.written()) catch {};
    } else {
        std.debug.print("source: {s}\n", .{sourceLabel(loaded.source)});
        utils.writeStdout(io, bytes) catch {};
    }
    return 0;
}

fn showExample(arena: Allocator, io: std.Io, loaded: Loaded, id: []const u8, json: bool) !u8 {
    const examples = switch (try examplesOf(arena, loaded)) {
        .examples => |examples| examples,
        .refuse => |refusal| return emitRefusal(
            arena,
            io,
            EXAMPLES_SCHEMA,
            loaded.source,
            versionOf(loaded.manifest),
            refusal,
            json,
        ),
    };

    var found: ?std.json.Value = null;
    for (examples) |example| {
        if (std.mem.eql(u8, id, fieldString(example, "id") orelse "")) {
            found = example;
            break;
        }
    }
    if (found == null) {
        const closest = closestExample(examples, id);
        const message = if (closest) |match|
            try std.fmt.allocPrint(arena, "unknown example '{s}'; closest match: '{s}'", .{ id, match.name })
        else
            try std.fmt.allocPrint(arena, "unknown example '{s}'; the manifest lists no examples", .{id});
        return emitRefusal(arena, io, EXAMPLES_SCHEMA, loaded.source, versionOf(loaded.manifest), .{
            .code = "unknown-example",
            .message = message,
            .exit = exit_usage,
        }, json);
    }

    const example = found.?;
    const entry = fieldString(example, "entry").?;
    const label = try std.fmt.allocPrint(arena, "example {s}", .{id});
    var entry_bytes: ?[]const u8 = null;
    for (fieldArray(example, "files").?) |file| {
        const path = fieldString(file, "path").?;
        const expected_bytes = fieldInteger(file, "bytes").?;
        const expected_hash = fieldString(file, "sha256").?;
        const bytes = switch (try verifyListedFile(
            arena,
            io,
            loaded.root,
            path,
            expected_bytes,
            expected_hash,
            label,
        )) {
            .ok => |bytes| bytes,
            .missing => return emitRefusal(
                arena,
                io,
                EXAMPLES_SCHEMA,
                loaded.source,
                versionOf(loaded.manifest),
                .{
                    .code = "example-file-missing",
                    .message = try std.fmt.allocPrint(
                        arena,
                        "example '{s}': missing file '{s}'",
                        .{ id, path },
                    ),
                    .exit = exit_example_file,
                },
                json,
            ),
            .refuse => |refusal| return emitRefusal(
                arena,
                io,
                EXAMPLES_SCHEMA,
                loaded.source,
                versionOf(loaded.manifest),
                refusal,
                json,
            ),
        };
        if (std.mem.eql(u8, path, entry)) entry_bytes = bytes;
    }

    const source_bytes = entry_bytes orelse {
        return emitRefusal(arena, io, EXAMPLES_SCHEMA, loaded.source, versionOf(loaded.manifest), .{
            .code = "manifest-invalid",
            .message = try std.fmt.allocPrint(
                arena,
                "{s}: example '{s}' entry '{s}' was not verified",
                .{ MANIFEST_NAME, id, entry },
            ),
            .exit = exit_manifest,
        }, json);
    };

    if (json) {
        var output: std.Io.Writer.Allocating = .init(arena);
        defer output.deinit();
        var stringify: std.json.Stringify = .{
            .writer = &output.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try stringify.beginObject();
        try stringify.objectField("schema");
        try stringify.write(EXAMPLE_SCHEMA);
        try stringify.objectField("status");
        try stringify.write("ok");
        try stringify.objectField("source");
        try stringify.write(sourceLabel(loaded.source));
        try stringify.objectField("version");
        try stringify.write(versionOf(loaded.manifest));
        try stringify.objectField("example");
        try stringify.write(example);
        try stringify.endObject();
        try output.writer.writeAll("\n");
        utils.writeStdout(io, output.written()) catch {};
    } else {
        std.debug.print("source: {s}\n", .{sourceLabel(loaded.source)});
        utils.writeStdout(io, source_bytes) catch {};
    }
    return 0;
}

// ============================================================================
// The checker bridge
// ============================================================================

fn runCheck(arena: Allocator, io: std.Io, content_root: ?[]const u8, json: bool) !u8 {
    const resolved = switch (try resolveContent(arena, io, content_root)) {
        .ok => |resolved| resolved,
        .refuse => |refusal| return emitRefusal(arena, io, DOCS_SCHEMA, null, null, refusal, json),
    };

    const checker = try std.fs.path.join(arena, &.{ resolved.root, "bin", "content.mjs" });
    std.Io.Dir.accessAbsolute(io, checker, .{}) catch {
        return emitRefusal(arena, io, DOCS_SCHEMA, resolved.source, null, .{
            .code = "content-checker-unavailable",
            .message = try std.fmt.allocPrint(
                arena,
                "the shared content checker is missing at '{s}'; reinstall pngine",
                .{checker},
            ),
            .exit = exit_unavailable,
        }, json);
    };

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "node",
        checker,
        "--check",
        "--root",
        resolved.root,
        "--source",
        sourceLabel(resolved.source),
        "--cli-version",
        build_options.version,
        "--failure-exit",
        "8",
    });
    if (json) try argv.append(arena, "--json");

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        return emitRefusal(arena, io, DOCS_SCHEMA, resolved.source, null, .{
            .code = "content-checker-unavailable",
            .message = try std.fmt.allocPrint(
                arena,
                "cannot run the shared content checker with node: {s}",
                .{@errorName(err)},
            ),
            .exit = exit_unavailable,
        }, json);
    };
    const term = child.wait(io) catch |err| {
        return emitRefusal(arena, io, DOCS_SCHEMA, resolved.source, null, .{
            .code = "content-checker-unavailable",
            .message = try std.fmt.allocPrint(
                arena,
                "the shared content checker did not finish: {s}",
                .{@errorName(err)},
            ),
            .exit = exit_unavailable,
        }, json);
    };
    return switch (term) {
        .exited => |code| code,
        else => exit_unavailable,
    };
}

// ============================================================================
// Diagnostics
// ============================================================================

fn emitRefusal(
    arena: Allocator,
    io: std.Io,
    schema: []const u8,
    source: ?Source,
    version: ?[]const u8,
    refusal: Refusal,
    json: bool,
) !u8 {
    if (json) {
        var output: std.Io.Writer.Allocating = .init(arena);
        defer output.deinit();
        try std.json.Stringify.value(.{
            .schema = schema,
            .status = "error",
            .source = if (source) |resolved| sourceLabel(resolved) else null,
            .version = version,
            .@"error" = .{
                .code = refusal.code,
                .message = refusal.message,
            },
        }, .{ .whitespace = .indent_2 }, &output.writer);
        try output.writer.writeAll("\n");
        utils.writeStdout(io, output.written()) catch {};
    } else {
        std.debug.print("Error: {s} (code: {s})\n", .{ refusal.message, refusal.code });
    }
    return refusal.exit;
}

// ============================================================================
// Tests
// ============================================================================
