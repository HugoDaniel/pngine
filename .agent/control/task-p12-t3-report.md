# VGPU-12 Task 3 — the watch graph: every input the manifest names

**Status: complete.** The plugin no longer keys its cache by mtime. It invokes
the render command with `--manifest <temp>`, stores the manifest's compiler
version and every input `(kind, path, sha256, size)`, and rehashes those exact
files before serving a cache entry. Every manifest input is registered with the
watcher; edits invalidate the virtual module, abort the superseded compile, and
recompile the affected roots. A transitive syntax error is attributed to the
fragment file, and the watcher survives the failure.

- Branch `agent/pngine50`, base `c335b769` (clean at start).
- Implementation commit: **`36e2fbeb`** — `feat(vite-plugin): key HMR by manifest content hashes (VGPU-12 3)`.
- Evidence commit: the commit immediately following `36e2fbeb` on `agent/pngine50`.
- Report: this file. Fail probes: `task-p12-t3-failprobes.log`. Gate logs:
  `task-p12-t3-gate-{node,types,standalone,drift,zigbuild}.log`, plus
  `task-p12-t3-{plugin-build,vitest,render-manifest}.log`.

## The one interface this slice needed

The Vite plugin's compile is `pngine <root> -o -` (the *render* command — it
needs a PNG, not PNGB). Task 1 put `--manifest` on `compile`; Task 2 moved the
plugin to render. A plugin-only implementation would have to compile twice
(once for hashes, once for the PNG) or re-read files after the render, and
neither gives a manifest and artifact from one compile snapshot.

This slice therefore adds the same `--manifest <path>` to `render`. It is built
before either write and describes the final PNG: `output.sha256` is the packed
PNG's hash, and the inputs come from the compile that produced its bytecode.
`--manifest -` and `-o -` cannot both own stdout. The flag is refused on
`--html`, `--flat`, and `--audio`, whose artifact/inputs are outside the default
PNG pipeline. The plugin always passes a temporary file, removes the directory
in `finally`, and still writes the PNG to stdout.

## Cache key, not mtime

Cache entry: `{ optionsHash, compilerVersion, compilerFingerprint, inputs[], data }`.
A hit requires the same plugin options, the same compiler version, and the same
bytes for every manifest input. `compilerFingerprint` is the compiler file's
`ino/size/mtime/ctime`; it is only a reason to re-probe `--version`, not the key
itself. A `npx` launch re-probes every hit because the shim's stat does not
identify the package it runs.

| Component | Test (vitest) | Observed | Fail probe |
|---|---|---|---|
| same content, changed mtime | `same content with a changed mtime is a hit…` | hit: counter stays 1, one compile argv record, same artifact after touching every input | #1 (hash predicate forced false) → red `PNGDATA-2` vs `PNGDATA-1` |
| changed content, preserved mtime | `changed content with a preserved mtime is a miss` | miss: fragment rewritten to `0.6`, old atime/mtime restored, counter 2 | #2 (hash predicate forced true) → red `PNGDATA-1` vs `PNGDATA-2` |
| dependency replacement, same length/mtime | `a dependency replaced with same length and same mtime is a miss` | miss: 16-byte blob `0x00…` → `0x7f…`, old atime/mtime restored, counter 2 | #3 (same predicate) → red |
| compiler version change | `a compiler version change is a miss…` | compiler replaced in place (stat changes) and version `1.0.0` → `2.0.0`; inputs byte-identical; miss, counter 2 | #4 (version comparison forced true) → red |
| option change | `an option change with identical inputs misses…` | `minify:false` then `minify:true` miss; repeat hits; counter 2, two compile argv records | #5 (option comparison forced true) → red |
| root identity | manifest check: `root` and the `sjon-root` input must resolve to the requested path; the map is keyed by that absolute path | refuses a manifest describing another root | — |

The manifest's root bytes are the same `in.bytes` the compiler consumed, so the
root hash is not a second read. The output hash is the final PNG after executor
embedding (the flag is refused with `--audio`).

## Watch matrix (manifest input kind → edit → recompiled? → how noticed)

`__tests__/watch-graph.spec.ts` uses one real file of each kind in a temp tree,
a compiler that writes a manifest with the current SHA-256 of each, and a fake
Vite server. Each row edits the real file, calls `handleHotUpdate`, asserts the
virtual module id was invalidated, then loads again and sees `PNGDATA-(n+1)` and
a counter increment.

| Kind | Edit | Recompiled? | How noticed |
|---|---|---|---|
| `sjon-root` | append an edit marker | yes | manifest input + reverse root index; also the direct virtual-module path |
| `document` | append an edit marker to `base.sjon` | yes | manifest input `document` path → root index |
| `wgsl-fragment` | append an edit marker to `frag.wgsl` | yes | manifest input `wgsl-fragment` path → root index |
| `data-blob` | append bytes to `blob.bin` | yes | manifest input `data-blob` path → root index |
| `wasm` | append bytes to `cube.wasm` | yes | manifest input `wasm` path → root index |
| `package-fragment` | append a comment to `node_modules/@example/base/wgsl/base.wgsl` | yes | manifest input path + package fallback watcher (below) |

Registration is two-layered: `this.addWatchFile(input.path)` (Rollup/build and
the Vite module graph) and `server.watcher.add(input.path)` for the dev server.
Vite 7's default `server.watch.ignored` always contains `**/node_modules/**`,
and `watcher.add()` deliberately cannot un-ignore it; a direct measurement with
Vite 7.3.8 showed no `change` event after adding a node_modules file. Package
fragment paths therefore also go through `IgnoredPathWatcher` (one native
directory watcher per directory), which re-emits the event through
`server.watcher.emit("change" | "add" | "unlink", file)`. That is Vite's own
listener path, so `handleHotUpdate` and HMR run as usual. The fallback is tested
with a real `fs.watch` event in `watch-graph.spec.ts` and with an injected
directory watcher in `ignored-watch.spec.ts`.

