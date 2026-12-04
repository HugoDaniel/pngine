/**
 * VGPU-06 Task 3 — the host-only general layout block in the uniform table's
 * tail.
 *
 * The encoding was selected by measurement before this reader existed. Over
 * the complete real example corpus (215 documents, 410 binding roots), the
 * full instance tree measured 97,428 B and the deduplicated type-node table
 * 58,144 B; the table wins by 39,284 B, so it is the wire. See
 * `docs/plans/vgpu/06-general-layout-packing.md` and
 * `tests/fixtures/layout/block-sizes.json` (schema 2) for both corpora, the
 * no-threshold selection rule, and the B offset contract. The wire format is
 * the same one `src/bytecode/layout_section.zig` writes and every offset below
 * matches that module.
 *
 * Since VGPU-06 Task 4 the runtime imports this reader through
 * `layout-runtime.js`: a payload with flag bit 9 packs every non-control
 * `setUniform` through the block's type nodes instead of the legacy converter.
 * The reader still duplicates the legacy uniform cursor walk rather than
 * importing `gpu.js`: `gpu.js` is on a production source-size ceiling, and this
 * reader only needs where the known tail blocks stop — never their fields or
 * the string table.
 *
 * ## Placement
 *
 * Header flag bit 9 (`0x200`) marks the block. It sits inside the uniform
 * section, after the legacy name blocks and after the identity block when
 * present. The start is the identity block's end, or the legacy parser's
 * cursor when the identity flag is clear. Its own declared length bounds it;
 * an old payload (flag clear) reports "absent" and every existing path is
 * untouched. The shipping executor never reads it.
 *
 * ## Layout (little-endian)
 *
 * ```
 * Header 16: magic "PNLB", version u8 (1), flags u8 (0),
 *            type_count u16, leaf_count u16, binding_count u16,
 *            section_length u32
 * Type 36:   kind u8, scalar_kind u8, flags u8 (bit0 runtimeSized), width u8,
 *            member_count u16, type_name_id u16, size u32, align u32,
 *            stride u32 (0 none), count u32 (0 none), columns u8, rows u8,
 *            attr_align u16 (0 none), attr_size u32 (0 none),
 *            element_type u16 (0xffff none), first_member u16 (0xffff none)
 * Member 8:  name_id u16, type_node u16, offset u32 (relative to parent)
 * Leaf 8:    binding_index u16, type_node u16, offset u32 (absolute)
 * Binding 12: module_id u16, variable_id u16, group u8, binding u8,
 *             address_space u8, reserved u8, root_type u16, reserved u16
 * Names:     count u16, then [length u16][UTF-8 bytes]
 * ```
 *
 * Kind tags: 0 scalar, 1 vector, 2 matrix, 3 struct, 4 array, 5 atomic,
 * 6 unsupported. Scalar tags: 0 none, 1 f32, 2 i32, 3 u32, 4 f16.
 * Address spaces: 0 uniform, 1 storage, 2 handle/unknown.
 *
 * Every table is count- and length-bounded; every malformed shape is a typed
 * malformed result. An unknown kind tag is an explicit `unsupported` path and
 * an opaque subtree bounded by the parent's declared structure, never f32 and
 * never a whole-block error. Shared type nodes are checked once for cycles,
 * dangling indices, natural shape, member order/alignment/extent, array size,
 * duplicate paths and depth past 64. That single validation is what lets
 * `layoutAt`/`packValidated` materialise and pack a path without re-validating
 * it. `layoutAt` reconstructs an element only for a known array kind and never
 * follows an unknown row's links, so a refused path stays a typed node rather
 * than unbounded recursion. Nonzero reserved bytes and malformed UTF-8 names
 * are malformed, so every accepted block parse→serializes byte-identically.
 */

export const LAYOUT_ABSENT = 0;
export const LAYOUT_VALID = 1;
export const LAYOUT_MALFORMED = 2;
export const LAYOUT_UNSUPPORTED = 3;

export const LAYOUT_FLAG = 0x200;
export const MAGIC = 0x424c4e50; // "PNLB" little-endian
export const VERSION = 1;
export const HEADER = 16;
export const TYPE = 36;
export const MEMBER = 8;
export const LEAF = 8;
export const BINDING = 12;
export const NONE = 0xffff;

export const MAX_TYPES = 16384;
export const MAX_LEAVES = 16384;
export const MAX_MEMBERS = 65535;
export const MAX_BINDINGS = 1024;
export const MAX_DEPTH = 64;
export const MAX_EXPANDED = 1 << 20;

