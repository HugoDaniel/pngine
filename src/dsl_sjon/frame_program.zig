//! The compile-time frame-program table (the Clock production-fixture plan,
//! §1 item 4: guards, controls and reflection).
//!
//! A host joining a score to a document needs three facts the payload does not
//! carry and no CLI output stated without prose: which controls a document
//! declares and their slots, which guards read them and what work each arm
//! selects, and what each frame runs in order. `identity.zig` already pins the
//! two things a guard's inputs are NOT — a control is a separate namespace
//! with no binding range, and a reflected field's range belongs to its
//! destination — so this module is the frame half beside it. `pngine validate
//! --json` prints it as `frameProgram`.
//!
//! Everything here is READ off the validated/lowered forest and the emitter's
//! finished name tables, after `Emitter.run` succeeded: nothing is re-parsed,
//! re-validated or re-lowered, and a name the emitter refused never reaches
//! this table because the compile never gets this far.
//!
//! A group is reported as its author wrote it. A hand-written
//! `(step-group :when …)` is one guard row; a `(select …)` is one guard row
//! whose `cases` are its arms in source order — the `x__caseN` continuations
//! the lowering invents are an implementation detail and are not surfaced. A
//! named sequence with no guard (a plain `(step-group …)`, a named graph, a
//! mip chain) is a `groups` row, never a guard.
//!
//! An `(activate …)` — a host's request that named passes run only under a
//! condition (the Tide plan's step 3) — is one guard row of kind
//! `activation`, so every arm a step sits under names a row here, and one
//! `activations` row: the request as sent, its passes, and the reference sites
//! it wraps. Whether each site was wrapped is the emitter's decision
//! (`checkActivationSafety`): a request it kept unconditional wraps none.
//!
//! ## Invariants
//! - `controls` is in declaration order, which IS slot order: element i has
//!   slot i + 1 (slot 0 is the engine's own `time` and is never declared).
//! - Every guard row names a control; `slot` is null only for a name that is
//!   neither `time` nor a declared control, which the schema's `control-source`
//!   union refuses, so a validated document never produces it.
//! - A step's `kind` is the head of the SOURCE form that declares its name —
//!   the author's aggregate (`pass-graph`, `mip-chain`), not what it lowered to.
//! - A frame's steps are not expanded: a step of kind `step-group`, `select`,
//!   `pass-graph`, `draw-graph` or `mip-chain` names a `guards` or `groups` row.
//! - All storage lives in one arena owned by the Table; `deinit` is the single
//!   teardown, and every string the table hands out is arena-owned (the forest
//!   it was read from dies with the compile call).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Emitter = @import("Emitter.zig").Emitter;
const values = @import("values.zig");
/// What each step reads and writes, built beside this table from the same
/// walk (`work.zig`, the Tide plan's step 1).
pub const work = @import("work.zig");
const Reader = values.Reader;
const NodeIndex = values.NodeIndex;

/// What a frame step names: the head of the form that declares it — the eight
/// targets of the schema's `frame-step` cross-reference. The tag order is the
/// schema's own.
pub const StepKind = enum {
    render_pass,
    compute_pass,
    queue,
    step_group,
    pass_graph,
    draw_graph,
    select,
    mip_chain,
    /// No source or lowered form of a step-declaring head carries this name.
    /// The cross-ref validator refuses such a document, so this is the
    /// total-function backstop and never an authored state.
    unknown,

    /// The schema's form head, which is also the JSON spelling.
    pub fn head(self: StepKind) []const u8 {
        return switch (self) {
            .render_pass => "render-pass",
            .compute_pass => "compute-pass",
            .queue => "queue",
            .step_group => "step-group",
            .pass_graph => "pass-graph",
            .draw_graph => "draw-graph",
            .select => "select",
            .mip_chain => "mip-chain",
            .unknown => "unknown",
        };
    }

    /// The step kind a declaring form's head spells, or `unknown` for a head
    /// that declares nothing a frame may name.
    pub fn fromHead(head_name: []const u8) StepKind {
        const map = std.StaticStringMap(StepKind).initComptime(.{
            .{ "render-pass", .render_pass },
            .{ "compute-pass", .compute_pass },
            .{ "queue", .queue },
            .{ "step-group", .step_group },
            .{ "pass-graph", .pass_graph },
            .{ "draw-graph", .draw_graph },
            .{ "select", .select },
            .{ "mip-chain", .mip_chain },
        });
        return map.get(head_name) orelse .unknown;
    }

    /// Whether a group of this kind carries no guard by construction.
    pub fn isUnguardedGroup(self: StepKind) bool {
        return switch (self) {
            .step_group, .pass_graph, .draw_graph, .mip_chain => true,
            else => false,
        };
    }
};

