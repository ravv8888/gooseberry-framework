// Requests and responses of HTTP/2 and HTTP/3, in the form of secure.h. The C
// libraries have parsed the frames and refused malformed fields.
namespace gooseberry_fields;

import std;

fn parse(input: const u8[:], req: gooseberry::Req&) -> gooseberry_http::Parsed {
    fn refuse(status: i64, why: const u8[:]) -> gooseberry_http::Parsed {
        gooseberry_http::Parsed { status: status, error: why, .. }
    }
    fn number(at: i64) -> i64 {
        let b = input[at..at + 4];
        return b[0] | (b[1] as i64) << 8 | (b[2] as i64) << 16 | (b[3] as i64) << 24;
    }
    var target:    const u8[:] = input[..0];
    var authority: const u8[:] = input[..0];
    var host:      const u8[:] = input[..0];
    var crowded = false;
    var at = 0;
    loop {
        let name_len = number(at);
        let value_len = number(at + 4);
        let name = input[at + 8..at + 8 + name_len];
        let value = input[at + 8 + name_len..at + 8 + name_len + value_len];
        at += 8 + name_len + value_len;
        if name.len == 0 { break; }
        if name == ":version" { req.version = value; }
        else if name == ":method" { req.method = value; }
        else if name == ":path" { target = value; }
        else if name == ":authority" { authority = value; }
        else if name[0] == ':' {}
        else if name == "host" { host = value; }
        else if req.headers.len + 1 < req.headers.cap { req.headers.push(gooseberry::Header { name: name, value: value }); }
        else { crowded = true; }
    }
    req.body = input[at..];
    req.keep_alive = true;
    if crowded { return refuse(431, "too many headers"); }
    guard gooseberry_http::is_token(req.method) else { return refuse(400, "bad method"); }
    guard gooseberry_http::is_target(target) else { return refuse(400, "bad request target"); }
    // Two names for the server that differ are an attack on something.
    if authority.len > 0 && host.len > 0 && authority != host { return refuse(400, "Host and :authority differ"); }
    req.headers.push(gooseberry::Header { name: "host", value: if authority.len > 0 { authority } else { host } });
    return gooseberry_http::locate(req, target);
}

fn put(out: u8[>..]&, name: const u8[:], value: const u8[:]) {
    for n in [name.len, value.len] { for i in 4 { out.push((n >> (i * 8) & 255) as! u8); } }
    out.append(name);
    out.append(value);
}

fn write(out: u8[>..]&, res: gooseberry::Res&) {
    put(out, ":status", str(res.status));
    var date: u8[>..] = [];
    gooseberry_net::date(date);
    put(out, "date", date);
    each_split(res.head, "\r\n") {
        let name, value, ok = split_once(it, ':');
        if ok {
            var lower: u8[>..] = [];
            lower.append(name);
            to_lower(lower);
            // These speak of an HTTP/1 connection, and are forbidden here.
            let hop = lower == "connection" || lower == "keep-alive" || lower == "upgrade" || lower == "transfer-encoding";
            if !hop { put(out, lower, trim(value)); }
        }
    };
    if gooseberry_net::h3_port() > 0 { put(out, "alt-svc", str("h3=\":", gooseberry_net::h3_port(), "\"; ma=86400")); }
    if !gooseberry::bodiless(res) {
        put(out, "content-type", res.content_type);
        put(out, "content-length", str(res.body.len - res.start));
    }
}
