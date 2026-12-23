//! TypeScript Type Generator
//!
//! Generates TypeScript type definitions (.d.ts) from uniform table metadata.
//! Enables type-safe setUniform() calls in TypeScript applications.
//!
//! ## Usage
//! ```bash
//! pngine shader.sjon --types  # Outputs shader.d.ts alongside PNG
//! ```
//!
//! ## Generated Format
//! ```typescript
//! export interface Uniforms {
//!   time: number;
//!   "position.x": number;
//!   color: [number, number, number, number];
//! }
//! export type UniformName = keyof Uniforms;
//! ```
//!
//! ## Invariants
//! - Output file is valid TypeScript
//! - An identity-free payload keeps the legacy one-property-per-name map:
//!   when the same name appears in several binding records the LAST one wins.
//!   Such a payload predates the identity block, so that is the only routing
//!   fact it carries.
//! - A payload that carries the identity block is emitted from its rows: a
//!   bare path only when it is the single accepted destination (and no
//!   control owns that spelling), otherwise each accepted `<buffer>:<path>`
//!   spelling; a conflicted name is offered under NEITHER spelling. Pooled
//!   fields carry both, because only the qualified spelling takes
//!   `poolIndex`.
//! - An ABSENT block is the only "old payload" signal. A block that is
//!   present but unreadable (bad magic, unsupported version, malformed row,
//!   a length the section cannot hold) is a hard failure for `--types`: the
//!   caller prints a located diagnostic and writes no sidecar. Falling back
//!   to legacy names would advertise spellings the runtime refuses.
//! - Controls (the uniform table's control-name block) join the same
//!   `Uniforms` interface as `number` — they are set through the same
//!   setUniform; a reserved (empty-string) slot emits nothing
//! - Type mappings follow WGSL to TypeScript conventions

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const utils = @import("utils.zig");
const stdio = @import("stdio.zig");
const pngine = @import("pngine");
const format = pngine.format;
const layout_section = pngine.layout_section;
const UniformType = pngine.uniform_table.UniformType;
const UniformTable = pngine.uniform_table.UniformTable;
const StringTable = pngine.string_table.StringTable;

/// Maximum output size for generated TypeScript (safety limit).
const MAX_OUTPUT_SIZE: u32 = 64 * 1024;

/// What the generator emitted, for the `pngine types --json` report.
///
/// The counts are facts about the declarations just produced; the ambiguity
/// list names every bare path that reaches more than one destination (the
/// runtime's `ambiguous` answer). Strings are duplicated into the caller's
/// allocator so the summary outlives the payload module `generate` reads.
pub const Summary = struct {
    /// Members emitted in `Uniforms`, controls included.
    uniform_members: usize = 0,
    /// Rows the payload's identity block carries; 0 for an old payload.
    identity_rows: usize = 0,
    buffer_names: usize = 0,
    texture_names: usize = 0,
    /// Named controls in the uniform table (reserved empty slots excluded).
    controls: usize = 0,
    /// Qualified names whose rows disagree physically; neither spelling is
    /// writable (the generator omits them).
    conflicts: usize = 0,
    ambiguities: []Ambiguity = &.{},

    pub const Ambiguity = struct {
        path: []u8,
        qualified_names: [][]u8,
    };

    pub fn deinit(self: *Summary, gpa: Allocator) void {
        for (self.ambiguities) |ambiguity| {
            gpa.free(ambiguity.path);
            for (ambiguity.qualified_names) |name| gpa.free(name);
            gpa.free(ambiguity.qualified_names);
        }
        gpa.free(self.ambiguities);
        self.* = .{};
    }
};

/// The declarations plus any guidance the generator emitted while rendering.
/// `diagnostics` is empty when every member fit the caps.
pub const GeneratedTypes = struct {
    source: []u8,
    diagnostics: []u8,
    summary: Summary = .{},

    /// Release every owned slice. Pre-condition: none of the fields was
    /// already freed; post-condition: all are empty.
    pub fn deinit(self: *GeneratedTypes, gpa: Allocator) void {
        gpa.free(self.source);
        gpa.free(self.diagnostics);
        self.summary.deinit(gpa);
        self.* = .{ .source = &.{}, .diagnostics = &.{} };
    }
};

/// Generate TypeScript type definitions from bytecode, reporting a member
/// whose shape exceeded the generator's depth or node cap.
///
/// Pre-condition: bytecode is valid PNGB format.
/// Post-condition: Returns owned source and diagnostics that the caller frees.
pub fn generateFromBytecodeWithDiagnostics(gpa: Allocator, bytecode: []const u8) !GeneratedTypes {
    // Pre-conditions
    assert(bytecode.len >= format.HEADER_SIZE);
    assert(std.mem.eql(u8, bytecode[0..4], format.MAGIC));

    // The sidecar is still written when a member trips a cap; the diagnostic
    // names that member and the cap, and the member itself is `never`.
    var diagnostics: std.ArrayList(u8) = .empty;
    errdefer diagnostics.deinit(gpa);
    var summary: Summary = .{};
    errdefer summary.deinit(gpa);

    // Deserialize to get uniform table and string table
    var module = try format.deserialize(gpa, bytecode);
    defer module.deinit(gpa);

    // A payload that carries the host-only identity block is emitted from its
    // canonical rows, not from the legacy last-record map. The block is
    // located by `format.parse` and decoded by the SAME reader the runtime
    // side uses; a malformed block is a typed error rather than a silent fall
    // back to legacy routing.
    //
    // The general layout block (VGPU-06) is the type authority for a row that
    // it describes: the legacy enum cannot spell a general matrix, f16, or a
    // fixed array's element shape. A row a PRESENT block does not describe is
    // `never`, because the runtime refuses to pack that path. A payload with
    // NO block (an old one) keeps the legacy mapping. A payload with a block
    // and NO identity block is the all-fields-dropped case: its only writable
    // spellings are the layout-only qualified leaves, emitted from that block
    // under the same one-buffer/one-binding bridge the runtime requires.
    const parsed = try format.parse(bytecode);
    var layout_block: ?layout_section.Block = null;
    defer if (layout_block) |*block| block.deinit(gpa);
    if (parsed.layout) |span| layout_block = try format.parseLayoutBlock(gpa, bytecode, span);

    if (parsed.identity) |span| {
        const wire_rows = try format.parseIdentitySection(gpa, bytecode, span, &module.strings);
        defer gpa.free(wire_rows);

        // Copy only the facts generation needs. Provenance (lowerer and
        // layout signature) is not a declaration decision; module/binding are
        // the join key back to the layout block's per-binding type tree.
        const rows = try gpa.alloc(IdentityField, wire_rows.len);
        defer gpa.free(rows);
        for (wire_rows, rows) |wire, *row| {
            row.* = .{
                .buffer_id = wire.buffer_id,
                .buffer_name = wire.buffer_name,
                .module = wire.module,
                .binding_variable = wire.binding_variable,
                .group = wire.group,
                .binding = wire.binding,
                .path = wire.path,
                .offset = wire.offset,
                .size = wire.size,
                .slice_offset = wire.slice_offset,
                .slice_size = wire.slice_size,
                .uniform_type = wire.uniform_type,
                .elem_count = wire.elem_count,
                .pooled = switch (wire.pool) {
                    .none => 0,
                    .pooled => |members| members,
                },
            };
        }
        summary.identity_rows = rows.len;
        const source = try generateWithIdentityLayout(
            gpa,
            &module.uniforms,
            &module.strings,
            rows,
            if (layout_block) |*block| block else null,
            &diagnostics,
            &summary,
        );
        errdefer gpa.free(source);
        return .{
            .source = source,
            .diagnostics = try diagnostics.toOwnedSlice(gpa),
            .summary = summary,
        };
    }

    const source = try generateWithIdentityLayout(
        gpa,
        &module.uniforms,
        &module.strings,
        null,
        if (layout_block) |*block| block else null,
        &diagnostics,
        &summary,
    );
    errdefer gpa.free(source);
    return .{
        .source = source,
        .diagnostics = try diagnostics.toOwnedSlice(gpa),
        .summary = summary,
    };
}

