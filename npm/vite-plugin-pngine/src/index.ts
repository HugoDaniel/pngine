import type { UserConfig, PluginOption, ViteDevServer, Connect } from "vite"
import type { OutputChunk, OutputAsset, OutputOptions } from "rollup"
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync } from "node:fs"
import { tmpdir } from "node:os"
import { resolve, dirname, join, sep } from "node:path"
import {
	compileArgs,
	compileOptionsHash,
	compilerVersion,
	launcherFingerprint,
	PngineCompileSupersededError,
	resolveLauncher,
	runLauncher,
	type EffectiveCompileOptions,
	type Launcher,
} from "./launcher.js"
import {
	inputsStillMatch,
	parseCompileManifest,
	type ManifestInput,
} from "./manifest.js"
import { IgnoredPathWatcher } from "./ignored-watch.js"

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

export interface PnginePluginOptions {
	/** Enable single-file HTML output in production builds. @default true */
	singleFile?: boolean
	/** Remove the Vite module loader polyfill from output. @default true */
	removeViteModuleLoader?: boolean
	/** Delete inlined files from the output directory. @default true */
	deleteInlinedFiles?: boolean
	/** Compile .pngine / .sjon source files to PNG via CLI. @default false */
	compile?: boolean
	/**
	 * Explicit path to the pngine CLI. Relative paths resolve against the Vite
	 * project working directory. When set, a missing binary is an error rather
	 * than a fallback. @default undefined (local build, installed package, npx)
	 */
	pngineBin?: string
	/** Options passed to the pngine CLI when compile is enabled. */
	compileOptions?: {
		/** Embed executor WASM in PNG. @default true */
		embed?: boolean
		/** Minify WGSL shaders. @default true in production, false in dev */
		minify?: boolean
	}
}

const defaults = {
	singleFile: true,
	removeViteModuleLoader: true,
	deleteInlinedFiles: true,
	compile: false,
	compileOptions: { embed: true, minify: true },
} satisfies Required<Omit<PnginePluginOptions, "pngineBin">>

// ---------------------------------------------------------------------------
// HTML transform functions (exported for unit testing)
// ---------------------------------------------------------------------------

const isJsFile = /\.[mc]?js$/
const isCssFile = /\.css$/
const isHtmlFile = /\.html?$/

/**
 * Inline a JS file into a `<script>` tag in HTML.
 * Ported from vite-plugin-singlefile.
 */
export function replaceScript(
	html: string,
	scriptFilename: string,
	scriptCode: string,
	removeModuleLoader = false,
): string {
	const f = scriptFilename.replaceAll(".", "\\.")
	const reScript = new RegExp(`<script([^>]*?) src="(?:[^"]*?/)?${f}"([^>]*)></script>`)
	const preloadMarker = /"?__VITE_PRELOAD__"?/g
	const newCode = scriptCode.replace(preloadMarker, "void 0").replace(/<(\/script>|!--)/g, "\\x3C$1")
	const inlined = html.replace(reScript, (_, beforeSrc, afterSrc) => `<script${beforeSrc}${afterSrc}>${newCode.trim()}</script>`)
	return removeModuleLoader ? _removeViteModuleLoader(inlined) : inlined
}

/**
 * Convert a `<link>` stylesheet into an inline `<style>` tag.
 * Ported from vite-plugin-singlefile.
 */
export function replaceCss(html: string, cssFilename: string, cssCode: string): string {
	const f = cssFilename.replaceAll(".", "\\.")
	const reStyle = new RegExp(`<link([^>]*?) href="(?:[^"]*?/)?${f}"([^>]*)>`)
	const newCode = cssCode.replace(`@charset "UTF-8";`, "")
	return html.replace(reStyle, () => `<style>${newCode.trim()}</style>`)
}

/**
 * Strip Vite's module loader polyfill IIFE.
 */
function _removeViteModuleLoader(html: string): string {
	return html.replace(
		/(<script type="module" crossorigin>\s*)\(function(?: polyfill)?\(\)\s*\{[\s\S]*?\}\)\(\);/,
		'<script type="module">',
	)
}

// ---------------------------------------------------------------------------
// .pngine / .sjon compilation helper
// ---------------------------------------------------------------------------

/**
 * Source extensions the pngine CLI compiles to a PNG. Both `.pngine` (macro
 * DSL) and `.sjon` (SJON dialect) are first-class CLI inputs that route through
 * the identical compile path, so the `?png` import resolver and the HMR handler
 * treat them the same. Single source of truth: keep both call sites
 * (`resolveId`, `handleHotUpdate`) on this helper so they cannot drift.
 */
