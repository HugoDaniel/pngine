# VGPU-16 Task 2 report — installed content manifest, staged docs, three examples

Status: **complete for the docs half plus the three Task 2 examples.** The broader
curated example set, `examples/static_texture.sjon`, the native `docs`/`examples`
commands, the packed-consumer tier, MCP, site build and publishing are not in this
task and remain open.

- Branch: `agent/pngine50`, implementation commit **`7b93cfd2`**
  (`feat(npm): ship the installed content subset (VGPU-16 2)`), parent `9c872dfb`.
- This report is the only later commit.
- Worktree was clean at `9c872dfb`; no commit was made on a dirty base.
- GitNexus was unavailable in this harness: `tools.gitnexus.list_repos` does not
  exist, there is no `.gitnexus/run.cjs` in this checkout, and no MCP resource was
  exposed. Graph coverage is therefore unavailable; all evidence below is source,
  test and command output.

## 1. Gate exits (final tree)

| Gate | Result | Evidence |
| --- | --- | --- |
| `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | **exit 0** | `Build Summary: 178/178 steps succeeded; 2641/2641 tests passed` |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **exit 0** | `Build Summary: 106/106 steps succeeded; 1911/1911 tests passed` |
| `node --test tests/npm/*.test.js` | **exit 0** | `3156 tests, 3151 pass, 5 skipped, 0 fail` (270.6 s) |
| `npm run test:types` | **exit 0** | `snapshots: 11 families match`; `type declarations: 6 sidecars generated, 45 agreement cases, tsc clean, snapshots current` |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **exit 0** | all generated artifacts current, including `package-content: OK — 8 docs, 3 examples, 4 example files at 4.4.0` and `discoverability facts are current` |

Targeted gate:

```text
$ zig build drift_package_content --cache-dir /var/tmp/zigcache-pngine
package-content: OK — 8 docs, 3 examples, 4 example files at 4.4.0   [exit 0]
```

The five npm skips are environment skips, not content-gate skips: one
`native skipped: this binary was built without -Dgpu-native`, and four
`gpuweb spec absent at ../gpuweb/spec/index.bs` conformance cases.
`tests/npm/package-content.test.js` (32 tests) and
`tests/npm/discoverability-facts.test.js` (17 tests) both pass inside the suite.

## 2. What ships

Staged files (13), all committed and byte-checked:

```text
npm/pngine/llms.txt                                  (from docs/llms.txt; package root)
npm/pngine/docs/sjon-reference.md
npm/pngine/docs/architecture.md
npm/pngine/docs/abi.md
npm/pngine/docs/capabilities.md
npm/pngine/docs/verify.md
npm/pngine/docs/measuring.md
npm/pngine/docs/payload-kinds.md
npm/pngine/examples/simple_triangle.sjon
npm/pngine/examples/pass_shader_art.sjon
npm/pngine/examples/test_wgsl_file.sjon
npm/pngine/examples/lib/test_wgsl_lib.wgsl
npm/pngine/content-manifest.json
```

`npm/pngine/package.json.files` gained exactly:

```json
"docs/",
"examples/",
"llms.txt",
"content-manifest.json"
```

The manifest is the reviewed allowlist; the generator also walks the staged
`docs/` and `examples/` trees and fails any staged file absent from the manifest
(`extra staged file: <path>`), and any manifest path not covered by `files[]`.

### Excluded, and how exclusion is proven

Excluded from the package content:

```text
docs/journal.md
docs/plans/
docs/postmortems/
docs/llm-overview.md
docs/new-interpreter.md
docs/publishing.md
docs/iana-flac-application-id.md
root README.md
```

Proof in `tests/npm/package-content.test.js`:

- `ships only the selected docs and never the excluded authoring material` asserts
  no staged copy and no manifest source equals each excluded path, that only the
  eight selected doc entries exist, and that `npm/pngine/docs/agents.md` is absent.
- `shows the selected files in npm pack and none of the excluded docs` runs
  `npm pack --dry-run --json --ignore-scripts` and asserts each excluded path is
  absent; the measured absent list was `[]`.
- The checker's staged-tree walk is a second proof: any file under
  `npm/pngine/docs` or `npm/pngine/examples` not named by the manifest fails.
- The root README is not staged; the package keeps its own `README.md`.

`docs/agents.md`, `docs/typescript.md`, `docs/wgsl-packages.md` and
`docs/debugging.md` do not exist at this head. No placeholder was created. The
manifest omits them and the record says so. (The existing discoverability facts
still name TypeScript, WGSL packages and debugging as absent requested guides.)

## 3. Manifest shape

Committed `npm/pngine/content-manifest.json`, schema
`pngine-package-content-v1`, version `4.4.0`, 9,518 bytes:

```json
{
  "schema": "pngine-package-content-v1",
  "name": "pngine",
  "version": "4.4.0",
  "docs": [...],
  "examples": [...]
}
```

Full doc entry (one of eight; `llms.txt` uses `source: docs/llms.txt` and
`path: llms.txt`):

```json
{
  "source": "docs/sjon-reference.md",
  "path": "docs/sjon-reference.md",
  "title": "SJON syntax reference",
  "topics": ["reference", "schema", "sjon"],
  "bytes": 200311,
  "sha256": "be57ef1092d55d450db68095d9ab731aee064d537be142d109214788c4b591c0"
}
```

Full example entry (the transitive-file case):

```json
{
  "id": "test_wgsl_file",
  "summary": "A file-backed fragment and its filled hole",
  "topics": ["file", "fragment", "wgsl"],
  "entry": "examples/test_wgsl_file.sjon",
  "capabilities": {
    "viewer": {"supported": true, "refusals": []},
    "dev": {"supported": true, "refusals": []},
    "core": {"supported": true, "refusals": []},
    "mini": {"supported": true, "refusals": []},
    "html": {"supported": true, "refusals": []},
    "play": {"supported": true, "refusals": []},
    "inspect": {"supported": true, "refusals": []},
    "native": {"supported": true, "refusals": []},
    "node": {"supported": false, "refusals": ["plan 03 has not landed; no Node surface exists"]}
  },
  "license": "CC0-1.0",
  "provenance": "first-party",
  "notices": [],
  "verification": {"pixels": "unverified"},
  "derived": {
    "validate": {"status": "ok", "diagnostics": 0},
    "compile": {
      "status": "ok",
      "bytes": 1262,
      "sha256": "22a924280768335085cf5579474994005d58228488155a612639509c5a97c2d0"
    },
    "entryPoints": 2,
    "pipelines": 1,
    "shaders": 2,
    "uniforms": {"count": 0, "names": []},
    "controls": {"count": 0, "names": []}
  },
  "files": [
    {
      "source": "examples/lib/test_wgsl_lib.wgsl",
      "path": "examples/lib/test_wgsl_lib.wgsl",
      "bytes": 646,
      "sha256": "3f68a51ed3c4a64764f943c31b7ad770cbaa6fc3357a87a5c952c1ecfcacbb81"
    },
    {
      "source": "examples/test_wgsl_file.sjon",
      "path": "examples/test_wgsl_file.sjon",
      "bytes": 1107,
      "sha256": "74f4124b7e761cd42a0e525f6d9f955531d3579b27976d3ce3ba3349f6dd8ab4"
    }
  ]
}
```

There is no aggregate `contentSha256`; per-file `bytes` + `sha256` are the
consumed contract. Host names, timestamps, absolute paths and model/eval results
are absent.

### Closed-contract enforcement

`npm/pngine/scripts/package-content.mjs` rejects, by name:

- unknown top-level/doc/example/file/capability/verification/derived fields;
- duplicate JSON keys (a tokenizer, not `JSON.parse`, so a shadowed key cannot
  silently win), duplicate doc paths/sources, example ids/entries, file paths;
- empty `docs`/`examples`/`files`/`topics`;
- absolute, `..`, `.`, backslash, NUL/CR/LF, URL-spelling and non-normalized
  paths, plus source/staged symlinks;
- malformed sha256 (must be 64 lowercase hex), unknown licence or provenance;
- `reference` present with `pixels: "unverified"`, or absent with
  `reference-only`; notices not present in the same example's hashed files;
- unlisted/extra staged files, missing files, source/staged byte differences,
  stale bytes/sha256, wrong package/manifest/CLI version, stale derived metadata,
  and all four size ceilings.

`--check` writes nothing; derivation uses temporary pulls and temporary compile
outputs only.

## 4. The three curated examples

All three validate with zero diagnostics and compile from the **pulled
destination** (a fresh temp tree containing exactly the manifest file set).

| id | files | payload | entry/pipeline/shader | uniforms | controls | pixels |
| --- | --- | --- | --- | --- | --- | --- |
| `simple_triangle` | 1: 1032 B `80768d…04f48` | 631 B `d5fe8d…b8433` | 2 / 1 / 1 | 0 | 0 | `reference-only`, `tests/zig/render/snapshots/simple_triangle.png`, 256×256, `a139a2…f57ba5` |
| `pass_shader_art` | 1: 491 B `22dd0f…10fb48` | 1372 B `c30def…2bb4f` | 2 / 1 / 1 | 4: `aspect`, `height`, `time`, `width` | 0 | `reference-only`, `tests/zig/render/snapshots/pass_shader_art.png`, 256×256, `784185…ddc951` |
| `test_wgsl_file` | 2: 646 B `3f68a5…acbb81`, 1107 B `74f412…dd8ab4` | 1262 B `22a924…c2d0` | 2 / 1 / 2 | 0 | 0 | `unverified` |

Capability verdicts (nine surfaces):

- `simple_triangle`: all supported except `node` (`plan 03 has not landed; no Node surface exists`).
- `pass_shader_art`: all supported except `mini` (`flat.zig refuses create_sampler (pNGf has no decoder arm)`) and `node` (same plan-03 message).
- `test_wgsl_file`: all supported except `node` (same plan-03 message).

`test_wgsl_file.files` includes `examples/lib/test_wgsl_lib.wgsl`; removing that
entry is a RED test (`manifest … files: missing …`) and removing the physical
file is named as a missing transitive asset.

No example claims the installed consumer rendered anything. `reference-only`
means a committed repository render exists; the path is provenance, not an
installed file link.

## 5. Gate seams

### 5.1 `zig build drift`

`build.zig` registers a named `drift_package_content` step and hangs it from
`drift`:

```zig
const drift_package_content = b.addSystemCommand(&.{
    "node", "npm/pngine/scripts/package-content.mjs", "--check", "--cli",
});
drift_package_content.addArtifactArg(cli);
```

The freshly built CLI is passed explicitly. The step checks package/version/
paths/byte identity/hashes/licences/sizes, validates and compiles every curated
example, and compares `pngine version` (stdout+stderr, i.e. captured `2>&1`) with
`npm/pngine/package.json.version` and the manifest's version.

### 5.2 `npm/pngine` `prepublishOnly`

```text
... node scripts/bundle.cjs && node scripts/sync-versions.mjs --check && node scripts/package-content.mjs --check --host-binary
```

The checker runs immediately after `sync-versions.mjs --check`. `--host-binary`
resolves exactly `npm/pngine-${process.platform}-${process.arch}/bin/pngine`
(`.exe` on Windows), refuses if absent, reports a non-4.4.0 version, and runs the
same content check. The npm `version` hook now also runs the generator after
`sync-versions.mjs` and stages `content-manifest.json`, `docs/`, `examples/`,
`llms.txt` with the seven manifests.

Proof of the prepublish seam: the checked-in staged host binary predates the
current `inspect` command trace, so the gate correctly refuses its stale derived
metadata. For the proof run I temporarily copied the freshly built
`zig-out/bin/pngine` over `npm/pngine-linux-x64/bin/pngine`, ran:

```text
$ (cd npm/pngine && node scripts/package-content.mjs --check --host-binary)
package-content: OK — 8 docs, 3 examples, 4 example files at 4.4.0   [exit 0]
```

and restored the tracked binary byte-for-byte (`git status` clean for that path).
The normal release flow refreshes it via `zig build npm` +
`prepare-publish.sh` before publish.

### 5.3 Release-cut skip

`docs/plans/` and `tests/` only supply derived evidence. With both absent,
`checkPackageContent` returned:

```json
{
  "findings": [],
  "notes": [
    "note: .mirrorignore is absent (release cut); no source can be held back here.",
    "SKIP plan-15 metadata comparison: docs/plans is absent (release cut); committed values accepted.",
    "SKIP render reference check: tests/ is absent (release cut); committed values accepted."
  ]
}
```

This is a partial skip: package/version/path/hash/byte/compile checks still ran
and passed. The same fixture is a regression test (`skips only the two
derived-evidence comparisons in a release cut`).

### 5.4 `.mirrorignore` RED fixture

`fails a selected source that .mirrorignore would strip` appends
`docs/abi.md` to a fixture `.mirrorignore`; the checker fails
`mirrorignore: docs/abi.md is held back by docs/abi.md`. On the committed tree,
no manifest source matches `.mirrorignore`, so required source bytes cannot
disappear in the cut.

## 6. Stale-proof and pack proof

### 6.1 `--check` green on the committed tree

```text
$ node npm/pngine/scripts/package-content.mjs --check --cli zig-out/bin/pngine
package-content: OK — 8 docs, 3 examples, 4 example files at 4.4.0   [exit 0]
```

### 6.2 Stale-prove on the committed tree

Mutated one staged byte in `npm/pngine/docs/abi.md`, then ran `--check`:

```text
package-content: 3 problem(s):
  - source / staged mismatch: docs/abi.md
      (source d3ffd7504b3da6abdb1d6ff83c7629a6dc3ef06c7745a7608b20d8ef938077dc
       != staged 1b01a13e0651f005aa8f30e40bad4a99fce22bdb3d27bda0ff4aa59299eb468c)
  - bytes: docs/abi.md: manifest 54786 != actual 54812
  - sha256: docs/abi.md: manifest d3ffd7504b3da6abdb1d6ff83c7629a6dc3ef06c7745a7608b20d8ef938077dc
            != actual 1b01a13e0651f005aa8f30e40bad4a99fce22bdb3d27bda0ff4aa59299eb468c
[exit 1]
```

Restored the byte, then:

```text
$ node npm/pngine/scripts/package-content.mjs --check --cli zig-out/bin/pngine
package-content: OK — 8 docs, 3 examples, 4 example files at 4.4.0   [exit 0]
```

The restored file hash equals the manifest hash; no tracked/untracked drift
remained.

### 6.3 `npm pack --dry-run`

```text
$ (cd npm/pngine && npm pack --dry-run --json --ignore-scripts)
files: 82
size (packed): 1,603,461 B
unpackedSize: 4,715,828 B
content files: 13 (7 docs + llms.txt + 4 example files + content-manifest.json)
content raw bytes: 440,194
excluded paths present: none
```

`npm pack` shows `llms.txt`, `docs/{sjon-reference,architecture,abi,capabilities,verify,measuring,payload-kinds}.md`,
`examples/{simple_triangle,pass_shader_art,test_wgsl_file}.sjon`,
`examples/lib/test_wgsl_lib.wgsl` and `content-manifest.json`. It does not show
the journal, plans, postmortems, overview/interpreter/publishing/IANA docs, nor a
root-README copy.

### 6.4 `node_modules`-style resolution

`packs the selected content and a consumer reads the same bytes from node_modules`
runs a real `npm pack`, extracts the tarball into a temporary
`node_modules/pngine`, and compares every manifest doc/example file and
`content-manifest.json` byte-for-byte with the repository copies. It passes inside
the npm suite.

### 6.5 Size delta against the ruling

Ruling baseline at `39e8ca68`: 69 files, 1,461,645 packed B, 4,275,420 unpacked B.

| Measure | Baseline | Now | Delta |
| --- | ---: | ---: | ---: |
| packed | 1,461,645 | 1,603,461 | **+141,816 B (138.5 KiB)** |
| unpacked | 4,275,420 | 4,715,828 | +440,408 B |
| files | 69 | 82 | +13 |

The ruling's packed-content review ceiling is **192 KiB**; this is **54,792 B
under** it, not raised.

Deterministic raw ceilings:

| Content | Actual | Cap | Headroom |
| --- | ---: | ---: | ---: |
| docs incl. llms | 427,400 | 524,288 (512 KiB) | 96,888 |
| curated examples | 3,276 | 65,536 (64 KiB) | 62,260 |
| content-manifest | 9,518 | 65,536 (64 KiB) | 56,018 |
| total added raw | 440,194 | 655,360 (640 KiB) | 215,166 |

## 7. Tests added

`tests/npm/package-content.test.js` (32 tests) includes RED fail-probes for:
wrong manifest version, CLI/package version mismatch, changed source, changed
staged bytes, removed file, extra file, missing transitive asset, duplicate
example id and doc path, unsafe path, staged symlink, unknown licence, unknown
field, malformed sha256, duplicate JSON key, empty docs, stale compiler metadata,
over-budget content, `.mirrorignore` strip, stale plan-15 metadata, corrupted
render reference, release-cut partial skip, generator staging/removal, version
and prepublish hook wiring, `.gitattributes` via `git check-attr`, npm pack
contents, prepublish seam from the package cwd, and real tarball resolution.

`tests/npm/discoverability-facts.test.js` and
`scripts/measure-discoverability-facts.mjs` were reviewed and updated for the new
package reality: llms maps to package root, docs/examples/llms ship, the
version/content gate exists, and the packed docs/examples tier is build work
rather than a plan-11 blocker. `docs/plans/vgpu/16-discoverability-facts.md` was
regenerated.

`tests/packed-consumer/lib/packed-shape.mjs` gained the `docs/` and `examples/`
extension allowlists so T0 does not treat the newly shipped directories as
unclassified.

`.gitattributes` is scoped, not a repo-wide renormalization: every manifest text
source and staged copy is `text eol=lf`; staged example PNG/WASM and the two
committed render references are `binary`. The test runs `git check-attr` over
every manifest path and asserts `text: set`, `eol: lf` for text and
`text: unset`, `diff: unset` for render PNGs.

## 8. Remaining risks / limits

- The checked-in `npm/pngine-linux-x64/bin/pngine` is older than the current
  `inspect` command trace. `--host-binary` correctly fails its stale derived
  metadata until the release flow refreshes the staged binaries. Drift uses the
  freshly built CLI and is green.
- `docs/agents.md`, `docs/typescript.md`, `docs/wgsl-packages.md` and
  `docs/debugging.md` remain absent. The manifest is therefore a reviewed subset,
  not the full plan-16 documentation set.
- The remaining curated examples and `examples/static_texture.sjon` are Task 3.
  No pixel result is claimed; the two references are repository provenance only.
- MCP, site build, publishing and the packed-consumer docs/examples tier are out
  of scope and untouched.
- GitNexus graph coverage was unavailable (no tool/resource, no local runner).

## 9. Changed files in `7b93cfd2`

```text
.gitattributes
build.zig
docs/plans/vgpu/16-discoverability-facts.md
npm/pngine/package.json
npm/pngine/content-manifest.json
npm/pngine/llms.txt
npm/pngine/docs/{sjon-reference,architecture,abi,capabilities,verify,measuring,payload-kinds}.md
npm/pngine/examples/{simple_triangle,pass_shader_art,test_wgsl_file}.sjon
npm/pngine/examples/lib/test_wgsl_lib.wgsl
npm/pngine/scripts/package-content.mjs
scripts/measure-discoverability-facts.mjs
tests/npm/discoverability-facts.test.js
tests/npm/package-content.test.js
tests/packed-consumer/lib/packed-shape.mjs
```
