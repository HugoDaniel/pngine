/**
 * The versioned report contract for the VGPU evidence layer (plan 01).
 *
 * One source of truth for the shape, because the alternative — a validator
 * that hardcodes the executor and bundle lists — rots the moment a variant is
 * added. The allowed sets are passed in by the caller, which reads them from
 * `build.zig` (`executor_variants`) and `npm/pngine/scripts/bundle.cjs`
 * (`SIZE_BUDGETS`) through `loadExecutorVariants` / `loadRuntimeProfiles`.
 *
 * The rules that matter, from the plan's "Report contract":
 *
 *   - `generatedAt` / `commit` / `toolchain` are provenance, never inputs to
 *     snapshot equality;
 *   - a missing capability is `{ "unavailable": "<reason>" }`, never zero;
 *   - a row carrying both a number and an `unavailable` marker is ambiguous
 *     and is rejected — unsupported is not zero.
 *
 * A parser that matches no entries throws instead of returning an empty set:
 * nothing agreeing with nothing is exactly CONTRIBUTING pitfall 43's failure
 * mode, and this module's source-block readers are that parser.
 */

export const SCHEMA_VERSION = 1;

/**
 * Top-level keys excluded from semantic comparison. Provenance says how and
 * where a measurement was taken (machine, binary digest, build mode, cache,
 * exact argv) and must not make `--check` machine-dependent.
 */
export const PROVENANCE_KEYS = Object.freeze([
  "commit",
  "generatedAt",
  "toolchain",
  "environment",
  "commands",
  "provenance",
]);

/** The `environment` provenance fields; each value's type is checked below. */
export const ENVIRONMENT_FIELDS = Object.freeze([
  "os",
  "arch",
  "node",
  "zig",
  "cli",
  "cliSha256",
  "buildMode",
  "cacheDir",
  "executorsReused",
]);

/**
 * The `environment` fields that are booleans, not non-empty strings.
 * `executorsReused` states whether the run measured against prebuilt executor
 * artifacts instead of building an executor per example.
 */
export const ENVIRONMENT_BOOLEAN_FIELDS = Object.freeze(["executorsReused"]);

/**
 * The optional top-level `provenance` block: the dated command that produced
 * this run and the corpus it measured. It is what lets a dated baseline say
 * what it is without a reader inferring the date from the filename, and like
 * every provenance key it is excluded from `--check`.
 */
export const PROVENANCE_FIELDS = Object.freeze(["date", "corpus", "command"]);

/** The `provenance.corpus` fields: which mode ran, where, and how many documents. */
export const CORPUS_PROVENANCE_FIELDS = Object.freeze(["mode", "root", "documents"]);

/** The modes a run can measure: the whole corpus, or an explicit example list. */
export const CORPUS_PROVENANCE_MODES = Object.freeze(["corpus", "examples"]);

/** The `commands` provenance keys; each value is an argv template. */
export const COMMAND_KEYS = Object.freeze([
  "compile",
  "compileMinified",
  "render",
  "renderNoExecutor",
  "html",
  "play",
  "flat",
  "inspect",
  "inspectFrames",
  "inspectWgsl",
  "validate",
  "ls",
]);

const MEASUREMENT_ARRAYS = [
  "executors",
  "runtimes",
  "artifacts",
  "compile",
  "frames",
  "galleries",
  "diagnostics",
];

const TOOLCHAIN_FIELDS = ["zig", "sjon", "wgslender", "webgpuEnums", "node"];

/**
 * Per-row field contract.
 *
 * `measurements` may be a finite, non-negative number or
 * `{ unavailable: "<non-whitespace reason>" }`; `integerMeasurements` is the
 * same but a number must be a non-negative integer; `caps` is a positive
 * integer byte budget (a cap is not a measurement, so `unavailable` is an
 * error); `counts` must be non-negative integers (structural observations,
 * not capabilities that can be missing); `unavailableCounts` is the one
 * deliberate exception — a gallery observation that has never been made may
 * say so with a reason rather than report a false zero; `strings` must be
 * non-empty strings; the identifier is the string field used in a finding's
 * path.
 *
 * Byte counts live in `integerMeasurements`: half a byte is not a measurement.
 * The only fractional measurements are timing fields (`*Ms`).
 */
const ROW_FIELDS = Object.freeze({
  executors: {
    id: "variant",
    strings: ["variant"],
    measurements: [],
    integerMeasurements: ["rawBytes", "gzipBytes"],
    caps: ["budgetBytes"],
    counts: [],
  },
  runtimes: {
    id: "profile",
    strings: ["profile"],
    measurements: [],
    integerMeasurements: ["rawBytes", "gzipBytes"],
    caps: ["budgetBytes"],
    counts: [],
  },
  // Optional top-level family; `checkContainers` validates the nested payload
  // rows and the overhead identity. It is here so the semantic diff names a
  // row by its artifact path instead of its array index.
  containers: {
    id: "artifact",
    strings: ["artifact"],
    measurements: [],
    integerMeasurements: ["containerBytes", "overheadBytes"],
    caps: [],
    counts: [],
  },
  artifacts: {
    id: "example",
    strings: ["example", "mode"],
    measurements: [],
    integerMeasurements: [
      "pngbBytes",
      "pngBytes",
      "htmlBytes",
      "executorBytes",
      "dataBytes",
      "wgslBytes",
    ],
    // Additive: a v1 report written before the artifact matrix existed has no
    // `bytes`, and stays valid. A present value is a byte measurement.
    optionalIntegerMeasurements: ["bytes"],
    caps: [],
    counts: [],
  },
  compile: {
    id: "example",
    strings: ["example", "outputHash"],
    measurements: ["coldMs", "warmMs"],
    integerMeasurements: ["peakBytes"],
    caps: [],
    counts: [],
  },
  frames: {
    id: "example",
    strings: ["example"],
    measurements: [],
    integerMeasurements: [
      "bytesWritten",
      "initCommands",
      "frameCommands",
      "writes",
      "passes",
      "draws",
      "dispatches",
    ],
    caps: [],
    counts: [],
    controls: true,
    time: true,
  },
  galleries: {
    id: null,
    strings: [],
    measurements: [],
    integerMeasurements: ["embeddedExecutorBytes", "sharedExecutorBytes", "lazyLoadedBytes"],
    caps: [],
    counts: [],
    unavailableCounts: ["payloads", "workers", "devices"],
  },
  diagnostics: {
    id: "code",
    strings: ["code"],
    measurements: [],
    integerMeasurements: [],
    caps: [],
    counts: ["count"],
    examples: true,
  },
});

