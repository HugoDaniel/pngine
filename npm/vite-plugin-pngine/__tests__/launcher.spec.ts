import { afterEach, describe, expect, test } from "vitest"
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"
import os from "node:os"

import {
	buildCompileCommand,
	compileArgs,
	resolveLauncher,
	type Launcher,
	type ResolveLauncherOptions,
} from "../src/launcher.ts"
import { pnginePlugin } from "../src/index.ts"

const WRITE_MANIFEST = fileURLToPath(new URL("./helpers/write-manifest.mjs", import.meta.url))
const tempDirs: string[] = []

// The real path: Node resolves a package through the temp directory's
// physical spelling (`/private/var/…` on macOS), where `os.tmpdir()` says
// `/var/…`, and the launcher's answer is compared with the path built here.
function tempDir(prefix = "pngine-launcher-"): string {
	const dir = realpathSync(mkdtempSync(join(os.tmpdir(), prefix)))
	tempDirs.push(dir)
	return dir
}

function executable(file: string, body = "#!/bin/sh\nexit 0\n"): string {
	mkdirSync(dirname(file), { recursive: true })
	writeFileSync(file, body, { mode: 0o755 })
	chmodSync(file, 0o755)
	return file
}

function packageAt(root: string, name: string, pkg: unknown): string {
	const dir = join(root, "node_modules", ...name.split("/"))
	mkdirSync(dir, { recursive: true })
	writeFileSync(join(dir, "package.json"), JSON.stringify(pkg))
	return dir
}

function resolve(opts: ResolveLauncherOptions): Launcher {
	return resolveLauncher(opts)
}

function emptyPath(): string {
	return join(tempDir("pngine-empty-path-"), "bin")
}

