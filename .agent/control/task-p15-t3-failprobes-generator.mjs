#!/usr/bin/env node
/**
 * Task 3 step-2 fail probes at the generator: change one index-mapping value,
 * watch the sentinel provenance test go red, restore the generator byte for
 * byte. This proves each field is copied from the measured report rather than
 * coincidentally agreeing. Evidence only; the mutations are never committed.
 */
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

const ROOT = path.resolve(import.meta.dirname, "../..");
const GENERATOR = path.join(ROOT, "scripts/measure-gallery-facts.mjs");
const original = readFileSync(GENERATOR, "utf8");

const probes = [
  ["sourceBytes", "        sourceBytes: row.sourceBytes,", "        sourceBytes: row.sourceBytes + 1,"],
  ["payloadBytes", "        payloadBytes: row.payloadBytes,", "        payloadBytes: row.payloadBytes + 1,"],
  ["payloadSha256", "        payloadSha256: row.payloadSha256,", '        payloadSha256: "0".repeat(64),'],
  [
    "capabilities",
    "        capabilities: Object.fromEntries(SURFACES.map((surface) => [surface, capabilityRecord(row, surface)])),",
    '        capabilities: Object.fromEntries(SURFACES.map((surface) => [surface, { supported: false, refusals: ["probe"] }])),',
  ],
  ["entryPoints", "        entryPoints: row.entryPoints,", "        entryPoints: [],"],
  ["pipelineCount", "        pipelineCount: row.pipelineCount,", "        pipelineCount: row.pipelineCount + 1,"],
  ["shaderCount", "        shaderCount: row.shaderCount,", "        shaderCount: row.shaderCount + 1,"],
  ["controls", "          items: row.controls.defaults.map((control) => ({ name: control.name, value: control.value })),", "          items: [],"],
  ["uniforms", "        uniforms: { count: row.uniforms.count, names: row.uniforms.names },", "        uniforms: { count: 0, names: [] },"],
];

const logs = [];
const command = [
  "--test",
  "--test-name-pattern",
  "copies every measured field",
  "tests/npm/gallery-index.test.js",
];
for (const [field, from, to] of probes) {
  if (original.split(from).length !== 2) throw new Error(`${field}: mutation target is not unique: ${from}`);
  writeFileSync(GENERATOR, original.replace(from, to));
  const result = spawnSync(process.execPath, command, { cwd: ROOT, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  const output = `${result.stdout}\n${result.stderr}`;
  const firstFailure = output
    .split(/\r?\n/)
    .find((line) => /✖|AssertionError|expected|actual/.test(line) && !/failing tests/.test(line));
  const red = result.status !== 0;
  writeFileSync(GENERATOR, original);
  logs.push({ field, red, exit: result.status, evidence: firstFailure ?? "(no failure line)" });
  process.stdout.write(`${field}: ${red ? "RED" : "STILL GREEN"} exit=${result.status} ${firstFailure ?? ""}\n`);
}
if (readFileSync(GENERATOR, "utf8") !== original) throw new Error("generator was not restored byte-for-byte");
process.stdout.write(`restored: ${Buffer.byteLength(original)} bytes byte-identical\n`);
writeFileSync(
  path.join(ROOT, ".agent/control/task-p15-t3-failprobes-generator.json"),
  `${JSON.stringify(logs, null, 2)}\n`,
);
if (logs.some((log) => !log.red)) process.exitCode = 1;
