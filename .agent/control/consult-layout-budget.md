# Ruling: shrink the layout runtime, then re-rule on the measured residue

**Decision: SHRINK. Do not accept or publish the runtime slice at its present +28,006 B default-viewer cost.**
The current wiring may remain on this unpublished branch as the measurement baseline for one bounded,
structural shrink follow-up. That follow-up must return with a smaller semantics-preserving implementation,
full before/after measurements, and the compatibility evidence below for an explicit final ship/revert ruling.
This ruling does **not** pre-authorize whatever residue that pass happens to leave.

This is not a new numeric rule that a feature costing 28 KB is always wrong. The problem is that this particular
28 KB is being asked for approval without a measured smaller representation, while the final bundle contains
substantial decoder/model/packer machinery whose responsibilities can be examined structurally. Moving the cap
to the exact measured size makes the gate honest; it does not by itself accept the feature trade
(`CONTRIBUTING.md:830-880`).

## Evidence reproduced at the requested head

The worktree was clean on `agent/pngine50` at
`7dfb80c527db5bbb571ee021ac12b99e1a12b65b`. With Node **v26.10.0** and the pinned esbuild **0.24.2**, I ran:

```
PNGINE_BUNDLE_DIST_DIR=/tmp/opencode/consult-layout-budget-current \
  node npm/pngine/scripts/bundle.cjs
```

It exited 0 with all size gates green. Every rebuilt artifact was byte-for-byte equal to its committed `dist/`
counterpart. Exact current sizes, with the recorded pre-Task-4 gzip figures from `bundle.cjs:913-917`, are:

| Profile | Raw before → after | Raw delta | Gzip before → after | Gzip delta |
|---|---:|---:|---:|---:|
| viewer | 113,929 → 141,935 | **+28,006 (+24.58%)** | 35,599 → **43,752** | **+8,153** |
| dev | 119,834 → 147,841 | **+28,007 (+23.37%)** | 37,473 → **45,650** | **+8,177** |
| core | 74,357 → 102,247 | **+27,890 (+37.51%)** | 22,337 → **30,475** | **+8,138** |
| executor | 2,861 → 2,861 | 0 | — | 0 |
| mini | 7,264 → 7,264 | 0 | — | 0 |
| mini-no-audio | 6,576 → 6,576 | 0 | — | 0 |

Thus the raw table in the brief and plan is correct (`docs/plans/vgpu/06-general-layout-packing.md:380-390`),
but “~+7 KB” is not the exact result on this toolchain: the three affected bundles each gained about **8.0 KiB**
of gzip payload. The metrics baseline independently carries the reproduced after values, including viewer
43,752 and dev 45,650 (`tests/e2e/fixtures/evidence/pngine-metrics-baseline-20261125.json`, `runtimes`).

I also ran the production core entry directly with the same esbuild defines and `--metafile`. Its output was
exactly 102,247 B. The metafile's `bytesInOutput` attributes the four new modules as follows:

| Final core output module | Bytes |
|---|---:|
| `layout-block.js` decoder / block validation | 9,418 |
| `layout-pack.js` value writer / f16 conversion | 7,780 |
| `layout-model.js` model validation | 6,127 |
| `layout-runtime.js` resolver / dispatcher bridge | 3,805 |
| **Four-module total** | **27,130** |

These are exact output-attribution bytes, **not predicted savings**. They show where a shrink pass must look;
moving call sites again is not such a pass. The report already measured that relocation and got no byte change
(`.agent/control/task-p06-t4-report.md:54-65`).

## Why the answer is not “ship as-is”

The default package's browser export is `viewer.mjs` (`npm/pngine/package.json:27-43`), and the README sells it as
one file with no external runtime dependencies (`README.md:66-85`). A static import from `gpu.js` reaches the
layout runtime (`npm/pngine/src/gpu.js:17-20`), so every viewer/dev/core download carries the machinery even when
an old payload subsequently takes the legacy converter. The old-payload behavior is intentionally unchanged,
but its users still pay the new static bytes (`npm/pngine/src/gpu.js:1349-1365`). Executor and mini avoiding the
cost is valuable, but does not reduce the default viewer's 24.58% increase.

There is also a concrete representation question, not merely a dislike of a large number:

- installation already parses and validates the block (`npm/pngine/src/layout-block.js:363-380,494-522`);
- resolving a path materializes a fresh plain-object layout (`npm/pngine/src/layout-block.js:444-490`); and
- every `packValue` call validates that layout again before writing (`npm/pngine/src/layout-pack.js:578-598`).

