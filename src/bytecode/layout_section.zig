//! VGPU-06 Task 3 — the host-only general layout block in the uniform
//! table's tail.
//!
//! The encoding was selected by measurement before this file existed. Over the
//! complete real example corpus (215 documents, 410 binding roots, 1,745 type
//! instances), the full instance tree (encoding A) measured 97,428 B and the
//! deduplicated type-node table (B) 58,144 B; B wins by 39,284 B, so B is
//! implemented: a deduplicated type-node table plus one canonical row per
//! maximal non-struct leaf. See `docs/plans/vgpu/06-general-layout-packing.md`
//! ("Implementation record (Task 3 measurement)") and
//! `tests/fixtures/layout/block-sizes.json` (schema 2) for both corpora and the
//! no-threshold selection rule.
//!
//! ## Placement
//!
//! The block sits INSIDE the uniform-table section, after the legacy name
//! blocks and after the identity block when present. Header flag bit 9
//! (`has_layout_block`) says it exists. Its start is the identity block's end
//! when bit 8 is set, else the legacy uniform parser's cursor; its declared
//! length bounds it. No header offset was added. Every pre-block reader is
//! count-bounded and ignores the unknown tail; the shipping executor never
//! reads the uniform table at all.
//!
//! An EMPTY table serializes to zero bytes with the flag clear, so a document
//! with no reflected host layouts stays byte-identical to pre-block output.
//!
//! ## Layout
//!
//! ```text
//! Header (16 bytes)
//!   [0..4]  magic  "PNLB"
//!   [4]     version u8 (1)
//!   [5]     flags   u8 (reserved, 0)
//!   [6..8]  type_count    u16 LE
//!   [8..10] leaf_count    u16 LE
//!   [10..12] binding_count u16 LE
//!   [12..16] section_length u32 LE (header + tables + names; trailing bytes
//!                                   after it are ignored)
//!
//! Type node (36 bytes, fixed)
//!   [0]      kind u8 (0 scalar, 1 vector, 2 matrix, 3 struct, 4 array,
//!                    5 atomic, 6 unsupported)
//!   [1]      scalar_kind u8 (0 none, 1 f32, 2 i32, 3 u32, 4 f16)
//!   [2]      flags u8 (bit 0 runtimeSized)
//!   [3]      width u8 (vector width; 0 = none)
//!   [4..6]   member_count u16
//!   [6..8]   type_name_id u16 (0xFFFF = no name)
//!   [8..12]  size u32
//!   [12..16] align u32
//!   [16..20] stride u32 (0 = none)
//!   [20..24] count u32 (0 = none; fixed arrays require > 0)
//!   [24]     columns u8 (0 = none)
//!   [25]     rows u8 (0 = none)
//!   [26..28] attribute align u16 (0 = none)
//!   [28..32] attribute size u32 (0 = none)
//!   [32..34] element type node u16 (0xFFFF = none)
//!   [34..36] first member u16 (0xFFFF = none)
//!
//! Member (8 bytes)
//!   [0..2]   name_id u16
//!   [2..4]   type_node u16
//!   [4..8]   offset u32 (relative to the parent struct)
//!
//! Leaf (8 bytes) — one per maximal non-struct node
//!   [0..2]   binding_index u16
//!   [2..4]   type_node u16
//!   [4..8]   offset u32 (absolute from the binding start)
//!
//! Binding (12 bytes)
//!   [0..2]   module name id u16
//!   [2..4]   binding variable name id u16
//!   [4]      group u8
//!   [5]      binding u8
//!   [6]      address_space u8 (0 uniform, 1 storage, 2 handle/unknown)
//!   [7]      reserved u8 (0)
//!   [8..10]  root type node u16
//!   [10..12] reserved u16 (0)
//!
//! Names: u16 count, then [length u16][UTF-8 bytes]. Names are block-local,
//! never in the payload's main string table, so the block is self-contained.
//! ```
//!
//! All integers little-endian. Everything is count-bounded and length-bounded;
//! every malformed shape is a TYPED error. An unknown kind tag is reported as
//! `unsupported` for that path and skipped as an opaque subtree (bounded by the
//! parent's declared structure), never interpreted as f32 and never allowed to
//! poison a known sibling. Type nodes are shared, so the parser rejects a
//! cycle, a dangling node index, a member past its parent, a duplicate leaf
//! path, and a depth past 64. Nonzero reserved bytes and malformed UTF-8 names
//! are malformed, so every accepted block round-trips byte-identically.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Magic bytes identifying the layout block.
pub const MAGIC: *const [4]u8 = "PNLB";

/// Current layout-block version.
pub const VERSION: u8 = 1;

/// Header size in bytes.
pub const HEADER_SIZE: u32 = 16;

/// One type-node row's fixed size in bytes.
pub const TYPE_SIZE: u32 = 36;

/// One member row's fixed size in bytes.
pub const MEMBER_SIZE: u32 = 8;

/// One leaf row's fixed size in bytes.
pub const LEAF_SIZE: u32 = 8;

/// One binding row's fixed size in bytes.
pub const BINDING_SIZE: u32 = 12;

/// No type node / name / member range.
pub const NONE: u16 = 0xFFFF;

/// Caps. The uniform table itself is bounded by MAX_BINDINGS (256) ×
/// MAX_FIELDS (64) = 16,384 leaf records; mirror that for type/leaf counts.
pub const MAX_TYPES: u16 = 16_384;
pub const MAX_LEAVES: u16 = 16_384;
pub const MAX_MEMBERS: u32 = 65_535;
pub const MAX_BINDINGS: u16 = 1_024;
pub const MAX_DEPTH: u16 = 64;
/// A shared DAG can expand very fast; bound the validation walk.
pub const MAX_EXPANDED: u32 = 1 << 20;

pub const Kind = enum(u8) {
    scalar = 0,
    vector = 1,
    matrix = 2,
    @"struct" = 3,
    array = 4,
    atomic = 5,
    unsupported = 6,
};

pub const ScalarKind = enum(u8) {
    none = 0,
    f32 = 1,
    i32 = 2,
    u32 = 3,
    f16 = 4,
};

pub const AddressSpace = enum(u8) {
    uniform = 0,
    storage = 1,
    other = 2,
};

pub const Attributes = struct {
    alignment: ?u32 = null,
    size: ?u32 = null,
};

/// One reflected member as the writer takes it.
pub const MemberInput = struct {
    name: []const u8,
    /// Relative to the parent struct.
    offset: u32,
    node: *const NodeInput,
};

/// One reflected layout node as the writer takes it. This is the target model
/// (`npm/pngine/src/layout-model.js`) in compile-side form.
pub const NodeInput = struct {
    kind: Kind,
    type_name: []const u8 = "",
    size: u32 = 0,
    alignment: u32 = 0,
    stride: ?u32 = null,
    count: ?u32 = null,
    runtime_sized: bool = false,
    columns: ?u8 = null,
    rows: ?u8 = null,
    width: ?u8 = null,
    scalar_kind: ScalarKind = .none,
    attributes: Attributes = .{},
    element: ?*const NodeInput = null,
    members: []const MemberInput = &.{},
};

/// One binding as the writer takes it.
pub const BindingInput = struct {
    module: []const u8,
    variable: []const u8,
    group: u8,
    binding: u8,
    address_space: AddressSpace,
    root: *const NodeInput,
};

