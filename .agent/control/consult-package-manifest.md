# Ruling: build a versioned fragment manifest, then stop at the CLI resolver slice

**Decision: SHRINK VGPU-11 BEFORE IMPLEMENTATION.** The useful first product is a
compile-time resolver for locally installed, plain-WGSL fragment packages. It needs
one package-root manifest, package-scoped path resolution, explicit dependency
edges, and content-addressed package instances. It does **not** need new WGSL
syntax, a general semver solver, conditional exports, a public standard library,
or runtime package loading.

Land the unreached-cycle fix and a CLI/two-package/byte-twin slice first. The
browser needs protocol, packed-tarball consumer test, symlinked-workspace policy
reversal, public stdlib, and every execution/pixel gate remain open. Plan 11 is
therefore a subset before resolver implementation starts; passing this slice must
not mark the present XL plan complete.

## Evidence checked at `a572dcf8`

The worktree was clean on `agent/pngine50` at
`a572dcf8b753b19bfc073aac172263069db7798e`. I ran:

```text
node scripts/measure-wgsl-packages.mjs --check --cli zig-out/bin/pngine
wgsl-packages measurement is current
exit 0
```

A separate temporary-directory probe used two inline fragments `a -> b -> a` and
a shader module that imports neither. At the requested head, `validate --json`
exited **0**, and `compile` also exited **0** and wrote a 175-byte PNGB. Thus the
unreached-cycle finding applies to actual compilation, not only the generator's
validation probe. The temporary tree and payload were removed after the probe.

The source agrees with the measurement's other load-bearing findings:

- `FileResolver.read` is the common lexical-normalisation/read seam
  (`src/dsl_sjon/file_resolver.zig:133-155`), while `Compiler.composeImports`
  constructs one resolver from the root compile options
  (`src/dsl_sjon/Compiler.zig:553-580`). There is no imported-document or package
  resolution context today.
- Fragment cycle detection lives in reached-root post-order assembly
  (`src/dsl_sjon/fragments.zig:789-851`). It is not a whole-declaration-graph
  check. The lint-only per-fragment assembly explicitly swallows
  `ImportCycle`/`UnknownFragment`/`TooDeep` (`src/dsl_sjon/Emitter.zig:8018-8022`).
- The generated table actually has **eight** TDD-step-1 cases, classified
  **2 expressible / 3 refused / 3 no concept**. The brief's “seven of nine”
  summary must not be copied into the permanent record. “Expressible” also means
  only that a local/root-relative substrate exists; package-relative files and
  package dependency metadata are not expressible today.

GitNexus MCP tools/resources and `.gitnexus/run.cjs` were unavailable, so graph
coverage was unavailable. This ruling uses the reproduced measurement, direct
compile probe, cited source, and Git state; it treats no missing graph edge as
evidence.

## 1. Minimum package concept and manifest

### Choose one data-only package-root manifest

Use a strict JSON manifest named `pngine.package.json` at each package root. Do
not put a manifest beside every WGSL file, and do not use a general SJON document
as the first package format. One root manifest gives one version and one export
namespace; JSON's data-only shape excludes emitting forms and executable hooks by
construction. The two-package probe should test this contract, not reopen it into
a second module language.

The logical v1 shape is:

```json
{
  "format": 1,
  "name": "@example/noise",
  "version": "1.0.0",
  "exports": { ".": "noise" },
  "fragments": {
    "noise": {
      "file": "./wgsl/noise.wgsl",
      "imports": [
        { "fragment": "helpers" },
        { "package": "@example/math" }
      ]
    },
    "helpers": { "file": "./wgsl/helpers.wgsl" }
  },
  "dependencies": {
    "@example/math": {
      "version": "2.1.0",
      "integrity": "sha256-<64-lowercase-hex-digits>"
    }
  }
}
```

This is a semantic contract, not permission to add npm's whole export algorithm:

