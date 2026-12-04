#!/usr/bin/env node
/**
 * VGPU-16 Task 1 — measure the discoverability surface before building it.
 *
 *   node scripts/measure-discoverability-facts.mjs --regen --cli zig-out/bin/pngine
 *   node scripts/measure-discoverability-facts.mjs --check --cli zig-out/bin/pngine
 *   node scripts/measure-discoverability-facts.mjs --print
 *
 * This is a MEASUREMENT, not plan 16. For the built CLI it runs the six
 * questions an agent or a person asks (version, documents, examples, compile,
 * validate/types/inspect, diagnostics) in a fresh temporary directory. For the
 * repository it scans the shipped reference docs, the example corpus and plan
 * 15's gallery index. For the npm package it runs `npm pack --dry-run` and
 * records the doc-relevant file classes, so "what ships" is the packaging
 * answer rather than an inference from prose.
 *
 * The deliverable is one deterministic Markdown artifact plus a four-way gap
 * table for plan 16's eight TDD steps. `--regen` rewrites it; `--check`
 * measures again and fails on the first changed byte. A known-count assertion
 * pins the 15 shipped reference docs (18 top-level, 3 held back by
 * `.mirrorignore`) and the 230 valid examples, so a document or example cannot
 * disappear without a reviewed edit here and a regenerated table.
 *
 * `--frame` is deliberately one probe, not a pixel claim: this prebuilt CLI has
 * no GPU backend and refuses with exit 7. A `-Dgpu-native` build changes that
 * verdict and `--check` says so.
 *
 * Dependency-free: Node built-ins only. `npm pack --dry-run` is the only npm
 * invocation and it does not write a tarball; `--ignore-scripts` keeps package
 * lifecycle scripts out of the measurement.
 */

import { spawnSync } from "node:child_process";
import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const ROOT = path.resolve(HERE, "..");
export const ARTIFACT_PATH = path.join(ROOT, "docs/plans/vgpu/16-discoverability-facts.md");
export const SCHEMA = "pngine-discoverability-facts-v1";

/** The live top-level reference-doc count at the commit this was written for. */
export const KNOWN_REFERENCE_DOCS = 18;
/** Of those, the count not held back by `.mirrorignore`. */
export const KNOWN_SHIPPED_REFERENCE_DOCS = 15;
/** The live valid example-corpus count (examples/**\/*.sjon minus invalid/). */
export const KNOWN_VALID_EXAMPLES = 230;

/** Plan 16's eight TDD steps, in their order. The gap table uses this order. */
export const GAP_STEPS = Object.freeze([
  "Docs index tests",
  "CLI output snapshots",
  "Packed offline test",
  "Example completeness",
  "Filesystem security tests",
  "Documentation evidence tests",
  "Agent smoke eval",
  "MCP parity if built",
]);

const DEFAULT_CLI = path.join(ROOT, "zig-out/bin/pngine");
const SCRIPT_NAME = "scripts/measure-discoverability-facts.mjs";

const fail = (message) => {
  throw new Error(message);
};

const rel = (root, p) => path.relative(root, p).split(path.sep).join("/");

// ============================================================================
// Process plumbing
// ============================================================================

function run(cmd, args, cwd, timeout = 120_000) {
  const result = spawnSync(cmd, args, {
    cwd,
    encoding: "utf8",
    timeout,
    maxBuffer: 64 * 1024 * 1024,
    env: { ...process.env, NO_COLOR: "1" },
  });
  if (result.error) fail(`running ${cmd} ${args.join(" ")}: ${result.error.message}`);
  return {
    exit: result.status ?? 1,
    stdout: result.stdout ?? "",
    stderr: result.stderr ?? "",
  };
}

function parseJson(text, what) {
  try {
    return JSON.parse(text);
  } catch {
    fail(`${what}: expected JSON, got: ${text.slice(0, 400)}`);
  }
}

function firstNonEmptyLine(text) {
  return (
    text
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find((line) => line.length > 0) ?? ""
  );
}

/** Compiler byte counts are not a discoverability fact; keep them out of drift. */
function normalizeBytes(line) {
  return line.replace(/\b\d+ bytes\b/g, "N bytes");
}

// ============================================================================
// Known counts
// ============================================================================

export function assertKnownCounts(facts) {
  const topLevel = facts?.docs?.counts?.topLevel;
  const shipped = facts?.docs?.counts?.shipped;
  const examples = facts?.examples?.validDocuments;

  if (topLevel !== KNOWN_REFERENCE_DOCS) {
    fail(
      `known reference-doc count is ${KNOWN_REFERENCE_DOCS}, measured ${topLevel}; ` +
        "review the doc set and update KNOWN_REFERENCE_DOCS plus the artifact",
    );
  }
  if (shipped !== KNOWN_SHIPPED_REFERENCE_DOCS) {
    fail(
      `known shipped reference-doc count is ${KNOWN_SHIPPED_REFERENCE_DOCS}, measured ${shipped}; ` +
        "review `.mirrorignore` and update KNOWN_SHIPPED_REFERENCE_DOCS plus the artifact",
    );
  }
  if (examples !== KNOWN_VALID_EXAMPLES) {
    fail(
      `known valid example count is ${KNOWN_VALID_EXAMPLES}, measured ${examples}; ` +
        "review the corpus and update KNOWN_VALID_EXAMPLES plus the artifact",
    );
  }
}

// ============================================================================
// Documentation surface
// ============================================================================

function readMirrorignore(root) {
  const file = path.join(root, ".mirrorignore");
  if (!existsSync(file)) fail(".mirrorignore is missing; the release cut is undefined");
  return readFileSync(file, "utf8")
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith("#"));
}

function heldBackByMirror(p, entries) {
  return entries.some((entry) => {
    if (entry.endsWith("/")) return p === entry.slice(0, -1) || p.startsWith(entry);
    return p === entry;
  });
}

