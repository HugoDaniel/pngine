# VGPU-15 Task 1 — what a gallery entry can honestly show today

**Status: complete — measurement, generator, artifact and drift gate.** No gallery
page, HTML, schema form or capability change was made. Start head `22d04f1c`
(clean); code commit **`e7ea2bc0`**. This report and the evidence logs are the
second commit; the handoff reply names its id.

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Plan: `docs/plans/vgpu/15-generated-example-gallery.md` (Purpose and TDD
  sequence). Artifact: `docs/plans/vgpu/15-gallery-facts.md` (generated).
  Generator: `scripts/measure-gallery-facts.mjs` (`--regen` / `--check` /
  `--print`). Test: `tests/npm/gallery-facts-measure.test.js`.
- GitNexus code intelligence was unavailable: this checkout has no `.gitnexus/`
  directory and the session catalog exposed no GitNexus repo/query/context/
  impact/change tools. No graph edge is used as evidence; every claim below is
  from the checked-in source, the checked-in artifacts, the built CLI, or the
  five gates.

## 1. Headline numbers (measured at `22d04f1c` + Task 1)

| Measure | Value |
|---|---|
| Valid corpus (`examples/**/*.sjon` minus `examples/invalid/**`) | **228** documents |
| Invalid/negative corpus (`examples/invalid/**`, excluded) | 362 documents |
| Source bytes | 1,239,114 B |
| Plain PNGB bytes | **4,784,089 B** |
| Embedded-executor PNGB bytes | 7,972,277 B |
| Executor delta (all 228) | 3,188,188 B |
| Documents that compile | 228 / 228 |
| Documents with reflected uniforms | 156 |
| Reflected uniform members | 916 |
| Documents with `(control …)` | 7 |
| Declared controls | 9 |
| Entry points (per shader module) | 675 |
| Instantiated pipelines | 410 |

The valid count is **228**, not the brief's stale 227; plan 11's record already
said 228. `KNOWN_VALID_DOCUMENTS = 228` is a hard assertion in the generator:
`--regen` and `--check` both refuse any other measured count, so a document
cannot disappear (or appear) without a reviewed edit and a regenerated table.

### Capability distribution (`validate --target`, nine named surfaces)

| Surface | Supported | Refused |
|---|---:|---:|
| viewer | 228 | 0 |
| dev | 228 | 0 |
| core | 228 | 0 |
| mini | 51 | 177 |
| html | 151 | 77 |
| play | 228 | 0 |
| inspect | 224 | 4 |
| native | 212 | 16 |
| node | 0 | 228 |

Every document compiles; `node` refuses every document with
`"plan 03 has not landed; no Node surface exists"`. The CLI's extra
`deep-inspect` target is outside the brief's nine and is not measured here.

### Executor packaging

Every plain payload reports `Executor: … (not embedded)`: all 228 are
**not** self-contained without an executor. Embedding the compiler-selected
variant adds 3,188,188 B across the corpus. Six variants occur
(`pngine-core`, `pngine-render`, `pngine-render-compute`, `pngine-render-wasm`,
`pngine-full`, `pngine-compute`); per-document variant and delta are in the
fact table.

## 2. Gap table — the four-way decision

The artifact's last column is one of **have / derive / build / cannot**:

| Plan 15 thing | Decision | Why |
|---|---|---|
| live playback | **have** | `npm/pngine` worker/runtime, `pngine play` offline HTML (212,239 B for `simple_triangle`, exit 0), `site/src/components/SamplePlayer.astro` and 23 sample posters. A browser probe played a current-head compile. |
| source WGSL | **have** | 228 `.sjon` sources plus `examples/lib/*.wgsl`; `validate --json` lists 143 file dependencies. |
| assembled WGSL | **have** | `inspect --extract-wgsl --json` returns each shader's assembled `source` (4 shaders / 4,933 source bytes on `pass_fbm_noise_fragments.sjon`). |
| capabilities | **have** | `validate --target <surface> --json` returns the verdict and refusal messages; distribution above. |
| size | **have** | `compile` writes the PNGB; `compile --manifest` records size and sha256 (631 B, `d5fe8dc8…` for `simple_triangle`). |
| reflected controls | **derive** | Facts exist but are split: `types --json` counts, the generated `.types.ts` names, `validate --json uniformIdentity.controls` names, and only human `inspect` prints defaults. No single JSON carries name + type + default. |
| thumbnail | **build** | 76/228 documents have a committed real image (detail below); no general capture pipeline or thumbnail/provenance manifest exists. Native CLI `--frame` is `cannot` on this host (no GPU, exit 7), but a browser + SwiftShader path exists, so the general promise is buildable, not impossible. |
| provenance/licence | **derive** | `compile --manifest` gives compilerVersion/input/output sha256/size; `pngine version` = 4.4.0; `LICENSE` is CC0-1.0. The CLI manifest has no renderBackend or licence field, so a per-artifact record must join them. |

