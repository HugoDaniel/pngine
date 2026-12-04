# VGPU-12 Task 2 — the launcher: exact argv, asynchronous, binary stdout

**Status: complete.** The plugin now resolves the CLI through one explicit
contract, invokes it asynchronously with bounded output and cancellation, writes
the PNG to stdout (`-o -`) with no temporary file, and keys its cache by mtime
**and** the effective option set. No Vite integration tests (step 4) and no watch
graph (step 5) were added.

- Branch `agent/pngine50`, base `a74a3e84`.
- Task-owned code: `npm/vite-plugin-pngine/src/launcher.ts` (new),
  `src/index.ts`, `__tests__/launcher.spec.ts` (new),
  `__tests__/compile-async.spec.ts` (new), `README.md`.
- Evidence: this report, `task-p12-t2-stall.mjs`, `-stall-before.json`,
  `-stall-after.json`, `-failprobes.log`.
- Report and evidence are committed after the implementation; see Commits.

## The argv contract

The plugin renders the PNG that `?png` imports; it does **not** use the
`compile` subcommand (that writes PNGB bytecode). The render command supports
`-o -`, and that is the binary-stdout path this slice uses. The argv tail is one
function, `compileArgs`:

| Effective options | argv tail |
|---|---|
| `embed: true, minify: false` (default dev) | `<absolute input> -o -` |
| `embed: true, minify: true` (default build) | `<absolute input> -o - --minify` |
| `embed: false, minify: false` | `<absolute input> -o - --no-executor` |
| `embed: false, minify: true` | `<absolute input> -o - --minify --no-executor` |

`--no-executor` is the render flag that actually matches the documented
`compileOptions.embed` meaning (“embed executor WASM”). The old launcher pushed
`--embed` when `embed` was true; that flag is the already-default bytecode
embedding, so it never implemented the option. Omitting `--minify`/`--no-executor`
leaves the CLI defaults on the `true` side of both.

Resolution order, asserted by `__tests__/launcher.spec.ts` with exact strings:

| Path | Exact command | What the test proves |
|---|---|---|
| Explicit override | `<pngineBin> <abs input> -o - [flags]` | The configured path is used verbatim; a relative path resolves from cwd. |
| Local build | `<dir with build.zig>/zig-out/bin/pngine <abs input> -o - [flags]` | The nearest `zig-out/bin/pngine` beneath a `build.zig` is found by walking up from cwd. |
| Platform optional package | `<project>/node_modules/@pngine/<platform>-<arch>/bin/pngine <abs input> -o - [flags]` | The native binary is resolved from `package.json` (`main`/`bin`) and invoked directly, not through npx. |
| No-network fallback | `npx --no-install pngine <abs input> -o - [flags]` | The fallback can never start an implicit install; `--no-install` is part of the asserted argv. |
| Absent binary | *(no command)* | One actionable error names the override, local build, platform package, and npx; gives `npm install --save-dev pngine`; says “No network install is attempted.” |
| Invalid override | *(no command; no fallback)* | `pngineBin` that is missing/non-executable fails by name instead of silently using another binary. |

The end-to-end test runs a fake executable through the real plugin and asserts
the NUL-separated argv record, not merely that a process started. One concrete
record from that test:

```text
<tmp>/main.sjon -o - --minify --no-executor
```

## Stall: the same 5 ms timer before and after

`.agent/control/task-p12-t2-stall.mjs` is Task 1's timer shape: a 5 ms
`setInterval`, one cold plugin `load()` of a real `examples/simple_triangle.sjon`
copy through the real built CLI, then the first post-load tick charged to the
compile. It passes `pngineBin: zig-out/bin/pngine`; the pre-change plugin ignores
that option and uses its broken `npx` fallback (a fake `npx` execs the same CLI),
so both sides run the same compiler. Run after `zig build` and a plugin build.

| Run | Implementation | load ms | max timer gap | ticks during compile | load Returns Promise | temp PNG leaked |
|---|---|---:|---:|---:|---|---|
| before | synchronous `execFileSync` | 123 | **124 ms** | **0** | false | 1 |
| after | asynchronous spawn | 123 | **10 ms** | **19** | true | 0 |

The artifact is byte-identical on both sides:
`sha256 16f24b80618ee49d9cbcad3952c95445b12b371f2d49639a0d3607165535da7f`,
4,946 bytes, PNG signature `89504e470d0a1a0a`. Additional after runs: 118/9/18,
122/10/18, 124/11/19 and 151/11/23 (load ms / max gap ms / ticks during; the 151
run is process-start variance). The before run reproduces Task 1's 112–138 ms
band and its zero ticks; the after runs keep the same compile cost off the loop.

The vitest timer test is the same pattern with a deterministic 150 ms fake
compiler: it fails on the synchronous implementation (0 ticks, ~150 ms gap) and
passes only when `load()` returns a promise and the loop runs during it.

## Superseded compile: cancelled, discarded, never published

`__tests__/compile-async.spec.ts` starts a slow compile (`{minify:false}`), waits
until its child is running, then starts a fast compile of the same root
(`{minify:true}`):

- the first promise rejects with `PngineCompileSupersededError`;
- the slow child receives `SIGTERM` (the fake’s trap writes a kill marker; a
  1 s `SIGKILL` escalation is armed as a backstop);
- the second result (`FAST`) is published and cached;
- a third load with the second options returns the cached `FAST` bytes and spawns
  no process (the argv log still has exactly two records);
- even a compile that finishes before the abort is observed is discarded by the
  map-identity + `signal.aborted` guard before it can write the cache.

