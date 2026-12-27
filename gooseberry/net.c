// The socket layer under gooseberry: a non-blocking event loop, shared by all workers.
//
// It hands Goose the bytes a connection has sent (gooseberry_next), is told either
// "I need more" (gooseberry_more) or "send this" (gooseberry_reply), and takes care of
// partial reads and writes, timeouts and closing. All parsing of untrusted
// input happens on the Goose side.
//
// A connection may turn out to be HTTP/2, which h2.c handles; with the gooseberry_tls
// package connections are TLS, and QUIC is served beside them. HTTP/2 and 3
// don't fit "bytes in, bytes out": they are parsed in C, and whole requests are
// queued, which Goose gets as FIELDS, or as RPC if they are gRPC calls.
//
// A connection that Goose has upgraded to a WebSocket stays open: the loop
// pings it, keeps its topics and data, and reports its end.
//
// Threads: everything here is under one lock, which is released in two places
// only: while Goose handles something, and while the loop waits for the
// sockets. There is no thread of its own for the latter. A worker that finds
// nothing to do waits for the sockets if no other one does, and otherwise for
// its turn; when it gets something to do, it wakes another to wait in its
// place. So any request goes to any free worker, and with a single worker this
// is an ordinary event loop.
//
// What a worker has in hand is `busy`: nobody else gives it to Goose, reads
// from it, or frees it. Connections are only freed by the thread that waits
// for the sockets, others mark them (doom).

#include "goose.h"
#include "bytes.h"
#include "h2.h"
#include "secure.h"

#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET sock;
#define poll WSAPoll
#define close_sock closesocket
#define SHUT_WR SD_SEND
#define would_block() (WSAGetLastError() == WSAEWOULDBLOCK)
#define interrupted() 0
static SRWLOCK mutex = SRWLOCK_INIT;
static CONDITION_VARIABLE turn = CONDITION_VARIABLE_INIT;
#define wait_turn() SleepConditionVariableSRW(&turn, &mutex, INFINITE, 0)
#define wake_one() WakeConditionVariable(&turn)
#define wake_all() WakeAllConditionVariable(&turn)
#define lock() AcquireSRWLockExclusive(&mutex)
#define unlock() ReleaseSRWLockExclusive(&mutex)
static void set_nonblock(sock s) { u_long on = 1; ioctlsocket(s, FIONBIO, &on); }
static int64_t now_ms(void) { return (int64_t)GetTickCount64(); }
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int sock;
#define INVALID_SOCKET (-1)
#define close_sock close
#define would_block() (errno == EAGAIN || errno == EWOULDBLOCK)
#define interrupted() (errno == EINTR)
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  turn = PTHREAD_COND_INITIALIZER;
#define wait_turn() pthread_cond_wait(&turn, &mutex)
#define wake_one() pthread_cond_signal(&turn)
#define wake_all() pthread_cond_broadcast(&turn)
#define lock() pthread_mutex_lock(&mutex)
#define unlock() pthread_mutex_unlock(&mutex)
static void set_nonblock(sock s) { fcntl(s, F_SETFL, fcntl(s, F_GETFL, 0) | O_NONBLOCK); }
static int64_t now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
#endif

// epoll where there is one, else poll, which is slower with many connections.
#if defined(__linux__) && !defined(GOOSEBERRY_POLL)
#define GOOSEBERRY_EPOLL
#include <sys/epoll.h>
#endif

enum {
    MAX_CONNS  = 100000,    // and no more than the system lets a process open
    CHUNK      = 64 * 1024, // most bytes taken per read
    TICK_MS    = 500,       // how often timeouts and the stop flag are checked
    IDLE_MS    = 30 * 1000, // keep-alive: wait for the next request
    REQUEST_MS = 60 * 1000, // a whole request must arrive within this
    SESSION_MS = 60 * 1000, // an HTTP/2 connection without traffic
    WRITE_MS   = 30 * 1000, // a client must take some output within this
    LINGER_MS  = 2 * 1000,  // drain input after the last response
    STOP_MS    = 5 * 1000,  // flush output on shutdown
    PING_MS    = 25 * 1000, // ping a WebSocket that has been silent this long
    SILENT_MS  = 60 * 1000, // ... and give it up after this
    PAUSE_SIZE = 1 << 20,   // unsent output at which a WebSocket is no longer read
    MAX_BEHIND = 8 << 20,   // ... and at which one that gets publications is dropped
};

typedef struct { const uint8_t *data; int64_t len; } slice; // Goose's const u8[:]

typedef struct conn {
    sock    fd;
    int     at;        // its index in the loop
    int     watched;   // the events the system has been asked for
    int     busy;      // a worker has it
    int     queued;    // it is in the queue of those that wait for a worker
    int     doomed;    // to be dropped
    int     dead;      // to be freed: a WebSocket whose end Goose knows of
    struct conn *next; // in that queue
    bytes  in, out;
    size_t  sent;      // of out
    size_t  need;      // don't wake Goose below this many bytes of input
    int     fresh;     // input Goose has not looked at in its current state
    int     eof;       // the client has finished sending
    int     last;      // close once out is flushed
    int     lingering; // flushed and shut down; discarding input
    int64_t deadline;
    void   *tls;       // gooseberry_tls's state, or NULL
    h2_session *h2;    // NULL for HTTP/1
    int     known;     // which of the two it is

    // WebSockets only
    int     ws;        // upgraded
    int     gone;      // closed; Goose is still to be told
    int     finish;    // Goose wants it closed after the current answer
    size_t  next_need; // becomes need with the current answer
    int32_t route;     // which file under routes/ handles it
    int32_t opcode;    // of the fragmented message in parts, or 0
    int64_t ping_at;
    bytes  parts;     // the fragments so far
    bytes  topics;    // each a size_t length and the text
    bytes  data;      // the handler's own
    bytes  later;     // publications that came while it was busy
} conn;

