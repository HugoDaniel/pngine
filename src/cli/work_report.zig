//! `pngine validate`'s rendering of the work description: the `work`,
//! `occurrences`, `origins`, `resources` and `modules` arrays of the
//! `frameProgram` block (the Tide plan's step 1), each step with the slots its
//! pipeline reaches and its groups do not bind, and each pass with whether a
//! frame may skip it (step 3). The block's `activations` rows are written by
//! `frame_program_report.zig`, from the verdict rows written here.
//!
//! One table, one writer. As with the block's other rows, every key is on
//! every row and a fact the document does not have prints as `null` or an
//! empty list — never as a missing key — so a consumer never branches on a
//! document's shape.
//!
//! ## Invariants
//! - Written only for a document that compiled, and only inside the
//!   `frameProgram` block: the text before the first array is the comma that
//!   follows `frames`.
//! - An origin the tree does not state (a form a hook built) prints as `null`;
//!   it is never invented.
//! - A non-finite number never prints as a number.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pngine = @import("pngine");
const work = pngine.dsl_sjon.work;

/// `,"work":[…],"occurrences":[…],"origins":[…],"resources":[…],"modules":[…]`.
pub fn writeJson(w: *std.Io.Writer, gpa: Allocator, table: *const work.Table) !void {
    try w.writeAll(",\"work\":[");
    for (table.steps, 0..) |step, i| {
        if (i > 0) try w.writeByte(',');
        try writeStep(w, gpa, &step, skipOf(table, step.id));
    }
    try w.writeAll("],\"occurrences\":[");
    for (table.occurrences, 0..) |occurrence, i| {
        if (i > 0) try w.writeByte(',');
        try writeOccurrence(w, gpa, &occurrence);
    }
    try w.writeAll("],\"origins\":[");
    for (table.origins, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        try writeOrigin(w, gpa, &row);
    }
    try w.writeAll("],\"resources\":[");
    for (table.resources, 0..) |resource, i| {
        if (i > 0) try w.writeByte(',');
        try writeResource(w, gpa, &resource);
    }
    try w.writeAll("],\"modules\":[");
    for (table.modules, 0..) |module, i| {
        if (i > 0) try w.writeByte(',');
        try writeModule(w, gpa, &module);
    }
    try w.writeByte(']');
}

/// The pass's skip verdict, or null for a step that has none: a queue, or a
/// pass every occurrence of which is in `:init` (one-time work).
fn skipOf(table: *const work.Table, id: []const u8) ?*const work.Skip {
    for (table.skips) |*skip| {
        if (std.mem.eql(u8, skip.step, id)) return skip;
    }
    return null;
}

fn writeStep(w: *std.Io.Writer, gpa: Allocator, step: *const work.Step, skip: ?*const work.Skip) !void {
    try w.writeAll("{\"id\":");
    try writeQuoted(w, gpa, step.id);
    try w.writeAll(",\"kind\":");
    try writeQuoted(w, gpa, step.kind.head());
    try w.writeAll(",\"origin\":");
    try writeSpan(w, gpa, step.origin);
    try w.writeAll(",\"pipeline\":");
    try writeOptional(w, gpa, step.pipeline);
    try w.writeAll(",\"attachments\":");
    try writeAttachments(w, gpa, step.attachments);
    try w.writeAll(",\"commands\":[");
    for (step.commands, 0..) |command, i| {
        if (i > 0) try w.writeByte(',');
        try writeCommand(w, gpa, &command);
    }
    try w.writeAll("],\"bindings\":[");
    for (step.bindings, 0..) |binding, i| {
        if (i > 0) try w.writeByte(',');
        try writeBinding(w, gpa, &binding);
    }
    try w.writeAll("],\"vertexBuffers\":");
    try writeStrings(w, gpa, step.vertex_buffers);
    try w.writeAll(",\"indexBuffer\":");
    try writeOptional(w, gpa, step.index_buffer);
    try w.writeAll(",\"executes\":");
    try writeStrings(w, gpa, step.executes);
    try w.writeAll(",\"unboundBindings\":[");
    for (step.unbound, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"group\":{d},\"binding\":{d},\"variable\":", .{ row.group, row.binding });
        try writeQuoted(w, gpa, row.variable);
        try w.writeAll(",\"module\":");
        try writeQuoted(w, gpa, row.module);
        try w.writeAll(",\"stage\":");
        try writeQuoted(w, gpa, row.stage);
        try w.writeByte('}');
    }
    try w.writeAll("],\"accesses\":");
    try writeAccessRows(w, gpa, step.accesses);
    try w.writeAll(",\"uncertain\":");
    try writeStrings(w, gpa, step.uncertain);
    try w.writeAll(",\"skip\":");
    if (skip) |s| try writeSkip(w, gpa, s) else try w.writeAll("null");
    try w.writeByte('}');
}

