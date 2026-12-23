//! Uniform Table for Runtime Reflection
//!
//! Stores metadata about uniform bindings extracted from WGSL shaders via wgslender.
//! Enables runtime uniform setting by field name without recompilation.
//!
//! ## Format (serialized)
//!
//! ```
//! [binding_count: u16]
//! For each binding:
//!   [buffer_id: u16]         // GPU buffer this binding maps to
//!   [name_string_id: u16]    // Binding var name in string table
//!   [group: u8]              // @group(n)
//!   [binding_index: u8]      // @binding(n)
//!   [field_count: u16]
//!   For each field:
//!     [slot: u16]            // Compile-time slot index (sorted by name)
//!     [name_string_id: u16]  // Field name in string table (may have dots)
//!     [offset: u16]          // Byte offset in buffer (absolute)
//!     [size: u16]            // Byte size
//!     [type: u8]             // UniformType enum (an array's ELEMENT type)
//!     [elem_count: u8]       // Fixed array element count; 0 = not an array
//!                            // (was alignment padding — old payloads carry 0)
//! [buffer_name_count: u16]   // only when the header's has_buffer_names is set
//! For each buffer name:
//!   [buffer_id: u16][name_string_id: u16][pool: u8][flags: u8]
//! [control_count: u16]       // only when the header's has_control_names is
//!                            // set (plan frame-program §7.2) — after the
//!                            // buffer-name block, in slot order (slot 1 first)
//! For each control:
//!   [name_string_id: u16]    // the declared name; slot is position + 1
//! [texture_name_count: u16]  // only when the header's has_texture_names is
//!                            // set (plan 04 D14) — after the control block
//! For each texture:
//!   [base_id: u16][name_string_id: u16][pool: u8][flags: u8]
//!                            // base-id order; flags bit 0 = frameWritten,
//!                            // other bits preserved for newer writers
//! ```
//!
//! ## Invariants
//!
//! - Field offsets are WGSL-compliant (16-byte aligned for vec4, etc.)
//! - All string IDs reference valid entries in string table
//! - Buffer IDs reference valid buffers created by bytecode
//! - Maximum 256 bindings, 64 fields per binding

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Maximum bindings per module (practical limit).
pub const MAX_BINDINGS: u16 = 256;

/// Maximum fields per binding.
pub const MAX_FIELDS: u16 = 64;

// ── Serialized layout (little-endian) ───────────────────────────────────────
// Named strides shared by serialize() and deserialize() so the two sides can
// never drift. A binding header precedes its field records; each field record
// is FIELD_BYTES wide with members at the byte offsets below.

/// Bytes in a per-binding header: buffer_id(2) + name_string_id(2) + group(1)
/// + binding_index(1) + field_count(2).
const BINDING_HEADER_BYTES: usize = 8;
/// Bytes in one serialized field record (data + type + elem_count).
const FIELD_BYTES: usize = 10;
const FIELD_OFF_SLOT: usize = 0;
const FIELD_OFF_NAME: usize = 2;
const FIELD_OFF_OFFSET: usize = 4;
const FIELD_OFF_SIZE: usize = 6;
const FIELD_OFF_TYPE: usize = 8;
/// Byte 9 was alignment padding (always written 0) until array reflection
/// landed; it now carries the fixed-array element count. Old payloads read as
/// elem_count 0 = "not an array", old readers skip the byte — compatible in
/// both directions with no version bump.
const FIELD_OFF_ELEM_COUNT: usize = 9;
/// One entry of the buffer-name block that follows the bindings when the
/// header's `has_buffer_names` is set (docs/plans/public-write-buffer.md D2):
/// `[buffer_id: u16][name_string_id: u16][pool: u8][flags: u8]`. Named by the
/// SJON `(buffer :name …)`, not the WGSL binding, so a host can address a
/// buffer by the name the author wrote — including the ones no binding
/// reflects (a bare `array<T>`, a vertex buffer, an indirect buffer).
pub const BUFFER_NAME_BYTES: usize = 6;

