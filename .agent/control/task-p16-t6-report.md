# VGPU-16 Task 6 — closing record: `Subset landed`

**Status: complete — documentation, index and report only.** Start head
`5befa4dd` (clean). Documentation commit **`ccab9c28`** (`docs(plans): close
VGPU-16 as a subset (VGPU-16 6)`). This report and its five gate logs are the
second commit; the handoff reply names its id. Repository: `pngine`, worktree
`/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`.

No source, test, schema, generated artifact or capability file was changed. No
GPU, render, SwiftShader probe or browser run was made by this task; the
software/hardware WebGPU split is **not applicable** because the task carries no
WebGPU evidence of either kind. The package numbers below were re-measured on
the final tree (`npm pack --dry-run`: 96 files, 1,631,174 packed, 4,810,264
unpacked, 27 content files); no artifact was regenerated.

**GitNexus coverage unavailable.** This checkout has no `.gitnexus/` directory
or `.gitnexus/run.cjs`, and the session catalog exposes no GitNexus
repo/query/context/impact/change tools (`search` returned zero GitNexus items).
No graph edge is used as evidence and no impact/change analysis was possible.
Every claim below is from the checked-in artifacts, the prior task reports, or
the five closing gates. The diff is documentation only.

## 1. The record's outline

`docs/plans/vgpu/16-versioned-docs-and-agent-evals.md` gains a
`## Subset landed, remainder open (2026-11-29)` section between the TDD sequence
and the long-tail table. Its parts:

1. **Opening scope.** VGPU-16 is not complete; steps 1, 2, 4, 5, 6 and 7 landed,
   step 3 (packed offline test) is blocked on plan 11's deferred packed-tarball
   slice, and step 8 (MCP parity) is conditional. Implementation commits
   `0a29412d`, `602f0367`, `39e8ca68`, `7b93cfd2`, `eea3fc28`, `e4583fca`,
   `9cc7384a`; ruling `9c872dfb`.
2. **The finding that reframed the plan.** Before the plan, `npm pack` carried
   **0 docs, 0 examples, 0 llms files** (69 files / 1,461,645 packed bytes). No
   gate related a document to the package version: a direct probe appending
   “This guide describes pngine 4.3.0.” to `docs/llms.txt` left both
   `sync-versions.mjs --check` and the metadata check at exit 0. A version bump
   had zero docs consequence. The ruling made this a release-pipeline task and
   chose one version-plus-hash manifest over an exact staged subset.
3. **What ships and the gate.** `files` gained exactly `docs/`, `examples/`,
   `llms.txt`, `content-manifest.json`. Manifest `pngine-package-content-v1`
   at `4.4.0`: **12 documents** (`llms.txt` plus eleven guides, 485,430 bytes),
   **9 examples / 14 example files** (21,392 bytes), manifest 27,808 bytes. The
   consumer-visible sentence is stated plainly: `node_modules/pngine` now
   contains `llms.txt`, eleven guides (twelve manifest documents) and nine
   examples whose bytes are checked against the manifest, instead of a link to
   `main`. One changed byte fails (`bytes 6947 != 6948` plus mismatched source,
   staged and SHA-256 values). Two seams: `drift_package_content` under
   `zig build drift`, and `prepublishOnly` →
   `package-content.mjs --check --host-binary`. The release cut names exactly
   two skips (plan-15 metadata, render reference); the
   package/version/path/hash/byte/compile half never skips, and a
   `.mirrorignore` RED fixture protects that cut.
4. **The curated corpus and guides.** Nine examples / 14 files, including the
   new first-party `static_texture` with an 86-byte 2×2 PNG, pulled and
   compiled outside the repository to 963 bytes, replacing the 243,533-byte
   third-party `Di-3d.png`. Four guides (`typescript.md`, `wgsl-packages.md`,
   `debugging.md`, `agents.md`) took the manifest from 8 to 12 docs.
