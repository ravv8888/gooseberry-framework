// WebSockets (RFC 6455), without extensions.
//
// A file under routes/ with a message() is one:
//
//     fn open(req: gooseberry::Req&, ws: gooseberry::Ws&) { ws.subscribe("news"); }
//     fn message(ws: gooseberry::Ws&, msg: const u8[:]) { gooseberry::publish("news", msg); }
//     fn close(ws: gooseberry::Ws&) {}
//
// open() runs after the middleware and may still refuse with gooseberry::fail().
namespace gooseberry_ws;

import std;
import base64;

extern fn gooseberry_net::ws_start(l: u64, route: i32) = "gooseberry_ws_start";
extern fn gooseberry_net::ws_route(l: u64) -> i32 = "gooseberry_ws_route";
extern fn gooseberry_net::ws_finish(l: u64) = "gooseberry_ws_finish";
extern fn gooseberry_net::ws_need(l: u64, need: i64) = "gooseberry_ws_need";
extern fn gooseberry_net::ws_data(l: u64, out: u8[>..]&) = "gooseberry_ws_data";
extern fn gooseberry_net::ws_set_data(l: u64, s: const u8[:]) = "gooseberry_ws_set_data";
extern fn gooseberry_net::ws_subscribe(l: u64, topic: const u8[:]) = "gooseberry_ws_subscribe";
extern fn gooseberry_net::ws_unsubscribe(l: u64, topic: const u8[:]) = "gooseberry_ws_unsubscribe";
extern fn gooseberry_net::ws_opcode(l: u64) -> i32 = "gooseberry_ws_opcode";
extern fn gooseberry_net::ws_parts_len(l: u64) -> i64 = "gooseberry_ws_parts_len";
extern fn gooseberry_net::ws_part(l: u64, opcode: i32, s: const u8[:]) = "gooseberry_ws_part";
extern fn gooseberry_net::ws_take(l: u64, out: u8[>..]&) = "gooseberry_ws_take";
extern fn gooseberry_net::publish(topic: const u8[:], frame: const u8[:], rpc: bool) = "gooseberry_publish";

const TEXT = 1;
const BINARY = 2;
const CLOSE = 8;
const PING = 9;
const PONG = 10;

// ---- for handlers -----------------------------------------------------------------

// The connection being served. It is only valid during the call: to reach a
// client later or from elsewhere, subscribe it to a topic and publish there.
struct gooseberry::Ws {
    net:    u64,
    out:    u8[>..]&,      // frames to send after the handler
    binary: bool = false,  // in message(): what the client sent
    closed: bool = false,
}

fn gooseberry::send(ws: gooseberry::Ws&, text: const u8[:]) { if !ws.closed { gooseberry_ws::frame(ws.out, gooseberry_ws::TEXT, text); } }
fn gooseberry::send_binary(ws: gooseberry::Ws&, bytes: const u8[:]) { if !ws.closed { gooseberry_ws::frame(ws.out, gooseberry_ws::BINARY, bytes); } }
fn gooseberry::json<T>(ws: gooseberry::Ws&, value: T) {
    var text: u8[>..] = [];
    gooseberry_bind::to_json(text, value);
    gooseberry::send(ws, text);
}

// Ends the connection once what was sent before has gone out.
fn gooseberry::disconnect(ws: gooseberry::Ws&, code: i64 = 1000, reason: const u8[:] = "") {
    if ws.closed { return; }
    var payload: u8[>..] = [];
    payload.push((code >> 8 & 255) as! u8);
    payload.push((code & 255) as! u8);
    payload.append(reason[..min(reason.len, 123)]);
    gooseberry_ws::frame(ws.out, gooseberry_ws::CLOSE, payload);
    ws.closed = true;
    gooseberry_net::ws_finish(ws.net);
}

// A text of your own that stays with the connection, such as a user's name.
fn gooseberry::data(ws: gooseberry::Ws&) -> u8[>..] {
    var out: u8[>..] = [];
    gooseberry_net::ws_data(ws.net, out);
    return out;
}
fn gooseberry::set_data(ws: gooseberry::Ws&, s: const u8[:]) { gooseberry_net::ws_set_data(ws.net, s); }

fn gooseberry::subscribe(ws: gooseberry::Ws&, topic: const u8[:]) { gooseberry_net::ws_subscribe(ws.net, topic); }
fn gooseberry::unsubscribe(ws: gooseberry::Ws&, topic: const u8[:]) { gooseberry_net::ws_unsubscribe(ws.net, topic); }

// Sends a text to every subscriber of the topic, in all workers. Works in any
// handler, HTTP ones included.
fn gooseberry::publish(topic: const u8[:], text: const u8[:]) {
    var out: u8[>..] = [];
    gooseberry_ws::frame(out, gooseberry_ws::TEXT, text);
    gooseberry_net::publish(topic, out, false);
}
fn gooseberry::publish_json<T>(topic: const u8[:], value: T) {
    var text: u8[>..] = [];
    gooseberry_bind::to_json(text, value);
    gooseberry::publish(topic, text);
}

