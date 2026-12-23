//! Plain-WGSL package manifests: strict parsing, content-addressed instances,
//! and the explicit `node_modules` locator.
//!
//! ## Design
//!
//! - **One manifest per package root**, `pngine.package.json`, data-only JSON.
//!   There is no per-file manifest and no executable surface: the parser refuses
//!   an unknown key at every level rather than treating it as forward-compatible.
//! - **The manifest names files; paths are package-root-relative.** The lexical
//!   rules in `file_resolver.normalise` still apply, measured against the
//!   package root. The resolver joins that root with the manifest-relative file
//!   and reads through the original compile-root `FileResolver`, so the
//!   symlink refusal keeps covering every component below the compile root.
//! - **Identity is content, not a path.** An instance is
//!   `(name, exact version, sha256-…)`; the digest is computed here from a
//!   canonical JSON encoding of the manifest plus every distinct declared
//!   fragment file, framed unambiguously and sorted by normalised
//!   package-relative path.
//! - **No semver solving and no conditional exports.** A dependency names one
//!   exact version. The locator is nearest-first, bounded at the compile root.
//!
//! ## Invariants
//!
//! - A refusal sets `Issue.code`, `Issue.field()` and `Issue.message()`; the
//!   caller turns those into its own located diagnostic. No file path is opened
//!   before the specifier's own grammar and the manifest's own shape are useful.
//! - Every returned `Manifest` owns all of its bytes; `deinit` is the one
//!   teardown.
//! - The digest never includes absolute install paths, dependency contents,
//!   timestamps, or JSON formatting.

const std = @import("std");
const builtin = @import("builtin");

const file_resolver = @import("file_resolver.zig");
const fragments = @import("fragments.zig");

const Allocator = std.mem.Allocator;

/// Test-only operation counters. The branches are comptime-pruned outside a
/// test build, so production pays nothing; the tests reset them and assert the
/// work stayed linear. They count successful index probes at the call site, not
/// hash-table internals, which keeps the expected values deterministic.
var test_index_probes: u64 = 0;
var test_path_index_probes: u64 = 0;

pub const MANIFEST_NAME = "pngine.package.json";

/// Byte ceiling on one manifest. A package declaration is data, not a program;
/// 256 KiB is orders of magnitude past a real export/fragment table and small
/// enough that the strict JSON pass is cheap.
pub const MAX_MANIFEST_BYTES: u32 = 256 * 1024;

/// Byte ceiling on one declared fragment source. Matches the Emitter's
/// `MAX_WGSL_FILE_BYTES`; a package does not get a larger WGSL ceiling than a
/// document-authored `:file`.
pub const MAX_SOURCE_BYTES: u32 = 1024 * 1024;

/// Distinct resolved package instances per compile. The cap bounds both the
/// locator and the dependency walk; an expansion bomb is a refusal, not a hang.
pub const MAX_INSTANCES: u32 = 64;

/// Bounds mirrored from the fragment assembler / schema, so a package cannot
/// declare a graph the assembler has no room for.
pub const MAX_FRAGMENTS: u32 = fragments.MAX_FRAGMENTS;
pub const MAX_IMPORTS: u32 = fragments.MAX_IMPORTS;
pub const MAX_NAMES: u32 = 64;
pub const MAX_EXPORTS: u32 = 64;
pub const MAX_DEPENDENCIES: u32 = 64;

/// Longest package specifier this resolver accepts. A specifier is a name and
/// an optional subpath, never a path a document may climb with.
pub const MAX_SPECIFIER: u32 = 256;

/// Sentinel for "this fragment entry belongs to no package".
pub const no_instance: u32 = std.math.maxInt(u32);

/// A registry refusal. The caller formats these; nothing here prints.
pub const Issue = struct {
    code: []const u8 = "",
    field_buf: [512]u8 = undefined,
    field_len: u32 = 0,
    msg_buf: [1024]u8 = undefined,
    msg_len: u32 = 0,
    /// The file a read refusal is ABOUT, when it is one (`missing_file` and
    /// its siblings): the path the resolver tried, as the issue's own copy.
    /// Every read site frees the path it built on its failure path, and the
    /// refusal is reported only after the resolver returns, so a borrowed
    /// slice would be read after free. Empty for every refusal that is about a
    /// manifest's content or the graph rather than a file, and for a path
    /// longer than the resolver's own limit, which it refuses for its length
    /// without ever trying to read it; the sentence carries what of such a
    /// path fits. Read it through `requestedPath`.
    requested_buf: [file_resolver.MAX_PATH]u8 = undefined,
    requested_len: u32 = 0,
    /// Where a path this resolver TRIED and could not read is recorded, for a
    /// caller that asked to watch it. Null for every other caller.
    unresolved: ?*file_resolver.UnresolvedList = null,
    /// Valid exactly when `unresolved` is set.
    gpa: Allocator = undefined,
    /// The form that introduced the resolution — the `(wgsl … :package …)` —
    /// so every attempted path is reported where the author named it. The
    /// caller sets these; zero means no location and an empty `referrer` is
    /// the root document. `referrer` borrows the composition's file table.
    line: u32 = 0,
    col: u32 = 0,
    referrer: []const u8 = "",

    /// The path a read refusal is about, or empty when the refusal is not about
    /// a file. It outlives the read that failed and the resolver that made it.
    pub fn requestedPath(self: *const Issue) []const u8 {
        std.debug.assert(self.requested_len <= self.requested_buf.len);
        return self.requested_buf[0..self.requested_len];
    }

    pub fn clear(self: *Issue) void {
        // The sink and the introduction describe the CALLER, not the refusal,
        // so they outlive one resolution.
        const unresolved = self.unresolved;
        const gpa = self.gpa;
        const line = self.line;
        const col = self.col;
        const referrer = self.referrer;
        self.* = .{};
        self.unresolved = unresolved;
        self.gpa = gpa;
        self.line = line;
        self.col = col;
        self.referrer = referrer;
    }

    /// Record a refusal. `code` is a stable machine key; `field` is a
    /// JSON-pointer-ish path (`$.fragments.noise.file`, `$[2]`).
    pub fn fail(
        self: *Issue,
        comptime code: []const u8,
        comptime field_fmt: []const u8,
        field_args: anytype,
        comptime msg_fmt: []const u8,
        msg_args: anytype,
    ) void {
        self.code = code;
        var fw: std.Io.Writer = .fixed(&self.field_buf);
        fw.print(field_fmt, field_args) catch {};
        self.field_len = @intCast(fw.buffered().len);
        var mw: std.Io.Writer = .fixed(&self.msg_buf);
        mw.print(msg_fmt, msg_args) catch {};
        self.msg_len = @intCast(mw.buffered().len);
    }

    pub fn field(self: *const Issue) []const u8 {
        return self.field_buf[0..self.field_len];
    }

    pub fn message(self: *const Issue) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }
};

pub const ParseError = error{ InvalidManifest, OutOfMemory, WriteFailed };

// --- the manifest -----------------------------------------------------------

pub const Import = union(enum) {
    /// A local `fragments` key, by name.
    fragment: []u8,
    /// A declared dependency, by specifier (name plus optional subpath).
    package: []u8,
};

pub const FragmentSpec = struct {
    key: []u8,
    /// Normalised package-root-relative path; always ends `.wgsl`.
    file: []u8,
    imports: []Import,
    requires: [][]u8,
};

pub const Export = struct {
    /// `.` or `./subpath`.
    key: []u8,
    /// A declared `fragments` key.
    fragment: []u8,
};

pub const Dependency = struct {
    /// A package name (never a specifier with a subpath).
    name: []u8,
    /// One exact semantic version string.
    version: []u8,
    /// The expectation, when the manifest supplies one. The resolver always
    /// computes the actual digest and reports it.
    integrity: ?[]u8,
};

pub const Manifest = struct {
    name: []u8,
    version: []u8,
    exports: []Export,
    fragments: []FragmentSpec,
    dependencies: []Dependency,

    /// Name -> index into the corresponding slice, built once at the end of
    /// parsing. These are the difference between validation/preparation being
    /// linear and being O(fragments × imports × fragments): every lookup below
    /// is one hash probe instead of a scan. Keys borrow the slices above, so
    /// they stay valid through every move of this struct.
    fragment_index: std.StringHashMapUnmanaged(u32) = .empty,
    dependency_index: std.StringHashMapUnmanaged(u32) = .empty,
    export_index: std.StringHashMapUnmanaged(u32) = .empty,

    pub const empty: Manifest = .{
        .name = &.{},
        .version = &.{},
        .exports = &.{},
        .fragments = &.{},
        .dependencies = &.{},
    };

    pub fn deinit(self: *Manifest, gpa: Allocator) void {
        self.fragment_index.deinit(gpa);
        self.dependency_index.deinit(gpa);
        self.export_index.deinit(gpa);
        gpa.free(self.name);
        gpa.free(self.version);
        for (self.exports) |e| {
            gpa.free(e.key);
            gpa.free(e.fragment);
        }
        gpa.free(self.exports);
        for (self.fragments) |f| {
            gpa.free(f.key);
            gpa.free(f.file);
            for (f.imports) |imp| switch (imp) {
                .fragment => |s| gpa.free(s),
                .package => |s| gpa.free(s),
            };
            gpa.free(f.imports);
            for (f.requires) |r| gpa.free(r);
            gpa.free(f.requires);
        }
        gpa.free(self.fragments);
        for (self.dependencies) |d| {
            gpa.free(d.name);
            gpa.free(d.version);
            if (d.integrity) |i| gpa.free(i);
        }
        gpa.free(self.dependencies);
        self.* = undefined;
    }

    /// Build the fragment and dependency lookup indexes once, after both
    /// slices are final. O(F + D) expected time and space; no later operation
    /// scans a slice to find a key.
    fn buildNameIndexes(self: *Manifest, gpa: Allocator) ParseError!void {
        for (self.fragments, 0..) |f, i| {
            self.fragment_index.put(gpa, f.key, @intCast(i)) catch return error.OutOfMemory;
        }
        for (self.dependencies, 0..) |d, i| {
            self.dependency_index.put(gpa, d.name, @intCast(i)) catch return error.OutOfMemory;
        }
    }

    /// Build the export lookup index once the export slice is final.
    fn buildExportIndex(self: *Manifest, gpa: Allocator) ParseError!void {
        for (self.exports, 0..) |e, i| {
            self.export_index.put(gpa, e.key, @intCast(i)) catch return error.OutOfMemory;
        }
    }

    pub fn fragmentIndex(self: *const Manifest, key: []const u8) ?u32 {
        if (builtin.is_test) test_index_probes += 1;
        return self.fragment_index.get(key);
    }

    pub fn dependencyIndex(self: *const Manifest, name: []const u8) ?u32 {
        if (builtin.is_test) test_index_probes += 1;
        return self.dependency_index.get(name);
    }

    pub fn exportIndex(self: *const Manifest, key: []const u8) ?u32 {
        if (builtin.is_test) test_index_probes += 1;
        return self.export_index.get(key);
    }

    pub fn fragment(self: *const Manifest, key: []const u8) ?*const FragmentSpec {
        const i = self.fragmentIndex(key) orelse return null;
        std.debug.assert(i < self.fragments.len);
        return &self.fragments[i];
    }

    pub fn dependency(self: *const Manifest, name: []const u8) ?*const Dependency {
        const i = self.dependencyIndex(name) orelse return null;
        std.debug.assert(i < self.dependencies.len);
        return &self.dependencies[i];
    }

    /// The fragment an export key names, or null when the key is not exported.
    pub fn exported(self: *const Manifest, key: []const u8) ?[]const u8 {
        const i = self.exportIndex(key) orelse return null;
        std.debug.assert(i < self.exports.len);
        return self.exports[i].fragment;
    }
};

