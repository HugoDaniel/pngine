import { readFileSync } from 'node:fs';
import { gunzipSync } from 'node:zlib';

const j = JSON.parse(gunzipSync(readFileSync(process.argv[2])).toString());
const s = j.shared;
const str = s.stringArray;
const F = s.funcTable;
const FR = s.frameTable;
const ST = s.stackTable;
const RES = s.resourceTable;
const nameOf = (i) => (i == null ? '' : str[i] ?? '');
const resName = (i) => (i == null ? '' : nameOf(RES.name?.[i]));
const fname = (fi) => nameOf(F.name?.[fi]);
const ffile = (fi) => {
  const r = resName(F.resource?.[fi]);
  return r || nameOf(F.source?.[fi]);
};
function stackNames(si, limit = 40) {
  const out = [];
  let i = si, g = 0;
  while (i != null && i >= 0 && g++ < limit) {
    const fi = FR.func[ST.frame[i]];
    out.push(`${fname(fi)}${ffile(fi) ? ' @' + ffile(fi) : ''}`);
    i = ST.prefixOffset[i];
  }
  return out;
}
for (const t of j.threads) {
  const arr = t.samples?.stack;
  if (!arr || arr.length < 100) continue;
  const counts = new Map();
  for (const si of arr) if (si != null) counts.set(si, (counts.get(si) ?? 0) + 1);
  const uniq = counts.size;
  const top = [...counts.entries()].sort((a, b) => b[1] - a[1]).slice(0, 4);
  const busiest = top[0];
  if (!busiest) continue;
  const share = busiest[1] / arr.length;
  if (uniq < 3) continue;
  console.log(`\n== ${t.name} pid=${t.pid} tid=${t.tid} type=${t.processType} proc=${t.processName} samples=${arr.length} uniqueStacks=${uniq} topShare=${share.toFixed(2)}`);
  console.log('  top stacks:');
  for (const [si, c] of top) {
    console.log(`  -- ${c} samples (${(c / arr.length * 100).toFixed(1)}%)`);
    console.log(stackNames(si, 14).map((n) => '       ' + n).join('\n'));
  }
}
