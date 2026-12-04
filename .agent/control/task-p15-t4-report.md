# VGPU-15 Task 4 — closing record: `Subset landed`

**Status: complete — documentation and index only.** Start head `a34f15db`
(clean). Documentation commit **`43f786b0`** (“docs(plans): close VGPU-15 as a
subset (VGPU-15 4)”); this report and its gate logs are the second commit, whose
id the handoff reply names. Repository: `pngine`, worktree
`/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`.

No source, test or capability file was changed. No GPU run, render, SwiftShader
probe or browser run was made by this task; the software/hardware WebGPU split is
**not applicable** because the task carries no WebGPU evidence of either kind.
The browser numbers below are quoted from the Task 3 evidence, not rerun here.

**GitNexus coverage unavailable.** This checkout has no `.gitnexus/` index and the
session exposed no GitNexus repo/query/context/impact/change tools (the same
limitation Tasks 1–3 reported). No graph edge is used as evidence and no impact
or change analysis was possible; every claim below is from the checked-in
artifacts, the prior task reports, or the five closing gates.

## 1. The record's outline

`docs/plans/vgpu/15-generated-example-gallery.md` gains a
`## Subset landed, remainder open (2026-11-29)` section between the TDD sequence
and the long-tail table. Its parts:

1. **Opening scope.** VGPU-15 is not complete; steps 1, 2, 3, 4, 6 and 7 landed
   in the form this GPU-less host allows, at `e7ea2bc0` (fact table),
   `20b1f390` (index and page) and `3a162c67` (tests). Steps 5 and 8 did not run.
2. **The zero-`cannot` finding.** The fact table is have 5 / derive 2 / build 1 /
   cannot 0 — the first plan in the set with nothing blocked by the missing GPU.
   The native `--frame` arm is named inside the thumbnail row, but the general
   decision is `build` because the browser + SwiftShader path exists. The deeper
   reason the gallery landed: **76 documents already had real renders in the
   repository** (57 snapshots covering 56 documents, 23 posters covering 23, 3
   documents both, 76 distinct documents, 80 committed image files). The page
   renders 228 entries, 76 images, 152 unavailable. A GPU could give the 152
   their first thumbnail; the page claims none for them.
3. **Steps 1, 2, 3, 4, 6, 7 with numbers.** 20 index tests (slug rule, 228 valid /
   362 invalid, dropped/duplicate refusals, 152 no-placeholder entries); 5
   agreement tests over 12 documents and 9 field families with 9/9 RED generator
   and 9/9 RED index fail-probes (restored 64,802 and 617,730 bytes
   byte-identical) plus whole-index byte-for-byte regeneration; the 76-entry
   committed-thumbnail hash/size gate; Playwright 6/6 in 21.5 s with 228
   articles, 2,052 badges, 76/76 images loaded, 0 broken, 0 console/page errors,
   9,519 DOM nodes stable, 14 Vite listeners stable, 5 first-visit requests, and
   the 404/malformed-entry failure paths.
4. **The reusable labelling rules.** No image path unless `committed`; the
   coverage sentence comes from the index and is never typed into the page;
   `buildIndex` refuses a dropped or duplicated document.
5. **The thumbnail gate's exact claim.** Asset stability (replaced, truncated or
   deleted render fails), **not** image/document equivalence; that equivalence
   was established when each render was committed and cannot be re-established
   here.
6. **Remainder.** Step 5 all-state evidence needs a GPU and a capture pipeline;
   a GPU-less host has one state per covered document. Step 8's packed consumer
   is blocked on plan 11's deferred packed-tarball slice, not on plan 15.
7. **Arithmetic.** Five complete + ten subsets + three Draft = eighteen.

The plan record deliberately says the page is the static facts-and-thumbnails
index: live playback, control widgets, source tabs and downloads are not claimed
by this slice.

## 2. The four index cells as applied

**Plan 15 header** (`docs/plans/vgpu/15-generated-example-gallery.md:3`):

> `**Status: Subset landed (2026-11-29); all-state control evidence and the packed consumer open** · Size: **L** · Depends on: 01/02; renders from 04; controls from 05–07`

**15's roadmap cell** (`docs/plans/vgpu/README.md:76`, last column):

> `Subset landed (2026-11-29); all-state evidence and packed consumer open`

**`docs/plans/vgpu/README.md` status line** — the appended segment, then the
count line:

> `15 subset landed (2026-11-29), all-state control evidence and the packed consumer open; 3 Draft plans`

> `The set counts **5 complete plans + 10 subsets (03, 04, 08, 09, 10, 11, 12, 13, 14, 15) + 3 Draft = 18 plans**.`

**`docs/plans/README.md`'s `vgpu/` row** — the three changed segments:

> `03, 04, 08, 09, 10, 11, 12, 13, 14 and 15 subsets landed (2026-11-27 / 2026-11-29)`

> `… real-device reads, Node parity and external capture open for 14; all-state control evidence and the packed consumer open for 15)`

> `5 complete + 10 subsets + 3 Draft = 18 plans`

## 3. Arithmetic

