// usage: node ping_check.mjs <port> <ms>
// Counts the pings two idle connections get in <ms>: one that answers them (ws)
// and a raw socket that never does. Then checks the first still echoes.
import { createRequire } from 'node:module';
import net from 'node:net';
const require = createRequire(import.meta.url);
const WS = require('ws');
const port = +process.argv[2], ms = +process.argv[3];
const ws = new WS(`ws://127.0.0.1:${port}/echo`);
const at = []; let closed = false, last = Date.now();
ws.on('open', () => { last = Date.now(); });
ws.on('ping', () => { const n = Date.now(); at.push(n - last); last = n; });
ws.on('close', () => { closed = true; }); ws.on('error', () => {});
const s = net.connect(port, '127.0.0.1'); let rawPings = 0, rawEnd = null, up = false, buf = Buffer.alloc(0); const t0 = Date.now();
s.on('connect', () => s.write('GET /echo HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'));
s.on('data', (d) => {
  buf = Buffer.concat([buf, d]);
  if (!up) { const i = buf.indexOf('\r\n\r\n'); if (i < 0) return; up = true; buf = buf.subarray(i + 4); }
  while (buf.length >= 2) { if ((buf[0] & 15) === 9) rawPings++; buf = buf.subarray(2 + (buf[1] & 127)); }
});
s.on('close', () => { rawEnd = Date.now() - t0; }); s.on('error', () => {});
await new Promise((r) => setTimeout(r, ms));
let echo = 'no echo';
if (!closed) {
  echo = await new Promise((r) => {
    ws.once('message', (m) => r(String(m) === 'still here' ? 'echo ok' : 'wrong echo'));
    ws.send('still here'); setTimeout(() => r('no echo'), 2000);
  });
}
const gaps = at.length ? `${Math.min(...at)}-${Math.max(...at)} ms` : 'none';
console.log(`answering client: ${at.length} pings, gaps ${gaps}, ${closed ? 'CLOSED' : 'still open'}, ${echo}`);
console.log(`silent client: ${rawPings} pings, ${rawEnd === null ? 'still open' : 'dropped after ' + rawEnd + ' ms'}`);
process.exit(0);
