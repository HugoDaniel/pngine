# Ruling: mangle proven fragment-private collisions; refuse ambiguous composition

**Decision: choose a hybrid of the brief's (a) and (b), not either alone.** Use
collision-triggered, parsed-symbol renaming for declarations whose references are
proven confined to one non-root fragment instance. Keep a composition-time refusal,
with both origins, for every public, externally referenced, hole-related, root,
or otherwise unproven collision. Never deduplicate coincidentally identical text,
never let assembly order choose a declaration, and never rename a binding.

**VGPU-13 must be a subset before implementation starts.** A no-GPU host can land
origin/classification work, both-origin residual diagnostics, and a private
function/`const` compiler slice, including a small two-package case. It cannot
satisfy the plan's execution/pixel evidence or mark the present XL plan complete.
Structs, aliases, other declaration classes, broader source artifacts, browser/Vite
parity, and real-GPU behavior remain explicit remainder.

The committed collision fixtures need one crucial correction in interpretation:
their roots call the colliding name directly. They are **ambiguous public-reference
fixtures**, not examples of two wholly private helpers. They must continue to refuse
after hygiene, now with a useful both-origin/ambiguous-use diagnostic. A different
fixture is needed for the private-renaming RED→GREEN path.

## Evidence checked at `b7dee829`

The worktree was clean on `agent/pngine50` at the requested head. I ran, in the
foreground:

```text
zig build --cache-dir /var/tmp/zigcache-pngine                 exit 0
node scripts/measure-wgsl-hygiene.mjs --check --cli zig-out/bin/pngine
VGPU-13 hygiene measurement is current                       exit 0
```

The source agrees with the measured assembly model:

- `src/dsl_sjon/fragments.zig:268-404` emits one post-order concatenation, each
  distinct fragment instance once, then the root. Its rows map assembled lines to
  origins; they do not create WGSL scopes or declaration namespaces.
- `src/dsl_sjon/Emitter.zig:3218-3278` assembles, specialises, validates, then
  minifies/reflects. `analyzeModule` reflects the bytes selected for shipment.
  `:requires` filling at `:8248-8260` is a whole-assembled-text name check, not a
  declaration-binding or visibility mechanism.
- `docs/sjon-reference.md:1344-1354` says the hole list is optional and its
  both-way check is advisory. Package exports select fragment entries; neither
  that export map nor `:requires` is a list of public versus private WGSL
  declarations.
- wgslender does expose relevant building blocks: resolved-symbol reference/edit
  support (`wgslender/src/Edits.zig:259-296,463-497`), rename policy and pinning,
  minification renaming, and Source Map v3 generation. That is an existence proof
  for parsed edits, **not** proof that those APIs can attribute every reference in
  an already-invalid module containing duplicate module-scope names. Hygiene runs
  before ordinary whole-module validation can bless that input, so this missing
  proof is a prerequisite, not an implementation detail to assume away.

I also ran four stdin-only probes against the freshly built CLI; no probe file was
added to the repository:

| Probe | Result | What it establishes |
|---|---|---|
| Two fragments each define `hash`, plus unique public wrappers `aHash`/`bHash`; each wrapper calls its own `hash`; root calls only the wrappers | exit 1: `WGSL error in fragment 'b' at 2:4 … redeclaration of 'hash'` | This is the valid RED for private-helper hygiene. The declarations are composition-private even though the module currently rejects them. |
| The same program with hand-written `hashA`/`hashB` and wrapper references updated | exit 0, `OK` | This is the valid manually unique-named oracle for the RED above. |
| The committed `fn_same` shape with the two declarations renamed but the root's bare `hash(1.0)` left behind | exit 1: `'hash' is not a function or type constructor; did you mean 'hashA'?` | Renaming both declarations does not infer which one an external bare reference meant. The committed shape cannot be a hygiene-success target. |
| `settingsA` and `settingsB`, different names but both `@group(0) @binding(0)` | exit 1: `@group(0) @binding(0) is already used by 'settingsA'` | A real slot conflict exists independently of redeclaration and already has a binding-specific message. |

