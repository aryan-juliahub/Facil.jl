# Requests no well-behaved client sends, built with aioquic, and what the
# server answers. usage: misbehave.py <host> <port>, against `pyapp` of
# test/http3.jl. Prints PASS/FAIL lines and a RESULT line.
import asyncio, ssl, sys
from aioquic.asyncio import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.buffer import Buffer, encode_uint_var
from aioquic.h3.connection import H3_ALPN, H3Connection, FrameType, encode_frame
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.connection import QuicProtocolVersion
from aioquic.quic.events import ConnectionTerminated, StreamReset, StopSendingReceived

MESSAGE_ERROR, FRAME_UNEXPECTED, CLOSED_CRITICAL, EXCESSIVE_LOAD, NO_ERROR = 0x10E, 0x105, 0x104, 0x107, 0x100

class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.waiters, self.resp = {}, {}
        self.closed = None
        self.stop_sending = {}

    def _done(self, sid, value):
        w = self.waiters.pop(sid, None)
        if w and not w.done():
            w.set_result(value)

    def quic_event_received(self, event):
        if isinstance(event, StreamReset):
            self._done(event.stream_id, {"reset": event.error_code})
        elif isinstance(event, StopSendingReceived):
            self.stop_sending[event.stream_id] = event.error_code
        elif isinstance(event, ConnectionTerminated):
            self.closed = event.error_code
            for sid in list(self.waiters):
                self._done(sid, {"closed": event.error_code})
        try:
            events = self.h3.handle_event(event)
        except Exception:
            return
        for e in events:
            if not isinstance(e, (HeadersReceived, DataReceived)):
                continue
            r = self.resp.setdefault(e.stream_id, {"status": None, "body": bytearray()})
            if isinstance(e, HeadersReceived):
                h = {k.decode(): v.decode() for k, v in e.headers}
                if not h.get(":status", "1").startswith("1"):
                    r["status"] = int(h[":status"])
            else:
                r["body"] += e.data
            if e.stream_ended:
                self._done(e.stream_id, r)

    def wait(self, sid, timeout=10):
        fut = self._loop.create_future()
        self.waiters[sid] = fut
        self.transmit()
        return asyncio.wait_for(fut, timeout)

    async def request(self, headers, body=None, end=True, timeout=10):
        sid = self._quic.get_next_available_stream_id()
        self.h3.send_headers(sid, headers, end_stream=body is None and end)
        if body is not None:
            self.h3.send_data(sid, body, end_stream=end)
        return await self.wait(sid, timeout)

    async def get(self, path="/"):
        return await self.request(base(path))

def base(path="/", method="GET"):
    return [(b":method", method.encode()), (b":scheme", b"https"), (b":authority", AUTH), (b":path", path.encode())]

results = []
def check(name, cond, detail=""):
    results.append(bool(cond))
    print(("PASS  " if cond else "FAIL  ") + name + ("  (" + str(detail) + ")" if detail != "" else ""), flush=True)

def config(**k):
    return QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, verify_mode=ssl.CERT_NONE, **k)

async def fresh(fn, **k):
    try:
        async with connect(HOST, PORT, configuration=config(**k), create_protocol=Client) as c:
            return await fn(c)
    except Exception as e:
        return {"exception": repr(e)}

def pair(x):
    return x if isinstance(x, tuple) and len(x) == 2 else (x, False)

async def still_ok(c):
    r = await c.get("/")
    return r.get("status") == 200

