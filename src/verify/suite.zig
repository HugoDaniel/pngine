//! The verification-suite schema and parser (VGPU-04 TDD step 1).
//!
//! The format is the declarative JSON suite in
//! `docs/plans/vgpu/04-doctor-and-artifact-verification.md`: a versioned
//! top-level object naming one artifact and one or more ordered draw/capture
//! cases. This module is deliberately GPU-free and dependency-free so the
//! refusals below are testable on any host.
//!
//! The parser COLLECTS findings. A malformed suite with four independent
//! problems reports four findings in one run; it does not stop at the first.
//!
//! ## Suite version 1
//!
//! Top level: `version` (required, integer 1), `artifact` (required, safe
//! relative path), `size` (required, `[width, height]`, positive integers up
//! to `max_size`), `cases` (required, non-empty array).
//!
//! Case: `name` (required, unique), `draws` (required, non-empty array),
//! `capture` (required, exactly one object), `expected` (required, safe
//! relative path), `tolerance` (optional), `frame` (optional string).
//!
//! Draw: `time` (required, finite and >= 0), `uniforms` (optional object).
//! Capture: `texture` (required string), `format` (required `png` or `bin`),
//! `mipLevel` (optional non-negative integer).
//! Tolerance: at most one of `preset` or explicit `precision`/`maxDifference`;
//! combining them is deliberately contradictory in v1.
//!
//! Version 1 has no pause/seek operations. They are unknown fields, not
//! silently ignored time controls. The field tables below are the one
//! declaration the validator uses; the dry CLI report exposes them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const shareable = @import("shareable.zig");

pub const schema_version: u32 = 1;
pub const max_suite_bytes: usize = 4 * 1024 * 1024;
pub const max_size: u32 = 16384;
pub const max_cases: usize = 256;
pub const max_draws_per_case: usize = 1024;
pub const max_mip_level: u32 = 32;
/// Maximum container nesting the scanner walks before refusing the input. A
/// verification suite is shallow by construction; the bound keeps a small,
/// deeply nested value from turning the scan (or `std.json`) into unbounded
/// work under the byte cap.
pub const max_nesting_depth: usize = 64;

pub const Code = enum {
    invalid_json,
    unsupported_version,
    unknown_field,
    duplicate_field,
    missing_field,
    invalid_type,
    invalid_value,
    duplicate_case_name,
    unsafe_path,
    invalid_time,
    invalid_size,
    invalid_tolerance,
    tolerance_contradiction,
    invalid_capture,
    missing_artifact,
    capture_before_draw,
    capture_twice,
    draw_after_capture,
    limit_exceeded,
    nesting_limit,
};

pub fn codeName(code: Code) []const u8 {
    return switch (code) {
        .invalid_json => "invalid-json",
        .unsupported_version => "unsupported-version",
        .unknown_field => "unknown-field",
        .duplicate_field => "duplicate-field",
        .missing_field => "missing-field",
        .invalid_type => "invalid-type",
        .invalid_value => "invalid-value",
        .duplicate_case_name => "duplicate-case-name",
        .unsafe_path => "unsafe-path",
        .invalid_time => "invalid-time",
        .invalid_size => "invalid-size",
        .invalid_tolerance => "invalid-tolerance",
        .tolerance_contradiction => "tolerance-contradiction",
        .invalid_capture => "invalid-capture",
        .missing_artifact => "missing-artifact",
        .capture_before_draw => "capture-before-draw",
        .capture_twice => "capture-twice",
        .draw_after_capture => "draw-after-capture",
        .limit_exceeded => "limit-exceeded",
        .nesting_limit => "nesting-limit",
    };
}

pub const FieldKind = enum {
    integer,
    number,
    string,
    object,
    array,
    size,
    cases,
    draws,
    capture,
    tolerance,
};

pub const Field = struct {
    name: []const u8,
    kind: FieldKind,
    required: bool,
};

/// The declared schema. `version` is both a top-level field and this constant,
/// so a future format change has one place to bump and one place to refuse.
pub const Schema = struct {
    pub const version: u32 = schema_version;
    pub const size_cap: u32 = max_size;
    pub const case_cap: usize = max_cases;
    pub const suite = [_]Field{
        .{ .name = "version", .kind = .integer, .required = true },
        .{ .name = "artifact", .kind = .string, .required = true },
        .{ .name = "size", .kind = .size, .required = true },
        .{ .name = "cases", .kind = .cases, .required = true },
    };
    pub const case = [_]Field{
        .{ .name = "name", .kind = .string, .required = true },
        .{ .name = "draws", .kind = .draws, .required = true },
        .{ .name = "capture", .kind = .capture, .required = true },
        .{ .name = "expected", .kind = .string, .required = true },
        .{ .name = "tolerance", .kind = .tolerance, .required = false },
        .{ .name = "frame", .kind = .string, .required = false },
    };
    pub const draw = [_]Field{
        .{ .name = "time", .kind = .number, .required = true },
        .{ .name = "uniforms", .kind = .object, .required = false },
    };
    pub const capture = [_]Field{
        .{ .name = "texture", .kind = .string, .required = true },
        .{ .name = "mipLevel", .kind = .integer, .required = false },
        .{ .name = "format", .kind = .string, .required = true },
    };
    pub const tolerance = [_]Field{
        .{ .name = "preset", .kind = .string, .required = false },
        .{ .name = "precision", .kind = .number, .required = false },
        .{ .name = "maxDifference", .kind = .integer, .required = false },
    };
};

pub const Finding = struct {
    code: Code,
    case_name: ?[]const u8 = null,
    field: []const u8,
    path: []const u8 = "",
    message: []const u8,
};

pub const Format = enum { png, bin };

pub const Preset = enum { default, high_precision, compute_tolerant };

pub const Tolerance = struct {
    preset: ?Preset = .default,
    precision: f32 = 0.985,
    max_difference: u8 = 5,
};

pub const Draw = struct {
    time: f64,
    uniforms: ?std.json.Value = null,
};

