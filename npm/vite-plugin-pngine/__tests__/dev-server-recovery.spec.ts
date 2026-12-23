/**
 * A real Vite dev server over a root whose first compile fails.
 *
 * Every other test in this directory drives the plugin's hooks by hand, the
 * way Vite is read to call them. This one asks Vite itself: its own watcher,
 * module graph and hot channel, with the real CLI. The first load of a show
 * that names a shader not yet written fails; the shader is then written; and
 * the server must tell the page on its own. What it tells it is Vite's rule
 * and the page's own: a module that accepts its own updates is updated in
 * place, and anything else reloads the page.
 *
 * This file is also the only place a real server resolves a `?png` import:
 * the resolver has to run before Vite's own, which maps the import to the
 * `.sjon` file and then fails to parse it as JavaScript.
 *
 * What this file cannot show is that the plugin's `watchChange` hook is
 * needed. macOS reports one creation to Vite as two events (an add, then a
 * change), and the change reaches the edit hook; a deleted watch file is
 * reported by Vite itself. So the page recovers here with the hook silenced,
 * and the hook-driven tests in `first-compile-recovery.spec.ts` are the ones
 * that hold it to the creation event. This file holds the outcome.
 *
 * Skips when the CLI is not built.
 */

import { afterEach, describe, expect, test } from "vitest"
import {
	cpSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	realpathSync,
	renameSync,
	rmSync,
	writeFileSync,
} from "node:fs"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import os from "node:os"
import { createServer, type ViteDevServer } from "vite"

import { pnginePlugin } from "../src/index.ts"

const CLI = fileURLToPath(new URL("../../../zig-out/bin/pngine", import.meta.url))
const EXAMPLES = fileURLToPath(new URL("../../../examples", import.meta.url))
const cliBuilt = existsSync(CLI)

const tempDirs: string[] = []
const servers: ViteDevServer[] = []

/** The real path: the watcher and the CLI both report physical directories. */
function tempDir(prefix: string): string {
	const dir = realpathSync(mkdtempSync(join(os.tmpdir(), prefix)))
	tempDirs.push(dir)
	return dir
}

/** A page whose module imports the show, the way the plugin documents it. */
function page(root: string, acceptsUpdates = false): void {
	writeFileSync(join(root, "index.html"), '<!doctype html><script type="module" src="/main.js"></script>\n')
	writeFileSync(
		join(root, "main.js"),
		'import show from "./show.sjon?png"\ndocument.title = show.slice(0, 22)\n' +
			(acceptsUpdates ? "import.meta.hot.accept()\n" : ""),
	)
}

/**
 * Make a file appear the way an editor saves a new one: written whole in
 * another directory, then renamed into place. One event, a creation. (Writing
 * it in place would be two, a creation and then a write, and the write is an
 * edit the plugin has always heard.)
 */
function appear(target: string, bytes: Buffer): void {
	const staging = realpathSync(mkdtempSync(join(os.tmpdir(), "pngine-dev-staging-")))
	try {
		const pending = join(staging, "pending")
		writeFileSync(pending, bytes)
		renameSync(pending, target)
	} finally {
		rmSync(staging, { recursive: true, force: true })
	}
}

/** The show of the other recovery tests, minus its fragment. */
function showWithoutItsFragment(root: string): string {
	cpSync(join(EXAMPLES, "test_wgsl_file.sjon"), join(root, "show.sjon"))
	mkdirSync(join(root, "lib"))
	return join(root, "lib", "test_wgsl_lib.wgsl")
}

/**
 * A dev server for a project, and every message its hot channel sends the page.
 * Pre-transformation is off: the test requests the show itself, once, and a
 * warm-up request racing it would be a second compile for the same module.
 */
async function devServer(root: string) {
	const server = await createServer({
		root,
		configFile: false,
		logLevel: "error",
		plugins: [
			...pnginePlugin({ compile: true, pngineBin: CLI, compileOptions: { embed: true, minify: false } }),
		],
		server: { host: "127.0.0.1", port: 0, preTransformRequests: false },
	})
	servers.push(server)
	await server.listen()
	const hot = server.environments.client.hot
	const said: Array<{ type: string; updates?: Array<{ path: string }> }> = []
	const send = hot.send.bind(hot)
	hot.send = (event) => {
		said.push(event)
		return send(event)
	}
	return { server, said }
}

/**
 * Transform the page's module and request the show module it imports, as a
 * browser does: one request for the page, then one for each import. The page
 * spells a virtual module as `/@id/__x00__…`; a transform takes the id itself.
 */
async function requestShow(server: ViteDevServer): Promise<string | undefined> {
	const id = await showId(server)
	return (await server.transformRequest(id))?.code
}

/** The id of the show module the page imports. */
async function showId(server: ViteDevServer): Promise<string> {
	const main = await server.transformRequest("/main.js")
	const id = main?.code.match(/"\/@id\/__x00__(pngine-compile:[^"?]*)/)?.[1]
	if (id === undefined) throw new Error(`the page does not import the show:\n${main?.code}`)
	return `\0${id}`
}

/**
 * The reloads that are the plugin's doing: Vite reports the file the update
 * was triggered by, and for this plugin that is the show or one of its files.
 * Vite's own startup reloads, from its dependency optimizer, name other files.
 */
const toldByTheShow = (event: { type: string; triggeredBy?: string }) =>
	event.type === "full-reload" && /\/(show\.sjon|[\w.-]+\.wgsl)$/.test(event.triggeredBy ?? "")

