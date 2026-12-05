// usage: wschecks.mjs <port> <tls_port|0> [load_secs]
// WebSockets on HTTP/2 streams (RFC 8441) against the fixture, through
// test/http2/ws_client.mjs. Prints PASS/FAIL lines; with load_secs, runs
// rounds of sockets that echo, are reset or abandoned and prints one JSON line.
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import http2 from 'node:http2';

const [port, tlsPort, loadSecs] = process.argv.slice(2).map(Number);
const CLIENT = fileURLToPath(new URL('../../http2/ws_client.mjs', import.meta.url));
const result = (name, ok, detail = '') => console.log(`${ok ? 'PASS' : 'FAIL'}  h2 ws: ${name}${detail ? `  (${detail})` : ''}`);
const run = (spec) => new Promise((resolve) => {
  execFile('node', [CLIENT, JSON.stringify(spec)], { maxBuffer: 64 << 20 }, (err, out) => {
    try { resolve(JSON.parse(out)); } catch { resolve({ error: String(err || 'no output'), sockets: [], requests: [] }); }
  });
});
const pattern = (n, seed) => { const b = Buffer.allocUnsafe(n); for (let i = 0; i < n; i++) b[i] = (i * 31 + seed) & 0xff; return b; };
const sha = (b) => createHash('sha256').update(b).digest('hex');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function stats() {
  return new Promise((resolve) => {
    const s = http2.connect(`http://127.0.0.1:${port}`);
    s.on('error', () => resolve(null));
    const req = s.request({ ':path': '/stats' });
    let text = '';
    req.on('data', (d) => { text += d; });
    req.on('close', () => { s.close(); resolve(text.split(' ').map(Number)); });
    req.end();
  });
}
async function settled() {
  for (let i = 0; i < 50; i++) {
    const st = await stats();
    if (st && st[13] === 0) return st;
    await sleep(100);
  }
  return stats();
}