/// A parsed package specifier: `<name>` or `@<scope>/<name>`, optionally
/// followed by `/subpath`. The name slices point into `text`.
pub const Specifier = struct {
    text: []const u8,
    name: []const u8,
    /// Null means export `.`; otherwise the export key is `./subpath`.
    subpath: ?[]const u8,

    pub fn exportKey(self: Specifier, buf: *[MAX_SPECIFIER + 2]u8) []const u8 {
        const sub = self.subpath orelse return ".";
        std.debug.assert(sub.len + 2 <= buf.len);
        buf[0] = '.';
        buf[1] = '/';
        @memcpy(buf[2..][0..sub.len], sub);
        return buf[0 .. sub.len + 2];
    }

    /// True when `export_key` (as written in a manifest) names this specifier's
    /// export.
    pub fn matchesExport(self: Specifier, export_key: []const u8) bool {
        const sub = self.subpath orelse return std.mem.eql(u8, export_key, ".");
        return export_key.len == sub.len + 2 and
            export_key[0] == '.' and export_key[1] == '/' and
            std.mem.eql(u8, export_key[2..], sub);
    }
};

fn isForbiddenSegmentByte(c: u8) bool {
    return c == 0 or c == '\n' or c == '\r' or c == '\\' or c == ':';
}

/// The segment grammar shared by a package specifier's subpath and an export
/// key. A segment is nonempty, is not `.`/`..`, and carries no forbidden byte
/// and no `@`: `parseSpecifier` reserves `@` for the leading scope marker, so
/// a subpath segment containing one can never be named. Export keys must
/// accept exactly what a specifier can spell, or a manifest can declare an
/// export that is unreachable.
fn pathSegmentIsValid(seg: []const u8) bool {
    if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    if (seg[0] == '@') return false;
    for (seg) |c| {
        if (c == '@' or isForbiddenSegmentByte(c)) return false;
    }
    return true;
}

/// Parse the explicit package-specifier grammar before any path is constructed.
/// Returned slices borrow `text`.
pub fn parseSpecifier(text: []const u8, issue: *Issue) ?Specifier {
    if (text.len == 0 or text.len > MAX_SPECIFIER) {
        issue.fail("package_specifier", "$.package", .{}, "a package specifier must be 1..{d} bytes", .{MAX_SPECIFIER});
        return null;
    }
    var segs: [MAX_SPECIFIER]struct { start: u32, len: u32 } = undefined;
    var seg_count: u32 = 0;
    var start: u32 = 0;
    var i: u32 = 0;
    while (i <= text.len) : (i += 1) {
        const at_end = i == text.len;
        if (!at_end and text[i] != '/') {
            // '@' is legal only as the first byte of a scoped first segment;
            // anywhere else it is a version/alias suffix, which v1 does not
            // interpret.
            if (text[i] == '@' and i != start) {
                issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' contains '@' outside a leading scope", .{text});
                return null;
            }
            if (isForbiddenSegmentByte(text[i])) {
                issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' contains a forbidden byte at {d}", .{ text, i });
                return null;
            }
            continue;
        }
        const seg = text[start..i];
        if (seg.len == 0) {
            issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' has an empty path segment", .{text});
            return null;
        }
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' has a '.' or '..' segment", .{text});
            return null;
        }
        if (seg_count == 0 and seg[0] == '@' and seg.len == 1) {
            issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' has an empty scope", .{text});
            return null;
        }
        if (seg_count > 0 and seg[0] == '@') {
            issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' puts '@' in a subpath segment", .{text});
            return null;
        }
        if (seg_count == MAX_SPECIFIER) {
            issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' has too many segments", .{text});
            return null;
        }
        segs[seg_count] = .{ .start = start, .len = @intCast(seg.len) };
        seg_count += 1;
        start = i + 1;
    }
    const scoped = segs[0].len > 0 and text[segs[0].start] == '@';
    const name_parts: u32 = if (scoped) 2 else 1;
    if (seg_count < name_parts) {
        issue.fail("package_specifier", "$.package", .{}, "package specifier '{s}' is missing its package name", .{text});
        return null;
    }
    const name_end = segs[name_parts - 1].start + segs[name_parts - 1].len;
    const name = text[0..name_end];
    const subpath: ?[]const u8 = if (seg_count == name_parts) null else text[name_end + 1 ..];
    return .{ .text = text, .name = name, .subpath = subpath };
}

// --- strict JSON ------------------------------------------------------------

/// Reject a duplicate key anywhere in an object. `std.json.Value`'s object map
/// silently keeps the last duplicate, which would make two different manifests
/// hash the same; this pass is what makes duplicate keys a refusal.
fn detectDuplicateKeys(gpa: Allocator, bytes: []const u8, issue: *Issue) ParseError!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();

    const Ctx = struct {
        is_object: bool,
        expect_key: bool,
        path_len: u32,
        keys: std.StringHashMapUnmanaged(void) = .empty,
    };
    var stack: [32]Ctx = undefined;
    var depth: u32 = 0;
    var path: std.ArrayListUnmanaged(u8) = .empty;
    var pending_key: ?[]const u8 = null;

    while (true) {
        const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch {
            issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
            return error.InvalidManifest;
        };
        switch (tok) {
            .end_of_document => break,
            .object_begin, .array_begin => {
                if (depth == stack.len) {
                    issue.fail("manifest_too_deep", "$", .{}, "the manifest nests deeper than {d} containers", .{stack.len});
                    return error.InvalidManifest;
                }
                const is_obj = tok == .object_begin;
                var ctx = Ctx{
                    .is_object = is_obj,
                    .expect_key = is_obj,
                    .path_len = @intCast(path.items.len),
                };
                if (depth > 0 and stack[depth - 1].is_object) {
                    const key = pending_key orelse {
                        issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                        return error.InvalidManifest;
                    };
                    // Restore to the enclosing object's path on pop, not the
                    // enclosing CONTAINER's outer path: a grandchild object
                    // must not truncate its parent's own key path.
                    ctx.path_len = @intCast(path.items.len);
                    try path.append(arena, '.');
                    try path.appendSlice(arena, key);
                    pending_key = null;
                }
                stack[depth] = ctx;
                depth += 1;
            },
            .object_end, .array_end => {
                if (depth == 0) {
                    issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                    return error.InvalidManifest;
                }
                const ctx = stack[depth - 1];
                const want_obj = tok == .object_end;
                if (ctx.is_object != want_obj) {
                    issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                    return error.InvalidManifest;
                }
                if (ctx.is_object and ctx.expect_key == false) {
                    issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                    return error.InvalidManifest;
                }
                if (ctx.is_object) stack[depth - 1].keys.deinit(arena);
                path.shrinkRetainingCapacity(ctx.path_len);
                depth -= 1;
                if (depth > 0 and stack[depth - 1].is_object) stack[depth - 1].expect_key = true;
            },
            .string => |s| {
                if (depth > 0 and stack[depth - 1].is_object and stack[depth - 1].expect_key) {
                    const key = try arena.dupe(u8, s);
                    if (stack[depth - 1].keys.contains(key)) {
                        if (path.items.len == 0) {
                            issue.fail("duplicate_key", "$.{s}", .{key}, "duplicate JSON key '{s}' at $", .{key});
                        } else {
                            issue.fail(
                                "duplicate_key",
                                "${s}.{s}",
                                .{ path.items, key },
                                "duplicate JSON key '{s}' at ${s}",
                                .{ key, path.items },
                            );
                        }
                        return error.InvalidManifest;
                    }
                    try stack[depth - 1].keys.put(arena, key, {});
                    pending_key = key;
                    stack[depth - 1].expect_key = false;
                } else {
                    if (depth == 0) {
                        issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                        return error.InvalidManifest;
                    }
                    if (stack[depth - 1].is_object) stack[depth - 1].expect_key = true;
                }
            },
            else => {
                if (depth == 0) {
                    issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                    return error.InvalidManifest;
                }
                if (stack[depth - 1].is_object) {
                    if (stack[depth - 1].expect_key) {
                        issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
                        return error.InvalidManifest;
                    }
                    stack[depth - 1].expect_key = true;
                }
            },
        }
    }
    if (depth != 0) {
        issue.fail("malformed_json", "$", .{}, "the manifest ends inside a container", .{});
        return error.InvalidManifest;
    }
}

fn dup(gpa: Allocator, s: []const u8) ParseError![]u8 {
    return gpa.dupe(u8, s) catch error.OutOfMemory;
}

fn requireString(gpa: Allocator, obj: *const std.json.ObjectMap, key: []const u8, field: []const u8, issue: *Issue) ParseError![]u8 {
    const v = obj.getPtr(key) orelse {
        issue.fail("manifest_missing_key", "$.{s}", .{field}, "the manifest has no required key '{s}'", .{key});
        return error.InvalidManifest;
    };
    const s = switch (v.*) {
        .string => |s| s,
        else => {
            issue.fail("manifest_type", "$.{s}", .{field}, "'{s}' must be a string", .{key});
            return error.InvalidManifest;
        },
    };
    return dup(gpa, s);
}

