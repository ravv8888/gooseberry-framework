#include "db.h"

#include <errno.h>
#include <openssl/err.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <trilogy.h>

enum { CACHED = 64 }; // prepared statements per connection

typedef struct {
    char          *sql;
    size_t         len;
    trilogy_stmt_t stmt;
} prepared;

typedef struct {
    trilogy_conn_t conn;
    prepared       cache[CACHED];
    int            next; // to be replaced
} client;

// ---- errors ---------------------------------------------------------------------------

static int fail(gooseberry_db_sink *out, int kind, const char *message) {
    snprintf(out->error, sizeof out->error, "%s", message);
    return kind;
}

static int failed(trilogy_conn_t *c, int rc, gooseberry_db_sink *out) {
    int kind = GOOSEBERRY_DB_LOST; // unless the server itself says no, the connection is of no more use
    if (rc == TRILOGY_ERR) {
        snprintf(out->error, sizeof out->error, "%.*s (%d)", (int)c->error_message_len, c->error_message, c->error_code);
        switch (c->error_code) {
        case 1062: case 1586: return GOOSEBERRY_DB_UNIQUE;
        case 1216: case 1217: case 1451: case 1452: return GOOSEBERRY_DB_RELATED;
        case 1048: case 1264: case 1292: case 1364: case 1366: case 1406: case 3140: case 3819: case 4025: return GOOSEBERRY_DB_INVALID;
        case 1205: case 1213: case 1969: case 3024: case 3572: return GOOSEBERRY_DB_BUSY;
        case 1040: case 1053: case 1203: case 1317: case 1927: case 4031: return GOOSEBERRY_DB_LOST;
        default: return GOOSEBERRY_DB_ERROR;
        }
    }
    if (rc == TRILOGY_SYSERR) snprintf(out->error, sizeof out->error, "%s", strerror(errno));
    else if (rc == TRILOGY_OPENSSL_ERR) {
        unsigned long e = ERR_get_error();
        snprintf(out->error, sizeof out->error, "TLS: %s", e ? ERR_reason_error_string(e) : "failed");
    } else snprintf(out->error, sizeof out->error, "%s", trilogy_error(rc));
    ERR_clear_error();
    if (rc == TRILOGY_MAX_PACKET_EXCEEDED || rc == TRILOGY_UNKNOWN_TYPE) kind = GOOSEBERRY_DB_ERROR;
    return kind;
}

// ---- the URL --------------------------------------------------------------------------

static int hex(char c) { return c >= '0' && c <= '9' ? c - '0' : (c | 32) >= 'a' && (c | 32) <= 'f' ? (c | 32) - 'a' + 10 : -1; }

static void unescape(char *s) {
    char *o = s;
    if (!s) return;
    for (; *s; s++) {
        if (*s == '%' && hex(s[1]) >= 0 && hex(s[2]) >= 0) { *o++ = (char)(hex(s[1]) * 16 + hex(s[2])); s += 2; }
        else *o++ = *s;
    }
    *o = 0;
}

// Splits s at the last or first c and returns what follows it, or NULL.
static char *split(char *s, char c, int last) {
    char *at = last ? strrchr(s, c) : strchr(s, c);
    if (!at) return NULL;
    *at = 0;
    return at + 1;
}

