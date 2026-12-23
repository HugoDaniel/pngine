//! The compile manifest: one machine-readable record of what a compile READ,
//! what options shaped it, which compiler produced it, and what it WROTE.
//!
//! This is the CLI half of VGPU-12 (plan 12, TDD step 1): a watcher can answer
//! "did anything this compile read change?" without re-reading the world and
//! without a second SJON/WGSL parser. The manifest is written beside the
//! artifact with `--manifest <path>`; the artifact itself is written through
//! the same atomic-rename discipline.
//!
//! ## Shape
//!
//! ```json
//! {
//!   "version": 1,
//!   "compilerVersion": "4.4.0",
//!   "root": "/abs/root.sjon",
//!   "options": { "embedExecutor": false, "minifyShaders": false,
//!                "validateShaders": true, "executorsDir": null },
//!   "optionsHash": "<sha256 hex>",
//!   "inputs": [
//!     { "kind": "sjon-root", "path": "/abs/root.sjon",
//!       "displayPath": "root.sjon", "sha256": "<hex>", "size": 42 },
//!     { "kind": "wgsl-fragment", "path": "/abs/lib/a.wgsl",
//!       "displayPath": "lib/a.wgsl", "sha256": "<hex>", "size": 17 }
//!   ],
//!   "output": { "path": "/abs/out.pngb", "sha256": "<hex>", "size": 999 }
//! }
//! ```
//!
//! `path` is canonical-absolute for every input except a root that arrived on
//! stdin, where it is `null` (`displayPath` is then `<stdin>`): a stream has no
//! path a watcher could watch.
//!
//! ## Invariants
//!
//! - Every `sha256` is over the bytes that compile actually handed the
//!   compiler, recorded at the read seam — never a second read after the
//!   compile, which could observe a different edit.
//! - `sameCompile` is the cache-correctness predicate: compiler version,
//!   options hash, root identity and every input `(kind, path, sha256)` must
//!   match. Mtimes are not in the file at all.
//! - The manifest and the artifact are each replaced atomically; a reader sees
//!   the old file or the new one, never a truncation.
//! - A previous manifest naming a file that has since vanished is a refusal,
//!   naming that file: silently dropping it would silently stop watching it.
//!
//! ## The attempt record
//!
//! A compile that FAILS publishes no manifest — the on-disk file stays a
//! success record bound to its artifact — but a host that asked for
//! `--manifest` still needs to know which files to watch. So `compile` and
//! `render` print an attempt record on stdout instead:
//!
//! ```json
//! {
//!   "version": 1, "status": "failed",
//!   "compilerVersion": "4.5.0", "root": "/abs/root.sjon",
//!   "options": { }, "optionsHash": "<sha256 hex>",
//!   "read": [ { "kind": "wgsl-fragment", "path": "/abs/lib/a.wgsl",
//!               "displayPath": "lib/a.wgsl", "sha256": "<hex>", "size": 17 } ],
//!   "unresolved": [ {
//!     "kind": "wgsl-fragment", "path": "/abs/lib/missing.wgsl",
//!     "displayPath": "lib/missing.wgsl", "code": "file_not_found",
//!     "referrer": { "path": "/abs/root.sjon", "displayPath": "root.sjon",
//!                   "line": 3, "column": 28 } } ],
//!   "error": "EmitError"
//! }
//! ```
//!
//! - `read` (not `inputs`) lists the files the attempt DID consume, with the
//!   hashes the read seam recorded; `unresolved` lists every read that did not
//!   complete, with its reason and the form that named it. `status` and the
//!   absence of `output` keep an attempt from reading as a success.
//! - The record never replaces a manifest on disk and never touches an output.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// SHA-256 of the bytes a compile actually read. The same primitive the
/// compiler's dependency sink records, spelled here so this module's unit-test
/// root needs no import above `src/cli`.
pub fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

pub const manifest_version: u32 = 1;

/// The kinds the plan distinguishes. `package-fragment` covers every file read
/// out of an installed package (its manifest, its npm `package.json` when one
/// exists, and its declared WGSL sources).
pub const InputKind = enum {
    sjon_root,
    wgsl_fragment,
    document,
    data_blob,
    wasm,
    package_fragment,

    pub fn name(self: InputKind) []const u8 {
        return switch (self) {
            .sjon_root => "sjon-root",
            .wgsl_fragment => "wgsl-fragment",
            .document => "document",
            .data_blob => "data-blob",
            .wasm => "wasm",
            .package_fragment => "package-fragment",
        };
    }

    pub fn fromName(s: []const u8) ?InputKind {
        inline for (@typeInfo(InputKind).@"enum".field_values) |field_value| {
            const k: InputKind = @fromBackingInt(@intCast(field_value));
            if (std.mem.eql(u8, k.name(), s)) return k;
        }
        return null;
    }
};

/// The compiler-side reason a file was read. Mirrors
/// `file_resolver.DependencyKind`; kept here so this module (and its unit-test
/// root) depends on nothing but the resolver's hash helper.
pub const ReadKind = enum { import, wgsl, data };

pub const PackageIdentity = struct {
    name: []const u8,
    version: []const u8,
    /// Package-relative source path (`wgsl/a.wgsl`, or `pngine.package.json`).
    path: []const u8,
};

