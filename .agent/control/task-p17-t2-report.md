# VGPU-17 Task 2 — measurement record: measured, condition not met

**Status: task complete — documentation, index and evidence only.**
Plan 17 is recorded as **Measured — condition not met**; it is **not implemented,
not a subset and not complete**. No shared-context code exists, none was added
and none was removed. The plan reopens only as a new decision on the thresholds
below.

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`
- Start head: `0d191360` (tree clean)
- Documentation commit: **`1100a67b`** — `docs(plans): record VGPU-17 as measured, condition not met (VGPU-17 2)`
- This report and its evidence logs are the second commit; the handoff reply names its id
- Source, tests, schema, generated artifacts and caps: **unchanged**

**Software / hardware split.** This task made no GPU or browser run. The evidence
it records is Task 1's **software** SwiftShader probe (Playwright bundled
Chromium), plus CPU/WAMR `inspect` counts. **Hardware evidence is unavailable**
on this host: no passed-through GPU, no `/dev/dri`, no `wgpu-native`/Dawn. The
N > 64 figure is therefore a software floor, never a hardware cap.

**GitNexus coverage unavailable.** `search` exposed no GitNexus repo/query/
context/impact/change tools and MCP resources are not exposed in this session;
this checkout also has no `.gitnexus/run.cjs` runner in the session catalog. No
graph edge is used as evidence, and no impact/change analysis was possible. The
diff is documentation only; no existing symbol was edited.

## 1. The record's outline

`docs/plans/vgpu/17-shared-context-and-multi-canvas.md` gains a closing
`## Measured; condition not met (2026-11-30)` section after `## Non-goals`; the
header now carries the measured status. Its parts:

1. **Never implemented, and this record is why.** No shared-context module,
   `pngine/shared` entrypoint, `createPngineContext` API, worker protocol or
   option exists; `git log --all -S` finds those names only in this plan's
   commits (`601abc5a3` adds the plan; `1100a67b` adds this record, with no
   code). The measurement is `17-shared-context-facts.md` (`8024bd2c`,
   `0613f7d5`) reported at `0d191360`.
2. **The finding and trigger.** The isolated one-instance model allocated N
   workers, N devices, N canvases and N contexts, ran, and released every worker
   on destroy at every realistic N. The trigger is **N > 64 simultaneously live
   independent instances on this host's software adapter**, stated as a floor
   because the WebGPU spec sets no device-count maximum and the HTML standard
   sets no portable worker maximum.
3. **How N was measured.** The real Playwright probe created **20 live
   `pngine()` instances → 20 workers and 20 `GPUDevice`s** (each with its
   `OffscreenCanvas` and `webgpu` context) and `destroy()` left **0 workers and
   0 device losses**; 64/64 trivial worker/device pairs were granted. Plan 15's
   **9,519-node / 14-listener** lifecycle is cited as gallery stability, not as
   an N-device result. Realistic Ns: 0 on the plan-15 facts page, 1 per site
   sample page, 12 in the multi-canvas example, 20 as the brief's high case.
4. **Per-instance cost.** The object table cites the generator-checked source
   lines (`viewer-init.js:113` worker, `worker-core.js:392` device,
   `viewer-init.js:112` canvas transfer, `worker-core.js:408` context,
   `gpu.js:464` dispatcher, `worker-core.js:266` executor), plus 7,471,104 B
   (7.125 MiB) executor memory. Per-document pipelines, bind groups, buffers,
   textures and shader modules are unshareable; the first slice kept the
   executor per payload and shared no pipelines, bind groups, buffers, textures
   or mutable namespaces (`17-...md:45`, `:49`). N=20 is 142.5 MiB of executor
   reservation before buffer/texture bytes.
5. **Isolation argument, kept.** One device lost takes down one payload, not
   every payload on that device; error channels, executor memory, resource IDs
   and clocks stay per-payload. A shared device shares the loss domain and the
   `onuncapturederror` channel; error scopes isolate only with per-instance
   push/pop (`:78`, `:81`). The plan only ever promised an opt-in context.
6. **What would reopen it.** More than 64 simultaneously live instances on a
   real target; a hardware-measured device/worker cap below the target; or a
   measured startup/memory regression at a realistic N that the isolation
   benefit does not justify. Any one reopens it as a **new decision**, not
   leftover work.
7. **Honest limits + arithmetic.** SwiftShader only (floor, not hardware cap);
   no GPU timing; creation commands (`device: "wamr"`, `pixelEvidence: false`)
   rather than resident bytes; one create/destroy cycle, not a soak. Arithmetic:
   5 complete + 12 subset landed + 1 measured and not required = 18.

## 2. The four index cells as applied (quoted)

1. **Plan 17 header** (`docs/plans/vgpu/17-shared-context-and-multi-canvas.md:3`):

   > `**Status: Measured — condition not met (2026-11-30); reopens at N > 64 live instances or a measured hardware cap** · Size: **XL** · Depends on: 01/15 measurements; lifecycle from 03/14 · Created 2026-11-23`

2. **17's roadmap cell** (`docs/plans/vgpu/README.md:78`):

   > `| [17 — Shared context and multi-canvas](17-shared-context-and-multi-canvas.md) | Optional shared worker/device with isolated payload state | XL | Measured — condition not met (2026-11-30); threshold N > 64 recorded |`

