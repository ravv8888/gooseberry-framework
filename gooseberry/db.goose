// Tables as Goose structs, for PostgreSQL, MySQL and MariaDB.
//
//     struct Note { id: i64 = 0, title: u8[..120] = "", done: bool = false }
//     let notes = db::table<Note>("notes");
//
//     let note = notes.insert(Note { title: "hello", .. });
//     let open = notes.where("done", "=", false).order("id", true).limit(20).all();
//
// Values always travel apart from the SQL, and names are checked against the
// struct. Whatever goes wrong ends the request, as gooseberry::fail() does; outside
// of a request, wrap the calls in db::setup() { ... }.
//
// A field is a column of the same name. They may be integers, floats, bool,
// u8[..N], u8[] (text of any length), gooseberry::Time, and gooseberry::Maybe of those for
// columns that can be NULL. Every field needs a default. `id: i64` is the
// primary key, which the database hands out.
//
// Each thread has one connection, and a query holds up its thread: serve with
// routes_workers.
namespace db;

import std;
import os;
import gooseberry;

extern fn gooseberry_db_c::use(driver: u64, url: const u8[:]) = "gooseberry_db_use";
extern fn gooseberry_db_c::dialect() -> i32 = "gooseberry_db_dialect";
extern fn gooseberry_db_c::run(sql: const u8[:], params: const u8[:], count: i64, out: u8[>..]&) -> i32 = "gooseberry_db_run";
extern fn gooseberry_db_c::script(sql: const u8[:]) -> i32 = "gooseberry_db_script";
extern fn gooseberry_db_c::affected() -> i64 = "gooseberry_db_affected";
extern fn gooseberry_db_c::insert_id() -> i64 = "gooseberry_db_insert_id";
extern fn gooseberry_db_c::begin() -> i32 = "gooseberry_db_begin";
extern fn gooseberry_db_c::end(commit: bool) -> i32 = "gooseberry_db_end";

let ONE: i64 = 1; // for picking overloads, as in bind.goose

// ---- setting up -------------------------------------------------------------------

// Call once, before serve(). Connects when first used.
fn connect(driver: u64, url: const u8[:]) { gooseberry_db_c::use(driver, url); }

fn is_postgres() -> bool { gooseberry_db_c::dialect() == 1 }

// Runs database calls outside of a request, and ends the program if one fails.
fn setup<F>() {
    let outcome = gooseberry::run() { F(); };
    if outcome.status > 0 { abort(str("db::setup: ", outcome.error)); }
}

// ---- failing ----------------------------------------------------------------------

// Ends the request unless kind (see db.h) is 0. (Generic, like all that can
// fail(), for the reason given in gooseberry.goose.)
fn check<K>(kind: K) {
    match kind as i64 {
        0 => {},
        2 => { gooseberry::fail(409, "already exists"); },
        3 => { gooseberry::fail(409, "other data refers to this, or it refers to data that doesn't exist"); },
        4 => { gooseberry::fail(422, "the database refuses a value"); },
        5 => { gooseberry::fail(503, "the database is busy, try again"); },
        6 => { gooseberry::fail(503, "the database is unavailable"); },
        _ => { gooseberry::fail(500, "database error"); },
    }
}

// A mistake in the program: the log says what, the client doesn't hear it.
fn mistake<M>(why: M) {
    write_stderr(str("gooseberry db: ", why, "\n"));
    gooseberry::fail(500, "database error");
}

// ---- transactions -----------------------------------------------------------------

// All or nothing: leaving the block early, by gooseberry::fail(), gooseberry::halt() or
// `return ... from`, undoes what it did. A transaction inside is part of this one.
fn transaction<F>() {
    check(gooseberry_db_c::begin());
    var ended = false;
    defer { if !ended { gooseberry_db_c::end(false); } }
    F();
    ended = true;
    check(gooseberry_db_c::end(true));
}

// ---- parameters ---------------------------------------------------------------------

// The values for the question marks of a piece of SQL.
struct Args { count: i64 = 0, data: u8[..3000] = "" }

