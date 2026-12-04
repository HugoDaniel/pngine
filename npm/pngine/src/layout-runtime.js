/**
 * VGPU-06 Task 4 — the runtime bridge from a payload's general layout block to
 * `setUniform`'s queue bytes.
 *
 * The block itself is decoded by `layout-block.js`; the value bytes are packed
 * by `layout-pack.js`. This module joins them to the three host-side tables the
 * dispatcher already keeps:
 *
 *   • the parsed block (binding rows keyed by module/variable/group/binding);
 *   • the legacy binding rows (`{bufferId, group, binding}`), which are the
 *     only bridge from a SJON buffer name to a layout binding when a payload
 *     has no identity row for the path (e.g. a leaf past the legacy 64 KiB
 *     offset limit);
 *   • the buffer-name map (`<buffer> → {id, pool}`), which supplies the
 *     destination and pool policy for a layout-only `<buffer>:<path>` write.
 *
 * Compatibility policy:
 *
 *   - no block → the dispatcher keeps `uniformToTypedArray`, byte for byte;
 *   - a block-bearing payload → every resolved path packs through
 *     `packValidated` using the block's type node. There is no legacy fallback
 *     for a path the block describes;
 *   - a path the block reports unsupported refuses with the packer's code (and
 *     the unknown wire tag when it has one), never f32;
 *   - a torn block refuses every non-control write instead of trusting the
 *     legacy record.
 *
 * No GPU call happens here: `packThroughLayouts` returns bytes, the dispatcher
 * writes them. A leaf returns its natural value bytes (vec3f is 12, not its
 * 16-byte slot), so a partial-leaf write is preserved.
 */

import {
  LAYOUT_ABSENT,
  LAYOUT_UNSUPPORTED,
  LAYOUT_VALID,
  parseUniformLayouts,
} from "./layout-block.js";
import { packValidated } from "./layout-pack.js";

export { LAYOUT_ABSENT, LAYOUT_VALID };

const UT_UNKNOWN = 255;

const malformedMessage = (layouts, name) =>
  `setUniform: cannot pack '${name}': the payload's layout metadata is ` +
  `${layouts.state === LAYOUT_UNSUPPORTED ? "an unsupported version" : "unreadable"} ` +
  `(${layouts.reason}); recompile it with this pngine, or run it on a runtime that matches the payload`;

const unsupportedMessage = (layout, name) =>
  `setUniform: '${name}' cannot be packed: the payload's layout reports an ` +
  `unsupported kind (wire tag ${layout.wireKind ?? 6}); use writeBuffer for an explicit byte contract`;

const mismatchMessage = (name) =>
  `setUniform: '${name}' resolves to a destination the payload's layout block ` +
  `does not describe; refusing rather than packing it with legacy records`;

const ambiguousMessage = (name) =>
  `setUniform: '${name}' matches more than one binding in the payload's layout block; ` +
  `use writeBuffer for an explicit destination`;

const rangeMessage = (name, k, count) =>
  `setUniform: '${name}' poolIndex ${k} is out of range for a pool of ${count}`;

const activeMessage = (name) =>
  `setUniform: '${name}' poolIndex "active" needs getFrameCounter, which this embedded executor predates`;

const notPooledMessage = (name) => `setUniform: '${name}' is not pooled (poolIndex given)`;

/** @param {object} binding @returns {string} */
const bindingKey = (binding) =>
  `${binding.module}\x00${binding.variable}\x00${binding.group}\x00${binding.binding}`;

/**
 * Parse the block and index its bindings. The returned object carries every
 * field of `parseUniformLayouts` plus:
 *
 *   byBinding: Map<module\0variable\0group\0binding, index>
 *   bindings:  the block's binding rows
 *   legacyBindings: `{bufferId, group, binding}` rows from parseUniformTable
 *
 * @param {Uint8Array} bytecode
 * @param {{start:number,end:number,hasIdentity?:boolean,bindings?:object[]}|null} context
 * @returns {object}
 */