/// One frame step: the name the author wrote and what declares it.
pub const Step = struct {
    id: []const u8,
    kind: StepKind,
};

/// One comparison key of a guard, as the author spelled it. A bare `:when`
/// (no comparison key) is reported by its effective comparison, `is-not` 0,
/// which is what the wire carries.
pub const Comparison = struct {
    /// The schema's key: `is`, `is-not`, `below`, `above`, `at-least`, `at-most`.
    op: []const u8,
    /// The comparand as the wire carries it (an f32); null when it does not
    /// evaluate or is not finite.
    value: ?f32,
};

/// One arm of a select: every comparison must hold.
pub const Case = struct {
    when: []const Comparison,
    perform: []const Step,
};

pub const GuardKind = enum {
    step_group,
    select,
    /// An `(activate …)`: wrapped around each frame site of the passes it names.
    activation,

    /// The JSON spelling — the kind of the form the author wrote.
    pub fn head(self: GuardKind) []const u8 {
        return switch (self) {
            .step_group => "step-group",
            .select => "select",
            .activation => "activate",
        };
    }
};

/// One guarded group. A `step-group` carries its comparison keys in `when`
/// and its work in `perform`; a `select` carries none of either and one
/// `cases` entry per `(case …)`. `else` is the work that runs when no
/// comparison holds — the select's `:else`, the group's `:else`.
pub const Guard = struct {
    name: []const u8,
    kind: GuardKind,
    /// The control every comparison reads: `time`, or a declared control.
    control: []const u8,
    /// 0 for `time`, the declaration index plus one otherwise.
    slot: ?u8,
    when: []const Comparison = &.{},
    perform: []const Step = &.{},
    cases: []const Case = &.{},
    else_: []const Step = &.{},
};

/// One `(activate …)`: the passes a host asks to make conditional, and on
/// what. `guards` carries the request's condition as a row of kind
/// `activation`. Where the emitter applied it is the work description's: the
/// occurrences under the request's arm (`work.Table.occurrences`), and the
/// verdict in `work.Table.requests`.
pub const Activation = struct {
    name: []const u8,
    control: []const u8,
    /// 0 for `time`, the declaration index plus one otherwise.
    slot: ?u8,
    when: []const Comparison = &.{},
    perform: []const Step = &.{},
};

/// One named sequence a frame step can name, with no guard on it.
pub const Group = struct {
    name: []const u8,
    /// `step_group`, `pass_graph`, `draw_graph` or `mip_chain`.
    kind: StepKind,
    perform: []const Step,
};

/// One `(frame …)`: its three ordered lists, unexpanded.
pub const Frame = struct {
    name: []const u8,
    init: []const Step = &.{},
    before: []const Step = &.{},
    perform: []const Step = &.{},
};

/// One declared `(control …)`. A control is an f32 by construction (the wire
/// carries four bytes and the name becomes an f32 struct member), which is why
/// there is no type field to disagree with a reflection.
pub const Control = struct {
    name: []const u8,
    /// Declaration order plus one: slot 0 is the engine's own `time`.
    slot: u8,
    /// The f32 the wire carries, already checked finite.
    default: f32,
};

/// The frame program of one compiled document. Slices are arena-owned by the
/// Table; call `deinit` once.
pub const Table = struct {
    controls: []const Control = &.{},
    guards: []const Guard = &.{},
    groups: []const Group = &.{},
    frames: []const Frame = &.{},
    /// Every `(activate …)`, in document order.
    activations: []const Activation = &.{},
    /// The effects of the steps the frames select: their own arena, so a
    /// caller that wants only the structure can free either half alone.
    work: work.Table = .{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Table) void {
        if (self.arena) |*a| a.deinit();
        self.work.deinit();
        self.* = .{};
    }
};

/// The six comparison keys of the schema's `step-group` and `case` forms, the
/// order `emitter.comparisonOfKey` spells them. All must hold.
const comparison_keys = [_][]const u8{ "is", "is-not", "below", "above", "at-least", "at-most" };