/// One entry of the texture-name block that follows the control-name block
/// when the header's `has_texture_names` is set (plan 04 D14):
/// `[base_id: u16][name_string_id: u16][pool: u8][flags: u8]`. Every declared
/// `(texture :name …)`, by the SJON name, including textures a host cannot
/// write, so an author can tell "unknown" from "not permitted".
pub const TEXTURE_NAME_BYTES: usize = 6;

comptime {
    assert(FIELD_OFF_NAME == FIELD_OFF_SLOT + 2);
    assert(FIELD_OFF_OFFSET == FIELD_OFF_NAME + 2);
    assert(FIELD_OFF_SIZE == FIELD_OFF_OFFSET + 2);
    assert(FIELD_OFF_TYPE == FIELD_OFF_SIZE + 2);
    assert(FIELD_OFF_ELEM_COUNT == FIELD_OFF_TYPE + 1);
    assert(FIELD_BYTES == FIELD_OFF_ELEM_COUNT + 1);
}

/// Uniform field types (matches WGSL types).
// ⚠️ Downstream coupling: pstudio's visual bus maps these types to pacer lane
// counts (`editor/src/lib/preview/registries.ts` LANES_BY_TYPE, in
// git.hugodaniel.com/hugo/pstudio.git) — an array field whose type it doesn't
// know silently DROPS there. Adding a member here means teaching that map (or
// deliberately classifying the type as undrivable). The runtime reports each
// member by its NAME below (`getUniforms` → `type: "vec4f"`, since §452; the
// raw tag through 3.0.1), so the JS name table in
// npm/pngine/src/uniform-convert.js follows this enum in order. No build edge
// crosses the repo boundary; tests/npm/uniform-type-lanes.test.js gates this
// side of it.
pub const UniformType = enum(u8) {
    f32 = 0,
    i32 = 1,
    u32 = 2,
    vec2f = 3,
    vec3f = 4,
    vec4f = 5,
    mat3x3f = 6, // 48 bytes (3 vec4 columns with padding)
    mat4x4f = 7, // 64 bytes
    vec2i = 8,
    vec3i = 9,
    vec4i = 10,
    vec2u = 11,
    vec3u = 12,
    vec4u = 13,
    unknown = 255,

    /// Get byte size for this type.
    pub fn byteSize(self: UniformType) u16 {
        return switch (self) {
            .f32, .i32, .u32 => 4,
            .vec2f, .vec2i, .vec2u => 8,
            .vec3f, .vec3i, .vec3u => 12,
            .vec4f, .vec4i, .vec4u => 16,
            .mat3x3f => 48, // 3 vec4 columns
            .mat4x4f => 64,
            .unknown => 0,
        };
    }

    /// Parse WGSL type string to UniformType.
    /// Complexity: O(1) via StaticStringMap.
    pub fn fromWgslType(type_str: []const u8) UniformType {
        const map = std.StaticStringMap(UniformType).initComptime(.{
            .{ "f32", .f32 },
            .{ "i32", .i32 },
            .{ "u32", .u32 },
            .{ "vec2<f32>", .vec2f },
            .{ "vec2f", .vec2f },
            .{ "vec3<f32>", .vec3f },
            .{ "vec3f", .vec3f },
            .{ "vec4<f32>", .vec4f },
            .{ "vec4f", .vec4f },
            .{ "mat3x3<f32>", .mat3x3f },
            .{ "mat3x3f", .mat3x3f },
            .{ "mat4x4<f32>", .mat4x4f },
            .{ "mat4x4f", .mat4x4f },
            .{ "vec2<i32>", .vec2i },
            .{ "vec2i", .vec2i },
            .{ "vec3<i32>", .vec3i },
            .{ "vec3i", .vec3i },
            .{ "vec4<i32>", .vec4i },
            .{ "vec4i", .vec4i },
            .{ "vec2<u32>", .vec2u },
            .{ "vec2u", .vec2u },
            .{ "vec3<u32>", .vec3u },
            .{ "vec3u", .vec3u },
            .{ "vec4<u32>", .vec4u },
            .{ "vec4u", .vec4u },
        });
        return map.get(type_str) orelse .unknown;
    }
};

