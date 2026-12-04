# VGPU-15 Task 3 — the gallery's own tests: manifest, agreement, DOM, lifecycle, offline

**Status: complete.** Start head `f636e555` (clean). Code commit **`3a162c67`**
(“test(vgpu): gate the gallery index against the compiler (VGPU-15 3)”); the
report/evidence commit is the second and the handoff reply names it. Repository
`pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
`agent/pngine50`.

**GitNexus coverage unavailable.** This checkout has no `.gitnexus` index and
the session exposed no GitNexus repo/query/context/impact/change tools (the same
limitation Tasks 1 and 2 reported). No graph edge is used as evidence; every
claim below is from source, the committed index/thumbnails, the built CLI, the
real dev server/browser, or the five gates.

**No new renders.** No GPU render, SwiftShader render or thumbnail capture was
run. The only browser work is the static gallery page, which needs no WebGPU.
The software/hardware split is therefore **not applicable** to this task: there
is no WebGPU evidence of either kind here.

## 1. Step 1 — index unit tests

`tests/npm/gallery-index.test.js` grows from 12 to 20 tests. The generator grew
only the fields those gates require: a `slug`, the stated `slugRule`, a
`thumbnail.sha256`, and inventory/slug refusal checks in `buildIndex`.

| Requirement | Pinned rule / assertion | Result |
|---|---|---|
| **Stable slugs** | `slug = encodeURIComponent(path inside examples/ without .sjon)` — percent-encoding makes the rule reversible (`/`→`%2F`, `%`→`%25`). The test decodes every slug back to its path stem, checks the committed 228 are unique and sorted by path, and checks a prefix name (`boids` / `boids_init_only`) stays distinct. | 228 unique slugs, none hard-coded; pass |
| **Order across runs** | `buildReport` walks `examples/**/*.sjon` sorted; `buildIndex` maps in that order; the existing determinism test renders the same report twice byte-identically. | pass |
| **Source inventory** | The index paths are compared to a filesystem walk of every valid `examples/**/*.sjon` (excluding `examples/invalid/`): **228 valid / 362 invalid**, exactly once, same order. `KNOWN_VALID_DOCUMENTS = 228` is pinned and tested. | 228 = 228; pass |
| **Dropped / duplicated document** | `buildIndex` now refuses (a) `documents.length !== corpus.validDocuments` — “an example was silently dropped or duplicated”, and (b) a duplicate path, naming it. Tested with a doctored report. | both refused by name; pass |
| **Duplicate basenames** | Pinned as **distinct slug**, not refusal: path mirroring gives `a/common.sjon` → `a%2Fcommon` and `b/common.sjon` → `b%2Fcommon`. Exact collisions (same path, or a pathological shared slug) are additionally refused by name. The real corpus has no duplicate basenames, so this is exercised with a two-entry report. | distinct; duplicate path refused; pass |
| **No-placeholder rule** | Every `thumbnail.state: "unavailable"` entry has exactly the keys `state, reason` — no `path`, no `sha256`, no dimensions; **152** such entries. Every committed entry has a path, kind, width, height, sha256, provenance. | pass |

The generator stores the rule once as `SLUG_RULE` and copies it into the index
top level as `slugRule`, so the test cannot drift from the stated rule.

## 2. Step 2 — index-to-compiler agreement

`tests/npm/gallery-agreement.test.js` reads the committed index and runs the
built CLI directly (never the generator's measurement helpers) for a fixed
sample of **12 documents**: `simple_triangle`, `frame_guards`,
`frame_controls`, `pass_fbm_noise_fragments`, `mip_chain`, `boids`, `teapot`,
`dragon`, `webgpu_particles`, `draw_graph_after`,
`texture_write_formats_wide`, `inferred_uniforms_two_slots`. That covers a
simple document, one and two controls, sugar/fragments, a document with no
authored WGSL, compute, a large mesh, a draw graph, a wide texture format and
inferred uniforms.

| Index field | Independent source in the test | Agreement | Fail-probe |
|---|---|---|---|
| `sourceBytes` | `Buffer.byteLength(readFile(document))` | 12/12 | index mutant RED; generator mutant RED |
| `payloadBytes` | fresh `pngine compile` file size | 12/12 | both RED |
| `payloadSha256` | sha256 of the fresh compile bytes | 12/12 | both RED |
| `capabilities.*.supported` / `.refusals` | fresh `validate <doc> --target <all 9> --json` (exit 1 is expected when a target refuses; the JSON is still complete) | 12 docs × 9 surfaces | both RED |
| `entryPoints` | fresh `inspect --json` `wgsl_shaders[].entry_points` | 12/12 | both RED |
| `pipelineCount` | `create_render_pipeline` + `create_compute_pipeline` commands in `initialization` + `first_frame` of `inspect --json` | 12/12 | both RED |
| `shaderCount` | `inspect --json` `wgsl_shaders.length` | 12/12 | both RED |
| `controls.count` | `types --json.controls` | 12/12 | both RED |
| `controls.items` | `inspect`’s human `Controls:` defaults + `validate --json uniformIdentity.controls` names | 12/12 (sample contains 1- and 2-control documents) | both RED |
| `uniforms.count` / `.names` | `types --json.uniforms` + the generated `.types.ts` `Uniforms` interface | 12/12 | both RED |

**Why the controls join is three commands:** no single CLI surface carries
control name + default + type today. `types --json` is authoritative for the
count; `validate --json`’s `uniformIdentity.controls` names them; `inspect` is
the only surface that prints the authored defaults. The generator and the test
perform the same join, and both sides are asserted. This is the Task 1 finding,
not a new shortcut.

**Whole-index regeneration:** the test measures the full 228-document corpus
with `buildReport()` and compares both `renderArtifact()` and `renderIndex()`
byte-for-byte with the committed fact table and index. This is exactly what
`--regen` writes; the test passes (duration 227 s inside the npm gate, reported
as `is byte-for-byte what --regen writes from a fresh full-corpus measurement`).
The committed fact table itself is unchanged by this task.

**Fail-probes (one per field, both levels):**

- `.agent/control/task-p15-t3-failprobes-generator.mjs` mutates each mapping in
  `buildIndex` (sourceBytes, payloadBytes, payloadSha256, capabilities,
  entryPoints, pipelineCount, shaderCount, controls, uniforms), runs the
  sentinel provenance test, records **9/9 RED**, restores the generator and
  byte-compares it. Log/JSON:
  `task-p15-t3-failprobes-generator.{log,json}`; restored **64,802 bytes
  byte-identical**.
- `.agent/control/task-p15-t3-failprobes-index.mjs` mutates each value in the
  committed index (same nine fields), runs the direct CLI agreement suite,
  records **9/9 RED**, restores the index and byte-compares it. Log/JSON:
  `task-p15-t3-failprobes-index.{log,json}`; restored **617,730 bytes
  byte-identical**.

RED before implementation: the new tests first failed because `SLUG_RULE` /
`slugFor` did not exist (`task-p15-t3-red-index.log`,
`task-p15-t3-red-agreement.log`), and the malformed-entry browser test first
failed with zero articles because the summary count read
`entry.thumbnail.state` outside the per-entry guard
(`task-p15-t3-browser.log`).

## 3. Step 3 — committed thumbnails cannot rot silently

`every committed thumbnail exists and matches the recorded sha256 and
dimensions` is the golden gate. It reads every committed entry (**76**:
render snapshots + sample posters), hashes the actual file bytes, and compares
to `thumbnail.sha256` in the index, as well as the recorded width/height. It
also re-asserts the file exists and is a PNG. The 152 unavailable entries are
checked for the absence of a path/hash by the no-placeholder test.

**Honesty note — what this does and does not prove.** This gate proves
*stability of the committed asset*: the bytes the index names are still the
bytes that were committed, so a replaced, truncated or deleted render fails
instead of appearing under the same caption. It does **not** prove the image
matches the document. That equivalence was established when each render was
committed (native-GPU snapshots on a Metal host, or the site’s sample posters)
and cannot be re-established on this GPU-less host. No new renders were made,
and no pixel-content claim is made anywhere in this task.

## 4. Steps 4, 6 and 7 — the DOM in a real browser

Committed spec: `tests/e2e/gallery.spec.js` (6 tests). Run against the real Vite
dev server (`npm run dev -- --port 5180 --strictPort`, root
`zig-out/playground`) with headless bundled Chromium:

```
LD_LIBRARY_PATH=$HOME/.cache/chrome-deps npx playwright test tests/e2e/gallery.spec.js --workers=1 --reporter=list
```

Result: **exit 0, 6/6 passed in 21.5 s**. The page needs no WebGPU; no GPU
flags or adapter are involved. Evidence: `task-p15-t3-browser-green.log`; the
one-off metrics probe (`task-p15-t3-browser-probe.mjs`) records the same counts
in `task-p15-t3-browser-metrics.json`, with screenshot
`task-p15-t3-gallery-page.png` (page chrome only; **no pixel claim**).

### Step 4 — generated DOM

| Check | Measured |
|---|---|
| Entries | **228** articles, exactly the index’s 228 paths in order |
| Name / payload size | every entry matches `entry.name` and `Intl.NumberFormat` of `payloadBytes` (e.g. first entry `alpha_to_coverage`, `3,890 B`) |
| Capability summary | **2,052** badges = 9 surfaces × 228; each text is `surface supported/refused` and each refused badge’s tooltip is the index’s joined refusal messages |
| Images | **76** `<img>` in exactly the 76 committed entries; **152** unavailable entries have no image; **152/152** carry the explicit “Thumbnail unavailable…” sentence |
| Loaded images | after scrolling the whole list: **76/76 complete**, natural width/height equal the index’s width/height, **0 broken** |
| Coverage sentence | exact index sentence: “real renders available for 76 of 228 documents; the rest show their payload facts without a picture” |
| Summary | “228 entries · 76 committed real renders · 152 unavailable” |
| Errors | **0 console errors, 0 page errors** |

### Step 6 — lifecycle

- DOM nodes before the full scroll: **9,519**; after scrolling to the end and
  back: **9,519** (exact equality, not a tolerance); after navigating to
  `about:blank` and returning to the gallery: **9,519**.
- Listener audit: **14 active** window/document listeners on both visits, i.e.
  **no accumulation**. These 14 belong to the Vite dev client (HMR); the
  gallery’s own inline module registers none (source check). The spec also
  attaches a `pageerror` listener around the away/return navigation, detaches
  it, and asserts no error surfaced.
- No page or console errors across scroll, away/return or reload.

### Step 7 — offline and failure

- First visit request list before scrolling: **5 requests** — 1 document,
  3 scripts (Vite client / module graph), and exactly **1 fetch/xhr**
  (`/gallery.json`). `gallery.json` is the **only** `.json` request; the 76
  image requests are assets, not facts. Assertion is on the captured request
  list, not on source reading.
- Missing `gallery.json` (route fulfilled 404): coverage reads “Could not load
  the generated index: gallery.json returned 404”, the error class is set,
  `#entries` has **0** articles, and there is no page error — a clear failure,
  not a blank page.
