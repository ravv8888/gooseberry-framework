// HTTP/2 with nghttp2, over plain TCP or TLS, and gRPC on top of it.

#include "h2.h"
#include "streams.h"

#include <config.h>
#include <nghttp2/nghttp2.h>

enum {
    KEEPALIVE_MS = 25 * 1000, // ping a client that has been silent this long
    MAX_BACKLOG  = 8 << 20,   // unsent messages at which a call that gets publications is ended
};

struct h2_session {
    streams          streams; // first, so that a stream leads here
    nghttp2_session *h2;
    int64_t          heard, pinged;
    int              stopping;
};

static stream *find(nghttp2_session *h2, int32_t id) { return nghttp2_session_get_stream_user_data(h2, id); }

static int begin_headers(nghttp2_session *h2, const nghttp2_frame *frame, void *user) {
    h2_session *s = user;
    if (frame->hd.type == NGHTTP2_HEADERS && frame->headers.cat == NGHTTP2_HCAT_REQUEST) {
        nghttp2_session_set_stream_user_data(h2, frame->hd.stream_id, gooseberry_stream_new(&s->streams, frame->hd.stream_id));
    }
    return 0;
}

static int header(nghttp2_session *h2, const nghttp2_frame *frame, const uint8_t *name, size_t name_len,
                  const uint8_t *value, size_t value_len, uint8_t flags, void *user) {
    stream *st = find(h2, frame->hd.stream_id);
    (void)flags;
    (void)user;
    // Trailers have no place in gooseberry::Req.
    if (st && frame->hd.type == NGHTTP2_HEADERS && frame->headers.cat == NGHTTP2_HCAT_REQUEST) {
        gooseberry_stream_field(st, name, name_len, value, value_len);
    }
    return 0;
}

// ---- gRPC: calls -----------------------------------------------------------------------
//
// A call is a stream of messages in both directions, so unlike other requests
// it goes to Goose message by message, as RPC events: the fields again, a byte
// of flags and the message. Goose answers with messages of its own and says
// whether the call goes on (gooseberry_rpc_reply).

enum { HAS_MESSAGE = 1, IS_LAST = 2, IS_FIRST = 4, IS_COMPRESSED = 8 }; // as in rpc.goose
enum { DEADLINE_EXCEEDED = 4, RESOURCE_EXHAUSTED = 8, INTERNAL = 13, UNAVAILABLE = 14 };

static size_t to_nv(const bytes *b, nghttp2_nv *nv, size_t max) {
    field f[MAX_RESPONSE_FIELDS];
    size_t n = split_fields(b, f, max);
    for (size_t i = 0; i < n; i++) {
        nv[i] = (nghttp2_nv){(uint8_t *)f[i].name, (uint8_t *)f[i].value, f[i].name_len, f[i].value_len, NGHTTP2_NV_FLAG_NONE};
    }
    return n;
}

static nghttp2_ssize read_body(nghttp2_session *h2, int32_t id, uint8_t *buf, size_t n, uint32_t *flags,
                               nghttp2_data_source *source, void *user);

static nghttp2_ssize read_messages(nghttp2_session *h2, stream *st, uint8_t *buf, size_t n, uint32_t *flags) {
    size_t left = st->body.len - st->sent;
    if (left == 0 && !st->finished) return NGHTTP2_ERR_DEFERRED;
    if (n > left) n = left;
    if (n) memcpy(buf, st->body.p + st->sent, n);
    st->sent += n;
    gooseberry_stream_progress(st);
    if (st->sent == st->body.len) {
        st->sent = st->body.len = 0;
        if (st->finished) {
            nghttp2_nv nv[MAX_RESPONSE_FIELDS];
            size_t count = to_nv(&st->trailers, nv, MAX_RESPONSE_FIELDS);
            *flags |= NGHTTP2_DATA_FLAG_EOF | NGHTTP2_DATA_FLAG_NO_END_STREAM;
            if (nghttp2_submit_trailer(h2, (int32_t)st->id, nv, count)) return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
        }
    }
    return (nghttp2_ssize)n;
}

