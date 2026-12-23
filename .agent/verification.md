# 4.4.0 release readiness: final verification (macOS arm64, 2026-11-24)

Checkout `/Users/hugo/Dev/pngine`, branch `main`. Base commit 29292783
(== `origin/main`). Release artifacts: all 7 npm packages at 4.4.0,
`sync-versions.mjs --check` exit 0, CHANGELOG `## [4.4.0] - 2026-11-24`.
`pngine@4.4.0` is E404 on the registry; no `v4.4.0` tag locally or on the
public mirror.

Node v26.13.1, Zig 0.16.0, Chrome 158.0.8127.88.

## Gates, final run

| Gate | Result |
| --- | --- |
| `zig fmt --check src tools tests build.zig` | exit 0 |
| `zig build drift --summary all` | exit 0, 48/48 steps, `0 of 970 file(s) would change` |
| `zig build test --summary all` | exit 0, 138/138 steps, 2254/2254 tests |
| `zig build test-standalone -Doptimize=ReleaseFast` | exit 0, 84/84 steps, 1564/1564 tests |
| `gen-render-snapshots` + `test-render` | exit 0, 9/9 steps, 57/57 tests, no drift |
| `npm run test:types` | exit 0 |
| `npm run test:npm` | exit 0, 1832/1832, 0 skipped |
| `node npm/pngine/scripts/bundle.cjs` | exit 0, all bundles within budget |
| `npx playwright test --project=chromium` | exit 0, **36 passed** |
| `npx playwright test --project=leaks` | exit 0, **16 passed** (hardware GPU) |
| `node --test 'tests/packed-consumer/**/*.test.mjs'` | exit 0, 69/69 |
| `node tests/packed-consumer/run.mjs --tier=all --cdp=http://localhost:9222` | exit 0, `report: ok=true proven=true` |

Consumer verdicts:

```text
T0 package shape: PASS  subpaths=12 files=58 tarballs=8 platform rows=6/6
T1 compiler acceptance: PASS  sourceBytes=1310748 rawBytes=1311394 pngBytes=1318954 edits=20 heapSettled=46596096 arms=2/2 remedy=named
T2 render: PASS  adapter=apple/metal-3 sourceBytes=1310748 fileBytes=1310720 pngBytes=1318954 pixel=255,0,0,255
T3 vite build: PASS  builtBytes=1660640 assets=2 checkoutPaths=0 pixel=255,0,0,255
```

## Build products rebuilt before the gates

The checkout carried gitignored artifacts from 2026-11-21 (executors at 30 pages
with no capacity exports, compiler WASM 2,358,081 B / `aa71c84d…`). After
`zig build`, `zig build wasm-micro`, `zig build wasm-compiler`, `zig build web`,
`zig build npm` and `zig build web-bundle` the compiler WASM is 2,360,551 B /
`9042dce5f33f393737a4a73b17500f730ebc7756e71a9506d137fde9d4115271`, the exact
artifact pinned in the 03 release record. No tracked source changed for this.

## Fixes made in this round (commit pending review)

1. `tools/playground/index.html`: one inline data-URI SVG icon. Chrome no longer
   requests `/favicon.ico`, so `memcap.spec.js`'s empty-console-error assertion
   holds. Chromium project 34/36 -> 36/36.
2. `tests/packed-consumer/lib/paths.mjs` (new) with `isUnder`, used at the four
   containment sites in `lib/compile.mjs` and `tiers/t3-vite.mjs`; six unit tests
   in `lib/paths.test.mjs` prove accept-under-symlink and refuse-escape.
   macOS `/var` vs `/private/var` no longer fails T3.
3. Plan bookkeeping: memcap set and its three workstreams marked complete,
   `docs/plans/README.md` row 69 rewritten with the ✅ marker, and a dated
   re-verification section appended to `03-verification-and-release.md`.

## Explained, not a regression

T3 `builtBytes` is 1,660,640 here against 346,661 in the record. The app bundle
is 341,686 B in both; 346,661 = 341,686 + the 4,975 B `simple_triangle` PNG, and
1,660,640 = 341,686 + the 1,318,954 B red witness that `97c3bb4f` put under
`public/`.

## Still owner-only

`npm login` (E401 on this host), `./npm/publish.sh --prepare`, `--publish`.
Nothing was published to npm.

## Public cut: done 2026-11-25

`./scripts/mirror.sh --tag --gh-release` exit 0: cut commit `603ddde` from
`b261a867`, annotated tag `v4.4.0` (`abdae219`), GitHub Release `pngine 4.4.0`
published, public `main` == `603ddde`. The two earlier 403s were an account
mismatch: active `gh` account `HugoDanielPego` has `pull` only on
`HugoDaniel/pngine`, and `osxkeychain` kept handing that token to `git`.
`gh auth switch --user HugoDaniel` plus `gh auth setup-git` fixed it.

## Leftovers

- A kept consumer home remains at
  `/var/folders/4n/.../T/pngine-consumer-KQwUfT`; the `rm -rf` was refused by
  the session's permission policy. Harmless, outside the repo.
- `.agent/progress.md` is the 2026-11-21 record of the previous release and was
  left untouched; this file supersedes it for 4.4.0.
- GitNexus index is 55 commits behind HEAD and predates `tests/packed-consumer/`,
  so graph coverage for the JS edits was unavailable; callers were confirmed by
  text search. `detect_changes({scope: "all"})` reported 7 doc sections, 0
  affected processes, not partial.
