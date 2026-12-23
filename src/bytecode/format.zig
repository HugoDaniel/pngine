//! PNGB Binary Format (v0)
//!
//! Serializes and deserializes the complete PNGB binary format.
//! v0 is the initial release with embedded executor support and plugin architecture.
//!
//! File Structure (40 bytes header):
//! ┌─────────────────────────────────────┐
//! │ Header (40 bytes)                   │
//! │   magic: "PNGB" (4 bytes)           │
//! │   version: u16 (0, or 1 — D6)       │
//! │   flags: u16                        │
//! │     bit 0: has_embedded_executor    │
//! │     bit 1: has_animation_table      │
//! │     bit 2: has_device_limits        │
//! │     bit 3: canvas_alpha_premultiplied│
//! │     bit 4: has_buffer_names         │
//! │     bit 5: has_control_names        │
//! │     bit 6: has_guards               │
//! │     bit 7: has_texture_names        │
//! │     bit 8: has_uniform_identity     │
//! │     bit 9: has_layout_block          │
//! │   plugins: u8 (PluginSet bitfield)  │
//! │   reserved: [3]u8 = limits offset   │
//! │     (u24 LE when bit 2 set, else 0) │
//! │   executor_offset: u32 (0 if none)  │
//! │   executor_length: u32              │
//! │   string_table_offset: u32          │
//! │   data_section_offset: u32          │
//! │   wgsl_table_offset: u32            │
//! │   uniform_table_offset: u32         │
//! │   animation_table_offset: u32       │
//! ├─────────────────────────────────────┤
//! │ Executor Section (if embedded)      │
//! │   (plugin-selected WASM module)     │
//! ├─────────────────────────────────────┤
//! │ Bytecode Section                    │
//! │   (immediately after executor)      │
//! ├─────────────────────────────────────┤
//! │ String Table                        │
//! ├─────────────────────────────────────┤
//! │ Data Section                        │
//! ├─────────────────────────────────────┤
//! │ WGSL Table                          │
//! │   (wgsl_id → data_id + deps)        │
//! ├─────────────────────────────────────┤
//! │ Uniform Table                       │
//! │   (binding → buffer + fields)       │
//! ├─────────────────────────────────────┤
//! │ Animation Table                     │
//! │   (timeline, scenes, durations)     │
//! ├─────────────────────────────────────┤
//! │ Device Limits Table (if bit 2)      │
//! │   (frontend-only; see limits_table) │
//! └─────────────────────────────────────┘
//!
//! Invariants:
//! - Magic must be "PNGB"
//! - Version must be 0, or 1 for an executor-less guarded payload (D6)
//! - Offsets point to valid positions within the file
//! - If has_embedded_executor, executor_offset and executor_length are valid
//! - The uniform identity block, when bit 8 is set, sits in the uniform-table
//!   section's tail, after the legacy name blocks; its own declared length
//!   bounds it and trailing bytes after it are ignored (VGPU-05 Task 2b).
//! - The general layout block, when bit 9 is set, follows the identity block
//!   in the same tail (or starts at the legacy cursor when bit 8 is clear);
//!   its own declared length bounds it and trailing bytes after it are ignored
//!   (VGPU-06 Task 3).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const StringTable = @import("string_table.zig").StringTable;
const DataSection = @import("data_section.zig").DataSection;
const Emitter = @import("emitter.zig").Emitter;
const uniform_table_mod = @import("uniform_table.zig");
const UniformTable = uniform_table_mod.UniformTable;
const animation_table_mod = @import("animation_table.zig");
const AnimationTable = animation_table_mod.AnimationTable;
const limits_table_mod = @import("limits_table.zig");
const LimitsTable = limits_table_mod.LimitsTable;
const identity_section = @import("identity_section.zig");
const layout_section = @import("layout_section.zig");

/// Shared empty limits table for the common no-limits serialize path (default
/// for `SerializeOptions.limits`) — keeps limit-less output byte-identical.
const empty_limits_table: LimitsTable = .empty;

/// Magic bytes identifying PNGB format.
pub const MAGIC: *const [4]u8 = "PNGB";

/// Current format version (v0 - initial release with embedded executor).
pub const VERSION: u16 = 0;

/// The version an executor-less payload whose `has_guards` bit is set is
/// written with (frame-program plan, decision D6): the only signal a runtime
/// that predates the §9 load-time handshake obeys — it throws "Unsupported
/// PNGB version" instead of mis-executing the guard instructions as opcodes.
/// A payload with an embedded executor stays `VERSION` however guarded, so an
/// old viewer keeps rendering a guarded PNG (its time guards work inside the
/// embedded executor; its controls sit at their defaults). The 40-byte layout
/// is identical; only the field's value differs.
pub const VERSION_GUARDED: u16 = 1;

/// The set of versions a reader of the version field must accept: 0, and 1
/// since D6. Everything after 1 is refused. D6's stated cost was "every
/// reader of that field learning to accept 1" — this predicate is that rule,
/// so no reader answers it independently.
pub fn versionSupported(version: u16) bool {
    return version == VERSION or version == VERSION_GUARDED;
}

/// Header size in bytes.
pub const HEADER_SIZE: usize = 40;

/// Maximum WGSL modules per file.
pub const MAX_WGSL_MODULES: u16 = 1024;

/// Maximum dependencies per WGSL module.
pub const MAX_WGSL_DEPS: u16 = 64;

// ============================================================================
// Plugin Architecture
// ============================================================================

// Import from types/ for zero-dependency sharing with Analyzer
const plugins = @import("types").plugins;

/// Plugin set bitfield - determines which executor features are included.
/// Compile-time selection based on DSL analysis.
///
/// See: docs/plans/archive/embedded-executor-plan.md for architecture details.
pub const PluginSet = plugins.PluginSet;

/// Individual plugin types.
pub const Plugin = plugins.Plugin;

// ============================================================================
// Header
// ============================================================================

/// Header flags.
pub const Flags = packed struct(u16) {
    /// Payload contains embedded WASM executor.
    has_embedded_executor: bool = false,
    /// Payload contains animation table.
    has_animation_table: bool = false,
    /// Payload carries an authored device-limits table (appended AFTER the
    /// animation table; its byte offset is stored little-endian in the header's
    /// 3 `reserved` bytes). Cleared → no table, `reserved` is {0,0,0}, and the
    /// payload is byte-identical to pre-§5.3b output. (Arc-3 §5.3b)
    has_device_limits: bool = false,
    /// The author requested a PREMULTIPLIED canvas
    /// (`(canvas :alpha-mode premultiplied)`). Clear → the GPUCanvasConfiguration
    /// default, `opaque`, and byte-identical output for form-absent payloads.
    ///
    /// The bit used to mean the opposite (`canvas_alpha_opaque`), because the
    /// absent-form default was premultiplied. spec/09 step D aligned the default
    /// with the IDL, so the bit now marks the deviation from it rather than the
    /// deviation from PNGine's own habit. Payloads minted before that flip
    /// composite differently under this runtime — the accepted consequence of a
    /// default change, not a wire break (the layout is unchanged).
    ///
    /// A 1-bit channel is enough because GPUCanvasAlphaMode has exactly two
    /// values; anything list-shaped (viewFormats) will need a real table
    /// mechanism instead — the header's 3 reserved bytes are already consumed by
    /// the device-limits offset. (docs/plans/spec/04)
    canvas_alpha_premultiplied: bool = false,
    /// The uniform-table section carries a buffer-name block after its
    /// bindings (uniform_table.zig `BufferName`): every `(buffer :name …)` by
    /// its SJON name, for host writes by name. Clear → no block, and the
    /// section is byte-identical to pre-block output. No offset needed: the
    /// block sits inside a section the header already bounds — which is why
    /// it is a bit and not a table offset (the 3 reserved bytes are spent).
    /// (docs/plans/public-write-buffer.md D2)
    has_buffer_names: bool = false,
    /// The uniform-table section ALSO carries a control-name block after the
    /// buffer-name block (plan frame-program §7.2): one string id per declared
    /// `(control …)`, in slot order, so a host can route `setUniform(name)` to
    /// a control slot and list controls by name. Same compatibility story as
    /// bit 4: every pre-block reader is count-bounded and ignores the bytes;
    /// clear → no block, byte-identical output. (frame-program §7.2)
    has_control_names: bool = false,
    /// The compiler emitted at least one of the four frame-program
    /// instructions — `define_control`, `write_controls`, `exec_if`,
    /// `exec_skip` (the first two landed with F3/F4a; F4b added the guards).
    /// Derived from
    /// the bytecode itself at serialize time, so ANY emission path sets it.
    /// Needed beside the block because they answer different questions: a
    /// document that declares no control but guards on `time` emits
    /// `exec_if` with no names to list, and a shared executor uses this bit
    /// for the getControlPtr pairing handshake (§9). Clear → the payload is
    /// guaranteed guard-free and an older runtime is safe. (frame-program
    /// §7.2)
    has_guards: bool = false,
    /// The uniform-table section ALSO carries a texture-name block after the
    /// control-name block (plan 04 D14): every declared `(texture :name …)`,
    /// in base-id order, so a host can write and reflect textures by the
    /// name the author wrote. Same compatibility story as the other name
    /// blocks: every pre-block reader is count-bounded and ignores these
    /// bytes; clear → no block, byte-identical output. No offset needed.
    has_texture_names: bool = false,
    /// The uniform-table section carries the additive, host-only uniform
    /// identity block in its tail, after the legacy name blocks (VGPU-05
    /// Task 2b). Bit 8 — the first bit of what used to be the spare `reserved`
    /// byte; that byte's remaining bits stay reserved. Clear → no block and
    /// byte-identical output. The shipping executor never reads it; a
    /// pre-block reader stops at the last count it knows and ignores the
    /// unknown tail. Where it starts is the legacy uniform parser's own cursor,
    /// not a header offset. See identity_section.zig.
    has_uniform_identity: bool = false,
    /// The uniform-table section ALSO carries the additive, host-only general
    /// layout block after the identity block (VGPU-06 Task 3). Bit 9 — the
    /// second bit of the old reserved byte. Clear → no block and byte-identical
    /// output. The block is self-contained (its own name pool) and bounded by
    /// its declared length; the shipping executor never reads it, and a
    /// pre-block reader ignores the tail. See layout_section.zig.
    has_layout_block: bool = false,
    /// Reserved for future use (bits 10-15).
    reserved: u6 = 0,
};