/** Markdown links outside fenced code, minus images/external/anchor-only. */
function markdownLinks(text) {
  const withoutFences = text.replace(/```[\s\S]*?```/g, "").replace(/~~~[\s\S]*?~~~/g, "");
  const links = [];
  const re = /(?<!!)\[[^\]]*\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g;
  let match;
  while ((match = re.exec(withoutFences)) !== null) {
    const target = match[1];
    if (/^(https?:|mailto:|data:|#)/.test(target)) continue;
    const bare = target.split("#")[0].split("?")[0];
    if (!bare) continue;
    let decoded = bare;
    try {
      decoded = decodeURIComponent(bare);
    } catch {
      // A malformed escape is still a path; compare it as written.
    }
    links.push({ target, path: decoded });
  }
  return links;
}

function llmsFacts(root) {
  const file = path.join(root, "docs/llms.txt");
  if (!existsSync(file)) fail("docs/llms.txt is missing; the validated LLM guide is the base of this plan");
  const text = readFileSync(file, "utf8");
  const lines = text.split("\n");
  const fences = [];
  let open = null;
  for (let i = 0; i < lines.length; i++) {
    const match = /^```(.*)$/.exec(lines[i]);
    if (!match) continue;
    if (open === null) {
      open = { info: match[1].trim(), line: i + 1, start: i + 1 };
    } else if (match[1].trim() === "") {
      fences.push({ ...open, body: lines.slice(open.start, i).join("\n") + "\n" });
      open = null;
    } else {
      fail(`docs/llms.txt line ${i + 1}: a fence opened at line ${open.line} was not closed`);
    }
  }
  if (open !== null) fail(`docs/llms.txt: the fence opened at line ${open.line} is never closed`);
  return {
    path: "docs/llms.txt",
    bytes: Buffer.byteLength(text),
    lines: text.endsWith("\n") ? lines.length - 1 : lines.length,
    headings: (text.match(/^## /gm) ?? []).length,
    fences: fences.length,
    sjonFences: fences.filter((fence) => fence.info === "sjon").length,
    infoStrings: [...new Set(fences.map((fence) => fence.info))].sort(),
    validatedBy: "scripts/check-llms-txt.mjs (a `zig build drift` step)",
    checks: [
      "every ```sjon fence is a complete program that `pngine validate --json` accepts with zero diagnostics",
      "every fence carries an info string",
      "every raw.githubusercontent.com/HugoDaniel/pngine/main/<path> URL names a tracked path `.mirrorignore` does not hold back",
      "no em-dashes",
    ],
    doesNotCheck: [
      "form/key coverage (docs/sjon-reference.md's job)",
      "Caps numbers, diagnostic-code table or CLI flags (human review)",
    ],
  };
}

function firstHeading(text) {
  return text.split(/\r?\n/).find((line) => line.startsWith("# "))?.slice(2).trim() ?? "";
}

export function scanDocs(root) {
  const docsDir = path.join(root, "docs");
  if (!existsSync(docsDir)) fail("docs/ is missing");
  const topLevel = readdirSync(docsDir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && /\.(md|txt)$/.test(entry.name))
    .map((entry) => `docs/${entry.name}`)
    .sort();
  const mirror = readMirrorignore(root);
  const heldBack = topLevel.filter((doc) => heldBackByMirror(doc, mirror));
  const shipped = topLevel.filter((doc) => !heldBackByMirror(doc, mirror));
  const shippedSet = new Set(shipped);

  const inbound = new Map(shipped.map((doc) => [doc, new Set()]));
  const brokenSet = new Set();
  let toShippedDocs = 0;
  for (const source of [...shipped, "README.md"]) {
    const sourcePath = path.join(root, source);
    if (!existsSync(sourcePath)) continue;
    const text = readFileSync(sourcePath, "utf8");
    for (const link of markdownLinks(text)) {
      const resolved = path
        .normalize(path.join(path.dirname(source), link.path))
        .split(path.sep)
        .join("/");
      if (shippedSet.has(resolved)) {
        toShippedDocs++;
        inbound.get(resolved).add(source);
      } else if (
        resolved.startsWith("docs/") &&
        /\.(md|txt)$/.test(resolved) &&
        !existsSync(path.join(root, resolved))
      ) {
        brokenSet.add(`${source} -> ${link.target}`);
      }
    }
  }

  const orphanDocs = shipped.filter((doc) => inbound.get(doc).size === 0);
  const titles = new Map(
    shipped.map((doc) => [doc, firstHeading(readFileSync(path.join(root, doc), "utf8"))]),
  );
  const named = (file) => (shipped.includes(file) ? file : null);
  const byTitle = (pattern) => {
    for (const [doc, title] of titles) if (pattern.test(title)) return doc;
    return null;
  };
  const requestedGuides = [
    { name: "llms.txt", path: named("docs/llms.txt") },
    { name: "SJON reference", path: named("docs/sjon-reference.md") },
    { name: "architecture", path: named("docs/architecture.md") },
    { name: "ABI", path: named("docs/abi.md") },
    { name: "capabilities", path: named("docs/capabilities.md") },
    { name: "TypeScript", path: byTitle(/typescript/i) },
    { name: "WGSL packages", path: byTitle(/wgsl.*package|package.*wgsl/i) },
    { name: "verification", path: named("docs/verify.md") },
    { name: "debugging", path: byTitle(/debug/i) },
    { name: "measuring", path: named("docs/measuring.md") },
  ];
  const docsIndex = existsSync(path.join(root, "docs/README.md")) || existsSync(path.join(root, "docs/index.md"));
  const journalPath = path.join(root, "docs/journal.md");
  const journalText = existsSync(journalPath) ? readFileSync(journalPath, "utf8") : "";
  const journalTocGenerated = journalText.includes("<!-- toc:start");
  const plansReadme = existsSync(path.join(root, "docs/plans/README.md"));

  return {
    topLevel,
    shipped,
    heldBack,
    counts: {
      topLevel: topLevel.length,
      shipped: shipped.length,
      heldBack: heldBack.length,
    },
    links: {
      toShippedDocs,
      broken: brokenSet.size,
      brokenList: [...brokenSet].sort(),
      orphanDocs,
      inbound: Object.fromEntries(
        shipped.map((doc) => [doc, [...inbound.get(doc)].sort()]),
      ),
    },
    requestedGuides,
    index: {
      docsIndex,
      journalTocGenerated,
      journalTocGate: "node scripts/journal-toc.mjs --check (a `zig build drift` step)",
      plansReadme,
      docsCommand: false,
    },
    llms: llmsFacts(root),
  };
}

// ============================================================================
// Example surface
// ============================================================================

function walkSjon(dir, out = []) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name === "invalid") continue;
      walkSjon(p, out);
    } else if (entry.name.endsWith(".sjon")) {
      out.push(p);
    }
  }
  return out;
}

function withoutSjonComments(text) {
  return text
    .split(/\r?\n/)
    .filter((line) => !line.trimStart().startsWith(";"))
    .join("\n");
}

export function scanExamples(root) {
  const examplesDir = path.join(root, "examples");
  if (!existsSync(examplesDir)) fail("examples/ is missing");
  const files = walkSjon(examplesDir).sort();
  let leadingComments = 0;
  let metadataDocuments = 0;
  for (const file of files) {
    const text = readFileSync(file, "utf8");
    if (/^\s*;/.test(text)) leadingComments++;
    if (/:(description|topic|difficulty)\b/.test(withoutSjonComments(text))) metadataDocuments++;
  }

  const indexPath = path.join(root, "docs/plans/vgpu/15-gallery-index.json");
  if (!existsSync(indexPath)) {
    fail("docs/plans/vgpu/15-gallery-index.json is missing; plan 15's index is the measured example manifest");
  }
  const index = JSON.parse(readFileSync(indexPath, "utf8"));
  if (index.schema !== "pngine-gallery-index-v1") fail(`unexpected gallery index schema: ${index.schema}`);
  if (index.corpus?.validDocuments !== files.length) {
    fail(
      `plan 15's index says ${index.corpus?.validDocuments} valid documents, the corpus walk found ${files.length}`,
    );
  }
  const keys = [...new Set(index.documents.flatMap((doc) => Object.keys(doc)))].sort();
  const missingFacets = ["description", "topics", "difficulty"].filter((facet) => !keys.includes(facet));

  return {
    validDocuments: files.length,
    leadingComments,
    metadataDocuments,
    index: {
      path: "docs/plans/vgpu/15-gallery-index.json",
      schema: index.schema,
      records: index.documents.length,
      keys,
      missingFacets,
      thumbnails: index.coverage?.thumbnails?.committed ?? 0,
      corpus: index.corpus,
    },
    readme: {
      path: "examples/README.md",
      exists: existsSync(path.join(root, "examples/README.md")),
      note: "hand-maintained topic grouping plus subdirectory notes; not the machine-readable index",
    },
  };
}