pub const Capture = struct {
    texture: []const u8 = "",
    mip_level: u32 = 0,
    format: Format = .png,
};

pub const Case = struct {
    name: []const u8,
    draws: []const Draw,
    capture: ?Capture,
    expected: []const u8,
    tolerance: Tolerance,
    frame: ?[]const u8 = null,
};

pub const Suite = struct {
    version: u32,
    artifact: []const u8,
    width: u32,
    height: u32,
    case_count: usize,
};

pub const CaseResult = struct {
    index: usize,
    name: []const u8,
    case: ?Case,
    findings: []const Finding,
    ok: bool,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    suite: ?Suite,
    cases: []const CaseResult,
    findings: []const Finding,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn ok(self: *const Result) bool {
        return self.suite != null and self.findings.len == 0;
    }
};

pub const Context = struct {
    io: std.Io,
    dir: std.Io.Dir,
    /// The path as the user spelled it, used only in messages.
    suite_path: []const u8 = "verify.json",
};

const DuplicateKey = struct {
    object_path: []const u8,
    key: []const u8,
};

fn fieldByName(fields: []const Field, name: []const u8) ?Field {
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
}

fn addFinding(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    code: Code,
    case_name: ?[]const u8,
    field: []const u8,
    path: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const message = try std.fmt.allocPrint(arena, fmt, args);
    try list.append(arena, .{
        .code = code,
        .case_name = case_name,
        .field = field,
        .path = path,
        .message = message,
    });
}

fn scopeName(case_name: ?[]const u8) []const u8 {
    return case_name orelse "suite";
}

fn childPath(arena: Allocator, case_path: []const u8, suffix: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ case_path, suffix });
}

fn unknownFields(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    obj: *const std.json.ObjectMap,
    fields: []const Field,
    case_name: ?[]const u8,
    base_path: []const u8,
) !void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (fieldByName(fields, name) != null) continue;
        const path = if (base_path.len == 0)
            name
        else
            try std.fmt.allocPrint(arena, "{s}.{s}", .{ base_path, name });
        if (case_name) |case| {
            try addFinding(
                arena,
                list,
                .unknown_field,
                case,
                name,
                path,
                "case '{s}': unknown field '{s}' at {s}",
                .{ case, name, path },
            );
        } else {
            try addFinding(
                arena,
                list,
                .unknown_field,
                null,
                name,
                path,
                "suite: unknown field '{s}' at {s}",
                .{ name, path },
            );
        }
    }
}

fn missingField(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    case_name: ?[]const u8,
    field: []const u8,
    path: []const u8,
) !void {
    try addFinding(
        arena,
        list,
        .missing_field,
        case_name,
        field,
        path,
        "{s}: missing required field '{s}' at {s}",
        .{ scopeName(case_name), field, path },
    );
}

fn presetValues(name: []const u8) ?struct { preset: Preset, precision: f32, max_difference: u8 } {
    if (std.mem.eql(u8, name, "default")) {
        return .{ .preset = .default, .precision = 0.985, .max_difference = 5 };
    }
    if (std.mem.eql(u8, name, "high-precision") or std.mem.eql(u8, name, "high")) {
        return .{ .preset = .high_precision, .precision = 0.99, .max_difference = 2 };
    }
    if (std.mem.eql(u8, name, "compute-tolerant") or std.mem.eql(u8, name, "compute")) {
        return .{ .preset = .compute_tolerant, .precision = 0.95, .max_difference = 10 };
    }
    return null;
}

fn checkPath(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    ctx: Context,
    raw: []const u8,
    case_name: ?[]const u8,
    field: []const u8,
    path: []const u8,
) !void {
    if (raw.len == 0) {
        try addFinding(
            arena,
            list,
            .invalid_value,
            case_name,
            field,
            path,
            "{s}: field '{s}' must not be empty",
            .{ scopeName(case_name), field },
        );
        return;
    }
    if (std.mem.indexOfScalar(u8, raw, 0) != null) {
        try unsafePath(arena, list, case_name, field, path, raw, "contains a NUL byte");
        return;
    }
    if (std.fs.path.isAbsolute(raw) or std.fs.path.isAbsoluteWindows(raw) or raw[0] == '\\') {
        try unsafePath(arena, list, case_name, field, path, raw, "absolute paths are refused; name a file inside the suite directory");
        return;
    }
    if (raw.len >= 2 and raw[1] == ':' and std.ascii.isAlphabetic(raw[0])) {
        try unsafePath(arena, list, case_name, field, path, raw, "drive-letter paths are refused; name a file inside the suite directory");
        return;
    }
    if (std.mem.indexOfScalar(u8, raw, '\\') != null) {
        try unsafePath(arena, list, case_name, field, path, raw, "backslash separators are ambiguous across platforms");
        return;
    }

    var depth: isize = 0;
    var components = std.mem.splitScalar(u8, raw, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            if (depth == 0) {
                try unsafePath(arena, list, case_name, field, path, raw, "'..' climbs out of the suite directory");
                return;
            }
            depth -= 1;
        } else {
            depth += 1;
        }
    }

    const shown = try shareable.pathAlloc(arena, raw);
    const stat = ctx.dir.statFile(ctx.io, raw, .{}) catch |err| {
        try addFinding(
            arena,
            list,
            .missing_artifact,
            case_name,
            field,
            path,
            "{s}: field '{s}' names '{s}', which could not be read ({s})",
            .{ scopeName(case_name), field, shown, @errorName(err) },
        );
        return;
    };
    if (stat.kind == .directory) {
        try addFinding(
            arena,
            list,
            .missing_artifact,
            case_name,
            field,
            path,
            "{s}: field '{s}' names '{s}', which is a directory, not a file",
            .{ scopeName(case_name), field, shown },
        );
        return;
    }

    // Symlinks are followed by statFile, so a link to a file outside the suite
    // directory would otherwise pass the lexical checks above. Canonicalise
    // and require the result to stay under the suite directory's real path.
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = ctx.dir.realPath(ctx.io, &root_buf) catch return;
    const real = ctx.dir.realPathFileAlloc(ctx.io, raw, arena) catch return;
    if (!isWithin(root_buf[0..root_len], real)) {
        try unsafePath(arena, list, case_name, field, path, raw, "symlink target escapes the suite directory");
    }
}

