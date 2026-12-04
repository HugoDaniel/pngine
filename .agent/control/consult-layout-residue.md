# Final ruling: accept the measured layout-runtime residue

**Decision: ACCEPT the residue at `d19e9646`.** The default viewer may ship at
**136,260 B raw / 42,344 B gzip**, which is **+22,331 B raw / +6,745 B gzip** over
its pre-Task-4 tree. Dev and core are accepted at the exact residues below as well.
This is acceptance of the measured VGPU-06 capability after its bounded structural
shrink, not a standing 22.3 KB allowance, proof that the representation is globally
minimal, or permission for further cap growth.

No revert, viewer/dev feature tier, wire change, or additional open-ended minification
pass is required by this ruling. The final caps remain exact measured sizes; no saved
bytes become headroom.

## Evidence checked at the requested head

The worktree was clean on `agent/pngine50` at
`d19e96460a27ba3075e6174f338fa27f5cd90b75`. With Node **v26.10.0** and the pinned
esbuild **0.24.2**, I ran:

```
PNGINE_BUNDLE_DIST_DIR=/tmp/opencode/consult-layout-residue.Q0MmW5 \
  node npm/pngine/scripts/bundle.cjs
```

It exited 0 with every size gate green. All six rebuilt runtime artifacts were
byte-for-byte identical to their existing worktree `dist/` counterparts. Exact gzip values
below are Node `gzipSync` at its default level, matching the repository's measurement
definition (`docs/measuring.md:49-54`).

| Profile | Pre-Task-4 raw → final raw | Raw residue | Pre-Task-4 gzip → final gzip | Gzip residue |
|---|---:|---:|---:|---:|
| viewer | 113,929 → **136,260** | **+22,331 (+19.60%)** | 35,599 → **42,344** | **+6,745 (+18.95%)** |
| dev | 119,834 → **142,165** | **+22,331 (+18.63%)** | 37,473 → **44,236** | **+6,763 (+18.05%)** |
| core | 74,357 → **96,593** | **+22,236 (+29.90%)** | 22,337 → **29,047** | **+6,710 (+30.04%)** |
| executor | 2,861 → 2,861 | 0 | 1,294 → 1,294 | 0 |
| mini | 7,264 → 7,264 | 0 | 3,400 → 3,400 | 0 |
| mini-no-audio | 6,576 → 6,576 | 0 | 3,073 → 3,073 | 0 |
| `src/gpu.js` source | 66,760 → **70,573** | **+3,813** | — | — |

The pre-Task-4 values and final residues are recorded in the owning plan and beside
`SIZE_BUDGETS` (`docs/plans/vgpu/06-general-layout-packing.md:380-408`;
`npm/pngine/scripts/bundle.cjs:904-969`). The shrink's own before/after table also
includes all six profiles and the unchanged `gpu.js` source
(`.agent/control/task-p06-t4-shrink-report.md:34-48`).

## Why this residue is acceptable

### The requested structural pass happened and was measured

The implemented candidate validates the retained wire block once, materializes only
the requested path, and packs that validated representation through an internal entry.
This changed reachable code rather than relocating it: the duplicate model validator
left viewer/dev/core. The pass saved **5,815 / 5,816 / 5,792 B raw** and
**1,461 / 1,475 / 1,485 B gzip** on viewer/dev/core respectively
(`.agent/control/task-p06-t4-shrink-report.md:9-32,40-59`).

Final core output attribution is **21,483 B** across the four layout modules:
`layout-block.js` 9,894 B, `layout-model.js` 48 B, `layout-pack.js` 7,736 B, and
`layout-runtime.js` 3,805 B. In particular, the model validator's 6,079 B output
reduction paid for the 336 B of stronger decode-time checks
(`.agent/control/task-p06-t4-shrink-report.md:50-59`). A second representation that
retained one canonical plain layout per type node measured **+84 B** on core and was
rejected; the earlier call-site relocation measured zero
(`.agent/control/task-p06-t4-shrink-report.md:76-83`). These measurements satisfy the
bounded alternative-representation requirement. They do not justify the stronger claim
that no future implementation could ever be smaller.

### The bytes buy default-contract correctness, not an optional convenience

