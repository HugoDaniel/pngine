#!/usr/bin/env node
/**
 * Generate the first-party 2x2 PNG used by examples/static_texture.sjon.
 *
 *   node scripts/gen-static-texture.mjs          # write the committed asset
 *   node scripts/gen-static-texture.mjs --check  # fail if the bytes drift
 *
 * The image is four opaque, distinct texels:
 *
 *   top-left  red    (255, 0, 0)
 *   top-right green  (0, 255, 0)
 *   bottom-left blue (0, 0, 255)
 *   bottom-right yellow (255, 255, 0)
 *
 * Why the bytes are stable across hosts and Node versions: this script writes
 * the PNG container and the zlib stream itself, using a single stored deflate
 * block, and never calls a compressor. There is no timestamp, text chunk,
 * gamma chunk or other ancillary data. The output is therefore a pure function
 * of the four pixel values and the fixed header bytes.
 *
 * Dependency-free: Node built-ins only (no zlib, no image library).
 */

import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const ROOT = path.resolve(HERE, "..");
export const ASSET_PATH = path.join(ROOT, "examples/assets/static-texture-2x2.png");

/** The four texels, top row then bottom row, each RGBA. */
export const PIXELS = Object.freeze([
  [255, 0, 0, 255], // top-left: red
  [0, 255, 0, 255], // top-right: green
  [0, 0, 255, 255], // bottom-left: blue
  [255, 255, 0, 255], // bottom-right: yellow
]);

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n += 1) {
    let c = n;
    for (let k = 0; k < 8; k += 1) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = CRC_TABLE[(crc ^ byte) & 0xff] ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

function adler32(bytes) {
  let a = 1;
  let b = 0;
  for (const byte of bytes) {
    a = (a + byte) % 65521;
    b = (b + a) % 65521;
  }
  return ((b << 16) | a) >>> 0;
}

function u32(value) {
  const out = Buffer.alloc(4);
  out.writeUInt32BE(value >>> 0);
  return out;
}

function chunk(type, data) {
  const typeBytes = Buffer.from(type, "latin1");
  return Buffer.concat([u32(data.length), typeBytes, data, u32(crc32(Buffer.concat([typeBytes, data])))]);
}

/** Raw PNG scanlines: one filter byte (0) per row, then RGBA texels. */
export function scanlines() {
  const rows = [];
  for (let y = 0; y < 2; y += 1) {
    rows.push(Buffer.from([0]));
    for (let x = 0; x < 2; x += 1) rows.push(Buffer.from(PIXELS[y * 2 + x]));
  }
  return Buffer.concat(rows);
}

/** A deterministic zlib stream: header, one final stored block, Adler-32. */
function storedZlib(raw) {
  if (raw.length > 0xffff) throw new Error("stored block cannot exceed 65535 bytes");
  const header = Buffer.from([0x78, 0x01]);
  const block = Buffer.alloc(5);
  block[0] = 0x01; // BFINAL=1, BTYPE=00 (stored)
  block.writeUInt16LE(raw.length, 1);
  block.writeUInt16LE(~raw.length & 0xffff, 3);
  return Buffer.concat([header, block, raw, u32(adler32(raw))]);
}

export function buildPng() {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(2, 0); // width
  ihdr.writeUInt32BE(2, 4); // height
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // colour type: RGBA
  ihdr[10] = 0; // compression
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // interlace
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", ihdr),
    chunk("IDAT", storedZlib(scanlines())),
    chunk("IEND", Buffer.alloc(0)),
  ]);
}

export function pngSha256() {
  return createHash("sha256").update(buildPng()).digest("hex");
}

function main() {
  const check = process.argv.slice(2).includes("--check");
  const expected = buildPng();
  const expectedHash = createHash("sha256").update(expected).digest("hex");
  if (check) {
    if (!existsSync(ASSET_PATH)) {
      console.error(`static-texture: missing ${path.relative(ROOT, ASSET_PATH)}`);
      process.exit(1);
    }
    const actual = readFileSync(ASSET_PATH);
    if (!actual.equals(expected)) {
      const actualHash = createHash("sha256").update(actual).digest("hex");
      console.error(
        `static-texture: ${path.relative(ROOT, ASSET_PATH)} is stale ` +
          `(committed ${actualHash} != generated ${expectedHash})`,
      );
      process.exit(1);
    }
    console.log(
      `static-texture: OK — 2x2 RGBA, ${expected.length} bytes, sha256 ${expectedHash}`,
    );
    return;
  }
  mkdirSync(path.dirname(ASSET_PATH), { recursive: true });
  writeFileSync(ASSET_PATH, expected);
  console.log(
    `static-texture: wrote ${path.relative(ROOT, ASSET_PATH)} — 2x2 RGBA, ` +
      `${expected.length} bytes, sha256 ${expectedHash}`,
  );
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
