# VGPU-18 Task 1 — performance facts, and what is host-driven without a GPU

**Status: complete — measurement, generator, generated artifact, test and drift
gate.** No profiler API, adaptation engine, schema form or caps move was
added. Start head `2d41e23c` (clean); code commit **`36bfe8c5`**; the
report/evidence commit is named in the handoff reply.

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Plan: `docs/plans/vgpu/18-profiling-and-adaptive-quality.md` (Purpose and TDD
  sequence). Artifact: `docs/plans/vgpu/18-performance-facts.md` (generated,
  327 lines, two measurement tables + three host-signal findings).
  Generator: `scripts/measure-performance-facts.mjs`
  (`--regen` / `--check` / `--print`). Test:
  `tests/npm/performance-facts.test.js` (14 tests). Drift step:
  `drift_performance_facts`, wired into `zig build drift`.
- GitNexus code intelligence was unavailable: this checkout has no `.gitnexus/`
  directory and the session catalog exposed no GitNexus repo/query/context/
  impact/change tools. No graph edge is used as evidence; every claim below is
  from the checked-in source, the built CLI, the committed artifact, or the
  five gates.

## 1. Measurable today — headline numbers

Measured by the built `zig-out/bin/pngine` over the 229 valid documents
(`examples/**/*.sjon` excluding `examples/invalid/**`; 362 invalid documents are
excluded). Each document was compiled to a plain PNGB and inspected with
`--json --frames 0,1` through the CPU/WAMR executor (`device: "wamr"`,
`pixelEvidence: false` on every row).

| Measure | Value |
|---|---|
| Valid documents | **229** |
| Documents with more than one instantiated pipeline | **103 / 229** |
| Documents with more than one authored pipeline form | **71** |
| Instantiated pipelines (all documents) | **411** |
| Authored pipeline forms (all documents) | **326** |
| Documents with an authored control/select/step-group knob | **11 / 229** |
| — control / select / step-group documents | **7 / 3 / 8** |
| — control / select / step-group forms | **9 / 3 / 13** |
| Documents with a quality knob and >1 pipeline | **5** |
| Frame-0 command count: median / max | **9 / 407** (`webgpu_bitonic_sort.sjon`) |
| Frame 0/1 command count: median / max | **8.5 / 407** |
| Documents whose two measured frames differ | **33** |
| Documents with more than one named frame | **0** |
| Documents with inspect command-validator errors | **2** (E006) |
| Documents with inspect warnings | **44** |
| Plain PNGB bytes / WGSL text / data sections / source | **4,785,052 / 655,012 / 4,601,516 / 1,241,524** |

Every number is labelled in the artifact by what produced it. `PNGB B` is a
plain payload file (no embedded executor); `WGSL text B` is the data blobs the
payload's WGSL table references; `Data section B` is the PNGB header's
data-section span. `Commands f0/f1`, draws, dispatches, pipeline sets and
bind-group sets are CPU/WAMR **command-stream lengths**, not GPU costs and not
durations. `Pipelines` is the number of `create_render_pipeline` +
`create_compute_pipeline` init commands (predeclared, sugar included);
`Pipeline forms` is the authored `(render-pipeline)`/`(compute-pipeline)` count
in the file, which is lower because sugar generates pipelines. The quality-knob
count is the mechanism count: a select/step-group can guard engine time rather
than a host control, and the artifact says so.

Cross-check: the pipeline total (411) and the measured payload/data bytes agree
with plan 15's independently generated gallery facts (e.g.
`textured_rotating_cube` 249,161 PNGB / 248,382 data;
`mip_chain_view` 59,111 / 58,513).

## 2. The host signals question — three findings

The artifact's second table inventories every public carrier and what it does
**not** give. The measured evidence is pinned by `file:line`, so a moved source
line makes `--check` fail.

1. **`getStats()` is a lifecycle/leak instrument, not a performance
   instrument.** It reports `gpu.live`/`total`/`cachedBindGroups` (retained GPU
   objects), `gpu.executed` (command buffers executed), `wasmBytes`,
   `frameCount`, `moduleLoaded` and `deviceLost`. It has no time, no per-frame
   command count and no CPU/GPU cost. `frameCount` is the number of `(frame …)`
   definitions the payload loaded, not frames presented.
