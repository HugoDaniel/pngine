# Ruling: ship an exact, versioned content subset; shrink VGPU-16 to non-pixel evidence here

**Decision: YES to installed docs and YES to a small curated example corpus.** Keep
`docs/` and `examples/` as the authoring sources of truth, but stage an exact-name,
committed mirror inside `npm/pngine`. Bind that mirror to the npm/compiler version
with one generated manifest containing sizes and SHA-256 hashes. Do not stamp every
prose file, do not ship the repository corpus wholesale, and do not embed the
content in each of the six native binaries.

VGPU-16 becomes a **package-content and local-discovery plan with a non-pixel
subset**, followed by explicitly open real-render evaluations. Its packed
main-package tests are **not blocked on VGPU-11**: this repository already has an
offline packed-consumer harness. The deferred VGPU-11 tarball test is for a
separately packed WGSL library, not for the installed `pngine` package's own docs
and examples.

The deterministic docs/examples/CLI/security/offline-install work can be proven
without a GPU. Real texture pixels, numerical compute results, visual debugging,
and any claim that an agent produced a correct image remain open until a real
backend produces independent pixel evidence. MCP remains optional and outside the
critical path.

## Evidence checked at `39e8ca68`

The worktree was clean on `agent/pngine50` at
`39e8ca6818345451e4eb259ba6ff40236dce5b33`. The generated measurement and the
existing release gates were rerun, not merely quoted:

```text
node scripts/measure-discoverability-facts.mjs --check --cli zig-out/bin/pngine
  discoverability facts are current; exit 0
node npm/pngine/scripts/sync-versions.mjs --check
  all 7 npm packages in sync at 4.4.0; exit 0
node scripts/check-npm-metadata.mjs --check
  8 packages, CC0-1.0, LICENSE text and repository URL; exit 0
```

The following source and direct measurements are load-bearing:

- `npm/pngine/package.json:100-107` has only `dist/`, `bin/`, `src/`, `wasm/`,
  `schema/`, and `README.md` in `files`. A fresh `npm pack --dry-run --json
  --ignore-scripts` reported **69 files, 1,461,645 packed bytes and 4,275,420
  unpacked bytes**. The generated facts correctly record zero docs/examples/llms
  files and two schema files.
- The ten source-release reference docs total **446,978 raw bytes**, but that set
  is not automatically the right npm set: it includes maintainer/registry
  material and omits three guides VGPU-16 requests. The eight consumer-reference
  files selected below currently total **427,400 raw bytes**. Their individual
  gzip sizes sum to **142,647 bytes**, which is a measurement of those files, not
  a promised tarball delta.
- A temporary copy of the real package, with those eight docs and the existing
  curated example/dependency files below staged, produced a dry-run tarball
  **145,323 packed bytes larger** than the baseline. This was a disposable sizing
  probe, not a product change and not the final measurement: the new agents,
  TypeScript, WGSL-package and debugging guides, manifest, and tiny texture
  example were not present.
- The existing example files selected below, including two WGSL dependencies and
  the WASM/WAT pair, total **18,896 raw bytes**. By contrast the full `examples/`
  tree has **691 files / 3,287,529 raw bytes**; its 228 valid SJON documents alone
  total 1,239,114 bytes. Wholesale shipment is therefore a different product
  decision, not a harmless `files` edit.
- `tests/packed-consumer/README.md:1-12,59-78` and
  `tests/packed-consumer/lib/install.mjs:301-325` already pack the artifacts and
  run `npm ci --offline` from a generated lockfile whose entries are local
  `file:` tarballs. `run.mjs:14-22,167-187` provides registered tiers and fails a
  missing tier runner. VGPU-16 should add a docs/examples tier and extend T0, not
  build another installer. VGPU-11's open tarball at plan lines 575-583 concerns
  packing a **library**, installing it, and inspecting its resolved package
  identity.
- The packed harness's T0 shape oracle currently knows only the existing
  directories (`tests/packed-consumer/lib/packed-shape.mjs:4-20`). Adding broad
  `docs/` and `examples/` extension globs without changing that oracle would
  weaken the exact-shape acceptance the harness was designed to provide.
