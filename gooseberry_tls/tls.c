// TLS over TCP with OpenSSL.

#include "goose.h"
#include "quic.h"
#include "secure.h"

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

static SSL_CTX *ctx;

typedef struct {
    SSL *ssl;
    int  wants_write;
} session;

// ---- TLS ----------------------------------------------------------------------------

static int choose_protocol(SSL *ssl, const unsigned char **out, unsigned char *out_len, const unsigned char *in,
                           unsigned int in_len, void *arg) {
    static const unsigned char ours[] = "\2h2\10http/1.1";
    (void)ssl;
    (void)arg;
    return SSL_select_next_proto((unsigned char **)out, out_len, ours, sizeof ours - 1, in, in_len) ==
                   OPENSSL_NPN_NEGOTIATED ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;
}

static void *tls_open(int fd) {
    session *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->ssl = SSL_new(ctx);
    if (!s->ssl || !SSL_set_fd(s->ssl, fd)) { SSL_free(s->ssl); free(s); return NULL; }
    SSL_set_accept_state(s->ssl);
    return s;
}

static int outcome(session *s, int n) {
    int e = SSL_get_error(s->ssl, n);
    s->wants_write = e == SSL_ERROR_WANT_WRITE;
    if (n > 0) return n;
    if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) return GOOSEBERRY_LATER;
    return e == SSL_ERROR_ZERO_RETURN ? 0 : GOOSEBERRY_DEAD;
}

static int tls_recv(void *p, void *data, int n) {
    session *s = p;
    ERR_clear_error();
    return outcome(s, SSL_read(s->ssl, data, n));
}

static int tls_send(void *p, const void *data, int n) {
    session *s = p;
    int r;
    ERR_clear_error();
    r = outcome(s, SSL_write(s->ssl, data, n));
    return r == 0 ? GOOSEBERRY_DEAD : r;
}

static int tls_wants_write(void *p) { return ((session *)p)->wants_write; }

static void tls_shutdown(void *p) {
    session *s = p;
    ERR_clear_error();
    if (SSL_is_init_finished(s->ssl)) SSL_shutdown(s->ssl);
}

static void tls_close(void *p) {
    session *s = p;
    SSL_free(s->ssl);
    free(s);
}

static int tls_is_h2(void *p) {
    const unsigned char *name;
    unsigned int len;
    SSL_get0_alpn_selected(((session *)p)->ssl, &name, &len);
    return len == 2 && !memcmp(name, "h2", 2);
}

// ---- called by Goose ------------------------------------------------------------------

typedef struct { const uint8_t *data; int64_t len; } slice; // Goose's const u8[:]

static gooseberry_secure secure = {
    .open = tls_open, .recv = tls_recv, .send = tls_send, .wants_write = tls_wants_write, .shutdown = tls_shutdown,
    .close = tls_close, .is_h2 = tls_is_h2,
};

static uint64_t failed(gs_rref error, const char *what, const char *file) {
    char detail[256] = "";
    if (ERR_peek_error()) ERR_error_string_n(ERR_get_error(), detail, sizeof detail);
    gs_bld_append(error, what, (int64_t)strlen(what));
    gs_bld_append(error, file, (int64_t)strlen(file));
    if (*detail) {
        gs_bld_append(error, ": ", 2);
        gs_bld_append(error, detail, (int64_t)strlen(detail));
    }
    return 0;
}

// Reads the certificate chain and its key, both PEM files. Returns the
// gooseberry_secure for gooseberry_set_secure, or 0 and says why in `error`.
uint64_t gooseberry_tls_load(slice cert_file, slice key_file, bool http3, gs_rref error) {
    char cert[1024], key[1024];
    if (cert_file.len >= (int64_t)sizeof cert || key_file.len >= (int64_t)sizeof key) return failed(error, "path too long", "");
    memcpy(cert, cert_file.data, (size_t)cert_file.len);
    cert[cert_file.len] = 0;
    memcpy(key, key_file.data, (size_t)key_file.len);
    key[key_file.len] = 0;

    ERR_clear_error();
    ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return failed(error, "cannot start OpenSSL", "");
    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
    // For TLS 1.2: only what HTTP/2 allows. 1.3 has nothing else.
    SSL_CTX_set_cipher_list(ctx, "ECDHE+AESGCM:ECDHE+CHACHA20");
    SSL_CTX_set_options(ctx, SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_COMPRESSION | SSL_OP_CIPHER_SERVER_PREFERENCE | SSL_OP_PRIORITIZE_CHACHA);
    SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER | SSL_MODE_RELEASE_BUFFERS);
    SSL_CTX_set_alpn_select_cb(ctx, choose_protocol, NULL);
    if (SSL_CTX_use_certificate_chain_file(ctx, cert) != 1) return failed(error, "cannot use the certificate ", cert);
    if (SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1) return failed(error, "cannot use the key ", key);
    if (http3) {
        const char *why = gooseberry_quic_load(cert, key);
        if (why) return failed(error, why, "");
        secure.quic_open = gooseberry_quic_open;
        secure.quic_ready = gooseberry_quic_ready;
        secure.quic_wants_write = gooseberry_quic_wants_write;
        secure.quic_timeout = gooseberry_quic_timeout;
        secure.quic_tick = gooseberry_quic_tick;
        secure.quic_stop = gooseberry_quic_stop;
        secure.quic_close = gooseberry_quic_close;
    }
    return (uint64_t)(uintptr_t)&secure;
}
