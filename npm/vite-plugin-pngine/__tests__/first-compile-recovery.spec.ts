/**
 * First-compile recovery: a root whose first compile fails because a file it
 * names does not exist yet.
 *
 * The plugin used to learn a root's dependencies from a successful manifest
 * alone. A first build that named a shader not yet written therefore had
 * nothing to watch: the shader could appear and nothing rebuilt, until the
 * page was reloaded by hand. The failed-attempt record (`--json`) names the
 * path the compile tried, and `watchChange` hears the file's creation.
 *
 * The hooks are driven the way Vite 7.3 drives them: `watchChange` for a
 * create or delete, `handleHotUpdate` for the edit the plugin announces.
 * One test runs against the real CLI; the rest use stand-in compilers, so they
 * run wherever the plugin's own dependencies do.
 */

import { afterEach, describe, expect, test } from "vitest"
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"
import os from "node:os"

import { pnginePlugin } from "../src/index.ts"
import { compileArgs } from "../src/launcher.ts"
import { parseFailedAttempt } from "../src/manifest.ts"

const CLI = fileURLToPath(new URL("../../../zig-out/bin/pngine", import.meta.url))
const EXAMPLES = fileURLToPath(new URL("../../../examples", import.meta.url))
const cliBuilt = existsSync(CLI)
const tempDirs: string[] = []

/**
 * The real path: the CLI absolutises against the kernel's cwd, which on macOS
 * is the physical directory (`/private/var/…`) where `os.tmpdir()` says
 * `/var/…`, and a path the record names must equal the path the test built.
 */
function tempDir(prefix = "pngine-first-compile-"): string {
	const dir = realpathSync(mkdtempSync(join(os.tmpdir(), prefix)))
	tempDirs.push(dir)
	return dir
}

function write(root: string, rel: string, data: string | Buffer): string {
	const file = join(root, rel)
	mkdirSync(dirname(file), { recursive: true })
	writeFileSync(file, data)
	return file
}

function context() {
	const watched: string[] = []
	return {
		watched,
		addWatchFile(file: string) {
			watched.push(file)
		},
		error(input: string | { message: string; id?: string; loc?: unknown }) {
			if (typeof input === "string") throw new Error(input)
			throw Object.assign(new Error(input.message), { id: input.id, loc: input.loc })
		},
	}
}

