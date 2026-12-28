// HTTP/3: ngtcp2 for QUIC, nghttp3 for HTTP, picotls for the handshake (with
// OpenSSL's cryptography: before 3.5 its own TLS cannot be used for QUIC).
//
// Every loop has a UDP socket of its own on the shared port and the kernel
// spreads clients over them. A client whose address changes may thus end up at
// another loop, which doesn't know it: the stateless reset it answers with
// makes the client connect anew at once.

#ifdef __linux__
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#define __APPLE_USE_RFC_3542
#endif

#include "quic.h"
#include "streams.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <nghttp3/nghttp3.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_picotls.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <picotls.h>
#include <picotls/openssl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum {
    MAX_CLIENTS = 4096, // per loop
    BUCKETS     = 8192,
    CID_LEN     = 16,
    PACKET      = 1500,
    BATCH       = 128,  // packets read before others get a turn
};

typedef struct client client;

typedef struct cid_entry { // a connection ID that leads to a client
    struct cid_entry *next;  // in the bucket
    struct cid_entry *other; // of the same client
    client           *c;
    ngtcp2_cid        id;
} cid_entry;

typedef struct {
    int              fd;
    uint16_t         port;
    const gooseberry_core *core;
    void            *loop;
    client          *clients;
    int              count;
    int              stopping;
    int64_t          sweep_at;
    cid_entry       *table[BUCKETS];
    // A packet that the full socket did not take.
    struct sockaddr_in held_from, held_to;
    size_t             held;
    uint8_t            held_data[PACKET];
} server;

struct client {
    client                   *next;
    server                   *q;
    ngtcp2_conn              *conn;
    nghttp3_conn             *h3; // from the end of the handshake
    ngtcp2_crypto_conn_ref    ref;
    ngtcp2_crypto_picotls_ctx tls;
    ptls_raw_extension_t      extensions[2];
    ngtcp2_ccerr              error;
    cid_entry                *cids;
    streams                   streams;
    int                       dirty; // may have something to send
};

static ptls_context_t                  tls_ctx;
static ptls_openssl_sign_certificate_t signer;
static uint8_t                         secret[32]; // for stateless resets
static uint64_t                        seeds[2];   // of the table's hash

static ngtcp2_tstamp now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (ngtcp2_tstamp)t.tv_sec * NGTCP2_SECONDS + (ngtcp2_tstamp)t.tv_nsec;
}

static void random_bytes(uint8_t *p, size_t n) {
    if (RAND_bytes(p, (int)n) != 1) { fputs("gooseberry: no random numbers\n", stderr); exit(1); }
}

// ---- connection IDs -------------------------------------------------------------------

// Seeded, since clients choose the IDs of their first packets.
static size_t bucket(const uint8_t *p, size_t n) {
    uint64_t h = seeds[0] ^ n;
    for (size_t i = 0; i < n; i++) {
        h = (h ^ p[i]) * (seeds[1] | 1);
        h ^= h >> 29;
    }
    return h % BUCKETS;
}

static client *find_client(server *q, const uint8_t *p, size_t n) {
    for (cid_entry *e = q->table[bucket(p, n)]; e; e = e->next) {
        if (e->id.datalen == n && !memcmp(e->id.data, p, n)) return e->c;
    }
    return NULL;
}

static int add_cid(client *c, const ngtcp2_cid *id) {
    cid_entry *e = calloc(1, sizeof *e), **at = &c->q->table[bucket(id->data, id->datalen)];
    if (!e) return 0;
    e->c = c;
    e->id = *id;
    e->next = *at;
    *at = e;
    e->other = c->cids;
    c->cids = e;
    return 1;
}

static void remove_cid(client *c, const ngtcp2_cid *id) {
    for (cid_entry **own = &c->cids; *own; own = &(*own)->other) {
        cid_entry *e = *own;
        if (!ngtcp2_cid_eq(&e->id, id)) continue;
        cid_entry **at = &c->q->table[bucket(id->data, id->datalen)];
        while (*at != e) at = &(*at)->next;
        *at = e->next;
        *own = e->other;
        free(e);
        return;
    }
}

static void remove_client(client *c) {
    client **at = &c->q->clients;
    while (*at != c) at = &(*at)->next;
    *at = c->next;
    c->q->count--;
    while (c->cids) { ngtcp2_cid id = c->cids->id; remove_cid(c, &id); }
    // The libraries refer to the responses until they are gone.
    if (c->h3) nghttp3_conn_del(c->h3);
    if (c->conn) ngtcp2_conn_del(c->conn);
    gooseberry_streams_free(&c->streams);
    if (c->tls.ptls) {
        ngtcp2_crypto_picotls_deconfigure_session(&c->tls);
        ptls_free(c->tls.ptls);
    }
    free(c);
}