/// One input as the compiler reported it at the read seam.
pub const Dependency = struct {
    kind: ReadKind,
    /// Compile-root-relative path, or absolute for a file read from outside the
    /// compile root (the optional executor WASM).
    path: []const u8,
    sha256: [32]u8,
    size: u32,
    package: ?PackageIdentity = null,
};

pub const Options = struct {
    embed_executor: bool = false,
    minify_shaders: bool = false,
    validate_shaders: bool = false,
    executors_dir: ?[]const u8 = null,
};

pub const Input = struct {
    kind: InputKind,
    /// Null only for `sjon-root` read from stdin.
    path: ?[]u8,
    display_path: []u8,
    sha256: [32]u8,
    size: u32,
};

pub const Output = struct {
    /// Null when the artifact went to stdout.
    path: ?[]u8,
    sha256: [32]u8,
    size: u32,
};

pub const Manifest = struct {
    compiler_version: []u8,
    root: ?[]u8,
    options: Options,
    options_hash: [32]u8,
    inputs: []Input,
    output: Output,

    pub fn deinit(self: *Manifest, gpa: Allocator) void {
        gpa.free(self.compiler_version);
        if (self.root) |r| gpa.free(r);
        if (self.options.executors_dir) |e| gpa.free(e);
        for (self.inputs) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        gpa.free(self.inputs);
        if (self.output.path) |p| gpa.free(p);
        self.* = undefined;
    }

    /// The cache-correctness question, and the whole of TDD step 3's cache
    /// model: same compiler, same options, same root, same set of inputs with
    /// the same bytes. Mtime never appears.
    pub fn sameCompile(a: *const Manifest, b: *const Manifest) bool {
        return sameCompileImpl(a, b);
    }

    pub fn toJson(self: *const Manifest, gpa: Allocator) ![]u8 {
        return toJsonImpl(self, gpa);
    }

    pub fn parse(gpa: Allocator, bytes: []const u8) !Manifest {
        return parseImpl(gpa, bytes);
    }
};

pub const Spec = struct {
    compiler_version: []const u8,
    /// The CLI's spelling of the root document, or null for stdin.
    root_path: ?[]const u8,
    /// Absolute directory a compile-root-relative dependency path resolves
    /// against.
    base_dir: []const u8,
    /// The bytes the CLI actually read for the root (stdin or file).
    root_bytes: []const u8,
    dependencies: []const Dependency,
    options: Options,
    /// The CLI's spelling of the artifact, or null for stdout.
    output_path: ?[]const u8,
    output_bytes: []const u8,
};

pub const MissingInput = struct {
    /// Caller owns. The absolute path a manifest would otherwise have watched.
    path: []u8,

    pub fn deinit(self: *MissingInput, gpa: Allocator) void {
        gpa.free(self.path);
        self.* = undefined;
    }
};

pub const BuildResult = union(enum) {
    manifest: Manifest,
    missing_input: MissingInput,
};

/// Assemble one manifest from the bytes this compile read. A dependency whose
/// file has vanished by publish time is returned as `missing_input` rather than
/// written with a path that can never be watched.
pub fn build(gpa: Allocator, io: std.Io, spec: Spec) !BuildResult {
    std.debug.assert(spec.base_dir.len > 0);
    std.debug.assert(spec.output_bytes.len > 0);
    std.debug.assert(spec.root_bytes.len > 0);

    const base_abs = try absoluteLexical(gpa, io, spec.base_dir);
    defer gpa.free(base_abs);

    var inputs: std.ArrayListUnmanaged(Input) = .empty;
    errdefer {
        for (inputs.items) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        inputs.deinit(gpa);
    }

    // Root first: a watcher can answer "where did this compile start?" without
    // scanning the dependency list.
    var root_owned: ?[]u8 = null;
    errdefer if (root_owned) |r| gpa.free(r);
    {
        var abs: ?[]u8 = null;
        if (spec.root_path) |rp| {
            const lexical = try absoluteLexical(gpa, io, rp);
            abs = existingAbsolute(gpa, io, lexical) catch |err| switch (err) {
                error.FileNotFound => return .{ .missing_input = .{ .path = lexical } },
                else => {
                    gpa.free(lexical);
                    return err;
                },
            };
            gpa.free(lexical);
            root_owned = abs;
        }

        const display = try gpa.dupe(u8, spec.root_path orelse "<stdin>");
        const path_copy: ?[]u8 = if (abs) |a| try gpa.dupe(u8, a) else null;
        inputs.append(gpa, .{
            .kind = .sjon_root,
            .path = path_copy,
            .display_path = display,
            .sha256 = sha256(spec.root_bytes),
            .size = @intCast(spec.root_bytes.len),
        }) catch |err| {
            if (path_copy) |p| gpa.free(p);
            gpa.free(display);
            return err;
        };
    }

    for (spec.dependencies) |dep| {
        switch (try collectDependency(gpa, io, base_abs, dep, inputs.items)) {
            .input => |in| inputs.append(gpa, in) catch |err| {
                if (in.path) |p| gpa.free(p);
                gpa.free(in.display_path);
                return err;
            },
            .duplicate => {},
            .vanished => |gone| {
                freePartial(gpa, &inputs, root_owned);
                return .{ .missing_input = .{ .path = gone.path } };
            },
        }
    }

    const compiler_version = try gpa.dupe(u8, spec.compiler_version);
    errdefer gpa.free(compiler_version);
    const executors_dir: ?[]u8 = if (spec.options.executors_dir) |e| try gpa.dupe(u8, e) else null;
    errdefer if (executors_dir) |e| gpa.free(e);
    const output_path: ?[]u8 = if (spec.output_path) |p| try absoluteLexical(gpa, io, p) else null;
    errdefer if (output_path) |p| gpa.free(p);

    const options = Options{
        .embed_executor = spec.options.embed_executor,
        .minify_shaders = spec.options.minify_shaders,
        .validate_shaders = spec.options.validate_shaders,
        .executors_dir = executors_dir,
    };
    const options_hash = try hashOptions(gpa, options);
    const owned_inputs = try inputs.toOwnedSlice(gpa);
    // `toOwnedSlice` emptied the list, so the errdefer above no longer owns
    // these entries; from here the Manifest does.
    errdefer {
        for (owned_inputs) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        gpa.free(owned_inputs);
    }

    return .{ .manifest = .{
        .compiler_version = compiler_version,
        .root = root_owned,
        .options = options,
        .options_hash = options_hash,
        .inputs = owned_inputs,
        .output = .{
            .path = output_path,
            .sha256 = sha256(spec.output_bytes),
            .size = @intCast(spec.output_bytes.len),
        },
    } };
}

