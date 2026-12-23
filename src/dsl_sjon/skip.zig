//! Whether a frame may skip a step — the verdict behind an activation request.
//!
//! The Tide plan's step 3: a host asks that a pass run only under a condition,
//! and the compiler must prove the request safe or refuse it with the reason.
//! The proof is read off the work description (`work.zig`): what every step of
//! a frame reads, writes or defines, in the order a submission runs them, and
//! the guard arms each sits under. Nothing else is consulted — not a draw's
//! count, not a shader's body.
//!
//! ## The rule
//!
//! A skipped step stops producing what it writes. Every other step that
//! depends on that content must have ANOTHER producer that still runs before
//! it: a step that defines the resource (clears it, resolves into it, writes
//! it whole), earlier in the frame, and guaranteed to run whenever the reader
//! does — its guard arms are the reader's own, or a prefix of them.
//!
//! What a reader is left with decides the kind of hazard:
//!
//! - `undefined`, `resolve`: content nothing initialised, on the first frame
//!   and again whenever a texture is re-created;
//! - `stale`, `indirect`: content an earlier frame left;
//! - `feedback`: a reader BEFORE the skipped step, reading what the step
//!   updates later in each frame — a loop across frames;
//! - `cycle`: the reader also produces what the skipped step consumes;
//! - `present`: the step writes the canvas, and the browser is its reader.
//!
//! What the description does not state is never decided either way. A step
//! with a binding no group sets, a module without reflection, a pooled
//! resource: each makes the verdict `unknown`, and the caller keeps the pass
//! unconditional. So does a storage binding declared `read_write`: the
//! declaration lets the shader read what was there, and says no more — a pass
//! that only writes such a buffer is a certain producer and an uncertain
//! reader, and a reader of it with no other producer is a question, not a
//! refusal. (An attachment is exact: `load` reads, `clear` does not.)
//!
//! Requests are judged alone first — every other step runs as written, which
//! is what makes an `unsafe` verdict a refusal — and then together: a producer
//! that another request makes conditional is no producer, so among requests
//! that are safe alone, each is kept while that holds (`conflict`).
//!
//! ## Invariants
//!
//! - `assess` reads only; its result lives in the caller's allocator.
//! - A verdict is `unsafe` if any hazard is one, `unknown` if any is, else
//!   `safe` — the strongest wins, so nothing is called safe over a doubt.

const std = @import("std");
const Allocator = std.mem.Allocator;

const frame_program = @import("frame_program.zig");
const work = @import("work.zig");

pub const Verdict = enum {
    safe,
    /// A frame that skips the step leaves a reader without a producer: refused.
    unsafe,
    /// The description does not state enough to decide: kept unconditional.
    unknown,
    /// Safe alone, and not beside the other requests — one of them makes a
    /// producer conditional that this request's readers need. Kept.
    conflict,
};

/// What a skipped step leaves behind.
pub const Kind = enum {
    /// A reader loads or reads content nothing initialised: an attachment no
    /// pass cleared, a storage texture no pass wrote whole.
    undefined,
    /// A reader reads content an earlier frame left.
    stale,
    /// A reader reads the resolve target of a pass that did not run.
    resolve,
    /// A reader takes its draw or dispatch arguments from what the step writes.
    indirect,
    /// A reader before the skipped step reads content from an earlier frame.
    feedback,
    /// The reader also produces what the skipped step consumes.
    cycle,
    /// The step writes the canvas, which the browser presents.
    present,
    /// The description does not state enough to decide.
    unknown,

    /// The JSON spelling.
    pub fn json(self: Kind) []const u8 {
        return @tagName(self);
    }

    /// Whether the hazard is a refusal rather than an open question.
    pub fn isUnsafe(self: Kind) bool {
        return self != .unknown;
    }
};

/// One reference site of a step, as a diagnostic names it.
pub const Site = struct {
    step: []const u8,
    frame: []const u8,
    list: work.List,
    /// The groups expanded to reach it, outermost first.
    path: []const []const u8 = &.{},
    /// The guard arms over it, outermost first.
    under: []const work.Arm = &.{},
    /// The step's position in the frame's expanded order.
    order: u32,
    /// Where the step was declared.
    origin: work.Span = .{},
};

/// One reader the verdict accounts for, and the producers that still define
/// what it reads when the step is skipped.
pub const Reader = struct {
    resource: []const u8,
    consumer: Site,
    producers: []const []const u8,
};

