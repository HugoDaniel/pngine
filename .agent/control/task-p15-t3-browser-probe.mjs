// One-off dev-server proof for VGPU-15 Task 3 steps 4/6/7. Evidence only: it
// starts the real Vite dev server (root zig-out/playground), loads the gallery
// page in headless Chromium and records the DOM/network/lifecycle counts the
// committed Playwright spec asserts. It never looks at pixel content.
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { chromium } from "/home/agent/worktrees/pngine50/pngine/node_modules/playwright-core/index.mjs";

const REPO = "/home/agent/worktrees/pngine50/pngine";
const PORT = 5183;
const BASE = `http://127.0.0.1:${PORT}`;
const INDEX = JSON.parse(readFileSync(`${REPO}/docs/plans/vgpu/15-gallery-index.json`, "utf8"));
const SHOT = `${REPO}/.agent/control/task-p15-t3-gallery-page.png`;
const OUT = `${REPO}/.agent/control/task-p15-t3-browser-metrics.json`;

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

const consoleErrors = [];
const consoleLines = [];
const pageErrors = [];
const requests = [];
let browser;
try {
  await waitForServer();
  browser = await chromium.launch({
    headless: true,
    executablePath: `${process.env.HOME}/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome`,
    env: { ...process.env, LD_LIBRARY_PATH: `${process.env.HOME}/.cache/chrome-deps` },
    args: ["--no-sandbox"],
  });
  const page = await browser.newPage({ viewport: { width: 1280, height: 900 } });
  await page.addInitScript(() => {
    const originalAdd = EventTarget.prototype.addEventListener;
    const originalRemove = EventTarget.prototype.removeEventListener;
    const counts = { added: 0, removed: 0 };
    EventTarget.prototype.addEventListener = function (...args) {
      if (this === window || this === document) counts.added += 1;
      return originalAdd.apply(this, args);
    };
    EventTarget.prototype.removeEventListener = function (...args) {
      if (this === window || this === document) counts.removed += 1;
      return originalRemove.apply(this, args);
    };
    window.__galleryListenerAudit = () => ({ ...counts, active: counts.added - counts.removed });
  });
  page.on("console", (message) => {
    consoleLines.push(`${message.type()}: ${message.text()}`);
    if (message.type() === "error") consoleErrors.push(message.text());
  });
  page.on("pageerror", (error) => pageErrors.push(error.message));
  page.on("request", (request) => requests.push({ url: request.url(), type: request.resourceType() }));

  const response = await page.goto(`${BASE}/gallery.html`, { waitUntil: "networkidle" });
  if (!response || !response.ok()) throw new Error(`gallery.html status ${response?.status()}`);
  await page.waitForFunction(() => document.querySelectorAll("#entries article").length === 228, null, {
    timeout: 30_000,
  });
  // The first visit's request list, before the deliberate navigation-away probe.
  const initialRequests = requests.slice();
  const before = await page.evaluate(() => ({
    nodes: document.getElementsByTagName("*").length,
    listeners: window.__galleryListenerAudit(),
    coverage: document.querySelector("#coverage").textContent,
    summary: document.querySelector("#summary").textContent,
  }));

  const height = await page.evaluate(() => document.documentElement.scrollHeight);
  for (let y = 0; y <= height; y += 400) {
    await page.evaluate((top) => window.scrollTo(0, top), y);
    await page.waitForTimeout(25);
  }
  await page.evaluate(() => window.scrollTo(0, document.documentElement.scrollHeight));
  await page.waitForFunction(() => [...document.images].every((image) => image.complete), null, {
    timeout: 30_000,
  });
  await page.evaluate(() => window.scrollTo(0, 0));

  const observed = await page.evaluate(() => {
    const entries = [...document.querySelectorAll("#entries article")];
    const images = [...document.querySelectorAll("#entries article img")];
    return {
      entries: entries.length,
      entriesWithImage: entries.filter((entry) => entry.querySelector(".thumb img")).length,
      images: images.length,
      loadedImages: images.filter((image) => image.complete && image.naturalWidth > 0).length,
      brokenImages: images
        .filter((image) => !image.complete || image.naturalWidth === 0)
        .map((image) => image.getAttribute("src")),
      unavailableLabels: entries.filter((entry) => entry.querySelector(".unavailable")).length,
      unavailableWithoutImage: entries.filter(
        (entry) => entry.querySelector(".unavailable") && !entry.querySelector(".thumb img"),
      ).length,
      capabilityBadges: document.querySelectorAll("#entries .cap").length,
      nodesAfterScroll: document.getElementsByTagName("*").length,
      listenersAfterScroll: window.__galleryListenerAudit(),
      firstEntry: entries[0]?.querySelector(".name")?.textContent ?? null,
      lastEntry: entries.at(-1)?.querySelector(".name")?.textContent ?? null,
      firstPayload: entries[0]?.querySelector(".payload-size")?.textContent ?? null,
      firstCapabilities: entries[0]?.querySelectorAll(".cap").length ?? 0,
    };
  });

  // Leave and return: listener counts and DOM size must be stable and no error
  // may surface from a handler left behind by the first visit.
  const navigationErrors = [];
  const onPageError = (error) => navigationErrors.push(error.message);
  page.on("pageerror", onPageError);
  await page.goto("about:blank");
  await page.goto(`${BASE}/gallery.html`);
  await page.waitForFunction(() => document.querySelectorAll("#entries article").length === 228, null, {
    timeout: 30_000,
  });
  page.off("pageerror", onPageError);
  const afterNavigation = await page.evaluate(() => ({
    nodes: document.getElementsByTagName("*").length,
    listeners: window.__galleryListenerAudit(),
  }));

  const facts = initialRequests.filter((request) => request.type === "fetch" || request.type === "xhr");
  const jsonPaths = initialRequests
    .filter((request) => new URL(request.url).pathname.endsWith(".json"))
    .map((request) => new URL(request.url).pathname);
  const byType = {};
  for (const request of initialRequests) byType[request.type] = (byType[request.type] ?? 0) + 1;

  const committed = INDEX.documents.filter((entry) => entry.thumbnail.state === "committed").length;
  const unavailable = INDEX.documents.length - committed;
  const checks = [
    ["coverage sentence is the index sentence", before.coverage === INDEX.coverage.sentence],
    ["228 entries rendered", observed.entries === INDEX.documents.length],
    ["every committed entry has an image", observed.entriesWithImage === committed],
    ["all committed images loaded", observed.loadedImages === committed && observed.images === committed],
    ["no broken image", observed.brokenImages.length === 0],
    ["every unavailable entry explains itself", observed.unavailableLabels === unavailable],
    ["no unavailable entry has an image", observed.unavailableWithoutImage === unavailable],
    ["9 capability badges per entry", observed.capabilityBadges === INDEX.surfaces.length * INDEX.documents.length],
    ["scroll leaves the DOM node count unchanged", observed.nodesAfterScroll === before.nodes],
    ["scroll leaves the listener count unchanged", observed.listenersAfterScroll.active === before.listeners.active],
    ["navigation returns the same DOM size", afterNavigation.nodes === before.nodes],
    ["listeners do not accumulate across navigation", afterNavigation.listeners.active === before.listeners.active],
    ["exactly one fetch/xhr, for gallery.json", facts.length === 1 && facts[0].url === `${BASE}/gallery.json`],
    ["gallery.json is the only .json request", jsonPaths.length === 1 && jsonPaths[0] === "/gallery.json"],
    ["no page errors", pageErrors.length === 0 && navigationErrors.length === 0],
    ["no console errors", consoleErrors.length === 0],
  ];
  const failures = checks.filter(([, ok]) => !ok).map(([name]) => name);

  writeFileSync(SHOT, await page.screenshot({ fullPage: false }));
  const result = {
    command: "node .agent/control/task-p15-t3-browser-probe.mjs",
    url: `${BASE}/gallery.html`,
    server: serverLog.trim().split("\n").slice(-4),
    browserConsole: consoleLines,
    pageErrors,
    navigationErrors,
    requests: {
      firstVisitTotal: initialRequests.length,
      allVisitsTotal: requests.length,
      byType,
      fetchOrXhr: facts.map((request) => request.url),
      jsonPaths,
    },
    before,
    observed,
    afterNavigation,
    checks: Object.fromEntries(checks),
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
  writeFileSync(OUT, `${JSON.stringify(result, null, 2)}\n`);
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
