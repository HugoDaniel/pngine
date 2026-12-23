# Guide for coding agents

This page is for an agent working in this repository or against an installed
`pngine` package. It gives the shortest evidence path, the boundary of each
check, the gates that define done, and the installed-doc map. It deliberately
does not repeat the SJON reference; `docs/sjon-reference.md` is the form/key
authority.

## Shortest path from "here is an example" to "I saw it run"

Run these in order. They use the curated smallest program, so a failure is
about the toolchain rather than the example.

```bash
pngine validate examples/simple_triangle.sjon --json
pngine compile examples/simple_triangle.sjon -o /tmp/pngine-triangle.pngb
pngine inspect /tmp/pngine-triangle.pngb --json
```

```text
{"status":"ok","registryVersion":"1","diagnostics":[],"unlocated":[],"dropped":0,"suppressed":0,...}
Compiled examples/simple_triangle.sjon -> /tmp/pngine-triangle.pngb (631 bytes)
```

`inspect` reports a 2-command initialization (`create_shader`,
`create_render_pipeline`) and a 5-command first frame (`begin_render_pass_f32`,
`set_pipeline`, `draw`, `end_pass`, `submit`), with `"device": "wamr"` and
`"pixelEvidence": false`. That is the evidence: the payload compiles, validates,
and issues the commands a renderer would issue. It is not an image.

The fourth rung is a real frame. On a host with a working backend:

```bash
pngine render examples/simple_triangle.sjon --frame -o /tmp/pngine-triangle.png
```

On this checkout there is no headless backend, and the command refuses without
writing a file:

```bash
pngine render examples/simple_triangle.sjon --frame --json -o /tmp/pngine-triangle.png
```

```json
{
  "status": "error",
  "error": {
    "code": "headless-backend-unavailable",
    "surface": "node",
    "operation": "render",
    "message": "No installed, runnable headless WebGPU backend is available."
  },
  "render": { "submitted": false, "pixelReadback": false }
}
[exit 7]
```

A refusal is a valid result. Do not rewrite it as a render, a screenshot, or
"pixels verified".

## The proof ladder, and what each rung does not prove

| Rung | Command | It proves | It does **not** prove |
| --- | --- | --- | --- |
| Parse | `pngine validate file.sjon --json` | the document matches the schema, cross-refs resolve, WGSL parses and validates | the bytecode was emitted or can run |
| Compile | `pngine compile file.sjon -o out.pngb` | the compiler emitted a payload; report size/hash | the payload loads or any GPU command is valid |
| Inspect | `pngine inspect file.sjon --json` / `--verbose` | a MockGPU/WAMR call trace, resource creates, pass/draw order, deterministic call structure | pixels, GPU limits, adapter behaviour, visual correctness |
| Render | `pngine file.sjon --frame` on a real backend | a frame was submitted and pixels were written | the image is correct unless an independent expected result is compared |

**`inspect` is a call trace and never pixels.** It records commands against a
recording backend or executes the payload in WAMR far enough to list them. A
green `inspect --symptom black` means the trace has no obvious missing draw,
not that the canvas contains the intended colour. Treat `pixelEvidence: false`
as the boundary marker it is.

The same distinction applies to `doctor`: `suite: valid` and `render:
unverified` can both be true. A valid suite says the declarative file is sound;
it does not say the artifact was compiled, submitted or read back.

## The gates that define done

A task's own gate list is not the branch's definition of green. The three
omitted gates in the VGPU-16 record are the lesson: a change can pass the
commands a task happens to name while the branch fails `test:types`, `npm` or
`drift`. Before calling a change done, run all five:

```bash
ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine
ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine
ulimit -c 0; node --test tests/npm/*.test.js
ulimit -c 0; npm run test:types
ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine
```

`zig build drift` is not only a hash check. It runs the generated-artifact
gates, including `check-doc-fences`, `check-llms-txt`, `check-sjon-reference`,
`check-capabilities`, `check-npm-metadata`, and `drift_package_content`. A green
`zig build test` with a red `drift` is a red branch.

Report the actual summaries and exits, not a prose summary of them. If a gate
skips (for example the native render suite on a build without `-Dgpu-native`,
or a gpuweb conformance case without `../gpuweb/spec`), name the skip as a skip;
do not count it as a pass.

## Where the installed docs live

The installed package carries its docs at its root, not in a hidden cache:

```text
pngine/
  llms.txt                 # the compact LLM guide, staged from docs/llms.txt
  docs/                    # the consumer reference set
  examples/                # only the curated examples named by content-manifest.json
  content-manifest.json    # schema pngine-package-content-v1, with bytes + SHA-256
```

`llms.txt` is the package-root copy of `docs/llms.txt`; the package `docs/`
directory is staged from the repository `docs/` by
`npm/pngine/scripts/package-content.mjs`. The manifest lists every shipped file
with its source path, package path, byte count and SHA-256, plus the package
version. The checker verifies the package version, the manifest version and the
built CLI's version agree, that source and staged bytes are identical, and that
staged files not named in the manifest are absent.