export function createUniformLayouts(bytecode, context) {
  if (!context) return { state: LAYOUT_ABSENT };
  const parsed = parseUniformLayouts(bytecode, context);
  if (parsed.state !== LAYOUT_VALID) return parsed;

  const byBinding = new Map();
  for (let index = 0; index < parsed.block.bindings.length; index++) {
    byBinding.set(bindingKey(parsed.block.bindings[index]), index);
  }
  return {
    ...parsed,
    bindings: parsed.block.bindings,
    legacyBindings: context.bindings ?? [],
    byBinding,
  };
}

/**
 * Block bindings that a legacy binding row connects to `bufferId`. A pooled
 * buffer's members share the layout binding; the legacy row carries the base
 * id the compiler emitted for it.
 *
 * @param {object} layouts
 * @param {number} bufferId
 * @returns {number[]}
 */
function bindingsForBuffer(layouts, bufferId) {
  const out = new Set();
  for (const row of layouts.legacyBindings) {
    if (row.bufferId !== bufferId) continue;
    for (let index = 0; index < layouts.bindings.length; index++) {
      const binding = layouts.bindings[index];
      if (binding.group === row.group && binding.binding === row.binding) out.add(index);
    }
  }
  return [...out];
}

/**
 * The layout node at `path` below one binding. A non-struct binding root has a
 * single identity "field" whose path is the binding variable's own name (the
 * compiler's flattened spelling), so that spelling and the empty root path
 * both select the root node. A real struct member with that name wins.
 *
 * @param {object} layouts
 * @param {number} index
 * @param {string} path
 * @returns {object|null}
 */
function layoutAt(layouts, index, path) {
  const block = layouts.block;
  const exact = block.resolvePath(index, path);
  if (exact) return block.layoutAt(index, path);
  const binding = layouts.bindings[index];
  if (path === "" || path === binding.variable) return block.layoutAt(index, "");
  return null;
}

/**
 * The layout node for an already-resolved dispatcher target.
 *
 * @param {object} layouts
 * @param {object} target - a resolver target (carries path/module for the
 *   identity route; a legacy target carries only its buffer id)
 * @param {string} name - the caller's spelling, for diagnostics and the path
 *   fallback on a bare legacy record
 * @returns {{ok:true,layout:object}|{ok:false,code:string,message:string}|null}
 */
export function layoutForTarget(layouts, target, name) {
  if (!layouts || layouts.state === LAYOUT_ABSENT) return null;
  if (layouts.state !== LAYOUT_VALID) {
    return { ok: false, code: "malformed-layout", message: malformedMessage(layouts, name) };
  }

  let candidates;
  if (target.module !== undefined && target.bindingVariable !== undefined) {
    const index = layouts.byBinding.get(
      `${target.module}\x00${target.bindingVariable}\x00${target.group}\x00${target.binding}`,
    );
    candidates = index === undefined ? [] : [index];
  } else {
    candidates = bindingsForBuffer(layouts, target.bufferId);
  }

  let path = target.path;
  if (path === undefined) {
    if (typeof name === "string" && name.includes(":")) path = name.slice(name.indexOf(":") + 1);
    else if (typeof name === "string") path = name;
    else path = "";
  }

  const found = [];
  for (const index of candidates) {
    const layout = layoutAt(layouts, index, path);
    if (layout) found.push({ index, layout });
  }
  if (found.length === 1) return { ok: true, layout: found[0].layout };
  if (found.length > 1) return { ok: false, code: "ambiguous", message: ambiguousMessage(name) };
  return { ok: false, code: "layout-metadata-mismatch", message: mismatchMessage(name) };
}

/**
 * The member ids one qualified layout write selects, or the refusal that stops
 * it. Mirrors the resolver's qualified-pool policy for a name the identity
 * block does not carry.
 * @returns {{ok:true,members:number[]}|{ok:false,code:string,message:string}}
 */
function selectMembers(name, base, pool, poolIndex, counter) {
  if (pool <= 0) pool = 1;
  if (poolIndex === undefined) {
    return { ok: true, members: Array.from({ length: pool }, (_, k) => base + k) };
  }
  if (poolIndex === "active") {
    if (counter === undefined) {
      return { ok: false, code: "pool-active", message: activeMessage(name) };
    }
    return { ok: true, members: [base + (counter % pool)] };
  }
  if (poolIndex >= pool) {
    return { ok: false, code: "pool-range", message: rangeMessage(name, poolIndex, pool) };
  }
  return { ok: true, members: [base + poolIndex] };
}

