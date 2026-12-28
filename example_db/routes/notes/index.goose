namespace notes;

import gooseberry;
import gooseberry.db;
import store;

struct Input {
    title: const u8[:],
    body:  const u8[:]      = "",
    done:  bool             = false,
    due:   gooseberry::Time = gooseberry::Time { .. },
}

// The request's note, checked, as a row.
fn read(req: gooseberry::Req&) -> Input {
    let i = req.body_json<Input>();
    if i.title.len == 0 || i.title.len > 120 { gooseberry::fail(422, "title must be 1 to 120 bytes long"); }
    return i;
}

// GET /notes?done=0&search=milk&limit=20&offset=0
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    var q = store::notes.query();
    let search = req.query("search");
    if req.query("done") != "" { q = q.where("done", "=", req.query("done") == "1"); }
    if search != "" { q = q.where("title", "like", str("%", search, "%")); }
    res.json(q.order("id", true).limit(clamp(req.query_int("limit", 20), 0, 100)).offset(req.query_int("offset", 0)).all());
}

// POST /notes {"title": "...", "due": "2026-12-31T12:00:00Z"}
fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let i = read(req);
    let note = store::notes.insert(store::Note { title: i.title, body: i.body, done: i.done, due: i.due, .. });
    res.header("Location", str("/notes/", note.id));
    res.json(note, 201);
}
