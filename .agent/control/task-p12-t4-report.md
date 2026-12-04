# VGPU-12 Task 4 — close Plan 12 as `Subset landed`, with the browser integration named

**Status: complete.** Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
branch `agent/pngine50`, base head `367235b8` (tree clean on entry). One
documentation-only commit on top of that head; its id is in the handoff reply.
No source, test, schema, fixture, example or cap was touched. The five-gate
policy was run fresh on the final tree and all five exit 0.

## The record's outline

`docs/plans/vgpu/12-dependency-aware-hmr.md` now ends with
`## Subset landed, remainder open (2026-11-29)`:

1. **Opening closure.** VGPU-12 is not complete; the purpose's four promises
   landed in three implementation commits; TDD step 4 did not run because this
   host has no browser GPU. The section replaces the completion block a finished
   plan would carry.
2. **The four promises, and the commit that carries each** — `306e1571`
   (asynchronous CLI call), `306e1571` plus the recovery assertion in
   `36e2fbeb` (binary stdout, no leaked PNG), `36e2fbeb` (watch/invalidation
   graph), `98189dca`/`a74a3e84` with plugin consumption in `36e2fbeb`
   (content-addressed cache).
3. **The measurement** — the real-CLI timer table: 123 ms load both ways,
   **124 ms gap / 0 ticks → 10 ms / 19 ticks**, byte-identical artifact
   (`16f24b80…`, 4,946 B), 1 → 0 leaked temp PNGs; median CLI compile 111 ms;
   additional after runs 118/9/18, 122/10/18, 124/11/19, 151/11/23.
4. **The cache key, as implemented** — manifest version 1 fields; the
   component table (options/compiler version/root identity/every input in the
   key; kind recorded but not compared; mtime and compiler stat not keys); and
   the fail-probed cache-correctness matrix.
5. **The watch matrix** — all six kinds (`sjon-root`, `document`,
   `wgsl-fragment`, `data-blob`, `wasm`, `package-fragment`) with how each is
   noticed; the `IgnoredPathWatcher` re-emit for `node_modules`; the
   unrelated-file negative; and the statement that package manifests and a
   present npm `package.json` are inputs, so a manifest edit/dependency addition
   is covered.
6. **Failure and recovery** — the real-CLI transitive syntax error attributed
   to the fragment's `id`/`loc`, the fix producing different valid bytes, the
   temp directory empty after success/failure/recovery, and stale-result
   disposal under two rapid edits.
7. **The defect table marked** — all thirteen characterisation rows plus one
   found during the launcher repair. Twelve rows are fixed; row 9 (`.pngine`
   accepted by the plugin, refused by the CLI) remains **open**. Row 14 (old
   `--embed` flag semantics) is fixed by `306e1571`.
8. **Remainder, step 4** — not run; the fixture (transitive WGSL, imported
   document, image, raw bytes, WASM, package fragment), the browser artifact and
   pixel assertions, and the closing condition (Mac CDP lane driving a real Vite
   dev server, pixels through manual draws, `pixelEvidence: true`).
9. **What the watch graph still does not cover** — create/delete never reach
   the legacy `handleHotUpdate` in Vite 7.3.x; a first-compile failure registers
   no manifest/watcher; an absent `package.json` appearing later is not watched;
   no eviction on root deletion/server close; a compiler rewritten with all four
   stat fields preserved is noticed only on restart. Step 5's
   delete/recreate and package-dependency-change cells, and steps 6–8, are also
   stated as not closed as plan steps.
10. **The five-gate policy** as a durable line, with the P6 fixture fix
    `367235b8` and the three omissions (`test:types`, `test-sjon-golden`, the
    full suite).
11. **Gates at closing head** — the seven commands and their evidence.

## The index strings as applied (quoted)

1. **Plan 12 header**
   (`docs/plans/vgpu/12-dependency-aware-hmr.md:3`):

   > **Status: Subset landed (2026-11-29); real Vite/browser integration open** · Size: **L** · Depends on: 07 for typed watch output; package dependencies use 11 · Created 2026-11-23

2. **12's roadmap cell** (`docs/plans/vgpu/README.md:73`):

   > | [12 — Dependency-aware HMR](12-dependency-aware-hmr.md) | Content hashing, full watch graph, async compilation | L | Subset landed (2026-11-29); real Vite/browser integration open |

3. **`docs/plans/vgpu/README.md` status lines** — the top status line gains
   `12 subset landed (2026-11-29), real Vite/browser integration open` and ends
   `6 Draft plans`; the count line (line 5) is:

   > The set counts **5 complete plans + 7 subsets (03, 04, 08, 09, 10, 11, 12) + 6 Draft = 18 plans**.

4. **`docs/plans/README.md`'s `vgpu/` row** (line 70, changed phrases):

   > 03, 04, 08, 09, 10, 11 and 12 subsets landed (2026-11-27 / 2026-11-29) …
   > real Vite/browser integration open for 12 …
   > 5 complete + 7 subsets + 6 Draft = 18 plans

