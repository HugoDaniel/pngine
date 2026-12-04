import { afterEach, describe, expect, test } from "vitest"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import os from "node:os"

import { pnginePlugin, type PnginePluginOptions } from "../src/index.ts"
import {
	PngineCompileSupersededError,
	PngineOutputLimitError,
	runLauncher,
} from "../src/launcher.ts"

const CLI = fileURLToPath(new URL("../../../zig-out/bin/pngine", import.meta.url))
const WRITE_MANIFEST = fileURLToPath(new URL("./helpers/write-manifest.mjs", import.meta.url))
const cliBuilt = existsSync(CLI)
const tempDirs: string[] = []
const ctx = {
	addWatchFile() {},
	error(message: string) {
		throw new Error(`Failed to compile: ${message}`)
	},
}

/** Shell prologue: locate `--manifest` and write the one-root manifest. */
function manifestPrologue(): string {
	return `manifest=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--manifest" ]; then manifest="$arg"; fi
  prev="$arg"
done
if [ -n "$manifest" ]; then node '${WRITE_MANIFEST}' "$manifest" "$1"; fi`
}

function tempDir(prefix = "pngine-async-"): string {
	const dir = mkdtempSync(join(os.tmpdir(), prefix))
	tempDirs.push(dir)
	return dir
}

function executable(file: string, body: string): string {
	writeFileSync(file, `#!/bin/sh\nset -u\n${body}\n`, { mode: 0o755 })
	chmodSync(file, 0o755)
	return file
}

function buildFor(bin: string, compileOptions: PnginePluginOptions["compileOptions"]) {
	const [, build] = pnginePlugin({
		compile: true,
		pngineBin: bin,
		compileOptions,
	}) as [unknown, any]
	return build
}

function rawLoad(build: any, input: string): Promise<string> | string {
	const id = build.resolveId(`${input}?png`)
	return build.load.call(ctx, id)
}

function dataUrlBytes(code: string): Buffer {
	const base64 = /base64,([^"]+)"/.exec(code)?.[1]
	if (!base64) throw new Error(`load() did not return a data URL: ${code.slice(0, 80)}`)
	return Buffer.from(base64, "base64")
}

function argvRecords(log: string): string[][] {
	if (!existsSync(log)) return []
	return readFileSync(log, "utf8")
		.split("\n")
		.filter(Boolean)
		.map((line) => line.split("\0").filter(Boolean))
}

const delay = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms))

