# VGPU-13 Task 3 — origin edges and semantic twins, without pixels

**Status: complete.** Steps 3 and 4 of plan 13 are pinned as tests, except the
pixel half. Origin assertions cover the first and last line of all five source
kinds; the semantic twin is compared through validation, the MockGPU command
stream, the uniform/identity/layout tables, and the reflected public surface.
Hygiene is classified as core compiler behaviour, and no sugar-ledger row was
added. No pixel, real-GPU, struct, alias or production-compiler change was made.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
  `agent/pngine50`.
- Start head: `51c11054` (clean).
- Tests/fixtures/example/generated-artifact commit:
  **`ed02c0b7`** — `test(vgpu): pin origin edges and semantic twins (VGPU-13 3)`.
- Report/log/evidence commit: the commit containing this file.
- Brief: `.agent/control/task-p13-t3-origins.md`; ruling:
  `.agent/control/consult-shader-hygiene.md`.

GitNexus coverage was unavailable: this checkout has no `.gitnexus/` directory
and the session catalog exposed no repo/query/context/impact tools. All evidence
below is source, checked-in fixtures, CLI probes, the Node runtime/MockGPU
harness and the Zig gates. No missing graph edge was treated as evidence.

## 1. Origin edge table (TDD step 4)

The ten fixtures are the T1 baseline fixtures under
`tests/fixtures/vgpu-wgsl-hygiene/{origins,packages}/`. Each has a padding
fragment before the broken text, so an assembled line can never equal the
authored one by accident. The tests assert:

- the exact author-facing message and structured entry;
- the diagnostic line equals the line of `missing` in the **authored** text;
- `assembled line − named line === pad` (0 for root text, 2 for every
  fragment/import/package case), so an off-by-one at a fragment boundary fails;
- the same message, same line, exit 3 and **no artifact** under `--minify`
  (validation runs before minification).

All diagnostics name column 11 (end column 18). A `(wgsl :file …)` or package
error is `unlocated` in JSON and names `path:line:col` in the message; its hole
warning in the same envelope carries `file`, `line` and `column`.

| Source kind | Error at line 1 | Error at final line | File and line the diagnostic names | Exact? |
| --- | --- | --- | --- | --- |
| `.sjon` root `(shader-module :code …)` | `sjon_root_first.sjon` → `shader module 'm' at 1:11` (document line 4) | `sjon_root_last.sjon` → `shader module 'm' at 3:11` (document line 6) | headline `origins/sjon_root_*.sjon`; WGSL/root line 1 and 3; assembled lines 1 and 3 | **line exact to the root text**; the `.sjon` document line is not reported, only the shader-relative one |
| inline `(wgsl :code …)` fragment | `inline_fragment_first.sjon` → `fragment 'a' at 1:11` | `inline_fragment_last.sjon` → `fragment 'a' at 3:11` | headline `origins/inline_fragment_*.sjon`; fragment-local line 1 and 3; assembled lines 3 and 5 | **exact**; translation is the 2-line pad |
| `(wgsl :file …)` fragment | `file_fragment_first.sjon` → `'./lib/first.wgsl' at 1:11` | `file_fragment_last.sjon` → `'./lib/last.wgsl' at 2:11` | `./lib/first.wgsl`:1 / `./lib/last.wgsl`:2; assembled lines 3 and 4 | **exact file and line**; JSON error entry drops the location (warning keeps it) |
| installed package fragment | `package_origin_first.sjon` → `'node_modules/@example/broken/wgsl/first.wgsl' at 1:11` | `package_origin_last.sjon` → `'node_modules/@example/broken/wgsl/last.wgsl' at 2:11` | the package-relative file and line 1/2; assembled lines 3 and 4 | **exact file and line**; JSON error entry is `unlocated` (warning keeps file/line) |
| `(import :file …)` document | `import_first.sjon` → `fragment 'a' at 1:11` | `import_last.sjon` → `fragment 'a' at 3:11` | headline names the **importer** `origins/import_*.sjon`; the authored text is `origins/imported_*.sjon` (fragment-local line 1/3; document line 6/8); assembled lines 3 and 5 | **line exact fragment-local; file NOT exact** — the importer is named, not the imported document |

The import case is the one measured gap: the test asserts the observed importer
name and explicitly records `fileExact: false`. The fragment-local line
translation is still exact. Fixing the path belongs to the plan's source-map
slice, not to turning a baseline into a test.

### Mangled-name legibility decision