/// A producer that would cover a reader, made conditional by another request.
pub const Withheld = struct { producer: []const u8, request: []const u8 };

pub const Hazard = struct {
    kind: Kind,
    /// The skipped step that produces what the reader would miss.
    producer: Site,
    /// The step left without a producer; null for `present` (the browser is
    /// the reader) and for an `unknown` producer.
    consumer: ?Site,
    /// Empty when it is not stated.
    resource: []const u8 = "",
    withheld: []const Withheld = &.{},
    /// What was not stated, for `unknown`.
    notes: []const []const u8 = &.{},
};

pub const Report = struct {
    verdict: Verdict = .safe,
    hazards: []const Hazard = &.{},
    readers: []const Reader = &.{},
};

/// The condition a request selects on: a control and the comparisons every
/// one of which must hold, as the frame program spells them.
pub const Condition = struct {
    control: []const u8,
    when: []const frame_program.Comparison,

    /// Whether `guard` selects the same frames: the same control and the same
    /// comparisons, whatever order they were written in. A reader under that
    /// guard's `:perform` arm never runs on a frame the request skips, and its
    /// `:else` arm always does.
    pub fn selectsSameFrames(self: Condition, guard: *const frame_program.Guard) bool {
        if (!std.mem.eql(u8, self.control, guard.control)) return false;
        return sameComparisons(self.when, guard.when);
    }

    /// Whether one case of a `(select …)` selects the same frames.
    pub fn selectsCase(self: Condition, case: *const frame_program.Case) bool {
        return sameComparisons(self.when, case.when);
    }

    /// Whether another request's condition selects the same frames.
    pub fn sameAs(self: Condition, other: Condition) bool {
        return std.mem.eql(u8, self.control, other.control) and sameComparisons(self.when, other.when);
    }
};

/// The schema's six comparison keys, which bound every comparison list.
const comparison_max: usize = 6;

fn sameComparisons(a: []const frame_program.Comparison, b: []const frame_program.Comparison) bool {
    if (a.len != b.len or a.len > comparison_max) return false;
    // Each comparison matches one in the other list, each used once.
    var used: [comparison_max]bool = @splat(false);
    for (a) |ca| {
        var found = false;
        for (b, 0..) |cb, i| {
            if (used[i] or !std.mem.eql(u8, ca.op, cb.op)) continue;
            // A comparand that did not evaluate is never claimed to match.
            const va = ca.value orelse return false;
            const vb = cb.value orelse return false;
            if (va != vb) continue;
            used[i] = true;
            found = true;
            break;
        }
        if (!found) return false;
    }
    return true;
}

/// A step another request makes conditional. It is never a covering producer:
/// that request may skip it on the same frame.
pub const Skippable = struct { step: []const u8, request: []const u8 };

/// Judge one request, or the hypothetical skip of one step: what happens to
/// every frame if each step in `skip` does not run. `condition` is the
/// request's own, null for a hypothetical skip; `skippable` is what OTHER
/// requests make conditional.
pub fn assess(
    arena: Allocator,
    program: *const frame_program.Table,
    table: *const work.Table,
    skip: []const []const u8,
    condition: ?Condition,
    skippable: []const Skippable,
) error{OutOfMemory}!Report {
    var hazards: std.ArrayList(Hazard) = .empty;
    var readers: std.ArrayList(Reader) = .empty;
    var ctx: Context = .{
        .arena = arena,
        .program = program,
        .table = table,
        .skip = skip,
        .condition = condition,
        .skippable = skippable,
        .hazards = &hazards,
        .readers = &readers,
    };
    // The occurrences are laid out frame by frame, in the frames' own order.
    var at: usize = 0;
    for (program.frames) |frame| {
        var end = at;
        while (end < table.authored.len and std.mem.eql(u8, table.authored[end].frame, frame.name)) end += 1;
        if (end == at) continue;
        ctx.frame = table.authored[at..end];
        ctx.definers.clearRetainingCapacity();
        at = end;
        for (ctx.frame) |p| try ctx.producer(p);
    }
    var verdict: Verdict = .safe;
    for (hazards.items) |h| {
        if (h.kind.isUnsafe()) {
            verdict = .unsafe;
            break;
        }
        verdict = .unknown;
    }
    // A reader left without a producer is stated before an open question, each
    // in the order it was found: what refuses a request leads.
    var ordered: std.ArrayList(Hazard) = .empty;
    for (hazards.items) |h| {
        if (h.kind.isUnsafe()) try ordered.append(arena, h);
    }
    for (hazards.items) |h| {
        if (!h.kind.isUnsafe()) try ordered.append(arena, h);
    }
    return .{ .verdict = verdict, .hazards = try ordered.toOwnedSlice(arena), .readers = try readers.toOwnedSlice(arena) };
}

