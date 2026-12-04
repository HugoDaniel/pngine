# VGPU-16 Task 1 — what the installed package can answer, and what plan 16 actually is

**Status: complete — measurement, generator, generated artifact and drift gate.**
No CLI command, docs page, MCP server or schema change was added. Start head
`b575fb5e` (clean). Code commit **`0a29412d`**; report/evidence commit
**`602f0367`**, plus the follow-up commit carrying the direct version-gate probe
(the handoff reply names its id).

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Plan: `docs/plans/vgpu/16-versioned-docs-and-agent-evals.md` (Purpose and TDD
  sequence). Artifact: `docs/plans/vgpu/16-discoverability-facts.md` (generated,
  143 lines). Generator: `scripts/measure-discoverability-facts.mjs`
  (`--regen` / `--check` / `--print`). Test:
  `tests/npm/discoverability-facts.test.js` (17 tests).
- Drift step: `drift_discoverability_facts`, wired into `zig build drift`.
- GitNexus code intelligence was unavailable: this checkout has no `.gitnexus/`
  directory and the session catalog exposed no GitNexus repo/query/context/
  impact/change tools. No graph edge is used as evidence; every claim below is
  from the checked-in source, the checked-in artifacts, the built CLI, the npm
  pack file list, or the five gates.

## 1. What the installed package can answer offline

Measured by running the built `zig-out/bin/pngine` in a fresh temporary
directory, not from the repository root.

| Question | Command or path | Measured answer | Verdict |
|---|---|---|---|
| what version is this? | `pngine version` (`--version`, `-v` identical) | exit 0; **stdout empty**; stderr `pngine 4.4.0`; no JSON. `build.zig` reads the version from `npm/pngine/package.json`. | **exists** |
| what documents exist? | `docs/*.md`, `docs/llms.txt`; no `docs` command | 13 top-level reference docs: **10 ship** in a source release, 3 held back by `.mirrorignore`. 11 links to shipped docs from shipped docs + root README, 3 orphans (`docs/iana-flac-application-id.md`, `docs/payload-kinds.md`, `docs/verify.md`), 0 broken. No docs index/TOC: `docs/README.md` absent; only `docs/journal.md` has a generated TOC (gate `journal-toc.mjs --check`); `docs/plans/README.md` is hand-maintained. `docs/llms.txt` is 613 lines / 19 level-2 headings / 11 fences (7 `sjon`), validated by `scripts/check-llms-txt.mjs` (fence programs validate clean, every fence has an info string, raw-GitHub URLs name shipped files, no em-dashes; it does not check form/key coverage). Of plan 16's 10 requested documents, **7 have a dedicated shipped file; TypeScript, WGSL-packages and debugging do not**. | **derive** |
| what examples exist and what does each do? | plan 15 index `docs/plans/vgpu/15-gallery-index.json`; `examples/README.md`; each file's first comment | 228 records for 228 valid examples. Index keys: `capabilities`, `controls`, `entryPoints`, `name`, `path`, `payloadBytes`, `payloadSha256`, `pipelineCount`, `shaderCount`, `slug`, `sourceBytes`, `thumbnail`, `uniforms`, `wgsl`. It does **not** carry description, topics or difficulty. 228/228 sources open with a comment (descriptions derivable from source); 0/228 carry explicit description/topic/difficulty keys; topics exist only as the hand-maintained groups in `examples/README.md`. | **derive** |
| how do I compile one? | `pngine simple_triangle.sjon` from a clean cwd | exit 0; stdout empty; writes `simple_triangle.png`; stderr `Created … (1x1, bytecode+executor, N bytes)`. `pngine compile simple_triangle.sjon -o out.pngb` also exits 0 (`Compiled … (N bytes)`). | **exists** |
| what does this document need? | `validate --target`, `types --json`, `inspect --json` | `examples/frame_guards.sjon`: validate status `ok`, 8 requirements, control `scene`; `--target node` exits 1 with status `ok`, supported=false, 8 refusals (`plan 03 has not landed; no Node surface exists`); types reports 1 uniform / 1 control; inspect reports device `wamr`, `pixelEvidence: false`, 2 initialization commands. | **exists** |
| what went wrong? | `validate --json`; plan 13 origin work | Human output starts `broken.sjon: validation failed`; a root JSON diagnostic has line/column/code but no `file` (the single input is the file). An imported-fragment error carries `"file":"badimport.sjon"` at 2:34; a package-fragment error names `node_modules/@example/broken/wgsl/first.wgsl` at 1:11. **The installed package's errors name files the user has.** | **exists** |

## 2. Gap table — plan 16's eight TDD steps

One decision per step, exactly one of **exists / derive / build / blocked**:

| Plan 16 TDD step | Decision | Measured reason |
|---|---|---|
| Docs index tests | **derive** | 10 shipped docs and their link graph exist; no docs index/TOC or docs command. Index/link/uniqueness tests derive from the files; search and installed-version equality need product + shipped content (0 docs in the package). |
| CLI output snapshots | **build** | No docs/examples commands, so no text/JSON, empty-result, many-result, pagination, unknown-path or invalid-flag output exists to snapshot. |
| Packed offline test | **blocked** | Blocked on **plan 11's packed tarball** (plan 11 status: `Subset landed (2026-11-28); browser protocol, packed tarball, workspace policy, public stdlib and execution gates open`). No package is packed, installed into a network-blocked project and run through the wrapper. |
| Example completeness | **build** | 228 valid examples and plan 15's 228-record index exist, but there is no curated selection, pull command or installed corpus (0 example files in the package); the transitive WGSL/image/WASM fixture also needs plan 11's package surface. |
| Filesystem security tests | **build** | No pull command exists; the compiler's path checks are not a publication boundary. Existing-destination, traversal/encoded/backslash, symlink-race and concurrent-pull tests must be built with pull. |
| Documentation evidence tests | **exists** | `check-llms-txt`, `check-doc-fences`, `check-sjon-reference`, generated `docs/capabilities.md` + `schema/surface-capabilities.json`, and `check-bundle-doc` already gate the claims. No new evidence gate is needed; packaging remains §3. |
| Agent smoke eval | **blocked** | Blocked on **a GPU for the real-render half**: this build's `--frame` exits 7 (`Error: --frame needs a native GPU backend that this build lacks.`). The negative no-local-docs fixture also needs shipped docs. |
| MCP parity if built | **blocked** | Blocked on the **conditional MCP adapter**: no MCP server or CLI command exists; plan 16 makes MCP optional. |

Four-way split: **exists 1 · derive 1 · build 3 · blocked 3**. The only page-and-index
work over existing facts is step 1's index/link/uniqueness half; the rest is
product work or an external dependency.

## 3. Version matching — what ships, what is repo-only, what a bump touches

Measured with `npm pack --dry-run --json --ignore-scripts` in `npm/pngine`, plus
the `files` allowlist and byte comparison of the schema copies.

| Artifact | Repo | Package | In `files`? | Ships? |
|---|---|---|---|---|
| `docs/llms.txt` | yes | absent | no | **no** |
| `docs/sjon-reference.md` | yes | absent | no | **no** |
| `schema/pngine.sjon` | yes | `npm/pngine/schema/pngine.sjon` | yes | **yes** |
| `schema/surface-capabilities.json` | yes | `npm/pngine/schema/surface-capabilities.json` | yes | **yes** |
| `examples/**` (228 valid) | yes | absent | no | **no** |

`npm pack` confirms **0 docs files, 0 example files, 0 llms files, 2 schema
files, 1 README**. The allowlist is exactly
`["dist/","bin/","src/","wasm/","schema/","README.md"]`. Both schema copies are
byte-identical to the repo and `zig build drift` compares them.

**Can a consumer read docs for the installed version?** No. `node_modules/pngine`
contains no `docs/`, no `examples/` and no `llms.txt`. `npm/pngine/README.md`
points at 2 remote doc references (one GitHub markdown link to
`docs/sjon-reference.md`; one inline-code raw `main` URL to `docs/llms.txt`).
A consumer must read the website/raw main; no local command can select docs for
the installed compiler.

**What a version bump must touch today:**

| File | Today | Bump obligation |
|---|---|---|
| `npm/pngine/package.json` | version `4.4.0`; 6 optionalDependencies pins at `4.4.0` | stamp version + every pin (`sync-versions.mjs`) |
| `npm/pngine-*/package.json` (6) | versions at `4.4.0` | stamp every platform version (`sync-versions.mjs`) |
| `CHANGELOG.md` | newest released heading `[4.4.0]` | add the matching heading; `sync-versions.mjs --check` fails otherwise |
| `docs/*.md` + `docs/llms.txt` (10 shipped) | 0 mentions of `4.4.0`; not packaged | nothing today; if shipped, add a version/content hash + gate |
| `examples/**/*.sjon` (228) | outside the package | nothing today; a shipped curated corpus needs a versioned manifest/hash |

**Would any gate catch a docs/package mismatch today? No.**
`sync-versions.mjs --check` covers 7 manifests, 6 optionalDependencies pins and
the CHANGELOG, and reads no docs file. `check-npm-metadata` covers licence/repo;
the `zig build drift` schema `cmp` covers only the schema copies;
`check-llms-txt`, `check-sjon-reference` and `check-doc-fences` judge content,
never the package version. There is no docs/package version gate, and there
cannot be while zero docs ship. A document could say `4.3.0` against a `4.4.0`
compiler and every current gate would stay green.

Direct negative probe (`task-p16-t1-no-version-gate.log`): append
`This guide describes pngine 4.3.0.` to `docs/llms.txt`, then run the two gates
that would have to catch it:

```text
node scripts/check-llms-txt.mjs --check --cli zig-out/bin/pngine
  check-llms-txt: OK — 7 sjon fence(s) validate clean, 11 fence(s) tagged, ...
node npm/pngine/scripts/sync-versions.mjs --check
  all 7 npm packages in sync at 4.4.0
```

Both exit **0** with the mismatched version line present; the file is restored
byte-identically afterwards. This task's own `--check` is a content-drift gate:
it would notice the edited line and fail until `--regen`, but it does not compare
the version, so a regenerated table accepts `4.3.0` against `4.4.0`.