// Sends what the call has to send so far. st->head has the response's fields.
static void rpc_send(stream *st) {
    nghttp2_session *h2 = st->all->session;
    int rv = 0;
    if (st->started) nghttp2_session_resume_data(h2, (int32_t)st->id); // an error means that it isn't waiting
    else {
        nghttp2_nv nv[MAX_RESPONSE_FIELDS];
        nghttp2_data_provider2 body = {{.ptr = st}, read_body};
        size_t n = to_nv(&st->head, nv, MAX_RESPONSE_FIELDS / 2);
        int alone = st->finished && st->body.len == 0; // then the trailers join them
        st->started = 1;
        if (alone) n += to_nv(&st->trailers, nv + n, MAX_RESPONSE_FIELDS / 2);
        rv = nghttp2_submit_response2(h2, (int32_t)st->id, nv, n, alone ? NULL : &body);
    }
    if (rv) nghttp2_submit_rst_stream(h2, 0, (int32_t)st->id, NGHTTP2_INTERNAL_ERROR);
}

static void rpc_finish(stream *st) {
    st->finished = 1;
    st->all->held -= st->in.len - st->fields; // further messages are of no interest
    st->in.len = st->fields;
    rpc_send(st);
}

static void rpc_fail(stream *st, int code, const char *why) {
    char number[12];
    if (st->finished) return;
    if (!st->started) {
        st->head.len = 0;
        append_field(&st->head, ":status", 7, "200", 3);
        append_field(&st->head, "content-type", 12, "application/grpc", 16);
    }
    st->trailers.len = 0;
    append_field(&st->trailers, "grpc-status", 11, number, (size_t)snprintf(number, sizeof number, "%d", code));
    append_field(&st->trailers, "grpc-message", 12, why, strlen(why)); // plain ASCII only
    rpc_finish(st);
}

// "100m" and the like, to milliseconds; 0 if it is malformed.
static int64_t parse_timeout(const field *f) {
    static const struct { char unit; int64_t ns; } units[] = {
        {'H', 3600000000000}, {'M', 60000000000}, {'S', 1000000000}, {'m', 1000000}, {'u', 1000}, {'n', 1},
    };
    int64_t n = 0;
    if (f->value_len < 2 || f->value_len > 9) return 0;
    for (size_t i = 0; i + 1 < f->value_len; i++) {
        if (f->value[i] < '0' || f->value[i] > '9') return 0;
        n = n * 10 + f->value[i] - '0';
    }
    for (size_t i = 0; i < sizeof units / sizeof *units; i++) {
        if (f->value[f->value_len - 1] == units[i].unit) return n > INT64_MAX / units[i].ns ? 0 : n * units[i].ns / 1000000 + 1;
    }
    return 0;
}

static int is(const uint8_t *p, size_t n, const char *s) { return n == strlen(s) && !memcmp(p, s, n); }

// Whether this is a call, once its fields are there.
static void rpc_begin(stream *st) {
    field f[256];
    size_t n = st->fields ? split_fields(&st->in, f, 256) : 0;
    int post = 0;
    for (size_t i = 0; i < n; i++) {
        if (is(f[i].name, f[i].name_len, ":method")) post = is(f[i].value, f[i].value_len, "POST");
        if (is(f[i].name, f[i].name_len, "content-type")) {
            st->rpc = is(f[i].value, f[i].value_len, "application/grpc") || is(f[i].value, f[i].value_len, "application/grpc+proto");
        }
        if (is(f[i].name, f[i].name_len, "grpc-timeout")) {
            int64_t ms = parse_timeout(&f[i]);
            if (ms) st->expires = gooseberry_now_ms() + ms;
        }
    }
    if (!post) st->rpc = 0;
}

