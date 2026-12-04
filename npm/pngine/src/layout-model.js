/**
 * VGPU-06 Task 2 — the plain-JS host-shareable WGSL layout model.
 *
 * This module does **not** read the wire. Task 3's additive host-only layout
 * block will construct these values; until then tests and the shared case
 * corpus construct them directly. There is no class hierarchy: a layout is a
 * plain JS object, so a wire decoder, a test and a reference writer can all
 * produce one without sharing an implementation.
 *
 * Numeric fields are JS numbers validated as non-negative safe integers. There
 * is no 16-bit assumption: offsets, sizes and strides are exact up to
 * `Number.MAX_SAFE_INTEGER`, which covers storage layouts beyond 64 KiB. The
 * packer only ever materialises `size` bytes, and refuses an unallocatable
 * size rather than truncating it.
 *
 * Every field the packer reads is validated here, before packing:
 *
 *   kind, typeName?, offset, size, align,
 *   stride?, count?, runtimeSized?,
 *   columns?, rows?, scalarKind?, width?,
 *   members?: [{ name, layout }], element?,
 *   attributes?: { align?, size? }
 *
 * `size` is the type's natural byte size (a vec3f is 12, a matrix's column
 * padding is included through `stride`, a struct's trailing padding is
 * included). `attributes.size` records a struct member's `@size` slot when the
 * member layout is used inside a parent; `attributes.align` records `@align`.
 * A child's `offset` is relative to its parent; a root's `offset` is absolute
 * but `packValue` ignores it (the returned buffer starts at the node).
 *
 * Non-finite floats are values, not errors: a float field (`f32`/`f16`) takes
 * the value's IEEE bit pattern. NaN has no stable host payload, so the packer
 * uses one fixed positive quiet NaN — `0x7fc00000` for f32, `0x7e00` for f16 —
 * and preserves neither payload nor sign; `-0` and ±Infinity keep their sign.
 * A finite value is required only for an integer field (`i32`/`u32`), which
 * refuses NaN/±Infinity as `non-finite-float`.
 *
 * Refusal shape matches the resolver's style:
 *
 *   { ok: true, layout }
 *   { ok: false, code, message }
 */

const LAYOUT_KINDS = new Set([
  "scalar",
  "vector",
  "matrix",
  "struct",
  "array",
  "atomic",
  "unsupported",
]);

const SCALAR_KINDS = new Set(["f32", "i32", "u32", "f16"]);
const MAX_NESTING = 64;

/** Bytes in one scalar of each host-shareable scalar kind. */
export const SCALAR_BYTES = Object.freeze({ f32: 4, i32: 4, u32: 4, f16: 2 });

/**
 * @typedef {"f32" | "i32" | "u32" | "f16"} ScalarKind
 * @typedef {{ align?: number, size?: number, [key: string]: unknown }} LayoutAttributes
 * @typedef {{ name: string, layout: Layout }} LayoutMember
 * @typedef {{
 *   kind: string,
 *   typeName?: string,
 *   offset: number,
 *   size: number,
 *   align: number,
 *   stride?: number,
 *   count?: number,
 *   runtimeSized?: boolean,
 *   columns?: number,
 *   rows?: number,
 *   scalarKind?: string,
 *   width?: number,
 *   members?: LayoutMember[],
 *   element?: Layout,
 *   attributes?: LayoutAttributes,
 * }} Layout
 * @typedef {{ ok: true, layout: Layout } | { ok: false, code: string, message: string }} LayoutValidation
 */

/** @param {string} kind @returns {number} */
function scalarBytes(kind) {
  if (kind === "f16" || kind === "f32" || kind === "i32" || kind === "u32") {
    return SCALAR_BYTES[kind];
  }
  return 0;
}

/** @param {string} value @returns {boolean} */
function isScalarKind(value) {
  return SCALAR_KINDS.has(value);
}

/** @param {string} kind @param {number} width @returns {number} */
function vectorNaturalAlign(kind, width) {
  if (kind === "f16") return width === 2 ? 4 : 8;
  return width === 2 ? 8 : 16;
}

/** @param {string} kind @param {number} rows @returns {number} */
function matrixColumnAlign(kind, rows) {
  const bytes = scalarBytes(kind);
  return rows === 2 ? 2 * bytes : 4 * bytes;
}