/// Generate TypeScript type definitions from bytecode.
///
/// Compatibility entry point for callers that do not surface generation
/// guidance; `generateFromBytecodeWithDiagnostics` is the reporting form.
/// Pre-condition: bytecode is valid PNGB format.
/// Post-condition: Returns owned TypeScript source that caller must free.
pub fn generateFromBytecode(gpa: Allocator, bytecode: []const u8) ![]u8 {
    var generated = try generateFromBytecodeWithDiagnostics(gpa, bytecode);
    generated.summary.deinit(gpa);
    gpa.free(generated.diagnostics);
    return generated.source;
}

/// The identity facts the type generator consumes, copied from one wire row.
///
/// Deliberately independent of `identity_section.zig`'s `RowView`: the CLI's
/// production module does not re-export that type (and must not be changed
/// just for a sidecar), while the standalone test module does. The reader is
/// still the one wire reader (`format.parseIdentitySection`); this struct only
/// names the facts a declaration depends on.
const IdentityField = struct {
    buffer_id: u32,
    buffer_name: []const u8,
    /// The reflected binding's module + variable and group/binding slot: the
    /// join key into the layout block's per-binding type tree. These facts are
    /// already on the identity row; the generator only stops discarding them.
    module: []const u8 = "",
    binding_variable: []const u8 = "",
    group: u8 = 0,
    binding: u8 = 0,
    path: []const u8,
    offset: u32,
    size: u32,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
    /// The legacy `UniformType` encoding.
    uniform_type: u8,
    /// Fixed-array element count; 0 = not an array.
    elem_count: u8 = 0,
    /// Pooled member count; 0 = not pooled.
    pooled: u8 = 0,
};

/// Generate TypeScript type definitions from an identity-free uniform table.
///
/// Compatibility entry point for callers that hold only the legacy records
/// (and for the unit tests below). The text is exactly what this generator
/// produced before the identity block existed.
pub fn generate(
    gpa: Allocator,
    uniforms: *const UniformTable,
    strings: *const StringTable,
) ![]u8 {
    return generateWithIdentity(gpa, uniforms, strings, null);
}

/// Generate TypeScript type definitions from the uniform table, using the
/// payload's identity rows when it carries them.
///
/// A null `identity_rows` means the payload predates the identity block: one
/// property per distinct field name, the LAST record winning, PLUS the
/// qualified layout-only leaves when a valid layout block and the runtime's
/// one-buffer/one-binding bridge can name them. A present slice (even an empty
/// one — a hostile or hand-made block) is the payload's canonical destination
/// list: see `planIdentityMembers` for which spellings the resolver accepts.
/// An empty present block therefore emits no bare field, exactly as that
/// payload's resolver refuses every bare path.
///
/// Pre-condition: uniforms and strings are valid.
/// Post-condition: Returns owned TypeScript source that caller must free.
fn generateWithIdentity(
    gpa: Allocator,
    uniforms: *const UniformTable,
    strings: *const StringTable,
    identity_rows: ?[]const IdentityField,
) ![]u8 {
    return generateWithIdentityLayout(gpa, uniforms, strings, identity_rows, null, null, null);
}

/// `generateWithIdentity`, with the payload's general layout block when one is
/// present. The block is consulted per identity row (and for non-root struct
/// nodes); a missing row/node keeps the legacy mapping byte for byte.
fn generateWithIdentityLayout(
    gpa: Allocator,
    uniforms: *const UniformTable,
    strings: *const StringTable,
    identity_rows: ?[]const IdentityField,
    layout: ?*const layout_section.Block,
    diag: ?*std.ArrayList(u8),
    summary: ?*Summary,
) ![]u8 {
    // Pre-conditions
    assert(@intFromPtr(uniforms) != 0);
    assert(@intFromPtr(strings) != 0);

    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(gpa);

    // Write header comment. The contract below imports the public instance
    // type by name, so the generated file applies the package's own generic
    // rather than inventing a second declaration.
    try output.appendSlice(gpa,
        \\// Auto-generated by pngine - DO NOT EDIT
        \\// Uniform type definitions for setUniform() API
        \\
        \\import type { PngineInstance } from "pngine";
        \\
        \\
    );

    var last_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer last_index.deinit(gpa);
    const total_fields = if (identity_rows == null)
        try indexLastOccurrences(gpa, uniforms, strings, &last_index)
    else
        0;

    // The identity view decides which spellings are writable. It is planned
    // before the interface header so an all-conflicted payload (no member at
    // all) still emits the compact `Uniforms {}` form. The arena owns the
    // qualified spellings the plan points at, so it outlives emission.
    var plan_arena = std.heap.ArenaAllocator.init(gpa);
    defer plan_arena.deinit();
    var planned: std.ArrayListUnmanaged(PlannedMember) = .empty;
    defer planned.deinit(gpa);
    if (identity_rows) |rows| {
        try planIdentityMembers(
            gpa,
            plan_arena.allocator(),
            uniforms,
            strings,
            rows,
            layout,
            &planned,
            diag,
            summary,
        );
    } else if (layout) |block| {
        // A payload whose fields were all dropped from the legacy 64 KiB table
        // has no identity block, so only the general layout block can name its
        // leaves. The runtime's one unambiguous bridge is exactly one named
        // buffer paired with exactly one layout binding; emit the same
        // `<buffer>:<path>` spellings the runtime then accepts. This is the
        // all-dropped case only: a payload whose legacy or control records
        // already name its destinations keeps that pinned surface.
        if (block.bindings.len == 1 and
            uniforms.buffer_names.items.len == 1 and
            uniforms.bindings.items.len == 0 and
            uniforms.control_names.items.len == 0)
        {
            const buffer_name = strings.get(@fromBackingInt(@intCast(uniforms.buffer_names.items[0].name_string_id)));
            try planLayoutMembers(gpa, plan_arena.allocator(), block, buffer_name, &planned, diag);
        }
    }
    const field_count: usize = if (identity_rows != null) planned.items.len else total_fields + planned.items.len;

    // Controls join the same `Uniforms` interface (§6.1): a control is set
    // through the same setUniform, so one generated type lists every name a
    // host can write. `controlCount` counts only NAMED controls — an
    // empty-string entry is a reserved slot (unnamed, unlistable).
    var control_count: usize = 0;
    for (uniforms.control_names.items) |id| {
        if (strings.get(@fromBackingInt(@intCast(@as(u32, id)))).len > 0) control_count += 1;
    }

    if (field_count == 0 and control_count == 0) {
        // No uniforms - generate empty interface
        try output.appendSlice(gpa,
            \\export interface Uniforms {}
            \\export type UniformName = never;
            \\
        );
    } else {
        try output.appendSlice(gpa, "export interface Uniforms {\n");
        if (identity_rows != null) {
            for (planned.items) |member| try emitMember(gpa, &output, member);
        } else {
            if (total_fields > 0) {
                try emitFields(gpa, &output, uniforms, strings, &last_index, total_fields);
            }
            for (planned.items) |member| try emitMember(gpa, &output, member);
        }
        if (control_count > 0) try emitControls(gpa, &output, uniforms, strings);
        try output.appendSlice(gpa, "}\n\n");

        // Write UniformName type alias
        try output.appendSlice(gpa, "export type UniformName = keyof Uniforms;\n");
    }

    try emitBufferNames(gpa, &output, uniforms, strings);
    try emitTextureNames(gpa, &output, uniforms, strings);

    // The program contract: the generated maps applied to the package's own
    // public instance generic. No runtime helper, no second declaration.
    try output.appendSlice(gpa,
        \\
        \\// The artifact's generated host surface, ready to apply to a loaded
        \\// instance: `const p = (await pngine(...)) as PngineTypes`.
        \\export type PngineTypes = PngineInstance<Uniforms, Buffers, Textures>;
        \\
    );

    if (summary) |facts| {
        // Identity-carrying payloads emit exactly `planned`; a legacy payload
        // emits the LAST record for each duplicate name plus any layout-only
        // qualified leaves, so those two counts are what the interface holds.
        const emitted_members = if (identity_rows != null) planned.items.len else last_index.count() + planned.items.len;
        facts.uniform_members = emitted_members + control_count;
        facts.buffer_names = uniforms.buffer_names.items.len;
        facts.texture_names = uniforms.texture_names.items.len;
        facts.controls = control_count;
    }

    // Post-condition: output is bounded
    assert(output.items.len <= MAX_OUTPUT_SIZE);

    return try output.toOwnedSlice(gpa);
}