/// What one dependency row became.
const Collected = union(enum) {
    /// A new input, owned by the caller.
    input: Input,
    /// Already listed; nothing to add.
    duplicate,
    /// The file has vanished since it was read: its lexical path, which a
    /// refusal names and an attempt record keeps, and the kind it was read as.
    vanished: struct { path: []u8, kind: InputKind },
};

/// The input kind a dependency was read as. One rule for a file whether or not
/// it still exists, so an attempt lists a vanished file under the same kind a
/// success would have.
fn inputKindOf(dep: Dependency, path: []const u8) InputKind {
    return if (dep.package != null)
        .package_fragment
    else switch (dep.kind) {
        .import => .document,
        .wgsl => .wgsl_fragment,
        .data => if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".wasm")) .wasm else .data_blob,
    };
}

/// One dependency row as a manifest input: canonical path, kind and display
/// path, deduplicated against `listed`. The single place `build` and
/// `buildAttempt` agree on what an input row is, so an attempt cannot describe
/// a file a success would not.
fn collectDependency(gpa: Allocator, io: std.Io, base_abs: []const u8, dep: Dependency, listed: []const Input) !Collected {
    const lexical = if (std.fs.path.isAbsolute(dep.path))
        try gpa.dupe(u8, dep.path)
    else
        try std.fs.path.resolve(gpa, &.{ base_abs, dep.path });
    const canonical = existingAbsolute(gpa, io, lexical) catch |err| switch (err) {
        error.FileNotFound => return .{ .vanished = .{ .path = lexical, .kind = inputKindOf(dep, lexical) } },
        else => {
            gpa.free(lexical);
            return err;
        },
    };
    gpa.free(lexical);
    errdefer gpa.free(canonical);

    const kind = inputKindOf(dep, canonical);
    for (listed) |in| {
        if (in.kind != kind) continue;
        const in_path = in.path orelse continue;
        if (std.mem.eql(u8, in_path, canonical)) {
            gpa.free(canonical);
            return .duplicate;
        }
    }

    const display = if (dep.package) |pkg|
        try std.fmt.allocPrint(gpa, "{s}@{s}:{s}", .{ pkg.name, pkg.version, pkg.path })
    else
        try gpa.dupe(u8, dep.path);
    return .{ .input = .{
        .kind = kind,
        .path = canonical,
        .display_path = display,
        .sha256 = dep.sha256,
        .size = dep.size,
    } };
}

/// The document a naming form was written in.
pub const Referrer = struct {
    /// Absolute; null for a root that arrived on a stream.
    path: ?[]u8,
    display_path: []u8,

    pub fn deinit(self: *Referrer, gpa: Allocator) void {
        if (self.path) |p| gpa.free(p);
        gpa.free(self.display_path);
        self.* = undefined;
    }
};

/// One file a compile TRIED to read and could not. The other half of an
/// attempt: a watcher adds these to the last good set and recovers when one
/// appears.
pub const UnresolvedInput = struct {
    kind: InputKind,
    /// Absolute path a watcher can watch.
    path: []u8,
    /// The path as the document spelled it, normalised.
    display_path: []u8,
    /// `file_not_found`, `file_too_large`, `file_invalid_path`,
    /// `file_symlink_refused` or `file_unreadable` — the same code the located
    /// `validate --json` diagnostic carries.
    code: []const u8,
    /// The document the naming form was written in; null when the root arrived
    /// on a stream and nothing else named the file.
    referrer: ?Referrer,
    /// 1-based position of the naming form in `referrer` (or the root); 0 when
    /// the compiler had no location.
    line: u32,
    col: u32,

    pub fn deinit(self: *UnresolvedInput, gpa: Allocator) void {
        gpa.free(self.path);
        gpa.free(self.display_path);
        if (self.referrer) |*r| r.deinit(gpa);
        self.* = undefined;
    }
};