/**
 * The optional top-level `summary` series and where their rows live. Byte
 * statistics stay integers (nearest-rank picks an existing integer value);
 * `*Ms` statistics stay fractional.
 */
const SUMMARY_SERIES = Object.freeze({
  compileColdMs: { collection: "compile", field: "coldMs", integer: false },
  compileWarmMs: { collection: "compile", field: "warmMs", integer: false },
  pngbBytes: { collection: "artifacts", field: "pngbBytes", integer: true },
  pngBytes: { collection: "artifacts", field: "pngBytes", integer: true },
});

const isPlainObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);

const isNonEmptyString = (value) => typeof value === "string" && value.length > 0;

/** A reason must say something: `""` and `" \t"` are both missing reasons. */
const hasVisibleText = (value) => typeof value === "string" && value.trim().length > 0;

/** A short, unambiguous rendering for a finding. */
function describeValue(value) {
  if (value === undefined) return "undefined";
  if (value === null) return "null";
  if (typeof value === "number") {
    if (Number.isNaN(value)) return "NaN";
    if (value === Number.POSITIVE_INFINITY) return "Infinity";
    if (value === Number.NEGATIVE_INFINITY) return "-Infinity";
    return String(value);
  }
  if (typeof value === "string") return JSON.stringify(value);
  if (typeof value === "boolean") return String(value);
  if (Array.isArray(value)) return "an array";
  if (typeof value === "object") return "an object";
  return typeof value;
}

/** `executors[full]` when the row has a usable identifier, `executors[0]` otherwise. */
function rowLabel(collection, row, index) {
  const idField = ROW_FIELDS[collection].id;
  if (idField && isNonEmptyString(row[idField])) return `${collection}[${row[idField]}]`;
  return `${collection}[${index}]`;
}

/**
 * Validate one measurement slot. Accepts a finite, non-negative number (for
 * integer-measured counts, a non-negative integer) or an unavailable record
 * with a reason containing visible text; anything else is located and rejected.
 */
function checkMeasurement(add, path, value, { integer = false } = {}) {
  const expectation = integer
    ? "a finite integer that is non-negative"
    : "a finite number that is non-negative";
  if (typeof value === "number") {
    if (!Number.isFinite(value) || value < 0 || (integer && !Number.isInteger(value))) {
      add(path, `expected ${expectation}, got ${describeValue(value)}`);
    }
    return;
  }
  if (isPlainObject(value) && Object.hasOwn(value, "unavailable")) {
    const extraKeys = Object.keys(value).filter((key) => key !== "unavailable");
    if (extraKeys.length > 0) {
      add(
        path,
        `carries both a measurement (${extraKeys.join(", ")}) and an "unavailable" record; unsupported is not zero`,
      );
      return;
    }
    if (!hasVisibleText(value.unavailable)) {
      add(
        `${path}.unavailable`,
        `expected a reason string with visible text, got ${describeValue(value.unavailable)}`,
      );
    }
    return;
  }
  add(
    path,
    `expected ${expectation} or an unavailable record ({"unavailable": "<reason>"}), got ${describeValue(value)}`,
  );
}

/**
 * Validate a cap. A budget is fixed by `build.zig` / `bundle.cjs`; it is not a
 * measurement, so `{unavailable}` is an error and a zero-byte cap is not a
 * usable budget.
 */
function checkCap(add, path, value) {
  if (
    typeof value !== "number" ||
    !Number.isFinite(value) ||
    !Number.isInteger(value) ||
    value <= 0
  ) {
    add(
      path,
      `expected a positive integer byte cap, got ${describeValue(value)}; budgetBytes is a cap, not a measurement and cannot be unavailable`,
    );
  }
}

/** A structural count: a non-negative integer, never unavailable. */
function checkCount(add, path, value) {
  if (typeof value !== "number" || !Number.isFinite(value) || !Number.isInteger(value) || value < 0) {
    add(path, `expected a finite, non-negative integer, got ${describeValue(value)}`);
  }
}

/**
 * Validate a report against the v1 contract.
 *
 * @param {unknown} report
 * @param {{ executorVariants: Map<string, number>, runtimeProfiles: Set<string> }} options
 * @returns {{ ok: boolean, findings: string[] }}
 */