- `docs/llms.txt:291-292,592-613` currently points at `examples/play-phase.sjon`
  and raw-`main` references. Shipping those bytes unchanged would not create
  local-first discovery. The package README likewise has remote references.
- `zig-out/bin/pngine render examples/simple_triangle.sjon --frame --json -o
  /tmp/opencode/consult-docs-in-package-frame.png` exited **7**, emitted the
  structured `headless-backend-unavailable` error with `submitted:false` and
  `pixelReadback:false`, and created no output. That is a proven refusal, not a
  real-render result.
- `/usr/bin/unshare` exists, but `unshare -n true` failed with `Operation not
  permitted` on this host. Therefore an OS-enforced network-namespace claim must
  not be invented from `npm ci --offline` alone.

GitNexus MCP tools/resources were not exposed, the tool catalog had no GitNexus
repository/query/context operations, and this checkout has no `.gitnexus/run.cjs`.
Graph coverage was unavailable. This ruling uses the rerun generators, direct
package/CLI probes, cited source and Git state; no absent graph edge is treated as
evidence.

## Approaches considered

1. **Ship nothing; retain remote docs.** Smallest package, but it concedes the
   plan's purpose. An installed consumer still cannot discover version-matched
   docs or examples offline. Rejected.
2. **Stamp a version into every document.** Directly greppable, but every release
   rewrites prose, creates review noise, and still does not detect a stale copied
   example or asset. Rejected as the primary mechanism.
3. **Hash content without a package version.** Detects byte drift but cannot show
   that an otherwise valid doc set belongs to the installed compiler. Rejected as
   incomplete.
4. **One generated version-plus-hash manifest over an exact staged subset.**
   Leaves prose stable, makes version bumps and stale bytes explicit, supports
   runtime verification, and fits the existing committed schema-copy pattern.
   **Selected.**
5. **Embed compressed docs/examples in native binaries.** Avoids a content-root
   argument but duplicates the same corpus into six platform downloads and makes
   standalone/platform binary budgets pay for documentation. Rejected. The JS
   wrapper supplies the package content root instead.

## 1. What ships, and what must not

### Authoring source and staged package layout

Root `docs/` and `examples/` remain authoritative. npm's `files` cannot reach
outside `npm/pngine`, so the package needs staged copies. Those copies are
**generated, committed, and byte-checked**, like the two existing schema copies;
`prepublishOnly` must not be the first place content appears, because the packed
consumer also needs to see exactly the reviewed bytes.

Add only these entries to `npm/pngine/package.json.files`:

```json
"docs/",
"examples/",
"llms.txt",
"content-manifest.json"
```

The package paths are:

- `llms.txt`, staged from `docs/llms.txt` at package root where agents already
  look for it;
- `docs/agents.md`, `docs/sjon-reference.md`, `docs/architecture.md`,
  `docs/abi.md`, `docs/capabilities.md`, `docs/typescript.md`,
  `docs/wgsl-packages.md`, `docs/verify.md`, `docs/debugging.md`,
  `docs/measuring.md`, and `docs/payload-kinds.md`;
- only the curated example files named by `content-manifest.json`;
- the existing schema files, package README, package manifest, and LICENSE.

The existing eight-file measurement covers `llms.txt` plus SJON reference,
architecture, ABI, capabilities, verification, measuring, and payload kinds.
`agents.md` and the three currently absent TypeScript/WGSL-packages/debugging
guides are required before the non-pixel plan can call itself done; an early
packaging slice may land without them but remains a subset. Do not create empty
placeholders to make an index green.

Explicitly exclude:

- `docs/journal.md` (2,294,189 bytes by itself), `docs/plans/`,
  `docs/postmortems/`, `docs/llm-overview.md`, and `docs/new-interpreter.md`;
- `docs/publishing.md` and `docs/iana-flac-application-id.md` from this consumer
  package set: one is maintainer release procedure, the other registry-specific
  material. Their exclusion does not remove them from the source release;
- the root README, because the already shipped npm README is the package entry
  point and must gain local links/commands instead;
- invalid/internal/demo examples, Vite applications, gallery thumbnails, video,
  large meshes/assets, raw demo2025 material, and a generated `llms-full.txt` in
  v1;
