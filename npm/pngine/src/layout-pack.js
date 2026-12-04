/**
 * VGPU-06 Task 2 — the pure JS packer for the host-shareable layout model.
 *
 * `packValue(layout, value)` turns one layout node's value into the exact
 * little-endian bytes WebGPU expects at that node's offset. It is pure: no GPU
 * call, no IO, no mutable state, no wire dependency. The runtime reaches the
 * same writer through `packValidated`, which trusts a layout the wire decoder
 * has already validated once; `packValue` is the public entry for any
 * caller-built layout and still validates in full.
 *
 * ## Result shape
 *
 * Matches the resolver's style:
 *
 *   { ok: true, bytes: Uint8Array }        exactly `layout.size` bytes
 *   { ok: false, code, message }           why nothing was written
 *
 * A leaf packed alone returns exactly its natural value bytes (a vec3f is 12
 * bytes, not its 16-byte struct slot); a struct/array/matrix returns its
 * `size`, with padding zeroed. The caller places the bytes at `layout.offset`.
 *
 * ## Rules
 *
 * - `DataView` writes are explicitly little-endian and bounds-checked.
 * - Scalars are never coerced: an integer field takes an integer in range; a
 *   float field takes any number and writes its IEEE bit pattern, including
 *   NaN and ±Infinity. `-0` keeps its sign bit. A non-finite value is refused
 *   only where a finite one is required (an integer field).
 * - NaN is one fixed positive quiet pattern: f32 `0x7fc00000`, f16 `0x7e00`.
 *   A JS `number` cannot carry a stable NaN payload, so payload and sign are
 *   not preserved (unlike `-0` and ±Infinity, which do keep their sign).
 * - A typed array is accepted only for the same scalar kind (`Float32Array`
 *   for f32, `Int32Array` for i32, `Uint32Array` for u32, `Float16Array` for
 *   f16). A view is never read after its buffer is detached.
 * - Unknown layout kinds are `unsupported`; they are never best-effort f32.
 * - Runtime-sized arrays and atomics are named refusals.
 *
 * ## f16
 *
 * `floatToF16Bits` is a self-contained IEEE-754 binary16 encoder: round to
 * nearest, ties to even. It handles zero, subnormals, normals, conversion
 * overflow (to infinity), NaN (canonicalised to the fixed positive quiet
 * pattern `0x7e00`) and signed infinity. A non-finite host input to an f16
 * field is written as its half bit pattern, exactly like f32. The rule is the
 * plan's: non-finite floats are deliberate bit patterns where the field is a
 * float, and are refused only where a finite value is required.
 */

import { validateLayout } from "./layout-model.js";

const I32_MIN = -2147483648;
const I32_MAX = 2147483647;
const U32_MAX = 4294967295;
const CANONICAL_NAN_F32 = 0x7fc00000;
const CANONICAL_NAN_F16 = 0x7e00;

const TYPED_ARRAY_KINDS = new Map([
  ["[object Float32Array]", "f32"],
  ["[object Int32Array]", "i32"],
  ["[object Uint32Array]", "u32"],
  ["[object Float16Array]", "f16"],
]);

/**
 * @typedef {{ok: true, bytes: Uint8Array} | {ok: false, code: string, message: string}} PackResult
 * @typedef {{ok: true} | {ok: false, code: string, message: string}} WriteResult
 * @typedef {{ok: true, values: number[]} | {ok: false, code: string, message: string}} NumbersResult
 * @typedef {{
 *   length: number,
 *   buffer: ArrayBufferLike,
 *   subarray(start: number, end: number): ArrayBufferView,
 *   [index: number]: number,
 * }} AnyTypedArray
 */

/** @param {string} code @param {string} message @returns {WriteResult} */
const refuse = (code, message) => ({ ok: false, code, message });

/** @param {string} kind @returns {number} */
function scalarBytes(kind) {
  return kind === "f16" ? 2 : kind === "f32" || kind === "i32" || kind === "u32" ? 4 : 0;
}

/** @param {unknown} value @returns {boolean} */
function isBufferView(value) {
  return ArrayBuffer.isView(value);
}

