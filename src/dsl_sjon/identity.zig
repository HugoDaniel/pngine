//! The compile-time uniform identity table (VGPU-05 Task 1).
//!
//! Today the runtime uniform table is keyed by BARE field path: every buffer
//! shares one document-global namespace and the last parsed record wins, so
//! composing two documents that each declare `time` makes `setUniform("time")`
//! ambiguous, and `examples/graph_compose.sjon` works around that by renaming
//! WGSL fields.
//!
//! This module is the pure compile-side answer: every uniform-table row gets a
//! `qualified_name` of the form `<buffer_name>:<path>` — the plan's proposed
//! public spelling — plus its legacy bare alias. The table also records, with
//! typed rows rather than strings:
//!
//! - which bare paths are `Ambiguity`s (the same path at two or more
//!   destinations);
//! - which qualified names are `Conflict`s (one destination whose layout/range
//!   does not agree between declarations, one declaration fanned out to
//!   different physical buffers, or one name reached through different
//!   bind-group buffer slices);
//! - the document's `(control …)` names, which are a SEPARATE namespace.
//!
//! ## Buffer slices
//!
//! A bind-group entry may bind a SLICE of a buffer (`:offset`/`:size`), so a
//! row's `offset` is the PHYSICAL sum of that slice's offset and the struct
//! field's offset, and `slice_offset`/`slice_size` record the slice itself.
//! One row is produced per distinct binding destination (buffer plus slice).
//! When one qualified name is reached through more than one slice, the rows
//! disagree and become a `.sliced_binding` conflict: the name is NOT
//! addressable until the wire slice defines a selector, so `rowByQualified`
//! refuses it rather than silently routing a write into one slice.
//!
//! Nothing here touches the runtime parser or `setUniform`. VGPU-05 Task 2b
//! mirrors the finished rows into the host-only uniform identity block in the
//! uniform table's tail (`format.Builder.addIdentityRow` →
//! `identity_section.zig`); this module itself stays the pure compile-side
//! model, and the emitter builds a `Table` where it builds the uniform table
//! and hands ownership to a caller that asks through `Compiler.CompileInfo`.
//!
//! ## Qualified-name grammar
//!
//! A qualified name is split at its FIRST `:`. SJON's `:name` is a symbol and
//! the symbol grammar excludes `:`, so a legal `(buffer :name …)` can never
//! contain the separator; a reflected path is a dot-joined WGSL identifier
//! sequence, which excludes `:` and empty leaves for the same reason. The table
//! still VALIDATES both halves (`validateQualifiedParts`) instead of trusting
//! the upstream grammar: a synthetic row that would make the split ambiguous is
//! refused with a `QualificationError`, never escaped.
//!
//! A lowered buffer's public alias is its qualified name: the pass sugar names
//! the generated buffer `<pass>__ubuf`, so its fields are
//! `<pass>__ubuf:<path>` and the buffer half of the qualified name is exactly
//! that generated name (not the authored `(pass :name …)` spelling).
//!
//! All storage lives in one arena owned by the Table/Builder, so a caller that
//! asks for the table pays one allocation lifetime and frees it with
//! `Table.deinit` — there is no second, per-row ownership contract.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Whether the destination is pooled, as a FACT rather than a selection.
/// Which member a write reaches is the call's argument (`poolIndex`), so the
/// table records the pool's member count and chooses nothing. The selector
/// vocabulary (`"active"`, an integer member, all-members) belongs to the
/// runtime resolver slice; no producer here may pre-decide it.
pub const PoolRef = union(enum) {
    /// Not a pooled buffer.
    none,
    /// A ping-pong pool with this many sequential members.
    pooled: u8,
};

/// Which lowering stage produced the shader MODULE this row's binding was
/// reflected from — MODULE provenance, not the buffer's terminal writer and
/// not necessarily the physical destination. A lowered buffer's public alias
/// is its qualified name (`<pass>__ubuf:<path>`), so the buffer half is the
/// generated module name.
pub const Lowerer = enum {
    /// A `(buffer …)` / module the author wrote in this document.
    authored,
    /// A `(pass …)` / `(init …)` / `(select …)` hook output.
    pass_hook,
    /// A `(mips …)` hook output.
    mips_hook,
    /// A lowered module whose lowering hook is not one of the known sugar
    /// hooks (or whose provenance chain is empty). Never fold this into
    /// `.pass_hook`: "this is sugar we do not recognize" is a different fact
    /// from "a `(pass …)` hook produced it".
    unknown_hook,
    /// A module whose bytes came from an `(import …)`ed document.
    import,
};

