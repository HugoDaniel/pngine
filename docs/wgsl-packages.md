# Plain-WGSL packages

PNGine can consume WGSL that lives in an installed package instead of in the
document. The mechanism is deliberately small: a package is a directory with one
strict JSON manifest and plain `.wgsl` files, resolution is compile-time and
local, and the shipped payload contains no package metadata. Nothing here is a
general module system, and nothing here solves versions for you.

This is the plan-11 slice as implemented. The parts that are deliberately absent
are listed at the end.

## The manifest

The document-side spelling is a schema key, not a path. In
`schema/pngine.sjon`, `(wgsl …)` is a named fragment assembled into the modules
that import it, and exactly one of `:code`, `:file` or `:package` supplies its
text. The package key is:

```text
(form :name wgsl
  ...
  (key :name package :type package-specifier :optional true
    :description "An installed plain-WGSL package export, e.g. \"@example/noise\" or \"@example/noise/math\". Exactly one of :code, :file or :package; a package entry owns its own imports and holes, so :imports and :requires cannot be combined with it.")
  ...)
```

A specifier is `name` or `@scope/name`, optionally `/subpath`; it is not a URL,
has no version suffix, and every segment must be non-empty and must not be `.`
or `..`.

The package root carries `pngine.package.json`. Its real keys are:

```json
{
  "format": 1,
  "name": "@example/noise",
  "version": "1.0.0",
  "exports": { ".": "noise" },
  "fragments": {
    "helpers": { "file": "./wgsl/helpers.wgsl" },
    "noise": {
      "file": "./wgsl/noise.wgsl",
      "imports": [
        { "fragment": "helpers" },
        { "package": "@example/base" }
      ]
    }
  },
  "dependencies": {
    "@example/base": { "version": "1.0.0" }
  }
}
```

- `format` is exactly `1`. `name`, `version`, `exports` and `fragments` are
  required. `imports`, `requires`, `dependencies` and a dependency's
  `integrity` may be omitted when empty.
- A version is one exact semantic version. There is no range, wildcard,
  solver, or "latest"; a dependency edge pins one version.
- `exports` maps `.` or a `./subpath` to a declared fragment. A one-entry map
  must export `.`.
- A fragment `file` is package-root-relative, must end in `.wgsl`, and is
  normalised with the same lexical rules used elsewhere: absolute paths, `..`
  escapes, backslashes, NUL/CR/LF and empty paths are refused before a read.
- An import is exactly one of `{ "fragment": "<local key>" }` or
  `{ "package": "<declared dependency>[/subpath]" }`. A bare string is refused;
  the resolver does not guess which kind was meant.
- `integrity`, when present, is `sha256-` plus 64 lowercase hex. The resolver
  always computes the actual digest; an expectation that disagrees is
  `integrity_mismatch`. A digest establishes content identity, not publisher
  authenticity.

Bounds are per package: a 256 KiB manifest, 1 MiB per declared source, 1,024
fragments, 64 imports per fragment, 64 `requires` names, 64 exports, 64
dependencies, and 64 resolved instances in one compile. The manifest parser
refuses duplicate JSON keys before a normal JSON parser can silently keep the
last one, and unknown keys are refused at every level.

## Where packages resolve from

Resolution starts at the importing document's lexical directory (the compile
root for the root document) and searches upward, nearest first:

```text
<context>/node_modules/<name>/pngine.package.json
<parent>/node_modules/<name>/pngine.package.json
...
<compile-root>/node_modules/<name>/pngine.package.json
```

It never searches above the compile root, never consults a global name table,
never fetches a URL, and never runs a package lifecycle script. A dependency
edge searches from the importing package's own root, so the package's nested
dependency wins over a hoisted application copy. The selected manifest's
directory becomes the package base: every manifest-owned fragment `file`
resolves from there and is read through the normal resolver, including the
per-component symlink refusal. Arbitrary `:file` paths written in imported SJON
documents keep their existing compile-root-relative meaning; only manifest-owned
files are package-root-relative.

The consumer's `:name` is the only name that enters the document's fragment
namespace. Manifest fragments are keyed internally by package instance and
fragment key; aliases of one instance are deduplicated. Resolution metadata
never enters the payload.

## A complete worked example