/// A uniform field within a binding.
/// Fields are flattened at compile time - nested structs become dot-notation paths.
/// Example: "position.x" for struct field access.
pub const UniformField = struct {
    /// Compile-time assigned slot index for O(1) runtime lookup.
    /// Slots are assigned in sorted order by field name for stability.
    slot: u16,
    /// Field name string ID (may contain dots for nested fields).
    name_string_id: u16,
    /// Byte offset from buffer start (absolute, after flattening).
    offset: u16,
    /// Byte size of field (an array's TOTAL bytes including element stride).
    size: u16,
    /// WGSL type. For a fixed-size array field this is the ELEMENT type
    /// (`array<vec4f, N>` → .vec4f) — `elem_count` marks it as an array.
    uniform_type: UniformType,
    /// Fixed array element count (1..255); 0 = not an array (or an array
    /// whose count is unrepresentable: runtime-sized or > 255).
    elem_count: u8 = 0,
};

/// A uniform binding (maps to a GPU buffer).
pub const UniformBinding = struct {
    /// GPU buffer ID this binding writes to.
    buffer_id: u16,
    /// Binding variable name string ID.
    name_string_id: u16,
    /// Bind group index (0-3).
    group: u8,
    /// Binding index within group.
    binding_index: u8,
    /// Fields within this binding.
    fields: []const UniformField,
};

/// The `flags` byte of a buffer-name entry. Bits this reader does not know
/// round-trip untouched; a newer writer's bit is not this reader's to clear.
pub const BufferNameFlags = packed struct(u8) {
    /// The frame's own queue ops write this buffer every draw, AFTER any host
    /// write lands, so a host write to it is refused (plan D7). Set for every
    /// `(write-buffer …)` target and copy / query-resolve destination reached
    /// from a frame's `:before`/`:perform` steps; never for an `:init` seed.
    frame_written: bool = false,
    reserved: u7 = 0,
};

/// One `(buffer :name …)`: its pool's BASE id and member count (1 unless
/// `:pool N`), the interned SJON name, and the flags above.
pub const BufferName = struct {
    buffer_id: u16,
    name_string_id: u16,
    pool: u8,
    flags: BufferNameFlags,
};

/// The `flags` byte of a texture-name entry. Bit 0 is the frame-written bit;
/// unknown bits round-trip untouched, exactly as the buffer block's do.
pub const TextureNameFlags = packed struct(u8) {
    /// The frame's own queue ops write this texture every draw, AFTER any host
    /// write lands, so a host write to it is refused (plan 04 D14). Set for
    /// every `(write-texture …)` target reached from a frame's
    /// `:before`/`:perform` steps; never for an `:init` seed.
    frame_written: bool = false,
    reserved: u7 = 0,
};

/// One `(texture :name …)`: its pool's BASE id and member count (1 unless
/// `:pool N`), the interned SJON name, and the flags above.
pub const TextureName = struct {
    texture_id: u16,
    name_string_id: u16,
    pool: u8,
    flags: TextureNameFlags,
};

/// The string-table module, for the two public control-name operations. Same
/// directory, no cycle: the block stores string IDS, and only a lookup turns
/// an id into the name a host typed.
const string_table = @import("string_table.zig");
const StringTable = string_table.StringTable;

