# Measuring PNGine

The evidence reports are the dated
`tests/e2e/fixtures/evidence/pngine-metrics-baseline-YYYYMMDD.json` files
(plan 01). The newest file — by the date in its name — is the current record.
Each records measurements with their provenance; it is not a promise that the
numbers reproduce byte-for-byte.

## Different bytes

- **Artifact bytes** — a compiled `.pngb`/`.png`: bytecode, data, WGSL and any
  embedded executor. What a payload costs to store or ship.
- **Runtime bytes** — a profile bundle (`viewer.mjs`, `mini.mjs`, …) as emitted
  into `npm/pngine/dist/`. What the host downloads once, before any artifact.
- **Page bytes** — a self-contained HTML page: the direct `--html` codegen or
  the offline `play` player. Each is its own artifact row (`html`, `play-html`),
  never folded into the PNGB or PNG byte counts beside it.

None of the three substitutes for another.

## Artifact surfaces

Every artifact row names one of seven distinct surfaces: `pngb` (compiled
bytecode), `pngb-minified` (minified bytecode), `png` (executor embedded),
`png-no-executor` (bytecode only), `html` (direct single-file codegen),
`play-html` (offline player page), and `flat` (pNGf/mini command buffer). Each
row's `bytes` is that file's own size; `pngbBytes`, `pngBytes` and `htmlBytes`
name the surface they measure, and every other named byte field is an explicit
`unavailable` reason. A `flat` pNGf command buffer is not PNGB; its size is in
`bytes`.

## Containers

Each committed multi-payload PNG gets a `containers` row: the container file's
own size, one `{kind, bytes}` entry per payload (stored bytes, never folded
together), and `overheadBytes` = container bytes minus the sum of those stored
payload bytes. The rows currently cover the two committed audio artifacts that
carry PNGB + SNTU; an audio `.sjon` program does not exist in the corpus yet.

## Provenance

Top-level `provenance` names the run's date, the corpus it measured (`mode`,
`root` and `documents`), and the exact command that produced the file.
Top-level `environment` names the OS and architecture, Node and Zig versions,
the resolved CLI path and its SHA-256, the `zig build` optimize mode, the
zig cache directory that build used, and whether executor artifacts were reused
(`executorsReused`). Top-level `commands` lists every argv template the
collector ran (`<example>`, `<out>` and `<artifact>` mark the substituted
paths). All of these objects are provenance: `--check` ignores them, and a v1
report without the additive ones stays valid.

## The baseline is provenance, not a golden

A dated baseline records what was measured that day. It is never compared
byte-exact against a fresh collection, and a new measurement gets a new dated
file rather than rewriting an old one. The gate reads the newest dated file
(sorted by the date embedded in the filename) and checks the report's structure
and the docs that quote it — not today's bytes. That is a recorded decision,
not a preference: a compiler or host change legitimately moves a timing and
sometimes a payload, while the old file must keep saying what it said.

## Raw and gzip

Raw bytes are the measurement; gzip is a transport estimate. The docs show both
because a compression ratio without its base is not a size. Gzip is Node's
`zlib.gzipSync` at its default level (6) over the exact bytes — the collector
and `npm/pngine/scripts/bundle.cjs`'s size line share that one definition.

## Size budgets

A runtime profile's cap is its exact final measured raw size after a deliberate
change — no rounding and no headroom. Only the implementer of that change may
move a cap, in the same reviewed change, and only a label still over its old
cap; the durable who/measurement/amount/record rule is CONTRIBUTING.md §20
("Size discipline is enforced by build-time gates — a budget is the measured
final size"). The dated before/after lives beside `SIZE_BUDGETS` in
`npm/pngine/scripts/bundle.cjs`; the collector reads that cap and never
computes or edits one.

A green cap is not feature approval. A deliberate feature that grows a
published runtime — especially the default viewer — needs the complete cost
packet, a measured structural alternative, and a recorded acceptance; the
standing rule is CONTRIBUTING.md §20's
[“Feature-cost acceptance”](../CONTRIBUTING.md#feature-cost-acceptance)
subsection. The owning plan keeps that instance's numbers and product
rationale; this document remains the measurement mechanism, not the
product-value judge.

## What the numbers are not

- **Scheduled upload bytes** — `writes` and `bytesWritten` describe command
  shapes; the report cannot currently measure operand sizes, so that field is
  `unavailable`. Whenever bytes are carried, they are bytes the schedule asks
  the host to upload, never measured GPU bandwidth. No `performance.now()`
  around submission is GPU time.
- **`*Ms`** — `coldMs` and `warmMs` are the first and second invocation of the
  **same built CLI** after deleting the output artifact: a host wall-clock
  around compile, not a clean-build measurement. It includes process start,
  compilation and I/O; it is never GPU execution time. The whole run's build
  identity is recorded once in `environment` (`buildMode`, `cliSha256`,
  `cacheDir`, `executorsReused`); a clean-build timing is a separate probe whose
  promotion trigger is any question about build-time regression, or a second
  Zig/executor configuration to compare.
- **`unavailable`** — a capability the collector could not measure, with a
  reason. It is not zero. A zero is a real measurement (a compute-only payload
  has zero draws).

## Using the collector

```bash
# Collect the full corpus into a report (a few minutes)
node scripts/report-pngine-metrics.mjs --corpus --write --out /tmp/report.json

# Compare a fresh collection with a committed report; provenance is ignored
node scripts/report-pngine-metrics.mjs --corpus --check --out <report>

# Render the marked public tables from a report
node scripts/report-pngine-metrics.mjs --docs --write --report <report>
```

`--check` compares the measurement arrays and stable summary statistics;
`commit`, `generatedAt`, `toolchain`, `environment`, `commands` and
`provenance` are provenance and never inputs to equality. That is why the
baseline is not a byte-exact golden: a compiler or host change can legitimately
move a timing, while a regenerated baseline records the new provenance without
pretending every byte reproduced.

**Mode foot-gun:** `--check` compares the collection it just made with the
report it is given. A default run measures three examples; the committed
baseline measures the whole corpus. Checking a `--corpus` report with a default
three-example collection reports nearly every summary row as different and is
not a drift signal. Pass `--corpus` when checking a `--corpus` report, and the
same `--examples` subset on both sides otherwise.
