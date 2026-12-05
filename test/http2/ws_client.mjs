// A WebSocket client over an HTTP/2 stream (RFC 8441), on Node's http2 module
// with the WebSocket frames built and parsed here. One JSON argument:
//   { url, insecure?, sockets: [socket...], requests?: [{path, atMs?}], timeoutMs? }
// socket: { path?, headers?, protocol?, deflate?, steps: [step...] }
// step:   {text} | {binary: size, seed?} | {ping} | {close: code, reason?} | {fragments: [..]} |
//         {raw: hex} | {expect: n} | {waitMs} | {end: true} | {reset: code} | {pauseMs} | {flood: n, size} |
//         {abandon: true} (left open until the connection is closed under it)
// Prints { alpn, connectProtocol, sockets: [{status, headers, messages, pongs, pings, close, ended, rst, error}],
//          requests: [...], goaway, error }.
import http2 from 'node:http2';
import zlib from 'node:zlib';
import { createHash, randomBytes } from 'node:crypto';

const spec = JSON.parse(process.argv[2]);
const t0 = Date.now();
const out = { alpn: null, connectProtocol: null, sockets: [], requests: [], goaway: null, error: null };
const session = http2.connect(spec.url, { rejectUnauthorized: !spec.insecure, settings: spec.settings || {} });
session.on('error', (e) => { out.error = String(e.code || e.message); });
session.on('goaway', (code) => { out.goaway = { code, at: Date.now() - t0 }; });

const pattern = (n, seed) => {
  const b = Buffer.allocUnsafe(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed) & 0xff;
  return b;
};
const sha = (b) => createHash('sha256').update(b).digest('hex');

function frame(opcode, payload, { fin = true, rsv1 = false } = {}) {
  const n = payload.length;
  const head = n < 126 ? Buffer.alloc(2) : n < 65536 ? Buffer.alloc(4) : Buffer.alloc(10);
  head[0] = (fin ? 0x80 : 0) | (rsv1 ? 0x40 : 0) | opcode;
  if (n < 126) head[1] = 0x80 | n;
  else if (n < 65536) { head[1] = 0x80 | 126; head.writeUInt16BE(n, 2); }
  else { head[1] = 0x80 | 127; head.writeBigUInt64BE(BigInt(n), 2); }
  const key = randomBytes(4);
  const masked = Buffer.allocUnsafe(n);
  for (let i = 0; i < n; i++) masked[i] = payload[i] ^ key[i & 3];
  return Buffer.concat([head, key, masked]);
}