fn unsafePath(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    case_name: ?[]const u8,
    field: []const u8,
    path: []const u8,
    raw: []const u8,
    why: []const u8,
) !void {
    const shown = try shareable.pathAlloc(arena, raw);
    try addFinding(
        arena,
        list,
        .unsafe_path,
        case_name,
        field,
        path,
        "{s}: field '{s}' path '{s}' is unsafe: {s}",
        .{ scopeName(case_name), field, shown, why },
    );
}

fn isWithin(root: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, root, candidate)) return true;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (root.len == 0) return true;
    if (root[root.len - 1] == std.fs.path.sep) return true;
    return candidate[root.len] == std.fs.path.sep;
}

fn parseSize(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    value: std.json.Value,
    suite: *Suite,
) !void {
    if (value != .array) {
        try addFinding(
            arena,
            list,
            .invalid_size,
            null,
            "size",
            "size",
            "suite: field 'size' must be an array [width, height], got {s}",
            .{@tagName(value)},
        );
        return;
    }
    const items = value.array.items;
    if (items.len != 2) {
        try addFinding(
            arena,
            list,
            .invalid_size,
            null,
            "size",
            "size",
            "suite: field 'size' must have exactly two entries, got {d}",
            .{items.len},
        );
        return;
    }
    var dims: [2]u32 = undefined;
    for (items, 0..) |item, index| {
        const name = if (index == 0) "width" else "height";
        switch (item) {
            .integer => |n| {
                if (n <= 0) {
                    try addFinding(
                        arena,
                        list,
                        .invalid_size,
                        null,
                        "size",
                        "size",
                        "suite: field 'size' {s} must be greater than zero, got {d}",
                        .{ name, n },
                    );
                    return;
                }
                if (n > max_size) {
                    try addFinding(
                        arena,
                        list,
                        .invalid_size,
                        null,
                        "size",
                        "size",
                        "suite: field 'size' {s} {d} exceeds the sane cap {d}",
                        .{ name, n, max_size },
                    );
                    return;
                }
                dims[index] = @intCast(n);
            },
            else => {
                try addFinding(
                    arena,
                    list,
                    .invalid_size,
                    null,
                    "size",
                    "size",
                    "suite: field 'size' {s} must be an integer, got {s}",
                    .{ name, @tagName(item) },
                );
                return;
            },
        }
    }
    suite.width = dims[0];
    suite.height = dims[1];
}

fn parseDraw(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    value: std.json.Value,
    draw_index: usize,
    case_name: []const u8,
    case_path: []const u8,
) !?Draw {
    if (value != .object) {
        const path = try std.fmt.allocPrint(arena, "{s}.draws[{d}]", .{ case_path, draw_index });
        try addFinding(
            arena,
            list,
            .invalid_type,
            case_name,
            "draws",
            path,
            "case '{s}': field 'draws[{d}]' must be an object, got {s}",
            .{ case_name, draw_index, @tagName(value) },
        );
        return null;
    }
    const obj = value.object;
    const base_path = try std.fmt.allocPrint(arena, "{s}.draws[{d}]", .{ case_path, draw_index });
    try unknownFields(arena, list, &obj, &Schema.draw, case_name, base_path);

    var time: f64 = 0;
    var time_invalid = false;
    if (obj.get("time")) |time_value| {
        switch (time_value) {
            .integer => |n| time = @floatFromInt(n),
            .float => |n| time = n,
            .number_string => |raw| {
                time_invalid = true;
                const path = try childPath(arena, base_path, "time");
                try addFinding(
                    arena,
                    list,
                    .invalid_time,
                    case_name,
                    "time",
                    path,
                    "case '{s}': field 'draws[{d}].time' must be finite and >= 0, got non-finite number '{s}'",
                    .{ case_name, draw_index, raw },
                );
            },
            else => {
                const path = try childPath(arena, base_path, "time");
                try addFinding(
                    arena,
                    list,
                    .invalid_type,
                    case_name,
                    "time",
                    path,
                    "case '{s}': field 'draws[{d}].time' must be a number, got {s}",
                    .{ case_name, draw_index, @tagName(time_value) },
                );
            },
        }
    } else {
        const path = try childPath(arena, base_path, "time");
        try missingField(arena, list, case_name, "time", path);
    }
    if (!time_invalid and (!std.math.isFinite(time) or time < 0)) {
        const path = try childPath(arena, base_path, "time");
        try addFinding(
            arena,
            list,
            .invalid_time,
            case_name,
            "time",
            path,
            "case '{s}': field 'draws[{d}].time' must be finite and >= 0, got {d}",
            .{ case_name, draw_index, time },
        );
        time = 0;
    }

    var uniforms: ?std.json.Value = null;
    if (obj.get("uniforms")) |uniforms_value| {
        if (uniforms_value == .object) {
            uniforms = uniforms_value;
        } else {
            const path = try childPath(arena, base_path, "uniforms");
            try addFinding(
                arena,
                list,
                .invalid_type,
                case_name,
                "uniforms",
                path,
                "case '{s}': field 'draws[{d}].uniforms' must be an object, got {s}",
                .{ case_name, draw_index, @tagName(uniforms_value) },
            );
        }
    }

    return .{ .time = time, .uniforms = uniforms };
}