fn args() -> Args { Args { .. } }
fn args<A>(a: A) -> Args { args().and(a) }
fn args<A, B>(a: A, b: B) -> Args { args().and(a).and(b) }
fn args<A, B, C>(a: A, b: B, c: C) -> Args { args().and(a).and(b).and(c) }
fn args<A, B, C, D>(a: A, b: B, c: C, d: D) -> Args { args().and(a).and(b).and(c).and(d) }

fn and<V>(a: Args, value: V) -> Args {
    var r = a;
    var one: u8[>..] = [];
    put(one, value, ONE);
    append_to(r.data, one);
    r.count++;
    return r;
}

fn append_to<A>(to: A&, s: const u8[:]) {
    if to.len + s.len > to.cap { gooseberry::fail(400, "query too long"); }
    to.append(s);
}

// For each a kind, a u32 length, the text and a 0, as db.c wants them.
fn put_raw(out: u8[>..]&, kind: u8, s: const u8[:]) {
    out.push(kind);
    for i in 4 { out.push((s.len >> (i * 8) & 255) as! u8); }
    out.append(s);
    out.push(0);
}

fn put(out: u8[>..]&, v: bool, k: i64) { put_raw(out, 'b', if v { "1" } else { "0" }); }
fn put(out: u8[>..]&, v: i64, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: i32, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: i16, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: i8, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: u64, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: u32, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: u16, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: u8, k: i64) { put_raw(out, 'i', str(v)); }
fn put(out: u8[>..]&, v: f64, k: i64) { put_raw(out, 'f', str(v)); }
fn put(out: u8[>..]&, v: f32, k: i64) { put_raw(out, 'f', str(v)); }
fn put(out: u8[>..]&, v: const u8[:], k: i64) { put_raw(out, 's', v); }
fn put(out: u8[>..]&, v: gooseberry::Time&, k: i64) { put_raw(out, if v.text.len > 0 { 't' } else { 'n' }, v.text); }
fn put<T>(out: u8[>..]&, v: gooseberry::Maybe<T>&, k: i64) {
    if v.set { put(out, v.value, k); } else { put_raw(out, 'n', ""); }
}

// ---- answers --------------------------------------------------------------------------

struct Cell { none: bool, text: const u8[:] }

fn number(data: const u8[:], at: i64) -> i64 {
    data[at] | (data[at + 1] as i64) << 8 | (data[at + 2] as i64) << 16 | (data[at + 3] as i64) << 24
}

fn next_cell(data: const u8[:], at: i64&) -> Cell {
    let n = number(data, at);
    at += 4;
    if n == 0xFFFFFFFF { return Cell { none: true, text: data[..0] }; }
    at += n;
    return Cell { none: false, text: data[at - n..at] };
}

// How long a text a field can hold; -1 if it holds none.
fn room(v: bool, k: i64) -> i64 { -1 }
fn room(v: i64, k: i64) -> i64 { -1 }
fn room(v: i32, k: i64) -> i64 { -1 }
fn room(v: i16, k: i64) -> i64 { -1 }
fn room(v: i8, k: i64) -> i64 { -1 }
fn room(v: u64, k: i64) -> i64 { -1 }
fn room(v: u32, k: i64) -> i64 { -1 }
fn room(v: u16, k: i64) -> i64 { -1 }
fn room(v: u8, k: i64) -> i64 { -1 }
fn room(v: f64, k: i64) -> i64 { -1 }
fn room(v: f32, k: i64) -> i64 { -1 }
fn room(v: gooseberry::Time&, k: i64) -> i64 { 32 }
fn room(v: u8[]&, k: i64) -> i64 { 1 << 40 }
fn room<T>(v: gooseberry::Maybe<T>&, k: i64) -> i64 { room(v.value, k) }
fn room<T>(v: T&, k: f64) -> i64 { v.cap }

