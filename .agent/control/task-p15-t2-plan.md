# VGPU-15 Task 2 — working plan

- [ ] RED: `tests/npm/gallery-index.test.js` (index shape, counts, thumbnails, stale gate, page gate)
- [ ] GREEN: extend `scripts/measure-gallery-facts.mjs` to measure sha256/shaderCount/source WGSL and
      render `docs/plans/vgpu/15-gallery-index.json`; `--check` compares index + page.
- [ ] GREEN: static `tools/gallery/gallery.html` reads `./gallery.json`, prints coverage sentence,
      lists entries and real images, renders "unavailable" text for the rest.
- [ ] `build.zig`: `html_files` entry, install index as `playground/gallery.json`, install the two
      committed thumbnail trees under `playground/gallery/...`; drift covers index+page via the
      existing gallery-facts step.
- [ ] Regen index; verify counts (228 docs, 76 committed = 56 snapshot docs ∪ 23 posters − 3 overlap).
- [ ] Dev-server proof (Vite + headless Chromium): entries, labels, image loads; no pixel claim.
- [ ] Five gates + evidence logs.
- [ ] Report `.agent/control/task-p15-t2-report.md`; commits (code, then report/evidence).