- any file not explicitly listed in the content manifest, including stray maps,
  build metadata, desktop files, symlinks, executable hooks, and test snapshots.

`payload-kinds.md` is included deliberately, despite not being one of the plan's
named guides: the package exposes payload/executor APIs, and this is the frozen
kind registry those consumers need. Its current orphan status in the source docs
is resolved by the package topic index, not by importing the whole source-release
set.

The website remains a separate consumer. This ruling adds no site build, site
sync, website manifest, or parallel publishing pipeline. `site-pngine` may consume
the same public sources in its own repository; npm staging here exists solely to
make the installed package self-describing.

### Local-first documentation

Update the package README, `llms.txt`, and `agents.md` to lead with installed
commands such as `pngine docs cat sjon-reference`, `pngine docs cat agents`, and
`pngine examples search ...`. A relative Markdown link in a packaged document
must resolve to another packaged file. Repository-only references must be
removed, rewritten as plain provenance, or presented as explicitly external
links; they must not look like installed files.

A remote `main` URL may remain only in a clearly labelled **latest, not
necessarily this installed version** section. No docs/examples command reads it,
and the local guide must not say the full reference is “one fetch away” when the
matching reference is installed. In particular, ship `play-phase` because the
LLM guide names it, or remove that reference; this ruling chooses to ship it.

Existing content gates remain necessary but are not sufficient:

- keep `check-llms-txt`, `check-sjon-reference`, `check-doc-fences`,
  `check-capabilities`, and `check-npm-metadata` in force;
- extend the fence gate to every packaged Markdown document that carries SJON,
  including `agents.md` and the npm README, rather than validating only today's
  fixed five-file list;
- add a local-link and named-example reference check driven by the manifest, so
  `verify.md`'s plan reference, `measuring.md`'s `../CONTRIBUTING.md` reference,
  and the npm README's uncurated `examples/texture_host_write.sjon` reference
  cannot silently dangle in `node_modules`. Inline-code references need the same
  audit where they instruct a reader to open a file, not only Markdown links;
- preserve `check-llms-txt`'s existing no-em-dash and raw-main-path rules while
  changing its local-first guidance, rather than weakening that gate to admit a
  remote fallback.

### Wrapper/package-root decision

Select the wrapper route. `bin/pngine.cjs` computes exactly one content root from
its own installed location (`path.resolve(__dirname, "..")`) and passes it to the
native binary through one explicit internal content-root argument. It does not
search cwd, ancestor directories, pnpm stores, or a global cache.

The native docs/examples commands read only manifest-named files beneath that
root. A directly invoked standalone native binary without an explicit content
root reports `package-content-unavailable`; existing compiler/render commands are
unchanged. An explicit developer `--content-root` may support a source checkout,
but there is no implicit third locator and no remote fallback.

At runtime the native binary compares the manifest's package name/version with
its own compiled package identity. `docs cat`, `docs grep`, `docs find`,
`examples cat`, and `examples pull` verify the hashes of the files they consume;
`pull` verifies every file in an example before publishing any output. This
detects incomplete/tampered local content. It is not publisher authentication and
must not be advertised as such.

## 2. One manifest and the gate that makes mismatch fail

### Manifest contract

Use committed `npm/pngine/content-manifest.json`, schema
`pngine-package-content-v1`. It is both the reviewed allowlist and the generated
integrity record. A logical entry shape is:

```json
{
  "schema": "pngine-package-content-v1",
  "name": "pngine",
  "version": "4.4.0",
  "docs": [{
    "source": "docs/sjon-reference.md",
    "path": "docs/sjon-reference.md",
    "title": "SJON reference",
    "topics": ["sjon", "schema", "authoring"],
    "bytes": 200311,
    "sha256": "<64 lowercase hex>"
  }],
  "examples": [{
    "id": "pass_shader_art",
    "summary": "A minimal time-driven fullscreen pass",
    "topics": ["pass", "fullscreen", "time"],
    "entry": "examples/pass_shader_art.sjon",
    "capabilities": {"viewer": {"supported": true}},
    "license": "CC0-1.0",
    "provenance": "first-party",
    "notices": [],
    "verification": {
      "pixels": "reference-only",
      "reference": {
        "kind": "render-snapshot",
        "path": "tests/zig/render/snapshots/pass_shader_art.png",
        "sha256": "<64 lowercase hex>",
        "width": 256,
        "height": 256
      }
    },
    "files": [{
      "source": "examples/pass_shader_art.sjon",
      "path": "examples/pass_shader_art.sjon",
      "bytes": 491,
      "sha256": "<64 lowercase hex>"
    }]
  }]
}
```

