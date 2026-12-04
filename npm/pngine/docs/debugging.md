# Debugging by symptom

PNGine separates four questions that are easy to confuse: does the source
compile, does it validate, what commands would it issue, and what did the GPU
actually draw. Each command below answers one of them. `inspect` is a MockGPU or
WAMR call trace; it never produces pixels and never proves a frame is correct.

| Symptom | Start with | What it reports |
| --- | --- | --- |
| It compiles but draws nothing | `pngine inspect file.sjon --symptom black` | command-trace checks and likely causes |
| My uniform does not arrive | `pngine validate file.sjon --json`, `getUniforms(p)` | identity rows, reflected names, runtime refusal |
| The shader error points somewhere I did not write | `pngine validate file.sjon --json` | fragment name, document line, assembled module |
| The artifact will not load | `pngine doctor --suite suite.json --json` | suite, artifact, compilation and render domains |
| Two fragments collide | `pngine validate file.sjon --json` | both origins and the ambiguous use, or a renamed private helper |
| My one-time step did not run | `pngine validate file.sjon --json` | the `once_*` refusal code and the authored step |

## "It compiles but draws nothing"

A document can validate clean and still issue a pass with no draw. This one
clears to black and never calls `(draw …)`:

```sjon
(shader-module :name code :code """
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(0.0, 0.0, 0.0, 1.0); }
""")
(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs (color-target :format preferred-canvas-format)))
(render-pass :name draw :pipeline pipe
  (color-attachment :view context-current-texture :clear-value [0 0 0 1] :load-op clear :store-op store))
(frame :name main :perform [draw])
```

```bash
pngine validate black.sjon --json
```

```text
{"status":"ok", ... "diagnostics":[], ...}
[exit 0]
```

Validation is right: the program is sound. The call trace is where the missing
draw appears:

```bash
pngine inspect black.sjon --symptom black --json
```

```json
{
  "status": "ok",
  "device": "wamr",
  "pixelEvidence": false,
  "first_frame": {
    "commands": [
      { "index": 0, "cmd": "begin_render_pass_f32" },
      { "index": 1, "cmd": "set_pipeline" },
      { "index": 2, "cmd": "end_pass" },
      { "index": 3, "cmd": "submit" }
    ],
    "summary": { "total_commands": 4, "draw_calls": 0 }
  },
  "diagnosis": {
    "symptom": "black",
    "summary": "Found 1 likely cause for black screen",
    "likely_causes": [
      {
        "probability": "high",
        "cause": "No DRAW command in frame",
        "evidence": "Command buffer has commands but no DRAW",
        "fix": "Add a (draw :vertex-count N) to the (render-pass …), and check the pass is listed in the frame's :perform"
      }
    ]
  }
}
```

Read `diagnosis.likely_causes` first, then the `first_frame.commands` list that
supports it. Here the pass, pipeline and submit all exist; the missing `draw`
is the whole story. `pixelEvidence: false` is the honest part: this says the
trace has no draw, not what colour reached the canvas.

`--symptom` also accepts `colors`, `blend`, `flicker` and `geometry`; each runs
its own checks over the same trace. A clean result means "no obvious issue in
this trace", never "the image is correct".

## "My uniform does not arrive"

First ask the compiler what identity rows the payload carries:

```bash
pngine validate examples/pass_shader_art.sjon --json
```

```json
{
  "status": "ok",
  "uniformIdentity": {
    "rows": ["main__ubuf:aspect", "main__ubuf:height", "main__ubuf:time", "main__ubuf:width"],
    "controls": [],
    "pools": [],
    "ambiguities": [],
    "conflicts": []
  }
}
```

The rows are `<buffer>:<path>` destinations. A bare path is offered only when
there is exactly one destination and no conflict. Two buffers that both declare
`time` produce an ambiguity instead:

```bash
pngine validate tests/types/fixtures/scoped.sjon --json
```

```json
{
  "status": "ok",
  "uniformIdentity": {
    "rows": ["bufA:time", "bufB:time"],
    "controls": [],
    "pools": [],
    "ambiguities": [{ "path": "time", "qualifiedNames": ["bufA:time", "bufB:time"] }],
    "conflicts": []
  }
}
```

