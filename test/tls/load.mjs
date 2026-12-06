// Mixed HTTPS load for test/tls_reactors.jl. One JSON argument:
//   { port, ms, h1, h2, streams, ws, wsh2, aborts, cert?, key? }
// h1/h2/ws/wsh2: keep-alive connections that check every body by SHA-256 until
// `ms` passed and each did every kind of request once; aborts: workers that open a connection, start a transfer and
// drop it. Prints { counts: {name: {ok, bad, err}}, aborts: {...}, errors: [...] }.
import https from 'node:https';
import http2 from 'node:http2';
import tls from 'node:tls';
import { createHash, randomBytes, X509Certificate } from 'node:crypto';
import { readFileSync } from 'node:fs';

const spec = JSON.parse(process.argv[2]);
const deadline = Date.now() + spec.ms;
const live = () => Date.now() < deadline;
const STALL_MS = spec.stallMs || 15000;
const ident = spec.cert ? { cert: readFileSync(spec.cert), key: readFileSync(spec.key) } : null;
const print = ident ? new X509Certificate(ident.cert).fingerprint256 : null;
const conn = (extra, withCert) =>
  Object.assign({ host: '127.0.0.1', port: spec.port, rejectUnauthorized: false }, withCert && ident ? ident : {}, extra);

const out = { counts: {}, aborts: {}, errors: [] };
function tally(name, r, right) {
  const c = (out.counts[name] ||= { ok: 0, bad: 0, err: 0 });
  if (r.error) {
    c.err++;
    if (out.errors.length < 20) out.errors.push(`${name}: ${r.error}`);
  } else if (r.status === 200 && right(r)) c.ok++;
  else {
    c.bad++;
    if (out.errors.length < 20) out.errors.push(`${name}: wrong reply, status ${r.status}, ${r.len} bytes`);
  }
}
const bump = (name, n = 1) => { out.aborts[name] = (out.aborts[name] || 0) + n; };

const sha = (b) => createHash('sha256').update(b).digest('hex');
const patterns = new Map();
function pattern(n, seed) {
  const k = n * 16 + seed;
  let b = patterns.get(k);
  if (!b) {
    b = Buffer.allocUnsafe(n);
    for (let i = 0; i < n; i++) b[i] = (i * 7 + (i >>> 10) + seed) & 0xff;
    patterns.set(k, b);
  }
  return b;
}
const shas = new Map();
function patternSha(n, seed) {
  const k = n * 16 + seed;
  if (!shas.has(k)) shas.set(k, sha(pattern(n, seed)));
  return shas.get(k);
}

const SMALL = 1024, MID = 102400, BIG = 1048576;
const PLAN = [['get', SMALL], ['post', SMALL], ['get', MID], ['cert', 0], ['post', MID], ['stream', 300000],
              ['get', BIG], ['get', SMALL], ['post', BIG], ['fresh', MID]];

// One checked request; `send(method, path, body)` resolves to {status, len, sha, text} or {error}.
async function step(proto, send, w, k, withCert) {
  const [kind, size] = PLAN[k % PLAN.length];
  const seed = (w * 5 + k) & 15;
  if (kind === 'post') {
    const body = Buffer.from(pattern(size, seed));
    body.writeUInt32LE(w, 0);
    body.writeUInt32LE(k, 4);
    const want = sha(body);
    tally(`${proto} upload ${size}`, await send('POST', '/echo', body), (r) => r.sha === want);
  } else if (kind === 'cert') {
    const r = await send('GET', '/cert');
    tally(`${proto} client certificate`, r, (x) =>
      withCert && print ? x.text.startsWith('-----BEGIN') && new X509Certificate(x.text).fingerprint256 === print
                        : x.text === 'none');
  } else {
    const path = kind === 'get' ? 'bytes' : kind;
    const r = await send('GET', `/${path}/${size}?s=${seed}`);
    tally(`${proto} ${kind === 'get' ? 'download' : kind} ${size}`, r, (x) => x.len === size && x.sha === patternSha(size, seed));
  }
}