/// Uniform table for runtime reflection.
pub const UniformTable = struct {
    bindings: std.ArrayList(UniformBinding),
    /// The buffer-name block, in buffer-id order. Empty → no block is written
    /// and the header flag stays clear (byte-identical to pre-block output).
    buffer_names: std.ArrayList(BufferName),
    /// The control-name block (plan frame-program §7.2): one string id per
    /// declared control, in SLOT order — element 0 is slot 1, because slot 0
    /// is `time` and is never in the block. Empty → no block, flag clear.
    /// Kept as ids, not names: the string table is the one name source, and
    /// the two operations below are the only readers a host needs (`--control`
    /// and every non-JS host call them; no private copy anywhere).
    control_names: std.ArrayList(u16),
    /// The texture-name block (plan 04 D14), in base-id order. Empty → no
    /// block is written and the header flag stays clear (byte-identical to
    /// pre-block output). Every declared texture is here, writable or not.
    texture_names: std.ArrayList(TextureName),
    /// Arena for field allocations.
    arena: ?std.heap.ArenaAllocator,

    pub const empty: UniformTable = .{ .bindings = .empty, .buffer_names = .empty, .control_names = .empty, .texture_names = .empty, .arena = null };

    /// The field slices have TWO owners, and `arena` says which. `deserialize`
    /// allocates them from the table's own arena; `addBinding` dupes them from
    /// the caller's `gpa`. Allocate a field slice from the wrong one here and
    /// nothing complains at the call site — it leaks, or it double-frees.
    pub fn deinit(self: *UniformTable, gpa: Allocator) void {
        // Free field slices if we have an arena
        if (self.arena) |*arena| {
            arena.deinit();
        } else {
            // Manual cleanup (for bindings added via addBinding)
            for (self.bindings.items) |binding| {
                if (binding.fields.len > 0) {
                    gpa.free(binding.fields);
                }
            }
        }
        self.bindings.deinit(gpa);
        self.buffer_names.deinit(gpa);
        self.control_names.deinit(gpa);
        self.texture_names.deinit(gpa);
        self.* = undefined;
    }

    /// Name a buffer for host writes. `pool` is the member count (1 for an
    /// ordinary buffer); `buffer_id` the pool's base.
    pub fn addBufferName(self: *UniformTable, gpa: Allocator, buffer_id: u16, name_string_id: u16, pool: u8, frame_written: bool) !void {
        assert(pool > 0); // pre: a pool of nothing is not a resource
        try self.buffer_names.append(gpa, .{
            .buffer_id = buffer_id,
            .name_string_id = name_string_id,
            .pool = pool,
            .flags = .{ .frame_written = frame_written },
        });
    }

    /// Whether serialize() writes the block — and so whether the header's
    /// `has_buffer_names` must be set for a reader to find it.
    pub fn hasBufferNames(self: *const UniformTable) bool {
        return self.buffer_names.items.len > 0;
    }

    /// Name one declared control for the block. Callers add them in slot
    /// order (the compiler's declaration order); the table does not sort,
    /// because the order IS the data — slot is position + 1.
    pub fn addControlName(self: *UniformTable, gpa: Allocator, name_string_id: u16) !void {
        try self.control_names.append(gpa, name_string_id);
    }

    /// Whether serialize() writes the control block — and so whether the
    /// header's `has_control_names` must be set for a reader to find it.
    pub fn hasControlNames(self: *const UniformTable) bool {
        return self.control_names.items.len > 0;
    }

    /// Name a texture for host writes/reflection. `pool` is the member count
    /// (1 for an ordinary texture); `texture_id` the pool's base.
    pub fn addTextureName(self: *UniformTable, gpa: Allocator, texture_id: u16, name_string_id: u16, pool: u8, frame_written: bool) !void {
        assert(pool > 0); // pre: a pool of nothing is not a resource
        try self.texture_names.append(gpa, .{
            .texture_id = texture_id,
            .name_string_id = name_string_id,
            .pool = pool,
            .flags = .{ .frame_written = frame_written },
        });
    }

    /// Whether serialize() writes the texture block — and so whether the
    /// header's `has_texture_names` must be set for a reader to find it.
    pub fn hasTextureNames(self: *const UniformTable) bool {
        return self.texture_names.items.len > 0;
    }

    /// The slot of a named control: 1 for the first declared, or null when no
    /// control carries that name. `time` answers null BY CONSTRUCTION — slot 0
    /// is the engine's control and never enters the block. THE lookup a host's
    /// `--control name=value` and `setUniform` routing start from; keep no
    /// private copy of the names anywhere else.
    ///
    /// A slot whose name did not fit the string table holds the EMPTY string
    /// (the writer reserves it rather than compact): it matches no query — no
    /// control can be named "" — so the control is not addressable by name,
    /// which is what the compile-time warning said.
    pub fn controlSlotByName(self: *const UniformTable, strings: *const StringTable, name: []const u8) ?u16 {
        for (self.control_names.items, 0..) |id, i| {
            const s = strings.get(@fromBackingInt(@intCast(@as(u32, id))));
            if (s.len == 0) continue; // a reserved slot is unnamed, not settable
            if (std.mem.eql(u8, s, name))
                return @intCast(i + 1);
        }
        return null;
    }

    /// The name of control `slot` (1..count), in slot order — the listing half
    /// of the block's public surface (getUniforms and every non-JS host walk
    /// slots this way). Null for slot 0 (`time`, unlisted), past the end, and
    /// for a slot whose name did not fit the string table (the writer reserved
    /// it with the empty string rather than compacting later slots onto it).
    pub fn controlNameBySlot(self: *const UniformTable, strings: *const StringTable, slot: u16) ?[]const u8 {
        if (slot == 0 or slot > self.control_names.items.len) return null;
        const name = strings.get(@fromBackingInt(@intCast(@as(u32, self.control_names.items[slot - 1]))));
        return if (name.len == 0) null else name;
    }

    /// Add a binding with fields.
    /// Pre-condition: fields slice is copied, caller retains ownership of original.
    pub fn addBinding(
        self: *UniformTable,
        gpa: Allocator,
        buffer_id: u16,
        name_string_id: u16,
        group: u8,
        binding_index: u8,
        fields: []const UniformField,
    ) !void {
        // Pre-conditions
        assert(self.bindings.items.len < MAX_BINDINGS);
        assert(fields.len <= MAX_FIELDS);
        assert(group <= 3); // WebGPU limit

        const fields_copy = if (fields.len > 0)
            try gpa.dupe(UniformField, fields)
        else
            &[_]UniformField{};
        errdefer if (fields.len > 0) gpa.free(fields_copy);

        try self.bindings.append(gpa, .{
            .buffer_id = buffer_id,
            .name_string_id = name_string_id,
            .group = group,
            .binding_index = binding_index,
            .fields = fields_copy,
        });
    }

    /// Find a field by name string ID.
    /// Returns buffer_id, offset, size, type.
    /// Complexity: O(bindings * fields), bounded by MAX_BINDINGS * MAX_FIELDS.
    pub fn findFieldByStringId(self: *const UniformTable, field_name_id: u16) ?struct {
        buffer_id: u16,
        offset: u16,
        size: u16,
        uniform_type: UniformType,
    } {
        for (self.bindings.items) |binding| {
            for (binding.fields) |field| {
                if (field.name_string_id == field_name_id) {
                    return .{
                        .buffer_id = binding.buffer_id,
                        .offset = field.offset,
                        .size = field.size,
                        .uniform_type = field.uniform_type,
                    };
                }
            }
        }
        return null;
    }

    /// Get total field count across all bindings.
    pub fn totalFieldCount(self: *const UniformTable) u32 {
        var count: u32 = 0;
        for (self.bindings.items) |binding| {
            count += @intCast(binding.fields.len);
        }
        return count;
    }

    /// Get field by flat index (for enumeration).
    /// Returns null if index out of bounds.
    pub fn getFieldByIndex(self: *const UniformTable, index: u32) ?struct {
        binding: *const UniformBinding,
        field: *const UniformField,
    } {
        var current: u32 = 0;
        for (self.bindings.items) |*binding| {
            for (binding.fields) |*field| {
                if (current == index) {
                    return .{ .binding = binding, .field = field };
                }
                current += 1;
            }
        }
        return null;
    }

    /// Serialize uniform table to bytes.
    ///
    /// Caller owns the returned bytes.
    pub fn serialize(self: *const UniformTable, gpa: Allocator) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(gpa);

        // Binding count (u16 LE)
        const binding_count: u16 = @intCast(self.bindings.items.len);
        try result.appendSlice(gpa, &std.mem.toBytes(binding_count));

        // Each binding
        for (self.bindings.items) |binding| {
            // buffer_id (u16 LE)
            try result.appendSlice(gpa, &std.mem.toBytes(binding.buffer_id));
            // name_string_id (u16 LE)
            try result.appendSlice(gpa, &std.mem.toBytes(binding.name_string_id));
            // group (u8)
            try result.append(gpa, binding.group);
            // binding_index (u8)
            try result.append(gpa, binding.binding_index);
            // field_count (u16 LE)
            const field_count: u16 = @intCast(binding.fields.len);
            try result.appendSlice(gpa, &std.mem.toBytes(field_count));

            // Fields (FIELD_BYTES each). Write into a fixed record addressed by
            // the same offset constants the reader uses — read/write can't drift.
            for (binding.fields) |field| {
                var rec: [FIELD_BYTES]u8 = @splat(0);
                std.mem.writeInt(u16, rec[FIELD_OFF_SLOT..][0..2], field.slot, .little);
                std.mem.writeInt(u16, rec[FIELD_OFF_NAME..][0..2], field.name_string_id, .little);
                std.mem.writeInt(u16, rec[FIELD_OFF_OFFSET..][0..2], field.offset, .little);
                std.mem.writeInt(u16, rec[FIELD_OFF_SIZE..][0..2], field.size, .little);
                rec[FIELD_OFF_TYPE] = @backingInt(field.uniform_type);
                rec[FIELD_OFF_ELEM_COUNT] = field.elem_count;
                try result.appendSlice(gpa, &rec);
            }
        }

        // The buffer-name block, after the last binding. Every reader before
        // it stopped at `binding_count` bindings and ignored what followed;
        // one that knows the header flag reads on. Absent when empty, so a
        // document without buffers serializes exactly as it always did.
        if (self.buffer_names.items.len > 0) {
            const name_count: u16 = @intCast(self.buffer_names.items.len);
            try result.appendSlice(gpa, &std.mem.toBytes(name_count));
            for (self.buffer_names.items) |bn| {
                var rec: [BUFFER_NAME_BYTES]u8 = @splat(0);
                std.mem.writeInt(u16, rec[0..2], bn.buffer_id, .little);
                std.mem.writeInt(u16, rec[2..4], bn.name_string_id, .little);
                rec[4] = bn.pool;
                rec[5] = @bitCast(bn.flags);
                try result.appendSlice(gpa, &rec);
            }
        }

        // The control-name block, after the buffer-name block (plan §7.2):
        // a count, then one string id per control in slot order. Same
        // compatibility story as the block above — a pre-block reader is
        // count-bounded and ignores these bytes; the flag gates the read.
        // Absent when empty, so a document without controls serializes
        // exactly as it always did.
        if (self.control_names.items.len > 0) {
            const control_count: u16 = @intCast(self.control_names.items.len);
            try result.appendSlice(gpa, &std.mem.toBytes(control_count));
            for (self.control_names.items) |id| {
                try result.appendSlice(gpa, &std.mem.toBytes(id));
            }
        }

        // The texture-name block, after the control-name block (plan 04 D14):
        // one count, then six bytes per declared texture in base-id order.
        // Same compatibility story as the blocks above — absent when empty,
        // and every pre-block reader stops at the counts it knows.
        if (self.texture_names.items.len > 0) {
            const texture_count: u16 = @intCast(self.texture_names.items.len);
            try result.appendSlice(gpa, &std.mem.toBytes(texture_count));
            for (self.texture_names.items) |tn| {
                var rec: [TEXTURE_NAME_BYTES]u8 = @splat(0);
                std.mem.writeInt(u16, rec[0..2], tn.texture_id, .little);
                std.mem.writeInt(u16, rec[2..4], tn.name_string_id, .little);
                rec[4] = tn.pool;
                rec[5] = @bitCast(tn.flags);
                try result.appendSlice(gpa, &rec);
            }
        }

        return result.toOwnedSlice(gpa);
    }
};

