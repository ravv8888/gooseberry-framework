#!/usr/bin/env python3
"""The tests of test.py over TLS, HTTP/2 and HTTP/3, and some of their own.

    pip install h2 aioquic
    python3 tests/test_tls.py       (needs goose and openssl on PATH)
"""
import asyncio, faulthandler, os, random, shutil, socket, ssl, struct, subprocess, sys, tempfile, threading, time
from email.message import Message

import h2.config, h2.connection, h2.errors, h2.events
from aioquic.asyncio.client import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamReset

from hyperframe.frame import GoAwayFrame

import test
from test import Server, check

# aioquic doesn't know that the answer to a HEAD has a length but no body.
H3Connection._check_content_length = lambda self, stream: None

HERE, GEN, GOOSE = test.HERE, test.GEN, test.GOOSE


class Response:
    def __init__(self, fields):
        self.headers = Message()
        for k, v in fields:
            k, v = k if isinstance(k, str) else k.decode(), v if isinstance(v, str) else v.decode()
            if k == ":status":
                self.status = int(v)
            else:
                self.headers[k] = v
        self.getheader = self.headers.get


class H2:
    """A client connection that runs many requests at once."""

    def __init__(self, s):
        self.s = s.connect(["h2"])
        assert self.s.selected_alpn_protocol() == "h2"
        self.c = h2.connection.H2Connection(h2.config.H2Configuration(header_encoding=None, validate_outbound_headers=False, normalize_outbound_headers=False))
        # h2 takes a GOAWAY for the end, though requests that have begun go on.
        self.c._frame_dispatch_table[GoAwayFrame] = self.goaway
        self.c.initiate_connection()
        self.c.increment_flow_control_window(1 << 24)
        self.host, self.done, self.part, self.todo, self.gone = f"127.0.0.1:{s.port}", {}, {}, {}, None
        self.open = True
        self.flush()

    def goaway(self, frame):
        self.gone = frame.error_code
        return [], []

    def flush(self):
        for i, body in list(self.todo.items()):
            while body and i in self.todo:
                n = min(len(body), self.c.local_flow_control_window(i), self.c.max_outbound_frame_size)
                if n <= 0:
                    break
                self.c.send_data(i, body[:n], end_stream=n == len(body))
                body = body[n:]
            if body:
                self.todo[i] = body
            else:
                del self.todo[i]
        self.s.sendall(self.c.data_to_send())

    def start(self, method, path, body=None, headers={}, end=True):
        i = self.c.get_next_available_stream_id()
        fields = [(":method", method), (":scheme", "https"), (":authority", self.host), (":path", path)]
        fields += [(k.lower(), v) for k, v in (headers.items() if isinstance(headers, dict) else headers)]
        body = body.encode() if isinstance(body, str) else body
        self.c.send_headers(i, fields, end_stream=not body and end)
        if body:
            self.todo[i] = body
        self.part[i] = [None, bytearray()]
        self.flush()
        return i

    def step(self):
        data = self.s.recv(65536)
        if not data:
            self.open = False
            return
        for e in self.c.receive_data(data):
            if isinstance(e, h2.events.ResponseReceived):
                self.part[e.stream_id][0] = Response(e.headers)
            elif isinstance(e, h2.events.DataReceived):
                self.part[e.stream_id][1] += e.data
                self.c.acknowledge_received_data(e.flow_controlled_length, e.stream_id)
            elif isinstance(e, h2.events.StreamEnded):
                r, d = self.part.pop(e.stream_id)
                self.done[e.stream_id] = (r.status, bytes(d).decode(), r)
                self.todo.pop(e.stream_id, None)
            elif isinstance(e, h2.events.StreamReset):
                self.todo.pop(e.stream_id, None)
                self.done.setdefault(e.stream_id, ("reset", e.error_code, None))
        self.flush()

    def wait(self, i):
        while i not in self.done and self.open:
            self.step()
        return self.done.get(i, ("gone", self.gone, None))

    def req(self, *a, **k):
        return self.wait(self.start(*a, **k))


