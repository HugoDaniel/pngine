/**
 * VGPU-05 Task 2b — the host-only uniform identity block in the uniform
 * table's tail.
 *
 * `parseUniformTable` hands over the cursor after the last legacy block; this
 * module parses the block there into a retained section view — the payload
 * bytes, its `DataView`, the row start/count and the payload's MAIN string
 * table. It builds a canonical map from `<buffer>:<path>` to the row's byte
 * offset, or to the TWO offsets of a physically conflicting pair (never a
 * single sentinel, so both sides survive), and a null-prototype bare-path index
 * from `<path>` to every qualified destination, in the same pass. Every later
 * row for a name is folded against the retained one: a leaf-equal repeat is the
 * compiler's dedupe (one destination), and once a pair is retained the name is
 * already inert, so a third row can never hide behind a provenance repeat.
 * Public row objects are materialized only when `getUniforms` merges them.
 *
 * Three states are preserved: `IDENTITY_ABSENT` (header flag clear — an old
 * payload), `IDENTITY_VALID`, and `IDENTITY_MALFORMED + reason code` (the flag
 * is set but the block's magic/version/bounds/names do not hold).
 * `uniformIdentityFacts` is the resolver-facing tagged result; it turns the
 * numeric view state into `absent`/`valid`/`malformed` + a reason, so a caller
 * never has to guess whether a null meant an old payload or an unreadable one.
 */

export const IDENTITY_ABSENT = 0;
export const IDENTITY_VALID = 1;
export const IDENTITY_MALFORMED = 2;

const MAGIC = 0x44494e50; // "PNID" little-endian
const VERSION = 1;
const HEADER = 12;
const ROW = 43;
const MAX_ROWS = 16384;
const LOWERERS = ["authored", "pass_hook", "mips_hook", "unknown_hook", "import"];

/** Why a flagged block is unreadable, indexed by `state - IDENTITY_MALFORMED`. */
const REASONS = [
  "truncated header",
  "bad magic or version",
  "invalid row bounds",
  "invalid row tag",
  "invalid qualified name",
];

const bad = (code) => ({ state: IDENTITY_MALFORMED + code });

/** The compile-time table's qualified-name grammar, restated for the reader. */
function validParts(buffer, path) {
  return (
    !buffer.includes(":") &&
    !path.includes(":") &&
    path[0] !== "." &&
    path[path.length - 1] !== "." &&
    !path.includes("..")
  );
}

/**
 * Parse the identity block from the legacy uniform parser's cursor.
 * @param {Uint8Array} bytecode
 * @param {{start: number, end: number}|null} context
 * @param {string[]} strings the payload's main string table
 * @returns {{state: number, offset?: number, length?: number, rowStart?: number, rowCount?: number, view?: DataView, bytecode?: Uint8Array, strings?: string[], rows?: Map<string, number|[number, number]>, barePaths?: Record<string, string[]>}}
 */
export function parseUniformIdentities(bytecode, context, strings) {
  if (!context) return { state: IDENTITY_ABSENT };
  const { start, end } = context;
  if (start + HEADER > end) return bad(0);

  const view = new DataView(bytecode.buffer, bytecode.byteOffset, bytecode.byteLength);
  if (view.getUint32(start, true) !== MAGIC || bytecode[start + 4] !== VERSION) return bad(1);
  const rowCount = view.getUint16(start + 6, true);
  const length = view.getUint32(start + 8, true);
  if (rowCount > MAX_ROWS || length < HEADER + rowCount * ROW || start + length > end) return bad(2);

  const rows = new Map();
  const barePaths = Object.create(null);
  for (let i = 0; i < rowCount; i++) {
    const at = start + HEADER + i * ROW;
    if (bytecode[at + 6] > 1 || bytecode[at + 42] >= LOWERERS.length) return bad(3);
    const buffer = strings[view.getUint16(at + 8, true)];
    const module = strings[view.getUint16(at + 10, true)];
    const bindingVariable = strings[view.getUint16(at + 12, true)];
    const path = strings[view.getUint16(at + 14, true)];
    if (!buffer || !module || !bindingVariable || !path || !validParts(buffer, path)) return bad(4);
    const name = buffer + ":" + path;
    // One Map entry per canonical name, folded over EVERY row (a pre-fix
    // compiler could retain a provenance repeat and a genuine conflict under
    // one spelling). The first row is the retained destination; a later
    // leaf-equal row is the compiler's dedupe and is ignored; the first row
    // that differs on a physical leaf fact becomes the ordered pair, so both
    // sides remain readable when the kind is derived. Once a pair exists the
    // name is already inert, so no later row can change the answer.
    const prev = rows.get(name);
    if (prev === undefined) rows.set(name, at);
    else if (typeof prev === "number" && conflictKind(view, bytecode, prev, at) !== null) {
      rows.set(name, [prev, at]);
    }
    const destinations = (barePaths[path] ||= []);
    if (destinations.indexOf(name) < 0) destinations.push(name);
  }

  return {
    state: IDENTITY_VALID,
    offset: start,
    length,
    rowStart: start + HEADER,
    rowCount,
    view,
    bytecode,
    strings,
    rows,
    barePaths,
  };
}

