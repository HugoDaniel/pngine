//! VGPU-06 Task 3 — build the host-only layout block's input tree from the
//! reflection the compiler already has.
//!
//! This is the compile-time half of `src/bytecode/layout_section.zig`. It
//! accepts `reflect.ReflectionData` + one buffer-backed binding and produces a
//! `layout_section.NodeInput` tree using the same adapter facts the shared
//! corpus measures:
//!
//!   - `Field.type` / `Field.elem_type` are wgslender's canonical spellings
//!     ("vec4<f32>", "mat3x2<f32>", "Item", or an array element);
//!   - `Field.offset`/`size`/`alignment` are the EFFECTIVE values after
//!     `@align`/`@size`; the target model keeps the natural size/alignment in
//!     `size`/`align` and records a larger slot in `attributes`;
//!   - a fixed array's production stride/size is the adapter's answer when it
//!     supplied a count and total size; its canonical element spelling wins
//!     over the author's shorthand.
//!
//! Nothing here reads the wire or touches the runtime. The emit walk calls
//! `Builder.addBinding` once per reflected buffer binding; `format` serializes
//! the accumulated list after the identity block.

const std = @import("std");
const Allocator = std.mem.Allocator;
const reflect = @import("reflect");
const layout_section = @import("bytecode").layout_section;

pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    bindings: std.ArrayListUnmanaged(layout_section.BindingInput) = .empty,

    pub fn init(gpa: Allocator) Builder {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Builder) void {
        self.bindings.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Drop the accumulated trees and bindings; keeps the arena's capacity.
    pub fn reset(self: *Builder) void {
        self.bindings.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.bindings = .empty;
    }

    /// Append one reflected buffer binding. Handle bindings (texture/sampler)
    /// have no buffer layout and are skipped; a non-buffer address space is
    /// not a host-writable layout target.
    pub fn addBinding(
        self: *Builder,
        rd: *const reflect.ReflectionData,
        module: []const u8,
        binding: reflect.Binding,
    ) error{OutOfMemory}!void {
        if (binding.address_space != .uniform and binding.address_space != .storage) return;
        const a = self.arena.allocator();
        const root = try buildRoot(a, rd, binding);
        try self.bindings.append(self.arena.child_allocator, .{
            .module = module,
            .variable = binding.name,
            .group = @intCast(@min(binding.group, 255)),
            .binding = @intCast(@min(binding.binding, 255)),
            .address_space = switch (binding.address_space) {
                .uniform => .uniform,
                .storage => .storage,
                else => .other,
            },
            .root = root,
        });
    }

    pub fn bindingsSlice(self: *const Builder) []const layout_section.BindingInput {
        return self.bindings.items;
    }
};

const ScalarLayout = struct { size: u32, alignment: u32 };

fn scalarLayout(name: []const u8) ?ScalarLayout {
    if (std.mem.eql(u8, name, "f32")) return .{ .size = 4, .alignment = 4 };
    if (std.mem.eql(u8, name, "i32")) return .{ .size = 4, .alignment = 4 };
    if (std.mem.eql(u8, name, "u32")) return .{ .size = 4, .alignment = 4 };
    if (std.mem.eql(u8, name, "f16")) return .{ .size = 2, .alignment = 2 };
    return null;
}

fn scalarKind(name: []const u8) layout_section.ScalarKind {
    if (std.mem.eql(u8, name, "f32")) return .f32;
    if (std.mem.eql(u8, name, "i32")) return .i32;
    if (std.mem.eql(u8, name, "u32")) return .u32;
    if (std.mem.eql(u8, name, "f16")) return .f16;
    return .none;
}

fn roundUp(value: u64, alignment: u64) u64 {
    std.debug.assert(alignment > 0);
    return (value + alignment - 1) / alignment * alignment;
}

fn vectorLayout(width: u64, scalar: ScalarLayout) ScalarLayout {
    const size = width * scalar.size;
    const alignment = if (width == 2) 2 * scalar.size else 4 * scalar.size;
    return .{ .size = @intCast(size), .alignment = @intCast(alignment) };
}