GitNexus MCP tools/resources were not exposed and no GitNexus tools were present in
the catalog, so graph coverage was unavailable. This ruling uses the reproduced
measurement, direct stdin probes, cited source, and Git state; it treats no missing
graph edge as evidence.

## 1. Renaming is sound only as a conservative, collision-triggered transform

### Selected mechanism

For one assembled root, group duplicate module-scope names by **declaration
identity**, not text. A repeated import of the same fragment instance is already
include-once and does not form a collision group. Distinct instances remain
distinct even when every byte of their declarations matches.

For a collision group, rename only when every declaration in that group passes the
privacy rule in §2 and every reference can be attributed by parsed symbol identity.
Apply non-overlapping source edits to the declaration and exactly its resolved
references. Generate legal, deterministic, currently unused names from stable
fragment-instance identity, never from an absolute install path. Reserve every
identifier declared at any scope in the assembled module — including parameters
and function-scope `let`/`var` — plus public holes, generated-prelude names, the
`PI`/`TAU`/`E` substitution spellings, and WGSL reserved words. Reserving only
module-scope names would let a pre-existing local capture a rewritten reference.
Revalidate the resulting whole module before DCE/minification and reflect the exact
text selected for shipment.

Insert hygiene after `assembleRoot`'s graph/hole/binding checks and before feature
collection, math-constant substitution, override specialisation, and validation.
The transform/origin chain is therefore assembly → hygiene → `PI`/`TAU`/`E`
substitution → specialisation → minification; feature collection reads the final
assembled/hygienic text. Hygiene sees an override before it can be rewritten as a
`const`, and no later pass may make that original public role eligible.

Only a document with a collision hygiene can actually solve should acquire renamed
output. Do **not** prefix every declaration in every fragment preemptively: that
would violate the no-hygiene byte-identity requirement and make all extracted WGSL
less faithful for no benefit. Whether the implementation renames all members of an
eligible collision group or a deterministic subset is an implementation choice;
the required properties are identical resolution, deterministic output, no capture,
and origin evidence for every edit.

### Why not the alternatives alone

- **Refusal-only** is safe and is the right residual behavior, but it leaves the
  package problem unresolved: neither package author can know the consumer's other
  private names, and blaming the second installed file gives the consumer no sound
  edit to make.
- **Rename-on-collision without an external-reference rule** is unsound. In
  `cases/fn_same.sjon`, `cases/struct_same.sjon`, the const/override/resource
  variants, and `packages/package_same.sjon`, the root uses the shared spelling.
  There is no fact in the current language that chooses one declaration. Import
  order is not consent, and “the root probably meant the first/last import” would
  be silent semantic invention.
- **Textual deduplication or shadowing** is ruled out. Identical text from two
  instances does not establish one intended declaration, while different bodies
  make shadowing change behavior. The existing include-once rule is the only
  deduplication allowed.
- **Regex renaming, a new WGSL module syntax, or silent import-order precedence**
  would violate the plain-WGSL boundary. Explicit import aliases/prefixes may be a
  future authored remedy for public ambiguity, but are not needed for the first
  private slice and should not become a second module language now.

### Cost accepted

The transform buys composition of genuinely independent private helpers at the
price of parsed scope/reference analysis, deterministic name allocation, and
edit-aware origin tracking. Generated names will be visible in
`inspect --extract-wgsl`; non-minified output must otherwise retain the author's
formatting and comments, and an optional origin view must connect each generated
name to its authored declaration. The conservative rule also has a real usability
cost: collisions involving root declarations, public cross-fragment helpers, or
package-internal helpers split across fragment boundaries may still require an
authored unique name. That is preferable to choosing a callee or type by guess.

## 2. Exactly what may be renamed, and what must be proven

### Privacy is per declaration instance and per assembled root

A declaration is eligible in the first slice only when all of these hold:

1. It is a non-entry function or module-scope `const` declared by a **non-root**
   fragment instance.
2. It has no externally addressed role and is not an override, resource variable,
   public hole, hole supplier, or generated/root declaration.
