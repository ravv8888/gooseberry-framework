// The service of notes.proto, a function per method. After a change to the
// .proto file: goose gooseberry/routegen.goose -- example_grpc
namespace notes;

import gooseberry;
import std;
import grpc.notes_pb;

// One copy per worker, so this example runs with a single thread. A real one
// keeps its data in a database: see example_db.
var all: notes_pb::Note[>..] = [];

fn add(n: notes_pb::NewNote&) -> notes_pb::Note {
    if n.title.len == 0 { gooseberry::fail(400, "a note needs a title"); } // INVALID_ARGUMENT
    let note = notes_pb::Note { id: all.len + 1, note: copy(n), has_note: true };
    all.push(copy(note));
    gooseberry::publish_message("notes", note); // to every Watch
    return note;
}

fn has_tag(n: notes_pb::Note&, tag: const u8[:]) -> bool { tag.len == 0 || any(n.note.tags) { it == tag } }

fn create(call: gooseberry::Call&, m: notes_pb::NewNote&) -> notes_pb::Note { return add(m); }

fn get(call: gooseberry::Call&, m: notes_pb::GetNote&) -> notes_pb::Note {
    for n in all { if n.id == m.id { return copy(n); } }
    gooseberry::fail(404, "no such note"); // NOT_FOUND
}

fn list(call: gooseberry::Call&, m: notes_pb::ListNotes&) {
    for n in all { if has_tag(n, m.tag) { gooseberry::send(call, n); } }
}

fn watch(call: gooseberry::Call&, m: notes_pb::ListNotes&) { gooseberry::subscribe(call, "notes"); }

// Called for each message, then add_many_end() for the answer.
fn add_many(call: gooseberry::Call&, m: notes_pb::NewNote&) {
    add(m);
    let n, _ = parse_int(gooseberry::data(call));
    gooseberry::set_data(call, str(n + 1));
}
fn add_many_end(call: gooseberry::Call&) -> notes_pb::AddResult {
    let n, _ = parse_int(gooseberry::data(call));
    return notes_pb::AddResult { added: n as i32 };
}

// What one says goes to all, the sender too.
fn chat(call: gooseberry::Call&, m: notes_pb::ChatMessage&) {
    if gooseberry::data(call).len == 0 {
        gooseberry::set_data(call, "joined");
        gooseberry::subscribe(call, "chat");
    }
    gooseberry::publish_message("chat", m);
}