const Context = struct {
    arena: Allocator,
    program: *const frame_program.Table,
    table: *const work.Table,
    skip: []const []const u8,
    condition: ?Condition,
    skippable: []const Skippable,
    hazards: *std.ArrayList(Hazard),
    readers: *std.ArrayList(Reader),
    /// The occurrences of the frame being judged, in expanded order.
    frame: []const work.Occurrence = &.{},
    /// Per resource, the occurrences of `frame` that define it: found once a
    /// frame, asked for every reader of a skipped step.
    definers: std.ArrayList(Definers) = .empty,

    fn among(list: []const []const u8, id: []const u8) bool {
        for (list) |name| {
            if (std.mem.eql(u8, name, id)) return true;
        }
        return false;
    }

    /// The request that makes `id` conditional, when another one does.
    fn requestFor(self: *const Context, id: []const u8) ?[]const u8 {
        for (self.skippable) |s| {
            if (std.mem.eql(u8, s.step, id)) return s.request;
        }
        return null;
    }

    fn site(self: *const Context, o: work.Occurrence) Site {
        const step = self.table.step(o.id);
        return .{
            .step = o.id,
            .frame = o.frame,
            .list = o.list,
            .path = o.path,
            .under = o.under,
            .order = o.order,
            .origin = if (step) |s| s.origin else .{},
        };
    }

    fn hazard(self: *Context, kind: Kind, from: Site, consumer: ?Site, resource: []const u8, withheld: []const Withheld, notes: []const []const u8) error{OutOfMemory}!void {
        try self.hazards.append(self.arena, .{ .kind = kind, .producer = from, .consumer = consumer, .resource = resource, .withheld = withheld, .notes = notes });
    }

    /// One occurrence of a skipped step: what its absence does to every other
    /// step of its frame, resource by resource.
    fn producer(self: *Context, p: work.Occurrence) error{OutOfMemory}!void {
        if (p.list == .init or !among(self.skip, p.id)) return;
        const step = self.table.step(p.id) orelse return;
        const here = self.site(p);
        // What the step writes is not fully stated: no reader can be cleared.
        // The notes name no step: the row and the site say which one, so two
        // readers with the same gap share a row.
        if (step.uncertain.len > 0 or step.unbound.len > 0) {
            var notes: std.ArrayList([]const u8) = .empty;
            try notes.appendSlice(self.arena, step.uncertain);
            if (step.unbound.len > 0) try notes.append(self.arena, try self.unboundNote(step.unbound.len));
            return self.hazard(.unknown, here, null, "", &.{}, try notes.toOwnedSlice(self.arena));
        }
        // A later step that states too little to say whether it is a reader.
        for (self.frame) |q| {
            if (q.order <= p.order or among(self.skip, q.id)) continue;
            const reader = self.table.step(q.id) orelse continue;
            if (reader.uncertain.len == 0 and reader.unbound.len == 0) continue;
            var notes: std.ArrayList([]const u8) = .empty;
            try notes.appendSlice(self.arena, reader.uncertain);
            if (reader.unbound.len > 0) try notes.append(self.arena, try self.unboundNote(reader.unbound.len));
            try self.hazard(.unknown, here, self.site(q), "", &.{}, try notes.toOwnedSlice(self.arena));
        }
        for (step.accesses) |row| {
            if (!produces(row.access)) continue;
            try self.produced(here, p, row);
        }
    }

    /// The step wrote `row.resource` at `p`: find every reader that has no
    /// other producer for it.
    fn produced(self: *Context, here: Site, p: work.Occurrence, row: work.AccessRow) error{OutOfMemory}!void {
        const resource = row.resource;
        // No step reads the canvas: the browser presents what was last written.
        if (std.mem.eql(u8, resource, work.canvas)) return self.hazard(.present, here, null, resource, &.{}, &.{});
        // The step depends on what it writes and nothing defines it first: a
        // loop across frames that a skipped frame leaves stale — certain when it
        // reads, a question when it only declares that it may.
        const own = self.depends(p.id, resource);
        if ((own.reads or own.may_read) and (try self.covering(p, resource, null)).len == 0) {
            // Certain when the step reads, a question when it only declares
            // that it may.
            const kind: Kind = if (own.reads) .feedback else .unknown;
            const notes: []const []const u8 = if (own.reads) &.{} else &note_read_write;
            try self.hazard(kind, here, here, resource, &.{}, notes);
        }
        for (self.frame) |q| {
            if (q.list == .init or q.order == p.order or among(self.skip, q.id)) continue;
            const needs = self.depends(q.id, resource);
            if (!needs.reads and !needs.may_read and !needs.unknown) continue;
            // Both notes are constants: a hazard outlives this block, so an
            // array literal built here would dangle.
            if (needs.unknown or self.pooled(resource)) {
                const notes: []const []const u8 = if (self.pooled(resource)) &note_pooled else &note_unstated;
                try self.hazard(.unknown, here, self.site(q), resource, &.{}, notes);
                continue;
            }
            if (q.order > p.order and try self.exempt(q)) continue;
            var withheld: std.ArrayList(Withheld) = .empty;
            const producers = try self.covering(q, resource, &withheld);
            if (producers.len > 0 and withheld.items.len == 0) {
                // A producer still defines the resource, whatever the reader does.
                try self.readers.append(self.arena, .{ .resource = resource, .consumer = self.site(q), .producers = producers });
                continue;
            }
            if (!needs.reads) {
                try self.hazard(.unknown, here, self.site(q), resource, try withheld.toOwnedSlice(self.arena), &note_read_write);
                continue;
            }
            const kind: Kind = if (q.order < p.order) .feedback else self.kindOf(p, q, row);
            const notes: []const []const u8 = if (kind == .undefined and self.tracksCanvas(resource)) &note_canvas else &.{};
            try self.hazard(kind, here, self.site(q), resource, try withheld.toOwnedSlice(self.arena), notes);
        }
    }

    /// The note for a step reached through `count` slots no group binds.
    fn unboundNote(self: *const Context, count: usize) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(self.arena, "{d} binding(s) its entry points reach and no group sets", .{count});
    }

    /// How the step `id` depends on the prior content of `resource`. A `read`
    /// is stated, and so is an attachment that loads (its own `read` row). A
    /// `write` through a BINDING is a storage `read_write` declaration: the
    /// shader may read what was there. A write through a queue action or a
    /// resolve writes and reads nothing.
    fn depends(self: *const Context, id: []const u8, resource: []const u8) Depends {
        const step = self.table.step(id) orelse return .{};
        var out: Depends = .{};
        for (step.accesses) |row| {
            if (!std.mem.eql(u8, row.resource, resource)) continue;
            switch (row.access) {
                .read => out.reads = true,
                .write => if (row.via == .binding) {
                    out.may_read = true;
                },
                .unknown => out.unknown = true,
                .define, .discard, .unused => {},
            }
        }
        return out;
    }

    fn pooled(self: *const Context, resource: []const u8) bool {
        const found = self.resourceOf(resource) orelse return false;
        return found.pool > 1;
    }

    /// Whether a texture is sized from the canvas: the browser re-creates it on
    /// a resize, with no defined content, whatever an earlier frame left in it.
    fn tracksCanvas(self: *const Context, resource: []const u8) bool {
        const found = self.resourceOf(resource) orelse return false;
        return found.kind == .texture and found.extent == .canvas;
    }

    fn resourceOf(self: *const Context, resource: []const u8) ?*const work.Resource {
        for (self.table.resources) |*r| {
            if (std.mem.eql(u8, r.name, resource)) return r;
        }
        return null;
    }

    /// Whether `q` can run on a frame that skips the request: it cannot when it
    /// sits under the `:perform` arm of a guard selecting the same frames.
    fn exempt(self: *const Context, q: work.Occurrence) error{OutOfMemory}!bool {
        const condition = self.condition orelse return false;
        for (q.under) |arm| {
            if (arm.arm == .perform and try self.selectsSameFrames(arm, condition)) return true;
        }
        return false;
    }

    /// Whether one occurrence's arms guarantee another's run: the reader's
    /// arms begin with the producer's. An `:else` arm of a guard selecting the
    /// same frames as the request is always taken on a frame the request skips,
    /// so it is dropped from both sides first.
    fn armsCover(self: *Context, producer_arms: []const work.Arm, reader_arms: []const work.Arm) error{OutOfMemory}!bool {
        var r: usize = 0;
        for (producer_arms) |arm| {
            if (try self.dropped(arm)) continue;
            while (r < reader_arms.len and try self.dropped(reader_arms[r])) r += 1;
            if (r == reader_arms.len or !sameArm(arm, reader_arms[r])) return false;
            r += 1;
        }
        return true;
    }

    fn dropped(self: *const Context, arm: work.Arm) error{OutOfMemory}!bool {
        if (arm.arm != .else_) return false;
        const condition = self.condition orelse return false;
        return self.selectsSameFrames(arm, condition);
    }

    /// The arm's guard, as the frame program reports it.
    fn selectsSameFrames(self: *const Context, arm: work.Arm, condition: Condition) error{OutOfMemory}!bool {
        for (self.program.guards) |*guard| {
            if (!std.mem.eql(u8, guard.name, arm.guard)) continue;
            // A select's arms are its cases; a case's own condition is its guard's.
            if (arm.case == 0) return condition.selectsSameFrames(guard);
            if (arm.case <= guard.cases.len) return condition.selectsCase(&guard.cases[arm.case - 1]);
        }
        return false;
    }

    /// The occurrences of the frame that define `resource`.
    fn definersOf(self: *Context, resource: []const u8) error{OutOfMemory}![]const work.Occurrence {
        for (self.definers.items) |entry| {
            if (std.mem.eql(u8, entry.resource, resource)) return entry.occurrences;
        }
        var found: std.ArrayList(work.Occurrence) = .empty;
        for (self.frame) |d| {
            if (defines(self.table.step(d.id), resource)) try found.append(self.arena, d);
        }
        const occurrences = try found.toOwnedSlice(self.arena);
        try self.definers.append(self.arena, .{ .resource = resource, .occurrences = occurrences });
        return occurrences;
    }

    /// The steps that define `resource` for `q` and still run: each earlier in
    /// the frame, not skipped, not made conditional by another request, and
    /// running whenever `q` does. A producer that would cover but is
    /// conditional is noted in `withheld`.
    fn covering(self: *Context, q: work.Occurrence, resource: []const u8, withheld: ?*std.ArrayList(Withheld)) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var found: std.ArrayList(Withheld) = .empty;
        for (try self.definersOf(resource)) |d| {
            if (d.list == .init or d.order >= q.order or among(self.skip, d.id)) continue;
            if (!try self.armsCover(d.under, q.under)) continue;
            if (self.requestFor(d.id)) |request| {
                try found.append(self.arena, .{ .producer = d.id, .request = request });
                continue;
            }
            try appendOnce(self.arena, &out, d.id);
        }
        if (withheld) |w| try w.appendSlice(self.arena, found.items);
        return out.toOwnedSlice(self.arena);
    }

    /// What a later reader is left with, from how the step produced the
    /// resource and how the reader takes it.
    fn kindOf(self: *const Context, p: work.Occurrence, q: work.Occurrence, row: work.AccessRow) Kind {
        if (row.via == .resolve) return .resolve;
        const reader = self.table.step(q.id) orelse return .stale;
        for (reader.accesses) |r| {
            if (std.mem.eql(u8, r.resource, row.resource) and r.via == .indirect) return .indirect;
        }
        if (self.feedsBack(p, q)) return .cycle;
        return if (row.access == .define) .undefined else .stale;
    }

    /// Whether `q` produces something the skipped step reads: the two are a
    /// loop, and skipping one side leaves the other reading stale input.
    fn feedsBack(self: *const Context, p: work.Occurrence, q: work.Occurrence) bool {
        const skipped = self.table.step(p.id) orelse return false;
        const reader = self.table.step(q.id) orelse return false;
        for (skipped.accesses) |r| {
            if (r.access != .read) continue;
            for (reader.accesses) |w| {
                if (produces(w.access) and std.mem.eql(u8, r.resource, w.resource)) return true;
            }
        }
        return false;
    }
};