5. **Output contract and eval.** Step 2's literal `pngine docs` / `pngine
   examples` command group does not exist; the landed snapshots pin the
   agent-facing commands that do (`types`, `validate`, `inspect`, `compile
   --manifest`, malformed manifest), 9 tests / 14 cases in text and JSON. Step
   7's eval reads only the staged docs: 10/10 positive, **4 passed / 6 failed**
   after perturbing the guide's `(pass …)` fence, 10/10 after restoring the
   byte; a missing staged document fails rather than falling back.
6. **Honesty rules.** No placeholder guides; excluded material
   (`journal.md` 2,294,189 bytes, `plans/`, `postmortems/`, maintainer release
   docs, root README) proven absent by the staged-tree walk and `npm pack`;
   pixels `reference-only` (four) or `unverified` (five), never a render claim;
   no host names, timestamps, absolute paths or model results in the manifest.
7. **Remainder.** Step 3's closing condition (plan 11 tarball plus installed
   docs/examples commands; offline install; missing/wrong-version/missing-asset
   negatives; no OS-network claim without a sandbox) and step 8's optional MCP
   contract.
8. **Arithmetic.** Five complete + eleven subsets + two Draft = eighteen.

The record deliberately does **not** claim the plan's literal docs/examples CLI,
the packed consumer, or MCP. It also states that `unshare -n` is unavailable
here, so `npm ci --offline` alone is not syscall-level network denial.

## 2. The four index strings as applied

**Plan 16 header** (`docs/plans/vgpu/16-versioned-docs-and-agent-evals.md:3`):

> `**Status: Subset landed (2026-11-29); packed offline consumer and MCP parity open** · Size: **L** · Depends on: 02; shares the manifest with 15; verification uses 03/04 · Created 2026-11-23`

**16's roadmap cell** (`docs/plans/vgpu/README.md:77`):

> `| [16 — Versioned docs and agent evals](16-versioned-docs-and-agent-evals.md) | Offline docs/examples CLI, package content, agent evidence | L | Subset landed (2026-11-29); packed offline consumer and MCP open |`

**`docs/plans/vgpu/README.md` status line** — the appended segment, then the
count line:

> `16 subset landed (2026-11-29), packed offline consumer and MCP parity open; 2 Draft plans** · Created 2026-11-23`

> `The set counts **5 complete plans + 11 subsets (03, 04, 08, 09, 10, 11, 12, 13, 14, 15, 16) + 2 Draft = 18 plans**.`

**`docs/plans/README.md`'s `vgpu/` row** — the three changed segments:

> `01, 02, 05–07 complete (2026-11-27), 03, 04, 08, 09, 10, 11, 12, 13, 14, 15 and 16 subsets landed (2026-11-27 / 2026-11-29)`

> `all-state control evidence and the packed consumer open for 15; packed offline consumer and MCP parity open for 16)`

> `5 complete + 11 subsets + 2 Draft = 18 plans`

## 3. Arithmetic

Five complete plans (01, 02, 05, 06, 07) + eleven subsets (03, 04, 08, 09, 10,
11, 12, 13, 14, 15, **16**) + two Draft (17, 18) = **18 plans**. VGPU-16 is the
eleventh subset, not a completion; the Draft count falls from three to two.

## 4. Journal

`docs/journal.md` gains **§495**, titled:

> `### 495. Versioned docs close as a subset: an npm package that shipped no documentation, a manifest that fails on one byte, and an eval that fails when a guide lies (2026-11-29)`

The entry carries the empty-shelf measurement, the direct 4.3.0 probe, the
closed manifest and its two seams with the named release-cut skip, the nine
examples and 86-byte texture, the four guides and 12-doc manifest, the eval's
red/green proof (4/6 on a perturbed fence), the reusable honesty rules, both
open steps and the arithmetic. `node scripts/journal-toc.mjs` regenerated the
index to **480 entries (§16–§495)**.

## 5. Publishing documentation

`docs/publishing.md` was updated because it describes the package's contents and
did not mention the installed subset:

- The Package Structure tree now lists `docs/` (11 installed guides),
  `examples/` (9 examples / 14 files), `llms.txt` (staged from `docs/llms.txt`)
  and `content-manifest.json`.
- A new **Installed content subset** subsection states the schema
  (`pngine-package-content-v1`), the exact four `files` entries, the
  name/version + per-file size/SHA-256 contract, the exclusions proven absent
  by `npm pack`, both gate seams (`drift_package_content` and
  `prepublishOnly --host-binary`), the `version` hook staging, and the two named
  release-cut skips.

`CLAUDE.md` was not changed: its NPM Package section names no package contents;
it points at `docs/publishing.md` for package structure and the publishing
workflow.

## 6. Gates — actual commands, exits and results

All ran with `ulimit -c 0`; Zig used `--cache-dir /var/tmp/zigcache-pngine`.
Logs are `.agent/control/task-p16-t6-gate-*.log`.

