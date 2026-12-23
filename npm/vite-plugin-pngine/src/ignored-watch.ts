/**
 * A fallback watcher for dependency paths Vite's own watcher deliberately
 * ignores.
 *
 * Vite 7 resolves `server.watch.ignored` as the default list (which includes
 * `**\/node_modules/**`) plus the user's entries. `server.watcher.add(path)`
 * cannot un-ignore a path, so an installed package fragment would never emit a
 * change even though the compile manifest names it. This tiny directory watcher
 * covers exactly those paths and re-emits their events through the Vite
 * watcher, whose `change`/`add`/`unlink` listeners run the normal HMR and
 * `handleHotUpdate` pipeline.
 */

import { existsSync, watch, type FSWatcher } from "node:fs"
import { dirname, resolve } from "node:path"

export type WatchEvent = "change" | "add" | "unlink"

export interface DirectoryWatcher {
	close(): void
}

export type WatchDirectory = (
	directory: string,
	listener: (event: "rename" | "change", filename: string | null) => void,
) => DirectoryWatcher

export const nodeWatchDirectory: WatchDirectory = (directory, listener) =>
	watch(directory, { persistent: false }, listener) as FSWatcher

interface WatchedDirectory {
	watcher: DirectoryWatcher
	files: Set<string>
}

/**
 * Watch files by their containing directory, one native watcher per directory.
 * Only the exact registered paths are reported: a sibling file in the same
 * package directory is not a dependency and must not invalidate a root.
 *
 * The event is reported as the platform gives it. macOS delivers an edit inside
 * a watched directory as a rename, which reads here as an `add`; the plugin's
 * `watchChange` treats the appearance of a file a root already reads as a
 * change to that root, so the edit still rebuilds.
 *
 * One window is left open: a directory's native watcher is armed in the
 * platform's own time (on macOS, on another thread), so a change made in the
 * same instant the directory is first watched can go unreported. The next
 * change is reported.
 */
export class IgnoredPathWatcher {
	private readonly watchDirectory: WatchDirectory
	private readonly directories = new Map<string, WatchedDirectory>()

	constructor(watchDirectory: WatchDirectory = nodeWatchDirectory) {
		this.watchDirectory = watchDirectory
	}

	add(file: string, onChange: (event: WatchEvent, file: string) => void): void {
		const absolute = resolve(file)
		const directory = dirname(absolute)
		let entry = this.directories.get(directory)
		if (entry === undefined) {
			const files = new Set<string>()
			let watcher: DirectoryWatcher
			try {
				watcher = this.watchDirectory(directory, (event, filename) => {
					if (filename === null) {
						for (const known of files) onChange("change", known)
						return
					}
					const changed = resolve(directory, filename.toString())
					if (!files.has(changed)) return
					if (event === "change") {
						onChange("change", changed)
					} else {
						onChange(existsSync(changed) ? "add" : "unlink", changed)
					}
				})
			} catch {
				// A directory that vanished between the manifest and here has no
				// watcher to add; its root will miss on the next load and recover
				// when a new manifest names a directory that exists.
				return
			}
			entry = { watcher, files }
			this.directories.set(directory, entry)
		}
		entry.files.add(absolute)
	}

	remove(file: string): void {
		const absolute = resolve(file)
		const directory = dirname(absolute)
		const entry = this.directories.get(directory)
		if (entry === undefined) return
		entry.files.delete(absolute)
		if (entry.files.size > 0) return
		entry.watcher.close()
		this.directories.delete(directory)
	}

	close(): void {
		for (const entry of this.directories.values()) entry.watcher.close()
		this.directories.clear()
	}

	/** Test seam: the exact paths currently watched. */
	watched(): string[] {
		const files: string[] = []
		for (const entry of this.directories.values()) files.push(...entry.files)
		return files.sort()
	}
}
