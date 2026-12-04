// One-off measurement probe: can the existing playground render a CURRENT-HEAD
// compile of an example on this GPU-less host through SwiftShader? Loads the
// compiled PNG through the page's file input, screenshots the canvas twice and
// reports determinism. Not part of the repository's build; evidence is copied
// into .agent/control/.
import { chromium } from "/home/agent/worktrees/pngine50/pngine/node_modules/playwright-core/index.mjs";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";

const REPO = "/home/agent/worktrees/pngine50/pngine";
const ARTIFACT = "/tmp/pngine-thumb-current.png";
const OUT = `${REPO}/.agent/control/task-p15-t1-thumbnail-swiftshader.png`;

// Compile the document at the current head. `pngine <doc>` embeds the
// compiler-selected executor by default, so this is the same artifact a
// download would carry.
execFileSync(`${REPO}/zig-out/bin/pngine`, ["examples/simple_triangle.sjon", "-o", ARTIFACT], {
  cwd: REPO,
  stdio: "pipe",
});

const args = [
  "--enable-unsafe-webgpu",
  "--use-angle=swiftshader",
  "--enable-unsafe-swiftshader",
  "--use-vulkan=swiftshader",
  "--enable-features=Vulkan",
];
const browser = await chromium.launch({ headless: true, args });
const page = await browser.newPage({ viewport: { width: 900, height: 900 } });
const consoleLines = [];
page.on("console", (m) => consoleLines.push(`${m.type()}: ${m.text()}`));
page.on("pageerror", (e) => consoleLines.push(`pageerror: ${e.message}`));

async function loadAndShoot() {
  await page.goto("http://127.0.0.1:5180/", { waitUntil: "networkidle" });
  await page.waitForFunction(() => document.querySelector("#status")?.textContent?.startsWith("Ready"), null, {
    timeout: 30000,
  });
  await page.setInputFiles("#file-input", ARTIFACT);
  await page.waitForFunction(
    () =>
      document.querySelector("#status")?.textContent?.startsWith("Loaded:") ||
      document.querySelector("#status")?.textContent?.startsWith("Error:"),
    null,
    { timeout: 30000 },
  );
  const status = await page.textContent("#status");
  await page.waitForTimeout(1000);
  return { status, shot: await page.locator("#canvas").screenshot() };
}

try {
  const adapter = await page.goto("http://127.0.0.1:5180/", { waitUntil: "networkidle" }).then(() =>
    page.evaluate(async () => {
      if (!navigator.gpu) return { ok: false, reason: "navigator.gpu undefined" };
      const a = await navigator.gpu.requestAdapter();
      if (!a) return { ok: false, reason: "requestAdapter null" };
      return { ok: true, info: a.info ?? {} };
    }),
  );
  const first = await loadAndShoot();
  const second = await loadAndShoot();
  writeFileSync(OUT, first.shot);
  const stats = await page.evaluate(async (base64) => {
    const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
    const bitmap = await createImageBitmap(new Blob([bytes], { type: "image/png" }));
    const c = new OffscreenCanvas(bitmap.width, bitmap.height);
    const ctx = c.getContext("2d");
    ctx.drawImage(bitmap, 0, 0);
    const d = ctx.getImageData(0, 0, bitmap.width, bitmap.height).data;
    let nonBlack = 0;
    const colors = new Map();
    for (let i = 0; i < d.length; i += 4) {
      if (d[i] || d[i + 1] || d[i + 2] || d[i + 3]) nonBlack++;
      const key = `${d[i]},${d[i + 1]},${d[i + 2]},${d[i + 3]}`;
      colors.set(key, (colors.get(key) ?? 0) + 1);
    }
    const center = [...d.slice((Math.floor(bitmap.height / 2) * bitmap.width + Math.floor(bitmap.width / 2)) * 4, (Math.floor(bitmap.height / 2) * bitmap.width + Math.floor(bitmap.width / 2)) * 4 + 4)];
    return {
      width: bitmap.width,
      height: bitmap.height,
      nonBlack,
      center,
      uniqueColors: colors.size,
      topColors: [...colors.entries()].sort((a, b) => b[1] - a[1]).slice(0, 5),
    };
  }, first.shot.toString("base64"));
  const sha = (buffer) => createHash("sha256").update(buffer).digest("hex");
  console.log(
    JSON.stringify(
      {
        command: "node .agent/control/task-p15-t1-thumbnail-probe.mjs",
        adapter,
        artifact: ARTIFACT,
        artifactBytes: (await import("node:fs")).statSync(ARTIFACT).size,
        firstStatus: first.status,
        secondStatus: second.status,
        screenshot: OUT,
        screenshotSha256: sha(first.shot),
        secondScreenshotSha256: sha(second.shot),
        deterministic: first.shot.equals(second.shot),
        stats,
        consoleTail: consoleLines.slice(-8),
      },
      null,
      2,
    ),
  );
} finally {
  await browser.close();
}