export const KIND_NAMES = [
  "scalar",
  "vector",
  "matrix",
  "struct",
  "array",
  "atomic",
  "unsupported",
];
export const SCALAR_NAMES = ["none", "f32", "i32", "u32", "f16"];
export const ADDRESS_SPACE_NAMES = ["uniform", "storage", "other"];

const absent = () => ({ state: LAYOUT_ABSENT });
const malformed = (reason) => ({ state: LAYOUT_MALFORMED, reason });
const unsupported = (reason) => ({ state: LAYOUT_UNSUPPORTED, reason });

const isPowerOfTwo = (value) => Number.isSafeInteger(value) && value > 0 && (value & (value - 1)) === 0;

function nameAt(names, id) {
  if (id === NONE || id >= names.length) return null;
  const name = names[id];
  return name && name.length > 0 ? name : null;
}

/**
 * Locate and parse the layout block.
 *
 * `context` is `parseUniformTable().layout`: `{start, end, hasIdentity}` where
 * `start` is the legacy uniform cursor. Omitted, the block is located from the
 * payload header: after the identity block when bit 8 is set, else at the
 * legacy uniform cursor. A block whose identity prefix is unreadable is
 * `malformed` — the layout start cannot be guessed from a magic scan.
 *
 * @param {Uint8Array} bytecode
 * @param {{start:number,end:number,hasIdentity?:boolean}|null} [context]
 * @returns {{state:number, reason?:string, offset?:number, length?:number, block?:object}}
 */
export function parseLayoutBlock(bytecode, context = null) {
  if (!bytecode || bytecode.length < 40) return absent();
  const view = new DataView(bytecode.buffer, bytecode.byteOffset, bytecode.byteLength);
  if (view.getUint32(0, true) !== 0x42474e50) return absent(); // "PNGB"
  const flags = view.getUint16(6, true);
  if ((flags & LAYOUT_FLAG) === 0) return absent();

  if (context) {
    // Preserve the pre-Task-4 context form for a caller that already holds the
    // block slice: a context whose start is the magic parses there directly.
    if (context.start + 4 <= context.end && view.getUint32(context.start, true) === MAGIC) {
      return parseAt(bytecode, context.start, context.end);
    }
    return parseUniformLayouts(bytecode, context);
  }

  const tail = locateUniformTail(bytecode);
  if (tail.state !== LAYOUT_VALID) return tail;
  return parseUniformLayouts(bytecode, {
    start: tail.legacyEnd,
    end: tail.sectionEnd,
    hasIdentity: tail.hasIdentity,
  });
}

/**
 * Parse the layout block from `parseUniformTable().layout`.
 *
 * The cursor is the legacy uniform parser's end. When the identity flag is
 * set, that cursor points at the identity block and the layout block's start
 * is the identity block's declared end; this is the same structural rule the
 * standalone locator uses. A bad identity length is `identity-block-unreadable`
 * — never a magic scan, which could accept a coincidental "PNLB" later.
 *
 * @param {Uint8Array} bytecode
 * @param {{start:number, end:number, hasIdentity?:boolean}|null} context
 * @returns {{state:number, reason?:string, offset?:number, length?:number, block?:object}}
 */
export function parseUniformLayouts(bytecode, context) {
  if (!context) return absent();
  if (!bytecode || bytecode.length < 40) return absent();
  const { start, end, hasIdentity = false } = context;
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || end > bytecode.length) {
    return malformed("layout-out-of-section");
  }
  let layoutStart = start;
  if (hasIdentity) {
    if (start + 12 > end) return malformed("identity-block-unreadable");
    const view = new DataView(bytecode.buffer, bytecode.byteOffset, bytecode.byteLength);
    const identityLength = view.getUint32(start + 8, true);
    if (identityLength < 12 || start + identityLength > end) {
      return malformed("identity-block-unreadable");
    }
    layoutStart = start + identityLength;
  }
  return parseAt(bytecode, layoutStart, end);
}

/**
 * Find the uniform table's legacy cursor and section end. This intentionally
 * duplicates the count-bounded walk in `gpu.js` rather than importing it:
 * `gpu.js` is on the production source-size budget, this reader is unimported,
 * and the layout block never needs the uniform fields or string table — only
 * where the known tail blocks stop. The walk is the same shape `gpu.js` uses:
 * bindings, then the optional buffer/control/texture name blocks.
 */
