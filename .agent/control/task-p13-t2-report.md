# VGPU-13 Task 2 — the ruling's hybrid: mangle what is proven private, refuse the rest

**Status: complete.** The static private-function/`const` subset landed. Every
other collision the fixtures exercise now refuses at composition time with both
origins and the reason. No wire, schema, WGSL-syntax or runtime change was made.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Base/head at start: `e97f2d94` (clean).
- Code/metering commit: **`ea87f705`** — `feat(vgpu): compose proven-private fragment helpers (VGPU-13 2)`.
- Report/log commit: the commit that contains this file.
- Ruling: `.agent/control/consult-shader-hygiene.md`.

GitNexus coverage was unavailable: this checkout has no `.gitnexus/` directory
and the session catalog exposed no GitNexus repo/query/context/impact tools.
All evidence below is source, checked-in-fixture CLI probes, the Zig test suite
and generated drift artifacts. No missing graph edge was treated as evidence.

## 1. What the implementation is

`src/reflect/wgsl_part.zig` is the parsed-symbol seam. It parses **one part**
(a fragment instance's own text, or the root's) with wgslender and returns its
module-scope declarations (kind, entry-point/API-facing flags, `@group`/
`@binding` values, byte offsets), every resolved and unresolved identifier
reference (expression, type, array size, attribute argument, local initializer,
member base), and every identifier token for name reservation. Member names are
deliberately not references: hygiene never renames a struct member.

`src/dsl_sjon/hygiene.zig` is the policy. It groups module-scope declarations by
spelling and declaration identity, not text. A group is renamed only when every
declaration is a non-root function or module-scope `const`, no entry-point/
override/resource/alias/var/hole role participates, every reference in a
declaring part resolves to that part's declaration, no same-spelling reference
exists in any other part, and no declaring part imports another declaring part.
Everything else refuses before any edit is applied. A part with a real parse/
scope error (anything other than unresolved-hole `E0102`) is left to the
ordinary WGSL diagnostic; hygiene never hides a syntax error or a same-part
redeclaration.

The pass runs in `Emitter.assembleRoot` after the graph/hole/binding checks and
before feature collection, math-constant substitution, specialisation and
validation, exactly where the ruling places it. It walks the assembler's line
rows (the new `LineRow.hoisted` bit keeps the copied directive block out), so
edits index the exact assembled bytes wgslender would have seen. A renamed
result is validated as the final whole module before DCE; reflection is of that
same shipped text.

### Mangling rule and readability

- Eligible classes: non-entry function, module-scope `const`. Nothing else.
- Generated name: `<authored>_<fragment>` (sanitised to `[A-Za-z0-9_]`), then
  `_2`, `_3`, … if the candidate is reserved. Example: `hash_a`, `hash_b`,
  `transform_a`, `transform_b`. The suffix is a stable fragment identity, not a
  hash, so `--extract-wgsl` tells a reader which fragment authored the private
  declaration. A Unicode-authored name is sanitised to a legal ASCII identifier
  (e.g. `café` → `caf___a`) and its references follow.
- Reservation: every identifier token at every scope in every part (parameters,
  function-scope `let`/`var`, locals), every `:requires` spelling, `PI`/`TAU`/`E`,
  and wgslender's WGSL keyword/reserved-word check. This is why a pre-existing
  local named `transform_a` forces `transform_a_2` instead of capturing it.
- No blanket prefixing, no textual deduplication, no regex. A document with no
  collision is returned as the assembler's own slice, untouched (section 4).

## 2. Reclassified fixtures: ambiguous public references still refuse, with both origins

The committed collision fixtures' roots call the colliding spelling directly.
They are **ambiguous public-reference** cases, not two private helpers. The
composition diagnostic now names both declaration origins and the ambiguous
root use. Declarations are ordered by fragment identity, so swapping imports
does not move the message or pick the second definition. Exact `validate --json`
`message` values:

| Fixture | Exact message |
| --- | --- |
| `fn_same` / `fn_identical` | `fragment 'a' declares 'hash' at 2:4 and fragment 'b' declares 'hash' at 2:4; the shader module root uses 'hash' at 3:16, so the reference is ambiguous — it is a cross-fragment contract; give the public declaration a unique name` |
| `const_same` / `const_identical` | `fragment 'a' declares 'transform' at 2:7 and fragment 'b' declares 'transform' at 2:7; the shader module root uses 'transform' at 3:16, so the reference is ambiguous — it is a cross-fragment contract; give the public declaration a unique name` |
| `struct_same` / `struct_identical` | `fragment 'a' declares 'Shadow' at 2:8 and fragment 'b' declares 'Shadow' at 2:8; the shader module root uses 'Shadow' at 3:10, so the reference is ambiguous — struct declarations are not renamed by this slice; give the public declaration a unique name` |
| `resource_same` | `fragment 'a' declares 'settings' at 2:36 and fragment 'b' declares 'settings' at 2:36; the shader module root uses 'settings' at 3:16, so the reference is ambiguous — resource variables are never renamed; give the public declaration a unique name` |
| `resource_identical` | `@group(0) @binding(0) is already used by 'settings'; fragment 'a' declares 'settings' at 2:36 and fragment 'b' declares 'settings' at 2:36; the shader module root uses 'settings' at 3:16, so the reference is ambiguous — bind distinct resources to distinct slots, or move one resource to the root` |
| `root_vs_frag` | `fragment 'a' declares 'hash' at 2:4 and shader module 'm' declares 'hash' at 2:4 — root declarations are not renamed by this slice; give the public declaration a unique name` |

The same-slot resource case deliberately keeps the binding-specific class and
the slot facts (`@group(0) @binding(0) is already used by 'settings'`) rather
than turning into a generic name message, as the ruling requires. Overrides
(`override_same`/`_identical`) refuse with both origins and
`overrides are externally settable and are never renamed`.

## 3. Private path: RED before hygiene, GREEN after

Pre-hygiene RED (measured at `b7dee829`, Task 1, quoted exactly):
`WGSL error in fragment 'b' at 2:4 (assembled into shader module 'm'): redeclaration of 'hash'`
for the function shape and `... at 2:7 ...: redeclaration of 'transform'` for
the const shape. The private fixtures were added and watched RED in this task
(`.agent/control/task-p13-t2-red.log`) before the pass existed.

The new fixtures each give a fragment a private helper plus a unique public
wrapper; the root calls only the wrappers, never the helper spelling:

```sjon
(wgsl :name a :code """
fn hash(x: f32) -> f32 { return x * 2.0; }
fn aHash(x: f32) -> f32 { return hash(x); }
""")
(wgsl :name b :code """
fn hash(x: f32) -> f32 { return x + 1.0; }
fn bHash(x: f32) -> f32 { return hash(x); }
""")
(shader-module :name m :imports [a b] :code """
@fragment fn fs() -> @location(0) vec4f { return vec4f(aHash(1.0) + bHash(1.0)); }""")
```

GREEN `--extract-wgsl` (plain, unminified):

```wgsl
fn hash_a(x: f32) -> f32 {
  return x * 2.0;
}
fn aHash(x: f32) -> f32 {
  return hash_a(x);
}

fn hash_b(x: f32) -> f32 {
  return x + 1.0;
}
fn bHash(x: f32) -> f32 {
  return hash_b(x);
}

@fragment fn fs() -> @location(0) vec4f {
  return vec4f(aHash(1.0) + bHash(1.0));
}
```

`private_const.sjon` is the same shape with `const transform` and
`aValue`/`bValue`; the assembled text has `transform_a`/`transform_b` in both
the declarations and their initializer reads. `private_recursion.sjon` calls
each helper twice from its own fragment (two edits on one line) while a
same-named **local** in another function stays `let hash = 5.0; return hash;`.
A parser-level unit test separately proves a recursive self-reference resolves
to its own declaration; WGSL forbids recursive call graphs, so that case cannot
be an end-to-end shader.

## 4. Byte identity when no collision exists

