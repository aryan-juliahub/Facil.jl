// usage: load.mjs <port> <seconds>   Random requests, uploads and cancellations on 8 connections.
// Prints {"done":n,"cancelled":n,"bad":n}.
import http2 from 'node:http2';

const [port, secs] = process.argv.slice(2).map(Number);
const until = Date.now() + secs * 1000;
const out = { done: 0, cancelled: 0, bad: 0 };
const big = Buffer.alloc(300000, 7);
const routes = [
  ['/tiny', (b) => b.toString() === 'hello'],
  ['/big', (b) => b.length === 1 << 20],
  ['/pause?20', (b) => b.toString() === 'resumed'],
  ['/stream?20', (b) => b.length === 20 * 7 + 10 * 1],
  ['/flood?2', (b) => b.length === 2 << 20],
  ['/sse', (b) => b.length === 42],
  ['/echo', (b) => b.equals(big), big, { 'content-length': String(big.length) }],
  ['/count', (b) => b.toString() === String(big.length), big],
];

function one(s) {
  return new Promise((resolve) => {
    const [path, check, body, headers] = routes[Math.floor(Math.random() * routes.length)];
    const cancel = Math.random() < 0.3;
    let req;
    try {
      req = s.request({ ':method': body ? 'POST' : 'GET', ':path': path, ...(headers || {}) }, { endStream: !body });
    } catch { return resolve(false); }
    const parts = [];
    let status = 0;
    req.on('response', (h) => { status = h[':status']; });
    req.on('data', (d) => parts.push(d));
    req.on('error', () => {});
    req.on('close', () => {
      if (cancel && (status === 0 || req.rstCode !== 0)) out.cancelled++;
      else if (status === 200 && check(Buffer.concat(parts))) out.done++;
      else if (cancel) out.cancelled++;
      else out.bad++;
      resolve(true);
    });
    if (body) req.end(body);
    if (cancel) setTimeout(() => req.close(http2.constants.NGHTTP2_CANCEL), Math.random() * 30);
  });
}

async function connection() {
  while (Date.now() < until) {
    const s = http2.connect(`http://127.0.0.1:${port}`);
    s.on('error', () => {});
    const n = 200 + Math.floor(Math.random() * 400);
    const workers = Array.from({ length: 24 }, async () => {
      for (let i = 0; i < n / 24 && Date.now() < until; i++) if (!(await one(s))) break;
    });
    await Promise.all(workers);
    Math.random() < 0.5 ? s.destroy() : s.close();
  }
}
await Promise.all(Array.from({ length: 8 }, connection));
console.log(JSON.stringify(out));
process.exit(0);