- **`format`, `name`, `version`, `exports`, and `fragments` are required** for an
  importable package. `format` is exactly `1`; `version` is one exact semantic
  version, not a range. An export key is `.` or an explicit `./subpath`, and its
  value names a declared fragment. A single-entry package may export only `.`;
  subpaths and a larger export map are optional.
- **Every fragment names one package-root-relative plain `.wgsl` file.** An import
  object is exactly one of `{ "fragment": "local-key" }` or
  `{ "package": "package-specifier" }`; a bare string never guesses between the
  two. Local keys name `fragments` entries. Package specifiers must name a declared
  dependency. Export visibility therefore does not double as dependency discovery,
  and private helper entries need not be exported.
- **`imports`, `requires`, and `dependencies` may be omitted when empty.**
  `requires` retains the existing public-hole meaning; it is not another package
  dependency spelling. Dependency versions are exact. A package listing itself as
  a dependency is invalid. No semver solving, wildcard/conditional exports, URLs,
  scripts, lifecycle hooks, per-package minification, frames, pipelines, buffers,
  or other emitting resources belong in v1.
- A dependency's **`integrity` expectation may be omitted** for local development,
  but the resolver always computes and reports the actual digest. When an
  expectation is present, mismatch is an integrity refusal. Unknown fields,
  duplicate JSON object keys, and malformed/oversized manifests refuse closed
  rather than becoming forward-compatible executable surface. Existing path
  bounds and traversal refusals apply to every manifest path.
- Public declaration documentation and required-feature metadata are useful
  stdlib review inputs, but v1 may omit them entirely; they are not resolver
  prerequisites. Give them a bounded, inert schema when a reviewed library needs
  them rather than smuggling them through unknown fields. They should not delay
  the two-package resolver probe.
- `pngine.package.json` is authoritative for the WGSL package name/version. If an
  npm `package.json` is present, its `name` and `version` must agree; a mismatch is
  a manifest error rather than two competing identities.

This adds exactly the missing concepts: a public package/export name, a declared
fragment graph outside WGSL, and package version/instance metadata. Assembly still
uses the existing ordered fragment machinery and whole-module validation/DCE.
Package resolution metadata belongs in compiler/build reports, not in the shipped
PNG/PNGB by default. Dependency report keys must include package instance and
package-relative source path; the current `(kind, root-relative path)` list alone
would collide when two packages contain `wgsl/noise.wgsl`
(`src/dsl_sjon/file_resolver.zig:104-124`).

### Consumer spelling and local names

Adopt the plan's existing proposed spelling in this same slice:

```text
(wgsl :name noise :package "@example/noise")
(shader-module :name main :imports [noise] :file "./main.wgsl")
```

`:package` is mutually exclusive with `:code` and `:file`, enforced by the schema.
In v1 the consumer form does not also carry `:imports` or `:requires`: the selected
manifest entry owns its transitive imports and hole declarations. A root supplies
an intentional public hole with its ordinary sibling fragments and root
`:imports`, preserving existing assembly semantics.

Only the consumer's `:name` enters the document's SJON fragment namespace. Package
entries are keyed internally by `(package instance, fragment key)`, not by their
WGSL filename or by a guessed global SJON name. Two aliases of the same instance
and entry deduplicate; distinct package instances never do. This requires the
`:package` schema addition, so the slice is not manifest-parser-only.

A package specifier has an explicit grammar before any path is constructed:
`<name>` or `@<scope>/<name>`, optionally followed by `/subpath`. The package name
is the first segment for an unscoped package and the first two for a scoped one;
the optional remainder maps to export `./subpath`, while no remainder maps to `.`.
Every path segment is nonempty and excludes `.`, `..`, backslash, NUL, CR/LF, URL
schemes, version suffixes, and the existing path-bound violations. The selected
export must exist; missing package and missing export are distinct diagnostics.

### Package identity and duplicate versions