/// PNGB file header (v0, 40 bytes).
///
/// Layout optimized for 4-byte alignment of all u32 fields.
///
/// FROZEN FOREVER — never repack. Every executor ever shipped inside a PNG
/// reads these fields at FIXED byte offsets (see `src/wasm_entry.zig`, which
/// reads header[4..6], [12..16], [20..24], [24..28], [28..32], [36..40]
/// directly), and those binaries must keep working. Reserved bytes are spare
/// capacity to grow INTO in place, not slots to reorder around. (Plan C10 =
/// NEVER.)
pub const Header = extern struct {
    /// Magic bytes "PNGB".
    magic: [4]u8,
    /// Format version (0; 1 for an executor-less guarded payload — D6).
    version: u16,
    /// Feature flags.
    flags: Flags,
    /// Plugin set bitfield.
    plugins: PluginSet,
    /// Reserved for alignment and future use. Grow into these in place; never
    /// move a following field to make room (see the header's FROZEN note).
    reserved: [3]u8,
    /// Offset to embedded executor WASM (0 if not embedded).
    executor_offset: u32,
    /// Length of embedded executor WASM (0 if not embedded).
    executor_length: u32,
    /// Offset to string table section.
    string_table_offset: u32,
    /// Offset to data section.
    data_section_offset: u32,
    /// Offset to WGSL module table.
    wgsl_table_offset: u32,
    /// Offset to uniform binding table.
    uniform_table_offset: u32,
    /// Offset to animation table.
    animation_table_offset: u32,

    comptime {
        // Verify header is exactly 40 bytes
        assert(@sizeOf(Header) == HEADER_SIZE);
        // Flags grew into the spare `reserved` byte in place (bit 8); the
        // 2-byte wire field is unchanged.
        assert(@bitSizeOf(Flags) == 16);
        assert(@sizeOf(Flags) == 2);
    }

    /// Validate header.
    pub fn validate(self: *const Header) !void {
        if (!std.mem.eql(u8, &self.magic, MAGIC)) {
            return error.InvalidMagic;
        }
        // v0, and v1 for an executor-less guarded payload (D6)
        if (!versionSupported(self.version)) {
            return error.UnsupportedVersion;
        }
    }

    /// Check if this payload has an embedded executor.
    pub fn hasEmbeddedExecutor(self: *const Header) bool {
        return self.flags.has_embedded_executor and self.executor_length > 0;
    }

    /// Get bytecode start offset (after header and optional executor).
    pub fn bytecodeOffset(self: *const Header) u32 {
        if (self.hasEmbeddedExecutor()) {
            return self.executor_offset + self.executor_length;
        }
        return HEADER_SIZE;
    }

    /// True if this payload carries a device-limits table (Arc-3 §5.3b).
    pub fn hasDeviceLimits(self: *const Header) bool {
        return self.flags.has_device_limits;
    }

    /// Byte offset of the device-limits table, decoded little-endian from the 3
    /// `reserved` bytes. Meaningful only when `hasDeviceLimits()`. The u24 width
    /// caps the payload at 16 MiB — matching the PNG chunk-walk ceiling. (§5.3b)
    pub fn limitsTableOffset(self: *const Header) u32 {
        return std.mem.readInt(u24, &self.reserved, .little);
    }
};

// ============================================================================
// WGSL Table: Maps wgsl_id to data_id + dependencies
// ============================================================================

/// Entry in the WGSL table.
/// Each entry maps a WGSL module ID to its code (data_id) and direct dependencies.
pub const WgslEntry = struct {
    data_id: u16,
    deps: []const u16,
};

/// WGSL module table for runtime import resolution.
///
/// Format (serialized):
/// ```
/// count: varint
/// entries: [count] {
///     data_id: varint
///     dep_count: varint
///     deps: [dep_count]varint
/// }
/// ```
pub const WgslTable = struct {
    entries: std.ArrayList(WgslEntry),

    pub const empty: WgslTable = .{ .entries = .empty };

    pub fn deinit(self: *WgslTable, gpa: Allocator) void {
        for (self.entries.items) |entry| {
            if (entry.deps.len > 0) {
                gpa.free(entry.deps);
            }
        }
        self.entries.deinit(gpa);
        self.* = undefined;
    }

    /// Add a WGSL module entry.
    /// Returns the assigned wgsl_id.
    /// Pre-condition: deps slice is caller-owned, will be duplicated.
    pub fn add(self: *WgslTable, gpa: Allocator, data_id: u16, deps: []const u16) !u16 {
        // Pre-conditions
        assert(self.entries.items.len < MAX_WGSL_MODULES);
        assert(deps.len <= MAX_WGSL_DEPS);

        const id: u16 = @intCast(self.entries.items.len);
        const deps_copy = if (deps.len > 0)
            try gpa.dupe(u16, deps)
        else
            &[_]u16{};
        errdefer if (deps.len > 0) gpa.free(deps_copy);

        try self.entries.append(gpa, .{ .data_id = data_id, .deps = deps_copy });

        // Post-condition: entry was added
        assert(self.entries.items.len == id + 1);

        return id;
    }

    /// Get entry by wgsl_id.
    pub fn get(self: *const WgslTable, wgsl_id: u16) ?WgslEntry {
        if (wgsl_id >= self.entries.items.len) return null;
        return self.entries.items[wgsl_id];
    }

    /// Number of entries.
    pub fn count(self: *const WgslTable) u16 {
        return @intCast(self.entries.items.len);
    }

    /// Serialize WGSL table to bytes.
    /// Format: count(varint) + entries[count]{ data_id(varint) + dep_count(varint) + deps[dep_count](varint) }
    ///
    /// Caller owns the returned bytes.
    pub fn serialize(self: *const WgslTable, gpa: Allocator) ![]u8 {
        const opcodes = @import("opcodes.zig");

        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(gpa);

        var buf: [4]u8 = undefined;

        // Write count
        const count_len = opcodes.encodeVarint(@intCast(self.entries.items.len), &buf);
        try result.appendSlice(gpa, buf[0..count_len]);

        // Write entries (bounded loop)
        for (self.entries.items, 0..) |entry, i| {
            if (i >= MAX_WGSL_MODULES) break;

            // data_id
            const data_len = opcodes.encodeVarint(entry.data_id, &buf);
            try result.appendSlice(gpa, buf[0..data_len]);

            // dep_count
            const dep_count_len = opcodes.encodeVarint(@intCast(entry.deps.len), &buf);
            try result.appendSlice(gpa, buf[0..dep_count_len]);

            // deps (bounded loop)
            for (entry.deps, 0..) |dep, j| {
                if (j >= MAX_WGSL_DEPS) break;
                const dep_len = opcodes.encodeVarint(dep, &buf);
                try result.appendSlice(gpa, buf[0..dep_len]);
            }
        }

        return result.toOwnedSlice(gpa);
    }
};

