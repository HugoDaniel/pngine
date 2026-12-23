// The published TypeScript surface — one template string per .d.ts the
// bundler writes (dist/index.d.ts is viewer.d.ts). Kept out of bundle.cjs so
// tests/npm/types-surface.test.js can read the strings without running the
// bundler: it derives the other side of every check from the CODE (module
// exports, the dispatcher's methods, the instance's getters, the init files'
// documented options, the worker's reply keys), so a drift either way fails
// there rather than in a user's editor.
//
// Every block below is a TEMPLATE LITERAL, so a backtick inside a doc comment
// ends the string and the script dies with a SyntaxError somewhere further
// down. Escape it (\`map-read\`), the way the getStats doc already does.
const sharedTypes = `
/**
 * The shared base of the package's error family. Every identity below is an
 * \`instanceof PngineError\` (and therefore an \`instanceof Error\`). The base
 * owns \`name\`, \`code\` and \`source\`; a class whose runtime site never set one
 * of those keeps the value \`undefined\` rather than inventing a string.
 */
export class PngineError extends Error {
  readonly name: string;
  readonly code: string | undefined;
  readonly source: string | undefined;
  constructor(
    name: string,
    message: string,
    fields?: { code?: string; source?: string; cause?: unknown },
  );
}

/** The closed \`code\` of a draw-outbox refusal. */
export type PngineBackpressureErrorCode = "backpressure-full";

/** The two bound fields a backpressure refusal carries. */
export interface PngineBackpressureErrorFields {
  capacity: number;
  pending: number;
}

/**
 * A bounded draw outbox refused the message that did not fit. \`source\` is
 * always "backpressure".
 */
export class PngineBackpressureError extends PngineError {
  readonly name: "PngineBackpressureError";
  readonly code: PngineBackpressureErrorCode;
  readonly source: "backpressure";
  readonly capacity: number;
  readonly pending: number;
  constructor(message: string, fields: PngineBackpressureErrorFields);
}

/** The closed \`code\` of a rejected before-draw hook. */
export type PngineBeforeDrawErrorCode =
  | "before-draw-async"
  | "before-draw-invalid"
  | "before-draw-threw";

/**
 * A before-draw hook returned a Promise/thenable, returned a malformed patch,
 * or threw. \`source\` is always "before-draw".
 */
export class PngineBeforeDrawError extends PngineError {
  readonly name: "PngineBeforeDrawError";
  readonly code: PngineBeforeDrawErrorCode;
  readonly source: "before-draw";
  constructor(code: PngineBeforeDrawErrorCode, message: string, extra?: { cause?: unknown });
}

/**
 * A WebGPU validation/OOM/device-loss fault. \`source\` names the seam that
 * raised it; \`code\` is present only where that path has a stable refusal code.
 */
export class PngineGPUError extends PngineError {
  readonly name: "PngineGPUError";
  readonly code: string | undefined;
  readonly source: string;
  readonly requestId?: number;
  readonly operation?: string;
  constructor(
    message: string,
    fields: { source: string; code?: string; requestId?: number; operation?: string },
  );
}

/**
 * A failed INIT. \`source\` is always "init"; \`code\` carries the underlying
 * refusal when the raising operation had one (the set is open-ended: decoder,
 * loss and capability codes share the channel).
 */
export class PngineInitError extends PngineError {
  readonly name: "PngineInitError";
  readonly code: string | undefined;
  readonly source: "init";
  readonly operation?: string;
  constructor(message: string, fields?: { code?: string; operation?: string });
}

/** The closed \`code\` of a rejected awaited restart. */
export type PngineRestartErrorCode =
  | "restart-failed"
  | "restart-timeout"
  | "destroyed"
  | "worker-error";

/**
 * A rejected \`restartSettled\`. The old site set no \`source\`, so it stays
 * \`undefined\`.
 */
export class PngineRestartError extends PngineError {
  readonly name: "PngineRestartError";
  readonly code: PngineRestartErrorCode;
  readonly source: string | undefined;
  constructor(code: PngineRestartErrorCode, message: string);
}

/**
 * A WGSL compilation error, with the located fields the worker sends. The old
 * site set no \`code\` or \`source\`, so both stay \`undefined\`.
 */
export class PngineShaderError extends PngineError {
  readonly name: "PngineShaderError";
  readonly code: string | undefined;
  readonly source: string | undefined;
  readonly lineNum: number;
  readonly linePos: number;
  readonly context: string;
  constructor(message: string, fields: { lineNum: number; linePos: number; context: string });
}

/**
 * A refused or failed direct-readback request. \`source\` is always "readback";
 * a device loss takes the PngineGPUError path instead.
 */
export class PngineReadbackError extends PngineError {
  readonly name: "PngineReadbackError";
  readonly code: string;
  readonly source: "readback";
  readonly requestId?: number;
  readonly operation?: string;
  constructor(
    code: string,
    message: string,
    extra?: { cause?: unknown; requestId?: number; operation?: string },
  );
}

/**
 * The closed set of refusal distinctions a headless Node entry can name
 * (VGPU-03). A missing backend is its own code, never "unsupported media".
 */
export type PngineCapabilityErrorCode =
  | "headless-backend-unavailable"
  | "headless-adapter-unavailable"
  | "capability-unsupported"
  | "readback-unavailable";

/**
 * The fields new PngineCapabilityError(...) accepts. The runtime defaults
 * surface to "node", capability to "real-render", and requirement to null.
 */
export interface PngineCapabilityErrorFields {
  code: PngineCapabilityErrorCode;
  message: string;
  surface?: "node";
  operation: string;
  capability?: string;
  requirement?: string | null;
}

/**
 * A named host-capability refusal from a real-render Node entry point.
 *
 * dist/index.cjs and dist/index.mjs export this class, and the browser
 * viewer/dev bundles export it too, so a consumer can write
 * error instanceof PngineCapabilityError and narrow on code.
 */
export class PngineCapabilityError extends PngineError {
  readonly name: "PngineCapabilityError";
  readonly code: PngineCapabilityErrorCode;
  readonly source: string | undefined;
  readonly surface: "node";
  readonly operation: string;
  readonly capability: string;
  readonly requirement: string | null;
  constructor(fields: PngineCapabilityErrorFields);
}

/** Uniform value: number (f32), array (vecNf), nested array (matNxMf), or a same-kind typed array (block-bearing payloads). */
export type UniformValue = number | number[] | number[][] | ArrayBufferView;

/** The long form of one \`uniforms\` entry: its value plus a pooled member selector. */
export interface UniformEntry {
  value: UniformValue;
  /**
   * Which member of a qualified pooled destination: \`k\` for member k,
   * \`"active"\` for the member the coming frame reads at \`:ping-pong 0\`.
   * Absent → every member (the writeBuffer vocabulary). Only valid on a
   * qualified \`<buffer>:<path>\` name.
   */
  poolIndex?: number | "active";
}

/** Bytes for a buffer: any typed array or DataView (written as the window it covers), or a bare ArrayBuffer. */
export type BufferBytes = ArrayBufferView | ArrayBuffer;

/**
 * The pool size behind a qualified name's buffer; never when the name is bare
 * or the buffer is not in the generated \`Buffers\` map.
 */
type QualifiedPool<B, K extends string> = K extends \`\${infer Buffer}:\${string}\`
  ? Buffer extends keyof B
    ? B[Buffer] extends { pool: infer P extends number }
      ? P
      : never
    : never
  : never;

/**
 * The member indices a pooled destination accepts: 0..P-1. The generated
 * \`Buffers\` map carries the pool size as a literal, so a small pool gets a
 * literal union and an out-of-range selector is a compile error — the same
 * value the runtime refuses with \`pool-range\`. A non-literal size (the broad
 * default map) stays \`number\`, and so does a pool past 32 members: TypeScript
 * has no non-recursive numeric range type, and a deep recursion would cost
 * more than the safety it adds.
 */
type PoolMember<P extends number, M extends number[] = []> = number extends P
  ? number
  : M["length"] extends P
    ? M[number]
    : M["length"] extends 32
      ? number
      : PoolMember<P, [...M, M["length"]]>;

/**
 * A pooled selector belongs only to a qualified name of a pooled buffer
 * (pool > 1). A bare pooled spelling keeps base-member routing and refuses a
 * selector, and a non-pooled destination refuses one too; a pooled one takes
 * a member index inside its generated pool or \`"active"\`.
 */
type PoolSelector<B, K extends string> = [QualifiedPool<B, K>] extends [never]
  ? { poolIndex?: never }
  : [QualifiedPool<B, K>] extends [1]
    ? { poolIndex?: never }
    : { poolIndex?: PoolMember<QualifiedPool<B, K>> | "active" };

/** One long-form uniform entry, narrowed by its name's selector policy. */
type UniformEntryFor<B, K extends string, V> = V | ({ value: V } & PoolSelector<B, K>);

/**
 * An empty generated map is a rejecting bag, not the unconstrained \`{}\`.
 * \`{}\` and an absent map stay valid; an unknown fresh key does not.
 */
type UniformBag<U, B> = [keyof U] extends [never]
  ? Record<string, never>
  : { [K in keyof U]?: UniformEntryFor<B, K & string, U[K]> };

/** The same empty-map rule for the draw override's buffer bag. */
type BufferBag<B> = [keyof B] extends [never]
  ? Record<string, never>
  : { [K in keyof B]?: BufferBytes | BufferWrite };

/** The same empty-map rule for the draw override's texture bag. */
type TextureBag<T> = [keyof T] extends [never]
  ? Record<string, never>
  : { [K in keyof T]?: TextureBytes | TextureWrite };

/** The long form of one \`buffers\` entry. */
export interface BufferWrite {
  bytes: BufferBytes;
  /** Byte offset into the buffer; a multiple of 4. Default 0. */
  offset?: number;
  /**
   * Which member of a pooled (\`:pool N\`) buffer: \`k\` for member k, \`"active"\`
   * for the member the coming frame reads at \`:ping-pong 0\`. Absent → every
   * member (seeding a ping-pong state).
   */
  poolIndex?: number | "active";
}

/**
 * The byte-readback event delivered to \`onTextureReadback\` (plan 05,
 * "Readback contract").
 */
export interface TextureReadback {
  /** Public \`(texture :name …)\`, or null for an old/unnamed payload. */
  texture: string | null;
  /** Public \`(buffer :name …)\`, or null for an old/unnamed payload. */
  buffer: string | null;
  /** Destination layout offset. */
  offset: number;
  /** Copied window in bytes: row padding included, final-row padding excluded. */
  size: number;
  /** Owned copy; the caller may retain or mutate it. */
  bytes: Uint8Array;
  /** Stride the bytes use. */
  bytesPerRow: number;
  /** Rows per image the bytes use. */
  rowsPerImage: number;
  mipLevel: number;
  origin: [number, number, number];
  aspect: "all" | "depth-only" | "stencil-only";
  copySize: [number, number, number];
}

/** One named buffer, as getBuffers reports it. */
export interface BufferInfo {
  size: number;
  /** GPUBufferUsage bits, as authored in \`:usage\`. */
  usage: number;
  /** \`usage\` has copy-dst — what a queue write requires. */
  writable: boolean;
  /** Member count: 1, or N for \`:pool N\`. */
  pool: number;
  /** The frame's own queue ops write it every draw, so writeBuffer refuses it. */
  frameWritten: boolean;
}

/** Bytes for a texture: any typed array or DataView (written as the window it covers), or a bare ArrayBuffer. */
export type TextureBytes = ArrayBufferView | ArrayBuffer;

/** The long form of one \`textures\` entry. All \`writeTexture\` options except \`redraw\`. */
export interface TextureWrite {
  bytes: TextureBytes;
  /** Byte offset into \`bytes\`; unaligned allowed. Default 0. */
  offset?: number;
  /** Row stride in bytes. Absent stays absent at the WebGPU boundary (D26). */
  bytesPerRow?: number;
  /** Rows per image. Absent stays absent at the WebGPU boundary (D26). */
  rowsPerImage?: number;
  /** Copy origin [x, y, z]; 0-3 members, missing members are 0. */
  origin?: number[];
  /** Mip level. Default 0. */
  mipLevel?: number;
  /** Copy aspect. Default "all". */
  aspect?: "all" | "depth-only" | "stencil-only";
  /** [w], [w h] or [w h d]; default the remaining physical mip extent. */
  size?: number[];
  /**
   * Which member of a pooled (\`:pool N\`) texture: \`k\` for member k, \`"active"\`
   * for the member the coming frame reads. Absent → every member.
   */
  poolIndex?: number | "active";
}

/** One named texture, as getTextures reports it. No raw ids. */
export interface TextureInfo {
  /** Current resolved extent [width, height, depthOrArrayLayers]. */
  size: [number, number, number];
  dimension: "1d" | "2d" | "3d";
  /** GPUTextureFormat string; the preferred sentinel already resolved. */
  format: string;
  mipLevelCount: number;
  /** 2D size[2]; otherwise 1. */
  arrayDepth: number;
  /** GPUTextureUsage bits. */
  usage: number;
  sampleCount: number;
  sizeSource: "explicit" | "canvas" | "image-bitmap";
  /** Member count: 1, or N for \`:pool N\`. */
  pool: number;
  /** The frame's own queue ops write it after any host write. */
  frameWritten: boolean;
  /** At least one host write is currently permitted. */
  writable: boolean;
  /** Format/aspect legality alone, in wire tag order. */
  writableAspects: ("all" | "depth-only" | "stencil-only")[];
}

/** A reflected uniform's type, as WGSL spells it; "unknown" for one the compiler could not reflect (written best-effort as f32). */
export type UniformTypeName =
  | "f32" | "i32" | "u32"
  | "vec2f" | "vec3f" | "vec4f"
  | "mat3x3f" | "mat4x4f"
  | "vec2i" | "vec3i" | "vec4i"
  | "vec2u" | "vec3u" | "vec4u"
  | "unknown";

/** One reflected uniform field, as getUniforms reports it. */
export interface UniformField {
  type: UniformTypeName;
  /** Byte size — the whole array for an array field. */
  size: number;
  /**
   * The \`(buffer :name …)\` it lives in — what writeBuffer and getBuffers
   * speak. Null for a payload minted before the buffer-name block (3.0.1 and
   * earlier), which names nothing.
   */
  buffer: string | null;
  /** Byte offset within that buffer. */
  offset: number;
  /** Array length; 0 for a scalar/vector/matrix field. For an array, \`type\` is the element's. */
  elemCount: number;
  /**
   * True when the name is a control — a host-settable f32 the executor owns
   * (frame-program §6.1): setUniform writes it, the frame's own
   * control-inputs write carries it to the GPU, and no buffer backs it.
   * False for every reflected field, so all fields keep one key set.
   */
  control: boolean;
}

/**
 * One draw's overrides, narrowed by the instance's generated program types.
 * The defaults reproduce the pre-generic surface, so an untyped instance keeps
 * today's broad records.
 */
export interface DrawOptions<
  U = Record<string, UniformValue>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
> {
  time?: number;
  /**
   * The \`(frame :name …)\` this ONE draw renders, or null for the executor's
   * own choice. Absent, the draw carries the pin setFrame holds.
   */
  frame?: string | null;
  uniforms?: UniformBag<U, B>;
  /** Bytes for buffers by their \`(buffer :name …)\`, applied at the head of this frame. */
  buffers?: BufferBag<B>;
  /** Bytes for textures by their \`(texture :name …)\`, applied after buffers and before this frame's commands. */
  textures?: TextureBag<T>;
}

/** The argument object a synchronous before-draw hook receives. */
export interface BeforeDrawArgs {
  /** The reduced playback clock; the same value the draw message carries. */
  time: number;
  /** Forward advance in the playback clock since the previous driver draw; never negative. */
  deltaTime: number;
  /** Driver draws emitted before this one: the first is 0. */
  frameIndex: number;
}

/**
 * The host-state patch a before-draw hook may return. The three bags are the
 * same ones a draw carries, narrowed by the instance's generated program maps:
 * an unknown name, a wrong scalar/tuple/struct shape, or a texture name in the
 * buffer bag (and the reverse) is a type error.
 */
export interface BeforeDrawPatch<
  U = Record<string, UniformValue>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
> {
  uniforms?: UniformBag<U, B>;
  /** Bytes for buffers by their \`(buffer :name …)\`, applied at the head of this frame. */
  buffers?: BufferBag<B>;
  /** Bytes for textures by their \`(texture :name …)\`, applied after buffers. */
  textures?: TextureBag<T>;
}

/**
 * A synchronous before-draw hook. It runs once per intended draw and returns
 * the inputs that ride the same draw message as \`time\`; it may return nothing,
 * null, or a patch. The return type deliberately has no Promise arm: an async
 * hook is a type error at this boundary, and a JS caller that returns a
 * thenable is refused at runtime with the named \`before-draw-async\` error.
 */
export type BeforeDrawHook<
  U = Record<string, UniformValue>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
> = (args: BeforeDrawArgs) => BeforeDrawPatch<U, B, T> | void | null;

/*
 * Why the hook takes a type parameter at the call site.
 *
 * An arrow function passed to a generic call is a context-sensitive argument:
 * TypeScript checks its body while it is still inferring the call's type
 * arguments, so the arrow's return expression is not contextually typed by a
 * mapped type that depends on an unfixed parameter. BeforeDrawPatch<U, B, T>
 * is exactly that shape, so an inline dir: [1, 2, 3] would widen to number[]
 * and be refused after inference, while the same literal in draw(p, {
 * uniforms: ... }) (a plain object argument, checked after inference) is
 * contextually typed by the generated tuple. Passing the hook
 * itself as a constrained type parameter gives the arrow's return the
 * constraint as its contextual type, which restores tuple/struct inference.
 * Excess-key checking (normally the object literal's) is then restored by
 * BeforeDrawExactness below, so the fix accepts the same valid literals
 * without accepting a name the generated maps do not declare.
 */

/** The value an inferred hook type returns; never for a non-function. */
type BeforeDrawReturn<H> = H extends (...args: never[]) => infer R ? R : never;

/** Extra keys in one uniform value beyond its generated shape, or never. */
type UniformValueExtraKeys<A, E> = [A] extends [readonly unknown[]]
  ? never
  : [A] extends [ArrayBufferView | ArrayBuffer]
    ? never
    : A extends object
      ? [Exclude<keyof A, "value" | "poolIndex">] extends [never]
        ? "value" extends keyof A
          ? UniformValueExtraKeys<A["value"], E>
          : never
        : Exclude<keyof A, keyof E>
      : never;

/** Extra names in a uniforms bag, including extras inside a struct value. */
type UniformExtraKeys<X, U> = {
  -readonly [K in keyof X]-?: K extends keyof U ? UniformValueExtraKeys<X[K], U[K]> : K;
}[keyof X];

/** Every name a returned patch declares beyond the generated maps, or never. */
type BeforeDrawExtraKeys<R, U, B, T> = R extends void | null
  ? never
  : R extends object
    ? Exclude<keyof R, "uniforms" | "buffers" | "textures">
      | (R extends { uniforms?: infer X } ? UniformExtraKeys<NonNullable<X>, U> : never)
      | (R extends { buffers?: infer Y } ? Exclude<keyof NonNullable<Y>, keyof B> : never)
      | (R extends { textures?: infer Z } ? Exclude<keyof NonNullable<Z>, keyof T> : never)
    : never;

/**
 * The excess-key half of the hook's check: unknown when every name the hook's
 * return can declare is a key of the generated maps, and a required marker
 * member otherwise. The call site's inference supplies the concrete return.
 */
type BeforeDrawExactness<H, U, B, T> = [BeforeDrawExtraKeys<BeforeDrawReturn<H>, U, B, T>] extends [never]
  ? unknown
  : { readonly __beforeDrawPatchNamesOnlyGeneratedKeys: never };

/** \`play\`'s options, narrowed by the instance's generated program maps. */
export interface PlayOptions<
  U = Record<string, UniformValue>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
  H extends BeforeDrawHook<U, B, T> | null | undefined =
    | BeforeDrawHook<U, B, T>
    | null
    | undefined,
> {
  /** The clock length in seconds, or null for the unbounded clock. */
  loop?: number | null;
  /**
   * Target draw rate in frames per second, or null for no cap (draw every
   * display frame). Display frames before the next \`1/fps\` slot draw nothing
   * and run no hook. A non-null value must be a finite number greater than
   * zero; anything else is a TypeError before playback starts.
   */
  fps?: number | null;
  /**
   * The synchronous hook whose patch rides the draw its time describes, or
   * null to unregister the hook. Absent keeps the registration already on the
   * instance. The fourth parameter is inferred at the call site so the hook's
   * inline return is contextually typed; callers normally leave it at its
   * default.
   */
  beforeDraw?: H;
}

/**
 * The song a \`pNGa\` chunk (an audio WASM module) carries, as \`p.audio\`
 * reads it. Its transport is the instance's: play/pause/stop/seek move the
 * song and the clock together, so there is nothing to call here.
 */
export interface AudioInfo {
  /** Song length in seconds. */
  readonly duration: number;
  readonly playing: boolean;
  /** Seconds into the song, off the audio clock; compare with \`p.time\` for drift. */
  readonly currentTime: number;
}

/**
 * Type-only brands. \`PngineInstance<U, B, T>\` carries the generated program
 * contract in these optional symbol properties; nothing ever assigns them at
 * runtime, and a plain/default instance stays structurally identical.
 */
declare const pngineUniformBrand: unique symbol;
declare const pngineBufferBrand: unique symbol;
declare const pngineTextureBrand: unique symbol;

/**
 * A loaded payload. The three type parameters are the generated \`Uniforms\`,
 * \`Buffers\` and \`Textures\` maps (see \`pngine render --types\`). They default
 * to the broad pre-generic records, so existing untyped callers keep working.
 */
export interface PngineInstance<
  U = Record<string, UniformValue>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
> {
  readonly width: number;
  readonly height: number;
  /** How many \`(frame :name …)\` the payload defines. */
  readonly frameCount: number;
  readonly isPlaying: boolean;
  readonly time: number;
  /** The pin setFrame holds: a frame name, or null for the executor's own choice. */
  readonly currentFrame: string | null;
  /** The song, when the payload carries a \`pNGa\` chunk; null otherwise. */
  readonly audio: AudioInfo | null;
  /** Type-only: the document's generated uniform map. Never present at runtime. */
  readonly [pngineUniformBrand]?: U;
  /** Type-only: the document's generated buffer map. Never present at runtime. */
  readonly [pngineBufferBrand]?: B;
  /** Type-only: the document's generated texture map. Never present at runtime. */
  readonly [pngineTextureBrand]?: T;
}

/** The generated uniform map an instance carries (or the broad default). */
export type UniformsOf<P> = P extends PngineInstance<infer U, any, any>
  ? U
  : Record<string, UniformValue>;
/** The generated buffer map an instance carries (or the broad default). */
export type BuffersOf<P> = P extends PngineInstance<any, infer B, any>
  ? B
  : Record<string, BufferInfo>;
/** The generated texture map an instance carries (or the broad default). */
export type TexturesOf<P> = P extends PngineInstance<any, any, infer T>
  ? T
  : Record<string, TextureInfo>;

export function destroy(instance: PngineInstance): PngineInstance;
/**
 * Render one frame now. Every verb has the one contract: an argument of the
 * wrong kind is a TypeError before anything posts, a destroyed instance
 * returns it untouched, and the instance comes back for chaining.
 */
export function draw<P extends PngineInstance<any, any, any>>(
  instance: P,
  options?: DrawOptions<UniformsOf<P>, BuffersOf<P>, TexturesOf<P>>,
): P;

/** The pixels and canvas backing shape returned by \`captureFrame\`. */
export interface PngineCapture {
  /** Backing pixel width, echoed from the canvas that rendered the frame. */
  readonly width: number;
  /** Backing pixel height, echoed from the canvas that rendered the frame. */
  readonly height: number;
  /** The canvas context's GPUTextureFormat (e.g. "bgra8unorm" or "rgba8unorm"). */
  readonly format: string;
  /** The canvas context's alpha mode ("opaque" or "premultiplied"). */
  readonly alphaMode: string;
  /** Unpadded top-row-first pixels (\`width * height * 4\` bytes). Owned copy. */
  readonly data: Uint8Array;
}

/**
 * Draw one frame at a fixed time and read the canvas back: the pixels that
 * frame produced, with the canvas's backing size, format and alpha mode.
 *
 * Accepts the same overrides as \`draw\` (\`time\`, \`frame\`, \`uniforms\`,
 * \`buffers\`, \`textures\`), applied at the head of the frame inside the render
 * lock. The worker copies the canvas texture into a staging buffer in the same
 * task as the frame submit and resolves when that copy has been mapped and
 * copied out. Failure rejects with a \`PngineReadbackError\` (\`source:
 * "readback"\`) whose \`code\` is \`"capture-failed"\`, \`"capture-timeout"\`,
 * \`"destroyed"\` or \`"worker-error"\`.
 */
export function captureFrame<P extends PngineInstance<any, any, any>>(
  instance: P,
  options?: DrawOptions<UniformsOf<P>, BuffersOf<P>, TexturesOf<P>>,
): Promise<PngineCapture>;
/**
 * Start (or resume) the clock. \`loop\` is the clock length in seconds, or null
 * for the unbounded clock; absent, a length already set stays. A length that
 * is neither null nor a finite number greater than zero is a TypeError.
 *
 * \`fps\` is an optional target cadence; display frames before the next
 * \`1/fps\` slot draw nothing and run no hook. Absent keeps the rate already
 * registered; null removes the cap. A non-null rate that is not a finite
 * number greater than zero is a TypeError. The schedule is anchored to the
 * monotonic play start and accumulates fractional intervals, so a target that
 * is not a multiple of the display frame does not truncate.
 *
 * \`beforeDraw\` is a synchronous hook run once per intended draw, or null to
 * unregister it. Its returned uniforms/buffers/textures ride the same draw
 * message as the reduced time, and the patch's names and value shapes are
 * narrowed by the instance's generated program maps. Inline vector, matrix,
 * fixed-array and struct literals are contextually typed exactly as they are
 * in \`draw\`'s override. A Promise/thenable return is a type error here and the
 * named \`before-draw-async\` refusal at runtime.
 */
export function play<
  P extends PngineInstance<any, any, any>,
  H extends BeforeDrawHook<UniformsOf<P>, BuffersOf<P>, TexturesOf<P>> | null | undefined =
    | BeforeDrawHook<UniformsOf<P>, BuffersOf<P>, TexturesOf<P>>
    | null
    | undefined,
>(
  instance: P,
  options?: PlayOptions<UniformsOf<P>, BuffersOf<P>, TexturesOf<P>, H> &
    BeforeDrawExactness<H, UniformsOf<P>, BuffersOf<P>, TexturesOf<P>>,
): P;
export function pause(instance: PngineInstance): PngineInstance;
export function stop(instance: PngineInstance): PngineInstance;
export function seek(instance: PngineInstance, time: number): PngineInstance;
/**
 * Pin which \`(frame :name …)\` renders and draw it. The pin rides every later
 * draw (the play loop's included) until \`setFrame(p, null)\` releases it. A
 * name the payload does not define reaches onError as a PngineGPUError with
 * source "set-frame", naming the frames it does define; the draw still
 * renders. \`p.currentFrame\` reads the pin back.
 */
export function setFrame(instance: PngineInstance, frame: string | null): PngineInstance;
/**
 * Write a reflected uniform by name. A name the payload does not reflect
 * reaches onError as a PngineGPUError with source "set-uniform" (see
 * getUniforms); with \`{ redraw: false }\` the value rides the next draw from
 * anywhere instead of drawing now — the option writeBuffer spells the same
 * way. A qualified pooled name takes \`poolIndex\` in the same trailing options
 * (\`k\`, \`"active"\`, or omitted for every member); a bare name refuses one.
 * (A positional boolean here was a documented no-op through 3.0.1 and
 * is refused as a TypeError since.)
 */
export function setUniform<P extends PngineInstance<any, any, any>, K extends keyof UniformsOf<P> & string>(
  instance: P,
  name: K,
  value: UniformsOf<P>[K],
  options?: { redraw?: boolean } & PoolSelector<BuffersOf<P>, K>,
): P;
export function setUniforms<P extends PngineInstance<any, any, any>>(
  instance: P,
  uniforms?: UniformBag<UniformsOf<P>, BuffersOf<P>>,
  options?: { redraw?: boolean },
): P;
/** Every reflected uniform field by name (see UniformField). */
export function getUniforms<P extends PngineInstance<any, any, any>>(instance: P): Promise<Record<string, UniformField>>;
/**
 * Put bytes in a buffer by its \`(buffer :name …)\`. With \`redraw\` (the default)
 * this is one draw carrying the write; with \`redraw: false\` the write rides the
 * next draw from anywhere (the play loop's included) and is read when that
 * draw is posted. A write the runtime cannot honour — unknown name, a buffer
 * the frame itself writes, a bad pool member, no copy-dst, misaligned, out of
 * range — reaches onError as a PngineGPUError with source "write-buffer".
 */
export function writeBuffer<
  P extends PngineInstance<any, any, any>,
  K extends keyof BuffersOf<P> & string,
>(
  instance: P,
  name: K,
  bytes: BufferBytes,
  options?: { offset?: number; poolIndex?: number | "active"; redraw?: boolean },
): P;
/**
 * Put bytes in a texture by its \`(texture :name …)\`. With \`redraw\` (the
 * default) this is one draw carrying the write; with \`redraw: false\` the
 * write rides the next draw from anywhere and its view is read when that draw
 * is posted. No transfer list: the bytes stay the caller's. Only the view's
 * own window is read; a detached or resizable/growable source is a named
 * TypeError before anything posts. A write the runtime cannot honour —
 * unknown name, a texture the frame itself writes, a bad pool member, no
 * copy-dst, multisampled, 1D, a bad mip/origin/extent/stride/aspect, too
 * little data — reaches onError as a PngineGPUError with source
 * "write-texture".
 */
export function writeTexture<
  P extends PngineInstance<any, any, any>,
  K extends keyof TexturesOf<P> & string,
>(
  instance: P,
  name: K,
  bytes: TextureBytes,
  options?: {
    offset?: number;
    bytesPerRow?: number;
    rowsPerImage?: number;
    origin?: number[];
    mipLevel?: number;
    aspect?: "all" | "depth-only" | "stencil-only";
    size?: number[];
    poolIndex?: number | "active";
    redraw?: boolean;
  },
): P;
/** Every currently created named texture, by name — writable, and why not. */
export function getTextures(instance: PngineInstance): Promise<Record<string, TextureInfo>>;
/**
 * Set the pointer array every draw posts: an ArrayLike of exactly twelve
 * numbers (the pointer-inputs layout), or null to hand the lanes back to the
 * instance's live tracking array. Held by reference, and lanes 4, 5, 9 and 10
 * are drained in place after each draw, the lifecycle the tracking array
 * already had. The verb does not draw; a later call replaces the source, and a
 * wrong kind or a wrong length is a TypeError before anything changes.
 */
export function setPointer(
  instance: PngineInstance,
  lanes: ArrayLike<number> | null,
): PngineInstance;
/** The document's buffers by name — which are writable, and why not. */
export function getBuffers(instance: PngineInstance): Promise<Record<string, BufferInfo>>;
/**
 * Live GPU-resource counts for this instance — the instrument for a
 * long-running session. \`gpu.live\` counts the objects the runtime is holding
 * right now, by kind; \`gpu.executed\` is the command buffers run so far.
 *
 * Two properties worth asserting over a soak: \`gpu.live\` stays flat as
 * \`gpu.executed\` climbs, and \`wasmBytes\` never changes (the embedded executor
 * has no allocator, so growth there is itself a bug signal).
 */
export function getStats(instance: PngineInstance): Promise<{
  gpu: { live: Record<string, number>; total: number; cachedBindGroups: number; executed: number } | null;
  wasmBytes: number;
  frameCount: number;
  moduleLoaded: boolean;
  deviceLost: boolean;
}>;
/** Rebuild the GPU device and replay the current shader after a "device-lost" PngineGPUError. */
export function restart(instance: PngineInstance): PngineInstance;
/**
 * Restart, awaited: resolves with the instance once the worker's \`restart-done\`
 * echoing this call's request id says the rebuild ran — the same
 * destroy-and-rebuild \`restart\` fires and forgets, with the answer attached.
 *
 * \`ok: true\` means the worker released the old GPU stack, acquired a fresh
 * device and reloaded the bytecode; it is not a presentation claim. The reply
 * is correlated per call, so ridless acks (the legacy restart, the viewer's
 * self-recovery) never settle it. Failure rejects with a PngineRestartError
 * whose \`code\` names the case: "restart-failed" (skipped or threw —
 * \`message\` is the worker's reason), "restart-timeout" (the shared 2000 ms
 * post-to-ack round-trip budget, the worker's FIFO predecessors included),
 * "destroyed" (before or mid-request — a destroyed handle does not resolve
 * vacuously), or "worker-error". A post that throws rejects with that error.
 * In the Node stubs (\`index.cjs\`/\`index.mjs\`) this is the browser-only
 * refusal like every other verb: there is no worker to await in Node.
 */
export function restartSettled(instance: PngineInstance): Promise<PngineInstance>;

export function extractBytecode(data: ArrayBuffer | Uint8Array): Promise<Uint8Array>;
export function detectFormat(data: ArrayBuffer | Uint8Array): 'png' | 'zip' | 'pngb' | null;
export function isPng(data: ArrayBuffer | Uint8Array): boolean;
export function isZip(data: ArrayBuffer | Uint8Array): boolean;
export function isPngb(data: ArrayBuffer | Uint8Array): boolean;

/** One payload as \`payloadsOf\` yields it: the stored body plus its carrier. */
export interface PayloadEntry {
  kind: string;
  version: number;
  flags: number;
  /**
   * The STORED bytes: flag bit 0 marks raw DEFLATE, so inflating is the
   * consumer's job (\`DecompressionStream('deflate-raw')\` on the web side),
   * after any chain concatenation the walker already did.
   */
  body: Uint8Array;
  /** The carrying chunk: \`"pNGb"\`, \`"pNGx#2"\`, ... */
  carrier: string;
}

/** One listed skip: a chunk that carries no payload, listed so nothing a PNG carries is silently dropped. */
export interface PayloadSkip {
  skip: {
    kind: string;
    reason: string;
    /** The offending flags byte, present for reason "unreadable_flags". */
    flags?: number;
  };
  carrier: string;
}

/** Walk a PNG's payloads, legacy letters and pNGx envelopes alike, in file order. */
export function payloadsOf(bytes: Uint8Array): Generator<PayloadEntry | PayloadSkip>;
`;

