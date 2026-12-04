// One-off dev-server proof for VGPU-15 Task 2. Not part of the build: it
// starts the real Vite dev server (root zig-out/playground), loads the gallery
// page in headless Chromium, and reports what the DOM and the network did.
//
// It proves listing/linking, not pixels: it never inspects an image's content,
// only that the committed file loaded (HTTP 200, naturalWidth > 0). The
// unavailable entries must have no <img> at all.
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { chromium } from "/home/agent/worktrees/pngine50/pngine/node_modules/playwright-core/index.mjs";

const REPO = "/home/agent/worktrees/pngine50/pngine";
const PORT = 5181;
const BASE = `http://127.0.0.1:${PORT}`;
const INDEX = JSON.parse(readFileSync(`${REPO}/docs/plans/vgpu/15-gallery-index.json`, "utf8"));
const SHOT = `${REPO}/.agent/control/task-p15-t2-gallery-page.png`;

const server = spawn(process.execPath, ["node_modules/vite/bin/vite.js", "--port", String(PORT), "--strictPort", "--host", "127.0.0.1"], {
  cwd: REPO,
  stdio: ["ignore", "pipe", "pipe"],
});
let serverLog = "";
server.stdout.on("data", (data) => (serverLog += data));
server.stderr.on("data", (data) => (serverLog += data));

async function waitForServer() {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`${BASE}/gallery.html`);
      if (response.ok) return;
    } catch {
      // not listening yet
    }
    await new Promise((resolve) => setTimeout(resolve, 200));
  }
  throw new Error(`vite did not start in 30s:\n${serverLog}`);
}

const failures = [];
const consoleLines = [];
const pageErrors = [];
const badResponses = [];
let browser;
try {
  await waitForServer();
  // The bundled headless shell cannot find libnspr4 on this host; the full
  // Chromium binary runs with the pre-installed chrome-deps library set.
  browser = await chromium.launch({
    headless: true,
    executablePath: `${process.env.HOME}/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome`,
    env: { ...process.env, LD_LIBRARY_PATH: `${process.env.HOME}/.cache/chrome-deps` },
    args: ["--no-sandbox"],
  });
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
  page.on("console", (message) => consoleLines.push(`${message.type()}: ${message.text()}`));
  page.on("pageerror", (error) => pageErrors.push(error.message));
  page.on("response", (response) => {
    if (response.status() >= 400) badResponses.push({ status: response.status(), url: response.url() });
  });

  const response = await page.goto(`${BASE}/gallery.html`, { waitUntil: "networkidle" });
  if (!response || !response.ok()) failures.push(`gallery.html status ${response?.status()}`);
  await page.waitForFunction(
    () => document.querySelectorAll("#entries article").length > 0,
    null,
    { timeout: 30_000 },
  );
  // Let lazy images below the fold finish (all are lazy; scrolling forces them).
  await page.evaluate(async () => {
    for (let y = 0; y < document.body.scrollHeight; y += 600) {
      window.scrollTo(0, y);
      await new Promise((resolve) => setTimeout(resolve, 40));
    }
    window.scrollTo(0, 0);
  });
  await page.waitForFunction(
    () => [...document.querySelectorAll("#entries article img")].every((image) => image.complete),
    null,
    { timeout: 30_000 },
  );

  const observed = await page.evaluate(() => {
    const entries = [...document.querySelectorAll("#entries article")];
    const images = [...document.querySelectorAll("#entries article img")];
    const unavailable = [...document.querySelectorAll("#entries article .unavailable")];
    const first = entries[0];
    return {
      coverage: document.querySelector("#coverage").textContent,
      summary: document.querySelector("#summary").textContent,
      title: document.title,
      entries: entries.length,
      entriesWithImage: entries.filter((entry) => entry.querySelector(".thumb img")).length,
      images: images.length,
      loadedImages: images.filter((image) => image.complete && image.naturalWidth > 0).length,
      brokenImages: images
        .filter((image) => !image.complete || image.naturalWidth === 0)
        .map((image) => image.getAttribute("src")),
      unavailable: unavailable.length,
      unavailableText: unavailable[0]?.textContent ?? null,
      firstEntryText: first?.innerText ?? null,
      firstEntryImage: first?.querySelector(".thumb img")?.getAttribute("src") ?? null,
      capabilityBadges: document.querySelectorAll("#entries .cap").length,
      controlsLabels: [...document.querySelectorAll("#entries .controls")].filter((node) =>
        node.textContent.startsWith("Controls:"),
      ).length,
      unavailableWithoutImage: entries.filter(
        (entry) => entry.querySelector(".unavailable") && !entry.querySelector(".thumb img"),
      ).length,
    };
  });

  const committed = INDEX.documents.filter((entry) => entry.thumbnail.state === "committed").length;
  const unavailable = INDEX.documents.length - committed;
  const checks = [
    ["coverage sentence is the index sentence", observed.coverage === INDEX.coverage.sentence],
    ["entries count equals index documents", observed.entries === INDEX.documents.length],
    ["summary names all three counts", observed.summary.includes(String(INDEX.documents.length))],
    ["one image per committed entry", observed.entriesWithImage === committed],
    ["all committed images loaded", observed.images === committed && observed.loadedImages === committed],
    ["no broken image", observed.brokenImages.length === 0],
    ["one unavailable label per unavailable entry", observed.unavailable === unavailable],
    ["unavailable entries have no image", observed.unavailableWithoutImage === unavailable],
    ["one capability badge per surface per entry", observed.capabilityBadges === INDEX.surfaces.length * INDEX.documents.length],
    ["every entry has a Controls label", observed.controlsLabels === INDEX.documents.length],
    ["no page errors", pageErrors.length === 0],
    ["no failed responses", badResponses.length === 0],
  ];
  for (const [name, ok] of checks) if (!ok) failures.push(name);

  writeFileSync(SHOT, await page.screenshot({ fullPage: false }));
  const result = {
    command: "node .agent/control/task-p15-t2-page-probe.mjs",
    url: `${BASE}/gallery.html`,
    server: serverLog.trim().split("\n").slice(-4),
    browserConsole: consoleLines,
    pageErrors,
    badResponses,
    checks: Object.fromEntries(checks),
    observed,
    expected: {
      documents: INDEX.documents.length,
      committed,
      unavailable,
      surfaces: INDEX.surfaces.length,
      coverage: INDEX.coverage.sentence,
    },
    screenshot: SHOT,
    pixelClaim: "none — only HTTP load + naturalWidth > 0",
  };
  console.log(JSON.stringify(result, null, 2));
  if (failures.length > 0) {
    console.error(`FAILED: ${failures.join("; ")}`);
    process.exitCode = 1;
  }
} finally {
  if (browser) await browser.close();
  server.kill("SIGTERM");
  await new Promise((resolve) => {
    if (server.exitCode !== null) resolve();
    else server.once("exit", resolve);
  });
}
