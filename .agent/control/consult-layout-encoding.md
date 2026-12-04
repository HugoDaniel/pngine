# Ruling: use the full tree on current evidence; select finally on the real corpus

**Decision: A — the full instance tree (`PNLA`) — is the encoding to use in the current,
unpublished wire implementation. Reverse the automatic choice of B. Do not introduce an
unmeasured hybrid.** The existing corpus measurement gives A **6,994 B**, B **7,134 B**, A
smaller on **35 of the 40 compiling cases**, B smaller on **5**, and per-document maxima of
**309 B (A)** versus **311 B (B)**. B therefore costs 140 B overall and does not even improve
the measured worst case (`9ac09e1f:tests/fixtures/layout/block-sizes.json`, `totals`; the same
numbers are recorded in `9ac09e1f:docs/plans/vgpu/06-general-layout-packing.md:221-277`).

This is a pre-publication decision, not permission to skip the missing real-document
measurement. Before the format is published, apply the selection rule below to the full example
corpus. If B wins that honest comparison, switch to B before payloads escape and satisfy the
semantic requirements below. A is the choice supported by the evidence that exists today; the
synthetic scaling probes are reasons to measure real repetition, not evidence that real
documents favor B.

## 1. Why A follows the block's purpose and the existing numbers

The block exists so a **host** can walk a reflected layout and pack a value. It is not executor
scheduling input, and the executor need never read it
(`docs/plans/vgpu/06-general-layout-packing.md:5-14,51-62`). A directly represents the instances
that walker visits, including each node's offset and the complete member/element structure. B
adds type interning and leaf indirection. That machinery is justified only when measured sharing
repays it.

On the 41-case semantic corpus, one declaration-refused case has no compiled payload, leaving 40
measured documents. Those documents contain only 964 B of bytecode in aggregate, while A and B
are about 7 KB each. A large ratio on such a document says that a one-struct synthetic wrapper is
small; it does not show that a different encoding saves bytes. In fact the threshold selects the
larger representation in aggregate, on most documents, and at the measured maximum. That is the
opposite of the plan's compactness purpose.

The four scaling probes do show a real property of the serializers: B wins 453–867 on 16 scalar
members, 1,456–3,214 on 64 scalar members, and 1,462–6,174 on eight repeated bindings, while A
wins 304–306 on the array-of-struct probe
(`9ac09e1f:tests/fixtures/layout/block-sizes.json:814-855`). They are synthetic scaling evidence,
not real-corpus totals. One artifact note is also wrong: `struct-16-f32` says "A is smaller" even
though its own bytes and `bWins` say B. Correct that prose when the worker regenerates the
artifact; the numbers, not that note, govern this ruling.

A hybrid has no serialized measurements at all. It would add another wire contract and reader
without a demonstrated need. If neither A nor B is acceptable after the real-corpus run, prototype
the hybrid in the same test-only serializer, prove model parity, and measure it before choosing
it. Do not put it directly into production as a compromise.

## 2. The honest measurement and selection rule

### Corpus

Measure **both**, for different purposes:

1. **The 41 shared layout cases.** These are the semantic and adversarial type corpus: matrices,
   f16, nesting, attributes, large counts/offsets, runtime-sized arrays, and invalid host writes.
   Report the 40 compiling documents and the declaration-refused document separately. Never pad
   the size comparison by treating the refused declaration as a zero-byte layout.
2. **The complete real example corpus.** This is the **size-selection corpus**: every valid
   `examples/**/*.sjon`, excluding `examples/invalid/`, plus `tests/fixtures/capabilities/`, using
   the existing parity-corpus enumeration. Plan 02 describes that set as 214 documents at its
   recording point (`docs/plans/vgpu/02-target-capability-contracts.md:291-299`); enumerate the
   current set and record the actual count rather than hard-coding 214. Compile complete documents
   and reflect **every binding root in each document**, so repeated modules, bindings, and types
   actually exercise deduplication. Do not wrap each type in a new one-line document.

Keep the synthetic scaling probes as stress rows, clearly excluded from the selection totals.

### Metrics

For every document and in aggregate, record:

- **Absolute raw block bytes and payload delta**, including total, maximum, and distribution. The
  primary comparison is total absolute metadata bytes over the real corpus, not a percentage.
