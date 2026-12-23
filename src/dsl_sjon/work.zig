//! What each step of a frame program reads and writes — the work description.
//!
//! The Tide plan's step 1 asks a host to identify work and inputs BEFORE
//! baking: which steps a frame runs, in what order, nested where, and — the
//! half no output stated — which resources each one reads, writes or defines.
//! `frame_program.zig` reads the document's STRUCTURE (controls, guards,
//! groups, frames); this module reads its EFFECTS beside that table, from the
//! same validated forest and the emitter's finished tables, after
//! `Emitter.run` succeeded. `pngine validate --json` prints both as
//! `frameProgram`.
//!
//! ## Where every fact comes from
//!
//! - Attachments, commands, vertex/index buffers and queue actions are read off
//!   the pass/queue form the author wrote.
//! - Bind groups are NOT re-read off their forms. A layout-less `(bind-group …)`
//!   derives one pruned instance per pipeline, `:prune-unused` and
//!   `:auto-uniforms` change the entry list, and a pool resolves its member at
//!   run time; none of that is visible from the form alone. The emitter records
//!   what it actually bound, at the seam that bound it (`Log`), and only when a
//!   caller asks for the description.
//! - Whether a bound buffer is read or written is the SHADER's declaration:
//!   wgslender's reflection of the module a pipeline stage names, scoped to the
//!   entry points that reach the binding. No shader body is parsed here.
//!
//! ## Invariants
//!
//! - One `Step` per declared pass and queue, named by its `:name`. The same
//!   name performed twice is one step and two `Occurrence`s.
//! - An `Occurrence` names one reference site: its frame, its list, the groups
//!   expanded to reach it and the guard arms that contain it.
//! - `accesses` never claims more than the compiler knows: a binding whose
//!   access the reflection does not state is `unknown`, and the step says so in
//!   `uncertain`.
//! - `occurrences` is the frame as EMITTED: a pass an activation request makes
//!   conditional stands there once per request that may select it, under that
//!   request's arm and the `:else` arms of the requests before it — one row per
//!   `exec_pass` the artifact declares. `authored` is the same frame as
//!   written, one row per reference site, and is what `skip.zig` judges.
//! - All storage lives in one arena owned by the Table; `deinit` is the single
//!   teardown, and every string is arena-owned (the forest it was read from
//!   dies with the compile call).

const std = @import("std");
const Allocator = std.mem.Allocator;

const reflect = @import("reflect");
const Emitter = @import("Emitter.zig").Emitter;
const frame_program = @import("frame_program.zig");
/// Whether a step may be skipped, judged from this table (`skip.zig`).
pub const skip = @import("skip.zig");
const values = @import("values.zig");
const Reader = values.Reader;
const NodeIndex = values.NodeIndex;

/// The name an attachment gives the canvas.
pub const canvas: []const u8 = "context-current-texture";

/// WebGPU's colour-attachment floor, and the width of the wire's MRT opcode.
const max_color_attachments: usize = 8;

/// Every head the description reads a form of. `wgsl` is here for a fragment's
/// origin; nothing else about a fragment is read off its form.
const indexed_heads = [_][]const u8{
    "buffer",       "texture", "texture-view",  "sampler",       "render-pass",
    "compute-pass", "queue",   "render-bundle", "shader-module", "wgsl",
    "frame",        "select",  "pass-graph",    "draw-graph",    "mip-chain",
};

/// Iterations the occurrence walk may take. A compiled document already
/// finished the emitter's own frame walk, which refuses one that exceeds its
/// budget; this walk visits no more elements than that one did, plus one pop
/// per group. The bound is a backstop, never a verdict about a document.
const max_walk_iterations: usize = 8192;

/// Unbound rows one step may carry. A shader declares at most four groups of
/// 256 bindings, and a pipeline binds far fewer; the bound backs an assertion.
const max_unbound: usize = 1024;

/// Where a form was written. `line == 0` marks no origin: a form a hook built
/// with no source of its own. `file` is empty for the document the caller
/// named and names the file otherwise (an imported document).
pub const Span = struct {
    file: []const u8 = "",
    line: u32 = 0,
    col: u32 = 0,
    end_line: u32 = 0,
    end_col: u32 = 0,

    pub const none: Span = .{};

    pub fn known(self: Span) bool {
        return self.line != 0;
    }
};

/// What a step does to a resource.
pub const Access = enum {
    /// Reads its current content.
    read,
    /// Writes part of it; what was there may survive.
    write,
    /// Writes all of it, so nothing of what was there can: an attachment
    /// `clear`, a resolve target, a whole-resource host write.
    define,
    /// Leaves it with no defined content: an attachment with `store-op: discard`.
    discard,
    /// Bound by the step, and no entry point of its pipeline reaches the slot:
    /// the resource is set and never touched.
    unused,
    /// Bound by the step, but whether an entry point reaches it — or how — is
    /// not stated by the reflection.
    unknown,

    /// The stronger of two accesses to one binding, merged over the stages of a
    /// pipeline. `unknown` wins over everything: a known half cannot stand in
    /// for a fact the other half does not state.
    pub fn stronger(self: Access, other: Access) Access {
        if (self == other) return self;
        if (self == .unknown or other == .unknown) return .unknown;
        if (self == .unused) return other;
        if (other == .unused) return self;
        if (self == .define or other == .define) return .define;
        if (self == .write or other == .write) return .write;
        return .read;
    }
};

/// The route a step takes to a resource.
pub const Via = enum {
    attachment,
    resolve,
    binding,
    vertex_buffer,
    index_buffer,
    indirect,
    queue,

    pub fn json(self: Via) []const u8 {
        return switch (self) {
            .attachment => "attachment",
            .resolve => "resolve",
            .binding => "binding",
            .vertex_buffer => "vertex-buffer",
            .index_buffer => "index-buffer",
            .indirect => "indirect",
            .queue => "queue",
        };
    }
};

/// One thing a step does to one resource.
pub const AccessRow = struct {
    resource: []const u8,
    access: Access,
    via: Via,
    /// Which: the aspect of an attachment (`color`, `depth`), how a binding is
    /// declared (`uniform`, `storage-read`, `storage-read-write`, `texture`,
    /// `storage-texture-write`, `sampler`), or a queue action's head.
    detail: []const u8,
    /// The `(texture-view …)` the author named, when the resource is reached
    /// through one; empty otherwise.
    view: []const u8 = "",
};

/// One `(color-attachment …)` or the `(depth-stencil-attachment …)`.
pub const Attachment = struct {
    aspect: enum { color, depth },
    /// The texture, followed through a `(texture-view …)`; the canvas is
    /// `context-current-texture`.
    texture: []const u8,
    view: []const u8,
    resolve: ?[]const u8 = null,
    /// false for `clear`.
    load: bool,
    /// false for `discard`.
    store: bool,
};

/// One draw, dispatch or queue action, in document order.
pub const Command = struct {
    /// The form's head.
    kind: []const u8,
    /// The statically evaluated counts: `draw` — vertex count, instance count,
    /// first instance; `draw-indexed` — index count, instance count, first
    /// instance; `dispatch` — x, y, z. Zero where the kind has none.
    counts: [3]u32 = .{ 0, 0, 0 },
    /// The buffer an indirect command reads its arguments from.
    indirect: ?[]const u8 = null,
    /// A queue action's endpoints: `destination` is the buffer a `write-buffer`
    /// or `resolve-query-set` fills, `source` the buffer a copy reads.
    destination: ?[]const u8 = null,
    source: ?[]const u8 = null,
    /// What a `write-buffer` carries: a `(data …)` name or a runtime builtin.
    data: ?[]const u8 = null,
    /// The `(render-bundle …)` that recorded it, when the step replays one.
    bundle: ?[]const u8 = null,
};

/// One entry of a bind group, as the emitter bound it.
pub const Bound = struct {
    binding: u8,
    resource: []const u8,
    access: Access,
    detail: []const u8,
    /// The `(texture-view …)` the entry names, when it names one.
    view: []const u8 = "",
};

/// One bind group a step sets.
pub const Binding = struct {
    /// The `(bind-group …)` by name.
    group: []const u8,
    /// `@group(N)`.
    index: u8,
    /// Members of a `:pool`; 1 when the group is not pooled.
    members: u8 = 1,
    entries: []const Bound = &.{},
};

/// A slot an entry point of the pipeline reaches and none of the groups a step
/// sets binds. The browser refuses such a bind group when it is created. The
/// compiler does not always refuse it first — when another group in the document
/// binds the same slot numbers, its join finds that one and asks no further — so
/// the description states it: a generated module whose bindings differ from the
/// groups written for it shows up here, before anything is baked.
pub const Unbound = struct {
    group: u8,
    binding: u8,
    /// The WGSL variable the entry point reads.
    variable: []const u8,
    /// The module that declares it.
    module: []const u8,
    /// The stage of the entry point that reaches it.
    stage: []const u8,
};

