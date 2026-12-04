import { afterEach, describe, expect, test } from "vitest"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import os from "node:os"

import { pnginePlugin, type PnginePluginOptions } from "../src/index.ts"
import { PngineCompileSupersededError } from "../src/launcher.ts"
import { makeFakeCompiler, type FakeDependency } from "./helpers/fake-compiler.ts"

const tempDirs: string[] = []

function tempDir(prefix = "pngine-cache-"): string {
	const dir = mkdtempSync(join(os.tmpdir(), prefix))
	tempDirs.push(dir)
	return dir
}

function write(root: string, rel: string, data: string | Buffer): string {
	const file = join(root, rel)
	mkdirSync(dirname(file), { recursive: true })
	writeFileSync(file, data)
	return file
}

interface Tree {
	root: string
	input: string
	files: Array<{ kind: string; path: string; rel: string }>
	deps: FakeDependency[]
}

/** A root plus one real file of every input kind the manifest names. */
function tree(): Tree {
	const root = tempDir()
	const deps: FakeDependency[] = [
		{ kind: "document", path: "base.sjon" },
		{ kind: "wgsl-fragment", path: "frag.wgsl" },
		{ kind: "data-blob", path: "blob.bin" },
		{ kind: "wasm", path: "cube.wasm" },
		{ kind: "package-fragment", path: "node_modules/@example/base/wgsl/base.wgsl" },
		{ kind: "package-fragment", path: "node_modules/@example/base/pngine.package.json" },
	]
	write(root, "main.sjon", "(define :name N :value 4)\n")
	write(root, "base.sjon", "(define :name M :value 8)\n")
	write(root, "frag.wgsl", "fn frag_value() -> f32 { return 0.5; }\n")
	write(root, "blob.bin", Buffer.alloc(16, 0))
	write(root, "cube.wasm", Buffer.from([0x00, 0x61, 0x73, 0x6d, 1, 2, 3, 4]))
	write(root, "node_modules/@example/base/wgsl/base.wgsl", "fn pkg_value() -> f32 { return 0.25; }\n")
	write(root, "node_modules/@example/base/pngine.package.json", "{\"format\":1}\n")
	return {
		root,
		input: join(root, "main.sjon"),
		files: [{ kind: "sjon-root", path: join(root, "main.sjon"), rel: "main.sjon" }, ...deps.map((d) => ({
			kind: d.kind,
			path: join(root, d.path),
			rel: d.path,
		}))],
		deps,
	}
}

function buildFor(bin: string, compileOptions: PnginePluginOptions["compileOptions"]) {
	const [, build] = pnginePlugin({
		compile: true,
		pngineBin: bin,
		compileOptions,
	}) as [unknown, any]
	return build
}

