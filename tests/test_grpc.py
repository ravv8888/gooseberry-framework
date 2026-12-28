#!/usr/bin/env python3
"""Tests of gRPC, with Google's own client. Needs `pip install grpcio grpcio-tools`:

    python3 tests/test_grpc.py [--debug]
"""
import concurrent.futures, faulthandler, os, random, shutil, socket, struct, subprocess, sys, tempfile, threading, time

import grpc

import test
from test import GEN, GOOSE, HERE, Server, check

APP = os.path.join(HERE, "grpc")
Code = grpc.StatusCode
SERVICE = "/gooseberry.test.v1.Test/"


def outcome(f, *args, **kw):
    """What a call gives: a value, or its status and message."""
    try:
        return f(*args, **kw)
    except grpc.RpcError as e:
        return e.code(), e.details()


def random_every(pb, other, rnd):
    m = pb.Every()
    small = lambda: rnd.choice([0, 1, -1, 5, rnd.getrandbits(20)])
    text = lambda: rnd.choice(["", "a", "zażółć 🦢", "x" * rnd.randrange(300), "\0\n"])
    blob = lambda: rnd.randbytes(rnd.choice([0, 1, 200]))
    signed = lambda bits: rnd.choice([small(), -(1 << bits - 1), (1 << bits - 1) - 1])
    unsigned = lambda bits: rnd.choice([0, 1, 127, 128, (1 << bits) - 1])
    real = lambda: rnd.choice([0.0, -0.0, 1.5, -1e10, float("inf"), 2.0**-140])
    make = {
        "i32": lambda: signed(32), "b": lambda: signed(64), "c": lambda: unsigned(32), "d": lambda: unsigned(64), "e": lambda: signed(32),
        "f": lambda: signed(64), "g": lambda: unsigned(32), "h": lambda: unsigned(64), "i": lambda: signed(32), "j": lambda: signed(64),
        "k": lambda: rnd.random() < 0.5, "l": real, "m": real, "type": text, "o": blob, "maybe": lambda: signed(32), "note": text,
        "flag": lambda: rnd.random() < 0.5, "p1": text, "p2": lambda: signed(32), "shape": lambda: rnd.choice([0, 1, -7, 99]),
        "kind": lambda: rnd.choice([0, 5]), "far": lambda: unsigned(32),
    }
    for name, f in make.items():
        if rnd.random() < 0.6:
            setattr(m, name, f())
    for name, f in {"ri": make["i32"], "rs": make["b"], "rt": text, "rb": blob, "rk": make["k"], "rf": real, "rd": real, "rg": make["c"],
                    "rj": make["b"], "shapes": make["shape"]}.items():
        getattr(m, name).extend(f() for _ in range(rnd.choice([0, 1, 7])))
    def inner(i):
        i.s = text()
        for _ in range(rnd.randrange(3)):
            i.deep.add(x=small(), place=other.Place(name=text(), at=[real()], kind=5) if rnd.random() < 0.5 else None)
    for name in ("one", "place", "when", "took", "boxed", "p3"):
        if rnd.random() < 0.3:
            getattr(m, name).SetInParent()
    if rnd.random() < 0.5:
        inner(m.one)
        m.boxed.value = small()
        m.when.FromSeconds(small())
    for _ in range(rnd.randrange(3)):
        inner(m.many.add())
        m.counts[text()] = small()
        inner(m.by_id[signed(64)])
    return m


def raw_call(ch, method, data):
    f = ch.unary_unary(SERVICE + method, request_serializer=lambda x: x, response_deserializer=lambda x: x)
    return outcome(f, data, timeout=10)