/// One writable member the identity view planned. `name` borrows the wire
/// row's strings (or a qualified spelling the plan allocated).
const PlannedMember = struct {
    name: []const u8,
    quoted: bool,
    ts_type: []const u8,
};

/// Write one `name: type;` line. A qualified spelling ALWAYS quotes (`:` is
/// not an identifier character); a bare spelling is quoted only when it would
/// not parse as an identifier. The quoted form escapes string metacharacters,
/// because the block's names are bytes, not a TS grammar.
fn emitMember(gpa: Allocator, output: *std.ArrayList(u8), member: PlannedMember) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.appendSlice(gpa, "  ");
    if (member.quoted) {
        try appendQuotedString(gpa, &line, member.name);
    } else {
        try line.appendSlice(gpa, member.name);
    }
    try line.appendSlice(gpa, ": ");
    try line.appendSlice(gpa, member.ts_type);
    try line.appendSlice(gpa, ";\n");
    try output.appendSlice(gpa, line.items);
}

/// Append `value` as the body of a TypeScript double-quoted string literal.
/// UTF-8 bytes pass through; `"`, `\` and C0 controls are escaped.
fn appendQuotedString(gpa: Allocator, out: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    const hex = "0123456789abcdef";
    try out.append(gpa, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (c < 0x20) {
                    try out.appendSlice(gpa, "\\u00");
                    try out.append(gpa, hex[c >> 4]);
                    try out.append(gpa, hex[c & 0x0f]);
                } else {
                    try out.append(gpa, c);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

/// Two wire rows record the SAME physical destination when every leaf fact
/// agrees. Module, binding variable, group/binding slot, pool tag, lowerer and
/// layout signature are provenance — exactly the JS reader's `conflictKind`
/// fold. Any difference below is a real conflict and the resolver refuses it.
fn physicallyEqual(a: IdentityField, b: IdentityField) bool {
    return a.buffer_id == b.buffer_id and
        a.offset == b.offset and
        a.size == b.size and
        a.slice_offset == b.slice_offset and
        a.slice_size == b.slice_size and
        a.uniform_type == b.uniform_type and
        a.elem_count == b.elem_count;
}

/// The TypeScript type of one identity row, preferring the payload's general
/// layout node for the row's destination.
///
/// The legacy mapping is the compatibility floor for a payload with NO layout
/// block (an old one), so its text does not move. Where a present block
/// describes the node, the exact WGSL shape wins (general matrices, f16, fixed
/// arrays, nested structs); where a present block does not, the runtime would
/// refuse the write, so the member is `never`.
fn identityMemberType(
    gpa: Allocator,
    arena_gpa: Allocator,
    row: IdentityField,
    layout: ?*const layout_section.Block,
    diag: ?*std.ArrayList(u8),
) Allocator.Error![]const u8 {
    if (layout) |block| {
        if (layoutNodeForRow(block, row)) |node_index| {
            const path = if (diag == null)
                row.path
            else
                try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ row.buffer_name, row.path });
            var ctx = RenderCtx{ .block = block, .diag = diag, .diag_gpa = gpa, .path = path };
            const rendered = try renderLayoutType(arena_gpa, &ctx, node_index, 0);
            // A fully-expanded shape is the only useful declaration; a
            // partial object containing `never` would still describe a value
            // the packer refuses, so the whole member is unsupported.
            return if (ctx.failed) "never" else rendered;
        }
        // A present block is the runtime's packing authority: a path it does
        // not describe is refused, so `never` is the only honest declaration.
        // (An ABSENT block is an old payload and keeps the legacy mapping.)
        return "never";
    }
    // A fixed array's legacy value is one flat sequence of its elements'
    // lanes, not one element's tuple; `number[]` is the honest floor.
    if (row.elem_count > 0) return "number[]";
    const uniform_type = std.enums.fromInt(UniformType, row.uniform_type) orelse .unknown;
    return uniformTypeToTypeScript(uniform_type);
}

/// Find the layout block's binding for an identity row. All four identity
/// facts are compared: the layout block keys a binding by module + variable
/// and records its group/binding slot, and a module can declare the same
/// variable name in two slots.
fn layoutBindingForRow(
    block: *const layout_section.Block,
    row: IdentityField,
) ?u16 {
    for (block.bindings, 0..) |binding, index| {
        if (binding.group != row.group or binding.binding != row.binding) continue;
        if (!std.mem.eql(u8, binding.module, row.module)) continue;
        if (!std.mem.eql(u8, binding.variable, row.binding_variable)) continue;
        return @intCast(index);
    }
    return null;
}

/// The type node an identity row names. A bare binding root is the row whose
/// path is the binding variable itself (`var<uniform> env: array<vec4f, 2>`);
/// the runtime's layout bridge resolves that spelling to the root, so this
/// does too. A real member of the same name wins, matching that bridge.
fn layoutNodeForRow(
    block: *const layout_section.Block,
    row: IdentityField,
) ?u16 {
    const binding_index = layoutBindingForRow(block, row) orelse return null;
    const binding = block.bindings[binding_index];
    const resolved = block.resolvePath(binding_index, row.path) catch null;
    if (resolved) |path| return path.type_node;
    if (std.mem.eql(u8, row.path, binding.variable)) return binding.root;
    return null;
}

/// Nodes one rendered type may expand. A shared type DAG can fan out very
/// fast; past this budget the honest representation is `never`, not an
/// invented scalar and not `unknown` (which accepts every value while the
/// packer refuses the write). The cap is per member, so one wide type cannot
/// starve the rest of the interface.
const TYPE_RENDER_BUDGET: u32 = 512;

/// Render at most this many elements inline for a fixed array. Larger arrays
/// keep their element type and a generated length comment (plan 07: "large
/// arrays may use a general element type with a generated length brand").
const MAX_INLINE_ARRAY: u32 = 16;

/// Nested structs deeper than this render as `never`. The wire cap is 64;
/// a readable TypeScript declaration stops far earlier.
const MAX_RENDER_DEPTH: u8 = 8;

/// Which cap one member exhausted. The diagnostic names the cap so the
/// document author can act on it; the declaration is `never` either way.
const RenderFailure = enum { depth, budget };

/// One member's render state. A failure poisons the whole member: a partial
/// object containing `never` still advertises a shape the packer cannot be
/// handed as a value, so the caller emits one honest `never` and one warning.
const RenderCtx = struct {
    block: *const layout_section.Block,
    budget: u32 = TYPE_RENDER_BUDGET,
    failed: bool = false,
    reported: bool = false,
    diag: ?*std.ArrayList(u8),
    /// The diagnostics sink outlives the per-member type arena, so its bytes
    /// must come from the caller's allocator, never the arena that is freed
    /// when generation returns.
    diag_gpa: Allocator,
    path: []const u8,

    fn fail(self: *RenderCtx, failure: RenderFailure) Allocator.Error!void {
        assert(!self.failed);
        self.failed = true;
        if (self.reported) return;
        self.reported = true;
        const diag = self.diag orelse return;
        const text = switch (failure) {
            .depth => try std.fmt.allocPrint(
                self.diag_gpa,
                "warning: type generation: '{s}' exceeds the render depth limit " ++
                    "(MAX_RENDER_DEPTH = {d}); declared 'never'\n",
                .{ self.path, MAX_RENDER_DEPTH },
            ),
            .budget => try std.fmt.allocPrint(
                self.diag_gpa,
                "warning: type generation: '{s}' exceeds the render node budget " ++
                    "(TYPE_RENDER_BUDGET = {d}); declared 'never'\n",
                .{ self.path, TYPE_RENDER_BUDGET },
            ),
        };
        defer self.diag_gpa.free(text);
        try diag.appendSlice(self.diag_gpa, text);
    }
};

/// Map one layout type node onto the TypeScript value the packer accepts.
///
/// Decisions the plan leaves open, taken from the existing sidecars and the
/// runtime contract:
/// - every scalar, f16 included, is `number` (no brand/range claim);
/// - a vector is the fixed lane tuple the legacy sidecars already emit;
/// - a matrix is columns-outer, rows-inner, because `layout-pack.js` takes the
///   nested form as columns (`mat3x2f` -> three `[number, number]` columns);
/// - an unknown/atomic/runtime-sized node is `never`, never `number`.
fn renderLayoutType(
    gpa: Allocator,
    ctx: *RenderCtx,
    node_index: u16,
    depth: u8,
) Allocator.Error![]const u8 {
    if (ctx.failed) return "never";
    if (depth > MAX_RENDER_DEPTH) {
        try ctx.fail(.depth);
        return "never";
    }
    if (ctx.budget == 0) {
        try ctx.fail(.budget);
        return "never";
    }
    ctx.budget -= 1;
    const node = &ctx.block.types[node_index];
    return switch (node.kind) {
        .scalar => "number",
        .vector => vectorType(node.width),
        .matrix => try matrixType(gpa, node),
        .@"struct" => try structType(gpa, ctx, node, depth),
        .array => try arrayType(gpa, ctx, node, depth),
        .atomic, .unsupported => "never",
    };
}

/// The fixed tuple for a vector width. Layout validation proves 2..=4.
fn vectorType(width: u8) []const u8 {
    return switch (width) {
        2 => "[number, number]",
        3 => "[number, number, number]",
        4 => "[number, number, number, number]",
        else => "never",
    };
}

/// Columns-outer tuple (`matCxR<f32>` -> C columns, each R numbers), matching
/// the runtime's nested matrix input.
fn matrixType(gpa: Allocator, node: *const layout_section.TypeView) Allocator.Error![]const u8 {
    const columns = node.columns orelse return "never";
    const rows = node.rows orelse return "never";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '[');
    for (0..columns) |column| {
        if (column > 0) try out.appendSlice(gpa, ", ");
        try out.append(gpa, '[');
        for (0..rows) |row| {
            if (row > 0) try out.appendSlice(gpa, ", ");
            try out.appendSlice(gpa, "number");
        }
        try out.append(gpa, ']');
    }
    try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

/// A nested struct value: `{ member: type; … }`. Member names are quoted and
/// escaped when they are not plain identifiers (the block's names are bytes).
fn structType(
    gpa: Allocator,
    ctx: *RenderCtx,
    node: *const layout_section.TypeView,
    depth: u8,
) Allocator.Error![]const u8 {
    const members = node.memberSlice(ctx.block.members);
    if (members.len == 0) return "{}";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{ ");
    for (members, 0..) |member, index| {
        if (ctx.failed) {
            out.deinit(gpa);
            return "never";
        }
        if (index > 0) try out.appendSlice(gpa, "; ");
        if (isTsIdentifier(member.name)) {
            try out.appendSlice(gpa, member.name);
        } else {
            try appendQuotedString(gpa, &out, member.name);
        }
        try out.appendSlice(gpa, ": ");
        const member_type = try renderLayoutType(gpa, ctx, member.type_node, depth + 1);
        if (ctx.failed) {
            out.deinit(gpa);
            return "never";
        }
        try out.appendSlice(gpa, member_type);
    }
    try out.appendSlice(gpa, " }");
    return out.toOwnedSlice(gpa);
}

/// A fixed array's element sequence. Inline up to `MAX_INLINE_ARRAY`; above
/// that, one element type plus a generated length comment.
fn arrayType(
    gpa: Allocator,
    ctx: *RenderCtx,
    node: *const layout_section.TypeView,
    depth: u8,
) Allocator.Error![]const u8 {
    // A runtime-sized array has no whole-value host write; the packer refuses
    // it, so claiming any element type would advertise a call that cannot work.
    if (node.runtime_sized) return "never";
    const element_index = node.element orelse return "never";
    const count = node.count orelse return "never";
    const element_type = try renderLayoutType(gpa, ctx, element_index, depth + 1);
    if (ctx.failed) return "never";
    if (count > MAX_INLINE_ARRAY) {
        return std.fmt.allocPrint(gpa, "{s}[] /* {d} elements */", .{ element_type, count });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '[');
    for (0..count) |index| {
        if (index > 0) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, element_type);
    }
    try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

/// Append the qualified spelling of every NON-ROOT struct node under one
/// binding. The root itself is not emitted: its leaves are the canonical
/// identity rows, and adding a root object would change every existing unique
/// program's pinned declarations. A nested struct is a real host-writable
/// destination of its own (`<buffer>:inner`), which the layout bridge resolves
/// even though no leaf identity row names it.
///
/// `candidates` is every layout binding the runtime associates with this
/// buffer. The runtime resolves a qualified nested path against all of them
/// and refuses `ambiguous` when more than one matches, so a path is emitted
/// only when exactly one candidate resolves it.
fn planNestedStructs(
    gpa: Allocator,
    arena_gpa: Allocator,
    block: *const layout_section.Block,
    buffer_name: []const u8,
    candidates: []const u16,
    node_index: u16,
    prefix: []const u8,
    walked: *std.StringHashMapUnmanaged(void),
    emitted: *std.StringHashMapUnmanaged(void),
    planned: *std.ArrayListUnmanaged(PlannedMember),
    diag: ?*std.ArrayList(u8),
) Allocator.Error!void {
    const node = &block.types[node_index];
    if (node.kind != .@"struct") return;
    for (node.memberSlice(block.members)) |member| {
        const child = &block.types[member.type_node];
        if (child.kind != .@"struct") continue;
        const path = if (prefix.len == 0)
            try arena_gpa.dupe(u8, member.name)
        else
            try std.fmt.allocPrint(arena_gpa, "{s}.{s}", .{ prefix, member.name });
        if (!walked.contains(path)) {
            try walked.put(gpa, path, {});
            var winner: ?u16 = null;
            var matches: usize = 0;
            for (candidates) |candidate| {
                if ((block.resolvePath(candidate, path) catch null) != null) {
                    matches += 1;
                    winner = candidate;
                    if (matches > 1) break;
                }
            }
            if (matches == 1) {
                const qualified = try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ buffer_name, path });
                if (!emitted.contains(qualified)) {
                    const unique_binding = winner orelse unreachable;
                    const resolved = (block.resolvePath(unique_binding, path) catch null) orelse unreachable;
                    const path_for_diag = if (diag == null) path else qualified;
                    var ctx = RenderCtx{
                        .block = block,
                        .diag = diag,
                        .diag_gpa = gpa,
                        .path = path_for_diag,
                    };
                    const rendered = try renderLayoutType(arena_gpa, &ctx, resolved.type_node, 1);
                    const ts_type = if (ctx.failed) "never" else rendered;
                    try emitted.put(gpa, qualified, {});
                    try planned.append(gpa, .{ .name = qualified, .quoted = true, .ts_type = ts_type });
                }
            }
        }
        try planNestedStructs(
            gpa,
            arena_gpa,
            block,
            buffer_name,
            candidates,
            member.type_node,
            path,
            walked,
            emitted,
            planned,
            diag,
        );
    }
}