// Fills o with pointers into url, which it cuts up. Returns what is wrong, or NULL.
static const char *parse_url(char *url, trilogy_sockopt_t *o) {
    char *rest = strstr(url, "://"), *options, *at, *port, *end;
    o->hostname = "127.0.0.1";
    o->username = "root";
    o->port = 3306;
    o->ssl_mode = TRILOGY_SSL_PREFERRED_NOVERIFY;
    if (!rest || (strncmp(url, "mysql:", 6) && strncmp(url, "mariadb:", 8))) return "the URL must begin with mysql:// or mariadb://";
    rest += 3;
    options = split(rest, '?', 0);
    o->database = split(rest, '/', 0);
    if (o->database && !*o->database) o->database = NULL;
    if ((at = split(rest, '@', 1))) {
        o->password = split(rest, ':', 0);
        o->username = rest;
        rest = at;
    }
    if (*rest == '[') { // IPv6
        rest++;
        at = split(rest, ']', 0);
        port = at && *at == ':' ? at + 1 : NULL;
    } else port = split(rest, ':', 0);
    if (*rest) o->hostname = rest;
    if (port) {
        long n = strtol(port, &end, 10);
        if (*end || n < 1 || n > 65535) return "bad port in the URL";
        o->port = (uint16_t)n;
    }
    while (options && *options) {
        char *next = split(options, '&', 0), *value = split(options, '=', 0);
        if (!value) return "bad option in the URL";
        unescape(value);
        if (!strcmp(options, "socket")) o->path = value;
        else if (!strcmp(options, "ca")) o->ssl_ca = value;
        else if (!strcmp(options, "tls") && !strcmp(value, "off")) o->ssl_mode = TRILOGY_SSL_DISABLED;
        else if (!strcmp(options, "tls") && !strcmp(value, "prefer")) o->ssl_mode = TRILOGY_SSL_PREFERRED_NOVERIFY;
        else if (!strcmp(options, "tls") && !strcmp(value, "require")) o->ssl_mode = TRILOGY_SSL_REQUIRED_NOVERIFY;
        else if (!strcmp(options, "tls") && !strcmp(value, "verify")) o->ssl_mode = TRILOGY_SSL_VERIFY_IDENTITY;
        else return "unknown option in the URL"; // a mistyped tls=verify must not pass
        options = next;
    }
    unescape(o->username);
    unescape(o->password);
    unescape(o->database);
    if (o->path) { // nothing leaves the machine; trilogy would prefer the host
        o->hostname = NULL;
        o->ssl_mode = TRILOGY_SSL_DISABLED;
    }
    if (o->database) o->flags |= TRILOGY_CAPABILITIES_CONNECT_WITH_DB;
    if (o->password) o->password_len = strlen(o->password);
    return NULL;
}

// ---- connecting -------------------------------------------------------------------------

static int flush(trilogy_conn_t *c, int rc) {
    while (rc == TRILOGY_AGAIN) {
        if ((rc = trilogy_sock_wait_write(c->socket)) < 0) return rc;
        rc = trilogy_flush_writes(c);
    }
    return rc;
}

static int authenticated(trilogy_conn_t *c, trilogy_handshake_t *h) {
    int rc;
    while ((rc = trilogy_auth_recv(c, h)) == TRILOGY_AGAIN) {
        if ((rc = trilogy_sock_wait_read(c->socket)) < 0) return rc;
    }
    return rc;
}

// Like trilogy_connect, which leaves out TLS.
static int handshake(trilogy_conn_t *c, const trilogy_sockopt_t *o) {
    trilogy_handshake_t h;
    int rc = trilogy_connect_send(c, o);
    if (rc < 0) return rc;
    while ((rc = trilogy_connect_recv(c, &h)) == TRILOGY_AGAIN) {
        if ((rc = trilogy_sock_wait_read(c->socket)) < 0) return rc;
    }
    if (rc < 0) return rc;
    if (o->ssl_mode != TRILOGY_SSL_DISABLED) {
        if (h.capabilities & TRILOGY_CAPABILITIES_SSL) {
            if ((rc = flush(c, trilogy_ssl_request_send(c))) < 0 || (rc = trilogy_sock_upgrade_ssl(c->socket)) < 0) return rc;
        } else if (o->ssl_mode != TRILOGY_SSL_PREFERRED_NOVERIFY) return TRILOGY_UNSUPPORTED;
    }
    if ((rc = flush(c, trilogy_auth_send(c, &h))) < 0) return rc;
    rc = authenticated(c, &h);
    if (rc == TRILOGY_AUTH_SWITCH) {
        if ((rc = flush(c, trilogy_auth_switch_send(c, &h))) < 0) return rc;
        rc = authenticated(c, &h);
    }
    return rc;
}

static int command(trilogy_conn_t *c, const char *sql) {
    uint64_t n;
    return trilogy_query(c, sql, strlen(sql), &n);
}

static void mysql_close(void *p) {
    client *m = p;
    if (m->conn.socket) trilogy_close(&m->conn); // says goodbye, or finds that it can't
    trilogy_free(&m->conn);
    for (int i = 0; i < CACHED; i++) free(m->cache[i].sql);
    free(m);
}

