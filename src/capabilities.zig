//! Surface capability registry.
//!
//! One source of truth for "which pngine surface can execute this
//! requirement". The generated `schema/surface-capabilities.json` and
//! `docs/capabilities.md` are projections of this table, never a second
//! source; `tools/capabilities_export.zig` writes them and verifies them.
//!
//! Three separate concepts, deliberately never merged (VGPU-02):
//!
//! 1. a language feature (a schema form, or sugar that lowers to forms);
//! 2. an execution requirement (an opcode, a plugin, an ABI export, a device
//!    feature or limit — what the compiled payload needs afterwards);
//! 3. a surface capability (what a named exporter/runtime can execute).
//!
//! Device support is queried separately and MUST NOT be inferred from a
//! `surfaces` cell. A capable browser surface on a weak adapter still refuses
//! a device feature; the "Device requirements" column of the generated doc is
//! the only place those facts live.
//!
//! A verdict is read from the shipping code, not guessed:
//!
//! * `mini` is `supported` for an opcode only when `src/cli/flat.zig` (or the
//!   pNGf player it feeds) can express it; pNGf is a static, texture-free,
//!   WASM-free stream, and the writer refuses what it cannot decode rather
//!   than silently dropping it.
//! * `html` is `supported` only when `src/cli/js_codegen.zig` can emit the
//!   command (its `familyOf` / emitter arms are exhaustive).
//! * `viewer`, `dev`, `core` and `play` are the general in-browser runtime
//!   profiles. They execute the payload's executor and the plugin set the
//!   runtime ships; `play` embeds the production `dev` runtime.
//! * `inspect` is the reference dispatcher over `MockGPU`; `deep_inspect` is
//!   the shipping executor under WAMR. Both decode and record the command.
//! * `native` is the wgpu backend (`src/executor/wgpu_native_gpu.zig`); an
//!   operation the backend explicitly stubs is `unsupported` here.
//! * `node` has no headless renderer: the surface refuses `load`/`draw`/
//!   `readTexture` with `PngineCapabilityError` / `headless-backend-unavailable`.
//!
//! `unknown` is legal and must explain itself in the same reason column:
//! it means the reader could not establish the verdict from the code. Prefer
//! it over a guess.

const std = @import("std");
// Module imports (not relative file hops): the CLI reaches this registry
// through the `pngine` library, whose `OpCode`/`Plugin` come from this same
// `types` module. A second file-level copy would make `OpcodeSet` values from
// the bytecode module a different type from the enum this file reads.
const types = @import("types");
const opcodes = types.opcodes;
const plugins = types.plugins;

pub const REGISTRY_VERSION = "1";

pub const Surface = enum { viewer, dev, core, mini, html, play, inspect, deep_inspect, native, node };

pub const surface_count: usize = @typeInfo(Surface).@"enum".field_names.len;

pub const Support = enum { supported, unsupported, unknown };

pub const Requirement = struct {
    id: []const u8,
    summary: []const u8,
    forms: []const []const u8,
    opcodes: []const []const u8,
    plugins: []const []const u8,
    abi_requirements: []const []const u8,
    surfaces: [surface_count]Support,
    reason_by_surface: [surface_count][]const u8,
    documentation_anchor: []const u8,

    /// This row's verdict for one surface, read exactly as the generated
    /// matrix projects it.
    pub fn support(self: Requirement, surface: Surface) Support {
        return self.surfaces[@backingInt(surface)];
    }

    /// The sentence explaining a non-supported cell. Empty iff supported
    /// (asserted by the test below).
    pub fn reason(self: Requirement, surface: Surface) []const u8 {
        return self.reason_by_surface[@backingInt(surface)];
    }
};

/// The CLI name of one surface: lower-case kebab-case, exactly what
/// `validate --target` accepts and what `targets[].name` prints.
///
/// `deep_inspect` is the only enum tag whose spelling differs
/// (`deep-inspect`); naming every surface here keeps the flags, the generated
/// matrix's keys and the verdict output derivable from one list.
pub fn surfaceName(surface: Surface) []const u8 {
    return switch (surface) {
        .viewer => "viewer",
        .dev => "dev",
        .core => "core",
        .mini => "mini",
        .html => "html",
        .play => "play",
        .inspect => "inspect",
        .deep_inspect => "deep-inspect",
        .native => "native",
        .node => "node",
    };
}

/// Parse a `validate --target` name. Returns null for anything that is not one
/// of the ten CLI names; the caller exits 1 and lists the valid set.
pub fn surfaceFromName(name: []const u8) ?Surface {
    inline for (@typeInfo(Surface).@"enum".field_names) |field_name| {
        const surface: Surface = @field(Surface, field_name);
        if (std.mem.eql(u8, name, surfaceName(surface))) return surface;
    }
    return null;
}