/// A type node as the reader returns it. Names borrow the block bytes.
pub const TypeView = struct {
    /// The literal wire tag. Known tags map to `kind`; an unknown newer tag is
    /// retained here and interpreted as `.unsupported` (skip-with-explicit-
    /// unsupported), never as f32, so a parse→serialize round trip is exact.
    raw_kind: u8,
    kind: Kind,
    scalar_kind: ScalarKind,
    runtime_sized: bool,
    width: u8,
    member_count: u16,
    type_name_id: u16,
    type_name: []const u8,
    size: u32,
    alignment: u32,
    stride: ?u32,
    count: ?u32,
    columns: ?u8,
    rows: ?u8,
    attributes: Attributes,
    element: ?u16,
    first_member: u16,

    pub fn memberSlice(self: *const TypeView, members: []const MemberView) []const MemberView {
        if (self.member_count == 0) return &.{};
        return members[self.first_member..][0..self.member_count];
    }
};

pub const MemberView = struct {
    name_id: u16,
    name: []const u8,
    type_node: u16,
    offset: u32,
};

pub const LeafView = struct {
    binding_index: u16,
    type_node: u16,
    offset: u32,
};

pub const BindingView = struct {
    module_id: u16,
    module: []const u8,
    variable_id: u16,
    variable: []const u8,
    group: u8,
    binding: u8,
    address_space: AddressSpace,
    root: u16,
};

/// The parsed block. Arrays are owned by the caller's allocator; every name
/// slice borrows the block bytes (which must outlive this value).
pub const Block = struct {
    types: []TypeView,
    members: []MemberView,
    leaves: []LeafView,
    bindings: []BindingView,
    names: []const []const u8,
    length: u32,

    pub fn deinit(self: *Block, gpa: Allocator) void {
        gpa.free(self.types);
        gpa.free(self.members);
        gpa.free(self.leaves);
        gpa.free(self.bindings);
        gpa.free(self.names);
        self.* = undefined;
    }

    /// Find a binding by module + variable name. Names are bytes, so the
    /// caller can look up without allocating.
    pub fn findBinding(self: *const Block, module: []const u8, variable: []const u8) ?u16 {
        for (self.bindings, 0..) |binding, i| {
            if (std.mem.eql(u8, binding.module, module) and
                std.mem.eql(u8, binding.variable, variable)) return @intCast(i);
        }
        return null;
    }

    /// Resolve a dot path from a binding root. The returned node index is the
    /// type node; `offset` is absolute from the binding start. An empty path
    /// names the binding root.
    pub fn resolvePath(self: *const Block, binding_index: u16, path: []const u8) Error!?PathView {
        if (binding_index >= self.bindings.len) return error.LayoutNodeOutOfRange;
        var node = self.bindings[binding_index].root;
        var absolute: u64 = 0;
        if (path.len == 0) return .{ .type_node = node, .offset = 0 };
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |segment| {
            if (segment.len == 0) return error.LayoutNameMalformed;
            const type_view = &self.types[node];
            if (type_view.kind != .@"struct") return null;
            var found: ?MemberView = null;
            for (type_view.memberSlice(self.members)) |member| {
                if (std.mem.eql(u8, member.name, segment)) {
                    found = member;
                    break;
                }
            }
            const member = found orelse return null;
            absolute = std.math.add(u64, absolute, member.offset) catch
                return error.LayoutMemberOutOfRange;
            node = member.type_node;
        }
        if (absolute > std.math.maxInt(u32)) return error.LayoutMemberOutOfRange;
        return .{ .type_node = node, .offset = @intCast(absolute) };
    }
};

pub const PathView = struct {
    type_node: u16,
    offset: u32,
};

pub const Error = error{
    InvalidLayoutMagic,
    UnsupportedLayoutVersion,
    InvalidLayoutHeader,
    InvalidLayoutReserved,
    InvalidLayoutLength,
    LayoutCountExceedsSection,
    TruncatedLayoutBlock,
    LayoutNameOutOfRange,
    LayoutNameEmpty,
    LayoutNameDuplicate,
    LayoutNameMalformed,
    InvalidLayoutKind,
    UnsupportedLayoutKind,
    InvalidLayoutScalarKind,
    InvalidLayoutAddressSpace,
    InvalidLayoutShape,
    LayoutNodeOutOfRange,
    LayoutMemberOutOfRange,
    LayoutMemberMisaligned,
    LayoutMemberPathDuplicate,
    LayoutMemberCountMismatch,
    LayoutCycle,
    LayoutTooDeep,
    LayoutTooLarge,
    LayoutBindingDuplicate,
};

const SerializeError = error{
    OutOfMemory,
    LayoutTooDeep,
    LayoutTooLarge,
    LayoutNameEmpty,
    LayoutNameMalformed,
    LayoutNameDuplicate,
    InvalidLayoutShape,
    LayoutMemberOutOfRange,
    LayoutMemberMisaligned,
    LayoutMemberPathDuplicate,
    LayoutBindingDuplicate,
};

pub const Header = struct {
    version: u8,
    type_count: u16,
    leaf_count: u16,
    binding_count: u16,
    length: u32,
};

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn writeU16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn writeU32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn isPowerOfTwo(value: u32) bool {
    return value != 0 and (value & (value - 1)) == 0;
}

fn u32OrNone(value: ?u32) u32 {
    return value orelse 0;
}

/// Serialize bindings into the block. Empty bindings → zero bytes (the block
/// is absent and header flag bit 9 stays clear). Bindings are sorted by a
/// total order and type nodes are deduplicated structurally, so a recompile
/// cannot reorder them. Caller owns the returned bytes.
pub fn serialize(gpa: Allocator, bindings: []const BindingInput) SerializeError![]u8 {
    if (bindings.len == 0) return gpa.alloc(u8, 0);
    if (bindings.len > MAX_BINDINGS) return error.LayoutTooLarge;
    try validateInput(gpa, bindings);

    const ordered = try gpa.alloc(BindingInput, bindings.len);
    defer gpa.free(ordered);
    @memcpy(ordered, bindings);
    std.mem.sort(BindingInput, ordered, {}, bindingLessThan);

    var writer = Writer.init(gpa);
    defer writer.deinit();

    for (ordered, 0..) |input, i| {
        const root = try writer.internType(input.root, 0);
        try writer.bindings.append(gpa, .{
            .module_id = try writer.names.intern(input.module),
            .variable_id = try writer.names.intern(input.variable),
            .group = input.group,
            .binding = input.binding,
            .address_space = input.address_space,
            .root = root,
        });
        try writer.emitLeaves(input.root, 0, @intCast(i));
    }

    const names_bytes = writer.names.encodedSize() catch return error.LayoutTooLarge;
    const total64: u64 = HEADER_SIZE +
        @as(u64, writer.types.items.len) * TYPE_SIZE +
        @as(u64, writer.members.items.len) * MEMBER_SIZE +
        @as(u64, writer.leaves.items.len) * LEAF_SIZE +
        @as(u64, writer.bindings.items.len) * BINDING_SIZE +
        names_bytes;
    if (total64 > std.math.maxInt(u32)) return error.LayoutTooLarge;
    const total: u32 = @intCast(total64);

    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);
    @memcpy(out[0..4], MAGIC);
    out[4] = VERSION;
    out[5] = 0;
    writeU16(out, 6, @intCast(writer.types.items.len));
    writeU16(out, 8, @intCast(writer.leaves.items.len));
    writeU16(out, 10, @intCast(writer.bindings.items.len));
    writeU32(out, 12, total);

    var offset: usize = HEADER_SIZE;
    for (writer.types.items) |type_row| {
        writeTypeRow(out, offset, type_row);
        offset += TYPE_SIZE;
    }
    for (writer.members.items) |member| {
        writeU16(out, offset, member.name_id);
        writeU16(out, offset + 2, member.type_node);
        writeU32(out, offset + 4, member.offset);
        offset += MEMBER_SIZE;
    }
    for (writer.leaves.items) |leaf| {
        writeU16(out, offset, leaf.binding_index);
        writeU16(out, offset + 2, leaf.type_node);
        writeU32(out, offset + 4, leaf.offset);
        offset += LEAF_SIZE;
    }
    for (writer.bindings.items) |binding| {
        writeU16(out, offset, binding.module_id);
        writeU16(out, offset + 2, binding.variable_id);
        out[offset + 4] = binding.group;
        out[offset + 5] = binding.binding;
        out[offset + 6] = @intFromEnum(binding.address_space);
        out[offset + 7] = 0;
        writeU16(out, offset + 8, binding.root);
        writeU16(out, offset + 10, 0);
        offset += BINDING_SIZE;
    }
    offset = writer.names.write(out, offset) catch return error.LayoutTooLarge;
    assert(offset == total);
    return out;
}