fn parseCapture(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    value: std.json.Value,
    case_name: []const u8,
    case_path: []const u8,
) !?Capture {
    if (value != .object) {
        const path = try childPath(arena, case_path, "capture");
        try addFinding(
            arena,
            list,
            .invalid_type,
            case_name,
            "capture",
            path,
            "case '{s}': field 'capture' must be an object, got {s}",
            .{ case_name, @tagName(value) },
        );
        return null;
    }
    const obj = value.object;
    const base_path = try childPath(arena, case_path, "capture");
    try unknownFields(arena, list, &obj, &Schema.capture, case_name, base_path);

    var capture: Capture = .{};

    if (obj.get("texture")) |texture_value| {
        if (texture_value == .string and texture_value.string.len > 0) {
            capture.texture = texture_value.string;
        } else {
            const path = try childPath(arena, base_path, "texture");
            try addFinding(
                arena,
                list,
                .invalid_value,
                case_name,
                "capture.texture",
                path,
                "case '{s}': field 'capture.texture' must be a non-empty string",
                .{case_name},
            );
        }
    } else {
        const path = try childPath(arena, base_path, "texture");
        try missingField(arena, list, case_name, "capture.texture", path);
    }

    if (obj.get("format")) |format_value| {
        if (format_value == .string) {
            if (std.mem.eql(u8, format_value.string, "png")) {
                capture.format = .png;
            } else if (std.mem.eql(u8, format_value.string, "bin")) {
                capture.format = .bin;
            } else {
                const path = try childPath(arena, base_path, "format");
                try addFinding(
                    arena,
                    list,
                    .invalid_capture,
                    case_name,
                    "capture.format",
                    path,
                    "case '{s}': field 'capture.format' must be 'png' or 'bin', got '{s}'",
                    .{ case_name, format_value.string },
                );
            }
        } else {
            const path = try childPath(arena, base_path, "format");
            try addFinding(
                arena,
                list,
                .invalid_capture,
                case_name,
                "capture.format",
                path,
                "case '{s}': field 'capture.format' must be 'png' or 'bin', got {s}",
                .{ case_name, @tagName(format_value) },
            );
        }
    } else {
        const path = try childPath(arena, base_path, "format");
        try missingField(arena, list, case_name, "capture.format", path);
    }

    if (obj.get("mipLevel")) |mip_value| {
        switch (mip_value) {
            .integer => |n| {
                if (n < 0 or n > max_mip_level) {
                    const path = try childPath(arena, base_path, "mipLevel");
                    try addFinding(
                        arena,
                        list,
                        .invalid_capture,
                        case_name,
                        "capture.mipLevel",
                        path,
                        "case '{s}': field 'capture.mipLevel' must be an integer in [0, {d}], got {d}",
                        .{ case_name, max_mip_level, n },
                    );
                } else {
                    capture.mip_level = @intCast(n);
                }
            },
            else => {
                const path = try childPath(arena, base_path, "mipLevel");
                try addFinding(
                    arena,
                    list,
                    .invalid_capture,
                    case_name,
                    "capture.mipLevel",
                    path,
                    "case '{s}': field 'capture.mipLevel' must be an integer, got {s}",
                    .{ case_name, @tagName(mip_value) },
                );
            },
        }
    }

    return capture;
}

fn parseTolerance(
    arena: Allocator,
    list: *std.ArrayList(Finding),
    value: std.json.Value,
    case_name: []const u8,
    case_path: []const u8,
) !Tolerance {
    if (value != .object) {
        const path = try childPath(arena, case_path, "tolerance");
        try addFinding(
            arena,
            list,
            .invalid_type,
            case_name,
            "tolerance",
            path,
            "case '{s}': field 'tolerance' must be an object, got {s}",
            .{ case_name, @tagName(value) },
        );
        return .{};
    }
    const obj = value.object;
    const base_path = try childPath(arena, case_path, "tolerance");
    try unknownFields(arena, list, &obj, &Schema.tolerance, case_name, base_path);

    var preset: ?Preset = null;
    var preset_precision: ?f32 = null;
    var preset_max_difference: ?u8 = null;
    if (obj.get("preset")) |preset_value| {
        if (preset_value == .string) {
            if (presetValues(preset_value.string)) |values| {
                preset = values.preset;
                preset_precision = values.precision;
                preset_max_difference = values.max_difference;
            } else {
                const path = try childPath(arena, base_path, "preset");
                try addFinding(
                    arena,
                    list,
                    .invalid_tolerance,
                    case_name,
                    "tolerance.preset",
                    path,
                    "case '{s}': field 'tolerance.preset' names unknown preset '{s}'",
                    .{ case_name, preset_value.string },
                );
            }
        } else {
            const path = try childPath(arena, base_path, "preset");
            try addFinding(
                arena,
                list,
                .invalid_tolerance,
                case_name,
                "tolerance.preset",
                path,
                "case '{s}': field 'tolerance.preset' must be a string, got {s}",
                .{ case_name, @tagName(preset_value) },
            );
        }
    }

    var explicit_precision: ?f32 = null;
    if (obj.get("precision")) |precision_value| {
        const parsed: ?f32 = switch (precision_value) {
            .integer => |n| @floatFromInt(n),
            .float => |n| @floatCast(n),
            else => null,
        };
        if (parsed) |precision| {
            if (!std.math.isFinite(precision) or precision < 0.0 or precision > 1.0) {
                const path = try childPath(arena, base_path, "precision");
                try addFinding(
                    arena,
                    list,
                    .invalid_tolerance,
                    case_name,
                    "tolerance.precision",
                    path,
                    "case '{s}': field 'tolerance.precision' must be in [0, 1], got {d}",
                    .{ case_name, precision },
                );
            } else {
                explicit_precision = precision;
            }
        } else {
            const path = try childPath(arena, base_path, "precision");
            try addFinding(
                arena,
                list,
                .invalid_tolerance,
                case_name,
                "tolerance.precision",
                path,
                "case '{s}': field 'tolerance.precision' must be a number in [0, 1], got {s}",
                .{ case_name, @tagName(precision_value) },
            );
        }
    }

    var explicit_max_difference: ?u8 = null;
    if (obj.get("maxDifference")) |max_value| {
        switch (max_value) {
            .integer => |n| {
                if (n < 0 or n > 255) {
                    const path = try childPath(arena, base_path, "maxDifference");
                    try addFinding(
                        arena,
                        list,
                        .invalid_tolerance,
                        case_name,
                        "tolerance.maxDifference",
                        path,
                        "case '{s}': field 'tolerance.maxDifference' must be an integer in [0, 255], got {d}",
                        .{ case_name, n },
                    );
                } else {
                    explicit_max_difference = @intCast(n);
                }
            },
            else => {
                const path = try childPath(arena, base_path, "maxDifference");
                try addFinding(
                    arena,
                    list,
                    .invalid_tolerance,
                    case_name,
                    "tolerance.maxDifference",
                    path,
                    "case '{s}': field 'tolerance.maxDifference' must be an integer in [0, 255], got {s}",
                    .{ case_name, @tagName(max_value) },
                );
            },
        }
    }

    if (preset != null and (explicit_precision != null or explicit_max_difference != null)) {
        const field = if (explicit_precision != null) "tolerance.precision" else "tolerance.maxDifference";
        const path = try childPath(arena, base_path, if (explicit_precision != null) "precision" else "maxDifference");
        try addFinding(
            arena,
            list,
            .tolerance_contradiction,
            case_name,
            field,
            path,
            "case '{s}': field 'tolerance.preset' contradicts explicit field '{s}'; v1 accepts one tolerance source",
            .{ case_name, field },
        );
    }

    if (preset != null) {
        return .{
            .preset = preset,
            .precision = preset_precision orelse 0.985,
            .max_difference = preset_max_difference orelse 5,
        };
    }
    if (explicit_precision != null or explicit_max_difference != null) {
        return .{
            .preset = null,
            .precision = explicit_precision orelse 0.985,
            .max_difference = explicit_max_difference orelse 5,
        };
    }
    return .{};
}