| # | Command | Exit | Result |
|---|---|---:|---|
| 1 | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `Build Summary: 178/178 steps succeeded; 2641/2641 tests passed`; inside the run `package-content: OK — 12 docs, 9 examples, 14 example files at 4.4.0` and `journal-toc: index current (480 sections, §16–§495)` |
| 2 | `node scripts/journal-toc.mjs` | **0** | `journal-toc: wrote 480 entries (§16–§495)` |
| 3 | `node scripts/check-doc-fences.mjs` | **0** | `check-doc-fences: OK — 85 sjon fence(s) in 9 file(s) validate (66 fragment diagnostic(s) allowed, 6 negative(s) refused as marked).` |
| 4 | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1269 file(s) would change`; `package-content: OK — 12 docs, 9 examples, 14 example files at 4.4.0`; `discoverability facts are current`; `journal-toc: index current (480 sections, §16–§495)`; doc fences OK |
| 5 | `node --test tests/npm/*.test.js` | **0** | `tests 3173`, `suites 485`, `pass 3168`, `fail 0`, `cancelled 0`, `skipped 5`, `duration_ms 294163.364189` |

Additional checks: `git diff --check` exit **0** before the documentation
commit. `(cd npm/pngine && npm pack --dry-run --json --ignore-scripts)` exit
**0**, reporting `files: 96`, `packed: 1631174`, `unpacked: 4810264`, and 27
content files (12 docs + 14 example files + `content-manifest.json`), matching
the numbers in the record. All five gates above were rerun after the last
documentation edit, so the quoted results are from the final tree.

## 7. Files changed

Documentation commit `ccab9c28` (5 files, +329/−6):

- `docs/plans/vgpu/16-versioned-docs-and-agent-evals.md` — status header and the
  Subset-landed record.
- `docs/plans/vgpu/README.md` — status line, set count and 16's roadmap cell.
- `docs/plans/README.md` — the `vgpu/` row's subset list, plan-16 open clause
  and set count.
- `docs/journal.md` — §495 and the regenerated TOC/index.
- `docs/publishing.md` — package tree and the Installed content subset section.

Report commit (this file plus the five gate logs, force-added because `.agent/`
is in the repository's `info/exclude`):

- `task-p16-t6-report.md`
- `task-p16-t6-gate-{test,journal-toc,doc-fences,drift,npm}.log`

## 8. Risks and limits

- **No WebGPU evidence.** This is documentation and index work. No software or
  hardware pixel result was produced, and the software/hardware split is not
  applicable.
- **Step 3 attribution.** The ruling's table says the main package's packed
  offline test is *not* blocked on VGPU-11 and `tests/packed-consumer` already
  exists; the closing brief says step 3 is blocked on plan 11's tarball. The
  record follows the brief and also names the absent docs/examples command group
  and the missing packed docs/examples tier, so it does not present plan 11 as
  the only missing piece. If the parent wants the ruling's stronger "not blocked
  on plan 11" wording, that is a deliberate reconciliation outside this
  documentation-only task.
- **Consumer count wording.** The brief says "`llms.txt`, twelve guides and nine
  examples"; the manifest has **12 documents total** = `llms.txt` + **11**
  Markdown guides, plus nine examples. The record uses the exact composition
  rather than implying 13 manifest docs.
- **Step 2 scope.** The literal `pngine docs` / `pngine examples` command group
  was never built; the snapshots pin the existing agent-facing CLI. This is
  named in the plan record and journal rather than silently counted as the full
  CLI contract.
- **GitNexus unavailable**, as stated at the top; no graph claims or impact
  analysis were possible. The diff is documentation only.
- **Index placement.** The `vgpu/` row remains under "Draft / not started"
  because plans 17 and 18 are still Draft; VGPU-15's row was recorded the same
  way.

## 9. Handoff

Status: **complete**. Documentation commit `ccab9c28`; the report/evidence
commit follows and the reply names its id. All five gates exit 0 on the final
tree. The record closes VGPU-16 as **Subset landed**: the empty-shelf finding,
the closed manifest and its two seams with the named release-cut skip, nine
curated examples and the 86-byte first-party texture, four guides taking the
manifest to 12 docs, and an eval proven red at 4/6 when a staged guide lies.
Step 3 remains blocked on plan 11's deferred tarball slice; step 8 remains
conditional on MCP. Arithmetic: 5 complete + 11 subsets + 2 Draft = 18.
