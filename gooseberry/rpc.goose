// gRPC. A .proto file under grpc/ describes the services, protogen.goose makes
// structs of its messages, and the file of the same name implements it, a
// function per method:
//
//     fn get_note(call: gooseberry::Call&, m: notes_pb::GetNote&) -> notes_pb::Note { ... }
//
// gooseberry::fail(404, "...") and its like end a call with the status that fits.
namespace gooseberry_rpc;

import std;

extern fn gooseberry_net::rpc_reply(l: u64, act: i32, messages: const u8[:], head: const u8[:], trailers: const u8[:]) = "gooseberry_rpc_reply";

// ---- for handlers -----------------------------------------------------------------

// The call being served. It is only valid during the function: to send to a
// client later or from elsewhere, subscribe the call to a topic and publish there.
struct gooseberry::Call {
    net:      u64,
    req:      gooseberry::Req&,          // its headers are the call's metadata
    out:      u8[>..]&,            // messages to send after the handler
    head:     u8[>..]&,            // metadata to send first
    trailers: u8[>..]&,            // ... and last
    // For the generated code:
    has:   bool = false,           // there is a message
    last:  bool = false,           // the client sends no more
    first: bool = false,
    wait:  bool = false,           // come back when the client has sent everything
    open:  bool = false,           // goes on after the handler
    done:  bool = false,
}

// The metadata the client sent, by name in any case; "" if absent.
fn gooseberry::header(call: gooseberry::Call&, name: const u8[:]) -> const u8[:] { gooseberry::header(call.req, name) }

// Adds metadata to the answer, before the first message or after the last.
fn gooseberry::set_header(call: gooseberry::Call&, name: const u8[:], value: const u8[:]) { gooseberry_rpc::put_metadata(call.head, name, value); }
fn gooseberry::set_trailer(call: gooseberry::Call&, name: const u8[:], value: const u8[:]) { gooseberry_rpc::put_metadata(call.trailers, name, value); }

// Sends a message. In a method that returns one, that is done for you.
fn gooseberry::send<M>(call: gooseberry::Call&, m: M&) { if !call.done { gooseberry_rpc::frame(call.out, m); } }

// Ends the call with success, although the client might go on.
fn gooseberry::finish(call: gooseberry::Call&) { call.done = true; }

// Sends the client what is published under this topic. A `returns (stream ...)`
// method then doesn't end with its function, but when the client leaves.
fn gooseberry::subscribe(call: gooseberry::Call&, topic: const u8[:]) {
    gooseberry_net::ws_subscribe(call.net, topic);
    call.open = true;
}
fn gooseberry::unsubscribe(call: gooseberry::Call&, topic: const u8[:]) { gooseberry_net::ws_unsubscribe(call.net, topic); }

// A text of your own that stays with the call from one message to the next.
fn gooseberry::data(call: gooseberry::Call&) -> u8[>..] {
    var out: u8[>..] = [];
    gooseberry_net::ws_data(call.net, out);
    return out;
}
fn gooseberry::set_data(call: gooseberry::Call&, s: const u8[:]) { gooseberry_net::ws_set_data(call.net, s); }

// Sends a message to every call that is subscribed to the topic, in all
// workers. Works in any handler. (gooseberry::publish is for WebSockets.)
fn gooseberry::publish_message<M>(topic: const u8[:], m: M&) {
    var out: u8[>..] = [];
    gooseberry_rpc::frame(out, m);
    gooseberry_net::publish(topic, out, true);
}

// Ends the call with a gRPC status of your choice, such as 9 for FAILED_PRECONDITION.
fn gooseberry::fail_rpc<S>(code: i64, msg: S) { gooseberry::fail(gooseberry_rpc::BASE + code, msg); }

// ---- time ---------------------------------------------------------------------------

