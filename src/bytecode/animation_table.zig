//! Animation Table for PNGB Format
//!
//! Stores animation metadata for runtime scene/timeline management.
//! This enables automatic scene transitions during playback.
//!
//! ## Format (serialized)
//!
//! ```
//! flags: u8 (bit 0: has_animation, bit 1: loop)
//! If has_animation:
//!   name_string_id: varint
//!   duration_ms: u32 (milliseconds, fixed-point for precision)
//!   end_behavior: u8 (0=hold, 1=stop, 2=restart)
//!   scene_count: varint
//!   scenes: [scene_count] {
//!     id_string_id: varint
//!     frame_string_id: varint
//!     start_ms: u32
//!     end_ms: u32
//!   }
//! ```
//!
//! ## Invariants
//!
//! - At most one animation per module
//! - Scene start times must be < end times
//! - Scenes should not overlap (not enforced, but recommended)

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const opcodes = @import("opcodes.zig");
const wire = @import("wire_schema.zig");

/// Maximum scenes per animation.
const MAX_SCENES: u16 = 256;

/// End behavior when animation completes.
pub const EndBehavior = enum(u8) {
    hold = 0, // Keep last frame
    stop = 1, // Stop playback
    restart = 2, // Loop back to start
};

/// Scene within an animation timeline.
pub const Scene = struct {
    /// Scene identifier (string table ID).
    id_string_id: u16,
    /// Frame name reference (string table ID).
    frame_string_id: u16,
    /// Start time in milliseconds.
    start_ms: u32,
    /// End time in milliseconds.
    end_ms: u32,

    /// Get duration in milliseconds.
    pub fn durationMs(self: Scene) u32 {
        return self.end_ms - self.start_ms;
    }
};

/// Animation metadata.
pub const AnimationInfo = struct {
    /// Animation name (string table ID).
    name_string_id: u16,
    /// Total duration in milliseconds.
    duration_ms: u32,
    /// Whether animation loops.
    loop: bool,
    /// Behavior when animation ends.
    end_behavior: EndBehavior,
    /// Scenes in the timeline.
    scenes: []const Scene,
};

/// Animation table for a module.
pub const AnimationTable = struct {
    /// Animation info if present.
    info: ?AnimationInfo,
    /// Owned scenes array (for deserialized data).
    owned_scenes: ?[]Scene,

    pub const empty: AnimationTable = .{
        .info = null,
        .owned_scenes = null,
    };

    pub fn deinit(self: *AnimationTable, gpa: Allocator) void {
        if (self.owned_scenes) |scenes| {
            gpa.free(scenes);
        }
        self.* = undefined;
    }

    /// Check if animation is defined.
    pub fn hasAnimation(self: *const AnimationTable) bool {
        return self.info != null;
    }

    /// Get scene count.
    pub fn sceneCount(self: *const AnimationTable) u16 {
        const info = self.info orelse return 0;
        return @intCast(info.scenes.len);
    }

    /// Get scene by index.
    pub fn getScene(self: *const AnimationTable, index: u16) ?Scene {
        const info = self.info orelse return null;
        if (index >= info.scenes.len) return null;
        return info.scenes[index];
    }

    /// Find scene at a given time (in milliseconds).
    /// Returns scene index or null if time is past all scenes.
    pub fn findSceneAtTime(self: *const AnimationTable, time_ms: u32) ?u16 {
        const info = self.info orelse return null;
        const idx = findSceneAtTimeStatic(info, time_ms) orelse return null;
        return @intCast(idx);
    }

    /// Static version for use without AnimationTable wrapper.
    /// Returns scene index or null if time is past all scenes.
    pub fn findSceneAtTimeStatic(info: AnimationInfo, time_ms: u32) ?u32 {
        for (info.scenes, 0..) |scene, i| {
            if (time_ms >= scene.start_ms and time_ms < scene.end_ms) {
                return @intCast(i);
            }
        }

        // If past all scenes, return last scene if hold behavior
        if (info.end_behavior == .hold and info.scenes.len > 0) {
            return @intCast(info.scenes.len - 1);
        }

        return null;
    }

    /// Serialize to bytes.
    ///
    /// Caller owns the returned bytes.
    pub fn serialize(self: *const AnimationTable, gpa: Allocator) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(gpa);

        var buf: [4]u8 = undefined;

        const info = self.info orelse {
            // No animation - just write flags byte with bit 0 = 0
            try result.append(gpa, 0);
            return result.toOwnedSlice(gpa);
        };

        // Flags: bit 0 = has_animation, bit 1 = loop
        var flags: u8 = 1; // has_animation
        if (info.loop) flags |= 2;
        try result.append(gpa, flags);

        // name_string_id
        const name_len = opcodes.encodeVarint(info.name_string_id, &buf);
        try result.appendSlice(gpa, buf[0..name_len]);

        // duration_ms (fixed u32)
        try result.appendSlice(gpa, std.mem.asBytes(&info.duration_ms));

        // end_behavior
        try result.append(gpa, @intFromEnum(info.end_behavior));

        // scene_count
        const count_len = opcodes.encodeVarint(@intCast(info.scenes.len), &buf);
        try result.appendSlice(gpa, buf[0..count_len]);

        // scenes (bounded loop)
        for (info.scenes, 0..) |scene, i| {
            if (i >= MAX_SCENES) break;

            // id_string_id
            const id_len = opcodes.encodeVarint(scene.id_string_id, &buf);
            try result.appendSlice(gpa, buf[0..id_len]);

            // frame_string_id
            const frame_len = opcodes.encodeVarint(scene.frame_string_id, &buf);
            try result.appendSlice(gpa, buf[0..frame_len]);

            // start_ms (fixed u32)
            try result.appendSlice(gpa, std.mem.asBytes(&scene.start_ms));

            // end_ms (fixed u32)
            try result.appendSlice(gpa, std.mem.asBytes(&scene.end_ms));
        }

        return result.toOwnedSlice(gpa);
    }
};

