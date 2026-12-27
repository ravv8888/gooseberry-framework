// Makes Goose of Protocol Buffers: a struct per message, with encode() and a
// decode_...(), and the constants of enums. routegen.goose runs it for the .proto
// files under grpc/; by hand:
//
//     goose gooseberry/protogen_main.goose -- some.proto some_pb.goose
//
// Of proto3 it knows all but groups, extensions and messages that contain
// themselves. What a field becomes:
//
//   string, bytes          u8[]
//   int32, sint64, ...     i32, i64, u32, u64, f32, f64, bool
//   an enum                i32, with constants COLOR_RED
//   repeated T             T[]
//   map<K, V>              an array of structs with key and value
//   a message, optional,   the plain type, and has_... that tells whether it
//   a member of a oneof    is there. A value that isn't zero is sent anyway.
namespace protogen;

import std;
import os;

struct Message { name: u8[..120], full: u8[..200], state: i64 } // name in Goose
struct Enum { name: u8[..120], full: u8[..200] }
struct Constant { of: i64, name: u8[..160], value: i64 }
struct Field {
    of:       i64,       // the message
    name:     u8[..64],
    number:   i64,
    kind:     u8[..200], // as written: "int32" or a message's or enum's name
    scope:    u8[..200], // where that name is to be looked up
    repeated: bool,
    presence: bool,
    message:  i64,       // what kind refers to, or -1; EXTERNAL for a google type
    is_enum:  bool,
}
struct Method {
    service:    u8[..200], name: u8[..100], input: u8[..200], output: u8[..200], scope: u8[..200],
    in_type:    u8[..200], out_type: u8[..200], // in Goose, with namespace
    streams_in: bool, streams_out: bool,
}

const EXTERNAL = -2;

root struct Proto {
    path:      u8[..300]     = "",
    ns:        u8[..80]      = "",
    package:   u8[..120]     = "",
    messages:  Message[>..]  = [],
    enums:     Enum[>..]     = [],
    constants: Constant[>..] = [],
    fields:    Field[>..]    = [],
    methods:   Method[>..]   = [],
}

// ---- reading: words and signs -------------------------------------------------------------

struct Lexer { path: const u8[:], s: const u8[:], at: i64, token: const u8[:], line: i64 }

fn die(msg: const u8[:]) { write_stderr(str("protogen: ", msg, "\n")); exit(1); }
fn wrong(x: Lexer&, msg: const u8[:]) { die(str(x.path, ":", x.line, ": ", msg)); }

fn is_word(c: u8) -> bool { ascii::is_alnum(c) || c == '_' || c == '.' }

// Moves to the next token; "" is the end.
fn next(x: Lexer&) {
    let s = x.s;
    loop {
        while x.at < s.len && s[x.at] <= ' ' { if s[x.at] == '\n' { x.line++; } x.at++; }
        if starts_with(s[x.at..], "//") { while x.at < s.len && s[x.at] != '\n' { x.at++; } }
        else if starts_with(s[x.at..], "/*") {
            let n = find(s[x.at..], "*/");
            if n < 0 { wrong(x, "a comment has no end"); }
            for c in s[x.at..x.at + n] { if c == '\n' { x.line++; } }
            x.at += n + 2;
        } else { break; }
    }
    let start = x.at;
    if start == s.len { x.token = s[start..]; return; }
    let c = s[start];
    x.at++;
    if c == '"' || c == '\'' {
        while x.at < s.len && s[x.at] != c { if s[x.at] == '\\' { x.at++; } x.at++; }
        if x.at >= s.len { wrong(x, "a string has no end"); }
        x.at++;
    } else if is_word(c) || (c == '-' && x.at < s.len && is_word(s[x.at])) {
        while x.at < s.len && is_word(s[x.at]) { x.at++; }
    }
    x.token = s[start..x.at];
}

fn accept(x: Lexer&, t: const u8[:]) -> bool {
    if x.token != t { return false; }
    next(x);
    return true;
}
fn expect(x: Lexer&, t: const u8[:]) { if !accept(x, t) { wrong(x, str("expected '", t, "', found '", x.token, "'")); } }