Split: **have 5 · derive 2 · build 1 · cannot 0**. The one missing GPU path is
named inside the thumbnail row: the native CLI arm cannot run on this host
(`--frame` exit 7). No row needs a browser this host lacks — Chromium +
SwiftShader is present and was exercised.

## 3. Thumbnail finding (tried, not asserted)

### What exists in the checkout

- `tests/zig/render/snapshots/` — **57** committed 256×256 native-GPU render
  snapshots (1,148,412 B), mapping to **56** valid documents. Provenance:
  `tests/zig/render/coverage.txt`; regenerated by
  `zig build gen-render-snapshots -- --regen` on a `-Dgpu-native` host.
- `site/src/samples/` — **23** committed 640×400 sample posters (2,020,829 B),
  each a real `--frame` render at `t=2.5` with the compiled payload + executor
  embedded in the same PNG. Provenance: `site/scripts/build-samples.sh`
  (macOS/Metal). They cover 23 valid documents.
- Together: **76 / 228 valid documents (33.3%)** have a committed real image.
  The remaining **152** have none.
- **36** committed PNGs carry a `pNGb` payload: 13 are 1×1 transparent payload
  carriers (not images), 23 are the render-sized site posters above.
- There is **no** thumbnail manifest, no general capture script, and no
  per-artifact renderBackend provenance in the repo.

### What this host can and cannot do

- `pngine examples/simple_triangle.sjon --frame -s 64x64 -t 0 -o <tmp>.png`
  exits **7**, writes no image: `Error: --frame needs a native GPU backend that
  this build lacks.` (default GPU-less build). The generated fact table records
  this probe; a `-Dgpu-native` build changes the verdict and `--check` would
  say so.
- `validate --target node` refuses all 228 documents (`plan 03 has not landed`),
  so there is no Node raster path.
- **A GPU-less host can still produce a real image through the existing browser
  harness.** A manual Playwright probe launched Chromium with
  `--use-angle=swiftshader --enable-unsafe-webgpu --enable-unsafe-swiftshader
  --use-vulkan=swiftshader`, compiled `examples/simple_triangle.sjon` at the
  current head (4,975 B PNG with embedded executor), loaded it through the
  existing playground, and screenshotted the canvas:
  - exit 0; **512×512** image;
  - centre pixel `[255, 0, 0, 255]`; 262,144 non-black pixels; 5 unique colours;
  - two consecutive loads produced **byte-identical** screenshots
    (SHA-256 `316121eccc0bf7c775bc84865159bf280891ad3f3fa28eb983d2290f25c9d248`);
  - screenshot: `.agent/control/task-p15-t1-thumbnail-swiftshader.png`;
    log: `.agent/control/task-p15-t1-thumbnail-probe.log`.
  This is **software WebGPU evidence (SwiftShader), not real-GPU evidence**. It
  proves the capture path exists; it does not produce thumbnails for the other
  227 documents, and the playground is not (and this task did not build) a
  gallery capture pipeline.

The honest thumbnail conclusion: **build** a browser capture pipeline (or
curate and label a subset). `cannot` applies only to the native CLI arm on a
host with no GPU; it is named inside the row.

## 4. The gate: known count, drift, and stale-proof

`scripts/measure-gallery-facts.mjs`:
- `--regen` measures the corpus and rewrites the artifact; `--check` measures
  again and fails on the first changed byte; `--print` writes it to stdout.
- `KNOWN_VALID_DOCUMENTS = 228` is asserted in `buildReport`, before any write,
  so the table cannot quietly shrink or grow.
- The per-document table is one row per known document (asserted by the npm
  test as well as by generation); the reflected-controls table contains only
  the 7 documents that declare controls.

`build.zig` adds `drift_gallery_facts` and wires it into `drift`. The step
stages executor variants from the current build (not `zig-out/executors`) and
runs the freshly built CLI, so a stale disk variant cannot decide an embedded
size. The generated artifact is skipped with a notice when `docs/plans/` is
absent from a release cut.

**Two-part stale fixture (real artifact, final code):**
1. Mutated one row (`simple_triangle` source bytes `1032` → `999999`) and ran
   `--check`: exit **1**, `stale at line 173`, naming the committed and measured
   row (`.agent/control/task-p15-t1-stale-mutant-check.log`).
