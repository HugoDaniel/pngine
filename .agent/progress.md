# 4.5.0 release preparation (2026-12-04, macOS arm64)

Scope agreed with Hugo: prepare + `./npm/publish.sh --prepare` dry run, stop
before registry publish/tag/mirror. Changelog: curated notes for the VGPU arc.
Version: **4.5.0** (minor, not 5.0.0), so "pngine 5" is the arc name, not the
semver major.

Steps:
1. CHANGELOG `## [4.5.0] - 2026-12-04` section; `npm/pngine` version 4.5.0.
2. `sync-versions.mjs` stamps six platform packages + pins.
3. Build host CLI at 4.5.0, then `package-content.mjs` stages docs/examples and
   rewrites `content-manifest.json`.
4. `./npm/publish.sh --prepare` runs gates, cross-builds, stages binaries and
   npm dry-runs all seven packages.
5. Commit as `release(pngine): 4.5.0`; no push, tag or publish.

# Host-Gated Verification — final state (2026-11-21, macOS arm64)

## Green gates

- `zig build -Dgpu-native`: 37/37, static-link guard OK.
- `zig build test-render --summary all`: 9/9 steps, 46/46 render, 57/57 total.
- `zig build gen-render-snapshots` / `gen-goldens` / `check-sugar-ledger --check`: no drift.
- `npm test`: 1772 node (4 skipped, 0 fail) + 43/43 Playwright on system Chrome.

## Commits (12, none pushed)

2747dfcf native v27 compile · 91e21863 test-render fixes · c8d227f2 mip PNGs+coverage ·
ed2beee1 executor install dep · ea6ae07b bundle realpath · d9f4a2ec BrkAllocator guard ·
beceb9d7 macOS system Chrome · 8268b08b port 5180 + play spec scope · 68607185 texture-host
harness · 1e266e06 texture-write navigation · 1761afae mip snapshot pixel evidence ·
e1faec7d docs close-out.

## Mip-chain evidence (the answer to "why black")

Cause: `examples/mip_chain*.sjon` wrote only offscreen mip textures, never the canvas; level 0 was
never filled (the e2e harness uploads it via the host API). Canvas readback = transparent black,
so both gates compared black to black.

Fix: `examples/mip_chain_view.sjon` (sugar) + `mip_chain_view_hand.sjon` (core twin) upload
level-0 checkers, run POT 64 and NPOT 100 chains, present eight level cells. New structural test
decodes the committed PNGs (no GPU): RED on the transparent pair, GREEN now with exact probes.
PNGs: opaque, 3 distinct colours, A at level-0 centres, exact mean at levels 1-3, B at corners.
Geometry: cells are 64x128 (POT 1:1 horizontal, 2:1 vertical nearest); addendum prose corrected.

## Open (unchanged by this session)

`npm run parity`; sampled-colour BC claim; canvas-resize mip pixels; two ReleaseFast
characterizations; Android/Vulkan items (Galaxy A13 available).

## Untracked/untouched

`.agent/`, `docs/plans/README.md` (modified) and `docs/plans/sjon-1.8-adoption.md` (new) are
someone else's in-flight work; left exactly as found.