def test_calls(s, ch, pb, other, stub):
    from google.protobuf import empty_pb2, timestamp_pb2
    T = pb.Text
    # Messages
    rnd = random.Random(7)
    for i in range(150):
        m = random_every(pb, other, rnd)
        got = outcome(stub.Echo, m)
        if got != m:
            check(f"echo {i}", str(got), str(m))
            break
    else:
        check("echo of 150 random messages", True, True)
    check("a message in parts is merged", pb.Every.FromString(raw_call(ch, "Echo", bytes.fromhex("f201030a0178f2010412020807"))),
          pb.Every(one=pb.Every.Inner(s="x", deep=[pb.Every.Inner2(x=7)])))
    check("unknown fields are skipped", raw_call(ch, "Echo", b"\xc0\x3e\x05\xc2\x3e\x02ab\xc5\x3e1234\xc1\x3e12345678\x08\x07"), b"\x08\x07")
    check("packed or not", raw_call(ch, "Echo", bytes.fromhex("a00101a201020203da0104010000 00dd0102000000".replace(" ", ""))),
          bytes.fromhex("a20103010203da01080100000002000000"))
    check("the last value counts", raw_call(ch, "Echo", b"\x08\x07\x08\x09"), b"\x08\x09")
    check("nothing", raw_call(ch, "Echo", b""), b"")
    for what, data in (("key", b"\xff"), ("field 0", b"\x00\x01"), ("length", b"\x72\x05ab"), ("huge length", b"\x72" + b"\xff" * 9 + b"\x01"), ("group", b"\x0b\x0c"),
                       ("endless number", b"\x08" + b"\xff" * 11), ("double", b"\x69123"), ("float", b"\x65123"), ("UTF-8", b"\x72\x01\xff"),
                       ("packed", b"\xa2\x01\x01\xff"), ("inside", b"\xf2\x01\x02\x0a\x05")):
        r = raw_call(ch, "Echo", data)
        check(f"malformed: {what}", (r[0], r[1][:19]), (Code.INTERNAL, "malformed message: "))
    # Size
    r = stub.Big(T(text="x" * 2900000, n=20000000), timeout=30)
    check("large messages", (len(r.text), r.text[-1], r.n), (20000000, chr(97 + 19999999 % 26), 2900000))
    check("too large", outcome(stub.Big, T(text="x" * 3000001)), (Code.RESOURCE_EXHAUSTED, "message too large"))
    # Errors
    for http, code in ((400, Code.INVALID_ARGUMENT), (401, Code.UNAUTHENTICATED), (403, Code.PERMISSION_DENIED), (404, Code.NOT_FOUND), (409, Code.ALREADY_EXISTS),
                       (422, Code.INVALID_ARGUMENT), (429, Code.RESOURCE_EXHAUSTED), (500, Code.INTERNAL), (501, Code.UNIMPLEMENTED), (503, Code.UNAVAILABLE), (418, Code.INTERNAL)):
        check(f"fail({http})", outcome(stub.Fail, T(text="http", n=http)), (code, "zażółć 100%\n"))
    check("fail_rpc", outcome(stub.Fail, T(text="", n=9)), (Code.FAILED_PRECONDITION, ""))
    try:
        stub.Fail(T(text="trailer", n=5))
    except grpc.RpcError as e:
        check("trailers of an error", dict(e.trailing_metadata()), {"x-why": "because"})
    check("unknown method", raw_call(ch, "Nope", b""), (Code.UNIMPLEMENTED, "unknown method /gooseberry.test.v1.Test/Nope"))
    f = ch.unary_unary(SERVICE + "Echo", pb.Every.SerializeToString, pb.Every.FromString)
    check("compressed", outcome(f, pb.Every(rt=["x" * 1000]), compression=grpc.Compression.Gzip)[0], Code.UNIMPLEMENTED)
    # Metadata and middleware
    r, call = stub.GetHTTPMeta.with_call(empty_pb2.Empty(), metadata=[("x-me", "Ala ma kota")])
    check("metadata", (r.text, dict(call.initial_metadata())["x-head"], [v for k, v in call.trailing_metadata() if k == "x-tail"]), ("Ala ma kota", "one", ["two", "three"]))
    check("middleware", outcome(stub.Echo, pb.Every(), metadata=[("x-deny", "1")]), (Code.UNAUTHENTICATED, "who are you?"))
    check("middleware of a stream", outcome(lambda: list(stub.Chat(iter([T(text="a")]), metadata=[("x-deny", "1")]))), (Code.UNAUTHENTICATED, "who are you?"))
    # Time
    for sec, nanos, text in ((1, 0, "1970-01-01T00:00:01Z"), (-1, 500000000, "1969-12-31T23:59:59.5Z"), (0, 1, "1970-01-01T00:00:00.000000001Z"), (253402300799, 999999999, "9999-12-31T23:59:59.999999999Z"),
                             (-62135596800, 0, "0001-01-01T00:00:00Z"), (0, 0, None)):
        t = timestamp_pb2.Timestamp(seconds=sec, nanos=nanos)
        r, call = stub.Time.with_call(t)
        check(f"time {text}", (r, dict(call.initial_metadata()).get("x-time") or None), (t, text))
    check("time out of range", outcome(stub.Time, timestamp_pb2.Timestamp(seconds=1 << 60))[0], Code.INVALID_ARGUMENT)
    # Streams from the server
    check("stream", [m.text for m in stub.Count(T(text="n", n=1000))], [f"n{i}" for i in range(1000)])
    check("empty stream", list(stub.Count(T(n=0))), [])
    got = []
    check("a stream that fails", (outcome(lambda: got.extend(stub.Count(T(text="fail", n=9)))), len(got)), ((Code.NOT_FOUND, "enough"), 0) if not got else ((Code.NOT_FOUND, "enough"), 5))
    # ... from the client
    check("client stream", stub.Sum(T(n=i) for i in range(500)), T(text="sum", n=124750))
    check("empty client stream", stub.Sum(iter([])), T(text="sum", n=0))
    def forever():
        yield T(n=1)
        yield T(n=-1)
        time.sleep(3)
    t = time.time()
    check("client stream that fails", (outcome(stub.Sum, forever()), time.time() - t < 2), ((Code.INVALID_ARGUMENT, "negative"), True))
    # ... both ways
    check("chat", [m.text for m in stub.Chat(T(text=x) for x in ["a", "twice", "b"])], ["a", "twice", "twice", "b"])
    check("chat ended by the server", [m.text for m in stub.Chat(T(text=x) for x in ["a", "bye", "b"])], ["a"])
    ask = threading.Semaphore(0)
    def turns():
        for i in range(20):
            yield T(n=i)
            ask.acquire()
    got = []
    for m in stub.Chat(turns()):
        got.append(m.n)
        ask.release()
    check("chat in turns", got, list(range(20)))
    # Deadlines and leaving
    t = time.time()
    check("deadline", (outcome(lambda: list(stub.Watch(T(text="void"), timeout=0.5)))[0], 0.4 < time.time() - t < 3), (Code.DEADLINE_EXCEEDED, True))
    c = stub.Watch(T(text="news"))
    next(c)
    c.cancel()
    check("still fine", outcome(stub.Sum, iter([T(n=3)])).n, 3)


