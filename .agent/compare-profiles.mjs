import { readFileSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';

const files = process.argv.slice(2);
const s = { str: null };
function nameOf(i) { return i == null ? '' : s.str[i] ?? ''; }
function quant(xs) {
  const a = [...xs].sort((x, y) => x - y);
  const q = (p) => a[Math.min(a.length - 1, Math.floor(p * (a.length - 1)))];
  return { n: a.length, p50: +q(0.5).toFixed(2), p90: +q(0.9).toFixed(2), p99: +q(0.99).toFixed(2), max: +a[a.length - 1].toFixed(2) };
}
function summarize(file) {
  const j = JSON.parse(gunzipSync(readFileSync(file)).toString());
  s.str = j.shared.stringArray;
  const out = { file, span: +(j.meta.profilingEndTime - j.meta.profilingStartTime).toFixed(0), threads: [] };
  for (const t of j.threads) {
    const m = t.markers;
    if (!m) continue;
    const names = new Map();
    for (let i = 0; i < m.length; i += 1) names.set(nameOf(m.name[i]), (names.get(nameOf(m.name[i])) ?? 0) + 1);
    const raf = names.get('requestAnimationFrame callbacks');
    const submit = names.get('WebGPU: QueueSubmit');
    const snap = names.get('PCanvasManager::Msg_GetSnapshot');
    const gcin = names.get('GCMinor');
    if (!raf && !submit && !snap && !gcin) continue;
    const row = { name: t.name, pid: t.pid, type: t.processType, raf: raf ?? 0, submit: submit ?? 0, snap: snap ?? 0, gc: gcin ?? 0 };
    out.threads.push(row);
  }
  // CONTENT_FRAME_TIME on any thread
  const cft = [];
  for (const t of j.threads) {
    const m = t.markers;
    if (!m) continue;
    for (let i = 0; i < m.length; i += 1) {
      if (nameOf(m.name[i]) === 'CONTENT_FRAME_TIME') {
        const d = m.endTime[i] - m.startTime[i];
        if (d >= 0) cft.push(d);
      }
    }
  }
  out.contentFrameTime = cft.length ? quant(cft) : null;
  return out;
}
for (const f of files) {
  try {
    const r = summarize(f);
    console.log('\n###', f, 'span', r.span, 'ms');
    for (const t of r.threads) console.log(' ', JSON.stringify(t));
    if (r.contentFrameTime) console.log('  contentFrameTime', JSON.stringify(r.contentFrameTime));
  } catch (e) {
    console.log('ERR', f, e.message);
  }
}