The tree has two packages and two documents. `@example/base` exports `base`;
`@example/noise` exports `noise`, whose fragment imports a local `helpers`
fragment and the base package through an exact dependency edge. The document
imports both packages. A second document inlines the same three fragments and
compiles to the same bytes.

```text
node_modules/@example/base/pngine.package.json
node_modules/@example/base/wgsl/base.wgsl
node_modules/@example/noise/pngine.package.json
node_modules/@example/noise/wgsl/helpers.wgsl
node_modules/@example/noise/wgsl/noise.wgsl
main.sjon
inline.sjon
```

`node_modules/@example/base/pngine.package.json`:

```json
{
  "format": 1,
  "name": "@example/base",
  "version": "1.0.0",
  "exports": { ".": "base" },
  "fragments": { "base": { "file": "./wgsl/base.wgsl" } }
}
```

`node_modules/@example/base/wgsl/base.wgsl`:

```wgsl
fn base_value() -> f32 { return 0.5; }
```

`node_modules/@example/noise/pngine.package.json`:

```json
{
  "format": 1,
  "name": "@example/noise",
  "version": "1.0.0",
  "exports": { ".": "noise" },
  "fragments": {
    "helpers": { "file": "./wgsl/helpers.wgsl" },
    "noise": {
      "file": "./wgsl/noise.wgsl",
      "imports": [{ "fragment": "helpers" }, { "package": "@example/base" }]
    }
  },
  "dependencies": { "@example/base": { "version": "1.0.0" } }
}
```

`node_modules/@example/noise/wgsl/helpers.wgsl` and `noise.wgsl`:

```wgsl
fn helper_value() -> f32 { return 0.25; }
```

```wgsl
fn noise_value() -> f32 { return base_value() + helper_value(); }
```

The package-based document:

```text
(wgsl :name base :package "@example/base")
(wgsl :name noise :package "@example/noise")
(shader-module :name m :imports [base noise] :code """
@group(0) @binding(0) var<storage, read_write> out: array<f32>;
@compute @workgroup_size(1) fn main() { out[0] = base_value() + noise_value(); }
""")
(buffer :name out :size 4 :usage [storage])
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
(bind-group :name bg :layout cp :group 0 (entry :binding 0 :buffer out))
(compute-pass :name step :pipeline cp :bind-groups [bg] (dispatch :workgroups [1]))
(frame :name main :perform [step])
```

Validate it. The report names the resolved instances in dependency post-order,
with the computed digest and the install root it selected:

```bash
pngine validate main.sjon --json
```

```json
{
  "status": "ok",
  "packages": [
    {
      "name": "@example/base",
      "version": "1.0.0",
      "integrity": "sha256-a5d268983bce598498e739a833649662f74769512dbda7df4f6100c9d34a85af",
      "path": "node_modules/@example/base"
    },
    {
      "name": "@example/noise",
      "version": "1.0.0",
      "integrity": "sha256-b5d95edfb60af133f1fae6ca115f88fb8e0c113368ec7c71feb96d5fcaeee018",
      "path": "node_modules/@example/noise"
    }
  ]
}
```

The `dependencies` array additionally carries one entry per consumed manifest and
source, with `package.path` relative to the package root (`wgsl/base.wgsl`) and
`path` relative to the compile root.

Compile it:

```bash
pngine compile main.sjon -o main.pngb
```

```text
Compiled main.sjon -> main.pngb (601 bytes)
  Plugins: compute
  Executor: pngine-compute.wasm (not embedded)
```

## The byte twin

`inline.sjon` declares the same fragments as `:code`, in the order the package
resolver assembles them (`base`, `helpers`, `noise`), and imports all three:

```sjon
(wgsl :name base :code """fn base_value() -> f32 { return 0.5; }
""")
(wgsl :name helpers :code """fn helper_value() -> f32 { return 0.25; }
""")
(wgsl :name noise :requires [base_value helper_value] :code """fn noise_value() -> f32 { return base_value() + helper_value(); }
""")
(shader-module :name m :imports [base helpers noise] :code """
@group(0) @binding(0) var<storage, read_write> out: array<f32>;
@compute @workgroup_size(1) fn main() { out[0] = base_value() + noise_value(); }
""")
(buffer :name out :size 4 :usage [storage])
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
(bind-group :name bg :layout cp :group 0 (entry :binding 0 :buffer out))
(compute-pass :name step :pipeline cp :bind-groups [bg] (dispatch :workgroups [1]))
(frame :name main :perform [step])
```