export function validateReport(report, { executorVariants, runtimeProfiles } = {}) {
  /** @type {string[]} */
  const findings = [];
  const add = (path, message) => findings.push(`${path}: ${message}`);

  if (!isPlainObject(report)) {
    return {
      ok: false,
      findings: [`report: expected a JSON object, got ${describeValue(report)}`],
    };
  }

  if (report.schemaVersion !== SCHEMA_VERSION) {
    add("schemaVersion", `expected ${SCHEMA_VERSION}, got ${describeValue(report.schemaVersion)}`);
  }

  if (!isNonEmptyString(report.commit)) {
    add("commit", `expected a non-empty string, got ${describeValue(report.commit)}`);
  }
  if (!isNonEmptyString(report.generatedAt)) {
    add("generatedAt", `expected a non-empty string, got ${describeValue(report.generatedAt)}`);
  }
  if (!isPlainObject(report.toolchain)) {
    add("toolchain", `expected an object, got ${describeValue(report.toolchain)}`);
  } else {
    for (const field of TOOLCHAIN_FIELDS) {
      if (!isNonEmptyString(report.toolchain[field])) {
        add(`toolchain.${field}`, `expected a non-empty string, got ${describeValue(report.toolchain[field])}`);
      }
    }
  }

  // Optional provenance: absent is valid (older v1 reports), present is
  // all-or-nothing and may not carry a field the contract does not declare.
  checkProvenanceObject(add, report, "environment", ENVIRONMENT_FIELDS, ENVIRONMENT_BOOLEAN_FIELDS);
  checkProvenanceObject(add, report, "commands", COMMAND_KEYS);
  checkRunProvenance(add, report);

  const executorSet = executorVariants instanceof Map ? executorVariants : null;
  const profileSet = runtimeProfiles instanceof Set ? runtimeProfiles : null;
  if (!executorSet) add("executorVariants", "expected a Map<name, maxBytes>");
  if (!profileSet) add("runtimeProfiles", "expected a Set<name>");

  /** Identifier → first row index, so a duplicate names both rows. */
  const seenVariants = new Map();
  const seenProfiles = new Map();

  for (const collection of MEASUREMENT_ARRAYS) {
    const rows = report[collection];
    if (!Object.hasOwn(report, collection)) {
      add(collection, "missing top-level array");
      continue;
    }
    if (!Array.isArray(rows)) {
      add(collection, `expected an array, got ${describeValue(rows)}`);
      continue;
    }

    const schema = ROW_FIELDS[collection];
    // An index loop, not forEach: a sparse hole is skipped by forEach and
    // would read as an absent row rather than the finding it is.
    for (let index = 0; index < rows.length; index += 1) {
      const row = rows[index];
      if (!isPlainObject(row)) {
        add(`${collection}[${index}]`, `expected a row object, got ${describeValue(row)}`);
        continue;
      }
      const label = rowLabel(collection, row, index);

      // A row-level `unavailable` beside real numbers is the ambiguity the
      // plan forbids: some fields measured, the row also claiming unsupported.
      if (Object.hasOwn(row, "unavailable")) {
        const numbers = [
          ...schema.measurements,
          ...schema.integerMeasurements,
          ...(schema.optionalIntegerMeasurements ?? []),
        ].filter((field) => typeof row[field] === "number");
        if (numbers.length > 0) {
          add(
            label,
            `carries both a measurement (${numbers.join(", ")}) and an "unavailable" marker; unsupported is not zero`,
          );
        }
      }

      const identifier = schema.id;
      if (identifier && !isNonEmptyString(row[identifier])) {
        add(`${label}.${identifier}`, `expected a non-empty string, got ${describeValue(row[identifier])}`);
      }

      for (const field of schema.strings) {
        if (field === identifier) continue;
        if (!isNonEmptyString(row[field])) {
          add(`${label}.${field}`, `expected a non-empty string, got ${describeValue(row[field])}`);
        }
      }

      if (collection === "artifacts" && typeof row.minified !== "boolean") {
        add(`${label}.minified`, `expected a boolean, got ${describeValue(row.minified)}`);
      }

      if (schema.controls && !Array.isArray(row.controls) && typeof row.controls !== "string") {
        add(`${label}.controls`, `expected an array or a string, got ${describeValue(row.controls)}`);
      }

      if (schema.time) {
        const timeIsNumber =
          typeof row.time === "number" && Number.isFinite(row.time) && row.time >= 0;
        if (!timeIsNumber && !isNonEmptyString(row.time)) {
          add(
            `${label}.time`,
            `expected a non-negative finite number or a non-empty string, got ${describeValue(row.time)}`,
          );
        }
      }

      if (schema.examples && !Array.isArray(row.examples)) {
        add(`${label}.examples`, `expected an array, got ${describeValue(row.examples)}`);
      }

      for (const field of schema.counts) {
        checkCount(add, `${label}.${field}`, row[field]);
      }

      // The single deliberate count relaxation: a gallery count nobody has
      // measured may be `{unavailable}` (plan 15 has no gallery run yet).
      for (const field of schema.unavailableCounts ?? []) {
        checkMeasurement(add, `${label}.${field}`, row[field], { integer: true });
      }

      for (const field of schema.measurements) {
        checkMeasurement(add, `${label}.${field}`, row[field]);
      }

      for (const field of schema.integerMeasurements) {
        checkMeasurement(add, `${label}.${field}`, row[field], { integer: true });
      }

      // Optional byte fields: absent is valid (older v1 reports), present must
      // be a byte measurement.
      for (const field of schema.optionalIntegerMeasurements ?? []) {
        if (!Object.hasOwn(row, field)) continue;
        checkMeasurement(add, `${label}.${field}`, row[field], { integer: true });
      }

      for (const field of schema.caps) {
        checkCap(add, `${label}.${field}`, row[field]);
      }

      // The allowed sets come from the real build sources; a row may not
      // invent a variant/profile, a repeated row is ambiguous, and the report
      // must not omit a declared executor variant.
      if (collection === "executors" && isNonEmptyString(row.variant)) {
        if (executorSet && !executorSet.has(row.variant)) {
          add(
            `${label}.variant`,
            `unknown executor variant ${JSON.stringify(row.variant)} — build.zig's executor_variants does not declare it`,
          );
        } else if (executorSet) {
          if (seenVariants.has(row.variant)) {
            add(
              `${label}.variant`,
              `duplicate rows #${seenVariants.get(row.variant)} and #${index} for executor variant ${JSON.stringify(row.variant)} — one row per variant`,
            );
          } else {
            seenVariants.set(row.variant, index);
          }
        }
      }
      if (collection === "runtimes" && isNonEmptyString(row.profile) && profileSet) {
        if (!profileSet.has(row.profile)) {
          add(
            `${label}.profile`,
            `unknown runtime profile ${JSON.stringify(row.profile)} — bundle.cjs's SIZE_BUDGETS does not declare it`,
          );
        } else if (seenProfiles.has(row.profile)) {
          add(
            `${label}.profile`,
            `duplicate rows #${seenProfiles.get(row.profile)} and #${index} for runtime profile ${JSON.stringify(row.profile)} — one row per profile`,
          );
        } else {
          seenProfiles.set(row.profile, index);
        }
      }
    }
  }

  if (executorSet) {
    for (const variant of executorSet.keys()) {
      if (!seenVariants.has(variant)) {
        add(`executors[${variant}]`, "missing executor variant row — build.zig's executor_variants declares it");
      }
    }
  }

  checkSummary(add, report);
  checkContainers(add, report);

  return { ok: findings.length === 0, findings };
}