## Arithmetic

- **5 complete**: 01, 02, 05, 06, 07.
- **7 subsets**: 03, 04, 08, 09, 10, 11, 12.
- **6 Draft**: 13, 14, 15, 16, 17, 18.
- **5 + 7 + 6 = 18 plans.** The plan header, the 12 roadmap cell, both status
  lines, the parent plans index and the journal entry carry the same count.

## Journal

**§491** —
`### 491. Dependency-aware HMR closes as a subset: a dev loop that stalled 124 ms with zero ticks, a cache that answered the wrong option set, and a suite red for two plans (2026-11-29)`

The entry covers the 124 ms / 0 ticks → 10 ms / 19 ticks measurement and the
byte-identical artifact; the option-change cache hit and the content-addressed
replacement; the manifest from the read seam and the render-command interface
correction; the watch matrix and the `IgnoredPathWatcher`; failure/recovery and
stale disposal; the open step 4 and the precise watch holes; the `.pngine` row
still open; the P6 fixture fix and the five-gate policy; and the 5 + 7 + 6 = 18
arithmetic. `node scripts/journal-toc.mjs` regenerated the index to
**§16–§491 (476 entries)**.

## Gate exits (fresh, after the final edit; all with `ulimit -c 0`)

| Command | Exit | Evidence |
| --- | --- | --- |
| `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `173/173 steps succeeded; 2620/2620 tests passed` |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `106/106 steps succeeded; 1890/1890 tests passed` |
| `node --test tests/npm/*.test.js` | **0** | `tests 2986`, `pass 2981`, `fail 0`, `skipped 5` |
| `npm run test:types` | **0** | 11 snapshot families match; 6 sidecars, 45 agreement cases, tsc clean |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1180 file(s) would change`; `journal-toc: index current (476 sections, §16–§491)`; `check-doc-fences: OK — 80 sjon fence(s) in 5 file(s)` |
| `node scripts/journal-toc.mjs` | **0** | `wrote 476 entries (§16–§491)` |
| `node scripts/check-doc-fences.mjs` | **0** | `OK — 80 sjon fence(s) in 5 file(s) validate` |

`git diff --check` is clean.

## Changed files (documentation and index only)

```text
.agent/control/task-p12-t4-report.md       (this file)
docs/journal.md                            §491 + regenerated index
docs/plans/README.md                       vgpu row statuses + count
docs/plans/vgpu/12-dependency-aware-hmr.md header + closing record
docs/plans/vgpu/README.md                  status lines + 12's roadmap cell
```

## Evidence checked independently

- The stall figures (123/124/0 before, 123/10/19 after), the artifact hash and
  size, and the 1 → 0 temp leak were re-read from the committed
  `task-p12-t2-stall-before.json` / `task-p12-t2-stall-after.json`.
- The cache key was confirmed against `npm/vite-plugin-pngine/src/index.ts`
  (`CacheEntry`, `compilePngine`, `inputsStillMatch`) and `src/manifest.ts`; the
  watch registration against `index.ts`'s `load`/`handleHotUpdate` and
  `ignored-watch.ts`.
- The create/delete gap was confirmed against the installed Vite
  (`node_modules/vite/dist/node/chunks/config.js`, version 7.3.7):
  `handleHotUpdate` is invoked only for `type === "update"`.
- Package manifests and npm `package.json` were confirmed as recorded inputs in
  `src/dsl_sjon/Emitter.zig` (`addPackageHashed` with the package identity), and
  the `.pngine` row against `isPngineSource` and `src/cli/stdio.zig`.
- The four implementation commits were confirmed in `git log`
  (`98189dca`, `a74a3e84`, `306e1571`, `36e2fbeb`, `367235b8`).

## Risks and coverage notes

- **Documentation and index only.** The commit changes no source, test, schema,
  fixture, example or cap. The implementation evidence it records is the
  already-committed range above; this task re-ran the gates.
- **No GPU/pixel claim.** Step 4 is explicitly open, and the record states that
  the plugin tests use a fake Vite server and real filesystem edits. The Mac CDP
  lane's manual-draw pixels are the closing condition; this host has no browser
  GPU.
- **Open cells are named, not hidden.** The `.pngine` plugin/CLI divergence
  (row 9) is still open; the watch graph's create/delete, first-compile failure,
  absent-`package.json` and cleanup holes are stated with causes; steps 5
  (delete/recreate, package-dependency change), 6, 7 and 8 are not closed as
  plan steps.
- **GitNexus coverage was unavailable.** `tools.opencode.list_mcp_resources`
  returned no resources, the search surface exposed no GitNexus tools, and there
  is no `.gitnexus/run.cjs` in this checkout. Findings were confirmed against
  source, tests, the committed evidence artifacts and Git state; no missing
  graph edge is treated as proof.
- **Both indexes moved in the same commit as the plan header and record**, and
  `drift` re-checked the journal index and the doc fences.

## Commit

One documentation-only commit on `367235b8`; its id is in the handoff reply.