/// Plan the qualified spellings of every non-root node under the single
/// layout binding of a payload with no identity block.
///
/// A payload whose fields are all past the legacy 64 KiB table has no identity
/// rows, so `planIdentityMembers` cannot name anything; the general layout
/// block still describes the binding. The runtime resolves a qualified
/// `<buffer>:<path>` from that block ONLY when the payload has exactly one
/// named buffer and exactly one layout binding (the unambiguous pairing in
/// `resolveLayoutTarget`), so this emits only in that case. The spellings
/// mirror that bridge: every node reachable from the root, never the root
/// itself (matching the identity path's pinned surface).
fn planLayoutMembers(
    gpa: Allocator,
    arena_gpa: Allocator,
    block: *const layout_section.Block,
    buffer_name: []const u8,
    planned: *std.ArrayListUnmanaged(PlannedMember),
    diag: ?*std.ArrayList(u8),
) Allocator.Error!void {
    // Pre-conditions: the caller proved the one-buffer/one-binding pairing.
    assert(block.bindings.len == 1);
    assert(buffer_name.len > 0);

    const binding = block.bindings[0];
    const root = &block.types[binding.root];
    if (root.kind != .@"struct") {
        // A non-struct root has one writable spelling: the binding variable
        // (or the empty root path). Emit the variable spelling the runtime
        // resolves, as the identity route does for the same shape.
        const qualified = try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ buffer_name, binding.variable });
        var ctx = RenderCtx{ .block = block, .diag = diag, .diag_gpa = gpa, .path = qualified };
        const rendered = try renderLayoutType(arena_gpa, &ctx, binding.root, 0);
        try planned.append(gpa, .{
            .name = qualified,
            .quoted = true,
            .ts_type = if (ctx.failed) "never" else rendered,
        });
        return;
    }
    try planLayoutMemberPaths(gpa, arena_gpa, block, buffer_name, binding.root, "", planned, diag);
}