The same report on a real conflict carries both physical rows, not just two
names. `examples/two_cubes.sjon` has one `params:cube` spelling resolving to
offset 0 and offset 256; the report's `uniformIdentity.conflicts[0].kind` is
`sliced_binding` and both sides carry `qualifiedName`, `offset`, `size`,
`sliceOffset`, `sliceSize` and `layoutSignature`.

At runtime, `getUniforms(p)` returns the map the host can actually write. This
is the reflected map for `examples/pass_shader_art.sjon` (the same reply a
consumer reaches with `await getUniforms(p)`; the repository harness boots the
real worker handler):

```json
{
  "aspect": { "type": "f32", "size": 4, "buffer": "main__ubuf", "offset": 12, "elemCount": 0, "control": false },
  "height": { "type": "f32", "size": 4, "buffer": "main__ubuf", "offset": 8, "elemCount": 0, "control": false },
  "time": { "type": "f32", "size": 4, "buffer": "main__ubuf", "offset": 0, "elemCount": 0, "control": false },
  "width": { "type": "f32", "size": 4, "buffer": "main__ubuf", "offset": 4, "elemCount": 0, "control": false },
  "main__ubuf:aspect": { "qualifiedName": "main__ubuf:aspect", "buffer": "main__ubuf", "path": "aspect", "offset": 12, "size": 4, "pool": 0, "lowerer": "pass_hook" },
  "main__ubuf:height": { "qualifiedName": "main__ubuf:height", "buffer": "main__ubuf", "path": "height", "offset": 8, "size": 4, "pool": 0, "lowerer": "pass_hook" },
  "main__ubuf:time": { "qualifiedName": "main__ubuf:time", "buffer": "main__ubuf", "path": "time", "offset": 0, "size": 4, "pool": 0, "lowerer": "pass_hook" },
  "main__ubuf:width": { "qualifiedName": "main__ubuf:width", "buffer": "main__ubuf", "path": "width", "offset": 4, "size": 4, "pool": 0, "lowerer": "pass_hook" }
}
```

A missing name and a conflicted name are different refusals. `setUniform`
returns `false` in both cases and reports through `onError` with source
`set-uniform`:

```text
setUniform(p, "tme", 1)  -> {"message":"setUniform: no uniform named 'tme' (see getUniforms())","source":"set-uniform","code":"unknown"}
setUniform(p, "cube", 1) -> {"message":"setUniform: 'params:cube' is conflicted in this payload (sliced_binding): ...","source":"set-uniform","code":"conflict"}
```

`"unknown"` is the runtime spelling of the resolver's `UNIFORM_UNKNOWN`
constant (`npm/pngine/src/uniform-resolver.js`): the name is not in the reflected
table at all, which is what a typo or an omitted binding looks like.
`"conflict"` means the name is present but resolves to two physically different
destinations; no amount of rewriting the call can pick one. For a bare path
reaching two destinations the code is `"ambiguous"`, and the message names both
qualified spellings to use instead.

If `getUniforms` omits a name you declared in WGSL, the compiler's reflection
did not produce a row for it. Check the `validate` diagnostics for a
reflection-infrastructure warning; a warning there means the module's bindings
were left out of the table, and `setUniform` will refuse at runtime even though
the document validated.

## "The shader error points somewhere I did not write"

Fragments are assembled before WGSL validation. The error names the authored
fragment and its own line first, then the document line, then the assembled
module. This document has a padding fragment before the broken one, so the
fragment line and assembled line deliberately differ:

```bash
pngine validate examples/invalid/wgsl_broken_fragment_located.sjon --json
```

```json
{
  "status": "error",
  "message": "WGSL error in fragment 'broken' at 3:27 (document line 17; assembled into shader module 'm'): 'notAThingAtAll' is not a function or type constructor",
  "diagnostics": [
    {
      "severity": "error",
      "line": 3,
      "column": 27,
      "shader": "broken",
      "message": "WGSL error in fragment 'broken' at 3:27 (document line 17; assembled into shader module 'm'): 'notAThingAtAll' is not a function or type constructor"
    }
  ]
}
[exit 1]
```

Open the fragment at line 3, not the assembled text. The document line is the
form's location in the `.sjon` file. The same rule applies to a file-backed
fragment: the message names the file and its line, and the JSON entry carries
the same `file`, `line` and `column`:

```bash
pngine validate tests/fixtures/vgpu-wgsl-hygiene/origins/file_fragment_last.sjon --json
```