2. Restored the artifact byte-for-byte (`cmp` clean) and ran `--check`: exit
   **0**, `gallery-facts table is current`
   (`.agent/control/task-p15-t1-stale-restore-check.log`).
The npm test also exercises the same two-part mutate→fail / restore→pass cycle
on a temporary corpus, plus a missing-artifact skip and the known-count refusal.

## 5. Gates (all five, actual commands and exits)

All ran with `ulimit -c 0`; Zig used `--cache-dir /var/tmp/zigcache-pngine`.

| # | Command | Exit | Evidence |
|---|---|---:|---|
| 1 | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 176/176 steps, 2641/2641 tests, 9m09.740s; `gallery-facts table is current` inside the run. `task-p15-t1-gate-test.log` |
| 2 | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | all standalone module rows passed; 5m50.715s. `task-p15-t1-gate-standalone.log` |
| 3 | `node --test tests/npm/*.test.js` | **0** | 3082 tests: 3077 pass, 5 skipped, 0 fail; 4m02.423s. Includes `gallery-facts-measure.test.js` 11/11. `task-p15-t1-gate-npm.log` |
| 4 | `npm run test:types` | **0** | tsc clean; 11 snapshot families match; 6 sidecars generated; 45 agreement cases. 9.090s. `task-p15-t1-gate-types.log` |
| 5 | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | 3m23.500s; gallery-facts current; `0 of 1232 file(s) would change`. `task-p15-t1-gate-drift.log` |

TDD evidence: first `node --test tests/npm/gallery-facts-measure.test.js` failed
with `ERR_MODULE_NOT_FOUND` for the not-yet-written generator
(`task-p15-t1-red-generator.log`); a later artifact-shape assertion failed
against the old generated table (`task-p15-t1-red-artifact-shape.log`); the
final suite is 11/11 (`task-p15-t1-green-generator.log`).

## 6. Files changed

Code commit `e7ea2bc0`:
- `scripts/measure-gallery-facts.mjs` — new generator (CLI measurements, known
  count, Markdown renderer, `--regen`/`--check`/`--print`).
- `docs/plans/vgpu/15-gallery-facts.md` — new generated artifact (fact table,
  capability distribution, gap table, thumbnail measurement, known-count gate).
- `tests/npm/gallery-facts-measure.test.js` — new 11-test suite (tiny real
  corpus, known count, controls/defaults, gap decisions, two-part stale gate,
  committed-artifact shape).
- `build.zig` — `drift_gallery_facts` step wired into `drift`; drift
  description updated.

Report/evidence commit: this file plus
`task-p15-t1-{gate-*.log,red-*,green-*,regen.log,stale-*-check.log,thumbnail-probe.log,thumbnail-probe.mjs,thumbnail-swiftshader.png}`.
The `.agent/` directory is gitignored, so these were force-added.

## 7. Risks and limits

- **`--frame` is build-dependent.** The generator's probe records what the
  current build does. On a `-Dgpu-native` checkout, the probe would succeed and
  `--check` would correctly flag the table for regeneration; the doc says so.
- **Reflected controls are `derive`, not `have`.** `types --json` has counts and
  the identity summary, not names/defaults; names come from the generated
  `.types.ts` and defaults only from human `inspect`. A stable JSON control
  surface (plans 05/07) would move this row to `have`.
- **The SwiftShader probe is not gated.** It needs a running Vite server and
  Playwright, so the deterministic table records it only as a manual observation
  with its log/screenshot under `.agent/control/`. It is software evidence, not
  hardware evidence.
- **No hardware GPU evidence.** The Mac/Metal route was not run. Hardware
  thumbnail/parity claims remain untested on this host, and the gap row says so.
- **The gate costs ~2m50s** for 228 documents × five CLI invocations. It runs
  inside both `zig build test` and `zig build drift`; that is the price of
  measuring rather than inferring. It is cached only as a build step, not as
  data.
- **GitNexus coverage unavailable**, as stated at the top; no graph claim was
  made.
- **The known count is intentionally brittle.** Any corpus change fails
  `--regen`/`--check`/the npm test until `KNOWN_VALID_DOCUMENTS` and the table
  are reviewed together.

## 8. Handoff

Status: **complete (measurement only)**. Code `e7ea2bc0`; report commit
contains this file and the evidence logs. All five gates exit 0. The fact
table's honest promise: five display facts are `have`, two are `derive`, the
thumbnail is `build`, and the only `cannot` is the native-GPU arm named inside
that row; no gallery page, HTML, schema form or capability change was made.
