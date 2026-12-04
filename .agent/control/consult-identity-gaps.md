# Ruling: implement pooled qualified writes and preserve PNID through executor embedding

**Decision: implement D1 now, and fix D2 now. Land both before the composition-twin slice (TDD
step 5).** The present pooled refusal is fail-closed, but it leaves a required part of TDD step 3
unimplemented. The PNG omission is more urgent: the default self-contained shipping artifact falls
back to legacy routing, so it does not satisfy the plan's ambiguous-bare-write gate.

These are host-routing and serialization-carry-through fixes. Neither requires a wire-layout,
opcode, executor-WASM, or pool-frame-selection change.

Repository/head inspected: `/home/agent/worktrees/pngine50/pngine` at
`34a00c88a1faba3790aedd69995d8e42d9bc4c94`.

## Evidence read and reproduced

- The owner's Pools paragraph requires the `writeBuffer` vocabulary and makes the all-members
  default conditional on the existing host-write contract
  (`docs/plans/vgpu/05-scoped-uniform-identity.md:69-75`). TDD step 3 explicitly includes pooled
  member selection (`:105-113`), and the done criteria include correct pool behavior (`:154-159`).
- At this head, `writeBuffer` accepts a non-negative integer or `"active"`; **omitting**
  `poolIndex` expands to every member. Literal `"all"` is rejected by both the public validator and
  the dispatcher (`npm/pngine/src/anim.js:514-541`;
  `npm/pngine/src/gpu-host-write.js:104-135`). The public reference says the same
  (`docs/sjon-reference.md:505-508`). Thus the brief's statement that literal `"all"` already works
  is not true at this tree.
- `setUniform` already has a trailing options object for `redraw`; `setUniforms` and
  `draw({uniforms})` currently carry plain `name -> value` entries, and deferred uniforms are
  merged by name (`npm/pngine/src/anim.js:452-500,244-303`). The current value union is numbers and
  nested arrays, so an additive long-form record `{value, poolIndex}` is distinguishable from every
  existing value.
- The resolver's qualified-pooled arm refuses, while a unique bare pooled name returns the record's
  base id (`npm/pngine/src/uniform-resolver.js:127-193,242-271`). The dispatcher then packs once and
  calls `device.queue.writeBuffer` directly for one buffer (`npm/pngine/src/gpu.js:1239-1279`).
- The worker already reads the coming frame's counter inside the render lock for pooled host writes
  (`npm/pngine/src/worker-core.js:785-829`). Executor selection remains
  `base + (frame_counter + offset) % pool_size`; this consultation does not change it
  (`src/executor/dispatcher/pool.zig:9-16,39-63`).
- `render` compiles a PNGB, calls `embedExecutorInBytecode`, and packs the resulting bytes
  (`src/cli/render.zig:360-365,389-395,420-442`). That helper deserializes and reserializes with
  executor, plugins, and limits, but no identity option (`:874-942`). In contrast, `--no-executor`
  returns the original compiler bytes without this second serialization (`:471-488`).
- The deserialized module has **not** lost the identity information: `format.Module.identity`
  retains its byte span (`src/bytecode/format.zig:475-494,1176-1206`). The drop occurs because
  `SerializeOptions.identity_rows` defaults to empty (`:519-538`), and empty rows produce no tail
  and a clear flag (`:625-650`). The compiler's working path explicitly supplies its builder rows
  (`:1377-1391`; `src/dsl_sjon/Compiler.zig:404-407`).
- I reproduced the artifact distinction without editing the tree, using
  `tests/e2e/fixtures/scoped-uniforms.sjon` and outputs under
  `/tmp/opencode/consult-identity-gaps`:
  - `pngine compile`: flags `0x110`, `PNID` present at payload offset 1032;
  - default `pngine render`: flags `0x011`, identity absent;
  - `pngine render --no-executor`: flags `0x110`, `PNID` present at 1032 and byte-identical to the
    compiler's block.

  This confirms both the defect and that it is specifically the **executor-embedding** path, not
  every PNG mode.
- The browser spec deliberately uses `compile --embed-executor` PNGB rather than a rendered PNG,
  so it does not cover the dropping path (`tests/e2e/scoped-uniforms.spec.js:20-24`).

GitNexus MCP tools/resources and the CLI were unavailable in this consultation, so graph coverage
was unavailable. The findings above come from the cited source and the artifact probe; no absence
of a call edge is inferred.

## D1 — implement the existing pool vocabulary now

### Public contract

Use **`poolIndex`**, not `pool`, and mirror `writeBuffer`'s established shorthand/long-form pattern:

| Surface | Accepted form | Selector location |
|---|---|---|
| `setUniform(p, name, value, opts)` | Existing call, now with pooled qualified names | Trailing `{ poolIndex?: k \| "active", redraw?: boolean }` |
| `setUniforms(p, uniforms, opts)` | `name: value` shorthand, or `name: { value, poolIndex }` | Per uniform entry; trailing options remain `{redraw}` |
| `draw(p, { uniforms })` | The same shorthand and long-form entries as `setUniforms` | Per uniform entry, not a draw-global selector |

