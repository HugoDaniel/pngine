# Verification suites (`pngine doctor` / `pngine verify`)

A **verification suite** is a declarative JSON document that names one artifact,
its canvas size, and an ordered list of draw plus capture cases. In this build
it is validated and reported only: no artifact is compiled, submitted or
rendered, and no pixels are read. The real-golden, backend and pixel steps are
later work; see `docs/plans/vgpu/04-doctor-and-artifact-verification.md`.

`pngine doctor` reports what it measured and marks the rest `unverified`, and on a
host with no headless backend its render verdict is a named refusal, not a pass.

## Commands

```text
pngine doctor [--suite <file>] [--json]
pngine verify <artifact> --suite <file> [--json]
```

`doctor` validates the optional suite and reports the host's domains. `verify`
validates the suite, checks that the positional artifact exists, and then
refuses the absent headless backend with `headless-backend-unavailable` (exit
7) instead of claiming the artifact passed. `--update` is not implemented in
this dry slice.

`--json` writes the machine report to stdout and keeps human text off stderr.
Without `--json`, the human report goes to stderr and stdout stays empty.

## Suite version 1

The top level is an object with `version`, `artifact`, `size` and `cases`:

```json
{
  "version": 1,
  "artifact": "./effect.png",
  "size": [256, 256],
  "cases": [{
    "name": "bloom-on",
    "draws": [
      { "time": 0, "uniforms": { "bloom": 0.2 } },
      { "time": 0.0166666667, "uniforms": { "bloom": 0.8 } }
    ],
    "capture": { "texture": "output", "mipLevel": 0, "format": "png" },
    "expected": "./golden/bloom-on.png",
    "tolerance": { "preset": "high-precision" }
  }]
}
```

### Top level

| Field | Type | Required | Rule |
|---|---|---|---|
| `version` | integer | yes | Must be exactly `1`. |
| `artifact` | string | yes | Non-empty safe path relative to the suite's directory; must exist. |
| `size` | `[integer, integer]` | yes | Both entries positive; each at most `16384`. |
| `cases` | array of case objects | yes | Non-empty; at most `256` cases. |

### Case

| Field | Type | Required | Rule |
|---|---|---|---|
| `name` | string | yes | Non-empty and unique across the suite. |
| `draws` | array of draw objects | yes | Preserved in order; at most `1024` draws in one case. |
| `capture` | object | yes | Exactly one capture per case. |
| `expected` | string | yes | Non-empty safe relative path; must exist. |
| `tolerance` | object | no | One tolerance source; absent means the `default` preset. |
| `frame` | string | no | Non-empty when present; recorded but not resolved in this dry slice. |

### Draw

| Field | Type | Required | Rule |
|---|---|---|---|
| `time` | number | yes | Finite and at least `0`. |
| `uniforms` | object | no | Preserved as declared; values are not resolved against a loaded artifact here. |

### Capture

| Field | Type | Required | Rule |
|---|---|---|---|
| `texture` | string | yes | Non-empty. |
| `format` | string | yes | `png` or `bin`. |
| `mipLevel` | integer | no | `0` through `32` inclusive; default `0`. |

### Tolerance

| Field | Type | Required | Rule |
|---|---|---|---|
| `preset` | string | no | `default` (0.985 / 5), `high-precision` or `high` (0.99 / 2), `compute-tolerant` or `compute` (0.95 / 10). |
| `precision` | number | no | Finite, `0` through `1`. |
| `maxDifference` | integer | no | `0` through `255`. |

Version 1 accepts **one** tolerance source. Giving a `preset` together with an
explicit `precision` or `maxDifference` is a `tolerance-contradiction`: a
declarative suite must not carry two answers to one threshold.

## Caps: exactly at the limit is accepted

The limits are inclusive. A document at the limit is accepted; only a larger
value is `limit-exceeded` (or `invalid-size` / `invalid-capture` where noted).

| Limit | Accepted | Refused above it |
|---|---|---|
| Suite bytes | `4194304` (4 MiB) | `limit-exceeded` |
| Cases per suite | `256` | `limit-exceeded` |
| Draws per case | `1024` | `limit-exceeded` |
| Canvas width/height | `16384` | `invalid-size` |
| `capture.mipLevel` | `32` | `invalid-capture` |
| JSON container nesting | `64` | `nesting-limit` |

