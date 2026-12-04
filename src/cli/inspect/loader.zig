//! Bytecode loading for the inspect command.
//!
//! One format-dispatching loader shared by both inspect modes — the MockGPU
//! summary path and the deep/WAMR path. `.pngb` is read directly, `.png`/`.zip`
//! extract their embedded bytecode, and `.sjon` is compiled through the standard
//! base_dir-aware compile path. Errors propagate raw; each caller maps them to
//! its own messages/exit codes.
//!
//! `-` reads stdin and takes its kind from the bytes instead of a name, which
//! is what makes `pngine extract art.png | pngine inspect -` work: the middle
//! of a pipeline has no filename to dispatch on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const stdio = @import("../stdio.zig");
const compile = @import("../compile.zig");
const bundle = @import("../bundle.zig");
const test_utils = @import("../../test_utils.zig");

/// One payload a PNG input carries, as the deep report lists it.
///
/// `body` is the envelope body after inflation, present only when the payload
/// is a PNGB document this reader could unfold. Anything else keeps `body`
/// null and carries a `reason`, so a per-payload requirements list can never
/// be an unexplained `[]` for a payload nothing could read.
pub const Payload = struct {
    kind: [4]u8,
    version: u8,
    flags: u8,
    body: ?[]u8 = null,
    reason: ?[]const u8 = null,
    /// True for a carrier `walkPng` listed as skipped rather than yielded.
    /// Such a carrier has no body to read, but it is still a payload row:
    /// the executor reports it as `document.empty` rather than silence.
    skipped: bool = false,
};

/// What one input yields: the main bytecode `inspect` analyses, plus the PNG
/// container's payloads when the input is a PNG (empty for every other kind).
pub const Loaded = struct {
    bytecode: []u8,
    payloads: []const Payload = &.{},

    pub fn deinit(self: *Loaded, gpa: Allocator) void {
        gpa.free(self.bytecode);
        for (self.payloads) |payload| {
            if (payload.body) |body| gpa.free(body);
        }
        if (self.payloads.len > 0) gpa.free(self.payloads);
        self.* = undefined;
    }
};

/// Load the main bytecode and, for a PNG, every payload the container carries.
///
/// The payload walk is the container-level answer the deep report needs: one
/// unsupported or undecodable payload must still be visible beside the PNGB
/// `extractBytecode` picks. It reuses the same read as the extraction, so a
/// stdin stream is consumed once.
pub fn load(gpa: Allocator, io: std.Io, path: []const u8) !Loaded {
    return loadImpl(gpa, io, path, true);
}

/// The one format dispatch, with the payload walk optional.
///
/// `want_payloads` is false only for `loadBytecode`, the fast path: a PNG's
/// payload bodies need not be walked, inflated or copied just to hand the CLI
/// its main bytecode.
fn loadImpl(gpa: Allocator, io: std.Io, path: []const u8, want_payloads: bool) !Loaded {
    std.debug.assert(path.len > 0);

    const in = try stdio.readInput(gpa, io, path);
    defer in.deinit(gpa);

    return switch (in.kind) {
        // Already bytecode: hand back an owned copy, since `in` frees its own.
        .pngb => .{ .bytecode = try gpa.dupe(u8, in.bytes) },
        .png => blk: {
            const bytecode = try pngine.png.extractBytecode(gpa, in.bytes);
            errdefer gpa.free(bytecode);
            break :blk .{
                .bytecode = bytecode,
                .payloads = if (want_payloads) try walkPayloads(gpa, in.bytes) else &.{},
            };
        },
        .zip => .{ .bytecode = try bundle.extractFromZip(gpa, in.bytes) },
        // base_dir resolves any relative file references in the source; for
        // stdin that is the cwd (stdio.baseDir).
        .sjon => .{ .bytecode = try compile.compileSource(gpa, io, path, in.bytes) },
        .flac => error.UnsupportedFormat,
    };
}

