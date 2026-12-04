# Ruling: retain VGPU-09's one-time slot; close plan 09 as a subset

**Decision: KEEP the widened `:init` slot as landed at `09177aad`, but mark VGPU-09
`Subset landed`, not complete.** The scheduled-work measurements, explicit lifecycle,
command parity, and absence of new executor code justify retention. They do **not**
establish a real-GPU speedup, later-frame pixel equivalence, or completion of every
surface/contract cell. Missing timings are **unmeasured**, not evidence of no benefit.

This ruling keeps queue, offscreen-render, compute, and named-group init work in the
compiler/default executor. It does not limit the source feature to the two 1 MiB
examples. It also does not promote mock command evidence into browser,
native/headless, pixel, or performance evidence. A fresh export probe below establishes
an animated-HTML correctness gap: retaining the core feature is not approval of that
surface's current behavior, which needs a no-GPU emit-once fix or explicit refusal.

## Evidence checked

The requested worktree was clean on `agent/pngine50` at
`09177aad577eca36fdc1a77fe9b13aaa62287a63`. I read the plan, recurrence and lifecycle
records, Task 1–6 reports, review rounds, current compiler/executor paths, public
reference, examples, and roadmap indexes.

Fresh non-GPU checks in this consultation:

- `node scripts/measure-upload-recurrence.mjs --check` exited 0: the five-document,
  60-frame recurrence artifact is current.
- The five focused Node files covering recurrence, init parity, init contract,
  lifecycle, and host writes passed **40/40**, with zero skips/failures.
- `zig build test-init-parity test-once-wire test-once-wire-reference
  test-once-wire-shipping --summary all --cache-dir /var/tmp/zigcache-pngine` exited 0:
  **13/13** tests passed. Zig replayed a cached `failed command:` line for `once-wire`
  while reporting `18/18 steps succeeded`; this run is not being presented as a
  pristine-log or real-device gate.
- A stdin-to-stdout `pngine render - --html --unpack -o -` probe used a document with a
  one-time static `write-buffer`, a recurring `pngine-inputs` write, and a draw. Export
  exited 0. The generated frame function `F()` contains **both** writes and ends in
  `requestAnimationFrame(F)`, so the supposedly one-time buffer write recurs. This is a
  direct static-export counterexample, not an inference that the exporter “should” work.
  The probe wrote no output file and changed no repository file.

No GPU frame was submitted and no pixel or GPU duration was measured by this
consultation. GitNexus tools were unavailable in the Code Mode catalog, so graph
coverage is absent; the evidence here is source, history, committed artifacts, and the
commands above, not a negative graph result.

## 1. Step 9: sufficient to retain, not sufficient to complete

The evidence is sufficient to **keep the feature as landed** for three independent
reasons:

1. The recurring static work is measured, substantial for the large-upload documents,
   and reproducible rather than inferred from source shape.
2. The landed semantics are useful apart from bandwidth: the author states that setup
   happens once per loaded/device-generated state, with explicit ordering, lifecycle,
   and refusals instead of an implicit cache.
3. The queue lowering adds no opcode or executor implementation. It reuses the
   shipping `define_pass` / `exec_pass_once` machinery, and the old compute-init corpus
   remains byte-identical.

Step 9 has **two unfinished halves**, with different host requirements:

1. **The after-landing scheduled-call/byte comparison is unmet but closable on this
   host.** The existing 60-frame table is a pre-landing measurement plus a
   counterfactual; Task 5's synthetic fixture proves command parity, but is not an
   after-landing measurement of the real textured-cube/MSDF programs. None of the five
   measured documents has an init-only twin in `examples/`. Build those twins and run
   the same recurrence instrument over per-frame and init-only versions, recording the
   actual delta rather than only multiplying the baseline.

   That work must also add positive once-only coverage for the two opcodes that carry
   the measured bytes: `write_texture` and `copy_external_image_to_texture`. The parity
   fixture currently covers `write_buffer` and `copy_texture_subresource`; the external
   image fixture is a failure-path test. Source inspection shows the shipping executor
   has pass-body routes for both measured opcodes, so this is a test/coverage gap, not
   a claimed executor defect.
