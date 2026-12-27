// A growing text, and lists of topics kept in one.

#ifndef GOOSEBERRY_BYTES_H
#define GOOSEBERRY_BYTES_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint8_t *p; size_t len, cap; } bytes;

static inline void *check(void *p) {
    if (!p) { fputs("gooseberry: out of memory\n", stderr); exit(1); }
    return p;
}

static inline void append(bytes *b, const void *p, size_t n) {
    if (b->len + n > b->cap) {
        b->cap = (b->len + n) * 2;
        b->p = check(realloc(b->p, b->cap));
    }
    if (n) memcpy(b->p + b->len, p, n);
    b->len += n;
}

static inline void release(bytes *b) { free(b->p); memset(b, 0, sizeof *b); }

// Removes the first n bytes.
static inline void consume(bytes *b, size_t n) {
    b->len -= n;
    if (b->len) memmove(b->p, b->p + n, b->len);
}

// ---- topics: each a size_t length and the text --------------------------------------

// The offset of a topic's entry, or -1.
static inline int64_t find_topic(const bytes *b, const void *p, size_t n) {
    size_t at = 0, len;
    while (at < b->len) {
        memcpy(&len, b->p + at, sizeof len);
        if (len == n && !memcmp(b->p + at + sizeof len, p, n)) return (int64_t)at;
        at += sizeof len + len;
    }
    return -1;
}

static inline void add_topic(bytes *b, const void *p, size_t n) {
    if (find_topic(b, p, n) >= 0) return;
    append(b, &n, sizeof n);
    append(b, p, n);
}

static inline void remove_topic(bytes *b, const void *p, size_t n) {
    int64_t at = find_topic(b, p, n);
    size_t size = sizeof(size_t) + n;
    if (at < 0) return;
    b->len -= size;
    memmove(b->p + at, b->p + at + size, b->len - (size_t)at);
}

#endif