A resolved package instance is identified by:

```text
(package name, exact version, SHA-256 package-content digest)
```

The digest is **computed by the resolver**, not supplied by the package as its own
identity. Parse with duplicate-key rejection, then hash a canonical JSON encoding
of the manifest (UTF-8, sorted object keys, array order preserved, no formatting
or platform newline dependence) plus every distinct declared fragment file. Frame
each file unambiguously with its normalised package-relative path and byte length;
sort files by that path and hash their raw bytes. Include all declared fragment
files, not only a consumer's reached set; do not include dependency package
contents, absolute install paths, timestamps, or tarball compression bytes. Two
fragment entries may name one normalised file: it is read/hashed once, while the
entries retain distinct graph identities and ordinary assembly/redeclaration
rules. Dependency digests are not recursively needed to hash this package.
Integrity strings use `sha256-` followed by exactly 64 lowercase hex digits.

The conflict rules are now decidable:

1. The same triple reached through multiple edges is one instance and is included
   once.
2. The same name/version with different digests is an **integrity conflict**, not
   two trustworthy copies and not silent path-based deduplication. Refuse and name
   both resolution chains.
3. Different versions are distinct graph instances. Preserve both in the resolver
   graph, but **v1 refuses two instances of one package name reaching the same
   assembled shader root**, with both identities and import chains. Separate roots
   may use different versions. This conservative boundary avoids pretending that
   today's whole-module R10 name scan can attribute a shared hole to the intended
   version (`src/dsl_sjon/Emitter.zig:7920-7933`). Plan 13 can later relax the
   refusal with instance-aware holes and hygiene. Within v1, no version silently
   shadows another or satisfies another version's hole.
4. An expected-integrity mismatch is distinct from a duplicate-version conflict.

A digest establishes content identity, not publisher authenticity. A version plus
hash must not be described as verified integrity unless it was checked against an
independent expectation.

## 2. Per-package resolution comes before identity, not after it

**Yes: carry a per-package base directory, and no: that does not require the full
package identity first.** These are two different values:

- a **resolution context** says where the current manifest/document and its
  relative files live;
- a **package identity** says which resolved content instance participates in
  deduplication, version conflicts, diagnostics, and build metadata.

### The v1 CLI locator is explicit

The first locator supports ordinary installed `node_modules` directories contained
in the compile root. It does not invoke a package manager or solve versions:

1. For a root-document import, begin at the compile root. For a `:package` form in
   an imported document, begin at that document's recorded lexical directory. For
   a package dependency, begin at the importing package's lexical root.
2. Search `<context>/node_modules/<name>/pngine.package.json`, then the equivalent
   `node_modules` directory at each lexical ancestor up to and including the
   compile root, nearest first. Never search above the compile root, use a global
   package path, fetch a URL, or interpret `..` written by a document. This is
   Node-like visibility with an explicit containment boundary, not permission for
   a document path to climb.
3. The first installed package found by that order is the selection. Validate its
   manifest name and, for a dependency edge, its exact version before using it. A
   mismatch is an error, not a reason to select a different ancestor silently. A
   direct document import carries no version in its SJON spelling: it is unpinned
   by the declaration, and the actual resolved version/digest must be recorded.
   Reproducible direct-import pinning/lockfiles are a separate follow-up unless
   the host supplies an expected integrity value.
4. A hoisted ancestor copy is valid **only** when this nearest-first search from
   the importer reaches it. Never resolve a dependency from a global application
   name table or skip a nearer nested copy. This supports ordinary npm hoisting
   without accidentally resolving a package's dependency from the application's
   unrelated selection.

All candidate manifests and sources are read through the original compile-root
`FileResolver`, using a normalised compile-root-relative candidate path generated
by the resolver. Package discovery therefore does not bypass lexical bounds or
symlink checks. Missing-package diagnostics name the requested specifier, importer,
and bounded search list; missing exports name the resolved package instance and
export key.