/// The exact number of bytes the serialized animation table occupies at the
/// start of `data`, or null when the table is truncated (the reader's
/// tolerant-empty rule). Malformed varints/enums are typed errors. Used to
/// locate an additive section appended after this one.
pub fn serializedLength(data: []const u8) error{InvalidAnimationTable}!?usize {
    if (data.len == 0) return 0;
    var pos: usize = 0;
    const flags = data[pos];
    pos += 1;
    if (flags & 1 == 0) return pos;

    if (pos >= data.len) return null;
    const name = opcodes.decode_varint_safe(data[pos..]);
    if (name.len == 0) return null;
    pos += name.len;

    if (pos + 4 > data.len) return null;
    pos += 4;

    if (pos >= data.len) return null;
    const behavior = std.enums.fromInt(EndBehavior, data[pos]) orelse return error.InvalidAnimationTable;
    _ = behavior;
    pos += 1;

    if (pos >= data.len) return null;
    const count_result = opcodes.decode_varint_safe(data[pos..]);
    if (count_result.len == 0) return null;
    pos += count_result.len;
    const scene_count: usize = @min(count_result.value, MAX_SCENES);

    for (0..scene_count) |_| {
        if (pos >= data.len) return null;
        const id = opcodes.decode_varint_safe(data[pos..]);
        if (id.len == 0) return null;
        pos += id.len;

        if (pos >= data.len) return null;
        const frame = opcodes.decode_varint_safe(data[pos..]);
        if (frame.len == 0) return null;
        pos += frame.len;

        if (pos + 4 > data.len) return null;
        pos += 4;
        if (pos + 4 > data.len) return null;
        pos += 4;
    }

    return pos;
}

/// Deserialize animation table from bytes.
pub fn deserialize(gpa: Allocator, data: []const u8) !AnimationTable {
    if (data.len == 0) return AnimationTable.empty;

    var pos: usize = 0;

    // Read flags
    const flags = data[pos];
    pos += 1;

    const has_animation = (flags & 1) != 0;
    if (!has_animation) {
        return AnimationTable.empty;
    }

    const loop = (flags & 2) != 0;

    // The table is tolerant of TRUNCATION (a short table is an empty table),
    // and refuses MALFORMATION: a varint that does not fit its u16, a byte that
    // names no `EndBehavior`. Every varint read is the length-tolerant
    // `decode_varint_safe` — the asserting decoder, guarded only by `pos <
    // len`, trapped on a multi-byte lead at EOF. (Third leak pass)

    // Read name_string_id
    if (pos >= data.len) return AnimationTable.empty;
    const name_result = opcodes.decode_varint_safe(data[pos..]);
    if (name_result.len == 0) return AnimationTable.empty;
    pos += name_result.len;
    const name_string_id: u16 = wire.narrowU16(name_result.value) catch return error.InvalidAnimationTable;

    // Read duration_ms
    if (pos + 4 > data.len) return AnimationTable.empty;
    const duration_ms = std.mem.readInt(u32, data[pos..][0..4], .little);
    pos += 4;

    // Read end_behavior
    if (pos >= data.len) return AnimationTable.empty;
    const end_behavior = std.enums.fromInt(EndBehavior, data[pos]) orelse return error.InvalidAnimationTable;
    pos += 1;

    // Read scene_count
    if (pos >= data.len) return AnimationTable.empty;
    const count_result = opcodes.decode_varint_safe(data[pos..]);
    if (count_result.len == 0) return AnimationTable.empty;
    pos += count_result.len;
    const scene_count: u16 = @intCast(@min(count_result.value, MAX_SCENES));

    // Read scenes. `filled` counts the entries the bytes actually supplied; the
    // info slice is cut to it, so a declared count that outlives the data never
    // exposes undefined entries to `findSceneAtTime`.
    var scenes = try gpa.alloc(Scene, scene_count);
    errdefer gpa.free(scenes);
    var filled: usize = 0;

    for (0..scene_count) |i| {
        // id_string_id
        if (pos >= data.len) break;
        const id_result = opcodes.decode_varint_safe(data[pos..]);
        if (id_result.len == 0) break;
        pos += id_result.len;

        // frame_string_id
        if (pos >= data.len) break;
        const frame_result = opcodes.decode_varint_safe(data[pos..]);
        if (frame_result.len == 0) break;
        pos += frame_result.len;

        // start_ms
        if (pos + 4 > data.len) break;
        const start_ms = std.mem.readInt(u32, data[pos..][0..4], .little);
        pos += 4;

        // end_ms
        if (pos + 4 > data.len) break;
        const end_ms = std.mem.readInt(u32, data[pos..][0..4], .little);
        pos += 4;

        scenes[i] = .{
            .id_string_id = wire.narrowU16(id_result.value) catch return error.InvalidAnimationTable,
            .frame_string_id = wire.narrowU16(frame_result.value) catch return error.InvalidAnimationTable,
            .start_ms = start_ms,
            .end_ms = end_ms,
        };
        filled = i + 1;
    }
    assert(filled <= scenes.len);

    return AnimationTable{
        .info = .{
            .name_string_id = name_string_id,
            .duration_ms = duration_ms,
            .loop = loop,
            .end_behavior = end_behavior,
            .scenes = scenes[0..filled],
        },
        .owned_scenes = scenes,
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