The suite byte cap is applied while the file is opened and read, before any JSON
is parsed. The case, draw and nesting caps are checked in one pass over the
scanner's events, before the DOM or any dotted path is built. An over-cap
document reports that one refusal and is not partially validated.

## Ordering, pause/seek and capture rules

- `draws` are executed in array order and none are discarded.
- The case object is authored with `draws` before `capture`. A `capture` with no
  draw is `capture-before-draw`; a `draws` key written after `capture` is
  `draw-after-capture`; two `capture` keys in one object is `capture-twice`.
- Version 1 has **no pause or seek operations**. `pause` and `seek` are unknown
  fields (`unknown-field`), not silently ignored time controls. A future version
  that adds them must bump `version` and define their ordering.

## Safe paths

`artifact` and `expected` are resolved relative to the suite file's directory.
A path is refused as `unsafe-path` when it is absolute (POSIX or Windows), a
drive-letter or drive-relative spelling, contains a NUL byte or a backslash
separator, has a `..` component that climbs above the suite directory, or
resolves (following symlinks) outside that directory. A `..` that stays inside
is allowed; a symlink whose canonical target stays inside is allowed. A dangling
link, a directory, or a missing file is `missing-artifact`.

## Refusal codes

Findings carry a stable `code`, the suite or case they belong to (`case` is
`null` at suite scope), the field name, a JSON-style `path`, and a message.

| Code | Refusal |
|---|---|
| `invalid-json` | Input is not valid JSON. |
| `unsupported-version` | `version` is not `1`. |
| `unknown-field` | A field is not in the version-1 table; validation continues elsewhere. |
| `duplicate-field` | A JSON object repeats a key (the dedicated capture case uses `capture-twice`). |
| `missing-field` | A required field is absent. |
| `invalid-type` | A value has the wrong JSON type. |
| `invalid-value` | A field is empty or otherwise outside its allowed scalar domain. |
| `duplicate-case-name` | Two cases share a `name`; reported on the later case. |
| `unsafe-path` | `artifact`/`expected` breaks one of the path rules above. |
| `invalid-time` | A draw `time` is negative or non-finite. |
| `invalid-size` | `size` is malformed, non-positive, or above `16384`. |
| `invalid-tolerance` | An unknown preset or unsatisfiable tolerance value. |
| `tolerance-contradiction` | A preset and an explicit threshold are both present. |
| `invalid-capture` | A capture format is not `png`/`bin`, or `mipLevel` is outside `0..32`. |
| `missing-artifact` | `artifact` or `expected` is absent, unreadable, a directory, or a dangling link. |
| `capture-before-draw` | A capture has no draw before it. |
| `capture-twice` | One case object has more than one `capture` key. |
| `draw-after-capture` | The `draws` key appears after `capture`. |
| `limit-exceeded` | The suite is over 4 MiB, has more than 256 cases, or a case has more than 1024 draws. |
| `nesting-limit` | JSON container nesting is deeper than 64. |

## Report domains

The report keeps three domains separate. A machine consumer must read the
domain it cares about, not infer one from another:

| Domain | Values in this slice | Meaning |
|---|---|---|
| `suite.status` | `valid` / `invalid` / `unavailable` / `not-attempted` / `absent` | Suite schema and referenced-file validation. This is suite validation's own domain. |
| `compilation.status` | always `unverified` | No compiler ran. The compilation probe is `skip` with that reason; it never borrows the suite's verdict. |
| `render.status` | always `unverified` | No frame was submitted and no pixels were read; `submitted` and `pixelReadback` are `false`, and the refusal code is `headless-backend-unavailable`. |

A failed operation marks only itself. If the artifact cannot be read, the
artifact probe is `fail` while a previously validated suite stays `valid`; if
the suite is invalid or unreadable, the artifact probe is `skip` with
"not attempted" evidence. The probe chain uses the same discipline for the
backend: a probe that did not run is `skip`, never `ok` or `fail`.

