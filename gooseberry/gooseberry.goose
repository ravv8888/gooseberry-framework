// gooseberry: a minimal file-based REST framework for Goose.
//
// A handler is a plain function in a file under routes/:
//
//     fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(Hello { name: req.param("name") }); }
//
// routegen.goose turns the files into routes.goose, which calls into here.
namespace gooseberry;

import std;
import json;
import os;
import .http;
import .fields;
import .bind;
import .ws;
import .pb;
import .google_pb;
import .rpc;

extern fn gooseberry_net::listen(host: const u8[:], port: i32, max_body: i64) -> i64 = "gooseberry_listen";
extern fn gooseberry_net::default_workers() -> i64 = "gooseberry_default_workers";
extern fn gooseberry_net::loop_new(listener: i64) -> u64 = "gooseberry_loop_new";
extern fn gooseberry_net::loop_free(l: u64) = "gooseberry_loop_free";
extern fn gooseberry_net::next(l: u64, input: u8[>..]&) -> i32 = "gooseberry_next";
extern fn gooseberry_net::more(l: u64, need: i64, interim: const u8[:]) = "gooseberry_more";
extern fn gooseberry_net::reply(l: u64, out: const u8[:], used: i64, last: bool) = "gooseberry_reply";
extern fn gooseberry_net::reply_fields(l: u64, fields: const u8[:], body: const u8[:]) = "gooseberry_reply_fields";
extern fn gooseberry_net::set_secure(p: u64) = "gooseberry_set_secure";
extern fn gooseberry_net::is_secure() -> bool = "gooseberry_is_secure";
extern fn gooseberry_net::h3_port() -> i32 = "gooseberry_h3_port";
extern fn gooseberry_net::date(out: u8[>..]&) = "gooseberry_date";

struct Config {
    port:     i32,
    host:     u8[..64] = "127.0.0.1", // an IPv4 address; "0.0.0.0" for every interface
    workers:  i64      = 0,           // threads of routes_workers::serve; 0: four per core, 8 or more
    max_body: i64      = 1048576,     // bytes; larger requests get 413, larger WebSocket messages end theirs
    log:      bool     = true,        // a line per request on stdout
    // Whose pages may open a WebSocket here: "" for this host's only, "*" for
    // anyone's, or a list like "https://a.example,https://b.example".
    origins: u8[..256] = "",
}

// ---- the request ----------------------------------------------------------------

// R is always Req. The functions that can fail() are generic so that the
// compiler skips them in a program that never calls them: it otherwise checks
// them on their own, outside any request, where fail() has nowhere to go.

// A route parameter by its file name: "id" for _id.goose.
fn param(req: Req&, name: const u8[:]) -> const u8[:] {
    for p in req.params { if p.name == name { return p.value; } }
    abort(str("gooseberry: this route has no parameter '", name, "'"));
}

// The same as an integer; anything else is a 400.
fn param_int<R>(req: R&, name: const u8[:]) -> i64 {
    let v, ok = parse_int(param(req, name));
    guard ok else { fail(400, str("'", name, "' must be an integer")); }
    return v;
}

// A header's value, by its name in any case; "" if absent.
fn header(req: Req&, name: const u8[:]) -> const u8[:] {
    for h in req.headers { if gooseberry_http::same_name(h.name, name) { return h.value; } }
    return "";
}

// The first ?name=value, decoded, or `fallback`.
fn query<R>(req: R&, name: const u8[:], fallback: const u8[:] = "") -> const u8[:] {
    var rest = req.query_string;
    while rest.len > 0 {
        let pair, tail, _ = split_once(rest, '&');
        let k, v, _ = split_once(pair, '=');
        let key, key_ok = gooseberry_http::unescape(req.buf, k, true);
        if key_ok && key == name {
            let value, ok = gooseberry_http::unescape(req.buf, v, true);
            guard ok else { fail(400, str("bad escape in query parameter '", name, "'")); }
            return value;
        }
        rest = tail;
    }
    return fallback;
}