`handleHotUpdate` now also aborts the in-flight child for the edited absolute
path and deletes the cache entry, so an edit starts the cancellation path before
the next load arrives.

## Bounds

Stated and enforced in `src/launcher.ts`:

- **stdout: 64 MiB** (`STDOUT_LIMIT_BYTES`). Exceeding it kills the child
  (`SIGKILL`) and rejects with `PngineOutputLimitError` naming the bound. The
  test drives the same path with an injected 512-byte bound.
- **stderr: 64 KiB** (`STDERR_LIMIT_BYTES`). Only the first 64 KiB is retained;
  the rest is consumed and dropped, and the error text ends with
  `… stderr truncated at <limit> bytes …`. The test drives 4 KiB of stderr
  against an injected 1 KiB bound and asserts the retained prefix, the
  truncation flag, and the marker.

Both pipes are always consumed, so a chatty child cannot fill a pipe and hang.

## Binary stdout and the temp directory

The plugin passes `-o -`; it never constructs a temporary output path and never
reads one back. The real-CLI test points `TMPDIR`/`TMP`/`TEMP` at a fresh
directory, loads a valid document, and decodes the data URL: it starts with the
PNG signature `89504e470d0a1a0a`, and the directory is empty. It then loads a
malformed document, gets a located compile failure, and the directory is still
empty. The “before” stall run leaked
`pngine-…png` into `os.tmpdir()`; the “after” run leaked nothing.

## The option-change defect

Cache entries are `{ mtimeMs, optionsHash, data }`; a hit requires both the same
mtime and the same `optionsHash`. `compileOptionsHash` hashes the canonical
effective option pair (`embed`, `minify`), so an option change with byte-identical
inputs is a miss and recompiles; repeating the new options is a hit.

- Fake compiler test: two spawns, `PNGDATA-1` then `PNGDATA-2`, mtime byte-equal
  before/after; a third load with the second options returns `PNGDATA-2` and does
  not spawn.
- Real CLI test: `minify:false` and `minify:true` on the same
  `examples/simple_triangle.sjon` copy both produce valid PNGs with different
  bytes, with the input mtime unchanged.
- Fail probe: making the cache ignore `optionsHash` turns the option-change test
  red (`PNGDATA-3` returned where `PNGDATA-2` was expected).

The manifest's `optionsHash` covers the CLI `compile` option set
(`embedExecutor`, `minifyShaders`, `validateShaders`, `executorsDir`); the plugin
only exposes `embed`/`minify` today, so those are the complete effective set in
this slice. Content hashes, compiler-version keying, and dependency watch entries
remain step 3/5 work.

## Fail probes

Log: `.agent/control/task-p12-t2-failprobes.log`. Each probe breaks one
component, runs the focused test, restores the file (verified byte-identical),
and the next probe starts clean.

| Component broken | Probe | Result |
|---|---|---|
| Cache option component | `cached.optionsHash === optionsHash` → never true | option-change test **red** |
| Cancellation + stale guard | remove `previous?.controller.abort()` and both stale checks | superseded test **red** (first slow result is delivered) |
| stderr bound | stop recording truncation on overflow | bounded-stderr test **red** |

## Tests and gates

Plugin suite (`npm --prefix npm/vite-plugin-pngine test` / `npx vitest --run`):
**62 passed** across 5 files (2 new files, 16 focused launcher/async tests).
Plugin build (`npm --prefix npm/vite-plugin-pngine run build`): exit 0, `tsc`
strict for both ESM and CJS. An ESM smoke import of `dist/esm/index.js` also
loaded through the override launcher.

Required gates, all run fresh after the final source with `ulimit -c 0`:

| Command | Exit | Evidence |
|---|---|---|
| `node --test tests/npm/*.test.js` | **0** | 2983 tests: 2978 pass, 5 skipped, 0 fail |
| `npm run test:types` | **0** | 11 snapshot families; 6 sidecars, 45 agreement cases, tsc clean |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 106/106 steps, 1890/1890 tests |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | all drift checks, including CLI flags and npm version sync |
| `zig build --cache-dir /var/tmp/zigcache-pngine` | **0** | CLI rebuilt before the final stall spot-check |

## Risks / notes

- The launcher resolves the platform package directly instead of executing the
  npm `pngine` wrapper. That covers a normal `npm install pngine` (the optional
  platform dependency is installed) with one fewer Node process and a directly
  cancellable native child; a platform package that is present but has no
  executable is reported as a note in the final absent-binary error rather than
  silently skipped.
- “Local build” requires both an executable `zig-out/bin/pngine` and a `build.zig`
  in the same ancestor, so an unrelated `zig-out` directory is not mistaken for
  the compiler.
- The npx fallback is `--no-install`; it is asserted as exact argv and never
  tested against the network. If npx itself is absent, resolution fails with the
  install message instead of spawning anything.
- Cache correctness in this slice is still mtime + options. A content edit that
  preserves mtime, a compiler-version change, and dependency invalidation are
  step 3/5 by design; the mtime fast path is explicitly not the final content
  address.
- GitNexus graph coverage was unavailable in this session; exploration and
  verification used the source tree, tests, and measured runs.

## Commits

- Implementation, tests, launcher, and README:
  `feat(vite-plugin): launch the CLI asynchronously with exact argv (VGPU-12 2)`
- Report, timer harness/JSON, and fail probes: the commit immediately following
  on `agent/pngine50` —
  `docs(control): record VGPU-12 Task 2 launcher evidence (VGPU-12 2)`
