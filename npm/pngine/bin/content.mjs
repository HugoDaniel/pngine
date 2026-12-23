import { createHash } from 'node:crypto';
import {
  lstatSync,
  readFileSync,
  readdirSync,
  realpathSync,
  statSync,
} from 'node:fs';
import { join, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export const CONTENT_MANIFEST = 'content-manifest.json';
export const LLMS_PATH = 'llms.txt';
export const CONTENT_SCHEMA = 'pngine-package-content-v1';
export const CHECK_SCHEMA = 'pngine-content-check-v1';

/**
 * Authoring material the package must never carry. Directories are checked by
 * existence, so an empty `docs/plans/` is the same finding as a populated one.
 */
export const EXCLUDED_CONTENT = Object.freeze([
  'docs/journal.md',
  'docs/plans',
  'docs/postmortems',
  'docs/publishing.md',
  'docs/iana-flac-application-id.md',
]);

const CONTENT_DIRECTORIES = Object.freeze(['docs', 'examples']);

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function readJson(path, label, findings) {
  let text;
  try {
    text = readFileSync(path, 'utf8');
  } catch (error) {
    if (error?.code === 'ENOENT' || error?.code === 'ENOTDIR') {
      findings.push(`${label} is missing`);
    } else {
      findings.push(`${label}: cannot read ${path}: ${error?.message ?? String(error)}`);
    }
    return undefined;
  }
  try {
    return JSON.parse(text);
  } catch (error) {
    findings.push(`${label} is not valid JSON: ${error?.message ?? String(error)}`);
    return undefined;
  }
}

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function pathExists(path) {
  try {
    lstatSync(path);
    return true;
  } catch (error) {
    if (error?.code === 'ENOENT' || error?.code === 'ENOTDIR') {
      return false;
    }
    throw error;
  }
}

/** A manifest path is a relative POSIX path with no traversal segment. */
function isSafeManifestPath(value) {
  if (typeof value !== 'string' || value.length === 0 || value.includes('\\')) {
    return false;
  }
  if (value.startsWith('/') || /^[A-Za-z]:/.test(value)) {
    return false;
  }
  return value.split('/').every((segment) => segment !== '' && segment !== '.' && segment !== '..');
}

function walkFiles(root) {
  const files = [];

  function walk(dir, prefix) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const absolute = join(dir, entry.name);
      const rel = prefix === '' ? entry.name : `${prefix}/${entry.name}`;
      if (entry.isDirectory()) {
        walk(absolute, rel);
      } else {
        files.push(rel.split(sep).join('/'));
      }
    }
  }

  walk(root, '');
  return files;
}

/** The file kind spelling the native show path also prints. */
function statKind(stats) {
  if (stats.isFile()) return 'file';
  if (stats.isDirectory()) return 'directory';
  if (stats.isSymbolicLink()) return 'sym_link';
  if (stats.isCharacterDevice()) return 'character_device';
  if (stats.isBlockDevice()) return 'block_device';
  if (stats.isFIFO()) return 'named_pipe';
  if (stats.isSocket()) return 'unix_domain_socket';
  return 'unknown';
}

/** The kind a symlink resolves to, or `missing` for a dangling link. */
function symlinkTargetKind(absolute) {
  let stats;
  try {
    stats = statSync(absolute);
  } catch (error) {
    if (error?.code === 'ENOENT' || error?.code === 'ENOTDIR') return 'missing';
    return 'unknown';
  }
  return statKind(stats);
}

/**
 * Verify one manifest-listed file against the installed tree.
 *
 * A listed path that is missing, a symlink, a non-regular file, or a byte/hash
 * difference is a finding. The manifest is the oracle here; the checkout is
 * never read.
 */
function verifyFile({ packageRoot, label, entry, findings, seen }) {
  if (!isPlainObject(entry)) {
    findings.push(`${label}: file entry is not an object`);
    return;
  }
  if (!isSafeManifestPath(entry.path)) {
    findings.push(`${label}: unsafe manifest path ${JSON.stringify(entry.path)}`);
    return;
  }
  if (seen.has(entry.path)) {
    findings.push(`${label}: duplicate manifest path ${entry.path}`);
    return;
  }
  seen.add(entry.path);

  const absolute = join(packageRoot, entry.path);
  if (!pathExists(absolute)) {
    findings.push(`${label}: missing ${entry.path}`);
    return;
  }
  const listed = lstatSync(absolute);
  if (listed.isSymbolicLink()) {
    findings.push(`${label}: symlink ${entry.path} -> ${symlinkTargetKind(absolute)}`);
    return;
  }
  if (!listed.isFile()) {
    findings.push(`${label}: not a regular file ${entry.path} -> ${statKind(listed)}`);
    return;
  }

  const bytes = readFileSync(absolute);
  if (!Number.isInteger(entry.bytes)) {
    findings.push(`${label}: ${entry.path}: manifest bytes is not an integer`);
  } else if (bytes.length !== entry.bytes) {
    findings.push(`${label}: bytes: ${entry.path}: manifest ${entry.bytes} != actual ${bytes.length}`);
  }
  if (typeof entry.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(entry.sha256)) {
    findings.push(`${label}: ${entry.path}: manifest sha256 is malformed`);
  } else {
    const actual = sha256(bytes);
    if (actual !== entry.sha256) {
      findings.push(`sha256: ${entry.path}: manifest ${entry.sha256} != actual ${actual}`);
    }
  }
}