2. **Timing exists only as the playback clock.** `beforeDraw` receives
   `{time, deltaTime, frameIndex}` where `deltaTime` is the playback-clock
   advance (unclamped across a hidden-tab gap), and `play({ fps })` gates draws
   on a `performance.now()` slot schedule whose fractional target accumulates.
   Neither measures encode time, submit-to-callback latency, GPU duration,
   presented FPS or dropped frames. A host health monitor must use its own
   clock and account for intentional caps, hidden tabs and demand rendering.
3. **The selector protocol already exists; adaptation needs no new engine
   feature.** A host writes a declared control with `setUniform` (the control
   path is tested by `tests/npm/control-routing.test.js:60`) and the document's
   `(select …)`/`(step-group …)` guard chooses predeclared passes; or the host
   pins a predeclared named frame with `setFrame` (tested in
   `tests/npm/anim-draw.test.js:701` and
   `tests/npm/animation-table-retired.test.js:91`). What does not exist is a
   per-pass selector inside one frame, a quality control the engine creates, or
   any performance signal from pngine — none is required by the plan's
   canonical control/select pattern.

**Measured control probe (`.agent/control/task-p18-t1-control-probe.log`).**
`inspect examples/frame_guards.sjon --json --frames 0,1` emits **5** commands
and 1 draw per frame by default; `--control scene=1` emits **9** commands and 2
draws. The `(step-group …)` guard admits one more predeclared pass. This is a
CPU/WAMR command count, not a GPU cost.

**Consequence for plan 18.** Adaptive quality is a **document pattern plus a
host-side policy recipe**, not a new engine feature: a document predeclares both
tiers as ordinary passes/pipelines, gates them on a control (or named frame),
and the host writes that value from user preference and its own health signals.
The corpus gap is examples and a host policy, not a missing form. Only the
profiling half remains GPU-gated.

## 3. GPU-timestamp remainder (not measured here)

No GPU was submitted to and no pixel was read. This measurement cannot produce:
GPU timestamp-query values or per-pass GPU duration; CPU encode time,
submit-to-callback latency or real frame cost; presented FPS, dropped frames, or
behaviour under a real display cap, hidden tab, resize or device loss; resident
GPU memory or the startup/memory tradeoff of allocating both quality tiers.
`webgpu_timestamp_query.sjon` is measured only as a CPU command stream, not as
resolved timestamps.

This build's GPU path is absent, measured rather than assumed:
`pngine examples/simple_triangle.sjon --frame -s 64x64 -t 0 -o <tmp>.png`
exits **7**, writes no image, and stderr begins
`Error: --frame needs a native GPU backend that this build lacks.` Every
`inspect` row is `device: "wamr"`, `pixelEvidence: false`.

To close it, a GPU host must run a `-Dgpu-native` build on a Metal host (or a
browser with a real WebGPU adapter), attach/authored timestamp writes on
eligible passes with query resolve/readback, separate CPU encode from
submit-to-callback, run a presented-frame health test against intentional
30/60/120 Hz caps (including a hidden-tab gap and a no-draw tick), and
cross-check structure with plan 14's Inspector/Spector harness. Unavailable
timestamps are reported unavailable, never zero.

## 4. Generator, known counts and stale-proof

- `node scripts/measure-performance-facts.mjs --regen --cli zig-out/bin/pngine`
  rewrites `docs/plans/vgpu/18-performance-facts.md`.
  `--check` measures again and fails on the first changed byte; `--print`
  writes the artifact to stdout. A missing artifact is a release-cut skip
  (`docs/plans/` is held back).
- **Known-count assertion**, enforced in both `--regen` and `--check`:
  **229 valid documents, 103 with >1 pipeline, 11 with a quality knob, 411
  total pipelines**. The tiny-corpus test also refuses a moved document,
  pipeline or quality count explicitly.
- **Evidence pins:** the runtime host-signal evidence is a
  `file + needle` list; regeneration resolves line numbers, and `--check` fails
  when a cited line moves or a needle disappears.
- **Determinism:** no timestamps, host names, absolute paths or wall-clock
  durations enter the artifact. The one build-dependent probe is `--frame`,
  recorded with this build's exit 7 and labelled as such.