const TypeRow = struct {
    raw_kind: u8,
    kind: Kind,
    scalar_kind: ScalarKind,
    runtime_sized: bool,
    width: u8,
    member_count: u16,
    type_name_id: u16,
    size: u32,
    alignment: u32,
    stride: ?u32,
    count: ?u32,
    columns: u8,
    rows: u8,
    attributes: Attributes,
    element: u16,
    first_member: u16,
};

const MemberRow = struct {
    name_id: u16,
    type_node: u16,
    offset: u32,
};

const LeafRow = struct {
    binding_index: u16,
    type_node: u16,
    offset: u32,
};

const BindingRow = struct {
    module_id: u16,
    variable_id: u16,
    group: u8,
    binding: u8,
    address_space: AddressSpace,
    root: u16,
};

fn writeTypeRow(out: []u8, at: usize, row: TypeRow) void {
    out[at + 0] = row.raw_kind;
    out[at + 1] = @intFromEnum(row.scalar_kind);
    out[at + 2] = if (row.runtime_sized) 1 else 0;
    out[at + 3] = row.width;
    writeU16(out, at + 4, row.member_count);
    writeU16(out, at + 6, row.type_name_id);
    writeU32(out, at + 8, row.size);
    writeU32(out, at + 12, row.alignment);
    writeU32(out, at + 16, u32OrNone(row.stride));
    writeU32(out, at + 20, u32OrNone(row.count));
    out[at + 24] = row.columns;
    out[at + 25] = row.rows;
    writeU16(out, at + 26, @intCast(row.attributes.alignment orelse 0));
    writeU32(out, at + 28, row.attributes.size orelse 0);
    writeU16(out, at + 32, row.element);
    writeU16(out, at + 34, row.first_member);
}

const NameTable = struct {
    // Set by Writer.init because Zig has no structural default carrying the
    // allocator.
    gpa: Allocator = undefined,
    ids: std.StringHashMapUnmanaged(u16) = .empty,
    names: std.ArrayListUnmanaged([]const u8) = .empty,

    fn intern(self: *NameTable, name: []const u8) SerializeError!u16 {
        if (name.len == 0) return error.LayoutNameEmpty;
        if (!std.unicode.utf8ValidateSlice(name)) return error.LayoutNameMalformed;
        if (name.len > std.math.maxInt(u16)) return error.LayoutTooLarge;
        if (self.ids.get(name)) |id| return id;
        if (self.names.items.len >= std.math.maxInt(u16)) return error.LayoutTooLarge;
        const id: u16 = @intCast(self.names.items.len);
        try self.names.append(self.gpa, name);
        try self.ids.put(self.gpa, name, id);
        return id;
    }

    fn encodedSize(self: *const NameTable) SerializeError!u32 {
        var total: u64 = 2;
        for (self.names.items) |name| total += 2 + name.len;
        if (total > std.math.maxInt(u32)) return error.LayoutTooLarge;
        return @intCast(total);
    }

    fn write(self: *const NameTable, out: []u8, start: usize) SerializeError!usize {
        var offset = start;
        writeU16(out, offset, @intCast(self.names.items.len));
        offset += 2;
        for (self.names.items) |name| {
            writeU16(out, offset, @intCast(name.len));
            offset += 2;
            @memcpy(out[offset..][0..name.len], name);
            offset += name.len;
        }
        return offset;
    }

    fn deinit(self: *NameTable) void {
        self.ids.deinit(self.gpa);
        self.names.deinit(self.gpa);
        self.* = undefined;
    }
};

const Writer = struct {
    gpa: Allocator,
    names: NameTable,
    keys: std.StringHashMapUnmanaged(u16),
    scratch: std.ArrayListUnmanaged(u8),
    types: std.ArrayListUnmanaged(TypeRow),
    members: std.ArrayListUnmanaged(MemberRow),
    leaves: std.ArrayListUnmanaged(LeafRow),
    bindings: std.ArrayListUnmanaged(BindingRow),

    fn init(gpa: Allocator) Writer {
        return .{
            .gpa = gpa,
            .names = .{ .gpa = gpa },
            .keys = .empty,
            .scratch = .empty,
            .types = .empty,
            .members = .empty,
            .leaves = .empty,
            .bindings = .empty,
        };
    }

    fn deinit(self: *Writer) void {
        var it = self.keys.iterator();
        while (it.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.keys.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
        self.types.deinit(self.gpa);
        self.members.deinit(self.gpa);
        self.leaves.deinit(self.gpa);
        self.bindings.deinit(self.gpa);
        self.names.deinit();
    }

    fn internType(self: *Writer, node: *const NodeInput, depth: u16) SerializeError!u16 {
        if (depth > MAX_DEPTH) return error.LayoutTooDeep;

        // Intern descendants FIRST, then append this node's own member rows as
        // one contiguous range. A struct member's child may itself be a struct
        // with members; appending the parent's row in the same loop would
        // interleave the two ranges and make first_member+member_count wrong.
        const element = if (node.element) |el| try self.internType(el, depth + 1) else NONE;
        var child_nodes: std.ArrayListUnmanaged(u16) = .empty;
        defer child_nodes.deinit(self.gpa);
        for (node.members) |member| {
            try child_nodes.append(self.gpa, try self.internType(member.node, depth + 1));
        }
        const first_member = self.members.items.len;
        errdefer self.members.items.len = first_member;
        for (node.members, child_nodes.items) |member, child| {
            try self.members.append(self.gpa, .{
                .name_id = try self.names.intern(member.name),
                .type_node = child,
                .offset = member.offset,
            });
        }
        const type_name_id = if (node.type_name.len > 0) try self.names.intern(node.type_name) else NONE;

        try self.scratch.resize(self.gpa, 0);
        try self.appendKey(@intFromEnum(node.kind));
        try self.appendKey(@intFromEnum(node.scalar_kind));
        try self.appendKey(if (node.runtime_sized) 1 else 0);
        try self.appendKey(node.width orelse 0);
        try self.appendKey16(@intCast(node.members.len));
        try self.appendKeySlice(node.type_name);
        try self.appendKey32(node.size);
        try self.appendKey32(node.alignment);
        try self.appendKey32(node.stride orelse 0);
        try self.appendKey32(node.count orelse 0);
        try self.appendKey(node.columns orelse 0);
        try self.appendKey(node.rows orelse 0);
        try self.appendKey16(@intCast(node.attributes.alignment orelse 0));
        try self.appendKey32(node.attributes.size orelse 0);
        try self.appendKey16(element);
        for (self.members.items[first_member..][0..node.members.len]) |member| {
            try self.appendKeySlice(self.names.names.items[member.name_id]);
            try self.appendKey32(member.offset);
            try self.appendKey16(member.type_node);
        }

        if (self.keys.get(self.scratch.items)) |existing| {
            self.members.items.len = first_member;
            return existing;
        }
        if (self.types.items.len >= MAX_TYPES) return error.LayoutTooLarge;
        const index: u16 = @intCast(self.types.items.len);
        try self.types.append(self.gpa, .{
            .raw_kind = @intFromEnum(node.kind),
            .kind = node.kind,
            .scalar_kind = node.scalar_kind,
            .runtime_sized = node.runtime_sized,
            .width = node.width orelse 0,
            .member_count = @intCast(node.members.len),
            .type_name_id = type_name_id,
            .size = node.size,
            .alignment = node.alignment,
            .stride = node.stride,
            .count = node.count,
            .columns = node.columns orelse 0,
            .rows = node.rows orelse 0,
            .attributes = node.attributes,
            .element = element,
            .first_member = if (node.members.len > 0) @intCast(first_member) else NONE,
        });
        const owned_key = try self.gpa.dupe(u8, self.scratch.items);
        errdefer self.gpa.free(owned_key);
        try self.keys.put(self.gpa, owned_key, index);
        return index;
    }

    fn appendKey(self: *Writer, value: u8) SerializeError!void {
        try self.scratch.append(self.gpa, value);
    }
    fn appendKey16(self: *Writer, value: u16) SerializeError!void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, value, .little);
        try self.scratch.appendSlice(self.gpa, &buf);
    }
    fn appendKey32(self: *Writer, value: u32) SerializeError!void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.scratch.appendSlice(self.gpa, &buf);
    }
    fn appendKeySlice(self: *Writer, value: []const u8) SerializeError!void {
        try self.appendKey16(@intCast(value.len));
        try self.scratch.appendSlice(self.gpa, value);
    }

    fn emitLeaves(self: *Writer, node: *const NodeInput, absolute: u64, binding_index: u16) SerializeError!void {
        if (node.kind == .@"struct") {
            for (node.members) |member| {
                const next = std.math.add(u64, absolute, member.offset) catch return error.LayoutMemberOutOfRange;
                try self.emitLeaves(member.node, next, binding_index);
            }
            return;
        }
        if (absolute > std.math.maxInt(u32)) return error.LayoutMemberOutOfRange;
        if (self.leaves.items.len >= MAX_LEAVES) return error.LayoutTooLarge;
        // The root build already interned this node; the lookup is a dedup hit.
        const type_node = try self.internType(node, 0);
        try self.leaves.append(self.gpa, .{
            .binding_index = binding_index,
            .type_node = type_node,
            .offset = @intCast(absolute),
        });
    }
};

