#!/usr/bin/env python3
"""End-to-end tests of gooseberry. Usage: python3 tests/test.py   (needs goose on PATH)"""
import base64, concurrent.futures, hashlib, http.client, json, os, shutil, signal, socket, ssl, struct, subprocess, sys, tempfile, time

try:
    import resource
except ImportError:
    resource = None

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
GEN = os.path.join(ROOT, "gooseberry", "routegen.goose")
GOOSE = os.environ.get("GOOSE", "goose")
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
    else:
        failed += 1
        print(f"FAIL {name}\n  got  {got!r}\n  want {want!r}")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Server:
    tls = False

    def __init__(self, exe, workers, *args):
        self.port = free_port()
        cmd = exe if isinstance(exe, list) else [exe]
        self.p = subprocess.Popen(cmd + [str(self.port), str(workers), *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(200):
            try:
                socket.create_connection(("127.0.0.1", self.port)).close()
                return
            except OSError:
                time.sleep(0.05)
        raise SystemExit("the server did not start: " + self.p.stdout.read().decode())

    def connect(self):
        return socket.create_connection(("127.0.0.1", self.port), timeout=10)

    def req(self, method, path, body=None, headers={}):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.request(method, path, body, headers)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data.decode(), r

    def raw(self, data, pause=0, shut=False):
        """Sends bytes (or a list, with pauses) and reads until the server closes."""
        s = self.connect()
        for part in data if isinstance(data, list) else [data]:
            s.sendall(part)
            if pause:
                time.sleep(pause)
        if shut:
            s.shutdown(socket.SHUT_WR)
        out = b""
        while chunk := s.recv(65536):
            out += chunk
        s.close()
        return out

    def stop(self):
        self.p.send_signal(signal.SIGTERM)
        try:
            out, _ = self.p.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            return "did not stop", ""
        return self.p.returncode, out.decode()


def test_http(s):
    get = lambda path, **k: s.req("GET", path, **k)[:2]
    # Routing
    check("static beats param", get("/users/me"), (200, "me"))
    check("param", get("/users/ala"), (200, "user ala q=-"))
    check("trailing slash", get("/users/me/"), (200, "me"))
    check("decoded param", get("/users/a%20%C5%BC%2Fb?q=1%2B1+x"), (200, "user a ż/b q=1+1 x"))
    check("catch-all", get("/files/a/b/c.txt"), (200, "file a/b/c.txt"))
    check("catch-all needs something", get("/files")[0], 404)
    check("dot segments", get("/files/a/%2e%2e/b")[0], 400)
    check("escaped slash in catch-all", get("/files/a%2F..%2Fb")[0], 404)
    check("double slash", get("//users/me")[0], 404)
    check("bad escape", get("/users/%zz")[0], 400)
    check("cut escape", get("/users/%4")[0], 400)
    check("nul", get("/users/%00")[0], 400)
    check("404", get("/nope"), (404, '{"error":"not found"}'))
    st, body, r = s.req("DELETE", "/users/me")
    check("405", (st, r.getheader("Allow")), (405, "GET, HEAD, OPTIONS"))
    st, body, r = s.req("OPTIONS", "/users/me")
    check("OPTIONS", (st, body, r.getheader("Allow")), (204, "", "GET, HEAD, OPTIONS"))
    st, body, r = s.req("HEAD", "/users/me")
    check("HEAD", (st, body, r.getheader("Content-Length")), (200, "", "2"))
    # Middleware
    st, body, r = s.req("GET", "/admin")
    check("middleware refuses", (st, body, r.headers.get_all("X-Order")), (401, '{"error":"who are you?"}', ["outer", "inner"]))
    check("middleware passes", get("/admin", headers={"AUTHORIZATION": "x"}), (200, "secret"))
    st, _, r = s.req("OPTIONS", "/admin", headers={"Authorization": "x"})
    check("halt", (st, r.getheader("Allow")), (204, None))
    # JSON
    full = {"name": 'a"\n\u017c', "small": 255, "int": -2147483648, "big": 2**63 - 1, "flag": True, "at": {"x": 0.1, "y": -2}}
    st, body, _ = s.req("POST", "/echo", json.dumps(full))
    want = dict(full, list=[1, -2, 3], words=['a"b', "ż"], points=[full["at"]], none=[], nan=None, single=0.1)
    check("json round trip", (st, json.loads(body)), (200, want))
    st, body, _ = s.req("POST", "/echo", '{"extra":[{}],"name":"n","small":null}')
    check("json defaults", (st, json.loads(body)["small"], json.loads(body)["at"]), (200, 7, {"x": 0, "y": 0}))
    for bad, why in [
        ("{}", "missing field 'name'"), ('{"name":1}', "expected a string"), ('{"name":"a"', "json:"), ("", "json:"),
        ('{"name":"a","small":256}', "256 is not between 0 and 255"), ('{"name":"a","big":1.5}', "json:"),
        ('{"name":"a","at":{}}', "missing field 'x'"), ('{"name":"a"} x', "json:"), ("[" * 100000, "json:"),
        ('{"name":null}', "json:"),
    ]:
        st, body, _ = s.req("POST", "/echo", bad)
        check("bad json " + bad[:30], (st, why in json.loads(body)["error"]), (400, True))
    check("json array", s.req("POST", "/sum", "[1, 2, 39]")[:2], (200, "42"))
    check("bad json array", s.req("POST", "/sum", "[1, true]")[0], 400)
    check("query_int", get("/crash?i=x")[0], 400)
    # Bodies and responses
    check("empty body", s.req("PUT", "/echo")[:2], (200, "0"))
    check("large body", s.req("PUT", "/echo", b"x" * 3000000)[:2], (200, "3000000"))
    st, body, r = s.req("GET", "/big?n=20000000")
    check("large response", (st, len(body)), (200, 20000000))
    check("header injection", (r.getheader("Set-Cookie"), r.getheader("X-Inject")), (None, "a  Set-Cookie: b"))


def test_wire(s):
    H = b"Host: x\r\n"
    code = lambda out: int(out.split()[1]) if out.startswith(b"HTTP/1.1 ") else out[:80]
    ok = b"GET /users/me HTTP/1.1\r\n" + H + b"Connection: close\r\n\r\n"
    check("plain", code(s.raw(ok)), 200)
    check("byte by byte", code(s.raw([ok[i:i + 1] for i in range(len(ok))], pause=0.001)), 200)
    if not s.tls:  # over TLS, an end without close_notify may be an attack
        check("half-closed client", code(s.raw(b"GET /users/me HTTP/1.1\r\n" + H + b"\r\n", shut=True)), 200)
    check("HTTP/1.0", code(s.raw(b"GET /users/me HTTP/1.0\r\n\r\n")), 200)
    pipe = b"GET /users/me HTTP/1.1\r\n" + H + b"\r\n"
    out = s.raw(pipe * 50 + b"PUT /echo HTTP/1.1\r\nContent-Length: 3\r\n" + H + b"\r\nabc" + ok)
    check("pipelining", (out.count(b"HTTP/1.1 200"), out.count(b"\r\n\r\nme"), out.count(b"\r\n\r\n3")), (52, 51, 1))
    out = s.raw([b"PUT /echo HTTP/1.1\r\nExpect: 100-continue\r\nConnection: close\r\nContent-Length: 5\r\n" + H + b"\r\n", b"he", b"llo"], pause=0.1)
    check("100-continue", (out.startswith(b"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200"), out.endswith(b"\r\n\r\n5")), (True, True))
    put = b"PUT /echo HTTP/1.1\r\n" + H
    for name, data, want in [
        ("no Host", b"GET / HTTP/1.1\r\n\r\n", 400),
        ("two Hosts", b"GET / HTTP/1.1\r\n" + H + H + b"\r\n", 400),
        ("chunked", put + b"Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 501),
        ("TE and CL", put + b"Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 501),
        ("two lengths", put + b"Content-Length: 1\r\nContent-Length: 1\r\n\r\na", 400),
        ("signed length", put + b"Content-Length: +1\r\n\r\na", 400),
        ("huge length", put + b"Content-Length: 99999999999999999999\r\n\r\n", 400),
        ("too large", put + b"Content-Length: 3000001\r\n\r\n" + b"x" * 500000, 413),
        ("space before colon", put + b"Content-Length : 1\r\n\r\na", 400),
        ("folded header", put + b"A: b\r\n c\r\n\r\n", 400),
        ("bare LF", put + b"A: b\nContent-Length: 1\r\n\r\n", 400),
        ("many headers", put + b"A: b\r\n" * 65 + b"\r\n", 431),
        ("long headers", put + b"A: " + b"b" * 20000, 431),
        ("deep path", b"GET " + b"/a" * 40 + b" HTTP/1.1\r\n" + H + b"\r\n", 414),
        ("no version", b"GET /\r\n\r\n", 400),
        ("not quite HTTP/2", b"PRI * HTTP/2.0\r\n\r\nSN\r\n\r\n", 505),
        ("absolute target", b"GET http://x/ HTTP/1.1\r\n" + H + b"\r\n", 400),
        ("binary", bytes(range(256)) + b"\r\n\r\n", 400),
        ("empty line", b"\r\n\r\n", 400),
    ]:
        check(name, code(s.raw(data)), want)


class WS:
    """A WebSocket client that can also break every rule."""
    KEY = base64.b64encode(b"0123456789abcdef").decode()

    def __init__(self, s, path, headers={}, first=b""):
        h = {"Host": f"127.0.0.1:{s.port}", "Upgrade": "websocket", "Connection": "keep-alive, Upgrade",
             "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": self.KEY}
        h.update(headers)
        self.s = s.connect()
        self.s.sendall((f"GET {path} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in h.items() if v is not None) + "\r\n").encode() + first)
        self.buf = b""
        while b"\r\n\r\n" not in self.buf:
            if not self.fill():
                break
        self.head, _, self.buf = self.buf.partition(b"\r\n\r\n")
        self.status = int(self.head.split()[1])

    def fill(self):
        try:
            d = self.s.recv(65536)
        except (ConnectionResetError, ssl.SSLError):  # dropped, not closed
            d = b""
        self.buf += d
        return bool(d)

    @staticmethod
    def frame(data, op=1, fin=True, mask=b"\x01\x80\xff\x37", rsv=0):
        if isinstance(data, str):
            data = data.encode()
        n, m = len(data), 128 if mask else 0
        size = bytes([m | n]) if n < 126 else bytes([m | 126]) + struct.pack(">H", n) if n < 65536 else bytes([m | 127]) + struct.pack(">Q", n)
        body = bytes(b ^ mask[i % 4] for i, b in enumerate(data)) if mask else data
        return bytes([fin << 7 | rsv << 4 | op]) + size + (mask or b"") + body

    def send(self, *a, **k):
        self.s.sendall(self.frame(*a, **k))

    def recv(self):
        """The next (opcode, payload), or None at the end of the connection."""
        def take(n):
            while len(self.buf) < n:
                if not self.fill():
                    return None
            out, self.buf = self.buf[:n], self.buf[n:]
            return out
        h = take(2)
        if h is None:
            return None
        assert h[0] & 0x70 == 0 and h[0] & 128 and h[1] < 128, h
        n = h[1]
        if n == 126:
            n = struct.unpack(">H", take(2))[0]
        elif n == 127:
            n = struct.unpack(">Q", take(8))[0]
        data = take(n)
        return None if data is None else (h[0] & 15, data)

    def text(self):
        r = self.recv()
        return r[1].decode() if r and r[0] == 1 else r

    def closed(self):
        """The code of the close frame that comes next, and that nothing follows it."""
        r = self.recv()
        if not r or r[0] != 8:
            return r or "no close frame"
        code = struct.unpack(">H", r[1][:2])[0] if r[1] else None
        return code if self.recv() is None else "more"

    def ask(self, *a, **k):
        self.send(*a, **k)
        return self.text()


def join(s, room, **k):
    w = WS(s, "/socket/" + room, **k)
    check("ws greeting", w.text(), "hello " + room)
    return w


def test_ws(s):
    w = WS(s, "/socket/r%C5%BC")
    accept = base64.b64encode(hashlib.sha1((WS.KEY + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
    check("ws handshake", (w.status, b"Sec-WebSocket-Accept: " + accept in w.head, b"Content-Length" in w.head), (101, True, False))
    check("ws open sends", w.text(), "hello rż")
    # Messages
    check("ws text", w.ask("zażółć"), "zażółć")
    check("ws empty", w.ask(""), "")
    for n in (125, 126, 65535, 65536, 2999990):
        w.send(bytes([n % 251]) * n, op=2)
        check(f"ws binary {n}", w.recv() == (2, bytes([n % 251]) * n), True)
    w.s.sendall(b"".join(WS.frame(str(i)) for i in range(500)))
    check("ws many at once", [w.text() for _ in range(500)], [str(i) for i in range(500)])
    for b in WS.frame("slow " + "x" * 130):
        w.s.sendall(bytes([b]))
        time.sleep(0.001)
    check("ws byte by byte", w.text(), "slow " + "x" * 130)
    w.send("frag", fin=False)
    w.send("ping me", op=9)
    check("ws ping inside a message", w.recv(), (10, b"ping me"))
    w.send("men\u017c".encode()[:4], op=0, fin=False)
    w.send("men\u017c".encode()[4:], op=0)
    check("ws fragments", w.text(), "fragmenż")
    w.send("x", op=10)
    check("ws json", w.ask('json {"a":1,"b":"q"}'), '{"a":2,"b":"q"}')
    check("ws fail() stays open", w.ask('json {"a":true}').startswith('{"error":"json:'), True)
    check("... really", w.ask("still here"), "still here")
    w.send(struct.pack(">H", 1000), op=8)
    check("ws close", w.closed(), 1000)
    # Sent along with the handshake
    w = join(s, "a", first=WS.frame("early"))
    check("ws early data", w.text(), "early")
    w.send("end")
    check("ws disconnect", (w.text(), w.closed()), ("last", 4001))
    w = WS(s, "/socket/a?brief=1")
    check("ws disconnect in open", (w.text(), w.closed()), ("hello a", 4000))
    # Protocol errors
    for name, data, want in [
        ("unmasked", WS.frame("x", mask=None), 1002), ("reserved bit", WS.frame("x", rsv=4), 1002),
        ("unknown opcode", WS.frame("x", op=3), 1002), ("unknown control", WS.frame("x", op=11), 1002),
        ("stray continuation", WS.frame("x", op=0), 1002), ("nested message", WS.frame("x", fin=False) + WS.frame("y"), 1002),
        ("fragmented ping", WS.frame("x", op=9, fin=False), 1002), ("long ping", WS.frame("x" * 126, op=9), 1002),
        ("bad UTF-8", WS.frame(b"\xc0\xaf"), 1007), ("cut UTF-8", WS.frame(b"\xc5"), 1007), ("surrogate", WS.frame(b"\xed\xa0\x80"), 1007),
        ("too large", WS.frame(b"")[:1] + b"\xff" + struct.pack(">Q", 3000001) + b"mask", 1009),
        ("absurd length", b"\x81\xff" + b"\xff" * 8 + b"mask", 1009),
        ("too large in parts", WS.frame(b"x" * 2000000, op=2, fin=False) + WS.frame(b"x" * 1000001, op=0), 1009),
        ("one-byte close", WS.frame("x", op=8), 1002), ("bad close code", WS.frame(b"\x03\xed", op=8), 1002),
        ("empty close", WS.frame("", op=8), None),
    ]:
        w = join(s, "e")
        w.s.sendall(data)
        got = w.recv()
        while got and got[0] == 1:  # another client's "gone from e"
            got = w.recv()
        w.buf = WS.frame(got[1], op=8, mask=None) + w.buf if got else w.buf
        check("ws " + name, w.closed(), want)
    check("ws U+FFFD is fine", join(s, "f").ask("\ufffd"), "\ufffd")
    # The handshake
    host = f"127.0.0.1:{s.port}"
    for name, path, headers, want in [
        ("refused", "/socket/a?refuse=1", {}, 403), ("bad key", "/socket/a", {"Sec-WebSocket-Key": "abc"}, 400),
        ("no key", "/socket/a", {"Sec-WebSocket-Key": None}, 400), ("old version", "/socket/a", {"Sec-WebSocket-Version": "8"}, 426),
        ("no Connection", "/socket/a", {"Connection": None}, 400), ("foreign origin", "/socket/a", {"Origin": "https://evil.example"}, 403),
        ("null origin", "/socket/a", {"Origin": "null"}, 403), ("own origin", "/socket/a", {"Origin": "https://" + host}, 101),
        ("middleware", "/admin/feed", {}, 401), ("past middleware", "/admin/feed", {"Authorization": "x"}, 101),
        ("not a WebSocket route", "/users/me", {}, 200),
    ]:
        check("ws " + name, WS(s, path, headers).status, want)
    st, _, r = s.req("GET", "/socket/a")
    check("ws plain GET", (st, r.getheader("Upgrade")), (426, "websocket"))
    st, _, r = s.req("POST", "/socket/a")
    check("ws 405", (st, r.getheader("Allow")), (405, "GET, OPTIONS"))


def test_publish(s):
    """Topics reach every subscriber, whichever worker has it."""
    room = [join(s, "p") for _ in range(24)]
    other = join(s, "q")
    room[0].send("pub hi")
    check("publish", [w.text() for w in room], ["hi"] * 24)
    s.req("POST", "/announce", "all")
    check("publish from HTTP", [w.text() for w in room + [other]], ["all"] * 25)
    s.req("POST", "/announce?to=half-open", "no")
    check("unsubscribe", room[1].ask("leave"), "left")
    room[2].s.close()  # without a goodbye
    check("close()", room[0].text(), "gone from p")
    check("not for those who left", room[1].ask("me"), "me")
    check("not for others", other.ask("me"), "me")
    for i in range(300):
        room[3].send(f"pub {i}")
    check("in order", [room[4].text() for _ in range(301)][1:], [str(i) for i in range(300)])
    t = time.time()
    for _ in range(50):
        other.ask("x")
    check("round trips are quick", time.time() - t < 1, True)
    # A subscriber that reads nothing is dropped rather than buffered for ever.
    deaf, live = join(s, "deaf"), join(s, "deaf")
    for _ in range(25):
        s.req("POST", "/announce?to=deaf", b"z" * 1000000)
        live.recv()
    n = 0
    while deaf.recv():
        n += 1
    check("deaf subscriber dropped", n < 25, True)
    for w in room[:2] + room[3:] + [other, live]:
        w.s.close()


def test_idle(s):
    """Idle and half-sent connections must not hold up anyone else."""
    socks = [s.connect() for _ in range(200)]
    for k in socks[::2]:
        k.sendall(b"PUT /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nabc")
    # A client that asks for a lot and reads nothing.
    slow = s.connect()
    slow.sendall(b"GET /big?n=20000000 HTTP/1.1\r\nHost: x\r\n\r\n")
    t = time.time()
    for _ in range(20):
        check("served beside idle clients", s.req("GET", "/users/me")[:2], (200, "me"))
    check("... and quickly", time.time() - t < 2, True)
    for k in socks + [slow]:
        k.close()


def test_together(s, workers):
    """Slow handlers don't stand in each other's way, nor in that of the rest."""
    def slow(ms, conns):
        t = time.time()
        for c in conns:
            c.sendall(b"GET /slow?ms=%d HTTP/1.1\r\nHost: x\r\n\r\n" % ms)
        return t
    ok = lambda c: c.recv(1000)[:15] == b"HTTP/1.1 200 OK"
    # All connections exist beforehand, so that no worker can pick its own.
    many = [s.connect() for _ in range(300)]
    t = slow(500, many[:workers])
    check("slow side by side", ([ok(c) for c in many[:workers]], time.time() - t < 0.9), ([True] * workers, True))
    for _ in range(3):
        t = slow(600, many[:workers - 1])
        time.sleep(0.05)
        slow(0, many[workers:])
        check("quick beside slow", ([ok(c) for c in many[workers:]], time.time() - t < 0.5), ([True] * (300 - workers), True))
        [ok(c) for c in many[:workers - 1]]
    t = slow(200, many[:workers * 5])
    check("more than there are workers", ([ok(c) for c in many[:workers * 5]], 0.9 < time.time() - t < 1.6), ([True] * workers * 5, True))
    # Requests of one connection stay in order
    many[0].sendall(b"GET /slow?ms=200 HTTP/1.1\r\nHost: x\r\n\r\nGET /sum?a=1 HTTP/1.1\r\nHost: x\r\n\r\n")
    check("pipelined after a slow one", b'slow' in many[0].recv(1000), True)
    # Clients that leave before their answer
    slow(100, many[:24])
    for c in many[:24:2]:
        c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        c.close()
    check("the others get theirs", all(ok(c) for c in many[1:24:2]), True)
    [c.close() for c in many]
    # WebSockets
    a, b = join(s, "nap"), join(s, "nap")
    t = time.time()
    a.send("nap")
    a.send("then")
    time.sleep(0.1)
    b.send("pub hey")
    check("ws beside a slow one", (b.text(), time.time() - t < 0.35), ("hey", True))
    check("ws: in order, what was published meanwhile too", [a.text() for _ in range(3)], ["rested", "hey", "then"])
    a.send("both x")
    check("ws: its own words first", ([a.text(), a.text()], b.text()), (["mine", "x"], "x"))
    a.send("nap")
    a.s.close()
    check("ws left in the middle", b.text(), "gone from nap")
    c = s.connect()
    slow_topic = b"GET /slow?ms=500&topic=nap HTTP/1.1\r\nHost: x\r\n\r\n"
    t = time.time()
    c.sendall(slow_topic)
    check("published at once", (b.text(), time.time() - t < 0.3), ("begun", True))
    check("... and answered", ok(c), True)
    b.s.close()


def test_many(s, n):
    """That many connections, all open and in use."""
    conns = [s.connect() for _ in range(n)]
    for round in range(3):
        for c in conns:
            c.sendall(b"POST /count HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n")
        good = sum(c.recv(1000)[:15] == b"HTTP/1.1 200 OK" for c in conns)
        check(f"{n} connections", good, n)
    [c.close() for c in conns]


def load(s, n, clients=16):
    def client(_):
        c, good = http.client.HTTPConnection("127.0.0.1", s.port, timeout=10), 0
        for _ in range(n):
            c.request("POST", "/count")
            good += c.getresponse().read().isdigit()
        return good
    with concurrent.futures.ThreadPoolExecutor(clients) as ex:
        return sum(ex.map(client, range(clients)))


def test_generator():
    cases = {
        "same namespace": ({"a.goose": "namespace x;\nfn get(a, b) {}\n", "b.goose": "namespace x;\nfn get(a, b) {}\n"}, "both declare namespace x"),
        "no namespace": ({"a.goose": "fn get(a, b) {}\n"}, "declare a namespace"),
        "no handler": ({"a.goose": "namespace x;\n// fn get(a, b)\n"}, "no 'fn get('"),
        "ambiguous": ({"_a.goose": "namespace x;\nfn get(a, b) {}\n", "_b.goose": "namespace y;\nfn get(a, b) {}\n"}, "answer the same paths"),
        "bad name": ({"a-b.goose": "namespace x;\nfn get(a, b) {}\n"}, "letters, digits"),
        "catch-all directory": ({"__p/a.goose": "namespace x;\nfn get(a, b) {}\n"}, "must be a file"),
        "repeated parameter": ({"_a/_a.goose": "namespace x;\nfn get(a, b) {}\n"}, "two parameters"),
        "empty": ({}, "no routes"),
    }
    for name, (files, want) in cases.items():
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(d + "/routes")
            for f, text in files.items():
                os.makedirs(os.path.dirname(f"{d}/routes/{f}"), exist_ok=True)
                open(f"{d}/routes/{f}", "w").write(text)
            r = subprocess.run([GOOSE, GEN, "--", d], capture_output=True, text=True)
            check("routegen: " + name, (r.returncode, want in r.stderr or r.stderr), (1, True))


def main():
    app = os.path.join(HERE, "app")
    subprocess.run([GOOSE, GEN, "--", app], check=True, stdout=subprocess.DEVNULL)
    tmp = tempfile.mkdtemp()
    exe = os.path.join(tmp, "app")
    if "EXE" in os.environ:
        exe = os.environ["EXE"]
    else:
        subprocess.run([GOOSE, "build", "-o", exe, *sys.argv[1:], os.path.join(app, "app.goose")], check=True, stdout=subprocess.DEVNULL)
    if resource:
        resource.setrlimit(resource.RLIMIT_NOFILE, (resource.getrlimit(resource.RLIMIT_NOFILE)[1],) * 2)
    test_generator()

    s = Server(exe, 0)
    test_http(s), test_wire(s), test_idle(s), test_ws(s), test_publish(s)
    check("load, one thread", load(s, 200), 3200)
    check("one thread keeps one state", s.req("POST", "/count")[:2], (200, "3201"))
    w = join(s, "z")
    s.p.send_signal(signal.SIGTERM)
    check("ws told of shutdown", w.closed(), 1001)
    check("clean stop", s.p.wait(10), 0)

    s = Server(exe, 4)
    test_http(s), test_wire(s), test_idle(s), test_ws(s), test_publish(s)
    check("load, workers", load(s, 200), 3200)
    test_together(s, 4), test_many(s, 6000)
    for i in range(20):
        check("crash is a 500", s.req("GET", "/crash?i=9")[:2], (500, '{"error":"internal server error"}'))
        check("... and the server lives", s.req("GET", "/crash?i=2")[:2], (200, "3"))
    # A crash closes that WebSocket only; the others keep their topics.
    ws = [join(s, "c") for _ in range(12)]
    ws[0].send("crash")
    check("ws crash", ws[0].closed(), 1011)
    check("ws the rest live on", [w.text() for w in ws[1:]], ["gone from c"] * 11)
    ws[1].send("pub on")
    check("ws ... with their topics", [w.text() for w in ws[1:]], ["on"] * 11)
    code, out = s.stop()
    check("clean stop, workers", (code, out.count("a handler crashed")), (0, 21))

    shutil.rmtree(tmp)
    print(f"{passed} passed, {failed} failed")
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
