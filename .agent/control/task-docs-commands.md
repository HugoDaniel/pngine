# Task: the discovery command group — `pngine docs` and `pngine examples`

Repository: pngine, worktree `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`,
head `ec872b67` (re-read `git log`; stop if dirty).

## Why this exists

Plan 16 is titled "Versioned docs, **example discovery**, and agent evaluations", and it shipped the docs — but two of
its own tasks recorded the same blocker:

- step 2: "the literal `docs`/`examples` search/listing snapshots are **blocked** because those commands do not
  exist";
- step 3: "the command half remains open because the literal `pngine docs` / `pngine examples` command group does not
  exist in this slice."

So an installed package now *contains* twelve guides and ten examples that nothing can list. A consumer must know the
paths in advance. That is the gap. Build the command group.

## 1. The commands

- **`pngine docs`** — list every shipped doc: title, package path, topics, bytes. `--json` for the same as a report.
- **`pngine docs <name>`** — print one document's text to stdout (a doc name, not a path; accept a path-looking
  argument too if it is one of the listed paths, and refuse anything else by name).
- **`pngine docs --check`** — verify the installed content against `content-manifest.json`: every listed file present
  with its bytes and sha256, no listed file missing. Exit 0 green, non-zero with a named finding per problem. (This is
  the CLI half of step 3; the packed-consumer tier already proves the same thing through the wrapper — reuse the same
  logic rather than writing a second implementation, and say which you reused.)
- **`pngine examples`** — list the curated examples: id, summary, topics, entry, file count, payload bytes, pixel
  status (`reference-only` / `unverified`) and capability verdicts. `--json` likewise.
- **`pngine examples <id>`** — print one example's entry source to stdout; `--json` gives its manifest record plus its
  `files[]`.

Reference the same surfaces plan 15/16 already built; do not invent a second index.

## 2. Where it reads from, and say which

The manifest is `content-manifest.json`. Resolve it in this order and **report which one answered** (a `source` field
in `--json`, a line in text mode):

