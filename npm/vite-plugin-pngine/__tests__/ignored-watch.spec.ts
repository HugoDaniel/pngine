import { describe, expect, test } from "vitest"

import { IgnoredPathWatcher, type WatchDirectory } from "../src/ignored-watch.ts"

describe("IgnoredPathWatcher", () => {
	test("watches one directory, reports only registered files, and closes cleanly", () => {
		const listeners: Array<{
			directory: string
			listener: (event: "rename" | "change", filename: string | null) => void
		}> = []
		const closed: string[] = []
		const watchDirectory: WatchDirectory = (directory, listener) => {
			listeners.push({ directory, listener })
			return { close: () => closed.push(directory) }
		}
		const watcher = new IgnoredPathWatcher(watchDirectory)
		const events: Array<[string, string]> = []
		const onChange = (event: string, file: string) => events.push([event, file])

		watcher.add("/project/node_modules/@x/p/wgsl/a.wgsl", onChange)
		watcher.add("/project/node_modules/@x/p/wgsl/b.wgsl", onChange)
		watcher.add("/project/node_modules/@x/p/wgsl/a.wgsl", onChange)

		expect(listeners).toHaveLength(1)
		expect(listeners[0].directory).toBe("/project/node_modules/@x/p/wgsl")
		expect(watcher.watched()).toEqual([
			"/project/node_modules/@x/p/wgsl/a.wgsl",
			"/project/node_modules/@x/p/wgsl/b.wgsl",
		])

		listeners[0].listener("change", "a.wgsl")
		listeners[0].listener("change", "unrelated.txt")
		expect(events).toEqual([["change", "/project/node_modules/@x/p/wgsl/a.wgsl"]])

		// The directory watcher reports a rename; a path that is gone is an
		// unlink, which Vite routes through its own unlink listener.
		watcher.add("/project/node_modules/@x/p/wgsl/removed.wgsl", onChange)
		listeners[0].listener("rename", "removed.wgsl")
		expect(events.at(-1)).toEqual(["unlink", "/project/node_modules/@x/p/wgsl/removed.wgsl"])

		watcher.remove("/project/node_modules/@x/p/wgsl/a.wgsl")
		expect(watcher.watched()).toEqual([
			"/project/node_modules/@x/p/wgsl/b.wgsl",
			"/project/node_modules/@x/p/wgsl/removed.wgsl",
		])
		expect(closed).toEqual([])

		watcher.remove("/project/node_modules/@x/p/wgsl/b.wgsl")
		expect(closed).toEqual([])
		watcher.remove("/project/node_modules/@x/p/wgsl/removed.wgsl")
		expect(closed).toEqual(["/project/node_modules/@x/p/wgsl"])
		watcher.close()
		expect(closed).toEqual(["/project/node_modules/@x/p/wgsl"])
	})

	test("a directory that cannot be watched does not throw", () => {
		const watchDirectory: WatchDirectory = () => {
			throw new Error("gone")
		}
		const watcher = new IgnoredPathWatcher(watchDirectory)
		watcher.add("/project/node_modules/@x/p/wgsl/a.wgsl", () => {})
		expect(watcher.watched()).toEqual([])
		watcher.close()
	})
})