Five complete plans (01, 02, 05, 06, 07) + ten subsets (03, 04, 08, 09, 10, 11,
12, 13, 14, **15**) + three Draft (16, 17, 18) = **18 plans**. VGPU-15 is the
tenth subset, not a completion.

Thumbnail arithmetic as recorded: 57 committed snapshots cover 56 documents; 23
committed posters cover 23 documents; 3 documents have both; the union is
**76 distinct documents** (80 committed image files). The index itself stores one
image per document (poster wins when both exist), so its committed entries are
53 render-snapshot entries + 23 poster entries = 76; 228 − 76 = **152**
unavailable.

## 4. Journal

`docs/journal.md` gains **§494**, titled:

> `### 494. The example gallery closes as a subset: 76 real renders were already in the repository, zero \`cannot\`, and 152 honest blanks (2026-11-29)`

The entry carries the zero-`cannot` fact table, the 76/152 finding, the labelling
rules, the test and browser numbers, the thumbnail gate's exact claim, the two
open steps with closing conditions, the arithmetic, and the closing gate results.
`node scripts/journal-toc.mjs` regenerated the section index to **479 entries
(§16–§494)**.

## 5. Gates — actual commands, exits and results

All ran with `ulimit -c 0`; Zig used `--cache-dir /var/tmp/zigcache-pngine`.
Logs are in `.agent/control/task-p15-t4-gate-*.log`.

| # | Command | Exit | Result |
|---|---|---:|---|
| 1 | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `Build Summary: 176/176 steps succeeded; 2641/2641 tests passed`; inside the run `gallery-facts table and gallery index are current; gallery page is attached` and `journal-toc: index current (479 sections, §16–§494)`. Log `task-p15-t4-gate-test.log` |
| 2 | `node scripts/journal-toc.mjs` | **0** | `journal-toc: wrote 479 entries (§16–§494)`. Log `task-p15-t4-gate-journal-toc.log` |
| 3 | `node scripts/check-doc-fences.mjs` | **0** | `check-doc-fences: OK — 80 sjon fence(s) in 5 file(s) validate (66 fragment diagnostic(s) allowed, 3 negative(s) refused as marked).` Log `task-p15-t4-gate-doc-fences.log` |
| 4 | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1235 file(s) would change`; `gallery-facts table and gallery index are current; gallery page is attached`; `journal-toc: index current (479 sections, §16–§494)`; doc fences OK. Log `task-p15-t4-gate-drift.log` |
| 5 | `node --test tests/npm/*.test.js` | **0** | `tests 3107`, `pass 3102`, `fail 0`, `skipped 5`, `duration_ms 320281.84207`. Log `task-p15-t4-gate-npm.log` |

Additional checks: `node scripts/journal-toc.mjs --check` exit **0** (`index
current (479 sections, §16–§494)`), and `git diff --check` exit **0** before the
documentation commit. The generated `docs/plans/vgpu/15-gallery-index.json` and
fact table needed no regeneration: gates 1 and 4 both measured them current, as
the corpus and CLI did not change.

## 6. Files changed

Documentation commit `43f786b0` (4 files, +296/−6):

- `docs/plans/vgpu/15-generated-example-gallery.md` — status header and the
  Subset-landed record.
- `docs/plans/vgpu/README.md` — status line, set count and plan-15 roadmap cell.
- `docs/plans/README.md` — the `vgpu/` row’s subset list, plan-15 open clause and
  set count.
- `docs/journal.md` — §494 and the regenerated section index.

Report commit (this file plus the five gate logs, force-added because `.agent/`
is gitignored):

- `task-p15-t4-report.md`
- `task-p15-t4-gate-{test,journal-toc,doc-fences,drift,npm}.log`

## 7. Risks and limits

- **No new render or pixel claim.** This task changed documentation only. The 76
  images are pre-existing committed assets; the page proves load-only behaviour,
  not image content.
- **Step 3's gate is asset stability, not equivalence.** A hash match cannot
  prove the image still depicts the document; the record states this explicitly.
- **The page is static.** Step 4 is the generated-DOM half; live playback,
  control widgets, source tabs and downloads remain outside this slice.
- **Steps 5 and 8 are open.** Step 5 needs a GPU capture pipeline; step 8 waits
  on plan 11's packed tarball. Neither is a failure of this task.
- **Count nuance.** 57 snapshot files cover 56 documents (one document has two
  snapshot files), and the index's 76 entries are 53 snapshot entries + 23 poster
  entries because the poster wins for the 3 documents that have both. The record
  and journal state both the 80-file union and the 76 distinct documents.
- **GitNexus unavailable**, as stated at the top; no graph claims were made and
  no impact analysis was possible. The diff is documentation only.
- **`docs/plans/README.md` section.** The `vgpu/` row remains under
  “Draft / not started” because plans 16–18 are still Draft; prior VGPU subsets
  are recorded there the same way.

## 8. Handoff

Status: **complete**. Documentation commit `43f786b0`; the report/evidence commit
follows and the reply names its id. All five gates exit 0. The record closes
VGPU-15 as **Subset landed**: 228 entries, 76 committed renders, 152 explicitly
unavailable, zero `cannot` rows, with step 5 and step 8 named open and the
packed-consumer blockage attributed to plan 11.
