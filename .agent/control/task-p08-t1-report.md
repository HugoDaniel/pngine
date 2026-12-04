# VGPU-08 Task 1 — measurement and characterization report

**Status:** complete (fix round 1). The generated table, generator, drift gate,
tests and plan record are committed. The original Task 1 run reported one
mandated gate (`zig build test-standalone`) blocked by a **pre-existing**
missing `play-phase` golden trace unrelated to this diff; that trace was added
at `63604e8a`, and all four gates pass in "Fix round 1" below.

- Worktree: `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`
- Base/head when measured: `a3ec3656` (clean)
- Artifact: `tests/fixtures/vgpu-compile-inference-v1.json`
- Generator: `scripts/measure-compile-inference.mjs`
- Test: `tests/npm/compile-inference-measure.test.js`
- Plan record: `docs/plans/vgpu/08-compile-time-resource-inference.md`
- Drift step: `zig build drift_compile_inference`, depended on by `zig build drift`

## Changed files

| File | Change |
|---|---|
| `scripts/measure-compile-inference.mjs` | dependency-free SJON scanner, evidence resolver, `--write/--check/--print` |
| `tests/fixtures/vgpu-compile-inference-v1.json` | checked-in table (352 KiB; 559 compact corpus rows + totals + all evidence) |
| `tests/npm/compile-inference-measure.test.js` | 10 tests: tokenizer/parser, classification, corpus/twin report, evidence, drift check |
| `docs/plans/vgpu/08-compile-time-resource-inference.md` | Task 1 record section |
| `build.zig` | `drift_compile_inference` step wired into `drift` |

No schema, lowering hook, wire format, opcode, or runtime code was changed. No
document was compiled for the measurement table; no GPU command was issued and
no pixel was read. The artifact header says so.

## Counts

Corpus roots: `examples/**`. `valid` = authoring corpus (`examples/` minus
`examples/invalid/`); `invalid` = the negative corpus, counted separately and
excluded from every authoring total.

| Fact | Forms | Documents |
|---|---|---|
| `.sjon` documents (all) | 559 | — |
| authoring / negative documents | 213 / 346 | 1,215,789 B authoring |
| top-level `(buffer …)` | 409 | 125 |
| slot-local BGL `(buffer …)` resources | 12 | — |
| buffer size source: explicit `:size` / `:data` / `:index-of` / `:file` | 308 / 87 / 12 / 2 | — |
| `:size` beside `:data` | 91 | — |
| usage uniform / storage / vertex / index (overlapping) | 216 / 104 / 84 / 16 | 106 uniform / 57 vertex |
| `(bind-group …)` | 351 (344 top-level, 7 draw-graph stage groups) | 130 |
| bind-group layout arm: pipeline / explicit BGL / no `:layout` | 324 / 5 / 22 | 113 / 5 / 21 |
| `:prune-unused` on a bind group | 3 | 2 |
| `(bind-group-layout …)` / `(pipeline-layout …)` | 9 / 8 | 7 / 7 |
| BGL entries | 18 | — |
| bind-group entries: buffer / sampler / texture / texture-view | 474 / 58 / 68 / 46 | 646 total |
| render / compute pipelines | 218 / 90 | 161 / 43 |
| pipelines `:layout auto` / explicit `(pipeline-layout …)` | 300 / 8 | 158 / 7 |
| `(vertex-buffer …)` / `(attribute …)` | 82 / 173 | 57 |
| vertex slots on pipeline / draw-graph geometry | 79 / 3 | — |
| step mode instance / non-packed layout | 14 / 6 | — |
| structurally inferable vertex slots | 39 | 33 |
| pipeline stages explicit `:entry` / inferred `:entry` | 519 / 0 | 0 inferred |
| sugar containers `(pass-graph …)` / `(pass …)` / `(init …)` / `(draw-graph …)` | 24 / 37 / 20 / 6 | 24 / 24 / 19 / 6 |