function runSocket(s, i) {
  return new Promise((resolve) => {
    const res = { i, status: 0, headers: {}, messages: [], pongs: 0, pings: 0, close: null, ended: false, rst: null,
                  error: null, deflate: false, ms: 0 };
    const h = Object.assign({ ':method': 'CONNECT', ':protocol': s.protocol || 'websocket', ':path': s.path || '/ws',
                              'sec-websocket-version': '13' }, s.headers || {});
    if (s.deflate) h['sec-websocket-extensions'] = 'permessage-deflate; client_no_context_takeover';
    let req;
    try {
      req = session.request(h, { endStream: false });
    } catch (e) {
      res.error = String(e.code || e.message);
      return resolve(res);
    }
    let buf = Buffer.alloc(0);
    let parts = [], partsOp = 0, partsRsv = false;
    let waiting = null;
    const check = () => {
      if (waiting && (res.messages.length >= waiting.n || res.done)) { const w = waiting; waiting = null; w.go(); }
    };
    const message = (op, payload, rsv1) => {
      if (rsv1) payload = zlib.inflateRawSync(Buffer.concat([payload, Buffer.from([0, 0, 0xff, 0xff])]), { finishFlush: zlib.constants.Z_SYNC_FLUSH });
      const m = { type: op === 1 ? 'text' : 'binary', len: payload.length, at: Date.now() - t0, compressed: rsv1 };
      if (op === 1 && payload.length <= 4096) m.text = payload.toString('utf8');
      else m.sha = sha(payload);
      res.messages.push(m);
      if (res.messages.length > 5000) res.messages.splice(0, 2500);
      res.count = (res.count || 0) + 1;
      check();
    };
    const parse = () => {
      for (;;) {
        if (buf.length < 2) return;
        let n = buf[1] & 0x7f, off = 2;
        if (buf[1] & 0x80) { res.error = 'masked frame from the server'; return; }
        if (n === 126) { if (buf.length < 4) return; n = buf.readUInt16BE(2); off = 4; }
        else if (n === 127) { if (buf.length < 10) return; n = Number(buf.readBigUInt64BE(2)); off = 10; }
        if (buf.length < off + n) return;
        const op = buf[0] & 0x0f, fin = (buf[0] & 0x80) !== 0, rsv1 = (buf[0] & 0x40) !== 0;
        const payload = buf.subarray(off, off + n);
        buf = buf.subarray(off + n);
        if (op === 0x8) {
          res.close = { code: n >= 2 ? payload.readUInt16BE(0) : 0, reason: payload.subarray(2).toString('utf8'), at: Date.now() - t0 };
          if (!res.sentClose && !s.noCloseReply) { res.sentClose = true; req.write(frame(0x8, payload.subarray(0, 2))); }
        } else if (op === 0x9) {
          res.pings++;
          if (!s.noPong) req.write(frame(0xA, payload));
        } else if (op === 0xA) {
          res.pongs++;
        } else {
          if (op !== 0) { parts = []; partsOp = op; partsRsv = rsv1; }
          parts.push(Buffer.from(payload));
          if (fin) message(partsOp, Buffer.concat(parts), partsRsv);
        }
      }
    };
    const finish = () => {
      if (res.done) return;
      res.done = true;
      res.ms = Date.now() - t0;
      check();
      resolve(res);
    };
    req.on('response', (hd) => {
      res.status = hd[':status'];
      res.headers = hd;
      res.deflate = /permessage-deflate/.test(hd['sec-websocket-extensions'] || '');
      if (res.status !== 200) return;
      steps();
    });
    req.on('data', (d) => { buf = buf.length ? Buffer.concat([buf, d]) : d; parse(); });
    req.on('end', () => { res.ended = true; });
    req.on('close', () => { res.rst = req.rstCode; finish(); });
    req.on('error', (e) => { res.error = String(e.code || e.message); });
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const write = (b) => new Promise((r) => { if (req.destroyed || req.closed) return r(); req.write(b, () => r()); });
    const data = (step) => {
      if (step.text !== undefined) return [1, Buffer.from(step.text, 'utf8')];
      return [2, pattern(step.binary, step.seed || 0)];
    };
    async function steps() {
      for (const step of s.steps || []) {
        if (res.done) break;
        if (step.text !== undefined || step.binary !== undefined) {
          let [op, payload] = data(step);
          let rsv1 = false;
          if (res.deflate && step.compress !== false) {
            payload = zlib.deflateRawSync(payload, { finishFlush: zlib.constants.Z_SYNC_FLUSH }).subarray(0, -4);
            rsv1 = true;
          }
          await write(frame(op, payload, { rsv1 }));
        } else if (step.fragments) {
          for (let k = 0; k < step.fragments.length; k++)
            await write(frame(k === 0 ? 1 : 0, Buffer.from(step.fragments[k], 'utf8'), { fin: k === step.fragments.length - 1 }));
        } else if (step.flood) {
          const one = frame(2, pattern(step.size, 1));
          for (let k = 0; k < step.flood; k++) await write(one);
        } else if (step.ping !== undefined) {
          await write(frame(0x9, Buffer.from(step.ping, 'utf8')));
        } else if (step.raw !== undefined) {
          await write(Buffer.from(step.raw, 'hex'));
        } else if (step.close !== undefined) {
          const p = Buffer.alloc(2 + Buffer.byteLength(step.reason || ''));
          p.writeUInt16BE(step.close, 0);
          p.write(step.reason || '', 2);
          res.sentClose = true;
          await write(frame(0x8, p));
        } else if (step.expect !== undefined) {
          const n = step.total ? step.expect : res.messages.length + step.expect;
          if ((step.total ? (res.count || 0) : res.messages.length) < n)
            await new Promise((go) => { waiting = { n, go }; setTimeout(() => { if (waiting) { waiting = null; go(); } }, step.withinMs || 10000); });
        } else if (step.waitMs !== undefined) {
          await sleep(step.waitMs);
        } else if (step.pauseMs !== undefined) {
          req.pause();
          await sleep(step.pauseMs);
          req.resume();
        } else if (step.abandon) {
          finish();
          return;
        } else if (step.end) {
          req.end();
        } else if (step.reset !== undefined) {
          req.close(step.reset);
        }
      }
      if (!s.keepOpen) setTimeout(() => { if (!res.done) { res.error = res.error || 'not closed by the server'; req.close(); } }, s.lingerMs || 3000);
    }
  });
}

function runRequest(r, i) {
  return new Promise((resolve) => {
    const res = { i, status: 0, text: '', ms: 0 };
    const go = () => {
      const req = session.request({ ':path': r.path });
      const parts = [];
      req.on('response', (hd) => { res.status = hd[':status']; });
      req.on('data', (d) => parts.push(d));
      req.on('close', () => { res.text = Buffer.concat(parts).toString('utf8'); res.ms = Date.now() - t0; resolve(res); });
      req.on('error', () => {});
      req.end();
    };
    setTimeout(go, r.atMs || 0);
  });
}

const settled = new Promise((resolve) => {
  session.once('remoteSettings', (st) => { out.connectProtocol = !!st.enableConnectProtocol; resolve(); });
  session.once('error', resolve);
  session.once('close', resolve);
});

async function main() {
  await settled;
  out.alpn = session.alpnProtocol || null;
  const all = [Promise.all((spec.sockets || []).map(runSocket)), Promise.all((spec.requests || []).map(runRequest))];
  [out.sockets, out.requests] = await Promise.all(all);
  for (const s of out.sockets) delete s.done;
  if (spec.holdMs) await new Promise((r) => setTimeout(r, spec.holdMs));
  session.close();
  setTimeout(() => session.destroy(), 200).unref();
  console.log(JSON.stringify(out));
}

const guard = setTimeout(() => {
  out.error = out.error || 'client timeout';
  console.log(JSON.stringify(out));
  process.exit(0);
}, spec.timeoutMs || 30000);
main().then(() => clearTimeout(guard));
