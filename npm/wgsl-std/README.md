# @pngine/wgsl-std

Reviewed plain-WGSL helpers for PNGine documents, delivered as a
[plain-WGSL package](../../docs/wgsl-packages.md). This first slice holds two
operations taken from [Clock](https://git.hugodaniel.com/hugo/inercia-2026)
(`clock/kernels/scene_lib.wgsl`): affine point application and premultiplied
surface-over.

| Export | Declarations | What it is |
| --- | --- | --- |
| `@pngine/wgsl-std/affine2d` | `Transform2D`, `transform2D`, `toParent` | A 2D affine transform, its constructor, and child-local → parent point application |
| `@pngine/wgsl-std/surface` | `Surface`, `over` | A premultiplied colour with alpha, and source-over compositing |

Every function is pure. The fragments declare no bindings, no globals and no
entry points, and they use no derivative built-in, so either one is valid in a
vertex, fragment or compute entry point. The `.wgsl` files are ordinary WGSL:
no pngine syntax, and usable by any WGSL tool.

## Depending on it

Install the package, then name an export from a `(wgsl …)` form and import
that form's name where it is used:

```text
(wgsl :name affine :package "@pngine/wgsl-std/affine2d")
(wgsl :name surface :package "@pngine/wgsl-std/surface")
(shader-module :name m :imports [affine surface] :code """
@compute @workgroup_size(1) fn main() {
  let t = transform2D(vec2f(1.0, 2.0), 0.5, vec2f(2.0, 3.0));
  let p = toParent(t, vec2f(0.25, -0.5));
  let c = over(Surface(vec3f(0.25, 0.0, 0.5), 0.5), Surface(vec3f(0.1, 0.2, 0.3), 1.0));
}
""")
```

The compiler finds the package by its own rules — the nearest
`node_modules/@pngine/wgsl-std/pngine.package.json` at or above the document,
never above the compile root — and nothing else about installation matters to
it.

### Pinning it

A document's `:package` names a package and no version. A version and a
content digest can be pinned only where a **package** depends on another
package, in the dependent's own `pngine.package.json`:

```json
{
  "format": 1,
  "name": "clock-scene-lib",
  "version": "1.0.0",
  "exports": { ".": "scene_lib" },
  "fragments": {
    "scene_lib": {
      "file": "./wgsl/scene_lib.wgsl",
      "imports": [{ "package": "@pngine/wgsl-std/affine2d" }, { "package": "@pngine/wgsl-std/surface" }]
    }
  },
  "dependencies": {
    "@pngine/wgsl-std": { "version": "0.1.0", "integrity": "sha256-<64 lowercase hex>" }
  }
}
```

The compiler then refuses a mismatch by name: `dependency_version_mismatch`
when another version is installed, `integrity_mismatch` when the same version
has other bytes. A document that imports `@pngine/wgsl-std` directly gets no
such check; it relies on its npm lockfile, and can compare the digest the
compile reports against one it expects.

To read the digest of an installed package, compile once and look at either
record: `pngine validate <root> --json` lists `packages[].integrity`, and a
`--manifest` compile carries `integrity` on every `package-fragment` row.

## Conventions

These are the conventions Clock's own callers rely on. They are properties of
the call sites, not of the arithmetic, so they are stated here and each one
cites where Clock relies on it. Line numbers are in Clock at the commit named
under [Provenance](#provenance).

### Angles are radians

`transform2D` passes `angle` straight to `cos` and `sin`; it converts nothing.

- Every literal Clock writes in degrees goes through `radians(…)` first:
  `kernels/finale.wgsl:108` (`radians(40.15)`), `kernels/clock_scene.wgsl:252`
  (`radians(25.0)`), `kernels/scene_lib.wgsl:411` (`radians(30.0)`).
- Fractions of a turn are written with `PI`/`TAU`:
  `kernels/clock_scene.wgsl:224` (`-PI * 0.45`), `kernels/scenes.wgsl:90`.
- One literal reads like degrees and is not: `kernels/impact.wgsl:58` passes
  `270.0 + hitApproach * 4.0 + PI` — about 43 turns, used for its remainder.

### Positive Y points down

Clock's world has +x to the right and +y downward, with one world unit equal
to the viewport height (`kernels/scene_lib.wgsl:93-101`, repeated at
`kernels/snap_flying.wgsl:4`). The functions here do not depend on that; the
**direction of a rotation does**:

- `transform2D(position, angle, scale)` builds the basis with columns
  `(c, s) * scale.x` and `(-s, c) * scale.y`, so a positive angle turns local
  +x toward local +y. In a y-up frame that is counter-clockwise; on Clock's
  y-down screen it is **clockwise**, the way a clock hand moves.
- Clock's clock markers use that same matrix on the 12-o'clock vector:
  `kernels/scenes.wgsl:90-91` takes `angle = TAU * marker / 36.0` and the
  direction `vec2f(sin(angle), -cos(angle))`, which is `(0, -1)` rotated by
  `transform2D`'s basis — marker 0 at the top, increasing indices clockwise.

### Transform parameter order and direction

- `transform2D(position, angle, scale)` — position first, then angle, then
  scale. Applied to a local point `p`, the result is
  `R(angle) * (p * scale) + position`: **scale along the local axes, then
  rotate, then translate**. The local origin lands on `position`.
- `scale` is one factor per local axis, so it may be nonuniform:
  `kernels/waves.wgsl:34` squashes a figure to 35% of its height with
  `vec2f(1.0, 0.35)`; `kernels/impact.wgsl:65` uses `vec2f(0.13, 0.13 * mouthOpen)`.
- `toParent(t, p)` — the transform first, then the point. It returns the
  **child-local** point `p` in the **parent** space of `t`
  (`t.basis * p + t.position`). Clock's one call site maps the character's
  mouth centre, written in the character's own units, into the scene's space:
  `kernels/waves.wgsl:287`.
- Composition is ordered. Applying a parent after a child,
  `toParent(parent, toParent(child, p))`, is child-local → child's parent →
  grandparent; the other order is a different map whenever the two transforms
  disagree. Clock composes explicitly and in that order:
  `compose(squareT, toothLocal)` at `kernels/impact.wgsl:66`,
  `compose(bounceT, parent)` at `kernels/bounce_sq.wgsl:219`.

### Colour is linear, alpha is premultiplied

- `Surface.rgb` is **premultiplied**: it holds colour × alpha, not the plain
  colour. `Surface.alpha` is in [0, 1]. Clock's comment on the struct says so
  (`kernels/scene_lib.wgsl:186`), and its frame ends by writing the stored
  channels unchanged (`kernels/scenes.wgsl:428-430`).
- `rgb` is **linear** RGB. Clock describes its palette endpoints as "linear
  RGB" (`kernels/scenes.wgsl:149`, `README.md:89`) and never converts.
- `over(bg, fg)` — the **background first, the foreground second** — returns
  the foreground composited over the background. Per channel:
  `fg.rgb + bg.rgb * (1 - fg.alpha)`, and `fg.alpha + bg.alpha * (1 - fg.alpha)`.
  Both arguments and the result are premultiplied, so a result can be the
  `bg` of the next `over`; Clock folds a scene onto its frame that way
  (`kernels/scenes.wgsl:274`, `361-372`).
- To build a `Surface` from a straight (non-premultiplied) colour, multiply
  first: `Surface(color * alpha, alpha)`. Clock does the same for a sampled
  texture at `kernels/scene_lib.wgsl:241`, and wraps already-premultiplied
  texels directly (`kernels/scenes.wgsl:352`).

`over` converts nothing. A straight-alpha or sRGB-encoded `rgb` produces a
wrong result; convert before constructing the `Surface`.

## Derivative-based helpers and shader stages

This package contains none, by choice. The constraint applies to the Clock
helpers that are **not** here yet:

- Clock's `coverage(d)` calls `fwidth(d)` (`kernels/scene_lib.wgsl:210`), and
  `paint` and `clipSurface` call `coverage`. In WGSL a derivative built-in
  (`dpdx`, `dpdy`, `fwidth`, `fwidthFine`, `fwidthCoarse`) is defined by the
  difference between neighbouring fragments, so it is valid only where a
  fragment shader calls it, and is imprecise inside non-uniform control flow
  (after a branch that differs between adjacent fragments).
- **The pngine compiler enforces uniform control flow, not stage.** `pngine validate`
  refuses `fwidth` inside non-uniform control flow (`derivative function must only be
  called from uniform control flow`), but accepts a compute or vertex entry point that
  reaches `fwidth`. The device refuses the module or pipeline when it is created for
  that stage at run time (`built-in cannot be used by compute pipeline stage`), and the
  frame's remaining steps still run with an unexecuted pass.
- Therefore a fragment that uses `coverage`, `paint` or `clipSurface` is a
  **fragment-stage** fragment. It must not be imported by a compute or vertex
  root, and it cannot be unit-tested on the GPU from a compute pass.

## Names are global

WGSL has no namespaces: importing a fragment concatenates its declarations
into the shader module. A module that declares its own `over` or `Surface`
and also imports `@pngine/wgsl-std/surface` is refused as an ambiguous
reference. That is deliberate; a consumer drops its local copy, which is the
migration.

## What is not here

Kept in Clock, to be added when a migrated scene exercises it (the plan adds
transform composition, SDF2D distances and antialiased coverage
incrementally):

- `toLocal` (the inverse of `toParent`), `compose`, `transform2DAnchored`,
  `screenToWorld` / `worldToScreen`, and `identity2D`, which Clock declares
  and never calls.
- `sdCircle`, `sdBox`, `sdRoundBox`, `sdQuad` and the distance-field operators.
- `coverage`, `paint`, `clipSurface`, `maskSurface`, `multiplyOpacity`, and
  the constructors `clear`, `solid` and `surface`.
- Everything that is the piece rather than the library: the character, its
  expressions, motion, tiling and choreography.

## Provenance

| | |
| --- | --- |
| Source repository | `https://git.hugodaniel.com/hugo/inercia-2026` |
| Source file | `clock/kernels/scene_lib.wgsl` |
| Author | Hugo Daniel (`mail@hugodaniel.pt`), the author of all 17 commits that touch the file |
| Commit copied from | `de1d1330bc6c7f1cd59d22ca010a209af120eed6` (the file's last change is `30a54d32f181a0b6cfb65f9fc10aec2d48137f22`) |
| Source file digest | SHA-256 `c5c6a18ea536f24ca9699e6971bcb05460ae4c25a035dfa65d140be2ab0704b0`, 521 lines |
| Licence | CC0 1.0 Universal. The source repository's root `LICENSE` is the CC0 1.0 text, byte-identical to this repository's `LICENSE`; the file itself carries no licence header. CC0 is a public-domain dedication, so redistribution and modification are permitted without attribution. |

What was taken, by source line: `Transform2D` (15-18), `transform2D`
(27-42) and `toParent` (60-62) into `wgsl/affine2d.wgsl`; `Surface` (187-190)
and `over` (228-235) into `wgsl/surface.wgsl`.

Every deviation from the original text:

1. **Comments only.** Each file opens with a header, and each declaration
   carries a `///` doc comment written here. Clock's own comments on these
   declarations — "Child local -> parent space", "Always stores premultiplied
   RGB", "Foreground over background", "Both inputs and output use
   premultiplied alpha" — are restated in those doc comments. Doc comments ship
   in un-minified artifacts (~1.2 KB across both fragments) and are stripped by
   `pngine compile --minify`.
2. **No code change.** Every non-comment line is Clock's line, unchanged and
   in Clock's order. `tests/npm/wgsl-std.test.js` strips the comments from
   both files and compares them with a committed copy of the source file.
3. **One file became two.** The declarations keep their relative order within
   each file; the two files do not import each other.

The commit named above is the head of the checkout that was copied, not a
claim about what the remote holds.
