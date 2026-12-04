# VGPU-13 Task 5 — closing record: `Subset landed`, with the ruling's remainder named

**Status: complete.** Plan 13 closes as **Subset landed (2026-11-29)**. This task
changed documentation and index only; no source, test, fixture, schema, payload or
capability file was touched. All five required gates exited 0.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
  `agent/pngine50`.
- Start head: `27e1a247` (clean).
- Docs/index commit: the commit containing the four documentation files below.
- Report/evidence commit: the commit containing this file and the five gate logs.
- Brief: `.agent/control/task-p13-t5-close.md`; plan:
  `docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md`; ruling:
  `.agent/control/consult-shader-hygiene.md`.

GitNexus graph coverage was unavailable: this checkout has no `.gitnexus/`
directory and the session catalog exposed no GitNexus repo/query/context/impact
tools. No missing graph edge was treated as evidence; the record is built from the
checked-in reports, fixtures, generated measurement, plan/ruling text, and the
five gates below.

## 1. The record's outline

`docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md` gained
`## Subset landed, remainder open (2026-11-29)` after the generated measurement
block. Its sections, in order:

1. **Opening statement and commit map.** VGPU-13 is not complete; the ruling
   required a subset first. Names the reproduction (`c3287c99`, `b7dee829`),
   ruling (`e97f2d94`), hybrid (`ea87f705`, `51c11054`), origin edges and twins
   (`ed02c0b7`, `742f1af3`) and origin gaps (`469fc28f`, `27e1a247`).
2. **The hybrid rule.** Parsed-symbol, collision-triggered rename of non-root
   functions and module-scope `const`s only when every declaration and reference
   is proven fragment-private; `<authored>_<fragment>` names; reservation at
   every scope, holes, prelude, `PI`/`TAU`/`E`, reserved words; validate before
   DCE; reflect shipped text. Everything else refuses with both origins and the
   use; no textual dedup; **no binding is renamed**; slot conflicts keep their
   binding-specific diagnostic and precedence.
3. **Byte identity when no collision exists.** 14/14 sampled documents equal
   plain PNGB bytes and equal extracted WGSL source/bindings/entry points; the
   `boids`/`dragon`/`teapot` hashes; the four drift-pinned no-collision fixture
   hashes.
4. **Origin edges, in the human and JSON channels.** One row per source kind
   (root `:code`, inline fragment, `:file` fragment, package fragment, imported
   document) at first and last line, with human location and structured entry;
   the three Task 4 gaps; minify-before-write; and what the table does not claim
   (no map in `--extract-wgsl --json` or the minified artifact, line-only
   mapping).
5. **Twins.** `hygiene_boundary` vs its manual twin: validation/warnings,
   CLI and MockGPU command streams, uniform/identity/layout tables, entry
   points, binding, module counts, byte-identical `types`, `setUniform` routing;
   `device: "mock"` / `pixelEvidence: false`.
6. **The correction the ruling made to our own fixtures.** The committed
   collision fixtures' roots call the shared spelling; they are ambiguous
   public-reference cases, not private helpers. The plan's premise was
   half-tested until Task 2 added `private_fn`/`private_const`/
   `private_recursion` whose root calls neither helper; those were RED then
   GREEN. The old fixtures remain residual-refusal tests.
7. **What an author sees when a mangled name appears in a message.** The
   legibility decision: the author sees `hash_a`, not the authored spelling; the
   exact `private_diagnostic` message; why the generated spelling matches
   `--extract-wgsl` and identifies the fragment; the `--minify` caveat.
8. **Remainder, per the ruling.** A declaration-class table (structs, aliases,
   non-resource `var`s, overrides, entry points, bindings, uniform types/members,
   holes, root/prelude, parameters/locals, explicit aliases, public signatures)
   with what each would need; broader source artifacts (versioned sidecar/source
   map for CLI/Vite/browser, `inspect` origin report, optional PNG metadata,
   edit-aware columns and minified-name provenance, capability verdicts,
   malformed-map/missing-source bounds, default-payload cost); browser/Vite
   parity and all real-GPU/pixel execution (no claim now); the stdlib as a
   separate plan-11 review concern; same-root duplicate-version refusal; no claim
   that VGPU-13 as written is complete.

`## Long-tail scenarios` and everything after it are unchanged.

## 2. The four index strings as applied (quoted)

**1. Plan 13 header** (replaced `**Status: Draft**`):

> `**Status: Subset landed (2026-11-29); structs, aliases, broader source artifacts and real-GPU evidence open** · Size: **XL** · Depends on: 11 for package-scale cases; uses 01/02 evidence · Created 2026-11-23`

**2. Plan 13's roadmap cell** (`docs/plans/vgpu/README.md`, last column):

> `Subset landed (2026-11-29); structs/aliases and real-GPU evidence open`

**3. `docs/plans/vgpu/README.md` status lines** (both the header and the arithmetic
line):

> `... 12 subset landed (2026-11-29), real Vite/browser integration open; 13 subset landed (2026-11-29), structs/aliases, broader source artifacts and real-GPU evidence open; 5 Draft plans**`

