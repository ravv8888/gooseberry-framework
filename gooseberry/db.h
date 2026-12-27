// Between gooseberry's database module (db.c, db.goose) and the drivers, gooseberry_pg and
// gooseberry_mysql, which are built apart from it.

#ifndef GOOSEBERRY_DB_H
#define GOOSEBERRY_DB_H

#include <stddef.h>
#include <stdint.h>

// What became of a statement; db.goose turns these into HTTP statuses.
enum {
    GOOSEBERRY_DB_OK,
    GOOSEBERRY_DB_ERROR,    // a mistake in the program, most likely
    GOOSEBERRY_DB_UNIQUE,   // a row with this key exists
    GOOSEBERRY_DB_RELATED,  // a foreign key forbids it
    GOOSEBERRY_DB_INVALID,  // the database refuses the value
    GOOSEBERRY_DB_BUSY,     // deadlock and the like: trying again may help
    GOOSEBERRY_DB_LOST,     // no connection
};

enum { GOOSEBERRY_DB_POSTGRES = 1, GOOSEBERRY_DB_MYSQL = 2 };

typedef struct {
    char        kind; // i integer, f float, b "0" or "1", s text, t ISO time, n NULL
    const char *text; // ends with a 0, which len doesn't count
    size_t      len;
} gooseberry_db_param;

// Where a driver puts its answer: all column names first, then the rows, cell
// by cell, as text. Times as 2026-12-31T23:59:59.5Z.
typedef struct gooseberry_db_sink gooseberry_db_sink;
struct gooseberry_db_sink {
    void (*columns)(gooseberry_db_sink *s, int count);
    void (*cell)(gooseberry_db_sink *s, const void *text, int64_t len); // -1: NULL. Column names too.
    int64_t affected;
    int64_t insert_id;
    char    error[512];
};

typedef struct {
    int dialect;
    // NULL and an error if that fails.
    void *(*open)(const char *url, gooseberry_db_sink *out);
    void (*close)(void *c);
    int (*alive)(void *c); // asks the server
    // One statement; ? stands for a parameter, ?? for a question mark.
    int (*run)(void *c, const char *sql, size_t len, const gooseberry_db_param *params, int count, gooseberry_db_sink *out);
    // Several statements without parameters or results.
    int (*script)(void *c, const char *sql, size_t len, gooseberry_db_sink *out);
} gooseberry_db_driver;

#endif