/** @param {ArrayBufferView} view @returns {boolean} */
function isDetached(view) {
  const buffer = view.buffer;
  const maybe = /** @type {{detached?: boolean}} */ (buffer);
  if (typeof maybe.detached === "boolean") return maybe.detached;
  try {
    // A detached buffer rejects even a zero-length view; a real zero-length
    // buffer accepts it. `ArrayBuffer.prototype.detached` is newer than some
    // supported engines, so this probe is the fallback.
    new Uint8Array(buffer, 0, 0);
    return false;
  } catch {
    return true;
  }
}

/** @param {unknown} value @returns {string | null} */
function typedArrayKind(value) {
  if (!ArrayBuffer.isView(value)) return null;
  return TYPED_ARRAY_KINDS.get(Object.prototype.toString.call(value)) ?? null;
}

/**
 * The input's own tag for a diagnostic, e.g. `Float64Array`, `Uint8Array`,
 * `DataView`. Never claims an unrecognised view is a DataView.
 *
 * @param {unknown} value
 * @returns {string}
 */
function viewTag(value) {
  const tag = Object.prototype.toString.call(value).slice(8, -1);
  return tag === "" || tag === "Object" ? "an unsupported view" : tag;
}

/** @param {unknown} value @returns {boolean} */
function isPlainObject(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value) && !ArrayBuffer.isView(value);
}

/**
 * Read a scalar/flat value sequence of exactly `expected` numbers. Typed
 * arrays are accepted only when their element kind matches `scalarKind`.
 *
 * @param {unknown} value
 * @param {string} scalarKind
 * @param {number} expected
 * @param {string} where
 * @param {boolean} scalarLengthUsesValueBeyond
 * @returns {NumbersResult}
 */
function readFlatNumbers(value, scalarKind, expected, where, scalarLengthUsesValueBeyond) {
  if (isBufferView(value)) {
    const view = /** @type {ArrayBufferView} */ (value);
    if (isDetached(view)) {
      return { ok: false, code: "detached-view", message: `${where}: the typed array's buffer is detached` };
    }
    const sourceKind = typedArrayKind(view);
    if (sourceKind === null) {
      return {
        ok: false,
        code: "typed-array-kind-mismatch",
        message: `${where}: expected ${scalarKind} values, got ${viewTag(view)}`,
      };
    }
    if (sourceKind !== scalarKind) {
      return {
        ok: false,
        code: "typed-array-kind-mismatch",
        message: `${where}: expected ${scalarKind} values, got ${sourceKind}`,
      };
    }
    const typed = /** @type {AnyTypedArray} */ (/** @type {unknown} */ (view));
    if (typed.length !== expected) {
      return {
        ok: false,
        code: scalarLengthUsesValueBeyond ? "value-beyond-reflected-range" : "array-length-mismatch",
        message: `${where}: expected ${expected} value(s), got ${typed.length}`,
      };
    }
    const values = new Array(expected);
    for (let index = 0; index < expected; index++) values[index] = typed[index];
    return { ok: true, values };
  }

  if (Array.isArray(value)) {
    if (value.length !== expected) {
      return {
        ok: false,
        code: scalarLengthUsesValueBeyond ? "value-beyond-reflected-range" : "array-length-mismatch",
        message: `${where}: expected ${expected} value(s), got ${value.length}`,
      };
    }
    const values = new Array(expected);
    for (let index = 0; index < expected; index++) {
      const entry = value[index];
      if (typeof entry !== "number") {
        return {
          ok: false,
          code: "invalid-value",
          message: `${where}[${index}]: expected a number, got ${typeof entry}`,
        };
      }
      values[index] = entry;
    }
    return { ok: true, values };
  }

  if (expected === 1 && typeof value === "number") {
    return { ok: true, values: [value] };
  }
  return {
    ok: false,
    code: "invalid-value",
    message: `${where}: expected ${expected} number(s), got ${typeof value}`,
  };
}

/**
 * Write one scalar. The bounds check is deliberate even though validation
 * proves the layout fits: a wire bug must not produce a partial write.
 *
 * @param {string} kind
 * @param {number} value
 * @param {DataView} view
 * @param {number} base
 * @param {string} where
 * @returns {WriteResult}
 */