/// Whether a frame may skip the pass, in compact rows: what skipping it would
/// leave behind, and the later readers the verdict accounts for.
///
/// A verdict is written for every pass of every frame, and a pass of a long
/// frame has a reader in every pass after it. So a row is one kind of harm to
/// one resource in one frame, and `readers` are the positions of the
/// occurrences it concerns — each site once, joined to `occurrences` by
/// `frame` and `order`, where its name, path and arm are read. `null` when the
/// reader is the browser (`present`). The full rows, with both sites and their
/// declarations, are written for a request the document makes.
pub fn writeSkip(w: *std.Io.Writer, gpa: Allocator, skip: *const work.Skip) !void {
    try w.print("{{\"verdict\":\"{s}\",\"hazards\":[", .{@tagName(skip.verdict)});
    var at: usize = 0;
    while (at < skip.hazards.len) {
        var end = at + 1;
        while (end < skip.hazards.len and sameHazard(skip.hazards[at], skip.hazards[end])) end += 1;
        if (at > 0) try w.writeByte(',');
        try writeHazardGroup(w, gpa, skip.hazards[at..end]);
        at = end;
    }
    try w.writeAll("],\"readers\":[");
    at = 0;
    while (at < skip.readers.len) {
        var end = at + 1;
        while (end < skip.readers.len and sameReaders(skip.readers[at], skip.readers[end])) end += 1;
        if (at > 0) try w.writeByte(',');
        try writeReaderGroup(w, gpa, skip.readers[at..end]);
        at = end;
    }
    try w.writeAll("]}");
}

/// Whether two hazards in a row state one thing: the same kind of harm to the
/// same resource, with the same notes, for readers of one frame — or for the
/// browser. A hypothetical verdict withholds no producer, so none is compared.
fn sameHazard(a: work.skip.Hazard, b: work.skip.Hazard) bool {
    if (a.kind != b.kind or (a.consumer == null) != (b.consumer == null)) return false;
    if (!std.mem.eql(u8, a.resource, b.resource) or a.notes.len != b.notes.len) return false;
    for (a.notes, b.notes) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    const consumer = a.consumer orelse return true;
    return std.mem.eql(u8, consumer.frame, b.consumer.?.frame);
}

fn writeHazardGroup(w: *std.Io.Writer, gpa: Allocator, group: []const work.skip.Hazard) !void {
    const first = group[0];
    const site = first.consumer orelse first.producer;
    try w.writeAll("{\"kind\":");
    try writeQuoted(w, gpa, first.kind.json());
    try w.writeAll(",\"frame\":");
    try writeQuoted(w, gpa, site.frame);
    try w.writeAll(",\"resource\":");
    try writeQuoted(w, gpa, first.resource);
    try w.writeAll(",\"readers\":");
    if (first.consumer == null) {
        try w.writeAll("null");
    } else {
        try w.writeByte('[');
        for (group, 0..) |hazard, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{hazard.consumer.?.order});
        }
        try w.writeByte(']');
    }
    if (first.notes.len > 0) {
        try w.writeAll(",\"notes\":");
        try writeStrings(w, gpa, first.notes);
    }
    try w.writeByte('}');
}

/// Whether two readers in a row keep the same producers for one resource in
/// one frame.
fn sameReaders(a: work.skip.Reader, b: work.skip.Reader) bool {
    if (!std.mem.eql(u8, a.resource, b.resource) or a.producers.len != b.producers.len) return false;
    if (!std.mem.eql(u8, a.consumer.frame, b.consumer.frame)) return false;
    for (a.producers, b.producers) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn writeReaderGroup(w: *std.Io.Writer, gpa: Allocator, group: []const work.skip.Reader) !void {
    const first = group[0];
    try w.writeAll("{\"frame\":");
    try writeQuoted(w, gpa, first.consumer.frame);
    try w.writeAll(",\"resource\":");
    try writeQuoted(w, gpa, first.resource);
    try w.writeAll(",\"producers\":");
    try writeStrings(w, gpa, first.producers);
    try w.writeAll(",\"readers\":[");
    for (group, 0..) |reader, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{d}", .{reader.consumer.order});
    }
    try w.writeAll("]}");
}

