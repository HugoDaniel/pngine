# VGPU-18 Task 2 — adaptive quality as a document pattern and a host recipe

**Status: complete.** No engine feature, no new form, no new CLI flag, no
capability move and no pixel claim. Start head `bf40bc1d` (clean); implementation
commit **`c37651d5`**; the report/evidence commit is named in the handoff reply.

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Brief: `.agent/control/task-p18-t2-pattern.md`. Measurement it builds on:
  `docs/plans/vgpu/18-performance-facts.md` (finding 3: the selector protocol
  already exists; `getStats()` is not a performance instrument).
- New example: `examples/adaptive_quality.sjon` (6764 B, 173 lines).
- New recipe: `docs/adaptive-quality.md` (11474 B, 213 lines).
- New test: `tests/npm/adaptive-quality.test.js` (5 tests).
- GitNexus was unavailable in this session: this checkout has no `.gitnexus/`
  directory and the tool catalog exposed no GitNexus repo/query/context/impact
  tools. No graph edge is used as evidence; every claim below is from the
  checked-in source, the built CLI, the committed traces or the gate commands.

## 1. The worked document

`examples/adaptive_quality.sjon` declares three real render pipelines up front,
bound to one `(control :name quality :default 1)`, then chooses an arm with
`(select :name chooseTier :on quality …)`. The select is sugar for ordered
guarded step-groups (pngine/select-v1); the first matching case wins.

| Tier | Control value | Pipeline | Cost shape | Fullscreen draws | Frame commands |
| --- | --- | --- | --- | ---: | ---: |
| Low | `0` (and any finite value `<= 0`) | `lowPipe` | one flat, single-sample gradient draw | 1 | 7 |
| Middle | `1` (authored default) | `midPipe` | four-octave value-noise fBm; two seeded layers blended | 2 | 8 |
| High | `2` (and any finite value `>= 2`) | `highPipe` | twelve-octave fBm over two noise fields; four seeded layers blended | 4 | 10 |

The document's selector, verbatim:

```sjon
(select :name chooseTier :on quality
  (case :at-most TIER_LOW :perform [lowPass])
  (case :at-most TIER_MID :perform [midPass])
  :else [highPass])
```

`TIER_LOW` is `0`, `TIER_MID` is `1`. `first-instance` seeds the layer inside
one pipeline, so the tier's sample count does not require extra pipelines.

The switch changes only predeclared work. The initialization stream creates
three render pipelines (`create_render_pipeline` × 3) and three bind groups; the
compiled payload is 3290 B with sha256
`62c1bfcfe687513042a393be9091ee868be7db57f34f9f22d8429e42764582c1`.
Compiling from the manifest derives `entryPoints: 4`, `pipelines: 3`,
`shaders: 1`, one uniform and one control, both named `quality`. A control switch
does not create a pipeline.

## 2. The three command streams

Measured with the built CLI (all rows `device: "wamr"`, `pixelEvidence: false`,
`status: "ok"`):

```sh
zig-out/bin/pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=0
zig-out/bin/pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=1
zig-out/bin/pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=2
```

| Control value | Commands | Draws | Pipeline sets | Bind-group sets | Bound pipeline |
| --- | ---: | ---: | ---: | ---: | --- |
| `quality=0` | **7** | 1 | 1 | 1 | `lowPipe` |
| `quality=1` (default) | **8** | 2 | 1 | 1 | `midPipe` |
| `quality=2` | **10** | 4 | 1 | 1 | `highPipe` |

The command names differ only where the selected arm differs: low is
`write_buffer, begin_render_pass_f32, set_pipeline, set_bind_group, draw,
end_pass, submit`; middle inserts a second `draw`; high inserts four. The frozen
traces pin the pipeline id and the draw arguments too.

`tests/npm/adaptive-quality.test.js` pins the three streams, the 1/2/4 draw
counts, the three distinct total counts, the default arm and the pipeline count,
and prints the counts on every run:

```text
adaptive_quality: quality=0 7 commands/1 draws; quality=1 8 commands/2 draws; quality=2 10 commands/4 draws
```

Golden traces (generated with `ZIG_LOCAL_CACHE_DIR=/var/tmp/zigcache-goldens
zig build gen-goldens -- --regen`; no `--cache-dir` passthrough):