/// One declared pass or queue.
pub const Step = struct {
    id: []const u8,
    /// `render-pass`, `compute-pass` or `queue`.
    kind: frame_program.StepKind,
    origin: Span = .{},
    pipeline: ?[]const u8 = null,
    attachments: []const Attachment = &.{},
    commands: []const Command = &.{},
    /// In slot order.
    bindings: []const Binding = &.{},
    vertex_buffers: []const []const u8 = &.{},
    index_buffer: ?[]const u8 = null,
    /// The `(render-bundle …)` forms a render pass replays.
    executes: []const []const u8 = &.{},
    /// Reached by the pipeline and bound by none of the step's groups.
    unbound: []const Unbound = &.{},
    accesses: []const AccessRow = &.{},
    /// What the compiler could not decide about this step, each a sentence.
    uncertain: []const []const u8 = &.{},
};

/// Which arm of a guard holds an occurrence.
pub const Arm = struct {
    /// The guard as the author wrote it: a `(step-group …)` or `(select …)` name.
    guard: []const u8,
    arm: enum { perform, else_ },
    /// The 1-based case of a `(select …)`; 0 for a plain `(step-group …)`.
    case: u32 = 0,
};

/// One of a frame's lists, in the order a frame runs them.
pub const List = enum { init, before, perform };

/// One reference site of a step: where a frame runs it.
pub const Occurrence = struct {
    id: []const u8,
    kind: frame_program.StepKind,
    frame: []const u8,
    list: List,
    /// The groups expanded to reach it, outermost first.
    path: []const []const u8 = &.{},
    /// The guard arms that contain it, outermost first.
    under: []const Arm = &.{},
    /// The step's position in the frame's expanded order: `init`, then `before`,
    /// then `perform`, groups inlined. The order a submission runs them in.
    order: u32,
};

/// A buffer, a texture or the canvas.
pub const ResourceKind = enum { buffer, texture, canvas };

/// One declared buffer or texture, or the canvas.
pub const Resource = struct {
    name: []const u8,
    kind: ResourceKind,
    origin: Span = .{},
    /// A buffer's bytes.
    size: ?u32 = null,
    /// A buffer's `:usage`, as authored.
    usage: []const []const u8 = &.{},
    /// A texture's `:format`, as authored.
    format: []const u8 = "",
    sample_count: u32 = 1,
    extent: enum { explicit, canvas, image_bitmap, unknown } = .unknown,
    /// A canvas-tracking texture's `:scale`.
    scale: ?f32 = null,
    /// Members of a `:pool`; 1 when the resource is not pooled.
    pool: u8 = 1,
    /// The `(texture-view …)` forms declared over a texture.
    views: []const []const u8 = &.{},
};

/// Where one declared control, guard, case, group or frame was written. The
/// rows beside it (`controls`, `guards`, `groups`, `frames`) keep the keys they
/// have always carried; their origins are stated here.
pub const OriginRow = struct {
    /// `control`, `guard`, `case`, `group` or `frame`.
    kind: []const u8,
    name: []const u8,
    /// The 1-based case of a `(select …)`; null for every other kind.
    case: ?u32 = null,
    origin: Span,
};

/// One `@location`/`@builtin` slot of an entry point.
pub const Io = struct {
    name: []const u8,
    location: ?u32,
    builtin: []const u8,
    typ: []const u8,
};

/// One entry point of a module, from wgslender's reflection.
pub const EntryPoint = struct {
    name: []const u8,
    stage: []const u8,
    workgroup_size: [3]u32,
    /// The binding variables this entry point's call graph reaches.
    resources: []const []const u8 = &.{},
    inputs: []const Io = &.{},
    outputs: []const Io = &.{},
};

/// One `@group/@binding` declaration of a module.
pub const ModuleBinding = struct {
    group: u32,
    binding: u32,
    variable: []const u8,
    address_space: []const u8,
    /// `read`, `write`, `read_write`, or the access of a storage texture.
    access: []const u8 = "",
    typ: []const u8,
};

/// One `struct` of a module, with its layout.
pub const StructLayout = struct {
    name: []const u8,
    size: u32,
    alignment: u32,
    fields: []const reflect.Field,
};

/// One shader module or `(wgsl …)` fragment.
pub const Module = struct {
    name: []const u8,
    /// A root a pipeline names, or a fragment others assemble.
    kind: enum { module, fragment },
    origin: Span = .{},
    /// The `:file` it was read from; null for inline `:code`.
    file: ?[]const u8 = null,
    imports: []const []const u8 = &.{},
    /// The names a fragment leaves open for its importer.
    requires: []const []const u8 = &.{},
    entry_points: []const EntryPoint = &.{},
    bindings: []const ModuleBinding = &.{},
    structs: []const StructLayout = &.{},
    /// Set when the module's reflection is missing: the compiler warned and
    /// shipped the text, and nothing here can say what the module touches.
    unreflected: bool = false,
};

/// Whether a frame may skip one pass, judged as if it were the only step a
/// request named and every other step ran as written: what a host reads before
/// it sends an activation request. `readers` are the later readers the verdict
/// accounts for, each with the producers that still define what it reads.
pub const Skip = struct {
    step: []const u8,
    verdict: skip.Verdict,
    hazards: []const skip.Hazard = &.{},
    readers: []const skip.Reader = &.{},
};

/// One activation request's verdict, as the emitter applied it. `applied` is
/// false for a request the emitter kept unconditional — `hazards` then say why
/// — and for one an earlier request already carries: the same passes on the
/// same condition are one request, and `folded_into` names the one(s) whose
/// guard wraps its sites.
pub const Request = struct {
    /// The `(activate …)`'s row in `frame_program.Table.activations`.
    activation: usize,
    name: []const u8,
    applied: bool,
    verdict: skip.Verdict,
    hazards: []const skip.Hazard = &.{},
    folded_into: ?[]const u8 = null,
};

/// The work description of one compiled document. Slices are arena-owned by
/// the Table; call `deinit` once.
pub const Table = struct {
    steps: []const Step = &.{},
    occurrences: []const Occurrence = &.{},
    /// The frame as written: one occurrence per reference site.
    authored: []const Occurrence = &.{},
    resources: []const Resource = &.{},
    modules: []const Module = &.{},
    origins: []const OriginRow = &.{},
    /// One row per render and compute pass, in `steps` order.
    skips: []const Skip = &.{},
    /// One row per `(activate …)`, in document order.
    requests: []const Request = &.{},
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *Table) void {
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    /// The step named `id`, or null when the document declares none.
    pub fn step(self: *const Table, id: []const u8) ?*const Step {
        for (self.steps) |*s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }
};

// ============================================================================
// The emitter's record of what it bound
// ============================================================================

/// One entry of a bind-group instance, as the emitter encoded it.
pub const BoundEntry = struct {
    binding: u8,
    kind: enum { buffer, texture, texture_view, sampler },
    /// The declared resource's name — a pool's name, for a pooled entry.
    resource: []const u8,
    /// An `:auto-uniforms` slot the compiler inferred.
    inferred: bool = false,
};

/// One bind-group instance's final entry list: after `:prune-unused`, after a
/// layout-less group derived the entries one pipeline reaches, inferred slots
/// included. `base` is the first id the instance (or its pool) reserved.
pub const GroupEntries = struct {
    name: []const u8,
    group_index: u8,
    base: u16,
    entries: []const BoundEntry,
};

/// One `set_bind_group` a pass or bundle issued: which named group, at which
/// slot, and which instance (by `base`) it resolved to.
pub const PassGroup = struct {
    owner: []const u8,
    slot: u8,
    group: []const u8,
    base: u16,
    members: u8,
};

/// What the emitter bound, recorded at the seam and read once by `build`. The
/// names borrow the trees; the entry slices are `gpa`-owned.
pub const Log = struct {
    groups: std.ArrayList(GroupEntries) = .empty,
    pass_groups: std.ArrayList(PassGroup) = .empty,

    pub fn deinit(self: *Log, gpa: Allocator) void {
        for (self.groups.items) |g| gpa.free(g.entries);
        self.groups.deinit(gpa);
        self.pass_groups.deinit(gpa);
        self.* = .{};
    }
};

// ============================================================================
// Building
// ============================================================================

/// Build the work description of a document the emitter has just walked
/// successfully. `program` is the frame-program table built from the same walk;
/// its frames and guards are read here and not re-derived. Reads only; the only
/// failure is out of memory, which leaves nothing behind.
pub fn build(gpa: Allocator, em: *const Emitter, program: *const frame_program.Table) error{OutOfMemory}!Table {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var b: Builder = .{ .arena = arena.allocator(), .em = em, .program = program };
    try b.indexForms();
    try b.collectSteps();
    try b.collectOccurrences();
    try b.collectResources();
    try b.collectModules();
    try b.collectOrigins();
    try b.expandActivations();
    std.debug.assert(b.path.items.len == 0 and b.arms.items.len == 0); // post: the walk closed every group
    var table: Table = .{
        .steps = try b.steps.toOwnedSlice(b.arena),
        .occurrences = try b.occurrences.toOwnedSlice(b.arena),
        .authored = try b.authored.toOwnedSlice(b.arena),
        .resources = try b.resources.toOwnedSlice(b.arena),
        .modules = try b.modules.toOwnedSlice(b.arena),
        .origins = try b.origins.toOwnedSlice(b.arena),
    };
    table.skips = try b.judgeSteps(&table);
    table.requests = try b.judgeRequests(&table);
    // Last: the arena is taken BY VALUE, so it must already hold every buffer
    // the verdict rows allocated — a copy taken earlier would leak them.
    table.arena = arena;
    return table;
}

