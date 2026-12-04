# Adaptive quality: a document pattern and a host recipe

PNGine has no runtime shader compiler and no performance telemetry. Adaptive
quality is therefore two things, both outside the engine:

1. **A document pattern** — the artwork declares every tier up front and one
   host-set `(control …)` chooses among them.
2. **A host policy** — the application samples signals it already owns, applies
   hysteresis, and writes the control with `setUniform` or the CLI's
   `--control`.

The selector protocol already exists. A host writes a declared control through
`setUniform(p, "quality", n)`; the next draw reads it, and the document's
`(select …)` or `(step-group …)` guards choose predeclared work. No pipeline is
created at the switch and no engine feature is required.

## The worked document

`examples/adaptive_quality.sjon` declares three render pipelines at materially
different costs, then selects one with `(control :name quality :default 1)`:

| Tier | Control value | Pipeline | Cost shape | Draws |
| --- | --- | --- | --- | ---: |
| Low | `0` (and anything `<= 0`) | `lowPipe` | one flat, single-sample fullscreen draw | 1 |
| Middle | `1` (the authored default) | `midPipe` | four-octave value-noise fBm, two seeded fullscreen layers | 2 |
| High | `2` (and anything `>= 2`) | `highPipe` | twelve-octave fBm over two noise fields, four seeded fullscreen layers | 4 |

The choice is visible without a GPU. Run the built CLI:

```sh
pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=0
pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=1
pngine inspect examples/adaptive_quality.sjon --json --frames 0 --control quality=2
```

The three `first_frame` command streams are different:

| Control value | Frame commands | Draws | Pipeline set |
| --- | ---: | ---: | --- |
| `quality=0` | 7 | 1 | `lowPipe` |
| `quality=1` | 8 | 2 | `midPipe` |
| `quality=2` | 10 | 4 | `highPipe` |

Those are **CPU-emitted command counts**, not GPU costs and not durations.
Every `inspect` row reports `device: "wamr"` and `pixelEvidence: false`; this
page makes no pixel claim. The deterministic frozen traces are
`tests/zig/golden/adaptive_quality.trace`, `.quality0.trace` and
`.quality2.trace`.

The document's selector is ordinary SJON:

```sjon
(control :name quality :default 1)

(select :name chooseTier :on quality
  (case :at-most 0 :perform [lowPass])
  (case :at-most 1 :perform [midPass])
  :else [highPass])
```

`(select …)` is sugar for a chain of guarded step-groups; cases are tried in
source order and the first match wins. That ordering is also the clamp. A
finite value below `0` takes `lowPass`, and a value above `2` takes the
`:else`, `highPass`.

## Predeclared, not dynamic

PNGine cannot compile a pipeline at runtime. Adaptation therefore chooses among
work the document already declares; it does not build a new shader when the
level changes. This is a deliberate constraint, not a limitation to route
around:

- every tier is validated and allocated up front, so a switch allocates
  nothing;
- a switch is a control write plus whichever predeclared draws the document
  guards in;
- startup cost, resident memory and both tiers' shader text are paid even when
  the host stays at one level — the document author decides whether that
  tradeoff is acceptable;
- a host that needs a genuinely different pipeline cannot get one from a live
  document; it must load another artifact, or the document must have declared
  that tier.

When the choice is between named frames instead, `setFrame(p, "low")` pins a
predeclared frame. The control path is the one the worked example and the
golden lanes exercise.

## Signals a host may use

A host policy is only as honest as its inputs. These are host-side values, not
engine performance counters.

| Signal | What it is | What it is **not** | How it maps to a tier |
| --- | --- | --- | --- |
| Device pixel ratio and canvas size | The physical pixels the canvas will shade; `canvas.width * canvas.height` is the target's pixel count. | Not a speed measurement, and not GPU work by itself. A high-DPR canvas is more pixels, not proof of a slow GPU. | A starting cap: a large physical target starts at Middle or Low; a small one may start at High. A resize resets the dwell window. |
| `navigator.hardwareConcurrency` | A coarse, privacy-reduced hint at logical CPU cores. | Not GPU capability, not available memory, not a present-rate measure, and browsers may cap or round it. | A starting tier only (e.g. `<= 2` starts Low, `<= 4` Middle, else High). Never treat it as a live signal. |
| `navigator.deviceMemory` where present | A coarse RAM bucket in GiB, where the browser exposes it. | Not GPU memory, not a WebGPU limit, not universally present, and privacy-reduced. | A starting tier only; absent means "no opinion", not "plenty". |
| `prefers-reduced-motion` | A user preference: the user asked for less motion. | Not a performance signal, and not permission to ignore their request because frames are fast. | A consent cap: choose Low and prefer a still/subtle path; do not upgrade out of it automatically. |
| `document.visibilityState` (`visibilitychange`) | Whether the page is visible and which tab is foreground. | Not a slow frame. A hidden tab throttles RAF; its gap is a visibility event, not GPU load. | Pause sampling while hidden and reset the hysteresis window on return; do not change tier because of the gap. |
| Playback-clock frame delta (`beforeDraw({ deltaTime })`) | The playback-clock advance since the previous driver draw, in seconds; it is wrapped by `loop`. | Not wall time, not display time, not CPU encode time, and not GPU duration. A hidden-tab gap is unclamped and is a playback gap, not a slow GPU. Intentional `fps` caps make between-draw deltas larger by design. | Compare the interval against the *intended* budget and require a sustained trend before a one-step change. A single large delta proves nothing. |
| `getStats()` | Live/total GPU objects the dispatcher holds, executed command buffers, WASM bytes and lifecycle flags. | **It does not measure performance.** It is a lifecycle/leak instrument: no timing, no per-frame command count, no GPU or CPU cost. Its `frameCount` is the number of loaded `(frame …)` definitions, not frames presented. | Do not feed it to quality. Use it to detect leaks or lifecycle faults, separately. |