/** @param {number} value @param {number} align @returns {number | null} */
function roundUpChecked(value, align) {
  if (!Number.isSafeInteger(value) || !Number.isSafeInteger(align) || align <= 0) return null;
  const rounded = Math.ceil(value / align) * align;
  return Number.isSafeInteger(rounded) ? rounded : null;
}

/** @param {unknown} value @returns {value is Record<string, unknown>} */
function isRecord(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** @param {unknown} value @returns {value is number} */
function isSafeNonNegative(value) {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

/** @param {unknown} value @returns {value is number} */
function isPowerOfTwo(value) {
  if (!isSafeNonNegative(value) || value <= 0) return false;
  // `Math.log2` rounds at 2^53 scale (2^52-1 and MAX_SAFE_INTEGER both look
  // like integer exponents). The exact round trip is the power-of-two test.
  return 2 ** Math.round(Math.log2(value)) === value;
}

/** @param {string} code @param {string} message @param {string} where @returns {LayoutValidation} */
function failure(code, message, where) {
  return { ok: false, code, message: `${where}: ${message}` };
}

/** @param {string} message @param {string} where @returns {LayoutValidation} */
function invalid(message, where) {
  return failure("invalid-layout", message, where);
}

/** @param {string} message @param {string} where @returns {LayoutValidation} */
function outOfRange(message, where) {
  return failure("layout-out-of-range", message, where);
}

/** @param {string} message @param {string} where @returns {LayoutValidation} */
function unsupported(message, where) {
  return failure("unsupported", message, where);
}

/**
 * Validate one layout tree. Unknown/newer kinds are `unsupported` (never
 * treated as f32); malformed known kinds are `invalid-layout`; a child whose
 * bytes fall outside its parent is `layout-out-of-range`.
 *
 * @param {unknown} layout
 * @returns {LayoutValidation}
 */
export function validateLayout(layout) {
  return validateNode(layout, "$", 0);
}

/**
 * @param {unknown} node
 * @param {string} where
 * @param {number} depth
 * @returns {LayoutValidation}
 */
function validateNode(node, where, depth) {
  if (depth > MAX_NESTING) {
    return invalid(`layout nesting exceeds ${MAX_NESTING} levels`, where);
  }
  if (!isRecord(node)) return invalid("layout must be an object", where);

  const kind = node.kind;
  if (typeof kind !== "string") return invalid("layout.kind must be a string", where);
  if (!LAYOUT_KINDS.has(kind)) {
    return unsupported(`unknown layout kind '${kind}' is unsupported, not f32`, where);
  }
  if (kind === "unsupported") {
    return unsupported("layout kind 'unsupported' is not host-writable", where);
  }

  if (!isSafeNonNegative(node.offset)) {
    return invalid("offset must be a non-negative safe integer", where);
  }
  if (!isSafeNonNegative(node.size)) {
    return invalid("size must be a non-negative safe integer", where);
  }
  if (!isPowerOfTwo(node.align)) {
    return invalid("align must be a positive power of two", where);
  }
  if (!Number.isSafeInteger(node.offset + node.size)) {
    return outOfRange("offset + size exceeds Number.MAX_SAFE_INTEGER", where);
  }
  if (node.typeName !== undefined && (typeof node.typeName !== "string" || node.typeName === "")) {
    return invalid("typeName, when present, must be a non-empty string", where);
  }
  if (node.runtimeSized !== undefined && typeof node.runtimeSized !== "boolean") {
    return invalid("runtimeSized, when present, must be a boolean", where);
  }

  const attributes = validateAttributes(node, where);
  if (!attributes.ok) return attributes;

  switch (kind) {
    case "scalar":
      return validateScalar(node, where);
    case "vector":
      return validateVector(node, where);
    case "matrix":
      return validateMatrix(node, where);
    case "struct":
      return validateStruct(node, where, depth);
    case "array":
      return validateArray(node, where, depth);
    case "atomic":
      return { ok: true, layout: /** @type {Layout} */ (node) };
    default:
      return unsupported(`unknown layout kind '${kind}' is unsupported, not f32`, where);
  }
}

/**
 * `attributes` is provenance for a struct member's `@align`/`@size`. Both are
 * optional and never replace the effective `align` / natural `size`.
 *
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @returns {LayoutValidation}
 */
function validateAttributes(node, where) {
  if (node.attributes === undefined) return { ok: true, layout: /** @type {Layout} */ (node) };
  if (!isRecord(node.attributes)) return invalid("attributes must be an object", where);

  const attributes = node.attributes;
  if (attributes.align !== undefined) {
    if (!isPowerOfTwo(attributes.align)) {
      return invalid("attributes.align must be a positive power of two", where);
    }
    if (attributes.align !== node.align) {
      return invalid("attributes.align must equal the effective align", where);
    }
  }
  if (attributes.size !== undefined) {
    if (!isSafeNonNegative(attributes.size)) {
      return invalid("attributes.size must be a non-negative safe integer", where);
    }
    if (attributes.size < /** @type {number} */ (node.size)) {
      return invalid("attributes.size must not be smaller than the natural size", where);
    }
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}

/**
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @returns {LayoutValidation}
 */
function validateScalar(node, where) {
  const scalarKind = node.scalarKind;
  if (typeof scalarKind !== "string" || !isScalarKind(scalarKind)) {
    return invalid("scalarKind must be one of f32, i32, u32, f16", where);
  }
  const bytes = scalarBytes(scalarKind);
  if (node.size !== bytes) return invalid(`a ${scalarKind} scalar has natural size ${bytes}`, where);
  if (/** @type {number} */ (node.align) < bytes) {
    return invalid(`a ${scalarKind} scalar has natural alignment ${bytes}`, where);
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}

/**
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @returns {LayoutValidation}
 */
function validateVector(node, where) {
  const scalarKind = node.scalarKind;
  if (typeof scalarKind !== "string" || !isScalarKind(scalarKind)) {
    return invalid("scalarKind must be one of f32, i32, u32, f16", where);
  }
  const width = node.width;
  if (!Number.isInteger(width) || /** @type {number} */ (width) < 2 || /** @type {number} */ (width) > 4) {
    return invalid("vector width must be 2, 3 or 4", where);
  }
  const w = /** @type {number} */ (width);
  const naturalSize = w * scalarBytes(scalarKind);
  if (node.size !== naturalSize) {
    return invalid(`a vec${w}<${scalarKind}> has natural size ${naturalSize}`, where);
  }
  const naturalAlign = vectorNaturalAlign(scalarKind, w);
  if (/** @type {number} */ (node.align) < naturalAlign) {
    return invalid(`a vec${w}<${scalarKind}> has natural alignment ${naturalAlign}`, where);
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}

/**
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @returns {LayoutValidation}
 */
function validateMatrix(node, where) {
  const scalarKind = node.scalarKind;
  if (scalarKind !== "f32" && scalarKind !== "f16") {
    return invalid("matrix scalarKind must be f32 or f16", where);
  }
  const columns = node.columns;
  const rows = node.rows;
  if (!Number.isInteger(columns) || /** @type {number} */ (columns) < 2 || /** @type {number} */ (columns) > 4) {
    return invalid("matrix columns must be 2, 3 or 4", where);
  }
  if (!Number.isInteger(rows) || /** @type {number} */ (rows) < 2 || /** @type {number} */ (rows) > 4) {
    return invalid("matrix rows must be 2, 3 or 4", where);
  }
  const c = /** @type {number} */ (columns);
  const r = /** @type {number} */ (rows);
  const columnAlign = matrixColumnAlign(scalarKind, r);
  const expectedStride = roundUpChecked(r * scalarBytes(scalarKind), columnAlign);
  if (expectedStride === null || node.stride !== expectedStride) {
    return invalid(
      `mat${c}x${r}<${scalarKind}> has column stride ${expectedStride}, not ${String(node.stride)}`,
      where,
    );
  }
  const expectedSize = c * expectedStride;
  if (!Number.isSafeInteger(expectedSize) || node.size !== expectedSize) {
    return invalid(`mat${c}x${r}<${scalarKind}> has natural size ${expectedSize}`, where);
  }
  if (/** @type {number} */ (node.align) < columnAlign) {
    return invalid(`mat${c}x${r}<${scalarKind}> has natural alignment ${columnAlign}`, where);
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}

/**
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @param {number} depth
 * @returns {LayoutValidation}
 */
function validateStruct(node, where, depth) {
  const members = node.members;
  if (!Array.isArray(members)) return invalid("struct.members must be an array", where);

  const names = new Set();
  let previousEnd = 0;
  let maxAlign = 1;
  for (let index = 0; index < members.length; index++) {
    const member = members[index];
    const memberWhere = `${where}.members[${index}]`;
    if (!isRecord(member)) return invalid("struct member must be an object", memberWhere);
    if (typeof member.name !== "string" || member.name === "") {
      return invalid("struct member name must be a non-empty string", memberWhere);
    }
    if (names.has(member.name)) {
      return invalid(`duplicate struct member name '${member.name}'`, memberWhere);
    }
    names.add(member.name);

    const checked = validateNode(member.layout, `${memberWhere}.layout`, depth + 1);
    if (!checked.ok) return checked;
    const layout = checked.layout;

    if (!Number.isSafeInteger(layout.offset + layout.size)) {
      return outOfRange("member offset + size exceeds Number.MAX_SAFE_INTEGER", memberWhere);
    }
    const span = layout.attributes?.size ?? layout.size;
    if (layout.offset % layout.align !== 0) {
      return invalid(
        `member offset ${layout.offset} is not aligned to ${layout.align}`,
        memberWhere,
      );
    }
    if (layout.offset < previousEnd) {
      return invalid("struct members must not overlap in declaration order", memberWhere);
    }
    const end = layout.offset + span;
    if (!Number.isSafeInteger(end) || end > /** @type {number} */ (node.size)) {
      return outOfRange(
        `member ends at ${end}, beyond the struct size ${String(node.size)}`,
        memberWhere,
      );
    }
    previousEnd = end;
    maxAlign = Math.max(maxAlign, layout.align);
  }

  if (/** @type {number} */ (node.align) < maxAlign) {
    return invalid(`struct alignment must be at least the largest member alignment ${maxAlign}`, where);
  }
  if (/** @type {number} */ (node.size) < previousEnd) {
    return outOfRange("struct size is smaller than its members", where);
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}

/**
 * @param {Record<string, unknown>} node
 * @param {string} where
 * @param {number} depth
 * @returns {LayoutValidation}
 */
function validateArray(node, where, depth) {
  const element = node.element;
  const checked = validateNode(element, `${where}.element`, depth + 1);
  if (!checked.ok) return checked;
  const layout = checked.layout;

  const stride = node.stride;
  if (!isSafeNonNegative(stride)) {
    return invalid("array.stride must be a non-negative safe integer", where);
  }
  const s = /** @type {number} */ (stride);
  if (s < layout.size) {
    return invalid(`array stride ${s} is smaller than the element size ${layout.size}`, where);
  }
  if (layout.align > 0 && s % layout.align !== 0) {
    return invalid(`array stride ${s} is not a multiple of the element alignment ${layout.align}`, where);
  }
  if (/** @type {number} */ (node.align) < layout.align) {
    return invalid("array alignment must be at least the element alignment", where);
  }

  if (node.runtimeSized === true) {
    if (node.size !== 0) return invalid("a runtime-sized array has size 0", where);
    if (node.count !== undefined && node.count !== 0) {
      return invalid("a runtime-sized array has no fixed count", where);
    }
    return { ok: true, layout: /** @type {Layout} */ (node) };
  }

  const count = node.count;
  if (!isSafeNonNegative(count)) {
    return invalid("array.count must be a non-negative safe integer", where);
  }
  // Current WGSL requires a fixed array count N > 0 (§6.2.9). A zero count is
  // a malformed layout, never an empty valid array. The declaration validator
  // refuses the same source (`array element count must be greater than 0`), so
  // the packer's layout model must agree rather than invent an empty array.
  if (/** @type {number} */ (count) === 0) {
    return invalid("fixed array count must be greater than 0", where);
  }
  const expectedSize = /** @type {number} */ (count) * s;
  if (!Number.isSafeInteger(expectedSize) || node.size !== expectedSize) {
    return invalid(`array size must be count * stride (${String(expectedSize)})`, where);
  }
  return { ok: true, layout: /** @type {Layout} */ (node) };
}
