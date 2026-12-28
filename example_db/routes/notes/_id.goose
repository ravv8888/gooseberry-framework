namespace note;

import gooseberry;
import gooseberry.db;
import store;

fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(store::notes.get(req.param_int("id"))); } // or a 404

fn put(req: gooseberry::Req&, res: gooseberry::Res&) {
    let old = store::notes.get(req.param_int("id"));
    let i = notes::read(req);
    let new = store::Note { id: old.id, title: i.title, body: i.body, done: i.done, due: i.due, created_at: old.created_at };
    store::notes.update(new);
    res.json(new);
}

fn delete(req: gooseberry::Req&, res: gooseberry::Res&) {
    if !store::notes.delete(req.param_int("id")) { gooseberry::fail(404, "not found"); }
    res.no_content();
}