function locateUniformTail(bytecode) {
  const view = new DataView(bytecode.buffer, bytecode.byteOffset, bytecode.byteLength);
  const flags = view.getUint16(6, true);
  const uniformStart = view.getUint32(32, true);
  const sectionEnd = Math.min(view.getUint32(36, true) || bytecode.length, bytecode.length);
  if (uniformStart === 0 || uniformStart >= bytecode.length || uniformStart > sectionEnd) {
    return malformed("uniform-table-unreadable");
  }
  let pos = uniformStart;
  if (pos + 2 > sectionEnd) return malformed("uniform-table-unreadable");
  const bindingCount = view.getUint16(pos, true);
  pos += 2;
  for (let b = 0; b < bindingCount && pos + 8 <= sectionEnd; b++) {
    pos += 4; // buffer id + name string id
    pos += 2; // group + binding
    const fieldCount = view.getUint16(pos, true);
    pos += 2;
    for (let f = 0; f < fieldCount && pos + 10 <= sectionEnd; f++) pos += 10;
  }
  if ((flags & 0x10) !== 0 && pos + 2 <= sectionEnd) {
    const count = view.getUint16(pos, true);
    pos += 2 + count * 6;
  }
  if ((flags & 0x20) !== 0 && pos + 2 <= sectionEnd) {
    const count = view.getUint16(pos, true);
    pos += 2 + count * 2;
  }
  if ((flags & 0x80) !== 0 && pos + 2 <= sectionEnd) {
    const count = view.getUint16(pos, true);
    pos += 2 + count * 6;
  }
  if (pos > sectionEnd) return malformed("uniform-table-unreadable");
  return {
    state: LAYOUT_VALID,
    legacyEnd: pos,
    sectionEnd,
    hasIdentity: (flags & 0x100) !== 0,
  };
}