// Queues the next message for Goose, or the end of them, if there is one.
static void rpc_check(stream *st) {
    size_t have = st->in.len - st->fields, len = 0;
    int whole, last;
    bytes event = {0};
    uint8_t flags;
    if (st->request || st->finished) return;
    if (have >= 5) {
        const uint8_t *p = st->in.p + st->fields;
        len = (size_t)p[1] << 24 | (size_t)p[2] << 16 | (size_t)p[3] << 8 | p[4];
        if (len > (size_t)st->all->core->max_body) { rpc_fail(st, RESOURCE_EXHAUSTED, "message too large"); return; }
    }
    whole = have >= 5 && have >= 5 + len;
    last = st->complete && have == (whole ? 5 + len : 0);
    if (!whole && !last) {
        if (st->complete) rpc_fail(st, INTERNAL, "incomplete message");
        return;
    }
    if (st->wait_end && !last) {
        if (whole && have > 5 + len) rpc_fail(st, INTERNAL, "more than one message");
        return;
    }
    if (!whole && st->told_end) return;
    flags = (uint8_t)((whole ? HAS_MESSAGE : 0) | (last ? IS_LAST : 0) | (st->told_first ? 0 : IS_FIRST));
    if (whole && st->in.p[st->fields]) flags |= IS_COMPRESSED;
    if (last) st->told_end = 1; // the end may also come while Goose works on this message
    append(&event, st->in.p, st->fields);
    append(&event, &flags, 1);
    if (whole) append(&event, st->in.p + st->fields + 5, len);
    st->request = gooseberry_rpc_request(st->all->loop, st->all->conn, st, event.p, event.len);
    release(&event);
}

static void rpc_data(stream *st, const uint8_t *p, size_t n) {
    size_t max = (size_t)st->all->core->max_body;
    if (st->finished) return;
    gooseberry_stream_progress(st);
    // The rest of one message and whatever came with it; Goose takes them as fast as it can.
    if (st->in.len - st->fields + n > max + 128 * 1024 || st->all->held + n > max * 8 + 128 * 1024) {
        rpc_fail(st, RESOURCE_EXHAUSTED, "too much at once");
        return;
    }
    st->all->held += n;
    append(&st->in, p, n);
    rpc_check(st);
}

void h2_rpc_reply(void *p, int act, const void *messages, size_t len, const void *head, size_t head_len,
                  const void *trailers, size_t trailers_len) {
    stream *st = p;
    st->request = NULL;
    st->running = 0;
    if (st->finished) return; // its deadline passed in the meantime
    if (act == RPC_WAIT) {
        st->wait_end = 1;
        rpc_check(st);
        return;
    }
    if (st->in.len - st->fields >= 5) { // the message that Goose has seen
        const uint8_t *m = st->in.p + st->fields;
        size_t size = 5 + ((size_t)m[1] << 24 | (size_t)m[2] << 16 | (size_t)m[3] << 8 | m[4]);
        memmove(st->in.p + st->fields, st->in.p + st->fields + size, st->in.len - st->fields - size);
        st->in.len -= size;
        st->all->held -= size;
    }
    st->told_first = 1;
    append(&st->body, messages, len);
    append(&st->body, st->later.p, st->later.len);
    release(&st->later);
    if (!st->started) { st->head.len = 0; append(&st->head, head, head_len); }
    gooseberry_stream_progress(st);
    if (act == RPC_FINISH) {
        st->trailers.len = 0;
        append(&st->trailers, trailers, trailers_len);
        rpc_finish(st);
        return;
    }
    rpc_send(st);
    if (((h2_session *)st->all)->stopping) rpc_fail(st, UNAVAILABLE, "the server is stopping");
    else rpc_check(st);
}

void h2_rpc_running(void *p) { ((stream *)p)->running = 1; }

void h2_rpc_crashed(void *p) {
    ((stream *)p)->request = NULL;
    ((stream *)p)->running = 0;
    rpc_fail(p, INTERNAL, "internal error");
}

bytes *h2_rpc_topics(void *p) { return &((stream *)p)->topics; }
bytes *h2_rpc_data(void *p) { return &((stream *)p)->data; }