class H3(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h, self.part, self.end, self.host = H3Connection(self._quic), {}, None, "127.0.0.1"

    def quic_event_received(self, e):
        if isinstance(e, ConnectionTerminated):
            self.end = e.error_code
            for p in self.part.values():
                if not p[2].done():
                    p[2].set_result(("gone", e.error_code, None))
        if isinstance(e, StreamReset) and e.stream_id in self.part and not self.part[e.stream_id][2].done():
            self.part[e.stream_id][2].set_result(("reset", e.error_code, None))
        for h in self.h.handle_event(e):
            p = self.part.get(h.stream_id)
            if not p:
                continue
            if isinstance(h, HeadersReceived):
                p[0] = Response(h.headers)
            elif isinstance(h, DataReceived):
                p[1] += h.data
            else:
                continue
            if h.stream_ended and not p[2].done():
                p[2].set_result((p[0].status, bytes(p[1]).decode(), p[0]))

    def start(self, method, path, body=None, headers={}, end=True):
        i = self._quic.get_next_available_stream_id()
        fields = [(":method", method), (":scheme", "https"), (":authority", self.host), (":path", path)]
        fields += [(k.lower(), v) for k, v in (headers.items() if isinstance(headers, dict) else headers)]
        body = body.encode() if isinstance(body, str) else body
        self.part[i] = [None, bytearray(), asyncio.get_running_loop().create_future()]
        self.h.send_headers(i, [(k.encode(), v.encode()) for k, v in fields], end_stream=not body and end)
        if body:
            self.h.send_data(i, body, end)
        self.transmit()
        return i

    async def req(self, *a, **k):
        return await asyncio.wait_for(self.part[self.start(*a, **k)][2], 30)


def quic(s, port=None, **options):
    c = QuicConfiguration(is_client=True, alpn_protocols=["h3"], server_name="127.0.0.1", max_data=1 << 25, max_stream_data=1 << 25, **options)
    c.load_verify_locations(s.cert)
    return connect("127.0.0.1", port or s.port, configuration=c, create_protocol=H3)


class TLSServer(Server):
    tls = True

    def __init__(self, exe, workers, cert, key):
        self.cert = cert
        self.via = "h1"
        super().__init__(exe, workers, cert, key)

    def connect(self, alpn=["http/1.1"]):
        c = ssl.create_default_context(cafile=self.cert)
        c.set_alpn_protocols(alpn)
        return c.wrap_socket(super().connect(), server_hostname="127.0.0.1", suppress_ragged_eofs=False)

    def req(self, method, path, body=None, headers={}):
        if self.via == "h2":
            c = H2(self)
            r = c.req(method, path, body, headers)
            c.s.close()
            return r
        if self.via == "h3":
            async def go():
                async with quic(self) as c:
                    return await c.req(method, path, body, headers)
            return asyncio.run(go())
        s = self.connect()
        import http.client
        c = http.client.HTTPConnection("127.0.0.1", self.port)
        c.sock = s
        c.request(method, path, body, headers)
        r = c.getresponse()
        data = r.read().decode()
        c.close()
        return r.status, data, r


def test_common(s, version, many):
    """many(list of requests) answers them all over one connection, at once."""
    host = f"127.0.0.1:{s.port}" if s.via == "h2" else "127.0.0.1"
    st, body, r = s.req("GET", "/seen", headers=[("cookie", "a=1"), ("cookie", "b=2"), ("x", "y")])
    check(version + " request", (st, body), (200, f"{version} host={host} cookie=a=1; b=2 n=3"))
    check(version + " alt-svc", (r.getheader("alt-svc"), r.getheader("connection")), (f'h3=":{s.port}"; ma=86400', None))
    check(version + " host differs", s.req("GET", "/seen", headers={"host": "evil"})[0], 400)
    check(version + " host agrees", s.req("GET", "/seen", headers={"host": host})[0], 200)
    check(version + " many fields", s.req("GET", "/seen", headers=[(f"a{i}", "b") for i in range(65)])[0], 431)
    check(version + " long fields", s.req("GET", "/seen", headers=[(f"a{i}", "b" * 1000) for i in range(20)])[:2], (431, '{"error":"headers too large"}'))
    check(version + " too large", s.req("PUT", "/echo", b"x" * 3000001)[:2], (413, '{"error":"body too large"}'))
    out = many([("GET", f"/users/{i}") for i in range(500)])
    check(version + " at once", [o[1] for o in out], [f"user {i} q=-" for i in range(500)])
    out = many([("PUT", "/echo", b"x" * (i * 10000)) for i in range(60)])
    check(version + " uploads at once", [o[1] for o in out], [str(i * 10000) for i in range(60)])
    out = many([("GET", f"/big?n={i * 40000}") for i in range(60)])
    check(version + " downloads at once", [len(o[1]) for o in out], [i * 40000 for i in range(60)])


def h2_many(s):
    def many(reqs):
        c, out = H2(s), []
        for at in range(0, len(reqs), 100):
            out += [c.wait(i) for i in [c.start(*r) for r in reqs[at:at + 100]]]
        c.s.close()
        return out
    return many


def h3_many(s, port=None):
    def many(reqs):
        async def go():
            async with quic(s, port) as c:
                out = []
                for at in range(0, len(reqs), 100):
                    out += await asyncio.gather(*[c.req(*r) for r in reqs[at:at + 100]])
                return out
        return asyncio.run(go())
    return many


def test_h2(s):
    c = H2(s)
    # The 101st request at once ends the connection, should a client dare.
    c.req("GET", "/users/me")
    check("h2 limit is announced", c.c.remote_settings.max_concurrent_streams, 100)
    c.c.remote_settings.max_concurrent_streams = 1000
    c.c.remote_settings.acknowledge()
    ids = [c.start("PUT", "/echo", end=False) for _ in range(101)]
    check("h2 too many at once", c.wait(ids[-1])[:2], ("gone", h2.errors.ErrorCodes.PROTOCOL_ERROR))
    c.s.close()
    # A request given up by the client, again and again.
    for n in (50, 3000):
        c = H2(s)
        try:
            for _ in range(n):
                i = c.start("GET", "/big?n=100000")
                c.c.reset_stream(i)
            c.flush()
            c.s.settimeout(2)
            r = c.req("GET", "/users/me")
        except (OSError, h2.exceptions.ProtocolError):
            r = None
        if n == 50:
            check("h2 resets", r[:2], (200, "me"))
        c.s.close()
    check("h2 lives after a flood of resets", s.req("GET", "/users/me")[:2], (200, "me"))
    # Garbage, and frames that are nearly right.
    random.seed(3)
    for i in range(300):
        c = H2(s)
        c.start("PUT", "/echo", b"abc")
        c.start("GET", "/users/a", headers={"cookie": "x"}, end=False)
        k = s.connect(["h2"])
        good = h2.connection.H2Connection(h2.config.H2Configuration())
        good.initiate_connection()
        good.send_headers(1, [(":method", "POST"), (":scheme", "https"), (":authority", "a"), (":path", "/echo")])
        good.send_data(1, b'{"name":"x"}', end_stream=True)
        good.ping(b"12345678")
        b = bytearray(good.data_to_send())
        for _ in range(random.randint(1, 5)):
            b[random.randrange(24, len(b))] = random.randrange(256)
        k.sendall(b)
        k.settimeout(0.02)
        try:
            while k.recv(65536):
                pass
        except OSError:
            pass
        k.close()
        c.s.close()
    check("h2 lives after garbage", s.req("GET", "/users/me")[:2], (200, "me"))
    # Without a protocol in common there is no connection.
    try:
        s.connect(["h9"])
        check("ALPN", "connected", "refused")
    except ssl.SSLError as e:
        check("ALPN", "NO_APPLICATION_PROTOCOL" in str(e), True)
    k = socket.create_connection(("127.0.0.1", s.port))
    k.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    try:
        r = k.recv(999)
    except ConnectionResetError:
        r = b""
    check("no plain HTTP on the TLS port", b"HTTP/1.1 200" in r, False)
    k.close()


class Lossy:
    """A UDP proxy that loses, repeats and delays packets."""

    def __init__(self, port, loss):
        self.front, self.loss, self.to, self.port = socket.socket(socket.AF_INET, socket.SOCK_DGRAM), loss, port, None
        self.front.bind(("127.0.0.1", 0))
        self.port, self.back, self.client = self.front.getsockname()[1], self.new_back(), None
        self.rand, self.open = random.Random(1), True
        threading.Thread(target=self.run, daemon=True).start()

    def new_back(self):
        b = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        b.bind(("127.0.0.1", 0))
        return b

    def run(self):
        import select
        while self.open:
            for k in select.select([self.front, self.back], [], [], 0.1)[0]:
                d, a = k.recvfrom(65536)
                if k is self.front:
                    self.client = a
                send = (lambda d=d, b=self.back: b.sendto(d, ("127.0.0.1", self.to))) if k is self.front else (lambda d=d: self.front.sendto(d, self.client))
                r = self.rand.random()
                if r < self.loss:
                    continue
                if r < self.loss * 2:
                    threading.Timer(0.02, send).start()
                    continue
                send()
                if r < self.loss * 3:
                    send()


def test_h3(s):
    p = Lossy(s.port, 0.05)
    t = time.time()
    many = h3_many(s, p.port)
    out = many([("GET", f"/users/{i}") for i in range(200)] + [("GET", "/big?n=2000000"), ("PUT", "/echo", b"x" * 1000000)])
    check("h3 over a bad line", ([o[1] for o in out[:200]], len(out[200][1]), out[201][1]), ([f"user {i} q=-" for i in range(200)], 2000000, "1000000"))
    p.open = False

    if s.workers == 0:
        async def moves():
            p = Lossy(s.port, 0)
            async with quic(s, p.port) as c:
                a = await c.req("GET", "/users/1")
                p.back = p.new_back()  # a new address, as after NAT rebinding
                b = await c.req("GET", "/users/2")
                d = await c.req("GET", "/big?n=500000")
                p.open = False
                return a[1], b[1], len(d[1])
        check("h3 client changes its address", asyncio.run(moves()), ("user 1 q=-", "user 2 q=-", 500000))

    async def gives_up():
        async with quic(s) as c:
            for _ in range(500):
                i = c.start("PUT", "/echo", b"abc", end=False)
                c._quic.reset_stream(i, 0x10C)
                c._quic.stop_stream(i, 0x10C)
                c.transmit()
                await asyncio.sleep(0)
            return (await c.req("GET", "/users/me"))[:2]
    check("h3 resets", asyncio.run(gives_up()), (200, "me"))

    # Garbage
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.settimeout(1)
    random.seed(4)
    for i in range(3000):
        d = bytearray(random.randbytes(random.choice([1, 7, 21, 40, 60, 1200, 1400])))
        d[0] = random.choice([d[0], 0xC0 | d[0], 0x40 | d[0] & 0x3F])
        if i % 2 and len(d) > 30:
            d[1:7] = b"\0\0\0\1\x08" + d[6:7]
        u.sendto(d, ("127.0.0.1", s.port))
    u.close()
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.settimeout(2)
    u.sendto(b"\xc0\x1a\x2a\x3a\x4a\x08" + b"d" * 8 + b"\x04" + b"s" * 4 + bytes(1200), ("127.0.0.1", s.port))
    r = u.recv(999)
    check("h3 version negotiation", (r[1:5], r[5:10], b"\0\0\0\1" in r[10:]), (bytes(4), b"\x04ssss", True))
    u.sendto(b"\x41" + bytes(99), ("127.0.0.1", s.port))
    r = u.recv(999)
    check("h3 stateless reset", (r[0] & 0xC0, 21 <= len(r) < 100), (0x40, True))
    check("h3 lives after garbage", h3_many(s)([("GET", "/users/me")])[0][:2], (200, "me"))


def test_crash(s):
    c = H2(s)
    ids = [c.start("GET", "/crash?i=9" if i % 10 == 5 else f"/users/{i}") for i in range(50)]
    out = [c.wait(i)[:2] for i in ids]
    want = [(500, '{"error":"internal server error"}') if i % 10 == 5 else (200, f"user {i} q=-") for i in range(50)]
    check("h2 crash is a 500, the rest go on", out, want)
    out = h3_many(s)([("GET", "/crash?i=9" if i % 10 == 5 else f"/users/{i}") for i in range(50)])
    check("h3 crash is a 500, the rest go on", [o[:2] for o in out], want)


def test_stop(s):
    """What has begun is finished; idle and stuck connections don't hold up the end."""
    async def go():
        idle, ws = H2(s), test.join(s, "z")
        busy = H2(s)
        big = busy.start("GET", "/big?n=20000000")
        async with quic(s) as c, quic(s) as c2:
            await c2.req("GET", "/users/me")
            await c.req("GET", "/users/me")
            big3 = asyncio.ensure_future(c.req("GET", "/big?n=3000000"))
            await asyncio.sleep(0.02)
            s.p.terminate()
            r = await asyncio.get_running_loop().run_in_executor(None, busy.wait, big)
            check("stop: h2 finishes", (r[0], len(r[1])), (200, 20000000))
            r = await big3
            check("stop: h3 finishes", (r[0], len(r[1])), (200, 3000000))
            check("stop: WebSocket", ws.closed(), 1001)
            await asyncio.wait_for(c2.wait_closed(), 5)
            check("stop: h3 told", c2.end, 0x100)
        while idle.open:
            idle.step()
        check("stop: exit code", s.p.wait(6), 0)
    t = time.time()
    asyncio.run(go())
    check("stop: in time", time.time() - t < 6, True)


def main():
    faulthandler.dump_traceback_later(int(os.environ.get("LIMIT", 400)), exit=True)
    app, tmp = os.path.join(HERE, "app"), tempfile.mkdtemp()
    subprocess.run([GOOSE, GEN, "--", app], check=True, stdout=subprocess.DEVNULL)
    exe = os.environ.get("EXE") or os.path.join(tmp, "app")
    if "EXE" not in os.environ:
        subprocess.run([GOOSE, "build", "-o", exe, os.path.join(app, "app_tls.goose")], check=True, stdout=subprocess.DEVNULL)
    for kind, workers in (("ec", 0), ("rsa", 3)):
        cert, key = os.path.join(tmp, kind + ".pem"), os.path.join(tmp, kind + ".key")
        new = ["rsa:2048"] if kind == "rsa" else ["ec", "-pkeyopt", "ec_paramgen_curve:P-256"]
        subprocess.run(["openssl", "req", "-x509", "-newkey", *new, "-nodes", "-keyout", key, "-out", cert, "-days", "2",
                        "-subj", "/CN=gooseberry test", "-addext", "subjectAltName=IP:127.0.0.1"], check=True, stderr=subprocess.DEVNULL)
        s = TLSServer(exe, workers, cert, key)
        s.workers = workers
        test.test_http(s), test.test_wire(s), test.test_idle(s), test.test_ws(s), test.test_publish(s)
        for via, version, many in (("h2", "HTTP/2", h2_many(s)), ("h3", "HTTP/3", h3_many(s))):
            s.via = via
            test.test_http(s)
            test_common(s, version, many)
        s.via = "h2"
        test_h2(s)
        test_h3(s)
        if workers:
            test_crash(s)
        test_stop(s)
    shutil.rmtree(tmp)
    print(f"{test.passed} passed, {test.failed} failed")
    sys.exit(test.failed > 0)


if __name__ == "__main__":
    main()