The purchase is general `setUniform` packing for all legal host-shareable matrix
dimensions and column strides, f16 byte conversion, fixed-array strides, nested
structs with `@align`/`@size`, typed-input/range/key refusals, and layout-only paths.
Malformed or unknown layouts fail closed rather than becoming f32, while pre-block
payloads retain their legacy bytes and behavior (`docs/sjon-reference.md:468-489`;
`npm/pngine/src/layout-runtime.js:17-30,302-320`). This is the plan's advertised default
runtime capability, not a dev-only experiment
(`docs/plans/vgpu/06-general-layout-packing.md:64-90`).

That is also why withdrawing the runtime or making viewer refuse these writes would be
a real product reduction: default-viewer callers would lose the general matrix, f16,
reflected-array/nested-layout and layout-only `setUniform` paths and would need an
explicit `writeBuffer` contract or a different host. Tiering would make the same
block-bearing payload's public behavior profile-dependent. Neither fallback is bought
merely to recover the now-measured residue.

The semantic evidence is substantial: every compiling shared corpus case went through
both public and validated packing entries with equal bytes/refusals, the complete real
corpus scan had 141 valid blocks and zero malformed compiler-emitted blocks, and the
npm/ABI/drift gates recorded in the shrink report passed
(`.agent/control/task-p06-t4-shrink-report.md:85-117`). The recorded Mac Chromium
(amd rdna-1) hardware gate is **14/14** at `7dfb80c5`, with readback assertions for
each type family (`.agent/control/progress.md:1050-1051`). I did not rerun that Mac
lane; I did verify that `85e39e018..d19e96460` leaves
`tests/e2e/layout-matrix.spec.js` unchanged. Thus this is not a skipped software lane
being promoted to hardware evidence.

## Record text required with the accepted feature

Keep the exact tables, commands/toolchain, module attribution, rejected alternatives,
and compatibility evidence already in the owning plan, shrink report, and
`SIZE_BUDGETS` history. Add a link to this final ruling and the following record text
(or text with the same facts); do not replace the evidence with “the cap is green” or
revive the earlier unqualified “cost is inherent” rationale:

> **VGPU-06 final size acceptance.** Against the pre-Task-4 tree, the validated-once
> layout runtime leaves viewer **+22,331 B raw / +6,745 B gzip** (final 136,260 /
> 42,344), dev **+22,331 / +6,763** (142,165 / 44,236), and core **+22,236 / +6,710**
> (96,593 / 29,047). Executor, mini, and mini-no-audio are unchanged; `gpu.js` source
> is +3,813 B. Viewer/dev/core downloads, including downloads used only for old
> payloads, pay the static bytes; play follows dev. The bytes buy PNLB decoding and
> validation plus general `setUniform` packing for all legal host-shareable matrix
> dimensions and strides, f16 conversion, fixed-array strides, nested
> `@align`/`@size`, typed-input/range/key refusals, and layout-only paths, while old
> payload bytes and legacy write behavior remain unchanged. Runtime-sized arrays,
> unsized structs, atomics, and unknown/unsupported nodes still are not general
> `setUniform` targets; they refuse before a queue write and `writeBuffer` remains the
> explicit byte contract. Ambiguous layout-only destinations refuse rather than guess,
> and f16 byte conversion does not claim adapter `shader-f16` support. The residue was
> explicitly accepted after the validated-once shrink saved about 5.8 KB raw / 1.5 KB
> gzip per affected profile and the canonical-layout alternative measured +84 B on
> core; it is not new headroom or a claim of global minimality. See
> `.agent/control/consult-layout-residue.md`.

The earlier single-vec3, pre-shrink microbenchmark is not a final throughput claim,
and no post-shrink performance result is supplied here
(`.agent/control/task-p06-t4-report.md:61-65`). This ruling accepts bundle cost; it
does not invent or waive a performance measurement.

## README headline claims

**Flag the distinction, but do not retract the accurate measurements.** The current
runtime table already discloses the final default viewer at **136,260 B raw / 41.4 KB
displayed gzip** and dev/core beside it (`README.md:66-85`). The 4.5–6.2 KB rows under
`How Small?` are bytecode/PNG-with-executor artifact sizes, not the default JavaScript
viewer download, and this JS-only residue does not justify adding 22.3 KB to those PNG
rows (`README.md:9-18`; `docs/measuring.md:8-18`). Self-contained PNGs and zero external
runtime dependencies are separate claims and are not falsified by this increase.

Before publication, however, the README must not let its size marketing imply a
4.5–6.2 KB total browser download:

1. At `Self-contained, portable, tiny` / `How Small?`, retain exact profile data or a
   direct pointer to it and make clear that the headline table is **payload size**, not
   payload plus default viewer. “Tiny” may remain a qualitative description; it is not
   a numeric default-viewer measurement.