**Decision: the author sees the mangled name (`hash_a`), and that is legible
enough; it is not rewritten back to `hash`.** Reasons:

- The generated name is `<authored>_<fragment>` (`hash_a`, `transform_b`),
  deterministic and never a hash; the suffix names the fragment that authored
  the declaration, and the diagnostic already names `fragment 'a'`.
- The exact spelling is what `inspect --extract-wgsl` shows, so the author can
  find `fn hash_a(` and the failing `hash_a()` in the text that ships. Rewriting
  validation messages back to `hash` would make the message disagree with that
  artifact and would hide which of two colliding declarations was meant.
- If a candidate was reserved and got `_2`, the suffix chain is still visible in
  the same extracted text. (Under `--minify`, wgslender's later whole-module
  rename may shorten it; the legibility claim is for the plain view and
  pre-minification diagnostics.)

Fixture: `tests/fixtures/vgpu-wgsl-hygiene/cases/private_diagnostic.sjon`.
Exact message:
`WGSL error in fragment 'a' at 6:10 (assembled into shader module 'm'): 'hash_a' expects 1 arguments, got 0`.
The test asserts the message, that `hash_a` is found in `--extract-wgsl`, that
the suffix is the fragment alias, and that the unrelated `hash_b` is not named.

## 2. Semantic twin (TDD step 3, minus pixels)

`cases/hygiene_boundary.sjon` (two private `hash`/`transform` declarations that
hygiene renames) vs `cases/hygiene_boundary_twin.sjon` (the same bodies and
public surface with hand-written unique names).

| Comparison | Result |
| --- | --- |
| Validation and warnings | both `status: ok`; identical `diagnostics`/`unlocated` (none), identical `requirements`, identical `uniformIdentity` (`uniforms:resolution`, `uniforms:time`) |
| Command stream (CLI) | `inspect --json` `initialization` (4 commands: shader, buffer, pipeline, bind group) and `first_frame` (6 commands: begin pass, pipeline, bind group, draw, end, submit) are deep-equal |
| Command stream (MockGPU) | real embedded executor + recording mock after init and one frame: every recorded GPU call line is identical (13 non-shader lines: the `createShaderModule` call plus buffer/pipeline/bind-group/encoder/pass/draw/submit lines). The only differing bytes are the 23 verbatim WGSL body lines (`hash_a`/`hash_b` vs `hashA`/`hashB`), which is the transform itself; no boot errors in either |
| Uniform table | identical field map (`time@0 size 4`, `resolution@8 size 8`), buffer/texture/duplicate/string tables |
| Identity table | identical row names, bare paths, and full row facts (buffer/path/module/group/binding/offset/size/slice/layout signature/lowerer) |
| Layout table | identical parsed block: state, length, types, members, leaves, bindings, names; 1 binding, 2 leaves; non-empty guard |
| Behaviour / types | identical entry points `vs` (vertex) and `fs` (fragment), binding `Inputs` @group(0) binding(0) uniform, module counts, and byte-identical generated `types` text (`resolution: [number, number]`, `time: number`) |
| `setUniform` behaviour | the same `time` and `resolution` writes reach the same buffer id, offset and bytes in both payloads |
| Pixels | **none claimed**: `device: "mock"`, `pixelEvidence: false`; no GPU submission, no readback |

The twin uses distinct names while the mangled document uses colliding private
ones. The comparison is semantic and never predicts a generated name except to
prove the generated spelling is in the extracted text.

## 3. Classification: core compiler behaviour, not a form

Hygiene is a compiler pass over plain WGSL, not a form, key or lowering hook. It
therefore has **no sugar-ledger row**; `check-sugar-ledger` still reports
`10 sugar form(s), 36 key(s), 25 with a hand-written twin and 11 still on the
ledger`.

The explicit gate is `tests/zig/sjon_core.zig`'s
`shader hygiene is core compiler behaviour, not a lowering hook`. It uses the
same `verdictOf` as the corpus sweep on the new `examples/wgsl_hygiene.sjon`:
(1) the source really carries two `fn hash(` declarations and no `:lowering`;
(2) the empty-registry compile succeeds; (3) its payload is byte-identical to
the ordinary compile (`.core`); and (4) the payload contains `fn hash_a(` and
`fn hash_b(`, so hygiene really ran. A hook wearing hygiene's spelling would
reject the empty run with `lowering_hook_missing` and classify `.sugar`.

