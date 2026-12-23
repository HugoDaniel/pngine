//! WASM execution and validation for validate command.
//!
//! Uses WAMR with AOT-compiled executor for native performance.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const format = pngine.format;
const build_options = @import("build_options");
const types = @import("types.zig");
const Options = types.Options;
const ValidationResult = types.ValidationResult;
const FrameResult = types.FrameResult;
const FrameDiff = types.FrameDiff;
const CommandInfo = types.CommandInfo;

// WAMR runtime for native WASM/AOT execution
const wamr = @import("wamr.zig");
const WamrRuntime = wamr.WamrRuntime;

const cmd_validator = @import("cmd_validator.zig");
const Validator = cmd_validator.Validator;
const symptom_diagnosis = @import("symptom_diagnosis.zig");
const wgsl_reflect = @import("wgsl_reflect.zig");
const control_args = @import("../control_args.zig");
const loader = @import("loader.zig");

const capabilities = pngine.capabilities;
const selection_facts = pngine.types.selection_facts;
const texture_layout = pngine.types.texture_layout;
/// The same descriptor reader `--html` uses to decide whether a write-texture
/// destination has a static extent. Sharing it is what makes the fact the
/// payload reader derives and the exporter's refusal the same rule.
const js_descriptors = @import("../js_descriptors.zig");

/// The registry rows one payload reaches. A bitset over the registry's own row
/// order, so both the per-payload lists and the container aggregate come out in
/// the same order `validate --json` prints.
const RequirementBits = std.StaticBitSet(capabilities.REQUIREMENTS.len);

// Embedded WASM executor for WAMR interpreter
// Note: AOT is not used for embedded scenarios because @embedFile puts data
// in read-only memory which can't be properly mmap'd for execution
const embedded_wasm = if (build_options.has_embedded_wasm)
    @embedFile("embedded_wasm")
else
    @as([]const u8, &.{});

/// Check if WASM execution is available.
pub fn isAvailable() bool {
    return WamrRuntime.isAvailable() and embedded_wasm.len > 0;
}

/// Validate bytecode structure and content.
///
/// `payloads` is the PNG container's payload listing (empty for every other
/// input kind). Each payload gets its own requirements; the result's
/// `requirements` is their union for a PNG, or the main module's own rows for
/// a bare payload. Both are computed before the header/deserialize checks can
/// return, so a payload that cannot be decoded still reports a requirement
/// instead of looking clean.
pub fn validateBytecode(
    gpa: Allocator,
    bytecode: []const u8,
    result: *ValidationResult,
    opts: *const Options,
    payloads: []const loader.Payload,
) !void {
    result.requirements_arena = std.heap.ArenaAllocator.init(gpa);
    const arena = result.requirements_arena.?.allocator();

    try collectPayloadReports(gpa, arena, result, payloads);

    const version = try checkHeader(gpa, bytecode, result) orelse {
        if (payloads.len == 0) {
            result.requirements = try pseudoRequirement(arena, "the input header is not a supported PNGB header");
        }
        return;
    };

    // Deserialize the full module for analysis
    const module = format.deserialize(gpa, bytecode) catch |err| {
        try result.errors.append(gpa, .{
            .code = "E004",
            .severity = .err,
            .message = switch (err) {
                error.InvalidMagic => "Invalid magic bytes",
                error.InvalidFormat => "Invalid bytecode format",
                error.OutOfMemory => "Out of memory during parsing",
                else => "Failed to parse bytecode",
            },
            .command_index = null,
        });
        result.status = .err;
        if (payloads.len == 0) {
            result.requirements = try pseudoRequirement(arena, "the PNGB payload could not be decoded");
        }
        return;
    };
    defer @constCast(&module).deinit(gpa);

    // Extract WGSL from module structure (WGSL Table → Data Section)
    try extractWgslFromModule(gpa, result, &module, opts.extract_wgsl);

    result.module_info = moduleInfoOf(&module, version);
    // A bare payload's requirements are its own; a PNG's are the union of its
    // payloads, which `collectPayloadReports` already built from the same module
    // when it is one of them.
    if (payloads.len == 0) {
        const own = try moduleRequirements(arena, &module);
        result.requirements = own.rows;
        if (own.unknown_reason != null) result.unknown = true;
    }
    try checkModuleContents(gpa, &module, result);
    try runWasmOrWarn(gpa, bytecode, result, opts);
}

/// One payload's requirement report, plus the fail-closed marker when its
/// instruction stream could not be fully decoded.
const ModuleRequirements = struct {
    rows: []const types.RequirementInfo,
    /// Non-null when R65's condition held. `rows` then ends with the
    /// `document.empty` marker carrying this sentence; the caller publishes it
    /// on the payload/container as `unknown: true` too.
    unknown_reason: ?[]const u8 = null,
};

/// One instruction-stream fact a requirement row is reached by.
const BytecodeScan = struct {
    bits: RequirementBits = .empty,
    facts: selection_facts.SelectionFactSet = selection_facts.SelectionFactSet.empty,
    unknown: ?UnknownInstruction = null,
};

/// Where and why a walk stopped being decodable. `truncated` separates a
/// named opcode whose operands ran past the bytecode end from an unnamed tag
/// (the tail is not a valid instruction either way). `kind` separates an
/// unnamed opcode from an unnamed `call_wasm_func` argument tag; in the latter
/// case `byte` is the argument tag and `offset` is that tag's own offset.
const UnknownInstruction = struct {
    offset: u32,
    byte: u8,
    kind: Kind = .opcode,
    truncated: bool = false,

    const Kind = enum { opcode, wasm_arg };
};

/// One `write_texture` awaiting its destination descriptor: the extent cannot
/// be resolved until every `create_texture` in the payload has been seen (the
/// exporter uses the LAST creation of an id, so a recreate replaces it).
const PendingTextureWrite = struct {
    texture_id: u32,
    write: texture_layout.WriteLayout,
    data_len: u64,
};