2. Flag `Browser: tiny loader (~2KB)` in the architecture diagram as **not a description
   of the default `pngine` viewer**. Its referent must be qualified as a separate
   loader/helper path or the number removed; the default viewer is the measured
   136,260 B raw / 42,344 B gzip artifact (`README.md:110-135`).
3. Do not advertise executor or mini sizes as the price of `import { pngine } from
   'pngine'`: package exports select `viewer.mjs` for that browser import
   (`npm/pngine/package.json:27-43`).

No viewer-unsupported or experimental-feature caveat should be added: the accepted
feature remains in the default viewer.

## Durable rule for this class of cost

The identity-reader decision at roughly +2.4 KB and this layout-runtime decision at
+22.3 KB raw / +6.7 KB gzip are **two accepted instances, not lower and upper bounds**.
There is no universal per-feature KB or percentage ceiling. Raw bytes are the cap
measurement, gzip is a transport estimate, and a green cap is accounting rather than
feature approval.

Use this standing rule for a deliberate feature that increases a published runtime,
especially the default viewer:

1. **Bring the complete cost packet.** In the same reviewed change, record exact
   before/after raw and Node-`gzipSync` bytes for every runtime profile and `gpu.js`
   source using the pinned production toolchain; output-level module attribution;
   which profiles and existing-payload users pay; the user-visible purchase; remaining
   unsupported behavior; and the semantic, compatibility, hardware, and any relevant
   performance evidence. Do not hide unrelated baseline creep in the feature delta.
2. **Measure a structural alternative before requesting a new default-runtime cap.**
   For a newly reachable feature/subsystem, perform one bounded, coherent
   representation experiment and report its result even when rejected. A file move,
   lazy initialization of bytes still in the same bundle, or a cap correction is not
   such an experiment. One failed alternative does not prove global minimality, and an
   accepted residue does not authorize repeated shrink consultations without a new
   representation hypothesis.
3. **Judge the default-contract trade explicitly.** Normal code review may accept the
   residue when the recorded user benefit belongs in that profile's public contract,
   compatibility/refusal evidence is green, the structural alternative is recorded,
   and public size claims remain truthful. The reviewer's recorded approval is the
   feature-cost decision; an implementer who satisfies this checklist need not open a
   separate size consultation merely because the number is large. Removing advertised
   default shapes, changing the wire/ABI, or making semantics profile-dependent is a
   product decision, not something this rule pre-authorizes.
4. **Do not ratchet a rejected feature through cap moves.** If the trade is not
   accepted, keep or revert to opt-in host wiring while leaving an already-defined
   wire block available to hosts that support it, or revert the runtime and its public
   claims together. A separate tier is valid only as an explicitly chosen product with
   documented reduced support, never as a silent default-viewer/dev difference.
   Executor and mini decisions remain separate and cannot spend one another's bytes.
5. **After acceptance, enforce the exact result.** Move only affected labels to their
   exact final measured raw sizes, with no rounding or headroom; move caps down after
   a shrink; regenerate play from dev, the full metrics baseline, and marked public
   tables; and record the decision and residue in both the owning plan and dated
   `SIZE_BUDGETS` history. Any later growth is a new instance, not consumption of this
   ruling's residue.

Put this standing rule in a distinct **“Feature-cost acceptance”** subsection of
**CONTRIBUTING §20**, beside the existing cap mechanics. Link it from
`docs/measuring.md`'s size-budget section and require the accepted record in
`docs/publishing.md`'s release checklist. Keep each instance's numbers and product
rationale in its owning plan and beside `SIZE_BUDGETS`; plan 01 remains the measurement
mechanism, not the product-value judge
(`docs/plans/vgpu/01-evidence-and-measurement-baseline.md:171-175`).

## Scope and coverage

This consultation edited only `.agent/control/consult-layout-residue.md`. It did not
edit product source, plans, public documentation, budgets, fixtures, or generated
artifacts, and it ran no product test suite because it made no product change. The
production build and comparison outputs were redirected to `/tmp/opencode`; the Mac
hardware result is cited recorded evidence, not a new local run.

GitNexus MCP tools/resources were not exposed, so graph coverage was unavailable. The
ruling comes from cited source, Git state, the recorded hardware/semantic evidence, and
the reproduced production build; no missing graph edge is treated as proof of safety.