export function isPngineSource(filePath: string): boolean {
	return filePath.endsWith(".pngine") || filePath.endsWith(".sjon")
}

interface CacheEntry {
	optionsHash: string
	compilerVersion: string
	/** Stat identity of the compiler file that produced `data`. */
	compilerFingerprint: string
	/** Every file the compile manifest named, with the hash of the read bytes. */
	inputs: ManifestInput[]
	data: Buffer
}

const compileCache = new Map<string, CacheEntry>()
const inFlight = new Map<string, { controller: AbortController }>()

/** Root → every manifest input, for source-diagnostic attribution. */
const rootInputs = new Map<string, ManifestInput[]>()
/** Dependency path → roots whose compiles read it, for HMR invalidation. */
const dependencyRoots = new Map<string, Set<string>>()

function forgetRootDependencies(root: string): void {
	const previous = rootInputs.get(root)
	if (previous === undefined) return
	for (const input of previous) {
		const roots = dependencyRoots.get(input.path)
		if (roots === undefined) continue
		roots.delete(root)
		if (roots.size === 0) dependencyRoots.delete(input.path)
	}
	rootInputs.delete(root)
}

function addDependencyRoot(root: string, file: string): void {
	let roots = dependencyRoots.get(file)
	if (roots === undefined) {
		roots = new Set()
		dependencyRoots.set(file, roots)
	}
	roots.add(root)
}

/** Publish a successful manifest's input set as the root's watch index. */
function rememberInputs(root: string, inputs: ManifestInput[]): void {
	forgetRootDependencies(root)
	rootInputs.set(root, inputs)
	for (const input of inputs) addDependencyRoot(root, input.path)
}

function rootsForFile(file: string): string[] {
	return [...(dependencyRoots.get(file) ?? [])]
}

/**
 * Vite's watcher always ignores `**\/node_modules/**`; `watcher.add()` cannot
 * undo that. Installed package fragments therefore need the fallback watcher.
 * A package reached through a symlink outside node_modules is already covered
 * by Vite's normal watcher.
 */
function isViteIgnoredDependency(file: string): boolean {
	return resolve(file).split(sep).includes("node_modules")
}

function effectiveCompileOptions(
	isDev: boolean,
	opts: PnginePluginOptions["compileOptions"],
): EffectiveCompileOptions {
	return {
		embed: opts?.embed ?? true,
		minify: isDev ? false : (opts?.minify ?? true),
	}
}

/**
 * Compile one source to a PNG buffer.
 *
 * A cache hit requires the same output-affecting options, the same compiler
 * version, and the same bytes for every input the manifest named. Mtimes are
 * never compared: a touch is a hit, and an edit that restores the old mtime is
 * a miss because the file is hashed. A newer request for the same root aborts
 * the older child; an older result is never published even if it finished
 * before the abort was observed.
 */
async function compilePngine(
	absPath: string,
	options: EffectiveCompileOptions,
	launcher: () => Promise<Launcher>,
): Promise<{ data: Buffer; inputs: ManifestInput[] }> {
	const optionsHash = compileOptionsHash(options)
	const resolved = await launcher()

	const cached = compileCache.get(absPath)
	if (cached !== undefined && cached.optionsHash === optionsHash) {
		if (!inputsStillMatch(cached.inputs)) {
			compileCache.delete(absPath)
		} else {
			const fingerprint = launcherFingerprint(resolved)
			// The npx shim's own file does not change when the package it runs
			// does, so that path always re-probes the version.
			if (fingerprint === cached.compilerFingerprint && resolved.source !== "npx") {
				rememberInputs(absPath, cached.inputs)
				return { data: cached.data, inputs: cached.inputs }
			}
			// The compiler file changed. Ask it for its version before trusting
			// an entry the old binary built; a version change is a miss.
			try {
				const current = await compilerVersion(resolved)
				if (current === cached.compilerVersion) {
					cached.compilerFingerprint = fingerprint
					rememberInputs(absPath, cached.inputs)
					return { data: cached.data, inputs: cached.inputs }
				}
			} catch {
				// A compiler that cannot answer --version cannot prove the entry is
				// current; fall through to a compile.
			}
			compileCache.delete(absPath)
		}
	}

	const previous = inFlight.get(absPath)
	previous?.controller.abort()

	const run = { controller: new AbortController() }
	inFlight.set(absPath, run)
	let manifestDir: string | undefined
	try {
		manifestDir = mkdtempSync(join(tmpdir(), "pngine-vite-"))
		const manifestPath = join(manifestDir, "manifest.json")
		const result = await runLauncher(resolved, compileArgs(absPath, options, manifestPath), {
			signal: run.controller.signal,
		})

		if (inFlight.get(absPath) !== run || run.controller.signal.aborted) {
			throw new PngineCompileSupersededError(absPath)
		}

		const manifest = parseCompileManifest(readFileSync(manifestPath, "utf8"))
		const rootInput = manifest.inputs.find((input) => input.kind === "sjon-root")
		if (manifest.root === null || resolve(manifest.root) !== resolve(absPath) || rootInput === undefined) {
			throw new Error(`compile manifest does not describe ${absPath}`)
		}
		if (resolve(rootInput.path) !== resolve(absPath)) {
			throw new Error(`compile manifest names ${rootInput.path} as the root, not ${absPath}`)
		}

		const entry: CacheEntry = {
			optionsHash,
			compilerVersion: manifest.compilerVersion,
			compilerFingerprint: launcherFingerprint(resolved),
			inputs: manifest.inputs,
			data: result.stdout,
		}
		compileCache.set(absPath, entry)
		rememberInputs(absPath, entry.inputs)
		return { data: entry.data, inputs: entry.inputs }
	} catch (err) {
		if (run.controller.signal.aborted) throw new PngineCompileSupersededError(absPath)
		throw err
	} finally {
		if (manifestDir !== undefined) rmSync(manifestDir, { recursive: true, force: true })
		if (inFlight.get(absPath) === run) inFlight.delete(absPath)
	}
}

