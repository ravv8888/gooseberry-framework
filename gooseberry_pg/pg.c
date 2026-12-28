#include "db.h"

#if defined(__has_include) && __has_include(<postgresql/libpq-fe.h>)
#include <postgresql/libpq-fe.h>
#else
#include <libpq-fe.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { TIMESTAMP = 1114, TIMESTAMPTZ = 1184 }; // type OIDs

static int fail(gooseberry_db_sink *out, int kind, const char *message) {
    size_t n;
    snprintf(out->error, sizeof out->error, "%s", message);
    n = strlen(out->error);
    while (n && out->error[n - 1] == '\n') out->error[--n] = 0;
    return kind;
}

static int failed(PGconn *c, const PGresult *r, gooseberry_db_sink *out) {
    const char *code = r ? PQresultErrorField(r, PG_DIAG_SQLSTATE) : NULL;
    int kind = GOOSEBERRY_DB_ERROR;
    if (PQstatus(c) == CONNECTION_BAD) kind = GOOSEBERRY_DB_LOST;
    else if (!code) kind = GOOSEBERRY_DB_ERROR;
    else if (!strcmp(code, "23505")) kind = GOOSEBERRY_DB_UNIQUE;
    else if (!strcmp(code, "23503") || !strcmp(code, "23001")) kind = GOOSEBERRY_DB_RELATED;
    else if (!strncmp(code, "23", 2) || !strncmp(code, "22", 2)) kind = GOOSEBERRY_DB_INVALID;
    else if (!strncmp(code, "40", 2) || !strcmp(code, "55P03") || !strcmp(code, "57014")) kind = GOOSEBERRY_DB_BUSY;
    else if (!strncmp(code, "08", 2) || !strncmp(code, "57P", 3)) kind = GOOSEBERRY_DB_LOST;
    return fail(out, kind, r ? PQresultErrorMessage(r) : PQerrorMessage(c));
}

static void ignore_notice(void *arg, const PGresult *r) { (void)arg, (void)r; }

static void *pg_open(const char *url, gooseberry_db_sink *out) {
    // What comes after the URL overrides it, what comes before is a default.
    const char *names[] = {"connect_timeout", "keepalives_idle", "fallback_application_name", "dbname", "client_encoding", NULL};
    const char *values[] = {"5", "30", "gooseberry", url, "UTF8", NULL};
    PGconn *c = PQconnectdbParams(names, values, 1);
    PGresult *r;
    int ok;
    if (PQstatus(c) != CONNECTION_OK) {
        fail(out, GOOSEBERRY_DB_LOST, PQerrorMessage(c));
        PQfinish(c);
        return NULL;
    }
    PQsetNoticeReceiver(c, ignore_notice, NULL);
    r = PQexec(c, "SET TIME ZONE 'UTC'; SET datestyle = 'ISO'; SET statement_timeout = '30s'");
    ok = PQresultStatus(r) == PGRES_COMMAND_OK;
    if (!ok) failed(c, r, out);
    PQclear(r);
    if (!ok) { PQfinish(c); return NULL; }
    return c;
}

static void pg_close(void *c) { PQfinish(c); }

static int pg_alive(void *c) {
    PGresult *r = PQexec(c, "SELECT 1");
    int ok = PQresultStatus(r) == PGRES_TUPLES_OK;
    PQclear(r);
    return ok;
}

// Turns ? into $1, $2, ... outside of quotes and comments. Returns NULL if the
// number of parameters is wrong.
static char *number_params(const char *sql, size_t n, int count) {
    char *out = malloc(n * 7 + 1), *o = out;
    int found = 0;
    size_t i = 0;
    if (!out) return NULL;
    while (i < n) {
        char c = sql[i];
        size_t end = i + 1;
        if (c == '\'' || c == '"') {
            while (end < n && sql[end] != c) end++; // a doubled quote starts another text at once
            end++;
        } else if (c == '-' && end < n && sql[end] == '-') {
            while (end < n && sql[end] != '\n') end++;
        } else if (c == '/' && end < n && sql[end] == '*') {
            end++;
            while (end + 1 < n && !(sql[end] == '*' && sql[end + 1] == '/')) end++;
            end += 2;
        } else if (c == '?') {
            if (end < n && sql[end] == '?') { *o++ = '?'; i += 2; continue; }
            if (++found > 65535) break;
            o += sprintf(o, "$%d", found);
            i++;
            continue;
        }
        if (end > n) end = n;
        memcpy(o, sql + i, end - i);
        o += end - i;
        i = end;
    }
    *o = 0;
    if (found != count) { free(out); return NULL; }
    return out;
}