```text
WGSL error in './lib/last.wgsl' at 2:11 (assembled into shader module 'm'): use of undeclared identifier 'missing'
```

An imported document is named as the imported file, not the importer, and the
fragment-local position is kept as context. Validation runs before minification,
so `compile --minify` reports the same origin and writes no artifact.

To see the assembled text the compiler shipped, use:

```bash
pngine inspect tests/fixtures/vgpu-wgsl-hygiene/cases/private_fn.sjon --extract-wgsl --json
```

The `wgsl_shaders[0].source` field is the assembled module. It is the text the
error's fragment line is relative to its own part, not a line anyone should edit
in the assembled blob.

## "The artifact will not load"

`pngine doctor` validates an optional verification suite and reports four
domains separately. A suite names one artifact, its size, and ordered draw and
capture cases; `docs/verify.md` is the schema reference. On this host a valid
suite still cannot render, and doctor says so with a named refusal:

```bash
pngine doctor --suite valid.json --json
```

```json
{
  "command": "doctor",
  "status": "ok",
  "verdict": "unverified",
  "suite": { "status": "valid", "version": 1, "artifact": "./artifact.png", "size": [256, 256], "cases": 1 },
  "compilation": { "status": "unverified", "evidence": "no compiler ran; suite validation is reported in the suite domain" },
  "render": {
    "status": "unverified",
    "attempted": false,
    "submitted": false,
    "pixelReadback": false,
    "refusal": { "code": "headless-backend-unavailable", "message": "No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read." }
  },
  "probes": [
    { "id": "backend-discovery", "status": "fail", "code": "headless-backend-unavailable", "prescription": "Provide a runnable headless WebGPU backend; this build has none." }
  ],
  "findings": []
}
[exit 0]
```

A missing backend alone exits 0: `unverified` is not `failed`. A bad path is a
suite finding and exits 4:

```bash
pngine doctor --suite unsafe.json --json
```

```json
{
  "status": "error",
  "verdict": "unhealthy",
  "suite": { "status": "invalid" },
  "findings": [
    {
      "code": "unsafe-path",
      "case": null,
      "field": "artifact",
      "path": "artifact",
      "message": "suite: field 'artifact' path '../outside.png' is unsafe: '..' climbs out of the suite directory"
    }
  ],
  "error": { "code": "verification-suite-invalid" }
}
[exit 4]
```

A file that is absent is `missing-artifact`, also exit 4:

```json
{
  "findings": [
    {
      "code": "missing-artifact",
      "field": "artifact",
      "path": "artifact",
      "message": "suite: field 'artifact' names './absent.png', which could not be read (FileNotFound)"
    }
  ]
}
```

The third named code, `headless-backend-unavailable`, is the `render.refusal`
above. It is a capability refusal, not a diagnosis of the artifact. When a
backend exists, the probe chain continues through adapter/device, executor
loading, submission, readback and cleanup; a later failure is exit 7 and its
probe names the stage. On this checkout the only live backend row is the
refusal, so no doctor run here claims pixels.

## "A collision between two fragments"

Composition hygiene is a hybrid, not a blanket rename and not a blanket refusal:

- Two fragments may each declare a private function or module-scope `const`
  with the same name when every reference stays inside the declaring fragment.
  The compiler renames them deterministically (`hash_a`, `hash_b`) and the
  document validates.
- Anything else refuses before any edit. That includes a public/root reference,
  a struct, an override, a resource variable, a `:requires` hole, or a private
  helper another fragment calls.

This document composes silently. `private_fn.sjon` declares `hash` in two
fragments, each used only by that fragment's unique wrapper; the root calls the
wrappers:

```bash
pngine validate tests/fixtures/vgpu-wgsl-hygiene/cases/private_fn.sjon --json
```

```text
{"status":"ok", ..., "diagnostics":[], ...}
```

The assembled text proves an edit happened; `inspect --extract-wgsl` shows
`hash_a` and `hash_b`, and each wrapper calls its own:

```wgsl
fn hash_a(x: f32) -> f32 { return x * 2.0; }
fn aHash(x: f32) -> f32 { return hash_a(x); }
fn hash_b(x: f32) -> f32 { return x + 1.0; }
fn bHash(x: f32) -> f32 { return hash_b(x); }
```