/// Deserialize uniform table from bytes. `has_buffer_names` / `has_control_names`
/// are the header's flag bits: only then is the block after the bindings read —
/// the bytes are otherwise the section's tail, which every pre-block reader
/// ignored. The control block (when its flag is set) follows the buffer-name
/// block, in slot order (element 0 = slot 1; slot 0 is `time` and never listed).
/// The texture-name block (when `has_texture_names` is set) follows the control
/// block, in base-id order.
pub fn deserialize(gpa: Allocator, data: []const u8, has_buffer_names: bool, has_control_names: bool, has_texture_names: bool) !UniformTable {
    var table = UniformTable{
        .bindings = .empty,
        .buffer_names = .empty,
        .control_names = .empty,
        .texture_names = .empty,
        .arena = std.heap.ArenaAllocator.init(gpa),
    };
    errdefer {
        if (table.arena) |*arena| arena.deinit();
        table.bindings.deinit(gpa);
        table.buffer_names.deinit(gpa);
        table.control_names.deinit(gpa);
        table.texture_names.deinit(gpa);
    }

    const arena = table.arena.?.allocator();

    if (data.len < 2) {
        // Empty table
        return table;
    }

    var pos: usize = 0;

    // Read binding count
    const binding_count = std.mem.readInt(u16, data[pos..][0..2], .little);
    pos += 2;

    // Pre-allocate
    try table.bindings.ensureTotalCapacity(gpa, @min(binding_count, MAX_BINDINGS));

    // Read bindings
    for (0..@min(binding_count, MAX_BINDINGS)) |_| {
        if (pos + BINDING_HEADER_BYTES > data.len) break; // binding header

        const buffer_id = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const name_string_id = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const group = data[pos];
        pos += 1;
        const binding_index = data[pos];
        pos += 1;
        const field_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;

        // Read fields (FIELD_BYTES each) at the shared record offsets.
        var fields = try arena.alloc(UniformField, @min(field_count, MAX_FIELDS));
        var actual_field_count: usize = 0;

        for (0..@min(field_count, MAX_FIELDS)) |i| {
            if (pos + FIELD_BYTES > data.len) break; // one field record

            fields[i] = .{
                .slot = std.mem.readInt(u16, data[pos + FIELD_OFF_SLOT ..][0..2], .little),
                .name_string_id = std.mem.readInt(u16, data[pos + FIELD_OFF_NAME ..][0..2], .little),
                .offset = std.mem.readInt(u16, data[pos + FIELD_OFF_OFFSET ..][0..2], .little),
                .size = std.mem.readInt(u16, data[pos + FIELD_OFF_SIZE ..][0..2], .little),
                // A byte that names no `UniformType` (a newer tag, or a hostile
                // file) is the enum's own `.unknown`, which every consumer
                // already skips — never `@fromBackingInt` into an exhaustive enum,
                // which is a Debug panic and release UB in every later switch.
                .uniform_type = std.enums.fromInt(UniformType, data[pos + FIELD_OFF_TYPE]) orelse .unknown,
                .elem_count = data[pos + FIELD_OFF_ELEM_COUNT],
            };
            pos += FIELD_BYTES;
            actual_field_count += 1;
        }

        table.bindings.appendAssumeCapacity(.{
            .buffer_id = buffer_id,
            .name_string_id = name_string_id,
            .group = group,
            .binding_index = binding_index,
            .fields = fields[0..actual_field_count],
        });
    }

    // The buffer-name block. A torn entry at the end is dropped, like a torn
    // binding above. The count is the file's word; the bytes that follow are
    // the bound — a count of 65535 over an empty tail reserves nothing.
    if (has_buffer_names and pos + 2 <= data.len) {
        const name_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const fit: usize = @min(name_count, (data.len - pos) / BUFFER_NAME_BYTES);
        try table.buffer_names.ensureTotalCapacity(gpa, fit);
        for (0..fit) |_| {
            std.debug.assert(pos + BUFFER_NAME_BYTES <= data.len);
            table.buffer_names.appendAssumeCapacity(.{
                .buffer_id = std.mem.readInt(u16, data[pos..][0..2], .little),
                .name_string_id = std.mem.readInt(u16, data[pos + 2 ..][0..2], .little),
                .pool = data[pos + 4],
                .flags = @bitCast(data[pos + 5]),
            });
            pos += BUFFER_NAME_BYTES;
        }
    }

    // The control-name block, behind its own flag, after the buffer-name
    // block. Same bounds discipline as the blocks above: the count is the
    // file's word, the tail is the bound, and a torn id is dropped, not
    // refused — a hostile count over an empty tail reserves nothing. An id
    // may be the EMPTY string — a slot the writer reserved because its name
    // did not fit (never compacted: slot is position + 1).
    if (has_control_names and pos + 2 <= data.len) {
        const control_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const fit: usize = @min(control_count, (data.len - pos) / 2);
        try table.control_names.ensureTotalCapacity(gpa, fit);
        for (0..fit) |_| {
            table.control_names.appendAssumeCapacity(std.mem.readInt(u16, data[pos..][0..2], .little));
            pos += 2;
        }
    }

    // The texture-name block, behind its own flag, after the control block.
    // Same bounds discipline: the count is the file's word, the tail is the
    // bound, and a torn six-byte record is dropped rather than refused. A
    // reserved empty-string row stays in the table (later rows must not
    // compact onto it); only a name lookup decides it is unnamed.
    if (has_texture_names and pos + 2 <= data.len) {
        const texture_count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        const fit: usize = @min(texture_count, (data.len - pos) / TEXTURE_NAME_BYTES);
        try table.texture_names.ensureTotalCapacity(gpa, fit);
        for (0..fit) |_| {
            std.debug.assert(pos + TEXTURE_NAME_BYTES <= data.len);
            table.texture_names.appendAssumeCapacity(.{
                .texture_id = std.mem.readInt(u16, data[pos..][0..2], .little),
                .name_string_id = std.mem.readInt(u16, data[pos + 2 ..][0..2], .little),
                .pool = data[pos + 4],
                .flags = @bitCast(data[pos + 5]),
            });
            pos += TEXTURE_NAME_BYTES;
        }
    }

    return table;
}

