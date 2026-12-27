// The connections behind db.goose: one per thread, opened when it is first
// needed and closed with the thread, so that a handler that crashes in a
// transaction takes the transaction with it.

#include "db.h"
#include "goose.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#include <windows.h>
static DWORD key;
#define get_state() FlsGetValue(key)
#define set_state(p) FlsSetValue(key, p)
#else
#include <pthread.h>
static pthread_key_t key;
#define get_state() pthread_getspecific(key)
#define set_state(p) pthread_setspecific(key, p)
#endif

enum {
    CHECK_AFTER = 10, // seconds of rest after which a connection is tested before use
    RETRY_AFTER = 1,  // seconds during which a failed connection isn't tried again
};

typedef struct { const uint8_t *data; int64_t len; } slice; // Goose's const u8[:]

typedef struct {
    void   *conn;
    time_t  used, failed;
    int     depth; // of transactions
    int     lost;  // the connection died inside one
    int64_t affected, insert_id;
} state;

static const gooseberry_db_driver *driver; // set before any thread starts
static char                 *url;

static time_t seconds(void) {
#ifdef _WIN32
    return (time_t)(GetTickCount64() / 1000);
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec;
#endif
}

static void *check(void *p) {
    if (!p) { fputs("gooseberry: out of memory\n", stderr); exit(1); }
    return p;
}

#ifdef _WIN32
static void WINAPI free_state(void *p) {
#else
static void free_state(void *p) {
#endif
    state *s = p;
    if (s && s->conn) driver->close(s->conn);
    free(s);
}

void gooseberry_db_use(uint64_t d, slice u) {
    if (!driver) {
#ifdef _WIN32
        key = FlsAlloc(free_state);
#else
        pthread_key_create(&key, free_state);
#endif
    }
    driver = (const gooseberry_db_driver *)(uintptr_t)d;
    free(url);
    url = check(malloc((size_t)u.len + 1));
    memcpy(url, u.data, (size_t)u.len);
    url[u.len] = 0;
}

int32_t gooseberry_db_dialect(void) { return driver ? driver->dialect : 0; }

static state *current(void) {
    state *s = get_state();
    if (!s) {
        s = check(calloc(1, sizeof *s));
        set_state(s);
    }
    return s;
}

static void disconnect(state *s) {
    if (s->conn) driver->close(s->conn);
    s->conn = NULL;
    if (s->depth) s->lost = 1;
}

static int connect_db(state *s, gooseberry_db_sink *out) {
    time_t now = seconds();
    if (s->lost) { snprintf(out->error, sizeof out->error, "the connection was lost during the transaction"); return 0; }
    if (s->conn && !s->depth && now - s->used > CHECK_AFTER && !driver->alive(s->conn)) disconnect(s);
    if (!s->conn) {
        if (s->failed && now - s->failed < RETRY_AFTER) { snprintf(out->error, sizeof out->error, "no connection"); return 0; }
        s->conn = driver->open(url, out);
        s->failed = s->conn ? 0 : seconds();
    }
    s->used = now;
    return s->conn != NULL;
}

// ---- answers ----------------------------------------------------------------------

// For Goose, as one text: u32 number of columns, then for each name and each
// cell a u32 length (all ones: NULL) and the bytes. Little-endian.
typedef struct { gooseberry_db_sink base; gs_rref out; } goose_sink;

static void put_u32(gs_rref out, uint32_t n) {
    uint8_t b[4] = {(uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
    gs_bld_append(out, (const char *)b, 4);
}

static void columns(gooseberry_db_sink *s, int count) { put_u32(((goose_sink *)s)->out, (uint32_t)count); }

static void cell(gooseberry_db_sink *s, const void *text, int64_t len) {
    gs_rref out = ((goose_sink *)s)->out;
    put_u32(out, len < 0 ? UINT32_MAX : (uint32_t)len);
    if (len > 0) gs_bld_append(out, text, len);
}

static int finish(state *s, int kind, gooseberry_db_sink *out, slice sql) {
    // The client gets no more than a general remark. What the user can cause is
    // no news for the log.
    if (kind == GOOSEBERRY_DB_ERROR || kind == GOOSEBERRY_DB_LOST) {
        fprintf(stderr, "gooseberry db: %s", out->error);
        if (sql.len) fprintf(stderr, "\n  in: %.*s", sql.len > 1000 ? 1000 : (int)sql.len, (const char *)sql.data);
        fputc('\n', stderr);
    }
    if (kind == GOOSEBERRY_DB_LOST) disconnect(s);
    s->used = seconds();
    s->affected = out->affected;
    s->insert_id = out->insert_id;
    return kind;
}

// ---- called by Goose ----------------------------------------------------------------

// params: for each a kind, a u32 length, the text and a 0.
int32_t gooseberry_db_run(slice sql, slice params, int64_t count, gs_rref out) {
    goose_sink sink = {{columns, cell, 0, 0, ""}, out};
    state *s = current();
    gooseberry_db_param *p;
    const uint8_t *at = params.data;
    int kind;
    if (!connect_db(s, &sink.base)) return finish(s, GOOSEBERRY_DB_LOST, &sink.base, sql);
    p = check(calloc((size_t)count + 1, sizeof *p));
    for (int64_t i = 0; i < count; i++) {
        p[i].kind = (char)at[0];
        p[i].len = at[1] | (size_t)at[2] << 8 | (size_t)at[3] << 16 | (size_t)at[4] << 24;
        p[i].text = (const char *)at + 5;
        at += 5 + p[i].len + 1;
    }
    kind = driver->run(s->conn, (const char *)sql.data, (size_t)sql.len, p, (int)count, &sink.base);
    free(p);
    return finish(s, kind, &sink.base, sql);
}

int32_t gooseberry_db_script(slice sql) {
    gooseberry_db_sink sink = {columns, cell, 0, 0, ""};
    state *s = current();
    if (!connect_db(s, &sink)) return finish(s, GOOSEBERRY_DB_LOST, &sink, (slice){0});
    return finish(s, driver->script(s->conn, (const char *)sql.data, (size_t)sql.len, &sink), &sink, sql);
}

int64_t gooseberry_db_affected(void) { return current()->affected; }
int64_t gooseberry_db_insert_id(void) { return current()->insert_id; }

static int32_t command(const char *sql) { return gooseberry_db_script((slice){(const uint8_t *)sql, (int64_t)strlen(sql)}); }

// Transactions inside another are part of it.
int32_t gooseberry_db_begin(void) {
    state *s = current();
    if (s->depth == 0) {
        int32_t kind = command("BEGIN");
        if (kind) return kind;
    }
    s->depth++;
    return GOOSEBERRY_DB_OK;
}

int32_t gooseberry_db_end(bool commit) {
    state *s = current();
    int32_t kind = GOOSEBERRY_DB_OK;
    if (--s->depth > 0) return kind;
    if (s->lost) {
        s->lost = 0;
        return commit ? GOOSEBERRY_DB_LOST : GOOSEBERRY_DB_OK;
    }
    kind = command(commit ? "COMMIT" : "ROLLBACK");
    if (kind) disconnect(s); // whatever is open there must not reach the next request
    return kind;
}
