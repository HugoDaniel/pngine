# VGPU-12 Task 1 — cache characterisation and the compile manifest

**Status: complete.** Part 1 characterised the Vite plugin's cache with
reproductions and measurements; Part 2 landed `pngine compile --manifest` and
its cache-correctness unit/e2e tests. No launcher rewrite (step 2), no Vite
integration (step 4), and no compile cache beyond the manifest predicate.

- Branch `agent/pngine50`, base `70bf9a0a`.
- Task-owned artifacts: `src/cli/manifest.zig`, `tests/npm/manifest.test.js`,
  `build.zig`'s `test-manifest` lane, the read-seam hashes in
  `src/dsl_sjon/file_resolver.zig`, and this report's characterisation script
  and JSON.
- Reports are committed with the task; see the commit list at the end.

## Part 1 — what the plugin's cache does today

The reproduction is committed as
`.agent/control/task-p12-t1-characterize.mjs`; its measured output is
`.agent/control/task-p12-t1-characterize.json`. Run it from the repo root after
`zig build`:

```bash
node .agent/control/task-p12-t1-characterize.mjs
```

The plugin's own launcher never reaches a real `pngine` in this checkout:
`findPngineBin` asks for `bin/pngine` while the npm package publishes
`bin/pngine.cjs`, and the ESM build's bare `require.resolve` throws, so every
compile takes the `npx` fallback. To characterise the **cache** rather than
re-prove the broken launcher, the harness puts a fake `npx` first on `PATH`
which logs its argv and `exec`s `zig-out/bin/pngine`. Every row below is a real
plugin `load()` call through that harness; `npx` invocations count compiler
calls (0 = plugin cache hit), and the SHA-256 is over the returned data-URL
bytes. All timings are host wall clock, not GPU time.

### Defect table

