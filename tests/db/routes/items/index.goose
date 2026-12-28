namespace items;

import gooseberry;
import gooseberry.db;
import schema;

struct Input {
    name:     const u8[:],
    n:        i32                            = 0,
    tiny:     i8                             = 0,
    byte:     u8                             = 0,
    big:      i64                            = 0,
    unsigned: u32                            = 0,
    x:        f64                            = 0.0,
    y:        f32                            = 0.0,
    on:       bool                           = false,
    text:     const u8[:]                    = "",
    maybe:    gooseberry::Maybe<i64>         = gooseberry::Maybe<i64> { .. },
    note:     gooseberry::Maybe<const u8[:]> = gooseberry::Maybe<const u8[:]> { .. },
    due:      gooseberry::Time               = gooseberry::Time { .. },
}

fn from(i: Input, id: i64, created_at: gooseberry::Time) -> schema::Item {
    if i.name.len > 20 || (i.note.set && i.note.value.len > 30) { gooseberry::fail(422, "too long"); }
    return schema::Item {
        id:         id, name: i.name, n: i.n, tiny: i.tiny, byte: i.byte, big: i.big, unsigned: i.unsigned, x: i.x, y: i.y, on: i.on,
        text:       i.text, maybe: i.maybe, note: gooseberry::Maybe<u8[..30]> { set: i.note.set, value: i.note.value }, due: i.due,
        created_at: created_at,
    };
}

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = req.body_json<Input>();
    res.json(schema::items.insert(from(i, req.query_int("id", 0), gooseberry::Time { .. })), 201);
}

// Every way to ask, by ?q=
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let t = schema::items;
    let q = req.query("q");
    let v = req.query("v");
    if q == "all" { res.json(t.order("id").all()); }
    else if q == "name" { res.json(t.where("name", req.query("op", "="), v).order("name").order("id", true).all()); }
    else if q == "page" { res.json(t.query().order("id").limit(req.query_int("limit", -1)).offset(req.query_int("offset", 0)).all()); }
    else if q == "offset" { res.json(t.query().order("id").offset(1).all()); }
    else if q == "null" { res.json(t.where_null("maybe").where("on", "=", true).count()); }
    else if q == "notnull" { res.json(t.where_null("maybe", false).count()); }
    else if q == "sql" { res.json(t.where_sql("n = ? or name = ?", db::args(7, v)).where("big", ">", 0).count()); }
    else if q == "due" { res.json(t.where("due", "<", gooseberry::Time { v }).count()); }
    else if q == "exists" { res.json(t.where("name", "=", v).exists()); }
    else if q == "count" { res.json(t.count()); }
    else if q == "column" { res.json(t.where(v, "=", 1).count()); }
    else if q == "op" { res.json(t.where("n", v, 1).count()); }
    else if q == "maybe" { res.json(t.where("maybe", "=", gooseberry::some(5)).count()); }
}

fn delete(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(schema::items.where("name", "=", req.query("name")).delete()); }
fn patch(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(schema::items.where("name", "=", req.query("name")).set("maybe", gooseberry::some(5))); }
