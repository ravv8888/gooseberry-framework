namespace authors;

import gooseberry;
import gooseberry.db;
import schema;

struct New { email: const u8[:], age: i32 = 30 }
struct Tried { created: bool, email: u8[..100] }

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = req.body_json<New>();
    let a = schema::Author { email: i.email, age: i.age, .. };
    if req.query("try") == "" { res.json(schema::authors.insert(a)); return; }
    let r, ok = schema::authors.try_insert(a);
    res.json(Tried { created: ok, email: r.email });
}

struct Shelf { email: u8[..100] = "", n: i64 = 0, newest: gooseberry::Maybe<u8[..100]> = gooseberry::Maybe<u8[..100]> { .. } }

// A join, with a question mark that is none.
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    res.json(db::query<Shelf>(
        """
        select max(b.title) as newest, a.email, count(b.id) as n /* ? */
        from authors a left join books b on b.author_id = a.id
        where a.email <> '?' and a.age >= ? -- ?
        group by a.email order by a.email
        """,
        db::args(req.query_int("age", 0))));
}
fn delete(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(schema::authors.where("email", "=", req.query("email")).delete()); }
