# VGPU-18 Task 3 — closing record: `Subset landed`

**Status: complete — documentation, index and report only.** Start head
`bb6ccbc6` (clean). Documentation commit **`c4d90f38`**
(`docs(plans): close VGPU-18 as a subset (VGPU-18 3)`). This report, its five
gate logs and the command-count log are the second commit; the handoff reply
names its id.
Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
`agent/pngine50`.

No source, test, schema, generated artifact or capability file was changed. No
GPU, render, SwiftShader probe or browser run was made by this task; the
software/hardware WebGPU split is **not applicable** because the task carries
no WebGPU evidence of either kind. The three command counts were re-measured on
this tree with the built CLI's CPU/WAMR `inspect` path (see §5); every row says
`device: "wamr"` and `pixelEvidence: false`.

**GitNexus coverage unavailable.** This checkout has no `.gitnexus/` directory
or `.gitnexus/run.cjs`, and the session catalog exposes no GitNexus repo/query/
context/impact/change tools (`search` returned zero GitNexus items, and the MCP
resource list is empty). No graph edge is used as evidence and no impact/change
analysis was possible. Every claim below is from the checked-in artifacts, the
prior task reports, the fresh command probe, or the five closing gates. The
diff is documentation only; no existing symbol was edited.

## 1. The record's outline

`docs/plans/vgpu/18-profiling-and-adaptive-quality.md` gains a
`## Subset landed, remainder open (2026-11-30)` section between the TDD
sequence and the long-tail table. Its parts:

1. **Opening scope — not complete.** Adaptive quality landed as a document
   pattern plus a host recipe with **zero engine change**; diagnostic profiling
   that may observe GPU timestamps is not runnable on this host. Implementation
   commits: measurement `36bfe8c5` / record `bf40bc1d`; pattern `c37651d5` /
   record `bb6ccbc6`. Both pattern files are in the installed package content
   (verified from `npm/pngine/content-manifest.json`).
2. **The measurement in numbers.** 230 valid documents (362 invalid excluded),
   104 with more than one instantiated pipeline, 12 with an authored quality
   knob, 6 with both; median frame-0 commands 9, maximum 407. Every row is the
   CPU/WAMR command stream, never a GPU cost or duration. The three findings
   that carried the task are named: the selector protocol already exists;
   `getStats()` is not a performance instrument; the WASM→JS command buffer
   exposes no public per-frame command count.
3. **The pattern's proof.** `examples/adaptive_quality.sjon` declares
   `lowPipe` / `midPipe` / `highPipe` and one `quality` control.
   `inspect --json --frames 0` reports **7 / 8 / 10 commands** and **1 / 2 / 4
   draws** at `quality=0 / 1 / 2`, selecting the three pipelines in order. Net
   engine cost: **zero** — no form, opcode, ABI field, cap or runtime surface
   was added.
4. **The finding that shrank the plan, stated as a lesson.** An XL plan became
   a document + host recipe + gates because `setUniform` on a declared control,
   read by the next draw, already is the selector protocol. Without the
   measurement first, the plan would have specified a quality subsystem, a new
   ABI surface and a cap increase to do what `setUniform` already does.
   **Measure first; let the measurement delete the plan's centre.**
5. **The `getStats()` trap, named explicitly.** It looks like a performance
   API and is not one: retained GPU-object counts, executed command buffers,
   WASM bytes and lifecycle flags; its `frameCount` is the number of loaded
   `(frame …)` definitions, not frames presented. It has no timing and no
   per-frame command count — it is a **lifecycle/leak instrument**, and the
   most likely mistaken dependency a future host author will reach for. The
   only timing exposed is the playback clock, which is not encode,
   submit-to-callback or GPU duration.
6. **The pattern's contract in one actionable paragraph.** Sample proxies →
   apply a dwell rule → write one control → the next draw uses it. All tiers
   are predeclared because the artifact is compiled data, so a switch allocates
   nothing but startup/resident cost is paid up front. Out-of-range values
   behave as the measured document does: the ordered `:at-most` ladder clamps
   `quality <= 0` to Low and `quality >= 2` to High; a document without a
   catch-all `:else` runs nothing when no case matches.
7. **The remainder, precisely.** (a) GPU timestamp profiling is unavailable
   (`/dev/dri` absent, no `wgpu-native`/Dawn); closing condition is a native or
   browser host recording per-pass timestamps for a fixed corpus, compared
   against this task's CPU-side command counts so the two proxies can be
   correlated. (b) The real GPU-load half of the adaptation loop is unmeasured:
   the recipe's signals are page-side proxies, and whether a tier holds a frame
   budget is a GPU measurement. (c) An in-engine profiler is **not built and
   not implied**: the command buffer has no public per-frame count, so a future
   profiler is a new decision, not a remainder of this plan.
