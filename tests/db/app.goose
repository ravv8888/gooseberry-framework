// The server that tests/test_db.py drives: port, workers, pg or mysql, URL, migrations.
import gooseberry from "../../gooseberry";
import gooseberry_pg from "../../gooseberry_pg";
import gooseberry_mysql from "../../gooseberry_mysql";
import gooseberry.db;
import std;
import os;
import routes;
import routes_workers;
import schema;

fn main() {
    let a = args();
    let port, _ = parse_int(a[1]);
    let workers, _ = parse_int(a[2]);
    db::connect(if a[3] == "pg" { gooseberry_pg::driver() } else { gooseberry_mysql::driver() }, a[4]);
    db::setup() {
        db::migrate(a[5]);
        schema::items.create();
    };
    let cfg = gooseberry::Config { port: port as i32, workers: workers, log: false, max_body: 10000000, .. };
    if workers == 0 { routes::serve(cfg); } else { routes_workers::serve(cfg); }
}