/**
 * Validate an optional provenance object (`environment` / `commands`). When
 * present it must be a plain object carrying exactly the declared fields:
 * non-empty strings, except `booleanFields`, which must be booleans. Absence
 * is valid: both objects are additive to v1.
 */
function checkProvenanceObject(add, report, name, fields, booleanFields = []) {
  if (!Object.hasOwn(report, name)) return;
  const value = report[name];
  if (!isPlainObject(value)) {
    add(name, `expected an object, got ${describeValue(value)}`);
    return;
  }
  for (const field of fields) {
    if (booleanFields.includes(field)) {
      if (typeof value[field] !== "boolean") {
        add(`${name}.${field}`, `expected a boolean, got ${describeValue(value[field])}`);
      }
      continue;
    }
    if (!hasVisibleText(value[field])) {
      add(`${name}.${field}`, `expected a non-empty string, got ${describeValue(value[field])}`);
    }
  }
  for (const field of Object.keys(value)) {
    if (!fields.includes(field)) {
      add(`${name}.${field}`, `unknown ${name} field — the contract declares ${fields.join(", ")}`);
    }
  }
}

/**
 * Validate the optional run `provenance` block. Absence is valid (older v1
 * reports); when present it must name the date, the corpus measured and the
 * command that produced it, and may not carry an undeclared field. The date is
 * a calendar date, not a timestamp: the filename's `YYYYMMDD` and this field
 * must agree conceptually, and `generatedAt` keeps the exact instant.
 */
function checkRunProvenance(add, report) {
  if (!Object.hasOwn(report, "provenance")) return;
  const value = report.provenance;
  if (!isPlainObject(value)) {
    add("provenance", `expected an object, got ${describeValue(value)}`);
    return;
  }
  for (const field of PROVENANCE_FIELDS) {
    if (!Object.hasOwn(value, field)) {
      add(`provenance.${field}`, "missing — a run provenance block is all-or-nothing");
    }
  }
  for (const field of Object.keys(value)) {
    if (!PROVENANCE_FIELDS.includes(field)) {
      add(`provenance.${field}`, `unknown provenance field — the contract declares ${PROVENANCE_FIELDS.join(", ")}`);
    }
  }
  if (Object.hasOwn(value, "date") && !/^\d{4}-\d{2}-\d{2}$/.test(value.date)) {
    add("provenance.date", `expected a YYYY-MM-DD date, got ${describeValue(value.date)}`);
  }
  if (Object.hasOwn(value, "command") && !hasVisibleText(value.command)) {
    add("provenance.command", `expected the producing command, got ${describeValue(value.command)}`);
  }
  if (!Object.hasOwn(value, "corpus")) return;
  const corpus = value.corpus;
  if (!isPlainObject(corpus)) {
    add("provenance.corpus", `expected an object, got ${describeValue(corpus)}`);
    return;
  }
  for (const field of CORPUS_PROVENANCE_FIELDS) {
    if (!Object.hasOwn(corpus, field)) {
      add(`provenance.corpus.${field}`, "missing — a corpus record is all-or-nothing");
    }
  }
  for (const field of Object.keys(corpus)) {
    if (!CORPUS_PROVENANCE_FIELDS.includes(field)) {
      add(
        `provenance.corpus.${field}`,
        `unknown corpus field — the contract declares ${CORPUS_PROVENANCE_FIELDS.join(", ")}`,
      );
    }
  }
  if (Object.hasOwn(corpus, "mode") && !CORPUS_PROVENANCE_MODES.includes(corpus.mode)) {
    add(
      `provenance.corpus.mode`,
      `expected one of ${CORPUS_PROVENANCE_MODES.join(", ")}, got ${describeValue(corpus.mode)}`,
    );
  }
  if (Object.hasOwn(corpus, "root") && !hasVisibleText(corpus.root)) {
    add(`provenance.corpus.root`, `expected a corpus root, got ${describeValue(corpus.root)}`);
  }
  if (Object.hasOwn(corpus, "documents")) {
    checkCount(add, "provenance.corpus.documents", corpus.documents);
  }
}

