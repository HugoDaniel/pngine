# VGPU-17 Task 1 — shared-context measurement report

**Status: complete — measurement only; do not build plan 17 now.** No shared-context
implementation, no runtime change, no capability move. The one-instance model was
measured at the realistic gallery scale and at the brief's N = 2/4/8/20 arithmetic;
plan 17 remains **Draft / conditional** with a stated trigger. There is **no hardware
evidence** on this host and **no timing was measured**.

- Repository: `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`
- Start head: `2c441aab` (tree clean)
- Artifact: `docs/plans/vgpu/17-shared-context-facts.md`
- Generator: `scripts/measure-shared-context.mjs` (`--regen` / `--check` / `--print`)
- Test: `tests/npm/shared-context-facts.test.js`
- Plan status: `docs/plans/vgpu/17-shared-context-and-multi-canvas.md`

## Commits

| Commit | Subject |
| --- | --- |
| `8024bd2c` | `feat(scripts): measure the VGPU-17 shared-context condition (VGPU-17 1)` — generator, test, `drift_shared_context` gate |
| `0613f7d5` | `docs(plans): record the measured VGPU-17 threshold (VGPU-17 1)` — fact table, plan status pointer |

The report/evidence commit is the commit that adds this file and the gate/probe logs
(`git log -1 -- .agent/control/task-p17-t1-report.md`).

## 1. What one instance actually costs

### Per-default-`pngine()` runtime objects

The public entry is `index.js` → `viewer.js` → `viewer-init.js`; the worker is
`worker-viewer.js` → `worker-core.js`; the dispatcher is `gpu.js`. Each normal
`pngine()` instance creates exactly one of each:

| Object | Per instance | Cited source (grep-checked by the generator) |
| --- | ---: | --- |
| `Worker` | 1 | `npm/pngine/src/viewer-init.js:113` — `worker = new Worker(getWorkerUrl(), { type: "module" })` |
| `GPUAdapter` | 1 | `npm/pngine/src/worker-core.js:377` — `const adapter = await env.gpu?.requestAdapter()` |
| `GPUDevice` | 1 | `npm/pngine/src/worker-core.js:392` — `device = await adapter.requestDevice(descriptor)` |
| `OffscreenCanvas` | 1 | `npm/pngine/src/viewer-init.js:112` — `canvas.transferControlToOffscreen()` |
| `GPUCanvasContext` | 1 | `npm/pngine/src/worker-core.js:408` — `canvas.getContext("webgpu")` |
| command dispatcher | 1 | `npm/pngine/src/gpu.js:464` — `createCommandDispatcher(device, ctx)` |
| executor WASM instance | 1 | `npm/pngine/src/worker-core.js:266` — `WebAssembly.instantiate(bytes, imports)` |
| executor linear memory | 7,471,104 B | measured over all 8 committed variants; 114 WASM pages, no growth |

`pngine/dev` has the same worker/device/canvas counts and adds one prefetch
`OffscreenCanvas` + `webgpu` context per worker during setup
(`npm/pngine/src/worker-core.js:118`, `npm/pngine/src/worker-prefetch.js:68`).
`pngine/mini` is the exception: no worker and no `OffscreenCanvas`
(`npm/pngine/src/mini.js:2`), but it still requests one adapter/device per
`miniPngine()` (`npm/pngine/src/mini.js:206`, `:208`). The default viewer requires
an embedded executor (`npm/pngine/src/viewer-init.js:100`), so the per-instance
executor is part of the artifact shape, not optional.

### Per-document GPU resources (whole valid corpus, 230 documents)

These are creation commands in the `inspect --json` init stream (CPU/WAMR;
`pixelEvidence: false`), not resident GPU bytes. The generator refuses any other
device surface. Totals/median/mean/max per document:

| Resource | Total | Median | Mean | Max | Shareable by plan 17's first slice? |
| --- | ---: | ---: | ---: | ---: | --- |
| Shader modules | 371 | 1 | 1.61 | 8 | No — per-document content |
| Pipelines (render + compute) | 414 (294 render + 120 compute) | 1 | 1.80 | 10 | No — per-document descriptors/content |
| Bind groups | 503 | 1 | 2.19 | 60 | No — per-document entries/layout |
| Buffers | 492 | 1 | 2.14 | 62 | No — per-document data/state, unshareable even on one device |
| Textures | 229 | 1 | 1.00 | 28 | No — per-document data/canvas attachments |
| Texture views | 86 | 0 | 0.37 | 17 | No — per-document views |
| Samplers | 78 | 0 | 0.34 | 5 | No — per-document descriptors |
| Render bundles | 71 | 0 | 0.31 | 60 | No — per-document recorded commands |
| Query sets | 4 | 0 | 0.02 | 1 | No — per-document queries |
| Image bitmaps | 15 | 0 | 0.07 | 6 | No — per-document decoded pixels |
| Bind-group layouts | 9 | 0 | 0.04 | 2 | No — per-document layouts |
| Pipeline layouts | 8 | 0 | 0.03 | 2 | No — per-document layouts |