/// Deserialize WGSL table from bytes.
/// Every read is the length-tolerant `decode_varint_safe` (a varint lead at
/// EOF is `error.InvalidWgslTable`, not an assert) and every id is narrowed
/// through `wire_schema.narrowU16` (a u32 varint past u16 is the same error,
/// not an `@intCast` trap). The bytes come from a PNG off the network.
pub fn deserializeWgslTable(gpa: Allocator, data: []const u8) !WgslTable {
    const opcodes = @import("opcodes.zig");
    const wire = @import("wire_schema.zig");

    var table = WgslTable{ .entries = .empty };
    errdefer table.deinit(gpa);

    if (data.len == 0) return table;

    var pos: usize = 0;

    // Read count
    const count_result = opcodes.decode_varint_safe(data[pos..]);
    if (count_result.len == 0) return error.InvalidWgslTable;
    pos += count_result.len;
    const entry_count: u16 = wire.narrowU16(count_result.value) catch return error.InvalidWgslTable;

    // Pre-allocate entries
    try table.entries.ensureTotalCapacity(gpa, @min(entry_count, MAX_WGSL_MODULES));

    // Read entries (bounded loop)
    for (0..@min(entry_count, MAX_WGSL_MODULES)) |_| {
        // Check bounds before each varint read
        if (pos >= data.len) break;

        // data_id
        const data_id_result = opcodes.decode_varint_safe(data[pos..]);
        if (data_id_result.len == 0) return error.InvalidWgslTable;
        pos += data_id_result.len;
        const data_id: u16 = wire.narrowU16(data_id_result.value) catch return error.InvalidWgslTable;

        // dep_count - check bounds first
        if (pos >= data.len) {
            // Truncated: add entry with no deps
            table.entries.appendAssumeCapacity(.{ .data_id = data_id, .deps = &[_]u16{} });
            break;
        }
        const dep_count_result = opcodes.decode_varint_safe(data[pos..]);
        if (dep_count_result.len == 0) return error.InvalidWgslTable;
        pos += dep_count_result.len;
        const dep_count: u16 = wire.narrowU16(dep_count_result.value) catch return error.InvalidWgslTable;

        // deps
        var deps: []u16 = &[_]u16{};
        if (dep_count > 0 and dep_count <= MAX_WGSL_DEPS) {
            deps = try gpa.alloc(u16, dep_count);
            errdefer gpa.free(deps);
            for (0..dep_count) |i| {
                if (pos >= data.len) {
                    // Truncated deps - free and use empty
                    gpa.free(deps);
                    deps = &[_]u16{};
                    break;
                }
                const dep_result = opcodes.decode_varint_safe(data[pos..]);
                if (dep_result.len == 0) return error.InvalidWgslTable;
                pos += dep_result.len;
                deps[i] = wire.narrowU16(dep_result.value) catch return error.InvalidWgslTable;
            }
        }

        table.entries.appendAssumeCapacity(.{ .data_id = data_id, .deps = deps });
    }

    return table;
}

/// Complete PNGB module for execution.
pub const Module = struct {
    header: Header,
    /// Embedded WASM executor (empty if not embedded).
    executor: []const u8,
    bytecode: []const u8,
    strings: StringTable,
    data: DataSection,
    wgsl: WgslTable,
    uniforms: UniformTable,
    animation: AnimationTable,
    /// Authored device limits (empty unless the header's has_device_limits is
    /// set). Frontend-only channel — see limits_table.zig. (Arc-3 §5.3b)
    limits: LimitsTable,
    /// The additive host-only uniform identity block's byte span inside the
    /// uniform-table section, or null. No rows are decoded here:
    /// `parseIdentitySection` reads them on demand with the string table.
    /// (VGPU-05 Task 2b)
    identity: ?identity_section.Span,
    /// The additive host-only general layout block's span, after identity.
    /// `parseLayoutBlock` decodes it on demand. (VGPU-06 Task 3)
    layout: ?LayoutSpan,

    /// Check if this module has an embedded executor.
    pub fn hasEmbeddedExecutor(self: *const Module) bool {
        return self.executor.len > 0;
    }

    /// Get the plugin set for this module.
    pub fn plugins(self: *const Module) PluginSet {
        return self.header.plugins;
    }

    pub fn deinit(self: *Module, gpa: Allocator) void {
        if (self.executor.len > 0) {
            gpa.free(self.executor);
        }
        self.strings.deinit(gpa);
        self.data.deinit(gpa);
        self.wgsl.deinit(gpa);
        self.uniforms.deinit(gpa);
        self.animation.deinit(gpa);
        self.limits.deinit(gpa);
        self.* = undefined;
    }
};

/// Serialization options.
pub const SerializeOptions = struct {
    /// Executor WASM bytes to embed (empty = no embedded executor).
    executor: []const u8 = &.{},
    /// Plugin set (detected from DSL or explicitly set).
    plugins: PluginSet = .{},
    /// Authored device limits. Empty (the default) → no table, `has_device_limits`
    /// clear, byte-identical output. (Arc-3 §5.3b)
    limits: *const LimitsTable = &empty_limits_table,
    /// The author requested a premultiplied canvas (header flag bit 3). False
    /// (the default) → the IDL's `opaque`, byte-identical output.
    /// (docs/plans/spec/04, spec/09 D)
    canvas_alpha_premultiplied: bool = false,
    /// Rows for the additive host-only uniform identity block in the uniform
    /// table's tail (VGPU-05 Task 2b). Empty (the default) → no block, flag bit
    /// 8 clear, and the payload is byte-identical to pre-block output.
    /// `Builder.finalize` fills this from the builder's own rows; a direct
    /// `serializeWithOptions` caller opts in by supplying them.
    identity_rows: []const identity_section.RowInput = &.{},
    /// Raw identity-block bytes to append VERBATIM, for a re-serialization
    /// that already holds the compiler's serialized block (VGPU-05 Task 3b).
    /// `Module.identity` names the span; this option carries it without
    /// reconstructing rows, re-inferring reflection facts or scanning for
    /// `PNID`. Mutually exclusive with `identity_rows` — supplying both is an
    /// error, never silent precedence. Null (the default) → rows only.
    identity_raw: ?[]const u8 = null,
    /// Reflected binding trees for the additive host-only layout block, after
    /// the identity block (VGPU-06 Task 3). Empty (the default) → no block,
    /// flag bit 9 clear, and the payload is byte-identical to pre-block output.
    /// `Builder.finalize` fills this from the emitter's layout builder.
    layout_rows: []const layout_section.BindingInput = &.{},
    /// Raw layout-block bytes to append VERBATIM, for executor embedding or
    /// any other re-serialization that already holds the compiler's block.
    /// Mutually exclusive with `layout_rows`. Null (the default) → rows only.
    layout_raw: ?[]const u8 = null,
};

/// Serialize components to PNGB format (v0 — see `VERSION`).
///
/// Pre-conditions:
/// - All table pointers are valid
/// - If options.executor is non-empty, it contains valid WASM
///
/// Post-conditions:
/// - Returns valid PNGB v0 format
/// - Caller owns returned slice
///
/// Caller owns the returned bytes.
pub fn serialize(
    gpa: Allocator,
    bytecode: []const u8,
    strings: *const StringTable,
    data: *const DataSection,
    wgsl: *const WgslTable,
    uniforms: *const UniformTable,
    animation: *const AnimationTable,
) ![]u8 {
    return serializeWithOptions(gpa, bytecode, strings, data, wgsl, uniforms, animation, .{});
}

/// Serialized section data for assembly.
const SerializedSections = struct {
    string_bytes: []u8,
    data_bytes: []u8,
    wgsl_bytes: []u8,
    uniform_bytes: []u8,
    animation_bytes: []u8,
    /// Device-limits table bytes (empty slice when no limits authored). (§5.3b)
    limits_bytes: []u8,
    /// Additive host-only identity block bytes, already appended to
    /// `uniform_bytes` (empty when no rows). (VGPU-05 Task 2b)
    has_identity: bool,
    /// Additive host-only layout block in the uniform tail, after identity
    /// (empty when no rows/bindings). (VGPU-06 Task 3)
    has_layout: bool,

    fn deinit(self: *SerializedSections, gpa: Allocator) void {
        gpa.free(self.string_bytes);
        gpa.free(self.data_bytes);
        gpa.free(self.wgsl_bytes);
        gpa.free(self.uniform_bytes);
        gpa.free(self.animation_bytes);
        gpa.free(self.limits_bytes);
    }
};

