#!/usr/bin/env python3
"""Tests of the database module and its drivers, against real servers:

    DB_URLS="postgres://... mysql://... mariadb://..." python3 tests/test_db.py

Each URL names an EMPTY database that the tests may fill and clear.
"""
import concurrent.futures, json, os, re, shutil, subprocess, sys, tempfile, time, urllib.parse

import test
from test import Server, check

APP = os.path.join(test.HERE, "db")


def tests(url, exe):
    kind = "pg" if url.startswith("postgres") else "mysql"
    name = url.split(":")[0]
    log = []

    def start(workers, url=url, migrations=os.path.join(APP, "migrations", kind)):
        s = Server(exe, workers, kind, url, migrations)
        def ask(method, path, body=None):
            st, data, _ = s.req(method, path, json.dumps(body) if body is not None else None)
            try:
                return st, json.loads(data)
            except ValueError:
                return st, data
        s.ask = ask
        return s

    def is_(what, got, want):
        check(f"{name}: {what}", got, want)

    # Several programs that start at once must not trip over each other.
    with concurrent.futures.ThreadPoolExecutor(3) as ex:
        s, s2, s3 = ex.map(lambda _: start(0), range(3))
    s2.stop(), s3.stop()
    ask = s.ask
    for t in ("items?name=", ):
        ask("DELETE", "/" + t)

    # Values of every kind, there and back.
    plain = dict(name="zażółć", n=-2147483648, tiny=-128, byte=255, big=2**63 - 1, unsigned=2**32 - 1, x=0.1, y=0.1, on=True,
                 text="x" * 300000 + "\n'\"\\;--?%🦢", maybe=0, note="", due="2026-12-31T23:59:59.25Z")
    st, got = ask("POST", "/items", plain)
    one = got["id"]
    is_("insert", (st, {k: got[k] for k in plain}), (201, plain))
    is_("created_at", bool(re.fullmatch(r"20\d\d-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z", got["created_at"])), True)
    is_("time is UTC", abs(time.mktime(time.strptime(got["created_at"][:19], "%Y-%m-%dT%H:%M:%S")) - time.mktime(time.gmtime())) < 5, True)
    is_("get", ask("GET", f"/items/{one}"), (200, got))
    st, two = ask("POST", "/items", {"name": "", "big": -2**63, "x": 1e300, "y": -0.0})
    is_("nulls", (two["maybe"], two["note"], two["due"], two["big"], two["x"]), (None, None, None, -2**63, 1e300))
    is_("given id", ask("POST", "/items?id=1000", {"name": "k"})[1]["id"], 1000)
    is_("taken id", ask("POST", "/items?id=1000", {"name": "k"}), (409, {"error": "already exists"}))
    is_("404", ask("GET", "/items/999999"), (404, {"error": "not found"}))
    # Update
    new = dict(plain, name="new", maybe=None, note=None, due=None, on=False, text="")
    is_("update", ask("PUT", f"/items/{one}", new), (200, True))
    is_("update again, unchanged", ask("PUT", f"/items/{one}", new), (200, True))
    is_("updated", ask("GET", f"/items/{one}")[1], dict(new, id=one, created_at=got["created_at"]))
    # Queries
    evil = "'; DROP TABLE items; --"
    for n, x in enumerate([evil, "a%", "ab", 'q"`\\']):
        ask("POST", "/items", {"name": x[:20], "n": n + 5, "big": n, "on": n % 2 == 1, "maybe": n if n > 1 else None})
    q = lambda **k: ask("GET", "/items?" + urllib.parse.urlencode(k))
    names = lambda r: [i["name"] for i in r[1]]
    is_("injection is only a name", names(q(q="name", v=evil[:20])), [evil[:20]])
    is_("like", names(q(q="name", op="like", v="a%")), ["a%", "ab"])
    is_("quotes", names(q(q="name", v='q"`\\')), ['q"`\\'])
    is_("less", names(q(q="name", op="<=", v="")), [""])
    is_("count", q(q="count"), (200, 7))
    is_("limit", [len(q(q="page", limit=3)[1]), len(q(q="page", limit=0)[1]), len(q(q="page", limit=5, offset=4)[1])], [3, 0, 3])
    is_("offset alone", len(q(q="offset")[1]), 6)
    is_("null", (q(q="null")[1], q(q="notnull")[1]), (1, 2))
    is_("conditions in SQL", q(q="sql", v="a%")[1], 2)
    ask("PUT", f"/items/{one}", dict(new, due="2026-06-01T12:00:00Z"))
    is_("a time without a fraction", ask("GET", f"/items/{one}")[1]["due"], "2026-06-01T12:00:00Z")
    is_("times compare", (q(q="due", v="2026-06-01T12:00:00Z")[1], q(q="due", v="2026-06-01T12:00:01Z")[1]), (0, 1))
    is_("exists", (q(q="exists", v="ab")[1], q(q="exists", v="abc")[1]), (True, False))
    is_("set", (ask("PATCH", "/items?name=ab")[1], q(q="maybe")[1]), (1, 1))
    is_("long search text", q(q="name", v="x" * 3500), (400, {"error": "query too long"}))
    hidden = (500, {"error": "database error"})
    is_("unknown column", q(q="column", v="id = 1 or 1"), hidden)
    is_("unknown operator", q(q="op", v="= 1 or n ="), hidden)
    is_("delete", (ask("DELETE", "/items?name=ab")[1], ask("DELETE", f"/items/{one}")[1], ask("DELETE", f"/items/{one}")[1]), (1, True, False))
    # Constraints
    for e in ("a@x", "b@x"):
        ask("DELETE", "/authors?email=" + e)
    is_("author", ask("POST", "/authors", {"email": "a@x"})[0], 200)
    is_("unique", ask("POST", "/authors", {"email": "a@x"}), (409, {"error": "already exists"}))
    is_("check", ask("POST", "/authors", {"email": "c@x", "age": -1}), (422, {"error": "the database refuses a value"}))
    is_("try_insert", (ask("POST", "/authors?try=1", {"email": "a@x"})[1], ask("POST", "/authors?try=1", {"email": "b@x"})[1]),
        ({"created": False, "email": "a@x"}, {"created": True, "email": "b@x"}))
    st, r = ask("POST", "/authors", {"email": "nul\0", "age": 1})
    is_("zero byte", st, 422 if kind == "pg" else 200)
    ask("DELETE", "/authors?email=nul%00") if kind != "pg" else None
    # SQL of one's own
    is_("join", ask("GET", "/authors?age=30")[1], [{"email": "a@x", "n": 0, "newest": None}, {"email": "b@x", "n": 0, "newest": None}])
    raw = lambda q, v="": ask("GET", f"/raw?q={q}&v={v}")
    is_("echo", raw("echo", "%F0%9F%A6%A2%27%3F"), (200, [{"v": "🦢'?"}]))
    for bad in ("count", "column", "null", "long", "syntax"):
        is_("raw " + bad, raw(bad), hidden)
    is_("many statements", ask("POST", "/raw"), (200, 19900))
    # Transactions
    base = ask("POST", "/tx?how=good")[1]
    is_("commit", base, "1 2")
    for how, want in [("fail", (418, {"error": "changed my mind"})), ("halt", (200, "halted")), ("return", (200, "left")), ("sql", hidden),
                      ("related", (409, {"error": "other data refers to this, or it refers to data that doesn't exist"})),
                      ("after", (418, {"error": "the inner one is undone as well"})), ("lost", (503, {"error": "the database is unavailable"}))]:
        is_("tx " + how, ask("POST", "/tx?how=" + how), want)
        is_("... is undone", ask("DELETE", f"/authors?email={how}@tx"), (200, 0))
    is_("tx survives try_insert", ask("POST", "/tx?how=try"), (200, "1 4"))
    is_("a referenced row", ask("DELETE", "/authors?email=good@tx")[0], 409)
    # A lost connection costs at most one request.
    a = raw("session")[1]
    is_("one connection", raw("session")[1], a)
    is_("clean stop", s.stop()[0], 0)

    s = start(4)
    ask = s.ask
    is_("migrations run once", ask("GET", "/authors")[0], 200)
    with concurrent.futures.ThreadPoolExecutor(16) as ex:
        seen = set(json.dumps(r[1]) for r in ex.map(lambda _: ask("GET", "/raw?q=session"), range(200)))
        t = time.time()
        list(ex.map(lambda _: ask("GET", "/raw?q=sleep"), range(8)))
    is_("a connection per worker", 2 <= len(seen) <= 4, True)
    is_("workers wait side by side", time.time() - t < 2.2, True)
    for _ in range(6):
        is_("tx crash", ask("POST", "/tx?how=crash")[0], 500)
    is_("... is undone", ask("DELETE", "/authors?email=crash@tx"), (200, 0))
    with concurrent.futures.ThreadPoolExecutor(8) as ex:
        r = list(ex.map(lambda i: ask("POST", "/items", {"name": f"w{i}"})[1]["id"], range(200)))
    is_("parallel inserts", len(set(r)), 200)
    s.stop()

    # No database, then
    bad = re.sub(r"@([^/]*)", "@127.0.0.1:1", url)
    with tempfile.TemporaryDirectory() as d:
        p = subprocess.run([exe, "1", "0", kind, bad, d], capture_output=True, text=True)
        is_("no server", (p.returncode != 0, "unavailable" in p.stderr + p.stdout, "refused" in p.stderr), (True, True, True))
        # A migration that fails
        open(d + "/900_bad.sql", "w").write("CREATE TABLE half (a integer);\nselec;\n")
        for _ in range(2 if kind == "pg" else 1):
            p = subprocess.run([exe, "1", "0", kind, url, d], capture_output=True, text=True)
            is_("bad migration", (p.returncode != 0, "900_bad.sql failed" in p.stderr, "selec" in p.stderr), (True, True, True))


def main():
    urls = os.environ.get("DB_URLS", "").split()
    if not urls:
        sys.exit(__doc__)
    subprocess.run([test.GOOSE, test.GEN, "--", APP], check=True, stdout=subprocess.DEVNULL)
    tmp = tempfile.mkdtemp()
    exe = os.environ.get("EXE") or os.path.join(tmp, "app")
    if "EXE" not in os.environ:
        subprocess.run([test.GOOSE, "build", "-o", exe, os.path.join(APP, "app.goose")], check=True, stdout=subprocess.DEVNULL)
    for url in urls:
        tests(url, exe)
    shutil.rmtree(tmp)
    print(f"{test.passed} passed, {test.failed} failed")
    sys.exit(test.failed > 0)


if __name__ == "__main__":
    main()