static void *mysql_open(const char *url, gooseberry_db_sink *out) {
    trilogy_sockopt_t o = {0};
    client *m = calloc(1, sizeof *m);
    char *copy = strdup(url);
    const char *wrong;
    int rc;
    if (!m || !copy) { free(m); free(copy); fail(out, GOOSEBERRY_DB_LOST, "out of memory"); return NULL; }
    if ((wrong = parse_url(copy, &o))) { free(m); free(copy); fail(out, GOOSEBERRY_DB_LOST, wrong); return NULL; }
    o.encoding = TRILOGY_CHARSET_UTF8MB4_GENERAL_CI;
    o.flags |= TRILOGY_CAPABILITIES_FOUND_ROWS; // UPDATE counts the rows it found, as in PostgreSQL
    o.connect_timeout.tv_sec = 5;
    o.read_timeout.tv_sec = 35; // a little more than the server's limit below
    o.write_timeout.tv_sec = 35;
    o.keepalive_enabled = !o.path;
    o.keepalive_idle = 30;
    if (trilogy_init(&m->conn)) { free(m); free(copy); fail(out, GOOSEBERRY_DB_LOST, "out of memory"); return NULL; }
    rc = handshake(&m->conn, &o);
    if (rc >= 0) {
        rc = command(&m->conn, "SET time_zone = '+00:00', sql_mode = CONCAT(@@sql_mode, ',STRICT_TRANS_TABLES')");
        // MySQL has the first, for SELECT only; MariaDB the second.
        if (rc >= 0 && command(&m->conn, "SET max_execution_time = 30000") == TRILOGY_ERR) command(&m->conn, "SET max_statement_time = 30");
    }
    free(copy);
    if (rc >= 0) return m;
    if (rc == TRILOGY_UNSUPPORTED) fail(out, GOOSEBERRY_DB_LOST, "the server offers no TLS, or a way to log in that is not supported");
    else failed(&m->conn, rc, out);
    mysql_close(m);
    return NULL;
}

static int mysql_alive(void *p) { return trilogy_ping(&((client *)p)->conn) >= 0; }

// ---- statements ---------------------------------------------------------------------------

static int prepare(client *m, const char *sql, size_t len, trilogy_stmt_t **stmt) {
    prepared *p;
    int rc;
    for (int i = 0; i < CACHED; i++) {
        p = &m->cache[i];
        if (p->sql && p->len == len && !memcmp(p->sql, sql, len)) { *stmt = &p->stmt; return TRILOGY_OK; }
    }
    p = &m->cache[m->next];
    if (p->sql) {
        free(p->sql);
        p->sql = NULL;
        if ((rc = trilogy_stmt_close(&m->conn, &p->stmt)) < 0) return rc;
    }
    if ((rc = trilogy_stmt_prepare(&m->conn, sql, len, &p->stmt)) < 0) return rc;
    for (int i = 0; i < p->stmt.parameter_count + p->stmt.column_count; i++) {
        trilogy_column_t c;
        if ((rc = trilogy_read_full_column(&m->conn, &c)) < 0) return rc;
    }
    if (!(p->sql = malloc(len + 1))) return TRILOGY_MEM_ERROR;
    memcpy(p->sql, sql, len);
    p->len = len;
    m->next = (m->next + 1) % CACHED;
    *stmt = &p->stmt;
    return TRILOGY_OK;
}

// Text needs its length only, so ISO's T and Z are all there is to change.
static void bind_param(trilogy_binary_value_t *v, const gooseberry_db_param *p, char *time) {
    memset(v, 0, sizeof *v);
    switch (p->kind) {
    case 'n': v->is_null = true; v->type = TRILOGY_TYPE_NULL; return;
    case 'i':
        v->type = TRILOGY_TYPE_LONGLONG;
        if (p->text[0] == '-') v->as.int64 = strtoll(p->text, NULL, 10);
        else { v->is_unsigned = true; v->as.uint64 = strtoull(p->text, NULL, 10); }
        return;
    case 'b': v->type = TRILOGY_TYPE_LONGLONG; v->as.int64 = p->text[0] == '1'; return;
    case 'f': v->type = TRILOGY_TYPE_DOUBLE; v->as.dbl = strtod(p->text, NULL); return;
    default:
        v->type = TRILOGY_TYPE_VAR_STRING;
        v->as.str.data = p->text;
        v->as.str.len = p->len;
        if (p->kind == 't' && p->len < 40 && p->len > 10) {
            memcpy(time, p->text, p->len);
            if (time[10] == 'T') time[10] = ' ';
            v->as.str.data = time;
            if (time[p->len - 1] == 'Z') v->as.str.len--;
        }
    }
}