The plan's first slice explicitly shares only device/worker infrastructure and does
**not** share pipelines, bind groups, buffers or textures
(`docs/plans/vgpu/17-shared-context-and-multi-canvas.md:49`); each payload keeps its
own executor instance (`:45`). The corpus has 2 `inspect` `err` documents
(`attachment_view_depth.sjon`, `attachment_view_layer.sjon`) and 44 `warning`
documents; their counts are included, their streams are not claimed GPU-valid.

### Executor memory

All 8 committed variants instantiate at **7,471,104 B (7.125 MiB, 114 WASM pages)**
of reserved linear memory per instance; code sizes are 8,867–15,801 B. This is the
largest measured per-instance cost, and plan 17's first slice would keep it per
payload. At N=20 it is **149,422,080 B (142.5 MiB)** before any buffer/texture bytes.

### Teardown

`destroy(p)` posts `destroy`, waits up to 250 ms for the worker ack, then terminates
the worker (`init-core.js:367`, `:304`, `:365`). The worker's `handleDestroy` runs
`gpu.destroy()` + `device.destroy()`, drops the executor memory and canvas/context
references, and posts `DESTROYED` (`worker-core.js:988`, `:1017`, `:1011`).
`gpu.destroy()` explicitly destroys buffers/textures/query sets/image bitmaps;
shader modules, pipelines and layouts have no release method, so their tables are
truncated and references dropped (`gpu.js:1190`, `:1185`, `:1192`, `:1193`).

**Prior evidence at N instances: it does not exist as a simultaneous-N test.**
Plan 15's lifecycle test measured 9,519 DOM nodes and 14 listeners stable on the
static facts page (`15-generated-example-gallery.md:261`), which instantiates zero
runtimes. Plan 10's worker-stall evidence is a pure model (`device: "model"`,
`browser: false`, no device/frame; `worker-stall-outbox-20261128.json:12,14`). The e2e
leak suite runs a 240-frame soak and 8 create/draw/destroy cycles **one instance at a
time** (`resource-stability.spec.js:27,28,97`). None is an N-instance leak result.

**Manual software probe at N=20:** 20 real `pngine()` instances from
`zig-out/playground/simple_triangle.png` created 20 workers; each reported
7,471,104 B executor memory and 1 shader/1 pipeline; destroy left **0 workers** and
**0 device losses** (`task-p17-t1-probe-pngine20.log`). One create/destroy cycle,
software only, not a soak.

### Browser limits

- The WebGPU specification defines **no maximum device count**. `requestAdapter()`
  may be called repeatedly (each call returns a new adapter object); each adapter
  creates one device; `requestDevice()` never returns `null` but may resolve to an
  already-lost device if the request cannot be fulfilled. Denial-of-service rules
  allow a user agent to cap memory/processing, so an implementation cap is permitted
  but unspecified (`https://www.w3.org/TR/webgpu/` §3.5.1, §4.3, §2.1.9, read
  2026-11-30).
- The HTML standard defines no portable maximum worker count
  (`https://html.spec.whatwg.org/multipage/workers.html`).
- **Software SwiftShader measurement** (Playwright 1.64.1 bundled Chromium
  156.0.8078.4, headless, 5 software flags): **64/64** trivial worker/device pairs
  granted, each with an `OffscreenCanvas` + `webgpu` context; 0 losses, 0 errors
  (`task-p17-t1-probe-64.log`). The 20-instance real-runtime probe also succeeded.
  64 is a **floor, not a documented ceiling**. No hardware browser limit was
  measured; this host has no passed-through GPU.

## 2. N = 2 / 4 / 8 / 12 / 20 arithmetic

Arithmetic from §1, **not a benchmark**. Workers/devices/contexts are exact under
the one-instance model; executor memory is N × 7,471,104 B; GPU-object columns are
the corpus median/mean per document.