/// Walk one struct node, emitting a qualified member for every child node and
/// recursing into child structs (whose own members are host-writable
/// destinations too). Paths are dot-joined exactly as `resolvePath` reads
/// them.
fn planLayoutMemberPaths(
    gpa: Allocator,
    arena_gpa: Allocator,
    block: *const layout_section.Block,
    buffer_name: []const u8,
    node_index: u16,
    prefix: []const u8,
    planned: *std.ArrayListUnmanaged(PlannedMember),
    diag: ?*std.ArrayList(u8),
) Allocator.Error!void {
    const node = &block.types[node_index];
    if (node.kind != .@"struct") return;
    for (node.memberSlice(block.members)) |member| {
        const path = if (prefix.len == 0)
            try arena_gpa.dupe(u8, member.name)
        else
            try std.fmt.allocPrint(arena_gpa, "{s}.{s}", .{ prefix, member.name });
        const qualified = try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ buffer_name, path });
        var ctx = RenderCtx{ .block = block, .diag = diag, .diag_gpa = gpa, .path = qualified };
        const rendered = try renderLayoutType(arena_gpa, &ctx, member.type_node, 1);
        try planned.append(gpa, .{
            .name = qualified,
            .quoted = true,
            .ts_type = if (ctx.failed) "never" else rendered,
        });
        try planLayoutMemberPaths(gpa, arena_gpa, block, buffer_name, member.type_node, path, planned, diag);
    }
}

/// Whether `name` is a plain ASCII TypeScript identifier, so a member may be
/// emitted unquoted. The legacy path's narrower dot rule is untouched for
/// byte-compatibility; this rule is used for identity-carrying payloads only.
fn isTsIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_' or first == '$')) return false;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return false;
    }
    return true;
}

