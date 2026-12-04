// Direct host readback — request validation and the async copy/map contract.
//
// Plan VGPU-14's invariant is absolute: "Readback is observation at the
// artifact boundary. It never becomes an input to the payload's frame
// scheduler." This module therefore has no scheduling state, no frame
// program, and no path back into the executor. It validates a request against
// facts the host already has, then (only on the controller, never in the pure
// validator) allocates one staging buffer per selected member, encodes one
// copy, submits it at the queue point the request chose, maps, copies the
// requested window into an owned Uint8Array, and unmaps.
//
// Two layers, deliberately:
//
//   1. `validateReadbackRequest(source, request)` is pure. It imports the
//      shared `calculateCopy` calculator (plan 01/05) for the layout
//      arithmetic and adds the readback-only rules: empty ranges, the
//      per-format copy offset alignment, the typed-view alignment, depth /
//      compressed / multisampled refusal, pool member selection, the byte caps
//      and the `redraw:false` + `poolIndex:"active"` contradiction. It touches
//      no WebGPU global and makes no device call.
//
//   2. `createReadback({device, resolve, draw, ...})` is the fake-device
//      contract. `readTexture`/`readBuffer` validate first; a refusal allocates
//      nothing. A request that passes gets one monotonic id and either observes
//      the last submitted content (`redraw:false`, the default) or runs one
//      ordered draw first (`redraw:true`), then submits its own copy. The copy
//      is its own command buffer and submit — never the dispatcher's frame
//      encoder — so a later draw cannot join it, and it cannot join a later
//      draw.
//
//      Lock ownership stays with the caller: the worker adapter holds its
//      render lock across the ordered draw (when `redraw:true`) and this
//      module's copy submit, so no other draw can interleave between them.
//      The controller itself has no lock and no scheduler state.
//
// Ordering rule a user can rely on:
//
//   A read observes the queue's content at the moment the read's own copy is
//   submitted: the last commit with `redraw:false`, or the one ordered draw
//   plus its copy with `redraw:true`; a later draw never changes the result.
//
// The controller is not wired to a public `p` handle yet. The worker/core/Node
// adapters (plan steps 3 and 5) will resolve `{kind, name, pool, handles,
// descriptor|size, usage}` from the dispatcher's existing name tables and call
// this module. Keeping it separate means step 1/2/4 can be proven without a
// real GPU and without changing the frame scheduler.

import {
  calculateCopy,
  CopyPolicy,
  formatInfo,
  mipExtent,
} from "./texture-layout.js";
import { PngineGPUError, PngineReadbackError } from "./errors.js";

// Kept exported from this module: readback.js was the class's home before the
// family moved to errors.js, and the direct-readback tests/hosts import the
// controller from here.
export { PngineReadbackError } from "./errors.js";

/** GPUTextureUsage.COPY_SRC. */
const TEXTURE_COPY_SRC = 0x01;
/** GPUBufferUsage.COPY_SRC. */
const BUFFER_COPY_SRC = 0x0004;
/** GPUBufferUsage.MAP_READ | COPY_DST. */
const STAGING_USAGE = 0x0001 | 0x0008;
/** GPUMapMode.READ. */
const MAP_READ_MODE = 1;
/** Every numeric request field is a u32 in the wire/calculator contract. */
const U32_MAX = 0xffffffff;

/**
 * The caps the module refuses by name. They are bytes, not elements or
 * texels: a caller can compute them from `size` without knowing a format's
 * bytes-per-texel. 16 MiB per request is the same order as the compiler's
 * input/output cap; 64 MiB total keeps eight full requests from pinning an
 * unbounded amount of staging memory.
 */
export const READBACK_LIMITS = Object.freeze({
  requestBytes: 16 * 1024 * 1024,
  pendingRequests: 8,
  pendingBytes: 64 * 1024 * 1024,
});

/** A JS typed view's element size, the view-alignment half of the contract. */
const VIEW_BYTES = new Map([
  ["u8", 1],
  ["i8", 1],
  ["uint8", 1],
  ["int8", 1],
  ["u16", 2],
  ["i16", 2],
  ["uint16", 2],
  ["int16", 2],
  ["u32", 4],
  ["i32", 4],
  ["uint32", 4],
  ["int32", 4],
  ["f32", 4],
  ["f64", 8],
]);

const TEXTURE_OPTIONS = new Set([
  "origin",
  "size",
  "mipLevel",
  "aspect",
  "offset",
  "view",
  "poolIndex",
  "redraw",
  "frameCounter",
]);

const BUFFER_OPTIONS = new Set([
  "offset",
  "size",
  "view",
  "poolIndex",
  "redraw",
  "frameCounter",
]);

/** @param {unknown} value @returns {value is number} */
function isU32(value) {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && value <= U32_MAX;
}

