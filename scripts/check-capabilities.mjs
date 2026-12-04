#!/usr/bin/env node
/**
 * The capability inventory gate (VGPU-02 item 1).
 *
 * Reads the real sources and the generated projections, and fails when
 * anything is unclassified, ambiguous, or out of sync:
 *
 *   - every `(form :name X` in `schema/pngine.sjon` is in exactly one row's
 *     `forms`, or in exactly one `AUTHORING_ONLY` entry;
 *   - every member of `OpCode` in `src/types/opcodes.zig` is in exactly one
 *     row's `opcodes`, or named by exactly one `NOT_EMITTED` entry;
 *   - every plugin in `src/types/plugins.zig` is named by some row;
 *   - requirement ids are unique, well formed and sorted;
 *   - every `documentationAnchor` names a heading in `docs/capabilities.md`;
 *   - every `unsupported`/`unknown` cell has a non-empty reason and every
 *     `supported` cell has `""`;
 *   - `schema/surface-capabilities.json` equals the Zig table — same ids,
 *     same cells — because the JSON is a projection, never a second source;
 *   - a schema or opcode file that parses to nothing is a failure: a gate over
 *     nothing must not read green.
 *
 * The script is a library first (`checkCapabilities(root)`) and a CLI second,
 * so `tests/npm/capabilities.test.js` can point it at a mutated temp copy
 * without touching the tree.
 *
 * Run: node scripts/check-capabilities.mjs [--root <dir>]
 */

import { readFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

/** Surface names in `Surface` enum order (JSON spelling; `deepInspect`). */
export const SURFACES = [
  "viewer",
  "dev",
  "core",
  "mini",
  "html",
  "play",
  "inspect",
  "deepInspect",
  "native",
  "node",
];

const SUPPORTS = new Set(["supported", "unsupported", "unknown"]);
const ID_RE = /^[a-z][a-z0-9]*(\.[a-z0-9-]+)+$/;

const FILES = {
  schema: "schema/pngine.sjon",
  opcodes: "src/types/opcodes.zig",
  plugins: "src/types/plugins.zig",
  registry: "src/capabilities.zig",
  flat: "src/cli/flat.zig",
  jsCodegen: "src/cli/js_codegen.zig",
  play: "src/cli/play.zig",
  render: "src/cli/render.zig",
  json: "schema/surface-capabilities.json",
  doc: "docs/capabilities.md",
};

/**
 * Exporter refusal arms the inventory must read (R68). Before this, a new
 * `UnsupportedByMini`/`UnsupportedByHtml` arm could be added with no registry
 * link and every gate stayed green. Each site must either name the registry
 * requirement it enforces (`requirement = …` in the same arm) or carry an
 * explicit `// no-requirement: <reason>` marker (the flat/js helpers whose
 * caller attributes the captured command, and play's container/usage prints).
 *
 * `print` distinguishes the writers that refuse by printing an error (play,
 * render's pre-capture scan and its command refusals) from the writers that
 * return a typed refusal. For a returning arm, an opcode list above the
 * `=> return …` is parsed and every listed opcode's registry row is checked
 * against the surface that file writes (N3): one marker for 39 commands no
 * longer lets a 40th opcode through whatever its cell says.
 */
const REFUSAL_SITES = {
  "src/cli/flat.zig": {
    pattern: /return\s+(?:[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)?UnsupportedBy(?:Mini|Html)\s*[,;]/,
    surface: "mini",
  },
  "src/cli/js_codegen.zig": {
    pattern: /return\s+(?:[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)?UnsupportedBy(?:Mini|Html)\s*[,;]/,
    surface: "html",
  },
  "src/cli/play.zig": { pattern: /is not a playable PNG|Error: play expects/, print: true },
  "src/cli/render.zig": { pattern: /Error: cannot export/, print: true },
};
const FEATURE_SITE_RE = /(?:diag|d)\s*\.\s*unsupported_feature\s*=/;
const REQUIREMENT_RE = /\brequirement\s*=/;
const NO_REQUIREMENT_RE = /\/\/\s*no-requirement:\s*\S/;

/**
 * The source lines that form one refusal arm: from the previous blank line or
 * another refusal/feature site, to a few lines after the site (enough to see a
 * requirement assignment written beside it). A switch prong has no braces, so
 * this is deliberately lexical; the marker escape hatch is what keeps it
 * honest for arms whose requirement is assigned by their caller.
 */
function isRefusalLine(prev) {
  return Object.values(REFUSAL_SITES).some((site) => !site.print && site.pattern.test(prev));
}

function armText(lines, index) {
  let start = index;
  while (start > 0 && index - start < 12) {
    const prev = lines[start - 1];
    if (prev.trim() === "") break;
    if (isRefusalLine(prev)) break;
    if (FEATURE_SITE_RE.test(prev)) break;
    start -= 1;
  }
  let end = index;
  while (end + 1 < lines.length && end - index < 8) {
    const next = lines[end + 1];
    if (next.trim() === "") break;
    if (FEATURE_SITE_RE.test(next)) break;
    end += 1;
  }
  return lines.slice(start, end + 1).join("\n");
}

/**
 * The `.tag,` rows immediately above a switch-prong refusal, walked backwards
 * over comments and blank lines. The 39-opcode mini arm is one such list; a
 * site with no list (the tagged-layout arm, the dynamic-extent helpers) returns
 * an empty array and is checked by the marker/assignment rule alone.
 */
function precedingOpcodeTags(lines, index) {
  const tags = [];
  for (let i = index - 1; i >= 0; i -= 1) {
    const line = lines[i].trim();
    if (line === "" || line.startsWith("//")) continue;
    const match = line.match(/^\.([a-z][a-z0-9_]*),\s*(?:\/\/.*)?$/);
    if (!match) break;
    tags.push(match[1]);
  }
  return tags.reverse();
}

/**
 * `context.rowsByOpcode` maps an opcode name to its registry row;
 * `context.notEmitted` is the NOT_EMITTED set. An opcode in a refusal arm with
 * no row is allowed only when it is documented as not emitted: the writer's
 * fallback then names `document.empty`, which is the documented pseudo id for a
 * payload that reaches nothing.
 */
function scanRefusalSites(rel, src, context) {
  const site = REFUSAL_SITES[rel];
  const lines = src.split("\n");
  const failures = [];
  let sites = 0;
  for (let i = 0; i < lines.length; i += 1) {
    const isRefusal = site.pattern.test(lines[i]);
    const isFeature = !site.print && FEATURE_SITE_RE.test(lines[i]);
    if (!isRefusal && !isFeature) continue;
    sites += 1;
    if (site.print) {
      // Print refusals carry their id in the message itself. The generic print
      // spells `requirement: {s}`; a print that does not must carry its marker
      // immediately above it (play's container fact and usage error).
      if (lines[i].includes("requirement:")) continue;
      const immediate = lines.slice(Math.max(0, i - 2), i + 1).join("\n");
      if (!NO_REQUIREMENT_RE.test(immediate)) {
        failures.push(
          `${rel}:${i + 1}: refusal print has no requirement id and no // no-requirement marker`,
        );
      }
      continue;
    }
    const arm = armText(lines, i);
    if (!REQUIREMENT_RE.test(arm) && !NO_REQUIREMENT_RE.test(arm)) {
      failures.push(
        `${rel}:${i + 1}: refusal arm has no requirement assignment and no // no-requirement marker`,
      );
    }
    if (!site.surface) continue;
    for (const tag of precedingOpcodeTags(lines, i)) {
      const row = context.rowsByOpcode.get(tag);
      if (!row) {
        if (!context.notEmitted.has(tag)) {
          failures.push(
            `${rel}:${i + 1}: refusal arm names opcode "${tag}", which neither a registry row nor NOT_EMITTED classifies`,
          );
        }
        continue;
      }
      const cell = row.surfaces[SURFACES.indexOf(site.surface)];
      if (cell === "supported") {
        failures.push(
          `${rel}:${i + 1}: refusal arm lists opcode "${tag}", whose "${row.id}" ${site.surface} cell is "supported" — the writer refuses a command the registry says that surface can play`,
        );
      }
    }
  }
  if (sites === 0) {
    failures.push(`${rel}: parsed zero refusal sites — a gate over nothing must not read green`);
  }
  return { failures, sites };
}

/** The body of the brace-delimited block whose opening `{` is at `open`. */
function braceBody(src, open, what) {
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = open; i < src.length; i += 1) {
    const c = src[i];
    if (inString) {
      if (escaped) escaped = false;
      else if (c === "\\") escaped = true;
      else if (c === '"') inString = false;
      continue;
    }
    if (c === '"') inString = true;
    else if (c === "{") depth += 1;
    else if (c === "}") {
      depth -= 1;
      if (depth === 0) return src.slice(open + 1, i);
    }
  }
  throw new Error(`unterminated block: ${what}`);
}

function blockAfter(src, marker, what) {
  const at = src.indexOf(marker);
  if (at < 0) throw new Error(`missing ${what} (${marker})`);
  const open = src.indexOf("{", src.indexOf("=", at));
  if (open < 0) throw new Error(`missing opening brace for ${what}`);
  return braceBody(src, open, what);
}

function stringList(field) {
  return [...field.matchAll(/"([^"]*)"/g)].map((m) => m[1]);
}

/** One requirement row's text, in source order. */
function requirementRows(block) {
  const ids = [...block.matchAll(/\.id = "([^"]*)"/g)];
  const rows = [];
  for (let i = 0; i < ids.length; i += 1) {
    const start = ids[i].index;
    const end = i + 1 < ids.length ? ids[i + 1].index : block.length;
    rows.push(block.slice(start, end));
  }
  return rows;
}

function field(row, re, what) {
  const m = row.match(re);
  if (!m) throw new Error(`cannot parse ${what}`);
  return m;
}

function parseRegistry(src) {
  const version = field(src, /pub const REGISTRY_VERSION = "([^"]*)";/, "REGISTRY_VERSION")[1];

  const reqBlock = blockAfter(src, "pub const REQUIREMENTS", "REQUIREMENTS");
  const requirements = requirementRows(reqBlock).map((row) => {
    const id = field(row, /\.id = "([^"]*)"/, "requirement id")[1];
    const summary = field(row, /\.summary = "([^"]*)"/, `${id} summary`)[1];
    const forms = stringList(field(row, /\.forms = &\.\{([^}]*)\}/, `${id} forms`)[1]);
    const opcodes = stringList(field(row, /\.opcodes = &\.\{([^}]*)\}/, `${id} opcodes`)[1]);
    const plugins = stringList(field(row, /\.plugins = &\.\{([^}]*)\}/, `${id} plugins`)[1]);
    const abiRequirements = stringList(
      field(row, /\.abi_requirements = &\.\{([^}]*)\}/, `${id} abi_requirements`)[1],
    );
    const surfaces = [
      ...field(row, /\.surfaces = \.\{([^}]*)\}/, `${id} surfaces`)[1].matchAll(/\.([a-z_]+)/g),
    ].map((m) => m[1]);
    const reasons = stringList(
      field(row, /\.reason_by_surface = \.\{([^}]*)\}/, `${id} reason_by_surface`)[1],
    );
    const documentationAnchor = field(
      row,
      /\.documentation_anchor = "([^"]*)"/,
      `${id} documentation_anchor`,
    )[1];
    return { id, summary, forms, opcodes, plugins, abiRequirements, surfaces, reasons, documentationAnchor };
  });

  const authoringBlock = blockAfter(src, "pub const AUTHORING_ONLY", "AUTHORING_ONLY");
  const authoringOnly = [...authoringBlock.matchAll(/\.\{ \.form = "([^"]*)", \.reason = "([^"]*)" \}/g)].map(
    (m) => ({ form: m[1], reason: m[2] }),
  );

  const notEmittedBlock = blockAfter(src, "pub const NOT_EMITTED", "NOT_EMITTED");
  const notEmitted = [...notEmittedBlock.matchAll(/\.\{ \.name = "([^"]*)", \.reason = "([^"]*)" \}/g)].map(
    (m) => ({ name: m[1], reason: m[2] }),
  );

  return { version, requirements, authoringOnly, notEmitted };
}