fn bindingLessThan(_: void, a: BindingInput, b: BindingInput) bool {
    const module_order = std.mem.order(u8, a.module, b.module);
    if (module_order != .eq) return module_order == .lt;
    const variable_order = std.mem.order(u8, a.variable, b.variable);
    if (variable_order != .eq) return variable_order == .lt;
    if (a.group != b.group) return a.group < b.group;
    if (a.binding != b.binding) return a.binding < b.binding;
    return @intFromEnum(a.address_space) < @intFromEnum(b.address_space);
}

fn effectiveSize(node: *const NodeInput) u32 {
    return node.attributes.size orelse node.size;
}

fn effectiveAlignment(node: *const NodeInput) u32 {
    return node.attributes.alignment orelse node.alignment;
}

/// Validate the compile-side tree before interning, so a malformed input gets
/// the same typed errors the wire reader would return for the same shape.
fn validateInput(gpa: Allocator, bindings: []const BindingInput) SerializeError!void {
    if (bindings.len > MAX_BINDINGS) return error.LayoutTooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var seen = std.StringHashMapUnmanaged(void){};
    defer seen.deinit(a);
    var paths = std.StringHashMapUnmanaged(void){};
    defer paths.deinit(a);

    for (bindings) |binding| {
        if (binding.module.len == 0 or binding.variable.len == 0) return error.LayoutNameEmpty;
        const key = try std.fmt.allocPrint(a, "{s}\x00{s}\x00{d}\x00{d}\x00{d}", .{
            binding.module,
            binding.variable,
            binding.group,
            binding.binding,
            @intFromEnum(binding.address_space),
        });
        if (seen.contains(key)) return error.LayoutBindingDuplicate;
        try seen.put(a, key, {});

        var leaves: u32 = 0;
        try validateNode(binding.root, 0, a, &paths, "", &leaves);
        if (leaves > MAX_LEAVES) return error.LayoutTooLarge;
        paths.clearRetainingCapacity();
    }
}

fn validateNode(
    node: *const NodeInput,
    depth: u16,
    arena: Allocator,
    paths: *std.StringHashMapUnmanaged(void),
    prefix: []const u8,
    leaves: *u32,
) SerializeError!void {
    if (depth > MAX_DEPTH) return error.LayoutTooDeep;
    if (node.type_name.len > std.math.maxInt(u16)) return error.LayoutTooLarge;
    if (node.attributes.alignment) |value| {
        if (!isPowerOfTwo(value)) return error.InvalidLayoutShape;
    }
    if (node.attributes.size) |value| {
        if (value < node.size) return error.InvalidLayoutShape;
    }
    switch (node.kind) {
        .scalar => {
            if (node.scalar_kind == .none or node.size == 0 or
                !isPowerOfTwo(node.alignment) or node.members.len != 0 or
                node.element != null) return error.InvalidLayoutShape;
        },
        .vector => {
            const width = node.width orelse return error.InvalidLayoutShape;
            if (node.scalar_kind == .none or width < 2 or width > 4 or
                node.size == 0 or !isPowerOfTwo(node.alignment) or
                node.members.len != 0 or node.element != null) return error.InvalidLayoutShape;
        },
        .matrix => {
            const columns = node.columns orelse return error.InvalidLayoutShape;
            const rows = node.rows orelse return error.InvalidLayoutShape;
            if (node.scalar_kind == .none or columns < 2 or columns > 4 or
                rows < 2 or rows > 4 or node.stride == null or
                node.members.len != 0 or node.element != null) return error.InvalidLayoutShape;
        },
        .@"struct" => {
            if (node.members.len == 0 or node.members.len > std.math.maxInt(u16) or
                node.element != null or !isPowerOfTwo(node.alignment)) return error.InvalidLayoutShape;
            var previous_end: u64 = 0;
            var names = std.StringHashMapUnmanaged(void){};
            defer names.deinit(arena);
            for (node.members) |member| {
                if (member.name.len == 0) return error.LayoutNameEmpty;
                if (names.contains(member.name)) return error.LayoutMemberPathDuplicate;
                try names.put(arena, member.name, {});
                const child_size = effectiveSize(member.node);
                const child_align = effectiveAlignment(member.node);
                if (!isPowerOfTwo(child_align)) return error.InvalidLayoutShape;
                if (member.offset % child_align != 0) return error.LayoutMemberMisaligned;
                const end = std.math.add(u64, member.offset, child_size) catch
                    return error.LayoutMemberOutOfRange;
                if (end > node.size) return error.LayoutMemberOutOfRange;
                if (member.offset < previous_end) return error.InvalidLayoutShape;
                previous_end = end;
            }
        },
        .array => {
            if (node.element == null or node.members.len != 0 or node.stride == null or
                !isPowerOfTwo(node.alignment)) return error.InvalidLayoutShape;
            if (node.runtime_sized) {
                if (node.count != null) return error.InvalidLayoutShape;
            } else {
                const count = node.count orelse return error.InvalidLayoutShape;
                if (count == 0) return error.InvalidLayoutShape;
                const total = std.math.mul(u64, count, node.stride.?) catch
                    return error.LayoutTooLarge;
                if (total > node.size) return error.InvalidLayoutShape;
            }
        },
        .atomic => {
            if (node.members.len != 0 or node.element != null or node.size == 0 or
                !isPowerOfTwo(node.alignment)) return error.InvalidLayoutShape;
        },
        .unsupported => {},
    }

    if (node.kind == .@"struct") {
        for (node.members) |member| {
            const child_prefix = if (prefix.len == 0)
                try std.fmt.allocPrint(arena, "{s}", .{member.name})
            else
                try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, member.name });
            try validateNode(member.node, depth + 1, arena, paths, child_prefix, leaves);
        }
        return;
    }

    leaves.* += 1;
    if (leaves.* > MAX_LEAVES) return error.LayoutTooLarge;
    const key = if (prefix.len == 0) try arena.dupe(u8, "") else try arena.dupe(u8, prefix);
    if (paths.contains(key)) return error.LayoutMemberPathDuplicate;
    try paths.put(arena, key, {});
}