const viewerTypes = `
export interface ViewerOptions {
  canvas: HTMLCanvasElement;
  debug?: boolean;
  dpr?: number;
  /**
   * Leave the canvas CSS size to the page and keep the backing store synced to
   * its rendered size (responsive). Off by default (fixed size); a DPR change
   * re-sharpens the backing store either way.
   */
  autoResize?: boolean;
  /**
   * REJECTED at runtime, and declared here deliberately. The viewer throws
   * Error("viewer pngine() does not support wasmUrl; use embedded executor
   * payloads"). A caller moving over from pngine/dev needs that message, not an
   * excess-property error from their bundler, so the rejection is part of this
   * interface rather than hidden from it.
   */
  wasmUrl?: string | URL;
  onError?: (error: Error) => void;
  /**
   * Receives the contents of every \`map-read\` buffer the frame copies into,
   * once per submit, as one number per 64-bit lane. The path was written for
   * timestamp and occlusion query results, which are 64-bit; a compute readback
   * has to write 64-bit lanes, \`vec2u(value, 0u)\`, to survive it.
   */
  onQueryResult?: (values: number[]) => void;
  /**
   * Receives the bytes of every \`copy-texture-to-buffer\` into a
   * MAP_READ|COPY_DST buffer, once per submit. \`bytes\` is an owned array of
   * exactly the copied window, row padding included (final-row padding
   * excluded); the metadata describes that padded layout.
   */
  onTextureReadback?: (readback: TextureReadback) => void;
}

export function pngine(
  // HTMLImageElement is in the union for the reason wasmUrl is in the options:
  // the viewer rejects it at runtime with a message naming pngine/dev, and that
  // message is more use to a caller than a compile error. A CSS-selector string
  // is rejected the same way and needs no arm of its own, being a string.
  source: ArrayBuffer | Uint8Array | Blob | string | HTMLImageElement,
  options: ViewerOptions
): Promise<PngineInstance>;

${sharedTypes}
`;

