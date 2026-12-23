import { spawn } from 'node:child_process';
import { launchChrome, openPage, sleep } from '/Users/hugo/Dev/animader/animader/spike/tests/chrome.mjs';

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

let browser = null;
try {
  const url = await waitFor(() => {
    const m = /serving: (http:\/\/127\.0\.0\.1:\d+\/)/.exec(out);
    return m && /build 1: ok/.test(out) ? m[1] : null;
  }, 120000, 'dev server');
  console.log('url', url);

  browser = await launchChrome({ headless: true, width: 1728, height: 989 });
  const page = await openPage(browser.client, url, { width: 1728, height: 989 });
  await page.send('Emulation.setDeviceMetricsOverride', { width: 1728, height: 989, deviceScaleFactor: 2, mobile: false });
  await waitFor(() => page.eval('Boolean(window.animaderDemo)'), 60000, 'animaderDemo');
  await waitFor(() => page.eval('window.animaderDemo.state !== "loading"'), 60000, 'state');

  const state = await page.eval('window.animaderDemo.state');
  const geometry = await page.eval('window.animaderDemo.geometry');
  const showKeys = await page.eval('Object.keys(window.animaderDemo.show ?? {})');
  const prototypeKeys = await page.eval('Object.keys(Object.getPrototypeOf(window.animaderDemo.show ?? {}))');
  const info = await page.eval('({state: window.animaderDemo.state, tick: window.animaderDemo.tick, tickRate: window.animaderDemo.meta?.ticksPerSecond ?? null, seconds: window.animaderDemo.hostSeconds, error: window.animaderDemo.error, scoreBytes: window.animaderDemo.scoreBytes})');
  console.log(JSON.stringify({ state, info, geometry, showKeys, prototypeKeys }, null, 2));

  // Seek into the heavy middle/late section and measure rAF deltas while playing.
  const seek = await page.eval(`(async () => {
    const s = window.animaderDemo.show;
    if (!s) return { error: 'no show' };
    const seekFn = s.seek ?? s.actions?.seek;
    if (typeof seekFn !== 'function') return { error: 'no seek', keys: Object.keys(s) };
    await seekFn.call(s, 7000);
    return { state: window.animaderDemo.state, tick: window.animaderDemo.tick };
  })()`);
  console.log('seek', JSON.stringify(seek));

  const start = await page.eval(`(async () => {
    const s = window.animaderDemo.show;
    const fn = s.start ?? s.play ?? s.actions?.start;
    if (typeof fn === 'function') { await fn.call(s); return 'started'; }
    return 'no-start';
  })()`);
  console.log('start', start);
  await sleep(1000);

  await page.eval(`(() => {
    window.__frames = [];
    let last = performance.now();
    const loop = (t) => {
      window.__frames.push(t - last);
      last = t;
      if (window.__frames.length < 2000) requestAnimationFrame(loop);
    };
    requestAnimationFrame(loop);
    return true;
  })()`);
  const tick0 = await page.eval('window.animaderDemo.tick');
  await sleep(6000);
  const tick1 = await page.eval('window.animaderDemo.tick');
  const frames = await page.eval('window.__frames.slice()');
  const after = await page.eval('({state: window.animaderDemo.state, tick: window.animaderDemo.tick, error: window.animaderDemo.error, notes: window.animaderDemo.notes})');
  const sorted = [...frames].sort((a, b) => a - b);
  const q = (p) => sorted[Math.min(sorted.length - 1, Math.floor(p * (sorted.length - 1)))];
  console.log(JSON.stringify({
    geometry2: await page.eval('window.animaderDemo.geometry'),
    tick0, tick1, ticksPerSecond: (tick1 - tick0) / 6,
    frames: frames.length,
    frameMs: { p50: q(0.5), p90: q(0.9), p99: q(0.99), max: sorted[sorted.length - 1] },
    over16: frames.filter((x) => x > 16.7).length,
    over25: frames.filter((x) => x > 25).length,
    over33: frames.filter((x) => x > 33).length,
    after,
    pageErrors: page.errors,
  }, null, 2));
  await page.close();
} finally {
  child.kill('SIGTERM');
  await sleep(500);
  if (browser) await browser.close();
}