int h2_publish(h2_session *s, const void *topic, size_t topic_len, const void *message, size_t len) {
    int any = 0;
    for (stream *st = s->streams.first; st; st = st->next) {
        if (!st->rpc || !(st->started || st->running) || st->finished || find_topic(&st->topics, topic, topic_len) < 0) continue;
        any = 1;
        if (st->body.len - st->sent + st->later.len > MAX_BACKLOG) { rpc_fail(st, RESOURCE_EXHAUSTED, "the client is too slow"); continue; }
        if (st->sent > st->body.len / 2) { consume(&st->body, st->sent); st->sent = 0; }
        if (st->running) { append(&st->later, message, len); continue; } // after the handler's own
        append(&st->body, message, len);
        rpc_send(st);
    }
    return any;
}

// ---- frames that come in -----------------------------------------------------------------

static int frame_received(nghttp2_session *h2, const nghttp2_frame *frame, void *user) {
    stream *st;
    (void)user;
    if (frame->hd.type != NGHTTP2_HEADERS && frame->hd.type != NGHTTP2_DATA) return 0;
    st = find(h2, frame->hd.stream_id);
    if (!st) return 0;
    if (frame->hd.type == NGHTTP2_HEADERS) {
        gooseberry_stream_end_fields(st);
        if (!st->rpc) rpc_begin(st);
    }
    if (st->rpc) {
        if (frame->hd.flags & NGHTTP2_FLAG_END_STREAM) st->complete = 1;
        rpc_check(st);
    } else if (frame->hd.flags & NGHTTP2_FLAG_END_STREAM) gooseberry_stream_end(st);
    return 0;
}

static int data_received(nghttp2_session *h2, uint8_t flags, int32_t id, const uint8_t *p, size_t n, void *user) {
    stream *st = find(h2, id);
    (void)flags;
    (void)user;
    if (st && st->rpc) { rpc_data(st, p, n); return 0; }
    if (st && !gooseberry_stream_data(st, p, n)) nghttp2_submit_rst_stream(h2, 0, id, NGHTTP2_ENHANCE_YOUR_CALM);
    return 0;
}

static int frame_sent(nghttp2_session *h2, const nghttp2_frame *frame, void *user) {
    (void)user;
    // Answered before the request was complete: tell the client to stop sending.
    if ((frame->hd.type == NGHTTP2_HEADERS || frame->hd.type == NGHTTP2_DATA) &&
        (frame->hd.flags & NGHTTP2_FLAG_END_STREAM) &&
        nghttp2_session_get_stream_remote_close(h2, frame->hd.stream_id) == 0) {
        nghttp2_submit_rst_stream(h2, 0, frame->hd.stream_id, NGHTTP2_NO_ERROR);
    }
    return 0;
}

static int stream_closed(nghttp2_session *h2, int32_t id, uint32_t code, void *user) {
    stream *st = find(h2, id);
    (void)code;
    (void)user;
    if (st) gooseberry_stream_free(st);
    return 0;
}

static nghttp2_ssize read_body(nghttp2_session *h2, int32_t id, uint8_t *buf, size_t n, uint32_t *flags,
                               nghttp2_data_source *source, void *user) {
    stream *st = source->ptr;
    size_t left = st->body.len - st->sent;
    if (st->rpc) return read_messages(h2, st, buf, n, flags);
    (void)h2;
    (void)id;
    (void)user;
    if (n > left) n = left;
    if (n) memcpy(buf, st->body.p + st->sent, n);
    st->sent += n;
    if (st->sent == st->body.len) *flags |= NGHTTP2_DATA_FLAG_EOF;
    gooseberry_stream_progress(st);
    return (nghttp2_ssize)n;
}

static void submit(stream *st, const field *f, size_t n) {
    nghttp2_nv nv[MAX_RESPONSE_FIELDS];
    nghttp2_data_provider2 body = {{.ptr = st}, read_body};
    for (size_t i = 0; i < n; i++) {
        nv[i] = (nghttp2_nv){(uint8_t *)f[i].name, (uint8_t *)f[i].value, f[i].name_len, f[i].value_len, NGHTTP2_NV_FLAG_NONE};
    }
    if (nghttp2_submit_response2(st->all->session, (int32_t)st->id, nv, n, st->body.len ? &body : NULL)) {
        nghttp2_submit_rst_stream(st->all->session, 0, (int32_t)st->id, NGHTTP2_INTERNAL_ERROR);
    }
}