fn checkUnknownKeys(obj: *const std.json.ObjectMap, allowed: []const []const u8, field: []const u8, issue: *Issue) ParseError!void {
    var it = obj.iterator();
    while (it.next()) |e| {
        var ok = false;
        for (allowed) |a| {
            if (std.mem.eql(u8, e.key_ptr.*, a)) {
                ok = true;
                break;
            }
        }
        if (!ok) {
            if (field.len == 0) {
                issue.fail("unknown_key", "$.{s}", .{e.key_ptr.*}, "unknown key '{s}' at $", .{e.key_ptr.*});
            } else {
                issue.fail("unknown_key", "$.{s}.{s}", .{ field, e.key_ptr.* }, "unknown key '{s}' at $.{s}", .{ e.key_ptr.*, field });
            }
            return error.InvalidManifest;
        }
    }
}

fn versionIsExact(text: []const u8) bool {
    _ = std.SemanticVersion.parse(text) catch return false;
    return true;
}

pub fn integrityIsValid(text: []const u8) bool {
    if (text.len != "sha256-".len + 64) return false;
    if (!std.mem.startsWith(u8, text, "sha256-")) return false;
    for (text["sha256-".len..]) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn exportKeyIsValid(key: []const u8) bool {
    if (std.mem.eql(u8, key, ".")) return true;
    if (!std.mem.startsWith(u8, key, "./") or key.len == 2) return false;
    var it = std.mem.splitScalar(u8, key[2..], '/');
    while (it.next()) |seg| {
        if (!pathSegmentIsValid(seg)) return false;
    }
    return true;
}

fn parseImport(gpa: Allocator, v: std.json.Value, field: []const u8, issue: *Issue) ParseError!Import {
    const obj = switch (v) {
        .object => |*o| o,
        else => {
            issue.fail("import_shape", "$.{s}", .{field}, "an import must be an object with exactly one of 'fragment' or 'package'", .{});
            return error.InvalidManifest;
        },
    };
    if (obj.count() != 1) {
        issue.fail("import_shape", "$.{s}", .{field}, "an import must be an object with exactly one of 'fragment' or 'package', not {d} keys", .{obj.count()});
        return error.InvalidManifest;
    }
    var it = obj.iterator();
    const e = it.next().?;
    const key = e.key_ptr.*;
    const val = switch (e.value_ptr.*) {
        .string => |s| s,
        else => {
            issue.fail("import_shape", "$.{s}.{s}", .{ field, key }, "an import's '{s}' value must be a string", .{key});
            return error.InvalidManifest;
        },
    };
    if (std.mem.eql(u8, key, "fragment")) {
        return .{ .fragment = try dup(gpa, val) };
    }
    if (std.mem.eql(u8, key, "package")) {
        var sp_issue: Issue = .{};
        _ = parseSpecifier(val, &sp_issue) orelse {
            issue.fail("package_specifier", "$.{s}.package", .{field}, "{s}", .{sp_issue.message()});
            return error.InvalidManifest;
        };
        return .{ .package = try dup(gpa, val) };
    }
    issue.fail("import_shape", "$.{s}.{s}", .{ field, key }, "an import key must be 'fragment' or 'package', got '{s}'", .{key});
    return error.InvalidManifest;
}

/// Parse and validate one `pngine.package.json`. The returned manifest owns
/// every slice it exposes.
pub fn parseManifest(gpa: Allocator, bytes: []const u8, issue: *Issue) ParseError!Manifest {
    issue.clear();
    if (bytes.len == 0) {
        issue.fail("manifest_empty", "$", .{}, "the manifest is empty", .{});
        return error.InvalidManifest;
    }
    if (bytes.len > MAX_MANIFEST_BYTES) {
        issue.fail("manifest_too_large", "$", .{}, "the manifest reaches the {d} byte limit", .{MAX_MANIFEST_BYTES});
        return error.InvalidManifest;
    }
    try detectDuplicateKeys(gpa, bytes, issue);

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{ .max_value_len = MAX_MANIFEST_BYTES }) catch {
        issue.fail("malformed_json", "$", .{}, "the manifest is not valid JSON", .{});
        return error.InvalidManifest;
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |*o| o,
        else => {
            issue.fail("manifest_type", "$", .{}, "the manifest root must be a JSON object", .{});
            return error.InvalidManifest;
        },
    };
    checkUnknownKeys(root, &.{ "format", "name", "version", "exports", "fragments", "dependencies" }, "", issue) catch return error.InvalidManifest;

    var out = Manifest.empty;
    errdefer out.deinit(gpa);

    // format
    {
        const v = root.getPtr("format") orelse {
            issue.fail("manifest_missing_key", "$.format", .{}, "the manifest has no required key 'format'", .{});
            return error.InvalidManifest;
        };
        const ok = switch (v.*) {
            .integer => |i| i == 1,
            .float => |f| f == 1.0,
            else => false,
        };
        if (!ok) {
            issue.fail("manifest_format", "$.format", .{}, "'format' must be exactly 1", .{});
            return error.InvalidManifest;
        }
    }

    out.name = try requireString(gpa, root, "name", "name", issue);
    {
        var sp_issue: Issue = .{};
        const spec = parseSpecifier(out.name, &sp_issue) orelse {
            issue.fail("manifest_name", "$.name", .{}, "the manifest name '{s}' is not a package name: {s}", .{ out.name, sp_issue.message() });
            return error.InvalidManifest;
        };
        if (spec.subpath != null or !std.mem.eql(u8, spec.name, out.name)) {
            issue.fail("manifest_name", "$.name", .{}, "the manifest name '{s}' must be a package name, not a specifier with a subpath", .{out.name});
            return error.InvalidManifest;
        }
    }
    out.version = try requireString(gpa, root, "version", "version", issue);
    if (!versionIsExact(out.version)) {
        issue.fail("manifest_version", "$.version", .{}, "the manifest version '{s}' is not one exact semantic version", .{out.version});
        return error.InvalidManifest;
    }

    // dependencies (optional)
    if (root.getPtr("dependencies")) |dv| {
        const dobj = switch (dv.*) {
            .object => |*o| o,
            else => {
                issue.fail("manifest_type", "$.dependencies", .{}, "'dependencies' must be an object", .{});
                return error.InvalidManifest;
            },
        };
        if (dobj.count() > MAX_DEPENDENCIES) {
            issue.fail("too_many_dependencies", "$.dependencies", .{}, "a package declares at most {d} dependencies", .{MAX_DEPENDENCIES});
            return error.InvalidManifest;
        }
        var deps: std.ArrayListUnmanaged(Dependency) = .empty;
        errdefer {
            for (deps.items) |d| {
                gpa.free(d.name);
                gpa.free(d.version);
                if (d.integrity) |i| gpa.free(i);
            }
            deps.deinit(gpa);
        }
        var it = dobj.iterator();
        while (it.next()) |e| {
            const dep_name = e.key_ptr.*;
            const dep_obj = switch (e.value_ptr.*) {
                .object => |*o| o,
                else => {
                    issue.fail("manifest_type", "$.dependencies.{s}", .{dep_name}, "dependency '{s}' must be an object", .{dep_name});
                    return error.InvalidManifest;
                },
            };
            const dep_field = std.fmt.allocPrint(gpa, "dependencies.{s}", .{dep_name}) catch return error.OutOfMemory;
            defer gpa.free(dep_field);
            checkUnknownKeys(dep_obj, &.{ "version", "integrity" }, dep_field, issue) catch return error.InvalidManifest;
            var sp_issue: Issue = .{};
            const spec = parseSpecifier(dep_name, &sp_issue) orelse {
                issue.fail("dependency_specifier", "$.dependencies.{s}", .{dep_name}, "dependency key '{s}' is not a package name: {s}", .{ dep_name, sp_issue.message() });
                return error.InvalidManifest;
            };
            if (spec.subpath != null) {
                issue.fail("dependency_specifier", "$.dependencies.{s}", .{dep_name}, "dependency key '{s}' must be a package name, not a specifier with a subpath", .{dep_name});
                return error.InvalidManifest;
            }
            if (std.mem.eql(u8, spec.name, out.name)) {
                issue.fail("self_dependency", "$.dependencies.{s}", .{dep_name}, "package '{s}' lists itself as a dependency", .{out.name});
                return error.InvalidManifest;
            }
            const version = try requireString(gpa, dep_obj, "version", dep_field, issue);
            var version_moved = false;
            errdefer if (!version_moved) gpa.free(version);
            if (!versionIsExact(version)) {
                issue.fail("dependency_version", "$.dependencies.{s}.version", .{dep_name}, "dependency '{s}' names version '{s}', which is not one exact semantic version", .{ dep_name, version });
                return error.InvalidManifest;
            }
            var integrity: ?[]u8 = null;
            if (dep_obj.getPtr("integrity")) |iv| {
                const is = switch (iv.*) {
                    .string => |s| s,
                    else => {
                        issue.fail("manifest_type", "$.dependencies.{s}.integrity", .{dep_name}, "'integrity' of '{s}' must be a string", .{dep_name});
                        return error.InvalidManifest;
                    },
                };
                if (!integrityIsValid(is)) {
                    issue.fail("dependency_integrity", "$.dependencies.{s}.integrity", .{dep_name}, "integrity of '{s}' must be 'sha256-' plus 64 lowercase hex digits", .{dep_name});
                    return error.InvalidManifest;
                }
                integrity = try dup(gpa, is);
            }
            var integrity_moved = integrity == null;
            errdefer if (!integrity_moved) gpa.free(integrity.?);
            const owned_name = try dup(gpa, dep_name);
            var name_moved = false;
            errdefer if (!name_moved) gpa.free(owned_name);
            try deps.append(gpa, .{
                .name = owned_name,
                .version = version,
                .integrity = integrity,
            });
            version_moved = true;
            integrity_moved = true;
            name_moved = true;
        }
        out.dependencies = try deps.toOwnedSlice(gpa);
    }

    // fragments (required)
    {
        const fv = root.getPtr("fragments") orelse {
            issue.fail("manifest_missing_key", "$.fragments", .{}, "the manifest has no required key 'fragments'", .{});
            return error.InvalidManifest;
        };
        const fobj = switch (fv.*) {
            .object => |*o| o,
            else => {
                issue.fail("manifest_type", "$.fragments", .{}, "'fragments' must be an object", .{});
                return error.InvalidManifest;
            },
        };
        if (fobj.count() == 0) {
            issue.fail("fragments_empty", "$.fragments", .{}, "a package declares at least one fragment", .{});
            return error.InvalidManifest;
        }
        if (fobj.count() > MAX_FRAGMENTS) {
            issue.fail("too_many_fragments", "$.fragments", .{}, "a package declares at most {d} fragments", .{MAX_FRAGMENTS});
            return error.InvalidManifest;
        }
        var frags: std.ArrayListUnmanaged(FragmentSpec) = .empty;
        errdefer {
            for (frags.items) |f| {
                gpa.free(f.key);
                gpa.free(f.file);
                for (f.imports) |imp| switch (imp) {
                    .fragment => |s| gpa.free(s),
                    .package => |s| gpa.free(s),
                };
                gpa.free(f.imports);
                for (f.requires) |r| gpa.free(r);
                gpa.free(f.requires);
            }
            frags.deinit(gpa);
        }
        var fit = fobj.iterator();
        while (fit.next()) |fe| {
            const key = fe.key_ptr.*;
            const field = try std.fmt.allocPrint(gpa, "fragments.{s}", .{key});
            defer gpa.free(field);
            if (key.len == 0 or key.len > 128) {
                issue.fail("fragment_name", "$.{s}", .{field}, "a fragment key must be 1..128 bytes", .{});
                return error.InvalidManifest;
            }
            const fobjv = switch (fe.value_ptr.*) {
                .object => |*o| o,
                else => {
                    issue.fail("manifest_type", "$.{s}", .{field}, "fragment '{s}' must be an object", .{key});
                    return error.InvalidManifest;
                },
            };
            checkUnknownKeys(fobjv, &.{ "file", "imports", "requires" }, field, issue) catch return error.InvalidManifest;
            const raw_file = try requireString(gpa, fobjv, "file", field, issue);
            defer gpa.free(raw_file);
            var nb: [file_resolver.MAX_PATH]u8 = undefined;
            const norm = file_resolver.normalise(raw_file, &nb) catch {
                issue.fail("fragment_file", "$.{s}.file", .{field}, "fragment '{s}' names path '{s}', which is absolute, climbs out of the package root, or is malformed", .{ key, raw_file });
                return error.InvalidManifest;
            };
            if (norm.len <= ".wgsl".len or !std.mem.endsWith(u8, norm, ".wgsl")) {
                issue.fail("fragment_file", "$.{s}.file", .{field}, "fragment '{s}' names '{s}', which is not a .wgsl file", .{ key, raw_file });
                return error.InvalidManifest;
            }
            var imports: std.ArrayListUnmanaged(Import) = .empty;
            errdefer {
                for (imports.items) |imp| switch (imp) {
                    .fragment => |s| gpa.free(s),
                    .package => |s| gpa.free(s),
                };
                imports.deinit(gpa);
            }
            if (fobjv.getPtr("imports")) |iv| {
                const arr = switch (iv.*) {
                    .array => |*a| a,
                    else => {
                        issue.fail("manifest_type", "$.{s}.imports", .{field}, "'imports' of '{s}' must be an array", .{key});
                        return error.InvalidManifest;
                    },
                };
                if (arr.items.len > MAX_IMPORTS) {
                    issue.fail("too_many_imports", "$.{s}.imports", .{field}, "fragment '{s}' declares at most {d} imports", .{ key, MAX_IMPORTS });
                    return error.InvalidManifest;
                }
                for (arr.items, 0..) |iv2, ii| {
                    const imp_field = try std.fmt.allocPrint(gpa, "{s}.imports[{d}]", .{ field, ii });
                    defer gpa.free(imp_field);
                    try imports.append(gpa, try parseImport(gpa, iv2, imp_field, issue));
                }
            }
            var requires: std.ArrayListUnmanaged([]u8) = .empty;
            errdefer {
                for (requires.items) |r| gpa.free(r);
                requires.deinit(gpa);
            }
            if (fobjv.getPtr("requires")) |rv| {
                const arr = switch (rv.*) {
                    .array => |*a| a,
                    else => {
                        issue.fail("manifest_type", "$.{s}.requires", .{field}, "'requires' of '{s}' must be an array", .{key});
                        return error.InvalidManifest;
                    },
                };
                if (arr.items.len > MAX_NAMES) {
                    issue.fail("too_many_requires", "$.{s}.requires", .{field}, "fragment '{s}' declares at most {d} required names", .{ key, MAX_NAMES });
                    return error.InvalidManifest;
                }
                for (arr.items) |rv2| {
                    const name = switch (rv2) {
                        .string => |s| s,
                        else => {
                            issue.fail("manifest_type", "$.{s}.requires", .{field}, "'requires' of '{s}' must contain strings", .{key});
                            return error.InvalidManifest;
                        },
                    };
                    if (name.len == 0) {
                        issue.fail("fragment_requires", "$.{s}.requires", .{field}, "fragment '{s}' has an empty required name", .{key});
                        return error.InvalidManifest;
                    }
                    try requires.append(gpa, try dup(gpa, name));
                }
            }
            const owned_key = try dup(gpa, key);
            var key_moved = false;
            errdefer if (!key_moved) gpa.free(owned_key);
            const owned_file = try dup(gpa, norm);
            var file_moved = false;
            errdefer if (!file_moved) gpa.free(owned_file);
            const owned_imports = try imports.toOwnedSlice(gpa);
            var imports_moved = false;
            errdefer if (!imports_moved) {
                for (owned_imports) |imp| switch (imp) {
                    .fragment => |x| gpa.free(x),
                    .package => |x| gpa.free(x),
                };
                gpa.free(owned_imports);
            };
            const owned_requires = try requires.toOwnedSlice(gpa);
            var requires_moved = false;
            errdefer if (!requires_moved) {
                for (owned_requires) |r| gpa.free(r);
                gpa.free(owned_requires);
            };
            try frags.append(gpa, .{
                .key = owned_key,
                .file = owned_file,
                .imports = owned_imports,
                .requires = owned_requires,
            });
            key_moved = true;
            file_moved = true;
            imports_moved = true;
            requires_moved = true;
        }
        out.fragments = try frags.toOwnedSlice(gpa);
        try out.buildNameIndexes(gpa);
    }

    // Cross-references: exports name fragments; local imports name fragments;
    // package imports name declared dependencies.
    {
        const ev = root.getPtr("exports") orelse {
            issue.fail("manifest_missing_key", "$.exports", .{}, "the manifest has no required key 'exports'", .{});
            return error.InvalidManifest;
        };
        const eobj = switch (ev.*) {
            .object => |*o| o,
            else => {
                issue.fail("manifest_type", "$.exports", .{}, "'exports' must be an object", .{});
                return error.InvalidManifest;
            },
        };
        if (eobj.count() == 0) {
            issue.fail("exports_empty", "$.exports", .{}, "a package exports at least one fragment", .{});
            return error.InvalidManifest;
        }
        if (eobj.count() > MAX_EXPORTS) {
            issue.fail("too_many_exports", "$.exports", .{}, "a package declares at most {d} exports", .{MAX_EXPORTS});
            return error.InvalidManifest;
        }
        var exps: std.ArrayListUnmanaged(Export) = .empty;
        errdefer {
            for (exps.items) |e| {
                gpa.free(e.key);
                gpa.free(e.fragment);
            }
            exps.deinit(gpa);
        }
        var eit = eobj.iterator();
        while (eit.next()) |e| {
            const key = e.key_ptr.*;
            if (!exportKeyIsValid(key)) {
                issue.fail("export_key", "$.exports[\"{s}\"]", .{key}, "export key '{s}' must be '.' or './subpath'", .{key});
                return error.InvalidManifest;
            }
            const frag = switch (e.value_ptr.*) {
                .string => |s| s,
                else => {
                    issue.fail("manifest_type", "$.exports[\"{s}\"]", .{key}, "export '{s}' must name a fragment string", .{key});
                    return error.InvalidManifest;
                },
            };
            if (out.fragment(frag) == null) {
                issue.fail("export_unknown_fragment", "$.exports[\"{s}\"]", .{key}, "export '{s}' names undeclared fragment '{s}'", .{ key, frag });
                return error.InvalidManifest;
            }
            try exps.append(gpa, .{ .key = try dup(gpa, key), .fragment = try dup(gpa, frag) });
        }
        out.exports = try exps.toOwnedSlice(gpa);
        try out.buildExportIndex(gpa);
    }
    if (out.exports.len == 1 and !std.mem.eql(u8, out.exports[0].key, ".")) {
        issue.fail("exports_single_entry", "$.exports", .{}, "a single-entry export map must export '.', not '{s}'", .{out.exports[0].key});
        return error.InvalidManifest;
    }

    for (out.fragments) |f| {
        for (f.imports) |imp| switch (imp) {
            .fragment => |name| {
                if (out.fragment(name) == null) {
                    issue.fail("import_unknown_fragment", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports undeclared local fragment '{s}'", .{ f.key, name });
                    return error.InvalidManifest;
                }
            },
            .package => |text| {
                var sp_issue: Issue = .{};
                const spec = parseSpecifier(text, &sp_issue) orelse {
                    issue.fail("import_undeclared_dependency", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports package '{s}', which is not a declared dependency", .{ f.key, text });
                    return error.InvalidManifest;
                };
                if (out.dependency(spec.name) == null) {
                    issue.fail("import_undeclared_dependency", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports package '{s}', which is not a declared dependency", .{ f.key, spec.name });
                    return error.InvalidManifest;
                }
            },
        };
    }

    return out;
}

// --- canonical JSON and the content digest ----------------------------------

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessThanExport(_: void, a: Export, b: Export) bool {
    return std.mem.lessThan(u8, a.key, b.key);
}
fn lessThanFragment(_: void, a: FragmentSpec, b: FragmentSpec) bool {
    return std.mem.lessThan(u8, a.key, b.key);
}
fn lessThanDependency(_: void, a: Dependency, b: Dependency) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Serialize the parsed manifest deterministically: UTF-8, sorted object keys,
/// array order preserved, no insignificant whitespace. Optional empty
/// collections are always emitted, so two semantically identical manifests hash
/// the same whether or not the author spelled `"imports": []`.
pub fn canonicalJson(gpa: Allocator, m: *const Manifest) ParseError![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try w.writeAll("{\"format\":1,\"name\":");
    try std.json.Stringify.value(m.name, .{}, w);
    try w.writeAll(",\"version\":");
    try std.json.Stringify.value(m.version, .{}, w);

    const exps = gpa.dupe(Export, m.exports) catch return error.OutOfMemory;
    defer gpa.free(exps);
    std.mem.sort(Export, exps, {}, lessThanExport);
    try w.writeAll(",\"exports\":{");
    for (exps, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.value(e.key, .{}, w);
        try w.writeByte(':');
        try std.json.Stringify.value(e.fragment, .{}, w);
    }
    try w.writeByte('}');

    const frags = gpa.dupe(FragmentSpec, m.fragments) catch return error.OutOfMemory;
    defer gpa.free(frags);
    std.mem.sort(FragmentSpec, frags, {}, lessThanFragment);
    try w.writeAll(",\"fragments\":{");
    for (frags, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.value(f.key, .{}, w);
        try w.writeAll(":{\"file\":");
        try std.json.Stringify.value(f.file, .{}, w);
        try w.writeAll(",\"imports\":[");
        for (f.imports, 0..) |imp, j| {
            if (j > 0) try w.writeByte(',');
            switch (imp) {
                .fragment => |s| {
                    try w.writeAll("{\"fragment\":");
                    try std.json.Stringify.value(s, .{}, w);
                },
                .package => |s| {
                    try w.writeAll("{\"package\":");
                    try std.json.Stringify.value(s, .{}, w);
                },
            }
            try w.writeByte('}');
        }
        try w.writeAll("],\"requires\":[");
        for (f.requires, 0..) |r, j| {
            if (j > 0) try w.writeByte(',');
            try std.json.Stringify.value(r, .{}, w);
        }
        try w.writeAll("]}");
    }
    try w.writeByte('}');

    const deps = gpa.dupe(Dependency, m.dependencies) catch return error.OutOfMemory;
    defer gpa.free(deps);
    std.mem.sort(Dependency, deps, {}, lessThanDependency);
    try w.writeAll(",\"dependencies\":{");
    for (deps, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.value(d.name, .{}, w);
        try w.writeAll(":{\"version\":");
        try std.json.Stringify.value(d.version, .{}, w);
        if (d.integrity) |ig| {
            try w.writeAll(",\"integrity\":");
            try std.json.Stringify.value(ig, .{}, w);
        }
        try w.writeByte('}');
    }
    try w.writeAll("}}");
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub const SourceFile = struct {
    /// Normalised package-relative path.
    path: []const u8,
    bytes: []const u8,
};

fn appendLen(w: *std.Io.Writer, value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .big);
    try w.writeAll(&buf);
}

/// SHA-256 over the canonical manifest and every distinct declared fragment
/// file. Framing: `u64` big-endian canonical length + canonical bytes, then a
/// `u32` big-endian file count and, per file sorted by normalised path,
/// `u32` path length + path + `u64` byte length + bytes.
pub fn digest(gpa: Allocator, m: *const Manifest, files: []const SourceFile) ParseError![32]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    const canonical = try canonicalJson(gpa, m);
    defer gpa.free(canonical);
    try appendLen(w, canonical.len);
    try w.writeAll(canonical);

    // Deduplicate by path with one index entry per declared file, keep the
    // first bytes, then sort by path. Paths arrive normalized (the SourceFile
    // contract); the digest is called with the manifest's normalized entries.
    const Item = struct { path: []const u8, bytes: []const u8 };
    var unique: std.ArrayListUnmanaged(Item) = .empty;
    defer unique.deinit(gpa);
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_paths.deinit(gpa);
    for (files) |f| {
        if (builtin.is_test) test_path_index_probes += 1;
        const gop = seen_paths.getOrPut(gpa, f.path) catch return error.OutOfMemory;
        if (!gop.found_existing) try unique.append(gpa, .{ .path = f.path, .bytes = f.bytes });
    }
    std.mem.sort(Item, unique.items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);

    var count_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_buf, @intCast(unique.items.len), .big);
    try w.writeAll(&count_buf);
    for (unique.items) |u| {
        var path_len: [4]u8 = undefined;
        std.mem.writeInt(u32, &path_len, @intCast(u.path.len), .big);
        try w.writeAll(&path_len);
        try w.writeAll(u.path);
        try appendLen(w, u.bytes.len);
        try w.writeAll(u.bytes);
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(out.writer.buffered());
    var result: [32]u8 = undefined;
    h.final(&result);
    return result;
}

pub fn integrityOf(d: [32]u8) [7 + 64]u8 {
    var out: [7 + 64]u8 = undefined;
    @memcpy(out[0..7], "sha256-");
    const hex = std.fmt.bytesToHex(d, .lower);
    @memcpy(out[7..], &hex);
    return out;
}

// ============================================================================
// The resolver: nearest-first locator, content identity, entry preparation
// ============================================================================

pub const ResolveError = error{ OutOfMemory, PackageError, WriteFailed };

/// One declared fragment of a resolved instance. `key`/`file`/`imports`/
/// `requires` borrow the instance's manifest; `text` and `origin` are owned.
pub const FragmentSource = struct {
    key: []const u8,
    /// Normalised package-relative path.
    file: []const u8,
    /// Normalised compile-root-relative install path used for the read and the
    /// diagnostic origin.
    origin: []u8,
    text: []u8,
    imports: []const Import,
    requires: []const []const u8,
    /// False when another fragment entry in the same manifest named the same
    /// normalised file first: the bytes and origin path are shared, the graph
    /// identity is not. `deinit` frees each allocation once.
    owns_text: bool = true,
    owns_origin: bool = true,
    /// The synthetic name this fragment has in the assembler table, set by
    /// `prepareEntries`; empty until then.
    entry_name: []u8 = &.{},
    /// Resolved `:imports` names, in manifest order; empty until prepared.
    entry_imports: [][]const u8 = &.{},
    /// Include-once/cycle node id shared by every alias of this entry.
    dedupe_id: u32 = 0,
};

pub const DepEdge = struct {
    /// Borrowed from the manifest dependency.
    name: []const u8,
    /// Borrowed from the manifest dependency.
    version: []const u8,
    /// The expected digest, when the edge supplies one.
    integrity: ?[]const u8,
    instance: u32,
};

pub const Instance = struct {
    id: u32,
    /// Borrowed from `manifest`.
    name: []const u8,
    /// Borrowed from `manifest`.
    version: []const u8,
    /// `sha256-…`, computed, always present.
    integrity: []u8,
    /// Normalised compile-root-relative package root.
    base: []u8,
    /// Normalised compile-root-relative manifest path.
    manifest_path: []u8,
    /// SHA-256 and size of the manifest bytes actually read. Kept because the
    /// raw bytes are freed once the manifest is parsed; the Emitter's
    /// dependency report still has to carry the read's own digest.
    manifest_sha256: [32]u8 = @splat(0),
    manifest_size: u32 = 0,
    /// The optional npm `package.json` read for identity agreement. Null when
    /// the package has none.
    npm_json_sha256: ?[32]u8 = null,
    npm_json_size: u32 = 0,
    manifest: Manifest,
    files: []FragmentSource,
    deps: []DepEdge,
    /// Human-readable resolution chain, `a@1.0.0 -> b@2.0.0`.
    chain: []u8,
    /// The `(wgsl :package …)` form that first reached this instance, as a
    /// source-tree node index.
    intro_node: u32,
    prepared: bool = false,
    /// Set once the Emitter has copied this instance's files into the compile
    /// dependency report.
    reported: bool = false,

    pub fn deinit(self: *Instance, gpa: Allocator) void {
        for (self.files) |f| {
            if (f.owns_origin) gpa.free(f.origin);
            if (f.owns_text) gpa.free(f.text);
            if (f.entry_name.len > 0) gpa.free(f.entry_name);
            if (f.entry_imports.len > 0) gpa.free(f.entry_imports);
        }
        gpa.free(self.files);
        gpa.free(self.deps);
        gpa.free(self.integrity);
        gpa.free(self.base);
        gpa.free(self.manifest_path);
        gpa.free(self.chain);
        self.manifest.deinit(gpa);
        self.* = undefined;
    }
};

/// One resolved package instance in a compile report. Strings are owned by the
/// list, so the report outlives the Emitter and the registry.
pub const PackageInstance = struct {
    name: []u8,
    version: []u8,
    integrity: []u8,
    /// Normalised compile-root-relative install root.
    path: []u8,
};

pub const PackageList = struct {
    pub const empty: PackageList = .{};
    items: std.ArrayListUnmanaged(PackageInstance) = .empty,

    pub fn add(
        self: *PackageList,
        gpa: Allocator,
        name: []const u8,
        version: []const u8,
        integrity: []const u8,
        path: []const u8,
    ) error{OutOfMemory}!void {
        const n = gpa.dupe(u8, name) catch return error.OutOfMemory;
        errdefer gpa.free(n);
        const v = gpa.dupe(u8, version) catch return error.OutOfMemory;
        errdefer gpa.free(v);
        const i = gpa.dupe(u8, integrity) catch return error.OutOfMemory;
        errdefer gpa.free(i);
        const p = gpa.dupe(u8, path) catch return error.OutOfMemory;
        errdefer gpa.free(p);
        try self.items.append(gpa, .{ .name = n, .version = v, .integrity = i, .path = p });
    }

    pub fn deinit(self: *PackageList, gpa: Allocator) void {
        for (self.items.items) |it| {
            gpa.free(it.name);
            gpa.free(it.version);
            gpa.free(it.integrity);
            gpa.free(it.path);
        }
        self.items.deinit(gpa);
        self.* = .empty;
    }
};

/// The schema's `(wgsl :package …)` spelling resolves through this registry.
/// It owns every resolved instance for one compile; the Emitter owns the
/// registry, and the assembler table borrows the entry text it prepares.
pub const Registry = struct {
    instances: std.ArrayListUnmanaged(Instance) = .empty,
    /// Instance ids in dependency post-order: a dependency is always before the
    /// instance that names it, so entry preparation can resolve imports to
    /// already-assigned synthetic names.
    load_order: std.ArrayListUnmanaged(u32) = .empty,
    /// The current dependency-resolution chain, used for cycle/integrity
    /// diagnostics. Ids, so no string is built until a refusal.
    stack: std.ArrayListUnmanaged(u32) = .empty,
    /// How far `prepareEntries` has walked `load_order`.
    entries_made: u32 = 0,
    /// Non-zero ids for content nodes; never reused within a compile.
    next_group: u32 = 1,

    pub fn deinit(self: *Registry, gpa: Allocator) void {
        for (self.instances.items) |*inst| inst.deinit(gpa);
        self.instances.deinit(gpa);
        self.load_order.deinit(gpa);
        self.stack.deinit(gpa);
        self.* = undefined;
    }

    pub fn instance(self: *const Registry, id: u32) *const Instance {
        std.debug.assert(id < self.instances.items.len);
        return &self.instances.items[id];
    }

    pub fn instanceMut(self: *Registry, id: u32) *Instance {
        std.debug.assert(id < self.instances.items.len);
        return &self.instances.items[id];
    }

    fn onStack(self: *const Registry, id: u32) bool {
        for (self.stack.items) |s| if (s == id) return true;
        return false;
    }

    /// `a@1.0.0 -> b@2.0.0`, optionally closing with a candidate that is not
    /// yet interned.
    fn chainText(
        self: *const Registry,
        gpa: Allocator,
        closing_name: ?[]const u8,
        closing_version: ?[]const u8,
    ) ResolveError![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        var first = true;
        for (self.stack.items) |id| {
            const inst = self.instance(id);
            if (!first) try w.writeAll(" -> ");
            first = false;
            try w.print("{s}@{s}", .{ inst.name, inst.version });
        }
        if (closing_name) |name| {
            if (!first) try w.writeAll(" -> ");
            try w.print("{s}@{s}", .{ name, closing_version orelse "" });
        }
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn failRead(issue: *Issue, path: []const u8, err: file_resolver.ReadError, field: []const u8) ResolveError {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => issue.fail("missing_file", "$.{s}", .{field}, "cannot read '{s}': no such file", .{path}),
            error.InvalidPath => issue.fail("package_path", "$.{s}", .{field}, "cannot read '{s}': the path is absolute, climbs out of the package root, or is malformed", .{path}),
            error.Symlink => issue.fail("package_symlink", "$.{s}", .{field}, "cannot read '{s}': a directory or file on that path is a symbolic link, which is refused", .{path}),
            error.TooLarge => issue.fail("package_file_too_large", "$.{s}", .{field}, "cannot read '{s}': it reaches the byte limit", .{path}),
            error.ReadFailed => issue.fail("package_unreadable", "$.{s}", .{field}, "cannot read '{s}': the host would not hand the bytes over", .{path}),
        }
        // Every arm above is a fact about the file; the refusal stands whether
        // or not the attempt could be recorded.
        setRequested(issue, path);
        recordUnresolved(issue, path, file_resolver.UnresolvedReason.fromReadError(err) orelse .read_failed);
        return error.PackageError;
    }

    /// Keep the issue's own copy of a path a read tried and could not
    /// complete. The caller frees `path` before the refusal is reported.
    fn setRequested(issue: *Issue, path: []const u8) void {
        std.debug.assert(path.len > 0);
        std.debug.assert(issue.requested_len <= issue.requested_buf.len);
        // A truncated copy would be a path nobody tried; the refusal stands
        // without one, as it does for a finding that is not about a file.
        if (path.len > issue.requested_buf.len) return;
        @memcpy(issue.requested_buf[0..path.len], path);
        issue.requested_len = @intCast(path.len);
        std.debug.assert(std.mem.eql(u8, issue.requestedPath(), path));
    }

    /// Record one path the resolver tried and could not read, for a caller that
    /// asked to watch it. The kind follows the file's role in a package: WGSL
    /// source, a manifest, or other bytes. Best-effort — a full allocator must
    /// not replace the real refusal with an out-of-memory one.
    fn recordUnresolved(issue: *Issue, path: []const u8, reason: file_resolver.UnresolvedReason) void {
        const list = issue.unresolved orelse return;
        std.debug.assert(path.len > 0);
        const kind: file_resolver.DependencyKind = if (std.mem.endsWith(u8, path, ".wgsl"))
            .wgsl
        else if (std.mem.endsWith(u8, path, ".json")) .import else .data;
        list.add(issue.gpa, kind, path, reason, issue.line, issue.col, issue.referrer) catch {};
    }

    fn read(
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        path: []const u8,
        limit: u32,
        issue: *Issue,
        field: []const u8,
    ) ResolveError![]u8 {
        return resolver.read(gpa, path, limit) catch |e| return failRead(issue, path, e, field);
    }

    fn join2(gpa: Allocator, a: []const u8, b: []const u8) ResolveError![]u8 {
        if (a.len == 0) return gpa.dupe(u8, b) catch return error.OutOfMemory;
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ a, b }) catch return error.OutOfMemory;
    }

    fn dirname(path: []const u8) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
        return path[0..i];
    }

    fn ancestor(dir: []const u8) []const u8 {
        return dirname(dir);
    }

    const Located = struct {
        base: []u8,
        manifest_path: []u8,
        bytes: []u8,
        fn deinit(self: *Located, gpa: Allocator) void {
            gpa.free(self.base);
            gpa.free(self.manifest_path);
            gpa.free(self.bytes);
            self.* = undefined;
        }
    };

    /// Search `<context>/node_modules/<name>/pngine.package.json`, then each
    /// lexical ancestor up to and including the compile root, nearest first.
    /// Never above the root, never a global table, never a document-written
    /// `..`.
    fn locate(
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        name: []const u8,
        context_dir: []const u8,
        issue: *Issue,
    ) ResolveError!Located {
        var searched: std.ArrayListUnmanaged(u8) = .empty;
        defer searched.deinit(gpa);
        var dir = context_dir;
        while (true) {
            const candidate = std.fmt.allocPrint(
                gpa,
                "{s}{s}node_modules/{s}/{s}",
                .{ dir, if (dir.len > 0) "/" else "", name, MANIFEST_NAME },
            ) catch return error.OutOfMemory;
            defer gpa.free(candidate);
            const bytes = resolver.read(gpa, candidate, MAX_MANIFEST_BYTES) catch |e| switch (e) {
                error.NotFound => {
                    // Every candidate is a path a host can watch: the package
                    // becomes resolvable the moment one of them appears.
                    recordUnresolved(issue, candidate, .not_found);
                    if (searched.items.len > 0) searched.appendSlice(gpa, ", ") catch return error.OutOfMemory;
                    searched.appendSlice(gpa, candidate) catch return error.OutOfMemory;
                    if (dir.len == 0) break;
                    dir = ancestor(dir);
                    continue;
                },
                else => return failRead(issue, candidate, e, "package"),
            };
            const manifest_path = gpa.dupe(u8, candidate) catch {
                gpa.free(bytes);
                return error.OutOfMemory;
            };
            const base = gpa.dupe(u8, dirname(candidate)) catch {
                gpa.free(bytes);
                gpa.free(manifest_path);
                return error.OutOfMemory;
            };
            return .{ .base = base, .manifest_path = manifest_path, .bytes = bytes };
        }
        issue.fail(
            "missing_package",
            "$.package",
            .{},
            "package '{s}' is not installed from '{s}' — searched: {s}; the locator never searches above the compile root",
            .{ name, if (context_dir.len == 0) "." else context_dir, searched.items },
        );
        return error.PackageError;
    }

    /// The ruling's npm-identity agreement rule: `pngine.package.json` is
    /// authoritative, and a present npm `package.json` must agree.
    fn checkNpmIdentity(
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        base: []const u8,
        manifest: *const Manifest,
        issue: *Issue,
        out_sha256: *?[32]u8,
        out_size: *u32,
    ) ResolveError!void {
        out_sha256.* = null;
        out_size.* = 0;
        const path = join2(gpa, base, "package.json") catch return error.OutOfMemory;
        defer gpa.free(path);
        const bytes = resolver.read(gpa, path, MAX_MANIFEST_BYTES) catch |e| switch (e) {
            error.NotFound => return,
            else => return failRead(issue, path, e, "package.json"),
        };
        defer gpa.free(bytes);
        out_sha256.* = file_resolver.sha256(bytes);
        out_size.* = @intCast(bytes.len);
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{ .max_value_len = MAX_MANIFEST_BYTES }) catch {
            issue.fail("package_json_mismatch", "$.package.json", .{}, "a package.json is present beside {s} but is not valid JSON, so it cannot agree with the manifest", .{MANIFEST_NAME});
            return error.PackageError;
        };
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |*o| o,
            else => {
                issue.fail("package_json_mismatch", "$.package.json", .{}, "a package.json is present beside {s} but is not an object, so it cannot agree with the manifest", .{MANIFEST_NAME});
                return error.PackageError;
            },
        };
        const n = obj.get("name");
        const v = obj.get("version");
        const name_ok = n != null and n.? == .string and std.mem.eql(u8, n.?.string, manifest.name);
        const version_ok = v != null and v.? == .string and std.mem.eql(u8, v.?.string, manifest.version);
        if (!name_ok or !version_ok) {
            issue.fail(
                "package_json_mismatch",
                "$.package.json",
                .{},
                "package.json beside {s} disagrees with the manifest: npm says '{s}' {s}, pngine.package.json says '{s}' {s}",
                .{ MANIFEST_NAME, if (n != null and n.? == .string) n.?.string else "(missing)", if (v != null and v.? == .string) v.?.string else "(missing)", manifest.name, manifest.version },
            );
            return error.PackageError;
        }
    }

    const Candidate = struct {
        base: []u8 = &.{},
        manifest_path: []u8 = &.{},
        manifest: Manifest = Manifest.empty,
        files: std.ArrayListUnmanaged(FragmentSource) = .empty,

        fn deinit(self: *Candidate, gpa: Allocator) void {
            gpa.free(self.base);
            gpa.free(self.manifest_path);
            for (self.files.items) |f| {
                if (f.owns_origin) gpa.free(f.origin);
                if (f.owns_text) gpa.free(f.text);
                if (f.entry_name.len > 0) gpa.free(f.entry_name);
                if (f.entry_imports.len > 0) gpa.free(f.entry_imports);
            }
            self.files.deinit(gpa);
            self.manifest.deinit(gpa);
            self.* = .{};
        }
    };

    fn loadSources(
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        base: []const u8,
        manifest: *const Manifest,
        cand: *Candidate,
        issue: *Issue,
    ) ResolveError!void {
        // Normalized path -> first entry index. One probe per declared entry,
        // not a scan of every prior entry, so 1,024 aliases of one file cost
        // one read and O(1) work each.
        var by_path: std.StringHashMapUnmanaged(u32) = .empty;
        defer by_path.deinit(gpa);
        for (manifest.fragments) |*fs| {
            // Two fragment entries may name one normalised file. Read it once:
            // the entries keep distinct graph identities but share the bytes
            // and the origin path, and only the first owns each allocation.
            if (by_path.get(fs.file)) |prior_index| {
                const prior = &cand.files.items[prior_index];
                cand.files.append(gpa, .{
                    .key = fs.key,
                    .file = fs.file,
                    .origin = prior.origin,
                    .text = prior.text,
                    .owns_origin = false,
                    .owns_text = false,
                    .imports = fs.imports,
                    .requires = fs.requires,
                }) catch return error.OutOfMemory;
                continue;
            }
            const origin = join2(gpa, base, fs.file) catch return error.OutOfMemory;
            errdefer gpa.free(origin);
            const text = try read(gpa, resolver, origin, MAX_SOURCE_BYTES, issue, "fragments");
            errdefer gpa.free(text);
            const index: u32 = @intCast(cand.files.items.len);
            by_path.put(gpa, fs.file, index) catch return error.OutOfMemory;
            cand.files.append(gpa, .{
                .key = fs.key,
                .file = fs.file,
                .origin = origin,
                .text = text,
                .imports = fs.imports,
                .requires = fs.requires,
            }) catch return error.OutOfMemory;
        }
    }

    fn manifestFiles(gpa: Allocator, files: []const FragmentSource) ResolveError![]SourceFile {
        const out = gpa.alloc(SourceFile, files.len) catch return error.OutOfMemory;
        for (files, 0..) |f, i| out[i] = .{ .path = f.file, .bytes = f.text };
        return out;
    }

    const LoadResult = union(enum) {
        /// This triple was already interned (and is not an ancestor).
        existing: u32,
        /// A new instance was appended; its dependency edges are not traversed
        /// yet. The caller owns the walk.
        new: u32,
    };

    /// Load and hash ONE package, interning it if the triple is new. Dependency
    /// edges are left for `resolvePackage`'s explicit stack; this function does
    /// not recurse. `expected_version`/`expected_integrity` are the dependency
    /// edge's pins; both null for a direct document import.
    fn loadPackage(
        self: *Registry,
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        name: []const u8,
        expected_version: ?[]const u8,
        expected_integrity: ?[]const u8,
        context_dir: []const u8,
        intro_node: u32,
        issue: *Issue,
    ) ResolveError!LoadResult {
        var located = try locate(gpa, resolver, name, context_dir, issue);
        defer located.deinit(gpa);

        var cand = Candidate{};
        defer cand.deinit(gpa);
        cand.base = located.base;
        located.base = &.{};
        cand.manifest_path = located.manifest_path;
        located.manifest_path = &.{};
        cand.manifest = parseManifest(gpa, located.bytes, issue) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            error.InvalidManifest => return error.PackageError,
        };

        if (!std.mem.eql(u8, cand.manifest.name, name)) {
            issue.fail(
                "package_name_mismatch",
                "$.name",
                .{},
                "package '{s}' selected at '{s}' declares name '{s}' — a manifest name mismatch is an error, not a reason to search another ancestor",
                .{ name, cand.manifest_path, cand.manifest.name },
            );
            return error.PackageError;
        }
        if (expected_version) |want| {
            if (!std.mem.eql(u8, cand.manifest.version, want)) {
                issue.fail(
                    "dependency_version_mismatch",
                    "$.dependencies.{s}.version",
                    .{name},
                    "dependency '{s}' is pinned to exact version '{s}', but '{s}' declares {s}",
                    .{ name, want, cand.manifest_path, cand.manifest.version },
                );
                return error.PackageError;
            }
        }

        var npm_sha256: ?[32]u8 = null;
        var npm_size: u32 = 0;
        try checkNpmIdentity(gpa, resolver, cand.base, &cand.manifest, issue, &npm_sha256, &npm_size);
        try loadSources(gpa, resolver, cand.base, &cand.manifest, &cand, issue);
        const manifest_digest = file_resolver.sha256(located.bytes);
        const manifest_size: u32 = @intCast(located.bytes.len);

        const sf = try manifestFiles(gpa, cand.files.items);
        defer gpa.free(sf);
        const d = digest(gpa, &cand.manifest, sf) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            error.InvalidManifest => unreachable,
        };
        const ig = integrityOf(d);
        if (expected_integrity) |want| {
            if (!std.mem.eql(u8, &ig, want)) {
                issue.fail(
                    "integrity_mismatch",
                    "$.dependencies.{s}.integrity",
                    .{name},
                    "dependency '{s}' expects {s}, but '{s}' hashes to {s}",
                    .{ name, want, cand.manifest_path, ig },
                );
                return error.PackageError;
            }
        }

        // An existing triple is one instance. Same name/version with a
        // different digest is an integrity conflict, never a second copy.
        for (self.instances.items, 0..) |*existing, id| {
            if (!std.mem.eql(u8, existing.name, cand.manifest.name)) continue;
            if (!std.mem.eql(u8, existing.version, cand.manifest.version)) continue;
            if (std.mem.eql(u8, existing.integrity, &ig)) {
                if (self.onStack(@intCast(id))) {
                    const chain = try self.chainText(gpa, cand.manifest.name, cand.manifest.version);
                    defer gpa.free(chain);
                    issue.fail("package_cycle", "$.dependencies", .{}, "package dependency cycle: {s}", .{chain});
                    return error.PackageError;
                }
                return .{ .existing = @intCast(id) };
            }
            const current_chain = try self.chainText(gpa, cand.manifest.name, cand.manifest.version);
            defer gpa.free(current_chain);
            issue.fail(
                "integrity_conflict",
                "$.dependencies.{s}.integrity",
                .{name},
                "package '{s}' {s} resolves to two different contents: {s} at '{s}' (via {s}) and {s} at '{s}' (via {s}) — same name/version with different content is an integrity conflict, not two trustworthy copies",
                .{ name, cand.manifest.version, existing.integrity, existing.base, existing.chain, &ig, cand.manifest_path, current_chain },
            );
            return error.PackageError;
        }

        if (self.instances.items.len >= MAX_INSTANCES) {
            issue.fail("too_many_packages", "$", .{}, "one compile resolves at most {d} package instances", .{MAX_INSTANCES});
            return error.PackageError;
        }

        const integrity_owned = gpa.dupe(u8, &ig) catch return error.OutOfMemory;
        var integrity_moved = false;
        errdefer if (!integrity_moved) gpa.free(integrity_owned);
        const chain = try self.chainText(gpa, cand.manifest.name, cand.manifest.version);
        var chain_moved = false;
        errdefer if (!chain_moved) gpa.free(chain);
        const id: u32 = @intCast(self.instances.items.len);
        var inst = Instance{
            .id = id,
            .name = cand.manifest.name,
            .version = cand.manifest.version,
            .integrity = integrity_owned,
            .base = cand.base,
            .manifest_path = cand.manifest_path,
            .manifest_sha256 = manifest_digest,
            .manifest_size = manifest_size,
            .npm_json_sha256 = npm_sha256,
            .npm_json_size = npm_size,
            .manifest = cand.manifest,
            .files = cand.files.toOwnedSlice(gpa) catch return error.OutOfMemory,
            .deps = &.{},
            .chain = chain,
            .intro_node = intro_node,
        };
        // Move the candidate's owned fields out before its deferred deinit.
        cand.base = &.{};
        cand.manifest_path = &.{};
        cand.manifest = Manifest.empty;
        cand.files = .empty;

        self.instances.append(gpa, inst) catch {
            // `inst.deinit` owns everything now; disarm the two guards so they
            // do not free the same bytes a second time.
            integrity_moved = true;
            chain_moved = true;
            inst.deinit(gpa);
            return error.OutOfMemory;
        };
        integrity_moved = true;
        chain_moved = true;
        return .{ .new = id };
    }

    /// Resolve `name` from `context_dir` and every declared dependency edge,
    /// using an explicit stack (no recursion). `expected_version`/
    /// `expected_integrity` are the dependency edge's pins; both null for a
    /// direct document import.
    pub fn resolvePackage(
        self: *Registry,
        gpa: Allocator,
        resolver: file_resolver.FileResolver,
        name: []const u8,
        expected_version: ?[]const u8,
        expected_integrity: ?[]const u8,
        context_dir: []const u8,
        intro_node: u32,
        issue: *Issue,
    ) ResolveError!u32 {
        issue.clear();
        std.debug.assert(self.stack.items.len == 0); // one graph walk at a time
        const first_instance = self.instances.items.len;
        const first_order = self.load_order.items.len;

        const Frame = struct {
            id: u32,
            next_dep: u32,
            deps: std.ArrayListUnmanaged(DepEdge) = .empty,
        };
        var frames: std.ArrayListUnmanaged(Frame) = .empty;
        defer frames.deinit(gpa);
        errdefer {
            for (frames.items) |*f| f.deps.deinit(gpa);
            while (self.instances.items.len > first_instance) {
                var dead = self.instances.pop().?;
                dead.deinit(gpa);
            }
            self.load_order.shrinkRetainingCapacity(first_order);
            self.stack.clearRetainingCapacity();
        }

        const root = try self.loadPackage(
            gpa,
            resolver,
            name,
            expected_version,
            expected_integrity,
            context_dir,
            intro_node,
            issue,
        );
        const root_id = switch (root) {
            .existing => |id| {
                std.debug.assert(frames.items.len == 0);
                return id;
            },
            .new => |id| id,
        };

        frames.append(gpa, .{ .id = root_id, .next_dep = 0 }) catch return error.OutOfMemory;
        self.stack.append(gpa, root_id) catch return error.OutOfMemory;

        while (frames.items.len > 0) {
            const top_index = frames.items.len - 1;
            const id = frames.items[top_index].id;
            const dep_count = self.instances.items[id].manifest.dependencies.len;
            if (frames.items[top_index].next_dep < dep_count) {
                // Copy the edge's strings and the package context BEFORE the
                // load: appending another instance may reallocate
                // `self.instances` and invalidate any pointer into it.
                const dep = self.instances.items[id].manifest.dependencies[frames.items[top_index].next_dep];
                frames.items[top_index].next_dep += 1;
                const context = self.instances.items[id].base;
                const resolved = try self.loadPackage(
                    gpa,
                    resolver,
                    dep.name,
                    dep.version,
                    dep.integrity,
                    context,
                    intro_node,
                    issue,
                );
                const dep_id = switch (resolved) {
                    .existing => |existing| existing,
                    .new => |new_id| new_id,
                };
                frames.items[top_index].deps.append(gpa, .{
                    .name = dep.name,
                    .version = dep.version,
                    .integrity = dep.integrity,
                    .instance = dep_id,
                }) catch return error.OutOfMemory;
                switch (resolved) {
                    .existing => {},
                    .new => |new_id| {
                        frames.append(gpa, .{ .id = new_id, .next_dep = 0 }) catch return error.OutOfMemory;
                        self.stack.append(gpa, new_id) catch return error.OutOfMemory;
                    },
                }
                continue;
            }

            // All edges resolved: publish this instance's dependencies.
            const done_id = frames.items[top_index].id;
            self.instances.items[done_id].deps = frames.items[top_index].deps.toOwnedSlice(gpa) catch return error.OutOfMemory;
            frames.items[top_index].deps = .empty;
            self.load_order.append(gpa, done_id) catch return error.OutOfMemory;
            _ = frames.pop();
            _ = self.stack.pop();
        }
        std.debug.assert(self.stack.items.len == 0);
        return root_id;
    }

    fn uniqueEntryName(gpa: Allocator, table: *fragments.Table, id: u32, key: []const u8, issue: *Issue) ResolveError![]u8 {
        for (0..16) |attempt| {
            const name = if (attempt == 0)
                std.fmt.allocPrint(gpa, "pkg:{d}:{s}", .{ id, key }) catch return error.OutOfMemory
            else
                std.fmt.allocPrint(gpa, "pkg:{d}:{s}#{d}", .{ id, key, attempt }) catch return error.OutOfMemory;
            if (table.find(name) == null) return name;
            gpa.free(name);
        }
        issue.fail("package_name_collision", "$.fragments.{s}", .{key}, "cannot allocate an internal fragment name for package #{d} fragment '{s}'", .{ id, key });
        return error.PackageError;
    }

    fn depInstance(inst: *const Instance, name: []const u8) ?u32 {
        // The deps slice is built in manifest.dependencies order, so the
        // manifest's index is the deps index. No per-import scan.
        const i = inst.manifest.dependencyIndex(name) orelse return null;
        std.debug.assert(i < inst.deps.len);
        return inst.deps[i].instance;
    }

    fn sourceAt(inst: *const Instance, key: []const u8) ?*const FragmentSource {
        // loadSources appends one entry per manifest fragment in manifest
        // order, so a fragment index is also an inst.files index.
        const i = inst.manifest.fragmentIndex(key) orelse return null;
        std.debug.assert(i < inst.files.len);
        return &inst.files[i];
    }

    fn prepareInstance(self: *Registry, gpa: Allocator, id: u32, table: *fragments.Table, issue: *Issue) ResolveError!void {
        var inst = &self.instances.items[id];
        std.debug.assert(!inst.prepared);
        std.debug.assert(inst.files.len == inst.manifest.fragments.len);
        std.debug.assert(inst.deps.len == inst.manifest.dependencies.len);

        // First pass: one synthetic name and one dedupe id per local key.
        for (inst.files) |*f| {
            if (f.entry_name.len == 0) {
                f.entry_name = try uniqueEntryName(gpa, table, id, f.key, issue);
                f.dedupe_id = self.next_group;
                self.next_group += 1;
            }
        }

        // Second pass: resolve manifest imports to those names. Dependencies
        // were loaded post-order, so their entries already exist.
        for (inst.files) |*f| {
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer names.deinit(gpa);
            for (f.imports) |imp| switch (imp) {
                .fragment => |local_key| {
                    const local = sourceAt(inst, local_key) orelse {
                        issue.fail("import_unknown_fragment", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports undeclared local fragment '{s}'", .{ f.key, local_key });
                        return error.PackageError;
                    };
                    names.append(gpa, local.entry_name) catch return error.OutOfMemory;
                },
                .package => |text| {
                    var sp_issue: Issue = .{};
                    const spec = parseSpecifier(text, &sp_issue) orelse {
                        issue.fail("import_undeclared_dependency", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports package '{s}', which the resolver cannot parse: {s}", .{ f.key, text, sp_issue.message() });
                        return error.PackageError;
                    };
                    const dep_id = depInstance(inst, spec.name) orelse {
                        issue.fail("import_undeclared_dependency", "$.fragments.{s}.imports", .{f.key}, "fragment '{s}' imports package '{s}', which is not a declared dependency", .{ f.key, spec.name });
                        return error.PackageError;
                    };
                    const dep = self.instance(dep_id);
                    var key_buf: [MAX_SPECIFIER + 2]u8 = undefined;
                    const export_key = spec.exportKey(&key_buf);
                    const exported = dep.manifest.exported(export_key) orelse {
                        issue.fail(
                            "missing_export",
                            "$.fragments.{s}.imports",
                            .{f.key},
                            "package '{s}' {s} ({s}) has no export '{s}'",
                            .{ dep.name, dep.version, dep.integrity, export_key },
                        );
                        return error.PackageError;
                    };
                    const target = sourceAt(dep, exported) orelse {
                        issue.fail("missing_export", "$.fragments.{s}.imports", .{f.key}, "package '{s}' {s} exports '{s}', which declares undeclared fragment '{s}'", .{ dep.name, dep.version, export_key, exported });
                        return error.PackageError;
                    };
                    names.append(gpa, target.entry_name) catch return error.OutOfMemory;
                },
            };
            f.entry_imports = names.toOwnedSlice(gpa) catch return error.OutOfMemory;
        }

        // Third pass: append the canonical table entries. Text is borrowed from
        // the registry, which outlives the Emitter's fragment table.
        for (inst.files) |f| {
            table.add(gpa, .{
                .name = f.entry_name,
                .text = f.text,
                .owns_text = false,
                .origin = .{ .file = f.origin },
                .imports = f.entry_imports,
                .requires = f.requires,
                .dedupe_id = f.dedupe_id,
                .pkg_instance = id,
                .internal = true,
            }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooDeep => {
                    issue.fail("too_many_fragments", "$.fragments", .{}, "package '{s}' {s} exceeds the assembler's fragment table", .{ inst.name, inst.version });
                    return error.PackageError;
                },
                else => unreachable,
            };
        }
        inst.prepared = true;
    }

    /// Prepare every loaded instance whose entries are not yet in `table`, in
    /// post-order. Returns how many instances were prepared.
    pub fn prepareEntries(self: *Registry, gpa: Allocator, table: *fragments.Table, issue: *Issue) ResolveError!u32 {
        var prepared: u32 = 0;
        while (self.entries_made < self.load_order.items.len) {
            const id = self.load_order.items[self.entries_made];
            try self.prepareInstance(gpa, id, table, issue);
            self.entries_made += 1;
            prepared += 1;
        }
        return prepared;
    }

    /// Copy the resolved instance set into a caller-owned report, in dependency
    /// post-order. Called once after a successful compile.
    pub fn copyReport(self: *const Registry, gpa: Allocator, out: *PackageList) ResolveError!void {
        for (self.load_order.items) |id| {
            const inst = self.instance(id);
            out.add(gpa, inst.name, inst.version, inst.integrity, inst.base) catch return error.OutOfMemory;
        }
    }

    /// The synthetic name of one `(instance, fragment key)`, after preparation.
    pub fn entryName(self: *const Registry, id: u32, key: []const u8) ?[]const u8 {
        const inst = self.instance(id);
        const f = sourceAt(inst, key) orelse return null;
        return if (f.entry_name.len > 0) f.entry_name else null;
    }
};

// ============================================================================
// Tests — the manifest grammar, its refusal table, and the content digest
// ============================================================================

const testing = std.testing;

fn parseForTest(json: []const u8) !Manifest {
    var issue: Issue = .{};
    return parseManifest(testing.allocator, json, &issue) catch |e| {
        std.debug.print("\nmanifest refusal: {s} at {s}: {s}\n", .{ issue.code, issue.field(), issue.message() });
        return e;
    };
}

// --- resolver tests ---------------------------------------------------------

fn putFile(tmp: *std.testing.TmpDir, io: std.Io, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |d| {
        if (d.len > 0) try tmp.dir.createDirPath(io, d);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
}

fn tmpBase(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

const ResolverHarness = struct {
    threaded: std.Io.Threaded,
    io: std.Io,

    fn init() ResolverHarness {
        var t = std.Io.Threaded.init(std.testing.allocator, .{
            .environ = std.process.Environ.empty,
            .argv0 = .empty,
        });
        return .{ .threaded = t, .io = t.io() };
    }
    fn deinit(self: *ResolverHarness) void {
        self.threaded.deinit();
    }
};

const manifestA =
    \\{"format":1,"name":"@example/a","version":"1.0.0","exports":{".":"a"},
    \\"fragments":{"a":{"file":"wgsl/a.wgsl"}}}
;
const fileA = "fn a() -> f32 { return 1.0; }";

const CountingResolver = struct {
    inner: file_resolver.FileResolver,
    wgsl_reads: u32 = 0,

    fn resolver(self: *CountingResolver) file_resolver.FileResolver {
        return .{ .ctx = @ptrCast(self), .readFn = readFn };
    }

    fn readFn(ctx: *anyopaque, gpa: Allocator, path: []const u8, limit: u32) file_resolver.ReadError![]u8 {
        const self: *CountingResolver = @ptrCast(@alignCast(ctx));
        if (std.mem.endsWith(u8, path, ".wgsl")) self.wgsl_reads += 1;
        return self.inner.read(gpa, path, limit);
    }
};
