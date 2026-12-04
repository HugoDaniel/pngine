# VGPU-14 Task 2 — closing record: `Subset landed`, with the real-device reads named open

**Status: complete.** Plan 14 closes as **Subset landed (2026-11-29)**. This task
changed documentation and the index only; no source, test, fixture, schema,
payload, capability or cap was touched. All five required gates exited 0.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
  `agent/pngine50`.
- Start head: `b0a8873c` (clean).
- Docs/index commit: **`c6d123ff`** —
  `docs(plans): close VGPU-14 as a subset (VGPU-14 2)`.
- Report/evidence commit: the commit containing this file and the five gate
  logs.
- Brief: `.agent/control/task-p14-t2-close.md`; plan:
  `docs/plans/vgpu/14-readback-and-capture-evidence.md`; prior task evidence:
  `.agent/control/task-p14-t1-report.md`.

GitNexus graph coverage was unavailable: this checkout has no `.gitnexus/`
directory (the path is absent) and the session catalog exposed no GitNexus
repo/query/context/impact tools. No missing graph edge was treated as evidence;
the record is built from the checked-in `readback.js`, its two test suites, the
fixtures, `docs/architecture.md`, the Task 1 report, the plan and the gates
below. No impact analysis or `detect_changes` result is claimed.

## 1. The record's outline

`docs/plans/vgpu/14-readback-and-capture-evidence.md` gained
`## Subset landed, remainder open (2026-11-29)` immediately before
`## Long-tail scenarios`. Its sections, in order:

1. **Opening statement and commit map.** VGPU-14 is not complete. Steps 1, 2
   and 4 landed at `db120a9a`, with the Task 1 evidence record at `b0a8873c`.
   Step 3, step 5 and the external-capture half did not run. The record's first
   fact is that **no real device has read a byte through this API**; every value
   in the Task 1 evidence came from the labelled recording fake (`device:
   "mock"`, `pixelEvidence: false`).
2. **Step 1 — the validator refuses before any GPU call.** The pure
   `validateReadbackRequest` uses the shared plan 01/05 `calculateCopy`
   calculator, touches no WebGPU global, and runs before `createBuffer`,
   `createCommandEncoder` or `submit`. The refusal table covers
   `range-out-of-bounds` (naming the requested extent and the mip/buffer
   extent), `empty-range`, `invalid-offset`, `offset-alignment` (naming the
   format's texel block), `view-alignment` (copy-legal but view-illegal),
   depth/compressed/multisampled, `missing-copy-src`, pool members and selector
   misuse, the per-request byte cap, and the `redraw:false` + active-selector
   contradiction (`option-conflict`/`active-counter`). The remaining shape codes
   and the 1–255 pool count are named in prose.
3. **Step 2 — the fake-device async contract.** Copy point and submission order
   (`redraw:true` submits `[draw, copy]`; `redraw:false` submits only the copy
   and calls no draw), the copy's own command buffer, one `mapAsync`/`unmap`
   pair, owned bytes, throwing-callback release, unique ids, destroy/reload
   stale rejection with late-map release, typed device loss, and the pending
   limits refusing before a GPU call. 46 pure contract tests plus 24
   fake-device tests, 70/70 green after a watched RED.
4. **Step 4 — the ordering rule in one sentence.** Quoted in
   `npm/pngine/src/readback.js` and `docs/architecture.md`; the tests pin each
   clause (last commit with `redraw:false`, one ordered draw plus copy with
   `redraw:true`, immediate queue writes observed, deferred writes not, later
   racing draw cannot change delivered bytes, buffer reads use the same point).
5. **The invariant and how it holds.** Quoted in full; the read creates its own
   staging buffer and one-off copy, and `readback.js` has no scheduling state
   and writes no frame program, uniform or draw list.
6. **The caps, as stated facts.** 16,777,216 bytes per request (summed over
   every selected pool member), 8 pending requests, 67,108,864 bytes of pending
   staging, with what each protects against.
7. **Remainder.** Step 3 (real browser reads) not run: no GPU on this host;
   closing condition is a real device reading each source kind and comparing to
   a known pattern. Step 5 (Node parity) not run: **plan 03 closed as a subset
   without a headless renderer, so there is nothing on the Node side to compare
   against yet** — not a failed comparison. External capture not run: WebGPU
   Inspector/Spector.GPU need a browser; TDD steps 6–8 and the capture harness
   remain. The plan's examples, capture summaries and `docs/debugging.md` are
   also named as not created.
8. **Index strings and arithmetic** are recorded below.

`## Long-tail scenarios` and everything after it are unchanged.

## 2. The four index strings as applied (quoted)

**1. Plan 14 header** (replaced `**Status: Draft**`):

> `**Status: Subset landed (2026-11-29); real-device reads, Node parity and external capture open** · Size: **L** · Depends on: 02; Node integration uses 03/04 · Created 2026-11-23`

**2. Plan 14's roadmap cell** (`docs/plans/vgpu/README.md`, last column):

> `Subset landed (2026-11-29); real-device reads, Node parity and capture open`

**3. `docs/plans/vgpu/README.md` status lines** (the header's 14 fragment and the
arithmetic line):

> `... 13 subset landed (2026-11-29), structs/aliases, broader source artifacts and real-GPU evidence open; 14 subset landed (2026-11-29), real-device reads, Node parity and external capture open; 4 Draft plans**`

> `The set counts **5 complete plans + 9 subsets (03, 04, 08, 09, 10, 11, 12, 13, 14) + 4 Draft = 18 plans**.`

**4. `docs/plans/README.md`'s `vgpu/` row** (the status summary and arithmetic
follow the same facts):