const devTypes = `
export interface DevOptions {
  canvas?: HTMLCanvasElement;
  debug?: boolean;
  dpr?: number;
  /**
   * Leave the canvas CSS size to the page and keep the backing store synced to
   * its rendered size (responsive). Off by default (fixed size); a DPR change
   * re-sharpens the backing store either way.
   */
  autoResize?: boolean;
  wasmUrl?: string | URL;
  onError?: (error: Error) => void;
  /**
   * Receives the contents of every \`map-read\` buffer the frame copies into,
   * once per submit, as one number per 64-bit lane. The path was written for
   * timestamp and occlusion query results, which are 64-bit; a compute readback
   * has to write 64-bit lanes, \`vec2u(value, 0u)\`, to survive it.
   */
  onQueryResult?: (values: number[]) => void;
  /**
   * Receives the bytes of every \`copy-texture-to-buffer\` into a
   * MAP_READ|COPY_DST buffer, once per submit. \`bytes\` is an owned array of
   * exactly the copied window, row padding included (final-row padding
   * excluded); the metadata describes that padded layout.
   */
  onTextureReadback?: (readback: TextureReadback) => void;
}

export function pngine(
  source: ArrayBuffer | Uint8Array | Blob | string | HTMLImageElement,
  options?: DevOptions
): Promise<PngineInstance>;
${sharedTypes}

export interface PayloadInfo {
  version: number;
  hasEmbeddedExecutor: boolean;
  hasAnimationTable: boolean;
  plugins: {
    core: boolean;
    render: boolean;
    compute: boolean;
    wasm: boolean;
    animation: boolean;
    texture: boolean;
  };
  executor: Uint8Array | null;
  bytecode: Uint8Array;
  payload: Uint8Array;
  offsets: {
    executor: number;
    executorLength: number;
    bytecode: number;
    bytecodeLength: number;
    stringTable: number;
    data: number;
    wgsl: number;
    uniform: number;
    animation: number;
  };
}

export interface ExecutorInstance {
  instance: WebAssembly.Instance;
  memory: WebAssembly.Memory;
  exports: WebAssembly.Exports;
  getBytecodePtr(): number;
  setBytecodeLen(len: number): void;
  getDataPtr(): number;
  setDataLen(len: number): void;
  init(): void;
  frame(time: number, width: number, height: number): void;
  getCommandPtr(): number;
  getCommandLen(): number;
}

export interface ExecutorCallbacks {
  log?: (ptr: number, len: number) => void;
  wasmInstantiate?: (id: number, ptr: number, len: number) => void;
  wasmCall?: (callId: number, modId: number, namePtr: number, nameLen: number, argsPtr: number, argsLen: number) => void;
  wasmGetResult?: (callId: number, outPtr: number, outLen: number) => number;
}

export function parsePayload(pngb: Uint8Array): PayloadInfo;
export function preflightPayload(
  parsed: PayloadInfo,
  executorExportsOrCaps?: ExecutorInstance | WebAssembly.Exports | { headCap?: number; dataCap?: number } | null,
  whole?: boolean,
): { headLen: number; dataLen: number; headCap: number; dataCap: number };
export function createExecutor(wasmBytes: Uint8Array, imports?: WebAssembly.Imports): Promise<ExecutorInstance>;
export function getExecutorImports(callbacks?: ExecutorCallbacks): WebAssembly.Imports;
export function getExecutorVariantName(plugins: PayloadInfo['plugins']): string;

/**
 * How much pass profiling collects. "summary": one report per submission with
 * its CPU totals and no rows — the collection-disabled baseline. "cpu": rows
 * without GPU timestamps. "gpu": rows, and a begin/end timestamp pair per pass
 * where the device can write one.
 */
export type PassProfileMode = "summary" | "cpu" | "gpu";

/** What a pass recorded, read off the command stream and the pass descriptor. */
export interface PassProfileWork {
  /** draw, drawIndexed, executeBundles and both indirect draws. */
  draws: number;
  /** Draws or dispatches whose count the GPU supplies. */
  indirect: number;
  dispatches: number;
  /** Colour attachments (render passes). */
  colors: number;
  depth: boolean;
  /** At least one colour attachment resolves. */
  resolve: boolean;
  /** Attachments whose loadOp is clear. */
  clears: number;
  /** Attachments whose storeOp is discard. */
  discards: number;
}

/**
 * One pass's GPU time. Zero is never the placeholder for an unmeasured pass:
 * "measured" carries numbers (a real zero reads \`begin === end !== 0\`), and
 * every other status carries nulls and a \`reason\`.
 */
export interface PassProfileGpu {
  /**
   * "unsupported": the device lacks \`timestamp-query\`, or the implementation
   * wrote no timestamp for this pass. "expired": the result could not be kept.
   * "device-lost": the device was lost. "not-requested": a skipped pass, an
   * authored \`timestampWrites\` the collector must not overwrite, or the
   * in-flight cap.
   */
  status: "measured" | "unsupported" | "expired" | "device-lost" | "not-requested";
  /** GPU timestamp in nanoseconds, or null. */
  begin: number | null;
  end: number | null;
  /** (end - begin) / 1e6, or null. */
  durationMs: number | null;
  reason: string | null;
}

/**
 * One pass of one submission. Identity is POSITIONAL — the 4.5 payload names
 * no pass — so \`passIndex\` is the pass's 0-based ordinal among the frame's
 * declared passes (Clock: \`prepare\` 0, \`drawHats\` 1, \`picture\` 2), stable
 * across submissions; it falls back to the pass's position among the
 * submission's passes when the stream did not match the frame program.
 */
export interface PassProfileRow {
  /** The dispatcher's 1-based count of command buffers executed; a load's init stream is 1 and its first frame 2. */
  sequence: number;
  /** The dispatcher's creation ordinal in its thread, from 1; a reload or device-loss recovery builds a new one. */
  generation: number;
  passIndex: number;
  /** Position among the submission's begin-pass commands; null for a skipped step. */
  streamIndex: number | null;
  kind: "render" | "compute";
  /** "skipped": a declared step that emitted no commands in this submission. */
  state: "selected" | "skipped";
  /** A \`:\`init\` step, reported on the frame that runs it and left out afterwards. */
  once: boolean;
  /** The pass's own encode span, begin-pass to end-pass; null for a skipped step. */
  cpuEncodeMs: number | null;
  /** The submission's \`queue.submit\` call (finish included); null when nothing was submitted or the step was skipped. */
  cpuSubmitMs: number | null;
  work: PassProfileWork | null;
  gpu: PassProfileGpu;
}

/** How the submission's passes were matched to the frame's declared steps. */
export interface PassProfileSteps {
  /**
   * "matched": every begin-pass command equals the frame program's prediction
   * for it in kind, colour attachments, draws and dispatches. "mismatch": the
   * stream opened something else, so rows are positional and nothing is called
   * skipped. "unavailable": the frame program could not be read.
   */
  status: "matched" | "mismatch" | "unavailable" | "not-a-frame";
  reason: string | null;
  /** How many passes the frame declares. */
  declared: number;
}

/**
 * How long the GPU waited before this submission, beyond the fastest
 * submission in a window — an ESTIMATE, and null when this submission did not
 * time its first pass. \`method\` states the arithmetic; the CPU and GPU clock
 * offset is not observable without a calibration the runtime does not perform.
 */
export interface PassProfileQueueDelay {
  status: "estimated" | "unavailable";
  ms: number | null;
  samples: number;
  method: string;
}

/**
 * One submission. Posted once, when every row in it is final: at once when no
 * row waits on the GPU, otherwise when its timestamp batch completes — so
 * reports of different sequences may arrive out of order, each naming its own.
 * Times are the worker's \`performance.now()\`; \`clockOrigin\` in the summary
 * is that clock's origin. \`frame.time\` is piece time — the join key for a
 * host's own timeline (score ticks); \`cpu.encodeStart\` and
 * \`cpu.submitEnd\` are when the work happened.
 */
export interface PassProfileReport {
  schema: 1;
  type: "submission";
  sequence: number;
  generation: number;
  /**
   * The \`(frame …)\` by define order, the executor's frame counter and the
   * frame's time argument (the piece time a host seeks to); null for a stream
   * that is not a frame (a load's init stream).
   */
  frame: { index: number; counter: number; time: number | null } | null;
  /** Null in "summary" mode. */
  steps: PassProfileSteps | null;
  /** Submission totals; time awaiting an async command is not encode time. */
  cpu: {
    encodeMs: number;
    submitMs: number | null;
    encodeStart: number;
    submitEnd: number | null;
    submits: number;
    commands: number;
  };
  /** Null in "summary" mode. */
  rows: PassProfileRow[] | null;
  queueDelay: PassProfileQueueDelay | null;
  /** How long after the submit this report was posted; 0 for an immediate one. */
  delayMs: number | null;
}

/** The collector's state, as \`getPassProfile\` resolves it. */
export interface PassProfileSummary {
  mode: PassProfileMode;
  /** Whether begin/end timestamps are being collected. */
  timestamps: boolean;
  timestampReason: string | null;
  generation: number;
  /** Query sets and buffer pairs held right now. */
  retained: number;
  /** Batches submitted and not yet complete. */
  inFlight: number;
  maxInFlight: number;
  passesPerBatch: number;
  expiryMs: number;
  /** Submissions and rows reported so far; \`measured\`, \`expired\` and \`deviceLost\` count rows by their \`gpu.status\`; \`sinkErrors\` counts \`onReport\` calls that threw. */
  counts: {
    submissions: number;
    rows: number;
    measured: number;
    expired: number;
    deviceLost: number;
    sinkErrors: number;
  };
  deviceLost: boolean;
  disposed: boolean;
  /** \`performance.timeOrigin\` of the clock the rows use. */
  clockOrigin: number;
}

/** \`setPassProfile\`'s settings. \`onReport\` stays on the main thread; only the numbers cross to the worker. */
export interface PassProfileOptions {
  mode?: PassProfileMode;
  /** The cap on retained query sets and in-flight batches. Default 4. */
  maxInFlight?: number;
  /** Begin/end pairs one query set holds. Default 16. */
  passesPerBatch?: number;
  /** A submitted timestamp batch not complete after this many ms is "expired". Default 1000. */
  expiryMs?: number;
  /** Samples the queue-delay minimum is taken over. Default 64. */
  queueDelayWindow?: number;
  /** Receives one report per submission, from the worker. */
  onReport?: (report: PassProfileReport) => void;
}

/**
 * Opt in to pass profiling, or out again with \`null\`. Nothing is collected
 * until a host calls this. Diagnostic only: the runtime never routes a result
 * into a control or a quality decision. Returns the instance; on a destroyed
 * instance it returns the instance and posts nothing. A non-object, non-null
 * argument is a TypeError before anything posts.
 */
export function setPassProfile(instance: PngineInstance, options: PassProfileOptions | null): PngineInstance;
/**
 * The collector's state, or null when none is collecting, the instance is
 * destroyed, or the worker did not answer within its request budget.
 */
export function getPassProfile(instance: PngineInstance): Promise<PassProfileSummary | null>;
`;

