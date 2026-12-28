/* Replaces the config.h that nghttp2, nghttp3 and ngtcp2 each generate. */
#ifndef GOOSEBERRY_VENDOR_CONFIG_H
#define GOOSEBERRY_VENDOR_CONFIG_H
#define NGHTTP2_NORETURN __attribute__((noreturn))
#define HAVE_ARPA_INET_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_NETINET_IP_H 1
#define HAVE_UNISTD_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_LIMITS_H 1
#define HAVE_CLOCK_GETTIME 1
#define HAVE_DECL_CLOCK_MONOTONIC 1
#ifdef __linux__
#define HAVE_ENDIAN_H 1
#define HAVE_BYTESWAP_H 1
#define HAVE_DECL_BE64TOH 1
#define HAVE_DECL_BSWAP_64 1
#define HAVE_ASM_TYPES_H 1
#define HAVE_LINUX_NETLINK_H 1
#define HAVE_LINUX_RTNETLINK_H 1
#else
#define HAVE_DECL_BE64TOH 0
#define HAVE_DECL_BSWAP_64 0
#endif
#endif