const Definers = struct { resource: []const u8, occurrences: []const work.Occurrence };

const Depends = struct {
    reads: bool = false,
    /// Declares a binding it may read through, and states no read of its own.
    may_read: bool = false,
    unknown: bool = false,
};

// A hazard outlives the walk that found it, so every constant note is a
// comptime array, never a literal built in a block.
const note_pooled = [_][]const u8{"the resource is pooled, so which member a step binds is decided at run time"};
const note_canvas = [_][]const u8{"the texture tracks the canvas, so a resize re-creates it with no defined content"};
const note_unstated = [_][]const u8{"what the reader does to the resource is not stated"};
const note_read_write = [_][]const u8{"a read_write storage binding may read what was there, and no read is stated besides it"};

fn appendOnce(arena: Allocator, list: *std.ArrayList([]const u8), id: []const u8) error{OutOfMemory}!void {
    for (list.items) |have| {
        if (std.mem.eql(u8, have, id)) return;
    }
    try list.append(arena, id);
}

fn sameArm(a: work.Arm, b: work.Arm) bool {
    return a.arm == b.arm and a.case == b.case and std.mem.eql(u8, a.guard, b.guard);
}

fn produces(access: work.Access) bool {
    return access == .write or access == .define or access == .discard;
}

/// Whether the step states that it defines all of `resource`.
fn defines(step: ?*const work.Step, resource: []const u8) bool {
    const s = step orelse return false;
    for (s.accesses) |row| {
        if (row.access == .define and std.mem.eql(u8, row.resource, resource)) return true;
    }
    return false;
}