/// Section offset calculations for header.
const SectionOffsets = struct {
    executor_offset: u32,
    string_table_offset: u32,
    data_section_offset: u32,
    wgsl_table_offset: u32,
    uniform_table_offset: u32,
    animation_table_offset: u32,
    /// Offset of the device-limits table (== animation end). Written into the
    /// header's `reserved` u24 only when limits are present. (§5.3b)
    limits_table_offset: u32,
    total_size: usize,
};

/// Serialize all tables to bytes.
/// Caller owns returned sections and must call deinit.
fn serializeAllSections(
    gpa: Allocator,
    strings: *const StringTable,
    data: *const DataSection,
    wgsl: *const WgslTable,
    uniforms: *const UniformTable,
    animation: *const AnimationTable,
    limits: *const LimitsTable,
    identity_rows: []const identity_section.RowInput,
    identity_raw: ?[]const u8,
    layout_rows: []const layout_section.BindingInput,
    layout_raw: ?[]const u8,
) !SerializedSections {
    // Pre-condition: all table pointers are valid (non-null)
    assert(@intFromPtr(strings) != 0);
    assert(@intFromPtr(data) != 0);

    // Two spellings of the same tail: one builds rows, the other carries the
    // compiler's exact bytes. Never let one silently win.
    if (identity_raw != null and identity_rows.len != 0) return error.ConflictingIdentityBlock;
    if (layout_raw != null and layout_rows.len != 0) return error.ConflictingLayoutBlock;

    const string_bytes = try strings.serialize(gpa);
    errdefer gpa.free(string_bytes);

    const data_bytes = try data.serialize(gpa);
    errdefer gpa.free(data_bytes);

    const wgsl_bytes = try wgsl.serialize(gpa);
    errdefer gpa.free(wgsl_bytes);

    // The uniform section is the legacy table followed by the identity block,
    // so the block lives in the tail where the legacy parser's cursor points.
    const uniform_legacy = try uniforms.serialize(gpa);
    defer gpa.free(uniform_legacy);
    const identity_owned = identity_raw == null;
    const identity_bytes: []const u8 = if (identity_raw) |raw|
        raw
    else
        try identity_section.serialize(gpa, identity_rows, strings);
    defer if (identity_owned) gpa.free(identity_bytes);
    const layout_owned = layout_raw == null;
    const layout_bytes: []const u8 = if (layout_raw) |raw|
        raw
    else
        try layout_section.serialize(gpa, layout_rows);
    defer if (layout_owned) gpa.free(layout_bytes);
    const uniform_bytes = try std.mem.concat(gpa, u8, &.{ uniform_legacy, identity_bytes, layout_bytes });
    errdefer gpa.free(uniform_bytes);

    const animation_bytes = try animation.serialize(gpa);
    errdefer gpa.free(animation_bytes);

    const limits_bytes = try limits.serialize(gpa);
    errdefer gpa.free(limits_bytes);

    // Post-condition: all sections serialized
    assert(string_bytes.len > 0 or strings.count() == 0);

    return .{
        .string_bytes = string_bytes,
        .data_bytes = data_bytes,
        .wgsl_bytes = wgsl_bytes,
        .uniform_bytes = uniform_bytes,
        .animation_bytes = animation_bytes,
        .limits_bytes = limits_bytes,
        .has_identity = identity_bytes.len > 0,
        .has_layout = layout_bytes.len > 0,
    };
}

/// Calculate section offsets for header. The header addresses sections in
/// u32, so a payload whose sections sum past 4 GiB cannot be described —
/// `error.PayloadTooLarge`, not an `@intCast` trap (the sum is kept in u64).
fn calculateSectionOffsets(
    bytecode_len: usize,
    executor_len: usize,
    sections: *const SerializedSections,
) error{PayloadTooLarge}!SectionOffsets {
    const has_executor = executor_len > 0;
    const executor_offset: u32 = if (has_executor) HEADER_SIZE else 0;
    const total: u64 = @as(u64, HEADER_SIZE) + executor_len + bytecode_len +
        sections.string_bytes.len + sections.data_bytes.len + sections.wgsl_bytes.len +
        sections.uniform_bytes.len + sections.animation_bytes.len + sections.limits_bytes.len;
    if (total > std.math.maxInt(u32)) return error.PayloadTooLarge;
    const bytecode_start: u32 = @intCast(HEADER_SIZE + executor_len);
    const string_table_offset: u32 = @intCast(bytecode_start + bytecode_len);
    const data_section_offset: u32 = @intCast(string_table_offset + sections.string_bytes.len);
    const wgsl_table_offset: u32 = @intCast(data_section_offset + sections.data_bytes.len);
    const uniform_table_offset: u32 = @intCast(wgsl_table_offset + sections.wgsl_bytes.len);
    const animation_table_offset: u32 = @intCast(uniform_table_offset + sections.uniform_bytes.len);
    // Limits table (if any) directly follows the animation table.
    const limits_table_offset: u32 = @intCast(animation_table_offset + sections.animation_bytes.len);

    const total_size = HEADER_SIZE + executor_len + bytecode_len +
        sections.string_bytes.len + sections.data_bytes.len +
        sections.wgsl_bytes.len + sections.uniform_bytes.len +
        sections.animation_bytes.len + sections.limits_bytes.len;

    // Post-condition: offsets are in ascending order
    assert(string_table_offset >= HEADER_SIZE);
    assert(data_section_offset >= string_table_offset);
    assert(limits_table_offset >= animation_table_offset);

    return .{
        .executor_offset = executor_offset,
        .string_table_offset = string_table_offset,
        .data_section_offset = data_section_offset,
        .wgsl_table_offset = wgsl_table_offset,
        .uniform_table_offset = uniform_table_offset,
        .animation_table_offset = animation_table_offset,
        .limits_table_offset = limits_table_offset,
        .total_size = total_size,
    };
}

/// Encode the 3 `reserved` header bytes: the little-endian device-limits offset
/// when limits are present, else {0,0,0} (preserving byte-identity + spare
/// capacity). Pre-condition: the offset fits u24 — the caller checks it first
/// and returns error.PayloadTooLarge otherwise. (Arc-3 §5.3b)
fn encodeReserved(has_limits: bool, limits_offset: u32) [3]u8 {
    if (!has_limits) return .{ 0, 0, 0 };
    assert(limits_offset <= 0xFFFFFF);
    var buf: [3]u8 = undefined;
    std.mem.writeInt(u24, &buf, @intCast(limits_offset), .little);
    return buf;
}

/// Whether the bytecode carries any of the four frame-program instructions
/// (plan §7.2's `has_guards`). Walked with the SHARED wire schema — the same
/// `skipParams` the scanner and both executors use — so the flag is derived
/// from the bytes themselves and every emission path sets it, whatever wrote
/// them. Unknown/reserved opcodes advance one byte (the opcode byte) and skip
/// nothing, the scanner's own parity, so the walk always terminates.
fn bytecodeHasFrameProgramOps(bc: []const u8) bool {
    const wire_schema = @import("wire_schema.zig");
    var pc: u32 = 0;
    while (pc < bc.len) {
        const op: @import("opcodes.zig").OpCode = @fromBackingInt(@intCast(bc[pc]));
        pc += 1;
        switch (op) {
            .define_control, .write_controls, .exec_if, .exec_skip => return true,
            else => {},
        }
        pc = wire_schema.skipParams(bc, pc, op);
    }
    return false;
}

/// Build PNGB header from offsets and options.
fn buildHeader(offsets: *const SectionOffsets, options: SerializeOptions, animation_bytes_len: usize, limits_bytes_len: usize, has_buffer_names: bool, has_control_names: bool, has_texture_names: bool, has_identity: bool, has_layout: bool, has_guards: bool) Header {
    // Pre-condition: offsets are valid
    assert(offsets.string_table_offset >= HEADER_SIZE);
    assert(offsets.total_size > HEADER_SIZE);

    const has_executor = options.executor.len > 0;
    const has_limits = limits_bytes_len > 0;

    return Header{
        .magic = MAGIC.*,
        // D6: an executor-less guarded payload is version 1 — the version a
        // runtime that predates the §9 handshake checks before anything else,
        // so it refuses the load instead of running guard instructions as
        // opcodes. With an executor embedded the guards run inside it, so the
        // payload stays v0 and every older viewer keeps working. `buildHeader`
        // is the single place a version is stamped: the embed path
        // re-serializes through here, which is what resets a guarded compile
        // back to 0 when the executor lands.
        .version = if (has_guards and !has_executor) VERSION_GUARDED else VERSION,
        .flags = .{
            .has_embedded_executor = has_executor,
            .has_animation_table = animation_bytes_len > 1, // Empty table is just count=0 (1 byte)
            .has_device_limits = has_limits,
            .canvas_alpha_premultiplied = options.canvas_alpha_premultiplied,
            .has_buffer_names = has_buffer_names,
            .has_control_names = has_control_names,
            .has_texture_names = has_texture_names,
            .has_uniform_identity = has_identity,
            .has_layout_block = has_layout,
            .has_guards = has_guards,
        },
        .plugins = options.plugins,
        .reserved = encodeReserved(has_limits, offsets.limits_table_offset),
        .executor_offset = offsets.executor_offset,
        .executor_length = @intCast(options.executor.len),
        .string_table_offset = offsets.string_table_offset,
        .data_section_offset = offsets.data_section_offset,
        .wgsl_table_offset = offsets.wgsl_table_offset,
        .uniform_table_offset = offsets.uniform_table_offset,
        .animation_table_offset = offsets.animation_table_offset,
    };
}