Source-byte baselines: all top-level buffer forms 25,035 B; all bind-group forms
44,916 B (entries 24,075 B); all vertex-buffer forms 14,609 B (attributes
10,140 B); all render-pipeline forms 71,083 B. The reverse relation
`maxEntryReferencesPerBuffer` is 26 (one buffer named by 26 bind-group entries;
one group has 6 entries) and is **not** inference fan-out. The destination
relation is distinct `(buffer, slice)` destinations per `(module, pipeline,
group, binding)`: 376 authoring slot keys, maximum **60**
(`examples/webgpu_stress_bundles.sjon`, module `code`, pipeline `pipe`, group 0,
binding 0 → `u0`…`u59`); the compiler's candidate join caps at 8, so 2 authoring
keys exceed the cap (60 and 23).

## Mechanism evidence (gate or fixture)

| Mechanism | Proof |
|---|---|
| runtime `:layout auto` | `examples/rotating_cube.sjon` uses it; `npm/pngine/src/gpu.js:656`/`:711` map an absent layoutId to `"auto"`; `tests/npm/dispatcher-lifetime.test.js:371` exercises auto-layout group recreation |
| layout-less derived bind-group instances + pruning | `examples/test_derived_bind_groups.sjon`; `src/dsl_sjon/Emitter_test.zig:5453` (byte-identical to the two authored groups) and `tests/zig/sjon_golden.zig:706` (trace-equal) |
| `:prune-unused` | `examples/test_prune_unused.sjon`; `src/dsl_sjon/Emitter_test.zig:5281` proves the key changes the payload; `src/dsl_sjon/Emitter.zig:6495` |
| sole-entry inference | `src/dsl_sjon/Emitter_test.zig:4569` (resolves), `:4598` (explicit wins), `:4623` (ambiguity refuses) |
| vertex-attribute reflection | `src/reflect/wgslender_native.zig:1276` (locations/types reflected); `tests/zig/sjon_invalid.zig:1830` (unprovided location rejected); used only as validation at `src/dsl_sjon/Emitter.zig:4217` |
| uniform layout reflection | `src/dsl_sjon/layout_wire.zig:446` (`@size`/`@align` attributes) and `tests/zig/layout/layout_cases_test.zig:1519` (layout block per corpus case); size check at `src/dsl_sjon/Emitter.zig:6874` |
| size from payload | `src/dsl_sjon/Emitter.zig:4479` (`resolveBufferSize`: explicit `:size`, else `:data`; `:index-of`/`:file` handled by the caller) |
| entry resource reach | `src/reflect/wgslender_native.zig:1313` (buffer-binding characterization); `src/dsl_sjon/Emitter.zig:6622` and `src/dsl_sjon/uniforms.zig:224` |

## Reflection inventory

Resolved live from the artifact (`evidence.reflection`); each `file:line` is a
`file` + exact-needle citation, so moving the line makes `--check` fail.
`yes` means wgslender provides the fact; "used for" is what the compiler
currently does with it.