This does **not** prove that deleting `layout-model.js` or either validator is safe. The block validator and model
validator do not perform identical checks, and malformed payloads must remain fail-closed. It does prove that
“the cost is inherent” is currently too strong a claim (`npm/pngine/scripts/bundle.cjs:929-936`): no
semantics-preserving representation that consolidates validation or retains a compact decoded form has been
measured. The byte-identical call-site extraction answers a different question.

The feature itself is valuable and is the plan's own deliverable: general matrix dimensions, f16, reflected
array strides and `@align`/`@size`, with unsupported runtime-sized/atomic shapes explicitly refused rather than
mispacked (`docs/plans/vgpu/06-general-layout-packing.md:64-90`). That value is why the first remedy is a real
runtime shrink, not abandonment of the wire block or a silent reduction in support.

## Required shrink follow-up

Measure **one coherent alternative representation**, not another file move and not an open-ended minification
hunt. The recommended candidate is a retained, validated-once layout representation with lazy path
materialization and an internal packing entry that accepts only that validated representation. Consolidate
block/model checks only where their invariants are shown to match. A different candidate is acceptable if it is
similarly structural and the report explains the choice.

The candidate is a hypothesis, not an authorized semantic shortcut. In particular:

1. Preserve PNLB v1, flag bit 9, the selected wire encoding and the host/executor boundary. This is a JS runtime
   cost review, not permission to churn the already-measured wire (`docs/abi.md:269-336`). A wire change would
   need its own ABI and corpus decision.
2. Preserve old-payload bytes and behavior, every block-bearing corpus result, exact refusal codes before any
   queue write, unknown-kind/unknown-version behavior, the four parity paths, and layout-only ambiguity refusals.
   The current semantic evidence is enumerated in `.agent/control/task-p06-t4-report.md:26-52,67-85,124-136`.
3. Re-run the production bundler before and after with the same toolchain. Report exact raw and Node-`gzipSync`
   bytes for every profile, `gpu.js` source, module-level output attribution, the alternative's saving, and any
   cross-module effect. Do not call a module's standalone minified size a bundle saving.
4. Move every affected cap to the **final exact measured size**, including moving the present caps back down if
   the shrink succeeds; do not bank the current 28 KB as new headroom. Regenerate play and generated metrics
   claims from that final build. No sibling may move merely because it is related.
5. Return for a final acceptance ruling with those results. If the only representations that preserve the
   contract leave an unacceptable residue, use the fallback below rather than wearing down the size requirement
   through repeated cap moves.

The missing Mac hardware run remains an independent acceptance gate. This size ruling neither satisfies nor
waives it; the current VM result is explicitly 14 skipped hardware cases
(`docs/plans/vgpu/06-general-layout-packing.md:358-372`).

## The other options

### Lazy: rejected as the answer to a raw-bundle budget

A lazily initialized module still ships its bytes. In this build, each worker is first bundled into one source
string and then embedded in the outer single-file profile (`npm/pngine/scripts/bundle.cjs:219-237,283-301`).
The bundler uses `--bundle --format=esm --outfile` and does not enable code splitting
(`npm/pngine/scripts/bundle.cjs:106-147`). Therefore lazy initialization can be a startup-time optimization, but
it cannot make the measured single-file raw artifact smaller.

A genuine split chunk or second fetched/blob module would change the published one-file/zero-external-runtime
contract. It would also have to preserve the currently synchronous, boolean-returning `setUniform` boundary
(`npm/pngine/src/gpu.js:1283-1289`) or explicitly redesign payload-time preloading. Neither is justified as a
disguised byte-budget fix. Do not choose lazy for this ruling.

### Tiered: rejected

The proposed viewer fallback would make a block-bearing payload's `setUniform` semantics depend on whether the
caller imported the default or dev profile. It also conflicts with the plan's rule that a runtime must not use
legacy records for a layout known to differ, and no compiler-emitted equivalence proof permits that fast path
(`docs/plans/vgpu/06-general-layout-packing.md:84-90,338-344`). The public reference currently makes the general
layout promise without a viewer/dev caveat (`docs/sjon-reference.md:468-489`).

Dev-only incubation is reasonable for an explicitly experimental, opt-in feature that does not change the
default payload's host contract. It is not a release answer for this already-default PNLB/`setUniform` feature.
The earlier identity ruling likewise rejected package-dependent guarantees
(`.agent/control/consult-identity-budget.md:45-48,181-183`).