/// What skipping a step would leave behind, for a request the document makes:
/// the producer, the reader, the resource, and where each stands.
pub fn writeHazards(w: *std.Io.Writer, gpa: Allocator, hazards: []const work.skip.Hazard) !void {
    for (hazards, 0..) |hazard, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try writeQuoted(w, gpa, hazard.kind.json());
        try w.writeAll(",\"producer\":");
        try writeSite(w, gpa, hazard.producer);
        try w.writeAll(",\"consumer\":");
        if (hazard.consumer) |consumer| try writeSite(w, gpa, consumer) else try w.writeAll("null");
        try w.writeAll(",\"resource\":");
        try writeQuoted(w, gpa, hazard.resource);
        try w.writeAll(",\"withheld\":[");
        for (hazard.withheld, 0..) |withheld, j| {
            if (j > 0) try w.writeByte(',');
            try w.writeAll("{\"producer\":");
            try writeQuoted(w, gpa, withheld.producer);
            try w.writeAll(",\"request\":");
            try writeQuoted(w, gpa, withheld.request);
            try w.writeByte('}');
        }
        try w.writeAll("],\"notes\":");
        try writeStrings(w, gpa, hazard.notes);
        try w.writeByte('}');
    }
}

/// One reference site of a step: where the frame runs it, and where it was
/// declared.
pub fn writeSite(w: *std.Io.Writer, gpa: Allocator, site: work.skip.Site) !void {
    try w.writeAll("{\"step\":");
    try writeQuoted(w, gpa, site.step);
    try w.writeAll(",\"frame\":");
    try writeQuoted(w, gpa, site.frame);
    try w.writeAll(",\"list\":");
    try writeQuoted(w, gpa, @tagName(site.list));
    try w.writeAll(",\"path\":");
    try writeStrings(w, gpa, site.path);
    try w.writeAll(",\"under\":");
    try writeArms(w, gpa, site.under);
    try w.print(",\"order\":{d},\"origin\":", .{site.order});
    try writeSpan(w, gpa, site.origin);
    try w.writeByte('}');
}

fn writeArms(w: *std.Io.Writer, gpa: Allocator, arms: []const work.Arm) !void {
    try w.writeByte('[');
    for (arms, 0..) |arm, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"guard\":");
        try writeQuoted(w, gpa, arm.guard);
        try w.writeAll(",\"arm\":");
        try writeQuoted(w, gpa, if (arm.arm == .perform) "perform" else "else");
        try w.writeAll(",\"case\":");
        if (arm.case == 0) try w.writeAll("null") else try w.print("{d}", .{arm.case});
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeAttachments(w: *std.Io.Writer, gpa: Allocator, attachments: []const work.Attachment) !void {
    try w.writeByte('[');
    for (attachments, 0..) |att, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"aspect\":");
        try writeQuoted(w, gpa, @tagName(att.aspect));
        try w.writeAll(",\"texture\":");
        try writeQuoted(w, gpa, att.texture);
        try w.writeAll(",\"view\":");
        try writeQuoted(w, gpa, att.view);
        try w.writeAll(",\"resolve\":");
        try writeOptional(w, gpa, att.resolve);
        try w.print(",\"loadOp\":\"{s}\",\"storeOp\":\"{s}\"}}", .{
            if (att.load) "load" else "clear",
            if (att.store) "store" else "discard",
        });
    }
    try w.writeByte(']');
}

fn writeCommand(w: *std.Io.Writer, gpa: Allocator, command: *const work.Command) !void {
    try w.writeAll("{\"kind\":");
    try writeQuoted(w, gpa, command.kind);
    try w.print(",\"counts\":[{d},{d},{d}],\"indirect\":", .{ command.counts[0], command.counts[1], command.counts[2] });
    try writeOptional(w, gpa, command.indirect);
    try w.writeAll(",\"destination\":");
    try writeOptional(w, gpa, command.destination);
    try w.writeAll(",\"source\":");
    try writeOptional(w, gpa, command.source);
    try w.writeAll(",\"data\":");
    try writeOptional(w, gpa, command.data);
    try w.writeAll(",\"bundle\":");
    try writeOptional(w, gpa, command.bundle);
    try w.writeByte('}');
}

