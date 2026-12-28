// Transactions that end in every way there is.
namespace tx;

import gooseberry;
import gooseberry.db;
import schema;

fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let how = req.query("how");
    db::transaction() {
        let a = schema::authors.insert(schema::Author { email: str(how, "@tx"), .. });
        schema::books.insert(schema::Book { author_id: a.id, title: "one", .. });
        if how == "fail" { gooseberry::fail(418, "changed my mind"); }
        if how == "halt" { res.text("halted"); gooseberry::halt(); }
        if how == "return" { res.text("left"); return from post; }
        if how == "crash" { abort("in a transaction"); }
        if how == "sql" { db::exec("insert into nowhere values (1)"); }
        if how == "related" { schema::books.insert(schema::Book { author_id: 987654, .. }); }
        db::transaction() { schema::books.insert(schema::Book { author_id: a.id, title: "two", .. }); };
        if how == "after" { gooseberry::fail(418, "the inner one is undone as well"); }
        if how == "try" { let _, ok = schema::authors.try_insert(schema::Author { email: "try@tx", .. }); assert(!ok); }
        if how == "lost" { db::exec(if db::is_postgres() { "select pg_terminate_backend(pg_backend_pid())" } else { "kill connection_id()" }); }
    };
    res.text(str(schema::authors.where("email", "=", str(how, "@tx")).count(), " ", schema::books.count()));
}