// An HTTP/2 or 3 request that waits for Goose.
typedef struct request {
    struct request *next;
    conn           *conn;
    void           *stream; // NULL once cancelled
    int             rpc;    // a gRPC call's message; no respond then
    void (*respond)(void *, const uint8_t *, size_t, const uint8_t *, size_t);
    bytes          in;
    bytes          topics, data; // those of a call that ended while Goose worked on it
} request;

typedef struct loop {
    sock     listener;
    sock     wake;      // a UDP socket connected to itself; a byte ends the wait
    conn   **conns;
    int      count, cap;
    conn    *ready, **ready_end;  // connections that wait for a worker
    request *queue, **queue_end;  // and requests that do
    int      favor;               // which of the two is next
    void    *quic;                // gooseberry_tls's state, or NULL
    int      quic_fd;
    int      quic_watched, accepting;
    int      workers;
    int      waiting;             // workers without anything to do, except for:
    int      polling, woken;      // one waits for the sockets; it has been sent a byte
    int      running;             // workers that are busy
    int      sweep;               // there are connections to drop or free
    int      stopped;
    int64_t  tick_at;
    int64_t  accept_after;        // back off when the process is out of sockets
    int64_t  stop_by;
#ifdef GOOSEBERRY_EPOLL
    int            epoll;
#else
    struct pollfd *fds;
    conn         **polled;
    int            fds_cap;
#endif
} loop;

// What gooseberry.goose has as `l`: a thread and what it has in hand, not answered yet.
typedef struct {
    loop    *l;
    conn    *cur;
    request *cur_request;
} worker;

static loop *the_loop; // under the lock

#ifdef _WIN32
static volatile sig_atomic_t stopping;
#else
static atomic_int stopping;
#endif
static void free_request(request *r);
static const gooseberry_secure *secure; // set before any loop starts
static gooseberry_core          core; // defined below
static struct sockaddr_in address;

static void on_signal(int sig) { stopping = 1; signal(sig, SIG_DFL); }

static int pending(const conn *c) { return c->sent < c->out.len; }

// ---- opening and closing ------------------------------------------------------

// Returns the listening socket, or -1.
int64_t gooseberry_listen(slice host, int32_t port, int64_t max_body) {
    char name[64];
    struct sockaddr_in a;
    int on = 1;
    sock s;
#ifdef _WIN32
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa)) return -1;
#else
    struct rlimit files;
    signal(SIGPIPE, SIG_IGN);
    // Many systems let a process have 1024 sockets unless it asks for more.
    if (!getrlimit(RLIMIT_NOFILE, &files) && files.rlim_cur < files.rlim_max) {
        files.rlim_cur = files.rlim_max;
#ifdef __APPLE__
        if (files.rlim_cur > OPEN_MAX) files.rlim_cur = OPEN_MAX;
#endif
        setrlimit(RLIMIT_NOFILE, &files);
    }
#endif
    if (host.len >= (int64_t)sizeof name || port < 1 || port > 65535) return -1;
    memcpy(name, host.data, (size_t)host.len);
    name[host.len] = 0;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, name, &a.sin_addr) != 1) return -1;
    s = socket(AF_INET, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return -1;
#ifdef _WIN32
    setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&on, sizeof on);
#else
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
#endif
    if (bind(s, (struct sockaddr *)&a, sizeof a) || listen(s, 4096)) { close_sock(s); return -1; }
    set_nonblock(s);
    address = a;
    core.max_body = max_body;
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    return (int64_t)s;
}

// Installs what gooseberry_tls_load returned.
void gooseberry_set_secure(uint64_t p) { secure = (const gooseberry_secure *)(uintptr_t)p; }
bool gooseberry_is_secure(void) { return secure != NULL; }
int32_t gooseberry_h3_port(void) { return secure && secure->quic_open ? ntohs(address.sin_port) : 0; }

static sock open_wake(void) {
    struct sockaddr_in a;
    socklen_t n = sizeof a;
    sock s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s == INVALID_SOCKET) return s;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr *)&a, sizeof a) || getsockname(s, (struct sockaddr *)&a, &n) ||
        connect(s, (struct sockaddr *)&a, sizeof a)) {
        close_sock(s);
        return INVALID_SOCKET;
    }
    set_nonblock(s);
    return s;
}

// A number of workers that suits handlers that wait for a database now and then.
int64_t gooseberry_default_workers(void) {
#ifdef _WIN32
    SYSTEM_INFO info;
    int64_t n;
    GetSystemInfo(&info);
    n = info.dwNumberOfProcessors;
#else
    int64_t n = sysconf(_SC_NPROCESSORS_ONLN);
#endif
    return n < 2 ? 8 : n > 32 ? 128 : n * 4;
}