If you need an honest wall-clock health number, take it around your own draw
call on the host side and account for the target cap. PNGine exports no
presented-FPS, encode-time or GPU-time counter. GPU timestamps, occlusion
results and readbacks are diagnostic data and must not be routed into a control:
that would violate the no-GPU-feedback contract.

## The loop

The smallest safe policy is sample → hysteresis → one control write → the next
draw uses it.

1. **Sample on draws, not on a free-running timer.** `beforeDraw` runs once per
   intended draw and receives `{ time, deltaTime, frameIndex }`. A hidden tab
   runs no draws. A cap means fewer samples, not slower samples.
2. **Normalise for intent.** Compare the interval with the interval the host
   asked for. If `play(p, { fps: 30 })` is active, a healthy draw interval is
   around 33 ms, not 16 ms. Do not call an intentional 30 fps run "slow".
3. **Apply hysteresis with a dwell rule.** Example: require 2 s of sustained
   over-budget draws to move down one tier, and 8 s of sustained under-budget
   draws to move up one tier; after any change, ignore samples for 2 s; reset
   both accumulators on `visibilitychange` and resize. A one-way downshift is
   the conservative default; automatic upgrades are the risky half.
4. **Write once.** `setUniform(p, "quality", tier)` writes the declared
   control; with the example's `:before [writeQuality]`, that frame's
   `control-inputs` write carries it to the GPU, so the guard and the shader
   read one value. Returning `{ uniforms: { quality: tier } }` from
   `beforeDraw` is the same write with the draw.
5. **Let the next draw use it.** No recompile, no pipeline creation, no load.
   The guarded pass for the new tier runs on the next draw.

A minimal host shape:

```js
const TIERS = [0, 1, 2];
let tier = 1;
let slowFor = 0;
let fastFor = 0;
let changedAt = 0;

play(p, {
  beforeDraw({ time, deltaTime }) {
    const budget = 1 / 30; // the fps cap this page asked for
    if (time - changedAt > 2) {
      if (deltaTime > budget * 1.5) {
        slowFor += deltaTime;
        fastFor = 0;
      } else if (deltaTime < budget * 0.75) {
        fastFor += deltaTime;
        slowFor = 0;
      } else {
        slowFor = 0;
        fastFor = 0;
      }
      if (slowFor > 2) {
        tier = Math.max(0, tier - 1);
        slowFor = 0;
        changedAt = time;
      } else if (fastFor > 8) {
        tier = Math.min(TIERS.length - 1, tier + 1);
        fastFor = 0;
        changedAt = time;
      }
    }
    return { uniforms: { quality: TIERS[tier] } };
  },
});
```

## Failure modes

- **Value outside the declared range.** `--control quality=3` is accepted by
  the CLI because `--control` has no per-control range metadata; it validates
  only that the value is one finite f32. The document owns the range. The
  worked example clamps with its ordered `:at-most` ladder: `quality <= 0`
  runs Low and `quality >= 2` runs High. A document without a catch-all
  `:else` instead runs nothing when no case matches. Decide and pin which
  behaviour your document means.
- **Non-finite values.** `--control quality=NaN`, `quality=inf` and the other
  non-finite spellings are refused before any report or output; `setUniform`
  refuses a non-number or non-finite value for a control and reports
  `source: "set-uniform"`.
- **Unknown name.** `--control nope=1` is refused with the controls the
  document actually declares; `setUniform(p, "nope", 1)` reaches
  `options.onError` with `source: "set-uniform"`. A misspelt control does not
  silently change a tier.
- **Fast frames, no GPU feedback.** The host sees draw cadence, not GPU
  duration. A fast interval can still hide a heavy GPU queue; that is exactly
  why the policy is conservative and why GPU timing is diagnostic-only.
- **Two writers.** Do not let a `beforeDraw` patch and an independent
  `setUniform` race for the same control. Pick one seam per draw.

## Battery and thermal honesty

A web page cannot read thermals directly. WebGPU exposes no device temperature,
no throttling state and no reliable "GPU is busy" figure. Battery Status
exposure is not universal, is frequently permission-gated or absent, and does
not report GPU power. Treat every signal above as a **proxy**:

- sustained over-budget draw intervals may mean CPU encode work, a display cap,
  a background tab, or a hot device — the host cannot tell which from the
  playback clock alone;
- `hardwareConcurrency` and `deviceMemory` are coarse hints, not measurements;
- `prefers-reduced-motion` is a user decision, not evidence of load;
- the conservative one-way High-to-Low transition is honest about that
  uncertainty: it avoids oscillating on noisy data and never claims to optimise
  a cost it cannot observe.

If the application has a trustworthy external signal (a user setting, an
explicit battery/thermal hint supplied by the platform), it may use it as a
cap. It should still keep the no-GPU-feedback contract and state the proxy's
limits next to the policy.
