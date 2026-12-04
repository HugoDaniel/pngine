/**
 * VGPU-05 Task 3 — one resolver behind `setUniform`, `setUniforms` and
 * `draw({ uniforms })`.
 *
 * A uniform name is resolved against the payload's two host-side facts:
 *
 *   • the legacy uniform map (`parseUniformTable().uniforms`) — what the
 *     pre-identity runtime had, one entry per name, last record wins;
 *   • the retained identity view (`parseUniformIdentities`) — every
 *     destination, its qualified `<buffer>:<path>` spelling and a bare-path
 *     index built in the same pass.
 *
 * The resolution order is the plan's:
 *
 *   1. a control name resolves in the control table only;
 *   2. a fully qualified `<buffer>:<path>` resolves when exactly one
 *      destination carries it;
 *   3. a legacy bare path resolves only when exactly one destination carries
 *      it;
 *   4. an ambiguous bare name is refused with the available qualified
 *      spellings.
 *
 * A single bind-group slice is one physical range: its row's `offset` already
 * sums the slice and the field, so the name resolves there. Only a name
 * spanning MORE than one slice is a conflict.
 *
 * A QUALIFIED pooled name takes `poolIndex`: `k` writes member `base + k`,
 * `"active"` writes `base + (coming frame counter % pool)` at ping-pong offset
 * zero, and an omitted selector writes every member in member order (the
 * existing host-write contract). A BARE name keeps its base-member routing and
 * refuses a selector rather than silently changing policy; a selector on a
 * non-pooled destination is refused too.
 *
 * `uniformIdentityFacts` distinguishes three payload states, and this module
 * keeps them apart: `absent` is the old payload (legacy routing plus a
 * deprecation diagnostic when a bare name was duplicated wholesale);
 * `malformed` refuses — it never falls back to last-parsed-wins; `valid` uses
 * the canonical map. A control is resolved before the metadata state, because
 * a control never lives in the identity block and a torn block must not make
 * the control table unreachable.
 *
 * The result is typed and shared by every call site:
 *
 *   { ok: true, target, warning? }        where the write goes
 *   { ok: false, code, message, ... }     why it was refused
 *
 * No GPU call and no host side effect happens here; the value packing and the
 * queue write stay in the dispatcher.
 */

import { IDENTITY_MALFORMED, IDENTITY_VALID, uniformIdentityFacts } from "./uniform-identities.js";
import { uniformTypeName } from "./uniform-convert.js";

/** Codes a refusal can carry. */
export const UNIFORM_UNKNOWN = "unknown";
export const UNIFORM_AMBIGUOUS = "ambiguous";
export const UNIFORM_CONFLICT = "conflict";
export const UNIFORM_POOL_RANGE = "pool-range";
export const UNIFORM_POOL_ACTIVE = "pool-active";
export const UNIFORM_NOT_POOLED = "not-pooled";
export const UNIFORM_LEGACY_SELECTOR = "legacy-selector";
export const UNIFORM_MALFORMED = "malformed-identity";
export const UNIFORM_DESTROYED = "destroyed";

/** The legacy no-name message every pre-resolver caller already heard. */
const unknownMessage = (name) =>
  `setUniform: no uniform named '${name}' (see getUniforms())`;

/**
 * The selector shape every tier accepts: a non-negative integer or the literal
 * `"active"`, nothing else. This is the dispatcher/core boundary's synchronous
 * argument error, called before resolution so no arithmetic ever sees a
 * malformed value (`-1 >= pool` is false, which used to select member 0 of a
 * base-1 pool and write the wrong buffer). The main-thread verbs check the
 * same shape earlier for a message naming their own spelling, but this check
 * is the one every caller passes through.
 *
 * @param {string} name
 * @param {unknown} poolIndex
 */
export function checkPoolIndex(name, poolIndex) {
  if (poolIndex !== undefined && poolIndex !== "active" && !(Number.isInteger(/** @type {number} */ (poolIndex)) && /** @type {number} */ (poolIndex) >= 0)) {
    throw new TypeError(`setUniform '${name}': poolIndex must be a non-negative integer or "active", got ${poolIndex}`);
  }
}

/** One destination in a conflict message: both sides are always named. */
function conflictSide(row) {
  return (
    `${row.buffer}:${row.path} @ offset ${row.offset}, size ${row.size}, ` +
    `slice ${row.sliceOffset}+${row.sliceSize}, ` +
    `${uniformTypeName(row.uniformType)}${row.elemCount ? `[${row.elemCount}]` : ""} ` +
    `(module '${row.module}', group ${row.group} binding ${row.binding})`
  );
}

/** A qualified pooled write selected a member outside its pool. */
const rangeMessage = (name, k, count) =>
  `setUniform: '${name}' poolIndex ${k} is out of range for a pool of ${count}`;

/** `"active"` needs the coming frame's counter, which an old executor lacks. */
const activeMessage = (name) =>
  `setUniform: '${name}' poolIndex "active" needs getFrameCounter, which this embedded executor predates`;

/** A selector on a destination that has no members. */
const notPooledMessage = (name) => `setUniform: '${name}' is not pooled (poolIndex given)`;