/**
 * The optional `containers` family: one row per committed multi-payload
 * artifact. Every payload keeps its own stored byte count (never one folded
 * total), and `overheadBytes` must be exactly the container bytes minus those
 * stored bytes. A present row is checked strictly; an absent `containers` key
 * is valid because the family is additive.
 */
function checkContainers(add, report) {
  if (!Object.hasOwn(report, "containers")) return;
  const rows = report.containers;
  if (!Array.isArray(rows)) {
    add("containers", `expected an array, got ${describeValue(rows)}`);
    return;
  }
  const seen = new Map();
  for (let index = 0; index < rows.length; index += 1) {
    const row = rows[index];
    if (!isPlainObject(row)) {
      add(`containers[${index}]`, `expected a row object, got ${describeValue(row)}`);
      continue;
    }
    const label =
      isNonEmptyString(row.artifact) ? `containers[${row.artifact}]` : `containers[${index}]`;
    if (!isNonEmptyString(row.artifact)) {
      add(`${label}.artifact`, `expected a non-empty string, got ${describeValue(row.artifact)}`);
    } else if (seen.has(row.artifact)) {
      add(
        `${label}.artifact`,
        `duplicate rows #${seen.get(row.artifact)} and #${index} for artifact ${JSON.stringify(row.artifact)} — one row per container`,
      );
    } else {
      seen.set(row.artifact, index);
    }
    checkCount(add, `${label}.containerBytes`, row.containerBytes);
    checkCount(add, `${label}.overheadBytes`, row.overheadBytes);

    if (!Array.isArray(row.payloads) || row.payloads.length === 0) {
      add(
        `${label}.payloads`,
        `expected a non-empty array of {kind, bytes} payloads, got ${describeValue(row.payloads)}`,
      );
      continue;
    }
    let stored = 0;
    let payloadsValid = true;
    for (let payloadIndex = 0; payloadIndex < row.payloads.length; payloadIndex += 1) {
      const payload = row.payloads[payloadIndex];
      const payloadPath = `${label}.payloads[${payloadIndex}]`;
      if (!isPlainObject(payload)) {
        add(payloadPath, `expected a payload object, got ${describeValue(payload)}`);
        payloadsValid = false;
        continue;
      }
      if (!hasVisibleText(payload.kind)) {
        add(
          `${payloadPath}.kind`,
          `expected a non-empty string, got ${describeValue(payload.kind)}`,
        );
        payloadsValid = false;
      }
      if (
        typeof payload.bytes !== "number" ||
        !Number.isFinite(payload.bytes) ||
        !Number.isInteger(payload.bytes) ||
        payload.bytes < 0
      ) {
        add(
          `${payloadPath}.bytes`,
          `expected a finite, non-negative integer, got ${describeValue(payload.bytes)}`,
        );
        payloadsValid = false;
        continue;
      }
      stored += payload.bytes;
    }

    if (
      payloadsValid &&
      typeof row.containerBytes === "number" &&
      Number.isInteger(row.containerBytes) &&
      typeof row.overheadBytes === "number" &&
      Number.isInteger(row.overheadBytes)
    ) {
      const expected = row.containerBytes - stored;
      if (row.overheadBytes !== expected) {
        add(
          `${label}.overheadBytes`,
          `must equal containerBytes (${row.containerBytes}) minus stored payload bytes (${stored}) = ${expected}; got ${row.overheadBytes}`,
        );
      }
    }
  }
}

/**
 * Validate the optional `summary`. A present summary is all-or-nothing: all
 * four series, each with all four fields. `maxExample` must name a row in the
 * collection the series was measured from, so the report cannot point at an
 * example it does not carry.
 */
function checkSummary(add, report) {
  if (!Object.hasOwn(report, "summary")) return;
  const summary = report.summary;
  if (!isPlainObject(summary)) {
    add("summary", `expected an object, got ${describeValue(summary)}`);
    return;
  }

  for (const key of Object.keys(SUMMARY_SERIES)) {
    if (!Object.hasOwn(summary, key)) {
      add(`summary.${key}`, "missing summary series — a present summary must be complete");
    }
  }
  for (const key of Object.keys(summary)) {
    if (!Object.hasOwn(SUMMARY_SERIES, key)) {
      add(`summary.${key}`, "unknown summary series");
    }
  }

  for (const [key, spec] of Object.entries(SUMMARY_SERIES)) {
    if (!Object.hasOwn(summary, key)) continue;
    const series = summary[key];
    if (!isPlainObject(series)) {
      add(`summary.${key}`, `expected an object, got ${describeValue(series)}`);
      continue;
    }
    const expectation = spec.integer
      ? "a finite, non-negative integer"
      : "a finite, non-negative number";
    for (const statistic of ["median", "p95", "max"]) {
      if (!Object.hasOwn(series, statistic)) {
        add(`summary.${key}.${statistic}`, "missing summary statistic");
        continue;
      }
      const value = series[statistic];
      if (
        typeof value !== "number" ||
        !Number.isFinite(value) ||
        value < 0 ||
        (spec.integer && !Number.isInteger(value))
      ) {
        add(`summary.${key}.${statistic}`, `expected ${expectation}, got ${describeValue(value)}`);
      }
    }
    for (const field of Object.keys(series)) {
      if (!["median", "p95", "max", "maxExample"].includes(field)) {
        add(`summary.${key}.${field}`, "unknown summary field");
      }
    }
    if (!Object.hasOwn(series, "maxExample")) {
      add(`summary.${key}.maxExample`, "missing summary statistic");
      continue;
    }
    if (!hasVisibleText(series.maxExample)) {
      add(
        `summary.${key}.maxExample`,
        `expected a non-empty example name, got ${describeValue(series.maxExample)}`,
      );
      continue;
    }
    const rows = Array.isArray(report[spec.collection]) ? report[spec.collection] : [];
    const named = rows.some(
      (row) => isPlainObject(row) && row.example === series.maxExample,
    );
    if (!named) {
      add(
        `summary.${key}.maxExample`,
        `names ${JSON.stringify(series.maxExample)}, but no row in ${spec.collection} carries that example`,
      );
    }
  }
}