/**
 * Assert an installed/extracted pngine package carries exactly the content its
 * manifest describes, and nothing the package's authoring tree keeps private.
 *
 * This reads the package tree only. `cliVersion` is the version the installed
 * CLI reports; the caller runs it because the harness may be checking an
 * extracted `npm pack` tarball with no platform package installed yet.
 *
 * Returns `{ findings, numbers }`; an empty `findings` is the pass. Nothing is
 * repaired, written, or resolved from the registry.
 */
export function checkContent({ packageRoot, cliVersion }) {
  const findings = [];
  const numbers = {
    docs: 0,
    examples: 0,
    files: 0,
    excluded: EXCLUDED_CONTENT.length,
  };

  const pkg = readJson(join(packageRoot, 'package.json'), 'package.json', findings);
  if (pkg === undefined) {
    return { findings, numbers };
  }
  if (!isPlainObject(pkg)) {
    findings.push('package.json is not a JSON object');
    return { findings, numbers };
  }
  const manifest = readJson(join(packageRoot, CONTENT_MANIFEST), CONTENT_MANIFEST, findings);
  if (manifest === undefined) {
    return { findings, numbers };
  }
  if (!isPlainObject(manifest)) {
    findings.push(`${CONTENT_MANIFEST} is not a JSON object`);
    return { findings, numbers };
  }

  if (manifest.schema !== CONTENT_SCHEMA) {
    findings.push(
      `manifest schema ${JSON.stringify(manifest.schema)} != ${JSON.stringify(CONTENT_SCHEMA)}`,
    );
  }
  if (manifest.name !== pkg.name) {
    findings.push(`manifest name ${JSON.stringify(manifest.name)} != package name ${JSON.stringify(pkg.name)}`);
  }
  if (manifest.version !== pkg.version) {
    findings.push(`manifest version ${manifest.version} != package version ${pkg.version}`);
  }
  if (cliVersion === undefined || cliVersion === null || cliVersion === '') {
    findings.push('no CLI version supplied; the installed CLI must report its version');
  } else {
    if (cliVersion !== pkg.version) {
      findings.push(`CLI version ${cliVersion} != package version ${pkg.version}`);
    }
    if (cliVersion !== manifest.version) {
      findings.push(`CLI version ${cliVersion} != manifest version ${manifest.version}`);
    }
  }

  const seen = new Set();
  const docs = Array.isArray(manifest.docs) ? manifest.docs : [];
  if (docs.length === 0) {
    findings.push('manifest lists no docs');
  }
  for (const doc of docs) {
    numbers.docs += 1;
    verifyFile({ packageRoot, label: 'doc', entry: doc, findings, seen });
  }
  if (!docs.some((doc) => doc?.path === LLMS_PATH)) {
    findings.push(`manifest has no ${LLMS_PATH} entry`);
  }

  const examples = Array.isArray(manifest.examples) ? manifest.examples : [];
  if (examples.length === 0) {
    findings.push('manifest lists no examples');
  }
  for (const example of examples) {
    numbers.examples += 1;
    const id = typeof example?.id === 'string' && example.id.length > 0 ? example.id : '?';
    const files = Array.isArray(example?.files) ? example.files : [];
    if (files.length === 0) {
      findings.push(`example ${id}: files[] is empty`);
      continue;
    }
    const paths = new Set(files.map((file) => file?.path));
    if (typeof example.entry !== 'string' || !paths.has(example.entry)) {
      findings.push(
        `example ${id}: entry ${JSON.stringify(example.entry)} is not in files[]`,
      );
    }
    for (const file of files) {
      numbers.files += 1;
      verifyFile({ packageRoot, label: `example ${id}`, entry: file, findings, seen });
    }
  }

  for (const rel of EXCLUDED_CONTENT) {
    if (pathExists(join(packageRoot, rel))) {
      findings.push(`excluded content present: ${rel}`);
    }
  }

  for (const dir of CONTENT_DIRECTORIES) {
    const absolute = join(packageRoot, dir);
    if (!pathExists(absolute) || !statSync(absolute).isDirectory()) {
      continue;
    }
    for (const rel of walkFiles(absolute)) {
      const packagePath = `${dir}/${rel}`;
      if (!seen.has(packagePath)) {
        findings.push(`unlisted content file: ${packagePath}`);
      }
    }
  }

  return { findings, numbers };
}