### Base and identity are established in that order

1. The selected manifest's **lexical** containing directory becomes the package's
   logical base immediately. Do not realpath it. Every `file` in that manifest
   resolves logically against this base, never the application's root or a global
   cwd.
2. Physically, join that lexical package base and manifest-relative file into a
   normalised compile-root-relative path and read through the original root
   resolver. Thus the per-component symlink refusal covers `node_modules`, scope,
   package directory, and every source component; rebasing must not move the
   symlink-check boundary below the package directory.
3. Parse the manifest, validate name/version, read declared files, compute the
   digest, and only then intern the `(name, version, digest)` instance and traverse
   its dependency edges.

Thus package identity is not a chicken-and-egg prerequisite for path resolution.
Only the initial package name and importer scope are needed to locate a root.
Version/hash are needed for graph identity, not to establish that root. The same
explicit context can later be represented by canonical browser virtual keys.

The v1 fixture set must pin refusal when the package directory itself or any
component below the compile root is a symlink. “Canonical package root” must not be
used to imply realpath-based acceptance. Browser and package-manager layout
generalisations must implement the same logical base rule rather than introducing
a second policy. Package-local bases do not retroactively change existing `:file`
semantics in arbitrary imported SJON documents.

## 3. Refuse unreached fragment cycles

**Change the semantics: every declared fragment graph must be acyclic, whether or
not a shader root reaches every fragment.** This is what the public reference
already says without a reachability qualifier, and it is the safe unit for package
manifests as well. “Unreached is unrefused” would make a document/package's
validity depend on which other root happens to import it and would preserve a
known contradiction.

Run a bounded whole-graph cycle pass after fragment collection/validation and
before root assembly. Share the existing ordered-chain detection idea, but do not
blindly call the reached-root `postOrder`: that routine also sets `imported` bits,
which feed R6 advisories, and enforces assembly's 64-depth limit. Use separate
visit/on-path state with an explicit stack bounded by the 1,024 declared fragments.
The additional work is O(declared fragments + declared import edges), needs no GPU
and no additional whole-module WGSL validation, and does not silently impose a new
64-depth refusal on an unreached acyclic chain. Existing assembly bounds still
apply when a root actually reaches that chain.

Locate a newly found unreached cycle at the closing fragment's `:imports` entry,
with its source-file origin where available; there is no root `:imports` location
to borrow. Keep the existing ordered message (`a → b → a`) and refusal family.
Document-import cycles retain their existing composition-time refusal; package
cycles are checked over resolved package instances before assembly.

The RED test must declare `a -> b -> a` while no root imports either fragment. At
this head I observed both `validate` and `compile` succeed and compile write a
PNGB. After the fix both must fail, produce no payload, and report the ordered
cycle rather than merely two “never imported” warnings. This is an intentional
refusal of previously accepted invalid documents, with no gating flag. Companion
controls must pin:

- the same cycle when reached still fails with the existing diagnostic;
- an unreached **acyclic** fragment still compiles, and its R6 advisory is not
  erased by the whole-graph pass;
- an unreached acyclic chain deeper than 64 is not rejected merely by the cycle
  pass, while reaching it still obeys the existing assembly limit; and
- a diamond remains include-once and is not misreported as a cycle.

The same implementation change must update the `fragment-cycle-unreached` probe's
expected result and explanatory strings, regenerate
`tests/fixtures/vgpu-wgsl-packages-v1.json` and the plan's generated measurement
section with the generator, and amend the now-stale comment/early return at
`Emitter.zig:8018-8022`. Otherwise the committed drift gate will correctly stay
red or, worse, continue asserting the old behaviour. A package-level cycle test
must additionally name package/export instances and the original import chain.

## 4. Narrowest useful no-GPU slice

Land the following as one coherent resolver slice, with RED fixtures before each
new behaviour:

| Included here | Evidence required on this host |
|---|---|
| `:package` schema spelling, strict manifest parsing, explicit specifier grammar, and the v1 locator | Schema negative/positive cases plus temporary-directory nearest-first lookup, root-containment, missing-package, missing-export, and direct-import recording tests |
| Identity and conflict rules | Pure fixtures for malformed data, duplicate JSON keys, exact versions, same-instance dedup, same-version/different-content refusal, same-root duplicate-version refusal, separate-root coexistence, digest mismatch, and deterministic canonical hashes |
| Package-scoped CLI resolution over ordinary local installed directories | Package-local file and transitive dependency fixtures; preserve every traversal refusal and pin package-directory/source symlink refusal. No symlink policy reversal is hidden in this work |
| Two-package transitive compile | Prove dependency order, include-once, reached and unreached cycle refusal, source-origin diagnostics, package-qualified dependency reporting, and no silent name/version shadowing |
| Package versus inline-fragment twin | Compare assembled WGSL and PNGB bytes exactly; package resolution metadata stays out of the payload. DCE/minification can be checked as compiler transforms |
| Invalid package/library cases and corpus regression | Missing packages/exports/holes, entry point in a fragment, illegal pass binding, undeclared dependency, malicious paths/manifests, unchanged existing corpus bytes and diagnostics except the deliberately changed cycle refusal |

This covers the useful non-GPU parts of TDD steps 1, 2, 4, 7, and 8. It deliberately
does not claim step 2's package-scale hygiene, which plan 13 owns. MockGPU may add
command evidence, but it is not numerical execution of stdlib WGSL or pixel proof.
The cycle fix includes the measurement/artifact regeneration described above.

The explicit remainder is:

- **TDD step 3:** the browser's package-aware needs protocol, virtual manifest and
  source keys, aggregated actionable missing entries, and CLI/browser parity;
- **TDD step 5:** `npm pack`, installation into a temporary consumer, offline
  compile, and independently inspected resolved version/hash;
- **TDD step 6:** standard-library numerical tests, including independent CPU
  references and the required real-GPU/backend checks;
- **the pixel half of step 4 and every real-execution/pixel done criterion:** a
  package/inline pixel twin remains unverified on this host;
- deliberate pnpm/workspace symlink and unusual monorepo layouts, including the
  security-sensitive reversal of the current per-component symlink refusal;
  ordinary contained npm `node_modules` directories and nearest-first hoisting are
  the only locator behaviour claimed by v1;
- reproducible direct-import lock/pin syntax, broader package-manager support,
  publishing documentation/examples, and the public stdlib gates below.

Accordingly, this host can finish a **CLI resolver subset**, not VGPU-11 as currently
written. No green compiler suite should be reported as browser, tarball, real-GPU,
or pixel evidence. The subset supplies local CLI package graphs suitable for plan
13's conservative duplicate-version fixtures; it does not satisfy plan 12's browser
package-manifest/HMR needs until step 3 exists, and it does not ask plan 13 to make
v1's same-root version refusal silently legal.

## 5. The stdlib is a consumer plus a separate review problem

The stdlib should use this same package mechanism; it needs no special resolver
path. Its modules should initially be pure helper fragments, with no emitting
resources or hidden bindings. In that narrow sense stdlib delivery is a packaging
question.

The library itself is **not merely packaging**. Function choice, public signatures,
holes/interfaces, licence/provenance, numerical definitions, CPU-reference tests,
f32 edge cases, and real-GPU/backend agreement are independent review obligations.
Existing `:imports`/`:requires` prove composition machinery, not that a helper is
correct or worth standardising.

**Put no public `@pngine/wgsl-std` content in the first resolver slice.** Use two
small synthetic pure-helper packages as fixtures. After that slice is green, review
a separate minimal stdlib proposal, starting with one or two helpers rather than
the whole math/camera/noise/color/sampling list. A public stdlib cannot be called
reviewed or complete without its numerical/provenance record and appropriate real
GPU evidence, even though its package manifest parses and its WGSL assembles.

