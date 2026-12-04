//! VGPU-13 composition hygiene: the conservative, collision-triggered rename
//! of module-scope declarations proven private to one non-root fragment.
//!
//! The ruling is `.agent/control/consult-shader-hygiene.md`. In one sentence:
//! rename a colliding name only when every declaration in the group is a
//! non-root function or `const`, every reference to it is attributable and
//! confined to that declaration's own fragment instance, no `:requires` hole
//! or import edge participates, and every replacement name is deterministic,
//! legal and unused; otherwise refuse the whole composition with both origins
//! and the reason.
//!
//! ## Why each part is parsed on its own
//!
//! The assembled module is not valid input: duplicate module-scope names are
//! exactly what this pass exists to remove. wgslender's scope table keeps one
//! entry per spelling (the last declaration wins), so whole-module references
//! cannot be attributed through a redeclaration. Parsing ONE PART at a time
//! sidesteps that: in the eligible path a part declares a spelling once, so
//! every resolved reference in it points at the declaration the author wrote
//! there. A reference anywhere else, resolved or not, is external — and an
//! external reference is disqualifying, not something to guess about.
//!
//! ## Byte identity
//!
//! Nothing is allocated or rewritten unless at least one group is eligible:
//! no collision returns `unchanged`, and the caller keeps the assembler's
//! exact slice. A collision that must refuse returns before any edit is
//! applied. Only a document that hygiene can actually solve acquires renamed
//! output.
//!
//! ## Naming
//!
//! `<name>_<fragment>` (sanitised to `[A-Za-z0-9_]`), with `_2`, `_3`, …
//! appended when the candidate is a WGSL keyword/reserved word or already
//! occurs as ANY identifier in the assembled module. Suffixes are stable
//! fragment identities, not hashes: `--extract-wgsl` shows a reader which
//! fragment a private name came from. Every declared identifier at every
//! scope, every `:requires` spelling, and the `PI`/`TAU`/`E` substitution
//! spellings are reserved, so a generated name cannot capture a local or a
//! hole.

const std = @import("std");
const reflect = @import("reflect");
const fragments = @import("fragments.zig");

const Allocator = std.mem.Allocator;
const wgsl_part = reflect.wgsl_part;

pub const Error = error{OutOfMemory};

/// One source part of the assembled module: a fragment instance's own text, or
/// the root's. `text` is the slice of the assembled text this part occupies
/// (line-table row); `start` is that slice's absolute offset in the assembled
/// text, which is what makes `wgsl_part`'s part-local offsets absolute.
pub const Part = struct {
    name: []const u8,
    origin: fragments.Origin,
    text: []const u8,
    start: usize,
    is_root: bool,
    package: ?Package = null,
    imports: []const []const u8 = &.{},
    requires: []const []const u8 = &.{},
};

/// Package identity for a diagnostic. Borrowed from the emitter's registry.
pub const Package = struct {
    name: []const u8,
    version: []const u8,
    integrity: []const u8,
};

pub const Refusal = struct {
    /// Index into the `parts` slice whose own line/column anchors the
    /// diagnostic. Its origin decides whether the entry is located.
    part: usize,
    line: u32,
    col: u32,
    /// gpa-owned. The caller frees it after reporting.
    message: []u8,
};

pub const Outcome = union(enum) {
    /// No collision, or no collision hygiene is allowed to decide: the
    /// assembler's text is returned exactly as it was, with no allocation.
    unchanged,
    /// gpa-owned transformed assembled text. Every edit is an identifier
    /// replacement, so line numbers in the assembler's table stay valid.
    hygienic: []u8,
    /// The collision is not proven private. No edits were applied.
    refused: Refusal,
};

const DeclSite = struct {
    part: u32,
    decl: u32,
    line: u32,
    col: u32,
};

const Edit = struct {
    start: usize,
    end: usize,
    replacement: []const u8,
};

const Reason = enum {
    eligible,
    root_decl,
    entry_point,
    struct_kind,
    override_kind,
    resource_kind,
    var_kind,
    alias_kind,
    other_kind,
    requires_hole,
    import_overlap,
    unresolved_self,
    external_use,
    name_exhausted,
    same_slot,
};