// Between gooseberry::Time, as in the database, and google.protobuf.Timestamp. No
// time is the Timestamp zero, and the other way round.
fn gooseberry::to_timestamp(t: gooseberry::Time&) -> google_pb::Timestamp {
    if t.text.len < 20 { return google_pb::Timestamp { .. }; }
    let seconds, ok = gooseberry_rpc::parse_time(t.text);
    if !ok { return google_pb::Timestamp { .. }; }
    var nanos: i32 = 0;
    var unit:  i32 = 100000000;
    if t.text[19] == '.' { for c in t.text[20..] { if ascii::is_digit(c) { nanos += (c - '0') * unit; unit /= 10; } } }
    return google_pb::Timestamp { seconds: seconds, nanos: nanos };
}

fn gooseberry::from_timestamp<Stamp>(t: Stamp&) -> gooseberry::Time {
    if t.seconds == 0 && t.nanos == 0 { return gooseberry::Time { .. }; }
    // The years 1 to 9999, as the type prescribes.
    if t.seconds < -62135596800 || t.seconds > 253402300799 || t.nanos < 0 || t.nanos > 999999999 {
        gooseberry::fail_rpc(3, "a timestamp is out of range");
    }
    var out: u8[>..] = [];
    gooseberry_rpc::format_time(out, t.seconds);
    if t.nanos > 0 {
        var digits = str(1000000000 + t.nanos as i64);
        return gooseberry::Time { text: str(out[..19], ".", trim_end_zeros(digits[1..]), "Z") };
    }
    return gooseberry::Time { text: str(out[..19], "Z") };
}

fn gooseberry::trim_end_zeros(s: const u8[:]) -> const u8[:] {
    var n = s.len;
    while n > 0 && s[n - 1] == '0' { n--; }
    return s[..n];
}

// Not with the module `time`, which Goose has only had since 2026.7.
// Days since 1970, by counting years from March on, so that leap days come last.
fn days(y: i64, m: i64, d: i64) -> i64 {
    let year = if m > 2 { y } else { y - 1 };
    let month = if m > 2 { m - 3 } else { m + 9 };
    return year * 365 + year / 4 - year / 100 + year / 400 + (month * 153 + 2) / 5 + d - 719469;
}

// The seconds of "2026-12-31T23:59:59...", whose zone is UTC.
fn parse_time(s: const u8[:]) -> i64, bool {
    if s.len < 19 || s[4] != '-' || s[7] != '-' || s[10] != 'T' || s[13] != ':' || s[16] != ':' { return 0, false; }
    let y, a = parse_int(s[..4]);
    let m, b = parse_int(s[5..7]);
    let d, c = parse_int(s[8..10]);
    let hour, e = parse_int(s[11..13]);
    let minute, f = parse_int(s[14..16]);
    let second, g = parse_int(s[17..19]);
    if !(a && b && c && e && f && g) || y < 1 || m < 1 || m > 12 || d < 1 || hour < 0 || hour > 23 { return 0, false; }
    if minute < 0 || minute > 59 || second < 0 || second > 59 { return 0, false; }
    let length = if m == 12 { 31 } else { days(y, m + 1, 1) - days(y, m, 1) };
    if d > length { return 0, false; }
    return days(y, m, d) * 86400 + hour * 3600 + minute * 60 + second, true;
}

// Appends "2026-12-31T23:59:59Z", for the years 1 to 9999.
fn format_time(out: u8[>..]&, t: i64) {
    let since = t + 62135596800; // from the year 1, so nothing is negative
    let day = since / 86400 - 719162;
    var y = since / 31556952 + 1; // the average year, so at most one off
    if days(y, 1, 1) > day { y--; }
    if days(y + 1, 1, 1) <= day { y++; }
    var m = 1;
    while m < 12 && days(y, m + 1, 1) <= day { m++; }
    let second = since % 86400;
    two(out, y / 100);
    two(out, y % 100);
    for v, i in [m, day - days(y, m, 1) + 1, second / 3600, second / 60 % 60, second % 60] {
        out.push("--T::"[i]);
        two(out, v);
    }
    out.push('Z');
}

fn two(out: u8[>..]&, v: i64) {
    out.push('0' + (v / 10) as! u8);
    out.push('0' + (v % 10) as! u8);
}