## 6. Claims the record must correct or keep provisional

1. **“`:file` is relative to the document” is false for imported documents.**
   `docs/sjon-reference.md:1310`, `:1381`, and `:1390` currently describe document-
   relative/next-to-document resolution. The implementation and probes use the
   compile root even for forms read from an imported document; `:1459` correctly
   says so for document imports. The same correction applies to Runtime WASM's
   “relative to the source file” at `:2518`. At the current head these references
   must say compile-root-relative (input directory, or cwd for stdin). The
   package-local base ruled here applies to manifest-owned files and package
   lookup; it does not make arbitrary imported-document `:file` paths relative to
   their declaring documents.
2. **“The import graph is acyclic” is too broad for today's implementation.**
   `docs/sjon-reference.md:1311` and `:1374` are true only for document imports and
   reached fragment graphs; the measured unreached fragment cycle compiles. This
   ruling chooses the graph-wide fix. Before that fix, any release record must
   qualify the claim rather than citing the reference as proof.
3. **“Every hole must be filled, whether or not it is reached” needs its actual
   unit.** At `docs/sjon-reference.md:1354-1357`, this is accurate for unused code
   inside an assembled root before DCE, not for a fragment no root assembles.
   Likewise plan 11's “complete validation”/“all holes” wording at line 226 must
   not imply whole-declaration-graph validation until the cycle/graph checks land.
4. **Plan 11's recommended `:package` spelling and manifest are proposals, not
   existing schema.** `:package` is absent; `:file`/`:code` mutual exclusion with
   it, export refusal, package diagnostics, and emitting-form exclusion have no
   current enforcement. This ruling selects the manifest and consumer contracts
   above; a future two-package probe supplies implementation evidence, not
   retrospective evidence that the feature existed.
5. **The resolver/browser bullets are unimplemented requirements.** Do not claim
   installed package-manager layout support, actual version/hash pinning,
   dependency-relative resolution, deliberate symlink/monorepo support, canonical
   browser package keys, complete missing-entry aggregation, or CLI/browser parity
   (`docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md:62-82`). Symlink support
   is specifically a reversal of an existing refusal, not canonicalisation that
   already exists. Direct document imports remain declaration-unpinned in v1 and
   must not inherit the dependency-edge version claim.
6. **The gap labels need their qualifiers.** “Relative package files: expressible”
   means plain root-relative files work, not package-local resolution.
   “Transitive dependencies: expressible” means existing document/fragment graphs,
   not package dependency metadata. “Cycles: refused” excludes the known unreached
   fragment case and says nothing about inexpressible package cycles. Package
   cycles also depend on the new manifest/specifier/identity semantics, so calling
   them resolver-only work is premature.
7. **The measurement does not satisfy any package done criterion.** There is no
   two-package compile, package/inline twin, browser virtual graph, packed install,
   standard-library numerical result, or real pixel result yet. The generated
   section is substrate evidence only; the gates at plan lines 248-255 remain
   unmet until their own evidence exists.
8. **Use the actual count.** The generated measurement reports eight step-1 cases
   and a 2/3/3 split, not seven of nine. More importantly, those classifications
   must not collapse an existing local mechanism or partial refusal into a claim
   that the corresponding package semantics already exist.

## Scope of this consultation

This consultation writes only `.agent/control/consult-package-manifest.md`. It
changes no product source, plan, public documentation, schema, fixture, generated
artifact, or dependency. It reran the dependency-free measurement `--check` and a
temporary unreached-cycle validate/compile probe; it did not add implementation
tests, invoke a browser, submit GPU work, or claim pixel evidence. The technical
review's locator, consumer-spelling, symlink-boundary, multi-version-hole, and
measurement-gate findings are incorporated above; no implementation approval or
product change is inferred from that review.
