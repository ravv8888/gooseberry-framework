namespace raw;

import gooseberry;
import gooseberry.db;
import schema;

struct One { v: u8[] = "" }

fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let q = req.query("q");
    if q == "session" { res.json(db::query<One>(if db::is_postgres() { "select pg_backend_pid()::text as v" } else { "select concat(connection_id(), '') as v" })); }
    else if q == "echo" { res.json(db::query<One>(if db::is_postgres() { "select ?::text as v" } else { "select ? as v" }, db::args(req.query("v")))); }
    else if q == "count" { res.json(db::query<One>("select name as v from items where id = ? and n = ?", db::args(1))); }
    else if q == "column" { res.json(db::query<One>("select 1 as other")); }
    else if q == "null" { res.json(db::query<One>("select null as v")); }
    else if q == "long" { res.json(db::query<schema::Author>("select 1 as id, name as email, 99999999999 as age from items")); }
    else if q == "syntax" { db::exec("selec secret"); }
    else if q == "sleep" { db::exec(if db::is_postgres() { "select pg_sleep(0.3)" } else { "select sleep(0.3)" }); }
}
// All statements differ, so that the cache of prepared ones overflows.
fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    var sum = 0;
    for i in 200 { sum += db::query<db::Count>(str("select count(*) + ", i, " as n from items where id = ?"), db::args(-1))[0].n; }
    res.json(sum);
}