// ---- called by the generated routes.goose ----------------------------------------------

// For methods that take one message: whether it is there. If not, the event
// comes again when it is.
fn gooseberry::whole<C>(call: C&) -> bool {
    if !call.last { call.wait = true; return false; }
    if !call.has { gooseberry::fail_rpc(13, "the call has no message"); }
    return true;
}

fn gooseberry::no_rpc<C>(call: C&) { gooseberry::fail_rpc(12, str("unknown method ", call.req.path)); }

// ---- the protocol ----------------------------------------------------------------------

const BASE = 1000; // added to a gRPC status to tell it from an HTTP one

fn frame<M>(out: u8[>..]&, m: M&) {
    var payload: u8[>..] = [];
    m.encode(payload);
    out.push(0); // not compressed
    for i in 4 { out.push((payload.len >> (24 - i * 8) & 255) as! u8); }
    out.append(payload);
}

fn put_metadata(out: u8[>..]&, name: const u8[:], value: const u8[:]) {
    var lower: u8[>..] = [];
    lower.append(name);
    to_lower(lower);
    var clean: u8[>..] = [];
    for c in value { clean.push(if c < ' ' || c > 126 { ' ' } else { c }); }
    gooseberry_fields::put(out, lower, clean);
}

fn status_of(http: i64) -> i64 {
    if http >= BASE { return http - BASE; }
    return match http {
        0 => 0, 400 => 3, 401 => 16, 403 => 7, 404 => 5, 409 => 6, 413 => 8, 422 => 3, 429 => 8, 501 => 12, 503 => 14, 504 => 4,
        _ => 13,
    };
}

// Text in a grpc-message: only visible ASCII stays as it is.
fn escape(s: const u8[:]) -> u8[>..] {
    let hex = "0123456789ABCDEF";
    var out: u8[>..] = [];
    for c in s {
        if c >= ' ' && c < 127 && c != '%' { out.push(c); } else {
            out.push('%');
            out.push(hex[c >> 4]);
            out.push(hex[c & 15]);
        }
    }
    return out;
}

// One step of a call: `input` is as described in h2.c.
fn serve<Rpc>(l: u64, input: const u8[:], log: bool) {
    let started = clock_ns();
    var buf:      u8[>..] = [];
    var out:      u8[>..] = [];
    var head:     u8[>..] = [];
    var trailers: u8[>..] = [];
    gooseberry_fields::put(head, ":status", "200");
    gooseberry_fields::put(head, "content-type", "application/grpc");
    gooseberry_fields::put(head, "grpc-accept-encoding", "identity");
    var req = gooseberry::Req { buf: buf, net: l, .. };
    let parsed = gooseberry_fields::parse(input, req);
    let flags = req.body[0];
    var call = gooseberry::Call {
        net: l, req: req, out: out, head: head, trailers: trailers,
        has: flags & 1 != 0, last: flags & 2 != 0, first: flags & 4 != 0, ..
    };
    var status = parsed.status;
    var error: u8[>..] = [];
    error.append(parsed.error);
    if flags & 8 != 0 { status = 501; error.append("compressed messages are not supported"); }
    if status == 0 {
        let outcome = gooseberry::run() { Rpc(call, req.body[1..]); };
        status = outcome.status;
        error.append(outcome.error);
    }
    if status == 0 && call.wait { gooseberry_net::rpc_reply(l, 0, "", "", ""); return; }
    if status == 0 && !call.done { gooseberry_net::rpc_reply(l, 1, out, head, ""); return; }
    let code = status_of(status);
    var end: u8[>..] = [];
    gooseberry_fields::put(end, "grpc-status", str(code));
    if code != 0 { gooseberry_fields::put(end, "grpc-message", escape(error)); }
    end.append(trailers);
    gooseberry_net::rpc_reply(l, 2, out, head, end);
    if log { print("gRPC ", req.path, " ", code, " ", (clock_ns() - started) / 1000, "us"); }
}