fn word(x: Lexer&) -> u8[..200] {
    if x.token.len == 0 || !is_word(x.token[0]) || x.token.len > 100 { wrong(x, str("expected a name, found '", x.token, "'")); }
    let w: u8[..200] = x.token;
    next(x);
    return w;
}

fn integer(x: Lexer&) -> i64 {
    let negative = x.token.len > 0 && x.token[0] == '-';
    let digits = if negative { x.token[1..] } else { x.token };
    let hex = starts_with(digits, "0x") || starts_with(digits, "0X");
    let base = if hex { 16 } else if digits.len > 1 && digits[0] == '0' { 8 } else { 10 };
    let v, ok = parse_int(digits[if hex { 2 } else { 0 }..], base);
    if !ok { wrong(x, str("expected a number, found '", x.token, "'")); }
    next(x);
    return if negative { -v } else { v };
}

// Skips to the end of a statement or of its { block }.
fn skip_statement(x: Lexer&) {
    var depth = 0;
    loop {
        if x.token.len == 0 { wrong(x, "unexpected end"); }
        if x.token == "{" { depth++; }
        if x.token == "}" { depth--; }
        let end = depth == 0 && (x.token == ";" || x.token == "}");
        next(x);
        if end { return; }
    }
}

// [deprecated = true, ...]
fn skip_options(x: Lexer&) {
    if !accept(x, "[") { return; }
    var depth = 1;
    while depth > 0 {
        if x.token.len == 0 { wrong(x, "unexpected end"); }
        if x.token == "[" { depth++; }
        if x.token == "]" { depth--; }
        next(x);
    }
}

// ---- reading: definitions -------------------------------------------------------------------

fn join(a: const u8[:], b: const u8[:], by: u8) -> u8[>..] { if a.len > 0 { joined(a, b, by) } else { str(b) } }

fn parse(p: Proto&, path: const u8[:], source: const u8[:]) {
    var x = Lexer { path: path, s: source, at: 0, token: source[..0], line: 1 };
    next(x);
    var proto3 = false;
    while x.token.len > 0 {
        if accept(x, ";") {}
        else if accept(x, "syntax") {
            expect(x, "=");
            if x.token != "\"proto3\"" && x.token != "'proto3'" { wrong(x, "only syntax = \"proto3\" is supported"); }
            proto3 = true;
            next(x);
            expect(x, ";");
        } else if accept(x, "package") {
            p.package = word(x);
            expect(x, ";");
        } else if accept(x, "import") {
            if !accept(x, "public") { accept(x, "weak"); }
            next(x); // the files of a directory are read together, and google's are known
            expect(x, ";");
        } else if x.token == "option" { skip_statement(x); }
        else if !proto3 { wrong(x, "the file must begin with syntax = \"proto3\";"); }
        else if accept(x, "message") { parse_message(p, x, -1); }
        else if accept(x, "enum") { parse_enum(p, x, p.package, ""); }
        else if accept(x, "service") { parse_service(p, x); }
        else { wrong(x, str("'", x.token, "' is not supported here")); }
    }
}

fn add_message(p: Proto&, scope: const u8[:], outer: const u8[:], name: const u8[:]) -> i64 {
    p.messages.push(Message { name: join(outer, name, '_'), full: join(scope, name, '.'), state: 0 });
    return p.messages.len - 1;
}

// `parent` is the message around it, or -1.
recursive fn parse_message(p: Proto&, x: Lexer&, parent: i64) {
    let scope: u8[..200] = if parent < 0 { p.package[..] } else { p.messages[parent].full[..] };
    let outer: u8[..120] = if parent < 0 { "" } else { p.messages[parent].name[..] };
    let name = word(x);
    let of = add_message(p, scope, outer, name);
    let full:  u8[..200] = join(scope, name, '.');
    let goose: u8[..120] = join(outer, name, '_');
    expect(x, "{");
    while !accept(x, "}") {
        if accept(x, ";") {}
        else if accept(x, "message") { parse_message(p, x, of); }
        else if accept(x, "enum") { parse_enum(p, x, full, goose); }
        else if x.token == "option" || x.token == "reserved" { skip_statement(x); }
        else if accept(x, "oneof") {
            word(x);
            expect(x, "{");
            while !accept(x, "}") { if x.token == "option" { skip_statement(x); } else { parse_field(p, x, of, full, goose, false, true); } }
        }
        else if accept(x, "repeated") { parse_field(p, x, of, full, goose, true, false); }
        else if accept(x, "optional") { parse_field(p, x, of, full, goose, false, true); }
        else if x.token == "extensions" || x.token == "group" || x.token == "extend" || x.token == "required" {
            wrong(x, str("'", x.token, "' is not supported"));
        }
        else { parse_field(p, x, of, full, goose, false, false); }
    }
}