/// The index of the requirement row that names `op`, or null for an opcode the
/// SJON frontend never emits (`NOT_EMITTED`). Every `OpCode` member is in
/// exactly one row or exactly one `NOT_EMITTED` entry — the unit test below
/// iterates the enum and proves it, so a new opcode cannot silently arrive
/// unclassified.
pub fn requirementIndexForOpcode(op: opcodes.OpCode) ?usize {
    const name = @tagName(op);
    for (REQUIREMENTS, 0..) |row, i| {
        for (row.opcodes) |row_op| {
            if (std.mem.eql(u8, row_op, name)) return i;
        }
    }
    return null;
}

/// The stable requirement id a refusal names, from the opcode tag name its
/// captured command records. MockGPU's `CallType` tags are the opcode tags
/// (`create_image_bitmap` records `create_image_bitmap`), so the two writers
/// read one lookup rather than keeping a second name table.
///
/// A name that is not an `OpCode`, or names a documented `NOT_EMITTED` slot,
/// answers the `document.empty` pseudo requirement: no row classifies it, and
/// a refusal must still cite a stable id. Every refusal arm in the CLI maps a
/// *reachable* command, so an empty answer here is a bug the call-type test in
/// `flat.zig` names rather than a normal path.
pub fn requirementIdForOpcodeName(name: []const u8) []const u8 {
    inline for (@typeInfo(opcodes.OpCode).@"enum".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) {
            const op: opcodes.OpCode = @field(opcodes.OpCode, field_name);
            if (requirementIndexForOpcode(op)) |row_index| return REQUIREMENTS[row_index].id;
            return EMPTY_REQUIREMENT_ID;
        }
    }
    return EMPTY_REQUIREMENT_ID;
}

/// The row index whose id is exactly `id`, or null. Used by readers that hold
/// requirement ids (a PNG's per-payload lists) and need the registry row back
/// for the container aggregate; `document.empty` is never a row.
pub fn requirementIndexForId(id: []const u8) ?usize {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, id)) return i;
    }
    return null;
}

/// The row a selection fact governs (VGPU-02 R63). A fact is how a payload
/// reaches a sub-class that owns no opcode of its own; the mapping is a
/// closed switch, so adding a fact without a row is a compile error.
pub fn requirementIndexForFact(fact: types.SelectionFact) usize {
    return switch (fact) {
        .runtime_input_frame_indexes => runtime_uniforms_frame_indexes_index,
        .write_texture_dynamic_extent => write_texture_dynamic_extent_index,
        .frame_structure_multi => frame_structure_multi_index,
    };
}

/// Forms that emit nothing of their own: constants, imports, descriptor
/// fragments, data carriers, and sugar that lowers to rows above. Each names
/// the row(s) it lowers to so the inventory gate has nowhere to hide.
pub const AuthoringOnly = struct {
    form: []const u8,
    reason: []const u8,
};

/// Opcodes that exist only to keep a reserved wire slot decodable. They are
/// never emitted by the SJON frontend (or only by wire-conformance fixtures)
/// and are in no requirement row. Each carries the source comment that says
/// so.
pub const NotEmitted = struct {
    name: []const u8,
    reason: []const u8,
};

/// A **pseudo requirement**: the stable id a target refusal cites when the
/// payload reaches no registry row at all. No payload can contain it — it
/// classifies no opcode and no form — and it is deliberately not a member of
/// `REQUIREMENTS`; it exists so the one refusal that has no row (a payload that
/// reaches none) still carries a stable, greppable id instead of `null`.
pub const EMPTY_REQUIREMENT_ID = "document.empty";