/// Write all sections to output buffer.
/// Returns final offset (should equal total_size).
fn writeSectionsToOutput(
    output: []u8,
    header: *const Header,
    bytecode: []const u8,
    sections: *const SerializedSections,
    executor: []const u8,
) usize {
    // Pre-condition: output buffer is large enough
    assert(output.len >= HEADER_SIZE);

    var offset: usize = 0;

    // Write header
    @memcpy(output[offset..][0..HEADER_SIZE], std.mem.asBytes(header));
    offset += HEADER_SIZE;

    // Write executor (if embedded)
    if (executor.len > 0) {
        @memcpy(output[offset..][0..executor.len], executor);
        offset += executor.len;
    }

    // Write bytecode
    @memcpy(output[offset..][0..bytecode.len], bytecode);
    offset += bytecode.len;

    // Write all table sections
    @memcpy(output[offset..][0..sections.string_bytes.len], sections.string_bytes);
    offset += sections.string_bytes.len;

    @memcpy(output[offset..][0..sections.data_bytes.len], sections.data_bytes);
    offset += sections.data_bytes.len;

    @memcpy(output[offset..][0..sections.wgsl_bytes.len], sections.wgsl_bytes);
    offset += sections.wgsl_bytes.len;

    @memcpy(output[offset..][0..sections.uniform_bytes.len], sections.uniform_bytes);
    offset += sections.uniform_bytes.len;

    @memcpy(output[offset..][0..sections.animation_bytes.len], sections.animation_bytes);
    offset += sections.animation_bytes.len;

    // Device-limits table (empty slice when no limits authored). (§5.3b)
    @memcpy(output[offset..][0..sections.limits_bytes.len], sections.limits_bytes);
    offset += sections.limits_bytes.len;

    // Post-condition: wrote to valid range
    assert(offset <= output.len);

    return offset;
}

/// Serialize components to PNGB format with options (v0).
///
/// Supports embedding executor WASM and setting plugin flags.
///
/// Pre-conditions:
/// - All table pointers are valid
/// - If options.executor is non-empty, it contains valid WASM
///
/// Post-conditions:
/// - Returns valid PNGB v0 format
/// - Caller owns returned slice
pub fn serializeWithOptions(
    gpa: Allocator,
    bytecode: []const u8,
    strings: *const StringTable,
    data: *const DataSection,
    wgsl: *const WgslTable,
    uniforms: *const UniformTable,
    animation: *const AnimationTable,
    options: SerializeOptions,
) ![]u8 {
    // Pre-condition: valid inputs
    assert(@intFromPtr(strings) != 0);

    // Serialize all tables
    var sections = try serializeAllSections(gpa, strings, data, wgsl, uniforms, animation, options.limits, options.identity_rows, options.identity_raw, options.layout_rows, options.layout_raw);
    defer sections.deinit(gpa);

    // Calculate offsets
    const offsets = try calculateSectionOffsets(bytecode.len, options.executor.len, &sections);

    // The limits offset is stored in the header's 3 `reserved` bytes (u24). A
    // payload large enough to push it past 16 MiB cannot address the table —
    // fail loud rather than truncate the offset. (PNG chunk walk caps at 16 MiB
    // anyway; only a ZIP-path payload could reach here.) (Arc-3 §5.3b)
    if (sections.limits_bytes.len > 0 and offsets.limits_table_offset > 0xFFFFFF) {
        return error.PayloadTooLarge;
    }

    // Build header
    const header = buildHeader(
        &offsets,
        options,
        sections.animation_bytes.len,
        sections.limits_bytes.len,
        uniforms.hasBufferNames(),
        uniforms.hasControlNames(),
        uniforms.hasTextureNames(),
        sections.has_identity,
        sections.has_layout,
        bytecodeHasFrameProgramOps(bytecode),
    );

    // Allocate output buffer
    const output = try gpa.alloc(u8, offsets.total_size);
    errdefer gpa.free(output);

    // Write all sections
    const final_offset = writeSectionsToOutput(output, &header, bytecode, &sections, options.executor);

    // Post-condition: wrote exactly total_size
    assert(final_offset == offsets.total_size);

    return output;
}

/// Validate header magic, version, and all section offsets.
/// Returns the parsed header on success.
fn validateHeaderAndOffsets(data: []const u8) !Header {
    // Pre-condition: minimum data length
    assert(data.len >= HEADER_SIZE);

    // Check magic
    if (!std.mem.eql(u8, data[0..4], MAGIC)) {
        return error.InvalidMagic;
    }

    // Check version — 0, and 1 for an executor-less guarded payload (D6)
    const version = std.mem.readInt(u16, data[4..6], .little);
    if (!versionSupported(version)) {
        return error.UnsupportedVersion;
    }

    // Parse header — BY VALUE. `data` is whatever the caller holds: an
    // allocator-aligned buffer internally, an arbitrary host pointer through
    // `native_api.createImpl`. A `@ptrCast(@alignCast(…))` view trapped on a
    // payload at an odd address; `bytesToValue` copies 40 bytes and never cares.
    const header: Header = std.mem.bytesToValue(Header, data[0..HEADER_SIZE]);
    try header.validate();

    // Compute where the bytecode starts (after the header and optional
    // executor). The executor occupies [executor_offset, executor_offset +
    // executor_length); its end is where the bytecode begins. Add in u64 so a
    // crafted executor_offset + executor_length near maxInt(u32) cannot WRAP to
    // a small in-bounds value — the deserialize path runs in Debug/ReleaseSafe
    // (traps on wrap) but tooling built ReleaseFast would silently wrap and slice
    // OOB. (Arc-3 §2.1)
    const bytecode_start: u64 = if (header.hasEmbeddedExecutor()) blk: {
        if (header.executor_offset < HEADER_SIZE) return error.InvalidOffset;
        break :blk @as(u64, header.executor_offset) + @as(u64, header.executor_length);
    } else HEADER_SIZE;

    // Every section boundary must sit in ASCENDING order and stay within the
    // buffer. The old code only checked each offset <= data.len individually;
    // a reversed pair (e.g. data_section_offset < string_table_offset) still
    // passed, then sliced data[start..end] with start > end downstream → panic
    // (safe) / UB (ReleaseFast), and bytecode_start > string_table_offset
    // underflowed string_table_offset - bytecode_start into a huge bytecode_len.
    // Chaining the comparisons proves every boundary is ordered and <= data.len
    // (the serializer emits them non-decreasing; equal = an empty section, so
    // reject only a strict decrease). (Arc-3 §2.1)
    // When bit 2 (has_device_limits) is set, the limits table sits between the
    // animation table and EOF; its offset (u24 in `reserved`) must be ordered in
    // the chain too. When the bit is CLEAR, `reserved` is DON'T-CARE (spare
    // capacity) and is not read. (Arc-3 §5.3b)
    var boundaries_buf: [8]u64 = undefined;
    var n: usize = 0;
    boundaries_buf[n] = bytecode_start;
    n += 1;
    boundaries_buf[n] = header.string_table_offset;
    n += 1;
    boundaries_buf[n] = header.data_section_offset;
    n += 1;
    boundaries_buf[n] = header.wgsl_table_offset;
    n += 1;
    boundaries_buf[n] = header.uniform_table_offset;
    n += 1;
    boundaries_buf[n] = header.animation_table_offset;
    n += 1;
    if (header.hasDeviceLimits()) {
        boundaries_buf[n] = header.limitsTableOffset();
        n += 1;
    }
    boundaries_buf[n] = data.len;
    n += 1;
    var prev: u64 = HEADER_SIZE;
    for (boundaries_buf[0..n]) |off| {
        if (off < prev) return error.InvalidOffset;
        prev = off;
    }

    // Post-condition: header is valid and all sections are ordered + bounded
    assert(std.mem.eql(u8, &header.magic, MAGIC));
    assert(header.string_table_offset <= data.len);

    return header;
}