fn isCasePath(path: []const u8, case_path: []const u8) bool {
    return std.mem.eql(u8, path, case_path);
}

fn isUnderCasePath(path: []const u8, case_path: []const u8) bool {
    return std.mem.startsWith(u8, path, case_path) and
        path.len > case_path.len and path[case_path.len] == '.';
}

fn parseCase(
    arena: Allocator,
    value: std.json.Value,
    index: usize,
    case_path: []const u8,
    ctx: Context,
    duplicates: []const DuplicateKey,
    seen_names: *std.StringHashMapUnmanaged(void),
    findings: *std.ArrayList(Finding),
) !CaseResult {
    var case_findings = std.ArrayList(Finding).empty;

    if (value != .object) {
        try addFinding(
            arena,
            &case_findings,
            .invalid_type,
            null,
            case_path,
            case_path,
            "suite: field '{s}' must be an object, got {s}",
            .{ case_path, @tagName(value) },
        );
        const owned = try case_findings.toOwnedSlice(arena);
        try findings.appendSlice(arena, owned);
        return .{ .index = index, .name = "", .case = null, .findings = owned, .ok = false };
    }

    const obj = value.object;
    var name: []const u8 = "";
    if (obj.get("name")) |name_value| {
        if (name_value == .string and name_value.string.len > 0) {
            name = name_value.string;
            const gop = try seen_names.getOrPut(arena, name);
            if (gop.found_existing) {
                try addFinding(
                    arena,
                    &case_findings,
                    .duplicate_case_name,
                    name,
                    "name",
                    try childPath(arena, case_path, "name"),
                    "case '{s}': duplicate case name '{s}' at {s}",
                    .{ name, name, case_path },
                );
            }
        } else {
            try addFinding(
                arena,
                &case_findings,
                .invalid_value,
                name,
                "name",
                try childPath(arena, case_path, "name"),
                "case at {s}: field 'name' must be a non-empty string",
                .{case_path},
            );
        }
    } else {
        try missingField(arena, &case_findings, null, "name", try childPath(arena, case_path, "name"));
    }

    try unknownFields(arena, &case_findings, &obj, &Schema.case, name, case_path);

    for (duplicates) |duplicate| {
        if (isCasePath(duplicate.object_path, case_path)) {
            if (std.mem.eql(u8, duplicate.key, "capture")) {
                try addFinding(
                    arena,
                    &case_findings,
                    .capture_twice,
                    name,
                    "capture",
                    try childPath(arena, case_path, "capture"),
                    "case '{s}': field 'capture' appears twice in {s}; a case has exactly one capture",
                    .{ name, case_path },
                );
            } else {
                try addFinding(
                    arena,
                    &case_findings,
                    .duplicate_field,
                    name,
                    duplicate.key,
                    try childPath(arena, case_path, duplicate.key),
                    "case '{s}': field '{s}' appears twice in {s}",
                    .{ name, duplicate.key, case_path },
                );
            }
        } else if (isUnderCasePath(duplicate.object_path, case_path)) {
            try addFinding(
                arena,
                &case_findings,
                .duplicate_field,
                name,
                duplicate.key,
                try std.fmt.allocPrint(arena, "{s}.{s}", .{ duplicate.object_path, duplicate.key }),
                "case '{s}': field '{s}' appears twice at {s}",
                .{ name, duplicate.key, duplicate.object_path },
            );
        }
    }

    var draws = std.ArrayList(Draw).empty;
    if (obj.get("draws")) |draws_value| {
        if (draws_value != .array) {
            try addFinding(
                arena,
                &case_findings,
                .invalid_type,
                name,
                "draws",
                try childPath(arena, case_path, "draws"),
                "case '{s}': field 'draws' must be an array, got {s}",
                .{ name, @tagName(draws_value) },
            );
        } else {
            if (draws_value.array.items.len > max_draws_per_case) {
                try addFinding(
                    arena,
                    &case_findings,
                    .limit_exceeded,
                    name,
                    "draws",
                    try childPath(arena, case_path, "draws"),
                    "case '{s}': field 'draws' has {d} entries; the limit is {d}",
                    .{ name, draws_value.array.items.len, max_draws_per_case },
                );
            }
            const count = @min(draws_value.array.items.len, max_draws_per_case);
            for (draws_value.array.items[0..count], 0..) |draw_value, draw_index| {
                if (try parseDraw(arena, &case_findings, draw_value, draw_index, name, case_path)) |draw| {
                    try draws.append(arena, draw);
                }
            }
        }
    } else {
        try missingField(arena, &case_findings, name, "draws", try childPath(arena, case_path, "draws"));
    }

    var capture: ?Capture = null;
    if (obj.get("capture")) |capture_value| {
        capture = try parseCapture(arena, &case_findings, capture_value, name, case_path);
    } else {
        try missingField(arena, &case_findings, name, "capture", try childPath(arena, case_path, "capture"));
    }

    var expected: []const u8 = "";
    if (obj.get("expected")) |expected_value| {
        if (expected_value == .string and expected_value.string.len > 0) {
            expected = expected_value.string;
            try checkPath(
                arena,
                &case_findings,
                ctx,
                expected,
                name,
                "expected",
                try childPath(arena, case_path, "expected"),
            );
        } else {
            try addFinding(
                arena,
                &case_findings,
                .invalid_value,
                name,
                "expected",
                try childPath(arena, case_path, "expected"),
                "case '{s}': field 'expected' must be a non-empty string",
                .{name},
            );
        }
    } else {
        try missingField(arena, &case_findings, name, "expected", try childPath(arena, case_path, "expected"));
    }

    var tolerance: Tolerance = .{};
    if (obj.get("tolerance")) |tolerance_value| {
        tolerance = try parseTolerance(arena, &case_findings, tolerance_value, name, case_path);
    }

    var frame: ?[]const u8 = null;
    if (obj.get("frame")) |frame_value| {
        if (frame_value == .string and frame_value.string.len > 0) {
            frame = frame_value.string;
        } else {
            try addFinding(
                arena,
                &case_findings,
                .invalid_value,
                name,
                "frame",
                try childPath(arena, case_path, "frame"),
                "case '{s}': field 'frame' must be a non-empty string",
                .{name},
            );
        }
    }

    const capture_index = obj.getIndex("capture");
    const draws_index = obj.getIndex("draws");
    if (capture != null and draws.items.len == 0) {
        try addFinding(
            arena,
            &case_findings,
            .capture_before_draw,
            name,
            "capture",
            try childPath(arena, case_path, "capture"),
            "case '{s}': field 'capture' has no draw before it; a capture requires at least one draw",
            .{name},
        );
    }
    if (capture_index != null and draws_index != null and draws_index.? > capture_index.?) {
        try addFinding(
            arena,
            &case_findings,
            .draw_after_capture,
            name,
            "draws",
            try childPath(arena, case_path, "draws"),
            "case '{s}': field 'draws' appears after 'capture'; all draws must precede the capture",
            .{name},
        );
    }

    const case_value: Case = .{
        .name = name,
        .draws = try draws.toOwnedSlice(arena),
        .capture = capture,
        .expected = expected,
        .tolerance = tolerance,
        .frame = frame,
    };
    const owned = try case_findings.toOwnedSlice(arena);
    try findings.appendSlice(arena, owned);
    return .{
        .index = index,
        .name = name,
        .case = case_value,
        .findings = owned,
        .ok = owned.len == 0,
    };
}