fn query_int<R>(req: R&, name: const u8[:], fallback: i64) -> i64 {
    let s = query(req, name);
    if s.len == 0 { return fallback; }
    let v, ok = parse_int(s);
    guard ok else { fail(400, str("'", name, "' must be an integer")); }
    return v;
}

// The JSON body as a T (see bind.goose). Malformed JSON, a wrong type or a
// missing field that has no default is a 400 that says what is wrong. Strings
// are views that live as long as the request: copy what you keep.
fn body_json<T>(req: Req&) -> T { gooseberry_bind::from_json<T>(req.body, req.buf) }

// ---- the response ---------------------------------------------------------------

struct Res {
    status:       i64         = 200,
    content_type: const u8[:] = "text/plain; charset=utf-8",
    head:         u8[>..]&, // extra header lines
    body:         u8[>..]&,
    start:        i64 = 0, // where in body the response begins: an earlier one stays before it
    socket:       i32 = 0, // status 101 only: the route's number
}

fn json<T>(res: Res&, value: T, status: i64 = 200) {
    res.status = status;
    res.content_type = "application/json";
    res.start = res.body.len;
    gooseberry_bind::to_json(res.body, value);
}

fn text(res: Res&, s: const u8[:], status: i64 = 200) {
    res.status = status;
    res.content_type = "text/plain; charset=utf-8";
    res.start = res.body.len;
    res.body.append(s);
}

fn no_content(res: Res&) {
    res.status = 204;
    res.start = res.body.len;
}

// Adds a header. Line breaks become spaces, so a value can't smuggle in another.
fn header(res: Res&, name: const u8[:], value: const u8[:]) {
    fn put(s: const u8[:]) { for c in s { res.head.push(if c < ' ' || c == 127 { ' ' } else { c }); } }
    put(name);
    res.head.append(": ");
    put(value);
    res.head.append("\r\n");
}

// ---- leaving a handler early ------------------------------------------------------

struct Outcome { status: i64, error: u8[] } // status 0: the response is in Res; 1000 and up: see rpc.goose

// Ends the request from any depth with {"error": msg}. Never returns. In a
// WebSocket's message() that goes out as a text message, and it stays open.
fn fail(status: i64, msg: const u8[:]) { return Outcome { status, str(msg) } from run; }

// Ends the request with the response as it is; for middleware that answers.
fn halt() { return Outcome { 0, "" } from run; }

fn run<F>() -> Outcome {
    F();
    return Outcome { 0, "" };
}

// ---- routing: called by the generated routes.goose ---------------------------------

// Whether the path matches a pattern like "/notes/:id" or "/files/*path"; if
// so its parameters are in req.
fn route(req: Req&, pattern: const u8[:]) -> bool {
    req.params.clear();
    var rest = pattern[1..];
    var i = 0;
    while rest.len > 0 {
        guard i < req.segments.len else { return false; }
        let seg, tail, _ = split_once(rest, '/');
        if seg[0] == '*' {
            let start = req.buf.len;
            for s, k in req.segments[i..] {
                // An escaped slash would let "a%2F..%2Fb" pass for one segment.
                if contains(s, '/') || contains(s, '\\') { return false; }
                if k > 0 { req.buf.push('/'); }
                req.buf.append(s);
            }
            req.params.push(Param { name: seg[1..], value: req.buf[start..] });
            return true;
        }
        if seg[0] == ':' { req.params.push(Param { name: seg[1..], value: req.segments[i] }); }
        else if seg != req.segments[i] { return false; }
        i++;
        rest = tail;
    }
    return i == req.segments.len;
}

// The path exists, but not with this method.
fn no_method<R>(req: R&, res: Res&, allow: const u8[:]) {
    res.header("Allow", allow);
    if req.method == "OPTIONS" { res.no_content(); } else { fail(405, "method not allowed"); }
}

// ---- serving --------------------------------------------------------------------

// Call before serve() with what gooseberry_tls::load gives: HTTPS, HTTP/2 and HTTP/3.
fn secure(tls: u64) { gooseberry_net::set_secure(tls); }