// ---- waiting for the sockets ----------------------------------------------------

#ifdef GOOSEBERRY_EPOLL
typedef struct epoll_event event;
#define event_of(e) ((e)->events)
#define data_of(e) ((e)->data.ptr)

static void watch_fd(loop *l, sock fd, void *data, int *watched, int events) {
    struct epoll_event e = {0};
    if (*watched == events) return;
    e.events = (uint32_t)events; // POLLIN and POLLOUT are EPOLLIN and EPOLLOUT
    e.data.ptr = data;
    if (epoll_ctl(l->epoll, !*watched ? EPOLL_CTL_ADD : events ? EPOLL_CTL_MOD : EPOLL_CTL_DEL, fd, &e)) {
        fputs("gooseberry: epoll_ctl failed\n", stderr);
        exit(1);
    }
    *watched = events;
}
#else
typedef struct { int events; void *ptr; } event;
#define event_of(e) ((e)->events)
#define data_of(e) ((e)->ptr)

static void watch_fd(loop *l, sock fd, void *data, int *watched, int events) {
    (void)l;
    (void)fd;
    (void)data;
    *watched = events; // wait_events() gathers them
}
#endif

static void wake(loop *l) {
    if (!l->polling || l->woken) return;
    l->woken = 1;
    send(l->wake, "", 1, 0);
}

enum { EVENTS = 256 };

// Releases the lock while it waits. The events are of connections, or of
// &l->listener, &l->wake and &l->quic.
static int wait_events(loop *l, event *out, int timeout) {
    int n;
#ifdef GOOSEBERRY_EPOLL
    unlock();
    n = epoll_wait(l->epoll, out, EVENTS, timeout);
    lock();
    return n < 0 ? 0 : n;
#else
    static int from; // where to look first, so that all get their turn
    int count = 0, found = 0;
    if (l->fds_cap < l->count + 3) {
        l->fds_cap = l->count * 2 + 16;
        l->fds = check(realloc(l->fds, (size_t)l->fds_cap * sizeof *l->fds));
        l->polled = check(realloc(l->polled, (size_t)l->fds_cap * sizeof *l->polled));
    }
#define add(s, e, p) (l->fds[count].fd = (s), l->fds[count].events = (short)(e), l->fds[count].revents = 0, l->polled[count++] = (void *)(p))
    add(l->wake, POLLIN, &l->wake);
    if (l->accepting) add(l->listener, POLLIN, &l->listener);
    if (l->quic) add((sock)l->quic_fd, l->quic_watched, &l->quic);
    for (int i = 0; i < l->count; i++) if (l->conns[i]->watched) add(l->conns[i]->fd, l->conns[i]->watched, l->conns[i]);
#undef add
    unlock();
    n = poll(l->fds, count, timeout);
    lock();
    if (n <= 0) return 0;
    from = from >= count ? 0 : from;
    for (int k = 0; k < count && found < EVENTS; k++) {
        int i = (from + k) % count;
        if (!l->fds[i].revents) continue;
        out[found].events = l->fds[i].revents;
        out[found++].ptr = l->polled[i];
        if (found == EVENTS) from = i + 1;
    }
    return found;
#endif
}

// ---- workers and connections ------------------------------------------------------

static loop *loop_new(sock listener) {
    int watched = 0;
    loop *l = check(calloc(1, sizeof *l));
    l->listener = listener;
    l->ready_end = &l->ready;
    l->queue_end = &l->queue;
#ifdef GOOSEBERRY_EPOLL
    l->epoll = epoll_create1(EPOLL_CLOEXEC);
    if (l->epoll < 0) { fputs("gooseberry: cannot use epoll\n", stderr); exit(1); }
#endif
    if (gooseberry_h3_port()) {
        l->quic = secure->quic_open(&core, l, address.sin_addr.s_addr, address.sin_port, &l->quic_fd);
        if (!l->quic) { fputs("gooseberry: cannot open the UDP port for HTTP/3\n", stderr); exit(1); }
    }
    l->wake = open_wake();
    if (l->wake == INVALID_SOCKET) { fputs("gooseberry: cannot open a loopback socket\n", stderr); exit(1); }
    watch_fd(l, l->wake, &l->wake, &watched, POLLIN); // for good
    return l;
}

// Adds a worker.
uint64_t gooseberry_loop_new(int64_t listener) {
    worker *w = check(calloc(1, sizeof *w));
    lock();
    if (!the_loop) the_loop = loop_new((sock)listener);
    w->l = the_loop;
    w->l->workers++;
    unlock();
    return (uint64_t)(uintptr_t)w;
}

static void close_conn(conn *c) {
    if (c->h2) h2_free(c->h2); // cancels its requests
    if (c->tls) secure->close(c->tls);
    c->h2 = NULL;
    c->tls = NULL;
    c->watched = 0; // closing ends that
    close_sock(c->fd);
}

static void destroy(loop *l, conn *c) {
    if (!c->gone) close_conn(c);
    release(&c->in);
    release(&c->out);
    release(&c->parts);
    release(&c->topics);
    release(&c->data);
    release(&c->later);
    l->conns[c->at] = l->conns[--l->count];
    l->conns[c->at]->at = c->at;
    free(c);
}

static void enqueue(loop *l, conn *c) {
    if (c->queued) return;
    c->queued = 1;
    c->next = NULL;
    *l->ready_end = c;
    l->ready_end = &c->next;
}

