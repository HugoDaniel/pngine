//! VGPU-05 Task 2b — the host-only uniform identity block in the uniform
//! table's tail.
//!
//! This is the WIRE form of `src/dsl_sjon/identity.zig`'s compile-time table:
//! one row per buffer/field destination, carrying every fact a host resolver
//! needs (buffer, module, binding variable, group/binding, path, physical
//! offset/size, slice, layout signature, type/element count, pool fact and
//! lowering provenance).
//!
//! ## Placement
//!
//! The block sits INSIDE the uniform-table section, after the last legacy tail
//! block (texture names when present, else control names, buffer names, or the
//! bindings). Header flag bit 8 (`has_uniform_identity`) says it exists. The
//! start is the cursor the legacy uniform parser already has after its known
//! blocks; no animation/limits walker and no new header offset are needed. Old
//! readers stop at the last count they know and ignore the unknown tail; the
//! shipping executor never reads the uniform table at all.
//!
//! Names live in the payload's MAIN string table, never in a section-local
//! pool. The compiler interns any missing identity name AFTER every legacy
//! name, so existing string ids (and every legacy record that references them)
//! do not renumber. `qualified_name` and `legacy_name` are derived from the
//! buffer/path names with the same grammar checks the compile-time table uses.
//!
//! An EMPTY table serializes to zero bytes with the flag clear, so a document
//! with no reflected uniforms stays byte-identical to pre-block output.
//!
//! ## Layout
//!
//! ```
//! Header (12 bytes)
//!   [0..4]  magic  "PNID"
//!   [4]     version u8 (1)
//!   [5]     flags   u8 (reserved, 0)
//!   [6..8]  row_count u16 LE
//!   [8..12] section_length u32 LE (header + rows; trailing bytes after it are
//!                                 ignored)
//!
//! Row (43 bytes, fixed width)
//!   [0..4]   buffer_id u32
//!   [4]      group u8
//!   [5]      binding u8
//!   [6]      pool_tag u8 (0 none, 1 pooled)
//!   [7]      pool_count u8
//!   [8..10]  buffer_name string id u16 }
//!   [10..12] module string id u16      } ids into the payload's main string
//!   [12..14] binding_variable u16      } table
//!   [14..16] path string id u16        }
//!   [16..20] offset u32
//!   [20..24] size u32
//!   [24..28] slice_offset u32
//!   [28..32] slice_size u32
//!   [32..40] layout_signature u64
//!   [40]     uniform_type u8 (the legacy `UniformType` encoding)
//!   [41]     elem_count u8 (fixed-array element count; 0 = not an array)
//!   [42]     lowerer u8 (0 authored, 1 pass_hook, 2 mips_hook,
//!                        3 unknown_hook, 4 import)
//! ```
//!
//! All integers little-endian. A string id outside the main table, an empty
//! name, a qualified-name grammar violation, an unknown pool tag or lowerer
//! kind, and a row count that does not fit section_length are TYPED errors
//! rather than asserts.
//!
//! Rows are written sorted by a TOTAL order (derived qualified name, offset,
//! size, buffer id, slice, group/binding, layout signature, pool, lowerer,
//! then module, binding variable and path) so a recompile cannot reorder them.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const string_table = @import("string_table.zig");
const StringTable = string_table.StringTable;
const StringId = string_table.StringId;

/// Magic bytes identifying the identity block.
pub const MAGIC: *const [4]u8 = "PNID";

/// Byte span of a located identity block.
pub const Span = struct {
    offset: u32,
    length: u32,
};

/// Current identity-block version.
pub const VERSION: u8 = 1;

/// Header size in bytes.
pub const HEADER_SIZE: u32 = 12;

/// One wire row's fixed size in bytes.
pub const ROW_SIZE: u32 = 43;

/// Sanity cap: the uniform table itself is bounded by MAX_BINDINGS (256) ×
/// MAX_FIELDS (64) = 16,384 records. The block may not declare more.
pub const MAX_ROWS: u16 = 16_384;

/// Whether a destination is pooled, as a FACT (the member count). Which member
/// a write selects is the call's argument, never this table's decision.
pub const PoolRef = union(enum) {
    none,
    pooled: u8,
};

/// Which lowering stage produced the module the binding was reflected from.
pub const Lowerer = enum(u8) {
    authored = 0,
    pass_hook = 1,
    mips_hook = 2,
    unknown_hook = 3,
    import = 4,
};

