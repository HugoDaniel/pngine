// Host side of pass profiling, for the dev profile (Clock plan §4).
//
// `setPassProfile` opts a running instance in; nothing is collected until a
// host calls it, and `setPassProfile(p, null)` opts out again. The collector
// itself lives in the worker (src/pass-profile.js); this file only carries the
// opt-in down and the reports up, on the instance's own worker.
//
// Reports are DIAGNOSTIC. A timestamp is never routed back into a control, a
// uniform or a quality decision by the runtime (VGPU-18's no-GPU-feedback
// contract); what a host does with the numbers is its own, separate decision.
//
// BUNDLE CONTRACT: concatenated into the dev bundle by bundle.cjs, so this
// file is functions-only — a top-level const would collide in the merged scope.

/**
 * Opt in to pass profiling, or out again with `null`. Returns `p`, like every
 * verb; a destroyed handle returns `p` and posts nothing.
 *
 * Pass identity is positional: the 4.5 payload names no pass, so a row's
 * `passIndex` is the step's ordinal among the frame's declared GPU-pass steps
 * (`prepare` 0, `drawHats` 1, `picture` 2 for Clock). Reports arrive one per
 * submission, when every row in it is final — a report that waited on the GPU
 * arrives late and still names its `sequence`, so sequences may arrive out of
 * order.
 *
 * @param {import("./init-core.js").Pngine} p
 * @param {import("./pass-profile.js").PassProfileOptions & { onReport?: (report: import("./pass-profile.js").PassProfileReport) => void } | null} options
 * @returns {import("./init-core.js").Pngine}
 */
export function setPassProfile(p, options) {
  const i = p._;
  if (!i) return p;
  if (options !== null && (typeof options !== "object" || Array.isArray(options))) {
    throw new TypeError("setPassProfile: options must be an object or null");
  }
  /** @type {any} */
  const bag = i;
  bag.passProfileReport = options?.onReport ?? null;
  const worker = bag.worker;
  if (!worker) return p;
  if (!bag.passProfileListening) {
    bag.passProfileListening = true;
    worker.addEventListener("message", (e) => {
      if (e.data?.type !== "passProfileReport") return;
      bag.passProfileReport?.(e.data.data);
    });
  }
  // The callback stays here; only plain settings cross to the worker.
  const { mode, maxInFlight, passesPerBatch, expiryMs, queueDelayWindow } = options ?? {};
  worker.postMessage({
    type: "passProfile",
    options: options ? { mode, maxInFlight, passesPerBatch, expiryMs, queueDelayWindow } : null,
  });
  return p;
}

/**
 * The collector's state: mode, whether timestamps are being written, how many
 * batches are retained or in flight, and what has been reported so far. Null
 * when none is collecting, the instance is destroyed, or the worker did not
 * answer within the request budget.
 *
 * @param {import("./init-core.js").Pngine} p
 * @returns {Promise<import("./pass-profile.js").PassProfileSummary | null>}
 */
export function getPassProfile(p) {
  const i = p._;
  if (!i) return Promise.resolve(null);
  const worker = i.worker;
  if (!worker) return Promise.resolve(null);
  return new Promise((resolve) => {
    let settled = false;
    /** @type {ReturnType<typeof setTimeout>} */
    let timer;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      worker.removeEventListener("message", handler);
      resolve(value);
    };
    const handler = (e) => {
      if (e.data?.type === "passProfileSummary") finish(e.data.data ?? null);
    };
    // The same 2000 ms budget anim.js's get* queries allow a worker reply.
    timer = setTimeout(() => finish(null), 2000);
    worker.addEventListener("message", handler);
    worker.postMessage({ type: "getPassProfile" });
  });
}
