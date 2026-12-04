import { chmodSync, mkdirSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"

export interface FakeDependency {
	kind: string
	/** Path relative to the compiler's state directory (or absolute). */
	path: string
	displayPath?: string
}

export interface FakeCompiler {
	bin: string
	counter: string
	versionFile: string
	depsFile: string
	argvLog: string
	startedLog: string
}

/**
 * A stand-in `pngine` for cache/watch tests. It speaks the two surfaces the
 * plugin uses: `--version` (the compiler-version cache component) and the
 * render argv with `--manifest <path>`. A compile appends one NUL-separated
 * argv record, increments a counter, writes a manifest describing the current
 * bytes of every listed dependency, and prints a marker. When the root text
 * contains SLOW it sleeps first; FAST selects a distinguishable marker.
 */
export function makeFakeCompiler(stateDir: string, deps: FakeDependency[], version = "1.0.0"): FakeCompiler {
	mkdirSync(stateDir, { recursive: true })
	const bin = join(stateDir, "fake-pngine")
	const counter = join(stateDir, "counter")
	const versionFile = join(stateDir, "version")
	const depsFile = join(stateDir, "deps.json")
	const argvLog = join(stateDir, "argv.log")
	const startedLog = join(stateDir, "started.log")

	writeFileSync(versionFile, version)
	writeFileSync(depsFile, JSON.stringify(deps))
	writeFileSync(
		bin,
		`#!/usr/bin/env node
const fs = require("node:fs")
const crypto = require("node:crypto")
const path = require("node:path")
const here = __dirname
const argv = process.argv.slice(2)

if (argv.includes("--version")) {
  process.stdout.write("pngine " + fs.readFileSync(path.join(here, "version"), "utf8").trim() + "\\n")
  process.exit(0)
}

const manifestAt = argv.indexOf("--manifest")
const manifestPath = manifestAt >= 0 ? argv[manifestAt + 1] : null
const input = argv.find((arg, i) => !arg.startsWith("-") && arg !== manifestPath)
if (!input) {
  process.stderr.write("fake compiler: no input\\n")
  process.exit(2)
}

fs.appendFileSync(path.join(here, "argv.log"), argv.map((arg) => arg + "\\0").join("") + "\\n")
const n = Number((fs.existsSync(path.join(here, "counter")) ? fs.readFileSync(path.join(here, "counter"), "utf8") : "0")) + 1
fs.writeFileSync(path.join(here, "counter"), String(n))

const rootText = fs.readFileSync(input, "utf8")
if (rootText.includes("SLOW")) {
  fs.writeFileSync(path.join(here, "started.log"), String(n))
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 350)
}

function hash(bytes) {
  return crypto.createHash("sha256").update(bytes).digest("hex")
}

const deps = JSON.parse(fs.readFileSync(path.join(here, "deps.json"), "utf8"))
const inputs = []
const push = (kind, file, displayPath) => {
  const bytes = fs.readFileSync(file)
  inputs.push({ kind, path: path.resolve(file), displayPath, sha256: hash(bytes), size: bytes.length })
}
push("sjon-root", input, input)
for (const dep of deps) {
  const file = path.resolve(here, dep.path)
  push(dep.kind, file, dep.displayPath === undefined ? path.basename(file) : dep.displayPath)
}

if (manifestPath) {
  const marker = rootText.includes("SLOW") ? "OLD" : rootText.includes("FAST") ? "NEW" : "PNGDATA-" + n
  const out = Buffer.from(marker)
  fs.writeFileSync(manifestPath, JSON.stringify({
    version: 1,
    compilerVersion: fs.readFileSync(path.join(here, "version"), "utf8").trim(),
    root: path.resolve(input),
    options: { embedExecutor: !argv.includes("--no-executor"), minifyShaders: argv.includes("--minify"), validateShaders: !argv.includes("--no-validate"), executorsDir: null },
    optionsHash: "a".repeat(64),
    inputs,
    output: { path: null, sha256: hash(out), size: out.length },
  }))
}

process.stdout.write(rootText.includes("SLOW") ? "OLD" : rootText.includes("FAST") ? "NEW" : "PNGDATA-" + n)
`,
		{ mode: 0o755 },
	)
	chmodSync(bin, 0o755)
	mkdirSync(dirname(bin), { recursive: true })
	return { bin, counter, versionFile, depsFile, argvLog, startedLog }
}