/// One row as the writer takes it: four main-string ids plus the scalar facts.
pub const RowInput = struct {
    buffer_id: u32,
    group: u8,
    binding: u8,
    pool: PoolRef,
    buffer_name_id: u16,
    module_id: u16,
    binding_variable_id: u16,
    path_id: u16,
    offset: u32,
    size: u32,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
    layout_signature: u64,
    uniform_type: u8 = 0,
    elem_count: u8 = 0,
    lowerer: Lowerer,
};

/// A row as the reader returns it. Name slices borrow the main string table;
/// the caller frees only the returned array. `qualified_name`/`legacy_name`
/// are derived, never stored.
pub const RowView = struct {
    buffer_id: u32,
    buffer_name: []const u8,
    module: []const u8,
    binding_variable: []const u8,
    group: u8,
    binding: u8,
    path: []const u8,
    offset: u32,
    size: u32,
    slice_offset: u32,
    slice_size: u32,
    layout_signature: u64,
    uniform_type: u8,
    elem_count: u8,
    pool: PoolRef,
    lowerer: Lowerer,

    /// `<buffer>:<path>`, allocated by the caller's allocator.
    pub fn qualifiedName(self: RowView, gpa: Allocator) ![]u8 {
        return std.fmt.allocPrint(gpa, "{s}:{s}", .{ self.buffer_name, self.path });
    }

    /// The legacy bare alias is the path itself.
    pub fn legacyName(self: RowView) []const u8 {
        return self.path;
    }
};

pub const Error = error{
    InvalidIdentityMagic,
    UnsupportedIdentityVersion,
    InvalidIdentityHeader,
    InvalidIdentityLength,
    IdentityRowCountExceedsSection,
    TruncatedIdentityRow,
    IdentityStringOutOfRange,
    IdentityNameEmpty,
    IdentityNameMalformed,
    InvalidIdentityPool,
    InvalidIdentityLowerer,
};

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn readU64(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

fn writeU16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn writeU32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

fn writeU64(bytes: []u8, at: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[at..][0..8], value, .little);
}

fn poolTag(pool: PoolRef) u8 {
    return switch (pool) {
        .none => 0,
        .pooled => 1,
    };
}

fn poolCount(pool: PoolRef) u8 {
    return switch (pool) {
        .none => 0,
        .pooled => |n| n,
    };
}

/// The header fields the reader checks.
pub const Header = struct {
    version: u8,
    row_count: u16,
    length: u32,
};

/// Read and structurally validate the block's own header slice. `bytes` is
/// exactly the span `format.parse` located (header + rows; trailing bytes are
/// allowed and ignored).
pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len < HEADER_SIZE) return error.InvalidIdentityHeader;
    if (!std.mem.eql(u8, bytes[0..4], MAGIC)) return error.InvalidIdentityMagic;
    const version = bytes[4];
    if (version != VERSION) return error.UnsupportedIdentityVersion;
    const row_count = readU16(bytes, 6);
    const length = readU32(bytes, 8);
    if (length < HEADER_SIZE) return error.InvalidIdentityLength;
    if (@as(u64, length) > bytes.len) return error.TruncatedIdentityRow;
    if (row_count > MAX_ROWS) return error.IdentityRowCountExceedsSection;
    const rows_bytes = @as(u64, row_count) * @as(u64, ROW_SIZE);
    const rows_end = @as(u64, HEADER_SIZE) + rows_bytes;
    if (rows_end > length) return error.IdentityRowCountExceedsSection;
    return .{ .version = version, .row_count = row_count, .length = length };
}

/// Resolve one main-string id, refusing an out-of-range or empty name.
fn nameOf(strings: *const StringTable, id: u16) Error![]const u8 {
    if (id >= strings.count()) return error.IdentityStringOutOfRange;
    const name = strings.get(StringId.fromInt(id));
    if (name.len == 0) return error.IdentityNameEmpty;
    return name;
}

/// The compile-time table's qualified-name grammar, restated here so the wire
/// reader derives the same names instead of trusting stored offsets.
pub fn validateQualifiedParts(buffer_name: []const u8, path: []const u8) Error!void {
    if (buffer_name.len == 0 or path.len == 0) return error.IdentityNameEmpty;
    if (std.mem.indexOfScalar(u8, buffer_name, ':') != null) return error.IdentityNameMalformed;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return error.IdentityNameMalformed;
    if (path[0] == '.' or path[path.len - 1] == '.' or std.mem.indexOf(u8, path, "..") != null) {
        return error.IdentityNameMalformed;
    }
}