function waitFor(predicate: () => boolean, timeoutMs: number): Promise<boolean> {
	const started = Date.now()
	return new Promise((resolve) => {
		const poll = () => {
			if (predicate()) return resolve(true)
			if (Date.now() - started > timeoutMs) return resolve(false)
			setTimeout(poll, 20)
		}
		poll()
	})
}

/** Let a native watcher settle before a file appears under it. */
const settle = () => new Promise((resolve) => setTimeout(resolve, 300))

afterEach(async () => {
	for (const server of servers.splice(0)) await server.close()
	for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

describe.skipIf(!cliBuilt)("a real Vite dev server, first compile failed", () => {
	test("a page that accepts its own updates is updated in place when the shader is written", async () => {
		const root = tempDir("pngine-dev-recovery-")
		const fragment = showWithoutItsFragment(root)
		page(root, true)
		const { server, said } = await devServer(root)

		// The first request for the show fails on the fragment that is not there.
		await expect(requestShow(server)).rejects.toThrow(/test_wgsl_lib\.wgsl/)

		await settle()
		said.length = 0
		appear(fragment, readFileSync(join(EXAMPLES, "lib/test_wgsl_lib.wgsl")))

		await waitFor(() => said.some((event) => event.type === "update"), 8000)
		const told = said.find((event) => event.type === "update")
		expect(told, `the page was told: ${JSON.stringify(said)}`).toBeTruthy()
		expect(said.some((event) => event.type === "full-reload")).toBe(false)
		expect(told?.updates?.map((update) => update.path)).toContain("/main.js")

		// The next request for the show is served from a compile that worked.
		expect(await requestShow(server)).toContain("data:image/png;base64,")
	}, 20000)

	test("a page that accepts nothing is reloaded when the shader is written", async () => {
		const root = tempDir("pngine-dev-recovery-")
		const fragment = showWithoutItsFragment(root)
		page(root)
		const { server, said } = await devServer(root)

		await expect(requestShow(server)).rejects.toThrow(/test_wgsl_lib\.wgsl/)

		await settle()
		said.length = 0
		appear(fragment, readFileSync(join(EXAMPLES, "lib/test_wgsl_lib.wgsl")))

		await waitFor(() => said.some(toldByTheShow), 8000)
		expect(said.some(toldByTheShow), `the page was told: ${JSON.stringify(said)}`).toBe(true)
		// The reload asks for the show again: that request is served from a compile that worked.
		expect(await requestShow(server)).toContain("data:image/png;base64,")
	}, 20000)

	test("a fragment deleted after a good load is reported, and its return restores the page", async () => {
		const root = tempDir("pngine-dev-recovery-")
		cpSync(join(EXAMPLES, "test_wgsl_file.sjon"), join(root, "show.sjon"))
		cpSync(join(EXAMPLES, "lib"), join(root, "lib"), { recursive: true })
		const fragment = join(root, "lib", "test_wgsl_lib.wgsl")
		const kept = readFileSync(fragment)
		page(root)
		const { server, said } = await devServer(root)
		const first = await requestShow(server)
		expect(first).toContain("data:image/png;base64,")

		// Vite reports a deleted watch file itself (the entry `addWatchFile`
		// made), and the plugin announces it as a change to the root as well.
		await settle()
		said.length = 0
		rmSync(fragment)
		await waitFor(() => said.some(toldByTheShow), 8000)
		expect(said.some(toldByTheShow), `the page was told: ${JSON.stringify(said)}`).toBe(true)
		await expect(requestShow(server)).rejects.toThrow(/test_wgsl_lib\.wgsl/)

		// The fragment returns, and with it the artifact: the same bytes as before.
		said.length = 0
		appear(fragment, kept)
		await waitFor(() => said.some(toldByTheShow), 8000)
		expect(said.some(toldByTheShow), `the page was told: ${JSON.stringify(said)}`).toBe(true)
		expect(await requestShow(server)).toBe(first)
	}, 20000)

	test("a trace written beside the show reaches no root: nothing is told to the page", async () => {
		const root = tempDir("pngine-dev-quiet-")
		cpSync(join(EXAMPLES, "test_wgsl_file.sjon"), join(root, "show.sjon"))
		cpSync(join(EXAMPLES, "lib"), join(root, "lib"), { recursive: true })
		page(root)
		const { server, said } = await devServer(root)

		const first = await requestShow(server)
		expect(first).toContain("data:image/png;base64,")
		const show = server.environments.client.moduleGraph.getModuleById(await showId(server))
		expect(show).toBeTruthy()

		// Vite's dependency optimizer reloads the page once on its own, after
		// its first crawl. That is not this plugin's doing; let it finish.
		await server.waitForRequestsIdle()
		await settle()
		const invalidationBefore = show?.invalidationState

		// A profiler trace, a report and a shader nobody imports.
		said.length = 0
		mkdirSync(join(root, "tmp"))
		writeFileSync(join(root, "tmp/profile-trace.json"), JSON.stringify({ passes: [] }))
		writeFileSync(join(root, "report.json"), '{"passes":[]}')
		writeFileSync(join(root, "lib/unused.wgsl"), "fn unused() -> f32 { return 1.0; }\n")

		await new Promise((resolve) => setTimeout(resolve, 700))
		// The show's module was not invalidated, so nothing asked for it again:
		// no compile ran. And the page was told nothing about the show.
		expect(show?.invalidationState).toBe(invalidationBefore)
		expect(said.filter(toldByTheShow)).toEqual([])
		expect(said.filter((event) => event.type === "update")).toEqual([])
		expect(await requestShow(server)).toBe(first)
	}, 20000)
})