/** Deep copy without the provenance keys. */
function stripProvenance(report) {
  if (!isPlainObject(report)) return report;
  const out = {};
  for (const [key, value] of Object.entries(report)) {
    if (!PROVENANCE_KEYS.includes(key)) out[key] = value;
  }
  return out;
}

/** The identifiers a row array carries (empty when the collection has no id). */
function identifierSet(collection, rows) {
  const idField = ROW_FIELDS[collection]?.id;
  const identifiers = new Set();
  if (!idField) return identifiers;
  for (const row of rows) {
    if (isPlainObject(row) && isNonEmptyString(row[idField])) identifiers.add(row[idField]);
  }
  return identifiers;
}

/**
 * `executors[full]` for a unique identifier, `frames[simple_triangle#1]` for
 * the second of two rows sharing one, `galleries[0]` when there is no id.
 */
function rowLabels(collection, rows) {
  const idField = ROW_FIELDS[collection]?.id;
  const counts = new Map();
  if (idField) {
    for (const row of rows) {
      if (isPlainObject(row) && isNonEmptyString(row[idField])) {
        const id = row[idField];
        counts.set(id, (counts.get(id) ?? 0) + 1);
      }
    }
  }
  return rows.map((row, index) => {
    if (idField && isPlainObject(row) && isNonEmptyString(row[idField])) {
      const id = row[idField];
      return counts.get(id) > 1
        ? `${collection}[${id}#${index}]`
        : `${collection}[${id}]`;
    }
    return `${collection}[${index}]`;
  });
}

/**
 * Positional row comparison, but every finding names the row. A row that is
 * present on one side only is named by its identifier before the field diffs,
 * because the positional pairing after a removal can be misleading.
 */
function diffRowArrays(collection, a, b, differences) {
  if (a.length !== b.length) {
    differences.push(`${collection}: array length ${a.length} !== ${b.length}`);
  }

  const identifiersA = identifierSet(collection, a);
  const identifiersB = identifierSet(collection, b);
  for (const id of identifiersA) {
    if (!identifiersB.has(id)) {
      differences.push(`${collection}[${id}]: present only in first report`);
    }
  }
  for (const id of identifiersB) {
    if (!identifiersA.has(id)) {
      differences.push(`${collection}[${id}]: present only in second report`);
    }
  }

  const labels = rowLabels(collection, a);
  const shared = Math.min(a.length, b.length);
  for (let i = 0; i < shared; i += 1) {
    diffValue(labels[i], a[i], b[i], differences);
  }
}

function diffValue(path, a, b, differences) {
  if (a === b) return;
  const label = path || "report";

  if (Array.isArray(a) && Array.isArray(b) && Object.hasOwn(ROW_FIELDS, path)) {
    diffRowArrays(path, a, b, differences);
    return;
  }

  if (Array.isArray(a) && Array.isArray(b)) {
    if (a.length !== b.length) {
      differences.push(`${label}: array length ${a.length} !== ${b.length}`);
    }
    const shared = Math.min(a.length, b.length);
    for (let i = 0; i < shared; i += 1) {
      diffValue(`${label}[${i}]`, a[i], b[i], differences);
    }
    return;
  }

  if (isPlainObject(a) && isPlainObject(b)) {
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    for (const key of keys) {
      const next = path ? `${path}.${key}` : key;
      if (!Object.hasOwn(a, key)) {
        differences.push(`${next}: missing in first report (second has ${describeValue(b[key])})`);
      } else if (!Object.hasOwn(b, key)) {
        differences.push(`${next}: missing in second report (first has ${describeValue(a[key])})`);
      } else {
        diffValue(next, a[key], b[key], differences);
      }
    }
    return;
  }

  // A number and an unavailable record land here: different kinds are never
  // equal, which is the "unsupported is not zero" rule made executable.
  differences.push(`${label}: ${describeValue(a)} !== ${describeValue(b)}`);
}

/**
 * Compare two reports semantically: everything except `PROVENANCE_KEYS`.
 *
 * Provenance-only changes return `[]`; `{unavailable}` and `0` are different.
 * Rows are compared positionally; the strings name the full path
 * (`executors[full].gzipBytes`, `frames[simple_triangle#1].draws` when the
 * identifier repeats), and rows that exist on one side only are named before
 * the positional field diffs, so a `--check` failure is actionable.
 */
