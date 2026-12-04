# VGPU-13 Task 1 — the current failure, exactly as an author meets it

**Status: complete (reproduction and measurement only).** No hygiene, rename,
source-map, schema or wire change landed. The fixtures, the generated artifact
and plan 13's measurement record are the red baseline for the fix.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Base/head at start: `7dc50c92` (clean).
- Commit: **`c3287c99`** — `feat(vgpu): measure the current shader-hygiene failure (VGPU-13 1)`.
- Report: this file.
- Fixtures: `tests/fixtures/vgpu-wgsl-hygiene/`.
- Artifact: `tests/fixtures/vgpu-wgsl-hygiene-v1.json`.
- Plan record: `docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md`,
  generated section between the `VGPU-13 TASK 1 MEASUREMENT` markers.
- Generator: `scripts/measure-wgsl-hygiene.mjs` (`--write` / `--check` / `--print`),
  wired into `zig build drift` as `drift_hygiene_measurement`.

The measurement runs the checked-in fixtures through the freshly built CLI:
`validate --json` (and the human stderr line) for every refusal, `compile`
plain/`--minify`/`--no-validate` plus `inspect --extract-wgsl --json` for the
assembled and minified text, and `types` for the uniform surface. Package
fixtures are copied to a temporary `node_modules` layout; recorded paths are
install-relative, never absolute.

## 1. Collision matrix

Every cell quotes the exact `message` from `validate --json`; the artifact also
stores the exact author-facing stderr line (`<fixture>: <message>`).
`—` would mean untested; no cell is untested.

| Declaration kind | Same name, different body | Same name, identical body | Different names |
| --- | --- | --- | --- |
| function `hash` | `WGSL error in fragment 'b' at 2:4 (assembled into shader module 'm'): redeclaration of 'hash'` | same error | **ok** |
| value `transform` as `const` | `WGSL error in fragment 'b' at 2:7 (assembled into shader module 'm'): redeclaration of 'transform'` | same error | **ok** |
| struct `Shadow` | `WGSL error in fragment 'b' at 2:8 (assembled into shader module 'm'): redeclaration of 'Shadow'` | same error | **ok** |
| override `transform` | `WGSL error in fragment 'b' at 2:10 (assembled into shader module 'm'): redeclaration of 'transform'` | same error | **ok** |
| resource variable `settings` (`@group`/`@binding`) | `WGSL error in fragment 'b' at 2:36 (assembled into shader module 'm'): redeclaration of 'settings'` (different slots) | `... at 2:36 ...: @group(0) @binding(0) is already used by 'settings'` (same slot) | **ok** (distinct slots, bound) |
| root declaration vs fragment (`root_vs_frag`) | `WGSL error in shader module 'm' at 2:4 (assembled into shader module 'm'): redeclaration of 'hash'` | — | — |
| two packages, `hash` | `WGSL error in 'node_modules/@example/b/wgsl/main.wgsl' at 1:4 (assembled into shader module 'm'): redeclaration of 'hash'` | `... 'node_modules/@example/d/wgsl/main.wgsl' at 1:4 ... redeclaration of 'hash'` | **ok** |