- **Payload ratios with an explicit denominator.** The current artifact's
  `aPercentOfPayload = A / baselinePayload` is a block-to-baseline ratio, not A's share of the
  final artifact. If reporting final share, use `A / (baselinePayload + A)` and likewise for B.
  Percentages are explanatory, never a hidden selector.
- **Bytes per writable leaf**, with the fixed header/type/member costs included. Report N/A for a
  document with no writable leaves rather than dividing by zero. Define writable leaves using the
  host contract, not simply every WGSL non-struct node.
- **Deduplication and repetition:** binding-root count, total type-instance count, unique type
  count, and `1 - uniqueTypes / typeInstances` (N/A at zero instances). Separately identify
  documents with repeated root shapes and repeated nested/member types, and report the actual
  bytes saved by interning on those documents.
- The baseline compiled payload bytes, final payload bytes for each candidate, and the commands,
  commit, and toolchain used. Use the same compiler and serializer inputs for A and B.

### Selection rule

**There is no 25% trigger, 4,096 B trigger, or other encoding-selection threshold.** Choose the
encoding with the smaller **total absolute metadata bytes over the complete real example
corpus**. On an exact total tie, choose the smaller maximum absolute per-document block; if that
also ties, choose A because it is the plan's direct full-tree default and needs no type-interning
machinery.

The 41-case corpus must pass semantic round trips for whichever encoding wins, but its synthetic
payload ratios do not choose the encoding. A genuine parser/allocation resource cap is a separate
fail-closed safety limit with its own rationale; it must not silently switch the wire to a larger
encoding.

## 3. The threshold decision and where the rule belongs

The task expressly asked the worker to propose and document a threshold in the plan record
(`.agent/control/task-p06-t3-wire.md:18-35`), so the mere fact that an implementer drafted the rule
is not the process violation. **These particular 25%/4,096 B values and their automatic ANY-case
OR rule are not acceptable as the final decision rule.** They have no measured or stated product
requirement behind them, use tiny synthetic documents as hard gates, and select a larger block.
The task also called for a percentage of the payload's **bytecode**, while the implementation used
the whole compiled payload (`.agent/control/task-p06-t3-wire.md:33-35` versus
`9ac09e1f:scripts/measure-layout-block.mjs:18-27,40-47`). That is another reason not to canonize
this instance.

The VGPU-06 **plan record is the right place** for this encoding-specific rule, beside the checked
measurement and its regeneration command. CONTRIBUTING §20 is the governance precedent, not a
reason to put every metadata choice in CONTRIBUTING: cap changes must be deliberate, measured,
reviewed, recorded, and never derived automatically by a collector
(`CONTRIBUTING.md:830-880`). If PNGine wants a durable repository-wide payload-metadata budget,
that is a separate reviewed policy with a stated requirement; this ruling neither creates nor
moves such a budget.

Accordingly, the worker should replace the 25%/4,096 B selection record with this no-threshold
rule and the real-corpus results. The measurement program may compute and report the winner, but
it may not invent the policy or turn an arbitrary ratio into a wire mandate.

## 4. What B must preserve if the real corpus selects it

It would be inaccurate to claim that the measured B is merely a list of scalar leaves. Its type
rows retain named members, relative member offsets, elements, sizes, alignments, strides, counts,
runtime-sized state, matrix/vector/scalar facts, and attributes; bindings retain a root type; and
its test serializer emits every maximal non-struct node, not just a public writable subset
(`9ac09e1f:tests/npm/layout-block-sizes.mjs:16-25,44-59,320-405`). Those features are mandatory,
not optional optimizations.

**No required WGSL packing semantic has been shown to be lost by the measured B on the current
corpus.** There is nevertheless a contract question to settle. A stores an offset on **every node
instance** (`9ac09e1f:tests/npm/layout-block-sizes.mjs:202-249`). B removes offset from type
identity, stores relative offsets on members and absolute offsets on non-struct leaves, and has no
root-offset field in its binding row
(`9ac09e1f:tests/npm/layout-block-sizes.mjs:323-344,393-419`). Consequently, A can directly
represent arbitrary, noncanonical per-instance/root offsets that B cannot generally reconstruct.
For valid canonical WGSL layouts those offsets may instead be derivable; the corpus does not prove
a loss, and preserving redundant instance identity is not itself a packing requirement.

If B wins, compensate explicitly in one of two ways:

- make **binding-root offset zero** and canonical derivation of every other instance position from
  member offsets and array strides a validated wire invariant, including a proved way to recover
  any needed physical base; or