```bash
pngine compile inline.sjon -o inline.pngb
cmp main.pngb inline.pngb && echo identical
node -e 'const {createHash}=require("crypto"); const fs=require("fs"); for (const f of ["main.pngb","inline.pngb"]) console.log(f, fs.statSync(f).size, createHash("sha256").update(fs.readFileSync(f)).digest("hex"))'
```

```text
Compiled inline.sjon -> inline.pngb (601 bytes)
  Plugins: compute
  Executor: pngine-compute.wasm (not embedded)
identical
main.pngb 601 c4867ae61fa68365e71646b9e7b2fbd644745d209b9fa65f8bae95d8448bf5bd
inline.pngb 601 c4867ae61fa68365e71646b9e7b2fbd644745d209b9fa65f8bae95d8448bf5bd
```

That is the whole claim: the resolver path (locator, manifest parse,
package-root file reads, export selection, dependency traversal, alias dedupe
and assembly order) is replaceable by hand-inlined fragments without changing
one payload byte. A 601-byte PNGB has no package section, so the report and the
manifest are also the only places names, versions, digests and install paths
appear.

The order matters. A package consumer's fragments are assembled in dependency
post-order; two inline documents that spell the same text in a different order
are different programs. The twin is a deliberate, reviewed ordering, not a
promise that any arrangement compiles identically.

## Traversal and graph refusals

The resolver and assembler refuse the cases below with a located diagnostic. The
outputs are from real runs in a temporary tree.

### `..` in a manifest file

```bash
pngine validate main.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"fragment 'f' names path '../escape.wgsl', which is absolute, climbs out of the package root, or is malformed [$.fragments.f.file]","diagnostics":[{"severity":"error","line":1,"column":24,"endLine":1,"endColumn":38,"code":"fragment_file","path":"$.fragments.f.file","message":"fragment 'f' names path '../escape.wgsl', which is absolute, climbs out of the package root, or is malformed [$.fragments.f.file]"}],"unlocated":[]}
```

### A symlink on a package path

```bash
pngine validate main.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"cannot read 'node_modules/@example/pkg/wgsl/link.wgsl': a directory or file on that path is a symbolic link, which is refused [$.fragments]","diagnostics":[{"severity":"error","line":1,"column":24,"endLine":1,"endColumn":38,"code":"package_symlink","path":"$.fragments","message":"cannot read 'node_modules/@example/pkg/wgsl/link.wgsl': a directory or file on that path is a symbolic link, which is refused [$.fragments]"}],"unlocated":[]}
```

The rule is intentionally "no links on the path", including a link that points
inside the tree. The package base itself is the compiler's own argument, not a
document-written path.

### A declared file that is absent

```bash
pngine validate main.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"cannot read 'node_modules/@example/pkg/wgsl/absent.wgsl': no such file [$.fragments]","diagnostics":[{"severity":"error","line":1,"column":24,"endLine":1,"endColumn":38,"code":"missing_file","path":"$.fragments","message":"cannot read 'node_modules/@example/pkg/wgsl/absent.wgsl': no such file [$.fragments]"}],"unlocated":[]}
```

### Two fragments with the same name

```sjon
; invalid: duplicate_cross_ref_target
(wgsl :name dup :code """fn a() -> f32 { return 1.0; }
""")
(wgsl :name dup :code """fn b() -> f32 { return 2.0; }
""")
(shader-module :name m :imports [dup] :code """@compute @workgroup_size(1) fn main() { let v = a(); }
""")
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
```

```bash
pngine validate duplicate.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"validation failed","diagnostics":[{"severity":"error","line":3,"column":13,"endLine":3,"endColumn":16,"code":"duplicate_cross_ref_target","message":"duplicate cross-ref name `dup` on form `pngine/wgsl`"}],"unlocated":[]}
```

This is SJON's document-wide cross-reference rule, not a package rule: a name
declares one thing in one document namespace.

### An `:imports` entry that names nothing

```sjon
; invalid: not_cross_ref
(shader-module :name m :imports [nope] :code """@compute @workgroup_size(1) fn main() { }
""")
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
```

```bash
pngine validate unknown.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"validation failed","diagnostics":[{"severity":"error","line":1,"column":34,"endLine":1,"endColumn":38,"code":"not_cross_ref","message":"form `shader-module` keyword `:imports` expects `wgsl-ref-list`, element [0]: got `nope` (no `(pngine/wgsl :name …)` form declares this name)"}],"unlocated":[]}
```

