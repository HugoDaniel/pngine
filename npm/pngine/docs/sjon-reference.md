# SJON Syntax Reference

> The complete `.sjon` authoring reference. The schema (`schema/pngine.sjon`)
> is the single source of truth; this document is the human-readable tour.

PNGine is a SJON host: `.sjon` source is S-expression forms validated against the
`schema/pngine.sjon` WebGPU schema (the single source of truth). SJON owns the
syntax, validation, cross-reference resolution, expressions, and sugar lowering;
PNGine owns the schema, the `pngine/*` lowering hooks, and PNGB emission. Each
legacy `#macro name { … }` becomes a form `(macro-name :name name …)`; bare
identifiers are cross-references the validator resolves document-wide.

See `schema/pngine.sjon` for the authoritative vocabulary and `examples/*.sjon`
for worked programs (`simple_triangle`, `moving_triangle`, `boids`).

The vocabulary is WebGPU's, re-spelled: a form is a descriptor
(`GPUBufferDescriptor` is `(buffer …)`), a key is one of its members (`size`
is `:size`, `frontFace` is `:front-face`), a symbol value is an enum string or
a flag constant (`GPUBufferUsage.COPY_DST` is `copy-dst`). Which kind spells
which enum, which form mirrors which dictionary, which keys are PNGine's own
(`:name`, `:pool`, `:file`, …) and which spec values the engine leaves out is
declared in `schema/webgpu-mapping.mjs`, and `tests/npm/webgpu-conformance.test.js`
holds that map against the IDL snapshot in `schema/webgpu-enums.json`, so the
answer to "where does this word come from" is a lookup, not a guess. The docs
site generates a per-key table from the same files at the end of every form's
page.

```sjon
; Named constant → collected into the emitter's expression env.
(define :name NUM :value 2048)

; A named WGSL module (the source is opaque text to SJON). `"""…"""` is a
; multi-line string literal; `:code "…"` a single-line one.
(shader-module :name code :code """<shader code>""")

; One-shot compute init of a storage buffer (once per loaded payload — see
; "What `:init` means, exactly"). Lowered by the
; pngine/init-v1 hook → compute-pipeline + bind-group + compute-pass.
(init :name setup :buffer particles :module initShader :workgroups [(ceil (/ NUM 64))])

; GPU buffer. `:pool 2` creates two ping-pong ids; `:size` is a byte count
; (a literal, a constant name or an expression). A buffer filled from a
; (data …) says `:data <name>` instead and is sized by it.
(buffer :name particles :size (* NUM 4 4) :usage [vertex storage] :pool 2)

; A texture must name a size: :size [w h d], :size canvas, or :size <image-bitmap>.
(texture :name depth :size canvas :format depth24plus :usage [render-attachment])
(sampler :name samp :mag-filter linear :min-filter linear)

; Bind group. :layout names a pipeline (its auto-derived layout, picked by
; :group) or an explicit (bind-group-layout …); leave it out and the compiler
; derives one bind group per pipeline that binds the group, pruned to what
; that pipeline reaches (see "Derived bind groups" below). Entries are
; (entry …), one resource each (:buffer / :sampler / :texture / :texture-view);
; a buffer entry may bind a slice with :offset and :size (both need :buffer,
; and the slice must fit the declared buffer size).
(bind-group :name g :layout pipe :group 0
  (entry :binding 0 :buffer uniforms))

(render-pipeline :name pipe
  :layout auto
  (vertex :module code :entry vsMain)
  (fragment :module code :entry fsMain
    (color-target :format preferred-canvas-format))
  (primitive :topology triangle-list))

(compute-pipeline :name cp :layout auto (compute :module code :entry main))

(render-pass :name draw
  (color-attachment :view context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  :pipeline pipe
  :vertex-buffers [posBuffer uvBuffer]      ; optional bare cross-refs
  :vertex-buffers-pool-offsets [1 0]        ; ping-pong offsets
  :bind-groups [g]
  (draw :vertex-count 3))                    ; or (draw-indexed :index-count N)

(compute-pass :name step :pipeline cp :bind-groups [g]
  (dispatch :workgroups [(ceil (/ NUM 64))]))    ; [x], [x y] or [x y z]

(queue :name writeInputs
  (write-buffer :buffer uniforms :offset 0 :data pngine-inputs))

(frame :name main
  :init [setup]          ; one-shot compute init (once per loaded payload)
  :before [writeInputs]  ; queue ops run before each frame
  :perform [step draw])  ; passes/queues run every frame, in order
```

A document need not be one file. `(wgsl …)` declares a named fragment, from
inline text or a `.wgsl` file, that shader modules and passes assemble ahead of
their own code (see "Fragments and imports"); `(import …)` compiles another
`.sjon` document ahead of this one, rebinding its constants, so one program can
be another program with a value changed (see "Extending a document"). Numeric
slots
accept a bare `(define …)` name, or a bounded expression over those constants
(`(* NUM 4 4)`, `(ceil (/ NUM 64))`) whose heads are SJON's core expression
table — `+ - * /` and `mod`, `min max clamp abs sign`, `floor ceil round
fract`, `sqrt pow`, the trig functions and `pi`, `lerp step smoothstep`,
comparisons and `if` (see "Expressions and `(define …)`" below).

### Declaration Order

**Write forms in whatever order reads best.** Two rules cover everything:

1. **Forms emit by kind, in a fixed order** — data, shader modules, buffers,
   textures, samplers, layouts, pipelines, bind groups, then passes and frames
   (`src/dsl_sjon/Emitter.zig`'s `phases` table is the authority). A `(texture …)`
   written above a `(buffer …)` still emits after every buffer.
2. **Everything binds by name, and a name is a name.** A pass names its
   pipeline, a bind group names its buffer. Nothing is positional. Every
   `:name` lives in **one namespace across every form kind**: a buffer and a
   texture cannot both be called `shared`, a render- and a compute-pipeline
   cannot both be called `same`, and the compiler says so at the second
   declaration (the one you can delete), naming the first by line. The
   builtin spellings — `auto`, `canvas`, `context-current-texture`,
   `preferred-canvas-format`, the input sources — are reserved and cannot be
   declared (`(buffer :name auto …)` is refused as naming a builtin). Where
   one slot accepts several kinds — a bind group's `:layout` (render-pipeline,
   compute-pipeline or bind-group-layout), a frame step (render-pass,
   compute-pass, or queue) — the validator additionally reports the clash as
   `duplicate_cross_ref_target`.

Within one kind, document order decides the numbering of the ids that kind hands
out — the first `(buffer …)` is buffer 0. Those ids are an internal detail: no
`.sjon` form takes one, and permuting the declarations permutes the ids and
nothing else. Verified on the corpus by rendering a fixture before and after a
reorder and comparing at zero tolerance
(`pngine diff --precision 1 --max-diff 0`): the pixels do not move.

Order *is* load-bearing in the places where you write a list, and only there:

- `(frame … :perform [a b c])` — passes run in that order, and `:before`/`:init`
  likewise;
- `(color-attachment …)` sub-forms — the first is `@location(0)`;
- `(vertex-buffer …)` sub-forms — the first is slot 0, and it pairs with
  `:vertex-buffers [ … ]` on the pass positionally;
- `(entry …)` sub-forms carry an explicit `:binding`, so they are the exception —
  their order is free.

One more, easy to trip over: **within a pass form, the keys are emitted in the
order you write them.** Listing `:bind-groups` above `:vertex-buffers` emits
`set_bind_group` before `set_vertex_buffer`. WebGPU does not care — both are
just state set before the draw — but the call sequence, and therefore the golden
trace, does change. It is not a correctness trap; it is why a shuffled pass form
shows up as a diff.

### What `:init` means, exactly

A `:init` step runs **once per loaded payload, keyed by the pass** — not once
per frame, not once per scene, not once per time the frame slot happens to be
the first one drawn. Load the same PNG twice and each load runs it once; seek,
pause, restart the animation, or hand the runtime a saved frame counter and it
does not run again. Only a fresh load re-arms it (`docs/abi.md` §7, clause 9).

Four consequences follow, and they are the useful ones:

- **A repeated entry is refused.** `(frame :init [spawn spawn])` asks for two
  runs and can only get one, so the compiler rejects it rather than emitting a
  second op that can never fire. This is the opposite of `:perform`, where
  repetition is meaning: `webgpu_bitonic_sort` names `passDisp2` twelve times
  because the sort needs each of them.
- **Two frames may share one `:init` step.** It runs once in total, in whichever
  frame is rendered first — a shared setup, not a per-scene one. If you want
  per-scene setup, give each scene its own step.
- **A step in both `:init` and `:before`/`:perform` is refused.** One step name
  cannot mean once-per-load and recurring at the same time. (This used to be a
  warning; VGPU-09 made the contradiction a located refusal, with its own
  diagnostic code.)
- **A `:init` step is one of four kinds**, below, and its lifecycle is the same
  for all of them.

Long lists in `:init`, `:before` and `:perform` are capped at 2048 entries. The
number is the 64 KB command buffer's: even the cheapest step that emits anything
costs ~18 bytes of it, so a longer list can describe a frame the runtime cannot
execute. The corpus's longest is 82.

#### The widened one-time slot (VGPU-09 Task 3)

`:init` names ordinary forms — no second declaration of them, and no new form:

| Step named in `:init` | How it runs once |
|---|---|
| `(compute-pass …)` / `(init …)` (which lowers to one) | `exec_pass_once` on its own pass id |
| an **offscreen** `(render-pass …)` | `exec_pass_once` on its render-pass id; the pass body is replayed once |
| a `(queue …)` | the compiler defines a synthetic compute pass named `<queue>__once` whose body is the queue's actions, then `exec_pass_once` runs it in list order |
| a named group (`(step-group …)`, a named `(pass-graph …)` / `(draw-graph …)`, a `(mip-chain …)`) | expanded at compile time; every leaf runs by the rule above |

The queue lowering is why the wire and both executors are unchanged: a pass
body is already replayed by `exec_pass_once`, so the queue's actions ride that
existing once-state (the pass id). The synthetic pass is defined before the
first `define_frame` as a compute pass with a generated `"{}"` descriptor.
`define_pass` carries the pass id, the pass type and that descriptor, but no
name, so `inspect` shows the generated pass through the commands it runs — not
under `<queue>__once`. That name exists only in the compiler's diagnostics and
in the generated-name collision check. Order inside `:init` is the order
written, across kinds. The same attribution limit appears at runtime failure:
an init error carries `source: "init"`, its code and the failing operation (for
example `malformed-image` from `createImageBitmap`), not the authored queue's
name. A name-bearing payload or inspection format would be a separate additive
wire decision.

Every one-time step is refused, at its own authored name and key, when the
lifecycle cannot be kept:

| Code | Refused shape |
|---|---|
| `once_canvas_target` | a render-pass attachment/resolve (`:view`, `:resolve-target`) or a queue copy endpoint (`:texture`) naming `context-current-texture`; the canvas is per-frame and Slice 1 has no resize contract |
| `once_canvas_bound` | the same render-pass endpoints, or a static texture a one-time render or compute pass binds as a storage texture — through its own `:bind-groups`, or through every render bundle it replays with `:execute-bundles` — (`storage-binding` usage, or an explicit `(storage-texture …)` layout entry), whose `:size` is `canvas` — the runtime recreates it on resize, so a one-time fill would be stale. A pooled target bound with `:ping-pong` is a feedback seed (the `pass :init` shape) and is the supported exception |
| `once_duplicate_step` | the same step reached twice in one `:init` expansion (two names for one step), or named in `:init` and again in `:before`/`:perform` |
| `once_cycle` | a group named in `:init` whose `:perform` chain names its way back to itself; the message prints every member |
| `once_guarded_step` | a guarded `(step-group … :when …)` or a `(select … :on …)` named in `:init`, and a one-time step also reached inside a guarded arm — a guard can run it zero times or many |
| `once_unresolved_asset` | a one-time upload (`:data`/`:image`) whose file the compiler cannot read, through any accepted source family: `(data :file …)`, a positional `(bytes :file …)`, a positional `(wasm-data :file …)`, or `(wasm-call :file …)` |
| `once_runtime_inputs` | a one-time `(write-buffer :data …)` naming a runtime-provided source (`pngine-inputs`, `scene-time-inputs`, `pngine-frame-inputs`, `pointer-inputs`) — the player rewrites it every frame, so writing it once would freeze the first frame's window; `control-inputs` stays legal because both executors run `write_controls` in a pass body |
| `once_generated_name` | the queue's generated `<queue>__once` collides with an authored name |
| `once_init_too_many` | a frame's flattened `:init` expansion holds more than 2048 one-time steps, the 64 KB command buffer's bound |
| `once_init_too_deep` | authored `(step-group …)` nesting is deeper than 8; the wider physical expansion stack is an internal invariant that no authored document can reach |
| `once_init_exhausted` | a legal `:init` expansion, or the `:init` recurrence scan, spends more than the emitter's `2048 + 2 × 521 + 2` worklist iterations — repeated group references cost a visit plus a pop each, which the authored list bounds do not cap; the message names the last step walked and the key that named it |

A one-time upload does **not** mark its destination `frameWritten`: a host
`writeBuffer`/`writeTexture` after load is not clobbered by authored content, and
must not be refused as if it were. Device recovery/reload still re-runs the
whole init list (the once state belongs to the instance, not the payload's
bytes), so authored init bytes replace a later host value at those boundaries
and the host reapplies its state. A slot written only by init stays
`frameWritten: false` and host-writable; a slot written by recurring authored
work is `frameWritten: true` even if init also seeded it. There is no
`initWritten` reflection field: `getBuffers` and `getTextures` report
`frameWritten` only, and this reference does not claim a per-slot init-written
bit.

#### The pinned compute lifecycle (VGPU-09 Task 2)

These seven points were measured from the compiled executor's command trace,
not inferred from a flag. The evidence table and the tests are in
`docs/plans/vgpu/09-init-contract.md`; the short form is:

1. **Once per load, per pass id.** The first draw after a load runs the pass;
   every later draw does not. `init()` is the only re-arm.
2. **A shared init pass runs once total.** Two frames naming the same pass get
   one run, in whichever frame is rendered first; the other frame runs its own
   init passes when it first renders.
3. **A repeated reference is refused; a distinct form is not deduplicated.**
   `:init [spawn spawn]` is a compile error. Two different `(init …)` forms are
   two pass ids and each runs once even when their bodies are identical —
   "the same work" is a content judgement pngine does not make.
4. **Stop and seek never re-arm.** `stop(p)` and `seek(p, t)` are draws, and a
   draw is a `frame()` call; a restored frame counter changes the counter, not
   the once ledger.
5. **Reload and recovery re-run init; a rejected init stream never reports
   ready and never leaves a latch.** A new `pngine()`/fresh executor, a
   payload reload, and a rebuilt device after loss all start from a fresh
   `init()`. An **init stream** that rejects — resource creation or the initial
   submission throws — posts an `init`-sourced error, not `ready`, and no
   partially initialised state is reported ready; the host's handshake then
   terminates that worker. The worker also unwinds the half-built
   dispatcher/device/executor, so `initialized` stays false and a later INIT
   re-runs the list instead of answering "Already initialized". A **device
   loss observed while init is in flight** is the same kind of failure: no
   `ready`, an `init` error, and a restart of the never-initialized instance is
   refused (`not initialized`) — recovery is a new INIT. A **first-frame
   render** that fails is a different event: if the executor refuses to build
   the first frame (a malformed body or a command-buffer overflow, status 2 or
   3), the instance itself is loaded, so the host reports a `gpu-error`
   carrying that status and still posts `ready`. No pixels are claimed for the
   failed frame.
6. **The first draw's frame index is 0.** `pngine-frame-inputs` bytes 16..20
   carry the zero-based frame being rendered, read before `frame()` advances
   it; the second draw carries 1. The value is also the ping-pong pool phase.
7. **Init precedes the first frame's recurring work, in one submission.**
   Resource creation is its own `init()` command buffer. The init pass body is
   replayed first inside the first `frame()` buffer, then `:before`, then
   `:perform`, then a single submit. A `:before` queue write therefore happens
   **after** the init marker and cannot feed that same frame's init.

Three of these were incidental at Task 2 rather than promises. First, two init
forms with identical bodies are not deduplicated — the key is the pass id, not
the body; Task 3's duplicate-alias refusal is about the same STEP named twice,
not about identical work under two distinct names, which stays legal. Second,
init commands share the first frame's one submission
(plan 09 says the placement is observable and must stay the same on every
runtime, but it is not promised here). Third, a first frame refused for a
command-buffer overflow or malformed body still consumes the one-shot: the
executor marks the pass before running its body. As point 5 says, that failed
frame is reported as a `gpu-error` and claims no pixels, while `ready` still
follows because the payload loaded. The consumed one-shot is an accepted
deferral, not a promise: Task 6 pinned the behavior deliberately, and plan 09
records the retry-or-accept decision as open until a real first-frame-failure
lane can prove a retry without a partial-ready lie. Do not build the widened
`:init` on the assumption that a failed first frame is retried.

### Expressions and `(define …)`

Every numeric slot takes a bounded expression over `(define …)` constants, and
that includes the slots read by a lowering hook:

```sjon
(define :name NUM :value 2048)
(define :name WG  :value 64)

(buffer :name particles :size (* NUM 4 4) :usage [storage])
(init :name setup :buffer particles :module initShader
  :workgroups [(ceil (/ NUM WG))])              ; lowering-time — also evaluated
(compute-pass :name step :pipeline cp :bind-groups [g]
  (dispatch :workgroups [(ceil (/ NUM WG))]))     ; emitter-time
```

`(init … :workgroups)` is read while the `pngine/init-v1` hook lowers, before
the emitter runs, but the hook evaluates against the same document-wide define
env, so both slots behave the same.

The expression heads are SJON's core table, not a pngine subset: `+ - * /`
(`-` with one argument negates; `/` needs two), `mod`, `min` / `max` /
`clamp`, `abs` / `sign`, `floor` / `ceil` / `round` / `fract`, `sqrt` / `pow`,
`sin` / `cos` / `tan` / `atan2` and `(pi)`, `lerp` / `step` / `smoothstep` /
`saturate`, the comparisons, `if` and `let`. An unknown head is an
`unknown_form` error, not an expression diagnostic; a wrong argument count is
`arity_mismatch`. Whatever the head, the slot still judges the result: `(pi)`
in `:size` is "evaluates to 3.14…, and this slot takes an integer".

Integer slots also take hex literals — `:write-mask 0xF`,
`:stencil-read-mask 0xFF`, `:mask 0xFFFFFFFF` — read as the number they spell
(`pngine inspect` shows the decimal).

A **bare define name** is a value in every numeric slot, not just a count:

```sjon
(define :name SIZE  :value 32768)
(define :name ANISO :value 4)

(buffer :name b :size SIZE :usage [storage])          ; scalar slot
(sampler :name s :max-anisotropy ANISO
  :mag-filter linear :min-filter linear :mipmap-filter linear)
(compute-pass :name step :pipeline cp :bind-groups [g]
  (dispatch :workgroups [WG 1 1]))                    ; vector element
```

The name is checked against the document's `(define …)` forms, so a misspelling
is a validation error on the value rather than a silent default — and the slot's
own bounds still speak for a literal that misses them (`:max-anisotropy 32` says
1..16, not "no alternative matched").

Three rules:

- **A constant is a real, and the slot decides.** `(define :value …)` takes any
  real — `0.5`, `-1`, `(/ 1 3)` — a bounded expression, or another constant's
  name. Nothing about the define says "integer": the slot that reads it does.
  A fractional or negative constant is legal in `:clear-value` or `:depth-bias`
  and a located refusal in `:vertex-count` or `:size`, worded with the value:

  ```
  `:vertex-count` evaluates to 1.5, and this slot takes an integer — wrap the
  expression in (floor …) or (ceil …)
  `:size` evaluates to -5, and this slot takes a non-negative integer
  ```

  The same holds for an expression written directly in the slot: `:size (- 5 10)`
  is refused, not clamped to 0, and `(/ 3 2)` is refused, not truncated to 1
  (float noise on an integer result, `(* 0.1 30)`, is forgiven).

- **Constants resolve document-wide.** A define may name a define declared
  after it; the set is resolved to a fixed point before anything reads it. The
  one shape that cannot resolve is a cycle, refused on the first constant in it:

  ```
  `(define :name A)` depends on itself — directly, or through another constant
  that names it — and a constant cannot refer back to itself.
  ```

  A define declared after the `(init …)` or `(buffer …)` that uses it is fine
  for the same reason — the whole document's defines are collected first.
- **Two numeric slots a bare name does not fit: `:write-mask` and a
  `(wasm-call :args […])` element.** Each has a symbol spelling already taken
  by a member set — `all` for the mask, the `canvas-width` / `canvas-height` /
  `time-total` / `time-delta` builtins for the args — so write the arithmetic
  there: `:write-mask (* MASK 1)`, `:args [(* SCALE 1)]`. Everywhere else the
  bare name works, and the reason
  it took this long is worth knowing: a slot that accepts both a number and a
  name is a union, and a union used to report only the names of its arms — so
  `:size 5000000000` would have stopped saying "out of u32 range" and started
  saying "no alternative matched". SJON reports the arm the value's shape
  selected now, which is what made the trade unnecessary.

### Shape Generators (`(data …)` with a shape property)

Built-in compile-time shape generators produce vertex data (and optionally index
data) from shape parameters. The generated data is embedded in the PNGB payload.

**Procedural shapes** (deindexed, vertex data only) — a positional shape sub-form
inside `(data …)`:

```sjon
(data :name cubeVerts   (cube :format [position4 color4 uv2]))
(data :name planeVerts  (plane :format [position3 normal3]))
(data :name sphereVerts (sphere :format [position3 normal3]))
(data :name torusVerts  (torus :format [position3 normal3]))
(data :name coneVerts   (truncated-cone :format [position3 normal3]))
(data :name cylVerts    (cylinder :format [position3 normal3]))
```

The shape sub-forms are `:open true`, so generator-specific numeric config
(segments, rings, radius, thickness, …) is accepted alongside `:format`. At most
one generator per `(data …)` — it is one byte source, so a second sub-form is a
located validation error rather than a silently ignored one. The same rule
covers the two positional sources that are not generators, `(wasm-data …)` and
`(bytes …)`: a `(data …)` names exactly one source, whatever kind it is.

