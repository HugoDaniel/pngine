# Ruling: shrink the identity reader, then fund only its measured residue

**Decision: C first, then A for whatever remains. Reject B and D.** The C pass should make one
structural wire/readers change, not an open-ended minification hunt: keep header flag bit 8, but
move the versioned PNID block into the existing uniform-table tail after the texture-name block;
address names through the payload's main string table; stop serializing names that are derivable;
and retain row offsets rather than eagerly constructing every public row object. Raise only the
budgets still breached after that work, by their exact measured final sizes. If the structural C
pass is not landed, the fallback is A at the already measured 107,666 B viewer / 113,568 B dev /
113,568 B play-runtime cap, not B, D, or a persistent red gate.

This ruling authorizes the VGPU-05 implementation worker to make those exact residue adjustments
in the same reviewed follow-up as C. It does not authorize a rounded increase, new headroom, or a
move in any sibling budget.

## Evidence read and reproduced

Evidence is distinct from the savings estimate below.

- At head `4f0df80670e1fc0f131bbda129247e4de07d52f2`, I ran
  `node --test tests/npm/bundle-gzip.test.js tests/npm/play-runtime.test.js` first. The result was
  1 pass / 2 fail: viewer 107,666 B against 105,284 B and dev 113,568 B against 111,186 B, both
  +2,382 B; the play test failed when its fresh dev build reached that same gate. The tests show
  that the play check is a byte-exact dev artifact with a mirrored cap
  (`tests/npm/play-runtime.test.js:1-15,30-52,88-114`), not an independent runtime feature.
- `npm run test:abi` passed 68/68 here, and
  `node --test tests/npm/uniform-identities.test.js tests/npm/uniform-identity-bytes.test.js`
  passed 6/6. Thus old-payload compatibility is green at the current head; the two reproduced
  failures are the budget gates.
- The current reader duplicates an animation/varint/limits locator
  (`npm/pngine/src/uniform-identities.js:38-98`) before it can inspect PNID. Production-minifying
  that module alone with the repository's pinned esbuild settings produced 2,389 B. In that exact
  output, `readVarint` + `animationLength` + `sectionOffset` accounted for 838 B. These are
  measurements of the current reader, not a prediction of the final bundle delta.
- The current row loop decodes six names per row, although the public object currently retains
  only buffer/path/qualified-name strings among them (`npm/pngine/src/uniform-identities.js:131-183`).
  Its section-local pool is deliberate wire duplication as well
  (`src/bytecode/identity_section.zig:18-20,27-58`).
- The legacy JS parser already owns the uniform-section cursor, section end, `DataView`, and
  decoded main string array (`npm/pngine/src/gpu.js:169-195,225-287`). The pre-PNID Zig reader
  likewise ignores bytes it does not recognize after the known uniform tail blocks
  (`src/bytecode/uniform_table.zig:555-562,641-700`). Therefore an additional flagged tail block
  is compatible with old readers; this is the same extension mechanism already used for buffer,
  control, and texture names.
- The plan permits an additive metadata block **or tail section**, requires newly compiled
  payloads to reject ambiguous bare writes, and says the default viewer should pay only resolver
  size justified by the feature (`docs/plans/vgpu/05-scoped-uniform-identity.md:79-99,154-164`).
  B makes that guarantee package-dependent; D makes it compilation-option-dependent.
- The identity model itself constructs `qualified_name` as `buffer_name + ":" + path` and
  `legacy_name` as `path` (`src/dsl_sjon/identity.zig:345-370`). Storing both as independent wire
  strings is redundant and lets a malformed payload disagree with its own buffer/path facts.
- The legacy uniform field already has a `UniformType` byte and fixed-array element-count byte
  (`src/bytecode/uniform_table.zig:16-23,65-76`). PNID currently keeps only a hash of those facts
  (`src/dsl_sjon/identity.zig:287-295`). A hash can detect disagreement but cannot tell the future
  resolver how to pack a qualified write, especially when PNID's physical offset includes a bind
  slice while the legacy record's offset does not (`src/dsl_sjon/Emitter.zig:6240-6260,6773-6785`).
- The metrics contract explicitly says the report never computes a cap from a measurement
  (`docs/plans/vgpu/01-evidence-and-measurement-baseline.md:171-175`). Cap edits and measurement
  collection are separate actions.

GitNexus MCP tools/resources were not exposed in this consultation, so graph coverage was
unavailable. These findings come from the cited source and the commands above; no absence of a
call edge is being inferred.

## Required C design

### 1. Keep the flag; change where PNID is found

Keep header flag bit 8, the 40-byte header, the `PNID` magic, version, row count, and declared
section length. Put PNID after the texture-name block in the existing uniform-table section. The
cursor after the known tail blocks is its offset; no animation/limits walker and no new header
offset is needed. Existing uniform records keep their widths and meanings.