/**
 * Resolve a qualified `<buffer>:<path>` name from the block when the identity
 * block has no row for it (old identity-less layout payloads, and a binding
 * root at path ""). Returns null when the payload does not describe the path,
 * so the caller can keep its normal unknown-name refusal. A conflict is a
 * typed refusal, never a guess.
 *
 * @param {object|null} layouts
 * @param {string} name
 * @param {number|"active"|undefined} poolIndex
 * @param {number|undefined} counter
 * @param {Map<string,{id:number,pool:number}>|null} buffers
 * @returns {object|null}
 */
export function resolveLayoutTarget(layouts, name, poolIndex, counter, buffers) {
  if (!layouts || layouts.state === LAYOUT_ABSENT || typeof name !== "string") return null;
  if (layouts.state !== LAYOUT_VALID) {
    return { ok: false, code: "malformed-layout", message: malformedMessage(layouts, name) };
  }
  const colon = name.indexOf(":");
  if (colon < 0) return null;
  const bufferName = name.slice(0, colon);
  const path = name.slice(colon + 1);
  const entry = buffers?.get(bufferName);
  if (!entry) return null;

  // A payload can carry a layout binding with NO legacy binding row at all:
  // every field of the binding was dropped from the 64 KiB table, so the wire
  // kept neither its buffer id nor its group/binding bridge. When the payload
  // has exactly one named buffer and exactly one layout binding, their pairing
  // is unambiguous; anything richer is refused rather than guessed.
  let candidates = bindingsForBuffer(layouts, entry.id);
  if (candidates.length === 0 && layouts.bindings.length === 1 && buffers?.size === 1) {
    candidates = [0];
  }

  const found = [];
  for (const index of candidates) {
    const layout = layoutAt(layouts, index, path);
    if (layout) found.push({ index, layout });
  }
  if (found.length === 0) return null;
  if (found.length > 1) {
    return { ok: false, code: "ambiguous", message: ambiguousMessage(name) };
  }

  const pool = entry.pool || 1;
  const selected = selectMembers(name, entry.id, pool, poolIndex, counter);
  if (!selected.ok) return selected;
  if (poolIndex !== undefined && pool === 1) {
    return { ok: false, code: "not-pooled", message: notPooledMessage(name) };
  }

  const binding = layouts.bindings[found[0].index];
  const layout = found[0].layout;
  return {
    ok: true,
    target: {
      name,
      control: false,
      bufferId: selected.members[0],
      members: selected.members,
      offset: layout.offset,
      size: layout.size,
      type: UT_UNKNOWN,
      elemCount: 0,
      pool,
      buffer: bufferName,
      path,
      qualifiedName: name,
      module: binding.module,
      bindingVariable: binding.variable,
      group: binding.group,
      binding: binding.binding,
      layout,
    },
  };
}

/**
 * Pack one target through the block. Returns the bytes to write at
 * `target.offset`, or a typed refusal that writes nothing.
 *
 * Every layout this function reaches was materialised by a `LAYOUT_VALID`
 * block parse, whose one-time validation proves the packer's invariants; that
 * is why the internal `packValidated` entry may skip re-validation.
 *
 * @param {object|null} layouts
 * @param {object} target
 * @param {string} name
 * @param {unknown} value
 * @returns {{ok:true,bytes:Uint8Array}|{ok:false,code:string,message:string}}
 */
export function packThroughLayouts(layouts, target, name, value) {
  /** @type {{ok:true,layout:object}|{ok:false,code:string,message:string}|null} */
  const found = target.layout ? { ok: true, layout: target.layout } : layoutForTarget(layouts, target, name);
  if (!found) return { ok: false, code: "layout-metadata-mismatch", message: mismatchMessage(name) };
  if (!found.ok) return found;

  const layout = found.layout;
  if (layout.kind === "unsupported") {
    return { ok: false, code: "unsupported", message: unsupportedMessage(layout, name) };
  }

  const packed = packValidated(layout, value);
  if (!packed.ok) {
    return {
      ok: false,
      code: packed.code,
      message: `setUniform: '${name}' could not be packed through the payload's layout: ${packed.message}`,
    };
  }
  return { ok: true, bytes: packed.bytes };
}