For bytes no generator can make — a table a bake step packed, a font subset —
see [Raw Bytes](#raw-bytes).

**Static meshes** (indexed — produces vertex data + an index companion):

```sjon
(data :name teapotMesh (teapot :format [position3 normal3]))
(data :name dragonMesh (dragon :format [position3 normal3 uv2]))
```

The index buffer sources its size, initial bytes, and index-format (u16/u32) from
the indexed shape's companion via `:index-of <data-ref>` — `teapotMesh` is a real
`(data …)` cross-ref the validator resolves (a synthetic `teapotMesh_indices` name
would not):

```sjon
(buffer :name vb :usage [vertex] :data teapotMesh)
(buffer :name ib :index-of teapotMesh :usage [index])

(render-pass :name draw
  ; …
  :vertex-buffers [vb]
  :index-buffer ib
  (draw-indexed :index-count 2976))   ; teapot: 992 triangles × 3
```

The index format is propagated to `set_index_buffer` at runtime.

**GPU-generated indexed geometry** (no `:index-of` companion): when a compute
pass writes the indices itself, declare the format explicitly with
`:index-format`, and drive the draw from a GPU-written argument buffer with
`(draw-indexed-indirect …)`:

```sjon
(define :name MAX_INDICES :value 65536)
(buffer :name indexBuffer :size (* MAX_INDICES 4) :usage [index storage]
  :index-format uint32)
(buffer :name indirectArgs :size 20 :usage [indirect storage])

(render-pass :name draw
  (color-attachment :view context-current-texture :clear-value [0 0 0 1] :load-op clear :store-op store)
  :pipeline pipe
  :index-buffer indexBuffer
  ; GPUDrawIndexedIndirectArgs (5×u32) read from the buffer at :offset
  (draw-indexed-indirect :buffer indirectArgs :offset 0))
```

See `examples/webgpu_marching_cubes.sjon` for a full per-frame GPU meshing
pipeline built on both. The argument-buffer forms themselves (all three of
them) are covered in the Indirect Draws and Dispatch section below.

**Format specifiers**: `position3`, `position4`, `normal3`, `color3`, `color4`,
`uv2`. For indexed meshes, UVs are computed via XY-plane projection if `uv2` is
in the format list.

| Shape          | Type    | Vertices | Triangles | Indexed Size (pos3+normal3) |
| -------------- | ------- | -------- | --------- | --------------------------- |
| cube           | proc    | 36       | 12        | 864B                        |
| plane          | proc    | 6        | 2         | 144B                        |
| sphere (24×12) | proc    | 1728     | 576       | 41KB                        |
| teapot         | static  | 792      | 992       | ~25KB                       |
| dragon         | static  | 6710     | 11102     | ~222KB                      |

**Note**: The teapot (~25KB) fits PNGine's <50KB payload target. The dragon
(~222KB) is for non-size-constrained use cases (HTML output, desktop rendering).

### Built-in Data Sources

Runtime-provided uniform data that can be used in `(queue …)` `write-buffer`
operations:

| Identifier          | Size     | Description                                             |
| ------------------- | -------- | ------------------------------------------------------- |
| `pngine-inputs`     | 16 bytes | time(f32), width(f32), height(f32), aspect(f32)         |
| `scene-time-inputs` | 12 bytes | time(f32), width(f32), height(f32) — the first 12 bytes of `pngine-inputs` |
| `pngine-frame-inputs` | 20 bytes | the 16 bytes of `pngine-inputs`, then frameIndex(u32) — the executor's frame counter, which is also the ping-pong pool phase |
| `control-inputs`    | 4 bytes per control | one f32 per declared `(control …)`, in declaration order; the frame's own `write-buffer` carries them, so a guard and a shader read one value |
| `pointer-inputs`    | 48 bytes | x(f32), y(f32), clickX(f32), clickY(f32), dx(f32), dy(f32), buttons(f32), pressure(f32), modifiers(f32), scrollX(f32), scrollY(f32), _pad(f32) |

**Example: Writing runtime inputs to a uniform buffer**

```sjon
(buffer :name uniforms :size 16 :usage [uniform copy-dst])

(queue :name writeInputs
  ; pngine-inputs: runtime provides time/canvas data each frame
  (write-buffer :buffer uniforms :offset 0 :data pngine-inputs))

(frame :name main :perform [writeInputs myRenderPass])  ; queue listed explicitly
```

**In WGSL (shader developer chooses binding):**

```wgsl
struct PngineInputs {
    time: f32,           // elapsed seconds since start
    canvasWidth: f32,    // canvas width in pixels
    canvasHeight: f32,   // canvas height in pixels
    aspect: f32,         // width / height
}

@group(0) @binding(0) var<uniform> pngine: PngineInputs;
```

### Built-in Math Constants

Three names are substituted into every WGSL body at compile time, so a shader
can spell them symbolically and the GPU still sees a plain literal:

| Name  | Inlined value       |
| ----- | ------------------- |
| `TAU` | 6.283185307179586   |
| `PI`  | 3.141592653589793   |
| `E`   | 2.718281828459045   |

The match is whole-word and skips declarations, so a longer name that merely
contains one (`TWO_PI`, `PIE`) is untouched.

Because the *uses* are replaced but a declaration is not, declaring one of
these yourself leaves the declaration behind with nothing referring to it:

```wgsl
const TAU: f32 = 6.2831853;         // don't — TAU is already built in
fn f(t: f32) -> f32 { return cos(TAU * t); }
```

The `cos(TAU * t)` becomes `cos(6.283185307179586 * t)`, the `const` is now
unread, and `validate` reports it as `'TAU' is declared but never used`
(W0001). Just use `TAU` without declaring it.

### Uniforms (runtime reflection)

There is no `(uniform …)` form. Uniforms are declared in **WGSL** and the
compiler reflects them: every `var<uniform>` binding is scanned with wgslender
and recorded in the bytecode's uniform table, so the runtime can address fields
by name without recompiling.

Nested structs are flattened at compile time into dot-notation paths, so a
`material.albedo` field is addressed as `"material.albedo"`. Fields are keyed
by name, not by declaration order — renaming a WGSL field renames the runtime
key.

From JS:

```js
import { setUniform, setUniforms } from 'pngine';

setUniform(p, 'colorShift', 0.25);
setUniforms(p, { colorShift: 0.25, 'material.albedo': [1, 0.5, 0, 1] });
```

The name is the field as declared in the WGSL struct, or the qualified
`<buffer>:<path>` spelling once the payload carries uniform identity. A bare
name carried by more than one destination is refused through `onError`
(source `"set-uniform"`) with the qualified spellings; only a payload compiled
before the identity block keeps the documented last-parsed routing and reports
the ambiguity. Both draw at once by default; `{ redraw: false }` as the
trailing options stores the value for the next draw instead, spelled the way
`writeBuffer` spells it.

A qualified pooled destination takes the same `poolIndex` vocabulary as
`writeBuffer`: `setUniform(p, "particles:time", 0.5, { poolIndex: 1 })` writes
member 1, `"active"` the member the coming frame reads at `:ping-pong 0`, and
an omitted selector every member. The selector belongs to one name, so
`setUniforms` and `draw({ uniforms })` take the long form per entry:

```js
setUniforms(p, {
  "particles:time": { value: 0.5, poolIndex: 1 },
  "camera:fov": 0.75,                       // shorthand stays valid
});
```

A bare pooled name keeps its base-member routing; giving it a `poolIndex` is
refused with the qualified spelling it needs. Literal `"all"` is not part of
the vocabulary.

**General layout (new payloads).** A payload compiled with VGPU-06 carries a
host-only layout block in the uniform-table section's tail (header flag bit 9).
When it is present, every non-control `setUniform` packs through the block's
reflected type node instead of the legacy converter:

- all legal matrix dimensions are column-major with their WGSL column stride
  (a mat3x2 is three 8-byte columns; mat3x3/mat4x3/mat4x4 columns are 16 bytes);
- f16 accepts a `Float16Array` or plain numbers and rounds to binary16;
- vec3 writes its natural 12 bytes, not its 16-byte slot;
- fixed arrays use their reflected element stride (a uniform `array<vec3f, 2>`
  is two 16-byte slots) and nested structs respect `@align`/`@size`;
- a typed array is accepted only for the matching scalar kind (`Float32Array`
  for f32, `Int32Array` for i32, `Uint32Array` for u32, `Float16Array` for
  f16); a cross-kind view refuses with `typed-array-kind-mismatch`;
- a wrong length, an out-of-range integer, an unknown struct key, a missing
  struct key, a runtime-sized array or an atomic refuses before the queue call
  with the packer's exact code. A path the block reports unsupported refuses;
  it is never treated as f32.

A payload with no layout block keeps the legacy converter and its documented
behaviour byte for byte. A payload whose block is present but unreadable
refuses the write rather than falling back to the legacy records.

**Array uniforms (legacy payloads).** A fixed-size array (`array<vec4f, 2>`) is
reflected as a single field whose recorded type is the *element* type and whose
`elem_count` is the array length; `size` is the total byte span. A non-array
field records `elem_count = 0`. Older payloads predate the field and read back
as 0, so "not an array" and "old payload" are the same value by design.

A whole array uniform accepts either a flat list or one nested array per
element — both write the same bytes:

```js
setUniform(p, 'env', [r0, g0, b0, a0, r1, g1, b1, a1]);      // flat
setUniform(p, 'env', [[r0, g0, b0, a0], [r1, g1, b1, a1]]);  // nested
```

On an old payload a short value is not an error: elements past the end of the
input keep their zero bytes. A block-bearing payload refuses a length that does
not match the reflected array (`array-length-mismatch`).

Individual elements are addressed with a **dotted** index — `env.1`, not
`env[1]` — so that an element target is a single token in animation scores.

⚠️ The uniform-table tags are a **coupling point**: the browser editor
(pstudio) maps them to animation lane counts (see the `UniformType` comment in
`src/bytecode/uniform_table.zig`). Changing the tag set here breaks it, and no
build edge crosses the repo boundary to catch it.

### Host-writable buffers

Every `(buffer :name …)` is addressable from JS by that name, whatever it
holds — a bare `array<vec2f>` no uniform reflects, a vertex buffer, an
indirect-args buffer. The compiler writes the names into the payload (a block
at the tail of the uniform-table section, behind header flag bit 4, six bytes
plus the name each) and the runtime resolves them:

```js
import { draw, getBuffers, writeBuffer } from 'pngine';

await getBuffers(p);
// { particles: { size: 16384, usage: 0x88, writable: true,  pool: 1, frameWritten: false },
//   uniforms:  { size: 16,    usage: 0x48, writable: true,  pool: 1, frameWritten: true  } }

writeBuffer(p, 'particles', bytes);                     // one draw, carrying the write
writeBuffer(p, 'particles', bytes, { offset: 4096 });
writeBuffer(p, 'particles', bytes, { redraw: false });  // rides the NEXT draw, whoever posts it
draw(p, { time, buffers: { particles: bytes } });       // the primitive both are sugar over
```

Three rules, each refused loudly — `onError` gets a `PngineGPUError` with
source `"write-buffer"` — never dropped:

- **`copy-dst` makes a buffer writable.** `queue.writeBuffer` requires it, and
  `:usage [storage]`, the natural spelling for GPU-computed state, does not
  carry it. Add it: `(buffer :name particles :size … :usage [storage copy-dst])`.
  A buffer with `:data` or `:index-of` gets it implied, because its initial
  bytes arrive the same way.
- **A buffer the frame itself writes every draw is refused.** A host write
  lands at the head of the frame; the frame's own `(write-buffer …)` targets and
  its copy and query-resolve destinations run after it and would overwrite it
  every draw. `getBuffers` reports these as `frameWritten`. Give the host a
  dedicated buffer. An `:init` seed is not frame-written: it runs once per load.
- **A pooled buffer names its member.** `poolIndex: k` for member `k`,
  `"active"` for the member the coming frame reads at `:ping-pong 0`, or no
  `poolIndex` for every member — which is what seeding a ping-pong state means,
  and the one form that needs no frame counter.

Offset and length are multiples of 4, as for an authored `(write-buffer …)`.
Every write is a copy (the draw message is structured-cloned, once), so a slice
out of a host arena is fine and the arena stays the host's. With `redraw:
false` the bytes are read when the next draw is posted, not when `writeBuffer`
returns; `setUniform(p, name, value, { redraw: false })` follows the same rule. `pngine
render … --types` writes `Buffers` and `BufferName` into the `.d.ts` beside
`Uniforms`. `pngine types effect.sjon -o effect.types.ts` runs the same generator
with no render; it also accepts a compiled `.pngb` or `.png`, and `--json`
reports the counts and identity/ambiguity summary instead of declaration text.

### Ping-Pong Buffer Pattern

For compute simulations (e.g., boids, particles), use pool buffers with offsets:

```sjon
(buffer :name particles :size 32768 :usage [vertex storage] :pool 2)  ; particles_0, _1

(bind-group :name sim :layout computeSim :group 0 :pool 2
  (entry :binding 0 :buffer particles :ping-pong 0)   ; read from
  (entry :binding 1 :buffer particles :ping-pong 1))  ; write to

(compute-pass :name update :pipeline computeSim
  :bind-groups [sim]
  :bind-groups-pool-offsets [0]   ; alternates each frame
  (dispatch :workgroups [64 1 1]))
```

The runtime selects the actual buffer using:

```
actual_id = base_id + (frame_counter + offset) % pool_size
```

### Ping-Pong Texture Pattern

Textures support the same `:pool N` key as buffers, creating sequential
texture IDs for ping-pong render targets:

```sjon
(texture :name feedbackTex :size canvas
  :format rgba8unorm :usage [texture-binding render-attachment] :pool 2)  ; _0, _1
```

For `(pass …)` sugar, use `:feedback true` instead (auto-generates pool textures,
bind groups, and a `prev_<name>` WGSL binding). Feedback lives on an earlier
pass: the last pass renders to the canvas, which has no previous texture to
read, so `:feedback true` there is refused. The last pass reads the fed-back
pass by name:

```sjon
(pass-graph
  (pass :name sim :feedback true :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let prev = textureLoad(prev_sim, vec2i(pos.xy), 0);
      return prev + vec4f(0.01, 0, 0, 0);
    }
  """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      return textureLoad(sim, vec2i(pos.xy), 0);
    }
  """))
```

### Textures

`(texture …)` maps to a `GPUTextureDescriptor`. `:size` is **required** — the
IDL member is — and is one key with three spellings: an extent vector
`[w]` / `[w h]` / `[w h d]` (the missing dimensions default to 1, as
`GPUExtent3DDict` does), the symbol `canvas` (tracks the canvas size at
runtime), or an `(image-bitmap …)` name (takes the decoded image's size).
Omitting it is an error rather than a texture. The remaining descriptor fields
are optional and take the WebGPU defaults when omitted (a plain texture emits
none of them, so its encoding is unchanged):

```sjon
(texture :name volume
  :size [64 64 8]              ; the third element is GPUExtent3D depthOrArrayLayers (3d slices / array layers)
  :dimension 3d                ; 1d, 2d (default) or 3d — spelled as WebGPU spells it
  :mip-level-count 4           ; mip levels to allocate (default 1)
  :sample-count 1              ; 1 (default) or 4 (MSAA)
  :format rgba8unorm :usage [texture-binding copy-dst])
```

`:dimension` takes the WebGPU spellings `1d` / `2d` / `3d` (they lex as
unit-bearing numbers, which is why the schema can only spell them since SJON
1.2.0 — a bare `:dimension 3` is a `wrong_underlying` error now, not the old
numeric code, and a non-member like `4d` is a `not_member` that lists the
spellings). A `3d` texture needs a
third `:size` element for its slice count; a 2d **array** keeps `:dimension 2d`
and puts the layer count in that same third element. `:mip-level-count > 1`
allocates a mip chain — levels beyond what you write stay uninitialized until
generated. Note that **sampling** a 1d / 3d / array texture also needs a texture
view whose dimension matches; a default view (used when you bind a texture
directly) is always 2d.

**Compressed BC, ETC2/EAC and ASTC textures.** `:format` also accepts the
fourteen BC names: `bc1-rgba-unorm(-srgb)`, `bc2-rgba-unorm(-srgb)`,
`bc3-rgba-unorm(-srgb)`, `bc4-r-unorm`, `bc4-r-snorm`, `bc5-rg-unorm`,
`bc5-rg-snorm`, `bc6h-rgb-ufloat`, `bc6h-rgb-float` and
`bc7-rgba-unorm(-srgb)`; the ten ETC2/EAC names: `etc2-rgb8unorm(-srgb)`,
`etc2-rgb8a1unorm(-srgb)`, `etc2-rgba8unorm(-srgb)`, `eac-r11unorm`,
`eac-r11snorm`, `eac-rg11unorm` and `eac-rg11snorm`; and the twenty-eight ASTC
names, `astc-WxH-unorm` / `astc-WxH-unorm-srgb` for `WxH` in 4×4, 5×4, 5×5,
6×5, 6×6, 8×5, 8×6, 8×8, 10×5, 10×6, 10×8, 10×10, 12×10 and 12×12. Every one
is sampleable but not renderable or a storage texture. The format fixes the
copy footprint:

| Family | Block | Bytes per block | 2D feature | 3D feature |
|---|---|---|---|---|
| BC (14 names) | 4×4 | 8 for BC1/BC4; 16 for BC2/BC3/BC5/BC6H/BC7 | `texture-compression-bc` | additionally `texture-compression-bc-sliced-3d` |
| ETC2/EAC (10 names) | 4×4 | 8 for ETC2 RGB/RGB8A1 and EAC R11; 16 for ETC2 RGBA and EAC RG11 | `texture-compression-etc2` | **none** — 3D is always refused |
| ASTC (28 names) | the `WxH` in the name | always 16 | `texture-compression-astc` | additionally `texture-compression-astc-sliced-3d` |

A block is the atomic unit. The base `:size` width and height must be whole
multiples of the format's block (so a 1×1 compressed texture is refused, and a
`5x4` ASTC texture needs width 5 and height 4 multiples); pngine does not
request `texture-compression-unaligned`, so there is no relaxation. A mip level
below the base may reduce to a partial logical block: its **physical** extent
is the logical extent rounded up to whole blocks. A 16×16 BC1 texture's mip 3
is 2×2 logical but 4×4 physical, and a copy of it is one whole 4×4 block, 8
bytes. Every copy origin x/y and copy width/height is a whole block; z selects
an array layer or 3D depth slice and is not block-quantized. The physical
extent, not the logical one, is the validation range and the omitted-`:size`
default.

`(write-texture …)` and the host `writeTexture` keep `writeTexture`'s
**unaligned** policy for block formats too: `:offset` and `:bytes-per-row` need
no 256-byte row or block-footprint alignment, so a tightly packed 16-byte BC1
block row and an offset of 4 are legal. `(copy-buffer-to-texture …)` and
`(copy-texture-to-buffer …)` are the aligned encoder copies: there a supplied
`:bytes-per-row` must still be a multiple of 256, and the buffer `:offset` must
be a multiple of the block footprint (8 for BC1/BC4, 16 for the other BC and
ASTC blocks; depth-stencil keeps its 4-byte override). `:bytes-per-row` is the
stride between **block rows**, and the last block row contributes
`widthInBlocks × bytesPerBlock`.

Creation requires the family's 2D feature **before** `createTexture`; a `3d` BC
or ASTC texture additionally requires its `-sliced-3d` sibling. The CRD defines
no ETC2/EAC sliced-3d feature, so a `3d` ETC2/EAC texture is always refused.
No compressed format is ever available as `1d`. A missing feature is a named
refusal with no fallback to another format:

```text
texture 'albedo' format 'bc7-rgba-unorm' requires 'texture-compression-bc'; this adapter does not support it
```

The name is the payload's public texture name (the raw id is the fallback), the
message arrives through `onError` with source `create-texture`, and the host
write path prefixes the same body with `writeTexture:` and source
`write-texture`. A missing sliced feature names that sibling; an ETC2/EAC 3D
refusal says `format 'etc2-rgb8unorm' cannot be 3d` because there is no feature
to name. Size and 1D refusals follow the same pre-create path
(`format 'bc1-rgba-unorm' size 6x8 is not a multiple of its 4x4 texel block`,
`format 'bc1-rgba-unorm' cannot be 1d`). The shared block/byte table has all 52
compressed formats and all of them are exposed as schema values; the
color-target ledger still lists every one because they are upload/copy-only,
never render targets.

### Texture Views

Binding a `(texture …)` directly (`(entry :texture …)`) gives the shader that
texture's **default 2d view**. To sample a 1d / 3d / **array** / cube texture you
declare an explicit `(texture-view …)` — its `:dimension` must match the
WGSL binding (`texture_2d_array`, `texture_3d`, `texture_cube`, …) — and bind it
with `(entry :texture-view …)`:

```sjon
(texture :name arr :size [256 256 2]
  :dimension 2d      ; a 2-layer 2d array
  :format rgba8unorm :usage [texture-binding copy-dst])

(texture-view :name arr_view :texture arr
  :dimension 2d-array)                        ; the WGSL binding is texture_2d_array

(bind-group :name g :layout pipe :group 0
  (entry :binding 0 :sampler samp)
  (entry :binding 1 :texture-view arr_view))  ; binds the explicit view, not a default one
```

`:dimension` is one of the six `GPUTextureViewDimension` spellings, verbatim
(the IDL member is `GPUTextureViewDescriptor.dimension`; the BGL resource
forms' `:view-dimension` is theirs, `viewDimension`):
`1d`, `2d`, `2d-array`, `cube`, `cube-array`, `3d`. (Before SJON 1.2.0 it was an
integer `0`–`5` in that order; a number there is now a `wrong_underlying`
error, and a misspelled member is a `not_member` whose message lists the six.)

Every other key is optional and defaults to WebGPU's own default (an all-default
view is equivalent to a bare `createView()`): `:aspect` (`all` / `stencil-only` /
`depth-only`), `:base-mip-level` / `:mip-level-count` (a mip sub-range),
`:base-array-layer` / `:array-layer-count` (a layer sub-range), and `:format`
(reinterpret the texel format, e.g. an `-srgb` view of a linear texture).

#### Attachment views (render passes)

A render pass's colour, resolve and depth/stencil targets name the same three
kinds of thing, and the two ref kinds are one authored union per position:

| `:view` / `:resolve-target` spelling | What the pass renders into |
|---|---|
| `context-current-texture` | the canvas's current texture. Colour/resolve only — the depth form's union deliberately excludes it |
| a `(texture …)` name | that texture's **default** view (the pre-0x81 behaviour; its bytes are unchanged) |
| a `(texture-view …)` name | exactly the view's **one mip level and one array layer** |

A pass with any explicit view target — colour, resolve or depth — emits PNGB
`begin_render_pass_views = 0x81`, and every target in that pass is encoded with
the view tag; a pass whose attachments are all textures keeps the legacy
`begin_render_pass`/`begin_render_pass_mrt` record byte-for-byte. The new
record carries a resolve target **per attachment** and permits zero colour
attachments when a depth target is present (the shadow-map shape).

An attachment view is refused at its authored span when it is not something a
pass can render into: a source texture without `render-attachment` usage, a mip
or array-layer range past the texture's descriptor, more than one mip or layer, a
1d/cube/3d view (3d needs a separately designed `depthSlice`), a format the
position cannot take (colour vs depth/stencil), a missing aspect, a resolve
target on a single-sample attachment or one that is itself multisampled, a
format mismatch between a colour attachment and its resolve target, a pooled
texture or a view into one, or a name collision in the document's one namespace.

```sjon
(shader-module :name code :code """
@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0, 0.5, 0.0, 1.0); }
""")

; Two levels; the pass writes level 1 only, through an explicit view.
(texture :name attachTex :size [8 8] :format rgba8unorm
  :usage [render-attachment] :mip-level-count 2)
(texture-view :name mipView :texture attachTex
  :base-mip-level 1 :mip-level-count 1)

(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs
    (color-target :format rgba8unorm)))

