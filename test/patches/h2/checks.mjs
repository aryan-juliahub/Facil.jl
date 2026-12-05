// usage: checks.mjs <port> <tls_port|0>   Prints PASS/FAIL lines for the HTTP/2 fixture.
import http2 from 'node:http2';
import http from 'node:http';

const [port, tlsPort] = process.argv.slice(2).map(Number);
const result = (name, ok, detail = '') => console.log(`${ok ? 'PASS' : 'FAIL'}  h2: ${name}${detail ? `  (${detail})` : ''}`);

function request(session, path, { method = 'GET', body, headers = {}, cancelMs, pauseMs } = {}) {
  return new Promise((resolve) => {
    const req = session.request({ ':method': method, ':path': path, ...headers }, { endStream: body === undefined });
    const parts = [];
    let status = 0, paused = false;
    req.on('response', (h) => { status = h[':status']; });
    req.on('data', (d) => {
      parts.push(d);
      if (pauseMs && !paused) { paused = true; req.pause(); setTimeout(() => req.resume(), pauseMs); }
    });
    req.on('error', () => {});
    req.on('close', () => resolve({ status, body: Buffer.concat(parts), rst: req.rstCode }));
    if (body !== undefined) req.end(body);
    if (cancelMs !== undefined) setTimeout(() => req.close(http2.constants.NGHTTP2_CANCEL), cancelMs);
  });
}

const pattern = (n, seed) => { const b = Buffer.allocUnsafe(n); for (let i = 0; i < n; i++) b[i] = (i * 7 + seed) & 0xff; return b; };

async function suite(label, url, opts) {
  const s = http2.connect(url, { maxSessionMemory: 256, ...opts });
  s.on('error', () => {});
  await new Promise((r) => s.once('remoteSettings', r));
  let t0 = Date.now();
  let r = await Promise.all(Array.from({ length: 100 }, () => request(s, '/pause?300')));
  result(`${label}: 100 paused requests on one connection answered together`,
         r.every((x) => x.status === 200 && x.body.toString() === 'resumed') && Date.now() - t0 < 2500, `${Date.now() - t0} ms`);
  r = await Promise.all(Array.from({ length: 20 }, () => request(s, '/big')));
  result(`${label}: 20 x 1 MiB no-copy bodies`, r.every((x) => x.body.length === 1 << 20 && x.body.every((c) => c === 98)));
  r = await Promise.all(Array.from({ length: 10 }, () => request(s, '/stream?50')));
  const lines = Array.from({ length: 50 }, (_, i) => `line ${i}\n`).join('');
  result(`${label}: 10 bodies streamed from threads`, r.every((x) => x.body.toString() === lines));
  r = await request(s, '/flood?48', { pauseMs: 500 });
  result(`${label}: 48 MiB to a reader that stalls`, r.body.length === 48 << 20, `${r.body.length} bytes`);
  r = await request(s, '/sse');
  result(`${label}: event stream`, r.body.toString() === 'data: tick 1\n\ndata: tick 2\n\ndata: tick 3\n\n');
  const bodies = Array.from({ length: 16 }, (_, i) => pattern(100000 + i * 120000, i));
  r = await Promise.all(bodies.map((b) => request(s, '/echo', { method: 'POST', body: b, headers: { 'content-length': String(b.length) } })));
  result(`${label}: 16 uploads echoed`, r.every((x, i) => x.status === 200 && x.body.equals(bodies[i])));
  r = await Promise.all(Array.from({ length: 6 }, () => request(s, '/count', { method: 'POST', body: pattern(8 << 20, 1) })));
  result(`${label}: streamed uploads with paused reads`, r.every((x) => x.body.toString() === String(8 << 20)), r.map((x) => x.body.toString()).join(','));
  r = await request(s, '/refuse', { method: 'POST', body: pattern(4 << 20, 2) });
  const after = await request(s, '/tiny');
  result(`${label}: a refused upload is answered and the connection stays`, r.status === 411 && after.body.toString() === 'hello', `status ${r.status} rst ${r.rst}`);
  r = await Promise.all(Array.from({ length: 50 }, () => request(s, '/pause?400', { cancelMs: 50 })));
  const alive = await request(s, '/tiny');
  result(`${label}: 50 cancelled requests, connection stays`, r.every((x) => x.status === 0) && alive.body.toString() === 'hello');
  r = await request(s, '/tiny', { method: 'HEAD' });
  const hs = await request(s, '/stream?5', { method: 'HEAD' });
  result(`${label}: HEAD`, r.status === 200 && r.body.length === 0 && hs.status === 200 && hs.body.length === 0);
  s.close();
}

function h1(path, { method = 'GET', body } = {}) {
  return new Promise((resolve) => {
    const req = http.request({ host: '127.0.0.1', port, path, method, agent: false }, (res) => {
      const parts = [];
      res.on('data', (d) => parts.push(d));
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(parts), version: res.httpVersion }));
    });
    req.on('error', () => resolve({ status: 0, body: Buffer.alloc(0) }));
    req.end(body);
  });
}

await suite('cleartext', `http://127.0.0.1:${port}`, {});
if (tlsPort) await suite('tls', `https://127.0.0.1:${tlsPort}`, { rejectUnauthorized: false });
const a = await h1('/tiny');
const b = await h1('/stream?5');
const c = await h1('/count', { method: 'POST', body: pattern(3 << 20, 5) });
result('HTTP/1.1 on the same port', a.version === '1.1' && a.body.toString() === 'hello' &&
       b.body.toString() === 'line 0\nline 1\nline 2\nline 3\nline 4\n' && c.body.toString() === String(3 << 20));
process.exit(0);