| Fact | Provided | Used for (code) |
|---|---|---|
| binding `@group`/`@binding` | yes | resource join, reach/pruning, identity, layout block — `src/reflect/wgslender.zig:99`, `src/reflect/wgslender_native.zig:573`, `src/dsl_sjon/Emitter.zig:6263`, `src/dsl_sjon/Emitter.zig:6566`, `src/dsl_sjon/layout_wire.zig:63` |
| binding address space | yes | uniform-table eligibility + R1 agreement — `src/reflect/wgslender.zig:124`, `src/reflect/wgslender_native.zig:576`, `src/dsl_sjon/Emitter.zig:6271`, `src/dsl_sjon/Emitter.zig:6869` |
| binding WGSL type | yes | bare-binding leaf typing — `src/reflect/wgslender_native.zig:577`, `src/dsl_sjon/Emitter.zig:6893` |
| struct/binding byte size | yes | layout block + declared-size adequacy check (not `:size` derivation) — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`, `src/dsl_sjon/Emitter.zig:6874`, `src/dsl_sjon/layout_wire.zig:384` |
| members with effective `@size`/`@align` | yes | uniform-table flattening + layout block — `src/reflect/wgslender.zig:31`, `src/reflect/wgslender_native.zig:711`, `src/reflect/wgslender_native.zig:713`, `src/dsl_sjon/uniforms.zig:87`, `src/dsl_sjon/layout_wire.zig:346` |
| fixed-array element type/count, computed stride | yes | layout block arrays — `src/reflect/wgslender.zig:31`, `src/reflect/wgslender_native.zig:737`, `src/dsl_sjon/layout_wire.zig:216`, `src/dsl_sjon/layout_wire.zig:360` |
| entry-point name/stage | yes | sole-entry inference + membership — `src/reflect/wgslender.zig:194`, `src/reflect/wgslender_native.zig:618`, `src/dsl_sjon/Emitter.zig:3598`, `src/dsl_sjon/Emitter.zig:4064` |
| vertex input `@location`/`@builtin`/type | yes | validation only — `src/reflect/wgslender.zig:181`, `src/reflect/wgslender_native.zig:690`, `src/dsl_sjon/Emitter.zig:4217`, `src/reflect/wgslender_native.zig:1276` |
| fragment output `@location`/`@builtin`/type | yes | validation only — `src/reflect/wgslender.zig:181`, `src/dsl_sjon/Emitter.zig:4295`, `src/dsl_sjon/Emitter.zig:4347` |
| entry-reachable resources | yes | pruning + used-but-unbound — `src/reflect/wgslender.zig:207`, `src/reflect/wgslender_native.zig:621`, `src/dsl_sjon/uniforms.zig:224`, `src/dsl_sjon/Emitter.zig:6634`; buffer bindings only (native characterization at `src/reflect/wgslender_native.zig:1313`) |
| compute `@workgroup_size` | yes | device-limit check — `src/reflect/wgslender.zig:201`, `src/dsl_sjon/Emitter.zig:4123` |
| entry-transitive overrides + defaults | yes | override checks/warnings — `src/reflect/wgslender.zig:218`, `src/dsl_sjon/Emitter.zig:4167` |
| texture/sampler resource kind + shape | yes | bind-kind/sample-class checks — `src/reflect/wgslender.zig:92`, `src/dsl_sjon/Emitter.zig:6777`, `src/dsl_sjon/uniforms.zig:285` |
| vertex formats/offsets/stride/step mode | **no** | only in the authored `(vertex-buffer …)`; `IoVar` has location/builtin/type only — `src/reflect/wgslender.zig:181`, `src/dsl_sjon/shapes.zig:43` |
| buffer usage | **no** | authored only; address space is a different fact — `schema/pngine.sjon:1771`, `src/dsl_sjon/Emitter.zig:4427` |

## Gap per plan shape (corrected)

Classification is about whether the facts are **derivable**, not whether the
proposed spelling exists. `complete-derivation` = every value the ordinary form
needs is already held by the compiler and the form fixes naming/usage/claim
rules; `partial-derivation` = at least one required fact or mapping is absent or
ambiguous; `existing-inference` = a shipped form already derives it.

| Proposed shape / case | Facts the derivation depends on (file:line) | Classification | What stops it |
|---|---|---|---|
| Vertex layout from a WGSL `@location` sequence | `@location`/`@builtin`/type — `src/reflect/wgslender.zig:181`, `src/reflect/wgslender_native.zig:690`; ordered shape channels — `src/dsl_sjon/shapes.zig:43`, `src/dsl_sjon/Emitter.zig:13150`; validation-only check — `src/dsl_sjon/Emitter.zig:4217`; authored wire facts — `schema/pngine.sjon:2318` | **partial** · `partial-derivation` | No channel→`@location` link; matching by order is a new rule. WGSL type does not determine the wire format; offset/stride/step mode are authored only. 33 docs / 39 slots structurally match (6,945 B / 125 lines), an upper bound. |
| Buffer size, anchored fixed-size binding | anchor — `src/reflect/wgslender.zig:99`, `src/dsl_sjon/Emitter.zig:6263`; address space — `src/reflect/wgslender.zig:124`, `src/dsl_sjon/Emitter.zig:6271`; exact fixed size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; existing adequacy check — `src/dsl_sjon/Emitter.zig:6874` | **complete** · `complete-derivation` | Nothing derivable missing for one anchored fixed-size binding; runtime-sized storage (size 0) must be refused. |
| Buffer size, general/multi-resource | exact size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; destination relation + 8-cap — `src/dsl_sjon/Emitter.zig:554`, `src/dsl_sjon/Emitter.zig:6592`; usage authored — `schema/pngine.sjon:1771` | **partial** · `partial-derivation` | No target/usage choice; 60 destinations in `webgpu_stress_bundles` (23 in `webgpu_bitonic_sort`) against a join listing 8. |
| Bind group, narrow `:auto-uniforms` | identity — `src/reflect/wgslender.zig:99`, `src/dsl_sjon/Emitter.zig:6263`; address space — `src/reflect/wgslender.zig:124`, `src/dsl_sjon/Emitter.zig:6869`; fixed size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; reach — `src/reflect/wgslender.zig:207`, `src/reflect/wgslender_native.zig:621`, `src/dsl_sjon/uniforms.zig:224`; reach/prune join — `src/dsl_sjon/Emitter.zig:5761`, `src/dsl_sjon/Emitter.zig:6495` | **complete** · `complete-derivation` | Nothing derivable missing: form fixes name, `[uniform copy-dst]` usage and all-or-nothing claim; agreement/collision rules are refusals. |
| Bind group, general multi-resource | buffer-only reach — `src/reflect/wgslender_native.zig:1313`, `src/reflect/wgslender.zig:207`; texture/sampler kind — `src/reflect/wgslender.zig:92`, `src/dsl_sjon/Emitter.zig:6777`; entries authored — `src/dsl_sjon/Emitter.zig:5631`, `src/dsl_sjon/Emitter.zig:5761`; 8-cap — `src/dsl_sjon/Emitter.zig:554` | **partial** · `partial-derivation` | Which texture/sampler/storage resource, shape/usage, and mixed-claim rule are not reflected facts; 60-way slots cannot be name-inferred under the cap. |
| Sole stage entry (existing) | entry name/stage — `src/reflect/wgslender.zig:194`, `src/dsl_sjon/Emitter.zig:4064`; explicit-first — `src/dsl_sjon/Emitter.zig:4098`, `src/dsl_sjon/Emitter_test.zig:4598` | **complete** · `existing-inference` | Nothing mechanically; zero corpus use (519/519 name `:entry`). |

The anchored fixed-size buffer size and the narrow all-or-nothing
`:auto-uniforms` are **complete derivations**; only the opt-in spelling is new.
The vertex layout and general/multi-resource cases remain partial. `:layout
auto` is inference by the WebGPU runtime. The ordered
shape-channel→ascending-`@location` convention still needs its own decision.

## Escape hatches (corrected)

| Derived fact | Kind | Authored alternative | Precedence (code) |
|---|---|---|---|
| layout-less group instances/pruning | override | `:layout <pipeline-or-bgl>` | explicit key short-circuits derivation — `src/dsl_sjon/Emitter.zig:5652`, `src/dsl_sjon/Emitter.zig:5631` |
| sole-entry inference | override | `:entry <name>` | explicit entry returned before inference — `src/dsl_sjon/Emitter.zig:4104`, test `src/dsl_sjon/Emitter_test.zig:4598` |
| runtime auto layout | override | declared `(pipeline-layout …)` named in `:layout` | layoutId emitted when present — `src/dsl_sjon/Emitter.zig:5330`, `src/dsl_sjon/Emitter.zig:13236` |
| `:data`-derived buffer size | override | declare an explicit `:size` | explicit `:size` wins over `:data` — `src/dsl_sjon/Emitter.zig:4482`, `src/dsl_sjon/Emitter.zig:4488` |
| `:index-of`-derived buffer size | source-wins | remove `:index-of` and supply `:size`/`:data` | `:index-of` wins over `:size` (the index byte length returns first) — `src/dsl_sjon/Emitter.zig:4439`, `src/dsl_sjon/Emitter.zig:4481`, `src/dsl_sjon/Emitter.zig:4482` |
| `:file`-derived buffer size | source-wins | remove `:file` and supply `:size`/`:data` | `:file` returns before size resolution, so `:size` never overrides it — `src/dsl_sjon/Emitter.zig:4433`, `src/dsl_sjon/Emitter.zig:4479` |
| reflected reach pruning | enabler | remove `:prune-unused` (leaves entries authored); a layout-less group already prunes per pipeline | the key enables pruning; it is not an override — `src/dsl_sjon/Emitter.zig:5682`, `src/dsl_sjon/Emitter.zig:5769` |

There is **no** existing override for a vertex layout or a reflected buffer size
because neither inference exists. "Explicit remains authoritative" holds only
for `:size` over `:data`; `:index-of` and `:file` are sources that win over
`:size`, and the authored alternative is to remove the source key.

## Twin cost

`examples/**` carries **13** `<sugar>_hand.sjon` twins, all with a matching sugar
stem: `boids_init_only`, `draw_graph_after`, `graph_compose`, `mip_chain`,
`mip_chain_view`, `pass_acid_cubes`, `pass_bloom`, `pass_game_of_life`,
`pass_half_res`, `pass_hdr_tonemap`, `pass_reads_depth`, `select_backdrop`,
`test_data_pass`.

Representative: `examples/pass_half_res.sjon` = 1,491 B; its hand twin
`examples/pass_half_res_hand.sjon` = 5,276 B → **+3,785 B (3.54×)**.

Strongest "only metadata" baseline: `examples/test_prune_unused.sjon` (2,987 B)
vs `examples/test_derived_bind_groups.sjon` (2,752 B) → **−235 B**, with the same
compiled trace/payload held by `src/dsl_sjon/Emitter_test.zig:5453` and
`tests/zig/sjon_golden.zig:706`. A new inferred form inherits the twin cost
unless its ordinary twin is likewise a corpus-authored document.

## Fix round 1 — derivable classification, destination fan-out, honest precedence

**Status:** complete. The three review findings are corrected in the generator,
artifact, tests, plan record and this report; the four mandated gates pass
(evidence at the bottom). No inference implementation, schema, wire format or
runtime code was changed.

Base/head before this fix: `63604e8a` (clean). Artifact regenerated from the
same 559-document corpus; every `file:line` below is resolved by `file` +
exact needle, so `--check` fails if a cited line moves.

### I1 — classification now asks whether facts are derivable

The old `new-semantics` axis is gone. `complete-derivation` means every value
the ordinary form needs is already held by the compiler and the proposed form
fixes naming/usage/claim rules; `partial-derivation` means a required fact or
mapping is absent or ambiguous; `existing-inference` means a shipped form
already derives it. Every row carries `facts[]`, and every fact carries its own
resolved `file:line`.

| Proposed shape / case | Facts the derivation depends on (file:line) | Classification | What stops it |
|---|---|---|---|
| Vertex layout from a WGSL `@location` sequence | `@location`/`@builtin`/type — `src/reflect/wgslender.zig:181`, `src/reflect/wgslender_native.zig:690`; ordered shape channels — `src/dsl_sjon/shapes.zig:43`, `src/dsl_sjon/Emitter.zig:13150`; validation-only check — `src/dsl_sjon/Emitter.zig:4217`; authored wire facts — `schema/pngine.sjon:2318` | **partial** · `partial-derivation` | No channel→`@location` link; matching by order is a new rule. WGSL type does not determine the wire format; offset/stride/step mode are authored only. 33 docs / 39 slots structurally match (6,945 B / 125 lines), an upper bound. |
| Buffer size, anchored fixed-size binding | anchor — `src/reflect/wgslender.zig:99`, `src/dsl_sjon/Emitter.zig:6263`; address space — `src/reflect/wgslender.zig:124`, `src/dsl_sjon/Emitter.zig:6271`; exact fixed size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; existing adequacy check — `src/dsl_sjon/Emitter.zig:6874` | **complete** · `complete-derivation` | Nothing derivable missing for one anchored fixed-size binding; runtime-sized storage (size 0) must be refused. |
| Buffer size, general/multi-resource | exact size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; destination relation + 8-cap — `src/dsl_sjon/Emitter.zig:554`, `src/dsl_sjon/Emitter.zig:6592`; usage authored — `schema/pngine.sjon:1771` | **partial** · `partial-derivation` | No target/usage choice; 60 destinations in `webgpu_stress_bundles` (23 in `webgpu_bitonic_sort`) against a join listing 8. |
| Bind group, narrow `:auto-uniforms` | identity — `src/reflect/wgslender.zig:99`, `src/dsl_sjon/Emitter.zig:6263`; address space — `src/reflect/wgslender.zig:124`, `src/dsl_sjon/Emitter.zig:6869`; fixed size — `src/reflect/wgslender.zig:53`, `src/reflect/wgslender_native.zig:720`; reach — `src/reflect/wgslender.zig:207`, `src/reflect/wgslender_native.zig:621`, `src/dsl_sjon/uniforms.zig:224`; reach/prune join — `src/dsl_sjon/Emitter.zig:5761`, `src/dsl_sjon/Emitter.zig:6495` | **complete** · `complete-derivation` | Nothing derivable missing: form fixes name, `[uniform copy-dst]` usage and all-or-nothing claim; agreement/collision rules are refusals. |
| Bind group, general multi-resource | buffer-only reach — `src/reflect/wgslender_native.zig:1313`, `src/reflect/wgslender.zig:207`; texture/sampler kind — `src/reflect/wgslender.zig:92`, `src/dsl_sjon/Emitter.zig:6777`; entries authored — `src/dsl_sjon/Emitter.zig:5631`, `src/dsl_sjon/Emitter.zig:5761`; 8-cap — `src/dsl_sjon/Emitter.zig:554` | **partial** · `partial-derivation` | Which texture/sampler/storage resource, shape/usage, and mixed-claim rule are not reflected facts; 60-way slots cannot be name-inferred under the cap. |
| Sole stage entry (existing) | entry name/stage — `src/reflect/wgslender.zig:194`, `src/dsl_sjon/Emitter.zig:4064`; explicit-first — `src/dsl_sjon/Emitter.zig:4098`, `src/dsl_sjon/Emitter_test.zig:4598` | **complete** · `existing-inference` | Nothing mechanically; zero corpus use (519/519 name `:entry`). |

The anchored fixed-size buffer size and the narrow all-or-nothing
`:auto-uniforms` are complete derivations; the vertex layout and general/
multi-resource cases remain partial. `:layout auto` remains runtime inference.

### I2 — destination fan-out, corrected

The metric is now **distinct `(buffer, slice)` destinations per `(module,
pipeline, group, binding)`**, aggregated per `(module, group, binding)` across
a module's pipelines (the compiler's candidate-join key). Group→pipeline
associations come from `:layout <pipeline>`, pass/bundle `:bind-groups`, and
draw-graph stage/geometry pairs. Identical `(buffer, offset, size)` values
dedupe; different slices of one buffer do not. A module with inline WGSL is
filtered to its declared `@group`/`@binding` slots; a `:file`/import-only module
keeps every slot as a labelled upper bound. Unassociated groups are counted
(0 in the authoring corpus).

Authoring-corpus result: **376 slot keys**, maximum **60 destinations** —

- `examples/webgpu_stress_bundles.sjon`: module `code`, pipeline `pipe`,
  `@group(0) @binding(0)` → `u0`…`u59` = **60** destinations.
- `examples/webgpu_bitonic_sort.sjon`: module `sortCode`, pipeline `sortPipe`,
  `@group(0) @binding(1)` → **23** destinations.
- Six per-pipeline keys have ≥2 destinations; both keys above exceed the
  compiler's cap.

`candidateBuffersFor` (`src/dsl_sjon/Emitter.zig:6592`) caps at
`MAX_UNIFORM_CANDIDATES = 8` (`src/dsl_sjon/Emitter.zig:554`) and sets
`truncated` with a warning that the tables list only the first 8. **Implication
plan 08 must answer:** a binding with 60 destinations cannot be inferred by name
as one buffer unless the cap moves or the rule refuses the slot; a name-keyed
`:auto-uniforms` would otherwise silently address only 8 of 60.

The old 26 is retained only as `buffers.maxEntryReferencesPerBuffer` — the
reverse relation, bind-group entries naming one buffer — and is labelled as
such in the artifact note, row field and record. It is not destination fan-out.

### I3 — escape-hatch precedence, corrected

| Derived fact | Kind | Authored alternative | Precedence (code) |
|---|---|---|---|
| layout-less group instances/pruning | override | `:layout <pipeline-or-bgl>` | explicit key short-circuits derivation — `src/dsl_sjon/Emitter.zig:5652`, `src/dsl_sjon/Emitter.zig:5631` |
| sole-entry inference | override | `:entry <name>` | explicit entry returned before inference — `src/dsl_sjon/Emitter.zig:4104`, test `src/dsl_sjon/Emitter_test.zig:4598` |
| runtime auto layout | override | declared `(pipeline-layout …)` named in `:layout` | layoutId emitted when present — `src/dsl_sjon/Emitter.zig:5330`, `src/dsl_sjon/Emitter.zig:13236` |
| `:data`-derived buffer size | override | declare an explicit `:size` | explicit `:size` wins over `:data` — `src/dsl_sjon/Emitter.zig:4482`, `src/dsl_sjon/Emitter.zig:4488` |
| `:index-of`-derived buffer size | source-wins | remove `:index-of` and supply `:size`/`:data` | `:index-of` wins over `:size` (index byte length returns first) — `src/dsl_sjon/Emitter.zig:4439`, `src/dsl_sjon/Emitter.zig:4481`, `src/dsl_sjon/Emitter.zig:4482` |
| `:file`-derived buffer size | source-wins | remove `:file` and supply `:size`/`:data` | `:file` returns before size resolution, so `:size` never overrides it — `src/dsl_sjon/Emitter.zig:4433`, `src/dsl_sjon/Emitter.zig:4479` |
| reflected reach pruning | enabler | remove `:prune-unused`; a layout-less group already prunes per pipeline | the key enables pruning; it is not an override — `src/dsl_sjon/Emitter.zig:5682`, `src/dsl_sjon/Emitter.zig:5769` |

"Explicit remains authoritative" is true only for `:size` over `:data`;
`:index-of` and `:file` win over `:size`, and removing the source key is the
authored alternative.

### M1 — schema-derived shape heads

The eight procedural heads are derived from `schema/pngine.sjon`'s
`data-shape-section` head-set, filtered to the forms that declare a
`format shape-format-list` key (the other two heads, `wasm-data` and `bytes`,
are byte sources): `cube`, `plane`, `sphere`, `torus`, `truncated-cone`,
`cylinder`, `teapot`, `dragon`. The artifact's `evidence.shapeHeads` and the
plan record publish that set. A parity test independently parses the schema and
asserts equality; `truncated-cone` is present and `cone`/`icosphere` are not.

Consequence: the authoring corpus records **45** generated-shape `(data …)`
forms in 36 documents (was 44), and `examples/webgpu_stencil_mask.sjon`
records 8 (its `coneVerts` is a `truncated-cone`). The 39 candidate vertex slots
are unchanged, as the review predicted.

### Regeneration and drift

```
$ node scripts/measure-compile-inference.mjs --write
compile-inference: valid=213 docs/1215789 B, invalid=346 docs; ...
wrote tests/fixtures/vgpu-compile-inference-v1.json
$ node scripts/measure-compile-inference.mjs --check
compile-inference table is current
exit=0
$ cp tests/fixtures/vgpu-compile-inference-v1.json /tmp/opencode/vgpu-compile-inference-v1.good.json
$ printf '\n' >> tests/fixtures/vgpu-compile-inference-v1.json
$ node scripts/measure-compile-inference.mjs --check
tests/fixtures/vgpu-compile-inference-v1.json: stale at line 17319
  (committed "", measured "(no line)"); regenerate with
  node scripts/measure-compile-inference.mjs --write
exit=1
$ cp /tmp/opencode/vgpu-compile-inference-v1.good.json tests/fixtures/vgpu-compile-inference-v1.json
$ node scripts/measure-compile-inference.mjs --check
compile-inference table is current
exit=0
```

The drift gate can still fail; it was proven stale once and restored.

### Gate exits

| Command | Exit | Result |
|---|---|---|
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | 2,968 tests: 2,963 pass, 5 skipped, 0 fail; the measurement file is 16/16 |
| `ulimit -c 0; npm run test:types` | **0** | 11 snapshot families match; 6 sidecars, 45 agreement cases, tsc clean |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | Build Summary: 104/104 steps succeeded; 1,813/1,813 tests passed |
| `ulimit -c 0; zig build drift --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | Build Summary: 61/61 steps succeeded; `compile-inference table is current` |

### Changed files and commits

| File | Change |
|---|---|
| `scripts/measure-compile-inference.mjs` | schema-derived shape heads; destination fan-out metric; reclassified `evidence.gaps` (facts+sites); split escape hatches; `uniform-candidate-join` evidence; reverse metric renamed |
| `tests/fixtures/vgpu-compile-inference-v1.json` | regenerated (506,195 B; 17,317 lines) |
| `tests/npm/compile-inference-measure.test.js` | 6 new tests: schema parity, shape count, derivable classification, 60-way fan-out, slice identity, precedence rows |
| `docs/plans/vgpu/08-compile-time-resource-inference.md` | reclassified gap table with facts, fan-out section, precedence, shape heads |
| `.agent/control/task-p08-t1-report.md` | this fix-round evidence |

Code/artifact/test/record commit: `e8d74b42`. The report artifact is force-added
because `.agent/` is in `.git/info/exclude`.

### Coverage limitation

GitNexus MCP graph tools were unavailable in this session (tool discovery found
no `list_repos`/`query`/`context`/`impact`/`detect_changes`, MCP exposed no such
resources, and no `.gitnexus/run.cjs` exists in this checkout). No graph index
was queried; all claims are grounded in source reads, the corpus scan, the
evidence resolver and the gates above. This is a coverage limitation, not graph
proof. Review's independent Node recount was also not run there (shell denied);
the gates here run the same generator and the full npm suite.

## Stale-gate proof

```
$ cp tests/fixtures/vgpu-compile-inference-v1.json /tmp/.../good.json
$ printf '\n' >> tests/fixtures/vgpu-compile-inference-v1.json
$ node scripts/measure-compile-inference.mjs --check
tests/fixtures/vgpu-compile-inference-v1.json: stale at line 12091
  (committed "", measured "(no line)"); regenerate with
  node scripts/measure-compile-inference.mjs --write
exit=1
$ cp /tmp/.../good.json tests/fixtures/vgpu-compile-inference-v1.json
$ node scripts/measure-compile-inference.mjs --check
compile-inference table is current
exit=0
$ zig build drift_compile_inference --summary all --cache-dir /var/tmp/zigcache-pngine
compile-inference table is current
Build Summary: 2/2 steps succeeded
exit=0
```

The evidence resolver also fails a *moved* citation (file+needle), not only a
changed count.

## Gate exits

| Command | Exit | Result |
|---|---|---|
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | 2,957 pass, 5 skipped, 0 fail; new test file 10/10 |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **1** | **pre-existing blocker**: `error: failed to check cache: 'tests/zig/golden/play-phase.trace' file_hash FileNotFound`. `git ls-tree -r HEAD` contains `examples/play-phase.sjon` but no trace; `76c9911c` added the example without it. This diff touches no golden and the failure is at build-graph construction. `zig build test-sjon-golden` reproduces it alone. Not fixed (outside Task 1's measurement scope). |
| `ulimit -c 0; zig build drift --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | full drift succeeded, including new `drift_compile_inference` |
| `node scripts/measure-compile-inference.mjs --check` | **0** | current; stale run above exits 1 |
| `zig build drift_compile_inference --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 2/2 steps succeeded |

### Evidence coverage note

GitNexus MCP tools were not available in this session (`search` found no
`list_repos`/`query`/`context` tools; MCP exposed no resources, and no
`.gitnexus/run.cjs` exists in this checkout), so no graph index was queried.
All code evidence is from source grep/read plus the live `file:line` resolution
in the artifact. This is reported as a coverage limitation, not as graph proof.

## Commits

- `86ad8773` `feat(measure): add the VGPU-08 compile-time inference table`
  (generator, artifact, npm test)
- `a61cc5b9` `docs(vgpu): record and gate the Task 1 inference measurement`
  (`build.zig` drift step, plan record)
- this report artifact (force-added: `.agent/` is in `.git/info/exclude`)