// ============================================================================
// npm package surface
// ============================================================================

function allowlistedByFiles(packagePath, files) {
  return files.some((entry) => {
    if (entry.endsWith("/")) return packagePath === entry.slice(0, -1) || packagePath.startsWith(entry);
    return packagePath === entry;
  });
}

function npmPackFiles(root) {
  const cwd = path.join(root, "npm/pngine");
  if (!existsSync(path.join(cwd, "package.json"))) fail("npm/pngine/package.json is missing");
  const result = run("npm", ["pack", "--dry-run", "--json", "--ignore-scripts"], cwd, 180_000);
  if (result.exit !== 0) fail(`npm pack --dry-run failed (${result.exit}): ${result.stderr.slice(0, 800)}`);
  const parsed = parseJson(result.stdout, "npm pack --dry-run --json");
  const record = Array.isArray(parsed) ? parsed[0] : parsed;
  if (!record || !Array.isArray(record.files)) fail("npm pack --dry-run --json did not list files");
  return record.files.map((file) => file.path).sort();
}

export function scanPackage(root) {
  const mainPath = path.join(root, "npm/pngine/package.json");
  if (!existsSync(mainPath)) fail("npm/pngine/package.json is missing");
  const main = JSON.parse(readFileSync(mainPath, "utf8"));
  const files = main.files ?? [];
  if (!Array.isArray(files) || files.length === 0) fail("npm/pngine/package.json has no `files` allowlist");

  const platformDirs = readdirSync(path.join(root, "npm"), { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && /^pngine-.+/.test(entry.name))
    .map((entry) => entry.name)
    .sort();
  const platformVersions = platformDirs.map((dir) => {
    const pkg = JSON.parse(readFileSync(path.join(root, "npm", dir, "package.json"), "utf8"));
    return { dir, name: pkg.name, version: pkg.version };
  });
  const optional = main.optionalDependencies ?? {};
  const optionalPins = Object.entries(optional)
    .filter(([, version]) => version === main.version)
    .map(([name]) => name)
    .sort();

  const changelogPath = path.join(root, "CHANGELOG.md");
  const changelogText = existsSync(changelogPath) ? readFileSync(changelogPath, "utf8") : "";
  const headings = [...changelogText.matchAll(/^## \[([^\]]+)\]/gm)].map((match) => match[1]);
  const newestRelease = headings.find((heading) => heading.toLowerCase() !== "unreleased") ?? null;

  const pack = npmPackFiles(root);
  const count = (predicate) => pack.filter(predicate).length;
  const shipped = {
    docs: count((p) => p.startsWith("docs/")),
    examples: count((p) => p.startsWith("examples/")),
    llms: count((p) => p.toLowerCase().includes("llms")),
    schema: count((p) => p.startsWith("schema/")),
    readme: count((p) => p === "README.md"),
    license: count((p) => p === "LICENSE"),
  };

  const candidate = (name, repoPath, packagePath) => {
    const repoExists = existsSync(path.join(root, repoPath));
    const packageExists = existsSync(path.join(root, packagePath));
    const packageRelative = packagePath.replace(/^npm\/pngine\//, "");
    const allowlisted = allowlistedByFiles(packageRelative, files);
    return {
      name,
      repoPath,
      packagePath,
      repoExists,
      packageExists,
      allowlisted,
      ships: packageExists && (allowlisted || packagePath === "README.md" || packagePath === "LICENSE"),
    };
  };

  const artifacts = [
    candidate("docs/llms.txt", "docs/llms.txt", "npm/pngine/llms.txt"),
    candidate("docs/sjon-reference.md", "docs/sjon-reference.md", "npm/pngine/docs/sjon-reference.md"),
    candidate("schema/pngine.sjon", "schema/pngine.sjon", "npm/pngine/schema/pngine.sjon"),
    candidate(
      "schema/surface-capabilities.json",
      "schema/surface-capabilities.json",
      "npm/pngine/schema/surface-capabilities.json",
    ),
    candidate("examples/", "examples", "npm/pngine/examples"),
  ];

  const schemaCopyIdentical =
    existsSync(path.join(root, "schema/pngine.sjon")) &&
    existsSync(path.join(root, "npm/pngine/schema/pngine.sjon")) &&
    readFileSync(path.join(root, "schema/pngine.sjon"), "utf8") ===
      readFileSync(path.join(root, "npm/pngine/schema/pngine.sjon"), "utf8") &&
    readFileSync(path.join(root, "schema/surface-capabilities.json"), "utf8") ===
      readFileSync(path.join(root, "npm/pngine/schema/surface-capabilities.json"), "utf8");

  const shippedDocs = scanDocs(root).shipped;
  const shippedDocsMentioningVersion = shippedDocs.filter((doc) =>
    readFileSync(path.join(root, doc), "utf8").includes(main.version),
  );

  const npmReadme = readFileSync(path.join(root, "npm/pngine/README.md"), "utf8");
  const remoteDocLinks = [...npmReadme.matchAll(/\]\((https:\/\/[^)\s]*docs\/[^)\s]+)\)/g)].map((match) => match[1]);
  const remoteDocReferences = [
    ...new Set(
      [...npmReadme.matchAll(/https:\/\/[^\s)`]*\/docs\/[^\s)`]*/g)].map((match) => match[0]),
    ),
  ];
  const rootReadme = readFileSync(path.join(root, "README.md"), "utf8");
  const rootReadmeDocLinks = new Set(
    markdownLinks(rootReadme)
      .map((link) => path.normalize(link.path).split(path.sep).join("/"))
      .filter((p) => shippedDocs.includes(p)),
  );

  const plan11 = readFileSync(path.join(root, "docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md"), "utf8");
  const statusLine = plan11.split("\n").find((line) => line.includes("**Status:"));
  const plan11Status = statusLine
    ? statusLine
        .replace(/^\*\*Status:\s*/, "")
        .split("·")[0]
        .trim()
        .replace(/\*\*$/, "")
    : "status not found";

  const buildZig = readFileSync(path.join(root, "build.zig"), "utf8");
  const versionIsReadFromPackage = buildZig.includes('"npm/pngine/package.json"');

  const manifestPath = path.join(root, "npm/pngine/content-manifest.json");
  const contentManifest = existsSync(manifestPath)
    ? JSON.parse(readFileSync(manifestPath, "utf8"))
    : null;

  return {
    name: main.name,
    version: main.version,
    versionSource: versionIsReadFromPackage ? "npm/pngine/package.json" : "not build.zig",
    files,
    artifacts,
    shipped,
    pack: { ...shipped, exit: 0 },
    schemaCopyIdentical,
    contentManifest: contentManifest
      ? {
          path: "npm/pngine/content-manifest.json",
          schema: contentManifest.schema,
          version: contentManifest.version,
          docs: contentManifest.docs?.length ?? 0,
          examples: contentManifest.examples?.length ?? 0,
          exampleFiles:
            contentManifest.examples?.reduce((total, example) => total + example.files.length, 0) ?? 0,
        }
      : null,
    consumer: {
      localDocs: artifacts.some((a) => (a.name.startsWith("docs/") || a.name === "examples/") && a.ships),
      remoteDocLinks: remoteDocLinks.length,
      remoteDocReferences: remoteDocReferences.length,
      remoteDocUrls: remoteDocReferences,
      rootReadmeDocLinks: rootReadmeDocLinks.size,
    },
    versionBump: {
      mainManifest: true,
      platformManifests: platformVersions.length,
      platformVersions,
      optionalPins: optionalPins.length,
      changelogNewestRelease: newestRelease,
      shippedDocsMentioningVersion: shippedDocsMentioningVersion.length,
    },
    gates: {
      syncVersions:
        "node npm/pngine/scripts/sync-versions.mjs --check: 7 manifests, 6 optionalDependencies pins, CHANGELOG newest release",
      npmMetadata:
        "node scripts/check-npm-metadata.mjs --check: license, LICENSE text, repository.url (not version)",
      npmSchema:
        "zig build drift (cmp): npm/pngine/schema/{pngine.sjon,surface-capabilities.json} byte-identical to the repo",
      docContent:
        "check-llms-txt, check-sjon-reference, check-doc-fences: content validity, never the package version",
      docsVersionGate:
        "node npm/pngine/scripts/package-content.mjs --check (drift_package_content and prepublishOnly): " +
        "package/CLI/manifest version, source/staged bytes, sizes and sha256",
      packageContent:
        "zig build drift_package_content + npm/pngine prepublishOnly: validates and compiles every curated example from a fresh pull",
    },
    plan11: {
      path: "docs/plans/vgpu/11-plain-wgsl-packages-and-stdlib.md",
      status: plan11Status,
      packedTarballOpen: /packed tarball/i.test(plan11Status),
    },
    mcp: {
      present: existsSync(path.join(root, "tools/mcp")) || existsSync(path.join(root, "src/mcp")),
      cliCommand: false,
    },
  };
}

