// Node's http2 module through its http-compatible API (what Express-style
// code uses). usage: node server_compat.mjs <port>
import http2 from 'node:http2';

const tiny = Buffer.from('Hello, World!');
const big = Buffer.alloc(100 * 1024, 'x');
const server = http2.createServer({ maxSessionMemory: 256, settings: { maxConcurrentStreams: 1000 } }, (req, res) => {
  const body = req.url === '/100k' ? big : tiny;
  res.writeHead(200, { 'content-type': 'text/plain', 'content-length': body.length });
  res.end(body);
});
server.listen(Number(process.argv[2]), '127.0.0.1', () => console.log('ready'));