3. Every resolved reference to that declaration is in the same fragment instance's
   own text. References from a root, sibling, dependent, or dependency make it a
   cross-fragment contract, not fragment-private state. A unique public wrapper in
   the same fragment may call it; the wrapper remains public and unchanged.
4. No `:requires` spelling or unresolved hole participates in the collision group.
   `:requires` is not optional permission to guess: an unlisted hole is still an
   external reference when the analysis encounters one.
5. Every declaration sharing the colliding spelling is independently eligible.
   If one is public, pinned, root-owned, externally used, or unresolved, refuse the
   group rather than renaming only the apparently convenient member.

The same declaration in a source fragment can therefore be private in one
assembled root and public in another. The origin/edit record is per assembled root.
Package export status
alone says nothing about declaration privacy, and an imported dependency used by
another fragment is not private to its declaring fragment.

### Name-class table

| Name/declaration class | VGPU-13 hygiene ruling |
|---|---|
| Non-entry function or module-scope `const`, all references confined to its non-root fragment | **Eligible in the first slice**, subject to the whole-group rule above. Recursion and references in initializers, types, array sizes, and attributes must use resolved-symbol edits where applicable. |
| Any declaration referenced from another source part | **Pin it.** A same-name collision refuses with both origins and the external use; do not guess which declaration that use meant. |
| Root or generated-prelude declaration | **Not renamed in the first slice.** Keep plan 13's conservative root-collision refusal. A future proof may relax this; root priority is never silent shadowing. |
| Entry point | **Never.** Pipelines bind by entry-point name. Fragments already cannot declare entry points; duplicate entry points in root text remain an ordinary author error. |
| `@group`/`@binding` variable and its numeric slot | **Never.** Neither different-slot same-name collisions nor same-slot resource conflicts are hygiene. |
| Override | **Never.** `(constant :name …)` and override identity are public. Hygiene runs before override-to-`const` specialisation; if that pipeline order ever changes, carry the original role so a specialised override does not become eligible merely because its syntax changed. |
| Uniform struct member | **Never.** Host writes, identity rows, types output, and layout paths use member names. No other struct member is renamed by this slice either. |
| Struct type used by a uniform/resource binding or another pinned public signature | **Pin it in this plan.** The measured `Inputs` name is observable in extraction/reflection. Changing that public report requires an explicit compatibility contract, not an incidental hygiene edit. |
| Other struct or alias | **Deferred, not implicitly allowed.** A later slice must prove nominal type/reference identity, public signatures, nested resolution, reflection, layout, and origin mapping. The first slice renames no struct or alias. |
| Module-scope `var`, override, or any declaration kind not explicitly listed as eligible | **Deferred/pinned.** Conservative refusal is the default. |
| `:requires` hole, every supplier of that name, and every reference to it | **Never renamed by hygiene.** A collision touching this contract refuses. This is a hygiene boundary; it does not deny that today's atomic whole-module minifier can rename hole and supplier consistently. |
| Function parameters, local declarations, and unrelated identifiers | **Leave unchanged.** Local shadowing tests must prove that renaming a module-scope target never rewrites a same-spelled local symbol. |

### Evidence required before the transform lands

1. **Pre-validation symbol identity.** Demonstrate on duplicate-name input that
   parsing/scope analysis retains both declaration identities and correctly
   attributes same-fragment references, recursion, local shadowing, and external
   uses. If reference identity depends on a whole-module resolver that stops at or
   guesses through the redeclaration, the implementation is not ready.
2. **Complete, non-capturing edits.** Test calls, function references, recursion,
   const initializers, type positions, array sizes, attributes where legal,
   comments/strings, same-line multiple edits, Unicode identifiers supported by
   the parser, generated names, and name reservation. Add a RED case where a
   parameter or function-scope local already has the candidate generated name in
   a scope enclosing a rewritten module-`const` reference; the candidate must be
   rejected rather than captured. Fail-probe by renaming each pinned class and
   require the relevant test to fail.