fn open(cfg: Config&) -> i64 {
    let listener = gooseberry_net::listen(cfg.host, cfg.port, cfg.max_body);
    if listener < 0 { abort(str("gooseberry: cannot listen on ", cfg.host, ":", cfg.port)); }
    print("gooseberry: listening on ", if gooseberry_net::is_secure() { "https" } else { "http" }, "://", cfg.host, ":", cfg.port);
    return listener;
}

// Answers requests until SIGINT or SIGTERM.
fn drive<Dispatch, Message, Close, Rpc>(l: u64, cfg: Config&) {
    loop {
        var input: u8[>..] = [];
        let event = gooseberry_net::next(l, input); // as in net.c
        if event == 0 { break; }
        if event == 2 {
            gooseberry_ws::receive(l, input, cfg.max_body, Message);
            continue;
        }
        if event == 3 {
            gooseberry_ws::ended(l, Close);
            continue;
        }
        if event == 5 {
            gooseberry_rpc::serve(l, input, cfg.log, Rpc);
            continue;
        }
        let started = clock_ns();
        var buf:  u8[>..] = [];
        var head: u8[>..] = [];
        var body: u8[>..] = [];
        var req = Req { buf: buf, net: l, origins: cfg.origins, .. };
        var res = Res { head: head, body: body, .. };
        let fields = event == 4; // HTTP/2 or 3
        let parsed = if fields { gooseberry_fields::parse(input, req) } else { gooseberry_http::parse(input, req, cfg.max_body) };
        if parsed.need > 0 {
            gooseberry_net::more(l, parsed.need, if parsed.expects { "HTTP/1.1 100 Continue\r\n\r\n" } else { "" });
            continue;
        }
        if parsed.status > 0 { error(res, parsed.status, parsed.error); }
        else {
            let outcome = run() { Dispatch(req, res); };
            if outcome.status > 0 { error(res, outcome.status, outcome.error); }
        }
        let upgraded = res.status == 101;
        if upgraded { gooseberry_net::ws_start(l, res.socket); }
        let last = parsed.status > 0 || (!req.keep_alive && !upgraded);
        var out: u8[>..] = [];
        if fields {
            gooseberry_fields::write(out, res);
            gooseberry_net::reply_fields(l, out, if req.method == "HEAD" || bodiless(res) { "" } else { res.body[res.start..] });
        } else {
            write_response(out, req, res, last);
            gooseberry_net::reply(l, out, if parsed.status > 0 { input.len } else { parsed.used }, last);
        }
        if cfg.log {
            print(if req.method.len > 0 { req.method } else { "-" }, " ", req.path, " ", res.status, " ",
                  (clock_ns() - started) / 1000, "us ", req.version);
        }
    }
}

fn error(res: Res&, status: i64, msg: const u8[:]) {
    res.status = if status < 1000 { status } else { 500 }; // fail_rpc() outside of a call
    res.content_type = "application/json";
    res.start = res.body.len;
    res.body.append("{\"error\":");
    json::format_string(res.body, msg);
    res.body.push('}');
}

fn bodiless(res: Res&) -> bool { res.status == 101 || res.status == 204 || res.status == 304 }

fn write_response(out: u8[>..]&, req: Req&, res: Res&, last: bool) {
    format(out, "HTTP/1.1 ", res.status, " ", gooseberry_http::reason(res.status), "\r\nDate: ");
    gooseberry_net::date(out);
    out.append("\r\n");
    out.append(res.head);
    if gooseberry_net::h3_port() > 0 { format(out, "Alt-Svc: h3=\":", gooseberry_net::h3_port(), "\"; ma=86400\r\n"); }
    if last { out.append("Connection: close\r\n"); }
    let content = res.body[res.start..];
    if !bodiless(res) { format(out, "Content-Type: ", res.content_type, "\r\nContent-Length: ", content.len, "\r\n"); }
    out.append("\r\n");
    if !bodiless(res) && req.method != "HEAD" { out.append(content); }
    if res.status == 101 { out.append(content); } // frames that open() has sent
}
