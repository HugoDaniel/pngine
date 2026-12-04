# Task: VGPU-16 correction — step 3 was NOT blocked, and the record says it was

Repository: pngine, worktree `/home/agent/worktrees/pngine50/pngine`, branch `agent/pngine50`,
head `ea5668e7` (re-read `git log`; stop if dirty).

## The error

Plan 16's closing record and the roadmap cell say step 3 (the packed offline test) is **blocked on plan 11's
deferred tarball**. That is wrong, and the ruling that governed this plan said so explicitly:

> Corrected the packed-test dependency: the existing `tests/packed-consumer` harness already performs offline
> tarball installation. VGPU-11's remaining tarball concern is a separate WGSL library.

I verified it: `tests/packed-consumer/` exists with `lib/install.mjs` doing offline lockfile installation, `run.mjs`
with tiers, `npm run test:consumer` / `test:consumer:unit` scripts, and a README stating "Nothing resolves through
the registry". **The harness exists.** What it does not do — because the content subset only came into existence in
this plan — is assert anything about the installed content: `grep -rln "llms.txt\|content-manifest" tests/packed-consumer/`
returns nothing.

So a false "blocked" claim is standing in a closing record. Fix the claim and close the gap it was hiding.

## 1. Make the harness assert the installed content

Add a tier (or an in-process check alongside the existing ones) that, against the **installed tree only**:

- `node_modules/pngine/llms.txt` exists and its sha256 equals the manifest's;
- `node_modules/pngine/content-manifest.json` parses, and **every** file it lists exists in the installed tree with
  the listed bytes and sha256 — and no listed path is missing;
- the curated examples are present with their transitive files (this is the half that catches a wrong `files[]`);
- the excluded material is **absent**: `docs/journal.md`, `docs/plans/`, `docs/postmortems/`, `docs/publishing.md`,
  `docs/iana-flac-application-id.md`;
- `package.json.version` equals the manifest's `version` and the installed CLI's reported version.

Where the full tier run needs cross-compiled binaries and bundles this host may not have, make the content tier
runnable from a **`npm pack` tarball extracted into a temporary directory** — that is the smallest honest proof of
"the packed artifact carries what the manifest says", and it exercises `files` exactly as publishing would.

## 2. Correct the records

- Plan 16's closing section: replace the false "blocked on plan 11's packed tarball" with what is true — the harness
  existed, the content assertions did not, and they do now. If step 3 is fully satisfied by the new tier, say it is
  satisfied; if only the content half is, say which half remains and why.
- The roadmap cell and the `vgpu/README.md` status line if they repeat the claim.
- The journal: a short entry (next number) recording the correction — a plan's remainder named a blocker that the
  ruling had already disproved, and the check that closed it.

## Constraints

- Tests, the harness tier, and the documentation correction. No product source change, no caps move.
- Prove the new tier can fail: delete `llms.txt` from an extracted tarball (or corrupt one byte), watch the tier go
  red, restore.
- **All five gates**: `zig build test`, `test-standalone`, npm, `npm run test:types`, `zig build drift`; and the new
  tier run itself, pasted in the report.
- `ulimit -c 0`; `zig build ... --cache-dir /var/tmp/zigcache-pngine`; never detach.

## Gates

```
ulimit -c 0; zig build test --summary all --cache-dir /var/tmp/zigcache-pngine
ulimit -c 0; zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine
ulimit -c 0; node --test tests/npm/*.test.js
ulimit -c 0; npm run test:types
ulimit -c 0; zig build drift --cache-dir /var/tmp/zigcache-pngine
ulimit -c 0; npm run test:consumer:unit
```

## Report

`.agent/control/task-p16-t7-packed.md`: the false claim quoted with its location, what the harness already did, the
new tier's assertions, its green run and its red proof, the corrected record text, and the gate exits. Reply with
status, commits, one-line gate summary, report path. **Make all commits before you finish.**

# Report — VGPU-16 T7 packed-content correction

**Status: complete.** Start head `ea5668e7` (clean). Code commit `bebdb7b1`;
record/journal commit `1aa36452`; this report and its evidence logs follow in a
control commit. No product source changed and no capacity moved.

## The false claim, quoted with its location

Plan 16 said, under **Subset landed** (pre-edit lines 134-136):