// A JSON message as a T, by the rules of req.body_json. Its strings are views
// that live as long as `buf`.
fn gooseberry::parse_json<T>(text: const u8[:], buf: u8[>..]&) -> T { gooseberry_bind::from_json<T>(text, buf) }

// ---- the handshake: called by the generated routes.goose ----------------------------

// (Generic for the reason given in gooseberry.goose.)

// Whether this is a request for a WebSocket; if so, res accepts it.
fn gooseberry::upgrade<R>(req: R&, res: gooseberry::Res&, route: i32) -> bool {
    guard req.method == "GET" && gooseberry_ws::has_token(req.header("upgrade"), "websocket") else { return false; }
    if !gooseberry_ws::has_token(req.header("connection"), "upgrade") { gooseberry::fail(400, "Connection: Upgrade is missing"); }
    if req.header("sec-websocket-version") != "13" {
        res.header("Sec-WebSocket-Version", "13");
        gooseberry::fail(426, "only WebSocket version 13 is supported");
    }
    let key = req.header("sec-websocket-key");
    var nonce: u8[>..] = [];
    if key.len != 24 || !base64::decode(nonce, key) { gooseberry::fail(400, "bad Sec-WebSocket-Key"); }
    // Browsers let any page open a WebSocket to any host, cookies included, and
    // leave it to the server to say no.
    if !gooseberry_ws::allowed_origin(req.header("origin"), req.header("host"), req.origins) {
        gooseberry::fail(403, "this origin may not open a WebSocket here");
    }
    res.header("Upgrade", "websocket");
    res.header("Connection", "Upgrade");
    res.header("Sec-WebSocket-Accept", gooseberry_ws::accept_key(key));
    res.status = 101;
    res.start = res.body.len;
    res.socket = route;
    return true;
}

fn gooseberry::socket(req: gooseberry::Req&, res: gooseberry::Res&) -> gooseberry::Ws { gooseberry::Ws { net: req.net, out: res.body, .. } }

fn gooseberry::upgrade_required<R>(res: R&) {
    res.header("Upgrade", "websocket");
    gooseberry::fail(426, "this is a WebSocket");
}

fn has_token(list: const u8[:], token: const u8[:]) -> bool {
    var rest = list;
    while rest.len > 0 {
        let item, tail, _ = split_once(rest, ',');
        if gooseberry_http::same_name(trim(item), token) { return true; }
        rest = tail;
    }
    return false;
}

fn allowed_origin(origin: const u8[:], host: const u8[:], list: const u8[:]) -> bool {
    if origin.len == 0 || list == "*" { return true; } // not a browser, or anyone
    if list.len > 0 { return has_token(list, origin); }
    let _, own, ok = split_once(origin, "://");
    return ok && gooseberry_http::same_name(own, host);
}