const Resolved = struct {
    qualified: []const u8,
    module: []const u8,
    binding_variable: []const u8,
    path: []const u8,
};

const SortCtx = struct {
    rows: []const RowInput,
    names: []const Resolved,

    fn order(a: []const u8, b: []const u8) std.math.Order {
        return std.mem.order(u8, a, b);
    }

    fn fieldOrder(comptime T: type, a: T, b: T) std.math.Order {
        if (a < b) return .lt;
        if (a > b) return .gt;
        return .eq;
    }

    fn lt(ctx: SortCtx, a: usize, b: usize) bool {
        const ra = ctx.rows[a];
        const rb = ctx.rows[b];
        const na = ctx.names[a];
        const nb = ctx.names[b];
        const comparisons = [_]std.math.Order{
            order(na.qualified, nb.qualified),
            fieldOrder(u32, ra.offset, rb.offset),
            fieldOrder(u32, ra.size, rb.size),
            fieldOrder(u32, ra.buffer_id, rb.buffer_id),
            fieldOrder(u32, ra.slice_offset, rb.slice_offset),
            fieldOrder(u32, ra.slice_size, rb.slice_size),
            fieldOrder(u8, ra.group, rb.group),
            fieldOrder(u8, ra.binding, rb.binding),
            fieldOrder(u64, ra.layout_signature, rb.layout_signature),
            fieldOrder(u8, poolTag(ra.pool), poolTag(rb.pool)),
            fieldOrder(u8, poolCount(ra.pool), poolCount(rb.pool)),
            fieldOrder(u8, @intFromEnum(ra.lowerer), @intFromEnum(rb.lowerer)),
            order(na.module, nb.module),
            order(na.binding_variable, nb.binding_variable),
            order(na.path, nb.path),
        };
        for (comparisons) |c| switch (c) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
        return false;
    }
};

/// Serialize rows into a block. An empty slice → zero bytes (the block is
/// absent and the header flag stays clear). Rows are sorted by a total order;
/// the caller's slice is not mutated. Caller owns the returned bytes.
pub fn serialize(gpa: Allocator, rows: []const RowInput, strings: *const StringTable) ![]u8 {
    if (rows.len == 0) return gpa.alloc(u8, 0);
    if (rows.len > MAX_ROWS) return error.IdentityRowCountExceedsSection;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const arena_gpa = arena.allocator();
    const names = try arena_gpa.alloc(Resolved, rows.len);
    for (rows, 0..) |row, i| {
        const buffer_name = try nameOf(strings, row.buffer_name_id);
        const path = try nameOf(strings, row.path_id);
        try validateQualifiedParts(buffer_name, path);
        names[i] = .{
            .qualified = try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ buffer_name, path }),
            .module = try nameOf(strings, row.module_id),
            .binding_variable = try nameOf(strings, row.binding_variable_id),
            .path = path,
        };
    }

    const index = try gpa.alloc(usize, rows.len);
    defer gpa.free(index);
    for (index, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, index, SortCtx{ .rows = rows, .names = names }, SortCtx.lt);

    const count: u16 = @intCast(rows.len);
    const rows_bytes: u32 = @as(u32, count) * ROW_SIZE;
    const total: u32 = HEADER_SIZE + rows_bytes;
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);

    @memcpy(out[0..4], MAGIC);
    out[4] = VERSION;
    out[5] = 0;
    writeU16(out, 6, count);
    writeU32(out, 8, total);

    for (index, 0..) |row_index, i| {
        const row = rows[row_index];
        const at: usize = HEADER_SIZE + i * ROW_SIZE;
        writeU32(out, at + 0, row.buffer_id);
        out[at + 4] = row.group;
        out[at + 5] = row.binding;
        out[at + 6] = poolTag(row.pool);
        out[at + 7] = poolCount(row.pool);
        writeU16(out, at + 8, row.buffer_name_id);
        writeU16(out, at + 10, row.module_id);
        writeU16(out, at + 12, row.binding_variable_id);
        writeU16(out, at + 14, row.path_id);
        writeU32(out, at + 16, row.offset);
        writeU32(out, at + 20, row.size);
        writeU32(out, at + 24, row.slice_offset);
        writeU32(out, at + 28, row.slice_size);
        writeU64(out, at + 32, row.layout_signature);
        out[at + 40] = row.uniform_type;
        out[at + 41] = row.elem_count;
        out[at + 42] = @intFromEnum(row.lowerer);
    }

    assert(out.len == total);
    return out;
}