function collect(res, resolve, extra = {}) {
  const h = createHash('sha256');
  const parts = [];
  let len = 0;
  res.on('data', (d) => {
    h.update(d);
    len += d.length;
    if (len <= 8192) parts.push(d);
  });
  return () => resolve(Object.assign({ len, sha: h.digest('hex'), text: len <= 8192 ? Buffer.concat(parts).toString() : '' }, extra()));
}

async function h1Worker(w) {
  const withCert = w % 2 === 0;
  const agent = new https.Agent(conn({ keepAlive: true, maxSockets: 1, ALPNProtocols: ['http/1.1'] }, withCert));
  const send = (method, path, body) => new Promise((resolve) => {
    const req = https.request({ host: '127.0.0.1', port: spec.port, agent, method, path,
                                headers: body ? { 'content-length': body.length } : {} }, (res) => {
      res.on('end', collect(res, resolve, () => ({ status: res.statusCode })));
      res.on('error', (e) => resolve({ error: e.code || String(e) }));
    });
    req.on('error', (e) => resolve({ error: e.code || e.message || String(e) }));
    req.setTimeout(30000, () => req.destroy(new Error('timeout')));
    req.end(body);
  });
  for (let k = 0; live() || k < PLAN.length; k++) await step('h1', send, w, k, withCert);
  agent.destroy();
}

async function h2Worker(w) {
  const withCert = w % 2 === 0;
  const session = http2.connect(`https://127.0.0.1:${spec.port}`, conn({}, withCert));
  let failed = null;
  session.on('error', (e) => { failed = e.code || String(e); });
  session.on('goaway', (code) => { if (code) failed = `goaway ${code}`; });
  const send = (method, path, body) => new Promise((resolve) => {
    if (failed || session.destroyed) return resolve({ error: failed || 'session closed' });
    let req, status = 0, err = null;
    try {
      req = session.request({ ':method': method, ':path': path }, { endStream: !body });
    } catch (e) {
      return resolve({ error: e.code || String(e) });
    }
    req.on('response', (hd) => { status = hd[':status']; });
    req.on('error', (e) => { err = e.code || String(e); });
    const done = collect(req, resolve, () => ({ status }));
    req.on('close', () => (err ? resolve({ error: err }) : done()));
    req.setTimeout(30000, () => { err = 'timeout'; req.close(http2.constants.NGHTTP2_CANCEL); });
    if (body) req.end(body);
  });
  let k = 0;
  const lane = async () => { while ((live() || k < PLAN.length) && !failed) await step('h2', send, w, k++, withCert); };
  await Promise.all(Array.from({ length: spec.streams || 4 }, lane));
  if (failed) tally('h2 session', { error: failed });
  session.close();
  setTimeout(() => session.destroy(), 200).unref();
}

// Bytes of a socket, handed out in the sizes asked for.
class Reader {
  constructor(sock) {
    this.q = []; this.len = 0; this.want = null; this.err = null;
    sock.on('data', (d) => { this.q.push(d); this.len += d.length; this.kick(); });
    sock.on('error', (e) => { this.err = e.code || String(e); this.kick(); });
    sock.on('close', () => { this.err ||= 'closed'; this.kick(); });
  }
  kick() {
    if (!this.want) return;
    const { n, resolve, reject } = this.want;
    if (this.len >= n) { this.want = null; resolve(this.take(n)); }
    else if (this.err) { this.want = null; reject(new Error(this.err)); }
  }
  take(n) {
    const b = this.q.length === 1 ? this.q[0] : Buffer.concat(this.q);
    this.q = b.length > n ? [b.subarray(n)] : [];
    this.len = b.length - n;
    return b.subarray(0, n);
  }
  read(n) { return new Promise((resolve, reject) => { this.want = { n, resolve, reject }; this.kick(); }); }
  async head() {
    let s = '';
    while (!s.endsWith('\r\n\r\n')) s += (await this.read(1)).toString('latin1');
    return s;
  }
}