The docs are **version-matched to the installed package**, not to `main`. A
README or guide that says "fetch the latest" is not a substitute for the
installed copy; read `node_modules/pngine/llms.txt` and
`node_modules/pngine/docs/` first. The repository's own `docs/` is the authoring
source, so a source checkout can be ahead of the installed tarball by design.

Do not guess the paths. The CLI lists and reads the same manifest:

```bash
pngine docs                    # title, package path, topics and bytes
pngine docs --json             # the same listing as a report
pngine docs sjon-reference     # one document, by name
pngine docs docs/abi.md        # a listed package path is accepted too
pngine docs sjon-reference | less
pngine examples                # id, summary, entry, files, payload, pixels, capabilities
pngine examples --json         # the same listing as a report
pngine examples simple_triangle
pngine docs --check            # every listed file's bytes and sha256
```

Both commands report which content root answered: `source: installed` means the
package root the npm wrapper passes, and `source: checkout` means the
`npm/pngine/content-manifest.json` found from the working directory. A package
without a manifest refuses as `package-content-unavailable`; it never prints an
empty list as "no docs". Unknown names refuse with the closest listed name.
A malformed or unknown manifest exits 4, a bytes/hash mismatch exits 8, and
`examples <id>` exits 9 when one of that example's listed files is missing.

To see the shipped set from a checkout without installing:

```bash
(cd npm/pngine && npm pack --dry-run --json --ignore-scripts) > /tmp/pngine-pack.json
node -e 'const p=require("/tmp/pngine-pack.json")[0]; for (const f of p.files.map((x)=>x.path).filter((x)=>x==="llms.txt"||x.startsWith("docs/")||x==="content-manifest.json")) console.log(f)'
```

```text
content-manifest.json
docs/abi.md
docs/adaptive-quality.md
docs/agents.md
docs/architecture.md
docs/capabilities.md
docs/debugging.md
docs/measuring.md
docs/payload-kinds.md
docs/sjon-reference.md
docs/typescript.md
docs/verify.md
docs/wgsl-packages.md
llms.txt
```

The manifest version and the package version can be read directly:

```bash
node -e 'const p=require("./npm/pngine/package.json"), m=require("./npm/pngine/content-manifest.json"); console.log({package:p.version, manifest:m.version, docs:m.docs.length, examples:m.examples.length, exampleFiles:m.examples.reduce((n,e)=>n+e.files.length,0)})'
```

```text
{ package: '4.7.0', manifest: '4.7.0', docs: 13, examples: 10, exampleFiles: 15 }
```

The important invariant is `package === manifest`, and the checker fails any
mismatch.

## Adding an example

An example is more than a `.sjon` file. The requirements are:

1. **A source file under `examples/`** that validates and compiles.
2. **A golden MockGPU trace** at `tests/zig/golden/<id>.trace`, generated by the
   real compiler and committed. The trace is the deterministic regression; a
   hand-written trace is not acceptable.
3. **A curated manifest entry** in `EXAMPLE_SPECS` inside
   `npm/pngine/scripts/package-content.mjs`, naming the stable id, summary,
   deterministic topics, entry path, licence, provenance, every transitive
   local file, and pixel status. The generator derives counts, uniforms,
   controls, payload hash and capability verdicts; do not hand-write those.
4. **A pull test**: the package-content test copies exactly the manifest's
   `files[]` into a fresh directory and validates/compiles there. That is the
   test that catches a forgotten transitive WGSL, WASM, or PNG dependency.

The commands:

```bash
ZIG_LOCAL_CACHE_DIR=/var/tmp/zigcache-goldens zig build gen-goldens -- --regen
node npm/pngine/scripts/package-content.mjs --check --cli zig-out/bin/pngine
node --test tests/npm/package-content.test.js
zig build test-sjon-golden --summary all --cache-dir /var/tmp/zigcache-pngine
```

`gen-goldens` rewrites only traces whose bytes changed; a new example adds one
file. `package-content.mjs --check` writes nothing and fails on a missing file,
a stale hash, a wrong version, an extra staged file, or an example that no
longer validates. The test file is the pulled-destination half.

When the example changes the corpus count, update the reviewed known-count
pins the same commit: `scripts/measure-gallery-facts.mjs` and
`scripts/measure-discoverability-facts.mjs`, then regenerate
`docs/plans/vgpu/15-gallery-*` and `docs/plans/vgpu/16-discoverability-facts.md`.
A new valid `.sjon` also moves `tests/fixtures/vgpu-wgsl-packages-v1.json` and
`tests/fixtures/vgpu-compile-inference-v1.json`. These are deliberate review
points, not numbers to bump until green.

`examples/README.md` is hand-maintained; add the example there with the same id
and a one-line purpose.

## Reporting a run

Record the command, its exit code, and its real output. A report that says
"validated" without the JSON or the exit is the prose equivalent of a gate that
reports green over nothing. When a command refuses, quote the code and message;
when a check skips, name the skip and why. The repository's `.agent/control/`
directory holds the dated evidence reports, including the full gate logs, and
those logs are the artifact a reviewer should read.