/// A FAILED compile's record. It shares the success manifest's envelope —
/// version, compiler, root, options — and nothing else: `status` is
/// `"failed"`, there is no `output`, the files read are listed under `read`
/// (not `inputs`), and every read that did not complete is under
/// `unresolved`. A consumer can therefore never mistake one for the other, and
/// the on-disk manifest stays what it was: a success record bound to its
/// artifact.
pub const Attempt = struct {
    compiler_version: []u8,
    root: ?[]u8,
    options: Options,
    options_hash: [32]u8,
    read: []Input,
    unresolved: []UnresolvedInput,
    /// The compiler's error name (`ValidationError`, `EmitError`, …) for a log.
    error_name: []const u8,

    pub fn deinit(self: *Attempt, gpa: Allocator) void {
        gpa.free(self.compiler_version);
        if (self.root) |r| gpa.free(r);
        if (self.options.executors_dir) |e| gpa.free(e);
        for (self.read) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        gpa.free(self.read);
        for (self.unresolved) |*u| u.deinit(gpa);
        gpa.free(self.unresolved);
        self.* = undefined;
    }

    pub fn toJson(self: *const Attempt, gpa: Allocator) ![]u8 {
        return attemptToJsonImpl(self, gpa);
    }
};

/// What a failed compile hands `buildAttempt`. `root_bytes` is null when the
/// root itself could not be read; the hashes of everything else are the ones
/// the read seam recorded, exactly as for a success.
pub const AttemptSpec = struct {
    compiler_version: []const u8,
    root_path: ?[]const u8,
    base_dir: []const u8,
    root_bytes: ?[]const u8,
    dependencies: []const Dependency,
    unresolved: []const UnresolvedRequest,
    options: Options,
    error_name: []const u8,
};

/// The compiler-side shape of one unresolved read, before paths are made
/// absolute. `referrer_path` is empty for the root document.
pub const UnresolvedRequest = struct {
    kind: ReadKind,
    path: []const u8,
    code: []const u8,
    referrer_path: []const u8 = "",
    line: u32 = 0,
    col: u32 = 0,
};

/// Assemble the record of a compile that failed. Unlike `build` this never
/// refuses: a file that has vanished since the attempt read it is still listed
/// with the hash the read recorded, because "this compile consumed those
/// bytes" is exactly the fact the host needs.
///
/// Complexity: O(read + unresolved) path resolutions.
pub fn buildAttempt(gpa: Allocator, io: std.Io, spec: AttemptSpec) !Attempt {
    std.debug.assert(spec.base_dir.len > 0);
    std.debug.assert(spec.error_name.len > 0);

    const base_abs = try absoluteLexical(gpa, io, spec.base_dir);
    defer gpa.free(base_abs);

    var read: std.ArrayListUnmanaged(Input) = .empty;
    errdefer {
        for (read.items) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        read.deinit(gpa);
    }
    var root_owned: ?[]u8 = null;
    errdefer if (root_owned) |r| gpa.free(r);

    if (spec.root_path) |rp| {
        const lexical = try absoluteLexical(gpa, io, rp);
        // A root that was read existed; one that has vanished since, or could
        // not be read at all, keeps its lexical path.
        root_owned = existingAbsolute(gpa, io, lexical) catch |err| switch (err) {
            error.FileNotFound => lexical,
            else => {
                gpa.free(lexical);
                return err;
            },
        };
        // An existing root was re-duped; the lexical spelling is spent.
        if (root_owned.?.ptr != lexical.ptr) gpa.free(lexical);
    }
    if (spec.root_bytes) |root_bytes| {
        const display = try gpa.dupe(u8, spec.root_path orelse "<stdin>");
        const path_copy: ?[]u8 = if (root_owned) |a| try gpa.dupe(u8, a) else null;
        read.append(gpa, .{
            .kind = .sjon_root,
            .path = path_copy,
            .display_path = display,
            .sha256 = sha256(root_bytes),
            .size = @intCast(root_bytes.len),
        }) catch |err| {
            if (path_copy) |p| gpa.free(p);
            gpa.free(display);
            return err;
        };
    }

    for (spec.dependencies) |dep| {
        switch (try collectDependency(gpa, io, base_abs, dep, read.items)) {
            .input => |in| read.append(gpa, in) catch |err| {
                if (in.path) |p| gpa.free(p);
                gpa.free(in.display_path);
                return err;
            },
            .duplicate => {},
            .vanished => |gone| {
                // Read, then gone: still listed, under the path it was read at
                // and the kind it was read as.
                const display = gpa.dupe(u8, dep.path) catch |err| {
                    gpa.free(gone.path);
                    return err;
                };
                read.append(gpa, .{
                    .kind = gone.kind,
                    .path = gone.path,
                    .display_path = display,
                    .sha256 = dep.sha256,
                    .size = dep.size,
                }) catch |err| {
                    gpa.free(gone.path);
                    gpa.free(display);
                    return err;
                };
            },
        }
    }

    var unresolved: std.ArrayListUnmanaged(UnresolvedInput) = .empty;
    errdefer {
        for (unresolved.items) |*u| u.deinit(gpa);
        unresolved.deinit(gpa);
    }
    for (spec.unresolved) |req| {
        const request = try unresolvedInput(gpa, io, base_abs, spec.root_path, req);
        unresolved.append(gpa, request) catch |err| {
            var r = request;
            r.deinit(gpa);
            return err;
        };
    }

    const compiler_version = try gpa.dupe(u8, spec.compiler_version);
    errdefer gpa.free(compiler_version);
    const executors_dir: ?[]u8 = if (spec.options.executors_dir) |e| try gpa.dupe(u8, e) else null;
    errdefer if (executors_dir) |e| gpa.free(e);
    const options = Options{
        .embed_executor = spec.options.embed_executor,
        .minify_shaders = spec.options.minify_shaders,
        .validate_shaders = spec.options.validate_shaders,
        .executors_dir = executors_dir,
    };
    const options_hash = try hashOptions(gpa, options);
    const owned_read = try read.toOwnedSlice(gpa);
    errdefer {
        for (owned_read) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        gpa.free(owned_read);
    }
    const owned_unresolved = try unresolved.toOwnedSlice(gpa);
    errdefer {
        for (owned_unresolved) |*u| u.deinit(gpa);
        gpa.free(owned_unresolved);
    }

    return .{
        .compiler_version = compiler_version,
        .root = root_owned,
        .options = options,
        .options_hash = options_hash,
        .read = owned_read,
        .unresolved = owned_unresolved,
        .error_name = spec.error_name,
    };
}

