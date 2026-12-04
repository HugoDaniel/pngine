/**
 * The compile manifest, as the pngine CLI writes it (`--manifest <path>`).
 *
 * The Vite plugin never parses SJON/WGSL to discover dependencies. It reads
 * this one record of the bytes the compile actually consumed and then asks
 * the filesystem whether those exact bytes are still there. That is the whole
 * content-addressed cache: mtimes are not consulted at all, so touching a file
 * is a hit and a same-mtime content edit is a miss.
 */

import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"

export interface ManifestInput {
	kind: string
	/** Canonical absolute path. A stdin root has no watchable path, so the plugin refuses it. */
	path: string
	displayPath: string
	sha256: string
	size: number
}

export interface CompileManifest {
	version: number
	compilerVersion: string
	root: string | null
	inputs: ManifestInput[]
	output: {
		path: string | null
		sha256: string
		size: number
	}
}

function fail(message: string): never {
	throw new Error(`invalid compile manifest: ${message}`)
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null
}

/**
 * Parse and validate the manifest shape the watcher relies on. A malformed
 * manifest is a hard error: treating it as "no dependencies" would silently
 * stop watching a root, which is the defect this slice exists to remove.
 */
export function parseCompileManifest(text: string): CompileManifest {
	let raw: unknown
	try {
		raw = JSON.parse(text)
	} catch (err) {
		return fail(`not JSON (${err instanceof Error ? err.message : String(err)})`)
	}
	if (!isRecord(raw)) return fail("not an object")
	if (raw.version !== 1) return fail(`unsupported version ${String(raw.version)}`)
	if (typeof raw.compilerVersion !== "string" || raw.compilerVersion.length === 0) {
		return fail("compilerVersion is missing")
	}
	if (raw.root !== null && typeof raw.root !== "string") return fail("root is not a path or null")
	if (!Array.isArray(raw.inputs)) return fail("inputs is not an array")
	if (!isRecord(raw.output)) return fail("output is missing")

	const inputs: ManifestInput[] = raw.inputs.map((entry, index) => {
		if (!isRecord(entry)) return fail(`inputs[${index}] is not an object`)
		if (typeof entry.kind !== "string" || entry.kind.length === 0) {
			return fail(`inputs[${index}].kind is missing`)
		}
		if (typeof entry.path !== "string" || entry.path.length === 0) {
			return fail(`inputs[${index}] has no watchable path`)
		}
		if (typeof entry.displayPath !== "string") return fail(`inputs[${index}].displayPath is missing`)
		if (typeof entry.sha256 !== "string" || !/^[0-9a-f]{64}$/.test(entry.sha256)) {
			return fail(`inputs[${index}].sha256 is not a SHA-256`)
		}
		if (!Number.isInteger(entry.size) || (entry.size as number) < 0) {
			return fail(`inputs[${index}].size is not a byte count`)
		}
		return {
			kind: entry.kind,
			path: entry.path,
			displayPath: entry.displayPath,
			sha256: entry.sha256,
			size: entry.size as number,
		}
	})

	if (typeof raw.output.sha256 !== "string" || !/^[0-9a-f]{64}$/.test(raw.output.sha256)) {
		return fail("output.sha256 is not a SHA-256")
	}
	if (!Number.isInteger(raw.output.size) || (raw.output.size as number) < 0) {
		return fail("output.size is not a byte count")
	}
	if (raw.output.path !== null && typeof raw.output.path !== "string") {
		return fail("output.path is not a path or null")
	}

	return {
		version: 1,
		compilerVersion: raw.compilerVersion,
		root: raw.root,
		inputs,
		output: {
			path: raw.output.path,
			sha256: raw.output.sha256,
			size: raw.output.size as number,
		},
	}
}

/** SHA-256 and byte length of a file, or null when it cannot be read. */
export function fileContent(path: string): { sha256: string; size: number } | null {
	try {
		const bytes = readFileSync(path)
		return { sha256: createHash("sha256").update(bytes).digest("hex"), size: bytes.length }
	} catch {
		return null
	}
}

/** True when every path still carries the exact bytes the compile read. */
export function inputsStillMatch(inputs: readonly ManifestInput[]): boolean {
	if (inputs.length === 0) return false
	for (const input of inputs) {
		const current = fileContent(input.path)
		if (current === null || current.size !== input.size || current.sha256 !== input.sha256) return false
	}
	return true
}
