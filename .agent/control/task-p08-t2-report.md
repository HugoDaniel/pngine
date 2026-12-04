# VGPU-08 Task 2 — twins first, then the one derivation the measurement proves

**Status:** complete. The four ordinary-form twins and their goldens were pinned
at `8658cda9`, before any `:auto-uniforms` code existed; the narrow derivation,
its two named refusals, the escape hatch, the schema exports and the core
classification landed at `b0785da4`. All four mandated gates pass on the final
tree.

- Worktree: `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`
- Base: `61799bce` (clean)
- Commits:
  - `8658cda9` — the twins + goldens + measurement-artifact refresh (2026-11-28 18:39:33 +0000)
  - `b0785da4` — `:auto-uniforms` implementation, tests, schema/exports, examples (2026-11-28 19:15:34 +0000)
- Plan: `docs/plans/vgpu/08-compile-time-resource-inference.md`
- Measurement fixed at `e8d74b42`: the narrow all-or-nothing `:auto-uniforms`
  row is `complete-derivation`; the general multi-resource row is
  `partial-derivation` and was not built.

## What was built (and what was not)

One opt-in key on the core `(bind-group …)` form:

```sjon
(bind-group :name scene :group 0 :auto-uniforms true)
```

For every reflected fixed-size uniform binding at the group's `:group` that an
entry point of a binding pipeline statically reaches and no explicit
`(entry …)` claims, the emitter synthesizes the ordinary pair:

```sjon
(buffer :name auto_uniforms__g<group>_b<binding> :size <reflected layout size> :usage [uniform copy-dst])
(entry :binding <binding> :buffer auto_uniforms__g<group>_b<binding>)
```

Explicit entries win before inference looks at a slot. The buffers are emitted
directly after the authored buffer phase (so the synthesized id and create
order match a hand-written buffer), and the entries are appended to the group's
entry list before pruning, reach joining, metadata harvesting and descriptor
encoding — one `GroupEntry` list drives both the authored and derived paths.

Not built: general texture/sampler/storage synthesis, runtime resource
management, vertex-layout inference, or any wire/opcode change. An unclaimed
reachable non-uniform/non-fixed-size binding is refused; so are a name
collision, an explicit `(bind-group-layout …)` as `:layout`, and an
`auto-uniforms` group emitted by a lowering hook (no plan can exist there; hooks
must emit ordinary forms).

## Twins first (commit `8658cda9`)

Four complete ordinary-form documents were written and their goldens generated
with the compiler at `61799bce` (the inferred form did not exist yet):

| Ordinary document | Golden | Purpose |
|---|---|---|
| `examples/inferred_uniforms_hand.sjon` | `tests/zig/golden/inferred_uniforms_hand.trace` | the narrow case: one reachable unclaimed 64 B uniform at (0,0) |
| `examples/inferred_uniforms_claimed_hand.sjon` | `tests/zig/golden/inferred_uniforms_claimed_hand.trace` | the escape hatch: `cam` explicitly claimed, `tint` inferred |
| `examples/inferred_uniforms_join_cap_hand.sjon` | `tests/zig/golden/inferred_uniforms_join_cap_hand.trace` | nine distinct destinations at one slot; legal when written out, 9 `create_buffer` + 9 `create_bind_group` in the golden |
| `examples/inferred_uniforms_conflict_hand.sjon` | `tests/zig/golden/inferred_uniforms_conflict_hand.trace` | the same slot as a 16 B uniform to `pSmall` and a 64 B one to `pLarge`; legal as two explicit groups |

Every hand document is core forms only; the goldens are the bytecode/call-log
identity pinned before the sugar. Their payload SHA-256 values at the final
tree (the hand documents are unaffected by the new key) are:

```
inferred_uniforms_hand          893 B  25148eff68eabb0d0fcbe3556c9bc0f2ba966792c037ff2ef8780f3beefe5d39
inferred_uniforms_claimed_hand 1095 B  383f74149e42bb631027d2457f72ad39cb6d917eefd092bd209433833f25446c
inferred_uniforms_join_cap_hand 1264 B 77ca60709a4a99a51b2c7709b54e9fbdd0eef37e6d540bbd5704003b8033aa8b
inferred_uniforms_conflict_hand 1008 B cb206c5d235d163c80f521c34f5389f333aeed4780ea9351e29e23077f545930
```

## Descriptor and trace equivalence (commit `b0785da4`)

The inferred documents are:

- `examples/inferred_uniforms.sjon` — no `:layout`, the plan derives one
  instance from the pass that binds `scene`.
- `examples/inferred_uniforms_claimed.sjon` — `:layout pipe`, explicit `cam`,
  inferred `tint`.

Both compile to **the same PNGB bytes** as their hand twins, not merely the
same call log:

```
inferred_uniforms         893 B  25148eff68eabb0d0fcbe3556c9bc0f2ba966792c037ff2ef8780f3beefe5d39
inferred_uniforms_hand    893 B  25148eff68eabb0d0fcbe3556c9bc0f2ba966792c037ff2ef8780f3beefe5d39
inferred_uniforms_claimed 1095 B 383f74149e42bb631027d2457f72ad39cb6d917eefd092bd209433833f25446c
..._hand                  1095 B 383f74149e42bb631027d2457f72ad39cb6d917eefd092bd209433833f25446c
```

Byte identity is stronger than the requested field-by-field comparison: buffer
size/usage, bind-group layout, entry list, string/data/uniform/identity
sections are all identical, so no differing bytes need accounting for — the
difference is zero bytes. The trace-level evidence is committed too:

- `tests/zig/golden/inferred_uniforms.trace` vs
  `tests/zig/golden/inferred_uniforms_hand.trace` — bodies identical;
- `tests/zig/golden/inferred_uniforms_claimed.trace` vs
  `..._claimed_hand.trace` — bodies identical;
- `tests/zig/sjon_golden.zig` tests `:auto-uniforms: the narrow inferred
  document traces as its hand twin` and `... the explicit-claim escape hatch
  traces as its hand twin` hold the pairs;
- `src/dsl_sjon/Emitter_test.zig` tests `...the narrow inferred group is its
  hand-written twin, byte for byte` and `...an explicit entry claims its slot,
  and no slot is declared twice` hold the full payloads.

**No normalisation was used.** The deterministic synthetic name is one an
author can spell (the twin spells `auto_uniforms__g0_b0`), so the generated
name intentionally does not differ; the comparison is raw bytes in both
directions. The trace shows `create_buffer id=0 size=64 usage=0x48` (uniform |
copy-dst) and the same `create_bind_group ... entries=len=20 fnv=…` in both
documents.

### Escape hatch

`inferred_uniforms_claimed.sjon` explicitly claims `cam` at (0,0); the plan
skips that slot and synthesizes only `tint` at (0,1). The hand twin writes one
entry per slot, and the byte-identical payload proves there is no duplicate
resource and no duplicate/ambiguous `setUniform` identity row: the uniform
identity table is part of the compared payload.

## Refusals (named codes)

Covered by `examples/invalid/` + `tests/zig/sjon_invalid.zig` (invalid-class
table and the `VGPU-08: an :auto-uniforms refusal names its code, slot and
limiting fact` test) and by `Emitter_test`:

- **Join cap** — `examples/invalid/auto_uniforms_join_cap.sjon`, code
  `auto_uniforms_join_cap`. Eight explicit destinations plus the inferred ninth
  make the compiler's `candidateBuffersFor` join truncate
  (`MAX_UNIFORM_CANDIDATES = 8`); the compiler refuses instead of guessing:

  > `@group(0) @binding(0)` in module `code` resolves to **9 distinct
  > destinations** across the pipelines that instantiate it (`b0, b1, …, b7`);
  > `:auto-uniforms` would add buffer `auto_uniforms__g0_b0` as the next, but a
  > slot past the compiler's **8-way join cap** cannot be inferred by name —
  > name the destinations with explicit `(entry …)` entries instead

  The message names the slot, the destination count/names, the would-be buffer
  and the cap. The ordinary twin with all nine destinations pinned first still
  compiles and has its golden.
