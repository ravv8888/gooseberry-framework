namespace store;

import gooseberry.db;

// A row of the table notes.
struct Note {
    id:         i64              = 0,
    title:      u8[..120]        = "",
    body:       u8[]             = "",
    done:       bool             = false,
    due:        gooseberry::Time = gooseberry::Time { .. },
    created_at: gooseberry::Time = gooseberry::Time { .. },
}

let notes = db::table<Note>("notes");