/// One unresolved request as a watchable row: absolute path, the document's
/// spelling, the code, and the referrer with the naming form's position.
fn unresolvedInput(gpa: Allocator, io: std.Io, base_abs: []const u8, root_path: ?[]const u8, req: UnresolvedRequest) !UnresolvedInput {
    std.debug.assert(req.path.len > 0);
    std.debug.assert(req.code.len > 0);
    // A root path is absolute and names itself; everything else sits under the
    // compile root like any other request.
    const is_root = if (root_path) |rp| std.mem.eql(u8, rp, req.path) else false;
    const lexical = if (std.fs.path.isAbsolute(req.path))
        try gpa.dupe(u8, req.path)
    else
        try std.fs.path.resolve(gpa, &.{ base_abs, req.path });
    errdefer gpa.free(lexical);
    const display = try gpa.dupe(u8, req.path);
    errdefer gpa.free(display);

    var referrer: ?Referrer = null;
    errdefer if (referrer) |*r| r.deinit(gpa);
    if (req.referrer_path.len > 0) {
        // An imported document named the file. It was composed, so it was
        // read; resolve it like any other dependency path.
        const ref_abs = if (std.fs.path.isAbsolute(req.referrer_path))
            try gpa.dupe(u8, req.referrer_path)
        else
            try std.fs.path.resolve(gpa, &.{ base_abs, req.referrer_path });
        errdefer gpa.free(ref_abs);
        referrer = .{ .path = ref_abs, .display_path = try gpa.dupe(u8, req.referrer_path) };
    } else if (root_path) |rp| {
        // The root document. It need not exist — a missing root is itself an
        // unresolved read — so its path is lexical, never canonicalised.
        referrer = .{ .path = try absoluteLexical(gpa, io, rp), .display_path = try gpa.dupe(u8, rp) };
    }

    return .{
        .kind = if (is_root) .sjon_root else switch (req.kind) {
            .import => .document,
            .wgsl => .wgsl_fragment,
            .data => if (std.ascii.eqlIgnoreCase(std.fs.path.extension(req.path), ".wasm")) .wasm else .data_blob,
        },
        .path = lexical,
        .display_path = display,
        .code = req.code,
        .referrer = referrer,
        .line = req.line,
        .col = req.col,
    };
}

fn attemptToJsonImpl(a: *const Attempt, gpa: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try w.print("{{\"version\":{d},\"status\":\"failed\",\"compilerVersion\":", .{manifest_version});
    try std.json.Stringify.value(a.compiler_version, .{}, w);
    try w.writeAll(",\"root\":");
    try writeOptionalString(w, a.root);
    try w.writeAll(",\"options\":{\"embedExecutor\":");
    try w.writeAll(if (a.options.embed_executor) "true" else "false");
    try w.writeAll(",\"minifyShaders\":");
    try w.writeAll(if (a.options.minify_shaders) "true" else "false");
    try w.writeAll(",\"validateShaders\":");
    try w.writeAll(if (a.options.validate_shaders) "true" else "false");
    try w.writeAll(",\"executorsDir\":");
    try writeOptionalString(w, a.options.executors_dir);
    try w.writeAll("},\"optionsHash\":");
    try writeHash(w, a.options_hash);
    try w.writeAll(",\"read\":[");
    for (a.read, 0..) |in, i| {
        if (i > 0) try w.writeByte(',');
        try writeInput(w, in);
    }
    try w.writeAll("],\"unresolved\":[");
    for (a.unresolved, 0..) |u, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try std.json.Stringify.value(u.kind.name(), .{}, w);
        try w.writeAll(",\"path\":");
        try writeOptionalString(w, u.path);
        try w.writeAll(",\"displayPath\":");
        try std.json.Stringify.value(u.display_path, .{}, w);
        try w.writeAll(",\"code\":");
        try std.json.Stringify.value(u.code, .{}, w);
        try w.writeAll(",\"referrer\":");
        if (u.referrer) |r| {
            try w.writeAll("{\"path\":");
            try writeOptionalString(w, r.path);
            try w.writeAll(",\"displayPath\":");
            try std.json.Stringify.value(r.display_path, .{}, w);
        } else {
            try w.writeAll("{\"path\":null,\"displayPath\":null");
        }
        // Closes the referrer object, then the unresolved row.
        try w.print(",\"line\":{d},\"column\":{d}}}}}", .{ u.line, u.col });
    }
    try w.writeAll("],\"error\":");
    try std.json.Stringify.value(a.error_name, .{}, w);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

