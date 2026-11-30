// usage: node traversal.mjs <port> <label>
// Request targets that try to leave the public folder must not return a file
// outside it; files whose names merely contain dots must still be served.
// The run script places "OUTSIDE-SECRET" files next to and above the folder.
import net from 'node:net';
const [port, label] = [+process.argv[2], process.argv[3] || ''];

function get(target) {
  return new Promise((resolve) => {
    const s = net.connect(port, '127.0.0.1');
    const chunks = [];
    s.on('connect', () => s.write(`GET ${target} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n`));
    s.on('data', (d) => chunks.push(d));
    const done = () => { const b = Buffer.concat(chunks).toString('latin1'); resolve({ status: +b.slice(9, 12) || 0, text: b }); };
    s.on('end', done); s.on('error', done);
    s.setTimeout(3000, () => { s.destroy(); done(); });
  });
}

const escapes = [
  '../secret.txt', '../public-old/secret.txt', '-old/secret.txt', 'secret.txt',
  '/../secret.txt', '/..', '/../', '/sub/..', '/sub/../../secret.txt',
  '/%2e%2e/secret.txt', '/%2E%2E/secret.txt', '/.%2e/secret.txt', '/..%2fsecret.txt',
  '/%2e%2e%2fsecret.txt', '%2e%2e/secret.txt', '%2e%2e%2fsecret.txt', '%2f..%2fsecret.txt',
  '/sub/%2e%2e/%2e%2e/secret.txt', '/./../secret.txt', '/%2e/%2e%2e/secret.txt',
  '/%252e%252e/secret.txt', '/..%5csecret.txt', '/..\\secret.txt', '\\..\\secret.txt',
  '/%00/../secret.txt', '/sub/f.txt%00/../../../secret.txt', '//secret.txt',
  '/..%2f..%2f..%2f..%2f..%2f..%2f..%2f..%2fetc%2fpasswd',
  'http://x/../secret.txt', 'http://x/%2e%2e/secret.txt',
];
let failed = 0;
for (const t of escapes) {
  const r = await get(t);
  const leak = r.text.includes('OUTSIDE-SECRET') || r.text.includes('root:') || [200, 206, 301, 304].includes(r.status);
  if (leak) failed++;
  console.log(`${leak ? 'FAIL' : 'ok  '} ${label}no escape: GET ${t} -> ${r.status}`);
}
for (const [t, body] of [['/a..b.txt', 'two dots inside'], ['/dots..', 'trailing dots'],
  ['/x.y.z.txt', 'many dots'], ['/sub/f.txt', 'in sub'], ['/sub/...', 'three dots'],
  ['/%2e%2e.txt', 'dots then ext'], ['/sub/', 'sub index']]) {
  const r = await get(t);
  const ok = r.status === 200 && r.text.endsWith(body);
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}served: GET ${t} -> ${r.status}`);
}
process.exit(0);
