import { readFileSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';

const file = process.argv[2];
if (!file) throw new Error('usage: node analyze-profile.mjs <profile.json.gz>');
const j = JSON.parse(gunzipSync(readFileSync(file)).toString());
const s = j.shared;
const strings = s.stringArray;
const funcs = s.funcTable;
const frames = s.frameTable;
const stacks = s.stackTable;
const resources = s.resourceTable;

const nameOf = (i) => (i === null || i === undefined ? '' : strings[i] ?? '');
const resourceName = (i) => (i === null || i === undefined ? '' : nameOf(resources.name?.[i]));
const funcName = (fi) => (fi === null || fi === undefined ? '' : nameOf(funcs.name[fi]));
const funcFile = (fi) => {
  if (fi === null || fi === undefined) return '';
  const res = funcs.resource?.[fi];
  const rn = resourceName(res);
  return rn || nameOf(funcs.source?.[fi]);
};
const frameFunc = (frameIdx) => frames.func[frameIdx];

function stackFrames(stackIdx) {
  const out = [];
  let i = stackIdx;
  let guard = 0;
  while (i !== null && i !== undefined && i >= 0 && guard++ < 800) {
    out.push(stacks.frame[i]);
    i = stacks.prefixOffset[i];
  }
  return out;
}

function weights(thread) {
  const samples = thread.samples;
  const stackArr = samples.stack;
  const w = samples.weight;
  if (typeof w === 'number') return stackArr.map(() => w);
  if (Array.isArray(w)) return w;
  return stackArr.map(() => 1);
}

function selfTimes(thread) {
  const counts = new Map();
  const stackArr = thread.samples.stack;
  const ws = weights(thread);
  for (let i = 0; i < stackArr.length; i += 1) {
    const si = stackArr[i];
    if (si === null || si === undefined) continue;
    const fi = frameFunc(si);
    counts.set(fi, (counts.get(fi) ?? 0) + ws[i]);
  }
  return [...counts.entries()]
    .map(([fi, w]) => ({ name: funcName(fi), file: funcFile(fi), w }))
    .sort((a, b) => b.w - a.w);
}

function inclusiveTimes(thread, wanted) {
  const counts = new Map();
  const stackArr = thread.samples.stack;
  const ws = weights(thread);
  for (let i = 0; i < stackArr.length; i += 1) {
    const si = stackArr[i];
    if (si === null || si === undefined) continue;
    const seen = new Set();
    for (const frameIdx of stackFrames(si)) {
      const fi = frameFunc(frameIdx);
      const name = funcName(fi);
      if (wanted && !wanted(name)) continue;
      if (seen.has(name)) continue;
      seen.add(name);
      counts.set(name, (counts.get(name) ?? 0) + ws[i]);
    }
  }
  return [...counts.entries()].sort((a, b) => b[1] - a[1]);
}

function markerCounts(thread) {
  const m = thread.markers;
  if (!m) return [];
  const byName = new Map();
  for (let i = 0; i < m.length; i += 1) {
    const n = nameOf(m.name[i]);
    byName.set(n, (byName.get(n) ?? 0) + 1);
  }
  return [...byName.entries()].sort((a, b) => b[1] - a[1]);
}

const only = process.argv[3] ? new RegExp(process.argv[3], 'i') : null;
console.log('PROFILE', file);
console.log('span ms', (j.meta.profilingEndTime - j.meta.profilingStartTime).toFixed(0), 'threads', j.threads.length);
for (const t of j.threads) {
  const n = t.samples?.length ?? 0;
  if (n < 300) continue;
  const self = selfTimes(t);
  const top = self.filter((r) => r.name && r.name !== '(root)' && r.name !== '(idle)');
  const total = top.reduce((a, r) => a + r.w, 0);
  if (total < 20) continue;
  const label = `${t.name} pid=${t.pid} tid=${t.tid} type=${t.processType} main=${t.isMainThread} proc=${t.processName}`;
  if (only && !only.test(label) && !top.some((r) => only.test(r.name) || only.test(r.file))) continue;
  console.log(`\n== ${label} samples=${n} busy=${Math.round(total)}`);
  console.log('self:', top.slice(0, 18).map((r) => `${Math.round(r.w)} ${r.name}${r.file ? ' @' + r.file : ''}`).join('\n      '));
  const inc = inclusiveTimes(t, (name) => /Pngine|pngine|uniform|draw|frame|worker|message|WebGPU|linear|layout|pack|setUniform|getUniforms|route|score|animader|pacer/i.test(name)).slice(0, 18);
  if (inc.length) console.log('inclusive:', inc.map(([name, w]) => `${Math.round(w)} ${name}`).join(' | '));
  const mc = markerCounts(t).slice(0, 12);
  if (mc.length) console.log('markers:', mc.map(([name, c]) => `${name}=${c}`).join(' | '));
}