1. the installed package root (where the CLI binary lives — the `npm/pngine` wrapper's root), so a consumer reads
   **their** version's content;
2. the checkout's `npm/pngine/content-manifest.json` when running from a development tree.

A consumer must be able to tell "these are the docs for my installed version" from "these are the repo's". If neither
exists, refuse with a named diagnostic that says the package predates the content subset and what to do — never an
empty list presented as "no docs".

## 3. The refusals

Each with its own code and a message an author can act on:

- unknown doc/example name → name the closest match (Levenshtein or prefix) rather than a bare "not found";
- a manifest whose hashes do not match the installed files → `--check` fails naming file, expected and actual hash;
- a manifest that is malformed or of an unknown schema version → refuse, name the schema it found;
- an example whose listed file is missing → refuse, naming the example and the file.

## 4. Piping and terminals

Follow the repo's existing `-` convention: text reports print freely to a terminal; if any command can emit binary
(none should here), refuse it on a TTY. `pngine docs <name> | less` must work, and stdout must carry the artifact only
— diagnostics to stderr.

## 5. Tests

- snapshots for text and `--json` on: a normal list, `--check` green, `--check` red (fixture with a corrupted hash),
  an unknown name, and a missing manifest (the "predates the content subset" refusal). Pin exit codes and shapes;
  normalise absolute paths.
- a test proving the `source` field distinguishes installed-root from checkout resolution.
- a test that an example whose `files[]` names a missing file is refused naming both.
- the corpus stays at 13 docs / 10 examples; assert the counts rather than hard-coding them in the test prose.

## 6. Wiring that the gates will demand

- **`CLAUDE.md`'s CLI options tables** must gain the new commands/flags — the `check-cli-flags` drift step compares
  real flags against that file and will fail otherwise (42 flags today).
- `docs/agents.md` and `docs/typescript.md` should mention the commands if they describe discovery; re-stage the
  content after editing (`package-content.mjs`), since the manifest hashes change.
- Add the commands to `--help`.

## Constraints

- No new npm dependency. No wire/ABI change. No change to what ships, only how it is discovered.
- **All five gates** plus the consumer content tier:
  ```
  ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine
  ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine
  ulimit -c 0; node --test tests/npm/*.test.js
  ulimit -c 0; npm run test:types
  ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine
  ulimit -c 0; npm run test:consumer:content
  ```
- `ulimit -c 0`; never detach. **Make all commits before you finish.**

## Report

`.agent/control/task-docs-commands.md`: the command table with real output for each (list, show, `--check` green and
red, unknown name, missing manifest), the resolution order with the `source` proof, the wiring changes
(`CLAUDE.md` flags table, re-staged content), and the gate exits. Reply with status, commits, one-line gate summary,
report path.

---

# Execution report

Status: complete. Implementation commit **`8c424d36`**
(`feat(cli): add docs and examples discovery commands`). This report is the
second commit; the handoff reply names its id. The worktree is clean for
task-owned files. `.agent/control/progress.md` already carried the dispatcher's
note when this task started; it was preserved and not committed.

GitNexus coverage was unavailable in this runtime: `search` returned no
GitNexus tools, `list_repos` did not exist, no MCP resources were exposed, and
there is no `.gitnexus/run.cjs` in this checkout. Exploration and impact used
source, `rg` and the gate suites; no absent graph edge is treated as evidence.

## What shipped

- `src/cli/docs.zig` — `pngine docs` and `pngine examples`: manifest-backed
  list/show, source resolution (`installed` / `checkout`), named refusals,
  closest-match spelling hints, hash/byte verification for show, and the
  `docs --check` bridge.
- `src/cli.zig` — dispatch, `--help` command/example lines, module test import.
- `npm/pngine/bin/pngine.cjs` — the wrapper passes one explicit
  `--content-root <wrapper package root>` for the two discovery commands; it
  does not let the native binary search cwd/global state for an installed root.
- `npm/pngine/bin/content.mjs` — the one content checker. It is the former
  `tests/packed-consumer/lib/content.mjs` implementation, extended with the
  check CLI and malformed-manifest guards.
- `tests/packed-consumer/lib/content.mjs` — now a re-export of the shipped
  module, so the packed tier and `pngine docs --check` run the same code.
- `tests/packed-consumer/lib/packed-shape.mjs` — the T0 extension allowlist
  admits `.mjs` under `bin/` for the shipped checker (T0 still fails any
  undeclared or extension-less packed file).
- `tests/npm/docs-commands.test.js` — 13 tests: text/JSON list, show by name/path,
  green/red check, unknown name/id, missing/malformed/unknown-schema manifest,
  missing example file, installed-vs-checkout source, and a real npm-wrapper run.
- Wiring: `CLAUDE.md` Docs/Examples options tables, `scripts/check-cli-flags.mjs`
  maps both to `src/cli/docs.zig`, `docs/agents.md`, `docs/typescript.md`, the
  regenerated `docs/plans/vgpu/16-discoverability-facts.md`, and the re-staged
  `npm/pngine/{docs,examples,llms.txt,content-manifest.json}`.

## Command table (real output)

| command | exit | result |
| --- | --- | --- |
| `pngine docs` | 0 | 13 manifest rows with name, title, package path, bytes and topics; header reports `source: checkout` |
| `pngine docs --json` | 0 | `{"schema":"pngine-docs-v1","status":"ok","source":"checkout","version":"4.4.0","count":13,"docs":[...]}` |
| `pngine docs abi` | 0 | the exact bytes of `docs/abi.md` on stdout; `source: checkout` on stderr |
| `pngine docs abi --json` | 0 | `pngine-doc-v1` envelope with the manifest record and text |
| `pngine examples` | 0 | 10 curated examples with summary, entry, file count, payload bytes, pixel status and nine capability verdicts |
| `pngine examples --json` | 0 | `{"schema":"pngine-examples-v1","status":"ok","source":"checkout","version":"4.4.0","count":10,"examples":[...]}` |
| `pngine examples simple_triangle` | 0 | the exact entry source on stdout; `source: checkout` on stderr |
| `pngine examples simple_triangle --json` | 0 | `pngine-example-v1` envelope whose `example` is the full manifest record, including `files[]` |
| `pngine docs --check` | 0 | stderr `docs --check: OK — 13 docs, 10 examples, 15 files at 4.4.0 (source: checkout)`; stdout empty |
| `pngine docs --check --json` | 0 | JSON report with `status:"ok"`, `numbers {docs:13,examples:10,files:15,excluded:5}`, empty `findings` |
| corrupted installed copy, `docs --check --json` | 8 | `status:"error"`, `error.code:"content-mismatch"`, findings name `docs/abi.md` with expected/actual bytes and sha256 |
| `pngine docs sjon-refrence` | 1 | `unknown doc 'sjon-refrence'; closest match: 'sjon-reference'` (`unknown-doc`) |
| `pngine examples simpl_triangle` | 1 | `unknown example 'simpl_triangle'; closest match: 'simple_triangle'` (`unknown-example`) |
| no manifest, text | 2 | `package-content-unavailable`; says the package predates the content subset and to reinstall pngine |
| no manifest, `--json` | 2 | `{"schema":"pngine-docs-v1","status":"error","source":null,...,"error":{"code":"package-content-unavailable",...}}` |
| malformed manifest, `--check --json` | 4 | `error.code:"manifest-invalid"` and a `not valid JSON` finding |
| unknown schema, `--check --json` | 4 | `error.code:"manifest-schema-unknown"`, finding names `pngine-package-content-v2` |
| example `files[]` path removed, `examples simple --json` | 9 | `error.code:"example-file-missing"`, message names both `simple` and `examples/lib/shared.wgsl` |

### List

```text
$ pngine docs
docs 13 at 4.4.0 (source: checkout)
  sjon-reference  SJON syntax reference  docs/sjon-reference.md  200311 bytes  [reference, schema, sjon]
  architecture  PNGine architecture  docs/architecture.md  72632 bytes  [architecture, engine]
  abi  Executor WASM ABI  docs/abi.md  54786 bytes  [abi, executor, wasm]
  capabilities  Surface capabilities  docs/capabilities.md  43253 bytes  [capabilities, surfaces]
  typescript  TypeScript host declarations  docs/typescript.md  17014 bytes  [api, types, typescript]
  wgsl-packages  Plain-WGSL packages  docs/wgsl-packages.md  16100 bytes  [packages, resolver, wgsl]
  debugging  Debugging by symptom  docs/debugging.md  17825 bytes  [debugging, diagnostics, inspect]
  adaptive-quality  Adaptive quality  docs/adaptive-quality.md  11474 bytes  [adaptive, controls, quality]
  agents  Guide for coding agents  docs/agents.md  10814 bytes  [agent, examples, workflow]
  verify  Verification suites  docs/verify.md  13111 bytes  [suites, verification, verify]
  measuring  Measuring PNGine  docs/measuring.md  6947 bytes  [measuring, metrics]
  payload-kinds  Payload kinds  docs/payload-kinds.md  7122 bytes  [kinds, payloads, registry]
  llms  LLM guide  llms.txt  29967 bytes  [agent, guide, llms]
```

`--json` returns the same rows plus `schema`, `status`, `source`, `version` and
`count`; the first row is:

```json
{
  "schema": "pngine-docs-v1",
  "status": "ok",
  "source": "checkout",
  "version": "4.4.0",
  "count": 13,
  "docs": [
    {
      "name": "sjon-reference",
      "path": "docs/sjon-reference.md",
      "title": "SJON syntax reference",
      "topics": ["reference", "schema", "sjon"],
      "bytes": 200311
    }
  ]
}
```

### Show

```text
$ pngine docs abi        # stdout is the document; stderr is the source line
source: checkout
# The Executor WASM ↔ JS ABI (v1) — FROZEN

This document is the canonical specification of the interface between an
**embedded executor** ...
```

`pngine examples simple_triangle` prints the 1032-byte entry source; its stderr
is only `source: checkout`. `examples ... --json` adds the record:

```json
{
  "schema": "pngine-example-v1",
  "status": "ok",
  "source": "checkout",
  "version": "4.4.0",
  "example": { "id": "simple_triangle", "...": "full manifest record with files[]" }
}
```

### `--check` green

```text
$ pngine docs --check
docs --check: OK — 13 docs, 10 examples, 15 files at 4.4.0 (source: checkout)
[exit 0; stdout empty]
```

```json
{
  "schema": "pngine-content-check-v1",
  "status": "ok",
  "source": "checkout",
  "version": "4.4.0",
  "numbers": { "docs": 13, "examples": 10, "files": 15, "excluded": 5 },
  "findings": []
}
```

### `--check` red (corrupted installed copy)

A copy of `npm/pngine` with one line appended to `docs/abi.md`:

```json
{
  "schema": "pngine-content-check-v1",
  "status": "error",
  "source": "installed",
  "version": "4.4.0",
  "numbers": { "docs": 13, "examples": 10, "files": 15, "excluded": 5 },
  "findings": [
    "doc: bytes: docs/abi.md: manifest 54786 != actual 54796",
    "sha256: docs/abi.md: manifest d3ffd7504b3da6abdb1d6ff83c7629a6dc3ef06c7745a7608b20d8ef938077dc != actual 5de6bafda3b4115f63192980d28cbc5fa3a206dabba7051ad0204c79530c41f7"
  ],
  "error": {
    "code": "content-mismatch",
    "message": "doc: bytes: docs/abi.md: manifest 54786 != actual 54796"
  }
}
[exit 8]
```

### Unknown name

```text
$ pngine docs sjon-refrence
Error: unknown doc 'sjon-refrence'; closest match: 'sjon-reference' (code: unknown-doc)
[exit 1; stdout empty]
```

The `--json` spelling uses the `pngine-docs-v1` error envelope with
`error.code:"unknown-doc"` and the same closest-match sentence.

### Missing manifest

```text
$ pngine docs --content-root /tmp/.../missing
Error: no content-manifest.json at '/tmp/.../missing'; this package predates
the content subset — reinstall pngine (code: package-content-unavailable)
[exit 2]
```

```json
{
  "schema": "pngine-docs-v1",
  "status": "error",
  "source": null,
  "version": null,
  "error": {
    "code": "package-content-unavailable",
    "message": "no content-manifest.json at '/tmp/.../missing'; this package predates the content subset — reinstall pngine"
  }
}
[exit 2]
```

## Resolution order and the `source` proof

1. an explicit root (`--content-root`; the npm wrapper always supplies its own
   `path.resolve(__dirname, "..")`) -> `source: installed`;
2. otherwise the checkout's `npm/pngine/content-manifest.json`, found by
   walking the cwd upward -> `source: checkout`;
3. otherwise `package-content-unavailable`, never an empty list.

Measured in this checkout:

```text
$ pngine docs --json                         # cwd = repository root
{"source":"checkout","count":13}
$ pngine docs --json --content-root npm/pngine
{"source":"installed","count":13}
```

`tests/npm/docs-commands.test.js` also copies the package into a temporary
`node_modules/pngine`, links the built binary as `@pngine/linux-x64`, and runs
the real wrapper: `docs --json` and `docs --check --json` both report
`source: installed`.

## Reuse, not a second checker

The single implementation is `npm/pngine/bin/content.mjs` (imported by
`tests/packed-consumer/lib/content.mjs`, used by T7 and `content-pack.mjs`).
`pngine docs --check` runs that same module through `node`, passing the
resolved root, the source label, the built CLI version, and `--failure-exit 8`.
There is no hash comparison in `src/cli/docs.zig`; the native side only
resolves the root and propagates the checker's output/exit. The checker gained
a JSON CLI envelope (`pngine-content-check-v1`) and malformed-manifest guards so
the CLI can classify `manifest-invalid` / `manifest-schema-unknown` at exit 4.

## Wiring

- `CLAUDE.md`: added the three command forms and `### Docs Options` /
  `### Examples Options` tables. `check-cli-flags` now checks **47 documented
  flags across 8 tables** (was 42 across 6).
- `docs/agents.md`: commands, source semantics, exit codes; corrected the stale
  staged-count example from `12/9/14` to `13/10/15`.
- `docs/typescript.md`: points at `pngine docs typescript`,
  `pngine docs --check`, and `pngine examples --json`.
- Re-staged with `node npm/pngine/scripts/package-content.mjs` (exit 0):
  `13 docs and 10 examples at 4.4.0`, 15 example files; staged copies and
  `content-manifest.json` now match the edited guides.
- Regenerated `docs/plans/vgpu/16-discoverability-facts.md` with
  `node scripts/measure-discoverability-facts.mjs --regen --cli zig-out/bin/pngine`
  because `--help` now reports both commands; the gap row for CLI output
  snapshots is `exists`, and its generator/test were updated accordingly.

## Gates (fresh, after the implementation commit)

| gate | exit | evidence |
| --- | --- | --- |
| `ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | full CLI/lib test suite; `src/cli/docs.zig` tests included |
| `ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | 0 | every stand-alone module suite |
| `ulimit -c 0; node --test tests/npm/*.test.js` | 0 | 3236 tests, 3231 pass, 5 skipped, 0 fail |
| `ulimit -c 0; npm run test:types` | 0 | jsconfig clean; 6 sidecars, 45 agreement cases, tsc clean, 11 snapshots current |
| `ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine` | 0 | `package-content: OK — 13 docs, 10 examples, 15 example files at 4.4.0`; `check-cli-flags: ok (47 ...)`; discoverability facts current; `check-doc-fences: OK — 86 sjon fence(s)` |
| `ulimit -c 0; npm run test:consumer:content` | 0 | `content pack: PASS docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0` |
| `ulimit -c 0; npm run test:consumer:unit` (supporting) | 0 | 85 packed-consumer unit tests pass, including T0 shape with the shipped `bin/content.mjs` |

The consumer tarball was `pngine-4.4.0.tgz`
sha256 `6c024c4aef08072d6c031ef431685b7c4ff22df8c28c7b2babdd246d62e1bec6`.

## Risks / limits

- `docs --check` needs `node` on PATH because it runs the shipped JS checker.
  That is already true of every npm-installed run (the wrapper is Node); a
  direct native binary with no Node refuses `content-checker-unavailable`
  rather than inventing a second comparator.
- A changed byte count and a changed hash are reported as two findings
  (bytes then sha256) by the shared checker; the brief's expected/actual hash
  finding is the second one.
- No search/pagination/`pull` command was added (the brief asked for list,
  show and `--check`). `docs <name> --json` is supported as a small envelope,
  though only the text form was required.
- `docs/plans/vgpu/16-versioned-docs-and-agent-evals.md`'s headline status was
  left untouched (parent-owned plan close); the generated discoverability
  artifact records the command group and step 2 as `exists`.
