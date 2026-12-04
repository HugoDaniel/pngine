# VGPU-16 Task 5 report — CLI output snapshots and an agent smoke eval that can fail

**Status: step 7 complete; step 2 landed for the existing agent-facing CLI surface,
with one named scope conflict.** The conflict is real and belongs at the top of this
report: at head `0314d125` the plan's `pngine docs …` / `pngine examples …` commands
do **not exist**, so there is no search/listing output to snapshot. I did not invent
a new product CLI (the brief says “Tests, their fixtures and the eval script. No CLI
behaviour change”), and instead pinned the discoverability surface that does exist:
`types`, `validate`, `inspect`, `compile --manifest` and the content manifest whose
listings they consume. The literal docs/examples snapshots and plan steps 4–5 remain
open. §1 states the evidence and the mapping.

- Repository: `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
  `agent/pngine50`, base **`0314d125`** (clean).
- Implementation commit **`9cc7384a`** — `test(vgpu): pin agent-facing CLI output and
  add a doc-driven smoke eval (VGPU-16 5)`.
- This report and the evidence logs are the next commit.
- No CLI flag, message, schema, generated artifact, package manifest or staged doc
  changed. Only tests, test fixtures and `scripts/agent-evals.mjs` were added.
- GitNexus graph coverage was unavailable in this harness: `tools.gitnexus.*` is not
  exposed, no MCP resource is listed, and this checkout has no `.gitnexus/run.cjs`.
  No graph claim is made; every statement below is source, test or command output.

## 1. Step 2’s scope conflict, stated before the table

### What the brief asks for

Plan 16’s step 2 names text/JSON snapshots for “empty results, many results,
pagination/truncation if present, unknown paths, and invalid flags”. The task brief
sharpens that to “a search or listing that matches nothing”, “a listing over the whole
corpus”, “a malformed document, and a malformed manifest”, and says the diagnostic
shape should include `file`/`line`/`column`/`message` “where the plan-13 origin work
supplies them”.

### What exists at the base

The CLI dispatch in `src/cli.zig` is the complete command list at this head:

```text
compile validate inspect check render play embed extract pack ls bundle list
diff types doctor verify help version
```

`pngine --help` prints the same list. There is no `docs` command and no `examples`
command. Task 1’s own report says it plainly:

> `CLI output snapshots` | **build** | No docs/examples commands, so no text/JSON,
> empty-result, many-result, pagination, unknown-path or invalid-flag output exists
> to snapshot.

Task 2’s report repeats that “the native `docs`/`examples` commands … remain open”.
So the brief’s premise (“the rest of the plan is landed or blocked”) is false for
steps 4–5 as well: there is no `examples pull`, no filesystem-publication boundary
and no docs index command. Building that surface is a product change, not the
tests/fixtures/eval work this task authorises.

### What this task pinned instead

The plan’s purpose is that “the discoverability surface is what an agent reads”. The
surfaces an agent reads today are the staged docs plus four CLI contracts, and those
were snapshotted:

| Plan-16 case | Case implemented here | Why this is the honest mapping |
| --- | --- | --- |
| Empty search/listing | `types` host-map listing with zero rows; `validate` diagnostics list with zero rows | There is no search command; these are the two existing listings an agent can get empty, and both have text and `--json` forms |
| Many results / whole corpus | `types --json` for all **9** manifest examples in manifest order | The curated corpus is the only closed, installed listing; rows are checked for shape, per-row counts against the manifest, and aggregate counts |
| Malformed document | Unclosed root form; imported fragment with an undeclared identifier | The root case pins parse diagnostics; the import case pins plan-13’s `file` origin |
| Malformed manifest | Malformed content manifest (the discoverability allowlist) and malformed `compile --manifest` | The content manifest is the plan-16 manifest; the compile manifest is the CLI’s other manifest contract |
| Pagination/truncation if present | Not present | The corpus is nine rows; the plan itself makes pagination optional |
| Unknown paths / invalid flags | Not added here | No docs/examples commands exist to reject them; existing command tests cover their own flags |

The literal docs/examples snapshots are therefore a **blocked remainder**, not a
silently substituted contract. If the command surface is built later, this file’s
cases should be extended with `docs find`/`grep` and `examples search` results, not
treated as already covered.

## 2. Snapshot table

File: `tests/npm/cli-output-snapshots.test.js` (9 tests). Fixtures live under
`tests/npm/fixtures/cli-output/`. The malformed documents are committed as
`.sjon.in` and copied to a temp `.sjon`: the drift gate’s codemod walk parses every
`.sjon` under `tests/`, so an intentionally unclosed form must not sit in the tree
with the scanned extension.

**Normalisation rule, stated in the test:** every absolute output path is replaced
with `<TMP>/<basename>`. The test contains no temp-directory name, so a differently
named `mkdtemp` cannot fail it. Repo-relative input paths are pinned as the CLI
received them. No timing, hostname or temp path is asserted.

| # | Case | Command (cwd) | Exit | Pinned shape | Normalised |
| --- | --- | --- | --- | --- | --- |
| 1 | Empty host-map listing, text | `types examples/simple_triangle.sjon -o <tmp>` (`npm/pngine`) | 0 | stdout empty; stderr is exactly `Generated: <path>`; sidecar has empty `Uniforms`/`Buffers`/`Textures` | `Generated:` path → `<TMP>/simple_triangle.types.ts` |
| 2 | Empty host-map listing, JSON | same `--json` | 0 | 12 top-level keys and types; `status:"ok"`; `input`/`inputKind`; six counts all 0; `ambiguities:[]`; stderr empty | `output` → `<TMP>/simple_triangle.types.ts` |
| 3 | Many results: whole corpus | `types <manifest.examples[i].entry> --json` for all 9 (`npm/pngine`) | 0 ×9 | per row: 12-key exact set + types, `status:"ok"`, `input` is the manifest entry, `uniforms`/`controls` equal the manifest’s derived counts, ambiguity rows have `path` + ≥2 `qualifiedNames`; aggregate `24 uniforms / 20 identityRows / 8 buffers / 2 textures / 2 controls / 0 conflicts`; ambiguity paths pinned `aspect,height,time,width` | each `output` → `<TMP>/<id>.types.ts` |
| 4 | Empty diagnostics, text | `validate examples/simple_triangle.sjon` | 0 | stdout empty; stderr exactly `examples/simple_triangle.sjon: OK\n` | none (input is relative) |
| 5 | Empty diagnostics, JSON | same `--json` | 0 | 10-key exact set + types; `status:"ok"`; `diagnostics`/`unlocated`/`dependencies`/`packages` empty; `dropped`/`suppressed` 0; 7 requirement rows with `id/features/limits/plugins/abi`; `uniformIdentity` has its five array keys; stderr empty | none |
| 6 | Malformed root document, text | `validate malformed-root.sjon` (temp fixture tree) | 1 | stdout empty; stderr starts `malformed-root.sjon: validation failed`, then indented `line:column:` diagnostics | fixture copied to temp; pinned name is relative |
| 7 | Malformed root document, JSON | same `--json` | 1 | 5-key error set + types; `status:"error"`, `message:"validation failed"`, `unlocated:[]`; every diagnostic has `severity`/`line`/`column`/`message`, optional `endLine`/`endColumn`/`code`; a parse `code` exists; root diagnostics have **no** `file` | none |
| 8 | Imported-fragment origin, text | `validate malformed-import.sjon` | 1 | stderr starts `malformed-import.sjon: WGSL error in './bad-import.wgsl' at 2:10` | none (origin is the fixture’s relative spelling) |
| 9 | Imported-fragment origin, JSON | same `--json` | 1 | 5-key error set + types; ≥2 diagnostics; each has `file === "./bad-import.wgsl"`, `line 2`, `column 10`, severity/message; an `error` is present | none |
| 10 | Inspect facts, text | `inspect examples/pass_shader_art.sjon` | 0 | stdout empty; stderr has `Evidence: device: "mock", pixelEvidence: false` and `Execution OK: N GPU calls` | none |
| 11 | Inspect facts, JSON | same `--json` | 0 | 12-key exact set + types; `status:"ok"`, `device:"wamr"`, `pixelEvidence:false`; `module` 10-key exact set/types and positive bytecode; one WGSL entry; requirement rows; errors/warnings empty; init/frame key presence; shader row 3-key set | none |
| 12 | Assembles WGSL, JSON | same `--extract-wgsl --json` | 0 | same 12-key set; `pixelEvidence:false`; one shader; 5-key extract row; `source_length === source.length`; source has `@fragment fn fs` and the `pngine` binding | none |
| 13 | Malformed content manifest | `checkPackageContent({manifestPath})` | n/a (in-process) | `manifest:null`; exactly one finding; prefix `npm/pngine/content-manifest.json: invalid JSON: ` | finding already names the repo-relative path |
| 14 | Malformed compile manifest | `compile <example> -o <tmp> --manifest malformed.manifest.json` | 1 | stdout empty; stderr exactly `Error: previous manifest 'malformed.manifest.json' is not a v1 compile manifest: error.InvalidManifest\n`; no artifact | none (manifest name is relative) |

The `inspect` text/JSON difference (`device: "mock"` in the fake-execution evidence
line vs `device: "wamr"` in the JSON analysis report) is pinned as it is. Both say
`pixelEvidence:false`; the text line labels itself a recording fake. No message was
changed.

## 3. The agent smoke eval — `scripts/agent-evals.mjs`

A deterministic, named-assertion script. It creates a fresh temp project, extracts
the program from the **staged** package docs, writes it there, and runs the built CLI
with cwd in that project. It removes the project afterwards. Exit 1 on any failure;
`node scripts/agent-evals.mjs` is the CI entry point and
`tests/npm/agent-smoke-eval.test.js` runs it (including negative fixtures) inside
`node --test tests/npm/*.test.js`.

It reads `npm/pngine/llms.txt` and `npm/pngine/docs/sjon-reference.md`, and refuses
the repo’s `docs/llms.txt` / `docs/sjon-reference.md`: `staged-docs` asserts neither
path is inside `<repo>/docs`. `--package <dir>` lets the negative tests pass a
temporary copy without touching the staged files.

### Assertions and the load-bearing doc claim for each

| Assertion | What it proves | Load-bearing doc claim (breaks → assertion fails) |
| --- | --- | --- |
| `staged-docs` | Both docs exist in the installed package, not the repo | The package ships `llms.txt` and `docs/sjon-reference.md` |
| `guide-minimal-pass` | The guide’s ``## `(pass …)` sugar`` section has exactly one `sjon` fence, and it uses `pass-graph` / `(pass :name …)` / `pngine.time` | `llms.txt` documents that exact minimal fullscreen-pass program in that section |
| `reference-pass-sugar` | The reference documents `(pass-graph …)`, `(pass :name <name>`, `:code`, the auto-generated uniform row “Code names ``pngine``” at binding 0, and the 16-byte `pngine-inputs` layout | `docs/sjon-reference.md`’s `(pass …)` sugar section and built-in-data table |
| `doc-program-validates` | The extracted program is valid SJON: exit 0, `status:"ok"`, zero diagnostics | The fence is a valid, complete document the compiler accepts |
| `doc-program-compiles` | The program compiles and writes an artifact | The fence is compilable |
| `payload-size` | The artifact is non-empty and the compiler’s reported byte count equals the bytes on disk | The compile report describes the payload it actually wrote |
| `validate-inspect-agree` | `inspect --json` has no errors/warnings and its `requirements` ids are exactly `validate --json`’s, in order | `validate` and `inspect` describe the same compiled program |
| `inspect-payload` | `input` is the temp program; `device:"wamr"`; positive integer `module.bytecode_size`; one WGSL entry; no executor; `pixelEvidence:false` | The pass sugar produces one shader module; inspect is analysis, not pixels |
| `wgsl-prelude` | `--extract-wgsl --json` returns one shader whose source has `PngineInputs` with `time/width/height/aspect`, `@group(0) @binding(0) var<uniform> pngine`, `@fragment fn fs(@builtin(position) pos: vec4f)`, and `pngine.time/width/height`; `source_length` matches | The prelude injects the `pngine` uniform at group 0 binding 0 when the pass body names it, and the built-in 16-byte record is `time,width,height,aspect` |
| `no-pixels` | Both JSON reports and the text report say `pixelEvidence:false`; text goes to stderr only | This host has no renderer; inspect must not claim pixels |

The positive run at the base tree:

```text
$ node scripts/agent-evals.mjs
agent-smoke-eval: package .../npm/pngine
agent-smoke-eval: cli     .../zig-out/bin/pngine
PASS staged-docs — npm/pngine/llms.txt + npm/pngine/docs/sjon-reference.md
PASS guide-minimal-pass — 8 lines from the guide's (pass …) sugar section
PASS reference-pass-sugar — pass-graph/pass/:code + pngine uniform at binding 0 + 16-byte inputs
PASS doc-program-validates — exit 0, status ok, 0 diagnostics
PASS doc-program-compiles — minimal_pass.pngb written
PASS payload-size — 1374 bytes, matches the compiler's own report
PASS validate-inspect-agree — 11 requirements agree
PASS inspect-payload — device wamr, bytecode 76 B, pixelEvidence false
PASS wgsl-prelude — 1 shader, PngineInputs/group 0 binding 0, @fragment fs, pngine.time/width/height
PASS no-pixels — both inspect forms say pixelEvidence:false; no render is claimed
agent-smoke-eval: 10 passed, 0 failed
```

## 4. Proof that the eval can fail (perturb, red, restore)

Two load-bearing claims in the **actual staged** docs were perturbed by hand, then
restored byte-identically. Logs:
`task-p16-t5-red-doc-program.log`, `task-p16-t5-red-reference.log`,
`task-p16-t5-restored-eval.log`.

### 4.1 Break the guide’s program

`npm/pngine/llms.txt`, inside the `(pass …)` sugar fence: change
`return vec4f(uv, 0.5 + 0.5 * sin(pngine.time), 1);` to `…, 1;` (unclosed call).
The fence is still selected, so this is a doc/compiler disagreement, not a missing
fixture:

```text
PASS guide-minimal-pass — 8 lines from the guide's (pass …) sugar section
FAIL doc-program-validates: validate exited 1

1 !== 0
FAIL doc-program-compiles: compile exited 3: WGSL error in shader module 'main__shader' at 11:55: expected ')'
…
agent-smoke-eval: 4 passed, 6 failed        [exit 1]
```

Restore proof:

```text
$ cmp npm/pngine/llms.txt /tmp/opencode/llms.txt.backup
llms.txt restored byte-identically
$ git diff --exit-code -- npm/pngine/llms.txt
git diff empty for llms.txt
$ node scripts/agent-evals.mjs
agent-smoke-eval: 10 passed, 0 failed        [exit 0]
```

### 4.2 Break the reference’s uniform rule

`npm/pngine/docs/sjon-reference.md`: change the auto-generated-resource row from
``Code names `pngine` `` to ``Code names `pngineClock` ``:

```text
FAIL reference-pass-sugar: the uniform-buffer rule names `pngine` at binding 0
agent-smoke-eval: 9 passed, 1 failed          [exit 1]
```

Restore proof: `cmp` byte-identical, `git diff --exit-code` empty, then the same
10/10 green run above.

### 4.3 The committed negative fixtures

`tests/npm/agent-smoke-eval.test.js` (4 tests) repeats this in CI on temporary
copies, never touching the staged docs:

```text
✔ passes against the staged package docs with every assertion named
✔ goes red when the guide's documented program stops compiling
✔ goes red when the reference's (pass …) uniform rule is broken
✔ goes red when a required staged document is missing
```

The missing-doc case fails `staged-docs` rather than silently falling back to the
repo docs or the network. There is no network code path in the eval.

## 5. Gates (all run on the committed tree, all exit 0)

| Gate | Command | Result |
| --- | --- | --- |
| Zig test | `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **exit 0** — `178/178 steps succeeded; 2641/2641 tests passed` |
| Standalone | `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **exit 0** — `106/106 steps succeeded; 1911/1911 tests passed` |
| npm | `ulimit -c 0; node --test tests/npm/*.test.js` | **exit 0** — `3173 tests, 3168 pass, 5 skipped, 0 fail` (308.3 s) |
| Types | `ulimit -c 0; npm run test:types` | **exit 0** — `snapshots: 11 families match`; `6 sidecars generated, 45 agreement cases, tsc clean, snapshots current` |
| Drift | `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | **exit 0** — `package-content: OK — 12 docs, 9 examples, 14 example files at 4.4.0`; `discoverability facts are current`; `0 of 1269 file(s) would change` |

Logs: `.agent/control/task-p16-t5-gate-{test,standalone,npm,types,drift}.log`.

The five npm skips are environmental, not content skips: one native test because this
build lacks `-Dgpu-native`, and four gpuweb conformance cases because
`../gpuweb/spec/index.bs` is absent. The new suites run inside both the npm gate and,
through `test`’s dependency on `drift`/`test-standalone`, the Zig gate’s drift step
(codemod sees `0 of 1269`).

## 6. Files changed in `9cc7384a`

```text
scripts/agent-evals.mjs
tests/npm/agent-smoke-eval.test.js
tests/npm/cli-output-snapshots.test.js
tests/npm/fixtures/cli-output/bad-import.wgsl
tests/npm/fixtures/cli-output/malformed-import.sjon.in
tests/npm/fixtures/cli-output/malformed-root.sjon.in
tests/npm/fixtures/cli-output/malformed.manifest.json
```

953 insertions, no tracked file changed. `.agent/` evidence is force-added in the
follow-up commit because the checkout’s `.git/info/exclude` ignores that directory.

## 7. Risks, findings and named remainder

- **Step 2’s literal docs/examples snapshots are not done, because the commands do
  not exist.** This is the conflict in §1, not an implementation choice hidden in a
  green report. The four files that would have to exist first are the plan’s product
  surface (`docs ls/cat/find/grep`, `examples search/show/cat/pull`), plus plan
  steps 4–5 for pull/security. This task did not create them: the brief restricts it
  to tests/fixtures/eval and says no CLI behaviour change.
- **One real doc/compiler disagreement was found but is not load-bearing for this
  eval.** `npm/pngine/docs/sjon-reference.md`’s illustrative `PngineInputs` struct
  (around the “In WGSL (shader developer chooses binding)” example) spells
  `canvasWidth` / `canvasHeight`; the built-in-data table in the same file and the
  compiler’s assembled struct use `width` / `height`. The eval depends on the table
  (`time(f32), width(f32), height(f32), aspect(f32)`) and the assembled output, so it
  is green; an agent that copies the illustrative struct literally would get an
  unresolved `pngine.canvasWidth`. Fixing it is a docs/manifest regeneration change,
  not a test-only change, so it is reported for a follow-up rather than edited here.
- **`inspect --extract-wgsl --json` extracted WGSL from the perturbed program even
  though `validate`/`compile` rejected it** (the extract run reported `status:"ok"`).
  The eval still exits 1 on that fixture because the named validate/compile
  assertions fail; but do not read `wgsl-prelude` alone as proof of validity. It
  proves the assembled source, not that the document passed validation.
- **No pixels are claimed or observed.** Every inspect form reports
  `pixelEvidence:false`; the text report labels itself `device: "mock"` and the JSON
  WAMR analysis reports `device:"wamr"`. The real-render half of plan 16’s eval suite
  remains blocked on a GPU, exactly as the plan’s own scope note says.
- **No packed install was run.** The eval reads the staged package directory and the
  repo-built `zig-out/bin/pngine`; it does not prove an npm tarball/optional-binary
  install. That is plan step 3, still open.
- **GitNexus coverage unavailable**, as stated at the top. No impact analysis was
  inferred from a graph; the change adds no production symbol, so the call-site risk
  is confined to the new test/script files.