const MatrixLayout = struct { size: u32, alignment: u32, stride: u32 };

fn matrixLayout(columns: u64, rows: u64, scalar: ScalarLayout) MatrixLayout {
    const column = vectorLayout(rows, scalar);
    const stride = roundUp(column.size, column.alignment);
    return .{
        .size = @intCast(columns * stride),
        .alignment = column.alignment,
        .stride = @intCast(stride),
    };
}

const ParsedArray = struct {
    element: []const u8,
    count: ?u64,
};

fn parseArrayType(type_name: []const u8) ?ParsedArray {
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "array<")) return null;
    if (trimmed.len < 8 or trimmed[trimmed.len - 1] != '>') return null;
    const inner = std.mem.trim(u8, trimmed[6 .. trimmed.len - 1], " \t\r\n");
    const comma = std.mem.lastIndexOfScalar(u8, inner, ',');
    if (comma) |at| {
        const element = std.mem.trim(u8, inner[0..at], " \t\r\n");
        const count_text = std.mem.trim(u8, inner[at + 1 ..], " \t\r\n");
        const count = std.fmt.parseInt(u64, count_text, 10) catch return null;
        return .{ .element = element, .count = count };
    }
    return .{ .element = inner, .count = null };
}

fn shorthandScalar(letter: u8) ?[]const u8 {
    return switch (letter) {
        'f' => "f32",
        'i' => "i32",
        'u' => "u32",
        'h' => "f16",
        else => null,
    };
}

fn parseVectorType(type_name: []const u8) ?struct { width: u64, scalar: []const u8 } {
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "vec")) return null;
    const open = std.mem.indexOfScalar(u8, trimmed, '<');
    if (open == null) {
        if (trimmed.len != 5 or trimmed[3] < '2' or trimmed[3] > '4') return null;
        const scalar = shorthandScalar(trimmed[4]) orelse return null;
        return .{ .width = trimmed[3] - '0', .scalar = scalar };
    }
    if (trimmed[trimmed.len - 1] != '>') return null;
    const width = std.fmt.parseInt(u64, trimmed[3..open.?], 10) catch return null;
    if (width < 2 or width > 4) return null;
    const scalar = std.mem.trim(u8, trimmed[open.? + 1 .. trimmed.len - 1], " \t\r\n");
    return .{ .width = width, .scalar = scalar };
}

fn parseMatrixType(type_name: []const u8) ?struct { columns: u64, rows: u64, scalar: []const u8 } {
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "mat")) return null;
    const open = std.mem.indexOfScalar(u8, trimmed, '<');
    if (open == null) {
        if (trimmed.len != 7) return null;
        if (trimmed[3] < '2' or trimmed[3] > '4' or trimmed[4] != 'x') return null;
        if (trimmed[5] < '2' or trimmed[5] > '4') return null;
        const scalar = shorthandScalar(trimmed[6]) orelse return null;
        return .{ .columns = trimmed[3] - '0', .rows = trimmed[5] - '0', .scalar = scalar };
    }
    if (trimmed[trimmed.len - 1] != '>') return null;
    const dims = trimmed[3..open.?];
    const x = std.mem.indexOfScalar(u8, dims, 'x') orelse return null;
    const columns = std.fmt.parseInt(u64, dims[0..x], 10) catch return null;
    const rows = std.fmt.parseInt(u64, dims[x + 1 ..], 10) catch return null;
    if (columns < 2 or columns > 4 or rows < 2 or rows > 4) return null;
    const scalar = std.mem.trim(u8, trimmed[open.? + 1 .. trimmed.len - 1], " \t\r\n");
    return .{ .columns = columns, .rows = rows, .scalar = scalar };
}

fn parseAtomicType(type_name: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "atomic<")) return null;
    if (trimmed.len < 9 or trimmed[trimmed.len - 1] != '>') return null;
    return std.mem.trim(u8, trimmed[7 .. trimmed.len - 1], " \t\r\n");
}

