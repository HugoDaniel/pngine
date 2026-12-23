//! SJON → PNGB emitter.
//!
//! Walks the validated/lowered SJON forest (`HostResult`) and emits PNGB by
//! calling the **unchanged** `bytecode/format.Builder` + `bytecode/emitter` API.
//! Emission follows a fixed phase order (data → shaders → buffers →
//! render-pipelines → compute-pipelines → bind-groups → pass-definitions →
//! frames), and that order is pinned byte-for-byte by the frozen golden MockGPU
//! traces (`tests/zig/golden/*.trace`, run by `test-sjon-golden`) — reorder a
//! phase and a trace digest shifts. Resource IDs are assigned in forest order.
//!
//! ## Walk set
//! Every `data_forest` form that is NOT a `lowering_provenance` source (skips the
//! `(init …)` sugar) plus every `lowered_tree.root` form (the `pngine/init-v1`
//! outputs). Source forms read through `materialized_defaults`; lowered forms
//! read through an empty overlay (the hook emits every key explicitly).
//!
//! ## Descriptor formats (must match the legacy emitter for the comparator)
//! - render pipeline: JSON `{"vertex":{…},"fragment":{…},"primitive":{…}}`
//! - compute pipeline: binary `[0x06][shader u16 LE][entry_len u8][entry]`
//! - bind group entries: `[0x03][2][0x01 0x07 group][0x02 0x03 n]` + per-entry
//!   `[binding][0x00][id u16 LE][offset u32 LE][size u32 LE]`
//! - render/compute pass descriptor: the 2-byte blob `"{}"`

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const sjon = @import("sjon");
const bytecode = @import("bytecode");
// WGSL semantic validation + entry-point reflection (wgslender, freestanding-clean
// — already used by the in-browser compiler). Drives the `validate_shaders`
// emit-time diagnostics: bad-WGSL rejection + pipeline entry-point existence.
const reflect = @import("reflect");
const auto_uniforms_source = @import("auto_uniforms_source.zig");
const frame_program = @import("frame_program.zig");
const work = @import("work.zig");

const Ast = sjon.Ast;
const Expr = sjon.Expr;
const Schema = sjon.Schema;
const Host = sjon.Host;
const NodeIndex = Ast.NodeIndex;

const format = bytecode.format;
const opcodes = bytecode.opcodes;
const StringId = bytecode.StringId;
// Uniform-reflection table (UniformField / UniformType / MAX_*); populated by
// `populateUniformTable` so the runtime can `setUniform(name, …)` by field name.
const uniform_table = bytecode.uniform_table;
const BufferUsage = opcodes.BufferUsage;
const LoadOp = opcodes.LoadOp;
const StoreOp = opcodes.StoreOp;
const PassType = opcodes.PassType;
const ColorAttachment = bytecode.Emitter.ColorAttachment;
/// Plan 09's 0x81 attachment shape (target + per-attachment resolve).
const ViewColorAttachment = bytecode.Emitter.ViewColorAttachment;

/// Args per `(wasm-call …)`, from the wire schema. The emitter is the one place
/// this cap has to be a REJECT rather than a clamp: everything downstream can
/// only refuse a stream that breaks it, and only this end knows the source line.
const MAX_WASM_ARGS: usize = bytecode.wire_schema.repMaxOf(.call_wasm_func);

/// Resource id-space budgets, and the wire/spec/implementation classification
/// behind them. The emitter reads the SAME declaration the three backends do, so
/// a document past a runtime's table is refused here — at its source line, with
/// the cap and the number — instead of dying at render as a bare
/// `error.InvalidResourceId` (r3-03).
const limits = bytecode.resource_limits;

/// Color attachments per render pass. WebGPU's `maxColorAttachments` floor, the
/// width of `begin_render_pass_mrt`'s attachment array, the native backend's own
/// `MAX_COLOR_ATTACHMENTS` and `(draw-graph …)`'s per-stage bound — one number,
/// four consumers, so the emitter rejects at the same boundary the runtime
/// asserts at. It used to be four hand-written `8`s honouring that by hand.
const MAX_COLOR_ATTACHMENTS: usize = limits.MAX_COLOR_ATTACHMENTS;

/// Instances in a `:pool` ping-pong run. The pool index is a byte everywhere the
/// wire carries it — `IdTable.Entry.count`, the descriptor encoders, the
/// executor's pool arithmetic — so 255 is the wire's number, not a policy. Kept
/// in lockstep with `pool-size`'s `:max` in schema/pngine.sjon: the schema
/// rejects an out-of-range LITERAL, `reservePool` rejects the expression
/// spelling the schema's repr check cannot see.
const MAX_POOL_SIZE: u32 = 255;

/// Distinct pipelines one module's binding may be reached by, for the dedup
/// scan in `pipelinesNeeding`. Only the COUNT and the first id are used, so
/// overrunning it costs a duplicate in the count, never a wrong verdict.
const MAX_NEEDING_PIPELINES: u32 = 64;

/// wgslender's stable code for "declared but never used" — one of the two
/// advisories an imported fragment produces by construction rather than by
/// defect.
const UNUSED_DECLARATION: []const u8 = "W0001";

/// wgslender's stable code for "referenced, but not reachable from any entry
/// point" — the other one, and the same finding one link further down the
/// chain. `UNUSED_DECLARATION` fires on the head of a dead chain (nothing
/// refers to it at all); this fires on everything the head refers to. Which of
/// the two a given declaration gets is a fact about the LIBRARY's internal
/// structure — whether some other unreached declaration happens to name it —
/// not about whose defect it is, so the two are suppressed together or not at
/// all.
const UNREACHED_DECLARATION: []const u8 = "W0002";

/// The three wgslender codes an unresolved name arrives under when a fragment
/// is validated on its own (R11): an identifier nothing declares, a call to
/// one, and a type nothing declares. `E0200` is ALSO every genuine type
/// mismatch, so it counts only with the `unknown type` message: a mismatch
/// anchors on the DECLARED variable and quotes it (`cannot initialize 'b' with
/// type 'f32'`), which would otherwise harvest a hole named `b`.
const UNDECLARED_IDENTIFIER: []const u8 = "E0100";
const NOT_CALLABLE: []const u8 = "E0204";
const UNKNOWN_TYPE: []const u8 = "E0200";
const UNKNOWN_TYPE_MESSAGE: []const u8 = "unknown type '";

/// Distinct holes harvested from one fragment. The schema bounds `:requires`
/// at 64 names (`wgsl-name-list`); a fragment using more distinct unresolved
/// names than that is checked one way only (see `Harvest.overflow`).
const MAX_HARVEST: usize = 64;

/// The names one fragment uses and nothing in its own assembly declares, each
/// with where it is first used in the fragment's own text.
const Harvest = struct {
    names: [MAX_HARVEST][]const u8 = undefined,
    lines: [MAX_HARVEST]u32 = undefined,
    cols: [MAX_HARVEST]u32 = undefined,
    len: u32 = 0,
    /// Set when a 65th distinct name arrived and was not kept. Every name kept
    /// is still a real hole; the SET is no longer complete, so "listed and
    /// never used" cannot be decided.
    overflow: bool = false,

    fn has(self: *const Harvest, name: []const u8) bool {
        std.debug.assert(name.len > 0);
        std.debug.assert(self.len <= MAX_HARVEST);
        for (self.names[0..self.len]) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    fn add(self: *Harvest, name: []const u8, line: u32, col: u32) void {
        std.debug.assert(name.len > 0);
        std.debug.assert(line >= 1 and col >= 1);
        if (self.has(name)) return;
        if (self.len == MAX_HARVEST) {
            self.overflow = true;
            return;
        }
        self.names[self.len] = name;
        self.lines[self.len] = line;
        self.cols[self.len] = col;
        self.len += 1;
    }
};

/// Advisories remembered for dedup (see `Emitter.advisories`). Comfortably past
/// `Diag`'s 64-entry cap, so the sink fills before the dedup does — a compile
/// cannot reach the point where dedup stops without the report being truncated
/// anyway.
const MAX_ADVISORY_KEYS: usize = 128;

/// One advisory already attributed to a fragment, by WHERE it is rather than
/// what it says: the same finding assembled into a second root arrives at the
/// same position in the same origin.
///
/// The origin name is borrowed (it outlives the compile — it is the fragment
/// table's or the tree's), but `code` is NOT: it points into wgslender's
/// result, freed when the module's `LintResult` deinits. It is copied, because
/// two rules CAN fire at one position (an unused declaration that is also
/// misnamed) and keying on position alone would hide the second.
const AdvisoryKey = struct {
    origin: []const u8,
    line: u32,
    col: u32,
    code_len: u8,
    code: [8]u8,

    fn init(origin: []const u8, line: u32, col: u32, code: []const u8) AdvisoryKey {
        var k: AdvisoryKey = .{ .origin = origin, .line = line, .col = col, .code_len = 0, .code = undefined };
        const n = @min(code.len, k.code.len);
        @memcpy(k.code[0..n], code[0..n]);
        k.code_len = @intCast(n);
        return k;
    }

    fn eql(self: AdvisoryKey, other: AdvisoryKey) bool {
        return self.line == other.line and self.col == other.col and
            self.code_len == other.code_len and
            std.mem.eql(u8, self.code[0..self.code_len], other.code[0..other.code_len]) and
            std.mem.eql(u8, self.origin, other.origin);
    }
};

/// Ceiling on the bytes a document's shape generators may produce in total
/// (32 MiB). A payload is data embedded in a PNG — the largest honest mesh in
/// the corpus (the dragon, 8 attributes) is ~0.7 MB, and every legitimate
/// document is far below this; a document at the ceiling has asked the
/// compiler for more mesh than any PNG should carry. See `generated_bytes`.
const MAX_GENERATED_BYTES: u64 = 32 * 1024 * 1024;

/// Byte ceiling on anything a `:file` key names — a WASM module, an image, a
/// mesh blob. Unchanged from the value the direct filesystem read used before
/// the resolver existed, so no document that compiled yesterday is refused
/// today. EXCLUSIVE: a file that reaches it is `TooLarge`.
const MAX_DATA_FILE_BYTES: u32 = 8 * 1024 * 1024;

/// Steps a single frame may carry, counting a `(queue …)`'s positional actions.
///
/// The command buffer is 64 KB and the cheapest step that emits anything is a
/// compute pass (~18 B), so ~3,640 steps alone exhaust it — and `CommandBuffer`
/// does not truncate past that, it TEARS: `writeCmd` counts the command before
/// the bounds-checked byte write, so the header claims operands that were never
/// written and the JS reader parses the next opcode as the previous command's
/// argument. 2048 is below that with headroom, and 25x the corpus's longest list.
///
/// The schema carries the same number as `:max-len` on the three frame list
/// kinds. It cannot carry the queue half: `(queue …)` actions are POSITIONAL
/// sub-forms, which have no length for a `vector-shape` to bound — hence the
/// counted check here (§348, LEAK-11-E).
const MAX_FRAME_STEPS: usize = 2048;
/// How deep a `(step-group …)` chain may nest before the emitter calls it a
/// cycle. A hook emits flat groups (one per graph), so anything past 1 is
/// hand-written; the bound is what turns "a group that names itself" from a
/// hang into a sentence.
const MAX_STEP_GROUP_DEPTH: usize = 8;

/// The physical expansion stack's own hard bound (§8.3), independent of the
/// AUTHORED limit above. `MAX_STEP_GROUP_DEPTH` counts authored levels only;
/// a select hook's continuation chain (`x__caseN` linked through `:else`, one
/// group per case) is the hook's doing and must not trip it — but the walk
/// still has to end. Sized for the worst legal document: 64 cases at each of
/// 8 authored levels (8·64 continuation frames) plus the 8 authored groups'
/// own frames plus the frame's root list = 521.
const MAX_EXPANSION_DEPTH: usize = MAX_STEP_GROUP_DEPTH * 64 + MAX_STEP_GROUP_DEPTH + 1;

const values = @import("values.zig");
const Reader = values.Reader;
const Env = values.Env;
// Plan 01's pure write-layout contract: the static write path validates every
// destination and span through THIS calculator, so no byte-size arithmetic is
// duplicated in the emitter.
const types = @import("types");
const texture_layout = types.texture_layout;
// The one seam between this walk and the bytes behind a `:file` key. Every read
// goes through it, so the in-browser compiler (no filesystem) serves the same
// five keys the CLI does by injecting a table instead.
const file_resolver = @import("file_resolver.zig");
const document_import = @import("document_import.zig");
// The WGSL preprocessor's pure half: the fragment table and the assembler that
// turns a root plus its `:imports` into the one text wgslender ever sees.
const fragments = @import("fragments.zig");
// VGPU-13's conservative composition hygiene: per-collision, parsed-symbol
// renaming for proven fragment-private functions/consts; everything else is a
// both-origin refusal. Runs after the graph/hole/binding checks.
const hygiene = @import("hygiene.zig");
// Plain-WGSL package manifests: strict parsing, content-addressed instances and
// the explicit `node_modules` locator. The fragment table borrows the entries
// this registry prepares; the registry owns their bytes and lifetimes.
const packages = @import("packages.zig");

// Reused, unchanged backend modules (no Ast/Analyzer coupling — see CONTRIBUTING
// §17): compile-time shape vertex/index generators + the binary descriptor
// encoder, wired as modules in build.zig (file imports can't escape dsl_sjon/).
const shapes = @import("shapes");
const DescriptorEncoder = @import("descriptor_encoder").DescriptorEncoder;
// Minimal WASM parser (vendored) — reads `l`/`s`/`gen` exports to size + fill a
// `(pass … :file …)` storage buffer from the WASM file's data segment.
const wasm_data = @import("wasm_data");
// R4 Tier 2 — pure typed-agreement comparators (texture/sampler descriptor class
// vs the shader's reflected types), consumed at the populateUniformTable join.
const type_agree = @import("type_agree.zig");
// The reflection-facing pure layer: uniform-struct flattening + the R1
// cross-validation predicates. Extracted (r1-07) so the half of the emitter that
// talks to wgslender cannot reach the id tables, the builder or the walk — the
// seam is enforced by what that file does not import, not by convention.
const uniforms = @import("uniforms.zig");
const identity = @import("identity.zig");
const layout_wire = @import("layout_wire.zig");
const hooks = @import("hooks.zig");
const FlattenedField = uniforms.FlattenedField;
const DropCounts = uniforms.DropCounts;
// Re-exported: the emitter holds a `BindKind`-valued map and a `WgLimits` field,
// but only `uniforms`' predicates have an opinion about either.
const BindKind = uniforms.BindKind;
const WgLimits = uniforms.WgLimits;

const StringMapU16 = std.StringHashMapUnmanaged(u16);

/// Ping-pong pool info: `pool` sequential ids starting at `base`.
const PoolInfo = struct { base: u16, size: u8 };

/// A name→id registry for ONE resource kind: the name map, the id counter and
/// the teardown as a single value.
///
/// Each kind used to be three separate declarations — a
/// `StringHashMapUnmanaged(u16)`, a `next_*_id: u16`, and a line in `deinit` —
/// with nothing tying them together, plus a fourth (`*_pools`) for the three
/// kinds that ping-pong. A forgotten `deinit` line leaked silently: only under
/// `testing.allocator`, and only if a test happened to exercise that kind.
/// Grouped into `Tables`, whose `deinit` is a comptime field loop, the
/// forgotten line stops being possible rather than merely being caught.
///
/// The backing store stays `std.StringHashMapUnmanaged` DELIBERATELY. Ids are
/// handed out in walk order and never in iteration order, so map order does not
/// reach the emitted bytes — but that is a property worth keeping by not
/// touching the store rather than by re-proving it. Swapping in an ordered map
/// is a separate decision with its own gate (docs/plans/r1/09).
fn IdTable(comptime Id: type) type {
    return struct {
        const Self = @This();

        /// `count` sequential ids starting at `base`. `count > 1` is a ping-pong
        /// pool, whose BASE is the anchor every cross-validation join keys on.
        const Entry = struct { base: Id, count: u8 };

        map: std.StringHashMapUnmanaged(Entry) = .empty,
        /// The next unallocated id — read directly by the cap check in
        /// `allocPassId` and by the `id < next` pre-conditions.
        next: Id = 0,

        /// Reserve `count` sequential ids under `name`; returns the base.
        ///
        /// `EmitError` on exhaustion: ids are u16 on the wire, and `next +=
        /// count` used to wrap silently — every id past the wrap ALIASES a live
        /// resource, so a document large enough to reach it would emit bytecode
        /// that binds the wrong buffers rather than being refused. Reachable
        /// from a 16 MiB CLI input, and from ~258 `(buffer :pool 255)` forms
        /// (~11 KB) before the pool cap landed. The `:pool` sites pre-check this
        /// with a located diagnostic; this is the backstop for the ~20 plain
        /// `intern` call sites, which have no author-facing number to point at.
        ///
        /// The two exhaustion returns below are the ONLY `error.EmitError`s in
        /// this file that carry no message (05 §6 swept the rest). Deliberate:
        /// `IdTable` is generic over the id type and holds no reader, no node and
        /// no diagnostic sink, so it has nothing to point at — and threading one
        /// in would put a sink on twenty call sites to describe a document with
        /// 65,535 resources of one kind. The reachable spelling of that document,
        /// `(buffer :pool …)`, is pre-checked where the author wrote the number.
        fn reserve(self: *Self, gpa: Allocator, name: []const u8, count: u8) error{ OutOfMemory, EmitError }!Id {
            std.debug.assert(name.len > 0); // pre: named form (validator guarantees it)
            std.debug.assert(count > 0); // pre: a pool of nothing is not a resource
            if (@as(u32, self.next) + count > std.math.maxInt(Id)) return error.EmitError;
            const base = self.next;
            try self.map.put(gpa, name, .{ .base = base, .count = count });
            self.next += count;
            std.debug.assert(self.next == base + count); // post: exactly count ids
            return base;
        }

        /// Reserve exactly one id under `name`.
        fn intern(self: *Self, gpa: Allocator, name: []const u8) error{ OutOfMemory, EmitError }!Id {
            return self.reserve(gpa, name, 1);
        }

        /// Reserve one id with NO name — the emitter's own bookkeeping ids (a
        /// `(pass … :file …)` module, the synthesized `gen()` call) that nothing ever
        /// looks up by name. No map entry, so no allocation; the id space is the
        /// one thing it can still run out of.
        fn allocAnonymous(self: *Self) error{EmitError}!Id {
            if (self.next == std.math.maxInt(Id)) return error.EmitError;
            const id = self.next;
            self.next += 1;
            return id;
        }

        /// Reserve `count` sequential ids with NO name — the instances a
        /// layout-less `(bind-group …)` derives, one per pipeline that binds it.
        /// They are looked up by (name, pipeline) through
        /// `Tables.derived_bind_groups` and must NOT resolve through `get(name)`:
        /// the name alone does not say which instance a pass means. Same
        /// exhaustion contract as `reserve`; the caller pre-checks with a
        /// located diagnostic (`checkIdsFit`).
        fn reserveAnonymous(self: *Self, count: u8) error{EmitError}!Id {
            std.debug.assert(count > 0); // pre: a pool of nothing is not a resource
            if (@as(u32, self.next) + count > std.math.maxInt(Id)) return error.EmitError;
            const base = self.next;
            self.next += count;
            std.debug.assert(self.next == base + count); // post: exactly count ids
            return base;
        }

        fn get(self: *const Self, name: []const u8) ?Id {
            return if (self.map.get(name)) |e| e.base else null;
        }

        /// The pool `name` declares, or null when it is a single resource —
        /// exactly the presence test the separate `*_pools` maps answered, now
        /// derived from the one entry instead of duplicated beside it.
        fn pool(self: *const Self, name: []const u8) ?PoolInfo {
            const e = self.map.get(name) orelse return null;
            return if (e.count > 1) .{ .base = e.base, .size = e.count } else null;
        }

        /// Reverse-map an id to the name that reserved it (bounded scan over the
        /// registry; warning messages only — off every hot path). A pool answers
        /// for its whole range; the ranges are disjoint by construction.
        fn nameOf(self: *const Self, id: Id) ?[]const u8 {
            var it = self.map.iterator();
            while (it.next()) |e| {
                const base = e.value_ptr.base;
                if (id >= base and id < base + e.value_ptr.count) return e.key_ptr.*;
            }
            return null;
        }

        fn deinit(self: *Self, gpa: Allocator) void {
            self.map.deinit(gpa);
        }
    };
}

/// A `StringHashMapUnmanaged` whose VALUES own heap memory, released by
/// `freeValue` at teardown.
///
/// Exists so `Tables.deinit` can stay a comptime field loop: a map needing
/// custom teardown would otherwise be the one field the loop cannot cover, and
/// therefore the one field that leaks when someone forgets it — which is exactly
/// the bug class the grouping removes. Two maps need it (`shader_analysis` frees
/// its WGSL and its reflection arena, `shader_entries` frees its entry-set keys), and two hand-written
/// exceptions are two too many.
fn OwningStringMap(comptime V: type, comptime freeValue: fn (Allocator, *V) void) type {
    return struct {
        const Self = @This();

        map: std.StringHashMapUnmanaged(V) = .empty,

        fn deinit(self: *Self, gpa: Allocator) void {
            var it = self.map.valueIterator();
            while (it.next()) |v| freeValue(gpa, v);
            self.map.deinit(gpa);
        }
    };
}

/// One shader module's post-emission truth: the bytes that SHIPPED, and the
/// reflection OF those bytes. Built once in `emitShaderModule`, read by every
/// gated pipeline check and by `populateUniformTable`.
///
/// This replaced a `name → owned WGSL` map that four sites each re-reflected,
/// costing a full tokenize→parse→analyze apiece: measured 3.87 `reflectNative`
/// calls per module across the corpus (690 for 178 modules), at ~2 ms each.
/// wgslender hands back minification AND reflection from ONE parse, so under
/// `--minify` the reflection here is free — it is the other half of a call the
/// emit already makes.
///
/// `reflection` is null only when the reflect INFRA failed (realistically OOM
/// inside wgslender). That is a state worth naming: it used to be indistinguish-
/// able from "module not found", because each site opened with an `orelse
/// return` that silently skipped its check.
///
/// Lifetime: each `ReflectionData` owns an arena, so N live analyses are N
/// independent arenas with no cross-references. The predecessor's
/// reflect-consume-free-immediately policy was defending against a slice from
/// module A outliving A's arena; audited, nothing stores one — `EmittedShape`
/// holds `ref.name` (a SOURCE slice, which outlives the emit).
const ModuleAnalysis = struct {
    /// gpa-owned; the shipped text (minified when `--minify`, else the author's).
    /// `const` because the minify path hands back a `[]const u8` — ownership is
    /// what matters here, not mutability, and `Allocator.free` takes either.
    wgsl: []const u8,
    /// Reflection of `wgsl`. Null iff reflection infrastructure failed.
    reflection: ?reflect.ReflectionData,
};

/// Release one `shader_analysis` value. Spelled out because `OwningStringMap`
/// takes a function, not a method.
fn freeModuleAnalysis(gpa: Allocator, analysis: *ModuleAnalysis) void {
    gpa.free(analysis.wgsl);
    if (analysis.reflection) |*r| r.deinit();
}

/// Index data emitted alongside an indexed shape (teapot/dragon). Keyed by the
/// shape's `(data :name …)` name; consumed by a buffer's `:index-of` key.
const IndexData = struct { data_id: u16, byte_len: u32, format: u8 };
// Static `(wasm-data …)` mesh generator, keyed by data name; consumed by a buffer's
// `:size` (byte_size) and `:data` (call_wasm_func + write_buffer_from_wasm).
const WasmMeshData = struct { module_id: u16, func_name_id: u16, byte_size: u32 };

/// The document-global fallback for a `(group, binding)` slot: the LAST writer's
/// base buffer id plus its entry slice. Used only when no per-pipeline scoped
/// row matches (explicit-bgl groups, or a module no pipeline instantiates);
/// `uniform_binding_ambiguous` still marks a slot whose writers named different
/// BUFFERS, so its buffer is non-authoritative for the R1 checks.
const GlobalBinding = struct {
    buffer: u16,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
};

/// Correlation key joining a reflected uniform/storage binding to the GPU buffer
/// bound at its `(group, binding)`. Recorded in `emitBindGroup`, consumed by
/// `populateUniformTable`.
const UniformBindingKey = struct { group: u8, binding: u8 };

/// One (shader module, entry point → pipeline) instantiation row, recorded per
/// stage by the pipeline phases. Joined against `scoped_bindings` by the
/// uniform-table pass to resolve a reflected binding's buffer PER PIPELINE —
/// under `:layout auto` a (group, binding) slot is pipeline-scoped, not
/// document-global.
///
/// `entry` is here because the LAYOUT is derived from the entry points a
/// pipeline instantiates, not from the module: `:layout auto` keeps only the
/// bindings those entries statically reach. A rule that reasons per module
/// about a per-pipeline layout gets the material case backwards — a module
/// whose lit entry samples a texture its depth entry does not (§392). Empty
/// when the stage's entry could not be resolved, which reads as "every entry",
/// the pre-per-entry behaviour.
const ModulePipeline = struct { module: []const u8, entry: []const u8, pipeline: u16 };

/// One (pipeline, group, binding) → BASE buffer id row, recorded in
/// `emitBindGroup` for groups whose `:layout` names a pipeline
/// (a group whose `:layout` names a bind-group-layout has no pipeline scope → no row; the global
/// `uniform_bindings` join covers it). A flat multimap over bounded scans.
/// `slice_offset`/`slice_size` are the entry's `:offset`/`:size` (0/0 for the
/// whole buffer), duplicated here so a row can report the PHYSICAL range the
/// shader reads.
const ScopedBinding = struct {
    pipeline: u16,
    group: u8,
    binding: u8,
    buffer: u16,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
};

/// One (bind-group name → pipeline) row: a source pass or bundle names the
/// group in its `:bind-groups` and that pipeline in its `:pipeline`. Collected
/// before the bind-group phase (`collectGroupBinders`), because a layout-less
/// group derives one instance per pipeline that binds it and the forms that
/// say which pipelines those are emit AFTER it.
const GroupBinder = struct { group: []const u8, pipeline: u16 };

/// One wire instance a layout-less `(bind-group …)` derived for one pipeline:
/// `size` ids from `base`, or `omitted` when its entries pruned to nothing
/// above every group index that pipeline reaches (no wire group; the pass sets
/// nothing at that slot). `group` is the form's `:group`, kept for messages.
const DerivedBindGroup = struct { name: []const u8, pipeline: u16, group: u8, base: u16, size: u8, omitted: bool };

/// One `(entry …)` a `(bind-group … :auto-uniforms true)` infers: the wire
/// group/binding and the deterministic buffer name its synthesized
/// `(buffer …)` emitted under. The name is owned by the group's plan.
const AutoUniformSlot = struct { group: u8, binding: u8, buffer_name: []const u8 };

/// The layout facts one `:auto-uniforms` slot must agree on, carried through
/// planning so two same-size variants with different alignment or member layout
/// refuse instead of sharing one deterministic buffer. `fields` is borrowed
/// from the module's reflection arena, which outlives every plan.
const AutoUniformLayout = struct {
    size: u32,
    alignment: u32,
    fields: []const reflect.Field,

    fn of(binding: reflect.Binding) AutoUniformLayout {
        return .{ .size = binding.layout.size, .alignment = binding.layout.alignment, .fields = binding.layout.fields };
    }
};

/// Do two variants differ in any fact the synthesized buffer carries? Size,
/// alignment and every member's name/type/offset/size/alignment. Two structs
/// with equal bytes but a different member order are different layouts: the
/// uniform table describes one of them, so one buffer cannot serve both.
fn autoLayoutsDiffer(a: AutoUniformLayout, b: AutoUniformLayout) bool {
    if (a.size != b.size or a.alignment != b.alignment) return true;
    if (a.fields.len != b.fields.len) return true;
    for (a.fields, b.fields) |fa, fb| {
        if (fa.offset != fb.offset or fa.size != fb.size or fa.alignment != fb.alignment) return true;
        if (!std.mem.eql(u8, fa.name, fb.name)) return true;
        if (!std.mem.eql(u8, fa.type, fb.type)) return true;
        if (!std.mem.eql(u8, fa.elem_type, fb.elem_type) or fa.elem_count != fb.elem_count) return true;
    }
    return false;
}

/// "size N B, alignment A, member layout [x@0, y@16]" — the facts a
/// layout-conflict sentence names. Bounded to three members so two variants fit
/// the 512-byte diagnostic headline; a truncated digest still differs whenever
/// the layouts do (the first three are enough for every realistic conflict).
fn autoLayoutDesc(buf: []u8, layout: AutoUniformLayout) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("size {d} B, alignment {d}, member layout [", .{ layout.size, layout.alignment }) catch return "layout";
    for (layout.fields, 0..) |f, i| {
        if (i == 3) {
            w.writeAll(", …") catch return "layout";
            break;
        }
        if (i > 0) w.writeAll(", ") catch return "layout";
        w.print("{s}@{d}", .{ f.name, f.offset }) catch return "layout";
    }
    if (layout.fields.len == 0) w.writeAll("none") catch return "layout";
    w.writeAll("]") catch return "layout";
    return w.buffered();
}

/// One bind group's `:auto-uniforms` plan, keyed by the form's `:name`.
const AutoUniformGroup = struct { group: u8, slots: []AutoUniformSlot };

/// One (module, group, binding) an `:auto-uniforms` group synthesized an entry
/// for. The uniform-table join refuses a TRUNCATED candidate list at one of
/// these: a slot with more than the 8-way join cap's destinations cannot be
/// inferred by name, and guessing is the one thing the key must not do.
const AutoUniformMark = struct {
    module: []const u8,
    group: u8,
    binding: u8,
    /// The inferred buffer's name — the (N+1)th destination the cap drops.
    /// Borrowed from the owning group's slot.
    buffer_name: []const u8,
    loc: ?Diag.Located = null,
};

fn freeAutoUniformSlots(gpa: Allocator, slots: []AutoUniformSlot) void {
    for (slots) |slot| gpa.free(slot.buffer_name);
    gpa.free(slots);
}

/// VGPU-08 Slice B's `:auto-uniforms` state. `order` is the plan order (form
/// order) because a hash-map walk must never decide the emission sequence;
/// `buffer_layouts` is keyed by the owned deterministic name so two groups that
/// resolve the same (group, binding) identity reuse one buffer, or refuse if
/// their layouts disagree. `marks` are read by `populateUniformTable`'s join.
const AutoUniformPlans = struct {
    groups: std.StringHashMapUnmanaged(AutoUniformGroup) = .empty,
    order: std.ArrayListUnmanaged([]const u8) = .empty,
    buffer_layouts: std.StringHashMapUnmanaged(AutoUniformLayout) = .empty,
    marks: std.ArrayListUnmanaged(AutoUniformMark) = .empty,

    fn deinit(self: *AutoUniformPlans, gpa: Allocator) void {
        var groups = self.groups.valueIterator();
        while (groups.next()) |g| freeAutoUniformSlots(gpa, g.slots);
        self.groups.deinit(gpa);
        self.order.deinit(gpa);
        var layouts = self.buffer_layouts.keyIterator();
        while (layouts.next()) |name| gpa.free(name.*);
        self.buffer_layouts.deinit(gpa);
        self.marks.deinit(gpa);
    }

    fn find(self: *const AutoUniformPlans, name: []const u8) ?AutoUniformGroup {
        return self.groups.get(name);
    }

    fn markFor(self: *const AutoUniformPlans, module: []const u8, group: u8, binding: u8) ?AutoUniformMark {
        for (self.marks.items) |mark| {
            if (mark.group == group and mark.binding == binding and std.mem.eql(u8, mark.module, module)) return mark;
        }
        return null;
    }
};

/// One entry in a bind group's entry list: an authored `(entry …)` node, or an
/// `:auto-uniforms` slot synthesized at compile time. The authored path and
/// the derived-instance path walk this ONE list, so pruning, the reach join,
/// metadata harvesting and descriptor encoding cannot disagree about what a
/// group holds.
const GroupEntry = union(enum) {
    authored: NodeIndex,
    auto: AutoUniformSlot,
};

/// One (pipeline, group, binding) → what SJON bound there row, for the HANDLE
/// joins. The buffer join has had `ScopedBinding` since the per-pipeline
/// uniform work; the kind and handle-id joins were still reading a
/// document-wide `(group, binding)` map, which is the same per-module-about-a-
/// per-pipeline-layout confusion §392 and §393 are about — and it MISCOMPARED
/// rather than merely over-demanding: the pass sugar numbers each pipeline's
/// prelude from 0 independently, so `(0,1)` is `samp` in a main shader that has
/// a uniform and `postTex` in a post shader that does not. Neither is wrong;
/// joining them by slot alone is.
const ScopedHandle = struct {
    pipeline: u16,
    group: u8,
    binding: u8,
    kind: ?BindKind,
    texture: ?u16,
    sampler: ?u16,
    loc: ?Diag.Located,
};

/// One shader module in EMIT order, plus the lowering provenance the identity
/// table records. `populateUniformTable` iterates this list instead of
/// `shader_analysis`'s hash order so the uniform table is deterministic.
const ShaderRef = struct { name: []const u8, lowerer: identity.Lowerer };

/// Cap on distinct (buffer, slice) DESTINATIONS one module's (group, binding)
/// can resolve to across its pipelines (9+ distinct reuses of one slot is
/// beyond any real document; the table lists the first 8 and `truncated` makes
/// the caller say so).
const MAX_UNIFORM_CANDIDATES = 8;

/// VGPU-08 Slice B — the largest fixed-size uniform binding `:auto-uniforms`
/// will synthesize. The uniform table addresses a binding's leaves with u16
/// offsets/sizes, and WebGPU's default `maxUniformBufferBindingSize` is 64 KiB;
/// a larger binding is refused rather than emitted as a buffer the table
/// cannot describe.
const MAX_AUTO_UNIFORM_BYTES: u32 = 64 * 1024;

/// One physical destination a module's (group, binding) resolves to: the bound
/// buffer plus the bind-group entry's slice (0/0 = whole buffer). Two entries
/// binding the same buffer at different slices are two destinations, hence two
/// identity rows.
const CandidateBuffer = struct {
    buffer: u16,
    slice_offset: u32 = 0,
    slice_size: u32 = 0,
};

/// The buffers a module's (group, binding) resolves to: the per-pipeline
/// scoped join's distinct destinations, or (when it finds none) the single
/// global `uniform_bindings` fallback. `scoped` marks which — a scoped
/// resolution is authoritative (the R1 buffer checks always run), a global one
/// only when the slot isn't ambiguous. `truncated` is set when a ninth-or-later
/// distinct destination was dropped at the cap, never silently: `joinBinding`
/// warns.
const Candidates = struct {
    items: [MAX_UNIFORM_CANDIDATES]CandidateBuffer = undefined,
    len: u8 = 0,
    /// Every DISTINCT destination seen, including the ones past the cap. A
    /// `:auto-uniforms` refusal names this count; the ordinary truncation
    /// warning keeps naming only the cap. Deduplicated against ALL seen rows,
    /// not just the retained eight, so a repeated past-cap destination cannot
    /// inflate it.
    total: u16 = 0,
    scoped: bool = false,
    truncated: bool = false,

    /// Append a distinct destination (bounded, capped — see
    /// MAX_UNIFORM_CANDIDATES). `seen` carries every distinct destination,
    /// including the ones past the cap, so `total` is the true distinct count
    /// even when a ninth-or-later row is visited again by another
    /// (module, entry → pipeline) row. Two entries that bind the same buffer at
    /// the SAME slice are one destination; different slices are not.
    fn add(
        self: *Candidates,
        gpa: Allocator,
        seen: *std.ArrayListUnmanaged(CandidateBuffer),
        buffer: u16,
        slice_offset: u32,
        slice_size: u32,
    ) Allocator.Error!void {
        std.debug.assert(self.len <= MAX_UNIFORM_CANDIDATES);
        for (seen.items) |existing| {
            if (existing.buffer == buffer and
                existing.slice_offset == slice_offset and
                existing.slice_size == slice_size) return;
        }
        try seen.append(gpa, .{ .buffer = buffer, .slice_offset = slice_offset, .slice_size = slice_size });
        self.total = @intCast(@min(seen.items.len, std.math.maxInt(u16)));
        if (self.len >= MAX_UNIFORM_CANDIDATES) {
            self.truncated = true;
            return;
        }
        self.items[self.len] = seen.items[seen.items.len - 1];
        self.len += 1;
    }

    /// How many DISTINCT BUFFERS the destinations name. Collision (a) asks
    /// whether one slot fanned out to different buffers; two slices of one
    /// buffer are one buffer and must not read as a fan-out.
    fn distinctBuffers(self: *const Candidates) u8 {
        var seen: [MAX_UNIFORM_CANDIDATES]u16 = undefined;
        var n: u8 = 0;
        for (self.items[0..self.len]) |e| {
            var dup = false;
            for (seen[0..n]) |b| {
                if (b == e.buffer) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            seen[n] = e.buffer;
            n += 1;
        }
        return n;
    }
};

/// What the uniform table already holds for a buffer: the flattened-shape hash
/// (the dedup test — same buffer + same shape → one record) and the first
/// module that emitted it (named in the shape-disagreement warning).
const EmittedShape = struct { shape_hash: u64, module: []const u8 };

/// Bound-buffer facts the R1 cross-validation checks join against reflection at
/// the `populateUniformTable` reflection join: the declared byte-size (for the
/// size-adequacy check) and usage bits (for the address-space agreement check).
/// Recorded in `emitBuffer` at the BASE id — the same id `uniform_bindings`
/// records. Read under `validate_shaders` by the R1 joins, and unconditionally
/// by `checkBufferSlice` (bind-group `:offset/:size` bounds).
const BufferMeta = struct { size: u32, usage: BufferUsage, loc: ?Diag.Located = null };

/// Bound-texture facts the R4 texture sample-class check joins against reflection:
/// the declared `:format` (mapped to a sample class) + the `(texture …)` form's
/// user span for the squiggle. Recorded in `emitTexture` at the BASE id — the id
/// `bind_texture_ids` records — and read only under `validate_shaders`. `format_str`
/// is the AUTHOR spelling (for the R5a attachment-agreement messages — there is no
/// enum→string helper, and `@tagName` misprints the hyphenated formats).
const TextureMeta = struct {
    format: values.TextureFormat,
    format_str: []const u8 = "",
    /// The RAW author `:sample-count` (null when omitted) — NOT the `orelse 1`
    /// emission default. A spelled count is always known: `optU32` evaluates
    /// expressions and bare defines (a literal-only read used to return null for
    /// them). The R5b #9 sample-count check fires only on an EXPLICIT count > 1,
    /// so an omitted count (the simple_triangle_msaa quirk) stays null → skip.
    sample_count: ?u32 = null,
    /// The declared `:usage` set. C22 reads it: a copy endpoint has to admit the
    /// copy, and usage is fixed at texture creation.
    usage: values.TextureUsage = .{},
    loc: ?Diag.Located = null,

    /// Plan 01's COMPLETE calculator descriptor, for every texture whose extent
    /// is known at compile time. Recorded unconditionally (not only under
    /// `validate_shaders`) because a `(write-texture …)` check needs it on the
    /// golden/parity path too. `sample_count` here is the EFFECTIVE count (the
    /// IDL default 1); the raw field above stays for R4/R5.
    ///
    /// Null when the extent is runtime-resolved (`:size canvas` or an
    /// `(image-bitmap …)`): plan 01's `calculateWrite` accepts only a concrete
    /// extent, and validating against an invented one would refuse or accept a
    /// write against a size the texture does not have. `dynamic` carries the
    /// facts that are still extent-independent.
    descriptor: ?texture_layout.TextureDescriptor = null,
    /// Present exactly when `descriptor` is null.
    dynamic: ?DynamicTextureMeta = null,
};

/// The extent-independent facts a runtime-sized texture still exposes to the
/// compile-time write checks. Kept out of `TextureDescriptor` because that
/// struct's `size` is the concrete extent the calculator requires.
pub const DynamicTextureMeta = struct {
    extent_source: texture_layout.ExtentSource,
    dimension: texture_layout.Dimension,
    mip_level_count: u32,
    sample_count: u32,
    /// depthOrArrayLayers from the authored extent. A 2d texture's array layer
    /// count is this (a 1d/3d texture has one layer); plan 09's attachment-view
    /// bounds check needs it even when the extent itself is runtime-resolved.
    layers: u32 = 1,
};

/// One declared `(texture-view …)`, recorded by `emitTextureView`. Plan 09's
/// render-pass checks follow a view to its source texture and apply the view's
/// OWN format, aspect, dimension and mip/layer range; the descriptor bytes the
/// runtime consumes are the encoder's, this is the compiler-side mirror used by
/// the diagnostics. `null` count means "the WebGPU descriptor default": the
/// remaining mips for `mip_level_count`, and for `array_layer_count` either 1
/// (1d/2d/3d) or every remaining layer (2d-array/cube/cube-array) — resolved by
/// `effectiveViewLayerCount`.
const ViewMeta = struct {
    texture_id: u16,
    texture_name: []const u8,
    /// GPUTextureViewDescriptor.dimension code (0=1d, 1=2d, 2=2d-array, 3=cube,
    /// 4=cube-array, 5=3d), or null when the descriptor omits it (WebGPU
    /// derives it from the texture and its layer count).
    dimension: ?u8,
    /// 0 = all, 1 = stencil-only, 2 = depth-only — the encoder's codes.
    aspect: u8,
    base_mip_level: u32,
    mip_level_count: ?u32,
    base_array_layer: u32,
    array_layer_count: ?u32,
    /// The authored `:format` override, or null for the source texture's format
    /// (aspect-resolved by `attachmentInfo`).
    format: ?values.TextureFormat,
    format_str: ?[]const u8,
};

/// One validated leaf of a frame's one-time `:init` list (VGPU-09). `name` is
/// the ordinary form's own name — a pass or a queue — and is what the message
/// printed when the slot refused. A queue lowers to a synthetic compute pass
/// (`<name>__once`) so the existing `exec_pass_once` machinery can run its
/// actions once, in list order, with the wire unchanged.
const OnceInitKind = enum { pass, queue };

const OnceInitLeaf = struct {
    name: []const u8,
    kind: OnceInitKind,
};

/// One in-flight frame of the `:init` group expansion (explicit worklist, no
/// recursion): the list it walks, how far, the group that owns it, the
/// top-level entry it was reached through, and whether that group is authored.
const OnceInitExpFrame = struct {
    r: *const Reader,
    steps: []const NodeIndex,
    at: usize = 0,
    group: ?[]const u8 = null,
    /// The top-level :init entry this leaf was reached through, for the
    /// duplicate message ("named directly" vs "reached via group G").
    via: []const u8 = "",
    authored: bool = false,
};

/// One file-backed upload source, resolved from a form the schema declares:
/// the `(data :file …)` key itself, a positional `(bytes :file …)` /
/// `(wasm-data :file …)` child, or a `(wasm-call :file …)`. `reader`/`node`
/// locate the authored path so the refusal can point at it.
const OnceInitSourceFile = struct {
    reader: *const Reader,
    node: NodeIndex,
    path: []const u8,
    /// The form whose file slot holds it (`data`, `bytes`, `wasm-data`,
    /// `wasm-call`), printed in the refusal so the family is legible.
    owner: []const u8,
};

/// The form-side facts VGPU-09's one-time `:init` validation joins: every
/// declared pass/queue is already known by name before ids exist, and a
/// queue's upload can be traced through `(image-bitmap :data …)` to every
/// schema-accepted file source (`data :file`, `bytes :file`, `wasm-data
/// :file`, `wasm-call :file`). Built once, before emission.
const OnceInitCtx = struct {
    passes: std.StringHashMapUnmanaged(void) = .empty,
    render_passes: std.StringHashMapUnmanaged(FormRef) = .empty,
    compute_passes: std.StringHashMapUnmanaged(FormRef) = .empty,
    /// Bind groups by name, so a compute pass's `:bind-groups` can be followed
    /// to the textures it may write (compute passes have no attachments).
    bind_groups: std.StringHashMapUnmanaged(FormRef) = .empty,
    /// Explicit `(bind-group-layout …)` forms, so a storage-texture entry can
    /// be recognized even before the texture's usage flags are consulted.
    bind_group_layouts: std.StringHashMapUnmanaged(FormRef) = .empty,
    /// `(render-bundle …)` forms, so a one-time render pass that replays one
    /// through `:execute-bundles` has the bundle's own `:bind-groups` checked
    /// too. A bundle is an independent binding route: a pass can carry no
    /// `:bind-groups` of its own and still write through the bundle.
    render_bundles: std.StringHashMapUnmanaged(FormRef) = .empty,
    /// Every named upload-source form that carries bytes from a file, keyed by
    /// the name a queue action's `:data` (or an image-bitmap's `:data`) uses.
    /// One map for every family the schema accepts: `(data :file …)`, a
    /// positional `(bytes :file …)`, a positional `(wasm-data :file …)`, and a
    /// `(wasm-call :file …)`. The owner head is kept for the message.
    source_files: std.StringHashMapUnmanaged(OnceInitSourceFile) = .empty,
    bitmap_data: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// `(texture :size canvas)` names — recreated on resize, so one-time work
    /// into them would be stale after the first resize (VGPU-09 Slice 1).
    canvas_textures: std.StringHashMapUnmanaged(void) = .empty,
    /// Textures declaring `storage-binding` usage: a compute pass binding one
    /// can write it, so a canvas-sized one is a stale one-time destination.
    storage_textures: std.StringHashMapUnmanaged(void) = .empty,
    /// Textures declaring `:pool`. A pooled canvas texture bound with
    /// `:ping-pong` is a feedback target, the documented `pass :init` seed
    /// shape (plan VGPU-09's "feedback/pools touched by init"), not a static
    /// canvas bake.
    pooled_textures: std.StringHashMapUnmanaged(void) = .empty,
    /// `(texture-view :texture X)` → X, so an attachment or a compute binding
    /// naming a view of a canvas-sized texture is followed to the texture.
    texture_views: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn deinit(self: *OnceInitCtx, gpa: Allocator) void {
        self.passes.deinit(gpa);
        self.render_passes.deinit(gpa);
        self.compute_passes.deinit(gpa);
        self.bind_groups.deinit(gpa);
        self.bind_group_layouts.deinit(gpa);
        self.render_bundles.deinit(gpa);
        self.source_files.deinit(gpa);
        self.bitmap_data.deinit(gpa);
        self.canvas_textures.deinit(gpa);
        self.storage_textures.deinit(gpa);
        self.pooled_textures.deinit(gpa);
        self.texture_views.deinit(gpa);
        self.* = .{};
    }
};

/// A texture's effective sample count, whichever metadata shape it has: the
/// calculator descriptor when the extent is concrete, else the dynamic facts.
fn effectiveSampleCount(meta: TextureMeta) u32 {
    if (meta.descriptor) |descriptor| return descriptor.sample_count;
    return meta.dynamic.?.sample_count;
}

/// One `(write-texture …)` the frame walk resolved, in inline (source) order.
///
/// The normalized form the low-level writer consumes; the emitter's tests pin
/// it (origin/`:size` normalization, presence, descriptor facts). `layout` is
/// plan 01's verdict for a compile-time-known destination; null means plan 03
/// resolves the destination extent at execution, so extent/span checks are
/// deferred there.
pub const ResolvedWriteTexture = struct {
    texture_id: u16,
    data_id: u16,
    write: texture_layout.WriteLayout,
    layout: ?texture_layout.Layout = null,
};

/// One `(copy-texture-to-texture …)` the frame walk routed to the NEW path.
///
/// The normalized operation, validated and recorded in inline order; the PNGB
/// 0x80 writer consumes this same record. The legacy no-new-key form never
/// produces one of these and keeps PNGB 0x23 byte-identically. `layout` is null
/// when an endpoint's extent is runtime-resolved (the canvas or a `:size canvas`
/// / `:size bitmap` texture): the static calculator is skipped rather than
/// handed an invented extent.
pub const ResolvedSubresourceCopy = struct {
    copy: texture_layout.SubresourceCopy,
    layout: ?texture_layout.SubresourceCopyLayout = null,
};

/// One declared color target of a render-pipeline: its `:format` enum (for the
/// exact-equality #7b compare) + the author spelling (for the message).
const TargetMeta = struct { fmt: values.TextureFormat, spelling: []const u8 };

/// The draw-time attachment state a `(render-pipeline …)` declares — the facts the
/// R5a render-pass ↔ pipeline agreement checks (#7/#8) join a pass against.
/// Recorded by `recordRenderPipelineMeta` at the END of `emitRenderPipeline` (keyed
/// by pipeline id), gated on `validate_shaders`; a compute pipeline records nothing
/// (no entry → the join skips). `targets_known == false` marks a fragment stage
/// with zero `(color-target …)` children → the count/format checks skip; validation
/// (`fragment-section` `:min 1`, 02 R3) keeps a document from getting there, and
/// `pngine/pass-v1` spells its canvas target out. A pipeline with NO fragment
/// stage is depth-only (known M = 0). Author spellings are borrowed from the
/// (source OR lowered) tree, which lives for the whole emit.
const PipelineMeta = struct {
    targets: [8]TargetMeta = undefined,
    targets_len: u8 = 0, // number stored in `targets` (min(total, 8))
    targets_total: u16 = 0, // full declared color-target count (for the #7a compare)
    targets_known: bool = false, // false ⇔ zero targets, unreachable once validated (skip #7a/b/c)
    ds_present: bool = false,
    ds_format: ?values.TextureFormat = null, // set together with ds_present (`:format` is required)
    ds_spelling: []const u8 = "",
    ms_count: ?u32 = null, // raw `:count` (Phase 3 #9); null ⇔ omitted/expression
    // Whether `(multisample :count …)` was WRITTEN. `ms_count` alone cannot say:
    // it is null for an omitted key and for an expression alike, and the two mean
    // different things to C19 — an omitted count is 1, the IDL's default and a
    // definite value, while an unreadable one is unknown and must skip.
    ms_stated: bool = false,
    // C8: the primitive facts the pass join needs. `topology` is the EFFECTIVE
    // spelling — the schema defaults it to triangle-list for the variant's sake,
    // so it is "" only when the `(primitive …)` form itself is absent, which
    // reads as triangle-list too; `strip_index_format` records key presence.
    topology: []const u8 = "",
    strip_index_format: bool = false,
};

/// The render-target layout a `(render-bundle …)` declares — WebGPU's
/// `GPURenderPassLayout`, written down rather than derived. Recorded by
/// `emitRenderBundle` keyed by bundle id, read by `checkReplayedBundles` when a
/// pass replays it (bundles emit before passes — see the `phases` table).
///
/// Three objects carry one of these and WebGPU requires all three to be EQUAL:
/// the bundle states it, the pipeline it records derives one, and the pass that
/// replays it derives one from its attachments. `PipelineMeta` is the pipeline's
/// side of the same shape; this is the bundle's.
const BundleMeta = struct {
    /// Author spellings + mapped formats of `:color-formats`, in slot order. The
    /// key is required with `:min-len 1`, so `len` is never 0 for a bundle that
    /// validated; the tail beyond `len` is undefined.
    formats: [MAX_COLOR_ATTACHMENTS]TargetMeta = undefined,
    len: u8 = 0,
    /// FULL declared count, which may exceed what `formats` stores (the wire
    /// takes up to 255) — the length compare uses this, the per-slot compare
    /// `len`.
    total: u16 = 0,
    ds_format: ?values.TextureFormat = null,
    ds_spelling: []const u8 = "",
    /// The bundle's `:sample-count`: absent reads as the IDL default 1 (a definite
    /// value), a spelled one is evaluated by `optU32` — so null only when nothing
    /// recorded it.
    sample_count: ?u32 = null,
};

/// Bound-sampler facts the R4 sampler comparison-ness check joins against
/// reflection: whether the SJON sampler declared `:compare` (a comparison sampler)
/// + the `(sampler …)` form's user span. Recorded in `emitSampler`, read only under
/// `validate_shaders`.
const SamplerMeta = struct { comparison: bool, loc: ?Diag.Located = null };

/// A form to emit, paired with the reader for its owning tree.
const FormRef = struct { reader: *const Reader, idx: NodeIndex };

/// Entry-point names reflected from a shader module's WGSL (a membership set).
/// Built when `validate_shaders` is on; consumed by the pipeline entry-existence
/// check. Keys are gpa-owned dupes (the reflection arena that produced them is
/// freed immediately after); freed in `deinit`.
const EntrySet = std.StringHashMapUnmanaged(void);

/// Compile diagnostics sink — see `diag.zig`. Re-exported here (and as
/// `Compiler.Diag`) so every existing `Emitter.Diag.…` call site is unchanged
/// by the move out of this file.
pub const Diag = @import("diag.zig").Diag;

/// The resolved package-instance report, re-exported so `Compiler.CompileInfo`
/// can own one without a second import edge.
pub const PackageList = packages.PackageList;

/// The emit -> validate join: what each emission phase recorded about which
/// resource it bound where, consumed after the walk by the R1/R4/R5
/// cross-validation checks and by the uniform-table population.
///
/// Lifted out of the Emitter's field list because it is a distinct concern with
/// a distinct lifetime: written during emission, read once at the end, and —
/// apart from `uniform_bindings`, which the unconditional uniform table needs —
/// read ONLY under `validate_shaders`. The golden/parity harnesses fill these
/// maps and never look at them. Grouping them makes that gate legible instead
/// of spreading 14 more hashmaps through the emitter's other 63 fields.
///
/// The checks themselves stay Emitter methods: each needs `diagnose*`,
/// `builder` and `bufferNameOf` as much as it needs these maps, so moving them
/// here would turn every call into `self.binds.check(self, ...)` — the same
/// coupling, spelled worse. What is extracted is the STATE and its teardown.
const BindJoin = struct {
    // Uniform-table reflection state (revives runtime setUniform-by-name, dead
    // since the SJON migration dropped the legacy emitter's table population —
    // docs/journal.md §96). Maps a bind group's (group, binding) → the BASE buffer
    // id bound there (with the entry's slice), recorded in emitBindGroup;
    // populateUniformTable joins these against reflected uniform/storage bindings
    // at the end of run().
    uniform_bindings: std.AutoHashMapUnmanaged(UniformBindingKey, GlobalBinding) = .empty,
    // Buffer BASE id → {size, usage}, recorded in emitBuffer. Feeds the R1
    // cross-validation checks (buffer-too-small-for-struct + address-space
    // agreement) at the populateUniformTable join; read only under
    // validate_shaders, so the golden/parity path ignores it.
    buffer_meta: std.AutoHashMapUnmanaged(u16, BufferMeta) = .empty,
    // (group, binding) slots bound to MORE THAN ONE distinct buffer across the
    // document — e.g. a compute pipeline's storage buffer and a render pipeline's
    // uniform both reusing (0,0). The global `uniform_bindings` join keeps only
    // the last writer, so its buffer is NOT authoritative for such a slot: the R1
    // buffer-specific checks (size adequacy, address-space agreement) skip these
    // to stay false-positive-free. Recorded in emitBindGroup; read only under
    // validate_shaders.
    uniform_binding_ambiguous: std.AutoHashMapUnmanaged(UniformBindingKey, void) = .empty,
    // (group, binding) → the SJON-declared resource kind bound there, recorded in
    // emitBindGroup for EVERY (entry …) entry (buffer/texture/sampler, not just
    // buffers). Feeds the R1 bind resource-kind agreement check at the
    // populateUniformTable join; read only under validate_shaders.
    bind_kinds: std.AutoHashMapUnmanaged(UniformBindingKey, BindKind) = .empty,
    // (group, binding) slots bound to MORE THAN ONE distinct kind across the
    // document (e.g. a buffer in one pipeline's group and a texture in another's).
    // The global bind_kinds join isn't authoritative for such a slot, so the R1
    // kind check skips it — the exact non-authoritative-join caveat as
    // uniform_binding_ambiguous, applied to kinds. Read only under validate_shaders.
    bind_kind_ambiguous: std.AutoHashMapUnmanaged(UniformBindingKey, void) = .empty,
    // (group, binding) → the resolved user-source location of the `(entry …)` entry
    // recorded there (R2b), for the bind resource-kind check's squiggle. Populated
    // alongside bind_kinds in emitBindGroup under validate_shaders; a lowered/`(pass …)`
    // entry (no user span) simply isn't recorded → the check degrades to an
    // unlocated headline. Read only at the populateUniformTable join.
    bind_kind_locs: std.AutoHashMapUnmanaged(UniformBindingKey, Diag.Located) = .empty,
    // R4 Tier 2 — texture/sampler descriptor facts + their bind joins. Texture BASE
    // id → {format, loc} (emitTexture) and sampler id → {comparison, loc}
    // (emitSampler); (group, binding) → the texture/sampler id bound there
    // (emitBindGroup). Consumed at the populateUniformTable join by the R4 sample-
    // class / comparison checks. Read only under validate_shaders.
    texture_meta: std.AutoHashMapUnmanaged(u16, TextureMeta) = .empty,
    /// Plan 09 — explicit (texture-view …) descriptor facts, keyed by VIEW id
    /// (a separate space from texture ids). Recorded by emitTextureView; read
    /// by the render-pass attachment checks and by `attachmentInfo`, which lets
    /// the existing format/sample joins see through a view. The views phase
    /// runs after the texture phase and before passes, so the map is complete.
    view_meta: std.AutoHashMapUnmanaged(u16, ViewMeta) = .empty,
    sampler_meta: std.AutoHashMapUnmanaged(u16, SamplerMeta) = .empty,
    // R5a — render-pipeline attachment state (color targets, depth format, sample
    // count) keyed by pipeline id, recorded by recordRenderPipelineMeta at the end
    // of emitRenderPipeline. Consumed by checkRenderPassPipeline in emitRenderPass
    // (both run after all pipelines emit — see run()). Read only under validate_shaders.
    pipeline_meta: std.AutoHashMapUnmanaged(u16, PipelineMeta) = .empty,
    // C19 — the layout a render-bundle DECLARES, keyed by bundle id, recorded by
    // emitRenderBundle. Consumed by checkReplayedBundles in emitRenderPass (bundles
    // emit before passes — see the `phases` table). Read only under validate_shaders.
    bundle_meta: std.AutoHashMapUnmanaged(u16, BundleMeta) = .empty,
    bind_texture_ids: std.AutoHashMapUnmanaged(UniformBindingKey, u16) = .empty,
    bind_sampler_ids: std.AutoHashMapUnmanaged(UniformBindingKey, u16) = .empty,
    // (group, binding) slots bound to MORE THAN ONE distinct texture OR sampler id
    // across the document — the global handle join isn't authoritative there, so the
    // R4 texture/sampler checks skip these (the same non-authoritative-join caveat
    // as uniform_binding_ambiguous, applied to handle bindings). A slot can't hold
    // both a texture and a sampler (bind_kind_ambiguous already guards kind reuse),
    // so one shared set covers both. Read only under validate_shaders.
    bind_handle_ambiguous: std.AutoHashMapUnmanaged(UniformBindingKey, void) = .empty,

    // The two sides of the per-pipeline uniform-table join: (module → pipeline)
    // instantiation rows (render/compute pipeline phases) and
    // (pipeline, group, binding) → BASE buffer rows (emitBindGroup, for
    // pipeline-layout groups). Flat lists — every consumer is a bounded scan.
    module_pipelines: std.ArrayList(ModulePipeline) = .empty,
    scoped_bindings: std.ArrayList(ScopedBinding) = .empty,
    // The handle/kind counterpart of `scoped_bindings`. Read through
    // `scopedHandleFor`, which falls back to the document-wide maps when a
    // module is bound only via explicit-bgl groups or reached by no pipeline.
    scoped_handles: std.ArrayList(ScopedHandle) = .empty,
    // Which pipelines bind each group, read off the source pass and bundle
    // forms (`collectGroupBinders`); consumed by `emitDerivedBindGroup`. And
    // the pipelines whose `:layout` names an explicit (pipeline-layout …),
    // which have no auto layout for a layout-less group to derive against.
    group_binders: std.ArrayList(GroupBinder) = .empty,
    explicit_layout_pipelines: std.AutoHashMapUnmanaged(u16, void) = .empty,

    /// Comptime field loop, for the reason spelled out on `Tables.deinit`: a
    /// hand-written list of 14 teardown calls is a list you can forget to
    /// extend, and forgetting leaks under `testing.allocator` only.
    fn deinit(self: *BindJoin, gpa: Allocator) void {
        inline for (@typeInfo(BindJoin).@"struct".field_names) |field_name| {
            @field(self, field_name).deinit(gpa);
        }
    }
};

/// Every heap-owned table the emitter allocates, and its teardown, in one place.
///
/// This is the answer to the finding that adding a resource kind meant touching
/// three (sometimes four) places with no compiler help: a map, a counter, an
/// optional pool side-map, and a line in a 40-line hand-written `deinit`. Now it
/// is ONE declaration, and `deinit` is a comptime field loop — the forgotten
/// teardown line is unrepresentable, the same property `wire_schema.layoutOf`
/// gives opcodes and `DslSjonDeps` gives build imports.
///
/// The contract the loop enforces at compile time: every field's type exposes
/// `deinit(gpa)`. `IdTable`, `OwningStringMap`, `std.*HashMapUnmanaged` and
/// `std.ArrayList` all do. A scalar does not — which is why
/// `next_frame_id` stays an `Emitter` field: frames are the one id space with no
/// registry (nothing looks a frame up by name), and a counter owns no memory, so
/// it has nothing to forget.
/// One authored `(constant :name X :value V)`, resolved against the `(define …)`
/// environment and attributed to the shader module its stage names.
///
/// Authored per STAGE (mirroring WebGPU's `GPUProgrammableStage.constants`) but
/// stored per MODULE, because specialisation rewrites the shader text — an
/// early binding the whole module shares. That mismatch is the feature's real
/// limitation, and `addConstant` refuses it rather than letting one stage
/// silently redefine another's shader.
const AuthoredConstant = struct {
    module: []const u8,
    name: []const u8,
    value: f64,
    /// The `(constant …)` form and the tree it lives in, for a located
    /// diagnostic on the losing side of a disagreement.
    ref: FormRef,
};

const Tables = struct {
    // `(data …)` names → the BUILDER's data-section id. Not an `IdTable`: the
    // emitter does not allocate these ids, `format.Builder` does, so there is no
    // counter here to own.
    data: StringMapU16 = .empty,
    // `(data …)` name → its byte length, for buffers that size from it.
    data_byte_len: std.StringHashMapUnmanaged(u32) = .empty,

    // ---- name→id registries, one declaration per resource kind ----
    shaders: IdTable(u16) = .{},
    buffers: IdTable(u16) = .{},
    textures: IdTable(u16) = .{},
    // A SEPARATE id space from textures: `(entry :texture …)` binds a default
    // view keyed by texture id, `(entry :texture-view …)` binds one of these.
    texture_views: IdTable(u16) = .{},
    samplers: IdTable(u16) = .{},
    image_bitmaps: IdTable(u16) = .{},
    pipelines: IdTable(u16) = .{},
    bind_groups: IdTable(u16) = .{},
    // A layout-less `(bind-group …)` has NO entry in `bind_groups` — its name
    // alone does not say which instance a pass means. Its instances live here,
    // keyed by (name, pipeline); `derived_names` records that the form exists
    // even when nothing binds it, so a reference can be told apart from a typo.
    derived_bind_groups: std.ArrayList(DerivedBindGroup) = .empty,
    derived_names: std.StringHashMapUnmanaged(void) = .empty,
    // A `:prune-unused` group a HOOK emitted whose entries all pruned away, at
    // a group index above everything its `:layout` pipeline reaches. Nothing
    // was created for it, and the pass that names it sets nothing at that slot
    // — the same rule the derived path applies through `DerivedBindGroup
    // .omitted`, reached here because a `(draw-graph …)` writes one group per
    // (stage, geometry) and a geometry may reach none of its stage's entries.
    omitted_groups: std.StringHashMapUnmanaged(void) = .empty,
    bind_group_layouts: IdTable(u16) = .{},
    pipeline_layouts: IdTable(u16) = .{},
    render_bundles: IdTable(u16) = .{},
    query_sets: IdTable(u16) = .{},
    passes: IdTable(u16) = .{},
    wasm_calls: IdTable(u16) = .{},
    // Keyed by URL rather than by declared name — that IS the dedup: several
    // `(wasm-call …)` forms sharing a url share one module id.
    wasm_modules: IdTable(u16) = .{},

    // ---- side tables: attributes of an already-registered resource ----
    // Pass name → render/compute, for the frame walk.
    pass_types: std.StringHashMapUnmanaged(PassType) = .empty,
    // Queue name → (reader, action node). The reader carries the tree (source OR
    // the lowered tree, for the pass-v1 per-pass uniform-write queues), so the
    // action is read from the tree it was emitted into.
    queue_actions: std.StringHashMapUnmanaged(FormRef) = .empty,
    /// `(step-group :name … :perform […])` by name, source and lowered. A group
    /// is expanded WHERE IT IS NAMED, so nothing here reaches the wire: a frame
    /// over groups emits the same ops as the frame written out by hand.
    /// `authored` is the depth-accounting provenance (§8.3): true when the
    /// author's document declares the NAME (a hand-written group, or a named
    /// `(pass-graph …)` / `(draw-graph …)` whose hook emits the group under
    /// the source's own name), false for a hook-invented continuation name
    /// (`x__caseN`) that exists only in the lowered tree.
    step_groups: std.StringHashMapUnmanaged(StepGroup) = .empty,
    /// The `__caseN` continuations of each `(select …)`, keyed by group name:
    /// which select lowered them and which case the group holds (1-based, by
    /// emission order — the hook emits one group per case, in case order).
    /// Read by `authorGroupName`, so a cycle/depth/arm-size refusal names what
    /// the author wrote ("select 'backdrop' case 2") instead of a continuation
    /// name that exists only in the lowered tree (§8.3), and by
    /// `warnUnreachableCases` for the same chain's advisory. Empty unless a
    /// select lowered.
    select_continuations: std.StringHashMapUnmanaged(SelectContinuation) = .empty,
    /// `(activate :name …)` by name, source forms only — a request never
    /// lowers. A request is not a step and reaches no wire: `emitFrameSteps`
    /// wraps each frame site of a pass it names in the request's guard.
    activations: std.StringHashMapUnmanaged(Activation) = .empty,
    /// Pass name → the requests that name it, in document order, one per
    /// DISTINCT condition (two requests with the same control and comparisons
    /// are one). The values index `activation_order`; the lists are gpa-owned.
    activation_chains: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    /// Every request in document order: what `activation_chains` indexes, and
    /// the order the alternatives of one pass site are tried in.
    activation_order: std.ArrayListUnmanaged(Activation) = .empty,
    // Call name → module id. Distinct from `wasm_modules` (url-keyed): this is
    // the per-call resolution of that dedup.
    wasm_call_module_ids: StringMapU16 = .empty,
    // Call name → source form node, re-read at frame time for :func/:returns/:args.
    wasm_call_forms: std.StringHashMapUnmanaged(NodeIndex) = .empty,
    // Static `(wasm-data …)` mesh generators: data name → {module id, func name id,
    // byte size}, consumed by a buffer's :size and :data.
    wasm_mesh_data: std.StringHashMapUnmanaged(WasmMeshData) = .empty,
    // Indexed-shape index data, keyed by shape name; consumed by `:index-of`.
    shape_index: std.StringHashMapUnmanaged(IndexData) = .empty,
    // Buffer id → index format (0=uint16, 1=uint32). Keyed by INSTANCE id, not
    // by base: pool members can carry different formats.
    buffer_index_formats: std.AutoHashMapUnmanaged(u16, u8) = .empty,

    // ---- shader-module state ----
    // Module name → the shipped WGSL and ONE reflection of it, built by
    // emitShaderModule. Decoupled from the validate_shaders-gated validateShader
    // (the golden/parity harness leaves validation off, but the uniform table
    // must still populate there), which is why the analysis is unconditional
    // while the checks that read it are not.
    shader_analysis: OwningStringMap(ModuleAnalysis, freeModuleAnalysis) = .{},
    // Per-shader reflected entry-point sets (populated by emitShaderModule when
    // validate_shaders is on). Drives the pipeline entry-point existence check.
    shader_entries: OwningStringMap(EntrySet, freeEntrySet) = .{},
    // Shader modules in EMIT order (source phase first, then lowered) — the
    // deterministic iteration index over `shader_analysis` for populateUniformTable
    // (StringHashMap order previously decided both table order and slot-collision
    // winners). Names borrow the same tree slices `shaders` keys do.
    shader_order: std.ArrayList(ShaderRef) = .empty,
    // CONST-04: every `(constant :name X :value V)` authored on a pipeline
    // stage, resolved and keyed by the MODULE the stage names. Collected before
    // any phase runs, because the override→const rewrite has to land before
    // wgslender validates the text that ships.
    //
    // A flat list scanned linearly, like `binds.module_pipelines`: a document
    // holds a handful of constants, and keeping it flat is what makes the
    // "two stages specialise one module differently" check a plain scan rather
    // than a nested map.
    module_constants: std.ArrayList(AuthoredConstant) = .empty,

    fn deinit(self: *Tables, gpa: Allocator) void {
        inline for (@typeInfo(Tables).@"struct".field_names) |field_name| {
            @field(self, field_name).deinit(gpa);
        }
    }
};

/// Where a step was declared, as a diagnostic spells it.
fn spanText(arena: Allocator, span: work.Span) error{OutOfMemory}![]const u8 {
    if (!span.known()) return "no recorded location";
    if (span.file.len == 0) return std.fmt.allocPrint(arena, "{d}:{d}", .{ span.line, span.col });
    return std.fmt.allocPrint(arena, "{s}:{d}:{d}", .{ span.file, span.line, span.col });
}

/// What one hazard means for the developer: the reader, the resource, why it
/// is left without a producer, and where the producer and the reader stand.
fn hazardText(arena: Allocator, h: work.skip.Hazard) error{OutOfMemory}![]const u8 {
    const producer = try std.fmt.allocPrint(arena, "'{s}' is declared at {s}", .{ h.producer.step, try spanText(arena, h.producer.origin) });
    var site: []const u8 = producer;
    if (h.consumer) |c| {
        const inside = try insideText(arena, c.path);
        site = if (sameSite(h.producer, c))
            // The step is its own reader: one site, said once.
            try std.fmt.allocPrint(arena, "{s} and runs at position {d} of frame '{s}' in :{s}", .{ producer, c.order, c.frame, @tagName(c.list) })
        else
            try std.fmt.allocPrint(arena, "{s}; '{s}' runs at position {d} of frame '{s}' in :{s}{s} and is declared at {s}", .{ producer, c.step, c.order, c.frame, @tagName(c.list), inside, try spanText(arena, c.origin) });
    }
    const withheld = try withheldText(arena, h.withheld);
    // An `unknown` row's notes ARE its sentence; any other kind's qualify it.
    const extra = if (h.kind == .unknown or h.notes.len == 0) "" else try std.fmt.allocPrint(arena, "; {s}", .{try std.mem.join(arena, "; ", h.notes)});
    const p = h.producer.step;
    const c = if (h.consumer) |c| c.step else "";
    const r = h.resource;
    const why = switch (h.kind) {
        .undefined => try std.fmt.allocPrint(arena, "'{s}' reads '{s}', which only '{s}' initialises before it, so on a frame that skips '{s}' that content is undefined", .{ c, r, p, p }),
        .stale => try std.fmt.allocPrint(arena, "'{s}' reads '{s}', which '{s}' updates, so on a frame that skips '{s}' it holds what an earlier frame left", .{ c, r, p, p }),
        .resolve => try std.fmt.allocPrint(arena, "'{s}' reads '{s}', the target '{s}' resolves into, so on a frame that skips '{s}' nothing wrote it", .{ c, r, p, p }),
        .indirect => try std.fmt.allocPrint(arena, "'{s}' takes its draw or dispatch arguments from '{s}', which '{s}' writes, so on a frame that skips '{s}' they are what an earlier frame left", .{ c, r, p, p }),
        .feedback => try std.fmt.allocPrint(arena, "'{s}' reads '{s}' before any step of the frame defines it — content from an earlier frame, which '{s}' updates later in every frame", .{ c, r, p }),
        .cycle => try std.fmt.allocPrint(arena, "'{s}' reads '{s}' and also produces what '{s}' reads: skipping one side of the loop leaves the other on stale input", .{ c, r, p }),
        .present => try std.fmt.allocPrint(arena, "the browser presents the canvas, and '{s}' is a pass that writes it: a current texture starts with no defined content", .{p}),
        .unknown => try std.mem.join(arena, "; ", h.notes),
    };
    return std.fmt.allocPrint(arena, "{s}{s}. {s}{s}", .{ why, extra, site, withheld });
}

/// Whether two sites are one: the same step at the same position of a frame.
fn sameSite(a: work.skip.Site, b: work.skip.Site) bool {
    return a.order == b.order and a.list == b.list and std.mem.eql(u8, a.step, b.step) and std.mem.eql(u8, a.frame, b.frame);
}

/// The groups a site sits inside, for a sentence that already has its comma.
fn insideText(arena: Allocator, path: []const []const u8) error{OutOfMemory}![]const u8 {
    if (path.len == 0) return "";
    return std.fmt.allocPrint(arena, ", inside {s}", .{try std.mem.join(arena, " → ", path)});
}

/// The producers that would have covered a reader, each made conditional by
/// another request: why a request safe alone is not safe beside the others.
fn withheldText(arena: Allocator, withheld: []const work.skip.Withheld) error{OutOfMemory}![]const u8 {
    if (withheld.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    for (withheld) |w| {
        try out.print(arena, "; '{s}' would still define it, but request '{s}' makes that pass conditional too", .{ w.producer, w.request });
    }
    return out.items;
}

/// One declared `(control :name … :default …)` (plan frame-program §4.1).
/// `name`/`ref` borrow the tree (like every name the emitter holds); the
/// default is the f32 the wire carries, already checked finite.
const ControlDecl = struct {
    name: []const u8,
    default: f32,
    /// The author's form, for a located diagnostic at the reflection join
    /// (the name-collision check runs long after collection).
    ref: FormRef,
};

/// A (name, pooled-resource-name) pair — the §5 advisory's join rows. `owner`
/// is a bind-group name in `group_pool_refs` and a pass name in
/// `pass_pool_refs`, so one shape serves both lists.
const NamePair = struct { owner: []const u8, res: []const u8 };

/// A pooled resource referenced inside one guarded arm: the resource name,
/// the group whose guard makes it conditional, and that group's form for the
/// warning's squiggle.
const GuardPoolRef = struct { res: []const u8, group: []const u8, ref: FormRef };

/// A collected `(step-group …)`: where it lives, and whether expanding it is
/// an AUTHORED nesting level (see `Tables.step_groups`).
const StepGroup = struct { ref: FormRef, authored: bool };

/// A collected `(activate …)`: the host's request that makes the passes in its
/// `:perform` conditional. `name` borrows the tree, like every name here; the
/// form is the source one, and its own `:when` and comparison keys are the
/// guard (`emitGuard` reads them exactly as it reads a step-group's).
const Activation = struct { name: []const u8, ref: FormRef };

/// Distinct requests one pass may be named by. Each is an alternative tried at
/// the pass's site, and each adds an `exec_if` and (but for the last) an
/// `exec_skip` around one `exec_pass`; sixteen is far past any set of looks a
/// control selects, and keeps a site's guard chain readable in a trace.
const MAX_ACTIVATION_ALTERNATIVES: usize = 16;

/// One `x__caseN` continuation of a `(select …)`, for §8.3 diagnostics: the
/// select's own name and the 1-based case the group holds. Both come from the
/// lowering provenance — the source form the table's build walks IS the
/// `(select …)`, so `select` is its `:name` and `case_no` counts the groups
/// the hook emitted for it, in order.
const SelectContinuation = struct { select: []const u8, case_no: usize };

/// Stores its own allocator; `deinit()` takes none. Every emitter helper that
/// allocates therefore reads `self.gpa` rather than taking a parameter.
pub const Emitter = struct {
    /// `ValidationError` is raised by the `validate_shaders` emit-time diagnostics
    /// (bad WGSL, missing pipeline entry point); `EmitError` covers the semantic
    /// emit-time checks (buffer too small for its mapped data, undersized uniform)
    /// and structural resolution failures. Both are a subset of `Compiler.Error`.
    pub const Error = error{ OutOfMemory, EmitError, ValidationError };

    /// One file the wanted-files pre-pass could not read, with the error that read
    /// returned. `err` is never `OutOfMemory`: that aborts the pre-pass.
    const UnreadableFile = struct {
        path: []const u8,
        err: file_resolver.ReadError,
    };

    gpa: Allocator,
    result: *const Host.HostResult,
    schema: Schema.Schema,
    builder: format.Builder,

    // File-IO context for `(pass … :file …)` WASM embedding (null → no IO, e.g. the
    // freestanding wasm compiler; the data buffer is then a compile error). Mirrors
    // the legacy emitter's `options.base_dir` / `options.io`.
    base_dir: ?[]const u8 = null,
    io: ?std.Io = null,
    // The seam every `:file` key reads through (`file_resolver.zig`). A caller
    // may inject one — the in-browser compiler injects a `TableResolver` over
    // bytes JavaScript handed in, which is how a `:file` works with no
    // filesystem at all. Null falls back to a `FilesystemResolver` built per
    // read from `base_dir`/`io` above, which is the CLI and every harness.
    resolver: ?file_resolver.FileResolver = null,
    // Every path this document names, deduplicated, in document order. Held
    // only to deduplicate the pre-pass: the slices borrow the tree and die with
    // this Emitter.
    wanted_files: std.ArrayList([]const u8) = .empty,
    /// Paths `wanted_files` could not read, each with the error its read
    /// returned. Borrowed tree slices, appended once per deduplicated path.
    /// VGPU-09's one-time upload check reads this list instead of opening every
    /// asset a second time, and reports the reason that read gave.
    unreadable_files: std.ArrayList(UnreadableFile) = .empty,

    // ---- VGPU-09 one-time `:init` -----------------------------------------
    // The frame's :init list, expanded through named groups and validated,
    // keyed by frame name. Filled before any opcode is emitted.
    once_init_leaves: std.StringHashMapUnmanaged([]OnceInitLeaf) = .empty,
    /// A queue's generated one-shot compute-pass name (`<queue>__once`), owned
    /// by `once_init_names` so the pass table may key on it.
    once_init_generated: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Queue name → synthetic once-pass id, assigned in `prepareOnceInitPasses`.
    once_init_queue_passes: std.StringHashMapUnmanaged(u16) = .empty,
    /// Backing for the generated names above; freed together in `deinit`.
    once_init_names: std.ArrayList([]u8) = .empty,
    /// True while a queue's actions are emitted into its synthetic once-pass:
    /// an init write must not be flagged `frame_written` (VGPU-09 task 8 owns
    /// the host-write half; the flag itself is wrong here either way).
    once_init_emitting: bool = false,
    once_init_prepared: bool = false,
    // Optional caller-owned sink for the paths the host could not supply
    // (`file_resolver.Needs`). Filled by `collectWantedFiles` BEFORE the walk,
    // because the walk aborts at the first unreadable file: without the pre-pass
    // a compile could only ever report one missing asset, and `cubemap.sjon`
    // (six images) would need six rounds to be told about all of them. It
    // copies its paths, so it outlives this Emitter and the tree. Nothing here
    // diagnoses — `unreadableFile` still owns the refusal, at the form that
    // named the file.
    needs: ?*file_resolver.Needs = null,
    // Optional caller-owned list of every file this compile actually read, by
    // resolved path and kind. Recorded at `readFile` (WGSL/data) and by
    // `document_import` (imports), so a path appears only when its bytes were
    // handed over. Null on every caller that does not ask; the CLI's
    // `validate --json` supplies one.
    dependencies: ?*file_resolver.DependencyList = null,
    // Optional caller-owned list of every file this compile TRIED to read and
    // could not — the half `dependencies` leaves out, so a host can watch a
    // missing file and recover when it appears. Recorded where the read's
    // error becomes a diagnostic (`unreadableFile`), never by a second probe.
    // Null on every caller that does not ask; the CLI's `--manifest` supplies one.
    unresolved: ?*file_resolver.UnresolvedList = null,
    // Optional caller-owned list of WGSL `enable` features named by the
    // assembled shader modules this payload carries. Filled per module below,
    // deduplicated; null (all other callers) pays nothing.
    features: ?*FeatureList = null,
    // The work description's record of what the walk bound (`work.zig`):
    // every bind-group instance's final entry list, and every `set_bind_group`
    // a pass or bundle issued. Written only under `record_work`.
    record_work: bool = false,
    work_log: work.Log = .{},
    /// Scratch of `emitFrameSteps`: the `exec_skip`s already emitted for the
    /// alternatives of the activation chain being walked. Each jumps to the end
    /// of the chain, a position known only when its last alternative ends, so
    /// they are patched together there and the list is cut back to empty. A
    /// chain holds one pass step and nothing nested, so one chain is open at a
    /// time. Empty between frame lists.
    activation_skips: std.ArrayListUnmanaged(usize) = .empty,
    // Optional caller-owned set of the selection facts this walk observed
    // (VGPU-02 R63). A fact selects a capability sub-class that owns no opcode
    // of its own — the 20-byte frame-inputs write, an omitted-`:size` dynamic
    // texture write, a second `(frame …)`. Recorded beside the opcode set, so
    // `validate --target` can reach those rows; null (all other callers) pays
    // nothing and changes no byte.
    selection_facts: ?*types.SelectionFactSet = null,
    // Every `(wgsl …)` fragment in the document, collected before the walk.
    // Fragments are not GPU objects and have no phase: they exist to be
    // assembled into the modules that import them.
    frags: fragments.Table = .{},
    // `(wgsl … :package …)` forms, collected in the first pass and expanded in
    // the second, after every document-authored fragment name is known (so a
    // synthetic package name can never collide with one).
    package_forms: std.ArrayList(FormRef) = .empty,
    // Instances, content digests and prepared entry names for this compile.
    // Entries added to `frags` borrow this registry's bytes.
    package_registry: packages.Registry = .{},
    // The `(wgsl …)` form each table entry came from, index-aligned with
    // `frags.items`. The whole-graph cycle pass reports at the closing
    // fragment's own `:imports` entry, so it needs the Reader and node that
    // own that span — not a root's.
    frag_forms: std.ArrayList(FormRef) = .empty,
    // Owned backing for the `:imports`/`:requires` name slices the fragment
    // table and the roots point at. One list rather than per-fragment
    // ownership: the slices outlive individual reads and are freed together.
    frag_lists: std.ArrayList([][]const u8) = .empty,
    // The module currently being validated, when it was assembled from
    // fragments. `reportShaderError` reads it to map an assembled line back to
    // the form that wrote it (R8). Null for a root with no imports, which is
    // every document that predates the preprocessor.
    assembling: ?*const fragments.Assembled = null,
    // Advisories already attributed to a fragment this compile, so one
    // fragment's finding is reported once and not once per importing root.
    // `reportShaderError`'s `Fragment.reported` bit cannot serve: it is one bit
    // per fragment, and a fragment can carry several distinct advisories, where
    // it carries at most one reported error. Bounded and non-growing — past the
    // cap dedup simply stops and `Diag`'s own 64-entry cap takes over.
    advisories: [MAX_ADVISORY_KEYS]AdvisoryKey = undefined,
    advisory_count: u32 = 0,

    // Strict-validation toggle (the CLI `validate` command + the in-browser
    // compiler set it; the parity/golden harnesses leave it false). Gates the
    // emit-time diagnostics — WGSL semantic validation + entry-point reflection
    // (shaders), buffer-size-vs-mapped-data, and undersized-uniform — so the
    // default compile path stays lenient and parity-/golden-stable.
    validate_shaders: bool = false,
    // Advisory WGSL lint (wgslender's `@wgslender/recommended` pack), on top of
    // the validation `validate_shaders` already does. Separate toggle because it
    // is strictly MORE than validation and costs more: `lint` drives DCE and one
    // read-only walk per enabled rule. Only `pngine validate` — where a human is
    // explicitly asking for a report — turns it on; compile/render/golden paths
    // must not pay for it.
    //
    // It is also the only path that surfaces wgslender's WARNING-severity
    // validator diagnostics (uniformity E0700–E0703 and friends), which
    // `validateShader` otherwise drops. That, too, is gated: several Emitter
    // tests assert exact `warningCount(&diag)` values on the default path.
    //
    // Findings are ALWAYS advisory — they warn and never set `shader_error_count`,
    // so lint can never fail a compile. (Implies `validate_shaders`.)
    lint_shaders: bool = false,
    // WGSL minification (`compile --minify`, `render --minify`). Strictly
    // INDEPENDENT of `validate_shaders`: the author's text is what gets
    // validated, the minified text is what gets shipped, stashed and reflected
    // (see `emitShaderModule`). Off by default — the golden/parity traces hash
    // shader code (`code=len=N fnv=…`), so every trace would move the day this
    // defaulted on.
    minify_shaders: bool = false,
    // Compute-workgroup limits fed to checkWorkgroupSize — WebGPU defaults until a
    // top-level (limits …) form raises them (collectDeviceLimits). (Arc-3 §5.3b)
    wg_limits: WgLimits = .{},
    // F5 collect-across-forms: how many shader modules failed WGSL validation this
    // walk. `validateShader` bumps it (and stops halting mid-walk) so every broken
    // module reports; `run()` raises `ValidationError` once the whole shader-module
    // phase is emitted — before any pipeline phase runs against a broken module.
    shader_error_count: u32 = 0,
    // Optional domain-labeled diagnostic sink (set by the caller after `init`,
    // before `run`). The WGSL/entry-point checks report into it so the editor
    // panel reads "WGSL error in shader 'X'…" instead of "SJON validation failed".
    // Null on the golden/parity paths.
    diag: ?*Diag = null,
    // User source, set by the Compiler after init() (empty on the golden/parity
    // path). `locate` maps a source-tree span into a 1-based user (line, col) for a
    // squiggle. F9: the tree parses `source` at offset 0 (the schema is preloaded,
    // not prepended), so spans are already document-local — no prefix to subtract.
    user_source: []const u8 = "",
    // 05: the composition `user_source` is, when this document imported
    // anything. `locate` needs it because a span is an offset into the WHOLE
    // composition and the author wants the line in the file they wrote. Null
    // for every document that does not import, which is the fast path.
    composed: ?*const document_import.Composed = null,

    src: Reader,
    low: Reader,
    has_low: bool,

    forms: std.ArrayList(FormRef) = .empty,
    env_bindings: std.ArrayList(Env.Binding) = .empty,
    env: Env = .{},

    /// Every name→id registry and side table, with its teardown. See `Tables`.
    tables: Tables = .{},
    /// The (group, binding) cross-validation state. See `BindJoin`.
    binds: BindJoin = .{},
    /// VGPU-08 Slice B — the `:auto-uniforms` plans, built once after the
    /// buffer phase and read by the bind-group phases. Owns the synthesized
    /// buffer names and each group's slot list.
    auto_plans: AutoUniformPlans = .{},
    /// VGPU-05 Task 1: the compile-time uniform identity table. Built in
    /// `populateUniformTable` (always — its ambiguities replace the old
    /// first-owner warning); ownership moves to `Compiler.CompileInfo` when
    /// the caller asks for it, otherwise `deinit` frees it here.
    identity_table: identity.Table = .{},
    /// VGPU-06 Task 3: reflected binding trees for the additive host-only
    /// layout block. Built in the same `populateUniformTable` walk as the
    /// identity table; `format.Builder.finalize` serializes the list after
    /// the identity block. The arena and node slices live until `deinit`.
    layout_builder: layout_wire.Builder,

    /// The one id space with no registry: nothing looks a frame up by name, so
    /// there is no map to pair this counter with and nothing for `Tables` to own.
    next_frame_id: u16 = 0,
    /// Buffer BASE ids the frames' own queue ops write every draw — a
    /// `(write-buffer …)` target, a copy or query-resolve destination reached
    /// from a `:before`/`:perform` step. Never an `:init` seed, which runs once
    /// per loaded payload. Read by `populateBufferNames` into the block's
    /// `frame_written` flag (docs/plans/public-write-buffer.md D7): a host
    /// write to such a buffer lands first and is clobbered every frame, so the
    /// runtime refuses it and says to use a dedicated buffer.
    frame_written: std.AutoHashMapUnmanaged(u16, void) = .empty,
    /// Texture BASE ids the frames' own queue ops write every draw — the
    /// texture-id counterpart of `frame_written` (D14's name block bit 0 in
    /// plan 04). A `(write-texture …)` reached from a frame step marks its
    /// destination here; an `:init` seed cannot reach this path (frame `:init`
    /// names one-shot passes only), so an init-like write never marks.
    ///
    /// A SEPARATE map, deliberately: texture and buffer ids are different
    /// spaces, and reusing the buffer map would let a texture id mark an
    /// unrelated buffer frame-written.
    frame_written_textures: std.AutoHashMapUnmanaged(u16, void) = .empty,
    /// Successful `(write-texture …)` resolutions in inline order. The
    /// normalized destination/data ids and `WriteLayout` are what Task 3a's
    /// PNGB writer consumes; holding them here also gives Task 2's unit tests a
    /// read view while no opcode exists yet.
    write_texture_writes: std.ArrayList(ResolvedWriteTexture) = .empty,
    /// The subresource texture→texture copies the frame walk normalized, in
    /// inline order. The PNGB 0x80 writer consumes this same record.
    subresource_copies: std.ArrayList(ResolvedSubresourceCopy) = .empty,
    /// The document's `(control …)` declarations in document order — which IS
    /// slot order (slot 1 = first, plan §4.1). Collected by `collectControls`
    /// before any phase runs; the `define_control` ops are emitted there, at
    /// the head of the resource-creation region, so every entry path that
    /// walks that region (both executors, `executeFrameByName`) sees them.
    controls: std.ArrayList(ControlDecl) = .empty,
    /// Buffer BASE id → the `(write-buffer :data control-inputs)` form that
    /// paired it with the controls, filled by the frame walks. Read at the
    /// uniform-table join: a struct bound to one of these buffers is the
    /// controls' own struct — its members are NOT plain uniforms (the
    /// unconditional skip, plan §4.4), and under shader validation it is
    /// checked member-by-member against the declarations, with the squiggle
    /// on the write that created the pairing.
    control_buffers: std.AutoHashMapUnmanaged(u16, FormRef) = .empty,
    /// §5's history advisory — the "pooled resource inside a guarded arm and
    /// outside it" shape. Filled by the frame walks (`emitFrameSteps` and the
    /// queue emitters it calls through `frame_arm`), joined once at the end of
    /// `run()` by `warnGuardedPoolHistory`. Flat name pairs, scanned linearly:
    /// a document holds a handful of each, and the join runs once.
    ///
    /// "Used" is binding-based: a pooled buffer/texture an arm's PASS binds
    /// (a storage write, a feedback read — whichever side of the pool the
    /// shader touches is a run-time fact the compiler cannot see), plus a
    /// pooled queue-write destination inside the arm. The outside side is a
    /// pass an unconditional step runs, or an unconditional copy source.
    guard_arm_refs: std.ArrayList(GuardPoolRef) = .empty,
    /// Pooled resources referenced OUTSIDE every guarded arm (names).
    guard_outside_refs: std.ArrayList([]const u8) = .empty,
    /// (bind-group name, pooled resource name), recorded at bind-group
    /// emission — shared by the authored and derived paths — and joined at
    /// pass emission into `pass_pool_refs`.
    group_pool_refs: std.ArrayList(NamePair) = .empty,
    /// (pass name, pooled resource name), recorded when a pass binds its
    /// groups; read by the frame walk.
    pass_pool_refs: std.ArrayList(NamePair) = .empty,
    /// The innermost guarded arm the frame walk is currently expanding a step
    /// in (`null` outside every arm). The queue emitters read it to classify
    /// their pooled destinations without each taking the stack as a parameter.
    frame_arm: ?[]const u8 = null,
    /// Bytes the shape generators have produced for this document so far —
    /// held to `MAX_GENERATED_BYTES` (below). `DataSection.add` dedupes
    /// IDENTICAL blobs, which LEAK-11 D counted on as the bound; distinct
    /// `:format` vectors (6 attributes, up to 8 slots, repeats allowed) defeat
    /// it — twelve `(dragon :format …)` forms with different vectors, 1.7 KB of
    /// source, made an 8.5 MB payload, and the editor's 256 KiB source admits
    /// ~1,800 such forms. A budget over what is generated, not over what is
    /// kept, is the bound the dedupe cannot be.
    generated_bytes: u64 = 0,

    /// Every WGSL `enable` feature name one payload's shader modules use.
    ///
    /// Owned strings: the assembled text is freed with the module, and the
    /// requirements envelope outlives the compile. Deduplicated, insertion
    /// ordered. Bounded by the source's own text — WGSL admits a handful.
    pub const FeatureList = struct {
        pub const empty: FeatureList = .{};

        items: std.ArrayListUnmanaged([]u8) = .empty,

        pub fn add(self: *FeatureList, gpa: Allocator, name: []const u8) error{OutOfMemory}!void {
            std.debug.assert(name.len > 0);
            for (self.items.items) |f| {
                if (std.mem.eql(u8, f, name)) return;
            }
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try self.items.append(gpa, owned);
        }

        pub fn deinit(self: *FeatureList, gpa: Allocator) void {
            for (self.items.items) |f| gpa.free(f);
            self.items.deinit(gpa);
            self.* = .empty;
        }
    };

    /// How the Emitter reaches the outside world. A struct rather than four
    /// positional arguments because this list grows: `resolver` is the third
    /// thing to be threaded through the same eleven call sites, and there will
    /// be a fourth.
    pub const Config = struct {
        base_dir: ?[]const u8 = null,
        io: ?std.Io = null,
        resolver: ?file_resolver.FileResolver = null,
        /// Where "the host could not supply these files" is reported. See the
        /// `needs` field.
        needs: ?*file_resolver.Needs = null,
        /// Optional requirement-recording sinks. See the fields of the same
        /// names; null on every caller that does not ask.
        dependencies: ?*file_resolver.DependencyList = null,
        unresolved: ?*file_resolver.UnresolvedList = null,
        features: ?*FeatureList = null,
        selection_facts: ?*types.SelectionFactSet = null,
        validate_shaders: bool = false,
        /// Record what the walk binds, for the work description (`work.zig`).
        /// Off on every caller that does not ask, so it allocates nothing.
        record_work: bool = false,
    };

    pub fn init(gpa: Allocator, result: *const Host.HostResult, cfg: Config) Emitter {
        const src_reader = Reader.init(&result.tree, &result.materialized_defaults);
        var low_reader = src_reader;
        var has_low = false;
        if (result.lowered_tree) |*lt| {
            low_reader = Reader.init(lt, &values.empty_overlay);
            has_low = true;
        }
        return .{
            .gpa = gpa,
            .result = result,
            .base_dir = cfg.base_dir,
            .io = cfg.io,
            .resolver = cfg.resolver,
            .needs = cfg.needs,
            .dependencies = cfg.dependencies,
            .unresolved = cfg.unresolved,
            .features = cfg.features,
            .selection_facts = cfg.selection_facts,
            .validate_shaders = cfg.validate_shaders,
            .record_work = cfg.record_work,
            // PNGine author-position expressions (sizes, counts, dispatch) use
            // only the `core` plugin's arithmetic (`* / + ceil floor …`).
            // `HostResult.schema` deliberately omits core (it lives only in the
            // host's internal eval schema), so build a core-only schema here for
            // `Expr.eval`. Symbols resolve through the `#define` env, not the
            // schema, so core-only is sufficient.
            .schema = Schema.Schema.init(&.{sjon.plugins.core.plugin}),
            .builder = format.Builder.init(),
            .layout_builder = layout_wire.Builder.init(gpa),
            .src = src_reader,
            .low = low_reader,
            .has_low = has_low,
        };
    }

    /// Four group teardowns, each a comptime field loop, in place of the 40 lines
    /// this used to be. The list that remains is a list of *categories* — walk
    /// state, id state, join state — which changes about once a year; the list
    /// that grew every time a resource kind was added is gone.
    pub fn deinit(self: *Emitter) void {
        self.builder.deinit(self.gpa);
        self.forms.deinit(self.gpa);
        self.wanted_files.deinit(self.gpa);
        self.unreadable_files.deinit(self.gpa);
        var leaf_it = self.once_init_leaves.valueIterator();
        while (leaf_it.next()) |leaves| self.gpa.free(leaves.*);
        self.once_init_leaves.deinit(self.gpa);
        self.once_init_generated.deinit(self.gpa);
        self.once_init_queue_passes.deinit(self.gpa);
        for (self.once_init_names.items) |n| self.gpa.free(n);
        self.once_init_names.deinit(self.gpa);
        self.frags.deinit(self.gpa);
        self.package_forms.deinit(self.gpa);
        self.package_registry.deinit(self.gpa);
        self.frag_forms.deinit(self.gpa);
        for (self.frag_lists.items) |l| self.gpa.free(l);
        self.frag_lists.deinit(self.gpa);
        self.env_bindings.deinit(self.gpa);
        // `Tables.deinit` frees each map, not what a map's values own: the
        // activation chains' lists go first, while the map can still be read.
        var chains = self.tables.activation_chains.iterator();
        while (chains.next()) |entry| entry.value_ptr.deinit(self.gpa);
        self.tables.deinit(self.gpa);
        self.binds.deinit(self.gpa);
        self.auto_plans.deinit(self.gpa);
        self.identity_table.deinit();
        self.layout_builder.deinit();
        self.frame_written.deinit(self.gpa);
        self.frame_written_textures.deinit(self.gpa);
        self.write_texture_writes.deinit(self.gpa);
        self.subresource_copies.deinit(self.gpa);
        self.controls.deinit(self.gpa);
        self.control_buffers.deinit(self.gpa);
        self.guard_arm_refs.deinit(self.gpa);
        self.guard_outside_refs.deinit(self.gpa);
        self.group_pool_refs.deinit(self.gpa);
        self.pass_pool_refs.deinit(self.gpa);
        self.work_log.deinit(self.gpa);
        self.activation_skips.deinit(self.gpa);
        self.* = undefined;
    }

    /// Convenience: build an emitter, run the walk, and finalize to PNGB bytes.
    /// `base_dir`/`io` enable `(pass … :file …)` WASM file embedding (null → disabled).
    ///
    /// Caller owns the returned bytecode.
    pub fn emit(gpa: Allocator, result: *const Host.HostResult, cfg: Config) Error![]u8 {
        var em = init(gpa, result, cfg);
        defer em.deinit();
        try em.run();
        return em.builder.finalize(gpa) catch error.OutOfMemory;
    }

    /// One head→emitter mapping. `run()` walks the source forms phase-by-phase
    /// in `phases` order; `emitLowered()` dispatches each lowered-tree form's
    /// head through the SAME table — so the source walk and the lowered walk
    /// cannot drift. (Pre-2.3 the lowered walk kept its own hand-list `if/else`
    /// chain that omitted `image-bitmap`/`wasm-call`, so a hook emitting those
    /// heads was silently dropped.)
    const Phase = struct {
        head: []const u8,
        emit: *const fn (*Emitter, *const Reader, NodeIndex) Error!void,
    };

    /// The single, frozen phase order. The golden MockGPU traces
    /// (`tests/zig/golden/*.trace`, test-sjon-golden) pin the create-call
    /// sequence position-by-position, so reordering a phase shifts a digest.
    /// Each placement also satisfies a real dependency (a resource must exist
    /// before the descriptor that references it) — noted per phase.
    ///
    /// `collectQueues()` + `emitLowered()` interpose at `phases_split` (the
    /// first pass phase): phases before it emit source resources ahead of the
    /// lowered `(init …)`/`(pass …)` outputs; phases after it emit source passes/frames
    /// behind them.
    const phases = [_]Phase{
        .{ .head = "data", .emit = emitData },
        // Image bitmaps land right after data and before shaders: they read the
        // blob `(data …)` ids the data phase just registered.
        .{ .head = "image-bitmap", .emit = emitImageBitmap },
        // `(wasm-call …)` modules: init_wasm_module up front (deduped by path), so it is
        // the first create-call. The call + buffer write happen later, at frame
        // time (a write-buffer :data naming a wasm-call).
        .{ .head = "wasm-call", .emit = emitWasmCallModule },
        .{ .head = "shader-module", .emit = emitShaderModule },
        .{ .head = "buffer", .emit = emitBuffer },
        // Textures land after buffers and before pipelines; samplers follow
        // textures and precede pipelines (pipelines/bind-groups reference them).
        .{ .head = "texture", .emit = emitTexture },
        .{ .head = "sampler", .emit = emitSampler },
        // Explicit texture views land after textures (their source) and before
        // bind-groups (which bind them). No existing fixture authors one, so this
        // phase emits nothing for them → the golden create-call sequence is
        // unchanged and the traces stay byte-identical.
        .{ .head = "texture-view", .emit = emitTextureView },
        // Query sets (timestamp/occlusion) land after samplers and before
        // bind-group-layouts.
        .{ .head = "query-set", .emit = emitQuerySet },
        // Explicit bind-group-layouts (uniform_access) land after samplers and
        // before pipelines (a pipeline layout references them).
        .{ .head = "bind-group-layout", .emit = emitBindGroupLayout },
        // Explicit pipeline-layouts land after bind-group-layouts (which they
        // compose) and before pipelines (which reference them via :layout).
        .{ .head = "pipeline-layout", .emit = emitPipelineLayout },
        .{ .head = "render-pipeline", .emit = emitRenderPipeline },
        .{ .head = "compute-pipeline", .emit = emitComputePipeline },
        .{ .head = "bind-group", .emit = emitBindGroup },
        // Pre-recorded render bundles land after bind-groups and before the
        // lowered sugar. A bundle's descriptor references pipeline / vertex
        // buffers / bind groups already emitted above.
        .{ .head = "render-bundle", .emit = emitRenderBundle },
        // ── phases_split: collectQueues() + emitLowered() run here ──
        .{ .head = "render-pass", .emit = emitRenderPass },
        .{ .head = "compute-pass", .emit = emitComputePass },
        .{ .head = "frame", .emit = emitFrame },
    };

    /// Count of pre-lowered phases, derived from the table so it can't drift:
    /// the split is exactly where the pass phases begin (`render-pass`).
    /// `phases[0..phases_split]` emit source resources before the lowered
    /// outputs; `phases[phases_split..]` (passes + frame) after them.
    const phases_split = blk: {
        for (phases, 0..) |ph, i| {
            if (std.mem.eql(u8, ph.head, "render-pass")) break :blk i;
        }
        @compileError("phases table must contain a 'render-pass' phase");
    };

    /// Populate `self.builder` by walking the forest. The caller finalizes.
    pub fn run(self: *Emitter) Error!void {
        try self.collectForms();
        // Audit 09 C3: a slot-only form at the root is refused before anything
        // else — SJON has no root restriction, and a stray one used to be
        // skipped by the head-keyed phase walk below.
        try self.checkDocumentForms();
        // …and an `(import …)` that survived composition, which would otherwise
        // emit nothing and take the whole imported document with it.
        try self.checkImportsComposed();
        // R10's opinion half, before anything reads a name: one namespace across
        // every named form, and the builtin symbols are reserved. Neither is a
        // check SJON can make (see the function's doc comment), and both must
        // run before `buildEnv` so a shadowed `(define …)` is reported as a
        // collision rather than silently winning the env.
        try self.checkNameNamespace();
        try self.buildEnv();
        // The `(control …)` declarations, beside the `define` collector (their
        // defaults are `real`s that may name a define) and before any phase:
        // the define_control ops are the head of the resource-creation region.
        try self.collectControls();
        // Before any phase: fold the optional (limits …) form into the builder's
        // device-limits table and capture the compute-workgroup limits so the
        // compute-phase workgroup-size check sees the AUTHORED caps. (§5.3b)
        try self.collectDeviceLimits();
        // …and the optional (canvas …) form into the header flag. (spec/04)
        try self.collectCanvasConfig();
        // CONST-04: and every `(constant …)`, which the shader-module phase
        // needs BEFORE it validates — the rewrite has to be in the text
        // wgslender sees. Needs `buildEnv` above (a value may be an expression
        // over `(define …)`).
        try self.collectConstants();
        // Every path the document names, resolved once. Reports nothing — it
        // exists so a caller learns about ALL the files it must supply from one
        // compile, since everything below stops at the first one it cannot read.
        //
        // FIRST, ahead of `collectFragments`: a `(wgsl :file …)` is READ down
        // there, so a browser host that had not guessed the path got the
        // refusal with an empty `needs` and no way to learn what to supply.
        // This pass reads nothing itself — it walks the schema's file keys over
        // the tree — so it is free to run before anything opens a file.
        try self.collectWantedFiles();
        // …then the container whose hook did not run, which would otherwise
        // emit nothing and say nothing. AFTER `collectWantedFiles` for the
        // reason that pass exists: a host with no filesystem must still learn
        // every file the document names, from a compile that then refuses.
        try self.checkContainersLowered();
        // …and every `(wgsl …)` fragment, which the shader-module phase needs
        // BEFORE it reads a root's text: an assembled module is the fragments'
        // text and then the root's, and that whole text is what gets math
        // constants substituted, specialised, validated, minified and shipped.
        try self.collectFragments();
        // …and, before any root assembles, the whole DECLARED graph walked
        // once. A cycle a root reaches is still assembly's refusal, at that
        // root's `:imports`; this catches the cycle no root can see, which
        // used to validate and compile cleanly (VGPU-11's reproduced defect).
        // Unconditional: not a lint rule and not gated by `validate_shaders`.
        try self.checkFragmentCycles();
        // …and, under `validate`, each fragment's `:requires` checked against
        // the names it actually leaves unresolved (R11). BEFORE any root
        // assembles, because the check assembles each fragment as if it were
        // one and must leave no `imported` bit behind.
        try self.checkRequiresSignatures();

        // The two name tables the frame walk reads are collected HERE, before
        // any phase, so VGPU-09's one-time `:init` validation can run before
        // the first opcode is written. Neither collector consumes emitted ids:
        // a queue/group is stored as its FORM node, and the lowered tree is
        // already complete at validation time. The frame walk still reads the
        // same tables; only the point of collection moved earlier.
        try self.collectQueues();
        try self.collectStepGroups();
        try self.collectActivations();
        // The one-time slot is validated as a whole (all frames, including the
        // lowered ones) before emission: every refusal is reported with no
        // opcode written, and the emission below only replays the flattened,
        // already-checked list.
        try self.validateOnceInit();

        // User (source) resources first. `self.forms` holds source forms only,
        // so each phase naturally emits user resources. The pre-split phases run
        // ahead of the lowered `(init …)`/`(pass …)` outputs (see `phases`).
        inline for (phases[0..phases_split]) |ph| {
            try self.emitPhase(ph.head, ph.emit);
            // F5: the shader-module phase collects EVERY broken module's WGSL error
            // (validateShader no longer halts mid-walk); halt here, once the phase
            // is complete, before buffers/pipelines run any check against a broken
            // (unreflected) module. Comptime-selected — a no-op on other phases.
            if (comptime std.mem.eql(u8, ph.head, "shader-module")) {
                if (self.shader_error_count > 0) return error.ValidationError;
            }
            // VGPU-08 Slice B: `:auto-uniforms` buffers are ordinary buffers,
            // so they are emitted HERE — after the last authored `(buffer …)`
            // (a synthesized name can then be checked for collision, and the
            // buffer's id/position matches its hand-written twin) and before
            // the first descriptor that binds them.
            if (comptime std.mem.eql(u8, ph.head, "buffer")) {
                try self.planAndEmitAutoUniforms();
            }
            // The bind-group phase is next, and a layout-less group derives one
            // instance per pipeline that binds it — a fact written on the pass
            // and bundle forms, which emit later. Read it off them now, once
            // both pipeline phases have assigned the ids it resolves to.
            if (comptime std.mem.eql(u8, ph.head, "compute-pipeline")) {
                try self.collectGroupBinders();
            }
        }

        // Then the lowering-hook outputs (`(init …)`, `(pass …)`) as a unit, walked in
        // emitted order — the sugar emits resources interleaved (not grouped by
        // type), so the golden traces' strict call-type sequence only matches if
        // the lowered walk preserves emission order. For `(init …)` this lands the
        // synthesized compute-pipeline + bind-group + compute-pass-define here;
        // for `(pass …)` it lands the whole per-pass resource set + the auto-frame.
        // Queues and step groups were collected before the phases above (the
        // one-time `:init` validation reads them); emitLowered emits the
        // lowered resources, and the pass-v1 auto-frame resolves its
        // per-pass uniform-write queues against the same tables.
        try self.emitLowered();
        // F5: the `(init …)`/`(pass …)` sugar emits its own shader modules interleaved with
        // pipelines here; a broken lowered module records into the same counter, so
        // halt before the post-split pass/frame phases. (A broken SOURCE module
        // already returned above, never reaching emitLowered — no double count.)
        if (self.shader_error_count > 0) return error.ValidationError;

        // R6, advisory: every root has been walked by now, so a fragment with
        // its `imported` bit still clear is one nothing uses.
        self.warnUnimportedFragments();

        // Post-split phases: source passes + frames, behind the lowered outputs.
        // The activation requests are judged once every pass is defined and
        // before the first frame is written: their verdict decides how each
        // frame site of a requested pass is emitted, and an unsafe request is
        // a refusal with no artifact.
        inline for (phases[phases_split..]) |ph| {
            if (comptime std.mem.eql(u8, ph.head, "frame")) try self.checkActivationSafety();
            try self.emitPhase(ph.head, ph.emit);
        }
        // …then the lowered frames, which `emitLowered` deferred to here so a
        // `(pass-graph :before […])` step can name a SOURCE pass — the phases
        // just above are what put those names in `tables.passes`.
        try self.emitLoweredFrames();

        // §5's history advisory, after every frame walk: pooled resources the
        // guards made conditional that an unconditional step also touches.
        self.warnGuardedPoolHistory();

        // §4.3's unreachable-case advisory, over the lowered select chains the
        // frame walks just expanded (and would have run).
        self.warnUnreachableCases();

        // Uniform-table reflection runs LAST: every buffer + bind group (source
        // AND lowered `(pass …)`/`(init …)`) has populated `uniform_bindings` by now, and
        // every shader's WGSL is stashed. Joins reflected uniform/storage bindings
        // to their buffers → runtime setUniform(name, …), `--types` .d.ts, and the
        // worker's "Parsed N uniform fields" log all light up from this one pass.
        try self.populateUniformTable();
        // The §4.1 join the schema cannot make: a control name against every
        // reflected field the table just listed (the control buffer's own
        // members were skipped, so they cannot collide with themselves).
        try self.checkControlNameCollisions();
        // …and the buffer-name block behind it, which needs the frame walks
        // done (the frame-written set) and shares the string table's budget.
        try self.populateBufferNames();
        // …and the control-name block behind THAT: the declared controls'
        // names in slot order, in declaration order by construction.
        try self.populateControlNames();
        // …and the texture-name block LAST: every declared texture in base
        // order, for host writes and reflection (plan 04 D14).
        try self.populateTextureNames();
        // …then the identity block's wire rows. This MUST be after every
        // legacy intern above: a missing identity name is appended, never
        // inserted before an id a legacy record already references.
        try self.populateIdentityRows();
    }

    /// The recorded descriptor facts for a declared texture, keyed by its BASE
    /// id (the id a pooled name resolves to). Exposed for the `(write-texture …)`
    /// unit tests — a `Compiler.compile` frees the Emitter, so the tests own the
    /// validate → init → run walk to read it — and for plan 03/04's later
    /// descriptor consumers.
    pub fn textureMeta(self: *const Emitter, id: u16) ?TextureMeta {
        return self.binds.texture_meta.get(id);
    }

    /// VGPU-05 Task 1: the built identity table, for an in-process caller that
    /// owns the Emitter (the unit tests and the Compiler's compile_info handoff).
    /// Callers through `Compiler` read `CompileInfo.identity` instead.
    pub fn identityTable(self: *const Emitter) *const identity.Table {
        return &self.identity_table;
    }

    /// Hand the identity table's ownership to the caller. The Emitter keeps an
    /// empty table afterwards, so its `deinit` is still correct.
    pub fn takeIdentityTable(self: *Emitter) identity.Table {
        const table = self.identity_table;
        self.identity_table = .{};
        return table;
    }

    /// The `(write-texture …)` resolutions the frame walk recorded, in inline
    /// order. Task 3a's PNGB writer consumes the same normalized form.
    pub fn writeTextureRecords(self: *const Emitter) []const ResolvedWriteTexture {
        return self.write_texture_writes.items;
    }

    /// The texture→texture copies the frame walk routed to the subresource
    /// model, in inline order. The legacy whole-texture route records nothing.
    pub fn subresourceCopyRecords(self: *const Emitter) []const ResolvedSubresourceCopy {
        return self.subresource_copies.items;
    }

    /// Whether a frame's own queue steps write this texture (the D14 name-block
    /// bit plan 04 reads). Never set by an `:init` seed: queues only reach
    /// `emitQueueActions` from a frame's `:before`/`:perform` lists.
    pub fn textureFrameWritten(self: *const Emitter, id: u16) bool {
        return self.frame_written_textures.contains(id);
    }

    /// The buffer-name block (docs/plans/public-write-buffer.md D2): every
    /// `(buffer :name …)` by its SJON name, in BASE-ID order — declaration
    /// order, never the name map's iteration order (see `IdTable`'s doc: map
    /// order must not reach the emitted bytes). A pool is one entry, base id
    /// plus member count. The frame-written flag comes from the set the frame
    /// walks filled.
    ///
    /// Runs AFTER `populateUniformTable`, spending from the same 64 KiB string
    /// table: a name that no longer fits warns the way a field name does and
    /// the entry is left out — the host then hears "no buffer named" for it,
    /// which is what the warning says.
    fn populateBufferNames(self: *Emitter) Error!void {
        const count = self.tables.buffers.map.count();
        if (count == 0) return;
        const Row = struct { base: u16, pool: u8, name: []const u8 };
        const rows = try self.gpa.alloc(Row, count);
        defer self.gpa.free(rows);
        var n: usize = 0;
        var it = self.tables.buffers.map.iterator();
        while (it.next()) |e| : (n += 1) {
            rows[n] = .{ .base = e.value_ptr.base, .pool = e.value_ptr.count, .name = e.key_ptr.* };
        }
        std.debug.assert(n == count);
        std.mem.sort(Row, rows, {}, struct {
            fn lt(_: void, a: Row, b: Row) bool {
                return a.base < b.base;
            }
        }.lt);
        for (rows) |row| {
            const name_id = self.builder.internString(self.gpa, row.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.diagnoseWarn(.sjon, null, "", "buffer '{s}' is left out of the buffer-name block: the string table is full (64 KiB of names), so a host write by that name will be refused as unknown", .{row.name});
                    continue;
                },
            };
            std.debug.assert(row.pool > 0); // an IdTable entry is never a pool of nothing
            self.builder.addBufferName(self.gpa, row.base, name_id.toInt(), row.pool, self.frame_written.contains(row.base)) catch return error.OutOfMemory;
        }
        std.debug.assert(self.builder.getUniformTable().buffer_names.items.len <= count);
    }

    /// The control-name block (plan frame-program §7.2): one string id per
    /// declared control, in slot order — which is `controls`' order, because
    /// `collectControls` appends in document order and slots follow emission
    /// order. Control names never enter the executor; this block is where a
    /// host (`--control`, `setUniform` routing, every non-JS host) learns
    /// them, through `UniformTable.controlSlotByName`/`controlNameBySlot`.
    ///
    /// Runs LAST, after `populateBufferNames`, spending from the same 64 KiB
    /// string table. A name that no longer fits is NOT skipped: the lookup
    /// APIs derive a slot from the entry's POSITION, so dropping one would
    /// renumber every later control and a host would set the wrong slot.
    /// Instead the slot is RESERVED with the empty string's id — no control
    /// can be named "" (a control name is a WGSL identifier), so the entry
    /// matches no lookup and `controlNameBySlot` reports it as unnamed; the
    /// control itself still works (its slot and default are on the wire).
    /// One entry per declaration, always.
    fn populateControlNames(self: *Emitter) Error!void {
        if (self.controls.items.len == 0) return;
        for (self.controls.items) |c| {
            const name_id = self.builder.internString(self.gpa, c.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.diagnoseWarn(.sjon, null, "", "control '{s}' is left unnamed in the control-name block: the string table is full (64 KiB of names), so a host cannot address it by name — its slot is reserved (later controls keep theirs) and its slot and default still work", .{c.name});
                    // The empty string is internable even on a full table (it
                    // costs no data bytes), and dedups to one id for every
                    // overflow.
                    const sentinel = self.builder.internString(self.gpa, "") catch return error.OutOfMemory;
                    self.builder.addControlName(self.gpa, sentinel.toInt()) catch return error.OutOfMemory;
                    continue;
                },
            };
            self.builder.addControlName(self.gpa, name_id.toInt()) catch return error.OutOfMemory;
        }
        std.debug.assert(self.builder.getUniformTable().control_names.items.len == self.controls.items.len);
    }

    /// The texture-name block (plan 04 D14): every declared `(texture …)` by
    /// its SJON name, in BASE-ID order — declaration order, never the name
    /// map's iteration order. A pool is one entry, base id plus member count.
    /// The frame-written flag comes from the set the frame walks filled; a
    /// texture no host can write is still named, so an author can tell
    /// "unknown" from "not permitted".
    ///
    /// Runs LAST, after `populateControlNames`, spending from the same 64 KiB
    /// string table. A name that does not fit is NOT skipped: entries are
    /// addressed by base id and later rows must never compact into another
    /// name, so the row is RESERVED with the empty string's id. No SJON name
    /// is empty, so the parser/host can tell the reserved row is unnamed; its
    /// base id, pool and frame bit still ride the wire.
    fn populateTextureNames(self: *Emitter) Error!void {
        const count = self.tables.textures.map.count();
        if (count == 0) return;
        const Row = struct { base: u16, pool: u8, name: []const u8 };
        const rows = try self.gpa.alloc(Row, count);
        defer self.gpa.free(rows);
        var n: usize = 0;
        var it = self.tables.textures.map.iterator();
        while (it.next()) |e| : (n += 1) {
            rows[n] = .{ .base = e.value_ptr.base, .pool = e.value_ptr.count, .name = e.key_ptr.* };
        }
        std.debug.assert(n == count);
        std.mem.sort(Row, rows, {}, struct {
            fn lt(_: void, a: Row, b: Row) bool {
                return a.base < b.base;
            }
        }.lt);
        for (rows) |row| {
            const name_id = self.builder.internString(self.gpa, row.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.diagnoseWarn(.sjon, null, "", "texture '{s}' is left unnamed in the texture-name block: the string table is full (64 KiB of names), so a host write or reflection by that name will be refused as unknown — its entry is reserved (later textures keep their own names)", .{row.name});
                    // The empty string is internable even on a full table (it
                    // costs no data bytes), and dedups to one id for every
                    // overflow.
                    const sentinel = self.builder.internString(self.gpa, "") catch return error.OutOfMemory;
                    self.builder.addTextureName(self.gpa, row.base, sentinel.toInt(), row.pool, self.frame_written_textures.contains(row.base)) catch return error.OutOfMemory;
                    continue;
                },
            };
            std.debug.assert(row.pool > 0); // an IdTable entry is never a pool of nothing
            self.builder.addTextureName(self.gpa, row.base, name_id.toInt(), row.pool, self.frame_written_textures.contains(row.base)) catch return error.OutOfMemory;
        }
        std.debug.assert(self.builder.getUniformTable().texture_names.items.len == count);
    }

    // ----------------------------------------------------------------------
    // Form collection + define environment
    // ----------------------------------------------------------------------

    /// Collect the source (user-authored) forms to walk, skipping any that
    /// lowered (their node index is a `lowering_provenance` source — i.e. the
    /// `(init …)` sugar). Lowered outputs are walked separately by
    /// `emitLoweredInit` so they land in the legacy phase position.
    fn collectForms(self: *Emitter) Error!void {
        var lowered_src: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer lowered_src.deinit(self.gpa);
        for (self.result.lowering_provenance.entries) |e| {
            try lowered_src.put(self.gpa, @backingInt(e.source_form_idx), {});
        }

        for (self.result.data_forest) |idx| {
            if (self.result.tree.tagOf(idx) != .form) continue;
            if (lowered_src.contains(@backingInt(idx))) continue;
            try self.forms.append(self.gpa, .{ .reader = &self.src, .idx = idx });
        }
    }

    /// The heads the emitter reads at the document root: the phase table, the
    /// pre-phase collectors (`define`, `limits`, `canvas`, `queue`) and the
    /// two lowering sugars (`init`, `pass-graph` — lowering sources, so
    /// normally absent from `self.forms`; listed for a registry-less validate).
    /// Derived from `phases` so a new phase cannot be forgotten here.
    const document_heads = blk: {
        // `wgsl` has no phase: a fragment is not a GPU object and emits
        // nothing. It is consumed by `collectFragments` before the walk, and it
        // is listed here so `checkDocumentForms` does not refuse it as a child
        // form written at the root.
        //
        // `import` is here for the opposite reason: it is a document form, but
        // one that must NOT survive to the emitter. Listing it keeps
        // `checkDocumentForms` from calling it a child form (which it is not),
        // and `checkImportsComposed` below refuses it with the sentence that
        // names the real cause.
        const extra = [_][]const u8{ "define", "limits", "canvas", "queue", "init", "pass-graph", "draw-graph", "step-group", "control", "select", "mip-chain", "wgsl", "import", "activate" };
        var heads: [phases.len + extra.len][]const u8 = undefined;
        for (phases, 0..) |ph, i| heads[i] = ph.head;
        for (extra, 0..) |h, i| heads[phases.len + i] = h;
        break :blk heads;
    };

    /// Refuse an `(import …)` that reached the emitter (05 Part A).
    ///
    /// Composition happens above this module, before SJON validates: the
    /// pre-pass reads every `(import …)`, splices the documents and blanks the
    /// form out of the source. So a surviving one does not mean the author
    /// wrote something wrong — it means the CALLER skipped composition, which
    /// is a harness on the bare `Compiler.compile`, or a host with no resolver.
    ///
    /// Without this the form validates cleanly (it is in `document_heads`), the
    /// head-keyed phase walk never visits it, and the document compiles as if
    /// the import were not there — a payload silently missing every form the
    /// imported document declares. That is the failure class §409 named: a
    /// form the emitter reads nothing from is not a silent hole if it says so.
    fn checkImportsComposed(self: *Emitter) Error!void {
        for (self.forms.items) |f| {
            const head = f.reader.head(f.idx);
            std.debug.assert(head.len > 0);
            if (!std.mem.eql(u8, head, "import")) continue;
            self.diagnose(.sjon, self.locate(f.reader, f.idx), "", "`(import …)` reached the emitter, so this document was never composed — the caller compiled the source directly instead of resolving its imports first", .{});
            return error.ValidationError;
        }
    }

    /// Refuse a container whose hook did not run (§421).
    ///
    /// `(pass-graph …)` and `(draw-graph …)` lower to everything they emit, so
    /// one that reaches the emitter emitted NOTHING — and the document that
    /// held it compiles to a payload with no pipeline, no pass and no frame,
    /// silently. The cause is upstream and not the author's to see: SJON
    /// validates the container's sub-tree ALONE before invoking the hook and
    /// skips the hook on any shape error, filtering only the three cross-ref
    /// codes (`Lowering.hasNonCrossRefError`). A cross-ref reached through a
    /// UNION is not one of them — a `(color-attachment :view <texture>)` inside
    /// a `(stage …)` cannot resolve its `attachment-view` union in a sub-tree
    /// that holds no `(texture …)`, so it fails as `union_no_branch_matched`
    /// and takes the whole graph with it. The final forest resolves the name,
    /// so nothing is reported there either.
    ///
    /// Until SJON filters that shape too, this turns the silence into a
    /// refusal that names what to do. `checkDocumentForms` used to catch it by
    /// accident, before both heads were listed as document heads; an accident
    /// with the wrong sentence is not a check.
    ///
    /// A registry-less caller trips it too, the way `checkImportsComposed`
    /// does: a harness on the bare `Compiler.compile` registers no hooks, so
    /// nothing lowers. That is the same fact stated about the same document.
    /// A container that survives to the emitter lowered to nothing, and nothing
    /// said so. SJON validates a container's sub-tree alone before calling its
    /// hook and skips the hook on a shape error there; if that error is also
    /// reported in the final forest the author sees it, but a shape a sibling
    /// makes legal is invisible in the fragment and the document just compiles
    /// empty (CONTRIBUTING pitfall 112).
    ///
    /// The one known instance — a cross-ref reached through a union — was fixed
    /// upstream (SJON ask 19), so this should now never fire. It stays because
    /// the class is "a check that decides differently in a fragment", not "the
    /// union case", and because a container lowers to everything it emits:
    /// there is no reading under which one reaching here is benign.
    fn checkContainersLowered(self: *Emitter) Error!void {
        for (self.forms.items) |f| {
            const head = f.reader.head(f.idx);
            std.debug.assert(head.len > 0);
            const is_container = std.mem.eql(u8, head, "pass-graph") or std.mem.eql(u8, head, "draw-graph");
            if (!is_container) continue;
            self.diagnose(.sjon, self.locate(f.reader, f.idx), "", "internal: `({s} …)` reached the emitter, so its lowering hook never ran and this document holds no pipeline, pass or frame at all — a child of it failed the sub-tree pass SJON runs before calling a container's hook, and that failure was reported nowhere", .{head});
            return error.ValidationError;
        }
    }

    /// Refuse a slot-only form written at the document root (audit 09 C3).
    ///
    /// SJON has no root restriction — a document is "a flat list of roots" —
    /// so `(draw …)`, `(color-target …)`, `(entry …)`, `(cube …)`, `(pass …)` all
    /// validate at the root, and the phase walk (keyed by head) simply never
    /// visited them: a stray draw vanished, and a `(pass …)` outside its
    /// `(pass-graph …)` compiled to a payload with no bytecode at all. The
    /// check is the emitter's because only the emitter knows which heads it
    /// walks at the root; the parents named in the message come from the
    /// schema — every form whose positional kind admits the head — so the
    /// sentence cannot drift from the head-sets.
    fn checkDocumentForms(self: *Emitter) Error!void {
        for (self.forms.items) |f| {
            const head = f.reader.head(f.idx);
            std.debug.assert(head.len > 0);
            var known = false;
            for (document_heads) |h| {
                if (std.mem.eql(u8, h, head)) {
                    known = true;
                    break;
                }
            }
            if (known) continue;

            var buf: [512]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            var named: u32 = 0;
            // `self.schema` is the core-only expression schema; the pngine
            // manifest — the head-sets — is the host's.
            for (self.result.schema.plugins) |plugin| {
                for (plugin.value_kinds) |kind| {
                    const set = kind.heads orelse continue;
                    var admits = false;
                    for (set.heads) |kh| {
                        if (std.mem.eql(u8, kh.name, head)) {
                            admits = true;
                            break;
                        }
                    }
                    if (!admits) continue;
                    for (plugin.forms) |form| {
                        const ref = switch (form.positional) {
                            .kind => |k| k,
                            else => continue,
                        };
                        if (!std.mem.eql(u8, ref.name, kind.name)) continue;
                        w.print("{s}`({s} …)`", .{ if (named == 0) "" else " / ", form.name }) catch break;
                        named += 1;
                    }
                }
            }
            const parents: []const u8 = if (named == 0) "another form" else w.buffered();
            self.diagnose(.sjon, self.locate(f.reader, f.idx), "", "`({s} …)` is a child of {s}, not a document form — at the root it would be silently skipped", .{ head, parents });
            return error.ValidationError;
        }
    }

    /// Emit the lowering-hook outputs by walking `lowered_tree.root` in emitted
    /// order, dispatching each head to its phase emitter. Order is load-bearing:
    /// the `(init …)`/`(pass …)` sugar emits resources interleaved (not grouped by
    /// type), and the golden traces pin the call-type sequence position-by-
    /// position — so the lowered walk must preserve the hook's emission order
    /// rather than re-grouping into phases. `pngine/init-v1` emits
    /// `[compute-pipeline, bind-group, compute-pass]`; `pngine/pass-v1` emits, per
    /// pass, `[buffer?, texture, shader-module, render-pipeline, bind-group,
    /// render-pass]` (a shared sampler first, an auto-frame last).
    fn emitLowered(self: *Emitter) Error!void {
        if (!self.has_low) return;
        const lt = &self.result.lowered_tree.?;
        const r = &self.low;
        for (lt.root) |idx| {
            if (lt.tagOf(idx) != .form) continue;
            const head = r.head(idx);
            // A lowered `(frame …)` waits for `emitLoweredFrames`, after the
            // post-split phases — see there.
            if (std.mem.eql(u8, head, "frame")) continue;
            // Dispatch through the SAME `phases` table run() walks (image-bitmap
            // and wasm-call included). Non-phase heads — e.g. `queue`, handled by
            // collectQueues() — match nothing and are skipped, as before.
            inline for (phases) |ph| {
                if (std.mem.eql(u8, head, ph.head)) {
                    try ph.emit(self, r, idx);
                    break;
                }
            }
        }
    }

    /// The lowered `(frame …)` forms `emitLowered` skipped, emitted after the
    /// post-split phases.
    ///
    /// A frame resolves its steps by NAME against `tables.passes`, and that
    /// table is filled by the render-pass / compute-pass phases, which run
    /// AFTER `emitLowered` (the split exists so a source pass's `define_pass`
    /// block lands before any `define_frame`). So a lowered frame emitted in
    /// place could only ever name a lowered pass: `(pass-graph :before
    /// [geoPass])` resolved to nothing and the step was DROPPED, silently, by
    /// `emitFrameSteps`' last branch. Queues never had the problem —
    /// `collectQueues` runs ahead of `emitLowered` for exactly this reason.
    ///
    /// Deferring only the frame keeps every other lowered form where the golden
    /// traces pin it, and for a document with no source passes it moves nothing
    /// at all: there is nothing between the two positions to reorder against.
    /// A second walk rather than a stashed list — the root scan is O(forms) and
    /// this way the emitter carries no state between the two.
    fn emitLoweredFrames(self: *Emitter) Error!void {
        if (!self.has_low) return;
        const lt = &self.result.lowered_tree.?;
        const r = &self.low;
        for (lt.root) |idx| {
            if (lt.tagOf(idx) != .form) continue;
            if (!std.mem.eql(u8, r.head(idx), "frame")) continue;
            try self.emitFrame(r, idx);
        }
    }

    /// Builtin symbols that appear in reference slots. Each is a member-set
    /// alternative beside a ref kind, and a member arm is not a cross-ref
    /// claimant — SJON matches the member first and never consults a form that
    /// shares the spelling. So a `(texture :name canvas …)` is not ambiguous to
    /// the validator; it is invisible to it. Reserved here instead.
    const reserved_names = [_][]const u8{
        "auto",
        "canvas",
        "context-current-texture",
        "preferred-canvas-format",
        "pngine-inputs",
        "scene-time-inputs",
        "pngine-frame-inputs",
        "pointer-inputs",
        "all",
        "canvas-width",
        "canvas-height",
        "time-total",
        "time-delta",
    };

    /// R10: a `:name` is one namespace across EVERY named form in the document,
    /// and no form may take a builtin symbol's spelling. Both halves are pngine
    /// opinions the schema cannot carry:
    ///
    /// - SJON checks duplicate names per cross-ref BUCKET — the set of forms one
    ///   slot can target. `buffer-ref` and `texture-ref` are different buckets,
    ///   so a buffer and a texture sharing a name never meet, each reference
    ///   resolves to its own kind, and the document validates clean. Where kinds
    ///   DO meet in one slot the schema already says it (`(cross-ref :target
    ///   [a b …])`, one bucket, S4b) — that is the soundness half and it is not
    ///   this function's job. This is the readability half: a name is a name.
    /// - A reserved builtin is not a cross-ref claimant at all (see
    ///   `reserved_names`).
    ///
    /// Walks the SOURCE forest, not `self.forms`: `collectForms` drops the forms
    /// that lowered, and `(init :name …)`/`(pass :name …)` are exactly those —
    /// the author wrote those names and owns them.
    ///
    /// Complexity: O(n²) in top-level named forms, n ≤ a few hundred; the linear
    /// scan keeps the FIRST declaration's span, which is what the message needs.
    fn checkNameNamespace(self: *Emitter) Error!void {
        const Decl = struct { name: []const u8, head: []const u8, idx: NodeIndex };
        var decls: std.ArrayList(Decl) = .empty;
        defer decls.deinit(self.gpa);

        for (self.result.data_forest) |idx| {
            if (self.result.tree.tagOf(idx) != .form) continue;
            const name = self.src.symbol(idx, "name") orelse continue;
            const head = self.src.head(idx);
            std.debug.assert(name.len > 0);
            std.debug.assert(head.len > 0);

            for (reserved_names) |builtin_name| {
                if (!std.mem.eql(u8, name, builtin_name)) continue;
                self.diagnose(.sjon, self.locate(&self.src, idx), "", "'{s}' is a builtin symbol and cannot name a ({s} …) — pngine reads it as the builtin wherever it appears, so this declaration can never be referenced", .{ name, head });
                return error.ValidationError;
            }

            for (decls.items) |prior| {
                if (!std.mem.eql(u8, prior.name, name)) continue;
                const first = self.locate(&self.src, prior.idx);
                const line: u32 = if (first) |l| l.line else 0;
                self.diagnose(.sjon, self.locate(&self.src, idx), "", "duplicate name '{s}': already declared as a ({s} …) at line {d} — names are one namespace across every form, whatever kind declares them", .{ name, prior.head, line });
                return error.ValidationError;
            }

            try decls.append(self.gpa, .{ .name = name, .head = head, .idx = idx });
        }
    }

    /// The head of the source form that declares `name`, when one does. R10's
    /// one-namespace rule means the deterministic `:auto-uniforms` spelling
    /// must be checked against EVERY named form, not just `tables.buffers`: an
    /// authored texture or pipeline with that name is the same collision as an
    /// authored buffer. Walks the same source forest `checkNameNamespace` does
    /// — including the forms `collectForms` drops after lowering — so the two
    /// cannot disagree about which names the document owns. Returns the head so
    /// the refusal can name the kind it collided with.
    fn sourceDeclaresName(self: *const Emitter, name: []const u8) ?[]const u8 {
        std.debug.assert(name.len > 0);
        for (self.result.data_forest) |idx| {
            if (self.result.tree.tagOf(idx) != .form) continue;
            const declared = self.src.symbol(idx, "name") orelse continue;
            if (std.mem.eql(u8, declared, name)) return self.src.head(idx);
        }
        return null;
    }

    /// Resolve every `(define …)` into the expression env. A constant's value
    /// is a REAL (02 R7 — negative and fractional allowed; the slot that reads
    /// it decides integrality and range), and it may name another constant
    /// declared before OR after it: the set resolves to a fixed point, each
    /// pass evaluating the constants whose names are all bound by then. The
    /// only shape that never resolves is a cycle, refused with a span on the
    /// first constant still pending. Bounded: a pass that binds nothing ends
    /// the loop, and there are at most `pending` productive passes.
    ///
    /// Until audit 09 C1 this evaluated in document order through
    /// `evalNodeU32` with a bare `try`: a fractional or negative constant was
    /// truncated / refused before it reached any slot, and a forward
    /// reference was an unlocated "emit failed".
    fn buildEnv(self: *Emitter) Error!void {
        const Pending = struct { name: []const u8, form: NodeIndex, vnode: NodeIndex, reader: *const Reader, done: bool };
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(self.gpa);
        for (self.forms.items) |f| {
            if (!std.mem.eql(u8, f.reader.head(f.idx), "define")) continue;
            const name = f.reader.symbol(f.idx, "name") orelse continue;
            const vnode = f.reader.authorNode(f.idx, "value") orelse continue;
            try pending.append(self.gpa, .{ .name = name, .form = f.idx, .vnode = vnode, .reader = f.reader, .done = false });
        }
        std.debug.assert(self.env_bindings.items.len == 0);

        var remaining: usize = pending.items.len;
        for (0..pending.items.len + 1) |_| {
            if (remaining == 0) break;
            var bound_this_pass: usize = 0;
            for (pending.items) |*p| {
                if (p.done) continue;
                self.env = .{ .bindings = self.env_bindings.items };
                const n = values.evalDefineValue(self.gpa, p.reader.tree, self.schema, &self.env, p.vnode) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Names a constant not bound yet — a later declaration, or
                    // a cycle. The next pass tells them apart.
                    error.UnknownBinding => continue,
                    error.EmitError => {
                        self.diagnose(.sjon, self.locate(p.reader, p.vnode), "", "`(define :name {s})`: the value does not evaluate to a number", .{p.name});
                        return error.ValidationError;
                    },
                };
                try self.env_bindings.append(self.gpa, .{ .name = p.name, .value = .{ .number = n } });
                p.done = true;
                bound_this_pass += 1;
            }
            if (bound_this_pass == 0) break;
            remaining -= bound_this_pass;
        } else unreachable; // ≤ pending.len productive passes, then a pass binds nothing

        if (remaining != 0) {
            // A stuck constant is a cycle or a misspelling; they used to read the
            // same. A name in its expression that NO define declares (not merely
            // one still unbound) is the misspelling, and is named on the value.
            for (pending.items) |p| {
                if (p.done) continue;
                if (values.firstUnboundSymbol(p.reader.tree, &self.env, p.vnode)) |name| {
                    var declared = false;
                    for (pending.items) |q| {
                        if (std.mem.eql(u8, q.name, name)) declared = true;
                    }
                    if (!declared) {
                        self.diagnose(.sjon, self.locate(p.reader, p.vnode), "", "`(define :name {s})`: `{s}` is not a (define …) constant", .{ p.name, name });
                        return error.ValidationError;
                    }
                }
            }
            for (pending.items) |p| {
                if (p.done) continue;
                self.diagnose(.sjon, self.locate(p.reader, p.form), "", "`(define :name {s})` depends on itself — directly, or through another constant that names it — and a constant cannot refer back to itself", .{p.name});
                return error.ValidationError;
            }
        }
        self.env = .{ .bindings = self.env_bindings.items };
        std.debug.assert(self.env_bindings.items.len == pending.items.len);
    }

    /// Collect every `(control …)` declaration, in document order, and emit
    /// its `define_control` op — the declaration phase of plan §7.2.
    ///
    /// A buildEnv-style pass, not a phase head: `control` is a declaration the
    /// frame bodies read, exactly like `define`/`queue`. It runs AFTER
    /// `buildEnv` because `:default` is the schema's `real` kind — a literal,
    /// a bounded expression, or a `(define …)` name — and only the evaluating
    /// reader sees all three (§307's lesson, the reason `optU32` exists). And
    /// BEFORE any phase, so the ops land at the head of the resource-creation
    /// region: `executeFrameByName` skips that region wholesale but re-reads
    /// the declarations through `scan_control_declarations`, and slot order is
    /// emission order.
    ///
    /// What SJON already holds stays there: the name is unique across controls
    /// (a cross-ref target) and across every form (R10's one-namespace check,
    /// which also refuses a control named `canvas`/`pngine-inputs`/… through
    /// `reserved_names`). What only the compiler can see is here:
    ///
    /// - the 64 cap (§8.3), because the executor's table is 65 slots fixed;
    /// - `time`, because slot 0 is the engine's own control (a member-set arm
    ///   is not a cross-ref claimant, so the validator cannot see the clash —
    ///   §4.6's measured gap);
    /// - the WGSL-identifier rule, because the name becomes a struct member
    ///   (`my-scene` is a legal SJON symbol and not a legal member);
    /// - the WGSL reserved-word rule, because `struct` and `NULL` match that
    ///   grammar and still are not member names (`isWgslReservedWord`);
    /// - finiteness AFTER f32 rounding: `1e40` is a clean unbounded real to
    ///   the schema and +inf to the wire.
    fn collectControls(self: *Emitter) Error!void {
        for (self.forms.items) |f| {
            const r = f.reader;
            if (!std.mem.eql(u8, r.head(f.idx), "control")) continue;
            const name = r.symbol(f.idx, "name") orelse continue;
            std.debug.assert(name.len > 0);

            if (self.controls.items.len >= opcodes.MAX_CONTROLS) {
                self.diagnose(.sjon, self.locate(r, f.idx), "", "'{s}' is control {d}, but a document declares at most {d} controls — the executor's table is {d} slots plus `time`, fixed", .{ name, self.controls.items.len + 1, opcodes.MAX_CONTROLS, opcodes.MAX_CONTROLS });
                return error.ValidationError;
            }
            if (std.mem.eql(u8, name, "time")) {
                self.diagnose(.sjon, self.locate(r, f.idx), "", "`time` is the engine's control and cannot be declared — slot 0 is where the frame's own clock lands, and a guard or shader reading `time` must read that one", .{});
                return error.ValidationError;
            }
            if (!isWgslIdentifier(name)) {
                self.diagnose(.sjon, self.locate(r, f.idx), "", "control name must be a WGSL identifier because it becomes a struct member — '{s}' is a legal SJON symbol and not a legal member name", .{name});
                return error.ValidationError;
            }
            if (isWgslReservedWord(name)) {
                self.diagnose(.sjon, self.locate(r, f.idx), "", "control name '{s}' is a reserved word in WGSL — it matches the identifier grammar but the language will not accept it as the struct member the prelude declares, so every shader reading `controls.{s}` would fail to create. The keyword and reserved-word lists are case-sensitive: `Struct` is free", .{ name, name });
                return error.ValidationError;
            }
            // The real reader (a literal, an expression, or a define name);
            // the schema materializes an omitted :default as 0.
            const d = (try self.optF64(r, f.idx, "default")) orelse 0;
            const df32: f32 = @floatCast(d);
            if (!std.math.isFinite(df32)) {
                self.diagnose(.sjon, self.locate(r, r.authorNode(f.idx, "default") orelse f.idx), "", "`:default` for control '{s}' is not finite after f32 rounding — a control holds an f32, and a value this large rounds to infinity", .{name});
                return error.ValidationError;
            }
            try self.controls.append(self.gpa, .{ .name = name, .default = df32, .ref = f });
            self.builder.getEmitter().emitDefineControl(self.gpa, df32) catch return error.OutOfMemory;
        }
    }

    /// `[A-Za-z_][A-Za-z0-9_]*` — the WGSL identifier grammar, for the control
    /// names that become struct members (§4.1).
    fn isWgslIdentifier(name: []const u8) bool {
        if (name.len == 0) return false;
        const c0 = name[0];
        const ok0 = (c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z') or c0 == '_';
        if (!ok0) return false;
        for (name[1..]) |c| {
            const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
            if (!ok) return false;
        }
        return true;
    }

    /// Every WGSL keyword and reserved word, verbatim from the spec's own two
    /// lists — §16.1 Keyword Summary and §16.2 Reserved Words
    /// (W3C Candidate Recommendation Draft; `NULL` and `Self` are spelled the
    /// spec spells them). A reserved word MATCHES the identifier grammar above
    /// but is not a usable name: "A WGSL module must not contain a reserved
    /// word", and a keyword parses as itself. This is the ONE list for the
    /// whole compiler — the control-name check reads it, and nothing else
    /// needs a private copy. Comparison is case-sensitive exactly as the
    /// spec's are: `struct` is refused, `Struct` is free.
    const wgsl_reserved_words = [_][]const u8{
        // §16.1 keywords
        "alias",            "break",            "case",          "const",        "const_assert",
        "continue",         "continuing",       "default",       "diagnostic",   "discard",
        "else",             "enable",           "false",         "fn",           "for",
        "if",               "let",              "loop",          "override",     "requires",
        "return",           "struct",           "switch",        "true",         "var",
        "while",
        // §16.2 reserved words
                   "NULL",             "Self",          "abstract",     "active",
        "alignas",          "alignof",          "as",            "asm",          "asm_fragment",
        "async",            "attribute",        "auto",          "await",        "become",
        "cast",             "catch",            "class",         "co_await",     "co_return",
        "co_yield",         "coherent",         "column_major",  "common",       "compile",
        "compile_fragment", "concept",          "const_cast",    "consteval",    "constexpr",
        "constinit",        "crate",            "debugger",      "decltype",     "delete",
        "demote",           "demote_to_helper", "do",            "dynamic_cast", "enum",
        "explicit",         "export",           "extends",       "extern",       "external",
        "fallthrough",      "filter",           "final",         "finally",      "friend",
        "from",             "fxgroup",          "get",           "goto",         "groupshared",
        "highp",            "impl",             "implements",    "import",       "inline",
        "instanceof",       "interface",        "layout",        "lowp",         "macro",
        "macro_rules",      "match",            "mediump",       "meta",         "mod",
        "module",           "move",             "mut",           "mutable",      "namespace",
        "new",              "nil",              "noexcept",      "noinline",     "nointerpolation",
        "non_coherent",     "noncoherent",      "noperspective", "null",         "nullptr",
        "of",               "operator",         "package",       "packoffset",   "partition",
        "pass",             "patch",            "pixelfragment", "precise",      "precision",
        "premerge",         "priv",             "protected",     "pub",          "public",
        "readonly",         "ref",              "regardless",    "register",     "reinterpret_cast",
        "require",          "resource",         "restrict",      "self",         "set",
        "shared",           "sizeof",           "smooth",        "snorm",        "static",
        "static_assert",    "static_cast",      "std",           "subroutine",   "super",
        "target",           "template",         "this",          "thread_local", "throw",
        "trait",            "try",              "type",          "typedef",      "typeid",
        "typename",         "typeof",           "union",         "unless",       "unorm",
        "unsafe",           "unsized",          "use",           "using",        "varying",
        "virtual",          "volatile",         "wgsl",          "where",        "with",
        "writeonly",        "yield",
    };

    /// Is `name` one of the WGSL spec's keywords or reserved words? Exact,
    /// case-sensitive comparison — see `wgsl_reserved_words`.
    fn isWgslReservedWord(name: []const u8) bool {
        for (wgsl_reserved_words) |w| {
            if (std.mem.eql(u8, w, name)) return true;
        }
        return false;
    }

    /// Fold the optional top-level `(limits …)` form into the builder's
    /// device-limits table (each present key → an interned WebGPU camelCase name +
    /// its u64 value) and capture the four compute-workgroup limits for
    /// `checkWorkgroupSize`. A buildEnv-style pass — "limits" is not a phase head,
    /// so run()'s phase loop skips it, exactly like `define`/`queue`. At most one
    /// `(limits …)` form is allowed. (Arc-3 §5.3b)
    fn collectDeviceLimits(self: *Emitter) Error!void {
        var seen = false;
        for (self.forms.items) |f| {
            if (!std.mem.eql(u8, f.reader.head(f.idx), "limits")) continue;
            if (seen) {
                self.diagnose(.sjon, self.locate(f.reader, f.idx), "", "duplicate (limits …) form — declare device limits at most once", .{});
                return error.ValidationError;
            }
            seen = true;
            inline for (device_limit_pairs) |p| {
                // A limit is a non-negative integer (repr u32) — `optU32` holds
                // an expression or define-ref to that, where an `optF64` +
                // `@intFromFloat` let `(- 0 5)` through to a float→int trap.
                // Values ride the wire as u64 (forward-compat) even though the
                // schema caps at u32.
                if (try self.optU32(f.reader, f.idx, p.kebab)) |limit| {
                    const value: u64 = limit;
                    const name_id = self.builder.internString(self.gpa, p.camel) catch return error.OutOfMemory;
                    self.builder.addDeviceLimit(self.gpa, @intCast(@backingInt(name_id)), value) catch return error.OutOfMemory;
                    if (comptime std.mem.eql(u8, p.camel, "maxComputeWorkgroupSizeX")) self.wg_limits.x = limit;
                    if (comptime std.mem.eql(u8, p.camel, "maxComputeWorkgroupSizeY")) self.wg_limits.y = limit;
                    if (comptime std.mem.eql(u8, p.camel, "maxComputeWorkgroupSizeZ")) self.wg_limits.z = limit;
                    if (comptime std.mem.eql(u8, p.camel, "maxComputeInvocationsPerWorkgroup")) self.wg_limits.invocations = limit;
                }
            }
        }
    }

    /// Record every WGSL `enable` feature named by an assembled shader module.
    ///
    /// WGSL spells the directive `enable a, b;`; `fragments.assemble` hoists
    /// directives to the module head, but the scan walks the whole text so an
    /// inline root's own directive is found wherever it was written. Comments
    /// are skipped, so `// enable f16;` is not a requirement. A comment inside
    /// the directive is whitespace too, so it neither ends the list nor
    /// contributes a name. Only modules the payload actually ships are scanned:
    /// a `(wgsl …)` fragment nothing imports never reaches a module and so is
    /// never a requirement.
    fn collectFeatures(self: *Emitter, code: []const u8) Error!void {
        const sink = self.features orelse return;
        scanWgslFeatures(self.gpa, code, sink) catch return error.OutOfMemory;
    }

    /// The scanner `collectFeatures` uses, exported so a reader of an existing
    /// payload (the CLI's `inspect --json`) can report the same features the
    /// compiler recorded, without a second parsing rule that could drift.
    pub fn scanWgslFeatures(gpa: Allocator, code: []const u8, sink: *FeatureList) error{OutOfMemory}!void {
        var i: usize = 0;
        while (i < code.len) {
            // A directive in a comment is not a directive.
            if (code[i] == '/' and i + 1 < code.len and code[i + 1] == '/') {
                while (i < code.len and code[i] != '\n') i += 1;
                continue;
            }
            if (code[i] == '/' and i + 1 < code.len and code[i + 1] == '*') {
                i += 2;
                while (i + 1 < code.len and !(code[i] == '*' and code[i + 1] == '/')) i += 1;
                i = @min(i + 2, code.len);
                continue;
            }
            if (!isWgslIdent(code[i])) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < code.len and isWgslIdent(code[i])) i += 1;
            if (!std.mem.eql(u8, code[start..i], "enable")) continue;

            // A directive is whitespace-insensitive, so the list may start on
            // the next line. It may also wrap after a comma: `enable f16,`
            // newline `clip_distances;` is ONE directive — and a comment
            // anywhere in the list is whitespace, so it neither ends the list
            // nor needs to sit before the comma. A newline ends the scan only
            // where the last significant byte is not a comma, so a directive
            // missing its semicolon cannot swallow the shader.
            while (i < code.len and (isWgslSpace(code[i]) or code[i] == '\n')) i += 1;
            const list_start = i;
            var last_significant: u8 = 0;
            while (i < code.len and code[i] != ';') {
                // A `;` or newline inside a comment does not end the directive.
                if (code[i] == '/' and i + 1 < code.len and code[i + 1] == '/') {
                    while (i < code.len and code[i] != '\n') i += 1;
                    continue;
                }
                if (code[i] == '/' and i + 1 < code.len and code[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < code.len and !(code[i] == '*' and code[i + 1] == '/')) i += 1;
                    i = @min(i + 2, code.len);
                    continue;
                }
                if (code[i] == '\n') {
                    if (last_significant != ',') break;
                    i += 1;
                    continue;
                }
                if (!isWgslSpace(code[i])) last_significant = code[i];
                i += 1;
            }
            if (i >= code.len or code[i] != ';') continue;
            // Comments are whitespace, but the split below is textual: a
            // comma or a name inside one must not participate. Blank the
            // comments out (a space per byte) and keep the comma-separated
            // shape the split expects.
            const list = gpa.alloc(u8, i - list_start) catch return error.OutOfMemory;
            defer gpa.free(list);
            @memcpy(list, code[list_start..i]);
            blankWgslComments(list);
            var it = std.mem.splitScalar(u8, list, ',');
            while (it.next()) |raw| {
                const name = std.mem.trim(u8, raw, " \t\r\n");
                if (name.len == 0) continue;
                var valid = true;
                for (name) |c| {
                    if (!isWgslIdent(c)) {
                        valid = false;
                        break;
                    }
                }
                if (valid) sink.add(gpa, name) catch return error.OutOfMemory;
            }
        }
    }

    /// Fold the optional top-level `(canvas …)` form into the builder's header
    /// flag: `:alpha-mode premultiplied` sets `canvas_alpha_premultiplied`
    /// (bit 3), consumed by the JS runtime BEFORE the executor runs (canvas
    /// configure happens at init, so an opcode is the wrong vehicle). Form
    /// absent, or `opaque` → flag clear, byte-identical output. The bit marks
    /// the deviation from `GPUCanvasConfiguration.alphaMode`, which is `opaque`;
    /// it used to mark the opposite, back when PNGine's own default was
    /// premultiplied (spec/09 step D). Native `--frame` renders offscreen and
    /// may ignore it (alpha-mode only affects compositing). At most one
    /// `(canvas …)` form. A buildEnv-style pass like `collectDeviceLimits`.
    /// (docs/plans/spec/04)
    fn collectCanvasConfig(self: *Emitter) Error!void {
        var seen = false;
        for (self.forms.items) |f| {
            if (!std.mem.eql(u8, f.reader.head(f.idx), "canvas")) continue;
            if (seen) {
                self.diagnose(.sjon, self.locate(f.reader, f.idx), "", "duplicate (canvas …) form — declare canvas configuration at most once", .{});
                return error.ValidationError;
            }
            seen = true;
            if (f.reader.symbol(f.idx, "alpha-mode")) |mode| {
                self.builder.canvas_alpha_premultiplied = std.mem.eql(u8, mode, "premultiplied");
            }
        }
    }

    /// Iterate collected forms, dispatching those whose head matches `head`.
    fn emitPhase(self: *Emitter, head: []const u8, emit_fn: *const fn (*Emitter, *const Reader, NodeIndex) Error!void) Error!void {
        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), head)) continue;
            try emit_fn(self, ref.reader, ref.idx);
        }
    }

    // ----------------------------------------------------------------------
    // Phase emitters
    // ----------------------------------------------------------------------

    fn emitData(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");

        // A positional sub-form: a shape generator (cube/teapot/…) or a `(wasm-data …)`
        // static WASM mesh generator → both expand to vertex bytes at compile time.
        // At most one: the loop returns on the FIRST such child, so a second one
        // used to be silently ignored. The schema says it now
        // (`data-shape-section :max-children 1`, SJON 1.4), so validation rejects
        // the second before this runs.
        //
        // One SOURCE per (data …) — audit 09 D22. The schema's exclusive-group
        // covers `:float32` | `:file`; a generator beside either is this check
        // (a head-set cannot count against a key), and so is a (data …) with
        // no source at all. Both used to compile: the generator won in
        // silence, and the empty form emitted zero bytes.
        const has_inline = r.authorNode(form, "float32") != null;
        const has_file = r.authorNode(form, "file") != null;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            const is_generator = std.mem.eql(u8, head, "wasm-data") or
                std.mem.eql(u8, head, "bytes") or
                values.shapeTypeFromHead(head) != null;
            if (!is_generator) continue;
            if (has_inline or has_file) {
                self.diagnose(.sjon, self.locate(r, c), "", "(data :name {s}) has a `({s} …)` source AND `:{s}` — a data entry has one source", .{ name, head, if (has_inline) "float32" else "file" });
                return error.ValidationError;
            }
            if (std.mem.eql(u8, head, "wasm-data")) {
                try self.emitWasmMeshData(r, name, c);
                return;
            }
            // `(bytes …)` is not a generator — it computes nothing. It shares
            // this loop because the one-source rule is the same rule.
            if (std.mem.eql(u8, head, "bytes")) {
                try self.emitRawBytesData(r, name, c);
                return;
            }
            if (values.shapeTypeFromHead(head)) |shape| {
                try self.emitShapeData(r, name, c, shape);
                return;
            }
        }
        if (!has_inline and !has_file) {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) has no source — give it `:float32 […]`, `:file \"…\"`, `(bytes :file \"…\")`, or a shape generator such as `(cube …)`", .{name});
            return error.ValidationError;
        }

        // A `:file` image → embedded [mime_len][mime][file bytes] (the source
        // for an (image-bitmap …)). The file is read from disk at compile time.
        if (r.string(form, "file")) |url| {
            return self.emitBlobData(r, form, name, url, r.string(form, "mime") orelse "application/octet-stream");
        }

        // Otherwise: inline float32 array → little-endian bytes.
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.gpa);
        if (r.vectorNodes(form, "float32")) |elems| {
            for (elems) |e| {
                const v: f32 = @floatCast(try self.elemF64(r, e, 0));
                // 0.17's @bitCast reinterprets logical (endian-independent)
                // bits, which happens to match little-endian order — but this
                // is a wire format, so say the byte order instead of implying
                // it (mapping row L12).
                var le: [4]u8 = undefined;
                std.mem.writeInt(u32, &le, @bitCast(v), .little);
                try bytes.appendSlice(self.gpa, &le);
            }
        }
        const data_id = self.builder.addData(self.gpa, bytes.items) catch return error.OutOfMemory;
        try self.tables.data.put(self.gpa, name, data_id.toInt());
        try self.tables.data_byte_len.put(self.gpa, name, @intCast(bytes.items.len));
    }

    /// Generate vertex (and, for teapot/dragon, index) data via the reused
    /// compile-time generators. Records vertex bytes under `name`; for indexed
    /// shapes also records the index companion in `shape_index[name]` for a
    /// buffer's `:index-of` to consume.
    fn emitShapeData(self: *Emitter, r: *const Reader, name: []const u8, shape_form: NodeIndex, shape: shapes.ShapeType) Error!void {
        var format_buf: [8]shapes.Format = undefined;
        var config = shapes.ShapeConfig{ .formats = self.readShapeFormats(r, shape_form, shape, &format_buf) };
        try self.readShapeConfig(r, shape_form, shape, &config);

        if (shape.isIndexed()) {
            const result = (switch (shape) {
                .teapot => shapes.generateTeapot(self.gpa, config),
                .dragon => shapes.generateDragon(self.gpa, config),
                else => unreachable,
            }) catch return error.OutOfMemory;
            defer self.gpa.free(result.vertex_bytes);
            defer self.gpa.free(result.index_bytes);
            try self.chargeGenerated(r, shape_form, shape, result.vertex_bytes.len + result.index_bytes.len);

            const vid = self.builder.addData(self.gpa, result.vertex_bytes) catch return error.OutOfMemory;
            try self.tables.data.put(self.gpa, name, vid.toInt());
            try self.tables.data_byte_len.put(self.gpa, name, @intCast(result.vertex_bytes.len));

            const iid = self.builder.addData(self.gpa, result.index_bytes) catch return error.OutOfMemory;
            try self.tables.shape_index.put(self.gpa, name, .{
                .data_id = iid.toInt(),
                .byte_len = @intCast(result.index_bytes.len),
                .format = result.index_format,
            });
            return;
        }

        const bytes = (switch (shape) {
            .cube => shapes.generateCube(self.gpa, config),
            .plane => shapes.generatePlane(self.gpa, config),
            .sphere => shapes.generateSphere(self.gpa, config),
            .torus => shapes.generateTorus(self.gpa, config),
            .truncated_cone => shapes.generateTruncatedCone(self.gpa, config),
            .cylinder => shapes.generateCylinder(self.gpa, config),
            .teapot, .dragon => unreachable,
        }) catch |e| switch (e) {
            // A mesh past the cap is an authoring mistake, not an allocation
            // failure. Folding it into OutOfMemory is what made
            // `(truncated-cone :radial-subdivisions 2000 …)` — 24 million
            // indices — report as "out of memory" with no location at all.
            error.ShapeTooLarge, error.InvalidShapeConfig => {
                self.diagnose(.sjon, self.locate(r, shape_form), "", "({s} …) describes a mesh larger than the {d}-index cap on generated shapes", .{ @tagName(shape), shapes.MAX_VERTICES });
                return error.ValidationError;
            },
            else => return error.OutOfMemory,
        };
        defer self.gpa.free(bytes);
        try self.chargeGenerated(r, shape_form, shape, bytes.len);

        const data_id = self.builder.addData(self.gpa, bytes) catch return error.OutOfMemory;
        try self.tables.data.put(self.gpa, name, data_id.toInt());
        try self.tables.data_byte_len.put(self.gpa, name, @intCast(bytes.len));
    }

    /// Charge `len` generated bytes against the document's budget; refuse,
    /// located on the generator form, once it is spent.
    fn chargeGenerated(self: *Emitter, r: *const Reader, shape_form: NodeIndex, shape: shapes.ShapeType, len: usize) Error!void {
        self.generated_bytes += len;
        if (self.generated_bytes <= MAX_GENERATED_BYTES) return;
        self.diagnose(.sjon, self.locate(r, shape_form), "", "({s} …) brings the document's generated mesh data to {d} bytes, past the {d} MiB budget — a payload is data in a PNG; reuse one (data …) entry instead of generating the mesh again", .{ @tagName(shape), self.generated_bytes, MAX_GENERATED_BYTES / (1024 * 1024) });
        return error.ValidationError;
    }

    /// Emit a static `(data :name … (wasm-data :file … :func … :returns …))` mesh
    /// generator (port of legacy `resources.emitWasmData`): read the WASM file,
    /// embed it, `init_wasm_module`, and record a `wasm_mesh_data` entry so a buffer's
    /// `:data` can size it and fill it at create time. The
    /// init_wasm_module emits here in the data phase, so it is the first create-call
    /// in the log (matching the legacy `emitData` position). IO unavailable → emit error.
    fn emitWasmMeshData(self: *Emitter, r: *const Reader, name: []const u8, form: NodeIndex) Error!void {
        std.debug.assert(name.len > 0);
        const url = try self.requiredString(r, form, "file");
        const func = try self.requiredSymbol(r, form, "func");
        const returns = try self.requiredString(r, form, "returns");
        const byte_size = values.wgslReturnByteSize(returns) orelse {
            self.diagnose(.sjon, self.locate(r, form), "", "(wasm-data …) declares :returns '{s}', which is not a WGSL type the emitter can size", .{returns});
            return error.EmitError;
        };

        const wasm_bytes = self.readFile(url, MAX_DATA_FILE_BYTES, .data) catch |e| return self.unreadableFile(r, form, url, MAX_DATA_FILE_BYTES, .data, e);
        defer self.gpa.free(wasm_bytes);
        const data_id = self.builder.addData(self.gpa, wasm_bytes) catch return error.OutOfMemory;

        const module_id = try self.tables.wasm_modules.allocAnonymous();
        self.builder.getEmitter().initWasmModule(self.gpa, module_id, data_id.toInt()) catch return error.OutOfMemory;

        const func_name_id = self.builder.internString(self.gpa, func) catch return error.OutOfMemory;
        try self.tables.wasm_mesh_data.put(self.gpa, name, .{
            .module_id = module_id,
            .func_name_id = func_name_id.toInt(),
            .byte_size = byte_size,
        });
    }

    /// Emit `(data :name … (bytes :file "…"))` or `(… (bytes :base64 "…"))`:
    /// the author's bytes, verbatim.
    ///
    /// Two things separate it from `emitBlobData` below and they are the whole
    /// form. It writes NO `[mime_len][mime]` prefix, and it records
    /// `data_byte_len`, so a `(buffer :data …)` sizes and fills from it — which
    /// a blob deliberately cannot. That pair is what a host baking a table at
    /// compile time needs and what nothing else offered
    /// (docs/plans/asks/01-host-baked-data-bytes.md).
    ///
    /// The schema's `exactly-one` group settles which key is present, so the
    /// third branch here is unreachable through the validator and exists for
    /// the emitter's own callers.
    fn emitRawBytesData(self: *Emitter, r: *const Reader, name: []const u8, form: NodeIndex) Error!void {
        std.debug.assert(name.len > 0);
        std.debug.assert(r.tree.tagOf(form) == .form);

        const bytes: []u8 = if (r.string(form, "file")) |url|
            self.readFile(url, MAX_DATA_FILE_BYTES, .data) catch |e|
                return self.unreadableFile(r, form, url, MAX_DATA_FILE_BYTES, .data, e)
        else if (r.string(form, "base64")) |text|
            try self.decodeBase64(r, form, name, text)
        else {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) has a `(bytes …)` with neither `:file` nor `:base64`", .{name});
            return error.ValidationError;
        };
        defer self.gpa.free(bytes);

        // Zero bytes would size a buffer at zero and fill it with nothing, which
        // is a black canvas with no error. Refuse, the way a data WASM with an
        // unresolvable `l` is refused rather than believed (`wasm_data.zig`).
        if (bytes.len == 0) {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) `(bytes …)` decoded to zero bytes — a data entry with no bytes cannot size or fill a buffer", .{name});
            return error.ValidationError;
        }
        std.debug.assert(bytes.len <= MAX_DATA_FILE_BYTES);

        const data_id = self.builder.addData(self.gpa, bytes) catch return error.OutOfMemory;
        try self.tables.data.put(self.gpa, name, data_id.toInt());
        try self.tables.data_byte_len.put(self.gpa, name, @intCast(bytes.len));
    }

    /// Decode `(bytes :base64 "…")` into caller-owned bytes.
    ///
    /// ASCII whitespace is stripped first, so a wrapped triple-quoted literal
    /// works and a generated document diffs by line rather than as one very long
    /// line. `std.base64.standard` itself rejects whitespace, which is why the
    /// strip cannot be skipped.
    ///
    /// Complexity: O(n) in the literal's length, one pass and one allocation each.
    fn decodeBase64(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, text: []const u8) Error![]u8 {
        std.debug.assert(name.len > 0);
        std.debug.assert(r.tree.tagOf(form) == .form);

        var compact: std.ArrayList(u8) = .empty;
        defer compact.deinit(self.gpa);
        compact.ensureTotalCapacity(self.gpa, text.len) catch return error.OutOfMemory;
        for (text) |ch| switch (ch) {
            ' ', '\t', '\n', '\r' => {},
            else => compact.appendAssumeCapacity(ch),
        };

        const decoder = std.base64.standard.Decoder;
        const len = decoder.calcSizeForSlice(compact.items) catch |e| {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) `:base64` is not valid base64 ({s}) — {d} non-whitespace characters, which must be a multiple of 4 with standard `+/` and `=` padding", .{ name, @errorName(e), compact.items.len });
            return error.ValidationError;
        };
        if (len > MAX_DATA_FILE_BYTES) {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) `:base64` decodes to {d} bytes, over the {d}-byte limit", .{ name, len, MAX_DATA_FILE_BYTES });
            return error.ValidationError;
        }

        const out = self.gpa.alloc(u8, len) catch return error.OutOfMemory;
        errdefer self.gpa.free(out);
        decoder.decode(out, compact.items) catch |e| {
            self.diagnose(.sjon, self.locate(r, form), "", "(data :name {s}) `:base64` is not valid base64 ({s}) — the length is right but a character is not in the standard alphabet", .{ name, @errorName(e) });
            return error.ValidationError;
        };
        return out;
    }

    /// Emit a blob `(data :name … :file "path" :mime "…")` (port of legacy
    /// `resources.emitBlobData`): read the image file relative to `base_dir` and
    /// embed it as `[mime_len:u8][mime][file bytes]` in the data section. Recorded
    /// in `data_ids` only (not `data_byte_len`) — a blob can't size a buffer; it is
    /// the source for an (image-bitmap …). An unreadable file is the same located
    /// refusal the other three file readers give (`unreadableFile`, on the form);
    /// it used to be an UNLOCATED headline, which `--json` drops from the array.
    fn emitBlobData(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, url: []const u8, mime: []const u8) Error!void {
        std.debug.assert(name.len > 0);
        const file_data = self.readFile(url, MAX_DATA_FILE_BYTES, .data) catch |e| return self.unreadableFile(r, form, url, MAX_DATA_FILE_BYTES, .data, e);
        defer self.gpa.free(file_data);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.gpa);
        const mime_len: u8 = @intCast(@min(mime.len, 255));
        try bytes.append(self.gpa, mime_len);
        try bytes.appendSlice(self.gpa, mime[0..mime_len]);
        try bytes.appendSlice(self.gpa, file_data);

        const data_id = self.builder.addData(self.gpa, bytes.items) catch return error.OutOfMemory;
        try self.tables.data.put(self.gpa, name, data_id.toInt());
    }

    /// Emit an `(image-bitmap :name … :data <data-ref>)`: the `:data` blob must
    /// already be in `data_ids` (the data phase runs first). Mirrors the legacy
    /// `resources.emitImageBitmaps` — a decode-on-CPU step whose result a
    /// (copy-external-image-to-texture …) uploads to a texture.
    fn emitImageBitmap(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const data_name = try self.requiredSymbol(r, form, "data");
        const blob_data_id = self.tables.data.get(data_name) orelse return self.unresolvedRef(r, form, "the (data …) blob", data_name);

        const bitmap_id = try self.reserveId(r, form, .image_bitmaps, name);
        self.builder.getEmitter().createImageBitmap(self.gpa, bitmap_id, blob_data_id) catch return error.OutOfMemory;
    }

    /// Which lowering stage produced this MODULE form, for the identity
    /// table's `lowerer` column. This is module provenance, not buffer
    /// provenance: `provenanceChain` is source-first, so `chain[0]` is the
    /// first hook that rewrote the authored form, NOT the terminal writer of
    /// the buffer the module is later bound to. Authored modules come from the
    /// document itself (or an `(import …)`ed document's composed region);
    /// lowered modules name their first hook. A missing chain, or an id this
    /// build does not know, is `.unknown_hook` — NOT `.pass_hook`, because the
    /// table must not claim a hook it cannot name. No hook emits a
    /// shader-module directly under `pngine/draw-v1` (the draw graph references
    /// the author's modules), so there is no `.draw_graph` arm; a future
    /// producer falls to `.unknown_hook` until it is taught here. The ids come
    /// from `hooks.zig`'s published hook values, never duplicated here.
    fn lowererOf(self: *const Emitter, r: *const Reader, form: NodeIndex) identity.Lowerer {
        const from_hook = self.has_low and r == @as(*const Reader, &self.low);
        if (!from_hook) {
            if (self.composed) |c| {
                const span = r.tree.spanOf(form);
                if (c.localise(span.start).path.len > 0) return .import;
            }
            return .authored;
        }
        var chain_buf: [sjon.Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;
        const chain = self.result.provenanceChain(form, &chain_buf);
        if (chain.len == 0) return .unknown_hook;
        const hook_id = chain[0].hook_id;
        if (std.mem.eql(u8, hook_id, hooks.mip_chain_v1.id)) return .mips_hook;
        if (std.mem.eql(u8, hook_id, hooks.pass_v1.id) or
            std.mem.eql(u8, hook_id, hooks.init_v1.id) or
            std.mem.eql(u8, hook_id, hooks.select_v1.id)) return .pass_hook;
        return .unknown_hook;
    }

    fn emitShaderModule(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        // The ROOT's own text: `:code` inline, or a `:file` read through the
        // resolver. The schema's exclusive-group guarantees exactly one.
        var own_owned: ?[]u8 = null;
        defer if (own_owned) |b| self.gpa.free(b);
        var root_origin: fragments.Origin = .{ .inline_code = name };
        const own_text: []const u8 = if (r.string(form, "code")) |c| blk: {
            // Inline root text: keep the exact document position of its first
            // line, so a WGSL line can be translated back to the .sjon line
            // the author edits (G2). A lowered/synthetic form falls back.
            root_origin = self.inlineOrigin(r, form, name);
            break :blk c;
        } else blk: {
            const path = try self.requiredString(r, form, "file");
            const bytes = self.readFile(path, MAX_WGSL_FILE_BYTES, .wgsl) catch |e| {
                const node = r.authorNode(form, "file") orelse form;
                return self.unreadableFile(r, node, path, MAX_WGSL_FILE_BYTES, .wgsl, e);
            };
            own_owned = bytes;
            root_origin = .{ .file = path };
            break :blk bytes;
        };

        // ASSEMBLY. The imports' text in dependency order, then the root's —
        // and that whole text is what everything below sees. A root with no
        // imports takes the fast path and IS its own text, which is why every
        // pre-existing golden is byte-identical.
        const imports = try self.symbolList(r, form, "imports");
        var assembled = try self.assembleRoot(r, form, name, root_origin, own_text, imports);
        defer assembled.deinit(self.gpa);
        const code = assembled.text;

        // The payload-requirement scan runs on the assembled text: a feature a
        // fragment enables is a feature the module needs, and a fragment
        // nothing imports never reaches here.
        try self.collectFeatures(code);

        // Inline math constants (PI/TAU/E) so the WGSL matches the legacy path.
        const subst = values.substituteMathConstants(self.gpa, code) catch return error.OutOfMemory;
        defer if (subst) |s| self.gpa.free(s);
        const authored = subst orelse code;

        // CONST-04: substitute any `(constant …)` values BEFORE validation, so
        // wgslender validates — and every downstream check reflects — the text
        // that actually ships. A specialised value can be invalid where the
        // override was fine (`@workgroup_size(0)`), and that error has to be
        // reachable. The rewrite is line-preserving, so wgslender's line:col
        // still lands on the author's own code.
        const specialised = try self.specialiseModule(name, authored);
        defer if (specialised) |s| self.gpa.free(s);
        const source = specialised orelse authored;

        // ORDERING IS LOAD-BEARING: validate the author's text, ship/stash the
        // minified text. wgslender's diagnostics carry line and column, and
        // minified WGSL is one long line — validating after minification would
        // point every error at 1:n of bytes the author never wrote. This call
        // used to sit below `createShaderModule`, which was harmless only while
        // the shipped bytes and the validated bytes were the same slice.
        // R8: while this module is being validated, a wgslender `line:col` is a
        // position in the ASSEMBLED text, and only the assembly knows which
        // fragment wrote that line. Park it where `reportShaderError` can read
        // it, and clear it after — a module with no imports leaves it null and
        // every diagnostic is reported exactly as it was before fragments
        // existed.
        // `rows.len > 0` is "this text came from more than one place". A
        // `:file` ROOT with no imports has one place, but it is not the
        // document either: its line 7 is line 7 of the .wgsl, and the unmapped
        // path reports that as a position in the .sjon — an editor squiggles
        // line 7 of a document the author never wrote the code in, and the
        // `--json` entry carries no `file` key to say otherwise. Map it too, so
        // "where did this line come from" has the same answer with and without
        // an `:imports` list (§438). An INLINE root with no imports is mapped
        // for the same reason now that its exact document line is known: the
        // no-rows fast path still answers through `root_origin`, so this costs
        // no allocation and every pre-fragments document keeps its bytes.
        self.assembling = if (assembled.rows.len > 0 or root_origin.isFile() or root_origin.hasDocumentPos()) &assembled else null;
        defer self.assembling = null;
        const validated = if (self.validate_shaders) try self.validateShader(name, source) else false;

        // Minify (when asked) and reflect, in ONE wgslender parse. What this
        // returns is the module's post-emission truth: the bytes that ship and
        // the reflection OF those bytes. Every reflected check downstream reads
        // it, so a stash holding the author's text while the payload holds the
        // minified text would describe a shader that is not in the file.
        var analysis = try self.analyzeModule(name, source);
        errdefer freeModuleAnalysis(self.gpa, &analysis);

        // The WGSL table holds MAX_WGSL_MODULES entries and `add` asserts the
        // bound — an invariant for the emitter to uphold here, where the
        // document can be told which module broke it, not a trap for the
        // 1,025th `(shader-module …)` to hit.
        if (self.builder.wgsl_table.count() >= bytecode.format.MAX_WGSL_MODULES) {
            self.diagnose(.sjon, self.locate(r, form), "", "shader module '{s}' is module #{d}, but a payload's WGSL table holds at most {d} modules", .{ name, self.builder.wgsl_table.count() + 1, bytecode.format.MAX_WGSL_MODULES });
            return error.ValidationError;
        }
        const data_id = self.builder.addData(self.gpa, analysis.wgsl) catch return error.OutOfMemory;
        _ = self.builder.addWgsl(self.gpa, data_id.toInt(), &.{}) catch return error.OutOfMemory;
        const shader_id = try self.reserveId(r, form, .shaders, name);
        self.builder.getEmitter().createShaderModule(self.gpa, shader_id, data_id.toInt()) catch return error.OutOfMemory;

        // Entry points come from the SAME reflection, so a valid module costs no
        // extra parse for the pipeline existence check. Skipped when the module
        // was rejected (a broken shader cannot reflect meaningfully) — leaving
        // `name` out of `shader_entries`, which every pipeline check bails on.
        if (validated) {
            if (analysis.reflection) |*rd| try self.recordEntryPoints(name, rd);
        }

        // Record the module in EMIT order (+ lowered-ness — the same tree test
        // `locate` uses): the deterministic walk index for populateUniformTable.
        // BEFORE the put, so the put is the last fallible operation in this
        // function — see below.
        try self.tables.shader_order.append(self.gpa, .{ .name = name, .lowerer = self.lowererOf(r, form) });

        // Ownership of `analysis` transfers here, and this is the ONLY place it
        // can. The `errdefer` above covers every fallible step between the build
        // and this line; a failing `put` leaves the map empty, so the errdefer
        // still owns the free. Freeing explicitly in a `catch` here would double
        // free with it, and any fallible statement AFTER this line would too
        // (the map would own the analysis while the errdefer freed it) — which
        // is why the order append moved above. Keyed by module name (a stable
        // source slice, unique per schema cross-ref), mirroring `tables.shaders`.
        //
        // The key is unique because the validator says so: a second module of
        // this name — including a hand-written `main__shader` colliding with the
        // `pngine/pass-v1`-synthesized one — is a `duplicate_cross_ref_target`
        // reject that never reaches emit (pinned here by
        // `examples/invalid/pass_shader_name_collision.sjon`). Restated as an
        // assert because the guard lives in another repo and an overwrite would
        // leak the whole displaced `ModuleAnalysis` — dup'd WGSL text plus a
        // wgslender arena — silently (LEAK-10 C).
        const gop = self.tables.shader_analysis.map.getOrPut(self.gpa, name) catch return error.OutOfMemory;
        std.debug.assert(!gop.found_existing);
        gop.value_ptr.* = analysis;
    }

    /// CONST-04: apply this module's `(constant …)` values to its WGSL, or null
    /// when it has none — which is every module in the corpus today, so the
    /// common path allocates nothing and reflects nothing extra.
    ///
    /// The one module that DOES carry constants pays a second parse: the rewrite
    /// needs the `override` declaration spans, which only a reflection of the
    /// unmodified source can give. That is a deliberate exception to the
    /// one-parse-per-module budget (min1-02), bought by the modules that opt in
    /// rather than charged to every module.
    ///
    /// A refusal here is the AUTHOR's error, not infrastructure: an unknown
    /// override name or a value its declared type cannot hold. Both are located
    /// on the `(constant …)` form rather than the shader module, because that is
    /// the text to change.
    fn specialiseModule(self: *Emitter, name: []const u8, source: []const u8) Error!?[]u8 {
        const specs = try self.specsFor(name);
        defer self.gpa.free(specs);
        if (specs.len == 0) return null;
        if (source.len == 0) return null; // nothing to rewrite; the empty-module path warns already

        var spec_err: ?reflect.wgslender_native.SpecialiseError = null;
        return reflect.wgslender_native.specialiseOverrides(self.gpa, source, specs, &spec_err) catch |e| {
            const se = spec_err orelse {
                // No cause recorded ⇒ an allocation failure, not an authoring
                // error. Propagate it as one.
                return if (e == error.OutOfMemory) error.OutOfMemory else error.EmitError;
            };
            switch (se) {
                .unknown => |oname| {
                    const loc = if (self.constantRef(name, oname)) |ref| self.locate(ref.reader, ref.idx) else null;
                    self.diagnose(.wgsl, loc, "", "shader module '{s}' declares no override '{s}' to specialise", .{ name, oname });
                },
                .type_mismatch => |tm| {
                    const loc = if (self.constantRef(name, tm.name)) |ref| self.locate(ref.reader, ref.idx) else null;
                    self.diagnose(.wgsl, loc, "", "override '{s}' of shader module '{s}' is declared '{s}', which cannot hold the given value", .{ tm.name, name, tm.typ });
                },
            }
            return error.ValidationError;
        };
    }

    /// Build one module's `ModuleAnalysis`: the bytes to ship, and ONE
    /// reflection of exactly those bytes.
    ///
    /// Under `--minify` both halves come out of a SINGLE wgslender parse —
    /// `minifyAndReflect` maps reflection onto the minified names, which is
    /// precisely what the invariant needs ("reflect what ships"), so the
    /// reflection is free. Otherwise it is one `reflectNative` of the source.
    /// Either way: one parse per module, where four used to be.
    ///
    /// Never fatal. A minify failure is INFRA, not author error: the module
    /// already passed validation above, so the emit proceeds with the original
    /// bytes and warns. A reflect failure yields a null `reflection`, which the
    /// consumers read as "no reflected checks for this module".
    ///
    /// Three names survive minification, and pngine binds by all three: entry
    /// points (marked API-facing before DCE), `@group`/`@binding` vars
    /// (`mangle_external_bindings` defaults false), and uniform struct MEMBER
    /// names (gpu.js keys `setUniform` by bare field name). Everything else is
    /// unreachable by name from outside the shader, so `keep_names` is null.
    fn analyzeModule(self: *Emitter, name: []const u8, source: []const u8) Error!ModuleAnalysis {
        std.debug.assert(name.len > 0); // schema-required cross-ref key

        if (self.minify_shaders and source.len > 0) {
            if (reflect.wgslender_native.minifyAndReflectNative(self.gpa, source, null)) |result| {
                var r = result;
                // Non-empty in, empty out means a comment/whitespace-only module
                // or a wgslender edge case. Ship the original rather than an
                // empty module: emitting nothing where the author wrote
                // something is a behaviour change no size win justifies.
                if (r.code.len > 0) return .{ .wgsl = r.code, .reflection = r.reflection };
                self.gpa.free(r.code);
                r.reflection.deinit();
            } else |_| {
                self.warnMinifyInfraFailed(name);
            }
        }

        // `source` borrows `subst`/the tree, both of which outlive this call but
        // not the emit — the map owns its bytes.
        const owned = self.gpa.dupe(u8, source) catch return error.OutOfMemory;
        errdefer self.gpa.free(owned);
        // `reflectNative` asserts a non-empty source; an empty module simply has
        // nothing to reflect and contributes no checks.
        if (owned.len == 0) return .{ .wgsl = owned, .reflection = null };
        const rd = reflect.wgslender_native.reflectNative(self.gpa, owned) catch {
            self.warnReflectInfraFailed(name);
            return .{ .wgsl = owned, .reflection = null };
        };
        return .{ .wgsl = owned, .reflection = rd };
    }

    /// The cached reflection for `module`, or null when there is none: unknown
    /// module, empty module, or a reflect-infra failure (already warned ONCE at
    /// `analyzeModule` — the callers stay quiet rather than repeating it per
    /// pipeline). Every gated join reads through here, so "we have no reflection
    /// for this module" is a state the code names instead of an `orelse return`
    /// that silently skipped a check.
    pub fn reflectionOf(self: *const Emitter, module: []const u8) ?*const reflect.ReflectionData {
        const analysis = self.tables.shader_analysis.map.getPtr(module) orelse return null;
        if (analysis.reflection) |*rd| return rd;
        return null;
    }

    /// The WGSL text this module ships (the minified text when `--minify`), for
    /// the source-level checks that cannot trust a reflection list. Null when
    /// the module is unknown — the same state `reflectionOf` names.
    fn moduleWgsl(self: *const Emitter, module: []const u8) ?[]const u8 {
        const analysis = self.tables.shader_analysis.map.getPtr(module) orelse return null;
        return analysis.wgsl;
    }

    /// Minify-INFRA failure (wgslender errored on a module that just passed
    /// validation): the module ships as the author wrote it. The payload is
    /// correct, only larger than `--minify` implies — so this warns rather than
    /// failing, and warns rather than going dark, because "minification silently
    /// did nothing" is the precise failure mode that let the flag stay dead.
    ///
    /// Ungated, unlike `warnReflectInfraFailed`: minification is independent of
    /// `validate_shaders`, and its only caller is already behind `minify_shaders`.
    fn warnMinifyInfraFailed(self: *Emitter, name: []const u8) void {
        self.diagnoseWarn(.wgsl, null, name, "shader module '{s}': WGSL minification failed — the module ships UNMINIFIED (the emit is unaffected)", .{name});
    }

    /// Strict-validation pass over one shader module's WGSL (gated on
    /// `validate_shaders`): (1) run wgslender's semantic validator and raise
    /// `ValidationError` on any error-severity diagnostic (catches the
    /// `bad_wgsl_syntax` negative); (2) reflect the module's entry points into
    /// `shader_entries` so the pipeline phases can check that a declared entry
    /// actually exists (catches `missing_entry_point`). An infra failure (not a
    /// WGSL error) is non-fatal — a VALIDATOR failure warns that the module went
    /// unchecked; a post-validation REFLECT failure skips the entry check and
    /// warns too (`warnReflectInfraFailed`) — never blocking an otherwise-valid
    /// emit. Both are REPORTED, not merely tolerated: the reflect path used to
    /// lean on populateUniformTable's table-drop warning, which covers only this
    /// one of the four reflect sites.
    fn validateShader(self: *Emitter, name: []const u8, code: []const u8) Error!bool {
        std.debug.assert(self.validate_shaders); // call site (emitShaderModule) gates
        if (code.len == 0) return false;

        // Under `lint_shaders` one `lintNative` call answers both questions —
        // its analysis pass IS the validation pass, so linting costs one parse,
        // not two. Advisories are reported only when the module is otherwise
        // clean: a shader with a real error must be fixed before rule findings
        // are worth reading, and the error path below returns early anyway.
        // `lint_available` is comptime false on wasm (the rule engine is 88 KB
        // the in-browser compiler never uses — the editor lints via
        // wgslender-lsp instead), so this whole branch compiles out there and
        // the plain validate path below is what runs.
        if (self.lint_shaders and reflect.wgslender_native.lint_available) {
            var lr = reflect.wgslender_native.lintNative(self.gpa, code, 0) catch {
                self.warnValidatorInfraFailed(name);
                return false;
            };
            defer lr.deinit();
            if (self.reportShaderError(name, lr.diagnostics)) return false;
            self.reportShaderAdvisories(name, lr.diagnostics, lr.lint);
        } else {
            var vr = reflect.wgslender_native.validateNative(self.gpa, code) catch {
                self.warnValidatorInfraFailed(name);
                return false;
            };
            defer vr.deinit();
            if (self.reportShaderError(name, vr.diagnostics)) return false;
        }
        return true;
    }

    /// Validator-INFRA failure (wgslender errored, not a WGSL diagnostic): the
    /// module compiles completely unchecked — no semantic validation, no
    /// entry-point reflection — so any WGSL error surfaces only at runtime in
    /// the browser. Warn instead of going dark; no gate needed, every caller is
    /// already behind `validate_shaders`.
    fn warnValidatorInfraFailed(self: *Emitter, name: []const u8) void {
        self.diagnoseWarn(.wgsl, null, name, "shader module '{s}': WGSL validation infrastructure failed — the module was NOT validated (shader errors will only surface at runtime)", .{name});
    }

    /// `warnValidatorInfraFailed`'s counterpart for a post-validation REFLECT
    /// failure. Control flow is unchanged and deliberately so: reflection feeds
    /// *advisory* cross-checks (entry-point existence, workgroup size, vertex
    /// attributes, fragment targets), and a reflect failure must never block an
    /// otherwise-valid emit. What was wrong is that it was also SILENT — the
    /// realistic trigger is OOM inside wgslender, and only one of the sites had a
    /// downstream warn to lean on, so the compiler could emit an artifact with
    /// every reflected check quietly skipped.
    ///
    /// ONE call site now (`analyzeModule`), where there were four — each of
    /// which had to pass its own description of what it was about to skip.
    /// Reflection happens once per module, so the failure is a property of the
    /// module rather than of whichever check noticed first, and the message can
    /// simply name them all.
    ///
    /// Gated internally: `analyzeModule` runs unconditionally (the uniform table
    /// must populate on the golden/parity path, where validation is off), and
    /// several Emitter tests assert exact `warningCount` values on that path.
    fn warnReflectInfraFailed(self: *Emitter, name: []const u8) void {
        if (!self.validate_shaders) return;
        self.diagnoseWarn(.wgsl, null, name, "shader module '{s}': WGSL reflection failed — entry-point, @workgroup_size, vertex-attribute, fragment-target and uniform-table checks were ALL SKIPPED for this module (the emit is unaffected)", .{name});
    }

    /// Report the first error-severity diagnostic, if any. Returns true when the
    /// module is rejected, so the caller skips reflection.
    fn reportShaderError(self: *Emitter, name: []const u8, diagnostics: []const reflect.wgslender_native.ValidationDiagnostic) bool {
        for (diagnostics) |d| {
            if (d.severity != .@"error") continue;
            // R8: an assembled module's line belongs to one of its fragments or
            // to the root. Report it against THAT form, at a line local to it,
            // because the author never wrote the assembled text and a line
            // number in it means nothing to them.
            if (self.assembling) |a| {
                if (self.reportAssembledError(a, name, d)) return true;
            }
            // Surface the first error-severity diagnostic (correctly labeled)
            // rather than the generic "SJON validation failed": to stderr for the
            // CLI human and, when a sink is attached, into the editor's WGSL view
            // (the `name` module tag routes it, shader-relative line/col). One
            // representative located entry per shader module — consistent with the
            // rest of the emit-time checks (one squiggle per offending form); the
            // WGSL view's squiggles (wgslender-lsp) carry the remaining diagnostics.
            self.diagnose(
                .wgsl,
                .{ .line = d.line, .col = d.column, .end_line = d.end_line, .end_col = d.end_column },
                name, // WGSL module tag → routes the squiggle to the editor's WGSL view
                "WGSL error in shader module '{s}' at {d}:{d}: {s}",
                .{ name, d.line, d.column, d.message },
            );
            // F5 collect-across-forms: record the reject and stop validating THIS
            // module (a broken shader can't reflect meaningfully), but DON'T halt
            // the walk — `run()` checks `shader_error_count` after the whole
            // shader-module phase so a second broken module still reports. Skipping
            // reflection leaves `name` out of `shader_entries`, and every pipeline
            // check bails on an unknown/unreflected module (never a false reject).
            self.shader_error_count += 1;
            return true;
        }
        return false;
    }

    /// R8's body: attribute one WGSL error on an assembled module to the form
    /// that actually wrote the line.
    ///
    /// The `shader` tag names the ORIGIN — the fragment, or the root — because
    /// that tag is what routes a squiggle to a region in the editor, and the
    /// region the author has open is the fragment's own `:code`. The line and
    /// column are local to that form's text for the same reason.
    ///
    /// A FILE origin has no document position at all, so the message carries
    /// `path:line:col` and the entry carries the same `file` + file-local
    /// line/column (README D5's upgrade), never a squiggle pointed at the
    /// document. Inline text in the document adds its exact document line;
    /// inline text in an IMPORTED document names that document and the
    /// position inside it, with the form-local position as context.
    ///
    /// **A fragment's defect is reported once per compile, not once per root
    /// that imports it.** `Diag` is a bounded push with no deduplication and
    /// `reportShaderError` reports one error per module, so N roots over one
    /// broken fragment would spend N of the sink's 64 entries saying the same
    /// thing — and crowd out every other module's own errors. The `reported`
    /// bit on the fragment is what stops that. It does NOT suppress a root's
    /// own errors: only the fragment's row is marked.
    ///
    /// Returns true when it reported (and counted) the error.
    fn reportAssembledError(
        self: *Emitter,
        a: *const fragments.Assembled,
        name: []const u8,
        d: reflect.wgslender_native.ValidationDiagnostic,
    ) bool {
        const at = a.locate(d.line);
        const is_root = at.is_root;

        if (!is_root) {
            if (self.frags.find(at.name)) |f| {
                if (f.reported) {
                    // Already said once, about this same fragment. Count the
                    // module as broken — it is — but do not repeat the message.
                    self.shader_error_count += 1;
                    return true;
                }
                f.reported = true;
            }
        }

        const span_lines: u32 = if (d.end_line >= d.line) d.end_line - d.line else 0;
        const doc_file = at.origin.docFile();
        if (at.origin.isFile()) {
            // Text that lives in a file: the message already names the path and
            // the line inside it, and the structured entry says the same thing
            // (`file` + file-local line/column) instead of dropping the
            // location. A machine reader loses nothing the human sees (G3).
            self.diagnose(
                .wgsl,
                .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column, .file = at.origin.name() },
                at.name,
                "WGSL error in '{s}' at {d}:{d} (assembled into shader module '{s}'): {s}",
                .{ at.origin.name(), at.line, d.column, name, d.message },
            );
        } else if (doc_file.len != 0) {
            // Inline text authored by an IMPORTED document: name the file the
            // text actually came from, with the line/column inside it, and keep
            // the form-local position as context. The importer never stands in
            // for the location (G1).
            const doc_line = at.origin.docLine(at.line).?;
            const doc_col = at.origin.docColumn(at.line, d.column);
            // The source span moves with the text on its FIRST line; a span
            // that reaches a later line ends where that line starts, so its
            // end column is the local one.
            const end_col = if (span_lines == 0) doc_col + (d.end_column -| d.column) else d.end_column;
            if (is_root) {
                self.diagnose(
                    .wgsl,
                    .{ .line = doc_line, .col = doc_col, .end_line = doc_line + span_lines, .end_col = end_col, .file = doc_file },
                    at.name,
                    "WGSL error in '{s}' at {d}:{d} (shader module '{s}' at {d}:{d}): {s}",
                    .{ doc_file, doc_line, doc_col, at.name, at.line, d.column, d.message },
                );
            } else {
                self.diagnose(
                    .wgsl,
                    .{ .line = doc_line, .col = doc_col, .end_line = doc_line + span_lines, .end_col = end_col, .file = doc_file },
                    at.name,
                    "WGSL error in '{s}' at {d}:{d} (fragment '{s}' at {d}:{d}; assembled into shader module '{s}'): {s}",
                    .{ doc_file, doc_line, doc_col, at.name, at.line, d.column, name, d.message },
                );
            }
        } else if (at.origin.docLine(at.line)) |doc_line| {
            // Inline text in the document the command named: keep the
            // shader-relative position and add the exact line in the document
            // the author edits, in the same `document line N` form the repo
            // uses for a finding whose text lives inside a form (G2).
            if (is_root) {
                self.diagnose(
                    .wgsl,
                    .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column },
                    at.name,
                    "WGSL error in shader module '{s}' at {d}:{d} (document line {d}): {s}",
                    .{ at.name, at.line, d.column, doc_line, d.message },
                );
            } else {
                self.diagnose(
                    .wgsl,
                    .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column },
                    at.name,
                    "WGSL error in fragment '{s}' at {d}:{d} (document line {d}; assembled into shader module '{s}'): {s}",
                    .{ at.name, at.line, d.column, doc_line, name, d.message },
                );
            }
        } else {
            // No document position (a synthetic lowered form): the old
            // shader-relative message, unchanged.
            self.diagnose(
                .wgsl,
                .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column },
                at.name,
                "WGSL error in {s} '{s}' at {d}:{d} (assembled into shader module '{s}'): {s}",
                .{ if (is_root) "shader module" else "fragment", at.name, at.line, d.column, name, d.message },
            );
        }
        self.shader_error_count += 1;
        return true;
    }

    /// Report advisory findings for an otherwise-valid module: wgslender's
    /// warning-severity VALIDATOR diagnostics (uniformity `E0700`–`E0703` and
    /// friends), which `validateShader` drops on the default path, followed by
    /// the `@wgslender/recommended` LINT findings.
    ///
    /// Both are warnings by construction — nothing here touches
    /// `shader_error_count`, so no advisory can fail a compile. Each carries its
    /// shader-relative location and the `name` module tag, so the editor routes
    /// the squiggle into its WGSL view exactly like an error.
    fn reportShaderAdvisories(
        self: *Emitter,
        name: []const u8,
        validator: []const reflect.wgslender_native.ValidationDiagnostic,
        lint: []const reflect.wgslender_native.ValidationDiagnostic,
    ) void {
        std.debug.assert(self.lint_shaders); // only the opt-in path reports these
        for (validator) |d| {
            if (d.severity != .warning) continue; // errors handled; info/note/hint are noise here
            self.warnShaderDiagnostic(name, d, "WGSL warning");
        }
        for (lint) |d| {
            if (d.severity == .@"error") continue; // recommended pack is all warnings; belt-and-braces
            self.warnShaderDiagnostic(name, d, "WGSL lint");
        }
    }

    /// One advisory line. `kind` labels the source ("WGSL warning" vs "WGSL
    /// lint") so a reader can tell a spec-level complaint from a style rule, and
    /// the rule/error code rides along when wgslender supplies one.
    fn warnShaderDiagnostic(
        self: *Emitter,
        name: []const u8,
        d: reflect.wgslender_native.ValidationDiagnostic,
        comptime kind: []const u8,
    ) void {
        // R8 for advisories, the same as `reportShaderError` does for errors.
        // Without it a lint finding on an imported fragment is reported against
        // the ROOT, at a line in text the author never wrote — and once per
        // importing root, so a fragment imported into three modules said the
        // same thing three times at the same meaningless line.
        if (self.assembling) |a| {
            if (self.warnAssembledDiagnostic(a, name, d, kind)) return;
        }
        const loc: Diag.Located = .{ .line = d.line, .col = d.column, .end_line = d.end_line, .end_col = d.end_column };
        if (d.code.len > 0) {
            self.diagnoseWarn(.wgsl, loc, name, kind ++ " in shader module '{s}' at {d}:{d}: {s} ({s})", .{ name, d.line, d.column, d.message, d.code });
        } else {
            self.diagnoseWarn(.wgsl, loc, name, kind ++ " in shader module '{s}' at {d}:{d}: {s}", .{ name, d.line, d.column, d.message });
        }
    }

    /// `reportAssembledError`'s counterpart for an advisory: attribute it to the
    /// form that wrote the line, and say it once.
    ///
    /// Three differences from the error path, all of them because an advisory is
    /// not fatal and there are many per module rather than one:
    ///
    ///  - **The root's own findings are mapped too, and still reported.** The
    ///    error path can return early on a root because it reports one error and
    ///    stops; here a root's line still has to be corrected from the assembled
    ///    text to the root's own, so `locate` runs for every finding and only the
    ///    message shape differs.
    ///  - **Dedup is per finding, not per fragment.** `Fragment.reported` is one
    ///    bit and is the ERROR path's; reusing it would let a lint finding
    ///    silence a later error on the same fragment, and would hide a
    ///    fragment's second distinct advisory.
    ///  - **Nothing is counted.** No `shader_error_count`, by construction.
    ///
    /// Returns true when it handled the diagnostic (reported it, or suppressed a
    /// repeat), false to fall through to the unmapped path.
    fn warnAssembledDiagnostic(
        self: *Emitter,
        a: *const fragments.Assembled,
        name: []const u8,
        d: reflect.wgslender_native.ValidationDiagnostic,
        comptime kind: []const u8,
    ) bool {
        const at = a.locate(d.line);
        const is_root = at.is_root;

        // A root's own finding belongs to this module alone, so it is never
        // deduplicated — two modules reporting the same rule at the same local
        // line are two separate findings about two separate roots.
        if (!is_root and self.advisorySeen(at.origin.name(), at.line, d.column, d.code)) return true;
        if (!is_root and (std.mem.eql(u8, d.code, UNUSED_DECLARATION) or
            std.mem.eql(u8, d.code, UNREACHED_DECLARATION)))
        {
            // A library declaration this module does not reach is not a finding
            // ABOUT this module. The author did not write it, cannot fix it by
            // editing their own text, and importing a library to use part of it
            // is the normal case, not a mistake: a fragment that declares a
            // struct, a helper and a constant is used partially by design.
            //
            // No file is named here on purpose. The example this comment used to
            // give was split into two files the week it was written (§402), and
            // a rule does not depend on which library happens to be coarse.
            //
            // Both reachability codes, because they are one rule cut in two by
            // the library's own shape: a helper the document never reaches is
            // `W0001` if no other unreached declaration names it and `W0002` if
            // one does. Suppressing only the first left the tail of every dead
            // chain reported — 22 of the corpus's 27 `W0002` findings had a
            // fragment origin, all of them the same non-finding.
            //
            // Narrow on purpose. Only these two rules, and only for a NON-root
            // origin: an unreached declaration in the root's own text is the
            // author's, and every other rule (shadowing, magic numbers, a
            // binding nothing reaches) is a real finding wherever the text came
            // from. `W0002` in particular stays reported on a `(pass …)`, whose
            // prelude is root text: pitfall 103 rests on it.
            //
            // This is what the origin mapping bought. Before it there was no way
            // to tell whose declaration it was — the finding arrived tagged with
            // the root, at a line in assembled text.
            if (self.diag) |dg| dg.suppressed += 1;
            return true;
        }

        const span_lines: u32 = if (d.end_line >= d.line) d.end_line - d.line else 0;
        // The rule code as a ready-to-print suffix. A format string must be
        // comptime, and whether there IS a code is not, so the branch lives here
        // rather than in three pairs of near-identical literals. An unformattable
        // code degrades to no suffix; it never costs the finding.
        var code_buf: [32]u8 = undefined;
        const code_str: []const u8 = if (d.code.len > 0)
            std.fmt.bufPrint(&code_buf, " ({s})", .{d.code}) catch ""
        else
            "";

        if (at.origin.isFile()) {
            // The position is real, it is just real in ANOTHER file — so it
            // travels with the path that makes it meaningful (`Located.file`,
            // README D5) rather than being dropped.
            //
            // The error path drops it, and is right to: a refusal surfaces
            // through the headline either way. An advisory has no headline, so
            // dropping it means a `--strict` run can exit 1 while `--json`
            // reports an empty `diagnostics` array — "no warnings visible" and
            // "the run failed on warnings" at the same time.
            self.diagnoseWarn(
                .wgsl,
                .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column, .file = at.origin.name() },
                at.name,
                kind ++ " in '{s}' at {d}:{d} (assembled into shader module '{s}'): {s}{s}",
                .{ at.origin.name(), at.line, d.column, name, d.message, code_str },
            );
        } else if (is_root) {
            self.diagnoseWarn(
                .wgsl,
                .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column },
                at.name,
                kind ++ " in shader module '{s}' at {d}:{d}: {s}{s}",
                .{ at.name, at.line, d.column, d.message, code_str },
            );
        } else {
            self.diagnoseWarn(
                .wgsl,
                .{ .line = at.line, .col = d.column, .end_line = at.line + span_lines, .end_col = d.end_column },
                at.name,
                kind ++ " in fragment '{s}' at {d}:{d} (assembled into shader module '{s}'): {s}{s}",
                .{ at.name, at.line, d.column, name, d.message, code_str },
            );
        }
        return true;
    }

    /// Remember one advisory position, and answer whether it was already there.
    /// Linear over a bounded array: the set is capped at `MAX_ADVISORY_KEYS` and
    /// a compile that fills it has already overrun `Diag`'s own cap.
    fn advisorySeen(self: *Emitter, origin: []const u8, line: u32, col: u32, code: []const u8) bool {
        const key = AdvisoryKey.init(origin, line, col, code);
        std.debug.assert(self.advisory_count <= MAX_ADVISORY_KEYS);
        for (self.advisories[0..self.advisory_count]) |k| if (k.eql(key)) return true;
        if (self.advisory_count == MAX_ADVISORY_KEYS) return false; // stop deduping, never start lying
        self.advisories[self.advisory_count] = key;
        self.advisory_count += 1;
        return false;
    }

    /// Record a valid module's reflected entry points so the pipeline phases can
    /// check that a declared `:entry` actually exists.
    fn recordEntryPoints(self: *Emitter, name: []const u8, rd: *const reflect.ReflectionData) Error!void {
        var set: EntrySet = .empty;
        for (rd.entry_points) |ep| {
            if (ep.name.len == 0) continue;
            const dup = self.gpa.dupe(u8, ep.name) catch {
                freeEntrySet(self.gpa, &set);
                return error.OutOfMemory;
            };
            set.put(self.gpa, dup, {}) catch {
                self.gpa.free(dup);
                freeEntrySet(self.gpa, &set);
                return error.OutOfMemory;
            };
        }
        // Same uniqueness invariant (and same silent-leak-on-overwrite risk) as
        // `shader_analysis` above: an overwrite would strand the displaced
        // `EntrySet`'s dup'd entry-point names.
        const gop = self.tables.shader_entries.map.getOrPut(self.gpa, name) catch {
            freeEntrySet(self.gpa, &set);
            return error.OutOfMemory;
        };
        std.debug.assert(!gop.found_existing);
        gop.value_ptr.* = set;
    }

    /// Resolve `node`'s user-source (line, col) span for a diagnostic squiggle, or
    /// null when it has no user location: a lowered/`(pass …)` form (its synthetic tree
    /// is not `src`, so its byte offsets don't map to the user source), or the
    /// golden/parity path (source never threaded). 1-based. F9: the source tree
    /// parses at offset 0, so a `src` span is already a user offset — no manifest
    /// prefix to subtract. Complexity: O(offset).
    pub fn locate(self: *const Emitter, r: *const Reader, node: NodeIndex) ?Diag.Located {
        if (self.user_source.len == 0) return null; // golden/parity: source not threaded
        if (r.tree != self.src.tree) {
            // A lowered tree the HOST pipeline built carries SOURCE spans:
            // `EmittedValue.carry` clones author bytes verbatim, and each
            // emitted form is stamped with its invocation's span (or the
            // `source_span` a hook set, as the select hook does per case), so
            // its offsets index `user_source` and a squiggle is real — that
            // is what "a bad constant in a case is reported on the bytes the
            // author typed" needs. The builder finalizes such trees with an
            // EMPTY source (`buildLoweredTree` → `finalize(&arena, "", …)`),
            // which is the marker; a hand-built lowered tree (tests parse
            // their own text into `lowered_tree`) borrows real source bytes
            // that are not this document's, and stays unlocated.
            const lt = if (self.has_low) &self.result.lowered_tree.? else return null;
            if (r.tree != lt or lt.source.len != 0) return null;
        }
        const span = r.tree.spanOf(node);
        // 05: when the document was composed from imports, `user_source` is the
        // COMPOSITION, so a raw line count would report the line the form ended
        // up on rather than the line its author wrote it on. `localise` maps the
        // offset back into the file it came from; the file is named on the
        // diagnostic exactly as §400 names a fragment's.
        const text, const base, const file = self.localiseSpan(span.start);
        const lc = Diag.lineColOf(text, span.start - base);
        var end_line: u32 = 0;
        var end_col: u32 = 0;
        if (span.end > span.start and span.end - base <= text.len) {
            const lce = Diag.lineColOf(text, span.end - base);
            end_line = lce.line;
            end_col = lce.col;
        }
        std.debug.assert(lc.line >= 1 and lc.col >= 1);
        return .{ .line = lc.line, .col = lc.col, .end_line = end_line, .end_col = end_col, .file = file };
    }

    /// The origin of an inline `:code` string, with the exact document
    /// position its first text line starts at. Falls back to a plain inline
    /// origin when the string's source span cannot be mapped: a synthetic
    /// lowered tree has no source bytes, and a quoted string with escapes
    /// decodes to a different length than the source it was written in.
    fn inlineOrigin(self: *const Emitter, r: *const Reader, form: NodeIndex, name: []const u8) fragments.Origin {
        std.debug.assert(name.len > 0);
        // A lowered tree built by a test borrows real source bytes that are not
        // THIS document's, so its spans do not index `user_source`; `locate`
        // refuses the same case. A host-built lowered tree is finalised with an
        // empty source, and its synthetic `:code` has no position either.
        if (r.tree != self.src.tree and r.tree.source.len != 0) return .{ .inline_code = name };
        const node = r.authorNode(form, "code") orelse return .{ .inline_code = name };
        const start = stringBodyStart(r.tree, node) orelse return .{ .inline_code = name };
        const text, const base, const file = self.localiseSpan(start);
        const lc = Diag.lineColOf(text, start - base);
        return .{ .inline_code_at = .{ .name = name, .file = file, .line = lc.line, .col = lc.col } };
    }

    /// The text a composed-source offset should be counted against, the offset
    /// that text starts at, and the file to name (empty for the author's own
    /// document, which needs no file to explain it).
    ///
    /// Returns the whole source unshifted when nothing was composed, which is
    /// every document that does not import.
    fn localiseSpan(self: *const Emitter, offset: u32) struct { []const u8, u32, []const u8 } {
        const c = self.composed orelse return .{ self.user_source, 0, "" };
        for (c.regions) |reg| {
            if (offset < reg.start or offset >= reg.end) continue;
            return .{ c.source[reg.start..reg.end], reg.start, reg.path };
        }
        return .{ self.user_source, 0, "" };
    }

    /// Byte offset of a string node's body inside its tree source, when that
    /// body begins at a source position whose line/column can be counted from.
    ///
    /// A raw `"""…"""` body starts three bytes after the node's span; a quoted
    /// string starts one byte after it, but escapes can make the decoded text
    /// a different length from the source, so a quoted string containing a
    /// backslash is deliberately left unmapped rather than reported at a line
    /// the author did not write.
    fn stringBodyStart(tree: *const Ast.Tree, node: NodeIndex) ?u32 {
        const span = tree.spanOf(node);
        if (span.start >= tree.source.len or span.end > tree.source.len or span.end <= span.start) return null;
        const lexeme = tree.source[span.start..span.end];
        if (std.mem.startsWith(u8, lexeme, "\"\"\"")) return span.start + 3;
        if (lexeme.len >= 2 and lexeme[0] == '"' and std.mem.indexOfScalar(u8, lexeme, '\\') == null) return span.start + 1;
        return null;
    }

    /// Read an OPTIONAL numeric slot: the value, or null when the key is absent
    /// and undefaulted. `requiredU32`'s sibling for the keys a document may
    /// legitimately leave out, and the reason both exist: a numeric slot accepts
    /// a literal, a bounded expression, or a bare `(define …)` name, and only an
    /// evaluating read sees all three. A literal-only reader (`Reader.number`;
    /// the retired `u32Of`) returns null for an expression, which a call site's
    /// `orelse` then turns into a default the author did not write — §307's
    /// silent-fallback defect, one family over. Do not reach for them here.
    fn optU32(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error!?u32 {
        std.debug.assert(key.len > 0);
        return r.evalU32(self.gpa, self.schema, &self.env, form, key) catch |e| self.refuseNumericKey(r, form, key, e);
    }

    /// `optU32` for a slot whose wire form is a real (lod clamps, depth bias,
    /// depth clear value, shape-generator dimensions).
    fn optF64(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error!?f64 {
        std.debug.assert(key.len > 0);
        return r.evalF64(self.gpa, self.schema, &self.env, form, key) catch |e| self.refuseNumericKey(r, form, key, e);
    }

    /// A wire bound for a numeric slot narrower than u32, or floored above 0.
    ///
    /// The schema states these bounds (`numeric-bounds :min … :max …`), and the
    /// validator holds LITERALS to them — but an expression or a `(define …)`
    /// reference evaluates here, after validation, and used to go straight into
    /// an `@intCast`/`@intFromFloat`/assert: a panic in Debug, undefined
    /// behaviour in the ReleaseSmall editor compiler (`:group G` with G = 1000
    /// became group 232, silently). Every such read goes through `optBounded` /
    /// `elemBounded`, which re-check the evaluated value and refuse, located on
    /// the value the author wrote, saying WHY the slot is that narrow.
    const Bound = struct {
        min: u32 = 0,
        max: u32 = std.math.maxInt(u32),
        why: []const u8,

        /// A one-byte wire slot: binding / group / pool index, a pass's
        /// vertex-buffer or bind-group slot, a copy's destination mip level.
        const byte: Bound = .{ .max = 255, .why = "the wire encodes it in one byte" };
        /// A count WebGPU requires to be at least 1: an extent dimension, a
        /// mip-level / array-layer count.
        const positive: Bound = .{ .min = 1, .why = "WebGPU requires at least 1" };
        /// GPUSamplerDescriptor.maxAnisotropy.
        const anisotropy: Bound = .{ .min = 1, .max = 16, .why = "GPUSamplerDescriptor.maxAnisotropy is 1..16" };
        /// A copy origin component: u16 on the wire.
        const origin: Bound = .{ .max = std.math.maxInt(u16), .why = "the wire encodes a copy origin in 16 bits" };
        /// GPUQuerySetDescriptor.count — createQuerySet's own bound.
        const query_count: Bound = .{ .min = 1, .max = 4096, .why = "GPUQuerySetDescriptor.count is 1..4096" };
    };

    /// `optU32` held to `bound` — the read for every narrow scalar slot.
    fn optBounded(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8, bound: Bound) Error!?u32 {
        std.debug.assert(key.len > 0);
        std.debug.assert(bound.min <= bound.max);
        const v = (try self.optU32(r, form, key)) orelse return null;
        try self.checkBound(r, r.authorNode(form, key) orelse form, key, v, bound);
        return v;
    }

    /// `elemU32` held to `bound` — the read for every narrow vector element.
    fn elemBounded(self: *Emitter, r: *const Reader, elem: NodeIndex, default: u32, bound: Bound) Error!u32 {
        std.debug.assert(bound.min <= bound.max);
        std.debug.assert(default >= bound.min and default <= bound.max);
        const v = try self.elemU32(r, elem, default);
        try self.checkBound(r, elem, null, v, bound);
        return v;
    }

    /// The one refusal for an evaluated value outside its wire bound. `key` is
    /// null for a vector element (the span says which one).
    fn checkBound(self: *Emitter, r: *const Reader, node: NodeIndex, key: ?[]const u8, v: u32, bound: Bound) Error!void {
        std.debug.assert(bound.why.len > 0);
        if (v >= bound.min and v <= bound.max) return;
        // A message fallback, deliberately: a key too long to name degrades the
        // wording to "the value" and the span still points at it. Same class as
        // `mock_gpu.describe`; the opposite of `cli/js_emit.zig` (§440).
        var what_buf: [64]u8 = undefined;
        const what: []const u8 = if (key) |k| (std.fmt.bufPrint(&what_buf, "`:{s}`", .{k}) catch "the value") else "the value";
        self.diagnose(.sjon, self.locate(r, node), "", "{s} evaluates to {d}, outside this slot's range {d}..{d} — {s}", .{ what, v, bound.min, bound.max, bound.why });
        return error.ValidationError;
    }

    /// The located refusal for a numeric KEY that did not evaluate or did not
    /// fit — the squiggle goes on the value the author wrote (audit 09 C2).
    fn refuseNumericKey(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8, e: values.EvalError) Error {
        std.debug.assert(key.len > 0);
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const node = r.authorNode(form, key) orelse form;
        return self.refuseNumeric(r, node, key, e);
    }

    /// One wording per way a number can miss the wire. `key` is null for a
    /// vector element (the span says which one). The value is re-evaluated for
    /// the message — this is the failure path, so the second walk is free — and
    /// omitted when it cannot be.
    ///
    /// PRECONDITION: never called with `error.OutOfMemory`. Every caller is a
    /// funnel that decides what an evaluated read's failure MEANS, and OOM is
    /// not a meaning: it says nothing about the document and must unwind as
    /// itself (`refuseNumericKey`, `refuseElem`, `emitGuard`,
    /// `collectStageConstants`, `resolveBufferSize` all guard it). The assert
    /// states that in safe builds; the switch arm below returns it in the
    /// shipped ReleaseSmall/ReleaseFast compiles, where `unreachable` would be
    /// undefined behaviour instead of a loud bug (`requiredU32`'s reasoning).
    fn refuseNumeric(self: *Emitter, r: *const Reader, node: NodeIndex, key: ?[]const u8, e: values.EvalError) Error {
        std.debug.assert(e != error.OutOfMemory);
        var what_buf: [64]u8 = undefined;
        const what: []const u8 = if (key) |k| (std.fmt.bufPrint(&what_buf, "`:{s}`", .{k}) catch "the value") else "the value";
        const loc = self.locate(r, node);
        const n: f64 = values.evalNodeF64(self.gpa, r.tree, self.schema, &self.env, node) catch std.math.nan(f64);
        switch (e) {
            // Unreachable in safe builds (the assert above); a release-only
            // backstop so a future unguarded funnel unwinds instead of UB.
            error.OutOfMemory => return error.OutOfMemory,
            error.EmitError => switch (values.evalFailure(self.gpa, r.tree, self.schema, &self.env, node) orelse error.TypeMismatch) {
                // The evaluator raises UnknownBinding without the name; walk the
                // expression for it, so the message says which constant is
                // missing rather than only that something is (audit 09 sweep).
                error.UnknownBinding => if (values.firstUnboundSymbol(r.tree, &self.env, node)) |name|
                    self.diagnose(.sjon, loc, "", "{s} does not evaluate to a number — `{s}` is not a (define …) constant", .{ what, name })
                else
                    self.diagnose(.sjon, loc, "", "{s} does not evaluate to a number — a name in it is not a (define …) constant", .{what}),
                error.DivisionByZero => self.diagnose(.sjon, loc, "", "{s} does not evaluate to a number — it divides by zero", .{what}),
                else => self.diagnose(.sjon, loc, "", "{s} does not evaluate to a number", .{what}),
            },
            error.NotFinite => self.diagnose(.sjon, loc, "", "{s} does not evaluate to a finite number", .{what}),
            error.Negative => self.diagnose(.sjon, loc, "", "{s} evaluates to {d}, and this slot takes a non-negative integer", .{ what, n }),
            error.NotAnInteger => self.diagnose(.sjon, loc, "", "{s} evaluates to {d}, and this slot takes an integer — wrap the expression in (floor …) or (ceil …)", .{ what, n }),
            error.AboveU32 => self.diagnose(.sjon, loc, "", "{s} evaluates to {d}, above the u32 ceiling {d}", .{ what, n, std.math.maxInt(u32) }),
        }
        return error.ValidationError;
    }

    /// Read a numeric slot the SCHEMA guarantees is materialized — either the key
    /// is required, or it carries a `:default` so `getEffectiveValue` always
    /// answers. `evalU32` returns null only when neither holds.
    ///
    /// `orelse unreachable` states that invariant literally, and 21 sites did.
    /// But this file ships at ReleaseSmall (the in-browser compiler) and
    /// ReleaseFast (the cross-compiled CLI), where `unreachable` is undefined
    /// behaviour rather than a panic — so a schema edit that made one of these
    /// keys optional would be a silent miscompile in the shipped binary, not a
    /// crash anyone would see. The invariant is worth stating; it is not worth
    /// betting release codegen on.
    ///
    /// So: panic in safe builds (Debug/ReleaseSafe — the whole test suite, where
    /// a broken invariant should be loud and immediate), and in release degrade
    /// to a located EmitError that names the offending key.
    fn requiredU32(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error!u32 {
        std.debug.assert(key.len > 0);
        if (try self.optU32(r, form, key)) |v| return v;
        if (builtin.mode.runtimeSafety()) {
            std.debug.panic("schema invariant broken: `:{s}` is neither required nor defaulted", .{key});
        }
        self.diagnose(.sjon, self.locate(r, form), "", "internal: required numeric key ':{s}' is missing after validation", .{key});
        return error.EmitError;
    }

    /// `requiredU32`'s sibling for a symbol slot the schema guarantees — either
    /// required outright, or the surviving arm of an `(exclusive-group … exactly-one)`
    /// whose other arms returned earlier. Same release-UB reasoning.
    fn requiredSymbol(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error![]const u8 {
        std.debug.assert(key.len > 0);
        if (r.symbol(form, key)) |v| return v;
        if (builtin.mode.runtimeSafety()) {
            std.debug.panic("schema invariant broken: `:{s}` is neither required nor exclusive-group-guaranteed", .{key});
        }
        self.diagnose(.sjon, self.locate(r, form), "", "internal: required symbol key ':{s}' is missing after validation", .{key});
        return error.EmitError;
    }

    /// `requiredSymbol`'s sibling for a STRING slot the schema guarantees
    /// (`(shader-module :code …)`, `(wasm-call :file …)`). Same release-UB
    /// reasoning: the validator has already rejected its absence, so reaching
    /// this means the schema and the emitter disagree about what is required.
    fn requiredString(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error![]const u8 {
        std.debug.assert(key.len > 0);
        if (r.string(form, key)) |v| return v;
        if (builtin.mode.runtimeSafety()) {
            std.debug.panic("schema invariant broken: `:{s}` is neither required nor exclusive-group-guaranteed", .{key});
        }
        self.diagnose(.sjon, self.locate(r, form), "", "internal: required string key ':{s}' is missing after validation", .{key});
        return error.EmitError;
    }

    /// `requiredSymbol`'s sibling for a VECTOR slot the schema guarantees.
    fn requiredVector(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error![]const NodeIndex {
        std.debug.assert(key.len > 0);
        if (r.vectorNodes(form, key)) |v| return v;
        if (builtin.mode.runtimeSafety()) {
            std.debug.panic("schema invariant broken: `:{s}` is neither required nor exclusive-group-guaranteed", .{key});
        }
        self.diagnose(.sjon, self.locate(r, form), "", "internal: required list key ':{s}' is missing after validation", .{key});
        return error.EmitError;
    }

    /// `requiredSymbol`'s sibling for a positional CHILD the schema's head-set
    /// floors at one (`(vertex …)` on a render-pipeline, `(source …)` on a copy).
    /// A `:min 1` head is as guaranteed as a required key, and reaching this means
    /// the head-set and the emitter disagree.
    fn requiredChild(self: *Emitter, r: *const Reader, form: NodeIndex, head: []const u8) Error!NodeIndex {
        std.debug.assert(head.len > 0);
        if (r.child(form, head)) |c| return c;
        if (builtin.mode.runtimeSafety()) {
            std.debug.panic("schema invariant broken: head `{s}` is not floored at 1 by its head-set", .{head});
        }
        self.diagnose(.sjon, self.locate(r, form), "", "internal: required ({s} …) sub-form is missing after validation", .{head});
        return error.EmitError;
    }

    /// The refusal for a cross-reference that resolves in the FOREST but has no
    /// id at this point in emission (05 §6).
    ///
    /// Not "unreachable by construction", which is why it is a message rather
    /// than an assert — it is `bundleRef`'s defect class, generalized. The
    /// validator resolves cross-refs document-wide, INCLUDING the forms
    /// `(pass …)`/`(init …)` lowering synthesizes; the emitter walks in a fixed
    /// phase order (see `phases`), so a form naming a resource interned in a
    /// later phase validates cleanly and misses here. Every one of these used to
    /// be a bare `return error.EmitError`, which the CLI prints as "emit failed"
    /// and nothing else: no form, no key, no line.
    /// `node` must be a FORM node (its head names the referencing form in the
    /// message); pass the owning form, not a vector element.
    fn unresolvedRef(self: *Emitter, r: *const Reader, node: NodeIndex, kind: []const u8, sym: []const u8) Error {
        std.debug.assert(kind.len > 0);
        std.debug.assert(r.tree.tagOf(node) == .form); // pre: a form, so `head` is meaningful
        self.diagnose(.sjon, self.locate(r, node), "", "({s} …) references {s} '{s}', which has no id at this point in emission — a form can only name resources declared in the source document, and the forms `(pass …)`/`(init …)` lowering synthesizes are emitted after most phases", .{ r.head(node), kind, sym });
        return error.EmitError;
    }

    /// `unresolvedRef` for the call sites that hold a NAME and no node — the
    /// `(wasm-call …)` write path, which is reached from a buffer's `:data` and
    /// carries the call's name only. Unlocated, but it still says what is missing.
    fn unresolvedRefUnlocated(self: *Emitter, kind: []const u8, sym: []const u8) Error {
        std.debug.assert(kind.len > 0);
        self.diagnose(.sjon, null, "", "references {s} '{s}', which has no id at this point in emission — a form can only name resources declared in the source document", .{ kind, sym });
        return error.EmitError;
    }

    /// The refusal for a referenced FILE the compiler could not read (05 §6). The
    /// path is the author's, so the message names it.
    ///
    /// Each `ReadError` is a different thing to tell an author, and printing
    /// `@errorName` told them all the same thing — `error.FileReadError`
    /// covered "you typoed the name", "you tried to climb out of your own
    /// directory" and "this host has no filesystem at all". The resolver's
    /// error set was made sentence-shaped for exactly this switch.
    fn unreadableFile(self: *Emitter, r: *const Reader, node: NodeIndex, path: []const u8, limit: u32, kind: file_resolver.DependencyKind, err: file_resolver.ReadError) Error {
        const loc = self.locate(r, node);
        // The attempt is a fact about this compile: record it before the
        // diagnostic, from the error the read returned. `OutOfMemory` is the
        // one read failure that is not a fact about the file.
        if (file_resolver.UnresolvedReason.fromReadError(err)) |reason| {
            if (self.unresolved) |list| {
                const line = if (loc) |l| l.line else 0;
                const col = if (loc) |l| l.col else 0;
                list.add(self.gpa, kind, path, reason, line, col, if (loc) |l| l.file else "") catch return error.OutOfMemory;
            }
        }
        // One spelling for the sink and for the attempt record.
        var display_buf: [file_resolver.MAX_PATH]u8 = undefined;
        const requested = file_resolver.displayPath(path, &display_buf);
        switch (err) {
            error.NotFound => if (self.resolver != null) {
                // An injected resolver is the browser's table: the file is not
                // missing from a disk, it was never handed in.
                self.diagnoseRequested(file_resolver.UnresolvedReason.not_found.code(), requested, .sjon, loc, "", "cannot read '{s}': it is not in the file table given to the compiler — a host with no filesystem must supply every file the document names", .{path});
            } else {
                self.diagnoseRequested(file_resolver.UnresolvedReason.not_found.code(), requested, .sjon, loc, "", "cannot read '{s}': no such file — the path is resolved against the document's directory (the cwd for piped source)", .{path});
            },
            error.InvalidPath => self.diagnoseRequested(file_resolver.UnresolvedReason.invalid_path.code(), requested, .sjon, loc, "", "cannot read '{s}': the path must be relative and stay inside the document's directory — no leading '/', no drive letter, no '..' that climbs out", .{path}),
            error.Symlink => self.diagnoseRequested(file_resolver.UnresolvedReason.symlink.code(), requested, .sjon, loc, "", "cannot read '{s}': a directory or file on that path is a symbolic link — the path rules are text-only, so a link is refused rather than followed out of the document's directory", .{path}),
            error.TooLarge => self.diagnoseRequested(file_resolver.UnresolvedReason.too_large.code(), requested, .sjon, loc, "", "cannot read '{s}': the file reaches the {d} byte limit for a referenced file", .{ path, limit }),
            error.ReadFailed => self.diagnoseRequested(file_resolver.UnresolvedReason.read_failed.code(), requested, .sjon, loc, "", "cannot read '{s}': the host would not hand the bytes over — a permission bit, a directory named as a file, or a host with no IO at all (the browser compiler without a file table)", .{path}),
            error.OutOfMemory => return error.OutOfMemory,
        }
        return error.EmitError;
    }

    /// The single strict-validation diagnostic entry point. Formats `fmt`/`args`
    /// and (1) prints it to stderr for the CLI human — freestanding-guarded, the
    /// role the deleted `log*` helpers played (so `pngine compile`/`render`, which
    /// attach NO sink, still surface the message), and (2) routes a structured,
    /// optionally-located entry into the Diag sink when one IS attached (the
    /// editor squiggle channel + the first-writer `.message()` headline the WASM
    /// `error_buffer` reads). Every check that was `log*(…)` + `if (self.diag) |s|
    /// s.reportAt(…)` now calls this once. Printing is unconditional when reached,
    /// but every caller is `validate_shaders`-gated, so the golden/parity path
    /// (validation off, `diag == null`) never reaches it and stays silent. `loc ==
    /// null` → an UNLOCATED headline (a used-but-unbound binding has no SJON node).
    fn diagnose(
        self: *Emitter,
        domain: Diag.Domain,
        loc: ?Diag.Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        comptime std.debug.assert(fmt.len > 0);
        if (loc) |l| std.debug.assert(l.line >= 1 and l.col >= 1);
        // stderr is the CLI human fallback ONLY when no sink owns rendering: a
        // sink-holder (validate.zig prints `diag.message()`; wasm_compiler reads
        // `error_buffer`) surfaces the message itself, so a stderr dump would
        // double-print (and pollute `validate --json`'s clean stdout). No-sink
        // `compile`/`render` still gets the message here. The freestanding guard
        // stays: stderr is absent there (std.debug.print would pull std.Io.Threaded);
        // the target check is comptime-known so the branch is pruned off-host.
        if (builtin.target.os.tag != .freestanding and self.diag == null)
            std.debug.print("\n" ++ fmt ++ "\n", args);
        if (self.diag) |sink| sink.reportAt(domain, loc, shader, fmt, args);
    }

    /// `diagnose` with a stable code. The human headline is unchanged; the
    /// located JSON entry additionally carries `code`, so a refusal can be
    /// matched by machine without parsing prose (VGPU-09's one-time `:init`
    /// lifecycle checks are its first Emitter users).
    fn diagnoseCode(
        self: *Emitter,
        code: []const u8,
        domain: Diag.Domain,
        loc: ?Diag.Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        comptime std.debug.assert(fmt.len > 0);
        if (loc) |l| std.debug.assert(l.line >= 1 and l.col >= 1);
        if (builtin.target.os.tag != .freestanding and self.diag == null)
            std.debug.print("\n" ++ fmt ++ "\n", args);
        if (self.diag) |sink| sink.reportAtCode(domain, loc, code, shader, fmt, args);
    }

    /// `diagnoseCode` for a refusal ABOUT a file the document names. The human
    /// line is `diagnoseCode`'s, byte for byte — the path is already in the
    /// sentence. The sink's located entry additionally carries `requestedPath`,
    /// so a watcher learns where to look without parsing the sentence.
    fn diagnoseRequested(
        self: *Emitter,
        code: []const u8,
        requested: []const u8,
        domain: Diag.Domain,
        loc: ?Diag.Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        comptime std.debug.assert(fmt.len > 0);
        std.debug.assert(requested.len > 0);
        if (loc) |l| std.debug.assert(l.line >= 1 and l.col >= 1);
        if (builtin.target.os.tag != .freestanding and self.diag == null)
            std.debug.print("\n" ++ fmt ++ "\n", args);
        if (self.diag) |sink| sink.reportAtCodeRequested(domain, loc, code, requested, shader, fmt, args);
    }

    /// `diagnoseCode` for a refusal whose evidence is a field path in another
    /// document (the package manifest). The sink composes the path into the
    /// headline and emits it as a structured `path` key; the sink-less CLI path
    /// prints the same composed headline, so `compile`/`render` also name the
    /// offending manifest field.
    fn diagnoseCodePath(
        self: *Emitter,
        code: []const u8,
        domain: Diag.Domain,
        loc: ?Diag.Located,
        path: []const u8,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        comptime std.debug.assert(fmt.len > 0);
        if (loc) |l| std.debug.assert(l.line >= 1 and l.col >= 1);
        if (builtin.target.os.tag != .freestanding and self.diag == null) {
            var raw_buf: [1024]u8 = undefined;
            const raw = std.fmt.bufPrint(&raw_buf, fmt, args) catch "diagnostic message too long";
            std.debug.print("\n{s} [{s}]\n", .{ raw, path });
        }
        if (self.diag) |sink| sink.reportAtCodePath(domain, loc, code, path, shader, fmt, args);
    }

    /// The advisory counterpart to `diagnose`: warning severity, never fails the
    /// compile, never claims the error headline. Same rendering split — stderr
    /// (with a `warning:` prefix) for the sink-less CLI human, the Diag sink's
    /// warning channel when one is attached (freestanding-guarded identically).
    /// Every caller is `validate_shaders`-gated, so the golden/parity path
    /// (validation off, `diag == null`) never reaches it and stays silent.
    fn diagnoseWarn(
        self: *Emitter,
        domain: Diag.Domain,
        loc: ?Diag.Located,
        shader: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        comptime std.debug.assert(fmt.len > 0);
        if (loc) |l| std.debug.assert(l.line >= 1 and l.col >= 1);
        if (builtin.target.os.tag != .freestanding and self.diag == null)
            std.debug.print("\nwarning: " ++ fmt ++ "\n", args);
        if (self.diag) |sink| sink.warnAt(domain, loc, shader, fmt, args);
    }

    /// Verify that an explicitly-declared pipeline stage entry point exists in its
    /// shader module's reflected set (gated on `validate_shaders`). Only explicit
    /// entries are checked — an omitted `:entry` is inferred from the module's
    /// sole entry for the stage (`inferStageEntry`, spec/09 C.3), which reflects
    /// it and so needs no membership check. Unknown module / no reflected entries
    /// → skip (never a false reject).
    fn checkStageEntry(self: *Emitter, r: *const Reader, section: NodeIndex) Error!void {
        if (!self.validate_shaders) return;
        const mname = r.symbol(section, "module") orelse return;
        const entry = r.symbol(section, "entry") orelse return; // explicit entries only
        try self.assertEntryExists(mname, entry, self.locate(r, r.authorNode(section, "entry") orelse section));
    }

    /// Shared membership check: `entry` must be in module `mname`'s reflected set
    /// (when one exists). Used by both render-stage and compute-pipeline checks;
    /// `loc` anchors the squiggle on the caller's `:entry` value (null → headline).
    fn assertEntryExists(self: *Emitter, mname: []const u8, entry: []const u8, loc: ?Diag.Located) Error!void {
        const set = self.tables.shader_entries.map.getPtr(mname) orelse return;
        if (set.count() == 0) return; // reflection found no entries → skip
        if (!set.contains(entry)) {
            // A declared pipeline stage referencing a missing entry point is a
            // WGSL-domain problem (the entry lives in the shader), so label it as
            // such rather than letting it read as a generic SJON reject.
            self.diagnose(.wgsl, loc, "", "entry point '{s}' not found in shader module '{s}'", .{ entry, mname });
            return error.ValidationError;
        }
    }

    /// WebGPU's rule for an ABSENT `GPUProgrammableStage.entryPoint`, verbatim:
    /// use the module's sole entry point for that stage, and make it an error
    /// when there is not exactly one.
    ///
    /// PNGine used to fabricate a name instead — `"vertexMain"`,
    /// `"fragmentMain"` and `"main"` here, plus `"vs_main"`/`"fs_main"` in
    /// gpu.js and `"vs"`/`"fs"` in mini.js: seven spellings across three layers,
    /// none of them a fact about the shader. A module whose entry was called
    /// anything else compiled clean, passed `validate`, produced an IDENTICAL
    /// MockGPU trace, and then aborted on a real GPU. Inferring from reflection
    /// is what turns that silent wrong render into a located diagnostic.
    ///
    /// UNGATED by `validate_shaders`: the resolved name is written into the
    /// artifact on every path (`analyzeModule` reflects unconditionally, for the
    /// uniform table), so `--no-validate` must not be a licence to emit a name
    /// that does not exist. The returned slice is borrowed from the module's
    /// reflection arena, which outlives the emit.
    fn inferStageEntry(
        self: *Emitter,
        mname: []const u8,
        stage: reflect.EntryPoint.Stage,
        loc: ?Diag.Located,
    ) Error![]const u8 {
        const stage_name = @tagName(stage);
        const rd = self.reflectionOf(mname) orelse {
            // No reflection (unknown/empty module, or an infra failure that has
            // already warned once). There is nothing to infer FROM, and guessing
            // is the bug — so say what is missing and what the author can do.
            self.diagnose(.wgsl, loc, mname, "shader module '{s}': cannot infer the {s} entry point because the module did not reflect — name it explicitly", .{ mname, stage_name });
            return error.ValidationError;
        };
        var sole: ?[]const u8 = null;
        var count: u32 = 0;
        for (rd.entry_points) |ep| {
            if (ep.stage != stage) continue;
            count += 1;
            if (sole == null) sole = ep.name;
        }
        if (count == 1) return sole.?;
        if (count == 0) {
            self.diagnose(.wgsl, loc, mname, "shader module '{s}' has no {s} entry point, so this stage cannot be created", .{ mname, stage_name });
        } else {
            self.diagnose(.wgsl, loc, mname, "shader module '{s}' declares {d} {s} entry points, so pngine cannot infer which one this stage uses — name it explicitly", .{ mname, count, stage_name });
        }
        return error.ValidationError;
    }

    /// A render stage's entry point: the explicit `:entry` symbol, else the
    /// module's sole entry for `stage` (`inferStageEntry`). Every site that needs
    /// a stage's entry goes through here, so the checks and the emitted
    /// descriptor cannot disagree about which entry the pipeline instantiates.
    fn resolveStageEntry(
        self: *Emitter,
        r: *const Reader,
        section: NodeIndex,
        stage: reflect.EntryPoint.Stage,
    ) Error![]const u8 {
        if (r.symbol(section, "entry")) |name| return name;
        const mname = try self.requiredSymbol(r, section, "module");
        return self.inferStageEntry(mname, stage, self.locate(r, section));
    }

    /// R1 Task 3, check ④: reject a compute entry whose reflected `@workgroup_size`
    /// exceeds WebGPU's limits (gated on `validate_shaders`). Reflects the module's
    /// stashed WGSL and matches the entry this pipeline actually uses (explicit
    /// `:entry`, or the module's sole compute entry). Only entries a pipeline instantiates are checked —
    /// mirroring WebGPU's own pipeline-creation validation timing, so an unused
    /// over-limit entry is never flagged. A reflection-infra failure or an unknown
    /// module/entry is non-fatal (never a false reject); the size check itself is
    /// the pure `workgroupSizeExceedsLimits`.
    fn checkWorkgroupSize(self: *Emitter, module: []const u8, entry: []const u8, loc: ?Diag.Located) Error!void {
        const rd = self.reflectionOf(module) orelse return;
        for (rd.entry_points) |ep| {
            if (ep.stage != .compute) continue;
            if (!std.mem.eql(u8, ep.name, entry)) continue;
            if (!ep.has_workgroup_size) return;
            if (uniforms.workgroupSizeExceedsLimits(ep.workgroup_size, self.wg_limits)) |reason| {
                self.diagnose(.wgsl, loc, "", "compute entry '{s}' @workgroup_size({d}, {d}, {d}) exceeds WebGPU limits ({s})", .{ entry, ep.workgroup_size[0], ep.workgroup_size[1], ep.workgroup_size[2], reason });
                return error.ValidationError;
            }
            return;
        }
    }

    /// CONST-01: reject a pipeline stage whose entry point reads a WGSL
    /// `override` that nothing can give a value (gated on `validate_shaders`).
    ///
    /// An `override` with no `= …` is supplied at pipeline creation through
    /// `GPUProgrammableStage.constants` — a channel pngine does not model. So a
    /// default-less override makes the pipeline UNCREATABLE in every runtime,
    /// and the author's only signal today is a device error in a browser
    /// console, on an artifact that compiled clean.
    ///
    /// Scoped to the resolved entry point, never the module: a module may
    /// declare an override only its *compute* entry reaches, and a render
    /// pipeline over that same module is unaffected and must not be refused.
    /// `EntryPoint.overrides` is the transitive list that makes this precise.
    /// An unknown module / unmatched entry is non-fatal (never a false reject).
    fn checkStageOverrides(self: *Emitter, module: []const u8, entry: []const u8, loc: ?Diag.Located) Error!void {
        if (!self.validate_shaders) return;
        const rd = self.reflectionOf(module) orelse return;
        if (rd.overrides.len == 0) return; // the overwhelming majority of modules
        for (rd.entry_points) |ep| {
            if (!std.mem.eql(u8, ep.name, entry)) continue;
            for (ep.overrides) |oname| {
                // A name with no matching declaration is a reflection gap, not
                // an authoring error — skip rather than invent a reject.
                const ov = rd.getOverride(oname) orelse continue;
                if (!ov.needsValue()) continue;
                self.diagnose(.wgsl, loc, "", "entry point '{s}' reads WGSL override '{s}', which declares no default — this pipeline cannot be created, and pngine has no way to supply a value", .{ entry, ov.name });
                return error.ValidationError;
            }
            return; // entry matched and cleared
        }
    }

    /// Render-stage adapter for `checkStageOverrides`: resolve the section's
    /// module and its entry (explicit, else the module's sole entry for the
    /// stage) the same way the JSON appenders do, so the check sees exactly the
    /// entry that ships.
    fn checkStageOverridesOf(self: *Emitter, r: *const Reader, section: NodeIndex, stage: reflect.EntryPoint.Stage) Error!void {
        const mname = r.symbol(section, "module") orelse return;
        const entry = try self.resolveStageEntry(r, section, stage);
        try self.checkStageOverrides(mname, entry, self.locate(r, section));
    }

    /// CONST-01: say why the `@workgroup_size` checks went quiet. An
    /// override-driven axis reflects as `0`, and `workgroupSizeExceedsLimits`
    /// tests upper bounds only — so the check runs, passes, and learns nothing.
    /// (`has_workgroup_size` stays SET here, so nothing skips on it; that is
    /// the easy misreading of this case.) Warning, not error: the pipeline is
    /// fine once the override has a value — only pngine's checks are blind.
    fn warnBlindWorkgroupSize(self: *Emitter, module: []const u8, entry: []const u8, loc: ?Diag.Located) void {
        if (!self.validate_shaders) return;
        const rd = self.reflectionOf(module) orelse return;
        for (rd.entry_points) |ep| {
            if (ep.stage != .compute) continue;
            if (!std.mem.eql(u8, ep.name, entry)) continue;
            if (ep.overrides.len == 0) return;
            const axis: ?u8 = for (ep.workgroup_size, 0..) |v, i| {
                if (v == 0) break @intCast(i);
            } else null;
            const a = axis orelse return; // no zero axis → the size is fully known
            // Name the override only when the entry reads exactly one, so the
            // name is unambiguously the cause. wgslender's per-entry list is
            // the UNION of workgroup-size operands and call-graph references
            // with no field separating them — picking `overrides[0]` would be
            // relying on an undocumented append order to guess. The axis
            // letter locates the cause on its own.
            if (ep.overrides.len == 1) {
                self.diagnoseWarn(.wgsl, loc, "", "compute entry '{s}': the @workgroup_size {c} axis is set by override '{s}', so the workgroup-size and device-limit checks were SKIPPED for this entry (the emit is unaffected)", .{ entry, "xyz"[a], ep.overrides[0] });
            } else {
                self.diagnoseWarn(.wgsl, loc, "", "compute entry '{s}': the @workgroup_size {c} axis is set by an override, so the workgroup-size and device-limit checks were SKIPPED for this entry (the emit is unaffected)", .{ entry, "xyz"[a] });
            }
            return;
        }
    }

    /// R1 Task 4: reject a vertex pipeline whose shader reads a `@location(n)`
    /// input that no declared vertex-buffer attribute provides (gated on
    /// `validate_shaders`). Reflects the vertex module, matches the entry this
    /// pipeline instantiates, and requires each `@location` input to appear in
    /// the layout's attributes — gathered across ALL vertex-buffer slots
    /// regardless of step-mode, so per-instance attributes count. Only
    /// `@location` inputs are required: `@builtin` inputs (vertex_index,
    /// instance_index, …) carry no vertex-buffer attribute, so a fully-procedural
    /// vertex shader with no `(vertex-buffer …)` is never flagged. Fragment/compute
    /// entries are skipped (their `@location` inputs are inter-stage, not
    /// buffer-fed). A reflection-infra failure or an unmatched entry is non-fatal
    /// (never a false reject). `vtx` is the pipeline's `(vertex …)` form.
    fn checkVertexAttributes(self: *Emitter, r: *const Reader, vtx: NodeIndex) Error!void {
        if (!self.validate_shaders) return;
        const mname = r.symbol(vtx, "module") orelse return;
        const entry = try self.resolveStageEntry(r, vtx, .vertex);
        const rd = self.reflectionOf(mname) orelse return;

        // Declared attributes across every vertex-buffer slot: each carries its
        // location, its `:format` string, and its node (for the located #5
        // diagnostic). Owned + freed here; an OOM while gathering bails the check
        // (never a false reject).
        const DeclaredAttr = struct { location: u32, format: []const u8, node: NodeIndex };
        var declared = std.ArrayList(DeclaredAttr).empty;
        defer declared.deinit(self.gpa);
        var vb_it = r.childrenWithHead(vtx, "vertex-buffer");
        while (vb_it.next()) |vb| {
            var attr_it = r.childrenWithHead(vb, "attribute");
            while (attr_it.next()) |attr| {
                const loc = (try self.optU32(r, attr, "shader-location")) orelse continue;
                declared.append(self.gpa, .{
                    .location = loc,
                    .format = r.symbol(attr, "format") orelse "",
                    .node = attr,
                }) catch return;
            }
        }

        for (rd.entry_points) |ep| {
            if (ep.stage != .vertex) continue;
            if (!std.mem.eql(u8, ep.name, entry)) continue;
            for (ep.inputs) |io| {
                // @builtin inputs have no vertex-buffer attribute; only @location
                // inputs must be provided by the declared layout.
                if (io.builtin.len != 0) continue;
                // An input with NEITHER attribute is the shape no layout can
                // ever provide: wgslender's validator accepts it today, but
                // WebGPU has no way to feed it (a vertex input is either a
                // builtin or a vertex-buffer attribute at a location). Silently
                // skipping it renders garbage from an uninitialised parameter,
                // so refuse it here where the vertex stage is in hand.
                const need = io.location orelse {
                    self.diagnose(.wgsl, self.locate(r, vtx), "", "vertex entry '{s}' input '{s}' has neither @location nor @builtin — WebGPU cannot provide it; give it a @location that a vertex-buffer attribute provides", .{ entry, io.name });
                    return error.ValidationError;
                };
                var match: ?DeclaredAttr = null;
                for (declared.items) |d| {
                    if (d.location == need) {
                        match = d;
                        break;
                    }
                }
                const da = match orelse {
                    self.diagnose(.wgsl, self.locate(r, vtx), "", "vertex entry '{s}' reads @location({d}) but no vertex-buffer attribute provides it", .{ entry, need });
                    return error.ValidationError;
                };
                // R4 Tier 2 (#5): the attribute EXISTS; does its `:format` scalar
                // class agree with the shader input's WGSL type? Skip when either
                // side is unclassifiable (a non-scalar shader type, a packed/unknown
                // format) — conservative, never a false reject. Only an unambiguous
                // cross-class disagreement (float ⟂ uint/sint, etc.) is flagged;
                // WebGPU rejects such a pairing at pipeline creation.
                const shader_class = type_agree.wgslScalarClass(io.typ) orelse continue;
                const fmt_class = type_agree.vertexFormatClass(da.format) orelse continue;
                if (shader_class.class != fmt_class.class) {
                    self.diagnose(.wgsl, self.locate(r, da.node), "", "vertex attribute @location({d}) declares a {s}-class :format '{s}' but the shader reads it as {s}", .{ need, type_agree.className(fmt_class.class), da.format, io.typ });
                    return error.ValidationError;
                }
            }
            return;
        }
    }

    /// R4 Tier 2 (#6): reject a fragment pipeline whose shader writes a color
    /// output that disagrees with the declared color targets (gated on
    /// `validate_shaders`). Two disagreements, both a black-screen class WebGPU
    /// rejects at pipeline creation:
    ///   (1) an `@location(n)` output with no color target at index `n` (the
    ///       pipeline declares fewer targets than the shader writes), and
    ///   (2) an output whose scalar class (float/sint/uint) differs from target
    ///       `n`'s `:format` class.
    /// Reflects the fragment module, matches the entry THIS pipeline instantiates
    /// (explicit `:entry`, or the module's sole fragment entry), and compares each
    /// `@location` output against the target at that position. Only `@location`
    /// outputs map to color targets — `@builtin` outputs (`frag_depth`,
    /// `sample_mask`) carry no target and are skipped. Conservative like every R1
    /// check: a reflect-infra failure, no matching fragment entry, an
    /// unclassifiable output type, or a depth/stencil/unknown target format → skip,
    /// never a false reject. `frag` is the pipeline's `(fragment …)` form.
    fn checkFragmentTargets(self: *Emitter, r: *const Reader, frag: NodeIndex) Error!void {
        if (!self.validate_shaders) return;
        const mname = r.symbol(frag, "module") orelse return;
        const entry = try self.resolveStageEntry(r, frag, .fragment);
        const rd = self.reflectionOf(mname) orelse return;

        // Declared color targets in author order: each carries its `:format` string
        // (required since spec/09 B; the `orelse` is a guard, not a default) and its
        // node (for the located #6 diagnostic). Owned + freed here; an OOM
        // while gathering bails the check (never a false reject).
        const DeclaredTarget = struct { format: []const u8, node: NodeIndex };
        var targets = std.ArrayList(DeclaredTarget).empty;
        defer targets.deinit(self.gpa);
        var t_it = r.childrenWithHead(frag, "color-target");
        while (t_it.next()) |t| {
            targets.append(self.gpa, .{
                .format = r.symbol(t, "format") orelse "preferred-canvas-format",
                .node = t,
            }) catch return;
        }

        // No declared color targets → the target set is IMPLICIT: the target list
        // isn't knowable at compile time, so SKIP the whole check (never a false
        // reject). Unreachable from a validated document since `fragment-section`
        // carries `(head :name color-target :min 1)`; kept because this is a check, and
        // a check that assumes its input has been checked is not one.
        if (targets.items.len == 0) return;

        for (rd.entry_points) |ep| {
            if (ep.stage != .fragment) continue;
            if (!std.mem.eql(u8, ep.name, entry)) continue;
            for (ep.outputs) |io| {
                // @builtin outputs (frag_depth, sample_mask) are not color targets.
                if (io.builtin.len != 0) continue;
                const loc = io.location orelse continue;
                // (1) Count: an output location beyond the declared targets can't be
                // written — WebGPU requires a target for every @location a fragment
                // emits. Anchor on the `(fragment …)` stage (there is no target node
                // to point at — the target is MISSING).
                if (loc >= targets.items.len) {
                    self.diagnose(.wgsl, self.locate(r, frag), "", "fragment entry '{s}' writes @location({d}) but the pipeline declares only {d} color target(s)", .{ entry, loc, targets.items.len });
                    return error.ValidationError;
                }
                // (2) Class agreement: skip when either side is unclassifiable (a
                // non-scalar output, a depth/stencil/unknown target format) —
                // conservative, never a false reject. Only an unambiguous
                // cross-class disagreement (a uint output to a float/unorm target,
                // etc.) is flagged; WebGPU rejects such a pairing.
                const out_class = type_agree.wgslScalarClass(io.typ) orelse continue;
                const target = targets.items[loc];
                const target_class = type_agree.colorTargetFormatClass(target.format) orelse continue;
                if (out_class.class != target_class) {
                    self.diagnose(.wgsl, self.locate(r, target.node), "", "fragment output @location({d}) writes {s} but color target {d} declares a {s}-class :format '{s}'", .{ loc, io.typ, loc, type_agree.className(target_class), target.format });
                    return error.ValidationError;
                }
            }
            return;
        }
    }

    /// C18 (05 §5) — the mappable-usage rule. WebGPU lets `MAP_READ` combine with
    /// `COPY_DST` and nothing else, and `MAP_WRITE` with `COPY_SRC` and nothing
    /// else: a mappable buffer is host memory the GPU may only copy in or out of,
    /// so binding one as `storage` (or as both mappable kinds at once) is a
    /// createBuffer validation error.
    ///
    /// Reads the AUTHORED vector, not the usage the emitter goes on to emit — a
    /// `:data` buffer gains `copy-dst` on its own, which is the legal companion
    /// anyway but is not something the author wrote.
    ///
    /// Not the schema's: `usage-list` is a vector of a member-set, so the schema
    /// says which symbols exist and cannot say which SUBSETS do.
    fn checkMappableUsage(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        const elems = r.vectorNodes(form, "usage") orelse return;
        var map_read = false;
        var map_write = false;
        for (elems) |e| {
            const sym = r.elemSymbol(e) orelse continue;
            if (std.mem.eql(u8, sym, "map-read")) map_read = true;
            if (std.mem.eql(u8, sym, "map-write")) map_write = true;
        }
        if (!map_read and !map_write) return;
        if (map_read and map_write) {
            self.diagnose(.sjon, self.locate(r, form), "", "buffer '{s}' is :usage [map-read map-write] — WebGPU allows one mappable usage per buffer", .{name});
            return error.ValidationError;
        }
        const mappable: []const u8 = if (map_read) "map-read" else "map-write";
        const companion: []const u8 = if (map_read) "copy-dst" else "copy-src";
        for (elems) |e| {
            const sym = r.elemSymbol(e) orelse continue;
            if (std.mem.eql(u8, sym, mappable) or std.mem.eql(u8, sym, companion)) continue;
            self.diagnose(.sjon, self.locate(r, form), "", "buffer '{s}' is :usage [{s} … {s} …] — WebGPU allows {s} to combine with {s} and nothing else", .{ name, mappable, sym, mappable, companion });
            return error.ValidationError;
        }
    }

    /// PNGine fills a buffer's initial contents with `queue.writeBuffer`, and
    /// WebGPU requires the written size to be a multiple of 4 — the same rule the
    /// schema already spells on the offset side (`byte-count-4-aligned`).
    ///
    /// Not a plan row: it turned up writing C18's negatives. The length is never
    /// in the document, which is why only the emitter can check it — it comes
    /// from a `(wasm-data …)` export, from a shape generator's index companion
    /// (an ODD triangle count with uint16 indices lands here), or from a
    /// `(data …)` blob. A violation is a writeBuffer error in the browser and an
    /// abort natively, with nothing in the source to point at.
    fn checkWriteLength(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, len: u32, source: []const u8) Error!void {
        if (len % 4 == 0) return;
        self.diagnose(.sjon, self.locate(r, form), "", "buffer '{s}' is initialized from {s} with {d} bytes — WebGPU writes a buffer in multiples of 4", .{ name, source, len });
        return error.ValidationError;
    }

    fn emitBuffer(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        std.debug.assert(name.len > 0); // pre: named form (validator guarantees it)

        // VGPU-05 Task 1: a qualified uniform identity is `<buffer>:<path>`,
        // split at its first colon. A buffer name carrying `:` would make that
        // split ambiguous. The grammar proof lives in identity_test.zig (the
        // lexer emits no `.symbol` containing `:`, and a real document is
        // rejected with SJON's `positional_not_allowed`), so this guard is
        // belt-and-braces for a synthetic/host-built name — not the proof.
        if (std.mem.indexOfScalar(u8, name, ':') != null) {
            self.diagnose(.sjon, self.locate(r, form), "", "buffer name '{s}' contains ':' — qualified uniform identities are spelled '<buffer>:<field.path>', so a buffer name must not contain the separator", .{name});
            return error.ValidationError;
        }

        try self.checkMappableUsage(r, form, name);

        // usage bitfield from the symbol vector
        var usage: BufferUsage = .{};
        if (r.vectorNodes(form, "usage")) |elems| {
            for (elems) |e| values.applyUsage(&usage, r.elemSymbol(e) orelse "");
        }

        // `(buffer … :file "x.wasm")` (authored, or synthesized by `pngine/pass-v1`
        // for `(pass … :file …)`): size + initial bytes come from the WASM file's
        // data segment, not `:size`.
        if (r.string(form, "file")) |wasm_path| {
            return self.emitWasmDataBuffer(r, form, name, wasm_path, usage);
        }

        // `index-of S` sources size + initial bytes + index format from indexed
        // shape S's index companion (recorded by emitShapeData).
        const index_src: ?IndexData = if (r.symbol(form, "index-of")) |sname| self.tables.shape_index.get(sname) else null;

        const size = try self.resolveBufferSize(r, form, index_src);

        const mapped = r.symbol(form, "data");
        if (mapped != null or index_src != null) usage.copy_dst = true;

        try self.checkBufferSize(r, form, name, size, usage, mapped);
        if (index_src) |ix| try self.checkWriteLength(r, form, name, ix.byte_len, "its :index-of index data");
        if (mapped) |dname| {
            const written: u32 = if (self.tables.wasm_mesh_data.get(dname)) |w| w.byte_size else self.dataByteLen(dname);
            try self.checkWriteLength(r, form, name, written, "its :data source");
        }

        const reserved = try self.reservePool(r, form, .buffers, name);
        const base = reserved.base;
        const pool_size = reserved.size;
        // Record {size, usage} at the BASE id so the R1 checks can join it from a
        // reflected binding's (group, binding) → base buffer id. Pool instances
        // share the base's size/usage; the reflection anchor is the base. `loc` (the
        // `(buffer …)` form's user span) anchors the address-space check's squiggle
        // (R2b; validate_shaders only — null on the golden/parity path).
        try self.binds.buffer_meta.put(self.gpa, base, .{ .size = size, .usage = usage, .loc = if (self.validate_shaders) self.locate(r, form) else null });

        for (0..pool_size) |i| {
            const buffer_id = base + @as(u16, @intCast(i));
            self.builder.getEmitter().createBuffer(self.gpa, buffer_id, size, usage) catch return error.OutOfMemory;
            try self.initBufferData(r, form, buffer_id, index_src, mapped);
        }
    }

    /// Resolve a buffer's byte size: an `index-of` shape's index byte length, or
    /// an author `:size` number/expression, or a bare `(data …)`/`(wasm-data …)` name's
    /// recorded byte length.
    ///
    /// GPUBufferDescriptor.size is REQUIRED and these (plus `:file`, handled by
    /// the caller) are the arms that fill it, so naming none of them is a
    /// diagnostic. It was already refused — as a bare `EmitError`, i.e. "emit
    /// failed" with no span, which tells the author everything except where to
    /// look (spec/09 C.4).
    fn resolveBufferSize(self: *Emitter, r: *const Reader, form: NodeIndex, index_src: ?IndexData) Error!u32 {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: called on a (buffer …) form
        if (index_src) |ix| return ix.byte_len;
        const size_node = r.authorNode(form, "size") orelse {
            // `:data` sizes the buffer it fills. This was `byte-size`'s data-ref
            // arm — `:size verts` beside `:data verts`, the same
            // data named twice in 39 documents (02 R6/R10). An explicit numeric
            // `:size` still wins, because over-allocating past the data is a real
            // thing to want and the author said so.
            if (r.symbol(form, "data")) |dname| return self.dataByteLen(dname);
            const bname = r.symbol(form, "name") orelse "";
            self.diagnose(.sjon, self.locate(r, form), "", "buffer '{s}' names no size: give it :size (bytes or an expression), or :data a (data …) entry, or :index-of an indexed shape, or :file a data WASM", .{bname});
            return error.ValidationError;
        };
        // A bare name in `:size` is a `(define …)` reference since 05 §2's R7 gave
        // `byte-count` the reference arm, and the validator has already checked
        // that it resolves. This arm used to read it as a `(data …)` name — safe
        // while the type made a symbol unreachable, and a silent zero-byte buffer
        // the moment it stopped being (`dataByteLen` answers 0 for a name it does
        // not know). The define wins; the data reading survives for the caller
        // the arm was kept for, a lowering hook synthesizing a buffer, whose
        // nodes no validator has seen.
        if (r.tree.tagOf(size_node) == .symbol) {
            const sym = r.tree.symbolText(size_node);
            if (self.env.lookup(sym) == null) return self.dataByteLen(sym);
        }
        // The same funnel every numeric slot uses (`refuseNumeric`): a `:size`
        // that does not fit u32 (`(* NUM NUM)` with an over-large define), goes
        // negative, or lands on a fraction squiggles the expression and says
        // which rule refused it.
        return values.evalNodeU32(self.gpa, r.tree, self.schema, &self.env, size_node) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.refuseNumeric(r, size_node, "size", e),
        };
    }

    /// Byte length of a `(data …)` entry: inline bytes (`data_byte_len`) or a
    /// static `(wasm-data …)` mesh generator (`wasm_mesh_data.byte_size`). Zero
    /// for a name neither table knows — the cross-ref validator has already
    /// rejected a dangling one, so this is the unreachable arm.
    fn dataByteLen(self: *Emitter, name: []const u8) u32 {
        std.debug.assert(name.len > 0);
        if (self.tables.data_byte_len.get(name)) |n| return n;
        if (self.tables.wasm_mesh_data.get(name)) |w| return w.byte_size;
        return 0;
    }

    /// Strict emit-time buffer checks (gated on validate_shaders; the parity/golden
    /// harnesses leave it off):
    ///  - a buffer mapped from a `(data …)` entry must be large enough to hold it
    ///    (the `buffer_too_small` negative; mirrors the legacy
    ///    resources.validateBufferDataSize warning+EmitError);
    ///  - a uniform buffer must be at least 16 bytes (the `unaligned_uniform`
    ///    negative — a 12-byte vec3f uniform can't satisfy WebGPU's 16-byte uniform
    ///    layout floor). A 16-byte *multiple* rule is deliberately NOT used: boids'
    ///    valid 28-byte all-f32 uniform (`(* 7 4)`) is not a multiple of 16, so the
    ///    floor catches the negative without that false positive.
    fn checkBufferSize(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, size: u32, usage: BufferUsage, mapped: ?[]const u8) Error!void {
        std.debug.assert(name.len > 0); // pre: named buffer (for the diagnostics)
        if (!self.validate_shaders) return;
        if (mapped) |dname| {
            if (self.tables.data_byte_len.get(dname)) |dlen| {
                if (size < dlen) {
                    self.diagnose(.sjon, self.locate(r, form), "", "buffer '{s}' size ({d} bytes) is smaller than data '{s}' ({d} bytes)", .{ name, size, dname, dlen });
                    return error.EmitError;
                }
            }
        }
        if (usage.uniform and size > 0 and size < 16) {
            self.diagnose(.sjon, self.locate(r, form), "", "uniform buffer '{s}' size ({d} bytes) is below WebGPU's 16-byte uniform floor", .{ name, size });
            return error.EmitError;
        }
    }

    /// Initialize one buffer instance: record its explicit `:index-format`, then
    /// write initial bytes from an `index-of` source, a static `(wasm-data …)`
    /// generator, or a `(data …)` blob (`:data`).
    fn initBufferData(self: *Emitter, r: *const Reader, form: NodeIndex, buffer_id: u16, index_src: ?IndexData, mapped: ?[]const u8) Error!void {
        std.debug.assert(buffer_id < self.tables.buffers.next); // pre: id already allocated
        // Explicit `:index-format` for buffers bound as :index-buffer without an
        // :index-of source (e.g. GPU-generated indices); set_index_buffer reads
        // the same map the :index-of path fills below.
        if (index_src == null) {
            if (r.symbol(form, "index-format")) |fmt|
                try self.tables.buffer_index_formats.put(self.gpa, buffer_id, values.mapIndexFormat(fmt));
        }
        if (index_src) |ix| {
            self.builder.getEmitter().writeBuffer(self.gpa, buffer_id, 0, ix.data_id) catch return error.OutOfMemory;
            try self.tables.buffer_index_formats.put(self.gpa, buffer_id, ix.format);
        } else if (mapped) |dname| {
            if (self.tables.wasm_mesh_data.get(dname)) |w| {
                // Static `(wasm-data …)`: generate the bytes at create time. Legacy
                // uses call_id=0 with a zero-arg encoding (`&.{0}`); the read pairs
                // to it by the same call_id (see resources.emitBufferInitialization).
                const em = self.builder.getEmitter();
                em.callWasmFunc(self.gpa, 0, w.module_id, w.func_name_id, &.{0}) catch return error.OutOfMemory;
                em.writeBufferFromWasm(self.gpa, 0, buffer_id, 0, w.byte_size) catch return error.OutOfMemory;
            } else {
                const did = self.tables.data.get(dname) orelse return self.unresolvedRef(r, form, "the (data …) blob", dname);
                self.builder.getEmitter().writeBuffer(self.gpa, buffer_id, 0, did) catch return error.OutOfMemory;
            }
        }
    }

    /// Emit a `(pass … :file …)` / `(buffer … :file …)` storage buffer filled from a
    /// WASM file: parse `l`/`s`/`gen`, create the buffer (size from the `l` export),
    /// and fill it one of two ways.
    ///
    /// **No `gen` export — the common case, and it is a COMPILE-time constant.**
    /// The module has no function to call, so its linear memory holds exactly what
    /// its data segments put there, and the compiler has already read the file.
    /// It reads the bytes out (`wasm_data.readDataBytes`) and emits an ordinary
    /// `write_buffer` from the data section — the same opcode every static buffer
    /// uses, which every backend already implements.
    ///
    /// It did not always. Until §435 this path emitted `init_wasm_module` +
    /// `write_buffer_from_wasm` here too, and that pair is where the key died:
    ///
    ///   - `write_buffer_from_wasm`'s first operand is a CALL id, and this path
    ///     passed a MODULE id. The browser runtime looks the call up
    ///     (`ops.wcr[callId]`), finds nothing, and writes nothing — measured in
    ///     Chrome: `test_data_pass` rendered black, its own comment claiming
    ///     orange. With `gen` it worked only because both id tables start at 0.
    ///   - Native and headless stub both opcodes, so the fixture was `stub` in
    ///     `coverage.txt` and no render gate could hold it.
    ///   - `js_codegen.zig` read the same operands a THIRD way (offset as the
    ///     source, destination 0), which is the reading this path meant.
    ///
    /// One opcode carrying two operand meanings depending on which path emitted
    /// it is the defect; the fix is for this path not to need it. CLAUDE.md's
    /// Component Responsibilities table already says so — a generator runs in the
    /// compiler when it can.
    ///
    /// **With `gen`** the bytes are whatever the function computes, so the old
    /// emission stands: embed the binary, init the module, call `gen()`, copy its
    /// memory. That genuinely needs a runtime, and it is still browser-only.
    ///
    /// IO unavailable → emit error.
    fn emitWasmDataBuffer(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, wasm_path: []const u8, usage: BufferUsage) Error!void {
        std.debug.assert(name.len > 0);
        const wasm_bytes = self.readFile(wasm_path, MAX_DATA_FILE_BYTES, .data) catch |e| return self.unreadableFile(r, form, wasm_path, MAX_DATA_FILE_BYTES, .data, e);
        defer self.gpa.free(wasm_bytes);
        const info = wasm_data.parseWasmDataInfo(wasm_bytes) orelse {
            self.diagnose(.sjon, self.locate(r, form), "", "'{s}' is not a data WASM the compiler can read — it needs an exported `l` (byte length) and a data segment, and may export `gen`", .{wasm_path});
            return error.EmitError;
        };
        try self.checkWriteLength(r, form, name, info.byte_length, "its :file WASM `l` export");

        const buffer_id = try self.reserveId(r, form, .buffers, name);
        try self.binds.buffer_meta.put(self.gpa, buffer_id, .{ .size = info.byte_length, .usage = usage });
        const em = self.builder.getEmitter();
        em.createBuffer(self.gpa, buffer_id, info.byte_length, usage) catch return error.OutOfMemory;

        if (!info.has_gen) {
            // Static image: read the segments here, ship the bytes, not the binary.
            //
            // `l` is any non-negative i32 the FILE declares, and this branch is
            // the one that materialises that many bytes IN THE COMPILER. A
            // 65-byte `.wasm` declaring `l` = 2 GiB took 6.4 GB of RSS and then
            // died writing the payload, all from an input smaller than this
            // comment (§437). The budget is the shape generators' — it asks the
            // same question, how many bytes a compile may produce for the
            // payload. The `gen` shape below is NOT bounded by it: those bytes
            // are computed at runtime into a GPU buffer, so a large one is an
            // ordinary request rather than a compile-time allocation.
            if (info.byte_length > MAX_GENERATED_BYTES) {
                self.diagnose(.sjon, self.locate(r, form), "", "'{s}' declares `l` = {d} bytes, past the {d} MiB a compile may materialise — a data WASM with no `gen` export is read at COMPILE time and its bytes ship in the payload; export `gen` to compute them at runtime instead", .{ wasm_path, info.byte_length, MAX_GENERATED_BYTES / (1024 * 1024) });
                return error.EmitError;
            }
            const bytes = self.gpa.alloc(u8, info.byte_length) catch return error.OutOfMemory;
            defer self.gpa.free(bytes);
            @memset(bytes, 0); // memory no segment covers reads as zero
            if (!wasm_data.readDataBytes(wasm_bytes, info.start_offset, bytes)) {
                self.diagnose(.sjon, self.locate(r, form), "", "'{s}' declares `l` = {d} bytes at `s` = {d} but its data section cannot be read — a data WASM with no `gen` export is read at compile time, so its segments must be active and well-formed", .{ wasm_path, info.byte_length, info.start_offset });
                return error.EmitError;
            }
            const data_id = self.builder.addData(self.gpa, bytes) catch return error.OutOfMemory;
            em.writeBuffer(self.gpa, buffer_id, 0, data_id.toInt()) catch return error.OutOfMemory;
            return;
        }

        // `gen` computes the bytes, so the runtime needs the module itself — and
        // it reads them back out of `exports.memory`, falling back to the
        // `env.memory` it handed in. A memory exported under any OTHER name
        // (`m`, the spelling `test_data.wat` uses) is found by neither, so the
        // module runs and the buffer stays zero: a black canvas with no
        // diagnostic anywhere. Exporting no memory at all is fine — that module
        // is writing into the imported one.
        if (info.exports_memory and !info.memory_named_memory) {
            self.diagnose(.sjon, self.locate(r, form), "", "'{s}' exports `gen` but exports its memory under another name — the runtime reads a generated buffer from `exports.memory` (or the `env.memory` import), so name it `memory` or import one", .{wasm_path});
            return error.EmitError;
        }
        const wasm_data_id = self.builder.addData(self.gpa, wasm_bytes) catch return error.OutOfMemory;
        const module_id = try self.tables.wasm_modules.allocAnonymous();
        em.initWasmModule(self.gpa, module_id, wasm_data_id.toInt()) catch return error.OutOfMemory;
        const gen_name_id = self.builder.internString(self.gpa, "gen") catch return error.OutOfMemory;
        const gen_call_id = try self.tables.wasm_calls.allocAnonymous();
        em.callWasmFunc(self.gpa, gen_call_id, module_id, gen_name_id.toInt(), &.{0}) catch return error.OutOfMemory;
        // The call id, not the module id: `write_buffer_from_wasm` reads the
        // CALL's result as its source pointer, which is what the browser runtime
        // has always done and what the old module-id spelling only satisfied by
        // both tables starting at 0.
        // Offset 0, not `s`. The two offsets in play address different memories
        // and `write_buffer_from_wasm` only carries one: `s` says where the bytes
        // sit in the MODULE (which is why the no-`gen` path reads its segments
        // from there), while this operand is the destination in the GPU buffer —
        // `buffer_off` in the frozen wire (docs/abi.md §6.3), forwarded straight
        // to `queue.writeBuffer`. The buffer is created with size `l` and gets
        // `l` bytes, so the destination can only be 0; `s` there wrote past the
        // end of a buffer with no room for it, invisible while every fixture had
        // `s` = 0. The runtime's source is `gen`'s RETURN value, which is how a
        // generated module says the same thing `s` says for a stored one.
        em.writeBufferFromWasm(self.gpa, gen_call_id, buffer_id, 0, info.byte_length) catch return error.OutOfMemory;
    }

    /// Emit `init_wasm_module` for a `(wasm-call …)` declaration, deduped by `:file` path
    /// across calls (multiple calls may share one module). Records the call id + the
    /// source form so the frame-time write can read :func/:returns/:args. Runs in the
    /// legacy `wasm.emitWasmCalls` phase position (before shaders), so init_wasm_module
    /// is the first create-call in the log.
    fn emitWasmCallModule(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        _ = try self.reserveId(r, form, .wasm_calls, name);
        try self.tables.wasm_call_forms.put(self.gpa, name, form);

        // Check `:args` HERE, at the declaration, not only where the call is
        // inlined into a frame: a `(wasm-call …)` nothing references still has to
        // reject, and this runs before the `:file` read below so the diagnostic is
        // about the args rather than a missing file. The encode is pure — it reads
        // the form and fills a scratch buffer — so doing it twice is free of
        // consequence, and keeping ONE encoder means the check can't drift from
        // what actually gets written.
        var check_buf: [256]u8 = undefined;
        _ = try self.encodeWasmArgs(r, form, &check_buf);

        const url = try self.requiredString(r, form, "file");
        if (self.tables.wasm_modules.get(url)) |mid| {
            try self.tables.wasm_call_module_ids.put(self.gpa, name, mid);
            return;
        }
        // Registered under the file path, which is what the dedup above looks up.
        const module_id = try self.reserveId(r, form, .wasm_modules, url);
        const wasm_bytes = self.readFile(url, MAX_DATA_FILE_BYTES, .data) catch |e| return self.unreadableFile(r, form, url, MAX_DATA_FILE_BYTES, .data, e);
        defer self.gpa.free(wasm_bytes);
        const data_id = self.builder.addData(self.gpa, wasm_bytes) catch return error.OutOfMemory;
        self.builder.getEmitter().initWasmModule(self.gpa, module_id, data_id.toInt()) catch return error.OutOfMemory;
        try self.tables.wasm_call_module_ids.put(self.gpa, name, module_id);
    }

    /// Inline a `(write-buffer :data <call>)` whose `:data` names a (wasm-call …)
    /// into the current frame: call the WASM function, then write its
    /// `:returns`-many result bytes into the buffer.
    /// `call_id` ties the two opcodes together (the runtime caches the call result).
    /// Mirrors the legacy `wasm.emitWasmCallForBuffer`.
    fn emitWasmCallWrite(self: *Emitter, call_name: []const u8, buffer_id: u16, offset: u32) Error!void {
        const call_id = self.tables.wasm_calls.get(call_name) orelse return self.unresolvedRefUnlocated("(wasm-call …)", call_name);
        const module_id = self.tables.wasm_call_module_ids.get(call_name) orelse return self.unresolvedRefUnlocated("the WASM module of (wasm-call …)", call_name);
        const form = self.tables.wasm_call_forms.get(call_name) orelse return self.unresolvedRefUnlocated("the form of (wasm-call …)", call_name);
        const r = &self.src; // wasm-call lives in the source tree
        const func = try self.requiredSymbol(r, form, "func");
        const func_name_id = self.builder.internString(self.gpa, func) catch return error.OutOfMemory;
        const returns = try self.requiredString(r, form, "returns");
        const byte_len = opcodes.WasmReturnType.byteSize(returns) orelse {
            self.diagnose(.sjon, self.locate(r, form), "", "(wasm-call …) declares :returns '{s}', which is not a return type the wire can carry", .{returns});
            return error.EmitError;
        };
        var args_buf: [256]u8 = undefined;
        const args = try self.encodeWasmArgs(r, form, &args_buf);
        const em = self.builder.getEmitter();
        em.callWasmFunc(self.gpa, call_id, module_id, func_name_id.toInt(), args) catch return error.OutOfMemory;
        em.writeBufferFromWasm(self.gpa, call_id, buffer_id, offset, byte_len) catch return error.OutOfMemory;
    }

    /// Encode a `(wasm-call :args …)` vector to the runtime arg buffer:
    /// `[count:u8] ( [type:u8] [value:4]? )…`. Builtins (canvas-width / time-total / …)
    /// carry no value bytes — the runtime supplies them each frame; numeric literals
    /// carry 4 (u32 for integers, f32 otherwise). MockGPU does not record args, so the
    /// golden traces can't gate this; it is kept faithful for the real browser executor.
    ///
    /// Both rejects below are source errors the SCHEMA cannot catch: `wasm-arg` is
    /// an unconstrained `union [symbol number]` and `wasm-arg-list` an unbounded
    /// vector, so the validator passes anything shaped like a symbol or a number.
    fn encodeWasmArgs(self: *Emitter, r: *const Reader, form: NodeIndex, buf: *[256]u8) Error![]const u8 {
        const elems = r.vectorNodes(form, "args") orelse {
            buf[0] = 0;
            return buf[0..1];
        };
        // Over-cap is not a truncation to warn about — the count byte and the
        // wire schema's cap disagree, and every consumer resolves that
        // differently: the skipper and dispatcher walk 32 args and read the
        // surplus bytes as opcodes, the embedded executor walked all of them.
        // A 40-arg call compiled clean and panicked `pngine inspect` (§319).
        if (elems.len > MAX_WASM_ARGS) {
            self.diagnose(.sjon, self.locate(r, form), "", "wasm-call ':args' lists {d} arguments, but the call opcode carries at most {d} — the extra {d} cannot be encoded", .{ elems.len, MAX_WASM_ARGS, elems.len - MAX_WASM_ARGS });
            return error.ValidationError;
        }
        var off: usize = 1;
        var count: u8 = 0;
        for (elems) |e| {
            // Guaranteed by the cap above: MAX_WASM_ARGS args × 5 bytes + count.
            std.debug.assert(off + 5 <= buf.len);
            if (r.elemSymbol(e)) |sym| {
                // An unrecognised symbol used to encode as literal_f32 with four
                // zero bytes, so `:args [canvas-widht]` passed a silent 0.0 to
                // the WASM function forever. The schema's `wasm-arg-builtin`
                // member-set rejects the typo first (05 §4), which leaves this
                // arm meaning "the schema and `mapWasmArgType` disagree".
                const t = values.mapWasmArgType(sym) orelse {
                    self.diagnose(.sjon, self.locate(r, form), "", "internal: wasm-call ':args' builtin '{s}' passed validation but the emitter has no encoding for it", .{sym});
                    return error.ValidationError;
                };
                buf[off] = @backingInt(t);
                off += 1;
                count += 1;
                const vb = t.valueByteSize();
                if (vb > 0) {
                    @memset(buf[off .. off + vb], 0);
                    off += vb;
                }
            } else if (try self.elemF64Opt(r, e)) |num| {
                // A non-negative integer rides as u32; anything else (a fraction,
                // a negative) as f32 — `@intFromFloat` into u32 would trap on -1.
                const is_int = num >= 0 and num == @floor(num) and num <= @as(f64, std.math.maxInt(u32));
                const t: opcodes.WasmArgType = if (is_int) .literal_u32 else .literal_f32;
                buf[off] = @backingInt(t);
                off += 1;
                count += 1;
                if (is_int) {
                    const v: u32 = @intFromFloat(num);
                    @memcpy(buf[off .. off + 4], std.mem.asBytes(&v));
                } else {
                    const v: f32 = @floatCast(num);
                    @memcpy(buf[off .. off + 4], std.mem.asBytes(&v));
                }
                off += 4;
            } else {
                // Neither a symbol nor an evaluable number. The schema's
                // `wasm-arg` union admits only those two, so this is a broken
                // invariant rather than input — but dropping the element would
                // silently shorten the call's argument list, so it fails.
                std.debug.assert(false);
                self.diagnose(.sjon, self.locate(r, form), "", "internal: a (wasm-call …) :args element is neither a symbol nor an evaluable number after validation", .{});
                return error.EmitError;
            }
        }
        std.debug.assert(count == elems.len);
        buf[0] = count;
        return buf[0..off];
    }

    /// Read a file a `:file` key named, through the resolver.
    ///
    /// THE read. There is no other: the path rules (relative only, never
    /// climbing out of the document's directory) live in
    /// `FileResolver.read`, so they apply whether the bytes come from disk or
    /// from a table the browser handed in, and a future third source gets them
    /// for free.
    ///
    /// `kind` is recorded with the resolved path only after the bytes were
    /// actually handed over, so `validate --json`'s `dependencies` cannot name
    /// a file this compile failed to read (that failure is already a source
    /// error). The optional sink is null on every caller that did not ask.
    ///
    /// The `FilesystemResolver` is built here, per call, rather than stored on
    /// the Emitter: a `FileResolver` holds a pointer to its implementation, and
    /// an Emitter is returned BY VALUE from `init` (`Compiler.initEmitter` does
    /// exactly that), which would leave a stored one pointing at the moved-from
    /// copy. A local outlives the call and cannot be stale.
    ///
    /// Complexity: O(path.len) + the resolver's.
    fn readFile(
        self: *Emitter,
        rel_path: []const u8,
        limit: u32,
        kind: ?file_resolver.DependencyKind,
    ) file_resolver.ReadError![]u8 {
        std.debug.assert(rel_path.len > 0);
        std.debug.assert(limit > 0);
        const bytes = if (self.resolver) |r|
            try r.read(self.gpa, rel_path, limit)
        else blk: {
            const base = self.base_dir orelse return error.ReadFailed;
            const io = self.io orelse return error.ReadFailed;
            var fs = file_resolver.FilesystemResolver{ .base_dir = base, .io = io };
            break :blk try fs.resolver().read(self.gpa, rel_path, limit);
        };
        if (self.dependencies) |deps| {
            if (kind) |k| {
                deps.add(self.gpa, k, rel_path, bytes) catch {
                    self.gpa.free(bytes);
                    return error.OutOfMemory;
                };
            }
        }
        return bytes;
    }

    /// Read shape vertex formats from a shape sub-form's `:format` list, defaulting
    /// per shape kind (indexed → pos3+normal3, else → pos4+color4+uv2) as the
    /// legacy emitter does. Returns a slice into `buf`.
    ///
    /// The two failure modes here look alike and are NOT:
    ///   * an unrecognised symbol is unreachable — `shape-format`'s member-set in
    ///     `schema/pngine.sjon` lists exactly the six names `Format.fromString`
    ///     accepts, so a typo'd `norml3` is a `not_member` reject that never
    ///     reaches emit. Assert; in release fall back to the old silent skip.
    ///     That "exactly" was a hand-maintained mirror across two files until
    ///     r2-07: `fromString` is now `stringToEnum` (domain == the tag set by
    ///     construction) and `schema_parity_test.zig` asserts the member-set and
    ///     the tag set are equal, so the assertion below rests on a gate rather
    ///     than on a promise. Break either side and that test fails, not this.
    ///   * the 8-slot cap IS reachable, because members may REPEAT — a 9-element
    ///     `:format` validates cleanly. Truncating in silence builds a short
    ///     vertex layout that surfaces only as garbage geometry, so warn with the
    ///     dropped count (gated like every other `diagnoseWarn` caller).
    fn readShapeFormats(self: *Emitter, r: *const Reader, shape_form: NodeIndex, shape: shapes.ShapeType, buf: *[8]shapes.Format) []const shapes.Format {
        var n: usize = 0;
        if (r.vectorNodes(shape_form, "format")) |elems| {
            for (elems) |e| {
                if (n >= buf.len) break;
                const sym = r.elemSymbol(e) orelse continue;
                if (shapes.Format.fromString(sym)) |fmt| {
                    buf[n] = fmt;
                    n += 1;
                } else std.debug.assert(false); // schema member-set guarantees this
            }
            if (elems.len > buf.len and self.validate_shaders) {
                self.diagnoseWarn(.sjon, self.locate(r, shape_form), "", "shape ':format' lists {d} attributes but the vertex layout holds at most {d} — the last {d} were dropped", .{ elems.len, buf.len, elems.len - buf.len });
            }
        }
        if (n == 0) {
            if (shape.isIndexed()) {
                buf[0] = .position3;
                buf[1] = .normal3;
                n = 2;
            } else {
                buf[0] = .position4;
                buf[1] = .color4;
                buf[2] = .uv2;
                n = 3;
            }
        }
        return buf[0..n];
    }

    /// Read optional shape generator config (segments/rings/radius/… ) off a shape
    /// sub-form and bounds-check it. Absent keys keep the `ShapeConfig` defaults.
    ///
    /// The bounds live here rather than in the schema because shape sub-forms are
    /// `:open true` (`schema/pngine.sjon`: generator-specific config is accepted
    /// without enumerating it per shape), so these keys carry no value-kind and
    /// no numeric bounds at all. That left the generators asserting author input
    /// — a panic in the CLI, and in the ReleaseSmall wasm compiler an assert
    /// compiled out, so `(sphere :segments 0)` walked into the math (LEAK-11 B).
    fn readShapeConfig(self: *Emitter, r: *const Reader, shape_form: NodeIndex, shape: shapes.ShapeType, config: *shapes.ShapeConfig) Error!void {
        try self.readShapeConfigKeys(r, shape_form, config);
        if (shapes.checkConfig(shape, config.*)) |v| {
            self.diagnose(.sjon, self.locate(r, shape_form), "", "({s} …) :{s} is {d}, outside the generatable range {d}..{d} — no mesh with that many subdivisions fits the {d}-index cap", .{ @tagName(shape), v.key, v.value, v.min, v.max, shapes.MAX_VERTICES });
            return error.ValidationError;
        }
    }

    fn readShapeConfigKeys(self: *Emitter, r: *const Reader, shape_form: NodeIndex, config: *shapes.ShapeConfig) Error!void {
        if (try self.optU32(r, shape_form, "segments")) |v| config.segments = v;
        if (try self.optU32(r, shape_form, "rings")) |v| config.rings = v;
        if (try self.optF64(r, shape_form, "radius")) |v| config.radius = @floatCast(v);
        if (try self.optF64(r, shape_form, "thickness")) |v| config.thickness = @floatCast(v);
        if (try self.optF64(r, shape_form, "bottom-radius")) |v| config.bottom_radius = @floatCast(v);
        if (try self.optF64(r, shape_form, "top-radius")) |v| config.top_radius = @floatCast(v);
        if (try self.optF64(r, shape_form, "height")) |v| config.cone_height = @floatCast(v);
        if (try self.optU32(r, shape_form, "radial-subdivisions")) |v| config.radial_subdivisions = v;
        if (try self.optU32(r, shape_form, "body-subdivisions")) |v| config.body_subdivisions = v;
        if (try self.optU32(r, shape_form, "vertical-subdivisions")) |v| config.vertical_subdivisions = v;
        if (r.boolean(shape_form, "top-cap")) |v| config.top_cap = v;
        if (r.boolean(shape_form, "bottom-cap")) |v| config.bottom_cap = v;
        if (r.boolean(shape_form, "faceted")) |v| config.faceted = v;
    }

    fn emitTexture(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");

        const format_str = r.symbol(form, "format") orelse "rgba8unorm";
        const tex_format = values.mapTextureFormat(format_str);
        var usage: values.TextureUsage = .{};
        if (r.vectorNodes(form, "usage")) |elems| {
            for (elems) |e| values.applyTextureUsage(&usage, r.elemSymbol(e) orelse "");
        }
        const sample_count_raw: ?u32 = try self.optU32(r, form, "sample-count");
        const sample_count: u32 = sample_count_raw orelse 1;

        // Extended GPUTextureDescriptor fields (all optional, default to the WebGPU
        // defaults so an untouched texture stays byte-identical). `:dimension` is
        // spelled `1d`/`2d`/`3d` (a symbol member-set since SJON 1.3, §366) and
        // lowered to the encoder's 0/1/2.
        const dimension: u8 = (try self.dimensionCode(r, form, "dimension", values.textureDimensionCode)) orelse 1;
        const mip_level_count: u32 = (try self.optBounded(r, form, "mip-level-count", .positive)) orelse 1;

        // `:size` is GPUTextureDescriptor.size, one required member with three
        // spellings (02 R5): an `[w h d]` extent, `canvas` for a canvas-tracking
        // descriptor, or an `(image-bitmap …)` to take the decoded image's size.
        // The schema requires it, so "names no size" is unreachable from a
        // validated document — it used to be 256×256 out of nowhere, which is how
        // examples/webgpu_shadow_mapping.sjon ended up sampling a 256² shadow map
        // with a PCF kernel written for 1024² (spec/09 C.4).
        //
        // depthOrArrayLayers rides the extent's third element instead of its own
        // key: it is one member of GPUExtent3D, and a dictionary's members are
        // spelled together (02 R4).
        var depth_or_array_layers: u32 = 1;
        const size: DescriptorEncoder.TextureSize = size_blk: {
            if (r.vectorNodes(form, "size")) |elems| {
                std.debug.assert(elems.len >= 1 and elems.len <= 3); // extent3 bounds
                // GPUExtent3DDict's own defaults fill the absent dimensions: height
                // 1, depthOrArrayLayers 1. Not pngine's guess — WebGPU's, which is
                // why they are spelled here rather than materialized by the schema.
                const width = try self.elemBounded(r, elems[0], 1, .positive);
                const height: u32 = if (elems.len > 1) try self.elemBounded(r, elems[1], 1, .positive) else 1;
                if (elems.len > 2) depth_or_array_layers = try self.elemBounded(r, elems[2], 1, .positive);
                break :size_blk .{ .explicit = .{ .width = width, .height = height } };
            }
            const size_name = r.symbol(form, "size") orelse {
                self.diagnose(.sjon, self.locate(r, form), "", "internal: texture '{s}' has no :size after validation — :size is required", .{name});
                return error.ValidationError;
            };
            if (std.mem.eql(u8, size_name, "canvas")) break :size_blk .{ .canvas = .{ .scale = try self.canvasScale(r, form, name) } };
            // The bitmap id is embedded in the descriptor (created in the image-bitmap
            // phase, which runs before textures), so the raw descriptor compare ties
            // the two paths only when bitmap ids match (single bitmap → 0 == 0).
            const ib_id = self.tables.image_bitmaps.get(size_name) orelse return self.unresolvedRef(r, form, "image-bitmap", size_name);
            break :size_blk .{ .image_bitmap = ib_id };
        };
        // `:scale` is a canvas-tracking concept: an explicit extent already IS
        // the size the author wants, and an `(image-bitmap …)` is the image's.
        // Refused on either rather than encoded and ignored (the §409 class).
        if (size != .canvas and r.authorNode(form, "scale") != null) {
            self.diagnose(.sjon, self.locate(r, r.authorNode(form, "scale").?), "", "texture '{s}' sets :scale without `:size canvas` — the key is a FRACTION of the canvas, and this texture's size is already fixed by its own :size", .{name});
            return error.ValidationError;
        }
        try self.checkTextureShape(r, form, name, .{
            .sample_count = sample_count,
            .mip_level_count = mip_level_count,
            .layers = depth_or_array_layers,
            .dimension = dimension,
            .usage = usage,
        });

        const desc = DescriptorEncoder.encodeTextureOpts(self.gpa, .{
            .size = size,
            .format = tex_format,
            .usage = usage,
            .depth_or_array_layers = depth_or_array_layers,
            .dimension = dimension,
            .mip_level_count = mip_level_count,
            .sample_count = sample_count,
        }) catch return error.OutOfMemory;
        defer self.gpa.free(desc);
        const desc_id = self.builder.addData(self.gpa, desc) catch return error.OutOfMemory;

        const reserved = try self.reservePool(r, form, .textures, name);
        const base = reserved.base;
        const pool_size = reserved.size;
        // Record {format, loc} at the BASE id so the R4 texture sample-class check
        // can join it from a reflected binding's (group, binding) → base texture id.
        // Pool instances share the base's descriptor (same format). `loc` (the
        // `(texture …)` form's user span) anchors the check's squiggle (R2b;
        // validate_shaders only — null on the golden/parity path).
        //
        // Plan 02 Task 2 adds the complete calculator descriptor. It is recorded
        // UNCONDITIONALLY — a `(write-texture …)` check runs on the golden/parity
        // path too. A canvas/image extent has no concrete size at compile time,
        // so that arm records only the extent-independent facts and never an
        // invented extent (plan 03 validates after resolution).
        const layout_dimension: texture_layout.Dimension = switch (dimension) {
            0 => .d1,
            1 => .d2,
            else => .d3,
        };
        const descriptor: ?texture_layout.TextureDescriptor = switch (size) {
            .explicit => |ext| .{
                .size = .{
                    .width = ext.width,
                    .height = ext.height,
                    .depth_or_array_layers = depth_or_array_layers,
                },
                .dimension = layout_dimension,
                .format = tex_format,
                .usage = usage,
                .sample_count = sample_count,
                .mip_level_count = mip_level_count,
                .extent_source = .explicit,
            },
            .canvas, .image_bitmap => null,
        };
        const dynamic: ?DynamicTextureMeta = switch (size) {
            .explicit => null,
            .canvas => .{
                .extent_source = .canvas,
                .dimension = layout_dimension,
                .mip_level_count = mip_level_count,
                .sample_count = sample_count,
                .layers = depth_or_array_layers,
            },
            .image_bitmap => .{
                .extent_source = .image_bitmap,
                .dimension = layout_dimension,
                .mip_level_count = mip_level_count,
                .sample_count = sample_count,
                .layers = depth_or_array_layers,
            },
        };
        try self.binds.texture_meta.put(self.gpa, base, .{
            .format = tex_format,
            .format_str = format_str,
            .sample_count = sample_count_raw,
            .usage = usage,
            .loc = if (self.validate_shaders) self.locate(r, form) else null,
            .descriptor = descriptor,
            .dynamic = dynamic,
        });

        for (0..pool_size) |i| {
            const texture_id = base + @as(u16, @intCast(i));
            self.builder.getEmitter().createTexture(self.gpa, texture_id, desc_id.toInt()) catch return error.OutOfMemory;
        }
    }

    /// Emit an explicit `(texture-view …)`: encode its GPUTextureViewDescriptor and
    /// emit a create_texture_view over the source texture's BASE id. The view gets
    /// its own id (a separate space from texture ids); a `(entry :texture-view …)`
    /// binds it as resource_type explicit_texture_view.
    /// The descriptor facts `checkTextureShape` judges, already resolved by
    /// `emitTexture` (defaults applied, expressions evaluated). `dimension` is the
    /// encoder's code: 0 = 1d, 1 = 2d, 2 = 3d.
    const TextureShape = struct {
        sample_count: u32,
        mip_level_count: u32,
        layers: u32,
        dimension: u8,
        usage: values.TextureUsage,
    };

    /// Read `(texture :size canvas :scale …)` — the fraction of the canvas the
    /// texture takes in each dimension, 1.0 when absent.
    ///
    /// The schema bounds it to (0, 8]; this re-reads the low end because the
    /// value may be an EXPRESSION, and an expression's result is not something
    /// the validator's numeric bounds ever saw. A texture with no texels is
    /// invalid GPU in every direction, and the runtime's clamp to one texel
    /// would turn the mistake into a 1×1 render target nobody asked for.
    fn canvasScale(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!f32 {
        const v = (try self.optF64(r, form, "scale")) orelse return 1.0;
        // Range-check the NARROWED value, not the f64. The wire field is an
        // f32, and `1e-308` is a positive double that becomes exactly 0.0 as an
        // f32 — it passed a check written against `v` and reached the encoder's
        // `assert(scale > 0)` as a zero-texel texture. Found by the mutation
        // sweep, which is where a denormal comes from.
        const f: f32 = @floatCast(v);
        if (f > 0.0 and f <= 8.0) return f;
        self.diagnose(.sjon, self.locate(r, r.authorNode(form, "scale") orelse form), "", "texture '{s}' sets :scale {e} — a canvas fraction is greater than 0 and at most 8, as an f32 (the wire carries it as one, so a value that narrows to zero is refused here)", .{ name, v });
        return error.ValidationError;
    }

    /// C16 (05 §5) — what a texture's own descriptor has to agree with. Every rule
    /// here is one line of WebGPU's "validating GPUTextureDescriptor", and every
    /// one of them is a createTexture error the author currently meets as a blank
    /// canvas and a console line:
    ///
    /// - `sampleCount` is 1 or 4, and nothing else. The schema bounds the key as a
    ///   count, which cannot say "one of these two".
    /// - Above 1 it means multisampling, which is defined for a 2d texture with
    ///   one mip level and one layer, usable as an attachment and not as storage —
    ///   a storage write addresses a texel, and a multisampled texel is N samples.
    /// - The attachment usage itself needs a 2d or 3d texture: a render pass
    ///   rasterizes, and there is nothing to rasterize into along one axis.
    ///
    /// Left out deliberately: "the format must support multisampling", which needs
    /// the capability table rather than the format enum, and the extent-derived
    /// rules (a 1d texture's height, the mip-count ceiling), which are unknowable
    /// when `:size` is `canvas` or an `(image-bitmap …)`.
    fn checkTextureShape(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, shape: TextureShape) Error!void {
        const loc = self.locate(r, form);
        if (shape.sample_count != 1 and shape.sample_count != 4) {
            self.diagnose(.sjon, loc, "", "texture '{s}' sets :sample-count {d} — WebGPU takes 1 or 4 and nothing between", .{ name, shape.sample_count });
            return error.ValidationError;
        }
        if (shape.sample_count > 1) {
            if (shape.dimension != 1) {
                self.diagnose(.sjon, loc, "", "texture '{s}' sets :sample-count {d} on a {s} texture — multisampling is defined for 2d textures only", .{ name, shape.sample_count, if (shape.dimension == 0) "1d" else "3d" });
                return error.ValidationError;
            }
            if (shape.mip_level_count != 1) {
                self.diagnose(.sjon, loc, "", "texture '{s}' sets :sample-count {d} with :mip-level-count {d} — a multisampled texture has one level, because N samples per texel cannot be filtered down a mip chain", .{ name, shape.sample_count, shape.mip_level_count });
                return error.ValidationError;
            }
            if (shape.layers != 1) {
                self.diagnose(.sjon, loc, "", "texture '{s}' sets :sample-count {d} with {d} array layers — a multisampled texture has one", .{ name, shape.sample_count, shape.layers });
                return error.ValidationError;
            }
            if (shape.usage.storage_binding) {
                self.diagnose(.sjon, loc, "", "texture '{s}' is :sample-count {d} and storage-binding — a storage write addresses one texel, and a multisampled texel is {d} samples", .{ name, shape.sample_count, shape.sample_count });
                return error.ValidationError;
            }
            if (!shape.usage.render_attachment) {
                self.diagnose(.sjon, loc, "", "texture '{s}' is :sample-count {d} without render-attachment usage — multisampling happens during rasterization, so a multisampled texture has to be attachable", .{ name, shape.sample_count });
                return error.ValidationError;
            }
        }
        if (shape.usage.render_attachment and shape.dimension == 0) {
            self.diagnose(.sjon, loc, "", "texture '{s}' is :dimension 1d with render-attachment usage — a render pass rasterizes into a 2d or 3d target", .{name});
            return error.ValidationError;
        }
    }

    fn emitTextureView(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const tex_name = try self.requiredSymbol(r, form, "texture");
        const texture_id = self.tables.textures.get(tex_name) orelse return self.unresolvedRef(r, form, "texture", tex_name);

        // `:aspect` maps all→0, stencil-only→1, depth-only→2. `:format` overrides the
        // view's texel format (default = the texture's own). Both encoded as enum bytes.
        const aspect_symbol = r.symbol(form, "aspect");
        const aspect: u8 = if (aspect_symbol) |a|
            (if (std.mem.eql(u8, a, "stencil-only")) @as(u8, 1) else if (std.mem.eql(u8, a, "depth-only")) @as(u8, 2) else @as(u8, 0))
        else
            0;
        const format_symbol = r.symbol(form, "format");
        const view_format: ?values.TextureFormat = if (format_symbol) |f| values.mapTextureFormat(f) else null;

        // The descriptor's members are read once and recorded beside the emitted
        // bytes: plan 09's render-pass checks follow a view to its source texture
        // and must apply the VIEW's own range, format and aspect, not the base
        // texture's (see `attachmentInfo`). `encodeTextureView` gets the same
        // values, so the compiler-side mirror and the runtime descriptor cannot
        // disagree about a default.
        const dimension = try self.dimensionCode(r, form, "dimension", values.viewDimensionCode);
        const base_mip_level = (try self.optU32(r, form, "base-mip-level")) orelse 0;
        const mip_level_count = try self.optBounded(r, form, "mip-level-count", .positive);
        const base_array_layer = (try self.optU32(r, form, "base-array-layer")) orelse 0;
        const array_layer_count = try self.optBounded(r, form, "array-layer-count", .positive);

        const desc = DescriptorEncoder.encodeTextureView(self.gpa, .{
            // `:dimension` — the IDL member (GPUTextureViewDescriptor.dimension);
            // the BGL resource forms below keep `:view-dimension`, theirs IS
            // `viewDimension` (audit 09 D19).
            .dimension = dimension,
            .aspect = if (aspect_symbol != null) aspect else null,
            .base_mip_level = base_mip_level,
            .mip_level_count = mip_level_count,
            .base_array_layer = base_array_layer,
            .array_layer_count = array_layer_count,
            .format = if (view_format) |f| @backingInt(f) else null,
        }) catch return error.OutOfMemory;
        defer self.gpa.free(desc);
        const desc_id = self.builder.addData(self.gpa, desc) catch return error.OutOfMemory;

        const view_id = try self.reserveId(r, form, .texture_views, name);
        try self.binds.view_meta.put(self.gpa, view_id, .{
            .texture_id = texture_id,
            .texture_name = tex_name,
            .dimension = dimension,
            .aspect = aspect,
            .base_mip_level = base_mip_level,
            .mip_level_count = mip_level_count,
            .base_array_layer = base_array_layer,
            .array_layer_count = array_layer_count,
            .format = view_format,
            .format_str = format_symbol,
        });
        self.builder.getEmitter().createTextureView(self.gpa, view_id, texture_id, desc_id.toInt()) catch return error.OutOfMemory;
    }

    fn emitSampler(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        try self.checkAnisotropyFilters(r, form, name);
        const compare: ?u8 = if (r.symbol(form, "compare")) |c| values.mapCompareFunction(c) else null;

        // Per-axis address modes: `:address-mode` is the all-three shorthand;
        // `:address-mode-u/v/w` override a single axis. U and V are always emitted
        // (default clamp-to-edge, as they were before this key set existed). W is
        // emitted only when explicitly addressed OR the shorthand is present — a
        // plain sampler omits it and the runtime defaults W to clamp, keeping the
        // old encoding byte-identical.
        const shorthand = r.symbol(form, "address-mode");
        const w_sym = r.symbol(form, "address-mode-w") orelse shorthand;
        const opts: DescriptorEncoder.SamplerOptions = .{
            .mag_filter = values.mapFilterMode(r.symbol(form, "mag-filter")),
            .min_filter = values.mapFilterMode(r.symbol(form, "min-filter")),
            .address_mode_u = values.mapAddressMode(r.symbol(form, "address-mode-u") orelse shorthand),
            .address_mode_v = values.mapAddressMode(r.symbol(form, "address-mode-v") orelse shorthand),
            .address_mode_w = if (w_sym) |s| values.mapAddressMode(s) else null,
            .mipmap_filter = if (r.symbol(form, "mipmap-filter")) |s| values.mapFilterMode(s) else null,
            .lod_min_clamp = if (try self.optF64(r, form, "lod-min-clamp")) |n| @floatCast(n) else null,
            .lod_max_clamp = if (try self.optF64(r, form, "lod-max-clamp")) |n| @floatCast(n) else null,
            .max_anisotropy = if (try self.optBounded(r, form, "max-anisotropy", .anisotropy)) |n| @intCast(n) else null,
            .compare = compare,
        };

        const desc = DescriptorEncoder.encodeSamplerOpts(self.gpa, opts) catch return error.OutOfMemory;
        defer self.gpa.free(desc);
        const desc_id = self.builder.addData(self.gpa, desc) catch return error.OutOfMemory;

        const sampler_id = try self.reserveId(r, form, .samplers, name);
        // Record {comparison, loc} so the R4 sampler check can join it from a
        // reflected binding's (group, binding) → sampler id. A `:compare` function
        // makes this a comparison sampler (the WGSL `sampler_comparison` shape).
        // `loc` (the `(sampler …)` form's user span) anchors the squiggle (R2b;
        // validate_shaders only — null on the golden/parity path).
        try self.binds.sampler_meta.put(self.gpa, sampler_id, .{ .comparison = r.symbol(form, "compare") != null, .loc = if (self.validate_shaders) self.locate(r, form) else null });
        self.builder.getEmitter().createSampler(self.gpa, sampler_id, desc_id.toInt()) catch return error.OutOfMemory;
    }

    /// Emits a JSON descriptor, not `DescriptorEncoder` TLV bytes. That is the
    /// rule, not an oversight: the render-pipeline dictionary is arrays of
    /// dictionaries of optional dictionaries (`vertex.buffers[].attributes[]`,
    /// `fragment.targets[].blend.{color,alpha}`, depthStencil, multisample),
    /// which a flat `[tag][field][value]` table cannot express — and gpu.js
    /// passes most of the parsed object to WebGPU verbatim. Flat descriptors
    /// (texture, sampler, bind-group entries, COMPUTE pipeline) go binary. The
    /// choice is frozen per opcode by docs/abi.md §6.1-6.5; see the full rule in
    /// descriptor_encoder.zig's header.
    fn emitRenderPipeline(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(self.gpa);
        // One descriptor path for both hand-authored and pngine/pass-v1 pipelines:
        // the hook emits the canonical positional (vertex …)(fragment …) stages (§86
        // retired the legacy flat `:flat-module` shape).
        // Stage validation up front (gated on validate_shaders; a no-op on the
        // golden/parity path) so the appenders below are pure JSON emission. Vertex
        // checks before fragment — the same order the in-appender checks ran in.
        const vtx = try self.requiredChild(r, form, "vertex");
        // Not gated on validate_shaders: this one reads the document, not the
        // shaders, so it holds on every path the emitter has.
        try self.checkMultisample(r, form, name);
        try self.checkDepthStencilState(r, form, name);
        try self.checkStageEntry(r, vtx);
        try self.checkVertexAttributes(r, vtx);
        try self.checkStageOverridesOf(r, vtx, .vertex);
        if (r.child(form, "fragment")) |frag| {
            try self.checkBlendableTargets(r, frag, name);
            try self.checkStageEntry(r, frag);
            try self.checkFragmentTargets(r, frag);
            try self.checkStageOverridesOf(r, frag, .fragment);
        }

        try json.append(self.gpa, '{');
        // Explicit pipeline layout (superseding the auto-derived layout). Emitted
        // first so the appenders below (which lead with a comma-free "vertex":…)
        // remain a valid continuation. Absent → no key → auto-layout, byte-identical.
        if (pipelineLayoutName(r, form)) |pl_name| {
            const pl_id = self.tables.pipeline_layouts.get(pl_name) orelse return self.unresolvedRef(r, form, "pipeline-layout", pl_name);
            try json.appendSlice(self.gpa, "\"layoutId\":");
            try appendInt(self.gpa, &json, pl_id);
            try json.append(self.gpa, ',');
        }
        try self.appendVertexStage(&json, r, form);
        if (r.child(form, "fragment")) |_| try self.appendFragmentStage(&json, r, form);
        if (r.child(form, "primitive")) |prim| try self.appendPrimitive(&json, r, prim);
        if (r.child(form, "depth-stencil")) |ds| try self.appendDepthStencil(&json, r, ds);
        if (r.child(form, "multisample")) |ms| try self.appendMultisample(&json, r, ms);
        try json.append(self.gpa, '}');

        const data_id = self.builder.addData(self.gpa, json.items) catch return error.OutOfMemory;
        const pid = try self.reserveId(r, form, .pipelines, name);
        self.builder.getEmitter().createRenderPipeline(self.gpa, pid, data_id.toInt()) catch return error.OutOfMemory;
        try self.recordLayoutMode(r, form, pid);
        // Per-pipeline uniform join: record (module → pid) for each stage.
        try self.recordStageModule(r, vtx, pid, .vertex);
        if (r.child(form, "fragment")) |frag| try self.recordStageModule(r, frag, pid, .fragment);
        // R5a: record this pipeline's attachment state for the render-pass join
        // (no-op with validation off — the golden/parity path never reads it).
        try self.recordRenderPipelineMeta(r, form, pid);
    }

    /// Record a render stage's (module, entry → pipeline) instantiation row, the
    /// module name read the `stageShader` way. A stage with no resolvable module
    /// records nothing (the emitter's own resolution already errored or defaulted).
    ///
    /// The entry is resolved the same way every other per-stage check resolves
    /// it, and a failure here is SWALLOWED: `checkStageEntry` ran a few lines
    /// above in `emitRenderPipeline` and already reported anything wrong, so a
    /// second diagnostic would be a duplicate. An unresolved entry records the
    /// empty string, which the reach join reads as "every entry of the module" —
    /// the behaviour that predates this row carrying an entry at all.
    fn recordStageModule(self: *Emitter, r: *const Reader, section: NodeIndex, pid: u16, stage: reflect.EntryPoint.Stage) Error!void {
        const mname = r.symbol(section, "module") orelse return;
        const entry = self.resolveStageEntry(r, section, stage) catch "";
        try self.recordModulePipeline(mname, entry, pid);
    }

    /// Append one (module, entry → pipeline) row, skipping an exact duplicate.
    /// A pipeline whose vertex and fragment stages share one module now records
    /// TWO rows (one per entry), which it must: the two stages reach different
    /// bindings, and collapsing them is the per-module reasoning §392 is about.
    /// Bounded linear scan — documents hold a handful of pipelines × stages.
    fn recordModulePipeline(self: *Emitter, module: []const u8, entry: []const u8, pid: u16) Error!void {
        std.debug.assert(module.len > 0);
        std.debug.assert(pid < self.tables.pipelines.next);
        for (self.binds.module_pipelines.items) |mp| {
            if (mp.pipeline == pid and std.mem.eql(u8, mp.module, module) and std.mem.eql(u8, mp.entry, entry)) return;
        }
        try self.binds.module_pipelines.append(self.gpa, .{ .module = module, .entry = entry, .pipeline = pid });
    }

    /// Record a render-pipeline's draw-time attachment state (color target formats,
    /// depth format presence/value, sample count) for the R5a render-pass ↔ pipeline
    /// agreement checks. Gated on `validate_shaders`; a re-walk of the just-emitted
    /// `(render-pipeline …)` form (precedent: `checkFragmentTargets`). Author
    /// spellings are borrowed from `r`'s tree (source OR lowered — both live for the
    /// whole emit). See `PipelineMeta` for the `targets_known` semantics.
    fn recordRenderPipelineMeta(self: *Emitter, r: *const Reader, form: NodeIndex, pid: u16) Error!void {
        if (!self.validate_shaders) return;
        var meta: PipelineMeta = .{};

        if (r.child(form, "fragment")) |frag| {
            var total: u16 = 0;
            var t_it = r.childrenWithHead(frag, "color-target");
            while (t_it.next()) |t| {
                // `:format` is required (spec/09 B); the `orelse` is a guard, not a default.
                const spelling = r.symbol(t, "format") orelse "preferred-canvas-format";
                if (meta.targets_len < meta.targets.len) {
                    meta.targets[meta.targets_len] = .{ .fmt = values.mapTextureFormat(spelling), .spelling = spelling };
                    meta.targets_len += 1;
                }
                total += 1;
            }
            meta.targets_total = total;
            // Zero targets is degenerate — treat as unknown (skip), never "the
            // pipeline writes zero color targets". `fragment-section`'s `:min 1`
            // means a validated document cannot get here.
            meta.targets_known = total > 0;
        } else {
            // No fragment stage → a depth-only pipeline (shadow map / depth pre-pass);
            // the color-target count is KNOWN to be zero.
            meta.targets_known = true;
            meta.targets_total = 0;
        }

        if (r.child(form, "depth-stencil")) |ds| {
            meta.ds_present = true;
            // `:format` is REQUIRED (GPUDepthStencilState.format, spec/09 C.1) —
            // the validator rejects its absence, so this is not the old
            // "omitted :format skips check #8b" path.
            const f = try self.requiredSymbol(r, ds, "format");
            meta.ds_format = values.mapTextureFormat(f);
            meta.ds_spelling = f;
        }

        if (r.child(form, "multisample")) |ms| {
            meta.ms_count = try self.optU32(r, ms, "count");
            meta.ms_stated = r.authorNode(ms, "count") != null;
        }

        if (r.child(form, "primitive")) |prim| {
            meta.topology = r.symbol(prim, "topology") orelse "";
            meta.strip_index_format = r.symbol(prim, "strip-index-format") != null;
        }

        try self.binds.pipeline_meta.put(self.gpa, pid, meta);
    }

    fn emitComputePipeline(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        // The stage is a `(compute …)` child, the same GPUProgrammableStage the
        // vertex and fragment stages carry (02 R2 / D10). `compute-pipeline-section`
        // requires exactly one, so its absence here is an internal error.
        const stage = try self.requiredChild(r, form, "compute");
        const module = try self.requiredSymbol(r, stage, "module");
        const shader_id = self.tables.shaders.get(module) orelse return self.unresolvedRef(r, form, "shader-module", module);
        // Explicit `:entry` must exist in the module; an omitted one resolves to
        // the module's SOLE compute entry, per WebGPU's rule for an absent
        // `GPUProgrammableStage.entryPoint` (`inferStageEntry`) — it used to
        // default to the literal "main", which is a guess, not a fact about the
        // shader. The workgroup-size limit check runs on the resolved entry this
        // pipeline actually instantiates.
        const entry = try self.resolveStageEntry(r, stage, .compute);
        if (self.validate_shaders) {
            // Squiggle the `:entry` value when explicit, else the stage form.
            const eloc = self.locate(r, r.authorNode(stage, "entry") orelse stage);
            if (r.symbol(stage, "entry")) |explicit| try self.assertEntryExists(module, explicit, eloc);
            try self.checkWorkgroupSize(module, entry, self.locate(r, form));
            try self.checkStageOverrides(module, entry, self.locate(r, form));
            self.warnBlindWorkgroupSize(module, entry, self.locate(r, form));
        }

        var blob: std.ArrayList(u8) = .empty;
        defer blob.deinit(self.gpa);
        try blob.append(self.gpa, 0x06); // DescriptorType.compute_pipeline
        try blob.append(self.gpa, @intCast(shader_id & 0xFF));
        try blob.append(self.gpa, @intCast((shader_id >> 8) & 0xFF));
        const entry_len: u8 = @intCast(@min(entry.len, 255));
        try blob.append(self.gpa, entry_len);
        try blob.appendSlice(self.gpa, entry[0..entry_len]);
        // Optional trailing u16 pipeline-layout id at offset 4+entry_len (the slot
        // gpu.js and native both probe past the entry point). Absent → the runtimes
        // read no id → auto-layout, and the blob is byte-identical to before.
        if (pipelineLayoutName(r, form)) |pl_name| {
            const pl_id = self.tables.pipeline_layouts.get(pl_name) orelse return self.unresolvedRef(r, form, "pipeline-layout", pl_name);
            try blob.append(self.gpa, @intCast(pl_id & 0xFF));
            try blob.append(self.gpa, @intCast((pl_id >> 8) & 0xFF));
        }

        const data_id = self.builder.addData(self.gpa, blob.items) catch return error.OutOfMemory;
        const pid = try self.reserveId(r, form, .pipelines, name);
        self.builder.getEmitter().createComputePipeline(self.gpa, pid, data_id.toInt()) catch return error.OutOfMemory;
        try self.recordLayoutMode(r, form, pid);
        // Per-pipeline uniform join: record (module, entry → pid) for the compute stage.
        try self.recordModulePipeline(module, entry, pid);
    }

    /// Emit an explicit `(bind-group-layout :name … (entry …)…)` (uniform_access):
    /// build the legacy JSON descriptor `{"entries":[{"binding":N,"visibility":F,
    /// "buffer":{"type":"T"}}]}` (hand-rolled, like `emitRenderPipeline`'s), add it
    /// to the data section, and `createBindGroupLayout`. Recorded in
    /// `tables.bind_group_layouts` for a (bind-group … :layout …) to target.
    fn emitBindGroupLayout(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");

        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(self.gpa);
        try json.appendSlice(self.gpa, "{\"entries\":[");
        var first = true;
        var bgle_it = r.childrenWithHead(form, "entry");
        while (bgle_it.next()) |c| {
            // GPUBindGroupLayoutEntry: exactly one resource — the schema's
            // (`bgl-resource :min-children 1 :max-children 1`, SJON 1.4), so
            // every entry reaching here has exactly one. Two used to bind
            // whichever `appendBglEntry` tested first; none emitted `"buffer":{}`
            // — a fabricated uniform binding (the spec/09 bug class).
            if (!first) try json.append(self.gpa, ',');
            first = false;
            try self.appendBglEntry(&json, r, c);
        }
        try json.appendSlice(self.gpa, "]}");

        const data_id = self.builder.addData(self.gpa, json.items) catch return error.OutOfMemory;
        const layout_id = try self.reserveId(r, form, .bind_group_layouts, name);
        self.builder.getEmitter().createBindGroupLayout(self.gpa, layout_id, data_id.toInt()) catch return error.OutOfMemory;
    }

    /// `:dimension` / `:view-dimension`: absent → null; present → its encoder
    /// code. The members are spelled as WebGPU spells them (`2d`, `2d-array`,
    /// `cube`; SJON 1.3, §366), and a digit-leading spelling reaches the tree as
    /// a `number_with_unit`, so this reads through `Reader.memberSpelling`, not
    /// `symbol()`. A present value the mapper does not know is a schema/emitter
    /// desync — the validator accepted it — and is an internal error, never a
    /// silent default (spec/09's bug class).
    fn dimensionCode(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        key: []const u8,
        comptime map: fn ([]const u8) ?u8,
    ) Error!?u8 {
        std.debug.assert(key.len > 0);
        const node = r.authorNode(form, key) orelse return null;
        var buf: [32]u8 = undefined;
        const spelling = r.memberSpelling(form, key, &buf) orelse "";
        const code = map(spelling) orelse {
            self.diagnose(.sjon, self.locate(r, node), "", "internal: :{s} value is not a member the emitter maps ({s})", .{ key, spelling });
            return error.EmitError;
        };
        std.debug.assert(code <= 5);
        return code;
    }

    /// Emit an explicit `(pipeline-layout :name … :bind-group-layouts [bgl0 …])`:
    /// resolve each referenced (bind-group-layout …) to its id and emit the JSON
    /// descriptor `{"bindGroupLayouts":[id0,id1,…]}` (the shape gpu.js's
    /// create_pipeline_layout and native's JSON parser both consume), then
    /// `createPipelineLayout`. Recorded in `tables.pipeline_layouts` for a
    /// (render-pipeline … :layout …) to embed as its `layoutId`.
    fn emitPipelineLayout(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const elems = try self.requiredVector(r, form, "bind-group-layouts");

        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(self.gpa);
        try json.appendSlice(self.gpa, "{\"bindGroupLayouts\":[");
        for (elems, 0..) |e, i| {
            const bgl_name = r.elemSymbol(e) orelse {
                self.diagnose(.sjon, self.locate(r, form), "", "internal: :bind-group-layouts element {d} is not a symbol after validation", .{i});
                return error.EmitError;
            };
            const bgl_id = self.tables.bind_group_layouts.get(bgl_name) orelse return self.unresolvedRef(r, form, "bind-group-layout", bgl_name);
            if (i != 0) try json.append(self.gpa, ',');
            try appendInt(self.gpa, &json, bgl_id);
        }
        try json.appendSlice(self.gpa, "]}");

        const data_id = self.builder.addData(self.gpa, json.items) catch return error.OutOfMemory;
        const layout_id = try self.reserveId(r, form, .pipeline_layouts, name);
        self.builder.getEmitter().createPipelineLayout(self.gpa, layout_id, data_id.toInt()) catch return error.OutOfMemory;
    }

    /// Append one BGL entry `{"binding":N,"visibility":F,"buffer":{"type":"T"}}`,
    /// structurally the legacy `buildBGLEntryJson`. visibility is the OR of the
    /// `:visibility [vertex fragment …]` stage bits. All four resource kinds are
    /// modeled — `(buffer …)`, `(sampler …)`, `(texture …)`, `(storage-texture …)`
    /// — one JSON member each. The golden traces compare descriptors structurally,
    /// so key order is irrelevant.
    ///
    /// JSON while a bind GROUP is binary — the entries differ in shape, which is
    /// what decides: a bind-group entry is a fixed `[binding][type][id]` row, a
    /// LAYOUT entry is a dictionary with four mutually-exclusive optional
    /// sub-dictionaries. gpu.js hands this straight to createBindGroupLayout.
    /// See descriptor_encoder.zig's header; frozen by docs/abi.md.
    fn appendBglEntry(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, bgle: NodeIndex) Error!void {
        const binding: u32 = (try self.optU32(r, bgle, "binding")) orelse 0;
        var visibility: u8 = 0;
        if (r.vectorNodes(bgle, "visibility")) |elems| {
            for (elems) |e| visibility |= values.mapVisibility(r.elemSymbol(e) orelse "");
        }
        try json.appendSlice(self.gpa, "{\"binding\":");
        try appendInt(self.gpa, json, binding);
        try json.appendSlice(self.gpa, ",\"visibility\":");
        try appendInt(self.gpa, json, visibility);
        if (r.child(bgle, "buffer")) |bb| {
            try json.appendSlice(self.gpa, ",\"buffer\":{\"type\":\"");
            try json.appendSlice(self.gpa, values.mapBufferBindingType(r.symbol(bb, "type") orelse "uniform"));
            try json.appendSlice(self.gpa, "\"}");
        } else if (r.child(bgle, "sampler")) |sb| {
            try json.appendSlice(self.gpa, ",\"sampler\":{\"type\":\"");
            try json.appendSlice(self.gpa, values.mapSamplerBindingType(r.symbol(sb, "type") orelse "filtering"));
            try json.appendSlice(self.gpa, "\"}");
        } else if (r.child(bgle, "texture")) |tb| {
            try json.appendSlice(self.gpa, ",\"texture\":{\"sampleType\":\"");
            try json.appendSlice(self.gpa, values.mapTextureSampleType(r.symbol(tb, "sample-type") orelse "float"));
            try json.appendSlice(self.gpa, "\",\"viewDimension\":\"");
            try json.appendSlice(self.gpa, values.viewDimensionString((try self.dimensionCode(r, tb, "view-dimension", values.viewDimensionCode)) orelse 1));
            try json.appendSlice(self.gpa, "\",\"multisampled\":");
            try json.appendSlice(self.gpa, if (r.boolean(tb, "multisampled") orelse false) "true" else "false");
            try json.append(self.gpa, '}');
        } else if (r.child(bgle, "storage-texture")) |st| {
            try json.appendSlice(self.gpa, ",\"storageTexture\":{\"access\":\"");
            try json.appendSlice(self.gpa, values.mapStorageTextureAccess(r.symbol(st, "access") orelse "write-only"));
            try json.appendSlice(self.gpa, "\",\"format\":\"");
            // texture-format symbols ARE the WebGPU spellings → verbatim (default rgba8unorm).
            try json.appendSlice(self.gpa, r.symbol(st, "format") orelse "rgba8unorm");
            try json.appendSlice(self.gpa, "\",\"viewDimension\":\"");
            try json.appendSlice(self.gpa, values.viewDimensionString((try self.dimensionCode(r, st, "view-dimension", values.viewDimensionCode)) orelse 1));
            try json.appendSlice(self.gpa, "\"}");
        } else {
            // The schema's `bgl-resource :min-children 1` rejected the
            // resource-less entry before this ran; this used to emit
            // `"buffer":{}` — a uniform binding the author never wrote.
            self.diagnose(.sjon, self.locate(r, bgle), "", "internal: (entry …) has no resource sub-form after validation", .{});
            return error.EmitError;
        }
        try json.append(self.gpa, '}');
    }

    /// One reflected binding an `:auto-uniforms` plan considers, before the
    /// slots are grouped: the exact from-whom-and-what a conflict refusal
    /// names. Built by `planAutoUniformGroup` and freed with it.
    const AutoUniformFact = struct {
        binding: u8,
        address_space: reflect.Binding.AddressSpace,
        layout: AutoUniformLayout,
        module: []const u8,
        pipeline: []const u8,
        binding_name: []const u8,
        /// "texture"/"sampler" when this is a source-level handle fact, empty
        /// when reflection supplied the kind. Only the refusal message reads it.
        handle_kind: []const u8 = "",
    };

    /// VGPU-08 Slice B — plan every source `(bind-group … :auto-uniforms true)`
    /// and emit the ordinary buffers its slots need.
    ///
    /// Runs immediately after the buffer phase (see `run`): every authored
    /// `(buffer …)` has an id, so a synthesized name can be checked for a
    /// collision, and the shader phase has already built every module's
    /// reflection. The buffers land here — after the authored ones, before
    /// the descriptors that bind them — which is exactly where the hand twin's
    /// buffer lands, so the two payloads can be byte-identical.
    ///
    /// The inferred-entry half is emitted at the group's own phase; this pass
    /// only proves the facts and names the buffers.
    ///
    /// ORDERING, corrected in fix round 1: this is NOT "plan everything before
    /// anything is synthesized". It emits one buffer per slot here; bind groups
    /// (and their scoped destination rows) emit later, and the 8-way join-cap
    /// refusal can only fire at `populateUniformTable`, when the candidate join
    /// sees the full destination set. A failed `compile` discards the builder,
    /// so no partial PNGB escapes — but the refusal is post-emission, and the
    /// claim that it preceded all synthesis is withdrawn.
    fn planAndEmitAutoUniforms(self: *Emitter) Error!void {
        std.debug.assert(self.auto_plans.order.items.len == 0); // pre: runs once
        var pipelines: std.StringHashMapUnmanaged(FormRef) = .empty;
        defer pipelines.deinit(self.gpa);
        var bgl_names: std.StringHashMapUnmanaged(void) = .empty;
        defer bgl_names.deinit(self.gpa);
        for (self.forms.items) |f| {
            const head = f.reader.head(f.idx);
            const name = f.reader.symbol(f.idx, "name") orelse continue;
            if (std.mem.eql(u8, head, "render-pipeline") or std.mem.eql(u8, head, "compute-pipeline")) {
                try pipelines.put(self.gpa, name, f);
            } else if (std.mem.eql(u8, head, "bind-group-layout")) {
                try bgl_names.put(self.gpa, name, {});
            }
        }

        for (self.forms.items) |f| {
            if (!std.mem.eql(u8, f.reader.head(f.idx), "bind-group")) continue;
            if (!(f.reader.boolean(f.idx, "auto-uniforms") orelse false)) continue;
            try self.planAutoUniformGroup(f, &pipelines, &bgl_names);
        }
    }

    /// Plan ONE auto-uniform bind group: resolve the pipelines it is inferred
    /// for, collect the reachable unclaimed reflected bindings, refuse every
    /// variant the narrow derivation does not hold, and emit one buffer per
    /// surviving slot.
    fn planAutoUniformGroup(
        self: *Emitter,
        f: FormRef,
        pipelines: *const std.StringHashMapUnmanaged(FormRef),
        bgl_names: *const std.StringHashMapUnmanaged(void),
    ) Error!void {
        const r = f.reader;
        const form = f.idx;
        const name = try self.requiredSymbol(r, form, "name");
        const group_index: u8 = @intCast((try self.optBounded(r, form, "group", .byte)) orelse 0);
        const loc: ?Diag.Located = if (self.validate_shaders) self.locate(r, form) else null;

        // Explicit entries claim their slots before inference sees them.
        var claimed: std.AutoHashMapUnmanaged(u8, void) = .empty;
        defer claimed.deinit(self.gpa);
        var has_entries = false;
        var eit = r.childrenWithHead(form, "entry");
        while (eit.next()) |e| {
            has_entries = true;
            try claimed.put(self.gpa, try self.groupEntryBinding(r, .{ .authored = e }), {});
        }

        // The pipelines this group is inferred for: the named :layout pipeline,
        // or (a layout-less group) every source pass/bundle that binds it —
        // the same binder relation `collectGroupBinders` records later.
        var pipeline_names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer pipeline_names.deinit(self.gpa);
        var seen_pipelines: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_pipelines.deinit(self.gpa);
        if (r.symbol(form, "layout")) |layout_name| {
            if (bgl_names.contains(layout_name)) {
                self.diagnoseCode("auto_uniforms_explicit_layout", .sjon, loc, "", "bind-group '{s}' sets :auto-uniforms but its :layout names an explicit (bind-group-layout …) — that layout IS the binding set, so there is no reflected reach to synthesize from; give the group the ordinary (entry …) forms", .{name});
                return error.ValidationError;
            }
            if (!pipelines.contains(layout_name)) return; // emitBindGroup reports the dangling :layout
            try self.appendAutoPipeline(&pipeline_names, &seen_pipelines, layout_name);
        } else {
            for (self.forms.items) |pf| {
                const phead = pf.reader.head(pf.idx);
                const binds_groups = std.mem.eql(u8, phead, "render-pass") or
                    std.mem.eql(u8, phead, "compute-pass") or
                    std.mem.eql(u8, phead, "render-bundle");
                if (!binds_groups) continue;
                const pname = pf.reader.symbol(pf.idx, "pipeline") orelse continue;
                if (!pipelines.contains(pname)) continue;
                const groups = pf.reader.vectorNodes(pf.idx, "bind-groups") orelse continue;
                var binds_this = false;
                for (groups) |g| {
                    const gname = pf.reader.elemSymbol(g) orelse continue;
                    if (std.mem.eql(u8, gname, name)) {
                        binds_this = true;
                        break;
                    }
                }
                if (binds_this) try self.appendAutoPipeline(&pipeline_names, &seen_pipelines, pname);
            }
        }

        // Every reachable, unclaimed reflected binding of those pipelines.
        var facts: std.ArrayListUnmanaged(AutoUniformFact) = .empty;
        defer facts.deinit(self.gpa);
        for (pipeline_names.items) |pname| {
            const pf = pipelines.get(pname) orelse continue;
            try self.gatherAutoUniformFacts(pf, pname, group_index, &claimed, &facts);
        }

        // Group the facts by wire binding. A second variant is where the
        // "one buffer from the slot identity" derivation stops being complete:
        // refuse rather than pick a size or an address space.
        const Contribution = struct { module: []const u8, pipeline: []const u8 };
        const Aggregate = struct {
            binding: u8,
            first: AutoUniformFact,
            contributions: std.ArrayListUnmanaged(Contribution) = .empty,
        };
        var aggregates: std.ArrayListUnmanaged(Aggregate) = .empty;
        defer {
            for (aggregates.items) |*a| a.contributions.deinit(self.gpa);
            aggregates.deinit(self.gpa);
        }
        var aggregate_index: std.AutoHashMapUnmanaged(u8, usize) = .empty;
        defer aggregate_index.deinit(self.gpa);
        for (facts.items) |fact| {
            if (aggregate_index.get(fact.binding)) |i| {
                const a = &aggregates.items[i];
                if (a.first.address_space != fact.address_space or
                    (fact.address_space == .uniform and autoLayoutsDiffer(a.first.layout, fact.layout)))
                {
                    var first_desc_buf: [160]u8 = undefined;
                    var fact_desc_buf: [160]u8 = undefined;
                    const first_desc = autoLayoutDesc(&first_desc_buf, a.first.layout);
                    const fact_desc = autoLayoutDesc(&fact_desc_buf, fact.layout);
                    self.diagnoseCode("auto_uniforms_layout_conflict", .sjon, loc, "", "bind-group '{s}': :auto-uniforms cannot infer one buffer for @group({d}) @binding({d}) — pipeline '{s}' (module '{s}', binding '{s}') has {s}, but pipeline '{s}' (module '{s}', binding '{s}') has {s}; incompatible variants of one slot are refused rather than picking one", .{
                        name,              group_index,    a.binding,
                        a.first.pipeline,  a.first.module, a.first.binding_name,
                        first_desc,        fact.pipeline,  fact.module,
                        fact.binding_name, fact_desc,
                    });
                    return error.ValidationError;
                }
                try a.contributions.append(self.gpa, .{ .module = fact.module, .pipeline = fact.pipeline });
            } else {
                try aggregate_index.put(self.gpa, fact.binding, aggregates.items.len);
                try aggregates.append(self.gpa, .{ .binding = fact.binding, .first = fact });
                try aggregates.items[aggregates.items.len - 1].contributions.append(self.gpa, .{ .module = fact.module, .pipeline = fact.pipeline });
            }
        }
        std.mem.sort(Aggregate, aggregates.items, {}, struct {
            fn lt(_: void, a: Aggregate, b: Aggregate) bool {
                return a.binding < b.binding;
            }
        }.lt);

        // The surviving slots: one per fixed-size uniform binding. Every other
        // outcome is a named refusal, because the form is all-or-nothing.
        var slots: std.ArrayListUnmanaged(AutoUniformSlot) = .empty;
        defer {
            for (slots.items) |slot| self.gpa.free(slot.buffer_name);
            slots.deinit(self.gpa);
        }
        for (aggregates.items) |*a| {
            const first = a.first;
            if (first.address_space != .uniform) {
                var what_buf: [64]u8 = undefined;
                const what = if (first.handle_kind.len > 0)
                    std.fmt.bufPrint(&what_buf, "{s} handle", .{first.handle_kind}) catch "handle"
                else
                    std.fmt.bufPrint(&what_buf, "var<{s}>", .{@tagName(first.address_space)}) catch "binding";
                self.diagnoseCode("auto_uniforms_unsupported_binding", .sjon, loc, "", "bind-group '{s}': :auto-uniforms synthesizes only fixed-size uniform buffers, but @group({d}) @binding({d}) in module '{s}' (pipeline '{s}', binding '{s}') is a {s} binding; give the slot an explicit (entry …) or drop :auto-uniforms", .{ name, group_index, a.binding, first.module, first.pipeline, first.binding_name, what });
                return error.ValidationError;
            }
            if (first.layout.size == 0) {
                self.diagnoseCode("auto_uniforms_unfixed_size", .sjon, loc, "", "bind-group '{s}': :auto-uniforms needs a fixed-size uniform, but @group({d}) @binding({d}) in module '{s}' (binding '{s}') reflects size 0 (a runtime-sized array); bind the slot explicitly", .{ name, group_index, a.binding, first.module, first.binding_name });
                return error.ValidationError;
            }
            if (first.layout.size < 16) {
                self.diagnoseCode("auto_uniforms_too_small", .sjon, loc, "", "bind-group '{s}': :auto-uniforms cannot synthesize @group({d}) @binding({d}) in module '{s}' — the shader struct is {d} bytes, below WebGPU's 16-byte uniform floor; bind the slot explicitly", .{ name, group_index, a.binding, first.module, first.layout.size });
                return error.ValidationError;
            }
            if (first.layout.size > MAX_AUTO_UNIFORM_BYTES) {
                self.diagnoseCode("auto_uniforms_too_large", .sjon, loc, "", "bind-group '{s}': :auto-uniforms cannot synthesize @group({d}) @binding({d}) in module '{s}' — the shader struct is {d} bytes, past the {d}-byte uniform table bound; bind the slot explicitly", .{ name, group_index, a.binding, first.module, first.layout.size, MAX_AUTO_UNIFORM_BYTES });
                return error.ValidationError;
            }

            var name_buf: [48]u8 = undefined;
            const spelling = std.fmt.bufPrint(&name_buf, "auto_uniforms__g{d}_b{d}", .{ group_index, a.binding }) catch unreachable;
            if (self.auto_plans.buffer_layouts.get(spelling)) |planned_layout| {
                if (autoLayoutsDiffer(planned_layout, first.layout)) {
                    var planned_desc_buf: [160]u8 = undefined;
                    var first_desc_buf: [160]u8 = undefined;
                    const planned_desc = autoLayoutDesc(&planned_desc_buf, planned_layout);
                    const first_desc = autoLayoutDesc(&first_desc_buf, first.layout);
                    self.diagnoseCode("auto_uniforms_layout_conflict", .sjon, loc, "", "bind-group '{s}': :auto-uniforms derives buffer '{s}' for @group({d}) @binding({d}), but another auto-uniform group already derives it with {s}; this slot needs {s} — one deterministic name cannot carry two layouts", .{ name, spelling, group_index, a.binding, planned_desc, first_desc });
                    return error.ValidationError;
                }
            } else {
                if (self.sourceDeclaresName(spelling)) |decl_head| {
                    self.diagnoseCode("auto_uniforms_name_collision", .sjon, loc, "", "bind-group '{s}': :auto-uniforms would synthesize buffer '{s}', but the document already declares that name as a ({s} …) — any form kind shares one namespace, and the deterministic synthetic spelling is reserved for inference; rename the authored resource", .{ name, spelling, decl_head });
                    return error.ValidationError;
                }
                const owned = try self.gpa.dupe(u8, spelling);
                self.auto_plans.buffer_layouts.put(self.gpa, owned, first.layout) catch |err| {
                    self.gpa.free(owned);
                    return err;
                };
                self.emitSynthesizedUniformBuffer(r, form, owned, first.layout.size, loc) catch |err| {
                    if (self.auto_plans.buffer_layouts.fetchRemove(spelling)) |removed| self.gpa.free(removed.key);
                    return err;
                };
            }
            const owned = try self.gpa.dupe(u8, spelling);
            slots.append(self.gpa, .{ .group = group_index, .binding = a.binding, .buffer_name = owned }) catch |err| {
                self.gpa.free(owned);
                return err;
            };
            for (a.contributions.items) |c| {
                try self.auto_plans.marks.append(self.gpa, .{
                    .module = c.module,
                    .group = group_index,
                    .binding = a.binding,
                    .buffer_name = owned,
                    .loc = loc,
                });
            }
        }

        if (slots.items.len == 0 and !has_entries) {
            self.diagnoseCode("auto_uniforms_empty", .sjon, loc, "", "bind-group '{s}' sets :auto-uniforms but no reachable unclaimed fixed-size uniform binding needs a buffer — there is nothing to infer; drop the key or write the (entry …) forms", .{name});
            return error.ValidationError;
        }

        const owned_slots = try slots.toOwnedSlice(self.gpa);
        self.auto_plans.order.append(self.gpa, name) catch |err| {
            freeAutoUniformSlots(self.gpa, owned_slots);
            return err;
        };
        self.auto_plans.groups.put(self.gpa, name, .{ .group = group_index, .slots = owned_slots }) catch |err| {
            freeAutoUniformSlots(self.gpa, owned_slots);
            return err;
        };
    }

    fn appendAutoPipeline(
        self: *Emitter,
        names: *std.ArrayListUnmanaged([]const u8),
        seen: *std.StringHashMapUnmanaged(void),
        name: []const u8,
    ) Error!void {
        if (seen.contains(name)) return;
        try seen.put(self.gpa, name, {});
        try names.append(self.gpa, name);
    }

    /// Gather the facts `planAutoUniformGroup` aggregates: for each stage of
    /// `pipeline`, every reflected binding at `group_index` the stage's resolved
    /// entry reaches and no explicit entry claims.
    fn gatherAutoUniformFacts(
        self: *Emitter,
        f: FormRef,
        pipeline_name: []const u8,
        group_index: u8,
        claimed: *const std.AutoHashMapUnmanaged(u8, void),
        facts: *std.ArrayListUnmanaged(AutoUniformFact),
    ) Error!void {
        const r = f.reader;
        if (r.child(f.idx, "compute")) |stage| {
            try self.gatherAutoUniformStage(r, stage, .compute, pipeline_name, group_index, claimed, facts);
            return;
        }
        if (r.child(f.idx, "vertex")) |stage| {
            try self.gatherAutoUniformStage(r, stage, .vertex, pipeline_name, group_index, claimed, facts);
        }
        if (r.child(f.idx, "fragment")) |stage| {
            try self.gatherAutoUniformStage(r, stage, .fragment, pipeline_name, group_index, claimed, facts);
        }
    }

    fn gatherAutoUniformStage(
        self: *Emitter,
        r: *const Reader,
        stage: NodeIndex,
        stage_kind: reflect.EntryPoint.Stage,
        pipeline_name: []const u8,
        group_index: u8,
        claimed: *const std.AutoHashMapUnmanaged(u8, void),
        facts: *std.ArrayListUnmanaged(AutoUniformFact),
    ) Error!void {
        const module = try self.requiredSymbol(r, stage, "module");
        const entry = try self.resolveStageEntry(r, stage, stage_kind);
        const rd = self.reflectionOf(module) orelse {
            self.diagnoseCode("auto_uniforms_unreflected", .wgsl, null, module, "shader module '{s}' did not reflect, so :auto-uniforms cannot know the bindings pipeline '{s}' reaches; name explicit (entry …) forms or fix the module", .{ module, pipeline_name });
            return error.ValidationError;
        };
        for (rd.bindings) |binding| {
            if (binding.group != group_index) continue;
            if (binding.binding > std.math.maxInt(u8)) continue; // unbindable on the wire; the existing join skips it too
            const wire_binding: u8 = @intCast(binding.binding);
            if (claimed.contains(wire_binding)) continue;
            if (!autoStageReaches(rd, entry, binding.name)) continue;
            try facts.append(self.gpa, .{
                .binding = wire_binding,
                .address_space = binding.address_space,
                .layout = AutoUniformLayout.of(binding),
                .module = module,
                .pipeline = pipeline_name,
                .binding_name = binding.name,
                .handle_kind = if (binding.address_space == .handle) reflectedHandleKind(binding.resource) else "",
            });
        }

        // Reflection's `resources` list is documented as unreliable for
        // texture/sampler bindings used as sampling-builtin arguments. A handle
        // this pass reaches but reflection did not report must still refuse:
        // silently omitting it emits an incomplete bind group that cannot run.
        // The cross-check is the WGSL text's declaration + the entry's call
        // graph, not `entry.resources` again. See `auto_uniforms_source.zig`.
        const wgsl = self.moduleWgsl(module) orelse return;
        const handles = auto_uniforms_source.reachedHandlesAtGroup(self.gpa, wgsl, entry, group_index) catch return error.OutOfMemory;
        defer self.gpa.free(handles);
        for (handles) |handle| {
            if (claimed.contains(handle.binding)) continue;
            var already = false;
            for (facts.items) |fact| {
                if (fact.binding == handle.binding and
                    std.mem.eql(u8, fact.module, module) and
                    std.mem.eql(u8, fact.pipeline, pipeline_name))
                {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            try facts.append(self.gpa, .{
                .binding = handle.binding,
                .address_space = .handle,
                .layout = .{ .size = 0, .alignment = 0, .fields = &.{} },
                .module = module,
                .pipeline = pipeline_name,
                .binding_name = handle.name,
                .handle_kind = handle.kind,
            });
        }
    }

    /// The `:auto-uniforms` buffers are ordinary buffers, so emit them with the
    /// ordinary facts: one id under the deterministic name, the reflected
    /// layout size, `[uniform copy-dst]` usage, and the base-id metadata the
    /// R1 size/address-space joins read.
    fn emitSynthesizedUniformBuffer(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        size: u32,
        loc: ?Diag.Located,
    ) Error!void {
        std.debug.assert(name.len > 0);
        try self.checkIdsFit(r, form, .buffers, name, 1);
        const buffer_id = try self.tables.buffers.intern(self.gpa, name);
        const usage = values.BufferUsage.uniform_copy_dst;
        try self.binds.buffer_meta.put(self.gpa, buffer_id, .{ .size = size, .usage = usage, .loc = loc });
        self.builder.getEmitter().createBuffer(self.gpa, buffer_id, size, usage) catch return error.OutOfMemory;
    }

    /// The wire binding of one group entry, authored or inferred.
    fn groupEntryBinding(self: *Emitter, r: *const Reader, entry: GroupEntry) Error!u8 {
        return switch (entry) {
            .authored => |e| @intCast((try self.optBounded(r, e, "binding", .byte)) orelse 0),
            .auto => |a| a.binding,
        };
    }

    /// The buffer name one entry names, if any. An inferred entry always names
    /// its synthesized buffer; an authored entry may bind a sampler/texture.
    fn groupEntryBufferName(_: *Emitter, r: *const Reader, entry: GroupEntry) ?[]const u8 {
        return switch (entry) {
            .authored => |e| r.symbol(e, "buffer"),
            .auto => |a| a.buffer_name,
        };
    }

    /// The resource kind one entry declares (see `bindEntryKind`).
    fn groupEntryKind(_: *Emitter, r: *const Reader, entry: GroupEntry) ?BindKind {
        return switch (entry) {
            .authored => |e| bindEntryKind(r, e),
            .auto => .buffer,
        };
    }

    /// The user span a diagnostic squiggles, when there is one. An inferred
    /// entry has no authored (entry …) node; the group form's own span is the
    /// plan's `loc`, which the refusals that can name an entry already use.
    fn groupEntryLoc(self: *Emitter, r: *const Reader, entry: GroupEntry) ?Diag.Located {
        return switch (entry) {
            .authored => |e| self.locate(r, e),
            .auto => null,
        };
    }

    /// Append the plan's inferred entries to a group's entry list. The plan was
    /// built after the buffer phase; a lowered group cannot have one (its
    /// shaders do not reflect until `emitLowered`), and a source group with the
    /// key is always planned unless its `:layout` is unresolved — which the
    /// caller reports first. Both misses are named, never silently empty.
    fn appendAutoUniformEntries(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        entries: *std.ArrayList(GroupEntry),
    ) Error!void {
        if (r == @as(*const Reader, &self.low)) {
            self.diagnoseCode("auto_uniforms_lowered", .sjon, self.locate(r, form), "", "bind-group '{s}' sets :auto-uniforms inside a lowering hook's output — compile-time inference plans only the source document's groups (after the source buffer and shader phases); a hook must emit ordinary (buffer …) and (entry …) forms instead", .{name});
            return error.ValidationError;
        }
        const plan = self.auto_plans.find(name) orelse {
            self.diagnoseCode("auto_uniforms_unplanned", .sjon, self.locate(r, form), "", "bind-group '{s}' sets :auto-uniforms but no plan was built for it — the key is inferred after the source buffer and shader phases, so a group that reached emission without one cannot be derived", .{name});
            return error.ValidationError;
        };
        for (plan.slots) |slot| try entries.append(self.gpa, .{ .auto = slot });
    }

    fn emitBindGroup(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        // `:layout` names ONE thing (02 R5): the pipeline whose auto-layout this
        // group targets, or an explicit (bind-group-layout …). Which one it is,
        // the emitter's own tables answer — `bind-group-layout-spec` is a target
        // GROUP, so the three forms share one namespace and the name resolves to
        // exactly one declaration by construction. Order is therefore free; the
        // pipeline table is tried first only because most groups name one.
        //
        // A pipeline-arm group additionally scopes its bindings to that pipeline
        // (scope_pid) for the per-pipeline uniform-table join; a bgl-arm group
        // has no pipeline scope (null → global join).
        //
        // The two tables are numbered independently from 0, so the bgl branch
        // TAGS its id (opcodes.BIND_GROUP_LAYOUT_TAG) — this is the only place
        // that still knows which space the author named. Untagged, the two
        // collide and every consumer downstream has to guess (journal §339).
        //
        // No `:layout` at all is the third arm: the annotation with the pipeline
        // left open, which derives one instance per pipeline that binds it
        // (docs/plans/polymorphism/README.md §4.2).
        const layout_name = r.symbol(form, "layout") orelse return self.emitDerivedBindGroup(r, form, name);
        var scope_pid: ?u16 = null;
        const layout_id = if (self.tables.pipelines.get(layout_name)) |pid| blk: {
            std.debug.assert(!opcodes.layoutIdIsBindGroupLayout(pid)); // pipeline ids never carry the tag
            scope_pid = pid;
            break :blk pid;
        } else if (self.tables.bind_group_layouts.get(layout_name)) |bglid|
            opcodes.tagBindGroupLayoutId(bglid)
        else
            return self.unresolvedRef(r, form, "as its :layout the pipeline or bind-group-layout", layout_name);
        const group_index: u8 = @intCast((try self.optBounded(r, form, "group", .byte)) orelse 0);
        // `:group` selects `pipeline.getBindGroupLayout(N)`, so it says nothing
        // in the bgl arm — the explicit layout IS the layout. A warning, not a
        // reject: the value is still encoded, so nothing about the artifact
        // changes, and the author is told the key is inert rather than left to
        // infer a layout choice from an index that never chose one.
        if (scope_pid == null and r.authorNode(form, "group") != null and group_index != 0) {
            self.diagnoseWarn(.sjon, self.locate(r, r.authorNode(form, "group") orelse form), "", "bind-group '{s}' names an explicit (bind-group-layout …) as its :layout, so :group {d} selects nothing — an index picks a @group out of a PIPELINE's layout, and an explicit layout is already the one being bound", .{ name, group_index });
        }

        var entries: std.ArrayList(GroupEntry) = .empty;
        defer entries.deinit(self.gpa);
        var be_it = r.childrenWithHead(form, "entry");
        while (be_it.next()) |c| try entries.append(self.gpa, .{ .authored = c });
        // The inferred slots join the authored ones BEFORE pruning and
        // harvesting, so one entry list drives every downstream join.
        if (r.boolean(form, "auto-uniforms") orelse false) {
            try self.appendAutoUniformEntries(r, form, name, &entries);
        }

        // `:prune-unused` — CONTRIBUTING pitfall 37, retired for whoever opts
        // in. Drops the entries this pipeline's layout will not contain, BEFORE
        // `harvestBindMetadata` sees them: a pruned entry must not become a
        // scoped-binding row either, or the uniform-table join would describe a
        // resource that is not in the descriptor.
        if (r.boolean(form, "prune-unused") orelse false) {
            if (!try self.pruneUnusedEntries(r, form, name, scope_pid, &entries)) return;
        }

        // Harvest the (group, binding) → resource cross-validation side tables from
        // this group's entries — BEFORE emission, so populateUniformTable's R1/R4
        // joins (run at the end of run()) see them. Fires for source AND lowered
        // (`(pass …)`/`(init …)`) groups because it lives in this shared emit path.
        try self.harvestBindMetadata(r, entries.items, group_index, scope_pid);

        const reserved = try self.reservePool(r, form, .bind_groups, name);
        // §5 advisory state: which POOLED resources this group's entries bind,
        // joined at pass emission into pass_pool_refs. Here, once, so the
        // authored and derived paths cannot disagree.
        for (entries.items) |en| {
            if (en != .authored) continue;
            const an = en.authored;
            if (r.symbol(an, "buffer")) |bname| {
                if (self.tables.buffers.pool(bname) != null)
                    try self.group_pool_refs.append(self.gpa, .{ .owner = name, .res = bname });
            }
            if (r.symbol(an, "texture")) |tname| {
                if (self.tables.textures.pool(tname) != null)
                    try self.group_pool_refs.append(self.gpa, .{ .owner = name, .res = tname });
            }
        }
        try self.emitBindGroupInstances(r, form, name, entries.items, group_index, reserved.base, reserved.size, layout_id);
    }

    /// Emit `pool_size` `create_bind_group`s for one entry list against one
    /// layout: instance `i` resolves each entry's `:ping-pong` for pool slot `i`
    /// and the reused encoder produces the blob. Shared by the authored and the
    /// derived paths, so the two cannot encode a descriptor differently.
    fn emitBindGroupInstances(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, group_entries: []const GroupEntry, group_index: u8, base: u16, pool_size: u8, layout_id: u16) Error!void {
        std.debug.assert(pool_size > 0); // pre: a pool of nothing is not a resource
        std.debug.assert(@as(u32, base) + pool_size <= self.tables.bind_groups.next); // pre: ids reserved

        // The descriptor encodes its entry count in ONE byte, which
        // `encodeBindGroupDescriptor` states as an assert. That cap is the
        // DOCUMENT's to reach: the schema bounds `:binding` to 255, which
        // bounds the INDICES and not how many entries there are, so a group of
        // 256 walked into the assert and panicked (and in ReleaseFast
        // truncated the count byte instead). Refused here — the one path both
        // the authored and the derived group emit through — where the group
        // can still be named (pitfall 89, §437). Inferred entries count too:
        // the descriptor cannot see where a row came from.
        if (group_entries.len > 255) {
            self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}' has {d} entries, but the descriptor encodes its count in ONE byte — at most 255 fit", .{ name, group_entries.len });
            return error.ValidationError;
        }
        // The work description reads the entries HERE, after every prune and
        // every derived instance settled them: the form alone cannot say what
        // a pipeline reaches or what `:auto-uniforms` inferred.
        if (self.record_work) try self.noteGroupEntries(r, name, group_index, base, group_entries);
        for (0..pool_size) |i| {
            const pool_idx: u8 = @intCast(i);
            const group_id = base + @as(u16, pool_idx);

            var entries: std.ArrayList(DescriptorEncoder.BindGroupEntry) = .empty;
            defer entries.deinit(self.gpa);
            for (group_entries) |e| try entries.append(self.gpa, try self.bindGroupEntry(r, e, pool_idx));

            const blob = DescriptorEncoder.encodeBindGroupDescriptor(self.gpa, group_index, entries.items) catch return error.OutOfMemory;
            defer self.gpa.free(blob);
            const data_id = self.builder.addData(self.gpa, blob) catch return error.OutOfMemory;
            self.builder.getEmitter().createBindGroup(self.gpa, group_id, layout_id, data_id.toInt()) catch return error.OutOfMemory;
        }
    }

    /// A `(bind-group …)` with no `:layout`: one wire instance per pipeline that
    /// binds it, each pruned to what that pipeline's entry points reach.
    ///
    /// `(bind-group :layout <pipeline>)` is an effect annotation keyed by a
    /// pipeline, which is why N pipelines over one resource set cost N forms —
    /// `colorBG` and `groundColorBG` in webgpu_shadow_mapping_fragments were
    /// identical but for that key. `:prune-unused` already derives the ENTRIES
    /// from the pipeline; leaving `:layout` out derives the instances too, from
    /// the same reflection through the same join (`pipelineReachesSlot`), in
    /// the emitter where L1 lives. Nothing runs later than compile time, and
    /// the escape hatch is the key itself.
    ///
    /// Which pipelines bind the group comes from `group_binders`, read off the
    /// pass and bundle forms before this phase. Instances are numbered in form
    /// order then pipeline order (the walk over the id space IS the sort), so
    /// the create sequence depends on the document and not on the passes'
    /// order.
    fn emitDerivedBindGroup(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        std.debug.assert(r.symbol(form, "layout") == null); // pre: the layout-less arm
        std.debug.assert(name.len > 0);
        // Refused, not accepted as a no-op (the §409 class): a layout-less
        // group is pruned per pipeline by construction, so the key has nothing
        // to add, and a key that reads as applied and did nothing is the
        // failure it exists to prevent.
        if (r.authorNode(form, "prune-unused")) |pn| {
            self.diagnose(.sjon, self.locate(r, pn), "", "bind-group '{s}' sets :prune-unused but names no :layout — a group with no :layout is already pruned for each pipeline that binds it, so the key is redundant; drop it, or name a :layout", .{name});
            return error.ValidationError;
        }
        try self.tables.derived_names.put(self.gpa, name, {});
        const group_index: u8 = @intCast((try self.optBounded(r, form, "group", .byte)) orelse 0);
        // The pool count is the form's, validated once; ids are reserved per
        // instance, so `:pool N` is N ids for EACH pipeline.
        const pool_size = try self.poolSizeOf(r, form, name);

        var entries: std.ArrayList(GroupEntry) = .empty;
        defer entries.deinit(self.gpa);
        var be_it = r.childrenWithHead(form, "entry");
        while (be_it.next()) |c| try entries.append(self.gpa, .{ .authored = c });
        // Inferred slots join the authored ones before any instance prunes:
        // the plan is the union over every pipeline that binds the group, and
        // each instance keeps only the slots its own entry points reach.
        if (r.boolean(form, "auto-uniforms") orelse false) {
            try self.appendAutoUniformEntries(r, form, name, &entries);
        }
        // Per entry: did ANY binding pipeline reach it? An entry no pipeline
        // reaches is dropped from every instance without a word, which is a
        // typo's shape as much as a design's — the one advisory below.
        const reached = try self.gpa.alloc(bool, entries.items.len);
        defer self.gpa.free(reached);
        @memset(reached, false);

        var binders: u32 = 0;
        for (0..self.tables.pipelines.next) |pid_usize| {
            const pid: u16 = @intCast(pid_usize);
            if (!self.groupBoundBy(name, pid)) continue;
            binders += 1;
            try self.emitDerivedInstance(r, form, name, group_index, entries.items, reached, pool_size, pid);
        }
        if (!self.validate_shaders) return;
        if (binders == 0) {
            self.diagnoseWarn(.sjon, self.locate(r, form), "", "bind-group '{s}' names no :layout and no pass or bundle binds it, so there is no pipeline to derive it for — it emits nothing", .{name});
            return;
        }
        for (entries.items, reached) |e, hit| {
            if (hit) continue;
            // An inferred slot's absence from one pipeline's reach is the plan
            // working (the union is derived for ALL binders), not an author's
            // typo — the advisory is only for authored entries.
            if (e != .authored) continue;
            const b = try self.groupEntryBinding(r, e);
            self.diagnoseWarn(.sjon, self.locate(r, e.authored), "", "bind-group '{s}': the entry at @group({d}) @binding({d}) is reached by no entry point of any pipeline that binds the group, so every derived instance drops it", .{ name, group_index, b });
        }
    }

    /// One instance of a layout-less group for `pid`: prune to what the
    /// pipeline reaches, then reserve ids and emit exactly what the authored
    /// path emits for `:layout <pid>` over the kept entries.
    fn emitDerivedInstance(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        group_index: u8,
        entries: []const GroupEntry,
        reached: []bool,
        pool_size: u8,
        pid: u16,
    ) Error!void {
        std.debug.assert(pid < self.tables.pipelines.next);
        std.debug.assert(entries.len == reached.len);
        const pname = self.tables.pipelines.nameOf(pid) orelse "?";
        // An explicit (pipeline-layout …) IS the layout: there is no reachable
        // set to derive from, and pruning against reflection would drop entries
        // its bind-group-layouts still demand. Refused, as `:prune-unused` is
        // on the bgl arm; the escape hatch is `:layout <bind-group-layout>`.
        if (self.binds.explicit_layout_pipelines.contains(pid)) {
            self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}' names no :layout, but pipeline '{s}' binds it through an explicit (pipeline-layout …) — there is no auto-derived layout to derive an instance from; name the (bind-group-layout …) as this group's :layout instead", .{ name, pname });
            return error.ValidationError;
        }
        var kept: std.ArrayList(GroupEntry) = .empty;
        defer kept.deinit(self.gpa);
        for (entries, reached) |e, *hit| {
            const b = try self.groupEntryBinding(r, e);
            if (!self.pipelineReachesSlot(pid, group_index, b)) continue;
            hit.* = true;
            try kept.append(self.gpa, e);
        }
        if (kept.items.len == 0) {
            // 04's third question, pinned here. A pipeline's default layout has an
            // entry per group index up to the highest one its entry points reach.
            // ABOVE that, `getBindGroupLayout(N)` is itself the error, so the
            // instance is omitted: no wire group, and the pass sets nothing at
            // the slot. AT or BELOW it, WebGPU requires an empty group to be set,
            // which this emitter does not build (a zero-entry group aborts —
            // probed, §392), so it is refused the way `:prune-unused` refuses it.
            const top = self.highestGroupReached(pid);
            if (top == null or group_index > top.?) {
                try self.tables.derived_bind_groups.append(self.gpa, .{ .name = name, .pipeline = pid, .group = group_index, .base = 0, .size = pool_size, .omitted = true });
                return;
            }
            self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}' derives an empty instance for pipeline '{s}': no entry point of it reaches any entry at @group({d}), while the pipeline does reach @group({d}) — WebGPU requires an empty group to be set at the lower index and this emitter does not build one; renumber that pipeline's bindings so it reaches every group index up to its highest", .{ name, pname, group_index, top.? });
            return error.ValidationError;
        }
        // BEFORE reservation and emission, as the authored path does: the
        // uniform-table joins must see the PRUNED rows, scoped to this pipeline.
        try self.harvestBindMetadata(r, kept.items, group_index, pid);
        try self.checkIdsFit(r, form, .bind_groups, name, pool_size);
        const base = self.tables.bind_groups.reserveAnonymous(pool_size) catch return error.EmitError;
        try self.emitBindGroupInstances(r, form, name, kept.items, group_index, base, pool_size, pid);
        try self.tables.derived_bind_groups.append(self.gpa, .{ .name = name, .pipeline = pid, .group = group_index, .base = base, .size = pool_size, .omitted = false });
    }

    /// Which pipelines bind each `(bind-group …)`, read off the source pass and
    /// bundle forms BEFORE the bind-group phase. Resolved through
    /// `tables.pipelines`, so it runs after both pipeline phases; a form whose
    /// `:pipeline` does not resolve records nothing and is refused by its own
    /// phase later. The lowered tree is not walked: every group a hook binds
    /// carries a `:layout`.
    fn collectGroupBinders(self: *Emitter) Error!void {
        std.debug.assert(self.binds.group_binders.items.len == 0); // pre: runs once
        std.debug.assert(self.tables.bind_groups.next == 0); // pre: before the phase that reads it
        for (self.forms.items) |ref| {
            const r = ref.reader;
            const head = r.head(ref.idx);
            const binds_groups = std.mem.eql(u8, head, "render-pass") or std.mem.eql(u8, head, "compute-pass") or std.mem.eql(u8, head, "render-bundle");
            if (!binds_groups) continue;
            const pname = r.symbol(ref.idx, "pipeline") orelse continue;
            const pid = self.tables.pipelines.get(pname) orelse continue;
            const names = r.vectorNodes(ref.idx, "bind-groups") orelse continue;
            for (names) |n| {
                const gname = r.elemSymbol(n) orelse continue;
                try self.recordGroupBinder(gname, pid);
            }
        }
    }

    /// Append one (group → pipeline) row, skipping an exact duplicate (two
    /// passes over one pipeline binding one group is the common case). Bounded
    /// linear scan — a document binds a handful of groups.
    fn recordGroupBinder(self: *Emitter, group: []const u8, pid: u16) Error!void {
        std.debug.assert(group.len > 0);
        std.debug.assert(pid < self.tables.pipelines.next);
        if (self.groupBoundBy(group, pid)) return;
        try self.binds.group_binders.append(self.gpa, .{ .group = group, .pipeline = pid });
    }

    /// Does some source pass or bundle bind `group` under `pid`?
    fn groupBoundBy(self: *const Emitter, group: []const u8, pid: u16) bool {
        std.debug.assert(group.len > 0);
        for (self.binds.group_binders.items) |gb| {
            if (gb.pipeline == pid and std.mem.eql(u8, gb.group, group)) return true;
        }
        return false;
    }

    /// Note that `pid` has an explicit `(pipeline-layout …)`, so a layout-less
    /// group cannot derive against it. Both pipeline kinds record through this
    /// one reader, so they cannot disagree about what `auto` means.
    fn recordLayoutMode(self: *Emitter, r: *const Reader, form: NodeIndex, pid: u16) Error!void {
        std.debug.assert(pid < self.tables.pipelines.next);
        if (pipelineLayoutName(r, form) == null) return;
        try self.binds.explicit_layout_pipelines.put(self.gpa, pid, {});
    }

    /// The highest group index any entry point of `pid` reaches, or null when
    /// it reaches no binding at all. A module with no reflection answers the
    /// wire's top group (3) — the conservative direction for the one caller,
    /// which omits an instance only when its group index sits ABOVE this.
    fn highestGroupReached(self: *const Emitter, pid: u16) ?u8 {
        std.debug.assert(pid < self.tables.pipelines.next);
        var top: ?u8 = null;
        for (self.binds.module_pipelines.items) |mp| {
            if (mp.pipeline != pid) continue;
            const rd = self.reflectionOf(mp.module) orelse return 3;
            for (rd.bindings) |b| {
                if (b.group > 3) continue; // past the wire's group cap, never bindable
                if (!self.pipelineReachesBinding(pid, mp.module, b.name)) continue;
                const g: u8 = @intCast(b.group);
                if (top == null or g > top.?) top = g;
            }
        }
        return top;
    }

    /// Record the (group, binding) → BASE resource id side tables `emitBindGroup`
    /// needs for the end-of-run cross-validation joins (never emission): the
    /// SJON-declared resource kind (R1 ⑤), the texture/sampler ids (R4), and the
    /// base buffer id (R1 ①/②/③ — pre-ping-pong, the reflection anchor). Every
    /// slot reused across pipelines with a DIFFERENT kind/id marks its
    /// ambiguity set so the corresponding check skips the non-authoritative join.
    fn harvestBindMetadata(self: *Emitter, r: *const Reader, group_entries: []const GroupEntry, group_index: u8, scope_pid: ?u16) Error!void {
        for (group_entries) |e| {
            const eb = try self.groupEntryBinding(r, e);
            const bk = UniformBindingKey{ .group = group_index, .binding = eb };
            // Record the SJON-declared resource kind at this slot for the R1 bind
            // resource-kind check — EVERY entry (texture/sampler too), not just
            // buffers. Reuse of the slot with a DIFFERENT kind across pipelines
            // makes the global join ambiguous → the check skips it (same
            // non-authoritative-join caveat as the buffer-id ambiguity below).
            if (self.groupEntryKind(r, e)) |kind| {
                if (self.binds.bind_kinds.get(bk)) |prev| {
                    if (prev != kind) try self.binds.bind_kind_ambiguous.put(self.gpa, bk, {});
                }
                try self.binds.bind_kinds.put(self.gpa, bk, kind);
                // Record the (entry …) entry's user-source location for the bind-kind
                // check's squiggle (R2b; validate_shaders only — a lowered/`(pass …)` entry
                // has no user span, so `locate` returns null and it's simply skipped).
                if (self.validate_shaders) {
                    if (self.groupEntryLoc(r, e)) |loc| try self.binds.bind_kind_locs.put(self.gpa, bk, loc);
                }
            }
            // R4: record the texture/sampler id bound at this slot for the sample-
            // class / comparison checks (mirrors the uniform_bindings buffer join, but
            // for handle bindings). Textures/samplers are emitted before bind-groups
            // (the phase order), so the id lookups resolve. Slot reuse with a DIFFERENT
            // id across pipelines makes the global handle join non-authoritative → mark
            // ambiguous so the R4 checks skip it (the buffer-id ambiguity, for handles).
            if (e == .authored) {
                const an = e.authored;
                if (r.symbol(an, "texture")) |tname| {
                    if (self.tables.textures.get(tname)) |tid| {
                        if (self.binds.bind_texture_ids.get(bk)) |prev| {
                            if (prev != tid) try self.binds.bind_handle_ambiguous.put(self.gpa, bk, {});
                        }
                        try self.binds.bind_texture_ids.put(self.gpa, bk, tid);
                    }
                } else if (r.symbol(an, "sampler")) |sname| {
                    if (self.tables.samplers.get(sname)) |sid| {
                        if (self.binds.bind_sampler_ids.get(bk)) |prev| {
                            if (prev != sid) try self.binds.bind_handle_ambiguous.put(self.gpa, bk, {});
                        }
                        try self.binds.bind_sampler_ids.put(self.gpa, bk, sid);
                    }
                }
            }
            // The scoped side of the two joins above. Recorded for a
            // PIPELINE-arm group only: an explicit-bgl group has no pipeline
            // scope and stays on the document-wide fallback, exactly as the
            // buffer join does.
            if (scope_pid) |pid| {
                const texture_name = if (e == .authored) r.symbol(e.authored, "texture") else null;
                const sampler_name = if (e == .authored) r.symbol(e.authored, "sampler") else null;
                try self.binds.scoped_handles.append(self.gpa, .{
                    .pipeline = pid,
                    .group = group_index,
                    .binding = eb,
                    .kind = self.groupEntryKind(r, e),
                    .texture = if (texture_name) |t| self.tables.textures.get(t) else null,
                    .sampler = if (sampler_name) |sm| self.tables.samplers.get(sm) else null,
                    .loc = if (self.validate_shaders) self.groupEntryLoc(r, e) else null,
                });
            }

            const bname = self.groupEntryBufferName(r, e) orelse continue;
            const base_id = self.tables.buffers.get(bname) orelse continue;
            // The entry's buffer slice (`:offset`/`:size`). The same values go
            // to the wire in `bindGroupEntry`; here they make the identity
            // row's offset PHYSICAL, so a resolver cannot write into the wrong
            // slice of a buffer bound more than once. 0/0 = whole buffer. An
            // inferred entry always binds the whole synthesized buffer.
            const slice_offset = if (e == .authored) (try self.optU32(r, e.authored, "offset")) orelse 0 else 0;
            const slice_size = if (e == .authored) (try self.optU32(r, e.authored, "size")) orelse 0 else 0;
            // Slot reuse across pipelines (a different buffer already recorded at
            // this (group, binding)) makes the global join ambiguous → the R1
            // buffer-specific checks skip it (see populateUniformTable).
            if (self.binds.uniform_bindings.get(bk)) |prev| {
                if (prev.buffer != base_id) try self.binds.uniform_binding_ambiguous.put(self.gpa, bk, {});
            }
            try self.binds.uniform_bindings.put(self.gpa, bk, .{
                .buffer = base_id,
                .slice_offset = slice_offset,
                .slice_size = slice_size,
            });
            // The scoped join side: a pipeline-layout group pins this slot's
            // buffer TO THAT PIPELINE (a group whose :layout is an explicit bgl records no row
            // and stays on the global-fallback join above).
            if (scope_pid) |pid| try self.recordScopedBinding(pid, bk, base_id, slice_offset, slice_size);
        }
    }

    /// Append one (pipeline, group, binding) → buffer row, skipping an exact
    /// duplicate (two groups may legitimately re-declare the same bind).
    /// Bounded linear scan — documents hold a handful of bind entries. The
    /// slice is part of the identity: the same buffer bound at two slices is
    /// two rows, not one.
    fn recordScopedBinding(self: *Emitter, pid: u16, bk: UniformBindingKey, buffer: u16, slice_offset: u32, slice_size: u32) Error!void {
        std.debug.assert(pid < self.tables.pipelines.next);
        std.debug.assert(buffer < self.tables.buffers.next); // a BASE id from tables.buffers
        for (self.binds.scoped_bindings.items) |sb| {
            if (sb.pipeline == pid and sb.group == bk.group and sb.binding == bk.binding and
                sb.buffer == buffer and sb.slice_offset == slice_offset and sb.slice_size == slice_size) return;
        }
        try self.binds.scoped_bindings.append(self.gpa, .{
            .pipeline = pid,
            .group = bk.group,
            .binding = bk.binding,
            .buffer = buffer,
            .slice_offset = slice_offset,
            .slice_size = slice_size,
        });
    }

    /// Resolve one group entry to a wire BindGroupEntry. An inferred slot is
    /// the whole synthesized buffer at its deterministic binding (no slice, no
    /// pool); an authored node goes through the ordinary resolver below.
    fn bindGroupEntry(self: *Emitter, r: *const Reader, entry: GroupEntry, pool_idx: u8) Error!DescriptorEncoder.BindGroupEntry {
        return switch (entry) {
            .auto => |a| blk: {
                const resource_id = self.tables.buffers.get(a.buffer_name) orelse {
                    self.diagnoseCode("auto_uniforms_unplanned", .sjon, null, "", "internal: inferred buffer '{s}' for @group({d}) @binding({d}) was never emitted — the :auto-uniforms plan and the bind-group phase disagree", .{ a.buffer_name, a.group, a.binding });
                    return error.ValidationError;
                };
                break :blk .{ .binding = a.binding, .resource_type = .buffer, .resource_id = resource_id, .offset = 0, .size = 0 };
            },
            .authored => |node| try self.bindGroupEntryAuthored(r, node, pool_idx),
        };
    }

    /// Resolve one `(entry …)` entry to a BindGroupEntry, picking the present resource
    /// (buffer / sampler / texture) and applying the ping-pong offset for buffers.
    fn bindGroupEntryAuthored(self: *Emitter, r: *const Reader, entry: NodeIndex, pool_idx: u8) Error!DescriptorEncoder.BindGroupEntry {
        const binding: u8 = @intCast((try self.optBounded(r, entry, "binding", .byte)) orelse 0);
        // GPUBufferBinding.offset/size describe a buffer slice — reject them on
        // a sampler/texture entry rather than silently dropping them. Since
        // SJON 1.3 the schema says the same (`:offset`/`:size` carry
        // `:requires [buffer]` → `dependent_key_missing`), so this arm is an
        // internal guard for a validated document.
        if (r.symbol(entry, "buffer") == null and
            (r.authorNode(entry, "offset") != null or r.authorNode(entry, "size") != null))
        {
            self.diagnose(.sjon, self.locate(r, entry), "", "(entry …) :offset/:size are a buffer slice (GPUBufferBinding) and require :buffer", .{});
            return error.ValidationError;
        }
        if (r.symbol(entry, "buffer")) |bname| {
            const buf_base = self.tables.buffers.get(bname) orelse return self.unresolvedRef(r, entry, "buffer", bname);
            var resource_id = buf_base;
            if (try self.optU32(r, entry, "ping-pong")) |pp| {
                if (self.tables.buffers.pool(bname)) |bp| {
                    resource_id = poolResolve(bp.base, pp, pool_idx, bp.size);
                }
            }
            // GPUBufferBinding.offset/size — a buffer slice; 0/0 = whole buffer
            // (the wire's historical encoding, so unauthored entries stay
            // byte-identical).
            const offset = (try self.optU32(r, entry, "offset")) orelse 0;
            const size = (try self.optU32(r, entry, "size")) orelse 0;
            try self.checkBufferSlice(r, entry, bname, buf_base, offset, size);
            return .{ .binding = binding, .resource_type = .buffer, .resource_id = resource_id, .offset = offset, .size = size };
        }
        if (r.symbol(entry, "sampler")) |sname| {
            const sid = self.tables.samplers.get(sname) orelse return self.unresolvedRef(r, entry, "sampler", sname);
            return .{ .binding = binding, .resource_type = .sampler, .resource_id = sid };
        }
        if (r.symbol(entry, "texture")) |tname| {
            const tex_base = self.tables.textures.get(tname) orelse return self.unresolvedRef(r, entry, "texture", tname);
            var resource_id = tex_base;
            // Texture ping-pong: feedback reads the previous frame's output, a
            // pooled cross-pass dependency reads the partner this frame wrote.
            // Same `base + (pp + pool_idx) % size` rule as the buffer path.
            if (try self.optU32(r, entry, "ping-pong")) |pp| {
                if (self.tables.textures.pool(tname)) |tp| {
                    resource_id = poolResolve(tp.base, pp, pool_idx, tp.size);
                }
            }
            return .{ .binding = binding, .resource_type = .texture_view, .resource_id = resource_id };
        }
        if (r.symbol(entry, "texture-view")) |vname| {
            const vid = self.tables.texture_views.get(vname) orelse return self.unresolvedRef(r, entry, "texture-view", vname);
            return .{ .binding = binding, .resource_type = .explicit_texture_view, .resource_id = vid };
        }
        unreachable; // schema (exclusive-group … exactly-one) on be: one resource present
    }

    /// Author-time bounds for a `(entry …)` buffer slice. The declared buffer
    /// size is known at compile time (`buffer_meta`, recorded at the base id),
    /// so a slice past the end gets a located diagnostic here instead of a
    /// runtime GPUBufferBinding validation error (clean in the browser, but
    /// anonymous — and the compiler can name the form). Pool instances share
    /// the base's size, so the base-id join covers ping-pong entries too.
    fn checkBufferSlice(self: *Emitter, r: *const Reader, entry: NodeIndex, bname: []const u8, buf_base: u16, offset: u32, size: u32) Error!void {
        std.debug.assert(bname.len > 0); // pre: resolved cross-ref
        if (offset == 0 and size == 0) return; // whole buffer — the wire default
        std.debug.assert(offset != 0 or size != 0); // post the default early-out
        const meta = self.binds.buffer_meta.get(buf_base) orelse return;
        if (size == 0) {
            // Rest-of-buffer slice: empty when the offset is at or past the end.
            if (offset >= meta.size) {
                self.diagnose(.sjon, self.locate(r, entry), "", "(entry …) :offset {d} is at or past the end of buffer '{s}' ({d} bytes) — the rest-of-buffer slice is empty", .{ offset, bname, meta.size });
                return error.ValidationError;
            }
        } else if (@as(u64, offset) + size > meta.size) {
            self.diagnose(.sjon, self.locate(r, entry), "", "(entry …) :offset/:size slice ends at byte {d}, past the end of buffer '{s}' ({d} bytes)", .{ @as(u64, offset) + size, bname, meta.size });
            return error.ValidationError;
        }
    }

    /// Populate the PNGB uniform table from WGSL reflection so the runtime can
    /// `setUniform(name, value)` by field name (and `--types` can emit a real
    /// interface). For each stashed shader module: reflect its WGSL, and for every
    /// uniform/storage binding, join it to the buffer recorded for its
    /// `(group, binding)` in `emitBindGroup`. Fields are flattened (nested structs →
    /// dot-notation paths), sorted by name for stable slot indices, interned, and
    /// handed to the unchanged `builder.addUniformBinding`.
    ///
    /// Runs UNCONDITIONALLY (not gated on `validate_shaders`): the golden/parity
    /// harnesses leave validation off, yet the table must populate there too. Costs
    /// at most one extra reflect per shader module.
    /// Complexity: O(shaders × bindings × fields × log fields).
    fn populateUniformTable(self: *Emitter) Error!void {
        // Dedup by RESOLVED BUFFER + flattened shape: several modules binding
        // the same buffer with the same struct emit ONE record, while one slot
        // reused for DIFFERENT buffers across pipelines emits one record PER
        // buffer. (Previously keyed by (group, binding) — the first module
        // claimed the slot and every later module's binding there was silently
        // dropped, but under :layout auto a slot is per-pipeline, not
        // doc-global; §256.)
        var emitted: std.AutoHashMapUnmanaged(u16, EmittedShape) = .empty;
        defer emitted.deinit(self.gpa);

        // VGPU-05 Task 1: the identity table's rows are accumulated here, in
        // the same walk, and classified once every binding has been joined
        // (`finish`). Gpa-backed arena; `deinit` is a no-op after a successful
        // finish, which is how the `defer` covers the failure path too.
        var id_builder = identity.Builder.init(self.gpa);
        defer id_builder.deinit();
        for (self.controls.items) |c| try id_builder.addControl(c.name);
        self.layout_builder.reset();

        // Walk modules in EMIT order (shader_order), not shader_analysis's hash
        // order — table order and buffer attribution are deterministic.
        std.debug.assert(self.tables.shader_order.items.len >= self.tables.shader_analysis.map.count());
        for (self.tables.shader_order.items) |ref| {
            // The reflection built at emit time, not a fresh one. A null here is
            // a reflect-infra failure already warned at `analyzeModule`: the
            // module contributes NOTHING to the uniform table, so setUniform
            // cannot target its fields and `--types` omits them.
            const rd = self.reflectionOf(ref.name) orelse continue;

            for (rd.bindings) |binding| try self.joinBinding(&emitted, &id_builder, &self.layout_builder, ref, rd, binding);
        }

        self.identity_table.deinit();
        self.identity_table = try id_builder.finish();
        self.builder.setLayoutBindings(self.layout_builder.bindingsSlice());
    }

    /// VGPU-05 Task 2b: mirror the finished compile-time table into the wire
    /// rows the uniform section's tail carries. Runs AFTER every legacy name
    /// block, so a missing identity name is APPENDED to the main string table
    /// and no existing string id — hence no legacy record — renumbers. A name
    /// that cannot be emitted fails the compile with a located diagnostic: a
    /// new payload without the identity metadata would silently re-enable
    /// last-parsed-wins bare routing, which is the one thing the block exists
    /// to prevent.
    fn populateIdentityRows(self: *Emitter) Error!void {
        self.builder.clearIdentityRows();
        for (self.identity_table.rows) |row| {
            const buffer_id = try self.internIdentityName(row, row.buffer_name, "buffer");
            const module_id = try self.internIdentityName(row, row.module, "module");
            const variable_id = try self.internIdentityName(row, row.binding_variable, "binding variable");
            const path_id = try self.internIdentityName(row, row.path, "path");
            self.builder.addIdentityRow(self.gpa, .{
                .buffer_id = row.buffer_id,
                .buffer_name_id = buffer_id,
                .module_id = module_id,
                .binding_variable_id = variable_id,
                .path_id = path_id,
                .group = row.group,
                .binding = row.binding,
                .pool = switch (row.pool) {
                    .none => .none,
                    .pooled => |n| .{ .pooled = n },
                },
                .offset = row.offset,
                .size = row.size,
                .slice_offset = row.slice_offset,
                .slice_size = row.slice_size,
                .layout_signature = row.layout_signature,
                .uniform_type = row.uniform_type,
                .elem_count = row.elem_count,
                .lowerer = @fromBackingInt(@intCast(@backingInt(row.lowerer))),
            }) catch return error.OutOfMemory;
        }
    }

    /// Resolve one identity name through the main string table, interning it
    /// only when absent. The diagnostic names the row's qualified spelling so
    /// the author can see which field could not be described.
    fn internIdentityName(self: *Emitter, row: identity.IdentityRow, name: []const u8, what: []const u8) Error!u16 {
        if (self.builder.strings.findId(name)) |id| return id.toInt();
        const id = self.builder.internString(self.gpa, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.diagnose(.sjon, null, "", "uniform identity row '{s}' cannot be written: its {s} name '{s}' does not fit the string table (64 KiB of names); refusing to emit a payload without the identity metadata", .{ row.qualified_name, what, name });
                return error.ValidationError;
            },
        };
        return id.toInt();
    }

    /// Join ONE reflected binding to the resources bound at its (group, binding):
    /// run the gated R1/R4 agreement checks, then emit its uniform-table records.
    ///
    /// Split out of `populateUniformTable` so that function is just the
    /// module→reflection loop. Every early `return` here is the per-binding
    /// `continue` it replaced — this runs once per binding and owns no state
    /// beyond the two caller-owned maps it threads through.
    fn joinBinding(
        self: *Emitter,
        emitted: *std.AutoHashMapUnmanaged(u16, EmittedShape),
        id_builder: *identity.Builder,
        layout_builder: *layout_wire.Builder,
        ref: ShaderRef,
        rd: *const reflect.ReflectionData,
        binding: reflect.Binding,
    ) Error!void {
        // Group sanity FIRST — applies to ALL bindings, incl. the handle
        // (texture/sampler) ones the bind-kind check must see. A valid-but-
        // unusual @group(N>3) must not trip addBinding's `group <= 3` assert
        // (WebGPU caps groups at 4 anyway) and keeps the u8 key valid.
        if (binding.group > 3) return;
        // @binding(N>255) is valid WGSL but past the wire's u8 — and
        // unbindable anyway (the schema caps `:binding` at 255). Skip
        // rather than @intCast-panic, but say so: this is a PNGine cap,
        // not a WebGPU one, and the R1 checks never see the slot.
        if (binding.binding > std.math.maxInt(u8)) {
            if (self.validate_shaders) {
                self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})): binding index is beyond PNGine's wire cap (255) — no (entry …) can bind it, and it is ignored", .{ binding.name, binding.group, binding.binding });
            }
            return;
        }
        const key = UniformBindingKey{ .group = @intCast(binding.group), .binding = @intCast(binding.binding) };

        // R1 ⑤ (bind resource-kind) + R4 (handle typed-descriptor) agreement
        // — both gated, and run BEFORE the buffer filter below so texture/
        // sampler slots are validated too (they'd otherwise be dropped).
        try self.checkHandleAgreement(ref.name, binding, key);

        // Only buffer-backed uniform/storage bindings carry a setUniform story.
        if (binding.address_space != .uniform and binding.address_space != .storage) return;

        // Per-pipeline join: which buffers is THIS module's slot bound
        // to, across the pipelines that instantiate it? No candidate →
        // the preserved R1 ② used-but-unbound check, else a benign skip.
        const cands = try self.candidateBuffersFor(ref.name, key);
        if (cands.len == 0) return try self.checkUnboundBinding(rd, ref, binding);
        // The layout block is per reflected BINDING (module + variable), not
        // per destination: one type tree serves every buffer/slice this slot
        // reaches. Built before the flattening early-outs so a runtime-sized
        // array (which has no host-writable leaf) still has a layout a host
        // can read.
        layout_builder.addBinding(rd, ref.name, binding) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        // Collision (a): ONE module's slot fanning out to ≥2 buffers
        // across its pipelines. Every record still emits (below) —
        // setUniform reaches each buffer via its own record — but the
        // fan-out is usually a copy-paste slot clash worth seeing. When the
        // cap bit, say THAT instead: the first warning would undercount the
        // destinations, and the dropped tail has no record at all. This one is
        // UNGATED like the other table-cap warnings (`warnUniformTableFull`):
        // it changes the PAYLOAD, not just a validation opinion.
        if (cands.truncated) {
            // An inferred slot is different from an authored one here: the
            // compiler is being asked to NAME one buffer for it, and the join
            // cannot even see every destination. Refuse with the slot, the
            // destinations and the cap — the one answer that is not a guess.
            if (self.auto_plans.markFor(ref.name, key.group, key.binding)) |mark| {
                var listed: std.ArrayList(u8) = .empty;
                defer listed.deinit(self.gpa);
                for (cands.items[0..cands.len], 0..) |cand, i| {
                    if (i > 0) listed.appendSlice(self.gpa, ", ") catch return error.OutOfMemory;
                    listed.appendSlice(self.gpa, self.bufferNameOf(cand.buffer)) catch return error.OutOfMemory;
                }
                self.diagnoseCode("auto_uniforms_join_cap", .wgsl, mark.loc, "", "@group({d}) @binding({d}) in module '{s}' resolves to {d} distinct destinations across the pipelines that instantiate it ({s}); :auto-uniforms would add buffer '{s}' as the next, but a slot past the compiler's {d}-way join cap cannot be inferred by name — name the destinations with explicit (entry …) entries instead", .{ key.group, key.binding, ref.name, cands.total, listed.items, mark.buffer_name, MAX_UNIFORM_CANDIDATES });
                return error.ValidationError;
            }
            self.diagnoseWarn(.wgsl, self.binds.bind_kind_locs.get(key), "", "binding '{s}' (@group({d}) @binding({d})) in module '{s}' is bound to more than {d} distinct destinations (a buffer plus its slice) across its pipelines — the uniform and identity tables list only the first {d}, so setUniform()/qualified names for the rest are absent", .{ binding.name, binding.group, binding.binding, ref.name, MAX_UNIFORM_CANDIDATES, MAX_UNIFORM_CANDIDATES });
        } else if (self.validate_shaders and cands.distinctBuffers() >= 2) {
            self.diagnoseWarn(.wgsl, self.binds.bind_kind_locs.get(key), "", "binding '{s}' (@group({d}) @binding({d})) in module '{s}' is bound to {d} different buffers across its pipelines", .{ binding.name, binding.group, binding.binding, ref.name, cands.distinctBuffers() });
        }

        // Flatten ONCE per module binding — the shape is buffer-independent.
        var flattened: std.ArrayList(FlattenedField) = .empty;
        defer uniforms.freeFlattenedFields(self.gpa, &flattened);
        if (!self.flattenBinding(rd, binding, &flattened)) return;

        try self.emitCandidates(emitted, id_builder, ref, binding, key, cands, flattened.items);
    }

    /// The §4.4 struct agreement, joined: the WGSL struct bound to a buffer
    /// `control-inputs` writes must be f32 members named after the controls,
    /// in order (the struct may stop early, never run past the declarations —
    /// an extra member reads bytes write_controls never writes and is hidden
    /// by the reflection skip). Gated on `validate_shaders` like the other
    /// WGSL joins — `--no-validate` skips THIS and still applies the
    /// reflection skip that calls it. The squiggle is the `(write-buffer …)`
    /// that paired the buffer with the controls; the message names the member
    /// the author wrote and the control it should name — or, for a member
    /// past the last control, how many controls there are (there is no
    /// control `i` to name).
    fn checkControlStruct(self: *Emitter, ref: ShaderRef, binding: reflect.Binding, buffer_id: u16, write: FormRef) Error!void {
        std.debug.assert(self.controls.items.len > 0); // pre: the write already refused an empty document
        var names: [opcodes.MAX_CONTROLS][]const u8 = undefined;
        const n = self.controls.items.len;
        for (self.controls.items, 0..) |c, i| names[i] = c.name;
        const fields = binding.layout.fields;
        if (type_agree.controlStructMismatch(fields, names[0..n])) |i| {
            const buf_name = self.bufferNameOf(buffer_id);
            const write_loc = self.locate(write.reader, write.idx);
            if (i < n) {
                self.diagnose(.wgsl, write_loc, ref.name, "the struct bound to control buffer '{s}' (@group({d}) @binding({d})) member {d} is `{s} {s}`, but control {d} is '{s}' — member i must be an f32 named after control i, and the struct may stop early", .{ buf_name, binding.group, binding.binding, i, fields[i].type, fields[i].name, i + 1, names[i] });
            } else {
                self.diagnose(.wgsl, write_loc, ref.name, "the struct bound to control buffer '{s}' (@group({d}) @binding({d})) member {d} is `{s} {s}`, but only {d} controls are declared — member i must be an f32 named after control i; the struct may stop early, never run past the declarations (an extra member reads bytes write_controls never writes)", .{ buf_name, binding.group, binding.binding, i, fields[i].type, fields[i].name, n });
            }
            return error.ValidationError;
        }
    }

    /// The §4.1 name rule the schema cannot see: a control name must differ
    /// from every REFLECTED uniform field name in the document, because the
    /// host addresses both by bare name (`setUniform(p, 'bloom', …)`) and one
    /// name must mean one thing. The control buffer's own members never reach
    /// the table (the skip above), so "reflected field" here means every OTHER
    /// buffer's fields — exactly the set the runtime would offer beside the
    /// controls.
    ///
    /// Runs after `populateUniformTable` and before the tail blocks are
    /// written, on the same seam as the other WGSL joins. UNCONDITIONAL: the
    /// reflection it reads is built on every path (a `--no-validate` compile
    /// still populates the table its runtime consumes), so the ambiguity is a
    /// fact about the payload, not a validation opinion.
    fn checkControlNameCollisions(self: *Emitter) Error!void {
        if (self.controls.items.len == 0) return;
        const ut = self.builder.getUniformTable();
        for (self.controls.items) |c| {
            for (ut.bindings.items) |b| {
                for (b.fields) |fld| {
                    const fname = self.builder.strings.get(StringId.fromInt(fld.name_string_id));
                    if (!std.mem.eql(u8, fname, c.name)) continue;
                    self.diagnose(.sjon, self.locate(c.ref.reader, c.ref.idx), "", "control name '{s}' is also a reflected uniform field (buffer '{s}') — the host addresses a control and a uniform by the same bare name, so one name must mean one thing; rename one of them", .{ c.name, self.bufferNameOf(b.buffer_id) });
                    return error.ValidationError;
                }
            }
        }
    }

    /// Emit one uniform-table record per candidate BUFFER (deduped by (buffer,
    /// shape hash)) and one identity row per candidate DESTINATION (buffer plus
    /// entry slice), reporting the gated collision (b): one buffer bound with
    /// DISAGREEING shapes by two modules (both records emit — consumers key by
    /// field name, but the disagreement usually means two structs drifted
    /// apart). Collision (c) — one leaf name living in two different buffers —
    /// is the identity table's Ambiguity now, not a warning.
    fn emitCandidates(
        self: *Emitter,
        emitted: *std.AutoHashMapUnmanaged(u16, EmittedShape),
        id_builder: *identity.Builder,
        ref: ShaderRef,
        binding: reflect.Binding,
        key: UniformBindingKey,
        cands: Candidates,
        flattened: []const FlattenedField,
    ) Error!void {
        std.debug.assert(cands.len > 0);
        std.debug.assert(flattened.len > 0);
        const shape_hash = uniforms.shapeHashOf(flattened);
        for (cands.items[0..cands.len]) |cand| {
            const buffer_id = cand.buffer;
            // Buffer-side R1 checks (③ address space, ① size) — a scoped
            // resolution is authoritative, so they run where the old global
            // join had to skip as ambiguous.
            try self.checkBufferBinding(binding, key, buffer_id, cands.scoped);
            // §4.4: a struct bound to a buffer `control-inputs` writes is the
            // controls' own. The members are NOT listed as plain uniforms —
            // unconditionally (with or without --no-validate), and BEFORE the
            // dedupe consult below, so no record and no emitted-shape entry is
            // created for this buffer. Under shader validation the struct is
            // also CHECKED, member by member, against the declarations.
            if (self.control_buffers.get(buffer_id)) |write| {
                if (self.validate_shaders) try self.checkControlStruct(ref, binding, buffer_id, write);
                continue;
            }
            // The WIRE uniform table keeps one record per (buffer, shape). The
            // identity table is per DESTINATION, so a second SLICE of a buffer
            // that was already recorded still gets its own row below — that is
            // what makes the slice offsets visible (and the `.sliced_binding`
            // conflict possible).
            var has_record = false;
            if (emitted.get(buffer_id)) |prev| {
                if (prev.shape_hash == shape_hash) {
                    has_record = true; // same buffer, same shape → one record
                } else if (self.validate_shaders) {
                    self.diagnoseWarn(.wgsl, null, ref.name, "buffer '{s}' is bound with different struct shapes by modules '{s}' and '{s}' (@group({d}) @binding({d})) — both field maps are listed", .{ self.bufferNameOf(buffer_id), prev.module, ref.name, binding.group, binding.binding });
                }
            }
            if (!has_record) {
                // Bound the binding count below addBinding's MAX_BINDINGS assert.
                if (self.builder.getUniformTable().bindings.items.len >= uniform_table.MAX_BINDINGS) return;
                if (try self.emitRecord(binding, buffer_id, flattened)) {
                    // `try`, not `catch {}`: this IS the dedup record. Dropping it on
                    // OOM does not lose a diagnostic, it silently changes the OUTPUT —
                    // the next module binding this same buffer with this same shape
                    // finds no `prev`, skips the `continue` above, and emits a second
                    // record for one buffer. Fail the compile instead.
                    try emitted.put(self.gpa, buffer_id, .{ .shape_hash = shape_hash, .module = ref.name });
                    has_record = true;
                }
            }
            if (!has_record) continue; // emitRecord refused (string table full)
            // VGPU-05 Task 1: mirror the destination into the identity table.
            // A pool is recorded as a FACT — that it is pooled and how
            // many members it has. Which member a write selects is the
            // call's argument (`poolIndex`), not the table's decision.
            const buffer_name = self.bufferNameOf(buffer_id);
            const pool: identity.PoolRef = if (self.tables.buffers.pool(buffer_name)) |p|
                .{ .pooled = p.size }
            else
                .none;
            for (flattened) |f| {
                // The row's offset is PHYSICAL: the entry's slice offset plus
                // the struct field's offset. A resolver writing there writes
                // the bytes the shader reads, not the buffer's start.
                const physical_offset = std.math.add(u32, cand.slice_offset, f.offset) catch {
                    self.diagnose(.sjon, null, "", "buffer '{s}' field '{s}' cannot be given a physical identity: the bind-group slice offset {d} plus the field offset {d} overflows a 32-bit byte range", .{ buffer_name, f.path, cand.slice_offset, f.offset });
                    return error.ValidationError;
                };
                id_builder.addRow(.{
                    .buffer_id = buffer_id,
                    .buffer_name = buffer_name,
                    .module = ref.name,
                    .binding_variable = binding.name,
                    .group = @intCast(binding.group),
                    .binding = @intCast(binding.binding),
                    .path = f.path,
                    .offset = physical_offset,
                    .size = f.size,
                    .slice_offset = cand.slice_offset,
                    .slice_size = cand.slice_size,
                    .layout_signature = identity.layoutSignature(shape_hash, @backingInt(f.uniform_type), f.elem_count),
                    .uniform_type = @backingInt(f.uniform_type),
                    .elem_count = f.elem_count,
                    .pool = pool,
                    .lowerer = ref.lowerer,
                }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        self.diagnose(.sjon, null, "", "buffer '{s}' field '{s}' cannot be given a qualified uniform identity ({s}) — a buffer name must not contain ':' (the separator) and a path must be dot-separated non-empty leaves", .{ buffer_name, f.path, @errorName(err) });
                        return error.ValidationError;
                    },
                };
            }
        }
    }

    /// Drop each `(entry …)` whose `(group, binding)` no entry point of the
    /// layout pipeline statically reaches.
    ///
    /// `:layout auto` builds a layout from exactly the bindings a pipeline's
    /// entry points reach. A bind group that also binds something unreached does
    /// not fail to compile and does not warn: it aborts at the first
    /// `set_bind_group` with "Number of bindings in bind group descriptor (2)
    /// does not match the number of bindings defined in the bind group layout
    /// (1)". This key is the compile-time answer, and it is what lets ONE
    /// bind-group description serve a material's depth and lit variants when
    /// only the lit one samples the albedo.
    ///
    /// Which bindings the pipeline reaches comes from the same join L1 gave
    /// `checkUnboundBinding` — the modules a pipeline instantiates, the entry
    /// points it names, and their reflected `resources`. The two are the same
    /// question asked from opposite ends, which is why they must agree: this
    /// prunes what that check no longer demands.
    ///
    /// Refuses rather than prunes on the bgl arm: an explicit
    /// `(bind-group-layout …)` IS the layout, so there is no reachable set to
    /// derive and silently keeping every entry would make the key read as
    /// "applied" when nothing happened.
    fn pruneUnusedEntries(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        scope_pid: ?u16,
        entries: *std.ArrayList(GroupEntry),
    ) Error!bool {
        const pid = scope_pid orelse {
            self.diagnose(.sjon, self.locate(r, r.authorNode(form, "prune-unused") orelse form), "", "bind-group '{s}' sets :prune-unused but its :layout names an explicit (bind-group-layout …) — there is no auto-derived layout to prune against, since that layout IS the one being bound", .{name});
            return error.ValidationError;
        };
        const group_index: u8 = @intCast((try self.optBounded(r, form, "group", .byte)) orelse 0);

        var kept: std.ArrayList(GroupEntry) = .empty;
        defer kept.deinit(self.gpa);
        var dropped: u32 = 0;
        for (entries.items) |e| {
            const b = try self.groupEntryBinding(r, e);
            if (self.pipelineReachesSlot(pid, group_index, b)) {
                kept.append(self.gpa, e) catch return error.OutOfMemory;
                continue;
            }
            dropped += 1;
            // An inferred slot the pipeline does not reach is the plan's union
            // doing its job; only an authored entry's typo is worth a warning.
            if (self.validate_shaders and e == .authored) {
                self.diagnoseWarn(.sjon, self.locate(r, e.authored), "", "bind-group '{s}': dropped the entry at @group({d}) @binding({d}) — no entry point of pipeline '{s}' reaches it, so its auto-derived layout has no slot for it (:prune-unused)", .{ name, group_index, b, self.tables.pipelines.nameOf(pid) orelse "?" });
            }
        }

        // Pruning to nothing is refused, not emitted. A pipeline's default
        // layout has an entry per group index up to the highest one any entry
        // point reaches, so a group that prunes empty is either below that (and
        // must still be SET, as a zero-entry group, which this emitter does not
        // build) or above it (and should be dropped from the pass's
        // `:bind-groups` list instead, which is the author's edit, not this
        // key's). Both are outside what pruning entries can express, and
        // emitting a zero-entry group aborts — probed, §392.
        if (kept.items.len == 0 and entries.items.len > 0) {
            // "Remove the group from the pass's :bind-groups" is an edit the
            // author can only make on a group they wrote. A hook-emitted one —
            // a `(draw-graph …)` stage's entry list, instantiated once per
            // geometry — is not theirs to remove, and a geometry whose variant
            // reaches none of the stage's entries is the design rather than a
            // mistake. Omit it instead, under the same condition the derived
            // path omits (§416): only ABOVE every group index the pipeline
            // reaches, where `getBindGroupLayout(N)` is itself the error. At or
            // below, WebGPU wants an empty group set and this emitter builds
            // none, so both origins are refused.
            const from_hook = self.has_low and r == @as(*const Reader, &self.low);
            const top = self.highestGroupReached(pid);
            if (from_hook and (top == null or group_index > top.?)) {
                try self.tables.omitted_groups.put(self.gpa, name, {});
                return false;
            }
            self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}': :prune-unused would drop every entry, because no entry point of pipeline '{s}' reaches any of them — remove the group from the pass's :bind-groups instead", .{ name, self.tables.pipelines.nameOf(pid) orelse "?" });
            return error.ValidationError;
        }
        if (dropped == 0) return true;

        entries.clearRetainingCapacity();
        entries.appendSlice(self.gpa, kept.items) catch return error.OutOfMemory;
        return true;
    }

    /// Does any entry point of `pid` reach `(group, binding)`?
    ///
    /// The slot-shaped half of `pipelineReachesBinding`: that one answers for a
    /// binding NAME in a known module, this one for a wire slot, by walking the
    /// modules the pipeline instantiates and matching their reflected bindings'
    /// declared group/binding. A module with no reflection answers true — the
    /// conservative direction, since pruning on a guess would abort.
    fn pipelineReachesSlot(self: *const Emitter, pid: u16, group: u8, binding: u8) bool {
        for (self.binds.module_pipelines.items) |mp| {
            if (mp.pipeline != pid) continue;
            const rd = self.reflectionOf(mp.module) orelse return true;
            for (rd.bindings) |b| {
                if (b.group != group or b.binding != binding) continue;
                if (self.pipelineReachesBinding(pid, mp.module, b.name)) return true;
            }
        }
        return false;
    }

    /// Reverse-map a BASE buffer id to its SJON name (bounded scan over the
    /// registry; warning messages only — off every hot path).
    fn bufferNameOf(self: *const Emitter, id: u16) []const u8 {
        return self.tables.buffers.nameOf(id) orelse "?";
    }

    /// The distinct BASE buffer ids bound at `key` across every pipeline that
    /// instantiates `module_name` — the per-pipeline join (`module_pipelines` ×
    /// `scoped_bindings`). Falls back to the global `uniform_bindings` map when
    /// no scoped row matches: a module bound only via explicit-bgl `:layout`
    /// groups, or referenced by no pipeline (`scoped=false` marks the fallback —
    /// its buffer is authoritative only when the slot isn't ambiguous). Pure
    /// bounded scans; both-miss returns len 0 (≡ the old global-miss, since
    /// every scoped row also writes the global map).
    fn candidateBuffersFor(self: *const Emitter, module_name: []const u8, key: UniformBindingKey) Error!Candidates {
        std.debug.assert(module_name.len > 0);
        std.debug.assert(key.group <= 3);
        var c = Candidates{};
        var seen: std.ArrayListUnmanaged(CandidateBuffer) = .empty;
        defer seen.deinit(self.gpa);
        for (self.binds.module_pipelines.items) |mp| {
            if (!std.mem.eql(u8, mp.module, module_name)) continue;
            for (self.binds.scoped_bindings.items) |sb| {
                if (sb.pipeline != mp.pipeline or sb.group != key.group or sb.binding != key.binding) continue;
                try c.add(self.gpa, &seen, sb.buffer, sb.slice_offset, sb.slice_size);
            }
        }
        if (c.len > 0) {
            c.scoped = true;
            return c;
        }
        if (self.binds.uniform_bindings.get(key)) |global| try c.add(self.gpa, &seen, global.buffer, global.slice_offset, global.slice_size);
        return c;
    }

    /// Does any entry point `pid` instantiates from `module` statically reach
    /// `binding_name`?
    ///
    /// THE per-pipeline question, and the one `:layout auto` actually answers:
    /// the default layout keeps exactly the bindings a pipeline's entry points
    /// reach, so a module's OTHER entry points have no say in it. An empty
    /// `entry` on a row means the stage's entry could not be resolved; it reads
    /// as "every entry", which is the conservative direction — it can only make
    /// this return true.
    ///
    /// Complexity: O(rows × entry points × resources), all bounded and small.
    fn pipelineReachesBinding(self: *const Emitter, pid: u16, module: []const u8, binding_name: []const u8) bool {
        std.debug.assert(module.len > 0);
        std.debug.assert(binding_name.len > 0);
        const rd = self.reflectionOf(module) orelse return true; // no reflection → assume reached
        for (self.binds.module_pipelines.items) |mp| {
            if (mp.pipeline != pid or !std.mem.eql(u8, mp.module, module)) continue;
            if (mp.entry.len == 0) {
                if (uniforms.bindingUsedByAnyEntry(rd, binding_name)) return true;
                continue;
            }
            for (rd.entry_points) |ep| {
                if (!std.mem.eql(u8, ep.name, mp.entry)) continue;
                for (ep.resources) |res| {
                    if (std.mem.eql(u8, res, binding_name)) return true;
                }
            }
        }
        return false;
    }

    /// The pipelines that instantiate `module` AND whose own entry points reach
    /// `binding_name` — the pipelines for which this slot must be bound.
    /// Returns the count and, via `first`, one pipeline id to name in a message.
    fn pipelinesNeeding(self: *const Emitter, module: []const u8, binding_name: []const u8, first: *u16) u32 {
        var n: u32 = 0;
        var seen: [MAX_NEEDING_PIPELINES]u16 = undefined;
        for (self.binds.module_pipelines.items) |mp| {
            if (!std.mem.eql(u8, mp.module, module)) continue;
            var dup = false;
            for (seen[0..@min(n, MAX_NEEDING_PIPELINES)]) |p| {
                if (p == mp.pipeline) dup = true;
            }
            if (dup) continue;
            if (!self.pipelineReachesBinding(mp.pipeline, module, binding_name)) continue;
            if (n == 0) first.* = mp.pipeline;
            if (n < MAX_NEEDING_PIPELINES) seen[n] = mp.pipeline;
            n += 1;
        }
        return n;
    }

    /// What SJON bound at `key` for a pipeline that instantiates `module`.
    ///
    /// The handle counterpart of `candidateBuffersFor`, and it exists for the
    /// same reason: `UniformBindingKey` is `(group, binding)` with no pipeline
    /// and no module in it, while `:layout auto` makes a slot mean whatever the
    /// pipeline that owns the layout says it means. The pass sugar shows the
    /// failure at its sharpest — it numbers each pipeline's prelude from 0
    /// independently, so a main shader with a uniform puts `samp` at (0,1) while
    /// its own post shader, having no uniform, puts `postTex` there. Both
    /// documents are right; joining them by slot alone reported a sampler bound
    /// as a texture (`docs/plans/hook-binding-table.md`, step 0).
    ///
    /// Three answers, and the middle one is the fix:
    ///
    /// - `.scoped` — a pipeline over this module bound the slot. Authoritative.
    /// - `.unbound` — pipelines DO instantiate this module and none of them
    ///   bound the slot. There is nothing to compare against, so the check must
    ///   say nothing. Reading the document-wide map here is what produced the
    ///   false report: it answers with what some OTHER pipeline bound at the
    ///   same numbers.
    /// - `.no_scope` — no pipeline instantiates this module at all, so there is
    ///   no pipeline scope to ask instead and the document-wide maps (with their
    ///   ambiguity guards) are the best available answer. Same shape as the
    ///   module-wide fallback `checkUnboundBinding` keeps for the same case.
    ///
    /// A slot two pipelines over one module bind DIFFERENTLY answers `.unbound`:
    /// the module has no single meaning at that slot, which is exactly what the
    /// global ambiguity sets exist to express.
    const ScopedHandleResult = union(enum) {
        scoped: struct { kind: ?BindKind, texture: ?u16, sampler: ?u16, loc: ?Diag.Located },
        unbound,
        no_scope,
    };

    fn scopedHandleFor(self: *const Emitter, module: []const u8, key: UniformBindingKey) ScopedHandleResult {
        var instantiated = false;
        var hit: ?ScopedHandle = null;
        for (self.binds.module_pipelines.items) |mp| {
            if (!std.mem.eql(u8, mp.module, module)) continue;
            instantiated = true;
            for (self.binds.scoped_handles.items) |sh| {
                if (sh.pipeline != mp.pipeline or sh.group != key.group or sh.binding != key.binding) continue;
                if (hit) |prev| {
                    if (prev.kind != sh.kind or prev.texture != sh.texture or prev.sampler != sh.sampler) return .unbound;
                    continue;
                }
                hit = sh;
            }
        }
        if (!instantiated) return .no_scope;
        const h = hit orelse return .unbound;
        return .{ .scoped = .{ .kind = h.kind, .texture = h.texture, .sampler = h.sampler, .loc = h.loc } };
    }

    /// R1 check ②: a uniform/storage binding the shader actually USES but the
    /// SJON never bound → a runtime black screen on whoever later loads the PNG.
    ///
    /// **Per PIPELINE, not per module** (§392). It used to ask
    /// `bindingUsedByAnyEntry`: does ANY entry point of the module reach this
    /// binding. But `:layout auto` derives the layout from the entry points ONE
    /// PIPELINE instantiates, so a module whose `litFs` samples a texture its
    /// `depthOnlyFs` does not made the two rules contradict each other — the
    /// layout wants the entry absent from the depth pipeline's bind group, this
    /// check wanted it present. That is exactly the material shape a shadow or
    /// G-buffer renderer has, so it was not an edge case.
    ///
    /// The rule now: for each pipeline that instantiates this module and whose
    /// OWN entry points reach the binding, a bind must exist. A module no
    /// pipeline instantiates keeps the module-wide question, because there is no
    /// pipeline scope to ask instead — dead code in a document still gets told
    /// its binding is unbound.
    ///
    /// It stayed a hard error and did not become a warning: an unbound binding
    /// the shader reads IS a black screen, and every negative that proved so
    /// still proves it.
    fn checkUnboundBinding(self: *Emitter, rd: *const reflect.ReflectionData, ref: ShaderRef, binding: reflect.Binding) Error!void {
        if (!self.validate_shaders) return;
        if (!uniforms.bindingUsedByAnyEntry(rd, binding.name)) return;

        var instantiated = false;
        for (self.binds.module_pipelines.items) |mp| {
            if (std.mem.eql(u8, mp.module, ref.name)) {
                instantiated = true;
                break;
            }
        }

        if (instantiated) {
            var first_pid: u16 = 0;
            const needing = self.pipelinesNeeding(ref.name, binding.name, &first_pid);
            // Reached by no pipeline's entry points: the declaration is dead
            // under every layout derived from this module, and binding it would
            // be the desync (pitfall 37), not the fix.
            if (needing == 0) return;
            const pipe = self.tables.pipelines.nameOf(first_pid) orelse "?";
            self.diagnose(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})) is reached by pipeline '{s}' but never bound in SJON", .{ binding.name, binding.group, binding.binding, pipe });
            return error.ValidationError;
        }

        // Intentionally UNLOCATED: the binding is USED by the shader but never
        // written in SJON, so there is no `(entry …)` node to squiggle — it
        // surfaces as a headline (the fix is to add the missing bind).
        self.diagnose(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})) is used by the shader but never bound in SJON", .{ binding.name, binding.group, binding.binding });
        return error.ValidationError;
    }

    /// R1 Task 3 check ⑤ (bind resource-kind agreement) + R4 Tier 2 (typed
    /// descriptor agreement for HANDLE bindings). Both gated on validate_shaders and
    /// run BEFORE populateUniformTable's uniform/storage filter, so texture/sampler
    /// mismatches are caught (they'd otherwise be skipped as non-buffer). Each skips
    /// a kind-/handle-ambiguous slot (a (group, binding) bound to several kinds/ids
    /// across pipelines — the global join isn't authoritative there). The R4
    /// comparators are conservative: an unknown/depth/storage class returns false →
    /// the check silently skips, never a false reject.
    fn checkHandleAgreement(self: *Emitter, module: []const u8, binding: reflect.Binding, key: UniformBindingKey) Error!void {
        // What SJON bound at this slot FOR A PIPELINE THAT INSTANTIATES THIS
        // MODULE. Falls back to the document-wide maps when there is no such
        // row, which is what an explicit-bgl group or an uninstantiated module
        // gets — the same fallback shape `candidateBuffersFor` uses.
        const scoped = self.scopedHandleFor(module, key);
        if (scoped == .unbound) return; // nothing this module's pipelines bound here
        const kind_ok = switch (scoped) {
            .scoped => true, // authoritative; the ambiguity sets guard the global join
            .no_scope => !self.binds.bind_kind_ambiguous.contains(key),
            .unbound => unreachable,
        };
        if (self.validate_shaders and kind_ok) {
            if (switch (scoped) {
                .scoped => |sc| sc.kind,
                .no_scope => self.binds.bind_kinds.get(key),
                .unbound => unreachable,
            }) |sjon_kind| {
                if (uniforms.reflectedKindMismatch(binding.resource, sjon_kind)) {
                    const loc = switch (scoped) {
                        .scoped => |sc| sc.loc,
                        .no_scope => self.binds.bind_kind_locs.get(key),
                        .unbound => unreachable,
                    };
                    self.diagnose(.wgsl, loc, "", "binding '{s}' (@group({d}) @binding({d})) is bound as a {s} in SJON but the shader declares a {s}", .{ binding.name, binding.group, binding.binding, @tagName(sjon_kind), uniforms.reflectedKindName(binding.resource) });
                    return error.ValidationError;
                }
            }
        }

        // R4 runs after the bind-kind check (so the shape already agrees — a .texture
        // reflected here is bound as a texture in SJON) and before the buffer-only
        // filter (handle bindings have the .handle address space, which that drops).
        const handles_ok = switch (scoped) {
            .scoped => true, // a scoped row is authoritative; the ambiguity sets guard the global join
            .no_scope => !self.binds.bind_kind_ambiguous.contains(key) and !self.binds.bind_handle_ambiguous.contains(key),
            .unbound => unreachable,
        };
        if (self.validate_shaders and handles_ok) {
            switch (binding.resource) {
                .texture => |tex| if (switch (scoped) {
                    .scoped => |sc| sc.texture,
                    .no_scope => self.binds.bind_texture_ids.get(key),
                    .unbound => unreachable,
                }) |tid| {
                    if (self.binds.texture_meta.get(tid)) |meta| {
                        if (type_agree.textureSampleClassMismatch(tex, meta.format)) {
                            const shader_class = type_agree.textureSampleClass(tex).?;
                            const declared_class = type_agree.textureFormatClass(meta.format).?;
                            self.diagnose(.wgsl, meta.loc, "", "texture '{s}' (@group({d}) @binding({d})) has a {s}-class :format but the shader samples it as {s}", .{ binding.name, binding.group, binding.binding, type_agree.className(declared_class), type_agree.className(shader_class) });
                            return error.ValidationError;
                        }
                        // R5b (#10): storage textures need EXACT format equality
                        // (not just the scalar class #4 checks). Disjoint from #4
                        // by construction — a storage texture reflects an empty
                        // sample_type (so #4 above skipped) but a real texel
                        // format (so this fires). Author spelling both sides
                        // (meta.format_str = SJON, tex.format = WGSL).
                        if (type_agree.storageTextureFormatMismatch(tex, meta.format)) {
                            self.diagnose(.wgsl, meta.loc, "", "storage texture '{s}' (@group({d}) @binding({d})) is :format '{s}' in SJON but the shader's texture_storage declares '{s}'", .{ binding.name, binding.group, binding.binding, meta.format_str, tex.format });
                            return error.ValidationError;
                        }
                    }
                },
                .sampler => |samp| if (switch (scoped) {
                    .scoped => |sc| sc.sampler,
                    .no_scope => self.binds.bind_sampler_ids.get(key),
                    .unbound => unreachable,
                }) |sid| {
                    if (self.binds.sampler_meta.get(sid)) |meta| {
                        if (type_agree.samplerComparisonMismatch(samp, meta.comparison)) {
                            self.diagnose(.wgsl, meta.loc, "", "sampler '{s}' (@group({d}) @binding({d})) is a {s} sampler in SJON but the shader declares {s}", .{ binding.name, binding.group, binding.binding, if (meta.comparison) "comparison" else "non-comparison", if (samp.comparison) "sampler_comparison" else "a plain sampler" });
                            return error.ValidationError;
                        }
                    }
                },
                .buffer => {},
            }
        }
    }

    /// Buffer-side R1 checks at a RESOLVED (binding, buffer) pair: ③ (address-
    /// space agreement) before ① (size adequacy — a wrong-space bind makes the
    /// size comparison meaningless). Gated on `validate_shaders`. They run when
    /// the resolution is SCOPED (the per-pipeline join is authoritative — this
    /// un-suppresses slots the old global join had to skip as ambiguous) or the
    /// slot is globally unambiguous; a global-fallback resolution of an
    /// ambiguous slot still skips (the old false-positive guard).
    fn checkBufferBinding(self: *Emitter, binding: reflect.Binding, key: UniformBindingKey, buffer_id: u16, scoped: bool) Error!void {
        if (!self.validate_shaders) return;
        if (!scoped and self.binds.uniform_binding_ambiguous.contains(key)) return;
        const meta = self.binds.buffer_meta.get(buffer_id) orelse return;
        if (uniforms.addressSpaceMismatch(binding.address_space, meta.usage)) {
            const want = @tagName(binding.address_space);
            self.diagnose(.wgsl, meta.loc, "", "buffer '{s}' is bound as var<{s}> but its :usage lacks {s}", .{ binding.name, want, want });
            return error.ValidationError;
        }
        if (meta.size > 0 and binding.layout.size > meta.size) {
            self.diagnose(.wgsl, meta.loc, "", "buffer '{s}' size ({d} bytes) is smaller than the shader struct it binds ({d} bytes)", .{ binding.name, meta.size, binding.layout.size });
            return error.EmitError;
        }
    }

    /// Flatten one reflected uniform/storage binding into sorted dot-notation
    /// leaves (`flattened` — caller-owned, freed via freeFlattenedFields).
    /// Returns false when nothing flattened — each a benign skip, never a crash.
    ///
    /// A BARE binding (`var<uniform> env: array<vec4f, 2>` / `var<uniform> u:
    /// vec4f` — no struct, so no layout fields) synthesizes ONE leaf named after
    /// the binding var itself, provided its type is representable (a mappable
    /// UniformType or a fixed-size array). Runtime-sized storage arrays
    /// (`array<Particle>`) stay unreflected as before — no whole-value
    /// setUniform story exists for them.
    fn flattenBinding(self: *Emitter, rd: *const reflect.ReflectionData, binding: reflect.Binding, flattened: *std.ArrayList(FlattenedField)) bool {
        std.debug.assert(flattened.items.len == 0);
        if (binding.layout.fields.len == 0) {
            const typed = uniforms.leafType(binding.type, binding.elem_type, binding.elem_count);
            const representable = typed.elem_count > 0 or typed.uniform_type != .unknown;
            if (!representable or binding.layout.size == 0 or binding.layout.size > std.math.maxInt(u16)) {
                self.warnBareBindingSkip(binding, representable);
                return false;
            }
            const path = self.gpa.dupe(u8, binding.name) catch return false;
            flattened.append(self.gpa, .{
                .path = path,
                .offset = 0,
                .size = @intCast(binding.layout.size),
                .uniform_type = typed.uniform_type,
                .elem_count = typed.elem_count,
            }) catch {
                self.gpa.free(path);
                return false;
            };
        } else {
            var dropped: DropCounts = .{};
            uniforms.flattenFields(self.gpa, rd, binding.layout.fields, 0, "", 0, &dropped, flattened) catch return false;
            // Leaves past the wire's u16 offset/size cap were skipped (a large
            // storage struct) — surface the count instead of vanishing (gated).
            if (dropped.oversize > 0 and self.validate_shaders) {
                self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})): {d} field(s) beyond the uniform table's 64 KiB offset/size limit were dropped — setUniform cannot target them", .{ binding.name, binding.group, binding.binding, dropped.oversize });
            }
            // A very wide struct flattens past the per-binding field cap — the
            // tail was dropped in declaration order; surface it (gated).
            if (dropped.overflow > 0 and self.validate_shaders) {
                self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})): {d} leaf field(s) beyond the uniform table's {d}-fields-per-binding cap were dropped — setUniform cannot target them", .{ binding.name, binding.group, binding.binding, dropped.overflow, uniform_table.MAX_FIELDS });
            }
            // Struct nesting deeper than the flatten bound — the whole subtree is
            // unexplored, so this counts branches, not leaves (gated).
            if (dropped.too_deep > 0 and self.validate_shaders) {
                self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})): {d} struct(s) nested deeper than {d} levels were not flattened — setUniform cannot target anything inside them", .{ binding.name, binding.group, binding.binding, dropped.too_deep, uniforms.MAX_FLATTEN_DEPTH });
            }
        }
        if (flattened.items.len == 0) return false;
        // Sort by path for stable compile-time slot assignment.
        std.mem.sort(FlattenedField, flattened.items, {}, uniforms.compareFlattenedFields);
        return true;
    }

    /// Explain a skipped BARE binding (gated; was a silent `return false`).
    /// Runtime-sized storage arrays (`array<Particle>` — no element count, or a
    /// zero-size layout) are the EXPECTED compute-buffer shape and stay silent
    /// (boids/particles must not warn); a SIZED binding that is oversize or
    /// unmappable is user-actionable — it silently lacks a setUniform story.
    fn warnBareBindingSkip(self: *Emitter, binding: reflect.Binding, representable: bool) void {
        if (!self.validate_shaders) return;
        if (binding.layout.size == 0) return; // runtime-sized → expected, silent
        if (binding.elem_count == 0 and std.mem.startsWith(u8, binding.type, "array<")) return; // runtime-sized array<T>
        if (binding.layout.size > std.math.maxInt(u16)) {
            self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})) is {d} bytes — beyond the uniform table's 64 KiB limit; setUniform cannot target it", .{ binding.name, binding.group, binding.binding, binding.layout.size });
            return;
        }
        if (!representable) {
            self.diagnoseWarn(.wgsl, null, "", "binding '{s}' (@group({d}) @binding({d})) has type '{s}', which the uniform table cannot represent; setUniform cannot target it", .{ binding.name, binding.group, binding.binding, binding.type });
        }
    }

    /// Intern one flattened binding's field paths + var name and append the
    /// table record for `buffer_id` (the unchanged builder.addUniformBinding
    /// API). Called once per CANDIDATE buffer — the flatten is shared. Returns
    /// true when a record was added (an intern/append infra failure is a benign
    /// false, never a crash).
    /// Returns whether a record was emitted. OOM propagates; a string table
    /// that has no room left for a field's name (64 KiB of names) WARNS and
    /// drops the binding from the table — `setUniform` for it then no-ops at
    /// runtime, which is exactly what the warning says, where a silent
    /// `catch continue` said nothing.
    fn emitRecord(self: *Emitter, binding: reflect.Binding, buffer_id: u16, flattened: []const FlattenedField) Error!bool {
        std.debug.assert(flattened.len > 0);
        std.debug.assert(binding.group <= 3);
        // pre: the flatten cap reached here intact — `@intCast(slot)` below and
        // `addUniformBinding`'s own bound both rest on it, and this is the seam
        // where a future caller could hand over an unbounded list.
        std.debug.assert(flattened.len <= uniform_table.MAX_FIELDS);
        var fields: std.ArrayList(uniform_table.UniformField) = .empty;
        defer fields.deinit(self.gpa);
        for (flattened, 0..) |flat, slot| {
            const name_id = self.builder.internString(self.gpa, flat.path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.warnUniformTableFull(binding.name, flat.path),
            };
            try fields.append(self.gpa, .{
                .slot = @intCast(slot),
                .name_string_id = name_id.toInt(),
                .offset = flat.offset,
                .size = flat.size,
                .uniform_type = flat.uniform_type,
                .elem_count = flat.elem_count,
            });
        }
        std.debug.assert(fields.items.len == flattened.len);

        const binding_name_id = self.builder.internString(self.gpa, binding.name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.warnUniformTableFull(binding.name, binding.name),
        };
        // Only OOM can fail here: the binding count is bounded by the caller
        // (`MAX_BINDINGS`), the field count by the flatten cap above.
        self.builder.addUniformBinding(
            self.gpa,
            buffer_id,
            binding_name_id.toInt(),
            @intCast(binding.group),
            @intCast(binding.binding),
            fields.items,
        ) catch return error.OutOfMemory;
        return true;
    }

    /// The uniform/string table could not take one more name: say which
    /// binding is left out and what that costs, and report "not emitted".
    fn warnUniformTableFull(self: *Emitter, binding_name: []const u8, path: []const u8) bool {
        std.debug.assert(binding_name.len > 0);
        self.diagnoseWarn(.wgsl, null, binding_name, "uniform binding '{s}' is left out of the runtime uniform table — no room left for the name '{s}' (the table's names total at most 64 KiB); setUniform() for its fields will not reach the GPU", .{ binding_name, path });
        return false;
    }

    /// CONST-04: gather every `(constant …)` in the document, source and lowered,
    /// and attribute it to the module its stage names.
    ///
    /// Runs before any phase because `emitShaderModule` needs the values in hand:
    /// the rewrite must precede WGSL validation so wgslender validates the bytes
    /// that ship (a substituted value can be invalid where the override was fine
    /// — `@workgroup_size(0)` is the obvious one).
    ///
    /// Walks the lowered tree too, so a `(pass …)`-synthesized pipeline is
    /// covered exactly like an authored one. Nothing lowers into `(constant …)`
    /// today; this costs one bounded walk and means the day something does, it
    /// is not a silent hole.
    fn collectConstants(self: *Emitter) Error!void {
        for (self.forms.items) |ref| {
            try self.collectPipelineConstants(ref.reader, ref.idx);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                try self.collectPipelineConstants(&self.low, idx);
            }
        }
    }

    // ── Fragments: `(wgsl …)` collection and the rules that guard them ──────

    /// Byte ceiling on a `(wgsl :file …)`. Smaller than the 8 MiB every other
    /// file gets, because a WGSL fragment is source text: a megabyte of it is
    /// already 20,000 lines, and the payload has to carry the assembled result.
    const MAX_WGSL_FILE_BYTES: u32 = 1024 * 1024;

    /// Collect every `(wgsl …)` into the fragment table, and check the two
    /// rules that are about a fragment ALONE rather than about an assembly.
    ///
    /// R4 (no entry points) and R12 (no bindings under a pass) are checked by
    /// reflecting each fragment **on its own**, not by mapping a span from an
    /// assembled module's reflection. wgslender's parser does not require
    /// identifiers to resolve, so a fragment full of holes reflects fine; and
    /// the assembled reflection is the wrong instrument anyway, because
    /// `analyzeModule` minifies and reflects in one pass — under `--minify`
    /// every span it returns points into text the author never wrote.
    /// Reflecting alone also puts the diagnostic on the fragment's own form,
    /// with no arithmetic, and costs one parse per fragment rather than one per
    /// (root × fragment).
    fn collectFragments(self: *Emitter) Error!void {
        // Pass 1: every document-authored fragment. Package forms wait until
        // every local `:name` is known, so the synthetic names the resolver
        // allocates can be checked against the whole local namespace.
        for (self.forms.items) |ref| {
            const r = ref.reader;
            if (!std.mem.eql(u8, r.head(ref.idx), "wgsl")) continue;
            if (r.string(ref.idx, "package") != null) {
                self.package_forms.append(self.gpa, ref) catch return error.OutOfMemory;
                continue;
            }
            try self.collectFragmentForm(ref);
        }
        // Pass 2: each `(wgsl … :package …)` becomes the named alias of one
        // manifest export, and the instance's full local graph enters the
        // table under internal names.
        for (self.package_forms.items) |ref| try self.expandPackageFragment(ref);
    }

    fn collectFragmentForm(self: *Emitter, ref: FormRef) Error!void {
        const r = ref.reader;
        const name = try self.requiredSymbol(r, ref.idx, "name");

        // Exactly one of `:code`/`:file` — the schema's exclusive-group
        // already refused both and neither, so this is a total read.
        var owns = false;
        var origin: fragments.Origin = undefined;
        const text: []const u8 = if (r.string(ref.idx, "code")) |code| blk: {
            origin = self.inlineOrigin(r, ref.idx, name);
            break :blk code;
        } else blk: {
            const path = try self.requiredString(r, ref.idx, "file");
            const bytes = self.readFile(path, MAX_WGSL_FILE_BYTES, .wgsl) catch |e| {
                const node = r.authorNode(ref.idx, "file") orelse ref.idx;
                return self.unreadableFile(r, node, path, MAX_WGSL_FILE_BYTES, .wgsl, e);
            };
            owns = true;
            origin = .{ .file = path };
            break :blk bytes;
        };
        // Armed only until `add` below: `Table.add` COPIES `owns_text`, so
        // from that call on the table is the owner and frees these bytes in
        // `Table.deinit`. Leaving it armed past that point made every
        // post-`add` refusal a double free — `checkFragmentAlone`'s R4 is
        // one, and in the browser there is no DebugAllocator to catch it,
        // just a corrupted heap in a compiler that reruns per keystroke
        // (§437).
        var mine = owns;
        errdefer if (mine) self.gpa.free(@constCast(text));

        const imports = try self.symbolList(r, ref.idx, "imports");
        const requires = try self.symbolList(r, ref.idx, "requires");

        self.frags.add(self.gpa, .{
            .name = name,
            .text = text,
            .owns_text = owns,
            .origin = origin,
            .imports = imports,
            .requires = requires,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => {
                self.diagnose(.sjon, self.locate(r, ref.idx), "", "fragment '{s}' is fragment #{d}, but a document holds at most {d}", .{ name, self.frags.len() + 1, fragments.MAX_FRAGMENTS });
                return error.ValidationError;
            },
            else => return error.EmitError,
        };
        mine = false; // the table owns the bytes from here
        self.frag_forms.append(self.gpa, ref) catch return error.OutOfMemory;

        try self.checkFragmentAlone(r, ref.idx, name, text);
    }

    /// Resolve one `(wgsl :name … :package "…")` form. The selected manifest
    /// entry becomes this form's fragment; the instance's local fragments and
    /// transitive package entries are prepared under internal names.
    fn expandPackageFragment(self: *Emitter, ref: FormRef) Error!void {
        const r = ref.reader;
        const form = ref.idx;
        const name = try self.requiredSymbol(r, form, "name");
        if (r.authorNode(form, "imports") != null or r.authorNode(form, "requires") != null) {
            self.diagnose(.sjon, self.locate(r, form), "", "a (wgsl … :package …) selects a manifest entry, which owns its transitive imports and hole declarations; :imports and :requires cannot be combined with :package", .{});
            return error.ValidationError;
        }
        const spec_text = try self.requiredString(r, form, "package");

        // The resolver records the package files it TRIES to read into the
        // same attempt list as every other read, when the caller asked for one,
        // each at the position of this `:package` form.
        var issue: packages.Issue = .{ .unresolved = self.unresolved, .gpa = self.gpa };
        if (self.locate(r, r.authorNode(form, "package") orelse form)) |at| {
            issue.line = at.line;
            issue.col = at.col;
            issue.referrer = at.file;
        }
        const spec = packages.parseSpecifier(spec_text, &issue) orelse {
            self.reportPackageIssue(r, form, &issue);
            return error.ValidationError;
        };

        var fs: file_resolver.FilesystemResolver = undefined;
        const resolver = self.resolver orelse blk: {
            const base = self.base_dir orelse {
                self.diagnose(.sjon, self.locate(r, form), "", "a (wgsl … :package …) needs a file source: this host supplied neither a file table nor a filesystem", .{});
                return error.ValidationError;
            };
            const io = self.io orelse {
                self.diagnose(.sjon, self.locate(r, form), "", "a (wgsl … :package …) needs a file source: this host supplied neither a file table nor a filesystem", .{});
                return error.ValidationError;
            };
            fs = .{ .base_dir = base, .io = io };
            break :blk fs.resolver();
        };

        const context = self.packageContext(r, form);
        const id = self.package_registry.resolvePackage(
            self.gpa,
            resolver,
            spec.name,
            null,
            null,
            context,
            @backingInt(form),
            &issue,
        ) catch |e| switch (e) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            error.PackageError => {
                self.reportPackageIssue(r, form, &issue);
                return error.ValidationError;
            },
        };
        try self.ensurePackageEntries(ref, &issue);

        var key_buf: [packages.MAX_SPECIFIER + 2]u8 = undefined;
        const export_key = spec.exportKey(&key_buf);
        const inst = self.package_registry.instance(id);
        const exported = inst.manifest.exported(export_key) orelse {
            issue.fail("missing_export", "$.exports.{s}", .{export_key}, "package '{s}' {s} ({s}) has no export '{s}'", .{ inst.name, inst.version, inst.integrity, export_key });
            self.reportPackageIssue(r, form, &issue);
            return error.ValidationError;
        };
        const internal_name = self.package_registry.entryName(id, exported) orelse {
            issue.fail("missing_export", "$.exports.{s}", .{export_key}, "package '{s}' {s} exports '{s}', which declares fragment '{s}' with no prepared entry", .{ inst.name, inst.version, export_key, exported });
            self.reportPackageIssue(r, form, &issue);
            return error.ValidationError;
        };
        // The consumer's `:name` is the alias; it shares the canonical entry's
        // dedupe id, so two aliases of one instance+entry contribute the text
        // once, while two instances never deduplicate. Copied BY VALUE: the add
        // below may reallocate the table, and a pointer into it would dangle.
        const canonical: fragments.Fragment = (self.frags.find(internal_name) orelse unreachable).*;
        self.frags.add(self.gpa, .{
            .name = name,
            .text = canonical.text,
            .owns_text = false,
            .origin = canonical.origin,
            .imports = canonical.imports,
            .requires = canonical.requires,
            .dedupe_id = canonical.dedupe_id,
            .pkg_instance = id,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => {
                self.diagnose(.sjon, self.locate(r, form), "", "fragment '{s}' is fragment #{d}, but a document holds at most {d}", .{ name, self.frags.len() + 1, fragments.MAX_FRAGMENTS });
                return error.ValidationError;
            },
            else => return error.EmitError,
        };
        self.frag_forms.append(self.gpa, ref) catch return error.OutOfMemory;
        try self.checkFragmentAlone(r, form, name, canonical.text);
    }

    /// The compile-root-relative directory a `:package` form's search begins
    /// at: the importing document's own directory, or the compile root for the
    /// root document. A package's dependency edges use the package root instead,
    /// inside the registry.
    fn packageContext(self: *Emitter, r: *const Reader, form: NodeIndex) []const u8 {
        const c = self.composed orelse return "";
        const span = r.tree.spanOf(form);
        const loc = c.localise(span.start);
        if (loc.path.len == 0) return "";
        const slash = std.mem.lastIndexOfScalar(u8, loc.path, '/') orelse return "";
        return loc.path[0..slash];
    }

    /// Prepare every loaded instance's entries and keep `frag_forms` aligned
    /// with the fragment table. Package entries are checked for R4/R12 exactly
    /// as document-authored ones are; their location is the introducing form.
    fn ensurePackageEntries(self: *Emitter, ref: FormRef, issue: *packages.Issue) Error!void {
        const before = self.frags.len();
        std.debug.assert(self.frag_forms.items.len == before);
        _ = self.package_registry.prepareEntries(self.gpa, &self.frags, issue) catch |e| switch (e) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            error.PackageError => {
                self.diagnoseCodePath(issue.code, .sjon, self.locate(ref.reader, ref.idx), issue.field(), "", "{s}", .{issue.message()});
                return error.ValidationError;
            },
        };
        // Record the instance's manifest and every declared source file once.
        // The report keys carry the package identity and package-relative path,
        // not only the root-relative read path.
        if (self.dependencies) |deps| {
            for (self.package_registry.load_order.items) |id| {
                const inst = self.package_registry.instanceMut(id);
                if (inst.reported) continue;
                deps.addPackageHashed(self.gpa, .import, inst.manifest_path, inst.manifest_sha256, inst.manifest_size, inst.name, inst.version, inst.integrity, packages.MANIFEST_NAME) catch return error.OutOfMemory;
                for (inst.files) |f| {
                    deps.addPackage(self.gpa, .wgsl, f.origin, f.text, inst.name, inst.version, inst.integrity, f.file) catch return error.OutOfMemory;
                }
                if (inst.npm_json_sha256) |digest| {
                    const npm_path = std.fmt.allocPrint(self.gpa, "{s}/package.json", .{inst.base}) catch return error.OutOfMemory;
                    defer self.gpa.free(npm_path);
                    deps.addPackageHashed(self.gpa, .data, npm_path, digest, inst.npm_json_size, inst.name, inst.version, inst.integrity, "package.json") catch return error.OutOfMemory;
                }
                inst.reported = true;
            }
        }

        // Each prepared entry remembers the consumer form that first reached
        // its instance; that is where a package refusal that escapes SJON's own
        // spans belongs.
        for (self.frags.items.items[before..]) |*f| {
            std.debug.assert(f.pkg_instance != packages.no_instance);
            const intro_node = self.package_registry.instance(f.pkg_instance).intro_node;
            const intro = FormRef{ .reader = &self.src, .idx = @fromBackingInt(@intCast(intro_node)) };
            self.frag_forms.append(self.gpa, intro) catch return error.OutOfMemory;
            try self.checkFragmentAlone(intro.reader, intro.idx, f.name, f.text);
        }
    }

    /// Copy the resolved instance set for a successful compile report.
    pub fn copyPackageReport(self: *Emitter, out: *PackageList) error{OutOfMemory}!void {
        self.package_registry.copyReport(self.gpa, out) catch return error.OutOfMemory;
    }

    fn reportPackageIssue(self: *Emitter, r: *const Reader, form: NodeIndex, issue: *const packages.Issue) void {
        const node = r.authorNode(form, "package") orelse form;
        const loc = self.locate(r, node);
        if (issue.requestedPath().len == 0) {
            self.diagnoseCodePath(issue.code, .sjon, loc, issue.field(), "", "{s}", .{issue.message()});
            return;
        }
        // A read refusal is also about a file. The stderr line is
        // `diagnoseCodePath`'s, word for word; the entry additionally carries
        // the path the resolver tried, as structure.
        if (builtin.target.os.tag != .freestanding and self.diag == null) {
            std.debug.print("\n{s} [{s}]\n", .{ issue.message(), issue.field() });
        }
        if (self.diag) |sink| {
            const before = sink.count;
            sink.reportAtCodePath(.sjon, loc, issue.code, issue.field(), "", "{s}", .{issue.message()});
            sink.tagRequested(before, issue.requestedPath());
        }
    }

    /// Read a vector-of-symbols key into a `gpa`-owned slice of borrowed names.
    /// Absent reads as empty, which is what both `:imports` and `:requires`
    /// mean when unwritten.
    fn symbolList(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error![][]const u8 {
        const elems = r.vectorNodes(form, key) orelse return &.{};
        std.debug.assert(elems.len <= fragments.MAX_IMPORTS); // schema bound
        const out = self.gpa.alloc([]const u8, elems.len) catch return error.OutOfMemory;
        errdefer self.gpa.free(out);
        for (elems, 0..) |e, i| {
            out[i] = r.elemSymbol(e) orelse {
                // The schema's element kind is a symbol, so this is a broken
                // invariant rather than input — but inventing a name would put
                // a fabricated import in the graph.
                std.debug.assert(false);
                self.diagnose(.sjon, self.locate(r, form), "", "internal: `:{s}` element {d} is not a symbol after validation", .{ key, i });
                return error.EmitError;
            };
        }
        self.frag_lists.append(self.gpa, out) catch return error.OutOfMemory;
        return out;
    }

    /// Format a cycle path as `a → b → a`. Bounded: a path that does not fit
    /// `buf` is cut at the buffer; the caller sizes `buf` so an ordinary chain
    /// plus its message stays under `Diag`'s 512-byte format buffer.
    fn formatCycle(names: []const []const u8, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (names, 0..) |name, i| {
            if (i > 0) w.writeAll(" → ") catch break;
            w.writeAll(name) catch break;
        }
        return w.buffered();
    }

    /// The whole-declaration fragment cycle check, before any root assembles.
    ///
    /// The semantic unit is the DECLARED graph (VGPU-11 ruling §3): an unreached
    /// cycle is invalid too, because validity must not depend on which other
    /// root happens to import the document. A cycle a root DOES reach stays
    /// assembly's refusal — same message, same root `:imports` location — so
    /// this pass seeds reachability from every root and ignores a rooted cycle.
    ///
    /// A newly found unreached cycle is located at the closing fragment's own
    /// `:imports` entry, through the Reader that owns that node (it may be an
    /// imported document), and says explicitly that no root reaches it.
    fn checkFragmentCycles(self: *Emitter) Error!void {
        if (self.frags.len() == 0) return;

        var root_imports: std.ArrayList([]const u8) = .empty;
        defer root_imports.deinit(self.gpa);
        try self.collectRootImports(&root_imports);

        var cycle: fragments.GraphCycle = .{};
        fragments.refuseUnreachedCycles(self.gpa, &self.frags, root_imports.items, &cycle) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ImportCycle => {
                std.debug.assert(cycle.len >= 2);
                std.debug.assert(cycle.closer < self.frag_forms.items.len);
                const closer = self.frag_forms.items[cycle.closer];
                var chain_buf: [256]u8 = undefined;
                const chain = formatCycle(cycle.slice(), &chain_buf);
                if (closer.reader.vectorNodes(closer.idx, "imports")) |elems| {
                    if (cycle.edge < elems.len) {
                        self.diagnose(
                            .sjon,
                            self.locate(closer.reader, elems[cycle.edge]),
                            "",
                            "the import graph has a cycle: {s} — this cycle is unreachable: no shader root imports it, so it contributes nothing to any module, but a declared fragment graph must still be acyclic",
                            .{chain},
                        );
                        return error.ValidationError;
                    }
                }
                // A package fragment has no SJON `:imports` node: its edges are
                // manifest data. The introducing form is the best location, and
                // the chain still names the cycle.
                self.diagnoseCode(
                    "fragment_cycle",
                    .sjon,
                    self.locate(closer.reader, closer.idx),
                    "",
                    "the import graph has a cycle: {s} — this cycle is unreachable: no shader root imports it, and a declared package fragment graph must still be acyclic",
                    .{chain},
                );
                return error.ValidationError;
            },
            else => unreachable, // refuseUnreachedCycles has no other refusal
        };
    }

    /// Every root's `:imports` names, source and lowered, concatenated. Roots
    /// are `(shader-module …)` forms (a `(pass …)` lowering emits one); a name
    /// that resolves to no fragment is ignored by the cycle check, which leaves
    /// that finding to SJON/assembly.
    fn collectRootImports(self: *Emitter, out: *std.ArrayList([]const u8)) Error!void {
        std.debug.assert(out.items.len == 0);
        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), "shader-module")) continue;
            try self.appendRootImports(ref.reader, ref.idx, out);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "shader-module")) continue;
                try self.appendRootImports(&self.low, idx, out);
            }
        }
    }

    fn appendRootImports(self: *Emitter, r: *const Reader, form: NodeIndex, out: *std.ArrayList([]const u8)) Error!void {
        const elems = r.vectorNodes(form, "imports") orelse return;
        for (elems) |e| {
            const name = r.elemSymbol(e) orelse continue; // schema-bound, total
            out.append(self.gpa, name) catch return error.OutOfMemory;
        }
    }

    /// R4, and the half of R12 that does not need to know who imports it.
    ///
    /// A fragment declares no entry point, ever: two roots importing one would
    /// each declare that stage, and the pass hook decides what kind of pass it
    /// is by scanning its own body, which never sees fragment text — so a
    /// `@fragment fn` hidden in a fragment would silently make a `(pass …)` a
    /// compute pass or nothing at all.
    ///
    /// Reflection, not `wgsl_scan`: a commented-out `@vertex` must not trip it
    /// (journal §325), and only a parse knows the difference.
    fn checkFragmentAlone(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, text: []const u8) Error!void {
        if (text.len == 0) return;
        var rd = reflect.wgslender_native.reflectNative(self.gpa, text) catch {
            // A fragment that will not parse alone is not necessarily broken —
            // it may be all holes — and it will be validated as part of every
            // module that imports it. Skipping the rule is correct; going
            // silent is not.
            self.diagnoseWarn(.wgsl, self.locate(r, form), name, "fragment '{s}' could not be reflected on its own, so it was not checked for entry points or bindings (it is still validated inside every module that imports it)", .{name});
            return;
        };
        defer rd.deinit();

        if (rd.entry_points.len > 0) {
            const ep = rd.entry_points[0];
            self.diagnose(.sjon, self.locate(r, form), "", "fragment '{s}' declares entry point '{s}' — entry points belong to the (shader-module …) or (pass …) that imports the fragment, not to the fragment", .{ name, ep.name });
            return error.ValidationError;
        }
        // The binding count is recorded for R12; whether it is an error depends
        // on who imports it, which `checkPassFragmentBindings` decides once the
        // roots are known.
        if (self.frags.find(name)) |f| f.binding_count = @intCast(rd.bindings.len);
    }

    /// Assemble one root, turning the assembler's refusals into located
    /// diagnostics. Also enforces R12, which needs to know that the importer is
    /// a pass.
    ///
    /// The `assembled` value is kept alive by the caller for the whole of
    /// `emitShaderModule`, because `locate` is what maps a wgslender `line:col`
    /// back to the fragment that wrote the line (R8).
    fn assembleRoot(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        origin: fragments.Origin,
        own_text: []const u8,
        imports: []const []const u8,
    ) Error!fragments.Assembled {
        var cycle: fragments.CyclePath = .{};
        var a = fragments.assemble(self.gpa, &self.frags, name, origin, own_text, imports, &cycle) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ImportCycle => {
                var buf: [512]u8 = undefined;
                const chain = formatCycle(cycle.slice(), &buf);
                self.diagnose(.sjon, self.locate(r, r.authorNode(form, "imports") orelse form), "", "the import graph has a cycle: {s}", .{chain});
                return error.ValidationError;
            },
            error.UnknownFragment => {
                // The validator reports a dangling `:imports` entry as
                // `not_cross_ref` on the source path; a LOWERED form has had no
                // cross-ref check, so this is the net that catches a hook
                // forwarding a name nothing declares.
                self.diagnose(.sjon, self.locate(r, r.authorNode(form, "imports") orelse form), "", "an `:imports` entry of '{s}' names no `(wgsl …)` fragment", .{name});
                return error.ValidationError;
            },
            error.TooDeep => {
                self.diagnose(.sjon, self.locate(r, r.authorNode(form, "imports") orelse form), "", "'{s}' imports more than {d} levels of fragments, or more than {d} in one module", .{ name, fragments.MAX_DEPTH, fragments.MAX_FRAGMENTS });
                return error.ValidationError;
            },
        };
        // Every refusal below happens AFTER the text has been built, so the
        // assembly has to be freed on the way out — the caller only owns it
        // once this function returns it.
        errdefer a.deinit(self.gpa);

        // VGPU-11 v1 conflict rule 3: one package NAME may reach one assembled
        // shader root at one version only. The same triple/alias is one
        // instance and is fine; a second version is refused with both
        // identities. Separate roots may legitimately use different versions.
        try self.refuseDuplicatePackageVersions(r, form, name, a);

        // A LOWERED shader module is one a hook emitted, and `pngine/pass-v1`
        // is the only hook that emits shader modules — which is what makes R12
        // a property of the reader rather than of a provenance table.
        const from_hook = self.has_low and r == @as(*const Reader, &self.low);
        if (from_hook) try self.checkPassFragmentBindings(r, form, name, a);

        // R10: a hole the assembled module does not fill. Checked against the
        // ASSEMBLED SOURCE, not against reflection: pngine's ReflectionData has
        // no function or alias inventory, and under `--minify` the reflection
        // `analyzeModule` returns describes renamed text.
        for (a.rows) |row| {
            if (std.mem.eql(u8, row.name, name)) continue; // the root's own row
            const f = self.frags.find(row.name) orelse continue;
            for (f.requires) |req| {
                if (fragments.declaresName(a.text, req)) continue;
                const node = r.authorNode(form, "imports") orelse form;
                self.diagnose(.sjon, self.locate(r, node), "", "fragment '{s}' requires '{s}', which nothing in module '{s}' declares — the module that imports a fragment must supply every name the fragment leaves open, whether or not it reaches it (validation runs before dead-code elimination)", .{ row.name, req, name });
                return error.ValidationError;
            }
        }

        // VGPU-13: composition hygiene, AFTER the graph/hole/binding checks and
        // BEFORE feature collection, math-constant substitution and validation.
        // A proven-private collision is renamed here; every other collision is
        // refused with both origins before wgslender can blame whichever
        // declaration happened to assemble second.
        try self.applyHygiene(&a, imports);
        return a;
    }

    /// VGPU-13 composition hygiene: give each assembled part to the policy in
    /// `hygiene.zig` and either replace the assembled text with the renamed
    /// text or report the first unproven collision with both origins.
    ///
    /// Parts are recovered from the assembler's line rows, so the byte ranges
    /// are exactly the slices wgslender would have seen. Hoist rows are the
    /// copied directive block, not author text, and are skipped. Identifier
    /// edits do not contain newlines, so the line table stays valid for every
    /// later diagnostic; only columns after an edit on the same line move, and
    /// those errors are validated on the transformed text.
    fn applyHygiene(
        self: *Emitter,
        a: *fragments.Assembled,
        root_imports: []const []const u8,
    ) Error!void {
        if (a.rows.len == 0) return; // the no-imports fast path

        // line_start[n] is the byte offset where 1-based line n+1 starts.
        var line_start = std.ArrayList(usize).empty;
        defer line_start.deinit(self.gpa);
        line_start.append(self.gpa, 0) catch return error.OutOfMemory;
        for (a.text, 0..) |c, i| {
            if (c == '\n' and i + 1 < a.text.len) line_start.append(self.gpa, i + 1) catch return error.OutOfMemory;
        }

        var parts = std.ArrayList(hygiene.Part).empty;
        defer parts.deinit(self.gpa);
        for (a.rows) |row| {
            if (row.hoisted) continue; // the copied directive block
            const first: usize = row.first_line - 1;
            const after: usize = first + row.line_count;
            if (first >= line_start.items.len) return;
            const start = line_start.items[first];
            const end = if (after < line_start.items.len) line_start.items[after] else a.text.len;
            if (end < start or end > a.text.len) return;

            var part = hygiene.Part{
                .name = row.name,
                .origin = row.origin,
                .text = a.text[start..end],
                .start = start,
                .is_root = row.is_root,
            };
            if (row.is_root) {
                part.imports = root_imports;
            } else if (self.frags.find(row.name)) |f| {
                part.imports = f.imports;
                part.requires = f.requires;
                if (f.pkg_instance != packages.no_instance) {
                    const inst = self.package_registry.instance(f.pkg_instance);
                    part.package = .{ .name = inst.name, .version = inst.version, .integrity = inst.integrity };
                }
            }
            parts.append(self.gpa, part) catch return error.OutOfMemory;
        }
        if (parts.items.len < 2) return;

        const outcome = hygiene.apply(self.gpa, a.text, parts.items) catch return error.OutOfMemory;
        switch (outcome) {
            .unchanged => {},
            .hygienic => |text| {
                if (a.owned) self.gpa.free(@constCast(a.text));
                a.text = text;
                a.owned = true;
            },
            .refused => |refusal| {
                defer self.gpa.free(refusal.message);
                const part = parts.items[refusal.part];
                const loc: ?Diag.Located = if (part.origin.isFile())
                    null
                else
                    .{ .line = refusal.line, .col = refusal.col };
                self.diagnose(.wgsl, loc, part.name, "{s}", .{refusal.message});
                return error.ValidationError;
            },
        }
    }

    /// VGPU-11 v1 duplicate-version refusal, per assembled root. Rows are the
    /// fragments actually assembled (post-order), so a package instance only
    /// counts when this root really reaches it.
    fn refuseDuplicatePackageVersions(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        a: fragments.Assembled,
    ) Error!void {
        const Seen = struct { instance: u32, row_name: []const u8 };
        var seen: [packages.MAX_INSTANCES]Seen = undefined;
        var seen_len: u32 = 0;
        for (a.rows) |row| {
            const f = self.frags.find(row.name) orelse continue;
            if (f.pkg_instance == packages.no_instance) continue;
            const inst = self.package_registry.instance(f.pkg_instance);
            var already = false;
            for (seen[0..seen_len]) |s| {
                if (s.instance == f.pkg_instance) {
                    already = true;
                    break;
                }
                const other = self.package_registry.instance(s.instance);
                if (!std.mem.eql(u8, other.name, inst.name)) continue;
                self.diagnoseCode(
                    "duplicate_version",
                    .sjon,
                    self.locate(r, r.authorNode(form, "imports") orelse form),
                    "",
                    "package '{s}' reaches shader module '{s}' at both {s} ({s}, via fragment '{s}') and {s} ({s}, via fragment '{s}') — v1 refuses two versions of one package in one assembled shader root; separate roots may use different versions",
                    .{ inst.name, name, other.version, other.integrity, s.row_name, inst.version, inst.integrity, row.name },
                );
                return error.ValidationError;
            }
            if (already) continue;
            if (seen_len == seen.len) {
                self.diagnose(.sjon, self.locate(r, form), "", "shader module '{s}' reaches more than {d} package instances", .{ name, seen.len });
                return error.ValidationError;
            }
            seen[seen_len] = .{ .instance = f.pkg_instance, .row_name = row.name };
            seen_len += 1;
        }
    }

    /// R12: a fragment imported by a `(pass …)` declares no resource binding.
    ///
    /// The pass prelude assigns `@group(0)` bindings in order — the uniform
    /// struct, the sampler, one texture per prior pass, the feedback texture,
    /// the data buffers, `postTex` — and the hook emits bind groups for group 0
    /// only. So a fragment's own `@group`/`@binding` variable has nowhere to
    /// go: at group 0 it collides with the prelude's numbering, at any other
    /// group no bind group exists. The same fragment is perfectly legal under a
    /// `(shader-module …)` root, whose bind groups the author writes.
    ///
    /// The count comes from reflecting the fragment ALONE at collect time (see
    /// `checkFragmentAlone`), so this is a lookup, not a span mapping.
    fn checkPassFragmentBindings(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, a: fragments.Assembled) Error!void {
        for (a.rows) |row| {
            if (std.mem.eql(u8, row.name, name)) continue; // the root's own row
            const f = self.frags.find(row.name) orelse continue;
            if (f.binding_count == 0) continue;
            self.diagnose(.sjon, self.locate(r, form), "", "fragment '{s}' declares a @group/@binding variable and is imported by a (pass …) — a pass's prelude owns @group(0) and emits bind groups for it, so a fragment binding has nowhere to be bound. Import it from a (shader-module …) instead, or move the binding into the pass body", .{row.name});
            return error.ValidationError;
        }
    }

    /// R6, advisory: a fragment nothing imports.
    ///
    /// `validate` only, on the lint channel, because an unimported fragment is
    /// dead text rather than a broken program — and a document being edited has
    /// one all the time.
    fn warnUnimportedFragments(self: *Emitter) void {
        if (!self.lint_shaders) return;
        for (self.frags.items.items) |f| {
            if (f.imported or f.internal) continue;
            self.diagnoseWarn(.wgsl, null, f.name, "fragment '{s}' is never imported — it contributes nothing to any shader module", .{f.name});
        }
    }

    // ── `:requires` as a signature (R11) ────────────────────────────────────

    /// R11, advisory: `:requires` as a checked signature.
    ///
    /// R10 checks that the module importing a fragment declares every name the
    /// fragment LISTS. Nothing checked the list against the fragment itself, so
    /// a `:requires` naming something the fragment never uses, or omitting a
    /// name it does use, was silent — the list was documentation the emitter
    /// trusted. Here each fragment is assembled with its own transitive imports
    /// and validated on its own, and the names wgslender cannot resolve on the
    /// fragment's own lines are its holes: what an import declares resolves,
    /// what only the ROOT would declare does not. A listed name that is not a
    /// hole warns; a hole that is not listed warns.
    ///
    /// `validate` only, on the lint channel. Both findings are about a
    /// signature the compile does not need: an unfilled hole fails the
    /// assembled module's validation whether or not it is listed, and a stale
    /// list costs nothing but the truth of the next refusal.
    ///
    /// Runs BEFORE any root assembles, and that ordering is load-bearing: the
    /// assembler's walk marks every fragment it reaches `imported`, which is
    /// how R6 learns what a root uses — and this pass is not a root. So every
    /// bit is clear on entry (asserted) and cleared again on the way out.
    fn checkRequiresSignatures(self: *Emitter) Error!void {
        if (!self.lint_shaders) return;
        for (self.frags.items.items) |f| std.debug.assert(!f.imported);
        defer {
            for (self.frags.items.items) |*f| f.imported = false;
        }

        for (self.forms.items) |ref| {
            const r = ref.reader;
            if (!std.mem.eql(u8, r.head(ref.idx), "wgsl")) continue;
            const name = r.symbol(ref.idx, "name") orelse continue;
            const f = self.frags.find(name) orelse continue;
            if (f.text.len == 0) continue;
            try self.checkRequiresSignature(r, ref.idx, f);
        }
    }

    /// One fragment: assemble it with its imports, validate that alone, harvest
    /// the holes on its own lines, and compare with `:requires` both ways.
    fn checkRequiresSignature(self: *Emitter, r: *const Reader, form: NodeIndex, f: *const fragments.Fragment) Error!void {
        std.debug.assert(self.lint_shaders);
        std.debug.assert(f.text.len > 0);

        var a = fragments.assemble(self.gpa, &self.frags, f.name, f.origin, f.text, f.imports, null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // A cycle is already refused before this: `checkFragmentCycles`
            // owns one no root reaches, and a root's assembly owns one it does
            // reach. A dangling import is SJON's/assembly's finding. This is a
            // lint-only signature check, so it must not report either again.
            error.ImportCycle, error.UnknownFragment, error.TooDeep => return,
        };
        defer a.deinit(self.gpa);

        // The same text a root validates: PI/TAU/E inlined. Without it every
        // `PI` in a fragment reads as a hole. Line-preserving, so `a.locate`
        // still maps rows; NOT column-preserving, so identifiers are read from
        // this text, not from `a.text`.
        const subst = values.substituteMathConstants(self.gpa, a.text) catch return error.OutOfMemory;
        defer if (subst) |s| self.gpa.free(s);
        const text = subst orelse a.text;

        var vr = reflect.wgslender_native.validateNative(self.gpa, text) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // Infra, not WGSL: say the check did not run rather than let
                // "no finding" read as "the list is exact".
                self.diagnoseWarn(.wgsl, self.locate(r, form), f.name, "fragment '{s}' could not be validated on its own, so its `:requires` was not checked against the names it uses", .{f.name});
                return;
            },
        };
        defer vr.deinit();

        var h: Harvest = .{};
        for (vr.diagnostics) |d| {
            if (d.severity != .@"error") continue;
            const hole = holeOf(&a, text, f.name, d) orelse continue;
            h.add(hole.name, hole.line, d.column);
        }

        // Listed and never used — decidable only when the harvest is whole.
        if (h.overflow) {
            self.diagnoseWarn(.wgsl, self.locate(r, form), f.name, "fragment '{s}' uses more than {d} distinct names it does not declare, so its `:requires` was checked one way only (names it uses and does not list)", .{ f.name, MAX_HARVEST });
        } else if (r.vectorNodes(form, "requires")) |elems| {
            for (elems) |e| {
                const req = r.elemSymbol(e) orelse continue;
                if (h.has(req)) continue;
                self.diagnoseWarn(.sjon, self.locate(r, e), "", "fragment '{s}' lists '{s}' in `:requires` and never uses it as a hole — it is unused, or declared by the fragment itself or by one of its imports", .{ f.name, req });
            }
        }

        // Used and not listed.
        for (h.names[0..h.len], h.lines[0..h.len], h.cols[0..h.len]) |n, line, col| {
            if (listsName(f.requires, n)) continue;
            self.warnUnlistedHole(f, n, line, col);
        }
    }

    /// One "used and not listed" advisory, at the first use in the fragment's
    /// own text: a shader-relative position tagged with the fragment, like every
    /// other finding on a fragment's lines (R8), carrying the file when the text
    /// lives in one (README D5) — and naming both in the message, because the
    /// CLI's human path prints a warning's message and nothing else.
    fn warnUnlistedHole(self: *Emitter, f: *const fragments.Fragment, hole: []const u8, line: u32, col: u32) void {
        std.debug.assert(line >= 1 and col >= 1);
        std.debug.assert(hole.len > 0);
        const end_col: u32 = col + @as(u32, @intCast(hole.len));
        if (f.origin.isFile()) {
            self.diagnoseWarn(.wgsl, .{ .line = line, .col = col, .end_line = line, .end_col = end_col, .file = f.origin.name() }, f.name, "fragment '{s}' uses '{s}' at {d}:{d} of '{s}' without declaring it or listing it in `:requires` — add it to `:requires`, or declare it in the fragment", .{ f.name, hole, line, col, f.origin.name() });
        } else {
            self.diagnoseWarn(.wgsl, .{ .line = line, .col = col, .end_line = line, .end_col = end_col }, f.name, "fragment '{s}' uses '{s}' at {d}:{d} without declaring it or listing it in `:requires` — add it to `:requires`, or declare it in the fragment", .{ f.name, hole, line, col });
        }
    }

    /// The hole one solo-validation diagnostic names on the fragment's OWN
    /// lines, or null: for any other code, for a genuine `E0200` mismatch, for
    /// a diagnostic on an import's line (that import's hole, harvested when the
    /// import is checked), and for a range that does not start on the name the
    /// message quotes.
    ///
    /// `text` is what was validated (the assembly with math constants inlined);
    /// `a` is the assembly's line table, which the rewrite did not move.
    fn holeOf(a: *const fragments.Assembled, text: []const u8, name: []const u8, d: reflect.wgslender_native.ValidationDiagnostic) ?struct { name: []const u8, line: u32 } {
        std.debug.assert(name.len > 0);
        std.debug.assert(text.len >= a.text.len);
        const unresolved = std.mem.eql(u8, d.code, UNDECLARED_IDENTIFIER) or
            std.mem.eql(u8, d.code, NOT_CALLABLE) or
            (std.mem.eql(u8, d.code, UNKNOWN_TYPE) and std.mem.startsWith(u8, d.message, UNKNOWN_TYPE_MESSAGE));
        if (!unresolved or d.line == 0 or d.column == 0) return null;
        const at = a.locate(d.line);
        if (!std.mem.eql(u8, at.name, name)) return null;
        const ident = fragments.identifierAt(text, d.line, d.column) orelse return null;
        if (!fragments.quotesName(d.message, ident)) return null;
        std.debug.assert(at.line >= 1);
        return .{ .name = ident, .line = at.line };
    }

    fn listsName(list: []const []const u8, name: []const u8) bool {
        std.debug.assert(name.len > 0);
        std.debug.assert(list.len <= fragments.MAX_IMPORTS); // the schema's `wgsl-name-list` bound
        for (list) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    // ── The `needs` pre-pass ────────────────────────────────────────────────

    /// The most distinct paths one document may name. Matches
    /// `TableResolver.MAX_ENTRIES`, because the two numbers describe the same
    /// thing from the two ends: what a document can ask for, and what a host
    /// can supply. (`MAX_WGSL_DEPS` is deliberately NOT reused here — that
    /// bound is about one module's import list.)
    const MAX_WANTED_FILES: u32 = file_resolver.TableResolver.MAX_ENTRIES;

    /// How many (form, key) pairs the schema may declare as file-bearing.
    /// Seven today. Overrunning it is a schema fact, not an input fact, so it
    /// ASSERTS rather than truncating: a silently dropped file key would leave
    /// `needs` quietly incomplete, and `Needs.dropped` does not cover that.
    const MAX_FILE_KEYS: u32 = 64;

    /// Depth of the form-spec walk's explicit stack. Larger than
    /// `MAX_FILE_KEYS` because it holds every form list still to be visited,
    /// not just the matches: one pop can push a child list per form.
    const MAX_FORM_STACK: u32 = 256;

    /// One schema-declared file slot: "on a `(data …)`, the `:file` key is a
    /// path" / "on a `(pass …)`, the `:file` key is a LIST of paths".
    pub const FileKey = struct {
        form: []const u8,
        key: []const u8,
        list: bool,
    };

    /// Every path this document names, resolved once, before the walk.
    ///
    /// The walk aborts at the FIRST unreadable file (`unreadableFile` returns
    /// `error.EmitError`), so without this pass a compile can only ever name
    /// one missing asset and `cubemap.sjon`, with six images, would take six
    /// rounds to be told about all six. This pass makes the list complete after
    /// one compile, which is what lets `compileWithLoader` in the browser be a
    /// single round rather than a loop.
    ///
    /// It diagnoses NOTHING. The refusal still belongs to the walk, at the form
    /// that named the file, where the author's location is.
    ///
    /// Schema-driven on purpose: the file slots come from the manifest, not
    /// from a hand-list here, so a `:file` key added to a form later joins this
    /// pass with no code and cannot be forgotten.
    ///
    /// Complexity: O(schema keys + tree nodes × wanted_files).
    fn collectWantedFiles(self: *Emitter) Error!void {
        // No sink, nothing to fill. The walk still refuses the first unreadable
        // file with the same diagnostic, so a caller that never asked for the
        // list pays nothing — which is every golden, parity and CLI compile.
        if (self.needs == null) return;
        var keys: [MAX_FILE_KEYS]FileKey = undefined;
        const key_count = collectFileKeys(self.result.schema.plugins, &keys);
        if (key_count == 0) return; // no schema slot names a file — nothing to do

        try self.scanTreeForFiles(&self.result.tree, &self.src, keys[0..key_count]);
        if (self.result.lowered_tree) |*lt| {
            try self.scanTreeForFiles(lt, &self.low, keys[0..key_count]);
        }
        if (self.needs) |n| std.debug.assert(n.count <= self.wanted_files.items.len);
    }

    /// Collect the schema's file-bearing (form, key) pairs, descending into
    /// positional slot-local forms — `(pass …)` is one, declared inside
    /// `(pass-graph …)`, and it carries the `:file` list. Bounded explicit
    /// stack, no recursion.
    pub fn collectFileKeys(plugins: []const sjon.Plugin.Plugin, out: *[MAX_FILE_KEYS]FileKey) u32 {
        std.debug.assert(plugins.len > 0);
        var n: u32 = 0;
        var stack: [MAX_FORM_STACK][]const sjon.Plugin.FormSpec = undefined;
        var depth: u32 = 0;
        for (plugins) |plugin| {
            if (plugin.forms.len == 0) continue;
            std.debug.assert(depth < MAX_FORM_STACK);
            stack[depth] = plugin.forms;
            depth += 1;
        }
        // Bound: every frame either pops or pushes one child list, and the
        // schema's local-form nesting is capped at load time.
        for (0..MAX_FORM_STACK * MAX_FORM_STACK) |_| {
            if (depth == 0) break;
            depth -= 1;
            const forms = stack[depth];
            for (forms) |form| {
                for (form.keys) |key| {
                    const named = switch (key.value_type) {
                        .named => |q| q.name,
                        else => continue,
                    };
                    const list = std.mem.eql(u8, named, "data-file-list");
                    if (!list and !std.mem.eql(u8, named, "file-path")) continue;
                    std.debug.assert(n < MAX_FILE_KEYS);
                    out[n] = .{ .form = form.name, .key = key.name, .list = list };
                    n += 1;
                }
                if (form.local_forms.len > 0) {
                    std.debug.assert(depth < MAX_FORM_STACK);
                    stack[depth] = form.local_forms;
                    depth += 1;
                }
            }
        } else unreachable;
        return n;
    }

    /// Flat scan of one tree's nodes for the file slots. A flat scan rather
    /// than a descent because it is the only walk that cannot miss a nesting
    /// the schema allows: every form node in the tree has an index, whatever
    /// its parent.
    fn scanTreeForFiles(self: *Emitter, tree: *const Ast.Tree, r: *const Reader, keys: []const FileKey) Error!void {
        std.debug.assert(keys.len > 0);
        const node_count = tree.nodes.len;
        for (0..node_count) |i| {
            const idx: NodeIndex = @fromBackingInt(@intCast(@as(u32, @intCast(i))));
            if (tree.tagOf(idx) != .form) continue;
            const head = r.head(idx);
            for (keys) |k| {
                if (!std.mem.eql(u8, head, k.form)) continue;
                if (k.list) {
                    const elems = r.vectorNodes(idx, k.key) orelse continue;
                    for (elems) |e| {
                        if (tree.tagOf(e) != .string) continue;
                        try self.wantFile(tree.stringText(e));
                    }
                } else if (r.string(idx, k.key)) |path| {
                    try self.wantFile(path);
                }
            }
        }
    }

    /// Record one path, resolve it once, and remember it if it could not be
    /// read. Deduplicated by a bounded linear scan — the list is at most 256
    /// entries and a document names a handful.
    fn wantFile(self: *Emitter, path: []const u8) Error!void {
        if (path.len == 0) return;
        if (self.wanted_files.items.len >= MAX_WANTED_FILES) return; // bounded; the walk still refuses each one
        for (self.wanted_files.items) |seen| {
            if (std.mem.eql(u8, seen, path)) return;
        }
        self.wanted_files.append(self.gpa, path) catch return error.OutOfMemory;

        const bytes = self.readFile(path, MAX_DATA_FILE_BYTES, null) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            // Remembered for VGPU-09's one-time upload check: a queue in
            // `:init` must name an asset whose bytes the compiler already has,
            // and this is the one pass that tried to read them.
            self.unreadable_files.append(self.gpa, .{ .path = path, .err = e }) catch return error.OutOfMemory;
            if (self.needs) |n| n.add(path, e);
            return;
        };
        // The bytes are read twice: once here to learn whether they are
        // readable, once at the form that names them. The second read is the
        // one whose bytes are used, so this one is dropped. Two reads of a file
        // that is about to be embedded is cheap next to a compile that can only
        // report one missing asset at a time.
        self.gpa.free(bytes);
    }

    /// Dispatch one form to its constant-bearing stages. All three stage forms
    /// are the same shape now, so there is one reader for all of them; before
    /// D10 a compute pipeline carried its `(constant …)` children directly and
    /// needed its `:module` threaded in. Any other head is skipped.
    fn collectPipelineConstants(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const head = r.head(form);
        if (std.mem.eql(u8, head, "render-pipeline")) {
            if (r.child(form, "vertex")) |vtx| try self.collectStageConstants(r, vtx);
            if (r.child(form, "fragment")) |frag| try self.collectStageConstants(r, frag);
        } else if (std.mem.eql(u8, head, "compute-pipeline")) {
            if (r.child(form, "compute")) |cs| try self.collectStageConstants(r, cs);
        }
    }

    /// Read the `(constant …)` children of one stage, against that stage's own
    /// `:module`.
    fn collectStageConstants(self: *Emitter, r: *const Reader, section: NodeIndex) Error!void {
        const module = r.symbol(section, "module") orelse return;
        var it = r.childrenWithHead(section, "constant");
        while (it.next()) |c| {
            const name = r.symbol(c, "name") orelse continue;
            const vnode = r.authorNode(c, "value") orelse continue;
            const value = values.evalNodeF64(self.gpa, r.tree, self.schema, &self.env, vnode) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.refuseNumeric(r, vnode, "value", e),
            };
            try self.addConstant(module, name, value, .{ .reader = r, .idx = c });
        }
    }

    /// Record one constant, refusing a disagreement.
    ///
    /// Restating the same name at the same value is ORDINARY: a pipeline whose
    /// vertex and fragment stages share a module may carry the constant on both,
    /// and WebGPU's own per-stage dict would require exactly that. Two DIFFERENT
    /// values for one module is the early-binding cliff — under a passthrough
    /// design the two stages would simply get different dicts, but specialisation
    /// rewrites the module, so one value would silently win. Refuse instead:
    /// duplicating the module to satisfy both is a size cliff hiding behind a
    /// convenience, and nothing in the corpus asks for it.
    fn addConstant(self: *Emitter, module: []const u8, name: []const u8, value: f64, ref: FormRef) Error!void {
        std.debug.assert(module.len > 0);
        std.debug.assert(name.len > 0);
        for (self.tables.module_constants.items) |prev| {
            if (!std.mem.eql(u8, prev.module, module)) continue;
            if (!std.mem.eql(u8, prev.name, name)) continue;
            if (prev.value == value) return; // same value restated — idempotent
            self.diagnose(.sjon, self.locate(ref.reader, ref.idx), "", "override '{s}' of shader module '{s}' is specialised twice with different values ({d} and {d}) — pngine substitutes the value into the shader text, so one module cannot hold both", .{ name, module, prev.value, value });
            return error.ValidationError;
        }
        try self.tables.module_constants.append(self.gpa, .{
            .module = module,
            .name = name,
            .value = value,
            .ref = ref,
        });
    }

    /// The specialisations for one module, caller-owned. Empty (and
    /// allocation-free) for every module in the corpus today.
    fn specsFor(self: *Emitter, module: []const u8) Error![]reflect.wgslender_native.Specialisation {
        var out = std.ArrayList(reflect.wgslender_native.Specialisation).empty;
        errdefer out.deinit(self.gpa);
        for (self.tables.module_constants.items) |c| {
            if (!std.mem.eql(u8, c.module, module)) continue;
            try out.append(self.gpa, .{ .name = c.name, .value = c.value });
        }
        return out.toOwnedSlice(self.gpa) catch return error.OutOfMemory;
    }

    /// The `(constant …)` form that named `override` on `module`, for locating a
    /// specialisation failure on the SJON the author wrote rather than on the
    /// shader module it names.
    fn constantRef(self: *const Emitter, module: []const u8, override: []const u8) ?FormRef {
        for (self.tables.module_constants.items) |c| {
            if (std.mem.eql(u8, c.module, module) and std.mem.eql(u8, c.name, override)) return c.ref;
        }
        return null;
    }

    fn collectQueues(self: *Emitter) Error!void {
        // Source (user-authored) queues.
        for (self.forms.items) |ref| {
            const r = ref.reader;
            if (!std.mem.eql(u8, r.head(ref.idx), "queue")) continue;
            const name = r.symbol(ref.idx, "name") orelse continue;
            // Store the queue FORM node: a queue may hold several positional actions
            // (e.g. resolveOps = (resolve-query-set …) then (copy-buffer-to-buffer …)),
            // all inlined in order when a frame references it (see emitQueueActions).
            try self.tables.queue_actions.put(self.gpa, name, .{ .reader = r, .idx = ref.idx });
        }
        // Lowered queues: `pngine/pass-v1` emits a per-pass `(queue (write-buffer
        // … :data pngine-inputs))` so a `(pass …)` that references `pngine`/`pointer`
        // writes its uniform buffer each frame. Collected with the lowered reader
        // (and BEFORE `emitLowered` runs) so the lowered auto-frame resolves them.
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "queue")) continue;
                const name = self.low.symbol(idx, "name") orelse continue;
                try self.tables.queue_actions.put(self.gpa, name, .{ .reader = &self.low, .idx = idx });
            }
        }
    }

    /// Collect `(step-group :name … :perform […])`, source and lowered.
    ///
    /// Same shape as `collectQueues` and for the same reason: the group's FORM
    /// node is stored, and `emitFrameSteps` walks its `:perform` where the group
    /// is named. Lowered groups are what a named `(draw-graph …)` /
    /// `(pass-graph …)` emits in place of a frame, and they are collected with
    /// the lowered reader BEFORE `emitLowered` runs, so a source frame naming a
    /// lowered graph resolves.
    ///
    /// The `authored` bit is the §8.3 provenance discrimination, decided HERE
    /// and nowhere else:
    ///
    /// ```zig
    /// // source groups are authored by construction…
    /// try self.tables.step_groups.put(self.gpa, name, .{ .ref = .{ .reader = r, .idx = ref.idx }, .authored = true });
    /// // …and a lowered group is authored IFF the author's document declares
    /// // its NAME — no source form of that name means the hook invented it,
    /// // which is the definition of a continuation, not an authored level.
    /// const authored = source_names.contains(name);
    /// ```
    ///
    /// A named graph's group keeps the source's own name (`post`), so it
    /// counts; a select's `backdrop__case1` exists only in the lowered tree,
    /// so it does not. Provenance-by-source-form cannot make the call (a
    /// continuation's provenance points at the `(select …)`, which IS a
    /// source form) — the name is the discriminator, because the name is what
    /// the author did or did not write.
    fn collectStepGroups(self: *Emitter) Error!void {
        for (self.forms.items) |ref| {
            const r = ref.reader;
            if (!std.mem.eql(u8, r.head(ref.idx), "step-group")) continue;
            const name = r.symbol(ref.idx, "name") orelse continue;
            try self.tables.step_groups.put(self.gpa, name, .{ .ref = .{ .reader = r, .idx = ref.idx }, .authored = true });
        }
        if (self.has_low) {
            // Every name the author's document declares, sugar containers
            // included (self.forms drops lowering sources; data_forest keeps
            // them, and `(pass-graph :name post …)` is one).
            var source_names: std.StringHashMapUnmanaged(void) = .empty;
            defer source_names.deinit(self.gpa);
            for (self.result.data_forest) |idx| {
                if (self.result.tree.tagOf(idx) != .form) continue;
                const name = self.src.symbol(idx, "name") orelse continue;
                try source_names.put(self.gpa, name, {});
            }
            // One counter per lowering source form: the select hook emits one
            // group per case in case order, so the k-th group a source form
            // produced holds case k — the case number §8.3 diagnostics name.
            var case_counter: std.AutoHashMapUnmanaged(u32, usize) = .empty;
            defer case_counter.deinit(self.gpa);
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "step-group")) continue;
                const name = self.low.symbol(idx, "name") orelse continue;
                const authored = source_names.contains(name);
                try self.tables.step_groups.put(self.gpa, name, .{ .ref = .{ .reader = &self.low, .idx = idx }, .authored = authored });
                // The continuation map is keyed by the SAME source-form
                // provenance F4b's depth rule uses, and only for the groups
                // that are NOT authored: the select's first group keeps the
                // select's declared name (it counts as a level), while
                // `x__caseN` exists only here.
                if (self.result.lowering_provenance.lookup(idx)) |prov| {
                    const src_idx = prov.source_form_idx;
                    if (std.mem.eql(u8, self.src.head(src_idx), "select")) {
                        const gop = try case_counter.getOrPut(self.gpa, @backingInt(src_idx));
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += 1;
                        if (!authored) {
                            const sname = self.src.symbol(src_idx, "name") orelse name;
                            try self.tables.select_continuations.put(self.gpa, name, .{
                                .select = sname,
                                .case_no = gop.value_ptr.*,
                            });
                        }
                    }
                }
            }
        }
    }

    /// Collect `(activate :name … :perform […])`, source forms only — a request
    /// never lowers. Two tables come out of one walk:
    ///
    /// - `activations`, by name, for the reflection and for a verdict's squiggle;
    /// - `activation_chains`, pass name → the requests naming it, in document
    ///   order and one per DISTINCT condition. Two requests with the same control
    ///   and the same comparisons select the same frames, so the second would be
    ///   an alternative that can never run: it is dropped here, and a duplicated
    ///   request compiles to the bytes a single one does. The same holds for a
    ///   pass a request names twice.
    ///
    /// A request makes the work description necessary: whether a frame may skip
    /// a pass is decided from what every other step reads and writes
    /// (`checkActivationSafety`), so from here the walk records what it binds,
    /// whether or not a caller asked for the table.
    fn collectActivations(self: *Emitter) Error!void {
        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), "activate")) continue;
            const name = ref.reader.symbol(ref.idx, "name") orelse continue;
            try self.tables.activations.put(self.gpa, name, .{ .name = name, .ref = ref });
            const index: u32 = @intCast(self.tables.activation_order.items.len);
            try self.tables.activation_order.append(self.gpa, .{ .name = name, .ref = ref });
            self.record_work = true;
            const passes = ref.reader.vectorNodes(ref.idx, "perform") orelse continue;
            for (passes) |elem| {
                const pass = ref.reader.elemSymbol(elem) orelse continue;
                const gop = try self.tables.activation_chains.getOrPut(self.gpa, pass);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                if (try self.repeatsARequest(gop.value_ptr.items, ref)) continue;
                if (gop.value_ptr.items.len == MAX_ACTIVATION_ALTERNATIVES) {
                    self.diagnose(.sjon, self.locate(ref.reader, ref.idx), "", "activation request '{s}': '{s}' is already named by {d} requests with other conditions — a pass takes at most {d} alternatives", .{ name, pass, MAX_ACTIVATION_ALTERNATIVES, MAX_ACTIVATION_ALTERNATIVES });
                    return error.ValidationError;
                }
                try gop.value_ptr.append(self.gpa, index);
            }
        }
    }

    /// Whether one of `chain`'s requests reads the same condition as the form
    /// `ref`, so `ref` adds no alternative.
    fn repeatsARequest(self: *const Emitter, chain: []const u32, ref: FormRef) Error!bool {
        for (chain) |index| {
            if (try self.sameCondition(self.tables.activation_order.items[index].ref, ref)) return true;
        }
        return false;
    }

    /// The `n`-th comparison key of a guard form, in authored order: the order
    /// the wire spells them.
    fn nthComparison(form: FormRef, n: usize) ?struct { op: []const u8, value: NodeIndex } {
        var seen: usize = 0;
        for (form.reader.children(form.idx)) |c| {
            if (form.reader.tree.tagOf(c) != .kvpair) continue;
            const kv = form.reader.tree.kvpairHeader(c);
            if (comparisonOfKey(kv.key) == null) continue;
            if (seen == n) return .{ .op = kv.key, .value = kv.value };
            seen += 1;
        }
        return null;
    }

    /// Whether two guard forms read the same control through the same
    /// comparisons, in the same order — two such guards are the same bytes. A
    /// comparand that does not evaluate makes the two different: the one that is
    /// emitted is refused there, on its own span.
    fn sameCondition(self: *const Emitter, a: FormRef, b: FormRef) Error!bool {
        const when_a = a.reader.symbol(a.idx, "when") orelse return false;
        const when_b = b.reader.symbol(b.idx, "when") orelse return false;
        if (!std.mem.eql(u8, when_a, when_b)) return false;
        var n: usize = 0;
        while (nthComparison(a, n)) |ca| : (n += 1) {
            const cb = nthComparison(b, n) orelse return false;
            if (!std.mem.eql(u8, ca.op, cb.op)) return false;
            const va = (try self.comparand(a, ca.value)) orelse return false;
            const vb = (try self.comparand(b, cb.value)) orelse return false;
            if (va != vb) return false;
        }
        return nthComparison(b, n) == null;
    }

    /// One comparand as the wire carries it; null when it does not evaluate to a
    /// finite f32. Out of memory unwinds as itself.
    fn comparand(self: *const Emitter, form: FormRef, node: NodeIndex) Error!?f32 {
        const n = values.evalNodeF64(self.gpa, form.reader.tree, self.schema, &self.env, node) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const f: f32 = @floatCast(n);
        return if (std.math.isFinite(f)) f else null;
    }

    /// The request `activation_chains` indexes.
    fn activation(self: *const Emitter, index: u32) Activation {
        return self.tables.activation_order.items[index];
    }

    /// Judge every activation request once every pass is defined and before the
    /// first frame is written (`run`, ahead of the frame phase).
    ///
    /// Each request is read against the work description of the document as
    /// written: what every step reads, writes and defines (`skip.zig`). A
    /// request is REFUSED — with the producer, the consumer, the resource and
    /// where each stands — when a frame that skips its passes would leave a
    /// reader without a producer, or when it names a pass no frame performs
    /// outside `:init`. A request the description cannot decide about is KEPT:
    /// its passes stay unconditional, the warning says what was not stated, and
    /// the frame program reports the request as not applied.
    fn checkActivationSafety(self: *Emitter) Error!void {
        if (self.tables.activation_order.items.len == 0) return;
        var program: frame_program.Table = try frame_program.build(self.gpa, self);
        defer program.deinit();
        program.work = try work.build(self.gpa, self, &program);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        // One row per request, in `program.activations` order.
        var requests: std.ArrayList(work.skip.Request) = .empty;
        var refused = false;
        for (self.tables.activation_order.items, program.activations) |request, row| {
            refused = (try self.checkActivationWork(&program.work, request.ref)) or refused;
            const steps = try a.alloc([]const u8, row.perform.len);
            for (row.perform, steps) |step, *id| id.* = step.id;
            try requests.append(a, .{ .name = request.name, .steps = steps, .condition = .{ .control = row.control, .when = row.when } });
        }
        const judged = try work.skip.judge(a, &program, &program.work, requests.items);
        // Unsafe with every other step running as written: refused, whatever
        // the other requests would have made of it.
        for (judged, self.tables.activation_order.items) |j, request| {
            if (j.alone != .unsafe) continue;
            refused = true;
            try self.reportHazards(a, request.ref, j.report.hazards, false);
        }
        if (refused) return error.ValidationError;
        // The rest that was not applied is kept: a question the description
        // cannot answer, or a producer another request makes conditional.
        for (judged, self.tables.activation_order.items, 0..) |j, request, index| {
            if (j.applied) continue;
            try self.reportHazards(a, request.ref, j.report.hazards, true);
            try self.unrequest(@intCast(index));
        }
    }

    /// Whether a request names a pass no frame performs outside `:init`: work a
    /// request cannot reach, because one-time work is unconditional. Reports it
    /// on the pass's own `:perform` element.
    fn checkActivationWork(self: *Emitter, described: *const work.Table, ref: FormRef) Error!bool {
        const passes = ref.reader.vectorNodes(ref.idx, "perform") orelse return false;
        const name = ref.reader.symbol(ref.idx, "name") orelse "";
        var refused = false;
        for (passes) |elem| {
            const pass = ref.reader.elemSymbol(elem) orelse continue;
            var performed = false;
            for (described.authored) |o| {
                if (o.list != .init and std.mem.eql(u8, o.id, pass)) performed = true;
            }
            if (performed) continue;
            refused = true;
            self.diagnose(.sjon, self.locate(ref.reader, elem), "", "activation request '{s}': ':perform' names '{s}', but no frame performs it outside ':init' — one-time work runs once per loaded payload and unconditionally, so a request cannot reach it", .{ name, pass });
        }
        return refused;
    }

    /// One request's hazards, each located at the request's own form: errors
    /// for a refusal, warnings for a request being kept.
    fn reportHazards(self: *Emitter, arena: Allocator, ref: FormRef, hazards: []const work.skip.Hazard, warn: bool) Error!void {
        const name = ref.reader.symbol(ref.idx, "name") orelse "";
        const where = self.locate(ref.reader, ref.idx);
        for (hazards) |h| {
            const why = try hazardText(arena, h);
            if (warn) {
                self.diagnoseWarn(.sjon, where, "", "activation request '{s}': kept unconditional, so '{s}' runs every frame — {s}", .{ name, h.producer.step, why });
            } else if (h.kind == .unknown) {
                // Reported with a refusal, and not itself one: the description
                // says no more about this reader than that it may be one.
                self.diagnose(.sjon, where, "", "activation request '{s}': whether a frame may skip '{s}' is not stated — {s}", .{ name, h.producer.step, why });
            } else {
                self.diagnose(.sjon, where, "", "activation request '{s}': skipping '{s}' is not safe — {s}", .{ name, h.producer.step, why });
            }
        }
    }

    /// Take request `index` out of every chain: the sites it named emit the
    /// bare pass. An empty chain is removed, since the frame walk reads one.
    fn unrequest(self: *Emitter, index: u32) Error!void {
        var empty: std.ArrayList([]const u8) = .empty;
        defer empty.deinit(self.gpa);
        var chains = self.tables.activation_chains.iterator();
        while (chains.next()) |entry| {
            const chain = entry.value_ptr;
            var n: usize = 0;
            for (chain.items) |i| {
                if (i == index) _ = chain.orderedRemove(n) else n += 1;
            }
            if (chain.items.len == 0) try empty.append(self.gpa, entry.key_ptr.*);
        }
        for (empty.items) |key| {
            if (self.tables.activation_chains.fetchRemove(key)) |kv| {
                var list = kv.value;
                list.deinit(self.gpa);
            }
        }
    }

    /// One render-pass attachment's source facts, resolved through the author's
    /// kind. `kind` is the AUTHORED kind:
    /// a bare texture keeps the legacy default-view semantics, a texture-view
    /// contributes its own format/aspect/mip/layer range. Plan 09's joins read
    /// this instead of the base texture alone; `format` is already
    /// aspect-resolved for a view with no `:format`, matching what
    /// `createView` derives at runtime.
    const AttachmentInfo = struct {
        kind: enum { texture, view },
        /// The declared resource's own id (texture id or view id).
        id: u16,
        texture_id: u16,
        /// The authored symbol, e.g. what a diagnostic should quote.
        name: []const u8,
        texture_name: []const u8,
        meta: TextureMeta,
        format: values.TextureFormat,
        format_str: []const u8,
        view: ?ViewMeta,
    };

    /// `values.TextureFormat` after WebGPU's `resolving GPUTextureAspect`:
    /// a depth-only or stencil-only view of a combined format exposes that
    /// aspect's own format, which is what the attachment format/op checks must
    /// see. An `:format` override on the view wins before this is applied.
    fn resolveAspectFormat(fmt: values.TextureFormat, aspect: u8) values.TextureFormat {
        return switch (aspect) {
            2 => switch (fmt) {
                .depth24plus_stencil8 => .depth24plus,
                .depth32float_stencil8 => .depth32float,
                else => fmt,
            },
            1 => switch (fmt) {
                .depth24plus_stencil8, .depth32float_stencil8 => .stencil8,
                else => fmt,
            },
            else => fmt,
        };
    }

    /// Resolve a render-pass attachment symbol to its source facts: the canvas
    /// (null — the runtime owns it), a declared texture (default view), or a
    /// declared texture-view (its own format/aspect/range over its texture).
    /// Null is the conservative SKIP every existing attachment check already
    /// takes for an unresolvable/canvas name; no caller silently treats it as
    /// the base texture.
    pub fn attachmentInfo(self: *const Emitter, name: []const u8) ?AttachmentInfo {
        if (name.len == 0) return null;
        if (std.mem.eql(u8, name, "context-current-texture")) return null;
        if (self.tables.textures.get(name)) |tid| {
            const meta = self.binds.texture_meta.get(tid) orelse return null;
            return .{
                .kind = .texture,
                .id = tid,
                .texture_id = tid,
                .name = name,
                .texture_name = name,
                .meta = meta,
                .format = meta.format,
                .format_str = meta.format_str,
                .view = null,
            };
        }
        const vid = self.tables.texture_views.get(name) orelse return null;
        const vm = self.binds.view_meta.get(vid) orelse return null;
        const meta = self.binds.texture_meta.get(vm.texture_id) orelse return null;
        const fmt = vm.format orelse resolveAspectFormat(meta.format, vm.aspect);
        return .{
            .kind = .view,
            .id = vid,
            .texture_id = vm.texture_id,
            .name = name,
            .texture_name = vm.texture_name,
            .meta = meta,
            .format = fmt,
            .format_str = if (vm.format_str) |s| s else fmt.toWebGPU(),
            .view = vm,
        };
    }

    /// The source texture metadata for an attachment name, following a view to
    /// its texture. Kept as the seam every existing attachment check already
    /// calls, so plan 09's view support reaches all of them at once (the plan
    /// forbids a second, weaker attachment path).
    fn attachmentTextureMeta(self: *const Emitter, view_name: []const u8) ?TextureMeta {
        return if (self.attachmentInfo(view_name)) |info| info.meta else null;
    }

    const AttFormat = struct { fmt: values.TextureFormat, str: []const u8 };
    fn attachmentTextureFormat(self: *const Emitter, view_name: []const u8) ?AttFormat {
        const info = self.attachmentInfo(view_name) orelse return null;
        return .{ .fmt = info.format, .str = info.format_str };
    }

    /// A texture-format sentinel the exact-equality attachment checks must SKIP:
    /// `preferred-canvas-format` (resolved at load time to bgra8/rgba8) and `invalid`
    /// (an unknown spelling). Comparing either is meaningless → never a false reject.
    /// A strip topology, the two WebGPU spellings: triangle-strip / line-strip.
    /// An empty spelling is an absent `:topology`, which is triangle-list.
    ///
    /// C8's FIRST half — `:strip-index-format` only under a strip — used to be a
    /// check here too. It is the schema's since SJON 1.5 gave `(variant …)` a
    /// value list (06 S14): the key is declared inside
    /// `(variant :when [triangle-strip line-strip] …)`, so a list topology makes
    /// it `unknown_key` at validation. This helper serves the half that crosses
    /// pipeline and pass, which no schema can see.
    fn isStripTopology(topology: []const u8) bool {
        return std.mem.eql(u8, topology, "triangle-strip") or std.mem.eql(u8, topology, "line-strip");
    }

    /// C9 (05 §5) — `alphaToCoverageEnabled` turns the fragment's alpha into a
    /// coverage mask over the samples of a pixel, so WebGPU requires more than
    /// one sample: at `:count 1` there is nothing to cover and createRenderPipeline
    /// rejects the descriptor.
    ///
    /// Not the schema's, and not for want of a mechanism: `(variant …)` keys on a
    /// discriminant that resolves to a closed SYMBOL member-set, and this condition
    /// is a number (`> 1`).
    fn checkMultisample(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        const ms = r.child(form, "multisample") orelse return;
        if (!(r.boolean(ms, "alpha-to-coverage-enabled") orelse false)) return;
        const count = (try self.optU32(r, ms, "count")) orelse 1;
        if (count <= 1) {
            self.diagnose(.sjon, self.locate(r, ms), "", "render-pipeline '{s}' enables :alpha-to-coverage-enabled at :count {d} — alpha to coverage spreads the fragment's alpha across a pixel's samples, so WebGPU needs more than one", .{ name, count });
            return error.ValidationError;
        }
        // …and the mask has to come from somewhere: WebGPU requires a fragment
        // state, a first target, and that target's format to be blendable WITH an
        // alpha channel. A depth-only pipeline that kept the (multisample …) block
        // it was copied with lands on the first of these.
        const frag = r.child(form, "fragment") orelse {
            self.diagnose(.sjon, self.locate(r, ms), "", "render-pipeline '{s}' enables :alpha-to-coverage-enabled with no (fragment …) — the coverage mask is the fragment's alpha, and there is no fragment stage to produce one", .{name});
            return error.ValidationError;
        };
        var t_it = r.childrenWithHead(frag, "color-target");
        const first = t_it.next() orelse return; // no target: `(head :name color-target :min 1)` says it first
        const fmt_sym = r.symbol(first, "format") orelse "preferred-canvas-format";
        const fmt = values.mapTextureFormat(fmt_sym);
        if (fmt == .invalid) return; // unknown spelling → its own diagnostic; never a false reject
        if (fmt.hasAlpha()) return;
        self.diagnose(.sjon, self.locate(r, first), "", "render-pipeline '{s}' enables :alpha-to-coverage-enabled but color target 0 is :format {s}, which has no alpha channel to derive the coverage mask from", .{ name, fmt_sym });
        return error.ValidationError;
    }

    /// C10 (05 §5) — blending is arithmetic on normalized or floating-point
    /// values, so WebGPU requires a target's format to be BLENDABLE once blend
    /// state is provided, and no uint or sint format is. The pipeline is rejected
    /// outright, so the whole document renders nothing — a picking or id G-buffer
    /// that acquires a `(blend …)` block by copy-paste fails this way.
    ///
    /// Conservative on purpose: only the integer classes are flagged. The 32-bit
    /// float formats are blendable only with the `float32-blendable` feature,
    /// which the runtime requests opportunistically, so rejecting them here would
    /// refuse documents that render on the adapters that have it.
    fn checkBlendableTargets(self: *Emitter, r: *const Reader, frag: NodeIndex, name: []const u8) Error!void {
        var t_it = r.childrenWithHead(frag, "color-target");
        var idx: u8 = 0;
        while (t_it.next()) |t| : (idx += 1) {
            if (r.child(t, "blend") == null) continue;
            const fmt_sym = r.symbol(t, "format") orelse "preferred-canvas-format";
            const class = type_agree.colorTargetFormatClass(fmt_sym) orelse continue;
            if (class == .float) continue;
            self.diagnose(.sjon, self.locate(r, t), "", "render-pipeline '{s}' gives color target {d} a (blend …) but its :format {s} is {s}-class — WebGPU blends only blendable formats, and no integer format is", .{ name, idx, fmt_sym, type_agree.className(class) });
            return error.ValidationError;
        }
    }

    /// Is either stencil face state departing from its spec defaults? WebGPU's
    /// "stencilFront or stencilBack are not the default values" predicate:
    /// `compare` defaults to `always` and all three ops to `keep`. A face form
    /// that spells only defaults is still the default state, so this reads the
    /// values rather than the form's presence.
    fn stencilFaceStated(r: *const Reader, ds: NodeIndex) bool {
        for ([_][]const u8{ "stencil-front", "stencil-back" }) |head| {
            const face = r.child(ds, head) orelse continue;
            if (r.symbol(face, "compare")) |c| if (!std.mem.eql(u8, c, "always")) return true;
            for ([_][]const u8{ "fail-op", "depth-fail-op", "pass-op" }) |op_key| {
                if (r.symbol(face, op_key)) |op| if (!std.mem.eql(u8, op, "keep")) return true;
            }
        }
        return false;
    }

    /// Does either stencil face state a `:depth-fail-op` other than `keep`? That
    /// op consults the depth test, which is one of the two things that make
    /// `depthCompare` required.
    fn stencilReadsDepth(r: *const Reader, ds: NodeIndex) bool {
        for ([_][]const u8{ "stencil-front", "stencil-back" }) |head| {
            const face = r.child(ds, head) orelse continue;
            if (r.symbol(face, "depth-fail-op")) |op| if (!std.mem.eql(u8, op, "keep")) return true;
        }
        return false;
    }

    /// C4 (05 §5) — the whole of WebGPU's "validating GPUDepthStencilState", which
    /// is five rules, not the one the plan's row names:
    ///
    /// 1. `:format` must be a depth-or-stencil format.
    /// 2. A depth write, or a depth compare other than `always`, needs a depth
    ///    aspect.
    /// 3. A non-default stencil face state needs a stencil aspect.
    /// 4. A depth aspect makes `:depth-write-enabled` REQUIRED, and
    ///    `:depth-compare` required too once the pipeline writes depth or a face
    ///    consults it. This is the row's headline: the keys stay optional in the
    ///    schema (a stencil-only pipeline legitimately omits both), so the
    ///    requirement is conditional on a value the schema cannot reach.
    /// 5. Depth bias is computed from a TRIANGLE's depth slope, so all three bias
    ///    fields must be 0 under a point or line topology — a fact split across
    ///    `(primitive …)` and `(depth-stencil …)`.
    ///
    /// Rule 1 is a value set, normally the schema's job, and it is here for a
    /// measured reason: the conformance ratchet models a narrowed enum kind as a
    /// support gap (`KNOWN_UNSUPPORTED`), so a `depth-stencil-format` member-set
    /// would have to declare all ~90 colour formats unsupported to keep the
    /// ledgers at zero. They are not unsupported; they are inapplicable.
    fn checkDepthStencilState(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        const ds = r.child(form, "depth-stencil") orelse return;
        const fmt_sym = r.symbol(ds, "format") orelse return; // schema-required; absent is its diagnostic
        const fmt = values.mapTextureFormat(fmt_sym);
        const has_depth = fmt.hasDepth();
        const has_stencil = fmt.hasStencil();
        const loc = self.locate(r, ds);

        // #1 — a depth-or-stencil format. The sentinels answer false to both and
        // land here too, which is right: neither is a depth/stencil attachment.
        if (!has_depth and !has_stencil) {
            self.diagnose(.sjon, loc, "", "render-pipeline '{s}' declares (depth-stencil :format {s}) — GPUDepthStencilState.format must be a depth or stencil format", .{ name, fmt_sym });
            return error.ValidationError;
        }

        const write = r.boolean(ds, "depth-write-enabled");
        const compare = r.symbol(ds, "depth-compare");

        // #2 — depth use needs a depth aspect.
        if (!has_depth) {
            if (write orelse false) {
                self.diagnose(.sjon, loc, "", "render-pipeline '{s}' sets :depth-write-enabled true on :format {s}, which has no depth aspect", .{ name, fmt_sym });
                return error.ValidationError;
            }
            if (compare) |c| {
                if (!std.mem.eql(u8, c, "always")) {
                    self.diagnose(.sjon, loc, "", "render-pipeline '{s}' sets :depth-compare {s} on :format {s}, which has no depth aspect", .{ name, c, fmt_sym });
                    return error.ValidationError;
                }
            }
        }

        // #3 — stencil face state needs a stencil aspect.
        if (!has_stencil and stencilFaceStated(r, ds)) {
            self.diagnose(.sjon, loc, "", "render-pipeline '{s}' states a stencil face state on :format {s}, which has no stencil aspect", .{ name, fmt_sym });
            return error.ValidationError;
        }

        // #4 — what a depth aspect makes required.
        if (has_depth) {
            const w = write orelse {
                self.diagnose(.sjon, loc, "", "render-pipeline '{s}' declares (depth-stencil :format {s}) without :depth-write-enabled — WebGPU requires it for a depth format and has no default", .{ name, fmt_sym });
                return error.ValidationError;
            };
            if (compare == null and (w or stencilReadsDepth(r, ds))) {
                const why: []const u8 = if (w) "the pipeline writes depth" else "a stencil face's :depth-fail-op consults the depth test";
                self.diagnose(.sjon, loc, "", "render-pipeline '{s}' omits :depth-compare, but {s} — WebGPU requires the comparison and has no default", .{ name, why });
                return error.ValidationError;
            }
        }

        // #5 — depth bias is a triangle's slope, so a point/line topology takes none.
        const topology = if (r.child(form, "primitive")) |prim| r.symbol(prim, "topology") orelse "triangle-list" else "triangle-list";
        if (std.mem.eql(u8, topology, "triangle-list") or std.mem.eql(u8, topology, "triangle-strip")) return;
        for ([_][]const u8{ "depth-bias", "depth-bias-slope-scale", "depth-bias-clamp" }) |bias_key| {
            const bias = (try self.optF64(r, ds, bias_key)) orelse continue;
            if (bias == 0) continue;
            self.diagnose(.sjon, loc, "", "render-pipeline '{s}' sets :{s} {d} under :topology {s} — depth bias is derived from a triangle's depth slope, so WebGPU requires 0 for points and lines", .{ name, bias_key, bias, topology });
            return error.ValidationError;
        }
    }

    /// C17 (05 §5) — anisotropic filtering refines a LINEAR tap, so WebGPU
    /// requires magFilter, minFilter and mipmapFilter to all be `linear` when
    /// `maxAnisotropy > 1`. An absent filter is `nearest`, the IDL's default.
    ///
    /// The trap this closes is recent: pngine used to default the filters to
    /// linear, so a sampler that stated only `:max-anisotropy` came out legal by
    /// accident. spec/09 step D handed the defaults back to the IDL, which turned
    /// the same document into a createSampler error.
    fn checkAnisotropyFilters(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        const aniso = (try self.optU32(r, form, "max-anisotropy")) orelse return;
        if (aniso <= 1) return;
        // `:mipmap-filter` has no schema default (an absent one is not emitted at
        // all), so read all three the same way: absent → WebGPU's `nearest`.
        for ([_][]const u8{ "mag-filter", "min-filter", "mipmap-filter" }) |key| {
            const mode = r.symbol(form, key) orelse "nearest";
            if (std.mem.eql(u8, mode, "linear")) continue;
            self.diagnose(.sjon, self.locate(r, form), "", "sampler '{s}' sets :max-anisotropy {d} but :{s} is {s} — WebGPU allows anisotropy above 1 only when the mag, min and mipmap filters are all linear", .{ name, aniso, key, mode });
            return error.ValidationError;
        }
    }

    fn isFormatSentinel(fmt: values.TextureFormat) bool {
        return fmt == .preferred_canvas_format or fmt == .invalid;
    }

    /// R5a — render-pass ↔ render-pipeline attachment-state agreement (gated on
    /// `validate_shaders`). WebGPU requires draw-time attachment compatibility: the
    /// color formats must match element- AND length-wise, and the depth format must
    /// match in presence and value. A disagreement is a silent black screen on the
    /// loader's device (a beginRenderPass / setPipeline error), never a compile error
    /// today. A self-contained re-walk of the pass form; joins against the
    /// `PipelineMeta` recorded by `emitRenderPipeline` (all pipelines emit before all
    /// passes — see `run()`). Conservative — a bundle-only pass (no `:pipeline`), a
    /// compute pipeline, a zero-target pipeline, a canvas view, an unknown
    /// texture, or a sentinel format all SKIP, never a false reject. Both sides are
    /// SJON, so a disagreement reports the `.sjon` domain. `pass_name` names the pass.
    /// A render pass's attachments gathered for the R5a pipeline-agreement checks:
    /// up to 8 stored color attachments (nodes + view names) plus the total color
    /// count (ALL forms, for the effective-count compare) and the depth attachment.
    /// The `nodes`/`views` tails beyond `stored` are undefined — read `[0..stored]`.
    const PassAttachments = struct {
        nodes: [8]NodeIndex,
        views: [8][]const u8,
        stored: u8,
        count: u16,
        depth: ?NodeIndex,
    };

    /// Gather a render pass's color attachments (author order) + its depth
    /// attachment — a self-contained re-walk (the head filter excludes
    /// timestamp/occlusion/draw children). Stores up to 8 views (the WebGPU max)
    /// and counts ALL color forms, so the effective-count compare sees a surplus
    /// the store dropped. Pure: reads the tree, allocates nothing, diagnoses
    /// nothing. Shared by the pipeline join (R5a) and the bundle join (C19), which
    /// is the point — two walks of the same children could disagree about what an
    /// attachment is.
    fn gatherPassAttachments(r: *const Reader, form: NodeIndex) PassAttachments {
        var atts = PassAttachments{ .nodes = undefined, .views = undefined, .stored = 0, .count = 0, .depth = null };
        var att_it = r.childrenWithHead(form, "color-attachment");
        while (att_it.next()) |c| {
            if (atts.stored < atts.nodes.len) {
                atts.nodes[atts.stored] = c;
                atts.views[atts.stored] = r.symbol(c, "view") orelse "";
                atts.stored += 1;
            }
            atts.count += 1;
        }
        atts.depth = r.child(form, "depth-stencil-attachment");
        std.debug.assert(atts.stored <= atts.count); // post: stored is a prefix of the counted forms
        return atts;
    }

    fn checkRenderPassPipeline(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8) Error!void {
        if (!self.validate_shaders) return;

        // #1 — resolve the pass's pipeline. No `:pipeline` (a bundle-executing pass),
        // an unknown name, or a compute pipeline (no meta recorded) → skip the pass.
        const pname = r.symbol(form, "pipeline") orelse return;
        const pid = self.tables.pipelines.get(pname) orelse return;
        const meta = self.binds.pipeline_meta.get(pid) orelse return;

        const atts = gatherPassAttachments(r, form);

        // The concern checks, in the original #7a → #7b/#7c → #8a/#8b → #9 order;
        // the first disagreement short-circuits (each returns a ValidationError).
        try self.checkAttachmentCount(r, form, pass_name, pname, atts, meta);
        try self.checkAttachmentFormats(r, pass_name, pname, atts, meta);
        try self.checkDepthAttachment(r, form, pass_name, pname, atts, meta);
        try self.checkSampleCounts(r, pass_name, pname, atts, meta);
        try self.checkStripIndexDraw(r, form, pass_name, pname, meta);
    }

    /// C8, second half (05 §5) — an INDEXED draw under a strip topology needs the
    /// pipeline's `:strip-index-format`. WebGPU derives the primitive-restart
    /// value from it, so `drawIndexed` on a strip pipeline that omits it is a
    /// validation error in the browser and an abort natively; the pairing is a
    /// pipeline↔pass fact, which is why it is here and not in the schema.
    ///
    /// Only the pass's own indexed draws are checked. A `:bundles` replay can
    /// also draw indexed, and the bundle records against its own pipeline — that
    /// join is the bundle's, not this pass's.
    fn checkStripIndexDraw(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8, pname: []const u8, meta: PipelineMeta) Error!void {
        if (!isStripTopology(meta.topology) or meta.strip_index_format) return;
        const indexed = r.child(form, "draw-indexed") orelse r.child(form, "draw-indexed-indirect") orelse return;
        self.diagnose(.sjon, self.locate(r, indexed), "", "render-pass '{s}' draws indexed with pipeline '{s}', whose :topology is '{s}' — a strip needs (primitive … :strip-index-format uint16|uint32) so WebGPU knows the primitive-restart value", .{ pass_name, pname, meta.topology });
        return error.ValidationError;
    }

    /// R5a #7a — effective color-attachment count vs the pipeline's declared target
    /// count. N attachments → N; 0 + depth → 0 (depth-only). The `else 1` arm is
    /// the retired implicit-canvas default (overhaul/05 C14, `0f8e759`): a pass with no attachment at all
    /// is refused by `emitRenderPass` before this runs. Skips when the pipeline's
    /// target list is unknown (zero targets; see `PipelineMeta`).
    fn checkAttachmentCount(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8, pname: []const u8, atts: PassAttachments, meta: PipelineMeta) Error!void {
        if (!meta.targets_known) return;
        const effective: u16 = if (atts.count > 0) atts.count else if (atts.depth != null) 0 else 1;
        if (effective != meta.targets_total) {
            // Anchor the SURPLUS attachment when the pass provides more than the
            // pipeline; else the pass form (an under-count has no form to point at).
            const anchor = if (meta.targets_total < atts.stored) atts.nodes[@as(usize, meta.targets_total)] else form;
            self.diagnose(.sjon, self.locate(r, anchor), "", "render-pass '{s}' has {d} color attachment(s) but pipeline '{s}' declares {d} color target(s)", .{ pass_name, effective, pname, meta.targets_total });
            return error.ValidationError;
        }
    }

    /// R5a #7b/#7c — per-slot color format equality (attachment view vs pipeline
    /// target) and resolve-target/view format equality. Skips a canvas view, an
    /// unresolved texture, or a sentinel format on either side.
    fn checkAttachmentFormats(self: *Emitter, r: *const Reader, pass_name: []const u8, pname: []const u8, atts: PassAttachments, meta: PipelineMeta) Error!void {
        // #7b — per-slot color format equality.
        if (meta.targets_known) {
            const n = @min(atts.stored, meta.targets_len);
            var i: u8 = 0;
            while (i < n) : (i += 1) {
                const af = self.attachmentTextureFormat(atts.views[i]) orelse continue;
                if (isFormatSentinel(af.fmt)) continue;
                const target = meta.targets[i];
                if (isFormatSentinel(target.fmt)) continue;
                if (af.fmt != target.fmt) {
                    self.diagnose(.sjon, self.locate(r, atts.nodes[i]), "", "color attachment {d} of render-pass '{s}' writes texture '{s}' with :format '{s}' but pipeline '{s}' declares color target {d} as :format '{s}'", .{ i, pass_name, atts.views[i], af.str, pname, i, target.spelling });
                    return error.ValidationError;
                }
            }
        }

        // #7c — a resolve target's format must equal its attachment view's format
        // (the msaa-quirk file resolves a real texture to the canvas → skipped).
        var i: u8 = 0;
        while (i < atts.stored) : (i += 1) {
            const rt = r.symbol(atts.nodes[i], "resolve-target") orelse continue;
            const rt_af = self.attachmentTextureFormat(rt) orelse continue;
            const view_af = self.attachmentTextureFormat(atts.views[i]) orelse continue;
            if (isFormatSentinel(rt_af.fmt) or isFormatSentinel(view_af.fmt)) continue;
            if (rt_af.fmt != view_af.fmt) {
                self.diagnose(.sjon, self.locate(r, atts.nodes[i]), "", "resolve-target '{s}' (:format '{s}') of render-pass '{s}' must match color attachment {d}'s texture '{s}' :format '{s}'", .{ rt, rt_af.str, pass_name, i, atts.views[i], view_af.str });
                return error.ValidationError;
            }
        }
    }

    /// R5a #8a/#8b — depth attachment presence must agree in BOTH directions, and
    /// (when both present) the depth format must match exactly (depth24plus ≠
    /// depth24plus-stencil8). #8b skips only when the depth texture is
    /// canvas/unresolved/sentinel: `:format` itself is required (spec/09 C.1).
    fn checkDepthAttachment(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8, pname: []const u8, atts: PassAttachments, meta: PipelineMeta) Error!void {
        const pass_has_depth = atts.depth != null;
        if (pass_has_depth != meta.ds_present) {
            if (meta.ds_present) {
                self.diagnose(.sjon, self.locate(r, form), "", "pipeline '{s}' declares a depth-stencil state but render-pass '{s}' has no depth attachment", .{ pname, pass_name });
            } else {
                self.diagnose(.sjon, self.locate(r, atts.depth.?), "", "render-pass '{s}' has a depth attachment but pipeline '{s}' declares no depth-stencil state", .{ pass_name, pname });
            }
            return error.ValidationError;
        }

        if (pass_has_depth and meta.ds_present) {
            {
                const dsf = meta.ds_format.?; // ds_present ⇒ :format was authored
                const dview = r.symbol(atts.depth.?, "view") orelse "";
                if (self.attachmentTextureFormat(dview)) |df| {
                    if (!isFormatSentinel(df.fmt) and !isFormatSentinel(dsf) and df.fmt != dsf) {
                        self.diagnose(.sjon, self.locate(r, atts.depth.?), "", "depth attachment of render-pass '{s}' writes texture '{s}' with :format '{s}' but pipeline '{s}' declares depth-stencil :format '{s}'", .{ pass_name, dview, df.str, pname, meta.ds_spelling });
                        return error.ValidationError;
                    }
                }
            }
        }
    }

    /// R5a #9 — sample-count agreement (color AND depth attachments, following a
    /// texture-view to its source texture). Fires ONLY when a texture's
    /// :sample-count is EXPLICIT and > 1 and disagrees with the pipeline's
    /// (multisample :count …). An omitted/expression count (null) or an explicit 1
    /// is the simple_triangle_msaa quirk pattern (an omitted count reads as 1 while
    /// the pipeline stays 4) → SKIP, never a false reject.
    ///
    /// CRD anchor (plan 09 R7's deferred minor): the render-pass layout is
    /// derived from the attachments' `GPUTexture.sampleCount`
    /// (`../gpuweb/spec/index.bs:12899-12916`) and `setPipeline` requires it to
    /// EQUAL the pipeline's `multisample.count` (`:12886-12889`, compared at
    /// `:13208`). A view cannot change its texture's sample count, so following
    /// the view to the source texture is the complete input.
    fn checkSampleCounts(self: *Emitter, r: *const Reader, pass_name: []const u8, pname: []const u8, atts: PassAttachments, meta: PipelineMeta) Error!void {
        const pipe_ms: u32 = meta.ms_count orelse 1;
        var i: u8 = 0;
        while (i < atts.stored) : (i += 1) {
            const info = self.attachmentInfo(atts.views[i]) orelse continue;
            const sc = info.meta.sample_count orelse continue;
            if (sc > 1 and sc != pipe_ms) {
                if (info.kind == .view) {
                    self.diagnose(.sjon, self.locate(r, atts.nodes[i]), "", "color attachment {d} of render-pass '{s}' uses texture-view '{s}' (texture '{s}') with :sample-count {d} but pipeline '{s}' has sample count {d}", .{ i, pass_name, atts.views[i], info.texture_name, sc, pname, pipe_ms });
                } else {
                    self.diagnose(.sjon, self.locate(r, atts.nodes[i]), "", "color attachment {d} of render-pass '{s}' writes texture '{s}' with :sample-count {d} but pipeline '{s}' has sample count {d}", .{ i, pass_name, atts.views[i], sc, pname, pipe_ms });
                }
                return error.ValidationError;
            }
        }
        if (atts.depth) |da| {
            const dview = r.symbol(da, "view") orelse "";
            if (self.attachmentInfo(dview)) |info| {
                if (info.meta.sample_count) |sc| {
                    if (sc > 1 and sc != pipe_ms) {
                        if (info.kind == .view) {
                            self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' uses texture-view '{s}' (texture '{s}') with :sample-count {d} but pipeline '{s}' has sample count {d}", .{ pass_name, dview, info.texture_name, sc, pname, pipe_ms });
                        } else {
                            self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' writes texture '{s}' with :sample-count {d} but pipeline '{s}' has sample count {d}", .{ pass_name, dview, sc, pname, pipe_ms });
                        }
                        return error.ValidationError;
                    }
                }
            }
        }
    }

    /// Plan 09's normalized attachment reference: the three things a pass target
    /// can name. `wire` is the ONE encoding `begin_render_pass_views` carries —
    /// a tagged view id, a bare texture id, or the canvas sentinel — and only
    /// 0x81 interprets the tag. Canvas is refused in depth by the schema's
    /// depth-authoring union and again by `gatherDepthAttachment`.
    const AttachmentTarget = union(enum) {
        canvas,
        texture: u16,
        view: u16,

        fn wire(self: AttachmentTarget) u16 {
            return switch (self) {
                .canvas => opcodes.ATTACHMENT_CANVAS,
                .texture => |id| id,
                .view => |id| opcodes.tagAttachmentViewId(id),
            };
        }
    };

    /// Which slot of the pass an attachment occupies. The view's format/aspect
    /// rules differ per position, so it is named once rather than repeated as
    /// three anonymous enums (which Zig would treat as distinct types).
    const AttachmentPosition = enum { colour, resolve, depth };

    /// One gathered `(color-attachment …)`: the normalized target (and optional
    /// resolve target, per attachment — only the new record carries that many),
    /// its ops/clear, and the authored names/nodes diagnostics need.
    const GatheredColorAttachment = struct {
        target: AttachmentTarget,
        resolve: ?AttachmentTarget,
        load_op: LoadOp,
        store_op: StoreOp,
        clear_r_bits: u32,
        clear_g_bits: u32,
        clear_b_bits: u32,
        clear_a_bits: u32,
        /// The authored `:view` / `:resolve-target` symbols ("" when absent).
        view_name: []const u8,
        resolve_name: []const u8,
        /// The `(color-attachment …)` form, for located refusals.
        node: NodeIndex,
    };

    /// The gathered `(color-attachment …)` records of a render pass. The `atts`
    /// tail beyond `count` is undefined — read `[0..count]`.
    const GatheredColorAttachments = struct {
        atts: [MAX_COLOR_ATTACHMENTS]GatheredColorAttachment,
        count: usize,

        /// Plan 09's ONE selection rule: any colour or resolve target naming an
        /// explicit texture-view selects 0x81 for the whole pass. The caller ORs
        /// in the depth target, which reuses this decision.
        fn usesViews(self: GatheredColorAttachments) bool {
            for (self.atts[0..self.count]) |a| {
                if (a.target == .view) return true;
                if (a.resolve) |r| if (r == .view) return true;
            }
            return false;
        }
    };

    /// A gathered `(depth-stencil-attachment …)`.
    const GatheredDepthAttachment = struct {
        target: AttachmentTarget,
        view_name: []const u8,
        node: NodeIndex,
    };

    /// Normalize one authored attachment symbol. The canvas is a sentinel; a
    /// declared texture keeps its id; a declared texture-view keeps its own id
    /// in its own space. An unresolved name is an ERROR — never the retired
    /// `orelse CANVAS_TEXTURE_ID` fallback (invariant 1 of plan 09: a wrong-kind
    /// reference must not silently render into the canvas).
    fn resolveAttachmentTarget(self: *Emitter, r: *const Reader, node: NodeIndex, name: []const u8) Error!AttachmentTarget {
        if (std.mem.eql(u8, name, "context-current-texture")) return .canvas;
        if (self.tables.textures.get(name)) |id| return .{ .texture = id };
        if (self.tables.texture_views.get(name)) |id| {
            if (id > opcodes.ATTACHMENT_VIEW_MAX) {
                self.diagnose(.sjon, self.locate(r, node), "", "texture-view '{s}' has id {d}, which does not fit the tagged attachment-target encoding (view ids are at most {d}; textured and view ids share the u16 space with the canvas and none sentinels)", .{ name, id, opcodes.ATTACHMENT_VIEW_MAX });
                return error.ValidationError;
            }
            return .{ .view = id };
        }
        return self.unresolvedRef(r, node, "texture or texture-view", name);
    }

    /// Gather the pass's `depth-stencil-attachment` (at most one, schema-enforced)
    /// as a normalized target. The canvas is refused here as well as by the
    /// schema's depth union, because an emitter fallback is exactly the silent
    /// substitution the plan forbids.
    fn gatherDepthAttachment(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8) Error!?GatheredDepthAttachment {
        const da = r.child(form, "depth-stencil-attachment") orelse return null;
        const name = try self.requiredSymbol(r, da, "view");
        if (std.mem.eql(u8, name, "context-current-texture")) {
            self.diagnose(.sjon, self.locate(r, r.authorNode(da, "view") orelse da), "", "the depth/stencil attachment of render-pass '{s}' names context-current-texture — a depth attachment is a declared (texture …) or (texture-view …), never the canvas", .{pass_name});
            return error.ValidationError;
        }
        return .{ .target = try self.resolveAttachmentTarget(r, da, name), .view_name = name, .node = da };
    }

    /// Gather a render-pass's `(color-attachment …)` sub-forms in author order
    /// (capped at the WebGPU max of 8), resolving each target, per-attachment
    /// resolve, load/store op, and clear value. Emission-prep — writes no
    /// opcodes, but errors: a clear-value element may be an expression, and a
    /// malformed one is an emit error.
    fn gatherColorAttachments(self: *Emitter, r: *const Reader, form: NodeIndex) Error!GatheredColorAttachments {
        var atts: [MAX_COLOR_ATTACHMENTS]GatheredColorAttachment = undefined;
        var att_count: usize = 0;
        var att_it = r.childrenWithHead(form, "color-attachment");
        while (att_it.next()) |c| {
            // Over-cap is a reject, not a truncation. `break` here silently
            // dropped every attachment past the 8th: the pass rendered without
            // them, `checkAttachmentCount` compared the TRUNCATED count against
            // the pipeline's targets and saw no disagreement, and the author got
            // a wrong image with a zero exit code. Same shape as `allocPassId`'s
            // browser pass cap and `checkDescListFits`' one-byte count.
            if (att_count >= atts.len) {
                self.diagnose(.sjon, self.locate(r, form), "", "render pass declares more than {d} (color-attachment …) sub-forms, which is WebGPU's maxColorAttachments and the width of the MRT opcode — the extra attachments cannot be encoded", .{MAX_COLOR_ATTACHMENTS});
                return error.ValidationError;
            }
            const view_name = try self.requiredSymbol(r, c, "view");
            var att = GatheredColorAttachment{
                .target = try self.resolveAttachmentTarget(r, c, view_name),
                .resolve = null,
                .load_op = .clear,
                .store_op = .store,
                .clear_r_bits = 0,
                .clear_g_bits = 0,
                .clear_b_bits = 0,
                .clear_a_bits = 0,
                .view_name = view_name,
                .resolve_name = "",
                .node = c,
            };
            // Both are REQUIRED (spec/09 step D), so the validator has already
            // rejected their absence — `orelse return error.EmitError` here rather
            // than a silent fall-back to the struct's initialiser, which is what
            // used to encode the clear/store opinion.
            const lo = try self.requiredSymbol(r, c, "load-op");
            att.load_op = if (std.mem.eql(u8, lo, "load")) .load else .clear;
            const so = try self.requiredSymbol(r, c, "store-op");
            att.store_op = if (std.mem.eql(u8, so, "discard")) .discard else .store;
            // GPUColor channels are doubles and the wire carries f32 — no
            // quantization and no [0,1] clamp. Both used to happen here:
            // `floatToU8` rounded to 1/255 AND clamped, so `[2.0 0 0 1]` on an
            // rgba16float target — legal WebGPU, and the reason HDR clears exist
            // — arrived as pure red. (spec/09 step D)
            if (r.vectorNodes(c, "clear-value")) |cv| {
                if (cv.len > 0) att.clear_r_bits = floatBits(try self.elemF64(r, cv[0], 0));
                if (cv.len > 1) att.clear_g_bits = floatBits(try self.elemF64(r, cv[1], 0));
                if (cv.len > 2) att.clear_b_bits = floatBits(try self.elemF64(r, cv[2], 0));
                if (cv.len > 3) att.clear_a_bits = floatBits(try self.elemF64(r, cv[3], 0));
            }
            // Plan 09 gathers the resolve target PER attachment. The legacy
            // begin-pass opcodes keep the single-attachment field; the new
            // record carries every attachment's own resolve, so this model is
            // not narrower than either wire shape.
            if (r.symbol(c, "resolve-target")) |rt| {
                att.resolve_name = rt;
                att.resolve = try self.resolveAttachmentTarget(r, c, rt);
            }
            atts[att_count] = att;
            att_count += 1;
        }
        std.debug.assert(att_count <= atts.len); // post: the reject above holds
        return .{ .atts = atts, .count = att_count };
    }

    /// Is this a format WebGPU's colour-target table renders into? The schema's
    /// `color-target-format` member set, including the feature-gated members the
    /// runtime requests the device feature for. Compressed formats are
    /// copy/upload-only; the depth/stencil family is the depth position's.
    fn isColorRenderableFormat(fmt: values.TextureFormat) bool {
        return switch (fmt) {
            .preferred_canvas_format,
            .bgra8unorm,
            .rgba8unorm,
            .rgba16float,
            .r32uint,
            .r8unorm,
            .r8uint,
            .r8sint,
            .rg8unorm,
            .rg8uint,
            .rg8sint,
            .rgba8unorm_srgb,
            .rgba8uint,
            .rgba8sint,
            .r16uint,
            .r16sint,
            .r16float,
            .rg16uint,
            .rg16sint,
            .rg16float,
            .r32sint,
            .r32float,
            .rg32uint,
            .rg32sint,
            .rg32float,
            .rgba16uint,
            .rgba16sint,
            .rgba32uint,
            .rgba32sint,
            .rgba32float,
            .rgb10a2uint,
            .rgb10a2unorm,
            .r8snorm,
            .rg8snorm,
            .rgba8snorm,
            .rg11b10ufloat,
            .bgra8unorm_srgb,
            .r16unorm,
            .r16snorm,
            .rg16unorm,
            .rg16snorm,
            .rgba16unorm,
            .rgba16snorm,
            => true,
            else => false,
        };
    }

    fn textureDimensionName(dim: texture_layout.Dimension) []const u8 {
        return switch (dim) {
            .d1 => "1d",
            .d2 => "2d",
            .d3 => "3d",
        };
    }

    /// The view's resolved dimension, applying WebGPU's descriptor default: the
    /// texture's dimension, except a 2d texture with more than one array layer
    /// defaults to `2d-array`.
    fn effectiveViewDimension(vm: ViewMeta, dim: texture_layout.Dimension, layers: u32) u8 {
        if (vm.dimension) |d| return d;
        return switch (dim) {
            .d1 => 0,
            .d3 => 5,
            .d2 => if (layers > 1) 2 else 1,
        };
    }

    /// The view's resolved mip count (default: every level from the base).
    fn effectiveViewMipCount(vm: ViewMeta, texture_mips: u32) u32 {
        if (vm.base_mip_level >= texture_mips) return 0;
        return vm.mip_level_count orelse (texture_mips - vm.base_mip_level);
    }

    /// The view's resolved array layer count (default: 1 for 1d/2d/3d/cube, every
    /// remaining layer for 2d-array/cube-array).
    fn effectiveViewLayerCount(vm: ViewMeta, view_dimension: u8, texture_layers: u32) u32 {
        if (vm.array_layer_count) |c| return c;
        return switch (view_dimension) {
            0, 1, 5 => 1, // 1d, 2d, 3d
            3 => 6, // cube
            else => if (vm.base_array_layer >= texture_layers) 0 else texture_layers - vm.base_array_layer,
        };
    }

    /// True when a view's `count` selected items starting at `base` run past
    /// `limit`. Subtraction, never `base + count > limit`: both numbers are u32
    /// the document owns (a view's `:base-mip-level` / `:mip-level-count`, or
    /// the array-layer pair), and a mutated count of `4294967295` made the
    /// ADDITION overflow before the range could be refused (mutation sweep,
    /// seed 0x52f56f48). `base >= limit` is the out-of-bounds refusal the
    /// callers already report, and it also keeps the subtraction in range.
    fn selectionExceeds(base: u32, count: u32, limit: u32) bool {
        return base >= limit or count > limit - base;
    }

    /// Does a target's source texture carry `render-attachment`? The canvas is
    /// exempt (the runtime configures its usage).
    fn checkAttachmentUsage(self: *Emitter, r: *const Reader, anchor: NodeIndex, pass_name: []const u8, position: []const u8, info: AttachmentInfo) Error!void {
        if (info.meta.usage.render_attachment) return;
        self.diagnose(.sjon, self.locate(r, anchor), "", "the {s} target '{s}' of render-pass '{s}' has no render-attachment usage — add render-attachment to texture '{s}': usage is fixed at creation, and a render pass needs render-attachment", .{ position, info.name, pass_name, info.texture_name });
        return error.ValidationError;
    }

    /// A render attachment's extent at the mip it selects: the physical size of
    /// that mip (`max(1, base >> level)`), which is WebGPU's "compute render
    /// extent". Null when the texture's extent is runtime-resolved (canvas /
    /// image bitmap): comparing an invented size is worse than skipping.
    const RenderExtent = struct { width: u32, height: u32 };
    fn attachmentRenderExtent(info: AttachmentInfo) ?RenderExtent {
        const d = info.meta.descriptor orelse return null;
        const level: u32 = if (info.view) |vm| vm.base_mip_level else 0;
        const shrink = struct {
            fn at(v: u32, lvl: u32) u32 {
                if (lvl >= 32) return 1;
                return @max(1, v >> @intCast(lvl));
            }
        }.at;
        return .{ .width = shrink(d.size.width, level), .height = shrink(d.size.height, level) };
    }

    /// Plan 09's shape rules for an explicit attachment view: a renderable 2d
    /// view of exactly one mip and one array layer, with an aspect the position
    /// can serve and a format the position can render. Every anchored refusal
    /// names the view AND its source texture — the fix can live in either form.
    fn checkAttachmentViewShape(self: *Emitter, r: *const Reader, anchor: NodeIndex, pass_name: []const u8, info: AttachmentInfo, position: AttachmentPosition) Error!void {
        const vm = info.view orelse return;
        const loc = self.locate(r, anchor);
        const pos_name: []const u8 = switch (position) {
            .colour => "colour",
            .resolve => "resolve",
            .depth => "depth",
        };

        // Dimension first: a 3d view is the plan's named `depthSlice` gap, and
        // its own message is clearer than the source-dimension one. A render
        // pass rasterizes a 2d surface, so only a 2d/2d-array view of a 2d
        // texture is an attachment.
        const src_dim: texture_layout.Dimension = if (info.meta.descriptor) |d| d.dimension else info.meta.dynamic.?.dimension;
        const src_layers: u32 = if (info.meta.descriptor) |d| d.size.depth_or_array_layers else info.meta.dynamic.?.layers;
        const src_mips: u32 = if (info.meta.descriptor) |d| d.mip_level_count else info.meta.dynamic.?.mip_level_count;
        const view_dim = effectiveViewDimension(vm, src_dim, src_layers);
        if (view_dim == 5) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' is :dimension 3d — a 3d colour attachment needs GPURenderPassColorAttachment.depthSlice, which PNGine does not model; select a 2d or 2d-array view (a depthSlice key must be designed separately)", .{info.name});
            return error.ValidationError;
        }
        if (view_dim != 1 and view_dim != 2) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' is :dimension {s}, but a render-pass attachment view must be 2d or 2d-array", .{ info.name, values.viewDimensionString(@as(u32, view_dim)) });
            return error.ValidationError;
        }
        if (src_dim != .d2) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' views a {s} texture '{s}', so it cannot be a {s} target of render-pass '{s}' — a render-pass attachment view must view a 2d texture", .{ info.name, textureDimensionName(src_dim), info.texture_name, pos_name, pass_name });
            return error.ValidationError;
        }

        // Mip range: in bounds, then exactly one mip.
        const mip_count = effectiveViewMipCount(vm, src_mips);
        if (selectionExceeds(vm.base_mip_level, mip_count, src_mips)) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' selects {d} mip level(s) from base level {d}, but texture '{s}' has {d} — lower :base-mip-level or :mip-level-count", .{ info.name, mip_count, vm.base_mip_level, info.texture_name, src_mips });
            return error.ValidationError;
        }
        if (mip_count != 1) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' selects {d} mip levels, but a render-pass attachment selects exactly one mip level — set :mip-level-count 1", .{ info.name, mip_count });
            return error.ValidationError;
        }

        // Layer range: in bounds, then exactly one layer.
        const layer_count = effectiveViewLayerCount(vm, view_dim, src_layers);
        if (selectionExceeds(vm.base_array_layer, layer_count, src_layers)) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' selects {d} array layer(s) from base layer {d}, but texture '{s}' has {d} — lower :base-array-layer or :array-layer-count", .{ info.name, layer_count, vm.base_array_layer, info.texture_name, src_layers });
            return error.ValidationError;
        }
        if (layer_count != 1) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' selects {d} array layers, but a render-pass attachment selects exactly one array layer — set :array-layer-count 1", .{ info.name, layer_count });
            return error.ValidationError;
        }

        // The aspect must exist in the source format, and a colour/resolve
        // attachment sees ALL aspects (a depth-only or stencil-only view's
        // format is not a colour format).
        if (vm.aspect == 1 and !info.meta.format.hasStencil()) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' exposes :aspect stencil-only, but texture '{s}' is :format '{s}', which has no stencil aspect", .{ info.name, info.texture_name, info.meta.format_str });
            return error.ValidationError;
        }
        if (vm.aspect == 2 and !info.meta.format.hasDepth()) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' exposes :aspect depth-only, but texture '{s}' is :format '{s}', which has no depth aspect", .{ info.name, info.texture_name, info.meta.format_str });
            return error.ValidationError;
        }
        if ((position == .colour or position == .resolve) and vm.aspect != 0) {
            self.diagnose(.sjon, loc, "", "texture-view '{s}' exposes :aspect {s}, but a {s} attachment view must expose all aspects", .{ info.name, if (vm.aspect == 1) "stencil-only" else "depth-only", pos_name });
            return error.ValidationError;
        }

        // Format class. The depth side's depth-or-stencil rule already ran in
        // `checkDepthAttachmentAspects`; the colour/resolve side needs the
        // renderable table here (a view can override the texture's format).
        if (position == .colour or position == .resolve) {
            if (!isColorRenderableFormat(info.format)) {
                self.diagnose(.sjon, loc, "", "texture-view '{s}' has effective :format '{s}', which is not colour-renderable — a {s} attachment takes a colour-renderable format", .{ info.name, info.format_str, pos_name });
                return error.ValidationError;
            }
        }
    }

    /// Plan 09's one selection rule, plus the refusals only the new record can
    /// see: a pass with any view target is validated as a whole before the
    /// emitter writes a byte. Legacy passes (no view anywhere) return here
    /// untouched, which is what keeps their bytes identical.
    fn checkAttachmentViews(self: *Emitter, r: *const Reader, pass_name: []const u8, cols: GatheredColorAttachments, depth: ?GatheredDepthAttachment) Error!void {
        const depth_is_view = if (depth) |d| d.target == .view else false;
        if (!cols.usesViews() and !depth_is_view) return;

        // No pooled target can ride a 0x81 pass: the record carries one id per
        // target and has no pool-member operand, so a base/active member guess
        // would render into a different instance than the author selected.
        for (cols.atts[0..cols.count]) |a| {
            try self.checkTargetNotPooled(r, a.node, pass_name, a.target, a.view_name, "color target");
            if (a.resolve) |rt| try self.checkTargetNotPooled(r, a.node, pass_name, rt, a.resolve_name, "resolve target");
        }
        if (depth) |d| try self.checkTargetNotPooled(r, d.node, pass_name, d.target, d.view_name, "depth target");

        for (cols.atts[0..cols.count], 0..) |a, i| {
            const colour_anchor = r.authorNode(a.node, "view") orelse a.node;
            try self.checkAttachmentTarget(r, pass_name, a.target, a.view_name, colour_anchor, .colour);
            if (a.resolve) |rt| {
                const resolve_anchor = r.authorNode(a.node, "resolve-target") orelse a.node;
                try self.checkAttachmentTarget(r, pass_name, rt, a.resolve_name, resolve_anchor, .resolve);
                try self.checkResolvePair(r, pass_name, a, i);
            }
        }
        if (depth) |d| try self.checkAttachmentTarget(r, pass_name, d.target, d.view_name, r.authorNode(d.node, "view") orelse d.node, .depth);
    }

    /// A view target's source must be attachable; a bare texture in a 0x81 pass
    /// reaches the GPU through the same record, so it takes the usage/format
    /// checks too (its shape is the legacy default view, unchanged).
    fn checkAttachmentTarget(self: *Emitter, r: *const Reader, pass_name: []const u8, target: AttachmentTarget, name: []const u8, anchor: NodeIndex, position: AttachmentPosition) Error!void {
        _ = target;
        const info = self.attachmentInfo(name) orelse return; // canvas/unresolved: the legacy checks already skip
        const pos_name: []const u8 = switch (position) {
            .colour => "colour",
            .resolve => "resolve",
            .depth => "depth",
        };
        try self.checkAttachmentUsage(r, anchor, pass_name, pos_name, info);
        if (info.view != null) {
            try self.checkAttachmentViewShape(r, anchor, pass_name, info, position);
        } else if (position == .colour or position == .resolve) {
            if (!isColorRenderableFormat(info.format)) {
                self.diagnose(.sjon, self.locate(r, anchor), "", "texture '{s}' has :format '{s}', which is not colour-renderable — a {s} attachment takes a colour-renderable format", .{ info.name, info.format_str, pos_name });
                return error.ValidationError;
            }
        }
    }

    /// WebGPU's resolve rules (CRD `GPURenderPassColorAttachment Valid Usage`,
    /// `../gpuweb/spec/index.bs:12625-12640`): a resolve target means the colour
    /// attachment is multisampled, and the resolve target itself is single-sample.
    /// The format/extent equality is the existing R5a #7c join, now view-aware.
    fn checkResolvePair(self: *Emitter, r: *const Reader, pass_name: []const u8, att: GatheredColorAttachment, attachment_index: usize) Error!void {
        const resolve_anchor = r.authorNode(att.node, "resolve-target") orelse att.node;
        const colour_samples: u32 = blk: {
            if (att.target == .canvas) break :blk 1;
            const info = self.attachmentInfo(att.view_name) orelse break :blk 1;
            break :blk effectiveSampleCount(info.meta);
        };
        if (colour_samples <= 1) {
            const kind: []const u8 = if (att.target == .view) "texture-view" else "texture";
            self.diagnose(.sjon, self.locate(r, resolve_anchor), "", "color attachment of render-pass '{s}' names a resolve target, but its {s} '{s}' has sample count {d} — a resolve target requires a multisampled attachment", .{ pass_name, kind, att.view_name, colour_samples });
            return error.ValidationError;
        }
        const rt = att.resolve orelse return;
        if (rt == .canvas) return; // the canvas is single-sample by definition
        const info = self.attachmentInfo(att.resolve_name) orelse return;
        const rs = effectiveSampleCount(info.meta);
        if (rs != 1) {
            self.diagnose(.sjon, self.locate(r, resolve_anchor), "", "resolve-target '{s}' of render-pass '{s}' has sample count {d} — a resolve target has sample count 1", .{ att.resolve_name, pass_name, rs });
            return error.ValidationError;
        }

        // The two render extents must match (CRD `GPURenderPassColorAttachment
        // Valid Usage`, `../gpuweb/spec/index.bs:12631-12636`). Both sides are
        // statically known here unless one is the canvas or an image-sized
        // texture; a view compares at ITS selected mip.
        const colour_info = self.attachmentInfo(att.view_name) orelse return;
        const colour_ext = attachmentRenderExtent(colour_info) orelse return;
        const resolve_ext = attachmentRenderExtent(info) orelse return;
        if (colour_ext.width != resolve_ext.width or colour_ext.height != resolve_ext.height) {
            self.diagnose(.sjon, self.locate(r, resolve_anchor), "", "color attachment {d} of render-pass '{s}' renders at {d}x{d} but resolve-target '{s}' renders at {d}x{d} — a resolve target must match the attachment's render extent", .{ attachment_index, pass_name, colour_ext.width, colour_ext.height, att.resolve_name, resolve_ext.width, resolve_ext.height });
            return error.ValidationError;
        }
    }

    /// Refuse a pooled texture (or a view into one) on the 0x81 path. The legacy
    /// single-pool feedback pass never reaches here (no view target).
    fn checkTargetNotPooled(self: *Emitter, r: *const Reader, node: NodeIndex, pass_name: []const u8, target: AttachmentTarget, name: []const u8, position: []const u8) Error!void {
        switch (target) {
            .canvas => {},
            .texture => {
                if (self.tables.textures.pool(name) != null) {
                    self.diagnose(.sjon, self.locate(r, node), "", "pooled texture '{s}' is a {s} of render-pass '{s}', which emits the attachment-view record — that record has no pool-member operand; declare a non-pooled texture or a view over one", .{ name, position, pass_name });
                    return error.ValidationError;
                }
            },
            .view => {
                const info = self.attachmentInfo(name) orelse return;
                if (self.tables.textures.pool(info.texture_name) != null) {
                    self.diagnose(.sjon, self.locate(r, node), "", "texture-view '{s}' is a view into pooled texture '{s}', which an attachment-view pass cannot select — no operand chooses a pool member; declare a non-pooled texture", .{ name, info.texture_name });
                    return error.ValidationError;
                }
            },
        }
    }

    /// Emit the begin-render-pass opcode for the gathered color attachments +
    /// depth. Plan 09's split:
    ///
    ///   - ANY view target (colour, resolve or depth) → `begin_render_pass_views`
    ///     (0x81), every target tagged/encoded in the one new record;
    ///   - otherwise the legacy selection is byte-for-byte untouched: a single
    ///     pooled view → begin_render_pass_pool; >1 → MRT; else the single/
    ///     zero-attachment path (0 color + depth ⇒ a depth-only pass at
    ///     NO_TEXTURE_ID, else the canvas). Mirrors legacy passes.zig:172-175.
    fn beginPassForAttachments(self: *Emitter, cols: GatheredColorAttachments, depth: ?GatheredDepthAttachment) Error!void {
        const em = self.builder.getEmitter();
        const depth_is_view = if (depth) |d| d.target == .view else false;

        if (cols.usesViews() or depth_is_view) {
            var atts: [MAX_COLOR_ATTACHMENTS]ViewColorAttachment = undefined;
            for (cols.atts[0..cols.count], 0..) |a, i| {
                atts[i] = .{
                    .target = a.target.wire(),
                    .load_op = a.load_op,
                    .store_op = a.store_op,
                    .clear_r_bits = a.clear_r_bits,
                    .clear_g_bits = a.clear_g_bits,
                    .clear_b_bits = a.clear_b_bits,
                    .clear_a_bits = a.clear_a_bits,
                    .resolve_target = if (a.resolve) |rt| rt.wire() else opcodes.ATTACHMENT_NONE,
                };
            }
            const depth_target = if (depth) |d| d.target.wire() else opcodes.ATTACHMENT_NONE;
            em.beginRenderPassViews(self.gpa, atts[0..cols.count], depth_target) catch return error.OutOfMemory;
            return;
        }

        const depth_texture_id: u16 = if (depth) |d| switch (d.target) {
            .canvas => values.NO_TEXTURE_ID, // refused before emission
            .texture => |id| id,
            .view => unreachable, // uses_views decision above
        } else values.NO_TEXTURE_ID;

        // A single color attachment whose view names a pooled texture is a feedback
        // ping-pong target → begin_render_pass_pool(base, size, 0): the render-time
        // analog of the pool bind groups (the dispatcher resolves the actual target
        // per frame, just like setBindGroupPool). Mirrors legacy beginRenderPassPool.
        const pool_target: ?PoolInfo = if (cols.count == 1) blk: {
            const a0 = cols.atts[0];
            if (a0.target != .texture) break :blk null;
            break :blk self.tables.textures.pool(a0.view_name);
        } else null;

        if (pool_target) |tp| {
            const a0 = cols.atts[0];
            em.beginRenderPassPool(self.gpa, tp.base, tp.size, 0, a0.load_op, a0.store_op, depth_texture_id, a0.clear_r_bits, a0.clear_g_bits, a0.clear_b_bits, a0.clear_a_bits) catch return error.OutOfMemory;
        } else if (cols.count > 1) {
            var legacy: [MAX_COLOR_ATTACHMENTS]ColorAttachment = undefined;
            for (cols.atts[0..cols.count], 0..) |a, i| legacy[i] = legacyColorAttachment(a);
            em.beginRenderPassMRT(self.gpa, legacy[0..cols.count], depth_texture_id) catch return error.OutOfMemory;
        } else {
            // Zero color attachments: a depth attachment present makes this a
            // depth-only pass (no color target → 0xFFFF, e.g. a shadow-map / depth
            // pre-pass); otherwise default to the canvas (the pre-MRT fullscreen-
            // pass behavior every existing fixture relies on).
            const zero_att_color = if (depth_texture_id != values.NO_TEXTURE_ID)
                values.NO_TEXTURE_ID
            else
                values.CANVAS_TEXTURE_ID;
            const a0 = if (cols.count == 1) legacyColorAttachment(cols.atts[0]) else ColorAttachment{
                .texture_id = zero_att_color,
                .load_op = .clear,
                .store_op = .store,
                .clear_r_bits = 0,
                .clear_g_bits = 0,
                .clear_b_bits = 0,
                .clear_a_bits = 0,
            };
            const legacy_resolve: u16 = blk: {
                if (cols.count != 1) break :blk values.NO_TEXTURE_ID;
                const rt = cols.atts[0].resolve orelse break :blk values.NO_TEXTURE_ID;
                break :blk switch (rt) {
                    .canvas => values.CANVAS_TEXTURE_ID,
                    .texture => |id| id,
                    .view => unreachable, // uses_views decision above
                };
            };
            em.beginRenderPass(self.gpa, a0.texture_id, a0.load_op, a0.store_op, depth_texture_id, a0.clear_r_bits, a0.clear_g_bits, a0.clear_b_bits, a0.clear_a_bits, legacy_resolve) catch return error.OutOfMemory;
        }
    }

    /// A gathered target in the legacy color-attachment shape. Only called on the
    /// legacy branch, where a view target cannot occur (the decision above).
    fn legacyColorAttachment(a: GatheredColorAttachment) ColorAttachment {
        const texture_id: u16 = switch (a.target) {
            .canvas => values.CANVAS_TEXTURE_ID,
            .texture => |id| id,
            .view => unreachable, // uses_views decision
        };
        return .{
            .texture_id = texture_id,
            .load_op = a.load_op,
            .store_op = a.store_op,
            .clear_r_bits = a.clear_r_bits,
            .clear_g_bits = a.clear_g_bits,
            .clear_b_bits = a.clear_b_bits,
            .clear_a_bits = a.clear_a_bits,
        };
    }

    /// Read `:pool` off `form` and reserve that many sequential ids under `name`,
    /// refusing a pool the wire cannot encode and an id space that would wrap.
    ///
    /// `:pool` is a `pool-size` (`:min 1 :max 255`), so a LITERAL out of range is
    /// already a schema reject with its own squiggle. This is the other half:
    /// the schema's repr check covers literals only, so `:pool (* 100 3)` — an
    /// expression — arrives here unchecked, and used to reach `@intCast(u8)`.
    /// That panics the CLI and, in the ReleaseSmall wasm compiler where the
    /// safety check is compiled out, silently truncates: `:pool 300` would build
    /// a 44-instance pool and every ping-pong index would then address the wrong
    /// resource.
    ///
    /// The expression itself is fine — it is the count it evaluates to that has
    /// to fit. This used to refuse the whole spelling ("a pool count must be a
    /// literal"), because the read was the literal-only `u32Of` and an expression came back null,
    /// which the `orelse 1` then turned into a one-instance pool. The read
    /// evaluates now, so the range check below is the only guard needed and
    /// `:pool (* COPIES 3)` is rejected for the reason its author cares about.
    fn reservePool(self: *Emitter, r: *const Reader, form: NodeIndex, comptime space: limits.IdSpace, name: []const u8) Error!struct { base: u16, size: u8 } {
        const pool_size = try self.poolSizeOf(r, form, name);
        try self.checkIdsFit(r, form, space, name, pool_size);
        const table = self.tableOf(space);
        return .{ .base = try table.reserve(self.gpa, name, pool_size), .size = pool_size };
    }

    /// The form's `:pool` count — 1 when absent — validated against the wire's
    /// byte-sized pool index. Split from `reservePool` so a layout-less bind
    /// group can validate the count once and reserve it per instance.
    fn poolSizeOf(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!u8 {
        std.debug.assert(name.len > 0);
        const requested = (try self.optU32(r, form, "pool")) orelse 1;
        if (requested < 1 or requested > MAX_POOL_SIZE) {
            self.diagnose(.sjon, self.locate(r, form), "", "'{s}' declares :pool {d}, but a pool holds at most {d} instances (the pool index is a byte everywhere the wire encodes it)", .{ name, requested, MAX_POOL_SIZE });
            return error.ValidationError;
        }
        std.debug.assert(requested <= MAX_POOL_SIZE);
        return @intCast(requested);
    }

    // Every `IdTable(u16)` in `Tables` is a declared `IdSpace`, and every
    // `IdSpace` is one of those tables — the two directions of the same gate.
    //
    // `tableOf`'s switch closes one of them (a new `IdSpace` with no table is a
    // compile error). This closes the one that actually happens: a new resource
    // kind arrives as a new registry field, and without this it would simply
    // have no budget, no cap check and no diagnostic — the exact state four id
    // spaces were in before r3-03, silently, for two releases.
    comptime {
        for (@typeInfo(Tables).@"struct".field_names, @typeInfo(Tables).@"struct".field_types) |field_name, field_type| {
            if (field_type != IdTable(u16)) continue;
            if (!@hasField(limits.IdSpace, field_name)) @compileError(
                "Emitter.Tables." ++ field_name ++ " is an id registry with no `IdSpace` in " ++
                    "bytecode/resource_limits.zig — declare its budget there, so the walk " ++
                    "refuses an over-cap document at its source line instead of at render",
            );
        }
        for (@typeInfo(limits.IdSpace).@"enum".field_names) |field_name| {
            if (!@hasField(Tables, field_name)) @compileError(
                "resource_limits.IdSpace." ++ field_name ++ " names no `Tables` registry — " ++
                    "either the emitter lost a table or the id space is not the compiler's to cap",
            );
        }
    }

    /// The registry `space` names.
    ///
    /// TOTAL over `limits.IdSpace`, which is the gate: `resource_limits.zig`
    /// declares one budget per id space, and this switch makes a space the
    /// compiler does not check a `@compileError` rather than a cap that
    /// silently applies to nobody. It is the half of r3-03 a drift script could
    /// not cover — the backends' constants ARE the shared ones now, so there is
    /// nothing there to compare, but the compiler's knowledge of them could
    /// still fall behind.
    fn tableOf(self: *Emitter, comptime space: limits.IdSpace) *IdTable(u16) {
        return switch (space) {
            .buffers => &self.tables.buffers,
            .textures => &self.tables.textures,
            .texture_views => &self.tables.texture_views,
            .samplers => &self.tables.samplers,
            .shaders => &self.tables.shaders,
            .pipelines => &self.tables.pipelines,
            .bind_groups => &self.tables.bind_groups,
            .bind_group_layouts => &self.tables.bind_group_layouts,
            .pipeline_layouts => &self.tables.pipeline_layouts,
            .image_bitmaps => &self.tables.image_bitmaps,
            .render_bundles => &self.tables.render_bundles,
            .query_sets => &self.tables.query_sets,
            .passes => &self.tables.passes,
            .wasm_modules => &self.tables.wasm_modules,
            .wasm_calls => &self.tables.wasm_calls,
        };
    }

    /// Refuse, with the author's form to point at, a reservation that would run
    /// `space` past the budget SOME runtime holds for it — the registry's own
    /// check (`reserve`, `reserveAnonymous`) sees only the u16 ceiling and has
    /// nothing to point at either way.
    ///
    /// Three refusals, because the three budgets promise different things about
    /// the runtimes that are not the binding one. Guessing between them would be
    /// worse than staying silent: for a native table the document still loads in
    /// a browser, for a browser table it still previews natively, and saying
    /// either one backwards sends the author to debug the wrong runtime.
    fn checkIdsFit(self: *Emitter, r: *const Reader, form: NodeIndex, comptime space: limits.IdSpace, name: []const u8, count: u8) Error!void {
        std.debug.assert(count > 0);
        const budget = comptime limits.budgetOf(space);
        const next = self.tableOf(space).next;
        if (@as(u32, next) + count <= budget.max) return;
        const reached = @as(u32, next) + count;
        switch (comptime budget.held_by) {
            .wire => self.diagnose(.sjon, self.locate(r, form), "", "{s} '{s}' runs this document to {s} #{d}, but PNGB addresses at most {d} {s} — the id space is a u16, and an id past it would alias a live resource instead of failing", .{ budget.noun, name, budget.noun, reached, budget.max, budget.plural }),
            .native => self.diagnose(.sjon, self.locate(r, form), "", "{s} '{s}' runs this document to {s} #{d}, but the native backend keeps a fixed table of {d} {s} — one past it is refused at render with `error.InvalidResourceId` (the browser runtime has no such table, so this document would load there but cannot be rendered with `--frame`)", .{ budget.noun, name, budget.noun, reached, budget.max, budget.plural }),
            .browser => self.diagnose(.sjon, self.locate(r, form), "", "{s} '{s}' runs this document to {s} #{d}, but the browser executor stores at most {d} {s} — {s} beyond that are silently dropped at load (native `--frame` has no such cap, so this renders in a preview but not in a browser)", .{ budget.noun, name, budget.noun, reached, budget.max, budget.plural, budget.plural }),
        }
        return error.ValidationError;
    }

    /// Reserve exactly one id in `space` under `name`, refusing at the author's
    /// form if it would not fit. The single spelling every non-pool registration
    /// uses, so no id space can acquire a reservation site that skips its cap.
    fn reserveId(self: *Emitter, r: *const Reader, form: NodeIndex, comptime space: limits.IdSpace, name: []const u8) Error!u16 {
        std.debug.assert(name.len > 0);
        try self.checkIdsFit(r, form, space, name, 1);
        return try self.tableOf(space).intern(self.gpa, name);
    }

    /// Allocate the next document-wide pass id for `name` (kind render/compute),
    /// registering it — but reject before overflowing the shipping executor's
    /// fixed pass table. wasm_entry.zig stores a pass range only when the id is
    /// < wasm_config.max_passes (default bytecode.DEFAULT_MAX_PASSES); a pass
    /// beyond that index is silently dropped at load, so the frame renders in
    /// native `--frame`/tests (the reference dispatcher's pass map is unbounded)
    /// but loses passes in every browser. Caught here, at the boundary, rather
    /// than shipping a PNG that renders differently than it previews. The
    /// silent-drop behavior it guards against is pinned by
    /// tests/zig/executor/wasm_entry_pass_cap_test.zig.
    ///
    /// The cap and its message live with every other id space's now: this was
    /// the ONE resource kind the compiler knew a runtime budget for, and its
    /// message is the shape `checkIdsFit` generalised (r3-03).
    fn allocPassId(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, kind: PassType) Error!u16 {
        std.debug.assert(name.len > 0);
        const pass_id = try self.reserveId(r, form, .passes, name);
        try self.tables.pass_types.put(self.gpa, name, kind);
        std.debug.assert(self.tables.passes.next <= bytecode.DEFAULT_MAX_PASSES);
        return pass_id;
    }

    /// C6 / D9 and D12 (05 §5) — a clear value belongs with a `clear`.
    ///
    /// Two rules, one per direction, over the colour attachments and the depth
    /// one:
    ///
    /// - **Stated beside `load`** — WebGPU ignores it, so the document says a
    ///   colour (or a depth) that never happens. Stricter than the spec on
    ///   purpose: the schema description used to carry "(ignored for load)",
    ///   which is the DSL telling an author their input is inert.
    /// - **Missing under `clear`, for DEPTH only** — `depthClearValue` has no
    ///   spec default, so an absent one used to bake the emitter's 1.0. That is
    ///   the single number in a depth pass that decides whether anything is
    ///   visible, and PNGine was picking it. The colour attachment is left
    ///   alone: `clearValue` DOES have a spec default (transparent black), so
    ///   an omission there means something.
    ///
    /// Not the schema's, though `(variant :when clear …)` is exactly this shape:
    /// SJON's variants are positional, so adopting one would require
    /// `:load-op` to be written before `:clear-value` in every document — a key
    /// ORDER rule inside a form, which WebGPU does not have.
    fn checkAttachmentClearValues(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8) Error!void {
        var it = r.childrenWithHead(form, "color-attachment");
        var idx: u8 = 0;
        while (it.next()) |att| : (idx += 1) {
            const load_op = r.symbol(att, "load-op") orelse continue;
            if (std.mem.eql(u8, load_op, "load") and r.authorNode(att, "clear-value") != null) {
                self.diagnose(.sjon, self.locate(r, att), "", "color attachment {d} of render-pass '{s}' states a :clear-value beside ':load-op load' — WebGPU loads the existing contents and never reads the value", .{ idx, pass_name });
                return error.ValidationError;
            }
        }
        const da = r.child(form, "depth-stencil-attachment") orelse return;
        const depth_op = r.symbol(da, "depth-load-op") orelse return;
        const has_depth_clear = r.authorNode(da, "depth-clear-value") != null;
        if (std.mem.eql(u8, depth_op, "load") and has_depth_clear) {
            self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' states a :depth-clear-value beside ':depth-load-op load' — WebGPU loads the existing depth and never reads the value", .{pass_name});
            return error.ValidationError;
        }
        if (std.mem.eql(u8, depth_op, "clear") and !has_depth_clear) {
            self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' clears without a :depth-clear-value — WebGPU has no default for it, so the depth every fragment tests against would be PNGine's guess", .{pass_name});
            return error.ValidationError;
        }
        if (r.symbol(da, "stencil-load-op")) |stencil_op| {
            if (std.mem.eql(u8, stencil_op, "load") and r.authorNode(da, "stencil-clear-value") != null) {
                self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' states a :stencil-clear-value beside ':stencil-load-op load' — WebGPU loads the existing stencil and never reads the value", .{pass_name});
                return error.ValidationError;
            }
        }
    }

    /// C14 (05 §5) — a render pass needs somewhere to write. WebGPU's
    /// beginRenderPass rejects a descriptor with an empty `colorAttachments` and
    /// no `depthStencilAttachment`.
    ///
    /// PNGine used to fill the gap by inventing one: zero attachments meant "the
    /// canvas". That is R6's defect — a value the IDL does not default, supplied
    /// by the DSL — and nothing relied on it (all 237 corpus render-passes state
    /// their attachments, and `pngine/pass-v1` synthesizes a colour attachment of
    /// its own). The zero-attachment arm below stays for the DEPTH-ONLY pass,
    /// which is legal and reaches it with `depth_texture_id` set.
    ///
    /// Not the schema's: a head-set's `:min-children` counts the whole set, and
    /// this counts two heads of eight (a `(draw …)` must not satisfy it).
    fn checkPassHasAttachment(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        if (r.child(form, "depth-stencil-attachment") != null) return;
        var it = r.childrenWithHead(form, "color-attachment");
        if (it.next() != null) return;
        self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' has no (color-attachment …) and no (depth-stencil-attachment …) — WebGPU needs at least one attachment to begin a render pass", .{name});
        return error.ValidationError;
    }

    /// Audit 09 §7 — a pass that draws needs the pipeline its draws run under.
    /// WebGPU validates every draw against the pass's current pipeline, so a
    /// pass that never called setPipeline fails at its first draw; `:pipeline`
    /// is optional on a render pass only for the bundle-replay pass, whose
    /// bundles carry their own. This compiled to begin → draw → end until the
    /// site sweep probed it.
    ///
    /// Not the schema's: `:requires` relates two KEYS, and this relates the
    /// absence of a key to the presence of any of five positional heads.
    fn checkDrawsHavePipeline(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        if (r.symbol(form, "pipeline") != null) return;
        const draw_heads = [_][]const u8{ "draw", "draw-indexed", "draw-indirect", "draw-indexed-indirect", "occlusion-query" };
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            for (draw_heads) |h| {
                if (!std.mem.eql(u8, head, h)) continue;
                self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' has a ({s} …) and no :pipeline — a draw runs under the pass's pipeline, so name one (a pass that only replays bundles may omit it; the bundles carry theirs)", .{ name, head });
                return error.ValidationError;
            }
        }
    }

    /// C15 (05 §5) — an `(occlusion-query …)` bracket lowers to
    /// beginOcclusionQuery, which WebGPU rejects unless the pass descriptor named
    /// an `occlusionQuerySet`: there is no pool to count the passing samples into.
    ///
    /// Not the schema's: `:requires` relates two KEYS, and this relates a key to
    /// the presence of a positional CHILD.
    fn checkOcclusionQuerySet(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        if (r.symbol(form, "occlusion-query-set") != null) return;
        var it = r.childrenWithHead(form, "occlusion-query");
        const bracket = it.next() orelse return;
        self.diagnose(.sjon, self.locate(r, bracket), "", "render-pass '{s}' brackets draws in an (occlusion-query …) but states no :occlusion-query-set — WebGPU has no query pool to count the passing samples into", .{name});
        return error.ValidationError;
    }

    /// C5 (05 §5) — the depth/stencil attachment's ops must match the VIEW's
    /// aspects, in both directions. WebGPU requires `depthLoadOp` and
    /// `depthStoreOp` when the format has a depth aspect and FORBIDS them when it
    /// has none; likewise the stencil pair. An attachment cannot leave half of its
    /// own format unaddressed, and cannot address an aspect the texture lacks.
    ///
    /// This is also the correction to D13. That decision made the depth pair
    /// unconditionally required in the schema, which is right for a depth format
    /// and wrong for `stencil8`: it made a stencil-only attachment unwritable. The
    /// requirement is conditional on the view's format, three forms away, so the
    /// schema cannot hold either direction and both live here.
    ///
    /// Skips a canvas view and an unresolved texture (`attachmentTextureFormat`
    /// returns null) and the two format sentinels — never a false reject.
    fn checkDepthAttachmentAspects(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8) Error!void {
        const da = r.child(form, "depth-stencil-attachment") orelse return;
        const view = r.symbol(da, "view") orelse return;
        const info = self.attachmentInfo(view) orelse return;
        const af: AttFormat = .{ .fmt = info.format, .str = info.format_str };
        if (isFormatSentinel(af.fmt)) return;
        const loc = self.locate(r, da);

        if (!af.fmt.hasDepth() and !af.fmt.hasStencil()) {
            if (info.kind == .view) {
                self.diagnose(.sjon, loc, "", "render-pass '{s}' attaches texture-view '{s}' (texture '{s}') with :format '{s}' as its depth/stencil target — a depth-stencil attachment takes a depth or stencil format", .{ pass_name, view, info.texture_name, af.str });
            } else {
                self.diagnose(.sjon, loc, "", "render-pass '{s}' attaches texture '{s}' with :format '{s}' as its depth/stencil target — a depth-stencil attachment takes a depth or stencil format", .{ pass_name, view, af.str });
            }
            return error.ValidationError;
        }

        // Two aspects, the same rule each: present iff the format carries it.
        const aspects = [_]struct { has: bool, name: []const u8, load: []const u8, store: []const u8 }{
            .{ .has = af.fmt.hasDepth(), .name = "depth", .load = "depth-load-op", .store = "depth-store-op" },
            .{ .has = af.fmt.hasStencil(), .name = "stencil", .load = "stencil-load-op", .store = "stencil-store-op" },
        };
        for (aspects) |a| {
            const has_load = r.symbol(da, a.load) != null;
            const has_store = r.symbol(da, a.store) != null;
            if (a.has) {
                if (has_load and has_store) continue;
                const missing: []const u8 = if (!has_load) a.load else a.store;
                self.diagnose(.sjon, loc, "", "the depth/stencil attachment of render-pass '{s}' omits :{s}, but attachment '{s}' is :format '{s}', which has a {s} aspect — WebGPU requires both {s} ops and defaults neither", .{ pass_name, missing, view, af.str, a.name, a.name });
                return error.ValidationError;
            }
            if (!has_load and !has_store) continue;
            const stated: []const u8 = if (has_load) a.load else a.store;
            self.diagnose(.sjon, loc, "", "the depth/stencil attachment of render-pass '{s}' states :{s}, but attachment '{s}' is :format '{s}', which has no {s} aspect", .{ pass_name, stated, view, af.str, a.name });
            return error.ValidationError;
        }
    }

    /// C19 (05 §5), part three — `executeBundles` requires the replaying pass's
    /// layout to EQUAL each replayed bundle's. The pass's side is not written
    /// anywhere: WebGPU derives it from the attachments, taking each color format
    /// from the attachment's texture, the depth format from the depth attachment's,
    /// and the sample count from the texture too. So the three facts this compares
    /// live one form away from the pass and were, until now, joined against nothing
    /// at all — a pass that replays bundles states no `:pipeline`, which is exactly
    /// the condition under which `checkRenderPassPipeline` returns early.
    ///
    /// Gated on `validate_shaders` (that is what fills `bundle_meta`), and
    /// conservative in the same places as the pipeline join: a canvas view, an
    /// unresolved texture and a sentinel format all skip the format compare, and
    /// the sample-count compare fires only on an EXPLICIT count above 1 (an
    /// omitted or expression `:sample-count` on the texture is the
    /// simple_triangle_msaa pattern, never a false reject).
    fn checkReplayedBundles(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8) Error!void {
        if (!self.validate_shaders) return;
        const bundles = r.vectorNodes(form, "execute-bundles") orelse return;
        const atts = gatherPassAttachments(r, form);

        for (bundles) |b| {
            const bname = r.elemSymbol(b) orelse continue;
            const bid = self.tables.render_bundles.get(bname) orelse continue;
            const layout = self.binds.bundle_meta.get(bid) orelse continue;

            // Color count. A pass replaying bundles has no pipeline and no
            // default to allow for: the count is what is written.
            if (atts.count != layout.total) {
                self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' has {d} color attachment(s) but replays render-bundle '{s}', recorded against {d} color format(s)", .{ pass_name, atts.count, bname, layout.total });
                return error.ValidationError;
            }

            // Per-slot color format, against the ATTACHMENT's texture.
            const n = @min(atts.stored, layout.len);
            var i: u8 = 0;
            while (i < n) : (i += 1) {
                const declared = layout.formats[i];
                const af = self.attachmentTextureFormat(atts.views[i]) orelse continue;
                if (isFormatSentinel(af.fmt) or isFormatSentinel(declared.fmt)) continue;
                if (af.fmt != declared.fmt) {
                    self.diagnose(.sjon, self.locate(r, atts.nodes[i]), "", "color attachment {d} of render-pass '{s}' writes texture '{s}' with :format '{s}' but replayed render-bundle '{s}' was recorded against '{s}'", .{ i, pass_name, atts.views[i], af.str, bname, declared.spelling });
                    return error.ValidationError;
                }
            }

            try self.checkReplayedBundleDepth(r, form, pass_name, bname, atts, layout);
            try self.checkReplayedBundleSamples(r, pass_name, bname, atts, layout);
        }
    }

    /// C19's depth half — presence in both directions, then the format. The pass's
    /// depthStencilFormat is its depth attachment's texture format, and an absent
    /// attachment derives an absent format, which does not equal a stated one.
    fn checkReplayedBundleDepth(self: *Emitter, r: *const Reader, form: NodeIndex, pass_name: []const u8, bname: []const u8, atts: PassAttachments, layout: BundleMeta) Error!void {
        const pass_depth = atts.depth;
        if ((pass_depth != null) != (layout.ds_format != null)) {
            if (layout.ds_format != null) {
                self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' has no depth attachment but replays render-bundle '{s}', recorded against :depth-stencil-format '{s}'", .{ pass_name, bname, layout.ds_spelling });
            } else {
                self.diagnose(.sjon, self.locate(r, pass_depth.?), "", "render-pass '{s}' has a depth attachment but replays render-bundle '{s}', which records no :depth-stencil-format", .{ pass_name, bname });
            }
            return error.ValidationError;
        }
        const da = pass_depth orelse return;
        const bf = layout.ds_format.?; // presence agreed one branch up
        const dview = r.symbol(da, "view") orelse "";
        const df = self.attachmentTextureFormat(dview) orelse return;
        if (isFormatSentinel(df.fmt) or isFormatSentinel(bf) or df.fmt == bf) return;
        self.diagnose(.sjon, self.locate(r, da), "", "depth attachment of render-pass '{s}' writes texture '{s}' with :format '{s}' but replayed render-bundle '{s}' was recorded against '{s}'", .{ pass_name, dview, df.str, bname, layout.ds_spelling });
        return error.ValidationError;
    }

    /// C19's sample-count half. The pass's sampleCount comes from the attachment's
    /// TEXTURE — three forms away from the bundle it disagrees with — so this is the
    /// one field of the layout no one reading the pass can see.
    fn checkReplayedBundleSamples(self: *Emitter, r: *const Reader, pass_name: []const u8, bname: []const u8, atts: PassAttachments, layout: BundleMeta) Error!void {
        const bundle_ms = layout.sample_count orelse return; // nothing recorded → skip
        var i: u8 = 0;
        while (i < atts.stored) : (i += 1) {
            try self.compareBundleSamples(r, atts.nodes[i], pass_name, bname, atts.views[i], bundle_ms);
        }
        if (atts.depth) |da| {
            try self.compareBundleSamples(r, da, pass_name, bname, r.symbol(da, "view") orelse "", bundle_ms);
        }
    }

    /// One attachment's texture sample count against the bundle's. Fires only on an
    /// EXPLICIT count above 1, the same conservatism as `checkSampleCounts`: an
    /// omitted or unreadable `:sample-count` reads as 1 while the rest of the
    /// document may legitimately be multisampled (the simple_triangle_msaa pattern).
    fn compareBundleSamples(self: *Emitter, r: *const Reader, node: NodeIndex, pass_name: []const u8, bname: []const u8, view: []const u8, bundle_ms: u32) Error!void {
        const tm = self.attachmentTextureMeta(view) orelse return;
        const sc = tm.sample_count orelse return;
        if (sc <= 1 or sc == bundle_ms) return;
        self.diagnose(.sjon, self.locate(r, node), "", "render-pass '{s}' writes texture '{s}' with :sample-count {d} but replays render-bundle '{s}', recorded against {d} sample(s)", .{ pass_name, view, sc, bname, bundle_ms });
        return error.ValidationError;
    }

    fn emitRenderPass(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        std.debug.assert(name.len > 0); // pre: named form (validator guarantees it)
        const pass_id = try self.allocPassId(r, form, name, .render);
        std.debug.assert(pass_id < bytecode.DEFAULT_MAX_PASSES); // post: within browser cap

        // R5a: the render-pass ↔ pipeline attachment-agreement checks (gated on
        // validate_shaders; a no-op on the golden/parity path). Runs before any
        // emission so a disagreement is reported before opcodes are written.
        // Attachment EXISTENCE first: `checkRenderPassPipeline` compares an
        // attachment count against the pipeline's target count, so a pass with no
        // attachments at all would otherwise be reported as a count mismatch.
        try self.checkPassHasAttachment(r, form, name);
        try self.checkDrawsHavePipeline(r, form, name);
        try self.checkOcclusionQuerySet(r, form, name);
        try self.checkDepthAttachmentAspects(r, form, name);

        // Plan 09: normalize every attachment target ONCE, then validate the new
        // 0x81-only shapes. Gathering errors on an unresolved reference instead
        // of falling back to the canvas, and it carries a resolve target per
        // attachment (the legacy single field is only the single-attachment
        // path's shape). This runs before `definePass`/any emission.
        const depth = try self.gatherDepthAttachment(r, form, name);
        const cols = try self.gatherColorAttachments(r, form);
        try self.checkAttachmentViews(r, name, cols, depth);

        try self.checkRenderPassPipeline(r, form, name);
        try self.checkReplayedBundles(r, form, name);
        try self.checkAttachmentClearValues(r, form, name);

        const em = self.builder.getEmitter();
        const desc_id = self.builder.addData(self.gpa, "{}") catch return error.OutOfMemory;
        em.definePass(self.gpa, pass_id, .render, desc_id.toInt()) catch return error.OutOfMemory;

        // Pre-pass state, in the legacy emission order occlusion → timestamp →
        // depth-stencil-ops (passes.zig:98/123/155).
        try self.emitPrePassState(r, form);

        // depth attachment's non-default load/store ops, which the legacy emits
        // as a pre-pass set_pass_depth_stencil_ops. The target itself was
        // normalized above (depth view or texture, never the canvas).
        if (depth) |d| {
            try self.emitDepthStencilOps(r, d.node);
            try self.emitPassClearValues(r, d.node);
        }

        // color attachment(s) → begin the pass. `cols` was gathered/validated
        // above; the one selection rule lives in `beginPassForAttachments`
        // (any view target → 0x81; otherwise the legacy bytes untouched).
        try self.beginPassForAttachments(cols, depth);

        // pipeline
        if (r.symbol(form, "pipeline")) |p| {
            const pid = self.tables.pipelines.get(p) orelse return self.unresolvedRef(r, form, "pipeline", p);
            em.setPipeline(self.gpa, pid) catch return error.OutOfMemory;
        }

        // vertex/index buffers + bind groups, in document order.
        try self.emitPassBindings(r, form);

        // Stencil reference (before draw, after bind groups — matching the legacy
        // source-order emission of the pass body).
        if (try self.optU32(r, form, "stencil-reference")) |sref|
            em.setStencilReference(self.gpa, sref) catch return error.OutOfMemory;

        // Blend constant (before draw): the value the `constant`/`one-minus-constant`
        // blend factors multiply by. Read [r g b a] as f32 → raw bit patterns.
        if (r.vectorNodes(form, "blend-constant")) |bc| {
            var bits: [4]u32 = .{ 0, 0, 0, 0 };
            for (bc, 0..) |elem, i| {
                if (i >= 4) break;
                bits[i] = @bitCast(@as(f32, @floatCast(try self.elemF64(r, elem, 0.0))));
            }
            em.setBlendConstant(self.gpa, bits[0], bits[1], bits[2], bits[3]) catch return error.OutOfMemory;
        }

        try self.emitViewportScissor(r, form);
        try self.emitPassDraws(r, form, name);
        try self.emitExecuteBundles(r, form, name);

        em.endPass(self.gpa) catch return error.OutOfMemory;
        em.endPassDef(self.gpa) catch return error.OutOfMemory;
    }

    /// Pre-`begin_render_pass` state: occlusion-query-set selection then
    /// timestamp-writes, in the legacy passes.zig order (occlusion → timestamp).
    fn emitPrePassState(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: called on a render-pass form
        const em = self.builder.getEmitter();
        // An :occlusion-query-set names the (query-set :type occlusion) the
        // bracketed draws below write into.
        if (r.symbol(form, "occlusion-query-set")) |oqs| {
            const qs_id = self.tables.query_sets.get(oqs) orelse return self.unresolvedRef(r, form, "query-set", oqs);
            em.setPassOcclusionQuerySet(self.gpa, qs_id) catch return error.OutOfMemory;
        }
        // timestamp-writes (before begin_render_pass) — the legacy passes.zig:123 position.
        if (r.child(form, "timestamp-writes")) |tw| {
            const qs_name = try self.requiredSymbol(r, tw, "query-set");
            const qs_id = self.tables.query_sets.get(qs_name) orelse return self.unresolvedRef(r, tw, "query-set", qs_name);
            // timestamp-writes is never hook-emitted: the schema :default 0/1 always materializes.
            const begin = try self.requiredU32(r, tw, "beginning-of-pass-write-index");
            const end = try self.requiredU32(r, tw, "end-of-pass-write-index");
            em.setPassTimestampWrites(self.gpa, qs_id, begin, end) catch return error.OutOfMemory;
        }
    }

    /// Emit set_vertex_buffer / set_index_buffer / set_bind_group in document
    /// order — mirroring the legacy pass-property loop (passes.zig:506). Their
    /// relative order is author-controlled (e.g. textured_rotating_cube lists
    /// bindGroups before vertexBuffers) and the golden traces pin the call
    /// sequence position-by-position, so a fixed order would diverge.
    fn emitPassBindings(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: called on a render-pass form
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .kvpair) continue;
            const key = r.tree.kvpairHeader(c).key;
            if (std.mem.eql(u8, key, "vertex-buffers")) {
                try self.emitVertexBuffers(r, form);
            } else if (std.mem.eql(u8, key, "index-buffer")) {
                try self.emitIndexBuffer(r, form);
            } else if (std.mem.eql(u8, key, "bind-groups")) {
                try self.emitBindGroups(r, form);
            }
        }
    }

    /// Emit the pass's draw commands in DOCUMENT order: every `(draw …)`,
    /// `(draw-indexed …)`, `(draw-indirect …)`, `(draw-indexed-indirect …)` and
    /// `(occlusion-query …)` bracket, as it comes.
    ///
    /// It used to emit ONE draw, chosen by a priority over the four heads
    /// (`draw` first, then `draw-indexed`, …). A pass with two draws — legal
    /// WebGPU, and the whole point of binding a vertex buffer once — silently
    /// drew the first and dropped the rest; a pass whose second draw was
    /// `draw-indexed` and whose first was `draw` dropped the indexed one no
    /// matter which the author wrote first (F3). The occlusion brackets were a
    /// second, separate walk for exactly this reason; they are the same walk now,
    /// because a bracket is a draw with a begin/end around it.
    fn emitPassDraws(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: called on a render-pass form
        std.debug.assert(name.len > 0);
        const em = self.builder.getEmitter();
        var commands: u32 = 0;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "draw") or std.mem.eql(u8, head, "draw-indexed")) {
                try self.emitDrawForm(r, c);
            } else if (std.mem.eql(u8, head, "draw-indirect")) {
                // Args buffer + byte offset; the 4×u32 GPUDrawIndirectArgs are read
                // GPU-side (no index buffer needed, unlike draw-indexed-indirect).
                try self.emitDrawIndirect(r, c, false);
            } else if (std.mem.eql(u8, head, "draw-indexed-indirect")) {
                // Args buffer + byte offset; the 5×u32 GPUDrawIndexedIndirectArgs are
                // read GPU-side (mirrors legacy emitDrawIndexedIndirectCommand).
                try self.emitDrawIndirect(r, c, true);
            } else if (std.mem.eql(u8, head, "occlusion-query")) {
                // A bracket: begin_occlusion_query(N) → its inner draw(s) →
                // end_occlusion_query. The GPU samples-passed counter is read back
                // later via a (resolve-query-set …) queue op.
                // occlusion-query is never hook-emitted: the schema :default 0 always materializes.
                const qidx = try self.requiredU32(r, c, "query-index");
                em.beginOcclusionQuery(self.gpa, qidx) catch return error.OutOfMemory;
                for (r.children(c)) |dc| {
                    if (r.tree.tagOf(dc) != .form) continue;
                    const h = r.head(dc);
                    // Any of the four draws (audit 09 D24) — the schema's
                    // head-set is the closed list, this is the dispatch.
                    if (std.mem.eql(u8, h, "draw") or std.mem.eql(u8, h, "draw-indexed")) {
                        try self.emitDrawForm(r, dc);
                    } else if (std.mem.eql(u8, h, "draw-indirect")) {
                        try self.emitDrawIndirect(r, dc, false);
                    } else if (std.mem.eql(u8, h, "draw-indexed-indirect")) {
                        try self.emitDrawIndirect(r, dc, true);
                    }
                }
                em.endOcclusionQuery(self.gpa) catch return error.OutOfMemory;
            } else continue;
            commands += 1;
            try self.checkCommandsFit(r, form, name, "render-pass", commands);
        }
    }

    /// `(draw-indirect …)` / `(draw-indexed-indirect …)`: the args live in a
    /// buffer and are read GPU-side. Same two keys either way.
    fn emitDrawIndirect(self: *Emitter, r: *const Reader, node: NodeIndex, indexed: bool) Error!void {
        const bname = try self.requiredSymbol(r, node, "buffer");
        const bid = self.tables.buffers.get(bname) orelse return self.unresolvedRef(r, node, "buffer", bname);
        const offset = (try self.optU32(r, node, "offset")) orelse 0;
        const em = self.builder.getEmitter();
        if (indexed)
            em.drawIndexedIndirect(self.gpa, bid, offset) catch return error.OutOfMemory
        else
            em.drawIndirect(self.gpa, bid, offset) catch return error.OutOfMemory;
    }

    /// Refuse a pass whose command count alone can tear the frame's command
    /// buffer. The same cap `checkQueueActionsFit` counts for a queue's actions —
    /// commands became repeatable in this cut, so they need the same bound.
    fn checkCommandsFit(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, kind: []const u8, commands: u32) Error!void {
        std.debug.assert(name.len > 0);
        std.debug.assert(commands > 0);
        if (commands <= MAX_FRAME_STEPS) return;
        self.diagnose(.sjon, self.locate(r, form), "", "{s} '{s}' issues more than {d} commands — the 64 KB command buffer cannot describe them all", .{ kind, name, MAX_FRAME_STEPS });
        return error.ValidationError;
    }

    /// Emit execute_bundles for pre-recorded render bundles replayed in this pass.
    /// A bundle-executing pass carries no inline pipeline/draw (the bundle records
    /// them), so this is the only command between begin and end. The execute_bundles
    /// opcode carries at most bytecode.MAX_EXECUTE_BUNDLES ids — a fixed [16]u16
    /// decode buffer in BOTH wasm_entry and the reference dispatcher — so a pass
    /// listing more would silently lose bundles at load (item 1.6). Reject it up
    /// front rather than truncate.
    fn emitExecuteBundles(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        std.debug.assert(name.len > 0); // pre: named pass (for the over-cap diagnostic)
        const em = self.builder.getEmitter();
        if (r.vectorNodes(form, "execute-bundles")) |bundles| {
            if (bundles.len > bytecode.MAX_EXECUTE_BUNDLES) {
                self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' replays {d} bundles, but the execute_bundles opcode carries at most {d} — bundles beyond that are silently dropped at load", .{ name, bundles.len, bytecode.MAX_EXECUTE_BUNDLES });
                return error.ValidationError;
            }
            var ids: [bytecode.MAX_EXECUTE_BUNDLES]u16 = undefined;
            var n: usize = 0;
            for (bundles) |b| {
                // The length guard above already rejected an over-long list, so
                // this bound is defensive only — it can no longer truncate.
                if (n >= ids.len) break;
                const sym = try self.descListSymbol(r, b);
                ids[n] = self.tables.render_bundles.get(sym) orelse {
                    // Same class as `bundleRef`, and it was erroring UNLOCATED —
                    // `validate` printed a bare "emit failed" with no clue which
                    // name failed. Say which one, and where.
                    self.diagnose(.sjon, self.locate(r, form), "", "render-pass '{s}' replays bundle '{s}', which has no id at pass-emit time — a pass can only replay (render-bundle …) forms declared in the source document", .{ name, sym });
                    return error.EmitError;
                };
                n += 1;
            }
            if (n > 0) em.executeBundles(self.gpa, ids[0..n]) catch return error.OutOfMemory;
        }
    }

    /// Emit a `#renderBundle` as a create_render_bundle opcode + descriptor blob.
    /// The descriptor packs the recorded draw state (legacy `emitRenderBundles`
    /// format, byte-for-byte): colorFormats count+ids (u8), depthStencilFormat
    /// (u8, 0xFF=none), sampleCount (u8), pipeline_id (u16 LE), bindGroups
    /// count+ids (u16 LE), vertexBuffers count+ids (u16 LE), hasIndexBuffer (u8)
    /// [+ id u16 LE], drawType (u8: 0=draw/1=drawIndexed), draw params (u32 LE).
    /// Read the `GPURenderPassLayout` a `(render-bundle …)` writes down. A re-walk
    /// of the three layout keys, kept separate from the descriptor emission below
    /// so the checks run before a single byte is appended.
    fn gatherBundleLayout(self: *Emitter, r: *const Reader, form: NodeIndex) Error!BundleMeta {
        var layout: BundleMeta = .{};
        if (r.vectorNodes(form, "color-formats")) |cfs| {
            layout.total = @intCast(@min(cfs.len, std.math.maxInt(u16)));
            for (cfs) |c| {
                if (layout.len >= layout.formats.len) break;
                const sym = try self.descListSymbol(r, c);
                layout.formats[layout.len] = .{ .fmt = values.mapTextureFormat(sym), .spelling = sym };
                layout.len += 1;
            }
        }
        if (r.symbol(form, "depth-stencil-format")) |ds| {
            layout.ds_format = values.mapTextureFormat(ds);
            layout.ds_spelling = ds;
        }
        layout.sample_count = if (r.authorNode(form, "sample-count") == null)
            1 // absent ⇒ the IDL default, a definite 1 — not "unknown"
        else
            try self.optU32(r, form, "sample-count");
        return layout;
    }

    /// C19 (05 §5), part one — the two rules `createRenderBundleEncoder` states
    /// about the formats it is handed, before any pipeline or pass is involved:
    /// every color slot takes a color-renderable format, and the depth slot takes
    /// a depth-or-stencil one. Its third rule ("there must exist at least one
    /// attachment") is already the schema's, as `:color-formats` `:min-len 1`.
    ///
    /// Document-local — nothing outside the form is read — so it is ungated, and
    /// it runs before either join: a bundle whose own descriptor is malformed
    /// should say so rather than report the disagreement that follows from it.
    fn checkBundleFormatClasses(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, layout: BundleMeta) Error!void {
        std.debug.assert(name.len > 0); // pre: named form (validator guarantees it)
        const loc = self.locate(r, form);
        var i: u8 = 0;
        while (i < layout.len) : (i += 1) {
            const f = layout.formats[i];
            if (!f.fmt.hasDepth() and !f.fmt.hasStencil()) continue;
            self.diagnose(.sjon, loc, "", "render-bundle '{s}' lists '{s}' at :color-formats slot {d} — that list holds COLOR attachment formats, and a depth/stencil format can only be the :depth-stencil-format", .{ name, f.spelling, i });
            return error.ValidationError;
        }
        const ds = layout.ds_format orelse return;
        if (ds.hasDepth() or ds.hasStencil()) return;
        self.diagnose(.sjon, loc, "", "render-bundle '{s}' sets :depth-stencil-format '{s}', which has neither a depth nor a stencil aspect", .{ name, layout.ds_spelling });
        return error.ValidationError;
    }

    /// C19 (05 §5), part two — `setPipeline` inside the bundle encoder requires the
    /// layout the bundle DECLARES to equal the layout DERIVED from the pipeline it
    /// records. Same three fields as the pass join below, read from `PipelineMeta`
    /// instead of from attachments.
    ///
    /// Gated on `validate_shaders` (that is what fills `pipeline_meta`), and
    /// conservative in the same places as the pipeline↔pass check: a
    /// zero-target pipeline, an unresolved name, a compute pipeline or a
    /// sentinel format on either side all SKIP.
    fn checkBundlePipeline(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, layout: BundleMeta) Error!void {
        if (!self.validate_shaders) return;
        const pname = r.symbol(form, "pipeline") orelse return;
        const pid = self.tables.pipelines.get(pname) orelse return;
        const meta = self.binds.pipeline_meta.get(pid) orelse return;
        const loc = self.locate(r, form);

        if (meta.targets_known) {
            if (layout.total != meta.targets_total) {
                self.diagnose(.sjon, loc, "", "render-bundle '{s}' records {d} color format(s) but pipeline '{s}' declares {d} color target(s) — a bundle's layout must EQUAL its pipeline's", .{ name, layout.total, pname, meta.targets_total });
                return error.ValidationError;
            }
            const n = @min(layout.len, meta.targets_len);
            var i: u8 = 0;
            while (i < n) : (i += 1) {
                const declared = layout.formats[i];
                const target = meta.targets[i];
                if (isFormatSentinel(declared.fmt) or isFormatSentinel(target.fmt)) continue;
                if (declared.fmt != target.fmt) {
                    self.diagnose(.sjon, loc, "", "render-bundle '{s}' records :color-formats slot {d} as '{s}' but pipeline '{s}' declares color target {d} as :format '{s}'", .{ name, i, declared.spelling, pname, i, target.spelling });
                    return error.ValidationError;
                }
            }
        }

        if ((layout.ds_format != null) != meta.ds_present) {
            if (meta.ds_present) {
                self.diagnose(.sjon, loc, "", "pipeline '{s}' declares a depth-stencil state but render-bundle '{s}' records no :depth-stencil-format — an absent format is a value ('no depth attachment'), not a wildcard", .{ pname, name });
            } else {
                self.diagnose(.sjon, loc, "", "render-bundle '{s}' records :depth-stencil-format '{s}' but pipeline '{s}' declares no depth-stencil state", .{ name, layout.ds_spelling, pname });
            }
            return error.ValidationError;
        }
        if (layout.ds_format) |bf| {
            const pf = meta.ds_format.?; // ds_present ⇒ `:format` was authored
            if (!isFormatSentinel(bf) and !isFormatSentinel(pf) and bf != pf) {
                self.diagnose(.sjon, loc, "", "render-bundle '{s}' records :depth-stencil-format '{s}' but pipeline '{s}' declares depth-stencil :format '{s}'", .{ name, layout.ds_spelling, pname, meta.ds_spelling });
                return error.ValidationError;
            }
        }

        // An omitted count on either side is 1 — the IDL default, a definite value.
        // An UNREADABLE one (an expression) is null on both sides and skips.
        const pipe_ms = if (meta.ms_stated) meta.ms_count else 1;
        if (layout.sample_count) |bms| {
            if (pipe_ms) |pms| {
                if (bms != pms) {
                    self.diagnose(.sjon, loc, "", "render-bundle '{s}' records {d} sample(s) but pipeline '{s}' has sample count {d} — sampleCount is part of the layout, so the two must be equal", .{ name, bms, pname, pms });
                    return error.ValidationError;
                }
            }
        }
    }

    fn emitRenderBundle(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const bundle_id = try self.reserveId(r, form, .render_bundles, name);

        // C19 — the bundle's declared GPURenderPassLayout: checked against itself
        // and against the pipeline it records, then RECORDED for the pass that
        // replays it (passes emit after bundles — see the `phases` table). All of
        // it runs before the descriptor is built, so a disagreement is reported
        // before any byte is written.
        const layout = try self.gatherBundleLayout(r, form);
        try self.checkBundleFormatClasses(r, form, name, layout);
        try self.checkBundlePipeline(r, form, name, layout);
        if (self.validate_shaders) try self.binds.bundle_meta.put(self.gpa, bundle_id, layout);

        var desc = std.ArrayList(u8).empty;
        defer desc.deinit(self.gpa);

        // colorFormats: count (u8) + texture-format ids (u8). `:color-formats` is
        // required, so the absent arm (count 0) is unreachable once validated.
        if (r.vectorNodes(form, "color-formats")) |cfs| {
            try self.checkDescListFits(r, form, name, "color-formats", cfs.len);
            try desc.append(self.gpa, @intCast(cfs.len));
            for (cfs) |c| {
                const sym = try self.descListSymbol(r, c);
                try desc.append(self.gpa, @backingInt(values.mapTextureFormat(sym)));
            }
        } else try desc.append(self.gpa, 0);

        // depthStencilFormat (u8, 0xFF = none).
        if (r.symbol(form, "depth-stencil-format")) |ds| {
            try desc.append(self.gpa, @backingInt(values.mapTextureFormat(ds)));
        } else try desc.append(self.gpa, 0xFF);

        // sampleCount (u8, default 1).
        const sample_count = (try self.optU32(r, form, "sample-count")) orelse 1;
        try desc.append(self.gpa, @intCast(sample_count & 0xFF));

        // pipeline_id (u16 LE). A bundle without a pipeline is degenerate → 0.
        // A bundle WITH one that fails to resolve is not (see `bundleRef`).
        const pipeline_id: u16 = if (r.symbol(form, "pipeline")) |p|
            try self.bundleRef(r, form, name, "pipeline", p, &self.tables.pipelines)
        else
            0;
        try appendU16LE(self.gpa, &desc, pipeline_id);

        // bindGroups: count (u8) + ids (u16 LE). Not `appendRefList`: a name
        // here may be a layout-less group, whose instance depends on the
        // bundle's pipeline.
        try self.appendBundleBindGroups(r, &desc, form, name, if (r.symbol(form, "pipeline") != null) pipeline_id else null);
        // vertexBuffers: count (u8) + ids (u16 LE).
        try appendRefList(self, r, &desc, form, name, "vertex-buffers", "vertex buffer", &self.tables.buffers);

        // indexBuffer: hasIndexBuffer (u8) [+ id u16 LE].
        if (r.symbol(form, "index-buffer")) |ib| {
            try desc.append(self.gpa, 1);
            try appendU16LE(self.gpa, &desc, try self.bundleRef(r, form, name, "index buffer", ib, &self.tables.buffers));
        } else try desc.append(self.gpa, 0);

        // draw command: drawType (u8) + params, read off the bundle's one
        // `(draw …)` / `(draw-indexed …)` child. The head-set makes it exactly
        // one, so this is a decode, not a choice — it used to be `:draw N` and
        // `:draw-indexed N` as sibling keys with "indexed wins if present"
        // between them, a third spelling of a draw that could state neither
        // `:first-vertex` nor `:base-vertex`. Now the recorded draw is the same
        // form, with the same keys, that the pass issues.
        const draw = r.child(form, "draw-indexed") orelse r.child(form, "draw") orelse {
            if (builtin.mode.runtimeSafety()) {
                std.debug.panic("schema invariant broken: `render-bundle-command` does not floor its head-set at 1", .{});
            }
            self.diagnose(.sjon, self.locate(r, form), "", "internal: render-bundle '{s}' has no (draw …) / (draw-indexed …) child after validation", .{name});
            return error.EmitError;
        };
        if (std.mem.eql(u8, r.head(draw), "draw-indexed")) {
            try desc.append(self.gpa, 1); // drawIndexed
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "index-count"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "instance-count"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "first-index"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "base-vertex"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "first-instance"));
        } else {
            try desc.append(self.gpa, 0); // draw
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "vertex-count"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "instance-count"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "first-vertex"));
            try appendU32LE(self.gpa, &desc, try self.requiredU32(r, draw, "first-instance"));
        }

        const desc_id = self.builder.addData(self.gpa, desc.items) catch return error.OutOfMemory;
        self.builder.getEmitter().createRenderBundle(self.gpa, bundle_id, desc_id.toInt()) catch return error.OutOfMemory;
    }

    /// Emit a `(query-set …)` as a create_query_set opcode + descriptor blob. The blob
    /// is `[type:u8][count:u16-LE]` (legacy resources.zig:emitQuerySets), where type
    /// is 0=occlusion (default) / 1=timestamp.
    fn emitQuerySet(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const qs_id = try self.reserveId(r, form, .query_sets, name);

        const query_type: u8 = if (r.symbol(form, "type")) |t|
            (if (std.mem.eql(u8, t, "timestamp")) @as(u8, 1) else 0)
        else
            0;
        // query-set is never hook-emitted and the schema requires :count. The
        // descriptor carries it in two bytes; the schema's 4096 ceiling is
        // re-checked here because a define-ref or expression skips the
        // validator's literal check — 70000 used to ship as its low 16 bits.
        const count = (try self.optBounded(r, form, "count", .query_count)) orelse
            try self.requiredU32(r, form, "count"); // null only if the schema invariant broke; requiredU32 says so

        const desc = [3]u8{ query_type, @intCast(count & 0xFF), @intCast((count >> 8) & 0xFF) };
        const did = self.builder.addData(self.gpa, &desc) catch return error.OutOfMemory;
        self.builder.getEmitter().createQuerySet(self.gpa, qs_id, did.toInt()) catch return error.OutOfMemory;
    }

    /// Resolve one render-bundle cross-ref to its emitted id, or fail loudly.
    ///
    /// A miss here is NOT "unreachable by construction", which is why this is a
    /// located diagnostic rather than an assert. The validator resolves
    /// cross-refs across the WHOLE forest — including the forms `(pass …)`/`(init …)`
    /// lowering synthesizes (`main__pipe`, `main__bg`, …) — but the
    /// `render-bundle` phase runs before `emitLowered()` (see the `phases`
    /// table), so a source bundle naming one of those validates cleanly and then
    /// misses here. The `orelse 0` this replaces encoded slot 0 for that miss:
    /// `(render-bundle :pipeline main__pipe)` alongside any other pipeline
    /// recorded the WRONG pipeline and rendered garbage with a zero exit code.
    /// Erroring matches what the sibling `execute-bundles` path already does.
    fn bundleRef(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        bundle: []const u8,
        kind: []const u8,
        sym: []const u8,
        id_map: *const IdTable(u16),
    ) Error!u16 {
        std.debug.assert(kind.len > 0);
        std.debug.assert(sym.len > 0);
        if (id_map.get(sym)) |id| return id;
        self.diagnose(
            .sjon,
            self.locate(r, form),
            "",
            "render-bundle '{s}' references {s} '{s}', which has no id at bundle-record time — a bundle can only reference resources declared in the source document, not ones synthesized by `(pass …)`/`(init …)` lowering (those are emitted after bundles)",
            .{ bundle, kind, sym },
        );
        return error.EmitError;
    }

    /// Append a `name-list` of cross-refs to a descriptor: count (u8) + each id
    /// (u16 LE) resolved through `id_map`, via `bundleRef` (a miss is an error,
    /// not slot 0). Shared by bind-groups / vertex-buffers; `kind` is the
    /// singular human name for the diagnostic.
    /// The bundle's `:bind-groups`, `[count:u8][id:u16 LE…]`, through
    /// `boundGroup` so a layout-less group resolves to the instance derived for
    /// the bundle's pipeline. The list is DENSE — entry i is slot i — so an
    /// omitted instance cannot be skipped the way a pass skips a
    /// `set_bind_group`; it is refused, and the author drops it from the list.
    fn appendBundleBindGroups(self: *Emitter, r: *const Reader, desc: *std.ArrayList(u8), form: NodeIndex, bundle: []const u8, pass_pid: ?u16) Error!void {
        std.debug.assert(bundle.len > 0);
        const elems = r.vectorNodes(form, "bind-groups") orelse return desc.append(self.gpa, 0);
        try self.checkDescListFits(r, form, bundle, "bind-groups", elems.len);
        try desc.append(self.gpa, @intCast(elems.len));
        for (elems) |e| {
            const sym = try self.descListSymbol(r, e);
            const g = (try self.boundGroup(r, form, sym, pass_pid)) orelse {
                self.diagnose(.sjon, self.locate(r, form), "", "render-bundle '{s}' lists bind-group '{s}', which derives nothing for the bundle's pipeline (no entry point of it reaches the group's index) — a bundle's list is dense, so remove the group from this bundle's :bind-groups", .{ bundle, sym });
                return error.ValidationError;
            };
            try appendU16LE(self.gpa, desc, g.base);
        }
    }

    fn appendRefList(
        self: *Emitter,
        r: *const Reader,
        desc: *std.ArrayList(u8),
        form: NodeIndex,
        bundle: []const u8,
        key: []const u8,
        kind: []const u8,
        id_map: *const IdTable(u16),
    ) Error!void {
        if (r.vectorNodes(form, key)) |elems| {
            try self.checkDescListFits(r, form, bundle, key, elems.len);
            try desc.append(self.gpa, @intCast(elems.len));
            for (elems) |e| {
                const sym = try self.descListSymbol(r, e);
                try appendU16LE(self.gpa, desc, try self.bundleRef(r, form, bundle, kind, sym, id_map));
            }
        } else try desc.append(self.gpa, 0);
    }

    /// Guard a `[count:u8][entry…]` descriptor list against a count that cannot
    /// describe its own body.
    ///
    /// The bundle descriptor is a flat blob with no field framing: the JS reader
    /// takes the count byte and then consumes exactly that many entries
    /// (`gpu-resource-pass-commands.js`). Writing `@min(len, 255)` as the count
    /// while appending ALL of them therefore desyncs everything downstream — the
    /// reader stops at 255, then parses the 256th entry's bytes as the next
    /// field, corrupting the vertex-buffer list, the index buffer, and the draw
    /// PARAMETERS. It emitted a clean exit code and drew garbage.
    ///
    /// Rejecting beats truncating: silently dropping the tail to match the count
    /// is the same silent-cap defect one layer up, and 256 bind groups is far
    /// past what any device accepts anyway, so no real document loses.
    /// A pass's `:vertex-buffers` / `:bind-groups` bind slots 0..N in order, and
    /// the wire carries a slot index in one byte — so the list holds at most 256
    /// names. The schema's ref-list has no `:max-len` (WebGPU's own maxBindGroups
    /// / maxVertexBuffers are device limits, far smaller); this is the wire's
    /// ceiling, refused here instead of at the `@intCast` on the slot.
    fn checkSlotListFits(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8, len: usize) Error!void {
        std.debug.assert(key.len > 0);
        if (len <= 256) return;
        self.diagnose(.sjon, self.locate(r, r.authorNode(form, key) orelse form), "", "':{s}' lists {d} entries, but a slot index is one byte on the wire — at most 256 fit", .{ key, len });
        return error.ValidationError;
    }

    fn checkDescListFits(self: *Emitter, r: *const Reader, form: NodeIndex, bundle: []const u8, key: []const u8, len: usize) Error!void {
        std.debug.assert(key.len > 0);
        if (len <= 255) return;
        self.diagnose(.sjon, self.locate(r, form), "", "render-bundle '{s}': ':{s}' lists {d} entries, but the descriptor encodes its count in ONE byte — at most 255 fit", .{ bundle, key, len });
        return error.ValidationError;
    }

    /// Read a descriptor-list element as a symbol. Every such list is a schema
    /// symbol/cross-ref vector, so a non-symbol element is a broken invariant,
    /// not input — but it is the OTHER way a count can outrun its body (skipping
    /// the element while the count already claimed it), so it fails the emit
    /// instead of continuing. The descriptor is discarded on error, so a
    /// desynced blob is never handed to the builder.
    fn descListSymbol(self: *Emitter, r: *const Reader, elem: NodeIndex) Error![]const u8 {
        return r.elemSymbol(elem) orelse {
            std.debug.assert(false); // schema: descriptor lists hold symbols only
            self.diagnose(.sjon, self.locate(r, elem), "", "internal: a descriptor list element is not a symbol after validation", .{});
            return error.EmitError;
        };
    }

    /// Emit set_index_buffer for the render pass's `:index-buffer`, using the
    /// auto-detected index format recorded when the buffer was `:index-of` a shape.
    fn emitIndexBuffer(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const bname = r.symbol(form, "index-buffer") orelse return;
        const bid = self.tables.buffers.get(bname) orelse return self.unresolvedRef(r, form, "buffer", bname);
        // NOT the `orelse 0` defect `bundleRef` replaces, despite reading like it:
        // `buffer_index_formats` is SPARSE (only buffers that were `:index-of` a
        // shape are in it), and 0 is `mapIndexFormat`'s uint16 — a real default
        // for an absent entry, not a failed lookup encoding slot zero.
        const fmt = self.tables.buffer_index_formats.get(bid) orelse 0;
        self.builder.getEmitter().setIndexBuffer(self.gpa, bid, fmt) catch return error.OutOfMemory;
    }

    /// `Reader.elemU32` / `.elemEval` bound to this emitter's allocator, schema
    /// and `#define` env — the vector-element counterpart of the `evalU32` calls
    /// used for scalar slots. Every numeric vector element goes through one of
    /// these two; reaching for `Reader.elemNumber` directly reintroduces §307
    /// (an expression element silently becoming the `orelse` default).
    fn elemU32(self: *Emitter, r: *const Reader, elem: NodeIndex, default: u32) Error!u32 {
        return r.elemU32(self.gpa, self.schema, &self.env, elem, default) catch |e| self.refuseElem(r, elem, e);
    }

    fn elemF64(self: *Emitter, r: *const Reader, elem: NodeIndex, default: f64) Error!f64 {
        const n = r.elemEval(self.gpa, self.schema, &self.env, elem) catch |e| return self.refuseElem(r, elem, e);
        return n orelse default;
    }

    /// `elemF64` without a default: null for a non-numeric element (the wasm-arg
    /// list mixes builtin symbols and numbers), a located refusal for a
    /// malformed one.
    fn elemF64Opt(self: *Emitter, r: *const Reader, elem: NodeIndex) Error!?f64 {
        return r.elemEval(self.gpa, self.schema, &self.env, elem) catch |e| self.refuseElem(r, elem, e);
    }

    /// `refuseNumericKey` for a vector ELEMENT: the span is the element itself.
    fn refuseElem(self: *Emitter, r: *const Reader, elem: NodeIndex, e: values.EvalError) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return self.refuseNumeric(r, elem, null, e);
    }

    /// Ping-pong pool offset for one slot of a `:*-pool-offsets` vector. Inside
    /// the struct (it used to be a free function) because the element read now
    /// evaluates against the expr env — `:bind-groups-pool-offsets [PHASE 0]`
    /// resolves like any other numeric slot rather than silently reading 0 (§307).
    /// A pool offset names an instance of the pool it is applied to — `offset`
    /// must be below `pool_size`. The wire layer asserts exactly that, and a
    /// `:…-pool-offsets [2]` on a 2-instance pool (an off-by-one) reached the
    /// assert from a validated document. Refused here, located on the element.
    fn checkPoolOffsetFits(self: *Emitter, r: *const Reader, offsets: ?[]const NodeIndex, slot: usize, key: []const u8, name: []const u8, offset: u8, pool_size: u8) Error!void {
        std.debug.assert(pool_size > 0);
        if (offset < pool_size) return;
        const node = if (offsets) |os| (if (slot < os.len) os[slot] else null) else null;
        self.diagnose(.sjon, if (node) |n| self.locate(r, n) else null, "", "':{s}' names instance {d} of '{s}', but its pool has {d} instances (offsets count from 0)", .{ key, offset, name, pool_size });
        return error.ValidationError;
    }

    fn poolOffset(self: *Emitter, r: *const Reader, offsets: ?[]const NodeIndex, slot: usize) Error!u8 {
        const os = offsets orelse return 0;
        if (slot >= os.len) return 0;
        return @intCast(try self.elemBounded(r, os[slot], 0, .byte));
    }

    /// Emit set_viewport / set_scissor_rect for the pass's `:viewport` /
    /// `:scissor-rect` rect vectors. viewport is `[x y w h]` (minDepth/maxDepth
    /// default to f32 0.0/1.0) or `[x y w h minDepth maxDepth]`; scissor is
    /// `[x y w h]` — element-by-element, mirroring the legacy pass-command parse.
    fn emitViewportScissor(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const em = self.builder.getEmitter();
        if (r.vectorNodes(form, "viewport")) |vp| {
            var vals: [4]u32 = .{ 0, 0, 512, 512 };
            for (vp, 0..) |elem, i| {
                if (i >= 4) break;
                vals[i] = try self.elemU32(r, elem, 0);
            }
            // Only the 6-element form carries explicit min/max depth. The wire
            // (and both backends) read those two fields as f32 BITS, so they are
            // evaluated as reals and bit-cast — reading them through `elemU32`
            // put the integer 1 on the wire for `maxDepth 1`, which a backend
            // decoded as 1e-45 (audit 09 C2's neighbour, found on the way).
            const min_d: u32 = if (vp.len >= 5) @bitCast(@as(f32, @floatCast(try self.elemF64(r, vp[4], 0.0)))) else @bitCast(@as(f32, 0.0));
            const max_d: u32 = if (vp.len >= 6) @bitCast(@as(f32, @floatCast(try self.elemF64(r, vp[5], 1.0)))) else @bitCast(@as(f32, 1.0));
            em.setViewport(self.gpa, vals[0], vals[1], vals[2], vals[3], min_d, max_d) catch return error.OutOfMemory;
        }
        if (r.vectorNodes(form, "scissor-rect")) |sc| {
            var vals: [4]u32 = .{ 0, 0, 512, 512 };
            for (sc, 0..) |elem, i| {
                if (i >= 4) break;
                vals[i] = try self.elemU32(r, elem, 0);
            }
            em.setScissorRect(self.gpa, vals[0], vals[1], vals[2], vals[3]) catch return error.OutOfMemory;
        }
    }

    /// Emit a single draw / draw-indexed command from its form node. Shared by the
    /// top-level pass draw and the inner draws of an (occlusion-query …) bracket.
    fn emitDrawForm(self: *Emitter, r: *const Reader, node: NodeIndex) Error!void {
        const em = self.builder.getEmitter();
        // Both arms are hook-emitted now — pass-v1's fullscreen triangle is a
        // `(draw …)`, and `(draw-graph …)` clones the geometry's draw command,
        // whichever of the two it is. Lowered trees are re-validated, so the
        // REQUIRED counts are guaranteed on both origins; their
        // materialized-defaults overlay is not exposed in HostResult (lowered
        // forms read through `empty_overlay`), so every DEFAULTED key reads
        // through `optU32` with the schema's own default beside it. A cloned
        // form carries what the author wrote and nothing else, which is what
        // keeps its descriptor equal to the hand-written twin's.
        if (std.mem.eql(u8, r.head(node), "draw-indexed")) {
            const ic = try self.requiredU32(r, node, "index-count");
            const inst = (try self.optU32(r, node, "instance-count")) orelse 1;
            const fi = (try self.optU32(r, node, "first-index")) orelse 0;
            const bv = (try self.optU32(r, node, "base-vertex")) orelse 0;
            const finst = (try self.optU32(r, node, "first-instance")) orelse 0;
            em.drawIndexed(self.gpa, ic, inst, fi, bv, finst) catch return error.OutOfMemory;
        } else {
            const vc = try self.requiredU32(r, node, "vertex-count");
            const ic = (try self.optU32(r, node, "instance-count")) orelse 1;
            const fv = (try self.optU32(r, node, "first-vertex")) orelse 0;
            const fi = (try self.optU32(r, node, "first-instance")) orelse 0;
            em.draw(self.gpa, vc, ic, fv, fi) catch return error.OutOfMemory;
        }
    }

    /// Emit set_pass_depth_stencil_ops before begin_render_pass when the depth
    /// attachment's (required) ops are not the clear/store pair the opcode's
    /// absence means (matches the legacy path; no-op for the common clear/store case).
    fn emitDepthStencilOps(self: *Emitter, r: *const Reader, da: NodeIndex) Error!void {
        var depth_load: LoadOp = .clear;
        var depth_store: StoreOp = .store;
        var non_default = false;
        if (r.symbol(da, "depth-load-op")) |lo| {
            if (std.mem.eql(u8, lo, "load")) {
                depth_load = .load;
                non_default = true;
            }
        }
        if (r.symbol(da, "depth-store-op")) |so| {
            if (std.mem.eql(u8, so, "discard")) {
                depth_store = .discard;
                non_default = true;
            }
        }
        var stencil_load: LoadOp = .clear;
        var stencil_store: StoreOp = .store;
        if (r.symbol(da, "stencil-load-op")) |lo| {
            if (std.mem.eql(u8, lo, "load")) {
                stencil_load = .load;
                non_default = true;
            }
        }
        if (r.symbol(da, "stencil-store-op")) |so| {
            if (std.mem.eql(u8, so, "discard")) {
                stencil_store = .discard;
                non_default = true;
            }
        }
        if (!non_default) return;
        self.builder.getEmitter().setPassDepthStencilOps(self.gpa, depth_load, depth_store, stencil_load, stencil_store) catch return error.OutOfMemory;
    }

    /// Emit set_pass_clear_values before begin_render_pass when the depth
    /// attachment authors a non-default :depth-clear-value / :stencil-clear-value
    /// (runtime defaults: depth 1.0, stencil 0 — no opcode for the common case,
    /// keeping unauthored payloads byte-identical).
    fn emitPassClearValues(self: *Emitter, r: *const Reader, da: NodeIndex) Error!void {
        const depth_clear: f32 = if (try self.optF64(r, da, "depth-clear-value")) |d| @floatCast(d) else 1.0;
        const stencil_clear: u32 = (try self.optU32(r, da, "stencil-clear-value")) orelse 0;
        if (depth_clear == 1.0 and stencil_clear == 0) return;
        std.debug.assert(depth_clear >= 0.0 and depth_clear <= 1.0); // schema type is unorm
        self.builder.getEmitter().setPassClearValues(self.gpa, @bitCast(depth_clear), stencil_clear) catch return error.OutOfMemory;
    }

    fn emitComputePass(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        const pass_id = try self.allocPassId(r, form, name, .compute);

        const em = self.builder.getEmitter();
        const desc_id = self.builder.addData(self.gpa, "{}") catch return error.OutOfMemory;
        em.definePass(self.gpa, pass_id, .compute, desc_id.toInt()) catch return error.OutOfMemory;
        em.beginComputePass(self.gpa) catch return error.OutOfMemory;

        if (r.symbol(form, "pipeline")) |p| {
            const pid = self.tables.pipelines.get(p) orelse return self.unresolvedRef(r, form, "pipeline", p);
            em.setPipeline(self.gpa, pid) catch return error.OutOfMemory;
        }
        try self.emitBindGroups(r, form);

        try self.emitDispatches(r, form, name);

        em.endPass(self.gpa) catch return error.OutOfMemory;
        em.endPassDef(self.gpa) catch return error.OutOfMemory;
    }

    /// Emit the compute pass's `(dispatch …)` / `(dispatch-indirect …)` commands
    /// in DOCUMENT order — the same walk the render pass does over its draws.
    ///
    /// This replaced a precedence rule over three keys: indirect beat the 3-D
    /// `:dispatch [x y z]` beat the scalar `:dispatch-workgroups N`. A pass that
    /// stated two dispatched once, silently, and which one it was depended on a
    /// ranking written nowhere the author could see. The head-set's
    /// `:min-children 1` (D8) makes the zero-command case a validator reject, so
    /// there is no default dispatch left to fall through to either.
    fn emitDispatches(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: called on a compute-pass form
        std.debug.assert(name.len > 0);
        const em = self.builder.getEmitter();
        var commands: u32 = 0;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "dispatch")) {
                const d = try self.requiredVector(r, c, "workgroups");
                std.debug.assert(d.len >= 1 and d.len <= 3); // schema: 1..3 elements
                const dx: u32 = try self.elemU32(r, d[0], 1);
                const dy: u32 = if (d.len > 1) try self.elemU32(r, d[1], 1) else 1;
                const dz: u32 = if (d.len > 2) try self.elemU32(r, d[2], 1) else 1;
                em.dispatch(self.gpa, dx, dy, dz) catch return error.OutOfMemory;
            } else if (std.mem.eql(u8, head, "dispatch-indirect")) {
                const bname = try self.requiredSymbol(r, c, "buffer");
                const bid = self.tables.buffers.get(bname) orelse return self.unresolvedRef(r, c, "buffer", bname);
                const offset = (try self.optU32(r, c, "offset")) orelse 0;
                em.dispatchIndirect(self.gpa, bid, offset) catch return error.OutOfMemory;
            } else continue;
            commands += 1;
            try self.checkCommandsFit(r, form, name, "compute-pass", commands);
        }
        std.debug.assert(commands >= 1); // post: the head-set floor holds
    }

    fn emitFrame(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const name = try self.requiredSymbol(r, form, "name");
        // The one id space outside `IdTable.reserve`'s exhaustion check, so the
        // cap is stated here: past `DEFAULT_MAX_FRAMES` the shipping executor's
        // frame scan stops indexing (a silent drop the browser sees and the
        // native preview does not — `allocPassId`'s reasoning for passes), and
        // at 65,536 the u16 id would wrap. Refused, located, like a pass.
        if (self.next_frame_id >= bytecode.DEFAULT_MAX_FRAMES) {
            self.diagnose(.sjon, self.locate(r, form), "", "frame '{s}' is frame #{d}, but the browser executor indexes at most {d} frames — frames beyond that are silently dropped at load", .{ name, @as(u32, self.next_frame_id) + 1, bytecode.DEFAULT_MAX_FRAMES });
            return error.ValidationError;
        }
        const frame_id = self.next_frame_id;
        self.next_frame_id += 1;
        // More than one `(frame …)` is the fact the static writers cannot
        // represent: both run the whole payload once through `execute_all`, so
        // the capture holds every frame back to back but replays one recorded
        // stream and cannot select a frame at run time. The general executor
        // runs and selects every frame. A one-frame document stays on the
        // single-frame row.
        if (self.next_frame_id > 1) self.noteSelectionFact(.frame_structure_multi);
        // Synthetic once-passes for `:init` queues are DEFINED before the first
        // define_frame: their bodies are queue actions replayed by
        // exec_pass_once, so they belong to the init region by construction.
        try self.prepareOnceInitPasses();
        const name_id = self.builder.internString(self.gpa, name) catch return error.OutOfMemory;
        const em = self.builder.getEmitter();
        em.defineFrame(self.gpa, frame_id, name_id.toInt()) catch return error.OutOfMemory;

        try self.emitFrameInit(r, form, name);
        try self.emitFrameSteps(r, form, "before");
        try self.emitFrameSteps(r, form, "perform");

        em.submit(self.gpa) catch return error.OutOfMemory;
        em.endFrame(self.gpa) catch return error.OutOfMemory;
    }

    // ----------------------------------------------------------------------
    // Shared helpers
    // ----------------------------------------------------------------------

    /// Collect the form-side facts VGPU-09's one-time validation joins. Runs
    /// before any phase so a refusal is reported before an opcode is written;
    /// ids are irrelevant here (names are one namespace and already resolved
    /// by SJON's cross-refs).
    fn collectOnceInitCtx(self: *Emitter, ctx: *OnceInitCtx) Error!void {
        try self.collectOnceInitCtxTree(&self.src, self.result.data_forest, ctx);
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            try self.collectOnceInitCtxTree(&self.low, lt.root, ctx);
        }
    }

    fn collectOnceInitCtxTree(self: *Emitter, r: *const Reader, nodes: []const NodeIndex, ctx: *OnceInitCtx) Error!void {
        for (nodes) |idx| {
            if (r.tree.tagOf(idx) != .form) continue;
            const head = r.head(idx);
            const name = r.symbol(idx, "name") orelse continue;
            if (std.mem.eql(u8, head, "render-pass")) {
                try ctx.render_passes.put(self.gpa, name, .{ .reader = r, .idx = idx });
                try ctx.passes.put(self.gpa, name, {});
            } else if (std.mem.eql(u8, head, "compute-pass")) {
                try ctx.passes.put(self.gpa, name, {});
                try ctx.compute_passes.put(self.gpa, name, .{ .reader = r, .idx = idx });
            } else if (std.mem.eql(u8, head, "bind-group")) {
                try ctx.bind_groups.put(self.gpa, name, .{ .reader = r, .idx = idx });
            } else if (std.mem.eql(u8, head, "bind-group-layout")) {
                try ctx.bind_group_layouts.put(self.gpa, name, .{ .reader = r, .idx = idx });
            } else if (std.mem.eql(u8, head, "render-bundle")) {
                try ctx.render_bundles.put(self.gpa, name, .{ .reader = r, .idx = idx });
            } else if (std.mem.eql(u8, head, "data")) {
                // The form's own file slot wins (the schema's exclusive group
                // forbids a second source). Otherwise a positional child form
                // with a schema file slot (`bytes`, `wasm-data`) supplies it.
                if (self.onceInitSchemaFileKey("data")) |key| {
                    if (r.string(idx, key)) |file| {
                        try ctx.source_files.put(self.gpa, name, .{
                            .reader = r,
                            .node = r.authorNode(idx, key) orelse idx,
                            .path = file,
                            .owner = "data",
                        });
                    } else {
                        for (r.children(idx)) |c| {
                            if (r.tree.tagOf(c) != .form) continue;
                            const child_head = r.head(c);
                            const child_key = self.onceInitSchemaFileKey(child_head) orelse continue;
                            const file = r.string(c, child_key) orelse continue;
                            try ctx.source_files.put(self.gpa, name, .{
                                .reader = r,
                                .node = r.authorNode(c, child_key) orelse c,
                                .path = file,
                                .owner = child_head,
                            });
                            break;
                        }
                    }
                }
            } else if (std.mem.eql(u8, head, "wasm-call")) {
                if (self.onceInitSchemaFileKey("wasm-call")) |key| {
                    if (r.string(idx, key)) |file| {
                        try ctx.source_files.put(self.gpa, name, .{
                            .reader = r,
                            .node = r.authorNode(idx, key) orelse idx,
                            .path = file,
                            .owner = "wasm-call",
                        });
                    }
                }
            } else if (std.mem.eql(u8, head, "image-bitmap")) {
                if (r.symbol(idx, "data")) |data| {
                    try ctx.bitmap_data.put(self.gpa, name, data);
                }
            } else if (std.mem.eql(u8, head, "texture")) {
                if (r.symbol(idx, "size")) |size| {
                    if (std.mem.eql(u8, size, "canvas")) try ctx.canvas_textures.put(self.gpa, name, {});
                }
                if (r.vectorNodes(idx, "usage")) |usage| {
                    for (usage) |u| {
                        const member = r.elemSymbol(u) orelse continue;
                        if (!std.mem.eql(u8, member, "storage-binding")) continue;
                        try ctx.storage_textures.put(self.gpa, name, {});
                        break;
                    }
                }
                if (r.authorNode(idx, "pool") != null) {
                    try ctx.pooled_textures.put(self.gpa, name, {});
                }
            } else if (std.mem.eql(u8, head, "texture-view")) {
                if (r.symbol(idx, "texture")) |tex| {
                    try ctx.texture_views.put(self.gpa, name, tex);
                }
            }
        }
    }

    /// The schema-declared non-list file key on `head`, if any. Upload-source
    /// families are not enumerated from memory: every family comes from the
    /// manifest's `file-path` slots, so a source form added to the schema with
    /// a `:file` key joins the one-time probe with no emitter edit.
    fn onceInitSchemaFileKey(self: *const Emitter, head: []const u8) ?[]const u8 {
        var keys: [MAX_FILE_KEYS]FileKey = undefined;
        const n = collectFileKeys(self.result.schema.plugins, &keys);
        for (keys[0..n]) |k| {
            if (k.list) continue;
            if (std.mem.eql(u8, k.form, head)) return k.key;
        }
        return null;
    }

    /// VGPU-09: validate every frame's one-time `:init` list before any
    /// opcode is emitted, then check every recurring list for a step that is
    /// also one-time. Both halves are the same promise — a step named in
    /// `:init` runs once per loaded payload — so a second lifecycle use is a
    /// located refusal, never a warning.
    ///
    /// Every refusal carries its own code, the authored step's name and the
    /// offending key; the JSON/squiggle channel gets all three.
    fn validateOnceInit(self: *Emitter) Error!void {
        var ctx: OnceInitCtx = .{};
        defer ctx.deinit(self.gpa);
        try self.collectOnceInitCtx(&ctx);

        // Every init leaf in the document, by name. Names are one namespace,
        // so a name is the step's identity for the cross-frame recurring scan.
        var init_names: std.StringHashMapUnmanaged(void) = .empty;
        defer init_names.deinit(self.gpa);

        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), "frame")) continue;
            try self.validateOnceInitFrame(ref.reader, ref.idx, &ctx, &init_names);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "frame")) continue;
                try self.validateOnceInitFrame(&self.low, idx, &ctx, &init_names);
            }
        }

        // A one-time step may not also run from :before/:perform — directly,
        // through a group, or (worse) under a guard. The scan covers the whole
        // document, so a pass shared by two frames' :init stays legal while a
        // pass that frame B performs is refused.
        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), "frame")) continue;
            try self.checkOnceInitRecurring(ref.reader, ref.idx, &init_names);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "frame")) continue;
                try self.checkOnceInitRecurring(&self.low, idx, &init_names);
            }
        }
    }

    /// Expand one frame's `:init` through named groups, validate every leaf,
    /// and remember the flattened order for emission.
    fn validateOnceInitFrame(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        ctx: *const OnceInitCtx,
        init_names: *std.StringHashMapUnmanaged(void),
    ) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: a frame form
        const frame = r.symbol(form, "name") orelse return;
        const root = r.vectorNodes(form, "init") orelse return;
        if (root.len == 0 or self.once_init_leaves.contains(frame)) return;

        var stack: std.ArrayList(OnceInitExpFrame) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, .{ .r = r, .steps = root });

        var leaves: std.ArrayList(OnceInitLeaf) = .empty;
        defer leaves.deinit(self.gpa);
        var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer seen.deinit(self.gpa);

        // The walk budget below is AUTHOR-REACHABLE: the authored caps alone
        // (2,048 root entries, 2,048 flattened leaves, eight group levels) do
        // not bound the number of worklist iterations, because a group may be
        // named many times and costs a visit plus a pop each time. Keep the
        // last step walked so the exhaustion refusal names a real step and key.
        var last_node: NodeIndex = form;
        // The node and the reader that owns it travel together: a group frame
        // may read a DIFFERENT tree than the frame that named the group (a
        // lowered graph group is `self.low`), and `locate` resolves the node
        // against the reader's tree.
        var last_reader: *const Reader = r;
        var last_name: []const u8 = frame;
        var last_key: []const u8 = ":init";

        for (0..MAX_FRAME_STEPS + 2 * MAX_EXPANSION_DEPTH + 2) |_| {
            const top = &stack.items[stack.items.len - 1];
            if (top.at == top.steps.len) {
                _ = stack.pop();
                if (stack.items.len == 0) break;
                continue;
            }
            const node = top.steps[top.at];
            const sr = top.r;
            top.at += 1;
            const sname = sr.elemSymbol(node) orelse continue;
            const via: []const u8 = if (top.group == null) sname else top.via;
            last_node = node;
            last_reader = sr;
            last_name = sname;
            last_key = if (top.group == null) ":init" else ":perform";

            if (try self.onceInitStepKind(ctx, sname)) |kind| {
                try self.addOnceInitLeaf(&leaves, &seen, frame, sname, kind, via, sr, node, init_names);
                if (leaves.items.len > MAX_FRAME_STEPS) {
                    self.diagnoseCode("once_init_too_many", .sjon, self.locate(sr, node), "", "frame '{s}': one-time step '{s}' takes ':init' past {d} steps (reached through {s}) — the 64 KB command buffer cannot describe them all", .{ frame, sname, MAX_FRAME_STEPS, last_key });
                    return error.ValidationError;
                }
                continue;
            }
            try self.pushOnceInitGroup(&stack, sname, sr, node, via);
        } else {
            self.diagnoseCode("once_init_exhausted", .sjon, self.locate(last_reader, last_node), "", "frame '{s}': one-time step '{s}' at {s}: the ':init' expansion did not finish within the emitter's {d}-iteration walk budget — a legal fan-out of named groups can exceed it, so the budget is a refusal, not an invariant; name fewer group references, or flatten the repeated ones", .{ frame, last_name, last_key, MAX_FRAME_STEPS + 2 * MAX_EXPANSION_DEPTH + 2 });
            return error.ValidationError;
        }

        if (leaves.items.len == 0) return;
        {
            // `toOwnedSlice` transfers the buffer; if the map insert fails the
            // slice would otherwise be the one allocation the errdefer chain
            // does not know about (the OOM sweep found exactly this).
            const owned = try leaves.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(owned);
            try self.once_init_leaves.put(self.gpa, frame, owned);
        }
    }

    /// Resolve one `:init` symbol to a pass or queue leaf, running the leaf's
    /// checks. Null means it is not a leaf (a group, or a name the validator
    /// already refused); the caller then tries the group branch.
    fn onceInitStepKind(self: *Emitter, ctx: *const OnceInitCtx, name: []const u8) Error!?OnceInitKind {
        std.debug.assert(name.len > 0); // pre: a resolved step name
        if (ctx.passes.contains(name)) {
            if (ctx.render_passes.get(name)) |pref| {
                try self.checkOnceInitRenderPass(ctx, pref.reader, pref.idx, name);
            } else if (ctx.compute_passes.get(name)) |pref| {
                try self.checkOnceInitPassBindings(ctx, pref.reader, pref.idx, name, "compute-pass");
            }
            return .pass;
        }
        if (self.tables.queue_actions.get(name)) |queue| {
            try self.checkOnceInitQueue(ctx, queue.reader, queue.idx, name);
            return .queue;
        }
        return null;
    }

    /// Push a named group's `:perform` list, refusing a guard, a cycle, and
    /// the authored/physical depth bounds before the walk can loop or overrun.
    fn pushOnceInitGroup(
        self: *Emitter,
        stack: *std.ArrayList(OnceInitExpFrame),
        name: []const u8,
        r: *const Reader,
        node: NodeIndex,
        via: []const u8,
    ) Error!void {
        std.debug.assert(name.len > 0); // pre: a resolved group name
        const group = self.tables.step_groups.get(name) orelse return;
        const key: []const u8 = if (stack.items.len == 1) ":init" else ":perform";
        if (self.onceGroupGuardKey(group.ref)) |guard_key| {
            var nbuf: [96]u8 = undefined;
            const shown = self.authorGroupName(name, &nbuf);
            self.diagnoseCode("once_guarded_step", .sjon, self.locate(r, node), "", "one-time group '{s}' carries {s} — a guard can run its steps zero times or many times, which contradicts one-time; remove the guard, or move the group to :before/:perform", .{ shown, guard_key });
            return error.ValidationError;
        }
        // A group already on the expansion stack is the loop closing.
        for (stack.items) |f| {
            const gn = f.group orelse continue;
            if (!std.mem.eql(u8, gn, name)) continue;
            var chain: std.ArrayList(u8) = .empty;
            defer chain.deinit(self.gpa);
            for (stack.items) |g| {
                const gname = g.group orelse continue;
                if (chain.items.len != 0) chain.appendSlice(self.gpa, " → ") catch return error.OutOfMemory;
                var cbuf: [96]u8 = undefined;
                chain.appendSlice(self.gpa, self.authorGroupName(gname, &cbuf)) catch return error.OutOfMemory;
            }
            if (chain.items.len != 0) chain.appendSlice(self.gpa, " → ") catch return error.OutOfMemory;
            var sbuf: [96]u8 = undefined;
            chain.appendSlice(self.gpa, self.authorGroupName(name, &sbuf)) catch return error.OutOfMemory;
            self.diagnoseCode("once_cycle", .sjon, self.locate(r, node), "", "one-time step '{s}' names its way back to itself at :perform — {s}; a group named in :init is inlined, so this chain has no expansion", .{ name, chain.items });
            return error.ValidationError;
        }
        if (group.authored) {
            var authored_levels: usize = 0;
            for (stack.items) |f| {
                if (f.group != null and f.authored) authored_levels += 1;
            }
            if (authored_levels == MAX_STEP_GROUP_DEPTH) {
                var nbuf: [96]u8 = undefined;
                self.diagnoseCode("once_init_too_deep", .sjon, self.locate(r, node), "", "one-time group '{s}' at {s} would nest more than {d} authored groups deep — split the chain, or lift the shared steps into the frame", .{ self.authorGroupName(name, &nbuf), key, MAX_STEP_GROUP_DEPTH });
                return error.ValidationError;
            }
        }
        if (stack.items.len == MAX_EXPANSION_DEPTH) {
            self.diagnose(.sjon, self.locate(r, node), "", "one-time step '{s}' at {s}: the expansion stack reached the emitter's physical depth bound — an internal invariant, not a document-refusable limit", .{ name, key });
            return error.ValidationError;
        }
        const inner = group.ref.reader.vectorNodes(group.ref.idx, "perform") orelse &.{};
        try stack.append(self.gpa, .{
            .r = group.ref.reader,
            .steps = inner,
            .group = name,
            .via = via,
            .authored = group.authored,
        });
    }

    /// Record one resolved one-time leaf: a duplicate is refused here, before
    /// any opcode can be emitted for either naming.
    fn addOnceInitLeaf(
        self: *Emitter,
        leaves: *std.ArrayList(OnceInitLeaf),
        seen: *std.StringHashMapUnmanaged([]const u8),
        frame: []const u8,
        name: []const u8,
        kind: OnceInitKind,
        via: []const u8,
        r: *const Reader,
        node: NodeIndex,
        init_names: *std.StringHashMapUnmanaged(void),
    ) Error!void {
        std.debug.assert(name.len > 0); // pre: a resolved step name
        if (seen.get(name)) |prior| {
            self.diagnoseCode("once_duplicate_step", .sjon, self.locate(r, node), "", "one-time step '{s}' is reached twice in frame '{s}' at :init — through '{s}' and again through '{s}'; a one-time step runs once per loaded payload, so the second naming can never run", .{ name, frame, prior, via });
            return error.ValidationError;
        }
        try seen.put(self.gpa, name, via);
        try leaves.append(self.gpa, .{ .name = name, .kind = kind });
        if (!init_names.contains(name)) try init_names.put(self.gpa, name, {});
    }

    /// A render pass named in `:init` must not write or resolve into the
    /// canvas: `context-current-texture` is the current frame's swapchain view,
    /// and Slice 1 has no resize contract that could re-run a one-time pass.
    fn checkOnceInitRenderPass(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        // Attachments are not the only canvas route: a render pass can also
        // bind a storage texture through its bind groups. The same destination
        // rule applies (with the pooled `:ping-pong` feedback-seed exception).
        try self.checkOnceInitPassBindings(ctx, r, form, name, "render-pass");
        const keys = [_][]const u8{ "view", "resolve-target" };
        var it = r.childrenWithHead(form, "color-attachment");
        while (it.next()) |att| {
            for (keys) |key| {
                const view = r.symbol(att, key) orelse continue;
                const node = r.authorNode(att, key) orelse att;
                if (std.mem.eql(u8, view, "context-current-texture")) {
                    self.diagnoseCode("once_canvas_target", .sjon, self.locate(r, node), "", "one-time render-pass '{s}': :{s} names context-current-texture — the canvas is redrawn every frame and cannot be filled once; target an offscreen (texture …) instead", .{ name, key });
                    return error.ValidationError;
                }
                try self.checkOnceInitBoundTarget(ctx, r, node, name, key, view);
            }
        }
        if (r.child(form, "depth-stencil-attachment")) |da| {
            if (r.symbol(da, "view")) |view| {
                const node = r.authorNode(da, "view") orelse da;
                if (std.mem.eql(u8, view, "context-current-texture")) {
                    self.diagnoseCode("once_canvas_target", .sjon, self.locate(r, node), "", "one-time render-pass '{s}': :view names context-current-texture — a depth/stencil attachment is never the canvas", .{name});
                    return error.ValidationError;
                }
                try self.checkOnceInitBoundTarget(ctx, r, node, name, "view", view);
            }
        }
    }

    /// A pass has no attachment-only story for storage textures: a texture it
    /// writes can arrive through a bind group (render and compute passes both).
    /// A canvas-sized storage texture there is recreated on resize, so a
    /// one-time write would be stale after the first resize. Only a binding
    /// that can write is refused: `storage-binding` usage, or an explicit
    /// bind-group-layout entry that declares `(storage-texture …)`. A pooled
    /// target bound with `:ping-pong` is the documented feedback seed.
    fn checkOnceInitPassBindings(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8, kind: []const u8) Error!void {
        try self.checkOnceInitBindGroupRefs(ctx, r, form, name, kind, null);
        // A render pass's `:execute-bundles` is a SECOND binding route: the
        // bundle records its own `:bind-groups`, and a pass that only replays
        // bundles carries none of its own. Traverse each replayed bundle and
        // apply the identical rule, or a canvas-sized storage destination
        // escapes `once_canvas_bound` through the accepted bundle path.
        if (!std.mem.eql(u8, kind, "render-pass")) return;
        const bundles = r.vectorNodes(form, "execute-bundles") orelse return;
        for (bundles) |b| {
            const bname = r.elemSymbol(b) orelse continue;
            const bundle = ctx.render_bundles.get(bname) orelse continue;
            try self.checkOnceInitBindGroupRefs(ctx, bundle.reader, bundle.idx, name, "render-bundle", bname);
        }
    }

    /// The shared bind-group walk: `form` owns the `:bind-groups` list; `name`
    /// is the authored `:init` step the message must name; `kind` says which
    /// form carries the list; `bundle` names the render bundle when the list
    /// belongs to one (so the author sees the second hop).
    fn checkOnceInitBindGroupRefs(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8, kind: []const u8, bundle: ?[]const u8) Error!void {
        const groups = r.vectorNodes(form, "bind-groups") orelse return;
        for (groups) |g| {
            const gname = r.elemSymbol(g) orelse continue;
            const group = ctx.bind_groups.get(gname) orelse continue;
            var it = group.reader.childrenWithHead(group.idx, "entry");
            while (it.next()) |entry| {
                const binding: u32 = @intFromFloat(group.reader.number(entry, "binding") orelse 0);
                const keys = [_][]const u8{ "texture", "texture-view" };
                for (keys) |key| {
                    const target = group.reader.symbol(entry, key) orelse continue;
                    if (!self.onceInitIsCanvasBound(ctx, target)) continue;
                    if (!self.onceInitIsStorageBound(ctx, target) and
                        !self.onceInitStorageLayoutEntry(ctx, group, binding)) continue;
                    // A pooled target bound with `:ping-pong` is a feedback
                    // seed: the plan's long-tail supports pools touched by
                    // init, and `pass :init` lowers to exactly this shape.
                    if (group.reader.authorNode(entry, "ping-pong") != null and
                        self.onceInitIsPooled(ctx, target)) continue;
                    const node = group.reader.authorNode(entry, key) orelse entry;
                    if (bundle) |bname| {
                        if (ctx.texture_views.get(target)) |texture| {
                            self.diagnoseCode("once_canvas_bound", .sjon, self.locate(group.reader, node), "", "one-time render-pass '{s}': render-bundle '{s}' binding {d} :{s} '{s}' (texture '{s}') is canvas-sized (:size canvas) — the runtime recreates it on resize, so a one-time write through the bundle would be stale after the first resize; use a fixed size, or keep the step recurring", .{ name, bname, binding, key, target, texture });
                        } else {
                            self.diagnoseCode("once_canvas_bound", .sjon, self.locate(group.reader, node), "", "one-time render-pass '{s}': render-bundle '{s}' binding {d} :{s} '{s}' is canvas-sized (:size canvas) — the runtime recreates it on resize, so a one-time write through the bundle would be stale after the first resize; use a fixed size, or keep the step recurring", .{ name, bname, binding, key, target });
                        }
                    } else if (ctx.texture_views.get(target)) |texture| {
                        self.diagnoseCode("once_canvas_bound", .sjon, self.locate(group.reader, node), "", "one-time {s} '{s}': binding {d} :{s} '{s}' (texture '{s}') is canvas-sized (:size canvas) — the runtime recreates it on resize, so a one-time write into it would be stale after the first resize; use a fixed size, or keep the step recurring", .{ kind, name, binding, key, target, texture });
                    } else {
                        self.diagnoseCode("once_canvas_bound", .sjon, self.locate(group.reader, node), "", "one-time {s} '{s}': binding {d} :{s} '{s}' is canvas-sized (:size canvas) — the runtime recreates it on resize, so a one-time write into it would be stale after the first resize; use a fixed size, or keep the step recurring", .{ kind, name, binding, key, target });
                    }
                    return error.ValidationError;
                }
            }
        }
    }

    /// Does the group's explicit `(bind-group-layout …)` declare a
    /// `(storage-texture …)` at `binding`? A pipeline `:layout`'s auto layout
    /// is not introspected here; the texture's `storage-binding` usage is the
    /// fallback signal for that arm.
    fn onceInitStorageLayoutEntry(self: *const Emitter, ctx: *const OnceInitCtx, group: FormRef, binding: u32) bool {
        _ = self;
        const layout_name = group.reader.symbol(group.idx, "layout") orelse return false;
        const layout = ctx.bind_group_layouts.get(layout_name) orelse return false;
        var it = layout.reader.childrenWithHead(layout.idx, "entry");
        while (it.next()) |entry| {
            const b: u32 = @intFromFloat(layout.reader.number(entry, "binding") orelse 0);
            if (b != binding) continue;
            return layout.reader.child(entry, "storage-texture") != null;
        }
        return false;
    }

    /// A target whose texture tracks the canvas (`:size canvas`) is rebuilt on
    /// resize, so a pass that fills it once would be stale after the first
    /// resize. Slice 1 refuses it like the canvas itself. A `(texture-view …)`
    /// is followed to its source texture.
    fn checkOnceInitBoundTarget(
        self: *Emitter,
        ctx: *const OnceInitCtx,
        r: *const Reader,
        node: NodeIndex,
        step: []const u8,
        key: []const u8,
        target: []const u8,
    ) Error!void {
        if (!self.onceInitIsCanvasBound(ctx, target)) return;
        self.diagnoseCode("once_canvas_bound", .sjon, self.locate(r, node), "", "one-time step '{s}': :{s} '{s}' is canvas-sized (:size canvas) — the runtime recreates it on resize, so a one-time write into it would be stale after the first resize; use a fixed size, or keep the step recurring", .{ step, key, target });
        return error.ValidationError;
    }

    fn onceInitIsCanvasBound(self: *const Emitter, ctx: *const OnceInitCtx, name: []const u8) bool {
        _ = self;
        if (ctx.canvas_textures.contains(name)) return true;
        if (ctx.texture_views.get(name)) |tex| return ctx.canvas_textures.contains(tex);
        return false;
    }

    /// The writable counterpart of `onceInitIsCanvasBound`: a storage-binding
    /// texture, or a view whose source texture is one.
    fn onceInitIsStorageBound(self: *const Emitter, ctx: *const OnceInitCtx, name: []const u8) bool {
        _ = self;
        if (ctx.storage_textures.contains(name)) return true;
        if (ctx.texture_views.get(name)) |tex| return ctx.storage_textures.contains(tex);
        return false;
    }

    /// Is the bound texture (or the view's source texture) pooled?
    fn onceInitIsPooled(self: *const Emitter, ctx: *const OnceInitCtx, name: []const u8) bool {
        _ = self;
        if (ctx.pooled_textures.contains(name)) return true;
        if (ctx.texture_views.get(name)) |tex| return ctx.pooled_textures.contains(tex);
        return false;
    }

    /// Every refusal a queue named in `:init` can earn, before its actions are
    /// lowered into the synthetic once-pass: canvas endpoints, an asset the
    /// compiler could not read, and the generated pass name.
    fn checkOnceInitQueue(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        try self.checkOnceInitQueueCanvas(ctx, r, form, name);
        try self.checkOnceInitQueueRuntimeInputs(ctx, r, form, name);
        try self.checkOnceInitQueueAssets(ctx, r, form, name);
        try self.checkOnceInitQueueName(r, form, name);
    }

    /// A one-time queue may not write a runtime-provided input source.
    ///
    /// `pngine-inputs`, `scene-time-inputs`, `pngine-frame-inputs` and
    /// `pointer-inputs` are per-frame by nature: the player rewrites the window
    /// every frame with time, canvas size, a frame counter or pointer state.
    /// The queue lowering would put `write_time_uniform` / `write_pointer_uniform`
    /// inside the synthetic once-pass, where the shipping executor's
    /// `executePassBody` only SKIPS the operands (executeOpcode returns them
    /// unexecuted) while the reference dispatcher executes the write — the two
    /// runtimes would diverge, and only the reference-only tests would see the
    /// write. Refusing the source keeps that lowering unreachable: a one-time
    /// write of a value the runtime is about to overwrite would freeze the first
    /// frame's window forever, so the honest answer is a located refusal.
    ///
    /// `control-inputs` is deliberately NOT here: it lowers to `write_controls`,
    /// which `executePassBody` routes to the core handler and executes, so a
    /// one-time controls write is supported by both runtimes.
    fn checkOnceInitQueueRuntimeInputs(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        _ = ctx;
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            if (!std.mem.eql(u8, r.head(c), "write-buffer")) continue;
            const data = r.symbol(c, "data") orelse continue;
            const source = values.mapDataSource(data) orelse continue;
            const window = switch (source) {
                .time_uniform => "time/canvas",
                .pointer_uniform => "pointer",
            };
            const node = r.authorNode(c, "data") orelse c;
            self.diagnoseCode("once_runtime_inputs", .sjon, self.locate(r, node), "", "one-time queue '{s}': :data '{s}' is a runtime-provided {s} window the player rewrites every frame — a one-time write would freeze a value the runtime is about to overwrite; name the step in :before/:perform instead", .{ name, data, window });
            return error.ValidationError;
        }
    }

    /// A one-time queue action may not target, or copy from, the canvas. The
    /// recurring checks already refuse a canvas write-texture/copy destination;
    /// this one runs earlier so the diagnostic names the one-time reason and
    /// covers a canvas SOURCE copy too (Slice 1 has no canvas-resize contract).
    fn checkOnceInitQueueCanvas(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "write-texture")) {
                if (r.symbol(c, "texture")) |tex| {
                    const node = r.authorNode(c, "texture") orelse c;
                    if (std.mem.eql(u8, tex, "context-current-texture")) {
                        self.diagnoseCode("once_canvas_target", .sjon, self.locate(r, node), "", "one-time queue '{s}': :texture names context-current-texture — the canvas is per-frame; write into a declared (texture …) instead", .{name});
                        return error.ValidationError;
                    }
                    try self.checkOnceInitBoundTarget(ctx, r, node, name, "texture", tex);
                }
                continue;
            }
            if (std.mem.eql(u8, head, "copy-external-image-to-texture")) {
                try self.checkOnceInitCanvasEndpoint(ctx, r, c, name, "destination", "texture");
                continue;
            }
            if (std.mem.eql(u8, head, "copy-texture-to-buffer")) {
                try self.checkOnceInitCanvasEndpoint(ctx, r, c, name, "source", "texture");
            } else if (std.mem.eql(u8, head, "copy-buffer-to-texture")) {
                try self.checkOnceInitCanvasEndpoint(ctx, r, c, name, "destination", "texture");
            } else if (std.mem.eql(u8, head, "copy-texture-to-texture")) {
                try self.checkOnceInitCanvasEndpoint(ctx, r, c, name, "source", "texture");
                try self.checkOnceInitCanvasEndpoint(ctx, r, c, name, "destination", "texture");
            }
        }
    }

    /// The shared copy-endpoint half of `checkOnceInitQueueCanvas`: a nested
    /// `(source :texture …)` / `(destination :texture …)` naming the canvas is
    /// refused at its `:key`.
    fn checkOnceInitCanvasEndpoint(
        self: *Emitter,
        ctx: *const OnceInitCtx,
        r: *const Reader,
        action: NodeIndex,
        step: []const u8,
        endpoint: []const u8,
        key: []const u8,
    ) Error!void {
        const end = r.child(action, endpoint) orelse return;
        const value = r.symbol(end, key) orelse return;
        const node = r.authorNode(end, key) orelse end;
        if (std.mem.eql(u8, value, "context-current-texture")) {
            self.diagnoseCode("once_canvas_target", .sjon, self.locate(r, node), "", "one-time queue '{s}': :{s} :{s} names context-current-texture — a canvas copy cannot run once per load; Slice 1 refuses it until resize semantics exist", .{ step, endpoint, key });
            return error.ValidationError;
        }
        try self.checkOnceInitBoundTarget(ctx, r, node, step, key, value);
    }

    /// A one-time upload's source must be readable at compile time. The file
    /// pass already tried every schema file slot; this names the QUEUE that
    /// consumes the unreadable bytes, which is the step the author edits. Every
    /// accepted source family is in `ctx.source_files` — a direct
    /// `(data :file …)`, a positional `(bytes :file …)`, a positional
    /// `(wasm-data :file …)`, or a `(wasm-call :file …)` — so none can fall
    /// through to the generic file error.
    fn checkOnceInitQueueAssets(self: *Emitter, ctx: *const OnceInitCtx, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        for (r.children(form)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "write-buffer") or std.mem.eql(u8, head, "write-texture")) {
                const data = r.symbol(c, "data") orelse continue;
                try self.checkOnceInitUploadSource(ctx, name, "data", data, null);
                continue;
            }
            if (std.mem.eql(u8, head, "copy-external-image-to-texture")) {
                const src = r.child(c, "source") orelse continue;
                const image = r.symbol(src, "image") orelse continue;
                const data = ctx.bitmap_data.get(image) orelse continue;
                try self.checkOnceInitUploadSource(ctx, name, "image", data, image);
            }
        }
    }

    /// Refuse one upload source whose file the compiler cannot read, naming
    /// the queue, the key that consumed it and the family that held the path.
    fn checkOnceInitUploadSource(
        self: *Emitter,
        ctx: *const OnceInitCtx,
        queue: []const u8,
        key: []const u8,
        source: []const u8,
        image: ?[]const u8,
    ) Error!void {
        const src = ctx.source_files.get(source) orelse return;
        const read_err = (try self.onceInitFileReadError(src.path)) orelse return;
        const loc = self.locate(src.reader, src.node);
        var display_buf: [file_resolver.MAX_PATH]u8 = undefined;
        const requested = file_resolver.displayPath(src.path, &display_buf);
        // A lazy `(data … :file …)` is first tried HERE, so this probe is the
        // attempt a record must name — and its reason is this read's own.
        if (file_resolver.UnresolvedReason.fromReadError(read_err)) |reason| {
            if (self.unresolved) |list| {
                const line = if (loc) |l| l.line else 0;
                const col = if (loc) |l| l.col else 0;
                list.add(self.gpa, .data, src.path, reason, line, col, if (loc) |l| l.file else "") catch return error.OutOfMemory;
            }
        }
        if (image) |image_name| {
            self.diagnoseRequested("once_unresolved_asset", requested, .sjon, loc, "", "one-time upload '{s}': :image '{s}' (data '{s}') is a ({s} …) source naming file '{s}', which the compiler could not read — a one-time step needs its bytes before recurring work starts", .{ queue, image_name, source, src.owner, src.path });
        } else {
            self.diagnoseRequested("once_unresolved_asset", requested, .sjon, loc, "", "one-time upload '{s}': :{s} '{s}' is a ({s} …) source naming file '{s}', which the compiler could not read — a one-time step needs its bytes before recurring work starts", .{ queue, key, source, src.owner, src.path });
        }
        return error.ValidationError;
    }

    /// A queue lowers to a generated once-pass named `<queue>__once`. A
    /// synthetic step must never silently replace an authored one, so the
    /// generated name is reserved against every declared name (source and
    /// lowered) and refused at the queue's `:name`.
    fn checkOnceInitQueueName(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8) Error!void {
        if (self.once_init_generated.contains(name)) return;
        const generated = std.fmt.allocPrint(self.gpa, "{s}__once", .{name}) catch return error.OutOfMemory;
        self.once_init_names.append(self.gpa, generated) catch {
            self.gpa.free(generated);
            return error.OutOfMemory;
        };
        if (self.onceInitNameTaken(generated)) |head| {
            self.diagnoseCode("once_generated_name", .sjon, self.locate(r, form), "", "one-time queue '{s}': :name generates the one-shot pass '{s}', which this document already declares as a ({s} …) — rename one of the two; a synthetic step must never replace an authored one", .{ name, generated, head });
            return error.ValidationError;
        }
        try self.once_init_generated.put(self.gpa, name, generated);
    }

    /// Is `name` declared by any source or lowered form? Returns its head, or
    /// null. Includes the lowering containers (`data_forest` keeps them), so
    /// `(select :name q__once …)` is a collision too.
    fn onceInitNameTaken(self: *Emitter, name: []const u8) ?[]const u8 {
        for (self.result.data_forest) |idx| {
            if (self.result.tree.tagOf(idx) != .form) continue;
            const other = self.src.symbol(idx, "name") orelse continue;
            if (std.mem.eql(u8, other, name)) return self.src.head(idx);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                const other = self.low.symbol(idx, "name") orelse continue;
                if (std.mem.eql(u8, other, name)) return self.low.head(idx);
            }
        }
        return null;
    }

    /// A one-time upload's file must be readable now, not when the data phase
    /// reaches it: reading here lets the refusal name the queue. The probe
    /// records no dependency and fills no `needs` list (the data phase's own
    /// read is the one that owns those). It answers with the error the read
    /// returned — null when the file is readable — so a caller that records
    /// the attempt does it from this one read, not a second.
    fn onceInitFileReadError(self: *const Emitter, path: []const u8) Error!?file_resolver.ReadError {
        for (self.unreadable_files.items) |failed| {
            // An error VALUE handed back as data, not this function failing.
            if (std.mem.eql(u8, failed.path, path)) return @as(?file_resolver.ReadError, failed.err);
        }
        const read = if (self.resolver) |res|
            res.read(self.gpa, path, MAX_DATA_FILE_BYTES)
        else blk: {
            // No filesystem to read through is the host declining the bytes.
            const base = self.base_dir orelse return @as(?file_resolver.ReadError, error.ReadFailed);
            const io = self.io orelse return @as(?file_resolver.ReadError, error.ReadFailed);
            var fs = file_resolver.FilesystemResolver{ .base_dir = base, .io = io };
            break :blk fs.resolver().read(self.gpa, path, MAX_DATA_FILE_BYTES);
        };
        const bytes = read catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return @as(?file_resolver.ReadError, e);
        };
        self.gpa.free(bytes);
        return null;
    }

    /// The authored guard key a group carries: `:on` for a select's lowered
    /// chain (the author wrote `:on`, not the group's internal `:when`), and
    /// `:when` for a hand-written guarded group. Null for an unguarded group.
    fn onceGroupGuardKey(self: *Emitter, ref: FormRef) ?[]const u8 {
        if (ref.reader.symbol(ref.idx, "when") == null) return null;
        if (self.has_low) {
            if (self.result.lowering_provenance.lookup(ref.idx)) |prov| {
                if (std.mem.eql(u8, self.src.head(prov.source_form_idx), "select")) return ":on";
            }
        }
        return ":when";
    }

    /// Scan a frame's recurring lists, expanding groups, for a step that is
    /// also in the document's one-time set. A guarded use is the more specific
    /// refusal (zero-or-many contradicts once) and is reported first.
    fn checkOnceInitRecurring(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        init_names: *const std.StringHashMapUnmanaged(void),
    ) Error!void {
        const lists = [_][2][]const u8{
            .{ "before", ":before" },
            .{ "perform", ":perform" },
        };
        for (lists) |pair| {
            const steps = r.vectorNodes(form, pair[0]) orelse continue;
            try self.checkOnceInitRecurringList(r, steps, pair[1], false, "", init_names);
        }
    }

    fn checkOnceInitRecurringList(
        self: *Emitter,
        r: *const Reader,
        root: []const NodeIndex,
        list_key: []const u8,
        guarded: bool,
        guard_key: []const u8,
        init_names: *const std.StringHashMapUnmanaged(void),
    ) Error!void {
        const WFrame = struct {
            r: *const Reader,
            steps: []const NodeIndex,
            at: usize = 0,
            guarded: bool,
            guard_key: []const u8,
            group: ?[]const u8 = null,
            /// The authored list this frame walks: `:before` / `:perform` at
            /// the frame, `:perform` / `:else` inside a group. Naming it keeps
            /// a defensive bound failure located at the author's key.
            key: []const u8,
        };
        var stack: std.ArrayList(WFrame) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, .{ .r = r, .steps = root, .guarded = guarded, .guard_key = guard_key, .key = list_key });

        // The same author-reachable walk budget as the expansion: a list may
        // repeat a group up to the schema's entry cap, and every repeat costs a
        // visit plus a pop. Keep the last step actually walked so the exhaustion
        // refusal names a real step and key.
        var last_node: ?NodeIndex = if (root.len > 0) root[0] else null;
        // Same pairing as the expansion walk: `top.r` may be a lowered group's
        // reader while `r` is the source frame, so the node's own reader is
        // what `locate` must map. The seed node above is `r`'s.
        var last_reader: *const Reader = r;
        var last_name: []const u8 = list_key;
        var last_key: []const u8 = list_key;

        for (0..MAX_FRAME_STEPS + 2 * MAX_EXPANSION_DEPTH + 2) |_| {
            const top = &stack.items[stack.items.len - 1];
            if (top.at == top.steps.len) {
                _ = stack.pop();
                if (stack.items.len == 0) return;
                continue;
            }
            const node = top.steps[top.at];
            const sr = top.r;
            top.at += 1;
            const sname = sr.elemSymbol(node) orelse continue;
            last_node = node;
            last_reader = sr;
            last_name = sname;
            last_key = top.key;

            if (init_names.contains(sname)) {
                if (top.guarded) {
                    self.diagnoseCode("once_guarded_step", .sjon, self.locate(sr, node), "", "one-time step '{s}' also runs inside a guarded group ({s}) at {s} — a guard can run it zero times or many times, which contradicts one-time; remove it from the guarded arm, or from :init", .{ sname, top.guard_key, list_key });
                } else {
                    self.diagnoseCode("once_duplicate_step", .sjon, self.locate(sr, node), "", "one-time step '{s}' is also listed by the frame's {s} — one step cannot be once-per-load and recurring; remove one of the two namings", .{ sname, list_key });
                }
                return error.ValidationError;
            }

            const group = self.tables.step_groups.get(sname) orelse continue;
            // A repeated group would loop forever; the frame walk owns that
            // cycle refusal, so stop this scan at the repeat.
            var repeated = false;
            for (stack.items) |f| {
                const gn = f.group orelse continue;
                if (std.mem.eql(u8, gn, sname)) repeated = true;
            }
            if (repeated) continue;
            if (stack.items.len == MAX_EXPANSION_DEPTH) {
                self.diagnose(.sjon, self.locate(sr, node), "", "one-time step '{s}' at {s}: the ':init' recurrence scan reached the emitter's physical depth bound — an internal invariant, not a document-refusable limit", .{ sname, top.key });
                return error.ValidationError;
            }
            const key = self.onceGroupGuardKey(group.ref) orelse "";
            const now_guarded = top.guarded or key.len != 0;
            const now_key = if (top.guarded) top.guard_key else key;
            const perform = group.ref.reader.vectorNodes(group.ref.idx, "perform") orelse &.{};
            try stack.append(self.gpa, .{ .r = group.ref.reader, .steps = perform, .guarded = now_guarded, .guard_key = now_key, .group = sname, .key = ":perform" });
            if (group.ref.reader.vectorNodes(group.ref.idx, "else")) |else_steps| {
                try stack.append(self.gpa, .{ .r = group.ref.reader, .steps = else_steps, .guarded = true, .guard_key = now_key, .group = sname, .key = ":else" });
            }
        } else {
            self.diagnoseCode("once_init_exhausted", .sjon, if (last_node) |n| self.locate(last_reader, n) else null, "", "one-time step '{s}' at {s}: the ':init' recurrence scan did not finish within the emitter's {d}-iteration walk budget — a legal list can repeat a group past it, so the budget is a refusal, not an invariant; name fewer group references, or flatten the repeated ones", .{ last_name, last_key, MAX_FRAME_STEPS + 2 * MAX_EXPANSION_DEPTH + 2 });
            return error.ValidationError;
        }
    }

    /// Emit the frame's one-time `:init` steps in authored order. The wire is
    /// unchanged: a pass is its own id, a queue is the id of the synthetic
    /// compute pass `prepareOnceInitPasses` defined in the init region, and
    /// both go through the existing `exec_pass_once`.
    fn emitFrameInit(self: *Emitter, r: *const Reader, form: NodeIndex, frame: []const u8) Error!void {
        std.debug.assert(r.tree.tagOf(form) == .form); // pre: a frame form
        const leaves = self.once_init_leaves.get(frame) orelse return;
        const em = self.builder.getEmitter();
        var emitted: usize = 0;
        for (leaves) |leaf| {
            // Defensive only: `validateOnceInitFrame` refuses an expansion past
            // this bound, so a validated leaf list can never reach it here.
            if (emitted == MAX_FRAME_STEPS) {
                self.diagnose(.sjon, self.locate(r, form), "", "frame '{s}': one-time step '{s}' would take ':init' past {d} steps at emission — validation already caps the expanded list, so this is an internal invariant", .{ frame, leaf.name, MAX_FRAME_STEPS });
                return error.ValidationError;
            }
            const pid: u16 = switch (leaf.kind) {
                // Defensive only: both names were resolved during validation.
                .pass => self.tables.passes.get(leaf.name) orelse {
                    self.diagnose(.sjon, self.locate(r, form), "", "frame '{s}': one-time step '{s}' is not a pass at ':init' emission — the one-time slot validated a name the emitter cannot resolve; internal invariant", .{ frame, leaf.name });
                    return error.ValidationError;
                },
                .queue => self.once_init_queue_passes.get(leaf.name) orelse {
                    self.diagnose(.sjon, self.locate(r, form), "", "frame '{s}': one-time queue '{s}' has no generated once-pass at ':init' emission — the lowering did not run; internal invariant", .{ frame, leaf.name });
                    return error.ValidationError;
                },
            };
            em.execPassOnce(self.gpa, pid) catch return error.OutOfMemory;
            emitted += 1;
        }
        std.debug.assert(emitted == leaves.len);
    }

    /// Define one synthetic compute pass per distinct queue before the first
    /// `define_frame`. The pass body is the queue's actions; the existing
    /// executor's pass-body replay is what gives them once-per-load semantics
    /// (pinned by `wasm_entry_once_test.zig`'s write_buffer body). Pass ids are
    /// assigned by walking frames in document order, never map order, so the
    /// payload is deterministic.
    fn prepareOnceInitPasses(self: *Emitter) Error!void {
        if (self.once_init_prepared) return;
        self.once_init_prepared = true;
        for (self.forms.items) |ref| {
            if (!std.mem.eql(u8, ref.reader.head(ref.idx), "frame")) continue;
            const frame = ref.reader.symbol(ref.idx, "name") orelse continue;
            try self.prepareOnceInitFrame(frame);
        }
        if (self.has_low) {
            const lt = &self.result.lowered_tree.?;
            for (lt.root) |idx| {
                if (lt.tagOf(idx) != .form) continue;
                if (!std.mem.eql(u8, self.low.head(idx), "frame")) continue;
                const frame = self.low.symbol(idx, "name") orelse continue;
                try self.prepareOnceInitFrame(frame);
            }
        }
    }

    fn prepareOnceInitFrame(self: *Emitter, frame: []const u8) Error!void {
        std.debug.assert(frame.len > 0); // pre: a named frame
        const leaves = self.once_init_leaves.get(frame) orelse return;
        for (leaves) |leaf| {
            if (leaf.kind != .queue) continue;
            if (self.once_init_queue_passes.contains(leaf.name)) continue;
            const queue = self.tables.queue_actions.get(leaf.name) orelse continue;
            const generated = self.once_init_generated.get(leaf.name) orelse continue;
            const pass_id = try self.allocPassId(queue.reader, queue.idx, generated, .compute);
            const em = self.builder.getEmitter();
            const desc_id = self.builder.addData(self.gpa, "{}") catch return error.OutOfMemory;
            em.definePass(self.gpa, pass_id, .compute, desc_id.toInt()) catch return error.OutOfMemory;
            const saved_arm = self.frame_arm;
            self.frame_arm = null;
            self.once_init_emitting = true;
            const emitted = self.emitQueueActions(queue);
            self.once_init_emitting = false;
            self.frame_arm = saved_arm;
            try emitted;
            em.endPassDef(self.gpa) catch return error.OutOfMemory;
            try self.once_init_queue_passes.put(self.gpa, leaf.name, pass_id);
        }
    }

    /// Emit one frame-step list. A step names a pass (an `exec_pass` op), a
    /// queue (its actions, inlined) or a `(step-group …)` (its own steps,
    /// inlined here — a group is a compile-time name for a sequence and reaches
    /// no wire). A group carrying `:when` inlines as its guard instead (plan
    /// frame-program §4.2/§7.1):
    ///
    /// ```text
    /// :for each comparison key, in source order      (bare :when = one is-not 0)
    ///   exec_if slot, cmp, const, skip→ARM_END       (placeholder, patched below)
    /// :perform steps
    /// [if :else]
    ///   exec_skip skip→AFTER_ELSE                    (placeholder, patched below)
    /// ARM_END:
    ///   :else steps
    /// AFTER_ELSE:
    /// ```
    ///
    /// Every `exec_if` of one guard patches to the same `ARM_END`, and the
    /// `exec_skip` a taken arm emits jumps the `:else` arm to `AFTER_ELSE` —
    /// so a failing comparison lands at the `:else` steps and a taken arm
    /// skips over them. A skip counts bytes from its instruction's END
    /// (`patchSkip`, F2's primitive), and a distance that does not fit u16 is
    /// a located compile error naming the group and the arm's size (§7.1).
    ///
    /// An explicit worklist rather than a recursive descent (the repo's Zig
    /// rules), and bounded three ways (§8.3):
    ///
    /// - `MAX_STEP_GROUP_DEPTH` bounds AUTHORED nesting: a group whose name
    ///   the author's document declares (a hand-written `(step-group …)`, a
    ///   named `(pass-graph …)`). It doubles as no one's cycle check.
    /// - A group already on the expansion stack by NAME is a cycle, refused
    ///   with the chain of names.
    /// - The physical stack carries its own hard bound, `MAX_EXPANSION_DEPTH`:
    ///   a select's `x__caseN` continuations are the HOOK's doing, not the
    ///   author's, and must not trip the authored limit — but an unbounded
    ///   chain of them is still a walk with no end, so exceeding it is the
    ///   existing "did not finish expanding" refusal.
    /// - `MAX_FRAME_STEPS` stops a fan-out that would tear the command buffer.
    ///
    /// `emitted` counts every step BOTH arms name, including arms that exclude
    /// each other (a 16-scene select with 10 steps per scene counts 160). The
    /// overcount is deliberate and simple (§8.3): the cap guards the command
    /// buffer's shape, and no real document has met it — worst-path accounting
    /// is the plan's named "only when a real document hits it" change.
    ///
    /// An activation request wraps a pass where each frame site names it, as the
    /// guard of a one-step list — the bytes the same site wrapped by hand in a
    /// `(step-group :when … :perform [pass])` emits:
    ///
    /// ```text
    /// :for each request naming the pass, in document order   (alternatives)
    ///   exec_if slot, cmp, const, skip→ARM_END               (as any guard)
    ///   exec_pass
    ///   [unless last] exec_skip skip→CHAIN_END               (it ran: skip the rest)
    /// ARM_END:  the next alternative, or, after the last, CHAIN_END
    /// ```
    ///
    /// so a frame runs the pass at most once per reference site, on the first
    /// request that holds, and not at all when none does. A request the safety
    /// check left unconditional is not in the pass's chain, and the site emits
    /// the bare `exec_pass`.
    fn emitFrameSteps(self: *Emitter, r: *const Reader, form: NodeIndex, key: []const u8) Error!void {
        const steps = r.vectorNodes(form, key) orelse return;
        const em = self.builder.getEmitter();

        const Frame = struct {
            reader: *const Reader,
            steps: []const NodeIndex,
            at: usize = 0,
            /// The group this frame expands, for the cycle chain and the
            /// arm-size squiggle; null on the frame's own root list.
            group_name: ?[]const u8 = null,
            /// Whether that group is an AUTHORED nesting level (see
            /// `StepGroup.authored`). Meaningful only when `group_name` is set.
            authored: bool = false,
            /// The guard this frame's list sits inside, null on the root, on
            /// unguarded groups, and once the tail below has run.
            guard: ?Guard = null,
            /// The activation chain this frame is one alternative of: the
            /// requests naming the pass, and which of them this is. Such a
            /// frame holds exactly one step — the pass — and stands where the
            /// frame that named the pass paused. Not a group: no depth, no cycle.
            activation: ?struct { chain: []const u32, at: usize } = null,
        };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, .{ .reader = r, .steps = steps });
        std.debug.assert(self.activation_skips.items.len == 0); // pre: no chain is open

        var emitted: usize = 0;
        // Twice the step cap: an alternative of an activation chain costs its
        // step's iteration and the one that moves the chain on.
        for (0..2 * MAX_FRAME_STEPS + 2 * MAX_EXPANSION_DEPTH + 2) |_| {
            const top = &stack.items[stack.items.len - 1];
            if (top.at == top.steps.len) {
                // An alternative of an activation chain. Having run the pass it
                // skips the rest; its guard fails onto the next request, which
                // takes over this frame; the last patches the whole chain shut.
                if (top.activation) |act| {
                    if (act.at + 1 < act.chain.len) {
                        const skip_pos = em.emitExecSkip(self.gpa) catch return error.OutOfMemory;
                        try self.activation_skips.append(self.gpa, skip_pos);
                        try self.patchGuardSkips(top.guard.?, skip_pos + 2);
                        const next = self.activation(act.chain[act.at + 1]);
                        stack.items[stack.items.len - 1] = .{
                            .reader = top.reader,
                            .steps = top.steps,
                            .guard = try self.emitGuard(next.ref, next.name, .activation),
                            .activation = .{ .chain = act.chain, .at = act.at + 1 },
                        };
                        continue;
                    }
                    const chain_end = em.len();
                    try self.patchGuardSkips(top.guard.?, chain_end);
                    for (self.activation_skips.items) |skip_pos| {
                        // Each skip spans the alternatives after it: at most
                        // fifteen guards and passes, far inside 16 bits.
                        const dist = chain_end - (skip_pos + 2); // skip counts from the instruction's end
                        std.debug.assert(dist <= std.math.maxInt(u16));
                        em.patchSkip(skip_pos, @intCast(dist));
                    }
                    self.activation_skips.clearRetainingCapacity();
                    _ = stack.pop();
                    if (stack.items.len == 0) return;
                    continue;
                }
                // The list is exhausted. A plain frame pops; a guarded one
                // runs its tail first — patch what was promised when the
                // guard was emitted, then either pop (no `:else`) or swap
                // this frame to the `:else` list (whose own exhaustion
                // patches the `exec_skip`).
                const guard = top.guard orelse {
                    _ = stack.pop();
                    if (stack.items.len == 0) return;
                    continue;
                };
                const arm_end = em.len();
                if (guard.else_steps) |else_steps| {
                    const skip_pos = em.emitExecSkip(self.gpa) catch return error.OutOfMemory;
                    // The exec_ifs patch PAST the exec_skip (whose `skip_pos`
                    // is its skip_lo byte, so the instruction ends at +2): a
                    // failed guard runs the :else steps, and landing on the
                    // exec_skip itself would skip over them too.
                    try self.patchGuardSkips(guard, skip_pos + 2);
                    // The arm that just ended owns `exec_skip`; the else list
                    // inherits the frame with a tail of its own.
                    stack.items[stack.items.len - 1] = .{
                        .reader = top.reader,
                        .steps = else_steps,
                        .group_name = top.group_name,
                        .authored = top.authored,
                        .guard = .{
                            .form = guard.form,
                            .name = guard.name,
                            .subject = guard.subject,
                            .if_pos = guard.if_pos,
                            .if_count = 0, // the exec_ifs are patched already
                            .skip_pos = skip_pos,
                            .else_steps = null,
                        },
                    };
                    continue;
                }
                try self.patchGuardSkips(guard, arm_end);
                if (guard.skip_pos) |skip_pos| {
                    const after_else = em.len();
                    const dist = after_else - (skip_pos + 2); // skip counts from the instruction's end
                    if (dist > std.math.maxInt(u16)) {
                        var nbuf: [96]u8 = undefined;
                        self.diagnose(.sjon, self.locate(top.reader, guard.form.idx), "", "{s} '{s}': its :else arm is {d} bytes long, but a guard's skip distance is 16 bits — an arm longer than 65,535 bytes cannot be skipped over", .{ guard.subject.noun(), self.authorGroupName(guard.name, &nbuf), dist });
                        return error.ValidationError;
                    }
                    em.patchSkip(skip_pos, @intCast(dist));
                }
                _ = stack.pop();
                if (stack.items.len == 0) return;
                continue;
            }
            const node = top.steps[top.at];
            const sr = top.reader;
            top.at += 1;
            const sname = sr.elemSymbol(node) orelse continue;

            // The innermost guarded arm this step sits in (null = outside
            // every arm). The §5 advisory classifies the step's pooled
            // resources by this; the queue emitters read `frame_arm`.
            const in_arm: ?[]const u8 = blk: {
                var i = stack.items.len;
                while (i > 0) {
                    i -= 1;
                    const g = stack.items[i].guard orelse continue;
                    break :blk g.name;
                }
                break :blk null;
            };
            self.frame_arm = in_arm;

            if (self.tables.passes.get(sname)) |pid| {
                // A request the safety check applied names this pass: the site
                // becomes the chain's first alternative, a one-step list that
                // is this very reference. `:before` names queues only, so the
                // lookup is made for `:perform` alone — and an alternative's
                // own frame is already inside its chain, so it emits the pass.
                if (top.activation == null and std.mem.eql(u8, key, "perform")) {
                    if (self.tables.activation_chains.getPtr(sname)) |chain| {
                        std.debug.assert(chain.items.len > 0); // pre: an emptied chain is removed
                        const first = self.activation(chain.items[0]);
                        const site = top.steps[top.at - 1 .. top.at];
                        const guard = try self.emitGuard(first.ref, first.name, .activation);
                        try stack.append(self.gpa, .{
                            .reader = sr,
                            .steps = site,
                            .guard = guard,
                            .activation = .{ .chain = chain.items, .at = 0 },
                        });
                        continue;
                    }
                }
                em.execPass(self.gpa, pid) catch return error.OutOfMemory;
                emitted += 1;
                try self.notePassPoolUse(sname, in_arm, sr, node);
            } else if (self.tables.queue_actions.get(sname)) |queue| {
                try self.emitQueueActions(queue);
                emitted += 1;
            } else if (self.tables.step_groups.get(sname)) |group| {
                // A cycle is a group already on the expansion stack BY NAME:
                // names are one namespace, so a repeat is the loop closing.
                // Refused with the chain, so the author sees the whole cycle
                // and not just its last link. Continuation groups render as
                // their select + case (§8.3): the author never wrote
                // `x__caseN`.
                for (stack.items) |f| {
                    const n = f.group_name orelse continue;
                    if (!std.mem.eql(u8, n, sname)) continue;
                    var chain: std.ArrayList(u8) = .empty;
                    defer chain.deinit(self.gpa);
                    var wrote = false;
                    for (stack.items) |g| {
                        const gn = g.group_name orelse continue;
                        if (wrote) chain.appendSlice(self.gpa, " → ") catch return error.OutOfMemory;
                        var nbuf: [96]u8 = undefined;
                        chain.appendSlice(self.gpa, self.authorGroupName(gn, &nbuf)) catch return error.OutOfMemory;
                        wrote = true;
                    }
                    chain.appendSlice(self.gpa, " → ") catch return error.OutOfMemory;
                    var sbuf: [96]u8 = undefined;
                    chain.appendSlice(self.gpa, self.authorGroupName(sname, &sbuf)) catch return error.OutOfMemory;
                    var subj: [96]u8 = undefined;
                    self.diagnose(.sjon, self.locate(sr, node), "", "step group '{s}' names its way back to itself — a group is inlined where it is named, so this chain has no expansion ({s})", .{ self.authorGroupName(sname, &subj), chain.items });
                    return error.ValidationError;
                }
                if (group.authored) {
                    // §8.3: 8 bounds AUTHORED nesting. The root list is not a
                    // group; a lowered continuation (below) is the hook's
                    // doing, not the author's, and does not count.
                    var authored_levels: usize = 0;
                    for (stack.items) |f| {
                        if (f.group_name != null and f.authored) authored_levels += 1;
                    }
                    if (authored_levels == MAX_STEP_GROUP_DEPTH) {
                        var nbuf: [96]u8 = undefined;
                        self.diagnose(.sjon, self.locate(sr, node), "", "step group '{s}' would nest more than {d} authored groups deep — split the chain, or lift the shared steps into the frame", .{ self.authorGroupName(sname, &nbuf), MAX_STEP_GROUP_DEPTH });
                        return error.ValidationError;
                    }
                }
                // The physical bound: whatever authored levels and hook
                // continuations compose, the walk itself must end.
                if (stack.items.len == MAX_EXPANSION_DEPTH) {
                    self.diagnose(.sjon, self.locate(r, form), "", "this frame's steps did not finish expanding — a `(step-group …)` chain is longer than the emitter walks", .{});
                    return error.ValidationError;
                }
                const inner = group.ref.reader.vectorNodes(group.ref.idx, "perform") orelse &.{};
                var frame: Frame = .{
                    .reader = group.ref.reader,
                    .steps = inner,
                    .group_name = sname,
                    .authored = group.authored,
                };
                if (group.ref.reader.symbol(group.ref.idx, "when") != null) {
                    frame.guard = try self.emitGuard(group.ref, sname, .step_group);
                }
                try stack.append(self.gpa, frame);
            }
            // else: a step that resolved to none of the three is dropped
            // (the source/lowered cross-ref validator already rejected dangling names).

            if (emitted > MAX_FRAME_STEPS) {
                self.diagnose(.sjon, self.locate(r, form), "", "this frame expands to more than {d} steps once its `(step-group …)` names are inlined — the 64 KB command buffer cannot describe them all", .{MAX_FRAME_STEPS});
                return error.ValidationError;
            }
        } else {
            self.diagnose(.sjon, self.locate(r, form), "", "this frame's steps did not finish expanding — a `(step-group …)` chain is longer than the emitter walks", .{});
            return error.ValidationError;
        }
    }

    /// What a guard wraps: a `(step-group …)` the author wrote, or an
    /// `(activate …)` a host sent. Only the wording of a refusal differs.
    const GuardSubject = enum {
        step_group,
        activation,

        /// How a refusal names it.
        fn noun(self: GuardSubject) []const u8 {
            return switch (self) {
                .step_group => "step group",
                .activation => "activation request",
            };
        }
    };

    /// One guarded group's in-flight state: what `emitFrameSteps` owes the
    /// guard between pushing the group's frame and the frame exhausting.
    const Guard = struct {
        /// The guarded form and the tree it lives in — the squiggle for the
        /// arm-size refusals: a step-group's, or an activation request's.
        form: FormRef,
        name: []const u8,
        subject: GuardSubject = .step_group,
        /// The `skip_lo` positions of this guard's `exec_if`s (at most one
        /// per comparison key, and the schema allows each key once), all
        /// patched to the same `ARM_END`.
        if_pos: [6]usize = undefined,
        if_count: u3 = 0,
        /// Set once the `:else` list begins: the `exec_skip`'s `skip_lo`
        /// position, patched to `AFTER_ELSE` when that list exhausts.
        skip_pos: ?usize = null,
        /// The `:else` steps, null when the group has none.
        else_steps: ?[]const NodeIndex = null,
    };

    /// Classify one pass step's pooled resources for the §5 advisory:
    /// inside a guarded arm → the (resource, group) pair; outside every arm →
    /// the outside-reference set.
    fn notePassPoolUse(self: *Emitter, pass: []const u8, in_arm: ?[]const u8, r: *const Reader, node: NodeIndex) Error!void {
        for (self.pass_pool_refs.items) |p| {
            if (!std.mem.eql(u8, p.owner, pass)) continue;
            if (in_arm) |gname| {
                try self.guard_arm_refs.append(self.gpa, .{ .res = p.res, .group = gname, .ref = .{ .reader = r, .idx = node } });
            } else {
                try self.guard_outside_refs.append(self.gpa, p.res);
            }
        }
    }

    /// A pooled queue-write destination, classified by `frame_arm` (the frame
    /// walk sets it per step). Called from the queue emitters, which know the
    /// destination's name; a pooled write inside an arm is the advisory's
    /// inside-reference shape.
    fn notePooledQueueWrite(self: *Emitter, kind: enum { buffer, texture }, name: []const u8, r: *const Reader, node: NodeIndex) Error!void {
        const pooled = switch (kind) {
            .buffer => self.tables.buffers.pool(name) != null,
            .texture => self.tables.textures.pool(name) != null,
        };
        if (!pooled) return;
        const gname = self.frame_arm orelse return;
        try self.guard_arm_refs.append(self.gpa, .{ .res = name, .group = gname, .ref = .{ .reader = r, .idx = node } });
    }

    /// §4.3's unreachable-case advisory (plan frame-program §4.3, §8.3): every
    /// case of a select shares one control, so a case whose comparison an
    /// EARLIER case's comparison already covers can never run — `:below 10`
    /// written after `:below 12`, or the same `:is` twice. Reported as a
    /// WARNING with a located span (on the case, via the `source_span` the
    /// hook stamps), never an error: overlap is legal and the cascade is the
    /// feature.
    ///
    /// Kept honest, and the honesty is the pairing rule: a warning fires only
    /// when BOTH cases' comparisons are intervals — keys from `{is, below,
    /// above, at-least, at-most}` only, each value a compile-time constant
    /// (a literal, `(define …)`, or a bounded expression that evaluates) —
    /// and the later interval is EXACTLY contained in one single earlier
    /// interval, endpoints included (`[2,8)` ⊆ `[2,9)` holds; `(−∞,10]` ⊆
    /// `(−∞,10)` does not, and is not warned).
    ///
    /// NOT reasoned about, on purpose: `:is-not` (a complement is two
    /// half-lines, not an interval); the UNION of several earlier cases (only
    /// one earlier case may cover, alone); comparisons that fail to evaluate;
    /// and windows whose containment depends on an endpoint's closedness in
    /// any way the two rules above do not already decide.
    fn warnUnreachableCases(self: *Emitter) void {
        if (!self.validate_shaders) return;
        if (!self.has_low) return;
        const lt = &self.result.lowered_tree.?;

        // The chains, in emission order (= case order): one row per lowered
        // step-group whose provenance source form is a select.
        const Row = struct { src: NodeIndex, group: NodeIndex };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.gpa);
        for (lt.root) |idx| {
            if (lt.tagOf(idx) != .form) continue;
            if (!std.mem.eql(u8, self.low.head(idx), "step-group")) continue;
            const prov = self.result.lowering_provenance.lookup(idx) orelse continue;
            const src_idx = prov.source_form_idx;
            if (std.mem.eql(u8, self.src.head(src_idx), "select"))
                rows.append(self.gpa, .{ .src = src_idx, .group = idx }) catch return;
        }
        if (rows.items.len == 0) return;

        // One interval per case of one select; `covered_by` is the first
        // earlier case that covers it, 0 meaning none.
        const Case = struct { interval: Interval, covered_by: usize = 0 };
        var cases: std.ArrayList(Case) = .empty;
        defer cases.deinit(self.gpa);

        var i: usize = 0;
        while (i < rows.items.len) {
            const src = rows.items[i].src;
            var n: usize = 0;
            while (i + n < rows.items.len and rows.items[i + n].src == src) n += 1;

            // The select's own name, from the source form every group of this
            // chain lowered from (the first group keeps it; the rest are the
            // `x__caseN` continuations).
            const select_name = self.src.symbol(src, "name") orelse {
                i += n;
                continue;
            };

            cases.clearRetainingCapacity();
            for (rows.items[i .. i + n]) |row| {
                const interval = self.readCaseInterval(row.group) orelse break;
                var covered: usize = 0;
                for (cases.items, 0..) |prior, k| {
                    if (covered == 0 and prior.interval.contains(interval)) covered = k + 1;
                }
                cases.append(self.gpa, .{ .interval = interval, .covered_by = covered }) catch return;
            }
            // A break above leaves the chain partially built: a case whose
            // interval could not be read ends the reasoning for THIS select
            // (later cases may depend on the unread one), which is the
            // conservative side.
            if (cases.items.len == n) {
                for (cases.items, 0..) |c, k| {
                    if (c.covered_by == 0) continue;
                    self.diagnoseWarn(.sjon, self.locate(&self.low, rows.items[i + k].group), "", "select '{s}': case {d} can never run — every control value that satisfies it also satisfies case {d}, which is tried first", .{ select_name, k + 1, c.covered_by });
                }
            }
            i += n;
        }
    }

    /// One case's comparison as an interval, or null when this case is not in
    /// the reasoned set (a key outside the five interval-forming ones —
    /// `:is-not` — or a value that does not evaluate at compile time).
    /// `:is N` is the point `[N, N]`.
    fn readCaseInterval(self: *Emitter, group: NodeIndex) ?Interval {
        var out: Interval = .{ .lo = null, .lo_closed = false, .hi = null, .hi_closed = false };
        var keys: usize = 0;
        for (self.low.children(group)) |c| {
            if (self.low.tree.tagOf(c) != .kvpair) continue;
            const kv = self.low.tree.kvpairHeader(c);
            const key = kv.key;
            if (std.mem.eql(u8, key, "is-not")) return null; // a complement, not an interval
            const is_low: bool = std.mem.eql(u8, key, "at-least") or std.mem.eql(u8, key, "above");
            const is_high: bool = std.mem.eql(u8, key, "at-most") or std.mem.eql(u8, key, "below");
            const is_point: bool = std.mem.eql(u8, key, "is");
            if (!is_low and !is_high and !is_point) continue; // not a comparison key
            keys += 1;
            const v = values.evalNodeF64(self.gpa, self.low.tree, self.schema, &self.env, kv.value) catch return null;
            if (!std.math.isFinite(v)) return null;
            if (is_point) {
                out.lo = .{ .v = v };
                out.lo_closed = true;
                out.hi = .{ .v = v };
                out.hi_closed = true;
            } else if (is_low) {
                out.lo = .{ .v = v };
                out.lo_closed = std.mem.eql(u8, key, "at-least");
            } else {
                out.hi = .{ .v = v };
                out.hi_closed = std.mem.eql(u8, key, "at-most");
            }
        }
        if (keys == 0) return null;
        return out;
    }

    /// A closed/half-open interval over the f32 control values: a bound is
    /// null at infinity. Endpoint-aware containment, the whole of the
    /// reasoning `warnUnreachableCases` trusts.
    const Interval = struct {
        lo: ?struct { v: f64 },
        hi: ?struct { v: f64 },
        lo_closed: bool,
        hi_closed: bool,

        /// `inner ⊆ self`, exactly: a shared low endpoint needs self's closed
        /// or inner's open; a shared high endpoint needs self's closed or
        /// inner's open; infinities are unbounded and always contain.
        fn contains(self: Interval, inner: Interval) bool {
            if (self.lo) |s| {
                const il = inner.lo orelse return false; // inner unbounded below, self is not
                if (s.v > il.v) return false;
                if (s.v == il.v and !self.lo_closed and inner.lo_closed) return false;
            }
            if (self.hi) |s| {
                const ih = inner.hi orelse return false;
                if (s.v < ih.v) return false;
                if (s.v == ih.v and !self.hi_closed and inner.hi_closed) return false;
            }
            return true;
        }
    };

    /// The §5 history advisory's join (plan §5 last line): one warning per
    /// (pooled resource, guarded group) pair that the frame walks referenced
    /// inside the arm AND outside every arm. Advisory only — the three §5
    /// patterns are all legal documents; `pngine validate` surfaces this as a
    /// warning, `--strict` is the CI door.
    ///
    /// Gated on `validate_shaders` like the other advisory joins: the golden
    /// harness compiles with validation off and its traces must not see the
    /// stderr fallback this warning would print there.
    fn warnGuardedPoolHistory(self: *Emitter) void {
        if (!self.validate_shaders) return;
        for (self.guard_arm_refs.items, 0..) |a, i| {
            var outside = false;
            for (self.guard_outside_refs.items) |o| {
                if (std.mem.eql(u8, o, a.res)) outside = true;
            }
            if (!outside) continue;
            // A group named twice warns once: skip a (res, group) pair an
            // earlier row already carried.
            var seen = false;
            for (self.guard_arm_refs.items[0..i]) |prev| {
                if (std.mem.eql(u8, prev.res, a.res) and std.mem.eql(u8, prev.group, a.group)) seen = true;
            }
            if (seen) continue;
            self.diagnoseWarn(.sjon, self.locate(a.ref.reader, a.ref.idx), "", "pooled resource '{s}' is used inside guarded group '{s}' and outside every guarded arm — a skipped frame leaves the pool member the counter next selects untouched, so the two sides can disagree about its history. Keep the state advancing unconditionally and guard only the presenting pass, guard the producer together with its consumers, or copy/reset the state explicitly", .{ a.res, a.group });
        }
    }

    /// The author-facing name for a step-group name: itself, or
    /// "select 'x' case N" when the name is a lowered `x__caseN` continuation
    /// — §8.3's "diagnostics name what the author wrote", applied wherever a
    /// group name reaches a refusal message. Writes the mapped spelling into
    /// `buf` (the mapped form is longer than any group name, so the buffer is
    /// sized for it) and returns whichever slice the caller should print.
    fn authorGroupName(self: *const Emitter, name: []const u8, buf: []u8) []const u8 {
        const cont = self.tables.select_continuations.get(name) orelse return name;
        return std.fmt.bufPrint(buf, "select '{s}' case {d}", .{ cont.select, cont.case_no }) catch name;
    }

    /// Emit a guarded group's `exec_if`s (placeholders) and read its `:else`
    /// list, returning the tail state the worklist carries until the arm
    /// exhausts. Called where the group is named, BEFORE its `:perform` steps
    /// — that ordering is what makes the skip distances forward-only. An
    /// activation request's form is read the same way (`subject`): its `:when`
    /// and comparison keys are a guard, which is why a requested pass is emitted
    /// exactly as a hand-written guarded group.
    fn emitGuard(self: *Emitter, group: FormRef, name: []const u8, subject: GuardSubject) Error!Guard {
        const noun = subject.noun();
        const r = group.reader;
        std.debug.assert(r.symbol(group.idx, "when") != null); // pre: the caller checked
        // Continuations render as their select + case in every refusal below
        // (§8.3): the author wrote a `(case …)`, not an `x__caseN` group.
        var nbuf: [96]u8 = undefined;
        const shown = self.authorGroupName(name, &nbuf);

        // `:init` is one-shot and stays unconditional (§5); a group that
        // carries it under a guard would silently drop the init steps, so the
        // combination is refused. The schema already rejects the authored
        // spelling (`step-group` declares no `:init`); this covers a lowered
        // group a hook might emit.
        if (r.authorNode(group.idx, "init") != null) {
            self.diagnose(.sjon, self.locate(r, group.idx), "", "{s} '{s}': ':init' is one-shot and unconditional, so it cannot sit inside a guarded arm — move it to the (frame …) that performs this group", .{ noun, shown });
            return error.ValidationError;
        }

        const when_name = r.symbol(group.idx, "when").?;
        const slot: u32 = if (std.mem.eql(u8, when_name, "time"))
            0
        else blk: {
            for (self.controls.items, 0..) |c, i| {
                if (std.mem.eql(u8, c.name, when_name)) break :blk @as(u32, @intCast(i + 1));
            }
            // The schema's union refuses the authored spelling; this is the
            // lowered-tree defense (a hook naming a control that does not
            // exist must never quietly read slot 0, which is `time`).
            self.diagnose(.sjon, self.locate(r, group.idx), "", "{s} '{s}': ':when' names '{s}', but no (control …) declares it and it is not `time`", .{ noun, shown, when_name });
            return error.ValidationError;
        };

        var guard = Guard{ .form = group, .name = name, .subject = subject };
        // One exec_if per comparison key, in the order the author wrote them:
        // the children of a form are kvpairs and positional sub-forms in
        // document order, and a comparison key is a kvpair.
        for (r.children(group.idx)) |c| {
            if (r.tree.tagOf(c) != .kvpair) continue;
            const kv = r.tree.kvpairHeader(c);
            const cmp: ?opcodes.ControlComparison = comparisonOfKey(kv.key);
            if (cmp == null) continue;
            if (guard.if_count == guard.if_pos.len) {
                // Each key may appear once (a form's kvpairs are a map), so
                // this is reachable only from a hand-built lowered tree —
                // refuse rather than write past the six slots.
                self.diagnose(.sjon, self.locate(r, group.idx), "", "{s} '{s}': a guard carries at most the six comparison keys", .{ noun, shown });
                return error.ValidationError;
            }
            // A guard comparison is an EVALUATED slot (literal, define ref or
            // expression), so its read allocates through SJON's evaluator and
            // can fail with OutOfMemory. That is not a verdict about the
            // document: it must unwind as itself, not reach `refuseNumeric`,
            // whose contract is a semantic refusal (every sibling funnel —
            // `refuseNumericKey`, `refuseElem`, the `:size` and `(constant …)`
            // reads — states the same precondition). The corpus OOM sweep
            // found this funnel passing an induced OOM to the assertion there;
            // `frame_guards` is the fixture that first carries a `:when`.
            const value: f64 = values.evalNodeF64(self.gpa, r.tree, self.schema, &self.env, kv.value) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.refuseNumeric(r, kv.value, kv.key, e),
            };
            const pos = self.builder.getEmitter().emitExecIf(self.gpa, slot, cmp.?, @floatCast(value)) catch return error.OutOfMemory;
            guard.if_pos[guard.if_count] = pos;
            guard.if_count += 1;
        }
        // No comparison key: the group runs when the control is nonzero —
        // the natural spelling for a toggle (plan D4).
        if (guard.if_count == 0) {
            const pos = self.builder.getEmitter().emitExecIf(self.gpa, slot, .is_not, 0) catch return error.OutOfMemory;
            guard.if_pos[0] = pos;
            guard.if_count = 1;
        }
        guard.else_steps = r.vectorNodes(group.idx, "else");
        return guard;
    }

    /// Patch a guard's `exec_if`s to `arm_end`, refusing an arm whose distance
    /// does not fit the wire's 16 bits (§7.1's located compile error). The
    /// squiggle is the guarded form's own, from the tree it was read in.
    fn patchGuardSkips(self: *Emitter, guard: Guard, arm_end: usize) Error!void {
        const em = self.builder.getEmitter();
        var i: usize = 0;
        while (i < guard.if_count) : (i += 1) {
            const dist = arm_end - (guard.if_pos[i] + 2); // skip counts from the instruction's end
            if (dist > std.math.maxInt(u16)) {
                var nbuf: [96]u8 = undefined;
                self.diagnose(.sjon, self.locate(guard.form.reader, guard.form.idx), "", "{s} '{s}': its guarded arm is {d} bytes long, but a guard's skip distance is 16 bits — an arm longer than 65,535 bytes cannot be skipped over", .{ guard.subject.noun(), self.authorGroupName(guard.name, &nbuf), dist });
                return error.ValidationError;
            }
            em.patchSkip(guard.if_pos[i], @intCast(dist));
        }
    }

    /// The comparison a guard key name spells, or null for every other key.
    fn comparisonOfKey(key: []const u8) ?opcodes.ControlComparison {
        const map = std.StaticStringMap(opcodes.ControlComparison).initComptime(.{
            .{ "is", .is },
            .{ "is-not", .is_not },
            .{ "below", .below },
            .{ "above", .above },
            .{ "at-least", .at_least },
            .{ "at-most", .at_most },
        });
        return map.get(key);
    }

    /// Inline every positional action of a queue, in document order, dispatching
    /// each by head to the matching emitter. Reads from the tree the queue was
    /// collected from (source or lowered). A queue with one action (write-buffer)
    /// emits one op; resolveOps emits resolve-query-set then copy-buffer-to-buffer.
    fn emitQueueActions(self: *Emitter, queue: FormRef) Error!void {
        const r = queue.reader;
        try self.checkQueueActionsFit(r, queue.idx);
        for (r.children(queue.idx)) |c| {
            if (r.tree.tagOf(c) != .form) continue;
            const head = r.head(c);
            if (std.mem.eql(u8, head, "write-buffer")) {
                try self.emitQueueWrite(r, c);
            } else if (std.mem.eql(u8, head, "write-texture")) {
                try self.emitWriteTexture(r, c);
            } else if (std.mem.eql(u8, head, "copy-buffer-to-texture")) {
                try self.emitTextureBufferCopy(r, c, .buffer_to_texture);
            } else if (std.mem.eql(u8, head, "copy-texture-to-buffer")) {
                try self.emitTextureBufferCopy(r, c, .texture_to_buffer);
            } else if (std.mem.eql(u8, head, "copy-texture-to-texture")) {
                try self.emitCopyTexture(r, c);
            } else if (std.mem.eql(u8, head, "copy-external-image-to-texture")) {
                try self.emitCopyExternalImage(r, c);
            } else if (std.mem.eql(u8, head, "resolve-query-set")) {
                try self.emitResolveQuerySet(r, c);
            } else if (std.mem.eql(u8, head, "copy-buffer-to-buffer")) {
                try self.emitCopyBufferToBuffer(r, c);
            }
        }
    }

    /// Refuse a queue whose action count alone can tear the frame's command
    /// buffer. The schema bounds the three frame LISTS with `:max-len`; a queue's
    /// actions are positional sub-forms with no length to bound, so this is the
    /// same cap counted by hand.
    ///
    /// Checked per reference rather than at collection time, which is the useful
    /// side of the two: a queue nobody performs emits nothing and multiplies
    /// nothing, so it is not an error to declare one.
    fn checkQueueActionsFit(self: *Emitter, r: *const Reader, queue: NodeIndex) Error!void {
        std.debug.assert(r.tree.tagOf(queue) == .form);
        var actions: usize = 0;
        for (r.children(queue)) |c| {
            if (r.tree.tagOf(c) == .form) actions += 1;
        }
        if (actions <= MAX_FRAME_STEPS) return;
        const name = r.symbol(queue, "name") orelse "";
        self.diagnose(.sjon, self.locate(r, queue), "", "queue '{s}' holds {d} actions, but a frame carries at most {d} steps — the 64 KB command buffer cannot describe them all", .{ name, actions, MAX_FRAME_STEPS });
        return error.ValidationError;
    }

    /// Inline a queue's resolve-query-set op: copy resolved query results into a
    /// destination buffer (QUERY_RESOLVE usage) → resolve_query_set.
    fn emitResolveQuerySet(self: *Emitter, r: *const Reader, rqs: NodeIndex) Error!void {
        const qs_name = try self.requiredSymbol(r, rqs, "query-set");
        const qs_id = self.tables.query_sets.get(qs_name) orelse return self.unresolvedRef(r, rqs, "query-set", qs_name);
        // resolve-query-set is never hook-emitted: :query-count is schema-required,
        // :first-query / :destination-offset materialize their :default 0.
        const first = try self.requiredU32(r, rqs, "first-query");
        const count = try self.requiredU32(r, rqs, "query-count");
        const dst_name = try self.requiredSymbol(r, rqs, "destination");
        const dst_id = self.tables.buffers.get(dst_name) orelse return self.unresolvedRef(r, rqs, "buffer", dst_name);
        if (!self.once_init_emitting) try self.frame_written.put(self.gpa, dst_id, {});
        // §5 advisory: a pooled resolve destination inside a guarded arm.
        try self.notePooledQueueWrite(.buffer, dst_name, r, rqs);
        const dst_off = try self.requiredU32(r, rqs, "destination-offset");
        self.builder.getEmitter().resolveQuerySet(self.gpa, qs_id, first, count, dst_id, dst_off) catch return error.OutOfMemory;
    }

    /// C22 (05 §5) — a copy endpoint has to admit the copy. Buffer and texture
    /// usage is fixed at creation, so WebGPU rejects the ENCODER call, not the
    /// resource: the document looks fine and the copy silently never happens.
    /// The schema's own descriptions have said "needs copy-src usage" since the
    /// forms were written; this makes the sentence enforceable.
    ///
    /// `dir` is "source"/"destination" and `key` the keyword to name in the
    /// message, so one function covers both ends of all three copy forms.
    fn checkBufferCopyUsage(self: *Emitter, r: *const Reader, op: NodeIndex, name: []const u8, id: u16, comptime dir: []const u8, key: []const u8) Error!void {
        const meta = self.binds.buffer_meta.get(id) orelse return;
        const ok = if (std.mem.eql(u8, dir, "source")) meta.usage.copy_src else meta.usage.copy_dst;
        if (ok) return;
        const need: []const u8 = if (std.mem.eql(u8, dir, "source")) "copy-src" else "copy-dst";
        self.diagnose(.sjon, self.locate(r, op), "", "buffer '{s}' is the :{s} of a copy but its :usage has no {s} — a buffer's usage is fixed when it is created", .{ name, key, need });
        return error.ValidationError;
    }

    /// C22's arithmetic half — a copy has to fit at both ends. WebGPU requires
    /// sourceOffset + size within the source and destinationOffset + size within
    /// the destination. Every term is in the document; the schema bounds each on
    /// its own and cannot add two of them together.
    fn checkCopyFits(self: *Emitter, r: *const Reader, op: NodeIndex, name: []const u8, id: u16, offset: u32, size: u32, comptime dir: []const u8) Error!void {
        const meta = self.binds.buffer_meta.get(id) orelse return;
        const end = @as(u64, offset) + @as(u64, size);
        if (end <= meta.size) return;
        self.diagnose(.sjon, self.locate(r, op), "", "the copy reads {d} bytes from offset {d} of {s} buffer '{s}', which is {d} bytes long", .{ size, offset, dir, name, meta.size });
        return error.ValidationError;
    }

    /// `checkCopyFits` for a `(write-buffer …)`, whose size comes from the
    /// `:data` rather than from a `:size` key. Both spellings have a length the
    /// compiler knows: a builtin runtime source is fixed by the ABI
    /// (`pngine-inputs` 16 bytes, `pngine-frame-inputs` 20, `pointer-inputs`
    /// 48), and a declared `(data …)` has its bytes right here.
    ///
    /// Nothing else answers this. `checkBufferSize`'s uniform floor is 16 and a
    /// 16-byte buffer clears it, so `pngine-frame-inputs` — 16 bytes plus a u32
    /// frame counter — overran by four with a clean compile, and WebGPU's own
    /// refusal happens at `queue.writeBuffer`, where it reads as "the animation
    /// does not animate" rather than as an error. Pitfall 2's fourth path
    /// (§438); the first three are `checkBufferSize`'s.
    fn checkWriteFits(self: *Emitter, r: *const Reader, wb: NodeIndex, name: []const u8, id: u16, offset: u32, size: u32, source: []const u8) Error!void {
        std.debug.assert(name.len > 0); // pre: a named buffer to blame
        std.debug.assert(size > 0); // pre: a zero-length write has nothing to check
        const meta = self.binds.buffer_meta.get(id) orelse return;
        const end = @as(u64, offset) + @as(u64, size);
        if (end <= meta.size) return;
        self.diagnose(.sjon, self.locate(r, wb), "", "'{s}' writes {d} bytes at offset {d} of buffer '{s}', which is {d} bytes long", .{ source, size, offset, name, meta.size });
        return error.ValidationError;
    }

    /// Inline a queue's copy-buffer-to-buffer op (e.g. resolved queries → a
    /// MAP_READ readback buffer) → copy_buffer_to_buffer.
    fn emitCopyBufferToBuffer(self: *Emitter, r: *const Reader, cbb: NodeIndex) Error!void {
        const src_name = try self.requiredSymbol(r, cbb, "source");
        const src_id = self.tables.buffers.get(src_name) orelse return self.unresolvedRef(r, cbb, "buffer", src_name);
        // copy-buffer-to-buffer is never hook-emitted: :size is schema-required,
        // the offsets materialize their :default 0.
        const src_off = try self.requiredU32(r, cbb, "source-offset");
        const dst_name = try self.requiredSymbol(r, cbb, "destination");
        const dst_id = self.tables.buffers.get(dst_name) orelse return self.unresolvedRef(r, cbb, "buffer", dst_name);
        if (!self.once_init_emitting) try self.frame_written.put(self.gpa, dst_id, {});
        // §5 advisory: a pooled copy destination inside a guarded arm, and a
        // pooled copy SOURCE outside every arm (an unconditional read).
        try self.notePooledQueueWrite(.buffer, dst_name, r, cbb);
        if (self.frame_arm == null and self.tables.buffers.pool(src_name) != null)
            try self.guard_outside_refs.append(self.gpa, src_name);
        const dst_off = try self.requiredU32(r, cbb, "destination-offset");
        const size = try self.requiredU32(r, cbb, "size");
        try self.checkBufferCopyUsage(r, cbb, src_name, src_id, "source", "source");
        try self.checkBufferCopyUsage(r, cbb, dst_name, dst_id, "destination", "destination");
        try self.checkCopyFits(r, cbb, src_name, src_id, src_off, size, "source");
        try self.checkCopyFits(r, cbb, dst_name, dst_id, dst_off, size, "destination");
        self.builder.getEmitter().copyBufferToBuffer(self.gpa, src_id, src_off, dst_id, dst_off, size) catch return error.OutOfMemory;
    }

    /// Inline a queue's copy-external-image-to-texture op (upload a decoded image
    /// into a texture) into the current frame body. mip-level / origin default to 0.
    fn emitCopyExternalImage(self: *Emitter, r: *const Reader, ceit: NodeIndex) Error!void {
        const src_form = try self.requiredChild(r, ceit, "source");
        const dst_form = try self.requiredChild(r, ceit, "destination");
        const src_name = try self.requiredSymbol(r, src_form, "image");
        const bitmap_id = self.tables.image_bitmaps.get(src_name) orelse return self.unresolvedRef(r, src_form, "image-bitmap", src_name);
        const tex_name = try self.requiredSymbol(r, dst_form, "texture");
        const texture_id = self.tables.textures.get(tex_name) orelse return self.unresolvedRef(r, dst_form, "texture", tex_name);
        // `:mip-level` / `:origin` are the DESTINATION's subresource, so they are
        // read off the destination form (D5), not off the copy.
        const mip: u8 = @intCast((try self.optBounded(r, dst_form, "mip-level", .byte)) orelse 0);
        var origin_x: u16 = 0;
        var origin_y: u16 = 0;
        var origin_z: u16 = 0;
        if (r.vectorNodes(dst_form, "origin")) |elems| {
            if (elems.len >= 1) origin_x = @intCast(try self.elemBounded(r, elems[0], 0, .origin));
            if (elems.len >= 2) origin_y = @intCast(try self.elemBounded(r, elems[1], 0, .origin));
            if (elems.len >= 3) origin_z = @intCast(try self.elemBounded(r, elems[2], 0, .origin));
        }
        self.builder.getEmitter().copyExternalImageToTexture(self.gpa, bitmap_id, texture_id, mip, origin_x, origin_y, origin_z) catch return error.OutOfMemory;
    }

    /// Inline a queue's copy-texture-to-texture op into the current frame body.
    ///
    /// Plan 06's split: with NO authored subresource key on either endpoint and
    /// no outer `:size`, this is the legacy whole-texture operation and emits
    /// PNGB 0x23 exactly as it always has. Any one of those keys selects the
    /// normalized subresource model and emits PNGB 0x80; it never falls back to
    /// the legacy two-id encoding.
    fn emitCopyTexture(self: *Emitter, r: *const Reader, ctt: NodeIndex) Error!void {
        // Both endpoints are child forms (D5); the head-set floors make them
        // present, so a missing one is a validator reject, never a default here.
        const src_form = try self.requiredChild(r, ctt, "source");
        const dst_form = try self.requiredChild(r, ctt, "destination");

        // Presence is AUTHORED-key presence. The schema defaults `mip-level`
        // and `aspect` onto the effective view; only `authorNode` can tell a
        // default from a key the author wrote — and writing one, even with its
        // default value, is what selects the new path.
        if (r.authorNode(src_form, "mip-level") != null or
            r.authorNode(src_form, "origin") != null or
            r.authorNode(src_form, "aspect") != null or
            r.authorNode(dst_form, "mip-level") != null or
            r.authorNode(dst_form, "origin") != null or
            r.authorNode(dst_form, "aspect") != null or
            r.authorNode(ctt, "size") != null)
        {
            return self.emitSubresourceCopy(r, ctt, src_form, dst_form);
        }

        const src_name = try self.requiredSymbol(r, src_form, "texture");
        const dst_name = try self.requiredSymbol(r, dst_form, "texture");
        const src = self.resolveCopyTexture(src_name);
        const dst = self.resolveCopyTexture(dst_name);
        try self.checkTextureCopyUsage(r, src_form, src_name, true);
        try self.checkTextureCopyUsage(r, dst_form, dst_name, false);
        self.builder.getEmitter().copyTextureToTexture(self.gpa, src, dst) catch return error.OutOfMemory;
    }

    /// The plan-06 subresource arm: resolve both endpoints, read the IDL
    /// defaults/presence, run every statically-knowable validation, record the
    /// normalized `SubresourceCopy`, mark only its destination frame-written,
    /// and emit PNGB 0x80. The legacy arm above is the only copy that reaches
    /// PNGB 0x23; this one never falls back to it.
    fn emitSubresourceCopy(self: *Emitter, r: *const Reader, ctt: NodeIndex, src_form: NodeIndex, dst_form: NodeIndex) Error!void {
        const src_name = try self.requiredSymbol(r, src_form, "texture");
        const dst_name = try self.requiredSymbol(r, dst_form, "texture");

        const src_id = try self.resolveSubresourceTexture(r, src_form, src_name, "source");
        const dst_id = try self.resolveSubresourceTexture(r, dst_form, dst_name, "destination");

        // The canvas is configured as RENDER_ATTACHMENT | COPY_SRC by every
        // runtime; a canvas destination therefore has no COPY_DST. Plan 06
        // keeps a canvas SOURCE possible and refuses the destination.
        if (std.mem.eql(u8, dst_name, "context-current-texture")) {
            self.diagnose(.sjon, self.locate(r, dst_form), "", "copy-texture-to-texture :destination '{s}' refused: canvas-target — the canvas is configured with copy-src only, so it cannot be a copy destination; copy into a declared (texture …) with :usage [copy-dst]", .{dst_name});
            return error.ValidationError;
        }

        try self.checkTextureCopyUsage(r, src_form, src_name, true);
        try self.checkTextureCopyUsage(r, dst_form, dst_name, false);

        const source_endpoint = try self.readSubresourceEndpoint(r, src_form, src_id);
        const destination_endpoint = try self.readSubresourceEndpoint(r, dst_form, dst_id);
        const copy = texture_layout.SubresourceCopy{
            .source = source_endpoint,
            .destination = destination_endpoint,
            .size = try self.readCopySize(r, ctt),
        };

        // A canvas source has no `TextureMeta`; the runtime resolves its extent
        // and format, so only the extent-independent facts are checkable here.
        const src_meta: ?TextureMeta = if (std.mem.eql(u8, src_name, "context-current-texture")) null else blk: {
            break :blk self.binds.texture_meta.get(src_id) orelse {
                self.diagnose(.sjon, self.locate(r, src_form), "", "internal: texture '{s}' has no recorded descriptor — the texture phase runs before any queue", .{src_name});
                return error.ValidationError;
            };
        };
        const dst_meta: ?TextureMeta = self.binds.texture_meta.get(dst_id) orelse {
            self.diagnose(.sjon, self.locate(r, dst_form), "", "internal: texture '{s}' has no recorded descriptor — the texture phase runs before any queue", .{dst_name});
            return error.ValidationError;
        };

        var layout: ?texture_layout.SubresourceCopyLayout = null;
        if (src_meta != null and src_meta.?.descriptor != null and dst_meta.?.descriptor != null) {
            // Both extents are compile-time concrete: one shared calculator
            // resolves the source's default size and proves both endpoints.
            layout = switch (texture_layout.calculateTextureCopy(src_meta.?.descriptor.?, dst_meta.?.descriptor.?, copy)) {
                .ok => |resolved| resolved,
                .refuse => |refusal| return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, refusal),
            };
        } else {
            // At least one extent resolves at execution (the canvas or a
            // `:size canvas` / `:size bitmap` texture). Validate whatever the
            // descriptors DO know — aspect, sample count, copy-compatible
            // formats, mip range, and the concrete endpoint's explicit range —
            // and defer the rest to the runtime.
            if (src_meta) |meta| {
                if (meta.descriptor) |descriptor| {
                    switch (texture_layout.calculateEndpoint(descriptor, copy.source, copy.size)) {
                        .ok => {},
                        .refuse => |refusal| return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, refusal),
                    }
                } else {
                    try self.checkDynamicSubresourceFacts(r, src_form, src_name, meta, copy.source, null);
                }
            } else {
                // The canvas is a single-sample colour texture: only `all`.
                if (copy.source.aspect != .all) {
                    return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, .{
                        .code = .invalid_aspect,
                        .field = .aspect,
                        .actual = @backingInt(copy.source.aspect),
                        .limit = @backingInt(texture_layout.Aspect.all),
                    });
                }
                try self.checkCanvasSourceSampleCount(r, src_name, dst_form, dst_name, dst_meta.?);
            }
            if (dst_meta.?.descriptor) |descriptor| {
                // With an omitted size the destination's exact extent is the
                // source's, which is not known here; `calculateEndpoint` still
                // proves the destination origin and (explicit) range fit.
                switch (texture_layout.calculateEndpoint(descriptor, copy.destination, copy.size)) {
                    .ok => {},
                    .refuse => |refusal| return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, refusal),
                }
            } else {
                try self.checkDynamicSubresourceFacts(r, dst_form, dst_name, dst_meta.?, copy.destination, src_meta);
            }
            try self.checkSubresourceFacts(r, ctt, src_form, dst_form, src_name, dst_name, src_meta, dst_meta, copy);
        }

        try self.subresource_copies.append(self.gpa, .{ .copy = copy, .layout = layout });
        self.builder.getEmitter().copyTextureSubresource(self.gpa, src_id, dst_id, copy) catch return error.OutOfMemory;
        // Only the NEW path's destination is frame-written; the legacy arm is
        // deliberately not retroactively accounted. An init-only copy does not
        // mark either.
        if (!self.once_init_emitting) try self.frame_written_textures.put(self.gpa, dst_id, {});
    }

    /// Resolve a subresource-copy endpoint to its texture id. The canvas is the
    /// runtime sentinel. A pooled name is refused rather than resolved to its
    /// base id: the opcode carries no pool-member operand, so selecting one
    /// would copy an arbitrary member in silence.
    fn resolveSubresourceTexture(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, comptime side: []const u8) Error!u16 {
        if (std.mem.eql(u8, name, "context-current-texture")) return values.CANVAS_TEXTURE_ID;
        if (self.tables.texture_views.get(name) != null) {
            self.diagnose(.sjon, self.locate(r, form), "", "copy-texture-to-texture :{s} texture '{s}' is a (texture-view …), not a texture; name the (texture …) behind it", .{ side, name });
            return error.ValidationError;
        }
        const texture_id = self.tables.textures.get(name) orelse return self.unresolvedRef(r, form, "texture", name);
        if (self.tables.textures.pool(name) != null) {
            self.diagnose(.sjon, self.locate(r, form), "", "copy-texture-to-texture :{s} texture '{s}' refused: pooled-texture — a static copy cannot pick a pool member (the base id would be an arbitrary instance); select a member explicitly by copying a single (texture …) each", .{ side, name });
            return error.ValidationError;
        }
        return texture_id;
    }

    /// Read one endpoint's `GPUTexelCopyTextureInfo` members with their IDL
    /// defaults. Origin elements are evaluated (expressions and defines work),
    /// and the vector's absent components stay 0, which is the IDL's `{}`.
    fn readSubresourceEndpoint(self: *Emitter, r: *const Reader, form: NodeIndex, texture_id: u16) Error!texture_layout.SubresourceEndpoint {
        const mip_level = (try self.optU32(r, form, "mip-level")) orelse 0;
        const aspect_name = r.symbol(form, "aspect") orelse "all";
        const aspect = std.StaticStringMap(texture_layout.Aspect).initComptime(.{
            .{ "all", texture_layout.Aspect.all },
            .{ "stencil-only", texture_layout.Aspect.stencil_only },
            .{ "depth-only", texture_layout.Aspect.depth_only },
        }).get(aspect_name) orelse {
            self.diagnose(.sjon, self.locate(r, form), "", "internal: copy-texture-to-texture :aspect '{s}' is not a schema member", .{aspect_name});
            return error.ValidationError;
        };

        const origin_bound: Bound = .{ .why = "a copy origin is a non-negative u32 texel coordinate" };
        var origin: texture_layout.Origin = .{};
        if (r.vectorNodes(form, "origin")) |elems| {
            if (elems.len >= 1) origin.x = try self.elemBounded(r, elems[0], 0, origin_bound);
            if (elems.len >= 2) origin.y = try self.elemBounded(r, elems[1], 0, origin_bound);
            if (elems.len >= 3) origin.z = try self.elemBounded(r, elems[2], 0, origin_bound);
        }

        return .{
            .texture_id = texture_id,
            .mip_level = mip_level,
            .origin = origin,
            .aspect = aspect,
        };
    }

    /// Read the outer `:size` (`copySize`) with presence: an absent KEY stays
    /// null so the calculator applies the remaining-source-extent rule, while a
    /// present vector's absent components default to 1, the IDL's own rule.
    fn readCopySize(self: *Emitter, r: *const Reader, ctt: NodeIndex) Error!?texture_layout.Extent {
        const elems = r.vectorNodes(ctt, "size") orelse return null;
        std.debug.assert(elems.len >= 1 and elems.len <= 3); // copy-extent bounds
        const extent_bound: Bound = .{ .why = "a copy extent dimension is a non-negative u32 texel count" };
        return .{
            .width = try self.elemBounded(r, elems[0], 0, extent_bound),
            .height = if (elems.len > 1) try self.elemBounded(r, elems[1], 1, extent_bound) else 1,
            .depth_or_array_layers = if (elems.len > 2) try self.elemBounded(r, elems[2], 1, extent_bound) else 1,
        };
    }

    /// Extent-independent checks for a declared endpoint whose extent resolves
    /// at execution: aspect legality, mip range, and — when both sides expose
    /// them — sample-count equality and copy-compatible formats. `other` is the
    /// opposite endpoint's meta, or null for the canvas.
    fn checkDynamicSubresourceFacts(
        self: *Emitter,
        r: *const Reader,
        form: NodeIndex,
        name: []const u8,
        meta: TextureMeta,
        endpoint: texture_layout.SubresourceEndpoint,
        other: ?TextureMeta,
    ) Error!void {
        if (meta.format != .preferred_canvas_format) {
            if (texture_layout.copyAspectRefusal(meta.format, endpoint.aspect)) |refusal| {
                return self.refuseSubresourceEndpoint(r, form, name, refusal);
            }
        } else if (endpoint.aspect != .all) {
            return self.refuseSubresourceEndpoint(r, form, name, .{
                .code = .invalid_aspect,
                .field = .aspect,
                .actual = @backingInt(endpoint.aspect),
                .limit = @backingInt(texture_layout.Aspect.all),
            });
        }
        const dynamic = meta.dynamic orelse return;
        if (endpoint.mip_level >= dynamic.mip_level_count) {
            return self.refuseSubresourceEndpoint(r, form, name, .{
                .code = .mip_out_of_range,
                .field = .mip_level,
                .actual = endpoint.mip_level,
                .limit = dynamic.mip_level_count,
            });
        }
        if (other) |other_meta| {
            const mine = effectiveSampleCount(meta);
            const theirs = effectiveSampleCount(other_meta);
            if (mine != theirs) {
                return self.refuseSubresourceEndpoint(r, form, name, .{
                    .code = .sample_count_mismatch,
                    .field = .sample_count,
                    .actual = mine,
                    .limit = theirs,
                });
            }
            if (meta.format != .preferred_canvas_format and other_meta.format != .preferred_canvas_format and
                !texture_layout.copyCompatible(meta.format, other_meta.format))
            {
                return self.refuseSubresourceEndpoint(r, form, name, .{
                    .code = .invalid_format,
                    .field = .format,
                    .actual = @backingInt(meta.format),
                    .limit = @backingInt(other_meta.format),
                });
            }
        }
    }

    /// A canvas source is a single-sample colour texture. Its usage is
    /// runtime-managed (copy-src), its format unknown until load time.
    fn checkCanvasSourceSampleCount(self: *Emitter, r: *const Reader, src_name: []const u8, dst_form: NodeIndex, dst_name: []const u8, dst_meta: TextureMeta) Error!void {
        const effective = effectiveSampleCount(dst_meta);
        if (effective != 1) {
            self.diagnose(.sjon, self.locate(r, dst_form), "", "copy-texture-to-texture :destination '{s}' refused: sample-count-mismatch (:sample-count) — canvas source '{s}' is single-sample, destination is {d}-sample", .{ dst_name, src_name, effective });
            return error.ValidationError;
        }
    }

    /// Both endpoints' extent-independent facts when at least one is dynamic.
    /// The concrete-side range work is `calculateEndpoint`'s; this joins the
    /// pair-level sample/format facts that endpoint alone cannot see.
    fn checkSubresourceFacts(
        self: *Emitter,
        r: *const Reader,
        ctt: NodeIndex,
        src_form: NodeIndex,
        dst_form: NodeIndex,
        src_name: []const u8,
        dst_name: []const u8,
        src_meta: ?TextureMeta,
        dst_meta: ?TextureMeta,
        copy: texture_layout.SubresourceCopy,
    ) Error!void {
        const src = src_meta orelse return; // canvas: nothing else is knowable
        const dst = dst_meta.?;
        const src_sample_count = effectiveSampleCount(src);
        const dst_sample_count = effectiveSampleCount(dst);
        if (src_sample_count != dst_sample_count) {
            return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, .{
                .code = .sample_count_mismatch,
                .field = .sample_count,
                .actual = src_sample_count,
                .limit = dst_sample_count,
            });
        }
        if (src.format != .preferred_canvas_format and dst.format != .preferred_canvas_format and
            !texture_layout.copyCompatible(src.format, dst.format))
        {
            return self.refuseSubresourceCopy(r, ctt, src_form, dst_form, src_name, dst_name, copy, .{
                .code = .invalid_format,
                .field = .format,
                .actual = @backingInt(src.format),
                .limit = @backingInt(dst.format),
            });
        }
    }

    /// One located diagnostic for a plan-06 endpoint refusal (the dynamic half).
    fn refuseSubresourceEndpoint(self: *Emitter, r: *const Reader, form: NodeIndex, name: []const u8, refusal: texture_layout.Refusal) Error {
        var code_buf: [40]u8 = undefined;
        var field_buf: [40]u8 = undefined;
        const code = kebabTag(@tagName(refusal.code), &code_buf);
        const field = kebabTag(@tagName(refusal.field), &field_buf);
        self.diagnose(.sjon, self.locate(r, form), "", "copy-texture-to-texture :texture '{s}' refused: {s} ({s}) — actual {d}, limit {d}", .{ name, code, field, refusal.actual, refusal.limit });
        return error.ValidationError;
    }

    /// One located diagnostic for a plan-06 refusal on the pair. It names both
    /// endpoints, the shared code in kebab-case and the offending property;
    /// the four special cases carry the sentence a bare code would not.
    fn refuseSubresourceCopy(
        self: *Emitter,
        r: *const Reader,
        ctt: NodeIndex,
        src_form: NodeIndex,
        dst_form: NodeIndex,
        src_name: []const u8,
        dst_name: []const u8,
        copy: texture_layout.SubresourceCopy,
        refusal: texture_layout.Refusal,
    ) Error {
        var code_buf: [48]u8 = undefined;
        var field_buf: [48]u8 = undefined;
        const code = kebabTag(@tagName(refusal.code), &code_buf);
        const field = kebabTag(@tagName(refusal.field), &field_buf);
        const loc = switch (refusal.field) {
            .usage => if (refusal.code == .missing_copy_src) self.locate(r, src_form) else self.locate(r, dst_form),
            else => self.locate(r, ctt),
        };
        switch (refusal.code) {
            .invalid_aspect => {
                var aspect_buf: [24]u8 = undefined;
                const aspect = kebabTag(@tagName(copy.source.aspect), &aspect_buf);
                var dst_aspect_buf: [24]u8 = undefined;
                const dst_aspect = kebabTag(@tagName(copy.destination.aspect), &dst_aspect_buf);
                self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source '{s}' / :destination '{s}' refused: {s} ({s}) — source aspect '{s}', destination aspect '{s}'; a texture→texture copy requires aspect all on BOTH endpoints (the opposite of the write path)", .{ src_name, dst_name, code, field, aspect, dst_aspect });
            },
            .invalid_format => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source '{s}' / :destination '{s}' refused: {s} ({s}) — formats must be identical or differ only by the -srgb suffix", .{ src_name, dst_name, code, field }),
            .sample_count_mismatch => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source '{s}' / :destination '{s}' refused: {s} ({s}) — actual {d}, limit {d}", .{ src_name, dst_name, code, field, refusal.actual, refusal.limit }),
            .overlapping_subresources => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source '{s}' / :destination '{s}' refused: {s} ({s}) — a same-texture copy requires disjoint source and destination subresource sets, even when the texel ranges do not overlap", .{ src_name, dst_name, code, field }),
            .missing_copy_src => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source texture '{s}' refused: {s} (:usage) — a copy source needs :usage [copy-src]", .{ src_name, code }),
            .missing_copy_dst => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :destination texture '{s}' refused: {s} (:usage) — a copy destination needs :usage [copy-dst]", .{ dst_name, code }),
            else => self.diagnose(.sjon, loc, "", "copy-texture-to-texture :source '{s}' / :destination '{s}' refused: {s} ({s}) — actual {d}, limit {d}", .{ src_name, dst_name, code, field, refusal.actual, refusal.limit }),
        }
        return error.ValidationError;
    }

    /// Inline a queue's `(write-texture …)` into the frame body. Resolve the
    /// destination and the raw `(data …)` id, apply the IDL defaults while
    /// retaining stride presence, refuse the static-only cases, hand the
    /// destination to plan 01's calculator, then emit PNGB 0x2D through the
    /// low-level writer.
    ///
    /// Every refusal is located and names the write key plus plan 01's code, so
    /// a generic "emit failed" never stands in for a diagnosis.
    fn emitWriteTexture(self: *Emitter, r: *const Reader, wt: NodeIndex) Error!void {
        const tex_name = try self.requiredSymbol(r, wt, "texture");
        // `texture-ref` already refuses both of these in a validated document.
        // A lowering hook's tree is not re-validated, so generated forms need
        // the protocol rule here too.
        if (std.mem.eql(u8, tex_name, "context-current-texture")) {
            self.diagnose(.sjon, self.locate(r, wt), "", "write-texture :texture '{s}' refused: canvas-target — context-current-texture is the canvas's swapchain texture, not a declared (texture …); a static raw write needs a declared destination whose usage and extent the compiler can check", .{tex_name});
            return error.ValidationError;
        }
        const texture_id = self.tables.textures.get(tex_name) orelse {
            if (self.tables.texture_views.get(tex_name) != null) {
                self.diagnose(.sjon, self.locate(r, wt), "", "write-texture :texture '{s}' refused: texture-view-target — a (texture-view …) is a view, not a texture; name the (texture …) behind it", .{tex_name});
                return error.ValidationError;
            }
            return self.unresolvedRef(r, wt, "texture", tex_name);
        };
        // D7: a static opcode carries no pool-member operand. Resolving the
        // base id would write one arbitrary member in silence, so refuse the
        // name instead; the live host API carries poolIndex.
        if (self.tables.textures.pool(tex_name) != null) {
            self.diagnose(.sjon, self.locate(r, wt), "", "write-texture :texture '{s}' refused: pooled-texture — a static write cannot pick a pool member (the base id would be an arbitrary instance); write each member explicitly", .{tex_name});
            return error.ValidationError;
        }

        const meta = self.binds.texture_meta.get(texture_id) orelse {
            self.diagnose(.sjon, self.locate(r, wt), "", "internal: texture '{s}' has no recorded descriptor — the texture phase runs before any queue", .{tex_name});
            return error.ValidationError;
        };

        // 1D is the compiler's protocol refusal, not the calculator's: plan 01
        // still computes a 1D mip extent. The first slice writes 2D, 2D-array
        // and 3D textures only.
        const dimension: texture_layout.Dimension = if (meta.descriptor) |d| d.dimension else meta.dynamic.?.dimension;
        if (dimension == .d1) {
            self.diagnose(.sjon, self.locate(r, wt), "", "write-texture :texture '{s}' refused: unsupported-dimension (:dimension) — the declared texture is 1d; the first slice writes 2d, 2d-array and 3d textures only", .{tex_name});
            return error.ValidationError;
        }

        const data_name = try self.requiredSymbol(r, wt, "data");
        const data_id = self.tables.data.get(data_name) orelse return self.unresolvedRef(r, wt, "a (data …) entry", data_name);
        // `data_byte_len` exists only for a RAW source. `(data … :file …)` is
        // the MIME-wrapped blob shape an image-bitmap consumes; it has no
        // texel length, so it cannot masquerade as raw bytes here.
        const data_len: u64 = self.tables.data_byte_len.get(data_name) orelse {
            self.diagnose(.sjon, self.locate(r, wt), "", "write-texture :data '{s}' refused: image-mime-data — the entry is a MIME-wrapped blob (an image source), not raw texels; writeTexture takes a raw (bytes …) / :float32 source", .{data_name});
            return error.ValidationError;
        };

        // The IDL defaults apply, and the two stride keys keep PRESENCE: an
        // omitted key is null (no default), an authored zero is the value 0.
        const offset = (try self.optU32(r, wt, "offset")) orelse 0;
        const bytes_per_row = try self.optU32(r, wt, "bytes-per-row");
        const rows_per_image = try self.optU32(r, wt, "rows-per-image");
        const mip_level = (try self.optU32(r, wt, "mip-level")) orelse 0;
        const aspect_name = r.symbol(wt, "aspect") orelse "all";
        const aspect = std.StaticStringMap(texture_layout.Aspect).initComptime(.{
            .{ "all", texture_layout.Aspect.all },
            .{ "stencil-only", texture_layout.Aspect.stencil_only },
            .{ "depth-only", texture_layout.Aspect.depth_only },
        }).get(aspect_name) orelse {
            self.diagnose(.sjon, self.locate(r, wt), "", "internal: write-texture :aspect '{s}' is not a schema member", .{aspect_name});
            return error.ValidationError;
        };

        // Copy origins and extents are u32 at this interface (plan 01's key
        // table), deliberately not the old u16 copy-origin wire bound.
        const copy_origin_bound: Bound = .{ .why = "a copy origin is a non-negative u32 texel coordinate" };
        const copy_extent_bound: Bound = .{ .why = "a copy extent dimension is a non-negative u32 texel count" };
        var origin: texture_layout.Origin = .{};
        if (r.vectorNodes(wt, "origin")) |elems| {
            if (elems.len >= 1) origin.x = try self.elemBounded(r, elems[0], 0, copy_origin_bound);
            if (elems.len >= 2) origin.y = try self.elemBounded(r, elems[1], 0, copy_origin_bound);
            if (elems.len >= 3) origin.z = try self.elemBounded(r, elems[2], 0, copy_origin_bound);
        }
        var size: ?texture_layout.Extent = null;
        if (r.vectorNodes(wt, "size")) |elems| {
            std.debug.assert(elems.len >= 1 and elems.len <= 3); // copy-extent bounds
            // WebGPU's GPUExtent3DDict defaults the absent dimensions to 1, but
            // ONLY because the key is present; an absent KEY stays null so plan
            // 01's remaining-physical-extent default applies.
            size = .{
                .width = try self.elemBounded(r, elems[0], 0, copy_extent_bound),
                .height = if (elems.len > 1) try self.elemBounded(r, elems[1], 1, copy_extent_bound) else 1,
                .depth_or_array_layers = if (elems.len > 2) try self.elemBounded(r, elems[2], 1, copy_extent_bound) else 1,
            };
        }

        const write = texture_layout.WriteLayout{
            .offset = offset,
            .bytes_per_row = bytes_per_row,
            .rows_per_image = rows_per_image,
            .origin = origin,
            .mip_level = mip_level,
            .aspect = aspect,
            .size = size,
        };

        var layout: ?texture_layout.Layout = null;
        if (meta.descriptor) |descriptor| {
            // One calculator, one set of byte-size rules: the static path never
            // re-derives a span, stride or range itself.
            layout = switch (texture_layout.calculateWrite(descriptor, write, data_len)) {
                .ok => |resolved| resolved,
                .refuse => |refusal| return self.refuseWriteTexture(r, wt, tex_name, meta, write, refusal),
            };
        } else {
            // Dynamic extent: every extent-independent descriptor/protocol
            // check runs, and no extent is invented. Plan 03 resolves the
            // canvas/image size and defers the origin/stride/span rules there.
            // An omitted `:size` on such a texture is the fact that selects the
            // `queue.write-texture-dynamic-extent` sub-class: the `--html`
            // writer cannot name the copy extent statically. An authored
            // `:size` is its own extent, so it does not select the row.
            if (write.size == null) self.noteSelectionFact(.write_texture_dynamic_extent);
            try self.checkDynamicWriteTexture(r, wt, tex_name, meta, write);
        }

        try self.write_texture_writes.append(self.gpa, .{
            .texture_id = texture_id,
            .data_id = data_id,
            .write = write,
            .layout = layout,
        });
        // A recurring write clobbers its destination every frame; the same
        // write inside a one-time queue lowers into a synthetic once-pass and
        // must NOT claim the destination (VGPU-09's init/host-write boundary).
        if (!self.once_init_emitting) try self.frame_written_textures.put(self.gpa, texture_id, {});
        // PNGB 0x2D, in source order with the other queue actions. The low-level
        // writer asserts only the byte-count lower bound; presence is carried
        // by the instruction's own flags, not by this record.
        self.builder.getEmitter().writeTexture(self.gpa, texture_id, data_id, write) catch return error.OutOfMemory;
    }

    /// Which direction a buffer↔texture copy runs. The opcode is the only
    /// carrier of this fact; the shared operand layout contains no direction
    /// field and no operand is guessed to supply one.
    const CopyDirection = enum { buffer_to_texture, texture_to_buffer };

    /// Inline a queue's `(copy-buffer-to-texture …)` / `(copy-texture-to-buffer …)`.
    ///
    /// The texture endpoint is a declared `(texture …)` (never the canvas or a
    /// view), and both endpoints must admit the copy at creation: the buffer's
    /// `copy-src`/`copy-dst` and the texture's `copy-dst`/`copy-src` are
    /// direction-dependent. The layout fields come from the endpoint each
    /// belongs to — buffer offset/strides, texture mip/origin/aspect, parent
    /// `:size` — and the aligned policy judges the span against the buffer's
    /// declared byte size. Then the exact PNGB opcode is written; a performed
    /// copy therefore cannot be silently skipped.
    fn emitTextureBufferCopy(self: *Emitter, r: *const Reader, copy: NodeIndex, comptime dir: CopyDirection) Error!void {
        const copy_head: []const u8 = switch (dir) {
            .buffer_to_texture => "copy-buffer-to-texture",
            .texture_to_buffer => "copy-texture-to-buffer",
        };
        const tex_key: []const u8 = switch (dir) {
            .buffer_to_texture => "destination",
            .texture_to_buffer => "source",
        };
        const buf_key: []const u8 = switch (dir) {
            .buffer_to_texture => "source",
            .texture_to_buffer => "destination",
        };
        const tex_form = try self.requiredChild(r, copy, tex_key);
        const buf_form = try self.requiredChild(r, copy, buf_key);

        const buffer_name = try self.requiredSymbol(r, buf_form, "buffer");
        const buffer_id = self.tables.buffers.get(buffer_name) orelse return self.unresolvedRef(r, buf_form, "buffer", buffer_name);

        const tex_name = try self.requiredSymbol(r, tex_form, "texture");
        const texture_id = self.tables.textures.get(tex_name) orelse {
            if (self.tables.texture_views.get(tex_name) != null) {
                self.diagnose(.sjon, self.locate(r, tex_form), "", "{s} :{s} texture '{s}' is a (texture-view …), not a texture; name the (texture …) behind it", .{ copy_head, tex_key, tex_name });
                return error.ValidationError;
            }
            return self.unresolvedRef(r, tex_form, "texture", tex_name);
        };
        // A static copy opcode carries no pool-member operand. Resolving the
        // base id would copy one arbitrary member in silence (the same D7 rule
        // write-texture enforces for its destination).
        if (self.tables.textures.pool(tex_name) != null) {
            self.diagnose(.sjon, self.locate(r, tex_form), "", "{s} :{s} texture '{s}' refused: pooled-texture — a static copy cannot pick a pool member (the base id would be an arbitrary instance); copy each member explicitly", .{ copy_head, tex_key, tex_name });
            return error.ValidationError;
        }
        const meta = self.binds.texture_meta.get(texture_id) orelse {
            self.diagnose(.sjon, self.locate(r, tex_form), "", "internal: texture '{s}' has no recorded descriptor — the texture phase runs before any queue", .{tex_name});
            return error.ValidationError;
        };
        const buffer_meta = self.binds.buffer_meta.get(buffer_id) orelse {
            self.diagnose(.sjon, self.locate(r, buf_form), "", "internal: buffer '{s}' has no recorded size/usage — the buffer phase runs before any queue", .{buffer_name});
            return error.ValidationError;
        };

        try self.checkCopyUsage(r, copy_head, buf_form, buffer_name, buffer_meta.usage, buf_key, .buffer);
        try self.checkCopyUsage(r, copy_head, tex_form, tex_name, meta.usage, tex_key, .texture);

        // The IDL defaults apply; the two stride keys keep PRESENCE: an
        // omitted key is null (no default), an authored zero is the value 0.
        const offset = (try self.optU32(r, buf_form, "offset")) orelse 0;
        const bytes_per_row = try self.optU32(r, buf_form, "bytes-per-row");
        const rows_per_image = try self.optU32(r, buf_form, "rows-per-image");
        const mip_level = (try self.optU32(r, tex_form, "mip-level")) orelse 0;
        const aspect_name = r.symbol(tex_form, "aspect") orelse "all";
        const aspect = std.StaticStringMap(texture_layout.Aspect).initComptime(.{
            .{ "all", texture_layout.Aspect.all },
            .{ "stencil-only", texture_layout.Aspect.stencil_only },
            .{ "depth-only", texture_layout.Aspect.depth_only },
        }).get(aspect_name) orelse {
            self.diagnose(.sjon, self.locate(r, tex_form), "", "internal: {s} :aspect '{s}' is not a schema member", .{ copy_head, aspect_name });
            return error.ValidationError;
        };

        // Copy origins and extents are u32 at this interface, deliberately not
        // the old u16 copy-origin wire bound.
        const copy_origin_bound: Bound = .{ .why = "a copy origin is a non-negative u32 texel coordinate" };
        const copy_extent_bound: Bound = .{ .why = "a copy extent dimension is a non-negative u32 texel count" };
        var origin: texture_layout.Origin = .{};
        if (r.vectorNodes(tex_form, "origin")) |elems| {
            if (elems.len >= 1) origin.x = try self.elemBounded(r, elems[0], 0, copy_origin_bound);
            if (elems.len >= 2) origin.y = try self.elemBounded(r, elems[1], 0, copy_origin_bound);
            if (elems.len >= 3) origin.z = try self.elemBounded(r, elems[2], 0, copy_origin_bound);
        }
        var size: ?texture_layout.Extent = null;
        if (r.vectorNodes(copy, "size")) |elems| {
            std.debug.assert(elems.len >= 1 and elems.len <= 3); // copy-extent bounds
            // GPUExtent3DDict defaults absent dimensions to 1, but ONLY
            // because the key is present; an absent KEY stays null so plan
            // 01's remaining-physical-extent default applies.
            size = .{
                .width = try self.elemBounded(r, elems[0], 0, copy_extent_bound),
                .height = if (elems.len > 1) try self.elemBounded(r, elems[1], 1, copy_extent_bound) else 1,
                .depth_or_array_layers = if (elems.len > 2) try self.elemBounded(r, elems[2], 1, copy_extent_bound) else 1,
            };
        }

        const write = texture_layout.WriteLayout{
            .offset = offset,
            .bytes_per_row = bytes_per_row,
            .rows_per_image = rows_per_image,
            .origin = origin,
            .mip_level = mip_level,
            .aspect = aspect,
            .size = size,
        };

        if (meta.descriptor) |descriptor| {
            // The texture endpoint is a destination for an upload and a source
            // for a readback, so the calculator takes the direction with the
            // policy and checks the usage bit that direction actually needs.
            const policy: texture_layout.CopyPolicy = switch (dir) {
                .buffer_to_texture => .buffer_to_texture,
                .texture_to_buffer => .texture_to_buffer,
            };
            switch (texture_layout.calculateCopy(descriptor, write, buffer_meta.size, policy)) {
                .ok => {},
                .refuse => |refusal| return self.refuseCopy(r, copy, copy_head, tex_form, buf_form, tex_name, buffer_name, write, refusal),
            }
        } else {
            // Dynamic extent: every extent-independent descriptor/protocol
            // check runs, and no extent is invented. Plan 03 resolves the
            // canvas/image size and defers the origin/stride/span rules there.
            try self.checkDynamicCopy(r, copy, copy_head, tex_form, buf_form, tex_name, buffer_name, meta, write);
        }

        switch (dir) {
            .buffer_to_texture => self.builder.getEmitter().copyBufferToTexture(self.gpa, texture_id, buffer_id, write) catch return error.OutOfMemory,
            .texture_to_buffer => self.builder.getEmitter().copyTextureToBuffer(self.gpa, texture_id, buffer_id, write) catch return error.OutOfMemory,
        }
        // The destination is clobbered every frame (this path is only reached
        // from a frame step walk), so a host write to it would be overwritten.
        if (!self.once_init_emitting) {
            switch (dir) {
                .buffer_to_texture => try self.frame_written_textures.put(self.gpa, texture_id, {}),
                .texture_to_buffer => try self.frame_written.put(self.gpa, buffer_id, {}),
            }
        }
        switch (dir) {
            .buffer_to_texture => try self.notePooledQueueWrite(.texture, tex_name, r, copy),
            .texture_to_buffer => try self.notePooledQueueWrite(.buffer, buffer_name, r, copy),
        }
    }

    /// One endpoint's creation-time usage must admit the copy. `kind` selects
    /// the table and the usage bit; `key` is the endpoint form's own name, so
    /// the diagnostic says which side of the copy is wrong.
    fn checkCopyUsage(
        self: *Emitter,
        r: *const Reader,
        copy_head: []const u8,
        endpoint: NodeIndex,
        name: []const u8,
        usage: anytype,
        key: []const u8,
        comptime kind: enum { buffer, texture },
    ) Error!void {
        const is_source = std.mem.eql(u8, key, "source");
        const ok = if (is_source) usage.copy_src else usage.copy_dst;
        if (ok) return;
        const need: []const u8 = if (is_source) "copy-src" else "copy-dst";
        const noun: []const u8 = if (kind == .buffer) "buffer" else "texture";
        self.diagnose(.sjon, self.locate(r, endpoint), "", "{s} :{s} {s} '{s}' needs :usage [{s}] — a {s}'s usage is fixed when it is created", .{ copy_head, key, noun, name, need, noun });
        return error.ValidationError;
    }

    /// The extent-independent half of plan 01's `calculateCopy` for a texture
    /// whose extent resolves at execution: usage (already checked), sample
    /// count, aspect/format and mip range. Origin/extent/stride/span are absent
    /// because the extent they measure against does not exist yet.
    fn checkDynamicCopy(
        self: *Emitter,
        r: *const Reader,
        copy: NodeIndex,
        copy_head: []const u8,
        tex_form: NodeIndex,
        buf_form: NodeIndex,
        tex_name: []const u8,
        buffer_name: []const u8,
        meta: TextureMeta,
        write: texture_layout.WriteLayout,
    ) Error!void {
        const dynamic = meta.dynamic orelse {
            self.diagnose(.sjon, self.locate(r, tex_form), "", "internal: texture '{s}' records neither a descriptor nor dynamic facts", .{tex_name});
            return error.ValidationError;
        };
        if (dynamic.sample_count != 1) {
            return self.refuseCopy(r, copy, copy_head, tex_form, buf_form, tex_name, buffer_name, write, .{
                .code = .multisampled_destination,
                .field = .sample_count,
                .actual = dynamic.sample_count,
                .limit = 1,
            });
        }
        // `preferred-canvas-format` has no row until the runtime resolves it;
        // aspect rules for that case are execution checks, never a guess.
        if (texture_layout.hasFormatRow(meta.format)) {
            switch (texture_layout.formatInfo(meta.format, write.aspect)) {
                .ok => {},
                .refuse => |refusal| return self.refuseCopy(r, copy, copy_head, tex_form, buf_form, tex_name, buffer_name, write, refusal),
            }
        }
        if (write.mip_level >= dynamic.mip_level_count) {
            return self.refuseCopy(r, copy, copy_head, tex_form, buf_form, tex_name, buffer_name, write, .{
                .code = .mip_out_of_range,
                .field = .mip_level,
                .actual = write.mip_level,
                .limit = dynamic.mip_level_count,
            });
        }
    }

    /// One located diagnostic for a plan-01 refusal on a buffer↔texture copy.
    /// The message names the direction and both endpoints, then plan 01's code,
    /// field key and actual/limit — the same readability rule as write-texture's
    /// refusal.
    fn refuseCopy(
        self: *Emitter,
        r: *const Reader,
        copy: NodeIndex,
        copy_head: []const u8,
        tex_form: NodeIndex,
        buf_form: NodeIndex,
        tex_name: []const u8,
        buffer_name: []const u8,
        write: texture_layout.WriteLayout,
        refusal: texture_layout.Refusal,
    ) Error {
        var code_buf: [48]u8 = undefined;
        var field_buf: [48]u8 = undefined;
        const code = kebabTag(@tagName(refusal.code), &code_buf);
        const field = kebabTag(@tagName(refusal.field), &field_buf);
        const key = copyFieldKey(refusal.code, refusal.field);
        const loc = self.locate(r, copyFieldNode(r, copy, tex_form, buf_form, refusal.field));
        switch (refusal.code) {
            .invalid_aspect, .aspect_not_writable => {
                var aspect_buf: [24]u8 = undefined;
                const aspect = kebabTag(@tagName(write.aspect), &aspect_buf);
                self.diagnose(.sjon, loc, "", "{s} :texture '{s}' / :buffer '{s}' refused: {s} ({s}) — {s} '{s}'; plan 01 requires one aspect the format has and a texel copy may use", .{ copy_head, tex_name, buffer_name, code, field, key, aspect });
            },
            .invalid_format => self.diagnose(.sjon, loc, "", "{s} :texture '{s}' / :buffer '{s}' refused: {s} ({s}) — texture :format has no copy footprint for this aspect", .{ copy_head, tex_name, buffer_name, code, field }),
            else => self.diagnose(.sjon, loc, "", "{s} :texture '{s}' / :buffer '{s}' refused: {s} ({s}) — {s}; actual {d}, limit {d}", .{ copy_head, tex_name, buffer_name, code, field, key, refusal.actual, refusal.limit }),
        }
        return error.ValidationError;
    }

    /// The authored key a plan-01 copy field names, for the diagnostic.
    fn copyFieldKey(code: texture_layout.Code, field: texture_layout.Field) []const u8 {
        return switch (field) {
            .usage => "texture :usage / buffer :usage",
            .sample_count => "texture :sample-count",
            .format => "texture :format",
            .dimension => "texture :dimension",
            .mip_level_count => "texture :mip-level-count",
            .none => ":texture",
            .mip_level => ":mip-level",
            .aspect => ":aspect",
            .origin_x, .origin_y, .origin_z => ":origin",
            .bytes_per_row => ":bytes-per-row",
            .rows_per_image => ":rows-per-image",
            .offset => ":offset",
            .data => ":data",
            .size_width, .size_height, .size_depth_or_array_layers => if (code == .invalid_texture_descriptor) "texture :size" else ":size",
        };
    }

    /// The node a copy refusal squiggles: the endpoint key that produced the
    /// field, or the copy form when the key is absent.
    fn copyFieldNode(r: *const Reader, copy: NodeIndex, tex_form: NodeIndex, buf_form: NodeIndex, field: texture_layout.Field) NodeIndex {
        const key: ?[]const u8 = switch (field) {
            .offset => "offset",
            .bytes_per_row => "bytes-per-row",
            .rows_per_image => "rows-per-image",
            .mip_level => "mip-level",
            .aspect => "aspect",
            .origin_x, .origin_y, .origin_z => "origin",
            .size_width, .size_height, .size_depth_or_array_layers => "size",
            else => null,
        };
        const k = key orelse return copy;
        return switch (field) {
            .offset, .bytes_per_row, .rows_per_image, .data => r.authorNode(buf_form, k) orelse buf_form,
            .size_width, .size_height, .size_depth_or_array_layers => r.authorNode(copy, k) orelse copy,
            else => r.authorNode(tex_form, k) orelse tex_form,
        };
    }

    /// The extent-independent half of plan 01's `calculateWrite` for a texture
    /// whose extent resolves at execution. Stages and first-refusal order mirror
    /// the calculator (destination usage/sample, format/aspect, mip range); the
    /// origin, extent, block and linear-data stages are absent because the
    /// extent they measure against does not exist yet.
    fn checkDynamicWriteTexture(self: *Emitter, r: *const Reader, wt: NodeIndex, tex_name: []const u8, meta: TextureMeta, write: texture_layout.WriteLayout) Error!void {
        const dynamic = meta.dynamic orelse {
            self.diagnose(.sjon, self.locate(r, wt), "", "internal: texture '{s}' records neither a descriptor nor dynamic facts", .{tex_name});
            return error.ValidationError;
        };
        if (!meta.usage.copy_dst) {
            return self.refuseWriteTexture(r, wt, tex_name, meta, write, .{
                .code = .missing_copy_dst,
                .field = .usage,
                .actual = meta.usage.toU8(),
                .limit = values.TextureUsage.WEBGPU_COPY_DST,
            });
        }
        if (dynamic.sample_count != 1) {
            return self.refuseWriteTexture(r, wt, tex_name, meta, write, .{
                .code = .multisampled_destination,
                .field = .sample_count,
                .actual = dynamic.sample_count,
                .limit = 1,
            });
        }
        // `preferred-canvas-format` has no row until the runtime resolves it;
        // aspect rules for that case are execution checks, never a guess.
        if (texture_layout.hasFormatRow(meta.format)) {
            switch (texture_layout.formatInfo(meta.format, write.aspect)) {
                .ok => {},
                .refuse => |refusal| return self.refuseWriteTexture(r, wt, tex_name, meta, write, refusal),
            }
        }
        if (write.mip_level >= dynamic.mip_level_count) {
            return self.refuseWriteTexture(r, wt, tex_name, meta, write, .{
                .code = .mip_out_of_range,
                .field = .mip_level,
                .actual = write.mip_level,
                .limit = dynamic.mip_level_count,
            });
        }
    }

    /// One located diagnostic for a plan-01 refusal: the plan's kebab-case code
    /// and field, the authored key that produced it, and the actual/limit pair.
    /// A nonnumeric refusal (aspect/format) names the authored value instead —
    /// plan 01's catalogue says `actual`/`limit` stay zero there and the caller
    /// supplies the spelling from its own input.
    fn refuseWriteTexture(self: *Emitter, r: *const Reader, wt: NodeIndex, tex_name: []const u8, meta: TextureMeta, write: texture_layout.WriteLayout, refusal: texture_layout.Refusal) Error {
        var code_buf: [48]u8 = undefined;
        var field_buf: [48]u8 = undefined;
        const code = kebabTag(@tagName(refusal.code), &code_buf);
        const field = kebabTag(@tagName(refusal.field), &field_buf);
        const key = writeTextureFieldKey(refusal.code, refusal.field);
        const loc = self.locate(r, writeTextureFieldNode(r, wt, refusal.field));
        switch (refusal.code) {
            .invalid_aspect, .aspect_not_writable => {
                var aspect_buf: [24]u8 = undefined;
                const aspect = kebabTag(@tagName(write.aspect), &aspect_buf);
                self.diagnose(.sjon, loc, "", "write-texture :texture '{s}' refused: {s} ({s}) — {s} '{s}' on format '{s}'; plan 01 requires one aspect the format has and a texel copy may write", .{ tex_name, code, field, key, aspect, meta.format_str });
            },
            .invalid_format => self.diagnose(.sjon, loc, "", "write-texture :texture '{s}' refused: {s} ({s}) — texture :format '{s}' has no copy footprint for this aspect", .{ tex_name, code, field, meta.format_str }),
            else => self.diagnose(.sjon, loc, "", "write-texture :texture '{s}' refused: {s} ({s}) — {s}; actual {d}, limit {d}", .{ tex_name, code, field, key, refusal.actual, refusal.limit }),
        }
        return error.ValidationError;
    }

    /// The authored key a plan-01 field names, for the diagnostic. Descriptor
    /// fields point at the `(texture …)` form's keys; write fields point at the
    /// write's own key.
    fn writeTextureFieldKey(code: texture_layout.Code, field: texture_layout.Field) []const u8 {
        return switch (field) {
            .usage => "texture :usage",
            .sample_count => "texture :sample-count",
            .format => "texture :format",
            .dimension => "texture :dimension",
            .mip_level_count => "texture :mip-level-count",
            .none => ":texture",
            .mip_level => ":mip-level",
            .aspect => ":aspect",
            .origin_x, .origin_y, .origin_z => ":origin",
            .bytes_per_row => ":bytes-per-row",
            .rows_per_image => ":rows-per-image",
            .offset => ":offset",
            .data => ":data",
            .size_width, .size_height, .size_depth_or_array_layers => if (code == .invalid_texture_descriptor) "texture :size" else ":size",
        };
    }

    /// The node the refusal squiggles: the write key that produced the field,
    /// or the whole write form when the key is absent or belongs to the texture.
    fn writeTextureFieldNode(r: *const Reader, wt: NodeIndex, field: texture_layout.Field) NodeIndex {
        const key: ?[]const u8 = switch (field) {
            .mip_level => "mip-level",
            .aspect => "aspect",
            .origin_x, .origin_y, .origin_z => "origin",
            .bytes_per_row => "bytes-per-row",
            .rows_per_image => "rows-per-image",
            .offset => "offset",
            .data => "data",
            .size_width, .size_height, .size_depth_or_array_layers => "size",
            else => null,
        };
        const k = key orelse return wt;
        return r.authorNode(wt, k) orelse wt;
    }

    /// `Code`/`Field` tags are snake_case in Zig and kebab-case in plan 01's
    /// catalogue; the diagnostic speaks the catalogue's spelling.
    fn kebabTag(name: []const u8, buf: []u8) []const u8 {
        std.debug.assert(name.len <= buf.len);
        for (name, 0..) |ch, i| buf[i] = if (ch == '_') '-' else ch;
        return buf[0..name.len];
    }

    /// C22 for textures. The canvas (`context-current-texture`) is exempt: the
    /// runtime configures it, so its usage is not the document's to declare.
    fn checkTextureCopyUsage(self: *Emitter, r: *const Reader, endpoint: NodeIndex, name: []const u8, is_source: bool) Error!void {
        if (std.mem.eql(u8, name, "context-current-texture")) return;
        const tid = self.tables.textures.get(name) orelse return;
        const meta = self.binds.texture_meta.get(tid) orelse return;
        if (if (is_source) meta.usage.copy_src else meta.usage.copy_dst) return;
        const need: []const u8 = if (is_source) "copy-src" else "copy-dst";
        const dir: []const u8 = if (is_source) "source" else "destination";
        const code: []const u8 = if (is_source) "missing-copy-src" else "missing-copy-dst";
        self.diagnose(.sjon, self.locate(r, endpoint), "", "texture '{s}' is the {s} of a copy but its :usage has no {s} ({s}) — a texture's usage is fixed when it is created", .{ name, dir, need, code });
        return error.ValidationError;
    }

    /// Resolve a copy source/destination symbol to a texture id: the canvas
    /// sentinel for `context-current-texture`, else a declared (texture …) id.
    fn resolveCopyTexture(self: *Emitter, name: []const u8) u16 {
        if (std.mem.eql(u8, name, "context-current-texture")) return values.CANVAS_TEXTURE_ID;
        return self.tables.textures.get(name) orelse values.NO_TEXTURE_ID;
    }

    /// Record one selection fact for a caller that asked (VGPU-02 R63). A fact
    /// is a property of the payload, not of a form: the same opcode carries
    /// both its base row and the refused sub-class, so the walk's form-level
    /// knowledge is the only place the distinction exists.
    fn noteSelectionFact(self: *Emitter, fact: types.SelectionFact) void {
        if (self.selection_facts) |facts| facts.insert(fact);
    }

    /// Inline a queue's write-buffer op into the current frame body, reading the
    /// write-buffer node from `r` (the source tree, or the lowered tree for a
    /// pass-v1 per-pass uniform-write queue).
    fn emitQueueWrite(self: *Emitter, r: *const Reader, wb: NodeIndex) Error!void {
        const buffer_name = try self.requiredSymbol(r, wb, "buffer");
        const buffer_id = self.tables.buffers.get(buffer_name) orelse return self.unresolvedRef(r, wb, "buffer", buffer_name);
        // A recurring write is frame-written; an init-only write is not (the
        // plan's lifecycle: init content must not read as clobbering a host
        // write after load).
        if (!self.once_init_emitting) try self.frame_written.put(self.gpa, buffer_id, {});
        // §5 advisory: a pooled write destination inside a guarded arm.
        try self.notePooledQueueWrite(.buffer, buffer_name, r, wb);
        const offset = (try self.optU32(r, wb, "offset")) orelse 0;
        // queue.writeBuffer is a copy like any other, so its destination admits one.
        try self.checkBufferCopyUsage(r, wb, buffer_name, buffer_id, "destination", "buffer");
        // `:data` names one of three things, and the schema's cross-ref target
        // group makes the name resolve to exactly one declaration — so the table
        // that answers decides the opcode, and the order below cannot pick the
        // wrong one. Builtin first (a reserved spelling, plan 05 §1), then the
        // two declared kinds.
        const data = try self.requiredSymbol(r, wb, "data");
        const em = self.builder.getEmitter();
        if (values.mapDataSource(data)) |src_kind| {
            const src_size: u32 = switch (src_kind) {
                .time_uniform, .pointer_uniform => |n| n,
            };
            try self.checkWriteFits(r, wb, buffer_name, buffer_id, offset, src_size, data);
            switch (src_kind) {
                .time_uniform => |size| {
                    // The 12/16-byte windows stay on the `.time` row; only a
                    // size past the fixed 16-byte block (the 20-byte
                    // `pngine-frame-inputs`) selects the frame-index sub-class
                    // mini refuses. One shared boundary predicate, also read by
                    // the payload reader and flat.zig.
                    if (types.selection_facts.timeUniformSelectsFrameIndexes(size))
                        self.noteSelectionFact(.runtime_input_frame_indexes);
                    em.writeTimeUniform(self.gpa, buffer_id, offset, size) catch return error.OutOfMemory;
                },
                .pointer_uniform => |size| em.writePointerUniform(self.gpa, buffer_id, offset, size) catch return error.OutOfMemory,
            }
            return;
        }
        // `control-inputs`: a builtin whose size the DOCUMENT decides (4 bytes
        // per declared control, plan §4.4), so it cannot sit in
        // `mapDataSource`'s fixed table — the count is right here.
        if (std.mem.eql(u8, data, "control-inputs")) return self.emitControlInputsWrite(r, wb, buffer_name, buffer_id, offset);
        if (self.tables.data.get(data)) |did| {
            if (self.tables.data_byte_len.get(data)) |dlen| {
                if (dlen > 0) try self.checkWriteFits(r, wb, buffer_name, buffer_id, offset, dlen, data);
            }
            em.writeBuffer(self.gpa, buffer_id, offset, did) catch return error.OutOfMemory;
            return;
        }
        // A (wasm-call …): call the function, then write its `:returns`-many
        // result bytes. Two opcodes for one key.
        if (self.tables.wasm_calls.get(data) != null) return self.emitWasmCallWrite(data, buffer_id, offset);
        return self.unresolvedRef(r, wb, "as its :data the builtin source, (data …) or (wasm-call …)", data);
    }

    /// One `(write-buffer :data control-inputs)`: the frame's own copy of the
    /// declared controls, 4 bytes each in declaration order (plan §4.4).
    ///
    /// Three rules the fixed builtin table cannot carry, each a located
    /// refusal:
    ///
    /// - at least one control — the spelling is a schema-legal builtin, so a
    ///   document that never declared one is the compiler's to catch;
    /// - `:offset 0` — the controls are ONE packed block and every reader
    ///   (the struct check below, the shader, a debugging host) addresses
    ///   member i at 4·i from the buffer's start;
    /// - no `:pool` — a pooled write reaches one member of the pool, so the
    ///   controls would reach one shader's binding and not another's.
    ///
    /// The buffer-fit check is `checkWriteFits`, the same `pngine-frame-inputs`
    /// path (4·n bytes at the offset). Emits `write_controls`, and records the
    /// buffer for the uniform-table join: a struct bound to it belongs to the
    /// controls, not to plain uniform reflection.
    fn emitControlInputsWrite(self: *Emitter, r: *const Reader, wb: NodeIndex, buffer_name: []const u8, buffer_id: u16, offset: u32) Error!void {
        const n = self.controls.items.len;
        if (n == 0) {
            self.diagnose(.sjon, self.locate(r, wb), "", "control-inputs needs at least one (control …) — no control is declared, so there is no value to write", .{});
            return error.ValidationError;
        }
        if (offset != 0) {
            self.diagnose(.sjon, self.locate(r, wb), "", "'control-inputs' writes at :offset 0 only — the controls are one packed block in declaration order, and the shader struct is checked against exactly that layout", .{});
            return error.ValidationError;
        }
        if (self.tables.buffers.pool(buffer_name) != null) {
            self.diagnose(.sjon, self.locate(r, wb), "", "'control-inputs' cannot write pooled buffer '{s}' — it carries no :pool, because a pooled write reaches only one member and the controls must reach every shader that binds the buffer", .{buffer_name});
            return error.ValidationError;
        }
        const size: u32 = @intCast(4 * n);
        try self.checkWriteFits(r, wb, buffer_name, buffer_id, 0, size, "control-inputs");
        try self.control_buffers.put(self.gpa, buffer_id, .{ .reader = r, .idx = wb });
        self.builder.getEmitter().emitWriteControls(self.gpa, buffer_id, 0, size) catch return error.OutOfMemory;
    }

    fn emitVertexBuffers(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const names = r.vectorNodes(form, "vertex-buffers") orelse return;
        try self.checkSlotListFits(r, form, "vertex-buffers", names.len);
        const offsets = r.vectorNodes(form, "vertex-buffers-pool-offsets");
        const em = self.builder.getEmitter();
        for (names, 0..) |nnode, slot_usize| {
            const slot: u8 = @intCast(slot_usize);
            const bname = r.elemSymbol(nnode) orelse continue;
            const base = self.tables.buffers.get(bname) orelse return self.unresolvedRef(r, form, "buffer", bname);
            const off = try self.poolOffset(r, offsets, slot_usize);
            if (self.tables.buffers.pool(bname)) |bp| {
                try self.checkPoolOffsetFits(r, offsets, slot_usize, "vertex-buffers-pool-offsets", bname, off, bp.size);
                em.setVertexBufferPool(self.gpa, slot, bp.base, bp.size, off) catch return error.OutOfMemory;
            } else {
                em.setVertexBuffer(self.gpa, slot, base) catch return error.OutOfMemory;
            }
        }
    }

    fn emitBindGroups(self: *Emitter, r: *const Reader, form: NodeIndex) Error!void {
        const names = r.vectorNodes(form, "bind-groups") orelse return;
        try self.checkSlotListFits(r, form, "bind-groups", names.len);
        // §5 advisory: this pass's pooled resources, resolved through the
        // groups it binds. Recorded here — at pass emission, when the form in
        // hand IS the pass — so the frame walk only joins by pass name.
        if (r.symbol(form, "name")) |pname| {
            for (names) |nnode| {
                const gname = r.elemSymbol(nnode) orelse continue;
                for (self.group_pool_refs.items) |p| {
                    if (!std.mem.eql(u8, p.owner, gname)) continue;
                    try self.pass_pool_refs.append(self.gpa, .{ .owner = pname, .res = p.res });
                }
            }
        }
        const offsets = r.vectorNodes(form, "bind-groups-pool-offsets");
        // The pass's pipeline picks a layout-less group's instance. Already
        // resolved (or refused) by the caller's `:pipeline` read above.
        const pass_pid: ?u16 = if (r.symbol(form, "pipeline")) |p| self.tables.pipelines.get(p) else null;
        const em = self.builder.getEmitter();
        for (names, 0..) |nnode, slot_usize| {
            const slot: u8 = @intCast(slot_usize);
            const gname = r.elemSymbol(nnode) orelse continue;
            // An omitted instance sets nothing at its slot: the pipeline reaches
            // no group index that high, so there is no layout to bind against.
            const g = (try self.boundGroup(r, form, gname, pass_pid)) orelse continue;
            if (self.record_work) try self.notePassGroup(form, r, slot, gname, g);
            const off = try self.poolOffset(r, offsets, slot_usize);
            if (g.size > 1) {
                try self.checkPoolOffsetFits(r, offsets, slot_usize, "bind-groups-pool-offsets", gname, off, g.size);
                em.setBindGroupPool(self.gpa, slot, g.base, g.size, off) catch return error.OutOfMemory;
            } else {
                em.setBindGroup(self.gpa, slot, g.base) catch return error.OutOfMemory;
            }
        }
    }

    const BoundGroup = struct { base: u16, size: u8 };

    /// Record one bind-group instance's final entry list for the work
    /// description. `pool_idx` is not a parameter on purpose: an entry names
    /// its POOL, and which member a submission binds is run-time state.
    fn noteGroupEntries(self: *Emitter, r: *const Reader, name: []const u8, group_index: u8, base: u16, group_entries: []const GroupEntry) Error!void {
        std.debug.assert(self.record_work); // pre: the caller asked
        std.debug.assert(group_entries.len <= 255); // pre: the cap above held
        const entries = self.gpa.alloc(work.BoundEntry, group_entries.len) catch return error.OutOfMemory;
        errdefer self.gpa.free(entries);
        for (group_entries, entries) |e, *out| {
            const kind: @TypeOf(out.kind) = switch (e) {
                .auto => .buffer,
                .authored => |node| if (r.symbol(node, "buffer") != null)
                    .buffer
                else if (r.symbol(node, "texture") != null)
                    .texture
                else if (r.symbol(node, "texture-view") != null)
                    .texture_view
                else
                    .sampler,
            };
            const resource = switch (e) {
                .auto => |a| a.buffer_name,
                .authored => |node| r.symbol(node, switch (kind) {
                    .buffer => "buffer",
                    .texture => "texture",
                    .texture_view => "texture-view",
                    .sampler => "sampler",
                }) orelse "",
            };
            out.* = .{
                .binding = try self.groupEntryBinding(r, e),
                .kind = kind,
                .resource = resource,
                .inferred = e == .auto,
            };
        }
        std.debug.assert(entries.len == group_entries.len); // post: one row per entry
        self.work_log.groups.append(self.gpa, .{ .name = name, .group_index = group_index, .base = base, .entries = entries }) catch return error.OutOfMemory;
    }

    /// Record one `set_bind_group` for the work description: which named
    /// group the pass or bundle `form` sets at `slot`, and which instance.
    fn notePassGroup(self: *Emitter, form: NodeIndex, r: *const Reader, slot: u8, gname: []const u8, g: BoundGroup) Error!void {
        std.debug.assert(self.record_work); // pre: the caller asked
        const owner = r.symbol(form, "name") orelse return; // a lowered form with no name is no step
        try self.work_log.pass_groups.append(self.gpa, .{ .owner = owner, .slot = slot, .group = gname, .base = g.base, .members = g.size });
    }

    // ---- what the work description reads (work.zig) -----------------------

    /// The id a declared `(buffer …)` reserved, at its pool's base.
    pub fn bufferId(self: *const Emitter, name: []const u8) ?u16 {
        return self.tables.buffers.get(name);
    }

    /// A declared buffer's byte size, as the emitter resolved it (`:size`, a
    /// `:data` source's length, or a WASM data segment).
    pub fn bufferSize(self: *const Emitter, name: []const u8) ?u32 {
        const id = self.tables.buffers.get(name) orelse return null;
        const meta = self.binds.buffer_meta.get(id) orelse return null;
        return meta.size;
    }

    /// The byte length of a `(data …)`, for the queue writes the work
    /// description reads. Null for a name the table does not know.
    pub fn declaredDataBytes(self: *const Emitter, name: []const u8) ?u32 {
        return self.tables.data_byte_len.get(name);
    }

    /// The id a declared `(texture …)` reserved, at its pool's base.
    pub fn textureId(self: *const Emitter, name: []const u8) ?u16 {
        return self.tables.textures.get(name);
    }

    /// The id a `(render-pipeline …)` or `(compute-pipeline …)` reserved.
    pub fn pipelineId(self: *const Emitter, name: []const u8) ?u16 {
        return self.tables.pipelines.get(name);
    }

    /// Resolve a name in a `:bind-groups` list to the wire group it sets under
    /// `pass_pid`: an authored group (one registry entry, whatever the
    /// pipeline) or the instance a layout-less group derived for THIS pipeline.
    /// Null is the omitted instance — a derived group that pruned to nothing
    /// above every group index the pipeline reaches — for which the caller
    /// sets nothing.
    fn boundGroup(self: *Emitter, r: *const Reader, form: NodeIndex, gname: []const u8, pass_pid: ?u16) Error!?BoundGroup {
        std.debug.assert(gname.len > 0);
        if (self.tables.bind_groups.get(gname)) |base| {
            const size: u8 = if (self.tables.bind_groups.pool(gname)) |bp| bp.size else 1;
            return .{ .base = base, .size = size };
        }
        // Emitted nothing, deliberately: see `Tables.omitted_groups`.
        if (self.tables.omitted_groups.contains(gname)) return null;
        if (!self.tables.derived_names.contains(gname)) return self.unresolvedRef(r, form, "bind-group", gname);
        const pid = pass_pid orelse {
            self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}' names no :layout and derives one instance per pipeline, but this form names no :pipeline to pick an instance by — name one, or give the group a :layout", .{gname});
            return error.ValidationError;
        };
        for (self.tables.derived_bind_groups.items) |d| {
            if (d.pipeline != pid or !std.mem.eql(u8, d.name, gname)) continue;
            if (d.omitted) return null;
            return .{ .base = d.base, .size = d.size };
        }
        // Every (group, pipeline) pair a source pass or bundle names was
        // collected before the group emitted, so a miss is a binder the
        // collector cannot see — a lowered pass, or a pipeline that did not
        // resolve when it ran.
        self.diagnose(.sjon, self.locate(r, form), "", "bind-group '{s}' derived no instance for pipeline '{s}' — a group with no :layout derives for the pipelines that source passes and bundles name, resolved before the bind-group phase; give the group a :layout", .{ gname, self.tables.pipelines.nameOf(pid) orelse "?" });
        return error.ValidationError;
    }

    // ---- render pipeline JSON pieces ----

    /// Pure JSON emission — the caller (emitRenderPipeline) runs the stage checks.
    fn appendVertexStage(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, form: NodeIndex) Error!void {
        const vtx = try self.requiredChild(r, form, "vertex");
        const shader_id = try self.stageShader(r, vtx);
        const entry = try self.resolveStageEntry(r, vtx, .vertex);
        try json.appendSlice(self.gpa, "\"vertex\":{\"shader\":");
        try appendInt(self.gpa, json, shader_id);
        try json.appendSlice(self.gpa, ",\"entryPoint\":\"");
        try json.appendSlice(self.gpa, entry);
        try json.append(self.gpa, '"');
        var vb_it = r.childrenWithHead(vtx, "vertex-buffer");
        if (vb_it.next() != null) {
            try json.appendSlice(self.gpa, ",\"buffers\":");
            try self.appendVertexBuffersJson(json, r, vtx);
        }
        try json.append(self.gpa, '}');
    }

    /// Pure JSON emission — the caller (emitRenderPipeline) runs the stage checks.
    fn appendFragmentStage(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, form: NodeIndex) Error!void {
        const frag = r.child(form, "fragment") orelse return;
        const shader_id = try self.stageShader(r, frag);
        const entry = try self.resolveStageEntry(r, frag, .fragment);
        try json.appendSlice(self.gpa, ",\"fragment\":{\"shader\":");
        try appendInt(self.gpa, json, shader_id);
        try json.appendSlice(self.gpa, ",\"entryPoint\":\"");
        try json.appendSlice(self.gpa, entry);
        try json.append(self.gpa, '"');
        // `GPUFragmentState.targets` is REQUIRED. Omitting it used to emit a
        // fragment stage with no targets at all, which every runtime then papered
        // over with its own guess: gpu.js substituted
        // `[{format: preferredCanvasFormat}]`, native substituted BGRA8Unorm. The
        // pipeline "worked" while nobody looked at the attachment it wrote to.
        // `fragment-section`'s `(head :name color-target :min 1)` now says it, so this
        // is the unreachable half of a belt-and-braces pair — kept because a
        // lowering hook builds these forms too.
        var t_it = r.childrenWithHead(frag, "color-target");
        if (t_it.next() == null) {
            self.diagnose(.sjon, self.locate(r, frag), "", "(fragment …) declares no (color-target …) — a fragment stage must name the color targets it writes", .{});
            return error.ValidationError;
        }
        t_it = r.childrenWithHead(frag, "color-target");
        try json.appendSlice(self.gpa, ",\"targets\":[");
        var first = true;
        while (t_it.next()) |c| {
            if (!first) try json.append(self.gpa, ',');
            first = false;
            try self.appendTarget(json, r, c);
        }
        try json.append(self.gpa, ']');
        try json.append(self.gpa, '}');
    }

    fn appendPrimitive(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, prim: NodeIndex) Error!void {
        try json.appendSlice(self.gpa, ",\"primitive\":{");
        var first = true;
        // `:topology` carries a schema `:default triangle-list` since S14 — the
        // `(variant :when [triangle-strip line-strip] …)` that owns
        // `:strip-index-format` needs a discriminant, and SJON requires one
        // present or defaulted. A default is MATERIALIZED into the effective
        // view, and this form mirrors the source, so the key is emitted only
        // when the AUTHOR wrote it. Reading it through `symbol` here would bake
        // `"topology":"triangle-list"` into every descriptor that omits one:
        // measured at +27 bytes on 09_multiple_objects, the corpus's only
        // `(primitive …)` with no topology.
        if (r.authorNode(prim, "topology") != null) {
            if (r.symbol(prim, "topology")) |t| try self.appendJsonStr(json, &first, "topology", t);
        }
        if (r.symbol(prim, "cull-mode")) |cm| try self.appendJsonStr(json, &first, "cullMode", cm);
        if (r.symbol(prim, "front-face")) |ff| try self.appendJsonStr(json, &first, "frontFace", ff);
        if (r.symbol(prim, "strip-index-format")) |sif| try self.appendJsonStr(json, &first, "stripIndexFormat", sif);
        if (r.boolean(prim, "unclipped-depth")) |ud| {
            if (!first) try json.append(self.gpa, ',');
            first = false;
            try json.appendSlice(self.gpa, "\"unclippedDepth\":");
            try json.appendSlice(self.gpa, if (ud) "true" else "false");
        }
        try json.append(self.gpa, '}');
    }

    /// Append a `depthStencil` object. Emits only authored keys (no defaults), so
    /// it structurally matches the legacy property-by-property JSON.
    fn appendDepthStencil(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, ds: NodeIndex) Error!void {
        try json.appendSlice(self.gpa, ",\"depthStencil\":{");
        var first = true;
        if (r.symbol(ds, "format")) |f| try self.appendJsonStr(json, &first, "format", f);
        if (r.boolean(ds, "depth-write-enabled")) |b| try self.appendJsonBool(json, &first, "depthWriteEnabled", b);
        if (r.symbol(ds, "depth-compare")) |c| try self.appendJsonStr(json, &first, "depthCompare", c);
        // Depth bias (shadow maps / depth pre-pass) — legacy pipelines.zig:663-673
        // emits depthBias as an int, slope-scale/clamp as floats. The oracle
        // compares descriptors structurally, so key order here is irrelevant.
        // Signed: `GPUDepthBiasValue` is a `long`, and a NEGATIVE constant bias is
        // the useful one (it pulls fragments toward the viewer, which is how a
        // wireframe pass layers over the solid one it traces). Read as a real and
        // truncate, because the u32 readers return null for a negative literal —
        // which is how `:depth-bias -1` used to vanish between validation and the
        // descriptor with nothing reported.
        if (try self.optF64(r, ds, "depth-bias")) |m| try self.appendJsonNum(json, &first, "depthBias", @as(i32, @intFromFloat(m)));
        if (try self.optF64(r, ds, "depth-bias-slope-scale")) |v| try self.appendJsonNum(json, &first, "depthBiasSlopeScale", v);
        if (try self.optF64(r, ds, "depth-bias-clamp")) |v| try self.appendJsonNum(json, &first, "depthBiasClamp", v);
        if (try self.optU32(r, ds, "stencil-read-mask")) |m| try self.appendJsonNum(json, &first, "stencilReadMask", m);
        if (try self.optU32(r, ds, "stencil-write-mask")) |m| try self.appendJsonNum(json, &first, "stencilWriteMask", m);
        if (r.child(ds, "stencil-front")) |sf| try self.appendStencilFace(json, &first, r, sf, "stencilFront");
        if (r.child(ds, "stencil-back")) |sb| try self.appendStencilFace(json, &first, r, sb, "stencilBack");
        try json.append(self.gpa, '}');
    }

    /// Append a stencil face object `"key":{compare,failOp,depthFailOp,passOp}`
    /// (only authored keys), mirroring the legacy `buildStencilFaceJson`.
    fn appendStencilFace(self: *Emitter, json: *std.ArrayList(u8), first: *bool, r: *const Reader, face: NodeIndex, key: []const u8) Error!void {
        if (!first.*) try json.append(self.gpa, ',');
        first.* = false;
        try json.append(self.gpa, '"');
        try json.appendSlice(self.gpa, key);
        try json.appendSlice(self.gpa, "\":{");
        var f2 = true;
        if (r.symbol(face, "compare")) |c| try self.appendJsonStr(json, &f2, "compare", c);
        if (r.symbol(face, "fail-op")) |o| try self.appendJsonStr(json, &f2, "failOp", o);
        if (r.symbol(face, "depth-fail-op")) |o| try self.appendJsonStr(json, &f2, "depthFailOp", o);
        if (r.symbol(face, "pass-op")) |o| try self.appendJsonStr(json, &f2, "passOp", o);
        try json.append(self.gpa, '}');
    }

    /// Append `"key":"val"`, prefixing a comma after the first property.
    ///
    /// `val` goes in unescaped, which is correct only because every value that
    /// reaches here is a schema-validated symbol or enum spelling — a member of
    /// a closed set, none of which contains a quote, a backslash or a newline.
    /// The assertion is that precondition made checkable: route a free-text key
    /// through this and the debug build says so, instead of the payload
    /// carrying JSON that no parser accepts.
    fn appendJsonStr(self: *Emitter, json: *std.ArrayList(u8), first: *bool, key: []const u8, val: []const u8) Error!void {
        std.debug.assert(std.mem.indexOfAny(u8, val, "\"\\\n") == null);
        if (!first.*) try json.append(self.gpa, ',');
        first.* = false;
        try json.append(self.gpa, '"');
        try json.appendSlice(self.gpa, key);
        try json.appendSlice(self.gpa, "\":\"");
        try json.appendSlice(self.gpa, val);
        try json.append(self.gpa, '"');
    }

    /// Append a `multisample` object. Emits only authored keys.
    fn appendMultisample(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, ms: NodeIndex) Error!void {
        try json.appendSlice(self.gpa, ",\"multisample\":{");
        var first = true;
        if (try self.optU32(r, ms, "count")) |c| try self.appendJsonNum(json, &first, "count", c);
        if (try self.optU32(r, ms, "mask")) |m| try self.appendJsonNum(json, &first, "mask", m);
        if (r.boolean(ms, "alpha-to-coverage-enabled")) |b| try self.appendJsonBool(json, &first, "alphaToCoverageEnabled", b);
        try json.append(self.gpa, '}');
    }

    /// Append `"key":<number>`, prefixing a comma after the first property.
    ///
    /// One helper for all three numeric shapes the descriptors carry — u32 (most
    /// fields), i32 (`depthBias`, the only signed one) and f64 — because all
    /// three emit the SAME JSON. `{d}` renders an integral float as `1` rather
    /// than `1.0`, mirroring pipelines.zig's appendFloatProperty, and the parity
    /// oracle compares pipeline descriptors structurally, so `1` and `1.0` are
    /// equivalent. They were three byte-identical bodies before, kept apart only
    /// because the unsigned one was typed `u32`.
    ///
    /// Integers format into a stack buffer (11 chars covers every i32/u32); a
    /// float goes through `allocPrint`, whose output has no such short bound.
    fn appendJsonNum(self: *Emitter, json: *std.ArrayList(u8), first: *bool, key: []const u8, val: anytype) Error!void {
        if (!first.*) try json.append(self.gpa, ',');
        first.* = false;
        try json.append(self.gpa, '"');
        try json.appendSlice(self.gpa, key);
        try json.appendSlice(self.gpa, "\":");

        switch (@typeInfo(@TypeOf(val))) {
            .int, .comptime_int => {
                var buf: [12]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{d}", .{val}) catch unreachable; // 11 chars max
                try json.appendSlice(self.gpa, text);
            },
            else => {
                const text = std.fmt.allocPrint(self.gpa, "{d}", .{val}) catch return error.OutOfMemory;
                defer self.gpa.free(text);
                try json.appendSlice(self.gpa, text);
            },
        }
    }

    /// Append `"key":true|false`, prefixing a comma after the first property.
    fn appendJsonBool(self: *Emitter, json: *std.ArrayList(u8), first: *bool, key: []const u8, val: bool) Error!void {
        if (!first.*) try json.append(self.gpa, ',');
        first.* = false;
        try json.append(self.gpa, '"');
        try json.appendSlice(self.gpa, key);
        try json.appendSlice(self.gpa, "\":");
        try json.appendSlice(self.gpa, if (val) "true" else "false");
    }

    /// Append `"key":` (an object/array value follows), comma-prefixed after the first.
    fn appendJsonKey(self: *Emitter, json: *std.ArrayList(u8), first: *bool, key: []const u8) Error!void {
        if (!first.*) try json.append(self.gpa, ',');
        first.* = false;
        try json.append(self.gpa, '"');
        try json.appendSlice(self.gpa, key);
        try json.appendSlice(self.gpa, "\":");
    }

    /// Append one fragment color target: optional format (preferred-canvas-format
    /// omitted, matching legacy), optional blend object, optional writeMask.
    fn appendTarget(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, target: NodeIndex) Error!void {
        try json.append(self.gpa, '{');
        var first = true;
        if (r.symbol(target, "format")) |fmt| {
            if (!std.mem.eql(u8, fmt, "preferred-canvas-format")) try self.appendJsonStr(json, &first, "format", fmt);
        }
        if (r.child(target, "blend")) |blend| {
            try self.appendJsonKey(json, &first, "blend");
            try self.appendBlend(json, r, blend);
        }
        if (r.authorNode(target, "write-mask")) |_| {
            try self.appendJsonNum(json, &first, "writeMask", try writeMaskValue(self, r, target));
        }
        try json.append(self.gpa, '}');
    }

    /// Append a blend object `{"color":{…},"alpha":{…}}`.
    fn appendBlend(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, blend: NodeIndex) Error!void {
        try json.append(self.gpa, '{');
        var first = true;
        if (r.child(blend, "color")) |c| {
            try self.appendJsonKey(json, &first, "color");
            try self.appendBlendComponent(json, r, c);
        }
        if (r.child(blend, "alpha")) |a| {
            try self.appendJsonKey(json, &first, "alpha");
            try self.appendBlendComponent(json, r, a);
        }
        try json.append(self.gpa, '}');
    }

    /// Append a blend component `{"srcFactor":…,"dstFactor":…[,"operation":…]}`.
    fn appendBlendComponent(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, comp: NodeIndex) Error!void {
        try json.append(self.gpa, '{');
        var first = true;
        if (r.symbol(comp, "src-factor")) |sf| try self.appendJsonStr(json, &first, "srcFactor", sf);
        if (r.symbol(comp, "dst-factor")) |df| try self.appendJsonStr(json, &first, "dstFactor", df);
        if (r.symbol(comp, "operation")) |op| try self.appendJsonStr(json, &first, "operation", op);
        try json.append(self.gpa, '}');
    }

    /// `stage` is the `(vertex …)` form itself: the `(vertex-buffer …)` layouts
    /// are its direct children since 02 R3 dropped the `(buffers …)` wrapper.
    fn appendVertexBuffersJson(self: *Emitter, json: *std.ArrayList(u8), r: *const Reader, stage: NodeIndex) Error!void {
        try json.append(self.gpa, '[');
        var first = true;
        var vb_it = r.childrenWithHead(stage, "vertex-buffer");
        while (vb_it.next()) |vb| {
            if (!first) try json.append(self.gpa, ',');
            first = false;
            try json.appendSlice(self.gpa, "{\"arrayStride\":");
            // vertex-buffer children only exist on authored pipelines (hook-emitted
            // pipelines carry targets only) and the schema requires :array-stride.
            const stride = try self.requiredU32(r, vb, "array-stride");
            try appendInt(self.gpa, json, stride);
            // stepMode only when explicitly authored (matches legacy "emit if present").
            if (r.authorNode(vb, "step-mode")) |_| {
                if (r.symbol(vb, "step-mode")) |sm| {
                    try json.appendSlice(self.gpa, ",\"stepMode\":\"");
                    try json.appendSlice(self.gpa, sm);
                    try json.append(self.gpa, '"');
                }
            }
            try json.appendSlice(self.gpa, ",\"attributes\":[");
            var afirst = true;
            var attr_it = r.childrenWithHead(vb, "attribute");
            while (attr_it.next()) |attr| {
                if (!afirst) try json.append(self.gpa, ',');
                afirst = false;
                // attribute is source-only; all three keys are schema-required.
                const loc = try self.requiredU32(r, attr, "shader-location");
                const off = try self.requiredU32(r, attr, "offset");
                const fmt = try self.requiredSymbol(r, attr, "format");
                try json.appendSlice(self.gpa, "{\"shaderLocation\":");
                try appendInt(self.gpa, json, loc);
                try json.appendSlice(self.gpa, ",\"offset\":");
                try appendInt(self.gpa, json, off);
                try json.appendSlice(self.gpa, ",\"format\":\"");
                try json.appendSlice(self.gpa, fmt);
                try json.appendSlice(self.gpa, "\"}");
            }
            try json.appendSlice(self.gpa, "]}");
        }
        try json.append(self.gpa, ']');
    }

    /// A pipeline stage's shader id. `GPUProgrammableStage.module` is REQUIRED
    /// in the IDL, and the schema demands it — `:module` is a required key of
    /// `(vertex …)`/`(fragment …)`/`(compute …)` (overhaul/03: the stage is a form
    /// with keys), so a stage with no `:module` is a located `missing_required_key`
    /// at validation and the missing arm below is unreachable (kept as an internal
    /// guard, since a wrong id is the worst possible answer here).
    ///
    /// It used to `return 0` three times over: a stage with no `(module …)`, an
    /// unparseable one, or a name absent from the shader table all silently bound
    /// shader 0 — whatever module happened to be declared first. The document
    /// compiled clean and aborted on a real GPU with "RenderPipeline with ''
    /// label is invalid" (reproduced). Zero is a valid id, which is precisely
    /// why it makes such a bad "missing". (spec/09 step B; the schema half was
    /// SJON 1.2.0's S1 head bounds, then overhaul/03's required `:module` key.)
    fn stageShader(self: *Emitter, r: *const Reader, section: NodeIndex) Error!u16 {
        const loc = self.locate(r, section);
        const mname = r.symbol(section, "module") orelse {
            self.diagnose(.sjon, loc, "", "internal: pipeline stage has no :module after validation — every stage must name the (shader-module …) it runs", .{});
            return error.ValidationError;
        };
        return self.tables.shaders.get(mname) orelse {
            self.diagnose(.sjon, loc, "", "pipeline stage names shader module '{s}', which no (shader-module …) form declares", .{mname});
            return error.ValidationError;
        };
    }
};

// ----------------------------------------------------------------------
// Free helpers
// ----------------------------------------------------------------------

/// Free a reflected entry-point set: its keys are gpa-owned dupes.
fn freeEntrySet(gpa: Allocator, set: *EntrySet) void {
    var it = set.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    set.deinit(gpa);
}

/// A pipeline's `:layout`: null when it is `auto` (the union's first arm, and
/// the value that reserves the name), else the `(pipeline-layout …)` it names.
/// One reader for both pipeline kinds, so their descriptors cannot disagree
/// about what `auto` means — which is what the two-keys-and-an-exclusive-group
/// spelling made possible.
fn pipelineLayoutName(r: *const Reader, form: NodeIndex) ?[]const u8 {
    const lay = r.symbol(form, "layout") orelse return null;
    std.debug.assert(lay.len > 0);
    if (std.mem.eql(u8, lay, "auto")) return null;
    return lay;
}

/// `write-mask` is an integer bitmask or the symbol `all` (→ 15).
///
/// The symbol arm is read FIRST and by name. It used to be read by not being
/// read: the numeric reader returned null for a symbol and the fallback below
/// meant "all", which was right for `all` and equally right for `everything` —
/// the F8 hole 05 §4 closes with a one-member set. It also stopped being merely
/// sloppy the moment the numeric read started evaluating: `all` is not a
/// binding in the expr env, so an evaluating read of it is an emit error.
fn writeMaskValue(em: *Emitter, r: *const Reader, target: NodeIndex) Emitter.Error!u32 {
    if (r.symbol(target, "write-mask")) |sym| {
        if (std.mem.eql(u8, sym, "all")) return 0xF;
        // The schema's member-set makes this unreachable; if it fires, the
        // schema and this function disagree about the member list.
        em.diagnose(.sjon, em.locate(r, target), "", "internal: ':write-mask {s}' is not a write-mask symbol the emitter knows", .{sym});
        return error.EmitError;
    }
    if (try em.optU32(r, target, "write-mask")) |n| return n;
    return 0xF; // absent → WebGPU's own default, ALL
}

/// Ping-pong / pool index resolution shared by the buffer and texture bind paths:
/// `base + (pp + pool_idx) % size` — the pool instance a `(entry … :ping-pong P)`
/// entry reads in pool slot `pool_idx`.
fn poolResolve(base: u16, pp: u32, pool_idx: u8, size: u8) u16 {
    return base + @as(u16, @intCast((pp + pool_idx) % size));
}

/// ASCII identifier byte for the WGSL feature scan. WGSL identifiers are
/// Unicode; the features a surface can require (`f16`, `clip_distances`,
/// `dual_source_blending`, `subgroups`, `timestamp_query`) are ASCII, and a
/// non-ASCII name simply does not match this scanner rather than panicking.
fn isWgslIdent(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_';
}

fn isWgslSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

/// Overwrite every WGSL comment in `text` with spaces, so the comma-splitting
/// that reads an `enable` list cannot see a comma or name inside one. Block
/// comments are not nested here, matching the outer feature scan.
fn blankWgslComments(text: []u8) void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') : (i += 1) text[i] = ' ';
            continue;
        }
        if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '*') {
            text[i] = ' ';
            text[i + 1] = ' ';
            i += 2;
            while (i < text.len) {
                if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '/') {
                    text[i] = ' ';
                    text[i + 1] = ' ';
                    i += 2;
                    break;
                }
                text[i] = ' ';
                i += 1;
            }
            continue;
        }
        i += 1;
    }
}

/// Authored device-limit keys: the SJON kebab-case key ↔ the EXACT WebGPU
/// camelCase limit name interned into the string table (so gpu.js/native need no
/// hardcoded name map). kebab→camel is NOT mechanical (`…-2d` → `…2D`, capital
/// D) — this table is the single source of truth. Mirrors the schema's
/// `(form :name limits …)` keys 1:1. (Arc-3 §5.3b)
const device_limit_pairs = [_]struct { kebab: []const u8, camel: []const u8 }{
    .{ .kebab = "max-texture-dimension-1d", .camel = "maxTextureDimension1D" },
    .{ .kebab = "max-texture-dimension-2d", .camel = "maxTextureDimension2D" },
    .{ .kebab = "max-texture-dimension-3d", .camel = "maxTextureDimension3D" },
    .{ .kebab = "max-texture-array-layers", .camel = "maxTextureArrayLayers" },
    .{ .kebab = "max-bind-groups", .camel = "maxBindGroups" },
    .{ .kebab = "max-bind-groups-plus-vertex-buffers", .camel = "maxBindGroupsPlusVertexBuffers" },
    .{ .kebab = "max-bindings-per-bind-group", .camel = "maxBindingsPerBindGroup" },
    .{ .kebab = "max-dynamic-uniform-buffers-per-pipeline-layout", .camel = "maxDynamicUniformBuffersPerPipelineLayout" },
    .{ .kebab = "max-dynamic-storage-buffers-per-pipeline-layout", .camel = "maxDynamicStorageBuffersPerPipelineLayout" },
    .{ .kebab = "max-sampled-textures-per-shader-stage", .camel = "maxSampledTexturesPerShaderStage" },
    .{ .kebab = "max-samplers-per-shader-stage", .camel = "maxSamplersPerShaderStage" },
    .{ .kebab = "max-storage-buffers-per-shader-stage", .camel = "maxStorageBuffersPerShaderStage" },
    .{ .kebab = "max-storage-buffers-in-vertex-stage", .camel = "maxStorageBuffersInVertexStage" },
    .{ .kebab = "max-storage-buffers-in-fragment-stage", .camel = "maxStorageBuffersInFragmentStage" },
    .{ .kebab = "max-storage-textures-per-shader-stage", .camel = "maxStorageTexturesPerShaderStage" },
    .{ .kebab = "max-storage-textures-in-vertex-stage", .camel = "maxStorageTexturesInVertexStage" },
    .{ .kebab = "max-storage-textures-in-fragment-stage", .camel = "maxStorageTexturesInFragmentStage" },
    .{ .kebab = "max-immediate-size", .camel = "maxImmediateSize" },
    .{ .kebab = "max-uniform-buffers-per-shader-stage", .camel = "maxUniformBuffersPerShaderStage" },
    .{ .kebab = "max-uniform-buffer-binding-size", .camel = "maxUniformBufferBindingSize" },
    .{ .kebab = "max-storage-buffer-binding-size", .camel = "maxStorageBufferBindingSize" },
    .{ .kebab = "min-uniform-buffer-offset-alignment", .camel = "minUniformBufferOffsetAlignment" },
    .{ .kebab = "min-storage-buffer-offset-alignment", .camel = "minStorageBufferOffsetAlignment" },
    .{ .kebab = "max-vertex-buffers", .camel = "maxVertexBuffers" },
    .{ .kebab = "max-buffer-size", .camel = "maxBufferSize" },
    .{ .kebab = "max-vertex-attributes", .camel = "maxVertexAttributes" },
    .{ .kebab = "max-vertex-buffer-array-stride", .camel = "maxVertexBufferArrayStride" },
    .{ .kebab = "max-inter-stage-shader-variables", .camel = "maxInterStageShaderVariables" },
    .{ .kebab = "max-color-attachments", .camel = "maxColorAttachments" },
    .{ .kebab = "max-color-attachment-bytes-per-sample", .camel = "maxColorAttachmentBytesPerSample" },
    .{ .kebab = "max-compute-workgroup-storage-size", .camel = "maxComputeWorkgroupStorageSize" },
    .{ .kebab = "max-compute-invocations-per-workgroup", .camel = "maxComputeInvocationsPerWorkgroup" },
    .{ .kebab = "max-compute-workgroup-size-x", .camel = "maxComputeWorkgroupSizeX" },
    .{ .kebab = "max-compute-workgroup-size-y", .camel = "maxComputeWorkgroupSizeY" },
    .{ .kebab = "max-compute-workgroup-size-z", .camel = "maxComputeWorkgroupSizeZ" },
    .{ .kebab = "max-compute-workgroups-per-dimension", .camel = "maxComputeWorkgroupsPerDimension" },
};

/// The resource kind a SJON `(entry …)` entry declares — mirrors `bindGroupEntry`'s
/// present-resource resolution (buffer / sampler / texture). Returns null when no
/// resource sub-key is present (the schema's exclusive-group makes that
/// unreachable in practice, but a null keeps the caller total). Pure.
/// Does one stage's resolved entry point statically reach `name`? The stage
/// counterpart of `pipelineReachesBinding`: an empty entry (unresolvable) reads
/// as "every entry", the conservative direction. `:auto-uniforms` uses this at
/// plan time, before pipeline ids exist, against the source pipeline's stages.
fn autoStageReaches(rd: *const reflect.ReflectionData, entry: []const u8, name: []const u8) bool {
    if (entry.len == 0) return uniforms.bindingUsedByAnyEntry(rd, name);
    for (rd.entry_points) |ep| {
        if (!std.mem.eql(u8, ep.name, entry)) continue;
        for (ep.resources) |resource| {
            if (std.mem.eql(u8, resource, name)) return true;
        }
    }
    return false;
}

/// The word an `:auto-uniforms` refusal uses for a reflected handle binding.
/// Empty for buffer resources (the caller prints the address space instead).
fn reflectedHandleKind(resource: reflect.Resource) []const u8 {
    return switch (resource) {
        .texture => "texture",
        .sampler => "sampler",
        .buffer => "",
    };
}

fn bindEntryKind(r: *const Reader, entry: NodeIndex) ?BindKind {
    if (r.symbol(entry, "buffer") != null) return .buffer;
    if (r.symbol(entry, "sampler") != null) return .sampler;
    if (r.symbol(entry, "texture") != null) return .texture;
    // An explicit (texture-view …) is a texture binding to the shader (WGSL
    // reflects it as a `texture_*` resource), so the R1 bind-kind check treats it
    // the same as a direct texture.
    if (r.symbol(entry, "texture-view") != null) return .texture;
    return null;
}

/// A clear-value channel's f32 bit pattern, the shape the wire carries.
/// Replaces `floatToU8`, which quantized to 1/255 AND clamped to [0,1].
fn floatBits(v: f64) u32 {
    return @bitCast(@as(f32, @floatCast(v)));
}

fn appendU16LE(gpa: Allocator, list: *std.ArrayList(u8), v: u16) Allocator.Error!void {
    try list.append(gpa, @intCast(v & 0xFF));
    try list.append(gpa, @intCast(v >> 8));
}

fn appendU32LE(gpa: Allocator, list: *std.ArrayList(u8), v: u32) Allocator.Error!void {
    try list.append(gpa, @intCast(v & 0xFF));
    try list.append(gpa, @intCast((v >> 8) & 0xFF));
    try list.append(gpa, @intCast((v >> 16) & 0xFF));
    try list.append(gpa, @intCast(v >> 24));
}

fn appendInt(gpa: Allocator, list: *std.ArrayList(u8), v: u32) Allocator.Error!void {
    var buf: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    try list.appendSlice(gpa, s);
}