/// The byte cursor just past the last legacy block that `deserialize` reads.
/// The identity block (VGPU-05 Task 2b) starts exactly here when header flag
/// bit 8 is set; this walker mirrors `deserialize`'s count-gated reads but
/// REFUSES a truncated block instead of silently dropping it, because a
/// half-read prefix cannot locate the identity bytes safely. A valid payload
/// always returns; a hostile one returns `error.InvalidUniformTable`.
pub fn identityCursor(
    data: []const u8,
    has_buffer_names: bool,
    has_control_names: bool,
    has_texture_names: bool,
) error{InvalidUniformTable}!usize {
    if (data.len < 2) return error.InvalidUniformTable;
    var pos: usize = 0;
    const binding_count = std.mem.readInt(u16, data[pos..][0..2], .little);
    pos += 2;

    const bindings: usize = @min(binding_count, MAX_BINDINGS);
    for (0..bindings) |_| {
        if (pos + BINDING_HEADER_BYTES > data.len) return error.InvalidUniformTable;
        const field_count = std.mem.readInt(u16, data[pos + 6 ..][0..2], .little);
        pos += BINDING_HEADER_BYTES;
        const fields: usize = @min(field_count, MAX_FIELDS);
        for (0..fields) |_| {
            if (pos + FIELD_BYTES > data.len) return error.InvalidUniformTable;
            pos += FIELD_BYTES;
        }
    }

    if (has_buffer_names) {
        if (pos + 2 > data.len) return error.InvalidUniformTable;
        const count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        if (@as(usize, count) * BUFFER_NAME_BYTES > data.len - pos) return error.InvalidUniformTable;
        pos += @as(usize, count) * BUFFER_NAME_BYTES;
    }
    if (has_control_names) {
        if (pos + 2 > data.len) return error.InvalidUniformTable;
        const count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        if (@as(usize, count) * 2 > data.len - pos) return error.InvalidUniformTable;
        pos += @as(usize, count) * 2;
    }
    if (has_texture_names) {
        if (pos + 2 > data.len) return error.InvalidUniformTable;
        const count = std.mem.readInt(u16, data[pos..][0..2], .little);
        pos += 2;
        if (@as(usize, count) * TEXTURE_NAME_BYTES > data.len - pos) return error.InvalidUniformTable;
        pos += @as(usize, count) * TEXTURE_NAME_BYTES;
    }
    return pos;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

// ── Buffer-name block (docs/plans/public-write-buffer.md D2) ─────────────────

// ── Texture-name block (plan 04 D14) ────────────────────────────────────────
// The same proven block shape, after the control names: every declared texture
// by its SJON name, with its pool's base id, member count and frame-written
// bit — including textures a host cannot write.

// ── Control-name block (plan frame-program §7.2) ─────────────────────────────
// A count-prefixed tail of string ids AFTER the buffer-name block, read behind
// its own header flag the way the buffer-name block is. Slot 1 is element 0:
// the block is in slot order, which is declaration order.