3. **Final whole-module validation before DCE.** The unrenamed colliding assembly
   is the recorded failure and cannot itself be required to validate. Validate the
   final hygienic text, and use the manually unique-named twin as the valid
   authored oracle. Hygiene may remove the *name collision* by explicit edits; it
   must not delete invalid code or hide any unrelated error in an unused
   declaration. DCE never substitutes for validation.
4. **Reflection of exactly what ships.** For plain and minified output, compare
   entry points, binding variables/slots/types, uniform identity rows, layout
   blocks, and generated type surfaces against the manually unique-named oracle.
   No reflected name pngine binds by may change. Reflection success alone is not a
   substitute for these comparisons.
5. **Readable extraction plus edit-aware origins.** `inspect --extract-wgsl`
   remains valid plain WGSL. Without minification, preserve all non-identifier
   bytes. An optional origin report maps each generated identifier to fragment or
   package identity and authored span. Existing line-only rows are insufficient
   for final diagnostics when a longer/shorter identifier shifts later columns on
   the same line; compose source maps through assembly, hygiene, the textual
   `PI`/`TAU`/`E` substitution, specialisation, and minification rather than
   passing a stale column through.
6. **No-hygiene identity.** Documents with no collision needing hygiene produce
   byte-identical plain and `--minify` artifacts and extracted WGSL. Keep the
   no-import fast path unchanged. For transformed documents, identity/layout
   blocks and public reflection remain equal even though WGSL private bytes are
   expected to differ from the hand twin.
7. **Positive and residual package cases.** The first package success fixture uses
   unique public wrappers and same-file private helpers. Also cover identical
   bodies, transitive graphs, same-instance include-once, and both-origin residual
   package errors carrying package name/version/integrity and source path. Keep
   plan 11's same-root duplicate-version refusal; hygiene does not relax it.
8. **Ordinary regression gates.** Run the focused scope/emitter/reflect tests, full
   Zig and standalone suites, npm tests, types, drift, OOM/malformed-input cases,
   and golden tests if examples move. MockGPU command parity is useful command
   evidence only; it is not WGSL numerical execution or pixel evidence.

## 3. Blame direction and residual refusals

For an eligible private collision, hygiene eliminates the redeclaration and the
blame question disappears. For everything else, **do not merely improve the second
fragment's message while preserving the same semantics-free blame**. Classify the
collision before ordinary validation where necessary and report:

- the shared name and assembled root;
- both declaration origins and source spans;
- document/package instance identity, including package name, exact version,
  integrity and package-relative source path where applicable;
- the external/ambiguous use site when one exists; and
- an authored remedy: give the public declarations unique names/update their
  callers, supply one intentional hole declaration, or introduce a future explicit
  alias if that feature is later approved. Do not tell a consumer to edit whichever
  package happened to assemble second.

A root/fragment collision remains a refusal in the first slice, as plan 13 already
recommends. So do public function/const collisions, overrides, resources, holes,
and any collision whose reference identity is not proven. These are not failures of
hygiene; they are cases where the current source lacks a sound unique resolution.

Two same-named structs do not acquire one identity merely because their text or
layout matches. If an entry point or root directly writes the ambiguous `Shadow`,
refuse. If two internal struct declarations are reached only through distinct
public wrappers, a future struct slice may preserve their distinct nominal
identities by renaming each declaration and its resolved references; “reachable
from an entry point” alone is not the ambiguity test. Until that evidence exists,
all struct collisions remain conservative refusals.

## 4. Bindings are never hygiene

Confirmed without qualification:

- Never rename a `@group`/`@binding` variable, member, relevant struct type, group
  number, or binding number to make composition pass.
- Same variable name at different slots is still a public module-scope name
  collision and refuses with both origins.
- Different resources at the same group/binding slot are a real resource conflict,
  even when their variable names differ. It must retain the binding-specific
  diagnostic class and precedence over a generic redeclaration. The new stdin
  control produced `@group(0) @binding(0) is already used by 'settingsA'`; the
  committed identical-resource case likewise reports the shared slot first.
