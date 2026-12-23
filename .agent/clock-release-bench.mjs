import { startServer, launchChrome, openPage, sleep } from '/Users/hugo/Dev/animader/animader/spike/tests/chrome.mjs';

const root = '/Users/hugo/clock-export-probe/out';

function waitFor(fn, ms, label) {
  const start = Date.now();
  return (async () => {
    for (;;) {
      const v = await fn();
      if (v) return v;
      if (Date.now() - start > ms) throw new Error(`timeout: ${label}`);
      await sleep(100);
    }
  })();
}

async function benchScene(page, tick, count = 16) {
  return page.eval(`(async () => {
    const s = window.animaderDemo.show;
    const times = [];
    for (let i = 0; i < ${count}; i += 1) {
      const t0 = performance.now();
      await s.seek(${tick} + i);
      times.push(performance.now() - t0);
    }
    const sorted = times.slice().sort((a, b) => a - b);
    const q = (p) => sorted[Math.min(sorted.length - 1, Math.floor(p * (sorted.length - 1)))];
    return { tick: ${tick}, times: times.map((x) => +x.toFixed(2)), p50: +q(0.5).toFixed(2), p90: +q(0.9).toFixed(2), max: +sorted[sorted.length - 1].toFixed(2) };
  })()`);
}

const server = await startServer(root);
let browser = null;
try {
  browser = await launchChrome({ headless: true, width: 1728, height: 989 });
  const page = await openPage(browser.client, server.url + '/index.html', { width: 1728, height: 989 });
  await waitFor(() => page.eval('Boolean(window.animaderDemo)'), 60000, 'animaderDemo');
  await waitFor(() => page.eval('window.animaderDemo.state !== "loading"'), 60000, 'state');

  const results = {
    geometry: await page.eval('window.animaderDemo.geometry'),
    scoreBytes: await page.eval('window.animaderDemo.scoreBytes'),
    reflectionKeys: await page.eval('Object.keys(window.animaderDemo.reflection ?? {})'),
    join: await page.eval('window.animaderDemo.join'),
  };
  for (const [name, tick] of [['simple', 1000], ['mid', 4000], ['heavy', 7000], ['heavy2', 8500], ['late', 11000]]) {
    results[name] = await benchScene(page, tick);
  }
  await page.eval('window.animaderDemo.show.seek(7000)');
  await page.eval('window.animaderDemo.show.resume()');
  await page.eval(`(() => { window.__frames = []; let last = performance.now(); const loop = (t) => { window.__frames.push(t - last); last = t; if (window.__frames.length < 2000) requestAnimationFrame(loop); }; requestAnimationFrame(loop); return true; })()`);
  const t0 = await page.eval('window.animaderDemo.tick');
  await sleep(5000);
  const t1 = await page.eval('window.animaderDemo.tick');
  const frames = await page.eval('window.__frames.slice()');
  const sorted = [...frames].sort((a, b) => a - b);
  const q = (p) => sorted[Math.min(sorted.length - 1, Math.floor(p * (sorted.length - 1)))];
  results.resume = {
    tick0: t0, tick1: t1, ticksPerSecond: (t1 - t0) / 5,
    frames: frames.length,
    frameMs: { p50: +q(0.5).toFixed(2), p90: +q(0.9).toFixed(2), p99: +q(0.99).toFixed(2), max: +sorted[sorted.length - 1].toFixed(2) },
    over25: frames.filter((x) => x > 25).length,
    state: await page.eval('window.animaderDemo.state'),
    error: await page.eval('window.animaderDemo.error'),
    pageErrors: page.errors,
  };
  console.log(JSON.stringify(results, null, 2));
  await page.close();
} finally {
  if (browser) await browser.close();
  await server.close();
}