const ContainerKind = enum { object, array };

const ContainerRole = enum {
    root,
    case_object,
    cases,
    draws,
    other,
};

const Container = struct {
    kind: ContainerKind,
    role: ContainerRole = .other,
    /// Index of the parent frame; null only for the document root.
    parent: ?usize = null,
    /// How an object parent addresses this container.
    key: []const u8 = "",
    /// How an array parent addresses this container. An array also uses it as
    /// the count of values seen so far, which is where its cap is checked.
    index: usize = 0,
    /// For a node inside `cases`, the case ordinal the finding belongs to.
    case_index: usize = 0,
    expect_key: bool = false,
    current_key: []const u8 = "",
    seen: std.StringHashMapUnmanaged(void) = .empty,
};

const ScanRefusal = union(enum) {
    nesting: usize,
    cases: usize,
    draws: struct { case_index: usize, count: usize },
};

const Scan = struct {
    duplicates: []const DuplicateKey = &.{},
    refusal: ?ScanRefusal = null,
};

fn decimalDigits(value: usize) usize {
    var digits: usize = 1;
    var n = value;
    while (n >= 10) : (n /= 10) digits += 1;
    return digits;
}

/// Materialise the dotted path of `frame_index` only now that a finding needs
/// it. Parent links keep the scanner itself allocation-free per nesting level;
/// the depth bound makes this buffer fixed-size by construction.
fn containerPath(arena: Allocator, stack: *const std.ArrayList(Container), frame_index: usize) ![]const u8 {
    std.debug.assert(frame_index < stack.items.len);
    var frames: [max_nesting_depth]usize = undefined;
    var count: usize = 0;
    var cursor = frame_index;
    while (true) {
        std.debug.assert(count < frames.len);
        frames[count] = cursor;
        count += 1;
        cursor = stack.items[cursor].parent orelse break;
    }

    var length: usize = 0;
    for (frames[0..count]) |at| {
        const frame = stack.items[at];
        const parent = stack.items[frame.parent orelse continue];
        if (parent.kind == .object) {
            // The first key under the root is the whole path; every deeper
            // object segment is dot-separated.
            length += frame.key.len + @intFromBool(parent.parent != null);
        } else {
            length += 2 + decimalDigits(frame.index);
        }
    }

    const buffer = try arena.alloc(u8, length);
    var write_at = length;
    for (frames[0..count]) |at| {
        const frame = stack.items[at];
        const parent = stack.items[frame.parent orelse continue];
        if (parent.kind == .object) {
            write_at -= frame.key.len;
            @memcpy(buffer[write_at .. write_at + frame.key.len], frame.key);
            if (parent.parent != null) {
                write_at -= 1;
                buffer[write_at] = '.';
            }
        } else {
            var n = frame.index;
            write_at -= 1;
            buffer[write_at] = ']';
            while (true) {
                write_at -= 1;
                buffer[write_at] = @intCast('0' + (n % 10));
                n /= 10;
                if (n == 0) break;
            }
            write_at -= 1;
            buffer[write_at] = '[';
        }
    }
    std.debug.assert(write_at == 0);
    return buffer;
}