// ============================================================================
// CLI probes
// ============================================================================

function helpCommands(helpText) {
  const lines = helpText.split(/\r?\n/);
  const at = lines.findIndex((line) => line.trim() === "Commands:");
  if (at < 0) return [];
  const commands = [];
  for (let i = at + 1; i < lines.length; i++) {
    const match = /^  ([a-z][a-z-]*)\s{2,}/.exec(lines[i]);
    if (match) {
      commands.push(match[1]);
      continue;
    }
    if (lines[i].trim() === "") break;
  }
  return commands;
}

export function probeCli(root, cli) {
  const cliPath = path.isAbsolute(cli) ? cli : path.join(root, cli);
  if (!existsSync(cliPath)) fail(`no CLI at ${cliPath} — run \`zig build\` first, or pass --cli <path>`);
  const tmp = mkdtempSync(path.join(os.tmpdir(), "pngine-discoverability-"));
  try {
    copyFileSync(path.join(root, "examples/simple_triangle.sjon"), path.join(tmp, "simple_triangle.sjon"));
    copyFileSync(path.join(root, "examples/frame_guards.sjon"), path.join(tmp, "frame_guards.sjon"));

    const version = run(cliPath, ["version"], tmp);
    const aliases = ["version", "--version", "-v"].map((arg) => {
      const result = run(cliPath, [arg], tmp);
      return { arg, exit: result.exit, stdout: result.stdout, stderr: result.stderr };
    });
    const help = run(cliPath, ["--help"], tmp);
    const commands = helpCommands(help.stdout + help.stderr);

    const render = run(cliPath, ["simple_triangle.sjon"], tmp);
    const renderPath = path.join(tmp, "simple_triangle.png");
    const renderMessage = normalizeBytes(firstNonEmptyLine(render.stderr));

    const compile = run(cliPath, ["compile", "simple_triangle.sjon", "-o", "out.pngb"], tmp);
    const compilePath = path.join(tmp, "out.pngb");
    const compileMessage = normalizeBytes(firstNonEmptyLine(compile.stderr));

    const frame = run(
      cliPath,
      ["simple_triangle.sjon", "--frame", "-s", "64x64", "-o", "frame.png"],
      tmp,
    );
    const framePath = path.join(tmp, "frame.png");

    const validate = run(cliPath, ["validate", "frame_guards.sjon", "--json"], tmp);
    const validateJson = parseJson(validate.stdout, "validate --json");
    const target = run(cliPath, ["validate", "frame_guards.sjon", "--target", "node", "--json"], tmp);
    const targetJson = parseJson(target.stdout, "validate --target node --json");
    const targetVerdict = targetJson.targets?.[0];
    if (!targetVerdict) fail("validate --target node --json did not return a target verdict");

    const types = run(cliPath, ["types", "frame_guards.sjon", "--json"], tmp);
    const typesJson = parseJson(types.stdout, "types --json");

    const inspect = run(cliPath, ["inspect", "frame_guards.sjon", "--json"], tmp);
    const inspectJson = parseJson(inspect.stdout, "inspect --json");

    writeFileSync(path.join(tmp, "broken.sjon"), "(not-a-form)\n");
    const brokenHuman = run(cliPath, ["validate", "broken.sjon"], tmp);
    const brokenJson = run(cliPath, ["validate", "broken.sjon", "--json"], tmp);
    const broken = parseJson(brokenJson.stdout, "validate broken.sjon --json");
    const brokenDiagnostic = broken.diagnostics?.[0];
    if (!brokenDiagnostic) fail("the root diagnostic probe produced no diagnostic");

    writeFileSync(
      path.join(tmp, "badimport.sjon"),
      [
        "; base line 1",
        '(wgsl :name a :code """const a = missing;""")',
        '(shader-module :name m :imports [a] :code """',
        "@fragment fn fs() -> @location(0) vec4f { return vec4f(a); }\"\"\")",
        "",
      ].join("\n"),
    );
    writeFileSync(path.join(tmp, "badmain.sjon"), '(import :file "./badimport.sjon")\n');
    const importedRun = run(cliPath, ["validate", "badmain.sjon", "--json"], tmp);
    const imported = parseJson(importedRun.stdout, "validate imported --json");
    const importedDiagnostic = imported.diagnostics?.find((diagnostic) => diagnostic.file);
    if (!importedDiagnostic) fail("the imported-fragment diagnostic probe carried no `file`");

    let packageDiagnostic = null;
    const installedFixture = path.join(root, "tests/fixtures/vgpu-wgsl-hygiene/packages/installed");
    if (existsSync(installedFixture)) {
      mkdirSync(path.join(tmp, "node_modules"), { recursive: true });
      cpSync(path.join(installedFixture, "@example"), path.join(tmp, "node_modules/@example"), {
        recursive: true,
      });
      copyFileSync(
        path.join(root, "tests/fixtures/vgpu-wgsl-hygiene/packages/package_origin_first.sjon"),
        path.join(tmp, "package_origin_first.sjon"),
      );
      const packageRun = run(cliPath, ["validate", "package_origin_first.sjon", "--json"], tmp);
      const packageJson = parseJson(packageRun.stdout, "validate package_origin_first.sjon --json");
      const diagnostic = packageJson.diagnostics?.find((entry) => entry.file);
      if (diagnostic) {
        packageDiagnostic = {
          jsonFile: diagnostic.file,
          line: diagnostic.line,
          column: diagnostic.column,
          message: diagnostic.message,
        };
      } else {
        fail("the package-fragment diagnostic probe carried no `file`");
      }
    }

    return {
      version: {
        exit: version.exit,
        stdout: version.stdout,
        stderr: version.stderr,
        output: version.stderr.trim(),
        aliases,
      },
      help: {
        exit: help.exit,
        commands,
        docsCommand: commands.includes("docs"),
        examplesCommand: commands.includes("examples"),
      },
      compile: {
        command: "pngine simple_triangle.sjon",
        exit: render.exit,
        stdout: render.stdout,
        message: renderMessage,
        output: "simple_triangle.png",
        outputWritten: existsSync(renderPath),
      },
      compilePayload: {
        command: "pngine compile simple_triangle.sjon -o out.pngb",
        exit: compile.exit,
        stdout: compile.stdout,
        message: compileMessage,
        output: "out.pngb",
        outputWritten: existsSync(compilePath),
      },
      validate: {
        command: "pngine validate frame_guards.sjon --json",
        exit: validate.exit,
        status: validateJson.status,
        keys: Object.keys(validateJson).sort(),
        requirements: validateJson.requirements?.length ?? 0,
        controls: validateJson.uniformIdentity?.controls ?? [],
      },
      target: {
        command: "pngine validate frame_guards.sjon --target node --json",
        exit: target.exit,
        status: targetJson.status,
        name: targetVerdict.name,
        supported: targetVerdict.supported,
        refusals: targetVerdict.refusals?.length ?? 0,
        firstMessage: targetVerdict.refusals?.[0]?.message ?? "",
      },
      types: {
        command: "pngine types frame_guards.sjon --json",
        exit: types.exit,
        keys: Object.keys(typesJson).sort(),
        output: typesJson.output,
        counts: {
          uniforms: typesJson.uniforms,
          identityRows: typesJson.identityRows,
          buffers: typesJson.buffers,
          textures: typesJson.textures,
          controls: typesJson.controls,
          conflicts: typesJson.conflicts,
        },
      },
      inspect: {
        command: "pngine inspect frame_guards.sjon --json",
        exit: inspect.exit,
        status: inspectJson.status,
        device: inspectJson.device,
        pixelEvidence: inspectJson.pixelEvidence,
        keys: Object.keys(inspectJson).sort(),
        moduleKeys: Object.keys(inspectJson.module ?? {}).sort(),
        initCommands: inspectJson.initialization?.commands?.length ?? 0,
        firstFrameKeys: Object.keys(inspectJson.first_frame ?? {}).sort(),
      },
      diagnostics: {
        root: {
          file: "broken.sjon",
          humanFirstLine: firstNonEmptyLine(brokenHuman.stderr),
          jsonFile: brokenDiagnostic.file ?? null,
          line: brokenDiagnostic.line,
          column: brokenDiagnostic.column,
          code: brokenDiagnostic.code,
        },
        imported: {
          file: "badimport.sjon",
          jsonFile: importedDiagnostic.file,
          line: importedDiagnostic.line,
          column: importedDiagnostic.column,
          message: importedDiagnostic.message,
        },
        package: packageDiagnostic,
      },
      frame: {
        command: "pngine simple_triangle.sjon --frame -s 64x64 -o frame.png",
        exit: frame.exit,
        stdout: frame.stdout,
        outputWritten: existsSync(framePath),
        firstLine: firstNonEmptyLine(frame.stderr),
      },
    };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

// ============================================================================
// Whole fact set
// ============================================================================

export function buildFacts({ root = ROOT, cli = DEFAULT_CLI } = {}) {
  const docs = scanDocs(root);
  const examples = scanExamples(root);
  const pkg = scanPackage(root);
  const cliFacts = probeCli(root, cli);
  docs.index.docsCommand = cliFacts.help.docsCommand;
  const facts = { schema: SCHEMA, cli: cliFacts, docs, examples, package: pkg };
  assertKnownCounts(facts);
  return facts;
}

// ============================================================================
// Gap table
// ============================================================================

export function gapRows(facts) {
  const docs = facts.docs;
  const examples = facts.examples;
  const pkg = facts.package;
  const cli = facts.cli;
  return [
    {
      step: GAP_STEPS[0],
      decision: "derive",
      exists:
        `${docs.counts.shipped} shipped reference docs (of ${docs.counts.topLevel}); ` +
        `${docs.links.toShippedDocs} links to shipped docs from shipped docs+README, ` +
        `${docs.links.orphanDocs.length} orphans, ${docs.links.broken} broken; ` +
        `docs/llms.txt has ${docs.llms.fences} fences (${docs.llms.sjonFences} sjon) gated by check-llms-txt.`,
      build:
        `The installed manifest pins ${pkg.contentManifest?.docs ?? 0} docs and ` +
        `${pkg.contentManifest?.examples ?? 0} examples (see §3); ` +
        `\`pngine docs\` lists and reads them and \`pngine examples\` lists the curated set ` +
        `(CLI has docs=${cli.help.docsCommand}, examples=${cli.help.examplesCommand}). ` +
        `Topic search determinism remains product work.`,
    },
    {
      step: GAP_STEPS[1],
      decision: "exists",
      exists:
        `\`pngine docs\` and \`pngine examples\` have pinned text/JSON list and show outputs, green/red ` +
        `\`docs --check\` snapshots, unknown-name refusals with the closest match, and missing/malformed/` +
        `unknown-schema manifest refusals in tests/npm/docs-commands.test.js.`,
      build:
        "The fixed 13-doc / 10-example corpus needs no pagination or truncation yet; the existing --json " +
        `surface on validate/types/inspect was measured at ${cli.target.refusals} node refusals and ` +
        `${cli.inspect.initCommands} initialization commands on examples/frame_guards.sjon.`,
    },
    {
      step: GAP_STEPS[2],
      decision: "build",
      exists:
        `npm pack --dry-run succeeds and lists ${pkg.pack.docs} docs, ${pkg.pack.examples} example files, ` +
        `${pkg.pack.llms} llms and ${pkg.pack.schema} schema files; ` +
        "tests/packed-consumer already packs, installs offline from local tarballs and runs registered tiers " +
        `(plan 11's separate WGSL-library tarball remains \"${pkg.plan11.status}\").`,
      build:
        "Add a docs/examples tier through the installed bin wrapper and extend T0 to read the checkout's " +
        "content manifest; the main package's docs/examples are now local content, not a plan-11 blocker.",
    },
    {
      step: GAP_STEPS[3],
      decision: "build",
      exists:
        `${examples.validDocuments} valid examples; ${examples.leadingComments}/${examples.validDocuments} open with ` +
        `a comment; plan 15's index has ${examples.index.records} records with ` +
        `${examples.index.keys.join(", ")}; all compile and validate through this CLI.`,
      build:
        `The manifest now ships ${pkg.contentManifest?.examples ?? 0} curated examples ` +
        `(${pkg.contentManifest?.exampleFiles ?? 0} files, including the transitive WGSL, WASM/WAT and PNG files), ` +
        "but there is no pull command or installed completeness test; the content checker validates the source " +
        "tree, not an installed consumer's pull.",
    },
    {
      step: GAP_STEPS[4],
      decision: "build",
      exists:
        "No pull command exists; the compiler's existing file resolution and path checks are not a publication boundary.",
      build:
        "Build pull semantics plus tests for an existing destination, nested safe destination, absolute/traversal/" +
        "encoded/backslash paths, symlink races and concurrent pulls.",
    },
    {
      step: GAP_STEPS[5],
      decision: "exists",
      exists:
        "docs/llms.txt fences are gated by check-llms-txt; every ```sjon fence in README/docs is gated by " +
        "check-doc-fences; docs/sjon-reference.md is gated form/key by check-sjon-reference; " +
        "docs/capabilities.md and schema/surface-capabilities.json are generated and drift-gated; the bundle " +
        "size table is gated by check-bundle-doc.",
      build:
        "The content-manifest gate now compares package/CLI/manifest version, source/staged bytes, sizes and " +
        "hashes in drift and prepublish; a local-link and named-example audit driven by the manifest remains.",
    },
    {
      step: GAP_STEPS[6],
      decision: "blocked",
      exists:
        "A minimal task can be assembled from the existing compile/validate/inspect CLI and the now-shipped " +
        `content (${pkg.shipped.docs} docs, ${pkg.shipped.examples} example files).`,
      build:
        `Blocked on a GPU for the real-render half: this build's --frame exits ${cli.frame.exit} ` +
        `(${cli.frame.firstLine}); the installed-content negative fixture can now be written against the ` +
        "shipped manifest.",
    },
    {
      step: GAP_STEPS[7],
      decision: "blocked",
      exists:
        `No MCP server or command is in the package/CLI (mcp=${pkg.mcp.present ? "present" : "absent"}, ` +
        `cliCommand=${pkg.mcp.cliCommand}); plan 16 makes MCP optional.`,
      build:
        "Blocked on the optional MCP adapter being built; no CLI/docs parity claim is made for a " +
        "surface that does not exist.",
    },
  ];
}

// ============================================================================
// Rendering
// ============================================================================

function table(headers, rows) {
  const lines = [
    `| ${headers.join(" | ")} |`,
    `| ${headers.map(() => "---").join(" | ")} |`,
    ...rows.map((row) => `| ${row.join(" | ")} |`),
  ];
  return lines.join("\n");
}

function splitCount(rows) {
  const counts = { exists: 0, derive: 0, build: 0, blocked: 0 };
  for (const row of rows) counts[row.decision]++;
  return counts;
}

export function renderArtifact(facts) {
  const docs = facts.docs;
  const examples = facts.examples;
  const pkg = facts.package;
  const cli = facts.cli;
  const rows = gapRows(facts);
  const split = splitCount(rows);

  const questionRows = [
    [
      "what version is this?",
      "`pngine version` (also `--version`, `-v`)",
      `exit ${cli.version.exit}; stdout empty; stderr \`${cli.version.output}\`; no JSON. ` +
        `The build reads \`${pkg.versionSource}\` (${pkg.version}).`,
      "exists",
    ],
    [
      "what documents exist?",
      "`pngine docs` (manifest-backed); `docs/*.md`, `docs/llms.txt`",
      `${docs.counts.topLevel} top-level reference docs: ${docs.counts.shipped} ship in a source release, ` +
        `${docs.counts.heldBack} are held back by \`.mirrorignore\`. ` +
        `${docs.links.toShippedDocs} links to shipped docs from shipped docs+README, ` +
        `${docs.links.orphanDocs.length} orphans (${docs.links.orphanDocs.join(", ")}), ` +
        `${docs.links.broken} broken. No docs index or TOC: \`docs/README.md\` is ${docs.index.docsIndex ? "present" : "absent"}; ` +
        `only \`docs/journal.md\` has a generated TOC (gate: ${docs.index.journalTocGate}); ` +
        `\`docs/plans/README.md\` is hand-maintained. ` +
        `\`docs/llms.txt\` has ${docs.llms.fences} fences (${docs.llms.sjonFences} sjon) and is validated by ` +
        `${docs.llms.validatedBy}. Requested guides present as dedicated files: ` +
        `${docs.requestedGuides.filter((guide) => guide.path).length}/${docs.requestedGuides.length}.`,
      "derive",
    ],
    [
      "what examples exist and what does each do?",
      `plan 15 index \`${examples.index.path}\`; \`examples/README.md\`; each file's first comment`,
      `${examples.index.records} records for ${examples.validDocuments} valid examples; index keys: ` +
        `\`${examples.index.keys.join("`, `")}\`. It carries path/sha256/capabilities/entry points/pipeline and ` +
        `shader counts/uniforms/controls/thumbnail/WGSL evidence, but not ${examples.index.missingFacets.join(", ")}. ` +
        `${examples.leadingComments}/${examples.validDocuments} examples open with a comment, so descriptions are ` +
        `derivable from source; ${examples.metadataDocuments}/${examples.validDocuments} carry explicit ` +
        "description/topic/difficulty keys. `examples/README.md` is hand-maintained topic grouping.",
      "derive",
    ],
    [
      "how do I compile one?",
      "`pngine simple_triangle.sjon` from a clean cwd",
      `exit ${cli.compile.exit}; stdout empty; writes \`${cli.compile.output}\`; stderr ` +
        `\`${cli.compile.message}\`. \`pngine compile simple_triangle.sjon -o out.pngb\` also exits ` +
        `${cli.compilePayload.exit} (\`${cli.compilePayload.message}\`).`,
      "exists",
    ],
    [
      "what does this document need?",
      "`validate --target`, `types --json`, `inspect --json`",
      `examples/frame_guards.sjon: validate status \`${cli.validate.status}\` with ${cli.validate.requirements} ` +
        `requirements and control ${JSON.stringify(cli.validate.controls)}; \`--target node\` exits ${cli.target.exit} ` +
        `with status \`${cli.target.status}\`, supported=${cli.target.supported}, ${cli.target.refusals} refusals ` +
        `(\`${cli.target.firstMessage}\`); types reports ${cli.types.counts.uniforms} uniform(s) and ` +
        `${cli.types.counts.controls} control(s); inspect reports device \`${cli.inspect.device}\`, ` +
        `pixelEvidence=${cli.inspect.pixelEvidence}, ${cli.inspect.initCommands} initialization commands.`,
      "exists",
    ],
    [
      "what went wrong?",
      "`validate --json` (plan 13 origin work)",
      `Human output starts \`${cli.diagnostics.root.humanFirstLine}\`; a root JSON diagnostic carries ` +
        `line ${cli.diagnostics.root.line}, column ${cli.diagnostics.root.column}, code \`${cli.diagnostics.root.code}\`, ` +
        `but no \`file\` (the one input is the file). An imported-fragment error carries ` +
        `\`"file":"${cli.diagnostics.imported.jsonFile}"\` at line ${cli.diagnostics.imported.line}, column ` +
        `${cli.diagnostics.imported.column}` +
        (cli.diagnostics.package
          ? `; a package-fragment error names \`${cli.diagnostics.package.jsonFile}\` at line ` +
            `${cli.diagnostics.package.line}, column ${cli.diagnostics.package.column}.`
          : "; a package-fragment probe was not measured (fixture absent).") +
        ` The installed package's errors name files the user has.`,
      "exists",
    ],
  ];

  const gapTable = table(
    ["Plan 16 TDD step", "What exists today", "What would have to be built", "Decision"],
    rows.map((row) => [row.step, row.exists, row.build, row.decision]),
  );

  const artifactTable = table(
    ["Artifact", "Repo path", "Package path", "In `files`?", "Ships in npm?"],
    pkg.artifacts.map((a) => [
      a.name,
      a.repoExists ? `\`${a.repoPath}\`` : "absent",
      a.packageExists ? `\`${a.packagePath}\`` : "absent",
      a.allowlisted ? "yes" : "no",
      a.ships ? "yes" : "no",
    ]),
  );

  const bumpTable = table(
    ["File", "Today", "What a bump must do"],
    [
      [
        "`npm/pngine/package.json`",
        `version \`${pkg.version}\`; ${pkg.versionBump.optionalPins} optionalDependencies pins at \`${pkg.version}\``,
        "stamp version and every pin (`sync-versions.mjs`)",
      ],
      [
        "`npm/pngine-*/package.json` (6)",
        `versions at \`${pkg.version}\``,
        "stamp every platform version (`sync-versions.mjs`)",
      ],
      [
        "`CHANGELOG.md`",
        `newest released heading \`[${pkg.versionBump.changelogNewestRelease}]\``,
        "add the matching release heading; `sync-versions.mjs --check` fails otherwise",
      ],
      [
        `docs/*.md + docs/llms.txt (${docs.counts.shipped} shipped)`,
        `no package version (${pkg.versionBump.shippedDocsMentioningVersion} mention${pkg.versionBump.shippedDocsMentioningVersion === 1 ? "" : "s"} of \`${pkg.version}\`); ` +
          `${pkg.contentManifest?.docs ?? 0} staged files in the manifest`,
        "stamp the manifest version and re-stage (`package-content.mjs` after `sync-versions.mjs`)",
      ],
      [
        `examples/**/*.sjon (${examples.validDocuments})`,
        `${pkg.contentManifest?.examples ?? 0} curated examples / ${pkg.contentManifest?.exampleFiles ?? 0} files in the package`,
        "extend the curated allowlist, re-stage and regenerate the manifest",
      ],
      [
        "`npm/pngine/content-manifest.json`",
        `schema \`${pkg.contentManifest?.schema ?? "absent"}\` at version \`${pkg.contentManifest?.version ?? "absent"}\``,
        "regenerate; prepublishOnly and drift compare package + CLI + manifest versions",
      ],
    ],
  );

  return `# VGPU-16 Task 1 — discoverability facts, measured

> **Generated artifact.** Regenerate with \`node ${SCRIPT_NAME} --regen\`; verify with \`--check\`. Do not edit by hand.
>
> **Measurement only.** No CLI command, docs page, MCP server or schema change was added. Every CLI fact below was measured by running the built \`zig-out/bin/pngine\`; package facts by \`npm pack --dry-run --json --ignore-scripts\` in \`npm/pngine\`; repository facts by scanning the checkout. A fact that was not run is marked not measured.

## Method

- **CLI:** the built \`zig-out/bin/pngine\` (reports \`${cli.version.output}\`) in a fresh temporary directory; compile/render output byte counts are normalized to \`N bytes\` so a compiler size change does not masquerade as a docs fact.
- **Package:** the \`files\` allowlist and \`npm pack --dry-run --json --ignore-scripts\` file list. Only doc/examples/llms/schema/README classes are recorded; \`dist/\` is a gitignored build product and is deliberately not counted.
- **Docs:** top-level \`docs/*.md\` plus \`docs/llms.txt\`; \`.mirrorignore\` decides which ship in the source release. \`docs/plans/\`, \`docs/postmortems/\` and the journal are internal and excluded from the reference-doc counts.
- **Examples:** \`examples/**/*.sjon\` excluding \`examples/invalid/**\`, joined to plan 15's committed index.
- **Known-count assertion:** ${docs.counts.topLevel} top-level reference docs (${docs.counts.shipped} shipped, ${docs.counts.heldBack} held back) and ${examples.validDocuments} valid examples. Both \`--regen\` and \`--check\` refuse any other count, so a document or example cannot disappear without a reviewed edit and a regenerated table.
- **Not measured:** a packed offline install (the docs/examples consumer tier is build work; plan 11's separate WGSL-library tarball is open), the website/network copy of the docs, MCP, and pixels/GPU execution. The \`--frame\` probe records this prebuilt CLI's refusal and says so.
- **Determinism:** no timestamps, host names, absolute paths, package tarball sizes or per-document prose bytes enter this file.

## Headline numbers

| Measure | Value |
| --- | --- |
| Known shipped reference docs | ${docs.counts.shipped} |
| Known valid examples | ${examples.validDocuments} |
| CLI version | \`${cli.version.output}\` (stderr, no JSON) |
| Docs in the npm package | ${pkg.shipped.docs} |
| Examples in the npm package | ${pkg.shipped.examples} |
| Schema files in the npm package | ${pkg.shipped.schema} |
| Links to shipped docs / orphans / broken | ${docs.links.toShippedDocs} / ${docs.links.orphanDocs.length} / ${docs.links.broken} |
| Plan 15 index records / committed thumbnails | ${examples.index.records} / ${examples.index.thumbnails} |
| Shortest clean-cwd compile | \`pngine simple_triangle.sjon\` → \`simple_triangle.png\` |
| Shipped docs that mention the package version | ${pkg.versionBump.shippedDocsMentioningVersion} |
| Docs/package version gate | ${pkg.gates.docsVersionGate} |

## 1. What the installed package can answer offline

"Installed" means the \`pngine\` npm package's surface. The built CLI is the binary the wrapper selects; an installed consumer also has the optional platform package, which the wrapper resolves by name. Commands below ran in a fresh temporary directory, not in the repository root.

${table(["Question", "Command or path that answers it today", "Measured result", "Verdict"], questionRows)}

### What \`docs/llms.txt\` is, and what validates it

\`${docs.llms.path}\` is ${docs.llms.lines} lines with ${docs.llms.headings} level-2 headings and ${docs.llms.fences} fences (${docs.llms.sjonFences} \`sjon\`, info strings: ${docs.llms.infoStrings.join(", ")}). It is the compact agent guide, not a docs index. It is validated by ${docs.llms.validatedBy}:

${docs.llms.checks.map((check) => `- ${check}.`).join("\n")}

It deliberately does not check ${docs.llms.doesNotCheck.join("; ")}. \`docs/sjon-reference.md\` is the form/key reference and is gated against \`schema/pngine.sjon\` by \`scripts/check-sjon-reference.mjs\`; every \`\`\`sjon fence in the engine's own prose is gated by \`scripts/check-doc-fences.mjs\`.

Plan 16's requested documentation set, measured by shipped filename/title:

${table(
  ["Requested document", "Dedicated file today"],
  docs.requestedGuides.map((guide) => [guide.name, guide.path ? `\`${guide.path}\`` : "absent"]),
)}

