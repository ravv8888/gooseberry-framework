// Parsing HTTP/1.1 requests. Strict on purpose: whatever two servers could
// read differently (request smuggling) is refused.
namespace gooseberry_http;

import std;

struct gooseberry::Header { name: const u8[:], value: const u8[:] }
struct gooseberry::Param { name: const u8[:], value: const u8[:] }

// Everything in it is a view of the received bytes or of buf.
struct gooseberry::Req {
    method:       const u8[:],
    path:         const u8[:],         // as sent, without the query
    query_string: const u8[:],
    body:         const u8[:],
    version:      const u8[:],         // "HTTP/1.1"
    keep_alive:   bool,
    headers:      gooseberry::Header[..64],
    segments:     const u8[:][..32],   // the path split at '/', then decoded
    params:       gooseberry::Param[..8],
    buf:          u8[>..]&,            // decoded text
    net:          u64,                 // the loop it came from
    origins:      const u8[:],         // Config.origins
}

struct Parsed {
    need:    i64         = 0,     // > 0: incomplete; this many bytes are needed in all
    expects: bool        = false, // ... and the client waits for a "100 Continue"
    status:  i64         = 0,     // > 0: refused, with this status
    error:   const u8[:] = "",
    used:    i64         = 0,     // the length of the request
}

const MAX_HEAD = 16384;

fn parse(input: const u8[:], req: gooseberry::Req&, max_body: i64) -> Parsed {
    fn refuse(status: i64, why: const u8[:]) -> Parsed { Parsed { status: status, error: why, .. } }

    let head_len = find(input, "\r\n\r\n");
    if head_len > MAX_HEAD || (head_len < 0 && input.len > MAX_HEAD) { return refuse(431, "headers too large"); }
    if head_len < 0 { return Parsed { need: input.len + 1, .. }; }
    let line, fields, _ = split_once(input[..head_len], "\r\n");

    let method, rest, ok1 = split_once(line, ' ');
    let target, version, ok2 = split_once(rest, ' ');
    guard ok1 && ok2 && is_token(method) && version.len == 8 && starts_with(version, "HTTP/") else {
        return refuse(400, "bad request line");
    }
    guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return refuse(505, "HTTP version not supported"); }
    guard is_target(target) else {
        return refuse(400, "bad request target");
    }
    req.method = method;
    req.version = version;

    var length = -1;
    var hosts = 0;
    var expects = false;
    req.keep_alive = version == "HTTP/1.1";
    var left = fields;
    while left.len > 0 {
        let field, tail, _ = split_once(left, "\r\n");
        left = tail;
        let name, raw, ok = split_once(field, ':');
        // is_token also refuses a space before ':' and folded lines.
        guard ok && is_token(name) && (all(raw) { it >= ' ' && it != 127 || it == '\t' }) else {
            return refuse(400, "bad header");
        }
        guard req.headers.len < req.headers.cap else { return refuse(431, "too many headers"); }
        let value = trim(raw);
        req.headers.push(gooseberry::Header { name: name, value: value });
        if same_name(name, "content-length") {
            guard length < 0 && value.len > 0 && value.len <= 18 && (all(value) { ascii::is_digit(it) }) else {
                return refuse(400, "bad Content-Length");
            }
            let n, _ = parse_int(value);
            length = n;
        } else if same_name(name, "transfer-encoding") {
            return refuse(501, "Transfer-Encoding is not supported; send a Content-Length");
        } else if same_name(name, "host") { hosts++; }
        else if same_name(name, "expect") { expects = same_name(value, "100-continue"); }
        else if same_name(name, "connection") {
            each_split(value, ',') {
                if same_name(trim(it), "close") { req.keep_alive = false; }
            };
        }
    }
    if hosts > 1 || (hosts == 0 && version == "HTTP/1.1") { return refuse(400, "exactly one Host header is required"); }
    if length < 0 { length = 0; }
    if length > max_body { return refuse(413, "body too large"); }

    let start = head_len + 4;
    if input.len < start + length {
        return Parsed { need: start + length, expects: expects && input.len == start, .. };
    }
    req.body = input[start..start + length];

    let bad = locate(req, target);
    if bad.status > 0 { return bad; }
    return Parsed { used: start + length, .. };
}

// Sets the parts of req that come from the request's target, like "/a?b=c".
fn locate(req: gooseberry::Req&, target: const u8[:]) -> Parsed {
    let path, query, _ = split_once(target, '?');
    req.path = path;
    req.query_string = query;
    // "/a/b" and "/a/b/" are the segments a, b; "/" has none.
    var p = path[1..];
    while p.len > 0 {
        let raw, tail, _ = split_once(p, '/');
        p = tail;
        let seg, ok = unescape(req.buf, raw, false);
        guard ok && seg != "." && seg != ".." && !contains(seg, 0) else { return Parsed { status: 400, error: "bad path", .. }; }
        guard req.segments.len < req.segments.cap else { return Parsed { status: 414, error: "path too deep", .. }; }
        req.segments.push(seg);
    }
    return Parsed { .. };
}

// s with its %XX (and, in a query, '+') decoded, onto buf where that changes it.
fn unescape(buf: u8[>..]&, s: const u8[:], plus: bool) -> const u8[:], bool {
    if !(any(s) { it == '%' || (plus && it == '+') }) { return s, true; }
    let start = buf.len;
    var i = 0;
    while i < s.len {
        let c = s[i];
        if c == '%' {
            guard i + 2 < s.len else { return "", false; }
            let hi = ascii::hex_value(s[i + 1]);
            let lo = ascii::hex_value(s[i + 2]);
            guard hi >= 0 && lo >= 0 else { return "", false; }
            buf.push((hi * 16 + lo) as! u8);
            i += 3;
            continue;
        }
        buf.push(if plus && c == '+' { ' ' } else { c });
        i++;
    }
    return buf[start..], true;
}

// Whether two names are equal, ignoring ASCII case.
fn same_name(a: const u8[:], b: const u8[:]) -> bool {
    fn lower(c: u8) -> u8 { if c >= 'A' && c <= 'Z' { c + 32 } else { c } }
    if a.len != b.len { return false; }
    for c, i in a { if lower(c) != lower(b[i]) { return false; } }
    return true;
}

fn is_target(s: const u8[:]) -> bool { s.len > 0 && s[0] == '/' && all(s) { it > ' ' && it < 127 } }

fn is_token(s: const u8[:]) -> bool {
    s.len > 0 && all(s) { ascii::is_alnum(it) || contains("!#$%&'*+-.^_`|~", it) }
}

fn reason(status: i64) -> const u8[:] {
    match status {
        101 => "Switching Protocols", 200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
        301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified",
        307 => "Temporary Redirect", 308 => "Permanent Redirect",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
        405 => "Method Not Allowed", 409 => "Conflict", 413 => "Content Too Large", 414 => "URI Too Long",
        415 => "Unsupported Media Type", 422 => "Unprocessable Content", 426 => "Upgrade Required", 429 => "Too Many Requests",
        431 => "Request Header Fields Too Large", 500 => "Internal Server Error", 501 => "Not Implemented",
        503 => "Service Unavailable", 505 => "HTTP Version Not Supported",
        _ => "Status",
    }
}