> step 3 (packed offline test) is **blocked on plan 11's deferred
> packed-tarball slice**

and under **Remainder** (pre-edit lines 298-299):

> **Step 3 — packed offline test: not run.** It is blocked on plan 11's deferred
> packed-tarball slice; the packed docs/examples tier has not been added

The same claim stood in the plan header and both roadmap cells:
`packed offline consumer and MCP parity open` (plan 16 line 3,
`docs/plans/vgpu/README.md` status line and table row 16,
`docs/plans/README.md`'s vgpu row).

The ruling that governed the plan (`9c872dfb`) said the opposite:

> the existing `tests/packed-consumer` harness already performs offline tarball
> installation. VGPU-11's remaining tarball concern is a separate WGSL library.

## What the harness already did

`tests/packed-consumer/` existed before this task:

- `lib/install.mjs` writes a generated lockfile whose `resolved` entries are
  `file:` tarballs and runs `npm ci --offline`; it also refuses registry URLs and
  orphan packages.
- `run.mjs` already registered T0-T6, with `npm run test:consumer` and
  `npm run test:consumer:unit`.
- `README.md` already stated "Nothing resolves through the registry".

What it did not do was assert installed content: before this task,
`grep -rln "llms.txt\|content-manifest" tests/packed-consumer/` returned nothing.
The false record named a missing dependency where the real gap was a missing
assertion.

## The new tier and its assertions

- `tests/packed-consumer/lib/content.mjs` — the shared checker. It reads only
  the package tree and asserts against `content-manifest.json`:
  - `llms.txt` exists and every manifest-listed document/example file exists
    with the listed bytes and SHA-256; a missing listed path is named;
  - each curated example carries its `entry` and every transitive file in its
    `files[]`;
  - `docs/journal.md`, `docs/plans/`, `docs/postmortems/`,
    `docs/publishing.md` and `docs/iana-flac-application-id.md` are absent
    (directories rejected by existence);
  - `package.json.version`, the manifest's `version` and the installed CLI's
    reported version all agree;
  - content directories carry no file absent from the manifest, and manifest
    paths are relative POSIX paths with no traversal.
- `tests/packed-consumer/tiers/t7-content.mjs` — T7 installs the tarballs
  offline (the harness's normal `npm ci` path), reads only
  `node_modules/pngine`, runs the installed wrapper's `version`, and applies the
  shared checker. It is registered in `run.mjs` as `--tier=t7`.
- `tests/packed-consumer/content-pack.mjs` — the tarball-only runner
  (`npm run test:consumer:content`). It runs `npm pack` for `npm/pngine`,
  extracts the tarball with `tar -xzf` into a temporary directory, and applies
  the same checker to `package/`. It prints `--keep` homes for inspection and
  accepts `--tarball=<path>`, `--package-dir=<dir>` and `--cli=<path>`.
- Unit coverage: `lib/content.test.mjs` (10 tests) and
  `tiers/t7-content.test.mjs` (2 tests) fail the checker and tier by name for
  missing `llms.txt`, changed bytes, missing transitive example files, an entry
  absent from `files[]`, excluded material, unlisted content, and version
  disagreement.

## Green run

`npm run test:consumer:content -- --keep`:

```text
tarball: /home/agent/.hermes/cache/scratch/pngine-content-pack-HrxuLb/pack/pngine-4.4.0.tgz sha256=b5b27b3622807a10044273e3148e51b57c1cdff42e933be9db84586efd6f67c0
package: /home/agent/.hermes/cache/scratch/pngine-content-pack-HrxuLb/extract/package
cli: packed wrapper + staged @pngine/linux-x64
content pack: PASS docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0
```

The same tier inside the full harness
(`npm run test:consumer -- --tier=t7`, log
`task-p16-t7-tier.log`):

```text
T7 packed content: PASS  docs=13 examples=10 files=15 excluded=5
    installed tree checked against content-manifest.json: 13 docs, 10 examples / 15 example files hashed; 5 excluded paths absent; package=manifest=CLI 4.4.0
report: ok=true proven=true
```

## Red proof, then restore

From the kept extracted tarball, `llms.txt` was deleted and the checker rerun:

```text
package: /home/agent/.hermes/cache/scratch/pngine-content-pack-HrxuLb/extract/package
cli: repository CLI /home/agent/worktrees/pngine50/pngine/zig-out/bin/pngine
content pack: FAIL docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0
  doc: missing llms.txt
exit=1
```

Restoring the byte and rerunning:

```text
content pack: PASS docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0
exit=0
```

Logs: `task-p16-t7-content-green.log`, `task-p16-t7-content-red.log`,
`task-p16-t7-content-restored.log`.

## Corrected record text

- Plan 16 header is now
  `Subset landed (2026-11-29; packed content tier landed 2026-11-30); docs/examples CLI commands and MCP parity open`.
- The **Subset landed** paragraph now says the harness existed, T7 landed the
  content half on 2026-11-30, and the command half is open because the literal
  `pngine docs` / `pngine examples` group does not exist in this slice.
- The **Remainder** section now says
  `Step 3 — packed offline test: content half satisfied, command half open`,
  names the T7 assertions and the tarball runner, records the green/red
  evidence, and replaces the old plan-11 closing condition with "build the
  command group, then run every docs/examples command through the wrapper".
- `docs/plans/vgpu/README.md` status line and row 16, and
  `docs/plans/README.md`'s vgpu row, say `packed content tier ...` plus the
  still-open docs/examples command and MCP halves.
- Journal entry §498 records the ruling's correction and the check that closed
  it; the generated index is current at 483 sections (§16–§498).

## Gates (all exit 0)

| Gate | Result |
|---|---|
| `zig build test --summary all --cache-dir /var/tmp/zigcache-pngine` | `Build Summary: 181/181 steps succeeded; 2641/2641 tests passed` |
| `zig build test-standalone --summary all --cache-dir /var/tmp/zigcache-pngine` | `Build Summary: 106/106 steps succeeded; 1911/1911 tests passed` |
| `node --test tests/npm/*.test.js` | 3203 tests, 3198 pass, 0 fail, 5 skipped |
| `npm run test:types` | snapshots 11 families; 6 sidecars, 45 agreement cases, `tsc clean` |
| `zig build drift --cache-dir /var/tmp/zigcache-pngine` | `0 of 1283 file(s) would change`; journal 483 sections; `package-content: OK — 13 docs, 10 examples, 15 example files at 4.4.0` |
| `npm run test:consumer:unit` | 85 tests, 85 pass, 0 fail, 0 skipped |
| `npm run test:consumer:content` / T7 | PASS `docs=13 examples=10 example-files=15 excluded=5 cli=4.4.0`; red proof exited 1 naming `missing llms.txt` |

Logs are `task-p16-t7-gate-{test,standalone,npm,types,drift,consumer-unit}.log`.

## Changed files

- Code/tests: `package.json`, `tests/packed-consumer/run.mjs`,
  `tests/packed-consumer/content-pack.mjs`,
  `tests/packed-consumer/lib/content.mjs`,
  `tests/packed-consumer/lib/content.test.mjs`,
  `tests/packed-consumer/tiers/t7-content.mjs`,
  `tests/packed-consumer/tiers/t7-content.test.mjs`,
  `tests/packed-consumer/README.md` (commit `bebdb7b1`).
- Records: `docs/plans/vgpu/16-versioned-docs-and-agent-evals.md`,
  `docs/plans/vgpu/README.md`, `docs/plans/README.md`, `docs/journal.md`
  (commit `1aa36452`).
- This report and the evidence logs (control commit).

## Risks and honest limits

- T7 proves the **content** half of step 3 only. The plan's literal
  docs/examples command half remains open because that command group does not
  exist; the recorded closing condition says so.
- The tarball runner uses POSIX `tar` and `npm pack`, matching the harness's
  existing POSIX-only contract. It was exercised on this host only.
- Without a staged host platform package the runner falls back to
  `zig-out/bin/pngine` for the version report; the default extraction path used
  the packed wrapper plus `@pngine/linux-x64`, as shown in the green log.
- `npm ci --offline` is not syscall-level network denial; no `unshare -n` claim
  is made.
- GitNexus code intelligence was unavailable: this checkout has no `.gitnexus/`
  directory and the session catalog exposed no GitNexus query/context/impact
  tools. No graph edge is used as evidence; every claim above is from source,
  the packed tarball, the installed tree, or the gates.
- `.agent/control/progress.md` was already modified outside this task's files
  before the first commit (the controller's correction note); it was preserved
  and not committed here.
