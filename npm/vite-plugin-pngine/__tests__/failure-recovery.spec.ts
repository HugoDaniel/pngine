import { afterEach, describe, expect, test } from "vitest"
import {
	cpSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	readdirSync,
	rmSync,
	writeFileSync,
} from "node:fs"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import os from "node:os"

import { pnginePlugin } from "../src/index.ts"

const CLI = fileURLToPath(new URL("../../../zig-out/bin/pngine", import.meta.url))
const EXAMPLES = fileURLToPath(new URL("../../../examples", import.meta.url))
const cliBuilt = existsSync(CLI)
const tempDirs: string[] = []

function tempDir(prefix = "pngine-recovery-"): string {
	const dir = mkdtempSync(join(os.tmpdir(), prefix))
	tempDirs.push(dir)
	return dir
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

function serverFor(build: any, root: string) {
	const id = build.resolveId(`${root}?png`)
	const importer = { id: join(root, "importer.js") }
	const module = { id, importers: [importer] }
	const invalidated: string[] = []
	return {
		id,
		imported: importer,
		invalidated,
		server: {
			watcher: { add() {}, unwatch() {} },
			moduleGraph: {
				getModuleById(candidate: string) {
					return candidate === id ? module : undefined
				},
				invalidateModule(mod: { id: string }) {
					invalidated.push(mod.id)
				},
			},
		},
	}
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

describe.skipIf(!cliBuilt)("transitive failure and recovery with the real CLI", () => {
	test("a fragment syntax error names the fragment, and fixing it produces the new artifact", async () => {
		const root = tempDir()
		cpSync(join(EXAMPLES, "test_wgsl_file.sjon"), join(root, "main.sjon"))
		cpSync(join(EXAMPLES, "lib"), join(root, "lib"), { recursive: true })
		const input = join(root, "main.sjon")
		const frag = join(root, "lib/test_wgsl_lib.wgsl")
		const compileTmp = join(root, "compile-tmp")
		mkdirSync(compileTmp)

		const saved = { TMPDIR: process.env.TMPDIR, TMP: process.env.TMP, TEMP: process.env.TEMP }
		process.env.TMPDIR = compileTmp
		process.env.TMP = compileTmp
		process.env.TEMP = compileTmp

		try {
			const [, build] = pnginePlugin({
				compile: true,
				pngineBin: CLI,
				compileOptions: { embed: true, minify: false },
			}) as [unknown, any]
			const ctx = context()
			const fakeServer = serverFor(build, input)

			const firstCode = await build.load.call(ctx, build.resolveId(`${input}?png`))
			const firstBytes = dataUrlBytes(firstCode)
			expect(firstBytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")
			expect(ctx.watched).toContain(frag)
			expect(readdirSync(compileTmp)).toEqual([])

			// A syntax error in the transitive fragment, not the root.
			writeFileSync(
				frag,
				`fn wave(uv: vec2f) -> f32 {
  return 0.5 + 0.5 * sin(uv.x * 10.0 + phase())
}

fn ripple(uv: vec2f, k: f32) -> f32 {
  let d = length(uv - vec2f(0.5));
  return 0.5 + 0.5 * sin(d * k - phase());
}
`,
			)
			await build.handleHotUpdate({ file: frag, server: fakeServer.server })

			let failure: any
			try {
				await build.load.call(ctx, build.resolveId(`${input}?png`))
			} catch (err) {
				failure = err
			}
			expect(failure).toBeInstanceOf(Error)
			expect(failure.message).toContain("test_wgsl_lib.wgsl")
			expect(failure.id).toBe(frag)
			expect(failure.id).not.toBe(input)
			expect(readdirSync(compileTmp)).toEqual([])

			// The watcher survived the failed compile: the fix is another edit of
			// the same transitive file, and its result reaches the virtual module.
			const fixed = readFileSync(join(EXAMPLES, "lib/test_wgsl_lib.wgsl"), "utf8")
				.replace("0.5 + 0.5 * sin(d * k", "0.25 + 0.5 * sin(d * k")
			writeFileSync(frag, fixed)
			const hot = await build.handleHotUpdate({ file: frag, server: fakeServer.server })
			expect(hot).toBeTruthy()
			expect(fakeServer.invalidated).toContain(fakeServer.id)

			const recovered = await build.load.call(ctx, build.resolveId(`${input}?png`))
			const recoveredBytes = dataUrlBytes(recovered)
			expect(recoveredBytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")
			expect(recoveredBytes.equals(firstBytes)).toBe(false)
			expect(ctx.watched).toContain(frag)
			expect(readdirSync(compileTmp)).toEqual([])
		} finally {
			if (saved.TMPDIR === undefined) delete process.env.TMPDIR
			else process.env.TMPDIR = saved.TMPDIR
			if (saved.TMP === undefined) delete process.env.TMP
			else process.env.TMP = saved.TMP
			if (saved.TEMP === undefined) delete process.env.TEMP
			else process.env.TEMP = saved.TEMP
		}
	})
})