// A cell as the type of `like`.
fn get_int<N>(c: Cell, lo: i64, hi: i64, name: N) -> i64 {
    present(c, name);
    let v, ok = parse_int(c.text);
    if !ok || v < lo || v > hi { mistake(str("column '", name, "' holds ", c.text, ", which its field can't")); }
    return v;
}
fn get_float<N>(c: Cell, name: N) -> f64 {
    present(c, name);
    let v, ok = parse_flt(c.text);
    if !ok { mistake(str("column '", name, "' holds ", c.text, ", which its field can't")); }
    return v;
}
fn present<N>(c: Cell, name: N) {
    if c.none { mistake(str("column '", name, "' is NULL, so its field must be a gooseberry::Maybe")); }
}

fn from_cell<N>(c: Cell, like: bool, room: i64, name: N) -> bool {
    present(c, name);
    return c.text == "t" || c.text == "1";
}
fn from_cell<N>(c: Cell, like: i64, room: i64, name: N) -> i64 { get_int(c, -9223372036854775807 - 1, 9223372036854775807, name) }
fn from_cell<N>(c: Cell, like: i32, room: i64, name: N) -> i32 { get_int(c, -2147483648, 2147483647, name) as! i32 }
fn from_cell<N>(c: Cell, like: i16, room: i64, name: N) -> i16 { get_int(c, -32768, 32767, name) as! i16 }
fn from_cell<N>(c: Cell, like: i8, room: i64, name: N) -> i8 { get_int(c, -128, 127, name) as! i8 }
fn from_cell<N>(c: Cell, like: u32, room: i64, name: N) -> u32 { get_int(c, 0, 4294967295, name) as! u32 }
fn from_cell<N>(c: Cell, like: u16, room: i64, name: N) -> u16 { get_int(c, 0, 65535, name) as! u16 }
fn from_cell<N>(c: Cell, like: u8, room: i64, name: N) -> u8 { get_int(c, 0, 255, name) as! u8 }
fn from_cell<N>(c: Cell, like: f64, room: i64, name: N) -> f64 { get_float(c, name) }
fn from_cell<N>(c: Cell, like: f32, room: i64, name: N) -> f32 { get_float(c, name) as! f32 }
fn from_cell<N>(c: Cell, like: gooseberry::Time&, room: i64, name: N) -> gooseberry::Time {
    if c.text.len > 32 { mistake(str("column '", name, "' is no time")); }
    return gooseberry::Time { text: c.text };
}
fn from_cell<N>(c: Cell, like: const u8[:], room: i64, name: N) -> const u8[:] {
    present(c, name);
    if c.text.len > room { mistake(str("column '", name, "' holds ", c.text.len, " bytes, its field only ", room)); }
    return c.text;
}
fn from_cell<T, N>(c: Cell, like: gooseberry::Maybe<T>&, room: i64, name: N) -> gooseberry::Maybe<T> {
    if c.none { return gooseberry::Maybe<T> { .. }; }
    return gooseberry::Maybe<T> { set: true, value: from_cell(c, like.value, room, name) };
}

fn row<T>(cells: Cell[:], place: i64[:]) -> T {
    let like = T { .. };
    var i = -1;
    fn cell() -> Cell { i++; return cells[place[i]]; }
    return T { const for <N, A> in fields<T> { A: from_cell(cell(), like.A, room(like.A, ONE), N), } };
}

fn decode<T>(data: const u8[:]) -> T[>..] {
    var out: T[>..] = [];
    if data.len == 0 { return out; }
    let count = number(data, 0);
    var at = 4;
    var names: Cell[>..] = [];
    for _ in count { names.push(next_cell(data, at)); }
    var place: i64[>..] = [];
    const for <N, A> in fields<T> {
        let i = find_index(names) { it.text == N };
        if i < 0 { mistake(str("the result has no column '", N, "'")); }
        place.push(i);
    }
    while at < data.len {
        var cells: Cell[>..] = [];
        for _ in count { cells.push(next_cell(data, at)); }
        out.push(row<T>(cells, place));
    }
    return out;
}

// ---- SQL of your own ----------------------------------------------------------------------