def test_topics(s, connect, pb, publish):
    T = pb.Text
    chans = [connect() for _ in range(6)]
    calls = [stub.Watch(T(text="news"), timeout=20) for _, stub in chans for _ in range(3)]
    check("watchers", [next(c).text for c in calls], ["ready"] * 18)
    for i in range(5):
        publish(f"news {i}")
    check("published to all", [[next(c).text for _ in range(5)] for c in calls], [[f"news {i}" for i in range(5)]] * 18)
    [c.cancel() for c in calls]
    # A room of calls that publish to each other
    def member(name, stub):
        go = threading.Event()
        def says():
            yield T(text=name)
            go.wait(10)
            yield T(text="hi", n=1)
            time.sleep(1)
        return stub.Room(says(), timeout=20), go
    members = [member(f"m{i}", stub) for i, (_, stub) in enumerate(chans)]
    check("joined", [next(c).text for c, _ in members], ["joined"] * 6)
    [go.set() for _, go in members]
    heard = [[m.text for m in c] for c, _ in members]
    check("room", [(sorted(h[:-1]), h[-1]) for h in heard], [([f"m{i}: hi" for i in range(6)], "left")] * 6)
    [ch.close() for ch, _ in chans]


def frame(kind, flags, stream, data=b""):
    return struct.pack(">I", len(data))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + data


