// Between gooseberry's event loop (net.c) and the gooseberry_tls package, which adds TLS
// and HTTP/3. The two are built apart and meet only here: gooseberry_tls hands
// the loop a gooseberry_secure, the loop hands it a gooseberry_core.

#ifndef GOOSEBERRY_SECURE_H
#define GOOSEBERRY_SECURE_H

#include <stddef.h>
#include <stdint.h>

// Requests and responses travel as fields: for each a u32 length of the name,
// a u32 length of the value (little-endian) and both texts. A request ends its
// fields with an empty name; its body follows. The pseudo-fields are those of
// HTTP/2 and 3, and ":version", for the log.

typedef struct gooseberry_core {
    // Queues a complete request. respond() is called once, from gooseberry_reply_fields
    // or after a crash, unless cancel() comes first. `conn` is the loop's
    // connection it arrived on, or NULL over QUIC.
    void *(*request)(void *loop, void *conn, void *stream,
                     void (*respond)(void *stream, const uint8_t *fields, size_t fields_len, const uint8_t *body,
                                     size_t body_len),
                     const void *input, size_t len);
    void (*cancel)(void *loop, void *request);
    int64_t max_body;
} gooseberry_core;

enum { GOOSEBERRY_DEAD = -1, GOOSEBERRY_LATER = -2 };

typedef struct gooseberry_secure {
    // A TLS connection over TCP.
    void *(*open)(int fd);
    int (*recv)(void *s, void *p, int n); // > 0: bytes; 0: the client is done; or GOOSEBERRY_*
    int (*send)(void *s, const void *p, int n);
    int (*wants_write)(void *s); // the handshake waits for room to write
    void (*shutdown)(void *s);   // close_notify
    void (*close)(void *s);

    int (*is_h2)(void *s); // what was agreed on; valid once recv() has given something

    // QUIC, one socket per loop. NULL without HTTP/3.
    void *(*quic_open)(const gooseberry_core *core, void *loop, uint32_t addr, uint16_t port, int *fd); // network order
    void (*quic_ready)(void *q, int readable, int writable);
    int (*quic_wants_write)(void *q);
    int (*quic_timeout)(void *q, int max_ms); // until quic_tick is due
    void (*quic_tick)(void *q);
    int (*quic_stop)(void *q); // no new requests, finish those there are; call it until it returns 0
    void (*quic_close)(void *q);
} gooseberry_secure;

#endif