fn parse_field(p: Proto&, x: Lexer&, of: i64, full: const u8[:], goose: const u8[:], repeated: bool, presence: bool) {
    var f = Field {
        of: of, name: "", number: 0, kind: "", scope: full, repeated: repeated, presence: presence, message: -1, is_enum: false,
    };
    if accept(x, "map") {
        expect(x, "<");
        let key = word(x);
        expect(x, ",");
        let value = word(x);
        expect(x, ">");
        // On the wire a map is a list of such messages.
        let entry = str(x.token, "_entry");
        let m = add_message(p, full, goose, entry);
        var k = f;
        k.of = m;
        k.name = "key";
        k.number = 1;
        k.kind = key;
        p.fields.push(k);
        k.name = "value";
        k.number = 2;
        k.kind = value;
        p.fields.push(k);
        f.kind = entry;
        f.repeated = true;
    } else { f.kind = word(x); }
    let name = word(x);
    if name.len > 60 { wrong(x, "the field's name is too long"); }
    f.name = name;
    expect(x, "=");
    f.number = integer(x);
    if f.number < 1 || f.number > 536870911 { wrong(x, "bad field number"); }
    for g in p.fields {
        if g.of == of && (g.number == f.number || g.name == f.name) { wrong(x, str("field ", f.name, " repeats a name or number")); }
    }
    skip_options(x);
    expect(x, ";");
    p.fields.push(f);
}

fn parse_enum(p: Proto&, x: Lexer&, scope: const u8[:], outer: const u8[:]) {
    let name = word(x);
    p.enums.push(Enum { name: join(outer, name, '_'), full: join(scope, name, '.') });
    expect(x, "{");
    while !accept(x, "}") {
        if accept(x, ";") {}
        else if x.token == "option" || x.token == "reserved" { skip_statement(x); }
        else {
            let c = word(x);
            expect(x, "=");
            let value = integer(x);
            skip_options(x);
            expect(x, ";");
            p.constants.push(Constant { of: p.enums.len - 1, name: join(outer, c, '_'), value: value });
        }
    }
}

fn parse_service(p: Proto&, x: Lexer&) {
    let service: u8[..200] = join(p.package, word(x), '.');
    expect(x, "{");
    while !accept(x, "}") {
        if accept(x, ";") {}
        else if x.token == "option" { skip_statement(x); }
        else {
            expect(x, "rpc");
            var m = Method {
                service:    service, name: word(x), input: "", output: "", scope: p.package, in_type: "", out_type: "",
                streams_in: false, streams_out: false,
            };
            expect(x, "(");
            m.streams_in = accept(x, "stream");
            m.input = word(x);
            expect(x, ")");
            expect(x, "returns");
            expect(x, "(");
            m.streams_out = accept(x, "stream");
            m.output = word(x);
            expect(x, ")");
            if x.token == "{" { skip_statement(x); } else { expect(x, ";"); }
            p.methods.push(m);
        }
    }
}

// ---- names -------------------------------------------------------------------------------------

struct Known { full: u8[..200], goose: u8[..200], is_enum: bool } // goose: with namespace

const GOOGLE = [
    "Timestamp", "Duration", "Empty", "DoubleValue", "FloatValue", "Int64Value", "UInt64Value", "Int32Value", "UInt32Value",
    "BoolValue", "StringValue", "BytesValue",
];

fn add_google(known: Known[>..]&) {
    for g in GOOGLE { known.push(Known { full: str("google.protobuf.", g), goose: str("google_pb::", g), is_enum: false }); }
}

