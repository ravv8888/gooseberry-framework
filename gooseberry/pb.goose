// The wire format of Protocol Buffers, for the code that protogen.goose writes.
//
// Fields may come in any order and more than once, and a Goose struct is built
// in one go. So a decoder asks for its fields one after another, and each time
// the message is searched from the start.
namespace gooseberry_pb;

import std;
import binary;

const VARINT = 0;
const I64 = 1;
const LEN = 2;
const I32 = 5;

struct Field { number: i64, wire: i64, raw: u64, data: const u8[:] } // raw: a number's bits

fn malformed<W>(why: W) { gooseberry::fail_rpc(13, str("malformed message: ", why)); }

// Calls the block with every field of this number.
fn each<Data, Use>(data: Data, number: i64) {
    var at = 0;
    while at < data.len {
        let key, n = read_varint(data, at);
        if key >> 3 == 0 || key > 4294967295 { malformed("bad key"); }
        at += n;
        let wire = (key & 7) as! i64;
        var raw: u64 = 0;
        var start = at;
        if wire == VARINT {
            let v, size = read_varint(data, at);
            raw = v;
            at += size;
        } else if wire == I64 {
            let v, whole = binary::read_u64le(data, at);
            if !whole { malformed("cut off"); }
            raw = v;
            at += 8;
        } else if wire == I32 {
            let v, whole = binary::read_u32le(data, at);
            if !whole { malformed("cut off"); }
            raw = v;
            at += 4;
        } else if wire == LEN {
            let v, size = read_varint(data, at);
            at += size;
            if v > (data.len - at) as! u64 { malformed("cut off"); }
            start = at;
            at += v as! i64;
        } else { malformed("unknown wire type"); }
        if (key >> 3) as! i64 == number { Use(Field { number: number, wire: wire, raw: raw, data: data[start..at] }); }
    }
}

// Bits beyond the 64th are dropped, as protobuf does.
fn read_varint<Data>(data: Data, at: i64) -> u64, i64 {
    var v: u64 = 0;
    for i in 10 {
        if at + i >= data.len { malformed("cut off"); }
        let b = data[at + i];
        v |= (b & 127) as u64 << (7 * i);
        if b < 128 { return v, i + 1; }
    }
    malformed("number too long");
}

// ---- reading ------------------------------------------------------------------------

fn has<Data>(data: Data, number: i64) -> bool {
    var found = false;
    each(data, number) { found = true; };
    return found;
}

// The bits of a number as its type.
fn to_int32(v: u64) -> i32 { v as! i32 }
fn to_int64(v: u64) -> i64 { v as! i64 }
fn to_uint32(v: u64) -> u32 { v as! u32 }
fn to_uint64(v: u64) -> u64 { v }
fn to_sint32(v: u64) -> i32 { let u = v as! u32; return (u >> 1) as! i32 ^ -((u & 1) as! i32); }
fn to_sint64(v: u64) -> i64 { (v >> 1) as! i64 ^ -((v & 1) as! i64) }
fn to_bool(v: u64) -> bool { v != 0 }
fn to_float(v: u64) -> f32 { binary::f32_of_bits(v as! u32) }
fn to_double(v: u64) -> f64 { binary::f64_of_bits(v) }

fn number<T, To, Data>(data: Data, number: i64, wire: i64) -> T {
    var raw: u64 = 0; // the last one counts
    each(data, number) { if it.wire == wire { raw = it.raw; } };
    return To(raw);
}

// Repeated numbers, one by one or packed.
fn numbers<T, To, Data>(data: Data, number: i64, wire: i64) -> T[>..] {
    var out: T[>..] = [];
    each(data, number) { f =>
        if f.wire == wire { out.push(To(f.raw)); }
        else if f.wire == LEN {
            var at = 0;
            while at < f.data.len {
                if wire == VARINT {
                    let v, size = read_varint(f.data, at);
                    out.push(To(v));
                    at += size;
                } else if wire == I64 {
                    let v, ok = binary::read_u64le(f.data, at);
                    if !ok { malformed("cut off"); }
                    out.push(To(v));
                    at += 8;
                } else {
                    let v, ok = binary::read_u32le(f.data, at);
                    if !ok { malformed("cut off"); }
                    out.push(To(v));
                    at += 4;
                }
            }
        }
    };
    return out;
}

fn bytes<Data>(data: Data, number: i64) -> const u8[:] {
    var found: const u8[:] = data[..0];
    each(data, number) { if it.wire == LEN { found = it.data; } };
    return found;
}

fn text<Data>(data: Data, number: i64) -> const u8[:] { valid(bytes(data, number)) }

fn valid<S>(s: S) -> const u8[:] {
    if !gooseberry_ws::valid_utf8(s) { malformed("a string is not UTF-8"); }
    return s;
}

fn byte_list<Data>(data: Data, number: i64) -> u8[][>..] {
    var out: u8[][>..] = [];
    each(data, number) { if it.wire == LEN { out.push(it.data); } };
    return out;
}

fn text_list<Data>(data: Data, number: i64) -> u8[][>..] {
    var out: u8[][>..] = [];
    each(data, number) { if it.wire == LEN { out.push(valid(it.data)); } };
    return out;
}

// A message inside this one. If it comes in parts, they are merged, for which
// it is enough to join them.
fn message<Data>(data: Data, number: i64) -> u8[>..] {
    var out: u8[>..] = [];
    each(data, number) { if it.wire == LEN { out.append(it.data); } };
    return out;
}

// ---- writing ------------------------------------------------------------------------

fn from(v: i32) -> u64 { v as! u64 }
fn from(v: i64) -> u64 { v as! u64 }
fn from(v: u32) -> u64 { v }
fn from(v: u64) -> u64 { v }
fn from(v: bool) -> u64 { if v { 1 } else { 0 } }
fn from(v: f32) -> u64 { binary::bits_of_f32(v) }
fn from(v: f64) -> u64 { binary::bits_of_f64(v) }
fn from_fixed(v: i32) -> u64 { v as! u32 }
fn zigzag(v: i32) -> u64 { (v << 1 ^ v >> 31) as! u32 }
fn zigzag(v: i64) -> u64 { (v << 1 ^ v >> 63) as! u64 }

fn put_varint(out: u8[>..]&, number: u64) {
    var v = number;
    while v > 127 {
        out.push((v & 127) as! u8 | 128);
        v = v >> 7;
    }
    out.push(v as! u8);
}

fn put_raw(out: u8[>..]&, wire: i64, raw: u64) {
    if wire == VARINT { put_varint(out, raw); }
    else if wire == I64 { binary::write_u64le(out, raw); }
    else { binary::write_u32le(out, raw as! u32); }
}

fn put_key(out: u8[>..]&, number: i64, wire: i64) { put_varint(out, (number << 3 | wire) as! u64); }

// Zero is what a missing field means, so it is only written if `present` says so.
fn put_number(out: u8[>..]&, number: i64, wire: i64, raw: u64, present: bool) {
    if raw == 0 && !present { return; }
    put_key(out, number, wire);
    put_raw(out, wire, raw);
}

fn put_bytes(out: u8[>..]&, number: i64, s: const u8[:], present: bool) {
    if s.len == 0 && !present { return; }
    put_key(out, number, LEN);
    put_varint(out, s.len as! u64);
    out.append(s);
}