function writeOne(kind, value, view, base, where) {
  const bytes = scalarBytes(kind);
  if (!Number.isSafeInteger(base) || base < 0 || base + bytes > view.byteLength) {
    return refuse(
      "layout-out-of-range",
      `${where}: bytes [${base}, ${base + bytes}) are outside the ${view.byteLength}-byte result`,
    );
  }
  if (typeof value !== "number") {
    return refuse("invalid-value", `${where}: expected a number, got ${typeof value}`);
  }

  if (kind === "f32") {
    // NaN and ±Infinity are deliberate IEEE bit patterns. Every NaN uses the
    // one fixed positive quiet pattern so the corpus can pin exact bytes rather
    // than an engine's payload/sign choice.
    if (Number.isNaN(value)) {
      view.setUint32(base, CANONICAL_NAN_F32, true);
      return { ok: true };
    }
    view.setFloat32(base, value, true);
    return { ok: true };
  }
  if (kind === "f16") {
    view.setUint16(base, floatToF16Bits(value), true);
    return { ok: true };
  }

  // An integer field requires a finite value; NaN/±Infinity fail here as that
  // category, not as a range error.
  if (!Number.isFinite(value)) {
    return refuse("non-finite-float", `${where}: ${String(value)} is not finite`);
  }
  if (!Number.isInteger(value)) {
    return refuse("integer-out-of-range", `${where}: ${String(value)} is not an integer`);
  }
  if (kind === "i32") {
    if (value < I32_MIN || value > I32_MAX) {
      return refuse("integer-out-of-range", `${where}: ${value} is outside the i32 range`);
    }
    view.setInt32(base, value, true);
    return { ok: true };
  }
  if (kind === "u32") {
    if (value < 0 || value > U32_MAX) {
      return refuse("integer-out-of-range", `${where}: ${value} is outside the u32 range`);
    }
    view.setUint32(base, value, true);
    return { ok: true };
  }
  return refuse("unsupported", `${where}: unsupported scalar kind '${kind}'`);
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeScalar(layout, value, view, base, where) {
  const scalarKind = /** @type {string} */ (layout.scalarKind);
  const read = readFlatNumbers(value, scalarKind, 1, where, true);
  if (!read.ok) return read;
  return writeOne(scalarKind, read.values[0], view, base, where);
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeVector(layout, value, view, base, where) {
  const scalarKind = /** @type {string} */ (layout.scalarKind);
  const width = /** @type {number} */ (layout.width);
  const read = readFlatNumbers(value, scalarKind, width, where, false);
  if (!read.ok) return read;
  for (let index = 0; index < width; index++) {
    const written = writeOne(
      scalarKind,
      read.values[index],
      view,
      base + index * scalarBytes(scalarKind),
      `${where}[${index}]`,
    );
    if (!written.ok) return written;
  }
  return { ok: true };
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeMatrix(layout, value, view, base, where) {
  const scalarKind = /** @type {string} */ (layout.scalarKind);
  const columns = /** @type {number} */ (layout.columns);
  const rows = /** @type {number} */ (layout.rows);
  const stride = /** @type {number} */ (layout.stride);
  const scalarWidth = scalarBytes(scalarKind);

  let flat;
  if (Array.isArray(value) && value.length > 0 && Array.isArray(value[0])) {
    if (value.length !== columns) {
      return refuse(
        "array-length-mismatch",
        `${where}: expected ${columns} column(s), got ${value.length}`,
      );
    }
    flat = [];
    for (let column = 0; column < columns; column++) {
      const entries = value[column];
      if (!Array.isArray(entries) || entries.length !== rows) {
        return refuse(
          "array-length-mismatch",
          `${where}[${column}]: expected ${rows} row(s), got ${Array.isArray(entries) ? entries.length : typeof entries}`,
        );
      }
      for (let row = 0; row < rows; row++) {
        const entry = entries[row];
        if (typeof entry !== "number") {
          return refuse("invalid-value", `${where}[${column}][${row}]: expected a number`);
        }
        flat.push(entry);
      }
    }
  } else {
    const read = readFlatNumbers(value, scalarKind, columns * rows, where, false);
    if (!read.ok) return read;
    flat = read.values;
  }

  for (let column = 0; column < columns; column++) {
    for (let row = 0; row < rows; row++) {
      const written = writeOne(
        scalarKind,
        flat[column * rows + row],
        view,
        base + column * stride + row * scalarWidth,
        `${where}[column ${column}][row ${row}]`,
      );
      if (!written.ok) return written;
    }
  }
  return { ok: true };
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeStruct(layout, value, view, base, where) {
  if (isBufferView(value)) {
    const viewValue = /** @type {ArrayBufferView} */ (value);
    if (isDetached(viewValue)) {
      return refuse("detached-view", `${where}: the typed array's buffer is detached`);
    }
    return refuse("typed-array-kind-mismatch", `${where}: a struct needs member values, not a typed array`);
  }
  if (!isPlainObject(value)) {
    return refuse("invalid-value", `${where}: a struct value must be an object`);
  }

  const object = /** @type {Record<string, unknown>} */ (value);
  const members = layout.members ?? [];
  const names = new Set(members.map((member) => member.name));
  for (const key of Object.keys(object)) {
    if (!names.has(key)) {
      return refuse("unknown-object-key", `${where}: '${key}' names no struct member`);
    }
  }
  for (const member of members) {
    if (!Object.hasOwn(object, member.name)) {
      return refuse("missing-object-key", `${where}: struct member '${member.name}' is missing`);
    }
    const written = writeNode(
      member.layout,
      object[member.name],
      view,
      base + member.layout.offset,
      `${where}.${member.name}`,
    );
    if (!written.ok) return written;
  }
  return { ok: true };
}

/**
 * The scalar kind every lane of a flat-regular node has, or null when the node
 * is not a flat sequence (a struct, a runtime-sized array, or an array of one).
 *
 * This is read before the length check: a zero-length typed array still names
 * its element kind, so a wrong view must report `typed-array-kind-mismatch`
 * rather than a length mismatch.
 *
 * @param {import("./layout-model.js").Layout} layout
 * @returns {string | null}
 */
function flatScalarKind(layout) {
  switch (layout.kind) {
    case "scalar":
    case "vector":
    case "matrix":
      return layout.scalarKind ?? null;
    case "array": {
      if (layout.runtimeSized === true) return null;
      if (typeof layout.count !== "number") return null;
      return layout.element ? flatScalarKind(layout.element) : null;
    }
    default:
      return null;
  }
}

/**
 * How many scalar lanes a flat-regular node carries, or null when the node is
 * not a flat sequence (a struct, or an array whose element is a struct).
 *
 * @param {import("./layout-model.js").Layout} layout
 * @returns {number | null}
 */
function flatLaneCount(layout) {
  switch (layout.kind) {
    case "scalar":
      return 1;
    case "vector":
      return /** @type {number} */ (layout.width);
    case "matrix":
      return /** @type {number} */ (layout.columns) * /** @type {number} */ (layout.rows);
    case "array": {
      if (layout.runtimeSized === true) return null;
      const count = layout.count;
      if (typeof count !== "number") return null;
      const element = layout.element;
      if (!element) return null;
      const inner = flatLaneCount(element);
      return inner === null ? null : count * inner;
    }
    default:
      return null;
  }
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeArray(layout, value, view, base, where) {
  if (layout.runtimeSized === true) {
    return refuse(
      "runtime-sized-array",
      `${where}: a runtime-sized array has no whole-value packing contract; use writeBuffer`,
    );
  }
  const count = /** @type {number} */ (layout.count);
  const stride = /** @type {number} */ (layout.stride);
  const element = /** @type {import("./layout-model.js").Layout} */ (layout.element);
  const lanes = flatLaneCount(element);

  if (isBufferView(value)) {
    const typed = /** @type {AnyTypedArray} */ (value);
    if (isDetached(/** @type {ArrayBufferView} */ (value))) {
      return refuse("detached-view", `${where}: the typed array's buffer is detached`);
    }
    const expectedKind = flatScalarKind(element);
    if (lanes === null || expectedKind === null) {
      return refuse(
        "typed-array-kind-mismatch",
        `${where}: a typed array cannot carry struct elements`,
      );
    }
    // Kind before length: the kind is known even when the view is empty.
    const sourceKind = typedArrayKind(value);
    if (sourceKind === null) {
      return refuse(
        "typed-array-kind-mismatch",
        `${where}: expected ${expectedKind} values, got ${viewTag(value)}`,
      );
    }
    if (sourceKind !== expectedKind) {
      return refuse(
        "typed-array-kind-mismatch",
        `${where}: expected ${expectedKind} values, got ${sourceKind}`,
      );
    }
    if (typed.length !== count * lanes) {
      return refuse(
        "array-length-mismatch",
        `${where}: expected ${count * lanes} value(s), got ${typed.length}`,
      );
    }
    // Guarded above: with current WGSL a zero-count layout is invalid, so
    // `flatLaneCount` is positive for every legal layout that reaches here.
    if (lanes === 0) {
      for (let index = 0; index < count; index++) {
        const written = writeNode(element, [], view, base + index * stride, `${where}[${index}]`);
        if (!written.ok) return written;
      }
      return { ok: true };
    }
    for (let index = 0; index < count; index++) {
      const chunk = typed.subarray(index * lanes, (index + 1) * lanes);
      const written = writeNode(element, chunk, view, base + index * stride, `${where}[${index}]`);
      if (!written.ok) return written;
    }
    return { ok: true };
  }

  if (!Array.isArray(value)) {
    return refuse("invalid-value", `${where}: an array value must be an array`);
  }

  const allNumbers = value.every((entry) => typeof entry === "number");
  if (allNumbers) {
    if (lanes === null) {
      return refuse("invalid-value", `${where}: a struct element needs one object per element`);
    }
    if (value.length !== count * lanes) {
      return refuse(
        "array-length-mismatch",
        `${where}: expected ${count * lanes} value(s), got ${value.length}`,
      );
    }
    if (lanes === 0) {
      for (let index = 0; index < count; index++) {
        const written = writeNode(element, [], view, base + index * stride, `${where}[${index}]`);
        if (!written.ok) return written;
      }
      return { ok: true };
    }
    for (let index = 0; index < count; index++) {
      const chunk = value.slice(index * lanes, (index + 1) * lanes);
      const written = writeNode(element, chunk, view, base + index * stride, `${where}[${index}]`);
      if (!written.ok) return written;
    }
    return { ok: true };
  }

  if (value.length !== count) {
    return refuse(
      "array-length-mismatch",
      `${where}: expected ${count} element(s), got ${value.length}`,
    );
  }
  for (let index = 0; index < count; index++) {
    const written = writeNode(element, value[index], view, base + index * stride, `${where}[${index}]`);
    if (!written.ok) return written;
  }
  return { ok: true };
}

/** @param {import("./layout-model.js").Layout} layout @param {unknown} value @param {DataView} view @param {number} base @param {string} where @returns {WriteResult} */
function writeNode(layout, value, view, base, where) {
  switch (layout.kind) {
    case "scalar":
      return writeScalar(layout, value, view, base, where);
    case "vector":
      return writeVector(layout, value, view, base, where);
    case "matrix":
      return writeMatrix(layout, value, view, base, where);
    case "struct":
      return writeStruct(layout, value, view, base, where);
    case "array":
      return writeArray(layout, value, view, base, where);
    case "atomic":
      return refuse("atomic", `${where}: atomics are not host-writable through this contract`);
    default:
      return refuse("unsupported", `${where}: layout kind '${layout.kind}' is not host-writable`);
  }
}

/**
 * Pack one layout node's value.
 *
 * The public entry: any caller-built layout is validated in full here before a
 * byte is written.
 *
 * @param {import("./layout-model.js").Layout} layout
 * @param {unknown} value
 * @returns {PackResult}
 */
export function packValue(layout, value) {
  const validation = validateLayout(layout);
  if (!validation.ok) return validation;
  return packValidated(validation.layout, value);
}

/**
 * Pack a layout that the wire decoder has already proved valid — the internal
 * entry behind `packThroughLayouts`.
 *
 * **Trust boundary.** `layout` must be the plain node materialised by
 * `layout-block.js`'s `layoutAt` from a `LAYOUT_VALID` parse, and nothing else.
 * The block parser validates the complete wire type graph once (natural shape,
 * member order/alignment/extent, array size, attributes, cycles and depth), so
 * these nodes already satisfy every `validateLayout` rule. Re-validating them
 * on every `setUniform` is the duplication this entry removes. A host that
 * constructs its own layout object must call `packValue`; this function
 * deliberately does not check one and is not reachable from a bundle entry
 * point.
 *
 * @param {import("./layout-model.js").Layout} layout
 * @param {unknown} value
 * @returns {PackResult}
 */
export function packValidated(layout, value) {
  let bytes;
  try {
    bytes = new Uint8Array(layout.size);
  } catch {
    return {
      ok: false,
      code: "layout-too-large",
      message: `cannot allocate ${layout.size} bytes for this layout`,
    };
  }

  const view = new DataView(bytes.buffer);
  const written = writeNode(layout, value, view, 0, "$");
  if (!written.ok) return written;
  return { ok: true, bytes };
}

const F64 = new DataView(new ArrayBuffer(8));

/**
 * IEEE-754 binary16 bits for a JS number: round to nearest, ties to even.
 *
 * The double's sign/exponent/52-bit fraction are split with a DataView. Normal
 * halves shift the 53-bit significand right by 42; subnormal halves shift by
 * `28 - unbiasedExponent` (43..53). The shifted-away bits are compared with
 * the exact half and the quotient's parity, which is ties-to-even without any
 * floating-point rounding. A carry out of the 10-bit mantissa increments the
 * exponent; a carry past the largest finite exponent is infinity.
 *
 * @param {number} value
 * @returns {number} the 16-bit half pattern
 */
export function floatToF16Bits(value) {
  F64.setFloat64(0, value, true);
  const low = F64.getUint32(0, true);
  const high = F64.getUint32(4, true);
  const signBit = (high >>> 31) << 15;
  const exponent = (high >>> 20) & 0x7ff;
  const fractionHigh = high & 0xfffff;

  if (exponent === 0x7ff) {
    // Infinities have a zero fraction. Every NaN normalises to the one fixed
    // positive quiet pattern: the host sign/payload is not preserved.
    if (fractionHigh !== 0 || low !== 0) return CANONICAL_NAN_F16;
    return signBit | 0x7c00;
  }
  if (exponent === 0) {
    // ±0, and double subnormals (< 2^-1022), which are far below 2^-25.
    return signBit;
  }

  const significand = 2 ** 52 + fractionHigh * 2 ** 32 + low;
  const unbiased = exponent - 1023;

  if (unbiased >= -14) {
    if (unbiased > 15) return signBit | 0x7c00;
    // The significand carries the implicit leading 1, so the rounded value is
    // 1024..2048; the half mantissa is that value minus 1024, and 2048 is a
    // carry into the exponent.
    let rounded = roundRight(significand, 42);
    let expField = unbiased + 15;
    if (rounded === 2048) {
      rounded = 1024;
      expField += 1;
    }
    if (expField >= 31) return signBit | 0x7c00;
    return signBit | (expField << 10) | (rounded - 1024);
  }

  if (unbiased < -25) return signBit;
  const mantissa = roundRight(significand, 28 - unbiased);
  if (mantissa >= 1024) return signBit | 0x0400; // rounded up to min normal
  return signBit | mantissa;
}

/**
 * @param {number} significand exact integer <= 2^53
 * @param {number} shift number of low bits to discard
 * @returns {number}
 */
function roundRight(significand, shift) {
  const divisor = 2 ** shift;
  const quotient = Math.floor(significand / divisor);
  const remainder = significand - quotient * divisor;
  const half = divisor / 2;
  if (remainder > half || (remainder === half && quotient % 2 === 1)) return quotient + 1;
  return quotient;
}
