// The same routes over HTTPS: HTTP/1.1, HTTP/2 and HTTP/3 on one port.
// PORT, HOST, CERT and KEY come from the environment.
import gooseberry from "../gooseberry";
import gooseberry_tls from "../gooseberry_tls";
import std;
import os;
import routes;

fn setting(name: const u8[:], fallback: const u8[:]) -> u8[>..] {
    var value: u8[>..] = [];
    if !env(name, value) { value.append(fallback); }
    return value;
}

fn main() {
    let port, ok = parse_int(setting("PORT", "8443"));
    let host = setting("HOST", "127.0.0.1");
    guard ok && port > 0 && port < 65536 && host.len < 64 else { abort("bad PORT or HOST"); }
    gooseberry::secure(gooseberry_tls::load(setting("CERT", "cert.pem"), setting("KEY", "key.pem")));
    routes::serve(gooseberry::Config { port: port as i32, host: host, .. });
}