function parseAt(bytecode, start, end) {
  const view = new DataView(bytecode.buffer, bytecode.byteOffset, bytecode.byteLength);
  if (start + HEADER > end) return malformed("truncated-header");
  if (view.getUint32(start, true) !== MAGIC) return malformed("invalid-magic");
  if (bytecode[start + 4] !== VERSION) return unsupported("unsupported-version");
  if (bytecode[start + 5] !== 0) return malformed("invalid-header-flags");
  const typeCount = view.getUint16(start + 6, true);
  const leafCount = view.getUint16(start + 8, true);
  const bindingCount = view.getUint16(start + 10, true);
  const length = view.getUint32(start + 12, true);
  if (length < HEADER || start + length > end || length > bytecode.length - start) {
    return malformed("invalid-length");
  }
  if (typeCount > MAX_TYPES || leafCount > MAX_LEAVES || bindingCount > MAX_BINDINGS) {
    return malformed("count-out-of-range");
  }
  const typesStart = start + HEADER;
  const typesEnd = typesStart + typeCount * TYPE;
  if (typesEnd > start + length) return malformed("truncated-table");

  let totalMembers = 0;
  for (let i = 0; i < typeCount; i++) totalMembers += view.getUint16(typesStart + i * TYPE + 4, true);
  if (totalMembers > MAX_MEMBERS) return malformed("count-out-of-range");
  const membersStart = typesEnd;
  const membersEnd = membersStart + totalMembers * MEMBER;
  if (membersEnd > start + length) return malformed("truncated-table");
  const leavesStart = membersEnd;
  const leavesEnd = leavesStart + leafCount * LEAF;
  if (leavesEnd > start + length) return malformed("truncated-table");
  const bindingsStart = leavesEnd;
  const bindingsEnd = bindingsStart + bindingCount * BINDING;
  if (bindingsEnd > start + length) return malformed("truncated-table");

  const names = parseNames(view, bytecode, bindingsEnd, start + length);
  if (names.state !== LAYOUT_VALID) return names;
  const nameList = names.names;

  const types = [];
  for (let i = 0; i < typeCount; i++) {
    const at = typesStart + i * TYPE;
    const rawKind = bytecode[at];
    const rawScalar = bytecode[at + 1];
    if (rawScalar > 4) return malformed("invalid-scalar-kind");
    const flagsByte = bytecode[at + 2];
    if ((flagsByte & ~1) !== 0) return malformed("invalid-shape");
    const memberCount = view.getUint16(at + 4, true);
    const typeNameId = view.getUint16(at + 6, true);
    const typeName = typeNameId === NONE ? "" : nameAt(nameList, typeNameId);
    if (typeName === null) return malformed("name-out-of-range");
    const firstMember = view.getUint16(at + 34, true);
    if (memberCount === 0) {
      if (firstMember !== NONE) return malformed("member-count-mismatch");
    } else if (firstMember === NONE || firstMember + memberCount > totalMembers) {
      return malformed("member-count-mismatch");
    }
    const elementRaw = view.getUint16(at + 32, true);
    if (elementRaw !== NONE && elementRaw >= typeCount) return malformed("node-out-of-range");
    const attrAlign = view.getUint16(at + 26, true);
    const attrSize = view.getUint32(at + 28, true);
    const stride = view.getUint32(at + 16, true);
    const count = view.getUint32(at + 20, true);
    types.push({
      // An unknown newer kind is retained and interpreted as unsupported; it
      // is never f32. Generic row fields were length-bounded above, but no
      // member/element link is trusted: the per-path walk skips it as an
      // opaque subtree bounded by the parent's declared structure.
      rawKind,
      kind: rawKind > 6 ? 6 : rawKind,
      scalarKind: rawScalar,
      runtimeSized: (flagsByte & 1) !== 0,
      width: bytecode[at + 3],
      memberCount,
      typeNameId,
      typeName,
      size: view.getUint32(at + 8, true),
      align: view.getUint32(at + 12, true),
      stride: stride === 0 ? null : stride,
      count: count === 0 ? null : count,
      columns: bytecode[at + 24] === 0 ? null : bytecode[at + 24],
      rows: bytecode[at + 25] === 0 ? null : bytecode[at + 25],
      attributes: {
        align: attrAlign === 0 ? null : attrAlign,
        size: attrSize === 0 ? null : attrSize,
      },
      element: elementRaw === NONE ? null : elementRaw,
      firstMember,
    });
  }
  const members = [];
  for (let i = 0; i < totalMembers; i++) {
    const at = membersStart + i * MEMBER;
    const nameId = view.getUint16(at, true);
    const name = nameAt(nameList, nameId);
    if (name === null) return malformed("name-out-of-range");
    const typeNode = view.getUint16(at + 2, true);
    if (typeNode >= typeCount) return malformed("node-out-of-range");
    members.push({ nameId, name, typeNode, offset: view.getUint32(at + 4, true) });
  }

  const leaves = [];
  for (let i = 0; i < leafCount; i++) {
    const at = leavesStart + i * LEAF;
    const bindingIndex = view.getUint16(at, true);
    const typeNode = view.getUint16(at + 2, true);
    if (bindingIndex >= bindingCount || typeNode >= typeCount) return malformed("node-out-of-range");
    leaves.push({ bindingIndex, typeNode, offset: view.getUint32(at + 4, true) });
  }

  const bindings = [];
  for (let i = 0; i < bindingCount; i++) {
    const at = bindingsStart + i * BINDING;
    // Reserved bytes are part of round-trip identity: reject them rather than
    // accepting and silently writing zero back.
    if (bytecode[at + 7] !== 0 || view.getUint16(at + 10, true) !== 0) {
      return malformed("invalid-reserved-byte");
    }
    const moduleId = view.getUint16(at, true);
    const variableId = view.getUint16(at + 2, true);
    const module = nameAt(nameList, moduleId);
    const variable = nameAt(nameList, variableId);
    if (module === null || variable === null) return malformed("name-out-of-range");
    const addressSpace = bytecode[at + 6];
    if (addressSpace > 2) return malformed("invalid-address-space");
    const root = view.getUint16(at + 8, true);
    if (root >= typeCount) return malformed("node-out-of-range");
    bindings.push({
      moduleId,
      module,
      variableId,
      variable,
      group: bytecode[at + 4],
      binding: bytecode[at + 5],
      addressSpace,
      root,
    });
  }

  const block = {
    length,
    types,
    members,
    leaves,
    bindings,
    names: nameList,
    typeNameAt: (id) => (id === NONE ? "" : nameList[id]),
  };
  const typed = makeBlockApi(block);
  const error = validateBlock(typed);
  if (error) return malformed(error);
  return {
    state: LAYOUT_VALID,
    offset: start,
    length,
    block: typed,
  };
}