A per-entry long form is necessary rather than ornamental: one draw can write two pools with
different selectors, and separate `redraw:false` calls can leave differently selected writes in the
pending map. A single trailing/draw-global selector would either make those cases impossible or let
the last call silently rewrite earlier intent. The single-write trailing option is sugar for one
long-form entry, just as `writeBuffer` is sugar for one `buffers` entry.

For a **qualified** pooled name:

- `poolIndex: k` writes member `base + k`;
- `poolIndex: "active"` writes `base + (coming_frame_counter % pool)` at ping-pong offset zero;
- **omitted `poolIndex` writes every member in member order.** This is the default because it is
  exactly the existing host-write contract (`gpu-host-write.js:124-135`; archived contract
  `docs/plans/archive/public-write-buffer.md:372-382`).

For a **legacy bare** name, preserve today's base-record routing even when the name is unique and
the destination is pooled. Supplying `poolIndex` with a bare name is an error telling the caller to
use its qualified spelling; it must not silently turn the legacy call into a different policy.
Supplying a selector for a non-pooled destination is also an error. `setUniforms` continues to count
successfully resolved uniform entries, not the number of physical pool-member queue writes.

Do **not** invent literal `poolIndex:"all"` only for uniforms. It is not current `writeBuffer`
vocabulary. If a literal alias is wanted later, add it deliberately and compatibly to the relevant
host-write APIs, validators, types, and documentation as a separate change.

### Missing-selector and related errors

There is **no missing-selector error** under this ruling: omission is the all-members policy. The
current `pooled-uniform` refusal for an unselected qualified write must therefore be removed, not
reworded. Preserve fail-closed errors for actual invalid selections, with these exact messages:

```text
setUniform: '<name>' poolIndex <k> is out of range for a pool of <count>
setUniform: '<name>' poolIndex "active" needs getFrameCounter, which this embedded executor predates
setUniform: '<name>' is not pooled (poolIndex given)
setUniform: '<name>' is a legacy bare write; poolIndex requires a qualified '<buffer>:<path>' name
```

Malformed selector shapes remain synchronous argument errors at the public boundary, using the
existing non-negative-integer/`"active"` wording. Document/payload refusals continue through
`onError` with `source:"set-uniform"`.

### Implementation boundary

Do not route `setUniform` wholesale through `writeBuffers`. The current set-uniform path has its own
value packing and error source, while `writeBuffers` additionally applies buffer-name,
`frameWritten`, COPY_DST, alignment, and byte-range policy (`gpu-host-write.js:152-207`). Reusing
that whole path would change legacy behavior and could refuse uniform buffers that the frame also
writes.

Instead, resolve and pack once, share/factor the pool-member expansion rule, and issue the same
packed write to each selected `buf[base + k]` at the identity row's field offset. Pass the frame
counter out-of-band from the worker's existing render-locked read; do not put a counter in PNID and
do not resolve `"active"` on the main thread. Core-tier callers need the same internal counter seam
when they request `"active"`; all-members and integer selection need no counter.

### Required red-first coverage and cost of waiting

Replace the test that currently pins qualified-pooled refusal
(`tests/npm/uniform-resolver.test.js:368-385`) with red-first coverage for:

1. omitted selector writing all members in order;
2. integer selection and an out-of-range refusal;
3. `"active"` at two counter values and the old-executor/no-counter refusal;
4. bare base-member compatibility and bare-plus-selector refusal;
5. mixed selectors in one `setUniforms`/`draw` map and in merged deferred writes;
6. worker, core, reload/recovery, and no-counter paths, without changing the executor's own pool
   phase or return-count conventions.

Waiting until after the composition twin would leave TDD step 3's required pooled-selection case
unimplemented and would create the public option/record/type surface after downstream examples and
documentation had been built around a refusal. The refusal is safe, so waiting does not corrupt a
member; its cost is rework and an incomplete pool gate. Implementing now is host-only work, but it
does require new bundle measurements, generated types, API documentation, and the normal exact-cap
process if the final bundles exceed their caps.

**Plan wording:** leave the owner's Pools paragraph unchanged. Add this implementation-record line
when the follow-up lands:

> **Pools follow-up (2026-11-26).** Qualified writes accept `poolIndex: k | "active"`; an omitted `poolIndex` writes every member, matching `writeBuffer`, while legacy bare writes retain base-member routing. Single writes take trailing `{poolIndex}`; `setUniforms` and `draw({uniforms})` use per-entry `{value, poolIndex}` long forms. Literal `"all"` is not part of the current vocabulary.

That record line supersedes the Task-3 deferral without rewriting the owner's paragraph.

## D2 — fix executor embedding now, by carrying the original block

### Carry-through design

Fix `embedExecutorInBytecode`, not the resolver and not PNG chunk packing. The function already has
both the original serialized PNGB and a module whose `identity` span points into it. Add a raw-block
carry-through alternative to `format.SerializeOptions`, mutually exclusive with `identity_rows`,
and have `serializeAllSections` append those exact bytes and set `has_uniform_identity` when present.
At the render call site, pass:

```zig
if (module.identity) |span| bytecode[span.offset .. span.offset + span.length] else null
```

