# usage: abuse.py <port>   Raw-frame cases against the HTTP/2 fixture; prints PASS/FAIL lines.
import socket, struct, sys, time

PORT = int(sys.argv[1])
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
DATA, HEADERS, PRIORITY, RST, SETTINGS, PING, GOAWAY, WINDOW, CONT = 0, 1, 2, 3, 4, 6, 7, 8, 9

def frame(t, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([t, flags]) + struct.pack(">I", sid) + payload

def lit(name, value):
    s = lambda x: bytes([len(x)]) + x.encode()
    return b"\x00" + s(name) + s(value)

def block(path="/tiny", method="GET"):
    return lit(":method", method) + lit(":scheme", "http") + lit(":path", path) + lit(":authority", "raw.test")

def connect():
    s = socket.create_connection(("127.0.0.1", PORT))
    s.sendall(PREFACE + frame(SETTINGS, 0, 0))
    return s

def send(s, data):
    try:
        s.sendall(data)
    except OSError:
        pass

def read(s, timeout=3.0):
    """Frames until the server closes or `timeout` passes: (frames, closed)."""
    s.settimeout(timeout)
    buf, out, closed = b"", [], False
    try:
        while True:
            d = s.recv(65536)
            if not d:
                closed = True
                break
            buf += d
            while len(buf) >= 9:
                n = int.from_bytes(buf[:3], "big")
                if len(buf) < 9 + n:
                    break
                out.append((buf[3], buf[4], int.from_bytes(buf[5:9], "big") & 0x7FFFFFFF, buf[9:9 + n]))
                buf = buf[9 + n:]
    except socket.timeout:
        pass
    except OSError:
        closed = True
    return out, closed

def goaway(frames):
    g = [f for f in frames if f[0] == GOAWAY]
    return int.from_bytes(g[-1][3][4:8], "big") if g else None

def result(name, ok, detail=""):
    print("%s  h2: %s%s" % ("PASS" if ok else "FAIL", name, "  (%s)" % detail if detail else ""))

def ended_with(name, data, code, prelude=b""):
    s = connect()
    send(s, prelude + data)
    frames, closed = read(s)
    result(name, closed and goaway(frames) == code, "closed=%s goaway=%s" % (closed, goaway(frames)))

def alive():
    s = connect()
    send(s, frame(HEADERS, 5, 1, block()))
    frames, _ = read(s, 1.0)
    return any(f[0] == DATA and f[3] == b"hello" for f in frames)

b = block()
ended_with("rapid reset ends the connection", b"".join(frame(HEADERS, 5, sid, b) + frame(RST, 0, sid, struct.pack(">I", 8)) for sid in range(1, 4001, 2)), 11)
ended_with("CONTINUATION flood ends the connection", frame(HEADERS, 1, 1, b) + b"".join(frame(CONT, 0, 1, lit("x-%d" % i, "y")) for i in range(200)), 11)
ended_with("PING flood ends the connection", frame(PING, 0, 0, bytes(8)) * 5000, 11)
ended_with("SETTINGS flood ends the connection", frame(SETTINGS, 0, 0) * 5000, 11)
ended_with("empty DATA flood ends the connection", frame(DATA, 0, 1) * 5000, 11, frame(HEADERS, 4, 1, block("/echo", "POST")))
ended_with("HPACK bomb ends the connection", frame(HEADERS, 5, 1, b + b"\x40\x05x-big\x7f\xb9\x16" + b"a" * 3000 + b"\xbe" * 12000), 11)
ended_with("DATA on a stream the client reset", frame(HEADERS, 4, 1, block("/count", "POST")) + frame(RST, 0, 1, struct.pack(">I", 8)) + frame(DATA, 1, 1, b"x"), 5)
ended_with("HEADERS on a lower stream id", frame(HEADERS, 5, 5, b) + frame(HEADERS, 5, 3, b), 1)
ended_with("PRIORITY on stream 0", frame(PRIORITY, 0, 0, struct.pack(">IB", 1, 16)), 1)
ended_with("PRIORITY that depends on itself", frame(HEADERS, 5, 1, b) + frame(PRIORITY, 0, 1, struct.pack(">IB", 1, 16)), 1)

# WebSockets on streams (RFC 8441) are held to the same budgets
def ws_block(protocol="websocket", method="CONNECT"):
    return (lit(":method", method) + lit(":protocol", protocol) + lit(":scheme", "http") + lit(":path", "/ws") +
            lit(":authority", "raw.test") + lit("sec-websocket-version", "13"))

w = ws_block()
ended_with("WebSocket: rapid reset of extended CONNECT streams ends the connection",
           b"".join(frame(HEADERS, 4, sid, w) + frame(RST, 0, sid, struct.pack(">I", 8)) for sid in range(1, 4001, 2)), 11)
ended_with("WebSocket: empty DATA flood on its stream ends the connection", frame(DATA, 0, 1) * 5000, 11, frame(HEADERS, 4, 1, w))
ended_with("WebSocket: DATA after the client reset its stream",
           frame(HEADERS, 4, 1, w) + frame(RST, 0, 1, struct.pack(">I", 8)) + frame(DATA, 0, 1, b"\x81\x80\x00\x00\x00\x00"), 5)

s = connect()
send(s, frame(HEADERS, 4, 1, w))
frames, _ = read(s, 0.5)
opened = any(f[0] == HEADERS and f[2] == 1 and f[3][:1] == b"\x88" for f in frames)
# pings inside the tunnel, never read: the answers pile up and the socket is dropped, not the connection
ping = b"\x89\x80\x00\x00\x00\x00"
send(s, frame(DATA, 0, 1, ping * 1000) * 10 + frame(HEADERS, 5, 3, b))
frames, closed = read(s, 1.5)
result("WebSocket: a stream with pings beside a request", opened and not closed and goaway(frames) is None and
       any(f[0] == DATA and f[2] == 3 and f[3] == b"hello" for f in frames), "opened=%s closed=%s goaway=%s" % (opened, closed, goaway(frames)))
s.close()

s = connect()
send(s, frame(HEADERS, 4, 1, ws_block(method="GET")) + frame(HEADERS, 5, 3, b))
frames, closed = read(s, 1.0)
result("WebSocket: :protocol on a GET resets the stream", any(f[0] == RST and f[2] == 1 for f in frames) and not closed and
       any(f[0] == DATA and f[2] == 3 and f[3] == b"hello" for f in frames))
s.close()

# DATA still on the way to a stream the server reset is not an error
s = connect()
send(s, frame(HEADERS, 4, 1, block("/refuse", "POST")))
frames, _ = read(s, 0.5)
got_rst = any(f[0] == RST and f[2] == 1 for f in frames)
send(s, frame(DATA, 0, 1, b"z" * 1000) * 20 + frame(DATA, 1, 1, b"end") + frame(HEADERS, 5, 3, b))
frames, closed = read(s, 1.0)
result("DATA after the server's reset is ignored", got_rst and not closed and goaway(frames) is None and any(f[0] == DATA and f[2] == 3 and f[3] == b"hello" for f in frames),
       "rst=%s closed=%s goaway=%s" % (got_rst, closed, goaway(frames)))

# a reader with a zero window is dropped once the output cap is passed
s = connect()
send(s, frame(SETTINGS, 0, 0, struct.pack(">HI", 4, 0)) + b"".join(frame(HEADERS, 5, sid, block("/big")) for sid in range(1, 41, 2)))
frames, closed = read(s, 12.0)
result("a reader that never opens its window is dropped", closed)
result("the server still answers", alive())