// ---- the socket -----------------------------------------------------------------------

// 0 when the socket is full.
static int send_packet(server *q, const struct sockaddr_in *from, const struct sockaddr_in *to, const uint8_t *p, size_t n) {
    struct iovec iov = {(void *)p, n};
    union { struct cmsghdr h; char space[CMSG_SPACE(sizeof(struct in_pktinfo))]; } control;
    struct msghdr m = {0};
    struct cmsghdr *h;
    struct in_pktinfo info = {0};
    m.msg_name = (void *)to;
    m.msg_namelen = sizeof *to;
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    // Answer from the address the client wrote to: a host may have several.
    memset(&control, 0, sizeof control);
    m.msg_control = &control;
    m.msg_controllen = sizeof control.space;
    h = CMSG_FIRSTHDR(&m);
    h->cmsg_level = IPPROTO_IP;
    h->cmsg_type = IP_PKTINFO;
    h->cmsg_len = CMSG_LEN(sizeof info);
    info.ipi_spec_dst = from->sin_addr;
    memcpy(CMSG_DATA(h), &info, sizeof info);
    while (sendmsg(q->fd, &m, 0) < 0) {
        if (errno == EINTR) continue;
        // Any other error loses the packet, which QUIC can bear.
        return errno != EAGAIN && errno != EWOULDBLOCK && errno != ENOBUFS;
    }
    return 1;
}

static void send_or_hold(server *q, const struct sockaddr_in *from, const struct sockaddr_in *to, const uint8_t *p, size_t n) {
    if (send_packet(q, from, to, p, n)) return;
    q->held_from = *from;
    q->held_to = *to;
    q->held = n;
    memcpy(q->held_data, p, n);
}

static int receive_packet(server *q, struct sockaddr_in *to, struct sockaddr_in *from, uint8_t *p, size_t size) {
    struct iovec iov = {p, size};
    union { struct cmsghdr h; char space[256]; } control;
    struct msghdr m = {0};
    ssize_t n;
    m.msg_name = from;
    m.msg_namelen = sizeof *from;
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = &control;
    m.msg_controllen = sizeof control;
    do n = recvmsg(q->fd, &m, 0); while (n < 0 && errno == EINTR);
    if (n < 0) return -1;
    memset(to, 0, sizeof *to);
    to->sin_family = AF_INET;
    to->sin_port = q->port;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&m); h; h = CMSG_NXTHDR(&m, h)) {
        if (h->cmsg_level == IPPROTO_IP && h->cmsg_type == IP_PKTINFO) {
            struct in_pktinfo info;
            memcpy(&info, CMSG_DATA(h), sizeof info);
            to->sin_addr = info.ipi_addr;
        }
    }
    return m.msg_flags & MSG_TRUNC ? 0 : (int)n;
}

// ---- HTTP/3 -----------------------------------------------------------------------------

static int h3_failed(client *c, int rv) {
    ngtcp2_ccerr_set_application_error(&c->error, nghttp3_err_infer_quic_app_error_code(rv), NULL, 0);
    return NGTCP2_ERR_CALLBACK_FAILURE;
}

static void consumed(client *c, int64_t id, size_t n) {
    ngtcp2_conn_extend_max_stream_offset(c->conn, id, n);
    ngtcp2_conn_extend_max_offset(c->conn, n);
}

static int h3_begin_headers(nghttp3_conn *h3, int64_t id, void *user, void *stream_user) {
    client *c = user;
    (void)stream_user;
    nghttp3_conn_set_stream_user_data(h3, id, gooseberry_stream_new(&c->streams, id));
    return 0;
}

static int h3_header(nghttp3_conn *h3, int64_t id, int32_t token, nghttp3_rcbuf *name, nghttp3_rcbuf *value,
                     uint8_t flags, void *user, void *stream_user) {
    nghttp3_vec n = nghttp3_rcbuf_get_buf(name), v = nghttp3_rcbuf_get_buf(value);
    (void)h3, (void)id, (void)token, (void)flags, (void)user;
    if (stream_user) gooseberry_stream_field(stream_user, n.base, n.len, v.base, v.len);
    return 0;
}

static int h3_end_headers(nghttp3_conn *h3, int64_t id, int fin, void *user, void *stream_user) {
    (void)h3, (void)id, (void)fin, (void)user;
    if (stream_user) gooseberry_stream_end_fields(stream_user);
    return 0;
}