/// One payload's requirement row set: the opcodes its bytecode actually
/// reaches, the selection facts that choose fact-only sub-class rows, plus the
/// authored-limits row when the payload carries a limits table. WGSL `enable`
/// features are attributed to `resource.shader`, and the authored limits to
/// `device.limits`, exactly as `validate --json` does.
fn moduleRequirements(arena: Allocator, module: *const format.Module) !ModuleRequirements {
    var scan = try scanBytecode(arena, module);
    if (module.limits.count() > 0) scan.bits.set(capabilities.device_limits_index);
    var fact_it = scan.facts.iterator();
    while (fact_it.next()) |fact| scan.bits.set(capabilities.requirementIndexForFact(fact));

    var unknown_reason: ?[]const u8 = null;
    if (scan.unknown) |issue| {
        unknown_reason = switch (issue.kind) {
            .wasm_arg => try std.fmt.allocPrint(
                arena,
                "the instruction stream holds the unknown WASM argument tag 0x{X:0>2} at byte offset {d}; support cannot be established for this payload",
                .{ issue.byte, issue.offset },
            ),
            .opcode => if (issue.truncated)
                try std.fmt.allocPrint(
                    arena,
                    "the instruction at byte offset {d} (opcode 0x{X:0>2}) runs past the end of the bytecode; support cannot be established for this payload",
                    .{ issue.offset, issue.byte },
                )
            else
                try std.fmt.allocPrint(
                    arena,
                    "the instruction stream holds the unknown/reserved opcode 0x{X:0>2} at byte offset {d}; support cannot be established for this payload",
                    .{ issue.byte, issue.offset },
                ),
        };
    }

    // The compiler's own scanner, not a second parsing rule: a feature the
    // emitter recorded and one this reader sees must be the same list.
    var features: pngine.dsl_sjon.WgslFeatureList = .empty;
    var feature_names: []const []const u8 = &.{};
    if (scan.bits.isSet(capabilities.resource_shader_index)) {
        for (0..module.wgsl.count()) |wi| {
            const entry = module.wgsl.get(@intCast(wi)) orelse continue;
            const code = module.data.get(@fromBackingInt(@intCast(entry.data_id)));
            pngine.dsl_sjon.scanWgslFeatures(arena, code, &features) catch return error.OutOfMemory;
        }
        if (features.items.items.len > 0) {
            const names = try arena.alloc([]const u8, features.items.items.len);
            for (features.items.items, 0..) |feature, fi| names[fi] = feature;
            feature_names = names;
        }
    }

    const marker_count: usize = if (unknown_reason != null) 1 else 0;
    const rows = try arena.alloc(types.RequirementInfo, scan.bits.count() + marker_count);
    var it = scan.bits.iterator(.{});
    var n: usize = 0;
    while (it.next()) |row_index| {
        rows[n] = try requirementForRow(arena, row_index, module, feature_names);
        n += 1;
    }
    if (unknown_reason) |reason| {
        rows[n] = .{ .id = capabilities.EMPTY_REQUIREMENT_ID, .reason = reason };
    }
    return .{ .rows = rows, .unknown_reason = unknown_reason };
}

/// Walk the bytecode instruction by instruction (the same checked skipper the
/// writers use) and collect what the requirements need:
///
/// - every named opcode's registry row;
/// - the selection facts whose sub-class rows own no opcode (R63): the 20-byte
///   frame-inputs write, an omitted-`:size` write to a dynamically sized
///   texture, and a second `(frame …)`;
/// - R65's fail-closed taint: an unnamed/reserved opcode, a truncated
///   instruction or an unnamed `call_wasm_func` argument tag stops the walk
///   with an `UnknownInstruction` instead of returning the readable prefix as
///   if it were the whole report.
///
/// `OpCode` is non-exhaustive, so an unnamed tag would make `@tagName` panic;
/// the membership check fails closed before any cast.
fn scanBytecode(arena: Allocator, module: *const format.Module) !BytecodeScan {
    var scan: BytecodeScan = .{};
    const bc = module.bytecode;
    const len: u32 = @intCast(@min(bc.len, std.math.maxInt(u32)));

    // The LAST create_texture of an id is the live object (a recreate replaces
    // it), so later puts overwrite. A null value is a real answer: the blob has
    // no static extent (canvas/image-derived or malformed).
    var creates = std.AutoHashMapUnmanaged(u16, ?texture_layout.TextureDescriptor){};
    var pending = std.ArrayListUnmanaged(PendingTextureWrite).empty;
    var frame_count: u32 = 0;

    var pc: u32 = 0;
    while (pc < len) {
        const byte = bc[pc];
        if (!isNamedOpcode(byte)) {
            scan.unknown = .{ .offset = pc, .byte = byte };
            break;
        }
        const op: pngine.opcodes.OpCode = @fromBackingInt(@intCast(byte));
        const skip = pngine.wire_schema.skipParamsChecked(bc, pc + 1, op);
        if (skip.unknown_wasm_arg) |arg| {
            // An unnamed argument tag has no value width, so the rest of the
            // instruction is unreadable even though the lenient skipper would
            // land somewhere plausible. Same taint channel as an unknown opcode.
            scan.unknown = .{ .offset = arg.offset, .byte = arg.tag, .kind = .wasm_arg };
            break;
        }
        if (skip.truncated or skip.end <= pc or skip.end > len) {
            scan.unknown = .{ .offset = pc, .byte = byte, .truncated = true };
            break;
        }
        if (capabilities.requirementIndexForOpcode(op)) |row_index| scan.bits.set(row_index);

        const operands = bc[pc + 1 .. skip.end];
        var malformed = false;
        switch (op) {
            .define_frame => frame_count += 1,
            .create_texture => {
                if (decodeOperands(.create_texture, operands)) |p| {
                    if (std.math.cast(u16, p.v0)) |texture_id| {
                        const descriptor = js_descriptors.parseExplicitTextureDescriptor(
                            module.data.get(@fromBackingInt(@intCast(std.math.cast(u16, p.v1) orelse 0xFFFF))),
                        );
                        creates.put(arena, texture_id, descriptor) catch return error.OutOfMemory;
                    }
                } else |_| {
                    malformed = true;
                }
            },
            .write_time_uniform => {
                if (decodeOperands(.write_time_uniform, operands)) |p| {
                    // The shared boundary the emitter and flat.zig also ask:
                    // the 12/16-byte windows stay on the base `.time` row.
                    if (selection_facts.timeUniformSelectsFrameIndexes(p.v2))
                        scan.facts.insert(.runtime_input_frame_indexes);
                } else |_| {
                    malformed = true;
                }
            },
            .write_texture => {
                if (decodeOperands(.write_texture, operands)) |p| {
                    const has_size = (p.flags & (1 << 2)) != 0;
                    if (!has_size) {
                        // Presence bits are the only record of an authored
                        // value; mirror the dispatcher's decode exactly.
                        const write: texture_layout.WriteLayout = .{
                            .offset = p.offset,
                            .bytes_per_row = if ((p.flags & (1 << 0)) != 0) p.bytes_per_row else null,
                            .rows_per_image = if ((p.flags & (1 << 1)) != 0) p.rows_per_image else null,
                            .origin = .{ .x = p.origin_x, .y = p.origin_y, .z = p.origin_z },
                            .mip_level = p.mip_level,
                            .aspect = @fromBackingInt(@intCast(p.aspect)),
                            .size = null,
                        };
                        const data_len: u64 = if (std.math.cast(u16, p.data_id)) |data_id|
                            module.data.get(@fromBackingInt(@intCast(data_id))).len
                        else
                            0;
                        pending.append(arena, .{
                            .texture_id = p.texture_id,
                            .write = write,
                            .data_len = data_len,
                        }) catch return error.OutOfMemory;
                    }
                } else |_| {
                    malformed = true;
                }
            },
            else => {},
        }
        if (malformed) {
            scan.unknown = .{ .offset = pc, .byte = byte, .truncated = true };
            break;
        }
        pc = skip.end;
    }

    if (frame_count > 1) scan.facts.insert(.frame_structure_multi);

    // Resolve each omitted-:size write against the LAST descriptor the payload
    // created for its texture. A missing descriptor and a descriptor the shared
    // calculator refuses are the same fact: the static HTML page cannot name
    // the copy extent, so `queue.write-texture-dynamic-extent` is reached.
    for (pending.items) |write| {
        const descriptor: ?texture_layout.TextureDescriptor = if (std.math.cast(u16, write.texture_id)) |texture_id|
            creates.get(texture_id) orelse null
        else
            null;
        const resolved = if (descriptor) |d|
            switch (texture_layout.calculateWrite(d, write.write, write.data_len)) {
                .ok => true,
                .refuse => false,
            }
        else
            false;
        if (!resolved) scan.facts.insert(.write_texture_dynamic_extent);
    }

    return scan;
}