const UseSite = struct {
    part: u32,
    line: u32,
    col: u32,
};

const Group = struct {
    name: []const u8,
    sites: std.ArrayList(DeclSite),
    use: ?UseSite = null,
    reason: Reason = .eligible,
    same_slot: ?struct { group: u32, binding: u32 } = null,
};

/// Analyze `parts`, then either rename every eligible collision, refuse the
/// first ineligible one, or leave the text untouched. Deterministic: collision
/// groups are walked by name, declarations within a group by fragment name,
/// so import order cannot choose a winner or reorder the diagnostic.
pub fn apply(gpa: Allocator, assembled_text: []const u8, parts: []const Part) Error!Outcome {
    std.debug.assert(parts.len <= fragments.MAX_FRAGMENTS + 1);
    if (parts.len < 2) return .unchanged;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parse every non-empty part once. A part whose parse/scope analysis has a
    // real error is not analyzable: leave the ordinary WGSL diagnostic alone.
    // E0102 (unresolved hole) is expected and explicitly allowed by the seam.
    var analyses = try arena.alloc(wgsl_part.Analysis, parts.len);
    var analyzed: usize = 0;
    defer for (analyses[0..analyzed]) |*a| a.deinit();
    for (parts, 0..) |p, i| {
        analyses[i] = wgsl_part.analyze(arena, p.text) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // The parser's own recovery failure is a broken part; leave the
            // ordinary WGSL diagnostic to describe it.
            error.ParseFailed => return .unchanged,
        };
        analyzed += 1;
        if (analyses[i].syntax_error) return .unchanged;
    }

    var part_index: std.StringHashMapUnmanaged(u32) = .empty;
    for (parts, 0..) |p, i| try part_index.put(arena, p.name, @intCast(i));

    // Group module-scope declarations by spelling. Declaration identity is the
    // (part, declaration) pair, never the text: two identical bodies in two
    // instances are two declarations.
    var by_name: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(DeclSite)) = .empty;
    for (analyses, 0..) |a, pi| {
        for (a.decls, 0..) |d, di| {
            const gop = try by_name.getOrPut(arena, d.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            const lc = lineCol(parts[pi].text, d.loc);
            try gop.value_ptr.append(arena, .{ .part = @intCast(pi), .decl = @intCast(di), .line = lc.line, .col = lc.col });
        }
    }

    // Deterministic group order. Only distinct-part groups are composition
    // collisions; two declarations in one part are an author error the ordinary
    // parser diagnostic owns (and that part is flagged `syntax_error` anyway).
    var names = std.ArrayList([]const u8).empty;
    var it = by_name.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.items.len < 2) continue;
        var distinct = true;
        for (entry.value_ptr.items[1..]) |s| {
            if (s.part == entry.value_ptr.items[0].part) {
                distinct = false;
                break;
            }
        }
        if (!distinct) continue;
        try names.append(arena, entry.key_ptr.*);
    }
    if (names.items.len == 0) return .unchanged;
    std.mem.sort([]const u8, names.items, {}, lessThanString);

    var groups = try arena.alloc(Group, names.items.len);
    for (names.items, 0..) |name, gi| {
        const g = Group{
            .name = name,
            .sites = by_name.get(name).?,
        };
        std.mem.sort(DeclSite, g.sites.items, parts, lessThanSite);
        groups[gi] = g;
    }

    // Classify every group before renaming anything: a refused composition must
    // not acquire a partial rename whose names the diagnostic then describes.
    for (groups) |*g| {
        try classify(g, parts, analyses, &part_index, arena);
        if (g.reason != .eligible) {
            const msg = try refusalMessage(arena, g, parts);
            return .{ .refused = .{
                .part = g.sites.items[0].part,
                .line = g.sites.items[0].line,
                .col = g.sites.items[0].col,
                .message = try gpa.dupe(u8, msg),
            } };
        }
    }

    // Reserve every identifier token in every part (all scopes), every
    // `:requires` spelling in the assembled root, and the substitution
    // spellings. Over-reserving is safe; under-reserving could capture.
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    for (analyses) |a| {
        for (a.identifiers) |id| try reserved.put(arena, id, {});
    }
    for (parts) |p| {
        for (p.requires) |req| try reserved.put(arena, req, {});
    }
    try reserved.put(arena, "PI", {});
    try reserved.put(arena, "TAU", {});
    try reserved.put(arena, "E", {});

    var edits = std.ArrayList(Edit).empty;
    for (groups) |*g| {
        for (g.sites.items) |site| {
            const part = parts[site.part];
            const decl = analyses[site.part].decls[site.decl];
            const new_name = try allocateName(arena, &reserved, g.name, part.name);
            if (new_name == null) {
                g.reason = .name_exhausted;
                const msg = try refusalMessage(arena, g, parts);
                return .{ .refused = .{
                    .part = site.part,
                    .line = site.line,
                    .col = site.col,
                    .message = try gpa.dupe(u8, msg),
                } };
            }
            try addEdit(&edits, arena, part.start + decl.loc, part.start + decl.loc + @as(usize, decl.name.len), new_name.?);
            for (analyses[site.part].refs) |r| {
                if (!std.mem.eql(u8, r.name, g.name)) continue;
                if (r.target_loc != decl.loc) continue;
                try addEdit(&edits, arena, part.start + r.start, part.start + r.end, new_name.?);
            }
        }
    }
    if (edits.items.len == 0) return .unchanged;

    const text = (try applyEdits(gpa, assembled_text, edits.items)) orelse return .unchanged;
    return .{ .hygienic = text };
}

