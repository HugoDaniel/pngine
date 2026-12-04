# The Executor WASM ↔ JS ABI (v1) — FROZEN

This document is the canonical specification of the interface between an
**embedded executor** (the WASM binary shipped inside a PNG payload) and the
**JS runtime** (`npm/pngine/src/gpu.js`, `gpu-resource-pass-commands.js`,
`loader.js`, `worker.js`, `worker-viewer.js`).

## Why this interface is frozen

A PNGine PNG is an immutable artifact: bytecode + its own interpreter, minted
once, expected to render forever. The PNGB payload format is locked at v0 *by
design* — payload evolution rides on the embedded executor, so the header never
needs to change. (The one exception, v1 for an executor-less guarded payload,
is decision D6 in the frame-program plan; change policy rule 6 below carries
it.) What CANNOT ride along is the other half of the contract: the
JS runtime is the moving part, and it must run **every executor ever shipped
inside a PNG**, forever.

Everything in this document is therefore append-only. The enforcement tests are
listed at the end; a change that trips one of them is presumed wrong — fix the
change, not the test.

## 1. ABI version

```
getAbiVersion() → u32
```

- Executors that **lack** this export are ABI **v1** (everything shipped before
  this document existed). JS must read it as `exports.getAbiVersion?.() ?? 1`.
- The version is a diagnostic and an escape hatch, not a license to change
  things: the change policy below is designed so it stays at 1.

## 2. Executor exports (frozen; additive-only)

| Export | Signature | Semantics |
| --- | --- | --- |
| `memory` | WebAssembly.Memory | Linear memory; all pointers below are offsets into it |
| `getBytecodePtr` | `() → u32` | Pointer where host writes the payload head (header + opcodes + tables) |
| `setBytecodeLen` | `(len: u32) → void` | Set after writing. **Silently clamps** to the binary's bytecode cap (standard builds: 2 MiB; micro: 16 KiB; binaries predating 2026-11: 256 KiB) |
| `getDataPtr` | `() → u32` | Pointer where host writes the data section (split mode) |
| `setDataLen` | `(len: u32) → void` | Set after writing. **Silently clamps** to the data cap (standard builds: 4 MiB; micro: 32 KiB; binaries predating 2026-11: 512 KiB). Never calling it (len stays 0) selects single-buffer mode — see §4 |
| `getBytecodeCapacity` | `() → u32` | Exact bytecode-input capacity of the binary, in bytes (`wasm_config.max_bytecode_kb * 1024`; standard builds 2,097,152, micro 16,384). Additive, so `getAbiVersion` stays 1. Absent on binaries older than 2026-11 — hosts feature-detect. A host that lacks it may fall back only to the legacy STANDARD cap (262,144); a custom build with another cap must export it or be loaded by its own host |
| `getDataCapacity` | `() → u32` | Exact data-section capacity of the binary, in bytes (`wasm_config.max_data_kb * 1024`; standard builds 4,194,304, micro 32,768). Same additive/fallback rule as `getBytecodeCapacity` (the legacy standard fallback is 524,288) |
| `getCommandPtr` | `() → u32` | Pointer to the command buffer |
| `getCommandLen` | `() → u32` | Reads the `total_len` u32 the executor wrote at `cmd[0..4]` — only valid after `init()`/`frame()` |
| `init` | `() → u32` | Parse header, emit resource-creation commands. `0` ok, `1` bytecode too short, `2` bad magic, `3` unsupported PNGB version |
| `frame` | `(time: f32, width: u32, height: u32) → u32` | Emit per-frame commands. `0` ok, `1` not initialized. Host must pass nonzero width/height |
| `getFrameCounter` | `() → u32` | Frames rendered since `init()` (drives ping-pong pool selection) |
| `setFrameCounter` | `(n: u32) → void` | Restore a saved counter around host-side ephemeral renders (thumbnails must not shift pool phase). Absent on pre-2026-08 binaries — hosts feature-detect |
| `getFrameCount` | `() → u32` | How many `define_frame`s `init()` indexed; `0` before a successful init. Absent on pre-2026-09 binaries — hosts feature-detect (the worker reports the historical `1` then) |
| `getFrameNameId` | `(index: u32) → u32` | The string-table id of frame `index`'s name (its `(frame :name …)`), in define order; `0xFFFFFFFF` past the count or before init. The host resolves it through the string table it already parses — the executor never handles a name. A u32 result crosses into JS as an i32, so that sentinel reads as `-1` until masked (`>>> 0`); the worker never reads it, iterating `getFrameCount()` instead |
| `setFrame` | `(index: u32) → u32` | Pin the frame `frame()` renders, by index; `0xFFFFFFFF` releases the pin. `0` ok, `1` not initialised, `2` out of range (the pin is left as it was). The pin is the executor's only frame selector besides "the first one" — the time-to-scene scheduler it once outranked was retired in 2026-11 (frame-program plan §8.1/D1) — and holds until the next `setFrame` or `init()`, which clears it. This is what `setFrame(p, name)` in the JS API lands on — before it, the frozen `frame(time, w, h)` signature left the executor running its first frame no matter what the host pinned |
| `getControlPtr` | `() → u32` | Address of the 65-entry f32 control table: slot 0 is `time`, slot `n` is the nth declared control (see §4.1). Additive, so `getAbiVersion` stays 1. Absent on pre-2026-11 binaries — hosts feature-detect it, as they do `getFrameCount` |
| `getAbiVersion` | `() → u32` | See §1. Absent on pre-2026-06 binaries |

Buffer caps are **per-binary** constants (`wasm_config` build options): the
standard executor ships 2 MiB bytecode / 4 MiB data / 64 KiB commands, and the
micro build shrinks them to 16 KiB / 32 KiB / 8 KiB. Binaries minted before
2026-11 carry the old standard 256 KiB / 512 KiB / 64 KiB pair. The ABI
constant is the *protocol*: lengths are clamped silently, never rejected.
`getBytecodeCapacity()` / `getDataCapacity()` report the exact pair for the
binary in hand; a host must prefer them when present. Their absence means the
binary predates the exports, and the only safe stock fallback is the legacy
**standard** pair above — it does not describe a custom build, whose nonstandard
caps cannot be derived from the ABI. Such a binary must be rebuilt to gain the
exports, or loaded by the host that knows its real capacities.

New exports may be added (JS reads them with optional chaining). Existing
exports may never change signature or semantics, and never be removed.

## 3. Executor imports / the host import object

**Release executors require zero host imports.** The debug-logging sites in
`wasm_entry.zig` are compiled out by default (comptime-gated on the `debug_log`
build option, off by default), so a shipped binary declares no
import section at all. Only a `-Ddebug-log` build declares the one optional
import:

```
env.log(ptr: u32, len: u32) → void    // debug text; declared ONLY under -Ddebug-log
```

The host (`loader.js getExecutorImports()`) provides a superset regardless:
`env.log`, `env.wasmInstantiate`, `env.wasmCall`, `env.wasmGetResult`.
Extra provided imports are harmless — WASM instantiation only resolves the
imports a module declares, and a module that declares *fewer* imports always
loads. (The pinned museum binaries predate the gate and still import `env.log`;
the host keeps providing it forever.)