- Malformed entry (route fixture removes `thumbnail` from
  `examples/frame_guards.sjon`): **228** articles still render, exactly **1**
  `.entry-error` names `examples/frame_guards.sjon`, the other **227** keep
  their name/payload facts, the summary adds “1 could not be rendered”, and
  there are no page/console errors. The page’s outer index-shape failure path
  is unchanged; only the per-entry render is isolated.

## 5. The five gates (final tree `3a162c67`)

All ran with `ulimit -c 0`; Zig used `--cache-dir /var/tmp/zigcache-pngine`.

| # | Command | Exit | Result / evidence |
|---|---|---:|---|
| 1 | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 176/176 steps, 2641/2641 tests; `gallery-facts table and gallery index are current; gallery page is attached`. `task-p15-t3-gate-test.log` |
| 2 | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 106/106 steps, 1911/1911 tests. `task-p15-t3-gate-standalone.log` |
| 3 | `node --test tests/npm/*.test.js` | **0** | 3107 tests: 3102 pass, 5 skipped, 0 fail, 330.1 s. The new suites: 20 index tests + 5 agreement tests; the full-index regen test is line 1130 (227 s). `task-p15-t3-gate-npm.log` |
| 4 | `npm run test:types` | **0** | tsc clean; 11 snapshot families; 6 sidecars; 45 agreement cases. `task-p15-t3-gate-types.log` |
| 5 | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1235 file(s) would change`; gallery table/index current, page attached. `task-p15-t3-gate-drift.log` |

Browser suite (not one of the five gates, required by the task):
`LD_LIBRARY_PATH=$HOME/.cache/chrome-deps npx playwright test
tests/e2e/gallery.spec.js --workers=1 --reporter=list` → **exit 0, 6/6**,
`task-p15-t3-browser-green.log`.

## 6. Files changed

Code commit `3a162c67`:
- `scripts/measure-gallery-facts.mjs` — `SLUG_RULE`/`slugFor`, index `slug`
  and `slugRule`, inventory/duplicate/slug refusals, committed-thumbnail
  `sha256`, page contract now requires the per-entry failure marker.
- `docs/plans/vgpu/15-gallery-index.json` — regenerated: 617,730 B, 23,937
  lines; 228 entries, 228 unique slugs, 76 committed thumbnails with sha256,
  152 unavailable. The fact table is byte-unchanged.
- `tools/gallery/gallery.html` — per-entry try/catch with a visible fallback;
  safe summary counting; the page still holds no copied facts.
- `tests/npm/gallery-index.test.js` — step 1 and step 3 gates (20 tests).
- `tests/npm/gallery-agreement.test.js` — step 2, direct CLI agreement +
  whole-index regeneration (5 tests).
- `tests/e2e/gallery.spec.js` — steps 4/6/7 (6 Playwright tests).

Report/evidence commit (`.agent/` is gitignored, so force-added):
- `task-p15-t3-report.md` (this file)
- `task-p15-t3-red-{index,agreement}.log`
- `task-p15-t3-regen.log`
- `task-p15-t3-failprobes-{generator,index}.{mjs,log,json}`
- `task-p15-t3-browser.log`, `task-p15-t3-browser-green.log`,
  `task-p15-t3-browser-probe.{mjs,log}`, `task-p15-t3-browser-metrics.json`,
  `task-p15-t3-gallery-page.png`
- `task-p15-t3-build-web{,2}.log`
- `task-p15-t3-gate-{test,standalone,npm,types,drift}.log`

## 7. Risks and limits

- **Browser prereq:** the Playwright spec skips if the generated index or
  `zig-out/playground/gallery.html` is absent, with a message to run
  `zig build web` (a release cut can strip `docs/plans/` and `tests/`). This
  run built the page first; the spec is not silently green on a fresh tree
  without that step.
- **Listener count is a dev-server measurement.** The 14 listeners are the Vite
  HMR client’s; the page itself registers none. The gate asserts equality
  across navigation, not zero, so the HMR client cannot make a leak invisible.
- **Thumbnail hash is asset stability, not image-to-document equivalence** —
  restated from §3; no new render, no pixel check.
- **The npm gate now costs an extra full-corpus measurement** (~227 s) because
  the step-2 brief asks the whole index to be regenerated in-test. `zig build
  test`/`drift` already pay the same measurement through the existing
  gallery-facts check.
- **The slug is new index surface.** The page does not display it; it exists so
  a duplicate basename has a stable identity and the rule is testable. The
  index schema string stays `pngine-gallery-index-v1` (an additive field, no
  consumer broken; the page reads the fields it already used).
- **GitNexus unavailable**, as stated at the top.