function parseNames(view, bytecode, start, end) {
  if (start + 2 > end) return malformed("truncated-table");
  const count = view.getUint16(start, true);
  const names = [];
  const seen = new Set();
  let offset = start + 2;
  for (let i = 0; i < count; i++) {
    if (offset + 2 > end) return malformed("truncated-table");
    const length = view.getUint16(offset, true);
    offset += 2;
    if (offset + length > end) return malformed("truncated-table");
    if (length === 0) return malformed("empty-name");
    let name;
    try {
      // Fatal UTF-8: replacing malformed bytes and then re-encoding them would
      // make parse→serialize differ from the accepted input.
      name = new TextDecoder("utf-8", { fatal: true }).decode(bytecode.subarray(offset, offset + length));
    } catch {
      return malformed("invalid-name-utf8");
    }
    if (seen.has(name)) return malformed("duplicate-name");
    seen.add(name);
    names.push(name);
    offset += length;
  }
  if (offset !== end) return malformed("invalid-length");
  return { state: LAYOUT_VALID, names };
}

function makeBlockApi(block) {
  const type = (index) => block.types[index];
  const memberSlice = (typeIndex) => {
    const entry = type(typeIndex);
    if (entry.memberCount === 0) return [];
    return block.members.slice(entry.firstMember, entry.firstMember + entry.memberCount);
  };
  const bindingIndex = (module, variable) =>
    block.bindings.findIndex((entry) => entry.module === module && entry.variable === variable);
  const resolvePath = (index, path) => {
    if (index < 0 || index >= block.bindings.length) return null;
    let node = block.bindings[index].root;
    let absolute = 0;
    if (path === "") return { typeNode: node, offset: 0 };
    for (const segment of path.split(".")) {
      if (segment.length === 0) return null;
      const entry = type(node);
      if (entry.kind !== 3) return null;
      let found = null;
      for (const member of memberSlice(node)) {
        if (member.name === segment) {
          found = member;
          break;
        }
      }
      if (!found) return null;
      absolute += found.offset;
      node = found.typeNode;
      if (!Number.isSafeInteger(absolute)) return null;
    }
    return { typeNode: node, offset: absolute };
  };
  const layoutFromType = (typeNode, offset) => {
    const entry = type(typeNode);
    const out = {
      kind: KIND_NAMES[entry.kind],
      offset,
      size: entry.size,
      align: entry.align,
    };
    // An unknown newer tag is reported as `unsupported` but keeps its wire
    // value, so a runtime refusal can name the block's tag rather than a
    // generic "unsupported".
    if (entry.rawKind !== entry.kind) out.wireKind = entry.rawKind;
    if (entry.typeName) out.typeName = entry.typeName;
    if (entry.stride !== null) out.stride = entry.stride;
    if (entry.count !== null) out.count = entry.count;
    if (entry.runtimeSized) out.runtimeSized = true;
    if (entry.columns !== null) out.columns = entry.columns;
    if (entry.rows !== null) out.rows = entry.rows;
    if (entry.width !== 0) out.width = entry.width;
    if (entry.scalarKind !== 0) out.scalarKind = SCALAR_NAMES[entry.scalarKind];
    if (entry.attributes.align !== null || entry.attributes.size !== null) {
      out.attributes = {};
      if (entry.attributes.align !== null) out.attributes.align = entry.attributes.align;
      if (entry.attributes.size !== null) out.attributes.size = entry.attributes.size;
    }
    // validateTypeGraph proved the known-kind links acyclic and at most
    // MAX_DEPTH deep; an unknown kind is opaque and its links are never
    // followed, so this walk cannot recurse without bound.
    if (entry.kind === 3) {
      out.members = memberSlice(typeNode).map((member) => ({
        name: member.name,
        layout: layoutFromType(member.typeNode, member.offset),
      }));
    }
    // Only a KNOWN array kind defines an element link. Validation does not
    // follow an unknown row's links and the wire does not make them
    // trustworthy; reconstructing one would expose structure the block
    // declined to validate (and an unknown self-link would recurse forever).
    if (entry.kind === 4 && entry.element !== null) {
      out.element = layoutFromType(entry.element, 0);
    }
    return out;
  };
  return {
    ...block,
    memberSlice,
    findBinding: (module, variable) => {
      const index = bindingIndex(module, variable);
      return index < 0 ? null : index;
    },
    resolvePath,
    layoutAt: (index, path) => {
      const resolved = resolvePath(index, path);
      if (!resolved) return null;
      return layoutFromType(resolved.typeNode, resolved.offset);
    },
  };
}