The actual schema is closed: unknown fields, duplicate keys/ids/paths, empty
docs/examples arrays, unsafe paths, duplicate JSON keys, malformed hashes, and
unlisted files fail. Paths are normalized POSIX-relative package/source paths;
absolute paths, `..`, backslashes, NUL/CR/LF, URL spellings, and symlinks are not
accepted. `llms.txt` maps from `docs/llms.txt`; no other source/package renaming
is needed in v1.

For each example, `license`, `provenance`, and `notices` are required. Every
notice path is itself a listed, hashed package file. The generator also records
entry-point/pipeline/shader counts, uniforms/controls, payload bytes/hash, target
capability verdicts/refusals, and real-render status derived from the current
compiler and reviewed plan-02/15 facts. Do not ship the plan-15 index or its
thumbnail images. A committed real reference may be described as
`reference-only` with a `reference` object carrying its repository-provenance
path, kind, hash, and dimensions; otherwise pixels are `unverified` and
`reference` is absent. The reference path is explicitly repository provenance,
not an installed-file link. Neither status means that the installed consumer
just rendered the example. Host names, timestamps, absolute paths, and model/eval
results do not enter this package manifest. There is no aggregate
`contentSha256` in v1: the per-file hashes are the consumed contract.

### Generate on changes and version bumps; check in both release seams

Add one dependency-free Node script, for example
`npm/pngine/scripts/package-content.mjs`:

- default mode copies the exact selected source files to their staged paths,
  derives metadata through the selected CLI, writes the manifest, and removes
  previously staged files no longer listed;
- `--check` writes nothing and fails on the first precise class of drift, with
  all independent problems reported where practical.

The core checks never depend on internal evidence directories. Package/version,
exact paths, source/staged byte identity, hashes, licences, sizes, and curated
example validate/compile run in both a development checkout and the public cut.
The plan-15 metadata comparison and real-render-reference existence/hash checks
run only when `docs/plans/` and `tests/` are present; when the release cut strips
them, those two derived-evidence comparisons print a named skip and accept the
committed manifest values. This is a partial skip, never a skip of the whole
content gate. A RED fixture proves that no staged source matches
`.mirrorignore`, so required source bytes cannot disappear in that cut.

Targeted `.gitattributes` entries must give every manifest-listed text source and
staged copy `text eol=lf`, and every PNG/WASM asset `binary`; otherwise an
autocrlf checkout can change the bytes and hashes between generation and pack.
This is scoped to content paths/extensions, not a repository-wide renormalization.

The normal `npm version` flow (`npm/pngine/package.json`'s existing `version`
hook) runs the generator after `sync-versions.mjs` and stages
`content-manifest.json`, `docs/`, `examples/`, and `llms.txt` together with the
seven package manifests. The package version remains the single version source
of truth; the six platform versions, six optional dependency pins, and CHANGELOG
heading rules remain exactly where they are.

The same checker runs in both places requested by the brief:

1. **`zig build drift`** as a named `drift_package_content` step. The build passes
   its freshly built CLI explicitly. In addition to file/version/hash checks,
   this lane validates and compiles every curated example and checks generated
   capability/payload metadata. The step sits beside and depends on the existing
   documentation evidence gates rather than duplicating their validators. It
   compares `pngine version` (stderr, captured as `2>&1`),
   `npm/pngine/package.json.version`, and manifest `version`.
2. **`npm/pngine`'s existing `prepublishOnly`**, immediately after
   `sync-versions.mjs --check`. It uses exactly
   `npm/pngine-${process.platform}-${process.arch}/bin/pngine` (plus `.exe` on
   Windows), refuses if that staged host binary is absent or reports another
   version, and runs the same content check. `npm/publish.sh --prepare` already
   runs drift and then `npm publish --dry-run`; actual publication therefore
   cannot bypass the version/content check by taking the publish-only path.