fn writeBinding(w: *std.Io.Writer, gpa: Allocator, binding: *const work.Binding) !void {
    try w.writeAll("{\"group\":");
    try writeQuoted(w, gpa, binding.group);
    try w.print(",\"index\":{d},\"members\":{d},\"entries\":[", .{ binding.index, binding.members });
    for (binding.entries, 0..) |entry, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"binding\":");
        try w.print("{d}", .{entry.binding});
        try w.writeAll(",\"resource\":");
        try writeQuoted(w, gpa, entry.resource);
        try w.writeAll(",\"access\":");
        try writeQuoted(w, gpa, @tagName(entry.access));
        try w.writeAll(",\"detail\":");
        try writeQuoted(w, gpa, entry.detail);
        try w.writeAll(",\"view\":");
        try writeQuoted(w, gpa, entry.view);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn writeAccessRows(w: *std.Io.Writer, gpa: Allocator, rows: []const work.AccessRow) !void {
    try w.writeByte('[');
    for (rows, 0..) |row, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"resource\":");
        try writeQuoted(w, gpa, row.resource);
        try w.writeAll(",\"access\":");
        try writeQuoted(w, gpa, @tagName(row.access));
        try w.writeAll(",\"via\":");
        try writeQuoted(w, gpa, row.via.json());
        try w.writeAll(",\"detail\":");
        try writeQuoted(w, gpa, row.detail);
        try w.writeAll(",\"view\":");
        try writeQuoted(w, gpa, row.view);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeOccurrence(w: *std.Io.Writer, gpa: Allocator, occurrence: *const work.Occurrence) !void {
    try w.writeAll("{\"id\":");
    try writeQuoted(w, gpa, occurrence.id);
    try w.writeAll(",\"kind\":");
    try writeQuoted(w, gpa, occurrence.kind.head());
    try w.writeAll(",\"frame\":");
    try writeQuoted(w, gpa, occurrence.frame);
    try w.writeAll(",\"list\":");
    try writeQuoted(w, gpa, @tagName(occurrence.list));
    try w.writeAll(",\"path\":");
    try writeStrings(w, gpa, occurrence.path);
    try w.writeAll(",\"under\":");
    try writeArms(w, gpa, occurrence.under);
    try w.print(",\"order\":{d}}}", .{occurrence.order});
}

fn writeOrigin(w: *std.Io.Writer, gpa: Allocator, row: *const work.OriginRow) !void {
    try w.writeAll("{\"kind\":");
    try writeQuoted(w, gpa, row.kind);
    try w.writeAll(",\"name\":");
    try writeQuoted(w, gpa, row.name);
    try w.writeAll(",\"case\":");
    if (row.case) |case| try w.print("{d}", .{case}) else try w.writeAll("null");
    try w.writeAll(",\"origin\":");
    try writeSpan(w, gpa, row.origin);
    try w.writeByte('}');
}

fn writeResource(w: *std.Io.Writer, gpa: Allocator, resource: *const work.Resource) !void {
    try w.writeAll("{\"name\":");
    try writeQuoted(w, gpa, resource.name);
    try w.writeAll(",\"kind\":");
    try writeQuoted(w, gpa, @tagName(resource.kind));
    try w.writeAll(",\"origin\":");
    try writeSpan(w, gpa, resource.origin);
    try w.writeAll(",\"size\":");
    if (resource.size) |size| try w.print("{d}", .{size}) else try w.writeAll("null");
    try w.writeAll(",\"usage\":");
    try writeStrings(w, gpa, resource.usage);
    try w.writeAll(",\"format\":");
    try writeQuoted(w, gpa, resource.format);
    try w.print(",\"sampleCount\":{d},\"extent\":\"{s}\",\"scale\":", .{ resource.sample_count, @tagName(resource.extent) });
    if (resource.scale) |scale| try writeF32(w, scale) else try w.writeAll("null");
    try w.print(",\"pool\":{d},\"views\":", .{resource.pool});
    try writeStrings(w, gpa, resource.views);
    try w.writeByte('}');
}