function makeContext() {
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

function rawLoad(build: any, input: string, ctx: ReturnType<typeof makeContext>): Promise<string> | string {
	const id = build.resolveId(`${input}?png`)
	return build.load.call(ctx, id)
}

function dataUrlBytes(code: string): Buffer {
	const base64 = /base64,([^"]+)"/.exec(code)?.[1]
	if (!base64) throw new Error(`load() did not return a data URL: ${code.slice(0, 80)}`)
	return Buffer.from(base64, "base64")
}

function marker(code: string): string {
	return dataUrlBytes(code).toString()
}

function counter(file: string): number {
	return Number(existsSync(file) ? readFileSync(file, "utf8") : "0")
}

function compileRecords(log: string): string[][] {
	if (!existsSync(log)) return []
	return readFileSync(log, "utf8")
		.split("\n")
		.filter(Boolean)
		.map((line) => line.split("\0").filter(Boolean))
}

function touch(file: string, when: Date): void {
	utimesSync(file, when, when)
}

function serverFor(build: any, root: string) {
	const id = build.resolveId(`${root}?png`)
	const importer = { id: join(root, "importer.js") }
	const module = { id, importers: [importer] }
	const invalidated: string[] = []
	const added: string[] = []
	const server = {
		watcher: {
			add(file: string) {
				added.push(file)
			},
			unwatch() {},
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
	return { id, importer, module, invalidated, added, server }
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

describe("content-hash cache keys", () => {
	test("same content with a changed mtime is a hit: touching every input does not recompile", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const build = buildFor(fake.bin, { embed: true, minify: false })
		const ctx = makeContext()

		const first = marker(await rawLoad(build, t.input, ctx))
		expect(first).toBe("PNGDATA-1")

		const later = new Date(Date.now() + 60_000)
		for (const file of t.files) touch(file.path, later)

		const second = marker(await rawLoad(build, t.input, ctx))
		expect(second).toBe(first)
		expect(counter(fake.counter)).toBe(1)
		expect(compileRecords(fake.argvLog)).toHaveLength(1)
	})

	test("changed content with a preserved mtime is a miss", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const build = buildFor(fake.bin, { embed: true, minify: false })
		const ctx = makeContext()
		await rawLoad(build, t.input, ctx)

		const frag = join(t.root, "frag.wgsl")
		const before = statSync(frag)
		writeFileSync(frag, "fn frag_value() -> f32 { return 0.6; }\n")
		utimesSync(frag, before.atime, before.mtime)

		const second = marker(await rawLoad(build, t.input, ctx))
		expect(second).toBe("PNGDATA-2")
		expect(counter(fake.counter)).toBe(2)
	})

	test("a dependency replaced with same length and same mtime is a miss", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const build = buildFor(fake.bin, { embed: true, minify: false })
		const ctx = makeContext()
		await rawLoad(build, t.input, ctx)

		const blob = join(t.root, "blob.bin")
		const before = statSync(blob)
		const replacement = Buffer.alloc(16, 0x7f)
		expect(replacement.length).toBe(before.size)
		writeFileSync(blob, replacement)
		utimesSync(blob, before.atime, before.mtime)

		const second = marker(await rawLoad(build, t.input, ctx))
		expect(second).toBe("PNGDATA-2")
		expect(counter(fake.counter)).toBe(2)
	})

	test("a compiler version change is a miss even when every input is byte-identical", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps, "1.0.0")
		const build = buildFor(fake.bin, { embed: true, minify: false })
		const ctx = makeContext()
		await rawLoad(build, t.input, ctx)

		// The compiler is replaced in place: its stat identity changes, the
		// version probe answers a new version, and the cached output must not win.
		writeFileSync(fake.versionFile, "2.0.0")
		writeFileSync(fake.bin, readFileSync(fake.bin, "utf8") + "\n// replaced compiler\n")

		const second = marker(await rawLoad(build, t.input, ctx))
		expect(second).toBe("PNGDATA-2")
		expect(counter(fake.counter)).toBe(2)
	})

	test("an option change with identical inputs misses; a repeat of the new options hits", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const firstBuild = buildFor(fake.bin, { embed: true, minify: false })
		const secondBuild = buildFor(fake.bin, { embed: true, minify: true })
		const ctx = makeContext()

		const first = marker(await rawLoad(firstBuild, t.input, ctx))
		const second = marker(await rawLoad(secondBuild, t.input, ctx))
		const repeat = marker(await rawLoad(secondBuild, t.input, ctx))

		expect(first).toBe("PNGDATA-1")
		expect(second).toBe("PNGDATA-2")
		expect(repeat).toBe("PNGDATA-2")
		expect(counter(fake.counter)).toBe(2)
		expect(compileRecords(fake.argvLog)).toHaveLength(2)
	})

	test("a superseded compile never resurrects the older entry after two rapid edits", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const build = buildFor(fake.bin, { embed: true, minify: false })
		const ctx = makeContext()
		const { server } = serverFor(build, t.input)

		writeFileSync(t.input, "SLOW\n")
		const first = rawLoad(build, t.input, ctx)
		const firstSettled = first instanceof Promise ? first.catch((err: Error) => err) : first
		const deadline = Date.now() + 3000
		while (!existsSync(fake.startedLog) && Date.now() < deadline) {
			await new Promise((resolve) => setTimeout(resolve, 10))
		}
		expect(existsSync(fake.startedLog)).toBe(true)

		writeFileSync(t.input, "FAST\n")
		await build.handleHotUpdate({ file: t.input, server })

		const second = marker(await rawLoad(build, t.input, ctx))
		expect(second).toBe("NEW")
		await expect(firstSettled).resolves.toBeInstanceOf(PngineCompileSupersededError)

		// The old child's result, if it ever arrives, cannot replace the cache:
		// a later load is still the newer snapshot and spawns no fourth compile.
		await new Promise((resolve) => setTimeout(resolve, 450))
		const third = marker(await rawLoad(build, t.input, ctx))
		expect(third).toBe("NEW")
		expect(counter(fake.counter)).toBe(2)
	})
})