function parseOpcodeNames(src) {
  const block = blockAfter(src, "pub const OpCode = enum", "OpCode enum");
  return [...block.matchAll(/^ {4}([a-z][a-z0-9_]*) = 0x[0-9A-Fa-f]+,$/gm)].map((m) => m[1]);
}

function parsePluginNames(src) {
  const block = blockAfter(src, "pub const Plugin = enum", "Plugin enum");
  return [...block.matchAll(/^ {4}([a-z][a-z0-9_]*) = \d+,$/gm)].map((m) => m[1]);
}

function parseFormNames(src) {
  const names = new Set();
  for (const m of src.matchAll(/\(form :name ([A-Za-z0-9-]+)/g)) names.add(m[1]);
  return [...names];
}

function parseDocAnchors(src) {
  return new Set([...src.matchAll(/^### <a id="([^"]+)"><\/a>/gm)].map((m) => m[1]));
}

function sameArray(a, b) {
  return a.length === b.length && a.every((value, i) => value === b[i]);
}

/**
 * Check one tree rooted at `root`. Returns `{ ok, failures, stats }`; never
 * throws for a bad tree (a missing generated file is a failure, not a crash).
 */
export function checkCapabilities(root = process.cwd()) {
  const failures = [];
  const fail = (message) => failures.push(message);

  let schema;
  let opcodeSrc;
  let pluginSrc;
  let registrySrc;
  let jsonSrc;
  let docSrc;
  let refusalSources;
  try {
    schema = readFileSync(path.join(root, FILES.schema), "utf8");
    opcodeSrc = readFileSync(path.join(root, FILES.opcodes), "utf8");
    pluginSrc = readFileSync(path.join(root, FILES.plugins), "utf8");
    registrySrc = readFileSync(path.join(root, FILES.registry), "utf8");
    jsonSrc = readFileSync(path.join(root, FILES.json), "utf8");
    docSrc = readFileSync(path.join(root, FILES.doc), "utf8");
    refusalSources = Object.keys(REFUSAL_SITES).map((rel) => [rel, readFileSync(path.join(root, rel), "utf8")]);
  } catch (err) {
    return { ok: false, failures: [`cannot read the capability sources: ${err.message}`], stats: {} };
  }

  const forms = parseFormNames(schema);
  let opcodes = [];
  try {
    opcodes = parseOpcodeNames(opcodeSrc);
  } catch (err) {
    fail(`cannot parse src/types/opcodes.zig: ${err.message}`);
  }
  let plugins = [];
  try {
    plugins = parsePluginNames(pluginSrc);
  } catch (err) {
    fail(`cannot parse src/types/plugins.zig: ${err.message}`);
  }
  const anchors = parseDocAnchors(docSrc);

  if (forms.length === 0) fail("parsed zero forms from schema/pngine.sjon — a gate over nothing must not read green");
  if (opcodes.length === 0) fail("parsed zero opcodes from src/types/opcodes.zig — a gate over nothing must not read green");

  let registry;
  let json;
  try {
    registry = parseRegistry(registrySrc);
  } catch (err) {
    return { ok: false, failures: [...failures, `cannot parse src/capabilities.zig: ${err.message}`], stats: {} };
  }
  try {
    json = JSON.parse(jsonSrc);
  } catch (err) {
    return { ok: false, failures: [...failures, `cannot parse ${FILES.json}: ${err.message}`], stats: {} };
  }

  // ---- ids: unique, well formed, sorted -------------------------------
  const seenIds = new Set();
  registry.requirements.forEach((row, i) => {
    if (!ID_RE.test(row.id)) fail(`requirement id "${row.id}" does not match /^[a-z][a-z0-9]*(\\.[a-z0-9-]+)+$/`);
    if (seenIds.has(row.id)) fail(`duplicate requirement id "${row.id}"`);
    seenIds.add(row.id);
    if (i > 0 && !(registry.requirements[i - 1].id < row.id)) {
      fail(`requirement ids are not sorted: "${registry.requirements[i - 1].id}" before "${row.id}"`);
    }
    if (!row.summary) fail(`requirement "${row.id}" has no summary`);
    if (!row.documentationAnchor) fail(`requirement "${row.id}" has no documentationAnchor`);
  });

  // ---- forms: exactly one classification ------------------------------
  const formPlaces = new Map();
  const addForm = (name, place) => {
    if (!formPlaces.has(name)) formPlaces.set(name, []);
    formPlaces.get(name).push(place);
  };
  for (const row of registry.requirements) {
    for (const form of row.forms) addForm(form, `row "${row.id}"`);
  }
  for (const entry of registry.authoringOnly) addForm(entry.form, "authoringOnly");
  for (const form of forms) {
    const places = formPlaces.get(form) ?? [];
    if (places.length === 0) fail(`form "${form}" is unclassified (no row's forms and no authoringOnly entry)`);
    else if (places.length > 1) fail(`form "${form}" is classified ${places.length} times: ${places.join(", ")}`);
  }
  const schemaFormSet = new Set(forms);
  for (const [form, places] of formPlaces) {
    if (forms.length > 0 && !schemaFormSet.has(form)) {
      fail(`classification names unknown form "${form}" (${places[0]})`);
    }
  }

  // ---- opcodes: exactly one row or one NOT_EMITTED --------------------
  const opcodePlaces = new Map();
  for (const row of registry.requirements) {
    for (const op of row.opcodes) {
      if (!opcodePlaces.has(op)) opcodePlaces.set(op, []);
      opcodePlaces.get(op).push(`row "${row.id}"`);
    }
  }
  for (const entry of registry.notEmitted) {
    if (!opcodePlaces.has(entry.name)) opcodePlaces.set(entry.name, []);
    opcodePlaces.get(entry.name).push("NOT_EMITTED");
  }
  for (const op of opcodes) {
    const places = opcodePlaces.get(op) ?? [];
    if (places.length === 0) fail(`opcode "${op}" is unclassified (no row's opcodes and no NOT_EMITTED entry)`);
    else if (places.length > 1) fail(`opcode "${op}" is classified ${places.length} times: ${places.join(", ")}`);
  }
  const opcodeSet = new Set(opcodes);
  for (const [op, places] of opcodePlaces) {
    if (opcodes.length > 0 && !opcodeSet.has(op)) fail(`classification names unknown opcode "${op}" (${places[0]})`);
  }
  for (const entry of registry.notEmitted) {
    if (!entry.reason) fail(`NOT_EMITTED opcode "${entry.name}" has no reason`);
  }

  // ---- plugins: every real plugin named somewhere ---------------------
  const namedPlugins = new Set(registry.requirements.flatMap((row) => row.plugins));
  for (const plugin of plugins) {
    if (!namedPlugins.has(plugin)) fail(`plugin "${plugin}" is not named by any requirement`);
  }
  const pluginSet = new Set(plugins);
  for (const row of registry.requirements) {
    for (const plugin of row.plugins) {
      if (plugins.length > 0 && !pluginSet.has(plugin)) fail(`row "${row.id}" names unknown plugin "${plugin}"`);
    }
  }

  // ---- surface cells and reasons --------------------------------------
  for (const row of registry.requirements) {
    if (row.surfaces.length !== SURFACES.length) {
      fail(`requirement "${row.id}" has ${row.surfaces.length} surface cells, expected ${SURFACES.length}`);
      continue;
    }
    if (row.reasons.length !== SURFACES.length) {
      fail(`requirement "${row.id}" has ${row.reasons.length} reasons, expected ${SURFACES.length}`);
      continue;
    }
    for (let i = 0; i < SURFACES.length; i += 1) {
      const support = row.surfaces[i];
      const name = SURFACES[i];
      if (!SUPPORTS.has(support)) fail(`requirement "${row.id}" surface "${name}" has invalid support "${support}"`);
      if (support === "supported" && row.reasons[i] !== "") {
        fail(`requirement "${row.id}" surface "${name}" is supported but carries a reason`);
      }
      if (support !== "supported" && row.reasons[i] === "") {
        fail(`requirement "${row.id}" surface "${name}" is ${support} with no reason`);
      }
    }
    if (!anchors.has(row.documentationAnchor)) {
      fail(`requirement "${row.id}" documentationAnchor "${row.documentationAnchor}" has no heading in ${FILES.doc}`);
    }
  }

  // ---- the JSON is the Zig table's projection -------------------------
  if (json.schemaVersion !== 1) fail(`${FILES.json} schemaVersion must be 1`);
  if (json.registryVersion !== registry.version) {
    fail(`${FILES.json} registryVersion "${json.registryVersion}" != Zig "${registry.version}"`);
  }
  if (!sameArray(json.surfaces ?? [], SURFACES)) {
    fail(`${FILES.json} surfaces must be [${SURFACES.join(", ")}]`);
  }
  const jsonRows = Array.isArray(json.requirements) ? json.requirements : [];
  const jsonIds = jsonRows.map((row) => row.id);
  const zigIds = registry.requirements.map((row) => row.id);
  for (const id of jsonIds) {
    if (!seenIds.has(id)) fail(`JSON row "${id}" is not in the Zig table`);
  }
  for (const id of zigIds) {
    if (!jsonIds.includes(id)) fail(`requirement "${id}" is missing from ${FILES.json}`);
  }
  for (const row of jsonRows) {
    const zig = registry.requirements.find((r) => r.id === row.id);
    if (!zig) continue;
    for (const key of ["summary", "forms", "opcodes", "plugins", "abiRequirements", "documentationAnchor"]) {
      const zigValue = key === "documentationAnchor" ? `#${zig.documentationAnchor}` : zig[key];
      if (JSON.stringify(row[key]) !== JSON.stringify(zigValue)) {
        fail(`JSON row "${row.id}" field ${key} differs from the Zig table`);
      }
    }
    for (let i = 0; i < SURFACES.length; i += 1) {
      const name = SURFACES[i];
      if (row.surfaces?.[name] !== zig.surfaces[i]) {
        fail(`JSON row "${row.id}" surface "${name}" differs from the Zig table`);
      }
      if (row.reasonBySurface?.[name] !== zig.reasons[i]) {
        fail(`JSON row "${row.id}" reason "${name}" differs from the Zig table`);
      }
    }
  }
  const jsonAuthoring = Array.isArray(json.authoringOnly) ? json.authoringOnly : [];
  for (const entry of registry.authoringOnly) {
    const match = jsonAuthoring.find((row) => row.form === entry.form);
    if (!match) fail(`authoringOnly form "${entry.form}" is missing from ${FILES.json}`);
    else if (match.reason !== entry.reason) fail(`authoringOnly form "${entry.form}" reason differs from the Zig table`);
  }
  for (const entry of jsonAuthoring) {
    if (!registry.authoringOnly.some((row) => row.form === entry.form)) {
      fail(`JSON authoringOnly form "${entry.form}" is not in the Zig table`);
    }
  }

  // ---- exporter refusal sites carry a requirement id (R68) --------------
  // An arm's opcode list is checked against the registry cell of the surface
  // that writer serves (N3): a marker covering 39 commands must not let a
  // 40th pass whatever its cell says.
  const rowsByOpcode = new Map();
  for (const row of registry.requirements) {
    for (const opcode of row.opcodes) rowsByOpcode.set(opcode, row);
  }
  const context = {
    rowsByOpcode,
    notEmitted: new Set(registry.notEmitted.map((entry) => entry.name)),
  };
  let refusalSites = 0;
  for (const [rel, src] of refusalSources) {
    const scan = scanRefusalSites(rel, src, context);
    refusalSites += scan.sites;
    failures.push(...scan.failures);
  }

  return {
    ok: failures.length === 0,
    failures,
    stats: {
      requirements: registry.requirements.length,
      forms: forms.length,
      opcodes: opcodes.length,
      plugins: plugins.length,
      authoringOnly: registry.authoringOnly.length,
      notEmitted: registry.notEmitted.length,
      refusalSites,
    },
  };
}

function parseRoot(argv) {
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--root") return argv[i + 1];
    if (argv[i].startsWith("--root=")) return argv[i].slice("--root=".length);
  }
  return process.cwd();
}

const invokedDirectly =
  process.argv[1] !== undefined && import.meta.url === pathToFileURL(process.argv[1]).href;

if (invokedDirectly) {
  const result = checkCapabilities(parseRoot(process.argv.slice(2)));
  if (!result.ok) {
    for (const message of result.failures) process.stderr.write(`capabilities: ${message}\n`);
    process.exitCode = 1;
  } else {
    const { requirements, forms, opcodes, plugins, authoringOnly, notEmitted, refusalSites } = result.stats;
    process.stdout.write(
      `capabilities: ${requirements} requirements, ${opcodes} opcodes, ${forms} forms, ` +
        `${plugins} plugins, ${authoringOnly} authoring-only forms, ${notEmitted} not-emitted opcodes, ` +
        `${refusalSites} exporter refusal sites\n`,
    );
  }
}
