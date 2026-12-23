# vite-plugin-pngine

Vite plugin for bundling [PNGine](https://github.com/HugoDaniel/pngine) apps into single HTML files.

One `pnginePlugin()` call configures everything — dev mode aliases, WASM serving, DEBUG flag, and production single-file output.

## Install

```bash
npm install -D vite-plugin-pngine
```

## Usage

```js
// vite.config.js
import { defineConfig } from "vite"
import { pnginePlugin } from "vite-plugin-pngine"

export default defineConfig({
  plugins: [pnginePlugin()],
})
```

```html
<!-- index.html -->
<canvas id="canvas" width="512" height="512"></canvas>
<script type="module" src="./main.js"></script>
```

```js
// main.js
import { pngine, play } from "pngine"
import shaderUrl from "./shader.png"

const p = await pngine(shaderUrl, { canvas: document.getElementById("canvas") })
play(p)
```

Build with `vite build` — the output is a single `index.html` with all JS, CSS, and PNG assets inlined.

## How PNG Inlining Works

Use standard Vite static imports for your PNG files:

```js
import shaderUrl from "./shader.png"
```

The plugin sets `assetsInlineLimit` to inline all assets as base64 data URLs. The PNGine viewer's `fetch()` handles data URLs natively. No special query parameters needed.

> **Note**: Runtime string literals like `pngine("shader.png", ...)` won't be inlined by Vite. Always use static imports for single-file builds.

## Dev Mode

In development (`vite` / `vite dev`), the plugin:

- Sets up aliases so PNGine's internal modules resolve correctly
- Serves `.wasm` files with the correct `Content-Type`
- Enables `DEBUG` mode for PNGine's debug logging

No manual alias configuration needed.

## `.sjon` Source Compilation

Optionally compile `.sjon` source files to PNG at build time:

```js
// vite.config.js
pnginePlugin({ compile: true })
```

```js
// main.js
import shaderUrl from "./shader.sjon?png"
```

Requires the `pngine` CLI to be available (`npm install pngine`). `.sjon` is a
first-class CLI input. In dev mode, files are compiled on demand: one
asynchronous CLI call per miss and binary stdout (`-o -`). The CLI's
`--manifest` record is written to a unique temporary file for that same compile
and removed afterwards, so the plugin never re-parses SJON/WGSL to discover
dependencies.

The cache key is the compiler version, the effective compile options, and the
SHA-256 of every input the manifest names — the root, WGSL fragments, imported
documents, data blobs, WASM sources, and package fragments. Mtimes are not
consulted: touching a file is a hit, and a content edit that restores the old
mtime is a miss.

Every manifest input is registered as a watch dependency. Editing any of them
invalidates the virtual module and its importers, aborts the compile that edit
superseded, and recompiles the affected roots. Vite ignores `node_modules` by
default even for explicitly added paths, so installed package fragments also go
through a small directory fallback that re-enters Vite's own change pipeline.
A diagnostic that names a transitive file is surfaced as the Vite error's
source (`id`/`loc`), not as a failure of the root. Editing an unrelated file in
the same directory does nothing.

A first compile that fails because a file it names does not exist yet is
covered too. When `--manifest` is passed and the compile fails, the CLI prints
the attempt record (`status: "failed"`, `read[]`, `unresolved[]`) on stdout and
leaves the on-disk manifest untouched. The plugin watches both what the attempt
read and every unresolved absolute path it tried; when a missing file appears
(or a read input is deleted), Vite's `watchChange` hook announces an edit of
the root and rebuilds it. Older CLIs that print nothing on failure fall back to
watching only the root.

The CLI is resolved once, in this order:

1. `pngineBin` (explicit override; a missing override is an error)
2. the local build at `zig-out/bin/pngine` (the nearest `build.zig`)
3. the installed platform package (`@pngine/<platform>-<arch>`)
4. `npx --no-install pngine` (never an implicit network install)

When none exists the error names every place searched and the install command.

## Configuration

```ts
interface PnginePluginOptions {
  /** Enable single-file HTML output in production. @default true */
  singleFile?: boolean

  /** Remove Vite module loader polyfill. @default true */
  removeViteModuleLoader?: boolean

  /** Delete inlined files from output dir. @default true */
  deleteInlinedFiles?: boolean

  /** Compile .sjon source files via CLI. @default false */
  compile?: boolean

  /**
   * Explicit path to the pngine CLI. Relative paths resolve against the Vite
   * working directory. A missing override is an error; unset it to use the
   * local build, installed package, or the no-network npx fallback.
   * @default undefined
   */
  pngineBin?: string

  /** CLI compile options (when compile: true). */
  compileOptions?: {
    /** Embed executor WASM in PNG. @default true */
    embed?: boolean
    /** Minify WGSL shaders. @default true in production */
    minify?: boolean
  }
}
```

### `singleFile`

When `true` (default), the production build inlines all JS and CSS into the HTML file. Set to `false` if you want standard Vite output with separate files.

### `deleteInlinedFiles`

When `true` (default), inlined JS/CSS files are removed from the output directory. Set to `false` to keep them (useful for source maps or debugging).

### `compile`

When `true`, `.sjon` source files can be imported with the `?png` query. The plugin compiles them to PNG using the `pngine` CLI. Results are cached by compiler version, the effective `compileOptions`, and every input content hash from the compile manifest; an option change or a same-mtime content edit misses. Compilation is asynchronous, writes the PNG to stdout, and the only temporary file is the manifest for that compile, removed on success and failure alike.

## Examples

See the `examples/` directory:

- **`vite-basic/`** — Minimal single-file PNGine app
- **`vite-gallery/`** — Multiple shaders in a gallery layout, CSS, single HTML output

## How It Works

The plugin is split into two Vite plugins:

1. **`vite-plugin-pngine:config`** (enforce: `"pre"`) — Sets Vite build config for asset inlining, configures dev aliases, adds WASM middleware
2. **`vite-plugin-pngine:build`** (enforce: `"post"`) — Handles `.sjon` compilation and the `generateBundle` hook that inlines JS/CSS into HTML

The singlefile logic is adapted from [vite-plugin-singlefile](https://github.com/nicolo-ribaudo/vite-plugin-singlefile):
- JS: `<script src="...">` → `<script>` with inlined code
- CSS: `<link href="...">` → `<style>` with inlined styles
- Assets: Vite's `assetsInlineLimit` converts them to data URLs

## License

CC0-1.0

## Compatibility

Vite 5.4.11+, 6, 7, and 8. Node 18+.