function wsFrame(payload) {
  const n = payload.length;
  const head = n < 126 ? Buffer.from([0x82, 0x80 | n]) : n < 65536 ? Buffer.from([0x82, 0xfe, n >> 8, n & 255])
    : (() => { const h = Buffer.alloc(10); h[0] = 0x82; h[1] = 0xff; h.writeBigUInt64BE(BigInt(n), 2); return h; })();
  const mask = randomBytes(4);
  const masked = Buffer.allocUnsafe(n);
  for (let i = 0; i < n; i++) masked[i] = payload[i] ^ mask[i & 3];
  return Buffer.concat([head, mask, masked]);
}
const WS_UPGRADE = (path) => `GET ${path} HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n` +
  'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n';

// Sends binary messages on an open WebSocket and checks each echo.
async function wsEcho(name, w, s, rd) {
  for (let k = 0; live() || k < 4; k++) {
    const size = [100, 70000, 300, 300000][k % 4];
    const payload = Buffer.from(pattern(size, (w + k) & 15));
    payload.writeUInt32LE(w, 0);
    payload.writeUInt32LE(k, 4);
    s.write(wsFrame(payload));
    const h = await rd.read(2);
    let n = h[1] & 127;
    if (n === 126) n = (await rd.read(2)).readUInt16BE(0);
    else if (n === 127) n = Number((await rd.read(8)).readBigUInt64BE(0));
    const got = await rd.read(n);
    tally(`${name} echo ${size}`, { status: 200 }, () => h[0] === 0x82 && got.equals(payload));
  }
}

async function wsWorker(w) {
  const s = tls.connect(conn({ ALPNProtocols: ['http/1.1'] }, false));
  const rd = new Reader(s);
  const timer = setTimeout(() => s.destroy(new Error('timeout')), spec.ms + 30000);
  try {
    s.write(WS_UPGRADE(w % 2 ? '/ws' : '/ws-task'));
    if (!(await rd.head()).startsWith('HTTP/1.1 101')) throw new Error('no upgrade');
    await wsEcho('wss', w, s, rd);
  } catch (e) {
    tally('wss connection', { error: e.message });
  }
  clearTimeout(timer);
  s.destroy();
}

// The same over an HTTP/2 stream (extended CONNECT).
async function wsH2Worker(w) {
  const session = http2.connect(`https://127.0.0.1:${spec.port}`, conn({}, false));
  session.on('error', () => {});
  const timer = setTimeout(() => session.destroy(new Error('timeout')), spec.ms + 30000);
  const first = (emitter, event, pick) => new Promise((resolve, reject) => {
    emitter.once(event, (x) => resolve(pick(x)));
    emitter.once('error', reject);
    emitter.once('close', () => reject(new Error('closed')));
  });
  try {
    if (!(await first(session, 'remoteSettings', (st) => st.enableConnectProtocol))) throw new Error('no extended CONNECT');
    const req = session.request({ ':method': 'CONNECT', ':protocol': 'websocket', ':scheme': 'https',
                                  ':path': w % 2 ? '/ws' : '/ws-task', ':authority': `127.0.0.1:${spec.port}`,
                                  'sec-websocket-version': '13' }, { endStream: false });
    const rd = new Reader(req);
    const status = await first(req, 'response', (hd) => hd[':status']);
    if (status !== 200) throw new Error(`status ${status}`);
    await wsEcho('wss on h2', w, req, rd);
  } catch (e) {
    tally('wss on h2 connection', { error: e.message });
  }
  clearTimeout(timer);
  session.destroy();
}

