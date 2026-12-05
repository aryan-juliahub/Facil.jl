# An HTTP/3 client on aioquic: its own QUIC and TLS 1.3 code, unrelated to the
# server's ngtcp2 and OpenSSL. usage: client.py <host> <port>, against `pyapp`
# of test/http3.jl. Prints PASS/FAIL lines and a RESULT line.
import asyncio, hashlib, ssl, sys, time
from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration

class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.waiters, self.resp = {}, {}

    def quic_event_received(self, event):
        for e in self.h3.handle_event(event):
            if not isinstance(e, (HeadersReceived, DataReceived)):
                continue
            r = self.resp.setdefault(e.stream_id, {"status": None, "headers": {}, "body": bytearray(), "pieces": 0})
            if isinstance(e, HeadersReceived):
                h = {k.decode(): v.decode() for k, v in e.headers}
                if not h.get(":status", "").startswith("1"):
                    r["status"], r["headers"] = int(h[":status"]), h
            else:
                r["body"] += e.data
                r["pieces"] += 1 if e.data else 0
            if e.stream_ended:
                w = self.waiters.pop(e.stream_id, None)
                if w and not w.done():
                    w.set_result(r)

    async def request(self, method, path, body=None, extra=()):
        sid = self._quic.get_next_available_stream_id()
        headers = [(b":method", method.encode()), (b":scheme", b"https"), (b":authority", AUTH), (b":path", path.encode())]
        headers += [(k.encode(), v.encode()) for k, v in extra]
        if body is not None:
            headers.append((b"content-length", str(len(body)).encode()))
        self.h3.send_headers(sid, headers, end_stream=body is None)
        if body is not None:
            self.h3.send_data(sid, body, end_stream=True)
        fut = self._loop.create_future()
        self.waiters[sid] = fut
        self.transmit()
        return await asyncio.wait_for(fut, 60)

async def main(host, port):
    cfg = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, verify_mode=ssl.CERT_NONE)
    ok = True
    def check(name, cond, detail=""):
        nonlocal ok
        ok = ok and bool(cond)
        print(("PASS  " if cond else "FAIL  ") + name + (" " + detail if detail else ""))
    async with connect(host, port, configuration=cfg, create_protocol=Client) as c:
        r = await c.request("GET", "/")
        check("GET /", r["status"] == 200 and bytes(r["body"]) == b"hello HTTP/3.0", repr(bytes(r["body"])))
        check("alt-svc on an HTTP/3 response", "alt-svc" in r["headers"], r["headers"].get("alt-svc", ""))
        r = await c.request("GET", "/1mb")
        want = hashlib.sha256(bytes((i * 31) & 0xFF for i in range(1 << 20))).hexdigest()
        check("1 MiB down, sha256", r["status"] == 200 and hashlib.sha256(r["body"]).hexdigest() == want)
        up = bytes((i * 7 + 3) & 0xFF for i in range(5_000_000))
        t0 = time.time()
        r = await c.request("POST", "/sha", up)
        check("5 MB up, sha256 computed by the server", bytes(r["body"]).decode() == hashlib.sha256(up).hexdigest(), "%.2f s" % (time.time() - t0))
        r = await c.request("GET", "/missing")
        check("404", r["status"] == 404 and bytes(r["body"]) == b"nope")
        # no HEAD here: aioquic 1.2 counts a HEAD response's content-length against its (empty) body
        r = await c.request("GET", "/stream")
        check("streamed response", bytes(r["body"]) == b"".join(b"chunk %d\n" % i for i in range(1, 6)) and r["pieces"] >= 2, "%d pieces" % r["pieces"])
        r = await c.request("POST", "/echo", b"x" * 70000, extra=[("cookie", "a=1"), ("cookie", "b=2")])
        check("echo 70 kB", bytes(r["body"]) == b"x" * 70000)
        rs = await asyncio.gather(*[c.request("GET", "/1mb" if i % 2 else "/") for i in range(60)])
        good = sum(1 for i, r in enumerate(rs) if r["status"] == 200 and (len(r["body"]) == (1 << 20) if i % 2 else bytes(r["body"]) == b"hello HTTP/3.0"))
        check("60 streams at once on one connection", good == 60, "%d ok" % good)
        r = await c.request("GET", "/peer")
        check("client address", b"127.0.0.1" in bytes(r["body"]), bytes(r["body"]).decode())
    print("RESULT", "ok" if ok else "failed")
    return 0 if ok else 1

host, port = sys.argv[1], int(sys.argv[2])
AUTH = ("%s:%d" % (host, port)).encode()
sys.exit(asyncio.run(main(host, port)))