/// Parse one block slice (header + tables + names; trailing bytes after the
/// declared length are allowed and ignored) into owned views.
pub fn parse(gpa: Allocator, bytes: []const u8) (Error || error{OutOfMemory})!Block {
    const header = try parseHeader(bytes);
    const length: usize = header.length;
    const type_count: usize = header.type_count;
    const leaf_count: usize = header.leaf_count;
    const binding_count: usize = header.binding_count;

    const types_start: usize = HEADER_SIZE;
    const types_end: usize = types_start + type_count * TYPE_SIZE;
    if (types_end > length) return error.TruncatedLayoutBlock;

    var total_members: usize = 0;
    for (0..type_count) |i| {
        total_members += readU16(bytes, types_start + i * TYPE_SIZE + 4);
    }
    if (total_members > MAX_MEMBERS) return error.LayoutCountExceedsSection;
    const members_start = types_end;
    const members_end = members_start + total_members * MEMBER_SIZE;
    if (members_end > length) return error.TruncatedLayoutBlock;
    const leaves_start = members_end;
    const leaves_end = leaves_start + leaf_count * LEAF_SIZE;
    if (leaves_end > length) return error.TruncatedLayoutBlock;
    const bindings_start = leaves_end;
    const bindings_end = bindings_start + binding_count * BINDING_SIZE;
    if (bindings_end > length) return error.TruncatedLayoutBlock;

    const names = try parseNames(gpa, bytes, bindings_end, length);
    errdefer gpa.free(names);

    const types = try gpa.alloc(TypeView, type_count);
    errdefer gpa.free(types);
    const members = try gpa.alloc(MemberView, total_members);
    errdefer gpa.free(members);
    const leaves = try gpa.alloc(LeafView, leaf_count);
    errdefer gpa.free(leaves);
    const bindings = try gpa.alloc(BindingView, binding_count);
    errdefer gpa.free(bindings);

    for (types, 0..) |*out, i| {
        const at = types_start + i * TYPE_SIZE;
        const raw_kind = bytes[at + 0];
        // An unknown newer kind is retained and interpreted as unsupported; it
        // is never f32. Its generic row fields are still length-bounded below,
        // but no member/element link is trusted: the per-path walk skips it as
        // an opaque subtree bounded by the parent's declared structure.
        const kind = std.enums.fromInt(Kind, raw_kind) orelse .unsupported;
        const scalar_kind = std.enums.fromInt(ScalarKind, bytes[at + 1]) orelse
            return error.InvalidLayoutScalarKind;
        if ((bytes[at + 2] & ~@as(u8, 1)) != 0) return error.InvalidLayoutShape;
        const type_name_id = readU16(bytes, at + 6);
        const type_name = if (type_name_id == NONE) "" else try nameAt(names, type_name_id);
        const member_count = readU16(bytes, at + 4);
        const first_member = readU16(bytes, at + 34);
        if (member_count == 0) {
            if (first_member != NONE) return error.LayoutMemberCountMismatch;
        } else {
            if (first_member == NONE) return error.LayoutMemberCountMismatch;
            const first: usize = first_member;
            if (first + member_count > total_members) return error.LayoutMemberCountMismatch;
        }
        const element_raw = readU16(bytes, at + 32);
        if (element_raw != NONE and element_raw >= type_count) return error.LayoutNodeOutOfRange;
        const stride = blk: {
            const value = readU32(bytes, at + 16);
            if (value == 0) break :blk null;
            break :blk value;
        };
        const count = blk: {
            const value = readU32(bytes, at + 20);
            if (value == 0) break :blk null;
            break :blk value;
        };
        const attr_align = readU16(bytes, at + 26);
        const attr_size = readU32(bytes, at + 28);
        out.* = .{
            .raw_kind = raw_kind,
            .kind = kind,
            .scalar_kind = scalar_kind,
            .runtime_sized = (bytes[at + 2] & 1) != 0,
            .width = bytes[at + 3],
            .member_count = member_count,
            .type_name_id = type_name_id,
            .type_name = type_name,
            .size = readU32(bytes, at + 8),
            .alignment = readU32(bytes, at + 12),
            .stride = stride,
            .count = count,
            .columns = if (bytes[at + 24] == 0) null else bytes[at + 24],
            .rows = if (bytes[at + 25] == 0) null else bytes[at + 25],
            .attributes = .{
                .alignment = if (attr_align == 0) null else attr_align,
                .size = if (attr_size == 0) null else attr_size,
            },
            .element = if (element_raw == NONE) null else element_raw,
            .first_member = first_member,
        };
    }

    for (members, 0..) |*out, i| {
        const at = members_start + i * MEMBER_SIZE;
        const name_id = readU16(bytes, at);
        const name = try nameAt(names, name_id);
        const type_node = readU16(bytes, at + 2);
        if (type_node >= type_count) return error.LayoutNodeOutOfRange;
        out.* = .{
            .name_id = name_id,
            .name = name,
            .type_node = type_node,
            .offset = readU32(bytes, at + 4),
        };
    }

    for (leaves, 0..) |*out, i| {
        const at = leaves_start + i * LEAF_SIZE;
        const binding_index = readU16(bytes, at);
        const type_node = readU16(bytes, at + 2);
        if (binding_index >= binding_count or type_node >= type_count) {
            return error.LayoutNodeOutOfRange;
        }
        out.* = .{
            .binding_index = binding_index,
            .type_node = type_node,
            .offset = readU32(bytes, at + 4),
        };
    }

    for (bindings, 0..) |*out, i| {
        const at = bindings_start + i * BINDING_SIZE;
        // Reserved bytes are part of the round-trip identity: reject them
        // rather than accepting and silently zeroing them.
        if (bytes[at + 7] != 0 or readU16(bytes, at + 10) != 0) {
            return error.InvalidLayoutReserved;
        }
        const module_id = readU16(bytes, at);
        const variable_id = readU16(bytes, at + 2);
        const address_space = std.enums.fromInt(AddressSpace, bytes[at + 6]) orelse
            return error.InvalidLayoutAddressSpace;
        const root = readU16(bytes, at + 8);
        if (root >= type_count) return error.LayoutNodeOutOfRange;
        out.* = .{
            .module_id = module_id,
            .module = try nameAt(names, module_id),
            .variable_id = variable_id,
            .variable = try nameAt(names, variable_id),
            .group = bytes[at + 4],
            .binding = bytes[at + 5],
            .address_space = address_space,
            .root = root,
        };
    }

    const block = Block{
        .types = types,
        .members = members,
        .leaves = leaves,
        .bindings = bindings,
        .names = names,
        .length = header.length,
    };
    try validateBlock(gpa, &block);
    return block;
}