// Makes p's types known to it and to the other files of the directory.
fn announce(p: Proto&, known: Known[>..]&) {
    fn add(full: const u8[:], name: const u8[:], is_enum: bool) {
        for k in known { if k.full == full { die(str(p.path, ": ", full, " is defined twice")); } }
        known.push(Known { full: full, goose: str(p.ns, "::", name), is_enum: is_enum });
    }
    for m in p.messages { add(m.full, m.name, false); }
    for e in p.enums { add(e.full, e.name, true); }
}

// Finds a type as protobuf does, from the innermost scope outwards.
fn resolve(p: Proto&, known: Known[:], name: const u8[:], scope: const u8[:]) -> Known {
    if name.len > 0 && name[0] == '.' { for k in known { if k.full == name[1..] { return k; } } }
    var s: u8[..200] = scope;
    loop {
        let full = join(s, name, '.');
        for k in known { if k.full == full { return k; } }
        if s.len == 0 { die(str(p.path, ": unknown type ", name)); }
        let dot = rfind(s, ".");
        s.resize(max(dot, 0));
    }
}

const SCALARS = [
    "int32", "int64", "uint32", "uint64", "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64", "bool", "float", "double",
    "string", "bytes",
];

fn is_scalar(kind: const u8[:]) -> bool { for s in SCALARS { if s == kind { return true; } } return false; }

fn goose_scalar(kind: const u8[:]) -> const u8[:] {
    return if kind == "int32" || kind == "sint32" || kind == "sfixed32" { "i32" }
        else if kind == "int64" || kind == "sint64" || kind == "sfixed64" { "i64" }
        else if kind == "uint32" || kind == "fixed32" { "u32" }
        else if kind == "uint64" || kind == "fixed64" { "u64" }
        else if kind == "bool" { "bool" } else if kind == "float" { "f32" } else if kind == "double" { "f64" } else { "u8[]" };
}

fn wire(kind: const u8[:]) -> i64 {
    return if kind == "fixed64" || kind == "sfixed64" || kind == "double" { 1 }
        else if kind == "fixed32" || kind == "sfixed32" || kind == "float" { 5 } else { 0 };
}

// The function in pb.goose that gives a number its type.
fn reader(kind: const u8[:]) -> const u8[:] {
    return if kind == "int32" || kind == "sfixed32" { "to_int32" } else if kind == "int64" || kind == "sfixed64" { "to_int64" }
        else if kind == "uint32" || kind == "fixed32" { "to_uint32" } else if kind == "uint64" || kind == "fixed64" { "to_uint64" }
        else if kind == "sint32" { "to_sint32" } else if kind == "sint64" { "to_sint64" }
        else if kind == "bool" { "to_bool" } else if kind == "float" { "to_float" } else { "to_double" };
}

fn writer(kind: const u8[:]) -> const u8[:] {
    return if kind == "sint32" || kind == "sint64" { "zigzag" } else if kind == "sfixed32" { "from_fixed" } else { "from" };
}

const KEYWORDS = [
    "import", "namespace", "struct", "enum", "type", "fn", "thread_fn", "export", "simd", "recursive", "let", "var", "extern", "const",
    "pad", "reusable", "if", "else", "while", "for", "in", "loop", "block", "guard", "defer", "match", "return", "break", "continue",
    "as", "true", "false", "null", "self", "bool", "varint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64",
];

// A name that Goose keeps for itself gets a '_'.
fn safe(name: const u8[:]) -> u8[>..] {
    for k in KEYWORDS { if k == name { return str(name, "_"); } }
    return str(name);
}

fn is_upper(c: u8) -> bool { c >= 'A' && c <= 'Z' }
fn is_lower(c: u8) -> bool { c >= 'a' && c <= 'z' }

// "GetHTTPNote" to "get_http_note".
fn snake(name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    for c, i in name {
        let upper = is_upper(c);
        if upper && i > 0 && name[i - 1] != '_' && (!is_upper(name[i - 1]) || (i + 1 < name.len && is_lower(name[i + 1]))) {
            out.push('_');
        }
        out.push(if upper { c + 32 } else { c });
    }
    return safe(out);
}