fn writeModule(w: *std.Io.Writer, gpa: Allocator, module: *const work.Module) !void {
    try w.writeAll("{\"name\":");
    try writeQuoted(w, gpa, module.name);
    try w.writeAll(",\"kind\":");
    try writeQuoted(w, gpa, @tagName(module.kind));
    try w.writeAll(",\"origin\":");
    try writeSpan(w, gpa, module.origin);
    try w.writeAll(",\"file\":");
    try writeOptional(w, gpa, module.file);
    try w.writeAll(",\"imports\":");
    try writeStrings(w, gpa, module.imports);
    try w.writeAll(",\"requires\":");
    try writeStrings(w, gpa, module.requires);
    try w.writeAll(",\"entryPoints\":[");
    for (module.entry_points, 0..) |ep, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, ep.name);
        try w.writeAll(",\"stage\":");
        try writeQuoted(w, gpa, ep.stage);
        try w.print(",\"workgroupSize\":[{d},{d},{d}],\"resources\":", .{ ep.workgroup_size[0], ep.workgroup_size[1], ep.workgroup_size[2] });
        try writeStrings(w, gpa, ep.resources);
        try w.writeAll(",\"inputs\":");
        try writeIo(w, gpa, ep.inputs);
        try w.writeAll(",\"outputs\":");
        try writeIo(w, gpa, ep.outputs);
        try w.writeByte('}');
    }
    try w.writeAll("],\"bindings\":[");
    for (module.bindings, 0..) |b, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"group\":{d},\"binding\":{d},\"variable\":", .{ b.group, b.binding });
        try writeQuoted(w, gpa, b.variable);
        try w.writeAll(",\"addressSpace\":");
        try writeQuoted(w, gpa, b.address_space);
        try w.writeAll(",\"access\":");
        try writeQuoted(w, gpa, b.access);
        try w.writeAll(",\"type\":");
        try writeQuoted(w, gpa, b.typ);
        try w.writeByte('}');
    }
    try w.writeAll("],\"structs\":[");
    for (module.structs, 0..) |layout, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, layout.name);
        try w.print(",\"size\":{d},\"alignment\":{d},\"fields\":[", .{ layout.size, layout.alignment });
        for (layout.fields, 0..) |field, j| {
            if (j > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try writeQuoted(w, gpa, field.name);
            try w.writeAll(",\"type\":");
            try writeQuoted(w, gpa, field.type);
            try w.print(",\"offset\":{d},\"size\":{d},\"alignment\":{d},\"elemType\":", .{ field.offset, field.size, field.alignment });
            try writeQuoted(w, gpa, field.elem_type);
            try w.print(",\"elemCount\":{d}}}", .{field.elem_count});
        }
        try w.writeAll("]}");
    }
    try w.print("],\"unreflected\":{}}}", .{module.unreflected});
}

fn writeIo(w: *std.Io.Writer, gpa: Allocator, list: []const work.Io) !void {
    try w.writeByte('[');
    for (list, 0..) |io, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeQuoted(w, gpa, io.name);
        try w.writeAll(",\"location\":");
        if (io.location) |location| try w.print("{d}", .{location}) else try w.writeAll("null");
        try w.writeAll(",\"builtin\":");
        try writeQuoted(w, gpa, io.builtin);
        try w.writeAll(",\"type\":");
        try writeQuoted(w, gpa, io.typ);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// A source position, or `null` when the tree states none.
fn writeSpan(w: *std.Io.Writer, gpa: Allocator, span: work.Span) !void {
    if (!span.known()) return w.writeAll("null");
    try w.writeAll("{\"file\":");
    try writeQuoted(w, gpa, span.file);
    try w.print(",\"line\":{d},\"column\":{d},\"endLine\":{d},\"endColumn\":{d}}}", .{ span.line, span.col, span.end_line, span.end_col });
}

fn writeOptional(w: *std.Io.Writer, gpa: Allocator, value: ?[]const u8) !void {
    if (value) |v| return writeQuoted(w, gpa, v);
    try w.writeAll("null");
}

fn writeStrings(w: *std.Io.Writer, gpa: Allocator, list: []const []const u8) !void {
    try w.writeByte('[');
    for (list, 0..) |value, i| {
        if (i > 0) try w.writeByte(',');
        try writeQuoted(w, gpa, value);
    }
    try w.writeByte(']');
}

/// One f32 as a JSON number, `null` when it is not finite: the same rule the
/// block's comparands follow.
fn writeF32(w: *std.Io.Writer, value: f32) !void {
    if (!std.math.isFinite(value)) return w.writeAll("null");
    if (value == 0) return w.writeAll("0");
    try w.print("{d}", .{value});
}

fn writeQuoted(w: *std.Io.Writer, gpa: Allocator, value: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(quoted);
    try w.writeAll(quoted);
}

// ============================================================================
// Tests
// ============================================================================