static void date_cell(gooseberry_db_sink *out, const trilogy_binary_value_t *v) {
    char s[64];
    int n = snprintf(s, sizeof s, "%04u-%02u-%02u", v->as.date.year, v->as.date.month, v->as.date.day);
    if (v->type != TRILOGY_TYPE_DATE) {
        n += snprintf(s + n, sizeof s - (size_t)n, "T%02u:%02u:%02u", v->as.date.datetime.hour, v->as.date.datetime.minute, v->as.date.datetime.second);
        if (v->as.date.datetime.micro_seconds) {
            n += snprintf(s + n, sizeof s - (size_t)n, ".%06u", v->as.date.datetime.micro_seconds);
            while (s[n - 1] == '0') n--;
        }
        s[n++] = 'Z';
    }
    out->cell(out, s, n);
}

static void value_cell(gooseberry_db_sink *out, const trilogy_binary_value_t *v) {
    char s[64];
    int n = 0;
    bool u = v->is_unsigned;
    if (v->is_null) { out->cell(out, NULL, -1); return; }
    switch (v->type) {
    case TRILOGY_TYPE_LONGLONG: n = u ? snprintf(s, sizeof s, "%llu", (unsigned long long)v->as.uint64) : snprintf(s, sizeof s, "%lld", (long long)v->as.int64); break;
    case TRILOGY_TYPE_LONG:
    case TRILOGY_TYPE_INT24: n = u ? snprintf(s, sizeof s, "%u", v->as.uint32) : snprintf(s, sizeof s, "%d", v->as.int32); break;
    case TRILOGY_TYPE_SHORT: n = snprintf(s, sizeof s, "%d", u ? v->as.uint16 : v->as.int16); break;
    case TRILOGY_TYPE_TINY: n = snprintf(s, sizeof s, "%d", u ? v->as.uint8 : v->as.int8); break;
    case TRILOGY_TYPE_YEAR: n = snprintf(s, sizeof s, "%u", v->as.year); break;
    case TRILOGY_TYPE_FLOAT: n = snprintf(s, sizeof s, "%.9g", (double)v->as.flt); break;
    case TRILOGY_TYPE_DOUBLE: n = snprintf(s, sizeof s, "%.17g", v->as.dbl); break;
    case TRILOGY_TYPE_DATE:
    case TRILOGY_TYPE_DATETIME:
    case TRILOGY_TYPE_TIMESTAMP: date_cell(out, v); return;
    case TRILOGY_TYPE_TIME:
        n = snprintf(s, sizeof s, "%s%02u:%02u:%02u", v->as.time.is_negative ? "-" : "", v->as.time.days * 24 + v->as.time.hour, v->as.time.minute, v->as.time.second);
        break;
    default: out->cell(out, v->as.str.data, (int64_t)v->as.str.len); return;
    }
    out->cell(out, s, n);
}

// The same for a statement without parameters, whose values come as text.
static void text_cell(gooseberry_db_sink *out, const trilogy_value_t *v, TRILOGY_TYPE_t type) {
    char s[64];
    int n = (int)v->data_len;
    if (v->is_null) { out->cell(out, NULL, -1); return; }
    if ((type != TRILOGY_TYPE_DATETIME && type != TRILOGY_TYPE_TIMESTAMP) || v->data_len < 19 || v->data_len > 40) {
        out->cell(out, v->data, (int64_t)v->data_len);
        return;
    }
    memcpy(s, v->data, v->data_len);
    s[10] = 'T';
    if (n > 19) {
        while (s[n - 1] == '0') n--;
        if (s[n - 1] == '.') n--;
    }
    s[n++] = 'Z';
    out->cell(out, s, n);
}

static int read_rows(client *m, trilogy_stmt_t *stmt, uint64_t n, gooseberry_db_sink *out) {
    trilogy_column_t *columns = calloc(n, sizeof *columns); // of each only type and flags stay valid
    void *values = calloc(n, stmt ? sizeof(trilogy_binary_value_t) : sizeof(trilogy_value_t));
    int64_t rows = 0;
    int rc = columns && values ? TRILOGY_OK : TRILOGY_MEM_ERROR;
    if (rc == TRILOGY_OK) out->columns(out, (int)n);
    for (uint64_t i = 0; i < n && rc >= 0; i++) {
        rc = trilogy_read_full_column(&m->conn, &columns[i]);
        if (rc >= 0) out->cell(out, columns[i].name, (int64_t)columns[i].name_len);
    }
    if (stmt) stmt->column_count = (uint16_t)n; // the table may have changed since
    while (rc >= 0) {
        rc = stmt ? trilogy_stmt_read_full_row(&m->conn, stmt, columns, values) : trilogy_read_full_row(&m->conn, values);
        if (rc < 0) break;
        for (uint64_t i = 0; i < n; i++) {
            if (stmt) value_cell(out, (trilogy_binary_value_t *)values + i);
            else text_cell(out, (trilogy_value_t *)values + i, columns[i].type);
        }
        rows++;
    }
    free(columns);
    free(values);
    out->affected = rows;
    return rc == TRILOGY_EOF ? TRILOGY_OK : rc;
}