2. **The real-measurement comparison is unmet and GPU-gated.** There are no real GPU
   timings, and the planned per-frame/init-only document twins have not been run on a
   GPU. Provision a host with a real GPU and run the actual twins—at minimum the two
   textured-cube twins requested by the plan—under the same artifact, canvas, time,
   frame, and warmup conditions. Record actual before/after calls and scheduled bytes,
   startup and steady-state frame measurements, backend and provenance, and
   payload/runtime costs. Use GPU timestamps where the selected backend supports them;
   otherwise label host wall-clock measurements honestly rather than calling them GPU
   durations. Include later frames, not just frame 0.

A future measured regression can reopen the scope decision; absence of a local timing
lane cannot. Conversely, the absence of a GPU does not justify deferring the scheduled
after-landing half that this host can already produce.

## 2. What the measured benefit is

The counterfactual is the removal of the following **scheduled static queue work over
60 frames**, under the recurrence record's stated assumptions (constant source, correct
init-only lifecycle, no conflicting host write, resize/recovery inside the window, or
frame pass whose mutation the recurring write must undo):

| Document | Removed static calls / 60 | Removed scheduled static bytes / 60 | Evidence boundary |
|---|---:|---:|---|
| `textured_rotating_cube` | 60 | **62,914,560 B** | Measured 1,048,576 B on each of 60 frames; the separate 16 B/frame runtime input still recurs. |
| `webgpu_text_msdf` | 60 | **62,914,560 B** | Same measured split; its 16 B/frame runtime input still recurs. |
| `mip_chain_view` | 120 | **3,383,040 B** | Two static level-0 writes per frame. Render-pass mip generation is not included in these upload bytes. |
| `normal_map` | **180** | 720 B in the mock record | The call count is reliable; the byte count is a 1x1 placeholder and is not a bandwidth claim. |
| `simple_triangle` | 0 | 0 B | Zero control. |

Thus each 1 MiB document accounts for 62,914,560 B over 60 frames; **together they
account for 125,829,120 B**, not 62,914,560 B combined.

A distinct `:init` queue costs one synthetic compute pass definition (with its generated
`{}` descriptor) and uses the existing `exec_pass_once` marker. No executor variant grew
and no wire record was added. For `normal_map`, all three copies live in one `upload`
queue, so one synthetic pass can remove 180 scheduled calls over 60 frames.

That is a real **call-avoidance opportunity**, but not proof of a meaningful command-
overhead timing win. The mock's 12 B/frame and 720 B/60 values must not be used for that
argument; the JPEG-header-derived 3,145,728 B/frame figure is also only an estimate.
Accordingly:

- the performance evidence is not limited to the two 1 MiB documents, because
  `mip_chain_view` also has measured bandwidth and `normal_map` has measured call
  recurrence;
- `normal_map` does **not independently prove a performance benefit**; and
- general retention is justified by the declarative lifecycle plus zero executor-code
  delta, with scheduled call/byte reduction as supporting evidence—not by a claimed
  normal-map timing result.

One cost distinction must survive the decision: the **slot lowering** moved no executor
variant or bundle cap, but Task 6's necessary init-failure hardening was not zero-cost
in the browser runtime. Commit `b25430b3` records `viewer.mjs` **136,282 → 137,156 B**
(+874), `dev.mjs` **142,187 → 143,060 B** (+873), the matching play-runtime/cap changes,
and unchanged `core.mjs`. Plan 09's final measurement note must include those costs and
must not say that the whole landed plan moved no bundle cap.

## 3. The semantics promise survives, with an attribution limit

