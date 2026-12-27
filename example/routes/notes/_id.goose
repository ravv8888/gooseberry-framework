namespace note;

import gooseberry;
import store;

struct Change { title: const u8[:], done: bool }

// The note that :id names, or a 404 for the client.
fn wanted(req: gooseberry::Req&) -> i64 {
    let i = store::index(req.param_int("id"));
    if i < 0 { gooseberry::fail(404, "no such note"); }
    return i;
}

fn get(req: gooseberry::Req&, res: gooseberry::Res&) { res.json(store::notes[wanted(req)]); }

fn put(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = wanted(req);
    let change = req.body_json<Change>();
    notes::check_title(change.title);
    store::notes[i].title = change.title;
    store::notes[i].done = change.done;
    res.json(store::notes[i]);
}

fn delete(req: gooseberry::Req&, res: gooseberry::Res&) {
    store::remove(store::notes[wanted(req)].id);
    res.no_content();
}
