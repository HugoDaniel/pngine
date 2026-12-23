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
	PngineExitError,
	resolveLauncher,
	runLauncher,
	type EffectiveCompileOptions,
	type Launcher,
} from "./launcher.js"
import {
	inputsStillMatch,
	parseCompileManifest,
	parseFailedAttempt,
	type FailedAttempt,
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

/** Root → every file its last manifest or failed attempt read, for source-diagnostic attribution. */
const rootInputs = new Map<string, ManifestInput[]>()
/** Dependency path → roots whose compiles read it, for HMR invalidation. */
const dependencyRoots = new Map<string, Set<string>>()
/** Root → every path its last attempt tried for a reference it could not read. */
const rootAwaited = new Map<string, Set<string>>()
/** An awaited path → the roots waiting for it. Its creation is the event that rebuilds them. */
const awaitedRoots = new Map<string, Set<string>>()

function addRoot(index: Map<string, Set<string>>, file: string, root: string): void {
	let roots = index.get(file)
	if (roots === undefined) {
		roots = new Set()
		index.set(file, roots)
	}
	roots.add(root)
}

function removeRoot(index: Map<string, Set<string>>, file: string, root: string): void {
	const roots = index.get(file)
	if (roots === undefined) return
	roots.delete(root)
	if (roots.size === 0) index.delete(file)
}

function forgetRootDependencies(root: string): void {
	for (const input of rootInputs.get(root) ?? []) removeRoot(dependencyRoots, input.path, root)
	rootInputs.delete(root)
}

function addDependencyRoot(root: string, file: string): void {
	addRoot(dependencyRoots, file, root)
}

/**
 * Publish a compile's read set as the root's watch index. It replaces the
 * previous one, and it ends whatever the root was waiting for: a compile that
 * succeeded reads every file it was missing.
 */
function rememberInputs(root: string, inputs: ManifestInput[]): void {
	for (const file of rootAwaited.get(root) ?? []) removeRoot(awaitedRoots, file, root)
	rootAwaited.delete(root)
	forgetRootDependencies(root)
	rootInputs.set(root, inputs)
	for (const input of inputs) addDependencyRoot(root, input.path)
}

/**
 * Publish what a failed attempt knew. The files it did read are worth an
 * edit's recompile exactly as a successful manifest's inputs are; the paths it
 * tried for what it could not read are the ones to wait for. `null` is a CLI
 * that printed no record: the root then waits for nothing, and its previous
 * read index stands.
 */
function rememberAttempt(root: string, attempt: FailedAttempt | null): void {
	if (attempt === null) {
		rememberInputs(root, rootInputs.get(root) ?? [])
		return
	}
	rememberInputs(root, attempt.read)
	const awaited = new Set<string>()
	for (const row of attempt.unresolved) {
		if (awaited.has(row.path)) continue
		awaited.add(row.path)
		addRoot(awaitedRoots, row.path, root)
	}
	rootAwaited.set(root, awaited)
}

/** The paths a root's last attempt could not read: what its recovery waits for. */
function awaitedPaths(root: string): string[] {
	return [...(rootAwaited.get(root) ?? [])]
}

/** Every root an edit of `file` must rebuild: those that read it, and those waiting for it. */
function rootsForFile(file: string): string[] {
	return [...(dependencyRoots.get(file) ?? []), ...(awaitedRoots.get(file) ?? [])]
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
 *
 * A failure publishes the `--manifest` attempt record printed on stdout before
 * it is rethrown, so the root's watch index then names what the attempt read
 * and what it tried.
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
		if (err instanceof PngineExitError) {
			try {
				rememberAttempt(absPath, parseFailedAttempt(err.stdout.toString("utf8")))
			} catch (recordError) {
				// A record that will not parse must not hide the compile's own error.
				const why = recordError instanceof Error ? recordError.message : String(recordError)
				throw new Error(`${err.message}\n${why}`, { cause: err })
			}
		}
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

/**
 * The id a `?png` import resolves to: the virtual module the build plugin
 * loads the compiled PNG into, or null for any other source.
 *
 * A relative source resolves against the importing module, as a relative
 * import does. Vite's own resolver never gets to do that: it would map the
 * import to the `.sjon` file, and a `.sjon` file is not JavaScript.
 */
function resolvePngImport(source: string, importer?: string): string | null {
	if (!source.endsWith(PNGINE_QUERY)) return null
	const filePath = source.slice(0, -PNGINE_QUERY.length)
	if (!isPngineSource(filePath)) return null
	const relative = importer !== undefined && filePath.startsWith(".")
	return VIRTUAL_COMPILE_PREFIX + (relative ? resolve(dirname(importer), filePath) : resolve(filePath))
}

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

		// A `?png` import must resolve here, before Vite's own resolver: `enforce:
		// "pre"` is what puts a plugin ahead of it. The build plugin owns the
		// virtual module and gives the same answer when it is asked directly.
		resolveId(source: string, importer?: string) {
			if (!opts.compile) return null
			return resolvePngImport(source, importer)
		},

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

		resolveId(source: string, importer?: string) {
			if (!opts.compile) return null
			return resolvePngImport(source, importer)
		},

		async load(id: string) {
			if (!id.startsWith(VIRTUAL_COMPILE_PREFIX)) return null

			const filePath = id.slice(VIRTUAL_COMPILE_PREFIX.length)
			// Every path whose later change must reach this root is a watch
			// dependency. `load` registers them with Rollup (build) and the dev
			// watcher (server) so an edit of any kind reaches `handleHotUpdate`.
			// Vite ignores node_modules by default, so installed package fragments
			// also go through the fallback watcher and re-enter Vite's own change
			// path.
			const watch = (paths: Iterable<string>): void => {
				for (const file of paths) {
					this.addWatchFile(file)
					devServer?.watcher.add(file)
					if (devServer !== undefined && isViteIgnoredDependency(file)) {
						const watcher = devServer.watcher as unknown as {
							emit: (event: string, file: string) => boolean
						}
						ignoredWatcher?.add(file, (event, changed) => {
							watcher.emit(event, changed)
						})
					}
				}
			}
			try {
				const { data, inputs } = await compilePngine(
					filePath,
					effectiveCompileOptions(isDev, opts.compileOptions),
					launcher,
				)
				watch(inputs.map((input) => input.path))
				const base64 = data.toString("base64")
				return `export default "data:image/png;base64,${base64}"`
			} catch (err: unknown) {
				// A newer request owns this root now; Vite asked for a version that
				// no longer exists. Do not publish it and do not cache it.
				if (err instanceof PngineCompileSupersededError) throw err
				// The root itself, what the attempt read, and the paths it tried for
				// what it could not, are this root's dependencies until its next
				// attempt. The root is named even when nothing else is known: a
				// build that failed has no other file to wait for. Registration is
				// best effort here: the compile's own error is what Vite must hear.
				try {
					watch([
						filePath,
						...(rootInputs.get(filePath) ?? []).map((input) => input.path),
						...awaitedPaths(filePath),
					])
				} catch {
					// A watcher that refused a path must not hide why the compile failed.
				}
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

		/**
		 * A file that appears or vanishes is no edit, and Vite calls
		 * `handleHotUpdate` for an edit alone. So until now a shader that did not
		 * exist when its root first compiled could appear and nothing rebuilt,
		 * and a deleted input went unnoticed until something else was edited.
		 * `watchChange` hears every event. When a root is waiting for the file
		 * that appeared, or read the file that changed state, that root is told
		 * its own source changed, and the edit path does what it always does.
		 *
		 * A file a root already READS counts too, not only one it waits for. An
		 * appearance of a read file is a recreate, or an edit: macOS reports an
		 * edit inside a watched directory as a rename, which the fallback
		 * watcher reads as an appearance. A false alarm costs one hash check.
		 */
		async watchChange(id: string, change: { event: "create" | "delete" | "update" }) {
			if (!opts.compile || devServer === undefined || change.event === "update") return
			const file = resolve(id)
			const roots = new Set(change.event === "create" ? rootsForFile(file) : dependencyRoots.get(file) ?? [])
			if (roots.size === 0) return
			const watcher = devServer.watcher as unknown as { emit: (event: string, file: string) => boolean }
			for (const root of roots) watcher.emit("change", root)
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