fn classify(
    g: *Group,
    parts: []const Part,
    analyses: []const wgsl_part.Analysis,
    part_index: *const std.StringHashMapUnmanaged(u32),
    arena: Allocator,
) Error!void {
    // The binding-slot conflict is its own class and takes precedence over the
    // generic redeclaration: it is a real pipeline conflict even when the names
    // differ, and the ruling requires its slot facts to survive.
    if (g.sites.items.len >= 2) {
        outer: for (g.sites.items, 0..) |a, i| {
            const da = analyses[a.part].decls[a.decl];
            if (da.kind != .variable or da.group == null or da.binding == null) continue;
            for (g.sites.items[i + 1 ..]) |b| {
                const db = analyses[b.part].decls[b.decl];
                if (db.kind != .variable) continue;
                if (da.group == db.group and da.binding == db.binding) {
                    g.reason = .same_slot;
                    g.same_slot = .{ .group = da.group.?, .binding = da.binding.? };
                    break :outer;
                }
            }
        }
    }

    if (g.reason == .eligible) {
        for (g.sites.items) |s| {
            const part = parts[s.part];
            const d = analyses[s.part].decls[s.decl];
            if (part.is_root) {
                g.reason = .root_decl;
                break;
            }
            if (d.is_entry_point) {
                g.reason = .entry_point;
                break;
            }
            switch (d.kind) {
                .function, .constant => {},
                .@"struct" => {
                    g.reason = .struct_kind;
                    break;
                },
                .override => {
                    g.reason = .override_kind;
                    break;
                },
                .variable => {
                    g.reason = if (d.is_api_facing or d.is_external_binding) .resource_kind else .var_kind;
                    break;
                },
                .alias => {
                    g.reason = .alias_kind;
                    break;
                },
                .other => {
                    g.reason = .other_kind;
                    break;
                },
            }
        }
    }

    // A `:requires` spelling is a cross-fragment contract, whether or not the
    // fragment also declares or uses it.
    if (g.reason == .eligible) {
        outer: for (parts) |p| {
            for (p.requires) |req| {
                if (std.mem.eql(u8, req, g.name)) {
                    g.reason = .requires_hole;
                    break :outer;
                }
            }
        }
    }

    // One declaration's fragment importing another declaration's fragment makes
    // a reference inside the importer ambiguous even if its standalone parse
    // happens to resolve it to its own declaration.
    if (g.reason == .eligible) {
        outer: for (g.sites.items, 0..) |a, i| {
            for (g.sites.items[i + 1 ..]) |b| {
                if (try reachable(arena, parts, part_index, parts[a.part].name, parts[b.part].name) or
                    try reachable(arena, parts, part_index, parts[b.part].name, parts[a.part].name))
                {
                    g.reason = .import_overlap;
                    break :outer;
                }
            }
        }
    }

    // Own references must all resolve to the declaration; an unresolved
    // same-spelling use in the declaring fragment cannot be attributed. Checked
    // only for a group that is otherwise eligible: a pinned-kind/root collision
    // is refused for that larger reason, but still reports its external use.
    if (g.reason == .eligible) {
        for (g.sites.items) |s| {
            for (analyses[s.part].refs) |r| {
                if (!std.mem.eql(u8, r.name, g.name)) continue;
                if (r.target_loc == null) {
                    g.reason = .unresolved_self;
                    break;
                }
            }
            if (g.reason != .eligible) break;
        }
    }

    // Any same-spelling reference in a part that does not declare it is an
    // external contract. This includes a root call, a sibling fragment, a
    // dependency, and an unresolved hole. Choose the lexicographically first
    // external site so import order does not move the message.
    var use_part_index: ?u32 = null;
    for (parts, 0..) |p, pi| {
        var declares = false;
        for (g.sites.items) |s| {
            if (s.part == pi) {
                declares = true;
                break;
            }
        }
        if (declares) continue;
        var best: ?wgsl_part.Ref = null;
        for (analyses[pi].refs) |r| {
            if (!std.mem.eql(u8, r.name, g.name)) continue;
            if (best == null or r.start < best.?.start) best = r;
        }
        if (best) |r| {
            if (use_part_index == null or std.mem.lessThan(u8, p.name, parts[use_part_index.?].name)) {
                use_part_index = @intCast(pi);
                const lc = lineCol(p.text, r.start);
                g.use = .{ .part = @intCast(pi), .line = lc.line, .col = lc.col };
            }
        }
    }
    if (g.use != null and g.reason == .eligible) g.reason = .external_use;
}