`zig build test-core` (inside `test-standalone`) reports
**`test-core: 176 core / 52 sugar across 228 fixtures`** — one new core
document, sugar count unchanged. The plan-08 prose counts were updated from
175/227 to 176/228, and the corpus measurements listed in §6 were regenerated.

## 4. Fail probes (tests bite)

Mutants were applied then reverted before the gates; the captured output is
`.agent/control/task-p13-t3-fail-probes.log`.

1. One blank line added to `inline_fragment_first`'s pad: the exact-translation
   assertion failed `assembled 4 !== 3`.
2. Twin `Uniforms` field order swapped: the table test failed on offsets; the
   command stream still matched.
3. Twin `:vertex-count 3 → 4`: the MockGPU test failed on
   `pass#0.draw(3…)` vs `draw(4…)`; tables still matched.
4. `examples/wgsl_hygiene.sjon` replaced with the sugar `mip_chain` source: the
   named core test failed its source guard, and the corpus counted
   `175 core / 53 sugar` — the classification gate distinguishes the two.

## 5. Gates

All run in the foreground from the worktree, with `ulimit -c 0`,
`--cache-dir /var/tmp/zigcache-pngine`, and no detaching or GPU.

| Gate | Command | Exit | Evidence |
| --- | --- | --- | --- |
| full Zig | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `174/174 steps`, `2641/2641 tests`; `.agent/control/task-p13-t3-gate-test.log` |
| standalone | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `106/106 steps`, `1911/1911 tests`; includes `test-core: 176 core / 52 sugar across 228 fixtures`; `.agent/control/task-p13-t3-gate-standalone.log` |
| npm | `node --test tests/npm/*.test.js` | **0** | 3001 tests, 2996 pass, 0 fail, 5 skipped (includes the 15 new origin/twin cases); `.agent/control/task-p13-t3-gate-npm.log` |
| types | `npm run test:types` | **0** | 11 snapshot families, 6 sidecars, 45 agreement cases, tsc clean; `.agent/control/task-p13-t3-gate-types.log` |
| drift | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | hygiene, compile-inference and WGSL-package measurements current; sugar ledger unchanged; `.agent/control/task-p13-t3-gate-drift.log` |
| golden (extra) | `zig build test-sjon-golden --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `7/7 steps`, `20/20 tests`; new `wgsl_hygiene.trace`; `.agent/control/task-p13-t3-gate-sjon-golden.log` |

## 6. Changed files

Tests/fixtures/example and generated artifacts (commit `ed02c0b7`):

- `tests/npm/wgsl-hygiene-origins.test.js` (new): ten first/last edge cases,
  exact authored-line and assembled-translation assertions, `--minify` parity,
  import-path gap pin, and the mangled-name legibility case.
- `tests/npm/wgsl-hygiene-twin.test.js` (new): validation/warnings, CLI and
  MockGPU command streams, uniform/identity/layout tables, `types` text,
  reflected entry points/bindings and `setUniform` routing.
- `tests/fixtures/vgpu-wgsl-hygiene/cases/private_diagnostic.sjon` (new): the
  post-hygiene error that names `hash_a`.
- `examples/wgsl_hygiene.sjon` (new): the core composition example.
- `tests/zig/golden/wgsl_hygiene.trace` (new, `gen-goldens -- --regen`).
- `tests/zig/sjon_core.zig`: the named core-classification test.
- `tests/fixtures/vgpu-compile-inference-v1.json`,
  `tests/fixtures/vgpu-wgsl-packages-v1.json`,
  `docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md`: regenerated to 228
  valid documents / 590 total.
- `docs/plans/vgpu/08-compile-time-resource-inference.md`: test-core counts
  176 core / 52 sugar across 228 fixtures.

Report/evidence commit:

- `.agent/control/task-p13-t3-report.md`, the six gate logs above, and
  `.agent/control/task-p13-t3-fail-probes.log`.

## 7. Risks and remainder

- **Import origin is still wrong at the file level.** An `(import :file …)`
  document with an inline fragment reports the importing document and the
  fragment-local line. The line translation is exact; the file is not. The test
  pins this as measured, and the fix remains the plan's source-map/source-kind
  work.
- **File/package errors remain `unlocated` in JSON.** The human message and the
  hole warning carry the path/line; the error entry does not. Not changed here.
- **The command-stream comparison excludes the verbatim WGSL source lines**
  inside `createShaderModule`, because the private names necessarily differ.
  Every call and every non-shader argument is compared exactly; the two shader
  modules are separately validated and their public reflection compared. This is
  command/table evidence, not numerical execution.
- **No pixel or real-GPU claim.** MockGPU records commands only
  (`device: "mock"`, `pixelEvidence: false`). The plan's execution/pixel gates,
  the two-stage material/shadow case and real behavior remain open.
- Structs, aliases, module-scope `var`s, overrides and all other declaration
  classes remain untouched; this task added tests/evidence only, with no
  production compiler change.
- GitNexus graph coverage was unavailable in this session; the graph limitation
  is reported rather than inferred around.

---

# VGPU-13 Task 4 — the three origin gaps

**Status: complete.** The three attribution gaps the T3 edge table exposed are
closed for errors: an imported document's inline text names the imported
document, inline SJON text names its exact document line, and a file/package
error keeps its `file`/`line`/`column` in the JSON entry. No diagnostic was
added, removed or reworded beyond its location. The mangled-name decision is
unchanged: the author still sees `hash_a`, now with the document line beside
the shader-relative one. No pixel, real-GPU, wire, schema or production-size
change.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`, branch
  `agent/pngine50`.