export function compareReports(a, b) {
  const differences = [];
  diffValue("", stripProvenance(a), stripProvenance(b), differences);
  return differences;
}

/**
 * Nearest-rank percentile over ascending values, 1-indexed: the value at
 * ceil(q * n). Deliberately not an interpolating percentile — every reported
 * statistic is an observed value, so byte statistics stay integers.
 */
function nearestRank(sorted, q) {
  const rank = Math.max(1, Math.ceil(q * sorted.length));
  return sorted[rank - 1];
}

/**
 * Build the optional top-level `summary` from a report's measured rows:
 * median, p95 and maximum for each series, with the example named at the
 * maximum (the first row when the maximum repeats).
 *
 * A series is one value per example: the first row for that example whose
 * field is a number. An example with no measured row for the series is
 * excluded and counted, never read as zero (unsupported is not zero).
 *
 * @param {unknown} report
 * @returns {{ summary: Record<string, {median: number, p95: number, max: number, maxExample: string}>, excluded: Record<string, number> }}
 */
export function summarizeReport(report) {
  const summary = {};
  const excluded = {};
  for (const [series, spec] of Object.entries(SUMMARY_SERIES)) {
    const rows =
      isPlainObject(report) && Array.isArray(report[spec.collection]) ? report[spec.collection] : [];
    /** Example → the field values of every row for that example, in report order. */
    const valuesByExample = new Map();
    for (const row of rows) {
      if (!isPlainObject(row) || !isNonEmptyString(row.example)) continue;
      if (!valuesByExample.has(row.example)) valuesByExample.set(row.example, []);
      valuesByExample.get(row.example).push(row[spec.field]);
    }

    const measured = [];
    let excludedCount = 0;
    for (const [example, values] of valuesByExample) {
      const value = values.find((candidate) => typeof candidate === "number" && Number.isFinite(candidate));
      if (value === undefined) {
        excludedCount += 1;
      } else {
        measured.push({ example, value });
      }
    }
    if (measured.length === 0) {
      throw new Error(
        `summary: no measured rows for ${series} — refusing to summarize nothing (CONTRIBUTING pitfall 43)`,
      );
    }

    const sorted = measured.map((entry) => entry.value).sort((a, b) => a - b);
    const max = sorted[sorted.length - 1];
    const maxEntry = measured.find((entry) => entry.value === max);
    summary[series] = {
      median: nearestRank(sorted, 0.5),
      p95: nearestRank(sorted, 0.95),
      max,
      maxExample: maxEntry.example,
    };
    excluded[series] = excludedCount;
  }
  return { summary, excluded };
}

/**
 * Remove both line (`//`) and block comments so a commented-out entry is not
 * source data. Newlines inside a comment are kept, so the line-shaped parsers
 * still see one entry per line.
 */
function stripComments(text) {
  let out = "";
  let index = 0;
  let quote = null;
  while (index < text.length) {
    const char = text[index];
    const next = text[index + 1];
    if (quote) {
      out += char;
      if (char === "\\") {
        out += next ?? "";
        index += 2;
        continue;
      }
      if (char === quote) quote = null;
      index += 1;
      continue;
    }
    if (char === '"' || char === "'") {
      quote = char;
      out += char;
      index += 1;
      continue;
    }
    if (char === "/" && next === "/") {
      while (index < text.length && text[index] !== "\n") index += 1;
      continue;
    }
    if (char === "/" && next === "*") {
      index += 2;
      while (index < text.length && !(text[index] === "*" && text[index + 1] === "/")) {
        if (text[index] === "\n") out += "\n";
        index += 1;
      }
      index += 2;
      continue;
    }
    out += char;
    index += 1;
  }
  return out;
}

/** `8_868` → 8868, the digit separator Zig and JS source both allow. */
const parseDecimal = (digits) => Number(digits.replaceAll("_", ""));

/** A cap token must be the whole decimal token, never a prefix of `0x…` / `8*…`. */
const DECIMAL_CAP = /^[0-9][0-9_]*$/;

/** A parsed entry and whether source syntax put a comma after it. */
function requireCommas(entries, sourceName) {
  for (let index = 0; index < entries.length - 1; index += 1) {
    if (!entries[index].comma) {
      throw new Error(
        `${sourceName}: entry ${JSON.stringify(entries[index].name)} has no trailing comma but is not the last — refusing a partial read`,
      );
    }
  }
}

/**
 * Read `executor_variants` from `build.zig`'s text: Map<variant, max_bytes>.
 *
 * Deliberately fails loud on zero entries. A regex that has rotted away
 * matches nothing, and an empty map would let every report "cover" every
 * variant (CONTRIBUTING pitfall 43). It also fails loud when the number of
 * parsed rows differs from the number of `.name =` entry starters: a
 * multi-line entry or an unexpected quote style must not silently disappear
 * from the map.
 *
 * A cap is a decimal token: `8_868` is legal; `0x4000` and `8*1024` are
 * refused rather than read as `0` and `8`. The last entry may omit its
 * trailing comma (valid Zig); every earlier one must carry it.
 */