- add root/instance offset rows so the host can reconstruct every addressable node without that
  invariant.

Do not assume the invariant silently. A whole-value packer must receive the same physical base and
layout it would obtain from A. If B instead drops all but public writable leaves, it also loses
non-writable/unsupported instances and can lose ancestor context; retaining the complete root type
graph and the facts listed below is how the block compensates.

In addition, whichever encoding wins must preserve:

- member names, order, hierarchy, and duplicate-path refusal;
- struct/array ancestors, not only their packable descendants;
- natural and overridden size/alignment, stride, count, and runtime-sized state;
- non-writable, atomic, unsupported, and otherwise uncertain nodes as distinguishable facts; and
- explicit host-writability policy. Public writability cannot be inferred from WGSL type alone
  (`docs/plans/vgpu/06-general-layout-packing.md:46-49`). If leaf presence is used as a writable
  index, absence must not erase the node's layout or conflate non-writable with nonexistent.

The canonical leaf table may accelerate the one recursive packer; it must not become a second
packer with weaker layout or writability semantics.

## 5. Wire decisions to settle now

| Decision | Ruling now | If changed after publication |
|---|---|---|
| Header flag | **Use bit 9**, the next bit after identity's bit 8. Keep the 40-byte header and add no offset. Empty/no-layout output leaves bit 9 clear and writes no block. | Repurposing the bit would make feature detection ambiguous and require compatibility handling. |
| Placement | **Uniform-table tail**, after the legacy name blocks and after PNID when identity is present; otherwise at the legacy cursor. Bound the block by its declared length and the uniform section. Old count-bounded readers ignore it. | A second location would need permanent dual-location readers and fail-probes. |
| Host/executor boundary | **Host-only.** No executor read or required executor input; preserve the block byte-for-byte through render/embed/reserialization. | Dropping it later silently removes the only general packing metadata; making the executor consume it violates the plan and risks executor growth. |
| Magic/version | For A, use the measured **`PNLA`** block magic and block version **1**, with declared length. Do not raise the global PNGB/executor ABI version merely for this additive host-only tail. | If no PNLB payload has escaped, replace the draft now. If one has, retain a PNLB reader or otherwise version/distinguish it; never silently redefine published PNLB v1 bytes. |
| Unknown block version | Return an explicit **unsupported-version** result. Do not report the block as absent and do not re-enable legacy packing for fields that require the new layout. | Relaxing this later can turn unsupported metadata into silent mispacks. |
| Unknown kind in a supported block version | Implement the plan's **skip-with-explicit-unsupported** rule. Retain/skip the fixed-width node safely, mark the affected path or subtree unsupported, and never interpret it as f32. Independent known paths may remain usable when all generic counts, indices, and bounds are valid. | A whole-block parse error is stricter than the plan's per-kind skip rule; changing it after callers depend on the error behavior is avoidable now. Unknown kinds with impossible generic structure remain malformed, not partially trusted. |
| Malformed known content | Keep typed, fail-closed errors for bad counts, offsets, references, duplicates, cycles, truncation, and lengths. Present-but-malformed is never equivalent to flag-clear/old metadata. | Fallback added later would silently weaken compatibility and safety. |

These choices preserve the useful parts of the current draft while changing the encoding decision
before a payload compatibility tail exists.

## Evidence and scope

I pinned the measurement evidence to commit `9ac09e1f` because the live worktree contained ongoing
worker edits and the checked artifact changed during this consultation. A read-only Node check of
`git show 9ac09e1f:tests/fixtures/layout/block-sizes.json` recomputed 41 cases / 40 compiled,
20,864 baseline payload bytes, 964 bytecode bytes, A = 6,994, B = 7,134, A/B winners = 35/5, and
max A/B = 309/311. The scaling-probe figures above come from the same committed artifact.

GitNexus MCP resources and graph tools were not exposed, so graph coverage was unavailable. The
ruling uses the cited plan, serializer, fixture, task, CONTRIBUTING, and ABI sources; it infers no
safety from missing graph edges. An independent reviewer was requested but could not start because
its service reported its weekly/monthly limit exhausted; the completed review pass was therefore
a self-review.

This consultation edited only `.agent/control/consult-layout-encoding.md`. It did not edit source,
plans, public docs, fixtures, or budgets, and it ran no product test suite because it made no
product change. The worker owns the red-first implementation changes, regeneration, and gates.