// "2026-12-31 23:59:59.5+00" to "2026-12-31T23:59:59.5Z".
static void time_cell(gooseberry_db_sink *out, const char *s, int n) {
    char t[64];
    if (n < 19 || n >= (int)sizeof t - 1 || s[10] != ' ') { out->cell(out, s, n); return; } // infinity, or BC
    memcpy(t, s, (size_t)n);
    t[10] = 'T';
    if (n >= 22 && !memcmp(t + n - 3, "+00", 3)) n -= 3;
    t[n++] = 'Z';
    out->cell(out, t, n);
}

static int pg_run(void *conn, const char *sql, size_t len, const gooseberry_db_param *params, int count, gooseberry_db_sink *out) {
    char *numbered = number_params(sql, len, count);
    const char **values;
    PGresult *r;
    int kind = GOOSEBERRY_DB_OK;
    if (!numbered) return fail(out, GOOSEBERRY_DB_ERROR, "the number of parameters differs from that of the question marks");
    values = calloc((size_t)count + 1, sizeof *values);
    if (!values) { free(numbered); return fail(out, GOOSEBERRY_DB_ERROR, "out of memory"); }
    for (int i = 0; i < count; i++) {
        values[i] = params[i].kind == 'n' ? NULL : params[i].text;
        if (values[i] && memchr(values[i], 0, params[i].len)) kind = fail(out, GOOSEBERRY_DB_INVALID, "PostgreSQL has no text with a zero byte");
    }
    if (kind) { free(values); free(numbered); return kind; }
    r = PQexecParams(conn, numbered, count, NULL, values, NULL, NULL, 0);
    free(values);
    free(numbered);
    switch (PQresultStatus(r)) {
    case PGRES_TUPLES_OK: {
        int n = PQnfields(r), rows = PQntuples(r);
        out->columns(out, n);
        for (int k = 0; k < n; k++) out->cell(out, PQfname(r, k), (int64_t)strlen(PQfname(r, k)));
        for (int i = 0; i < rows; i++) {
            for (int k = 0; k < n; k++) {
                Oid type = PQftype(r, k);
                if (PQgetisnull(r, i, k)) out->cell(out, NULL, -1);
                else if (type == TIMESTAMP || type == TIMESTAMPTZ) time_cell(out, PQgetvalue(r, i, k), PQgetlength(r, i, k));
                else out->cell(out, PQgetvalue(r, i, k), PQgetlength(r, i, k));
            }
        }
    }   // fall through
    case PGRES_COMMAND_OK:
    case PGRES_EMPTY_QUERY:
        out->affected = strtoll(PQcmdTuples(r), NULL, 10);
        break;
    default:
        kind = failed(conn, r, out);
    }
    PQclear(r);
    return kind;
}

static int pg_script(void *conn, const char *sql, size_t len, gooseberry_db_sink *out) {
    char *text = malloc(len + 1);
    PGresult *r;
    int kind = GOOSEBERRY_DB_OK;
    ExecStatusType st;
    if (!text) return fail(out, GOOSEBERRY_DB_ERROR, "out of memory");
    memcpy(text, sql, len);
    text[len] = 0;
    r = PQexec(conn, text);
    free(text);
    st = PQresultStatus(r);
    if (st != PGRES_COMMAND_OK && st != PGRES_TUPLES_OK && st != PGRES_EMPTY_QUERY) kind = failed(conn, r, out);
    // A transaction in which something failed answers COMMIT with a rollback.
    else if (len == 6 && !memcmp(sql, "COMMIT", 6) && !strcmp(PQcmdStatus(r), "ROLLBACK")) {
        kind = fail(out, GOOSEBERRY_DB_ERROR, "the transaction had failed and was rolled back");
    }
    PQclear(r);
    return kind;
}

uint64_t gooseberry_pg_driver(void) {
    static const gooseberry_db_driver driver = {GOOSEBERRY_DB_POSTGRES, pg_open, pg_close, pg_alive, pg_run, pg_script};
    return (uint64_t)(uintptr_t)&driver;
}
