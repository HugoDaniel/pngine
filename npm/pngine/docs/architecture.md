# PNGine Architecture

A reference to the machinery: compiler, bytecode, executor and runtime.
Assumes a working knowledge of WebGPU and WASM.

---

## Summary

PNGine is a **WebGPU bytecode engine** that compiles SJON source (`.sjon`,
schema-driven S-expressions) into compact bytecode (PNGB) embedded in PNG
files. The key architectural insight is the separation of concerns:

- **Heavy Compiler (Zig)**: Runs once at build time, unlimited complexity
- **Minimal Payload (PNGB)**: Declarative bytecode + data, size-constrained
- **Tiny Executor (WASM)**: Interprets bytecode, emits GPU commands. Every
  variant, its raw and gzip bytes, and its build-enforced cap are in the
  executor table under [File Size Reference](#file-size-reference); the caps
  are measured, not aspirational.
- **Platform Viewer**: Executes GPU commands on a real WebGPU implementation —
  the browser, or wgpu-native/Metal for the CLI's `--frame`

```
                    COMPILE TIME                    RUNTIME
                        │                              │
     .sjon source ──► Compiler ──► PNG ──► Executor ──► GPU
       (SJON)          (Zig)     (PNGB)    (WASM)    (WebGPU)
                        │           │          │          │
                    Heavy work   Stored    Tiny work   Platform
                    (once)       (small)   (per-frame)  native
```

**Scope note**: this document describes the *engine* — the four boxes above.
The browser editor (pstudio) is a separate project that consumes this engine
from the npm registry like any other user. Nothing in `src/` or `build.zig`
builds against it, but the engine carries **downstream-coupling notes** where
a change here would break it — see the `UniformType` comment in
`src/bytecode/uniform_table.zig`. No build edge crosses the repo boundary, so
those comments are the only warning you get. Honour them.

---

## Core Concepts

### 1. The Payload (PNGB)

The **payload** is the compiled output embedded in a PNG file. It contains
everything needed to render except the executor and GPU driver.

**Key Properties:**
- **Declarative**: Describes WHAT to create, not HOW (no executable CPU code)
- **Self-contained**: All shaders, vertex data, textures embedded inline
- **Size-constrained**: Target <50KB for practical distribution
- **Platform-agnostic**: Same payload runs on any WebGPU-capable platform

**No value the GPU produces decides what a frame does.** This is the
engine-side twin of the payload's declarative property, and it is a contract,
not a state of affairs: the payload commits to carrying no executable CPU
code, and the engine commits to a schedule no GPU result steers. The schedule
of a loaded payload (the passes, copies and dispatches a frame executes) is a
function of the document, the frame counter, the frame's time, and the
host-set controls the document declares, never of rendered or computed
results. Data flows CPU to GPU through uniforms and host buffer writes; the
look changes through those, and the schedule does not. The frame's time and
host-set controls are the **versioned change** this paragraph promised
(frame-program milestone 1, 2026-11-12): a guarded `(step-group …)` branches
on `time` or on a `(control …)` value the host wrote before the frame, and
nothing in that value comes from the GPU. Two carve-outs are part
of the statement, not exceptions to it. GPU-to-GPU copies and query resolve
are steps inside the schedule and stay legal: they move values between GPU
resources, and nothing reads them back mid-frame to choose the next step.
GPU-to-CPU readback lives at the edges and answers to the host, never to the
schedule: the browser executor maps a copy's `map-read` target after submit
and hands the values through the host's query callback
(`npm/pngine/src/gpu-queue-commands.js`), and the native renderer maps one
buffer to write each `--frame` PNG (`src/executor/wgpu_native_gpu.zig`). A
`map-read` buffer is a buffer the host may map; nothing in the engine maps it
into a scheduling decision, and nothing will without an explicit amendment of
this paragraph, shipped as a versioned change and announced here.

**Structure (v0 format, 40-byte header):**
```
┌─────────────────────────────────────────────────────────────────┐
│ Header (40 bytes)                                               │
│   magic: "PNGB" (4 bytes)                                       │
│   version: u16 (0)                                              │
│   flags: u16 (has_embedded_executor, has_animation_table)       │
│   plugins: u8 (PluginSet bitfield)                              │
│   reserved: [3]u8                                               │
│   executor_offset: u32                                          │
│   executor_length: u32                                          │
│   string_table_offset: u32                                      │
│   data_section_offset: u32                                      │
│   wgsl_table_offset: u32                                        │
│   uniform_table_offset: u32                                     │
│   animation_table_offset: u32                                   │
├─────────────────────────────────────────────────────────────────┤
│ Executor WASM (if embedded)                                     │
├─────────────────────────────────────────────────────────────────┤
│ Bytecode Section                                                │
│   - Resource creation opcodes (CREATE_BUFFER, CREATE_SHADER)    │
│   - Frame definitions (DEFINE_FRAME, EXEC_PASS)                 │
│   - Pass definitions (BEGIN_RENDER_PASS, DRAW, END_PASS)        │
├─────────────────────────────────────────────────────────────────┤
│ String Table                                                    │
│   - Interned strings (entry point names, frame names)           │
├─────────────────────────────────────────────────────────────────┤
│ Data Section                                                    │
│   - WGSL shader code (as raw strings)                           │
│   - Vertex data (float arrays)                                  │
│   - Descriptors (JSON or binary TLV — see below)                │
│   - Embedded WASM modules (data-generator WASM)                 │
├─────────────────────────────────────────────────────────────────┤
│ WGSL Table                                                      │
│   - Maps wgsl_id → data_id + dependency list                    │
├─────────────────────────────────────────────────────────────────┤
│ Uniform Table                                                   │
│   - Runtime-settable uniform bindings                           │
├─────────────────────────────────────────────────────────────────┤
│ Animation Table                                                 │
│   - Scene definitions, timeline, durations                      │
└─────────────────────────────────────────────────────────────────┘
```

### Descriptor encoding: JSON or binary

Two encodings live side by side in the data section. Which one a descriptor
uses is decided by the **shape of its WebGPU dictionary**, and both choices are
frozen per opcode by [abi.md](abi.md) §6.1–6.5:

| Shape | Encoding | Descriptors |
|-------|----------|-------------|
| Flat — fixed, shallow scalars and enums | binary TLV (`descriptor_encoder.zig`) | texture, sampler, texture view, bind-group entries, **compute** pipeline, render bundle |
| Nested — arrays of dictionaries of optional dictionaries | JSON (hand-built in `Emitter.zig`, `JSON.parse`d by gpu.js) | **render** pipeline, bind-group **layout**, pipeline layout |

A flat `[tag][field][value]` table encodes the first group exactly and
compactly, and those are the numerous ones. It cannot express the second group
without a bespoke nested sub-schema per descriptor — and gpu.js passes most of
the parsed object to WebGPU verbatim, so there the JSON *is* the descriptor.

This is why a bind group is binary while its layout is JSON: a bind-group entry
is a fixed `[binding][type][id]` row, a layout entry is a dictionary with four
mutually-exclusive optional sub-dictionaries. Same reason a compute pipeline is
binary while a render pipeline is JSON.

Because the split is part of the frozen v1 executor↔JS ABI, moving a descriptor
from one encoding to the other is an ABI break, not a refactor. Extend
additively: a new TLV field ID, or a new JSON key.


**Source files:**
- `src/bytecode/format.zig` - Header and serialization (~1,400 lines)
- `src/bytecode/opcodes.zig` - PNGB opcode definitions
- `src/bytecode/data_section.zig` - Data blob storage
- `src/bytecode/string_table.zig` - Interned strings
- `src/png/embed.zig` - Embed bytecode as pNGb chunk

### 2. The Executor

The **executor** is a WASM module that interprets PNGB bytecode and emits GPU
commands. There are two delivery mechanisms:

**Delivery Options:**
| Method | When Used | Location | Notes |
|--------|-----------|----------|-------|
| **In payload** | CLI default | Inside PNGB bytecode | Self-contained PNG; JS loader auto-detects it |
| **Shared** | `--no-executor` builds | External `pngine.wasm` file | Fallback for PNGs without an embedded executor |

**Key Properties:**
- **Statically allocated**: No malloc after init (WASM linear memory); the
  standard build's input capacities are 2 MiB head / 4 MiB data / 64 KiB
  commands (micro: 16/32/8 KiB). Initial memory is 114 pages (~7.125 MiB) per
  standard instance — +5.25 MiB versus the old 256/512 KiB pair, including
  tiny payloads and iOS. Commands stay 64 KiB in both builds.
- **Plugin-based**: Only includes needed features
- **Command buffer output**: Platform-agnostic GPU command format

**Executor Interface (WASM exports):**
```zig
/// Initialize executor with bytecode. Emits resource creation commands.
export fn init() void;

/// Render a frame. Emits per-frame draw commands.
export fn frame(time: f32, width: u32, height: u32) void;

/// Get pointer to command buffer output.
export fn getCommandPtr() [*]const u8;

/// Get command buffer length.
export fn getCommandLen() u32;
```

**Source files:**
- `src/wasm_entry.zig` - WASM entry points
- `src/executor/dispatcher.zig` - Bytecode interpretation (+ `dispatcher/` handlers)
- `src/executor/command_buffer.zig` - Command buffer format

### 3. The Plugin Architecture

Executors are tailored per-payload based on DSL analysis. Only needed code is
included, reducing WASM size.

**Plugins:**
| Plugin | When Included | Features |
|--------|---------------|----------|
| `core` | Always | Bytecode parsing, buffer creation, command emission |
| `render` | `(render-pipeline …)`, `(render-pass …)` | Render pipelines, draw commands |
| `compute` | `(compute-pipeline …)`, `(compute-pass …)` | Compute pipelines, dispatch |
| `wasm` | WASM data buffers (`(data … (wasm-data …))`, `(wasm-call …)`, `(pass … :file …)`) | Nested WASM execution |
| `animation` | Animation/scene forms | Scene timeline, transitions |
| `texture` | `(texture …)` with external source | Image/video texture loading |

**PluginSet bitfield (1 byte):**
```zig
pub const PluginSet = packed struct(u8) {
    core: bool = true,       // bit 0 - always true
    render: bool = false,    // bit 1
    compute: bool = false,   // bit 2
    wasm: bool = false,      // bit 3
    animation: bool = false, // bit 4
    texture: bool = false,   // bit 5
    reserved: u2 = 0,        // bits 6-7
};
```

**Source files:**
- `src/types/plugins.zig` - PluginSet definition
- `src/executor/plugins/*.zig` - Plugin implementations

### 4. The Heavy Compiler

The **compiler** transforms SJON source into PNGB bytecode. PNGine is a *SJON
host*: the sibling SJON package owns syntax, validation, cross-reference
resolution, expressions, and sugar lowering; PNGine owns the WebGPU schema
(`schema/pngine.sjon`), the `pngine/*` lowering hooks, and PNGB emission. It
runs once at build time with unlimited complexity:

**Compilation Pipeline:**
```
.sjon source
    │
    ▼ SJON parse (SJON package)
   forest of forms
    │
    ▼ Validate against schema/pngine.sjon
   resolved cross-refs + diagnostics
    │
    ▼ Lowering hooks (hooks.zig: pngine/init-v1, pngine/pass-v1, pngine/select-v1, pngine/mips-v1; draw_graph.zig: pngine/draw-v1)
   sugar expanded into ordinary forms
    │
    ▼ Document import (document_import.zig)
   (import :file …) compiles the base with this document's rebindings
    │
    ▼ Assemble WGSL (fragments.zig)
   each root's (wgsl …) imports, in dependency order, then its own text
    │
    ▼ Emitter walk (Emitter.zig)
   PNGB bytecode
    │
    ▼ PNG embed (embed.zig)
   PNG with pNGb chunk
```

**Compiler Responsibilities:**
- Validate forms against the WebGPU schema (required keys, enums, bounds)
- Resolve bare-identifier cross-references document-wide
- Assemble each shader module from its `(wgsl …)` fragments. A fragment is
  never a GPU object and is never validated, minified or shipped alone: what
  reaches wgslender and the payload is one assembled text per root, which is
  why minification renames consistently across fragment boundaries and dead
  code elimination drops what a root does not reach
- Read the files a `:file` key names, through one resolver (`file_resolver.zig`)
  that the CLI backs with the filesystem and the browser with a host-supplied
  table
- Evaluate bounded expressions (`(* NUM 4 4)`, `(ceil (/ NUM 64))`)
- Generate vertex data from shape generators (`(cube …)`, `(plane …)`, `(teapot …)`)
- Determine required plugins
- Embed executor WASM (default; opt out with `--no-executor`)
- Compress payload with DEFLATE

**Compiler I/O and its policy.** In the browser build the source is written
through `allocSource(len)`: one exact-size allocation plus the parser's zero
sentinel, selected for one export call and released on every return path. The
legacy `getSourcePtr`/`setSourceLen` pair still addresses the static 256 KiB
`source_buffer` for old hosts, and either legacy entry abandons a pending
dynamic source. A successful `compile`, `compileToPng` or `minifyWgsl` adopts
exactly one owned result — raw PNGB, final PNG, or minified WGSL — which stays
readable until the next of those exports or until the WASM instance is
destroyed; there is no teardown export, and the JS wrapper copies the bytes
immediately. Source, raw PNGB, final PNG and minified WGSL share the 16 MiB
`COMPILER_IO_MAX` policy: an over-limit source is refused before allocation,
and an over-limit result is freed and refused before adoption, both with a
named `compiler-source-limit` / `compiler-output-limit` message. The browser
compiler's linear memory grows by design; the executor's no-grow rule does not
apply to it.

**Source files:**
- `src/dsl_sjon/Compiler.zig` - High-level compile() interface (validate + lower → walk → PNGB)
- `src/dsl_sjon/Emitter.zig` - Walks the validated/lowered forest, emits bytecode
- `src/dsl_sjon/values.zig` - Typed readers over the SJON tree + expression eval
- `src/dsl_sjon/hooks.zig` - the lowering registry: `pngine/init-v1` +
  `pngine/pass-v1` + `pngine/select-v1` + `pngine/mips-v1`, and the registration
  of `pngine/draw-v1`
- `src/dsl_sjon/draw_graph.zig` - `pngine/draw-v1`: the `(draw-graph …)` stage
  x geometry cross product, one pipeline and one render pass per pair
- `src/dsl_sjon/document_import.zig` - `(import :file …)`: a document compiled
  as another document plus a rebinding of its `(define …)`/`(wgsl …)` forms
- `src/dsl_sjon/fragments.zig` - the `(wgsl …)` table, the assembler, the line
  table that maps an assembled line back to the form that wrote it
- `src/dsl_sjon/file_resolver.zig` - the one read seam behind every `:file`
- `src/dsl_sjon/uniforms.zig` - Uniform-table construction
- `src/dsl_sjon/shapes.zig` - Compile-time shape generators
- `schema/pngine.sjon` - The WebGPU schema (single source of truth)

### 5. Minimal Viewer Runtimes

**Viewers** execute command buffers on native GPU APIs. They need minimal code
because the executor handles interpretation.

**Browser Viewer (npm/pngine):**
```
PNG file ─► init.js ─► extract.js ─► worker.js ─► gpu.js ─► WebGPU
              │            │             │           │
           Spawn       Extract       Run WASM    Execute
           worker      pNGb chunk    per-frame   commands
              │
              └──► Fetch pngine.wasm (shared executor)
```

**PNG Chunks:**

PNGine stores its payloads in ancillary PNG chunks under the `pNG*` namespace
(`pNG` + a family letter). All are ancillary/public/safe-to-copy and share a
2-byte header (`version:u8`, `flags:u8`) ahead of their (optionally DEFLATE'd)
payload. Writers live in `src/png/embed.zig`; the read side is deliberately
split by consumer, so **not every chunk is read by every runtime** — the table
below is the source of truth for that asymmetry.

| Chunk  | Contents | Written by | Read by |
|--------|----------|------------|---------|
| `pNGb` | PNGB bytecode (executor WASM embedded inside by default) | `embed`, `embedWithMetadata` | Native CLI `extract` + JS runtime (`extract.js`) |
| `pNGm` | Animation metadata (JSON) | `embedWithMetadata` | **Reserved** — written, no runtime reads it |
| `pNGa` | Audio WASM module (e.g. a compiled song) | `embedAudio` | JS runtime only (`extract.js`, `viewer-init.js`) |
| `pNGf` | Flat command buffer (pre-flattened init+frame, inline data) | `embedFlat` | JS runtime only (mini viewer, `mini.js`) |
| `pNGw` | DEFLATE'd WGSL source (for `--html` compression) | **Reserved** — declared, never written | — |
| `pNGx` | Payload envelope + body (02.C2): any kind, one chunk per payload | `packPng` (CLI `pack`; `render`'s one-pass payload list) | `walkPng` (CLI `ls`, `extract --kind`) + JS `payloadsOf` |

**Read-side symmetry (A7):** the native `extract` command's job is bytecode, so
by design it only *decodes* `pNGb`; `pNGa`/`pNGf` are decoded by the JS runtime
at load, and `pNGm`/`pNGw` are reserved. So no single runtime
reads everything `embed` can write — but `extract` must still be able to *see*
the whole inventory. `extract.enumerateChunks` (CLI: `pngine extract <png>
--list`) enumerates every `pNG*` chunk present (type, size, version, compressed
flag, mapped kind), matching the `pNG` prefix so a new family is listed without
a code change. `extract.walkPng` (CLI: `pngine ls`) goes one step further and
lists payloads: kinds mapped from the letters (`b→PNGB f→PNGF a→SNTU m→META
w→WGSL`, `pNGm`'s missing flags byte supplied as zero), `pNGx` envelopes
parsed, `continued` chains concatenated — the walker every container in the
family shares. Add a new chunk → add its row here and a `chunkRole` label in
`cli/embed.zig`.

**Key JS files:**
- `npm/pngine/src/init.js` - Main thread initialization
- `npm/pngine/src/extract.js` - Extract pNGb from PNG/ZIP
- `npm/pngine/src/worker.js` - WebWorker entry point
- `npm/pngine/src/gpu.js` - Command dispatcher
- `npm/pngine/src/loader.js` - Parse v0 header, extract embedded executor

**Native execution:**
- `src/executor/wgpu_native_gpu.zig` — wgpu-native on Metal, the backend
  behind CLI `--frame`. Built with `-Dgpu-native`, which defaults on when a
  macOS host has `vendor/wgpu-native/lib/libwgpu_native.a`; the published npm
  binaries are cross-compiled without it and `--frame` hard-errors there with
  rebuild instructions.
- `tools/viewers/desktop/` — desktop viewer, WAMR-hosted (`zig build
  desktop-viewer`). It traces command buffers; it does not render. (The
  older `tools/viewers/native/` — a pre-`--frame` native renderer — was in
  no build target, did not compile against its own loader, and was removed
  in the third leak pass.)
- The runtime for wasm is WAMR, and the GPU API is wgpu-native.

---

## The Two Opcode Sets

**Critical insight**: PNGine has TWO separate opcode enumerations that serve
different purposes. Confusing them causes bugs.

### PNGB Bytecode Opcodes

**Purpose**: Stored in compiled `.pngb` files, interpreted by executor

**Location**: `src/types/opcodes.zig`

**Categories:**
```
0x00-0x0F: Resource Creation
  0x01 create_buffer
  0x04 create_shader_module
  0x08 create_render_pipeline
  0x0A create_bind_group

0x10-0x1F: Pass Operations
  0x10 begin_render_pass
  0x16 draw
  0x18 dispatch
  0x19 end_pass

0x20-0x2F: Queue / WASM Operations
  0x20 write_buffer
  0x24 submit
  0x26 init_wasm_module
  0x27 call_wasm_func
  0x2A write_time_uniform

0x30-0x3F: Frame Control
  0x30 define_frame
  0x32 exec_pass
  0x35 exec_pass_once

0x40-0x52: Pool + Pass-State Operations
  0x41 set_vertex_buffer_pool
  0x42 set_bind_group_pool
  0x4A set_pass_timestamp_writes
  0x4E set_stencil_reference
  0x4F set_scissor_rect
  0x50 set_pass_depth_stencil_ops
  0x52 set_pass_clear_values

0x80: Queue / Texture Operation (first slot after the reserved 0x53-0x7F block)
  0x80 copy_texture_subresource

0x81: Render Pass (attachment views; 0x53-0x7F stay reserved)
  0x81 begin_render_pass_views
```
(This is a representative sample, not the exhaustive set — the OpCode enum in
`src/types/opcodes.zig` is authoritative.)

### Command Buffer Opcodes

**Purpose**: Output by executor, consumed by platform viewer (gpu.js)

**Location**: `src/executor/command_buffer.zig`

**Categories:**
```
0x01-0x0F: Resource Creation
  0x01 create_buffer
  0x04 create_shader
  0x05 create_render_pipeline
  0x07 create_bind_group

0x10-0x1F: Pass Operations
  0x10 begin_render_pass
  0x15 draw
  0x17 end_pass
  0x18 dispatch

0x20-0x2F: Queue Operations
  0x20 write_buffer
  0x21 write_time_uniform
  0x23 copy_texture_to_texture
  0x28 write_texture
  0x29 copy_buffer_to_texture
  0x2A copy_texture_to_buffer
  0x2B copy_texture_subresource

0x30-0x3F: WASM Operations
  0x30 init_wasm_module
  0x31 call_wasm_func

0x4A-0x52: Extended Pass State (number-identical to the PNGB opcodes)
  0x4A set_pass_timestamp_writes
  0x50 set_pass_depth_stencil_ops
  0x52 set_pass_clear_values

0x53-0x55: Full-precision / Attachment-View Passes
  0x53 begin_render_pass_f32
  0x54 begin_render_pass_mrt_f32
  0x55 begin_render_pass_views

0xF0: submit
0xFF: end
```

The attachment-view pair (`0x81` PNGB / `0x55` command) is the only place the
runtime interprets a tagged attachment target. A target with bit 15 set names
an already-created explicit view: the browser's `txv` table, or native's stored
`WGPUTextureView`. An untagged target names a texture and resolves that
texture's default view (`dfv` in the browser). `0xFFFE` is the canvas view
(colour/resolve only — depth refuses it) and `0xFFFF` is none. Texture id N and
texture-view id N stay distinct because the tag selects the table; a missing or
wrong-kind entry is a named refusal before the pass begins, never a fallback to
the canvas or to the base texture's level-0 view. A pass with no explicit view
keeps the legacy begin-pass opcodes and bytes unchanged.

### How They Relate

```
           PNGB Opcodes                     Command Buffer Opcodes
         (stored in file)                   (output by executor)
               │                                    │
               ▼                                    ▼
┌─────────────────────────┐            ┌─────────────────────────┐
│ Compiler emits PNGB     │            │ Executor emits commands │
│ opcodes into bytecode   │ ─────────► │ into command buffer     │
│                         │  (runtime) │                         │
│ 0x10 begin_render_pass  │            │ 0x10 begin_render_pass  │
│ 0x16 draw               │            │ 0x15 draw               │
│ 0x24 submit             │            │ 0xF0 submit             │
└─────────────────────────┘            └─────────────────────────┘
                                                   │
                                                   ▼
                                       ┌─────────────────────────┐
                                       │ gpu.js executes commands│
                                       │ via WebGPU API          │
                                       └─────────────────────────┘
```

**Key differences:**
- PNGB opcodes use varint encoding, command buffer uses fixed-size
- Some opcodes have different numbers (draw: 0x16 vs 0x15)
- Command buffer includes WASM-specific opcodes (0x30-0x31)
- Command buffer has explicit `end` marker (0xFF)

---

## SJON to WebGPU Mapping

The SJON forms provide 1:1 mapping to WebGPU concepts with ergonomic syntax
(see `schema/pngine.sjon` for the authoritative vocabulary):

### Resource Forms

| SJON Form | WebGPU Concept | Example |
|-----------|----------------|---------|
| `(buffer …)` | `GPUBuffer` | `(buffer :name vb :size 1024 :usage [vertex])` |
| `(texture …)` | `GPUTexture` | `(texture :name depth :size canvas :format depth24plus :usage [render-attachment])` |
| `(sampler …)` | `GPUSampler` | `(sampler :name samp :mag-filter linear)` |
| `(shader-module …)` | `GPUShaderModule` | `(shader-module :name code :code """…""")` |
| `(bind-group …)` | `GPUBindGroup` | `(bind-group :name bg … (entry :binding 0 :buffer u))` |
| `(render-pipeline …)` | `GPURenderPipeline` | `(render-pipeline :name pipe (vertex …) …)` |
| `(compute-pipeline …)` | `GPUComputePipeline` | `(compute-pipeline :name cp :layout auto (compute :module code :entry main))` |

### Pass Forms

| SJON Form | WebGPU Concept | Key Properties |
|-----------|----------------|----------------|
| `(render-pass …)` | `GPURenderPassEncoder` | `(color-attachment …)`, `:pipeline`, `(draw …)` |
| `(compute-pass …)` | `GPUComputePassEncoder` | `:pipeline`, `(dispatch …)` |
| `(queue …)` | `GPUQueue.writeBuffer()` | `(write-buffer :buffer … :data …)`; a host writes the same way at runtime, by name, with `writeBuffer(p, name, bytes)`, which lands before the frame's own queue ops |

### Frame Form

| SJON Form | Purpose | Example |
|-----------|---------|---------|
| `(frame …)` | Define execution order | `(frame :name main :perform [pass1 pass2])` |
| `(step-group …)` | A named, reusable run of steps a frame performs | `(step-group :name scene :perform [depth lit])` |

### Sugar Forms (no WebGPU counterpart)

These are the other half of the vocabulary: forms PNGine invented, lowered by a
`pngine/*` hook into the ordinary forms above before the emitter sees them.
Nothing in the payload records that they were used. `schema/sugar-ledger.mjs`
holds each key against the hand-written twin in `examples/` that proves it is
sugar, and `zig build drift` derives the key set from the schema so a new one
cannot land unrecorded.

| SJON Form | Hook | Lowers to |
|-----------|------|-----------|
| `(init …)` | `pngine/init-v1` | compute-pipeline + bind-group + compute-pass, named into a frame's `:init` |
| `(pass-graph (pass …))` | `pngine/pass-v1` | the whole fullscreen-shader graph: shader modules with an injected binding prelude, intermediate textures, pipelines, bind groups, render passes, and the frame or step-group that runs them |
| `(draw-graph (stage …) (geometry …))` | `pngine/draw-v1` | the stage x geometry cross product: one pipeline and one render pass per pair, one bind group per stage group |
| `(select …)` | `pngine/select-v1` | a chain of guarded `(step-group …)` forms, one per case: the first keeps the select's name, each failing case's `:else` runs the next case's group (`<name>__caseN`), and the last carries the select's `:else` |
| `(mip-chain …)` | `pngine/mips-v1` | the per-level render chain over a texture's allocated mips: for each level 1..N-1 a sampled view of N-1 and an attachment view of N, one shared linear sampler/module/pipeline for the texture's format, one bind group and render pass per level, and one ascending step-group with the authored name; level 0 is input only |

The `(mip-chain …)` lowering is the render-based mip pattern plan 08 settled
on: it emits ordinary resources and passes through plan 09's tagged
attachment-view record and adds no opcode, browser loop or native special case
of its own. The generated step-group is scheduled only by a frame performing
it; a level-0 queue is an ordinary `:before`/`:perform` entry, and the chain
adds no once-only or load-time channel. Level 0 never receives a generated
attachment view, which is what lets a host write survive the frame. The
sugar/twin pair is `examples/mip_chain.sjon` + `examples/mip_chain_hand.sjon`;
its browser pixel evidence is
`tests/e2e/fixtures/evidence/mip-chain-pixels-2026-11-21.json` (all four
sugar/twin cases at levels 0..3, `twinDelta: 0`). The Metal pixel rows are
`mip_chain_view`/`mip_chain_view_hand`: both PNGs were generated on
macOS/Metal and are gated by `zig build test-render`, 57/57. The original
`mip_chain`/`mip_chain_hand` examples remain the lowering/order fixtures.

### Source Composition (no WebGPU counterpart either)

| SJON Form | Purpose |
|-----------|---------|
| `(wgsl …)` | A named WGSL fragment, `:code` or `:file`, assembled into the modules that `:imports` it. Never a GPU object and never shipped alone |
| `(import …)` | This document is another document plus a rebinding of its `(define …)` constants and `(wgsl …)` fragments |
| `(define …)` | A compile-time constant, usable in any numeric slot and in expressions |

### Execution Model

```sjon
(frame :name main
  :before [setupQueue]              ; queue ops run before each frame
  :init [initCompute]               ; run once (exec_pass_once)
  :perform [computePass renderPass]) ; run every frame
```

Translates to:
```
Per-frame loop:
  1. Execute init passes (only first frame)
  2. Execute perform passes in order
  3. Submit command encoder
```

### Static Texture Writes

`(write-texture …)` is the one queue action whose source is raw texels rather
than another GPU resource. It has one authoritative layout at every stage:

1. **Form.** A core `(queue …)` action naming a declared `(texture …)`
   destination and a raw `(data …)` entry. Its keys mirror
   `GPUTexelCopyTextureInfo`, `GPUTexelCopyBufferLayout` and `writeTexture`'s
   own `data`/`size` arguments; the form is documented in
   `docs/sjon-reference.md`.
2. **Normalized write.** The compiler reads the IDL defaults while retaining
   presence (`?u32` strides, `?Extent` size) and hands the destination
   descriptor and the write to `texture_layout.calculateWrite` — the same
   pure calculator the browser host runs. A refusal is a located diagnostic;
   the compiler never derives a second byte-size rule.
3. **PNGB `0x2D`.** The normalized destination id, data id, offset, strides,
   mip level, origin, aspect, size and the three presence bits are emitted in
   source order into the frame body. The data id addresses the existing data
   section; texels are never inlined or converted.
4. **Reference / MockGPU.** The reference dispatcher decodes that exact
   14-field layout and calls the backend's `write_texture`; MockGPU records
   every field plus the data blob's fingerprint, which is what the golden
   traces pin.
5. **Command `0x28` → JS.** `wasm_entry` resolves the data id to a window of
   executor memory and writes the same normalized write as 52 fixed operand
   bytes. The JS decoder rebuilds the presence-carrying write, resolves the
   retained texture descriptor, runs the same calculator, and calls
   `queue.writeTexture` with the raw memory window. A refusal reports source
   `write-texture` and makes no queue call.

**Every runtime executes or refuses.** `write_texture` is a texture-plugin
operation at both wire levels (D10): a variant without the plugin steps over
the well-formed instruction instead of half-decoding it, and the normal
variant selector therefore picks an executor that carries the arm. No surface
may treat an unknown opcode or unhandled command as coverage — the browser,
reference, native and inspector surfaces each perform/record the write or
report a named refusal. Runtime validation repeats the calculator's checks for
untrusted bytes, canvas resize and image-derived extents; compile-time checks
are not a licence to skip them. Native execution of the opcode is plan 03's
surface; the command and reference contracts it consumes are fixed here.

### Compressed texel blocks (BC, ETC2/EAC, ASTC)

**One table, two bindings.** `src/types/texture_layout.zig` owns the block/byte
facts: `format_rows` for ordinary formats, `compressedRow` for the three
compressed byte ranges, and the packed `astc_shapes` nibble array (one byte per
shape; low nibble width, high nibble height). `formatInfo` is the only reader:
it returns block width, block height, bytes per block, aspects and the
copy-destination verdict, so no caller infers a four-byte texel from a format
name. `npm/pngine/src/texture-layout.js` mirrors the same rows and shapes for
the browser, and `tests/fixtures/texture-layout.json` is executed by both
bindings, so a new byte cannot acquire a second arithmetic. The compressed
codes are append-only: BC **0x80–0x8D**, ETC2/EAC **0x90–0x99**, ASTC
**0xA0–0xBB**. The 28 ASTC rows alternate linear/sRGB over 14 named shapes and
every one is 16 bytes; the shape in the name is what `formatInfo` returns, not
a generic 4×4.

**Feature gate before creation.** A compressed format's base feature is checked
against `device.features` before `device.createTexture`: `gpu.js`'s
`reportTextureCreationRefusal` asks `formatCreationRefusal` first, and the
native backend checks `wgpuDeviceHasFeature` before
`wgpuDeviceCreateTexture`. Both report the same body through their error path:

```text
texture '<name-or-id>' format '<format>' requires '<feature>'; this adapter does not support it
```

A missing sliced-3d feature names that sibling; ETC2/EAC 3D is refused as an
invalid descriptor (`format '<format>' cannot be 3d`) because the CRD defines no
sliced feature to request. The features ride `OPTIONAL_DEVICE_FEATURES` and are
requested only when the adapter exposes them. The host write path repeats the
format-feature check from the retained descriptor, so a device rebuild cannot
accept a write on a surviving texture whose feature is gone. None of these
checks is deferred to WebGPU's later validation, which names neither the
texture nor the feature.

**Copy/write arithmetic for blocks.** After exact block checks,
`width_in_blocks = copy_width / block_width` and
`height_in_blocks = copy_height / block_height`; `bytes_in_last_row =
width_in_blocks × bytes_per_block`; and the required source span is plan 01's
unchanged `offset + bytes_per_row·rows_per_image·(depth−1) +
bytes_per_row·(height_in_blocks−1) + bytes_in_last_row`. A mip's **physical**
extent is its logical extent rounded up to whole blocks, so a logical mip
smaller than one block still occupies one whole block and a copy of it is
validated against the physical extent. Copy origin x/y and copy width/height
must be whole blocks (`unaligned-block-origin` / `unaligned-block-extent`).
`writeTexture` runs with `aligned = false` and keeps no 256-byte row or
block-footprint offset rule; the two buffer↔texture copy directions run with
`aligned = true`, so a supplied `bytesPerRow` is a 256-byte multiple and their
offset is a block-footprint multiple (8 for BC1/BC4, 16 for the other BC and
ASTC blocks). Block alignment itself applies to both paths.

### Buffer ↔ texture copies and byte readback

`(copy-buffer-to-texture …)` and `(copy-texture-to-buffer …)` are the two
encoder copies of plan 05. They consume the same plan 01 calculator with a
direction — `CopyPolicy.bufferToTexture` / `.textureToBuffer` — instead of
`writeTexture`'s `aligned = false`, so they alone acquire the 256-byte
`bytesPerRow` rule and the buffer-offset rule (the texel-block footprint, or
`4` when either texture endpoint is depth/stencil).

1. **PNGB `0x2E` / `0x2F`.** One fixed `L_TEXTURE_BUFFER_COPY` record:
   texture id, buffer id, offset, strides, mip, origin, aspect, copy size and
   the presence flags. The opcode is the only direction signal.
2. **Command `0x29` / `0x2A`.** `wasm_entry` emits the same normalized fields
   in **46 fixed operand bytes** — no WASM pointer, because the linear side is
   a `GPUBuffer` that already lives on the device.
3. **JS / native.** The browser decoder resolves the retained handles, runs
   the directional calculator, and makes one `encoder.copyBufferToTexture` /
   `copyTextureToBuffer` call; a refusal reports source
   `copy-buffer-to-texture` / `copy-texture-to-buffer` and records no encoder
   call. Native mirrors it through the counted `wgpu_c` wrappers. `--html`
   and flat/mini refuse both forms explicitly.

**Byte readback.** A texture→buffer copy whose destination carries
MAP_READ|COPY_DST is a readback, not a query resolution: the copy schedules a
`kind: "texture"` record on `pendingReadbacks`, and the matching `submit`
drains it. After the encoder copy, the worker maps the enclosing 8-byte-aligned
window (the legal layout offset need only be block-aligned), takes exactly the
copied span — `bytesPerRow` between rows, final-row padding excluded — as an
owned `Uint8Array`, unmaps in `finally`, and calls `onTextureReadback` with:

```text
{ texture, buffer, offset, size, bytes, bytesPerRow, rowsPerImage,
  mipLevel, origin, aspect, copySize }
```

`texture`/`buffer` are the public SJON names, or `null` for an old/unnamed
payload. The worker posts this as `textureReadback` and transfers the byte
buffer (nothing else aliases it); `init-core.js` routes it to the main-thread
option of the same name. Query readbacks keep their `kind: "query"` record,
`BigUint64Array` conversion and `onQueryResult` callback byte-identically —
the two consumers are never mixed.

A copy to a destination that is currently mapped is refused as
`buffer-mapped` rather than silently skipped. A rejected `mapAsync`, a
throwing `getMappedRange`, a throwing host callback or a device loss reports
`readback-unavailable` through `onError` (source `readback`) and releases the
mapping when one exists; a destroyed dispatcher (a stale generation) releases
a late mapping and delivers nothing. With no `onTextureReadback` installed the
records are dropped at submit, so no map is made and no bytes are retained.

**Direct host readback (contract landing).** The host-owned
`readTexture`/`readBuffer` contract being landed in VGPU-14 follows the same
boundary. A request is validated against retained source facts before any GPU
call — ranges, the per-format copy and typed-view alignment, depth, compressed
and multisampled refusals, pool members, `copy-src`, the 16 MiB per-request
cap, the eight-request and 64 MiB pending caps, and the contradiction between
`redraw:false` and a selector that needs a coming frame. A valid request
creates its own staging buffer and one-off copy; it is not an authored step in
the document's frame program and never feeds a scheduling decision. The rule a
caller can rely on: **a read observes the queue's content at the moment the
read's own copy is submitted — the last commit with `redraw:false`, or the one
ordered draw plus its copy with `redraw:true`; a later draw never changes the
result.** The `p`-handle adapters, real-device bytes and Node/browser parity
remain open (plan steps 3 and 5).

### Subresource texture→texture copies

`(copy-texture-to-texture …)` has two wire forms that never share bytes. No
`:mip-level`, `:origin` or `:aspect` on either endpoint, and no outer `:size`,
emits the legacy PNGB `0x23` / command `0x23` two-id record — with its
canvas-size fallback — byte-identically, forever. Any one of those keys selects
the subresource form: a `SubresourceCopy` carrying both
`GPUTexelCopyTextureInfo` endpoints and an optional extent. Only the
subresource form marks its destination frame-written; legacy accounting is not
retroactively changed.

1. **PNGB `0x80`.** The first slot after the reserved `0x53`–`0x7F`
   data-generation block. Sixteen fields in source order: both ids, mips,
   origins and aspects, the copy extent, and a flags byte (bit 0 = size
   present; every other bit zero). The retired block stays closed, so an old
   data-generation byte still fails `isValid` instead of decoding as this copy.
2. **Command `0x2B`.** `wasm_entry` emits the same normalized fields as
   **51 fixed operand bytes**. The executor owns no texture-descriptor table,
   so it validates the facts it holds (the flags byte and id width) and emits
   every field explicitly; an unknown flags bit or an id past u16 is a loud
   latch, never a half-decoded copy.
3. **JS / native / inspector.** The browser decoder and the native backend
   resolve both current or retained descriptors, run the shared
   `calculateTextureCopy` calculator, and make exactly one
   `encoder.copyTextureToTexture` / `wgpu.commandEncoderCopyTextureToTexture`
   call. The inspector parses the 51 bytes and runs the same calculator,
   appending the named refusal to E006. `--html` and flat/mini keep their
   explicit pre-output refusal.

**What the runtimes validate.** Every endpoint is a live, non-destroyed
texture (not a view): source `copy-src`, destination `copy-dst`; equal sample
counts; formats identical or differing only by the `-srgb` suffix; both mip
levels in range; each origin and the resolved copy extent inside that
endpoint's selected **physical** mip extent; whole-block origins and extents;
and, for a same-texture copy, **disjoint subresource sets** — a shared
mip/layer is refused even when the texel ranges inside it would not overlap
(comparing ranges alone is insufficient). A depth-stencil copy requires
`aspect all` on both endpoints, and an aspect must have a copy footprint and be
legal for its role **by name**: `depth-only` on a stencil-only texture (or the
reverse) is `invalid-aspect`, `depth24plus` and the depth aspect of
`depth24plus-stencil8` are `invalid-format`, and a `depth32float` destination
(or the depth aspect of `depth32float-stencil8`) is `aspect-not-writable` —
never a downstream zero-footprint range error. A depth-stencil or multisampled
endpoint must be copied in full: `copySize` equals its physical mip extent and
every origin component is zero, else `partial-subresource-copy`. A zero extent
is valid no-work. These compile-time checks are repeated at execution for
untrusted bytes and runtime-resolved descriptors; a refusal reports by name and
records no encoder call.

### Host Texture Writes

The live host API reuses the static write's destination descriptor and the
shared plan 01 `calculateWrite`; it invents no second layout rule. A host call
is name-keyed — `writeTexture(p, name, bytes, opts)` — and the payload's
texture-name block (header flag bit 7) is what turns a `(texture :name …)` into
that name. A payload without the block names nothing: reflection is `{}` and a
write is refused as unknown, never guessed from a WGSL binding.

**One message, one lock.** The write rides the existing `draw` message as its
`textures` map; there is no transfer list, detached arena or independent write
channel. Inside the worker's `withRenderLock`, a draw applies:

1. pointer and uniforms/controls;
2. host buffer writes;
3. host texture writes, resolving `"active"` against `getFrameCounter()` read
   **before** `frame()`;
4. frame selection;
5. `render()` — the frame's own queue actions and passes.

A host write therefore precedes the frame's static `write-texture` commands. A
draw whose message carries textures is state-bearing and is never dropped by
the queued-rAF supersession, even when a later draw overtakes it. The core
(no-worker) path has no pending store: it validates and makes the WebGPU copy at
the direct call.

**Pending and ownership.** `redraw: false` stores the caller's view until the
next draw from anywhere posts it: the play loop, `seek`, `setFrame`, manual
`draw`, play/pause/stop. The draw's own `textures` map merges over that store
and wins on a shared name; the store is cleared by the draw that carries it.
Bytes are never transferred. A deferred write reads the caller's view at the
post and structured-clone copies it to the worker; a later caller mutation is
not observed. Only the view's `byteOffset`/`byteLength` window is read; a
detached or resizable/growable backing is refused by name before anything posts.
WebGPU then applies its own queue-call copy semantics.

**`frameWritten`.** Every static `(write-texture …)` executed by a frame's
`:before`/`:perform` marks its destination in the texture-name block. Host
writes to that name are refused through `onError` as a `PngineGPUError` with
source `write-texture` and no queue call, because the frame's own write would
overwrite them on every draw. A **one-time** write named in frame `:init` is
the exception: it runs once per loaded payload and does not mark the
destination, so a host write after load is neither clobbered nor refused. Since
VGPU-09 `:init` accepts compute/render passes, queues, and named groups of
them, not compute passes only. A dedicated texture the frame never writes is
still the route for per-frame static content.

**The one-time slot adds no wire record.** A queue named in `:init` costs one
synthetic compute `define_pass` (`<queue>__once`) in the init region plus the
existing `exec_pass_once` in the frame; render passes, compute passes and
groups reuse their existing definitions, so the feature costs a pass definition
and nothing else. `tests/zig/once_wire.zig` is the test that keeps it true: it
freezes the pre-widen opcode inventory, pins the synthetic record's shape, and
re-checks every compute-init payload against the base compiler's SHA-256
manifest (`tests/fixtures/vgpu-once-wire/byte-identity.manifest`), while
`tests/zig/once_wire_reference.zig` and `once_wire_shipping.zig` hold the
scanner and both executors to the same bytes.

**Refusals and reflection.** Argument-shape faults are `TypeError`s before any
message posts. Document/runtime faults — unknown name, `frame-written`, missing
`copy-dst`, multisampled, 1D, a bad pool member, an out-of-range mip/origin/
extent/stride/aspect, insufficient data — are per-name `onError` reports with
the same plan 01 code the compiler and command decoder use; a valid name beside
a refused one may still write. `getTextures(p)` is a FIFO worker request and
reports every created named texture's current descriptor (size, dimension,
format, mip count, array depth, usage, sample count, size source, pool,
`frameWritten`, `writable`, `writableAspects`) with no raw ids. A canvas-sized
destination is rebuilt on resize, so both reflection and the next pending write
observe the new extent; recovery/reload installs the new payload's name map
whole rather than inheriting the previous one.

### Built-in Data Sources

| Identifier | Size | Contents |
|------------|------|----------|
| `pngine-inputs` | 16 bytes | time(f32), width(f32), height(f32), aspect(f32) |
| `scene-time-inputs` | 12 bytes | time, width, height (the first 12 bytes of `pngine-inputs`) |
| `pngine-frame-inputs` | 20 bytes | `pngine-inputs` then frameIndex (u32) |
| `pointer-inputs` | 48 bytes | pointer x/y, click, deltas, buttons, pressure, scroll |
| `context-current-texture` | - | Canvas texture for render pass |

---

## Data Flow: Complete Example

**Simple Triangle (examples/simple_triangle.sjon):**

```sjon
(shader-module :name code :code """
@vertex fn vertexMain(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var pos = array<vec2f, 3>(vec2(0.0, 0.5), vec2(-0.5, -0.5), vec2(0.5, -0.5));
  return vec4f(pos[i], 0.0, 1.0);
}
@fragment fn fragMain() -> @location(0) vec4f { return vec4(1.0, 0.0, 0.0, 1.0); }
""")

(render-pipeline :name pipeline
  :layout auto
  (vertex :module code :entry vertexMain)
  (fragment :module code :entry fragMain
    (color-target :format preferred-canvas-format))
  (primitive :topology triangle-list))

(render-pass :name renderPipeline
  (color-attachment :view context-current-texture :clear-value [0 0 0 0] :load-op clear :store-op store)
  :pipeline pipeline
  (draw :vertex-count 3))

(frame :name simpleTriangle :perform [renderPipeline])
```

**Compilation:**
```
1. SJON parse: forest of 4 forms
2. Validate against schema/pngine.sjon: cross-refs resolved (code, pipeline)
3. Lowering hooks: nothing to expand (no sugar used)
4. Emitter walk:
   - create_shader_module(0, data_id=0)
   - create_render_pipeline(0, desc_data_id=1)
   - define_frame(0, name_id=0)
   - exec_pass(0)  // points to pass definition
   - end_frame
5. Output: ~400 bytes PNGB
```

**Runtime (browser):**
```
1. Extract pNGb chunk from PNG
2. Load WASM executor (embedded or shared)
3. Copy bytecode to WASM memory
4. Call init():
   - Parse bytecode
   - Emit CREATE_SHADER, CREATE_RENDER_PIPELINE to command buffer
5. gpu.js executes: device.createShaderModule(), device.createRenderPipeline()
6. Per-frame: Call frame(time, width, height):
   - Emit BEGIN_RENDER_PASS, SET_PIPELINE, DRAW, END_PASS, SUBMIT
7. gpu.js executes: encoder.beginRenderPass(), pass.draw(), queue.submit()
```

---

## Ping-Pong Buffer Pattern

For compute simulations (boids, particles), use pool buffers:

**SJON:**
```sjon
(buffer :name particles
  :size 32768
  :usage [vertex storage]
  :pool 2)                  ; creates particles_0, particles_1

(bind-group :name simBindGroup
  :layout computePipe :group 0 :pool 2  ; alternates each frame
  (entry :binding 0 :buffer particles :ping-pong 0)   ; read from
  (entry :binding 1 :buffer particles :ping-pong 1))  ; write to
```

**Selection formula:**
```
actual_id = base_id + (frame_counter + offset) % pool_size
```

**Frame 0:**
- Read from particles_0, write to particles_1
- Render from particles_1

**Frame 1:**
- Read from particles_1, write to particles_0
- Render from particles_0

---

## ID Systems

Multiple ID systems exist for different purposes:

| ID Type | Scope | Purpose | Example |
|---------|-------|---------|---------|
| `data_id` | Data Section | Index into blob array | `data_id=0` → first blob |
| `wgsl_id` | WGSL Table | Index into WGSL module table | Maps to data_id + deps |
| `string_id` | String Table | Interned string index | Entry point names |
| `resource_id` | Emitter | Logical GPU resource | `buffer_id=5` |

**Critical**: The executor uses `data_id` for data lookups. When emitting
`create_shader_module`, pass `data_id`, not `wgsl_id`.

---

## Command Buffer Format

**Header (8 bytes):**
```
[total_len: u32]    Total buffer size including header
[cmd_count: u16]    Number of commands
[flags: u16]        Reserved
```

**Command format:**
```
[opcode: u8][args...]

Example: CREATE_BUFFER
[0x01][id:u16][size:u32][usage:u16]

Example: DRAW
[0x15][vertex_count:u32][instance_count:u32][first_vertex:u32][first_instance:u32]
```

**Benefits:**
- One WASM→JS transition per frame (not per command)
- Same format across all platforms
- Simple switch statement in host

---

## Module Dependency Graph

```
src/types/           Zero dependencies, shared types
    │
    ├── opcodes.zig      PNGB opcode enum
    ├── plugins.zig      PluginSet definition
    └── descriptors.zig  Shared descriptor types
    │
    ▼
src/bytecode/        Depends on types/
    │
    ├── format.zig       PNGB serialization
    ├── emitter.zig      Low-level bytecode emission
    └── data_section.zig Blob storage
    │
    ▼
src/executor/        Depends on bytecode/
    │
    ├── dispatcher.zig   Bytecode interpretation
    ├── command_buffer.zig  Command output
    └── plugins/*.zig    Feature implementations
    │
    ▼
src/dsl_sjon/        Depends on all above (+ the SJON package + wgslender)
    │
    ├── Compiler.zig     compile(): validate + lower → walk → PNGB
    ├── Emitter.zig      Walks validated forms, emits bytecode
    ├── values.zig       Typed readers + expression eval
    ├── hooks.zig        pngine/init-v1 + pngine/pass-v1 + pngine/select-v1 + pngine/mips-v1 lowering (draw-v1 registered here)
    ├── draw_graph.zig   pngine/draw-v1 lowering
    └── shapes.zig       Compile-time shape generators
    │
    ▼
src/wasm_entry.zig   WASM exports, uses executor/
```

---

## Test Strategy

**Standalone modules (run in parallel):**
```bash
zig build test-standalone --summary all
```

Key modules: `test-types`, `test-bytecode`, `test-executor`, `test-sjon`
(compiler + emitter), `test-sjon-golden` (frozen MockGPU call-log traces),
`test-sjon-invalid` (validator-rejection negatives).

**When to use each:**
- `test-executor`: Changing dispatcher or command buffer
- `test-sjon` + `test-sjon-golden`: Changing emitter or adding features
- `test-standalone`: Full validation before commit

---

## File Size Reference

The tables below are rendered from the newest dated metrics baseline under
`tests/e2e/fixtures/evidence/` by
`node scripts/report-pngine-metrics.mjs --docs --write`; `zig build drift`
checks every block byte-for-byte. Gzip is a transport estimate kept beside
raw bytes — see [measuring.md](measuring.md) for what each number measures.

<!-- METRICS:executors -->
| Variant | Raw | Gzip | Cap | Notes |
| --- | --- | --- | --- | --- |
| `core` | 8,867 B | 3,648 B | 8,868 B | Smallest variant |
| `render` | 12,127 B | 4,498 B | 12,133 B | Render plugins |
| `compute` | 9,156 B | 3,706 B | 9,168 B | Compute plugins |
| `render-compute` | 12,416 B | 4,546 B | 12,425 B | Render + compute |
| `render-anim` | 12,127 B | 4,498 B | 12,133 B | Render + animation |
| `render-compute-anim` | 12,416 B | 4,546 B | 12,425 B | Render + compute + animation |
| `render-wasm` | 13,000 B | 4,789 B | 13,035 B | Render + WASM calls |
| `full` | 15,801 B | 5,541 B | 15,823 B | All plugins |
<!-- /METRICS:executors -->

<!-- METRICS:runtimes -->
| Profile | Raw | Gzip | Notes |
| --- | --- | --- | --- |
| `viewer.mjs` | 136,282 B | 41.4 KB | Worker + WASM inlined; default profile |
| `dev.mjs` | 142,187 B | 43.2 KB | Full feature browser runtime |
| `core.mjs` | 96,615 B | 28.4 KB | Low-level dispatcher |
| `executor.mjs` | 2,861 B | 1.3 KB | Payload/executor helpers |
| `mini.mjs` | 7,264 B | 3.3 KB | pNGf, main thread, no WASM |
| `mini-no-audio.mjs` | 6,576 B | 3.0 KB | Mini with the audio path DCE'd |
<!-- /METRICS:runtimes -->

Per-payload artifact sizes are measured in the same report; a compiled
payload is not a fixed component of the runtime.

---

## Key Files Quick Reference

| Purpose | File |
|---------|------|
| **Compilation** | |
| SJON compile entry | `src/dsl_sjon/Compiler.zig` |
| Bytecode emission (walk) | `src/dsl_sjon/Emitter.zig` |
| Typed value readers | `src/dsl_sjon/values.zig` |
| Sugar lowering hooks | `src/dsl_sjon/hooks.zig` |
| WebGPU schema | `schema/pngine.sjon` |
| **Format** | |
| PNGB serialization | `src/bytecode/format.zig` |
| PNGB opcodes | `src/types/opcodes.zig` |
| Command buffer | `src/executor/command_buffer.zig` |
| **Runtime** | |
| WASM entry | `src/wasm_entry.zig` |
| Bytecode dispatcher | `src/executor/dispatcher.zig` |
| JS command executor | `npm/pngine/src/gpu.js` |
| **Embedding** | |
| PNG bytecode embed (pNGb) | `src/png/embed.zig` |
| PNG extraction | `src/png/extract.zig` |

---

## Common Pitfalls

These are the most frequent bugs encountered when modifying PNGine:

### 1. Confusing ID Systems

**Bug**: Passing `wgsl_id` where `data_id` is expected.

**Symptom**: Shader creation gets expression string instead of WGSL code.

**Fix**: In emitter code, always use `data_id.toInt()` for data section lookups,
not the WGSL table index.

### 2. Confusing Opcode Sets

**Bug**: Adding opcode to wrong file or using wrong value.

**Check**:
- Bytecode stored in file → `src/types/opcodes.zig`
- Commands to JS host → `src/executor/command_buffer.zig`

### 3. pngine-inputs Buffer Size

**Bug**: Creating 12-byte buffer for 16-byte `pngine-inputs`.

**Fix**: Always size uniform buffers to exactly 16 bytes:
```sjon
(buffer :name uniforms :size 16 :usage [uniform copy-dst])
```

### 4. Stack Pointer in Command Buffer

**Bug**: Passing pointer to stack-allocated data to command buffer.

**Symptom**: JavaScript reads zeros because stack is stale.

**Fix**: Copy data inline into command buffer, not just a pointer.

### 5. Missing Plugin Detection

**Bug**: Adding feature that requires plugin but not detecting it.

**Fix**: There is no separate detection pass. `bytecode/emitter.zig`
accumulates `plugins_used` as it emits, and `Compiler.zig` reads it off the
builder. A new feature that needs render, compute, wasm, animation or texture
support must set its bit at the emission site, or the payload ships a variant
that cannot run it.

---

## Related Documents

- `docs/sjon-reference.md` - The `.sjon` authoring reference
- `docs/abi.md` - The frozen executor WASM↔JS ABI
- `docs/publishing.md` - npm package layout and publishing
- `examples/README.md` - The example corpus

---

## Runtime Pipeline (Detailed)

Understanding where code runs and what each component can do is critical for
making architectural decisions (like where to put mesh generators).

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                           BUILD TIME (once)                                  │
│                                                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  Compiler (Zig)                                                      │   │
│  │  - Parses SJON source (.sjon)                                        │   │
│  │  - Resolves references, validates semantics                          │   │
│  │  - CAN run arbitrary Zig code (mesh generators, etc.)                │   │
│  │  - Emits bytecode opcodes + data section                             │   │
│  │  - Complexity: unlimited (runs once on developer machine)            │   │
│  └────────────────────────────┬─────────────────────────────────────────┘   │
│                               │                                              │
│                               ▼                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  Payload (.pngb embedded in PNG)                                     │   │
│  │  - Declarative bytecode (WHAT to create, not HOW)                    │   │
│  │  - WGSL shader code as strings                                       │   │
│  │  - Static vertex data, textures, initial buffer values               │   │
│  │  - Resource descriptors (sizes, formats, bindings)                   │   │
│  │  - NO executable code (just data + opcodes)                          │   │
│  │  - Size constraint: should be <50KB total for practical use          │   │
│  └──────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
                                      │
                                      │ Distributed (PNG file)
                                      ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                          LOAD TIME (once per instance)                       │
│                                                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  Executor (WASM)                                                     │   │
│  │  - Parses bytecode header and opcodes                                │   │
│  │  - Dispatches commands to gpu.js via extern functions                │   │
│  │  - Manages frame loop and pass execution                             │   │
│  │  - CANNOT generate data (no mesh generators, no math)                │   │
│  │  - MUST stay tiny: size and cap in File Size Reference               │   │
│  │  - Static allocation only (no malloc after init)                     │   │
│  └────────────────────────────┬─────────────────────────────────────────┘   │
│                               │                                              │
│                               │ extern "env" fn gpuCreateBuffer(...)        │
│                               ▼                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  gpu.js (CommandDispatcher, ~1200 lines)                             │   │
│  │  - Implements actual WebGPU API calls                                │   │
│  │  - Creates GPUBuffer, GPUPipeline, GPUBindGroup, etc.                │   │
│  │  - CAN run arbitrary JavaScript                                      │   │
│  │  - CAN have helper functions (runtime mesh generators OK here)       │   │
│  │  - Handles platform adaptation (canvas formats, device limits)       │   │
│  │  - Already bundled with app, so +150 lines is marginal               │   │
│  └────────────────────────────┬─────────────────────────────────────────┘   │
│                               │                                              │
│                               │ device.createBuffer(), etc.                  │
│                               ▼                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  GPU Resources                                                       │   │
│  │  - GPUBuffer, GPUTexture, GPUSampler                                 │   │
│  │  - GPURenderPipeline, GPUComputePipeline                             │   │
│  │  - GPUBindGroup, GPUBindGroupLayout                                  │   │
│  │  - Ready for rendering                                               │   │
│  └──────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
                                      │
                                      │ Resources ready
                                      ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                          FRAME TIME (60fps)                                  │
│                                                                              │
│  Executor → gpu.js → GPU                                                     │
│                                                                              │
│  ┌──────────────────────────────────────────────────────────────────────┐   │
│  │  GPU (WGSL shaders)                                                  │   │
│  │  - Vertex/Fragment shaders (every frame)                             │   │
│  │  - Compute shaders (simulation, particles, etc.)                     │   │
│  │  - Initialization compute (runOnce=true, first frame only)           │   │
│  │  - Massively parallel, extremely fast                                │   │
│  │  - CAN generate any data (noise, particles, transforms)              │   │
│  │  - WGSL code compresses well (~150 bytes for particle init)          │   │
│  └──────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Component Responsibilities

| Component    | When   | Can Generate Data? | Size Constraint | Complexity OK? |
| ------------ | ------ | ------------------ | --------------- | -------------- |
| **Compiler** | Build  | Yes (Zig code)     | No limit        | Yes            |
| **Payload**  | Stored | No (just data)     | <50KB           | N/A            |
| **Executor** | Load   | No                 | See size tables             | No             |
| **gpu.js**   | Load   | Yes (JS helpers)   | Bundled with the viewer     | Yes            |
| **GPU**      | Frame  | Yes (compute)      | N/A             | Yes (parallel) |

The compiler's answer to "can this named surface execute this document?" is
the surface capability registry in `src/capabilities.zig`: one row per
execution requirement, a verdict for each of the ten surfaces, and a reason
wherever the verdict is not `supported`. `schema/surface-capabilities.json` and
`docs/capabilities.md` are generated projections of that table, and the
refusal sites read the same rows, so a published cell and a refusal cannot
disagree. The **executor never reads the registry**. It receives the payload's
opcodes and executes them on whatever device the host supplies; the registry is
compile-time and host-side knowledge, and adapter capabilities are queried
separately at runtime rather than inferred from a surface verdict.

### Data Flow for Resource Creation

```
Opcode in payload:  CREATE_BUFFER { id=5, size=32768, usage=VERTEX|STORAGE }
        │
        ▼
Executor (WASM):    reads opcode, extracts params, calls extern fn
        │
        │  gpuCreateBuffer(5, 32768, 0xA0)
        ▼
gpu.js:             creates actual WebGPU resource
        │
        │  device.createBuffer({ size: 32768, usage: ... })
        ▼
GPU:                buffer exists, ready for use
```

### Where to Put Mesh Generators

Given the architecture, there are 3 viable places for mesh generators:

| Location           | Payload Size         | When Runs   | Adds Code To  |
| ------------------ | -------------------- | ----------- | ------------- |
| **Compiler (Zig)** | ~400B (vertex data)  | Build time  | Compiler only |
| **gpu.js (JS)**    | ~10B (opcode+params) | Load time   | JS bundle     |
| **GPU (WGSL)**     | ~150B (shader code)  | First frame | Payload       |

**Decision Framework:**

1. **Standard meshes (cube, sphere, plane)** → Compiler (procedural shapes)
   - Compiler: simple, no runtime code changes
   - Deindexed output, vertex buffer only

2. **Classic test meshes (teapot, dragon)** → Compiler (static indexed meshes)
   - Pre-baked binary data via `@embedFile` (in `src/dsl_sjon/meshes/`)
   - Indexed output: separate vertex + index buffers (significant size savings)
   - Normals pre-computed in conversion script (`scripts/convert-meshes.mjs`)

3. **Large procedural data (particles, noise, heightmaps)** → GPU compute
   - WGSL compresses well
   - Runs in parallel
   - Uses existing compute infrastructure

4. **Small static data (<2KB)** → Compiler
   - Inline in payload
   - No runtime overhead

### Key Insight: Payload is Data, Not Code

The payload (.pngb) should be **declarative, not imperative**:

- **YES**: "create a buffer with these bytes" (data)
- **YES**: "run this WGSL shader" (GPU-executed code)
- **NO**: "generate cube vertices using this algorithm" (CPU-executed code)

The payload cannot contain executable code that runs on the CPU. It can only:

1. Contain static data (vertices, textures, parameters)
2. Reference WGSL code (executed by GPU, not payload)
3. Describe resources and their relationships

This means **compile-time generators cannot be "moved to the payload"** in a
literal sense. Instead, the choice is where the generator _runs_:

| Approach     | Generator Runs In | Payload Contains |
| ------------ | ----------------- | ---------------- |
| Compile-time | Compiler (Zig)    | Generated bytes  |
| Runtime JS   | gpu.js            | Opcode + params  |
| Runtime GPU  | GPU (WGSL)        | WGSL source      |

For the **runtime JS** approach, we would:

1. Add a new opcode like `FILL_CUBE_MESH { bufferId, size, format }`
2. Implement `_fillCubeMesh()` in gpu.js
3. Compiler emits the opcode instead of vertex bytes
4. Payload shrinks from ~400B to ~10B

This is viable because gpu.js already runs at load time and can have helper
functions.

