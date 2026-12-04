# Ruling: VGPU-03 can ship only a non-pixel compatibility subset here

**Decision: SHRINK VGPU-03; SELECT NEITHER ROUTE A NOR ROUTE B.** At the requested
head, this environment cannot deliver or prove the plan's stated purpose: loading a
shipped PNG/PNGB outside a browser, executing it on a real headless backend, and
reading actual pixels. The honest deliverable is executor/payload compatibility,
deterministic command evidence, pure validation, lifecycle/mock coverage, packaging
of that subset, and explicit real-render refusals. The real triangle, browser/Node
pixel parity, packed-consumer rendering, and the corresponding done criteria remain
an open remainder.

A Mac Chromium CDP run is valuable **browser reference evidence**. It is not a
headless runtime, a Node run, a native run, or evidence that either proposed backend
works. MockGPU and a source recompile likewise cannot be promoted into headless
artifact execution.

## Evidence checked at `83e3bb72`

The worktree was clean on `agent/pngine50` at
`83e3bb72930c275f7a382feb8258d1fbbef1ee40`. The following are observations, not
assumptions inferred from the plan:

- `/dev/dri` and `vendor/` are absent. The only backend download script is explicitly
  a macOS downloader (`scripts/download-wgpu-native.sh:1-9,39-56,73-78`). The build
  enables wgpu-native by default only for a macOS target with the vendored archive,
  and npm cross-builds force it off (`build.zig:93-110,137-159,2667-2671`).
- On Node **v26.10.0**, `navigator.gpu` is `undefined`, and no `webgpu` package is
  installed. The brief's standing owner constraint forbids adding the npm dependency
  route A needs. This is a constraint supplied by the brief, not a rule I inferred
  from `package.json`.
- `zig-out/bin/pngine render examples/simple_triangle.sjon --frame -o
  /tmp/opencode/consult-headless-scope/triangle.png` exited **7**, printed
  `Error: --frame needs a native GPU backend that this build lacks.`, and created no
  output. `zig build test-render --summary all` exited **1** with the native render
  gate's wgpu-native/macOS rebuild requirement. No GPU test was represented as a
  skipped success.
- The default Node exports are generated stubs whose `draw` and other runtime verbs
  throw `PNGine requires browser with WebGPU`, with no error code
  (`npm/pngine/scripts/bundle.cjs:356-400`). A direct import reproduced that throw.
  The generated matrix says `node` is `no` for every requirement because plan 03 has
  not landed (`docs/capabilities.md:24-30`; `schema/surface-capabilities.json:4-35`).
- As positive controls, `node --test tests/npm/abi-museum.test.js
  tests/npm/payloads.test.js tests/npm/readback.test.js` passed **66/66**. These tests
  genuinely exercise payload readers, pinned embedded executors, the JS dispatcher,
  and mock readback behavior. The museum harness explicitly uses a recording mock GPU
  (`tests/npm/abi-museum.test.js:1-18`), and the Zig MockGPU states that it performs
  no actual GPU operations (`src/executor/mock_gpu.zig:1-9`). Therefore this green run
  is command/compatibility evidence, not pixel evidence.

GitNexus MCP graph tools and resources were not exposed, so graph coverage was
unavailable. This ruling uses the cited source, direct environment probes, and test
output; it does not treat a missing graph result as evidence.

## 1. What can land and be proven here