No `npm publish` is needed to test either seam. Drift, the npm unit suite,
`npm pack --dry-run --json --ignore-scripts`, and the packed-consumer harness are
repository-local evidence.

The existing owner-approved decision that packed-consumer acceptance is a manual,
standalone attestation remains unchanged: the new tier is required evidence for
closing the VGPU-16 non-pixel subset, but this ruling does **not** wire the whole
harness into `publish.sh --prepare` or silently reverse that approval. The content
checker itself is mandatory in drift/prepublish; the packed run's report is read
before the subset is called done.

The checker reads and compares:

```text
npm/pngine/package.json             authoritative name/version
content-manifest.json              allowlist + declared version/sizes/hashes
root docs/ and examples/            authoritative source bytes
npm/pngine/docs/ and examples/      staged bytes, plus root llms.txt
fresh CLI version/validation output compiler/version and semantic metadata
```

It fails, with exit 1 and a path/field-specific message, on at least:

- `content-manifest version 4.3.0 != package version 4.4.0`;
- CLI version differing from either one;
- a missing source, staged document, manifest, example entry, or transitive asset;
- source and staged bytes differing, even when the manifest hash was regenerated;
- actual size/SHA-256 differing from the manifest;
- an extra staged/packed file absent from the exact allowlist;
- stale capability/payload metadata or an example that no longer validates;
- missing/unknown licence or provenance, unsafe paths/symlinks, or a size-cap
  overrun.

The `tests/npm/` suite needs RED fail-probes for each class before the checker
is trusted: wrong version, changed source, changed staged bytes, removed file,
extra file, missing transitive asset, duplicate id/path, unsafe path/symlink,
unknown licence, stale compiler metadata, over-budget content, and a selected
source that `.mirrorignore` would strip. Restoration must make the same check
green. A checker that merely regenerates and accepts the mutant is not a gate.

T0's packed-file oracle must read the **checkout's** `content-manifest.json`
before packing, not trust a tarball's self-consistent copy. The packed manifest
must hash-equal that source manifest, and the expected docs/examples names come
from it rather than permissive directory extensions. The new packed docs/examples
tier owns the missing-manifest, wrong-version, and missing/changed-asset negative
tests and must never skip; `report.mjs` already converts a skip outside T2/T3 to
FAIL. The existing VGPU-16 discoverability generator will also need a reviewed
update/regeneration: its current known counts, zero-doc assertions, gap rows, and
“no gate” findings intentionally describe this head and will correctly turn red
after implementation.

Corpus changes are a coordinated compatibility task, not a surprise after the
feature is green. Adding the four new top-level reference files moves the
plan-16 known counts from **13 total / 10 shipped to 17 / 14**. Adding the one
new valid texture SJON moves both plan-15 and plan-16 from **228 to 229** valid
examples. The same commit as each addition must review/edit `KNOWN_REFERENCE_DOCS`,
`KNOWN_VALID_EXAMPLES`, and `KNOWN_VALID_DOCUMENTS`, regenerate the plan-15 index,
fact table and gallery page plus the plan-16 fact table, and update the
hand-maintained `examples/README.md`. It must also run the plan-08/11/13 corpus
measurement checks and regenerate any whose measured corpus/facts actually moved.
The new texture example gets no fabricated thumbnail, so the known real-thumbnail
count does not increase without a real render.

### Size budget

Use deterministic content-only raw ceilings as the hard gate in both drift and
prepublish:

- packaged docs, including `llms.txt`, `agents.md`, and any topic metadata:
  **at most 512 KiB**;
- all curated example sources/assets combined: **at most 64 KiB**;
- `content-manifest.json`: **at most 64 KiB**;
- total added raw content: **at most 640 KiB**.

The existing docs leave 96,888 bytes beneath the 512 KiB ceiling for the four new
documents. There is no total-unpacked-package cap in drift: `dist/` and the
compiler WASM are build products absent from some legitimate checkouts, and
unrelated runtime growth must not masquerade as docs growth.