/// Parse one block slice (header + rows, trailing bytes allowed) into owned row
/// views. Name slices borrow `strings`; the caller frees only the array.
pub fn parse(gpa: Allocator, bytes: []const u8, strings: *const StringTable) ![]RowView {
    const header = try parseHeader(bytes);
    const rows = try gpa.alloc(RowView, header.row_count);
    errdefer gpa.free(rows);

    for (rows, 0..) |*out, i| {
        const at: usize = @as(usize, HEADER_SIZE) + i * ROW_SIZE;
        const pool_disc = bytes[at + 6];
        const pool_ref: PoolRef = switch (pool_disc) {
            0 => .none,
            1 => .{ .pooled = bytes[at + 7] },
            else => return error.InvalidIdentityPool,
        };
        const lowerer = std.enums.fromInt(Lowerer, bytes[at + 42]) orelse
            return error.InvalidIdentityLowerer;
        const buffer_name = try nameOf(strings, readU16(bytes, at + 8));
        const path = try nameOf(strings, readU16(bytes, at + 14));
        try validateQualifiedParts(buffer_name, path);
        out.* = .{
            .buffer_id = readU32(bytes, at + 0),
            .buffer_name = buffer_name,
            .module = try nameOf(strings, readU16(bytes, at + 10)),
            .binding_variable = try nameOf(strings, readU16(bytes, at + 12)),
            .group = bytes[at + 4],
            .binding = bytes[at + 5],
            .path = path,
            .offset = readU32(bytes, at + 16),
            .size = readU32(bytes, at + 20),
            .slice_offset = readU32(bytes, at + 24),
            .slice_size = readU32(bytes, at + 28),
            .layout_signature = readU64(bytes, at + 32),
            .uniform_type = bytes[at + 40],
            .elem_count = bytes[at + 41],
            .pool = pool_ref,
            .lowerer = lowerer,
        };
    }
    return rows;
}

/// Owns the queued wire rows for the payload builder. Rows hold string IDS, so
/// there is no name copy and no arena: the main string table is the one name
/// source, and `serialize` resolves it.
pub const Builder = struct {
    rows: std.ArrayListUnmanaged(RowInput) = .empty,

    pub fn init(_: Allocator) Builder {
        return .{};
    }

    pub fn deinit(self: *Builder, gpa: Allocator) void {
        self.rows.deinit(gpa);
        self.* = undefined;
    }

    pub fn addRow(self: *Builder, gpa: Allocator, input: RowInput) !void {
        try self.rows.append(gpa, input);
    }

    pub fn clear(self: *Builder) void {
        self.rows.clearRetainingCapacity();
    }

    pub fn rowsSlice(self: *const Builder) []const RowInput {
        return self.rows.items;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testNames(strings: *StringTable) !void {
    _ = try strings.intern(testing.allocator, "cameraBuffer");
    _ = try strings.intern(testing.allocator, "scene");
    _ = try strings.intern(testing.allocator, "inputs");
    _ = try strings.intern(testing.allocator, "view.position.x");
    _ = try strings.intern(testing.allocator, "otherBuffer");
    _ = try strings.intern(testing.allocator, "modA");
    _ = try strings.intern(testing.allocator, "u");
    _ = try strings.intern(testing.allocator, "time");
}

fn inputFor(strings: *const StringTable, buffer: []const u8, module: []const u8, variable: []const u8, path: []const u8) RowInput {
    return .{
        .buffer_id = 7,
        .group = 0,
        .binding = 1,
        .pool = .none,
        .buffer_name_id = strings.findId(buffer).?.toInt(),
        .module_id = strings.findId(module).?.toInt(),
        .binding_variable_id = strings.findId(variable).?.toInt(),
        .path_id = strings.findId(path).?.toInt(),
        .offset = 16,
        .size = 4,
        .slice_offset = 0,
        .slice_size = 0,
        .layout_signature = 0x0123_4567_89ab_cdef,
        .uniform_type = 5,
        .elem_count = 0,
        .lowerer = .authored,
    };
}
