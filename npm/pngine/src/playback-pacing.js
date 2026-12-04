// Pure frame-pacing schedule for play({ fps }).
//
// The clock is monotonic wall time supplied by the caller; this module owns no
// timer and no RAF. The schedule is an anchor plus the last slot index drawn:
//
//   slot(now) = floor((now - anchorMs) / 1000 * fps)
//
// One draw happens for the first display frame whose slot is greater than the
// last drawn slot; every skipped display frame is one that landed before the
// next target slot. Because the slot is derived from the anchor (not from the
// previous frame's delta), a fractional target accumulates: 24 fps on a 60 Hz
// display draws at 41.7 ms, 83.3 ms, … rather than truncating 41.67 to the
// nearest 16.67 ms frame every time.
//
// A long stall can advance several slots between display frames. The schedule
// draws exactly once at the current time and records the CURRENT slot, so the
// missed slots are skipped rather than replayed one per following frame. The
// playback reducer's own time (and the hook's deltaTime) still passes through
// the whole gap; pacing skips draws, it does not rebase the clock.
//
// BUNDLE CONTRACT: this file is concatenated into the viewer/dev bundles
// (bundle.cjs buildInlinedProfileBundle) and must stay functions-only.

/** A schedule anchored at `nowMs` with nothing drawn yet. */
export function initialPacing(nowMs) {
  return { anchorMs: nowMs, slot: 0 };
}

/**
 * One display frame against the schedule.
 *
 * @param {{anchorMs: number, slot: number}} pacing
 * @param {number} nowMs - monotonic wall time
 * @param {number} fps - finite number greater than zero
 * @returns {{due: boolean, pacing: {anchorMs: number, slot: number}}}
 */
export function paceFrame(pacing, nowMs, fps) {
  const elapsedSeconds = (nowMs - pacing.anchorMs) / 1000;
  // The epsilon absorbs binary dust at exact boundaries (two 60 Hz frames are
  // 0.03333333333333333 s, whose ×30 product can be 0.9999999999999999). It is
  // far below a display frame, so it cannot pull a real early frame forward.
  const slot = Math.floor(elapsedSeconds * fps + 1e-9);
  if (slot <= pacing.slot) return { due: false, pacing };
  return { due: true, pacing: { anchorMs: pacing.anchorMs, slot } };
}