The refused case names both declaration origins and the use site:

```bash
pngine validate tests/fixtures/vgpu-wgsl-hygiene/cases/fn_same.sjon --json
```

```json
{
  "status": "error",
  "message": "fragment 'a' declares 'hash' at 2:4 and fragment 'b' declares 'hash' at 2:4; the shader module root uses 'hash' at 3:16, so the reference is ambiguous — it is a cross-fragment contract; give the public declaration a unique name",
  "diagnostics": [
    {
      "severity": "error",
      "line": 2,
      "column": 4,
      "shader": "a",
      "message": "fragment 'a' declares 'hash' at 2:4 and fragment 'b' declares 'hash' at 2:4; the shader module root uses 'hash' at 3:16, so the reference is ambiguous — it is a cross-fragment contract; give the public declaration a unique name"
    }
  ]
}
[exit 1]
```

Swapping the import order does not move the message or pick the second
declaration: the two declarations are ordered by fragment identity, and the root
use makes the reference genuinely ambiguous. The remedy is the one in the
message: give the public declaration a unique name, or make the helper private
to one fragment. Identical bodies are still two declarations; the compiler does
not deduplicate text.

Package fragments use the same rule, with the package name, exact version,
digest and package-relative file in the origin. Resource variables additionally
keep the binding-specific `@group`/`@binding` conflict in front of the
both-origin explanation.

## "My one-time step did not run"

`:init` work runs once per loaded payload, keyed by pass id. A repeated
reference, an expansion that exhausts the emitter's budget, and a runtime input
written at init time each have a located refusal.

The same step named twice:

```bash
pngine validate examples/invalid/once_duplicate_step.sjon --json
```

```json
{
  "status": "error",
  "message": "one-time step 'seed' is reached twice in frame 'main' at :init — through 'seed' and again through 'seed'; a one-time step runs once per loaded payload, so the second naming can never run",
  "diagnostics": [
    {
      "severity": "error",
      "line": 16,
      "column": 31,
      "code": "once_duplicate_step",
      "message": "one-time step 'seed' is reached twice in frame 'main' at :init — through 'seed' and again through 'seed'; a one-time step runs once per loaded payload, so the second naming can never run"
    }
  ]
}
[exit 1]
```

A legal-looking fan-out that exceeds the emitter's walk budget:

```bash
pngine validate examples/invalid/once_init_exhausted.sjon --json
```

```json
{
  "status": "error",
  "message": "frame 'main': one-time step 'hollow' at :init: the ':init' expansion did not finish within the emitter's 3092-iteration walk budget — a legal fan-out of named groups can exceed it, so the budget is a refusal, not an invariant; name fewer group references, or flatten the repeated ones",
  "diagnostics": [
    {
      "severity": "error",
      "line": 12,
      "column": 10841,
      "code": "once_init_exhausted",
      "message": "frame 'main': one-time step 'hollow' at :init: the ':init' expansion did not finish within the emitter's 3092-iteration walk budget — a legal fan-out of named groups can exceed it, so the budget is a refusal, not an invariant; name fewer group references, or flatten the repeated ones"
    }
  ]
}
[exit 1]
```

A one-time queue that writes a runtime-provided input:

```bash
pngine validate examples/invalid/once_runtime_inputs.sjon --json
```

```json
{
  "status": "error",
  "message": "one-time queue 'seedInputs': :data 'scene-time-inputs' is a runtime-provided time/canvas window the player rewrites every frame — a one-time write would freeze a value the runtime is about to overwrite; name the step in :before/:perform instead",
  "diagnostics": [
    {
      "severity": "error",
      "line": 14,
      "column": 47,
      "code": "once_runtime_inputs",
      "message": "one-time queue 'seedInputs': :data 'scene-time-inputs' is a runtime-provided time/canvas window the player rewrites every frame — a one-time write would freeze a value the runtime is about to overwrite; name the step in :before/:perform instead"
    }
  ]
}
[exit 1]
```

If the authored step is a compute pass, an offscreen render pass, a queue or a
named group, and it depends on per-frame time or canvas size, move it to
`:before` or `:perform`. `:init` is for work whose result cannot change during
the payload's loaded lifetime. All 25 `examples/invalid/once_*.sjon` fixtures
are the checked-in refusal set; the three above are the ones that most often
look like they should work.
