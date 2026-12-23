import { readFileSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';

const j = JSON.parse(gunzipSync(readFileSync(process.argv[2])).toString());
const s = j.shared;
const str = s.stringArray;
const nameOf = (i) => (i == null ? '' : str[i] ?? '');
const targetPid = process.argv[3] ?? null;
const markerFilter = process.argv[4] ? new RegExp(process.argv[4], 'i') : null;

function quantiles(xs) {
  const a = [...xs].sort((x, y) => x - y);
  const q = (p) => a[Math.min(a.length - 1, Math.floor(p * (a.length - 1)))];
  return { n: a.length, min: a[0], p50: q(0.5), p90: q(0.9), p99: q(0.99), max: a[a.length - 1] };
}

for (const t of j.threads) {
  if (targetPid && t.pid !== targetPid) continue;
  const m = t.markers;
  if (!m || !m.length) continue;
  const byName = new Map();
  for (let i = 0; i < m.length; i += 1) {
    const n = nameOf(m.name[i]);
    if (markerFilter && !markerFilter.test(n)) continue;
    const arr = byName.get(n) ?? [];
    arr.push(i);
    byName.set(n, arr);
  }
  if (byName.size === 0) continue;
  console.log(`\n== ${t.name} pid=${t.pid} tid=${t.tid} type=${t.processType} proc=${t.processName} samples=${t.samples?.length ?? 0} markers=${m.length}`);
  for (const [name, idxs] of [...byName.entries()].sort((a, b) => b[1].length - a[1].length)) {
    const starts = idxs.map((i) => m.startTime[i]).filter((x) => typeof x === 'number').sort((a, b) => a - b);
    const gaps = [];
    for (let i = 1; i < starts.length; i += 1) gaps.push(starts[i] - starts[i - 1]);
    const dur = idxs.map((i) => {
      const st = m.startTime[i], en = m.endTime[i];
      return typeof st === 'number' && typeof en === 'number' ? en - st : null;
    }).filter((x) => x !== null && x >= 0);
    console.log(`  ${name}: count=${idxs.length}${gaps.length ? ' gap=' + JSON.stringify(quantiles(gaps)).replace(/"/g, '') : ''}${dur.length ? ' dur=' + JSON.stringify(quantiles(dur)).replace(/"/g, '') : ''}`);
  }
}