def test_wire(s):
    """What Google's client never sends. Over plain TCP."""
    import hpack
    def talk(chunks, extra=(), path=SERVICE + "Echo", until=b""):
        enc, dec = hpack.Encoder(), hpack.Decoder()
        sock = s.connect()
        head = [(":method", "POST"), (":scheme", "http"), (":path", path), (":authority", "x"), ("content-type", "application/grpc"), ("te", "trailers"), *extra]
        sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0) + frame(1, 4 if chunks else 5, 1, enc.encode(head)))
        for i, c in enumerate(chunks):
            sock.sendall(frame(0, i == len(chunks) - 1, 1, c))
            time.sleep(0.01)
        buf, body, fields = b"", b"", {}
        while True:
            while len(buf) < 9 or len(buf) < 9 + int.from_bytes(buf[:3], "big"):
                more = sock.recv(65536)
                if not more:
                    return "closed", fields, body
                buf += more
            n, kind, flags = int.from_bytes(buf[:3], "big"), buf[3], buf[4]
            data, buf = buf[9:9 + n], buf[9 + n:]
            if kind == 0:
                body += data
            if kind == 1:
                fields.update(dec.decode(data))
            if kind == 3:
                return "reset", fields, body
            if kind in (0, 1) and flags & 1:
                sock.close()
                return fields.get("grpc-status"), fields, body
    msg = b"\0\0\0\0\2\x08\x07"
    r = talk([msg])
    check("wire: plain", (r[0], r[1][":status"], r[1]["content-type"], r[2]), ("0", "200", "application/grpc", msg))
    check("wire: byte by byte", talk([msg[i:i + 1] for i in range(len(msg))])[::2], ("0", msg))
    check("wire: end on its own", talk([msg, b""])[::2], ("0", msg))
    check("wire: no message", talk([])[0], "13")
    check("wire: no message, but a body", talk([b""])[0], "13")
    check("wire: cut off", talk([msg[:-1]])[0], "13")
    check("wire: two messages for one", talk([msg + msg])[0], "13")
    check("wire: size over the limit", talk([b"\0\xff\xff\xff\xff"])[0], "8")
    check("wire: +proto", talk([msg], path=SERVICE + "Echo")[0], "0")
    check("wire: many in one frame", talk([msg * 0 + b"\0\0\0\0\2\x10\x05" * 300], path=SERVICE + "Sum")[2][-3:], b"\x10\xdc\x0b")
    r = talk([msg], [("grpc-timeout", "0m")])
    check("wire: no time at all", r[0] in ("0", "4"), True)
    for bad in ("x", "", "99999999999H", "-1S", "5"):
        check(f"wire: grpc-timeout {bad!r}", talk([msg], [("grpc-timeout", bad)])[0] in ("0", "3", "4", "13"), True)
    # Noise
    rnd = random.Random(3)
    for i in range(300):
        data = bytearray(rnd.choice([msg * 3, rnd.randbytes(40), b"\0\0\0\0\x28" + rnd.randbytes(40)]))
        for _ in range(rnd.randrange(3)):
            data[rnd.randrange(len(data))] = rnd.randrange(256)
        r = talk([bytes(data)], path=SERVICE + rnd.choice(["Echo", "Sum", "Chat", "Count", "Room"]) if data[4] < 60 and b"\x10" not in data[5:] else SERVICE + "Echo")
        if r[0] in ("closed", "reset"):
            check(f"wire: noise {i}", r[0], "a status")
            break
    else:
        check("wire: 300 kinds of noise", True, True)