**Decision: plan 16 is a release-pipeline task, not a docs task.** The
page-and-index work is small (step 1 derives; step 6 exists); publishing docs
that match the installed compiler requires adding curated docs/examples to the
`files` allowlist, generating a version/content-hash manifest at publish time,
and gating it against `pngine version` / `npm/pngine/package.json`. Writing
pages before that cannot satisfy the plan's premise.

## 4. Generator, known counts and stale-proof

- `node scripts/measure-discoverability-facts.mjs --regen --cli zig-out/bin/pngine`
  rewrites `docs/plans/vgpu/16-discoverability-facts.md`.
  `--check` measures again and fails on the first changed byte (absent artifact
  skips with a notice for the release cut); `--print` writes it to stdout.
- Known-count assertion, enforced in both `--regen` and `--check`:
  **13 top-level reference docs, 10 shipped, 228 valid examples**. The npm test
  also reads the committed artifact, so deleting it in a development checkout
  fails even though `--check` skips a release cut.
- Determinism: no timestamps, host names, absolute paths, tarball sizes or doc
  prose bytes. Compiler byte counts are normalized to `N bytes`. The one
  build-dependent probe is `--frame`, recorded as this build's exit 7 and
  labelled as such.
- Stale-proof (`.agent/control/task-p16-t1-stale-proof.log`):
  - mutate one row: `sed -i '0,/| derive |/s//| build |/' <artifact>` →
    `--check` exits 1 with `stale at line 40` naming the committed and measured
    cell;
  - restore the backup → `--check` exits 0 with `discoverability facts are current`.
- Targeted suite: 17/17 pass (`task-p16-t1-green-generator.log`); the RED run
  before the generator existed is `task-p16-t1-red-generator.log`.

## 5. Gates (all run at the final tree, all exit 0)

| Gate | Command | Result |
|---|---|---|
| Zig test | `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | exit 0 — **177/177 steps, 2641/2641 tests** |
| Standalone | `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | exit 0 — **106/106 steps, 1911/1911 tests** |
| npm | `ulimit -c 0; node --test tests/npm/*.test.js` | exit 0 — **3124 tests, 3119 pass, 0 fail, 5 skipped** |
| Types | `ulimit -c 0; npm run test:types` | exit 0 — 11 snapshot families, 6 sidecars, 45 agreement cases, tsc clean |
| Drift | `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | exit 0 — includes `discoverability facts are current`; 0 of 1237 files would change |

Logs: `.agent/control/task-p16-t1-gate-{test,standalone,npm,types,drift}.log`.

## 6. Files changed

Code commit `0a29412d`:

- `scripts/measure-discoverability-facts.mjs` — new measurement generator
  (CLI probes in a temp cwd, doc/link/LLMS scan, example-index read, npm pack
  classes, version-bump/gate findings, gap rows, Markdown renderer,
  `--regen`/`--check`/`--print`, known-count assertions).
- `docs/plans/vgpu/16-discoverability-facts.md` — new generated artifact (six
  question rows, requested-guide table, eight-row gap table, package/version
  findings, decision).
- `tests/npm/discoverability-facts.test.js` — new 17-test suite (known counts,
  measured facts, gap decisions, committed artifact, stale mutation/restore).
- `build.zig` — new `drift_discoverability_facts` step wired into `drift`;
  drift description updated.

Report/evidence commit `602f0367`: this file plus
`task-p16-t1-{red-generator,green-generator,stale-proof,gate-{test,standalone,npm,types,drift}}.log`.
The follow-up commit adds `task-p16-t1-no-version-gate.log` and the probe
paragraph above. `.agent/` is gitignored, so these are force-added.

## 7. Risks, limits and not-measured

- **A real packed install was not run.** Step 3 is blocked on plan 11's packed
  tarball; the `npm pack --dry-run` evidence proves what the tarball would
  contain, not that an installed consumer can run it.
- **No GPU pixels.** `--frame` exits 7 on this prebuilt CLI; that refusal is a
  measured fact, not a rendering claim. A `-Dgpu-native`/GPU host changes the
  probe and `--check` will correctly flag the table for regeneration.
- **No MCP.** No server exists; step 8 is conditional in the plan and blocked in
  the table.
- **No network/website docs were read.** The measurement is offline and
  checkout-only.
- **The known counts are intentionally brittle.** Any doc, example or package
  change fails `--regen`/`--check`/the npm test until the artifact is reviewed
  and regenerated.
- **GitNexus coverage unavailable**, as stated at the top; no graph claim was
  made.
- `docs/llms.txt`'s version is not checked by its gate; §3 records that gap
  rather than implying coverage.

## 8. Handoff

Status: **complete (measurement only)**. Code `0a29412d`; the report commit
contains this file and the evidence logs. All five gates exit 0. The fact table's
honest answer: the installed package answers version/compile/validate/inspect/
diagnostics offline, but ships **zero** docs and **zero** examples; docs and
examples are derivable from the repo, not installed; no gate relates a doc to
the package version; therefore plan 16 is decided by the release pipeline, not
by writing pages.