/// The additive uniform identity block's declared span and header facts.
pub const IdentitySpan = struct {
    offset: u32,
    length: u32,
    version: u8,
    row_count: u16,
};

/// The additive general layout block's declared span and header facts.
pub const LayoutSpan = struct {
    offset: u32,
    length: u32,
    version: u8,
    type_count: u16,
    leaf_count: u16,
    binding_count: u16,
};

/// A no-copy view of a PNGB: the validated header plus the optional identity
/// block's location. `deserialize` uses it; hosts that only want the identity
/// block can call this without allocating or deserializing tables.
pub const Parsed = struct {
    header: Header,
    /// Null when the header flag is clear (an old payload). When set, the
    /// span's offset/length are structurally valid and inside the uniform
    /// section; the block's own magic/version/rows are validated by
    /// `parseIdentitySection` (a bad magic there is a typed error, not a
    /// missing block — flag bit 8 is what makes the absence unambiguous).
    identity: ?IdentitySpan,
    /// Null when flag bit 9 is clear (an old payload). When set, the span is
    /// structurally valid and inside the uniform section; the block's own
    /// magic/version/tables are validated by `parseLayoutBlock` (a bad magic
    /// there is a typed error, not a missing block).
    layout: ?LayoutSpan,
};

/// Locate the identity block without copying. The header flag is the source of
/// truth: clear → no block. When set, the block starts at the cursor the
/// legacy uniform parser has after its last known block — never by scanning
/// for the magic (which a hostile name or shader blob could forge earlier).
pub fn parse(data: []const u8) !Parsed {
    if (data.len < HEADER_SIZE) return error.InvalidFormat;
    const header = try validateHeaderAndOffsets(data);

    var identity: ?IdentitySpan = null;
    var layout: ?LayoutSpan = null;
    if (header.flags.has_uniform_identity or header.flags.has_layout_block) {
        const uniform_start: usize = header.uniform_table_offset;
        const uniform_end: usize = header.animation_table_offset;
        if (uniform_end < uniform_start or uniform_end > data.len) return error.InvalidOffset;
        const cursor = uniform_table_mod.identityCursor(
            data[uniform_start..uniform_end],
            header.flags.has_buffer_names,
            header.flags.has_control_names,
            header.flags.has_texture_names,
        ) catch return error.InvalidIdentitySection;
        if (header.flags.has_uniform_identity) {
            const start = uniform_start + cursor;
            if (start + identity_section.HEADER_SIZE > uniform_end) return error.InvalidIdentitySection;
            const version = data[start + 4];
            const row_count = std.mem.readInt(u16, data[start + 6 ..][0..2], .little);
            const length = std.mem.readInt(u32, data[start + 8 ..][0..4], .little);
            if (length < identity_section.HEADER_SIZE) return error.InvalidIdentityLength;
            if (@as(u64, start) + @as(u64, length) > uniform_end) return error.InvalidIdentityLength;
            identity = .{
                .offset = @intCast(start),
                .length = length,
                .version = version,
                .row_count = row_count,
            };
        }
        if (header.flags.has_layout_block) {
            const start: usize = if (identity) |span|
                @as(usize, span.offset) + span.length
            else
                uniform_start + cursor;
            if (start + layout_section.HEADER_SIZE > uniform_end) return error.InvalidLayoutSection;
            const version = data[start + 4];
            const type_count = std.mem.readInt(u16, data[start + 6 ..][0..2], .little);
            const leaf_count = std.mem.readInt(u16, data[start + 8 ..][0..2], .little);
            const binding_count = std.mem.readInt(u16, data[start + 10 ..][0..2], .little);
            const length = std.mem.readInt(u32, data[start + 12 ..][0..4], .little);
            if (length < layout_section.HEADER_SIZE) return error.InvalidLayoutLength;
            if (@as(u64, start) + @as(u64, length) > uniform_end) return error.InvalidLayoutLength;
            layout = .{
                .offset = @intCast(start),
                .length = length,
                .version = version,
                .type_count = type_count,
                .leaf_count = leaf_count,
                .binding_count = binding_count,
            };
        }
    }
    return .{ .header = header, .identity = identity, .layout = layout };
}

/// Decode the layout block's typed tables. `span` comes from `format.parse`.
/// The returned names borrow `data`; the caller frees only the tables.
pub fn parseLayoutBlock(
    gpa: Allocator,
    data: []const u8,
    span: LayoutSpan,
) !layout_section.Block {
    if (@as(u64, span.offset) + span.length > data.len) return error.InvalidLayoutLength;
    return layout_section.parse(gpa, data[span.offset..][0..span.length]);
}

/// Decode the identity block's rows. `span` comes from `format.parse`; names
/// resolve through the payload's main string table. The returned views borrow
/// `data` and `strings`; the caller frees only the array.
pub fn parseIdentitySection(
    gpa: Allocator,
    data: []const u8,
    span: IdentitySpan,
    strings: *const StringTable,
) ![]identity_section.RowView {
    if (@as(u64, span.offset) + span.length > data.len) return error.InvalidIdentityLength;
    return identity_section.parse(gpa, data[span.offset..][0..span.length], strings);
}

/// Extract executor and bytecode slices from data.
/// Returns executor (owned, caller must free) and bytecode (slice into data).
fn extractExecutorAndBytecode(
    gpa: Allocator,
    data: []const u8,
    header: *const Header,
) !struct { executor: []const u8, bytecode: []const u8 } {
    // Pre-condition: header is valid
    assert(std.mem.eql(u8, &header.magic, MAGIC));

    // Extract executor if present
    var executor: []const u8 = &.{};
    if (header.hasEmbeddedExecutor()) {
        if (header.executor_offset + header.executor_length > data.len) {
            return error.InvalidOffset;
        }
        executor = try gpa.dupe(u8, data[header.executor_offset..][0..header.executor_length]);
    }

    // Calculate bytecode bounds
    const bytecode_start: usize = if (header.hasEmbeddedExecutor())
        header.executor_offset + header.executor_length
    else
        HEADER_SIZE;
    const bytecode_len = header.string_table_offset - bytecode_start;
    const bytecode = data[bytecode_start..][0..bytecode_len];

    // Post-condition: bytecode is within data bounds
    assert(bytecode_start + bytecode_len <= data.len);

    return .{ .executor = executor, .bytecode = bytecode };
}

/// Deserialized tables result.
const DeserializedTables = struct {
    strings: StringTable,
    data_section: DataSection,
    wgsl: WgslTable,
    uniforms: UniformTable,
    animation: AnimationTable,
    limits: LimitsTable,
};

/// Deserialize all tables from data using header offsets.
fn deserializeAllTables(gpa: Allocator, data: []const u8, header: *const Header) !DeserializedTables {
    // Pre-condition: header offsets are valid
    assert(header.string_table_offset <= data.len);
    assert(header.data_section_offset <= data.len);

    // Deserialize string table
    const string_data = data[header.string_table_offset..header.data_section_offset];
    const strings = try @import("string_table.zig").deserialize(gpa, string_data);
    errdefer {
        var s = strings;
        s.deinit(gpa);
    }

    // Deserialize data section
    const data_section_data = data[header.data_section_offset..header.wgsl_table_offset];
    const data_section = try @import("data_section.zig").deserialize(gpa, data_section_data);
    errdefer {
        var ds = data_section;
        ds.deinit(gpa);
    }

    // Deserialize WGSL table
    const wgsl_data = data[header.wgsl_table_offset..header.uniform_table_offset];
    const wgsl = try deserializeWgslTable(gpa, wgsl_data);
    errdefer {
        var w = wgsl;
        w.deinit(gpa);
    }

    // Deserialize uniform table
    const uniform_data = data[header.uniform_table_offset..header.animation_table_offset];
    const uniforms = try uniform_table_mod.deserialize(gpa, uniform_data, header.flags.has_buffer_names, header.flags.has_control_names, header.flags.has_texture_names);
    errdefer {
        var u = uniforms;
        u.deinit(gpa);
    }

    // Deserialize animation table. When a device-limits table follows it, the
    // animation section ends at the limits offset; otherwise it ends at EOF.
    // (validateHeaderAndOffsets proved animation_table_offset <= limits_offset
    // <= data.len when the flag is set.) (Arc-3 §5.3b)
    const animation_end: usize = if (header.hasDeviceLimits())
        header.limitsTableOffset()
    else
        data.len;
    const animation_data = data[header.animation_table_offset..animation_end];
    const animation = try animation_table_mod.deserialize(gpa, animation_data);
    errdefer {
        var a = animation;
        a.deinit(gpa);
    }

    // Deserialize device-limits table (frontend-only; empty when the flag is
    // clear). Blind old executors never reach here — they slice animation
    // open-ended and its content-driven parser tolerates the trailing bytes.
    const limits_data: []const u8 = if (header.hasDeviceLimits())
        data[header.limitsTableOffset()..]
    else
        &.{};
    const limits = try limits_table_mod.deserialize(gpa, limits_data);

    // Post-condition: all tables deserialized
    assert(@intFromPtr(&strings) != 0);

    return .{
        .strings = strings,
        .data_section = data_section,
        .wgsl = wgsl,
        .uniforms = uniforms,
        .animation = animation,
        .limits = limits,
    };
}