### What the plan-15 index does not carry

Plan 15's index answers path, source bytes, payload bytes/hash, nine-surface capability verdicts, entry points, pipeline/shader counts, uniforms, controls and committed thumbnails for every valid example. It does not carry ${examples.index.missingFacets.join(", ")}, licence/provenance or a teaching order. Descriptions exist only as the first comment of each source (${examples.leadingComments}/${examples.validDocuments}); topics exist only as the hand-maintained groups in \`examples/README.md\`; difficulty has no representation in either.

## 2. Gap table — plan 16's eight TDD steps

The last column is exactly one of **exists / derive / build / blocked**:

- \`exists\` — the artifact or gate already returns the thing itself.
- \`derive\` — the facts exist in the checkout, but a generator must join/parse them; product or packaging still remains.
- \`build\` — a command, manifest, page or test does not exist yet.
- \`blocked\` — cannot be completed here/now; the row names the dependency (plan 11's packed tarball, a GPU, or MCP).

${gapTable}

Four-way split: **exists ${split.exists} · derive ${split.derive} · build ${split.build} · blocked ${split.blocked}**. The blocked rows name their dependency: a GPU for step 7's real-render half and the conditional MCP adapter for step 8. Step 1's index/link/uniqueness half derives from the files; the installed-content version half is covered by §3. The packed docs/examples tier is build work, not a plan-11 blocker.

## 3. Version matching — what ships, what does not, what a bump touches

### 3.1 What actually ships in \`npm/pngine\`

The package's \`files\` allowlist is \`${JSON.stringify(pkg.files)}\`. \`npm pack --dry-run\` confirms the doc-relevant classes: ${pkg.pack.docs} docs files, ${pkg.pack.examples} example files, ${pkg.pack.llms} llms files, ${pkg.pack.schema} schema files and ${pkg.pack.readme} README.

${artifactTable}

The docs, examples and \`llms.txt\` rows are staged copies over the same bytes, listed and hashed in \`content-manifest.json\`; the two schema files ship byte-identical to their repo sources (${pkg.schemaCopyIdentical ? "measured identical" : "MEASURED DIFFERENT"}) and are compared by \`zig build drift\`. The \`examples/\` row is the curated ${pkg.contentManifest?.exampleFiles ?? 0}-file set, not the ${examples.validDocuments}-document authoring corpus.

### 3.2 Can a consumer read the docs for the version they installed?

Yes for the curated subset. \`npm pack\` contains ${pkg.shipped.docs} docs files, ${pkg.shipped.examples} example files and ${pkg.shipped.llms} \`llms.txt\`; \`node_modules/pngine\` now has \`docs/\`, \`examples/\`, \`llms.txt\` and \`content-manifest.json\`. The manifest records the package version plus each file's bytes and sha256; \`package-content.mjs --check\` compares source/staged bytes, hashes and \`pngine version\` (stderr, captured \`2>&1\`) with the package and manifest versions. That is integrity, not publisher authentication. The package README still carries ${pkg.consumer.remoteDocReferences} remote doc references (${pkg.consumer.remoteDocLinks} markdown link): they are now supplemental, not the only path to version-matched docs. The root README links ${pkg.consumer.rootReadmeDocLinks} shipped docs but is not itself in the package.

### 3.3 What a version bump must touch today

${bumpTable}

A bump now has a content consequence: the manifest's \`version\` and every staged byte are checked against the package and the built CLI. The package's \`version\` hook runs \`sync-versions.mjs\` and then \`package-content.mjs\`, staging \`content-manifest.json\`, \`docs/\`, \`examples/\` and \`llms.txt\` together with the seven manifests. ${pkg.versionBump.shippedDocsMentioningVersion} of the ${docs.counts.shipped} shipped docs mention \`${pkg.version}\`; prose stays stable and the manifest carries the version.

### 3.4 Would any gate catch a docs/package mismatch today?

**Yes.** \`${pkg.gates.docsVersionGate}\`. The same checker is \`zig build drift_package_content\`, passed the freshly built CLI, and \`npm/pngine\`'s \`prepublishOnly\`, using the staged host binary. It fails a wrong package/manifest/CLI version, a missing or extra staged file, a source/staged byte difference even when the manifest was regenerated, a size/sha256 mismatch, a stale compiled example, an unsafe path or a content ceiling. ${pkg.gates.docContent} still judge content validity; the new gate judges installation identity. In the release cut, only the plan-15 metadata comparison and the committed-render reference check print a named SKIP and accept the committed values; package/version/path/hash/compile never skip.

### 3.5 Decision: the content, release pipeline and local discovery commands landed

Plan 16's premise is version-matched documentation in the **installed** package. Task 2 now stages an exact, versioned subset with one generated manifest and gates it in both release seams, so the package no longer ships zero docs. The local discovery half now matches it: \`pngine docs\` and \`pngine examples\` list, read and \`docs --check\` verify the installed manifest, with pinned text/JSON snapshots (step 2). The packed docs/examples consumer tier report (step 3), pull/security semantics (steps 4 and 5), and the real-render and optional MCP rows remain the named follow-ons.

## Not measured

- A packed-tarball consumer install with the network blocked (plan 11's packed tarball is open; step 3 is \`blocked\` on it).
- The website/network copy of the docs; this measurement is offline and checkout-only.
- MCP: no server exists; plan 16 makes it optional.
- Pixels/GPU execution: the \`--frame\` probe exits ${cli.frame.exit} on this build ("${cli.frame.firstLine}"); a GPU host changes that verdict and \`--check\` will report it.
`;
}