| N | Workers | Devices | Canvas contexts | Executor memory | Median-doc GPU objects | Mean-doc GPU objects |
| ---: | ---: | ---: | ---: | ---: | --- | --- |
| 2 | 2 | 2 | 2 | 14,942,208 B (14.25 MiB) | 2 shader, 2 pipeline, 2 bind group, 2 buffer, 2 texture | 3.23 shader, 3.60 pipeline, 4.37 bind group, 4.28 buffer, 1.99 texture |
| 4 | 4 | 4 | 4 | 29,884,416 B (28.5 MiB) | 4 of each | 6.45 shader, 7.20 pipeline, 8.75 bind group, 8.56 buffer, 3.98 texture |
| 8 | 8 | 8 | 8 | 59,768,832 B (57 MiB) | 8 of each | 12.90 shader, 14.40 pipeline, 17.50 bind group, 17.11 buffer, 7.97 texture |
| 12 | 12 | 12 | 12 | 89,653,248 B (85.5 MiB) | 12 of each | 19.36 shader, 21.60 pipeline, 26.24 bind group, 25.67 buffer, 11.95 texture |
| 20 | 20 | 20 | 20 | 149,422,080 B (142.5 MiB) | 20 of each | 32.26 shader, 36.00 pipeline, 43.74 bind group, 42.78 buffer, 19.91 texture |

At N=20, the executor reservation alone is 142.5 MiB. The worst single document
creates 60 bind groups, 62 buffers and 10 pipelines; replicating it 20× is an
arithmetic upper bound, not a gallery workload.

### The gallery case plan 15 created

- The committed plan-15 index has **230** entries. The plan's landing report
  recorded **228** (`15-generated-example-gallery.md:164`); `examples/adaptive_quality.sjon`
  and `examples/static_texture.sjon` were added after that cut. The brief's 228 is
  the landing-time number; 230 is current.
- The plan-15 facts page is **static**: it fetches `gallery.json`
  (`tools/gallery/gallery.html:289`), renders one article per entry (`:305`), and
  contains **no `pngine(`, no `new Worker` and no `webgpu` context** (the generator
  rejects the page if one appears). It instantiates **zero** runtimes; it shows
  230 entries as facts and static thumbnails (76 committed images, 154 unavailable).
- The live player is the site's sample page: **one per page**, created on first Play
  (`SamplePlayer.astro:13`, `:277`). The separate `examples/vite-gallery` is the
  12-card multi-canvas recipe, lazily constructed one per canvas on first
  intersection (`main.js:25,48,49`), paused offscreen — up to **12** simultaneously.
- Showing N simultaneously in the plan-15 gallery would require a live player per
  entry: N canvases, N workers and N devices under the current model. It does not do
  that today. The plan-15 page itself never instantiates, so its 230 entries are not
  230 devices.

## 3. Decision table

| Proposed benefit | Isolation cost / what sharing changes | Measured alternative | Verdict |
| --- | --- | --- | --- |
| Fewer workers and devices | One device-loss domain for every payload (`17-...md:78`); the default scopes loss to one payload. First slice keeps one instance per payload (`:49`). | N=20 real instances created 20 workers/devices; 64 trivial worker/device pairs granted; no cap below 64 measured. | **needed at N > 64** — 64 is the measured software grant floor; 20 is the brief's high case, 12 the existing example. The trigger is above the realistic scale. |
| Faster startup | Removes N−1 worker spawns/device requests, but not payload fetch, executor instantiation, pipeline creation or first frame. | No startup duration measured; the corpus counts creation commands, not time. A timing would be invented evidence. | **not needed** — no measured startup cost justifies it; a hardware timing run is required before this changes. |
| Less memory | First slice does not share pipelines/bind groups/buffers/textures (`:49`) and keeps each executor instance (`:45`); per-document objects are unshareable even on one device. | 7,471,104 B (7.125 MiB) executor reservation per instance; N=20 = 142.5 MiB. Corpus: 414 pipelines, 503 bind groups, 492 buffers, 229 textures. | **not needed** — the measured memory lever is the per-payload executor reservation, which plan 17 does not reduce. |
| Payload isolation | Default gives each payload its own device, `onuncapturederror` channel, executor memory, IDs and clock. A shared device shares loss and the uncaptured-error channel; error scopes isolate only when each instance pushes/pops its own (`:78`, `:81`). | The isolated model is the model measured at N=20; a shared default would need plan 17's full lifecycle/protocol matrix first. | **not needed** — keep the isolated default; do not trade it for a device-count benefit the measurements do not show at realistic scale. |

### Closing statement

**Do not build it now. Plan 17 remains Draft / conditional.** The isolated model is
not shown to fail at the realistic gallery scale: zero live on the plan-15 facts
page, one per site sample page, 12 in the multi-canvas example, 20 as the brief's
high case. The software probe granted 64 trivial worker/device pairs and ran 20 real
instances; the 20-instance teardown returned every worker to zero. The WebGPU spec
sets no device-count maximum, so **64 is a floor, not a proven ceiling**. Re-open
plan 17 on **N > 64 independent live instances on this host's software adapter**, or
a hardware-measured device/worker cap below the gallery target, or a
hardware-measured startup/memory cost attributable to per-instance worker/device
duplication. None is measured here. The dominant 7.125 MiB (7,471,104 B) executor
reservation is per payload in plan 17's first slice; if memory is the problem, the
lever is the executor memory (memcap work), not the shared device.