- **Which definition is blamed.** Assembly order decides: the diagnostic always
  blames the **second** definition (`fragment 'b'`; the root in
  `root_vs_frag`; the second package's file in the package case) and never
  mentions the first.
- **Is it the one the author edited?** The compiler cannot know. Add `b` last
  and it blames the new fragment; edit `a` while `b` already exists and it still
  blames the untouched `b`. With packages both files are outside the consumer's
  authorship entirely.
- **Identical body.** Still an error for functions, consts, overrides and
  structs; the identical resource case reports the shared binding slot first.
  Two independently authored fragments that happen to carry the same text are
  still two declarations with two identities. Deduplicating them would require
  proving semantic identity beyond text equality and would silently couple two
  independent packages. Include-once belongs to a repeated import of the same
  fragment instance, not to coincidental equality. The correct outcome is to
  rename per instance, or, where privacy cannot be proven, to refuse with both
  origins — not to dedupe by text.
- **Control.** `cases/different_names.sjon` declares every kind under a unique
  name in one valid program (`status: ok`, exit 0), and
  `packages/package_diff.sjon` does the same for two installed packages. The
  problem is specifically two distinct instances declaring one name.

Fixture map: `fn_same`, `fn_identical`, `struct_same`, `struct_identical`,
`const_same`, `const_identical`, `override_same`, `override_identical`,
`resource_same`, `resource_identical`, `root_vs_frag`, `different_names` under
`tests/fixtures/vgpu-wgsl-hygiene/cases/`.

## 2. Package-to-package (plan 11's resolver is real)

Two installed packages, each exporting a private `hash` helper:

```sjon
(wgsl :name a :package "@example/a")
(wgsl :name b :package "@example/b")
(shader-module :name m :imports [a b] :code """… hash(1.0) …""")
```

Observed:

```
package_same.sjon: WGSL error in 'node_modules/@example/b/wgsl/main.wgsl' at 1:4
  (assembled into shader module 'm'): redeclaration of 'hash'
```

The identical body (`@example/d`, same text as `@example/a`) fails the same way
and blames `node_modules/@example/d/wgsl/main.wgsl`. The valid control
(`@example/a` + `@example/c`) compiles and its report carries
`@example/a@1.0.0` and `@example/c@1.0.0` with `sha256-…` integrity in
`packages` / `dependencies`.

The refusal carries **no package identity**: one `unlocated` error naming only
the install-relative file path. That is the sharpest form of the composition
problem: a package author cannot know a consumer's other packages, and the
consumer cannot edit either package's private helper. Slice 3 is therefore where
the collision is unavoidable, not a later nicety.

## 3. Rename boundary, measured

`--minify` is wgslender's existing whole-module rename. It is an existence proof
that renaming and reflection can work together; it is **not** the hygiene
implementation, and it is not per-fragment.

| Name class | Today under `--minify` | Hygiene may rename? | Evidence |
| --- | --- | --- | --- |
| Entry points | preserved: `vsMain`, `fsMain` | **never** | `inspect` still reports both after minification; fragments cannot declare entry points at all (R4) |
| `@group`/`@binding` variables | preserved: `inputs` | **never** | binding type `Inputs` still resolves; `gpu.js` binds by the variable name; `mangle_external_bindings` stays false |
| Uniform struct member names | preserved: `time`, `resolution` | **never** | `validate --json` identity rows are `uniforms:resolution`, `uniforms:time`; `types` emits the same fields from the minified artifact |
| Uniform struct type names | preserved: `Inputs` | **not by hygiene** (Slice 2 must prove reflection/layout) | `preserve_uniform_struct_types`; type is readable in `--extract-wgsl` and resolves in binding reflection |
| Overrides | preserved: `gain` | **never** | `override gain:f32=.5` survives minification; an override is externally settable |
| Private functions / consts / structs | renamed: `hash` → `a`, `transform` → `b` | **yes, only when scope analysis proves privacy to one fragment instance** | minified source still validates and reflects |
| `:requires` hole names | **renamed today**: `tint` → `a`, `shade` → `b` | **never** | `cases/hole.sjon` compiled `--minify`; the hole is a cross-fragment contract, and a fragment's own scope analysis cannot prove the root's supplier private |

Measured minified boundary text:

```wgsl
struct Inputs{time:f32,resolution:vec2f}const b:f32=2.;override gain:f32=.5;@group(0) @binding(0) var<uniform> inputs:Inputs;@fragment fn fsMain()->@location(0) vec4f{return vec4f(a(inputs.time)*b*gain,inputs.resolution,1.);}fn a(c:f32)->f32{return fract(sin(c)*43758.5453);}@vertex fn vsMain(@builtin(vertex_index) c:u32)->@builtin(position) vec4f{var d=array<vec2f,3>(vec2f(-1.,-1.),vec2f(3.,-1.),vec2f(-1.,3.));return vec4f(d[c],0.,1.);}
```

`inspect --extract-wgsl --json` still reports `vsMain`/`fsMain`, binding type
`Inputs`, and a source; there is **no** origin/source-map field. The minified
source shows the rename visibly with no path back to the authored declaration.
A hygiene rename would be visible in exactly the same place, which is why the
plan pairs hygiene with source evidence.

Boundary rule as measured: rename only declarations and references proven
private to one fragment instance. Never entry points, `@group`/`@binding`
variables, uniform struct member names (or struct type names until Slice 2),
overrides, or any name a `:requires` hole supplies. The minifier demonstrates
the first three can be pinned while private names change; it **renames the hole**,
which is precisely the case hygiene cannot copy.

## 4. Origin baseline (TDD step 4's first half)

Each source kind gets an error on the first and last line, with a padding
fragment ahead of the broken one so the assembled line differs. "Assembled" is
the line of the same `missing` token in the `--extract-wgsl` text after
`compile --no-validate`.

| Source kind | Error authored at | Diagnostic names | JSON location | Assembled line |
| --- | --- | --- | --- | --- |
| `.sjon` root `(shader-module :code …)`, first | shader line 1 (doc line 4) | shader module `m` at 1:11; no file (text prefix `origins/sjon_root_first.sjon`) | `diagnostics`, shader `m`, no `file` | 1 |
| same, last | shader line 3 (doc line 6) | shader module `m` at 3:11; no file (text prefix `origins/sjon_root_last.sjon`) | `diagnostics`, shader `m`, no `file` | 3 |
| `(wgsl :code …)` fragment, first | fragment line 1 (doc line 7) | fragment `a` at 1:11; no file | `diagnostics`, shader `a`, no `file` | 3 |
| same, last | fragment line 3 (doc line 9) | fragment `a` at 3:11; no file | `diagnostics`, shader `a`, no `file` | 5 |
| `(wgsl :file …)` fragment, first | `./lib/first.wgsl` line 1 (form at doc line 7) | file `./lib/first.wgsl` at 1:11 | `unlocated`, shader `a`, no `file` | 3 |
| same, last | `./lib/last.wgsl` line 2 (form at doc line 7) | file `./lib/last.wgsl` at 2:11 | `unlocated`, shader `a`, no `file` | 4 |
| `(import :file …)` document, first | imported doc line 6 (root import line 1) | fragment `a` at 1:11; no file | `diagnostics`, shader `a`, no `file` | 3 |
| same, last | imported doc line 8 (root import line 1) | fragment `a` at 3:11; no file | `diagnostics`, shader `a`, no `file` | 5 |
| package fragment, first | `node_modules/@example/broken/wgsl/first.wgsl` line 1 | file path at 1:11 | `unlocated`, shader `a`, no `file` | 3 |
| same, last | `.../last.wgsl` line 2 | file path at 2:11 | `unlocated`, shader `a`, no `file` | 4 |

What the baseline proves:

- Assembly-line mapping **already works** for inline and file fragments: the
  diagnostic says fragment line 1/3 while the assembled line is 3/5. That half
  of the plan's premise is already true.
- A `:file` fragment and a package fragment already name the **real file and
  line** in the human message, but the error is `unlocated` in JSON and a
  package path is install-relative with no package name/version. The structured
  half is missing.
- An inline root or fragment names a **shader-relative** line, never the `.sjon`
  document line; the text prefix names the root document, but JSON has no
  `file` key. This is the gap `ShaderOrigin.sourceKind: sjon` must fill.
- An `(import :file …)` document loses the imported path entirely: the
  diagnostic is tagged with the **importing** root file and the imported
  fragment's local line. This is the largest hole: wrong file and wrong
  coordinate system.
- Minification cannot move these errors: validation runs before
  `analyzeModule` minifies. `compile origins/inline_fragment_last.sjon
  --minify` still reports fragment line 3, exits 3, and writes no artifact.
- `inspect --extract-wgsl --json` top-level keys are `device`, `errors`,
  `first_frame`, `initialization`, `input`, `likely_causes`, `module`,
  `pixelEvidence`, `registryVersion`, `requirements`, `status`, `warnings`,
  `wgsl_shaders`; the shader entry has `bindings`, `entry_points`, `shader_id`,
  `source`, `source_length`. There is no origin/source-map field, and no mapping
  from a minified name back to the authored declaration.

Already handled correctly: different-name composition (both local and package
controls); assembly-line mapping for inline/file fragments; real file/line in
file and package human messages; R4's refusal of entry points inside a
fragment; and the binding-slot conflict diagnostic for a shared
`@group`/`@binding`.

## 5. Gates

All run on the exact committed tree, sequentially, with `ulimit -c 0` and
`--cache-dir /var/tmp/zigcache-pngine` where applicable.

| Gate | Command | Exit | Evidence |
| --- | --- | --- | --- |
| full Zig | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 472/472 in the main test run plus the standalone modules in its summary; no failures |
| standalone | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | every listed module passes; no failures |
| npm | `node --test tests/npm/*.test.js` | **0** | 2986 tests, 2981 pass, 0 fail, 5 skipped |
| types | `npm run test:types` | **0** | 11 snapshot families match; 6 sidecars; 45 agreement cases; tsc clean |
| drift | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | includes `VGPU-13 hygiene measurement is current`; every existing gate current |

`test-sjon-golden` was not run because nothing under `examples/**` moved
(`git diff --stat` is limited to `build.zig`, plan 13, the measurement script,
the artifact and `tests/fixtures/vgpu-wgsl-hygiene/`). No GPU/render/WebGPU
check applies: this task compiles and validates text only, submits no command
and reads no pixel.

## 6. Risks and limitations

- The record is pinned to the current wgslender/CLI messages; `zig build drift`
  intentionally fails when a message, fixture or origin line moves, so a future
  task must regenerate the artifact and plan 13 together.
- `:requires` hole names being renamed by `--minify` is recorded as measured
  behaviour, not treated as a bug in this task. The plan's boundary says hygiene
  must not copy it.
- Package paths in diagnostics are compile-root-relative
  (`node_modules/@example/b/...`). The artifact records them that way; no
  package name/version is present in the error text.
- GitNexus graph coverage was unavailable in this session (no GitNexus MCP
  resources exposed, no indexed-repo tools in the catalog); all evidence here is
  source/search plus CLI probes, and the graph limitation is reported rather
  than papered over.