8. **Arithmetic.** Five complete + twelve subsets + one Draft = eighteen.

The record deliberately does **not** claim GPU flags, timestamps, presented
FPS, resident GPU memory or a profiler surface.

## 2. The four index strings as applied (quoted)

**Plan 18 header** (`docs/plans/vgpu/18-profiling-and-adaptive-quality.md:3`):

```text
**Status: Subset landed (2026-11-30); GPU timestamp profiling and real-load evidence open** · Size: **XL** · Depends on: 01/02; adaptation uses 05/09/10; profiling would use 03/14 · Created 2026-11-23
```

**18's roadmap cell** (`docs/plans/vgpu/README.md:79`):

```text
| [18 — Profiling and adaptive quality](18-profiling-and-adaptive-quality.md) | Named CPU/GPU evidence and conservative host quality policy | XL | Subset landed (2026-11-30); GPU timestamp profiling open |
```

**`docs/plans/vgpu/README.md` status line** (`:5`, the arithmetic the brief
names):

```text
The set counts **5 complete plans + 12 subsets (03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16, 18) + 1 Draft = 18 plans**.
```

Its `Status:` line (`:3`) was also updated; the applied tail reads:

```text
... 16 subset landed (2026-11-29), packed offline consumer and MCP parity open; 18 subset landed (2026-11-30), GPU timestamp profiling and real-load evidence open; 1 Draft plan** · Created 2026-11-23
```

**`docs/plans/README.md`'s `vgpu/` row** (`:70`, full applied row):

```text
| [vgpu/](vgpu/README.md) | **VGPU comparison roadmap** (2026-11-23, 01, 02, 05–07 complete (2026-11-27), 03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16 and 18 subsets landed (2026-11-27 / 2026-11-30): real render and golden evidence open for 03/04; real-pixel equivalence and general synthesis open for 08; real-pixel, real-performance, static-export and lifecycle evidence open for 09; browser pixel evidence and the acknowledged-drain decision open for 10; browser protocol, packed tarball, workspace policy, public stdlib and execution gates open for 11; real Vite/browser integration open for 12; structs/aliases, broader source artifacts and real-GPU evidence open for 13; real-device reads, Node parity and external capture open for 14; all-state control evidence and the packed consumer open for 15; packed offline consumer and MCP parity open for 16; GPU timestamp profiling and real-load evidence open for 18): baseline evidence; capability registry, target verdicts, refusal goldens; scoped uniform identity, one resolver, generated types; general layout metadata and packing; typed host API and deterministic type generation; verification-suite parser and dry doctor report; widened one-time setup/bakes with no new wire record; 5 complete + 12 subsets + 1 Draft = 18 plans: artifact-first improvements rather than a TypeScript/framework port. Ordered through measurement/capability contracts, scoped reflection and general WGSL layouts, real typed host APIs, headless execution and verified draw suites, explicit one-time setup/bakes, playback hooks, compile-time inference, plain-WGSL packages/HMR/hygiene, direct readback and external capture, a generated example gallery, versioned offline docs/agent evals, then the remaining shared-device multi-canvas work. The README carries the dependency graph, serial and parallel orders, shared TDD/long-tail policy, and the no-GPU-feedback/plain-WGSL/compatibility invariants. WebGPU Inspector and Spector.GPU are optional diagnostic evidence, never production dependencies or substitutes for real pngine pixel tests |
```

## 3. Arithmetic

Five complete plans — 01, 02, 05, 06, 07. Twelve subsets — 03, 04, 08, 09, 10,
11, 12, 13, 14, 15, 16, **18**. One Draft — 17. **5 + 12 + 1 = 18.** VGPU-18
is the twelfth subset, not a completion. The previous state was
`5 complete + 11 subsets + 2 Draft = 18`; only 18 moved, from Draft to subset.
No other plan status changed.

## 4. Journal

Entry **§496**, appended to `docs/journal.md`:

```text
### 496. Profiling and adaptive quality close as a subset: an XL plan that needed no engine feature, and an API that looks like a performance instrument but counts leaks (2026-11-30)
```

