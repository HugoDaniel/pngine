# VGPU-08 Task 4 — closing report

**Status: complete for this bounded close; VGPU-08 lands as Subset landed, not
complete.** Branch `agent/pngine50`; base `4faf4caf`; tree clean after the
commits. Documentation and indexes only: no source, tests, schema, wire, caps,
examples or generated artifacts changed. No GPU command, submission or readback
was made; this task adds no pixel claim.

| Commit | Subject |
|---|---|
| `f11e2ffb` | `docs(vgpu): close VGPU-08 as a subset and record the remainder (VGPU-08 4)` |
| this report's commit | `docs(control): add the VGPU-08 Task 4 close report` (hash reported in the reply) |

Task-owned files in the docs commit:

- `docs/plans/vgpu/08-compile-time-resource-inference.md` — status header and
  the new closing record;
- `docs/plans/vgpu/README.md` — set status line, count, and the plan-08
  roadmap cell;
- `docs/plans/README.md` — the `vgpu/` row;
- `docs/journal.md` — §489 plus the regenerated index.

The assigned report artifact is this file. `.agent/` is ignored by
`.git/info/exclude`; it is force-added as its own commit, matching the Task 1–3
report convention on this branch.

## 1. The record's outline

`docs/plans/vgpu/08-compile-time-resource-inference.md` now ends with
`## Subset landed, remainder open (2026-11-28)`:

1. **Opening.** VGPU-08 is not complete. Its measurement separated four
   candidate derivations; exactly one — the narrow, all-or-nothing
   `:auto-uniforms` — was both a complete derivation and buildable. The
   anchored fixed-size buffer size is complete as a fact but has no form of its
   own; the vertex layout and general multi-resource synthesis stayed partial
   and were not built. No pixel was read.
2. **`### The derivation that landed`.** The opt-in key, the synthesized
   `(buffer …)` + `(entry …)` pair, deterministic
   `auto_uniforms__g<group>_b<binding>` naming, reflected size,
   `[uniform copy-dst]`, explicit-entry precedence, and the pure-emitter
   classification with its empty-registry gate (`zig build test-core`: 175 core
   / 52 sugar across 227 fixtures; no sugar-ledger row).
3. **`### Byte identity: six shapes, one without a twin.`** The six-pair table
   with sizes and sha256s, re-checked at closing head; the runtime-sized-array
   shape with no valid ordinary twin (`auto_uniforms_unfixed_size`); and the
   explicit "not claimed" list (arbitrary hand order, the allowed 8-destination
   side, pixels).
4. **`### The refusal boundary.`** The under-refusal (silently omitted sampled
   handle) and the over-refusal (`texture` prefix vs `texture_`), then the
   eight named refusals: join cap at nine; the repeat shape whose ten row visits
   must count nine distinct destinations; layout size; alignment-only;
   member-layout-only; sampled handle; cross-kind name collision; pruned-empty
   group. The remaining named codes and the internal last-resort misses are
   named.
5. **`### What remains open.`**
   - *Step 4 — real-pixel equivalence*: not run on this host; closes on a
     real-GPU host with the Mac CDP hardware lane plus native/headless,
     comparing the inferred documents/twins and the direct, indexed, instanced,
     multi-pass and depth/MSAA categories at identical frames with provenance
     and `pixelEvidence: true`. A SwiftShader run would be a separate
     software-labelled row.
   - *General multi-resource synthesis*: open, **not kept as a future slice of
     Plan 08** — the missing facts are resource kind, shape, sample class,
     usage and the mixed-claim rule, not a spelling; a future plan must measure
     and settle them first.
   - *The 8-way join cap*: open as a separate decision; the corpus has 60
     destinations against a cap of 8 (and 23 in bitonic), the shipped rule
     refuses rather than addressing eight of sixty, and moving the cap has its
     own cost and measurement.
6. **`### Cost.`** Payload: none — the six inferred documents are byte-identical
   to their ordinary twins and the empty-registry compile is identical, so the
   key adds no wire section, opcode or metadata. Bundle caps: none moved — no
   Plan 08 commit changed `SIZE_BUDGETS`, the metrics budgets or a runtime
   module; the work is compiler/schema/tests/examples/docs, and the current
   budgets pre-date the close.