static int h3_data(nghttp3_conn *h3, int64_t id, const uint8_t *p, size_t n, void *user, void *stream_user) {
    client *c = user;
    (void)h3;
    consumed(c, id, n);
    if (stream_user && !gooseberry_stream_data(stream_user, p, n)) {
        ngtcp2_conn_shutdown_stream(c->conn, 0, id, NGHTTP3_H3_EXCESSIVE_LOAD);
    }
    return 0;
}

static int h3_deferred_consume(nghttp3_conn *h3, int64_t id, size_t n, void *user, void *stream_user) {
    (void)h3, (void)stream_user;
    consumed(user, id, n);
    return 0;
}

static int h3_end_stream(nghttp3_conn *h3, int64_t id, void *user, void *stream_user) {
    (void)h3, (void)id, (void)user;
    if (stream_user) gooseberry_stream_end(stream_user);
    return 0;
}

static int h3_stop_sending(nghttp3_conn *h3, int64_t id, uint64_t code, void *user, void *stream_user) {
    (void)h3, (void)stream_user;
    ngtcp2_conn_shutdown_stream_read(((client *)user)->conn, 0, id, code);
    return 0;
}

static int h3_reset_stream(nghttp3_conn *h3, int64_t id, uint64_t code, void *user, void *stream_user) {
    (void)h3, (void)stream_user;
    ngtcp2_conn_shutdown_stream_write(((client *)user)->conn, 0, id, code);
    return 0;
}

static int h3_acked(nghttp3_conn *h3, int64_t id, uint64_t n, void *user, void *stream_user) {
    (void)h3, (void)id, (void)n, (void)user;
    if (stream_user) gooseberry_stream_progress(stream_user);
    return 0;
}

static int h3_stream_close(nghttp3_conn *h3, uint32_t flags, int64_t id, uint64_t rx, uint64_t tx, void *user, void *stream_user) {
    (void)h3, (void)flags, (void)id, (void)rx, (void)tx, (void)user;
    if (stream_user) gooseberry_stream_free(stream_user);
    return 0;
}

// The whole body at once: it stays where it is until the stream is closed.
static nghttp3_ssize read_body(nghttp3_conn *h3, int64_t id, nghttp3_vec *vec, size_t count, uint32_t *flags, void *user,
                               void *stream_user) {
    stream *st = stream_user;
    (void)h3, (void)id, (void)count, (void)user;
    *flags |= NGHTTP3_DATA_FLAG_EOF;
    vec[0].base = st->body.p;
    vec[0].len = st->body.len;
    return 1;
}

static void submit(stream *st, const field *f, size_t n) {
    client *c = st->all->session;
    nghttp3_nv nv[MAX_RESPONSE_FIELDS];
    nghttp3_data_reader body = {read_body};
    for (size_t i = 0; i < n; i++) {
        nv[i] = (nghttp3_nv){f[i].name, f[i].value, f[i].name_len, f[i].value_len, NGHTTP3_NV_FLAG_NONE};
    }
    if (nghttp3_conn_submit_response(c->h3, st->id, nv, n, st->body.len ? &body : NULL)) {
        ngtcp2_conn_shutdown_stream(c->conn, 0, st->id, NGHTTP3_H3_INTERNAL_ERROR);
    } else if (!st->complete) { // tell the client to stop sending
        ngtcp2_conn_shutdown_stream_read(c->conn, 0, st->id, NGHTTP3_H3_NO_ERROR);
    }
    c->dirty = 1;
}

static int start_h3(client *c) {
    static const nghttp3_callbacks callbacks = {
        .acked_stream_data = h3_acked,
        .recv_data = h3_data,
        .deferred_consume = h3_deferred_consume,
        .begin_headers = h3_begin_headers,
        .recv_header = h3_header,
        .end_headers = h3_end_headers,
        .stop_sending = h3_stop_sending,
        .end_stream = h3_end_stream,
        .reset_stream = h3_reset_stream,
        .rand = random_bytes,
        .stream_close2 = h3_stream_close,
    };
    nghttp3_settings settings;
    int64_t control, encoder, decoder;
    nghttp3_settings_default(&settings);
    settings.max_field_section_size = MAX_FIELDS * 4; // up to there, a 431 rather than a reset
    settings.qpack_max_dtable_capacity = 4096;
    settings.qpack_blocked_streams = MAX_STREAMS;
    if (nghttp3_conn_server_new(&c->h3, &callbacks, &settings, nghttp3_mem_default(), c)) return 0;
    nghttp3_conn_set_max_client_streams_bidi(c->h3, MAX_STREAMS);
    return !ngtcp2_conn_open_uni_stream(c->conn, &control, NULL) && !nghttp3_conn_bind_control_stream(c->h3, control) &&
           !ngtcp2_conn_open_uni_stream(c->conn, &encoder, NULL) && !ngtcp2_conn_open_uni_stream(c->conn, &decoder, NULL) &&
           !nghttp3_conn_bind_qpack_streams(c->h3, encoder, decoder);
}

