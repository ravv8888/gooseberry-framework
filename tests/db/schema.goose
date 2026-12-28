namespace schema;

import gooseberry.db;

// A field of every kind.
struct Item {
    id:         i64                         = 0,
    name:       u8[..20]                    = "",
    n:          i32                         = 0,
    tiny:       i8                          = 0,
    byte:       u8                          = 0,
    big:        i64                         = 0,
    unsigned:   u32                         = 0,
    x:          f64                         = 0.0,
    y:          f32                         = 0.0,
    on:         bool                        = false,
    text:       u8[]                        = "",
    maybe:      gooseberry::Maybe<i64>      = gooseberry::Maybe<i64> { .. },
    note:       gooseberry::Maybe<u8[..30]> = gooseberry::Maybe<u8[..30]> { .. },
    due:        gooseberry::Time            = gooseberry::Time { .. },
    created_at: gooseberry::Time            = gooseberry::Time { .. },
}

// From the migrations, with a unique email.
struct Author { id: i64 = 0, email: u8[..100] = "", age: i32 = 30 }
struct Book { id: i64 = 0, author_id: i64 = 0, title: u8[..100] = "" }

let items = db::table<Item>("items");
let authors = db::table<Author>("authors");
let books = db::table<Book>("books");