The entry carries the zero-engine-cost pattern, the three command counts, the
measurement-shrank-an-XL-plan lesson, the `getStats()` trap, the contract, the
three-part remainder, and the arithmetic. `node scripts/journal-toc.mjs`
regenerated the index from **480 entries (§16–§495)** to **481 entries
(§16–§496)**; no other journal line changed.

## 5. Verification evidence

### The three command counts (fresh at `bb6ccbc6`)

Command: `./zig-out/bin/pngine inspect examples/adaptive_quality.sjon --json
--frames 0 --control quality=0|1|2`, reading
`first_frame.summary.total_commands`, `draw_calls` and `device`.

| Control | Frame commands | Draws | Pipeline selects | Device | pixelEvidence |
| --- | ---: | ---: | ---: | --- | --- |
| `quality=0` | **7** | 1 | 1 | `wamr` | `false` |
| `quality=1` | **8** | 2 | 1 | `wamr` | `false` |
| `quality=2` | **10** | 4 | 1 | `wamr` | `false` |

Log: `.agent/control/task-p18-t3-command-counts.log`. These are CPU-emitted
command counts, not GPU costs and not durations.

### The five gates (all exit 0, final docs tree)

| Gate | Exit | Evidence |
| --- | ---: | --- |
| `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `Build Summary: 179/179 steps succeeded; 2641/2641 tests passed` |
| `node scripts/journal-toc.mjs` | **0** | `journal-toc: wrote 481 entries (§16–§496)` |
| `node scripts/check-doc-fences.mjs` | **0** | `86 sjon fence(s) in 10 file(s) validate (69 fragment diagnostic(s) allowed, 6 negative(s) refused as marked)` |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1276 file(s) would change`; `journal-toc: index current (481 sections, §16–§496)`; `package-content: OK — 13 docs, 10 examples, 15 example files at 4.4.0` |
| `node --test tests/npm/*.test.js` | **0** | `tests 3192; suites 492; pass 3187; fail 0; cancelled 0; skipped 5; todo 0` |

Gate logs:

- `.agent/control/task-p18-t3-gate-test.log`
- `.agent/control/task-p18-t3-gate-journal-toc.log`
- `.agent/control/task-p18-t3-gate-doc-fences.log`
- `.agent/control/task-p18-t3-gate-drift.log`
- `.agent/control/task-p18-t3-gate-npm.log`

The 5 npm skips are pre-existing and environmental: one native
surface test skips because this CLI is built without `-Dgpu-native`, and four
GPUWeb CRD comparisons skip because `external/gpuweb/spec` is absent.

## 6. Changed files and commits

**Docs commit `c4d90f38`** — `docs(plans): close VGPU-18 as a subset (VGPU-18 3)`,
4 files, +169/−6:

- `docs/plans/vgpu/18-profiling-and-adaptive-quality.md` — status header and the
  `Subset landed, remainder open (2026-11-30)` record (+111 lines).
- `docs/plans/vgpu/README.md` — `Status:` line, arithmetic line and 18's
  roadmap cell.
- `docs/plans/README.md` — the `vgpu/` row: 18 added to the subset list,
  remainder named, counts corrected.
- `docs/journal.md` — §496 plus the regenerated 481-entry TOC.

**Second commit** — this report, the five gate logs and the command-count log.
The worktree's `.git/info/exclude` lists `.agent/`, so the new control files
were added with `git add -f`; only task-owned files were staged.

No source, test, schema, cap, generated artifact or capability file changed.

## 7. Risks and limitations

- **Documentation only.** The task added no engine feature and fixed no engine
  bug; it records a subset and names the remainder.
- **Command counts are proxies.** The 7/8/10 figures are CPU/WAMR command
  streams. They prove the three documents produce different predeclared work
  under the control; they do not prove GPU cost, duration or pixel correctness.
- **The profiling half's literal artifacts were not built.** The plan's
  `examples/profile_multipass.sjon`, profiling report schema and expanded
  `docs/measuring.md` remain part of the GPU-timestamp remainder; they were not
  silently replaced by the adaptive pattern. The in-engine profiler is
  likewise a new decision, not a remainder.
- **No real-load evidence.** The recipe's signals are page-side proxies;
  whether a tier holds a frame budget on a real GPU is unmeasured, and the
  record says so.
- **GitNexus unavailable**, as stated above; impact/change analysis could not
  be run. The diff is documentation only, so no symbol impact was possible.

## 8. Report artifact

`.agent/control/task-p18-t3-report.md` (this file), plus the five gate logs and
`task-p18-t3-command-counts.log` under `.agent/control/`.