On a dependency edit, `handleHotUpdate` aborts an in-flight compile of every
affected root, invalidates the virtual module, and returns the module plus its
importers. It does not delete the cache: the next load rehashes and hits if the
event was a touch only.

### Unrelated-file negative

`editing an unrelated file in the same directory invalidates nothing` creates
`sibling.txt` after a successful load. `handleHotUpdate` returns `undefined`,
the invalidated list stays empty, the watched set does not grow, and the next
load returns the cached bytes with the counter still 1. Fail probe #7 (fill
empty roots from every cache entry) turns it red.

## Failure and recovery (real CLI, transitive fragment)

`__tests__/failure-recovery.spec.ts` copies `examples/test_wgsl_file.sjon` and
its `lib/test_wgsl_lib.wgsl`, loads it through the real `zig-out/bin/pngine`,
then puts a missing semicolon in the transitive fragment.

- The failed load rejects; the Vite error's `id` is the **fragment** path,
  `message` contains `test_wgsl_lib.wgsl`, and `loc` carries the fragment's
  line/column. It is not attributed to the root. Fail probe #8 (attribution
  disabled) leaves `id` undefined.
- The fragment is then fixed with a valid, changed shader; `handleHotUpdate`
  invalidates the root and the next load produces a new valid PNG whose bytes
  differ from the first. The watcher still knows the fragment after the failure
  (fail probe #9 removes the retained index → the fix is not routed back).
- The compile temp directory is empty after success, failure, and recovery.

## Stale-result disposal under the graph

`a superseded compile never resurrects the older entry after two rapid edits`
starts a slow compile of root text `SLOW`, waits for its child to report
started, edits the root to `FAST`, calls `handleHotUpdate` (which aborts the
old child), and loads. The second result is `NEW`; the first rejects with
`PngineCompileSupersededError`; after waiting out the slow child's sleep, a
third load still returns `NEW` and the compile counter is 2. The stale guard is
the map-identity + `signal.aborted` check after the await, plus the in-flight
abort in `handleHotUpdate`; fail probe #10 removes both and the test goes red
with the old result resolving.

## Tests and gates

Added: 4 vitest files (cache, watch graph, ignored watcher, real-CLI recovery),
updated the two existing async/launcher fakes to speak `--manifest`, and one
Node CLI test for `render --manifest`.

| Command | Exit | Evidence |
|---|---|---|
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | 2986 tests: 2981 pass, 5 skipped, 0 fail (173.6 s) |
| `ulimit -c 0; npm run test:types` | **0** | 11 snapshot families; 6 sidecars, 45 agreement cases, tsc clean |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 106/106 steps, 1890/1890 tests |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | `check-cli-flags: ok (42 documented flags across 6 tables)`; no failed command |
| `ulimit -c 0; zig build --cache-dir /var/tmp/zigcache-pngine` | **0** | CLI rebuilt; executor budget guards pass |
| `npm --prefix npm/vite-plugin-pngine run build` | **0** | ESM + CJS `tsc` strict |
| `npx vitest run` (plugin) | **0** | 9 files, **74 tests passed** |
| `node --test tests/npm/render-manifest.test.js` | **0** | 3/3 (`render --manifest`, stdout split, html/flat refusal) |

Extra, **not one of the required gates**: `zig build test --summary all` exits 1
on **one pre-existing, unrelated failure**:
`main.test.P6: dsl_sjon.hooks carries the five values and a caller-owned builder`
reports `one-time step 'spawn' is also listed by the frame's :perform`. The file
set changed here contains no `src/main.zig` or `src/dsl_sjon/` code; the
required standalone gate is green.

## What a real Vite dev-server integration test (step 4) would add

The plugin hooks are tested against a fake server and real filesystem edits,
including a real `fs.watch` event for an ignored package fragment, but no
running Vite server + browser is started. Step 4 would add: the real
`moduleGraph` invalidation/import-chain propagation, actual HMR updates and
browser artifact/pixel observation for each kind, Vite's real watcher timing
for package fragments, and recovery through a real module graph rather than a
fake `invalidateModule` record.

## Risks / notes

- The render `--manifest` flag is the only CLI-surface addition in this slice.
  It is restricted to the default PNG path; the plugin does not request the
  other artifact modes. The plugin therefore requires a CLI that knows this
  flag; a mixed install with an older `pngine` would fail its first compile
  with `Unknown option: --manifest` (the workspace ships both together, so this
  slice has no capability-probe fallback).
- Package-fragment watching needs the `IgnoredPathWatcher` because Vite's
  default ignore cannot be undone with `watcher.add`. This uses Node's
  `fs.watch` on the containing directory; the fallback test drives a real
  event, but a full Vite server was not run.
- Compiler identity uses stat (`ino/size/mtime/ctime`) as a fast path to decide
  whether to ask `--version`. A binary rewritten with all four values preserved
  would not be noticed until restart; any normal replacement, including a
  same-size/same-mtime rewrite with a new ctime, is noticed.
- Cache entries and root/dependency indexes are process-global; watchers are
  closed with the server, but entries are not evicted on server close (plan
  step 7's cleanup tests are outside this slice).
- GitNexus graph coverage was unavailable in this session (no GitNexus MCP
  tools exposed); exploration and verification used source, tests, and measured
  runs.
