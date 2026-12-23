import { spawn } from 'node:child_process';
import { launchChrome, sleep } from '/Users/hugo/Dev/animader/animader/spike/tests/chrome.mjs';

const project = '/Users/hugo/Dev/inercia-2026/clock';
const child = spawn('/opt/homebrew/bin/animader', ['dev', project, '--no-open', '--port', '0'], {
  cwd: project,
  stdio: ['ignore', 'pipe', 'pipe'],
});
let out = '';
child.stdout.on('data', (c) => { out += c; });
child.stderr.on('data', (c) => { out += c; });

function waitFor(fn, ms, label) {
  const start = Date.now();
  return (async () => {
    for (;;) {
      const v = await fn();
      if (v) return v;
      if (Date.now() - start > ms) throw new Error(`timeout: ${label}\n${out.slice(-3000)}`);
      await sleep(100);
    }
  })();
}

async function openAtDpr(client, url, { width, height, dpr }) {
  const { targetId } = await client.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await client.send('Target.attachToTarget', { targetId, flatten: true });
  const page = {
    errors: [],
    send: (method, params) => client.send(method, params, sessionId),
    on: (method, fn) => client.on(method, fn, sessionId),
    async eval(expression) {
      const { result, exceptionDetails } = await page.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
      if (exceptionDetails) throw new Error(`page.eval failed: ${exceptionDetails.exception?.description ?? exceptionDetails.text}\n  in: ${expression}`);
      return result.value;
    },
    close: () => client.send('Target.closeTarget', { targetId }),
  };
  await page.send('Page.enable');
  await page.send('Runtime.enable');
  page.on('Runtime.exceptionThrown', ({ exceptionDetails }) => page.errors.push(exceptionDetails.exception?.description ?? exceptionDetails.text));
  await page.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: dpr, mobile: false });
  const loaded = new Promise((resolve) => page.on('Page.loadEventFired', resolve));
  await page.send('Page.navigate', { url });
  await loaded;
  return page;
}

async function benchScene(page, tick, count = 12) {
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

let browser = null;
try {
  const url = await waitFor(() => {
    const m = /serving: (http:\/\/127\.0\.0\.1:\d+\/)/.exec(out);
    return m && /build 1: ok/.test(out) ? m[1] : null;
  }, 120000, 'dev server');
  browser = await launchChrome({ headless: true, width: 1728, height: 989 });
  const page = await openAtDpr(browser.client, url, { width: 1728, height: 989, dpr: 2 });
  await waitFor(() => page.eval('Boolean(window.animaderDemo)'), 60000, 'animaderDemo');
  await waitFor(() => page.eval('window.animaderDemo.state !== "loading"'), 60000, 'state');

  const results = { geometry: await page.eval('window.animaderDemo.geometry') };
  results.simple = await benchScene(page, 1000);
  results.mid = await benchScene(page, 4000);
  results.heavy = await benchScene(page, 7000);
  results.heavy2 = await benchScene(page, 8500);
  results.late = await benchScene(page, 11000);

  await page.eval('window.animaderDemo.show.seek(7000)');
  await page.eval('window.animaderDemo.show.resume()');
  await page.eval(`(() => { window.__frames = []; let last = performance.now(); const loop = (t) => { window.__frames.push(t - last); last = t; if (window.__frames.length < 1200) requestAnimationFrame(loop); }; requestAnimationFrame(loop); return true; })()`);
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
  child.kill('SIGTERM');
  await sleep(500);
  if (browser) await browser.close();
}