/** A bare name may not acquire the qualified name's member policy. */
const legacySelectorMessage = (name) =>
  `setUniform: '${name}' is a legacy bare write; poolIndex requires a qualified '<buffer>:<path>' name`;

/**
 * The target the dispatcher writes through.
 * @returns {object}
 */
function targetOf(name, info) {
  return {
    name,
    control: false,
    bufferId: info.bufferId,
    offset: info.offset,
    size: info.size,
    type: info.type,
    elemCount: info.elemCount,
    pool: 0,
  };
}

/**
 * Wrap the legacy record the old runtime would have written, unchanged.
 * @returns {{ok: true, target: object, warning?: {code: string, message: string}}}
 */
const legacyTarget = (name, info) => ({ ok: true, target: targetOf(name, info) });

/**
 * The control arm: slot and the control table, never a buffer.
 * @returns {{ok: true, target: object}}
 */
const controlTarget = (name, info) => ({
  ok: true,
  target: {
    name,
    control: true,
    slot: info.slot,
    bufferId: -1,
    offset: info.offset,
    size: info.size,
    type: info.type,
    elemCount: info.elemCount,
    pool: 0,
  },
});

/**
 * The member ids one qualified write selects, or the refusal that stops it.
 * `base` is the row's base buffer id (members are contiguous from it).
 *
 * @param {string} name
 * @param {number} base
 * @param {number} pool
 * @param {number|"active"|undefined} poolIndex
 * @param {number|undefined} counter
 * @param {boolean} qualified
 * @returns {{ok: true, members: number[]}|{ok: false, code: string, message: string}}
 */
function selectMembers(name, base, pool, poolIndex, counter, qualified) {
  // A bare name keeps the legacy base-record routing; it may not acquire the
  // qualified name's member policy.
  if (!qualified) {
    if (poolIndex !== undefined) {
      return { ok: false, code: UNIFORM_LEGACY_SELECTOR, message: legacySelectorMessage(name) };
    }
    return { ok: true, members: [base] };
  }
  if (pool <= 0) {
    if (poolIndex !== undefined) {
      return { ok: false, code: UNIFORM_NOT_POOLED, message: notPooledMessage(name) };
    }
    return { ok: true, members: [base] };
  }
  if (poolIndex === undefined) {
    // The existing host-write contract: omitted = every member, in order.
    return { ok: true, members: Array.from({ length: pool }, (_, k) => base + k) };
  }
  if (poolIndex === "active") {
    if (counter === undefined) {
      return { ok: false, code: UNIFORM_POOL_ACTIVE, message: activeMessage(name) };
    }
    return { ok: true, members: [base + (counter % pool)] };
  }
  if (poolIndex >= pool) {
    return { ok: false, code: UNIFORM_POOL_RANGE, message: rangeMessage(name, poolIndex, pool) };
  }
  return { ok: true, members: [base + poolIndex] };
}

/**
 * Resolve one canonical name against the retained identity view. `qualified`
 * is true for a `<buffer>:<path>` spelling and false for a bare path promoted
 * by the bare-path index; the difference decides the pooled rule.
 *
 * @param {object} identity
 * @param {string} name
 * @param {boolean} qualified
 * @param {number|"active"} [poolIndex]
 * @param {number} [counter] - the coming frame's counter, if the executor exports one
 * @param {string} [asked] - the caller's spelling (a bare path stays bare in messages)
 * @returns {object}
 */
function resolveIdentityName(identity, name, qualified, poolIndex, counter, asked = name) {
  // The caller has gated on IDENTITY_VALID, so this is always a valid view.
  const facts = uniformIdentityFacts(identity, name);
  if (facts.conflict) {
    const { kind, left, right } = facts.conflict;
    return {
      ok: false,
      code: UNIFORM_CONFLICT,
      kind,
      message:
        `setUniform: '${name}' is conflicted in this payload (${kind}): ` +
        `left ${conflictSide(left)}; right ${conflictSide(right)}. ` +
        `Recompile this document with this pngine — a current compile removes a provenance-only pair; ` +
        `if the byte destination genuinely differs, use writeBuffer for an explicit destination`,
    };
  }
  if (!facts.row) {
    return { ok: false, code: UNIFORM_UNKNOWN, message: unknownMessage(name) };
  }

  // A single slice is one physical range: `row.offset` already sums the
  // bind-group slice and the struct field, so a name resolves there. Only a
  // name spanning MORE than one slice is a conflict (derived above), because
  // the wire has no selector to choose between slices.
  const row = facts.row;
  // The retained row keeps the raw dispatcher destination id for routing;
  // `getUniforms` never exposes it. The public row above is deliberately
  // id-free, so read the one internal field the write needs here. A same-name
  // pair stores two row offsets; a leaf-equal pair resolves as the first
  // declaration's destination, so its id lives at the first offset.
  const at = identity.rows.get(name);
  const base = identity.view.getUint32(Array.isArray(at) ? at[0] : at, true);
  const selected = selectMembers(asked, base, row.pool, poolIndex, counter, qualified);
  if (!selected.ok) return selected;
  return {
    ok: true,
    target: {
      name,
      control: false,
      bufferId: selected.members[0],
      members: selected.members,
      offset: row.offset,
      size: row.size,
      type: row.uniformType,
      elemCount: row.elemCount,
      pool: row.pool,
      buffer: row.buffer,
      path: row.path,
      qualifiedName: row.qualifiedName,
      // The layout block names a binding by its WGSL module and variable.
      // These four provenance fields let the layout bridge find the same
      // binding without guessing from a buffer name.
      module: row.module,
      bindingVariable: row.bindingVariable,
      group: row.group,
      binding: row.binding,
    },
  };
}

