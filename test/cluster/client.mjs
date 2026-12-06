// usage: node client.mjs <port> <connections> <seconds> [keep|fresh] [path]
// Closed-loop HTTP/1.1 load. `keep` reuses each connection until the server
// closes it; `fresh` opens one per request. Replies carry "<worker>:<pid>".
// Prints "ok <pid> <requests answered>" per worker and "failed <pid> <error>"
// per failed request, with the pid its connection last heard from (`-` on a
// new connection).
import net from 'node:net';

const [port, conns, secs] = process.argv.slice(2, 5).map(Number);
const mode = process.argv[5] || 'keep';
const path = process.argv[6] || '/';
const end = Date.now() + secs * 1000;
const ok = {};
const failed = [];
let live = 0;

function finish() {
  if (--live > 0) return;
  for (const pid in ok) console.log(`ok ${pid} ${ok[pid]}`);
  for (const f of failed) console.log(`failed ${f.pid ?? '-'} ${f.error}`);
}

function connection() {
  if (Date.now() >= end) return finish();
  let pid = null, buf = '', busy = false, over = false;
  const s = net.connect(port, '127.0.0.1');
  s.setNoDelay(true);
  const again = () => { over = true; s.destroy(); setTimeout(connection, 2); };
  const send = () => {
    if (Date.now() >= end) { over = true; s.destroy(); return finish(); }
    busy = true;
    s.write(`GET ${path} HTTP/1.1\r\nHost: x\r\n${mode === 'fresh' ? 'Connection: close\r\n' : ''}\r\n`);
  };
  const fail = (error) => {
    if (over) return;
    if (busy || pid === null) failed.push({ pid, error });
    again();
  };
  s.on('connect', send);
  s.on('error', (e) => fail(e.code || String(e)));
  s.on('close', () => fail('closed'));
  s.on('data', (d) => {
    buf += d.toString('latin1');
    const h = buf.indexOf('\r\n\r\n');
    if (h < 0) return;
    const head = buf.slice(0, h);
    const len = Number((/content-length: *(\d+)/i.exec(head) || [0, 0])[1]);
    if (buf.length < h + 4 + len) return;
    const body = buf.slice(h + 4, h + 4 + len);
    buf = buf.slice(h + 4 + len);
    busy = false;
    if (head.slice(9, 12) !== '200') failed.push({ pid, error: 'status ' + head.slice(9, 12) });
    else { pid = body.split(':')[1]; ok[pid] = (ok[pid] || 0) + 1; }
    if (mode === 'fresh' || /connection: *close/i.test(head)) return again();
    send();
  });
}

live = conns;
for (let i = 0; i < conns; i++) connection();
