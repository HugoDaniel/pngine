/**
 * Resolve and run the pngine CLI for the Vite plugin.
 *
 * The launcher is a contract, not a best effort: every resolution path has one
 * exact command line, an explicit override is never silently replaced, and the
 * last-resort fallback is `npx --no-install` so a compile can never start a
 * network install. The compile itself runs asynchronously with binary stdout
 * and bounded diagnostics; the plugin owns cancellation and cache publication.
 */

import { spawn } from "node:child_process"
import { createHash } from "node:crypto"
import { accessSync, constants, existsSync, readFileSync, statSync } from "node:fs"
import { createRequire } from "node:module"
import { delimiter, dirname, join, resolve } from "node:path"

/** The stdout artifact bound: a compile that writes more is killed. */
export const STDOUT_LIMIT_BYTES = 64 * 1024 * 1024
/** The captured stderr bound: diagnostics beyond this are dropped, not buffered. */
export const STDERR_LIMIT_BYTES = 64 * 1024

export type LauncherSource = "override" | "local-build" | "platform-package" | "npx"

export interface Launcher {
	command: string
	/** Arguments that precede the compile arguments (the `npx` shim needs two). */
	prefixArgs: string[]
	source: LauncherSource
}

export interface EffectiveCompileOptions {
	/** Embed the executor WASM in the PNG. Defaults to true. */
	embed?: boolean
	/** Minify WGSL shaders. Defaults to false in dev, true in production. */
	minify?: boolean
}

export interface ResolveLauncherOptions {
	/** Explicit override: an absolute path, or a path relative to `cwd`. */
	pngineBin?: string
	cwd?: string
	platform?: NodeJS.Platform
	arch?: string
	env?: NodeJS.ProcessEnv
}

export interface RunLauncherOptions {
	signal?: AbortSignal
	cwd?: string
	env?: NodeJS.ProcessEnv
	stdoutLimitBytes?: number
	stderrLimitBytes?: number
}

export interface RunLauncherResult {
	stdout: Buffer
	stderr: string
	stderrTruncated: boolean
}

export class PngineLauncherError extends Error {
	override name = "PngineLauncherError"
}

export class PngineCompileSupersededError extends Error {
	override name = "PngineCompileSupersededError"
	constructor(filePath: string) {
		super(`compile of ${filePath} was superseded by a newer request; its result was discarded`)
	}
}

export class PngineOutputLimitError extends Error {
	override name = "PngineOutputLimitError"
	constructor(stream: "stdout" | "stderr", limit: number) {
		super(`pngine ${stream} exceeded the ${limit}-byte bound; the process was stopped`)
	}
}

export class PngineExitError extends Error {
	override name = "PngineExitError"
	readonly code: number | null
	readonly signal: NodeJS.Signals | null
	readonly stderr: string
	readonly stderrTruncated: boolean
	/** What the failed run wrote to stdout: the failed-attempt record, when the CLI wrote one. */
	readonly stdout: Buffer

	constructor(
		code: number | null,
		signal: NodeJS.Signals | null,
		stderr: string,
		stderrTruncated: boolean,
		stdout: Buffer = Buffer.alloc(0),
	) {
		const status = signal ? `was killed by ${signal}` : `exited with code ${code}`
		const detail = stderr.trim() || "(no stderr)"
		super(`pngine ${status}: ${detail}`)
		this.code = code
		this.signal = signal
		this.stderr = stderr
		this.stderrTruncated = stderrTruncated
		this.stdout = stdout
	}
}

const TRUNCATION_MARKER = (limit: number) => `\n… stderr truncated at ${limit} bytes …\n`

function binaryName(platform: NodeJS.Platform): string {
	return platform === "win32" ? "pngine.exe" : "pngine"
}

function isExecutableFile(file: string): boolean {
	try {
		if (!statSync(file).isFile()) return false
		if (process.platform !== "win32") accessSync(file, constants.X_OK)
		return true
	} catch {
		return false
	}
}

function findLocalBuild(cwd: string, platform: NodeJS.Platform): string | null {
	let dir = resolve(cwd)
	for (;;) {
		if (existsSync(join(dir, "build.zig"))) {
			const candidate = join(dir, "zig-out", "bin", binaryName(platform))
			if (isExecutableFile(candidate)) return candidate
		}
		const parent = dirname(dir)
		if (parent === dir) return null
		dir = parent
	}
}

function findOnPath(command: string, env: NodeJS.ProcessEnv, platform: NodeJS.Platform): string | null {
	const path = env.PATH ?? env.Path
	if (!path) return null
	const extensions =
		platform === "win32"
			? (env.PATHEXT ?? ".EXE;.CMD;.BAT;.COM").split(";").map((ext) => ext.toLowerCase())
			: [""]
	for (const dir of path.split(delimiter)) {
		if (dir.length === 0) continue
		for (const extension of extensions) {
			const candidate = join(dir, command + extension)
			if (isExecutableFile(candidate)) return candidate
		}
	}
	return null
}