| # | What happens today | Reproduction | File:line | What a correct implementation must do |
|---|---|---|---|---|
| 1 | Cache key is `(resolve(filePath), stat.mtimeMs)` only. | Warm load twice: second load makes **0** CLI calls and returns the **same** SHA-256 (`609ee71a…`); cold load made 1 call. | `npm/vite-plugin-pngine/src/index.ts:100-109` | Key by compiler version, every output-affecting option, root identity, and the sha256 of every input the compile read. |
| 2 | A WGSL fragment edit is invisible when the root's mtime is unchanged. | Edit `frag.wgsl`; root mtime is byte-identical before/after (`rootMtimeUnchanged=true`); warm load returns the **cold** SHA-256 with **0** CLI calls, while a fresh process returns a different SHA. | same cache-key lines; compiler reads the fragment through `src/dsl_sjon/Emitter.zig:5098-5120` and `src/dsl_sjon/file_resolver.zig:125-236` | Register/invalidate the fragment by content and recompile the root. |
| 3 | An imported document (`(import :file …)`) edit is invisible. | Edit `base.sjon`; warm output unchanged (0 calls); fresh process changes SHA. | same; import read at `src/dsl_sjon/document_import.zig:460-517` | Include imported documents as inputs (`kind: document`). |
| 4 | An image/blob (`(data :file …)`) edit is invisible. | Edit `blob.bin` (16 zero bytes → 16 `0x7f`); warm output unchanged (0 calls); fresh process changes SHA. | same; data read at `src/dsl_sjon/Emitter.zig:5098` | Include data blobs as inputs (`kind: data-blob`). |
| 5 | A WASM data source edit is invisible. | Replace `cube.wasm` with `mvp.wasm`; warm plugin still serves the old successful data URL, while a fresh compile refuses (the `cube` export is gone). | same | Include wasm inputs by content; a change that breaks the compile must invalidate. |
| 6 | A package fragment (plan 11) edit is invisible. | Edit `node_modules/@example/base/wgsl/base.wgsl`; warm output unchanged (0 calls); fresh process changes SHA. | same; package reads at `src/dsl_sjon/packages.zig:1537-1587`, 1656-1729 | Include package manifests, package fragments, and `package.json` identity reads (`kind: package-fragment`). |
| 7 | An option change with identical inputs is a hit. | Load once with `{embed:false,minify:false}`, then with `{embed:false,minify:true}`; the second returns the first's SHA (`47800db1…` in the first run, `609ee71a…` in the rerun) with **0** calls; a fresh process with `minify:true` produces `ec616791…`. | `npm/vite-plugin-pngine/src/index.ts:102-121`; `isDev` minify at `index.ts:288` | Put the option set (embed/minify/validate/executor dir) in the cache key. |
| 8 | The hot-update path recognises only source roots. | `handleHotUpdate` on `frag.wgsl` returns `undefined`, looks up 0 modules and invalidates 0; on `main.sjon` it looks up 1, invalidates 1 and returns its importers. | `npm/vite-plugin-pngine/src/index.ts:298-311` (`isPngineSource` at 96-98) | Register every dependency with Vite's watch API and invalidate the virtual module + importers for each. |
| 9 | `.pngine` is accepted by the plugin and refused by the CLI. | `isPngineSource("shader.pngine")` is `true`; `pngine compile legacy.pngine` exits 4: "has no recognized extension". | `npm/vite-plugin-pngine/src/index.ts:96-98` vs `src/cli/compile.zig:339-343` | One source-extension table shared by resolver, watcher and CLI. |
| 10 | Compilation is synchronous and stalls the dev loop. | A cold plugin load takes **112-138 ms** steady-state (first load after `zig build`: **828 ms**) and delays a 5 ms timer by **112 ms**, with **0** timer ticks during it. | `npm/vite-plugin-pngine/src/index.ts:117` (`execFileSync`) | One asynchronous `execFile`, bounded output, and cancellation/stale-result disposal. |
| 11 | It leaks a temporary PNG per cold compile instead of using binary stdout. | One cold compile left `pngine-1795922737725-ohrqpgctj9i.png` in the OS temp dir; the plugin never unlinks `tmpOut`. | `npm/vite-plugin-pngine/src/index.ts:111-120` | Run `pngine -o -`, capture bounded binary stdout, write no temp file. (The CLI already supports it: `src/cli/stdio.zig:325-333`.) |
| 12 | The fallback launcher has no complete command contract. | `require.resolve("pngine/package.json")` throws `MODULE_NOT_FOUND` in this checkout; the npm package's bin is `bin/pngine.cjs`, not `bin/pngine`; `npx --no-install <abs>.sjon -o …` exits 126 treating the `.sjon` as the command. | `npm/vite-plugin-pngine/src/index.ts:124-135`; `npm/pngine/package.json`'s `bin` | Resolve the installed binary/platform package/override once and pass the exact argv; never an implicit network-installing fallback. |
| 13 | The CLI has no dependency evidence on `compile`. | `compile` only asks for `CompileInfo` for `--target`; `validate --json` already lists dependencies but a build caller has no structured compile report. | `src/cli/compile.zig:139-143`; existing report at `src/cli/validate.zig:709-770` | Emit a manifest from the same compile snapshot (`--manifest`, landed in Part 2). |

Cache observations (all with `rootMtimeUnchanged=true`):

```json
"cacheHit": {"coldSha":"609ee71a…","warmSha":"609ee71a…","coldMs":138,"warmMs":0,"npxCold":1,"npxWarm":0},
"dependencies": [
 {"kind":"wgsl-fragment","warmSameAsCold":true,"npxCallsDuringWarmEdit":0,"freshSeesEdit":true},
 {"kind":"document","warmSameAsCold":true,"npxCallsDuringWarmEdit":0,"freshSeesEdit":true},
 {"kind":"data-blob","warmSameAsCold":true,"npxCallsDuringWarmEdit":0,"freshSeesEdit":true},
 {"kind":"package-fragment","warmSameAsCold":true,"npxCallsDuringWarmEdit":0,"freshSeesEdit":true},
 {"kind":"wasm","warmSameAsCold":true,"npxCallsDuringWarmEdit":0,"freshSeesEdit":true}
]
```

### Compile timings (host wall clock, not GPU)

| Path | Measurement |
|---|---|
| CLI `compile` of the all-six-kinds fixture, 5 runs | 106, 107, 111, 114, 116 ms → median **111 ms** |
| Plugin cold load (first after `zig build`) | **828 ms** (includes first process start / page-in) |
| Plugin cold load, steady state | **112-138 ms** |
| Plugin warm load (cache hit) | **0 ms**, 0 CLI invocations |
| Event-loop stall during one cold plugin load | **112 ms** max timer gap, **0** timer ticks while `execFileSync` ran |

