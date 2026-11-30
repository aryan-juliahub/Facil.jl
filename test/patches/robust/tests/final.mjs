// usage: node final.mjs <port>   A final reply (Connection: close, HTTP/1.0) arrives whole and promptly, then the server's FIN.
import net from 'node:net';
const port = +process.argv[2];
const one = (label, req, slowRead, n = 1) => new Promise((res) => {
  const s = net.connect({ port, host: '127.0.0.1', allowHalfOpen: true }); const t0 = Date.now(); let buf = Buffer.alloc(0), done = false;
  if (slowRead) s.pause();
  s.on('connect', () => { s.write(req); if (slowRead) setTimeout(() => s.resume(), 300); });
  s.on('data', (d) => { buf = Buffer.concat([buf, d]); });
  const fin = (why) => {
    if (done) return; done = true; const ms = Date.now() - t0; const txt = buf.toString('latin1');
    let at = 0, got = 0;
    while (at < txt.length && txt.startsWith('HTTP/1.1 200', at)) {
      const i = txt.indexOf('\r\n\r\n', at); const m = /content-length: *(\d+)/i.exec(txt.slice(at, i));
      if (i < 0 || !m) break;
      at = i + 4 + +m[1]; got++;
    }
    const whole = got === n && at === buf.length;
    const limit = slowRead ? 1300 : 500;
    console.log(`${whole && why === 'end' && ms < limit ? 'ok  ' : 'FAIL'} ${label}: ${buf.length} bytes, ${why} after ${ms} ms`);
    s.destroy(); res();
  };
  s.on('end', () => fin('end')); s.on('error', (e) => fin(e.code));
  setTimeout(() => fin('timeout'), 3000);
});
for (const p of ['/json', '/hello', '/big', '/info']) {
  await one(`${p} with connection: close`, `GET ${p} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n`);
  await one(`${p} over HTTP/1.0`, `GET ${p} HTTP/1.0\r\nHost: x\r\n\r\n`);
}
await one('/big with connection: close, read after 300 ms', 'GET /big HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n', true);
await one('keep-alive reply then a final one', 'GET /json HTTP/1.1\r\nHost: x\r\n\r\nGET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n', false, 2);
process.exit(0);
