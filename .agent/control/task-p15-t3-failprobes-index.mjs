#!/usr/bin/env node
/**
 * Task 3 step-2 fail probes: perturb one index value at a time, run the
 * index-to-compiler agreement tests, record the red failure, restore the
 * committed index and byte-compare it. This is evidence, not a committed test.
 */
import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

const ROOT = path.resolve(import.meta.dirname, "../..");
const INDEX = path.join(ROOT, "docs/plans/vgpu/15-gallery-index.json");
const original = readFileSync(INDEX);
const document = () => JSON.parse(original.toString("utf8"));
const entry = (index, p) => index.documents.find((candidate) => candidate.path === p);

const probes = [
  {
    name: "sourceBytes",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").sourceBytes += 1; },
  },
  {
    name: "payloadBytes",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").payloadBytes += 1; },
  },
  {
    name: "payloadSha256",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").payloadSha256 = "0".repeat(64); },
  },
  {
    name: "capabilities",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").capabilities.node = { supported: true }; },
  },
  {
    name: "entryPoints",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").entryPoints.pop(); },
  },
  {
    name: "pipelineCount",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").pipelineCount += 1; },
  },
  {
    name: "shaderCount",
    mutate: (index) => { entry(index, "examples/simple_triangle.sjon").shaderCount += 1; },
  },
  {
    name: "controls",
    mutate: (index) => { entry(index, "examples/frame_guards.sjon").controls.items[0].value = "9"; },
  },
  {
    name: "uniforms",
    mutate: (index) => { entry(index, "examples/frame_guards.sjon").uniforms.names = ["probe"]; },
  },
];

const logs = [];
const command = ["--test", "--test-name-pattern", "compiles|matches", "tests/npm/gallery-agreement.test.js"];
for (const probe of probes) {
  const index = document();
  probe.mutate(index);
  writeFileSync(INDEX, `${JSON.stringify(index, null, 2)}\n`);
  const result = spawnSync(process.execPath, command, { cwd: ROOT, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  const output = `${result.stdout}\n${result.stderr}`;
  const failed = result.status !== 0;
  const firstFailure = output
    .split(/\r?\n/)
    .find((line) => /✖|AssertionError|expected|actual/.test(line) && !/failing tests/.test(line));
  writeFileSync(INDEX, original);
  logs.push({ field: probe.name, red: failed, exit: result.status, evidence: firstFailure ?? "(no failure line)" });
  process.stdout.write(`${probe.name}: ${failed ? "RED" : "STILL GREEN"} exit=${result.status} ${firstFailure ?? ""}\n`);
}
const restored = readFileSync(INDEX);
if (!restored.equals(original)) throw new Error("index was not restored byte-for-byte");
process.stdout.write(`restored: ${restored.length} bytes byte-identical\n`);
writeFileSync(
  path.join(ROOT, ".agent/control/task-p15-t3-failprobes-index.json"),
  `${JSON.stringify(logs, null, 2)}\n`,
);
if (logs.some((log) => !log.red)) process.exitCode = 1;