interface LocatedError {
	file: string
	line?: number
	column?: number
}

/**
 * Find the file a compiler diagnostic names. The CLI prints the transitive
 * fragment's display path (`'./lib/a.wgsl' at 7:3`); resolving that against the
 * root's directory and against the previous manifest's inputs gives Vite a
 * real `id`/`loc` instead of attributing every failure to the root. This is
 * diagnostic matching, not a second SJON/WGSL parser.
 */
function locateDiagnostic(message: string, root: string): LocatedError | null {
	const known = rootInputs.get(root) ?? []
	const quoted = /'([^']+)'(?:\s+at\s+(\d+):(\d+))?/g
	let fallback: LocatedError | null = null

	for (const match of message.matchAll(quoted)) {
		const raw = match[1]
		if (raw === undefined) continue
		const line = match[2] === undefined ? undefined : Number(match[2])
		const column = match[3] === undefined ? undefined : Number(match[3])
		const candidates = [resolve(dirname(root), raw), resolve(raw)]
		const input = known.find((candidate) => {
			const path = resolve(candidate.path)
			return (
				candidates.includes(path) ||
				candidate.displayPath === raw ||
				raw.endsWith(candidate.displayPath) ||
				candidate.displayPath.endsWith(raw)
			)
		})

		if (input !== undefined) {
			const located = { file: input.path, line, column }
			if (input.kind !== "sjon-root") return located
			fallback ??= located
			continue
		}
		if (existsSync(candidates[0])) {
			fallback ??= { file: candidates[0], line, column }
		}
	}
	return fallback
}

// ---------------------------------------------------------------------------
// Dev mode alias resolution
// ---------------------------------------------------------------------------

const PNGINE_INTERNAL_MODULES = [
	"worker.js",
	"worker-viewer.js",
	"gpu.js",
	"gpu-resource-pass-commands.js",
	"anim.js",
	"extract.js",
	"audio.js",
	"init.js",
	"loader.js",
	"viewer-init.js",
	"viewer.js",
	"compiler.js",
	"enums.js",
]

function getPngineAliases(): Record<string, string> {
	let srcDir: string
	try {
		const pkgPath = require.resolve("pngine/package.json")
		srcDir = join(dirname(pkgPath), "src")
		// Check if src/ exists (development install), fall back to dist/
		statSync(srcDir)
	} catch {
		try {
			const pkgPath = require.resolve("pngine/package.json")
			srcDir = join(dirname(pkgPath), "dist")
		} catch {
			return {}
		}
	}

	const aliases: Record<string, string> = {
		pngine: join(srcDir, "index.js"),
	}

	for (const mod of PNGINE_INTERNAL_MODULES) {
		aliases[`./${mod}`] = join(srcDir, mod)
	}

	return aliases
}

// ---------------------------------------------------------------------------
// Plugin factory
// ---------------------------------------------------------------------------

