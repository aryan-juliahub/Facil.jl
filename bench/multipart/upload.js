// The Node.js side of the upload measurement in run.sh: http and busboy,
// counting the bytes of every file in a multipart upload.
//   node bench/multipart/upload.js 3802
'use strict';
const http = require('http');
const busboy = require('busboy');

http.createServer((req, res) => {
  if (req.method !== 'POST') return res.end('ready');
  let n = 0;
  const bb = busboy({ headers: req.headers });
  bb.on('file', (name, file) => file.on('data', (d) => { n += d.length; }));
  bb.on('error', () => { res.statusCode = 400; res.end(); });
  bb.on('close', () => res.end(String(n)));
  req.pipe(bb);
}).listen(Number(process.argv[2]), '127.0.0.1');