export function loadExecutorVariants(text) {
  const block = text.match(/const executor_variants = \[_\]ExecutorVariant\{([\s\S]*?)\n\s*\};/);
  if (!block) {
    throw new Error(
      "build.zig: no `const executor_variants = [_]ExecutorVariant{` block found — did the variant table move?",
    );
  }
  const source = stripComments(block[1]);
  const entryStarters = source.match(/\.name\s*=/g)?.length ?? 0;

  const entries = [];
  for (const line of source.split("\n")) {
    if (!/\.name\s*=/.test(line)) continue;
    const nameMatch = /\.name\s*=\s*(?:"([^"]+)"|'([^']+)')/.exec(line);
    if (!nameMatch) {
      throw new Error(
        "build.zig: executor_variants has an entry without a quoted .name on one line — refusing a partial read",
      );
    }
    const name = nameMatch[1] ?? nameMatch[2];
    const maxMatch = /\.max_bytes\s*=\s*([^\s,}]+)([^\n]*)$/.exec(line);
    if (!maxMatch) {
      throw new Error(
        `build.zig: executor_variants entry ${JSON.stringify(name)} does not carry .max_bytes on one line — refusing a partial read`,
      );
    }
    const token = maxMatch[1];
    if (!DECIMAL_CAP.test(token)) {
      throw new Error(
        `build.zig: executor_variants entry ${JSON.stringify(name)} has a non-decimal .max_bytes ${JSON.stringify(token)} — a cap token must be a decimal integer, never a prefix of it`,
      );
    }
    const rest = maxMatch[2].trim();
    if (!rest.startsWith("}")) {
      throw new Error(
        `build.zig: executor_variants entry ${JSON.stringify(name)} has trailing source after .max_bytes — refusing a partial read`,
      );
    }
    const afterBrace = rest.slice(1).trim();
    const comma = afterBrace.startsWith(",");
    const tail = comma ? afterBrace.slice(1).trim() : afterBrace;
    if (tail !== "") {
      throw new Error(
        `build.zig: executor_variants entry ${JSON.stringify(name)} has unexpected source after its closing brace — refusing a partial read`,
      );
    }
    entries.push({ name, bytes: parseDecimal(token), comma });
  }

  if (entries.length === 0) {
    throw new Error(
      "build.zig: executor_variants parsed to zero entries — the parser must not read green over nothing (CONTRIBUTING pitfall 43)",
    );
  }
  if (entries.length !== entryStarters) {
    throw new Error(
      `build.zig: executor_variants has ${entryStarters} entry starters but only ${entries.length} parsed — refusing a partial read`,
    );
  }
  requireCommas(entries, "build.zig: executor_variants");

  const variants = new Map();
  for (const entry of entries) variants.set(entry.name, entry.bytes);
  return variants;
}

/**
 * Read the runtime profile names and their caps from `bundle.cjs`'s
 * `SIZE_BUDGETS` block: Map<name, maxBytes>. Same zero-entry refusal as the
 * executor parser. Both quote styles and `_` digit separators are source
 * syntax, not a reason to drop a row; a key whose line does not parse is
 * caught by the starter-count comparison.
 *
 * The key shape (`'<name>.mjs':`) is counted anywhere in the block, not only
 * at line start. The last entry may omit its trailing comma; every earlier one
 * must carry it, and a value that is not a whole decimal token (`0x4000`,
 * `8*1024`) is refused rather than truncated to its first digit.
 */
export function loadRuntimeBudgets(text) {
  const block = text.match(/const SIZE_BUDGETS = \{([\s\S]*?)\n {2}\};/);
  if (!block) {
    throw new Error(
      "npm/pngine/scripts/bundle.cjs: no `const SIZE_BUDGETS = {` block found — did the bundler's shape change?",
    );
  }
  const source = stripComments(block[1]);
  const entryStarters = source.match(/["'][\w.-]+\.mjs["']\s*:/g)?.length ?? 0;

  // Object literal keys may legitimately repeat (the bundler's history keeps
  // earlier values above the live ones); the Set is the effective profile list,
  // but the count comparison must use source occurrences, not Set size.
  const entries = [];
  for (const match of source.matchAll(
    /(["'])([\w.-]+\.mjs)\1\s*:\s*([^\s,}]+)(\s*,?)/g,
  )) {
    const token = match[3];
    if (!DECIMAL_CAP.test(token)) {
      throw new Error(
        `npm/pngine/scripts/bundle.cjs: SIZE_BUDGETS entry ${JSON.stringify(match[2])} has a non-decimal cap ${JSON.stringify(token)} — a cap token must be a decimal integer, never a prefix of it`,
      );
    }
    entries.push({
      name: match[2],
      bytes: parseDecimal(token),
      comma: match[4].trim() === ",",
    });
  }

  if (entries.length === 0) {
    throw new Error(
      "npm/pngine/scripts/bundle.cjs: SIZE_BUDGETS parsed to zero entries — the parser must not read green over nothing (CONTRIBUTING pitfall 43)",
    );
  }
  if (entries.length !== entryStarters) {
    throw new Error(
      `npm/pngine/scripts/bundle.cjs: SIZE_BUDGETS has ${entryStarters} entry starters but only ${entries.length} parsed — refusing a partial read`,
    );
  }
  requireCommas(entries, "npm/pngine/scripts/bundle.cjs: SIZE_BUDGETS");

  const budgets = new Map();
  for (const entry of entries) budgets.set(entry.name, entry.bytes);
  return budgets;
}

/**
 * Read the runtime profile names from `bundle.cjs`'s `SIZE_BUDGETS` block:
 * Set<name>. A thin view over `loadRuntimeBudgets`, so the validator and the
 * collector cannot disagree about which profiles the bundler declares.
 */
export function loadRuntimeProfiles(text) {
  return new Set(loadRuntimeBudgets(text).keys());
}
