#ifndef GOOSEBERRY_QUIC_H
#define GOOSEBERRY_QUIC_H

#include "secure.h"

const char *gooseberry_quic_load(const char *cert_file, const char *key_file); // what went wrong, or NULL

// As in gooseberry_secure.
void *gooseberry_quic_open(const gooseberry_core *core, void *loop, uint32_t addr, uint16_t port, int *fd);
void gooseberry_quic_ready(void *q, int readable, int writable);
int gooseberry_quic_wants_write(void *q);
int gooseberry_quic_timeout(void *q, int max_ms);
void gooseberry_quic_tick(void *q);
int gooseberry_quic_stop(void *q);
void gooseberry_quic_close(void *q);

#endif
