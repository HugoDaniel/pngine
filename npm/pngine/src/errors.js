// The public error family: one base class and every identity the runtime
// raises. Before this module, two identities were classes (the Node stub's
// PngineCapabilityError and readback's PngineReadbackError) and six were a
// plain Error with `err.name` assigned, so a consumer could import and narrow
// only half the family. Constructing all of them here keeps the six existing
// string assertions true (name/code/source and every extra field are
// unchanged) while making every identity importable and `instanceof`-checkable.
//
// BUNDLE CONTRACT: this module is TEXTUALLY concatenated into the viewer/dev
// bundles (bundle.cjs), so it must stay functions/classes-only and import
// nothing. The Node stubs inline it too, which is why the Node entry exports
// the same classes without a second hand-written copy.
//
// The base always owns `name`, `code` and `source`; a class whose existing
// site did not set one keeps the value `undefined` rather than inventing a
// string. Consumers can therefore read all three fields on every identity.

export class PngineError extends Error {
  /** @type {string | undefined} */
  code;
  /** @type {string | undefined} */
  source;

  /**
   * @param {string} name
   * @param {string} message
   * @param {{code?: string, source?: string, cause?: unknown}} [fields]
   */
  constructor(name, message, fields = {}) {
    super(message, fields.cause === undefined ? undefined : { cause: fields.cause });
    this.name = name;
    this.code = fields.code;
    this.source = fields.source;
  }
}

/** @typedef {"backpressure-full"} PngineBackpressureErrorCode */

/**
 * A bounded draw outbox refuses the message that does not fit. The stable
 * halves and the two bound fields are what the existing site writes today.
 */
export class PngineBackpressureError extends PngineError {
  /** @type {number} */
  capacity;
  /** @type {number} */
  pending;

  /**
   * @param {string} message
   * @param {{capacity: number, pending: number}} fields
   */
  constructor(message, fields) {
    super("PngineBackpressureError", message, { code: "backpressure-full", source: "backpressure" });
    this.capacity = fields.capacity;
    this.pending = fields.pending;
  }
}

/** @typedef {"before-draw-async"|"before-draw-invalid"|"before-draw-threw"} PngineBeforeDrawErrorCode */

/**
 * A before-draw hook that returned a Promise/thenable, a malformed patch, or
 * threw. The optional `cause` is the thrown hook value, set only for
 * `before-draw-threw` exactly as the old assignment site did.
 */
export class PngineBeforeDrawError extends PngineError {
  /**
   * @param {PngineBeforeDrawErrorCode} code
   * @param {string} message
   * @param {{cause?: unknown}} [extra]
   */
  constructor(code, message, extra = {}) {
    super("PngineBeforeDrawError", message, { code, source: "before-draw", cause: extra.cause });
  }
}

/**
 * @typedef {{source: string, code?: string, requestId?: number, operation?: string}} PngineGPUErrorFields
 */

/**
 * A WebGPU validation/OOM/device-loss fault. `source` names the seam that
 * raised it ("validation", "set-uniform", "device-lost", …); `code` is present
 * only where the raising path has a stable refusal code (direct readback's
 * device-loss marker is the current one).
 */
export class PngineGPUError extends PngineError {
  /** @type {number | undefined} */
  requestId;
  /** @type {string | undefined} */
  operation;

  /**
   * @param {string} message
   * @param {PngineGPUErrorFields} fields
   */
  constructor(message, fields) {
    super("PngineGPUError", message, { code: fields.code, source: fields.source });
    this.requestId = fields.requestId;
    this.operation = fields.operation;
  }
}

/** @typedef {{code?: string, operation?: string}} PngineInitErrorFields */

/**
 * A failed INIT. `source` is always "init"; `code` carries the underlying
 * refusal when the raising operation had one, and `operation` names that
 * operation when it is known.
 */
export class PngineInitError extends PngineError {
  /** @type {string | undefined} */
  operation;

  /**
   * @param {string} message
   * @param {PngineInitErrorFields} [fields]
   */
  constructor(message, fields = {}) {
    super("PngineInitError", message, { code: fields.code, source: "init" });
    this.operation = fields.operation;
  }
}

/** @typedef {"restart-failed"|"restart-timeout"|"destroyed"|"worker-error"} PngineRestartErrorCode */

/**
 * A rejected awaited restart. The closed `code` is the whole contract; the
 * old site never set a source, so `source` stays undefined rather than
 * inventing one.
 */
export class PngineRestartError extends PngineError {
  /**
   * @param {PngineRestartErrorCode} code
   * @param {string} message
   */
  constructor(code, message) {
    super("PngineRestartError", message, { code });
  }
}

/** @typedef {{lineNum: number, linePos: number, context: string}} PngineShaderErrorFields */

/**
 * A WGSL compilation error with the located fields the worker already sends.
 * The old site set no code or source, so both stay undefined here.
 */
export class PngineShaderError extends PngineError {
  /** @type {number} */
  lineNum;
  /** @type {number} */
  linePos;
  /** @type {string} */
  context;

  /**
   * @param {string} message
   * @param {PngineShaderErrorFields} fields
   */
  constructor(message, fields) {
    super("PngineShaderError", message);
    this.lineNum = fields.lineNum;
    this.linePos = fields.linePos;
    this.context = fields.context;
  }
}

/** @typedef {{cause?: unknown, requestId?: number, operation?: string}} PngineReadbackErrorExtra */

/**
 * A refused or failed direct-readback request. The constructor and fields are
 * unchanged from the class that used to live in readback.js; `source` is
 * always "readback" and a device loss deliberately takes the PngineGPUError
 * path instead.
 */
export class PngineReadbackError extends PngineError {
  /** @type {number | undefined} */
  requestId;
  /** @type {string | undefined} */
  operation;

  /**
   * @param {string} code
   * @param {string} message
   * @param {PngineReadbackErrorExtra} [extra]
   */
  constructor(code, message, extra = {}) {
    super("PngineReadbackError", message, { code, source: "readback", cause: extra.cause });
    this.requestId = extra.requestId;
    this.operation = extra.operation;
  }
}

/** @typedef {"headless-backend-unavailable"|"headless-adapter-unavailable"|"capability-unsupported"|"readback-unavailable"} PngineCapabilityErrorCode */
/** @typedef {{code: PngineCapabilityErrorCode, message: string, surface?: "node", operation: string, capability?: string, requirement?: string | null}} PngineCapabilityErrorFields */

/**
 * A named host-capability refusal from a real-render Node entry point. The
 * constructor accepts the same fields object as before; `surface`,
 * `capability` and `requirement` keep their defaults.
 */
export class PngineCapabilityError extends PngineError {
  /** @type {"node"} */
  surface;
  /** @type {string} */
  operation;
  /** @type {string} */
  capability;
  /** @type {string | null} */
  requirement;

  /**
   * @param {PngineCapabilityErrorFields} fields
   */
  constructor(fields) {
    super("PngineCapabilityError", fields.message);
    this.code = fields.code;
    this.surface = fields.surface ?? "node";
    this.operation = fields.operation;
    this.capability = fields.capability ?? "real-render";
    this.requirement = fields.requirement ?? null;
  }
}