- Start head: `742f1af3` (clean).
- Code/tests/measurement commit: **`469fc28f`** —
  `fix(sjon): name the authored origin in shader diagnostics (VGPU-13 4)`.
- Report/evidence commit: the commit containing this section.
- Brief: `.agent/control/task-p13-t4-origin-gaps.md`.

GitNexus coverage remains unavailable in this checkout: there is no
`.gitnexus/` directory and the session catalog exposes no repository graph
tool (only unrelated MCP servers), so no graph claim is made. The evidence
below is source, checked-in fixtures, CLI probes and the Zig/Node gates.

## 1. The three gaps, red then green

### G1 — an imported document's error named the importer

Before: `import_first.sjon` / `import_last.sjon` reported
`WGSL error in fragment 'a' at 1:11 (assembled into shader module 'm')` and a
JSON entry with no `file`. The imported document was never named.

Red (`task-p13-t4-red-g1.log`, before implementation):

```
AssertionError: the headline carries the exact message:
origins/import_first.sjon: WGSL error in fragment 'a' at 1:11
(assembled into shader module 'm'): use of undeclared identifier 'missing'
```

Mutant (`task-p13-t4-mutant-g1.log`, `doc_file` forced empty after the fix):
the same assertion failed, so the test bites this branch specifically.
Green (`task-p13-t4-green-g1.log`, 2/2 pass): the diagnostic now reads

```
WGSL error in 'imported_first.sjon' at 6:34
(fragment 'a' at 1:11; assembled into shader module 'm'):
use of undeclared identifier 'missing'
```

and the entry is `diagnostics`, shader `a`, `file: "imported_first.sjon"`,
`line: 6`, `column: 34`, `endLine: 6`, `endColumn: 41`. The importer is not
mentioned; the brief said that was optional context, never the location.

### G2 — the `.sjon` root's own line was not reported

Before: `sjon_root_last.sjon` said `shader module 'm' at 3:11` and never the
document line (6) the form's text occupies.

Red (`task-p13-t4-red-g2.log`):

```
AssertionError: the headline carries the exact message:
origins/sjon_root_last.sjon: WGSL error in shader module 'm' at 3:11:
use of undeclared identifier 'missing'
```

Mutant (`task-p13-t4-mutant-g2.log`, document-line clause removed from the root
format): the same assertion failed. Green (`task-p13-t4-green-g2.log`, 2/2):
the message is now

```
WGSL error in shader module 'm' at 3:11 (document line 6):
use of undeclared identifier 'missing'
```

The structured entry keeps the shader-relative `line: 3`, `column: 11` and the
`shader: "m"` tag (the R8 editor mapping); the exact document line is in the
same `message` the human sees. Inline `(wgsl :code …)` fragments get the same
treatment: `(document line 7; assembled into shader module 'm')` and
`(document line 9; …)`.

### G3 — the JSON channel dropped the location

Before: file and package errors were in `unlocated` with no `line`/`column`;
only their hole warnings were located.

Red (`task-p13-t4-red-g3.log`, all four file/package cases):

```
AssertionError: the error is a structured diagnostic
```

Mutant (`task-p13-t4-mutant-g3.log`, location forced back to `null`): the same
four failures. Green (`task-p13-t4-green-g3.log`, 4/4): each error is now in
`diagnostics` with the identical `file`/`line`/`column` its human message
carries:

| Fixture | Human and JSON location |
| --- | --- |
| `file_fragment_first.sjon` | `./lib/first.wgsl`, line 1, column 11 |
| `file_fragment_last.sjon` | `./lib/last.wgsl`, line 2, column 11 |
| `package_origin_first.sjon` | `node_modules/@example/broken/wgsl/first.wgsl`, line 1, column 11 |
| `package_origin_last.sjon` | `node_modules/@example/broken/wgsl/last.wgsl`, line 2, column 11 |

The package path is package-relative, as the human message already spelled it;
the entry adds the structured half without inventing a package identity field.

## 2. Corrected edge table, both channels

`task-p13-t4-human-edges.log` is the raw probe; the npm test asserts the same
rows. "Document" is the file the headline already names; an entry without a
`file` key is relative to it.

| Source kind | Error at first line | Error at last line | Human + JSON message names | Structured entry |
| --- | --- | --- | --- | --- |
| `.sjon` root `(shader-module :code …)` | `sjon_root_first.sjon` → `shader module 'm' at 1:11 (document line 4)` | `sjon_root_last.sjon` → `shader module 'm' at 3:11 (document line 6)` | document (headline), shader line 1/3, document line 4/6 | `diagnostics`, shader `m`, line 1/3, col 11, no `file` |
| inline `(wgsl :code …)` fragment | `inline_fragment_first.sjon` → `fragment 'a' at 1:11 (document line 7; assembled into shader module 'm')` | `inline_fragment_last.sjon` → `fragment 'a' at 3:11 (document line 9; …)` | document (headline), fragment line 1/3, document line 7/9 | `diagnostics`, shader `a`, line 1/3, col 11, no `file` |
| `(wgsl :file …)` fragment | `file_fragment_first.sjon` → `'./lib/first.wgsl' at 1:11` | `file_fragment_last.sjon` → `'./lib/last.wgsl' at 2:11` | exact file, file line 1/2, col 11 | `diagnostics`, shader `a`, `file` `./lib/first.wgsl` / `./lib/last.wgsl`, line 1/2, col 11 |
| installed package fragment | `package_origin_first.sjon` → `'node_modules/@example/broken/wgsl/first.wgsl' at 1:11` | `package_origin_last.sjon` → `'…/last.wgsl' at 2:11` | exact package-relative file, file line 1/2, col 11 | same `file`, line 1/2, col 11 |
| `(import :file …)` document | `import_first.sjon` → `'imported_first.sjon' at 6:34 (fragment 'a' at 1:11; assembled into …)` | `import_last.sjon` → `'imported_last.sjon' at 8:11 (fragment 'a' at 3:11; …)` | **imported** document and its line/column 6:34 / 8:11; fragment-local line as context | `diagnostics`, shader `a`, `file` `imported_first.sjon` / `imported_last.sjon`, line 6/8, column 34/11 |

The assembled-line translation is still asserted exact (`assembled − named` is
0 for the root and 2 for every fragment/import/package case), and
`compile --minify` still refuses before writing an artifact with the same new
message. The mangled-name case now asserts

```
WGSL error in fragment 'a' at 6:10 (document line 10; assembled into shader
module 'm'): 'hash_a' expects 1 arguments, got 0
```

so the generated name and its provenance are unchanged.

## 3. Implementation

- `src/dsl_sjon/fragments.zig`: `Origin` gained `inline_code_at`
  (`name`, `file`, 1-based `line`/`col` of its first line) plus
  `hasDocumentPos`, `docFile`, `docLine` and `docColumn`. The old
  `inline_code` variant remains the fallback for synthetic/escaped text.
- `src/dsl_sjon/Emitter.zig`: `inlineOrigin` resolves a `:code` node's body
  offset (raw `"""…"""`, or an unescaped quoted string) through
  `localiseSpan`, so a composed/imported document gets its own path and line;
  `stringBodyStart` refuses offsets it cannot count. `emitShaderModule` and
  `collectFragmentForm` use it. `self.assembling` now includes an inline root
  with a known position, so the no-imports fast path is mapped too (still no
  allocation; every pre-existing payload byte is unchanged).
- `reportAssembledError` has three attribution branches: file/package (located
  entry with `file`), imported inline (file + document line/column entry, local
  line as context), and local inline (message gains the document line; entry
  keeps the R8 shader-relative squiggle). Synthetic forms keep the old message.