/// Duplicate every bare path with more than one destination into `out`, in
/// first-row order, for the `--json` report. The strings outlive the payload
/// module, so each is copied into the caller's allocator. On error, whatever
/// was already appended is released here.
fn collectAmbiguities(
    gpa: Allocator,
    by_path: anytype,
    fields: anytype,
    out: *[]Summary.Ambiguity,
) Allocator.Error!void {
    var collected: std.ArrayListUnmanaged(Summary.Ambiguity) = .empty;
    errdefer {
        for (collected.items) |ambiguity| {
            gpa.free(ambiguity.path);
            for (ambiguity.qualified_names) |name| gpa.free(name);
            gpa.free(ambiguity.qualified_names);
        }
        collected.deinit(gpa);
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (fields) |field| {
        const destinations = by_path.get(field.row.path) orelse unreachable;
        if (destinations.items.len <= 1) continue;
        if (seen.contains(field.row.path)) continue;
        try seen.put(gpa, field.row.path, {});

        const path_copy = try gpa.dupe(u8, field.row.path);
        var path_owned = true;
        errdefer if (path_owned) gpa.free(path_copy);
        const names = try gpa.alloc([]u8, destinations.items.len);
        var names_owned = true;
        var names_filled: usize = 0;
        errdefer {
            if (names_owned) {
                for (names[0..names_filled]) |name| gpa.free(name);
                gpa.free(names);
            }
        }
        for (destinations.items, names) |field_index, *name| {
            name.* = try gpa.dupe(u8, fields[field_index].qualified_name);
            names_filled += 1;
        }
        try collected.append(gpa, .{ .path = path_copy, .qualified_names = names });
        path_owned = false;
        names_owned = false;
    }
    out.* = try collected.toOwnedSlice(gpa);
}

/// Plan the members the resolver actually accepts, in wire-row order.
///
/// - A bare path with exactly ONE destination is the legacy spelling: it is
///   emitted bare unless a control owns that spelling (the resolver checks the
///   control table first) or the destination is conflicted.
/// - A path with TWO OR MORE destinations is refused bare, so each accepted
///   `<buffer>:<path>` spelling is emitted instead.
/// - A conflicted qualified name resolves to nothing under either spelling,
///   so neither is emitted.
/// - A pooled destination also emits its qualified spelling: only that one
///   takes `poolIndex`, while the bare name keeps base-member routing.
fn planIdentityMembers(
    gpa: Allocator,
    arena_gpa: Allocator,
    uniforms: *const UniformTable,
    strings: *const StringTable,
    rows: []const IdentityField,
    layout: ?*const layout_section.Block,
    planned: *std.ArrayListUnmanaged(PlannedMember),
    diag: ?*std.ArrayList(u8),
    summary: ?*Summary,
) !void {
    const Field = struct {
        row: IdentityField,
        qualified_name: []const u8,
        conflicted: bool = false,
    };
    var fields: std.ArrayListUnmanaged(Field) = .empty;
    defer fields.deinit(gpa);
    var by_qualified: std.StringHashMapUnmanaged(u32) = .empty;
    defer by_qualified.deinit(gpa);
    var by_path: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
    defer {
        var it = by_path.valueIterator();
        while (it.next()) |destinations| destinations.deinit(gpa);
        by_path.deinit(gpa);
    }

    for (rows) |row| {
        const qualified = try std.fmt.allocPrint(arena_gpa, "{s}:{s}", .{ row.buffer_name, row.path });
        if (by_qualified.get(qualified)) |index| {
            // A leaf-equal repeat is the compiler's dedupe; any physical
            // difference is a conflict and makes the name inert.
            const field = &fields.items[@as(usize, index)];
            if (!physicallyEqual(field.row, row)) field.conflicted = true;
            continue;
        }
        const index: u32 = @intCast(fields.items.len);
        try fields.append(gpa, .{ .row = row, .qualified_name = qualified });
        try by_qualified.put(gpa, qualified, index);
        const gop = try by_path.getOrPut(gpa, row.path);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(gpa, index);
    }

    if (summary) |facts| {
        for (fields.items) |field| {
            if (field.conflicted) facts.conflicts += 1;
        }
        try collectAmbiguities(gpa, &by_path, fields.items, &facts.ambiguities);
    }

    var controls: std.StringHashMapUnmanaged(void) = .empty;
    defer controls.deinit(gpa);
    for (uniforms.control_names.items) |id| {
        const name = strings.get(@fromBackingInt(@intCast(@as(u32, id))));
        if (name.len > 0) try controls.put(gpa, name, {});
    }

    for (fields.items) |field| {
        if (field.conflicted) continue;

        const destinations = by_path.get(field.row.path) orelse unreachable;
        if (destinations.items.len > 1) {
            try planned.append(gpa, .{
                .name = field.qualified_name,
                .quoted = true,
                .ts_type = try identityMemberType(gpa, arena_gpa, field.row, layout, diag),
            });
            continue;
        }

        const control_owns_bare = controls.contains(field.row.path);
        if (!control_owns_bare) {
            try planned.append(gpa, .{
                .name = field.row.path,
                .quoted = !isTsIdentifier(field.row.path),
                .ts_type = try identityMemberType(gpa, arena_gpa, field.row, layout, diag),
            });
        }
        const pooled = field.row.pooled != 0;
        if (control_owns_bare or pooled) {
            try planned.append(gpa, .{
                .name = field.qualified_name,
                .quoted = true,
                .ts_type = try identityMemberType(gpa, arena_gpa, field.row, layout, diag),
            });
        }
    }

    // Nested struct destinations are not identity leaves, so the loop above
    // cannot name them. The layout block can: emit each non-root struct under
    // its qualified `<buffer>:<path>` spelling, but only where exactly one
    // binding attached to that buffer resolves the path. The runtime collects
    // every binding for the buffer and answers `ambiguous` otherwise, so a
    // declaration that ignored the other bindings would accept a refused call.
    if (layout) |block| {
        var emitted: std.StringHashMapUnmanaged(void) = .empty;
        defer emitted.deinit(gpa);
        for (planned.items) |member| try emitted.put(gpa, member.name, {});

        var seen_buffer: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_buffer.deinit(gpa);
        for (fields.items, 0..) |field, field_index| {
            if (seen_buffer.contains(field.row.buffer_name)) continue;
            try seen_buffer.put(gpa, field.row.buffer_name, {});

            // Candidate destinations come from the identity rows (the facts
            // this generator has); all rows on one buffer name are compared
            // together, matching `bindingsForBuffer` on the runtime side.
            var candidates: std.ArrayListUnmanaged(u16) = .empty;
            defer candidates.deinit(gpa);
            for (fields.items[field_index..]) |other| {
                if (!std.mem.eql(u8, other.row.buffer_name, field.row.buffer_name)) continue;
                const binding_index = layoutBindingForRow(block, other.row) orelse continue;
                if (std.mem.indexOfScalar(u16, candidates.items, binding_index) != null) continue;
                try candidates.append(gpa, binding_index);
            }

            var walked: std.StringHashMapUnmanaged(void) = .empty;
            defer walked.deinit(gpa);
            for (candidates.items) |binding_index| {
                try planNestedStructs(
                    gpa,
                    arena_gpa,
                    block,
                    field.row.buffer_name,
                    candidates.items,
                    block.bindings[binding_index].root,
                    "",
                    &walked,
                    &emitted,
                    planned,
                    diag,
                );
            }
        }
    }
}

/// `export interface Buffers { "name": { pool: N; frameWritten: bool }; … }`
/// and `BufferName = keyof Buffers`, from the payload's buffer-name block —
/// the names `writeBuffer(p, name, …)` accepts (docs/plans/public-write-buffer.md).
/// Literal types, so a host can narrow on them; `never` when the payload
/// names nothing. Every name is quoted: a SJON name may carry a `-`.
fn emitBufferNames(
    gpa: Allocator,
    output: *std.ArrayList(u8),
    uniforms: *const UniformTable,
    strings: *const StringTable,
) !void {
    const names = uniforms.buffer_names.items;
    if (names.len == 0) {
        try output.appendSlice(gpa,
            \\
            \\export interface Buffers {}
            \\export type BufferName = never;
            \\
        );
        return;
    }
    try output.appendSlice(gpa, "\nexport interface Buffers {\n");
    for (names) |bn| {
        const name = strings.get(@fromBackingInt(@intCast(bn.name_string_id)));
        const line = try std.fmt.allocPrint(gpa, "  \"{s}\": {{ pool: {d}; frameWritten: {s} }};\n", .{
            name, bn.pool, if (bn.flags.frame_written) "true" else "false",
        });
        defer gpa.free(line);
        try output.appendSlice(gpa, line);
    }
    try output.appendSlice(gpa, "}\n\nexport type BufferName = keyof Buffers;\n");
    assert(std.mem.count(u8, output.items, "frameWritten:") == names.len);
}

/// `export interface Textures { "name": { pool: N; frameWritten: bool }; … }`
/// and `TextureName = keyof Textures`, from the payload's texture-name block —
/// the names `writeTexture(p, name, …)` and `getTextures(p)` expose (plan 04
/// D14). Literal types, quoted because a SJON name may carry a `-`.
fn emitTextureNames(
    gpa: Allocator,
    output: *std.ArrayList(u8),
    uniforms: *const UniformTable,
    strings: *const StringTable,
) !void {
    const names = uniforms.texture_names.items;
    if (names.len == 0) {
        try output.appendSlice(gpa,
            \\
            \\export interface Textures {}
            \\export type TextureName = never;
            \\
        );
        return;
    }
    try output.appendSlice(gpa, "\nexport interface Textures {\n");
    for (names) |tn| {
        const name = strings.get(@fromBackingInt(@intCast(tn.name_string_id)));
        const line = try std.fmt.allocPrint(gpa, "  \"{s}\": {{ pool: {d}; frameWritten: {s} }};\n", .{
            name, tn.pool, if (tn.flags.frame_written) "true" else "false",
        });
        defer gpa.free(line);
        try output.appendSlice(gpa, line);
    }
    try output.appendSlice(gpa, "}\n\nexport type TextureName = keyof Textures;\n");
    assert(std.mem.count(u8, output.items, "frameWritten:") == names.len + uniforms.buffer_names.items.len);
}

/// Record each field name's *last* flat occurrence, returning the field count.
///
/// Used only for an identity-free payload (an old one). Such a table can list
/// one buffer twice with disagreeing field maps; the interface collapses
/// duplicates to the last record (the legacy map's behaviour), because one TS
/// property cannot carry two types. A payload that carries the identity block
/// is planned from the canonical rows instead.
fn indexLastOccurrences(
    gpa: Allocator,
    uniforms: *const UniformTable,
    strings: *const StringTable,
    last_index: *std.StringHashMapUnmanaged(u32),
) !u32 {
    assert(last_index.count() == 0);

    var total_fields: u32 = 0;
    for (uniforms.bindings.items) |binding| {
        for (binding.fields) |field| {
            const field_name = strings.get(@fromBackingInt(@intCast(field.name_string_id)));
            try last_index.put(gpa, field_name, total_fields);
            total_fields += 1;
        }
    }

    assert(last_index.count() <= total_fields);
    return total_fields;
}

/// Write one `name: type;` line per surviving field, in table order.
fn emitFields(
    gpa: Allocator,
    output: *std.ArrayList(u8),
    uniforms: *const UniformTable,
    strings: *const StringTable,
    last_index: *const std.StringHashMapUnmanaged(u32),
    total_fields: u32,
) !void {
    assert(total_fields > 0);

    var index: u32 = 0;
    for (uniforms.bindings.items) |binding| {
        for (binding.fields) |field| {
            const field_name = strings.get(@fromBackingInt(@intCast(field.name_string_id)));
            const emit_here = (last_index.get(field_name) orelse unreachable) == index;
            index += 1;
            if (!emit_here) continue;
            // An array field (elem_count > 0) takes a whole flat value of
            // elem_count × element lanes — a plain number[] is the honest
            // type; the element tuple would claim one element's shape.
            const ts_type = if (field.elem_count > 0)
                "number[]"
            else
                uniformTypeToTypeScript(field.uniform_type);

            // Quote field names with dots (nested fields). The format string
            // must be comptime, so the branch is on the call, not the string.
            const line = if (std.mem.indexOf(u8, field_name, ".") != null)
                try std.fmt.allocPrint(gpa, "  \"{s}\": {s};\n", .{ field_name, ts_type })
            else
                try std.fmt.allocPrint(gpa, "  {s}: {s};\n", .{ field_name, ts_type });
            defer gpa.free(line);
            try output.appendSlice(gpa, line);
        }
    }

    assert(index == total_fields);
}

/// `name: number;` per named control, in slot order — a control is a
/// host-settable f32 (§4.1), so `number` is the whole type. An empty-string
/// entry is a reserved slot and emits nothing. Control names are WGSL
/// identifiers by compiler rule; a name carrying a dot (a hostile table) is
/// quoted, the same fallback emitFields uses.
fn emitControls(
    gpa: Allocator,
    output: *std.ArrayList(u8),
    uniforms: *const UniformTable,
    strings: *const StringTable,
) !void {
    for (uniforms.control_names.items) |id| {
        const name = strings.get(@fromBackingInt(@intCast(@as(u32, id))));
        if (name.len == 0) continue; // a reserved slot: unnamed, not settable
        const line = if (std.mem.indexOf(u8, name, ".") != null)
            try std.fmt.allocPrint(gpa, "  \"{s}\": number;\n", .{name})
        else
            try std.fmt.allocPrint(gpa, "  {s}: number;\n", .{name});
        defer gpa.free(line);
        try output.appendSlice(gpa, line);
    }
}

/// Map UniformType to TypeScript type string.
///
/// Pre-condition: uniform_type is a valid UniformType.
/// Post-condition: Returns a valid TypeScript type string.
fn uniformTypeToTypeScript(uniform_type: UniformType) []const u8 {
    return switch (uniform_type) {
        // Scalar types
        .f32, .i32, .u32 => "number",

        // Vector types (tuples)
        .vec2f, .vec2i, .vec2u => "[number, number]",
        .vec3f, .vec3i, .vec3u => "[number, number, number]",
        .vec4f, .vec4i, .vec4u => "[number, number, number, number]",

        // Matrix types (nested tuples, column-major)
        .mat3x3f => "[[number, number, number], [number, number, number], [number, number, number]]",
        .mat4x4f => "[[number, number, number, number], [number, number, number, number], [number, number, number, number], [number, number, number, number]]",

        // Unknown - use generic ArrayLike
        .unknown => "ArrayLike<number>",
    };
}

/// Write TypeScript definitions to file.
///
/// Pre-condition: path ends with .d.ts, content is valid TypeScript.
/// Post-condition: File is written or error returned.
pub fn writeToFile(io: std.Io, path: []const u8, content: []const u8) !void {
    // Pre-condition
    assert(path.len > 5); // At least "x.d.ts"
    assert(std.mem.endsWith(u8, path, ".d.ts"));

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    try file.writeStreamingAll(io, content);
}

/// Generate the sidecar content and write it, in that order.
///
/// Generation runs to completion in memory before the file is created, so a
/// payload whose identity metadata the reader refuses leaves neither a sidecar
/// nor a partial one. Returns the generator's or writer's error unchanged.
pub fn generateSidecar(gpa: Allocator, io: std.Io, bytecode: []const u8, path: []const u8) !void {
    var generated = try generateFromBytecodeWithDiagnostics(gpa, bytecode);
    defer generated.deinit(gpa);
    // A capped member is still written (as `never`) so the rest of the
    // sidecar stays usable; the guidance goes to the caller's stderr.
    if (generated.diagnostics.len > 0) std.debug.print("{s}", .{generated.diagnostics});
    try writeToFile(io, path, generated.source);
}

/// The `--types` compatibility spelling: write `<output>.d.ts` beside an
/// artifact the caller already produced, and report the path. This is the one
/// implementation render and compile call; `pngine types` uses the same
/// generator with its own output-name rule.
///
/// Pre-condition: `output` is a real path (callers reject a stream before any
/// work) and `bytecode` is a valid payload. Post-condition: returns 0 after
/// writing, or an exit code after printing its own message.
pub fn writeTypesSidecar(
    gpa: Allocator,
    io: std.Io,
    input_path: []const u8,
    output: []const u8,
    bytecode: []const u8,
) u8 {
    assert(!stdio.isStd(output));
    assert(bytecode.len > 0);

    const types_path = utils.deriveSiblingPath(gpa, output, ".d.ts") catch |err| {
        std.debug.print("Error: failed to derive types path: {}\n", .{err});
        return 5;
    };
    defer gpa.free(types_path);

    // A present-but-unreadable identity block is not a retryable generation
    // failure: the runtime refuses writes for that payload, so the sidecar
    // must refuse too. Generation finishes before the write, so no partial
    // file exists.
    generateSidecar(gpa, io, bytecode, types_path) catch |err| {
        const message = identityReadFailureMessage(gpa, input_path, types_path, err) catch null;
        if (message) |text| {
            defer gpa.free(text);
            std.debug.print("{s}", .{text});
        } else {
            std.debug.print("Error: failed to generate or write '{s}': {}\n", .{ types_path, err });
        }
        return 5;
    };

    std.debug.print("Generated: {s}\n", .{types_path});
    return 0;
}

/// A human-readable reason the identity reader refused a PRESENT block, or
/// null when `err` is not an identity-reader error.
///
/// These are the errors of `identity_section.zig`'s reader plus the header
/// location checks `format.parse` performs before it. The reason is what the
/// `--types` diagnostic shows beside the payload name; the error name stays
/// visible for a bug report.
pub fn identityReadFailureReason(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidIdentityMagic => "the identity block does not start with the PNID magic",
        error.UnsupportedIdentityVersion => "the identity block's version is unsupported",
        error.InvalidIdentityHeader => "the identity block's header is truncated",
        error.InvalidIdentityLength => "the identity block's declared length does not fit the uniform section",
        error.IdentityRowCountExceedsSection => "the identity row count does not fit the declared length",
        error.TruncatedIdentityRow => "the identity block is shorter than its declared length",
        error.IdentityStringOutOfRange => "an identity row names a string outside the payload's string table",
        error.IdentityNameEmpty => "an identity row names an empty buffer or path",
        error.IdentityNameMalformed => "an identity row has a malformed qualified name",
        error.InvalidIdentityPool => "an identity row has an unknown pool tag",
        error.InvalidIdentityLowerer => "an identity row has an unknown lowerer tag",
        error.InvalidIdentitySection => "the identity block is not where the header says it is",
        else => null,
    };
}