// The rows of a SELECT as structs of any kind with a field per column:
//
//     struct Total { author: u8[..40] = "", n: i64 = 0 }
//     db::query<Total>("select author, count(*) as n from notes where done = ? group by author", db::args(true))
//
// ? stands for a value, in PostgreSQL too; ?? for a question mark there.
fn query<T>(sql: const u8[:], a: Args = Args { .. }) -> T[>..] {
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(sql, a.data, a.count, data));
    return decode<T>(data);
}

// Any other statement. Returns how many rows it changed.
fn exec<S>(sql: S, a: Args) -> i64 {
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(sql, a.data, a.count, data));
    return gooseberry_db_c::affected();
}
fn exec<S>(sql: S) -> i64 { exec(sql, Args { .. }) }

// ---- tables ---------------------------------------------------------------------------------

struct Table<T> { name: u8[..64] }

fn table<T>(name: const u8[:]) -> Table<T> {
    var ok = name.len > 0 && name.len <= 63;
    for c in name { if !ascii::is_alnum(c) && c != '_' && c != '.' { ok = false; } }
    if !ok { abort(str("db::table: bad name '", name, "'")); }
    return Table<T> { name: name };
}

// A name in quotes, so that it may be a word of SQL. "a.b" is table b in schema a.
fn quote(out: u8[>..]&, name: const u8[:]) {
    let q: u8 = if is_postgres() { '"' } else { '`' };
    out.push(q);
    for c in name { if c == '.' { out.push(q); out.push('.'); out.push(q); } else { out.push(c); } }
    out.push(q);
}

fn quoted(name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    quote(out, name);
    return out;
}

fn columns<T>(out: u8[>..]&) {
    var first = true;
    const for <N, A> in fields<T> {
        if !first { out.append(", "); }
        first = false;
        quote(out, N);
    }
}

// The primary key, 0 for a struct without one.
fn id_of<T>(v: T&) -> i64 {
    const for <N, A> in fields<T> { if N == "id" { return as_id(v.A, ONE); } }
    return 0;
}
fn as_id(v: i64, k: i64) -> i64 { v }
fn as_id<U>(v: U, k: f64) -> i64 { 0 } // the last resort, see bind.goose

// The row with this id, and whether there is one.
fn find<T>(t: Table<T>, id: i64) -> T, bool { return t.where("id", "=", id).first(); }

// The same, but a missing row is a 404.
fn get<T>(t: Table<T>, id: i64) -> T {
    let r, ok = t.find(id);
    if !ok { gooseberry::fail(404, "not found"); }
    return r;
}

// Adds a row and returns it as it is stored. Left to the database are id if it
// is 0, a Maybe that isn't set and a Time that is empty. A row that breaks a
// unique key is a 409.
fn insert<T>(t: Table<T>, v: T) -> T {
    let r, _ = insert_row(t, v, false);
    return r;
}

// The same, but a unique key that is taken makes the second result false.
fn try_insert<T>(t: Table<T>, v: T) -> T, bool { return insert_row(t, v, true); }

fn insert_row<T>(t: Table<T>, v: T&, or_not: bool) -> T, bool {
    let pg = is_postgres();
    var names:  u8[>..] = [];
    var marks:  u8[>..] = [];
    var params: u8[>..] = [];
    var count = 0;
    const for <N, A> in fields<T> {
        var one: u8[>..] = [];
        put(one, v.A, ONE);
        if one[0] != 'n' && !(N == "id" && id_of(v) == 0) {
            if count > 0 { names.append(", "); marks.append(", "); }
            quote(names, N);
            marks.push('?');
            params.append(one);
            count++;
        }
    }
    var sql: u8[>..] = [];
    format(sql, "INSERT INTO ", quoted(t.name));
    if count == 0 && pg { sql.append(" DEFAULT VALUES"); } else { format(sql, " (", names, ") VALUES (", marks, ")"); }
    var data: u8[>..] = [];
    if pg {
        // Not by the error: that would spoil a transaction.
        if or_not { sql.append(" ON CONFLICT DO NOTHING"); }
        sql.append(" RETURNING ");
        columns<T>(sql);
        check(gooseberry_db_c::run(sql, params, count, data));
        let rows = decode<T>(data);
        for r in rows { return copy(r), true; }
        return copy(v), false;
    }
    let kind = gooseberry_db_c::run(sql, params, count, data);
    if kind == 2 && or_not { return copy(v), false; }
    check(kind);
    let id = if id_of(v) != 0 { id_of(v) } else { gooseberry_db_c::insert_id() };
    if id == 0 { return copy(v), true; }
    return t.find(id);
}