/// Decode one fixed-shape instruction's operands from its exact operand slice.
/// The slice comes from `skipParamsChecked`, so a failure here means the
/// skipper and the layout table disagreed — reported as a malformed boundary,
/// never a guessed operand.
fn decodeOperands(
    comptime op: pngine.opcodes.OpCode,
    operands: []const u8,
) !pngine.wire_schema.Operands(pngine.wire_schema.layoutOf(op)) {
    const Reader = struct {
        bytes: []const u8,
        pos: usize = 0,

        pub fn read_varint(self: *@This()) !u32 {
            const r = pngine.opcodes.decode_varint_safe(self.bytes[self.pos..]);
            if (r.len == 0 or self.pos + r.len > self.bytes.len) return error.Truncated;
            self.pos += r.len;
            return r.value;
        }

        pub fn read_byte(self: *@This()) !u8 {
            if (self.pos >= self.bytes.len) return error.Truncated;
            const byte = self.bytes[self.pos];
            self.pos += 1;
            return byte;
        }

        pub fn read_raw_u32(self: *@This()) !u32 {
            if (self.pos + 4 > self.bytes.len) return error.Truncated;
            const value = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
            self.pos += 4;
            return value;
        }
    };
    var reader = Reader{ .bytes = operands };
    return pngine.wire_schema.readOperands(pngine.wire_schema.layoutOf(op), &reader);
}

/// True iff `byte` is a named `OpCode`. `std.enums.fromInt` is not enough:
/// the enum is non-exhaustive (it has a `_` member), so `fromInt` hands back an
/// unnamed tag for any byte and `@tagName` panics on it.
fn isNamedOpcode(byte: u8) bool {
    inline for (@typeInfo(pngine.opcodes.OpCode).@"enum".field_values) |field_value| {
        if (field_value == byte) return true;
    }
    return false;
}

fn requirementForRow(
    arena: Allocator,
    row_index: usize,
    module: *const format.Module,
    owned_features: []const []const u8,
) !types.RequirementInfo {
    const row = capabilities.REQUIREMENTS[row_index];

    const features: []const []const u8 = if (row_index == capabilities.resource_shader_index) owned_features else &.{};

    var limits: []const types.LimitInfo = &.{};
    if (row_index == capabilities.device_limits_index) {
        const limit_count = module.limits.count();
        const built = try arena.alloc(types.LimitInfo, limit_count);
        for (0..limit_count) |i| {
            const entry = module.limits.entries.items[i];
            // `limits_table.deserialize` validates the table's shape but not
            // that each name id is inside the string table, and
            // `StringTable.get` asserts its precondition. A payload body is
            // hostile input: report the unreadable fact as the
            // `document.empty` pseudo requirement instead of aborting.
            if (entry.name_string_id >= module.strings.count()) {
                return .{
                    .id = capabilities.EMPTY_REQUIREMENT_ID,
                    .reason = try arena.dupe(u8, "the authored device-limits table names a string id outside the string table"),
                };
            }
            built[i] = .{
                .name = try arena.dupe(u8, module.strings.get(@fromBackingInt(@intCast(entry.name_string_id)))),
                .value = entry.value,
            };
        }
        limits = built;
    }

    return .{
        .id = row.id,
        .features = features,
        .limits = limits,
        .plugins = row.plugins,
        .abi = row.abi_requirements,
    };
}

/// The `document.empty` pseudo requirement, carrying the reason no row could be
/// read. The id is never a row, so a reader can tell a failed decode from a
/// clean bill of health.
fn pseudoRequirement(arena: Allocator, reason: []const u8) ![]const types.RequirementInfo {
    const rows = try arena.alloc(types.RequirementInfo, 1);
    rows[0] = .{
        .id = capabilities.EMPTY_REQUIREMENT_ID,
        .reason = try arena.dupe(u8, reason),
    };
    return rows;
}

