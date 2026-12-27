// JSON to and from your own structs, generated at compile time.
//
// Writing takes integers, floats, bool, text (any u8 array), arrays of any
// kind, and structs of those. Reading takes integers, floats, bool,
// const u8[:] and structs of those; a field with a default is optional. Both
// take gooseberry::Maybe and gooseberry::Time. For anything else use std's json module on
// req.body directly.
//
// How the overloads pick: a call passes ONE, an i64. A scalar matches exactly,
// an array by converting to a slice, and the struct overload, which would turn
// ONE into an f64, is the compiler's last resort.
namespace gooseberry_bind;

import std;
import json;

let ONE: i64 = 1;

// A value that may be missing: null in JSON, NULL in a database. Give a field
// the default `gooseberry::Maybe<i64> { .. }` to let a request leave it out.
struct gooseberry::Maybe<T> { set: bool = false, value: T = default<T>() }

fn gooseberry::some<T>(value: T) -> gooseberry::Maybe<T> { gooseberry::Maybe<T> { set: true, value: value } }

// A moment as "2026-12-31T23:59:59Z", in UTC; "" if there is none.
struct gooseberry::Time { text: u8[..32] = "" }

// ---- writing --------------------------------------------------------------------

fn to_json<T>(out: u8[>..]&, v: T) { write(out, v, ONE); }

fn write(out: u8[>..]&, v: bool, k: i64) { json::format_bool(out, v); }
fn write(out: u8[>..]&, v: f64, k: i64) { json::format_number(out, v); }
fn write(out: u8[>..]&, v: f32, k: i64) {
    // The f32's own shortest digits; JSON has no NaN or infinity.
    if v - v != 0.0 { out.append("null"); } else { format(out, v); }
}
fn write(out: u8[>..]&, v: i64, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: i32, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: i16, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: i8, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: u64, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: u32, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: u16, k: i64) { format(out, v); }
fn write(out: u8[>..]&, v: u8, k: i64) { format(out, v); }

fn write(out: u8[>..]&, v: gooseberry::Time&, k: i64) {
    if v.text.len > 0 { json::format_string(out, v.text); } else { out.append("null"); }
}
fn write<T>(out: u8[>..]&, v: gooseberry::Maybe<T>&, k: i64) {
    if v.set { write(out, v.value, k); } else { out.append("null"); }
}

fn write<T>(out: u8[>..]&, xs: const T[:], k: i64) {
    const if same<T, u8> { json::format_string(out, xs); }
    else {
        out.push('[');
        for x, i in xs {
            if i > 0 { out.push(','); }
            write(out, x, k);
        }
        out.push(']');
    }
}

fn write<T>(out: u8[>..]&, v: T, k: f64) { write_struct(out, v); }
fn write_struct<T>(out: u8[>..]&, v: T&) {
    out.push('{');
    var first = true;
    const for <N, A> in fields<T> {
        if !first { out.push(','); }
        first = false;
        json::format_key(out, N);
        write(out, v.A, ONE);
    }
    out.push('}');
}

// ---- reading --------------------------------------------------------------------

fn from_json<T>(text: const u8[:], buf: u8[>..]&) -> T {
    var v = T { .. };
    var r = json::reader(text);
    read(r, buf, v, ONE);
    if !json::finish(r) { gooseberry::fail(400, json::message(r)); }
    return v;
}

// The ones that can fail() are generic for the reason given in gooseberry.goose.
fn read(r: json::Reader&, buf: u8[>..]&, v: bool&, k: i64) { v = json::read_bool(r); }
fn read(r: json::Reader&, buf: u8[>..]&, v: f64&, k: i64) { v = json::read_number(r); }
fn read(r: json::Reader&, buf: u8[>..]&, v: f32&, k: i64) { v = json::read_number(r) as! f32; }
fn read(r: json::Reader&, buf: u8[>..]&, v: i64&, k: i64) { v = json::read_int(r); }
fn read<R>(r: R&, buf: u8[>..]&, v: i32&, k: i64) { v = ranged(r, -2147483648, 2147483647) as! i32; }
fn read<R>(r: R&, buf: u8[>..]&, v: i16&, k: i64) { v = ranged(r, -32768, 32767) as! i16; }
fn read<R>(r: R&, buf: u8[>..]&, v: i8&, k: i64) { v = ranged(r, -128, 127) as! i8; }
fn read<R>(r: R&, buf: u8[>..]&, v: u32&, k: i64) { v = ranged(r, 0, 4294967295) as! u32; }
fn read<R>(r: R&, buf: u8[>..]&, v: u16&, k: i64) { v = ranged(r, 0, 65535) as! u16; }
fn read<R>(r: R&, buf: u8[>..]&, v: u8&, k: i64) { v = ranged(r, 0, 255) as! u8; }
fn read(r: json::Reader&, buf: u8[>..]&, v: const u8[:]&, k: i64) { v = json::read_string(r, buf); }

fn read<R>(r: R&, buf: u8[>..]&, v: gooseberry::Time&, k: i64) {
    if json::peek(r) == 'n' { json::skip(r); return; }
    let s = json::read_string(r, buf);
    if r.error.len > 0 { return; }
    // The database checks the numbers; this keeps out its special words.
    let ok = s.len >= 19 && s.len <= 32 && s[4] == '-' && s[7] == '-' && s[10] == 'T' && s[13] == ':' && s[s.len - 1] == 'Z';
    if !ok { gooseberry::fail(400, "json: expected a time like 2026-12-31T23:59:59Z"); }
    v.text = s;
}
fn read<T, R>(r: R&, buf: u8[>..]&, v: gooseberry::Maybe<T>&, k: i64) {
    if json::peek(r) == 'n' { json::skip(r); v.set = false; return; }
    v.set = true;
    read(r, buf, v.value, k);
}

fn ranged<R>(r: R&, lo: i64, hi: i64) -> i64 {
    let v = json::read_int(r);
    if v < lo || v > hi { gooseberry::fail(400, str("json: ", v, " is not between ", lo, " and ", hi)); }
    return v;
}

fn read<T>(r: json::Reader&, buf: u8[>..]&, v: T&, k: f64) {
    var seen: u64 = 0; // a bit per field
    json::each_member(r) { key =>
        var bit: u64 = 1;
        var known = false;
        const for <N, A> in fields<T> {
            if !known && key == N {
                known = true;
                seen |= bit;
                const if has_default<A> {
                    if json::peek(r) == 'n' { json::skip(r); } else { read(r, buf, v.A, ONE); }
                } else { read(r, buf, v.A, ONE); }
            }
            bit <<= 1;
        }
        if !known { json::skip(r); }
    };
    if r.error.len > 0 { return; } // from_json reports it
    var bit: u64 = 1;
    const for <N, A> in fields<T> {
        const if !has_default<A> { if seen & bit == 0 { gooseberry::fail(400, str("json: missing field '", N, "'")); } }
        bit <<= 1;
    }
}
