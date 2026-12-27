// HTTP/2 sessions, for net.c.

#ifndef GOOSEBERRY_H2_H
#define GOOSEBERRY_H2_H

#include "bytes.h"
#include "secure.h"

typedef struct h2_session h2_session;

h2_session *h2_new(const gooseberry_core *core, void *loop, void *conn); // NULL if that fails
void h2_free(h2_session *s);
int h2_input(h2_session *s, const void *p, size_t n);    // 0: the connection is of no more use
int64_t h2_output(h2_session *s, const uint8_t **out);   // what to send next; 0: nothing for now; < 0: as above
int h2_done(h2_session *s);  // it has come to its end
void h2_stop(h2_session *s); // no new requests; finish those there are
void h2_tick(h2_session *s); // about twice a second

// ---- gRPC calls ----

// Implemented by net.c: queues an event for Goose. Cancelled like any request.
void *gooseberry_rpc_request(void *loop, void *conn, void *stream, const void *event, size_t len);

enum { RPC_WAIT, RPC_OPEN, RPC_FINISH }; // as in rpc.goose

// WAIT: show me the message again once the client has sent everything. OPEN:
// the call goes on. FINISH: it ends, with these trailers.
void h2_rpc_reply(void *stream, int act, const void *messages, size_t len, const void *head, size_t head_len,
                  const void *trailers, size_t trailers_len);
void h2_rpc_running(void *stream); // until one of the other two is called
void h2_rpc_crashed(void *stream);
bytes *h2_rpc_topics(void *stream);
bytes *h2_rpc_data(void *stream);
// Sends a message, with its prefix, to the calls that follow the topic. Whether there were any.
int h2_publish(h2_session *s, const void *topic, size_t topic_len, const void *message, size_t len);

#endif