afterEach(() => {
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

const INPUT = "/project/main.sjon"

describe("launcher resolution", () => {
	test("explicit override: exact command and argv, flags mapped to the render CLI", () => {
		const root = tempDir()
		const bin = executable(join(root, "pngine-override"))

		const launcher = resolve({ pngineBin: bin, cwd: root })
		expect(launcher).toEqual({ command: bin, prefixArgs: [], source: "override" })

		expect(buildCompileCommand(launcher, INPUT, { embed: true, minify: false })).toEqual({
			command: bin,
			args: [INPUT, "-o", "-"],
		})
		expect(buildCompileCommand(launcher, INPUT, { embed: false, minify: true })).toEqual({
			command: bin,
			args: [INPUT, "-o", "-", "--minify", "--no-executor"],
		})
	})

	test("local build: the nearest zig-out/bin/pngine under a build.zig", () => {
		const root = tempDir()
		writeFileSync(join(root, "build.zig"), "")
		mkdirSync(join(root, "zig-out", "bin"), { recursive: true })
		const bin = executable(join(root, "zig-out", "bin", "pngine"))
		const nested = join(root, "examples", "app")
		mkdirSync(nested, { recursive: true })

		const launcher = resolve({ cwd: nested, env: { PATH: emptyPath() } })
		expect(launcher).toEqual({ command: bin, prefixArgs: [], source: "local-build" })
		expect(buildCompileCommand(launcher, INPUT, { embed: true, minify: true })).toEqual({
			command: bin,
			args: [INPUT, "-o", "-", "--minify"],
		})
	})

	test("platform optional package: exact native binary and argv", () => {
		const root = tempDir()
		const dir = packageAt(root, "@pngine/linux-x64", {
			name: "@pngine/linux-x64",
			main: "bin/pngine",
		})
		const bin = executable(join(dir, "bin", "pngine"))

		const launcher = resolve({
			cwd: root,
			platform: "linux",
			arch: "x64",
			env: { PATH: emptyPath() },
		})
		expect(launcher).toEqual({ command: bin, prefixArgs: [], source: "platform-package" })
		expect(buildCompileCommand(launcher, INPUT, { embed: true, minify: false })).toEqual({
			command: bin,
			args: [INPUT, "-o", "-"],
		})
	})

	test("no-network fallback: npx is invoked with --no-install and the package name", () => {
		const root = tempDir()
		const binDir = join(root, "path-bin")
		mkdirSync(binDir)
		const npx = executable(join(binDir, "npx"))

		const launcher = resolve({
			cwd: root,
			platform: "linux",
			arch: "x64",
			env: { PATH: binDir },
		})
		expect(launcher).toEqual({ command: npx, prefixArgs: ["--no-install", "pngine"], source: "npx" })
		expect(buildCompileCommand(launcher, INPUT, { embed: true, minify: false })).toEqual({
			command: npx,
			args: ["--no-install", "pngine", INPUT, "-o", "-"],
		})
	})

	test("absent binary: one actionable error naming every place and the install command", () => {
		const root = tempDir()
		const empty = emptyPath()
		mkdirSync(empty)

		let message = ""
		try {
			resolve({ cwd: root, platform: "linux", arch: "x64", env: { PATH: empty } })
		} catch (err) {
			message = err instanceof Error ? err.message : String(err)
		}

		expect(message).toContain("Cannot find the pngine CLI")
		expect(message).toContain("zig-out/bin/pngine")
		expect(message).toContain("@pngine/linux-x64")
		expect(message).toContain("npx")
		expect(message).toContain("npm install --save-dev pngine")
		expect(message.toLowerCase()).toContain("no network install")
	})

	test("explicit override that is absent is an error, never a silent fallback", () => {
		const root = tempDir()
		const missing = join(root, "configured-but-absent")

		expect(() => resolve({ pngineBin: missing, cwd: root })).toThrow(
			new RegExp(`pngineBin.*not an executable file.*${missing.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`, "s"),
		)
	})

	test("argv is exact all the way through the plugin: one NUL-separated record per spawn", async () => {
		const root = tempDir()
		const input = join(root, "main.sjon")
		writeFileSync(input, "(define :name N :value 1)\n")
		const log = join(root, "argv.log")
		const bin = join(root, "fake-pngine")
		executable(
			bin,
			`#!/bin/sh
manifest=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--manifest" ]; then manifest="$arg"; fi
  prev="$arg"
done
if [ -n "$manifest" ]; then node '${WRITE_MANIFEST}' "$manifest" "$1"; fi
printf '%s\\0' "$@" >> '${log}'
printf 'PNG-FAKE'
`,
		)

		const [, build] = pnginePlugin({
			compile: true,
			pngineBin: bin,
			compileOptions: { embed: false, minify: true },
		}) as [unknown, any]
		const id = build.resolveId(`${input}?png`)
		const code = await build.load.call({ addWatchFile() {}, error: (m: string) => { throw new Error(m) } }, id)

		const base64 = /base64,([^"]+)"/.exec(code)?.[1]
		expect(Buffer.from(base64 ?? "", "base64").toString()).toBe("PNG-FAKE")

		const records = readFileSync(log, "utf8").split("\n").filter(Boolean)
		expect(records).toHaveLength(1)
		const argv = records[0].split("\0").filter(Boolean)
		expect(argv.slice(0, 5)).toEqual([
			input,
			"-o",
			"-",
			"--minify",
			"--no-executor",
		])
		expect(argv[5]).toBe("--manifest")
		expect(argv[6]).toMatch(/pngine-vite-.*\/manifest\.json$/)
		expect(argv).toHaveLength(7)
	})

	test("a missing explicit override is the actionable error the author sees", async () => {
		const root = tempDir()
		const input = join(root, "main.sjon")
		writeFileSync(input, "(define :name N :value 1)\n")
		const [, build] = pnginePlugin({
			compile: true,
			pngineBin: join(root, "configured-but-absent"),
		}) as [unknown, any]
		const id = build.resolveId(`${input}?png`)

		await expect(
			build.load.call({ error: (m: string) => { throw new Error(m) } }, id),
		).rejects.toThrow(/Failed to compile[\s\S]*pngineBin is not an executable file/)
	})

	test("compileArgs is the single spelling of the output contract", () => {
		expect(compileArgs(INPUT, {})).toEqual([INPUT, "-o", "-"])
		expect(compileArgs(INPUT, { minify: true })).toEqual([INPUT, "-o", "-", "--minify"])
		expect(compileArgs(INPUT, {}, "/tmp/manifest.json")).toEqual([INPUT, "-o", "-", "--manifest", "/tmp/manifest.json"])
	})
})