### Revert the runtime wiring: fallback, not the first move

Keep the current wiring on the branch while the bounded alternative is measured. If no acceptable
semantics-preserving cost is demonstrated, revert the runtime wiring **and its public claims, cap moves, play
artifact and generated metrics together** before publication. Leave PNLB on the wire for hosts that want it and
keep `writeBuffer` as the explicit byte contract. Do not leave documentation advertising a runtime path that was
withdrawn.

## Durable rule for this class of cost

**Do not add a universal per-feature KB or percentage ceiling, and do not make dev-first the default release
rule.** A large measured cost can be the correct price for correctness—the existing +14,340 B texture-layout
calculator entry is a recorded example (`npm/pngine/scripts/bundle.cjs:677-686`). Conversely, a small increase
can be unjustified. The exact per-label cap remains the enforceable ceiling only after the feature cost itself
is accepted.

Keep the mechanics in **CONTRIBUTING §20**, but add a short, distinct **“Feature-cost acceptance”** subsection
there so contributors can find the judgment rule beside the cap gate without confusing the two. The owning plan
records each instance's decision; plan 01 remains the measurement/report mechanism, not the product-value judge
(`docs/plans/vgpu/01-evidence-and-measurement-baseline.md:171-175`). The publishing checklist should require the
accepted record before release.

That subsection should say:

1. A cap-compliant build is accounting, not feature approval. A deliberate default-viewer increase needs an
   explicit reviewer decision in the owning plan before it is considered accepted.
2. The proposal must include exact raw/gzip before/after values, output-level attribution, what users gain, what
   remains unsupported, and at least one measured alternative representation—even a rejected one. A module
   relocation with unchanged reachability is a valid negative measurement, but is not evidence that no smaller
   representation exists.
3. Runtime profiles may differ for an explicitly declared product reason, but a feature advertised on the default
   profile and exercised by default-compiled payloads must not silently become dev-only or legacy-fallback-only.
4. Executor and mini retain their separate, tighter constraints; a host-viewer decision never spends their bytes.

## What the eventual accepted record must say

After the shrink and final ruling, the owning plan and `SIZE_BUDGETS` history must let a future reader recover:

- the final before/after raw **and exact gzip** values and deltas for all six runtime profiles, plus `gpu.js`, the
  commands/toolchain, the module attribution, and the measured alternative;
- the user-visible purchase: all legal matrix dimensions and their column strides, f16 conversion, fixed-array
  strides, nested structs with `@align`/`@size`, typed-input/range/key refusals, layout-only paths, and byte-exact
  legacy behavior for pre-block payloads;
- who pays: viewer/dev/core downloads, including users who open old payloads; play follows dev; executor and mini
  remain unchanged unless their own measurements say otherwise;
- what still does not fit: runtime-sized arrays, atomics and unknown/unsupported nodes are not general
  `setUniform` targets and retain `writeBuffer`; ambiguous layout-only destinations refuse rather than guess
  (`npm/pngine/src/layout-runtime.js:235-253`); f16 byte conversion does not imply adapter `shader-f16` support;
- the remaining hardware evidence and any performance cost, without calling a skipped hardware lane a pass; and
- the explicit reason the final residue is accepted, rather than “the cap is green” or “the cost is inherent.”

The present record also has three concrete errors that any follow-up history of this commit must correct:

1. `npm/pngine/scripts/bundle.cjs:917` says viewer/dev gzip **43,721 / 45,661**; the reproduced and metrics-recorded
   values are **43,752 / 45,650**.
2. `npm/pngine/scripts/bundle.cjs:937-939` says play `MAX_BYTES` moved to **147,840**; the actual exact dev cap and
   test mirror are **147,841** (`tests/npm/play-runtime.test.js:67-70`).
3. `npm/pngine/scripts/bundle.cjs:1051-1052` says the shipping deltas are **+28,005 / +28,006 / +18,120**; the
   correct viewer/dev/core deltas are **+28,006 / +28,007 / +27,890**.

## Scope and coverage

This consultation edited only `.agent/control/consult-layout-budget.md`. It did not edit product source, plans,
public docs, budgets, fixtures or generated artifacts, and it did not run the product test suite because it made
no product change. The production build and all measurement outputs were redirected to `/tmp/opencode`.

GitNexus MCP tools/resources were not exposed, so graph coverage was unavailable. The findings above come from
cited source, Git state, the reproduced production build and the esbuild metafile; no missing graph edge is
being treated as evidence of safety.