| Plan area | Supported local scope and valid evidence | Named remainder / forbidden claim |
|---|---|---|
| **TDD 1: mock contract; Slice 1's host lifecycle** | A deterministic fake device can pin resource ownership, message order, complete frame-input patches, close during pending operations, repeated load/close, late callbacks, and process-exit behavior. Pure adapter/feature/limit request selection and error-scope state machines can also be tested. | No real adapter/device, virtual current texture, queue completion, actual device loss, submission, or pixel readback is proven. Evidence must say `device: "mock"` and `pixelEvidence: false`; a successful mock `draw` is not a real render. |
| **Slice 2: executor and payload compatibility** | PNG/PNGB/pNGx envelope parsing, bounded/corrupt-input handling, embedded and explicitly supplied shared executors, PNGB v0/v1 behavior, ABI export/capacity handshakes, frame names, controls, pointer defaults, and old museum payloads can run through Node WebAssembly plus the real JS dispatcher and a recording device. WAMR/reference runs can provide additional structural controls. | This proves executor and command compatibility only. It does not prove that a GPU accepts the commands, that embedded-executor and native dispatch produce the same pixels, or that a supported public `@pngine/node` renderer exists. Never infer ABI support from a version string. |
| **Slice 3: compute, feedback, deterministic draws** | Deterministic time/frame/controls, init/recurrence order, ping-pong selection, indirect-command encoding, explicit frame counters, resource history, and exact command/call sequences can be pinned with the real executor and MockGPU. Negative and lifecycle cases can use controlled fake failures. | Compute results, feedback contents after real draws, query values, multi-pass results, actual queue/readback ordering, and real device-loss recovery require a real backend. Those remain `unverified`; mock numbers or buffers are not GPU results. |
| **Slice 4: images and raw texture paths** | Raw texel byte validation, checked extent/stride/mip/layer calculations, malformed-input handling, descriptor generation, queue-call ordering, and a tightly specified CPU PNG decoder can be tested without a GPU. Image-derived dimensions and copy layouts can be checked as descriptors and commands. | Actual upload, sampling, mip/layer behavior, sRGB/color fidelity, and image-backed rendered bytes require a real backend. Node has no browser `createImageBitmap`; the test stub is not decode proof (`tests/npm/helpers/mock-gpu.js:44-78`). JPEG/WebP, profiles, premultiplication, orientation, and video remain separately named unsupported capabilities, not silent conversions. |
| **Slice 5: packaging and CLI bridge** | Version/provenance recording, optional-companion resolution, offline packed installation of the non-GPU subset, exact absence/refusal behavior, stdout/stderr discipline, and no-output-on-refusal can be tested. A companion may be explicitly installed; no implicit `npx` download is permitted. | The packed-consumer **render-and-read-pixels** gate cannot run. Packaging a refusal is not packaging a renderer, and a packed mock trace is not the plan's final packaging gate. No companion/Node bridge should be selected as the real rendering architecture until a runnable route exists. |

The negative fixtures for corrupt PNGB, unknown ABI, missing shared executor,
unavailable feature, invalid texture write, malformed image, and unsupported media
can and should be landed with the subset. Fake device-loss and close races are useful
contract tests, but must be labelled fake; real backend loss remains outstanding.

**Original VGPU-03 cannot be marked complete on this evidence.** In particular, its
first public pixel assertion, packed rendering examples, real triangle, real parity
corpus, actual headless readback, and real device-loss/no-GPU backend gates are not
replaced by the table above.

## 2. Route A versus B: there is no route decision to make

Neither route currently satisfies the prototype's entry condition on this host:

- **A — Node + Dawn/WebGPU + embedded WASM + JS dispatcher:** the reusable executor,
  loader, and dispatcher are demonstrably present, but Node has no WebGPU adapter and
  the required native npm package is neither installed nor permitted under the
  owner's constraint. The plan's recommendation to try A first remains an untested
  architectural preference, not a selection supported by parity evidence.
- **B — native CLI/reference dispatcher + wgpu-native:** the reference dispatcher and
  native backend source exist, but this checkout has no vendored library, no provisioned
  Linux native-render build, no local GPU, and a refusing CLI/test gate. Recorded Mac
  native snapshots, where available, prove a different host's supported native source
  paths; they do not prove this host's route B or the complete public artifact API.

Accordingly, the deliverable is **subset plus recorded remainder**, not “A wins,”
“B wins,” or “use the browser as the Node backend.” Reopen the architecture decision
only when at least one route is actually installed and runnable under an approved
constraint change or on a provisioned supported host. Then compare the same shipped
artifacts across multi-pass, compute/feedback, images, readback, lifecycle, and device
loss as the plan requires; an initialization log or triangle alone still does not
select the route.

## 3. The triangle red test and parity evidence

### Mac CDP cannot carry either headless gate

The CDP fixture connects Playwright to Chromium and probes `navigator.gpu` in a page
(`tests/e2e/qemus-test.js:1-31`). It can produce the browser half of a comparison and
an expected browser image. It cannot satisfy:

- TDD step 2's requirement that the actual compiled PNG pass on the **selected
  headless backend**; or
- TDD step 3's browser/**Node** execution and pixel comparison.

A triangle test that currently fails with `headless-backend-unavailable` is a valid
**negative refusal test**. It is not the required real-triangle RED→GREEN proof:
there is no selected implementation on which to watch the same real-pixel test turn
green. Keep the real test pending with that reason rather than counting the refusal
as its completion.