/**
 * Read the first semantic version the CLI printed. `pngine version` writes
 * `pngine 4.4.0` to stderr on this CLI, so callers pass both streams joined.
 */
export function parsePngineVersion(output) {
  if (typeof output !== 'string') {
    return undefined;
  }
  const match = output.match(/\b(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)\b/);
  return match?.[1];
}

// ============================================================================
// CLI half: `pngine docs --check` reuses this one implementation.
// ============================================================================

function classifyFindings(findings, failureExit) {
  if (findings.some((finding) => /^manifest schema .* != /.test(finding))) {
    return { code: 'manifest-schema-unknown', exit: 4 };
  }
  if (
    findings.some((finding) =>
      /content-manifest\.json is (missing|not valid JSON|not a JSON object)|package\.json is (missing|not a JSON object)/.test(
        finding,
      ),
    )
  ) {
    return { code: 'manifest-invalid', exit: 4 };
  }
  if (findings.some((finding) => /: symlink .* -> /.test(finding))) {
    return { code: 'content-symlink', exit: failureExit };
  }
  if (findings.some((finding) => /: not a regular file .* -> /.test(finding))) {
    return { code: 'content-not-regular', exit: failureExit };
  }
  return { code: 'content-mismatch', exit: failureExit };
}

function reportFor({ root, source, cliVersion, failureExit }) {
  const { findings, numbers } = checkContent({ packageRoot: root, cliVersion });
  const ok = findings.length === 0;
  const classified = ok ? null : classifyFindings(findings, failureExit);
  const report = {
    schema: CHECK_SCHEMA,
    status: ok ? 'ok' : 'error',
    source,
    version: cliVersion || null,
    numbers,
    findings,
  };
  if (classified) {
    report.error = {
      code: classified.code,
      message: findings[0],
    };
  }
  return { report, classification: classified };
}

function parseArgs(argv) {
  const opts = {
    check: false,
    root: undefined,
    source: 'installed',
    cliVersion: undefined,
    json: false,
    failureExit: 1,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--check') {
      opts.check = true;
    } else if (arg === '--json') {
      opts.json = true;
    } else if (arg === '--root') {
      opts.root = argv[++i];
    } else if (arg === '--source') {
      opts.source = argv[++i];
    } else if (arg === '--cli-version') {
      opts.cliVersion = argv[++i];
    } else if (arg === '--failure-exit') {
      opts.failureExit = Number.parseInt(argv[++i], 10);
    } else {
      throw new Error(`unknown argument ${arg}`);
    }
  }
  if (!opts.check) throw new Error('--check is required');
  if (opts.root === undefined || opts.root === '') throw new Error('--root is required');
  if (!Number.isInteger(opts.failureExit) || opts.failureExit < 1 || opts.failureExit > 255) {
    throw new Error('--failure-exit must be an integer from 1 to 255');
  }
  return opts;
}

function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (error) {
    console.error(`content-check: ${error?.message ?? String(error)}`);
    process.exit(2);
  }

  const { report, classification } = reportFor(opts);
  if (opts.json) {
    process.stdout.write(`${JSON.stringify(report, null, 2)}\n`);
  } else if (report.status === 'ok') {
    const { docs, examples, files } = report.numbers;
    console.error(
      `docs --check: OK — ${docs} docs, ${examples} examples, ${files} files at ` +
        `${report.version} (source: ${report.source})`,
    );
  } else {
    const { docs, examples, files } = report.numbers;
    console.error(
      `docs --check: FAIL [${classification.code}] — ${report.findings.length} problem(s) ` +
        `(source: ${report.source}; ${docs} docs, ${examples} examples, ${files} files at ` +
        `${report.version ?? 'unknown version'})`,
    );
    for (const finding of report.findings) {
      console.error(`  - ${finding}`);
    }
  }
  process.exit(report.status === 'ok' ? 0 : classification.exit);
}

/**
 * Is this the module node was asked to run? The two spellings are compared as
 * the files they name. Node resolves a main module's symbolic links before
 * `import.meta.url` is formed and leaves `process.argv[1]` as typed, so a
 * package reached through one (`/var/…` on macOS, where the temporary
 * directory lives) would otherwise run nothing at all, and exit 0.
 */
function invokedAsMain() {
  if (!process.argv[1]) return false;
  const typed = fileURLToPath(import.meta.url);
  if (process.argv[1] === typed) return true;
  try {
    return realpathSync(process.argv[1]) === typed;
  } catch {
    return false;
  }
}

if (invokedAsMain()) {
  main();
}