/// Count one completed value in the enclosing container. Containers are counted
/// when they begin, so an over-cap array refuses before its contents are built.
fn countValue(stack: *std.ArrayList(Container)) ?ScanRefusal {
    if (stack.items.len == 0) return null;
    const top = &stack.items[stack.items.len - 1];
    switch (top.kind) {
        .object => {
            if (!top.expect_key) top.expect_key = true;
        },
        .array => {
            top.index += 1;
            switch (top.role) {
                .cases => if (top.index > max_cases) return .{ .cases = top.index },
                .draws => if (top.index > max_draws_per_case) return .{ .draws = .{
                    .case_index = top.case_index,
                    .count = top.index,
                } },
                else => {},
            }
        },
    }
    return null;
}

fn childRole(parent: *const Container, key: []const u8, kind: ContainerKind) ContainerRole {
    if (parent.role == .root and parent.kind == .object and kind == .array and
        std.mem.eql(u8, key, "cases")) return .cases;
    if (parent.role == .cases and kind == .object) return .case_object;
    if (parent.role == .case_object and kind == .array and
        std.mem.eql(u8, key, "draws")) return .draws;
    return .other;
}

fn openContainer(
    arena: Allocator,
    stack: *std.ArrayList(Container),
    kind: ContainerKind,
) !?ScanRefusal {
    var key: []const u8 = "";
    var index: usize = 0;
    var role: ContainerRole = .root;
    var case_index: usize = 0;
    var parent: ?usize = null;
    if (stack.items.len > 0) {
        parent = stack.items.len - 1;
        const parent_frame = &stack.items[parent.?];
        if (parent_frame.kind == .object) {
            key = parent_frame.current_key;
        } else {
            index = parent_frame.index;
        }
        role = childRole(parent_frame, key, kind);
        case_index = if (role == .case_object) index else parent_frame.case_index;
        if (countValue(stack)) |refusal| return refusal;
    }
    try stack.append(arena, .{
        .kind = kind,
        .role = role,
        .parent = parent,
        .key = key,
        .index = index,
        .case_index = case_index,
        .expect_key = kind == .object,
    });
    if (stack.items.len > max_nesting_depth) return .{ .nesting = stack.items.len };
    return null;
}

fn onString(
    arena: Allocator,
    stack: *std.ArrayList(Container),
    duplicates: *std.ArrayList(DuplicateKey),
    string: []const u8,
) !?ScanRefusal {
    if (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.kind == .object and top.expect_key) {
            const gop = try top.seen.getOrPut(arena, string);
            if (gop.found_existing) {
                const path = try containerPath(arena, stack, stack.items.len - 1);
                try duplicates.append(arena, .{ .object_path = path, .key = string });
            }
            top.expect_key = false;
            top.current_key = string;
            return null;
        }
    }
    return countValue(stack);
}

/// One pass over the scanner's events: duplicate object keys, the container
/// nesting bound, and the case/draw caps are all decided before `std.json`
/// builds a DOM. No dotted path is allocated unless a duplicate needs one.
fn scanJson(arena: Allocator, bytes: []const u8) !Scan {
    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();

    var stack = std.ArrayList(Container).empty;
    defer stack.deinit(arena);
    var duplicates = std.ArrayList(DuplicateKey).empty;
    defer duplicates.deinit(arena);

    var refusal: ?ScanRefusal = null;
    while (true) {
        const token = scanner.nextAlloc(arena, .alloc_always) catch break;
        switch (token) {
            .object_begin => refusal = try openContainer(arena, &stack, .object),
            .array_begin => refusal = try openContainer(arena, &stack, .array),
            .object_end, .array_end => {
                if (stack.items.len <= 1) break;
                _ = stack.pop();
            },
            .allocated_string => |string| refusal = try onString(arena, &stack, &duplicates, string),
            .allocated_number, .true, .false, .null => refusal = countValue(&stack),
            .end_of_document => break,
            else => {},
        }
        if (refusal != null) break;
    }
    return .{ .duplicates = try duplicates.toOwnedSlice(arena), .refusal = refusal };
}

/// Result for a suite refused before its bytes were read. The caller takes the
/// same Result/report path as an in-parser refusal, so the documented
/// `limit-exceeded` code and exit 4 survive the read boundary.
pub fn oversized(gpa: Allocator) !Result {
    var result: Result = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .suite = null,
        .cases = &.{},
        .findings = &.{},
    };
    errdefer result.arena.deinit();

    const arena = result.arena.allocator();
    var findings = std.ArrayList(Finding).empty;
    try addFinding(
        arena,
        &findings,
        .limit_exceeded,
        null,
        "suite",
        "suite",
        "suite: input exceeds the {d}-byte limit; it was not read",
        .{max_suite_bytes},
    );
    result.findings = try findings.toOwnedSlice(arena);
    return result;
}