/// One row of the identity table. Every string is arena-owned by the Table.
pub const IdentityRow = struct {
    /// The PNGB buffer BASE id the row writes into.
    buffer_id: u32,
    /// The SJON `(buffer :name …)` name.
    buffer_name: []const u8,
    /// The WGSL module name that declared the binding.
    module: []const u8,
    /// The WGSL binding variable, e.g. "inputs".
    binding_variable: []const u8,
    group: u8,
    binding: u8,
    /// The flattened field path, e.g. "view.position.x".
    path: []const u8,
    /// Physical range in the buffer: `slice_offset` plus the declaring
    /// struct's field offset. A resolver writing here writes the slice the
    /// shader actually reads.
    offset: u32,
    /// The leaf's own byte size (not the slice's).
    size: u32,
    /// The bind-group entry's `:offset`, 0 for a whole-buffer bind.
    slice_offset: u32,
    /// The bind-group entry's declared `:size`, 0 for "the rest of the buffer"
    /// (the wire's whole-buffer encoding when both slices are 0).
    slice_size: u32,
    /// The row's type/layout fingerprint: `shapeHashOf` of the declaring
    /// binding's sorted leaves, folded with this leaf's type and element count.
    /// Retained as PROVENANCE: the binding-level shape hash is not a leaf fact,
    /// so a subset-view declaration never turns into an `incompatible_layout`
    /// conflict. The leaf's own `uniform_type`/`elem_count` decide that.
    layout_signature: u64,
    /// The leaf's legacy `UniformType` encoding (a hash cannot tell a future
    /// resolver how to pack a qualified write).
    uniform_type: u8,
    /// Fixed-array element count; 0 = not an array (the legacy encoding).
    elem_count: u8,
    /// Whether this destination is pooled and, if so, its member count. The
    /// selector is the host call's to choose.
    pool: PoolRef,
    /// Which lowering stage produced the module the binding was reflected
    /// from (module provenance — see `Lowerer`).
    lowerer: Lowerer,
    /// `<buffer_name>:<path>` — the proposed public spelling. For a lowered
    /// pass buffer the buffer half is its generated alias (`<pass>__ubuf`),
    /// so this IS the buffer's stable public alias.
    qualified_name: []const u8,
    /// `<path>` — what `setUniform` accepts today.
    legacy_name: []const u8,
};

/// A bare path with more than one destination. `qualified_names` is sorted.
pub const Ambiguity = struct {
    path: []const u8,
    qualified_names: []const []const u8,
};

/// Why two rows with the same qualified/declaration identity disagree.
pub const ConflictKind = enum {
    /// The same field path at different offsets/sizes in one buffer.
    different_range,
    /// The same field path with a different LEAF type or element count (not
    /// the binding-level shape hash, which is provenance).
    incompatible_layout,
    /// The same qualified name claims a different physical buffer id. A
    /// different group/binding slot, pool tag, module, binding variable or
    /// lowering stage is provenance: the write reaches the same bytes, so it
    /// is one destination, not a conflict.
    different_destination,
    /// One module's declaration instantiated against different physical
    /// buffers by different pipelines.
    multiple_buffers,
    /// One qualified name is bound through more than one buffer slice (a
    /// bind-group entry `:offset`/`:size`) — the rows record different slices,
    /// so no single physical range (or wire selector) names them and the name
    /// resolves to nothing.
    sliced_binding,
};

/// Two sides of a disagreement, each a full row so both are named.
pub const Conflict = struct {
    kind: ConflictKind,
    left: IdentityRow,
    right: IdentityRow,
};

