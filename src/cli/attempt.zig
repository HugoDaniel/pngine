//! The failed-attempt record's CLI glue: the compiler's lists in, one JSON
//! document on stdout out.
//!
//! `manifest.zig` owns the record's shape and stays pure std so it keeps its
//! fast standalone lane; this is the one place the compiler's types are
//! allowed in. `compile` and `render` call `report` when a compile fails and
//! `--manifest` was requested, so a host that asked for dependency evidence
//! gets it from a failure too: every file the attempt read, every file it
//! tried and could not, and the form that named each one. The on-disk
//! manifest is never touched by a failure.

const std = @import("std");

const Allocator = std.mem.Allocator;
const manifest = @import("manifest.zig");
const utils = @import("utils.zig");
// Through the module boundary, never by file path: `dsl_sjon` is its own
// module, and a file may belong to only one.
const pngine = @import("pngine");
const file_resolver = pngine.dsl_sjon.Compiler.file_resolver;

/// A failed compile's evidence. Everything is borrowed for the call.
pub const Failure = struct {
    compiler_version: []const u8,
    /// The CLI's spelling of the root, or null for stdin.
    root_path: ?[]const u8,
    base_dir: []const u8,
    /// Null when the root itself could not be read.
    root_bytes: ?[]const u8,
    dependencies: *const file_resolver.DependencyList,
    unresolved: *const file_resolver.UnresolvedList,
    options: manifest.Options,
    /// The compiler's error name, for the log.
    error_name: []const u8,
};

/// The reason a root the CLI could not read gives. `stdio.readInput` folds the
/// resolver's distinctions down to its own error set, so only the three it
/// distinguishes survive; anything else is the host declining the bytes.
pub fn rootFailureReason(err: anyerror) file_resolver.UnresolvedReason {
    return switch (err) {
        error.FileNotFound => .not_found,
        error.FileTooLarge => .too_large,
        else => .read_failed,
    };
}

/// Record a root the CLI could not read as the attempt's one unresolved read.
/// Nothing names a root, so the row carries no location.
pub fn recordRootFailure(gpa: Allocator, list: *file_resolver.UnresolvedList, root_path: []const u8, err: anyerror) error{OutOfMemory}!void {
    std.debug.assert(root_path.len > 0);
    // An absolute path does not normalise as a document-written one; the list
    // keeps the spelling it is given, which is what a watcher needs.
    try list.add(gpa, .import, root_path, rootFailureReason(err), 0, 0, "");
}

/// The attempt record for one failed compile, as JSON text the caller owns.
pub fn attemptJson(gpa: Allocator, io: std.Io, f: Failure) ![]u8 {
    const reported = f.dependencies.items.items;
    const deps = try gpa.alloc(manifest.Dependency, reported.len);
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
    const attempted = f.unresolved.items.items;
    const requests = try gpa.alloc(manifest.UnresolvedRequest, attempted.len);
    defer gpa.free(requests);
    for (attempted, 0..) |u, i| {
        requests[i] = .{
            .kind = switch (u.kind) {
                .import => .import,
                .wgsl => .wgsl,
                .data => .data,
            },
            .path = u.path,
            .code = u.reason.code(),
            .referrer_path = u.referrer orelse "",
            .line = u.line,
            .col = u.col,
        };
    }
    var attempt = try manifest.buildAttempt(gpa, io, .{
        .compiler_version = f.compiler_version,
        .root_path = f.root_path,
        .base_dir = f.base_dir,
        .root_bytes = f.root_bytes,
        .dependencies = deps,
        .unresolved = requests,
        .options = f.options,
        .error_name = f.error_name,
    });
    defer attempt.deinit(gpa);
    return attempt.toJson(gpa);
}

/// A root the CLI itself could not read: no read rows, and the root is the one
/// unresolved read. `root_path` is null for a stream, which has nothing to
/// watch and so yields an empty record.
pub fn reportRootUnreadable(
    gpa: Allocator,
    io: std.Io,
    compiler_version: []const u8,
    root_path: ?[]const u8,
    base_dir: []const u8,
    options: manifest.Options,
    err: anyerror,
) void {
    const empty_reads: file_resolver.DependencyList = .empty;
    var unresolved: file_resolver.UnresolvedList = .empty;
    defer unresolved.deinit(gpa);
    if (root_path) |rp| {
        recordRootFailure(gpa, &unresolved, rp, err) catch |oom| {
            std.debug.print("Error: failed to record the unreadable root: {}\n", .{oom});
            return;
        };
    }
    report(gpa, io, .{
        .compiler_version = compiler_version,
        .root_path = root_path,
        .base_dir = base_dir,
        .root_bytes = null,
        .dependencies = &empty_reads,
        .unresolved = &unresolved,
        .options = options,
        .error_name = @errorName(err),
    });
}

/// Print the attempt record on stdout. A record that cannot be assembled or
/// written is reported on stderr; the compile's own failure still decides the
/// run's exit code, so this returns nothing to choose it with.
pub fn report(gpa: Allocator, io: std.Io, f: Failure) void {
    const json = attemptJson(gpa, io, f) catch |err| {
        std.debug.print("Error: failed to assemble the compile attempt record: {}\n", .{err});
        return;
    };
    defer gpa.free(json);
    utils.writeStdout(io, json) catch |err| {
        std.debug.print("Error: failed to write the compile attempt record to stdout: {}\n", .{err});
    };
}