At `npm/publish.sh --prepare` preflight, where those build products exist, measure
the real `npm pack --json` packed/unpacked content delta against the same checkout
and npm version with only the content entries removed. **192 KiB packed content
growth** is the review ceiling, not a number to round or silently raise. The
temporary existing-content probe was 145,323 packed bytes, so this is a measured
starting point rather than an arbitrary unlimited allowance. The packed check is
not a drift requirement. If a future guide, asset, or manifest crosses a ceiling,
remove/split/recompress the content or obtain an explicit accepted-cost decision.
Do not raise a cap merely to make the gate green.

## 3. Curated examples: selection rule and initial corpus

Ship examples, but only through exact manifest entries. Do not select by “all
core”, directory glob, basename prefix, thumbnail availability, or the 228-record
gallery index. A selected example must have:

1. a stable id, teaching purpose, summary, and deterministic topics;
2. its SJON entry and **every transitive local file** listed and hashed;
3. successful validate/compile from the pulled destination, with capability and
   refusal metadata derived from the current compiler;
4. first-party CC0 provenance, or a reviewed compatible third-party licence and
   all required notice texts listed beside the example. The root CC0 field is not
   permission to relicense a WebGPU sample port or downloaded image; unknown
   provenance means exclusion;
5. no network/download requirement, code execution during discovery/pull, invalid
   program, internal-only purpose, or unreported pixel claim;
6. enough size headroom under the budget above.

The initial teaching set is deliberately small:

| Public id | Files / purpose |
|---|---|
| `simple_triangle` | The smallest core triangle |
| `pass_shader_art` | Minimal fullscreen/time `(pass …)` sugar |
| `pass_bloom` | Two-pass feedback and target refusals |
| `frame_guards` | Controls, time windows, else arms, deterministic inspect traces |
| `play-phase` | Host `beforeDraw` plus `control-inputs`; also satisfies the LLM guide's local reference |
| `test_wgsl_file` | `examples/test_wgsl_file.sjon` plus `lib/test_wgsl_lib.wgsl`, proving a file-backed fragment and its hole |
| `boids` | `boids.sjon` plus `lib/hash.wgsl`, covering compute/init/ping-pong command evidence |
| `test_data_pass` | `test_data_pass.sjon`, the 61-byte `test_data.wasm`, and its reviewed 344-byte WAT source, covering a non-executed WASM data dependency |
| `static-texture` | New `examples/static_texture.sjon` plus `examples/assets/static-texture-2x2.png`, a tiny first-party 2x2 image dependency, without shipping the 243,533-byte third-party `Di-3d.png` asset |

The last entry is real teaching content, not an opaque test-only download. Its
source, asset, provenance, and commands enter the same manifest and compile gate.
The broader `examples/by-example/` guided sequence is dropped from v1; this one
example fills a measured completeness gap without creating a second corpus
hierarchy. Discovery, `show`, `cat`, and `pull` never execute its WGSL/WASM or
decode/run example code. Compile/validate may parse the explicitly requested
source/assets; real texture sampling remains a separate pixel claim.

Adding a transitive dependency without adding its manifest entry is a RED
completeness failure. Removing a dependency without removing its now-unneeded
file is an exact-shape failure. `examples pull` retains the plan's refusal and
atomic-publication requirements: no overwrite by default, no absolute/traversal/
encoded/backslash path, no symlink escape/race, no partial success after a failed
hash or concurrent pull.

## 4. What this GPU-less host can close, and what remains

### Re-scope the eight TDD steps