The compiler cost the synchronous call pays is the CLI's own compile time
(~111 ms for a document with an imported document, WGSL fragment, package
fragment, blob and WASM data source). The plugin's warm path avoids the cost by
being wrong: it also avoids seeing every dependency edit.

## Part 2 — `compile --manifest`

### CLI

`pngine compile <input> [-o <artifact>] --manifest <path>` (also documented in
`CLAUDE.md`'s Compile Options table and checked by `check-cli-flags`).
`--manifest -` writes the JSON to stdout; it is refused together with `-o -`.
The artifact and the manifest are each replaced with `std.Io.Dir.createFileAtomic`
+ rename, so a reader sees the old file or the new one. The artifact is written
first; a failed artifact write leaves the previous manifest byte-identical and
writes no new artifact.

The manifest is built from `Compiler.CompileInfo.dependencies`, whose entries
are now recorded at the read seam with the SHA-256 of the bytes actually handed
over (`src/dsl_sjon/file_resolver.zig:88-236`; read sites:
`Emitter.zig:5098-5120`, `document_import.zig:460-517`,
`packages.zig:1468-1729`, `Compiler.zig:742-820` for the embedded executor).
Nothing re-reads a file to hash it after the compile.

### Schema (version 1)

```json
{
  "version": 1,
  "compilerVersion": "4.4.0",
  "root": "/abs/project/main.sjon",
  "options": {
    "embedExecutor": false,
    "minifyShaders": false,
    "validateShaders": true,
    "executorsDir": null
  },
  "optionsHash": "<sha256 hex>",
  "inputs": [
    {
      "kind": "sjon-root",
      "path": "/abs/project/main.sjon",
      "displayPath": "main.sjon",
      "sha256": "<sha256 hex>",
      "size": 609
    },
    {
      "kind": "wgsl-fragment",
      "path": "/abs/project/frag.wgsl",
      "displayPath": "frag.wgsl",
      "sha256": "<sha256 hex>",
      "size": 39
    }
  ],
  "output": {
    "path": "/abs/project/main.pngb",
    "sha256": "<sha256 hex>",
    "size": 1794
  }
}
```

- **Paths** are absolute and exact per file; no directory-level approximation.
  The root may be `null` (`displayPath: "<stdin>"`) because a stream has no path
  to watch. `output.path` is `null` when the artifact went to stdout.
- **Kinds** are `sjon-root`, `wgsl-fragment`, `document`, `data-blob`, `wasm`,
  `package-fragment`. Any file read out of an installed package (its
  `pngine.package.json`, its npm `package.json` when present, and its declared
  WGSL sources) is `package-fragment`; a non-package `.wasm` data read is
  `wasm`, everything else under `data` is `data-blob`.
- **Hash** is SHA-256 of the bytes the compile read. `size` is that same read's
  length.
- **Options hash** is SHA-256 over a canonical line-oriented form of
  `embedExecutor`, `minifyShaders`, `validateShaders`, `executorsDir`.
- **`sameCompile(previous, next)`** is the cache predicate: compiler version,
  options hash, root identity, and every `(kind, path, sha256, size)` must
  match. It never looks at mtimes or at the output path.

A previous manifest is read before either write. If any input path in it is no
longer present, the compile is refused with the path in the message and the
previous manifest/artifact are left alone. A dependency that vanishes between
its read and manifest publication is the same refusal.

Not included, by boundary: the plan's `missing` list is not written because a
compile with a missing input fails and publishes no manifest; browser/virtual
manifests are step 4; executor selection/launcher resolution is step 2.

### Tests

Zig unit tests (`zig build test-manifest`, `src/cli/manifest.zig`) cover:
absolute paths, kinds, read-byte hashes/sizes, options hash, stdin root,
vanished current input, JSON round-trip, malformed version/hash/kind/relative
path, output hash/size, `vanishedInput`, and atomic replacement (a hook reads
the destination mid-write and sees the old bytes; a missing parent is an error
and leaves nothing).

Node e2e (`tests/npm/manifest.test.js`) covers: all six kinds through the real
CLI, every input hash against the file's bytes, stdin, mtime-only change →
byte-identical manifest, same-mtime content change → different fragment and
output hashes, `--minify` → different options hash/output, previous-input
refusal naming the file, output-write failure leaving the previous manifest
untouched, and `--manifest -`.

### Cache-correctness matrix

| Case | Expected | Test | Observed |
|---|---|---|---|
| Same content, changed mtime | hit | Zig cache test + node “changed mtime is byte-identical” | manifest bytes identical; output hash unchanged |
| Changed content, preserved mtime | miss | node e2e (0.5 → 0.6, `utimesSync` restores the old time) + Zig dependency-hash case | fragment sha and output sha differ |
| Option change, identical inputs | miss | Zig + node `--minify` | `optionsHash` and output sha differ |
| Compiler version change | miss | Zig `sameCompile` case | predicate false |
| Dependency replacement | miss | Zig same-length replacement + node content edit | input sha differs, predicate false |
| Previous input vanished | refusal, names file | node e2e | exit 1, `base.sjon` in stderr, manifest byte-identical |
| Output write failure | no new manifest/artifact | node e2e + Zig atomic missing-parent | exit 2, previous manifest identical, no artifact |

### Fail-probes

Log: `.agent/control/task-p12-t1-failprobes.log`. Each probe breaks one
component, runs the focused test, and is restored before the next.

| Component broken | Probe | Result |
|---|---|---|
| Content hash | `file_resolver.sha256` returns zeros | `node --test tests/npm/manifest.test.js` **red**: 2 failed (hash assertions + content-change case) |
| Options | remove the `options_hash` comparison | Zig `cache correctness` **red** at the option case |
| Compiler version | remove the `compiler_version` comparison | Zig `cache correctness` **red** at the version case |
| Dependency content | remove the input `sha256` comparison (same-length fixture) | Zig `cache correctness` **red** at the changed-content case |
| Atomicity | write the destination directly instead of temp+rename | Zig `writeFileAtomic` **red**: hook saw the new partial file, not the old one |
| Previous-input invalidation | `vanishedInput` skips every input | `node --test tests/npm/manifest.test.js` **red** at the vanished-input case |

## Gates (fresh, after the final tree)

| Command | Exit | Evidence |
|---|---|---|
| `ulimit -c 0; node --test tests/npm/*.test.js` | **0** | 2983 tests: 2978 pass, 0 fail, 5 skipped |
| `ulimit -c 0; npm run test:types` | **0** | 11 snapshot families match; 6 sidecars, 45 agreement cases, tsc clean |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | **0** | 106/106 steps, 1890/1890 tests (includes `test-manifest` 9/9) |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | **0** | all drift checks, including `check-cli-flags` (41 flags, 6 tables) |

`zig build drift` initially reported stale line-number records after the new
lines in `file_resolver.zig`/`Compiler.zig`. They were regenerated with
`node scripts/measure-wgsl-packages.mjs --write --cli zig-out/bin/pngine` and
`node scripts/measure-compile-inference.mjs --write`; after that the gate is
clean. Those diffs are line-number/record-only.

Extra targeted runs: `zig build test-manifest` 9/9; `node --test
tests/npm/wgsl-packages.test.js` 8/8; `node scripts/check-cli-flags.mjs
--check` ok.

## Risks / notes

- Paths are lexical absolute (`cwd` + the resolver's normalised relative path),
  not `realpath` symlink resolution. The content resolver refuses symlinked
  components below the document directory, so this cannot name a different file
  from the one read; a watcher should use the manifest path verbatim rather than
  canonicalise it independently.
- `package.json` (npm identity agreement) is now also listed as a
  `package-fragment` input when present. This is an additive change to
  `validate --json`'s existing dependency list; the package tests remain green.
- The manifest records the executor WASM as an input only when `--embed-executor`
  actually reads it from disk; an embedded fallback is covered by the compiler
  version instead (it is a build product of the same source tree).
- `--manifest` and `-o` naming the same file is not specially refused; it would
  write the artifact and then replace it with the manifest. Use distinct paths
  (as the tests do). This is a follow-up guard if the flag is adopted widely.

## Commits

- `98189dca` — `feat(cli): emit a compile manifest from the read seam (VGPU-12 1)`
  (compiler read-seam hashes, `src/cli/manifest.zig`, `--manifest`, unit + e2e
  tests, CLAUDE.md table, regenerated drift records).
- The commit immediately following on `agent/pngine50` —
  `docs(control): record VGPU-12 Task 1 cache measurements (VGPU-12 1)`
  (`task-p12-t1-report.md`, the characterisation harness/JSON, and the
  fail-probe log).
