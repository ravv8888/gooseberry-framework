import gooseberry from "../gooseberry";
import std;
import os;
import routes;

// PORT and HOST come from the environment.
fn main() {
    var port: u8[>..] = [];
    var host: u8[>..] = [];
    if !env("PORT", port) { port.append("8080"); }
    if !env("HOST", host) { host.append("127.0.0.1"); }
    let p, ok = parse_int(port);
    guard ok && p > 0 && p < 65536 && host.len < 64 else { abort("bad PORT or HOST"); }
    routes::serve(gooseberry::Config { port: p as i32, host: host, .. });
}