const coreTypes = `
/** Uniform value: number, flat array, nested array, or a same-kind typed array (the main API's UniformValue). */
export type UniformValue = number | number[] | number[][] | ArrayBufferView;

/** The long form of one \`uniforms\` entry: value plus a pooled member selector. */
export interface UniformEntry {
  value: UniformValue;
  /** k, "active", or absent for every member (a qualified pooled name only). */
  poolIndex?: number | "active";
}

export interface UniformInfo {
  bufferId: number;
  offset: number;
  size: number;
  type: number;
  /** Fixed array element count (type is then the ELEMENT's tag); 0 = not an array. */
  elemCount: number;
  /**
   * True on a control entry — parseUniformTable puts the declared controls in
   * the same map (frame-program §6.1): setUniform routes it to the executor's
   * control table (install the view with setControlTable), not a GPU buffer.
   */
  control?: boolean;
  /** A control's 1-based slot in the executor's table; slot 0 is \`time\`. */
  slot?: number;
}

/** The pool size behind a qualified name's buffer; never for a bare/unknown name. */
type QualifiedPool<B, K extends string> = K extends \`\${infer Buffer}:\${string}\`
  ? Buffer extends keyof B
    ? B[Buffer] extends { pool: infer P extends number }
      ? P
      : never
    : never
  : never;

/** The valid member indices 0..P-1; \`number\` for a non-literal or a pool past 32. */
type PoolMember<P extends number, M extends number[] = []> = number extends P
  ? number
  : M["length"] extends P
    ? M[number]
    : M["length"] extends 32
      ? number
      : PoolMember<P, [...M, M["length"]]>;

/** A selector is accepted only on a qualified name of a pooled buffer (pool > 1), inside its member range. */
type PoolSelector<B, K extends string> = [QualifiedPool<B, K>] extends [never]
  ? { poolIndex?: never }
  : [QualifiedPool<B, K>] extends [1]
    ? { poolIndex?: never }
    : { poolIndex?: PoolMember<QualifiedPool<B, K>> | "active" };

/** A positional selector has the same policy as the shared options object. */
type PositionalSelector<B, K extends string> = PoolSelector<B, K> extends { poolIndex?: infer S } ? S : never;

/** One long-form uniform entry, narrowed by its name's selector policy. */
type UniformEntryFor<B, K extends string, V> = V | ({ value: V } & PoolSelector<B, K>);

/** An empty generated map is a rejecting bag, not the unconstrained \`{}\`. */
type UniformBag<U, B> = [keyof U] extends [never]
  ? Record<string, never>
  : { [K in keyof U]?: UniformEntryFor<B, K & string, U[K]> };

/** The same empty-map rule for the core buffer bag. */
type BufferWriteBag<B> = [keyof B] extends [never]
  ? Record<string, never>
  : {
      [K in keyof B]?: ArrayBufferView | ArrayBuffer | {
        bytes: ArrayBufferView | ArrayBuffer;
        offset?: number;
        poolIndex?: number | "active";
      };
    };

/** The same empty-map rule for the core texture bag. */
type TextureWriteBag<T> = [keyof T] extends [never]
  ? Record<string, never>
  : {
      [K in keyof T]?: ArrayBufferView | ArrayBuffer | {
        bytes: ArrayBufferView | ArrayBuffer;
        offset?: number;
        bytesPerRow?: number;
        rowsPerImage?: number;
        origin?: number[];
        mipLevel?: number;
        aspect?: "all" | "depth-only" | "stencil-only";
        size?: number[];
        poolIndex?: number | "active";
      };
    };

/** One \`(buffer :name …)\` from the payload's buffer-name block. */
export interface BufferName {
  /** Dispatcher id of the pool's first member. */
  id: number;
  /** Member count: 1, or N for \`:pool N\`. */
  pool: number;
  /** The frame's own queue ops write it every draw. */
  frameWritten: boolean;
}

/** One entry of the payload's texture-name block (header flag bit 7). */
export interface TextureName {
  /** Dispatcher id of the pool's first member. */
  id: number;
  /** Member count: 1, or N for \`:pool N\`. */
  pool: number;
  /** The frame's own queue ops write it every draw. */
  frameWritten: boolean;
}

/** One named texture, as getTextures reports it. No raw ids. */
export interface TextureInfo {
  size: [number, number, number];
  dimension: "1d" | "2d" | "3d";
  format: string;
  mipLevelCount: number;
  /** 2D size[2]; otherwise 1. */
  arrayDepth: number;
  /** GPUTextureUsage bits. */
  usage: number;
  sampleCount: number;
  sizeSource: "explicit" | "canvas" | "image-bitmap";
  pool: number;
  frameWritten: boolean;
  /** At least one host write is currently permitted. */
  writable: boolean;
  writableAspects: ("all" | "depth-only" | "stencil-only")[];
}

export interface UniformTableResult {
  uniforms: Map<string, UniformInfo>;
  strings: string[];
  /** Empty for a payload minted before the block (header flag bit 4 clear). */
  buffers: Map<string, BufferName>;
  /** Empty for a payload minted before the block (header flag bit 7 clear). */
  textures: Map<string, TextureName>;
  /** The identity block's parser context, or null for a pre-identity payload. */
  identity: { start: number; end: number } | null;
  /**
   * The general layout block's parser context, or null for a pre-layout
   * payload. Pass it to createUniformLayouts() and install the result with
   * setUniformLayouts().
   */
  layout: {
    start: number;
    end: number;
    hasIdentity: boolean;
    bindings: { bufferId: number; group: number; binding: number }[];
  } | null;
  /** Bare field names the legacy table held more than once (last record wins). */
  duplicates: Set<string>;
}

/** One named buffer, as getBuffers reports it. */
export interface BufferInfo {
  size: number;
  usage: number;
  writable: boolean;
  pool: number;
  frameWritten: boolean;
}

export interface CoreDispatcher<
  U = Record<string, number | number[] | number[][] | ArrayBufferView>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
> {
  setMemory(memory: WebAssembly.Memory): void;
  execute(ptr: number): Promise<void> | void;
  /**
   * Refusals (an unreflected name, a buffer the stream never created) reach
   * setOnError with source "set-uniform". A qualified pooled name takes
   * \`poolIndex\`; \`"active"\` needs the coming frame's \`frameCounter\`.
   * The defaults are the pre-generic record; annotate the dispatcher with the
   * generated maps for checked names and values.
   */
  setUniform<K extends keyof U & string>(
    name: K,
    value: U[K],
    poolIndex?: PositionalSelector<B, K>,
    frameCounter?: number,
  ): boolean;
  setUniforms(
    uniforms: UniformBag<U, B>,
    frameCounter?: number,
  ): number;
  setUniformTable(table: Map<string, UniformInfo>, duplicates?: Set<string>): void;
  /**
   * Install parseUniformIdentities(bytecode, parsed.identity, parsed.strings),
   * so qualified and unique bare names resolve from the canonical map. Without
   * it every name keeps the legacy last-parsed routing.
   */
  setUniformIdentities(identity: object | null): void;
  /**
   * Install the general layout block:
   * \`createUniformLayouts(bytecode, parseUniformTable(bytecode).layout)\`.
   * When present every non-control write packs through the block's type node;
   * null/absent keeps the legacy converter for a pre-block payload.
   */
  setUniformLayouts(layouts: object | null): void;
  /**
   * Install the executor's control table: the Float32Array a host builds over
   * \`getControlPtr()\` (65 slots — \`time\` at 0, controls at 1..64), or null when
   * the executor predates the export. setUniform writes controls through it.
   */
  setControlTable(view: Float32Array | null): void;
  /** Install parseUniformTable(bytecode).buffers, after the init stream ran. */
  setBufferNames(names: Map<string, BufferName> | Record<string, BufferName>): void;
  /**
   * Host bytes into buffers by name. Refusals reach setOnError with source
   * "write-buffer". \`frameCounter\` is the coming frame's counter
   * (\`getFrameCounter()\`, read before \`frame()\`), needed for \`poolIndex: "active"\`.
   * Returns the number of queue writes made.
   */
  writeBuffers(
    buffers: BufferWriteBag<B>,
    frameCounter?: number,
  ): number;
  getBuffers(): Record<string, BufferInfo>;
  /** Install parseUniformTable(bytecode).textures, after the init stream ran. */
  setTextureNames(names: Map<string, TextureName> | Record<string, TextureName>): void;
  /**
   * Host bytes into textures by name. Refusals reach setOnError with source
   * "write-texture". \`frameCounter\` is the coming frame's counter
   * (\`getFrameCounter()\`, read before \`frame()\`), needed for \`poolIndex: "active"\`.
   * Returns the number of queue writes made.
   */
  writeTextures(
    textures: TextureWriteBag<T>,
    frameCounter?: number,
  ): number;
  getTextures(): Record<string, TextureInfo>;
  /** Hear command-stream faults, refused host writes included: \`{ message, source }\`. */
  setOnError(fn: ((err: { message: string; source: string }) => void) | null): void;
  destroy(): void;
  setDebug(v: boolean): void;
  /**
   * The four runtime values the builtin uniform writes read (\`pngine-inputs\`,
   * \`pngine-frame-inputs\`, \`pointer-inputs\`): time, the frame counter the
   * executor reports before each \`frame()\` (\`getFrameCounter()\`), the
   * 12-float pointer block, and the canvas size. A core-tier host drives all
   * four itself.
   */
  setTime(t: number): void;
  setFrameCounter(n: number): void;
  setPointer(s: ArrayLike<number>): void;
  setCanvasSize(w: number, h: number): void;
  _dispatcher: unknown;
}

export function createCommandDispatcher(device: GPUDevice, ctx: GPUCanvasContext): unknown;
export function parseUniformTable(bytecode: Uint8Array): UniformTableResult;
/** Parse the general layout block's context; install it with setUniformLayouts. */
export function createUniformLayouts(bytecode: Uint8Array, context: UniformTableResult["layout"]): object | null;
export function createCoreDispatcher<
  U = Record<string, number | number[] | number[][] | ArrayBufferView>,
  B = Record<string, BufferInfo>,
  T = Record<string, TextureInfo>,
>(device: GPUDevice, ctx: GPUCanvasContext): CoreDispatcher<U, B, T>;
export function getDevice(adapter?: GPUAdapter): Promise<GPUDevice>;
/** The authored \`(canvas :alpha-mode …)\` of a payload (header flag), for configureCanvas. */
export function canvasAlphaMode(bytecode: Uint8Array): "opaque" | "premultiplied";
export function configureCanvas(canvas: HTMLCanvasElement, device: GPUDevice, alphaMode?: "opaque" | "premultiplied"): GPUCanvasContext;
`;