- **Incompatible variants** — `examples/invalid/auto_uniforms_layout_conflict.sjon`,
  code `auto_uniforms_layout_conflict`. One layout-less group bound by
  `pSmall` and `pLarge`; the slot is 16 B in `var<uniform>` to one module and
  64 B to the other. The message names the slot, both pipelines/modules/sizes
  and states that one deterministic buffer cannot carry both layouts. The
  ordinary twin (two separate explicit groups) compiles and has its golden.

Additional named refusals implemented, not required by the four twins:
`auto_uniforms_unsupported_binding`, `auto_uniforms_unfixed_size`,
`auto_uniforms_too_small`, `auto_uniforms_too_large`,
`auto_uniforms_name_collision`, `auto_uniforms_explicit_layout`,
`auto_uniforms_empty`, `auto_uniforms_unreflected`, `auto_uniforms_lowered`,
`auto_uniforms_unplanned` (the last two are internal/loud misses, never silent
empties).

## Ledger / core classification

`:auto-uniforms` is a key on the **core** `(bind-group …)` form and is pure
emitter inference: no `:lowering`, no hook, no new form. Therefore it is **not**
a sugar form and gets **no row** in `schema/sugar-ledger.mjs`; the ledger gate
still derives 10 sugar forms / 36 keys and passes. The explicit core
classification is the named test
`":auto-uniforms is core inference: it compiles byte-identically with no
lowering hooks"` in `tests/zig/sjon_core.zig`: `examples/inferred_uniforms.sjon`
is compiled with an empty `LoweringRegistry` and with the full registry, and
the two payloads must be equal. The corpus-wide empty-registry sweep also
classifies it core (219 fixtures: 167 core / 52 sugar).

## Housekeeping / generated artifacts

- `schema/pngine.sjon`: new `:auto-uniforms` boolean key (default false) with
  the narrow contract and refusal list.
- `schema/pngine.d.ts`, `schema/pngine.schema.json`: regenerated with
  `zig build schema-export -- --regen`.
- `npm/pngine/schema/pngine.sjon`: resynced with `zig build wasm-compiler`; the
  npm drift gate compares it byte-for-byte with the schema.
- `docs/sjon-reference.md`: `:auto-uniforms` section added (the reference gate
  requires every schema key; the doc-fence gate compiles the new fence).
- `tests/fixtures/vgpu-compile-inference-v1.json`: regenerated with
  `node scripts/measure-compile-inference.mjs --write` because the corpus grew
  (plus the cited Emitter lines moved). `--check` is current.
- `build.zig`: the two new `examples/invalid/` fixtures enrolled in the
  invalid-rejection harness.

## Changed files

| File | Change |
|---|---|
| `src/dsl_sjon/Emitter.zig` | `:auto-uniforms` planning/refusal/buffer synthesis; `GroupEntry` authored/inferred list shared by pruning, harvesting and emission; join-cap refusal in `joinBinding`; `Candidates.total` |
| `src/dsl_sjon/Emitter_test.zig` | narrow/escape byte-identity tests, join-cap and conflict code/message tests |
| `schema/pngine.sjon` | `:auto-uniforms` key |
| `schema/pngine.d.ts`, `schema/pngine.schema.json` | regenerated exports |
| `npm/pngine/schema/pngine.sjon` | resynced npm copy |
| `docs/sjon-reference.md` | `:auto-uniforms` reference section |
| `tests/zig/sjon_core.zig` | explicit empty-registry/core classification test |
| `tests/zig/sjon_golden.zig` | trace-body equality tests for both pairs |
| `tests/zig/sjon_invalid.zig` | two invalid fixtures in `invalid_fixtures` + named-code/needle test |
| `build.zig` | enroll the two invalid fixtures |
| `examples/inferred_uniforms*.sjon` | inferred + hand twin, inferred + hand twin (claimed) |
| `examples/invalid/auto_uniforms_join_cap.sjon`, `..._layout_conflict.sjon` | the two refusal documents |
| `tests/zig/golden/inferred_uniforms*.trace` | four hand goldens (commit `8658cda9`) + two inferred goldens |
| `tests/fixtures/vgpu-compile-inference-v1.json` | corpus/evidence refresh |
| `.agent/control/task-p08-t2-report.md` | this report |

