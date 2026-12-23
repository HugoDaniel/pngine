import { afterEach, describe, expect, test } from "vitest"
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import os from "node:os"

import { pnginePlugin, type PnginePluginOptions } from "../src/index.ts"
import { makeFakeCompiler, type FakeDependency } from "./helpers/fake-compiler.ts"

const tempDirs: string[] = []

// The real path, so a path this file builds equals the one the compile reports.
function tempDir(prefix = "pngine-watch-"): string {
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

interface Tree {
	root: string
	input: string
	files: Array<{ kind: string; path: string }>
	deps: FakeDependency[]
}

/** One real file of each input kind the compile manifest names. */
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
		files: [{ kind: "sjon-root", path: join(root, "main.sjon") }, ...deps.map((d) => ({
			kind: d.kind,
			path: join(root, d.path),
		}))],
		deps,
	}
}

function pluginFor(bin: string, compileOptions: PnginePluginOptions["compileOptions"]) {
	const [config, build] = pnginePlugin({
		compile: true,
		pngineBin: bin,
		compileOptions,
	}) as [any, any]
	return { config, build }
}

function context() {
	const watched: string[] = []
	return {
		watched,
		addWatchFile(file: string) {
			watched.push(file)
		},
		error(input: string | { message: string }) {
			throw new Error(typeof input === "string" ? input : input.message)
		},
	}
}

function rawLoad(build: any, input: string, ctx: ReturnType<typeof context>): Promise<string> | string {
	const id = build.resolveId(`${input}?png`)
	return build.load.call(ctx, id)
}

function marker(code: string): string {
	const base64 = /base64,([^"]+)"/.exec(code)?.[1]
	if (!base64) throw new Error(`load() did not return a data URL: ${code.slice(0, 80)}`)
	return Buffer.from(base64, "base64").toString()
}

function counter(file: string): number {
	return Number(existsSync(file) ? readFileSync(file, "utf8") : "0")
}

function serverFor(build: any, root: string) {
	const id = build.resolveId(`${root}?png`)
	const importer = { id: join(root, "importer.js") }
	const module = { id, importers: [importer] }
	const invalidated: string[] = []
	const added: string[] = []
	const events: Array<[string, string]> = []
	const listeners = new Map<string, Set<(file: string) => void>>()
	const server = {
		middlewares: {
			use() {},
		},
		watcher: {
			add(file: string) {
				added.push(file)
			},
			unwatch() {},
			on(event: string, fn: (file: string) => void) {
				let set = listeners.get(event)
				if (set === undefined) {
					set = new Set()
					listeners.set(event, set)
				}
				set.add(fn)
			},
			emit(event: string, file: string) {
				events.push([event, file])
				for (const fn of listeners.get(event) ?? []) fn(file)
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
	return { id, importer, module, invalidated, added, events, server }
}

function waitFor(predicate: () => boolean, timeoutMs = 3000): Promise<boolean> {
	const started = Date.now()
	return new Promise((resolve) => {
		const poll = () => {
			if (predicate()) return resolve(true)
			if (Date.now() - started > timeoutMs) return resolve(false)
			setTimeout(poll, 10)
		}
		poll()
	})
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

describe("watch graph over the compile manifest", () => {
	test("registers every input kind and recompiles after a real edit of each", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const { config, build } = pluginFor(fake.bin, { embed: true, minify: false })
		const ctx = context()
		const fakeServer = serverFor(build, t.input)
		config.configureServer(fakeServer.server)

		expect(marker(await rawLoad(build, t.input, ctx))).toBe("PNGDATA-1")
		for (const file of t.files) {
			expect(ctx.watched).toContain(file.path)
			expect(fakeServer.added).toContain(file.path)
		}

		let previous = counter(fake.counter)
		for (const file of t.files) {
			fakeServer.invalidated.length = 0
			const current = readFileSync(file.path)
			const edited = Buffer.concat([current, Buffer.from(`\n; edit ${file.kind}\n`)])
			writeFileSync(file.path, edited)

			const result = await build.handleHotUpdate({ file: file.path, server: fakeServer.server })
			expect(result, `${file.kind} should invalidate its root`).toBeTruthy()
			expect(fakeServer.invalidated, `${file.kind} should invalidate the virtual module`).toContain(fakeServer.id)

			const code = await rawLoad(build, t.input, ctx)
			previous += 1
			expect(marker(code), `${file.kind} should recompile`).toBe(`PNGDATA-${previous}`)
			expect(counter(fake.counter)).toBe(previous)
		}
	})

	test("a package fragment under node_modules re-enters Vite's ignored watcher path", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const { config, build } = pluginFor(fake.bin, { embed: true, minify: false })
		const ctx = context()
		const fakeServer = serverFor(build, t.input)
		config.configureServer(fakeServer.server)

		expect(marker(await rawLoad(build, t.input, ctx))).toBe("PNGDATA-1")
		const fragment = join(t.root, "node_modules/@example/base/wgsl/base.wgsl")

		// Vite's own watcher ignores node_modules; the fallback re-enters through
		// `watcher.emit`, so these stand in for Vite's own listeners: a `change`
		// is an edit, an `add` or `unlink` reaches the plugin's `watchChange`.
		const server = fakeServer.server
		fakeServer.server.watcher.on("change", (file) => {
			void build.handleHotUpdate({ file, server })
		})
		fakeServer.server.watcher.on("add", (file) => {
			void build.watchChange(file, { event: "create" })
		})
		fakeServer.server.watcher.on("unlink", (file) => {
			void build.watchChange(file, { event: "delete" })
		})

		// The platform arms a directory's native watcher in its own time (on
		// macOS, on another thread), so an edit made in the same instant the
		// watcher is created can fall before it. The edit is repeated until the
		// watcher has heard one.
		for (let attempt = 0; attempt < 12 && !fakeServer.invalidated.includes(fakeServer.id); attempt += 1) {
			appendFileSync(fragment, "\n; package edit\n")
			await waitFor(() => fakeServer.invalidated.includes(fakeServer.id), 250)
		}
		expect(fakeServer.invalidated.includes(fakeServer.id)).toBe(true)

		expect(marker(await rawLoad(build, t.input, ctx))).toBe("PNGDATA-2")
		expect(counter(fake.counter)).toBe(2)
	})

	test("editing an unrelated file in the same directory invalidates nothing", async () => {
		const t = tree()
		const fake = makeFakeCompiler(t.root, t.deps)
		const { config, build } = pluginFor(fake.bin, { embed: true, minify: false })
		const ctx = context()
		const fakeServer = serverFor(build, t.input)
		config.configureServer(fakeServer.server)

		const first = marker(await rawLoad(build, t.input, ctx))
		expect(first).toBe("PNGDATA-1")
		expect(counter(fake.counter)).toBe(1)

		const unrelated = write(t.root, "unrelated.txt", "not an input\n")
		const beforeWatched = [...ctx.watched]
		fakeServer.invalidated.length = 0
		const result = await build.handleHotUpdate({ file: unrelated, server: fakeServer.server })

		expect(result).toBeUndefined()
		expect(fakeServer.invalidated).toEqual([])
		expect(ctx.watched).toEqual(beforeWatched)
		expect(marker(await rawLoad(build, t.input, ctx))).toBe(first)
		expect(counter(fake.counter)).toBe(1)
	})
})
