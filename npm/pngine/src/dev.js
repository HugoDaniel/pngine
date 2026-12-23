// PNGine Dev API (full-feature profile)

export { pngine, destroy } from "./init.js";
export { draw, captureFrame, play, pause, stop, seek, setFrame, setUniform, setUniforms, getUniforms, writeBuffer, setPointer, getBuffers, writeTexture, getTextures, getStats, restart, restartSettled } from "./anim.js";
export {
  PngineError,
  PngineCapabilityError,
  PngineReadbackError,
  PngineBackpressureError,
  PngineBeforeDrawError,
  PngineGPUError,
  PngineInitError,
  PngineRestartError,
  PngineShaderError,
} from "./errors.js";
export { extractBytecode, detectFormat, isPng, isZip, isPngb } from "./extract.js";
export { parsePayload, preflightPayload, createExecutor, getExecutorImports, getExecutorVariantName } from "./loader.js";
// The payload walker (02.C2): re-exported here so the types gate pins its
// declaration in the published d.ts.
export { payloadsOf } from "./payloads.js";
// Opt-in pass profiling (Clock plan §4; VGPU-18's diagnostic profiling). Dev
// only: the viewer bundle carries neither the verbs nor the collector.
export { setPassProfile, getPassProfile } from "./pass-profile-host.js";
