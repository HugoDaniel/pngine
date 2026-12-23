# PNGine NPM Package

The WebGPU spec mapped 1:1 to S-expressions, packed in a PNG.

## Runtime Profiles

PNGine ships six browser-facing profiles:

| Profile | Import | Purpose |
| --- | --- | --- |
| Viewer (default) | `pngine` or `pngine/viewer` | Lean production player for PNG payloads with embedded executor |
| Dev | `pngine/dev` | Full feature surface for iteration and debugging |
| Core | `pngine/core` | Low-level runtime API (dispatcher-centric) |
| Executor | `pngine/executor` | Advanced payload/executor helper API |
| Mini | `pngine/mini` | Tiny main-thread player for flat (pNGf) payloads |
| Mini (no audio) | `pngine/mini-no-audio` | Same as Mini with audio support stripped |

**Node:** the Node package refuses real rendering in this build with
`PngineCapabilityError` (`code: "headless-backend-unavailable"`); the checked-in
evidence, whose Node half is `unavailable` with `pixels: null` for every row, is
[tests/e2e/fixtures/evidence/headless-parity-20261127.json](https://github.com/HugoDaniel/pngine/blob/main/tests/e2e/fixtures/evidence/headless-parity-20261127.json).

## Self-Contained Playback

Every profile is designed to minimize external dependencies at runtime:

| Profile | Worker | WASM source | External files needed |
| --- | --- | --- | --- |
| **Viewer** | Blob-inlined | Extracted from PNG (embedded executor) | None — PNG carries its own executor |
| **Dev** | Blob-inlined | PNG or external fallback (`wasmUrl`) | Optional `pngine.wasm` if PNG lacks executor |
| **Mini** | None (main thread) | None (pNGf is interpreted directly) | None |
| **Core** | None (you manage it) | You provide it | You manage everything |

**What this means:** The viewer and mini profiles are each a single `.mjs` file
with zero external runtime dependencies. The PNG file is the only input — it
carries both the bytecode and (for viewer) the WASM executor.

### Single-file HTML

Both viewer and mini accept `ArrayBuffer | Uint8Array | Blob` as source (not
just URLs), so a PNG can be base64-encoded inline for a fully self-contained
`.html` file:

```html
<canvas id="c" width="512" height="512"></canvas>
<script type="module">
  import { pngine, play } from 'pngine'; // or inline viewer.mjs directly
  const data = Uint8Array.from(atob('iVBOR...'), c => c.charCodeAt(0));
  const p = await pngine(data.buffer, { canvas: document.getElementById('c') });
  play(p);
</script>
```

For the smallest possible output, use `pngine/mini` with a `--flat` compiled
PNG, or use `pngine --html` which bypasses all JS runtimes entirely and emits
raw WebGPU API calls (~1–3 KB).

## Viewer API (Default)

### Usage scenario

Use viewer for normal playback of PNG payloads generated with the default embedded executor.

### Input contract

```ts
pngine(
  source: string | Uint8Array | ArrayBuffer | Blob,
  options: {
    canvas: HTMLCanvasElement;
    debug?: boolean;
    dpr?: number;
    autoResize?: boolean;
    onError?: (err: Error) => void;
    onQueryResult?: (values: number[]) => void;
    onTextureReadback?: (readback: TextureReadback) => void;
  }
)
```

`TextureReadback` is the byte event of a `copy-texture-to-buffer` into a
`map-read copy-dst` buffer: `{ texture, buffer, offset, size, bytes,
bytesPerRow, rowsPerImage, mipLevel, origin, aspect, copySize }`. `bytes` is an
owned `Uint8Array` of exactly the copied window, row padding included and
final-row padding excluded; `onQueryResult` is unchanged and never receives it.

Notes:
- `canvas` is required.
- `source` can be URL or byte data.
- `wasmUrl`, selector strings, and `HTMLImageElement` sources are dev-only features.
- Viewer keeps wasm-in-wasm runtime support enabled by default.
- Viewer supports runtime interactivity via `draw(p, { time, frame, uniforms, buffers })`, `captureFrame(p, opts)`
  (draws at a fixed time with the same overrides, copies the canvas in the same worker task, and resolves
  `{ width, height, format, alphaMode, data }` with tightly packed `width * height * 4` bytes, or rejects
  with `PngineReadbackError`), `setUniform` /
  `setUniforms` (`{ redraw: false }` stores for the next draw instead of drawing now) and `getUniforms`,
  which describes every reflected field by name: its type as WGSL spells it (`vec4f`), the
  `(buffer :name …)` it lives in, its offset, size and array length.
  A field can also be addressed by its qualified `<buffer>:<path>` spelling
  (`setUniform(p, "cameraBuffer:viewPos", …)`, `draw(p, { uniforms: { "cameraBuffer:viewPos": … } })`).
  A bare name carried by two destinations is refused through `onError` (source `"set-uniform"`) with the
  qualified spellings; a payload compiled before the identity block keeps its documented last-parsed
  routing and reports the ambiguity instead. A control keeps the bare name when a field shares it.
  A qualified pooled field takes `poolIndex` (`k`, `"active"`, or omitted for every member, the
  `writeBuffer` vocabulary) in `setUniform`'s trailing options; `setUniforms` and `draw({ uniforms })`
  take the per-entry `{ value, poolIndex }` long form. A bare pooled name keeps its base member and
  refuses a selector.
  Every verb has one contract: it returns `p`; an argument of the wrong kind is a `TypeError` before
  anything posts; on a destroyed instance it returns `p` and posts nothing.
- A document with several `(frame :name …)` forms renders its first by default; `setFrame(p, name)` pins
  another for every later draw and `setFrame(p, null)` releases it. A name the payload does not define
  reaches `onError` with source `"set-frame"`, listing the names it does; `p.frameCount` is the count.
- Buffers are host-writable by their `(buffer :name …)`: `writeBuffer(p, name, bytes, { offset, poolIndex, redraw })`
  draws once carrying the write, or with `redraw: false` rides the next draw from anywhere (the play loop's
  included). A write needs `copy-dst` in the buffer's `:usage`; a buffer the frame itself writes every draw is
  refused. A pooled buffer takes `poolIndex` (`k`, `"active"`, or absent for every member). Refusals reach
  `onError` with source `"write-buffer"`; `getBuffers(p)` lists every buffer with `writable` and `frameWritten`.
- Textures are host-writable the same way, by their `(texture :name …)`:
  `writeTexture(p, name, bytes, { offset, bytesPerRow, rowsPerImage, origin, mipLevel, aspect, size, poolIndex, redraw })`.
  Writes land inside the draw's render lock after uniforms and buffers, before the frame's own queue operations;
  `redraw: false` rides the next draw from anywhere and reads the view when that draw posts. A draw's own
  `textures` map (`draw(p, { textures: { field: bytes } })`) merges over those pending entries and wins on a
  shared name. Bytes are never transferred: the caller's buffer and view window stay theirs, and only
  `byteOffset`/`byteLength` is read; a detached or resizable/growable source is a named `TypeError` before
  anything posts. A write needs `copy-dst`, one sample and a 2D/3D destination; a texture the frame itself
  writes every draw is refused. `poolIndex` is `k`, `"active"` (the coming frame's member) or absent for every
  member. Refusals reach `onError` with source `"write-texture"`; `getTextures(p)` reports every named texture's
  current size, dimension, format, mip count, array depth, usage, sample count, size source, pool, `frameWritten`,
  `writable` and `writableAspects`. `examples/texture_host_write.sjon` is the host-only document: it declares
  and samples `field` but contains no static write, so the host owns every texel.

### Example

```js
import { pngine, play } from 'pngine';

const canvas = document.getElementById('canvas');
const p = await pngine('/assets/triangle.png', { canvas });
play(p);
```

### Playback: `loop`, `fps`, and `beforeDraw`

`play(p, { loop, fps, beforeDraw })` starts or resumes the stock player. All
three options are optional; an absent option keeps the registration already on
the instance, and `null` clears `loop` (unbounded clock), `fps` (no target rate)
or `beforeDraw` (no hook).

```js
import { pngine, play } from 'pngine';

const p = await pngine('/assets/play-phase.png', { canvas });
play(p, {
  loop: 60,        // seconds, or null for the unbounded clock
  fps: 30,         // target draw rate, or null for every display frame
  beforeDraw({ time, deltaTime, frameIndex }) {
    return { uniforms: { phase: 0.5 + 0.5 * Math.sin(time * Math.PI) } };
  },
});
```

`beforeDraw` runs synchronously once per draw the player intends. It receives
exactly `{ time, deltaTime, frameIndex }`: the reduced playback clock, its
forward advance since the previous driver draw, and the zero-based draw index.
It returns a patch with any of `uniforms`, `buffers` and `textures`, using the
same names and shapes as `setUniform`/`draw`, or `undefined`/`null` for no
patch. The patch merges over writes deferred with `{ redraw: false }` (the hook
wins a shared name), and one draw message carries the time and the merged
inputs. A control named in the patch addresses its control slot; the frame's
own `control-inputs` write carries the same value to its guard and shader.

**Target rate, not a display rate.** `fps` is a schedule over the monotonic
`play()` start, not a rebase of the playback clock. A display frame before the
next `1/fps` slot draws nothing and runs no hook, so 30 fps on a 60 Hz or 120 Hz
display draws 30 times a second; a fractional rate accumulates its remainder
instead of truncating each display frame. Missed slots after a gap are skipped,
not replayed one per following frame. The hook's `deltaTime` is elapsed
playback time, not display time: it is unclamped across a hidden-tab gap (a
30-second gap reports 30 seconds) and bounded only by `loop` (59.9 s to 0.1 s
across a 60-second loop reports 0.2 s, never a negative value).

**Refusals.** A Promise or any thenable is a type error and, from JavaScript,
the named `PngineBeforeDrawError` (`source: "before-draw"`, code
`before-draw-async`) delivered to `options.onError`. A throwing hook
(`before-draw-threw`) or a malformed top-level patch (`before-draw-invalid`)
stops playback the same way. No draw is posted for the failed tick, pending
writes stay for the next draw, and the frame index does not advance. Entry-level
mistakes inside a patch keep the existing `setUniform`/`writeBuffer`/
`writeTexture` refusals; a malformed texture or buffer record still refuses
before its frame renders.

**Scope and lifetime.** The hook is host-side JavaScript; it is never
serialized into the PNG, and the document's frame program stays static. It
cannot add controls or forms, choose a frame through its return
(`setFrame(p, name)` owns that), or read pixels or GPU results. The registration
lives on the playback instance: `beforeDraw: null` unregisters it, pause and
resume keep it, and `restart()` keeps it while the worker rebuilds its GPU
stack. A new payload loaded through a new `pngine()` instance starts with no
hook, so call `play(p, { beforeDraw })` again if the host still needs it.

**Cost.** Measured on the final tree: `viewer.mjs` grew 6,049 B raw (41.4 to
43.3 KB gzip) and `dev.mjs` 6,050 B (43.2 to 45.2 KB gzip) for the playback
driver, the pacing schedule and their `anim.js` wiring. Core and the other
profiles are unchanged. A host that already owns its loop and never registers
`fps`/`beforeDraw` is still paying that size for the stock player; a custom loop
that only calls `draw(p, { time })` needs none of it.

### Migration: a custom RAF loop to `beforeDraw`

The old shape owned a clock and raced the frame with a deferred write:

```js
let id;
let started = performance.now();
function frame(now) {
  const time = (now - started) / 1000;
  setUniform(p, 'phase', 0.5 + 0.5 * Math.sin(time * Math.PI), { redraw: false });
  draw(p, { time });
  id = requestAnimationFrame(frame);
}
id = requestAnimationFrame(frame);
```

The stock player now does the same work atomically: the hook supplies the value,
the reducer supplies the time, and one draw carries both. There is no separate
`setUniform` that can trail the draw or survive a stall on its own, and the
long-gap/loop rules above replace the custom clamp.

```js
play(p, {
  beforeDraw({ time }) {
    return { uniforms: { phase: 0.5 + 0.5 * Math.sin(time * Math.PI) } };
  },
});
```

`examples/play-phase.sjon` is the matching static document: one `phase` control,
a `control-inputs` write, and no custom RAF code in the payload.

## Dev API

Dev profile keeps the full feature set:
- Selector and image-element initialization paths.
- Shared executor fallback (`wasmUrl`) for payloads without embedded executor.
- Executor helper exports on the same entrypoint.

```js
import { pngine, parsePayload } from 'pngine/dev';
```

### Pass profiling: `setPassProfile` and `getPassProfile`

The dev profile can report what a frame's passes cost, pass by pass. It is
**opt-in and off by default**, and diagnostic only: no result is ever fed back
into a control, a uniform or a quality decision (VGPU-18). The viewer, core and
mini bundles carry none of it.

```js
import { pngine, draw, getStats, setPassProfile, getPassProfile } from 'pngine/dev';

const p = await pngine('/assets/piece.png', { canvas });
setPassProfile(p, {
  mode: 'gpu', // 'summary' | 'cpu' | 'gpu' (the default)
  onReport: (report) => console.log(report.sequence, report.rows),
});
await draw(p, { time: 12.5 });
await getStats(p); // a FIFO barrier: every draw posted before it has executed
setPassProfile(p, null); // stop; pending rows are flushed, not dropped
const state = await getPassProfile(p); // mode, retained batches, counts — or null
```

`mode` is the collection level, so a collection-disabled run and a
collection-enabled run can be compared: `'summary'` reports a submission's CPU
totals and no rows, `'cpu'` adds one row per pass without GPU timestamps, and
`'gpu'` adds a begin/end timestamp pair per pass where the device can write
one. The other options bound the work: `maxInFlight` (query sets retained and
in flight, default 4), `passesPerBatch` (begin/end pairs per query set,
default 16), `expiryMs` (a batch not complete after this is `expired`, default
1000) and `queueDelayWindow` (samples the queue-delay minimum is taken over,
default 64). `setPassProfile` returns the instance; on a destroyed instance it
returns the instance and posts nothing.

**One report per submission.** A submission is one executed command buffer: a
frame's command stream, or a load's init stream. The report is posted once,
when every row in it is final — at once when no row waits on the GPU, otherwise
when its timestamp batch completes. A late report still names its `sequence`,
so reports of different sequences can arrive out of order. `report.frame`
carries the frame's define-order `index`, the executor's `counter` and the
`time` the frame was drawn at — the piece time a host joins its own timeline to;
`report.cpu.encodeStart` and `submitEnd` say when, on the worker's
`performance.now()` clock (its origin is the summary's `clockOrigin`).

**One row per pass.** The stream names no pass, so a row is identified by
position and by what it did:

| Field | Meaning |
| --- | --- |
| `sequence` | The dispatcher's own 1-based count of command buffers executed (`getStats().gpu.executed`). A load's init stream is `1`, its first frame `2`. |
| `generation` | The dispatcher's creation ordinal in its thread, from `1`. A reload or a device-loss recovery builds a new dispatcher, so a row names the stack that submitted it. |
| `passIndex` | With the frame program read: the pass's 0-based ordinal among the frame's **declared** passes (`prepare` 0, `drawHats` 1, `picture` 2 for Clock's `:perform [prepare drawHats picture]`). It is stable across submissions, so a skipped pass keeps its number. Without a match: the pass's position among the submission's passes. |
| `streamIndex` | The pass's position among the submission's begin-pass commands; `null` for a skipped pass. |
| `kind`, `state` | `"render"` or `"compute"`; `"selected"` (encoded in this submission) or `"skipped"` — a declared frame step that emitted no commands in this submission. |
| `cpuEncodeMs` | The pass's own encode span on the worker's clock, begin-pass to end-pass. `null` for a skipped pass. |
| `cpuSubmitMs` | The submission's `queue.submit` call (finish included); the same on every row of one `sequence`. `null` when nothing was submitted. |
| `work` | What the pass recorded off the stream: draws (indirect ones counted apart), dispatches, colour attachments, depth, resolve, and how many attachments were cleared or discarded. A zero-vertex indirect draw still reads `draws: 1, indirect: 1` over a cleared attachment. |
| `gpu` | `{ status, begin, end, durationMs, reason }`, below. |

`steps.status` on the report says how the stream was matched to the frame's
declaration: `"matched"` (every begin-pass command equals the prediction for it
in kind, colour attachments, draws and dispatches), `"mismatch"` (the stream
opened something else: rows are positional and nothing is called skipped),
`"unavailable"` (the frame program could not be read) or `"not-a-frame"`.

**`gpu.status` is never a disguised zero.** `"measured"` carries numbers, and
a real zero reads `begin === end !== 0`. Every other status carries `null`s and
a `reason`: `"unsupported"` (the device lacks `timestamp-query`, or the
implementation wrote no timestamp for this pass — a `0/0` pair), `"expired"`
(the result could not be kept), `"device-lost"`, and `"not-requested"` (a
skipped pass, the in-flight cap, or a pass whose `timestampWrites` the payload
authors itself, which the collector never overwrites).

**Queue delay is an estimate, and says so.** `queueDelay` is present only when
the submission timed its first pass: the extra wait before its first pass began,
beyond the fastest submission in the window. Both clocks are assumed to advance
at one rate; their offset is not observable without a calibration the runtime
does not perform, so it is not an absolute queue time. `method` restates this
on every report that carries one.

**Cost.** The collector is dev-only: under `EMBEDDED_ONLY` the dispatcher's
seam compiles away, and `tests/npm/pass-profile.test.js` pins that the viewer,
core and mini bundles carry none of it. `dev.mjs` grows by 18,343 B, which every
`pngine play` page inherits (dev.mjs is the committed play runtime). CPU encode
overhead, measured in Node on a silent device with a three-pass frame (7
interleaved runs of 30,000 frames, medians): 1.76 µs per frame with collection
disabled, +0.37 µs in `'summary'`, +1.28 µs in `'cpu'`, +3.08 µs in `'gpu'` —
the last without the GPU-side cost of the timestamp writes. In real Chrome on
Apple M4 Pro (Metal 3) over the 29-sample Clock window (5 interleaved sweeps of
29 seeks per mode), main-thread `draw()`-to-barrier sweep time was 1.16 ms/frame
with collection disabled and 1.12–1.13 ms/frame with `'summary'`/`'cpu'`/`'gpu'`
enabled (the µs-level encode cost sits below the ~30 µs worker round-trip noise
floor; async GPU report delay 2.1 ms median, 3.0 ms p95). Full numbers live in
[`tests/fixtures/clock-production/pass-profile-evidence-v1.json`](https://github.com/HugoDaniel/pngine/blob/main/tests/fixtures/clock-production/pass-profile-evidence-v1.json).

## Core API

Core profile is for integrators who already manage device/context/lifecycle.

```js
import { createCoreDispatcher, configureCanvas, getDevice } from 'pngine/core';
```

## Executor API

Advanced helpers for payload parsing and manual executor loading.

```js
import { parsePayload, createExecutor, getExecutorImports } from 'pngine/executor';
```

Call `preflightPayload(parsePayload(bytes), executor)` before writing a parsed payload into an executor — it refuses an over-capacity head or data section with the exact byte counts.

## Mini API

Tiny player for `--flat` compiled payloads (pNGf format). Runs entirely on the
main thread — no Worker, no OffscreenCanvas, no WASM executor.

```js
import { miniPngine } from 'pngine/mini';

const canvas = document.getElementById('canvas');
const inst = await miniPngine(canvas, '/shader-flat.png', { autoplay: true });

inst.play();
inst.pause();
inst.stop();
inst.destroy();
inst.time;       // current time in seconds
inst.isPlaying;  // animation state
```

`source` accepts `string` (URL), `ArrayBuffer`, or `Uint8Array`.

Same API without the Sointu audio player, ~600 B smaller — the audio path is
dead-code-eliminated rather than branched around, so a pNGa payload's audio
chunk is simply ignored:

```js
import { miniPngine } from 'pngine/mini-no-audio';
```

## Compiler & Authoring Assets

The package also ships the in-browser compiler and the SJON schema, so an
editor can consume the whole engine from node_modules:

```js
import { createCompiler } from 'pngine/compiler';

// The compiler WASM ships in the package; serve it and pass its URL.
const compiler = await createCompiler('/pngine-compiler.wasm');
const { pngb, errors } = compiler.compile(sjonSource);
```

| Subpath | File | What it is |
| --- | --- | --- |
| `pngine/compiler` | `src/compiler.js` | Browser compiler wrapper (`createCompiler(wasmUrl)`) |
| `pngine/compiler-wasm` | `wasm/pngine-compiler.wasm` | The compiler WASM (~1.6 MB) |
| `pngine/worker` | `src/worker.js` | The render WebWorker entry (module worker) |
| `pngine/schema/pngine.sjon` | `schema/pngine.sjon` | The SJON WebGPU schema, importable as text |

`createCompiler()` requires the matching `pngine/compiler-wasm`: every input is
written through the checked `allocSource` export, so a compiler WASM that
predates it is refused at first input with
`pngine/compiler and pngine/compiler-wasm versions must match: compiler WASM is missing allocSource`.
The raw `getSourcePtr`/`setSourceLen` path remains for legacy hosts and stays
capped at the 256 KiB static array.

The compiler's I/O model is one allocation per call: source and every
`compile`/`compileToPng`/`minifyWgsl` result share the same 16 MiB policy, and a
successful export transfers exactly one owned result allocation (raw PNGB, final
PNG, or minified WGSL). The wrapper copies it into a JS array or string
immediately, so what the caller holds stays valid; the WASM-side result itself
is readable until the next `compile`, `compileToPng`, or `minifyWgsl` entry, or
until the host drops the compiler instance.

The unbundled `src/` tree ships too, so bundlers can reach individual modules
(e.g. a `new Worker(new URL(...))` pointed at `pngine/src/worker.js`).

Writing SJON with an LLM agent? The engine repository publishes a compact
reference for exactly that, with complete programs its test suite validates;
give the agent this URL:
`https://raw.githubusercontent.com/HugoDaniel/pngine/main/docs/llms.txt`.
The full form-by-form reference is
[`docs/sjon-reference.md`](https://github.com/HugoDaniel/pngine/blob/main/docs/sjon-reference.md).

## Bundle Sizes

Measured by `node npm/pngine/scripts/bundle.cjs`; `zig build drift` checks
this table against the bundler's budgets.

<!-- BUNDLE-TABLE: bundle set checked against scripts/bundle.cjs by `zig build drift` -->

<!-- METRICS:runtimes -->
| File | Raw | Gzip |
| --- | --- | --- |
| `viewer.mjs` | 136,282 B | 41.4 KB |
| `dev.mjs` | 142,187 B | 43.2 KB |
| `core.mjs` | 96,615 B | 28.4 KB |
| `executor.mjs` | 2,861 B | 1.3 KB |
| `mini.mjs` | 7,264 B | 3.3 KB |
| `mini-no-audio.mjs` | 6,576 B | 3.0 KB |
<!-- /METRICS:runtimes -->

`index.mjs` / `index.cjs` are generated Node stubs, emitted and exported
alongside the bundles but not size-budgeted.

## Build Commands

```bash
# Production bundles
npm run build

# Debug bundles (source maps, DEBUG=true)
npm run build:debug
```

## Dist Files

```text
dist/
├── viewer.mjs
├── dev.mjs
├── core.mjs
├── executor.mjs
├── mini.mjs
├── mini-no-audio.mjs
├── index.cjs         # Node CJS stubs
├── index.mjs         # Node ESM stubs
├── index.d.ts        # default (viewer) types
├── viewer.d.ts
├── dev.d.ts
├── core.d.ts
├── executor.d.ts
├── mini.d.ts
└── mini-no-audio.d.ts
```

## CLI and Native Binaries

The package also ships the `pngine` CLI via optional native binaries:

| Package | Platform |
| --- | --- |
| `@pngine/darwin-arm64` | macOS Apple Silicon |
| `@pngine/darwin-x64` | macOS Intel |
| `@pngine/linux-x64` | Linux x64 |
| `@pngine/linux-arm64` | Linux ARM64 |
| `@pngine/win32-x64` | Windows x64 |
| `@pngine/win32-arm64` | Windows ARM64 |

## License

CC0-1.0