## 2. Index strings as applied (quoted)

1. **Plan 08 header** (`docs/plans/vgpu/08-compile-time-resource-inference.md:3`):

   > **Status: Subset landed (2026-11-28); real-pixel equivalence and general synthesis open** · Size: **L** · Depends on: 05 and 06; measurement from 01 · Created 2026-11-23

2. **08's roadmap cell** (`docs/plans/vgpu/README.md`, "Roadmap at a glance"):

   > | [08 — Compile-time resource inference](08-compile-time-resource-inference.md) | Narrow uniform synthesis with hand-written twins | L | Subset landed (2026-11-28); real-pixel equivalence and general synthesis open |

   The deliverable cell changed from "Narrow vertex/uniform inference" to
   "Narrow uniform synthesis": vertex inference did not ship.

3. **`docs/plans/vgpu/README.md` status and count**:

   > **Status: 01, 02, 05–07 complete (2026-11-27); 03 and 04 subsets landed (2026-11-27 / 2026-11-28), real render and golden evidence open; 08 subset landed (2026-11-28), real-pixel equivalence and general synthesis open; 09 subset landed (2026-11-28), static-export correctness, real-pixel and real-performance evidence open; 10 subset landed (2026-11-28), browser pixel evidence and the acknowledged-drain decision open; 8 Draft plans** · Created 2026-11-23

   > The set counts **5 complete plans + 5 subsets (03, 04, 08, 09, 10) + 8 Draft = 18 plans**.

4. **`docs/plans/README.md`'s `vgpu/` row** (changed segments):

   > 03, 04, 08, 09 and 10 subsets landed (2026-11-27 / 2026-11-28): real render and golden evidence open for 03/04; real-pixel equivalence and general synthesis open for 08; real-pixel, real-performance, static-export and lifecycle evidence open for 09; browser pixel evidence and the acknowledged-drain decision open for 10

   > 5 complete + 5 subsets + 8 Draft = 18 plans

Plan 08 is out of the Draft-only summary and named as a subset in all four
cells.

## 3. Arithmetic

- 5 complete: 01, 02, 05, 06, 07.
- 5 subsets: 03, 04, 08, 09, 10.
- 8 Draft: 11, 12, 13, 14, 15, 16, 17, 18.
- 5 + 5 + 8 = **18**.

## 4. Journal

`### 489. Compile-time inference closes as a subset: one derivation of four, a
60-against-8 fan-out, and a refusal boundary that leaked both ways
(2026-11-28)`. The regenerated index reads `§16–§489 (474 entries)`. The entry
covers: the quarter-true plan premise; the measure-first corpus (559 documents;
376 slot keys; the corrected destination fan-out of 60 against the 8-cap, with
the old 26 identified as the reverse `maxEntryReferencesPerBuffer`); the one
narrow derivation and its core classification; twins first and the six raw
byte-identical pairs; the sampled-handle omission and the `texture`-prefix
over-refusal; the nine/ten join-cap count; the three open remainder items; the
zero-payload/no-bundle-cap cost; and the gate line.

## 5. Gates (actual exits, final docs tree before the commits)

All commands from the worktree root with `ulimit -c 0`:

| Command | Exit | Result |
|---|---:|---|
| `node scripts/journal-toc.mjs` | 0 | `journal-toc: wrote 474 entries (§16–§489)` |
| `node scripts/check-doc-fences.mjs` | 0 | `OK — 80 sjon fence(s) in 5 file(s) validate (66 fragment diagnostic(s) allowed, 3 negative(s) refused as marked)` |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | `0 of 1173 file(s) would change`; `journal-toc: index current (474 sections, §16–§489)`; `compile-inference table is current`; `check-sugar-ledger: OK` (10 forms / 36 keys / 25 twins); `check-doc-fences: OK` |
| `node --test tests/npm/*.test.js` | 0 | `tests 2968`, `suites 446`, `pass 2963`, `fail 0`, `cancelled 0`, `skipped 5`, `duration_ms 179991` |