(render-pass :name draw :pipeline pipe
  (color-attachment :view mipView
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  (draw :vertex-count 3))

(frame :name main :perform [draw])
```

`examples/attachment_view_mip.sjon`, `attachment_view_layer.sjon`,
`attachment_view_resolve.sjon`, `attachment_view_depth.sjon` and
`attachment_view_depth_only.sjon` are the five authored shapes.

### Samplers

`(sampler …)` maps directly to a `GPUSamplerDescriptor`. Every field is optional
and every omitted field takes the WebGPU default: filters `nearest`, address
modes `clamp-to-edge`. A sampler that should smooth says so, with
`:mag-filter linear :min-filter linear`.

The filters used to default to `linear` here, on the reasoning that smoothing is
the friendlier default for shader art. That is defensible taste and it was still
wrong: it meant a raw-WebGPU sample ported line for line rendered differently,
and the difference was invisible in the source. `tests/npm/webgpu-conformance.test.js`
now checks every schema default against the extracted IDL, so a default that
drifts from the spec is a failing test rather than a paragraph.

```sjon
(sampler :name samp
  :mag-filter linear :min-filter linear       ; magnification / minification (nearest|linear)
  :mipmap-filter linear                        ; filtering between mip levels
  :address-mode repeat                         ; shorthand: all three axes
  :address-mode-u repeat                        ; per-axis override (U/S)
  :address-mode-v mirror-repeat                 ; per-axis override (V/T)
  :address-mode-w clamp-to-edge                 ; per-axis override (W/R; 3D / cube)
  :lod-min-clamp 0 :lod-max-clamp 8            ; mip level-of-detail window
  :max-anisotropy 4                            ; anisotropic filtering (see note)
  :compare less)                               ; makes it a comparison sampler
```

`:address-mode` sets all three axes at once; a per-axis `:address-mode-u/v/w`
overrides just that axis. Address modes are `clamp-to-edge`, `repeat`, or
`mirror-repeat`.

`:max-anisotropy` is an integer in `[1,16]`; **values > 1 require `linear` mag,
min, and mipmap filters** (WebGPU rejects the sampler otherwise). `:lod-min-clamp`
/ `:lod-max-clamp` are non-negative reals (defaults 0 and 32) and only matter for a
mipmapped texture. `:compare` (a `compare-function`: `never`, `less`, `equal`,
`less-equal`, `greater`, `not-equal`, `greater-equal`, `always`) turns the sampler
into a `sampler_comparison` — required for depth/shadow sampling.

### Pipeline Layouts

Every pipeline states its layout, because WebGPU requires one. `:layout auto`
**auto-derives** it from the WGSL, which is what most documents want.
To bind `@group(0)`, `@group(1)`, … to **distinct explicit layouts** — the only
way to pin per-group visibility that the shader alone doesn't determine — declare
`(bind-group-layout …)` forms, compose them in order with a `(pipeline-layout …)`,
and name it as the pipeline's `:layout`:

```sjon
(bind-group-layout :name bglColor
  (entry :binding 0 :visibility [fragment] (buffer :type uniform)))
(bind-group-layout :name bglXform
  (entry :binding 0 :visibility [vertex] (buffer :type uniform)))

(pipeline-layout :name pl :bind-group-layouts [bglColor bglXform])   ; @group 0, 1

(render-pipeline :name pipe :layout pl
  (vertex :module mod :entry vs)
  (fragment :module mod :entry fs (color-target :format bgra8unorm)))

(bind-group :name gColor :layout pipe :group 0
  (entry :binding 0 :buffer colorBuf))
(bind-group :name gXform :layout pipe :group 1
  (entry :binding 0 :buffer xformBuf))
```

`:bind-group-layouts` lists the `(bind-group-layout …)` at `@group` 0, 1, … in
order. `:layout` is one required key on both `(render-pipeline …)` and
`(compute-pipeline …)` — `GPUPipelineDescriptorBase.layout` is one required
member — and its value is either `auto` or the name of a `(pipeline-layout …)`,
never both and never neither. Bind groups take their per-group layout from the **pipeline**
(`:layout pipe :group N`), so each group resolves to
`pipeline.getBindGroupLayout(N)` — the matching entry of the explicit layout.

A BGL `(entry …)` models any of the four WebGPU binding-resource kinds, not just
buffers — the nested form picks the kind, and its enum fields are the WebGPU
spellings passed through verbatim. Exactly one per entry, as
`GPUBindGroupLayoutEntry` says: two resources or none is a located validation
error, not a binding chosen for you.

```sjon
(bind-group-layout :name bgl
  (entry :binding 0 :visibility [fragment] (buffer :type uniform))
  (entry :binding 1 :visibility [fragment] (sampler :type filtering))
  (entry :binding 2 :visibility [fragment]
    (texture :sample-type float :view-dimension 2d :multisampled false))
  (entry :binding 3 :visibility [compute]
    (storage-texture :format r32float :access read-write :view-dimension 2d)))
```

`(sampler :type)` is `filtering`/`non-filtering`/`comparison`;
`(texture :sample-type)` is `float`/`unfilterable-float`/`depth`/`sint`/`uint`;
`(storage-texture :access)` is `write-only`/`read-only`/`read-write`. In both
texture kinds `:view-dimension` takes the same `GPUTextureViewDimension`
spellings as a `(texture-view …)`'s `:dimension` (`1d`, `2d`, `2d-array`, `cube`, `cube-array`,
`3d`). The entry
types must match the WGSL binding they front, or WebGPU rejects the pipeline —
which the native oracle now reports as a nonzero exit rather than a blank frame.
See `examples/webgpu_bgl_resources.sjon`.

#### `:prune-unused` — one bind group, several variants

`:layout auto` keeps only the bindings a pipeline's **entry points statically
reach**. Two pipelines over one module therefore get two different layouts, and
a bind group written for the larger one desyncs from the smaller. WebGPU does
not warn about that: it aborts at the first `set_bind_group` with

```text
Number of bindings in bind group descriptor (2) does not match the number of
bindings defined in the bind group layout (1)
```

on whoever's machine loads the payload. `:prune-unused true` drops those entries
at compile time instead, so one description serves both:

```sjon
(shader-module :name code :code """
struct Cam { m: mat4x4f }
@group(0) @binding(0) var<uniform> cam: Cam;
@group(0) @binding(1) var<uniform> tint: vec4f;
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return cam.m * vec4f(f32(i), 0.0, 0.0, 1.0);
}
@fragment fn depthOnlyFs() -> @location(0) vec4f { return vec4f(1.0); }
@fragment fn litFs() -> @location(0) vec4f { return tint; }
""")
(buffer :name camBuf :size 64 :usage [uniform copy-dst])
(buffer :name tintBuf :size 16 :usage [uniform copy-dst])

(render-pipeline :name depthPipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry depthOnlyFs (color-target :format preferred-canvas-format)))
(render-pipeline :name litPipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry litFs (color-target :format preferred-canvas-format)))

; The same two entries against both layouts. Only the depth one prunes.
(bind-group :name depthGroup :layout depthPipe :group 0 :prune-unused true
  (entry :binding 0 :buffer camBuf)
  (entry :binding 1 :buffer tintBuf))
(bind-group :name litGroup :layout litPipe :group 0 :prune-unused true
  (entry :binding 0 :buffer camBuf)
  (entry :binding 1 :buffer tintBuf))
```

Each drop is a warning naming the slot and the pipeline, so pruning is never
silent. Three things to know:

- **It needs an auto-derived layout.** On a group whose `:layout` names an
  explicit `(bind-group-layout …)` there is nothing to prune against — that
  layout *is* the one being bound — and the key is a validation error rather
  than a no-op, because a key that reads as applied and did nothing is the
  failure this feature exists to prevent.
- **Pruning to nothing is refused.** A group that loses every entry either sits
  below the highest group index the pipeline reaches, where WebGPU still
  requires a bind group to be set, or above it, where it belongs out of the
  pass's `:bind-groups` list. Only you can say which, so the compiler asks.
- **The used-but-unbound check agrees with it.** That check asks whether the
  entry points *this pipeline* instantiates reach a binding, not whether any
  entry point of the module does — so what pruning removes is exactly what the
  check no longer demands. Before those two were aligned, the document above
  could not compile at all.

`examples/test_prune_unused.sjon` is the worked version.

### Derived bind groups: leave `:layout` out

`:layout` names the pipeline whose auto-derived layout a group is built
against, so a resource set that several pipelines share costs one form per
pipeline, identical but for that key. Leave the key out and the compiler
derives the groups: one GPU bind group per pipeline that binds the group
through a `render-pass`, `compute-pass` or `render-bundle`, each holding only
the entries that pipeline's entry points reach. The two `:prune-unused` groups
above become one form:

```sjon
(shader-module :name code :code """
struct Cam { m: mat4x4f }
@group(0) @binding(0) var<uniform> cam: Cam;
@group(0) @binding(1) var<uniform> tint: vec4f;
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return cam.m * vec4f(f32(i), 0.0, 0.0, 1.0);
}
@fragment fn depthOnlyFs() -> @location(0) vec4f { return vec4f(1.0); }
@fragment fn litFs() -> @location(0) vec4f { return tint; }
""")
(buffer :name camBuf :size 64 :usage [uniform copy-dst])
(buffer :name tintBuf :size 16 :usage [uniform copy-dst])

(render-pipeline :name depthPipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry depthOnlyFs (color-target :format preferred-canvas-format)))
(render-pipeline :name litPipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry litFs (color-target :format preferred-canvas-format)))

; One resource set. Each pass's pipeline decides what it becomes: one entry
; for depthPipe, two for litPipe.
(bind-group :name scene :group 0
  (entry :binding 0 :buffer camBuf)
  (entry :binding 1 :buffer tintBuf))

(render-pass :name depthDraw
  (color-attachment :view context-current-texture :clear-value [0 0 0 1] :load-op clear :store-op store)
  :pipeline depthPipe :bind-groups [scene]
  (draw :vertex-count 3))
(render-pass :name litDraw
  (color-attachment :view context-current-texture :load-op load :store-op store)
  :pipeline litPipe :bind-groups [scene]
  (draw :vertex-count 3))
(frame :name main :perform [depthDraw litDraw])
```

Written with two `:layout` groups and `:prune-unused`, this document compiles
to the same bytes. The derived groups are numbered in form order and then in
pipeline order, which is the order two authored groups, one per pipeline,
take, so nothing in the payload moves when you fold them.
`examples/test_derived_bind_groups.sjon` is the worked version; it is
`test_prune_unused.sjon` with one group, and the two traces are pinned equal.

The rules, each one a compile-time answer:

- **`:group` and `:pool` keep their meaning.** `:group` is the `@group` index
  the derived layout is picked at; `:pool N` reserves N ids for each pipeline.
- **A pipeline with an explicit `(pipeline-layout …)` cannot bind a derived
  group.** Its bind-group-layouts are the layout, so there is no reachable set
  to derive from, and pruning by reflection would drop entries they still
  demand. Name the `(bind-group-layout …)` as `:layout` instead, as the
  explicit arm always has.
- **`:prune-unused` on a derived group is refused as redundant.** The group is
  already pruned for every pipeline that binds it.
- **An instance that prunes to nothing is omitted or refused.** Above the
  highest group index the pipeline reaches, nothing is emitted and the pass
  sets nothing at that slot (a material group at `:group 1` that a depth
  pipeline never touches). At or below it, WebGPU requires an empty bind group
  to be set, which pngine does not build, so the document is refused; give
  that pipeline a binding at every group index up to its highest.
- **A bundle's list is dense.** Its `:bind-groups` reaches the wire as entry i
  at slot i, so an omitted instance cannot be skipped there. Remove the group
  from that bundle's list.
- **Two advisories under `validate`.** A derived group that no pass or bundle
  binds emits nothing and says so; an entry that no binding pipeline reaches
  is dropped from every instance and says so, because that is a typo's shape
  as often as a design's.

#### `:auto-uniforms` — synthesize the uniform buffers

The narrow compile-time inference this release ships. When a group's uniform
buffers are entirely implied by the shader, `:auto-uniforms true` writes the
ordinary `(buffer …)` and `(entry …)` forms for you:

```sjon
(shader-module :name code :code """
struct Cam { m: mat4x4f }
@group(0) @binding(0) var<uniform> cam: Cam;
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return cam.m * vec4f(f32(i), 0.0, 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(0.0, 0.0, 0.0, 1.0); }
""")
(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs (color-target :format preferred-canvas-format)))
; No (entry …): the reachable, unclaimed fixed-size uniform at (0, 0) becomes
; one buffer named auto_uniforms__g0_b0, sized 64 B, [uniform copy-dst].
(bind-group :name scene :group 0 :auto-uniforms true)
(render-pass :name draw
  (color-attachment :view context-current-texture :clear-value [0 0 0 1] :load-op clear :store-op store)
  :pipeline pipe :bind-groups [scene]
  (draw :vertex-count 3))
(frame :name main :perform [draw])
```

The derivation is complete only for that narrow case, and the rules say so:

- **One fixed-size uniform per reflected slot.** The group/binding identity
  names the buffer (`auto_uniforms__g<group>_b<binding>`), the reflected struct
  layout gives its exact size, and the usage is `[uniform copy-dst]`. Host
  reflection comes from the same buffer, so `setUniform` addresses the fields
  as usual.
- **Explicit entries win.** An `(entry …)` claims its slot before inference
  runs; the inferred form never declares that slot twice. The rest of the
  group still infers.
- **All-or-nothing.** A reachable unclaimed storage buffer, texture, sampler,
  runtime-sized array or name collision refuses with a named code instead of
  guessing. Two pipelines that need different layouts at one slot refuse as
  `auto_uniforms_layout_conflict` — including variants that agree on size but
  differ in alignment or member layout; a slot that resolves to more than the
  compiler's 8-way destination join refuses as `auto_uniforms_join_cap`, and
  the message names the slot, the destinations and the cap. Handle reach is
  cross-checked against the WGSL text's `@group`/`@binding` declarations and
  the entry's call graph, because reflection's per-entry resource list is not a
  guarantee for texture/sampler sampling-builtin arguments.
- **Pure emitter inference, and proven only where tested.** `:auto-uniforms` is
  a key on the core `(bind-group …)` form and has no lowering hook, so it is
  not a sugar-tier ledger row; `zig build test-core` classifies
  `examples/inferred_uniforms.sjon` as core explicitly (it compiles
  byte-identically with the lowering registry empty). The byte-identity claim
  is pinned to six shapes, each against its `_hand.sjon` twin: the narrow
  single slot, the explicit-claim escape hatch, two fully inferred slots in
  one group, one slot shared by two pipelines, a struct whose `@align` forces
  padding, and one slot reached by the vertex and fragment stages of one
  module. It is **not** a general property of arbitrary hand authoring —
  inference sorts slots by binding while authored buffers retain form order —
  and no other shape claims bytes. A runtime-sized array member in a uniform
  block is refused as `auto_uniforms_unfixed_size`; the rest of the refusals
  live in `examples/invalid/`.

### Vertex Input Layout

A `(vertex …)` stage that reads vertex buffers declares their layout with one
`(vertex-buffer …)` child per bound slot, in slot order, each holding its
`(attribute …)` children:

```sjon
(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vertMain
    (vertex-buffer :array-stride 40
      (attribute :shader-location 0 :offset 0  :format float32x4)
      (attribute :shader-location 1 :offset 16 :format float32x4)
      (attribute :shader-location 2 :offset 32 :format float32x2)))
  (fragment :module code :entry fragMain
    (color-target :format preferred-canvas-format)))
```

| Key                | Form            | Notes                                          |
| ------------------ | --------------- | ---------------------------------------------- |
| `:array-stride`    | `vertex-buffer` | Bytes between elements; multiple of 4          |
| `:step-mode`       | `vertex-buffer` | `vertex` (default) or `instance`               |
| `:shader-location` | `attribute`     | The `@location(N)` it feeds                    |
| `:offset`          | `attribute`     | Byte offset within one element                 |
| `:format`          | `attribute`     | `float32x4`, `uint32`, … (GPUVertexFormat)     |

Ordering is positional: the first `(vertex-buffer …)` is slot 0 and pairs with
the first entry of the render pass's `:vertex-buffers [...]` list. The strides
and offsets are not derived from the WGSL — a mismatch between `:array-stride`
and the real packing yields garbled geometry rather than a compile error.

Omit the `(vertex-buffer …)` children entirely for pipelines that generate
their vertices from `@builtin(vertex_index)` (the fullscreen-quad and
`(pass …)` cases).

See `examples/rotating_cube.sjon` (interleaved) and `examples/boids.sjon`
(`:step-mode instance` for per-instance data).

### Fragments and imports (`(wgsl …)`)

Shader code repeats. Across the corpus `fn perspective` is written 37 times and
`fn hash` 20 times, and single documents restate a struct across their own
modules. A **fragment** is a named piece of WGSL that exists only to be
imported:

```sjon
(wgsl :name noise :code """
fn hash(p: vec2f) -> f32 { return fract(sin(dot(p, vec2f(12.9898, 78.233))) * 43758.5453); }
fn vnoise(p: vec2f) -> f32 {
  let i = floor(p); let f = fract(p);
  let u = f * f * (3.0 - 2.0 * f);
  return mix(mix(hash(i), hash(i + vec2f(1.0, 0.0)), u.x),
             mix(hash(i + vec2f(0.0, 1.0)), hash(i + vec2f(1.0, 1.0)), u.x), u.y);
}
""")
(shader-module :name art :imports [noise] :code """
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return vec4f(vnoise(vec2f(f32(i))), 0.0, 0.0, 1.0);
}
@fragment fn fs(@builtin(position) c: vec4f) -> @location(0) vec4f {
  return vec4f(vnoise(c.xy * 0.01), 0.0, 0.0, 1.0);
}
""")
```

A fragment is **not a GPU object**. It has no bytecode, no data blob and no
`GPUShaderModule`. What reaches WebGPU is the **assembled module**: every
fragment the root imports, transitively, in dependency order, each exactly once,
followed by the root's own text. Validation, `(constant …)` substitution,
minification and reflection all run once over that whole text, which is why
`--minify`'s renames stay consistent across fragment boundaries and why
dead-code elimination drops the fragment functions a root never calls. That
whole-module minifier is not composition hygiene.

Fragments share **one module-scope declaration namespace**, not one scope per
fragment. Two distinct fragment instances declaring the same name are a
composition collision even when their text is identical; text equality is not
declaration identity, and the assembler never deduplicates it. Composition
refuses a collision in which a root, sibling or dependency uses the spelling,
or in which the name is a `:requires` hole, an entry point, a binding, an
override, a struct/alias or a module-scope `var`, and it names both declaration
origins. A non-root function or `const` whose parsed references are all
confined to its own fragment instance may instead be renamed to a deterministic
fragment-scoped name (`hash_a`, `hash_b`) so independent private helpers
compose. See plan 13 for the exact privacy rule.

A fragment carries exactly one of `:code`, `:file` or `:package`, and may import
others (unless it is a `:package` entry, which owns its own imports):

| Key | Meaning |
| --- | --- |
| `:name` | The name other forms write in their `:imports`. |
| `:code` | Inline WGSL. Exactly one of `:code`, `:file` or `:package`. |
| `:file` | A path to a `.wgsl` file, relative to the compile root (a package manifest's own `file` is relative to that package root). |
| `:package` | An installed package export, e.g. `"@example/noise"` or `"@example/noise/math"`. Exactly one of `:code`, `:file` or `:package`; it owns its transitive imports and holes. |
| `:imports` | Fragments assembled ahead of this one. The whole declared fragment graph must be acyclic — an unreached cycle is refused too; at most 64 per form. |
| `:requires` | WGSL names this fragment uses but does not declare. `validate` checks the list against the fragment's own text, both ways. |

`(shader-module …)` gains `:imports` and the same `:code` / `:file` choice;
`(pass …)` gains `:imports`.

#### Holes: one fragment, several instances

WGSL does not care what order module-scope declarations appear in, so an
assembled module is one unit and a fragment may **call something it does not
define**. The importing module supplies it. That is how one library serves
several variants without any WGSL extension:

```sjon
(wgsl :name fbm :requires [noise2] :code """
fn fbm(p: vec2f) -> f32 {
  var sum = 0.0; var amp = 0.5; var q = p;
  for (var i = 0; i < 5; i = i + 1) { sum = sum + amp * noise2(q); q = q * 2.0; amp = amp * 0.5; }
  return sum;
}
""")
(wgsl :name valueInstance :code """
fn noise2(p: vec2f) -> f32 { return fract(sin(dot(p, vec2f(12.9898, 78.233))) * 43758.5453); }
""")
(shader-module :name valueArt :imports [valueInstance fbm] :code """
@fragment fn fs(@builtin(position) c: vec4f) -> @location(0) vec4f {
  return vec4f(fbm(c.xy * 0.01), 0.0, 0.0, 1.0);
}
""")
```

`:requires` is optional but worth writing: it names the holes, so a module that
forgets one is told which fragment wanted it, instead of getting an unresolved
identifier pointing into assembled text nobody wrote.

The list is checked, not trusted. `pngine validate` validates each fragment on
its own (with its imports, before any module assembles it) and reads the names
wgslender cannot resolve on the fragment's lines; those are its holes. A listed
name that is not a hole warns (it is unused, or the fragment or one of its
imports declares it); a hole that is not listed warns, at its first use. Both
are advisory and `validate`-only, like the rest of the lint channel: `compile`
and `render` never run the check, and `--strict` turns either into exit 1.

**Every hole must be filled, whether or not it is reached.** Validation runs
before dead-code elimination, so a fragment's unused function still has to
resolve. Splitting a library finely is how you avoid carrying a declaration only
to satisfy a function you never call. The optional `:requires` list is advisory
documentation, not a visibility or export contract: it cannot prove which
same-named supplier an external reference meant, which is why a collision
touching a hole refuses rather than choosing one.

#### Rules

- **Fragments declare no entry points.** No `@vertex`, `@fragment` or
  `@compute` in a `(wgsl …)`. Two roots importing one fragment would each
  declare that stage, and a `(pass …)` decides what kind of pass it is by
  reading its own body, which never sees fragment text.
- **A fragment imported by a `(pass …)` declares no bindings.** The pass
  prelude numbers `@group(0)` itself — uniforms, sampler, one texture per prior
  pass, the data buffers — so a fragment's `@group`/`@binding` variable has
  nowhere to be bound. The same fragment is fine under a `(shader-module …)`,
  whose bind groups you write yourself.
- **Feature detection reads the pass body only.** A fragment that mentions
  `pngine.time` does not make the prelude declare the uniform; the assembled
  module then fails validation with an ordinary unresolved-identifier error.
  Mention `pngine` in the pass's own `:code`.
- **Every declared fragment graph is acyclic**, whether or not a shader module
  reaches every fragment. A cycle a module reaches is refused at that module's
  `:imports`; a cycle no module reaches is refused at the closing fragment's
  `:imports` and says it is unreachable. Each fragment appears once per
  assembled module, and a name that no `(wgsl …)` declares is a cross-reference
  error.
- **Fragments share the document's namespace**, so a fragment named like a
  buffer is a duplicate declaration.

#### File-backed fragments

`:file` reads a plain `.wgsl` file through the compile's file resolver. It is
ordinary WGSL — nothing pngine-specific, no extension — so it opens in any editor
and pastes into any other tool:

```text
(wgsl :name mesh :file "./lib/mesh.wgsl" :imports [camera])
(shader-module :name lit :file "./lit.wgsl" :imports [mesh])
```

Paths are relative to the **compile root** (the input file's directory, or the
cwd for piped source), not to an imported document that happens to contain the
form, and may not climb out of it. The exception is a file named by a package
manifest: that path is package-root-relative. In the browser there is no
filesystem: the host supplies the bytes, and the compiler reports every file it
is missing at once — see `compileWithLoader` in the npm package.

A path the compile cannot read is a located error with a stable `code`, and a
compile that fails under `--manifest` prints a machine-readable attempt record
naming the path and the form that asked for it — see
[A file the compile could not read](#a-file-the-compile-could-not-read).

#### Installed packages (`(wgsl :name … :package "…")`)

A package is a directory with one `pngine.package.json` at its root. The
manifest is strict, data-only JSON; unknown keys, duplicate keys and malformed
paths are refused rather than ignored:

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
    "@example/base": {
      "version": "1.0.0",
      "integrity": "sha256-<64 lowercase hex>"
    }
  }
}
```

`format` is exactly `1`; `name`, `version`, `exports` and `fragments` are
required. `version` is one exact semantic version, never a range. An export key
is `.` or `./subpath`; its value names a declared fragment. An import object is
exactly `{ "fragment": "local-key" }` or `{ "package": "declared-dependency" }`.
A dependency version is exact; its `integrity` expectation may be omitted during
local development, and the resolver always computes and reports the actual
digest. `requires` keeps its hole meaning; it is not a dependency spelling.

A consumer names the export, and the manifest entry supplies the transitive
fragment graph:

```text
(wgsl :name noise :package "@example/noise")
(shader-module :name main :imports [noise] :file "./main.wgsl")
```

The locator is the v1 CLI locator: from the importing document's directory (the
compile root for the root document, the package root for a package dependency),
search `<context>/node_modules/<name>/pngine.package.json`, then the same
`node_modules` directory at each lexical ancestor up to and including the
compile root, nearest first. It never searches above the compile root, never uses
a global package table, and never fetches a URL. Names and files are read through
the same resolver as every other `:file`, so the lexical and symlink refusals
still apply.

An instance is identified by `(name, exact version, computed sha256 content
digest)`. The digest covers a canonical JSON encoding of the manifest plus every
declared fragment file. The same triple reached twice is one instance; the same
name and version with different content is an integrity conflict. v1 preserves
different versions as distinct instances but refuses two versions of one package
name reaching the same assembled shader root (separate roots may use different
versions). A package dependency cycle is refused with the package chain. The
resolved instance set and package-qualified dependency paths are in the
compile report (`validate --json` carries a `packages` array), never in the
shipped payload.

Selecting a package export selects a **fragment graph**; it does not mark that
package's individual WGSL functions or `const`s public or private. Privacy is a
property of one assembled root's reference analysis — the same package
declaration can be private in one root and externally referenced in another. No
manifest field currently supplies a visibility contract, and a same-name
collision between two packages refuses with both package identities and source
paths unless every declaration is a proven fragment-private function/`const`.

### Extending a document (`(import …)`)

A `(wgsl …)` fragment shares shader text between documents. `(import …)` shares
the **forms**: it compiles another `.sjon` document ahead of this one, so a
program that differs from another only in a value, or in one fragment, does
not copy the rest.

The imported document is written to be extended — it names the knob as a
`(define …)` with a default, and reads it wherever the value is used:

```sjon
(define :name SHADOW_SIZE :value 256)
(texture :name shadowMap :size [SHADOW_SIZE SHADOW_SIZE]
  :format depth32float :usage [render-attachment texture-binding])
```

and the extending document is the import plus its rebindings, which are
children of the import itself:

```text
(import :file "./shadow_scene.sjon"
  (define :name SHADOW_SIZE :value 1024))
```

A `(wgsl …)` fragment is rebound the same way. Where the imported document
keeps a function in a fragment of its own, the importer supplies another body:

```sjon
(import :file "./pass_acid_cubes.sjon"
  (wgsl :name cellDist :code """
  fn cellDist(d_star: f32, d_wall: f32) -> f32 {
    return min(d_star, d_wall);
  }
"""))
```

Every module that `:imports` that fragment in the imported document now
assembles the importer's text in its place. `examples/pass_acid_lattice.sjon`
is exactly this: its twin with one function swapped, and nothing copied.

Rules, all of them:

- **The imported forms come first**, then this document's own. Cross-references
  resolve across the whole composition, exactly as they do inside one file.