const executorTypes = `
export interface PayloadInfo {
  version: number;
  hasEmbeddedExecutor: boolean;
  hasAnimationTable: boolean;
  plugins: {
    core: boolean;
    render: boolean;
    compute: boolean;
    wasm: boolean;
    animation: boolean;
    texture: boolean;
  };
  executor: Uint8Array | null;
  bytecode: Uint8Array;
  payload: Uint8Array;
  offsets: {
    executor: number;
    executorLength: number;
    bytecode: number;
    bytecodeLength: number;
    stringTable: number;
    data: number;
    wgsl: number;
    uniform: number;
    animation: number;
  };
}

export interface ExecutorInstance {
  instance: WebAssembly.Instance;
  memory: WebAssembly.Memory;
  exports: WebAssembly.Exports;
  getBytecodePtr(): number;
  setBytecodeLen(len: number): void;
  getDataPtr(): number;
  setDataLen(len: number): void;
  init(): void;
  frame(time: number, width: number, height: number): void;
  getCommandPtr(): number;
  getCommandLen(): number;
}

export interface ExecutorCallbacks {
  log?: (ptr: number, len: number) => void;
  wasmInstantiate?: (id: number, ptr: number, len: number) => void;
  wasmCall?: (callId: number, modId: number, namePtr: number, nameLen: number, argsPtr: number, argsLen: number) => void;
  wasmGetResult?: (callId: number, outPtr: number, outLen: number) => number;
}

export function parsePayload(pngb: Uint8Array): PayloadInfo;
export function preflightPayload(
  parsed: PayloadInfo,
  executorExportsOrCaps?: ExecutorInstance | WebAssembly.Exports | { headCap?: number; dataCap?: number } | null,
  whole?: boolean,
): { headLen: number; dataLen: number; headCap: number; dataCap: number };
export function createExecutor(wasmBytes: Uint8Array, imports?: WebAssembly.Imports): Promise<ExecutorInstance>;
export function getExecutorImports(callbacks?: ExecutorCallbacks): WebAssembly.Imports;
export function getExecutorVariantName(plugins: PayloadInfo['plugins']): string;
`;

const miniTypes = `
export interface MiniOptions {
  autoplay?: boolean;
  /**
   * Runtime faults after the promise resolves (an undecodable opcode mid-frame,
   * a WebGPU validation error, device loss). Setup failures reject instead.
   * Without a handler they are console.error'd.
   */
  onError?: (error: Error) => void;
}

export interface MiniInstance {
  play(): void;
  pause(): void;
  stop(): void;
  destroy(): void;
  readonly time: number;
  readonly isPlaying: boolean;
}

export function miniPngine(
  canvas: HTMLCanvasElement,
  source: string | ArrayBuffer | Uint8Array,
  opts?: MiniOptions
): Promise<MiniInstance>;
`;

module.exports = { indexTypes: viewerTypes, viewerTypes, devTypes, coreTypes, executorTypes, miniTypes };