A Node/embedded-executor run over MockGPU may separately establish command-structure
parity with a browser trace. That row must be labelled mock command evidence and
cannot acquire a pixel-pass verdict from the Mac browser half.

### Required evidence line

Use this wording, or wording preserving every fact, beside VGPU-03's result:

> **Headless real-render evidence: UNVERIFIED.** No runnable Node/Dawn or native/wgpu
> backend exists on this host under the approved constraints. Executor/payload and
> deterministic command tests may pass with the real WASM executor and MockGPU, but
> no headless GPU submission or pixel readback occurred. The real triangle test,
> browser/Node pixel parity, and packed-consumer render gate remain unmet. Mac
> Chromium over CDP supplies browser reference evidence only; it is not a Node or
> headless runtime result.

A parity/evidence row must preserve the asymmetry rather than writing one aggregate
`pass`. Its minimum shape is:

```text
{
  fixture, artifactSha256, size, time, frame, controls,
  browser: { status: "passed" | "failed" | "unavailable", runtime: "browser", ... },
  node: {
    status: "unavailable",
    executed: false,
    submitted: false,
    pixelReadback: false,
    pixels: null,
    refusal: { code: "headless-backend-unavailable" }
  },
  comparison: {
    status: "unverified",
    commandStructure: "not-run",
    pixels: "not-run"
  }
}
```

If a separate mock command comparison ran, add a distinct
`mockCommandTrace: { status, device: "mock", pixelEvidence: false }` field. Do not
turn `comparison.status` into `passed`, do not put browser pixels in `node.pixels`,
and do not use zeroes, an empty array, or a transparent PNG for unavailable readback.

## 4. Public contract and literal refusal shape

### What the subset may promise

The non-GPU subset may promise artifact parsing/inspection, executor/ABI compatibility
checks, deterministic command generation, and explicitly requested mock traces. Those
operations need names and result types that say what they are. A trace API must return
commands/trace data, not a render instance with fabricated textures.

The plan's `load`/`draw`/`readTexture` surface continues to mean **real headless
artifact rendering**. It must not silently become a parser or MockGPU API. If `load`
is retained as the real-renderer constructor, it rejects before returning an instance
when no real backend is available. An explicit test-only/mock trace API is separate;
`backend: "auto"`, `"hardware"`, and `"software"` never select it.

`draw` may resolve only after the documented real submission/queue observation point.
`readTexture` may resolve only with bytes from an actual completed map/readback and
its exact layout metadata. Neither may resolve successfully from a recording fake.
`close` may still clean up and settle after another operation rejects; successful
cleanup is not successful rendering.

### JavaScript refusal

Real-render operations return rejected promises (or throw before an async operation
is created for invalid synchronous arguments). They never resolve to
`{ ok: false }`, `null`, `undefined`, an empty `Uint8Array`, or placeholder pixels.
The refusal is a structured `PngineCapabilityError`; for this environment:

```text
{
  name: "PngineCapabilityError",
  code: "headless-backend-unavailable",
  surface: "node",
  operation: "load",
  capability: "real-render",
  requirement: null,
  message: "No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read."
}
```

Use stable distinctions for subsequent failures:

- `headless-adapter-unavailable`: a backend exists but no adapter satisfies the
  requested `hardware`/`software` policy;
- `capability-unsupported`: the named `capability` and, where applicable, the plan-02
  `requirement` ID is unsupported (for example `image.decode.jpeg`, `media.video`, or
  `input.dom-pointer`);
- `readback-unavailable`: an explicit mock/trace instance or a particular legal
  texture/format has no real readback path;
- the existing malformed-artifact/ABI errors remain distinct from host capability
  absence.

A missing backend must not be softened to “unsupported media,” and an unsupported
artifact requirement must not be misreported as a missing adapter. If no installable
companion exists, the message must not invent an install command.

### CLI refusal

For a real-render request, print an actionable error and exit nonzero; the current
compiled-out native `--frame` path already uses exit **7**. JSON output uses an error
object, not a healthy/empty render result:

```text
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
```

The command creates/truncates no requested image, golden, or capture and leaves any
existing destination byte-identical. Binary stdout remains clean. A successful
`doctor` probe is different: it may report its render domain as `unverified` with
`submitted: false` and `pixelReadback: false`, while reporting compile health
separately, exactly as plan 04 requires.

## 5. Ordering after the shrink