/// Re-serialize a parsed block from its own rows, preserving type-node order,
/// member rows, leaf rows, binding order and the name table. This is the
/// parse→serialize half of the byte-identical round-trip proof; it does not
/// re-dedup, because the parser already validated the wire facts.
pub fn serializeParsed(gpa: Allocator, block: *const Block) (Error || error{OutOfMemory})![]u8 {
    var names_bytes: u64 = 2;
    for (block.names) |name| names_bytes += 2 + name.len;
    const total64: u64 = HEADER_SIZE +
        @as(u64, block.types.len) * TYPE_SIZE +
        @as(u64, block.members.len) * MEMBER_SIZE +
        @as(u64, block.leaves.len) * LEAF_SIZE +
        @as(u64, block.bindings.len) * BINDING_SIZE +
        names_bytes;
    if (total64 > std.math.maxInt(u32)) return error.LayoutTooLarge;
    if (total64 != block.length) return error.InvalidLayoutLength;
    const total: u32 = @intCast(total64);
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);

    @memcpy(out[0..4], MAGIC);
    out[4] = VERSION;
    out[5] = 0;
    writeU16(out, 6, @intCast(block.types.len));
    writeU16(out, 8, @intCast(block.leaves.len));
    writeU16(out, 10, @intCast(block.bindings.len));
    writeU32(out, 12, total);

    var offset: usize = HEADER_SIZE;
    for (block.types) |type_view| {
        writeTypeRow(out, offset, .{
            .raw_kind = type_view.raw_kind,
            .kind = type_view.kind,
            .scalar_kind = type_view.scalar_kind,
            .runtime_sized = type_view.runtime_sized,
            .width = type_view.width,
            .member_count = type_view.member_count,
            .type_name_id = type_view.type_name_id,
            .size = type_view.size,
            .alignment = type_view.alignment,
            .stride = type_view.stride,
            .count = type_view.count,
            .columns = type_view.columns orelse 0,
            .rows = type_view.rows orelse 0,
            .attributes = type_view.attributes,
            .element = type_view.element orelse NONE,
            .first_member = type_view.first_member,
        });
        offset += TYPE_SIZE;
    }
    for (block.members) |member| {
        writeU16(out, offset, member.name_id);
        writeU16(out, offset + 2, member.type_node);
        writeU32(out, offset + 4, member.offset);
        offset += MEMBER_SIZE;
    }
    for (block.leaves) |leaf| {
        writeU16(out, offset, leaf.binding_index);
        writeU16(out, offset + 2, leaf.type_node);
        writeU32(out, offset + 4, leaf.offset);
        offset += LEAF_SIZE;
    }
    for (block.bindings) |binding| {
        writeU16(out, offset, binding.module_id);
        writeU16(out, offset + 2, binding.variable_id);
        out[offset + 4] = binding.group;
        out[offset + 5] = binding.binding;
        out[offset + 6] = @intFromEnum(binding.address_space);
        out[offset + 7] = 0;
        writeU16(out, offset + 8, binding.root);
        writeU16(out, offset + 10, 0);
        offset += BINDING_SIZE;
    }
    writeU16(out, offset, @intCast(block.names.len));
    offset += 2;
    for (block.names) |name| {
        writeU16(out, offset, @intCast(name.len));
        offset += 2;
        @memcpy(out[offset..][0..name.len], name);
        offset += name.len;
    }
    assert(offset == total);
    return out;
}

fn parseNames(gpa: Allocator, bytes: []const u8, start: usize, length: usize) ![]const []const u8 {
    if (start + 2 > length) return error.TruncatedLayoutBlock;
    const count = readU16(bytes, start);
    const items = try gpa.alloc([]const u8, count);
    errdefer gpa.free(items);
    var seen = std.StringHashMapUnmanaged(void){};
    defer seen.deinit(gpa);
    var offset = start + 2;
    for (items) |*item| {
        if (offset + 2 > length) return error.TruncatedLayoutBlock;
        const len = readU16(bytes, offset);
        offset += 2;
        if (offset + len > length) return error.TruncatedLayoutBlock;
        if (len == 0) return error.LayoutNameEmpty;
        const name = bytes[offset..][0..len];
        // Reject malformed UTF-8 instead of replacing it and re-encoding a
        // different string: parse→serialize is byte-identical only if the
        // reader accepts exactly what the writer can spell.
        if (!std.unicode.utf8ValidateSlice(name)) return error.LayoutNameMalformed;
        if (seen.contains(name)) return error.LayoutNameDuplicate;
        try seen.put(gpa, name, {});
        item.* = name;
        offset += len;
    }
    if (offset != length) return error.InvalidLayoutLength;
    return items;
}

fn nameAt(names: []const []const u8, id: u16) Error![]const u8 {
    if (id >= names.len) return error.LayoutNameOutOfRange;
    const name = names[id];
    if (name.len == 0) return error.LayoutNameEmpty;
    return name;
}

pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len < HEADER_SIZE) return error.InvalidLayoutHeader;
    if (!std.mem.eql(u8, bytes[0..4], MAGIC)) return error.InvalidLayoutMagic;
    const version = bytes[4];
    if (version != VERSION) return error.UnsupportedLayoutVersion;
    // The header's flags byte is reserved and must be zero; accepting it and
    // writing zero back would break parse→serialize byte identity.
    if (bytes[5] != 0) return error.InvalidLayoutHeader;
    const type_count = readU16(bytes, 6);
    const leaf_count = readU16(bytes, 8);
    const binding_count = readU16(bytes, 10);
    const length = readU32(bytes, 12);
    if (length < HEADER_SIZE) return error.InvalidLayoutLength;
    if (length > bytes.len) return error.InvalidLayoutLength;
    if (type_count > MAX_TYPES or leaf_count > MAX_LEAVES or binding_count > MAX_BINDINGS) {
        return error.LayoutCountExceedsSection;
    }
    const types_end = HEADER_SIZE + @as(u64, type_count) * TYPE_SIZE;
    if (types_end > length) return error.TruncatedLayoutBlock;
    return .{
        .version = version,
        .type_count = type_count,
        .leaf_count = leaf_count,
        .binding_count = binding_count,
        .length = length,
    };
}

fn validateBlock(gpa: Allocator, block: *const Block) (Error || error{OutOfMemory})!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    for (block.types) |*type_view| {
        try validateType(block, type_view, a);
    }
    try validateTypeGraph(block, a);

    var binding_keys = std.StringHashMapUnmanaged(void){};
    defer binding_keys.deinit(a);
    const on_stack = try a.alloc(bool, block.types.len);
    @memset(on_stack, false);
    var expanded: u32 = 0;

    for (block.bindings, 0..) |binding, binding_index| {
        const key = try std.fmt.allocPrint(a, "{d}\x00{d}\x00{d}\x00{d}\x00{d}", .{
            binding.module_id,
            binding.variable_id,
            binding.group,
            binding.binding,
            @intFromEnum(binding.address_space),
        });
        if (binding_keys.contains(key)) return error.LayoutBindingDuplicate;
        try binding_keys.put(a, key, {});

        var paths = std.StringHashMapUnmanaged(void){};
        var leaf_keys = std.AutoHashMapUnmanaged(u64, void){};
        defer leaf_keys.deinit(a);
        for (block.leaves) |leaf| {
            if (leaf.binding_index != binding_index) continue;
            const key64 = leafKey(leaf);
            if (leaf_keys.contains(key64)) return error.LayoutMemberPathDuplicate;
            try leaf_keys.put(a, key64, {});
        }
        try validateBindingTree(block, binding.root, 0, &paths, "", 0, std.math.maxInt(u64), &leaf_keys, &expanded, a, on_stack);
        if (leaf_keys.count() != 0) return error.LayoutMemberCountMismatch;
        @memset(on_stack, false);
    }
}

