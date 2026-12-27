// The notes, in memory: gone when the program ends.
namespace store;

import std;

struct Note { id: i64, title: u8[..120], done: bool }

var notes:   Note[>..];
var next_id: i64 = 1;

fn add(title: const u8[:]) -> Note {
    let n = Note { id: next_id, title: title, done: false };
    next_id++;
    notes.push(n);
    return n;
}

// The index of the note, or -1.
fn index(id: i64) -> i64 { find_index(notes) { it.id == id } }

fn remove(id: i64) -> bool {
    let i = index(id);
    guard i >= 0 else { return false; }
    remove_at(notes, i);
    return true;
}