fn makeNode(a: Allocator, value: layout_section.NodeInput) error{OutOfMemory}!*layout_section.NodeInput {
    const node = try a.create(layout_section.NodeInput);
    node.* = value;
    return node;
}

/// A declared alias spelling that reflection could not expand to text, but
/// whose structured facts resolved to `array<elem_type, elem_count>`. The
/// element node comes from the resolved element name, the stride from its
/// natural size rounded to its alignment per WGSL, and the declared alias name
/// stays the type name.
fn arrayNodeFromResolved(
    a: Allocator,
    rd: *const reflect.ReflectionData,
    type_name: []const u8,
    elem_type: []const u8,
    elem_count: u32,
) error{OutOfMemory}!*layout_section.NodeInput {
    const unsupported = try makeNode(a, .{ .kind = .unsupported, .type_name = type_name });
    if (elem_count == 0 or elem_type.len == 0) return unsupported;
    const element = try nodeForTypeString(a, rd, elem_type, 0);
    if (element.kind == .unsupported or element.size == 0 or element.alignment == 0) return unsupported;
    const stride64 = roundUp(element.size, element.alignment);
    const total64 = std.math.mul(u64, elem_count, stride64) catch return unsupported;
    if (stride64 > std.math.maxInt(u32) or total64 > std.math.maxInt(u32)) return unsupported;
    return makeNode(a, .{
        .kind = .array,
        .type_name = type_name,
        .size = @intCast(total64),
        .alignment = element.alignment,
        .stride = @intCast(stride64),
        .count = elem_count,
        .element = element,
    });
}

fn nodeForTypeString(
    a: Allocator,
    rd: *const reflect.ReflectionData,
    type_name: []const u8,
    offset: u32,
) error{OutOfMemory}!*layout_section.NodeInput {
    _ = offset;
    const trimmed = std.mem.trim(u8, type_name, " \t\r\n");

    if (scalarLayout(trimmed)) |sc| {
        return makeNode(a, .{
            .kind = .scalar,
            .type_name = trimmed,
            .size = sc.size,
            .alignment = sc.alignment,
            .scalar_kind = scalarKind(trimmed),
        });
    }

    if (parseVectorType(trimmed)) |vec| {
        const sc = scalarLayout(vec.scalar) orelse
            return makeNode(a, .{ .kind = .unsupported, .type_name = trimmed });
        const lay = vectorLayout(vec.width, sc);
        return makeNode(a, .{
            .kind = .vector,
            .type_name = trimmed,
            .size = lay.size,
            .alignment = lay.alignment,
            .width = @intCast(vec.width),
            .scalar_kind = scalarKind(vec.scalar),
        });
    }

    if (parseMatrixType(trimmed)) |mat| {
        const sc = scalarLayout(mat.scalar) orelse
            return makeNode(a, .{ .kind = .unsupported, .type_name = trimmed });
        const lay = matrixLayout(mat.columns, mat.rows, sc);
        return makeNode(a, .{
            .kind = .matrix,
            .type_name = trimmed,
            .size = lay.size,
            .alignment = lay.alignment,
            .stride = lay.stride,
            .columns = @intCast(mat.columns),
            .rows = @intCast(mat.rows),
            .scalar_kind = scalarKind(mat.scalar),
        });
    }

    if (parseAtomicType(trimmed)) |inner| {
        const sc = scalarLayout(inner) orelse
            return makeNode(a, .{ .kind = .unsupported, .type_name = trimmed });
        return makeNode(a, .{
            .kind = .atomic,
            .type_name = trimmed,
            .size = sc.size,
            .alignment = sc.alignment,
        });
    }

    if (parseArrayType(trimmed)) |arr| {
        const element = try nodeForTypeString(a, rd, arr.element, 0);
        const count = arr.count orelse 0;
        const runtime = arr.count == null;
        const stride = roundUp(element.size, element.alignment);
        return makeNode(a, .{
            .kind = .array,
            .type_name = trimmed,
            .size = if (runtime) 0 else @intCast(count * stride),
            .alignment = element.alignment,
            .stride = @intCast(stride),
            .count = if (runtime) null else @intCast(count),
            .runtime_sized = runtime,
            .element = element,
        });
    }

    if (rd.structs.getPtr(trimmed)) |struct_layout| {
        const members = try a.alloc(layout_section.MemberInput, struct_layout.fields.len);
        for (struct_layout.fields, 0..) |field, i| {
            members[i] = .{
                .name = field.name,
                .offset = field.offset,
                .node = try nodeForField(a, rd, field),
            };
        }
        return makeNode(a, .{
            .kind = .@"struct",
            .type_name = trimmed,
            .size = struct_layout.size,
            .alignment = struct_layout.alignment,
            .members = members,
        });
    }

    return makeNode(a, .{ .kind = .unsupported, .type_name = trimmed });
}