/** @param {unknown} value @returns {value is number} */
function isCounter(value) {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

/** @param {number} value */
function roundUp4(value) {
  return Math.ceil(value / 4) * 4;
}

/** @param {number} value */
function roundUp256(value) {
  return Math.ceil(value / 256) * 256;
}

/**
 * @param {string} code
 * @param {string} message
 * @param {string} field
 */
function refusal(code, message, field) {
  return { refuse: { code, message, field } };
}

/**
 * @param {object|null|undefined} source
 * @param {object} [context]
 */
function verbOf(source, context) {
  const kind = source?.kind ?? context?.kind;
  return kind === "buffer" ? "readBuffer" : "readTexture";
}

/**
 * @param {object|null|undefined} source
 * @param {object} [context]
 */
function nameOf(source, context) {
  return source?.name ?? context?.name ?? "?";
}

/**
 * The pure half of the contract: source facts + request -> normalized layout
 * or a named refusal. It never touches `device`, a WebGPU global, or a resource
 * handle.
 *
 * `source` is the dispatcher-resolved shape:
 *   texture: {kind:"texture", name, pool, descriptor:{size, dimension, format,
 *             usage, sampleCount, mipLevelCount}}
 *   buffer:  {kind:"buffer", name, pool, size, usage}
 * Handles are deliberately absent: validation happens before a GPU object is
 * selected.
 *
 * @param {object|null|undefined} source
 * @param {object|null|undefined} request
 * @param {{kind?: "texture"|"buffer", name?: string}} [context] - only used
 *   when the source is unknown, so the refusal can still name what was asked.
 * @returns {{ok: object}|{refuse: {code: string, message: string, field: string}}}
 */
export function validateReadbackRequest(source, request, context) {
  const verb = verbOf(source, context);
  const name = nameOf(source, context);
  const prefix = `${verb} '${name}'`;

  if (!source || typeof source !== "object" || (source.kind !== "texture" && source.kind !== "buffer")) {
    const kind = context?.kind === "buffer" ? "buffer" : "texture";
    const lookup = kind === "buffer" ? "getBuffers()" : "getTextures()";
    return refusal(
      "unknown-source",
      `${verb} '${name}': no ${kind} named '${name}' exists in this payload; see ${lookup}`,
      "name",
    );
  }

  if (request === undefined || request === null) request = {};
  if (typeof request !== "object" || Array.isArray(request)) {
    return refusal("invalid-request", `${prefix}: the request must be an options object`, "none");
  }

  const options = source.kind === "texture" ? TEXTURE_OPTIONS : BUFFER_OPTIONS;
  for (const key of Object.keys(request)) {
    if (!options.has(key)) {
      return refusal(
        "unknown-option",
        `${prefix}: option '${key}' is not part of the readback request; allowed options are ${[...options].join(", ")}`,
        key,
      );
    }
  }

  const redraw = request.redraw ?? false;
  if (typeof redraw !== "boolean") {
    return refusal("invalid-redraw", `${prefix}: redraw must be a boolean, got ${String(redraw)}`, "redraw");
  }
  if (request.frameCounter !== undefined && !isCounter(request.frameCounter)) {
    return refusal(
      "invalid-frame-counter",
      `${prefix}: frameCounter must be a non-negative integer (the coming frame's counter), got ${String(request.frameCounter)}`,
      "frameCounter",
    );
  }

  let view = null;
  if (request.view !== undefined && request.view !== null) {
    const bytes = typeof request.view === "string" ? VIEW_BYTES.get(request.view) : undefined;
    if (bytes === undefined) {
      return refusal(
        "invalid-view",
        `${prefix}: view '${String(request.view)}' is not one of ${[...VIEW_BYTES.keys()].join(", ")}; omit view for raw bytes`,
        "view",
      );
    }
    view = { name: request.view, bytes };
  }

  const offset = request.offset ?? 0;
  if (!isU32(offset)) {
    return refusal(
      "invalid-offset",
      `${prefix}: offset must be a non-negative integer no greater than ${U32_MAX}, got ${String(offset)}`,
      "offset",
    );
  }

  const pool = source.pool ?? 1;
  if (!isCounter(pool) || pool < 1 || pool > 255) {
    return refusal(
      "invalid-source",
      `${prefix}: source pool count ${String(pool)} is not a positive integer no greater than 255 (the name block's one-byte pool count)`,
      "pool",
    );
  }

  let members;
  const selector = request.poolIndex;
  if (selector === undefined || selector === null) {
    members = Array.from({ length: pool }, (_, index) => index);
  } else if (selector === "active") {
    if (pool === 1) {
      return refusal(
        "not-pooled",
        `${verb} '${name}': poolIndex was given but '${name}' is not pooled (pool 1); omit poolIndex`,
        "poolIndex",
      );
    }
    if (redraw === false) {
      return refusal(
        "option-conflict",
        `${prefix}: poolIndex "active" needs the coming frame's counter, but redraw:false runs no frame; pass redraw:true (one ordered draw) or an explicit poolIndex`,
        "poolIndex",
      );
    }
    if (request.frameCounter === undefined) {
      return refusal(
        "active-counter",
        `${prefix}: poolIndex "active" needs frameCounter (the coming frame's counter); pass the coming frame's counter or use an explicit poolIndex`,
        "frameCounter",
      );
    }
    members = [request.frameCounter % pool];
  } else {
    if (!isCounter(selector)) {
      return refusal(
        "invalid-pool-selector",
        `${prefix}: poolIndex must be a non-negative integer or "active", got ${String(selector)}`,
        "poolIndex",
      );
    }
    if (pool === 1) {
      return refusal(
        "not-pooled",
        `${verb} '${name}': poolIndex was given but '${name}' is not pooled (pool 1); omit poolIndex`,
        "poolIndex",
      );
    }
    if (selector >= pool) {
      return refusal(
        "pool-index-out-of-range",
        `${prefix}: poolIndex ${selector} is out of range for a pool of ${pool} (members 0-${pool - 1}); pass 0-${pool - 1}, or omit poolIndex for all members`,
        "poolIndex",
      );
    }
    members = [selector];
  }

  if (source.kind === "texture") {
    return validateTexture(source, request, { verb, name, prefix, offset, view, redraw, members, pool });
  }
  return validateBuffer(source, request, { verb, name, prefix, offset, view, redraw, members, pool });
}

/**
 * @param {object} source
 * @param {object} request
 * @param {object} normalized
 */
function validateTexture(source, request, normalized) {
  const { verb, name, prefix, offset, view, redraw, members, pool } = normalized;
  const descriptor = source.descriptor;
  if (!descriptor || typeof descriptor !== "object") {
    return refusal("invalid-source", `${prefix}: the texture has no retained descriptor`, "none");
  }

  const usage = descriptor.usage;
  if (!isU32(usage) || (usage & TEXTURE_COPY_SRC) === 0) {
    return refusal(
      "missing-copy-src",
      `${prefix}: texture was not created with copy-src usage (usage ${hex(usage)}, requires 0x1); readback never adds usage silently — recreate the texture with copy-src`,
      "usage",
    );
  }

  const infoResult = formatInfo(descriptor.format, "all");
  if ("refuse" in infoResult) {
    if (infoResult.refuse.code === "invalid-format") {
      return refusal(
        "unreadable-format",
        `${prefix}: format '${String(descriptor.format)}' has no readable copy footprint`,
        "format",
      );
    }
    return refusal(
      "unreadable-depth-format",
      `${prefix}: ${String(descriptor.format)} is a depth format; a depth texture cannot be copied to a readable buffer in general (depth24plus has no copy footprint at all); read a colour target instead`,
      "format",
    );
  }
  const info = infoResult.ok;

  if (info.blockWidth !== 1 || info.blockHeight !== 1) {
    return refusal(
      "unreadable-compressed-format",
      `${prefix}: ${String(descriptor.format)} is a compressed format (${info.blockWidth}x${info.blockHeight} blocks); a copy returns block bytes with no texel or float interpretation; read a colour target instead`,
      "format",
    );
  }

  const sampleCount = descriptor.sampleCount;
  if (sampleCount !== undefined && sampleCount !== 1) {
    return refusal(
      "unreadable-multisampled-format",
      `${prefix}: sampleCount ${String(sampleCount)}; only single-sampled textures can be copied to a buffer`,
      "sampleCount",
    );
  }

  const aspect = request.aspect ?? "all";
  if (aspect !== "all") {
    return refusal(
      "invalid-aspect",
      `${prefix}: aspect '${String(aspect)}' is not readable; only 'all' is legal, and depth/stencil aspects are refused before this point`,
      "aspect",
    );
  }

  const copyAlignment = info.bytesPerBlock;
  if (offset % copyAlignment !== 0) {
    return refusal(
      "offset-alignment",
      `${prefix}: offset ${offset} is not aligned for the copy: ${String(descriptor.format)}'s ${copyAlignment}-byte texel block requires an offset that is a multiple of ${copyAlignment}`,
      "offset",
    );
  }
  if (view !== null && offset % view.bytes !== 0) {
    return refusal(
      "view-alignment",
      `${prefix}: offset ${offset} is legal for the copy (${String(descriptor.format)}'s ${copyAlignment}-byte texel block accepts it) but not for an ${view.name} view (${view.bytes}-byte alignment); use an offset that is a multiple of ${view.bytes}, or read raw bytes`,
      "offset",
    );
  }

  const mipLevel = request.mipLevel ?? 0;
  if (!isU32(mipLevel)) {
    return refusal(
      "invalid-mip-level",
      `${prefix}: mipLevel must be a non-negative integer, got ${String(mipLevel)}`,
      "mipLevel",
    );
  }
  const mipCount = descriptor.mipLevelCount;
  if (!isCounter(mipCount) || mipCount < 1) {
    return refusal("invalid-source", `${prefix}: the texture has no valid mipLevelCount`, "mipLevelCount");
  }
  if (mipLevel >= mipCount) {
    return refusal(
      "range-out-of-bounds",
      `${prefix}: mipLevel ${mipLevel} is outside mipLevelCount ${mipCount}`,
      "mipLevel",
    );
  }

  const mip = mipExtent(descriptor.size, descriptor.dimension, mipLevel, info.blockWidth, info.blockHeight);
  if ("refuse" in mip) {
    return refusal("invalid-source", `${prefix}: the texture's descriptor has no valid mip extent`, "size");
  }
  const extent = mip.ok.physical;

  const origin = readOrigin(request.origin);
  if ("refuse" in origin) {
    return refusal("invalid-origin", `${prefix}: ${origin.refuse}`, "origin");
  }
  const o = origin.value;
  if (o.x > extent.width || o.y > extent.height || o.z > extent.depthOrArrayLayers) {
    return refusal(
      "range-out-of-bounds",
      `${prefix}: origin [${o.x}, ${o.y}, ${o.z}] is outside mip ${mipLevel} extent ${extent.width}x${extent.height}x${extent.depthOrArrayLayers}; pass an origin inside the mip`,
      "origin",
    );
  }

  let copySize = null;
  if (request.size !== undefined && request.size !== null) {
    const size = readExtent(request.size);
    if ("refuse" in size) {
      return refusal("invalid-size", `${prefix}: ${size.refuse}`, "size");
    }
    copySize = size.value;
  }

  // The host owns its staging layout, so it must choose WebGPU's legal row
  // stride: `copyTextureToBuffer` requires `bytesPerRow` to be a multiple of
  // 256 whenever the copy has more than one row or image. A single row/image
  // keeps the absence (the calculator normalizes its tight width for the
  // arithmetic); the returned `bytesPerRowPresent` tells the controller which
  // form reaches the GPU.
  const resolvedCopy = copySize ?? {
    width: extent.width - o.x,
    height: extent.height - o.y,
    depthOrArrayLayers: extent.depthOrArrayLayers - o.z,
  };
  const bytesInLastRow = resolvedCopy.width * info.bytesPerBlock;
  const multiRow = resolvedCopy.height > 1 || resolvedCopy.depthOrArrayLayers > 1;
  const bytesPerRow = multiRow ? roundUp256(bytesInLastRow) : undefined;
  const rowsPerImage = resolvedCopy.depthOrArrayLayers > 1 ? resolvedCopy.height : undefined;

  const write = {
    offset,
    origin: o,
    aspect: "all",
    mipLevel,
    ...(bytesPerRow === undefined ? {} : { bytesPerRow }),
    ...(rowsPerImage === undefined ? {} : { rowsPerImage }),
    ...(copySize === null ? {} : { size: copySize }),
  };
  const calc = calculateCopy(descriptor, write, Number.MAX_SAFE_INTEGER, CopyPolicy.textureToBuffer);
  if ("refuse" in calc) {
    return mapCalculatorRefusal(calc.refuse, {
      prefix,
      mipLevel,
      extent,
      origin: o,
      copySize,
    });
  }

  const layout = calc.ok;
  const copy = layout.copyExtent;
  if (copy.width === 0 || copy.height === 0 || copy.depthOrArrayLayers === 0) {
    return refusal(
      "empty-range",
      `${prefix}: copy extent ${copy.width}x${copy.height}x${copy.depthOrArrayLayers} is empty; a readback needs at least one texel`,
      "size",
    );
  }
  if (layout.requiredBytesInCopy === 0) {
    return refusal("empty-range", `${prefix}: the resolved copy has zero bytes`, "size");
  }

  const stagingSize = roundUp4(Math.max(4, layout.endOffset));
  const requestedBytes = stagingSize * members.length;
  const cap = byteCapRefusal(requestedBytes, members.length, prefix);
  if (cap) return cap;

  return {
    ok: {
      kind: "texture",
      name,
      pool,
      members,
      present: "texture",
      redraw,
      view,
      format: descriptor.format,
      dimension: descriptor.dimension,
      mipLevel,
      aspect,
      origin: { x: o.x, y: o.y, z: o.z },
      copyExtent: {
        width: copy.width,
        height: copy.height,
        depthOrArrayLayers: copy.depthOrArrayLayers,
      },
      bytesPerRow: layout.bytesPerRow,
      bytesPerRowPresent: bytesPerRow !== undefined,
      rowsPerImage: layout.rowsPerImage,
      rowsPerImagePresent: rowsPerImage !== undefined,
      requiredBytesInCopy: layout.requiredBytesInCopy,
      offset,
      endOffset: layout.endOffset,
      stagingSize,
      requestedBytes,
      verb,
    },
  };
}

/**
 * @param {object} source
 * @param {object} normalized
 */
function validateBuffer(source, request, normalized) {
  const { prefix, offset, view, redraw, members, pool } = normalized;
  const bufferSize = source.size;
  if (!isU32(bufferSize)) {
    return refusal("invalid-source", `${prefix}: the buffer has no byte size`, "size");
  }
  const usage = source.usage;
  if (!isU32(usage) || (usage & BUFFER_COPY_SRC) === 0) {
    return refusal(
      "missing-copy-src",
      `${prefix}: buffer was not created with copy-src usage (usage ${hex(usage)}, requires 0x4); readback never adds usage silently — recreate the buffer with copy-src`,
      "usage",
    );
  }

  if (offset > bufferSize) {
    return refusal(
      "range-out-of-bounds",
      `${prefix}: offset ${offset} is past the buffer size ${bufferSize}`,
      "offset",
    );
  }

  let size;
  if (request.size === undefined || request.size === null) {
    size = bufferSize - offset;
  } else {
    if (!isU32(request.size)) {
      return refusal(
        "invalid-size",
        `${prefix}: size must be a non-negative integer no greater than ${U32_MAX}, got ${String(request.size)}`,
        "size",
      );
    }
    size = request.size;
  }
  if (size === 0 || offset === bufferSize) {
    return refusal(
      "empty-range",
      `${prefix}: offset ${offset} with size ${size} is empty; a readback needs at least one byte`,
      "size",
    );
  }
  if (offset + size > bufferSize) {
    return refusal(
      "range-out-of-bounds",
      `${prefix}: offset ${offset} + size ${size} = ${offset + size} bytes exceeds buffer size ${bufferSize}; pass a smaller size`,
      "size",
    );
  }
  if (offset % 4 !== 0) {
    return refusal(
      "offset-alignment",
      `${prefix}: offset ${offset} is not aligned for the copy: copyBufferToBuffer is 4-byte aligned, so the source offset must be a multiple of 4`,
      "offset",
    );
  }
  if (size % 4 !== 0) {
    return refusal(
      "size-alignment",
      `${prefix}: size ${size} is not aligned for the copy: copyBufferToBuffer requires a 4-byte multiple, so pass a size that is a multiple of 4`,
      "size",
    );
  }
  if (view !== null && offset % view.bytes !== 0) {
    return refusal(
      "view-alignment",
      `${prefix}: offset ${offset} is legal for the copy (4-byte buffer copies accept it) but not for an ${view.name} view (${view.bytes}-byte alignment); use an offset that is a multiple of ${view.bytes}, or read raw bytes`,
      "offset",
    );
  }

  const stagingSize = roundUp4(Math.max(4, size));
  const requestedBytes = stagingSize * members.length;
  const cap = byteCapRefusal(requestedBytes, members.length, prefix);
  if (cap) return cap;

  return {
    ok: {
      kind: "buffer",
      name: source.name,
      pool,
      members,
      present: "buffer",
      redraw,
      view,
      bufferOffset: offset,
      size,
      endOffset: offset + size,
      stagingSize,
      requestedBytes,
      verb: normalized.verb,
    },
  };
}

/**
 * Map the shared calculator's refusal onto the readback vocabulary. The
 * calculator owns the range arithmetic; this function only chooses the code
 * and writes a message that names the request's own origin/size/extent.
 *
 * @param {{code: string, field: string, actual: number, limit: number}} refuse
 * @param {object} context
 */
function mapCalculatorRefusal(refuse, context) {
  const { prefix, mipLevel, extent, origin, copySize } = context;
  switch (refuse.code) {
    case "origin-out-of-bounds":
      return refusal(
        "range-out-of-bounds",
        `${prefix}: origin [${origin.x}, ${origin.y}, ${origin.z}] is outside mip ${mipLevel} extent ${extent.width}x${extent.height}x${extent.depthOrArrayLayers}; pass an origin inside the mip`,
        "origin",
      );
    case "extent-out-of-bounds": {
      const size = copySize ?? { width: 0, height: 0, depthOrArrayLayers: 0 };
      return refusal(
        "range-out-of-bounds",
        `${prefix}: size [${size.width}, ${size.height}, ${size.depthOrArrayLayers}] at origin [${origin.x}, ${origin.y}, ${origin.z}] ends outside mip ${mipLevel} extent ${extent.width}x${extent.height}x${extent.depthOrArrayLayers}; pass a smaller size or origin`,
        "size",
      );
    }
    case "mip-out-of-range":
      return refusal(
        "range-out-of-bounds",
        `${prefix}: mipLevel ${refuse.actual} is outside mipLevelCount ${refuse.limit}`,
        "mipLevel",
      );
    case "missing-copy-src":
      return refusal(
        "missing-copy-src",
        `${prefix}: texture was not created with copy-src usage; readback never adds usage silently`,
        "usage",
      );
    case "multisampled-destination":
      return refusal(
        "unreadable-multisampled-format",
        `${prefix}: sampleCount ${refuse.actual}; only single-sampled textures can be copied`,
        "sampleCount",
      );
    case "invalid-aspect":
      return refusal(
        "unreadable-depth-format",
        `${prefix}: the format's aspect cannot be read back to a buffer; use a colour texture`,
        "aspect",
      );
    case "partial-depth-stencil-write":
      return refusal(
        "unreadable-depth-format",
        `${prefix}: depth/stencil textures cannot be read back through the generic copy path; use a colour texture`,
        "format",
      );
    case "buffer-offset-alignment":
      return refusal(
        "offset-alignment",
        `${prefix}: offset ${refuse.actual} is not a multiple of the copy alignment ${refuse.limit}`,
        "offset",
      );
    default:
      return refusal(
        "invalid-request",
        `${prefix}: the copy layout refused (${refuse.code} — ${refuse.field}/${refuse.actual}/${refuse.limit})`,
        refuse.field,
      );
  }
}

/**
 * @param {number} requestedBytes
 * @param {number} memberCount
 * @param {string} prefix
 * @returns {{refuse: object}|null}
 */
function byteCapRefusal(requestedBytes, memberCount, prefix) {
  if (requestedBytes <= READBACK_LIMITS.requestBytes) return null;
  const across = memberCount === 1 ? "" : ` across ${memberCount} members`;
  return refusal(
    "readback-byte-cap",
    `${prefix}: requested ${requestedBytes} bytes${across} exceeds the ${READBACK_LIMITS.requestBytes}-byte per-request readback cap; read a smaller region or a lower mip`,
    "size",
  );
}

/**
 * @param {unknown} value
 * @returns {{value: {x: number, y: number, z: number}}|{refuse: string}}
 */
function readOrigin(value) {
  if (value === undefined || value === null) return { value: { x: 0, y: 0, z: 0 } };
  if (!Array.isArray(value) && !ArrayBuffer.isView(value)) {
    return { refuse: "origin must be an array of 0-3 numbers" };
  }
  const source = /** @type {ArrayLike<unknown>} */ (value);
  if (source.length > 3) return { refuse: "origin must have at most 3 members" };
  const values = Array.from(source);
  for (const member of values) {
    if (!isU32(member)) return { refuse: `origin members must be non-negative integers, got ${String(member)}` };
  }
  const numbers = /** @type {number[]} */ (values);
  return { value: { x: numbers[0] ?? 0, y: numbers[1] ?? 0, z: numbers[2] ?? 0 } };
}

/**
 * @param {unknown} value
 * @returns {{value: {width: number, height: number, depthOrArrayLayers: number}}|{refuse: string}}
 */
function readExtent(value) {
  if (!Array.isArray(value) && !ArrayBuffer.isView(value)) {
    return { refuse: "size must be an array of 1-3 numbers" };
  }
  const source = /** @type {ArrayLike<unknown>} */ (value);
  if (source.length < 1 || source.length > 3) {
    return { refuse: "size must have 1-3 members" };
  }
  const values = Array.from(source);
  for (const member of values) {
    if (!isU32(member)) return { refuse: `size members must be non-negative integers, got ${String(member)}` };
  }
  const numbers = /** @type {number[]} */ (values);
  return {
    value: {
      width: numbers[0],
      height: numbers[1] ?? 1,
      depthOrArrayLayers: numbers[2] ?? 1,
    },
  };
}

/** @param {unknown} value */
function hex(value) {
  return typeof value === "number" ? `0x${value.toString(16)}` : String(value);
}

/**
 * The message of an arbitrary thrown value. A thrown string, a rejected
 * `{message}` and a real Error all reach the refusal wording without a cast.
 * @param {unknown} value
 */
function causeMessage(value) {
  if (value instanceof Error) return value.message;
  if (value && typeof value === "object" && "message" in value) {
    return String(/** @type {{message: unknown}} */ (value).message);
  }
  return String(value);
}

/**
 * The documented device-loss shape: `PngineGPUError` with
 * `source: "device-lost"`. Kept beside the readback codes rather than inventing
 * a second loss vocabulary.
 * @param {string} message
 * @param {number} [requestId]
 * @param {string} [operation]
 */
function deviceLostError(message, requestId, operation) {
  return new PngineGPUError(message, {
    source: "device-lost",
    code: "device-lost",
    requestId,
    operation,
  });
}

// ── the async controller (fake-device contract) ─────────────────────────────

/**
 * The async readback controller. `device` is the only WebGPU surface it
 * touches; `resolve(kind, name)` supplies the dispatcher's source facts
 * (`{kind, name, pool, handles, descriptor|size, usage}`); `draw` performs one
 * ordered draw + submit for `redraw:true`; `onResult` is an optional delivery
 * callback; `onError` receives async failures (map/callback/draw/loss).
 *
 * The controller never touches a frame scheduler: a read is a one-off copy
 * and submit at the point it was issued. It does not write a frame program,
 * a uniform, or a draw list.
 *
 * @param {{
 *   device?: object,
 *   resolve?: (kind: "texture"|"buffer", name: string) => object|null,
 *   draw?: (context: {frameCounter?: number}) => unknown,
 *   onResult?: (result: object|object[]) => unknown,
 *   onError?: (error: Error) => void,
 * }} [options]
 */
export function createReadback(options = {}) {
  const { device } = options;
  if (!device || typeof device.createBuffer !== "function" || typeof device.createCommandEncoder !== "function") {
    throw new TypeError("createReadback: a WebGPU device with createBuffer/createCommandEncoder is required");
  }
  const resolveSource = options.resolve ?? (() => null);
  const draw = options.draw ?? null;
  const onResult = options.onResult ?? null;
  const onError = options.onError ?? null;

  /** @type {Map<number, object>} */
  const pending = new Map();
  let pendingBytes = 0;
  let nextId = 0;
  let generation = 0;
  let destroyed = false;
  /** @type {{message?: string, reason?: string}|null} */
  let lostInfo = null;

  /** @param {Error} error */
  function report(error) {
    if (typeof onError !== "function") return;
    try {
      onError(error);
    } catch {
      // A host error listener that throws cannot turn a delivered refusal
      // into a second failure; the request itself has already settled.
    }
  }

  /**
   * @param {string} code
   * @param {string} message
   * @param {object} [extra]
   */
  function fail(code, message, extra = {}) {
    return new PngineReadbackError(code, message, extra);
  }

  /** @param {object} record */
  function live(record) {
    return !record.cancelled && !destroyed && record.generation === generation;
  }

  /** @param {object} record @param {string} action */
  function staleError(record, action) {
    const verb = record.request.verb;
    return fail(
      "readback-stale",
      `${verb} '${record.name}': readback request ${record.id} was still pending when the ${action}; its late map result was released and refused rather than delivered`,
      { requestId: record.id, operation: verb },
    );
  }

  /**
   * Reject every pending request. Pending staging cleanup is the in-flight
   * `issue`'s job: the request promise settles now, and the late map, if any,
   * is unmapped when it resolves.
   *
   * @param {"dispatcher was destroyed"|"dispatcher reloaded"} action
   */
  function invalidate(action) {
    generation++;
    const records = [...pending.values()];
    pending.clear();
    pendingBytes = 0;
    for (const record of records) {
      record.cancelled = true;
      record.reject(staleError(record, action));
    }
    return records.length;
  }

  /** @param {{message?: string, reason?: string}|null|undefined} info */
  function failAllLost(info) {
    lostInfo = info ?? {};
    generation++;
    const records = [...pending.values()];
    pending.clear();
    pendingBytes = 0;
    for (const record of records) {
      record.cancelled = true;
      const verb = record.request.verb;
      const error = deviceLostError(
        `${verb} '${record.name}': GPU device lost during readback: ${info?.message || info?.reason || "unknown"}`,
        record.id,
        verb,
      );
      record.reject(error);
      report(error);
    }
  }

  if (device.lost && typeof device.lost.then === "function") {
    device.lost.then(failAllLost, () => {
      // The promise rejecting is itself a loss signal on some backends; the
      // next read will surface a map failure rather than hang.
    });
  }

  /**
   * @param {string} code
   * @param {string} message
   * @param {object} record
   * @param {object} [extra]
   */
  function asyncFailure(code, message, record, extra = {}) {
    return fail(code, message, { requestId: record.id, operation: record.request.verb, ...extra });
  }

  /** @param {object} record @param {unknown} cause */
  function mapFailure(record, cause) {
    // The spec lets a lost device reject mapAsync before (or without) the
    // separate `device.lost` promise settling in the same turn. Treat that
    // rejection as the same documented loss, not a generic map fault, and
    // settle every pending read with it.
    if (lostInfo !== null || (cause instanceof Error && /device .*lost|lost.*device/i.test(cause.message))) {
      failAllLost(lostInfo ?? { message: causeMessage(cause) });
      return deviceLostError(
        `${record.request.verb} '${record.name}': GPU device lost during readback: ${causeMessage(cause)}`,
        record.id,
        record.request.verb,
      );
    }
    return asyncFailure(
      "readback-map-failed",
      `${record.request.verb} '${record.name}': mapAsync/getMappedRange failed: ${causeMessage(cause)}`,
      record,
      { cause },
    );
  }

  /** @param {object} record @param {unknown} cause */
  function callbackFailure(record, cause) {
    return asyncFailure(
      "readback-callback",
      `${record.request.verb} '${record.name}': the result callback threw: ${causeMessage(cause)}`,
      record,
      { cause },
    );
  }

  /** @param {object} record @param {unknown} cause */
  function drawFailure(record, cause) {
    return asyncFailure(
      "readback-draw-failed",
      `${record.request.verb} '${record.name}': the ordered draw failed: ${causeMessage(cause)}`,
      record,
      { cause },
    );
  }

  /** @param {object[]} buffers */
  function unmapAll(buffers) {
    for (const buffer of buffers) {
      try {
        if (buffer.mapState === "mapped") buffer.unmap?.();
      } catch {
        // The mapping is no longer ours to release; the request has already
        // settled with the map failure that caused this path.
      }
    }
  }

  /**
   * @param {object} record
   * @returns {Promise<void>}
   */
  async function issue(record) {
    const staging = [];
    try {
      if (record.request.redraw) {
        try {
          await draw?.({ frameCounter: record.request.frameCounter });
        } catch (cause) {
          throw drawFailure(record, cause);
        }
        if (!live(record)) throw staleError(record, "dispatcher was reloaded");
      }

      const commandBuffers = [];
      for (let index = 0; index < record.handles.length; index++) {
        const buffer = device.createBuffer({
          size: record.request.stagingSize,
          usage: STAGING_USAGE,
          label: `readback '${record.name}' member ${record.request.members[index]}`,
        });
        staging.push(buffer);
        const encoder = device.createCommandEncoder();
        if (record.kind === "texture") {
          const destination = { buffer, offset: record.request.offset };
          if (record.request.bytesPerRowPresent) destination.bytesPerRow = record.request.bytesPerRow;
          if (record.request.rowsPerImagePresent) destination.rowsPerImage = record.request.rowsPerImage;
          encoder.copyTextureToBuffer(
            {
              texture: record.handles[index],
              mipLevel: record.request.mipLevel,
              origin: [
                record.request.origin.x,
                record.request.origin.y,
                record.request.origin.z,
              ],
              aspect: record.request.aspect,
            },
            destination,
            [
              record.request.copyExtent.width,
              record.request.copyExtent.height,
              record.request.copyExtent.depthOrArrayLayers,
            ],
          );
        } else {
          encoder.copyBufferToBuffer(
            record.handles[index],
            record.request.bufferOffset,
            buffer,
            0,
            record.request.size,
          );
        }
        commandBuffers.push(encoder.finish());
      }

      if (!live(record)) throw staleError(record, "dispatcher was reloaded");
      device.queue.submit(commandBuffers);

      const results = [];
      for (let index = 0; index < staging.length; index++) {
        const buffer = staging[index];
        try {
          await buffer.mapAsync(MAP_READ_MODE, 0, record.request.stagingSize);
        } catch (cause) {
          throw mapFailure(record, cause);
        }
        if (!live(record)) throw staleError(record, "dispatcher was reloaded");
        let mapped;
        try {
          mapped = buffer.getMappedRange(0, record.request.stagingSize);
        } catch (cause) {
          throw mapFailure(record, cause);
        }
        const start = record.kind === "texture" ? record.request.offset : 0;
        const length =
          record.kind === "texture"
            ? record.request.endOffset - record.request.offset
            : record.request.size;
        let bytes;
        try {
          bytes = new Uint8Array(mapped, start, length).slice();
        } catch (cause) {
          throw mapFailure(record, cause);
        }
        results.push(resultFor(record, index, bytes));
      }

      if (!live(record)) throw staleError(record, "dispatcher was reloaded");
      unmapAll(staging);

      const value = results.length === 1 ? results[0] : results;
      if (typeof onResult === "function") {
        let delivered;
        try {
          delivered = onResult(value);
        } catch (cause) {
          throw callbackFailure(record, cause);
        }
        // A callback that returns a rejected promise has already received the
        // bytes; its failure reaches onError rather than silently becoming an
        // unhandled rejection. The request itself has settled synchronously
        // against the queue point above.
        if (delivered && typeof (/** @type {{then?: unknown}} */ (delivered).then) === "function") {
          Promise.resolve(delivered).catch((cause) => report(callbackFailure(record, cause)));
        }
      }
      if (live(record) && pending.get(record.id) === record) {
        record.resolve(value);
      }
    } catch (error) {
      if (!record.cancelled && pending.get(record.id) === record) {
        const normalized =
          error instanceof PngineReadbackError
            ? error
            : error instanceof Error && error.name === "PngineGPUError"
              ? error
              : asyncFailure(
                  "readback-gpu-failed",
                  `${record.request.verb} '${record.name}': the GPU readback failed: ${causeMessage(error)}`,
                  record,
                  { cause: error },
                );
        record.reject(normalized);
        report(normalized);
      }
    } finally {
      unmapAll(staging);
      for (const buffer of staging) {
        try {
          buffer.destroy?.();
        } catch {
          // destroy() is best-effort release; the map/unmap contract has
          // already settled the request.
        }
      }
      if (pending.delete(record.id)) pendingBytes -= record.request.requestedBytes;
    }
  }

  /**
   * @param {object} record
   * @param {number} index
   * @param {Uint8Array} bytes
   */
  function resultFor(record, index, bytes) {
    const request = record.request;
    const base = {
      id: record.id,
      kind: record.kind,
      name: record.name,
      pool: request.pool,
      poolIndex: request.members[index],
      redraw: request.redraw,
      view: request.view,
      bytes,
      stagingSize: request.stagingSize,
      requestedBytes: request.requestedBytes,
    };
    if (record.kind === "buffer") {
      return {
        ...base,
        bufferOffset: request.bufferOffset,
        size: request.size,
        endOffset: request.endOffset,
      };
    }
    return {
      ...base,
      format: request.format,
      dimension: request.dimension,
      mipLevel: request.mipLevel,
      aspect: request.aspect,
      origin: request.origin,
      copyExtent: request.copyExtent,
      bytesPerRow: request.bytesPerRow,
      bytesPerRowPresent: request.bytesPerRowPresent,
      rowsPerImage: request.rowsPerImage,
      rowsPerImagePresent: request.rowsPerImagePresent,
      requiredBytesInCopy: request.requiredBytesInCopy,
      offset: request.offset,
      endOffset: request.endOffset,
    };
  }

  /**
   * @param {"texture"|"buffer"} kind
   * @param {string} name
   * @param {object|undefined|null} request
   * @returns {Promise<object|object[]>}
   */
  function requestKind(kind, name, request) {
    const verb = kind === "buffer" ? "readBuffer" : "readTexture";
    if (typeof name !== "string" || name.length === 0) {
      return Promise.reject(fail("invalid-name", `${verb}: the source name must be a nonempty string`, { operation: verb }));
    }
    if (destroyed) {
      return Promise.reject(
        fail(
          "readback-destroyed",
          `${verb} '${name}': this readback controller was destroyed; create a new one for a new dispatcher`,
          { operation: verb },
        ),
      );
    }
    if (lostInfo !== null) {
      return Promise.reject(
        deviceLostError(
          `${verb} '${name}': GPU device lost during readback: ${lostInfo.message || lostInfo.reason || "unknown"}`,
          undefined,
          verb,
        ),
      );
    }

    let source;
    try {
      source = resolveSource(kind, name);
    } catch (cause) {
      return Promise.reject(
        fail("readback-resolve-failed", `${verb} '${name}': source resolution failed: ${causeMessage(cause)}`, {
          cause,
          operation: verb,
        }),
      );
    }

    const validated = validateReadbackRequest(source, request, { kind, name });
    if ("refuse" in validated) {
      return Promise.reject(
        fail(validated.refuse.code, validated.refuse.message, { operation: verb }),
      );
    }
    const normalized = validated.ok;

    if (normalized.redraw && typeof draw !== "function") {
      return Promise.reject(
        fail(
          "no-draw-callback",
          `${verb} '${name}': redraw:true asks for one ordered draw, but this controller has no draw callback; pass redraw:false or create it with a draw function`,
          { operation: verb },
        ),
      );
    }
    if (pending.size >= READBACK_LIMITS.pendingRequests) {
      return Promise.reject(
        fail(
          "readback-pending-limit",
          `${verb} '${name}': ${pending.size} readback requests are already pending (cap ${READBACK_LIMITS.pendingRequests}); await one before issuing another`,
          { operation: verb },
        ),
      );
    }
    if (pendingBytes + normalized.requestedBytes > READBACK_LIMITS.pendingBytes) {
      return Promise.reject(
        fail(
          "readback-pending-byte-cap",
          `${verb} '${name}': ${pendingBytes} pending bytes + ${normalized.requestedBytes} requested would exceed the ${READBACK_LIMITS.pendingBytes}-byte pending readback cap; await a pending read before issuing another`,
          { operation: verb },
        ),
      );
    }

    const handles = [];
    const list = Array.isArray(source.handles) ? source.handles : source.handle ? [source.handle] : null;
    if (list === null) {
      return Promise.reject(
        fail(
          "invalid-source",
          `${verb} '${name}': the source has no GPU handle; a resolved readback source needs handles[member]`,
          { operation: verb },
        ),
      );
    }
    for (const member of normalized.members) {
      if (list[member] === undefined || list[member] === null) {
        return Promise.reject(
          fail(
            "invalid-source",
            `${verb} '${name}': the source has no GPU handle for member ${member}`,
            { operation: verb },
          ),
        );
      }
      handles.push(list[member]);
    }

    const id = ++nextId;
    /** @type {object} */
    const record = {
      id,
      kind,
      name,
      request: normalized,
      handles,
      generation,
      cancelled: false,
      resolve: null,
      reject: null,
    };
    pendingBytes += normalized.requestedBytes;
    const promise = new Promise((resolvePromise, rejectPromise) => {
      record.resolve = resolvePromise;
      record.reject = rejectPromise;
    });
    pending.set(id, record);
    // The issue path settles through record.resolve/reject; this catch only
    // protects against a programming error inside it, never a host refusal.
    issue(record).catch((error) => {
      if (!record.cancelled && pending.get(record.id) === record) {
        record.reject(error);
        report(error);
      }
    });
    return promise;
  }

  return {
    /**
     * Read a texture by the payload's SJON name. Resolves with one result, or
     * an array in member order when `poolIndex` is omitted on a pooled source.
     */
    readTexture(name, request) {
      return requestKind("texture", name, request);
    },
    /** Read a buffer by the payload's SJON name. */
    readBuffer(name, request) {
      return requestKind("buffer", name, request);
    },
    /** Release pending requests; late maps refuse rather than deliver. */
    destroy() {
      if (destroyed) return 0;
      destroyed = true;
      return invalidate("dispatcher was destroyed");
    },
    /** Drop the current generation without disabling the controller. */
    reload() {
      return invalidate("dispatcher reloaded");
    },
    /** `{count, bytes}` of requests that have not settled yet. */
    pending() {
      return { count: pending.size, bytes: pendingBytes };
    },
  };
}