// Writes all fields to the row with v's id. False if there is none.
fn update<T>(t: Table<T>, v: T&) -> bool {
    var sql:    u8[>..] = [];
    var params: u8[>..] = [];
    var count = 0;
    format(sql, "UPDATE ", quoted(t.name), " SET ");
    const for <N, A> in fields<T> {
        if N != "id" {
            if count > 0 { sql.append(", "); }
            format(sql, quoted(N), " = ?");
            put(params, v.A, ONE);
            count++;
        }
    }
    format(sql, " WHERE ", quoted("id"), " = ?");
    put(params, id_of(v), ONE);
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(sql, params, count + 1, data));
    return gooseberry_db_c::affected() > 0;
}

// Removes the row with this id. False if there is none.
fn delete<T>(t: Table<T>, id: i64) -> bool { t.where("id", "=", id).delete() > 0 }

// ---- queries --------------------------------------------------------------------------------

// Made by query() or where(), refined by the functions below, each of which
// returns a new one: write `q = q.where(...)`.
struct Query<T> {
    table:      Table<T>,
    conditions: u8[..1000] = "",
    a:          Args       = Args { .. },
    ordering:   u8[..200]  = "",
    max:        i64        = -1,
    skip:       i64        = 0,
}

// Every row, until refined.
fn query<T>(t: Table<T>) -> Query<T> { Query<T> { table: t, .. } }

fn check_column<T, N>(name: N) {
    const for <F, A> in fields<T> { if F == name { return; } }
    mistake(str("the struct has no field '", name, "'"));
}

// Only rows for which `column op value` holds, op being one of
// = != < <= > >= like. Several conditions must all hold.
fn where<T, V>(q: Query<T>, column: const u8[:], op: const u8[:], value: V) -> Query<T> {
    check_column<T>(column);
    if !(any(["=", "!=", "<", "<=", ">", ">=", "like"]) { it == op }) { mistake(str("unknown operator '", op, "'")); }
    return q.where_sql(str(quoted(column), " ", op, " ?"), args(value));
}
fn where<T, V>(t: Table<T>, column: const u8[:], op: const u8[:], value: V) -> Query<T> { t.query().where(column, op, value) }

fn where_null<T>(q: Query<T>, column: const u8[:], is_null: bool = true) -> Query<T> {
    check_column<T>(column);
    return q.where_sql(str(quoted(column), if is_null { " IS NULL" } else { " IS NOT NULL" }), args());
}
fn where_null<T>(t: Table<T>, column: const u8[:], is_null: bool = true) -> Query<T> { t.query().where_null(column, is_null) }

// A condition in SQL, with ? for values: where_sql("a = ? or b = ?", db::args(1, 2)).
fn where_sql<T>(q: Query<T>, sql: const u8[:], a: Args) -> Query<T> {
    var r = q;
    append_to(r.conditions, str(if r.conditions.len > 0 { " AND (" } else { " WHERE (" }, sql, ")"));
    append_to(r.a.data, a.data);
    r.a.count += a.count;
    return r;
}
fn where_sql<T>(t: Table<T>, sql: const u8[:], a: Args) -> Query<T> { t.query().where_sql(sql, a) }

// Sorts by a column, and by further ones where those before are equal.
fn order<T>(q: Query<T>, column: const u8[:], descending: bool = false) -> Query<T> {
    check_column<T>(column);
    var r = q;
    append_to(r.ordering, str(if r.ordering.len > 0 { ", " } else { " ORDER BY " }, quoted(column), if descending { " DESC" } else { "" }));
    return r;
}
fn order<T>(t: Table<T>, column: const u8[:], descending: bool = false) -> Query<T> { t.query().order(column, descending) }