| Trace | Calls (init + frame) | Pinned stream |
| --- | ---: | --- |
| `tests/zig/golden/adaptive_quality.trace` | 16 | default quality 1, `set_pipeline id=1`, two draws |
| `tests/zig/golden/adaptive_quality.quality0.trace` | 15 | quality 0, `set_pipeline id=0`, one draw |
| `tests/zig/golden/adaptive_quality.quality2.trace` | 18 | quality 2, `set_pipeline id=2`, four draws |

Both end-tier lanes are opt-in `guarded_fixtures` entries in
`tests/zig/sjon_golden.zig`, with matching anonymous imports in `build.zig`,
so a changed guard arm or draw count moves a committed trace.

## 3. Out-of-range decision

**Decision: finite out-of-range values are clamped by the document's ordered
select ladder, not refused.** The CLI's `--control` has no per-control range
metadata: `src/cli/control_args.zig` accepts any value `parseFloat` can read
that is finite, and refuses only a malformed spelling or a non-finite value
(NaN/±inf) before any output. The range is therefore the document author's.

The example makes the clamp explicit:

- `quality=-1` runs `lowPass`, identical to `quality=0`;
- `quality=3` runs `highPass`, identical to `quality=2`;
- `quality=NaN` exits 1 with `Error: invalid --control 'quality=NaN': value
  must be finite`, and stdout stays empty (no JSON report started).

`tests/npm/adaptive-quality.test.js` pins both halves: the negative and
above-range command summaries equal their in-range end tiers, and the non-finite
spelling is refused. A document without a catch-all `:else` would run nothing
when no case matches; that is stated in the recipe as the alternative authors
must decide and pin.

## 4. The host recipe

`docs/adaptive-quality.md` is the page a host author follows. It covers the
worked example, the command-stream proof, predeclared-not-dynamic, the signal
inventory, the hysteresis loop, failure modes and battery/thermal honesty.

### Signal table, including what each signal is not

| Signal | What it is | What it is **not** | Mapping |
| --- | --- | --- | --- |
| Device pixel ratio and canvas size | physical pixels the canvas will shade | not a speed measurement and not GPU work by itself | starting cap; a large physical target starts Middle/Low; resize resets dwell |
| `navigator.hardwareConcurrency` | coarse, privacy-reduced logical-core hint | not GPU capability, memory or a present-rate measure; browsers may cap/round it | starting tier only |
| `navigator.deviceMemory` where present | coarse RAM bucket in GiB | not GPU memory, not a WebGPU limit, not universal, privacy-reduced | starting tier only; absent means "no opinion" |
| `prefers-reduced-motion` | a user preference for less motion | not a performance signal, and not permission to ignore the request | consent cap: Low; do not auto-upgrade out of it |
| `document.visibilityState` | page/tab visibility | not a slow frame; hidden-tab RAF throttling is a visibility event, not GPU load | pause sampling, reset hysteresis on return, do not change tier for the gap |
| Playback-clock delta from `beforeDraw` | playback-clock advance since the previous driver draw | not wall/display time, not CPU encode, not GPU duration; unclamped across hidden tabs; intentional `fps` caps enlarge it by design | compare against the intended budget and require a sustained trend |
| `getStats()` | live/total GPU objects, executed command buffers, WASM bytes, lifecycle flags | **does not measure performance**; no timing, no per-frame command count, no GPU/CPU cost; `frameCount` is loaded frame definitions, not presented frames | never feed it to quality; leak/lifecycle use only |

The recipe's loop is sample on draws → normalise against the intentional cap →
hysteresis (example rule: 2 s sustained over-budget to drop one tier, 8 s
sustained under-budget to raise one, 2 s cooldown, reset on visibility change
and resize) → one `setUniform(p, "quality", tier)` / `beforeDraw` patch → the
next draw uses it. It records the failure modes (out-of-range, non-finite,
unknown name, fast frames with no GPU feedback, two writers) and states plainly
that a page cannot observe thermals directly, that battery APIs are proxies at
best, and that a conservative one-way High-to-Low transition is honest about
that uncertainty. GPU timestamps/occlusion/readback are diagnostic-only and must
not enter a control (the no-GPU-feedback contract).

The page's `sjon` fence is run by `check-doc-fences`; it is a fragment, so the
three allowed `not_cross_ref` diagnostics are the expected class.

## 5. Installed content and the pull proof

`npm/pngine/scripts/package-content.mjs` gained the allowlist entries:

- `DOC_SPECS`: `docs/adaptive-quality.md` → package `docs/adaptive-quality.md`,
  title "Adaptive quality", topics `adaptive`, `controls`, `quality`.
- `EXAMPLE_SPECS`: id `adaptive_quality`, summary "Three predeclared quality
  tiers selected by one host control, with deterministic inspect streams",
  topics `adaptive`, `controls`, `quality`,
  entry `examples/adaptive_quality.sjon`, CC0-1.0, first-party.

Staging output:

```text
  staged npm/pngine/docs/adaptive-quality.md
  staged npm/pngine/examples/adaptive_quality.sjon
  staged npm/pngine/content-manifest.json
package-content: staged 13 docs and 10 examples at 4.4.0
```

`npm/pngine/content-manifest.json` records the derived facts:

- example `adaptive_quality`: validate `ok` / 0 diagnostics; compile 3290 B with
  sha256 `62c1bfcfe687513042a393be9091ee868be7db57f34f9f22d8429e42764582c1`;
  entry points 4, pipelines 3, shaders 1; uniforms and controls both
  `{count: 1, names: ["quality"]}`;
- verification is `{"pixels":"unverified"}` — no pixel claim;
- `files` lists the single source `examples/adaptive_quality.sjon` (6764 B,
  sha256 `9d8d603b349f7085e2add5f7eb1bb0bda083b7c03b9d0dc537bf0e47bbdb54f8`);
- capabilities derive the honest verdicts: viewer/dev/core/play/inspect/native
  supported; mini and html refused because neither can carry a control table;
  node refused because plan 03 has not landed;
- the doc entry records 11474 B and sha256
  `4f2eea976abc47ee8f4d90a730ad34ae5b61ab584d29403ca5da99c615eff902`.

`.gitattributes` adds `/docs/adaptive-quality.md` and
`/examples/adaptive_quality.sjon` as LF text, matching the manifest-hashed
sources.

**Pull proof.** The checker pulls each manifest file into a fresh temporary
directory (`mkdtempSync`) and runs validate/compile/types/inspect from that
pulled destination, never beside the checkout; the test also `npm pack`s,
extracts into a temporary `node_modules/pngine`, and compares every staged
doc/example byte to its source. Results:

```text
node npm/pngine/scripts/package-content.mjs --check --cli zig-out/bin/pngine
package-content: OK — 13 docs, 10 examples, 15 example files at 4.4.0

node --test tests/npm/package-content.test.js
36 tests, 36 pass, 0 fail (includes the fresh-pull checker and the pack/install proof)
```

## 6. Derived measurement refresh (corpus grew by one)

Adding one valid example necessarily moves every drift-gated corpus
measurement. These are regenerated derived evidence, not engine changes:

- `docs/plans/vgpu/18-performance-facts.md`: 230 valid docs; 104 documents with
  >1 pipeline; 414 instantiated pipelines; 12 quality-knob documents; new row
  `adaptive_quality` at 8/8 frame commands, 2 draws, 3 pipelines. Regenerated
  with `node scripts/measure-performance-facts.mjs --regen --cli
  zig-out/bin/pngine`; `KNOWN_*` constants and the test updated.
- `docs/plans/vgpu/15-gallery-facts.md` + `15-gallery-index.json`: 230 valid
  docs, 76/230 thumbnails, 8 control documents / 10 controls; the new record
  carries `slug: adaptive_quality`, 6764 source bytes, 3290 payload bytes,
  payload sha256 above, 3 pipelines and an `unavailable` thumbnail (no
  placeholder). Regenerated with `node scripts/measure-gallery-facts.mjs
  --regen --cli zig-out/bin/pngine --executors-dir zig-out/executors`.
- `docs/plans/vgpu/16-discoverability-facts.md`: 18 top-level reference docs
  (15 shipped, 3 held back), 230 valid examples, manifest 13 docs / 10 examples
  / 15 example files. Regenerated with `node
  scripts/measure-discoverability-facts.mjs --regen --cli zig-out/bin/pngine`.
- `tests/fixtures/vgpu-compile-inference-v1.json`: valid=230, source=1248288 B.
- `tests/fixtures/vgpu-wgsl-packages-v1.json` + the generated record in
  `docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md`: valid=230, all=592,
  inline shader-module forms 300→301.
- `tests/npm/cli-output-snapshots.test.js`: curated listing is now ten
  examples; aggregate uniforms 25, identityRows 20, buffers 9, textures 2,
  controls 3, conflicts 0.