// The connection is over. Only for the thread that waits for the sockets, and
// not for one that is busy or queued. A WebSocket's entry stays until Goose has
// been told.
static void drop(loop *l, conn *c) {
    if (!c->ws) { destroy(l, c); return; }
    if (c->gone) return;
    close_conn(c);
    release(&c->in);
    release(&c->out);
    release(&c->later);
    c->sent = 0;
    c->gone = 1;
    enqueue(l, c);
}

// Has the connection dropped soon.
static void doom(loop *l, conn *c) {
    if (c->doomed) return;
    c->sent = c->out.len = 0;
    c->doomed = c->last = c->eof = 1;
    l->sweep = 1;
    wake(l);
}

static void release_loop(loop *l) {
    while (l->count) destroy(l, l->conns[0]);
    if (l->quic) secure->quic_close(l->quic);
    while (l->queue) { request *r = l->queue; l->queue = r->next; free_request(r); }
    close_sock(l->wake);
#ifdef GOOSEBERRY_EPOLL
    close(l->epoll);
#else
    free(l->fds);
    free(l->polled);
#endif
    free(l->conns);
    free(l);
}

// The last worker takes the loop with it.
void gooseberry_loop_free(uint64_t h) {
    worker *w = (worker *)(uintptr_t)h;
    lock();
    if (--w->l->workers == 0) { release_loop(w->l); the_loop = NULL; }
    unlock();
    free(w);
}

// ---- the queue of HTTP/2 and 3 requests -----------------------------------------

static void *add_request(void *h, void *c, void *stream,
                         void (*respond)(void *, const uint8_t *, size_t, const uint8_t *, size_t), const void *p,
                         size_t n) {
    loop *l = h;
    request *r = check(calloc(1, sizeof *r));
    r->conn = c;
    r->stream = stream;
    r->respond = respond;
    append(&r->in, p, n);
    *l->queue_end = r;
    l->queue_end = &r->next;
    return r;
}

void *gooseberry_rpc_request(void *l, void *c, void *stream, const void *event, size_t len) {
    request *r = add_request(l, c, stream, NULL, event, len);
    r->rpc = 1;
    return r;
}

// The stream is about to be freed. If Goose is working on it, nobody will read
// the answer, but the handler may still ask for the call's data.
static void cancel_request(void *h, void *p) {
    request *r = p;
    (void)h;
    if (r->rpc) {
        bytes *topics = h2_rpc_topics(r->stream), *data = h2_rpc_data(r->stream);
        r->topics = *topics;
        r->data = *data;
        memset(topics, 0, sizeof *topics);
        memset(data, 0, sizeof *data);
    }
    r->stream = NULL; // next_request() discards it
}

static void free_request(request *r) {
    release(&r->in);
    release(&r->topics);
    release(&r->data);
    free(r);
}

static request *next_request(loop *l) {
    while (l->queue) {
        request *r = l->queue;
        l->queue = r->next;
        if (!l->queue) l->queue_end = &l->queue;
        if (r->stream) return r;
        free_request(r);
    }
    return NULL;
}

static gooseberry_core core = {add_request, cancel_request, 0};

// ---- the loop -----------------------------------------------------------------

static void settle(loop *l, conn *c);

static void accept_new(loop *l, int64_t now) {
    for (int i = 0; i < 64 && l->count < MAX_CONNS; i++) {
        int on = 1;
        conn *c;
        sock s = accept(l->listener, NULL, NULL);
        if (s == INVALID_SOCKET) {
            if (!would_block() && !interrupted()) l->accept_after = now + TICK_MS;
            return;
        }
        set_nonblock(s);
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
        c = check(calloc(1, sizeof *c));
        c->fd = s;
        c->deadline = now + IDLE_MS;
        if (secure) c->tls = check(secure->open((int)s));
        if (l->count == l->cap) {
            l->cap = l->cap * 2 + 64;
            l->conns = check(realloc(l->conns, (size_t)l->cap * sizeof *l->conns));
        }
        c->at = l->count;
        l->conns[l->count++] = c;
        settle(l, c);
    }
}

// Both return 0 when the connection is dead.
static int flush_h2(conn *c, int64_t now);

static int start_h2(loop *l, conn *c) { return (c->h2 = h2_new(&core, l, c)) != NULL; }

static int read_some(loop *l, conn *c, int64_t now) {
    static const size_t chunk = CHUNK;
    char tmp[CHUNK];
    int n = c->tls ? secure->recv(c->tls, tmp, CHUNK) : (int)recv(c->fd, tmp, chunk, 0);
    if (n < 0) return c->tls ? n == GOOSEBERRY_LATER : would_block() || interrupted();
    if (n == 0) {
        c->eof = 1;
        return !c->lingering && !c->ws && !c->h2 && pending(c);
    }
    if (c->lingering) return 1;
    if (c->tls && !c->known) {
        c->known = 1;
        if (secure->is_h2(c->tls) && !start_h2(l, c)) return 0;
    }
    if (c->h2) {
        c->deadline = now + SESSION_MS;
        return h2_input(c->h2, tmp, (size_t)n) && flush_h2(c, now);
    }
    if (c->ws) { c->deadline = now + SILENT_MS; c->ping_at = now + PING_MS; }
    else if (c->in.len == 0) c->deadline = now + REQUEST_MS;
    append(&c->in, tmp, (size_t)n);
    if (!c->known) {
        // Without TLS, a client that knows beforehand that this is HTTP/2, as
        // those of gRPC do, begins with a line that is no HTTP/1 request.
        static const char preface[] = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
        size_t have = c->in.len < sizeof preface - 1 ? c->in.len : sizeof preface - 1;
        if (!memcmp(c->in.p, preface, have)) {
            int ok;
            if (have < sizeof preface - 1) return 1; // too early to tell
            c->known = 1;
            c->deadline = now + SESSION_MS;
            ok = start_h2(l, c) && h2_input(c->h2, c->in.p, c->in.len);
            release(&c->in);
            return ok && flush_h2(c, now);
        }
        c->known = 1;
    }
    c->fresh = 1;
    return 1;
}