**Policy:** the host-provided set may only **grow**. An executor may only
require imports that the *oldest supported runtime* already provides — which in
practice means: a new executor import requires shipping the JS that provides it
first, and accepting that older runtimes cannot run the new binaries (the
reverse — old binaries on new runtimes — must always work).

## 4. Host call protocol

Canonical implementation: `worker.js loadBytecode()` / `render()`.
`worker-viewer.js` mirrors it. The museum test replays it in Node.

0. **Capacity preflight (host, before every write).** Read the executor's own
   `getBytecodeCapacity()`/`getDataCapacity()` (fallback: the legacy standard
   262,144/524,288 when absent) and refuse a payload that does not fit:
   `executor-head-capacity: PNGB head is N bytes; executor capacity is CAP bytes`
   when `offsets.data > headCap`, and `executor-data-capacity: PNGB data
   section is N bytes; executor capacity is CAP bytes` when `offsets.wgsl -
   offsets.data > dataCap`. A single-buffer host that writes the whole file
   into the bytecode buffer checks the TOTAL length against the head cap and
   populates no data buffer. The refusal is the host's load error (a rejected
   load, not a new status code); `setBytecodeLen`/`setDataLen` keep clamping
   silently as this ABI says. `loader.js preflightPayload(parsed, exports,
   whole)` is the reference implementation. Without it the caps are not a
   boundary: an over-capacity write succeeds past the buffer and corrupts the
   next one, which is exactly what the clamped setters cannot detect.
1. `parsePayload(pngb)` (loader.js) → section offsets from the PNGB v0 header. It refuses non-ascending or out-of-buffer sections (`Invalid PNGB: malformed section geometry`) before returning any offset, so no caller subtracts or slices an unvalidated boundary; call `preflightPayload(parsed, executor.exports)` before writing a parsed payload into an executor (step 0 — `pngine/executor` and `pngine/dev` re-export it beside this parser).
2. Write `payload[0 .. offsets.data)` into memory at `getBytecodePtr()`;
   call `setBytecodeLen(offsets.data)`.
3. If `offsets.wgsl - offsets.data > 0`: write `payload[offsets.data ..
   offsets.wgsl)` at `getDataPtr()`; call `setDataLen(len)`.
   - **Single-buffer mode (frozen):** if `setDataLen` is never called, the
     executor reads the data section from the bytecode buffer instead
     (`data_in_bytecode`, wasm_entry.zig). Both modes are ABI.
4. `init()` — must return 0. Execute the command buffer:
   `execute(getCommandPtr())` (length is implicit in the buffer header).
5. Per frame: `frame(time, width, height)` — must return 0 — then
   `execute(getCommandPtr())`.

The command buffer is valid until the next `init()`/`frame()` call.

### Status codes

Nonzero means **do not execute this command buffer** — skip it and surface the
status (`worker-core.js render()` posts a deduped `gpu-error`). The set is
append-only; a host must treat an unknown nonzero the same way.

| Call | Code | Meaning |
| ---- | ---- | ------- |
| `init` | 1 | bytecode shorter than the v0 header |
| `init` | 2 | bad magic (not `PNGB`) |
| `init` | 3 | unsupported version |
| `init` | 4 | malformed header geometry — the executor offset+length overflows u32, the section offsets do not ascend (bytecode ≤ string table ≤ data section ≤ WGSL table), or a section lies past the buffer that should hold it (`wasm_entry.zig init`) |
| `init` | 5 | out-of-range id in resource creation |
| `init` | 6 | command buffer overflowed |
| `frame` | 1 | not initialised — `init()` was not called, or refused |
| `frame` | 2 | out-of-range id in the frame body |
| `frame` | 3 | command buffer overflowed |

### 4.1 Frame-program controls (added 2026-11; ABI stays 1)

The control table is 65 `f32` values in the executor's linear memory. Slot 0 is
`time`; slot `n` (1..64) is the nth `(control …)` declared by the document, in
declaration order. `getControlPtr()` returns the address of slot 0, and slot
`n` is the little-endian `f32` at `getControlPtr() + 4 * n`. The table is
static: the executor never grows its memory, so a host's `Float32Array` over
that address stays valid for the life of the instance.

`getControlPtr` is an **additive export**; `getAbiVersion` stays **1**, and a
host feature-detects the export the way it does `getFrameCount`.

A host that is not the JS runtime follows three rules:

1. **Write after `init()` and before `frame()`.** `init()` restores the
   authored defaults (payload load and device recovery both call it), so a
   write made before it is lost.
2. **Leave slot 0 alone.** `frame()` stores its `time` argument there before
   the frame body runs; a host sets time the way it always has, through
   `frame(time, w, h)`. A write to slot 0 is overwritten by the next frame.
3. **Apply the §9 handshake if the executor is not the payload's.** A payload
   whose header `has_guards` bit is set (below) must run on an executor that
   exports `getControlPtr`; otherwise refuse the load. A payload with its own
   embedded executor already satisfies this, and a payload whose `has_guards`
   bit is clear is safe on an older shared executor. The JS runtime's check is
   in `worker-core.js`'s `loadBytecode`.

After `init()` the table holds the authored defaults, so a host that wants to
show them reads the same address. A host that links the reference dispatcher
instead of running an executor calls `set_control(slot, value)` before the
frames; the slot rule is identical.

**The payload can name the controls.** Two header flag bits describe a
frame-program payload, and both are empty-means-absent:

| Bit | Flag | Meaning |
| --- | --- | --- |
| 5 | `has_control_names` (the plan's shorthand: `has_controls`) | The uniform-table section carries a control-name block after its bindings and the buffer-name block. |
| 6 | `has_guards` | The bytecode contains at least one of `define_control`, `write_controls`, `exec_if` or `exec_skip`. |

The control-name block is the uniform-table section's tail, after the
buffer-name block:

```
[control_count: u16]
[ name_string_id: u16 ] × control_count
```

Little-endian, in slot order: element 0 is slot 1, because slot 0 is `time` and
is never listed. A name id resolves through the payload's string table. A
reader that predates the block is count-bounded and stops at `binding_count`,
so it ignores these bytes; a payload with no controls writes no block and
leaves bit 5 clear, so it is byte-identical to pre-controls output. A slot
whose name did not fit the string table is RESERVED with the empty-string id:
it still counts for `control-inputs` and keeps its slot number, but it is not
addressable by name. An empty-string entry cannot be a control name (a control
name is a WGSL identifier), so it is unambiguous.

The block is read by hosts; the shipping executor never reads it. That is the
frontend-only-table rule in §7's change policy, with the uniform table as the
precedent, and it is why the payload grew without an ABI version bump. The
`has_guards` bit also selects PNGB version 1 for an executor-less payload
(rule 6); a payload with an embedded executor stays version 0.

**The payload can carry host-only uniform identities.** Header flag bit 8
(`has_uniform_identity`) marks a block in the **uniform-table section's tail**,
after the last legacy name block (texture names when present, else control
names, buffer names, or the bindings themselves). Its start is the cursor the
legacy uniform parser already has after its known blocks — no animation/limits
walker and no new header offset. It exists so a host can route a write by
`<buffer>:<path>` without guessing; the shipping executor never reads it, and a
pre-block reader stops at the last count it knows and ignores the unknown tail.
Its own declared length bounds it, so an unknown suffix after it is ignored.

```
Header (12 bytes)
  magic "PNID" (4) | version u8 = 1 | flags u8 = 0
  row_count u16 LE | section_length u32 LE
Rows (43 bytes each, fixed, sorted by derived qualified name)
  buffer_id u32 | group u8 | binding u8
  pool_tag u8 (0 none, 1 pooled) | pool_count u8
  buffer_name u16 | module u16 | binding_variable u16 | path u16
                                         (ids into the MAIN string table)
  offset u32 | size u32 | slice_offset u32 | slice_size u32
  layout_signature u64
  uniform_type u8 (the legacy UniformType encoding) | elem_count u8
  lowerer u8 (0 authored, 1 pass_hook, 2 mips_hook, 3 unknown_hook, 4 import)
```

Names are **main-string-table ids**, not a section-local pool: the compiler
interns any missing identity name after every legacy name, so existing string
ids and legacy records never renumber. `qualified_name` (`<buffer>:<path>`) and
`legacy_name` (`<path>`) are derived, never stored. An empty table writes zero
bytes and leaves bit 8 clear, so a document with no reflected uniforms is
byte-identical to pre-block output. `format.parse` exposes the block as an
optional `offset+length` without copying; `format.parseIdentitySection` decodes
the rows through the payload's string table or returns a typed error. Museum
payloads (flag clear) keep parsing through the unchanged paths.

Two rows may share one canonical name. The wire keeps **both row offsets** (a
duplicate is not collapsed to one); the conflict **kind is derived from the
pair by the reader with the compiler's ladder**, never carried on the wire —
`sliced_binding` when the slice offsets/sizes differ, `different_range` when
the physical offset or size differs, `incompatible_layout` when the leaf's
uniform type or element count differs, and `different_destination` when the
buffer id differs. Agreement on all of those is ONE destination: module,
binding variable, group/binding slot, pool tag, lowerer and `layout_signature`
are provenance, and the compiler deduplicates such a pair. A payload from an
older build that still carries the second row is read as the first
declaration's destination, exactly as today's compiler would have written it.
An older build can retain more than two rows for one name, so the reader folds
EVERY later row against the first: a leaf-equal repeat is ignored, and the
first physically disagreeing row is retained as the pair. A genuine conflict
on a third row therefore cannot hide behind an earlier provenance repeat.
It stays derived because the ruled **43-byte row has no spare field** for it
and adding one would change the budget's arithmetic. A reader that cannot
derive a kind because the leaf facts agree has one destination, not a
choose-between; when they disagree it has both sides and must not guess which
row wins.

**The payload can also carry general host layouts.** Header flag bit 9
(`has_layout_block`) marks a second block in the **uniform-table section's
tail, immediately after the identity block when present**. Its start is the
identity block's declared end, or the legacy uniform parser's cursor when bit 8
is clear; its own declared length bounds it. It is **host-only**: the shipping
executor never reads the uniform table, and a pre-block reader stops at the
last count it knows and ignores the unknown tail. A payload with no reflected
buffer binding writes zero bytes and leaves bit 9 clear, so it is byte-identical
to pre-block output.

The encoding was selected by measurement, not a threshold: over the complete
real example corpus (215 documents, 410 binding roots, 1,745 type instances),
the full instance tree came to 97,428 B and the deduplicated type-node table to
**58,144 B**; the type-node table wins by 39,284 B, including 39,366 B saved by
interning across 127 documents with repeated shapes. The type-node figure is
the actually emitted block, not a re-serialization; an empty block is zero
bytes. Both candidates, both corpora and the exact rule are in
`tests/fixtures/layout/block-sizes.json`
(schema 2); the reasoning is in
`docs/plans/vgpu/06-general-layout-packing.md`.

```
Header (16 bytes)
  magic "PNLB" (4) | version u8 = 1 | flags u8 = 0
  type_count u16 | leaf_count u16 | binding_count u16 | section_length u32
Type node (36 bytes, fixed; deduplicated by shape + typeName + attributes)
  kind u8 | scalar_kind u8 | flags u8 (bit 0 runtimeSized) | width u8
  member_count u16 | type_name_id u16
  size u32 | align u32 | stride u32 (0 none) | count u32 (0 none)
  columns u8 | rows u8 | attribute_align u16 (0 none) | attribute_size u32 (0 none)
  element_type u16 (0xFFFF none) | first_member u16 (0xFFFF none)
Member (8 bytes each)
  name_id u16 | type_node u16 | offset u32 (relative to the parent struct)
Leaf (8 bytes each)
  binding_index u16 | type_node u16 | offset u32 (absolute from the binding start)
Binding (12 bytes each)
  module_id u16 | variable_id u16 | group u8 | binding u8
  address_space u8 (0 uniform, 1 storage, 2 handle/unknown) | reserved u8
  root_type u16 | reserved u16
Names: count u16, then [length u16][UTF-8 bytes]
```

Names are **block-local**, so the block is self-contained and never renumbers
the payload's main string table. `kind` values are scalar/vector/matrix/struct/
array/atomic/unsupported; `scalar_kind` is none/f32/i32/u32/f16. An **unknown
kind tag is retained and reported as `unsupported` for its path/subtree, never
f32**; known sibling paths remain usable, and the raw tag survives a
parse→serialize round trip. An **unknown block version** is an explicit
`unsupported-version` result, never "absent". Every table is count- and
length-bounded: a member past its parent, a misaligned member, a dangling node
index, a duplicate member path, a duplicate binding, a cycle, a depth past 64,
a declared length past the section, and a truncated table are typed refusals.
The parser also proves each type node's natural shape, member order/alignment/
extent and `@align`/`@size` restatements once at decode, so a block that parses
valid is already the validated tree the packer consumes; a host that builds a
layout object itself must still use the public validating entry.
Nonzero reserved bytes (the header flags byte and both binding reserved fields)
and malformed UTF-8 in a name are also malformed: the readers reject rather
than accepting them and serializing different bytes, so a parse→serialize
round trip is byte-identical for every accepted block.
A storage struct that ends in a runtime-sized array has `size 0`; that is a
valid metadata shape (the array member carries `runtimeSized`), and the host
keeps using `writeBuffer` for it rather than pretending it has a whole-value
write.

**Binding-root offset is zero.** The binding row carries no root offset: the
root begins at the binding's physical base. Every other instance position is
derived from member offsets and array strides, and the parser validates the
derivation (members aligned and inside their parents; every leaf row's absolute
offset equals the traversal-computed offset). A host adds the identity row's
`slice_offset` (and the GPU binding's own base) to get the physical address; no
layout fact needs a per-instance root offset that the wire omits.

`format.parse` exposes the block as an optional `offset+length`
without copying; `format.parseLayoutBlock` decodes the typed tables. The JS
reader is `npm/pngine/src/layout-block.js`. Since VGPU-06 Task 4 the viewer,
worker and core profiles install it through `layout-runtime.js`;
`setUniform` packs every non-control write through the block's type node when
the flag is set, and a pre-block payload keeps the legacy converter. A path the
block reports unsupported refuses with that code, and a torn block refuses
rather than falling back to legacy records. Direct `createCommandDispatcher`
hosts install it with `setUniformLayouts(createUniformLayouts(bytecode,
parseUniformTable(bytecode).layout))`.

## 5. Command-buffer wire format

All integers little-endian. Pointers are u32 offsets into the executor's
`memory`.

```
Header (8 bytes):
  [total_len: u32]   total bytes including header
  [cmd_count: u16]   number of commands
  [flags: u16]       bit 0 = truncated; other bits reserved (0)

Then cmd_count commands:
  [opcode: u8] [args: fixed layout per opcode]
```

Magic resource IDs: `0xFFFF` = none/absent, `0xFFFE` = canvas swap-chain
texture.

`cmd_count` and `total_len` always describe the same commands: the buffer ends
exactly where the last WHOLE command ends. A command that does not fit is
dropped entirely, along with everything after it, and **flags bit 0** is set —
the payload wanted more commands than the 64 KB buffer holds (8 KB in the micro
executor). `init`/`frame` return a nonzero status in that case, so a conforming
host never executes a truncated buffer; the header stays honest anyway, so one
that ignores the status still reads no residue. (Earlier executors counted
commands the buffer had no room for, and a handler's operand reads ran past
`total_len` into the previous frame's bytes.)

### Opcode table (complete; sizes exclude the opcode byte)

| Op | Name | Argument layout | Size |
| --- | --- | --- | --- |
| 0x01 | create_buffer | `[id:u16][size:u32][usage:u16]` (usage = WebGPU GPUBufferUsage bits) | 8 |
| 0x02 | create_texture | `[id:u16][desc_ptr:u32][desc_len:u32]` → binary texture descriptor (§6.1) | 10 |
| 0x03 | create_sampler | `[id:u16][desc_ptr:u32][desc_len:u32]` → binary sampler descriptor (§6.1) | 10 |
| 0x04 | create_shader | `[id:u16][code_ptr:u32][code_len:u32]` → WGSL UTF-8 text | 10 |
| 0x05 | create_render_pipeline | `[id:u16][desc_ptr:u32][desc_len:u32]` → **JSON** descriptor (§6.2) | 10 |
| 0x06 | create_compute_pipeline | `[id:u16][desc_ptr:u32][desc_len:u32]` → binary (§6.3) | 10 |
| 0x07 | create_bind_group | `[id:u16][layout_id:u16][entries_ptr:u32][entries_len:u32]` → binary entries (§6.4). `layout_id` names two id spaces — see below | 12 |
| 0x08 | create_texture_view | `[id:u16][texture_id:u16][desc_ptr:u32][desc_len:u32]` | 12 |
| 0x09 | create_query_set | `[id:u16][desc_ptr:u32][desc_len:u32]` → `[type:u8 (1=timestamp, else occlusion)][count:u16]` | 10 |
| 0x0A | create_bind_group_layout | `[id:u16][desc_ptr:u32][desc_len:u32]` → **JSON** (GPUBindGroupLayoutDescriptor) | 10 |
| 0x0B | create_image_bitmap | `[id:u16][data_ptr:u32][data_len:u32]` → blob `[mime_len:u8][mime][image bytes]` (async in JS) | 10 |
| 0x0C | create_pipeline_layout | `[id:u16][desc_ptr:u32][desc_len:u32]` → **JSON** `{bindGroupLayouts:[bgl ids]}` | 10 |
| 0x0D | create_render_bundle | `[id:u16][desc_ptr:u32][desc_len:u32]` → binary bundle descriptor (§6.5) | 10 |
| 0x10 | begin_render_pass | `[color_id:u16][load:u8][store:u8][depth_id:u16][r:u8][g:u8][b:u8][a:u8][resolve_id:u16]` | 12 |
| 0x11 | begin_compute_pass | — | 0 |
| 0x12 | set_pipeline | `[id:u16]` | 2 |
| 0x13 | set_bind_group | `[slot:u8][id:u16]` | 3 |
| 0x14 | set_vertex_buffer | `[slot:u8][id:u16]` | 3 |
| 0x15 | draw | `[vtx:u32][inst:u32][first_vtx:u32][first_inst:u32]` | 16 |
| 0x16 | draw_indexed | `[idx:u32][inst:u32][first_idx:u32][base_vtx:i32][first_inst:u32]` | 20 |
| 0x17 | end_pass | — | 0 |
| 0x18 | dispatch | `[x:u32][y:u32][z:u32]` | 12 |
| 0x19 | set_index_buffer | `[id:u16][format:u8 (0=uint16, 1=uint32)]` | 3 |
| 0x1A | execute_bundles | `[count:u8][bundle_ids:u16 × count]` | 1+2n |
| 0x1B | begin_render_pass_mrt | `[count:u8]` then per attachment `[tex_id:u16][load:u8][store:u8][r:u8][g:u8][b:u8][a:u8]` then `[depth_id:u16]` | 1+8n+2 |
| 0x1C | draw_indirect | `[buffer_id:u16][offset:u32]` | 6 |
| 0x1D | draw_indexed_indirect | `[buffer_id:u16][offset:u32]` | 6 |
| 0x1E | dispatch_indirect | `[buffer_id:u16][offset:u32]` | 6 |
| 0x1F | set_viewport | `[x:u32][y:u32][w:u32][h:u32][min_depth:f32][max_depth:f32]` | 24 |
| 0x20 | write_buffer | `[id:u16][offset:u32][data_ptr:u32][data_len:u32]` | 14 |
| 0x21 | write_time_uniform | `[id:u16][offset:u32][size:u16]` — JS writes `Float32Array([time, w, h, w/h])` then `Uint32Array([frameCounter])` at byte 16, clamped to min(size, 20) | 8 |
| 0x22 | copy_buffer_to_buffer | `[src:u16][src_off:u32][dst:u16][dst_off:u32][size:u32]` | 16 |
| 0x23 | copy_texture_to_texture | `[src:u16][dst:u16][w:u16][h:u16]` (0 → canvas dims) | 8 |
| 0x24 | write_buffer_from_wasm | `[buffer_id:u16][buffer_off:u32][call_id:u32][size:u32]` | 14 |
| 0x25 | copy_external_image_to_texture | `[bitmap_id:u16][texture_id:u16][mip:u8][origin_x:u16][origin_y:u16][origin_z:u16]` | 11 |
| 0x26 | write_pointer_uniform | `[id:u16][offset:u32][size:u16]` — 12 floats of pointer state, clamped to min(size, 48) | 8 |
| 0x27 | resolve_query_set | `[qs_id:u16][first:u32][count:u32][dest_buf:u16][dest_off:u32]` | 16 |
| 0x28 | write_texture | `[id:u16][data_ptr:u32][data_len:u32][offset:u32][bytes_per_row:u32][rows_per_image:u32][mip_level:u32][origin_x:u32][origin_y:u32][origin_z:u32][aspect:u8][size_width:u32][size_height:u32][size_depth:u32][flags:u8]` — `data_len` is the full data-entry length; `offset` is relative to it. Flags: bit 0 bytes_per_row, bit 1 rows_per_image, bit 2 size present | 52 |
| 0x29 | copy_buffer_to_texture | `[texture_id:u16][buffer_id:u16][offset:u32][bytes_per_row:u32][rows_per_image:u32][mip_level:u32][origin_x:u32][origin_y:u32][origin_z:u32][aspect:u8][size_width:u32][size_height:u32][size_depth:u32][flags:u8]` — the buffer is the linear side; flags exactly as 0x28 | 46 |
| 0x2A | copy_texture_to_buffer | same 46-byte record as 0x29; the opcode alone selects the direction (texture is the linear source). A MAP_READ|COPY_DST destination schedules a byte readback after the matching submit | 46 |
| 0x2B | copy_texture_subresource | `[src_id:u16][dst_id:u16][src_mip:u32][src_origin_x:u32][src_origin_y:u32][src_origin_z:u32][src_aspect:u8][dst_mip:u32][dst_origin_x:u32][dst_origin_y:u32][dst_origin_z:u32][dst_aspect:u8][size_width:u32][size_height:u32][size_depth:u32][flags:u8]` — flags bit 0 = size present, every other bit must be zero; both endpoints are `GPUTexture`s the runtime holds, so there is no WASM pointer | 51 |
| 0x30 | init_wasm_module | `[module_id:u16][data_ptr:u32][data_len:u32]` (async in JS) | 10 |
| 0x31 | call_wasm_func | `[call_id:u16][module_id:u16][name_ptr:u32][name_len:u32][args_len:u8][args blob inline]` | 13+n |
| 0x4A | set_pass_timestamp_writes | `[qs_id:u16][begin_idx:u16][end_idx:u16]` | 6 |
| 0x4B | set_pass_occlusion_query_set | `[qs_id:u16]` | 2 |
| 0x4C | end_occlusion_query | — | 0 |
| 0x4D | begin_occlusion_query | `[query_index:u32]` | 4 |
| 0x4E | set_stencil_reference | `[reference:u32]` | 4 |
| 0x4F | set_scissor_rect | `[x:u32][y:u32][w:u32][h:u32]` | 16 |
| 0x50 | set_pass_depth_stencil_ops | `[depth_load:u8][depth_store:u8][stencil_load:u8][stencil_store:u8]` | 4 |
| 0x51 | set_blend_constant | `[r:f32][g:f32][b:f32][a:f32]` — the `constant`/`one-minus-constant` blend factor value | 16 |
| 0x52 | set_pass_clear_values | `[depth:f32][stencil:u32]` — pending depth/stencil clear, consumed by the next begin*Pass | 8 |
| 0x53 | begin_render_pass_f32 | `[color_id:u16][load:u8][store:u8][depth_id:u16][r:f32][g:f32][b:f32][a:f32][resolve_id:u16]` | 24 |
| 0x54 | begin_render_pass_mrt_f32 | `[count:u8]` then per attachment `[tex_id:u16][load:u8][store:u8][r:f32][g:f32][b:f32][a:f32]` then `[depth_id:u16]` | 1+20n+2 |
| 0x55 | begin_render_pass_views | `[color_count:u8]` then per attachment `[target:u16][load:u8][store:u8][r:f32][g:f32][b:f32][a:f32][resolve_target:u16]`, then `[depth_target:u16]` — targets use the shared attachment encoding below | 3+22n |
| 0xF0 | submit | — | 0 |
| 0xFF | end | — | 0 |

**`0x55` is additive; the legacy begin-pass records are untouched.**
`begin_render_pass_views` is the command record for a pass whose colour,
resolve or depth/stencil attachment names an explicit `(texture-view …)`; its
PNGB counterpart is `begin_render_pass_views = 0x81`. A pass with no explicit
view keeps the legacy begin-pass opcode and bytes, and no legacy decoder
reinterprets the new encoding.

### Attachment targets (shared by PNGB `0x81` and command `0x55`)

| Value | Meaning |
| --- | --- |
| `0xFFFF` | none — legal only in an optional position |
| `0xFFFE` | canvas — colour/resolve only; the depth position refuses it |
| `0x8000 \| view_id` | an explicit view id; the low 15 bits are the id |
| anything else | a texture id; the runtime uses that texture's **default** view |

`ATTACHMENT_VIEW_TAG = 0x8000` (`types/opcodes.zig`). The high bit is the
discriminator rather than a second byte per attachment: it mirrors
`BIND_GROUP_LAYOUT_TAG` (§6.4), costs no extra operand, and is safe only
because 0x81/0x55 are new. The tag is interpreted only by those two records. A
consumer resolves a tagged id in the explicit-view table (`txv` in the browser,
the stored `WGPUTextureView` in native) and an untagged id in the texture
space; it must never fall back to the other table, to the base texture, or to
the canvas. A missing or wrong-kind target is a named refusal before the pass
begins.

0x55's record is `3 + 22n` bytes: one count byte, 22 bytes per colour
attachment, and the trailing u16 depth target. The count is bounded to 8
before any field is read; a truncated or over-cap record is refused rather
than read past, and the decoder advances by exactly the computed width. A zero
colour count requires a depth target (a depth-only pass); a zero count with no
depth target is malformed. All integers and floats retain the command ABI's
little-endian rule.

Load op encoding: 0=load, 1=clear. Store op: 0=store, 1=discard.
The 0x40–0x49 gap and all other unassigned values are reserved **forever** —
never reuse a retired or skipped value.

**`0x2B` is additive; `0x23` is not retired.** A texture→texture copy with no
mip/origin/aspect/copy-size key still emits the legacy two-id `0x23` record and
its canvas-size fallback forever. `0x2B`'s flags byte exists because an
omitted size and an authored zero extent are different requests: bit 0 is
presence, bits 1–7 are reserved and must be zero (a decoder refuses them rather
than guessing). The shipping executor has no texture-descriptor table, so it
emits the fully explicit record; the browser, native and inspector runtimes
resolve both current descriptors and validate the copy before any encoder
call.

**0x10 and 0x1B are RETIRED, not removed.** They carry the colour clear value as
four `u8`s decoding `/255`, which quantizes to 1/255 and clamps to [0,1] — so an
out-of-gamut clear on a float target, legal WebGPU, arrived saturated. 0x53/0x54
carry four `f32`s instead. Since 3.0.0 the compiler emits only the
latter, but the JS decoders keep both under clause 1: this runtime has to run
every executor ever shipped, and a payload minted before the widening still
carries 0x10. Nothing new should emit the retired pair.

(0x52 was added with the authored depth/stencil clear values and was
missing from this table until 3.0.0 — the table said "complete" and had
been wrong about it for one opcode.)

`call_wasm_func` args blob (as emitted): `[arg_count:u8]` then per arg a
`[type:u8]` tag followed by that tag's value bytes. The blob is **variable
width** — four of the seven tags carry no value — and `args_len` covers the
whole blob, count byte included, so a zero-arg call sends `args_len` **1**, not
0.

| Tag | `WasmArgType` | Value bytes | Resolved by |
| --- | --- | --- | --- |
| 0x00 | `literal_f32` | 4 (f32 LE) | compiler |
| 0x01 | `canvas_width` | — | player, at call time |
| 0x02 | `canvas_height` | — | player, at call time |
| 0x03 | `time_total` | — | player, at call time |
| 0x04 | `literal_i32` | 4 (i32 LE) | compiler |
| 0x05 | `literal_u32` | 4 (u32 LE) | compiler |
| 0x06 | `time_delta` | — | player, at call time |

The executor forwards the blob verbatim with the runtime tags **unresolved**, so
`gpu.js decodeWasmArgs` is the single place a `(wasm-call …)`'s arguments are
actually built. An **unknown tag consumes zero value bytes and stops the walk**:
its width is precisely what is unknown, so no argument after it can be located
(`WasmArgType.valueByteSize`'s `_ => 0`, mirrored by `decodeWasmArgs`'s
`else break`). Cap: ≤ 32 args — see the next section. Pinned against the Zig
enum by `tests/npm/wasm-args-decode.test.js`.

**Unknown opcodes abort the buffer.** A command no JS sub-dispatcher claims
returns the `UNKNOWN_CMD` sentinel (`gpu.js`); `execute()` stops there and
reports `unknown GPU command 0x…` through the host's `onError`. It cannot do
otherwise — the operand width is exactly what is unknown, so advancing would
read operand bytes as opcodes. This is why opcodes are append-only, and why a
new opcode may only be *emitted* by executors that ship after the JS that
handles it (§7 clause 7). `mini.js`, whose flat player implements a subset by
design, `throw`s instead. Both refuse; neither skips.

### Frontend-enforced runtime caps

These limits are enforced by the compiler so a shipped PNG never trips them
silently. The first two are structural to the *default* executor rather than to
the wire format (`bytecode.DEFAULT_MAX_PASSES` / `bytecode.MAX_EXECUTE_BUNDLES`);
the third is part of the wire format itself; the fourth belongs to the NATIVE
backend and therefore points the other way. All of them are declared in
`src/bytecode/resource_limits.zig`, which also records which kind each is — a
wire fact, a WebGPU spec fact, or one runtime's statically-sized table.

- **≤ 32 passes per document.** The embedded executor stores pass ranges in a
  fixed `pass_ranges[32]` table (`wasm_config.max_passes`); a `define_pass`
  beyond index 32 is silently dropped at load. The reference dispatcher's pass
  map is unbounded, so an over-cap document renders under native `--frame`/tests
  but loses passes in browsers. The SJON emitter rejects `> 32` passes up front.
- **≤ 16 bundles per `execute_bundles`**
  (`wire_schema.repMaxOf(.execute_bundles)`, which `MAX_EXECUTE_BUNDLES` now
  derives from). The opcode decodes into a fixed `[16]u16` buffer in *both* the
  shipping executor and the reference dispatcher, and the SJON emitter rejects a
  pass listing more. Over-cap is **refused**, not read-and-discarded, so the
  decoders and `skipParams` can never disagree about where the command ends.
  A custom executor build may raise `max_passes`, but the bundle cap is fixed
  by the opcode layout.
- **Resource id budgets, held by the NATIVE backend** (`resource_limits.IdSpace`
  — 256 buffers / 256 textures / 256 texture views / 128 bind groups / 64
  samplers / 64 shader modules / 64 pipelines / 64 bind-group layouts / 64
  pipeline layouts). These are the sizes of `wgpu_native_gpu.zig`'s fixed
  arrays, so the divergence runs OPPOSITE to the pass cap above: the browser
  runtime has no such tables, and a document past one of them would load in a
  browser while `--frame` refuses it with `error.InvalidResourceId`. The emitter
  refuses it first, at the source line, naming the form and the number. The id
  spaces the native backend stubs (render bundles, query sets, image bitmaps,
  nested WASM) are capped only by the wire's u16.

- **≤ 32 args per `call_wasm_func`** (`wire_schema.repMaxOf(.call_wasm_func)`).
  Unlike the two above, over-cap here is not a silent drop but a **stream
  desync**: the count is one byte, so 33 encodes fine, and every consumer then
  resolves the overflow differently — `skipParams` and the reference dispatcher
  walk 32 args and read the surplus arg bytes as the next opcode. A 40-arg
  `(wasm-call …)` used to compile with exit 0 and crash `pngine inspect`. The
  emitter now rejects over-cap at the declaration; both decoders refuse such a
  stream (`RepCountOverCap` / the `malformed_body` latch) rather than resyncing
  on garbage.

The same reasoning applies to `begin_render_pass_mrt`'s ≤ 8 attachments, which
the emitter cannot exceed (it gathers into a fixed 8-slot array), so only the
decoders enforce it. A rep-group cap is a property of the **wire contract**, not
a per-consumer clamp: see `wire_schema.repMaxOf`.

## 6. Descriptor sub-formats

### 6.1 Binary tagged descriptors (texture, sampler)

```
[type_tag: u8] [field_count: u8] ( [field_id: u8] [value_type: u8] [value] )*
```

Value types (subset consumed by JS): `0x00`=u32 (4 bytes), `0x03`=array (entries
follow, bind-group only), `0x06`=u16 (2 bytes), `0x07`=enum (1 byte).
Unknown field IDs must be skipped by their value-type size — fields are
**append-only**.

Texture (tag 0x01): `0x01` width u32 · `0x02` height u32 · `0x03` depth u32 ·
`0x05` sampleCount u32 · `0x06` dimension enum (0=1d,1=2d,2=3d) · `0x07` format
enum (table below) · `0x08` usage enum (GPUTextureUsage bits) · `0x0A`
size-from-image-bitmap u16 (bitmap id). Omitting width AND height makes the
texture **canvas-bound** (tracks canvas size on resize).

Sampler (tag 0x02): `0x01` addressModeU · `0x02` addressModeV · `0x04`
magFilter · `0x05` minFilter · `0x09` compare — all enums:
filter 0=nearest,1=linear · address 0=clamp-to-edge,1=repeat,2=mirror-repeat ·
compare 0..7 = never,less,equal,less-equal,greater,not-equal,greater-equal,always.

Texture format enum (append-only): 0x00 rgba8unorm · 0x01 rgba8snorm ·
0x02 rgba8uint · 0x03 rgba8sint · 0x04 bgra8unorm · 0x05 rgba16float ·
0x06 rgba32float · 0x10 depth24plus · 0x11 depth24plus-stencil8 ·
0x12 depth32float · 0x20 r32float · 0x21 rg32float · 0x22 r32uint ·
0x30 r8unorm · 0x31 rg8unorm · 0x32 r16float · 0x33 rg16float ·
unknown → preferred canvas format.

### 6.2 Render pipeline descriptor (JSON)

UTF-8 JSON. Fields consumed by gpu.js (all others ignored — additions are
fine, removals/renames are not): `layoutId` (pipeline-layout id; absent/unknown
→ `"auto"`), `vertex.shader` (shader id, default 0), `vertex.entryPoint`
(default `"vs_main"`), `vertex.buffers` (GPUVertexBufferLayout[]), `primitive`
(default triangle-list), `depthStencil`, `multisample`, `fragment.shader`
(falls back to vertex shader), `fragment.entryPoint` (default `"fs_main"`),
`fragment.targets` (formats default to preferred canvas format), and the
**legacy** `fragment.targetFormat` / `"preferredCanvasFormat"` string — frozen,
must parse forever. No `fragment` → depth-only pipeline.

### 6.3 Compute pipeline descriptor (binary)

`[0x06][shader_id:u16][entry_len:u8][entry bytes][layout_id:u16?]` — trailing
layout_id optional; `0xFFFF` or absent → `"auto"`. Empty entry → `"main"`.

### 6.4 Bind group entries (binary tagged)

Tag 0x03; field `0x01` (enum) = group index; field `0x02` (array) =
`[entry_count:u8]` then per entry `[binding:u8][resource_type:u8][resource_id:u16]`
plus, for resource_type 0 only, `[offset:u32][size:u32]`.
Resource types: 0=buffer, 1=texture (view created at bind time), 2=sampler.

**`layout_id`'s two id spaces.** Bit 15 (`0x8000`,
`types/opcodes.zig BIND_GROUP_LAYOUT_TAG`) discriminates them:

| Bit 15 | Low 15 bits are | Authored as | Layout to use |
| --- | --- | --- | --- |
| 0 | a pipeline id | `:layout` naming a pipeline | `pipeline.getBindGroupLayout(group_index)` |
| 1 | a `create_bind_group_layout` id (0x0A) | `:layout` naming a `(bind-group-layout …)` | that layout object |

Both spaces are numbered from 0, so the bit is the *only* thing separating them.
A consumer must resolve in the space the bit names and **must not fall back to
the other one**: WebGPU makes an auto-derived layout exclusive to the pipeline
that derived it, and an explicitly created layout incompatible with any
`layout:"auto"` pipeline, so substituting either for the other yields a bind
group the driver rejects at draw time. If the named id does not resolve, skip
creating the bind group — do not guess.

The tag is *set* only for bind groups that name an explicit layout, so payloads
without one are byte-identical to those emitted before it existed. A payload
that does use one requires a runtime new enough to read the bit: the executor
travels inside the PNG, but `gpu.js` does not, so such a payload loaded by an
npm runtime that predates this change (≤ 2.1.0) resolves the tagged id in the
pipeline space, finds nothing, and loses that bind group. That is the one
backward-compatibility cost of the fix, and it is paid only by documents whose
bind group's `:layout` names an explicit `(bind-group-layout …)`.

### 6.5 Render bundle descriptor (binary)

`[cf_count:u8][color_formats:u8 × n (0 entries → preferred canvas, LEGACY)]`
`[ds_format:u8 (0xFF=none)][sample_count:u8][pipeline_id:u16]`
`[bg_count:u8][bg_ids:u16 × n][vb_count:u8][vb_ids:u16 × n]`
`[has_ib:u8][ib_id:u16?][draw_type:u8 (1=indexed)]`
then draw args: indexed `[idx:u32][inst:u32][first:u32][base_vtx:i32][first_inst:u32]`,
else `[vtx:u32][inst:u32][first_vtx:u32][first_inst:u32]`.

`cf_count` 0 is **legacy-only**. `GPURenderPassLayout.colorFormats` is required,
and `(render-bundle …)`'s `:color-formats` became required with it in 3.0.0
(`:min-len 1`), so the current compiler cannot mint a count-0 descriptor. JS
keeps decoding it as the preferred canvas format under clause 2 — existing
layouts parse forever — which is also why the frontend refuses an empty list
rather than encoding it: on this wire an authored `[]` and the sentinel are the
same byte, and one of them means "guess".

## 7. Change policy

1. **Opcodes are append-only.** Never renumber, never reuse a value (including
   reserved gaps), never change an existing layout. New data → new opcode or a
   new descriptor field ID.
2. **Descriptor layouts are immutable.** New binary fields get new field IDs
   (readers skip unknown IDs by value-type size). New JSON fields are additive;
   existing fields — including legacy ones — parse forever.
3. **Exports are additive-only**; JS reads new exports via optional chaining.
4. **The host import set may only grow** (§3).
5. **Museum fixtures are append-only** (`tests/npm/fixtures/abi/*`). If a JS
   change breaks a pinned golden, the change is presumed wrong. Overriding
   requires `--force` on the regen script plus a commit message arguing
   semantic equivalence.
6. **PNGB stays v0, with one exception: an executor-less payload whose
   `has_guards` bit is set is written as v1** (frame-program plan, decision
   D6). A payload WITHOUT an embedded executor runs on a shared executor the
   PNG never shipped with, and one that predates frame programs treats each
   guard instruction as a no-op and reads its operands as instructions —
   garbage, silently. The runtime's load-time handshake refuses that pairing,
   but a runtime from before the handshake cannot be taught it; the version
   field is the one thing such a runtime checks, so v1 makes it throw
   "Unsupported PNGB version" instead of rendering garbage. The cost D6
   names: every reader of the field accepts 0 and 1 (`format.versionSupported`
   in Zig; the version gates in `loader.js`, `viewer-init.js`, and
   `wasm_entry.zig`'s `init`, which is the shared executor such payloads run
   on), and the value depends on whether an executor is embedded — the embed
   path re-serializes through the one header builder, which resets a guarded
   compile to v0, so an old viewer keeps rendering a guarded PNG with its
   time guards working and its controls at their defaults. Payload evolution
   otherwise = embedded executor evolution. A
   *frontend-only* table — one parsed by `gpu.js` / native / `js_codegen` but
   NEVER by the shipping wasm executor (the uniform table is the original
   precedent) — may still grow the payload without touching the ABI, provided:
   (a) it uses the header's spare capacity in place — a free `flags` bit + the
   `reserved [3]u8` (a u24 offset), never a repacked or moved field (the 40-byte
   header is frozen); (b) **empty ⟹ absent**: an empty table serializes to ZERO
   bytes with the flag clear and `reserved` `{0,0,0}`, so every payload that
   doesn't use the feature stays byte-for-byte identical (museum + goldens hold
   by construction); (c) the shipping executor stays blind to it (pinned by a
   corpus survival case). The device-limits table
   (`has_device_limits` = flags bit 2, `reserved` @9–11 = u24 LE offset, table
   appended after the animation table) is the worked example — zero executor
   bytes, zero museum churn, PNGB still v0. The buffer-name block
   (`has_buffer_names` = flags bit 4) is the second, and it shows the cheaper
   shape: it needs no `reserved` offset at all, because it sits at the tail of
   the uniform-table section, which the header already bounds and which both
   pre-block readers stop reading at `binding_count`. A free bit is enough
   when the table can live inside a bounded section; empty ⟹ no block, so a
   document with no buffers is byte-identical. Executor blindness is pinned
   the corpus way — every example compiles with the block and runs through its
   embedded executor in `tests/npm/write-buffer.test.js`'s sweep, and the
   goldens hold.
7. New executors may only emit opcodes/descriptors the *already-shipped* JS
   understands; ship the JS first (see the unknown-opcode rule in §5).
8. **The command stream is create-only, and stays that way.** There are 13
   create opcodes and no destroy/release/free of any kind. This is a decision,
   not a gap: resource lifetime is scoped to the DEVICE, and the release
   mechanism is whole-device teardown (`gpu.destroy()` + `device.destroy()`, or
   the payload reload that replaces the dispatcher outright). A payload cannot
   free an individual resource because a payload is *data* — it describes what
   exists, not a sequence of allocations to be balanced.

   The consequences are load-bearing rather than theoretical, so both are
   gated. A `create_*` opcode reaching bytecode the runtime REPLAYS — past the
   first `define_frame`, or inside a `define_pass` body — emits a create
   command every frame forever with nothing to balance it; nothing in
   `wasm_entry.zig` prevents that, so `tests/zig/sjon_golden.zig` scans for it
   and `tests/npm/frame-purity.test.js` asserts the same property through the
   real JS dispatcher. And because JS discipline is the *only* line of defence,
   every create handler carries an id guard.

   Adding a destroy opcode was considered and **rejected**: it would put
   resource lifetime in the payload, where a malformed or hostile stream could
   free a resource still bound by a later command, and it buys nothing the
   device-scoped model does not already give. Revisiting it is an ABI event
   under clause 1, not an implementation detail.
9. **`exec_pass_once` means once per loaded payload, per pass id.** An
   `(init …)` step lowers to this opcode, so it is how every document seeds its
   buffers — spawn particles, fill a heightmap, upload a mesh. The executor
   records which pass ids have run (`pass_executed_once`, cleared by `init()`);
   the reference dispatcher records the same in `Dispatcher.executed_once`.
   Three consequences follow, and hosts may rely on all three:

   - **`setFrameCounter` does not re-arm an init pass.** The counter is the
     ping-pong pool phase and nothing else (§2), so restoring a saved 0 around
     a thumbnail render must not re-seed the scene.
   - **A duplicated `:init` entry runs once in total**, not once per listing.
     The compiler refuses to emit that shape at all — a document
     asking for two runs is rejected rather than given one — but the executor
     still has to uphold it: a payload is bytes from the internet, and nothing
     makes them the compiler's bytes. Two frames sharing an init pass is the
     legal form of the same thing, and runs once in whichever frame renders
     first.
   - **The only re-arm is `init()`** — loading a payload. An editor recompile
     re-seeds; seeking, pausing and stopping do not.

   Earlier shipping executors keyed once-ness off `frame_counter == 0`,
   which satisfied none of the three: a restored counter of 0 re-ran every init
   pass, duplicated entries ran once *each*, and a counter driven forward before
   the first frame skipped them permanently. Changing it was a deliberate
   behaviour change to a frozen export, on three grounds — `frame()`'s
   documented contract never mentioned the counter, `setFrameCounter`'s
   explicitly promised the opposite of what it did, and the two executors
   disagreed about the same payload, which is the one thing this document
   exists to prevent.

## 8. Enforcement map

| Clause | Guard |
| --- | --- |
| Opcode values / header layout / descriptor enums never change at the source | `tests/zig/executor/command_buffer_test.zig` "ABI freeze" tests (rides `zig build test-executor` / `test-standalone`) |
| Export/import surface of shipped binaries never regresses | `tests/npm/abi-surface.test.js` vs `tests/npm/fixtures/abi/*/manifest.json` |
| Current `getExecutorImports()` can instantiate every pinned binary | `abi-surface.test.js` forever-instantiation check |
| Real dispatcher still runs every pinned executor's command stream identically | `tests/npm/abi-museum.test.js` vs `tests/npm/fixtures/abi/*/golden/*.log` |
| New pins are recorded, never mutated | `scripts/gen-abi-fixtures.mjs --gen vN` (refuses to overwrite) |
| No `create_*` opcode reaches replayed bytecode (clause 8) | `tests/zig/sjon_golden.zig` "no fixture creates a GPU resource in replayed bytecode" (bytecode scan) + `tests/npm/frame-purity.test.js` (JS dispatcher call log over the freshly compiled `examples/**` corpus) |
| `exec_pass_once` runs once per `init()`, per pass id (clause 9) | `tests/zig/executor/wasm_entry_once_test.zig` (shipping executor, via the command buffer's `cmd_count`) + `tests/zig/executor/reexecution_test.zig` (reference dispatcher, via the MockGPU call log) |
| `cmd_count`/`total_len` describe the same commands; overflow is reported, never hidden | `tests/zig/executor/command_buffer_test.zig` truncation tests + `tests/zig/executor/wasm_entry_malformed_test.zig` (a frame past the buffer, over both the all-plugins and core-only executor) |
| The executor allocates nothing — no `memory.grow` in any shipped variant | `scripts/check-executor-static.mjs` (rides `zig build drift`) |

There is **no** runtime check that the JS switch covers every opcode an
executor emits. Know what the museum does and does not give you here: generation
v1 pins three payloads (`simple_triangle`, `uniform_access`,
`pass_compute_rainbow`), v2 adds the runtime texture write (`texture_write_2d`,
command 0x28), v3 adds the two buffer↔texture encoder copies
(`texture_copy_buffer_to_texture` / `texture_copy_texture_to_buffer`, commands
0x29/0x2A), v4 adds the legacy whole-texture copy and the subresource copy
(`test_copy_texture` / `texture_copy_subresource`, commands 0x23/0x2B), and v5
adds the attachment-view render pass (`attachment_view_mip`, command 0x55), so it
proves *those* streams replay identically forever — it is a
regression net, not an opcode-coverage matrix. Nothing in it emits
`init_wasm_module`/`call_wasm_func`, for instance. Opcode-by-opcode
agreement between the Zig emitter and the JS dispatchers comes from
`tests/npm/command-buffer-widths.test.js` — which drives every command through
the real sub-dispatchers and checks the width each returns against the Zig
emitter — and whole-corpus replay from `frame-purity.test.js`.

When adding an opcode, add it to the JS dispatchers, the Zig freeze test, the
widths test, this document, and pin a new fixture generation exercising it.