**Run a narrowed VGPU-04 next, not full VGPU-09.** VGPU-04 can turn this ruling into
repeatable public evidence through:

1. the pure suite parser and validation;
2. the fake backend's draw/capture ordering and report contract;
3. doctor's missing-backend/no-adapter/failed-map/exit probes, with rendering
   `unverified` and compilation reported separately;
4. provenance/report schemas that preserve unavailable cells and artifact hashes; and
5. packed offline tests for parsing, refusal, no partial golden, and output safety.

VGPU-04's real golden, stateful real-pixel, hardware/software cross-backend, and packed
real-render gates remain open. It cannot be marked complete under its current done
criteria merely because its parser and refusal tests pass.

The numeric **03 → 04** ordering therefore remains useful, but its meaning changes:
03 supplies a compatibility/refusal surface and 04 verifies that subset. The roadmap's
original “real artifact loop” foundation is still open. No global numeric reorder is
required now; what must change is that no downstream plan may treat 03/04 as having
supplied Node/headless real-render evidence.

- **09:** measurement, schema/wire work, reference/browser command parity, lifecycle
  tests, and browser real-pixel twins may proceed only under an explicit reduced
  scope. Native/headless later-frame pixels, real recovery, and the full native/headless
  done criteria remain deferred. Do not silently advance to “full 09” on the narrowed
  03/04 evidence.
- **14:** pure request/layout tests, fake async lifecycle tests, real browser/core
  readback, and optional browser capture can proceed on their existing browser tracks.
  Node parity and headless readback remain explicitly deferred; Mac CDP does not close
  them.
- **18:** pure policy/report work and any independently provisioned browser profiling
  can proceed only with their limits named. Headless profiling and any gate depending
  on 03/09/14's missing real-runtime evidence remain unmet. This does not justify
  promoting 18 earlier in the order.

If the program requires whole-plan completion before moving on, the roadmap blocks at
the unmet 03/04 real-render gates. If reduced plans are accepted, every downstream
record must carry the same remainder rather than converting dependency names into an
implicit support claim.

## 6. Claims the record must correct, not inherit

1. **Current `--frame` is not shipped-artifact execution.** `render` requires SJON
   source, calls the compiler, then runs the Zig reference dispatcher
   (`src/cli/render.zig:1-20,349-410,781-838`). On this host it refuses before render.
   Even on a provisioned Mac, that path proves native rendering of newly compiled
   bytecode; it does not prove loading an existing PNG/PNGB or running the artifact's
   embedded WASM executor. It can be a native oracle only after the artifact-loading
   boundary and provenance are made explicit.
2. **“Node can execute the WASM” is not “Node is supported.”** Node WebAssembly plus
   test-only loaders/recording devices already execute real executor bytes, but the
   public Node entrypoints are stubs, `navigator.gpu` is absent here, and the generated
   capability matrix marks every Node requirement unsupported. No Node version/OS row
   may be advertised as real-render qualified from these tests.
3. **Mock readback is not pixel readback.** The 66 passing positive controls include
   real executor and dispatcher behavior but use recording/mock resources. Existing
   `onTextureReadback` tests establish copy/map/event contracts, not actual GPU texture
   contents. Native `read_pixels` source in the wgpu-only build is not local evidence,
   and browser/CDP readback remains browser evidence.
4. **Mock image helpers are not media decode.** The Node test harness stubs
   `createImageBitmap` and reads PNG dimensions for recording purposes. That cannot
   support claims about PNG pixel decode, JPEG/WebP, color management, orientation,
   video, or browser parity.
5. **Native support is a distinct, partial surface.** Native snapshots or successful
   initialization on another host cannot be generalized into embedded-executor parity,
   complete opcode support, real device-loss behavior, or this environment's headless
   capability. Native stubs/refusals and backend provenance stay visible.
6. **Plan 03's recommendation is not a route result.** No multi-pass/compute/image/
   readback/device-loss comparison has selected A or B. All real-render artifacts,
   examples, parity tables, and done criteria must retain the unmet status until such
   evidence exists.

## Scope of this consultation

This consultation writes only `.agent/control/consult-headless-scope.md`. It changes
no product source, plan, public documentation, fixture, dependency, or generated
artifact. It ran the direct environment/CLI probes and the 66-test non-GPU positive
control suite above; it did not run or claim a real GPU lane. No temporary output
image was created by the refused `--frame` probe.