fn nodeForField(
    a: Allocator,
    rd: *const reflect.ReflectionData,
    field: reflect.Field,
) error{OutOfMemory}!*layout_section.NodeInput {
    var node = try nodeForTypeString(a, rd, field.type, field.offset);
    // A valid alias to a fixed array keeps its declared spelling (typeInfoName
    // declines to spell arrays) while reflection supplies the resolved element
    // and count. Build the real array from those facts instead of leaving the
    // alias text as `.unsupported`. The alias name stays the type name.
    if (node.kind != .array and field.elem_count > 0 and field.elem_type.len > 0) {
        node = try arrayNodeFromResolved(a, rd, field.type, field.elem_type, field.elem_count);
    }
    // The target model distinguishes the type's natural size/alignment from
    // the member's @size/@align slot. The adapter's values are the effective
    // (post-attribute) ones, so a larger value means the attribute reserved it.
    const natural_size = node.size;
    const natural_alignment = node.alignment;
    if (field.size > natural_size) node.attributes.size = field.size;
    if (field.alignment > natural_alignment) {
        node.alignment = field.alignment;
        node.attributes.alignment = field.alignment;
    }

    if (node.kind == .array) {
        // Prefer the adapter's structured element spelling ("vec4<f32>") over
        // the author's shorthand in the declared array text ("array<vec4f, 2>").
        const count = node.count orelse 0;
        if (count > 0 and field.elem_type.len > 0) {
            node.element = try nodeForTypeString(a, rd, field.elem_type, 0);
        }
        if (count > 0 and field.size > 0) {
            node.stride = field.size / count;
            node.size = field.size;
        }
    }
    return node;
}

fn buildRoot(
    a: Allocator,
    rd: *const reflect.ReflectionData,
    binding: reflect.Binding,
) error{OutOfMemory}!*layout_section.NodeInput {
    if (binding.layout.fields.len > 0) {
        const members = try a.alloc(layout_section.MemberInput, binding.layout.fields.len);
        for (binding.layout.fields, 0..) |field, i| {
            members[i] = .{
                .name = field.name,
                .offset = field.offset,
                .node = try nodeForField(a, rd, field),
            };
        }
        return makeNode(a, .{
            .kind = .@"struct",
            .type_name = binding.type,
            .size = binding.layout.size,
            .alignment = binding.layout.alignment,
            .members = members,
        });
    }

    var root = try nodeForTypeString(a, rd, binding.type, 0);
    // The same resolved-alias rule at a bare binding root. `binding.type` is
    // the declared alias spelling; the structured tree supplies the element
    // and count.
    if (root.kind != .array and binding.elem_count > 0 and binding.elem_type.len > 0) {
        root = try arrayNodeFromResolved(a, rd, binding.type, binding.elem_type, binding.elem_count);
    }
    if (binding.layout.size > 0) root.size = binding.layout.size;
    if (binding.layout.alignment > 0) root.alignment = binding.layout.alignment;
    return root;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