// ---- QUIC -------------------------------------------------------------------------------

static ngtcp2_conn *get_conn(ngtcp2_crypto_conn_ref *ref) { return ((client *)ref->user_data)->conn; }

static void quic_rand(uint8_t *p, size_t n, const ngtcp2_rand_ctx *ctx) {
    (void)ctx;
    random_bytes(p, n);
}

static int new_cid(ngtcp2_conn *conn, ngtcp2_cid *id, ngtcp2_stateless_reset_token *token, size_t len, void *user) {
    (void)conn;
    id->datalen = len;
    random_bytes(id->data, len);
    if (ngtcp2_crypto_generate_stateless_reset_token(token->data, secret, sizeof secret, id) || !add_cid(user, id)) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    return 0;
}

static int retire_cid(ngtcp2_conn *conn, const ngtcp2_cid *id, void *user) {
    (void)conn;
    remove_cid(user, id);
    return 0;
}

static int tx_key(ngtcp2_conn *conn, ngtcp2_encryption_level level, void *user) {
    (void)conn;
    return level == NGTCP2_ENCRYPTION_LEVEL_1RTT && !start_h3(user) ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

static int stream_data(ngtcp2_conn *conn, uint32_t flags, int64_t id, uint64_t offset, const uint8_t *p, size_t n,
                       void *user, void *stream_user) {
    client *c = user;
    nghttp3_ssize used;
    (void)offset, (void)stream_user;
    if (!c->h3) return 0;
    used = nghttp3_conn_read_stream2(c->h3, id, p, n, flags & NGTCP2_STREAM_DATA_FLAG_FIN, ngtcp2_conn_get_timestamp(conn));
    if (used < 0) return h3_failed(c, (int)used);
    consumed(c, id, (size_t)used);
    return 0;
}

static int acked_data(ngtcp2_conn *conn, int64_t id, uint64_t offset, uint64_t n, void *user, void *stream_user) {
    client *c = user;
    int rv = c->h3 ? nghttp3_conn_add_ack_offset(c->h3, id, n) : 0;
    (void)conn, (void)offset, (void)stream_user;
    return rv ? h3_failed(c, rv) : 0;
}

static int stream_closed(ngtcp2_conn *conn, uint32_t flags, int64_t id, uint64_t rx, uint64_t tx, void *user, void *stream_user) {
    client *c = user;
    uint32_t f = 0;
    int rv;
    (void)stream_user;
    if (ngtcp2_is_bidi_stream(id) && !ngtcp2_conn_is_local_stream2(conn, id)) ngtcp2_conn_extend_max_streams_bidi(conn, 1);
    if (!c->h3) return 0;
    if (flags & NGTCP2_STREAM_CLOSE2_FLAG_RX_APP_ERROR_CODE_SET) f |= NGHTTP3_STREAM_CLOSE_FLAG_RX_APP_ERROR_CODE_SET;
    if (flags & NGTCP2_STREAM_CLOSE2_FLAG_TX_APP_ERROR_CODE_SET) f |= NGHTTP3_STREAM_CLOSE_FLAG_TX_APP_ERROR_CODE_SET;
    rv = nghttp3_conn_close_stream2(c->h3, f, id, rx, tx);
    return rv && rv != NGHTTP3_ERR_STREAM_NOT_FOUND ? h3_failed(c, rv) : 0;
}

static int stream_reset(ngtcp2_conn *conn, int64_t id, uint64_t size, uint64_t code, void *user, void *stream_user) {
    client *c = user;
    int rv = c->h3 ? nghttp3_conn_shutdown_stream_read(c->h3, id) : 0;
    (void)size, (void)code, (void)stream_user;
    if (rv) return h3_failed(c, rv);
    if (!ngtcp2_is_bidi_stream(id)) return 0;
    // A request that will never be complete gets no answer, so end our side too.
    for (stream *st = c->streams.first; st; st = st->next) if (st->id == id && st->answered) return 0;
    ngtcp2_conn_shutdown_stream_write(conn, 0, id, NGHTTP3_H3_REQUEST_CANCELLED);
    return 0;
}

static int more_streams(ngtcp2_conn *conn, uint64_t max, void *user) {
    client *c = user;
    (void)conn;
    if (c->h3) nghttp3_conn_set_max_client_streams_bidi(c->h3, max);
    return 0;
}

static int more_stream_data(ngtcp2_conn *conn, int64_t id, uint64_t max, void *user, void *stream_user) {
    client *c = user;
    (void)conn, (void)max, (void)stream_user;
    if (c->h3) nghttp3_conn_unblock_stream(c->h3, id);
    return 0;
}

static client *accept_client(server *q, const ngtcp2_path *path, const ngtcp2_pkt_hd *hd) {
    static const ngtcp2_callbacks callbacks = {
        .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb,
        .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
        .encrypt = ngtcp2_crypto_encrypt_cb,
        .decrypt = ngtcp2_crypto_decrypt_cb,
        .hp_mask = ngtcp2_crypto_hp_mask_cb,
        .recv_stream_data = stream_data,
        .acked_stream_data_offset = acked_data,
        .rand = quic_rand,
        .remove_connection_id = retire_cid,
        .update_key = ngtcp2_crypto_update_key_cb,
        .stream_reset = stream_reset,
        .extend_max_remote_streams_bidi = more_streams,
        .extend_max_stream_data = more_stream_data,
        .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
        .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
        .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
        .recv_tx_key = tx_key,
        .get_new_connection_id2 = new_cid,
        .get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb,
        .stream_close2 = stream_closed,
    };
    ngtcp2_settings settings;
    ngtcp2_transport_params params;
    ngtcp2_cid id = {.datalen = CID_LEN};
    client *c;
    if (q->count >= MAX_CLIENTS || !(c = calloc(1, sizeof *c))) return NULL;
    c->q = q;
    c->next = q->clients;
    q->clients = c;
    q->count++;
    gooseberry_streams_init(&c->streams, q->core, q->loop, NULL, c, "HTTP/3", submit);
    ngtcp2_ccerr_default(&c->error);

    random_bytes(id.data, id.datalen);
    ngtcp2_settings_default(&settings);
    settings.initial_ts = now_ns();
    settings.handshake_timeout = 10 * NGTCP2_SECONDS;
    ngtcp2_transport_params_default(&params);
    params.initial_max_stream_data_bidi_remote = WINDOW;
    params.initial_max_stream_data_uni = 64 * 1024;
    params.initial_max_data = WINDOW * 4;
    params.initial_max_streams_bidi = MAX_STREAMS;
    params.initial_max_streams_uni = 3; // control and QPACK
    params.max_idle_timeout = 30 * NGTCP2_SECONDS;
    params.original_dcid = hd->dcid;
    params.original_dcid_present = 1;
    params.stateless_reset_token_present = 1;
    if (ngtcp2_crypto_generate_stateless_reset_token(params.stateless_reset_token, secret, sizeof secret, &id) ||
        ngtcp2_conn_server_new(&c->conn, &hd->scid, &id, path, hd->version, &callbacks, &settings, &params, NULL, c)) {
        c->conn = NULL;
        remove_client(c);
        return NULL;
    }
    ngtcp2_crypto_picotls_ctx_init(&c->tls);
    c->tls.ptls = ptls_server_new(&tls_ctx);
    c->ref.get_conn = get_conn;
    c->ref.user_data = c;
    c->extensions[0].type = c->extensions[1].type = UINT16_MAX;
    c->tls.handshake_properties.additional_extensions = c->extensions;
    if (!c->tls.ptls) { remove_client(c); return NULL; }
    *ptls_get_data_ptr(c->tls.ptls) = &c->ref;
    if (ngtcp2_crypto_picotls_configure_server_session(&c->tls) || !add_cid(c, &hd->dcid) || !add_cid(c, &id)) {
        remove_client(c);
        return NULL;
    }
    ngtcp2_conn_set_tls_native_handle(c->conn, &c->tls);
    return c;
}

// Tells the client why and forgets it. Late packets get a stateless reset.
static void close_client(client *c) {
    uint8_t packet[PACKET];
    ngtcp2_path_storage path;
    ngtcp2_pkt_info info;
    ngtcp2_ssize n;
    ngtcp2_path_storage_zero(&path);
    n = ngtcp2_conn_write_connection_close(c->conn, &path.path, &info, packet, sizeof packet, &c->error, now_ns());
    if (n > 0 && !c->q->held) {
        send_packet(c->q, (struct sockaddr_in *)path.path.local.addr, (struct sockaddr_in *)path.path.remote.addr, packet, (size_t)n);
    }
    remove_client(c);
}

static void close_after(client *c, int rv) {
    if (rv == NGTCP2_ERR_DRAINING || rv == NGTCP2_ERR_DROP_CONN || rv == NGTCP2_ERR_IDLE_CLOSE ||
        rv == NGTCP2_ERR_HANDSHAKE_TIMEOUT || rv == NGTCP2_ERR_RETRY) {
        remove_client(c);
        return;
    }
    if (!c->error.error_code) {
        if (rv == NGTCP2_ERR_CRYPTO) ngtcp2_ccerr_set_tls_alert(&c->error, ngtcp2_conn_get_tls_alert2(c->conn), NULL, 0);
        else ngtcp2_ccerr_set_liberr(&c->error, rv, NULL, 0);
    }
    close_client(c);
}

// One packet with whatever is due, over all streams. 0: nothing for now.
static ngtcp2_ssize write_packet(client *c, ngtcp2_path *path, uint8_t *out, size_t size, ngtcp2_tstamp now) {
    ngtcp2_pkt_info info;
    for (;;) {
        nghttp3_vec vec[16];
        int64_t id = -1;
        int fin = 0, rv;
        nghttp3_ssize count = 0;
        ngtcp2_ssize taken, n;
        uint32_t flags = NGTCP2_WRITE_STREAM_FLAG_MORE;
        if (c->h3 && ngtcp2_conn_get_max_data_left2(c->conn)) {
            count = nghttp3_conn_writev_stream(c->h3, &id, &fin, vec, 16);
            if (count < 0) return h3_failed(c, (int)count);
        }
        if (fin) flags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
        n = ngtcp2_conn_writev_stream(c->conn, path, &info, out, size, &taken, flags, id, (const ngtcp2_vec *)vec,
                                      (size_t)count, now);
        if (n == NGTCP2_ERR_STREAM_DATA_BLOCKED) { nghttp3_conn_block_stream(c->h3, id); continue; }
        if (n == NGTCP2_ERR_STREAM_SHUT_WR || n == NGTCP2_ERR_STREAM_NOT_FOUND) {
            nghttp3_conn_shutdown_stream_write(c->h3, id);
            continue;
        }
        if (n < 0 && n != NGTCP2_ERR_WRITE_MORE) return n;
        if (taken >= 0 && (rv = nghttp3_conn_add_write_offset(c->h3, id, (size_t)taken))) return h3_failed(c, rv);
        if (n != NGTCP2_ERR_WRITE_MORE) return n;
    }
}

static void flush(client *c) {
    uint8_t packet[PACKET];
    ngtcp2_tstamp now = now_ns();
    size_t sent = 0, burst = ngtcp2_conn_get_send_quantum2(c->conn);
    c->dirty = 0;
    while (sent < burst) {
        ngtcp2_path_storage path;
        size_t size = ngtcp2_conn_get_max_tx_udp_payload_size2(c->conn);
        ngtcp2_ssize n;
        ngtcp2_path_storage_zero(&path);
        n = write_packet(c, &path.path, packet, size < sizeof packet ? size : sizeof packet, now);
        if (n < 0) { close_after(c, (int)n); return; }
        if (n == 0) break;
        sent += (size_t)n;
        send_or_hold(c->q, (struct sockaddr_in *)path.path.local.addr, (struct sockaddr_in *)path.path.remote.addr, packet, (size_t)n);
        if (c->q->held) { c->dirty = 1; break; }
    }
    // Sets when the next burst is due, which ngtcp2_conn_get_expiry then tells.
    ngtcp2_conn_update_pkt_tx_time(c->conn, now);
}

static void handle_packet(server *q, const struct sockaddr_in *to, const struct sockaddr_in *from, const uint8_t *p, size_t n) {
    ngtcp2_path path = {{(ngtcp2_sockaddr *)to, sizeof *to}, {(ngtcp2_sockaddr *)from, sizeof *from}, NULL};
    ngtcp2_pkt_info info = {0};
    ngtcp2_version_cid ids;
    ngtcp2_pkt_hd hd;
    uint8_t reply[256];
    ngtcp2_ssize size;
    client *c;
    int rv = ngtcp2_pkt_decode_version_cid(&ids, p, n, CID_LEN);
    if (rv == NGTCP2_ERR_VERSION_NEGOTIATION) {
        static const uint32_t versions[] = {NGTCP2_PROTO_VER_V1, NGTCP2_PROTO_VER_V2};
        uint8_t r;
        if (n < NGTCP2_MAX_UDP_PAYLOAD_SIZE) return; // or we would amplify
        random_bytes(&r, 1);
        size = ngtcp2_pkt_write_version_negotiation(reply, sizeof reply, r, ids.scid, ids.scidlen, ids.dcid, ids.dcidlen, versions, 2);
        if (size > 0 && !q->held) send_packet(q, to, from, reply, (size_t)size);
        return;
    }
    if (rv) return;
    c = find_client(q, ids.dcid, ids.dcidlen);
    if (!c) {
        if (!(p[0] & 0x80)) { // of a connection that we no longer or never had
            ngtcp2_cid id;
            ngtcp2_stateless_reset_token token;
            uint8_t noise[NGTCP2_MIN_STATELESS_RESET_RANDLEN + 8];
            if (n <= sizeof noise + NGTCP2_STATELESS_RESET_TOKENLEN || q->held) return; // always answer with less
            ngtcp2_cid_init(&id, ids.dcid, ids.dcidlen);
            random_bytes(noise, sizeof noise);
            if (ngtcp2_crypto_generate_stateless_reset_token(token.data, secret, sizeof secret, &id)) return;
            size = ngtcp2_pkt_write_stateless_reset2(reply, sizeof reply, &token, noise, sizeof noise);
            if (size > 0) send_packet(q, to, from, reply, (size_t)size);
            return;
        }
        if (q->stopping || ngtcp2_accept(&hd, p, n) || !(c = accept_client(q, &path, &hd))) return;
    }
    rv = ngtcp2_conn_read_pkt(c->conn, &path, &info, p, n, now_ns());
    if (rv) close_after(c, rv);
    else c->dirty = 1;
}

// ---- called by the loop ---------------------------------------------------------------------

void *gooseberry_quic_open(const gooseberry_core *core, void *loop, uint32_t addr, uint16_t port, int *fd) {
    server *q = calloc(1, sizeof *q);
    struct sockaddr_in a = {0};
    int on = 1, size = 4 << 20;
    if (!q) return NULL;
    q->core = core;
    q->loop = loop;
    q->port = port;
    q->fd = socket(AF_INET, SOCK_DGRAM, 0);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = addr;
    a.sin_port = port;
    if (q->fd < 0 || setsockopt(q->fd, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on) ||
        setsockopt(q->fd, IPPROTO_IP, IP_PKTINFO, &on, sizeof on) || bind(q->fd, (struct sockaddr *)&a, sizeof a)) {
        if (q->fd >= 0) close(q->fd);
        free(q);
        return NULL;
    }
    // QUIC finds the path's packet size itself, so routers must not split packets.
#ifdef IP_MTU_DISCOVER
    { int probe = IP_PMTUDISC_PROBE; setsockopt(q->fd, IPPROTO_IP, IP_MTU_DISCOVER, &probe, sizeof probe); }
#elif defined(IP_DONTFRAG)
    setsockopt(q->fd, IPPROTO_IP, IP_DONTFRAG, &on, sizeof on);
#endif
    setsockopt(q->fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size); // as much as the system allows
    setsockopt(q->fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    fcntl(q->fd, F_SETFL, fcntl(q->fd, F_GETFL, 0) | O_NONBLOCK);
    *fd = q->fd;
    return q;
}

void gooseberry_quic_ready(void *p, int readable, int writable) {
    server *q = p;
    if (writable && q->held && send_packet(q, &q->held_from, &q->held_to, q->held_data, q->held)) q->held = 0;
    for (int i = 0; readable && i < BATCH; i++) {
        struct sockaddr_in to, from;
        uint8_t packet[65536];
        int n = receive_packet(q, &to, &from, packet, sizeof packet);
        if (n < 0) break;
        if (n > 0) handle_packet(q, &to, &from, packet, (size_t)n);
    }
}

int gooseberry_quic_wants_write(void *q) { return ((server *)q)->held > 0; }

int gooseberry_quic_timeout(void *p, int max_ms) {
    server *q = p;
    ngtcp2_tstamp now = now_ns(), first = now + (ngtcp2_tstamp)max_ms * NGTCP2_MILLISECONDS;
    if (q->held) return max_ms; // nothing can be sent anyway
    for (client *c = q->clients; c; c = c->next) {
        ngtcp2_tstamp at = ngtcp2_conn_get_expiry2(c->conn);
        if (c->dirty || at <= now) return 0;
        if (at < first) first = at;
    }
    return (int)((first - now + NGTCP2_MILLISECONDS - 1) / NGTCP2_MILLISECONDS);
}

void gooseberry_quic_tick(void *p) {
    server *q = p;
    ngtcp2_tstamp now = now_ns();
    int64_t ms = gooseberry_now_ms();
    int sweep = ms >= q->sweep_at;
    if (sweep) q->sweep_at = ms + 500;
    for (client *c = q->clients, *next; c; c = next) {
        next = c->next;
        if (sweep) {
            stream *st;
            while ((st = gooseberry_stream_stalled(&c->streams))) {
                gooseberry_stream_progress(st); // not again before the stream is closed
                ngtcp2_conn_shutdown_stream(c->conn, 0, st->id, NGHTTP3_H3_REQUEST_CANCELLED);
                c->dirty = 1;
            }
        }
        if (ngtcp2_conn_get_expiry2(c->conn) <= now) {
            int rv = ngtcp2_conn_handle_expiry(c->conn, now);
            if (rv) { close_after(c, rv); continue; }
            c->dirty = 1;
        }
        if (c->dirty && !q->held) flush(c);
    }
}

int gooseberry_quic_stop(void *p) {
    server *q = p;
    for (client *c = q->clients, *next; c; c = next) {
        next = c->next;
        if (!q->stopping && c->h3) {
            nghttp3_conn_shutdown(c->h3);
            c->dirty = 1;
        }
        if (!c->streams.first) {
            ngtcp2_ccerr_set_application_error(&c->error, NGHTTP3_H3_NO_ERROR, NULL, 0);
            close_client(c);
        }
    }
    q->stopping = 1;
    return q->count;
}

void gooseberry_quic_close(void *p) {
    server *q = p;
    while (q->clients) {
        ngtcp2_ccerr_set_application_error(&q->clients->error, NGHTTP3_H3_NO_ERROR, NULL, 0);
        close_client(q->clients);
    }
    close(q->fd);
    free(q);
}

// ---- the certificate -------------------------------------------------------------------------

static int client_hello(ptls_on_client_hello_t *self, ptls_t *tls, ptls_on_client_hello_parameters_t *params) {
    (void)self;
    for (size_t i = 0; i < params->negotiated_protocols.count; i++) {
        ptls_iovec_t name = params->negotiated_protocols.list[i];
        if (name.len == 2 && !memcmp(name.base, "h3", 2)) return ptls_set_negotiated_protocol(tls, "h3", 2);
    }
    return PTLS_ALERT_NO_APPLICATION_PROTOCOL;
}

const char *gooseberry_quic_load(const char *cert_file, const char *key_file) {
    static ptls_on_client_hello_t hello = {client_hello};
    static ptls_key_exchange_algorithm_t *exchanges[] = {
#if PTLS_OPENSSL_HAVE_X25519
        &ptls_openssl_x25519,
#endif
        &ptls_openssl_secp256r1, &ptls_openssl_secp384r1, NULL};
    static ptls_cipher_suite_t *suites[] = {&ptls_openssl_aes128gcmsha256, &ptls_openssl_aes256gcmsha384,
#if PTLS_OPENSSL_HAVE_CHACHA20_POLY1305
                                            &ptls_openssl_chacha20poly1305sha256,
#endif
                                            NULL};
    FILE *f;
    EVP_PKEY *key;
    int bad;
    memset(&tls_ctx, 0, sizeof tls_ctx);
    tls_ctx.random_bytes = ptls_openssl_random_bytes;
    tls_ctx.get_time = &ptls_get_time;
    tls_ctx.key_exchanges = exchanges;
    tls_ctx.cipher_suites = suites;
    tls_ctx.server_cipher_preference = 1;
    tls_ctx.on_client_hello = &hello;
    random_bytes(secret, sizeof secret);
    random_bytes((uint8_t *)seeds, sizeof seeds);
    if (ngtcp2_crypto_picotls_configure_server_context(&tls_ctx)) return "cannot set up QUIC";
    if (ptls_load_certificates(&tls_ctx, cert_file)) return "cannot use the certificate for HTTP/3";
    f = fopen(key_file, "rb");
    key = f ? PEM_read_PrivateKey(f, NULL, NULL, NULL) : NULL;
    if (f) fclose(f);
    if (!key) return "cannot read the key for HTTP/3";
    bad = ptls_openssl_init_sign_certificate(&signer, key);
    EVP_PKEY_free(key);
    if (bad) return "cannot use the key for HTTP/3";
    tls_ctx.sign_certificate = &signer.super;
    return NULL;
}
