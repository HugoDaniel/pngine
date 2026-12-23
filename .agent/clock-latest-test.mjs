import { startServer, launchChrome, openPage, sleep } from '/Users/hugo/Dev/animader/animader/spike/tests/chrome.mjs';

const mode = process.argv[2] ?? 'default';
const root = '/Users/hugo/clock-export-probe/out';

function waitFor(fn, ms, label) {
  const start = Date.now();
  return (async () => {
    for (;;) {
      const v = await fn().catch(() => null);
      if (v) return v;
      if (Date.now() - start > ms) throw new Error(`timeout: ${label}`);
      await sleep(100);
    }
  })();
}

const server = await startServer(root);
let browser = null;
try {
  browser = await launchChrome({ headless: true, width: 1728, height: 989 });
  const suffix = mode === 'latest' ? '?frames=latest' : '';
  const page = await openPage(browser.client, `${server.url}/index.html${suffix}`, { width: 1728, height: 989 });
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1728, height: 989, deviceScaleFactor: 2, mobile: false });
  await page.send('Emulation.setCPUThrottlingRate', { rate: Number(process.env.THROTTLE ?? 1) });
  await sleep(1500);
  await waitFor(() => page.eval('Boolean(window.animaderDemo)').catch(() => false), 60000, 'demo after dpr change');
  await waitFor(() => page.eval('window.animaderDemo.state !== "loading"').catch(() => false), 60000, 'ready');

  const geometry = await page.eval('window.animaderDemo.geometry');
  const url = await page.eval('location.href');

  // Trusted click on Start.
  await waitFor(() => page.eval('(() => { const b = document.getElementById("primary"); return b && !b.hidden && !b.disabled; })()'), 30000, 'start button');
  const pt = await page.eval('(() => { const b = document.getElementById("primary"); const r = b.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2, label: b.textContent }; })()');
  await page.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: pt.x, y: pt.y, button: 'left', clickCount: 1 });
  await page.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: pt.x, y: pt.y, button: 'left', clickCount: 1 });
  await waitFor(() => page.eval('window.animaderDemo.state === "playing"'), 30000, 'playing');

  await page.eval('window.animaderDemo.show.seek(7000)');
  await sleep(1000);
  await page.eval(`(() => { window.__frames = []; let last = performance.now(); const loop = (t) => { window.__frames.push(t - last); last = t; if (window.__frames.length < 2000) requestAnimationFrame(loop); }; requestAnimationFrame(loop); return true; })()`);
  const t0 = await page.eval('window.animaderDemo.tick');
  await sleep(5000);
  const t1 = await page.eval('window.animaderDemo.tick');
  const frames = await page.eval('window.__frames.slice()');
  const sorted = [...frames].sort((a, b) => a - b);
  const q = (p) => sorted[Math.min(sorted.length - 1, Math.floor(p * (sorted.length - 1)))];
  console.log(JSON.stringify({
    mode, url, geometry,
    startLabel: pt.label,
    tick0: t0, tick1: t1, ticksPerSecond: (t1 - t0) / 5,
    rafCount: frames.length,
    frameMs: { p50: +q(0.5).toFixed(2), p90: +q(0.9).toFixed(2), p99: +q(0.99).toFixed(2), max: +sorted[sorted.length - 1].toFixed(2) },
    over25: frames.filter((x) => x > 25).length,
    state: await page.eval('window.animaderDemo.state'),
    error: await page.eval('window.animaderDemo.error'),
    pageErrors: page.errors,
  }, null, 2));
  await page.close();
} finally {
  if (browser) await browser.close();
  await server.close();
}
