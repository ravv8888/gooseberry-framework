// What HTTP/2 and HTTP/3 have in common: requests that arrive in pieces, many
// at a time, and responses that leave the same way. Included by h2.c and, in the
// package gooseberry_tls, by quic.c, which are built apart: hence a header.

#ifndef GOOSEBERRY_STREAMS_H
#define GOOSEBERRY_STREAMS_H

#include "bytes.h"
#include "secure.h"

#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h>
#endif

enum {
    MAX_STREAMS   = 100,       // at a time, per connection
    MAX_FIELDS    = 16384,     // bytes of a request's header fields
    WINDOW        = 1 << 20,   // how much a client may send ahead on a stream
    STALLED_MS    = 60 * 1000, // a request or response without progress is given up
    MAX_RESPONSE_FIELDS = 100,
};

typedef struct stream {
    struct stream  *next;
    struct streams *all;
    int64_t         id;
    int64_t         deadline;
    void           *request; // queued in the loop
    bytes           in;      // the fields as secure.h has them, then the body
    bytes           cookies; // sent in pieces, joined into one field
    size_t          fields;  // bytes of `in` that are fields
    int             refused; // the status of an early answer
    int             complete; // the whole request has arrived
    int             answered;
    bytes           head, body; // the response
    size_t          sent;       // of body

    // gRPC only, see h2.c
    int     rpc;
    int     running;   // Goose works on it
    int     started;   // the response's fields have gone out
    int     finished;  // no more messages: the trailers are to follow
    int     told_first, told_end;
    int     wait_end;  // Goose wants the message only when the request is complete
    bytes   trailers;
    bytes   topics, data, later; // as for a WebSocket
    int64_t expires;   // the client's deadline, or 0
} stream;

typedef struct { const uint8_t *name, *value; size_t name_len, value_len; } field;

// The streams of one connection.
typedef struct streams {
    const gooseberry_core *core;
    void            *loop, *conn; // for core->request
    void            *session;     // the protocol's own state
    const char      *version;
    // Sends an answered stream's response: head has its fields, already split.
    void (*submit)(stream *st, const field *fields, size_t count);
    stream          *first;
    int              count;
    size_t           held; // bytes of all unanswered bodies
} streams;

static inline int64_t gooseberry_now_ms(void) {
#ifdef _WIN32
    return (int64_t)GetTickCount64();
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
#endif
}

static inline void append_u32(bytes *b, size_t n) {
    uint8_t v[4] = {(uint8_t)n, (uint8_t)(n >> 8), (uint8_t)(n >> 16), (uint8_t)(n >> 24)};
    append(b, v, 4);
}

static inline size_t read_u32(const uint8_t *p) { return p[0] | (size_t)p[1] << 8 | (size_t)p[2] << 16 | (size_t)p[3] << 24; }

static inline void append_field(bytes *b, const void *name, size_t name_len, const void *value, size_t value_len) {
    append_u32(b, name_len);
    append_u32(b, value_len);
    append(b, name, name_len);
    append(b, value, value_len);
}

static inline void gooseberry_streams_init(streams *all, const gooseberry_core *core, void *loop, void *conn, void *session, const char *version,
                       void (*submit)(stream *, const field *, size_t)) {
    memset(all, 0, sizeof *all);
    all->core = core;
    all->loop = loop;
    all->conn = conn;
    all->session = session;
    all->version = version;
    all->submit = submit;
}

static inline void gooseberry_stream_free(stream *st);
static inline void gooseberry_streams_free(streams *all) { while (all->first) gooseberry_stream_free(all->first); }

static inline void gooseberry_stream_progress(stream *st) { st->deadline = gooseberry_now_ms() + STALLED_MS; }

static inline stream *gooseberry_stream_new(streams *all, int64_t id) {
    stream *st = check(calloc(1, sizeof *st));
    st->all = all;
    st->id = id;
    st->next = all->first;
    all->first = st;
    all->count++;
    gooseberry_stream_progress(st);
    append_field(&st->in, ":version", 8, all->version, strlen(all->version));
    return st;
}

static inline void release_input(stream *st) {
    if (st->fields) st->all->held -= st->in.len - st->fields;
    free(st->in.p);
    free(st->cookies.p);
    memset(&st->in, 0, sizeof st->in);
    memset(&st->cookies, 0, sizeof st->cookies);
    st->fields = 0;
}