The no-collision path allocates nothing and returns the assembler's own slice;
the CLI artifacts were compared before the change (`e97f2d94`, freshly built
binary) and after this implementation. **14/14 sampled documents: plain PNGB
bytes equal, and `inspect --extract-wgsl` source/bindings/entry points equal**
(the inspect JSON's only difference is its `input` path). Hash sample:

| Document | Plain PNGB SHA-256 (before = after) |
| --- | --- |
| `examples/boids.sjon` | `ad97a674da1318dafce7b61acce35804af07764535ca66e15f6622fcc11db2aa` |
| `examples/compute_subdivision.sjon` | `b0d5d9c84031fe7e5dd5d55014d0244213235da7fb905c8322ffb07d772c86f5` |
| `examples/cubemap.sjon` | `037a005b4acf488eb05970610951746e4a9fc6ee91492f0877c8b7ada484f754` |
| `examples/dragon.sjon` | `2eae5e5cf10b3e565139cdf385a15da2cd5500fd681424d6e253241f3833ff60` |
| `examples/normal_map.sjon` | `d6804da7aa5c87c8702433624cfcc430d546fa8c706fa034ce3ee359ebc4ea2f` |
| `examples/pass_acid_cubes.sjon` | `77559969a6f44fbfa7701d2a027d66012f5b6db8ce147225b9c8040150d2d07c` |
| `examples/pass_fbm_noise_fragments.sjon` | `f1e335e2de796cced4ac987afe65635099d7c235a6b84ab316a483254fb5f361` |
| `examples/reversed_z.sjon` | `f8db540012bebf5510099998540f93eced913130fd725e28475aec33fb23d74e` |
| `examples/rotating_cube.sjon` | `316150bc486e49c245a9efc87e0895090abe8f5764f1a290b94b411563c1b87c` |
| `examples/subdivision_bundles.sjon` | `3e410ac06f9f8b841cf750e0b60b721d027ad3cd86d2de3f317a3268ab005bc0` |
| `examples/teapot.sjon` | `967a9db67e3213c6727e6a1718682f1b57e40707e15bb87e92ec8820fc51d3a6` |
| `tests/fixtures/vgpu-wgsl-hygiene/cases/boundary.sjon` | `94b590b04cfc4e910ddcdcc640d40b859e49d4851c6ab36459f36843d7a824c8` |
| `different_names.sjon` | `ca102a7b5d9eeab6437e49014b3031573d41778ee8b3082e696f9727435c623d` |
| `hole.sjon` | `5763f2dbc8ef5787a7cdcfe9605ee91366da9a5b4d8b86a774bd57b8fd673c32` |

The generated measurement additionally pins the no-collision hashes of
`different_names`, `boundary`, `hole` and `hygiene_boundary_twin` and fails
`zig build drift` if any moves.

## 5. Invariant table

`cases/hygiene_boundary.sjon` exercises hygiene (colliding private `hash` and
`transform`) while carrying every name class pngine binds by. It is compared
with `cases/hygiene_boundary_twin.sjon`, its manually unique-named twin.

| Name class | Result | Evidence |
| --- | --- | --- |
| Entry points | unchanged | `inspect` reports `vs` (vertex) and `fs` (fragment) on both; R4 keeps entry points out of fragments entirely |
| `@group`/`@binding` variable | unchanged | binding `Inputs`, group 0, binding 0 on both; nothing in hygiene can rename a `variable` declaration |
| Uniform struct members | unchanged | identity rows `uniforms:resolution`, `uniforms:time` on both |
| Uniform struct type | unchanged | `types` Uniforms block members `resolution`, `time` on both; `Inputs` resolves in binding reflection |
| Override | unchanged | `gain` present in both plain sources; collision fixture refuses with the override reason |
| `:requires` hole | never renamed | `hole_name_collision` refuses with both origins and the contract reason; `cases/hole.sjon` still compiles |
| Layout / `types` | unchanged | `types --json` identityRows=2, buffers=1, uniforms=2 on both; full `Uniforms` block equal |
| Reflection | survives | binding/entry/identity/type surfaces above are reflected from the transformed text |
| Byte identity, no collision | unchanged | section 4 |

Fail-probe construction: the same boundary test would fail if the transform
touched any of these surfaces, and `private_shared_use` / `hole_name_collision`
would fail if the pass renamed an externally used or hole spelling.

## 6. Two-package pair

- `packages/package_private.sjon`: packages `@example/a` and `@example/b` each
  declare a private `hash`; the consumer uses neither. It compiles, and
  `--extract-wgsl` contains `fn hash_a` and `fn hash_b`.
- `packages/package_same.sjon`: the consumer calls `hash`; it refuses with both
  package identities and both paths:
  `pkg '@example/a' 1.0.0 (sha256-9fed…) declares 'hash' at 'node_modules/@example/a/wgsl/main.wgsl':1:4 and pkg '@example/b' 1.0.0 (sha256-2482…) declares 'hash' at 'node_modules/@example/b/wgsl/main.wgsl':1:4; the shader module root uses 'hash' at 3:16, so the reference is ambiguous — it is a cross-fragment contract; give the public declaration a unique name`
  (full hashes in the artifact/plan record).
- `packages/package_identical.sjon` refuses the same way for `@example/a` and
  `@example/d`; `package_diff.sjon` remains the green control.
- Plan 11's same-root `duplicate_version` refusal is untouched.

## 7. Gates

All run in the foreground from the worktree, with `ulimit -c 0` and
`--cache-dir /var/tmp/zigcache-pngine`; no detaching, no GPU.

| Gate | Command | Exit | Evidence |
| --- | --- | --- | --- |
| full Zig | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `.agent/control/task-p13-t2-gate-test.log` |
| standalone | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | `.agent/control/task-p13-t2-gate-standalone.log` |
| npm | `node --test tests/npm/*.test.js` | **0** | 2986 tests, 2981 pass, 0 fail, 5 skipped; `.agent/control/task-p13-t2-gate-npm.log` |
| types | `npm run test:types` | **0** | 11 snapshot families, 6 sidecars, 45 agreement cases, tsc clean; `.agent/control/task-p13-t2-gate-types.log` |
| drift | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | includes `VGPU-13 hygiene measurement is current` and the regenerated packages/compile-inference records; log |
| golden (extra) | `zig build test-sjon-golden --cache-dir /var/tmp/zigcache-pngine` | **0** | `.agent/control/task-p13-t2-gate-sjon-golden.log` |

`test-sjon-golden` was run as an extra check even though nothing under
`examples/**` moved. No GPU/render/WebGPU check applies: this task changes
static assembly/validation text only.

## 8. Risks and remainder

- Structs, aliases, module-scope `var`s, overrides and any non-function/const
  declaration class are **not** renamed; their collisions refuse. The boundary
  of this slice is deliberate.
- Diagnostics remain line-mapped. An identifier replacement can shift later
  columns on the same line; validation and reflection describe the transformed
  text, but a future edit-aware source map should compose assembly → hygiene →
  substitution → specialisation → minification. That public artifact remains
  outside this task.
- `--minify` still applies wgslender's whole-module renamer after hygiene, so
  the minified private names are single letters; the plain `--extract-wgsl`
  view is the legible fragment-scoped one.
- CLI/Vite/browser parity, real-GPU execution/pixel evidence, and the claim
  that VGPU-13 as written is complete remain open, per the ruling.
- Package/browser parity was not claimed; only the local CLI two-package case
  is measured.

## 9. Changed files

Implementation/tests:

- `src/dsl_sjon/hygiene.zig` (new): collision grouping, privacy classification,
  both-origin messages, deterministic non-capturing name allocation, edits.
- `src/reflect/wgsl_part.zig` (new): wgslender parsed-symbol seam and unit tests.
- `src/reflect.zig`: export `wgsl_part`, run its tests.
- `src/dsl_sjon/fragments.zig`: `LineRow.hoisted` to distinguish the directive
  block from part rows.
- `src/dsl_sjon/Emitter.zig`: `applyHygiene` after graph/hole/binding checks.
- `src/dsl_sjon/Emitter_test.zig`: private GREEN, both-origin refusals, slot
  precedence, root/hole/shared-use cases, local-shadow/multi-edit cases.
- `src/dsl_sjon/complete.zig`: discover `hygiene.zig` tests.

Fixtures/metering/docs:

- `tests/fixtures/vgpu-wgsl-hygiene/cases/{private_fn,private_const,private_recursion,private_shared_use,hole_name_collision,hygiene_boundary,hygiene_boundary_twin}.sjon`
- `tests/fixtures/vgpu-wgsl-hygiene/packages/package_private.sjon`
- `scripts/measure-wgsl-hygiene.mjs`, `tests/fixtures/vgpu-wgsl-hygiene-v1.json`,
  plan 13's generated record.
- `scripts/measure-wgsl-packages.mjs`, `tests/fixtures/vgpu-wgsl-packages-v1.json`,
  plan 11's generated record (the old duplicate-declaration probe is now the
  ambiguous root-use refusal).
- `tests/fixtures/vgpu-compile-inference-v1.json` (cited source lines moved by
  the Emitter addition).
- `docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md` static hygiene
  model/TDD/DCE corrections; `docs/sjon-reference.md` namespace/privacy/hole/
  package/override qualifications from the ruling.