static int write_some(conn *c, int64_t now) {
    while (pending(c)) {
        size_t left = c->out.len - c->sent;
        int size = left > 1 << 20 ? 1 << 20 : (int)left;
        int n = c->tls ? secure->send(c->tls, c->out.p + c->sent, size) : (int)send(c->fd, (const char *)c->out.p + c->sent, size, 0);
        if (n < 0 && c->tls) return n == GOOSEBERRY_LATER;
        if (n < 0) {
            if (interrupted()) continue;
            return would_block();
        }
        c->sent += (size_t)n;
        if (!c->ws) c->deadline = now + (c->h2 ? SESSION_MS : WRITE_MS);
    }
    c->sent = c->out.len = 0;
    if (c->out.cap > CHUNK * 4) release(&c->out);
    if (c->last) {
        if (c->eof) return 0;
        // Closing with unread input would reset the connection and could
        // destroy the response on its way, so shut down and drain instead.
        if (c->tls) secure->shutdown(c->tls);
        shutdown(c->fd, SHUT_WR);
        c->lingering = 1;
        c->fresh = 0;
        c->deadline = now + LINGER_MS;
    } else if (!c->ws && !c->h2) {
        c->deadline = now + (c->in.len ? REQUEST_MS : IDLE_MS);
    }
    return 1;
}

static size_t behind(const conn *c) { return c->out.len - c->sent; }

static int is_ready(const conn *c) {
    if (!c->fresh || c->gone || c->lingering || c->last || c->in.len < c->need) return 0;
    return c->ws ? behind(c) < PAUSE_SIZE : !pending(c);
}

static void answer(conn *c, const void *p, size_t n, int last) {
    int64_t now = now_ms();
    if (c->sent > c->out.len / 2) { // reclaim what a busy WebSocket has sent
        memmove(c->out.p, c->out.p + c->sent, behind(c));
        c->out.len -= c->sent;
        c->sent = 0;
    }
    append(&c->out, p, n);
    c->last = last;
    if (!c->ws) c->deadline = now + WRITE_MS;
    // Usually it all goes out here. A dead connection shows up in the next poll.
    if (!write_some(c, now)) { c->sent = c->out.len = 0; c->last = 1; c->eof = 1; }
}

// Moves what the HTTP/2 session has to say to the socket, as far as that goes.
static int flush_h2(conn *c, int64_t now) {
    while (!c->last) {
        const uint8_t *p;
        int64_t n = 0;
        while (behind(c) < CHUNK * 4 && (n = h2_output(c->h2, &p)) > 0) append(&c->out, p, (size_t)n);
        if (n < 0) return 0;
        if (h2_done(c->h2)) c->last = 1;
        else if (!pending(c)) return 1;
        if (!write_some(c, now)) return 0;
        if (pending(c)) return 1;
    }
    return pending(c) ? write_some(c, now) : 1;
}

static int wanted_events(const conn *c) {
    if (c->gone || c->doomed) return 0;
    if (c->busy || is_ready(c)) return c->ws && pending(c) ? POLLOUT : 0; // no more input for now
    if (!pending(c)) return c->tls && secure->wants_write(c->tls) ? POLLIN | POLLOUT : POLLIN;
    if (c->h2 && !c->last) return POLLIN | POLLOUT;
    // A WebSocket talks both ways at once.
    return c->ws && !c->last && behind(c) < PAUSE_SIZE ? POLLIN | POLLOUT : POLLOUT;
}

// To be called when something about a connection has changed: puts it in the
// queue for a worker, or has its socket watched.
static void settle(loop *l, conn *c) {
    int want;
    if (c->gone) return;
    // A request that is cut off by eof can never complete.
    if (c->eof && !c->busy && !pending(c) && !is_ready(c)) doom(l, c);
    want = wanted_events(c);
    if (!c->busy && !stopping && is_ready(c)) enqueue(l, c);
    // Usually Goose is done before the socket has any news, so don't tell the
    // system not to watch it now, only when it reports something (see handle).
    if (!want || want == c->watched) return;
    watch_fd(l, c->fd, c, &c->watched, want);
#ifndef GOOSEBERRY_EPOLL
    wake(l);
#endif
}