/// Deserialize PNGB format to module (v0 only).
///
/// Pre-conditions:
/// - data contains valid PNGB v0 format
/// - data.len >= HEADER_SIZE
///
/// Post-conditions:
/// - Returns valid Module
/// - Caller owns executor slice (if present)
/// - Bytecode slice references input data
///
/// Note: The returned module references the input data - caller must ensure data outlives module.
pub fn deserialize(gpa: Allocator, data: []const u8) !Module {
    // Pre-condition: at least header present
    if (data.len < HEADER_SIZE) return error.InvalidFormat;

    // Validate header and locate the optional host-only identity block
    // without copying it (VGPU-05 Task 2b).
    const parsed = try parse(data);
    const header = parsed.header;

    // Extract executor and bytecode
    const extracted = try extractExecutorAndBytecode(gpa, data, &header);
    errdefer if (extracted.executor.len > 0) gpa.free(extracted.executor);

    // Deserialize all tables
    const tables = try deserializeAllTables(gpa, data, &header);

    // Post-condition: valid module constructed
    assert(std.mem.eql(u8, &header.magic, MAGIC));

    return Module{
        .header = header,
        .executor = extracted.executor,
        .bytecode = extracted.bytecode,
        .strings = tables.strings,
        .data = tables.data_section,
        .wgsl = tables.wgsl,
        .uniforms = tables.uniforms,
        .animation = tables.animation,
        .limits = tables.limits,
        .identity = if (parsed.identity) |span| .{ .offset = span.offset, .length = span.length } else null,
        .layout = parsed.layout,
    };
}

// ============================================================================
// Builder: High-level interface for constructing PNGB modules
// ============================================================================