/**
 * Resolve where one uniform write goes.
 *
 * @param {{uniforms: Map<string, object>|null, buffers?: Map<string, object>|null,
 *   identities: object|null, duplicates?: Set<string>|null, alive?: boolean}} context
 *   the dispatcher's retained state; `alive` false after destroy.
 * @param {string} name - a control name, `<buffer>:<path>`, or a legacy bare path
 * @param {number|"active"} [poolIndex] - a member selector, only valid on a
 *   qualified pooled name
 * @param {number} [counter] - the coming frame's counter, if the executor exports one
 * @returns {{ok: true, target: object, warning?: {code: string, message: string}}
 *   | {ok: false, code: string, message: string, spellings?: string[], kind?: string}}
 */
export function resolveUniformTarget(context, name, poolIndex, counter) {
  if (context.alive === false) {
    return {
      ok: false,
      code: UNIFORM_DESTROYED,
      message: `setUniform: cannot write '${name}': the instance is destroyed`,
    };
  }

  const uniforms = context.uniforms;
  if (!uniforms) {
    return { ok: false, code: UNIFORM_UNKNOWN, message: unknownMessage(name) };
  }

  // 1. A control resolves in the control table only. This is checked before
  //    the identity state so a field sharing the spelling never steals the
  //    bare name (the plan's ruling), and a torn identity block never hides
  //    the controls it cannot represent.
  const legacy = uniforms.get(name);
  if (legacy && legacy.control === true) {
    if (poolIndex !== undefined) {
      return { ok: false, code: UNIFORM_NOT_POOLED, message: notPooledMessage(name) };
    }
    return controlTarget(name, legacy);
  }

  const identities = context.identities;
  // MALFORMED is a family: `IDENTITY_MALFORMED + reason index`, so a magic
  // failure is 3 and a truncation 2. Anything past VALID is unreadable.
  if (identities && identities.state >= IDENTITY_MALFORMED) {
    const facts = uniformIdentityFacts(identities, name);
    return {
      ok: false,
      code: UNIFORM_MALFORMED,
      message:
        `setUniform: cannot resolve '${name}': the payload's uniform identity ` +
        `metadata is unreadable (${facts.reason}); recompile it with this pngine, ` +
        `or run it on a runtime that matches the payload`,
    };
  }

  if (identities && identities.state === IDENTITY_VALID) {
    // 2. A fully qualified spelling is looked up exactly.
    if (typeof name === "string" && name.includes(":")) {
      return resolveIdentityName(identities, name, true, poolIndex, counter);
    }
    // A non-string cannot be a uniform spelling; keep the legacy refusal
    // rather than coercing it into a bare key.
    if (typeof name !== "string") {
      return { ok: false, code: UNIFORM_UNKNOWN, message: unknownMessage(name) };
    }

    // 3. A bare path resolves only when one destination carries it.
    const destinations = identities.barePaths[name];
    if (!destinations || destinations.length === 0) {
      return { ok: false, code: UNIFORM_UNKNOWN, message: unknownMessage(name) };
    }
    if (destinations.length > 1) {
      // 4. Ambiguous: refuse, and name every qualified spelling the host can
      //    use. The order is the wire's, so the message is deterministic.
      return {
        ok: false,
        code: UNIFORM_AMBIGUOUS,
        spellings: [...destinations],
        message:
          `setUniform: '${name}' is ambiguous: ${destinations.length} uniform ` +
          `destinations carry that name; use one of the qualified spellings: ` +
          destinations.join(", "),
      };
    }
    return resolveIdentityName(identities, destinations[0], false, poolIndex, counter, name);
  }

  // Absent metadata: the old payload's routing, byte for byte. The one
  // addition is a diagnostic when the legacy parser saw the same bare name
  // more than once — routing still follows today's last-parsed record.
  if (!legacy) return { ok: false, code: UNIFORM_UNKNOWN, message: unknownMessage(name) };
  if (poolIndex !== undefined) {
    return { ok: false, code: UNIFORM_LEGACY_SELECTOR, message: legacySelectorMessage(name) };
  }
  const resolved = legacyTarget(name, legacy);
  if (context.duplicates && context.duplicates.has(name)) {
    resolved.warning = {
      code: "legacy-ambiguous",
      message:
        `setUniform: '${name}' is declared by more than one uniform destination in ` +
        `this pre-identity payload; keeping the legacy last-parsed destination ` +
        `(buffer[${legacy.bufferId}] + ${legacy.offset}). Recompile to address each ` +
        `destination by its '<buffer>:<path>' spelling`,
    };
  }
  return resolved;
}