fn reachable(
    arena: Allocator,
    parts: []const Part,
    part_index: *const std.StringHashMapUnmanaged(u32),
    from: []const u8,
    target: []const u8,
) Error!bool {
    const start = part_index.get(from) orelse return false;
    var stack = std.ArrayList([]const u8).empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (parts[start].imports) |imp| try stack.append(arena, imp);
    var guard: u32 = 0;
    while (stack.pop()) |name| {
        guard += 1;
        if (guard > fragments.MAX_FRAGMENTS * fragments.MAX_IMPORTS + 1) break;
        if (std.mem.eql(u8, name, target)) return true;
        if ((try seen.getOrPut(arena, name)).found_existing) continue;
        if (part_index.get(name)) |idx| {
            for (parts[idx].imports) |imp| try stack.append(arena, imp);
        }
    }
    return false;
}

fn allocateName(
    arena: Allocator,
    reserved: *std.StringHashMapUnmanaged(void),
    name: []const u8,
    part_name: []const u8,
) Error!?[]const u8 {
    const base = try sanitize(arena, name);
    const suffix = try sanitize(arena, part_name);
    var attempt: u32 = 1;
    while (attempt <= 1000) : (attempt += 1) {
        const candidate = if (attempt == 1)
            try std.fmt.allocPrint(arena, "{s}_{s}", .{ base, suffix })
        else
            try std.fmt.allocPrint(arena, "{s}_{s}_{d}", .{ base, suffix, attempt });
        if (!wgsl_part.isValidIdentifier(candidate)) continue;
        if (reserved.contains(candidate)) continue;
        try reserved.put(arena, candidate, {});
        return candidate;
    }
    return null;
}