// The socket has news.
static void handle(loop *l, conn *c, int got, int64_t now) {
    int alive = 1, want = wanted_events(c);
    if (c->gone) return;
    if (!want) { watch_fd(l, c->fd, c, &c->watched, 0); return; }
    if ((want & POLLOUT) && (got & ~POLLIN)) {
        alive = !pending(c) ? read_some(l, c, now) : c->h2 ? flush_h2(c, now) : write_some(c, now);
    }
    if (alive && (want & POLLIN) && (got & ~POLLOUT)) alive = read_some(l, c, now);
    if (alive) settle(l, c);
    else if (c->busy || c->queued) doom(l, c);
    else drop(l, c);
}

// Drops and frees those that are over.
static void clean_up(loop *l) {
    l->sweep = 0;
    for (int i = l->count - 1; i >= 0; i--) { // backwards: destroy() moves the last one here
        conn *c = l->conns[i];
        if (c->busy || c->queued) continue; // it sets l->sweep again when that is over
        if (c->dead) destroy(l, c);
        else if (c->doomed) drop(l, c);
    }
}

// Pings and timeouts, about twice a second.
static void tick(loop *l, int64_t now) {
    // With all workers in long handlers nobody has read what the clients sent.
    int64_t late = l->tick_at && now - l->tick_at > TICK_MS ? now - l->tick_at : 0;
    l->tick_at = now + TICK_MS;
    for (int i = l->count - 1; i >= 0; i--) {
        conn *c = l->conns[i];
        c->deadline += late;
        if (c->busy || c->queued || c->gone || c->doomed) continue;
        if (c->ws && !c->last && now > c->ping_at) {
            c->ping_at = now + PING_MS;
            answer(c, "\x89\x00", 2, 0);
        }
        if (c->h2 && !c->last) {
            h2_tick(c->h2);
            if (!flush_h2(c, now)) { drop(l, c); continue; }
        }
        if (now > c->deadline) drop(l, c); else settle(l, c);
    }
}

// Waits for the sockets once and does what can be done without Goose.
static void poll_once(loop *l) {
    event events[EVENTS];
    int64_t now = now_ms();
    int n, timeout = TICK_MS;
    if (l->sweep) {
        clean_up(l);
        if (stopping || l->ready) return;
    }
    watch_fd(l, l->listener, &l->listener, &l->accepting, !stopping && l->count < MAX_CONNS && now >= l->accept_after ? POLLIN : 0);
    if (l->quic) {
        watch_fd(l, (sock)l->quic_fd, &l->quic, &l->quic_watched, secure->quic_wants_write(l->quic) ? POLLIN | POLLOUT : POLLIN);
        timeout = secure->quic_timeout(l->quic, TICK_MS);
    }
    l->polling = 1;
    n = wait_events(l, events, timeout);
    l->polling = 0;
    now = now_ms();
    for (int i = 0; i < n; i++) {
        void *p = data_of(&events[i]);
        int got = (int)event_of(&events[i]);
        if (p == &l->wake) {
            char tmp[16];
            while (recv(l->wake, tmp, sizeof tmp, 0) > 0) {}
            l->woken = 0;
        } else if (p == &l->listener) accept_new(l, now);
        else if (p == &l->quic) secure->quic_ready(l->quic, got & ~POLLOUT, got & POLLOUT);
        else handle(l, p, got, now);
    }
    if (l->quic) secure->quic_tick(l->quic);
    if (now >= l->tick_at && n < EVENTS) tick(l, now);
}

// ---- publishing ---------------------------------------------------------------

// Moves an HTTP/2 connection's output on.
static void flush(loop *l, conn *c) {
    if (flush_h2(c, now_ms())) settle(l, c); else doom(l, c);
}

// Sends a frame to every WebSocket, or a message to every gRPC call, that
// follows the topic. One that is busy gets it after its handler's answer.
void gooseberry_publish(slice topic, slice frame, bool rpc) {
    loop *l;
    lock();
    l = the_loop;
    for (int i = 0; l && i < l->count; i++) {
        conn *c = l->conns[i];
        if (c->gone || c->doomed || c->last) continue;
        if (rpc) {
            if (c->h2 && h2_publish(c->h2, topic.data, (size_t)topic.len, frame.data, (size_t)frame.len)) flush(l, c);
            continue;
        }
        if (find_topic(&c->topics, topic.data, (size_t)topic.len) < 0) continue;
        if (behind(c) + c->later.len > MAX_BEHIND) { doom(l, c); continue; } // it doesn't keep up
        if (c->busy) { append(&c->later, frame.data, (size_t)frame.len); continue; }
        answer(c, frame.data, (size_t)frame.len, 0);
        settle(l, c);
    }
    unlock();
}

// ---- called by Goose ------------------------------------------------------------

static const char crashed[] =
    "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\n"
    "Content-Length: 33\r\nConnection: close\r\n\r\n{\"error\":\"internal server error\"}";

static const char crashed_body[] = "{\"error\":\"internal server error\"}";

enum { STOP, REQUEST, FRAMES, GONE, FIELDS, RPC }; // as in gooseberry.goose

static void respond(loop *l, request *r, slice fields, slice body) {
    if (r->stream) {
        r->respond(r->stream, fields.data, (size_t)fields.len, body.data, (size_t)body.len);
        if (r->conn) flush(l, r->conn); else wake(l); // over QUIC, quic_tick sends it
    }
    free_request(r);
}