fn among(list: []const []const u8, id: []const u8) bool {
    for (list) |name| {
        if (std.mem.eql(u8, name, id)) return true;
    }
    return false;
}

fn appendOnce(arena: Allocator, list: *std.ArrayList([]const u8), id: []const u8) error{OutOfMemory}!void {
    if (among(list.items, id)) return;
    try list.append(arena, id);
}

/// Whether a request is in some pass's activation chain: the emitter wraps a
/// site from its chain, and left every request it kept out of all of them.
fn inAChain(em: *const Emitter, name: []const u8) bool {
    var chains = em.tables.activation_chains.iterator();
    while (chains.next()) |entry| {
        for (entry.value_ptr.items) |index| {
            if (std.mem.eql(u8, em.tables.activation_order.items[index].name, name)) return true;
        }
    }
    return false;
}

/// One form and the tree it lives in. A group, a view or a lowered form may be
/// read from a different tree than the form that named it.
const FormRef = struct { r: *const Reader, idx: NodeIndex };

/// A resource name followed to the texture it reaches.
const Reached = struct { texture: []const u8, view: []const u8 = "" };

/// The guard an inlined group belongs to as its author wrote it.
const Author = struct { guard: []const u8, case: u32 };

/// One declared `(texture-view …)`, before its strings are copied.
const ViewDecl = struct { texture: []const u8, view: []const u8 };

/// One list of the occurrence walk, on the explicit stack.
const Walk = struct {
    r: *const Reader,
    steps: []const NodeIndex,
    at: usize = 0,
    /// The group whose list this is, named as the reference site spelled it;
    /// both null on a frame's own list.
    group: ?FormRef = null,
    name: []const u8 = "",
    /// Whether the list is the group's `:perform` or its `:else`.
    phase: enum { perform, else_ } = .perform,
};