/// Build one `payloads[]` entry per container payload and the container-level
/// union. Only a PNGB payload can become a document: a non-PNGB kind keeps an
/// explicit reason beside an empty list, and a PNGB body the compiler cannot
/// decode becomes `document.empty` with its reason.
fn collectPayloadReports(
    gpa: Allocator,
    arena: Allocator,
    result: *ValidationResult,
    payloads: []const loader.Payload,
) !void {
    if (payloads.len == 0) return;

    const reports = try arena.alloc(types.PayloadInfo, payloads.len);
    for (payloads, 0..) |payload, i| {
        var report: types.PayloadInfo = .{ .kind = payload.kind, .version = payload.version };
        if (payload.skipped) {
            // A carrier the walker listed instead of yielding has no body to
            // read: it is a payload row that reaches no registry row, never a
            // reason to omit it from the listing.
            const reason = payload.reason orelse "the payload carrier was skipped";
            report.reason = reason;
            report.requirements = try pseudoRequirement(arena, reason);
            reports[i] = report;
            continue;
        }
        if (!std.mem.eql(u8, &payload.kind, "PNGB")) {
            report.reason = payload.reason orelse "the payload is not a PNGB document";
            reports[i] = report;
            continue;
        }
        const body = payload.body orelse {
            report.requirements = try pseudoRequirement(arena, payload.reason orelse "the PNGB payload could not be read");
            reports[i] = report;
            continue;
        };
        var module = format.deserialize(gpa, body) catch {
            report.requirements = try pseudoRequirement(arena, "the PNGB payload could not be decoded");
            reports[i] = report;
            continue;
        };
        defer @constCast(&module).deinit(gpa);
        const own = try moduleRequirements(arena, &module);
        report.requirements = own.rows;
        if (own.unknown_reason) |reason| {
            report.unknown = true;
            report.reason = reason;
        }
        reports[i] = report;
    }

    // The container-level flag carries every payload's taint forward: a
    // consumer that reads only the top level must not miss an unknown payload.
    for (reports) |report| {
        if (report.unknown) result.unknown = true;
    }
    result.payloads = reports;
    result.requirements = try aggregateRequirements(arena, reports);
}

/// The union of every payload's requirements, in registry order. An
/// undecodable payload contributes `document.empty` (never hidden); a
/// container whose payloads all report nothing fails closed with the pseudo
/// requirement rather than an empty array.
fn aggregateRequirements(arena: Allocator, payloads: []const types.PayloadInfo) ![]const types.RequirementInfo {
    var bits: RequirementBits = .empty;
    var undecodable: ?[]const u8 = null;
    for (payloads) |payload| {
        for (payload.requirements) |requirement| {
            if (std.mem.eql(u8, requirement.id, capabilities.EMPTY_REQUIREMENT_ID)) {
                if (undecodable == null) undecodable = requirement.reason orelse "a payload could not be decoded";
            } else if (capabilities.requirementIndexForId(requirement.id)) |row_index| {
                bits.set(row_index);
            }
        }
    }

    if (bits.count() == 0) {
        return pseudoRequirement(arena, undecodable orelse "no payload in this container reports an execution requirement the registry classifies");
    }

    const rows = try arena.alloc(types.RequirementInfo, bits.count() + @as(usize, if (undecodable != null) 1 else 0));
    var it = bits.iterator(.{});
    var n: usize = 0;
    while (it.next()) |row_index| {
        const row = capabilities.REQUIREMENTS[row_index];
        const aggregate = try mergedLimits(arena, payloads, row.id);
        rows[n] = .{
            .id = row.id,
            .features = try mergedFeatures(arena, payloads, row.id),
            .limits = aggregate.limits,
            .conflicts = aggregate.conflicts,
            .plugins = row.plugins,
            .abi = row.abi_requirements,
        };
        n += 1;
    }
    if (undecodable) |reason| {
        rows[n] = .{
            .id = capabilities.EMPTY_REQUIREMENT_ID,
            .reason = try arena.dupe(u8, reason),
        };
    }
    return rows;
}

/// Every feature the payloads' `resource.shader` rows carry, deduplicated in
/// first-seen order. The strings are already arena-owned by the payload rows.
fn mergedFeatures(arena: Allocator, payloads: []const types.PayloadInfo, id: []const u8) ![]const []const u8 {
    var merged: std.ArrayListUnmanaged([]const u8) = .empty;
    for (payloads) |payload| {
        for (payload.requirements) |requirement| {
            if (!std.mem.eql(u8, requirement.id, id)) continue;
            for (requirement.features) |feature| {
                var seen = false;
                for (merged.items) |existing| {
                    if (std.mem.eql(u8, existing, feature)) seen = true;
                }
                if (!seen) try merged.append(arena, feature);
            }
        }
    }
    return merged.items;
}

const LimitAggregate = struct {
    limits: []const types.LimitInfo = &.{},
    conflicts: []const types.LimitConflict = &.{},
};

/// One payload's demand for one authored limit.
const LimitDemand = struct {
    name: []const u8,
    value: u64,
    payload: u32,
};

/// Every authored limit the payloads' rows carry, deduplicated by name. The
/// aggregate keeps the LARGER value when two payloads demand different ones
/// (R70) and records the disagreement in `conflicts`; silently keeping the
/// first value would be order-dependent and could drop the stronger
/// requirement. A payload with no limits contributes nothing.
fn mergedLimits(arena: Allocator, payloads: []const types.PayloadInfo, id: []const u8) !LimitAggregate {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var demands: std.ArrayListUnmanaged(LimitDemand) = .empty;

    for (payloads, 0..) |payload, payload_index| {
        for (payload.requirements) |requirement| {
            if (!std.mem.eql(u8, requirement.id, id)) continue;
            for (requirement.limits) |limit| {
                var known = false;
                for (names.items) |existing| {
                    if (std.mem.eql(u8, existing, limit.name)) known = true;
                }
                if (!known) try names.append(arena, limit.name);
                try demands.append(arena, .{
                    .name = limit.name,
                    .value = limit.value,
                    .payload = @intCast(payload_index),
                });
            }
        }
    }

    var limits: std.ArrayListUnmanaged(types.LimitInfo) = .empty;
    var conflicts: std.ArrayListUnmanaged(types.LimitConflict) = .empty;
    for (names.items) |name| {
        var maximum: u64 = 0;
        var first_value: ?u64 = null;
        var distinct: usize = 0;
        for (demands.items) |demand| {
            if (!std.mem.eql(u8, demand.name, name)) continue;
            if (demand.value > maximum) maximum = demand.value;
            if (first_value == null) {
                first_value = demand.value;
                distinct = 1;
            } else if (demand.value != first_value.?) {
                distinct = 2;
            }
        }
        try limits.append(arena, .{ .name = name, .value = maximum });
        if (distinct < 2) continue;

        // Distinct values ascending, each paired with the first payload that
        // demanded it. `values`/`payloads` are parallel arrays.
        var values: std.ArrayListUnmanaged(u64) = .empty;
        for (demands.items) |demand| {
            if (!std.mem.eql(u8, demand.name, name)) continue;
            var seen = false;
            for (values.items) |existing| {
                if (existing == demand.value) seen = true;
            }
            if (!seen) {
                try values.append(arena, demand.value);
            }
        }
        // Insertion sort: the limit tables are tiny (a handful of names), and
        // a stable ascending order makes the JSON deterministic.
        var i: usize = 1;
        while (i < values.items.len) : (i += 1) {
            const value = values.items[i];
            var j = i;
            while (j > 0 and values.items[j - 1] > value) : (j -= 1) {
                values.items[j] = values.items[j - 1];
            }
            values.items[j] = value;
        }
        const conflict_payloads = try arena.alloc(u32, values.items.len);
        for (values.items, 0..) |value, value_index| {
            for (demands.items) |demand| {
                if (demand.value != value) continue;
                if (!std.mem.eql(u8, demand.name, name)) continue;
                conflict_payloads[value_index] = demand.payload;
                break;
            }
        }
        try conflicts.append(arena, .{
            .limit = name,
            .values = values.items,
            .payloads = conflict_payloads,
        });
    }
    return .{ .limits = limits.items, .conflicts = conflicts.items };
}

