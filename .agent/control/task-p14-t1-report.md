# VGPU-14 Task 1 — readback requests validated before any GPU call

**Status: complete (steps 1, 2 and 4).** The pure request/layout validator, the
fake-device async copy/map contract and the redraw-ordering tests are in the
tree and green. Step 3 (real-browser reads) and step 5 (Node-vs-browser parity)
were **NOT RUN**: this host has no GPU and the task forbids a browser run. No
pixel, real-device byte or parity claim is made.

- Repository `pngine`, worktree `/home/agent/worktrees/pngine50/pngine`,
  branch `agent/pngine50`.
- Start head: `a49ab44d` (clean).
- Code commit: **`db120a9a`** — `feat(vgpu): validate direct readback before any GPU call (VGPU-14 1)`.
- Report/evidence commit: the commit containing this file and the gate logs.
- Plan: `docs/plans/vgpu/14-readback-and-capture-evidence.md`, Purpose and
  TDD steps 1, 2 and 4. The plan's invariant, quoted in the module header and
  the architecture record: **"Readback is observation at the artifact boundary.
  It never becomes an input to the payload's frame scheduler."**

GitNexus code-intelligence coverage was unavailable: this checkout has no
`.gitnexus/` directory and the session catalog exposed no GitNexus
repo/query/context/impact tools (the MCP resource list was empty). No missing
graph edge was treated as evidence; the record is built from the checked-in
source, the tests, the shared `texture-layout.js` calculator, and the five
gates below.

## 1. What landed

| Path | What it is |
|---|---|
| `npm/pngine/src/readback.js` | The pure `validateReadbackRequest(source, request, context)` half and the `createReadback({device, resolve, draw, onResult, onError})` async half. Not exported on a public `p` handle yet; the worker/core/Node adapters are the next slice, exactly as `draw-outbox.js` landed its contract before wiring. |
| `tests/npm/readback-request.test.js` | 46 pure contract tests: limits, every refusal row, accepted layout, shared-calculator padding. |
| `tests/npm/readback-async.test.js` | 24 fake-device tests: copy point, submission order, map/unmap, callback throws, ids, destroy/reload, loss, pending caps, and the redraw-ordering rule. |
| `tests/npm/fixtures/readback-cases.mjs` | Shared source facts and the refusal/acceptance rows (so a future parity lane reuses them rather than transcribing expectations). |
| `tests/npm/helpers/readback-fake.js` | The labelled recording fake (`device: "mock"`, `pixelEvidence: false`) plus the map state and queue-point capture a readback needs. |
| `docs/architecture.md` | The direct-readback boundary paragraph and the one-sentence ordering rule, beside the existing event-readback contract. |

TDD evidence: the pure suite first failed with `ERR_MODULE_NOT_FOUND`
(`task-p14-t1-red-pure.log`); the async suite first failed because the module
did not export `createReadback` (then, with the module removed for the saved
red, `ERR_MODULE_NOT_FOUND`; `task-p14-t1-red-async.log`). Both green at
70/70 (`task-p14-t1-green-readback.log`).

## 2. Refusal table (pure validator, before any GPU call)

The controller calls `validateReadbackRequest` before it touches
`device.createBuffer`, `createCommandEncoder` or `queue.submit`. The
table-driven async test runs **every** refusal row through the controller and
asserts zero staging buffers, zero copy calls and zero submits.

