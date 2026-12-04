# VGPU-08 Task 3 — the claim's scope: which shapes are proven, and how the form is classified

**Status:** complete. The byte-identity claim is now pinned to **six** document
shapes against their committed `_hand.sjon` twins, the runtime-sized-array
shape is recorded as **not covered** with its named refusal, and
`:auto-uniforms` is classified **pure emitter inference** with an explicit
empty-registry gate.

- Worktree: `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`
- Start head: `96f2458a` (the parent's Task 2 record commit on top of the
  brief's `c8d987e0`; the tree was clean)
- Commits:
  - `a56a0d5d` — `test(sjon): pin the VGPU-08 :auto-uniforms scope and
    refusals` (the four new pairs, eight new golden traces, nine invalid
    fixtures, the missing-location refusal, the classification gate,
    the measure refresh)
  - `248b3055` — `docs(control): record the VGPU-08 Task 3 scope and
    classification` (plan record, `docs/sjon-reference.md`, the Task 2 report
    update)
  - this report commit (hash reported in the reply)
- Plan: `docs/plans/vgpu/08-compile-time-resource-inference.md`; the durable
  record is its "Implementation record (Task 3 scope, 2026-11-28)".
- No GPU was touched: every number below is bytecode identity or a
  compiler refusal. No pixel claim is made.

## 1. The byte-identity scope table

All comparisons are raw PNGB payloads (whole file, both directions), not
normalised traces. The synthetic name is ordinary authoring vocabulary — each
twin spells it — so no normalisation was needed or used. `sha256` is over
`pngine compile` output from a CLI rebuilt at the final code commit.

| Shape | Twin → inferred (bytes) | Twin sha256 | Inferred sha256 | Result |
|---|---|---|---|---|
| One inferred 64 B slot, one pipeline (canonical) | `inferred_uniforms_hand` → `inferred_uniforms` (893) | `25148eff68eabb0d0fcbe3556c9bc0f2ba966792c037ff2ef8780f3beefe5d39` | same | **covered** |
| Explicit claim at (0,0) + one inferred slot (escape hatch) | `inferred_uniforms_claimed_hand` → `inferred_uniforms_claimed` (1,095) | `383f74149e42bb631027d2457f72ad39cb6d917eefd092bd209433833f25446c` | same | **covered** |
| Two uniform slots inferred in one group | `inferred_uniforms_two_slots_hand` → `inferred_uniforms_two_slots` (1,109) | `1dd20837ae43feea720d92f5e350df72a40265cee14d2cdaae8b677e583d7980` | same | **covered** |
| One slot shared by two pipelines | `inferred_uniforms_shared_slot_hand` → `inferred_uniforms_shared_slot` (664) | `9d848fdc332b9f2fd0aa17060a25192b9ba3aa38d971ce98ae5648fc46f47356` | same | **covered** |
| Struct with an `@align(16)` padding gap | `inferred_uniforms_padding_hand` → `inferred_uniforms_padding` (1,017) | `bd048606c15c4aea41089fb312f3ae99e321ad18ae23b19ef5ec7a0204fb29a8` | same | **covered** |
| One slot reached by vertex and fragment of one module | `inferred_uniforms_two_stages_hand` → `inferred_uniforms_two_stages` (876) | `44b0436097f893a3f388adca0a9a583199b601e3a252caccc522d546db37d7cd` | same | **covered** |
| Runtime-sized array member in a uniform block | no valid ordinary twin exists | — | — | **not covered** |

### What each row actually proves

- **Two slots.** The plan emits the synthesized buffers in ascending binding
  order (`auto_uniforms__g0_b0` 64 B, `auto_uniforms__g0_b1` 16 B) and the
  entries in the same order; the twin declares exactly those four forms. The
  golden trace records both `create_buffer` calls and one two-entry group.
- **Shared slot.** Two modules with the same `Cam` layout each reach
  `@group(0) @binding(0)`, and both passes bind one layout-less group. The
  inference aggregates the slot to **one** 64 B buffer; the derived-bind-group
  path still emits one group instance per pipeline. The twin declares one
  buffer and the same group; the trace shows one `create_buffer` and two
  `create_bind_group` calls with the same entries fingerprint.
- **Padding.** `struct Padded { a: f32, @align(16) b: f32 }` reflects as
  `a@0`, `b@16`, size 32, alignment 16. The inferred buffer is 32 B and the
  golden records `create_buffer id=0 size=32`; the twin writes `:size 32`.
  A member-size sum (8/20) or another rounding would differ, so the raw byte
  match pins the reflected layout decision.
- **Two stages.** The same slot is a fact for both the vertex and fragment
  entry of one module. Aggregation yields one buffer, one entry and one join
  mark; the twin declares one buffer. A duplicate per-stage buffer or entry
  would change the payload.
- **Runtime array.** The reflector accepts `struct Data { values: array<vec4f> }`
  in `var<uniform>` (wgslender does not reject it here) and reports layout size
  **0**. `:auto-uniforms` refuses with `auto_uniforms_unfixed_size` before
  emitting anything: there is no fixed size to synthesize, and an ordinary
  twin would have to guess one. **No byte claim is made.**

The six covered rows are also gated in `tests/zig/sjon_golden.zig`
(`:auto-uniforms: the four scope shapes compile byte-identically to their
twins` and the trace-body pair test), so a twin and its inferred document
cannot drift while both individual goldens stay green.

## 2. Classification (TDD step 6)

**Decision: pure emitter inference, not a lowering hook.**

Reason: `:auto-uniforms` is a key on the core `(bind-group …)` form. It has no
`:lowering` clause, no hook id, and no sugar form; the emitter synthesizes the
ordinary `(buffer …)` and `(entry …)` forms directly. It therefore has **no
row** in `schema/sugar-ledger.mjs`; the drift gate still derives 10 sugar
forms / 36 keys / 25 twins and passes.

**Gate that fails if the classification is wrong:**
`tests/zig/sjon_core.zig` → `:auto-uniforms is core inference, not a lowering
hook`. It runs the same `verdictOf` the empty-registry corpus sweep uses,
which requires:

1. the document compiles with an EMPTY `LoweringRegistry`;
2. its empty-registry payload is byte-identical to the ordinary compile; and
3. the verdict is `.core` (`expectEqual(Verdict.core, …)`).

If the key became a hook, the empty run would reject with
`lowering_hook_missing` and `verdictOf` would return `.sugar` (or an error),
failing the test. The test also asserts the fixture actually contains
`:auto-uniforms true` and no `:lowering`, so it cannot pass vacuously.

`zig build test-core` reports **175 core / 52 sugar across 227 fixtures**
(was 167/52/219 before this task's eight new core examples).

## 3. Invalid corpus (TDD step 5)

The plan's nine shapes, plus the refusal boundary's own cases. "Plan's named
code" is read literally: the two vertex/WGSL families are located `.wgsl`
diagnostics with no numeric code (the existing R1 convention); the
`:auto-uniforms` family carries the `auto_uniforms_*` codes.

| Plan shape / boundary case | Fixture | Refusal |
|---|---|---|
| Wrong WGSL attribute type | `vertex_format_mismatch.sjon` (pre-existing) | `ValidationError`, `.wgsl`: "declares a uint-class :format 'uint32x4' but the shader reads it as vec4<f32>"; no code |
| Missing location | **new** `vertex_input_missing_location.sjon` | `ValidationError`, `.wgsl`: "input 'pos' has neither @location nor @builtin — WebGPU cannot provide it"; no code. wgslender's validator accepts this shape, so the emitter now refuses it (`checkVertexAttributes`) |
| Duplicate location | **new** `vertex_input_duplicate_location.sjon` | `ValidationError` from WGSL validation: "duplicate input @location(0)"; no code |
| Raw bytes with no layout | **new** `vertex_location_no_layout.sjon` | `ValidationError`, `.wgsl`: "reads @location(0) but no vertex-buffer attribute provides it"; no code |
| Multiple candidate buffers | no vertex-inference form ships | **not applicable**. The uniform analogue is `auto_uniforms_join_cap.sjon` → `auto_uniforms_join_cap` (9 distinct destinations, 8-way cap), and `auto_uniforms_join_cap_repeat.sjon` → the same code with a true distinct count |
| Explicit-plus-inferred conflict | `inferred_uniforms_claimed.sjon` | **not a refusal by design**: explicit entries claim their slots before inference; no slot is declared twice, and the pair is byte-identical. Genuinely incompatible explicit bindings still refuse at the existing R1 codes (`address_space_mismatch`, `uniform_too_small_for_struct`) |
| Generated-name collision | `auto_uniforms_name_collision.sjon` | `auto_uniforms_name_collision` |
| A group that would prune empty | **new** `auto_uniforms_empty.sjon` | `auto_uniforms_empty`. The ordinary forms remain covered by `prune_unused_empties_group.sjon` (explicit prune) and `derived_group_empties_below_reach.sjon` (derived instance) |
| Boundary: reached sampling handle | `auto_uniforms_sampled_handle.sjon` | `auto_uniforms_unsupported_binding` |
| Boundary: alignment-only variant | `auto_uniforms_alignment_conflict.sjon` | `auto_uniforms_layout_conflict` |
| Boundary: member-layout-only variant | `auto_uniforms_member_layout_conflict.sjon` | `auto_uniforms_layout_conflict` |
| Boundary: repeated past-cap destination | `auto_uniforms_join_cap_repeat.sjon` | `auto_uniforms_join_cap` (count deduplicated) |
| Boundary: storage binding | **new** `auto_uniforms_unsupported_binding.sjon` | `auto_uniforms_unsupported_binding` |
| Boundary: below the 16 B uniform floor | **new** `auto_uniforms_too_small.sjon` | `auto_uniforms_too_small` (4 B) |
| Boundary: above the 64 KiB table bound | **new** `auto_uniforms_too_large.sjon` | `auto_uniforms_too_large` (65,552 B) |
| Boundary: explicit `(bind-group-layout …)` | **new** `auto_uniforms_explicit_layout.sjon` | `auto_uniforms_explicit_layout` |
| Boundary: runtime-sized array member | **new** `auto_uniforms_runtime_array.sjon` | `auto_uniforms_unfixed_size` (reflected size 0) |

The internal `auto_uniforms_unreflected`, `auto_uniforms_lowered` and
`auto_uniforms_unplanned` remain loud last-resort misses; they have no
user-writable fixture by design. All new fixtures are in the `invalid_fixtures`
table, and the `:auto-uniforms` codes are also pinned (code, located span, and
message needles) by `VGPU-08: an :auto-uniforms refusal names its code, slot
and limiting fact`. The vertex shapes are pinned by the corpus table and by
the WGSL-domain diagnostic cases.

## 4. The record

- `docs/plans/vgpu/08-compile-time-resource-inference.md` gained
  "Implementation record (Task 3 scope, 2026-11-28)": the scope table, the
  classification decision and gate, the corpus table, and the gate summary.
- `docs/sjon-reference.md`'s `:auto-uniforms` bullet now names the six tested
  shapes, says the claim is not general, and records the runtime-array refusal.
- `.agent/control/task-p08-t2-report.md`'s "Byte-identity scope" section got a
  Task 3 update resolving each previously-uncovered row to covered or
  refused, without rewriting the Task 2 history.

No sentence claims arbitrary hand authoring order, the allowed
eight-destination side of the join cap, or pixel equivalence.

## Gates (final tree)

All from the worktree root, `ulimit -c 0`, cache `/var/tmp/zigcache-pngine`:

| Command | Result |
|---|---|
| `node --test tests/npm/*.test.js` | **exit 0** — 2,968 tests, 2,963 pass, 0 fail, 5 skipped |
| `npm run test:types` | **exit 0** — tsc clean; 11 snapshot families, 6 sidecars, 45 agreement cases |
| `zig build test-standalone --summary all` | **exit 0** — 104/104 steps, 1,835/1,835 tests; sjon 501, sjon-golden 20, sjon-invalid 26, core 3 |
| `zig build drift` | **exit 0** — `compile-inference table is current`; `check-sugar-ledger: OK` (10 forms / 36 keys / 25 twins); `check-sjon-reference: OK` (83 forms / 305 keys); `check-doc-fences: OK` (80 fences) |

Additional targeted evidence:

- `zig build test-sjon-golden` — 20/20 (was 18; +2 pair tests).
- `zig build test-core` — 3/3; prints `175 core / 52 sugar across 227 fixtures`.
- The CLI was rebuilt (`zig build`) **before** every refusal spot-check. All
  nine new invalid fixtures returned their expected codes/messages, and all
  six pairs produced identical `sha256` on both sides.
- One transient: the first `zig build drift` reported the committed
  `tests/fixtures/vgpu-init-*` payloads as a failed comparison; a direct
  compile+cmp of `image-failure.pngb` matched byte-for-byte, and the rerun
  after `measure-compile-inference.mjs --write` was green. This is the same
  transient the Task 2 report recorded.

## Changed files

| Commit | Files |
|---|---|
| `a56a0d5d` | `src/dsl_sjon/Emitter.zig` (unattributed vertex input now refuses); `build.zig`, `tests/zig/sjon_invalid.zig` (nine fixtures + diag cases); `tests/zig/sjon_core.zig` (explicit classification gate); `tests/zig/sjon_golden.zig` (four byte/trace pair tests); eight `examples/inferred_uniforms_*` documents; nine `examples/invalid/*.sjon`; eight `tests/zig/golden/*.trace`; `tests/fixtures/vgpu-compile-inference-v1.json` (227 valid / 362 invalid) |
| `248b3055` | `docs/plans/vgpu/08-compile-time-resource-inference.md`, `docs/sjon-reference.md`, `.agent/control/task-p08-t2-report.md` |

## Risks / limits

- **No falsifying shape failed.** All four added valid shapes are byte-identical;
  the runtime array is the one recorded impossible shape, and it refuses rather
  than pretending a size exists.
- The "multiple candidate buffers" and "explicit-plus-inferred conflict" plan
  rows are not applicable to the shipped Slice B (there is no vertex inference,
  and an explicit claim is the escape hatch, not a conflict). They are reported
  as such rather than forced into a fake fixture.
- The missing-location refusal is a narrow production change in the existing
  vertex-attribute check. It is covered by the invalid corpus and the
  WGSL-domain diagnostic case; it does not touch the wire or any valid document
  in the corpus (the full standalone suite is green).
- Byte identity remains a closed list of six shapes. The allowed side of the
  8-way join, arbitrary authored buffer order, minified shaders, and pixels
  remain unclaimed.
- GitNexus graph coverage was unavailable in this session (no GitNexus MCP
  tools/resources and no `.gitnexus` index in the worktree); impact was checked
  by source search/reading of the emitter's vertex-check, auto-uniforms and
  golden paths. No graph refresh was run.
