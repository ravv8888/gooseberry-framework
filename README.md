<img width="600" height="216" alt="gooseberry-logo-panel" src="https://github.com/user-attachments/assets/cef00f65-b346-4bbe-87ee-8c7da0f5282f" />

## Gooseberry
> [!WARNING]
> ⛔ 🚨 The project is experimental. It is still under development.  🚨 ⛔


A minimal REST, WebSocket and gRPC framework (HTTP/1.1, HTTP/2, HTTP/3) with a simple ORM (PostgreSQL, MySQL, MariaDB) for the [Goose](https://github.com/aardappel/goose) language:
a file in `routes/` is a path, a function in the file is an HTTP method.

```goose
// routes/notes/_id.goose  ->  /notes/:id
namespace note;

import gooseberry;
import store;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = store::index(req.param_int("id"));        // not a number: 400
    if i < 0 { gooseberry::fail(404, "no such note"); }     // ends the request from any depth
    res.json(store::notes[i]);                        // struct -> JSON, no annotations
}
```

## Getting started

You need Goose 2026.6 or newer (`goose` in your PATH) and a C compiler. On Windows, GCC from
[w64devkit](https://github.com/skeeto/w64devkit/releases) has been tested: unpack it and add its `bin` to your PATH.
Goose also finds Visual Studio with C++; `goose toolchain` shows what it will use.

```bash
goose gooseberry/routegen.goose -- example     # routes/ -> routes.goose
goose example/app.goose                  # run without a build step
curl -d '{"title":"buy bread"}' localhost:8080/notes
curl localhost:8080/notes
```

WebSocket chat: open `http://localhost:8080/chat?name=Alice` in two windows.

To deploy: `goose build example/app.goose && PORT=80 HOST=0.0.0.0 example/app`.

Goose compiles the whole program at once and doesn't load code dynamically, so a
small generator discovers the routes. Run it after you add, remove or move a file,
and after you add a method or a `message`, `open` or `close` function. Changing only the body of a handler doesn't require it.

## Routes

| File | Path |
|---|---|
| `routes/index.goose` | `/` |
| `routes/notes/index.goose` | `/notes` |
| `routes/notes/_id.goose` | `/notes/:id` |
| `routes/users/_user/posts.goose` | `/users/:user/posts` |
| `routes/files/__path.goose` | `/files/*path` (the whole rest of the path) |
| `routes/middleware.goose` | `fn before(req, res)` before every route in this directory and below |

- Every file declares its own unique `namespace` and the functions `get`, `post`,
  `put`, `patch` and `delete`, each at the start of a line.
- A fixed segment wins over a parameter, and a parameter over `__rest`.
- `HEAD`, `OPTIONS`, 404, and 405 with an `Allow` header work on their own.
- Names must be Goose identifiers (imports accept nothing else), hence `_id`
  instead of `[id]`, and no hyphens in paths.

## API

| Request | |
|---|---|
| `req.param("id")`, `req.param_int("id")` | path parameter |
| `req.query("q", "default")`, `req.query_int("limit", 20)` | query parameter |
| `req.header("authorization")` | header, `""` if absent |
| `req.body_json<T>()` | the body as a struct `T` |
| `req.method`, `req.path`, `req.body` | raw data |

| Response | |
|---|---|
| `res.json(value)`, `res.json(value, 201)` | JSON |
| `res.text("...")`, `res.no_content()` | text, 204 |
| `res.header("Location", "/notes/1")` | an additional header |
| `gooseberry::fail(422, "...")` | end with `{"error": "..."}` |
| `gooseberry::halt()` | end with what is already in `res` |

`body_json<T>` reads numbers, `bool`, `const u8[:]` and nested structs. A field
without a default value is required. Invalid data gives a 400 with a description. Read
arrays with `json::reader(req.body)` from the standard library; there is an example in
`tests/app/routes/sum.goose`. Text from a request lives only as long as the request: copy
what you keep, and check its length before you store it in a `u8[..N]`.

## WebSockets

A file with a `message` function is also a WebSocket at its path. `open` and `close`
are optional, and a `get` in the same file still serves ordinary requests.

```goose
// routes/rooms/_room.goose  ->  ws://localhost:8080/rooms/:room
namespace room;

import gooseberry;

fn open(req: gooseberry::Req&, ws: gooseberry::Ws&) {
    if req.query("name") == "" { gooseberry::fail(401, "who are you?"); }  // refused before connecting
    ws.set_data(req.param("room"));
    ws.subscribe(req.param("room"));
}

fn message(ws: gooseberry::Ws&, msg: const u8[:]) { gooseberry::publish(ws.data(), msg); }

fn close(ws: gooseberry::Ws&) { gooseberry::publish(ws.data(), "someone left"); }
```

| | |
|---|---|
| `ws.send("...")`, `ws.send_binary(bytes)`, `ws.json(value)` | send to this client |
| `ws.binary` | whether the received message is binary |
| `ws.subscribe("topic")`, `ws.unsubscribe("topic")` | subscribe or unsubscribe the client |
| `gooseberry::publish("topic", "...")`, `gooseberry::publish_json("topic", value)` | send to the subscribers, also from an HTTP handler |
| `gooseberry::parse_json<T>(msg, buf)` | the message as a struct, like `body_json` |
| `ws.set_data("...")`, `ws.data()` | a text of your own, kept with the connection |
| `ws.disconnect(1000, "reason")` | close the connection |

- `ws` is only valid during the call. To write to a client later or from
  elsewhere, subscribe it to a topic, such as `"user:7"`, and publish there.
- `publish` reaches the clients of all threads of one process. Several processes
  or machines need an external broker.
- Middleware runs before `open`, so authentication is shared with REST.
- `gooseberry::fail` in `message` sends `{"error": "..."}` and doesn't close the connection.
- A browser lets any page open a WebSocket to your server, cookies included.
  That is why foreign origins get a 403. Add other domains in
  `Config.origins`, such as `"https://app.example"`; `"*"` lets everyone in.
- A ping is sent after every 25 s of silence. A client that doesn't respond for 60 s, or has more than 8 MB
  of undelivered publications, is disconnected.

Behind nginx, the headers have to be passed on (Caddy does this by itself):

```nginx
proxy_http_version 1.1;
proxy_set_header Host $http_host;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
```

## gRPC

A `.proto` file in `grpc/` describes the services, and a `.goose` file of the same
name implements them: one function per method, so `GetNote` is `fn get_note`.

```proto
// grpc/notes.proto
syntax = "proto3";
package notes.v1;

service Notes {
  rpc Get(GetNote) returns (Note);
  rpc Watch(ListNotes) returns (stream Note);
}
message GetNote { int64 id = 1; }
...
```

```goose
// grpc/notes.goose
namespace notes;

import gooseberry;
import grpc.notes_pb;      // the message structs, from the generator

fn get(call: gooseberry::Call&, m: notes_pb::GetNote&) -> notes_pb::Note {
    if m.id != 1 { gooseberry::fail(404, "no such note"); }       // NOT_FOUND
    return notes_pb::Note { id: 1, title: "buy bread", .. };
}
fn watch(call: gooseberry::Call&, m: notes_pb::ListNotes&) { gooseberry::subscribe(call, "notes"); }
```

```bash
goose gooseberry/routegen.goose -- example_grpc     # after every change to a .proto; no `protoc` needed
goose example_grpc/app.goose
grpcurl -plaintext -proto example_grpc/grpc/notes.proto \
    -d '{"title":"buy bread"}' localhost:8080 notes.v1.Notes/Create
```

It works on the same port as REST: on localhost without TLS and without OpenSSL, and
over TLS with `gooseberry_tls`. The client can be any gRPC library with the same `.proto` file.

| Method | Functions |
|---|---|
| `rpc F(A) returns (B)` | `fn f(call, m) -> B` |
| `rpc F(A) returns (stream B)` | `fn f(call, m)`, which sends with `gooseberry::send(call, b)` |
| `rpc F(stream A) returns (B)` | `fn f(call, m)` for each message, and `fn f_end(call) -> B` |
| `rpc F(stream A) returns (stream B)` | `fn f(call, m)` for each message; optionally `fn f_end(call)`, for when the client is done |

The example shows the full types, and if a function is missing, the generator prints its signature.

| | |
|---|---|
| `gooseberry::send(call, m)` | send a message; `m` must be a variable |
| `gooseberry::finish(call)` | end the call successfully |
| `gooseberry::subscribe(call, topic)`, `unsubscribe` | receive the messages of a topic; a `returns (stream ...)` call then lasts until the client leaves |
| `gooseberry::publish_message(topic, m)` | send to everyone on the topic, in all threads; also from REST |
| `gooseberry::data(call)`, `set_data(call, s)` | a text of your own that stays with the call between messages |
| `gooseberry::header(call, "authorization")` | metadata from the client |
| `gooseberry::set_header`, `set_trailer` | metadata for the client |
| `gooseberry::fail(404, "...")` | an HTTP code turned into a gRPC status: 400 `INVALID_ARGUMENT`, 401 `UNAUTHENTICATED`, 403 `PERMISSION_DENIED`, 404 `NOT_FOUND`, 409 `ALREADY_EXISTS`, 503 `UNAVAILABLE`, ... |
| `gooseberry::fail_rpc(9, "...")` | any gRPC status |
| `gooseberry::to_timestamp(t)`, `from_timestamp(t)` | between `gooseberry::Time` and `google.protobuf.Timestamp` |

`grpc/middleware.goose` with `fn before(call: gooseberry::Call&)` runs at the start of every
call, for example to check a token. The `middleware.goose` in `routes/` doesn't cover gRPC.

In the structs, `string` and `bytes` are `u8[]`, `repeated` is an array, `map` is an array of
`key` and `value` pairs, and an enum is an `i32` with constants (`notes_pb::PRIORITY_HIGH`). `optional` fields, `oneof` members and
nested messages come with a `has_...` field that tells whether they are present: set it
when you send them.

What is missing: a gRPC client, reflection (hence `-proto` for grpcurl), compression, gRPC-Web (so a browser
can't connect directly), gRPC over HTTP/3, proto2, and messages that contain themselves.
A handler isn't told that the client has left. The client's deadline ends the call but doesn't
interrupt a running function.

## Database

A struct is a table, and a field is a column of the same name.

```goose
import gooseberry;
import gooseberry.db;

struct Note { id: i64 = 0, title: u8[..120] = "", done: bool = false }
let notes = db::table<Note>("notes");

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let note = notes.insert(Note { title: "buy bread", .. });   // returns the saved row, with its id
    res.json(note, 201);
}
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.json(notes.where("done", "=", false).order("id", true).limit(20).all());
}
```

You set up the connection once, in `main`:

```goose
import gooseberry_pg from "../gooseberry_pg";          // PostgreSQL
import gooseberry_mysql from "../gooseberry_mysql";    // MySQL and MariaDB

db::connect(gooseberry_pg::driver(), "postgres://user:password@localhost/app");
// or: db::connect(gooseberry_mysql::driver(), "mysql://user:password@localhost/app");  // or mariadb://
db::setup() { notes.create(); };           // calls outside of a request go in db::setup
routes::serve(cfg);
```

Import only the driver you use. Requirements on Debian and Ubuntu:

| Package | To compile |
|---|---|
| `gooseberry_pg` | `apt install libpq-dev` |
| `gooseberry_mysql` | `apt install libssl-dev` (OpenSSL) |

The complete example is in `example_db/`:

```bash
goose gooseberry/routegen.goose -- example_db
DATABASE_URL=postgres://user:password@localhost/notes goose example_db/app.goose
```

### Tables and queries

| | |
|---|---|
| `t.insert(v)` | add; returns the row with its `id` and default values |
| `let v, ok = t.try_insert(v)` | `false` instead of a 409 when a unique key is taken |
| `let v, ok = t.find(id)` / `t.get(id)` | by key; `get` ends the request with a 404 |
| `t.update(v)` / `t.delete(id)` | by key; `false` if there is no such row |
| `t.where("col", op, value)` | `=` `!=` `<` `<=` `>` `>=` `like`; further ones are joined with AND |
| `.where_null("col")`, `.where_null("col", false)` | NULL, not NULL |
| `.where_sql("a = ? or b = ?", db::args(1, 2))` | any condition |
| `.order("col", true)` `.limit(n)` `.offset(n)` | `true`: descending |
| `.all()` `.first()` `.count()` `.exists()` | the result |
| `.set("col", value)` / `.delete()` | change or delete all matching rows; returns their number |
| `db::query<T>("select ...", db::args(...))` | your own SQL, for example with a JOIN, into any struct |
| `db::exec("...", db::args(...))` | any other statement; returns the number of rows |
| `db::transaction() { ... };` | all or nothing |

- When you build a query conditionally, assign it back: `q = q.where(...)`.
- Values never end up in the SQL text, and column names are checked against the
  struct. Use `?` in your own SQL too, also with PostgreSQL.
- `gooseberry::fail` inside a transaction rolls it back. So do `halt`, `return from` and
  a crash of the handler.
- Errors end the request by themselves: 409 (a key that is taken, or related data), 422 (the database
  rejects a value), 503 (no connection, or a deadlock), 500 (a bug in the
  program). The details of a 500 or 503 go to stderr, not to the client.

### Field types

| Goose | PostgreSQL | MySQL, MariaDB |
|---|---|---|
| `i8` ... `i64`, `u8` ... `u32` | smallint, integer, bigint | the same |
| `f32`, `f64` | real, double precision | float, double |
| `bool` | boolean | boolean |
| `u8[..N]` | varchar(N) | varchar(N) |
| `u8[]` (any length) | text | longtext |
| `gooseberry::Time` (`"2026-12-31T23:59:59Z"`, UTC) | timestamptz | datetime(6) |
| `gooseberry::Maybe<T>` | T with NULL | T with NULL |

- Every field must have a default value. The key is always `id: i64`.
- You create a `gooseberry::Maybe` with `gooseberry::some(5)` and read it through `.set` and `.value`.
  In JSON it is the value or `null`.
- The `N` in `u8[..N]` counts bytes, but in the database it counts characters. Check the length of client data
  yourself: text that is too long is a bug in the program, like an index out of bounds.
- A column of another type (`numeric`, `uuid`, `json`) can be read as text.
  Binary data (`bytea`) is not supported.

### Schema changes

`t.create()` creates the table if it doesn't exist and never changes an existing one. For
changes, indexes and keys there are SQL files, each run once, in order of their names:

```goose
db::setup() { db::migrate("migrations"); };   // 001_notes.sql, 002_index.sql, ...
```

In PostgreSQL a file takes effect as a whole or not at all. MySQL and MariaDB don't roll back
table changes, so after an error in the middle of a file you have to clean up by hand. Procedures and
triggers with `BEGIN ... END` can't be run this way there.

### Connections

Every thread has one connection, and a query blocks its thread. So with a database, use
`routes_workers::serve` and set `cfg.workers` to the number of queries that should run
at the same time. The data is in the database, so it doesn't matter that threads have separate memory. A lost
connection is restored by itself; at most one request per thread gets a 503. A query
may take up to 30 s.

Encryption to a database on another server: PostgreSQL `?sslmode=verify-full`, MySQL and
MariaDB `?tls=verify` (optionally `&ca=/path/to/ca.pem`). By default TLS is
used when the server offers it, but the certificate isn't verified.

## HTTPS, HTTP/2 and HTTP/3

Add the `gooseberry_tls` package and one line before `serve`. Routes and handlers don't
change.

```goose
import gooseberry from "../gooseberry";
import gooseberry_tls from "../gooseberry_tls";
import routes;

fn main() {
    gooseberry::secure(gooseberry_tls::load("cert.pem", "key.pem"));
    routes::serve(gooseberry::Config { port: 8443, .. });
}
```

The same port then serves HTTP/1.1 (with `wss://`) and HTTP/2 over TCP, and HTTP/3 over
UDP. The client chooses the version. The handler sees it in `req.version`. This works with
both `routes::serve` and `routes_workers::serve`.

You need OpenSSL 3.0 or newer with its headers (Debian and Ubuntu:
`apt install libssl-dev`; on macOS `brew install openssl`, with its paths in
`CPATH` and `LIBRARY_PATH`). The first compilation
takes some tens of seconds. To try it with a certificate of your own:

```bash
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 \
    -keyout key.pem -out cert.pem -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
goose example/app_tls.goose
curl --cacert cert.pem https://localhost:8443/
```

- On a server, give the full chain, such as `fullchain.pem` and `privkey.pem` from Let's
  Encrypt, and open the port in the firewall for **UDP** as well.
- A browser starts with HTTP/2 and moves to HTTP/3 after the `Alt-Svc` header,
  which gooseberry sends by itself. For HTTP/3 it requires a certificate from a trusted authority.
- Without HTTP/3 and the UDP port: `gooseberry_tls::load("cert.pem", "key.pem", false)`.
- A new certificate is only loaded when the program restarts.
- A port with TLS doesn't accept plain HTTP. There is no redirect from port 80.
- WebSockets go over HTTP/1.1, even when the page uses HTTP/2 or 3.
  Browsers do this by themselves.
- HTTP/2 also works without TLS if the client starts with it right away (gRPC, `curl
  --http2-prior-knowledge`). There is no upgrade from HTTP/1.1 (`Upgrade: h2c`), no push and no 0-RTT.

## Many requests at once

Connections are always asynchronous: one non-blocking loop (epoll on Linux) handles
thousands of open connections, even with a single thread. A handler is an ordinary function and occupies
its thread until it finishes. So how many handlers run at once depends on the variant:

| | `routes::serve(cfg)` | `routes_workers::serve(cfg)` |
|---|---|---|
| Handlers at once | one | `cfg.workers`; by default 4 per core, at least 8 |
| Global variables | shared by all requests | **every thread has its own copy** |
| A crash in a handler, such as an index out of bounds | ends the program | the client gets a 500 (WebSocket code 1011, gRPC `INTERNAL`), the rest keeps running |
| Running it | also with `goose app.goose` | only with `goose build` |

On a server, use the second one:

```goose
import gooseberry from "../gooseberry";
import routes_workers;

fn main() { routes_workers::serve(gooseberry::Config { port: 8080, host: "0.0.0.0", .. }); }
```

- Every request goes to the first free thread, so a slow handler doesn't hold up other
  connections. The same goes for many requests on one HTTP/2 or 3 connection, and for gRPC calls.
- When all threads are busy, new requests wait in a queue. If your handlers wait long
  for a database or another service, set a larger `workers`, such as 64. Every thread that uses the database
  has its own connection to it.
- The messages of one WebSocket or one gRPC call are handled in order, but
  each may go to a different thread. Keep state in `set_data` or in the database, not in
  global variables: threads in Goose don't share memory. That is why the examples that keep notes
  in a variable only work correctly with `routes::serve`.

## Limitations

- No response compression and, in HTTP/1.1, no `Transfer-Encoding: chunked`
  (the answer is a 501).
- Response and request bodies are held in memory as a whole: there is no streaming.
- The ORM has no relations and no lazy loading: join tables with `db::query`.
- `gooseberry_tls`, `gooseberry_pg` and `gooseberry_mysql` are for Linux and macOS. On Windows
  that leaves HTTP/1.1, HTTP/2 without TLS, and gRPC (tested under Wine with GCC, not with Visual Studio).
- IPv4 only. There can be as many connections as the hard limit on open files (`ulimit -Hn`) allows, up to 100,000. A request body or
  WebSocket message can be up to 1 MB (`Config.max_body`).
- WebSockets have no compression (`permessage-deflate`) and no subprotocols.
- A handler is synchronous, without `async`: a long operation occupies one of the `workers` threads.
- A function that calls `gooseberry::fail` and isn't used anywhere won't compile:
  Goose then checks it outside of a request.

## Structure

| File | |
|---|---|
| `gooseberry/gooseberry.goose` | request, response, route matching, request handling |
| `gooseberry/http.goose` | HTTP/1.1 parser |
| `gooseberry/ws.goose` | WebSockets: handshake and frames |
| `gooseberry/bind.goose` | JSON to and from structs, generated at compile time |
| `gooseberry/fields.goose` | HTTP/2 and 3 requests and responses |
| `gooseberry/rpc.goose` | gRPC: calls, statuses, metadata |
| `gooseberry/pb.goose` | the Protocol Buffers format |
| `gooseberry/protogen.goose` | turns `.proto` files into Goose structs |
| `gooseberry/net.c` | sockets, the event loop and the division of work between threads, in C |
| `gooseberry/h2.c` | HTTP/2 (nghttp2) and gRPC streams |
| `gooseberry/streams.h` | stream handling shared by HTTP/2 and 3 |
| `gooseberry/routegen.goose` | the generator of `routes.goose` |
| `gooseberry/db.goose` | ORM: tables, queries, transactions, migrations |
| `gooseberry/db.c` | connections, one per thread |
| `gooseberry_pg/` | PostgreSQL driver (libpq) |
| `gooseberry_mysql/` | MySQL and MariaDB driver (trilogy) |
| `gooseberry_tls/tls.c` | TLS (OpenSSL) |
| `gooseberry_tls/quic.c` | QUIC and HTTP/3 (ngtcp2, nghttp3, picotls) |
| `gooseberry/vendor/`, `gooseberry_tls/vendor/` | bundled library sources |

`gooseberry` itself requires nothing from the system: nghttp2 and sfparse (MIT) are bundled. The libraries in
`gooseberry_tls/vendor` are under the MIT and ISC licenses. The license texts are in `vendor/LICENSES`. OpenSSL is under Apache 2.0.
The MySQL client in `gooseberry_mysql/vendor` is trilogy from GitHub (MIT). libpq is under the
PostgreSQL License, which is similar to MIT.

Tests: `python3 tests/test.py`; for TLS, HTTP/2 and HTTP/3 `python3
tests/test_tls.py` (after `pip install h2 aioquic`); and for gRPC `python3 tests/test_grpc.py` (after `pip install grpcio grpcio-tools`). Databases: `DB_URLS="postgres://... mysql://..."
python3 tests/test_db.py`, on empty databases. License: Apache 2.0.