The landed compiler and default reference/shipping executor design keeps the plan's
central promise; the separately gated static-export surfaces do not all keep it yet:

- **Predeclared:** the compiler flattens the accepted init groups and emits one
  synthetic pass per distinct init queue before the frame definitions. There is no
  runtime discovery or GPU-driven scheduling.
- **Ordered:** `emitFrameInit` emits existing once markers in authored leaf order;
  first-frame init precedes `:before` and `:perform`. Task 5's frame 0 / frame 1 /
  later-selected-frame streams match across reference and shipping executors, and the
  `:before` negative control still recurs.
- **Lifecycle-explicit:** once-ness is keyed by pass id and reset by load/reload/device
  recovery, not inferred from pixel contents, time, or a resource-generation cache.
  Canvas, guard, duplicate, cycle, unresolved-asset, runtime-input, and bound violations
  are refused rather than silently patched.
- **GPU-result-independent:** neither the synthetic lowering nor either executor's once
  ledger consumes readback, timestamps, or other GPU results.

The synthetic queue's **actions remain inspectable**, but its **authored identity is
less visible**. `define_pass` carries pass id, type, and descriptor id, not a name.
`inspect` therefore shows the queue's commands in order, not the `<queue>__once` name;
that generated name exists in compiler diagnostics and collision checking. The current
reference says this explicitly, which corrects the earlier review finding. It would be
false to claim name-bearing wire inspection.

The same limit appears at runtime failure: an image-init error carries `source: "init"`,
the underlying code such as `malformed-image`, and the failing operation
(`createImageBitmap`), but not the authored queue name. This does not make the commands
or order less inspectable, but it is a real attribution trade-off, not something to
describe away. A name-bearing payload/inspection format would be a separate additive
wire decision; performance alone does not justify it.

## 4. Plan 09 closes as `Subset landed`, with this remainder

Use the plan set's existing vocabulary exactly: **Landed**, **Subset landed**, and
**open**. Plan 09 is not complete under its own gates and done criteria.

Recommended plan header:

> **Status: Subset landed (2026-11-28); real-pixel, real-performance, static-export and remaining lifecycle/surface work open** · Size: **XL** · Depends on: 01 and 02; full verification uses 03/04 · Created 2026-11-23

Recommended 09 roadmap cell:

> Subset landed (2026-11-28); real-pixel twins, real measurements, static-export correctness and lifecycle work open

Recommended `docs/plans/vgpu/README.md` status line:

> **Status: 01, 02, 05–07 complete (2026-11-27); 03 and 04 subsets landed (2026-11-27 / 2026-11-28), real render and golden evidence open; 09 subset landed (2026-11-28), static-export correctness, real-pixel and real-performance evidence open; 10 Draft plans** · Created 2026-11-23

The arithmetic is **5 complete + 3 subsets + 10 Draft = 18 plans**. The `vgpu/` row in
`docs/plans/README.md` must likewise move 09 out of its **11 Draft** summary to **10
Draft** and name the 09 subset/remainder.

### Open cells and their completion conditions