/// Unfold every payload `walkPng` lists into the report's own shape.
///
/// Only a PNGB payload can become bytecode: it is the kind `inspect` executes.
/// A non-PNGB kind (audio, flat buffer, metadata) keeps its reason. A PNGB
/// whose envelope version is unsupported, or whose compressed body does not
/// inflate, keeps its reason too — the executor turns both into a
/// `document.empty` requirement rather than hiding the payload.
fn walkPayloads(gpa: Allocator, png_bytes: []const u8) ![]Payload {
    var walk = try pngine.png.walkPng(gpa, png_bytes);
    defer walk.deinit(gpa);

    // One row per carried payload AND one per carrier the walker listed as
    // skipped: a truncated or dangling carrier must stay visible beside a
    // healthy PNGB, or a corrupt container can read as one clean payload.
    const payloads = try gpa.alloc(Payload, walk.payloads.len + walk.skipped.len);
    var count: usize = 0;
    errdefer {
        for (payloads[0..count]) |payload| {
            if (payload.body) |body| gpa.free(body);
        }
        gpa.free(payloads);
    }

    for (walk.payloads) |listed| {
        var payload: Payload = .{
            .kind = listed.kind,
            .version = listed.version,
            .flags = listed.flags,
        };
        if (!std.mem.eql(u8, &listed.kind, "PNGB")) {
            payload.reason = "the payload is not a PNGB document; the registry classifies no execution requirement for its kind";
        } else if (listed.version != pngine.png.embed.PNGB_VERSION) {
            payload.reason = "the PNGB envelope version is not supported (expected 1)";
        } else if (listed.flags & pngine.payload.envelope.FLAG_COMPRESSED != 0) {
            payload.body = pngine.png.inflatePayload(gpa, listed.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (payload.body == null) payload.reason = "the compressed PNGB body did not inflate";
        } else {
            payload.body = try gpa.dupe(u8, listed.body);
        }
        payloads[count] = payload;
        count += 1;
    }

    // `walkPng` lists skips in file order after the completed payloads; the
    // report has no cross-list position, so they follow their decoded peers.
    for (walk.skipped) |skip| {
        payloads[count] = .{
            .kind = skip.kind,
            .version = 0,
            .flags = skip.flags,
            .reason = skipReasonText(skip.reason),
            .skipped = true,
        };
        count += 1;
    }

    return payloads;
}

/// The human sentence for a carrier the walker listed instead of yielding.
/// These are static strings: the executor copies them into its arena.
fn skipReasonText(reason: pngine.png.WalkSkipReason) []const u8 {
    return switch (reason) {
        .unreadable_flags => "the payload carrier has reserved flag bits set",
        .nonzero_reserved => "the payload carrier has a nonzero reserved field",
        .truncated => "the payload carrier is shorter than its envelope header",
        .dangling_continued => "the payload's continued chain is dangling: no later carrier of the same kind completes it",
        .unknown_letter => "the payload carrier's family letter names no registered payload kind",
    };
}

/// Load bytecode only, never walking the PNG payload inventory. Kept for
/// callers (and the loader's own tests) that need just the bytes; the deep
/// report uses `load` because it needs the payload rows.
///
/// Pre-condition: path is non-empty
/// Post-condition: Returns owned bytecode slice (caller must free)
pub fn loadBytecode(gpa: Allocator, io: std.Io, path: []const u8) ![]u8 {
    const loaded = try loadImpl(gpa, io, path, false);
    // No payloads were requested, so `loaded` owns nothing but the bytecode.
    std.debug.assert(loaded.payloads.len == 0);
    return loaded.bytecode;
}

// ============================================================================
// Tests
// ============================================================================
//
// These pin the dispatch skeleton. The `.png` / `.zip` / `.sjon` branches
// delegate to already-tested primitives (png.extractBytecode, bundle
// extraction, the compile facade) and are exercised end-to-end by the inspect
// command's own test suite.