/// The `"module"` block of the report: pure projection of the parsed module.
fn moduleInfoOf(module: *const format.Module, version: u16) types.ModuleInfo {
    return .{
        .version = version,
        .has_executor = module.hasEmbeddedExecutor(),
        .executor_size = @intCast(module.executor.len),
        .bytecode_size = @intCast(module.bytecode.len),
        .strings_count = @intCast(module.strings.strings.items.len),
        .data_blobs_count = @intCast(module.data.blobs.items.len),
        .wgsl_entries_count = @intCast(module.wgsl.entries.items.len),
        .uniform_entries_count = @intCast(module.uniforms.bindings.items.len),
        .has_animation = module.animation.hasAnimation(),
        .scene_count = if (module.animation.info) |info| @intCast(info.scenes.len) else 0,
    };
}

/// Run the bytecode under WAMR, downgrading every failure to a W100 warning.
///
/// A run that cannot happen is not the same as a program that is wrong: the
/// static checks above already passed, so an unavailable or failing runtime
/// costs coverage, not validity. Hence warning, never error.
fn runWasmOrWarn(
    gpa: Allocator,
    bytecode: []const u8,
    result: *ValidationResult,
    opts: *const Options,
) !void {
    if (isAvailable()) {
        // Provenance (VGPU-03): the command evidence in this report comes from
        // the CPU/WAMR executor, not the recording fake and not a GPU device.
        // Set before execution so a partial run is still attributed to the path
        // that produced it; the W100 warning reports any execution failure.
        result.device = .wamr;
        executeWasm(gpa, bytecode, result, opts) catch |err| {
            try result.warnings.append(gpa, .{
                .code = "W100",
                .severity = .warning,
                .message = switch (err) {
                    error.InitFailed => "WASM runtime init failed",
                    error.ParseFailed => "WASM parse failed",
                    error.LoadFailed => "WASM load failed",
                    error.InstantiateFailed => "WASM instantiate failed",
                    error.FunctionNotFound => "WASM function not found",
                    error.CallFailed => "WASM call failed",
                    error.MemoryAccessFailed => "WASM memory access failed",
                    error.NotAvailable => "WASM runtime not available",
                    else => "WASM execution failed",
                },
                .command_index = null,
            });
            if (result.status == .ok) result.status = .warning;
        };
        return;
    }

    // Why it could not run is only worth saying when the user asked for detail.
    if (!opts.quiet and opts.verbose) {
        try result.warnings.append(gpa, .{
            .code = "W100",
            .severity = .warning,
            .message = if (!WamrRuntime.isAvailable())
                "WAMR not available at compile time"
            else
                "No embedded WASM executor",
            .command_index = null,
        });
        if (result.status == .ok) result.status = .warning;
    }
}

/// Check the PNGB header before anything tries to deserialize it.
///
/// Returns the format version, or null when the header is unusable — in which
/// case `result` already carries the error and the caller must stop. Splitting
/// this out is what keeps the three near-identical bail-outs from making the
/// rest of `validateBytecode` hard to see.
fn checkHeader(
    gpa: Allocator,
    bytecode: []const u8,
    result: *ValidationResult,
) !?u16 {
    const fatal = struct {
        fn f(a: Allocator, r: *ValidationResult, code: []const u8, msg: []const u8) !void {
            try r.errors.append(a, .{
                .code = code,
                .severity = .err,
                .message = msg,
                .command_index = null,
            });
            r.status = .err;
        }
    }.f;

    if (bytecode.len < format.HEADER_SIZE) {
        try fatal(gpa, result, "E001", "Bytecode too small - missing header");
        return null;
    }
    if (!std.mem.eql(u8, bytecode[0..4], format.MAGIC)) {
        try fatal(gpa, result, "E002", "Invalid magic bytes - not a PNGB file");
        return null;
    }

    const version = std.mem.readInt(u16, bytecode[4..6], .little);
    // 0, and 1 for an executor-less guarded payload (D6) — inspect is a
    // reader of the field like every other one.
    if (!format.versionSupported(version)) {
        try fatal(gpa, result, "E003", "Unsupported PNGB version");
        return null;
    }

    std.debug.assert(bytecode.len >= format.HEADER_SIZE);
    return version;
}

/// Warn about a module that parsed cleanly but has nothing in it.
fn checkModuleContents(
    gpa: Allocator,
    module: *const format.Module,
    result: *ValidationResult,
) !void {
    const warn = struct {
        fn f(a: Allocator, r: *ValidationResult, code: []const u8, msg: []const u8) !void {
            try r.warnings.append(a, .{
                .code = code,
                .severity = .warning,
                .message = msg,
                .command_index = null,
            });
            if (r.status == .ok) r.status = .warning;
        }
    }.f;

    if (module.bytecode.len == 0) try warn(gpa, result, "W001", "Empty bytecode section");
    if (module.wgsl.entries.items.len == 0) try warn(gpa, result, "W002", "No WGSL shaders defined");
}