interface PlatformPackage {
	launcher: Launcher | null
	note: string
}

function findPlatformPackage(
	cwd: string,
	platform: NodeJS.Platform,
	arch: string,
): PlatformPackage {
	const name = `@pngine/${platform}-${arch}`
	let pkgJson: string
	try {
		const requireFromProject = createRequire(join(cwd, "__pngine_resolve__.js"))
		pkgJson = requireFromProject.resolve(`${name}/package.json`)
	} catch {
		return { launcher: null, note: `${name} not found from ${cwd}` }
	}

	let relative: string
	try {
		const pkg = JSON.parse(readFileSync(pkgJson, "utf8")) as {
			main?: string
			bin?: string | Record<string, string>
		}
		relative =
			(typeof pkg.bin === "string" ? pkg.bin : pkg.bin?.["pngine"]) ??
			pkg.main ??
			join("bin", binaryName(platform))
	} catch (err) {
		return {
			launcher: null,
			note: `${name} has an unreadable package.json at ${pkgJson}: ${String(err)}`,
		}
	}

	const binary = resolve(dirname(pkgJson), relative)
	if (!isExecutableFile(binary)) {
		return {
			launcher: null,
			note: `${name} is installed at ${pkgJson} but ${binary} is not an executable file`,
		}
	}
	return {
		launcher: { command: binary, prefixArgs: [], source: "platform-package" },
		note: "",
	}
}

function absentMessage(
	cwd: string,
	platform: NodeJS.Platform,
	platformNote: string,
): string {
	return [
		"Cannot find the pngine CLI. Searched:",
		`  - pngineBin override: not set`,
		`  - local build: no zig-out/bin/${binaryName(platform)} beneath a build.zig from ${cwd}`,
		`  - installed platform package: ${platformNote}`,
		`  - no-network fallback: npx not found on PATH`,
		"",
		"Install it with `npm install --save-dev pngine` (the platform package is an optional dependency),",
		'or set `pnginePlugin({ pngineBin: "<absolute path to pngine>" })`.',
		"No network install is attempted.",
	].join("\n")
}

/**
 * Resolve the CLI once per plugin instance. Order: explicit override, the local
 * zig build, the installed platform package, then `npx --no-install pngine`.
 * An absent override is an error; every other missing candidate falls through.
 */
export function resolveLauncher(options: ResolveLauncherOptions = {}): Launcher {
	const cwd = resolve(options.cwd ?? process.cwd())
	const platform = options.platform ?? process.platform
	const arch = options.arch ?? process.arch
	const env = options.env ?? process.env

	if (options.pngineBin !== undefined && options.pngineBin.length > 0) {
		const binary = resolve(cwd, options.pngineBin)
		if (!isExecutableFile(binary)) {
			throw new PngineLauncherError(
				`pngineBin is not an executable file: ${options.pngineBin} (resolved to ${binary}). ` +
					"Fix the path, or unset pngineBin to use the installed CLI.",
			)
		}
		return { command: binary, prefixArgs: [], source: "override" }
	}

	const local = findLocalBuild(cwd, platform)
	if (local !== null) return { command: local, prefixArgs: [], source: "local-build" }

	const platformPackage = findPlatformPackage(cwd, platform, arch)
	if (platformPackage.launcher !== null) return platformPackage.launcher

	const npx = findOnPath("npx", env, platform)
	if (npx !== null) {
		return { command: npx, prefixArgs: ["--no-install", "pngine"], source: "npx" }
	}

	throw new PngineLauncherError(absentMessage(cwd, platform, platformPackage.note))
}

/**
 * The compile argv tail shared by every launcher: the render command writes the
 * PNG the plugin imports, and `-o -` makes that PNG binary stdout. `--minify`
 * and `--no-executor` are the only flags the plugin's option set can add; the
 * CLI's defaults are the `true` side of both.
 *
 * When `--manifest <path>` is passed and the compile fails, the CLI prints the
 * failed-attempt JSON record on stdout (`status: "failed"`, `read[]`,
 * `unresolved[]`) and leaves the on-disk manifest untouched.
 */
export function compileArgs(
	inputPath: string,
	options: EffectiveCompileOptions,
	manifestPath?: string,
): string[] {
	const args = [inputPath, "-o", "-"]
	if (options.minify === true) args.push("--minify")
	if (options.embed === false) args.push("--no-executor")
	// VGPU-12: the plugin needs the same compile's input list and hashes. The
	// manifest is written to a unique temporary file the caller removes; the PNG
	// itself still goes to binary stdout.
	if (manifestPath !== undefined) args.push("--manifest", manifestPath)
	return args
}