function validateBlock(block) {
  const { types, members, leaves, bindings } = block;
  for (let i = 0; i < types.length; i++) {
    const error = validateType(block, i);
    if (error) return error;
  }
  const graphError = validateTypeGraph(block);
  if (graphError) return graphError;

  const bindingKeys = new Set();
  for (let b = 0; b < bindings.length; b++) {
    const binding = bindings[b];
    const key = `${binding.module}\x00${binding.variable}\x00${binding.group}\x00${binding.binding}\x00${binding.addressSpace}`;
    if (bindingKeys.has(key)) return "duplicate-binding";
    bindingKeys.add(key);
    const leafKeys = new Set();
    for (const leaf of leaves) {
      if (leaf.bindingIndex !== b) continue;
      const key64 = `${leaf.typeNode}:${leaf.offset}`;
      if (leafKeys.has(key64)) return "duplicate-member-path";
      leafKeys.add(key64);
    }
    const paths = new Set();
    const context = { leaves: leafKeys, paths, expanded: 0, onStack: new Set() };
    const error = walkBinding(block, binding.root, 0, "", 0, Number.MAX_SAFE_INTEGER, context);
    if (error) return error;
    if (leafKeys.size !== 0) return "leaf-count-mismatch";
  }
  return null;
}

function validateType(block, index) {
  const entry = block.types[index];
  if (entry.typeNameId !== NONE && !entry.typeName) return "empty-name";
  if (entry.attributes.align !== null && !isPowerOfTwo(entry.attributes.align)) return "invalid-shape";
  if (entry.attributes.size !== null && entry.attributes.size < entry.size) return "invalid-shape";
  if (entry.kind !== 6 && entry.attributes.align !== null && entry.attributes.align !== entry.align) {
    return "invalid-shape";
  }
  // The wire carries one byte per scalar kind's tag (1 f32, 2 i32, 3 u32,
  // 4 f16). Every natural-shape rule below mirrors layout-model.js, so a block
  // that parses valid has every invariant the packer relies on already proved.
  const bytes = entry.scalarKind === 4 ? 2 : 4;
  const noMembers = entry.memberCount === 0 && entry.firstMember === NONE;
  const noElement = entry.element === null;
  switch (entry.kind) {
    case 0: // scalar
      if (entry.scalarKind === 0 || entry.size !== bytes || entry.align < bytes ||
          !isPowerOfTwo(entry.align) || !noMembers || !noElement || entry.width !== 0 ||
          entry.columns !== null || entry.rows !== null || entry.stride !== null ||
          entry.count !== null || entry.runtimeSized) {
        return "invalid-shape";
      }
      break;
    case 1: { // vector
      const naturalAlign =
        entry.scalarKind === 4 ? (entry.width === 2 ? 4 : 8) : (entry.width === 2 ? 8 : 16);
      if (entry.scalarKind === 0 || entry.width < 2 || entry.width > 4 ||
          entry.size !== entry.width * bytes || entry.align < naturalAlign ||
          !isPowerOfTwo(entry.align) || !noMembers || !noElement || entry.columns !== null ||
          entry.rows !== null || entry.stride !== null || entry.count !== null || entry.runtimeSized) {
        return "invalid-shape";
      }
      break;
    }
    case 2: { // matrix
      const columnAlign = entry.rows === 2 ? 2 * bytes : 4 * bytes;
      const stride = Math.ceil((entry.rows * bytes) / columnAlign) * columnAlign;
      if ((entry.scalarKind !== 1 && entry.scalarKind !== 4) ||
          entry.columns === null || entry.rows === null ||
          entry.columns < 2 || entry.columns > 4 || entry.rows < 2 || entry.rows > 4 ||
          entry.stride !== stride || entry.size !== entry.columns * stride ||
          entry.align < columnAlign || !noMembers || !noElement || entry.width !== 0 ||
          entry.count !== null || entry.runtimeSized) {
        return "invalid-shape";
      }
      break;
    }
    case 3: { // struct
      // Size 0 is a storage struct ending in a runtime-sized array; the host
      // sees the runtime array member and keeps using writeBuffer.
      if (entry.memberCount === 0 || !noElement || !isPowerOfTwo(entry.align) ||
          entry.width !== 0 || entry.columns !== null || entry.rows !== null ||
          entry.stride !== null || entry.count !== null || entry.runtimeSized) {
        return "invalid-shape";
      }
      const names = new Set();
      let previousEnd = 0;
      let maxAlign = 1;
      for (const member of block.memberSlice(index)) {
        if (names.has(member.name)) return "duplicate-member-path";
        names.add(member.name);
        if (member.offset < previousEnd) return "invalid-shape";
        const child = block.types[member.typeNode];
        if (child.kind === 6) {
          // An unknown kind carries no trustworthy extent facts; only its
          // declared start is known. The per-path walk bounds the skipped
          // subtree by the next sibling or the parent's end.
          previousEnd = member.offset;
          continue;
        }
        const childSize = child.attributes.size ?? child.size;
        const childAlign = child.attributes.align ?? child.align;
        if (!isPowerOfTwo(childAlign)) return "invalid-shape";
        if (member.offset % childAlign !== 0) return "member-misaligned";
        const end = member.offset + childSize;
        if (!Number.isSafeInteger(end) || end > entry.size) return "member-out-of-range";
        previousEnd = end;
        maxAlign = Math.max(maxAlign, childAlign);
      }
      if (entry.align < maxAlign) return "invalid-shape";
      break;
    }
    case 4: { // array
      if (entry.memberCount !== 0 || entry.stride === null || !isPowerOfTwo(entry.align) ||
          entry.width !== 0 || entry.columns !== null || entry.rows !== null ||
          noElement) {
        return "invalid-shape";
      }
      const child = block.types[entry.element];
      if (child.kind !== 6 &&
          (entry.align < child.align || entry.stride < child.size ||
           entry.stride % child.align !== 0)) {
        return "invalid-shape";
      }
      if (entry.runtimeSized) {
        if (entry.count !== null || entry.size !== 0) return "invalid-shape";
      } else {
        if (entry.count === null || entry.count === 0 ||
            entry.count * entry.stride !== entry.size) return "invalid-shape";
      }
      break;
    }
    case 5: // atomic
      if (entry.memberCount !== 0 || !noElement || entry.size === 0 || !isPowerOfTwo(entry.align) ||
          entry.width !== 0 || entry.columns !== null || entry.rows !== null ||
          entry.stride !== null || entry.count !== null || entry.runtimeSized) {
        return "invalid-shape";
      }
      break;
    default:
      break;
  }
  return null;
}