- **Only a consumed form may be rebound: `(define …)` and `(wgsl …)`.** Both
  lower to nothing and emit nothing, so rebinding one changes a value or a
  fragment's text and moves no byte of anything else. Everything else is
  shared as written. Re-declaring an imported `(texture …)` is not an
  override, it is two forms with one name, and the validator refuses it as
  `duplicate_cross_ref_target`; writing one inside the import is refused
  against the schema.
- **A rebound name must be declared by the imported document, under the same
  head.** A misspelt one is refused rather than silently ignored, and a
  `(wgsl :name N …)` does not rebind a `(define :name N …)`, which is what
  makes the rebinding safe to write.
- **A control's default is a limit, not a hole.** `(control …)` is not a
  consumed form, so `(import …)` cannot rebind its `:default`. A variant that
  starts in another scene either sets the control from the host, or the base
  document puts the value in a `(define …)` and uses that name in the
  control's `:default` — a `(define …)` IS rebindable, so the second spelling
  works today. Rebinding the control form itself is deferred (frame-program
  §14).
- **Imports are transitive**, a document is composed at most once however many
  paths reach it, and a cycle is refused.
- **Paths are relative** to the compile's root and may not climb out of it, the
  same rule every other `:file` follows. In the browser there is no filesystem:
  the host supplies each document's bytes, and because an import is found by
  parsing, a document that imports a document that imports something takes one
  fetch round per level.
- The imported document still compiles on its own. Its defines have defaults,
  so it is a program, not a template.

The payload is the one the imported document would have produced, with the
value or the fragment changed: neither a define nor a fragment has an emission
position (a fragment's place in a module comes from `:imports` order, never
from where the form sits), so rebinding one moves nothing and renames nothing.

### Pipeline-overridable constants (`(constant …)`)

A WGSL `override` declaration is a value supplied when the pipeline is created.
pngine resolves it at **compile time** instead: `(constant …)` substitutes the
value into the shader text, turning the `override` into a `const` before the
module is validated, minified and shipped.

```sjon
(define :name GROUP :value 64)
(shader-module :name code :code """
override QUALITY: u32 = 1u;
override SCALE: f32;
override WG: u32 = 64u;
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  return vec4f(f32(i) * SCALE, f32(QUALITY), 0, 1);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(SCALE, 0, 0, 1); }
@compute @workgroup_size(64) fn cs(@builtin(global_invocation_id) id: vec3u) {
  _ = id.x / WG;
}
""")
(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs
    (constant :name QUALITY :value 3))
  (fragment :module code :entry fs
    (color-target :format bgra8unorm)
    (constant :name SCALE :value 0.5)))

(compute-pipeline :name cp :layout auto
  (compute :module code :entry cs
    (constant :name WG :value (* GROUP 1))))
```

`:value` is an ordinary numeric slot, so it takes a literal, a bounded
expression over `(define …)` constants, or a bare define name — `GROUP` and
`(* GROUP 1)` both work.

Because the value is substituted, an `override` with no default — which no
runtime can create a pipeline for, and which pngine rejects outright — becomes
authorable:

```
override SCALE: f32;    ; alone: "declares no default", a compile error
                        ; with (constant :name SCALE :value 0.5): fine
```

Four rules, all enforced at compile time:

- The name must be a real `override` in that stage's module. A typo is an error,
  not a silently ignored key.
- The value must fit the override's **declared WGSL type**: a fractional value
  for a `u32`/`i32`, or anything but 0/1 for a `bool`, is rejected. The schema
  cannot check this — the width lives in the shader.
- An `@id(N)`-annotated override is still named by its **identifier**. The
  numeric id is a runtime key, and no value reaches a runtime here.
- Constants are written per stage (mirroring `GPUProgrammableStage.constants`)
  but applied per **module**. Two stages specialising one module's override
  differently is an error; restating the same value on both is fine. Two
  *modules* may of course differ, which is what makes an `override` in a
  shared fragment useful: each importing module fixes it at its own value,
  because each assembles its own text.
