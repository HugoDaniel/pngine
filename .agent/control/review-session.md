# Whole-session review — VGPU plan set (`b261a867..9ec9022f`, 307 commits)

Reviewed at `9ec9022f` (tree clean). Fixes landed on top: `af6aa80b`, `9e6da4bb`, `e51f9da5`, `02529468`; tree left
at **`02529468`**. Method: every claim below was re-derived by running the command or reading the source; the
controller's reports in `.agent/control/*-report.md` and `progress.md` were not used as evidence.

**Verdict: accept with findings.** Every byte-level and count claim I could re-derive holds — the hygiene byte
identity is 14/14 as recorded and in fact holds across all 212 corpus documents against the pre-hygiene baseline,
the six `:auto-uniforms` twins are byte-identical, the manifest hashes match the staged bytes, the flag bits and
`PNID`/`PNLB` blocks sit exactly where plans 05/06 say, adaptive quality gives 7/8/10 commands on three distinct
pipelines, and all eight generated-fact gates fail when their artifact is mutated (including the umbrella
`zig build drift`). The readback controller and the hygiene mangler survived adversarial construction: no leak,
no unpaired map, no stale resolve after `destroy`, and no rename of an entry point, binding, struct member,
member access or swizzle. What the review found is bookkeeping and packaging: the set's own index said a landed
command group "does not exist" (three files), the packed-content gate passed a tarball without `bin/` because it
silently fell back to the checkout's CLI, and two shipped guides were wrong (one stale listing, one `instanceof`
recommendation that fails across profiles). Those four had small unambiguous fixes and are committed with the
repro recorded in each message. Three smaller items are recommendations only. One hypothesis of mine — that
multi-row readbacks wider than 8192 bytes would silently return zeros — was tested on a real (SwiftShader) device
and refuted; it is recorded as checked, not as a finding.

Coverage limits: GitNexus was unavailable in this session (no `gitnexus` tool namespace, no MCP resources exposed),
so graph coverage is **unavailable** and all impact reasoning is source/search based. Web search was unavailable.
Graph-independent limitation of this host: `/home/agent/bin/sha256sum` shadows the real one and returns the
empty-input hash for *file* arguments (stdin works); every hash below was computed with Node's `crypto`.
`.agent/control/progress.md` carries an uncommitted controller entry written during the review; it is not mine and
was left untouched and unstaged.

## Verification table