async function waitFor(predicate: () => boolean, timeoutMs = 3000): Promise<boolean> {
	const started = Date.now()
	while (!predicate()) {
		if (Date.now() - started > timeoutMs) return false
		await delay(10)
	}
	return true
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

describe("asynchronous compilation", () => {
	test("a cold compile yields to a 5 ms timer instead of blocking the loop", async () => {
		const root = tempDir()
		const input = join(root, "main.sjon")
		writeFileSync(input, "(define :name N :value 1)\n")
		const bin = executable(
			join(root, "slow-pngine"),
			`${manifestPrologue()}
sleep 0.15
printf 'SLOW-OK'`,
		)

		const build = buildFor(bin, { embed: true, minify: false })
		const started = performance.now()
		let last = started
		let maxTimerGapMs = 0
		let ticksDuringCompile = 0
		let settled = false
		const timer = setInterval(() => {
			const t = performance.now()
			maxTimerGapMs = Math.max(maxTimerGapMs, t - last)
			last = t
			if (!settled) ticksDuringCompile++
		}, 5)

		try {
			const pending = rawLoad(build, input)
			expect(pending).toBeInstanceOf(Promise)
			const code = await pending
			settled = true
			// Let the first post-load tick run so its gap is charged to the compile.
			await delay(20)

			expect(performance.now() - started).toBeGreaterThanOrEqual(140)
			expect(ticksDuringCompile).toBeGreaterThanOrEqual(3)
			expect(maxTimerGapMs).toBeLessThan(100)
			expect(dataUrlBytes(code).toString()).toBe("SLOW-OK")
		} finally {
			clearInterval(timer)
		}
	})

	test("a superseded compile is cancelled and its artifact never replaces the newer one", async () => {
		const root = tempDir()
		const input = join(root, "main.sjon")
		writeFileSync(input, "(define :name N :value 1)\n")
		const argvLog = join(root, "argv.log")
		const startedLog = join(root, "started.log")
		const killLog = join(root, "killed.log")
		const bin = executable(
			join(root, "racing-pngine"),
			`${manifestPrologue()}
printf '%s\\0' "$@" >> '${argvLog}'
printf '\\n' >> '${argvLog}'
case " $* " in
  *" --minify "*)
    printf 'FAST' ;;
  *)
    printf 'started' > '${startedLog}'
    trap "printf 'killed' > '${killLog}'" TERM
    i=0
    while [ "$i" -lt 150 ]; do sleep 0.02; i=$((i+1)); done
    printf 'SLOW' ;;
esac`,
		)

		const slowBuild = buildFor(bin, { embed: true, minify: false })
		const fastBuild = buildFor(bin, { embed: true, minify: true })

		const first = rawLoad(slowBuild, input)
		expect(first).toBeInstanceOf(Promise)
		// Attach the rejection handler before the second request aborts it.
		const firstSettled = first instanceof Promise ? first.catch((err: Error) => err) : first
		expect(await waitFor(() => existsSync(startedLog))).toBe(true)

		const second = rawLoad(fastBuild, input)
		const secondCode = await second

		await expect(firstSettled).resolves.toBeInstanceOf(PngineCompileSupersededError)
		expect(await waitFor(() => existsSync(killLog))).toBe(true)

		const thirdCode = await rawLoad(fastBuild, input)
		expect(thirdCode).toBe(secondCode)
		expect(dataUrlBytes(secondCode).toString()).toBe("FAST")

		const records = argvRecords(argvLog)
		expect(records).toHaveLength(2)
		expect(records[1]).toContain("--minify")
	})

	test("an option change with identical inputs misses; a repeat of the new options hits", async () => {
		const root = tempDir()
		const input = join(root, "main.sjon")
		writeFileSync(input, "(define :name N :value 1)\n")
		const counter = join(root, "counter")
		const argvLog = join(root, "argv.log")
		const bin = executable(
			join(root, "counting-pngine"),
			`${manifestPrologue()}
printf '%s\\0' "$@" >> '${argvLog}'
printf '\\n' >> '${argvLog}'
n=$(cat '${counter}' 2>/dev/null || echo 0)
n=$((n+1))
printf '%s' "$n" > '${counter}'
printf 'PNGDATA-%s' "$n"`,
		)
		const before = statSync(input).mtimeMs

		const firstBuild = buildFor(bin, { embed: true, minify: false })
		const secondBuild = buildFor(bin, { embed: true, minify: true })

		const first = dataUrlBytes(await rawLoad(firstBuild, input)).toString()
		const second = dataUrlBytes(await rawLoad(secondBuild, input)).toString()
		const repeat = dataUrlBytes(await rawLoad(secondBuild, input)).toString()

		expect(statSync(input).mtimeMs).toBe(before)
		expect(first).toBe("PNGDATA-1")
		expect(second).toBe("PNGDATA-2")
		expect(repeat).toBe("PNGDATA-2")
		expect(readFileSync(counter, "utf8")).toBe("2")

		const records = argvRecords(argvLog)
		expect(records).toHaveLength(2)
		expect(records[0]).not.toContain("--minify")
		expect(records[1]).toContain("--minify")
	})
})

describe("bounded output", () => {
	test("stderr is truncated at the stated bound instead of accumulating", async () => {
		const launcher = {
			command: process.execPath,
			prefixArgs: [
				"-e",
				"process.stderr.write('E'.repeat(4096)); process.stdout.write('OK')",
			],
			source: "override" as const,
		}
		const result = await runLauncher(launcher, [], { stderrLimitBytes: 1024 })

		expect(result.stdout.toString()).toBe("OK")
		expect(result.stderrTruncated).toBe(true)
		expect(result.stderr.startsWith("E".repeat(1024))).toBe(true)
		expect(result.stderr.length).toBeLessThan(1024 + 128)
	})

	test("stdout over the bound kills the child and reports the bound", async () => {
		const launcher = {
			command: process.execPath,
			prefixArgs: ["-e", "process.stdout.write('O'.repeat(4096))"],
			source: "override" as const,
		}

		await expect(
			runLauncher(launcher, [], { stdoutLimitBytes: 512 }),
		).rejects.toBeInstanceOf(PngineOutputLimitError)
		await expect(
			runLauncher(launcher, [], { stdoutLimitBytes: 512 }),
		).rejects.toThrow(/stdout.*512/)
	})
})

describe.skipIf(!cliBuilt)("binary stdout with the real CLI", () => {
	test("an option change with identical input misses and yields different bytes", async () => {
		const root = tempDir()
		const input = join(root, "shader.sjon")
		writeFileSync(
			input,
			readFileSync(fileURLToPath(new URL("../../../examples/simple_triangle.sjon", import.meta.url))),
		)
		const before = statSync(input).mtimeMs

		const plain = buildFor(CLI, { embed: true, minify: false })
		const minified = buildFor(CLI, { embed: true, minify: true })
		const plainBytes = dataUrlBytes(await rawLoad(plain, input))
		const minifiedBytes = dataUrlBytes(await rawLoad(minified, input))

		expect(statSync(input).mtimeMs).toBe(before)
		expect(plainBytes.equals(minifiedBytes)).toBe(false)
		expect(plainBytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")
		expect(minifiedBytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")
	})

	test("success and failure leave the temp directory untouched", async () => {
		const root = tempDir()
		const compileTmp = join(root, "compile-tmp")
		mkdirSync(compileTmp)
		const saved = {
			TMPDIR: process.env.TMPDIR,
			TMP: process.env.TMP,
			TEMP: process.env.TEMP,
		}
		process.env.TMPDIR = compileTmp
		process.env.TMP = compileTmp
		process.env.TEMP = compileTmp

		try {
			const good = join(root, "good.sjon")
			writeFileSync(good, "(define :name N :value 1)\n")
			const goodBuild = buildFor(CLI, { embed: true, minify: false })
			const goodBytes = dataUrlBytes(await rawLoad(goodBuild, good))
			expect(goodBytes.subarray(0, 8).toString("hex")).toBe("89504e470d0a1a0a")
			expect(readdirSync(compileTmp)).toEqual([])

			const bad = join(root, "bad.sjon")
			writeFileSync(bad, '(shader-module :name m :code """broken\n')
			const badBuild = buildFor(CLI, { embed: true, minify: false })
			await expect(rawLoad(badBuild, bad)).rejects.toThrow(/Failed to compile/)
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