- Byte-identical resource declarations from distinct instances are not deduplicated.
  To share a resource deliberately, import the same fragment instance or declare
  the resource once at the composition root. To use distinct resources, assign
  both distinct variable names and distinct slots and update the SJON bind-group
  contract explicitly. For same-named resource declarations owned by two packages,
  there is no consumer-side WGSL edit that preserves both resources: upstream
  unique names, a future explicit language feature, or not combining them are the
  honest remedies.

Adding both origins to the binding conflict is useful, but it must not turn that
error into a generic hygiene/name message or hide the slot facts.

## 5. Narrowest sound no-GPU slice; VGPU-13 becomes a subset

Land one coherent **static compiler subset**, with RED tests before each behavior:

1. Origin/classification prerequisites and both-origin residual diagnostics,
   including the current ambiguous-root fixtures as tests that must keep refusing.
2. Private non-entry functions and module-scope `const`s only. Start with the
   wrapper-based probe above: it is RED now, while its hand-renamed twin is green.
   Add identical-body, recursion/shadowing, and no-hygiene byte controls.
3. A small local-CLI two-package version of that same private shape, because this
   is where the author cannot repair the second file. More complex package-internal
   visibility and same-root multi-version relaxation are not silently included.
4. Final validation/reflection, plain/minified extraction, identity/layout/types
   equality, edit-aware internal origins, and the ordinary CPU-only regression and
   allocation-failure gates. Default payloads carry no source map and acquire no
   schema, wire, or runtime change.

Both-origin diagnostics deliberately invalidate the committed measurement's exact
old messages and trip `drift_hygiene_measurement`. In that implementation round,
update the generator's expectations, regenerate the JSON artifact and plan section
together with `--write`, and review the complete diff. The `b7dee829` commit remains
the immutable pre-hygiene RED record in Git; no duplicate frozen artifact is needed
solely to preserve history. Do not weaken or bypass the drift gate.

The following stay open and must remain in the plan's status/done criteria:

- struct/alias/other declaration-class hygiene, public-signature/type relaxation,
  root-collision relaxation, and any explicit alias/prefix language;
- broader public source-map/sidecar artifacts and every unmeasured directive,
  constant, generated-prelude, nested-import, and malformed-map origin case;
- CLI/Vite/browser parity. Browser package compilation additionally depends on
  plan 11's still-open browser needs protocol; local CLI package success must not
  be reported as browser package parity;
- TDD step 3's pixel half, all of step 6, the two-stage material/shadow execution
  case, and every real-GPU/pixel done criterion. Validation, reflection, PNGB and
  MockGPU comparisons do not execute the helper functions or prove their values;
- the claim that VGPU-13 as currently written is complete. The honest closure is
  “static private-function/const subset landed,” with the real behavior evidence
  and broader source-evidence/declaration work outstanding.

No GPU is needed to justify the correctness rule or to run its static tests. A GPU
is required before claiming the plan's behavioral equivalence and execution gates.
This is subset acceptance, not a waiver of those gates.

## 6. Sentences the reproduction makes false, overbroad, or premature

### Plan 13 and its generated measurement

1. **TDD step 1's fixture as the hygiene red test
   (`docs/plans/vgpu/13-shader-hygiene-and-source-evidence.md:108-110`) and the
   generated conclusion that the existing fixtures are the red test for renaming
   (`:284-286`) are false as success targets.** The checked-in function, const,
   struct, override, resource, and package cases all reference the shared name from
   the root. Keep them as RED/current and eventual residual-refusal tests. Add the
   unique-wrapper private shape for automatic-rename RED→GREEN evidence.
2. **“Rename each instance (or, where privacy cannot be proven, … report both
   origins)” (`:170-172`) is not itself false and needs no semantic correction.**
   Its parenthetical already covers the supplied root-call examples. What it lacks
   is the definition of privacy in §2: an externally referenced declaration is not
   private, and one ineligible member makes the whole collision group refuse. If
   that clarification is later made inside the generated block, change
   `scripts/measure-wgsl-hygiene.mjs:974-975` and regenerate rather than hand-editing
   it; the parallel report is at `.agent/control/task-p13-t1-report.md:52-58`.