fn accept_key(key: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    base64::encode(out, sha1(str(key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")));
    return out;
}

// Only for the handshake, which prescribes it: SHA-1 is not secure.
fn sha1(text: const u8[:]) -> u8[20] {
    var m: u8[>..] = [];
    m.append(text);
    m.push(128);
    while m.len % 64 != 56 { m.push(0); }
    for i in 8 { m.push((text.len * 8 >> (56 - i * 8) & 255) as! u8); }
    var h: u32[5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    var at = 0;
    while at < m.len {
        var w: u32[80] = [0; 80];
        for i in 16 {
            for k in 4 { w[i] = w[i] << 8 | m[at + i * 4 + k]; }
        }
        for i in 16..80 { w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1); }
        var a = h[0];
        var b = h[1];
        var c = h[2];
        var d = h[3];
        var e = h[4];
        for i in 80 {
            var f: u32 = b ^ c ^ d;
            var k: u32 = 0x6ED9EBA1;
            if i < 20 { f = (b & c) | (~b & d); k = 0x5A827999; }
            else if i >= 60 { k = 0xCA62C1D6; }
            else if i >= 40 { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
            let t: u32 = rotl(a, 5) + f + e + k + w[i];
            e = d;
            d = c;
            c = rotl(b, 30);
            b = a;
            a = t;
        }
        h[0] += a;
        h[1] += b;
        h[2] += c;
        h[3] += d;
        h[4] += e;
        at += 64;
    }
    var out: u8[20] = [0; 20];
    for i in 20 { out[i] = (h[i / 4] >> (24 - i % 4 * 8) & 255) as! u8; }
    return out;
}

// ---- frames -------------------------------------------------------------------------

fn frame(out: u8[>..]&, opcode: i64, payload: const u8[:]) {
    out.push((128 | opcode) as! u8);
    if payload.len < 126 { out.push(payload.len as! u8); }
    else if payload.len < 65536 {
        out.push(126);
        for i in 2 { out.push((payload.len >> (8 - i * 8) & 255) as! u8); }
    } else {
        out.push(127);
        for i in 8 { out.push((payload.len >> (56 - i * 8) & 255) as! u8); }
    }
    out.append(payload);
}

// Handles the frames in `input`, as far as they are complete.
fn receive<Message>(l: u64, input: u8[:], max: i64) {
    var out: u8[>..] = [];
    var ws = gooseberry::Ws { net: l, out: out, .. };
    let route = gooseberry_net::ws_route(l);
    var used = 0;
    var need = 0; // of an incomplete frame, the bytes to wait for
    while !ws.closed && used < input.len {
        let s = input[used..];
        need = s.len + 1;
        if s.len < 2 { break; }
        let fin = s[0] >= 128;
        let opcode = (s[0] & 15) as i64;
        let short = (s[1] & 127) as i64;
        let control = opcode >= 8;
        let known = opcode <= BINARY || (opcode >= CLOSE && opcode <= PONG);
        // Clients must mask; reserved bits belong to extensions.
        if s[1] < 128 || s[0] & 0x70 != 0 || !known || (control && (!fin || short > 125)) {
            ws.disconnect(1002, "bad frame");
            break;
        }
        let extra = if short == 126 { 2 } else if short == 127 { 8 } else { 0 };
        let head = 2 + extra + 4;
        if s.len < head { break; }
        var len = if extra == 0 { short } else { 0 };
        var huge = false;
        for i in extra {
            if len > max { huge = true; } else { len = len << 8 | s[2 + i] as i64; }
        }
        let pending = gooseberry_net::ws_opcode(l) as i64;
        if !control {
            if (opcode == 0) != (pending != 0) { ws.disconnect(1002, "bad fragment"); break; }
            if huge || len + gooseberry_net::ws_parts_len(l) > max { ws.disconnect(1009, "message too large"); break; }
        }
        if s.len < head + len { need = head + len; break; }
        need = 0;
        let payload = s[head..head + len];
        for i in len { payload[i] ^= s[head - 4 + i % 4]; }
        used += head + len;

        if opcode == PING { frame(out, PONG, payload); }
        else if opcode == CLOSE {
            if payload.len == 1 || (payload.len >= 2 && (!valid_code(payload) || !valid_utf8(payload[2..]))) {
                ws.disconnect(1002, "bad close");
            } else {
                frame(out, CLOSE, payload);
                ws.closed = true;
                gooseberry_net::ws_finish(l);
            }
        } else if opcode == PONG {}
        else if !fin { gooseberry_net::ws_part(l, (if opcode == 0 { pending } else { opcode }) as! i32, payload); }
        else if opcode == 0 {
            gooseberry_net::ws_part(l, pending as! i32, payload);
            var whole: u8[>..] = [];
            gooseberry_net::ws_take(l, whole);
            handle(ws, route, pending, whole, Message);
        } else { handle(ws, route, opcode, payload, Message); }
    }
    gooseberry_net::ws_need(l, need);
    gooseberry_net::reply(l, out, if ws.closed { input.len } else { used }, false);
}

fn handle<Message>(ws: gooseberry::Ws&, route: i32, opcode: i64, msg: const u8[:]) {
    if opcode == TEXT && !valid_utf8(msg) { ws.disconnect(1007, "not UTF-8"); return; }
    ws.binary = opcode == BINARY;
    let outcome = gooseberry::run() { Message(route, ws, msg); };
    if outcome.status > 0 { ws.json(Failure { error: outcome.error }); }
}

struct Failure { error: const u8[:] }

// The connection has ended, whoever ended it.
fn ended<Close>(l: u64) {
    var out: u8[>..] = [];
    var ws = gooseberry::Ws { net: l, out: out, closed: true, .. };
    let route = gooseberry_net::ws_route(l);
    let _ = gooseberry::run() { Close(route, ws); };
    gooseberry_net::reply(l, "", 0, true);
}

fn valid_code(payload: const u8[:]) -> bool {
    let code = (payload[0] as i64) << 8 | payload[1];
    return (code >= 1000 && code <= 1014 && code != 1004 && code != 1005 && code != 1006) || (code >= 3000 && code < 5000);
}

fn valid_utf8(s: const u8[:]) -> bool {
    var i = 0;
    while i < s.len {
        let c = s[i];
        if c < 128 { i++; continue; }
        let n = if c >= 0xC2 && c < 0xE0 { 2 } else if c >= 0xE0 && c < 0xF0 { 3 } else if c >= 0xF0 && c < 0xF5 { 4 } else { 0 };
        if n == 0 || i + n > s.len { return false; }
        for k in 1..n { if s[i + k] & 0xC0 != 0x80 { return false; } }
        // Too long a form, a surrogate, or beyond U+10FFFF.
        let d = s[i + 1];
        if (c == 0xE0 && d < 0xA0) || (c == 0xED && d >= 0xA0) || (c == 0xF0 && d < 0x90) || (c == 0xF4 && d >= 0x90) { return false; }
        i += n;
    }
    return true;
}