Newly compiled files will now move later section offsets instead of preserving Task 2a's
zero-offset-move property. That is an acceptable pre-publication trade: old payloads do not change,
and old readers already ignore an unknown uniform tail. Preserve the declared-length rule so an
unknown suffix after PNID is ignored rather than read as identity rows.

### 2. Reuse main strings and remove derived wire facts

Use main-string-table IDs for the four independent names: buffer, module, binding variable, and
path. Intern any missing names only after legacy interning, so existing string IDs and legacy
records do not get renumbered. Remove the section-local name pool and the stored `qualified_name`
and `legacy_name` offsets; derive the former as `<buffer>:<path>` and the latter as `path`, with the
same grammar checks as the compile-time table.

If the names required for the identity block cannot be emitted, fail the compile with a diagnostic.
Do not silently emit a default new payload without the metadata on which ambiguous-write refusal
depends.

### 3. Add the two facts the resolver will need

Add `uniform_type: u8` and `elem_count: u8`, using the existing legacy `UniformType` encoding.
Keep buffer id, group/binding, pool facts, physical offset/size, slice offset/size, layout
signature, and lowerer. With only the two derived name offsets removed and these two bytes added,
the fixed row becomes **43 bytes** (`45 - 2*2 + 2`); the local name pool disappears. Do not expose
the raw buffer id publicly.

The current total row order is sound: retain qualified name followed by the remaining deterministic
tie-breakers (`src/bytecode/identity_section.zig:65-67,299-329`). Compute the qualified sort key
from the derived spelling; there is no reason to churn golden bytes with a new semantic order.

### 4. Make the JS representation compact and lazy

Parse PNID from the existing uniform-parser context into a retained section view
(`bytecode`/`DataView`, row start/count/stride, main `strings`) plus a canonical map from qualified
name to a **row byte offset or conflict sentinel**, not a map of eager per-row objects. The worker
already retains the payload bytes, so this adds no payload copy. Read numeric fields and
materialize a public object only when `getUniforms` (or later the resolver) needs that row. Reuse
main strings rather than decoding a second pool or copying names. Keep own-data-property insertion
for hostile names (`npm/pngine/src/uniform-identities.js:186-205`).

Preserve three states: old/absent metadata, valid metadata, and present-but-malformed/unsupported
metadata. The current empty-Map-for-everything API conflates them
(`npm/pngine/src/uniform-identities.js:16-19,107-123,131-134`); the future resolver must not treat
a flagged but malformed PNID as an old payload and re-enable last-parsed-wins bare routing.

At this Task 2a boundary, `getUniforms` must retain every legacy entry byte-for-byte on old
payloads and must keep the additive canonical shape already pinned:
`{qualifiedName, buffer, path, offset, size, pool, lowerer}`
(`tests/npm/uniform-identities.test.js:55-85`). C may not reduce those fields. The compact row must
also retain everything needed for outline item 3's additive final contract: canonical name,
deprecated legacy alias, buffer, type/element count, binding provenance (module, binding variable,
group/binding), pool, slice/range and ambiguity/conflict status, without raw internal ids. Later
exposure of those fields is additive, not permission to ship a surface-specific subset now.

### 5. Expected order of magnitude

Removing the measured 838 B locator, the second name-pool decoder, and eager unused name/object
work should save **on the order of 10^3 B per affected bundle**, approximately **0.8–1.3 KB**, not
reliably the entire 2,382 B. Plan on a residue around **1.1–1.6 KB** per bundle until the real
build says otherwise. This range is an estimate, not a budget and not evidence of success. The
worker must measure the final combined wire + reader + public-shape implementation; a micro-typed
array conversion that adds code or loses the u64 layout signature is not a win merely because it
is called compact.

## Exact budget-movement rule (A)

Put the durable rule in **CONTRIBUTING.md §20**, replacing its stale generic “measured + ~10%” /
“reset all budgets” wording (`CONTRIBUTING.md:830-866`), and link to it from `docs/measuring.md`
and `docs/publishing.md`. VGPU-05 records this instance's evidence; it is not the permanent policy.

1. **Who:** only the implementer of a deliberate runtime change may propose its cap adjustment, in
   the same reviewed change; no collector, documentation regenerator, or unrelated repair may move
   a cap automatically. This ruling is the controller approval for the VGPU-05 worker's exact
   residue only.
2. **Measurement:** run the production bundler before and after the change with the same pinned
   Node/esbuild toolchain, and record raw and Node-`gzipSync` bytes for every profile, the commands,
   the final isolated build output, and what the remaining bytes buy. Include the attempted C
   representation and its measured saving. Do not hide unrelated baseline creep in this delta.