fn isComparisonKey(key: []const u8) bool {
    for (comparison_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// Build the frame-program table of a document the emitter has just walked
/// successfully. Reads only; the only failure is out of memory, which leaves
/// nothing behind.
pub fn build(gpa: Allocator, em: *const Emitter) error{OutOfMemory}!Table {
    std.debug.assert(em.controls.items.len <= 64); // pre: the emitter capped declarations at MAX_CONTROLS
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var b: Builder = .{ .a = arena.allocator(), .em = em };
    // Lowered declarations are indexed first so a source form wins its name
    // back: a named `(pass-graph :name post …)` is `pass-graph` to its author
    // although the lowered tree also holds the `step-group` emitted as `post`.
    if (em.has_low) try b.indexDeclarations(em.low, em.result.lowered_tree.?.root);
    try b.indexDeclarations(em.src, em.result.data_forest);
    try b.collectControls();
    try b.walkSource(em.result.data_forest);
    if (em.has_low) try b.walkLowered(em.result.lowered_tree.?.root);
    std.debug.assert(b.controls.items.len == em.controls.items.len); // post: one row per declaration
    return .{
        .controls = try b.controls.toOwnedSlice(b.a),
        .guards = try b.guards.toOwnedSlice(b.a),
        .groups = try b.groups.toOwnedSlice(b.a),
        .frames = try b.frames.toOwnedSlice(b.a),
        .activations = try b.activations.toOwnedSlice(b.a),
        .arena = arena,
    };
}

const Builder = struct {
    /// The Table's arena; everything that outlives `build` is allocated here.
    a: Allocator,
    em: *const Emitter,
    /// Step name → the head of the form declaring it. Keys and values borrow
    /// the trees, which live as long as `em`.
    heads: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Group names already reported, so the lowered walk does not report a
    /// container's emitted group a second time.
    reported: std.StringHashMapUnmanaged(void) = .empty,
    controls: std.ArrayList(Control) = .empty,
    guards: std.ArrayList(Guard) = .empty,
    groups: std.ArrayList(Group) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    /// The activation rows while the sites are being collected.
    activations: std.ArrayList(Activation) = .empty,

    /// Record every form a frame step may name, by the name it declares.
    fn indexDeclarations(self: *Builder, r: Reader, nodes: []const NodeIndex) error{OutOfMemory}!void {
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const head_name = r.head(idx);
            if (StepKind.fromHead(head_name) == .unknown) continue;
            const name = r.symbol(idx, "name") orelse continue;
            std.debug.assert(name.len > 0); // a named form's `:name` is never empty
            try self.heads.put(self.a, name, head_name);
        }
    }

    /// The declared controls, in the emitter's own declaration order.
    fn collectControls(self: *Builder) error{OutOfMemory}!void {
        for (self.em.controls.items, 0..) |c, i| {
            try self.controls.append(self.a, .{
                .name = try self.dupe(c.name),
                .slot = @intCast(i + 1),
                .default = c.default,
            });
        }
        std.debug.assert(self.controls.items.len == self.em.controls.items.len); // post
    }

    /// The source forest in document order: frames, guards and groups as the
    /// author wrote them, sugar containers included (`data_forest` keeps them).
    fn walkSource(self: *Builder, nodes: []const NodeIndex) error{OutOfMemory}!void {
        const r = self.em.src;
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const head_name = r.head(idx);
            if (std.mem.eql(u8, head_name, "frame")) {
                try self.addFrame(r, idx);
            } else if (std.mem.eql(u8, head_name, "step-group")) {
                const name = r.symbol(idx, "name") orelse continue;
                if (r.symbol(idx, "when") != null) try self.addGuard(r, idx, name) else try self.addGroup(name, .step_group, r, idx);
            } else if (std.mem.eql(u8, head_name, "select")) {
                try self.addSelect(r, idx);
            } else if (std.mem.eql(u8, head_name, "activate")) {
                try self.addActivation(r, idx);
            } else if (StepKind.fromHead(head_name).isUnguardedGroup()) {
                // A named graph or mip chain: its steps live in the group the
                // hook emitted under the container's own name.
                const name = r.symbol(idx, "name") orelse continue;
                const group = self.em.tables.step_groups.get(name) orelse continue;
                try self.addGroup(name, StepKind.fromHead(head_name), group.ref.reader.*, group.ref.idx);
                try self.reported.put(self.a, name, {});
            }
        }
    }

    /// The lowered forest in emission order: the frames and groups hooks
    /// emitted. A select's whole chain is skipped — its first group keeps the
    /// select's name and was reported from the source form, and its
    /// continuations are the lowering's, not the author's.
    fn walkLowered(self: *Builder, nodes: []const NodeIndex) error{OutOfMemory}!void {
        const r = self.em.low;
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const head_name = r.head(idx);
            if (std.mem.eql(u8, head_name, "frame")) {
                try self.addFrame(r, idx);
                continue;
            }
            if (!std.mem.eql(u8, head_name, "step-group")) continue;
            const name = r.symbol(idx, "name") orelse continue;
            if (self.reported.contains(name)) continue;
            if (self.loweredFromSelect(idx)) {
                try self.reported.put(self.a, name, {});
            } else if (r.symbol(idx, "when") != null) {
                try self.addGuard(r, idx, name);
            } else {
                try self.addGroup(name, .step_group, r, idx);
            }
        }
    }

    fn loweredFromSelect(self: *const Builder, idx: NodeIndex) bool {
        const prov = self.em.result.lowering_provenance.lookup(idx) orelse return false;
        return std.mem.eql(u8, self.em.src.head(prov.source_form_idx), "select");
    }

    fn addFrame(self: *Builder, r: Reader, idx: NodeIndex) error{OutOfMemory}!void {
        const name = r.symbol(idx, "name") orelse return;
        try self.frames.append(self.a, .{
            .name = try self.dupe(name),
            .init = try self.readSteps(r, idx, "init"),
            .before = try self.readSteps(r, idx, "before"),
            .perform = try self.readSteps(r, idx, "perform"),
        });
    }

    fn addGroup(self: *Builder, name: []const u8, kind: StepKind, r: Reader, idx: NodeIndex) error{OutOfMemory}!void {
        std.debug.assert(kind.isUnguardedGroup()); // pre: a guard row never lands in `groups`
        try self.groups.append(self.a, .{
            .name = try self.dupe(name),
            .kind = kind,
            .perform = try self.readSteps(r, idx, "perform"),
        });
    }

    /// Pre-condition: the form carries `:when` (the callers check).
    fn addGuard(self: *Builder, r: Reader, idx: NodeIndex, name: []const u8) error{OutOfMemory}!void {
        const control = r.symbol(idx, "when") orelse return;
        std.debug.assert(control.len > 0); // pre: `:when` names a control
        var when = try self.readComparisons(r, idx);
        if (when.len == 0) {
            // No comparison key: the group runs when the control is nonzero,
            // which the wire spells as one `is-not` 0 (`emitGuard`).
            var bare: std.ArrayList(Comparison) = .empty;
            try bare.append(self.a, .{ .op = "is-not", .value = 0 });
            when = try bare.toOwnedSlice(self.a);
        }
        try self.guards.append(self.a, .{
            .name = try self.dupe(name),
            .kind = .step_group,
            .control = try self.dupe(control),
            .slot = self.slotOf(control),
            .when = when,
            .perform = try self.readSteps(r, idx, "perform"),
            .else_ = try self.readSteps(r, idx, "else"),
        });
    }

    /// Pre-condition: the form is a `(select …)`.
    fn addSelect(self: *Builder, r: Reader, idx: NodeIndex) error{OutOfMemory}!void {
        const name = r.symbol(idx, "name") orelse return;
        const control = r.symbol(idx, "on") orelse return;
        var cases: std.ArrayList(Case) = .empty;
        for (r.children(idx)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            if (!std.mem.eql(u8, r.head(c), "case")) continue;
            const when = try self.readComparisons(r, c);
            std.debug.assert(when.len > 0); // pre: the hook refuses a case with no comparison key
            try cases.append(self.a, .{ .when = when, .perform = try self.readSteps(r, c, "perform") });
        }
        std.debug.assert(cases.items.len > 0); // post: the schema's head-set floor is one case
        try self.guards.append(self.a, .{
            .name = try self.dupe(name),
            .kind = .select,
            .control = try self.dupe(control),
            .slot = self.slotOf(control),
            .cases = try cases.toOwnedSlice(self.a),
            .else_ = try self.readSteps(r, idx, "else"),
        });
    }

    /// Pre-condition: the form is an `(activate …)`. One guard row, so the arm
    /// an activated step sits under resolves like any other, and one
    /// activation row.
    fn addActivation(self: *Builder, r: Reader, idx: NodeIndex) error{OutOfMemory}!void {
        const name = r.symbol(idx, "name") orelse return;
        const control = r.symbol(idx, "when") orelse return;
        var when = try self.readComparisons(r, idx);
        if (when.len == 0) {
            // No comparison key: the passes run when the control is nonzero,
            // as a bare `(step-group :when …)` does (`emitGuard`).
            var bare: std.ArrayList(Comparison) = .empty;
            try bare.append(self.a, .{ .op = "is-not", .value = 0 });
            when = try bare.toOwnedSlice(self.a);
        }
        const perform = try self.readSteps(r, idx, "perform");
        try self.guards.append(self.a, .{
            .name = try self.dupe(name),
            .kind = .activation,
            .control = try self.dupe(control),
            .slot = self.slotOf(control),
            .when = when,
            .perform = perform,
        });
        try self.activations.append(self.a, .{
            .name = try self.dupe(name),
            .control = try self.dupe(control),
            .slot = self.slotOf(control),
            .when = when,
            .perform = perform,
        });
    }

    /// The comparison keys of a guard or a case, in authored order.
    fn readComparisons(self: *Builder, r: Reader, form: NodeIndex) error{OutOfMemory}![]const Comparison {
        var out: std.ArrayList(Comparison) = .empty;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .kvpair) continue;
            const kv = r.tree.kvpairHeader(c);
            if (!isComparisonKey(kv.key)) continue;
            try out.append(self.a, .{ .op = try self.dupe(kv.key), .value = try self.comparand(r, kv.value) });
        }
        std.debug.assert(out.items.len <= comparison_keys.len); // post: each key appears once
        return out.toOwnedSlice(self.a);
    }

    /// One comparison's comparand as the wire carries it, or null when it does
    /// not evaluate to a finite f32. The emitter evaluated every comparand it
    /// emitted and refused the rest, so null is reachable only for a guard no
    /// frame performs. Out of memory unwinds as itself (never as a null): it is
    /// not a verdict about the document — the same rule `emitGuard` follows.
    fn comparand(self: *const Builder, r: Reader, node: NodeIndex) error{OutOfMemory}!?f32 {
        const n = values.evalNodeF64(self.em.gpa, r.tree, self.em.schema, &self.em.env, node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const f: f32 = @floatCast(n);
        return if (std.math.isFinite(f)) f else null;
    }

    /// The steps of one ordered list, unexpanded, or empty when absent.
    fn readSteps(self: *Builder, r: Reader, form: NodeIndex, key: []const u8) error{OutOfMemory}![]const Step {
        const elems = r.vectorNodes(form, key) orelse return &.{};
        var out: std.ArrayList(Step) = .empty;
        for (elems) |elem| {
            const id = r.elemSymbol(elem) orelse continue;
            const head_name = self.heads.get(id) orelse "";
            try out.append(self.a, .{ .id = try self.dupe(id), .kind = StepKind.fromHead(head_name) });
        }
        std.debug.assert(out.items.len <= elems.len); // post: a step is either read or skipped, never added
        return out.toOwnedSlice(self.a);
    }

    /// The control slot a guard reads: 0 for `time`, the declaration index
    /// plus one for a declared control, null for a name that is neither.
    fn slotOf(self: *const Builder, control: []const u8) ?u8 {
        if (std.mem.eql(u8, control, "time")) return 0;
        for (self.em.controls.items, 0..) |c, i| {
            if (std.mem.eql(u8, c.name, control)) return @intCast(i + 1);
        }
        return null;
    }

    fn dupe(self: *const Builder, s: []const u8) error{OutOfMemory}![]const u8 {
        return self.a.dupe(u8, s);
    }
};