## Gates (final tree, after the report's code and docs changes)

All run from `/home/agent/worktrees/pngine50/pngine`, `ulimit -c 0`, cache
`/var/tmp/zigcache-pngine`:

| Command | Result |
|---|---|
| `node --test tests/npm/*.test.js` | **exit 0** — 2968 tests, 2963 pass, 0 fail, 5 skipped |
| `npm run test:types` | **exit 0** — tsc clean; 11 snapshot families, 6 sidecars, 45 agreement cases |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **exit 0** — 104/104 steps, 1821/1821 tests; sjon 490, sjon-golden 18, sjon-invalid 26, core 3, sjon-oom 5, sjon-mutate 3, bytecode-identity 1 |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **exit 0** — `compile-inference table is current`; `check-sjon-reference: OK`; `check-sugar-ledger: OK` |

One transient during verification: the first `zig build drift` after rebuilding
the CLI reported the committed `tests/fixtures/vgpu-init-*` payloads stale; the
generated temporary payloads compared equal to the committed ones on inspection,
and a rerun after the doc/npm-schema fixes was green with no fixture change.
No committed `.pngb` was modified.

## Risks / limits carried forward

- The inference is the narrow case only: one buffer per `(group, binding)`,
  fixed-size `var<uniform>`, `[uniform copy-dst]`, host reflection unchanged.
  General multi-resource synthesis remains partial per the measurement.
- A layout-less `:auto-uniforms` group needs a *source* pass/bundle binder (the
  same binder relation `collectGroupBinders` records). A group bound only by a
  lowered pass has no plan; it is refused, not silently emitted.
- A synthesized name collides with an authored buffer of the same spelling:
  refused. The reserved spelling is otherwise ordinary and may be written by
  hand (the twins do exactly that, which is what makes byte identity possible).
- GitNexus coverage was unavailable in this session (no GitNexus MCP tools and
  no `.gitnexus` index in the worktree), so impact was checked by source
  search/reading of the emitter's bind-group, uniform-join and golden paths
  rather than graph impact/detect_changes.

---

# Fix round 1 — the refusal boundary, and the scope of the equivalence claim

**Status:** complete. Review at `611a9ff0` returned CHANGES REQUIRED with two
HIGH, two MEDIUM and one LOW finding. All five are addressed at `fca26b10` on
`agent/pngine50`; this record is the follow-up commit. Worktree
`/home/agent/worktrees/pngine50/pngine`; base `611a9ff0` (clean).

- Commit `fca26b10` — `fix(sjon): close the VGPU-08 :auto-uniforms refusal
  boundary` (code, tests, five invalid fixtures, docs, measure refresh).
- Commit `10e11530` — `fix(sjon): narrow the source handle type match` (the
  scanner recognizes WGSL's `texture_*` spellings, not a user type merely
  starting with "texture").
- This record commit; its hash is reported in the reply.

## H1 — reached texture/sampler slots now refuse; they are never silently omitted

**Mechanism.** Two layers, in `gatherAutoUniformStage`:

1. Reflection remains the primary fact. A new characterization test
   (`native: reflect entry resource usage list (handle bindings)`) pins what
   this wgslender actually does: direct `textureSample(tex, samp, uv)`
   arguments DO appear in `entry.resources` today (the old comment recorded the
   opposite for the 2026-07-01 parser). A reflected handle this pass reaches is
   already turned into an `auto_uniforms_unsupported_binding` fact.
