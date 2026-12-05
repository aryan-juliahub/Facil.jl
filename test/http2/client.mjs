// HTTP/2 client for test/http2.jl. Takes one JSON argument:
//   { url, ca?, settings?, requests: [request...], holdMs?, sequential? }
// request: { method?, path, headers?, body?, upload?: {size, chunk, everyMs?},
//            readPauseMs?, cancelAfterMs?, startMs? }
// Prints { results: [...], goaway, error, alpn, ms } as JSON.
import http2 from 'node:http2';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

const spec = JSON.parse(process.argv[2]);
const t0 = Date.now();
const out = { results: [], goaway: null, error: null, alpn: null, ms: 0 };
const opts = { settings: spec.settings || {} };
if (spec.ca) opts.ca = readFileSync(spec.ca);
if (spec.insecure) opts.rejectUnauthorized = false;
const session = http2.connect(spec.url, opts);
session.on('error', (e) => { out.error = String(e.code || e.message); });
session.on('goaway', (code, last) => { out.goaway = { code, last, at: Date.now() - t0 }; });
session.on('connect', () => { out.alpn = session.alpnProtocol; });

const pattern = (n, seed) => {
  const b = Buffer.allocUnsafe(n);
  for (let i = 0; i < n; i++) b[i] = (i * 31 + seed) & 0xff;
  return b;
};

function run(r, i) {
  return new Promise((resolve) => {
    const res = { i, status: 0, headers: {}, len: 0, sha: '', text: null, error: null, chunks: [],
                  sent: 0, sentAt: [], ms: 0 };
    const start = () => {
      const h = Object.assign({ ':method': r.method || 'GET', ':path': r.path }, r.headers || {});
      const hasBody = r.body !== undefined || r.upload;
      let req;
      try {
        req = session.request(h, { endStream: !hasBody });
      } catch (e) {
        res.error = String(e.code || e.message);
        return resolve(res);
      }
      const hash = createHash('sha256');
      const parts = [];
      req.on('response', (hd) => { res.status = hd[':status']; res.headers = hd; });
      req.on('data', (d) => {
        res.len += d.length;
        hash.update(d);
        if (r.keepText !== false && res.len <= 65536) parts.push(d);
        res.chunks.push([Date.now() - t0, d.length]);
        if (res.chunks.length > 2000) res.chunks.splice(0, 1000);
        if (r.readPauseMs && !res.paused) {
          res.paused = true;
          req.pause();
          setTimeout(() => req.resume(), r.readPauseMs);
        }
      });
      const done = () => {
        if (res.done) return;
        res.done = true;
        res.sha = hash.digest('hex');
        res.text = res.len <= 65536 ? Buffer.concat(parts).toString('utf8') : null;
        res.ms = Date.now() - t0;
        resolve(res);
      };
      req.on('end', done);
      req.on('close', () => { res.rst = req.rstCode; done(); });
      req.on('error', (e) => { res.error = String(e.code || e.message); });
      if (r.body !== undefined) req.end(r.body);
      if (r.upload) {
        const { size, chunk, everyMs } = r.upload;
        let off = 0;
        const step = () => {
          if (req.destroyed || req.closed) return;
          while (off < size) {
            const n = Math.min(chunk, size - off);
            const ok = req.write(pattern(n, off & 0xff));
            off += n;
            res.sent = off;
            res.sentAt.push([Date.now() - t0, off]);
            if (res.sentAt.length > 4000) res.sentAt.splice(0, 2000);
            if (everyMs) return void setTimeout(step, everyMs);
            if (!ok) return void req.once('drain', step);
          }
          req.end();
        };
        step();
      }
      if (r.cancelAfterMs !== undefined)
        setTimeout(() => req.close(http2.constants.NGHTTP2_CANCEL), r.cancelAfterMs);
    };
    if (r.startMs) setTimeout(start, r.startMs);
    else start();
  });
}

async function main() {
  if (spec.sequential) {
    for (let i = 0; i < spec.requests.length; i++) out.results.push(await run(spec.requests[i], i));
  } else {
    out.results = await Promise.all(spec.requests.map(run));
  }
  if (spec.holdMs) await new Promise((r) => setTimeout(r, spec.holdMs));
  out.remoteSettings = session.remoteSettings;
  out.ms = Date.now() - t0;
  session.close();
  setTimeout(() => session.destroy(), 200).unref();
  console.log(JSON.stringify(out));
}

const guard = setTimeout(() => {
  out.error = out.error || 'client timeout';
  out.ms = Date.now() - t0;
  console.log(JSON.stringify(out));
  process.exit(0);
}, spec.timeoutMs || 30000);
main().then(() => clearTimeout(guard));