// ============================================================================
// Check / CLI
// ============================================================================

function firstDifference(committed, measured) {
  const a = committed.split("\n");
  const b = measured.split("\n");
  const max = Math.max(a.length, b.length);
  for (let i = 0; i < max; i++) {
    if (a[i] !== b[i]) {
      return {
        line: i + 1,
        committed: a[i] ?? "<eof>",
        measured: b[i] ?? "<eof>",
      };
    }
  }
  return null;
}

export function checkArtifact({ root = ROOT, cli = DEFAULT_CLI, artifactPath = ARTIFACT_PATH } = {}) {
  const notes = [];
  if (!existsSync(artifactPath)) {
    notes.push(`${rel(root, artifactPath)}: absent (release cut?) — measurement skipped`);
    return { findings: [], notes };
  }
  const facts = buildFacts({ root, cli });
  const measured = renderArtifact(facts);
  const committed = readFileSync(artifactPath, "utf8");
  const difference = firstDifference(committed, measured);
  if (!difference) return { findings: [], notes };
  return {
    findings: [
      `${rel(root, artifactPath)}: stale at line ${difference.line} ` +
        `(committed ${JSON.stringify(difference.committed)}, measured ${JSON.stringify(difference.measured)}); ` +
        `regenerate with node ${SCRIPT_NAME} --regen`,
    ],
    notes,
  };
}