/// One input row's object, as both the manifest's `inputs` and an attempt's
/// `read` spell it.
fn writeInput(w: *std.Io.Writer, in: Input) !void {
    try w.writeAll("{\"kind\":");
    try std.json.Stringify.value(in.kind.name(), .{}, w);
    try w.writeAll(",\"path\":");
    try writeOptionalString(w, in.path);
    try w.writeAll(",\"displayPath\":");
    try std.json.Stringify.value(in.display_path, .{}, w);
    try w.writeAll(",\"sha256\":");
    try writeHash(w, in.sha256);
    try w.print(",\"size\":{d}}}", .{in.size});
}

fn freePartial(gpa: Allocator, inputs: *std.ArrayListUnmanaged(Input), root: ?[]u8) void {
    if (root) |r| gpa.free(r);
    for (inputs.items) |in| {
        if (in.path) |p| gpa.free(p);
        gpa.free(in.display_path);
    }
    inputs.deinit(gpa);
    inputs.* = .empty;
}

fn cwdAbsolute(gpa: Allocator, io: std.Io) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.process.currentPath(io, &buf);
    return gpa.dupe(u8, buf[0..n]);
}

fn absoluteLexical(gpa: Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    const cwd = try cwdAbsolute(gpa, io);
    defer gpa.free(cwd);
    return std.fs.path.resolve(gpa, &.{ cwd, path });
}

fn existingAbsolute(gpa: Allocator, io: std.Io, absolute_path: []const u8) ![]u8 {
    std.debug.assert(std.fs.path.isAbsolute(absolute_path));
    try std.Io.Dir.accessAbsolute(io, absolute_path, .{});
    return gpa.dupe(u8, absolute_path);
}

/// The first file a previously written manifest names that is no longer on
/// disk. Borrows the path from `m`; the caller renders it.
pub fn vanishedInput(io: std.Io, m: *const Manifest) !?[]const u8 {
    for (m.inputs) |in| {
        const p = in.path orelse continue;
        std.Io.Dir.accessAbsolute(io, p, .{}) catch return p;
    }
    return null;
}

fn hashOptions(gpa: Allocator, o: Options) ![32]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print("embedExecutor={d}\nminifyShaders={d}\nvalidateShaders={d}\nexecutorsDir={s}\n", .{
        @intFromBool(o.embed_executor),
        @intFromBool(o.minify_shaders),
        @intFromBool(o.validate_shaders),
        o.executors_dir orelse "",
    });
    return sha256(out.written());
}

/// Replace `path` with `bytes` atomically: write an unnamed temporary file in
/// the destination's directory, then rename it over the destination.
pub fn writeFileAtomic(io: std.Io, path: []const u8, bytes: []const u8) !void {
    return writeFileAtomicInner(io, path, bytes, null);
}

const AtomicHook = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque) void,
};

fn writeFileAtomicInner(io: std.Io, path: []const u8, bytes: []const u8, hook: ?AtomicHook) !void {
    std.debug.assert(path.len > 0);
    std.debug.assert(bytes.len > 0);

    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    const half = bytes.len / 2;
    try atomic.file.writeStreamingAll(io, bytes[0..half]);
    if (hook) |h| h.call(h.ctx);
    try atomic.file.writeStreamingAll(io, bytes[half..]);
    try atomic.replace(io);
}

fn sameCompileImpl(a: *const Manifest, b: *const Manifest) bool {
    if (!std.mem.eql(u8, a.compiler_version, b.compiler_version)) return false;
    if (!std.mem.eql(u8, &a.options_hash, &b.options_hash)) return false;
    if (!optionalStringEql(a.root, b.root)) return false;
    if (a.inputs.len != b.inputs.len) return false;

    for (a.inputs) |ai| {
        var found = false;
        for (b.inputs) |bi| {
            if (ai.kind != bi.kind) continue;
            if (!optionalStringEql(ai.path, bi.path)) continue;
            if (!std.mem.eql(u8, &ai.sha256, &bi.sha256)) continue;
            if (ai.size != bi.size) continue;
            found = true;
            break;
        }
        if (!found) return false;
    }
    return true;
}

fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn writeOptionalString(w: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |s| {
        try std.json.Stringify.value(s, .{}, w);
    } else {
        try w.writeAll("null");
    }
}

fn writeHash(w: *std.Io.Writer, digest: [32]u8) !void {
    const hex = std.fmt.bytesToHex(digest, .lower);
    try w.writeByte('"');
    try w.writeAll(&hex);
    try w.writeByte('"');
}

