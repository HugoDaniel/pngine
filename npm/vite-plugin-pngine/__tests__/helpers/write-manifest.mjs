#!/usr/bin/env node
// Write the minimum v1 compile manifest a plugin fake needs:
// `node write-manifest.mjs <manifest> <root> [version] [deps-json]`.
// `deps-json` is an optional JSON array of `{kind, path}`.
import { createHash } from "node:crypto"
import { readFileSync, writeFileSync } from "node:fs"
import { resolve } from "node:path"

const [manifestPath, input, version = "test-compiler", depsJson] = process.argv.slice(2)
if (!manifestPath || !input) process.exit(0)

const hash = (bytes) => createHash("sha256").update(bytes).digest("hex")
const inputs = []
const add = (kind, file) => {
	const path = resolve(file)
	const bytes = readFileSync(path)
	inputs.push({ kind, path, displayPath: path, sha256: hash(bytes), size: bytes.length })
}

add("sjon-root", input)
if (depsJson) {
	for (const dep of JSON.parse(depsJson)) add(dep.kind, dep.path)
}

const empty = hash(Buffer.alloc(0))
writeFileSync(
	manifestPath,
	JSON.stringify({
		version: 1,
		compilerVersion: version,
		root: resolve(input),
		options: { embedExecutor: true, minifyShaders: false, validateShaders: true, executorsDir: null },
		optionsHash: "a".repeat(64),
		inputs,
		output: { path: null, sha256: empty, size: 0 },
	}),
)