// Opens a connection, asks for 1 MB right behind the handshake and drops the
// connection at the first bytes of the reply. A request that gets no reply
// within STALL_MS counts as stalled.
function abortH1(alpn) {
  return new Promise((resolve) => {
    const name = alpn ? 'h1' : 'h1 without ALPN';
    const s = tls.connect(conn(alpn ? { ALPNProtocols: ['http/1.1'] } : {}, false));
    let over = false;
    const end = (what) => { if (!over) { over = true; clearTimeout(timer); bump(`${name}: ${what}`); s.destroy(); resolve(); } };
    const timer = setTimeout(() => end('stalled'), STALL_MS);
    s.write(`GET /bytes/${BIG}?s=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n`);
    s.on('data', () => end('dropped mid-download'));
    s.on('error', (e) => end(`error ${e.code || e.message}`));
    s.on('close', () => end('closed early'));
  });
}
function abortUpload() {
  return new Promise((resolve) => {
    const s = tls.connect(conn({ ALPNProtocols: ['http/1.1'] }, false));
    let over = false;
    const end = (what) => { if (!over) { over = true; bump(`h1 upload: ${what}`); s.destroy(); resolve(); } };
    s.on('secureConnect', () => {
      s.write(`POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: ${BIG}\r\n\r\n`);
      s.write(pattern(MID, 3), () => end('dropped mid-upload'));
    });
    s.on('error', (e) => end(`error ${e.code || e.message}`));
  });
}
function abortH2() {
  return new Promise((resolve) => {
    const session = http2.connect(`https://127.0.0.1:${spec.port}`, conn({}, false));
    let over = false, connected = false;
    const end = (what) => { if (!over) { over = true; clearTimeout(timer); bump(`h2: ${what}`); session.destroy(); resolve(); } };
    const timer = setTimeout(() => end('stalled'), STALL_MS);
    session.on('connect', () => { connected = true; });
    session.on('error', (e) => end(`error ${e.code || e.message} ${connected ? 'after' : 'during'} the handshake`));
    for (let i = 0; i < 3; i++) {
      const req = session.request({ ':path': `/bytes/${BIG}?s=${i}` });
      req.on('data', () => end('dropped mid-download'));
      req.on('error', () => {});
    }
    const up = session.request({ ':method': 'POST', ':path': '/echo' }, { endStream: false });
    up.on('error', () => {});
    up.write(pattern(MID, 4));
  });
}
function abortWs() {
  return new Promise((resolve) => {
    const s = tls.connect(conn({ ALPNProtocols: ['http/1.1'] }, false));
    const rd = new Reader(s);
    let over = false;
    const end = (what) => { if (!over) { over = true; clearTimeout(timer); bump(`wss: ${what}`); s.destroy(); resolve(); } };
    const timer = setTimeout(() => end('stalled'), STALL_MS);
    s.write(WS_UPGRADE('/ws-task'));
    rd.head().then((h) => {
      if (!h.startsWith('HTTP/1.1 101')) return end('no upgrade');
      s.write(wsFrame(pattern(300000, 5)));
      rd.read(1000).then(() => end('dropped mid-echo'), (e) => end(`error ${e.message}`));
    }, (e) => end(`error ${e.message}`));
  });
}
async function abortWorker(w) {
  for (let k = w; live(); k++) {
    const kind = k % 6;
    if (kind === 0 || kind === 3) await abortH1(false);
    else if (kind === 1) await abortH1(true);
    else if (kind === 2) await abortH2();
    else if (kind === 4) await abortUpload();
    else await abortWs();
  }
}

const range = (n, f) => Array.from({ length: n || 0 }, (_, i) => f(i + 1));
await Promise.all([...range(spec.h1, h1Worker), ...range(spec.h2, h2Worker), ...range(spec.ws, wsWorker),
                   ...range(spec.wsh2, wsH2Worker), ...range(spec.aborts, abortWorker)]);
console.log(JSON.stringify(out));
process.exit(0);
