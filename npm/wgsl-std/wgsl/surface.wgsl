// @pngine/wgsl-std — surface
//
// Premultiplied colour-and-alpha compositing. Pure functions: no bindings,
// no derivative built-ins, valid in any shader stage.
// Copied from Clock's kernels/scene_lib.wgsl (Hugo Daniel, CC0 1.0); the
// package README records the source commit and every deviation.

/// A colour with alpha in [0, 1]. `rgb` is ALWAYS premultiplied (`color *
/// alpha`) and linear. From a straight colour: `Surface(color * a, a)`.
struct Surface {
  rgb: vec3f,
  alpha: f32,
};

/// over(bg, fg): the foreground `fg` composited over the background `bg`.
/// Arguments and result are premultiplied; a result may be the next `bg`.
fn over(bg: Surface, fg: Surface) -> Surface {
  let remaining = 1.0 - fg.alpha;

  return Surface(
    fg.rgb + bg.rgb * remaining,
    fg.alpha + bg.alpha * remaining
  );
}
