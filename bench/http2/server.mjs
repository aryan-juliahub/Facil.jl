// Node's http2 module, cleartext. usage: node server.mjs <port>
import http2 from 'node:http2';

const tiny = Buffer.from('Hello, World!');
const big = Buffer.alloc(100 * 1024, 'x');
const server = http2.createServer({ maxSessionMemory: 256, settings: { maxConcurrentStreams: 1000 } });
server.on('stream', (stream, headers) => {
  const body = headers[':path'] === '/100k' ? big : tiny;
  stream.respond({ ':status': 200, 'content-type': 'text/plain', 'content-length': body.length });
  stream.end(body);
});
server.listen(Number(process.argv[2]), '127.0.0.1', () => console.log('ready'));