// ============================================================================
// Tests
// ============================================================================
//
// Discovered via `complete.zig`'s test block, so they run under
// `zig build test-sjon` and `zig build test-standalone`.

const testing = std.testing;
const Compiler = @import("Compiler.zig").Compiler;

/// Compile `source` and return its frame-program table. The caller deinits it.
fn programOf(source: [:0]const u8) !Table {
    var table: Table = .{};
    errdefer table.deinit();
    const pngb = try Compiler.compileWithOptions(testing.allocator, source, .{ .frame_program = &table });
    testing.allocator.free(pngb);
    return table;
}

/// One pipeline and three full-screen passes that differ only by clear colour.
const base =
    \\(shader-module :name m :code """
    \\@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
    \\  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
    \\  return vec4f(p[i], 0.0, 1.0);
    \\}
    \\@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0); }
    \\""")
    \\(render-pipeline :name pipe :layout auto
    \\  (vertex :module m :entry vs)
    \\  (fragment :module m :entry fs (color-target :format preferred-canvas-format)))
    \\(render-pass :name red :pipeline pipe
    \\  (color-attachment :view context-current-texture :clear-value [0.8 0.1 0.1 1] :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\(render-pass :name blue :pipeline pipe
    \\  (color-attachment :view context-current-texture :clear-value [0.1 0.1 0.8 1] :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\(render-pass :name green :pipeline pipe
    \\  (color-attachment :view context-current-texture :clear-value [0.1 0.8 0.1 1] :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\
;

fn expectStep(step: Step, id: []const u8, kind: StepKind) !void {
    try testing.expectEqualStrings(id, step.id);
    try testing.expectEqual(kind, step.kind);
}

fn expectComparison(comparison: Comparison, op: []const u8, value: ?f32) !void {
    try testing.expectEqualStrings(op, comparison.op);
    if (value) |v| try testing.expectEqual(v, comparison.value.?) else try testing.expect(comparison.value == null);
}