export function buildCompileCommand(
	launcher: Launcher,
	inputPath: string,
	options: EffectiveCompileOptions,
): { command: string; args: string[] } {
	return {
		command: launcher.command,
		args: [...launcher.prefixArgs, ...compileArgs(inputPath, options)],
	}
}

/** Stable cache-key component for every output-affecting plugin option. */
export function compileOptionsHash(options: EffectiveCompileOptions): string {
	const canonical = JSON.stringify({
		embed: options.embed !== false,
		minify: options.minify === true,
	})
	return createHash("sha256").update(canonical).digest("hex")
}

/**
 * The identity of the resolved compiler *file*. A replacement changes its
 * stat identity, which tells the cache to re-probe `--version` before it may
 * serve an entry that was built by the old compiler. The version itself is
 * the cache key; the fingerprint is only the cheap reason to check it.
 */
export function launcherFingerprint(launcher: Launcher): string {
	try {
		const stat = statSync(launcher.command)
		// ctime changes on a content rewrite even when mtime is restored; the
		// inode catches an atomic replace. The version probe still decides the
		// cache key, this only decides when to ask.
		return `${launcher.command}\0${stat.ino}\0${stat.size}\0${stat.mtimeMs}\0${stat.ctimeMs}`
	} catch {
		return `${launcher.command}\0missing`
	}
}

/** `pngine --version`, normalized to the value a manifest records. */
export async function compilerVersion(launcher: Launcher): Promise<string> {
	const result = await runLauncher(launcher, ["--version"])
	const text = result.stdout.toString("utf8").trim()
	return text.replace(/^pngine\s+/i, "").trim()
}

/**
 * Run one CLI invocation asynchronously. Stdout is bounded by a hard kill;
 * stderr is truncated at its bound and consumed so the pipe cannot fill.
 */
export function runLauncher(
	launcher: Launcher,
	args: string[],
	options: RunLauncherOptions = {},
): Promise<RunLauncherResult> {
	const stdoutLimit = options.stdoutLimitBytes ?? STDOUT_LIMIT_BYTES
	const stderrLimit = options.stderrLimitBytes ?? STDERR_LIMIT_BYTES

	if (options.signal?.aborted) {
		return Promise.reject(new PngineCompileSupersededError(launcher.command))
	}

	return new Promise((resolvePromise, rejectPromise) => {
		const child = spawn(launcher.command, [...launcher.prefixArgs, ...args], {
			cwd: options.cwd,
			env: options.env ?? process.env,
			stdio: ["ignore", "pipe", "pipe"],
			windowsHide: true,
		})

		const stdoutChunks: Buffer[] = []
		let stdoutBytes = 0
		const stderrChunks: Buffer[] = []
		let stderrBytes = 0
		let stderrTruncated = false
		let settled = false
		let killTimer: NodeJS.Timeout | undefined

		const cleanup = () => {
			options.signal?.removeEventListener("abort", onAbort)
			if (killTimer !== undefined) clearTimeout(killTimer)
		}
		const reject = (err: Error) => {
			if (settled) return
			settled = true
			cleanup()
			rejectPromise(err)
		}
		const onAbort = () => {
			child.kill("SIGTERM")
			killTimer = setTimeout(() => child.kill("SIGKILL"), 1_000)
			killTimer.unref()
			reject(new PngineCompileSupersededError(launcher.command))
		}
		options.signal?.addEventListener("abort", onAbort, { once: true })

		child.stdout.on("data", (chunk: Buffer) => {
			if (settled) return
			stdoutBytes += chunk.length
			if (stdoutBytes > stdoutLimit) {
				child.kill("SIGKILL")
				reject(new PngineOutputLimitError("stdout", stdoutLimit))
				return
			}
			stdoutChunks.push(chunk)
		})

		child.stderr.on("data", (chunk: Buffer) => {
			if (settled || stderrTruncated) return
			const room = stderrLimit - stderrBytes
			if (chunk.length <= room) {
				stderrChunks.push(chunk)
				stderrBytes += chunk.length
				return
			}
			if (room > 0) {
				stderrChunks.push(chunk.subarray(0, room))
				stderrBytes += room
			}
			stderrTruncated = true
		})

		child.on("error", (err) => {
			reject(new PngineLauncherError(`failed to start ${launcher.command}: ${err.message}`))
		})

		child.on("close", (code, signal) => {
			if (settled) return
			settled = true
			cleanup()
			const stderr =
				Buffer.concat(stderrChunks).toString("utf8") +
				(stderrTruncated ? TRUNCATION_MARKER(stderrLimit) : "")
			if (code === 0 && signal === null) {
				resolvePromise({
					stdout: Buffer.concat(stdoutChunks),
					stderr,
					stderrTruncated,
				})
				return
			}
			rejectPromise(
				new PngineExitError(code, signal, stderr, stderrTruncated, Buffer.concat(stdoutChunks)),
			)
		})
	})
}