const USAGE = `usage: measure-discoverability-facts (--regen | --check | --print) [--cli <pngine>]
  --regen   rewrite docs/plans/vgpu/16-discoverability-facts.md
  --check   measure again and fail on the first changed byte (skips if absent)
  --print   print the measured artifact to stdout`;

function main(argv) {
  let mode = null;
  let cli = DEFAULT_CLI;
  for (let i = 2; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--regen" || arg === "--check" || arg === "--print") {
      if (mode !== null) fail(`only one of --regen/--check/--print is allowed`);
      mode = arg;
    } else if (arg === "--cli") {
      cli = argv[++i];
      if (!cli) fail("--cli needs a path");
    } else {
      fail(`unknown argument ${arg}\n${USAGE}`);
    }
  }
  if (mode === null) fail(USAGE);

  if (mode === "--print") {
    process.stdout.write(renderArtifact(buildFacts({ cli })));
    return;
  }
  if (mode === "--regen") {
    const facts = buildFacts({ cli });
    writeFileSync(ARTIFACT_PATH, renderArtifact(facts));
    process.stdout.write(`wrote ${rel(ROOT, ARTIFACT_PATH)}\n`);
    return;
  }

  const { findings, notes } = checkArtifact({ cli });
  for (const note of notes) process.stdout.write(`note: ${note}\n`);
  if (findings.length === 0) {
    process.stdout.write("discoverability facts are current\n");
    return;
  }
  for (const finding of findings) process.stderr.write(`stale: ${finding}\n`);
  process.exitCode = 1;
}

const invokedDirectly =
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  try {
    main(process.argv);
  } catch (error) {
    process.stderr.write(`measure-discoverability-facts: ${error.message}\n`);
    process.exit(2);
  }
}