function validateTypeGraph(block) {
  const onStack = new Set();
  const done = new Set();
  let expanded = 0;
  const visit = (typeNode, depth) => {
    if (depth > MAX_DEPTH) return "too-deep";
    expanded += 1;
    if (expanded > MAX_EXPANDED) return "too-large";
    if (onStack.has(typeNode)) return "cycle";
    if (done.has(typeNode)) return null;
    onStack.add(typeNode);
    const entry = block.types[typeNode];
    // Only the kinds whose shape DEFINES these links are followed. An unknown
    // kind is a leaf: its member/element fields are not trusted as structure.
    if (entry.kind === 3) {
      for (const member of block.memberSlice(typeNode)) {
        const error = visit(member.typeNode, depth + 1);
        if (error) return error;
      }
    } else if (entry.kind === 4 && entry.element !== null) {
      const error = visit(entry.element, depth + 1);
      if (error) return error;
    }
    onStack.delete(typeNode);
    done.add(typeNode);
    return null;
  };
  for (let i = 0; i < block.types.length; i++) {
    const error = visit(i, 0);
    if (error) return error;
  }
  return null;
}

function walkBinding(block, typeNode, depth, prefix, absolute, end, context) {
  if (depth > MAX_DEPTH) return "too-deep";
  context.expanded += 1;
  if (context.expanded > MAX_EXPANDED) return "too-large";
  if (context.onStack.has(typeNode)) return "cycle";
  context.onStack.add(typeNode);
  try {
    const entry = block.types[typeNode];
    if (entry.kind === 6) {
      // Opaque subtree: drop exactly the leaf rows inside the extent the
      // parent's declared structure gives us (next sibling, or the parent's
      // end; the binding end at the root). Never read the unknown row's own
      // member count or links.
      for (const key of [...context.leaves]) {
        const separator = key.indexOf(":");
        const leafNode = Number(key.slice(0, separator));
        const leafOffset = Number(key.slice(separator + 1));
        const inside =
          end > absolute
            ? leafOffset >= absolute && leafOffset < end
            : leafNode === typeNode && leafOffset === absolute;
        if (inside) context.leaves.delete(key);
      }
      return null;
    }
    if (entry.kind === 3) {
      // A size-0 struct is unsized; its children are bounded by the ancestor
      // or sibling boundary it inherited.
      const ownEnd = entry.size > 0 ? Math.min(end, absolute + entry.size) : end;
      const members = block.memberSlice(typeNode);
      for (let i = 0; i < members.length; i++) {
        const member = members[i];
        const next = absolute + member.offset;
        if (!Number.isSafeInteger(next)) return "member-out-of-range";
        const siblingEnd = i + 1 < members.length ? absolute + members[i + 1].offset : ownEnd;
        const childEnd = Math.min(ownEnd, siblingEnd);
        const childPrefix = prefix === "" ? member.name : `${prefix}.${member.name}`;
        const error = walkBinding(block, member.typeNode, depth + 1, childPrefix, next, childEnd, context);
        if (error) return error;
      }
      return null;
    }
    if (context.paths.has(prefix)) return "duplicate-member-path";
    context.paths.add(prefix);
    const key = `${typeNode}:${absolute}`;
    if (!context.leaves.delete(key)) return "leaf-count-mismatch";
    return null;
  } finally {
    context.onStack.delete(typeNode);
  }
}

