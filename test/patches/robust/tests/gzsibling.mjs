// usage: node gzsibling.mjs <port>
// A file with a .gz sibling: GET and HEAD must agree on status, type, encoding
// and length, for clients that accept gzip and for those that do not.
import net from 'node:net';
const port = +process.argv[2];

function req(method, target, headers = '') {
  return new Promise((resolve) => {
    const s = net.connect(port, '127.0.0.1');
    let buf = Buffer.alloc(0), done = false;
    const fin = () => {
      if (done) return;
      done = true;
      s.destroy();
      const i = buf.indexOf('\r\n\r\n');
      const head = (i < 0 ? buf : buf.subarray(0, i)).toString('latin1');
      const h = {};
      head.split('\r\n').slice(1).forEach((l) => { const k = l.indexOf(':'); h[l.slice(0, k).toLowerCase()] = l.slice(k + 1).trim(); });
      resolve({ status: +head.split(' ')[1] || 0, h, body: i < 0 ? 0 : buf.length - i - 4 });
    };
    s.on('connect', () => s.write(`${method} ${target} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n${headers}\r\n`));
    s.on('data', (d) => { buf = Buffer.concat([buf, d]); });
    s.on('end', fin); s.on('error', fin); setTimeout(fin, 3000);
  });
}

const show = (r) => `${r.status} ${r.h['content-type']} ${r.h['content-encoding'] || '-'} ${r.h['content-length']}`;
for (const [name, target] of [['one extension', '/zipped.txt'], ['no extension', '/zipped'], ['two extensions', '/zipped.tar.css']]) {
  for (const [label, headers] of [['gzip accepted', 'Accept-Encoding: gzip, br\r\n'], ['gzip not accepted', '']]) {
    const get = await req('GET', target, headers);
    const head = await req('HEAD', target, headers);
    const encoded = get.h['content-encoding'] === 'gzip';
    const ok = get.status === 200 && show(head) === show(get) && head.body === 0 && encoded === (headers !== '') &&
      get.body === +get.h['content-length'];
    console.log(`${ok ? 'ok  ' : 'FAIL'} gzip sibling, ${name}, ${label}: GET ${show(get)}, HEAD ${show(head)}`);
  }
}
const alive = await req('GET', '/json');
console.log(`${alive.status === 200 ? 'ok  ' : 'FAIL'} gzip sibling: server alive afterwards`);
process.exit(0);