through that option. The compiler/builder path continues to serialize `identity_rows`; the
re-serialization path carries the compiler's original serialized block. Do not reconstruct rows from
the executor/command view, re-infer reflection facts, or scan for `PNID` magic. Keeping raw bytes
also avoids re-deriving names, ordering, or row facts. Reject conflicting `identity_rows` plus raw
bytes rather than giving one silent precedence.

Both default `render` and `packageSelfContainedPng` call this helper
(`src/cli/render.zig:128-147,471-488`), so one fix covers ordinary self-contained PNGs and SJON-driven
`play` packaging. The final `packPng` call already packs `final_bytecode`; it needs no identity-specific
logic (`:420-442`). `--no-executor` already preserves the original block and must remain byte-stable.

### Required red-first coverage and cost of waiting

Add a regression that fails at the current head by compiling an identity-bearing, ambiguous-bare-name
document through default `render`, extracting its PNGB, and requiring:

1. header bit 8 is set and `format.parse` locates the block;
2. the carried `PNID` span is byte-identical to the compiler's original span;
3. both qualified names resolve at runtime and the ambiguous bare name refuses rather than taking
   the legacy last-record path;
4. the SJON `play`/self-contained packager preserves the same block;
5. identity-free documents remain flag-clear, `--no-executor` output is unchanged, and museum/ABI
   payloads are untouched.

Run the existing scoped-uniform browser acceptance against the produced **default render PNG** as
well as, or instead of, its current PNGB-only lane. Otherwise the shipping-container regression can
return while the acceptance test stays green.

Deferring this onto the executor-embedding path is not a neutral documentation deferral: that path
is precisely where default shipping PNGs lose the feature. Until it is fixed, ambiguous bare writes
in those PNGs retain legacy routing with only a diagnostic, contrary to
`docs/plans/vgpu/05-scoped-uniform-identity.md:79-82,154-159`. Waiting also makes the composition
twin certify an artifact path different from the one users receive.

### Regeneration scope — do not regenerate unrelated baselines blindly

After the fix is green:

- Regenerate any **branch-owned binary payload golden whose recipe uses current default render or
  self-contained packaging**, using its established generator. Do not touch pre-identity museum/ABI
  fixtures. This is an affected-golden set, not literally every payload golden.
- Regenerate the full corpus metrics baseline with the normal collector, then render the marked
  public tables from that report. For D2 alone, expected artifact movement is in identity-bearing
  default `png` and SJON `play-html` rows. `pngb`, `png-no-executor`, direct `html`, and `flat` do
  not use the dropping reserialization and should not move; identity-free artifacts should not move.
  Provenance/timing fields follow the report's existing rules.
- D2 alone changes no JS bundle or executor WASM, so runtime/executor public cells should render
  unchanged. If D1 lands in the same final baseline, its runtime work—not PNID carry-through—must
  explain any runtime-cell or play-runtime change.
- **Run the bytecode-identity gate, but do not regenerate `tests/fixtures/bytecode-identity.manifest`.** Its recipe compiles
  compiler output with no embedded executor (`tests/zig/bytecode_identity.zig:16-25,34-45`), and
  that path already carries PNID. A manifest diff from this fix would indicate that the change
  escaped the render/embed boundary.
- Golden command traces likewise are not payload-byte goldens and should not be regenerated for
  this carry-through unless a separately demonstrated behavior change requires it.

**Plan wording:** no deferral sentence is needed. Add this implementation-record line when the fix
lands:

> **Executor embedding follow-up (2026-11-26).** Default `render` and SJON self-contained packaging now carry the compiler's serialized PNID block byte-for-byte through executor embedding; `--no-executor` and compiler-only payload behavior are unchanged, and no wire-format revision is introduced.

Independently of D2, `docs/sjon-reference.md:3477-3478` still says the runtime keeps last-parsed-wins
“until the resolver lands,” although the resolver has landed. Replace that sentence now with:

> These describe the table and the runtime's shared resolver: qualified names and unique bare paths resolve through it, ambiguous bare paths are refused with their qualified spellings, and only pre-identity payloads retain last-parsed-wins routing with a deprecation diagnostic.

## What else to change before the composition twin

No other resolver redesign is justified by this consultation. Keep the pure typed-result resolver,
control-first ordering, malformed-identity refusal, conflict/slice handling, own-property hostile-name
behavior, and legacy-absent compatibility. The changes to make now are exactly:

1. the D1 pooled arm plus selector transport/member expansion and its tests;
2. the D2 raw-block carry-through and an acceptance lane that consumes the actual shipping PNG;
3. the two implementation-record lines and the stale SJON-reference sentence above;
4. the ordinary generated types/API docs, bundle/play-runtime outputs where D1 affects them, and the
   precisely scoped metrics/golden regeneration described above.

Do not postpone either decision to TDD step 5. The twin should compare the completed routing
contract, including pool selection, on artifacts that actually retain identity metadata. Optional
binding-variable aliases and a future literal `"all"` alias can remain outside this slice.

No source, plan, budget, public documentation, generated artifact, or test was edited by this ruling.
The only repository file written is `.agent/control/consult-identity-gaps.md`.