async function checks(label, url) {
  const sizes = [0, 125, 126, 65535, 65536, 1 << 20];
  let r = await run({ url, insecure: true, sockets: [{ steps: [
    { text: 'hello' }, ...sizes.map((n, i) => ({ binary: n, seed: i })), { fragments: ['frag', 'ment'] }, { ping: 'p' },
    { expect: 8 }, { close: 1000 }] }] });
  let s = r.sockets[0] || {};
  let m = s.messages || [];
  result(`${label}: echo, every length form, fragments, ping, clean close`,
         r.connectProtocol === true && s.status === 200 && m.length === 8 && m[0].text === 'hello' &&
         sizes.every((n, i) => m[i + 1].len === n && m[i + 1].sha === sha(pattern(n, i))) && m[7].text === 'fragment' &&
         s.pongs === 1 && s.close && s.close.code === 1000 && s.ended && !s.rst && !s.error, JSON.stringify(s).slice(0, 160));

  r = await run({ url, insecure: true,
    sockets: Array.from({ length: 50 }, (_, i) => ({ steps: [
      ...Array.from({ length: 20 }, (_, k) => ({ text: `s${i} m${k}` })), { expect: 20 }, { close: 1000 }] })),
    requests: Array.from({ length: 20 }, (_, k) => ({ path: '/tiny', atMs: 5 * k })) });
  result(`${label}: 50 sockets on one connection beside 20 requests`,
         r.sockets.length === 50 && r.sockets.every((x, i) => x.status === 200 && x.messages.length === 20 &&
           x.messages.every((mm, k) => mm.text === `s${i} m${k}`) && x.close && x.close.code === 1000 && x.ended) &&
         r.requests.every((x) => x.status === 200 && x.text === 'hello') && !r.goaway);

  r = await run({ url, insecure: true, sockets: [
    { steps: [{ text: 'close:4001' }, { waitMs: 300 }] },
    { steps: [{ raw: '82fe03e8000000000102030405' }, { waitMs: 50 }, { reset: 8 }] },
    { steps: [{ text: 'x' }, { expect: 1 }, { end: true }] },
    { protocol: 'connect-udp', steps: [] },
    { deflate: true, steps: [{ text: 'z'.repeat(2000) }, { expect: 1 }, { close: 1000 }] }],
    requests: [{ path: '/tiny', atMs: 400 }] });
  const [a, b, c, d, e] = r.sockets;
  result(`${label}: the server closes with a code and a reason`, a && a.close && a.close.code === 4001 && a.close.reason === 'asked' && a.ended);
  result(`${label}: a stream reset inside a message ends that socket only`, b && b.status === 200 && r.requests[0].status === 200 && !r.goaway);
  result(`${label}: END_STREAM without a Close frame`, c && c.messages.length === 1 && c.ended);
  result(`${label}: another :protocol is answered 501`, d && d.status === 501);
  result(`${label}: permessage-deflate`, e && e.deflate && e.messages[0] && e.messages[0].compressed && e.messages[0].text === 'z'.repeat(2000));

  r = await run({ url, insecure: true, timeoutMs: 60000, sockets: [
    { steps: [{ text: 'blobs:64' }, { pauseMs: 1500 }, { expect: 64, total: true, withinMs: 30000 }, { close: 1000 }] }] });
  s = r.sockets[0] || {};
  result(`${label}: 16 MiB to a client that stops reading for 1.5 s`, s.count === 64 && s.close && s.close.code === 1000, `${s.count} messages`);

  r = await run({ url, insecure: true, sockets: [
    ...Array.from({ length: 5 }, () => ({ steps: [{ text: 'sub' }, { expect: 2 }, { close: 1000 }] })),
    { steps: [{ waitMs: 300 }, { text: 'pub:news item' }, { waitMs: 300 }, { close: 1000 }] }] });
  result(`${label}: a published message reaches every subscribed stream`,
         r.sockets.slice(0, 5).every((x) => x.messages.length === 2 && x.messages[0].text === 'subscribed' && x.messages[1].text === 'news item'));
  const st = await settled();
  result(`${label}: no WebSocket left open`, st && st[13] === 0, `accepted on streams ${st && st[12]}, open ${st && st[13]}`);
}

async function load(secs) {
  const url = `http://127.0.0.1:${port}`;
  const until = Date.now() + secs * 1000;
  const out = { rounds: 0, echoed: 0, bad: 0 };
  const round = async (k) => {
    const r = await run({ url, timeoutMs: 20000, sockets: Array.from({ length: 24 }, (_, i) => {
      if (i % 4 === 0) return { steps: [{ binary: 1000 + i, seed: i }, { binary: 200000, seed: k }, { expect: 2 }, { close: 1000 }] };
      if (i % 4 === 1) return { steps: [{ flood: 50, size: 4000 }, { reset: 8 }] };
      if (i % 4 === 2) return { steps: [{ text: 'blobs:8' }, { waitMs: 20 }, { reset: 8 }] };
      return { steps: [{ text: 'left open' }, { expect: 1 }, { abandon: true }] };
    }), requests: [{ path: '/tiny' }, { path: '/big' }], holdMs: 50 });
    out.rounds++;
    for (const [i, x] of r.sockets.entries()) {
      if (i % 4 !== 0) continue;
      if (x.status === 200 && x.messages.length === 2 && x.messages[1].sha === sha(pattern(200000, k)) && x.close) out.echoed++;
      else out.bad++;
    }
    if (r.requests.some((x) => x.status !== 200)) out.bad++;
  };
  let k = 0;
  const worker = async () => { while (Date.now() < until) await round(k++); };
  await Promise.all([worker(), worker(), worker()]);
  const st = await settled();
  out.open = st ? st[13] : -1;
  console.log(JSON.stringify(out));
}

if (loadSecs) {
  await load(loadSecs);
} else {
  await checks('plain', `http://127.0.0.1:${port}`);
  if (tlsPort) await checks('tls', `https://127.0.0.1:${tlsPort}`);
}