- A `(pass …)` has no stage form to write these on, so it takes `(constant …)`
  children directly and the sugar forwards them; see
  [`(pass …)` Sugar](#pass--sugar-shorthand-for-shader-art).
- Turning an `override` into a `const` does **not** remove an untaken branch.
  Dead-code elimination works by reachability from entry points, not by folding
  conditions, so `if (QUALITY > 1u)` keeps both arms. What specialisation buys
  is a fixed value and a name the whole-module minifier may later shorten; that
  is not permission for composition hygiene to rename an authored override
  before `(constant :name …)` resolution. To drop code, put the variants in
  different fragments and import the one you want.

Specialisation is why `@workgroup_size(WG)` is worth doing this way: with `WG`
resolved, the reflected workgroup size is a real number again, so the
dispatch-grid and device-limit checks work instead of being skipped.

### Primitive State

`(primitive …)` mirrors `GPUPrimitiveState`. Beyond `:topology`, `:cull-mode`,
and `:front-face`, two fields cover the rest of the descriptor:

```sjon
(render-pipeline :name strip :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs (color-target :format bgra8unorm))
  (primitive :topology triangle-strip :strip-index-format uint32 :unclipped-depth true))
```

- `:strip-index-format` (`uint16` / `uint32`) — the index byte-width WebGPU needs
  when `(draw-indexed …)` runs under a **strip** topology (`triangle-strip` /
  `line-strip`); it selects the primitive-restart value. Omit it for list
  topologies and non-indexed draws — and that is checked both ways now. Under a
  list topology the key does not exist at all: the schema declares it inside
  `(variant :when [triangle-strip line-strip] …)`, so writing it there is an
  `unknown_key` at validation (WebGPU would ignore it). The other way is the
  emitter's, because it crosses two forms: an indexed draw in a pass whose
  pipeline is a strip without it is an error too (WebGPU rejects the draw).
- `:unclipped-depth` (boolean) — disables depth clipping, clamping fragments to
  `[0, 1]` instead of discarding them (shadow casters, depth pre-passes). It needs
  the `depth-clip-control` device feature, which both the browser runtime and the
  native renderer request **opportunistically** (only when the adapter advertises
  it), so a pipeline that sets it renders wherever the GPU supports it.

Both are emitted into the pipeline descriptor only when authored — a plain
`(primitive …)` stays byte-identical to before.

### Blending & the blend constant

A fragment `(color-target …)` carries an optional `(blend …)` mirroring
`GPUBlendState` — a `(color …)` and an `(alpha …)` component, **both required**
(a `(blend …)` with only one is a validation error), each with
`:src-factor`, `:dst-factor`, and `:operation` (the WebGPU spellings, e.g.
`src-alpha`, `one-minus-src-alpha`, `add`). Omit `(blend …)` for opaque targets.

When a factor is `constant` or `one-minus-constant`, the constant colour itself
is render-pass state, set with `:blend-constant [r g b a]` (four floats, default
`[0 0 0 0]`):

```sjon
(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs
    (color-target :format preferred-canvas-format
      (blend
        (color :src-factor constant :dst-factor one-minus-constant :operation add)
        (alpha :src-factor one :dst-factor zero :operation add)))))

(render-pass :name draw
  (color-attachment :view context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  :pipeline pipe
  :blend-constant [0.9 0.4 0.1 1.0]              ; consumed by the constant factors
  (draw :vertex-count 3))
```

Both the authored blend state and `:blend-constant` execute on every non-`mini`
tier (the `mini` pNGf tier refuses a payload that sets a blend constant at
write). See `examples/webgpu_blend_constant.sjon`.

A `(color-target …)` also takes `:write-mask`, the per-channel colour write mask:
either an integer bitmask (`R=1 G=2 B=4 A=8`, so `5` writes red and blue) or the
symbol `all` (15, the WebGPU default). `:write-mask 0` writes no colour at all —
the idiom for a depth-only or occlusion pre-pass that still needs a fragment
stage, as in `examples/webgpu_a_buffer.sjon`.

**`:load-op` and `:store-op` are required.** WebGPU gives neither a default, on
purpose: whether a pass clears its target or draws over what is already there is
not something a renderer should guess. A first pass usually wants
`:load-op clear :store-op store`; a pass compositing over an earlier one wants
`:load-op load`.

**Clear-value precision**: `:clear-value` channels travel as f32 per channel, so
they arrive as authored — including values outside `[0,1]`, which are legal
WebGPU on a float target. They used to be quantized to 8-bit UNorm and clamped,
which is invisible on an 8-bit canvas (the round trip is the identity there) and
wrong the moment a pass clears an `rgba16float` attachment.

### Depth and Stencil

Two forms, on opposite sides of the pipeline/pass split. `(depth-stencil …)` is
**pipeline** state — how this pipeline tests and writes depth and stencil.
`(depth-stencil-attachment …)` is **pass** state — which texture it tests against and
what happens to it at the pass boundary.

```sjon
(texture :name depthTex :size canvas :format depth24plus-stencil8
  :usage [render-attachment])

(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs (color-target :format bgra8unorm))
  (depth-stencil :format depth24plus-stencil8
    :depth-write-enabled true :depth-compare less
    (stencil-front :compare always :pass-op replace)
    (stencil-back :compare always :pass-op keep)))

(render-pass :name draw
  (color-attachment :view context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  (depth-stencil-attachment :view depthTex
    :depth-clear-value 1.0 :depth-load-op clear :depth-store-op store
    :stencil-clear-value 0 :stencil-load-op clear :stencil-store-op store)
  :pipeline pipe :stencil-reference 1
  (draw :vertex-count 3))
```

`:format` is **required** — it names the depth/stencil attachment format this
pipeline renders to, and WebGPU requires it. The rest are optional and emitted
only when authored: `:depth-write-enabled`, `:depth-compare` (a
`GPUCompareFunction`: `less`, `equal`, `always`, …),
`:stencil-read-mask` / `:stencil-write-mask`
(default `0xFFFFFFFF`), and the three depth-bias fields
`:depth-bias` / `:depth-bias-slope-scale` / `:depth-bias-clamp` (constant and
slope-scaled offsets that kill shadow-map acne; triangles only, default 0).

Per-face stencil state is positional: `(stencil-front …)` for front-facing
primitives and `(stencil-back …)` for back-facing ones, each taking `:compare`
plus `:fail-op`, `:depth-fail-op` and `:pass-op` (`keep`, `replace`, `zero`,
`invert`, `increment-clamp`, …). **The two faces are independent**: an
unauthored face takes the spec default (compare `always`, all ops `keep`), *not*
a copy of the other one. Which face a triangle uses follows its winding under
`(primitive :front-face …)`, so a mask that works on one face does nothing on
the other — see `examples/test_stencil.sjon` (front) and
`examples/test_stencil_back.sjon` (back). The reference value the compare and
`replace` use is pass state, `:stencil-reference`, not pipeline state.

`(depth-stencil-attachment …)` takes `:view` — the depth `(texture …)` or a
`(texture-view …)` selecting one mip level and one array layer (the canvas is
not a depth attachment; the depth form has its own union) — plus independent
load/store pairs for each aspect: `:depth-clear-value` (must be in `[0,1]`),
`:depth-load-op` (`clear` / `load`), `:depth-store-op` (`store` / `discard`),
and `:stencil-clear-value`, `:stencil-load-op`, `:stencil-store-op`.

**Each aspect's op pair is required exactly when the view's format carries that
aspect, and rejected when it does not.** A `depth24plus` view takes the depth
pair and no stencil ops; a `stencil8` view takes the stencil pair and no depth
ops; a `depth24plus-stencil8` view takes both pairs, because an attachment
cannot leave half of its own format unaddressed. WebGPU defaults none of the
four, so a pass that does not say whether it clears or loads is a pass whose
depth depends on what was left in the texture.

**A clear value belongs with a `clear`.** `:depth-clear-value` is required when
`:depth-load-op` is `clear` — `depthClearValue` has no spec default either, so
an omitted one used to mean PNGine picked the depth every fragment tests
against. And stating any clear value beside a `load` is an error rather than
inert input: WebGPU never reads it, so the document would be saying something
that does not happen. Both directions hold for the colour `:clear-value` and
the stencil pair too, with one exception — a colour attachment that clears may
omit `:clear-value`, because `clearValue` *does* have a spec default
(transparent black).

### Multisampling (MSAA)

`(multisample …)` is pipeline state mirroring `GPUMultisampleState`. Its
`:count` must equal the `:sample-count` of every attachment texture the pipeline
renders to, and the multisampled colour attachment resolves to the canvas
through `:resolve-target`:

```sjon
(texture :name msaaTex :size canvas :format bgra8unorm
  :sample-count 4 :usage [render-attachment])

(render-pipeline :name pipe :layout auto
  (vertex :module code :entry vs)
  (fragment :module code :entry fs (color-target :format bgra8unorm))
  (multisample :count 4))

(render-pass :name draw
  (color-attachment :view msaaTex :resolve-target context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op discard)
  :pipeline pipe
  (draw :vertex-count 3))
```

`:count` is 1 (default, no MSAA) or 4. `:mask` is the sample coverage bitmask
(default `0xFFFFFFFF`), and `:alpha-to-coverage-enabled` derives coverage from
fragment alpha instead — it requires `:count` > 1. `:store-op discard` on the
multisampled view is the normal choice: the resolved single-sample image is the
output, so keeping the 4× buffer costs bandwidth for nothing. See
`examples/simple_triangle_msaa.sjon` and `examples/alpha_to_coverage.sjon`.

### Draw Calls

A render pass draws through four heads: `(draw …)`, `(draw-indexed …)`, and
their indirect twins `(draw-indirect …)` / `(draw-indexed-indirect …)` (next
section). All four are positional children of the `(render-pass …)`. For the
direct pair, beyond the required count every key defaults the WebGPU way and
is emitted only when authored:

```sjon
(render-pass :name draw
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  :pipeline pipe :vertex-buffers [verts] :index-buffer indices
  (draw-indexed :index-count 36 :instance-count 4
                :first-index 0 :base-vertex 0 :first-instance 0))
```

- `(draw …)`: `:vertex-count` (required), `:instance-count` (default 1),
  `:first-vertex` (default 0, an offset into the vertex buffers **in vertices**),
  `:first-instance` (default 0).
- `(draw-indexed …)`: `:index-count` (required), `:instance-count`,
  `:first-index` (an offset **in indices**), `:base-vertex` (added to each index
  before vertex lookup; signed), `:first-instance`. It needs the pass's
  `:index-buffer`.
- `(draw-indirect …)` / `(draw-indexed-indirect …)`: no counts in the document
  at all; `:buffer` and `:offset` name GPU-written arguments instead. See the
  next section.

Instancing reads per-instance attributes from a vertex buffer declared
`:step-mode instance` — see the Vertex Input Layout section above.

A pass may issue **several** draws, and they run in the order they are written:
a render pass records a command stream, so binding the state once and drawing
the parts is the normal way to draw a scene. `(occlusion-query …)` brackets
count as draws and take their place in the same order.

```sjon
(render-pass :name scene :pipeline pipe
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  :vertex-buffers [verts] :index-buffer indices
  (draw-indexed :index-count 2976)
  (draw :vertex-count 3)
  (draw :vertex-count 3 :first-vertex 3))
```

PNGine used to emit exactly one draw per pass, chosen by a fixed priority over
the four draw heads rather than by document order, so the second and later ones
were dropped in silence. See `examples/test_multi_draw.sjon`.

### Indirect Draws and Dispatch

The draw or dispatch counts can come from a GPU-written argument buffer
instead of the document, which lets a compute pass decide how much geometry
the frame draws. `(draw-indirect :buffer :offset)` reads a
`GPUDrawIndirectArgs` (4×u32: vertexCount, instanceCount, firstVertex,
firstInstance); `(draw-indexed-indirect :buffer :offset)` reads a
`GPUDrawIndexedIndirectArgs` (5×u32) and needs the pass's `:index-buffer`; a
compute pass's `(dispatch-indirect :buffer :offset)` reads a
`GPUDispatchIndirectArgs` (3×u32) instead of the literal counts a
`(dispatch …)` carries. The same two keys every time: `:buffer` names a buffer
with `indirect` usage, and `:offset` (default 0) is a byte offset that WebGPU
requires to be a multiple of 4. All three are commands like their direct
counterparts, so a pass may issue several, and render bundles admit the draw
pair too.

```sjon
(buffer :name drawArgs     :size 16 :usage [storage indirect])   ; 4×u32
(buffer :name dispatchArgs :size 12 :usage [storage indirect])   ; 3×u32

(render-pass :name draw
  ; …
  (draw-indirect :buffer drawArgs))          ; :offset defaults to 0

(compute-pass :name step :pipeline cp :bind-groups [g]
  (dispatch-indirect :buffer dispatchArgs))           ; :offset defaults to 0
```

See `examples/webgpu_indirect_draw.sjon` and `webgpu_indirect_dispatch.sjon`
(a seed compute pass writes the args, the indirect pass reads them), and
`examples/webgpu_marching_cubes.sjon` for the pattern at scale: its compute
pipeline counts the indices it emitted and writes the argument buffer a
`(draw-indexed-indirect …)` then reads, every frame. All three indirect forms
execute on the viewer, `--html`, and native tiers; the `mini` (pNGf) tier
refuses them at write.

### Viewport, Scissor and Render Bundles

A `(render-pass …)` carries three more pieces of optional state and one
alternative to inline drawing:

```sjon
(render-pass :name draw
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  :pipeline pipe
  :viewport [0 0 256 256]          ; [x y w h] or [x y w h minDepth maxDepth]
  :scissor-rect [64 64 128 128]    ; [x y w h] in integer pixels
  :stencil-reference 1
  (draw :vertex-count 3))
```

`:viewport` accepts four numbers (`minDepth`/`maxDepth` default to 0 and 1) or
all six. `:scissor-rect` discards fragments outside the rectangle.
`:stencil-reference` is the value the pipeline's stencil `:compare` tests
against and `replace` writes.

A `(render-bundle …)` pre-records a pipeline plus its buffers, bind groups and
one draw, and a pass replays it through `:execute-bundles` instead of declaring
an inline pipeline and draw:

```sjon
(texture :name depthTex :size canvas :format depth24plus :usage [render-attachment])

(render-bundle :name bundle :pipeline pipe
  :color-formats [bgra8unorm] :depth-stencil-format depth24plus :sample-count 1
  :vertex-buffers [verts] :bind-groups [g]
  (draw :vertex-count 3 :instance-count 1))

(render-pass :name draw
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  (depth-stencil-attachment :view depthTex
    :depth-clear-value 1.0 :depth-load-op clear :depth-store-op store)
  :execute-bundles [bundle])
```

`:color-formats`, `:depth-stencil-format` and `:sample-count` record the
attachment shape the bundle is compatible with. Together they are WebGPU's
`GPURenderPassLayout`, and three things have to agree on it: the bundle states
it, the `:pipeline` it records derives one from its color targets, depth-stencil
state and multisample count, and the replaying pass derives one from its
attachments. Any disagreement between the three is a compile error, and each is
checked where it is written.

Two of those are easy to miss because the value is not in the form you are
reading. A pass never states its formats or its sample count: WebGPU takes them
from the attachments' textures, so a bundle can lose to a `(texture …)` three
forms away. And an omitted `:sample-count` is 1, so a bundle that says nothing
disagrees with a 4-sample pipeline.

`:color-formats` holds color formats only, and `:depth-stencil-format` a depth
or stencil one. A depth format in the color list is not a way to record a
depth-only bundle; it is rejected on the spot.

`:color-formats` is **required** and needs at least one entry, matching
`GPURenderPassLayout.colorFormats`. Write `[preferred-canvas-format]` for a
bundle replayed into a pass that draws to the canvas. It used to be optional,
and an omitted list left the runtime to guess the canvas format for you, which
is right until the bundle targets an offscreen texture and wrong silently.

The recorded draw is a `(draw …)` or `(draw-indexed …)` child — the same two
forms a render pass issues, with the same keys — and a bundle records exactly
one. See `examples/webgpu_render_bundles.sjon`.

### Canvas configuration

An optional singleton `(canvas …)` form configures how the canvas composites
with the page:

```sjon
(canvas :alpha-mode premultiplied)    ; opaque | premultiplied (default opaque)
```

`opaque` ignores the alpha channel — cheaper compositing, no fringe artifacts
on colored pages — and is the default, as `GPUCanvasConfiguration.alphaMode`.
`premultiplied` blends the canvas with the page, so a transparent clear lets
the page show through; `examples/pngine_background.sjon` is the worked case.

Only the deviation costs anything. The value rides a PNGB header flag that is
CLEAR for `opaque`, so a document that says nothing and a document that says
`opaque` compile to the same bytes; the pNGf (`mini`) export mirrors the flag in
its flags byte, and `--html` emits a second `configure()` only when it is set.
Native `--frame` renders offscreen and ignores alpha-mode entirely.

### Device limits

By default a payload runs against WebGPU's **default** device limits. Some
shaders need more — most commonly a compute entry whose `@workgroup_size`
exceeds the default `maxComputeWorkgroupSizeX` / `maxComputeInvocationsPerWorkgroup`
(both 256). Declare the raised limits with a single top-level `(limits …)` form
(one per document); each key is the WebGPU limit name in **kebab-case** and takes
a non-negative integer:

```sjon
(limits
  :max-compute-workgroup-size-x 512
  :max-compute-invocations-per-workgroup 512)

(shader-module :name code :code """
@compute @workgroup_size(512, 1, 1) fn main() { /* … */ }
""")
```

Without the form the compiler **rejects** `@workgroup_size(512)` (it exceeds the
default cap) — the same message you would otherwise only hit as an unexplained
pipeline-creation failure at load time.

Authored limits are **requirements**, not hints (unlike device *features*, which
are requested opportunistically). They are passed verbatim to `requestDevice`'s
`requiredLimits` on the viewer and `--html` tiers and to the native `--frame`
renderer; an **unsatisfiable** limit fails **loudly** — `requestDevice` rejects
(surfaced via the worker error channel / a nonzero native exit) — never silently
clamped to the adapter. Names cover the full `GPUSupportedLimits` set (e.g.
`:max-buffer-size`, `:max-storage-buffer-binding-size`, `:max-texture-dimension-2d`);
a few newer ones (e.g. `:max-bind-groups-plus-vertex-buffers`) have uneven browser
support and will simply reject on a device that lacks them. The `mini` pNGf tier
refuses a limits-bearing payload at write (it requests a bare device by design).
See `examples/webgpu_compute_512.sjon`.

### Queries (occlusion and timestamp)

A `(query-set …)` declares a pool of `:count` queries of one `:type` —
`occlusion` (samples that passed depth/stencil) or `timestamp` (GPU clock).
Results live on the GPU until a `(resolve-query-set …)` queue action copies them
into a buffer, 8 bytes per query.

```sjon
(query-set :name occ :type occlusion :count 6)
(buffer :name results :size 48 :usage [query-resolve copy-src])

(render-pass :name draw
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  :pipeline pipe :occlusion-query-set occ
  (occlusion-query :query-index 0 (draw :vertex-count 36 :first-instance 0))
  (occlusion-query :query-index 1 (draw :vertex-count 36 :first-instance 1)))

(queue :name readback
  (resolve-query-set :query-set occ :first-query 0 :query-count 6
    :destination results :destination-offset 0))
```

`(occlusion-query …)` **brackets** draws rather than sitting beside them: its
positional children are the draws — any of the four, `(draw …)`,
`(draw-indexed …)`, `(draw-indirect …)`, `(draw-indexed-indirect …)`, at least
one — whose passing samples are counted into `:query-index` of the pass's
`:occlusion-query-set`.

Timestamps attach to a pass instead of bracketing draws:

```sjon
(query-set :name ts :type timestamp :count 2)

(render-pass :name draw
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  (timestamp-writes :query-set ts :beginning-of-pass-write-index 0 :end-of-pass-write-index 1)
  :pipeline pipe
  (draw :vertex-count 3))
```

`:beginning-of-pass-write-index` (default 0) and `:end-of-pass-write-index`
(default 1) are the indices written at pass start and end — the IDL's own
words, long as they are. WebGPU leaves both optional and absent means "not
written"; pngine bakes 0 and 1 because the opcode carries two indices and no
absent marker, so "write only the end" is not expressible yet (a recorded
capability). `(resolve-query-set …)` needs `:destination` to carry `query-resolve`
usage, and WebGPU requires `:destination-offset` to be a multiple of 256. See
`examples/webgpu_occlusion_query.sjon` and `examples/webgpu_timestamp_query.sjon`.

### Copies

Three `(queue …)` actions copy between GPU resources; none of them transfers
through the CPU. That absence is a contract, not an accident of these three
forms: nothing a copy produces decides what a frame executes (the full
statement lives in `docs/architecture.md`'s Core Concepts), and a copy into a
`map-read` buffer is a buffer the host may map, never one the schedule reads.

```sjon
(texture :name history :size canvas :format preferred-canvas-format
  :usage [copy-dst texture-binding])

(queue :name copies
  (copy-buffer-to-buffer :source results :source-offset 0
    :destination readback :destination-offset 0 :size 48)
  (copy-texture-to-texture (source :texture context-current-texture) (destination :texture history))
  (copy-external-image-to-texture
    (source :image photo)
    (destination :texture albedo :mip-level 0 :origin [0 0 0])))
```

- `(copy-buffer-to-buffer …)` — `:source` needs `copy-src` usage and
  `:destination` needs `copy-dst`; the two offsets and `:size` must all be
  multiples of 4. The usual job is moving resolved query results into a
  map-readable buffer.
- `(copy-texture-to-texture …)` — the two endpoints are child forms, each
  naming a `(texture …)` or `context-current-texture` (the canvas), which is how
  a frame keeps a copy of itself for feedback. The no-new-key form is the
  legacy whole-texture copy; the subresource form is described below.
- `(copy-external-image-to-texture …)` — uploads a decoded `(image-bitmap …)`
  into the destination texture (needs `copy-dst`). `:mip-level` defaults to 0
  and `:origin` to `[0 0 0]`, whose `z` selects the destination array layer or
  depth slice — that is how a cubemap's six faces load into one texture. Both
  belong to the destination, not to the copy.

Each side of a copy is a dictionary in WebGPU, so each is a form: `(source …)`
and `(destination …)`, exactly one of each. `(copy-buffer-to-buffer …)` and
`(copy-external-image-to-texture …)` copy the whole source and take no size.
`(copy-texture-to-texture …)` and the two buffer↔texture copies below add
`:size` (WebGPU's `copySize`) because their whole point is a subregion.

#### Texture→texture subresources: the legacy/new split

`copyTextureToTexture`'s two endpoints are `GPUTexelCopyTextureInfo`
dictionaries, so `copy-texture-to-texture` exposes all four of its members. The
compatibility rule is deliberately binary:

- **No `:mip-level`, `:origin` or `:aspect` on either endpoint, and no outer
  `:size`** ⇒ the legacy whole-texture operation. It emits PNGB 0x23 and command
  0x23 byte-identically, forever, including the canvas-size fallback. This is a
  frozen compatibility fixture, not a template.
- **Any one of those keys** (even written with its default value) ⇒ the
  subresource operation and its normalized `SubresourceCopy` model. It never
  falls back to the legacy two-id encoding.

The endpoint keys, each an `GPUTexelCopyTextureInfo` member:

| Key | Type | Default when the subresource path is selected |
|---|---|---|
| `:texture` | `attachment-view` | required; a `(texture …)` name or `context-current-texture`. A declared source needs `copy-src`, a declared destination `copy-dst`. A pooled name is refused (the opcode has no pool-member operand); the canvas is a legal source but never a destination (it is configured with `copy-src`, not `copy-dst`). |
| `:mip-level` | `subresource-index` | 0; must be below the texture's `:mip-level-count` |
| `:origin` | `origin3` | `[0 0 0]`; `z` selects the array layer (2D array) or depth slice (3D) |
| `:aspect` | `texture-aspect` | `all`; a depth-stencil texture→texture copy requires `all` on **both** endpoints — the opposite of the write path's single-aspect rule |

The outer `:size` is `copyTextureToTexture`'s method argument, not a dictionary
member:

| Key | Type | Presence / default |
|---|---|---|
| `:size` | `copy-extent` | optional `[w]`, `[w h]`, `[w h d]`; an omitted key means **the remaining physical SOURCE extent** at the source `:origin` and `:mip-level`. The destination must contain that same extent at its own origin. Present, absent dimensions default to 1. |

Omission is the one recorded deviation here: WebGPU *requires* `copySize`, and
pngine accepts its absence as the remaining-source-extent policy
(`KNOWN_DEFAULT_DEVIATIONS.copyTextureToTexture.size` in the conformance
harness). Plan 01's `calculateTextureCopy`/`calculateEndpoint` resolves it once;
there is no second formula in the emitter. A zero extent is valid no-work.

The subresource path validates, before any encoder call: both textures are
declared (not views), source `copy-src` and destination `copy-dst`, equal sample
counts, formats identical or differing only by the `-srgb` suffix, both mip
levels in range, origins and the copy extent inside each selected **physical**
mip extent, whole-block origins/extents, and — for a same-texture copy — disjoint
source/destination subresource sets (sharing a mip+layer is refused even when the
texel ranges inside it do not overlap). A depth-stencil endpoint must say
`aspect all` on **both** sides, and each aspect must be one the format can be
copied as: `depth-only` on a stencil-only texture (or the reverse) is
`invalid-aspect`, a format whose aspect has no copy footprint (`depth24plus`,
the depth aspect of `depth24plus-stencil8`) is `invalid-format`, and a
depth-only source aspect that is not a legal copy destination (`depth32float`,
the depth aspect of `depth32float-stencil8`) is `aspect-not-writable`. A
depth-stencil or multisampled endpoint's copy must cover its entire physical
subresource — `copySize` equals that mip's physical extent, so every origin
component is zero — or it is `partial-subresource-copy`. Only this path's
destination is marked frame-written; a legacy copy's accounting is not
retroactively changed.

```sjon
(texture :name history :size [512 512] :format rgba8unorm
  :usage [copy-src copy-dst] :mip-level-count 3)

(queue :name copies
  (copy-texture-to-texture
    (source :texture history :mip-level 1 :origin [0 0 0] :aspect all)
    (destination :texture history :mip-level 0 :origin [0 0 0] :aspect all)))
```

The copy above is legal because the two mip levels are disjoint; a
same-texture copy at the same mip and layer is refused.

### Texture writes

`(write-texture …)` uploads **raw texels** from a `(data …)` entry into a
texture (`GPUQueue.writeTexture`). It is a core `(queue …)` action: it declares
no lowering hook and never appears in the sugar ledger. Unlike the copies above
it can write a subregion, and it is the only queue action whose `:size` decides
how many texels the raw bytes describe.

Every key is one member of the two texel-copy dictionaries or one of
`writeTexture`'s own arguments:

| Key | WebGPU source | Presence / default |
|---|---|---|
| `:texture` | `GPUTexelCopyTextureInfo.texture` (`required GPUTexture`) | required `(texture …)` name; needs `copy-dst` usage, one sample, and a non-pooled id |
| `:data` | `writeTexture`'s `AllowSharedBufferSource data` argument | required `(data …)` ref with a byte length |
| `:offset` | `GPUTexelCopyBufferLayout.offset` | `byte-count`, default 0; **unaligned is legal** — writeTexture has no 256-byte rule |
| `:bytes-per-row` | `GPUTexelCopyBufferLayout.bytesPerRow` | optional `byte-count`; the IDL gives it no default, so absence stays absent in the presence flags |
| `:rows-per-image` | `GPUTexelCopyBufferLayout.rowsPerImage` | optional `byte-count`; the IDL gives it no default, so absence stays absent in the presence flags |
| `:origin` | `GPUTexelCopyTextureInfo.origin` | optional `[x y z]` in texels; components default to 0, which is the IDL's `origin = {}`; `z` selects the array layer or depth slice |
| `:mip-level` | `GPUTexelCopyTextureInfo.mipLevel` | `subresource-index`, default 0 |
| `:aspect` | `GPUTexelCopyTextureInfo.aspect` | `texture-aspect`, default `all` |
| `:size` | `writeTexture`'s `GPUExtent3D size` argument | optional `[w]`, `[w h]`, `[w h d]`; an omitted key means **the remaining physical extent at `:origin`** (see below) |

The IDL operation is `writeTexture(destination, data, dataLayout, size)`:
`data` and `size` are the method's own arguments, **not members** of
`GPUTexelCopyTextureInfo` or `GPUTexelCopyBufferLayout`. They are the two
sentinels in the form↔dictionary map for that reason, not PNGine inventions.

`(texture …)` with `:mip-level-count` makes the mip levels addressable; the
copy extent is the *logical* (mip-reduced) extent, while the linear rows must
cover the physical one. A write can start at an origin inside a mip and leave
the rest untouched.

```sjon
(data :name texels (bytes :base64 "/wAA/w=="))

(texture :name field :size [1 1] :format rgba8unorm
  :usage [copy-dst texture-binding])

(queue :name upload
  (write-texture
    :texture field
    :data texels
    :offset 0
    :bytes-per-row 4
    :rows-per-image 1
    :origin [0 0 0]
    :mip-level 0
    :aspect all
    :size [1 1]))
```

**`:size` omission is a recorded deviation.** WebGPU *requires* the `size`
argument; pngine accepts its absence as "the remaining physical extent from
`:origin`" (`KNOWN_DEFAULT_DEVIATIONS.writeTexture.size` in the conformance
harness), so a subregion write does not restate the texture size. Omission and
an explicit short vector are different: origin `[0 10 0]` + `:size [100]`
writes **one** row (`[100 1 1]`), while omitting `:size` there writes the whole
remaining height. When `:size` is present, missing dimensions are height/depth
1; when it is absent, no dimensions are invented beyond the physical extent.
Plan 01's `calculateWrite` resolves both and is the single implementation the
compiler and host share.

`bytesPerRow` is required by WebGPU whenever the copy spans more than one row
(and `rowsPerImage` whenever it spans more than one image); the compiler
refuses those omissions with a located diagnostic rather than guessing a tight
packing. `:offset` and the strides are ordinary byte counts — a host may pass
trailing slack, and insufficient data is a compile refusal when the extent is
known and a runtime refusal otherwise.

**Block formats.** For a BC/ETC2/EAC/ASTC destination, `:origin` x and y and
the copy's `:size` width and height must be whole multiples of the format's
texel block (4×4 for BC and ETC2/EAC; the named shape for ASTC). The copy range
is checked against the **physical** mip extent: a logical mip smaller than one
block still occupies a whole block, so a 16×16 BC1 texture's mip 3 is a 2×2
logical extent whose physical extent — and the only legal copy size — is 4×4.
`widthInBlocks = width / blockWidth` and `heightInBlocks = height / blockHeight`;
`bytesPerRow` is the stride between **block rows**, and `bytesInLastRow` is
`widthInBlocks × bytesPerBlock`. `writeTexture` keeps its unaligned policy for
block formats too: a 16-byte BC1 row and an offset of 4 are legal because
neither the 256-byte row rule nor the block-footprint offset rule belongs to
the queue write.

`:data` must be raw bytes: `(bytes :base64 …)`, a non-image `(bytes :file …)`
or a shape. A `(data :file …)` image is MIME-wrapped and is refused here;
uploading an image uses `(copy-external-image-to-texture …)` instead. A write
destination is a named `(texture …)`, not the canvas or a texture view.

**Defaults, and what “absent” means.** `:offset` defaults to 0, `:origin` to
`[0 0 0]`, `:mip-level` to 0 and `:aspect` to `all`; an omitted `:size` means
the remaining physical extent at `:origin`. The two strides are the exception:
the IDL gives `bytesPerRow` and `rowsPerImage` no defaults, so pngine invents
none. An omitted stride is carried as **absent** through PNGB 0x2D and command
0x28 and reaches `queue.writeTexture` as `undefined`, where WebGPU applies its
own tight packing. An authored `0` is a **present** value: it is below the
copy's minimum row/image size and is refused as `bytes-per-row-too-small` /
`rows-per-image-too-small`, never reinterpreted as omission. That distinction
also lets a one-row write pin presence without supplying a real stride.

**What the source must contain.** The required span is the linear copy's, not
the whole data entry's:

```text
required = :offset
         + (copyDepth - 1) * normalizedBytesPerRow * normalizedRowsPerImage
         + (copyHeight - 1) * normalizedBytesPerRow
         + bytesInLastRow
```

Only the final row contributes its texel bytes, never a full padded stride;
only whole intermediate images contribute an image stride. Final-row and
final-image padding are therefore **excluded** from the requirement. Two
rgba8 rows of two texels with `:bytes-per-row 16` need `16 + 8 = 24` bytes,
not 32 (`examples/texture_write_layout_edges.sjon`); one byte fewer is
`insufficient-data` (`examples/invalid/write_texture_one_byte_short.sjon`),
and a tightly packed two-row copy needs exactly `8 + 8 = 16`
(`examples/texture_write_2d.sjon`). `:offset` and the strides are ordinary
byte counts with **no 256-byte row alignment and no offset alignment** — the
buffer-copy rule belongs to plan 05's copy, not to `writeTexture`. Bytes past
the required span are trailing slack and are accepted, not read as texels;
insufficient data is a compile refusal when the extent is known and a runtime
refusal otherwise.

**Order and `(init …)`.** A `(queue …)`'s actions are inlined in source
order at the frame step that names the queue, and the wire keeps every action:
two writes to one texture, including two byte-identical writes, both appear
and execute in that order (no deduplication; the last overlapping write wins
at the texel). A queue step that precedes a render-pass step is emitted before
that pass's commands, so the pass samples what the write just uploaded in the
same submission. A frame's `:before`/`:perform` lists name recurring queues;
`(init …)` remains compute-pass sugar, while a queue named in frame `:init` may
contain a static `write-texture` and runs once. That one-time write seeds the
destination **without** marking it `frameWritten`. The same queue in
`:before`/`:perform` still recurs and marks the destination frame-written for
the texture-name block; plan 04's host-write rule follows that marker.

**Depth/stencil limitations.** A depth/stencil destination names exactly one
explicit aspect and must cover the **full physical mip**: origin `[0 0 0]` and
a copy extent equal to the mip's physical extent, because WebGPU's texel-copy
range check requires the whole subresource. Valid full-mip destinations are
`stencil8` with `:aspect stencil-only` (one byte per texel),
`depth16unorm` with `:aspect depth-only` (two bytes), and a combined format
such as `depth24plus-stencil8` with `:aspect stencil-only` (one byte; its
depth bytes are not part of the copy). Refused: `:aspect all` on any
depth/stencil format, `depth24plus` (no texel-copy footprint), `depth32float`
and a combined format's depth aspect (`aspect-not-writable`), and every
subregion or nonzero origin (`partial-depth-stencil-write`). A colour format
accepts only `:aspect all`; `depth-only`/`stencil-only` on it is
`invalid-aspect`.

#### Host writes

The queue form above is the *document's* write. A host holding a live
instance can write the same named destination without a `(queue …)` step:

```js
writeTexture(p, 'field', bytes, {
  offset = 0,                  // byte offset into bytes, unaligned allowed
  bytesPerRow?,                // required when the copy spans more than one row
  rowsPerImage?,               // required when it spans more than one image
  origin = [0, 0, 0],
  mipLevel = 0,
  aspect = "all",
  size?,                       // [w], [w h] or [w h d]; remaining extent by default
  poolIndex?,                  // k | "active"; absent = every member
  redraw = true,
});

draw(p, { textures: { field: bytes } }); // or a TextureWrite record
getTextures(p);                          // Promise<Record<string, TextureInfo>>
```

`writeTexture` is the immediate form: it draws once carrying the write.
`redraw: false` stores the write for the next draw from anywhere (the play
loop's included); the draw's own `textures` map merges over that store, the
draw's entry winning by name. Repeated pending writes to one name are
last-write-wins. Inside the worker's render lock the whole draw is ordered
**uniforms → buffers → host textures → frame selection → the frame's own
queue operations and passes**, so a host write precedes a `(write-texture …)`
the same frame performs. `poolIndex: "active"` is resolved against the coming
frame's `getFrameCounter()` before `frame()`, which is the member that frame's
ping-pong bind group selects.

The bytes are **yours, never transferred**. A deferred write holds the caller's
view until the next draw posts, reads that view at the post, and structured-
clone copies it to the worker; mutating it before that post is therefore
included and mutating it after is not. Only the view's own
`byteOffset`/`byteLength` window is read. A detached or resizable/growable
source is a named `TypeError` before anything posts or changes pending state.

Argument shapes are validated completely before a draw posts: bytes must be an
`ArrayBufferView` or `ArrayBuffer`; names are nonempty strings; numeric fields
are safe non-negative integers within the u32 contract; `origin` has 0–3
members, `size` 1–3; `aspect` is `all`, `depth-only` or `stencil-only`;
`poolIndex` is a non-negative integer or `"active"`; `redraw` is boolean. A
malformed record is a `TypeError`; document/runtime refusals reach
`onError` as a `PngineGPUError` with source `write-texture` and a plan 01 code
(`unknown-texture`, `frame-written`, `missing-copy-dst`,
`multisampled-destination`, `unsupported-dimension`, `invalid-aspect`,
`mip-out-of-range`, `extent-out-of-bounds`, `insufficient-data`,
`missing-bytes-per-row`, `pool-index-out-of-range`, `not-pooled`, …) and make
no queue call. A batch is shape-atomic, not a GPU transaction: a refused name
does not roll back a valid one beside it, and a device failure cannot roll back
an earlier successful queue call.

**The frame-written rule.** Every declared texture is named, including ones the
host cannot write. A texture a frame's `:before`/`:perform` queue writes is
marked `frameWritten`; a host write to that name is refused with source
`write-texture` and no queue call, and the frame's static write owns every
draw. A **one-time** write is the exception: a queue named in `:init` does not
mark its destination, so a host write after load is neither clobbered by
authored content nor refused as if it were. Use the one-time slot for static
content and leave per-frame writes in `:before`/`:perform`. A payload from
before the texture-name block names nothing:
`getTextures` resolves `{}` and every write is refused as `unknown-texture`
rather than guessed from a WGSL binding.

Reflection reports every created named texture's current descriptor, no raw
ids:

```text
{
  size: [width, height, depthOrArrayLayers],
  dimension: "1d" | "2d" | "3d",
  format, mipLevelCount, arrayDepth,
  usage, sampleCount, sizeSource: "explicit" | "canvas" | "image-bitmap",
  pool, frameWritten, writable,
  writableAspects: ("all" | "depth-only" | "stencil-only")[]
}
```

`writable` is the current host-write verdict; `writableAspects` describes
format/aspect legality independently of the `frameWritten` policy. A
canvas-sized texture reports the extent after a resize, and a pending write
resolves against that current descriptor when it posts. The live equivalent of
`examples/texture_write_ordering.sjon`'s document — with the bytes left to the
host — is `examples/texture_host_write.sjon`.

### Buffer ↔ texture copies

`(copy-buffer-to-texture …)` and `(copy-texture-to-buffer …)` are `(queue …)`
actions that mirror `GPUCommandEncoder.copyBufferToTexture` and
`GPUCommandEncoder.copyTextureToBuffer`. Unlike the whole-resource copies
above, they take WebGPU's `copySize` as `:size` and describe each endpoint as
the endpoint's own dictionary:

```sjon
(texture :name staged :size [64 64] :format rgba8unorm
  :usage [copy-dst texture-binding])
(buffer :name upload :size 16384 :usage [copy-src])
(buffer :name readback :size 16384 :usage [copy-dst map-read])

(queue :name copies
  (copy-buffer-to-texture
    :size [64 64 1]
    (source :buffer upload :offset 0 :bytes-per-row 256 :rows-per-image 64)
    (destination :texture staged :mip-level 0 :origin [0 0 0] :aspect all))
  (copy-texture-to-buffer
    :size [64 64 1]
    (source :texture staged :mip-level 0 :origin [0 0 0] :aspect all)
    (destination :buffer readback :offset 0 :bytes-per-row 256 :rows-per-image 64)))
```

The buffer endpoint is `GPUTexelCopyBufferInfo` plus its inherited
`GPUTexelCopyBufferLayout`; the texture endpoint is
`GPUTexelCopyTextureInfo`. Its keys are exactly the dictionary members:

| Endpoint key | WebGPU source | Presence / default |
|---|---|---|
| `:buffer` | `GPUTexelCopyBufferInfo.buffer` (`required GPUBuffer`) | required buffer name; `copy-src` in `copy-buffer-to-texture`, `copy-dst` in `copy-texture-to-buffer` |
| `:offset` | `GPUTexelCopyBufferLayout.offset` | `byte-count`, default 0 |
| `:bytes-per-row` | `GPUTexelCopyBufferLayout.bytesPerRow` | optional `byte-count`; the IDL gives it no default, so absence stays absent |
| `:rows-per-image` | `GPUTexelCopyBufferLayout.rowsPerImage` | optional `byte-count`; the IDL gives it no default, so absence stays absent |
| `:texture` | `GPUTexelCopyTextureInfo.texture` (`required GPUTexture`) | required texture name; `copy-dst` in `copy-buffer-to-texture`, `copy-src` in `copy-texture-to-buffer` |
| `:mip-level` | `GPUTexelCopyTextureInfo.mipLevel` | `subresource-index`, default 0 |
| `:origin` | `GPUTexelCopyTextureInfo.origin` | optional `[x y z]` in texels; components default to 0, which is the IDL's `origin = {}` |
| `:aspect` | `GPUTexelCopyTextureInfo.aspect` | `texture-aspect`, default `all` |

`:size` sits on the copy form, not on either endpoint, because it is the
method's own third argument (`GPUExtent3D copySize`). It is optional here
**only** through the recorded remaining-extent deviation: an omitted `:size`
means the remaining physical mip extent at the texture endpoint's `:origin`;
when it is present, missing dimensions are height/depth 1. The two ledgers name
it (`KNOWN_DEFAULT_DEVIATIONS.copyBufferToTexture.size` /
`.copyTextureToBuffer.size`, and `KNOWN_OPTIONAL_REQUIRED`).

**The buffer-copy alignment rules are not `writeTexture`'s.** A supplied
`:bytes-per-row` must be a multiple of **256**, and `:offset` must be a
multiple of the texel block copy footprint — `4` bytes for an ordinary
`rgba8unorm`, `8` for `rgba16float` or a BC1/BC4 block, `16` for
`rgba32float` or the other BC blocks. When the copy's
texture endpoint is a depth-stencil format (the destination in
`copy-buffer-to-texture`, the source in `copy-texture-to-buffer`), `:offset`
must be a multiple of **4** instead of the aspect's footprint (a `stencil8`
footprint of 1 and a `depth16unorm` footprint of 2 both still require 4).
These rules apply to both directions and **never** to `(write-texture …)`:
`writeTexture` sets
`aligned = false`, so a tight twelve-byte row and an unaligned offset are legal
there. `bytesPerRow` is optional in the IDL; WebGPU *validation* requires it
when the copy spans more than one block row or image, and requires
`rowsPerImage` when it spans more than one image — the calculator refuses
those omissions as `missing-bytes-per-row` / `missing-rows-per-image`.
`source` and `destination` are slot-local: the buffer form's keys are not the
texture form's, and neither is a generic shared scope.

**Byte readback.** When a `copy-texture-to-buffer` destination carries both
`copy-dst` and `map-read`, the runtime schedules a readback after the submit
that executes the copy and delivers it through the main-thread
`onTextureReadback` option (viewer and dev profiles alike):

```text
{
  texture: string|null,   // public (texture :name …), null for an old/unnamed payload
  buffer: string|null,    // public (buffer :name …), null for an old/unnamed payload
  offset: number,         // the destination layout offset
  size: number,           // copied window in bytes, row padding included
  bytes: Uint8Array,      // owned copy; the caller may retain or mutate it
  bytesPerRow: number,    // normalized stride the bytes use
  rowsPerImage: number,   // normalized rows per image
  mipLevel: number,
  origin: [x, y, z],
  aspect: "all" | "depth-only" | "stencil-only",
  copySize: [w, h, d],
}
```

`bytes` is exactly `size` bytes starting at `offset`: row `r` starts at
`bytesPerRow * r`, image `i` at `bytesPerRow * rowsPerImage * i`, the last row
contributes only its real texels, and no empty final padding is included. No
unpadding, swizzling or format conversion is performed — the metadata is there
so the caller can interpret the padded layout exactly. `onQueryResult` is
unchanged: it still receives every other `map-read` copy as 64-bit lanes and
never sees these bytes. A copy whose destination is currently mapped is
refused as `buffer-mapped`; a failed map/range/callback reports
`readback-unavailable` through `onError` (source `readback`). With no
`onTextureReadback` handler installed, nothing is mapped or retained.

### Images

`(image-bitmap …)` is a decoded image. `:data` names a `(data … :file …)`
entry, which embeds an encoded image file in the payload as
`[mime_len][mime][bytes]`; the runtime decodes it with `createImageBitmap`:

```sjon
(data :name photoBytes :file "textures/photo.png" :mime "image/png")
(image-bitmap :name photo :data photoBytes)

(texture :name albedo :size photo :format rgba8unorm
  :usage [texture-binding copy-dst render-attachment])

(queue :name upload
  (copy-external-image-to-texture (source :image photo) (destination :texture albedo)))
```

`:size photo` sizes the texture from the decoded image, so the dimensions do
not have to be restated. `(data …)` also takes `:float32 [ … ]` for an inline
little-endian float array — the plain way to embed a lookup table or a small
mesh without a shape generator. See `examples/cubemap.sjon` and
`examples/normal_map.sjon`.

**`:file` on a `(data …)` means an image, and only an image.** The bytes are
stored behind their MIME header, and the entry is deliberately not given a byte
length, so a buffer's `:data` cannot size or fill from it. For bytes that are
not an image, use `(bytes …)` below.

### Raw Bytes

`(bytes …)` is a positional child of `(data …)` carrying bytes verbatim: no
MIME header, and a byte length, so a `(buffer :data …)` sizes and fills from it
like an inline array. The bytes come from a sidecar file or from base64 in the
document, and a `(bytes …)` names exactly one of the two:

```sjon
; a sidecar the compiler reads at build time
(data :name palette (bytes :file "palette.bin"))
(buffer :name paletteBuf :usage [uniform copy-dst] :data palette)
```

The same bytes inline, for a document that must stand alone:

```sjon
(data :name palette (bytes :base64 "/4AA/wCAgP//AP///////w=="))
```

Both spellings compile to the same payload, byte for byte
(`examples/test_data_bytes.sjon` and `examples/test_data_base64.sjon` are that
pair). `:base64` is standard base64 with `=` padding; ASCII whitespace is
ignored, so a long literal may be wrapped across lines inside a `"""…"""`
string and will still diff by line.

**Which source to reach for.** A shape generator when the bytes are geometry a
generator already knows how to make. `:float32` when the values are floats an
author reads and edits, and there are few enough to read. `(bytes …)` when the
bytes were packed by something else — a bake step, a font subsetter, a lowering
hook — and their layout is not the compiler's business. `:file` only for an
image. A generated table larger than a few kilobytes belongs on the GPU rather
than in any of them: seed it from a compute pass.

`(bytes …)` is also the one `(data …)` source a host can reach from a SJON
lowering hook. A hook emits forms, never bytes, so it emits the path (or the
base64) and the compiler does the reading; a host with no filesystem supplies
the file through `Compiler.Options.resolver`, the same seam the in-browser
compiler uses.

### Runtime WASM

Two forms run WebAssembly, at different times. `(wasm-data …)` is a positional
child of `(data …)` and runs **once**, at buffer-create time, filling the buffer
through `mappedAtCreation`. `(wasm-call …)` is a top-level form that runs **every
frame**, and a `(write-buffer … :data …)` naming it puts its result in a buffer:

```sjon
; once, at creation
(data :name table (wasm-data :file "gen.wasm" :func buildTable :returns "array<f32,360>"))
(buffer :name lut :usage [storage] :data table)

; every frame
(wasm-call :name mvp :file "mvp.wasm" :func buildMVPMatrix :returns "mat4x4"
  :args [canvas-width canvas-height time-total])
(queue :name writeMvp
  (write-buffer :buffer uniforms :offset 0 :data mvp))
```

`:file` is relative to the compile root (the input file's directory, or the cwd
for piped source), and modules are deduplicated by path.
`:returns` is a type spelling the compiler turns into a byte count (`mat4x4` →
64, `vec4` → 16, `f32` → 4, `array<f32,360>` → 1440). `:args` are numeric
literals or the runtime builtins `canvas-width`, `canvas-height`, `time-total`
and `time-delta`, filled by the player each frame. `(write-buffer … :data X)`
takes one key for the three things X can be — a runtime builtin, a `(data …)`,
or a `(wasm-call …)` — and which one it is follows from what X was declared as.
There was a second key, `:data-from-wasm`, for the third case alone.

A `(buffer … :file "mod.wasm")` is the third spelling: the module's own exports
supply both the size and the initial bytes, so `:size` is not authored at all.
`pngine/pass-v1` synthesizes it for `(pass … :file …)`. See
`examples/test_wasm_data.sjon` and `examples/wasm_rotated_cube.sjon`; the WASM
tiers are stubs under native `--frame`, so these render in the browser.

### `(pass …)` Sugar (Shorthand for Shader Art)

`(pass …)` (formerly the `#pass` macro) is sugar for a fullscreen shader: write
`(pass …)` children inside a
`(pass-graph …)` container and the `pngine/pass-v1` lowering hook auto-generates
every resource (uniform buffer, pipeline, bind group, render pass), detecting
features from the WGSL and creating only what's needed. The container sees all
passes at once, so cross-pass texture ids sequence coherently.

```text
(pass-graph :before [<step> …]           ; optional: frame steps run before the graph
  (pass :name <name>
    :code "<WGSL shader code>"
    :feedback true                ; optional: ping-pong texture for feedback
    :format rgba16float           ; optional: the intermediate's texel format
    :reads [<texture> …]          ; optional: textures the graph did not produce
    :scale 0.5                    ; optional: the intermediate at a fraction of the canvas
    :file ["a.wasm" "b.wasm"]     ; optional: WASM data files → D0, D1, …
    :init "<WGSL compute code>")) ; optional: one-shot compute init
```

**Auto-generated resources:**

| Resource     | Condition                                   | Binding |
| ------------ | ------------------------------------------- | ------- |
| Uniform buf  | Code names `pngine`                         | 0       |
| Pointer buf  | Code names `pointer`                        | next    |
| Sampler      | Code names `samp`                           | next    |
| Dep textures | Prior `(pass …)` outputs the code names     | next    |
| Read textures| `:reads` entries (see below)                 | next    |
| Feedback tex | `:feedback true` (not on the last pass)     | next    |
| Data buffers | `:file` present                             | next    |
| Controls buf | Code names `controls` and the document declares a `(control …)` | next |

**Names** means the same thing in every row: a whole identifier, outside
comments. `pngine` in a `// …` line is prose and builds nothing, `pointer` in
the middle of `pointerCount` is a different name, and `textureSample` on its own
does not ask for a sampler — the sampler is the one your code binds by naming
`samp`. Writing about a resource in a comment used to declare and bind it, which
`:layout auto` then refused at render time.

The prelude auto-injects `@binding(N)` declarations. For data buffers, it injects
`var<storage, read> D0: array<f32>`, `D1: array<f32>`, etc.

`controls` is the last prelude binding, and it follows the same rule: it is
declared when the pass's WGSL names it AND the document declares at least one
`(control …)`. The prelude writes `struct ControlInputs { … }` with member `i`
named after control `i`, in declaration order; the hook creates one shared
uniform buffer for the graph (at least 16 bytes and at least 4 bytes per
control), and the first pass that names `controls` writes it once per frame.
Every pass that names it binds the same buffer. A pass that names `controls` in
a document that declares no control is a located reject; a document with no
controls keeps the name free for its own variable, so existing documents do not
change (decision D5).

A pass binds an earlier output only when its WGSL names that pass
(`textureSample(name, samp, uv)`, `textureLoad(name, …)`), so a graph may fan
in: several passes that read nothing, then one that reads them all
(`examples/pass_fbm_noise.sjon`). The
name of every earlier pass a pass reads is a declaration in that pass's
module (`var name: texture_2d<f32>`), so its own functions cannot reuse it.

Two more shapes the WGSL alone selects:

- **Post-processing.** A last pass whose WGSL also declares `@fragment fn
  post(…)` renders `fs` to an intermediate texture and adds a second pass that
  runs `post` to the canvas, reading the intermediate as `postTex`
  (`textureSample(postTex, samp, uv)`); `post` may read `pngine` when `fs`
  does. Commenting the function out removes the second pass, as it reads —
  entry points are read past comments, so disabled text stays disabled.
  `examples/pass_postprocess.sjon`.
- **Compute mains.** A pass whose WGSL declares `@compute` entry points (and no
  `@fragment`) gets a canvas-sized `screen` storage texture
  (`textureStore(screen, id.xy, …)`), one compute pipeline + pass per entry
  over the canvas grid, and, for the last pass, an auto-blit of `screen` to
  the canvas. `@workgroup_size` must be literal numbers.
  `examples/pass_compute_rainbow.sjon`.

**The intermediate's format.** A pass that is not the last one renders into a
texture the passes after it sample, and a pass carrying a `post()` renders into
one its own `post()` samples. `:format` is the texel format of that texture, and
of the color target of the pipeline that writes it, which in WebGPU are one
value and so are one key here. It defaults to `rgba8unorm`, which is what the
sugar always used.

```sjon
(pass-graph
  (pass :name radiance :format rgba16float :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      let e = 12.0 * exp(-distance(uv, vec2f(0.5)) * 8.0);
      return vec4f(e, e * 0.55, e * 0.15, 1.0);
    }
  """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      let hdr = textureSample(radiance, samp, uv).rgb;
      return vec4f(hdr / (hdr + vec3f(1.0)), 1.0);
    }
  """))
```

Radiance above 1.0 survives the trip through an `rgba16float` texture and is
clipped at write time by the default `rgba8unorm`, so the two spellings render
differently — `examples/pass_hdr_tonemap.sjon` is that document, and its
committed snapshot is the difference.

Four shapes are refused rather than served:

- **A pass that renders straight to the canvas.** It has no intermediate; its
  target is the context's texture, in the context's format. Add a `post()`, or
  put the key on an earlier pass.
- **A depth or stencil format.** A `(pass …)` writes a color attachment. A depth
  target is a `(depth-stencil-attachment …)` on a hand-authored
  `(render-pass …)`.
- **A compute pass.** Its `screen` is a storage texture, whose format has to be
  spelled inside `texture_storage_2d<…, write>` and which pngine's own blit
  samples as `texture_2d<f32>`.
- **An unfilterable format read through `samp`.** `r32float`, `rg32float` and
  `rgba32float` are `unfilterable-float` without the `float32-filterable`
  feature, and the sampler the sugar shares is `linear`. Read such a texture
  with `textureLoad` instead, or pick a filterable format.

Whatever the format, a pass that reads it gets a binding whose type follows the
format's sample class: `texture_2d<f32>` for a float format, `texture_2d<u32>`
for a uint one, `texture_2d<i32>` for a sint one. The prelude writes that
declaration, so it cannot disagree with the texture.

**Rendering the intermediate smaller.** `:scale` is the fraction of the canvas
this pass's texture takes in each dimension, which is how a half-resolution
ambient-occlusion stage or a bloom downsample chain is built. The texture tracks
the canvas as always, so it follows a resize; the runtime rounds and never goes
below one texel.

`pngine.width` and `pngine.height` keep meaning the CANVAS in every pass, so the
prelude declares `const PASS_SCALE: f32` for a scaled pass to find its own
extent with:

```sjon
(pass-graph
  (pass :name coarse :scale 0.25 :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      // `pos` is in THIS target's texels, of which there are a quarter as many.
      let uv = pos.xy / (vec2f(pngine.width, pngine.height) * PASS_SCALE);
      return vec4f(uv, 0.5, 1.0);
    }
  """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      return textureSample(coarse, samp, uv);
    }
  """))
```

`examples/pass_half_res.sjon` is a document whose picture reads the scale back:
an 8-texel checker in a quarter-size pass covers 32 canvas pixels.

The key is spelled the same way on the form it lowers to. `(texture :size canvas
:scale 0.5 …)` is an ordinary canvas-tracking texture at half resolution, and
that is exactly what a scaled pass emits. Three shapes refuse it, all for one
reason — there is no intermediate for the fraction to describe. On a texture
whose `:size` is an explicit extent there is nothing for a fraction to be a
fraction of. On a compute pass a `screen` storage texture is written at the
dispatch grid pngine chooses, which the key does not resize. And on a pass that
draws to the canvas — the last of its graph, carrying no `post()` — there is no
intermediate texture at all, so the key would size nothing and `PASS_SCALE`
would describe nothing.

**Reading textures the graph did not produce.** A pass samples an earlier pass
by naming it. `:reads` extends that to textures the graph never wrote: a depth
buffer, a G-buffer, an uploaded image. Each entry is a declared `(texture …)`,
bound by its own name, after the dependency bindings and in the order written.

The binding type comes from the texture's `:format`, so the author does not
repeat it: a depth format binds as `texture_depth_2d`, a colour format as
`texture_2d<T>` for T from its sample class.

**Read depth with `textureLoad`, not `textureSample`.** A sampler a shader uses
with a depth texture is `non-filtering` in the pipeline's auto layout, and the
sampler this prelude binds is linear, so sampling one is a bind group the
browser refuses. `textureLoad(gDepth, vec2i(pos.xy), 0)` needs no sampler and
returns the same `f32`. The compiler refuses the other spelling, because the
native CLI renders it and only the browser rejects it.

Because the graph emits the document's `(frame …)`, anything that has to run
before it goes in `(pass-graph :before […])`, whose steps become the head of
that frame's `:perform`. A document that declares its own `(frame …)` beside a
`(pass-graph …)` is refused: it would compile two frames, and the runtime runs
the first.

```sjon
(texture :name gColor :size canvas :format rgba8unorm
  :usage [render-attachment texture-binding])
(texture :name gDepth :size canvas :format depth32float
  :usage [render-attachment texture-binding])
; … the (shader-module …), (render-pipeline …) and (render-pass :name geo …)
;   that write them, hand-authored …
(pass-graph :before [geo]
  (pass :name main :reads [gColor gDepth] :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      let colour = textureSample(gColor, samp, uv).rgb;
      let d = textureLoad(gDepth, vec2i(pos.xy), 0);
      return vec4f(mix(colour, vec3f(0.05, 0.06, 0.12), clamp(d, 0.0, 1.0)), 1.0);
    }
  """))
```

`examples/pass_reads_depth.sjon` is that document with the geometry filled in.

What a `:reads` entry must be, each refused with the reason when it is not:

- **Named by this pass's WGSL.** The pipeline's `:layout auto` holds only the
  bindings its entry points reach, so binding one they do not is a bind group
  WebGPU refuses — at render time, as a blank canvas. Naming it only inside
  `post()` does not count: `post()` has its own bind group.
- **Created with `texture-binding` usage.**
- **A single-layer, unmultisampled 2d texture.** A texture bound directly gets
  its default view, and for a 3d, 1d, array or multisampled texture that view is
  not a `texture_2d`.
- **Not a stencil-only format**, which WGSL reads through a view this prelude
  does not build.
- **Not sampled, if it is a depth format** — see above.
- **Not sharing a name with a `(pass …)` in the graph**, because the prelude
  binds a prior pass by its name too. Nothing else catches that collision: a
  texture and a pass may share a name until a `:reads` list puts both in one
  prelude.

**Seeding a feedback chain.** `:feedback true` gives a pass a ping-pong pair and
lets it read what it wrote last frame. On the first frame there is nothing to
read: the pool starts as zeroes, and a simulation whose next state is a function
of its current one never leaves that state. `:init` is the compute program that
writes that texture once, before the first frame's steps run, which is the only
moment at which the chain can be given a starting state.

```sjon
(pass-graph
  (pass :name life :feedback true
    :init """
      @compute @workgroup_size(8, 8) fn seed(@builtin(global_invocation_id) id: vec3u) {
        let dim = textureDimensions(screen);
        if (id.x >= dim.x || id.y >= dim.y) { return; }
        var h = id.x * 1973u + id.y * 9277u + 26699u;
        h = (h ^ (h >> 15u)) * 2246822519u;
        let alive = f32(h % 100u < 28u);
        textureStore(screen, vec2i(id.xy), vec4f(alive, alive, alive, 1.0));
      }
    """
    :code """
      @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
        let was = textureLoad(prev_life, vec2i(pos.xy), 0).r;
        return vec4f(vec3f(was), 1.0);
      }
    """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      return textureLoad(life, vec2i(pos.xy), 0);
    }
  """))
```

`examples/pass_game_of_life.sjon` is that document with Conway's rules filled
in, and deleting the key from it flattens the canvas to one colour.

The seed's own binding is `screen`, a `texture_storage_2d<…, write>` over the
pass's target — the same name a compute `(pass …)` writes through. One compute
pipeline and one compute pass are emitted per `@compute` entry point, dispatched
over pngine's reference extent, and their names go into the emitted frame's
`:init` list, which runs once per loaded payload ahead of `:before` and
`:perform`. `@workgroup_size` must be literal numbers, as it must on a compute
pass.

Four shapes are refused rather than served:

- **A seed that names `pngine`.** The uniform buffer is filled by a `(queue …)`
  step in `:perform`, and `:init` runs before it, so every field would read 0.
  `textureDimensions(screen)` is the extent a seed wants, and there is no time
  yet.
- **A pass that renders straight to the canvas.** There is no intermediate to
  seed, and WebGPU keeps no handle on the canvas texture that a compute shader
  could store into. Turn `:feedback true` on, add a `post()`, or seed a
  hand-written `(texture …)` with a top-level `(init …)`.
- **A named `(pass-graph …)`.** A named graph emits a `(step-group …)`, and only
  a `(frame …)` has an `:init` list.
- **A `:format` outside WebGPU's core storage list.** Seeding adds
  `storage-binding` to the target's usage, which `bgra8unorm` cannot carry
  without a device feature pngine does not request.

**Example: Simple shader art**

```sjon
(pass-graph
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      return vec4f(uv, 0.5 + 0.5 * sin(pngine.time), 1);
    }
  """))
```

**Example: Multi-pass with feedback** (both passes in one `(pass-graph …)`)

```sjon
(pass-graph
  (pass :name sim :feedback true :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let prev = textureLoad(prev_sim, vec2i(pos.xy), 0);
      return prev + vec4f(0.01, 0, 0, 0);
    }
  """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      return textureLoad(sim, vec2i(pos.xy), 0);
    }
  """))
```

**Example: Specialising an `override`**

A `(pass …)` builds its own shader modules, so there is no `(vertex …)` or
`(fragment …)` stage to hang a `(constant …)` on the way a hand-authored
pipeline does. Write them on the pass instead:

```sjon
(wgsl :name noise :code """
override OCTAVES: u32 = 1u;
fn fbm(p: vec2f) -> f32 {
  var sum = 0.0;
  var amp = 0.5;
  var q = p;
  for (var i = 0u; i < OCTAVES; i = i + 1u) {
    sum = sum + amp * fract(sin(q.x * 12.9898 + q.y * 78.233) * 43758.5453);
    q = q * 2.0;
    amp = amp * 0.5;
  }
  return sum;
}
""")
(pass-graph
  (pass :name main :imports [noise] :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      return vec4f(fbm(uv * 8.0), 0, 0, 1);
    }
  """
    (constant :name OCTAVES :value 6)))
```

Everything [Pipeline-overridable constants](#pipeline-overridable-constants-constant)
says still holds: the value is substituted into the shipped text, per module, at
compile time. Two rules are the pass's own, and both follow from which modules
the sugar builds:

- **A `post()` shares a constant only through `:imports`.** The post shader is a
  prelude, the fullscreen vertex shader and the extracted `post()` function, and
  a function body cannot declare a module-scope `override`. So an override your
  `:code` declares is specialised in the main module alone; one an imported
  fragment declares is specialised in both, because both import the same list.
- **With no `:imports`, a name your WGSL does not declare is refused at the
  pass**, naming the pass and the override you wrote. With fragments in play the
  refusal comes from the emitter instead and names the generated module
  (`<pass>__shader`), because only the emitter has assembled that text.

Constants never reach pngine's own auto-blit shader, exactly as `:imports` do
not. `examples/test_pass_constants.sjon` fixes one fragment's `OCTAVES` at two
different values in two passes of one graph.

### `(pass …)` with `:file` (WASM Data Buffers)

Embeds binary data from WASM files into GPU storage buffers, accessible as
`array<f32>` in the shader. Avoids verbose WGSL `const` array declarations.

`:file` on a `(pass …)` is sugar for one `(buffer … :file …)` per path —
`<pass>__d0`, `__d1`, … with `storage|copy-dst` usage — plus the
`var<storage, read> D{i}: array<f32>` the prelude declares and the bind-group
entries that bind them. `(buffer :name b :file "x.wasm" :usage [storage copy-dst])`
is the core spelling and needs no `:size`: the WASM's `l` export is the size.

A module with no `gen` is a container and nothing else, so bytes that are
merely static do not need one: `(data :name t (bytes :file "t.bin"))` says the
same thing with no envelope to write. Reach for a WASM here when the bytes are
computed — by `gen` at runtime, or by a toolchain that emits `.wasm` anyway.

**WASM file convention:**

| Export   | Type       | Required | Description                                     |
| -------- | ---------- | -------- | ----------------------------------------------- |
| `l`      | i32 global | Yes      | Byte length of the data                          |
| `s`      | i32 global | No       | Where those bytes start in the module's memory (default 0) |
| `gen`    | function   | No       | `() -> i32`: computes the bytes, returns their pointer |
| `memory` | memory     | With `gen` | Exported under this exact name, or imported as `env.memory` |

**Which side reads the module depends on `gen`, and that is the whole
distinction.**

Without `gen` the module is a *container*: it has no function to call, so its
memory is whatever its data segments put there, and the compiler reads them at
build time and ships the bytes alone. Nothing about the module reaches a
runtime, which is why this shape works identically on native and in a browser.
Its memory export name is nobody's business — `examples/test_data.wat` calls it
`m`.

```wat
;; colors.wat — 7 RGB colors as f32, read by the COMPILER
(module
  (memory (export "m") 1)
  (data (i32.const 0)
    "\46\0f\3f\3e..."  ;; f32 little-endian bytes
  )
  (global (export "l") i32 (i32.const 84))  ;; 7 * 3 * 4 bytes
  (global (export "s") i32 (i32.const 0))
)
```

Compile: `wat2wasm colors.wat -o colors.wasm`

With `gen` the module is a *program*: it is embedded whole, the runtime
instantiates it, calls `gen` once when the buffer is created, and copies `l`
bytes out of its memory. Two rules follow from that and neither is optional:

- **`gen` returns the pointer** it wrote to (`(result i32)`). That return value
  is the source of the copy; a `gen` with no result writes nothing.
- **The memory must be reachable by name.** The runtime reads
  `exports.memory`, falling back to the `env.memory` it handed in as an import.
  A module exporting its memory as `m` runs, writes, and is then read from a
  memory nobody wrote — a black canvas with no error — so the compiler refuses
  it. Export no memory at all (writing into the imported one) or export it as
  `memory`.

`s` addresses the *module's* memory. The GPU buffer is exactly `l` bytes long
and is always written from 0.

```wat
;; ramp.wat — three floats computed at runtime, read by the RUNTIME.
;; examples/assets/gen_ramp.wat is this file, with the arithmetic filled in.
(module
  (memory (export "memory") 1)
  (global (export "l") i32 (i32.const 12))
  (global (export "s") i32 (i32.const 16))
  (func (export "gen") (result i32)
    ;; …write l bytes starting at s…
    (global.get 1))          ;; return where they are
)
```

The `[wasm]` plugin is a browser capability: the native `--frame` backend stubs
`init_wasm_module`, `call_wasm_func` and `write_buffer_from_wasm`, so a `gen`
document renders black under the CLI and correctly in a browser. A container
document has no such split — `examples/test_data_pass.sjon` renders orange on
both. `examples/test_data_gen.sjon` is the worked generator.

**Usage in `(pass …)`:**

```sjon
(pass-graph
  (pass :name main :file ["colors.wasm"] :code """
    // D0 auto-injected: @group(0) @binding(N) var<storage, read> D0: array<f32>;
    fn gv(i: u32) -> vec3f {
      let b = i * 3u;
      return vec3f(D0[b], D0[b+1u], D0[b+2u]);
    }

    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let col = gv(0u);  // first color from WASM data
      return vec4f(col, 1);
    }
  """))
```

**Multiple data files:**

```sjon
(pass-graph
  (pass :name main :file ["colors.wasm" "shapes.wasm"] :code """
    // D0 = colors.wasm data, D1 = shapes.wasm data
    fn get_color(i: u32) -> vec3f { return vec3f(D0[i * 3u], D0[i * 3u + 1u], D0[i * 3u + 2u]); }
    fn get_shape(i: u32) -> f32 { return D1[i]; }
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      let i = u32(uv.x * get_shape(0u));
      return vec4f(get_color(i), 1);
    }
  """))
```

**WGSL alignment note**: `array<f32>` has stride 4 (packed, no padding).
`array<vec3f>` has stride 16 (33% waste). Use `array<f32>` and index manually
for maximum compactness.

### `(draw-graph …)` Sugar (one draw into many)

`(pass …)` is the shorthand for a fullscreen effect. `(draw-graph …)` is the
shorthand for the other repetition: the same geometry drawn in several stages,
and several geometries drawn in the same stage. A render pipeline is keyed by
(entry points × state × target formats) and a bind group by pipeline, so a
2×2 table of two meshes over a shadow stage and a lit stage costs four
pipelines, four passes and two bind groups written out by hand. The graph is
that table:

```sjon
(shader-module :name scene :code """
struct Cam { m: mat4x4f }
@group(0) @binding(0) var<uniform> cam: Cam;
@vertex fn depthVs(@location(0) p: vec3f) -> @builtin(position) vec4f {
  return cam.m * vec4f(p, 1.0);
}
@vertex fn litVs(@location(0) p: vec3f) -> @builtin(position) vec4f {
  return cam.m * vec4f(p, 1.0);
}
@vertex fn groundVs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var q = array<vec2f, 6>(
    vec2f(-1, -1), vec2f(1, -1), vec2f(-1, 1),
    vec2f(-1, 1), vec2f(1, -1), vec2f(1, 1));
  return vec4f(q[i], 0.5, 1.0);
}
@fragment fn litFs() -> @location(0) vec4f { return vec4f(0.8, 0.7, 0.5, 1.0); }
@fragment fn groundFs() -> @location(0) vec4f { return vec4f(0.2, 0.2, 0.3, 1.0); }
""")

(data :name mesh (cube :format [position3]))
(buffer :name meshVB :usage [vertex] :data mesh)
(buffer :name cam :size 64 :usage [uniform copy-dst])
(texture :name shadowMap :size [512 512] :format depth32float
  :usage [render-attachment texture-binding])
(texture :name sceneDepth :size canvas :format depth24plus :usage [render-attachment])
(queue :name writeCam (write-buffer :buffer cam :offset 0 :data pngine-inputs))

(draw-graph :before [writeCam]
  ; A stage is the attachments a pass writes, plus the pipeline state every
  ; geometry drawn in it shares.
  (stage :name shadow
    (depth-stencil-attachment :view shadowMap
      :depth-clear-value 1.0 :depth-load-op clear :depth-store-op store)
    (depth-stencil :format depth32float :depth-write-enabled true :depth-compare less)
    (primitive :topology triangle-list))
  (stage :name color
    (color-attachment :view context-current-texture
      :clear-value [0 0 0 1] :load-op clear :store-op store)
    (depth-stencil-attachment :view sceneDepth
      :depth-clear-value 1.0 :depth-load-op clear :depth-store-op store)
    (depth-stencil :format depth24plus :depth-write-enabled true :depth-compare less)
    (bind-group :name sceneBG :group 0
      (entry :binding 0 :buffer cam)))

  ; A geometry is its buffers, its vertex layout, ONE draw command, and an
  ; (in …) for each stage it appears in.
  (geometry :name mesh :vertex-buffers [meshVB]
    (vertex-buffer :array-stride (* 4 3)
      (attribute :shader-location 0 :offset 0 :format float32x3))
    (draw :vertex-count 36)
    (in :stage shadow (vertex :module scene :entry depthVs))
    (in :stage color
      (vertex :module scene :entry litVs)
      (fragment :module scene :entry litFs)
      (primitive :topology triangle-list :cull-mode back)))
  (geometry :name ground
    (draw :vertex-count 6)
    (in :stage color
      (vertex :module scene :entry groundVs)
      (fragment :module scene :entry groundFs))))
```

That compiles to three pipelines, two bind groups and three render passes, run
in stage order: `shadow__mesh`, `color__mesh`, `color__ground`. Written by
hand it is roughly twice the lines, and every one of them repeats something.

Every child form above is the ordinary form of that name — the
`(depth-stencil …)` a pipeline takes, the `(color-attachment …)` a pass takes,
the `(bind-group …)` with `:layout` left out from *Derived bind groups*. The
graph copies what you wrote into what it emits, so nothing here is a second
spelling to learn.

What the graph fills in for you:

- **The `(color-target …)` list**, one per color attachment of the stage, in order:
  `preferred-canvas-format` for `context-current-texture`, otherwise the named
  texture's own `:format`. This is why an `(in …)`'s `(fragment …)` states no
  targets and why blending is not expressible in a graph yet — write those
  passes by hand.
- **The bind group's `:layout`**, per generated pipeline, with
  `:prune-unused` always on. One entry list therefore serves stages whose
  entry points reach different subsets of it, and the auto-layout desync that
  aborts at `set_bind_group` cannot be written here at all.
- **The load/store sequencing.** The stage's `:load-op` / `:depth-load-op` and
  its clear values land on the FIRST pass of the stage; every later pass
  loads. Its `:store-op` / `:depth-store-op` land on the LAST; every earlier
  pass stores. So `shadowMap` is cleared once and then accumulated, and
  reordering the geometries cannot move the clear.
- **The frame.** The graph emits the document's `(frame …)` and names its
  passes in stage order. `:before` and `:after` are the way a hand-authored
  queue or pass composes with it — `examples/draw_graph_after.sjon` writes the
  uniforms in `:before` and blends a border over the finished scene in
  `:after`. The two are not interchangeable: the stage clears its attachment,
  so the same overlay moved to `:before` renders and is then wiped.

The names are `<stage>__<geometry>` for the pass, `<stage>__<geometry>__pipe`
for the pipeline and `<group>__<geometry>` for each bind group, which is what
you will see in `pngine inspect` and in a diagnostic.

The rules, each one a compile-time answer:

- **A geometry states its draw once,** and appears in a stage through an
  `(in :stage …)`. A geometry with no `(in …)` is refused (it is drawn
  nowhere); a stage no `(in …)` names is refused too, since it would emit no
  pass and its attachments would never be cleared.
- **State merges one way.** A `(primitive …)` inside an `(in …)` replaces the
  stage's; `(depth-stencil …)` is the stage's alone. A stage whose geometries
  wanted different depth state is two stages.
- **The vertex layout belongs to the geometry.** The `(in …)`'s `(vertex …)`
  admits `(constant …)` and nothing else — the `(vertex-buffer …)` children
  sit on the geometry, where they are written once for every stage.
- **A stage's bind groups are `:group 0..N-1`,** distinct, because a pass
  binds them as a dense positional list.
- **The graph owns the frame.** A `(frame …)` or a `(pass-graph …)` elsewhere
  in the document is refused: two frames compile and the runtime runs the
  first, which is not visible in the source.
- **Multisampling is out.** The graph emits no `(multisample …)`, so an
  attachment texture with `:sample-count` above 1 is refused rather than
  paired with a single-sampled pipeline.
- **A stage renders wherever a pass can.** `(color-attachment :view …)` takes
  `context-current-texture` or a `(texture …)` name, and the stage's
  `(color-target :format …)` is derived from whichever it is — the canvas format, or
  that texture's own `:format`. `examples/draw_graph_offscreen.sjon` is two
  stages over one intermediate.
- **Blending is a stage's, through a `(color-target …)` child.** It carries the blend
  state and the write mask and *not* the format, which is the attachment's; a
  stage's targets pair with its `(color-attachment …)` children by position, so
  it declares one per attachment or none at all. Two geometries that wanted
  different blending are two stages, the same way two that wanted different
  depth state are — and since the load/store rewrite is per stage, a second
  stage over the same attachment with `:load-op load` composes with the first
  for free. `examples/draw_graph_blend.sjon` is that shape: an opaque base,
  then an additive pass.

`examples/webgpu_shadow_mapping_graph.sjon` is the worked version: it is
`webgpu_shadow_mapping_fragments.sjon` with its four pipelines, four passes
and one bind group replaced by a 2×2 graph, and the two render the same
pixels.
### `(step-group …)` and running two graphs in one frame

A graph is several passes, and a frame step is one name. That is the whole
reason each container used to emit the document's `(frame …)` and refuse the
other: there was no name for the SET of passes a graph builds, so a
hand-written frame had nothing to say.

`(step-group :name … :perform […])` is that name. It is a compile-time form —
the emitter inlines a group's steps wherever the group is named, so a frame over
groups emits exactly the ops the same passes listed by hand would, and nothing
about it reaches the wire.

**A graph with a `:name` emits a step group instead of a frame**, and the
document writes the frame:

```sjon
(shader-module :name sceneShader :code """
@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-0.8, -0.6), vec2f(0.8, -0.6), vec2f(0.0, 0.7));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(0.95, 0.6, 0.25, 1.0); }
""")
(texture :name sceneColor :size canvas :format rgba8unorm
  :usage [render-attachment texture-binding])

(draw-graph :name scene
  (stage :name main
    (color-attachment :view sceneColor
      :clear-value [0 0 0 1] :load-op clear :store-op store))
  (geometry :name tri
    (draw :vertex-count 3)
    (in :stage main
      (vertex :module sceneShader :entry vs)
      (fragment :module sceneShader :entry fs))))

(pass-graph :name post
  (pass :name vignette :reads [sceneColor] :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      let c = textureSample(sceneColor, samp, uv).rgb;
      let vig = 1.0 - smoothstep(0.35, 0.85, distance(uv, vec2f(0.5, 0.5)));
      return vec4f(c * vig, 1.0);
    }
  """))

(frame :name main :perform [scene post])
```

The order is the frame's, stated once, where a reader looks for it — not the
order the two hooks happened to emit in. `examples/graph_compose.sjon` is the
worked version, with three lit cubes into the intermediate.

**A frame over a named graph performs a selection, and per-pass selection by
name is a designed surface, not an accident of the emitter.** The names are
the author's own, carried through lowering deliberately (a frame step is one
namespace across render-pass, compute-pass, queue and step-group names, so a
pass name collides with nothing), and the emitter resolves each step by name
against lowered and hand-written passes alike, which is why frames are emitted
after passes on purpose. The group's `:perform` is the menu, stated in the
document's own text: in front of each pass sit the two uniform-write queues
the hook spliced there (`<pass>__uq`, `<pass>__pq`), so the unit of removal is
visible without knowing the lowering. The frame may perform any sublist.
Leaving a pass's steps out mutes it: the pass stays in the graph, and its
textures are created at load like every other resource, so a later pass that
samples it by name keeps a valid binding and reads zero-initialised contents
until something writes them (or, in a live session that toggles the mute,
whatever was last rendered); nothing requires a group's every step to be
performed, and nothing withholds an unperformed pass's resources, so the
frame stays whole. The mute is the frame's `:perform`, which is the point:
view state in the document's own text, undoable, recorded, and answerable
later. One boundary: the canvas destination is fixed at lowering time (the
graph's last pass, or one named `main`, is the one lowered to
`context-current-texture`), so selection chooses what runs, not what the
canvas receives; mute the canvas-bound pass and the canvas keeps whatever it
last held.

**Soloing needs one step past selection: a canvas destination.** Performing a
middle pass shows nothing, because it renders into its own intermediate and
nothing targets the canvas. `:expose` publishes that intermediate as a render
pass of its own: `:expose [warp]` emits `warp__blit` (pngine's own blit shader
over `warp`'s intermediate, onto the canvas) and puts it in NO step list, so it
runs only when a frame names it. A named graph hands the frame to the document,
which makes the solo the frame's own `:perform`:
`[warp__uq warp warp__blit]` runs the pass's uniform write, the pass, and its
blit (the `<pass>__uq` entry is present when the pass names `pngine`, the same
queue mute's unit of removal includes). Restoring `[g]` runs the whole graph
again. Both edits are the document's own text, so solo carries mute's
properties: undoable, recorded, and answerable later. An absent or empty
`:expose` compiles to the same bytes as before the key existed; a name no pass
in the graph carries, a pass that already draws to the canvas, and a pass whose
`:format` pngine's blit cannot sample are each refused at lowering.

```sjon
(pass-graph :name g :expose [warp]
  (pass :name warp :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      let uv = pos.xy / vec2f(pngine.width, pngine.height);
      return vec4f(uv, 0.5 + 0.5 * sin(pngine.time), 1.0);
    }
  """)
  (pass :name main :code """
    @fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
      return vec4f(0.05, 0.05, 0.08, 1.0);
    }
  """))

(frame :name main :perform [warp__uq warp warp__blit])
```

`examples/pass_expose.sjon` is that document, and its committed trace shows the
solo: `warp` renders into its intermediate, `warp__blit` samples it onto the
canvas, and `main`'s steps are never executed.

**A graph with no `:name` still owns the frame**, exactly as both containers
always have, with `:before` / `:after` around its own steps. Every graph
document written before groups existed compiles to the same bytes.

The rules that follow, each a refusal:

- **An unnamed graph is the document's only frame owner.** A `(frame …)` beside
  it is refused at load, and so is another graph; the refusal names both ways
  out (give the graphs `:name` and perform them from one `(frame …)`, or drop
  the frame and put the step in `:before`).
- **A named graph needs a frame.** It emits a group and nothing else, so a
  document that names its graph and declares no `(frame …)` builds resources
  that never run.
- **`:before` / `:after` belong to the unnamed case.** A named graph does not
  emit the frame, so there is nothing for them to sit before or after; put the
  step in the `(frame …)` that performs the graph, on the side you want it.
- **A group chain that names its way back to its start has no expansion**, and
  is refused rather than expanded until the emitter gives up.

Groups are worth writing by hand too: a sequence named once and performed by
several `(frame …)` forms is the same shape, and they nest up to eight deep.

### Frame controls and guards

A control is a named f32 the host sets without rebuilding the document. One
value reaches two readers: a `(step-group …)` guard compares it, and a shader
reads the same slot through the `control-inputs` runtime data source, so the
branch and the draw cannot disagree.

```sjon
(define :name BLOOM_ON :value 0.001)
(control :name scene)
(control :name bloom :default 0.2)

(shader-module :name m :code """
@vertex fn vs(@builtin(vertex_index) i : u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0, 0.5, 0.1, 1.0); }
""")
(render-pipeline :name p :layout auto
  (vertex :module m :entry vs)
  (fragment :module m :entry fs (color-target :format preferred-canvas-format)))
(render-pass :name draw :pipeline p
  (color-attachment :view context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  (draw :vertex-count 3))
(render-pass :name blit :pipeline p
  (color-attachment :view context-current-texture
    :clear-value [0 0 0 1] :load-op clear :store-op store)
  (draw :vertex-count 3))
(step-group :name glow :when bloom :above BLOOM_ON :perform [draw] :else [blit])
(frame :name main :perform [glow])
```

`(control :name … :default …)` declares one slot:

- `:name` — a symbol, unique among controls. The schema refuses a second
  declaration of the same name. It becomes a WGSL struct member in
  `control-inputs`, so the compiler requires a WGSL identifier, and the host
  addresses it and reflected uniform fields by bare name, so the compiler also
  requires that it not collide with one. `time` is reserved by the compiler; a
  declared control cannot shadow the built-in.
- `:default` — the initial value: a literal, a bounded expression, or a bare
  `(define …)` name. Omitted, it is `0`. The compiler rejects a value that is
  not finite after f32 rounding.
- **Slots and the cap.** A document declares at most 64 controls; each gets a
  slot in declaration order, slot 1 for the first, and slot 0 is the engine's
  `time`. A 65th declaration is a located compile error.
- **Persistence.** A control holds its value until the host sets it again.
  `init()` restores the authored defaults, and both payload reload and device
  recovery call `init()`.

A `(step-group …)` gains `:when`, the comparison keys below, and `:else`:

| Key | Holds when the control is |
|---|---|
| `:is N` | equal to N (an exact f32 comparison) |
| `:is-not N` | not equal to N |
| `:below N` | less than N |
| `:above N` | greater than N |
| `:at-least N` | greater than or equal to N |
| `:at-most N` | less than or equal to N |

- `:when` takes one control name, or `time`. It runs the group only when
  every comparison key written holds, so two keys make a window
  (`:when time :at-least 10 :below 10.5`).
- With no comparison key, a bare `:when debug` runs the group when the control
  is nonzero — the natural spelling for a toggle.
- N is a compile-time number: a literal, a `(define …)` name, or a bounded
  expression such as `:below (* 8 BAR)`.
- `:else` names the steps that run when the guard does not hold. A comparison
  key or `:else` written without `:when` is a validation error, not inert
  input.
- Without `:when`, a step group behaves exactly as it always has.
- `:is` compares exact f32 values. A control that glides between values should
  use a `:below` cascade instead: `:below 0.5`, `:below 1.5`, `:else` splits
  the value's range with no gap (the select section below is the worked
  version). For a value that reaches the executor without passing the host
  API, every comparison with NaN is false except `:is-not`, and positive and
  negative zero compare equal.

`control-inputs` is a built-in `write-buffer :data` source: 4 bytes per
declared control, in declaration order, and nothing else. The frame's own
`write-buffer` carries them to the GPU. The compiler checks what an author can
get wrong here:

```sjon
(control :name bloom :default 0.2)
(buffer :name controlBuf :size 16 :usage [uniform copy-dst])
(queue :name writeControls
  (write-buffer :buffer controlBuf :offset 0 :data control-inputs))
```

- The buffer holds at least 4 bytes per control, and the write is at
  `:offset 0`. A uniform buffer is also at least 16 bytes, so one or two
  controls still size it 16 (the write covers 4·n of those bytes). Both
  checks keep the struct check below a plain member-by-member comparison.
- The buffer has no `:pool`. A pooled write would reach only one member of the
  pool.
- Every WGSL struct bound to that buffer agrees with the declarations: member
  `i` is an `f32` named after control `i`, in slot order. The struct may stop
  early, so a control added later for scheduling only forces no shader edit.
  When two modules bind the buffer, each struct is checked on its own.

The struct check is a WGSL join, so `--no-validate` skips it; the size, offset
and pool checks always run. A control that no shader reads needs no buffer and
no write.

A JS host sets a control with the `setUniform` it already has:
`setUniform(p, 'bloom', 0.6)`, `setUniforms(p, { bloom: 0.6 })`, or a draw's
`uniforms`. `getUniforms` lists each control marked `control: true`. The CLI
sets one with `--control bloom=0.6` on `render` and `inspect` (repeatable; an
unknown name or a non-finite value is refused before any output). A host
outside JavaScript writes the 65-entry table at `getControlPtr()`, or calls
the reference dispatcher's `set_control`; `docs/abi.md` gives the slot layout
and the three rules.

These forms and keys validate AND compile: `(control …)` emits its
`define_control` and the frame's `write_controls`, a `:when` group emits its
guards, and both executors run them.

#### Host-supplied per-draw values (playback hooks)

The frame program stays static while the host supplies per-draw values. A
control is the seam a shader author looks for: the host writes the same slot
through a uniform patch, and the frame's own `control-inputs` write carries it
to the guard and the shader in that draw. Nothing about the document changes
per frame, and no host value is serialized into the payload.

`play(p, { beforeDraw })` registers the synchronous host hook that runs once per
draw the stock player intends:

```js
play(p, {
  fps: 30,
  beforeDraw({ time, deltaTime, frameIndex }) {
    return { uniforms: { phase: 0.5 + 0.5 * Math.sin(time * Math.PI) } };
  },
});
```

The return is a patch with any of `uniforms`, `buffers` and `textures`, using
the same names and shapes as `setUniform`/`draw`. A control name addresses its
slot; a reflected field or a qualified `<buffer>:<path>` addresses its uniform;
the three maps use the same host-writer rules as every other draw. The patch
merges over writes deferred with `{ redraw: false }` (the hook wins a shared
name), and one draw carries the reduced time and the merged inputs together.

`fps` is a target draw rate for the same host call, not a rebase of the frame
program. A display frame that lands before the next `1/fps` slot draws nothing
and runs no hook; the hook's `deltaTime` is the forward playback-clock delta
since the previous driver draw (`0` on `seek`/`stop`/`setFrame`), wrapped by
`loop` and **unclamped** across a hidden-tab gap. Demand rendering and external
clocks keep calling `draw(p, { time })`; there is no second clock behind them.

What a hook can and cannot influence:

- It can supply `uniforms`, `buffers` and `textures` for that one draw. It
  cannot add, remove or declare controls or forms, and it cannot change the
  frame program.
- It cannot choose a frame through its return: `setFrame(p, name)` owns frame
  selection and the running transition absorbs it into the one draw.
- It cannot read pixels, query results or any GPU result. A hook returns
  inputs, never a rendered frame.
- It must be synchronous. A Promise or any thenable is refused with a named
  `PngineBeforeDrawError` (`source: "before-draw"`, code
  `before-draw-async`), reported through the instance's `onError`; a throw or
  a malformed top-level patch stops the loop by name as well.
- It is host-side JavaScript, never inside the payload. The PNG carries the
  static frame program and the control declaration, not the hook.

`beforeDraw: null` unregisters a hook; omitting the key keeps the registration,
so pause/resume and `restart()` preserve it. A new payload loaded through a new
`pngine()` instance starts with no registration and must be given
`play(p, { beforeDraw })` again. `examples/play-phase.sjon` is the worked
document: one `phase` control, a `control-inputs` write, a guard and two shader
arms, all static.

#### What a document declares, as data

A host that drives guards needs the document's controls, guards and frames
without parsing prose. `pngine validate file.sjon --json` states them under
`frameProgram`, read off the finished compile — nothing is re-parsed, so it is
the program the artifact runs. Every row carries every key, so a consumer never
branches on a document's shape. For the first guard of
`examples/frame_guards.sjon`, which declares one control and two guards:

```json
{
  "controls": [{ "name": "scene", "type": "f32", "default": 0, "slot": 1 }],
  "guards": [
    {
      "name": "window", "kind": "step-group", "control": "time", "slot": 0,
      "when": [{ "op": "at-least", "value": 2 }, { "op": "below", "value": 8 }],
      "perform": [{ "id": "redPass", "kind": "render-pass" }],
      "cases": [],
      "else": [{ "id": "bluePass", "kind": "render-pass" }]
    }
  ],
  "groups": [],
  "frames": [
    {
      "name": "main", "init": [], "before": [],
      "perform": [
        { "id": "window", "kind": "step-group" },
        { "id": "overlay", "kind": "step-group" }
      ]
    }
  ]
}
```

- `controls` — one row per `(control …)` in declaration order: `name`, `type`,
  `default` and `slot`. A control's default and slot are stated here and
  nowhere else: in `uniformIdentity` it is a name in the `controls` namespace
  with no binding range, because it is not a uniform field. Slot 0 is the
  engine's own `time` and has no row.
- `guards` — one row per guarded step-group, and one per `(select …)`: the
  `control` it reads and that control's `slot` (`0` for `time`), every
  comparison key as one `{ "op", "value" }` in `when`, and the steps `perform`
  and `else` select. The six ops are `is`, `is-not`, `below`, `above`,
  `at-least` and `at-most`; a bare `:when toggle` is reported as the comparison
  the payload carries, `is-not 0`. A select fills `cases` — each arm's `when`
  and `perform` — and leaves `when` and `perform` empty; the continuations its
  lowering invents are not rows.
- `groups` — named step groups with no guard: `name`, `kind` and `perform`.
- `frames` — one row per `(frame …)`: its `name` and, in order, the steps of
  `:init`, `:before` and `:perform`. A step is the `id` the document names it
  by and the `kind` of the form that declares it (`render-pass`,
  `compute-pass`, `queue`, `step-group`, …), as authored: a named group is one
  id, not the passes it lowers to. Pass names are not carried by the payload,
  so a host that numbers passes by position is assuming one pass per step.

The block is emitted only for a document that compiled; a failure keeps its
error envelope, which carries no reflection.

#### The work the frame performs, as data

`frameProgram` also describes the work itself, read off the same compile: what
a host needs to identify a pass and to see what it touches before anything is
baked. Nothing in the block is guessed — what the description cannot state
reads `unknown`, or is named under `uncertain`.

- `work[]` — one row per declared pass and queue: its `id`, `kind` and
  `origin`, its `pipeline`, its `attachments` (each with its `loadOp` and
  `storeOp`), its `commands` (each draw or dispatch with its `counts`), the
  `bindings` it sets, and `accesses` — what it does to each resource (`define`
  for a clear, `read`, `write`) and `via` what (an `attachment`, a `binding`, a
  buffer or a `queue` write). `unboundBindings` names a slot its pipeline
  reaches and no group sets, which the browser refuses when the bind group is
  created.
- `occurrences[]` — the frame as it is submitted: every step site in order,
  with its `frame`, its `list` (`init`, `before` or `perform`), the `path` of
  the groups expanded to reach it, the guard `under` whose arm holds it and its
  `order`. A pass a frame names twice is two rows.
- `resources[]`, `modules[]` and `origins[]` — each resource's format, sample
  count, extent and scale; each module's bindings, struct layouts and entry
  points; where each name was declared.
- `work[].skip` — whether a frame may skip that pass, judged as if a request
  named it alone. `verdict` is `safe`, `unsafe` or `unknown`; `hazards` groups,
  by resource, the readers that would be left without a producer, each by its
  `order` in `occurrences[]`, and its `kind` says why: a missing clear, a stale
  update, a resolve target, indirect arguments, feedback from before the pass,
  a cycle, or the canvas being presented. `readers` are the readers that stay
  covered. A queue, a pass only `:init` performs and a pass no frame performs
  carry `null`.

`tests/fixtures/tide/README.md` lists every key of every row.

### `(activate …)`: a host asks for a guarded pass

A host that assembles a document can ask for a pass to run only under a
condition without rewriting the authored file. `(activate …)` is that request,
sent in a document of the host's own after the import:

```sjon
(import :file "show.sjon")

(activate :name chorus :when look :is 1 :perform [drawSquare])
```

The compiler wraps every place a frame performs each named pass with the guard
a hand-written
`(step-group :name chorus :when look :is 1 :perform [drawSquare])` would have
written there, and leaves everything else as it is. Sent through the same
import, the request bakes to the hand-written artifact, byte for byte.

- `:name` — the request's name, and the name of the guard it becomes, in the
  frame program's one namespace.
- `:when` — the control it reads (`time`, or a declared `(control …)`) and the
  comparison keys from the table above. Required.
- `:perform` — one to 64 `(render-pass …)` or `(compute-pass …)` names. A
  queue, a step group and a select are refused.
- Two requests on one pass are alternatives. A request repeating an earlier
  one's passes on the same condition folds into it. A pass named at two sites
  is wrapped at both. A pass that no frame performs outside `:init` is refused.

**Whether a frame may skip the pass is decided before anything is baked**, by
the rule under `work[].skip`. A request that would leave a reader without a
producer is refused: the compile fails with a located error at the request
naming the producer, the consumer, the resource and where each stands. A
request the description cannot decide — a `read_write` storage binding, a
module with no reflection, a pooled resource — is kept: it is not applied, the
pass stays unconditional, and a warning states what was not stated. A request
safe on its own that loses a producer to another request is kept too. Nothing
is inferred from a vertex count or from how a frame looks.

The smallest program with a request has a pass that clears a target, the pass
the request guards, and a pass that presents:

```sjon
(control :name look)

(texture :name scene :size [256 256] :format rgba8unorm
  :usage [render-attachment texture-binding])

(shader-module :name m :code """
@vertex fn vsFull(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@vertex fn vsSquare(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var q = array<vec2f, 6>(vec2f(-0.5, -0.5), vec2f(0.5, -0.5), vec2f(0.5, 0.5),
                          vec2f(-0.5, -0.5), vec2f(0.5, 0.5), vec2f(-0.5, 0.5));
  return vec4f(q[i], 0.0, 1.0);
}
@fragment fn fsBackdrop() -> @location(0) vec4f { return vec4f(0.1, 0.1, 0.8, 1.0); }
@fragment fn fsSquare() -> @location(0) vec4f { return vec4f(0.1, 0.8, 0.1, 1.0); }
""")

(shader-module :name present :code """
@group(0) @binding(0) var sceneTex: texture_2d<f32>;
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs(@builtin(position) pos: vec4f) -> @location(0) vec4f {
  return textureLoad(sceneTex, vec2i(pos.xy), 0);
}
""")

(render-pipeline :name backdropPipe :layout auto
  (vertex :module m :entry vsFull)
  (fragment :module m :entry fsBackdrop (color-target :format rgba8unorm)))
(render-pass :name backdrop :pipeline backdropPipe
  (color-attachment :view scene :load-op clear :store-op store)
  (draw :vertex-count 3))

(render-pipeline :name squarePipe :layout auto
  (vertex :module m :entry vsSquare)
  (fragment :module m :entry fsSquare (color-target :format rgba8unorm)))
(render-pass :name drawSquare :pipeline squarePipe
  (color-attachment :view scene :load-op load :store-op store)
  (draw :vertex-count 6))

(render-pipeline :name presentPipe :layout auto
  (vertex :module present :entry vs)
  (fragment :module present :entry fs
    (color-target :format preferred-canvas-format)))
(bind-group :name presentBinds :layout presentPipe :group 0
  (entry :binding 0 :texture scene))
(render-pass :name finish :pipeline presentPipe :bind-groups [presentBinds]
  (color-attachment :view context-current-texture :load-op clear :store-op store)
  (draw :vertex-count 3))

(activate :name squareWhenLook :when look :is 1 :perform [drawSquare])

(frame :name main :perform [backdrop drawSquare finish])
```

The square is safe to skip because the backdrop defines the scene target and
the pass that presents reads it. `validate --json` states the request twice:
as a `guards` row with `kind: "activate"`, and in `activations[]`:

```json
{
  "name": "squareWhenLook",
  "control": "look",
  "slot": 1,
  "when": [{ "op": "is", "value": 1 }],
  "perform": [{ "id": "drawSquare", "kind": "render-pass" }],
  "applied": true,
  "verdict": "safe",
  "sites": [{ "frame": "main", "list": "perform", "order": 1 }],
  "hazards": [],
  "foldedInto": null
}
```

`applied` and `verdict` say what became of it; `sites` where it wrapped, each
an `order` in `occurrences[]`; `hazards` why a kept request was not applied,
each row in full with both sites and their declarations — a refused request
has no row, because the compile stops; `foldedInto` the earlier request it
repeated. An authored `(step-group …)` guard is not judged: it compiles as
written, and only `work[].skip` says what skipping its passes would do.
`docs/capabilities.md` lists the request with the guarded step group: `mini`
and direct HTML refuse it.

### `(select …)`: the first case that holds

A select picks between whole step lists on one control. It is sugar —
`pngine/select-v1` lowers it to the chain of guarded step-groups a hand-written
document spells out, so a frame names the select exactly as it names a group:

```sjon
(control :name scene)

(shader-module :name m :code """
@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  return vec4f(p[i], 0.0, 1.0);
}
@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0, 0.25, 0.1, 1.0); }
""")
(render-pipeline :name p :layout auto
  (vertex :module m :entry vs)
  (fragment :module m :entry fs (color-target :format preferred-canvas-format)))
(render-pass :name linePass :pipeline p
  (color-attachment :view context-current-texture :clear-value [1 0 0 1] :load-op clear :store-op store)
  (draw :vertex-count 3))
(render-pass :name gatesPass :pipeline p
  (color-attachment :view context-current-texture :clear-value [0 1 0 1] :load-op clear :store-op store)
  (draw :vertex-count 3))
(render-pass :name ringPass :pipeline p
  (color-attachment :view context-current-texture :clear-value [0 0.3 1 1] :load-op clear :store-op store)
  (draw :vertex-count 3))

(select :name backdrop :on scene
  (case :is 0 :perform [linePass])
  (case :is 1 :perform [gatesPass])
  :else [ringPass])

(frame :name main :perform [backdrop])
```

which is `(step-group :name backdrop :when scene :is 0 :perform [linePass]
:else [backdrop__case1])` followed by `(step-group :name backdrop__case1
:when scene :is 1 :perform [gatesPass] :else [ringPass])` — the first group
keeps the select's name, continuations follow the hooks' double-underscore
convention, and the hand-written twin of the example above ships as
`examples/select_backdrop_hand.sjon` (the pair compiles to the same payload).

- A select carries 1 to 64 cases. The bounds are the schema's: an empty select
  is refused on its head, a 65th case on the 65th child.
- `:name` — the select's name; the first group of the chain keeps it, so a
  frame names the select itself.
- `:on` — the control every case compares: `time`, or a name declared by
  `(control …)`. It becomes `:when` on every group the lowering emits.
- `:else` — the steps that run when no case holds; it becomes the last
  group's `:else`. With no match and no `:else`, the select does nothing.
- Each `(case …)` carries one to six comparison keys from the table above and
  `:perform`. At least one comparison key — the default belongs in `:else`,
  and a bare case is refused on its own span (the schema carries the 1..64
  case count, not the at-least-one-key rule).
- Cases are tried in source order and the first match wins. Overlap is legal —
  that is what makes a `:below` cascade work: `:below 0.5`, `:below 1.5`,
  `:else` splits the control's range with no gap.
- A case whose comparison an earlier case's comparison already covers —
  `:below 10` written after `:below 12`, or the same `:is` twice — can never
  run, and `pngine validate` warns about it. The warning fires only where the
  reasoning is exact (compile-time constants, interval containment); the
  legal cascade above does not warn.

### `(mip-chain …)`: generate the levels with ordinary passes

A mip chain is the same sugar argument one texture over: level 0 is your
input, levels 1..`mip-level-count-1` are generated by ordinary render passes,
and the whole chain is one named step your frame schedules. `pngine/mips-v1`
lowers the form to per-level texture views, one linear sampler, a fullscreen
module/pipeline for the texture's format, a bind group and a render pass per
generated level, and a `(step-group …)` holding those passes in ascending
order. Nothing runs at load time; scheduling the group in a frame is the
entire execution model.

```sjon
(texture :name mipTex :size [100 100] :format rgba8unorm
  :mip-level-count 4
  :usage [texture-binding render-attachment])

(mip-chain :name fillMips :texture mipTex)

(frame :name main
  :before [uploadLevel0]   ; the write that fills level 0
  :perform [fillMips draw]) ; the chain, then the draw that samples it
```

- `:name` — the generated `(step-group …)`'s name. A frame performs it like
  any other step. Its resources are named deterministically `<name>__…`, so
  the whole `<name>__` prefix belongs to the chain: a document that already
  declares a form in it (or another form with the exact same name) is refused
  at that form, because a synthetic resource must never silently replace an
  authored one.
- `:texture` — the `(texture …)` to generate. Level 0 is the input and is
  never overwritten by the chain.

#### What it generates

For a texture with `:mip-level-count N`, each generated level `L` in
`1..N-1` gets:

- `(texture-view <name>__srcL …)` — level `L-1`, one mip, sampled;
- `(texture-view <name>__dstL …)` — level `L`, one mip, the colour attachment;
- `<name>__bgL` — a bind group binding the sampled view at 0 and the chain's
  sampler at 1;
- `<name>__passL` — a render pass that clears `dstL` and draws one fullscreen
  triangle through the chain's pipeline.

Once per chain it also emits `<name>__sampler` (linear min/mag), one
`<name>__shader` module, one `<name>__pipe` pipeline for the texture's format,
and the authored-named `(step-group …)` whose `:perform` is
`[<name>__pass1 … <name>__pass(N-1)]`. The one sampler, module and pipeline
serve every level; the shader is a shared constant, never per-level string
assembly. The passes use each level's ordinary extent — `50×50`, `25×25`,
`12×12` for a 100×100 four-level chain — and write `dstL` through plan 09's
tagged attachment-view record, not the base texture.

#### Ordering rules

- Level `L` samples level `L-1` and writes `L` exactly once. The emitted group
  is ascending; there is no other order inside it.
- Level 0 never gains a pass or an attachment view. The chain only samples it,
  so a level-0 queue write in `:before` (or earlier in `:perform`) survives the
  frame instead of being overwritten by generation.
- Scheduling is only a frame naming the group, in `:perform` or `:init`.
  Performing it twice runs it twice; there is no once-per-payload expansion of
  the group itself. VGPU-09's `:init` can name the group because every generated
  pass is offscreen, and it can name the level-0 queue write too; put the write
  **before** the group in the same `:init` list so the first generated pass
  samples initialized bytes.
- Source order remains execution order. `:before` runs before `:perform`, and
  entries within a list run in the order written.

#### What it refuses

Every shape the render chain cannot serve is a located refusal on the
`:texture` key (or on the colliding authored form), not a GPU validation
surprise:

| Requirement | Why |
|---|---|
| `:dimension 2d` (default), one layer, `:sample-count 1`, no `:pool` | each level is written as a 2d render target, one sample and one layer at a time |
| `:mip-level-count` above 1 | a one-level texture is `nothing-to-generate`; the chain never emits an empty step-group |
| `:usage` lists both `texture-binding` and `render-attachment` | level N samples N−1 and is rendered into |
| a filterable, color-renderable `:format` | the generated pass samples through a linear sampler and writes a color attachment; there is no fallback shader |

A zero or otherwise invalid `:mip-level-count` is refused by the ordinary
texture-descriptor rules before the chain lowers. `preferred-canvas-format` is
allowed because both formats it can resolve to (`bgra8unorm`, `rgba8unorm`)
satisfy both properties; `:size canvas` and an `(image-bitmap …)`-derived
extent are allowed too. The browser's canvas-bound resize rebuild recreates the
explicit texture views and the bind groups that name them from their recorded
recipes before the next pass, so a generated view is not kept with a stale
extent.

#### What it deliberately does not do

- No automatic generation: a host write, a frame or an upload does not trigger
  a chain. The author schedules the group explicitly, per frame.
- No level-0 write and no hidden queue upload. `writeTexture` remains the raw
  byte operation; this sugar never calls it.
- No compute exact-average variant substituted under the same pixel claim. The
  hand-written compute chain in `examples/webgpu_generate_mipmap.sjon` remains
  a different, explicitly scheduled alternative.
- No 1D/3D/array/depth/compressed/pooled generation, no MSAA levels, and no
  format or shader fallback. Those shapes need a separately specified
  lowering; they are refused here.
- No byte-identity claim with the hand twin. Authored forms emit grouped by
  kind and lowered forms in hook order, so the claim is **pixel** equivalence.

#### Twin and evidence

`examples/mip_chain_view.sjon` is the pixel-evidence sugar document (64×64
power-of-two and 100×100 non-power-of-two chains); its hand twin
`examples/mip_chain_view_hand.sjon` writes the same program in core forms.
The render corpus holds the `mip_chain_view`/`mip_chain_view_hand` rows
against each other at pixel level on the Metal host, and their golden traces
pin the lowered order. The original `mip_chain`/`mip_chain_hand` pair remains
the lowering/order fixture. The browser/GPU pixel evidence is
`tests/e2e/fixtures/evidence/mip-chain-pixels-2026-11-21.json`: four
sugar/twin cases, levels 0..3, `twinDelta: 0`; the harness and its reproduction
commands are documented in `tests/e2e/fixtures/mip-chain-harness.html`.

## Validating a document

`pngine validate` answers two different questions, and the output keeps them
apart.

1. **Is the source sound?** Parse, lowering, schema and WGSL checks report as
   `status: "ok" | "error"` with located `diagnostics`.
2. **Can a named surface execute it?** `--target <name>` is repeatable:
   `viewer`, `dev`, `core`, `mini`, `html`, `play`, `inspect`, `deep-inspect`,
   `native`, `node`.

Those answers belong to three separate layers, and a yes at one layer never
implies a yes at the next:

| Layer | Question it answers | Where the answer lives |
|---|---|---|
| Validation | Is the document sound SJON and WebGPU source? | `status` and `diagnostics` |
| Target support | Can a named pngine surface execute the compiled payload? | `targets` and `requirements` here; the generated matrix |
| Adapter support | Does this GPU adapter offer the device feature or limit the payload asks for? | the runtime's own adapter/device query, never a surface cell |

`--target` takes the registry's surface names:

| Name | Surface |
|---|---|
| `viewer` | The production browser player (worker plus embedded executor). |
| `dev` | The full browser development runtime. |
| `core` | The low-level dispatcher for a host that supplies its own GPU calls. |
| `mini` | The main-thread player for flat pNGf payloads (no WASM). |
| `html` | Direct self-contained HTML code generation. |
| `play` | The offline player page, which embeds the general dev runtime. |
| `inspect` | The MockGPU reference dispatcher. |
| `deep-inspect` | The shipping executor under WAMR. |
| `native` | The CLI's wgpu-native backend (`--frame`). |
| `node` | No Node surface exists yet; every cell refuses it. |

The generated matrix — one row per execution requirement, one cell per
surface, and a separate device-requirements column — is
`schema/surface-capabilities.json` (machine-readable) and `docs/capabilities.md`
(the same cells with their reasons and anchors); `validate --json` reads the
same registry, so a target verdict and the published cell cannot disagree.

### A target verdict is not a source verdict

A document that is valid can still be refused by a surface: `mini` has no
control table, direct HTML has no guard table, and `node` does not exist yet.
Such a refusal never changes `status` from `"ok"` and never appears in
`diagnostics`; it is reported in the separate `targets` verdict, in the order
the flags were given. Asking for a check and getting a refusal is a failed
check, so it exits 1 — while the document remains valid.

`unknown` is not support. When the registry cannot establish what a surface
does from the shipping code — for example, `inspect` creates no device, so
whether authored device limits would be accepted cannot be established — the
target's verdict is `supported: false` with a reason saying it is
unestablished. It is never reported as a clean bill of health.

A document can also reach no requirement at all: a `(define …)`-only document
is valid input, but it declares nothing the executor can run. An empty reached
set establishes nothing, so every requested target is refused with code
`unknown` and the pseudo requirement id `document.empty` (no payload can reach
it — it names the refusal itself), with the reason that this surface's support
cannot be established.

The same registry check is available on the other two commands that produce a
payload-facing answer:

- `pngine compile x.sjon --target mini` checks the compiled payload **before**
  writing an artifact; a refusal exits 1 and leaves an existing destination
  byte-identical (with `--no-validate` the structural check still runs).
- `pngine inspect image.png --target html --json` reads the payload(s) back.
  Each `payloads[]` entry carries its own target verdicts and flattened
  `supported`/`refusals`, and a PNG gains a `container` aggregate over every
  payload, so one refused payload cannot be hidden by another's support. A bare
  `.pngb`/`.sjon` reports the same top-level `targets` array as `validate`.

With `--json`, a successfully compiled document also carries `requirements`
(the registry rows the payload reaches, in registry order; `features` and
`limits` appear only on the row that owns them), `dependencies` (the files the
compile read, resolved and deduplicated), and `uniformIdentity` (the
compile-time uniform destinations: `rows` as `<buffer>:<path>` qualified names,
the separate `controls` namespace, `pools` as buffer-name/member-count facts,
the bare-name `ambiguities`, and the typed `conflicts`). Only a conflict whose
two sides share a qualified name and disagree on the LEAF's physical facts makes
that name resolve to nothing: a different buffer id (`different_destination`), a
different physical offset or size (`different_range`), a different bind-group
slice (`sliced_binding`), or a different leaf type or element count
(`incompatible_layout`). Module, binding variable, group/binding slot, pool tag
and lowering stage are provenance, not destination: two modules declaring the
same field over one buffer with the same physical layout are one destination and
that name resolves. The runtime derives the kind from the same wire rows with
the same ladder, so `validate --json` and `setUniform` cannot name one pair two
ways. A pre-fix payload can carry more than two rows for one name; the runtime
folds all of them — a leaf-equal repeat is the compiler's dedupe, and the first
physically conflicting row is retained as the pair, so a third row's genuine
conflict cannot hide behind an earlier repeat. A `multiple_buffers` fan-out
conflicts across two *different* names, so
each qualified spelling still resolves and only the shared bare path is
ambiguous.

Each `dependencies` row is `{kind, path, sha256, size}`: the digest and the
byte count of what the compile read, taken once at the read — the same values
the manifest records. `inputRevision` is one digest over the document and every
input its compile read, so a host records it with a description and compares it
on a later run: a description made before an input moved cannot pass for a
current one.

A bind-group entry's `:offset`/`:size` binds a buffer slice. Each row records
the slice as `sliceOffset`/`sliceSize`, and its `offset` is the PHYSICAL sum of
the slice offset and the struct field offset. A single slice is therefore one
physical range and resolves at that offset. When one qualified name is reached
through more than one slice it is a `sliced_binding` conflict and there is no
single destination; the name is not addressable until the wire slice defines a
selector, so it resolves to nothing. A conflict's message recommends
recompiling with this pngine, because a payload compiled before the leaf-fact
rule can carry a provenance-only pair that a current compile deduplicates; for
a genuine byte-destination conflict, `writeBuffer` remains the escape hatch.
`--verbose` prints one line per row, ambiguity and conflict. These
describe the table and the runtime's shared resolver: qualified names and unique
bare paths resolve through it, ambiguous bare paths are refused with their
qualified spellings, and only pre-identity payloads retain last-parsed-wins
routing with a deprecation diagnostic. A source error omits all three keys:
there is no payload to describe.

Exit codes for the target path: `0` every requested target supported; `1` at
least one requested target refused, or a usage error such as a missing or
unknown `--target` name (the source may still be valid). A refusal and a usage
error share exit 1, but the JSON separates them: a refusal keeps `status: "ok"`
and appears in `targets[].refusals`, while a usage error writes no stdout at
all. `2` is reserved for a file-I/O failure, as in the rest of the CLI.

### A file the compile could not read

A `:file` that produces no bytes is a located error like any other, and its
evidence is also data a host can act on. `pngine validate x.sjon --json` gives
the diagnostic a stable `code` and, for a read failure, the `requestedPath` it
tried:

```json
{
  "severity": "error",
  "line": 1,
  "column": 28,
  "endLine": 1,
  "endColumn": 50,
  "code": "file_not_found",
  "requestedPath": "lib/scene_lib.wgsl",
  "message": "cannot read './lib/scene_lib.wgsl': no such file — the path is resolved against the document's directory (the cwd for piped source)"
}
```

| Code | Cause |
|---|---|
| `file_not_found` | The path is well formed and nothing is there: a fragment, a data file, or a package's `pngine.package.json` where the locator searched for it. |
| `file_invalid_path` | Absolute, carrying a drive letter, or climbing out of the document's directory with `..`. |
| `file_symlink_refused` | A directory or file on the path is a symbolic link. The path rules are text-only, so a link is refused rather than followed. |
| `file_too_large` | The file is at or over the byte limit for its kind: 1 MiB for a WGSL fragment, 256 KiB for a package manifest, 16 MiB for an imported document. |
| `file_unreadable` | The host would not hand the bytes over: a permission bit, a directory named as a file, or a browser compiler with no file table. |

`requestedPath` is the path relative to the compile root with a leading `./`
removed; a refused path keeps the spelling the document used. It is
best-effort in one way: the diagnostic sink keeps paths in a fixed-size arena,
and a path it has no room for is left out, never truncated, since a truncated
path would name a file nobody tried. The `code` is always there. A host that
must not miss a path reads the failed-attempt record.

**The failed-attempt record.** Every command that compiles — `pngine <input>`,
`compile` and `render` — writes the `--manifest` file atomically and only when
the compile succeeded, so a manifest on disk always describes the artifact
beside it. A failure leaves an existing manifest untouched and — because
`--manifest` was asked for — prints one JSON object to stdout: the attempt
record, the files it did read and the one it could not.

```json
{
  "version": 1,
  "status": "failed",
  "compilerVersion": "<version>",
  "root": "<tree>/program.sjon",
  "options": {
    "embedExecutor": true,
    "minifyShaders": false,
    "validateShaders": true,
    "executorsDir": null
  },
  "optionsHash": "c05c66be66307787d5fb84d0034e354c41476167d9f606ee8f50aabbbcc5d67b",
  "read": [
    {
      "kind": "sjon-root",
      "path": "<tree>/program.sjon",
      "displayPath": "program.sjon",
      "sha256": "8802ee3ea64cec42535c5f6bd1ab41bba1ee46a8bdf559e4bb6f7ce00ec598d2",
      "size": 481
    }
  ],
  "unresolved": [
    {
      "kind": "wgsl-fragment",
      "path": "<tree>/lib/scene_lib.wgsl",
      "displayPath": "lib/scene_lib.wgsl",
      "code": "file_not_found",
      "referrer": {
        "path": "<tree>/program.sjon",
        "displayPath": "program.sjon",
        "line": 1,
        "column": 28
      }
    }
  ],
  "error": "EmitError"
}
```

`<tree>` and `<version>` stand for the compile root's directory and the
compiler's own version. The record has no `output`, and `read` where a manifest
has `inputs`:

- `read[]` — every input the attempt consumed before it failed, in the
  manifest's own row shape (`kind`, `path`, `displayPath`, `sha256`, `size`).
- `unresolved[]` — the path that could not be read. `path` is absolute: it is
  what a watcher watches. `displayPath` is the same path relative to the
  compile root's directory; `code` is one of the five above; and `referrer` is
  the form that named the file — its document, and the 1-based line and column
  of the path inside it. A root names itself, at line 0.
- `error` — the compiler's error name, for a log. Never branch on it; each
  row's `code` is the stable part.

The walk stops at the first file it cannot read, so one attempt names one
unresolved path and a host recovers missing files one creation at a time. A
failure that is not a read failure — a shader that does not validate, two
package manifests that disagree — prints an attempt with an empty `unresolved`
and every file under `read`; its reason is in the located diagnostic. stderr
and the exit codes do not change: `2` when the root itself could not be read,
`3` when the compile failed. Without `--manifest` a failure prints nothing on
stdout, as it always did. Versioned examples of both records, produced by
`tests/npm/clock-production-fixtures.test.js`, are committed under
`tests/fixtures/clock-production/examples/`.