| Cell | What remains open | What would close it |
|---|---|---|
| **TDD step 6 — real-pixel twins** | The planned `examples/init_texture_upload.sjon` plus recurring twin, `init_render_bake.sjon`, and `init_mip_chain.sjon` are absent. No init-only/per-frame pair has produced real first- and later-frame pixels here. | On a real GPU, compare textured-cube upload, static render bake, and mip-generation twins at equivalent first and later frames. Mip evidence must include the level-0 write and generated render passes. Record artifact/backend/frame provenance and prove that a later frame does not repeat setup or change the image. |
| **Static exporters — D5 correctness, closable now** | The stdin/stdout probe above proves that animated `--html` export silently repeats a one-time queue write: the upload is inside the rAF-driven `F()`. This is a current D5 violation, not merely missing evidence. Source shows both static writers capture one dispatcher run into a per-frame stream; existing write-buffer/write-texture refusals cover mini/flat cases, but do not prove once semantics for every accepted widened render/group shape. | Before advertising those targets, either emit one-time work outside the recurring frame function or refuse every static-capture shape whose once lifecycle cannot be preserved. Add no-GPU export tests for animated init queue and offscreen render/group cases, including `write-texture`; keep existing explicit refusals. Do not wait for a GPU host to do this. |
| **Real browser / native / remaining target gate** | Task 5 is reference dispatcher versus shipping executor through the real worker spine over a recording fake. It is not a browser device binding or GPU submission. The reports do not establish real browser, native/headless, inspector, and every other required export-target behavior. | Execute the widened kinds on each required surface or land its explicit tested refusal. Add the real browser binding/submission lane and native/headless evidence when a provisioned host exists. Do not rewrite Task 5's label to “browser verified.” |
| **TDD step 9 — after-landing scheduled numbers, closable now** | No measured document has an init-only twin, so the table's removed-call/byte totals remain counterfactual. Positive once-only tests do not cover `write_texture` or successful `copy_external_image_to_texture`, the two byte-bearing measured opcodes. | Build the init-only twins, run the existing recurrence instrument on both versions, and record actual saved calls/bytes. Add first/later-frame command tests for both measured opcodes; keep their GPU timing and pixel claims separate. |
| **TDD step 9 — real performance decision** | No real twin timings exist. Host-side baseline compile/boot wall clocks are not GPU durations or an after-landing twin comparison. | Run the real-GPU twin comparison specified in §1 and record actual benefit and all executor/runtime costs. Keep “unmeasured” distinct from “no benefit.” |
| **Long-tail — ephemeral thumbnail/preview generation** | Task 6 pins a live DRAW waiting behind init; it explicitly does not prove an ephemeral thumbnail/preview uses a separate generation or leaves live init/GPU history untouched. | Exercise a separate preview generation/instance and prove no live once-state consumption or mutation, or document and test the supported non-shared path. Any deferral must name the promotion trigger: a preview path that shares the live instance. |
| **Long-tail — static mip-chain ordering** | A `(mip-chain …)` is mechanically admissible in `:init`, but no positive fixture pins level-0 upload followed by ascending generated passes in that slot. | Add a host-runnable compile/command-order test now, with the level-0 queue before the group; close its content claim with step 6's real later-frame pixels. |
| **Long-tail — pools/feedback for widened kinds** | The existing pooled canvas `:ping-pong` compute feedback seed is pinned, but queue/offscreen-render/group init work has no equivalent frame-counter and active-pool parity evidence. | Pin unchanged frame counter, pool phase/member, and submission order across the widened kinds; use real later-frame evidence for GPU contents. Until then this row is open, not covered by the compute-only exception. |
| **Before/after measurement artifact** | Plan lines 159-160 require a note naming actual saved queue calls/bytes and every executor/runtime size change. That artifact does not exist; this verdict only records the baseline and known costs. | Produce the note from the host-closable scheduled twin run, include the exact Task 6 bundle deltas and unchanged executor variants, then append real measurements when the GPU lane runs. |
| **First-frame one-submission contract** | Task 2 pins one submission for reference/shipping mock traces, but the reference still calls sharing that submission incidental while plan lines 92-94 require an explicit cross-runtime contract. Other surfaces are not covered. | Either promote one-submission ordering to a tested public contract on every supporting runtime or explicitly narrow the plan. Do not leave “incidental” and “required” in force simultaneously. |
| **Failed-first-frame once-state** | Task 2's finding remains: on executor status 2/3, the shipping executor marks the one-shot consumed before body execution; the host posts `gpu-error` then `ready`, claims no pixels, and does not retry the init pass. Task 6 deliberately retained and pinned this incidental behavior. | Make an explicit lifecycle ruling with a test: either retry without a partial-ready lie, or accept/document the consumed one-shot with a deferred reason and promotion trigger. The current wording that the failure step still “owns” this decision is stale after Task 6. |
| **Malformed once-record executor parity** | Task 4 records that shipping refuses an unknown `copy_texture_subresource` flags bit while the reference dispatcher accepts it. Compiler-produced synthetic passes now make this pre-existing asymmetry relevant to the long-tail requirement that both executors reject corrupt once work safely. | Add the reference refusal and a two-sided malformed-input test, or explicitly narrow/defer that requirement with its risk and promotion trigger. Do not cite Task 4 as proof that both executors refuse this malformed shape. |
| **Task 6 authored-step error requirement** | The Task 6 brief required a typed image-init error with the step's name. The landed error is typed by phase/code/operation but cannot name the authored queue because the wire has no step name. | Either supply a truthful authored-name mapping through an approved format/diagnostic design, or explicitly approve the narrowed phase/code/operation contract as the final requirement. Until then, do not mark that literal requirement closed. |
| **Task 6 late-capture wording** | The landed test proves that a post-destroy draw and reflection requests settle, make no GPU call, deliver no bytes, and return empty/destroyed state. It asserts no error; it does not perform the brief's literal late capture refused with `readback-unavailable`/destroyed vocabulary. | Exercise the actual late-capture path and either approve the existing no-op/destroyed contract explicitly or implement and pin the requested refusal. Do not call the current test proof of a refusal. |
| **Independent implementation review** | Tasks 4, 5, and 6 have no independent review logs. Task 6 changed production runtime code and bundle budgets. Reviewing this decision artifact does not review those implementation ranges. | Run a fresh read-only review of Tasks 4–6, with Task 6's runtime lifecycle and bundle changes explicitly in scope, and resolve or record its findings before full closure. |