/// Format the `--types` diagnostic for a payload whose identity metadata
/// cannot be read: the payload name, the reader's reason, and the fact that
/// the sidecar was not written. Returns null (allocating nothing) when `err`
/// is not an identity-reader error. Caller owns the returned text.
pub fn identityReadFailureMessage(
    gpa: Allocator,
    payload_name: []const u8,
    sidecar_path: []const u8,
    err: anyerror,
) !?[]u8 {
    const reason = identityReadFailureReason(err) orelse return null;
    return try std.fmt.allocPrint(
        gpa,
        "Error: cannot read the uniform identity metadata in the payload for '{s}': " ++
            "{s} ({s}); the type sidecar '{s}' was not written\n",
        .{ payload_name, reason, @errorName(err), sidecar_path },
    );
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

/// Intern a name and return the raw u16 the wire structs carry
/// (`StringId` is a typed index; `name_string_id` fields are u16).
fn internU16(strings: *StringTable, name: []const u8) !u16 {
    return @backingInt(try strings.intern(testing.allocator, name));
}

/// One identity row for the generator's tests. Every name is borrowed from a
/// string literal; the generator copies none of them.
fn identityRow(
    buffer: []const u8,
    path: []const u8,
    uniform_type: UniformType,
    elem_count: u8,
    offset: u32,
    size: u32,
    pooled: u8,
) IdentityField {
    return .{
        .buffer_id = 0,
        .buffer_name = buffer,
        .path = path,
        .offset = offset,
        .size = size,
        .slice_offset = 0,
        .slice_size = 0,
        .uniform_type = @backingInt(uniform_type),
        .elem_count = elem_count,
        .pooled = pooled,
    };
}

// -- Unreadable identity metadata ------------------------------------------
//
// The sidecar's contract is "the names the resolver accepts". An ABSENT block
// is the only legacy signal; a present block that the reader refuses must fail
// `--types` (no fallback to legacy names the runtime would refuse) and must
// not create the sidecar. These fixtures are compiled payloads mutated in
// place, so the whole path is exercised through the generator the CLI calls.

/// A compiled fixture with a valid eight-row `PNID` block.
const identity_fixture_path = "tests/npm/fixtures/uniform-identities/graph_compose.pngb";

/// The declarations for the fixture with its identity rows removed but the
/// block still PRESENT (flag set, zero rows). Filled from the pinned run.
const EMPTY_IDENTITY_DTS =
    \\// Auto-generated by pngine - DO NOT EDIT
    \\// Uniform type definitions for setUniform() API
    \\
    \\import type { PngineInstance } from "pngine";
    \\
    \\export interface Uniforms {}
    \\export type UniformName = never;
    \\
    \\export interface Buffers {
    \\  "cubeVB": { pool: 1; frameWritten: false };
    \\  "uniforms": { pool: 1; frameWritten: true };
    \\  "vignette__ubuf": { pool: 1; frameWritten: true };
    \\}
    \\
    \\export type BufferName = keyof Buffers;
    \\
    \\export interface Textures {
    \\  "sceneColor": { pool: 1; frameWritten: false };
    \\  "sceneDepth": { pool: 1; frameWritten: false };
    \\}
    \\
    \\export type TextureName = keyof Textures;
    \\
    \\// The artifact's generated host surface, ready to apply to a loaded
    \\// instance: `const p = (await pngine(...)) as PngineTypes`.
    \\export type PngineTypes = PngineInstance<Uniforms, Buffers, Textures>;
    \\
;

fn readIdentityFixture(gpa: Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, identity_fixture_path, gpa, .limited(1 << 20));
}