**Status outcome:** plan 17 stays Draft with the threshold; this is the measured
not-required-by-measurement record at realistic gallery scale. It does not close the
plan as impossible and does not authorize building it.

## Stale-proof

Log: `.agent/control/task-p17-t1-stale-proof.log`.

1. Mutated the N=20 row (`| 20 | 20 | 20 | 20 |` → `| 20 | 19 | 20 | 20 |`).
2. `node scripts/measure-shared-context.mjs --check --cli zig-out/bin/pngine`
   → **exit 1**, `stale at line 132 ... regenerate with node scripts/measure-shared-context.mjs --regen`.
3. Restored the artifact → `--check` → **exit 0**, `shared-context facts are current`.
4. `cmp` confirms the restored artifact is byte-identical to the clean copy.

The generator also checks every cited source line with `resolveEvidence()` and fails
if a needle disappears; the npm test includes a moved-citation RED probe on a
temporary evidence root.

## Gates (all five, fresh, final tree)

| Gate | Exit | Evidence |
| --- | ---: | --- |
| `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | `Build Summary: 181/181 steps succeeded; 2641/2641 tests passed` — `.agent/control/task-p17-t1-gate-test.log` |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | `Build Summary: 106/106 steps succeeded; 1911/1911 tests passed` — `.agent/control/task-p17-t1-gate-test-standalone.log` |
| `ulimit -c 0; node --test tests/npm/*.test.js` | 0 | `tests 3203; pass 3198; fail 0; skipped 5; cancelled 0` — `.agent/control/task-p17-t1-gate-npm.log` |
| `ulimit -c 0; npm run test:types` | 0 | `snapshots: 11 families match`; `6 sidecars generated, 45 agreement cases, tsc clean, snapshots current` — `.agent/control/task-p17-t1-gate-types.log` |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | `shared-context facts are current`; full drift log — `.agent/control/task-p17-t1-gate-drift.log` |

Focused gate `zig build drift_shared_context` also exited 0. `zig build test` depends
on `drift`, so the new gate ran inside the full test as well.

## Evidence classes and limitations

- **Software evidence only.** The browser probes are Playwright bundled Chromium
  156.0.8078.4 with SwiftShader flags (`--enable-unsafe-webgpu`,
  `--use-angle=swiftshader`, `--enable-unsafe-swiftshader`,
  `--use-vulkan=swiftshader`, `--enable-features=Vulkan`). They are not hardware
  evidence and not a hardware limit.
- **No timing.** No startup, encode, submit, frame or GPU duration was measured or
  is claimed. The startup row is "not needed" by absence of measured cost, not by a
  measured zero.
- **Corpus counts, not GPU bytes.** `inspect` is CPU/WAMR (`device: "wamr"`,
  `pixelEvidence: false`); 2 `err` and 44 `warning` documents are counted but their
  streams are not claimed GPU-valid. Resident GPU memory is not measurable here.
- **One-cycle N=20 probe.** The 20-instance real-runtime probe is one
  create/destroy cycle, not a long soak; the e2e leak suite covers one instance at a
  time. No simultaneous-N long soak exists.
- **Manual probe is a recorded constant.** `--check` does not re-run the browser
  probe; a different browser/backend could grant a different N. That is why 64 is
  called a floor.
- **GitNexus coverage unavailable.** No GitNexus namespace was exposed in this
  session (`search` returned only funes/opencode/playwright/sketch), so graph
  freshness/impact evidence could not be used; repository exploration and citation
  verification used source reads, grep and the built CLI.

## Files changed

- `scripts/measure-shared-context.mjs` (new generator)
- `tests/npm/shared-context-facts.test.js` (new npm test)
- `build.zig` (`drift_shared_context` step + drift description)
- `docs/plans/vgpu/17-shared-context-facts.md` (generated artifact)
- `docs/plans/vgpu/17-shared-context-and-multi-canvas.md` (status/threshold pointer)
- `.agent/control/task-p17-t1-report.md` (this report)
- Gate logs: `task-p17-t1-gate-{test,test-standalone,npm,types,drift}.log`
- Probe logs: `task-p17-t1-probe-{pngine20,64}.log`
- Stale-proof log: `task-p17-t1-stale-proof.log`