fn leafKey(leaf: LeafView) u64 {
    return (@as(u64, leaf.type_node) << 32) | leaf.offset;
}

/// Reject cycles and over-deep chains anywhere in the shared type graph, not
/// only on paths a binding happens to address. Array elements are followed
/// here even though they are not separately addressable leaves.
fn validateTypeGraph(block: *const Block, arena: Allocator) (Error || error{OutOfMemory})!void {
    const on_stack = try arena.alloc(bool, block.types.len);
    const done = try arena.alloc(bool, block.types.len);
    @memset(on_stack, false);
    @memset(done, false);
    var expanded: u32 = 0;
    for (0..block.types.len) |i| {
        try visitTypeGraph(block, @intCast(i), 0, on_stack, done, &expanded);
    }
}

fn visitTypeGraph(
    block: *const Block,
    type_node: u16,
    depth: u16,
    on_stack: []bool,
    done: []bool,
    expanded: *u32,
) (Error || error{OutOfMemory})!void {
    if (depth > MAX_DEPTH) return error.LayoutTooDeep;
    expanded.* += 1;
    if (expanded.* > MAX_EXPANDED) return error.LayoutTooLarge;
    if (on_stack[type_node]) return error.LayoutCycle;
    if (done[type_node]) return;
    on_stack[type_node] = true;
    defer on_stack[type_node] = false;
    const type_view = &block.types[type_node];
    // Only the kinds whose shape DEFINES these links are followed. An unknown
    // kind is a leaf: its member/element fields are not trusted as structure.
    if (type_view.kind == .@"struct") {
        for (type_view.memberSlice(block.members)) |member| {
            try visitTypeGraph(block, member.type_node, depth + 1, on_stack, done, expanded);
        }
    } else if (type_view.kind == .array) {
        if (type_view.element) |element| {
            try visitTypeGraph(block, element, depth + 1, on_stack, done, expanded);
        }
    }
    done[type_node] = true;
}

fn validateType(block: *const Block, type_view: *const TypeView, arena: Allocator) (Error || error{OutOfMemory})!void {
    if (type_view.type_name_id != NONE and type_view.type_name.len == 0) return error.LayoutNameEmpty;
    if (type_view.attributes.alignment) |value| {
        if (!isPowerOfTwo(value)) return error.InvalidLayoutShape;
    }
    if (type_view.attributes.size) |value| {
        if (value < type_view.size) return error.InvalidLayoutShape;
    }
    switch (type_view.kind) {
        .scalar => {
            if (type_view.scalar_kind == .none or type_view.size == 0 or
                !isPowerOfTwo(type_view.alignment) or type_view.member_count != 0 or
                type_view.element != null or type_view.width != 0 or
                type_view.columns != null or type_view.rows != null or
                type_view.stride != null or type_view.count != null or type_view.runtime_sized)
            {
                return error.InvalidLayoutShape;
            }
        },
        .vector => {
            if (type_view.scalar_kind == .none or type_view.width < 2 or type_view.width > 4 or
                type_view.size == 0 or !isPowerOfTwo(type_view.alignment) or
                type_view.member_count != 0 or type_view.element != null or
                type_view.columns != null or type_view.rows != null or
                type_view.stride != null or type_view.count != null or type_view.runtime_sized)
            {
                return error.InvalidLayoutShape;
            }
        },
        .matrix => {
            const columns = type_view.columns orelse return error.InvalidLayoutShape;
            const rows = type_view.rows orelse return error.InvalidLayoutShape;
            if (type_view.scalar_kind == .none or columns < 2 or columns > 4 or
                rows < 2 or rows > 4 or type_view.stride == null or
                type_view.member_count != 0 or type_view.element != null or
                type_view.width != 0 or type_view.count != null or type_view.runtime_sized)
            {
                return error.InvalidLayoutShape;
            }
        },
        .@"struct" => {
            // An unsized struct (a storage struct ending in a runtime-sized
            // array) reports size 0; it is still a valid metadata shape. The
            // host sees the runtime array member and must keep using
            // writeBuffer for it, exactly as the plan says.
            if (type_view.member_count == 0 or type_view.element != null or
                !isPowerOfTwo(type_view.alignment) or
                type_view.width != 0 or type_view.columns != null or type_view.rows != null or
                type_view.stride != null or type_view.count != null or type_view.runtime_sized)
            {
                return error.InvalidLayoutShape;
            }
            var previous_end: u64 = 0;
            var names = std.StringHashMapUnmanaged(void){};
            defer names.deinit(arena);
            for (type_view.memberSlice(block.members)) |member| {
                if (names.contains(member.name)) return error.LayoutMemberPathDuplicate;
                try names.put(arena, member.name, {});
                const child = &block.types[member.type_node];
                if (member.offset < previous_end) return error.InvalidLayoutShape;
                if (child.kind == .unsupported) {
                    // An unknown kind carries no trustworthy extent facts, so
                    // it is opaque here: only its declared start is known, and
                    // the next sibling's offset (or the parent's end) bounds
                    // the skipped subtree during the per-path walk.
                    previous_end = member.offset;
                    continue;
                }
                const child_size = child.attributes.size orelse child.size;
                const child_align = child.attributes.alignment orelse child.alignment;
                if (!isPowerOfTwo(child_align)) return error.InvalidLayoutShape;
                if (member.offset % child_align != 0) return error.LayoutMemberMisaligned;
                const end = std.math.add(u64, member.offset, child_size) catch
                    return error.LayoutMemberOutOfRange;
                if (end > type_view.size) return error.LayoutMemberOutOfRange;
                previous_end = end;
            }
        },
        .array => {
            _ = type_view.element orelse return error.InvalidLayoutShape;
            if (type_view.member_count != 0 or type_view.stride == null or
                !isPowerOfTwo(type_view.alignment) or type_view.width != 0 or
                type_view.columns != null or type_view.rows != null) return error.InvalidLayoutShape;
            if (type_view.runtime_sized) {
                if (type_view.count != null) return error.InvalidLayoutShape;
            } else {
                const count = type_view.count orelse return error.InvalidLayoutShape;
                if (count == 0) return error.InvalidLayoutShape;
                const total = std.math.mul(u64, count, type_view.stride.?) catch
                    return error.LayoutTooLarge;
                if (total > type_view.size) return error.InvalidLayoutShape;
            }
        },
        .atomic => {
            if (type_view.member_count != 0 or type_view.element != null or
                type_view.size == 0 or !isPowerOfTwo(type_view.alignment) or
                type_view.width != 0 or type_view.columns != null or type_view.rows != null or
                type_view.stride != null or type_view.count != null or type_view.runtime_sized)
            {
                return error.InvalidLayoutShape;
            }
        },
        .unsupported => {},
    }
}

