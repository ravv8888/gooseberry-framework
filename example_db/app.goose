// Notes in a database. DATABASE_URL says where, PORT which port to serve.
//
// For MySQL or MariaDB write gooseberry_mysql in place of gooseberry_pg.
import gooseberry from "../gooseberry";
import gooseberry_pg from "../gooseberry_pg";
import gooseberry.db;
import std;
import os;
import routes;
import store;

fn main() {
    var url:  u8[>..] = [];
    var port: u8[>..] = [];
    if !env("DATABASE_URL", url) { abort("set DATABASE_URL, e.g. postgres://user:password@localhost/notes"); }
    if !env("PORT", port) { port.append("8080"); }
    let p, ok = parse_int(port);
    guard ok && p > 0 && p < 65536 else { abort("bad PORT"); }

    db::connect(gooseberry_pg::driver(), url);
    db::setup() { store::notes.create(); };
    routes::serve(gooseberry::Config { port: p as i32, .. });
}