3. **Amount:** after C, move only a label still over its old cap, and set that cap to its exact
   final measured raw size—no rounding, no new headroom, no sibling move. If it fits the old cap,
   leave that cap unchanged. Core, executor, mini, mini-no-audio, executor-WASM, and `gpu.js` source
   caps stay untouched unless separately breached and separately justified. Set play's
   `MAX_BYTES` to exactly the dev cap because the committed asset is dev byte-for-byte.
4. **Record:** add the dated before/after numbers and rationale beside `SIZE_BUDGETS`, update the
   play mirror comment, and record the final C/A measurement in VGPU-05. If the structural C pass is
   rejected rather than landed, record why and use the exact current fallback values stated above.
5. **Generated claims:** regenerate, never hand-patch, the full-corpus metrics baseline; then render
   the marked public tables from that report. The collector reads the manually reviewed cap from
   `bundle.cjs`; it must never derive or edit the cap itself. Regenerate the committed play runtime
   from final dev bytes and run the red gates again before claiming completion.

## Documentation consequence for each affected claim

- **Root `README.md`:** regenerate the Viewer and Dev raw/gzip cells from the final baseline; their
  current 105,284/111,186 B rows describe the pre-reader runtime (`README.md:66-81`).
- **`npm/pngine/README.md`:** regenerate its viewer/dev raw/gzip rows from the same report rather
  than hand-editing the marked block (`npm/pngine/README.md:228-247`).
- **`docs/architecture.md`:** regenerate its runtime table from that report; executor rows remain
  unchanged because PNID is host-only (`docs/architecture.md:1067-1100`).
- **`docs/publishing.md`:** regenerate its METRICS rows, update its separate checked budget table
  only for caps that actually move, and retain the statement that the committed play runtime is
  byte-exact dev by regenerating that asset (`docs/publishing.md:77-97,125-155`).
- **Plan-01 baseline and play-html measurements:** regenerate the complete corpus because both the
  new PNID encoding and the embedded dev runtime affect artifact rows, not merely the two runtime
  cells (`scripts/report-pngine-metrics.mjs:894-919`; `docs/measuring.md:20-29`).
- **`docs/abi.md` and VGPU-05:** replace the post-animation/local-pool/45-byte-row description with
  the final uniform-tail/main-string/43-byte-row contract and record the measured C/A decision;
  the museum compatibility claim stays (`docs/abi.md:213-242`).
- **VGPU-02 capability registry / `docs/capabilities.md`:** add no viewer-versus-dev identity split
  and no opt-in caveat, because B and D are rejected; `docs/sjon-reference.md` may continue saying
  routing is last-parsed-wins only until the common resolver lands (`docs/sjon-reference.md:3470-3478`).

## Wire decisions and the cost of waiting

| Wire choice | Ruling now | Cost after PNID payloads are published |
|---|---|---|
| Header flag bit 8 / no new header offset | **Keep.** It is additive and the executor need not read it. | Changing the flag's meaning would create ambiguous feature detection and require another flag plus compatibility handling. |
| Post-animation/device-limits placement | **Change now to the uniform-table tail**, accepting moves of later offsets in newly compiled files. | Both locations would have to be recognized under different version/flag semantics forever, including two sets of fail-probes and golden fixtures. |
| Total row sort | **Keep.** Derived qualified name plus existing tie-breakers is deterministic. | A semantic reorder needlessly invalidates byte reproducibility and every wire golden, though old payloads remain readable. |
| Stored qualified/legacy names and local pool | **Remove now; derive them and use main string IDs.** | Removing fields changes row width and pool bounds; later it needs a PNID version bump and a second decoder or an extension block indefinitely. |
| Type and element count | **Add now.** The layout hash is not a packer description. | A later resolver would otherwise guess through the lossy legacy table; adding them then has the same versioned dual-reader cost. |
| Magic/version/length and all parser bounds | **Keep, adapted to the tail.** | These are what make a pre-publication revision cheap and a post-publication evolution non-destructive. |

The branch-local fixture and goldens can be regenerated now; pre-PNID museum payloads remain
untouched. If any PNID-v1 payload has already escaped into a published artifact, do not silently
redefine v1: bump the PNID version and retain a v1 reader.

## Completion evidence for the worker

Land C and any necessary A together; do not leave the tree red while searching for further savings.
The follow-up is complete only when the two reproduced red tests are green, identity and ABI/museum
checks pass after the wire change, the full-corpus baseline and four public documents are
regenerated, play is byte-exact dev with its mirrored cap, and `check-bundle-doc` / drift report no
stale generated claims.

No source, budget, plan, public documentation, or generated artifact was edited by this ruling.