async def main():
    async def t(c):
        r = await c.request([h for h in base() if h[0] != b":method"])
        return r, await still_ok(c)
    r, ok = pair(await fresh(t))
    check("no :method: stream reset with H3_MESSAGE_ERROR, connection kept", r.get("reset") == MESSAGE_ERROR and ok, r)

    async def t(c):
        r = await c.request(base() + [(b"X-Upper", b"1")])
        return r, await still_ok(c)
    r, ok = pair(await fresh(t))
    check("upper-case field name: H3_MESSAGE_ERROR, connection kept", r.get("reset") == MESSAGE_ERROR and ok, r)

    async def t(c):
        r = await c.request(base() + [(b"connection", b"close")])
        return r, await still_ok(c)
    r, ok = pair(await fresh(t))
    check("connection field: H3_MESSAGE_ERROR, connection kept", r.get("reset") == MESSAGE_ERROR and ok, r)

    async def t(c):
        r = await c.request(base("/echo", "POST") + [(b"content-length", b"10")], b"12345")
        return r, await still_ok(c)
    r, ok = pair(await fresh(t))
    check("body shorter than content-length: H3_MESSAGE_ERROR, connection kept", r.get("reset") == MESSAGE_ERROR and ok, r)

    async def t(c):
        r = await c.request(base("/echo", "POST") + [(b"content-length", b"3")], b"12345")
        return r, await still_ok(c)
    r, ok = pair(await fresh(t))
    check("body longer than content-length: H3_MESSAGE_ERROR, connection kept", r.get("reset") == MESSAGE_ERROR and ok, r)

    async def t(c):
        r = await c.request(base() + [(b"host", b"other.example")])
        return r
    r = await fresh(t)
    check("host differs from :authority: 400", r.get("status") == 400, r.get("status", r))

    async def t(c):
        sid = c._quic.get_next_available_stream_id()
        c._quic.send_stream_data(sid, encode_frame(FrameType.DATA, b"early"))
        return await c.wait(sid)
    r = await fresh(t)
    check("DATA before HEADERS: connection closed with H3_FRAME_UNEXPECTED", r.get("closed") == FRAME_UNEXPECTED, r)

    async def t(c):
        await c.get("/")
        c._quic.send_stream_data(c.h3._local_control_stream_id, encode_frame(FrameType.SETTINGS, b""))
        return await c.request(base("/slow-does-not-exist"))
    r = await fresh(t)
    check("second SETTINGS frame: connection closed with H3_FRAME_UNEXPECTED", r.get("closed") == FRAME_UNEXPECTED, r)

    async def t(c):
        await c.get("/")
        c._quic.send_stream_data(c.h3._local_control_stream_id, b"", end_stream=True)
        sid = c._quic.get_next_available_stream_id()
        c.h3.send_headers(sid, base("/stream"), end_stream=True)
        return await c.wait(sid)
    r = await fresh(t)
    check("control stream closed: connection closed with H3_CLOSED_CRITICAL_STREAM", r.get("closed") == CLOSED_CRITICAL, r)

    async def t(c):
        sid = c._quic.get_next_available_stream_id()
        c._quic.send_stream_data(sid, encode_frame(0x21 + 0x1F * 3, b"grease"))
        c.h3.send_headers(sid, base(), end_stream=True)
        return await c.wait(sid)
    r = await fresh(t)
    check("unknown frame type before the request: ignored", r.get("status") == 200, r.get("status", r))

    # request heads over the limits are in test/http3.jl (curl): pylsqpack cannot encode them

    async def t(c):
        # a request cancelled half-way, then the connection is used again
        sid = c._quic.get_next_available_stream_id()
        c.h3.send_headers(sid, base("/echo", "POST") + [(b"content-length", b"100000")])
        c.h3.send_data(sid, b"x" * 1000, end_stream=False)
        c.transmit()
        await asyncio.sleep(0.2)
        c._quic.reset_stream(sid, 0x10C)
        c.transmit()
        return await still_ok(c)
    ok = await fresh(t)
    check("request cancelled half-way: connection kept", ok is True, ok)

    async def t(c):
        # answered before its body arrived: the response, then a request to stop sending
        sid = c._quic.get_next_available_stream_id()
        c.h3.send_headers(sid, base("/missing", "POST") + [(b"content-length", str(60 << 20).encode())])
        c.h3.send_data(sid, b"x" * 1000, end_stream=False)
        r = await c.wait(sid)
        await asyncio.sleep(0.2)
        return r, c.stop_sending.get(sid), await still_ok(c)
    r = await fresh(t)
    check("too large by content-length: 413, STOP_SENDING(H3_NO_ERROR), connection kept",
          isinstance(r, tuple) and r[0].get("status") == 413 and r[1] == NO_ERROR and r[2], r)

    async def t(c):
        # streams opened and cancelled as fast as the stream limit allows
        n = 0
        for _ in range(60):
            for _ in range(50):
                try:
                    sid = c._quic.get_next_available_stream_id()
                    c.h3.send_headers(sid, base("/stream"), end_stream=False)
                    c._quic.reset_stream(sid, 0x10C)
                    n += 1
                except Exception:
                    break
            c.transmit()
            await asyncio.sleep(0.05)
            if c.closed is not None:
                break
        return n, c.closed
    r = await fresh(t)
    check("rapid reset: connection closed with H3_EXCESSIVE_LOAD after about 1000",
          isinstance(r, tuple) and r[1] == EXCESSIVE_LOAD and 900 <= r[0] <= 2500, r)

    async def t(c):
        r = await c.get("/")
        return r.get("status"), c._quic._version
    r = await fresh(t, supported_versions=[QuicProtocolVersion.VERSION_2])
    check("QUIC version 2", isinstance(r, tuple) and r[0] == 200 and r[1] == QuicProtocolVersion.VERSION_2, r)

    print("RESULT %d of %d passed" % (sum(results), len(results)))
    return 0 if all(results) else 1

HOST, PORT = sys.argv[1], int(sys.argv[2])
AUTH = ("%s:%d" % (HOST, PORT)).encode()
sys.exit(asyncio.run(main()))
