# pngine 4.5.0 release preparation — 2026-12-04 (macOS arm64)

Scope agreed with Hugo: bump versions, curated CHANGELOG for the VGPU arc, run
the release gates and `./npm/publish.sh --prepare` dry run, commit locally.
Stop before registry publish, tag and public mirror.

## Version

`4.5.0` (minor). "pngine 5" is the arc name, not the semver major.

## Commits

| Commit | Subject |
| --- | --- |
| `00b6aef9` | style(verify): format suite.zig |
| `b96c265c` | test(release): make the gates host-independent |
| `40ff8003` | release(pngine): 4.5.0 |
| `a6d4b6a3` | test(render): record the 4.5.0 corpus coverage |
| `55570e7d` | fix(npm): accept trace facts from the manifest on WAMR-less binaries |

Base: `c1cf36b3`.

## What the release commit carries

- `npm/pngine/package.json` and six `npm/pngine-*/package.json` at 4.5.0, with
  all six optionalDependencies pins stamped (`sync-versions.mjs --check` green).
- `CHANGELOG.md` `## [4.5.0] - 2026-12-04` section: the VGPU arc, with a
  Known limits section.
- `npm/pngine/content-manifest.json` at 4.5.0; staged docs unchanged except
  `npm/pngine/docs/agents.md` (version example) and the refreshed `verify.md`
  hash from the prior staging drift.
- `docs/agents.md` example output at 4.5.0.
- Generated fact tables refreshed for the version only:
  `docs/plans/vgpu/15-gallery-facts.md`, `16-discoverability-facts.md`.

## Pre-existing defects fixed to unblock the release gates

1. `src/verify/suite.zig` failed `zig fmt --check` (joined function body).
2. `npm/publish.sh` gate ran `zig build drift`/`test` against the host GPU
   build, while the VGPU fact tables are generated from the GPU-less CLI the
   npm binaries ship, and `test` depends on `drift` (build.zig:3094). Both now
   pass `-Dgpu-native=false`; documented in `docs/publishing.md`.
3. macOS exposes `TMPDIR` under the `/var` symlink; CLI path tests compare real
   paths. `publish.sh` now resolves TMPDIR physically.
4. `tests/npm/docs-commands.test.js` hardcoded package version 4.4.0 and the
   `linux-x64` platform package; now derives both from the manifest and host.
5. `tests/npm/package-content.test.js` fail-probes hardcoded 4.4.0; now use the
   package version.
6. `tests/zig/render/coverage.txt` was stale for the new arc examples;
   regenerated (57 snapshots byte-identical, `test-render` 57/57).
7. `package-content.mjs --check --host-binary` failed the release preflight:
   the staged cross-compiled binary is built with `has_wamr = false`, so
   `inspect` reports `device: none` and zero command traces. `pipelines` was
   derived as 0 and compared against the manifest. The checker now accepts the
   committed pipeline count with a named `SKIP example <id>: pipelines accepted
   from the committed manifest (inspect device none)` per example. The host CLI
   (WAMR) still derives and compares every count.

## Gates (see prepare log)

- `zig fmt --check src tools tests build.zig` — exit 0.
- `zig build drift -Dgpu-native=false` — 181/181 steps.
- `zig build test -Dgpu-native=false` — 2645/2645 tests (benign Zig 0.16
  "failed command" lines are stderr from tests, per upstream issues #31077 /
  #35202).
- `zig build test-standalone -Doptimize=ReleaseFast` — 1911/1911 tests.
- `zig build gen-render-snapshots` + `zig build test-render` — 57/57, no drift.
- `npm run test:types` — clean.
- `npm run test:npm` — 3238 pass, 0 fail, 1 skipped.
- `sync-versions.mjs --check` — all 7 packages at 4.5.0.

## Remaining (needs Hugo, terminal + 2FA)

## `./npm/publish.sh --prepare` — passed (exit 0)

```
--- Verify the staged binaries
  darwin-arm64: pngine 4.5.0 (host binary)
  darwin-x64: 6.8M   linux-arm64: 6.2M   linux-x64: 6.9M
  win32-arm64: 6.3M  win32-x64: 7.4M
--- Preflight (npm publish --dry-run, every package)
  six platform packages: 2.7–3.0 MB, 3 files each
  pngine: 1.7 MB, 100 files
prepared. Nothing touched the registry.
```

Registry check: `npm view pngine@4.5.0` is E404, no `v4.5.0` tag exists.
Working tree tracked-clean after the commits.

## Remaining (needs Hugo, terminal + 2FA)

```
./npm/publish.sh --publish
./scripts/mirror.sh --tag --gh-release \
  git@github.com:HugoDaniel/pngine.git \
  https://git.hugodaniel.com/releases/pngine.git
```