- `src/dsl_sjon/diag.zig`: the `Located.file` comment now reflects that an
  error keeps the location too, not only an advisory.
- `scripts/measure-wgsl-hygiene.mjs` and the generated artifacts
  (`tests/fixtures/vgpu-wgsl-hygiene-v1.json`, plan 13's measurement section)
  were updated for the new exact messages and JSON entries.
  `measure-wgsl-packages` and `measure-compile-inference` were regenerated for
  the shifted source line references.

No diagnostic was added or removed. The only behaviour change is where an
existing error says it happened.

## 4. Tests

- `tests/npm/wgsl-hygiene-origins.test.js`: 11 cases. Ten first/last edge cases
  assert the exact human line, the exact JSON `message`, the structured entry
  (`diagnostics` vs `unlocated`, `shader`, `file`, `line`, `column`), the exact
  document line/column from the fixture text, the authored line and the exact
  assembled translation, `--minify` parity and no artifact. The eleventh keeps
  the mangled-name legibility assertion and adds document line 10.
- The measurement script's ten origin rows are asserted against the same
  fixtures by `measure-wgsl-hygiene.mjs --check`; drift is green.
- Red runs were recorded before the implementation for all three gaps; each
  fix was also fail-probed by a targeted mutant afterwards (logs above).

## 5. Gates

All run from the worktree, foreground, `ulimit -c 0`, cache
`/var/tmp/zigcache-pngine`, no detaching.

| Gate | Exit | Evidence |
| --- | --- | --- |
| `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `174/174 steps`, `2641/2641 tests`; `task-p13-t4-gate-test.log` |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `106/106 steps`, `1911/1911 tests`; `test-core: 176 core / 52 sugar across 228 fixtures`; `task-p13-t4-gate-standalone.log` |
| `node --test tests/npm/*.test.js` | **0** | 3001 tests, 2996 pass, 0 fail, 5 skipped; `task-p13-t4-gate-npm.log` |
| `npm run test:types` | **0** | 11 snapshot families, 6 sidecars, 45 agreement cases, tsc clean; `task-p13-t4-gate-types.log` |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | three measurements current, `0 of 1225 file(s) would change`; `task-p13-t4-gate-drift.log` |
| `zig build test-sjon-golden --summary all --cache-dir /var/tmp/zigcache-pngine` (extra) | **0** | `7/7 steps`, `20/20 tests`; nothing under `examples/**` changed; `task-p13-t4-gate-sjon-golden.log` |

## 6. Changed files

Code/tests/measurement commit `469fc28f`:

- `src/dsl_sjon/Emitter.zig`, `src/dsl_sjon/fragments.zig`,
  `src/dsl_sjon/diag.zig`.
- `tests/npm/wgsl-hygiene-origins.test.js`.
- `scripts/measure-wgsl-hygiene.mjs`.
- `tests/fixtures/vgpu-wgsl-hygiene-v1.json`,
  `tests/fixtures/vgpu-wgsl-packages-v1.json`,
  `tests/fixtures/vgpu-compile-inference-v1.json`.
- `docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md`,
  `docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md` (generated
  measurement sections).

Report/evidence commit: this section plus `task-p13-t4-red-g{1,2,3}.log`,
`task-p13-t4-green-g{1,2,3}.log`, `task-p13-t4-mutant-g{1,2,3}.log`,
`task-p13-t4-origins-green.log`, `task-p13-t4-human-edges.log` and the six
`task-p13-t4-gate-*.log` files.

## 7. Risks and remainder

- Local inline errors keep the shader-relative `line`/`column` in the structured
  entry (that is the R8 editor squiggle); the exact document line is carried in
  the same `message` the human and JSON channels share. A consumer that reads
  only `diagnostics` without the message still gets the squiggle but not the
  document line; adding a separate field would be a new envelope shape and was
  not part of this slice.
- Advisories inside an imported document's inline text still carry their
  fragment-local position without the imported path in the entry. The brief's
  G1/G3 are about errors; warning attribution was left as measured.
- `inlineOrigin` maps raw `"""…"""` and unescaped quoted strings only. A code
  string with escapes falls back to the old shader-relative message rather than
  guessing at a source line; no current fixture uses one.
- No pixel or real-GPU claim. This slice changes diagnostic strings and their
  structured entries only; the payload bytes of every compiling document are
  unchanged.
- GitNexus graph coverage was unavailable; no graph evidence is claimed.