/// Execute WASM to capture command buffer output.
///
/// Runs init phase once, then executes multiple frames based on opts.frame_indices.
/// Collects per-frame results and performs diff analysis for animation debugging.
///
/// Complexity: O(init_commands + sum(frame_commands))
///
/// Pre-condition: bytecode is valid PNGB format
/// Post-condition: result contains all frame data and validation issues
fn executeWasm(
    gpa: Allocator,
    bytecode: []const u8,
    result: *ValidationResult,
    opts: *const Options,
) !void {
    // Pre-conditions
    std.debug.assert(bytecode.len >= format.HEADER_SIZE);
    std.debug.assert(opts.frame_indices.len > 0);

    wamr.WamrRuntime.setVerbose(opts.verbose);

    // 1MB stack and 1MB heap.
    var runtime = try WamrRuntime.init(gpa, 1024 * 1024, 1024 * 1024);
    defer runtime.deinit();

    const module = try loadIntoRuntime(gpa, &runtime, bytecode);
    defer @constCast(&module).deinit(gpa);

    var validator = Validator.init(gpa);
    defer validator.deinit();
    try configureValidator(&validator, &runtime, &module);

    // Init runs first and UNCONDITIONALLY: the frame phase depends on the
    // resources it creates, and the executor's `frame()` refuses (status 1)
    // before `init()`. `--phase` selects what the REPORT shows — both output
    // layers filter on it — not what runs; gating init on it here made
    // `--phase frame` report "[E011] WASM frame() returned error" on every
    // valid document. A non-zero return from either phase is fatal, so both
    // report it and stop.
    if (!try runInitPhase(gpa, &runtime, &validator, result)) return;

    // `--control` lands AFTER init (which restored the authored defaults) and
    // BEFORE frame(): the §6.6 order. One f32 per slot at
    // `getControlPtr() + 4 * slot`; slot 0 is `frame()`'s time and is never
    // written here (resolve() cannot produce it — `time` is not in the name
    // block).
    try applyControls(&runtime, opts.controls.slice());

    if (opts.phase == .frame or opts.phase == .both) {
        if (!try runFramePhases(gpa, &runtime, &validator, result, opts)) return;
    }

    try collectFindings(gpa, &validator, result, opts);

    // Post-condition: frame_results populated if frame phase was run
    if (opts.phase == .frame or opts.phase == .both) {
        std.debug.assert(result.frame_results.items.len > 0 or result.status == .err);
    }
}

/// Copy the bytecode and its data section into WASM memory, and hand back the
/// deserialized module (which the caller owns).
fn loadIntoRuntime(
    gpa: Allocator,
    runtime: *WamrRuntime,
    bytecode: []const u8,
) !format.Module {
    std.debug.assert(bytecode.len >= format.HEADER_SIZE);

    try runtime.loadModule(embedded_wasm);
    runtime.linkLogFunction() catch {}; // host log is optional

    const bytecode_ptr = try runtime.callGetPtr("getBytecodePtr");
    const data_ptr = try runtime.callGetPtr("getDataPtr");

    try runtime.writeMemory(bytecode_ptr, bytecode);
    try runtime.callSetLen("setBytecodeLen", @intCast(bytecode.len));

    const module = try format.deserialize(gpa, bytecode);
    errdefer @constCast(&module).deinit(gpa);

    // The data section runs to the WGSL table, or to end-of-file when there
    // isn't one.
    const data_offset = module.header.data_section_offset;
    const data_end = if (module.header.wgsl_table_offset > 0)
        module.header.wgsl_table_offset
    else
        @as(u32, @intCast(bytecode.len));

    if (data_end > data_offset) {
        const data_section = bytecode[data_offset..data_end];
        try runtime.writeMemory(data_ptr, data_section);
        try runtime.callSetLen("setDataLen", @intCast(data_section.len));
    }

    return module;
}

/// Give the validator the two things it cannot derive from the command stream:
/// the WASM memory the descriptors live in, and which buffers carry uniforms.
fn configureValidator(
    validator: *Validator,
    runtime: *WamrRuntime,
    module: *const format.Module,
) !void {
    // Enables E004 bounds checking and E006 descriptor parsing. Without it both
    // are skipped rather than reported wrongly.
    if (runtime.getMemory()) |mem| {
        validator.setWasmMemory(mem);
    } else |_| {}

    // W009: buffers with uniform fields may conflict with the setUniform() API.
    if (module.uniforms.bindings.items.len > 0) {
        var buffer_ids: [64]u16 = undefined;
        const count = @min(module.uniforms.bindings.items.len, 64);
        for (module.uniforms.bindings.items[0..count], 0..) |binding, i| {
            buffer_ids[i] = binding.buffer_id;
        }
        try validator.setUniformBufferIds(buffer_ids[0..count]);
    }
}

/// Run `init()` and validate the commands it produced.
///
/// Returns false when init failed, meaning the caller must stop: everything
/// downstream assumes the resources it creates exist.
fn runInitPhase(
    gpa: Allocator,
    runtime: *WamrRuntime,
    validator: *Validator,
    result: *ValidationResult,
) !bool {
    if (try runtime.callInit() != 0) {
        try result.errors.append(gpa, .{
            .code = "E010",
            .severity = .err,
            .message = "WASM init() returned error",
            .command_index = null,
        });
        result.status = .err;
        return false;
    }

    const cmd_ptr = try runtime.callGetPtr("getCommandPtr");
    const cmd_len = try runtime.callGetPtr("getCommandLen");
    if (cmd_len > 0) {
        const cmd_data = try runtime.readMemory(cmd_ptr, cmd_len);
        result.init_commands = try cmd_validator.parseCommands(gpa, cmd_data);
        try validator.validate(result.init_commands);
        try crossValidateWgslPipelines(gpa, result);
    }
    return true;
}

/// Write the host's `--control` values into the browser executor's table
/// through `getControlPtr()` (plan §6.6). After `init()` so the authored
/// defaults are already loaded (a write before init is lost by contract), and
/// before any `frame()`. Slot 0 is the frame's time; `resolve()` cannot name
/// it, and this refuses a slot outside the table rather than write past it.
fn applyControls(runtime: *WamrRuntime, controls: []const control_args.Resolved) !void {
    if (controls.len == 0) return;

    const table = try runtime.callGetPtr("getControlPtr");
    const memory = try runtime.getMemory();
    for (controls) |control| {
        // The compiler caps a document at 64 controls; a name block that
        // points past that is malformed, and writing at 4*slot could land in
        // the executor's own tables. Refuse, never write.
        if (control.slot == 0 or control.slot > pngine.opcodes.MAX_CONTROLS) return error.InvalidControlSlot;
        const offset = table + 4 * @as(u32, control.slot);
        if (offset + 4 > memory.len) return error.MemoryAccessFailed;
        const bits: u32 = @bitCast(control.value);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, bits, .little);
        try runtime.writeMemory(offset, &bytes);
    }
}