`git diff --check` was exit 0 before the docs commit. The journal-toc, fences
and drift gates were re-run after the final journal wording edit; the npm suite
does not read `docs/journal.md` or the plan files and was run on the same code
tree (no source changed in this task).

Supplementary byte-identity verification at closing head (CLI rebuilt first
with `zig build --cache-dir /var/tmp/zigcache-pngine`, exit 0; `sha256sum` on
this host prints the empty-input digest for non-empty files, so Node's
`crypto` was used):

```
$ node -e '<compile all six pairs; sha256 each side>'
inferred_uniforms              893 893 25148eff68eabb0d0fcbe3556c9bc0f2ba966792c037ff2ef8780f3beefe5d39 MATCH
inferred_uniforms_claimed     1095 1095 383f74149e42bb631027d2457f72ad39cb6d917eefd092bd209433833f25446c MATCH
inferred_uniforms_two_slots   1109 1109 1dd20837ae43feea720d92f5e350df72a40265cee14d2cdaae8b677e583d7980 MATCH
inferred_uniforms_shared_slot  664  664 9d848fdc332b9f2fd0aa17060a25192b9ba3aa38d971ce98ae5648fc46f47356 MATCH
inferred_uniforms_padding     1017 1017 bd048606c15c4aea41089fb312f3ae99e321ad18ae23b19ef5ec7a0204fb29a8 MATCH
inferred_uniforms_two_stages   876  876 44b0436097f893a3f388adca0a9a583199b601e3a252caccc522d546db37d7cd MATCH
```

Refusal spot-checks with the rebuilt CLI (`validate --json`) returned the
expected codes: `auto_uniforms_join_cap` for both join-cap fixtures (message
says "9 distinct destinations"), `auto_uniforms_layout_conflict` for the size,
alignment-only and member-layout-only fixtures, `auto_uniforms_unsupported_binding`
for the sampled handle and the storage binding, `auto_uniforms_name_collision`,
`auto_uniforms_empty`, `auto_uniforms_too_small`, `auto_uniforms_too_large`,
`auto_uniforms_explicit_layout`, and `auto_uniforms_unfixed_size` for the
runtime-sized array.

## 6. Cost evidence

- **Payload:** zero against the ordinary twin for all six covered shapes; the
  inferred and hand payloads are the same file. The empty-registry classification
  compile is byte-identical to the ordinary compile, and `:auto-uniforms` adds no
  wire record or opcode. This is a six-shape claim, not a general one.
- **Bundle caps:** no Plan 08 commit changed `npm/pngine/scripts/bundle.cjs`'s
  `SIZE_BUDGETS`, `tests/npm/pngine-metrics.test.js`, or a runtime module. The
  work is in `src/dsl_sjon/Emitter.zig`,
  `src/dsl_sjon/auto_uniforms_source.zig`, the schema, tests, examples and docs.
  The current budgets (viewer 143,205 B, dev 149,110 B, core 96,615 B) were set
  before this close; the executor variant budgets are untouched because no
  executor changed.

## 7. Risks and limits

- **Step 4 stays open.** No browser or native/headless pixel ran. Byte identity
  is not pixel identity; the record says so and names the hardware lanes that
  would close it. No software-WebGPU or hardware-WebGPU evidence was produced,
  and none is claimed.
- **General synthesis is dropped as a Plan 08 slice.** It remains an open
  question for a future plan after its own measurement; nothing is promised.
- **The 8-way cap is unchanged.** The 60-destination slot refuses; moving the
  cap is a separate decision with its own cost.
- **GitNexus coverage unavailable.** The Code Mode catalog exposes no
  `list_repos`/`query`/`impact`/`detect_changes` tools, `search` returns no
  GitNexus tool, `.agent/control` MCP resources carry no GitNexus index, and this
  checkout has no `.gitnexus/run.cjs` or `.gitnexus` directory. No graph claim
  is made; the task is documentation-only and no existing symbol changed, so
  impact was not applicable and the graph limitation did not hide a code edit.
  This is the harness's documented platform limitation, reported rather than
  papered over.
- **Independent review is the parent's.** This report records what changed and
  what was run; it does not substitute for review.