fn limit<T>(q: Query<T>, n: i64) -> Query<T> {
    var r = q;
    r.max = max(n, 0);
    return r;
}
fn offset<T>(q: Query<T>, n: i64) -> Query<T> {
    var r = q;
    r.skip = max(n, 0);
    return r;
}

// The rows, all in memory at once: limit() what a client could make large.
fn all<T>(q: Query<T>) -> T[>..] {
    var sql: u8[>..] = [];
    sql.append("SELECT ");
    columns<T>(sql);
    format(sql, " FROM ", quoted(q.table.name), q.conditions, q.ordering);
    if q.max >= 0 { format(sql, " LIMIT ", q.max); }
    else if q.skip > 0 && !is_postgres() { sql.append(" LIMIT 9223372036854775807"); } // MySQL wants one
    if q.skip > 0 { format(sql, " OFFSET ", q.skip); }
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(sql, q.a.data, q.a.count, data));
    return decode<T>(data);
}
fn all<T>(t: Table<T>) -> T[>..] { t.query().all() }

// The first row, and whether there is one.
fn first<T>(q: Query<T>) -> T, bool {
    let rows = q.limit(1).all();
    for r in rows { return copy(r), true; }
    return T { .. }, false;
}

struct Count { n: i64 = 0 }

fn count<T>(q: Query<T>) -> i64 {
    let rows = query<Count>(str("SELECT count(*) AS n FROM ", quoted(q.table.name), q.conditions), q.a);
    return rows[0].n;
}
fn count<T>(t: Table<T>) -> i64 { t.query().count() }

fn exists<T>(q: Query<T>) -> bool {
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(str("SELECT 1 AS n FROM ", quoted(q.table.name), q.conditions, " LIMIT 1"), q.a.data, q.a.count, data));
    return gooseberry_db_c::affected() > 0;
}

// Sets a column in all rows of the query. Returns how many there were.
fn set<T, V>(q: Query<T>, column: const u8[:], value: V) -> i64 {
    check_column<T>(column);
    whole<T>(q);
    let first = args(value);
    var params: u8[>..] = [];
    params.append(first.data);
    params.append(q.a.data);
    var data: u8[>..] = [];
    check(gooseberry_db_c::run(str("UPDATE ", quoted(q.table.name), " SET ", quoted(column), " = ?", q.conditions), params, q.a.count + 1, data));
    return gooseberry_db_c::affected();
}

// Removes all rows of the query. Returns how many there were.
fn delete<T>(q: Query<T>) -> i64 {
    whole<T>(q);
    return exec(str("DELETE FROM ", quoted(q.table.name), q.conditions), q.a);
}

fn whole<T>(q: Query<T>) {
    if q.max >= 0 || q.skip > 0 || q.ordering.len > 0 { mistake("set() and delete() take no order, limit or offset"); }
}

// ---- the schema --------------------------------------------------------------------------------

fn column_type(v: bool, k: i64) -> u8[>..] { str("boolean") }
fn column_type(v: i64, k: i64) -> u8[>..] { str("bigint") }
fn column_type(v: i32, k: i64) -> u8[>..] { str("integer") }
fn column_type(v: i16, k: i64) -> u8[>..] { str("smallint") }
fn column_type(v: i8, k: i64) -> u8[>..] { str("smallint") }
fn column_type(v: u32, k: i64) -> u8[>..] { str("bigint") }
fn column_type(v: u16, k: i64) -> u8[>..] { str("integer") }
fn column_type(v: u8, k: i64) -> u8[>..] { str("smallint") }
fn column_type(v: f64, k: i64) -> u8[>..] { str("double precision") }
fn column_type(v: f32, k: i64) -> u8[>..] { str(if is_postgres() { "real" } else { "float" }) }
fn column_type(v: gooseberry::Time&, k: i64) -> u8[>..] { str(if is_postgres() { "timestamptz" } else { "datetime(6)" }) }
fn column_type(v: u8[]&, k: i64) -> u8[>..] { str(if is_postgres() { "text" } else { "longtext" }) }
fn column_type<T>(v: gooseberry::Maybe<T>&, k: i64) -> u8[>..] { column_type(v.value, k) }
fn column_type<T>(v: T&, k: f64) -> u8[>..] {
    if v.cap <= 16000 { str("varchar(", v.cap, ")") } else if is_postgres() { str("text") } else { str("longtext") }
}