fn toJsonImpl(m: *const Manifest, gpa: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try w.print("{{\"version\":{d},\"compilerVersion\":", .{manifest_version});
    try std.json.Stringify.value(m.compiler_version, .{}, w);
    try w.writeAll(",\"root\":");
    try writeOptionalString(w, m.root);
    try w.writeAll(",\"options\":{\"embedExecutor\":");
    try w.writeAll(if (m.options.embed_executor) "true" else "false");
    try w.writeAll(",\"minifyShaders\":");
    try w.writeAll(if (m.options.minify_shaders) "true" else "false");
    try w.writeAll(",\"validateShaders\":");
    try w.writeAll(if (m.options.validate_shaders) "true" else "false");
    try w.writeAll(",\"executorsDir\":");
    try writeOptionalString(w, m.options.executors_dir);
    try w.writeAll("},\"optionsHash\":");
    try writeHash(w, m.options_hash);
    try w.writeAll(",\"inputs\":[");
    for (m.inputs, 0..) |in, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try std.json.Stringify.value(in.kind.name(), .{}, w);
        try w.writeAll(",\"path\":");
        try writeOptionalString(w, in.path);
        try w.writeAll(",\"displayPath\":");
        try std.json.Stringify.value(in.display_path, .{}, w);
        try w.writeAll(",\"sha256\":");
        try writeHash(w, in.sha256);
        try w.print(",\"size\":{d}}}", .{in.size});
    }
    try w.writeAll("],\"output\":{\"path\":");
    try writeOptionalString(w, m.output.path);
    try w.writeAll(",\"sha256\":");
    try writeHash(w, m.output.sha256);
    try w.print(",\"size\":{d}}}}}\n", .{m.output.size});
    return out.toOwnedSlice();
}

fn parseHex32(text: []const u8) ![32]u8 {
    if (text.len != 64) return error.InvalidManifest;
    for (text) |c| {
        if (c >= 'A' and c <= 'F') return error.InvalidManifest;
        if (!std.ascii.isHex(c)) return error.InvalidManifest;
    }
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch return error.InvalidManifest;
    return out;
}

