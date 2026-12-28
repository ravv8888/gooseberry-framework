// TLS, HTTP/2 and HTTP/3 for gooseberry. Needs OpenSSL 3.0 or newer.
//
//     gooseberry::secure(gooseberry_tls::load("cert.pem", "key.pem"));
//     routes::serve(cfg);
//
// The port then speaks HTTP/1.1 (WebSockets included) and HTTP/2 over TCP and
// HTTP/3 over UDP. Handlers don't change.
namespace gooseberry_tls;

import std;

extern fn gooseberry_tls_c::load(cert: const u8[:], key: const u8[:], http3: bool, error: u8[>..]&) -> u64 = "gooseberry_tls_load";

// Reads a certificate chain and its private key, both PEM files. Ends the
// program if that fails. http3: false leaves the UDP port alone.
fn load(cert: const u8[:], key: const u8[:], http3: bool = true) -> u64 {
    var error: u8[>..] = [];
    let handle = gooseberry_tls_c::load(cert, key, http3, error);
    if handle == 0 { abort(str("gooseberry_tls: ", error)); }
    return handle;
}