/// One request as the judge reads it: the passes it makes conditional and its
/// condition. `name` is the `(activate …)`'s own.
pub const Request = struct {
    name: []const u8,
    steps: []const []const u8,
    condition: Condition,
};

/// One request's judgement: `alone` is its verdict with every other step
/// running as written, `applied` whether the emitter should wrap its sites, and
/// `report` what to tell the developer — the conflict that kept it, or else
/// its own hazards.
pub const Judgement = struct {
    alone: Verdict,
    applied: bool,
    report: Report,

    /// The verdict a report states: a request kept by the others is a
    /// `conflict`, whatever hazards were found beside them.
    pub fn verdict(self: Judgement) Verdict {
        if (self.applied) return .safe;
        return if (self.alone == .safe) .conflict else self.alone;
    }
};

/// Judge every request: each alone first, then together. A request that is
/// unsafe alone is refused whatever the others do; one that is safe alone may
/// still lose its covering producers to other requests, and is then kept —
/// which only ever returns a producer to the others, so this ends. Result row
/// i is request i's.
pub fn judge(arena: Allocator, program: *const frame_program.Table, table: *const work.Table, requests: []const Request) error{OutOfMemory}![]Judgement {
    const own = try arena.alloc(Verdict, requests.len);
    const reports = try arena.alloc(Report, requests.len);
    const applied = try arena.alloc(bool, requests.len);
    for (requests, 0..) |request, i| {
        reports[i] = try assess(arena, program, table, request.steps, request.condition, &.{});
        own[i] = reports[i].verdict;
        applied[i] = own[i] == .safe;
    }
    var changed = true;
    // Each round keeps at least one request, so there are no more rounds than requests.
    for (0..requests.len + 1) |_| {
        if (!changed) break;
        changed = false;
        for (requests, 0..) |request, i| {
            if (!applied[i]) continue;
            const conditional = try skippableOf(arena, requests, applied, i);
            const together = try assess(arena, program, table, request.steps, request.condition, conditional);
            if (together.verdict == .safe) continue;
            reports[i] = together;
            applied[i] = false;
            changed = true;
        }
    }
    std.debug.assert(!changed); // post: ended within the bound
    const out = try arena.alloc(Judgement, requests.len);
    for (out, own, reports, applied) |*j, verdict, report, on| j.* = .{ .alone = verdict, .applied = on, .report = report };
    return out;
}