### An unreached cycle

Plan 11 T2 made the unit of cycle checking the **declared** graph, not just the
part some root assembles. Two fragments that import each other, with no shader
root importing either, are still refused:

```sjon
; invalid: cycle is unreachable
(wgsl :name a :imports [b] :code """fn a_fn() -> f32 { return 1.0; }
""")
(wgsl :name b :imports [a] :code """fn b_fn() -> f32 { return 2.0; }
""")
(shader-module :name m :code """@compute @workgroup_size(1) fn main() { }
""")
(compute-pipeline :name cp :layout auto (compute :module m :entry main))
```

```bash
pngine validate unreached.sjon --json
```

```json
{"status":"error","registryVersion":"1","message":"the import graph has a cycle: a → b → a — this cycle is unreachable: no shader root imports it, so it contributes nothing to any module, but a declared fragment graph must still be acyclic","diagnostics":[{"severity":"error","line":3,"column":25,"endLine":3,"endColumn":26,"message":"the import graph has a cycle: a → b → a — this cycle is unreachable: no shader root imports it, so it contributes nothing to any module, but a declared fragment graph must still be acyclic"}],"unlocated":[]}
```

A cycle a root reaches keeps the assembly refusal at the root's `:imports`; the
unreached one is located at the closing fragment's own `:imports`.

## The first package: `@pngine/wgsl-std`

`npm/wgsl-std` ships the first reviewed plain-WGSL package, extracted from
Clock's `clock/kernels/scene_lib.wgsl` (CC0 1.0). It exports two pure,
resource-free fragments:

- `@pngine/wgsl-std/affine2d` (`wgsl/affine2d.wgsl`): `Transform2D`,
  `transform2D(position, angle, scale)` (radians; scale along local axes, then
  rotate, then translate), and `toParent(t, p)` (child-local to parent).
- `@pngine/wgsl-std/surface` (`wgsl/surface.wgsl`): `Surface` (linear RGB,
  premultiplied alpha) and `over(bg, fg)` (background first, foreground second).

Neither fragment uses bindings or derivative built-ins, so both import cleanly
into vertex, fragment, and compute shader roots. Importing from a document:

```text
(wgsl :name affine :package "@pngine/wgsl-std/affine2d")
(wgsl :name surface :package "@pngine/wgsl-std/surface")
```

To pin an exact version and content digest, depend on `@pngine/wgsl-std` from a
package's `pngine.package.json` `dependencies` map (a root document's `:package`
form names a package without a version). In a `--manifest` receipt (and in a
failed-attempt record's `read[]`), package identity is carried by `displayPath`
(`name@version:file`) plus each file's `sha256` (including
`pngine.package.json`); `validate --json` reports the resolver's package-level
`integrity` (`sha256-<64 hex>`). An `integrity` key is deliberately not added
to v1 manifest rows because the 4.5 CLI reads an existing `--manifest` file
with a strict JSON reader that refuses any unknown key (`error.InvalidManifest`).
See `npm/wgsl-std/README.md` for full conventions, provenance, and
derivative-stage constraints.

## What is deliberately absent

- **No version ranges and no solver.** A dependency edge is one exact version.
  A version mismatch is an error, not a reason to select another installed copy.
- **No conditional exports.** `.` and explicit `./subpath` keys only.
- **No runtime package loading.** Resolution is compile-time. A shipped PNG
  never fetches or resolves package code; there is no network path.
- **No transitive resolution beyond the declared graph.** Only manifests named
  by a `dependencies` edge are read, and only from the bounded `node_modules`
  search.
- **No general module language.** The manifest is data-only strict JSON: no
  emitting forms, scripts, lifecycle hooks, frames, pipelines or buffers.
- **No browser locator or symlink reversal.** Those remain deferred; offline
  packed-tarball install and `@pngine/wgsl-std` are covered by
  `tests/npm/wgsl-std-packed.test.js` and `tests/npm/wgsl-std.test.js`.

One more boundary: a direct `(import :file …)` of another SJON document is not
pinned by a package manifest. Only the `pngine.package.json` dependency edges
carry exact version and optional integrity. Reproducible direct-document imports
are a separate follow-up unless the host supplies the expected integrity value.