> `The set counts **5 complete plans + 8 subsets (03, 04, 08, 09, 10, 11, 12, 13) + 5 Draft = 18 plans**.`

**4. `docs/plans/README.md`'s `vgpu/` row** (the status summary follows the same
facts):

> `03, 04, 08, 09, 10, 11, 12 and 13 subsets landed (2026-11-27 / 2026-11-29)`

> `... real Vite/browser integration open for 12; structs/aliases, broader source artifacts and real-GPU evidence open for 13)`

> `5 complete + 8 subsets + 5 Draft = 18 plans`

## 3. Arithmetic

- Complete: 01, 02, 05, 06, 07 = **5**
- Subsets landed: 03, 04, 08, 09, 10, 11, 12, 13 = **8**
- Draft: 14, 15, 16, 17, 18 = **5**
- Total: **5 + 8 + 5 = 18**

VGPU-13 is the eighth subset. It is not added to the complete column: VGPU-13 as
written remains open for structs/aliases/other declaration classes, broader source
artifacts, browser/Vite parity, and real-GPU/pixel behavior.

## 4. Journal

Added `### 492. Shader hygiene closes as a subset: two \`hash\` helpers, a fixture
that tested the other question, and a JSON location that lagged its human twin
(2026-11-29)` and regenerated the section index with
`node scripts/journal-toc.mjs`. The index now reports **477 entries, §16–§492**.
The entry covers the four findings the brief named: the two `hash` declarations
and the fixture that tested the ambiguous case; the proven-private hybrid; the
imported-document error that pointed at the importer; and the JSON channel that
dropped the location its human twin carried. It also records byte identity, the
twins, legibility, the remainder and the closing gates.

## 5. Gates

All run in the foreground from the worktree with `ulimit -c 0` and
`--cache-dir /var/tmp/zigcache-pngine`; no detaching, no GPU.

| Gate | Exit | Actual result | Log |
| --- | ---: | --- | --- |
| `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `Build Summary: 174/174 steps succeeded; 2641/2641 tests passed` | `.agent/control/task-p13-t5-gate-test.log` |
| `ulimit -c 0; node scripts/journal-toc.mjs` | **0** | `journal-toc: wrote 477 entries (§16–§492)` | `.agent/control/task-p13-t5-gate-journal-toc.log` |
| `ulimit -c 0; node scripts/check-doc-fences.mjs` | **0** | `check-doc-fences: OK — 80 sjon fence(s) in 5 file(s) validate (66 fragment diagnostic(s) allowed, 3 negative(s) refused as marked).` | `.agent/control/task-p13-t5-gate-doc-fences.log` |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `0 of 1225 file(s) would change`; `journal-toc: index current (477 sections, §16–§492)`; `VGPU-13 hygiene measurement is current`; `check-doc-fences: OK` | `.agent/control/task-p13-t5-gate-drift.log` |
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | `tests 3001`, `suites 452`, `pass 2996`, `fail 0`, `cancelled 0`, `skipped 5`, `todo 0` | `.agent/control/task-p13-t5-gate-npm.log` |

One-line gate summary: **all five exit 0 — full Zig 174/174 steps and 2641/2641
tests, journal index 477 entries, doc fences OK, drift 0 of 1225 files, npm 3001
tests / 2996 pass / 0 fail / 5 skipped.**

## 6. Changed files

Documentation/index commit:

- `docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md` — status header and
  the `Subset landed, remainder open (2026-11-29)` record.
- `docs/plans/vgpu/README.md` — 13's roadmap cell, status sentence and
  arithmetic.
- `docs/plans/README.md` — the `vgpu/` row's status and arithmetic.
- `docs/journal.md` — §492 plus the regenerated section index.

Report/evidence commit:

- `.agent/control/task-p13-t5-report.md` (this file).
- `.agent/control/task-p13-t5-gate-test.log`,
  `task-p13-t5-gate-journal-toc.log`, `task-p13-t5-gate-doc-fences.log`,
  `task-p13-t5-gate-drift.log`, `task-p13-t5-gate-npm.log`.

## 7. Risks and scope notes

- **Documentation only.** No product source, test, fixture, schema, capability,
  generated measurement, payload or runtime file changed. The existing VGPU-13
  code/tests/fixtures from `ea87f705`, `ed02c0b7` and `469fc28f` are untouched.
- **No pixel or real-GPU claim.** The record explicitly says the evidence is
  local-CLI/static plus MockGPU command recording (`device: "mock"`,
  `pixelEvidence: false`), and keeps browser/Vite parity and all real-GPU/pixel
  gates open.
- **No new source-artifact claim.** The public sidecar/source-map format,
  `inspect` origin report, PNG metadata option, edit-aware columns and
  minified-name provenance are named remainder, not implemented.
- **No stdlib content.** The record follows the plan-11 ruling: same package
  mechanism, separate numerical/provenance review; no `@pngine/wgsl-std` content
  is claimed.
- **GitNexus unavailable**, as noted above; no graph claim is made.