/// What the other applied requests make conditional, for request `i`.
fn skippableOf(arena: Allocator, requests: []const Request, applied: []const bool, i: usize) error{OutOfMemory}![]const Skippable {
    var out: std.ArrayList(Skippable) = .empty;
    for (requests, 0..) |request, j| {
        if (j == i or !applied[j]) continue;
        for (request.steps) |step| try out.append(arena, .{ .step = step, .request = request.name });
    }
    return out.toOwnedSlice(arena);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

/// Two producers and one consumer around an offscreen texture: `clear` defines
/// it, `paint` loads and draws it, `show` samples it onto the canvas.
const chain =
    \\(texture :name layer :size [8 8] :format rgba8unorm :usage [render-attachment texture-binding])
    \\(sampler :name linear :mag-filter linear)
    \\(shader-module :name m :code """
    \\@group(0) @binding(0) var t : texture_2d<f32>;
    \\@group(0) @binding(1) var s : sampler;
    \\@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
    \\  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
    \\  return vec4f(p[i], 0.0, 1.0);
    \\}
    \\@fragment fn fs(@location(0) uv : vec2f) -> @location(0) vec4f { return textureSample(t, s, uv); }
    \\@fragment fn flat() -> @location(0) vec4f { return vec4f(1.0, 0.0, 0.0, 1.0); }
    \\""")
    \\(render-pipeline :name sample :layout auto
    \\  (vertex :module m :entry vs) (fragment :module m :entry fs
    \\    (color-target :format preferred-canvas-format)))
    \\(render-pipeline :name fill :layout auto
    \\  (vertex :module m :entry vs) (fragment :module m :entry flat
    \\    (color-target :format rgba8unorm)))
    \\(bind-group :name layerBinds :layout sample :group 0
    \\  (entry :binding 0 :texture layer) (entry :binding 1 :sampler linear))
    \\(render-pass :name clear :pipeline fill
    \\  (color-attachment :view layer :clear-value [0 0 0 1] :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\(render-pass :name paint :pipeline fill
    \\  (color-attachment :view layer :load-op load :store-op store)
    \\  (draw :vertex-count 3))
    \\(render-pass :name show :pipeline sample :bind-groups [layerBinds]
    \\  (color-attachment :view context-current-texture :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\
;

/// A second pass that defines `layer`, for a guard's `:else` arm.
const wipe =
    \\(render-pass :name wipe :pipeline fill
    \\  (color-attachment :view layer :clear-value [0 0 0 1] :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\
;

/// A compute pass that writes draw arguments, and the indirect draw that reads them.
const indirect =
    \\(shader-module :name seedCode :code """
    \\@group(0) @binding(0) var<storage, read_write> args: array<u32>;
    \\@compute @workgroup_size(1) fn seed(@builtin(global_invocation_id) id: vec3u) {
    \\  args[id.x] = 3u;
    \\}
    \\""")
    \\(buffer :name drawArgs :size 16 :usage [storage indirect])
    \\(compute-pipeline :name seedPipe :layout auto (compute :module seedCode :entry seed))
    \\(bind-group :name seedGroup :layout seedPipe :group 0 (entry :binding 0 :buffer drawArgs))
    \\(compute-pass :name seed :pipeline seedPipe :bind-groups [seedGroup] (dispatch :workgroups [1]))
    \\(render-pass :name indirect :pipeline fill
    \\  (color-attachment :view context-current-texture :load-op clear :store-op store)
    \\  (draw-indirect :buffer drawArgs))
    \\
;

/// A multisampled pass that resolves into a texture a later pass samples.
const resolve =
    \\(texture :name msaa :size [8 8] :format rgba8unorm :sample-count 4 :usage [render-attachment])
    \\(texture :name resolved :size [8 8] :format rgba8unorm :usage [render-attachment texture-binding])
    \\(render-pipeline :name manyPipe :layout auto
    \\  (vertex :module m :entry vs) (fragment :module m :entry flat (color-target :format rgba8unorm))
    \\  (multisample :count 4))
    \\(bind-group :name resolvedBinds :layout sample :group 0 (entry :binding 0 :texture resolved) (entry :binding 1 :sampler linear))
    \\(render-pass :name many :pipeline manyPipe
    \\  (color-attachment :view msaa :resolve-target resolved :clear-value [0 0 0 1] :load-op clear :store-op discard)
    \\  (draw :vertex-count 3))
    \\(render-pass :name present :pipeline sample :bind-groups [resolvedBinds]
    \\  (color-attachment :view context-current-texture :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\
;

/// A pass that loads and stores a texture nothing else defines, and presents it.
const feedback =
    \\(render-pass :name accumulate :pipeline fill
    \\  (color-attachment :view layer :load-op load :store-op store)
    \\  (draw :vertex-count 3))
    \\(render-pass :name present :pipeline sample :bind-groups [layerBinds]
    \\  (color-attachment :view context-current-texture :load-op clear :store-op store)
    \\  (draw :vertex-count 3))
    \\
;

/// A pooled buffer that one compute pass writes through and a second reads
/// through, whichever member the frame binds.
const pooled =
    \\(shader-module :name histCode :code """
    \\@group(0) @binding(0) var<storage, read_write> h: array<f32, 4>;
    \\@compute @workgroup_size(1) fn main() { h[0] = h[0] + 1.0; }
    \\""")
    \\(buffer :name hist :size 16 :pool 2 :usage [storage])
    \\(compute-pipeline :name histPipe :layout auto (compute :module histCode :entry main))
    \\(bind-group :name histG :layout histPipe :group 0 :pool 2
    \\  (entry :binding 0 :buffer hist :ping-pong 0))
    \\(bind-group :name readG :layout histPipe :group 0
    \\  (entry :binding 0 :buffer hist :ping-pong 1))
    \\(compute-pass :name bump :pipeline histPipe :bind-groups [histG] (dispatch :workgroups [1]))
    \\(compute-pass :name drain :pipeline histPipe :bind-groups [readG] (dispatch :workgroups [1]))
    \\
;

/// Two passes that each sample what the other clears.
const cycle =
    \\(texture :name ping :size [8 8] :format rgba8unorm :usage [render-attachment texture-binding])
    \\(texture :name pong :size [8 8] :format rgba8unorm :usage [render-attachment texture-binding])
    \\(bind-group :name pingBinds :layout sample :group 0 (entry :binding 0 :texture ping) (entry :binding 1 :sampler linear))
    \\(bind-group :name pongBinds :layout sample :group 0 (entry :binding 0 :texture pong) (entry :binding 1 :sampler linear))
    \\(render-pass :name toPong :pipeline sample :bind-groups [pingBinds]
    \\  (color-attachment :view pong :load-op clear :store-op store) (draw :vertex-count 3))
    \\(render-pass :name toPing :pipeline sample :bind-groups [pongBinds]
    \\  (color-attachment :view ping :load-op clear :store-op store) (draw :vertex-count 3))
    \\
;

/// A description and one verdict over it. The report borrows from every
/// allocation its judge made, so both are freed through one arena.
const Judged = struct {
    table: frame_program.Table,
    arena: std.heap.ArenaAllocator,
    report: Report,

    fn deinit(self: *Judged) void {
        self.table.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }
};

const is_one = [_]frame_program.Comparison{.{ .op = "is", .value = 1 }};
const look_is_one = Condition{ .control = "look", .when = &is_one };

/// Compile `chain` followed by `tail` and `frame`, and judge `skip` in it.
fn judged(tail: []const u8, frame: [:0]const u8, skip: []const []const u8, condition: ?Condition, skippable: []const Skippable) !*Judged {
    const Compiler = @import("Compiler.zig").Compiler;
    const source = try std.fmt.allocPrintSentinel(testing.allocator, "{s}{s}{s}", .{ chain, tail, frame }, 0);
    defer testing.allocator.free(source);
    const out = try testing.allocator.create(Judged);
    errdefer testing.allocator.destroy(out);
    // A sink of this file's own: a refused compile prints its diagnostics here
    // instead of into the sink every other test shares.
    var diag: Compiler.Diag = .{};
    out.table = .{};
    const pngb = Compiler.compileWithOptions(testing.allocator, source, .{ .frame_program = &out.table, .validate_shaders = true, .diag = &diag }) catch |err| {
        for (diag.entries[0..diag.count]) |entry| std.debug.print("diagnostic: {s}\n", .{diag.entryMessage(entry)});
        return err;
    };
    testing.allocator.free(pngb);
    out.arena = std.heap.ArenaAllocator.init(testing.allocator);
    out.report = try assess(out.arena.allocator(), &out.table, &out.table.work, skip, condition, skippable);
    return out;
}

/// `chain`, `tail` and `frame`, with no condition and no other request.
fn alone(tail: []const u8, frame: [:0]const u8, skip: []const []const u8) !*Judged {
    return judged(tail, frame, skip, null, &.{});
}

/// The hazards as `kind→consumer:resource`, one per row, `browser` for `present`.
fn summary(report: Report, arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (report.hazards, 0..) |h, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try out.print(arena, "{s}→{s}:{s}", .{ h.kind.json(), if (h.consumer) |c| c.step else "browser", h.resource });
    }
    return out.items;
}

fn expectHazards(report: Report, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try summary(report, arena.allocator()));
}

/// Overwrite the stack the judge's frames occupied, as any later code does, so
/// a report that borrows from one of them is read as the garbage it became.
noinline fn disturbStack() void {
    var scratch: [8192]u8 = undefined;
    @memset(&scratch, 0xaa);
    std.mem.doNotOptimizeAway(&scratch);
}