static inline void gooseberry_stream_free(stream *st) {
    stream **at = &st->all->first;
    while (*at != st) at = &(*at)->next;
    *at = st->next;
    st->all->count--;
    if (st->request) st->all->core->cancel(st->all->loop, st->request);
    release_input(st);
    release(&st->head);
    release(&st->body);
    release(&st->trailers);
    release(&st->topics);
    release(&st->data);
    release(&st->later);
    free(st);
}

static inline stream *gooseberry_stream_stalled(streams *all) {
    int64_t now = gooseberry_now_ms();
    for (stream *st = all->first; st; st = st->next) if (now > st->deadline && !st->request) return st;
    return NULL;
}

// ---- the response -----------------------------------------------------------------

// Points f at the fields in b. Returns how many there are.
static inline size_t split_fields(const bytes *b, field *f, size_t max) {
    size_t n = 0, at = 0;
    while (at + 8 <= b->len && n < max) {
        f[n].name_len = read_u32(b->p + at);
        f[n].value_len = read_u32(b->p + at + 4);
        f[n].name = b->p + at + 8;
        f[n].value = f[n].name + f[n].name_len;
        at += 8 + f[n].name_len + f[n].value_len;
        n++;
    }
    return n;
}

static inline void respond(void *p, const uint8_t *fields, size_t fields_len, const uint8_t *body, size_t body_len) {
    stream *st = p;
    field f[MAX_RESPONSE_FIELDS];
    size_t n;
    st->request = NULL;
    st->answered = 1;
    release_input(st);
    append(&st->head, fields, fields_len);
    append(&st->body, body, body_len);
    n = split_fields(&st->head, f, MAX_RESPONSE_FIELDS);
    gooseberry_stream_progress(st);
    st->all->submit(st, f, n);
}

// Answers without asking Goose, and before the request is complete.
static inline void refuse(stream *st, const char *status, const char *why) {
    bytes fields = {0};
    char body[64];
    int n = snprintf(body, sizeof body, "{\"error\":\"%s\"}", why);
    append_field(&fields, ":status", 7, status, 3);
    append_field(&fields, "content-type", 12, "application/json", 16);
    respond(st, fields.p, fields.len, (const uint8_t *)body, (size_t)n);
    free(fields.p);
}

// ---- the request ------------------------------------------------------------------

static inline void gooseberry_stream_field(stream *st, const uint8_t *name, size_t name_len, const uint8_t *value, size_t value_len) {
    if (st->refused || st->answered) return;
    // Counted like SETTINGS_MAX_HEADER_LIST_SIZE counts them.
    if (st->in.len + st->cookies.len + name_len + value_len + 32 > MAX_FIELDS) { st->refused = 431; return; }
    if (name_len == 6 && !memcmp(name, "cookie", 6)) {
        if (st->cookies.len) append(&st->cookies, "; ", 2);
        append(&st->cookies, value, value_len);
    } else {
        append_field(&st->in, name, name_len, value, value_len);
    }
}

static inline void gooseberry_stream_end_fields(stream *st) {
    if (st->answered || st->fields) return;
    if (st->refused) { refuse(st, "431", "headers too large"); return; }
    if (st->cookies.len) append_field(&st->in, "cookie", 6, st->cookies.p, st->cookies.len);
    append_field(&st->in, "", 0, "", 0);
    st->fields = st->in.len;
}

static inline int gooseberry_stream_data(stream *st, const uint8_t *p, size_t n) {
    size_t max = (size_t)st->all->core->max_body;
    if (st->answered || !st->fields) return 1; // discarded
    gooseberry_stream_progress(st);
    if (st->in.len - st->fields + n > max) { refuse(st, "413", "body too large"); return 1; }
    if (st->all->held + n > max * 8) return 0;
    st->all->held += n;
    append(&st->in, p, n);
    return 1;
}

static inline void gooseberry_stream_end(stream *st) {
    st->complete = 1;
    if (st->answered || st->request || !st->fields) return;
    st->request = st->all->core->request(st->all->loop, st->all->conn, st, respond, st->in.p, st->in.len);
    release_input(st);
}

#endif
