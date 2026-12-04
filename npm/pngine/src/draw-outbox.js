// A bounded, opt-in outbox for host-side draw messages.
//
// The stock player posts every draw straight to the Worker. That path is
// lossless PER KIND — a draw carrying uniforms/buffers/textures (host write
// maps) or pointer (one-shot input lanes) is never dropped by the worker's
// supersession rule — but a worker that stalls leaves every posted message in
// its queue. This module is a pure model of the explicit policy the plan asks
// for when a host wants a bound; it is not exported, and it is not wired to the
// stock player or `play()`. Step 6's protocol decision (DRAW ack, DRAW marker,
// or an acknowledged sink) is the closing condition for that integration:
//
//   - the default outbox is LOSSLESS and unbounded (capacity Infinity): every
//     enqueued message is retained, nothing is silently dropped;
//   - a finite capacity refuses the next message with a named
//     `PngineBackpressureError` (`code: "backpressure-full"`) instead of
//     discarding one — the caller decides whether that is fatal;
//   - the opt-in coalescing mode (`coalesce: true`) may replace a pending
//     RECONSTRUCTIBLE message with a newer one. It never merges fields across
//     ticks: the whole record (message + tick identity) is replaced, so a draw
//     can never carry one tick's time beside another tick's inputs;
//   - non-reconstructible writes (host uniforms, buffer bytes, texture bytes)
//     are never replaced, merged or dropped. They stay in FIFO order and either
//     fit or are refused by name.
//
// The bound is the outbox's `capacity` (2 by default in coalescing mode: at
// most one reconstructible draw and one non-reconstructible message). A
// reconstructible draw may only replace the outbox's LAST entry; once a
// non-reconstructible write is queued after it, a newer draw cannot jump ahead
// of that write's causal order.
//
// This module is pure: no timer, no worker, no clock. A sink acknowledges each
// message explicitly: `true` means accepted, `false` means "still stalled".
// Anything else — including `undefined`, which is what a real
// `Worker.postMessage()` returns — is NOT an acknowledgement; `drainDraws`
// reports it and leaves the message queued. The caller owns the drain signal.
//
// BUNDLE CONTRACT: functions-only, no top-level mutable state.

import { PngineBackpressureError } from "./errors.js";

/**
 * A refuse-not-drop result: the outbox is at capacity and the message was not
 * retained. `code: "backpressure-full"` is the machine-readable half.
 * @typedef {import("./errors.js").PngineBackpressureError} BackpressureError
 */

function backpressureError(outbox, message) {
  return new PngineBackpressureError(
    `draw outbox is full (${outbox.entries.length}/${outbox.capacity} pending): refusing '${message?.type ?? "message"}' with backpressure-full; nothing was silently dropped`,
    { capacity: outbox.capacity, pending: outbox.entries.length },
  );
}

/**
 * A fresh outbox. `coalesce` is the explicit host opt-in; `capacity` is the
 * maximum number of retained messages. The default is lossless and unbounded;
 * the coalescing default holds two (one reconstructible + one write).
 *
 * @param {{coalesce?: boolean, capacity?: number}} [options]
 */
export function initialDrawOutbox(options = {}) {
  const coalesce = options.coalesce === true;
  const capacity = options.capacity === undefined ? (coalesce ? 2 : Number.POSITIVE_INFINITY) : options.capacity;
  if (capacity !== Number.POSITIVE_INFINITY && (!Number.isSafeInteger(capacity) || capacity < 1)) {
    throw new TypeError(`draw outbox capacity must be a positive integer or Infinity, got ${String(capacity)}`);
  }
  return { coalesce, capacity, entries: [] };
}

/**
 * Queue one draw message.
 *
 * `reconstructible: true` is a host promise that the message's inputs can be
 * recomputed for a newer tick (the plan's "the hook can recompute current
 * inputs"). It is only honoured in coalescing mode, and only for the outbox's
 * last entry. A hook-driven message should carry its tick identity in `tick`
 * (`{time, frameIndex}`); it travels with the record and is replaced whole.
 *
 * @param {{coalesce: boolean, capacity: number, entries: object[]}} outbox
 * @param {object} message
 * @param {{reconstructible?: boolean, tick?: object|null}} [options]
 * @returns {{outbox: object, entry: object|null, error: BackpressureError|null}}
 */
export function enqueueDraw(outbox, message, options = {}) {
  const reconstructible = options.reconstructible === true;
  const tick = options.tick ?? null;
  const entries = outbox.entries;

  if (outbox.coalesce && reconstructible && entries.length > 0) {
    const last = entries.length - 1;
    if (entries[last].reconstructible) {
      const next = entries.slice();
      const entry = { message, reconstructible, tick };
      next[last] = entry;
      return { outbox: { ...outbox, entries: next }, entry, error: null };
    }
  }

  if (entries.length >= outbox.capacity) {
    return { outbox, entry: null, error: backpressureError(outbox, message) };
  }

  const entry = { message, reconstructible, tick };
  return { outbox: { ...outbox, entries: [...entries, entry] }, entry, error: null };
}

/**
 * A sink that cannot acknowledge a message must return exactly `false`; a
 * `true` return is the only acceptance signal. `undefined` is not "drained" —
 * a real `Worker.postMessage()` returns it, and inferring acceptance from it
 * would silently discard a message the sink never confirmed.
 *
 * The drain stops at the first refusal, unacknowledged return or throw. The
 * returned outbox is the caller's next state: every entry BEFORE `posted` was
 * accepted and is already gone, so a later retry cannot post it twice; the
 * failing entry and everything behind it stay queued. `error` is null on a
 * clean stall, the sink's thrown value when it threw, and a TypeError when the
 * sink returned something other than a boolean acknowledgement.
 *
 * @param {{coalesce: boolean, capacity: number, entries: object[]}} outbox
 * @param {(message: object) => boolean} sink
 * @returns {{outbox: object, posted: number, error: unknown}}
 */
export function drainDraws(outbox, sink) {
  let posted = 0;
  let error = null;
  for (const entry of outbox.entries) {
    let acknowledged;
    try {
      acknowledged = sink(entry.message);
    } catch (cause) {
      error = cause;
      break;
    }
    if (acknowledged === false) break;
    if (acknowledged !== true) {
      error = new TypeError(
        `drainDraws: the sink must acknowledge each message with true (accepted) or false (stalled); got ${String(acknowledged)} — an undefined return (the Worker's own) is not a drain signal`,
      );
      break;
    }
    posted++;
  }
  return { outbox: { ...outbox, entries: outbox.entries.slice(posted) }, posted, error };
}