static int mysql_run(void *p, const char *sql, size_t len, const gooseberry_db_param *params, int count, gooseberry_db_sink *out) {
    client *m = p;
    trilogy_stmt_t *stmt = NULL;
    uint64_t columns = 0;
    int rc;
    ERR_clear_error();
    if (count == 0) rc = trilogy_query(&m->conn, sql, len, &columns);
    else {
        trilogy_binary_value_t *values;
        char (*times)[40];
        if ((rc = prepare(m, sql, len, &stmt)) < 0) return failed(&m->conn, rc, out);
        if (stmt->parameter_count != count) return fail(out, GOOSEBERRY_DB_ERROR, "the number of parameters differs from that of the question marks");
        values = calloc((size_t)count, sizeof *values);
        times = calloc((size_t)count, sizeof *times);
        if (values && times) {
            for (int i = 0; i < count; i++) bind_param(&values[i], &params[i], times[i]);
            rc = trilogy_stmt_execute(&m->conn, stmt, TRILOGY_CURSOR_TYPE_NO_CURSOR, values, &columns);
        } else rc = TRILOGY_MEM_ERROR;
        free(values);
        free(times);
    }
    if (rc < 0 && rc != TRILOGY_HAVE_RESULTS) return failed(&m->conn, rc, out);
    if (rc == TRILOGY_HAVE_RESULTS || columns) {
        rc = read_rows(m, stmt, columns, out);
        return rc < 0 ? failed(&m->conn, rc, out) : GOOSEBERRY_DB_OK;
    }
    out->affected = (int64_t)m->conn.affected_rows;
    out->insert_id = (int64_t)m->conn.last_insert_id;
    return GOOSEBERRY_DB_OK;
}

// The length of the first statement, up to its ';', which quotes and comments
// may contain. *empty: there is nothing but space and comments in it.
static size_t statement_len(const char *s, size_t n, int *empty) {
    size_t i = 0;
    *empty = 1;
    while (i < n && s[i] != ';') {
        char c = s[i];
        if (c == '\'' || c == '"' || c == '`') {
            for (i++; i < n && s[i] != c; i++) if (s[i] == '\\' && c != '`') i++;
            i++;
            *empty = 0;
        } else if (c == '#' || (c == '-' && i + 1 < n && s[i + 1] == '-')) {
            while (i < n && s[i] != '\n') i++;
        } else if (c == '/' && i + 1 < n && s[i + 1] == '*') {
            if (i + 2 < n && (s[i + 2] == '!' || s[i + 2] == '+')) *empty = 0; // a comment that is run
            for (i += 2; i + 1 < n && !(s[i] == '*' && s[i + 1] == '/'); i++) {}
            i += 2;
        } else {
            if (!strchr(" \t\r\n", c)) *empty = 0;
            i++;
        }
    }
    return i < n ? i : n;
}

static int mysql_script(void *p, const char *sql, size_t len, gooseberry_db_sink *out) {
    while (len) {
        int empty;
        size_t n = statement_len(sql, len, &empty);
        if (!empty) {
            client *m = p;
            uint64_t columns = 0;
            int rc = trilogy_query(&m->conn, sql, n, &columns);
            trilogy_column_t c;
            for (uint64_t i = 0; i < columns && (rc >= 0 || rc == TRILOGY_HAVE_RESULTS); i++) rc = trilogy_read_full_column(&m->conn, &c);
            if (columns && rc >= 0) {
                trilogy_value_t *values = calloc(columns, sizeof *values);
                while (values && (rc = trilogy_read_full_row(&m->conn, values)) >= 0) {}
                free(values);
                if (rc == TRILOGY_EOF) rc = TRILOGY_OK;
            }
            if (rc < 0) return failed(&m->conn, rc, out);
        }
        n = n < len ? n + 1 : len;
        sql += n;
        len -= n;
    }
    return GOOSEBERRY_DB_OK;
}

uint64_t gooseberry_mysql_driver(void) {
    static const gooseberry_db_driver driver = {GOOSEBERRY_DB_MYSQL, mysql_open, mysql_close, mysql_alive, mysql_run, mysql_script};
    return (uint64_t)(uintptr_t)&driver;
}