- **Stale-proof** (`.agent/control/task-p18-t1-stale-proof.log`): mutate
  `1032` → `1033` in the `simple_triangle` row at line 146 → `--check` exits 1
  with `stale at line 146` naming committed and measured cells; restore the
  backup → `--check` exits 0 (`performance facts are current`) and `cmp` is
  byte-identical. Backup/restore SHA-256:
  `e259216a0116b9689ab98b6f0c1e766dc74f82a174f6d1f8dac626316f36048d`.
- **TDD red/green** (`.agent/control/task-p18-t1-red-generator.log`): with the
  generator removed, the test fails `ERR_MODULE_NOT_FOUND`; restore it
  byte-identically and the targeted suite is **14/14 pass**.

## 5. Gates (all run at the final tree, all exit 0)

| Gate | Command | Result |
|---|---|---|
| Zig test | `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | exit 0 — **179/179 steps, 2641/2641 tests**, includes `performance facts are current` |
| Standalone | `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | exit 0 — **106/106 steps, 1911/1911 tests** |
| npm | `ulimit -c 0; node --test tests/npm/*.test.js` | exit 0 — **3187 tests, 3182 pass, 0 fail, 5 skipped** (491 suites) |
| Types | `ulimit -c 0; npm run test:types` | exit 0 — 11 snapshot families, 6 sidecars, 45 agreement cases, tsc clean |
| Drift | `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | exit 0 — `performance facts are current`; **0 of 1271 files would change** |

Logs: `.agent/control/task-p18-t1-gate-{test,standalone,npm,types,drift}.log`.

## 6. Files changed

Code commit `36bfe8c5` (`test(vgpu): measure performance facts and host signals
(VGPU-18 1)`):

- `scripts/measure-performance-facts.mjs` — new generator: corpus compile +
  PNGB header/data/WGSL reader, CPU/WAMR two-frame inspect measurement, authored
  form scanner, control probe, host-signal evidence pinning, headline
  aggregation, Markdown renderer, `--regen`/`--check`/`--print`, known-count
  assertions.
- `docs/plans/vgpu/18-performance-facts.md` — new generated artifact (two
  tables, three host-signal findings, host recipe, no-GPU remainder).
- `tests/npm/performance-facts.test.js` — new 14-test suite (known counts, tiny
  corpus measurement, command stream, pipeline/quality counts, control probe,
  host-signal evidence, artifact render, stale mutation/restore, committed
  artifact).
- `build.zig` — new `drift_performance_facts` step wired into `zig build drift`;
  drift description updated.

Report/evidence commit: this file plus
`task-p18-t1-{red-generator,stale-proof,control-probe,gate-{test,standalone,npm,types,drift}}.log`.
`.agent/` is gitignored, so these are force-added.

## 7. Risks, limits and not-measured

- **The command counts are not GPU costs.** They are CPU/WAMR command-stream
  lengths; the artifact labels this on every row and in the method. No MockGPU
  or GPU number is presented as a cost.
- **Two documents have inspect command-validator errors (E006)** and 44 have
  warnings. Their emitted streams are counted and labelled `err`/`warning`;
  they are not claimed GPU-valid.
- **Static form counts do not expand `(import …)`.** The artifact states this;
  instantiated pipeline counts come from the init stream, so they still see
  imported/sugar-generated pipelines.
- **No GPU.** `--frame` exits 7 on this build; timestamps, real frame cost,
  presented FPS and GPU residency remain the named remainder. A GPU build
  changes the `--frame` probe and `--check` will flag the table for review.
- **The known counts are intentionally brittle.** Any corpus, pipeline or
  quality-form change fails `--regen`/`--check` and the npm test until the
  artifact is reviewed and regenerated.
- **Evidence citations are line-pinned.** A moved runtime/test line fails
  `--check` until regenerated; that is deliberate evidence discipline, not
  incidental churn.
- **GitNexus coverage unavailable**, as stated at the top; no graph claim was
  made.

## 8. Handoff

Status: **complete (measurement only)**. Code `36bfe8c5`; the report commit
contains this file and the evidence logs. All five gates exit 0 at the final
tree. The honest answer: adaptive quality can be expressed today with a
document's predeclared passes/pipelines plus one control (`setUniform`) or a
named frame (`setFrame`) — a document pattern and a host recipe, not a new
engine feature. The profiling half (GPU timestamps, encode/submit/GPU time,
presented health) has no measurement here and needs a GPU host.