Reports are shareable evidence. Absolute host paths are never serialised: every
path field is written repo-relative when it already is, and otherwise as the
non-host-specific descriptor `<external>/<basename>`; free-form messages have
absolute path tokens replaced the same way. When a path cannot be normalised
safely, the descriptor and the refusal reason are both reported.

## Exit codes

| Command | Exit | Meaning |
|---|---|---|
| `doctor` | 0 | Suite valid (or no suite supplied); render stays `unverified`. A missing backend alone is deliberately 0. |
| `doctor` | 1 | Invalid arguments. |
| `doctor` | 2 | Suite file or its directory could not be read. |
| `doctor` | 4 | Suite invalid (including over its 4 MiB cap). |
| `doctor` | 7 | A probe after backend discovery failed (adapter/device, executor loading, submission, readback, or cleanup). |
| `verify` | 1 | Invalid arguments, missing artifact/`--suite`, or `--update`. |
| `verify` | 2 | Suite or artifact could not be read. |
| `verify` | 4 | Suite invalid; suite findings take precedence. |
| `verify` | 7 | Suite valid but the render backend cannot be used: no backend, or a probe after backend discovery failed. |

A post-discovery probe failure reaches exit 7 for both commands because the
suite was validated but the render claim is not usable. Backend discovery
failing on its own does not: this build's documented no-backend `doctor`
verdict is deliberately exit 0, while `verify` refuses that same environment
with 7 because it was asked to verify a render.

## JSON shape (doctor, valid suite)

```json
{
  "command": "doctor",
  "status": "ok",
  "verdict": "unverified",
  "suite": {
    "path": "verify.json",
    "status": "valid",
    "version": 1,
    "artifact": "./artifact.png",
    "size": [256, 256],
    "cases": 1
  },
  "compilation": {
    "status": "unverified",
    "evidence": "no compiler ran; suite validation is reported in the suite domain"
  },
  "render": {
    "status": "unverified",
    "attempted": false,
    "submitted": false,
    "pixelReadback": false,
    "nonTransparent": false,
    "refusal": {
      "code": "headless-backend-unavailable",
      "message": "No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read."
    }
  },
  "probes": [
    { "id": "artifact", "status": "skip", "evidence": "no artifact supplied" },
    { "id": "suite", "status": "ok", "evidence": "suite schema and referenced files validated" },
    { "id": "compilation", "status": "skip", "evidence": "no compiler ran; suite validation is reported in the suite domain" },
    { "id": "backend-discovery", "status": "fail", "evidence": "headless-backend-unavailable", "prescription": "Provide a runnable headless WebGPU backend; this build has none." },
    { "id": "adapter-device", "status": "skip", "evidence": "no backend to create an adapter or device" },
    { "id": "executor-loading", "status": "skip", "evidence": "no backend to load an executor against" },
    { "id": "submission", "status": "skip", "evidence": "no frame was submitted" },
    { "id": "readback", "status": "skip", "evidence": "no pixels were read" },
    { "id": "cleanup", "status": "skip", "evidence": "nothing was allocated" }
  ],
  "findings": []
}
```

An invalid suite uses `"status": "error"`, `"verdict": "unhealthy"`, its full
`findings` array, and an `error` object with code `verification-suite-invalid`.
`verify` on a valid suite uses `"status": "error"` with
`"verdict": "unverified"` and `"error": {"code": "headless-backend-unavailable"}`.

## Human shape (stderr)

```text
doctor: suite 'verify.json' valid (schema version 1, 1 cases, 0 finding(s))
doctor: compilation: unverified - no compiler ran; suite validation is reported in the suite domain
doctor: render: unverified - headless-backend-unavailable; No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read.
doctor: probe backend-discovery: fail - headless-backend-unavailable
doctor:   evidence: No installed, runnable headless WebGPU backend is available; no frame was submitted and no pixels were read.
doctor:   prescription: Provide a runnable headless WebGPU backend; this build has none.
doctor: verdict: unverified
```

Every failed probe is listed in the same order as the JSON `probes` array,
with its code, evidence, optional environment detail and prescription. A
close timeout therefore prints `headless-close-timeout`, its evidence and the
external-watchdog prescription rather than only an unhealthy verdict.

Invalid suites list each finding as
`  invalid-time (case 'a', field 'time') [cases[0].draws[0].time]: ...`, then
the verdict.