| # | Claim | What I ran | What I saw | Result |
|---|---|---|---|---|
| A1 | README says 5/12/1; every plan header agrees; no `Complete` plan has an unmet TDD step without a named remainder | `grep` of each plan's `**Status:` line against `docs/plans/vgpu/README.md`; read the Deferred/remainder sections of 01, 02, 05, 06, 07 | Headers agree for all 18. The five Complete plans carry only named deferrals with promotion triggers (01: gallery fields → plan 15; 02: target verdicts → first needing host; 05/06/07: pstudio seam → first pstudio build). Plan 16's header/remainder and the README/parent-index rows said the `pngine docs`/`pngine examples` group "does not exist" / "open" although `8c424d36` landed it | **fail → fixed** (F2) |
| A2 | Every subset names what remains and a closing condition | Read each plan's `## Subset landed, remainder open` section | All 12 subsets carry closing conditions; 10 keeps the "acknowledged-drain decision" (README) and "step 6 backpressure" (header) as the same open cell. Plan 16's Step 3 remainder was stale (closing condition already met). `17-shared-context-facts.md:153` says "plan 17 stays Draft" where the header says "Measured — condition not met" | pass, 1 stale (F2), 1 label (F7) |
| A3 | Journal §484–§497 exist, append-only in order, index matches | `node scripts/journal-toc.mjs --check`; header scan of all 483 `### N.` headers for gaps/order | `index current (483 sections, §16–§498)`; §484–§498 present; every header number = previous + 1 | pass |
| B4 | Hygiene byte identity: boids/dragon/teapot = `ad97a674…`/`2eae5e5c…`/`967a9db6…` | `pngine compile <doc> -o <pngb>` for all 14 documents in `task-p13-t2-byte-identity-baseline.txt`, hashed with `crypto` | 14/14 sha256 equal to the recorded values | pass |
| B5 | No-collision documents untouched — sampled 14/14 | Recompiled all **212** documents in `pngine-metrics-baseline-20261128.json` (commit `c06f47c2`, pre-hygiene) with the current CLI | 212/212 plain-PNGB sha256 identical; 0 missing, 0 compile failures. The property is **universal over the corpus**, stronger than the sampled claim | pass |
| B6 | `:auto-uniforms` twins byte-identical (six shapes) | Compiled all six `_hand`/inferred pairs | 6/6 twin sha256 == inferred sha256 == recorded sha256, byte counts 893/1,095/1,109/664/1,017/876 | pass |
| B7 | `package-content.mjs --check` green; manifest hashes = staged bytes; manifest = what ships | `--check`; independent re-hash of all 28 manifest entries against `npm/pngine/<path>` **and** the repo source; `npm pack --dry-run --json` | check exit 0; 28/28 hashes and byte counts equal, staged == source; pack = 100 files, all 28 manifest paths packed, nothing under `docs/` or `examples/` unlisted, `llms.txt` packed | pass |
| B8 | Rendered PNG carries flag bits 8/9 and `PNID`/`PNLB` where plans 05/06 say | Rendered 5 artifacts; extracted `pNGb`; read flags u16 @6; parsed with the package's `parseUniformTable`/`parseUniformIdentities`/`parseLayoutBlock`; magic scan | bits set iff blocks exist; `PNID` at the legacy parser's cursor in the uniform-section tail; `PNLB` at `PNID.offset + length`; no magic elsewhere; `simple_triangle` bits clear, zero bytes; `adaptive_quality` bit 8 clear by rule (its `controls` block is filled by `control-inputs`, no identity rows) | pass |
| C9 | `inspect adaptive_quality --control quality=0\|1\|2` → 7/8/10 commands, three pipelines | The three commands (`--json`, and `-v` for the trace) | `first_frame.summary.total_commands` 7/8/10; draws 1/2/4; `set_pipeline(id=0\|1\|2)` = `fsLow`/`fsMid`/`fsHigh`; JSON `device` is `"wamr"` as the guide says | pass |
| C10 | Readback refusals fire before any GPU call | Read `npm/pngine/src/readback.js` in full (1,333 lines) | `requestKind` returns before `issue()` for every refusal (name, destroyed, lost, resolve, pure validation, no-draw, pending caps, missing handles); `device` is not in scope in the pure validator; the only `device.*` calls are inside `issue()` after validation | pass |
| C11 | Eight identities: constructible, exported from the entry and in `dist/index.d.ts`, `instanceof` on a real path | `node /tmp/opencode/review/c11-errors.mjs` (built `dist/`), `node --test tests/npm/errors-export.test.js` | 8 + base exported from `index.mjs`, `index.cjs`, `viewer.mjs`, `dev.mjs`; `dist/index.d.ts` declares all 9 (`export class`); real paths: `load()` → `PngineCapabilityError` (built Node entry), `restartSettled()` → `PngineRestartError` (built `viewer.mjs`), outbox/before-draw/readback on source-level real paths (authors' test 20/20). Init/Shader/GPU are reachable only through the production worker-message **mapping** (`workerErrorFromMessage`), not a throw, without a Worker. Cross-bundle `instanceof` is false (F3) | pass, with F3 |
| C12 | `pngine docs`/`examples`: list, show, `--check`, resolution order, exit codes; reuse vs duplicate | `bash /tmp/opencode/review/c12-docs.sh` (40 runs incl. malicious manifests and a symlink) | list/show/`--check` work; `source: checkout` from the repo, `source: installed` via `--content-root` (what the npm wrapper passes); the bare binary walks ancestors for `npm/pngine` only. Exits: 1 unknown, 2 unavailable, 4 malformed (unsafe/absolute/`..`/backslash paths, unknown schema, bad JSON), 8 mismatch, 9 missing example file (0 bytes partial output). `--check` **reuses** `bin/content.mjs` (spawned, no shell); the show path has its own comparator (F5). Symlinked document is printed (F5) | pass, with F5 |
| D13 | Each generated-fact gate fails when its artifact is mutated | `/tmp/opencode/review/d13-harness.mjs`, `d13-mutate.sh`, `d13-gallery-page.mjs` — see gate-integrity table | every gate failed under every in-scope mutation; restored byte-exact after each | pass |
| D14 | `test:consumer:content` fails on a deleted shipped file; harness does not read the checkout for the artifact | `bash /tmp/opencode/review/d14.sh` | deleted `llms.txt` / `simple_triangle.sjon`, or one appended byte → exit 1. Tarball packed **before** a staged-doc edit still PASSes → content is read from the tarball, not the checkout. Tarball with `bin/` deleted → **PASS** (F1, fixed). The **checker** and the **binary** do come from the checkout by design (`lib/content.mjs` re-exports `npm/pngine/bin/content.mjs`; CLI falls back to `zig-out/bin/pngine`) | fail → fixed (F1) |
| D15 | `zig build drift` is a real gate | Appended a line to `npm/pngine/schema/pngine.sjon`; `zig build drift` | exit 1, `67/70 steps succeeded (2 failed)`: the npm-schema `cmp` gate and the discoverability facts ("MEASURED DIFFERENT") | pass |
| E16 | One command per shipped guide produces the documented output | `node /tmp/opencode/review/e16-run.mjs` (scenario reconstructed from each guide's own fences) + direct diffs | 11 commands: wgsl-packages (validate `packages` incl. both integrity hashes; compile 601 B; byte twin `identical`, `c4867ae6…` ×2), typescript ×3, debugging ×2, agents ×3, adaptive-quality (7/1, 8/2, 10/4; `device: "wamr"`) all match. `docs/agents.md` pack listing was 13 paths vs 14 actual (F4, fixed); `docs/typescript.md` `instanceof` advice (F3, fixed) | fail → fixed (F3, F4) |
| E17 | `docs/sjon-reference.md` and `schema/pngine.sjon` agree on the new forms | `node scripts/check-sjon-reference.mjs`, `node scripts/check-sugar-ledger.mjs`; mutated the `:auto-uniforms` documentation | `83 forms and 306 keys documented`; `10 sugar form(s), 36 key(s), 25 with a hand-written twin`; removing `:auto-uniforms` from the reference fails the gate naming `bind-group :auto-uniforms`. `:package`, `:init`/init-step-list and `:auto-uniforms` (schema +50 lines since base) are documented; `:auto-uniforms` has no ledger row by plan 08's recorded decision (core inference, `sjon_core.zig` test) | pass |
| F18 | `errors.js`: behaviour change for `name`/`code` consumers; field differences vs the old plain Errors | Diffed every removed assignment in `d188ddb6` against the class fields; `f18-cross-bundle.cjs` | Values identical on every site (name/code/source/capacity/pending/lineNum/linePos/context/cause). Presence differs: `code`, `source` (and `operation`/`requestId` where applicable) are now always own properties, `undefined` where the old Error omitted them — `in`/`hasOwnProperty`/`Object.keys` consumers see a change, `err.code` readers do not. `cause` stays an enumerable own property (the before-draw site still assigns it). `dev.PngineGPUError !== viewer.PngineGPUError` (F3) | pass, with note + F3 |
| F19 | `readback.js`: leaks on refusal paths, `map`/`unmap` pairing, pending accounting, stale resolve after `destroy` | Full read + `f19-webgpu-probe.mjs` on SwiftShader Chromium 156 (adapter `google/swiftshader`; software evidence, not GPU evidence) | Synchronous refusals allocate nothing; every async failure path reaches `finally` → `unmapAll` then `destroy` (order correct, idempotent via `mapState`); `pendingBytes` decremented only when `pending.delete` succeeds; `invalidate`/`failAllLost` clear both. After `destroy`/`reload`, `live(record)` is checked after every `await` and `resolve` is guarded by `live && pending.get(id) === record` — no stale bytes. Hypothesis "rows > 8192 B silently read zeros": **refuted** — Chromium 156 has no `maxBytesPerRow`/`maxRowsPerImage` limit, and 16,384/32,768-byte-row copies returned correct pixels through the real controller | pass |
| F20 | Hygiene mangling never renames an entry point, `@group/@binding` variable, uniform struct member or `:requires` hole | Six constructed documents in `/tmp/opencode/review/f20/` through `validate`, `compile`, `inspect --extract-wgsl`, `types` | `hash_a(s.hash)`, `x_a(1.0) * v.x`, `time_a(settings.time)` with `struct Settings { time: f32 }`, the binding variable and the `types` sidecar (`time: number`) untouched; entry-point, binding-variable and `:requires` collisions refuse by name ("root declarations are not renamed", "resource variables are never renamed", "the name is a `:requires` hole") | pass |

## Findings

| # | Severity | Location | What is wrong | Repro | Smallest correct fix | Applied |
|---|---|---|---|---|---|---|
| F1 | Important | `tests/packed-consumer/content-pack.mjs` (`resolveCli` 107-141, the repository-CLI fallback 133-136, the call site ~207 at `9ec9022f`); `tests/packed-consumer/lib/content.mjs:1-17` | The `test:consumer:content` gate never asserts the tarball ships `bin/pngine.cjs` or `bin/content.mjs`: `resolveCli` falls back to the repository CLI and the checker is imported from the checkout, so a package whose `files[]` dropped `bin/content.mjs` (the file `pngine docs --check` spawns) passes. The header of `lib/content.mjs` claims the packed tests run the shipped checker; they run its checkout twin. npm always packs the `bin` entry, so only the checker is exposed in practice | `npm pack` → extract → `rm -rf package/bin` → `node tests/packed-consumer/content-pack.mjs --package-dir=<pkg>` → **PASS exit 0** ("cli: repository CLI") | Require both files in the extracted tree before the CLI is resolved. Recommended follow-up (design choice, not applied): `await import()` the **extracted** `bin/content.mjs` instead of the static checkout re-export | **yes** `af6aa80b` — red PASS→FAIL exit 1; baseline green; unit tests 85/85 |
| F2 | Important | `docs/plans/vgpu/16-versioned-docs-and-agent-evals.md:3,136-141,253-259,306-323` (line numbers at `9ec9022f`); `docs/plans/vgpu/README.md:3,77`; `docs/plans/README.md:70` | The set's index and plan 16's own record say the `pngine docs`/`pngine examples` command group "does not exist" / is "open" with "build that command group" as the closing condition; `8c424d36` landed list/show/`--check` and `tests/npm/docs-commands.test.js` pins the wrapper and the 2/4/8/9 negatives. Same class as the earlier "blocked on plan 11" false remainder | `grep -n "does not exist" docs/plans/vgpu/16-versioned-docs-and-agent-evals.md` vs `pngine docs --help` | Record the landing and name the real remainder (MCP parity conditional; the read-path hardening of F5) | **yes** `9e6da4bb`, `02529468` |
| F3 | Important | `docs/typescript.md` ("narrows on `instanceof` (no casts, no string comparison)"); `npm/pngine/src/errors.js:9-12` (textual inline contract) | The shipped guide's narrowing fails for errors raised by another profile: the class is inlined per bundle, so `PngineGPUError` from `pngine` is a different object from the one `pngine/dev` raises, and `pngine/core` / `pngine/mini` raise `PngineGPUError` while exporting no class. The pre-session `err.name` narrowing still works; the guide steers away from it | Node: `import dev from dist/dev.mjs, viewer from dist/viewer.mjs; new dev.PngineGPUError("x",{source:"validation"}) instanceof viewer.PngineGPUError` → **false** | State that `instanceof` is per entry; import from the raising subpath or discriminate on `name`/`source` across profiles. (A shared chunk would change the bundle contract and sizes — not attempted) | **yes** `e51f9da5` (prose only; staged copy and manifest regenerated) |
| F4 | Minor | `docs/agents.md:161-174` (+ staged copy) | Documented `npm pack --dry-run` listing has 13 paths; the command prints 14 (`docs/adaptive-quality.md`, shipped with plan 18) | `diff <(sed -n 161,174p docs/agents.md) <(listing)` | Add the missing path | **yes** `e51f9da5` — now byte-equal, 14 paths |
| F5 | Minor | `src/cli/docs.zig:891-896` (`readRootFile`), `:994`, `:1105`; vs `npm/pngine/bin/content.mjs:126-133` | `docs <name>` / `examples <id>` read a listed path with `readFileAlloc`, which follows symlinks and does not require a regular file; the Node checker refuses both. So `--check` flags `docs/leak.md` as a symlink on the very package where `docs leak` prints it. Content is printed only after a byte-length **and** sha256 match, so exfiltration needs the attacker to already know the bytes; with a wrong hash the refusal prints the target's actual length and sha256 (a local oracle). Also makes the commit's "one hash comparator" claim imprecise: the show path has its own, laxer comparator | Package with `docs/leak.md → /etc/hostname` and a manifest carrying its real bytes+sha256: `pngine docs leak --content-root <pkg>` → prints `ai-linux`, exit 0; wrong hash → exit 8 printing `actual <sha256>` | Refuse anything but a regular file in `readRootFile` (and the per-file loop in `showExample`), with a symlink fixture that fails first. Recorded as plan 16's remainder (F2) | no — security policy choice; recommended |
| F6 | Minor | `src/capabilities.zig:247-302` + 18 generated/pinned files (19 tracked) | Every `node`-surface refusal reads "plan 03 has not landed; no Node surface exists". Plan 03 landed its refusal subset on 2026-11-27 (Node `load`/`draw`/`readTexture` reject with `PngineCapabilityError`). The verdict (`unsupported`) is still right; the reason is stale and ships through `validate --target node`, `content-manifest.json` (`capabilities.node.refusals`) and the gallery index | `pngine validate examples/simple_triangle.sjon --target node` | Reword the registry string and regenerate `schema/surface-capabilities.json` (×2), the manifest, the gallery index and the 3 pinned tests. Cross-cutting (19 files) — left as a recommendation | no |
| F7 | Minor | `docs/plans/vgpu/17-shared-context-facts.md:149,153` (generated by `scripts/measure-shared-context.mjs`) | Closing statement says "Plan 17 remains Draft / conditional" and "plan 17 stays Draft" while the plan header and README say "Measured — condition not met". Same meaning (never implemented), different label | `grep -n "Draft" docs/plans/vgpu/17-shared-context-facts.md` | Align the generator's wording and `--regen`; or leave as the dated record it is | no — label choice |

Counts: **0 Critical, 3 Important (F1–F3), 4 Minor (F4–F7)**; 4 applied, 3 recommended.

Notes that are not findings: (a) the discoverability facts read the **checkout** copy of the guides by design
(`build.zig:2897`), so a staged-only edit does not move them — package-content owns staged integrity and fails on
that mutation; (b) the gallery-page check is a structural attachment check (7 needles, no hand-typed count), not a
byte comparison — arbitrary page text edits pass by design while every detachment mutation fails; (c) the Node
entry exports `readTexture` but not `readBuffer`, consistent with every doc; (d) `createReadback` has no
production caller yet ("not wired to a public `p` handle"), so F19's findings are latent; (e) `pending()` reports
zero after `reload()` while the old in-flight staging buffers are still mapped until their late map settles —
documented in `invalidate`, bounded by `READBACK_LIMITS`.

## Gate-integrity table

| Gate | Mutation applied | Did it fail |
|---|---|---|
| compile-inference (`measure-compile-inference.mjs --check`) | schema string in the JSON artifact; a document count → 999; a cited schema file gains a leading blank line | yes ×3 (exit 1, "stale at line N") |
| wgsl-packages (`measure-wgsl-packages.mjs --check --cli`) | a recorded probe exit code → 77; plan 11's generated record (`Probes: N` → 999) | yes ×2 |
| hygiene (`measure-wgsl-hygiene.mjs --check --cli`) | a recorded sha256 digit; a recorded probe exit code → 77; **edited fixture** `private_fn.sjon` body | yes ×3 |
| discoverability (`measure-discoverability-facts.mjs --check --cli`) | a table cell → 999; an extra file under `npm/pngine/docs/`; `package.json` `files[]` drops `docs/`; a **source** guide's first heading; a cited schema file gains a blank line | yes ×5. (A **staged**-only trailing newline/heading edit passes by design — see note a) |
| performance (`measure-performance-facts.mjs --check --cli`) | a recorded count → 99999 | yes |
| shared-context (`zig build drift_shared_context`) | the 7,471,104 B figure → …105; a cited source file gains a leading blank line | yes ×2 |
| gallery-facts (`zig build drift_gallery_facts`) | `payloadSha256` in the index; a committed thumbnail byte (`examples/assets/Di-3d.png`); a recorded count in `15-gallery-facts.md`; page: remove `fetch("./gallery.json"`, remove `id="coverage"`, hand-typed coverage count, delete the page, remove `index.coverage.sentence` | yes ×9. (Page title/number/appended-comment edits pass by design — see note b) |
| package-content (`package-content.mjs --check --cli`) | a manifest sha256; a staged doc byte; a **source** doc byte; a staged example byte; an extra unlisted file under `npm/pngine/docs/` | yes ×5 |
| `test:consumer:content` | deleted `llms.txt`; deleted `examples/simple_triangle.sjon`; appended byte to `docs/abi.md` | yes ×3 (exit 1). `bin/` deleted → passed before F1, fails after |
| `zig build drift` (umbrella) | appended line to `npm/pngine/schema/pngine.sjon` | yes (exit 1, 67/70 steps, 2 failed) |
| `check-sjon-reference` | `:auto-uniforms` removed from the reference | yes (names `bind-group :auto-uniforms`) |
| `zig build` re-run check | mutated an artifact and re-ran the **named** `zig build drift_*` step | re-ran and failed (not a cached green) |

Zig note: none of the eight drift commands declare `has_side_effects` or a file input; I expected a cached green
after an artifact-only edit and tested for it — Zig 0.16 re-ran the step and failed, so the gate is live between
CLI rebuilds on this toolchain.

## Gates on the tree left behind (`02529468`)

```
ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine          exit 0  181/181 steps, 2645/2645 tests (492 s)
ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine exit 0  106/106 steps, 1911/1911 tests (369 s)
ulimit -c 0; node --test tests/npm/*.test.js                                           exit 0  3236 tests, 3231 pass, 0 fail, 5 skipped (355 s)
ulimit -c 0; npm run test:types                                                        exit 0  11 snapshot families, 45 agreement cases, tsc clean (10 s)
ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine                      exit 0  (281 s; webgpu-enums skips by design: gpuweb spec absent)
ulimit -c 0; npm run test:consumer:content                                             exit 0  PASS docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0 (2 s)
```

`ZIG_LOCAL_CACHE_DIR=/var/tmp/zigcache-goldens` was exported for the Zig runs. Logs: `/tmp/opencode/review/gate-*.log`.
`git status` after the gates: only `.agent/control/progress.md` (the controller's entry).

Commits made by this review (all on `agent/pngine50`): `af6aa80b` test(consumer), `9e6da4bb` docs(plans),
`e51f9da5` docs(guides), `02529468` docs(plans), plus this report.

## Handoff

Small, mechanical items a cheaper worker can do under the usual red-first rule:
1. **F5 hardening** — in `src/cli/docs.zig`, make `readRootFile` and the per-file read in `showExample` refuse
   symlinks and non-regular files; add a symlink fixture under `tests/fixtures/` or in `tests/npm/docs-commands.test.js`
   that fails first (the repro package in `/tmp/opencode/review/c12/link/` is the model). Keep `content.mjs` as the
   reference behaviour (`lstatSync` + `isSymbolicLink`/`isFile`). Rebuild, run `zig build test` and
   `node --test tests/npm/docs-commands.test.js`.
2. **F6 rewording** — replace the `node`-surface reason string in `src/capabilities.zig` (e.g. "no headless
   backend: plan 03 landed the refusal surface only; real Node render/readback is unavailable"), then
   `zig build capabilities-export -- --regen`, `node npm/pngine/scripts/package-content.mjs --cli zig-out/bin/pngine`,
   `node scripts/measure-gallery-facts.mjs --regen …`, and update the three pinned tests. Expect ~19 files; read the
   regenerated diffs, do not hand-edit generated output.
3. **F1 follow-up** — make `tests/packed-consumer/lib/content.mjs` (or `content-pack.mjs`) import the checker from
   the extracted package so the tarball's own copy is what runs; keep the checkout re-export for T7 if needed.
4. **F7** — decide whether `17-shared-context-facts.md` keeps "Draft"; if not, edit the generator template and `--regen`.
