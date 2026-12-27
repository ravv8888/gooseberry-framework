namespace notes;

import gooseberry;
import store;

struct NewNote { title: const u8[:] }

// GET /notes?limit=20
fn get(req: gooseberry::Req&, res: gooseberry::Res&) {
    let limit = clamp(req.query_int("limit", 20), 0, 100);
    res.json(store::notes[..min(limit, store::notes.len)]);
}

// POST /notes {"title": "..."}
fn post(req: gooseberry::Req&, res: gooseberry::Res&) {
    let input = req.body_json<NewNote>();
    check_title(input.title);
    let note = store::add(input.title);
    res.header("Location", str("/notes/", note.id));
    res.json(note, 201);
}

fn check_title(title: const u8[:]) {
    if title.len == 0 || title.len > 120 { gooseberry::fail(422, "title must be 1 to 120 bytes long"); }
}