fn parseImpl(gpa: Allocator, bytes: []const u8) !Manifest {
    const WireInput = struct {
        kind: []const u8,
        path: ?[]const u8,
        displayPath: []const u8,
        sha256: []const u8,
        size: u32,
    };
    const WireOutput = struct {
        path: ?[]const u8,
        sha256: []const u8,
        size: u32,
    };
    const WireOptions = struct {
        embedExecutor: bool,
        minifyShaders: bool,
        validateShaders: bool,
        executorsDir: ?[]const u8,
    };
    const Wire = struct {
        version: u32,
        compilerVersion: []const u8,
        root: ?[]const u8,
        options: WireOptions,
        optionsHash: []const u8,
        inputs: []const WireInput,
        output: WireOutput,
    };

    var parsed = std.json.parseFromSlice(Wire, gpa, bytes, .{ .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.version != manifest_version) return error.InvalidManifest;
    // Paths are the watcher's only keys, and `vanishedInput` uses the absolute
    // syscall. A hand-edited or truncated manifest carrying a relative path is
    // refused here rather than asserted on later.
    if (wire.root) |r| {
        if (!std.fs.path.isAbsolute(r)) return error.InvalidManifest;
    }
    if (wire.output.path) |p| {
        if (!std.fs.path.isAbsolute(p)) return error.InvalidManifest;
    }
    for (wire.inputs) |in| {
        if (in.path) |p| {
            if (!std.fs.path.isAbsolute(p)) return error.InvalidManifest;
        }
    }

    const compiler_version = try gpa.dupe(u8, wire.compilerVersion);
    errdefer gpa.free(compiler_version);
    const root: ?[]u8 = if (wire.root) |r| try gpa.dupe(u8, r) else null;
    errdefer if (root) |r| gpa.free(r);
    const executors_dir: ?[]u8 = if (wire.options.executorsDir) |e| try gpa.dupe(u8, e) else null;
    errdefer if (executors_dir) |e| gpa.free(e);
    const output_path: ?[]u8 = if (wire.output.path) |p| try gpa.dupe(u8, p) else null;
    errdefer if (output_path) |p| gpa.free(p);

    const inputs = try gpa.alloc(Input, wire.inputs.len);
    var filled: usize = 0;
    errdefer {
        for (inputs[0..filled]) |in| {
            if (in.path) |p| gpa.free(p);
            gpa.free(in.display_path);
        }
        gpa.free(inputs);
    }
    for (wire.inputs, 0..) |win, i| {
        const kind = InputKind.fromName(win.kind) orelse return error.InvalidManifest;
        const path: ?[]u8 = if (win.path) |p| try gpa.dupe(u8, p) else null;
        const display = gpa.dupe(u8, win.displayPath) catch |err| {
            if (path) |p| gpa.free(p);
            return err;
        };
        const digest = parseHex32(win.sha256) catch |err| {
            if (path) |p| gpa.free(p);
            gpa.free(display);
            return err;
        };
        inputs[i] = .{
            .kind = kind,
            .path = path,
            .display_path = display,
            .sha256 = digest,
            .size = win.size,
        };
        filled += 1;
    }

    return .{
        .compiler_version = compiler_version,
        .root = root,
        .options = .{
            .embed_executor = wire.options.embedExecutor,
            .minify_shaders = wire.options.minifyShaders,
            .validate_shaders = wire.options.validateShaders,
            .executors_dir = executors_dir,
        },
        .options_hash = try parseHex32(wire.optionsHash),
        .inputs = inputs,
        .output = .{
            .path = output_path,
            .sha256 = try parseHex32(wire.output.sha256),
            .size = wire.output.size,
        },
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const Fixture = struct {
    tmp: *std.testing.TmpDir,
    gpa: Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    base_rel: []u8,
    base_abs: []u8,

    fn init(tmp: *std.testing.TmpDir) !Fixture {
        const gpa = testing.allocator;
        const io = testing.io;
        const base_rel = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer gpa.free(base_rel);
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.process.currentPath(io, &cwd_buf);
        const base_abs = try std.fs.path.resolve(gpa, &.{ cwd_buf[0..cwd_len], base_rel });
        return .{
            .tmp = tmp,
            .gpa = gpa,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .base_rel = base_rel,
            .base_abs = base_abs,
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.gpa.free(self.base_rel);
        self.gpa.free(self.base_abs);
    }

    fn specAlloc(self: *Fixture) Allocator {
        return self.arena.allocator();
    }

    fn put(self: *Fixture, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |dir| try self.tmp.dir.createDirPath(self.io, dir);
        try self.tmp.dir.writeFile(self.io, .{ .sub_path = rel, .data = data });
    }

    fn abs(self: *Fixture, rel: []const u8) ![]u8 {
        return std.fs.path.resolve(self.gpa, &.{ self.base_abs, rel });
    }

    fn lexicalAbs(self: *Fixture, rel: []const u8) ![]u8 {
        return std.fs.path.resolve(self.gpa, &.{ self.base_abs, rel });
    }
};

fn hashOf(bytes: []const u8) [32]u8 {
    return sha256(bytes);
}

fn baseSpec(f: *Fixture) !Spec {
    try f.put("main.sjon", "(define :name N :value 4)\n");
    try f.put("base.sjon", "(define :name N :value 8)\n");
    try f.put("frag.wgsl", "fn frag() -> f32 { return 0.5; }\n");
    try f.put("blob.bin", "\x01\x02\x03\x04");
    try f.put("mod.wasm", "\x00asm\x01\x00\x00\x00");
    try f.put("node_modules/@x/y/pngine.package.json", "{\"format\":1}");
    try f.put("node_modules/@x/y/wgsl/a.wgsl", "fn a() -> f32 { return 0.25; }\n");
    try f.put("out.pngb", "PNGB-output");

    const a = f.specAlloc();
    const root_abs = try std.fs.path.resolve(a, &.{ f.base_abs, "main.sjon" });
    const root_bytes = try std.Io.Dir.cwd().readFileAlloc(f.io, root_abs, a, .limited(1 << 20));
    const out_abs = try std.fs.path.resolve(a, &.{ f.base_abs, "out.pngb" });
    const out_bytes = try std.Io.Dir.cwd().readFileAlloc(f.io, out_abs, a, .limited(1 << 20));

    const deps = try a.alloc(Dependency, 6);
    deps[0] = .{ .kind = .import, .path = "base.sjon", .sha256 = hashOf("(define :name N :value 8)\n"), .size = "(define :name N :value 8)\n".len };
    deps[1] = .{ .kind = .wgsl, .path = "frag.wgsl", .sha256 = hashOf("fn frag() -> f32 { return 0.5; }\n"), .size = "fn frag() -> f32 { return 0.5; }\n".len };
    deps[2] = .{ .kind = .data, .path = "blob.bin", .sha256 = hashOf("\x01\x02\x03\x04"), .size = 4 };
    deps[3] = .{ .kind = .data, .path = "mod.wasm", .sha256 = hashOf("\x00asm\x01\x00\x00\x00"), .size = 8 };
    deps[4] = .{
        .kind = .import,
        .path = "node_modules/@x/y/pngine.package.json",
        .sha256 = hashOf("{\"format\":1}"),
        .size = "{\"format\":1}".len,
        .package = .{ .name = "@x/y", .version = "1.0.0", .path = "pngine.package.json" },
    };
    deps[5] = .{
        .kind = .wgsl,
        .path = "node_modules/@x/y/wgsl/a.wgsl",
        .sha256 = hashOf("fn a() -> f32 { return 0.25; }\n"),
        .size = "fn a() -> f32 { return 0.25; }\n".len,
        .package = .{ .name = "@x/y", .version = "1.0.0", .path = "wgsl/a.wgsl" },
    };

    return .{
        .compiler_version = "4.4.0",
        .root_path = root_abs,
        .base_dir = f.base_abs,
        .root_bytes = root_bytes,
        .dependencies = deps,
        .options = .{ .embed_executor = false, .minify_shaders = false, .validate_shaders = true },
        .output_path = out_abs,
        .output_bytes = out_bytes,
    };
}

/// `Spec` borrows from the fixture, and `build` must be called before the
/// fixture is freed. This helper keeps the borrowed bytes alive for a test.
fn buildFixtureManifest(f: *Fixture, spec: Spec) !Manifest {
    const r = try build(f.gpa, f.io, spec);
    return switch (r) {
        .manifest => |m| m,
        .missing_input => |mi| {
            var missing = mi;
            missing.deinit(f.gpa);
            return error.TestUnexpectedMissingInput;
        },
    };
}

const AtomicHookCtx = struct {
    io: std.Io,
    path: []const u8,
    saw_old: bool = false,
};

fn atomicHook(ctx: *anyopaque) void {
    const self: *AtomicHookCtx = @ptrCast(@alignCast(ctx));
    const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, testing.allocator, .limited(1 << 20)) catch return;
    defer testing.allocator.free(data);
    self.saw_old = std.mem.eql(u8, data, "old manifest");
}

fn expectExactKeys(obj: std.json.ObjectMap, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, obj.count());
    for (expected) |key| {
        try testing.expect(obj.contains(key));
    }
}

const SetTimestamp = std.Io.File.SetTimestamp;