| Case | Code | Message (representative) | What it protects |
|---|---|---|---|
| Range past the texture's mip extent | `range-out-of-bounds` | `readTexture 'field': size [5, 4, 1] at origin [0, 0, 0] ends outside mip 0 extent 4x4x1; pass a smaller size or origin` | The copy cannot read outside the source subresource; the staging span is derived only after the range is proved. |
| Origin past the texture's mip extent | `range-out-of-bounds` | `readTexture 'field': origin [5, 0, 0] is outside mip 0 extent 4x4x1; pass an origin inside the mip` | Same, with the origin named as the offending field. |
| Range past the buffer's byte size | `range-out-of-bounds` | `readBuffer 'results': offset 12 + size 8 = 20 bytes exceeds buffer size 16; pass a smaller size` | The source span is inside the buffer, not merely inside a stride. |
| Empty range | `empty-range` | `readTexture 'field': copy extent 0x1x1 is empty; a readback needs at least one texel` / `readBuffer 'results': offset 16 with size 0 is empty; a readback needs at least one byte` | An empty copy is never reported as a successful read (the plan's existing rule for the event path). |
| Non-integer or negative offset | `invalid-offset` | `readTexture 'field': offset must be a non-negative integer no greater than 4294967295, got 1.5` | The offset cannot enter checked integer arithmetic as a rounded/negative value. |
| Texture offset vs the format's copy alignment | `offset-alignment` | `readTexture 'field': offset 2 is not aligned for the copy: rgba8unorm's 4-byte texel block requires an offset that is a multiple of 4` | WebGPU's `copyTextureToBuffer` buffer-offset rule, named per format and per byte count. |
| Typed-view alignment distinct from the copy | `view-alignment` | `readTexture 'field': offset 2 is legal for the copy (r8unorm's 1-byte texel block accepts it) but not for an f32 view (4-byte alignment); use an offset that is a multiple of 4, or read raw bytes` | The brief's exact case: the copy is legal but the view is not; a raw read of the same request is accepted. |
| Unknown view name | `invalid-view` | `readTexture 'field': view 'f16' is not one of u8, …, f64; omit view for raw bytes` | No silent coercion of an unsupported typed view. |
| Depth texture | `unreadable-depth-format` | `readTexture 'field': depth32float is a depth format; a depth texture cannot be copied to a readable buffer in general (depth24plus has no copy footprint at all); read a colour target instead` | No generic readback of a depth aspect; the format and the reason are named. |
| Compressed texture | `unreadable-compressed-format` | `readTexture 'field': bc1-rgba-unorm is a compressed format (4x4 blocks); a copy returns block bytes with no texel or float interpretation; read a colour target instead` | Block bytes are not presented as texels or floats. |
| Multisampled texture | `unreadable-multisampled-format` | `readTexture 'field': sampleCount 4; only single-sampled textures can be copied to a buffer` | WebGPU's single-sample copy path; no MSAA resolve is invented. |
| Texture without `copy-src` | `missing-copy-src` | `readTexture 'field': texture was not created with copy-src usage (usage 0x10, requires 0x1); readback never adds usage silently — recreate the texture with copy-src` | The source's `:usage` is a document fact; readback never recreates or mutates a texture to add usage. |
| Buffer without `copy-src` | `missing-copy-src` | `readBuffer 'results': buffer was not created with copy-src usage (usage 0x80, requires 0x4); readback never adds usage silently — recreate the buffer with copy-src` | Same for the linear side. |
| Pool member past the pool | `pool-index-out-of-range` | `readTexture 'field': poolIndex 2 is out of range for a pool of 2 (members 0-1); pass 0-1, or omit poolIndex for all members` | Plan 05's pool vocabulary; never silently reads the base member. |
| Selector on a node that is not pooled | `not-pooled` | `readBuffer 'results': poolIndex was given but 'results' is not pooled (pool 1); omit poolIndex` | A selector is only legal on a pooled name. |
| Per-request byte cap | `readback-byte-cap` | `readTexture 'field': requested 67108864 bytes exceeds the 16777216-byte per-request readback cap; read a smaller region or a lower mip` | Bounds staging allocation; the cap and its **bytes** unit are stated. |
| Pooled combined byte cap | `readback-byte-cap` | `readTexture 'field': requested 33554432 bytes across 2 members exceeds the 16777216-byte per-request readback cap; …` | Omitted `poolIndex` means all members, so the sum is capped, not each member independently. |
| Contradictory options | `option-conflict` | `readTexture 'field': poolIndex "active" needs the coming frame's counter, but redraw:false runs no frame; pass redraw:true (one ordered draw) or an explicit poolIndex` | Pins the decision: **the refusal wins**; there is no silent fallback to the base member. `redraw:true` or an explicit member resolves it. |
| `"active"` without the coming counter | `active-counter` | `readTexture 'field': poolIndex "active" needs frameCounter (the coming frame's counter); pass the coming frame's counter or use an explicit poolIndex` | No guess at which member the coming frame will read. |

Additional shape refusals with their own codes:
`unknown-source`, `invalid-source`, `invalid-request`, `invalid-size`,
`invalid-origin`, `invalid-mip-level`, `invalid-aspect`, `size-alignment`
(buffer copies are 4-byte multiples), `unknown-option`, `invalid-redraw`,
`invalid-frame-counter`, and `invalid-pool-selector`. A source pool count is
also required to be 1–255, the name block's one-byte range, so an omitted
selector cannot allocate an unbounded member list.

### Layout policy the accepted rows pin

- The row stride is the host's: `bytesPerRow` is the tightly-packed row rounded
  up to 256 whenever the copy has more than one row or image; a single
  row/image leaves it absent at the GPU boundary. `rowsPerImage` is present only
  for a multi-image copy. The used form is returned as
  `bytesPerRowPresent`/`rowsPerImagePresent`.
- `requiredBytesInCopy` includes inter-row padding but excludes final-row
  padding; the staging buffer is rounded up to 4 bytes for `mapAsync`
  (offset 0, a 4-byte-multiple size).
- The owned `Uint8Array` contains the requested window from the staging
  offset to `endOffset`; the caller may retain and mutate it.
- An omitted buffer `size` reads from `offset` to the end of the buffer.

Limits are exported as `READBACK_LIMITS`:

| Limit | Value | Unit |
|---|---|---|
| Per request (sum over every selected member) | 16,777,216 | bytes (16 MiB) |
| Pending requests | 8 | requests |
| Pending staging | 67,108,864 | bytes (64 MiB) |

## 3. Fake-device async contract

Device: `createRecordingGpu()` extended by
`tests/npm/helpers/readback-fake.js`, labelled `device: "mock"`,
`pixelEvidence: false`. The fake captures the frame/write generation at the
copy's point in submission order and flushes it into the destination staging
buffer, so ordering assertions read the queue point rather than a call count.

| Contract | Evidence | Observed |
|---|---|---|
| Copy point and submission order relative to the draw | `redraw:true submits one ordered draw, then the copy that observes it` | Submits are `[draw, copy]`; exactly one draw callback; the copy's captured frame is the draw's commit. |
| A read does not re-render with `redraw:false` | `redraw:false does not draw again…` | Zero draw callbacks; the copy observes the host's last submitted frame. |
| The copy is its own command buffer | `the copy is encoded on its own command buffer, never the draw's` | One `copyTextureToBuffer` with the host-selected 256-byte stride and absent `rowsPerImage` for a single-image 2D copy. |
| `map`/`unmap` pairing | `maps once, delivers an owned copy, and unmaps exactly once` | One `mapAsync(READ, 0, stagingSize)`, one `unmap`, `mapState` is `unmapped`, and mutating the delivered bytes does not touch the mapping. |
| A throwing result callback | `releases the mapping even when the result callback throws` | `readback-callback` rejects with the thrown error as `cause`, `onError` receives it, and `unmap` ran exactly once. |
| Request ids | `gives every successful request a unique monotonic id` | Ids `1`, then `2`; never reused. |
| Late resolution after `destroy` | `a late map resolution after destroy refuses stale bytes and releases the mapping` | The pending promise rejects `readback-stale`; the late map is unmapped; nothing is delivered; no unexpected `onError`. |
| Late resolution after `reload` | `reload refuses pending reads with the same stale policy` | `readback-stale` names the reload; the late map is released. |
| Request after `destroy` | `a new request after destroy refuses before any GPU call` | `readback-destroyed`; no staging allocated. |
| Pending-request limit | `refuses a request past the pending limit by name, without a GPU call` | Eight pending allowed; the ninth rejects `readback-pending-limit`, names the 8-request cap, allocates nothing. |
| Pending-byte cap | `refuses a request past the pending byte cap by name` | Four exact-16-MiB requests reach the 64-MiB cap; the fifth rejects `readback-pending-byte-cap`, names the 67,108,864-byte cap, allocates nothing. |
| Device loss while pending | `a loss during a pending read rejects with the documented typed error` | `PngineGPUError`, `source: "device-lost"`, `code: "device-lost"`; `onError` receives it; pending count 0; the late map is released. A map rejection that names a lost device takes the same typed path (`a map rejection that names a lost device…`). |
| Map failure | `reports a map rejection as readback-map-failed and names the cause` | `readback-map-failed` with the rejection as `cause`; no unmap because nothing became mapped. |
| `getMappedRange` failure | `reports a throwing getMappedRange as readback-map-failed and unmaps` | `readback-map-failed`; the mapping is released. |
| Draw failure | `a draw failure is reported as readback-draw-failed and allocates no staging` | `readback-draw-failed`; no staging buffer. |
| No draw callback with `redraw:true` | `a redraw:true request with no draw callback refuses before any GPU call` | `no-draw-callback`; no staging. |
| Pooled read with omitted selector | `reads every member of a pooled source when poolIndex is omitted` | Two members, two staging buffers, two copies, one array of results with `poolIndex` 0 and 1. |
| Every pure refusal before the GPU | `every pure refusal rejects before the device sees a create, encode or submit` | For every refusal row: zero `createBuffer`, zero copies, zero submits. |

## 4. Redraw ordering (step 4)

**The rule a user can rely on, as one sentence:** a read observes the queue's
content at the moment the read's own copy is submitted — the last commit with
`redraw:false`, or the one ordered draw plus its copy with `redraw:true`; a
later draw never changes the result.

The same sentence is in `npm/pngine/src/readback.js` and
`docs/architecture.md`. Its tests:

| Question | Test | Pinned answer |
|---|---|---|
| What does `redraw:false` observe? | `redraw:false does not draw again; the copy observes the last submitted frame` | The last submitted frame (frame 1), not a re-render; the draw callback count is 0. |
| What does `redraw:true` observe? | `redraw:true submits one ordered draw, then the copy that observes it` | The one ordered draw it requested (frame 1) — submits `[draw, copy]`. |
| Is a read after a uniform/texture write observed? | `observes an immediate uniform/texture write because the copy submits after it` | Yes for a write already on the queue: `queue.writeBuffer` → byte 1, `queue.writeTexture` → byte 2. Queue order puts the write before the read's copy submit. |
| What about a write deferred to the next draw? | `does not observe a write still deferred to a later draw` | No. `redraw:false` runs no draw, so the deferred write has not been submitted; the read sees the previous commit. It is observed after the commit. |
| What if a later draw races the read? | `observes the frame committed when the read was issued, never a later draw` | The read wrote its copy against frame 1; after frame 2 submits, the delivered bytes still carry frame 1. |
| Same policy for buffers | `a buffer read uses the same queue point and owned-byte policy` | One `copyBufferToBuffer` submit after the prior queue content; owned 8-byte result. |

The copy is deliberately a separate command buffer and submit. It never joins
the dispatcher's frame encoder (so a later draw cannot absorb it), and it does
not wait for a later submit (so a later draw cannot get ahead of it). The
worker adapter must hold its render lock across the ordered draw and this
submit; the module itself has no lock and no scheduler state.

## 5. Gates

All run from `/home/agent/worktrees/pngine50/pngine` with `ulimit -c 0`; the
Zig commands use `--cache-dir /var/tmp/zigcache-pngine`. These are the final
runs after the last source/test edit (the report and logs do not affect them).

| Gate | Command | Exit | Result |
|---|---|---|---|
| Zig full | `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | 174/174 steps, 2641/2641 tests passed (`task-p14-t1-gate-test.log`) |
| Zig standalone | `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | 106/106 steps, 1911/1911 tests passed (`task-p14-t1-gate-standalone.log`) |
| npm | `node --test tests/npm/*.test.js` | 0 | 3071 tests, 3066 pass, 0 fail, 5 skipped (`task-p14-t1-gate-npm.log`) |
| Types | `npm run test:types` | 0 | 11 snapshot families, 6 sidecars, 45 agreement cases, `tsc` clean (`task-p14-t1-gate-types.log`) |
| Drift | `zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | 0 of 1230 files would change; all 20-odd checks OK (`task-p14-t1-gate-drift.log`) |

The focused suites were also run directly: 70/70 in
`task-p14-t1-green-readback.log`.

## 6. What this does not claim, and risks

- **No real GPU, browser or pixel evidence.** Step 3 (real 2D/mip/array/3D,
  padded, HDR and buffer reads) and step 5 (Node-vs-browser parity) are NOT
  RUN. The device in every test is the labelled recording fake (`device:
  "mock"`, `pixelEvidence: false`). No byte in this report is a pixel.
- **No public `p`-handle surface yet.** `readback.js` is an internal module,
  not exported from `viewer`/`dev`/`core`, so it is not in the bundle-size
  table and no bundle or drift budget moved (`0 of 1230 files would change`).
  The worker/core/Node adapters that resolve `{kind, name, pool, handles,
  descriptor|size, usage}` from the dispatcher's name tables are the next
  slice. This follows the `draw-outbox.js` precedent: contract and proof
  before wiring.
- **Depth is refused broadly.** `depth32float` can be copyable in WebGPU with an
  explicit depth aspect, but this generic readback refuses every depth format
  rather than guess an aspect/decode policy; `depth24plus` has no copy
  footprint at all. The format and the reason are in the message.
- **Pooled omission means every member.** A read with `poolIndex` omitted on a
  pool returns an array in member order; an ordinary or explicitly selected
  source returns one result. `readTexture(p, "field")` on a pooled name is
  therefore not the same shape as on an ordinary name by design, matching plan
  05's write vocabulary.
- **The option conflict is a refusal, not a silent winner.** `redraw:false` +
  `poolIndex:"active"` refuses `option-conflict`; the caller chooses
  `redraw:true` (one ordered draw) or an explicit `poolIndex`. No base-member
  fallback exists.
- **Loss race.** The controller treats a `mapAsync` rejection that names a lost
  device (or a settled `device.lost`) as the typed `PngineGPUError` /
  `device-lost`, so a backend that rejects the map before resolving the loss
  promise cannot turn the loss into a generic map fault. This is pinned by a
  fake test, not by a real adapter.
- **`redraw:true` relies on the caller's lock.** The controller records the
  ordering contract but cannot hold a worker lock. The adapter must hold the
  render lock across the draw and the copy submit, as the plan says.
- **A texture `offset` is a staging-window byte offset**, used to pin the
  copy-vs-view alignment distinction; `origin`/`size`/`mipLevel` remain
  texel-based. The public `readTexture` sketch does not expose `offset`; a
  future adapter can keep it internal or document it as the advanced window.

## 7. Commits

- `db120a9a` — `feat(vgpu): validate direct readback before any GPU call (VGPU-14 1)`:
  `npm/pngine/src/readback.js`, the four test/fixture files, and
  `docs/architecture.md`.
- The commit containing this report and the evidence logs: the gate logs,
  `task-p14-t1-red-pure.log`, `task-p14-t1-red-async.log` and
  `task-p14-t1-green-readback.log`.