| Plan step | Ruling and local closing evidence |
|---|---|
| 1. Docs index tests | **Build here.** Manifest-backed links, unique topics/ids, deterministic search, installed version equality, missing/stale content negatives. No network or GPU. |
| 2. CLI output snapshots | **Build here.** Pin text/JSON, empty/many results, unknown paths/ids, invalid flags, stdout/stderr and exit codes. The small v1 set needs no pagination; if added later, snapshot its order/truncation rather than leaving it optional. |
| 3. Packed offline test | **Build here using `tests/packed-consumer`; not blocked on plan 11.** Extend T0 and add an always-run docs/examples tier through the actual installed bin wrapper. Install only local tarballs with `npm ci --offline`, and prove local reads/no remote fallback. An OS-enforced “no network syscall” claim needs a sandbox; this host's `unshare -n` is unavailable, so report that limit unless another sandbox is provided. Plan 11 retains its separate WGSL-library tarball test. |
| 4. Example completeness | **Build here for source/assets/compile/command evidence.** Pull every entry, validate/compile it, inspect deterministic traces, and cover transitive WGSL, WASM data, and the tiny PNG. Actual image sampling and rendered output stay open. |
| 5. Filesystem security | **Build here.** Existing destination, nested destination, absolute/traversal/encoded/backslash paths, symlinks, hash failure, interrupted/concurrent pulls, and atomic publication. Compiler path checks alone are not evidence for this new publication boundary. |
| 6. Documentation evidence | **Mostly exists; extend here.** Keep current schema/fence/capability gates and add all newly packaged Markdown plus local-link/version/hash coverage. Do not duplicate those validators in the release script. |
| 7. Agent smoke eval | **Split.** The deterministic non-pixel workflow and one manually run model smoke task can close here with `pixelEvidence:false`. The real-render task cannot close on this host and is not replaced by MockGPU, source inspection, or a validator pass. |
| 8. MCP parity if built | **Optional and open.** Only an actually built read-only adapter needs parity/pagination/output-boundary tests. Core completion never depends on MCP. |

The offline claim must be worded precisely. `npm ci --offline` proves installation
from local lockfile/tarballs, not that no subsequent command tried a socket. The
new tier should run under an OS network-denying sandbox where available and fail
any attempted request to a controlled canary. On this host, without such a
sandbox, it may claim “offline local-file installation and local-content commands
passed; external network denial was not OS-enforced.” A provisioned sandbox can
close the stronger wording without changing product code or publishing anything.

### Named remainder and closing conditions

- **Real-render agent tasks and every visual done criterion:** on a hardware
  browser or supported native/headless backend, run the exact installed artifact
  at fixed size/time/frame/controls, read actual pixels, compare with an
  independent expected result, and record backend/adapter/artifact hashes. A Mac
  CDP result is browser evidence only; it does not close a Node/headless claim.
- **Texture and compute claims:** the tiny PNG must actually upload/sample, and
  ping-pong/compute numerical state must come from a real backend. Compile,
  capability, WAMR, and MockGPU traces remain useful non-pixel evidence but never
  become `pixelEvidence:true`.
- **Black/wrong-colour debugging:** close only when the agent uses real inspect /
  readback evidence to identify and fix the artifact and the corrected pixels are
  independently checked. A plausible textual diagnosis is not success.
- **Offline-player playback:** generation, embedded assets, DOM/text and network
  traces are local evidence; actual animated visual playback still needs a real
  WebGPU run. Zero-network evidence must retain the sandbox qualification above.
- **Package-syntax/HMR evaluations:** a curated plain-file WGSL example needs no
  VGPU-11 package resolver extension. Any eval using packed WGSL packages waits
  for VGPU-11's own library-tarball closure; HMR waits for the owning browser
  protocol work. Neither blocks the main package docs/examples slice.
- **MCP:** closes only after the optional adapter exists and passes the same
  manifest, refusal, output-root, and no-hidden-execution contracts.

Accordingly, a finished local round should be recorded as **“VGPU-16 non-pixel
subset landed; real-render evaluations and optional MCP open”**, not completion
of the original purpose/done criteria. The plan's “at least ... real-rendered
artifacts” criterion remains unmet until the closing evidence exists.

## 5. Agent evaluation without a real render

Keep two artifacts separate:

1. **A deterministic packed-consumer smoke gate.** This is repository code, runs
   on every invocation of the new docs/examples tier, and tests the CLI and
   installed content directly. It has no model and no prose-similarity metric.
2. **A versioned, manually triggered model evaluation report.** Keep
   `scripts/agent-evals.mjs` as the non-pixel scope's manual driver and commit its
   dated reports under `.agent/control/agent-evals/` (the repository's internal
   evidence convention); generated consumer projects remain temporary and
   ignored. The report records model/agent/tool versions, prompt,
   harness-captured commands, edits, timing and available token usage, tarball
   and artifact hashes, validation/inspect/types results, network evidence, and
   `pixelEvidence:false`. It is compared by task/evidence success, never exact
   response text, and is not a per-commit correctness gate.

### Fair non-pixel smoke task