// ---- called by net.c -------------------------------------------------------------------------

h2_session *h2_new(const gooseberry_core *core, void *loop, void *conn) {
    h2_session *s = check(calloc(1, sizeof *s));
    static const nghttp2_settings_entry settings[] = {
        {NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, MAX_STREAMS},
        {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, WINDOW},
        {NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE, MAX_FIELDS * 4}, // up to there, a 431 rather than a reset
    };
    nghttp2_session_callbacks *cb;
    if (nghttp2_session_callbacks_new(&cb)) { free(s); return NULL; }
    nghttp2_session_callbacks_set_on_begin_headers_callback(cb, begin_headers);
    nghttp2_session_callbacks_set_on_header_callback(cb, header);
    nghttp2_session_callbacks_set_on_frame_recv_callback(cb, frame_received);
    nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cb, data_received);
    nghttp2_session_callbacks_set_on_frame_send_callback(cb, frame_sent);
    nghttp2_session_callbacks_set_on_stream_close_callback(cb, stream_closed);
    if (nghttp2_session_server_new(&s->h2, cb, s)) s->h2 = NULL;
    nghttp2_session_callbacks_del(cb);
    if (!s->h2) { free(s); return NULL; }
    gooseberry_streams_init(&s->streams, core, loop, conn, s->h2, "HTTP/2", submit);
    s->heard = s->pinged = gooseberry_now_ms();
    if (nghttp2_submit_settings(s->h2, 0, settings, sizeof settings / sizeof *settings) ||
        nghttp2_session_set_local_window_size(s->h2, 0, 0, WINDOW * 4)) {
        h2_free(s);
        return NULL;
    }
    return s;
}

void h2_free(h2_session *s) {
    nghttp2_session_del(s->h2); // doesn't call stream_closed
    gooseberry_streams_free(&s->streams);
    free(s);
}

// Protocol errors don't show here: nghttp2 answers them with a GOAWAY.
int h2_input(h2_session *s, const void *p, size_t n) {
    s->heard = gooseberry_now_ms();
    return nghttp2_session_mem_recv2(s->h2, p, n) >= 0;
}

int64_t h2_output(h2_session *s, const uint8_t **out) { return nghttp2_session_mem_send2(s->h2, out); }

int h2_done(h2_session *s) { return !nghttp2_session_want_read(s->h2) && !nghttp2_session_want_write(s->h2); }

void h2_stop(h2_session *s) {
    s->stopping = 1;
    nghttp2_submit_goaway(s->h2, 0, nghttp2_session_get_last_proc_stream_id(s->h2), NGHTTP2_NO_ERROR, NULL, 0);
    // A call may go on for ever: end those that aren't about to be answered.
    for (stream *st = s->streams.first; st; st = st->next) {
        if (st->rpc && !st->request) rpc_fail(st, UNAVAILABLE, "the server is stopping");
    }
}

void h2_tick(h2_session *s) {
    int64_t now = gooseberry_now_ms();
    stream *st;
    for (st = s->streams.first; st; st = st->next) {
        if (!st->rpc) continue;
        if (st->expires && now > st->expires) rpc_fail(st, DEADLINE_EXCEEDED, "deadline exceeded");
        // An open call may rest, but not in the middle of a message.
        if (st->in.len == st->fields && !st->wait_end && st->sent == st->body.len) gooseberry_stream_progress(st);
    }
    while ((st = gooseberry_stream_stalled(&s->streams))) {
        gooseberry_stream_progress(st); // not again before the reset has gone out
        nghttp2_submit_rst_stream(s->h2, 0, (int32_t)st->id, NGHTTP2_CANCEL);
    }
    if (now - s->heard > KEEPALIVE_MS && now - s->pinged > KEEPALIVE_MS) {
        s->pinged = now;
        nghttp2_submit_ping(s->h2, 0, NULL);
    }
}