// ---- writing --------------------------------------------------------------------------------------

// "notes_pb::Note" within notes_pb is "Note".
fn local(p: Proto&, goose: const u8[:]) -> const u8[:] {
    return if starts_with(goose, str(p.ns, "::")) { goose[p.ns.len + 2..] } else { goose };
}

// "other_pb::Note" to "other_pb::decode_Note".
fn decoder(goose: const u8[:]) -> u8[>..] {
    let at = rfind(goose, "::");
    return if at < 0 { str("decode_", goose) } else { str(goose[..at + 2], "decode_", goose[at + 2..]) };
}

// Finds what all names refer to, and refuses messages that contain themselves.
fn link(p: Proto&, known: Known[:]) {
    for &f in p.fields {
        if is_scalar(f.kind) { continue; }
        let k = resolve(p, known, f.kind, f.scope);
        f.is_enum = k.is_enum;
        f.message = EXTERNAL;
        for m, i in p.messages { if k.goose == str(p.ns, "::", m.name) { f.message = i; } }
        f.kind = k.goose;
        if !f.is_enum && !f.repeated { f.presence = true; }
    }
    for i in p.messages.len { visit(p, i); }
    for &m in p.methods {
        let i = resolve(p, known, m.input, m.scope);
        let o = resolve(p, known, m.output, m.scope);
        m.in_type = i.goose;
        m.out_type = o.goose;
        for &n in p.methods { if m.name != n.name && snake(m.name) == snake(n.name) { die(str(p.path, ": ", m.name, " and ", n.name, " have one name in Goose")); } }
    }
    for &m, i in p.methods {
        for &n in p.methods[..i] { if m.name == n.name { die(str(p.path, ": two services have a method ", m.name, "; give them files of their own")); } }
    }
}

recursive fn visit(p: Proto&, i: i64) {
    if p.messages[i].state == 2 { return; }
    if p.messages[i].state == 1 { die(str(p.path, ": message ", p.messages[i].name, " contains itself, which is not supported")); }
    p.messages[i].state = 1;
    for k in p.fields.len { if p.fields[k].of == i && p.fields[k].message >= 0 && !p.fields[k].is_enum { visit(p, p.fields[k].message); } }
    p.messages[i].state = 2;
}

fn write_goose(out: u8[>..]&, p: Proto&, imports: const u8[:], in_gooseberry: bool) {
    let slash = rfind(p.path, "/");
    format(out, "// Generated by gooseberry/protogen.goose from ", p.path[slash + 1..], ". Do not edit.\nnamespace ", p.ns, ";\n\n");
    if !in_gooseberry { out.append("import gooseberry;\n"); }
    format(out, imports);
    if out[out.len - 2] != '\n' { out.push('\n'); }
    for e, i in p.enums {
        format(out, "// enum ", e.full, "\n");
        for c in p.constants { if c.of == i { format(out, "const ", safe(c.name), " = ", c.value, ";\n"); } }
        out.push('\n');
    }
    for m, i in p.messages {
        format(out, "struct ", m.name, " {\n");
        for f in p.fields {
            if f.of != i { continue; }
            let name = safe(f.name);
            let kind = local(p, f.kind);
            let t = if f.is_enum { "i32" } else if f.message == -1 { goose_scalar(f.kind) } else { kind };
            if f.repeated { format(out, "    ", name, ": ", t, "[] = [],\n"); continue; }
            format(out, "    ", name, ": ", t, " = ");
            if t == "u8[]" { out.append("\"\""); } else if t == "bool" { out.append("false"); }
            else if t == "f32" || t == "f64" { out.append("0.0"); } else if !f.is_enum && f.message != -1 { format(out, t, " { .. }"); }
            else { out.push('0'); }
            out.append(",\n");
            if f.presence { format(out, "    has_", f.name, ": bool = false,\n"); }
        }
        out.append("}\n\n");
        write_encoder(out, p, i);
        write_decoder(out, p, i);
    }
}