pub const REQUIREMENTS = [_]Requirement{
    .{
        .id = "device.limits",
        .summary = "Authored device limits: the `(limits …)` form's requiredLimits table, requested at device creation (npm/pngine/src/worker-core.js:367-374; src/cli/js_codegen.zig:772-785; src/executor/wgpu_native_gpu.zig:390-413). This row covers the authored-limit form only; WGSL/device features (enable f16, timestamps, dual-source blend) are reported as `features` on the `resource.shader` row.",
        .forms = &.{"limits"},
        .opcodes = &.{},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .unknown, .unknown, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig:125-130 refuses a limits-bearing pNGf and render.zig:670-685 renders the refusal — mini's bare requestDevice cannot express requiredLimits", "", "", "the MockGPU reference dispatcher creates no device, so whether the authored limits would be accepted cannot be established; it neither requests nor checks them", "the WAMR run creates no device, so whether the authored limits would be accepted cannot be established: src/wasm_entry.zig never reads the limits table, and the readers are flat.zig:125, js_codegen.zig:772, render.zig:1053 and native_api.zig:156, none of which runs here", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "device.limits",
    },
    .{
        .id = "document.animation",
        .summary = "PNGB animation table (scenes and timeline); host-side state with no opcode of its own. No SJON form emits the table (bytecode/emitter.zig:60,124 only ORs pluginForOpcode, which never returns `.animation`), so this row is reachable only from a hand-built payload. Where it exists, inspect reports has_animation (src/cli/inspect/executor.zig:86-87) and the native API still schedules from it (src/native_api.zig:544,679).",
        .forms = &.{},
        .opcodes = &.{},
        .plugins = &.{"animation"},
        .abi_requirements = &.{},
        .surfaces = .{ .unsupported, .unsupported, .unsupported, .unsupported, .unsupported, .unsupported, .supported, .unsupported, .supported, .unsupported },
        .reason_by_surface = .{ "the shipping executor retired the time-to-scene scheduler (src/wasm_entry.zig:246-253); the table is never read", "the shipping executor retired the time-to-scene scheduler (src/wasm_entry.zig:246-253); the table is never read", "the core profile is the dispatcher only, and the shipping executor retired the time-to-scene scheduler (src/wasm_entry.zig:246-253); the table is never read", "pNGf carries no animation table and its player has no time-to-scene scheduler (src/cli/flat.zig:24)", "the single-file player's rAF loop is driven by time-uniform writes, not the animation table (src/cli/js_codegen.zig:1008)", "the shipping executor retired the time-to-scene scheduler (src/wasm_entry.zig:246-253) and the JS timeline arm is gone (npm/pngine/src/playback-state.js:17-23); the table is never read", "", "the WAMR run is the shipping executor, whose time-to-scene scheduler is retired (src/wasm_entry.zig:246-253); the table is never read", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "document.animation",
    },
    .{
        .id = "frame.controls",
        .summary = "Frame-program controls and guards: declared slots, the controls write, and the skip guards. An (activate …) request wraps each site of the passes it names in the same guards.",
        .forms = &.{ "control", "step-group", "activate" },
        .opcodes = &.{ "define_control", "write_controls", "exec_if", "exec_skip" },
        .plugins = &.{"core"},
        .abi_requirements = &.{"getControlPtr"},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "pNGf cannot carry a control table; flat.zig refuses the frame-control requirement", "the single-file player cannot carry a control table; js_codegen refuses the frame-control requirement", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "frame.controls",
    },
    .{
        .id = "frame.structure.multi",
        .summary = "More than one top-level `(frame …)` in one payload. The general runtime executes every frame (src/executor/dispatcher/frame.zig:69-78; dispatcher.zig:1013-1027). Both static writers run the whole payload once through `Dispatcher.execute_all` at export time (src/cli/flat.zig:139, src/cli/js_codegen.zig's capture), so their command stream records every frame back to back — but the capture cannot select a frame at run time: neither pNGf nor the single-file page has frame switching, so every recorded command replays on every frame. Refused by the pre-capture scan in `src/cli/render.zig`. Reached by the selection fact `frame_structure_multi`, not by an opcode: the frame opcodes belong to `frame.structure.single`.",
        .forms = &.{},
        .opcodes = &.{},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig's capture runs every frame back to back (Dispatcher.execute_all), but pNGf has no frame switching, so it cannot select a frame at run time and every recorded command replays; the pre-capture scan refuses the payload", "js_codegen.zig's capture runs every frame back to back, but the single-file page has no frame switching, so it cannot select a frame at run time and every recorded command replays; the pre-capture scan refuses the payload", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "frame.structure.multi",
    },
    .{
        .id = "frame.structure.single",
        .summary = "A single frame definition and the pass executions it performs. flat.zig and js_codegen run the payload once at export time and emit the captured command stream. A payload with more than one `(frame …)` reaches the separate `frame.structure.multi` row, which the static writers refuse before capture.",
        .forms = &.{"frame"},
        .opcodes = &.{ "define_frame", "end_frame", "define_pass", "end_pass_def", "exec_pass", "exec_pass_once" },
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "frame.structure.single",
    },
    .{
        .id = "pass.blend",
        .summary = "Set the render-pass blend constant.",
        .forms = &.{},
        .opcodes = &.{"set_blend_constant"},
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses set_blend_constant", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.blend",
    },
    .{
        .id = "pass.compute",
        .summary = "Compute-pass boundaries and direct dispatch.",
        .forms = &.{ "compute-pass", "dispatch" },
        .opcodes = &.{ "begin_compute_pass", "dispatch" },
        .plugins = &.{"compute"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.compute",
    },
    .{
        .id = "pass.dispatch-indirect",
        .summary = "Dispatch workgroups indirect from a buffer.",
        .forms = &.{"dispatch-indirect"},
        .opcodes = &.{"dispatch_indirect"},
        .plugins = &.{"compute"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses dispatch_indirect", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.dispatch-indirect",
    },
    .{
        .id = "pass.draw",
        .summary = "Direct draw commands inside a render pass.",
        .forms = &.{ "draw", "draw-indexed" },
        .opcodes = &.{ "draw", "draw_indexed" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.draw",
    },
    .{
        .id = "pass.draw-indirect",
        .summary = "Indirect draw commands read from a buffer.",
        .forms = &.{ "draw-indirect", "draw-indexed-indirect" },
        .opcodes = &.{ "draw_indirect", "draw_indexed_indirect" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses the indirect draw opcodes", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.draw-indirect",
    },
    .{
        .id = "pass.index-buffer",
        .summary = "Bind the index buffer for indexed draws.",
        .forms = &.{},
        .opcodes = &.{"set_index_buffer"},
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses set_index_buffer (pNGf has no decoder arm)", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.index-buffer",
    },
    .{
        .id = "pass.pipeline",
        .summary = "Bind the current pipeline and bind groups inside a pass.",
        .forms = &.{},
        .opcodes = &.{ "set_pipeline", "set_bind_group" },
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.pipeline",
    },
    .{
        .id = "pass.query",
        .summary = "Occlusion-query and timestamp state written around a pass.",
        .forms = &.{ "timestamp-writes", "occlusion-query" },
        .opcodes = &.{ "set_pass_timestamp_writes", "set_pass_occlusion_query_set", "begin_occlusion_query", "end_occlusion_query" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .unsupported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses the query/timestamp state ops", "js_codegen refuses the query/timestamp state ops", "", "", "", "the wgpu backend stubs query and timestamp writes", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.query",
    },
    .{
        .id = "pass.render",
        .summary = "Begin and end a render pass with its colour and depth attachments.",
        .forms = &.{ "render-pass", "color-attachment", "depth-stencil-attachment" },
        .opcodes = &.{ "begin_render_pass", "end_pass" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.render",
    },
    .{
        .id = "pass.render-extended",
        .summary = "MRT and explicit-view render-pass selection. The pool-selection opcodes are their own row (`pass.render-pool`) because the dispatcher resolves them to plain calls before either writer captures them.",
        .forms = &.{},
        .opcodes = &.{ "begin_render_pass_mrt", "begin_render_pass_views" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses begin_render_pass_mrt and begin_render_pass_views (pNGf has no decoder arms for them)", "js_codegen refuses begin_render_pass_mrt and begin_render_pass_views", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.render-extended",
    },
    .{
        .id = "pass.render-pool",
        .summary = "Ping-pong pool selection for render targets and pool bind operations. The selected id is `base + (frame_counter + offset) % pool_size` (src/executor/dispatcher/pool.zig:39-63), so the semantics need the frame loop. The general runtime resolves every pool opcode to the plain call it selects and executes frame after frame. Both static writers run the whole payload once through `Dispatcher.execute_all` at export time (src/cli/flat.zig:139, src/cli/js_codegen.zig's capture), so their command stream records all frames back to back — but the capture cannot select a pool member at run time, and both replay the same recorded commands on every frame. Marked unsupported there rather than entrenching the default arm; `src/cli/render.zig` refuses the payload before capture.",
        .forms = &.{},
        .opcodes = &.{ "begin_render_pass_pool", "set_vertex_buffer_pool", "set_bind_group_pool" },
        // The pool opcodes are dispatched before any plugin handler (they
        // resolve to core begin_render_pass/set_* calls), so pluginForOpcode
        // answers null — the row is core, not render.
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "pool selection depends on frame_counter (src/executor/dispatcher/pool.zig:39-63); flat.zig's capture runs every frame back to back but pNGf has no pool selection at run time, so the capture cannot select a pool member — the pre-capture scan refuses the payload", "pool selection depends on frame_counter (src/executor/dispatcher/pool.zig:39-63); js_codegen.zig's capture runs every frame back to back but the single-file page has no pool selection at run time, so the capture cannot select a pool member — the pre-capture scan refuses the payload", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.render-pool",
    },
    .{
        .id = "pass.render-state",
        .summary = "Viewport, scissor, stencil reference and pre-pass depth/stencil state.",
        .forms = &.{},
        .opcodes = &.{ "set_viewport", "set_scissor_rect", "set_stencil_reference", "set_pass_depth_stencil_ops", "set_pass_clear_values" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses the viewport/scissor/stencil and depth-stencil state ops", "js_codegen refuses the viewport/scissor/stencil and depth-stencil state ops", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.render-state",
    },
    .{
        .id = "pass.vertex-buffer",
        .summary = "Bind a vertex buffer inside a render pass.",
        .forms = &.{},
        .opcodes = &.{"set_vertex_buffer"},
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "pass.vertex-buffer",
    },
    .{
        .id = "query.lifecycle",
        .summary = "Create a query set and resolve its results into a buffer.",
        .forms = &.{ "query-set", "resolve-query-set" },
        .opcodes = &.{ "create_query_set", "resolve_query_set" },
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .unsupported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_query_set and resolve_query_set", "js_codegen refuses query sets and resolve_query_set", "", "", "", "the wgpu backend stubs query sets and resolve_query_set", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "query.lifecycle",
    },
    .{
        .id = "queue.copy-buffer",
        .summary = "Copy bytes between buffers on the queue.",
        .forms = &.{"copy-buffer-to-buffer"},
        .opcodes = &.{"copy_buffer_to_buffer"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses copy_buffer_to_buffer", "js_codegen refuses copy_buffer_to_buffer", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.copy-buffer",
    },
    .{
        .id = "queue.copy-texture",
        .summary = "Copy texels between textures and between buffers and textures.",
        .forms = &.{ "copy-texture-to-texture", "copy-buffer-to-texture", "copy-texture-to-buffer", "source", "destination", "storage-texture" },
        .opcodes = &.{ "copy_texture_to_texture", "copy_buffer_to_texture", "copy_texture_to_buffer", "copy_texture_subresource" },
        .plugins = &.{"texture"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses the texture copy opcodes", "js_codegen refuses the texture copy opcodes", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.copy-texture",
    },
    .{
        .id = "queue.runtime-uniforms.frame-indexes",
        .summary = "The 20-byte `pngine-frame-inputs` time window: the 16-byte time/canvas block plus a u32 frame index, carried by the same `write_time_uniform` opcode as `queue.runtime-uniforms.time` (so this row owns no separate opcode). The minimal player writes a fixed 16-byte block and ignores the declared size, so the frame index would silently read 0; flat.zig refuses the export while every other surface stages the 20-byte window.",
        .forms = &.{},
        .opcodes = &.{},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses a write_time_uniform whose size is 20: the minimal player writes a fixed 16-byte block, so the frame index would silently read 0", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.runtime-uniforms.frame-indexes",
    },
    .{
        .id = "queue.runtime-uniforms.time",
        .summary = "Per-frame runtime uniform writes whose size every surface fixes: the 12/16-byte time/canvas block (`write_time_uniform`) and the pointer/input block (`write_pointer_uniform`). The mini player stages the fixed 16-byte time block and writes it whole, which is why the 20-byte `pngine-frame-inputs` form is the separate row `queue.runtime-uniforms.frame-indexes`. On native, write_pointer_uniform writes the at-rest zero block rather than the live pointer values (src/executor/wgpu_native_gpu.zig:4222-4231).",
        .forms = &.{},
        .opcodes = &.{ "write_time_uniform", "write_pointer_uniform" },
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.runtime-uniforms.time",
    },
    .{
        .id = "queue.submit",
        .summary = "Submit the recorded command buffer.",
        .forms = &.{},
        .opcodes = &.{"submit"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.submit",
    },
    .{
        .id = "queue.write-buffer",
        .summary = "Write bytes into a buffer on the queue.",
        .forms = &.{"write-buffer"},
        .opcodes = &.{"write_buffer"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses write_buffer (mini has only the fixed runtime time block)", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.write-buffer",
    },
    .{
        .id = "queue.write-texture",
        .summary = "Upload raw texels into a texture on the queue with an explicit `:size`, which becomes the copy extent verbatim. The omitted-`:size` / dynamic-extent form is the separate row `queue.write-texture-dynamic-extent`; mini refuses both because pNGf has no texture runtime.",
        .forms = &.{"write-texture"},
        .opcodes = &.{"write_texture"},
        .plugins = &.{"texture"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses write_texture", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.write-texture",
    },
    .{
        .id = "queue.write-texture-dynamic-extent",
        .summary = "A `write_texture` with no explicit `:size`: the copy extent is the remaining physical extent at the origin, known only while the page executes. The single-file HTML codegen cannot name that extent statically for a texture whose descriptor it cannot find (`src/cli/js_codegen.zig`'s `resolveCopyExtent` refuses it); mini refuses every `write_texture`, so it refuses this form too. The row is a sub-class of the same opcode as `queue.write-texture`, not a second opcode.",
        .forms = &.{},
        .opcodes = &.{},
        .plugins = &.{"texture"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses write_texture (pNGf has no texture runtime), so the dynamic-extent form is refused with it", "js_codegen refuses a write_texture whose copy extent is only known at execution (the static page cannot name it)", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "queue.write-texture-dynamic-extent",
    },
    .{
        .id = "resource.bind-group",
        .summary = "Create a bind group.",
        .forms = &.{"bind-group"},
        .opcodes = &.{"create_bind_group"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.bind-group",
    },
    .{
        .id = "resource.bind-group-layout",
        .summary = "Create an explicit bind-group layout.",
        .forms = &.{"bind-group-layout"},
        .opcodes = &.{"create_bind_group_layout"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_bind_group_layout", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.bind-group-layout",
    },
    .{
        .id = "resource.buffer",
        .summary = "Create a GPU buffer.",
        .forms = &.{"buffer"},
        .opcodes = &.{"create_buffer"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.buffer",
    },
    .{
        .id = "resource.compute-pipeline",
        .summary = "Create a compute pipeline.",
        .forms = &.{ "compute-pipeline", "compute" },
        .opcodes = &.{"create_compute_pipeline"},
        .plugins = &.{"compute"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.compute-pipeline",
    },
    .{
        .id = "resource.image",
        .summary = "Decode an image bitmap and copy it into a texture.",
        .forms = &.{ "image-bitmap", "copy-external-image-to-texture" },
        .opcodes = &.{ "create_image_bitmap", "copy_external_image_to_texture" },
        .plugins = &.{"texture"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .unsupported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses image bitmaps and external-image copies", "js_codegen refuses create_image_bitmap and copy_external_image_to_texture", "", "", "", "the wgpu backend stubs image decode and external-image copies", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.image",
    },
    .{
        .id = "resource.pipeline-layout",
        .summary = "Create an explicit pipeline layout.",
        .forms = &.{"pipeline-layout"},
        .opcodes = &.{"create_pipeline_layout"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_pipeline_layout", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.pipeline-layout",
    },
    .{
        .id = "resource.render-bundle",
        .summary = "Create and execute pre-recorded render bundles.",
        .forms = &.{"render-bundle"},
        .opcodes = &.{ "create_render_bundle", "execute_bundles" },
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .unsupported, .supported, .supported, .supported, .unsupported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_render_bundle and execute_bundles", "js_codegen refuses create_render_bundle and execute_bundles", "", "", "", "the wgpu backend stubs render bundles", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.render-bundle",
    },
    .{
        .id = "resource.render-pipeline",
        .summary = "Create a render pipeline from its vertex, fragment, primitive and attachment state. On native, an unrecognised blend-factor name falls back to `one` after a stub.note (src/executor/wgpu_native_gpu.zig:2154-2159).",
        .forms = &.{ "render-pipeline", "vertex", "fragment", "color-target", "blend", "color", "alpha", "primitive", "depth-stencil", "stencil-front", "stencil-back", "multisample", "vertex-buffer", "attribute" },
        .opcodes = &.{"create_render_pipeline"},
        .plugins = &.{"render"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.render-pipeline",
    },
    .{
        .id = "resource.sampler",
        .summary = "Create a sampler.",
        .forms = &.{"sampler"},
        .opcodes = &.{"create_sampler"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_sampler (pNGf has no decoder arm)", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.sampler",
    },
    .{
        .id = "resource.shader",
        .summary = "Create a shader module from WGSL.",
        .forms = &.{"shader-module"},
        .opcodes = &.{"create_shader_module"},
        .plugins = &.{"core"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.shader",
    },
    .{
        .id = "resource.texture",
        .summary = "Create a GPU texture and explicit texture views. On native, a texture-format byte the vendored wgpu-native header does not know falls back to bgra8unorm after a stub.note (src/executor/wgpu_native_gpu.zig:1507-1516).",
        .forms = &.{ "texture", "texture-view" },
        .opcodes = &.{ "create_texture", "create_texture_view" },
        .plugins = &.{"texture"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .supported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses create_texture and create_texture_view (pNGf has no decoder arms)", "", "", "", "", "", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "resource.texture",
    },
    .{
        .id = "wasm.calls",
        .summary = "Nested WASM modules: initialise, call, and write a call result into a buffer.",
        .forms = &.{"wasm-call"},
        .opcodes = &.{ "init_wasm_module", "call_wasm_func", "write_buffer_from_wasm" },
        .plugins = &.{"wasm"},
        .abi_requirements = &.{},
        .surfaces = .{ .supported, .supported, .supported, .unsupported, .supported, .supported, .supported, .supported, .unsupported, .unsupported },
        .reason_by_surface = .{ "", "", "", "flat.zig refuses the WASM opcodes (mini embeds no WASM)", "", "", "", "", "the wgpu backend stubs the WASM opcodes", "no headless renderer exists: Node load/draw/readTexture reject with PngineCapabilityError / headless-backend-unavailable" },
        .documentation_anchor = "wasm.calls",
    },
};

/// Row indices the CLI attributes payload facts to.
///
/// Compile-time lookups by id: renaming or removing one of these rows is a
/// compile error here, not a `validate --json`/`--verbose` attribution that
/// silently points at no row.
pub const device_limits_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "device.limits")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'device.limits'");
};

pub const resource_shader_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "resource.shader")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'resource.shader'");
};

/// `flat.zig`'s `pngine-frame-inputs` arm refuses the 20-byte form, which is
/// the `queue.runtime-uniforms.frame-indexes` row, not the fixed-size `.time`
/// row that owns the `write_time_uniform` opcode.
pub const runtime_uniforms_frame_indexes_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "queue.runtime-uniforms.frame-indexes")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'queue.runtime-uniforms.frame-indexes'");
};

/// `js_codegen.zig`'s `resolveCopyExtent` refuses the omitted-`:size` form,
/// whose requirement is this sub-class row rather than the explicit-size
/// `queue.write-texture` row that owns the opcode.
pub const write_texture_dynamic_extent_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "queue.write-texture-dynamic-extent")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'queue.write-texture-dynamic-extent'");
};

/// A payload that declares more than one `(frame …)` reaches this row by the
/// selection fact `frame_structure_multi`; the frame opcodes stay on
/// `frame.structure.single`. The static writers' capture runs every frame but
/// cannot select one at run time, so the fact is what lets
/// `validate`/`inspect` reach the refused multi row.
pub const frame_structure_multi_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "frame.structure.multi")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'frame.structure.multi'");
};

/// The guard refusal (`render.zig`'s `payloadHasGuards` pre-check) runs before
/// either writer builds a `Diag`, so its message names this row's id directly.
pub const frame_controls_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "frame.controls")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'frame.controls'");
};

/// The static-writer pre-capture scan (`render.zig`'s
/// `staticCaptureRefusal`) refuses a payload that reaches a pool opcode: the
/// capture cannot select a pool member at run time.
pub const pass_render_pool_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "pass.render-pool")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'pass.render-pool'");
};

/// `flat.zig`'s tagged-bind-group-layout arm refuses a `create_bind_group`
/// whose `layout_id` names an explicit `(bind-group-layout …)`. The refused
/// capability is that layout row, not `resource.bind-group`, so the arm names
/// it directly.
pub const resource_bind_group_layout_index: usize = blk: {
    for (REQUIREMENTS, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, "resource.bind-group-layout")) break :blk i;
    }
    @compileError("capabilities: no requirement row named 'resource.bind-group-layout'");
};

pub const AUTHORING_ONLY = [_]AuthoringOnly{
    .{ .form = "bytes", .reason = "Verbatim data source for a (data …); the consuming row is resource.buffer or queue.write-texture, never an opcode of its own." },
    .{ .form = "canvas", .reason = "Canvas alpha configuration carried in the PNGB header flag; no opcode and no requirement row." },
    .{ .form = "case", .reason = "One arm of (select …); pngine/select-v1 lowers it to a guarded step-group classified by frame.controls." },
    .{ .form = "constant", .reason = "Specialises a WGSL override on a stage or pass; it changes shader text, not an opcode, so it is classified by resource.render-pipeline (vertex/fragment stages) or resource.compute-pipeline (compute stage)." },
    .{ .form = "cube", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "cylinder", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "data", .reason = "Data-section entry; the form that references it (resource.buffer, queue.write-texture, resource.image) names the opcode." },
    .{ .form = "define", .reason = "Compile-time named value; no opcode and no requirement row." },
    .{ .form = "dragon", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "draw-graph", .reason = "Container sugar lowered by pngine/draw-v1 into forms classified by resource.render-pipeline, pass.render, pass.draw and frame.structure.single." },
    .{ .form = "entry", .reason = "Slot-local descriptor of a bind-group layout or bind group; resource.bind-group-layout or resource.bind-group emits the opcode." },
    .{ .form = "geometry", .reason = "Child of (draw-graph …) consumed by pngine/draw-v1; its draws are classified by pass.draw and pass.draw-indirect." },
    .{ .form = "import", .reason = "Composed before validation; the imported document's own forms classify its requirements." },
    .{ .form = "in", .reason = "Child of a (draw-graph …) geometry; pngine/draw-v1 lowers it into forms classified by pass.render and pass.draw." },
    .{ .form = "init", .reason = "Sugar lowered by pngine/init-v1 into forms classified by resource.compute-pipeline, resource.bind-group and pass.compute." },
    .{ .form = "mip-chain", .reason = "Sugar lowered by pngine/mips-v1 into forms classified by pass.render-extended (a view-selected begin_render_pass_views, hooks.zig:3783-3805; Emitter.zig:8173-8199), pass.draw (hooks.zig:3808-3814), resource.texture (the level views, hooks.zig:3657-3658), resource.sampler (hooks.zig:3663), resource.render-pipeline (hooks.zig:3754), resource.shader, resource.bind-group and frame.controls." },
    .{ .form = "pass", .reason = "Child of (pass-graph …) consumed by pngine/pass-v1. A fragment pass lowers to forms classified by resource.buffer (its uniform and pointer buffers), queue.runtime-uniforms.time and queue.runtime-uniforms.frame-indexes (their per-frame writes), resource.sampler, resource.shader, resource.texture, resource.bind-group, resource.render-pipeline, pass.render and pass.draw; a compute pass to resource.buffer, queue.runtime-uniforms.time and queue.runtime-uniforms.frame-indexes, resource.compute-pipeline, resource.bind-group and pass.compute; guards are frame.controls. A `:feedback true` pass reaches pass.render-pool through begin_render_pass_pool, and a `:file […]` pass reaches wasm.calls through its WASM data buffer (hooks.zig:231-235)." },
    .{ .form = "pass-graph", .reason = "Container sugar lowered by pngine/pass-v1 into resource.buffer (uniform, pointer and `:file` data buffers), queue.runtime-uniforms.time and queue.runtime-uniforms.frame-indexes (their per-frame writes), resource.sampler, resource.shader, resource.texture, resource.bind-group, resource.render-pipeline, resource.compute-pipeline, pass.render, pass.compute, pass.draw, frame.controls and frame.structure.single; a `:feedback true` pass reaches pass.render-pool through begin_render_pass_pool and a `:file […]` pass reaches wasm.calls through its WASM data buffer (hooks.zig:231-235)." },
    .{ .form = "plane", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "queue", .reason = "Container for queue ops; each positional child is classified by queue.write-buffer, queue.write-texture, queue.copy-buffer, queue.copy-texture, query.lifecycle or frame.controls." },
    .{ .form = "select", .reason = "Sugar lowered by pngine/select-v1 into guarded step-groups classified by frame.controls." },
    .{ .form = "sphere", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "stage", .reason = "Child of (draw-graph …) consumed by pngine/draw-v1; its output is classified by resource.render-pipeline, pass.render and pass.draw." },
    .{ .form = "teapot", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "torus", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "truncated-cone", .reason = "Procedural geometry lowered into a data section consumed by resource.buffer; no opcode." },
    .{ .form = "wasm-data", .reason = "Static WASM data generator for a (data …); the bytes are consumed through resource.buffer or wasm.calls, no opcode of its own." },
    .{ .form = "wgsl", .reason = "WGSL fragment text assembled into a shader module; resource.shader emits the opcode." },
};

pub const NOT_EMITTED = [_]NotEmitted{
    .{ .name = "nop", .reason = "opcodes.zig line 18 invariant: Opcode 0x00 is reserved (invalid/nop); no emitter path writes it." },
    .{ .name = "create_shader_concat", .reason = "opcodes.zig lines 57-61: never emitted by the SJON frontend and the dispatcher errors on it by design." },
    .{ .name = "select_from_pool", .reason = "opcodes.zig lines 327-332: never emitted by the SJON frontend and the dispatcher errors on it by design; pool selection is inlined into the 0x41-0x43 opcodes." },
    .{ .name = "write_uniform", .reason = "opcodes.zig lines 177-187: RESERVED-INERT (C4); no SJON emission; the shipping browser executor decodes and SKIPS it." },
    .{ .name = "write_audio_data", .reason = "opcodes.zig lines 227-236: RESERVED-INERT (C4); no frontend path emits it and the shipping browser executor decodes and SKIPS it." },
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn isLowerAscii(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isDigitAscii(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// `/^[a-z][a-z0-9]*(\.[a-z0-9-]+)+$/`
fn validRequirementId(id: []const u8) bool {
    if (id.len == 0 or !isLowerAscii(id[0])) return false;
    var i: usize = 1;
    while (i < id.len and (isLowerAscii(id[i]) or isDigitAscii(id[i]))) : (i += 1) {}
    if (i == id.len or id[i] != '.') return false;
    var segments: usize = 0;
    while (i < id.len) {
        if (id[i] != '.') return false;
        i += 1;
        const start = i;
        while (i < id.len and id[i] != '.') : (i += 1) {
            const c = id[i];
            if (!(isLowerAscii(c) or isDigitAscii(c) or c == '-')) return false;
        }
        if (i == start) return false;
        segments += 1;
    }
    return segments >= 1;
}

fn countOpcodeInRows(name: []const u8) usize {
    var count: usize = 0;
    for (REQUIREMENTS) |row| {
        for (row.opcodes) |op| {
            if (std.mem.eql(u8, op, name)) count += 1;
        }
    }
    return count;
}

fn countNotEmitted(name: []const u8) usize {
    var count: usize = 0;
    for (NOT_EMITTED) |entry| {
        if (std.mem.eql(u8, entry.name, name)) count += 1;
    }
    return count;
}

/// `pluginForOpcode`'s answer for an opcode named in the registry, or null
/// when the opcode is ungated (a `core` requirement). Unknown names return
/// null too; the enum-membership test above owns that error.
fn pluginNameForOpcode(name: []const u8) ?[]const u8 {
    inline for (@typeInfo(opcodes.OpCode).@"enum".field_names, @typeInfo(opcodes.OpCode).@"enum".field_values) |field_name, field_value| {
        if (std.mem.eql(u8, field_name, name)) {
            return if (opcodes.pluginForOpcode(@fromBackingInt(@intCast(field_value)))) |plugin| @tagName(plugin) else null;
        }
    }
    return null;
}