fn sanitize(arena: Allocator, name: []const u8) Error![]const u8 {
    const out = try arena.alloc(u8, @max(name.len, 1));
    var n: usize = 0;
    for (name) |c| {
        out[n] = if (std.ascii.isAlphanumeric(c) or c == '_') c else '_';
        n += 1;
    }
    if (n == 0) {
        out[0] = 'f';
        n = 1;
    }
    if (std.ascii.isDigit(out[0])) {
        // A generated identifier must begin with [A-Za-z_].
        const shifted = try arena.alloc(u8, n + 1);
        shifted[0] = '_';
        @memcpy(shifted[1..], out[0..n]);
        return shifted;
    }
    return out[0..n];
}

fn addEdit(edits: *std.ArrayList(Edit), arena: Allocator, start: usize, end: usize, replacement: []const u8) Error!void {
    std.debug.assert(start < end);
    for (edits.items) |e| {
        // Two declarations in distinct parts cannot overlap in the assembled
        // text; a reference and its declaration are distinct tokens.
        if (start < e.end and e.start < end) return; // defensive: never overlap
    }
    try edits.append(arena, .{ .start = start, .end = end, .replacement = replacement });
}

/// Apply non-overlapping identifier edits, or return null if the edit set is
/// malformed. A null result makes the caller leave the assembled text exactly
/// as it was: keeping the collision (and letting ordinary WGSL validation
/// report it) is safer than shipping a half-applied rename.
fn applyEdits(gpa: Allocator, text: []const u8, edits: []Edit) Error!?[]u8 {
    std.mem.sort(Edit, edits, {}, lessThanEdit);
    for (edits, 0..) |e, i| {
        if (e.start >= e.end or e.end > text.len) return null;
        if (i > 0 and e.start < edits[i - 1].end) return null;
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var cursor: usize = 0;
    for (edits) |e| {
        try out.appendSlice(gpa, text[cursor..e.start]);
        try out.appendSlice(gpa, e.replacement);
        cursor = e.end;
    }
    try out.appendSlice(gpa, text[cursor..]);
    return try out.toOwnedSlice(gpa);
}

fn refusalMessage(arena: Allocator, g: *const Group, parts: []const Part) Error![]const u8 {
    var msg = std.ArrayList(u8).empty;
    if (g.reason == .same_slot) {
        const slot = g.same_slot.?;
        try msg.print(arena, "@group({d}) @binding({d}) is already used by '{s}'; ", .{ slot.group, slot.binding, g.name });
        try appendSite(&msg, arena, g.sites.items[0], parts, g.name);
        try msg.appendSlice(arena, " and ");
        try appendSite(&msg, arena, g.sites.items[1], parts, g.name);
        if (g.use) |u| {
            try msg.appendSlice(arena, "; ");
            try appendUse(&msg, arena, u, g.name, parts);
            try msg.appendSlice(arena, ", so the reference is ambiguous");
        }
        try msg.appendSlice(arena, " — bind distinct resources to distinct slots, or move one resource to the root");
        return msg.toOwnedSlice(arena);
    }

    try appendSite(&msg, arena, g.sites.items[0], parts, g.name);
    try msg.appendSlice(arena, " and ");
    try appendSite(&msg, arena, g.sites.items[1], parts, g.name);
    if (g.use) |u| {
        try msg.appendSlice(arena, "; ");
        try appendUse(&msg, arena, u, g.name, parts);
        try msg.appendSlice(arena, ", so the reference is ambiguous");
    }
    try msg.appendSlice(arena, " — ");
    try msg.appendSlice(arena, reasonText(g.reason));
    try msg.appendSlice(arena, "; give the public declaration a unique name");
    return msg.toOwnedSlice(arena);
}

/// `<author identity> declares '<name>' at <position>`, where position is
/// `line:col` for inline text or `'path':line:col` for text that lives in a
/// file/package. Package identity is spelled out (name, exact version,
/// integrity, source path) so a consumer is not told to edit an anonymous
/// install path.
fn appendSite(
    msg: *std.ArrayList(u8),
    arena: Allocator,
    site: DeclSite,
    parts: []const Part,
    name: []const u8,
) Error!void {
    const p = parts[site.part];
    if (p.package) |pkg| {
        try msg.print(arena, "pkg '{s}' {s} ({s})", .{ pkg.name, pkg.version, pkg.integrity });
    } else if (p.is_root) {
        try msg.print(arena, "shader module '{s}'", .{p.name});
    } else {
        try msg.print(arena, "fragment '{s}'", .{p.name});
    }
    try msg.print(arena, " declares '{s}' at ", .{name});
    if (p.origin.isFile()) try msg.print(arena, "'{s}':", .{p.origin.name()});
    try msg.print(arena, "{d}:{d}", .{ site.line, site.col });
}

fn appendUse(msg: *std.ArrayList(u8), arena: Allocator, use: UseSite, name: []const u8, parts: []const Part) Error!void {
    const p = parts[use.part];
    if (p.is_root) {
        try msg.appendSlice(arena, "the shader module root");
    } else {
        try msg.print(arena, "fragment '{s}'", .{p.name});
    }
    try msg.print(arena, " uses '{s}' at ", .{name});
    if (p.package == null and p.origin.isFile()) try msg.print(arena, "'{s}':", .{p.origin.name()});
    try msg.print(arena, "{d}:{d}", .{ use.line, use.col });
}

fn reasonText(reason: Reason) []const u8 {
    return switch (reason) {
        .eligible => "",
        .root_decl => "root declarations are not renamed by this slice",
        .entry_point => "entry-point names are pipeline contracts and are never renamed",
        .struct_kind => "struct declarations are not renamed by this slice",
        .override_kind => "overrides are externally settable and are never renamed",
        .resource_kind => "resource variables are never renamed",
        .var_kind => "module-scope vars are outside this slice and are never renamed",
        .alias_kind => "alias declarations are not renamed by this slice",
        .other_kind => "this declaration kind is outside the first hygiene slice",
        .requires_hole => "the name is a `:requires` hole, a cross-fragment contract",
        .import_overlap => "one imports the other, so a reference cannot be attributed",
        .unresolved_self => "a reference inside the declaring fragment could not be attributed to its declaration",
        .external_use => "it is a cross-fragment contract",
        .name_exhausted => "no unused deterministic name could be generated",
        .same_slot => "the same binding slot is used twice",
    };
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessThanSite(parts: []const Part, a: DeclSite, b: DeclSite) bool {
    const pa = parts[a.part];
    const pb = parts[b.part];
    // Non-root declarations first, so the diagnostic anchors on a fragment
    // (the part a package/fragment author can edit). Then by name, then
    // position — never by assembly order.
    if (pa.is_root != pb.is_root) return !pa.is_root;
    if (!std.mem.eql(u8, pa.name, pb.name)) return std.mem.lessThan(u8, pa.name, pb.name);
    return a.part < b.part;
}

fn lessThanEdit(_: void, a: Edit, b: Edit) bool {
    return a.start < b.start;
}

fn lineCol(text: []const u8, loc: u32) struct { line: u32, col: u32 } {
    if (loc > text.len) return .{ .line = 1, .col = 1 };
    var line: u32 = 1;
    var last: usize = 0;
    for (text[0..loc], 0..) |c, i| {
        if (c == '\n') {
            line += 1;
            last = i + 1;
        }
    }
    return .{ .line = line, .col = @intCast(loc - last + 1) };
}

// ============================================================================
// Tests
// ============================================================================

fn testPart(name: []const u8, text: []const u8, start: usize, is_root: bool) Part {
    return .{
        .name = name,
        .origin = .{ .inline_code = name },
        .text = text,
        .start = start,
        .is_root = is_root,
    };
}

fn expectRefusalMessage(outcome: Outcome, needle: []const u8) !void {
    switch (outcome) {
        .refused => |r| {
            if (std.mem.indexOf(u8, r.message, needle) == null) {
                std.debug.print("\nexpected refusal to contain {s}\nbut was: {s}\n", .{ needle, r.message });
                return error.TestExpectedContains;
            }
        },
        else => return error.TestExpectedRefusal,
    }
}