3. **`docs/plans/vgpu/README.md` status line** (`:5`):

   > `The set counts **5 complete plans + 12 subsets (03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16, 18) + 1 measured-condition-not-met (17) = 18 plans**. In one line: **18 plans: 5 complete, 12 subset landed, 1 measured and not required**.`

   The top `**Status:` line (`:3`) ends:

   > `17 measured — condition not met (2026-11-30), threshold N > 64 recorded**`

4. **`docs/plans/README.md`'s `vgpu/` row** (`:70`), changed fragments:

   > `..., 03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16 and 18 subsets landed (2026-11-27 / 2026-11-30), 17 measured and not required (2026-11-30): ...`

   > `5 complete + 12 subsets + 1 measured and not required = 18 plans`

   > `then shared-device multi-canvas work, which is measured and not required (threshold N > 64).`

The plan set's own header sentence is the one-liner quoted in (3):
**18 plans: 5 complete, 12 subset landed, 1 measured and not required**.

## 3. Arithmetic

| Bucket | Count | Plans |
| --- | ---: | --- |
| Complete | 5 | 01, 02, 05, 06, 07 |
| Subset landed | 12 | 03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16, 18 |
| Measured and not required | 1 | 17 |
| **Total** | **18** | |

`5 + 12 + 1 = 18`. Plan 17 is the third honest outcome, not a subset and not a
completion.

## 4. Journal

- Entry: **§497** — `Shared context is measured and not required: the last plan
  in the set, a 20-instance probe that held, and a floor of 64 written down
  (2026-11-30)`.
- `node scripts/journal-toc.mjs` regenerated the index:
  **482 entries, §16–§497**.
- The entry carries the trigger, the 20-instance and 64-pair probes, the
  per-instance/isolation facts, the reopen conditions, the honest limits and
  the arithmetic; it does not describe plan 17 as closed or done.

## 5. Commits and changed files

| Commit | Files |
| --- | --- |
| `1100a67b` `docs(plans): record VGPU-17 as measured, condition not met (VGPU-17 2)` | `docs/journal.md`, `docs/plans/README.md`, `docs/plans/vgpu/17-shared-context-and-multi-canvas.md`, `docs/plans/vgpu/README.md` |
| report commit (this file + evidence logs) | `.agent/control/task-p17-t2-report.md`, `task-p17-t2-gate-{test,journal-toc,doc-fences,drift,npm}.log`, `task-p17-t2-no-shared-code.log` |

No source, test, schema, generated artifact, package manifest or cap file was
changed. `git diff --check` was clean before the documentation commit.

## 6. Gates (fresh, on documentation head `1100a67b`, all exit 0)

| Gate | Exit | Observed result | Log |
| --- | ---: | --- | --- |
| `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | `Build Summary: 181/181 steps succeeded; 2641/2641 tests passed` | `task-p17-t2-gate-test.log` |
| `ulimit -c 0; node scripts/journal-toc.mjs` | 0 | `journal-toc: wrote 482 entries (§16–§497)` | `task-p17-t2-gate-journal-toc.log` |
| `ulimit -c 0; node scripts/check-doc-fences.mjs` | 0 | `check-doc-fences: OK — 86 sjon fence(s) in 10 file(s) validate` | `task-p17-t2-gate-doc-fences.log` |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | `0 of 1278 file(s) would change`; `journal-toc: index current (482 sections, §16–§497)`; `shared-context facts are current` | `task-p17-t2-gate-drift.log` |
| `ulimit -c 0; node --test tests/npm/*.test.js` | 0 | `tests 3203; pass 3198; fail 0; skipped 5; cancelled 0` | `task-p17-t2-gate-npm.log` |

One-line summary: **test 181/181 steps and 2641/2641 tests; journal-toc 482
entries §16–§497; doc-fences 86/10; drift 0/1278 changes; npm 3203 tests / 3198
pass / 0 fail / 5 skipped — all exit 0.**

## 7. No shared-context code exists or was removed

Evidence: `task-p17-t2-no-shared-code.log`.

- `git log --all --oneline -ScreatePngineContext -- .` → only `1100a67b` and
  `601abc5a3`, both edits to this plan.
- `git log --all --oneline -Spngine/shared -- .` → only `1100a67b` and
  `601abc5a3`, both edits to this plan.
- `git grep` over `npm/`, `src/`, `tests/`, `scripts/` at `HEAD` → no matches
  outside `docs/plans`.
- `git log --all --diff-filter=D --name-only --pretty=format: -- "*shared*"` →
  only unrelated iOS build-cache files (`*.actions.shared`, `*.data.shared`,
  `*.index.shared`), never a shared-context module.

So the plan was never implemented, and no shared-context code was removed for
this record.

## 8. Limits and risks

- **Software evidence only.** The recorded N=20 and N=64 probes are SwiftShader;
  N > 64 is a floor, not a hardware device cap. No hardware GPU run is claimed.
- **No timing.** No startup, encode, submit, frame or GPU duration was measured.
  The startup row is "not needed" by absence of measured cost.
- **Counts are creation commands.** The per-document object figures are emitted
  `inspect --json` commands on the CPU/WAMR surface, not resident GPU bytes.
  Two `err`/44 `warning` documents are counted but not claimed GPU-valid.
- **One cycle.** The 20-instance probe is one create/destroy cycle, not a soak.
- **No graph evidence.** GitNexus was unavailable as described above; every
  claim comes from checked-in artifacts, the Task 1 report/logs and git history.
- **Residual risk:** the reopen threshold is tied to this host's software grant
  floor. A different software backend or a hardware browser may grant fewer
  devices; that is exactly why the record says a hardware-measured cap below the
  target reopens the plan as a new decision.
