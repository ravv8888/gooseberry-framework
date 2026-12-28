// The server that tests/test_grpc.py drives.
import gooseberry from "../../gooseberry";
import gooseberry_tls from "../../gooseberry_tls";
import std;
import os;
import routes;
import routes_workers;

fn main() {
    let a = args();
    let port, _ = parse_int(a[1]);
    let workers, _ = parse_int(a[2]);
    gooseberry::secure(gooseberry_tls::load(a[3], a[4]));
    let cfg = gooseberry::Config { port: port as i32, workers: workers, max_body: 3000000, log: false, .. };
    if workers == 0 { routes::serve(cfg); } else { routes_workers::serve(cfg); }
}