fn identitySpan(bytes: []const u8) !format.IdentitySpan {
    return (try format.parse(bytes)).identity orelse error.TestExpectedIdentityBlock;
}

/// Insert `extra` immediately after the identity block's declared length and
/// move the animation-table offset with it: the bytes then sit inside the
/// uniform section, exactly where a future trailing extension would.
fn insertAfterIdentity(gpa: Allocator, bytes: []const u8, extra: []const u8) ![]u8 {
    const span = try identitySpan(bytes);
    const cut: usize = @as(usize, span.offset) + span.length;
    const out = try gpa.alloc(u8, bytes.len + extra.len);
    errdefer gpa.free(out);
    @memcpy(out[0..cut], bytes[0..cut]);
    @memcpy(out[cut..][0..extra.len], extra);
    @memcpy(out[cut + extra.len ..], bytes[cut..]);
    const old_anim = std.mem.readInt(u32, bytes[36..40], .little);
    std.mem.writeInt(u32, out[36..40], old_anim + @as(u32, @intCast(extra.len)), .little);
    return out;
}

/// Replace the fixture's identity block with a valid zero-row header and move
/// the animation-table offset back over the removed rows.
fn replaceIdentityWithEmpty(gpa: Allocator, bytes: []const u8) ![]u8 {
    const span = try identitySpan(bytes);
    const header_len: u32 = 12;
    const removed: usize = span.length - header_len;
    const out = try gpa.alloc(u8, bytes.len - removed);
    errdefer gpa.free(out);
    const at: usize = span.offset;
    @memcpy(out[0..at], bytes[0..at]);
    @memcpy(out[at..][0..4], "PNID");
    out[at + 4] = 1; // version
    out[at + 5] = 0; // reserved flags
    std.mem.writeInt(u16, out[at + 6 ..][0..2], 0, .little);
    std.mem.writeInt(u32, out[at + 8 ..][0..4], header_len, .little);
    @memcpy(out[at + header_len ..], bytes[at + span.length ..]);
    const old_anim = std.mem.readInt(u32, bytes[36..40], .little);
    std.mem.writeInt(u32, out[36..40], old_anim - @as(u32, @intCast(removed)), .little);
    return out;
}

/// A unique sidecar path in the build's scratch tree (no cwd changes).
fn tempSidecarPath(gpa: Allocator) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(std.testing.io, ".zig-cache/tmp");
    var random_bytes: [8]u8 = undefined;
    std.testing.io.random(&random_bytes);
    var suffix: [12]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&suffix, &random_bytes);
    return std.fmt.allocPrint(gpa, ".zig-cache/tmp/types-gen-{s}.d.ts", .{suffix});
}