2. The new source-level cross-check `src/dsl_sjon/auto_uniforms_source.zig`
   answers the same reach question from the WGSL TEXT the emitter ships,
   because reflection's per-entry resource list is documented not to guarantee
   sampling-builtin handle attribution. It tokenizes the module (comments and
   strings stripped, brace-depth aware), finds module-scope `var` declarations
   carrying `@group(g)`/`@binding(b)` and a `texture*`/`sampler*` type, then
   walks the entry point's transitive call graph (function bodies by identifier
   use). Each unclaimed reached handle is appended as a synthetic handle fact;
   the existing aggregate refuses with **`auto_uniforms_unsupported_binding`**.
   The scan over-approximates in the safe direction only: if the named entry
   cannot be found in the text, every handle declared at the group reads as
   reached. Definition-only functions, other entries, and other groups are
   excluded; a `var` inside a function body is never read as a binding.

The scanner has six unit tests in its own file: direct texture+sampler, a
handle only another entry uses (not attributed), helper transitivity, attribute
order plus a non-handle `var` and another group, a user struct named
`textureParams` (not a handle), and the conservative unfindable-entry fallback.

**Fixture.** `examples/invalid/auto_uniforms_sampled_handle.sjon` — one
inferred `mat4x4f` uniform at (0,0) plus `textureSample` texture/sampler at
(0,1)/(0,2), both reached by the fragment entry. It refuses with
`auto_uniforms_unsupported_binding`; the message names
`@group(0) @binding(1)`, "texture handle" and `tex`. Covered by
`Emitter_test` ("...an unclaimed textureSample texture/sampler refuses, not
silently unbinds") and by the `sjon_invalid` named-code table. On the current
wgslender the same fixture also refuses on the reflection layer; the source
scanner is proven independently by its unit tests and is what makes the
boundary hold if reflection drops a handle.

## H2 — alignment and member layout now participate in the conflict

`AutoUniformFact` carries an `AutoUniformLayout { size, alignment, fields }`
instead of only a size. `autoLayoutsDiffer` compares size, alignment, field
count, and each member's name/type/offset/size/alignment plus array element
metadata. Both conflict sites use it:

- the same-group aggregation, which names both pipelines/modules/binding
  variables and both layout digests in `auto_uniforms_layout_conflict`;
- the cross-group deterministic-name map (`buffer_layouts`, formerly
  `buffer_sizes`), so two groups deriving one spelling with the same size but
  different alignment/member layout refuse instead of sharing the buffer.

The digest is bounded to three members ("size 32 B, alignment 16, member layout
[a@0, b@16, c@24]") so two variants fit the 512-byte diagnostic headline.

**Fixtures.**

- `examples/invalid/auto_uniforms_alignment_conflict.sjon` — `Wide` is one
  `vec4f` (16 B, alignment 16); `Narrow` is two `vec2f` (also 16 B, alignment
  8). Same size, different alignment; the refusal names both pipelines and both
  alignments.
- `examples/invalid/auto_uniforms_member_layout_conflict.sjon` — `First
  { a: vec4f, b: vec2f, c: vec2f }` and `Second { a: vec2f, b: vec2f, c: vec4f
  }` are both 32 B at alignment 16 but put the `vec4f` at offset 0 vs 16. Same
  size and alignment, different member layout; the refusal names both pipelines
  and both member layouts.

Both are covered by `Emitter_test` and the `sjon_invalid` named-code table.

## M1 — join-cap ordering: the stronger claim is corrected, not implemented

**Decision: correct the record.** The 8-way refusal is a property of the
candidate join over pipeline-scoped bind-group rows, which are written in the
bind-group phase — after the buffer phase that emits the synthesized buffer,
and before `populateUniformTable`, where the truncated join is discovered.
Lowered groups emit later still. A pre-synthesis count would have to duplicate
`candidateBuffersFor`'s scoped join against rows that do not exist yet, and
would still miss the lowered arm.

The contract is therefore:

> the failed compile discards the builder and returns an error, so no partial
> PNGB escapes; the refusal is not pre-synthesis.

The Task 2 brief never asserted the stronger sentence — the review's judge
asked whether it held and it does not — so there was no brief line to strike.
The Emitter comment on `planAndEmitAutoUniforms` now states the order
explicitly instead of implying pre-synthesis, and this record is the corrected
claim.

## M2 — generated-name collision checks every form kind

`sourceDeclaresName` walks the same `result.data_forest` the pre-synthesis
`checkNameNamespace` pass walks (including forms dropped after lowering) and
returns the declaring head. A generated spelling declared by any form kind
refuses with **`auto_uniforms_name_collision`**, and the message names the kind
it collided with. This replaces the `tables.buffers.get(spelling)` check.

**Fixture.** `examples/invalid/auto_uniforms_name_collision.sjon` — an authored
`(texture :name auto_uniforms__g0_b0 …)` plus one inferable uniform. It refuses
with `auto_uniforms_name_collision`, naming `auto_uniforms__g0_b0` as a
`(texture …)`. Covered by `Emitter_test` and the `sjon_invalid` table.

## L1 — `Candidates.total` counts distinct destinations past the cap

`Candidates.add` now deduplicates against EVERY destination seen (a
`seen` list, keyed the same buffer+slice way as the retained eight), not just
the retained `items[0..len]`. `total` is the length of that distinct set
(saturating at `u16`). The printed count in `auto_uniforms_join_cap` is
therefore the true distinct count even when another
(module, entry → pipeline) row visits the ninth-or-later destination again.

**Fixture.** `examples/invalid/auto_uniforms_join_cap_repeat.sjon` — one module
instantiated by BOTH stages of one render pipeline, eight authored
destinations plus the inferred ninth. The refusal prints "9 distinct
destinations" (the Emitter test also asserts "10 distinct destinations" is
absent). The original `auto_uniforms_join_cap.sjon` still prints 9.

## Byte-identity scope — exactly what is covered

The byte-identity claim is scoped to the two canonical pairs, and is **not** a
general property of arbitrary hand authoring (inference sorts slots by binding;
authored buffers retain form order).

| Shape | Covered? | Where / why |
|---|---|---|
| One inferred 64 B uniform at (0,0), one pipeline, no padding | **yes** | `inferred_uniforms` vs `_hand`: 893 B, SHA-256 `25148eff…` both |
| Explicit claim at (0,0) + one inferred slot (0,1) | **yes** | `inferred_uniforms_claimed` vs `_hand`: 1,095 B, SHA-256 `383f7414…` both |
| Two fully inferred uniform slots | **no** | no twin exists; covered shape is one inferred slot (the claimed pair is mixed, not two inferred) |
| One slot shared by two pipelines with the same layout | **no** | no twin exists |
| Struct exercising padding/`@align`/`@size` | **no** | the two covered shaders use a single `mat4x4f` with no padding |
| Exactly eight total destinations (allowed side of the cap) | **no** | `inferred_uniforms_join_cap_hand` pins nine authored destinations compiling; there is no eight-destination inferred twin |
| Alignment-only and member-layout-only variants | **refused, not byte-equated** | the two H2 invalid fixtures; no byte-identity claim |
| A two-slot hand twin declaring buffers in reverse binding order | **no** | would have identical descriptors but different ids/create order; the claim is not made |

The earlier sentence "Byte identity is stronger than the requested
field-by-field comparison" describes the two canonical pairs only. No claim is
made beyond the two rows marked **yes**.

### Task 3 update (2026-11-28) — the rows above are now resolved, not generalised

Task 3 added the four shapes this table called "no" and re-ran the comparison
for all six pairs. The scope is still a closed list, not a general property:

| Shape | Result |
|---|---|
| Two fully inferred uniform slots in one group | **covered** — `inferred_uniforms_two_slots` vs `_hand`, 1,109 B, sha256 `1dd20837…` both |
| One slot shared by two pipelines | **covered** — `inferred_uniforms_shared_slot` vs `_hand`, 664 B, sha256 `9d848fdc…` both |
| Struct with an `@align`-forced padding gap | **covered** — `inferred_uniforms_padding` vs `_hand`, 1,017 B, sha256 `bd048606…` both; reflected size 32 B |
| One slot reached by vertex and fragment of one module | **covered** — `inferred_uniforms_two_stages` vs `_hand`, 876 B, sha256 `44b04360…` both |
| Runtime-sized array member | **not covered** — no valid ordinary twin; refused as `auto_uniforms_unfixed_size` |

The eight-destination allowed side, arbitrary authored buffer order, and pixel
equivalence remain unclaimed. `:auto-uniforms` is pure emitter inference (core,
no ledger row); the explicit classification gate is `tests/zig/sjon_core.zig`'s
`:auto-uniforms is core inference, not a lowering hook`. Full evidence and the
invalid-corpus table are in `.agent/control/task-p08-t3-report.md`; the durable
record is the plan's "Implementation record (Task 3 scope)".

## Changed files (fix round)

| File | Change |
|---|---|
| `src/dsl_sjon/Emitter.zig` | `AutoUniformLayout`; alignment+member conflict; source-namespace collision; distinct `Candidates.total`; source handle facts; corrected ordering comment |
| `src/dsl_sjon/auto_uniforms_source.zig` | **new** tokenizer + declaration/call-graph handle reach, with six unit tests |
| `src/dsl_sjon/Emitter_test.zig` | sampled-handle refusal, alignment conflict, member-layout conflict, cross-kind collision, repeated past-cap count |
| `src/reflect/wgslender_native.zig` | corrected resource-list characterization + handle-membership test |
| `tests/zig/sjon_invalid.zig`, `build.zig` | five new invalid fixtures enrolled and named in the diag table |
| `examples/invalid/auto_uniforms_{sampled_handle,alignment_conflict,member_layout_conflict,name_collision,join_cap_repeat}.sjon` | **new** fixtures |
| `docs/sjon-reference.md` | alignment/member-layout wording and the source-level handle cross-check |
| `tests/fixtures/vgpu-compile-inference-v1.json` | corpus refresh (valid=219, invalid=353, cited lines) |

## Gates (final code tree `10e11530`, drift re-run on the record commit)

All from the worktree root, `ulimit -c 0`, cache `/var/tmp/zigcache-pngine`:

| Command | Result |
|---|---|
| `node --test tests/npm/*.test.js` | **exit 0** — 2,968 tests, 2,963 pass, 0 fail, 5 skipped |
| `npm run test:types` | **exit 0** — tsc clean; 11 snapshot families, 6 sidecars, 45 agreement cases |
| `zig build test-standalone --summary all` | **exit 0** — 104/104 steps, 1,833/1,833 tests; sjon 501, sjon-golden 18, sjon-invalid 26, reflect 55 |
| `zig build drift` | **exit 0** — `compile-inference table is current`; `check-sjon-reference: OK`; `check-sugar-ledger: OK` (10 forms / 36 keys / 25 twins) |
| `zig build test-sjon test-sjon-invalid` (after the type tightening) | **exit 0** — 527/527 |

The five new invalid fixtures are covered by `test-sjon-invalid` (26/26).
`zig build test-sjon-golden` ran 18/18 with unchanged traces (invalid
fixtures are not part of the golden fixture list).

## Risks / limits carried forward

- The source handle scan is a token-level cross-check, not a WGSL parser; it
  deliberately over-approximates when the entry name cannot be located. This
  can refuse a handle another entry uses in a pathological minifier/name case,
  never emit an incomplete group.
- It is run per stage of each planned pipeline; O(module text) each, no cache.
  Documents with `:auto-uniforms` are rare and their modules small.
- The join-cap refusal still fires after buffer/bind-group synthesis (M1): the
  public compile returns an error and no payload, but the builder is built and
  discarded rather than never written.
- Byte identity remains proven only for the two canonical pairs in the scope
  table above.
- GitNexus graph tools/resources were unavailable in this session (the same
  limitation the review reported); impact was checked by source search/reading
  of the emitter, reflection and test paths. No graph refresh was run.