/** One full retained row for a canonical name. No raw buffer id. */
function rowAt(identity, name, at) {
  const { view, bytecode, strings } = identity;
  return {
    qualifiedName: name,
    legacyName: strings[view.getUint16(at + 14, true)],
    buffer: strings[view.getUint16(at + 8, true)],
    path: strings[view.getUint16(at + 14, true)],
    module: strings[view.getUint16(at + 10, true)],
    bindingVariable: strings[view.getUint16(at + 12, true)],
    group: bytecode[at + 4],
    binding: bytecode[at + 5],
    offset: view.getUint32(at + 16, true),
    size: view.getUint32(at + 20, true),
    sliceOffset: view.getUint32(at + 24, true),
    sliceSize: view.getUint32(at + 28, true),
    layoutSignature: view.getBigUint64(at + 32, true),
    uniformType: bytecode[at + 40],
    elemCount: bytecode[at + 41],
    pool: bytecode[at + 6] === 1 ? bytecode[at + 7] : 0,
    lowerer: LOWERERS[bytecode[at + 42]],
  };
}

/**
 * Why two rows sharing one canonical name disagree. The wire carries no kind
 * (the 43-byte row has no field for it); this ladder mirrors
 * `src/dsl_sjon/identity.zig`'s compile-time ladder exactly, so `validate
 * --json` and the runtime cannot name one pair two ways.
 *
 * Returns null when the leaf's physical facts agree: the compiler deduplicates
 * such rows to ONE destination (module, binding variable, group/binding slot,
 * pool tag, lowerer and the binding-wide layout signature are provenance), so
 * the reader must not invent a conflict the compiler cannot produce. A payload
 * from an older build can still carry the second row; it is read as the first
 * declaration's destination.
 */
function conflictKind(view, bytecode, a, b) {
  if (
    view.getUint32(a + 24, true) !== view.getUint32(b + 24, true) ||
    view.getUint32(a + 28, true) !== view.getUint32(b + 28, true)
  ) {
    return "sliced_binding";
  }
  // Offset OR size: the compile ladder folds a size-only difference into
  // different_range. (The old runtime had a separate different_size class no
  // compiler could emit.)
  if (
    view.getUint32(a + 16, true) !== view.getUint32(b + 16, true) ||
    view.getUint32(a + 20, true) !== view.getUint32(b + 20, true)
  ) {
    return "different_range";
  }
  // The LEAF's type/count, not `layout_signature`: that hash includes the
  // declaring binding's whole shape, so it is provenance.
  if (bytecode[a + 40] !== bytecode[b + 40] || bytecode[a + 41] !== bytecode[b + 41]) {
    return "incompatible_layout";
  }
  // Only a physical buffer-id difference is a destination conflict; a slot,
  // pool tag or provenance difference is the same destination.
  if (view.getUint32(a, true) !== view.getUint32(b, true)) return "different_destination";
  return null;
}

/**
 * Resolve one canonical name against the retained view as a tagged result:
 *   { state: 'absent' }                    flag clear: old payload
 *   { state: 'malformed', reason }         flag set, block unreadable
 *   { state: 'valid', row }                one destination
 *   { state: 'valid', row: null }          no such name
 *   { state: 'valid', conflict }           two destinations disagree; both
 *                                          rows and the derived kind
 * A caller never has to guess whether null meant "old payload" or "unreadable".
 */
export function uniformIdentityFacts(identity, name) {
  if (identity.state !== IDENTITY_VALID) {
    return identity.state === IDENTITY_ABSENT
      ? { state: "absent" }
      : { state: "malformed", reason: REASONS[identity.state - IDENTITY_MALFORMED] };
  }
  const entry = identity.rows.get(name);
  if (entry === undefined) return { state: "valid", row: null };
  if (typeof entry === "number") return { state: "valid", row: rowAt(identity, name, entry) };
  const left = rowAt(identity, name, entry[0]);
  const kind = conflictKind(identity.view, identity.bytecode, entry[0], entry[1]);
  // Parser-created pairs are already physically conflicting. The null arm is
  // kept for a caller that hands this module its own view: leaf agreement is
  // the compiler's dedupe, so it is one destination, not a refusal.
  if (kind === null) return { state: "valid", row: left };
  const right = rowAt(identity, name, entry[1]);
  return { state: "valid", conflict: { kind, left, right } };
}

/**
 * Add the canonical identity entries to a getUniforms description. Existing
 * keys stay; the public object keeps the pinned additive shape
 * `{qualifiedName, buffer, path, offset, size, pool, lowerer}` and never
 * exposes a raw dispatcher buffer id. Qualified names are own data properties
 * even when a name is hostile, so a payload cannot reach the prototype chain.
 * @template T
 * @param {T} target
 * @param {object} identity the view from parseUniformIdentities
 * @returns {T}
 */
export function addUniformIdentities(target, identity) {
  if (identity.state !== IDENTITY_VALID) return target;
  for (const [name, at] of identity.rows) {
    // A retained pair is a real conflict (no single destination). A leaf-equal
    // repeat an older compiler emitted twice is folded into the first row by
    // `parseUniformIdentities`, so it is one destination here too.
    const facts = uniformIdentityFacts(identity, name);
    if (!facts.row) continue;
    const row = facts.row;
    Object.defineProperty(target, name, {
      value: {
        qualifiedName: name,
        buffer: row.buffer,
        path: row.path,
        offset: row.offset,
        size: row.size,
        pool: row.pool,
        lowerer: row.lowerer,
      },
      enumerable: true,
      configurable: true,
      writable: true,
    });
  }
  return target;
}