const Builder = struct {
    /// The Table's arena; everything that outlives `build` is allocated here.
    arena: Allocator,
    em: *const Emitter,
    program: *const frame_program.Table,
    /// Name → form, for every indexed head. A source form wins its name back
    /// over a lowered one, as `frame_program` indexes them.
    index: std.StringHashMapUnmanaged(FormRef) = .empty,
    steps: std.ArrayList(Step) = .empty,
    /// The frame as written; `occurrences` is derived from it.
    authored: std.ArrayList(Occurrence) = .empty,
    occurrences: std.ArrayList(Occurrence) = .empty,
    resources: std.ArrayList(Resource) = .empty,
    modules: std.ArrayList(Module) = .empty,
    origins: std.ArrayList(OriginRow) = .empty,
    /// Scratch for the occurrence walk: the groups and guard arms open around
    /// the step being read.
    path: std.ArrayList([]const u8) = .empty,
    arms: std.ArrayList(Arm) = .empty,
    /// Every `(texture-view …)` over a declared texture, gathered before the
    /// resources: a view is usually declared right after its texture, but need not be.
    views: std.ArrayList(ViewDecl) = .empty,
    /// Where the frame being walked starts in `occurrences`, for its own order.
    order_base: usize = 0,

    fn dupe(self: *const Builder, s: []const u8) error{OutOfMemory}![]const u8 {
        return self.arena.dupe(u8, s);
    }

    fn dupeAll(self: *const Builder, list: []const []const u8) error{OutOfMemory}![]const []const u8 {
        const out = try self.arena.alloc([]const u8, list.len);
        for (list, out) |s, *o| o.* = try self.dupe(s);
        return out;
    }

    /// The symbols of a vector key, copied into the arena.
    fn symbolList(self: *const Builder, r: *const Reader, form: NodeIndex, key: []const u8) error{OutOfMemory}![]const []const u8 {
        const elems = r.vectorNodes(form, key) orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (elems) |e| {
            const s = r.elemSymbol(e) orelse continue;
            try out.append(self.arena, try self.dupe(s));
        }
        std.debug.assert(out.items.len <= elems.len); // post: an element is read or skipped
        return out.toOwnedSlice(self.arena);
    }

    /// The form's origin, with its file copied into the arena: a composed
    /// document names a file the composition owns, which dies with the compile.
    fn spanOf(self: *const Builder, r: *const Reader, node: NodeIndex) error{OutOfMemory}!Span {
        const located = self.em.locate(r, node) orelse return .{};
        return .{
            .file = try self.dupe(located.file),
            .line = located.line,
            .col = located.col,
            .end_line = located.end_line,
            .end_col = located.end_col,
        };
    }

    fn formOf(self: *const Builder, name: []const u8) ?FormRef {
        return self.index.get(name);
    }

    /// A u32 slot, evaluated. The emitter already read every slot the walk
    /// emits and refused one that did not evaluate, so a miss here is a slot
    /// the walk never reads; it reports as zero.
    fn count(self: *const Builder, r: *const Reader, form: NodeIndex, key: []const u8) u32 {
        return r.evalU32(self.em.gpa, self.em.schema, &self.em.env, form, key) catch null orelse 0;
    }

    // ---- indexing ---------------------------------------------------------

    fn indexForms(self: *Builder) error{OutOfMemory}!void {
        try self.indexTree(&self.em.src, self.em.result.data_forest);
        if (self.em.has_low) try self.indexTree(&self.em.low, self.em.result.lowered_tree.?.root);
    }

    fn indexTree(self: *Builder, r: *const Reader, nodes: []const NodeIndex) error{OutOfMemory}!void {
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            if (!isIndexedHead(r.head(idx))) continue;
            const name = r.symbol(idx, "name") orelse continue;
            std.debug.assert(name.len > 0); // pre: a named form's `:name` is never empty
            const gop = try self.index.getOrPut(self.arena, name);
            if (!gop.found_existing) gop.value_ptr.* = .{ .r = r, .idx = idx };
        }
    }

    fn isIndexedHead(head: []const u8) bool {
        for (indexed_heads) |h| {
            if (std.mem.eql(u8, h, head)) return true;
        }
        return false;
    }

    /// Whether `form` is the declaration the index kept for `name`: a source
    /// form wins its name back over a lowered one.
    fn isKept(self: *const Builder, r: *const Reader, idx: NodeIndex, name: []const u8) bool {
        const kept = self.formOf(name) orelse return false;
        return kept.idx == idx and kept.r == r;
    }

    // ---- steps ------------------------------------------------------------

    /// One `Step` per declared pass and queue, in document order.
    fn collectSteps(self: *Builder) error{OutOfMemory}!void {
        try self.collectStepsTree(&self.em.src, self.em.result.data_forest);
        if (self.em.has_low) try self.collectStepsTree(&self.em.low, self.em.result.lowered_tree.?.root);
    }

    fn collectStepsTree(self: *Builder, r: *const Reader, nodes: []const NodeIndex) error{OutOfMemory}!void {
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const kind = frame_program.StepKind.fromHead(r.head(idx));
            if (kind != .render_pass and kind != .compute_pass and kind != .queue) continue;
            const name = r.symbol(idx, "name") orelse continue;
            if (!self.isKept(r, idx, name)) continue;
            try self.steps.append(self.arena, try self.buildStep(r, idx, name, kind));
        }
    }

    fn buildStep(self: *Builder, r: *const Reader, form: NodeIndex, name: []const u8, kind: frame_program.StepKind) error{OutOfMemory}!Step {
        std.debug.assert(kind == .render_pass or kind == .compute_pass or kind == .queue); // pre: a step kind
        var accesses: std.ArrayList(AccessRow) = .empty;
        var uncertain: std.ArrayList([]const u8) = .empty;
        var step: Step = .{ .id = try self.dupe(name), .kind = kind, .origin = try self.spanOf(r, form) };
        if (kind == .queue) {
            step.commands = try self.queueActions(r, form, &accesses);
        } else {
            if (r.symbol(form, "pipeline")) |p| step.pipeline = try self.dupe(p);
            if (kind == .render_pass) {
                step.attachments = try self.attachments(r, form, &accesses);
                step.executes = try self.symbolList(r, form, "execute-bundles");
            }
            step.commands = try self.commands(r, form, step.executes, &accesses);
            try self.vertexAndIndexBuffers(r, form, &step, &accesses);
            var unbound: std.ArrayList(Unbound) = .empty;
            step.bindings = try self.bindings(name, step.pipeline, step.executes, &accesses, &unbound, &uncertain);
            step.unbound = try unbound.toOwnedSlice(self.arena);
        }
        step.accesses = try accesses.toOwnedSlice(self.arena);
        step.uncertain = try uncertain.toOwnedSlice(self.arena);
        std.debug.assert(step.id.len > 0); // post: named
        return step;
    }

    /// Append an access unless the step already carries the identical one: the
    /// vertex and fragment stages of one pipeline bind the same buffer twice.
    /// The one door an access row leaves through, so it is where the row's three
    /// strings are copied: every caller read them off a form, a declaration or
    /// a declaration's texture, and all of those die with the compile call.
    fn addAccess(self: *Builder, accesses: *std.ArrayList(AccessRow), row: AccessRow) error{OutOfMemory}!void {
        for (accesses.items) |have| {
            if (have.access == row.access and have.via == row.via and
                std.mem.eql(u8, have.resource, row.resource) and
                std.mem.eql(u8, have.detail, row.detail) and
                std.mem.eql(u8, have.view, row.view)) return;
        }
        try accesses.append(self.arena, .{
            .resource = try self.dupe(row.resource),
            .access = row.access,
            .via = row.via,
            .detail = try self.dupe(row.detail),
            .view = try self.dupe(row.view),
        });
    }

    /// The texture an attachment or binding name reaches, followed through a
    /// `(texture-view …)`. The canvas is its own resource; a name the document
    /// declares as neither is returned as written.
    fn textureOf(self: *const Builder, name: []const u8) Reached {
        if (std.mem.eql(u8, name, canvas)) return .{ .texture = name };
        const info = self.em.attachmentInfo(name) orelse return .{ .texture = name };
        if (std.mem.eql(u8, info.texture_name, name)) return .{ .texture = name };
        return .{ .texture = info.texture_name, .view = name };
    }

    /// The attachments of a render pass, in author order, and what each does
    /// to its texture: `clear` defines it, `load` reads it, `store` keeps what
    /// the pass wrote, `discard` leaves it undefined, and a resolve target is
    /// written whole.
    fn attachments(self: *Builder, r: *const Reader, form: NodeIndex, accesses: *std.ArrayList(AccessRow)) error{OutOfMemory}![]const Attachment {
        var out: std.ArrayList(Attachment) = .empty;
        var it = r.childrenWithHead(form, "color-attachment");
        while (it.next()) |c| {
            const view = r.symbol(c, "view") orelse continue;
            const load = std.mem.eql(u8, r.symbol(c, "load-op") orelse "clear", "load");
            const store = !std.mem.eql(u8, r.symbol(c, "store-op") orelse "store", "discard");
            const reached = self.textureOf(view);
            try out.append(self.arena, .{
                .aspect = .color,
                .texture = try self.dupe(reached.texture),
                .view = try self.dupe(view),
                .resolve = if (r.symbol(c, "resolve-target")) |rt| try self.dupe(rt) else null,
                .load = load,
                .store = store,
            });
            try self.attachmentAccess(accesses, reached, "color", load, store);
            if (r.symbol(c, "resolve-target")) |rt| {
                const res = self.textureOf(rt);
                try self.addAccess(accesses, .{ .resource = res.texture, .access = .define, .via = .resolve, .detail = "color", .view = res.view });
            }
        }
        if (r.child(form, "depth-stencil-attachment")) |da| {
            const view = r.symbol(da, "view") orelse "";
            const load = std.mem.eql(u8, r.symbol(da, "depth-load-op") orelse "clear", "load");
            const store = !std.mem.eql(u8, r.symbol(da, "depth-store-op") orelse "store", "discard");
            const reached = self.textureOf(view);
            try out.append(self.arena, .{ .aspect = .depth, .texture = try self.dupe(reached.texture), .view = try self.dupe(view), .load = load, .store = store });
            try self.attachmentAccess(accesses, reached, "depth", load, store);
        }
        std.debug.assert(out.items.len <= max_color_attachments + 1); // post: the wire's colour cap plus depth
        return out.toOwnedSlice(self.arena);
    }

    fn attachmentAccess(self: *Builder, accesses: *std.ArrayList(AccessRow), reached: Reached, aspect: []const u8, load: bool, store: bool) error{OutOfMemory}!void {
        try self.addAccess(accesses, .{ .resource = reached.texture, .access = if (load) .read else .define, .via = .attachment, .detail = aspect, .view = reached.view });
        // A pass that cleared already owns everything it stored.
        if (store and load) try self.addAccess(accesses, .{ .resource = reached.texture, .access = .write, .via = .attachment, .detail = aspect, .view = reached.view });
        if (!store) try self.addAccess(accesses, .{ .resource = reached.texture, .access = .discard, .via = .attachment, .detail = aspect, .view = reached.view });
    }

    /// The draws and dispatches of a pass, in document order, including those
    /// a replayed render bundle recorded. An indirect command reads its
    /// arguments from a buffer; the counts of a direct one are the emitter's
    /// own evaluated values.
    fn commands(self: *Builder, r: *const Reader, form: NodeIndex, bundles: []const []const u8, accesses: *std.ArrayList(AccessRow)) error{OutOfMemory}![]const Command {
        var out: std.ArrayList(Command) = .empty;
        try self.commandsOf(r, form, null, accesses, &out);
        for (bundles) |b| {
            const bundle = self.formOf(b) orelse continue;
            try self.commandsOf(bundle.r, bundle.idx, b, accesses, &out);
        }
        return out.toOwnedSlice(self.arena);
    }

    /// One list of commands still being read, on the explicit stack.
    const CommandList = struct { nodes: []const NodeIndex, at: usize = 0 };

    fn commandsOf(self: *Builder, r: *const Reader, form: NodeIndex, bundle: ?[]const u8, accesses: *std.ArrayList(AccessRow), out: *std.ArrayList(Command)) error{OutOfMemory}!void {
        // An explicit stack: an `(occlusion-query …)` pushes its own children,
        // and how deep they nest is the author's to choose.
        var stack: std.ArrayList(CommandList) = .empty;
        defer stack.deinit(self.arena);
        try stack.append(self.arena, .{ .nodes = r.children(form) });
        for (0..max_walk_iterations) |_| {
            if (stack.items.len == 0) return;
            const top = &stack.items[stack.items.len - 1];
            if (top.at == top.nodes.len) {
                _ = stack.pop();
                continue;
            }
            const c = top.nodes[top.at];
            top.at += 1;
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "occlusion-query")) {
                try stack.append(self.arena, .{ .nodes = r.children(c) });
                continue;
            }
            const keys = commandCounts(head) orelse continue;
            var command: Command = .{ .kind = try self.dupe(head), .bundle = if (bundle) |b| try self.dupe(b) else null };
            for (keys, 0..) |key, i| {
                if (key.len == 0) continue;
                command.counts[i] = self.count(r, c, key);
            }
            if (std.mem.eql(u8, head, "dispatch")) {
                // A dimension the author left out is 1, as the schema states.
                command.counts = .{ 1, 1, 1 };
                const workgroups = r.vectorNodes(c, "workgroups") orelse &.{};
                for (workgroups, 0..) |w, i| {
                    if (i < 3) command.counts[i] = r.elemU32(self.em.gpa, self.em.schema, &self.em.env, w, 1) catch 1;
                }
            }
            if (isIndirect(head)) {
                if (r.symbol(c, "buffer")) |buffer| {
                    command.indirect = try self.dupe(buffer);
                    try self.addAccess(accesses, .{ .resource = buffer, .access = .read, .via = .indirect, .detail = head });
                }
            }
            try out.append(self.arena, command);
        }
        std.debug.assert(false); // post: a form the emitter walked to its end ends here too
    }

    /// The keys a direct command's first counts are read from; null for a
    /// head that is no command.
    fn commandCounts(head: []const u8) ?[3][]const u8 {
        if (std.mem.eql(u8, head, "draw")) return .{ "vertex-count", "instance-count", "first-instance" };
        if (std.mem.eql(u8, head, "draw-indexed")) return .{ "index-count", "instance-count", "first-instance" };
        if (isIndirect(head) or std.mem.eql(u8, head, "dispatch")) return .{ "", "", "" };
        return null;
    }

    fn isIndirect(head: []const u8) bool {
        return std.mem.endsWith(u8, head, "-indirect");
    }

    fn vertexAndIndexBuffers(self: *Builder, r: *const Reader, form: NodeIndex, step: *Step, accesses: *std.ArrayList(AccessRow)) error{OutOfMemory}!void {
        step.vertex_buffers = try self.symbolList(r, form, "vertex-buffers");
        for (step.vertex_buffers) |b| {
            try self.addAccess(accesses, .{ .resource = b, .access = .read, .via = .vertex_buffer, .detail = "vertex" });
        }
        if (r.symbol(form, "index-buffer")) |b| {
            step.index_buffer = try self.dupe(b);
            try self.addAccess(accesses, .{ .resource = b, .access = .read, .via = .index_buffer, .detail = "index" });
        }
    }

    /// The bind groups a pass sets, in slot order, each with the access its
    /// pipeline's entry points give every entry. The entries come from the
    /// emitter's record (see the module header); the access from reflection.
    fn bindings(self: *Builder, pass: []const u8, pipeline: ?[]const u8, bundles: []const []const u8, accesses: *std.ArrayList(AccessRow), unbound: *std.ArrayList(Unbound), uncertain: *std.ArrayList([]const u8)) error{OutOfMemory}![]const Binding {
        var out: std.ArrayList(Binding) = .empty;
        try self.bindingsOf(pass, pipeline, &out, accesses, unbound, uncertain);
        for (bundles) |b| {
            const bundle = self.formOf(b) orelse continue;
            // A bundle's draws see the bundle's own groups, never the pass's.
            try self.bindingsOf(b, bundle.r.symbol(bundle.idx, "pipeline"), &out, accesses, unbound, uncertain);
        }
        return out.toOwnedSlice(self.arena);
    }

    fn bindingsOf(self: *Builder, owner: []const u8, pipeline: ?[]const u8, out: *std.ArrayList(Binding), accesses: *std.ArrayList(AccessRow), unbound: *std.ArrayList(Unbound), uncertain: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const pid: ?u16 = if (pipeline) |p| self.em.pipelineId(p) else null;
        const own = out.items.len;
        const own_unbound = unbound.items.len;
        for (self.em.work_log.pass_groups.items) |pg| {
            if (!std.mem.eql(u8, pg.owner, owner)) continue;
            const entries = self.entriesOf(pg.base) orelse continue;
            var bound: std.ArrayList(Bound) = .empty;
            for (entries.entries) |e| {
                const reached: Reached = if (e.kind == .texture_view) self.textureOf(e.resource) else .{ .texture = e.resource };
                const known = try self.accessOf(pid, entries.group_index, e, uncertain);
                try bound.append(self.arena, .{ .binding = e.binding, .resource = try self.dupe(reached.texture), .access = known.access, .detail = known.detail, .view = try self.dupe(reached.view) });
                // A sampler is state, not content: it is listed where it is bound and nowhere else.
                if (e.kind != .sampler and known.access != .unused) {
                    try self.addAccess(accesses, .{ .resource = reached.texture, .access = known.access, .via = .binding, .detail = known.detail, .view = reached.view });
                }
            }
            try out.append(self.arena, .{ .group = try self.dupe(pg.group), .index = entries.group_index, .members = pg.members, .entries = try bound.toOwnedSlice(self.arena) });
        }
        try self.unboundOf(pid, out.items[own..], unbound, own_unbound, uncertain);
    }

    /// Every binding an entry point of `pid` reaches that no group in `groups`
    /// sets. A stage whose entry the compiler could not name, or whose module has
    /// no reflection, states nothing here and says so in `uncertain` instead.
    fn unboundOf(self: *Builder, pid: ?u16, groups: []const Binding, unbound: *std.ArrayList(Unbound), base: usize, uncertain: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const pipeline = pid orelse return;
        for (self.em.binds.module_pipelines.items) |mp| {
            if (mp.pipeline != pipeline) continue;
            const rd = self.em.reflectionOf(mp.module) orelse {
                try uncertain.append(self.arena, try std.fmt.allocPrint(self.arena, "module '{s}' has no reflection, so which slots its entry points reach is not stated", .{mp.module}));
                continue;
            };
            if (mp.entry.len == 0) {
                try uncertain.append(self.arena, try std.fmt.allocPrint(self.arena, "the entry point pipeline '{d}' takes from module '{s}' is not named, so which slots it reaches is not stated", .{ pipeline, mp.module }));
                continue;
            }
            for (rd.entry_points) |*ep| {
                if (!std.mem.eql(u8, ep.name, mp.entry)) continue;
                for (ep.resources) |variable| {
                    const slot = declaredSlot(rd, variable) orelse continue;
                    if (boundSlot(groups, slot.group, slot.binding)) continue;
                    // Read at each step: the list may have moved since `base` was taken.
                    if (hasUnbound(unbound.items[base..], slot.group, slot.binding)) continue;
                    try unbound.append(self.arena, .{
                        .group = slot.group,
                        .binding = slot.binding,
                        .variable = try self.dupe(variable),
                        .module = try self.dupe(mp.module),
                        .stage = @tagName(ep.stage),
                    });
                }
            }
        }
        std.debug.assert(unbound.items.len <= max_unbound); // post: one row per reached slot
    }

    fn declaredSlot(rd: *const reflect.ReflectionData, variable: []const u8) ?struct { group: u8, binding: u8 } {
        for (rd.bindings) |*b| {
            if (b.group > std.math.maxInt(u8) or b.binding > std.math.maxInt(u8)) return null;
            if (std.mem.eql(u8, b.name, variable)) return .{ .group = @intCast(b.group), .binding = @intCast(b.binding) };
        }
        return null;
    }

    /// Whether one of the groups sets `@group(g) @binding(b)`.
    fn boundSlot(groups: []const Binding, group: u8, binding: u8) bool {
        for (groups) |*g| {
            if (g.index != group) continue;
            for (g.entries) |entry| {
                if (entry.binding == binding) return true;
            }
        }
        return false;
    }

    fn hasUnbound(rows: []const Unbound, group: u8, binding: u8) bool {
        for (rows) |row| {
            if (row.group == group and row.binding == binding) return true;
        }
        return false;
    }

    /// The entry list of the bind-group instance whose first id is `base`.
    fn entriesOf(self: *const Builder, base: u16) ?*const GroupEntries {
        for (self.em.work_log.groups.items) |*g| {
            if (g.base == base) return g;
        }
        return null;
    }

    const Classified = struct { access: Access, detail: []const u8 };

    /// What the pipeline's stages do to one bound entry: the strongest access
    /// among the entry points that reach its `@group/@binding` slot. An entry
    /// no entry point reaches is `unused` — set, and never touched. A stage
    /// whose module has no reflection leaves the access `unknown` and says so.
    fn accessOf(self: *Builder, pid: ?u16, group_index: u8, entry: BoundEntry, uncertain: *std.ArrayList([]const u8)) error{OutOfMemory}!Classified {
        if (entry.kind == .sampler) return .{ .access = .read, .detail = "sampler" };
        var access: Access = .unused;
        var detail: []const u8 = "unused";
        const pipeline = pid orelse return .{ .access = .unknown, .detail = "no-pipeline" };
        for (self.em.binds.module_pipelines.items) |mp| {
            if (mp.pipeline != pipeline) continue;
            const rd = self.em.reflectionOf(mp.module) orelse {
                try uncertain.append(self.arena, try std.fmt.allocPrint(self.arena, "module '{s}' has no reflection, so what it does to '{s}' is not stated", .{ mp.module, entry.resource }));
                access = .unknown;
                detail = "unreflected";
                continue;
            };
            for (rd.entry_points) |ep| {
                if (mp.entry.len != 0 and !std.mem.eql(u8, ep.name, mp.entry)) continue;
                for (rd.bindings) |*b| {
                    if (b.group != group_index or b.binding != entry.binding) continue;
                    if (!reaches(&ep, b.name)) continue;
                    const c = classify(b);
                    access = access.stronger(c.access);
                    detail = c.detail;
                }
            }
        }
        return .{ .access = access, .detail = detail };
    }

    /// Whether an entry point's call graph reaches a binding variable.
    fn reaches(ep: *const reflect.EntryPoint, variable: []const u8) bool {
        for (ep.resources) |name| {
            if (std.mem.eql(u8, name, variable)) return true;
        }
        return false;
    }

    /// What one reflected binding declaration lets its stages do to the
    /// resource bound at its slot.
    fn classify(b: *const reflect.Binding) Classified {
        return switch (b.resource) {
            .buffer => switch (b.address_space) {
                .uniform => .{ .access = .read, .detail = "uniform" },
                .storage => if (std.mem.eql(u8, b.access_mode, "read"))
                    .{ .access = .read, .detail = "storage-read" }
                else if (std.mem.eql(u8, b.access_mode, "read_write") or std.mem.eql(u8, b.access_mode, "write"))
                    .{ .access = .write, .detail = "storage-read-write" }
                else
                    .{ .access = .unknown, .detail = "storage" },
                else => .{ .access = .unknown, .detail = "buffer" },
            },
            .texture => |info| if (std.mem.eql(u8, info.kind, "storage"))
                (if (std.mem.eql(u8, info.access, "read"))
                    .{ .access = .read, .detail = "storage-texture-read" }
                else
                    .{ .access = .write, .detail = "storage-texture-write" })
            else if (std.mem.startsWith(u8, info.kind, "depth"))
                .{ .access = .read, .detail = "depth-texture" }
            else
                .{ .access = .read, .detail = "texture" },
            .sampler => .{ .access = .read, .detail = "sampler" },
        };
    }

    /// The actions of a queue, in document order, with what each does to its
    /// endpoints. A host write covers a whole buffer or texture only when the
    /// author sized it that way; anything else may leave part of the old content.
    fn queueActions(self: *Builder, r: *const Reader, form: NodeIndex, accesses: *std.ArrayList(AccessRow)) error{OutOfMemory}![]const Command {
        var out: std.ArrayList(Command) = .empty;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            var command: Command = .{ .kind = try self.dupe(head) };
            if (r.symbol(c, "buffer")) |b| command.destination = try self.dupe(b);
            if (r.symbol(c, "destination")) |d| command.destination = try self.dupe(d);
            if (r.symbol(c, "data")) |d| command.data = try self.dupe(d);
            try self.queueAccess(r, c, head, &command, accesses);
            try out.append(self.arena, command);
        }
        return out.toOwnedSlice(self.arena);
    }

    /// The `(source …)` / `(destination …)` endpoint of a copy, by the
    /// resource key it carries.
    fn copyEndpoint(self: *Builder, r: *const Reader, node: NodeIndex, endpoint: []const u8, key: []const u8) error{OutOfMemory}!?[]const u8 {
        const child = r.child(node, endpoint) orelse return null;
        return try self.dupe(r.symbol(child, key) orelse return null);
    }

    /// Whether a copy covers the whole destination: no `:origin`, no `:size`,
    /// and — for a buffer — no offset and the destination's full length.
    fn coversWhole(self: *const Builder, r: *const Reader, node: NodeIndex, destination: ?[]const u8) bool {
        if (r.authorNode(node, "size") != null) return false;
        for ([_][]const u8{ "source", "destination" }) |endpoint| {
            if (r.child(node, endpoint)) |child| {
                if (r.authorNode(child, "origin") != null) return false;
                if (r.authorNode(child, "mip-level") != null) return false;
            }
        }
        const name = destination orelse return false;
        if (self.em.bufferId(name) == null) return true; // a texture with no origin and no size is written whole
        const size = self.count(r, node, "size");
        return self.count(r, node, "destination-offset") == 0 and self.count(r, node, "offset") == 0 and
            size != 0 and size == (self.em.bufferSize(name) orelse 0);
    }

    /// The bytes a `write-buffer` source carries, when the compiler knows them:
    /// a `(data …)`'s length, or a runtime builtin's fixed window. Null for a
    /// `(wasm-call …)` whose result is written each frame.
    fn dataBytes(self: *const Builder, data: ?[]const u8) ?u32 {
        const source = data orelse return null;
        if (self.em.declaredDataBytes(source)) |n| return n;
        const windows = [_]struct { name: []const u8, bytes: u32 }{
            .{ .name = "pngine-inputs", .bytes = 16 },
            .{ .name = "scene-time-inputs", .bytes = 12 },
            .{ .name = "pngine-frame-inputs", .bytes = 20 },
            .{ .name = "pointer-inputs", .bytes = 48 },
        };
        for (windows) |w| {
            if (std.mem.eql(u8, w.name, source)) return w.bytes;
        }
        if (std.mem.eql(u8, source, "control-inputs")) return @intCast(4 * self.program.controls.len);
        return null;
    }

    fn queueAccess(self: *Builder, r: *const Reader, node: NodeIndex, head: []const u8, command: *Command, accesses: *std.ArrayList(AccessRow)) error{OutOfMemory}!void {
        if (std.mem.eql(u8, head, "copy-buffer-to-texture")) {
            command.source = try self.copyEndpoint(r, node, "source", "buffer");
            command.destination = try self.copyEndpoint(r, node, "destination", "texture");
        } else if (std.mem.eql(u8, head, "copy-texture-to-buffer")) {
            command.source = try self.copyEndpoint(r, node, "source", "texture");
            command.destination = try self.copyEndpoint(r, node, "destination", "buffer");
        } else if (std.mem.eql(u8, head, "copy-texture-to-texture")) {
            command.source = try self.copyEndpoint(r, node, "source", "texture");
            command.destination = try self.copyEndpoint(r, node, "destination", "texture");
        } else if (std.mem.eql(u8, head, "copy-external-image-to-texture")) {
            command.destination = try self.copyEndpoint(r, node, "destination", "texture");
        }
        const whole = if (std.mem.eql(u8, head, "write-buffer"))
            self.count(r, node, "offset") == 0 and self.dataBytes(command.data) != null and
                self.dataBytes(command.data).? == (self.em.bufferSize(command.destination orelse "") orelse 0)
        else
            self.coversWhole(r, node, command.destination);
        if (command.destination) |d| {
            const reached = self.textureOf(d);
            try self.addAccess(accesses, .{ .resource = reached.texture, .access = if (whole) .define else .write, .via = .queue, .detail = head, .view = reached.view });
        }
        if (command.source) |s| {
            const reached = self.textureOf(s);
            try self.addAccess(accesses, .{ .resource = reached.texture, .access = .read, .via = .queue, .detail = head, .view = reached.view });
        }
    }

    // ---- occurrences ------------------------------------------------------

    /// Every reference site of every step, per frame, in the order a submission
    /// runs them: `init`, then `before`, then `perform`, groups inlined where
    /// they are named — the same walk the emitter's frame walk makes.
    fn collectOccurrences(self: *Builder) error{OutOfMemory}!void {
        for (self.program.frames) |frame| {
            const form = self.formOf(frame.name) orelse continue;
            self.order_base = self.authored.items.len;
            try self.walkList(form, frame.name, .init);
            try self.walkList(form, frame.name, .before);
            try self.walkList(form, frame.name, .perform);
        }
        std.debug.assert(self.path.items.len == 0 and self.arms.items.len == 0); // post: every group closed
    }

    fn isStep(self: *const Builder, name: []const u8) ?frame_program.StepKind {
        for (self.steps.items) |*s| {
            if (std.mem.eql(u8, s.id, name)) return s.kind;
        }
        return null;
    }

    /// The guard an inlined group name belongs to as the author wrote it: a
    /// select's first group IS the select, and `x__caseN` is its case N+1.
    fn authorOf(self: *const Builder, name: []const u8) Author {
        if (self.caseCount(name) > 0) return .{ .guard = name, .case = 1 };
        const marker = std.mem.lastIndexOf(u8, name, "__case") orelse return .{ .guard = name, .case = 0 };
        const select = name[0..marker];
        if (self.caseCount(select) == 0) return .{ .guard = name, .case = 0 };
        const k = std.fmt.parseInt(u32, name[marker + "__case".len ..], 10) catch return .{ .guard = name, .case = 0 };
        return .{ .guard = select, .case = k + 1 };
    }

    /// The cases of the `(select …)` named `name`; 0 when it is no select.
    fn caseCount(self: *const Builder, name: []const u8) usize {
        for (self.program.guards) |guard| {
            if (guard.kind == .select and std.mem.eql(u8, guard.name, name)) return guard.cases.len;
        }
        return 0;
    }

    fn copyPath(self: *Builder) error{OutOfMemory}![]const []const u8 {
        return self.dupeAll(self.path.items);
    }

    fn copyArms(self: *Builder) error{OutOfMemory}![]const Arm {
        const out = try self.arena.alloc(Arm, self.arms.items.len);
        for (self.arms.items, out) |arm, *o| o.* = .{ .guard = try self.dupe(arm.guard), .arm = arm.arm, .case = arm.case };
        return out;
    }

    /// Walk one list of a frame on an explicit stack: a step is recorded where
    /// it stands, a group pushes its `:perform`, and a guarded group's `:else`
    /// follows as its own arm. A select's chain hops from case to case in
    /// place, so a case's steps sit under their own arm and no `else`.
    fn walkList(self: *Builder, frame: FormRef, frame_name: []const u8, list: List) error{OutOfMemory}!void {
        const steps = frame.r.vectorNodes(frame.idx, @tagName(list)) orelse return;
        const path_base = self.path.items.len;
        const arms_base = self.arms.items.len;
        var stack: std.ArrayList(Walk) = .empty;
        try stack.append(self.arena, .{ .r = frame.r, .steps = steps });
        defer {
            self.path.shrinkRetainingCapacity(path_base);
            self.arms.shrinkRetainingCapacity(arms_base);
        }
        for (0..max_walk_iterations) |_| {
            const top = &stack.items[stack.items.len - 1];
            if (top.at == top.steps.len) {
                if (try self.closeGroup(&stack, top)) continue;
                if (stack.items.len == 0) return;
                continue;
            }
            const node = top.steps[top.at];
            top.at += 1;
            const name = top.r.elemSymbol(node) orelse continue;
            if (self.isStep(name)) |kind| {
                try self.authored.append(self.arena, .{
                    .id = try self.dupe(name),
                    .kind = kind,
                    .frame = try self.dupe(frame_name),
                    .list = list,
                    .path = try self.copyPath(),
                    .under = try self.copyArms(),
                    .order = @intCast(self.authored.items.len - self.order_base),
                });
                continue;
            }
            const group = self.em.tables.step_groups.get(name) orelse continue;
            try self.path.append(self.arena, name);
            const inner: Walk = .{
                .r = group.ref.reader,
                .steps = group.ref.reader.vectorNodes(group.ref.idx, "perform") orelse &.{},
                .group = .{ .r = group.ref.reader, .idx = group.ref.idx },
                .name = name,
            };
            if (group.ref.reader.symbol(group.ref.idx, "when") != null) {
                const author = self.authorOf(name);
                try self.arms.append(self.arena, .{ .guard = author.guard, .arm = .perform, .case = author.case });
            }
            try stack.append(self.arena, inner);
        }
        std.debug.assert(false); // post: a list the emitter walked to its end ends here too
    }

    /// The frame as emitted: every reference site of `authored`, in order,
    /// except a pass an activation request makes conditional, which stands once
    /// per request that may select it — under the `:else` arms of the requests
    /// before it and its own request's `:perform` arm, the arms the emitter
    /// nests them in. Orders are renumbered per frame, so a row's `order` is
    /// the position of its `exec_pass` in the artifact's declaration.
    fn expandActivations(self: *Builder) error{OutOfMemory}!void {
        var frame: []const u8 = "";
        var next: u32 = 0;
        for (self.authored.items) |o| {
            if (!std.mem.eql(u8, o.frame, frame)) {
                frame = o.frame;
                next = 0;
            }
            const chain = if (o.list == .perform) self.em.tables.activation_chains.get(o.id) else null;
            if (chain == null) {
                try self.occurrences.append(self.arena, .{ .id = o.id, .kind = o.kind, .frame = o.frame, .list = o.list, .path = o.path, .under = o.under, .order = next });
                next += 1;
                continue;
            }
            for (chain.?.items, 0..) |index, j| {
                const under = try self.arena.alloc(Arm, o.under.len + j + 1);
                @memcpy(under[0..o.under.len], o.under);
                // Each earlier request failed, or this one would not be reached.
                for (chain.?.items[0..j], under[o.under.len .. o.under.len + j]) |earlier, *arm| {
                    arm.* = .{ .guard = try self.dupe(self.em.tables.activation_order.items[earlier].name), .arm = .else_ };
                }
                under[under.len - 1] = .{ .guard = try self.dupe(self.em.tables.activation_order.items[index].name), .arm = .perform };
                try self.occurrences.append(self.arena, .{ .id = o.id, .kind = o.kind, .frame = o.frame, .list = o.list, .path = o.path, .under = under, .order = next });
                next += 1;
            }
        }
    }

    /// Whether each pass may be skipped, as if a request named it alone. A
    /// queue has no verdict, and neither does a pass every occurrence of which
    /// is in `:init`: one-time work is not frame work, so no frame skips it.
    fn judgeSteps(self: *Builder, table: *const Table) error{OutOfMemory}![]const Skip {
        var out: std.ArrayList(Skip) = .empty;
        for (table.steps) |*step| {
            if (step.kind == .queue or !inFrame(table, step.id)) continue;
            const alone = [_][]const u8{step.id};
            const report = try skip.assess(self.arena, self.program, table, &alone, null, &.{});
            try out.append(self.arena, .{ .step = step.id, .verdict = report.verdict, .hazards = report.hazards, .readers = report.readers });
        }
        return out.toOwnedSlice(self.arena);
    }

    /// Whether an occurrence of `id` runs in a frame, outside its `:init`.
    fn inFrame(table: *const Table, id: []const u8) bool {
        for (table.occurrences) |o| {
            if (o.list != .init and std.mem.eql(u8, o.id, id)) return true;
        }
        return false;
    }

    /// Each `(activate …)` as the emitter judged it: applied, or kept
    /// unconditional with the hazards that kept it. `applied` is read off the
    /// chains the emitter emitted from, so the report cannot disagree with the
    /// artifact about which sites were wrapped.
    fn judgeRequests(self: *Builder, table: *const Table) error{OutOfMemory}![]const Request {
        var requests: std.ArrayList(skip.Request) = .empty;
        for (self.program.activations) |activation| {
            const steps = try self.arena.alloc([]const u8, activation.perform.len);
            for (activation.perform, steps) |step, *id| id.* = step.id;
            try requests.append(self.arena, .{ .name = activation.name, .steps = steps, .condition = .{ .control = activation.control, .when = activation.when } });
        }
        const judged = try skip.judge(self.arena, self.program, table, requests.items);
        var out: std.ArrayList(Request) = .empty;
        for (judged, 0..) |j, i| {
            const applied = inAChain(self.em, requests.items[i].name);
            try out.append(self.arena, .{
                .activation = i,
                .name = requests.items[i].name,
                .applied = applied,
                .verdict = j.verdict(),
                .hazards = j.report.hazards,
                // Judged applicable, and wrapping no site: an earlier request
                // with the same passes on the same condition took them.
                .folded_into = if (applied or !j.applied) null else try self.foldedInto(requests.items, i),
            });
        }
        return out.toOwnedSlice(self.arena);
    }

    /// The earlier requests that carry request `i`'s passes: for each of its
    /// steps, the request whose chain holds it on the same condition.
    fn foldedInto(self: *Builder, requests: []const skip.Request, i: usize) error{OutOfMemory}!?[]const u8 {
        const request = requests[i];
        var names: std.ArrayList([]const u8) = .empty;
        for (request.steps) |step| {
            // The first request, in document order, that names the step on the
            // same condition: the one the emitter's chain keeps.
            for (requests, 0..) |other, j| {
                if (j >= i or !other.condition.sameAs(request.condition)) continue;
                if (!among(other.steps, step)) continue;
                try appendOnce(self.arena, &names, other.name);
                break;
            }
        }
        return if (names.items.len == 0) null else try std.mem.join(self.arena, ", ", names.items);
    }

    /// The list on top of the stack is exhausted. A frame's own list pops; a
    /// group either hops to the next case of its select, swaps in place to its
    /// `:else`, or closes. Returns true when the top frame still has work.
    fn closeGroup(self: *Builder, stack: *std.ArrayList(Walk), top: *Walk) error{OutOfMemory}!bool {
        const group = top.group orelse {
            _ = stack.pop();
            return false;
        };
        if (top.phase == .perform) {
            const else_steps = group.r.vectorNodes(group.idx, "else") orelse &.{};
            const author = self.authorOf(top.name);
            if (author.case != 0 and author.case < self.caseCount(author.guard) and else_steps.len == 1) {
                if (top.r.elemSymbol(else_steps[0])) |next| {
                    if (try self.hopCase(top, next, author)) return true;
                }
            }
            if (else_steps.len > 0) {
                top.phase = .else_;
                top.steps = else_steps;
                top.at = 0;
                if (group.r.symbol(group.idx, "when") != null) {
                    _ = self.arms.pop();
                    try self.arms.append(self.arena, .{ .guard = author.guard, .arm = .else_, .case = author.case });
                }
                return true;
            }
        }
        _ = self.path.pop();
        if (group.r.symbol(group.idx, "when") != null) _ = self.arms.pop();
        _ = stack.pop();
        return false;
    }

    /// Continue a select's chain in place: the next case's group takes over
    /// the top frame, under its own arm. False when `next` is not the
    /// continuation the lowering names, and the `:else` is read as written.
    fn hopCase(self: *Builder, top: *Walk, next: []const u8, author: Author) error{OutOfMemory}!bool {
        const expected = try std.fmt.allocPrint(self.arena, "{s}__case{d}", .{ author.guard, author.case });
        if (!std.mem.eql(u8, next, expected)) return false;
        const continuation = self.em.tables.step_groups.get(next) orelse return false;
        _ = self.arms.pop();
        try self.arms.append(self.arena, .{ .guard = author.guard, .arm = .perform, .case = author.case + 1 });
        top.group = .{ .r = continuation.ref.reader, .idx = continuation.ref.idx };
        top.name = next;
        top.r = continuation.ref.reader;
        top.steps = continuation.ref.reader.vectorNodes(continuation.ref.idx, "perform") orelse &.{};
        top.at = 0;
        std.debug.assert(top.phase == .perform); // post: a hop is always a perform arm
        return true;
    }

    // ---- resources --------------------------------------------------------

    /// Every declared buffer and texture, in document order, and the canvas
    /// when a step attaches it.
    fn collectResources(self: *Builder) error{OutOfMemory}!void {
        try self.resourcesTree(&self.em.src, self.em.result.data_forest);
        if (self.em.has_low) try self.resourcesTree(&self.em.low, self.em.result.lowered_tree.?.root);
        for (self.steps.items) |step| {
            for (step.attachments) |att| {
                if (!std.mem.eql(u8, att.texture, canvas)) continue;
                if (!self.hasResource(canvas)) {
                    try self.resources.append(self.arena, .{ .name = try self.dupe(canvas), .kind = .canvas });
                }
            }
        }
    }

    fn hasResource(self: *const Builder, name: []const u8) bool {
        for (self.resources.items) |res| {
            if (std.mem.eql(u8, res.name, name)) return true;
        }
        return false;
    }

    fn resourcesTree(self: *Builder, r: *const Reader, nodes: []const NodeIndex) error{OutOfMemory}!void {
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form or !std.mem.eql(u8, r.head(idx), "texture-view")) continue;
            const view = r.symbol(idx, "name") orelse continue;
            const texture = r.symbol(idx, "texture") orelse continue;
            if (!self.isKept(r, idx, view)) continue;
            try self.views.append(self.arena, .{ .texture = texture, .view = view });
        }
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const head = r.head(idx);
            const is_buffer = std.mem.eql(u8, head, "buffer");
            if (!is_buffer and !std.mem.eql(u8, head, "texture")) continue;
            const name = r.symbol(idx, "name") orelse continue;
            if (!self.isKept(r, idx, name)) continue;
            try self.resources.append(self.arena, try self.buildResource(r, idx, name, if (is_buffer) .buffer else .texture));
        }
    }

    fn buildResource(self: *Builder, r: *const Reader, form: NodeIndex, name: []const u8, kind: ResourceKind) error{OutOfMemory}!Resource {
        var resource: Resource = .{ .name = try self.dupe(name), .kind = kind, .origin = try self.spanOf(r, form) };
        resource.pool = @intCast(@max(1, self.count(r, form, "pool")));
        if (kind == .buffer) {
            resource.size = self.em.bufferSize(name);
            resource.usage = try self.symbolList(r, form, "usage");
        } else if (self.em.textureId(name)) |id| {
            if (self.em.textureMeta(id)) |meta| {
                resource.format = try self.dupe(meta.format_str);
                resource.sample_count = if (meta.descriptor) |d| d.sample_count else meta.dynamic.?.sample_count;
                resource.extent = if (meta.dynamic) |dynamic| switch (dynamic.extent_source) {
                    .explicit => .explicit,
                    .canvas => .canvas,
                    .image_bitmap => .image_bitmap,
                } else .explicit;
            }
            resource.scale = if (r.evalF64(self.em.gpa, self.em.schema, &self.em.env, form, "scale") catch null) |scale| @floatCast(scale) else null;
            var views: std.ArrayList([]const u8) = .empty;
            for (self.views.items) |v| {
                if (std.mem.eql(u8, v.texture, name)) try views.append(self.arena, try self.dupe(v.view));
            }
            resource.views = try views.toOwnedSlice(self.arena);
        }
        std.debug.assert(resource.name.len > 0); // post: named
        return resource;
    }

    // ---- modules ----------------------------------------------------------

    /// Every shader module a pipeline names, in emit order, then every
    /// `(wgsl …)` fragment. A module's facts are wgslender's reflection of the
    /// text that ships; a fragment's are its form.
    fn collectModules(self: *Builder) error{OutOfMemory}!void {
        for (self.em.tables.shader_order.items) |ref| {
            var module: Module = .{ .name = try self.dupe(ref.name), .kind = .module };
            if (self.formOf(ref.name)) |form| {
                module.origin = try self.spanOf(form.r, form.idx);
                if (form.r.string(form.idx, "file")) |file| module.file = try self.dupe(file);
                module.imports = try self.symbolList(form.r, form.idx, "imports");
            }
            try self.reflectModule(&module);
            try self.modules.append(self.arena, module);
        }
        for (self.em.frags.items.items) |*fragment| {
            var module: Module = .{ .name = try self.dupe(fragment.name), .kind = .fragment };
            if (self.formOf(fragment.name)) |form| module.origin = try self.spanOf(form.r, form.idx);
            if (fragment.origin.isFile()) module.file = try self.dupe(fragment.origin.name());
            module.imports = try self.dupeAll(fragment.imports);
            module.requires = try self.dupeAll(fragment.requires);
            try self.modules.append(self.arena, module);
        }
    }

    fn reflectModule(self: *Builder, module: *Module) error{OutOfMemory}!void {
        const rd = self.em.reflectionOf(module.name) orelse {
            module.unreflected = true;
            return;
        };
        var entry_points: std.ArrayList(EntryPoint) = .empty;
        for (rd.entry_points) |ep| {
            try entry_points.append(self.arena, .{
                .name = try self.dupe(ep.name),
                .stage = @tagName(ep.stage),
                .workgroup_size = ep.workgroup_size,
                .resources = try self.dupeAll(ep.resources),
                .inputs = try self.copyIo(ep.inputs),
                .outputs = try self.copyIo(ep.outputs),
            });
        }
        var rows: std.ArrayList(ModuleBinding) = .empty;
        for (rd.bindings) |b| {
            try rows.append(self.arena, .{
                .group = b.group,
                .binding = b.binding,
                .variable = try self.dupe(b.name),
                .address_space = @tagName(b.address_space),
                .access = try self.dupe(switch (b.resource) {
                    .texture => |info| info.access,
                    else => b.access_mode,
                }),
                .typ = try self.dupe(b.type),
            });
        }
        module.entry_points = try entry_points.toOwnedSlice(self.arena);
        module.bindings = try rows.toOwnedSlice(self.arena);
        module.structs = try self.copyStructs(rd);
    }

    fn copyIo(self: *Builder, list: []const reflect.wgslender.IoVar) error{OutOfMemory}![]const Io {
        const out = try self.arena.alloc(Io, list.len);
        for (list, out) |io, *o| o.* = .{ .name = try self.dupe(io.name), .location = io.location, .builtin = try self.dupe(io.builtin), .typ = try self.dupe(io.typ) };
        return out;
    }

    // ---- origins ----------------------------------------------------------

    /// Where every control, guard, case, group and frame was written, in the
    /// order the rows beside them list them.
    fn collectOrigins(self: *Builder) error{OutOfMemory}!void {
        for (self.em.controls.items) |control| {
            try self.origins.append(self.arena, .{ .kind = "control", .name = try self.dupe(control.name), .origin = try self.spanOf(control.ref.reader, control.ref.idx) });
        }
        for (self.program.guards) |guard| {
            const form = self.declOf(guard.name) orelse continue;
            try self.origins.append(self.arena, .{ .kind = "guard", .name = try self.dupe(guard.name), .origin = try self.spanOf(form.r, form.idx) });
            if (guard.kind != .select) continue;
            var it = form.r.childrenWithHead(form.idx, "case");
            var case: u32 = 1;
            while (it.next()) |c| : (case += 1) {
                try self.origins.append(self.arena, .{ .kind = "case", .name = try self.dupe(guard.name), .case = case, .origin = try self.spanOf(form.r, c) });
            }
            std.debug.assert(case - 1 == guard.cases.len); // post: one row per case the table reports
        }
        for (self.program.groups) |group| {
            const form = self.declOf(group.name) orelse continue;
            try self.origins.append(self.arena, .{ .kind = "group", .name = try self.dupe(group.name), .origin = try self.spanOf(form.r, form.idx) });
        }
        for (self.program.frames) |frame| {
            const form = self.formOf(frame.name) orelse continue;
            try self.origins.append(self.arena, .{ .kind = "frame", .name = try self.dupe(frame.name), .origin = try self.spanOf(form.r, form.idx) });
        }
    }

    /// The form a guard or group was declared by: the author's `(select …)` or
    /// named graph container when there is one, else the `(step-group …)` the
    /// table expanded — a hand-written group, or one a hook emitted for a
    /// container whose own form carries no `:name`.
    fn declOf(self: *const Builder, name: []const u8) ?FormRef {
        if (self.formOf(name)) |form| {
            const head = form.r.head(form.idx);
            const containers = [_][]const u8{ "select", "pass-graph", "draw-graph", "mip-chain" };
            for (containers) |c| {
                if (std.mem.eql(u8, head, c)) return form;
            }
        }
        const group = self.em.tables.step_groups.get(name) orelse return null;
        return .{ .r = group.ref.reader, .idx = group.ref.idx };
    }

    /// A module's structs by name, in name order: a hash map's order would
    /// move from run to run, and a host compares descriptions.
    fn copyStructs(self: *Builder, rd: *const reflect.ReflectionData) error{OutOfMemory}![]const StructLayout {
        var named: std.ArrayList(StructLayout) = .empty;
        var it = rd.structs.iterator();
        while (it.next()) |entry| {
            const fields = try self.arena.alloc(reflect.Field, entry.value_ptr.fields.len);
            for (entry.value_ptr.fields, fields) |f, *copy| {
                copy.* = .{ .name = try self.dupe(f.name), .type = try self.dupe(f.type), .offset = f.offset, .size = f.size, .alignment = f.alignment, .elem_type = try self.dupe(f.elem_type), .elem_count = f.elem_count };
            }
            try named.append(self.arena, .{ .name = try self.dupe(entry.key_ptr.*), .size = entry.value_ptr.size, .alignment = entry.value_ptr.alignment, .fields = fields });
        }
        const out = try named.toOwnedSlice(self.arena);
        std.mem.sort(StructLayout, out, {}, struct {
            fn lessThan(_: void, a: StructLayout, b: StructLayout) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        return out;
    }
};