static void respond_crashed(loop *l, request *r) {
    static const char f[] = "\7\0\0\0\3\0\0\0:status500\14\0\0\0\20\0\0\0content-typeapplication/json";
    slice fields = {(const uint8_t *)f, sizeof f - 1}, body = {(const uint8_t *)crashed_body, sizeof crashed_body - 1};
    respond(l, r, fields, body);
}

// Takes back what the worker has in hand; the caller settles it.
static conn *finish_conn(worker *w) {
    conn *c = w->cur;
    w->cur = NULL;
    c->busy = 0;
    w->l->running--;
    return c;
}

static request *finish_request(worker *w) {
    request *r = w->cur_request;
    w->cur_request = NULL;
    w->l->running--;
    return r;
}

// Sends the answer, and what was published in the meantime.
static void answer_cur(loop *l, conn *c, const void *p, size_t n, int last) {
    if (c->gone) { c->dead = l->sweep = 1; wake(l); return; }
    if (!c->doomed) {
        if (c->ws) c->deadline = now_ms() + SILENT_MS; // its handler may have taken long
        answer(c, p, n, last);
        if (c->later.len && c->ws && !c->last) answer(c, c->later.p, c->later.len, 0);
    } else { l->sweep = 1; wake(l); }
    release(&c->later);
    settle(l, c);
}

static int take(worker *w) {
    loop *l = w->l;
    for (int k = 0; k < 2; k++) {
        l->favor = !l->favor;
        if (l->favor && (w->cur_request = next_request(l))) {
            if (w->cur_request->rpc) h2_rpc_running(w->cur_request->stream);
            return w->cur_request->rpc ? RPC : FIELDS;
        }
        while (!l->favor && l->ready) {
            conn *c = l->ready;
            l->ready = c->next;
            if (!l->ready) l->ready_end = &l->ready;
            c->queued = 0;
            if (c->doomed && !c->gone) { l->sweep = 1; continue; }
            if (!c->gone && (stopping || !is_ready(c))) { settle(l, c); continue; }
            c->busy = 1;
            c->fresh = 0;
            w->cur = c;
            return c->gone ? GONE : c->ws ? FRAMES : REQUEST;
        }
    }
    return STOP;
}

// Whether everything has been sent, once the server is to stop.
static int wind_down(loop *l) {
    int64_t now = now_ms();
    int busy = l->running > 0 || l->queue || l->ready, sockets = 0;
    int first = !l->stop_by;
    if (first) l->stop_by = now + STOP_MS;
    if (l->quic) busy |= secure->quic_stop(l->quic);
    for (int i = 0; i < l->count; i++) {
        conn *c = l->conns[i];
        if (c->h2 && first) h2_stop(c->h2);
        if (c->h2) flush(l, c);
        if (c->ws && !c->busy && !c->last && !c->gone) { answer(c, "\x88\x02\x03\xe9", 4, 1); settle(l, c); } // 1001
        if (c->ws && !c->busy && !c->doomed && now > l->stop_by) doom(l, c);
        busy |= pending(c) || c->ws || (c->h2 && !c->lingering && !c->doomed);
        sockets |= c->ws;
    }
    return !busy || (now > l->stop_by && !sockets && !l->running && !l->queue);
}

// Waits for something to do. REQUEST and FRAMES append a connection's input to
// `in`; GONE means that a WebSocket has ended; STOP that the server is stopping
// and everything has been sent. FIELDS is an HTTP/2 or 3 request, in the form
// that secure.h describes, to be answered with gooseberry_reply_fields; RPC is a step of
// a gRPC call as h2.c describes it, to be answered with gooseberry_rpc_reply.
int32_t gooseberry_next(uint64_t h, gs_rref in) {
    worker *w = (worker *)(uintptr_t)h;
    loop *l = w->l;
    const bytes *input;
    int what;
    lock();
    if (w->cur) { // the thread that had it died in a handler
        conn *c = finish_conn(w);
        if (c->ws) answer_cur(l, c, "\x88\x02\x03\xf3", 4, 1); // close, 1011
        else answer_cur(l, c, crashed, sizeof crashed - 1, 1);
    }
    if (w->cur_request) {
        request *r = finish_request(w);
        if (r->rpc) {
            if (r->stream) { h2_rpc_crashed(r->stream); flush(l, r->conn); }
            free_request(r);
        } else respond_crashed(l, r);
    }
    while (!l->stopped && !(what = take(w))) {
        if (l->polling) {
            l->waiting++;
            wait_turn();
            l->waiting--;
        } else if (stopping && wind_down(l)) {
            l->stopped = 1;
            wake_all();
        } else poll_once(l);
    }
    if (l->stopped) { unlock(); return STOP; }
    l->running++;
    // Another one is to go on with the rest.
    if (l->waiting && (l->queue || l->ready || !l->polling)) wake_one();
    else if (l->queue || l->ready) wake(l);
    unlock();
    // Nobody else touches this now.
    input = w->cur ? &w->cur->in : &w->cur_request->in;
    if (what != GONE) gs_bld_append(in, (const char *)input->p, (int64_t)input->len);
    return what;
}

// The current request is incomplete: wait until `need` bytes have arrived in
// all, first sending `interim` (a "100 Continue") if it is not empty.
void gooseberry_more(uint64_t h, int64_t need, slice interim) {
    worker *w = (worker *)(uintptr_t)h;
    conn *c;
    lock();
    c = finish_conn(w);
    c->need = (size_t)need;
    if (interim.len) {
        int64_t deadline = c->deadline;
        answer(c, interim.data, (size_t)interim.len, 0);
        if (!pending(c)) c->deadline = deadline;
    }
    settle(w->l, c);
    unlock();
}