/// The compile-time uniform identity table. Slices are arena-owned; call
/// `deinit` once.
pub const Table = struct {
    rows: []const IdentityRow = &.{},
    ambiguities: []const Ambiguity = &.{},
    conflicts: []const Conflict = &.{},
    /// Control names, in declaration order (which is slot order). Controls are
    /// a separate namespace and never appear in `rows`/`ambiguities`.
    controls: []const []const u8 = &.{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Table) void {
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    /// The row with exactly this qualified name, or null. A same-name
    /// `Conflict` disputes the name and it resolves to NOTHING — the contract
    /// is "exactly one", so the table refuses to pick the first of several
    /// disagreeing declarations. A `.multiple_buffers` fan-out disputes no
    /// spelling (its two sides are different qualified names), so each of
    /// those still resolves. Bounded scans.
    pub fn rowByQualified(self: *const Table, qualified: []const u8) ?*const IdentityRow {
        if (self.conflictFor(qualified) != null) return null;
        for (self.rows) |*row| {
            if (std.mem.eql(u8, row.qualified_name, qualified)) return row;
        }
        return null;
    }

    /// The Conflict between two rows sharing this qualified name, or null.
    /// Only a same-name conflict makes a name inert: a disagreement across two
    /// DIFFERENT qualified names (the `.multiple_buffers` fan-out kind) leaves
    /// each name with exactly one declaration, and the bare path is the
    /// ambiguity's to refuse.
    pub fn conflictFor(self: *const Table, qualified: []const u8) ?*const Conflict {
        for (self.conflicts) |*c| {
            if (!std.mem.eql(u8, c.left.qualified_name, c.right.qualified_name)) continue;
            if (std.mem.eql(u8, c.left.qualified_name, qualified)) return c;
        }
        return null;
    }

    /// The ambiguity for this bare path, or null.
    pub fn ambiguityFor(self: *const Table, path: []const u8) ?*const Ambiguity {
        for (self.ambiguities) |*a| {
            if (std.mem.eql(u8, a.path, path)) return a;
        }
        return null;
    }

    pub fn hasControl(self: *const Table, name: []const u8) bool {
        for (self.controls) |c| {
            if (std.mem.eql(u8, c, name)) return true;
        }
        return false;
    }

    /// The one uniform row a BARE legacy name may resolve to, or null when it
    /// is not offered: a control wins the bare spelling, an ambiguity has no
    /// single destination, a conflict means the table will not guess between
    /// two declarations, and an absent name has none either.
    pub fn bareRow(self: *const Table, path: []const u8) ?*const IdentityRow {
        if (self.hasControl(path)) return null;
        if (self.ambiguityFor(path) != null) return null;
        for (self.conflicts) |c| {
            if (std.mem.eql(u8, c.left.legacy_name, path) or
                std.mem.eql(u8, c.right.legacy_name, path)) return null;
        }
        var found: ?*const IdentityRow = null;
        for (self.rows) |*row| {
            if (!std.mem.eql(u8, row.legacy_name, path)) continue;
            if (found != null) return null; // defensive: duplicates are ambiguities
            found = row;
        }
        return found;
    }
};

/// The emitter's input for one row; all slices are borrowed and copied.
pub const RowInput = struct {
    buffer_id: u32,
    buffer_name: []const u8,
    module: []const u8,
    binding_variable: []const u8,
    group: u8,
    binding: u8,
    path: []const u8,
    offset: u32,
    size: u32,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
    layout_signature: u64,
    /// The leaf's legacy `UniformType` byte.
    uniform_type: u8 = 0,
    /// Fixed-array element count; 0 = not an array.
    elem_count: u8 = 0,
    pool: PoolRef,
    lowerer: Lowerer,
};

pub const QualificationError = error{
    EmptyBufferName,
    EmptyPath,
    BufferNameContainsColon,
    PathContainsColon,
    MalformedPath,
};

pub const BuildError = Allocator.Error || QualificationError;

/// A split qualified name.
pub const QualifiedName = struct {
    buffer_name: []const u8,
    path: []const u8,
};

/// The row's type/layout fingerprint. `shape_hash` comes from
/// `uniforms.shapeHashOf` (the declaring binding's sorted leaves); the leaf's
/// type tag and element count distinguish two fields that happen to share a
/// path/offset but not a type.
pub fn layoutSignature(shape_hash: u64, uniform_type: u8, elem_count: u8) u64 {
    var h = std.hash.Wyhash.init(shape_hash);
    h.update(std.mem.asBytes(&uniform_type));
    h.update(std.mem.asBytes(&elem_count));
    return h.final();
}

/// Prove the two halves can be joined into one unambiguous qualified name.
/// Rejects `:` in either half (it is the separator), empty halves, and a path
/// with an empty leaf (leading/trailing/double dot).
pub fn validateQualifiedParts(buffer_name: []const u8, path: []const u8) QualificationError!void {
    if (buffer_name.len == 0) return error.EmptyBufferName;
    if (path.len == 0) return error.EmptyPath;
    if (std.mem.indexOfScalar(u8, buffer_name, ':') != null) return error.BufferNameContainsColon;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return error.PathContainsColon;
    if (path[0] == '.' or path[path.len - 1] == '.' or std.mem.indexOf(u8, path, "..") != null) {
        return error.MalformedPath;
    }
}

/// Split a qualified name at its FIRST colon, or null when the halves are not
/// valid (which is exactly the set of names that would be ambiguous).
pub fn splitQualified(qualified: []const u8) ?QualifiedName {
    const i = std.mem.indexOfScalar(u8, qualified, ':') orelse return null;
    const q: QualifiedName = .{ .buffer_name = qualified[0..i], .path = qualified[i + 1 ..] };
    validateQualifiedParts(q.buffer_name, q.path) catch return null;
    return q;
}

/// Accumulates rows into one arena and finalizes the ambiguity/conflict
/// classification. `finish` consumes the builder.
pub const Builder = struct {
    arena: ?std.heap.ArenaAllocator,
    rows: std.ArrayList(IdentityRow) = .empty,
    conflicts: std.ArrayList(Conflict) = .empty,
    controls: std.ArrayList([]const u8) = .empty,
    by_qualified: std.StringHashMapUnmanaged(usize) = .empty,
    /// Declaration key → the first row that declared it, stored BY VALUE: a
    /// deduplicated row has no index in `rows`, but its declaration still has
    /// to be visible to a later fan-out across buffers.
    by_declaration: std.StringHashMapUnmanaged(IdentityRow) = .empty,

    pub fn init(gpa: Allocator) Builder {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Builder) void {
        if (self.arena) |*a| a.deinit();
        self.* = undefined;
    }

    pub fn addControl(self: *Builder, name: []const u8) Allocator.Error!void {
        const a = self.arena.?.allocator();
        const owned = try a.dupe(u8, name);
        try self.controls.append(a, owned);
    }

    pub fn addRow(self: *Builder, input: RowInput) BuildError!void {
        try validateQualifiedParts(input.buffer_name, input.path);
        const a = self.arena.?.allocator();
        const buffer_name = try a.dupe(u8, input.buffer_name);
        const module = try a.dupe(u8, input.module);
        const binding_variable = try a.dupe(u8, input.binding_variable);
        const path = try a.dupe(u8, input.path);
        const qualified = try std.fmt.allocPrint(a, "{s}:{s}", .{ buffer_name, path });
        const row: IdentityRow = .{
            .buffer_id = input.buffer_id,
            .buffer_name = buffer_name,
            .module = module,
            .binding_variable = binding_variable,
            .group = input.group,
            .binding = input.binding,
            .path = path,
            .offset = input.offset,
            .size = input.size,
            .slice_offset = input.slice_offset,
            .slice_size = input.slice_size,
            .layout_signature = input.layout_signature,
            .uniform_type = input.uniform_type,
            .elem_count = input.elem_count,
            .pool = input.pool,
            .lowerer = input.lowerer,
            .qualified_name = qualified,
            .legacy_name = path,
        };

        const dkey = try std.fmt.allocPrint(a, "{s}\x1f{s}\x1f{d}\x1f{d}\x1f{s}", .{
            module, binding_variable, row.group, row.binding, path,
        });
        // Register the declaration BEFORE the dedupe return below: a row that
        // is one physical destination is still proof this module declares the
        // name, so binding that declaration to a second buffer must still
        // report `multiple_buffers`. The row is stored by value because a
        // deduplicated duplicate has no index in `rows`.
        if (self.by_declaration.get(dkey)) |prev| {
            if (prev.buffer_id != row.buffer_id) {
                try self.conflicts.append(a, .{
                    .kind = .multiple_buffers,
                    .left = prev,
                    .right = row,
                });
            }
        } else {
            try self.by_declaration.put(a, dkey, row);
        }

        if (self.by_qualified.get(qualified)) |first_idx| {
            const prev = self.rows.items[first_idx];
            // "Deduplicate only when all identity/layout facts agree." An
            // exactly repeated row is one destination, not a second one.
            if (rowEquals(prev, row)) return;
            try self.noteQualifiedConflict(prev, row);
        }

        const idx = self.rows.items.len;
        try self.rows.append(a, row);
        if (!self.by_qualified.contains(qualified)) {
            try self.by_qualified.put(a, qualified, idx);
        }
    }

    /// Whether two rows record the same PHYSICAL destination. Only the leaf's
    /// own facts decide: buffer id, physical range, slice, leaf type and
    /// element count. Module, binding variable, group/binding slot, pool tag,
    /// lowerer and the binding-level layout signature are provenance — two
    /// modules declaring one struct over one buffer are one destination, and
    /// so are two binding slots that reach the same bytes.
    fn rowEquals(a: IdentityRow, b: IdentityRow) bool {
        return a.buffer_id == b.buffer_id and
            a.offset == b.offset and
            a.size == b.size and
            a.slice_offset == b.slice_offset and
            a.slice_size == b.slice_size and
            a.uniform_type == b.uniform_type and
            a.elem_count == b.elem_count;
    }

    /// Classify a repeat of one qualified name that `rowEquals` did not
    /// deduplicate. Every arm below is a real physical fact, never provenance:
    /// a pair that agrees on the leaf (whatever its module, binding slot or
    /// lowering stage) already returned from `addRow` as one destination.
    fn noteQualifiedConflict(self: *Builder, prev: IdentityRow, row: IdentityRow) !void {
        const kind: ConflictKind = if (prev.slice_offset != row.slice_offset or
            prev.slice_size != row.slice_size)
            // The slice itself differs: a resolver has no wire selector to
            // choose one, so even equal physical sums are not addressable as
            // one name. This outranks range/layout: both rows are the same
            // leaf of the same declaration, reached through different slices.
            .sliced_binding
        else if (prev.offset != row.offset or prev.size != row.size)
            .different_range
        else if (prev.uniform_type != row.uniform_type or
            prev.elem_count != row.elem_count)
            // The LEAF's type/count, not `layout_signature`: that hash includes
            // the declaring binding's whole shape, so a subset-view declaration
            // would falsely trip a conflict.
            .incompatible_layout
        else if (prev.buffer_id != row.buffer_id)
            .different_destination
        else
            // `rowEquals` compares exactly the fields above; reaching here would
            // mean it has been widened without widening this ladder. Never
            // invent a conflict the table cannot justify.
            return;
        try self.conflicts.append(self.arena.?.allocator(), .{ .kind = kind, .left = prev, .right = row });
    }

    pub fn finish(self: *Builder) Allocator.Error!Table {
        const a = self.arena.?.allocator();

        // One record per bare path that lands on two or more qualified
        // destinations. The qualified spellings are deduplicated and sorted so
        // the table is deterministic and a refusal can print them in order.
        var by_path: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty;
        for (self.rows.items) |row| {
            const gop = try by_path.getOrPut(a, row.path);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            var seen = false;
            for (gop.value_ptr.items) |q| {
                if (std.mem.eql(u8, q, row.qualified_name)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try gop.value_ptr.append(a, row.qualified_name);
        }
        var ambiguities: std.ArrayList(Ambiguity) = .empty;
        var it = by_path.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.items.len < 2) continue;
            std.mem.sort([]const u8, e.value_ptr.items, {}, struct {
                fn lt(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lt);
            try ambiguities.append(a, .{
                .path = e.key_ptr.*,
                .qualified_names = try e.value_ptr.toOwnedSlice(a),
            });
        }
        std.mem.sort(Ambiguity, ambiguities.items, {}, struct {
            fn lt(_: void, x: Ambiguity, y: Ambiguity) bool {
                return std.mem.lessThan(u8, x.path, y.path);
            }
        }.lt);

        return table: {
            const owned: Table = .{
                .rows = try self.rows.toOwnedSlice(a),
                .ambiguities = try ambiguities.toOwnedSlice(a),
                .conflicts = try self.conflicts.toOwnedSlice(a),
                .controls = try self.controls.toOwnedSlice(a),
                .arena = self.arena.?,
            };
            self.arena = null;
            break :table owned;
        };
    }
};