- `npx`/npm-facing tests whose pinned counts follow the curated set were updated
  (`gallery-*`, `discoverability-facts`, `performance-facts`,
  `package-content`).

## 7. Gates (fresh, on the committed implementation)

All runs used `ulimit -c 0`; Zig gates used `--cache-dir
/var/tmp/zigcache-pngine`. Golden regeneration used
`ZIG_LOCAL_CACHE_DIR=/var/tmp/zigcache-goldens` and did not pass `--cache-dir`
through to the regen executable.

| Gate | Command | Exit | Evidence |
| --- | --- | ---: | --- |
| Full test | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | 179/179 steps, **2641/2641 tests passed** |
| Standalone | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | 106/106 steps, **1911/1911 tests passed** |
| SJON goldens | `zig build test-sjon-golden --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | 7/7 steps, **20/20 tests passed** |
| npm | `node --test tests/npm/*.test.js` | 0 | 3192 tests, **3187 pass, 5 skip, 0 fail** |
| Types | `npm run test:types` | 0 | tsc clean, 45 agreement cases, 11 snapshot families |
| Drift | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | every generated artifact current; package-content OK |

The 5 npm skips are environmental/pre-existing: one native surface test skips
because this CLI is built without `-Dgpu-native`, and four GPUWeb CRD
comparisons skip because `external/gpuweb/spec` is absent.

Standalone doc-fence check (also inside drift):

```text
node scripts/check-doc-fences.mjs --check --cli zig-out/bin/pngine docs/adaptive-quality.md
check-doc-fences: OK — 1 sjon fence(s) in 1 file(s) validate (3 fragment diagnostic(s) allowed, 0 negative(s) refused as marked).
```

## 8. Changed files

Implementation commit `c37651d5` (32 files, +1410/−169):

- **Example, proof, golden infrastructure**: `examples/adaptive_quality.sjon`,
  `tests/npm/adaptive-quality.test.js`, `tests/zig/sjon_golden.zig`,
  `build.zig`, `tests/zig/golden/adaptive_quality{.trace,.quality0.trace,.quality2.trace}`,
  `examples/README.md`.
- **Recipe / discovery**: `docs/adaptive-quality.md`, `README.md`,
  `scripts/check-doc-fences.mjs`.
- **Installed content**: `npm/pngine/scripts/package-content.mjs`,
  `npm/pngine/content-manifest.json`, `npm/pngine/docs/adaptive-quality.md`,
  `npm/pngine/examples/adaptive_quality.sjon`, `tests/npm/package-content.test.js`,
  `.gitattributes`.
- **Derived measurements and their pinned tests**:
  `docs/plans/vgpu/{11,15,16,18}-*.md`,
  `docs/plans/vgpu/15-gallery-index.json`,
  `tests/fixtures/vgpu-{compile-inference,wgsl-packages}-v1.json`,
  `scripts/measure-{performance,gallery,discoverability}-facts.mjs`, and the
  matching `tests/npm/{performance-facts,gallery-facts-measure,gallery-index,discoverability-facts,cli-output-snapshots}.test.js`.

## 9. Risks and limitations

- **No pixel or GPU claim.** The proof is the CPU/WAMR command stream and the
  control value; every inspect row says `device: "wamr"` and
  `pixelEvidence: false`. The tiers' shader loop counts and draw counts are
  authored cost shapes, not measured GPU durations.
- **No engine feature was added.** This is an example, a recipe, tests and
  derived-content regeneration. If a future task wants a real performance
  signal, it remains GPU-gated work (plan 18 §3), not something this pattern
  invents.
- **The range is authored, not declared.** `--control` will accept any finite
  f32; the clamp lives in this document's select order. Editing the case ladder
  changes that behavior, and the test/golden lanes are the tripwire.
- **Regression evidence is per-fixture.** Goldens freeze the three streams and
  the default; they do not execute on a GPU, so a WebGPU backend bug in one
  pipeline would not be caught here.
- **Corpus-wide measurement artifacts move with the corpus.** Any future
  example addition will require the same reviewed regeneration; the `KNOWN_*`
  guards and drift gate are what make that explicit.
- **GitNexus coverage is unavailable**, as stated at the top; source and gate
  evidence were used instead.

## 10. Report artifact

`.agent/control/task-p18-t2-report.md` (this file), plus the gate/red/green logs
under `.agent/control/task-p18-t2-*.log`.