// Whether a column can be NULL.
fn optional(v: gooseberry::Time&, k: i64) -> bool { true }
fn optional<T>(v: gooseberry::Maybe<T>&, k: i64) -> bool { true }
fn optional<T>(v: T, k: f64) -> bool { false }

// Creates the table from the struct if there is none of this name. It doesn't
// change one that exists: for that, and for indexes and keys, use migrate().
// A Time named created_at is filled in by the database.
fn create<T>(t: Table<T>) {
    let like = T { .. };
    var sql: u8[>..] = [];
    var first = true;
    format(sql, "CREATE TABLE IF NOT EXISTS ", quoted(t.name), " (");
    const for <N, A> in fields<T> {
        if !first { sql.append(", "); }
        first = false;
        format(sql, quoted(N), " ", column_type(like.A, ONE));
        if N == "id" { sql.append(if is_postgres() { " GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY" } else { " AUTO_INCREMENT PRIMARY KEY" }); }
        else if N == "created_at" { sql.append(if is_postgres() { " NOT NULL DEFAULT now()" } else { " NOT NULL DEFAULT CURRENT_TIMESTAMP(6)" }); }
        else if !optional(like.A, ONE) { sql.append(" NOT NULL"); }
    }
    sql.append(")");
    if !is_postgres() { sql.append(" DEFAULT CHARSET=utf8mb4"); }
    transaction() {
        // PostgreSQL's IF NOT EXISTS fails if two programs start at once.
        if is_postgres() { check(gooseberry_db_c::script("SELECT pg_advisory_xact_lock(7236402)")); }
        exec(sql);
    };
}

struct Applied { name: u8[..200] = "" }

// Runs the .sql files in a directory that haven't been run yet, in the order of
// their names (001_notes.sql, 002_users.sql, ...), and remembers them in the
// table gooseberry_migrations. Several programs may start at once: they take turns.
// In PostgreSQL a file takes effect as a whole or not at all; MySQL and MariaDB
// can't undo the statements before the one that failed.
fn migrate<D>(dir: D) {
    let pg = is_postgres();
    var names: u8[>..] = [];
    if !list_dir(dir, names) { mistake(str("cannot list ", dir)); }
    var files: u8[..200][>..] = [];
    each_split(names, '\n') {
        if ends_with(it, ".sql") && it[0] != '.' {
            if it.len > 200 { mistake("a migration's name is too long"); }
            files.push(it);
        }
    };
    sort(files) { a, b => compare(a, b) < 0 };

    lock_migrations(true);
    defer { gooseberry_db_c::script(if pg { "SELECT pg_advisory_unlock(7236401)" } else { "DO RELEASE_LOCK('gooseberry_migrations')" }); }
    exec("CREATE TABLE IF NOT EXISTS gooseberry_migrations (name varchar(200) PRIMARY KEY, applied_at timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP)");
    let applied = query<Applied>("SELECT name FROM gooseberry_migrations");
    for file in files {
        if (any(applied) { it.name == file }) { continue; }
        var sql: u8[>..] = [];
        let path = str(dir, "/", file);
        if !read_file(path, sql) { mistake(str("cannot read ", path)); }
        transaction() {
            let kind = gooseberry_db_c::script(sql);
            if kind != 0 { mistake(str("migration ", path, " failed")); }
            exec("INSERT INTO gooseberry_migrations (name) VALUES (?)", args(file));
        };
        print("gooseberry db: applied ", file);
    }
}

fn lock_migrations<B>(wait: B) {
    if is_postgres() { check(gooseberry_db_c::script("SELECT pg_advisory_lock(7236401)")); return; }
    let rows = query<Count>("SELECT GET_LOCK('gooseberry_migrations', 30) AS n");
    if rows[0].n != 1 { mistake("another program has been migrating for too long"); }
}
