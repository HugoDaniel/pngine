// @pngine/wgsl-std — affine2d
//
// A 2D affine transform, its constructor, and point application. Pure
// functions: no bindings, no derivative built-ins, valid in any shader stage.
// Copied from Clock's kernels/scene_lib.wgsl (Hugo Daniel, CC0 1.0); the
// package README records the source commit and every deviation.

/// A 2D affine transform: `toParent(t, p)` is `t.basis * p + t.position`.
/// `basis` is column-major; `position` is where the local origin lands.
struct Transform2D {
  basis: mat2x2f,
  position: vec2f,
};

/// transform2D(position, angle, scale): scale along the local axes, then
/// rotate by `angle` (RADIANS; positive turns +x toward +y), then translate.
/// Identity: `transform2D(vec2f(0.0), 0.0, vec2f(1.0))`.
fn transform2D(
  position: vec2f,
  angle: f32,
  scale: vec2f
) -> Transform2D {
  let c = cos(angle);
  let s = sin(angle);

  return Transform2D(
    mat2x2f(
      vec2f(c, s) * scale.x,
      vec2f(-s, c) * scale.y
    ),
    position
  );
}

/// toParent(t, p): the child-local point `p` in the parent space of `t`.
fn toParent(t: Transform2D, p: vec2f) -> vec2f {
  return t.basis * p + t.position;
}
