/* Replaces the config.h that nghttp2 generates. */
#ifndef GOOSEBERRY_VENDOR_CONFIG_H
#define GOOSEBERRY_VENDOR_CONFIG_H
#ifdef _WIN32
#ifndef WIN32
#define WIN32 1
#endif
#define HAVE_WINDOWS_H 1
#define HAVE_GETTICKCOUNT64 1
#else
#define HAVE_ARPA_INET_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_CLOCK_GETTIME 1
#define HAVE_DECL_CLOCK_MONOTONIC 1
#endif
#ifdef _MSC_VER
#include <stddef.h>
#define NGHTTP2_NORETURN __declspec(noreturn)
typedef ptrdiff_t ssize_t;
#else
#define NGHTTP2_NORETURN __attribute__((noreturn))
#endif
#endif