const VIRTUAL_COMPILE_PREFIX = "\0pngine-compile:"
const PNGINE_QUERY = "?png"

export function pnginePlugin(userOpts: PnginePluginOptions = {}): PluginOption[] {
	const opts = { ...defaults, ...userOpts }
	opts.compileOptions = { ...defaults.compileOptions, ...userOpts.compileOptions }

	let isDev = false
	let devServer: ViteDevServer | undefined
	let ignoredWatcher: IgnoredPathWatcher | undefined
	let launcherPromise: Promise<Launcher> | undefined
	const launcher = () =>
		(launcherPromise ??= Promise.resolve().then(() => resolveLauncher({ pngineBin: opts.pngineBin })))

	// -----------------------------------------------------------------------
	// Plugin 1: Configuration (enforce: "pre")
	// -----------------------------------------------------------------------
	const configPlugin: PluginOption = {
		name: "vite-plugin-pngine:config",
		enforce: "pre",

		config(config: UserConfig, { mode }: { mode: string }) {
			isDev = mode === "development"

			if (!config.define) config.define = {}
			config.define["DEBUG"] = JSON.stringify(isDev)

			if (!config.assetsInclude) config.assetsInclude = []
			if (Array.isArray(config.assetsInclude)) {
				config.assetsInclude.push("**/*.wasm")
			}

			if (opts.singleFile && !isDev) {
				if (!config.build) config.build = {}
				config.build.assetsInlineLimit = () => true
				config.build.chunkSizeWarningLimit = 100_000_000
				config.build.cssCodeSplit = false
				config.build.assetsDir = ""
				config.base = "./"

				if (!config.build.rollupOptions) config.build.rollupOptions = {}
				if (!config.build.rollupOptions.output) config.build.rollupOptions.output = {}

				const setOutputOpts = (out: OutputOptions) => {
					out.inlineDynamicImports = true
				}

				if (Array.isArray(config.build.rollupOptions.output)) {
					for (const o of config.build.rollupOptions.output) setOutputOpts(o as OutputOptions)
				} else {
					setOutputOpts(config.build.rollupOptions.output as OutputOptions)
				}
			}

			// Dev mode: resolve PNGine internal modules via aliases
			if (isDev) {
				const aliases = getPngineAliases()
				if (Object.keys(aliases).length > 0) {
					if (!config.resolve) config.resolve = {}
					if (!config.resolve.alias) config.resolve.alias = {}

					if (typeof config.resolve.alias === "object" && !Array.isArray(config.resolve.alias)) {
						Object.assign(config.resolve.alias, aliases)
					}
				}
			}
		},

		configureServer(server: ViteDevServer) {
			devServer = server
			ignoredWatcher = new IgnoredPathWatcher()
			const closeIgnored = () => ignoredWatcher?.close()
			server.httpServer?.once("close", closeIgnored)
			// Vite's watcher is an EventEmitter; close it with the server if the
			// HTTP server is absent (middleware mode).
			const watcherEvents = server.watcher as unknown as {
				on?: (event: string, fn: () => void) => void
			}
			watcherEvents.on?.("close", closeIgnored)
			// Serve .wasm files with correct MIME type
			server.middlewares.use((req: Connect.IncomingMessage, _res, next) => {
				if (req.url?.endsWith(".wasm")) {
					_res.setHeader("Content-Type", "application/wasm")
				}
				next()
			})
		},
	}

	// -----------------------------------------------------------------------
	// Plugin 2: Build transforms (enforce: "post")
	// -----------------------------------------------------------------------
	const buildPlugin: PluginOption = {
		name: "vite-plugin-pngine:build",
		enforce: "post",

		resolveId(source: string) {
			if (!opts.compile) return null

			if (source.endsWith(PNGINE_QUERY)) {
				const filePath = source.slice(0, -PNGINE_QUERY.length)
				if (isPngineSource(filePath)) {
					return VIRTUAL_COMPILE_PREFIX + resolve(filePath)
				}
			}
			return null
		},

		async load(id: string) {
			if (!id.startsWith(VIRTUAL_COMPILE_PREFIX)) return null

			const filePath = id.slice(VIRTUAL_COMPILE_PREFIX.length)
			try {
				const { data, inputs } = await compilePngine(
					filePath,
					effectiveCompileOptions(isDev, opts.compileOptions),
					launcher,
				)
				// Every input the manifest named is a watch dependency. `load`
				// registers them with Rollup (build) and the dev watcher (server) so
				// an edit of any kind reaches `handleHotUpdate`. Vite ignores
				// node_modules by default, so installed package fragments also go
				// through the fallback watcher and re-enter Vite's own change path.
				for (const input of inputs) {
					this.addWatchFile(input.path)
					devServer?.watcher.add(input.path)
					if (devServer !== undefined && isViteIgnoredDependency(input.path)) {
						const watcher = devServer.watcher as unknown as {
							emit: (event: string, file: string) => boolean
						}
						ignoredWatcher?.add(input.path, (event, changed) => {
							watcher.emit(event, changed)
						})
					}
				}
				const base64 = data.toString("base64")
				return `export default "data:image/png;base64,${base64}"`
			} catch (err: unknown) {
				// A newer request owns this root now; Vite asked for a version that
				// no longer exists. Do not publish it and do not cache it.
				if (err instanceof PngineCompileSupersededError) throw err
				const msg = err instanceof Error ? err.message : String(err)
				const located = locateDiagnostic(msg, filePath)
				if (located !== null) {
					// The CLI names a transitive file; make that the Vite error's
					// source instead of blaming the root that imported it. A fix is
					// still routed back to this root through the dependency index.
					addDependencyRoot(filePath, located.file)
					const detail: Record<string, unknown> = { message: msg, id: located.file }
					if (located.line !== undefined) {
						detail.loc = {
							file: located.file,
							line: located.line,
							column: located.column ?? 1,
						}
					}
					this.error(detail as { message: string; id: string })
					return null
				}
				this.error(`Failed to compile ${filePath}: ${msg}`)
				return null
			}
		},

		async handleHotUpdate({ file, server }: { file: string; server: ViteDevServer }) {
			if (!opts.compile) return

			const absPath = resolve(file)
			const roots = new Set(rootsForFile(absPath))
			// A root that has not completed its first compile yet has a module but
			// no manifest index; keep the pre-existing root-edit path working.
			const direct = server.moduleGraph.getModuleById(VIRTUAL_COMPILE_PREFIX + absPath)
			if (direct !== undefined && direct !== null) roots.add(absPath)
			if (roots.size === 0) return

			const touched: any[] = []
			for (const root of roots) {
				// The edit supersedes any compile already reading the old bytes.
				const run = inFlight.get(root)
				if (run !== undefined) {
					run.controller.abort()
					inFlight.delete(root)
				}

				// Do not delete the cache here: a touch with byte-identical content
				// must still hit. The next load validates every manifest hash and
				// misses only when one actually differs.
				const mod = server.moduleGraph.getModuleById(VIRTUAL_COMPILE_PREFIX + root)
				if (mod === undefined || mod === null) continue
				server.moduleGraph.invalidateModule(mod)
				touched.push(mod, ...(mod.importers ?? []))
			}

			const unique = [...new Set(touched)]
			return unique.length > 0 ? unique : undefined
		},

		generateBundle(_options: unknown, bundle: Record<string, OutputChunk | OutputAsset>) {
			if (!opts.singleFile || isDev) return

			this.info("\n")

			const files = {
				html: [] as string[],
				css: [] as string[],
				js: [] as string[],
				other: [] as string[],
			}

			for (const name of Object.keys(bundle)) {
				if (isHtmlFile.test(name)) {
					files.html.push(name)
				} else if (isCssFile.test(name)) {
					files.css.push(name)
				} else if (isJsFile.test(name)) {
					files.js.push(name)
				} else {
					files.other.push(name)
				}
			}

			const bundlesToDelete: string[] = []

			for (const htmlName of files.html) {
				const htmlChunk = bundle[htmlName] as OutputAsset
				let html = htmlChunk.source as string

				for (const jsName of files.js) {
					const jsChunk = bundle[jsName] as OutputChunk
					if (jsChunk.code != null) {
						this.info(`Inlining: ${jsName}`)
						bundlesToDelete.push(jsName)
						html = replaceScript(html, jsChunk.fileName, jsChunk.code, opts.removeViteModuleLoader)
					}
				}

				for (const cssName of files.css) {
					const cssChunk = bundle[cssName] as OutputAsset
					this.info(`Inlining: ${cssName}`)
					bundlesToDelete.push(cssName)
					html = replaceCss(html, cssChunk.fileName, cssChunk.source as string)
				}

				htmlChunk.source = html
			}

			if (opts.deleteInlinedFiles) {
				for (const name of bundlesToDelete) {
					delete bundle[name]
				}
			}

			for (const name of files.other) {
				this.info(`NOTE: asset not inlined: ${name}`)
			}
		},
	}

	return [configPlugin, buildPlugin]
}