def test_generator():
    """What protogen.goose refuses, and how."""
    def gen(proto, handler="namespace h;\n", files={}):
        d = tempfile.mkdtemp()
        os.mkdir(d + "/grpc")
        for name, text in {"a.proto": proto, "a.goose": handler, **files}.items():
            if text is not None:
                open(f"{d}/grpc/{name}", "w").write(text)
        r = subprocess.run([GOOSE, GEN, "--", d], capture_output=True, text=True)
        shutil.rmtree(d)
        return (r.returncode, (r.stderr or r.stdout).strip().split(": ", 1)[-1])
    P = 'syntax = "proto3";\n'
    S = P + "message M {}\nservice S { rpc GetIt(M) returns (M); }"
    for what, proto, want in (
        ("proto2", 'syntax = "proto2";', 'grpc/a.proto:1: only syntax = "proto3" is supported'),
        ("no syntax", "message M {}", 'grpc/a.proto:1: the file must begin with syntax = "proto3";'),
        ("unknown type", P + "message M { Foo x = 1; }", "grpc/a.proto: unknown type Foo"),
        ("recursion", P + "message A { B b = 1; }\nmessage B { repeated A a = 1; }", "grpc/a.proto: message A contains itself, which is not supported"),
        ("syntax", P + "message M {\n int32 x 1;\n}", "grpc/a.proto:3: expected '=', found '1'"),
        ("end", P + "message M { int32 x = 1;", "grpc/a.proto:2: expected a name, found ''"),
        ("comment", P + "/* x", "grpc/a.proto:2: a comment has no end"),
        ("number twice", P + "message M { int32 x = 1; int32 y = 1; }", "grpc/a.proto:2: field y repeats a name or number"),
        ("number 0", P + "message M { int32 x = 0; }", "grpc/a.proto:2: bad field number"),
        ("type twice", P + "message M {} enum M { A = 0; }", "grpc/a.proto: M is defined twice"),
        ("group", P + "message M { group G = 1 {} }", "grpc/a.proto:2: 'group' is not supported"),
        ("missing function", S, "grpc/a.goose: GetIt needs 'fn get_it(call: gooseberry::Call&, m: a_pb::M&) -> a_pb::M' at the start of a line"),
    ):
        check(f"generator: {what}", gen(proto), (1, want))
    check("generator: missing file", gen(S, None), (1, "grpc/a.goose is missing: it implements the services of grpc/a.proto"))
    check("generator: no namespace", gen(S, "fn get_it(")[1][:33], "grpc/a.goose: declare a namespace")
    check("generator: two files", gen(P + "message M { x.N n = 1; }", None, {"b.proto": P + "package x; message N {}"})[0], 0)
    check("generator: a name twice", gen(P + "message M {}", None, {"b.proto": P + "message M {}"})[1], "grpc/b.proto: M is defined twice")


def test_crash(s, pb, stub):
    T = pb.Text
    c = stub.Watch(T(text="news"), timeout=20)
    next(c)
    check("crash", outcome(stub.Fail, T(text="crash", n=99)), (Code.INTERNAL, "internal error"))
    check("alive after a crash", outcome(stub.Sum, iter([T(n=3)])), T(text="sum", n=3))
    s.publish("after")
    check("other calls survive it", next(c).text, "after")
    c.cancel()


def test_together(s, pb, stub, workers, secure):
    """Slow calls and requests of one connection, side by side."""
    T = pb.Text
    nap = lambda ms: [m.text for m in stub.Chat(iter([T(text="nap", n=ms)]))]
    t = time.time()
    with concurrent.futures.ThreadPoolExecutor(workers) as ex:
        check("slow calls side by side", (list(ex.map(nap, [500] * workers)), time.time() - t < 0.9), ([["nap"]] * workers, True))
    for i in range(20):
        outcome(lambda: list(stub.Chat(iter([T(text="nap", n=100)]), timeout=0.05)))
        c = stub.Chat(iter([T(text="nap", n=50)]))
        time.sleep(0.02)
        c.cancel()
    check("calls left in the middle", nap(1), ["nap"])
    curl = ["curl", "-s", "-Z", "--noproxy", "*", "-k", "--http2" if secure else "--http2-prior-knowledge", "-w", "%{http_version} "]
    url = f"http{'s' * secure}://127.0.0.1:{s.port}/slow?ms="
    # The first one makes the connection that the others then share.
    t = time.time()
    out = subprocess.run([*curl, *[url + "500"] * (workers * 2)], capture_output=True, text=True).stdout
    check("HTTP/2 requests side by side", (out, time.time() - t < 1.8), ("slow2 " * workers * 2, True))
    for i in range(10):
        subprocess.run([*curl, "--max-time", "0.05", *[url + "100"] * 6], capture_output=True)
    check("requests left in the middle", nap(1), ["nap"])