3. **“Private to that fragment instance” in the hygiene model (`:30-41`) is
   incomplete until it includes external-reference exclusion and whole-group
   eligibility.** Neither `:requires`, package export status, lack of a host-binding
   annotation, nor identical text proves privacy.
4. **“Validate both the authored-equivalent assembly and the final transformed
   text” (`:38-39`) is ambiguous and, if it means the original colliding
   concatenation, impossible by construction.** The valid authored-equivalent
   oracle is the manually unique-named twin. The final transformed whole module
   still must validate before DCE and be what reflection describes.
5. **The measured row grouping “Private functions / consts / structs” (`:233`) is
   premature for structs.** The boundary probe directly measures a private function
   and const; its only struct is pinned `Inputs`. It supplies no private-struct
   rename/layout case. Keep structs deferred as Slice 2 itself says.
6. **The DCE wording (`:119-120`) needs the distinction made explicit.** Explicit
   hygiene may make an otherwise-unused duplicate name legal by renaming it; DCE
   must never be the mechanism that excuses it, and every other error in unused
   code remains an error under validate-before-DCE.
7. **“Collision detection and assembly-line mapping already work” (`:284-286`) and
   any summary that the source-evidence half is largely complete need their measured
   qualifiers.** Today's validator detects a duplicate after concatenation but does
   not classify/present both origins. Human line attribution works for the measured
   inline/file cases; imported-document paths, structured JSON locations, inline
   SJON document spans, and post-transform/minified mappings remain open. Slice 1
   is not already satisfied.
8. **The resource sentence at `:282` contradicts the binding boundary if “a variable
   the scope analysis proves private” includes a resource variable.** Replace that
   clause with “hygiene never renames a `@group`/`@binding` variable.” Other
   module-scope `var` declarations are outside the first slice, not implicitly
   approved by that wording.
9. **“Same package name at two versions … report conflicts that cannot be
   hygienically isolated” (`:300`) is premature if read as permission to compose
   them in one root.** Plan 11's same-root `duplicate_version` refusal remains in
   force for this subset. Distinct package identities may coexist in the resolver
   or in separate roots; hygiene does not relax the same-root refusal.

### `docs/sjon-reference.md`

No current sentence found there explicitly promises automatic private-name hygiene,
so the reproduction does not justify inventing a retrospective false claim. It does
make the following qualifications necessary before plan 13 implements or documents
the feature:

- **`:1296-1302` is accurate about one assembled whole module but incomplete about
  its consequence.** Say explicitly that fragments share one module-scope
  declaration namespace, not per-fragment scopes; distinct same-name declarations
  fail even when identical. “Renames stay consistent across fragment boundaries”
  describes the existing whole-module minifier and is not evidence that per-fragment
  hygiene already exists or may rename holes independently.
- **The holes text at `:1319-1354` is accurate and actually explains why privacy
  cannot be inferred.** Because module-scope order does not matter, fragments may
  call undeclared names, and the optional `:requires` list is advisory, neither the
  list nor import order is a complete visibility/export contract. Preserve
  validate-before-DCE at `:1356-1359`.
- **The package section at `:1403-1468` should distinguish fragment exports from
  WGSL declaration visibility.** Selecting a package fragment does not mark its
  individual functions/consts public or private. No manifest field currently supplies
  the missing privacy proof.
- **The override/specialisation text at `:1547-1552,1593-1607` remains correct and
  reinforces the pin.** Its “renameable name” wording at `:1611-1615` concerns the
  post-specialisation/current whole-module transform; it is not permission for
  hygiene to rename an authored override before `(constant :name …)` resolution.

These are plan/spec corrections for the implementation round, not edits made by
this consultation.

## Scope of this consultation

This consultation writes only `.agent/control/consult-shader-hygiene.md`. It changed
no product source, plan, public documentation, schema, fixture, generated artifact,
or dependency. It reran the committed measurement check and used stdin-only CLI
probes; it added no implementation test, invoked no browser, submitted no GPU work,
and claims no execution or pixel evidence. The technical ruling is not approval of
an implementation that has not yet met the prerequisites above.