None of these rows earns completion credit or a silent deferral. In particular, lack of
a GPU is not a reason to defer the exporter, scheduled-measurement, opcode-coverage,
ordering, or review work that can run on this host.

Review-round disposition: the Task 2 contract findings were addressed in its fix round;
the rejected-init wedge was then fixed in Task 6. Task 3's runtime-input divergence and
canvas/asset/diagnostic findings were addressed through fix 3. Its last reviewer log at
`93c27789` still requested M1 (shared agreement provenance) and L1 (diagnostic reader);
commits `6cbfc472` and `c06f47c2` add the requested linkage/location tests and fixes.
There is no later fresh re-review log, so cite those concrete fixes/tests rather than
claiming that the earlier `WITH FIXES` verdict approved the final head. No known
Critical/High finding remains unaddressed **in the reviewed Task 2/3 ranges** at
`09177aad`; Tasks 4–6 remain unreviewed, and the explicit correctness, lifecycle, and
contract residues above remain open.

## 5. Claims the record must correct rather than inherit

1. **Plan 09's present-tense baseline is now historical.**
   `09-explicit-setup-and-bake-steps.md:7-10` says `:init` currently runs only compute
   and queue/render work must recur; lines 22-24 say the reference gives static texture
   writes no init-only path. At this head, frame `:init` accepts queues, offscreen render
   passes, compute passes, and named groups. Label those statements “before VGPU-09” or
   replace them with the landed state.

2. **The anticipated wire extension did not happen.**
   Plan lines 45-47 allowed an intentional format extension and lines 87-89 anticipated
   an append-only queue/group encoding. The landed result is no new record, with 33/33
   existing compute-init documents byte-identical to `8051bca4`. The closure note should
   state that reuse of `define_pass` + `exec_pass_once` satisfied the identity/budget
   probe; it should not inherit a new-encoding assumption.

