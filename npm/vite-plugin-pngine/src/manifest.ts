/**
 * The compile manifest, as the pngine CLI writes it (`--manifest <path>`).
 *
 * The Vite plugin never parses SJON/WGSL to discover dependencies. It reads
 * this one record of the bytes the compile actually consumed and then asks
 * the filesystem whether those exact bytes are still there. That is the whole
 * content-addressed cache: mtimes are not consulted at all, so touching a file
 * is a hit and a same-mtime content edit is a miss.
 *
 * Its counterpart is the failed-attempt record (`parseFailedAttempt`): what a
 * compile that produced nothing did read, and the paths it tried for what it
 * could not. A first build that names a shader not yet written learns from it
 * which file to wait for.
 */

import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import { isAbsolute } from "node:path"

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

/** The input rows of a record: the fields the cache hashes and the watcher watches. */
function parseInputs(raw: unknown): ManifestInput[] {
	if (!Array.isArray(raw)) return fail("inputs is not an array")
	return raw.map((entry, index) => {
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
	if (!isRecord(raw.output)) return fail("output is missing")

	const inputs = parseInputs(raw.inputs)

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

export interface UnresolvedReference {
	kind: string
	/** Absolute path the resolver tried and could not read. */
	path: string
	displayPath: string
	code: string
}

export interface FailedAttempt {
	version: number
	compilerVersion: string
	/** Every file the attempt DID read, in the manifest's own row shape. */
	read: ManifestInput[]
	/** Every path it tried and could not read. */
	unresolved: UnresolvedReference[]
}

/**
 * The record a failed `--manifest` compile prints on stdout (`status:
 * "failed"`), or null when stdout carries no attempt record (an older CLI
 * prints nothing, or another refusal wrote a different object). Once a
 * document claims to be a failed-attempt record it is validated as strictly as
 * a manifest: a path the plugin cannot trust would silently stop a root from
 * recovering.
 */
export function parseFailedAttempt(text: string): FailedAttempt | null {
	let raw: unknown
	try {
		raw = JSON.parse(text)
	} catch {
		return null
	}
	if (!isRecord(raw) || raw.status !== "failed") return null

	if (raw.version !== 1) return fail(`unsupported attempt version ${String(raw.version)}`)
	if (typeof raw.compilerVersion !== "string" || raw.compilerVersion.length === 0) {
		return fail("attempt.compilerVersion is missing")
	}
	if (!Array.isArray(raw.unresolved)) return fail("attempt.unresolved is not an array")

	const unresolved: UnresolvedReference[] = raw.unresolved.map((row, index) => {
		if (!isRecord(row)) return fail(`attempt.unresolved[${index}] is not an object`)
		if (typeof row.code !== "string" || row.code.length === 0) {
			return fail(`attempt.unresolved[${index}].code is missing`)
		}
		if (typeof row.kind !== "string" || row.kind.length === 0) {
			return fail(`attempt.unresolved[${index}].kind is missing`)
		}
		// A relative spelling would resolve against the server's cwd, not the
		// project: it names no file the plugin can wait for.
		if (typeof row.path !== "string" || !isAbsolute(row.path)) {
			return fail(`attempt.unresolved[${index}].path is not an absolute path`)
		}
		if (typeof row.displayPath !== "string") {
			return fail(`attempt.unresolved[${index}].displayPath is missing`)
		}
		return { kind: row.kind, path: row.path, displayPath: row.displayPath, code: row.code }
	})

	return {
		version: 1,
		compilerVersion: raw.compilerVersion,
		read: parseInputs(raw.read),
		unresolved,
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
