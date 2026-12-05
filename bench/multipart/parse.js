// Throughput of busboy on the body parse.jl gives Facil: one file between two
// small fields, written to the parser in 64 KiB pieces.
//   node bench/multipart/parse.js [MiB ...]
'use strict';
const busboy = require('busboy');
const crypto = require('crypto');

const PIECE = 64 * 1024;
const BOUNDARY = 'FacilFormBoundary0123456789abcdef';
const CT = 'multipart/form-data; boundary=' + BOUNDARY;

function payload(kind, n) {
  if (kind === 'random') return crypto.randomBytes(n);
  const line = Buffer.from('lorem ipsum dolor sit amet '.repeat(3).slice(0, 78) + '\r\n');
  const out = Buffer.alloc(n);
  for (let off = 0; off < n; off += line.length) line.copy(out, off, 0, Math.min(line.length, n - off));
  return out;
}

function form(data) {
  const field = (name, value) => Buffer.from(`--${BOUNDARY}\r\ncontent-disposition: form-data; name="${name}"\r\n\r\n${value}\r\n`);
  return Buffer.concat([
    field('title', 'upload'),
    Buffer.from(`--${BOUNDARY}\r\ncontent-disposition: form-data; name="file"; filename="data.bin"\r\ncontent-type: application/octet-stream\r\n\r\n`),
    data, Buffer.from('\r\n'),
    field('note', 'end'),
    Buffer.from(`--${BOUNDARY}--\r\n`),
  ]);
}

function parse(body) {
  return new Promise((resolve, reject) => {
    const bb = busboy({ headers: { 'content-type': CT } });
    let n = 0;
    bb.on('file', (name, file) => file.on('data', (d) => { n += d.length; }));
    bb.on('field', () => {});
    bb.on('error', reject);
    bb.on('close', () => resolve(n));
    let off = 0;
    const pump = () => {
      while (off < body.length) {
        const end = Math.min(off + PIECE, body.length);
        const ok = bb.write(body.subarray(off, end));
        off = end;
        if (!ok) return bb.once('drain', pump);
      }
      bb.end();
    };
    pump();
  });
}

async function main() {
  const sizes = process.argv.length > 2 ? process.argv.slice(2).map(Number) : [1, 100];
  console.log(`node ${process.version}, busboy ${require('busboy/package.json').version}`);
  console.log('case'.padEnd(34) + 'median MiB/s'.padStart(14) + 'best MiB/s'.padStart(12));
  for (const mib of sizes) {
    for (const kind of ['random', 'text']) {
      const data = payload(kind, mib * 2 ** 20);
      const body = form(data);
      const runs = mib <= 8 ? 200 : 9;
      if ((await parse(body)) !== data.length) throw new Error('busboy lost bytes');
      for (let i = 0; i < 20 && mib <= 8; i++) await parse(body);
      const times = [];
      for (let i = 0; i < runs; i++) {
        const t = process.hrtime.bigint();
        await parse(body);
        times.push(Number(process.hrtime.bigint() - t) / 1e9);
      }
      times.sort((a, b) => a - b);
      const size = body.length / 2 ** 20;
      const med = Math.round(size / times[Math.floor((runs - 1) / 2)]);
      const best = Math.round(size / times[0]);
      console.log(`busboy streamed ${mib} MiB ${kind}`.padEnd(34) + String(med).padStart(14) + String(best).padStart(12));
    }
  }
}

main().catch((e) => { console.error(e); process.exit(1); });