/// Builder for constructing PNGB modules.
pub const Builder = struct {
    const Self = @This();

    strings: StringTable,
    data: DataSection,
    wgsl_table: WgslTable,
    uniform_table: UniformTable,
    animation_table: AnimationTable,
    limits_table: LimitsTable,
    /// Wire rows for the additive host-only identity block in the uniform
    /// table's tail (VGPU-05 Task 2b). Filled by the emitter in the same walk
    /// that builds the compile-time identity table, AFTER every legacy name is
    /// interned; `finalize` serializes them (empty → no block). Rows hold main
    /// string ids, so there is no name copy here.
    identity: ?identity_section.Builder,
    /// Reflected binding trees for the additive layout block (VGPU-06 Task 3).
    /// Borrowed from the emitter's layout builder; this builder never owns
    /// them. Empty → no block, flag bit 9 clear.
    layout_bindings: []const layout_section.BindingInput,
    emitter: Emitter,
    /// Header flag bit 3: the author requested a premultiplied canvas. Set by
    /// the frontend (`(canvas :alpha-mode premultiplied)`); folded into the
    /// header by `finalizeWithOptions` like the limits table.
    /// (docs/plans/spec/04, spec/09 D)
    canvas_alpha_premultiplied: bool,

    pub fn init() Self {
        return .{
            .strings = .empty,
            .data = .empty,
            .wgsl_table = .empty,
            .uniform_table = .empty,
            .animation_table = .empty,
            .limits_table = .empty,
            .identity = null,
            .layout_bindings = &.{},
            .emitter = .empty,
            .canvas_alpha_premultiplied = false,
        };
    }

    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.strings.deinit(gpa);
        self.data.deinit(gpa);
        self.wgsl_table.deinit(gpa);
        self.uniform_table.deinit(gpa);
        self.animation_table.deinit(gpa);
        self.limits_table.deinit(gpa);
        if (self.identity) |*id| id.deinit(gpa);
        self.emitter.deinit(gpa);
        self.* = undefined;
    }

    /// Intern a string and return its ID.
    pub fn internString(self: *Self, gpa: Allocator, str: []const u8) !@import("string_table.zig").StringId {
        return self.strings.intern(gpa, str);
    }

    /// Add data and return its ID.
    pub fn addData(self: *Self, gpa: Allocator, data: []const u8) !@import("data_section.zig").DataId {
        return self.data.add(gpa, data);
    }

    /// Get the size of a data entry by ID.
    pub fn getDataSize(self: *const Self, data_id: u16) u32 {
        const blob = self.data.blobs.items[data_id];
        return @intCast(blob.len);
    }

    /// Get the emitter for bytecode generation.
    pub fn getEmitter(self: *Self) *Emitter {
        return &self.emitter;
    }

    /// Add a WGSL module entry and return its ID.
    /// Pre-condition: data_id must be a valid ID in the data section.
    pub fn addWgsl(self: *Self, gpa: Allocator, data_id: u16, deps: []const u16) !u16 {
        return self.wgsl_table.add(gpa, data_id, deps);
    }

    /// Add a uniform binding with fields to the uniform table.
    pub fn addUniformBinding(
        self: *Self,
        gpa: Allocator,
        buffer_id: u16,
        name_string_id: u16,
        group: u8,
        binding_index: u8,
        fields: []const uniform_table_mod.UniformField,
    ) !void {
        return self.uniform_table.addBinding(gpa, buffer_id, name_string_id, group, binding_index, fields);
    }

    /// Get uniform table for direct manipulation.
    pub fn getUniformTable(self: *Self) *UniformTable {
        return &self.uniform_table;
    }

    /// Name a buffer for host writes by its SJON name (already interned).
    /// The header's `has_buffer_names` follows from the table being non-empty.
    pub fn addBufferName(self: *Self, gpa: Allocator, buffer_id: u16, name_string_id: u16, pool: u8, frame_written: bool) !void {
        return self.uniform_table.addBufferName(gpa, buffer_id, name_string_id, pool, frame_written);
    }

    /// Name one declared control for the control-name block (already
    /// interned, in slot order — the compiler's declaration order). The
    /// header's `has_control_names` follows from the table being non-empty.
    pub fn addControlName(self: *Self, gpa: Allocator, name_string_id: u16) !void {
        return self.uniform_table.addControlName(gpa, name_string_id);
    }

    /// Name a texture for host writes/reflection by its SJON name (already
    /// interned), in base-id order. The header's `has_texture_names` follows
    /// from the table being non-empty.
    pub fn addTextureName(self: *Self, gpa: Allocator, texture_id: u16, name_string_id: u16, pool: u8, frame_written: bool) !void {
        return self.uniform_table.addTextureName(gpa, texture_id, name_string_id, pool, frame_written);
    }

    /// Append one row to the additive host-only identity block. Rows carry
    /// main-string ids; the builder copies the scalar row, and `serialize`
    /// resolves the names. Empty rows → no block and header flag bit 8 stays
    /// clear, so a document with no reflected uniforms is byte-identical to
    /// pre-block output. (VGPU-05 Task 2b)
    pub fn addIdentityRow(self: *Self, gpa: Allocator, input: identity_section.RowInput) !void {
        if (self.identity == null) self.identity = identity_section.Builder.init(gpa);
        try self.identity.?.addRow(gpa, input);
    }

    /// Drop every queued identity row (a re-walk or a reload). Keeps the
    /// capacity, so the emitter's one-shot population pays nothing twice.
    pub fn clearIdentityRows(self: *Self) void {
        if (self.identity) |*id| id.clear();
    }

    fn identityRows(self: *const Self) []const identity_section.RowInput {
        if (self.identity) |*id| return id.rowsSlice();
        return &.{};
    }

    /// Point the builder at the emitter's reflected binding trees. The slices
    /// are borrowed and must outlive `finalize`.
    pub fn setLayoutBindings(self: *Self, bindings: []const layout_section.BindingInput) void {
        self.layout_bindings = bindings;
    }

    /// Get animation table for direct manipulation.
    pub fn getAnimationTable(self: *Self) *AnimationTable {
        return &self.animation_table;
    }

    /// Add an authored device limit (WebGPU camelCase name already interned).
    /// Fed into `requiredLimits` at device creation by the frontend. (§5.3b)
    pub fn addDeviceLimit(self: *Self, gpa: Allocator, name_string_id: u16, value: u64) !void {
        return self.limits_table.add(gpa, name_string_id, value);
    }

    /// Get limits table for direct manipulation.
    pub fn getLimitsTable(self: *Self) *LimitsTable {
        return &self.limits_table;
    }

    /// Finalize and serialize to PNGB format.
    ///
    /// Caller owns the returned bytes.
    pub fn finalize(self: *Self, gpa: Allocator) ![]u8 {
        return self.finalizeWithOptions(gpa, .{});
    }

    /// Finalize and serialize to PNGB format with options.
    /// Supports embedding executor WASM and setting plugin flags. The builder's
    /// own limits table and canvas flag are always used (callers set
    /// executor/plugins only).
    ///
    /// Caller owns the returned bytes.
    pub fn finalizeWithOptions(self: *Self, gpa: Allocator, options: SerializeOptions) ![]u8 {
        var opts = options;
        opts.limits = &self.limits_table;
        opts.canvas_alpha_premultiplied = self.canvas_alpha_premultiplied;
        opts.identity_rows = self.identityRows();
        if (self.layout_bindings.len > 0) opts.layout_rows = self.layout_bindings;
        return serializeWithOptions(
            gpa,
            self.emitter.bytecode(),
            &self.strings,
            &self.data,
            &self.wgsl_table,
            &self.uniform_table,
            &self.animation_table,
            opts,
        );
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

/// A minimal reflected binding tree for the format-level layout-block tests.
fn testLayoutBindings(arena: Allocator) ![]layout_section.BindingInput {
    const f32_node = try arena.create(layout_section.NodeInput);
    f32_node.* = .{
        .kind = .scalar,
        .type_name = "f32",
        .size = 4,
        .alignment = 4,
        .scalar_kind = .f32,
    };
    const members = try arena.alloc(layout_section.MemberInput, 1);
    members[0] = .{ .name = "x", .offset = 0, .node = f32_node };
    const root = try arena.create(layout_section.NodeInput);
    root.* = .{
        .kind = .@"struct",
        .type_name = "U",
        .size = 4,
        .alignment = 4,
        .members = members,
    };
    const bindings = try arena.alloc(layout_section.BindingInput, 1);
    bindings[0] = .{
        .module = "main",
        .variable = "u",
        .group = 0,
        .binding = 0,
        .address_space = .uniform,
        .root = root,
    };
    return bindings;
}

// Arc-3 §2.1 — hostile header offsets. The serializer emits section offsets
// non-decreasing; these craft a valid module then corrupt the header to prove
// deserialize rejects reversed / out-of-range / overflowing offsets with a
// clean error instead of slicing OOB (panic in safe mode, UB in ReleaseFast).
fn buildSimpleModuleBytes() ![]u8 {
    var builder = Builder.init();
    defer builder.deinit(testing.allocator);
    const name_id = try builder.internString(testing.allocator, "f");
    const shader_id = try builder.addData(testing.allocator, "@vertex fn vs() {}");
    const emitter = builder.getEmitter();
    try emitter.createShaderModule(testing.allocator, 0, shader_id.toInt());
    try emitter.defineFrame(testing.allocator, 0, name_id.toInt());
    try emitter.endFrame(testing.allocator);
    return builder.finalize(testing.allocator);
}

// ── Device limits table (Arc-3 §5.3b) ───────────────────────────────────────

/// Build a minimal one-shader module. `add_limits` toggles the limits table so
/// the byte-identity test can compare with/without on an otherwise identical
/// build.
fn buildLimitsFixture(gpa: Allocator, add_limits: bool) ![]u8 {
    var builder = Builder.init();
    defer builder.deinit(gpa);

    const frame_name = try builder.internString(gpa, "main");
    // Intern the WebGPU camelCase limit names so the entries reference the
    // string table (the "zero JS name map" design).
    const wg_x = try builder.internString(gpa, "maxComputeWorkgroupSizeX");
    const buf_sz = try builder.internString(gpa, "maxBufferSize");
    const shader_data = try builder.addData(gpa, "@vertex fn vs() {}");

    const emitter = builder.getEmitter();
    try emitter.createShaderModule(gpa, 0, shader_data.toInt());
    try emitter.defineFrame(gpa, 0, frame_name.toInt());
    try emitter.endFrame(gpa);

    if (add_limits) {
        try builder.addDeviceLimit(gpa, @intCast(@backingInt(wg_x)), 512);
        // A value beyond u32 — proves the u64 channel end to end.
        try builder.addDeviceLimit(gpa, @intCast(@backingInt(buf_sz)), 0x2_0000_0000);
    }

    return builder.finalize(gpa);
}

// ── Buffer-name block (docs/plans/public-write-buffer.md D2) ─────────────────

/// A one-shader module with two named buffers, or none — the with/without
/// pair the byte-identity test compares.
fn buildBufferNamesFixture(gpa: Allocator, add_names: bool) ![]u8 {
    var builder = Builder.init();
    defer builder.deinit(gpa);

    const frame_name = try builder.internString(gpa, "main");
    const shader_data = try builder.addData(gpa, "@vertex fn vs() {}");
    const emitter = builder.getEmitter();
    try emitter.createShaderModule(gpa, 0, shader_data.toInt());
    try emitter.createBuffer(gpa, 0, 16384, .{ .storage = true });
    try emitter.createBuffer(gpa, 1, 16, .{ .uniform = true, .copy_dst = true });
    try emitter.defineFrame(gpa, 0, frame_name.toInt());
    try emitter.endFrame(gpa);

    if (add_names) {
        const particles = try builder.internString(gpa, "particles");
        const uniforms = try builder.internString(gpa, "uniforms");
        try builder.addBufferName(gpa, 0, particles.toInt(), 1, false);
        try builder.addBufferName(gpa, 1, uniforms.toInt(), 1, true);
    }
    return builder.finalize(gpa);
}

// ── Texture-name block (plan 04 D14) ────────────────────────────────────────

/// A payload whose uniform section carries all three name blocks in their
/// contract order: buffer names, control names, then texture names.
fn buildTextureNamesFixture(gpa: Allocator, add_names: bool) ![]u8 {
    var builder = Builder.init();
    defer builder.deinit(gpa);

    const frame_name = try builder.internString(gpa, "main");
    const em = builder.getEmitter();
    try em.createBuffer(gpa, 0, 16, .{ .copy_dst = true });
    try em.defineFrame(gpa, 0, frame_name.toInt());
    try em.endFrame(gpa);

    if (add_names) {
        const buf = try builder.internString(gpa, "hist");
        try builder.addBufferName(gpa, 0, buf.toInt(), 2, false);
        const control = try builder.internString(gpa, "scene");
        try builder.addControlName(gpa, control.toInt());
        const albedo = try builder.internString(gpa, "albedo");
        const normals = try builder.internString(gpa, "normals");
        try builder.addTextureName(gpa, 0, albedo.toInt(), 1, false);
        try builder.addTextureName(gpa, 1, normals.toInt(), 3, true);
    }
    return builder.finalize(gpa);
}

// ── Control-name block + has_guards (plan frame-program §7.2) ────────────────

/// A payload whose bytecode declares one control (the emitter primitive, so
/// this test pins the FLAG, not the compiler): has_guards must follow the
/// emitted ops, whatever wrote them.
fn buildControlsFixture(gpa: Allocator, with_control: bool) ![]u8 {
    var builder = Builder.init();
    defer builder.deinit(gpa);
    const em = builder.getEmitter();
    if (with_control) try em.emitDefineControl(gpa, 0.25);
    const frame_name = try builder.internString(gpa, "f");
    try em.defineFrame(gpa, 0, frame_name.toInt());
    try em.endFrame(gpa);
    if (with_control) {
        const scene = try builder.internString(gpa, "scene");
        try builder.addControlName(gpa, scene.toInt());
    }
    return builder.finalize(gpa);
}

// ── PNGB version 1: an executor-less guarded payload (plan frame-program D6) ─

// The D6 marking rule, asserted on the bytes a writer produces: a payload
// WITHOUT an executor whose `has_guards` bit is set carries version 1 — the
// only signal a runtime that predates the §9 handshake obeys (it throws
// "Unsupported PNGB version" instead of rendering garbage). The same
// document WITH an embedded executor stays version 0, so an old viewer keeps
// rendering a guarded PNG (its time guards work; its controls sit at their
// defaults). An unguarded payload stays version 0 in both modes, byte-for-byte.

// Every reader of the version field accepts 0 and 1 (D6's cost: "every
// reader of that field learning to accept 1"). A reader that still refuses 1
// is the bug this marking exists to prevent. 2 and up stay refused.