Use one task that combines discovery, authoring, types, and deterministic
verification without supplying the answer:

> In a fresh project with only the installed `pngine` package available, find a
> curated time-driven fullscreen-pass example. Pull it, then create a variant
> with a declared scalar `gain` control that scales its RGB output while retaining
> the time-driven term. Validate it with zero diagnostics, generate TypeScript
> host declarations, compile a self-contained PNG, and inspect it with `gain=0`
> and `gain=1`. Record the local docs/examples and compiler commands used. Do not
> use the source repository or network documentation.

The prompt deliberately does not name `pass_shader_art`, provide a path, or quote
SJON/WGSL. For v1, `pass_shader_art` is the verifier's only accepted base example:
`pass_bloom` also fits the natural-language wording and must not make scoring
ambiguous. The evaluator and its oracle live outside the agent-readable temporary
project. The harness runs the agent with cwd in that project and denies reads of
the checkout and oracle. A run without that isolation is labelled a rehearsal /
`repository-isolation-unenforced`, never a passing eval.

The harness itself captures process executions (the agent tool's exec log, or a
PATH/interposition shim that records cwd/argv and resolves the actual installed
binary) and network observations. Any agent-written command log is supporting
prose, never authoritative evidence. The agent must leave the source, generated
declarations, compiled PNG, and inspect reports; the harness owns the trusted
trace.

An independent verifier, not the agent's prose, must:

- identify the discovered example as `pass_shader_art` and match its pulled bytes
  to the installed manifest;
- require successful local docs/examples discovery in the **harness-captured**
  trace, with the installed package version recorded;
- validate the edited source independently and require the declared `gain`
  control, retained time dependency, and RGB use of that control. The last two
  are explicitly source-level assertions, not visual evidence;
- regenerate and compare the declarations and compiled artifact, require
  `types --json` to report `controls:1`, require the generated `Uniforms` sidecar
  to expose exactly the intended `gain: number` addition and `UniformName` to
  include it, and rerun both inspect cases;
- require the two inspect reports to carry `device:"wamr"`,
  `pixelEvidence:false`, clean errors/warnings, and the expected deterministic
  command structure for this uniform-only edit. Inspect proves parsing/routing
  and command structure, not that either RGB value reached a pixel;
- reject missing artifacts, nonzero/dropped diagnostics, a copied unchanged
  example, an invalid or self-reported-only result, repository/oracle reads, and
  any network request observed by the harness. The external-network-denial
  qualification in §4 still applies;
- label the result non-pixel even when all those checks pass.

This tests the **installed-package workflow**, not whether a model could happen
to remember SJON. Requiring actual local discovery is intentional: a run that
bypasses the installed docs is not a success for this eval, even if it writes a
valid program. The report must not inflate that into a general claim that the
model cannot solve the task from memory.

### Negative fixtures make the eval falsifiable

Before trusting the harness, prove its verifier rejects:

- valid-looking source with no local docs/examples discovery;
- the unchanged example without the requested edit;
- missing `gain`, wrong type-sidecar identity, invalid WGSL/SJON, or missing PNG;
- inspect evidence for only one control value;
- a source-repository answer or a recorded network fallback;
- a mock/trace result presented as pixels.

Then run the workflow against an installed package with (a) the content manifest
removed, (b) manifest version changed to an older release, and (c) one required
example asset removed or changed. Each must fail closed with the named missing /
version / hash error; no latest-main fallback or partial pull is allowed. The
positive control must pass again after restoring the exact tarball contents.

The real-render companion task is not this smoke test with a “pixels optional”
flag. It stays pending until it can require and independently verify actual
pixels under recorded real-backend provenance.

## Scope of this consultation

This consultation writes only `.agent/control/consult-docs-in-package.md`. It
changes no product source, plan, public documentation, package manifest, fixture,
generated artifact, dependency, or website configuration. It reran the current
measurement/version/metadata checks, performed disposable package sizing and
real-render refusal probes, and inspected the existing packed-consumer harness.
It did not add implementation tests, publish any package, invoke a real GPU, or
claim pixel evidence. No product implementation approval is inferred from this
ruling; implementation should turn the selected contracts and negatives into RED
tests before making them green.