def load(chans, pb):
    def one(i):
        stub = chans[i % len(chans)][1]
        a, b = outcome(stub.Big, pb.Text(text="x" * (i % 50), n=i), timeout=20), outcome(stub.Sum, (pb.Text(n=k) for k in range(4)), timeout=20)
        return a.n == i % 50 and b.n == 6
    with concurrent.futures.ThreadPoolExecutor(16) as ex:
        return sum(ex.map(one, range(1500)))


def test_stop(s, pb, stub):
    c = stub.Watch(pb.Text(text="news"))
    next(c)
    s.p.terminate()
    r = outcome(lambda: list(c))
    check("stop: told", r, (Code.UNAVAILABLE, "the server is stopping"))
    check("stop: exit code", s.p.wait(8), 0)


def main():
    faulthandler.dump_traceback_later(300, exit=True)
    tmp = tempfile.mkdtemp()
    sys.path.insert(0, tmp)
    subprocess.run([sys.executable, "-m", "grpc_tools.protoc", "-I" + APP + "/grpc", "--python_out=" + tmp, "--grpc_python_out=" + tmp, "all.proto", "other.proto"], check=True)
    import all_pb2 as pb, all_pb2_grpc, other_pb2 as other
    if "EXE" not in os.environ:
        test_generator()
    subprocess.run([GOOSE, GEN, "--", APP], check=True, stdout=subprocess.DEVNULL)
    flags = [a for a in sys.argv[1:] if a.startswith("-")]
    def build(name):
        exe = os.path.join(tmp, name)
        subprocess.run([GOOSE, "build", "-o", exe, *flags, os.path.join(APP, name + ".goose")], check=True, stdout=subprocess.DEVNULL)
        return exe
    cert, key = os.path.join(tmp, "c.pem"), os.path.join(tmp, "c.key")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-keyout", key, "-out", cert, "-days", "2",
                    "-subj", "/CN=gooseberry test", "-addext", "subjectAltName=IP:127.0.0.1"], check=True, stderr=subprocess.DEVNULL)
    plain = os.environ.get("EXE") or build("app")
    tls = os.environ.get("EXE_TLS") or build("app_tls")
    options = [("grpc.max_receive_message_length", -1), ("grpc.use_local_subchannel_pool", 1), ("grpc.enable_http_proxy", 0)]
    for exe, workers, secure in ((plain, 0, False), (plain, 3, False), (tls, 2, True)):
        s = Server(exe, workers, *([cert, key] if secure else []))
        def connect():
            where = f"127.0.0.1:{s.port}"
            ch = grpc.secure_channel(where, grpc.ssl_channel_credentials(open(cert, "rb").read()), options) if secure else grpc.insecure_channel(where, options)
            return ch, all_pb2_grpc.TestStub(ch)
        ch, stub = connect()
        def publish(text):
            curl = ["curl", "-sf", "--noproxy", "*", "-k", "-d", text, f"http{'s' * secure}://127.0.0.1:{s.port}/publish"]
            subprocess.run(curl, check=True)
        s.publish = publish
        test_calls(s, ch, pb, other, stub)
        test_topics(s, connect, pb, publish)
        if not secure:
            test_wire(s)
            check("HTTP/1.1 beside it", s.req("GET", "/publish")[:2], (200, "HTTP/1.1"))
            out = subprocess.run(["curl", "-s", "--noproxy", "*", "--http2-prior-knowledge", f"http://127.0.0.1:{s.port}/publish"], capture_output=True, text=True).stdout
            check("HTTP/2 without TLS", out, "HTTP/2")
        if workers:
            test_crash(s, pb, stub)
            test_together(s, pb, stub, workers, secure)
        t = time.time()
        check("load", load([connect() for _ in range(4)], pb), 1500)
        print(f"load: {3000 / (time.time() - t):.0f} calls/s, mostly the client's doing")
        test_stop(s, pb, stub)
    shutil.rmtree(tmp)
    print(f"{test.passed} passed, {test.failed} failed")
    sys.exit(test.failed > 0)


if __name__ == "__main__":
    main()