// Whether p has a field of a type from the namespace `ns`.
fn uses(p: Proto&, ns: const u8[:]) -> bool {
    for f in p.fields { if f.message == EXTERNAL && !f.is_enum && starts_with(f.kind, str(ns, "::")) { return true; } }
    return false;
}

fn write_encoder(out: u8[>..]&, p: Proto&, i: i64) {
    format(out, "fn encode(m: ", p.messages[i].name, "&, out: u8[>..]&) {\n");
    for f in p.fields {
        if f.of != i { continue; }
        let name = safe(f.name);
        let has = if f.presence { str("m.has_", f.name) } else { str("false") };
        let kind = if f.is_enum { "int32" } else { f.kind[..] };
        let message = f.message != -1 && !f.is_enum;
        if message && f.repeated {
            format(out, "    for x in m.", name, " {\n        var part: u8[>..] = [];\n        x.encode(part);\n        gooseberry_pb::put_bytes(out, ", f.number, ", part, true);\n    }\n");
        } else if message {
            format(out, "    {\n        var part: u8[>..] = [];\n        m.", name, ".encode(part);\n        gooseberry_pb::put_bytes(out, ", f.number, ", part, ", has, ");\n    }\n");
        } else if kind == "string" || kind == "bytes" {
            if f.repeated { format(out, "    for x in m.", name, " { gooseberry_pb::put_bytes(out, ", f.number, ", x, true); }\n"); }
            else { format(out, "    gooseberry_pb::put_bytes(out, ", f.number, ", m.", name, ", ", has, ");\n"); }
        } else if f.repeated {
            format(out, "    {\n        var packed: u8[>..] = [];\n        for x in m.", name, " { gooseberry_pb::put_raw(packed, ", wire(kind), ", gooseberry_pb::", writer(kind),
                   "(x)); }\n        gooseberry_pb::put_bytes(out, ", f.number, ", packed, false);\n    }\n");
        } else {
            format(out, "    gooseberry_pb::put_number(out, ", f.number, ", ", wire(kind), ", gooseberry_pb::", writer(kind), "(m.", name, "), ", has, ");\n");
        }
    }
    out.append("}\n\n");
}

fn write_decoder(out: u8[>..]&, p: Proto&, i: i64) {
    let name = str(p.messages[i].name);
    var lists: u8[>..] = [];
    format(out, "fn decode_", name, "<Data>(data: Data) -> ", name, " {\n    return ", name, " {\n");
    for f in p.fields {
        if f.of != i { continue; }
        let kind = if f.is_enum { "int32" } else { f.kind[..] };
        format(out, "        ", safe(f.name), ": ");
        if f.message != -1 && !f.is_enum {
            let t = local(p, f.kind);
            if f.repeated {
                format(out, "list_", name, "_", f.name, "(data)");
                format(lists, "fn list_", name, "_", f.name, "<Data>(data: Data) -> ", t, "[>..] {\n    var out: ", t, "[>..] = [];\n    gooseberry_pb::each(data, ",
                       f.number, ") { if it.wire == gooseberry_pb::LEN { out.push(", decoder(t), "(it.data)); } };\n    return out;\n}\n\n");
            } else { format(out, decoder(t), "(gooseberry_pb::message(data, ", f.number, "))"); }
        } else if kind == "string" || kind == "bytes" {
            format(out, "gooseberry_pb::", if kind == "string" { "text" } else { if f.repeated { "byte" } else { "bytes" } }, if f.repeated { "_list" } else { "" }, "(data, ", f.number, ")");
        } else {
            format(out, "gooseberry_pb::", if f.repeated { "numbers" } else { "number" }, "<", goose_scalar(kind), ">(data, ", f.number, ", ", wire(kind), ", gooseberry_pb::", reader(kind), ")");
        }
        out.append(",\n");
        if f.presence { format(out, "        has_", f.name, ": gooseberry_pb::has(data, ", f.number, "),\n"); }
    }
    format(out, "    };\n}\n\n", lists);
}

fn joined(a: const u8[:], b: const u8[:], by: u8) -> u8[>..] {
    var out: u8[>..] = [];
    out.append(a);
    out.push(by);
    out.append(b);
    return out;
}