/// Run `frame()` once per requested frame index, and diff them if there is more
/// than one.
///
/// Returns false when a frame failed, for the same reason `runInitPhase` does.
fn runFramePhases(
    gpa: Allocator,
    runtime: *WamrRuntime,
    validator: *Validator,
    result: *ValidationResult,
    opts: *const Options,
) !bool {
    const max_frames: u32 = @min(@as(u32, @intCast(opts.frame_indices.len)), 100);

    for (0..max_frames) |frame_loop_idx| {
        const frame_idx = opts.frame_indices[frame_loop_idx];
        const frame_time = opts.time + @as(f32, @floatFromInt(frame_idx)) * opts.time_step;

        if (try runtime.callFrame(frame_time, opts.width, opts.height) != 0) {
            try result.errors.append(gpa, .{
                .code = "E011",
                .severity = .err,
                .message = "WASM frame() returned error",
                .command_index = null,
            });
            result.status = .err;
            return false;
        }

        const cmd_ptr = try runtime.callGetPtr("getCommandPtr");
        const cmd_len = try runtime.callGetPtr("getCommandLen");
        if (cmd_len == 0) continue;

        const cmd_data = try runtime.readMemory(cmd_ptr, cmd_len);
        const frame_commands = try cmd_validator.parseCommands(gpa, cmd_data);
        // Owned by nobody until the append lands: a failing append leaked it
        // (`ValidationResult.deinit` frees only what is IN frame_results).
        errdefer gpa.free(frame_commands);

        try result.frame_results.append(gpa, .{
            .frame_index = frame_idx,
            .time = frame_time,
            .commands = frame_commands,
            .draw_count = countDrawCalls(frame_commands),
            .dispatch_count = countDispatchCalls(frame_commands),
        });

        // Only frame 0 feeds the main validator, which already carries the
        // resources init created; `frame_commands` stays the single-frame view
        // the report has always exposed.
        if (frame_loop_idx == 0) {
            result.frame_commands = frame_commands;
            try validator.validate(frame_commands);
        }
    }

    if (result.frame_results.items.len > 1) {
        result.frame_diff = analyzeFrameDiff(result.frame_results.items);
    }
    return true;
}

/// Move everything the validator accumulated into the report.
fn collectFindings(
    gpa: Allocator,
    validator: *Validator,
    result: *ValidationResult,
    opts: *const Options,
) !void {
    // The two severity enums are distinct types (the validator's `Severity` vs
    // ValidationIssue's inline one), so each arm names its own tag rather than
    // forwarding `issue.severity`.
    for (validator.issues.items) |issue| {
        if (issue.severity == .err) {
            try result.errors.append(gpa, .{
                .code = issue.code,
                .severity = .err,
                .message = issue.message,
                .command_index = issue.command_index,
            });
        } else {
            try result.warnings.append(gpa, .{
                .code = issue.code,
                .severity = .warning,
                .message = issue.message,
                .command_index = issue.command_index,
            });
        }
    }

    if (validator.hasErrors()) {
        result.status = .err;
    } else if (validator.warningCount() > 0 and result.status == .ok) {
        result.status = .warning;
    }

    result.resource_counts = validator.getResourceCounts();
    result.draw_count = validator.draw_count;
    result.dispatch_count = validator.dispatch_count;
    result.likely_causes = validator.analyzeLikelyCauses();

    if (opts.symptom != .none) {
        const symptom = switch (opts.symptom) {
            .black => symptom_diagnosis.Symptom.black,
            .colors => symptom_diagnosis.Symptom.colors,
            .blend => symptom_diagnosis.Symptom.blend,
            .flicker => symptom_diagnosis.Symptom.flicker,
            .geometry => symptom_diagnosis.Symptom.geometry,
            .none => symptom_diagnosis.Symptom.none,
        };
        result.diagnosis = symptom_diagnosis.diagnose(
            symptom,
            result.init_commands,
            result.frame_commands,
            validator,
        );
    }
}

/// Count DRAW and DRAW_INDEXED commands in a command list.
///
/// Complexity: O(n) where n = commands.len
///
/// Post-condition: Result <= commands.len
pub fn countDrawCalls(commands: []const CommandInfo) u32 {
    // Pre-condition: commands is bounded
    std.debug.assert(commands.len <= 10000);

    var count: u32 = 0;
    for (commands) |cmd| {
        if (cmd.cmd == .draw or cmd.cmd == .draw_indexed) {
            count += 1;
        }
    }

    // Post-condition: count cannot exceed input length
    std.debug.assert(count <= commands.len);
    return count;
}

/// Count DISPATCH commands in a command list.
///
/// Complexity: O(n) where n = commands.len
///
/// Post-condition: Result <= commands.len
pub fn countDispatchCalls(commands: []const CommandInfo) u32 {
    // Pre-condition: commands is bounded
    std.debug.assert(commands.len <= 10000);

    var count: u32 = 0;
    for (commands) |cmd| {
        if (cmd.cmd == .dispatch) {
            count += 1;
        }
    }

    // Post-condition: count cannot exceed input length
    std.debug.assert(count <= commands.len);
    return count;
}

/// Analyze differences between frames for animation debugging.
///
/// Complexity: O(n) where n = max(frames[0].commands.len, frames[last].commands.len)
///
/// Detects:
/// - Whether time values are changing (animation working)
/// - Whether draw counts are consistent
/// - Static vs varying command patterns
///
/// Pre-condition: frames.len >= 2
/// Post-condition: static_command_count + varying_command_count <= max commands in any frame
pub fn analyzeFrameDiff(frames: []const FrameResult) FrameDiff {
    // Pre-conditions
    std.debug.assert(frames.len >= 2);
    std.debug.assert(frames.len <= 100); // Bounded by max frames limit

    // Check if times are varying
    var time_is_varying = false;
    const first_time = frames[0].time;
    for (frames[1..]) |fr| {
        if (fr.time != first_time) {
            time_is_varying = true;
            break;
        }
    }

    // Check if draw counts are consistent
    var draw_counts_consistent = true;
    const first_draw_count = frames[0].draw_count;
    for (frames[1..]) |fr| {
        if (fr.draw_count != first_draw_count) {
            draw_counts_consistent = false;
            break;
        }
    }

    // Count static vs varying commands (compare first and last frame)
    var static_count: u32 = 0;
    var varying_count: u32 = 0;

    const first_cmds = frames[0].commands;
    const last_cmds = frames[frames.len - 1].commands;

    if (first_cmds.len == last_cmds.len) {
        for (first_cmds, last_cmds) |c1, c2| {
            if (c1.cmd == c2.cmd) {
                static_count += 1;
            } else {
                varying_count += 1;
            }
        }
    } else {
        // Different command counts means significant variation
        varying_count = @intCast(@max(first_cmds.len, last_cmds.len));
    }

    // Generate summary message
    const summary: []const u8 = if (!time_is_varying)
        "Time values identical across frames - animation may not be working"
    else if (!draw_counts_consistent)
        "Draw counts vary between frames - check for conditional rendering issues"
    else
        "Animation appears to be working correctly";

    const result: FrameDiff = .{
        .static_command_count = static_count,
        .varying_command_count = varying_count,
        .time_is_varying = time_is_varying,
        .draw_counts_consistent = draw_counts_consistent,
        .summary = summary,
    };

    // Post-condition: counts are bounded by max command count
    const max_cmds: u32 = @intCast(@max(first_cmds.len, last_cmds.len));
    std.debug.assert(result.static_command_count + result.varying_command_count <= max_cmds + 1);

    return result;
}