function dataUrlBytes(code: string): Buffer {
	const base64 = /base64,([^"]+)"/.exec(code)?.[1]
	if (!base64) throw new Error(`load() did not return a data URL: ${code.slice(0, 80)}`)
	return Buffer.from(base64, "base64")
}

/** One root, one importer, and the events the plugin hands back to Vite's watcher. */
function devServerFor(build: any, root: string) {
	const id = build.resolveId(`${root}?png`)
	const importer = { id: join(root, "importer.js") }
	const module = { id, importers: [importer] }
	const invalidated: string[] = []
	const added: string[] = []
	const events: Array<[string, string]> = []
	const server = {
		middlewares: { use() {} },
		watcher: {
			add(file: string) {
				added.push(file)
			},
			unwatch() {},
			on() {},
			emit(event: string, file: string) {
				events.push([event, file])
				return true
			},
		},
		moduleGraph: {
			getModuleById(candidate: string) {
				return candidate === id ? module : undefined
			},
			invalidateModule(mod: { id: string }) {
				invalidated.push(mod.id)
			},
		},
	}
	return { id, invalidated, added, events, server }
}

function plugin(pngineBin: string) {
	const [config, build] = pnginePlugin({
		compile: true,
		pngineBin,
		compileOptions: { embed: true, minify: false },
	}) as [any, any]
	return { config, build }
}

async function loadOf(build: any, input: string, ctx: ReturnType<typeof context>) {
	return build.load.call(ctx, build.resolveId(`${input}?png`))
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

// ---------------------------------------------------------------------------
// A stand-in CLI that speaks the failed-attempt record
// ---------------------------------------------------------------------------

const SHA = "c".repeat(64)

/** A record in the CLI's own `--manifest` failure shape: the root was read, one fragment was tried. */
function record(root: string, missing: string, compilerVersion = "4.5.0"): string {
	return (
		JSON.stringify({
			version: 1,
			status: "failed",
			compilerVersion,
			root,
			options: { embedExecutor: true, minifyShaders: false, validateShaders: true, executorsDir: null },
			optionsHash: SHA,
			read: [{ kind: "sjon-root", path: root, displayPath: "main.sjon", sha256: SHA, size: 1 }],
			unresolved: [
				{
					kind: "wgsl-fragment",
					path: missing,
					displayPath: "lib/missing.wgsl",
					code: "file_not_found",
					referrer: { path: root, displayPath: "main.sjon", line: 1, column: 11 },
				},
			],
			error: "EmitError",
		}) + "\n"
	)
}

/**
 * A `pngine` whose behaviour is a file: `ok` compiles and writes a manifest,
 * `fail` fails printing the `--manifest` attempt record, `silent` fails without
 * a record. Every spawn appends its argv.
 */
function makeStandIn(stateDir: string, missing: string): { bin: string; log: string; mode: (text: string) => void } {
	mkdirSync(stateDir, { recursive: true })
	const bin = join(stateDir, "fake-pngine")
	const log = join(stateDir, "argv.log")
	const modeFile = join(stateDir, "mode")
	writeFileSync(modeFile, "ok")
	writeFileSync(
		bin,
		`#!/usr/bin/env node
const fs = require("node:fs")
const path = require("node:path")
const crypto = require("node:crypto")
const here = __dirname
const argv = process.argv.slice(2)
if (argv.includes("--version")) { process.stdout.write("pngine 4.5.0\\n"); process.exit(0) }
fs.appendFileSync(path.join(here, "argv.log"), argv.map((arg) => arg + "\\0").join("") + "\\n")
const mode = fs.readFileSync(path.join(here, "mode"), "utf8").trim()
const input = argv[0]
const manifestAt = argv.indexOf("--manifest")
if (mode === "fail" || mode === "silent") {
  process.stderr.write("error: cannot read './lib/missing.wgsl': no such file\\nError: compilation failed: error.ValidationError\\n")
  if (mode !== "silent" && manifestAt >= 0) process.stdout.write(fs.readFileSync(path.join(here, "record.json"), "utf8"))
  process.exit(3)
}
const rootBytes = fs.readFileSync(input)
const out = Buffer.from("PNGDATA-" + rootBytes.toString("utf8").trim().length)
if (manifestAt >= 0) {
  const project = path.dirname(input)
  const lib = path.join(project, "lib")
  const row = (kind, file, displayPath) => {
    const bytes = fs.readFileSync(file)
    return { kind, path: file, displayPath, sha256: crypto.createHash("sha256").update(bytes).digest("hex"), size: bytes.length }
  }
  const inputs = [row("sjon-root", input, "main.sjon")]
  for (const name of fs.existsSync(lib) ? fs.readdirSync(lib).sort() : []) {
    inputs.push(row("wgsl-fragment", path.join(lib, name), "lib/" + name))
  }
  fs.writeFileSync(argv[manifestAt + 1], JSON.stringify({
    version: 1,
    compilerVersion: "4.5.0",
    root: input,
    options: { embedExecutor: true, minifyShaders: false, validateShaders: true, executorsDir: null },
    optionsHash: "a".repeat(64),
    inputs,
    output: { path: null, sha256: "d".repeat(64), size: out.length },
  }))
}
process.stdout.write(out)
`,
		{ mode: 0o755 },
	)
	writeFileSync(join(stateDir, "record.json"), record(join(stateDir, "..", "main.sjon"), missing))
	return { bin, log, mode: (text: string) => void writeFileSync(modeFile, text) }
}

function spawns(log: string): string[][] {
	if (!existsSync(log)) return []
	return readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => line.split("\0").filter(Boolean))
}

// ---------------------------------------------------------------------------
// The record and the flag
// ---------------------------------------------------------------------------

describe("the failed-attempt record", () => {
	test("null when stdout is not one: an older CLI, or another object", () => {
		expect(parseFailedAttempt("")).toBeNull()
		expect(parseFailedAttempt("not json")).toBeNull()
		expect(parseFailedAttempt('{"status":"error","render":{"submitted":false}}')).toBeNull()
		// The no-backend `--frame` refusal is an error object of its own.
		expect(parseFailedAttempt(JSON.stringify({ status: "error", message: "headless-backend-unavailable" }))).toBeNull()
	})

	test("what it read and what it tried, once it claims to be a record", () => {
		const root = "/p/main.sjon"
		const missing = "/p/lib/missing.wgsl"
		const attempt = parseFailedAttempt(record(root, missing))
		expect(attempt).not.toBeNull()
		expect(attempt?.version).toBe(1)
		expect(attempt?.compilerVersion).toBe("4.5.0")
		expect(attempt?.read.map((input) => [input.kind, input.path])).toEqual([["sjon-root", root]])
		expect(attempt?.unresolved).toEqual([
			{
				kind: "wgsl-fragment",
				path: missing,
				displayPath: "lib/missing.wgsl",
				code: "file_not_found",
			},
		])
	})

	test("a path the plugin cannot wait for is refused, not dropped", () => {
		const relative = JSON.parse(record("/p/main.sjon", "/p/lib/missing.wgsl"))
		relative.unresolved[0].path = "lib/missing.wgsl"
		expect(() => parseFailedAttempt(JSON.stringify(relative))).toThrow(/not an absolute path/)

		const versioned = JSON.parse(record("/p/main.sjon", "/p/lib/missing.wgsl"))
		versioned.version = 2
		expect(() => parseFailedAttempt(JSON.stringify(versioned))).toThrow(/unsupported attempt version 2/)

		const hashed = JSON.parse(record("/p/main.sjon", "/p/lib/missing.wgsl"))
		hashed.read[0].sha256 = "nope"
		expect(() => parseFailedAttempt(JSON.stringify(hashed))).toThrow(/sha256 is not a SHA-256/)
	})

	test("manifest path is passed when supplied and no extra flag is added", () => {
		expect(compileArgs("/p/main.sjon", {}, "/tmp/m.json")).toEqual(["/p/main.sjon", "-o", "-", "--manifest", "/tmp/m.json"])
		expect(compileArgs("/p/main.sjon", {})).toEqual(["/p/main.sjon", "-o", "-"])
	})
})

// ---------------------------------------------------------------------------
// The plugin's behaviour, with the stand-in CLI
// ---------------------------------------------------------------------------

describe("a first compile that fails on a file not yet written", () => {
	test("the compile asks for the record, the root waits for the path it names, and the creation rebuilds it", async () => {
		const root = tempDir()
		const input = write(root, "main.sjon", "(show)\n")
		const missing = join(root, "lib", "missing.wgsl")
		const fake = makeStandIn(join(root, "cli"), missing)
		fake.mode("fail")
		const { config, build } = plugin(fake.bin)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		await expect(loadOf(build, input, ctx)).rejects.toThrow(/cannot read '\.\/lib\/missing\.wgsl'/)
		// The attempt's own input and the path it tried are the root's dependencies now.
		expect(ctx.watched).toContain(input)
		expect(ctx.watched).toContain(missing)
		expect(dev.added).toContain(missing)

		// Vite reports the creation to `watchChange`; the plugin answers with an
		// edit of the root, which Vite delivers to `handleHotUpdate`.
		fake.mode("ok")
		write(root, "lib/missing.wgsl", "fn level() -> f32 { return 0.5; }\n")
		await build.watchChange(missing, { event: "create" })
		expect(dev.events).toEqual([["change", input]])
		const hot = await build.handleHotUpdate({ file: input, server: dev.server })
		expect(hot).toBeTruthy()
		expect(dev.invalidated).toEqual([dev.id])

		expect(dataUrlBytes(await loadOf(build, input, ctx)).toString()).toBe("PNGDATA-6")
		// Every spawn of the plugin passed --manifest.
		expect(spawns(fake.log).every((argv) => argv.includes("--manifest"))).toBe(true)
	})

	test("a file nobody reads appearing beside the show announces nothing", async () => {
		const root = tempDir()
		const input = write(root, "main.sjon", "(show)\n")
		const missing = join(root, "lib", "missing.wgsl")
		const fake = makeStandIn(join(root, "cli"), missing)
		const { config, build } = plugin(fake.bin)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		const first = await loadOf(build, input, ctx)
		const trace = write(root, "tmp/profile-trace.json", '{"passes":[]}')
		await build.watchChange(trace, { event: "create" })
		expect(dev.events).toEqual([])
		expect(await build.handleHotUpdate({ file: trace, server: dev.server })).toBeUndefined()

		// A failed attempt waits for its path alone: a sibling is not it.
		fake.mode("fail")
		await write(root, "main.sjon", "(show :needs ./lib/missing.wgsl)\n")
		await expect(loadOf(build, input, ctx)).rejects.toThrow(/cannot read/)
		const sibling = write(root, "lib/sibling.wgsl", "fn other() -> f32 { return 1.0; }\n")
		dev.events.length = 0
		await build.watchChange(sibling, { event: "create" })
		expect(dev.events).toEqual([])
		expect(spawns(fake.log)).toHaveLength(2)
	})

	test("an input deleted after a good compile is reported, and its return restores the same artifact", async () => {
		const root = tempDir()
		const input = write(root, "main.sjon", "(show)\n")
		// Read by the first compile, so the manifest names it.
		const fragment = write(root, "lib/present.wgsl", "fn level() -> f32 { return 0.5; }\n")
		const fake = makeStandIn(join(root, "cli"), join(root, "lib", "missing.wgsl"))
		const { config, build } = plugin(fake.bin)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		const first = await loadOf(build, input, ctx)
		fake.mode("fail")
		rmSync(fragment)

		await build.watchChange(fragment, { event: "delete" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()
		await expect(loadOf(build, input, ctx)).rejects.toThrow(/cannot read/)

		fake.mode("ok")
		write(root, "lib/present.wgsl", "fn level() -> f32 { return 0.5; }\n")
		dev.events.length = 0
		await build.watchChange(fragment, { event: "create" })
		expect(dev.events).toEqual([])
		expect(await loadOf(build, input, ctx)).toBe(first)
	})

	test("an appearance of a file the root already reads is announced, and answered from the cache", async () => {
		const root = tempDir()
		const input = write(root, "main.sjon", "(show)\n")
		const fragment = write(root, "lib/present.wgsl", "fn level() -> f32 { return 0.5; }\n")
		const fake = makeStandIn(join(root, "cli"), join(root, "lib", "missing.wgsl"))
		const { config, build } = plugin(fake.bin)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		const first = await loadOf(build, input, ctx)
		expect(spawns(fake.log)).toHaveLength(1)

		// macOS reports an edit inside a watched directory as a rename, which the
		// fallback watcher for node_modules reads as an appearance.
		await build.watchChange(fragment, { event: "create" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()
		expect(await loadOf(build, input, ctx)).toBe(first)
		expect(spawns(fake.log)).toHaveLength(1)
	})

	test("a CLI without the record reports its error and the root waits for nothing", async () => {
		const root = tempDir()
		const input = write(root, "main.sjon", "(show)\n")
		const missing = join(root, "lib", "missing.wgsl")
		const fake = makeStandIn(join(root, "cli"), missing)
		fake.mode("silent")
		const { config, build } = plugin(fake.bin)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		await expect(loadOf(build, input, ctx)).rejects.toThrow(/cannot read '\.\/lib\/missing\.wgsl'/)
		// Only the root itself is known to be this root's; the path it misses is not.
		expect(ctx.watched).toEqual([input])
		dev.events.length = 0
		await build.watchChange(missing, { event: "create" })
		expect(dev.events).toEqual([])

		// An edit of the root is still an edit of a module Vite knows.
		fake.mode("ok")
		await write(root, "main.sjon", "(show :edited)\n")
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()
		expect(dataUrlBytes(await loadOf(build, input, ctx)).toString()).toBe("PNGDATA-14")
	})
})

// ---------------------------------------------------------------------------
// The real CLI
// ---------------------------------------------------------------------------

describe.skipIf(!cliBuilt)("first-compile recovery with the real CLI", () => {
	function project(prefix: string) {
		const root = tempDir(prefix)
		cpSync(join(EXAMPLES, "test_wgsl_file.sjon"), join(root, "main.sjon"))
		cpSync(join(EXAMPLES, "lib"), join(root, "lib"), { recursive: true })
		return { root, input: join(root, "main.sjon"), fragment: join(root, "lib/test_wgsl_lib.wgsl") }
	}

	test("a shader not yet written is waited for by its path, and writing it produces the artifact", async () => {
		const { root, input, fragment } = project("pngine-first-compile-real-")
		const source = readFileSync(input, "utf8")
		rmSync(fragment)
		const { config, build } = plugin(CLI)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		let failure: any
		try {
			await loadOf(build, input, ctx)
		} catch (err) {
			failure = err
		}
		expect(failure).toBeInstanceOf(Error)
		expect(failure.message).toContain("test_wgsl_lib.wgsl")
		// The record named the fragment as the path to wait for, and the root as read.
		expect(ctx.watched).toContain(fragment)
		expect(ctx.watched).toContain(input)
		expect(dev.added).toContain(fragment)

		writeFileSync(fragment, readFileSync(join(EXAMPLES, "lib/test_wgsl_lib.wgsl")))
		await build.watchChange(fragment, { event: "create" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()
		expect(dev.invalidated).toContain(dev.id)

		const bytes = dataUrlBytes(await loadOf(build, input, ctx))
		expect(bytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")

		// An appearance of a file the root reads is announced as well: it is a
		// recreate, or an edit macOS reports as a rename. The next load then
		// proves it was nothing, from the cache, without compiling again.
		dev.events.length = 0
		await build.watchChange(fragment, { event: "create" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: fragment, server: dev.server })).toBeTruthy()
		expect(dataUrlBytes(await loadOf(build, input, ctx)).equals(bytes)).toBe(true)
		expect(source).toContain("test_wgsl_lib")
	})

	test("a fragment deleted after a good compile is reported, and recreated it restores the same bytes", async () => {
		const { root, input, fragment } = project("pngine-first-compile-delete-")
		const { config, build } = plugin(CLI)
		const ctx = context()
		const dev = devServerFor(build, input)
		config.configureServer(dev.server)

		const first = dataUrlBytes(await loadOf(build, input, ctx))
		const kept = readFileSync(fragment)
		rmSync(fragment)

		await build.watchChange(fragment, { event: "delete" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()

		let failure: any
		try {
			await loadOf(build, input, ctx)
		} catch (err) {
			failure = err
		}
		expect(failure?.message).toContain("test_wgsl_lib.wgsl")

		writeFileSync(fragment, kept)
		dev.events.length = 0
		await build.watchChange(fragment, { event: "create" })
		expect(dev.events).toEqual([["change", input]])
		expect(await build.handleHotUpdate({ file: input, server: dev.server })).toBeTruthy()
		expect(dataUrlBytes(await loadOf(build, input, ctx)).equals(first)).toBe(true)
	})
})