fn validateBindingTree(
    block: *const Block,
    type_node: u16,
    depth: u16,
    paths: *std.StringHashMapUnmanaged(void),
    prefix: []const u8,
    absolute: u64,
    end: u64,
    leaf_keys: *std.AutoHashMapUnmanaged(u64, void),
    expanded: *u32,
    arena: Allocator,
    on_stack: []bool,
) (Error || error{OutOfMemory})!void {
    if (depth > MAX_DEPTH) return error.LayoutTooDeep;
    expanded.* += 1;
    if (expanded.* > MAX_EXPANDED) return error.LayoutTooLarge;
    if (on_stack[type_node]) return error.LayoutCycle;
    on_stack[type_node] = true;
    defer on_stack[type_node] = false;

    const type_view = &block.types[type_node];
    if (type_view.kind == .unsupported) {
        // An unknown newer kind is an OPAQUE SUBTREE: the wire still carries
        // leaf rows for whatever it used to be, but the tag explains neither
        // its link fields nor its member count. Bound the subtree by the
        // parent's declared structure — never by the unknown row — and drop
        // exactly the leaves inside it, leaving known siblings for their own
        // traversal. A root has no parent extent, so its end is the binding.
        var drop: std.ArrayListUnmanaged(u64) = .empty;
        defer drop.deinit(arena);
        var it = leaf_keys.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const leaf_node: u16 = @intCast(key >> 32);
            const leaf_offset = key & 0xffff_ffff;
            const inside = if (end > absolute)
                leaf_offset >= absolute and leaf_offset < end
            else
                leaf_node == type_node and leaf_offset == absolute;
            if (inside) try drop.append(arena, key);
        }
        for (drop.items) |key| _ = leaf_keys.remove(key);
        return;
    }
    if (type_view.kind == .@"struct") {
        // A size-0 struct (an unsized storage shape) has no known end of its
        // own; its children are then bounded by whichever ancestor or sibling
        // boundary it inherited.
        const own_end = if (type_view.size > 0)
            @min(end, std.math.add(u64, absolute, type_view.size) catch
                return error.LayoutMemberOutOfRange)
        else
            end;
        const members = type_view.memberSlice(block.members);
        for (members, 0..) |member, i| {
            const next = std.math.add(u64, absolute, member.offset) catch
                return error.LayoutMemberOutOfRange;
            const sibling_end = if (i + 1 < members.len)
                std.math.add(u64, absolute, members[i + 1].offset) catch
                    return error.LayoutMemberOutOfRange
            else
                own_end;
            const child_prefix = if (prefix.len == 0)
                try std.fmt.allocPrint(arena, "{s}", .{member.name})
            else
                try std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, member.name });
            try validateBindingTree(block, member.type_node, depth + 1, paths, child_prefix, next, @min(own_end, sibling_end), leaf_keys, expanded, arena, on_stack);
        }
        return;
    }

    const key = try arena.dupe(u8, prefix);
    if (paths.contains(key)) return error.LayoutMemberPathDuplicate;
    try paths.put(arena, key, {});

    if (absolute > std.math.maxInt(u32)) return error.LayoutMemberOutOfRange;
    const leaf_key = (@as(u64, type_node) << 32) | @as(u32, @intCast(absolute));
    if (!leaf_keys.remove(leaf_key)) return error.LayoutMemberCountMismatch;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn scalar(name: []const u8, size: u32, alignment: u32) NodeInput {
    return .{
        .kind = .scalar,
        .type_name = name,
        .size = size,
        .alignment = alignment,
        .scalar_kind = switch (name[0]) {
            'f' => .f32,
            'i' => .i32,
            'u' => .u32,
            else => .f16,
        },
    };
}

/// A two-binding block whose binding `u` nests one struct: either `s` (Inner)
/// followed by the scalar `a`, or the scalar `a` followed by `s` as the last
/// member. Binding `v` stays a known sibling throughout.
fn unknownCompositeBytes(arena: Allocator, nested_last: bool) ![]u8 {
    const f32_node = try arena.create(NodeInput);
    f32_node.* = scalar("f32", 4, 4);
    const inner_members = try arena.alloc(MemberInput, 2);
    inner_members[0] = .{ .name = "x", .offset = 0, .node = f32_node };
    inner_members[1] = .{ .name = "y", .offset = 4, .node = f32_node };
    const inner = try arena.create(NodeInput);
    inner.* = .{ .kind = .@"struct", .type_name = "Inner", .size = 8, .alignment = 4, .members = inner_members };

    const u_members = try arena.alloc(MemberInput, 2);
    if (nested_last) {
        u_members[0] = .{ .name = "a", .offset = 0, .node = f32_node };
        u_members[1] = .{ .name = "s", .offset = 4, .node = inner };
    } else {
        u_members[0] = .{ .name = "s", .offset = 0, .node = inner };
        u_members[1] = .{ .name = "a", .offset = 8, .node = f32_node };
    }
    const u = try arena.create(NodeInput);
    u.* = .{ .kind = .@"struct", .type_name = "U", .size = 12, .alignment = 4, .members = u_members };

    const v_members = try arena.alloc(MemberInput, 1);
    v_members[0] = .{ .name = "z", .offset = 0, .node = f32_node };
    const v = try arena.create(NodeInput);
    v.* = .{ .kind = .@"struct", .type_name = "V", .size = 4, .alignment = 4, .members = v_members };

    const bindings = [_]BindingInput{
        .{ .module = "m", .variable = "u", .group = 0, .binding = 0, .address_space = .uniform, .root = u },
        .{ .module = "m", .variable = "v", .group = 0, .binding = 1, .address_space = .uniform, .root = v },
    };
    return serialize(arena, &bindings);
}

/// The type node named `name` in the member list of `root`.
fn memberType(block: *const Block, root: u16, name: []const u8) u16 {
    for (block.types[root].memberSlice(block.members)) |member| {
        if (std.mem.eql(u8, member.name, name)) return member.type_node;
    }
    unreachable;
}

/// Turn `type_node`'s kind into an unknown newer tag and make its extent facts
/// unusable (zero size/alignment), so a reader that trusts them would fail.
fn makeOpaque(bytes: []u8, type_node: u16) void {
    const at = HEADER_SIZE + @as(usize, type_node) * TYPE_SIZE;
    bytes[at] = 99;
    writeU32(bytes, at + 8, 0);
    writeU32(bytes, at + 12, 0);
}

fn singleFieldBytes(arena: Allocator) ![]u8 {
    const f32_node = try arena.create(NodeInput);
    f32_node.* = scalar("f32", 4, 4);
    const members = try arena.alloc(MemberInput, 1);
    members[0] = .{ .name = "x", .offset = 0, .node = f32_node };
    const root = try arena.create(NodeInput);
    root.* = .{ .kind = .@"struct", .type_name = "U", .size = 4, .alignment = 4, .members = members };
    const bindings = [_]BindingInput{.{
        .module = "m",
        .variable = "u",
        .group = 0,
        .binding = 0,
        .address_space = .uniform,
        .root = root,
    }};
    return serialize(arena, &bindings);
}

const TableStarts = struct { members: usize, leaves: usize, bindings: usize, names: usize };

fn tableStarts(bytes: []const u8) TableStarts {
    const type_count = readU16(bytes, 6);
    var total_members: usize = 0;
    for (0..type_count) |i| total_members += readU16(bytes, HEADER_SIZE + i * TYPE_SIZE + 4);
    const members = HEADER_SIZE + @as(usize, type_count) * TYPE_SIZE;
    const leaves = members + total_members * MEMBER_SIZE;
    const bindings = leaves + @as(usize, readU16(bytes, 8)) * LEAF_SIZE;
    const names = bindings + @as(usize, readU16(bytes, 10)) * BINDING_SIZE;
    return .{ .members = members, .leaves = leaves, .bindings = bindings, .names = names };
}