> `03, 04, 08, 09, 10, 11, 12, 13 and 14 subsets landed (2026-11-27 / 2026-11-29)`

> `... real Vite/browser integration open for 12; structs/aliases, broader source artifacts and real-GPU evidence open for 13; real-device reads, Node parity and external capture open for 14)`

> `5 complete + 9 subsets + 4 Draft = 18 plans`

## 3. Arithmetic

- Complete: 01, 02, 05, 06, 07 = **5**
- Subsets landed: 03, 04, 08, 09, 10, 11, 12, 13, 14 = **9**
- Draft: 15, 16, 17, 18 = **4**
- Total: **5 + 9 + 4 = 18**

VGPU-14 is the ninth subset. It is not added to the complete column: real
browser reads, Node parity and external capture remain open.

## 4. Journal

Added `### 493. Readback closes as a subset: one sentence about when the copy is
submitted, a validator that names the format's texel block, and no device that
has read a byte (2026-11-29)` and regenerated the section index with
`node scripts/journal-toc.mjs`. The index now reports **478 entries, §16–§493**.
The entry covers the three landed steps, the ordering sentence, the named
texel-block refusals, the fake contract, the invariant, the caps, and the honest
remainder (step 3 not run; step 5 has nothing on the Node side because plan 03
never got a headless renderer; capture needs a browser).

## 5. Gates

All run in the foreground from the worktree with `ulimit -c 0`;
`--cache-dir /var/tmp/zigcache-pngine` was used for both Zig commands. Nothing
was detached, and no browser, GPU or software-WebGPU lane was run (this task
changes documentation only).

| Gate | Exit | Actual result | Log |
| --- | ---: | --- | --- |
| `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `Build Summary: 174/174 steps succeeded; 2641/2641 tests passed` | `.agent/control/task-p14-t2-gate-test.log` |
| `ulimit -c 0; node scripts/journal-toc.mjs` | **0** | `journal-toc: wrote 478 entries (§16–§493)` | `.agent/control/task-p14-t2-gate-journal-toc.log` |
| `ulimit -c 0; node scripts/check-doc-fences.mjs` | **0** | `check-doc-fences: OK — 80 sjon fence(s) in 5 file(s) validate (66 fragment diagnostic(s) allowed, 3 negative(s) refused as marked).` | `.agent/control/task-p14-t2-gate-doc-fences.log` |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1230 file(s) would change`; `journal-toc: index current (478 sections, §16–§493)`; `check-doc-fences: OK — 80 sjon fence(s) in 5 file(s)` | `.agent/control/task-p14-t2-gate-drift.log` |
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | `tests 3071`, `suites 459`, `pass 3066`, `fail 0`, `cancelled 0`, `skipped 5`, `todo 0` | `.agent/control/task-p14-t2-gate-npm.log` |

The focused readback suites also ran green during this task:
`node --test tests/npm/readback-request.test.js tests/npm/readback-async.test.js`
reported 70 tests, 70 pass, 0 fail (46 pure plus 24 fake-device). That run was
not kept as a gate log because the two files are already included in the npm
gate above.

One-line gate summary: **all five exit 0 — full Zig 174/174 steps and
2641/2641 tests, journal index 478 entries (§16–§493), doc fences OK, drift
0 of 1230 files, npm 3071 tests / 3066 pass / 0 fail / 5 skipped.**

## 6. Changed files

Docs/index commit `c6d123ff`:

- `docs/plans/vgpu/14-readback-and-capture-evidence.md` — status header and the
  `Subset landed, remainder open (2026-11-29)` record (refusal table, fake
  contract, ordering sentence, invariant, caps, remainder).
- `docs/plans/vgpu/README.md` — 14's roadmap cell, header status sentence and
  arithmetic.
- `docs/plans/README.md` — the `vgpu/` row's status and arithmetic.
- `docs/journal.md` — §493 plus the regenerated section index.

Report/evidence commit:

- `.agent/control/task-p14-t2-report.md` (this file).
- `.agent/control/task-p14-t2-gate-test.log`,
  `task-p14-t2-gate-journal-toc.log`, `task-p14-t2-gate-doc-fences.log`,
  `task-p14-t2-gate-drift.log`, `task-p14-t2-gate-npm.log`.

## 7. Failures and risks

- **No failures.** Every required gate exited 0; `git diff --check` was clean
  before the docs commit.
- **Documentation only.** No source, test, fixture, schema, capability,
  generated measurement, payload or cap changed. The Task 1 code and tests are
  untouched. No commit in this task changes runtime behavior.
- **No real-device, browser, Node, pixel or capture claim.** The record says
  exactly that: the evidence device is the labelled recording fake; step 3 and
  step 5 are not run; plan 03 closed without a headless renderer so Node parity
  has nothing to compare against yet; external capture needs a browser. No
  software or hardware WebGPU lane was run for this documentation task.
- **GitNexus unavailable**, as noted above; no graph claim is made.
- **Source claims were re-read before writing.** The record's statements about
  `readback.js`, its 46+24 tests, the cap values, the ordering sentence and the
  architecture paragraph were checked against the checked-in files and the
  Task 1 report; they are not copied from the brief alone.