3. **Init-plus-recurring is now a refusal, not a warning/double-run.**
   Plan line 139 still calls for an explicit compatibility decision and warning. The
   landed compatibility decision is `once_duplicate_step`: naming the same step in init
   and recurring work is refused. Distinct forms with identical bodies remain distinct
   pass ids and each runs once. Task 3 recorded that no corpus document used the old
   warned shape; one P6 test fixture was changed to the init-only shape. The closure
   note must carry that intentional source-contract change rather than claiming every
   previously accepted source document compiles unchanged.

4. **`initWritten` was not added.** The plan made it optional, so this is not an
   implementation contradiction, but the final record must state the actual reflection:
   `getBuffers` and `getTextures` expose `frameWritten`, not an `initWritten` field.
   Init-written, host-written, and frame-written remain separate facts; the first is
   established by lifecycle/trace evidence rather than a per-slot reflection bit.

5. **`docs/sjon-reference.md:2149-2160` is directly stale.** Replace the claim that frame
   `:init` is a one-shot compute-pass list and static `write-texture` has no init path.
   The truthful distinction is: `(init …)` remains compute-pass sugar, while a queue
   named in frame `:init` may contain static `write-texture` and runs once; that write
   seeds the destination without marking it `frameWritten`. The same queue in
   `:before`/`:perform` still recurs and marks the destination frame-written.

6. **The reference's failure-owner sentence is stale.**
   `docs/sjon-reference.md:278-284` says plan 09's failure step owns whether the consumed
   one-shot is retried. Task 6 has run and deliberately left it incidental. Replace that
   sentence with the explicit open remainder/accepted-contract ruling required above;
   do not imply the decision is still merely a future implementation step.

7. **The roadmap must show both the subset and the reduced-scope exception.** Update the
   09 cell and both status summaries as in §4. The suggested-order text at
   `docs/plans/vgpu/README.md:127-129` said to land 09 only after the headless/browser
   first/later-frame verification path existed. That precondition was not met; the work
   proceeded under the explicit reduced scope in `consult-headless-scope.md`. Add a
   controller note recording that exception and the open real later-frame evidence,
   rather than rewriting history as though 03/04 had supplied it.

8. **The final measurement note must include the real browser-runtime delta.** It is
   accurate that the one-time lowering added no executor code and moved no executor/bundle
   budget. It is not accurate for plan 09 as a whole to inherit “no bundle cap moved”:
   Task 6's lifecycle fix moved viewer/dev/play budgets by the exact amounts in §2. The
   dated metrics baseline remains a historical measurement and should not be rewritten;
   the current exact caps and the new before/after note carry the current cost.

9. **The generic static-capture support claim is now too broad.** `capabilities.zig`'s
   `frame.structure.single` row includes `exec_pass_once` and marks HTML/flat supported;
   the static writers capture one dispatcher run into frame commands. The direct animated
   HTML probe proves that this does not preserve a one-time queue write. Until emit-once
   or a narrow refusal is implemented and tested, neither the capability registry nor
   plan 09 may claim D5 compliance for the widened slot on that surface.

10. **D4 needs an explicit clarification, not a fictitious hand lowering.** A queue-once
    has no hand-written core twin that expresses the synthetic pass; Task 3 is right that
    no new sugar form was introduced, while the roadmap's D4 sentence also names one-time
    setup. Record the accepted boundary: the authored escape hatch is leaving the queue in
    `:before`/`:perform`, and the required per-frame/init-only twins are behavioral
    oracles, not a byte-identical hand lowering. Those behavioral twins remain open under
    steps 6 and 9.

11. **Retired in-tree site files are not the place to fix public prose.** Task 3 restored
    `site/` because the docs site moved to `site-pngine`. Any still-published compute-only
    `:init` statements in that external repository are a separate documentation follow-up;
    do not reintroduce edits to the retired in-tree copy or count them as evidence that
    this repository's reference was corrected.

This consultation changes no source, plan, public documentation, schema, fixture, or
generated artifact. Those documentation and target-contract edits are instructions for
the plan-closure/follow-up changes, not edits made here. The HTML probe used standard
streams and created no output artifact.