/**
 * Re-serialize a parsed block from its own rows, preserving type-node order,
 * member/leaf/binding order and the name table. This is the parse→serialize
 * half of the byte-identical round-trip proof; it does not re-dedup.
 * @param {object} block the `block` from a valid parseLayoutBlock
 * @returns {Uint8Array}
 */
export function serializeLayoutBlock(block) {
  const encoder = new TextEncoder();
  let namesBytes = 2;
  for (const name of block.names) namesBytes += 2 + encoder.encode(name).length;
  const length =
    HEADER +
    block.types.length * TYPE +
    block.members.length * MEMBER +
    block.leaves.length * LEAF +
    block.bindings.length * BINDING +
    namesBytes;
  if (length !== block.length) throw new Error(`layout block length mismatch: ${length} != ${block.length}`);
  const bytes = new Uint8Array(length);
  const view = new DataView(bytes.buffer);
  bytes.set(new TextEncoder().encode("PNLB"), 0);
  bytes[4] = VERSION;
  bytes[5] = 0;
  view.setUint16(6, block.types.length, true);
  view.setUint16(8, block.leaves.length, true);
  view.setUint16(10, block.bindings.length, true);
  view.setUint32(12, length, true);

  let offset = HEADER;
  for (const entry of block.types) {
    bytes[offset] = entry.rawKind ?? entry.kind;
    bytes[offset + 1] = entry.scalarKind;
    bytes[offset + 2] = entry.runtimeSized ? 1 : 0;
    bytes[offset + 3] = entry.width;
    view.setUint16(offset + 4, entry.memberCount, true);
    view.setUint16(offset + 6, entry.typeNameId, true);
    view.setUint32(offset + 8, entry.size, true);
    view.setUint32(offset + 12, entry.align, true);
    view.setUint32(offset + 16, entry.stride ?? 0, true);
    view.setUint32(offset + 20, entry.count ?? 0, true);
    bytes[offset + 24] = entry.columns ?? 0;
    bytes[offset + 25] = entry.rows ?? 0;
    view.setUint16(offset + 26, entry.attributes.align ?? 0, true);
    view.setUint32(offset + 28, entry.attributes.size ?? 0, true);
    view.setUint16(offset + 32, entry.element ?? NONE, true);
    view.setUint16(offset + 34, entry.firstMember, true);
    offset += TYPE;
  }
  for (const member of block.members) {
    view.setUint16(offset, member.nameId, true);
    view.setUint16(offset + 2, member.typeNode, true);
    view.setUint32(offset + 4, member.offset, true);
    offset += MEMBER;
  }
  for (const leaf of block.leaves) {
    view.setUint16(offset, leaf.bindingIndex, true);
    view.setUint16(offset + 2, leaf.typeNode, true);
    view.setUint32(offset + 4, leaf.offset, true);
    offset += LEAF;
  }
  for (const binding of block.bindings) {
    view.setUint16(offset, binding.moduleId, true);
    view.setUint16(offset + 2, binding.variableId, true);
    bytes[offset + 4] = binding.group;
    bytes[offset + 5] = binding.binding;
    bytes[offset + 6] = binding.addressSpace;
    bytes[offset + 7] = 0;
    view.setUint16(offset + 8, binding.root, true);
    view.setUint16(offset + 10, 0, true);
    offset += BINDING;
  }
  view.setUint16(offset, block.names.length, true);
  offset += 2;
  for (const name of block.names) {
    const encoded = encoder.encode(name);
    view.setUint16(offset, encoded.length, true);
    offset += 2;
    bytes.set(encoded, offset);
    offset += encoded.length;
  }
  if (offset !== length) throw new Error(`layout block write mismatch: ${offset} != ${length}`);
  return bytes;
}