/// Extract WGSL source from the PNGB module structure.
///
/// Reads shader code from the WGSL Table → Data Section mapping in the module,
/// not from WASM memory. This is more reliable because the WASM executor may
/// use wgsl_id (table index) vs data_id (section index) differently.
///
/// Complexity: O(wgsl_count * source_size) for parsing
///
/// Pre-condition: module has been deserialized
/// Post-condition: result.wgsl_shaders populated with parsed info
fn extractWgslFromModule(
    gpa: Allocator,
    result: *ValidationResult,
    module: *const format.Module,
    extract_source: bool,
) !void {
    // Pre-conditions
    std.debug.assert(result.wgsl_shader_count == 0); // Fresh start

    // One arena for every shader's reflection, owned by the result.
    if (result.wgsl_arena == null) {
        result.wgsl_arena = std.heap.ArenaAllocator.init(gpa);
    }
    const arena = result.wgsl_arena.?.allocator();

    // Iterate through WGSL table entries
    const wgsl_count = module.wgsl.count();
    for (0..wgsl_count) |wgsl_id_usize| {
        const wgsl_id: u16 = @intCast(wgsl_id_usize);

        // Get WGSL table entry
        const entry = module.wgsl.get(wgsl_id) orelse continue;

        // Get data from data section using data_id from WGSL table
        const data_id = pngine.data_section.DataId.fromInt(entry.data_id);
        const wgsl_source = module.data.get(data_id);
        if (wgsl_source.len == 0) continue;

        // Reflect the WGSL for entry points and bindings
        const parse_result = wgsl_reflect.reflectShader(arena, wgsl_source);

        // Store source if requested (for --extract-wgsl flag)
        var source_copy: ?[]const u8 = null;
        if (extract_source) {
            source_copy = gpa.dupe(u8, wgsl_source) catch null;
        }

        // Add to result (bounded by MAX_SHADERS)
        // Use wgsl_id as shader_id for now (they may differ in actual use)
        result.addWgslShader(.{
            .shader_id = wgsl_id,
            .parse_result = parse_result,
            .source = source_copy,
        });

        // Safety: stop if we've hit the shader limit
        if (result.wgsl_shader_count >= types.MAX_SHADERS) break;
    }

    // Post-condition: shader count is bounded
    std.debug.assert(result.wgsl_shader_count <= types.MAX_SHADERS);
}

/// Cross-validate WGSL shaders against pipeline commands.
///
/// Detects:
/// - Shaders with no entry points (empty or parse failed)
/// - Render pipelines without vertex/fragment shaders available
/// - Compute pipelines without compute shaders available
///
/// Complexity: O(shaders * commands)
///
/// Pre-condition: extractWgslShaders has been called
/// Post-condition: warnings added to result.warnings if issues found
fn crossValidateWgslPipelines(
    gpa: Allocator,
    result: *ValidationResult,
) !void {
    const wgsl_shaders = result.getWgslShaders();
    if (wgsl_shaders.len == 0) return;

    const stages = try collectShaderStages(gpa, result, wgsl_shaders);
    const pipelines = countPipelineKinds(result.init_commands);

    if (pipelines.render > 0) {
        if (!stages.vertex) try warnMissingStage(gpa, result, "W202", "Render pipeline exists but no @vertex entry point found in shaders");
        if (!stages.fragment) try warnMissingStage(gpa, result, "W203", "Render pipeline exists but no @fragment entry point found in shaders");
    }
    if (pipelines.compute > 0 and !stages.compute) {
        try warnMissingStage(gpa, result, "W204", "Compute pipeline exists but no @compute entry point found in shaders");
    }
}

/// Which shader stages the module's WGSL actually provides, warning (W201)
/// about any shader that reflects to nothing.
fn collectShaderStages(
    gpa: Allocator,
    result: *ValidationResult,
    shaders: anytype,
) !struct { vertex: bool, fragment: bool, compute: bool } {
    var vertex = false;
    var fragment = false;
    var compute = false;

    for (shaders) |shader| {
        const entry_points = shader.getEntryPoints();
        if (entry_points.len == 0) {
            try warnMissingStage(gpa, result, "W201", "Shader has no entry points - may not be valid WGSL");
            continue;
        }
        for (entry_points) |ep| switch (ep.stage) {
            .vertex => vertex = true,
            .fragment => fragment = true,
            .compute => compute = true,
        };
    }

    return .{ .vertex = vertex, .fragment = fragment, .compute = compute };
}

/// How many pipelines of each kind the init phase creates.
fn countPipelineKinds(init_commands: []const CommandInfo) struct { render: u32, compute: u32 } {
    var render: u32 = 0;
    var compute: u32 = 0;

    const max_iter: u32 = @min(@as(u32, @intCast(init_commands.len)), 10000);
    for (0..max_iter) |i| {
        switch (init_commands[i].cmd) {
            .create_render_pipeline => render += 1,
            .create_compute_pipeline => compute += 1,
            else => {},
        }
    }

    std.debug.assert(render + compute <= max_iter);
    return .{ .render = render, .compute = compute };
}

/// Append a W2xx shader/pipeline mismatch warning and lift the status to
/// `.warning` if nothing worse has been found yet.
fn warnMissingStage(
    gpa: Allocator,
    result: *ValidationResult,
    code: []const u8,
    message: []const u8,
) !void {
    try result.warnings.append(gpa, .{
        .code = code,
        .severity = .warning,
        .message = message,
        .command_index = null,
    });
    if (result.status == .ok) result.status = .warning;
}

// ============================================================================
// Tests
// ============================================================================