pub fn parse(gpa: Allocator, bytes: []const u8, ctx: Context) !Result {
    var result: Result = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .suite = null,
        .cases = &.{},
        .findings = &.{},
    };
    errdefer result.arena.deinit();

    const arena = result.arena.allocator();
    var findings = std.ArrayList(Finding).empty;
    var case_results = std.ArrayList(CaseResult).empty;

    if (bytes.len > max_suite_bytes) {
        try addFinding(
            arena,
            &findings,
            .limit_exceeded,
            null,
            "suite",
            "suite",
            "suite: input is {d} bytes; the limit is {d}",
            .{ bytes.len, max_suite_bytes },
        );
        result.findings = try findings.toOwnedSlice(arena);
        return result;
    }

    // Decide the structural bounds on the scanner's events, before the DOM
    // exists. A refusal here deliberately reports one finding and returns no
    // suite: the rest of the document is not materialised.
    const scan = try scanJson(arena, bytes);
    if (scan.refusal) |refusal| {
        switch (refusal) {
            .nesting => |depth| try addFinding(
                arena,
                &findings,
                .nesting_limit,
                null,
                "suite",
                "suite",
                "suite: nesting depth {d} exceeds the limit {d}",
                .{ depth, max_nesting_depth },
            ),
            .cases => try addFinding(
                arena,
                &findings,
                .limit_exceeded,
                null,
                "cases",
                "cases",
                "suite: field 'cases' has more than {d} entries; the limit is {d}",
                .{ max_cases, max_cases },
            ),
            .draws => |draws| try addFinding(
                arena,
                &findings,
                .limit_exceeded,
                null,
                "draws",
                "cases[0].draws",
                "suite: field 'cases[{d}].draws' has more than {d} entries; the limit is {d}",
                .{ draws.case_index, max_draws_per_case, max_draws_per_case },
            ),
        }
        result.findings = try findings.toOwnedSlice(arena);
        return result;
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        try addFinding(
            arena,
            &findings,
            .invalid_json,
            null,
            "suite",
            "suite",
            "suite: input is not valid JSON ({s})",
            .{@errorName(err)},
        );
        result.findings = try findings.toOwnedSlice(arena);
        return result;
    };
    if (parsed != .object) {
        try addFinding(
            arena,
            &findings,
            .invalid_type,
            null,
            "suite",
            "suite",
            "suite: top-level value must be an object, got {s}",
            .{@tagName(parsed)},
        );
        result.findings = try findings.toOwnedSlice(arena);
        return result;
    }

    const root = parsed.object;
    const duplicates = scan.duplicates;

    var suite: Suite = .{
        .version = 0,
        .artifact = "",
        .width = 0,
        .height = 0,
        .case_count = 0,
    };

    for (duplicates) |duplicate| {
        if (!std.mem.eql(u8, duplicate.object_path, "")) continue;
        try addFinding(
            arena,
            &findings,
            .duplicate_field,
            null,
            duplicate.key,
            duplicate.key,
            "suite: field '{s}' appears twice",
            .{duplicate.key},
        );
    }

    if (root.get("version")) |value| {
        switch (value) {
            .integer => |n| {
                if (n == schema_version) {
                    suite.version = schema_version;
                } else {
                    suite.version = if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else 0;
                    try addFinding(
                        arena,
                        &findings,
                        .unsupported_version,
                        null,
                        "version",
                        "version",
                        "suite: unsupported schema version {d}; this build reads version {d}",
                        .{ n, schema_version },
                    );
                }
            },
            else => try addFinding(
                arena,
                &findings,
                .invalid_type,
                null,
                "version",
                "version",
                "suite: field 'version' must be an integer, got {s}",
                .{@tagName(value)},
            ),
        }
    } else {
        try missingField(arena, &findings, null, "version", "version");
    }

    var artifact_present = false;
    if (root.get("artifact")) |value| {
        if (value == .string) {
            if (value.string.len == 0) {
                try addFinding(
                    arena,
                    &findings,
                    .invalid_value,
                    null,
                    "artifact",
                    "artifact",
                    "suite: field 'artifact' must not be empty",
                    .{},
                );
            } else {
                suite.artifact = value.string;
                artifact_present = true;
            }
        } else {
            try addFinding(
                arena,
                &findings,
                .invalid_type,
                null,
                "artifact",
                "artifact",
                "suite: field 'artifact' must be a string, got {s}",
                .{@tagName(value)},
            );
        }
    } else {
        try missingField(arena, &findings, null, "artifact", "artifact");
    }
    if (artifact_present) {
        try checkPath(arena, &findings, ctx, suite.artifact, null, "artifact", "artifact");
    }

    if (root.get("size")) |value| {
        try parseSize(arena, &findings, value, &suite);
    } else {
        try missingField(arena, &findings, null, "size", "size");
    }

    try unknownFields(arena, &findings, &root, &Schema.suite, null, "");

    var seen_names = std.StringHashMapUnmanaged(void).empty;
    defer seen_names.deinit(arena);

    if (root.get("cases")) |value| {
        if (value != .array) {
            try addFinding(
                arena,
                &findings,
                .invalid_type,
                null,
                "cases",
                "cases",
                "suite: field 'cases' must be an array, got {s}",
                .{@tagName(value)},
            );
        } else {
            const items = value.array.items;
            if (items.len == 0) {
                try addFinding(
                    arena,
                    &findings,
                    .invalid_value,
                    null,
                    "cases",
                    "cases",
                    "suite: field 'cases' must contain at least one case",
                    .{},
                );
            } else {
                if (items.len > max_cases) {
                    try addFinding(
                        arena,
                        &findings,
                        .limit_exceeded,
                        null,
                        "cases",
                        "cases",
                        "suite: field 'cases' has {d} entries; the limit is {d}",
                        .{ items.len, max_cases },
                    );
                }
                const count = @min(items.len, max_cases);
                for (items[0..count], 0..) |case_value, index| {
                    const case_path = try std.fmt.allocPrint(arena, "cases[{d}]", .{index});
                    const case_result = try parseCase(
                        arena,
                        case_value,
                        index,
                        case_path,
                        ctx,
                        duplicates,
                        &seen_names,
                        &findings,
                    );
                    try case_results.append(arena, case_result);
                }
            }
        }
    } else {
        try missingField(arena, &findings, null, "cases", "cases");
    }

    suite.case_count = case_results.items.len;
    result.suite = suite;
    result.cases = try case_results.toOwnedSlice(arena);
    result.findings = try findings.toOwnedSlice(arena);
    return result;
}