// Answers the current request or frames, which took `used` bytes of input.
void gooseberry_reply(uint64_t h, slice out, int64_t used, bool last) {
    worker *w = (worker *)(uintptr_t)h;
    conn *c;
    lock();
    c = finish_conn(w);
    if (!c->gone) {
        if (!c->ws) c->topics.len = c->data.len = 0; // a refused upgrade leaves nothing
        c->in.len -= (size_t)used;
        if (c->in.len) memmove(c->in.p, c->in.p + used, c->in.len);
        else if (c->in.cap > CHUNK * 4) release(&c->in);
        c->need = c->next_need;
        c->next_need = 0;
        c->fresh = c->in.len > 0; // a pipelined request, or more frames
    }
    answer_cur(w->l, c, out.data, (size_t)out.len, last || c->finish);
    unlock();
}

// Answers a FIELDS request.
void gooseberry_reply_fields(uint64_t h, slice fields, slice body) {
    worker *w = (worker *)(uintptr_t)h;
    lock();
    respond(w->l, finish_request(w), fields, body);
    unlock();
}

void gooseberry_rpc_reply(uint64_t h, int32_t act, slice messages, slice head, slice trailers) {
    worker *w = (worker *)(uintptr_t)h;
    request *r;
    lock();
    r = finish_request(w);
    if (r->stream) {
        h2_rpc_reply(r->stream, act, messages.data, (size_t)messages.len, head.data, (size_t)head.len, trailers.data, (size_t)trailers.len);
        flush(w->l, r->conn);
    }
    free_request(r);
    unlock();
}

// ---- WebSockets: all about the current connection ------------------------------

static conn *current(uint64_t h) { return ((worker *)(uintptr_t)h)->cur; }

static void assign(bytes *b, slice s) { b->len = 0; append(b, s.data, (size_t)s.len); }

// The answer that follows completes the upgrade.
void gooseberry_ws_start(uint64_t h, int32_t route) {
    conn *c = current(h);
    lock();
    c->ws = 1;
    c->route = route;
    c->deadline = now_ms() + SILENT_MS;
    c->ping_at = now_ms() + PING_MS;
    unlock();
}

int32_t gooseberry_ws_route(uint64_t h) { return current(h)->route; }
void gooseberry_ws_need(uint64_t h, int64_t need) { current(h)->next_need = (size_t)need; }
void gooseberry_ws_finish(uint64_t h) { current(h)->finish = 1; }

// For calls as well as for WebSockets.
static bytes *cur_data(uint64_t h) {
    worker *w = (worker *)(uintptr_t)h;
    return w->cur ? &w->cur->data : w->cur_request->stream ? h2_rpc_data(w->cur_request->stream) : &w->cur_request->data;
}
static bytes *cur_topics(uint64_t h) {
    worker *w = (worker *)(uintptr_t)h;
    return w->cur ? &w->cur->topics : w->cur_request->stream ? h2_rpc_topics(w->cur_request->stream) : &w->cur_request->topics;
}

void gooseberry_ws_data(uint64_t h, gs_rref out) {
    lock();
    gs_bld_append(out, (const char *)cur_data(h)->p, (int64_t)cur_data(h)->len);
    unlock();
}
void gooseberry_ws_set_data(uint64_t h, slice s) {
    lock();
    assign(cur_data(h), s);
    unlock();
}
void gooseberry_ws_subscribe(uint64_t h, slice topic) {
    lock();
    add_topic(cur_topics(h), topic.data, (size_t)topic.len);
    unlock();
}
void gooseberry_ws_unsubscribe(uint64_t h, slice topic) {
    lock();
    remove_topic(cur_topics(h), topic.data, (size_t)topic.len);
    unlock();
}

// Fragments: gooseberry_ws_part adds one, gooseberry_ws_take empties them into `out`.
int32_t gooseberry_ws_opcode(uint64_t h) { return current(h)->opcode; }
int64_t gooseberry_ws_parts_len(uint64_t h) { return (int64_t)current(h)->parts.len; }
void gooseberry_ws_part(uint64_t h, int32_t opcode, slice s) {
    current(h)->opcode = opcode;
    append(&current(h)->parts, s.data, (size_t)s.len);
}
void gooseberry_ws_take(uint64_t h, gs_rref out) {
    conn *c = current(h);
    gs_bld_append(out, c->parts.p, (int64_t)c->parts.len);
    release(&c->parts);
    c->opcode = 0;
}

// The current time as an HTTP date.
void gooseberry_date(gs_rref out) {
    static const char *days[] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
    static const char *months[] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                   "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};
    char s[64];
    time_t t = time(NULL);
    struct tm g;
#ifdef _WIN32
    gmtime_s(&g, &t);
#else
    gmtime_r(&t, &g);
#endif
    gs_bld_append(out, s, snprintf(s, sizeof s, "%s, %02d %s %04d %02d:%02d:%02d GMT", days[g.tm_wday],
                                   g.tm_mday, months[g.tm_mon], g.tm_year + 1900, g.tm_hour, g.tm_min, g.tm_sec));
}
