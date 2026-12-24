/*
 * DroverShim.c - macOS C11 network interposition shim for Discord Drover
 *
 * Protocol parity with hdrover/discord-drover v0.10 + Discord Phoenix support:
 *   - drover.ini [drover] proxy = ... (Direct / HTTP / HTTPS->HTTP / SOCKS5,
 *     IPv6 [::1]:port, passwords containing ':' or '@', bare host:port)
 *   - UDP Voice IP Discovery prelude (74-byte 0x00 0x01 0x00 0x46 trigger on
 *     AF_INET/AF_INET6 SOCK_DGRAM; live drover-packet.bin re-read + 0x00 +
 *     0x01 + 50ms nanosleep; separate per-fd state cleared on close)
 *   - HTTP CONNECT Proxy-Authorization: Basic injection after first CRLF
 *     (case-insensitive duplicate check, no User-Agent dependency, scattered
 *     sendmsg/writev iovec support)
 *   - SOCKS5 proxy translation with optional RFC 1929 username/password auth,
 *     IPv4/IPv6/Domain CONNECT & replies, partial recv/recvfrom/recvmsg/read/readv
 *     + MSG_PEEK + final-byte pinning, HTTP 200 / 502 synthetic replies,
 *     non-blocking poll with 10s monotonic deadline and EINTR/EAGAIN handling
 *   - macOS system proxy API spoofing (CFNetworkCopySystemProxySettings &
 *     SCDynamicStoreCopyProxies) for Phoenix (Rust/GPUI) and updater_client
 *   - Child process env propagation & on-the-fly UserData Mach-O re-signing
 *     (posix_spawn, posix_spawnp, execve) for Phoenix relaunches & helpers.
 */

#if defined(__APPLE__)
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#else
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include "DroverShim.h"

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if !defined(_WIN32)
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

#if defined(__APPLE__) && !defined(DROVER_SHIM_TESTING)
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#endif

#ifdef DROVER_SHIM_TESTING
#define DROVER_TESTABLE
#else
#define DROVER_TESTABLE static

typedef enum {
    DROVER_PROXY_DIRECT = 0,
    DROVER_PROXY_HTTP   = 1,
    DROVER_PROXY_SOCKS5 = 2
} drover_proxy_mode_t;

typedef struct {
    drover_proxy_mode_t mode;
    bool is_specified;
    bool has_auth;
    char login[512];
    char password[512];
    char host[512];
    uint16_t port;
} drover_proxy_config_t;
#endif /* DROVER_SHIM_TESTING */

/* ------------------------------------------------------------------------- */
/* Pure Portable Protocol Helpers                                            */
/* ------------------------------------------------------------------------- */

static uint8_t ascii_tolower(uint8_t c) {
    if (c >= (uint8_t)'A' && c <= (uint8_t)'Z') {
        return (uint8_t)(c + ('a' - 'A'));
    }
    return c;
}

static bool ascii_isspace(uint8_t c) {
    return c == (uint8_t)' ' || c == (uint8_t)'\t' ||
           c == (uint8_t)'\r' || c == (uint8_t)'\n';
}

static bool ascii_isalnum(uint8_t c) {
    return (c >= (uint8_t)'a' && c <= (uint8_t)'z') ||
           (c >= (uint8_t)'A' && c <= (uint8_t)'Z') ||
           (c >= (uint8_t)'0' && c <= (uint8_t)'9');
}

static bool ascii_isdigit(uint8_t c) {
    return c >= (uint8_t)'0' && c <= (uint8_t)'9';
}

static bool ascii_eq_ci_mem(const char *a, size_t a_len, const char *lit) {
    size_t lit_len = strlen(lit);
    if (a_len != lit_len) {
        return false;
    }
    for (size_t i = 0; i < a_len; i++) {
        if (ascii_tolower((uint8_t)a[i]) != ascii_tolower((uint8_t)lit[i])) {
            return false;
        }
    }
    return true;
}

static void secure_zero(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len-- > 0) {
        *p++ = 0;
    }
}

static void trim_span(const char **begin_io, const char **end_io) {
    const char *b = *begin_io;
    const char *e = *end_io;
    while (b < e && ascii_isspace((uint8_t)*b)) {
        b++;
    }
    while (e > b && ascii_isspace((uint8_t)e[-1])) {
        e--;
    }
    *begin_io = b;
    *end_io = e;
}

static bool parse_port_span(const char *begin, const char *end, uint16_t *port_out) {
    size_t len = (size_t)(end - begin);
    if (len == 0 || len > 5) {
        return false;
    }
    uint32_t value = 0;
    for (size_t i = 0; i < len; i++) {
        if (!ascii_isdigit((uint8_t)begin[i])) {
            return false;
        }
        value = value * 10u + (uint32_t)(begin[i] - '0');
    }
    if (value < 1u || value > 65535u) {
        return false;
    }
    *port_out = (uint16_t)value;
    return true;
}

DROVER_TESTABLE bool drover_parse_proxy_url(const char *url, drover_proxy_config_t *out) {
    if (out == NULL) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    out->mode = DROVER_PROXY_DIRECT;

    if (url == NULL) {
        return false;
    }

    const char *begin = url;
    const char *end = url + strlen(url);
    trim_span(&begin, &end);
    if (begin == end) {
        return false;
    }

    /* Strip optional trailing slashes (matching Models.swift & DroverLauncher). */
    while (end > begin && end[-1] == '/') {
        end--;
    }
    if (begin == end) {
        return false;
    }

    /* Optional scheme: ([a-z\d]+):// */
    drover_proxy_mode_t mode = DROVER_PROXY_HTTP;
    const char *scheme_sep = NULL;
    for (const char *p = begin; p + 2 < end; p++) {
        if (p[0] == ':' && p[1] == '/' && p[2] == '/') {
            if (p > begin) {
                scheme_sep = p;
            }
            break;
        }
        if (!ascii_isalnum((uint8_t)*p)) {
            break;
        }
    }

    const char *rest = begin;
    if (scheme_sep != NULL) {
        size_t scheme_len = (size_t)(scheme_sep - begin);
        if (ascii_eq_ci_mem(begin, scheme_len, "http") ||
            ascii_eq_ci_mem(begin, scheme_len, "https")) {
            mode = DROVER_PROXY_HTTP;
        } else if (ascii_eq_ci_mem(begin, scheme_len, "socks5")) {
            mode = DROVER_PROXY_SOCKS5;
        } else {
            return false;
        }
        rest = scheme_sep + 3;
        if (rest >= end) {
            return false;
        }
    }

    /* Optional userinfo: split on LAST '@', then FIRST ':' (allows '@' and ':' in password). */
    const char *last_at = NULL;
    for (const char *p = end; p > rest; p--) {
        if (p[-1] == '@') {
            last_at = p - 1;
            break;
        }
    }

    bool has_auth = false;
    const char *login_b = NULL;
    const char *login_e = NULL;
    const char *pass_b = NULL;
    const char *pass_e = NULL;
    const char *hostport_b = rest;

    if (last_at != NULL) {
        const char *first_colon = NULL;
        for (const char *p = rest; p < last_at; p++) {
            if (*p == ':') {
                first_colon = p;
                break;
            }
        }
        if (first_colon == NULL) {
            return false;
        }

        login_b = rest;
        login_e = first_colon;
        pass_b = first_colon + 1;
        pass_e = last_at;

        size_t login_len = (size_t)(login_e - login_b);
        size_t pass_len = (size_t)(pass_e - pass_b);
        if (login_len == 0 || pass_len == 0 ||
            login_len >= sizeof(out->login) ||
            pass_len >= sizeof(out->password)) {
            return false;
        }
        has_auth = true;
        hostport_b = last_at + 1;
    }

    const char *hostport_e = end;
    trim_span(&hostport_b, &hostport_e);
    if (hostport_b >= hostport_e) {
        return false;
    }

    /* Parse host:port, supporting bracketed IPv6 [::1]:port. */
    const char *host_b = NULL;
    const char *host_e = NULL;
    const char *port_b = NULL;

    if (*hostport_b == '[') {
        const char *close_bracket = NULL;
        for (const char *p = hostport_b + 1; p < hostport_e; p++) {
            if (*p == ']') {
                close_bracket = p;
                break;
            }
            if (ascii_isspace((uint8_t)*p) || *p == '/') {
                return false;
            }
        }
        if (close_bracket == NULL || close_bracket == hostport_b + 1 ||
            close_bracket + 2 >= hostport_e || close_bracket[1] != ':') {
            return false;
        }
        host_b = hostport_b;
        host_e = close_bracket + 1;
        port_b = close_bracket + 2;
    } else {
        const char *colon = NULL;
        for (const char *p = hostport_e; p > hostport_b; p--) {
            if (p[-1] == ':') {
                colon = p - 1;
                break;
            }
        }
        if (colon == NULL || colon == hostport_b || colon + 1 >= hostport_e) {
            return false;
        }
        for (const char *p = hostport_b; p < colon; p++) {
            if (ascii_isspace((uint8_t)*p) || *p == '/' || *p == ':') {
                return false;
            }
        }
        host_b = hostport_b;
        host_e = colon;
        port_b = colon + 1;
    }

    size_t host_len = (size_t)(host_e - host_b);
    if (host_len == 0 || host_len >= sizeof(out->host)) {
        return false;
    }

    uint16_t port = 0;
    if (!parse_port_span(port_b, hostport_e, &port)) {
        return false;
    }

    out->mode = mode;
    out->is_specified = true;
    out->has_auth = has_auth;
    if (has_auth) {
        size_t login_len = (size_t)(login_e - login_b);
        size_t pass_len = (size_t)(pass_e - pass_b);
        memcpy(out->login, login_b, login_len);
        out->login[login_len] = '\0';
        memcpy(out->password, pass_b, pass_len);
        out->password[pass_len] = '\0';
    }
    memcpy(out->host, host_b, host_len);
    out->host[host_len] = '\0';
    out->port = port;
    return true;
}

DROVER_TESTABLE void drover_parse_ini_buffer(const char *ini_text, drover_proxy_config_t *out) {
    if (out == NULL) {
        return;
    }
    memset(out, 0, sizeof(*out));
    out->mode = DROVER_PROXY_DIRECT;

    if (ini_text == NULL) {
        return;
    }

    const char *p = ini_text;
    /* Skip optional UTF-8 BOM. */
    if ((uint8_t)p[0] == 0xEFu && (uint8_t)p[1] == 0xBBu && (uint8_t)p[2] == 0xBFu) {
        p += 3;
    }

    bool in_drover_section = false;
    while (*p != '\0') {
        const char *line_b = p;
        while (*p != '\0' && *p != '\n') {
            p++;
        }
        const char *line_e = p;
        if (*p == '\n') {
            p++;
        }

        trim_span(&line_b, &line_e);
        if (line_b >= line_e || *line_b == ';' || *line_b == '#') {
            continue;
        }

        if (*line_b == '[') {
            const char *close_b = NULL;
            for (const char *q = line_b + 1; q < line_e; q++) {
                if (*q == ']') {
                    close_b = q;
                    break;
                }
            }
            if (close_b != NULL) {
                const char *sec_b = line_b + 1;
                const char *sec_e = close_b;
                trim_span(&sec_b, &sec_e);
                in_drover_section = ascii_eq_ci_mem(sec_b, (size_t)(sec_e - sec_b), "drover");
            }
            continue;
        }

        if (!in_drover_section) {
            continue;
        }

        const char *eq = NULL;
        for (const char *q = line_b; q < line_e; q++) {
            if (*q == '=') {
                eq = q;
                break;
            }
        }
        if (eq == NULL) {
            continue;
        }

        const char *key_b = line_b;
        const char *key_e = eq;
        trim_span(&key_b, &key_e);
        if (!ascii_eq_ci_mem(key_b, (size_t)(key_e - key_b), "proxy")) {
            continue;
        }

        const char *val_b = eq + 1;
        const char *val_e = line_e;
        trim_span(&val_b, &val_e);

        size_t val_len = (size_t)(val_e - val_b);
        char val_copy[2048];
        if (val_len >= sizeof(val_copy)) {
            memset(out, 0, sizeof(*out));
            out->mode = DROVER_PROXY_DIRECT;
            continue;
        }
        memcpy(val_copy, val_b, val_len);
        val_copy[val_len] = '\0';
        (void)drover_parse_proxy_url(val_copy, out);
        secure_zero(val_copy, sizeof(val_copy));
    }
}

DROVER_TESTABLE char *drover_base64_encode(const uint8_t *data, size_t len, size_t *out_len) {
    static const char kAlphabet[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    if (out_len != NULL) {
        *out_len = 0;
    }
    if (data == NULL && len > 0) {
        return NULL;
    }
    if (len > ((SIZE_MAX - 1u) / 4u) * 3u) {
        return NULL;
    }

    size_t encoded_len = ((len + 2u) / 3u) * 4u;
    char *encoded = (char *)malloc(encoded_len + 1u);
    if (encoded == NULL) {
        return NULL;
    }

    size_t out = 0;
    for (size_t i = 0; i < len; i += 3u) {
        size_t rem = len - i;
        uint32_t triple = ((uint32_t)data[i]) << 16;
        if (rem > 1u) {
            triple |= ((uint32_t)data[i + 1u]) << 8;
        }
        if (rem > 2u) {
            triple |= (uint32_t)data[i + 2u];
        }
        encoded[out++] = kAlphabet[(triple >> 18) & 0x3Fu];
        encoded[out++] = kAlphabet[(triple >> 12) & 0x3Fu];
        encoded[out++] = (rem > 1u) ? kAlphabet[(triple >> 6) & 0x3Fu] : '=';
        encoded[out++] = (rem > 2u) ? kAlphabet[triple & 0x3Fu] : '=';
    }
    encoded[out] = '\0';

    if (out_len != NULL) {
        *out_len = out;
    }
    return encoded;
}

DROVER_TESTABLE bool drover_has_proxy_auth_header_ci(const uint8_t *buf, size_t len) {
    static const char kNeedle[] = "\r\nproxy-authorization:";
    const size_t needle_len = sizeof(kNeedle) - 1u;

    if (buf == NULL || len < needle_len) {
        return false;
    }
    for (size_t i = 0; i <= len - needle_len; i++) {
        bool match = true;
        for (size_t j = 0; j < needle_len; j++) {
            if (ascii_tolower(buf[i + j]) != (uint8_t)kNeedle[j]) {
                match = false;
                break;
            }
        }
        if (match) {
            return true;
        }
    }
    return false;
}

DROVER_TESTABLE uint8_t *drover_build_http_auth_request(
    const drover_proxy_config_t *cfg,
    const uint8_t *request,
    size_t request_len,
    size_t *out_len
) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    if (cfg == NULL || cfg->mode != DROVER_PROXY_HTTP || !cfg->has_auth ||
        request == NULL || request_len < 12u || memcmp(request, "CONNECT ", 8u) != 0) {
        return NULL;
    }

    /* Locate first CRLF right after the request line. */
    size_t first_crlf = SIZE_MAX;
    for (size_t i = 0; i + 1u < request_len; i++) {
        if (request[i] == '\r' && request[i + 1u] == '\n') {
            first_crlf = i;
            break;
        }
    }
    if (first_crlf == SIZE_MAX || drover_has_proxy_auth_header_ci(request, request_len)) {
        return NULL;
    }

    size_t login_len = strlen(cfg->login);
    size_t pass_len = strlen(cfg->password);
    size_t raw_len = login_len + 1u + pass_len;
    uint8_t *raw = (uint8_t *)malloc(raw_len);
    if (raw == NULL) {
        return NULL;
    }
    memcpy(raw, cfg->login, login_len);
    raw[login_len] = (uint8_t)':';
    memcpy(raw + login_len + 1u, cfg->password, pass_len);

    size_t b64_len = 0;
    char *b64 = drover_base64_encode(raw, raw_len, &b64_len);
    secure_zero(raw, raw_len);
    free(raw);
    if (b64 == NULL) {
        return NULL;
    }

    static const char kHeaderPrefix[] = "Proxy-Authorization: Basic ";
    static const char kCrlf[] = "\r\n";
    const size_t hp_len = sizeof(kHeaderPrefix) - 1u;
    const size_t crlf_len = 2u;

    size_t prefix_len = first_crlf + 2u;
    size_t header_len = hp_len + b64_len + crlf_len;
    size_t suffix_len = request_len - prefix_len;
    if (header_len > SIZE_MAX - request_len) {
        secure_zero(b64, b64_len);
        free(b64);
        return NULL;
    }

    size_t total_len = prefix_len + header_len + suffix_len;
    uint8_t *modified = (uint8_t *)malloc(total_len);
    if (modified == NULL) {
        secure_zero(b64, b64_len);
        free(b64);
        return NULL;
    }

    size_t pos = 0;
    memcpy(modified + pos, request, prefix_len);
    pos += prefix_len;
    memcpy(modified + pos, kHeaderPrefix, hp_len);
    pos += hp_len;
    memcpy(modified + pos, b64, b64_len);
    pos += b64_len;
    memcpy(modified + pos, kCrlf, crlf_len);
    pos += crlf_len;
    memcpy(modified + pos, request + prefix_len, suffix_len);

    secure_zero(b64, b64_len);
    free(b64);

    if (out_len != NULL) {
        *out_len = total_len;
    }
    return modified;
}

DROVER_TESTABLE bool drover_parse_connect_target(
    const uint8_t *buf,
    size_t len,
    char *host_out,
    size_t host_out_size,
    uint16_t *port_out,
    bool *is_ipv6_bracketed_out
) {
    if (buf == NULL || host_out == NULL || host_out_size < 2u ||
        port_out == NULL || len < 12u || memcmp(buf, "CONNECT ", 8u) != 0) {
        return false;
    }

    const uint8_t *p = buf + 8u;
    const uint8_t *end = buf + len;
    const uint8_t *host_b = NULL;
    const uint8_t *host_e = NULL;
    const uint8_t *port_b = NULL;
    bool is_bracketed = false;

    if (*p == (uint8_t)'[') {
        is_bracketed = true;
        host_b = p + 1u;
        const uint8_t *close_br = NULL;
        for (const uint8_t *q = host_b; q < end; q++) {
            if (*q == (uint8_t)']') {
                close_br = q;
                break;
            }
            if (*q == 0 || ascii_isspace(*q)) {
                return false;
            }
        }
        if (close_br == NULL || close_br == host_b ||
            close_br + 2u >= end || close_br[1] != (uint8_t)':') {
            return false;
        }
        host_e = close_br;
        port_b = close_br + 2u;
    } else {
        host_b = p;
        const uint8_t *colon = NULL;
        for (const uint8_t *q = host_b; q < end; q++) {
            if (*q == (uint8_t)':') {
                colon = q;
                break;
            }
            if (*q == 0 || ascii_isspace(*q)) {
                return false;
            }
        }
        if (colon == NULL || colon == host_b || colon + 1u >= end) {
            return false;
        }
        host_e = colon;
        port_b = colon + 1u;
    }

    size_t host_len = (size_t)(host_e - host_b);
    if (host_len == 0 || host_len > 255u || host_len >= host_out_size) {
        return false;
    }

    /* Require 1..5 digits followed immediately by a space ' ' (ensures port wasn't split). */
    const uint8_t *port_p = port_b;
    uint32_t port_val = 0;
    size_t port_digits = 0;
    while (port_p < end && ascii_isdigit(*port_p)) {
        if (port_digits >= 5u) {
            return false;
        }
        port_val = port_val * 10u + (uint32_t)(*port_p - (uint8_t)'0');
        port_digits++;
        port_p++;
    }
    if (port_digits == 0 || port_p >= end || *port_p != (uint8_t)' ' ||
        port_val < 1u || port_val > 65535u) {
        return false;
    }

    memcpy(host_out, host_b, host_len);
    host_out[host_len] = '\0';
    *port_out = (uint16_t)port_val;
    if (is_ipv6_bracketed_out != NULL) {
        *is_ipv6_bracketed_out = is_bracketed;
    }
    return true;
}

#if defined(_WIN32)
/* Minimal pure-C IPv4 literal parser for portable Windows unit tests only. */
static bool parse_ipv4_fallback(const char *s, uint8_t out[4]) {
    uint32_t parts[4] = {0, 0, 0, 0};
    int idx = 0;
    const char *p = s;
    if (*p == '\0') {
        return false;
    }
    while (idx < 4) {
        if (!ascii_isdigit((uint8_t)*p)) {
            return false;
        }
        if (*p == '0' && ascii_isdigit((uint8_t)p[1])) {
            return false;
        }
        uint32_t val = 0;
        int digits = 0;
        while (ascii_isdigit((uint8_t)*p)) {
            val = val * 10u + (uint32_t)(*p - '0');
            if (++digits > 3 || val > 255u) {
                return false;
            }
            p++;
        }
        parts[idx++] = val;
        if (idx < 4) {
            if (*p != '.') {
                return false;
            }
            p++;
        }
    }
    if (*p != '\0') {
        return false;
    }
    for (int i = 0; i < 4; i++) {
        out[i] = (uint8_t)parts[i];
    }
    return true;
}
#endif

DROVER_TESTABLE size_t drover_build_socks5_connect_packet(
    const char *host,
    uint16_t port,
    bool is_ipv6_bracketed,
    uint8_t *out_buf,
    size_t out_cap
) {
    if (host == NULL || out_buf == NULL || port == 0) {
        return 0;
    }

    uint8_t addr4[4];
    uint8_t addr6[16];
    bool is_v4 = false;
    bool is_v6 = false;

#if !defined(_WIN32)
    if (!is_ipv6_bracketed && inet_pton(AF_INET, host, addr4) == 1) {
        is_v4 = true;
    } else if (inet_pton(AF_INET6, host, addr6) == 1) {
        is_v6 = true;
    }
#else
    (void)addr6;
    if (!is_ipv6_bracketed && parse_ipv4_fallback(host, addr4)) {
        is_v4 = true;
    }
#endif

    if (is_v4) {
        if (out_cap < 10u) {
            return 0;
        }
        out_buf[0] = 0x05u;
        out_buf[1] = 0x01u;
        out_buf[2] = 0x00u;
        out_buf[3] = 0x01u;
        memcpy(out_buf + 4u, addr4, 4u);
        out_buf[8] = (uint8_t)((port >> 8) & 0xFFu);
        out_buf[9] = (uint8_t)(port & 0xFFu);
        return 10u;
    }

    if (is_v6) {
        if (out_cap < 22u) {
            return 0;
        }
        out_buf[0] = 0x05u;
        out_buf[1] = 0x01u;
        out_buf[2] = 0x00u;
        out_buf[3] = 0x04u;
        memcpy(out_buf + 4u, addr6, 16u);
        out_buf[20] = (uint8_t)((port >> 8) & 0xFFu);
        out_buf[21] = (uint8_t)(port & 0xFFu);
        return 22u;
    }

    if (is_ipv6_bracketed) {
        return 0;
    }

    size_t host_len = strlen(host);
    if (host_len == 0 || host_len > 255u) {
        return 0;
    }
    size_t needed = 4u + 1u + host_len + 2u;
    if (out_cap < needed) {
        return 0;
    }

    out_buf[0] = 0x05u;
    out_buf[1] = 0x01u;
    out_buf[2] = 0x00u;
    out_buf[3] = 0x03u;
    out_buf[4] = (uint8_t)host_len;
    memcpy(out_buf + 5u, host, host_len);
    out_buf[5u + host_len] = (uint8_t)((port >> 8) & 0xFFu);
    out_buf[6u + host_len] = (uint8_t)(port & 0xFFu);
    return needed;
}

DROVER_TESTABLE bool drover_is_udp_discovery_header(
    const uint8_t *prefix,
    size_t prefix_len,
    size_t total_len,
    bool strict
) {
    if (total_len != 74u) {
        return false;
    }
    if (!strict) {
        return true;
    }
    if (prefix == NULL || prefix_len < 4u) {
        return false;
    }
    return prefix[0] == 0x00u && prefix[1] == 0x01u &&
           prefix[2] == 0x00u && prefix[3] == 0x46u;
}

/* ------------------------------------------------------------------------- */
/* macOS Darwin Runtime Interposition Implementation                         */
/* ------------------------------------------------------------------------- */

#if defined(__APPLE__) && !defined(DROVER_SHIM_TESTING)

#define DROVER_FD_TABLE_SIZE        65536
#define DROVER_MAX_PACKET_BYTES     65507u
#define DROVER_MAX_INI_BYTES        65535u
#define DROVER_MAX_CONNECT_GATHER   (1024u * 1024u)
#define DROVER_SYNC_TIMEOUT_MS      10000LL
#define DROVER_UDP_PRELUDE_NS       (50L * 1000L * 1000L)
#define DROVER_CODESIGN_TIMEOUT_MS  15000LL
#define DROVER_CODESIGN_POLL_NS     (20L * 1000L * 1000L)

static const char kHttp200Reply[] = "HTTP/1.1 200 Connection Established\r\n\r\n";
static const char kHttp502Reply[] = "HTTP/1.1 502 Bad Gateway\r\n\r\n";

/* Packed per-fd state bitfield stored in _Atomic uint32_t for O(1) lock-free access:
 *   bits  0..1 : fd kind (0=UNKNOWN, 1=IGNORED, 2=TCP, 3=UDP)
 *   bit   2    : tcp_first_sent
 *   bit   3    : udp_discovery_done
 *   bits  4..5 : socks5 reply state (0=NONE, 1=PENDING_READ, 2=HTTP_200, 3=HTTP_502)
 *   bits  8..15: socks5 reply byte offset
 *   bits 16..31: 16-bit generation counter (incremented on socket() & close())
 */
#define FD_KIND_UNKNOWN     0u
#define FD_KIND_IGNORED     1u
#define FD_KIND_TCP         2u
#define FD_KIND_UDP         3u
#define FD_KIND_MASK        0x0003u

#define FD_TCP_FIRST_SENT   0x0004u
#define FD_UDP_DISC_DONE    0x0008u

#define FD_REPLY_NONE       0u
#define FD_REPLY_PENDING    1u
#define FD_REPLY_200        2u
#define FD_REPLY_502        3u
#define FD_REPLY_SHIFT      4u
#define FD_REPLY_MASK       0x0030u

#define FD_OFFSET_SHIFT     8u
#define FD_OFFSET_MASK      0xFF00u

#define FD_GEN_SHIFT        16u
#define FD_GEN_MASK         0xFFFF0000u
#define FD_GEN_STEP         0x00010000u

static uint32_t fd_pack_kind(uint32_t kind) {
    return kind & FD_KIND_MASK;
}

static uint32_t fd_unpack_kind(uint32_t state) {
    return state & FD_KIND_MASK;
}

static uint32_t fd_unpack_reply_state(uint32_t state) {
    return (state & FD_REPLY_MASK) >> FD_REPLY_SHIFT;
}

static uint32_t fd_unpack_reply_offset(uint32_t state) {
    return (state & FD_OFFSET_MASK) >> FD_OFFSET_SHIFT;
}

static uint32_t fd_next_gen(uint32_t state) {
    return (state + FD_GEN_STEP) & FD_GEN_MASK;
}

static uint32_t fd_with_reply(uint32_t state, uint32_t reply_state, uint32_t reply_offset) {
    state &= ~(FD_REPLY_MASK | FD_OFFSET_MASK);
    state |= (reply_state << FD_REPLY_SHIFT) & FD_REPLY_MASK;
    state |= (reply_offset << FD_OFFSET_SHIFT) & FD_OFFSET_MASK;
    return state;
}

/* Lock-free fast table for fd < 65536; dynamic fallback for fd >= 65536. */
static _Atomic uint32_t g_fd_table[DROVER_FD_TABLE_SIZE];

typedef struct {
    int fd;
    uint32_t state;
} drover_high_fd_t;

static pthread_mutex_t g_resign_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_high_fd_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t g_high_fd_active = 0;
static drover_high_fd_t *g_high_fds = NULL;
static size_t g_high_fd_count = 0;
static size_t g_high_fd_cap = 0;
static uint16_t g_high_fd_gen = 0;

static drover_proxy_config_t g_proxy;
static char g_config_dir[PATH_MAX];
static char g_config_dir_env[PATH_MAX];
static char g_dylib_path[PATH_MAX];
static char g_packet_path_env[PATH_MAX];
static char g_debug_env[64];
static char g_trace_env[64];
static char g_udp_strict_env[64];
static char g_managed_root_env[PATH_MAX];
static char g_managed_root_raw[PATH_MAX];
static char g_managed_root_real[PATH_MAX];
static char g_user_data_dir_env[PATH_MAX];
static char g_user_data_dir_raw[PATH_MAX];
static char g_user_data_dir_real[PATH_MAX];
static char g_signing_identity[256];
static char g_entitlements_path[PATH_MAX];
static char g_http_proxy_env[4096];
static char g_https_proxy_env[4096];
static char g_HTTP_PROXY_env[4096];
static char g_HTTPS_PROXY_env[4096];
static char g_log_file_env[PATH_MAX];
static _Atomic int g_log_fd = -1;
static bool g_needs_tcp_proxy = false;
static bool g_debug_enabled = false;
static _Thread_local int in_drover_hook = 0;

/* Real XNU libsystem_kernel $NOCANCEL syscall symbols (arm64 + x86_64 MacOSX.sdk). */
extern int drover_sys_close_nocancel(int)
    __asm__("_close$NOCANCEL");
extern ssize_t drover_sys_sendto_nocancel(
    int, const void *, size_t, int, const struct sockaddr *, socklen_t
) __asm__("_sendto$NOCANCEL");
extern ssize_t drover_sys_sendmsg_nocancel(int, const struct msghdr *, int)
    __asm__("_sendmsg$NOCANCEL");
extern ssize_t drover_sys_recvfrom_nocancel(
    int, void *, size_t, int, struct sockaddr *, socklen_t *
) __asm__("_recvfrom$NOCANCEL");
extern ssize_t drover_sys_recvmsg_nocancel(int, struct msghdr *, int)
    __asm__("_recvmsg$NOCANCEL");
extern ssize_t drover_sys_read_nocancel(int, void *, size_t)
    __asm__("_read$NOCANCEL");
extern ssize_t drover_sys_readv_nocancel(int, const struct iovec *, int)
    __asm__("_readv$NOCANCEL");
extern ssize_t drover_sys_write_nocancel(int, const void *, size_t)
    __asm__("_write$NOCANCEL");
extern ssize_t drover_sys_writev_nocancel(int, const struct iovec *, int)
    __asm__("_writev$NOCANCEL");

typedef ssize_t (*drover_send_fn)(int, const void *, size_t, int);
typedef ssize_t (*drover_sendto_fn)(
    int, const void *, size_t, int, const struct sockaddr *, socklen_t
);
typedef ssize_t (*drover_sendmsg_fn)(int, const struct msghdr *, int);
typedef ssize_t (*drover_recv_fn)(int, void *, size_t, int);
typedef ssize_t (*drover_recvfrom_fn)(
    int, void *, size_t, int, struct sockaddr *, socklen_t *
);
typedef ssize_t (*drover_recvmsg_fn)(int, struct msghdr *, int);
typedef ssize_t (*drover_read_fn)(int, void *, size_t);
typedef ssize_t (*drover_readv_fn)(int, const struct iovec *, int);
typedef ssize_t (*drover_write_fn)(int, const void *, size_t);
typedef ssize_t (*drover_writev_fn)(int, const struct iovec *, int);

static void drover_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void drover_log(const char *fmt, ...) {
    if (!g_debug_enabled) {
        return;
    }
    int saved_errno = errno;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t len = (size_t)n;
        if (len >= sizeof(buf)) {
            len = sizeof(buf) - 1u;
        }
        (void)write(STDERR_FILENO, buf, len);
        int lfd = atomic_load_explicit(&g_log_fd, memory_order_relaxed);
        if (lfd >= 0) {
            if (write(lfd, buf, len) < 0 && errno == EBADF) {
                (void)atomic_compare_exchange_strong_explicit(
                    &g_log_fd, &lfd, -1, memory_order_relaxed, memory_order_relaxed
                );
            }
        }
    }
    errno = saved_errno;
}

static bool env_is_truthy(const char *name) {
    const char *val = getenv(name);
    return val != NULL && val[0] != '\0' && strcmp(val, "0") != 0;
}

static bool udp_strict_enabled(void) {
    const char *val = getenv("DROVER_UDP_STRICT");
    if (val != NULL && strcmp(val, "0") == 0) {
        return false;
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* FD State Table Operations (O(1) lock-free for fd < 65536)                 */
/* ------------------------------------------------------------------------- */

/* Lock hierarchy: g_resign_lock -> g_high_fd_lock (fclose under g_resign_lock may clear high fd). */
static void atfork_prepare(void) {
    pthread_mutex_lock(&g_resign_lock);
    pthread_mutex_lock(&g_high_fd_lock);
}

static void atfork_parent(void) {
    pthread_mutex_unlock(&g_high_fd_lock);
    pthread_mutex_unlock(&g_resign_lock);
}

static void atfork_child(void) {
    pthread_mutex_unlock(&g_high_fd_lock);
    pthread_mutex_unlock(&g_resign_lock);
}

static ssize_t high_fd_find_unlocked(int fd) {
    for (size_t i = 0; i < g_high_fd_count; i++) {
        if (g_high_fds[i].fd == fd) {
            return (ssize_t)i;
        }
    }
    return -1;
}

static void high_fd_store_unlocked(int fd, uint32_t state) {
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0) {
        g_high_fds[idx].state = state;
        return;
    }
    if (g_high_fd_count == g_high_fd_cap) {
        size_t new_cap = (g_high_fd_cap == 0) ? 16u : g_high_fd_cap * 2u;
        drover_high_fd_t *grown = (drover_high_fd_t *)realloc(
            g_high_fds, new_cap * sizeof(*grown)
        );
        if (grown == NULL) {
            return;
        }
        g_high_fds = grown;
        g_high_fd_cap = new_cap;
    }
    g_high_fds[g_high_fd_count].fd = fd;
    g_high_fds[g_high_fd_count].state = state;
    g_high_fd_count++;
    atomic_store_explicit(&g_high_fd_active, 1u, memory_order_release);
}

static void fd_state_set_new(int fd, uint32_t kind) {
    if (fd < 0) {
        return;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t cur = atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
        for (;;) {
            uint32_t next = fd_next_gen(cur) | fd_pack_kind(kind);
            if (atomic_compare_exchange_weak_explicit(
                    &g_fd_table[fd], &cur, next,
                    memory_order_acq_rel, memory_order_acquire)) {
                return;
            }
        }
    }
    pthread_mutex_lock(&g_high_fd_lock);
    uint32_t gen = ((uint32_t)(++g_high_fd_gen)) << FD_GEN_SHIFT;
    high_fd_store_unlocked(fd, gen | fd_pack_kind(kind));
    pthread_mutex_unlock(&g_high_fd_lock);
}

static void fd_state_clear(int fd) {
    if (fd < 0) {
        return;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t cur = atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
        for (;;) {
            uint32_t next = fd_next_gen(cur);
            if (atomic_compare_exchange_weak_explicit(
                    &g_fd_table[fd], &cur, next,
                    memory_order_acq_rel, memory_order_acquire)) {
                return;
            }
        }
    }
    if (atomic_load_explicit(&g_high_fd_active, memory_order_acquire) == 0u) {
        return;
    }
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0) {
        g_high_fd_count--;
        if ((size_t)idx < g_high_fd_count) {
            g_high_fds[idx] = g_high_fds[g_high_fd_count];
        }
        if (g_high_fd_count == 0) {
            atomic_store_explicit(&g_high_fd_active, 0u, memory_order_release);
        }
    }
    pthread_mutex_unlock(&g_high_fd_lock);
}

static uint32_t fd_state_load(int fd) {
    if (fd < 0) {
        return FD_KIND_IGNORED;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        return atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
    }
    if (atomic_load_explicit(&g_high_fd_active, memory_order_acquire) == 0u) {
        return FD_KIND_UNKNOWN;
    }
    uint32_t result = FD_KIND_UNKNOWN;
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0) {
        result = g_high_fds[idx].state;
    }
    pthread_mutex_unlock(&g_high_fd_lock);
    return result;
}

static uint32_t fd_state_set_kind_if_unknown(int fd, uint32_t kind) {
    if (fd < 0) {
        return FD_KIND_IGNORED;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t cur = atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
        for (;;) {
            if (fd_unpack_kind(cur) != FD_KIND_UNKNOWN) {
                return fd_unpack_kind(cur);
            }
            uint32_t next = (cur & FD_GEN_MASK) | fd_pack_kind(kind);
            if (atomic_compare_exchange_weak_explicit(
                    &g_fd_table[fd], &cur, next,
                    memory_order_acq_rel, memory_order_acquire)) {
                return kind;
            }
        }
    }
    uint32_t actual = kind;
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0 && fd_unpack_kind(g_high_fds[idx].state) != FD_KIND_UNKNOWN) {
        actual = fd_unpack_kind(g_high_fds[idx].state);
    } else {
        uint32_t gen = ((uint32_t)(++g_high_fd_gen)) << FD_GEN_SHIFT;
        high_fd_store_unlocked(fd, gen | fd_pack_kind(kind));
    }
    pthread_mutex_unlock(&g_high_fd_lock);
    return actual;
}

static bool fd_state_try_claim_tcp_first_send(int fd, uint32_t *claimed_state_out) {
    if (claimed_state_out != NULL) {
        *claimed_state_out = 0u;
    }
    if (fd < 0) {
        return false;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t cur = atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
        for (;;) {
            if (fd_unpack_kind(cur) != FD_KIND_TCP || (cur & FD_TCP_FIRST_SENT) != 0u) {
                return false;
            }
            uint32_t next = cur | FD_TCP_FIRST_SENT;
            if (atomic_compare_exchange_weak_explicit(
                    &g_fd_table[fd], &cur, next,
                    memory_order_acq_rel, memory_order_acquire)) {
                if (claimed_state_out != NULL) {
                    *claimed_state_out = next;
                }
                return true;
            }
        }
    }
    bool claimed = false;
    uint32_t next_state = 0u;
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0 && fd_unpack_kind(g_high_fds[idx].state) == FD_KIND_TCP &&
        (g_high_fds[idx].state & FD_TCP_FIRST_SENT) == 0u) {
        g_high_fds[idx].state |= FD_TCP_FIRST_SENT;
        next_state = g_high_fds[idx].state;
        claimed = true;
    }
    pthread_mutex_unlock(&g_high_fd_lock);
    if (claimed && claimed_state_out != NULL) {
        *claimed_state_out = next_state;
    }
    return claimed;
}

static bool fd_state_try_claim_udp_discovery(int fd) {
    if (fd < 0) {
        return false;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t cur = atomic_load_explicit(&g_fd_table[fd], memory_order_acquire);
        for (;;) {
            if (fd_unpack_kind(cur) != FD_KIND_UDP || (cur & FD_UDP_DISC_DONE) != 0u) {
                return false;
            }
            if (atomic_compare_exchange_weak_explicit(
                    &g_fd_table[fd], &cur, cur | FD_UDP_DISC_DONE,
                    memory_order_acq_rel, memory_order_acquire)) {
                return true;
            }
        }
    }
    bool claimed = false;
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0 && fd_unpack_kind(g_high_fds[idx].state) == FD_KIND_UDP &&
        (g_high_fds[idx].state & FD_UDP_DISC_DONE) == 0u) {
        g_high_fds[idx].state |= FD_UDP_DISC_DONE;
        claimed = true;
    }
    pthread_mutex_unlock(&g_high_fd_lock);
    return claimed;
}

static void fd_state_update_reply_if_expected(
    int fd,
    uint32_t expected_state,
    uint32_t new_reply_state,
    uint32_t new_reply_offset
) {
    if (fd < 0) {
        return;
    }
    if (fd < DROVER_FD_TABLE_SIZE) {
        uint32_t expected = expected_state;
        uint32_t desired = fd_with_reply(expected_state, new_reply_state, new_reply_offset);
        (void)atomic_compare_exchange_strong_explicit(
            &g_fd_table[fd], &expected, desired,
            memory_order_acq_rel, memory_order_acquire
        );
        return;
    }
    pthread_mutex_lock(&g_high_fd_lock);
    ssize_t idx = high_fd_find_unlocked(fd);
    if (idx >= 0 && g_high_fds[idx].state == expected_state) {
        g_high_fds[idx].state = fd_with_reply(
            expected_state, new_reply_state, new_reply_offset
        );
    }
    pthread_mutex_unlock(&g_high_fd_lock);
}

static uint32_t classify_or_probe_fd(
    int fd,
    const struct sockaddr *destination,
    socklen_t destination_length
) {
    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind != FD_KIND_UNKNOWN) {
        return kind;
    }

    int saved_errno = errno;
    uint32_t probed = FD_KIND_IGNORED;

    int sock_type = 0;
    socklen_t opt_len = sizeof(sock_type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &sock_type, &opt_len) == 0 &&
        (sock_type == SOCK_STREAM || sock_type == SOCK_DGRAM)) {
        bool is_inet = false;

        struct sockaddr_storage local_addr;
        socklen_t local_len = sizeof(local_addr);
        memset(&local_addr, 0, sizeof(local_addr));
        int gs_rc = getsockname(fd, (struct sockaddr *)&local_addr, &local_len);
        if (gs_rc == 0 &&
            (local_addr.ss_family == AF_INET || local_addr.ss_family == AF_INET6)) {
            is_inet = true;
        } else if (gs_rc != 0 || local_addr.ss_family == AF_UNSPEC) {
            if (destination != NULL &&
                destination_length >= (socklen_t)(offsetof(struct sockaddr, sa_family) +
                                                  sizeof(sa_family_t)) &&
                (destination->sa_family == AF_INET || destination->sa_family == AF_INET6)) {
                is_inet = true;
            } else {
                struct sockaddr_storage peer_addr;
                socklen_t peer_len = sizeof(peer_addr);
                memset(&peer_addr, 0, sizeof(peer_addr));
                if (getpeername(fd, (struct sockaddr *)&peer_addr, &peer_len) == 0 &&
                    (peer_addr.ss_family == AF_INET || peer_addr.ss_family == AF_INET6)) {
                    is_inet = true;
                }
            }
        }

        if (is_inet) {
            probed = (sock_type == SOCK_STREAM) ? FD_KIND_TCP : FD_KIND_UDP;
        }
    }

    errno = saved_errno;
    return fd_state_set_kind_if_unknown(fd, probed);
}

/* ------------------------------------------------------------------------- */
/* Timing & Synchronous Socket I/O Helpers                                   */
/* ------------------------------------------------------------------------- */

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static bool wait_socket_ready(int fd, short events, int64_t deadline_ms) {
    for (;;) {
        int64_t remaining = deadline_ms - monotonic_ms();
        if (remaining <= 0) {
            errno = ETIMEDOUT;
            return false;
        }
        int timeout_ms = (remaining > (int64_t)INT_MAX) ? INT_MAX : (int)remaining;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = events;
        pfd.revents = 0;

        int rc = poll(&pfd, 1, timeout_ms);
        if (rc > 0) {
            if ((pfd.revents & POLLNVAL) != 0) {
                errno = EBADF;
                return false;
            }
            return true;
        }
        if (rc == 0) {
            errno = ETIMEDOUT;
            return false;
        }
        if (errno == EINTR) {
            continue;
        }
        return false;
    }
}

static bool send_all_sync(
    int fd,
    const uint8_t *data,
    size_t len,
    int64_t deadline_ms
) {
    int prev_nosigpipe = 0;
    socklen_t opt_len = (socklen_t)sizeof(prev_nosigpipe);
    bool toggled_nosigpipe = false;
    if (getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &prev_nosigpipe, &opt_len) == 0 &&
        prev_nosigpipe == 0) {
        int one = 1;
        if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one)) == 0) {
            toggled_nosigpipe = true;
        }
    }

    bool ok = true;
    size_t sent_total = 0;
    while (sent_total < len) {
        ssize_t rc = send(fd, data + sent_total, len - sent_total, MSG_DONTWAIT);
        if (rc > 0) {
            sent_total += (size_t)rc;
            continue;
        }
        if (rc == 0) {
            errno = ECONNABORTED;
            ok = false;
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_socket_ready(fd, POLLOUT, deadline_ms)) {
                ok = false;
                break;
            }
            continue;
        }
        ok = false;
        break;
    }

    if (toggled_nosigpipe) {
        int saved_err = errno;
        int zero = 0;
        (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &zero, (socklen_t)sizeof(zero));
        errno = saved_err;
    }
    return ok;
}

/* Note: when flags contains MSG_PEEK, want_len MUST be 1. */
static bool recv_exact_sync(
    int fd,
    uint8_t *buf,
    size_t want_len,
    int flags,
    int64_t deadline_ms
) {
    size_t got = 0;
    while (got < want_len) {
        if (!wait_socket_ready(fd, POLLIN, deadline_ms)) {
            return false;
        }
        ssize_t rc = recv(fd, buf + got, want_len - got, flags | MSG_DONTWAIT);
        if (rc > 0) {
            got += (size_t)rc;
            continue;
        }
        if (rc == 0) {
            errno = ECONNRESET;
            return false;
        }
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            continue;
        }
        return false;
    }
    return true;
}

static void sleep_50ms(void) {
    struct timespec req;
    req.tv_sec = 0;
    req.tv_nsec = DROVER_UDP_PRELUDE_NS;
    struct timespec rem;
    while (nanosleep(&req, &rem) == -1 && errno == EINTR) {
        req = rem;
    }
}

/* ------------------------------------------------------------------------- */
/* UDP Voice Discovery Prelude                                               */
/* ------------------------------------------------------------------------- */

static bool resolve_packet_path(char *out, size_t out_size) {
    const char *env_pkt = getenv("DROVER_PACKET_PATH");
    if (env_pkt != NULL && env_pkt[0] != '\0') {
        if (ascii_eq_ci_mem(env_pkt, strlen(env_pkt), "NONE")) {
            return false;
        }
        int n = snprintf(out, out_size, "%s", env_pkt);
        return n > 0 && (size_t)n < out_size;
    }

    const char *dir = g_config_dir[0] != '\0' ? g_config_dir : getenv("DROVER_CONFIG_DIR");
    if (dir == NULL || dir[0] == '\0') {
        return false;
    }
    int n = snprintf(out, out_size, "%s/drover-packet.bin", dir);
    return n > 0 && (size_t)n < out_size;
}

static bool send_udp_chunk(
    int fd,
    const uint8_t *data,
    size_t len,
    const struct sockaddr *destination,
    socklen_t destination_length
) {
    int64_t deadline = monotonic_ms() + 50LL;
    for (;;) {
        ssize_t rc;
        if (destination != NULL && destination_length > 0) {
            rc = sendto(fd, data, len, 0, destination, destination_length);
        } else {
            rc = send(fd, data, len, 0);
        }
        if (rc >= 0) {
            return true;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (!wait_socket_ready(fd, POLLOUT, deadline)) {
                return false;
            }
            continue;
        }
        return false;
    }
}

static void send_udp_prelude(
    int fd,
    const struct sockaddr *destination,
    socklen_t destination_length
) {
    int saved_errno = errno;
    size_t sent_packet_bytes = 0;

    char pkt_path[PATH_MAX];
    if (resolve_packet_path(pkt_path, sizeof(pkt_path))) {
        FILE *fp = fopen(pkt_path, "rb");
        if (fp != NULL) {
            struct stat st;
            if (fstat(fileno(fp), &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
                size_t to_read = (st.st_size > (off_t)DROVER_MAX_PACKET_BYTES)
                                     ? DROVER_MAX_PACKET_BYTES
                                     : (size_t)st.st_size;
                uint8_t *pkt_buf = (uint8_t *)malloc(to_read);
                if (pkt_buf != NULL) {
                    size_t nread = fread(pkt_buf, 1u, to_read, fp);
                    if (nread > 0) {
                        if (send_udp_chunk(fd, pkt_buf, nread, destination, destination_length)) {
                            sent_packet_bytes = nread;
                        } else {
                            drover_log(
                                "[drover] udp prelude packet send failed fd=%d len=%zu errno=%d\n",
                                fd, nread, errno
                            );
                        }
                    }
                    free(pkt_buf);
                }
            }
            fclose(fp);
        }
    }

    const uint8_t zero = 0x00u;
    const uint8_t one = 0x01u;
    (void)send_udp_chunk(fd, &zero, 1u, destination, destination_length);
    (void)send_udp_chunk(fd, &one, 1u, destination, destination_length);

    drover_log("[drover] udp prelude fd=%d packet=%zuB\n", fd, sent_packet_bytes);
    sleep_50ms();
    errno = saved_errno;
}

static void maybe_run_udp_prelude(
    int fd,
    const uint8_t *prefix,
    size_t prefix_len,
    size_t total_len,
    const struct sockaddr *destination,
    socklen_t destination_length
) {
    if (!drover_is_udp_discovery_header(prefix, prefix_len, total_len, udp_strict_enabled())) {
        return;
    }
    if (!fd_state_try_claim_udp_discovery(fd)) {
        return;
    }
    send_udp_prelude(fd, destination, destination_length);
}

/* ------------------------------------------------------------------------- */
/* TCP Proxy First-Send Interception (HTTP Basic Auth + SOCKS5)              */
/* ------------------------------------------------------------------------- */

typedef enum {
    DROVER_SEND_PASSTHROUGH = 0,
    DROVER_SEND_HANDLED     = 1,
    DROVER_SEND_ERROR       = 2
} drover_send_result_t;

static bool needs_tcp_proxy_interception(void) {
    return g_needs_tcp_proxy;
}

static drover_send_result_t handle_socks5_connect(
    int fd,
    const uint8_t *request,
    size_t request_len,
    uint32_t claimed_state
) {
    char target_host[256];
    uint16_t target_port = 0;
    bool is_ipv6_bracketed = false;
    if (!drover_parse_connect_target(
            request, request_len,
            target_host, sizeof(target_host),
            &target_port, &is_ipv6_bracketed)) {
        return DROVER_SEND_PASSTHROUGH;
    }

    uint8_t connect_pkt[4u + 1u + 255u + 2u];
    size_t connect_len = drover_build_socks5_connect_packet(
        target_host, target_port, is_ipv6_bracketed,
        connect_pkt, sizeof(connect_pkt)
    );
    if (connect_len == 0) {
        return DROVER_SEND_PASSTHROUGH;
    }

    int64_t deadline = monotonic_ms() + DROVER_SYNC_TIMEOUT_MS;

    size_t login_len = g_proxy.has_auth ? strlen(g_proxy.login) : 0u;
    size_t pass_len = g_proxy.has_auth ? strlen(g_proxy.password) : 0u;
    bool offer_userpass = g_proxy.has_auth &&
                          login_len >= 1u && login_len <= 255u &&
                          pass_len >= 1u && pass_len <= 255u;

    uint8_t greeting[4];
    size_t greeting_len;
    if (offer_userpass) {
        greeting[0] = 0x05u;
        greeting[1] = 0x02u;
        greeting[2] = 0x00u;
        greeting[3] = 0x02u;
        greeting_len = 4u;
    } else {
        greeting[0] = 0x05u;
        greeting[1] = 0x01u;
        greeting[2] = 0x00u;
        greeting_len = 3u;
    }

    uint8_t method_reply[2];
    if (!send_all_sync(fd, greeting, greeting_len, deadline) ||
        !recv_exact_sync(fd, method_reply, sizeof(method_reply), 0, deadline)) {
        drover_log("[drover] socks5 error fd=%d stage=greeting errno=%d\n", fd, errno);
        return DROVER_SEND_ERROR;
    }

    if (method_reply[0] != 0x05u) {
        errno = ECONNREFUSED;
        drover_log("[drover] socks5 error fd=%d stage=version\n", fd);
        return DROVER_SEND_ERROR;
    }

    bool used_auth = false;
    if (method_reply[1] == 0x00u) {
        /* No authentication required. */
    } else if (method_reply[1] == 0x02u && offer_userpass) {
        /* RFC 1929 username/password subnegotiation. */
        uint8_t auth_req[3u + 255u + 255u];
        size_t auth_len = 0;
        auth_req[auth_len++] = 0x01u;
        auth_req[auth_len++] = (uint8_t)login_len;
        memcpy(auth_req + auth_len, g_proxy.login, login_len);
        auth_len += login_len;
        auth_req[auth_len++] = (uint8_t)pass_len;
        memcpy(auth_req + auth_len, g_proxy.password, pass_len);
        auth_len += pass_len;

        bool sent_auth = send_all_sync(fd, auth_req, auth_len, deadline);
        secure_zero(auth_req, auth_len);
        if (!sent_auth) {
            drover_log("[drover] socks5 error fd=%d stage=auth-send errno=%d\n", fd, errno);
            return DROVER_SEND_ERROR;
        }

        uint8_t auth_reply[2];
        if (!recv_exact_sync(fd, auth_reply, sizeof(auth_reply), 0, deadline)) {
            drover_log("[drover] socks5 error fd=%d stage=auth-recv errno=%d\n", fd, errno);
            return DROVER_SEND_ERROR;
        }
        if (auth_reply[0] != 0x01u || auth_reply[1] != 0x00u) {
            errno = ECONNREFUSED;
            drover_log("[drover] socks5 error fd=%d stage=auth-rejected\n", fd);
            return DROVER_SEND_ERROR;
        }
        used_auth = true;
    } else {
        errno = ECONNREFUSED;
        drover_log("[drover] socks5 error fd=%d stage=method\n", fd);
        return DROVER_SEND_ERROR;
    }

    if (!send_all_sync(fd, connect_pkt, connect_len, deadline)) {
        drover_log("[drover] socks5 error fd=%d stage=connect-send errno=%d\n", fd, errno);
        return DROVER_SEND_ERROR;
    }

    fd_state_update_reply_if_expected(fd, claimed_state, FD_REPLY_PENDING, 0u);
    drover_log(
        "[drover] socks5 connect fd=%d target=%s:%u auth=%d\n",
        fd, target_host, (unsigned)target_port, used_auth ? 1 : 0
    );
    return DROVER_SEND_HANDLED;
}

static drover_send_result_t handle_http_basic_auth(
    int fd,
    const uint8_t *request,
    size_t request_len
) {
    size_t modified_len = 0;
    uint8_t *modified = drover_build_http_auth_request(
        &g_proxy, request, request_len, &modified_len
    );
    if (modified == NULL) {
        return DROVER_SEND_PASSTHROUGH;
    }

    int64_t deadline = monotonic_ms() + DROVER_SYNC_TIMEOUT_MS;
    bool ok = send_all_sync(fd, modified, modified_len, deadline);
    int send_err = errno;
    secure_zero(modified, modified_len);
    free(modified);

    if (!ok) {
        errno = (send_err == EAGAIN || send_err == EWOULDBLOCK) ? ECONNABORTED : send_err;
        return DROVER_SEND_ERROR;
    }

    drover_log("[drover] http connect auth injected fd=%d\n", fd);
    return DROVER_SEND_HANDLED;
}

static drover_send_result_t handle_first_tcp_send(
    int fd,
    const uint8_t *request,
    size_t request_len,
    uint32_t claimed_state
) {
    if (request == NULL || request_len < 12u || request_len > DROVER_MAX_CONNECT_GATHER ||
        memcmp(request, "CONNECT ", 8u) != 0) {
        return DROVER_SEND_PASSTHROUGH;
    }
    if (g_proxy.mode == DROVER_PROXY_SOCKS5) {
        return handle_socks5_connect(fd, request, request_len, claimed_state);
    }
    if (g_proxy.mode == DROVER_PROXY_HTTP && g_proxy.has_auth) {
        return handle_http_basic_auth(fd, request, request_len);
    }
    return DROVER_SEND_PASSTHROUGH;
}

/* ------------------------------------------------------------------------- */
/* SOCKS5 Reply Reading & Synthetic HTTP Reply Delivery                      */
/* ------------------------------------------------------------------------- */

static bool read_socks5_reply(int fd, uint32_t *reply_state_out) {
    uint8_t work[264];
    size_t have_len = 0;
    int64_t deadline = monotonic_ms() + DROVER_SYNC_TIMEOUT_MS;

    if (!recv_exact_sync(fd, work, 4u, 0, deadline)) {
        return false;
    }
    have_len = 4u;

    if (work[0] != 0x05u) {
        errno = ECONNRESET;
        return false;
    }

    size_t reply_len = 0;
    switch (work[3]) {
        case 0x01u: /* IPv4: 4 + 4 + 2 */
            reply_len = 10u;
            break;
        case 0x04u: /* IPv6: 4 + 16 + 2 */
            reply_len = 22u;
            break;
        case 0x03u: /* Domain: 4 + 1 + len + 2 */
            if (!recv_exact_sync(fd, work + have_len, 1u, 0, deadline)) {
                return false;
            }
            have_len = 5u;
            reply_len = 7u + (size_t)work[4];
            break;
        default:
            errno = ECONNRESET;
            return false;
    }

    /* Consume everything except the final byte; keep final byte peeked so the
     * socket remains readable until the entire synthetic HTTP reply is drained. */
    if (reply_len - 1u > have_len) {
        if (!recv_exact_sync(
                fd, work + have_len, (reply_len - 1u) - have_len, 0, deadline)) {
            return false;
        }
        have_len = reply_len - 1u;
    }
    if (!recv_exact_sync(fd, work + have_len, 1u, MSG_PEEK, deadline)) {
        return false;
    }

    if (work[1] == 0x00u && work[2] == 0x00u) {
        *reply_state_out = FD_REPLY_200;
        drover_log("[drover] socks5 reply fd=%d status=200\n", fd);
    } else {
        *reply_state_out = FD_REPLY_502;
        drover_log(
            "[drover] socks5 reply fd=%d status=502 rep=0x%02x\n",
            fd, (unsigned)work[1]
        );
    }
    return true;
}

static void get_synthetic_reply(uint32_t reply_state, const char **str_out, size_t *len_out) {
    if (reply_state == FD_REPLY_200) {
        *str_out = kHttp200Reply;
        *len_out = sizeof(kHttp200Reply) - 1u;
    } else {
        *str_out = kHttp502Reply;
        *len_out = sizeof(kHttp502Reply) - 1u;
    }
}

static bool try_recv_proxy_reply_iov(
    int fd,
    const struct iovec *iov,
    int iovlen,
    int flags,
    ssize_t *res_out
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || iov == NULL || iovlen <= 0) {
        return false;
    }

    size_t total_cap = 0;
    for (int i = 0; i < iovlen; i++) {
        if (iov[i].iov_len > 0) {
            if (iov[i].iov_base == NULL) {
                return false;
            }
            if (iov[i].iov_len > SIZE_MAX - total_cap) {
                total_cap = SIZE_MAX;
                break;
            }
            total_cap += iov[i].iov_len;
        }
    }
    if (total_cap == 0) {
        return false;
    }

    uint32_t orig_state = fd_state_load(fd);
    uint32_t orig_reply_state = fd_unpack_reply_state(orig_state);
    if (fd_unpack_kind(orig_state) != FD_KIND_TCP || orig_reply_state == FD_REPLY_NONE) {
        return false;
    }

    /* Peek 1 byte on every call to preserve blocking/non-blocking/EOF semantics. */
    uint8_t peek_byte = 0;
    int peek_flags = MSG_PEEK | (flags & MSG_DONTWAIT);
    ssize_t peek_rc = recv(fd, &peek_byte, 1u, peek_flags);
    if (peek_rc <= 0) {
        *res_out = peek_rc;
        return true;
    }

    uint32_t cur_reply_state = orig_reply_state;
    uint32_t cur_offset = fd_unpack_reply_offset(orig_state);
    bool ok = true;

    if (cur_reply_state == FD_REPLY_PENDING) {
        if (peek_byte != 0x05u) {
            fd_state_update_reply_if_expected(fd, orig_state, FD_REPLY_NONE, 0u);
            return false;
        }
        cur_offset = 0u;
        ok = read_socks5_reply(fd, &cur_reply_state);
    }

    ssize_t delivered = 0;
    if (ok) {
        const char *reply_str = NULL;
        size_t reply_total = 0;
        get_synthetic_reply(cur_reply_state, &reply_str, &reply_total);

        size_t remaining = (cur_offset < reply_total) ? (reply_total - cur_offset) : 0u;
        size_t to_copy = (remaining < total_cap) ? remaining : total_cap;
        size_t copied = 0;

        for (int i = 0; i < iovlen && copied < to_copy; i++) {
            if (iov[i].iov_base == NULL || iov[i].iov_len == 0) {
                continue;
            }
            size_t chunk = to_copy - copied;
            if (chunk > iov[i].iov_len) {
                chunk = iov[i].iov_len;
            }
            memcpy(iov[i].iov_base, reply_str + cur_offset + copied, chunk);
            copied += chunk;
        }
        delivered = (ssize_t)copied;

        if ((flags & MSG_PEEK) == 0) {
            size_t new_offset = (size_t)cur_offset + copied;
            if (new_offset >= reply_total) {
                /* Consume the final pinned SOCKS5 byte without blocking under races. */
                uint8_t discard = 0;
                ssize_t rc;
                do {
                    rc = recv(fd, &discard, 1u, MSG_DONTWAIT);
                } while (rc < 0 && errno == EINTR);
                if (rc == 1) {
                    cur_reply_state = FD_REPLY_NONE;
                    cur_offset = 0u;
                } else {
                    if (rc == 0) {
                        errno = ECONNRESET;
                    }
                    ok = false;
                }
            } else {
                cur_offset = (uint32_t)new_offset;
            }
        }
    }

    if (ok) {
        fd_state_update_reply_if_expected(fd, orig_state, cur_reply_state, cur_offset);
        *res_out = delivered;
    } else {
        int saved_errno = errno;
        fd_state_update_reply_if_expected(fd, orig_state, FD_REPLY_NONE, 0u);
        errno = saved_errno;
        *res_out = -1;
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* Scattered iovec Helpers for sendmsg & writev                              */
/* ------------------------------------------------------------------------- */

static size_t copy_iov_prefix(
    const struct iovec *iov,
    int iovlen,
    uint8_t *prefix_out,
    size_t max_prefix,
    size_t *total_len_out,
    bool *valid_out
) {
    size_t total = 0;
    size_t copied = 0;
    bool valid = true;

    for (int i = 0; i < iovlen; i++) {
        size_t seg_len = iov[i].iov_len;
        if (seg_len > 0 && iov[i].iov_base == NULL) {
            valid = false;
            break;
        }
        if (seg_len > SIZE_MAX - total) {
            valid = false;
            break;
        }
        total += seg_len;
        if (copied < max_prefix && seg_len > 0) {
            size_t chunk = max_prefix - copied;
            if (chunk > seg_len) {
                chunk = seg_len;
            }
            memcpy(prefix_out + copied, iov[i].iov_base, chunk);
            copied += chunk;
        }
    }

    if (total_len_out != NULL) {
        *total_len_out = valid ? total : 0u;
    }
    if (valid_out != NULL) {
        *valid_out = valid;
    }
    return valid ? copied : 0u;
}

static uint8_t *gather_iov_all(const struct iovec *iov, int iovlen, size_t total_len) {
    uint8_t *buf = (uint8_t *)malloc(total_len);
    if (buf == NULL) {
        return NULL;
    }
    size_t offset = 0;
    for (int i = 0; i < iovlen && offset < total_len; i++) {
        size_t seg_len = iov[i].iov_len;
        if (seg_len == 0) {
            continue;
        }
        if (iov[i].iov_base == NULL || seg_len > total_len - offset) {
            free(buf);
            return NULL;
        }
        memcpy(buf + offset, iov[i].iov_base, seg_len);
        offset += seg_len;
    }
    if (offset != total_len) {
        free(buf);
        return NULL;
    }
    return buf;
}

/* ------------------------------------------------------------------------- */
/* Core Hook Dispatchers                                                     */
/* ------------------------------------------------------------------------- */

static int drover_socket(int domain, int type, int protocol) {
    if (in_drover_hook > 0) {
        return socket(domain, type, protocol);
    }
    int fd = socket(domain, type, protocol);
    if (fd >= 0) {
        uint32_t kind = FD_KIND_IGNORED;
        if (domain == AF_INET || domain == AF_INET6) {
            if (type == SOCK_STREAM && (protocol == 0 || protocol == IPPROTO_TCP)) {
                kind = FD_KIND_TCP;
            } else if (type == SOCK_DGRAM && (protocol == 0 || protocol == IPPROTO_UDP)) {
                kind = FD_KIND_UDP;
            }
        }
        fd_state_set_new(fd, kind);
    }
    return fd;
}

static int drover_close(int fd) {
    if (fd >= 0) {
        int lfd = atomic_load_explicit(&g_log_fd, memory_order_relaxed);
        if (lfd >= 0 && fd == lfd) {
            (void)atomic_compare_exchange_strong_explicit(
                &g_log_fd, &lfd, -1, memory_order_relaxed, memory_order_relaxed
            );
        }
        fd_state_clear(fd);
    }
    return close(fd);
}

static int drover_close_nocancel(int fd) {
    if (fd >= 0) {
        int lfd = atomic_load_explicit(&g_log_fd, memory_order_relaxed);
        if (lfd >= 0 && fd == lfd) {
            (void)atomic_compare_exchange_strong_explicit(
                &g_log_fd, &lfd, -1, memory_order_relaxed, memory_order_relaxed
            );
        }
        fd_state_clear(fd);
    }
    return drover_sys_close_nocancel(fd);
}

static ssize_t handle_send_impl(
    drover_send_fn real_fn,
    int fd,
    const void *buffer,
    size_t length,
    int flags
) {
    if (in_drover_hook > 0 || buffer == NULL || length == 0 ||
        (length != 74u && !g_needs_tcp_proxy)) {
        return real_fn(fd, buffer, length, flags);
    }

    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind == FD_KIND_IGNORED) {
        return real_fn(fd, buffer, length, flags);
    }
    if (kind == FD_KIND_TCP && (!g_needs_tcp_proxy || (state & FD_TCP_FIRST_SENT) != 0u)) {
        return real_fn(fd, buffer, length, flags);
    }
    if (kind == FD_KIND_UDP && (length != 74u || (state & FD_UDP_DISC_DONE) != 0u)) {
        return real_fn(fd, buffer, length, flags);
    }

    in_drover_hook++;
    if (kind == FD_KIND_UNKNOWN) {
        kind = classify_or_probe_fd(fd, NULL, 0);
    }
    if (kind == FD_KIND_TCP) {
        uint32_t claimed_state = 0u;
        if (needs_tcp_proxy_interception() &&
            fd_state_try_claim_tcp_first_send(fd, &claimed_state)) {
            drover_send_result_t res = handle_first_tcp_send(
                fd, (const uint8_t *)buffer, length, claimed_state
            );
            if (res == DROVER_SEND_HANDLED) {
                in_drover_hook--;
                return (ssize_t)length;
            }
            if (res == DROVER_SEND_ERROR) {
                in_drover_hook--;
                return -1;
            }
        }
    } else if (kind == FD_KIND_UDP && length == 74u) {
        maybe_run_udp_prelude(
            fd, (const uint8_t *)buffer, length, length, NULL, 0
        );
    }

    ssize_t rc = real_fn(fd, buffer, length, flags);
    in_drover_hook--;
    return rc;
}

static ssize_t handle_sendto_impl(
    drover_sendto_fn real_fn,
    int fd,
    const void *buffer,
    size_t length,
    int flags,
    const struct sockaddr *destination,
    socklen_t destination_length
) {
    if (in_drover_hook > 0 || buffer == NULL || length == 0 ||
        (length != 74u && !g_needs_tcp_proxy)) {
        return real_fn(fd, buffer, length, flags, destination, destination_length);
    }

    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind == FD_KIND_IGNORED) {
        return real_fn(fd, buffer, length, flags, destination, destination_length);
    }
    if (kind == FD_KIND_TCP && (!g_needs_tcp_proxy || (state & FD_TCP_FIRST_SENT) != 0u)) {
        return real_fn(fd, buffer, length, flags, destination, destination_length);
    }
    if (kind == FD_KIND_UDP && (length != 74u || (state & FD_UDP_DISC_DONE) != 0u)) {
        return real_fn(fd, buffer, length, flags, destination, destination_length);
    }

    in_drover_hook++;
    if (kind == FD_KIND_UNKNOWN) {
        kind = classify_or_probe_fd(fd, destination, destination_length);
    }
    if (kind == FD_KIND_TCP) {
        uint32_t claimed_state = 0u;
        if (needs_tcp_proxy_interception() &&
            fd_state_try_claim_tcp_first_send(fd, &claimed_state)) {
            drover_send_result_t res = handle_first_tcp_send(
                fd, (const uint8_t *)buffer, length, claimed_state
            );
            if (res == DROVER_SEND_HANDLED) {
                in_drover_hook--;
                return (ssize_t)length;
            }
            if (res == DROVER_SEND_ERROR) {
                in_drover_hook--;
                return -1;
            }
        }
    } else if (kind == FD_KIND_UDP && length == 74u) {
        maybe_run_udp_prelude(
            fd, (const uint8_t *)buffer, length, length, destination, destination_length
        );
    }

    ssize_t rc = real_fn(fd, buffer, length, flags, destination, destination_length);
    in_drover_hook--;
    return rc;
}

static ssize_t handle_sendmsg_impl(
    drover_sendmsg_fn real_fn,
    int fd,
    const struct msghdr *message,
    int flags
) {
    if (in_drover_hook > 0 || message == NULL ||
        message->msg_iov == NULL || message->msg_iovlen <= 0) {
        return real_fn(fd, message, flags);
    }

    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind == FD_KIND_IGNORED) {
        return real_fn(fd, message, flags);
    }
    if (kind == FD_KIND_TCP && (!g_needs_tcp_proxy || (state & FD_TCP_FIRST_SENT) != 0u)) {
        return real_fn(fd, message, flags);
    }
    if (kind == FD_KIND_UDP && (state & FD_UDP_DISC_DONE) != 0u) {
        return real_fn(fd, message, flags);
    }
    if (!g_needs_tcp_proxy && message->msg_iovlen == 1 &&
        message->msg_iov[0].iov_len != 74u) {
        return real_fn(fd, message, flags);
    }

    const struct sockaddr *destination = NULL;
    socklen_t destination_length = 0;
    if (message->msg_name != NULL && message->msg_namelen > 0) {
        destination = (const struct sockaddr *)message->msg_name;
        destination_length = message->msg_namelen;
    }

    in_drover_hook++;
    if (kind == FD_KIND_UNKNOWN) {
        kind = classify_or_probe_fd(fd, destination, destination_length);
    }
    if (kind == FD_KIND_TCP) {
        if (needs_tcp_proxy_interception() && message->msg_controllen == 0) {
            uint8_t prefix[8];
            size_t total_len = 0;
            bool iov_valid = false;
            size_t prefix_len = copy_iov_prefix(
                message->msg_iov, message->msg_iovlen,
                prefix, sizeof(prefix), &total_len, &iov_valid
            );
            uint32_t claimed_state = 0u;
            if (iov_valid && total_len > 0 &&
                fd_state_try_claim_tcp_first_send(fd, &claimed_state) &&
                total_len >= 12u && total_len <= DROVER_MAX_CONNECT_GATHER &&
                prefix_len == 8u && memcmp(prefix, "CONNECT ", 8u) == 0) {
                uint8_t *combined = gather_iov_all(
                    message->msg_iov, message->msg_iovlen, total_len
                );
                if (combined != NULL) {
                    drover_send_result_t res = handle_first_tcp_send(
                        fd, combined, total_len, claimed_state
                    );
                    int saved_err = errno;
                    free(combined);
                    errno = saved_err;
                    if (res == DROVER_SEND_HANDLED) {
                        in_drover_hook--;
                        return (ssize_t)total_len;
                    }
                    if (res == DROVER_SEND_ERROR) {
                        in_drover_hook--;
                        return -1;
                    }
                }
            }
        }
    } else if (kind == FD_KIND_UDP) {
        uint8_t prefix[4];
        size_t total_len = 0;
        bool iov_valid = false;
        size_t prefix_len = copy_iov_prefix(
            message->msg_iov, message->msg_iovlen,
            prefix, sizeof(prefix), &total_len, &iov_valid
        );
        if (iov_valid && total_len == 74u) {
            maybe_run_udp_prelude(
                fd, prefix, prefix_len, total_len, destination, destination_length
            );
        }
    }

    ssize_t rc = real_fn(fd, message, flags);
    in_drover_hook--;
    return rc;
}

static ssize_t handle_write_impl(
    drover_write_fn real_fn,
    int fd,
    const void *buffer,
    size_t length
) {
    if (in_drover_hook > 0 || fd <= 2 || buffer == NULL || length == 0 ||
        (length != 74u && !g_needs_tcp_proxy)) {
        return real_fn(fd, buffer, length);
    }

    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind == FD_KIND_IGNORED) {
        return real_fn(fd, buffer, length);
    }

    if (kind == FD_KIND_TCP) {
        if (!needs_tcp_proxy_interception() || (state & FD_TCP_FIRST_SENT) != 0u) {
            return real_fn(fd, buffer, length);
        }
        in_drover_hook++;
        uint32_t claimed_state = 0u;
        if (fd_state_try_claim_tcp_first_send(fd, &claimed_state)) {
            drover_send_result_t res = handle_first_tcp_send(
                fd, (const uint8_t *)buffer, length, claimed_state
            );
            if (res == DROVER_SEND_HANDLED) {
                in_drover_hook--;
                return (ssize_t)length;
            }
            if (res == DROVER_SEND_ERROR) {
                in_drover_hook--;
                return -1;
            }
        }
        ssize_t rc = real_fn(fd, buffer, length);
        in_drover_hook--;
        return rc;
    }

    if (kind == FD_KIND_UDP) {
        if (length != 74u || (state & FD_UDP_DISC_DONE) != 0u) {
            return real_fn(fd, buffer, length);
        }
        in_drover_hook++;
        maybe_run_udp_prelude(
            fd, (const uint8_t *)buffer, length, length, NULL, 0
        );
        ssize_t rc = real_fn(fd, buffer, length);
        in_drover_hook--;
        return rc;
    }

    /* FD_KIND_UNKNOWN (regular files/pipes/untracked fds): only probe if payload matches. */
    bool maybe_tcp = needs_tcp_proxy_interception() &&
                     length >= 12u && memcmp(buffer, "CONNECT ", 8u) == 0;
    bool maybe_udp = (length == 74u) &&
                     drover_is_udp_discovery_header(
                         (const uint8_t *)buffer, length, length, udp_strict_enabled()
                     );
    if (!maybe_tcp && !maybe_udp) {
        return real_fn(fd, buffer, length);
    }

    in_drover_hook++;
    kind = classify_or_probe_fd(fd, NULL, 0);
    uint32_t claimed_state = 0u;
    if (kind == FD_KIND_TCP && maybe_tcp &&
        fd_state_try_claim_tcp_first_send(fd, &claimed_state)) {
        drover_send_result_t res = handle_first_tcp_send(
            fd, (const uint8_t *)buffer, length, claimed_state
        );
        if (res == DROVER_SEND_HANDLED) {
            in_drover_hook--;
            return (ssize_t)length;
        }
        if (res == DROVER_SEND_ERROR) {
            in_drover_hook--;
            return -1;
        }
    } else if (kind == FD_KIND_UDP && maybe_udp) {
        maybe_run_udp_prelude(
            fd, (const uint8_t *)buffer, length, length, NULL, 0
        );
    }

    ssize_t rc = real_fn(fd, buffer, length);
    in_drover_hook--;
    return rc;
}

static ssize_t handle_writev_impl(
    drover_writev_fn real_fn,
    int fd,
    const struct iovec *iov,
    int iovlen
) {
    if (in_drover_hook > 0 || fd <= 2 || iov == NULL || iovlen <= 0 ||
        (!g_needs_tcp_proxy && iovlen == 1 && iov[0].iov_len != 74u)) {
        return real_fn(fd, iov, iovlen);
    }

    uint32_t state = fd_state_load(fd);
    uint32_t kind = fd_unpack_kind(state);
    if (kind == FD_KIND_IGNORED) {
        return real_fn(fd, iov, iovlen);
    }

    if (kind == FD_KIND_TCP) {
        if (!needs_tcp_proxy_interception() || (state & FD_TCP_FIRST_SENT) != 0u) {
            return real_fn(fd, iov, iovlen);
        }
        uint8_t prefix[8];
        size_t total_len = 0;
        bool iov_valid = false;
        size_t prefix_len = copy_iov_prefix(
            iov, iovlen, prefix, sizeof(prefix), &total_len, &iov_valid
        );
        if (!iov_valid || total_len == 0) {
            return real_fn(fd, iov, iovlen);
        }

        in_drover_hook++;
        uint32_t claimed_state = 0u;
        if (fd_state_try_claim_tcp_first_send(fd, &claimed_state) &&
            total_len >= 12u && total_len <= DROVER_MAX_CONNECT_GATHER &&
            prefix_len == 8u && memcmp(prefix, "CONNECT ", 8u) == 0) {
            uint8_t *combined = gather_iov_all(iov, iovlen, total_len);
            if (combined != NULL) {
                drover_send_result_t res = handle_first_tcp_send(
                    fd, combined, total_len, claimed_state
                );
                int saved_err = errno;
                free(combined);
                errno = saved_err;
                if (res == DROVER_SEND_HANDLED) {
                    in_drover_hook--;
                    return (ssize_t)total_len;
                }
                if (res == DROVER_SEND_ERROR) {
                    in_drover_hook--;
                    return -1;
                }
            }
        }
        ssize_t rc = real_fn(fd, iov, iovlen);
        in_drover_hook--;
        return rc;
    }

    if (kind == FD_KIND_UDP) {
        if ((state & FD_UDP_DISC_DONE) != 0u) {
            return real_fn(fd, iov, iovlen);
        }
        uint8_t prefix[4];
        size_t total_len = 0;
        bool iov_valid = false;
        size_t prefix_len = copy_iov_prefix(
            iov, iovlen, prefix, sizeof(prefix), &total_len, &iov_valid
        );
        if (!iov_valid || total_len != 74u) {
            return real_fn(fd, iov, iovlen);
        }
        in_drover_hook++;
        maybe_run_udp_prelude(fd, prefix, prefix_len, total_len, NULL, 0);
        ssize_t rc = real_fn(fd, iov, iovlen);
        in_drover_hook--;
        return rc;
    }

    /* FD_KIND_UNKNOWN (regular files/pipes/untracked fds): only probe if payload matches. */
    uint8_t prefix[8];
    size_t total_len = 0;
    bool iov_valid = false;
    size_t prefix_len = copy_iov_prefix(
        iov, iovlen, prefix, sizeof(prefix), &total_len, &iov_valid
    );
    if (!iov_valid || total_len == 0) {
        return real_fn(fd, iov, iovlen);
    }

    bool maybe_tcp = needs_tcp_proxy_interception() &&
                     total_len >= 12u && total_len <= DROVER_MAX_CONNECT_GATHER &&
                     prefix_len == 8u && memcmp(prefix, "CONNECT ", 8u) == 0;
    bool maybe_udp = (total_len == 74u) &&
                     drover_is_udp_discovery_header(
                         prefix, prefix_len, total_len, udp_strict_enabled()
                     );
    if (!maybe_tcp && !maybe_udp) {
        return real_fn(fd, iov, iovlen);
    }

    in_drover_hook++;
    kind = classify_or_probe_fd(fd, NULL, 0);
    uint32_t claimed_state = 0u;
    if (kind == FD_KIND_TCP && maybe_tcp &&
        fd_state_try_claim_tcp_first_send(fd, &claimed_state)) {
        uint8_t *combined = gather_iov_all(iov, iovlen, total_len);
        if (combined != NULL) {
            drover_send_result_t res = handle_first_tcp_send(
                fd, combined, total_len, claimed_state
            );
            int saved_err = errno;
            free(combined);
            errno = saved_err;
            if (res == DROVER_SEND_HANDLED) {
                in_drover_hook--;
                return (ssize_t)total_len;
            }
            if (res == DROVER_SEND_ERROR) {
                in_drover_hook--;
                return -1;
            }
        }
    } else if (kind == FD_KIND_UDP && maybe_udp) {
        maybe_run_udp_prelude(fd, prefix, prefix_len, total_len, NULL, 0);
    }

    ssize_t rc = real_fn(fd, iov, iovlen);
    in_drover_hook--;
    return rc;
}

static ssize_t handle_recv_impl(
    drover_recv_fn real_fn,
    int fd,
    void *buffer,
    size_t length,
    int flags
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || in_drover_hook > 0 ||
        fd < 0 || buffer == NULL || length == 0) {
        return real_fn(fd, buffer, length, flags);
    }

    uint32_t state = fd_state_load(fd);
    if (fd_unpack_kind(state) != FD_KIND_TCP ||
        fd_unpack_reply_state(state) == FD_REPLY_NONE) {
        return real_fn(fd, buffer, length, flags);
    }

    in_drover_hook++;
    struct iovec single_iov;
    single_iov.iov_base = buffer;
    single_iov.iov_len = length;

    ssize_t res = 0;
    if (try_recv_proxy_reply_iov(fd, &single_iov, 1, flags, &res)) {
        in_drover_hook--;
        return res;
    }

    res = real_fn(fd, buffer, length, flags);
    in_drover_hook--;
    return res;
}

static ssize_t handle_recvfrom_impl(
    drover_recvfrom_fn real_fn,
    int fd,
    void *buffer,
    size_t length,
    int flags,
    struct sockaddr *src_addr,
    socklen_t *addrlen
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || in_drover_hook > 0 ||
        fd < 0 || buffer == NULL || length == 0) {
        return real_fn(fd, buffer, length, flags, src_addr, addrlen);
    }

    uint32_t state = fd_state_load(fd);
    if (fd_unpack_kind(state) != FD_KIND_TCP ||
        fd_unpack_reply_state(state) == FD_REPLY_NONE) {
        return real_fn(fd, buffer, length, flags, src_addr, addrlen);
    }

    in_drover_hook++;
    struct iovec single_iov;
    single_iov.iov_base = buffer;
    single_iov.iov_len = length;

    ssize_t res = 0;
    if (try_recv_proxy_reply_iov(fd, &single_iov, 1, flags, &res)) {
        if (res >= 0 && src_addr != NULL && addrlen != NULL) {
            *addrlen = 0;
        }
        in_drover_hook--;
        return res;
    }

    res = real_fn(fd, buffer, length, flags, src_addr, addrlen);
    in_drover_hook--;
    return res;
}

static ssize_t handle_recvmsg_impl(
    drover_recvmsg_fn real_fn,
    int fd,
    struct msghdr *message,
    int flags
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || in_drover_hook > 0 ||
        fd < 0 || message == NULL ||
        message->msg_iov == NULL || message->msg_iovlen <= 0) {
        return real_fn(fd, message, flags);
    }

    uint32_t state = fd_state_load(fd);
    if (fd_unpack_kind(state) != FD_KIND_TCP ||
        fd_unpack_reply_state(state) == FD_REPLY_NONE) {
        return real_fn(fd, message, flags);
    }

    in_drover_hook++;
    ssize_t res = 0;
    if (try_recv_proxy_reply_iov(
            fd, message->msg_iov, message->msg_iovlen, flags, &res)) {
        if (res >= 0) {
            message->msg_flags = 0;
            message->msg_controllen = 0;
            message->msg_namelen = 0;
        }
        in_drover_hook--;
        return res;
    }

    res = real_fn(fd, message, flags);
    in_drover_hook--;
    return res;
}

static ssize_t handle_read_impl(
    drover_read_fn real_fn,
    int fd,
    void *buffer,
    size_t length
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || in_drover_hook > 0 ||
        fd < 0 || buffer == NULL || length == 0) {
        return real_fn(fd, buffer, length);
    }

    uint32_t state = fd_state_load(fd);
    if (fd_unpack_kind(state) != FD_KIND_TCP ||
        fd_unpack_reply_state(state) == FD_REPLY_NONE) {
        return real_fn(fd, buffer, length);
    }

    in_drover_hook++;
    struct iovec single_iov;
    single_iov.iov_base = buffer;
    single_iov.iov_len = length;

    ssize_t res = 0;
    if (try_recv_proxy_reply_iov(fd, &single_iov, 1, 0, &res)) {
        in_drover_hook--;
        return res;
    }

    res = real_fn(fd, buffer, length);
    in_drover_hook--;
    return res;
}

static ssize_t handle_readv_impl(
    drover_readv_fn real_fn,
    int fd,
    const struct iovec *iov,
    int iovlen
) {
    if (g_proxy.mode != DROVER_PROXY_SOCKS5 || in_drover_hook > 0 ||
        fd < 0 || iov == NULL || iovlen <= 0) {
        return real_fn(fd, iov, iovlen);
    }

    uint32_t state = fd_state_load(fd);
    if (fd_unpack_kind(state) != FD_KIND_TCP ||
        fd_unpack_reply_state(state) == FD_REPLY_NONE) {
        return real_fn(fd, iov, iovlen);
    }

    in_drover_hook++;
    ssize_t res = 0;
    if (try_recv_proxy_reply_iov(fd, iov, iovlen, 0, &res)) {
        in_drover_hook--;
        return res;
    }

    res = real_fn(fd, iov, iovlen);
    in_drover_hook--;
    return res;
}

/* ------------------------------------------------------------------------- */
/* Interposed Entry Points (Standard + Real XNU $NOCANCEL)                   */
/* ------------------------------------------------------------------------- */

static ssize_t drover_send(int fd, const void *buf, size_t len, int flags) {
    return handle_send_impl(send, fd, buf, len, flags);
}

static ssize_t drover_sendto(
    int fd,
    const void *buf,
    size_t len,
    int flags,
    const struct sockaddr *dest,
    socklen_t dest_len
) {
    return handle_sendto_impl(sendto, fd, buf, len, flags, dest, dest_len);
}

static ssize_t drover_sendto_nocancel(
    int fd,
    const void *buf,
    size_t len,
    int flags,
    const struct sockaddr *dest,
    socklen_t dest_len
) {
    return handle_sendto_impl(
        drover_sys_sendto_nocancel, fd, buf, len, flags, dest, dest_len
    );
}

static ssize_t drover_sendmsg(int fd, const struct msghdr *msg, int flags) {
    return handle_sendmsg_impl(sendmsg, fd, msg, flags);
}

static ssize_t drover_sendmsg_nocancel(int fd, const struct msghdr *msg, int flags) {
    return handle_sendmsg_impl(drover_sys_sendmsg_nocancel, fd, msg, flags);
}

static ssize_t drover_recv(int fd, void *buf, size_t len, int flags) {
    return handle_recv_impl(recv, fd, buf, len, flags);
}

static ssize_t drover_recvfrom(
    int fd,
    void *buf,
    size_t len,
    int flags,
    struct sockaddr *src_addr,
    socklen_t *addrlen
) {
    return handle_recvfrom_impl(recvfrom, fd, buf, len, flags, src_addr, addrlen);
}

static ssize_t drover_recvfrom_nocancel(
    int fd,
    void *buf,
    size_t len,
    int flags,
    struct sockaddr *src_addr,
    socklen_t *addrlen
) {
    return handle_recvfrom_impl(
        drover_sys_recvfrom_nocancel, fd, buf, len, flags, src_addr, addrlen
    );
}

static ssize_t drover_recvmsg(int fd, struct msghdr *msg, int flags) {
    return handle_recvmsg_impl(recvmsg, fd, msg, flags);
}

static ssize_t drover_recvmsg_nocancel(int fd, struct msghdr *msg, int flags) {
    return handle_recvmsg_impl(drover_sys_recvmsg_nocancel, fd, msg, flags);
}

static ssize_t drover_read(int fd, void *buf, size_t len) {
    return handle_read_impl(read, fd, buf, len);
}

static ssize_t drover_read_nocancel(int fd, void *buf, size_t len) {
    return handle_read_impl(drover_sys_read_nocancel, fd, buf, len);
}

static ssize_t drover_readv(int fd, const struct iovec *iov, int iovlen) {
    return handle_readv_impl(readv, fd, iov, iovlen);
}

static ssize_t drover_readv_nocancel(int fd, const struct iovec *iov, int iovlen) {
    return handle_readv_impl(drover_sys_readv_nocancel, fd, iov, iovlen);
}

static ssize_t drover_write(int fd, const void *buf, size_t len) {
    return handle_write_impl(write, fd, buf, len);
}

static ssize_t drover_write_nocancel(int fd, const void *buf, size_t len) {
    return handle_write_impl(drover_sys_write_nocancel, fd, buf, len);
}

static ssize_t drover_writev(int fd, const struct iovec *iov, int iovlen) {
    return handle_writev_impl(writev, fd, iov, iovlen);
}

static ssize_t drover_writev_nocancel(int fd, const struct iovec *iov, int iovlen) {
    return handle_writev_impl(drover_sys_writev_nocancel, fd, iov, iovlen);
}

/* ------------------------------------------------------------------------- */
/* macOS System Proxy API Spoofing (CFNetwork / SystemConfiguration)         */
/* ------------------------------------------------------------------------- */

static bool should_spoof_system_proxy(void) {
    return g_proxy.is_specified &&
           (g_proxy.mode == DROVER_PROXY_HTTP || g_proxy.mode == DROVER_PROXY_SOCKS5) &&
           g_proxy.host[0] != '\0' &&
           g_proxy.port > 0u;
}

static CFDictionaryRef create_spoofed_proxy_dictionary(void) {
    char host_buf[sizeof(g_proxy.host)];
    size_t host_len = strlen(g_proxy.host);
    if (host_len >= 3u && g_proxy.host[0] == '[' && g_proxy.host[host_len - 1u] == ']') {
        memcpy(host_buf, g_proxy.host + 1u, host_len - 2u);
        host_buf[host_len - 2u] = '\0';
    } else {
        memcpy(host_buf, g_proxy.host, host_len + 1u);
    }

    int one = 1;
    int zero = 0;
    int port_val = (int)g_proxy.port;

    CFNumberRef num_one = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &one);
    CFNumberRef num_zero = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &zero);
    CFNumberRef num_port = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &port_val);
    CFStringRef str_host = CFStringCreateWithCString(
        kCFAllocatorDefault, host_buf, kCFStringEncodingUTF8
    );
    CFArrayRef empty_exceptions = CFArrayCreate(
        kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks
    );

    CFDictionaryRef dict = NULL;
    if (num_one != NULL && num_zero != NULL && num_port != NULL &&
        str_host != NULL && empty_exceptions != NULL) {
        const void *keys[10] = {
            CFSTR("HTTPEnable"),
            CFSTR("HTTPProxy"),
            CFSTR("HTTPPort"),
            CFSTR("HTTPSEnable"),
            CFSTR("HTTPSProxy"),
            CFSTR("HTTPSPort"),
            CFSTR("SOCKSEnable"),
            CFSTR("ProxyAutoConfigEnable"),
            CFSTR("ProxyAutoDiscoveryEnable"),
            CFSTR("ExceptionsList")
        };
        const void *values[10] = {
            num_one,
            str_host,
            num_port,
            num_one,
            str_host,
            num_port,
            num_zero,
            num_zero,
            num_zero,
            empty_exceptions
        };
        dict = CFDictionaryCreate(
            kCFAllocatorDefault,
            keys,
            values,
            10,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks
        );
    }

    if (num_one != NULL) {
        CFRelease(num_one);
    }
    if (num_zero != NULL) {
        CFRelease(num_zero);
    }
    if (num_port != NULL) {
        CFRelease(num_port);
    }
    if (str_host != NULL) {
        CFRelease(str_host);
    }
    if (empty_exceptions != NULL) {
        CFRelease(empty_exceptions);
    }
    return dict;
}

static CFDictionaryRef drover_cfnetwork_copy_system_proxy_settings(void) {
    if (in_drover_hook > 0 || !should_spoof_system_proxy()) {
        return CFNetworkCopySystemProxySettings();
    }
    in_drover_hook++;
    CFDictionaryRef dict = create_spoofed_proxy_dictionary();
    in_drover_hook--;
    if (dict != NULL) {
        return dict;
    }
    return CFNetworkCopySystemProxySettings();
}

static CFDictionaryRef drover_sc_dynamic_store_copy_proxies(SCDynamicStoreRef store) {
    if (in_drover_hook > 0 || !should_spoof_system_proxy()) {
        return SCDynamicStoreCopyProxies(store);
    }
    in_drover_hook++;
    CFDictionaryRef dict = create_spoofed_proxy_dictionary();
    in_drover_hook--;
    if (dict != NULL) {
        return dict;
    }
    return SCDynamicStoreCopyProxies(store);
}

/* ------------------------------------------------------------------------- */
/* Child Process Propagation & UserData Runtime Re-Signing                   */
/* ------------------------------------------------------------------------- */

#define DROVER_ENTITLEMENT_DYLD_KEY "com.apple.security.cs.allow-dyld-environment-variables"
#define DROVER_ENTITLEMENT_LIBVAL_KEY "com.apple.security.cs.disable-library-validation"
#define DROVER_RESIGN_TAIL_SCAN_MAX (2u * 1024u * 1024u)

static void copy_env_if_present(const char *name, char *dst, size_t dst_size) {
    dst[0] = '\0';
    const char *val = getenv(name);
    if (val == NULL || val[0] == '\0') {
        return;
    }
    int n = snprintf(dst, dst_size, "%s", val);
    if (n < 0 || (size_t)n >= dst_size) {
        dst[0] = '\0';
    }
}

static void normalize_dir_path(const char *src, char *dst, size_t dst_size) {
    if (dst == NULL || dst_size == 0) {
        return;
    }
    if (src == NULL || src[0] == '\0') {
        dst[0] = '\0';
        return;
    }
    size_t len = strlen(src);
    while (len > 1u && src[len - 1u] == '/') {
        len--;
    }
    if (len >= dst_size) {
        dst[0] = '\0';
        return;
    }
    if (src != dst) {
        memmove(dst, src, len);
    }
    dst[len] = '\0';
}

static bool path_is_within_dir(const char *candidate, const char *root) {
    if (candidate == NULL || candidate[0] == '\0' || root == NULL || root[0] == '\0') {
        return false;
    }
    size_t root_len = strlen(root);
    if (strncmp(candidate, root, root_len) != 0) {
        return false;
    }
    if (root_len == 1u && root[0] == '/') {
        return true;
    }
    return candidate[root_len] == '\0' || candidate[root_len] == '/';
}

static bool path_matches_boundary(
    const char *raw_path,
    const char *resolved_path,
    const char *root_raw,
    const char *root_real
) {
    if (root_raw[0] == '\0' && root_real[0] == '\0') {
        return false;
    }
    char lazy_real[PATH_MAX];
    char tmp_real[PATH_MAX];
    const char *effective_real = root_real;
    if (effective_real[0] == '\0' && root_raw[0] != '\0') {
        if (realpath(root_raw, tmp_real) != NULL) {
            normalize_dir_path(tmp_real, lazy_real, sizeof(lazy_real));
            effective_real = lazy_real;
        }
    }
    if (path_is_within_dir(raw_path, root_raw) ||
        path_is_within_dir(raw_path, effective_real)) {
        return true;
    }
    if (resolved_path != NULL && resolved_path[0] != '\0') {
        if (path_is_within_dir(resolved_path, root_raw) ||
            path_is_within_dir(resolved_path, effective_real)) {
            return true;
        }
    }
    return false;
}

static bool is_macho_magic(const uint8_t hdr[4]) {
    uint32_t magic = 0;
    memcpy(&magic, hdr, sizeof(magic));
    return magic == 0xFEEDFACEu || magic == 0xCEFAEDFEu ||
           magic == 0xFEEDFACFu || magic == 0xCFFAEDFEu ||
           magic == 0xCAFEBABEu || magic == 0xBEBAFECAu ||
           magic == 0xCAFEBABFu || magic == 0xBFBAFECAu;
}

static const uint8_t *find_literal_bytes(
    const uint8_t *haystack,
    size_t haystack_len,
    const char *needle
) {
    size_t needle_len = strlen(needle);
    if (needle_len == 0 || haystack_len < needle_len) {
        return NULL;
    }
    for (size_t i = 0; i <= haystack_len - needle_len; i++) {
        if (memcmp(haystack + i, needle, needle_len) == 0) {
            return haystack + i;
        }
    }
    return NULL;
}

static bool xml_entitlement_is_true(const uint8_t *xml, size_t xml_len, const char *key_xml) {
    const uint8_t *key_pos = find_literal_bytes(xml, xml_len, key_xml);
    if (key_pos == NULL) {
        return false;
    }
    const uint8_t *after_key = key_pos + strlen(key_xml);
    const uint8_t *xml_end = xml + xml_len;
    while (after_key < xml_end && ascii_isspace(*after_key)) {
        after_key++;
    }
    if ((size_t)(xml_end - after_key) < 7u || memcmp(after_key, "<true", 5u) != 0) {
        return false;
    }
    const uint8_t *p = after_key + 5u;
    while (p < xml_end && ascii_isspace(*p)) {
        p++;
    }
    return (size_t)(xml_end - p) >= 2u && p[0] == '/' && p[1] == '>';
}

static bool macho_has_drover_entitlements(const uint8_t *buf, size_t len) {
    /* Locate Apple CSSLOT_ENTITLEMENTS blob (big-endian magic 0xFADE7171) and require
     * BOTH allow-dyld-environment-variables and disable-library-validation to be <true/>. */
    static const char kDyldKeyXml[] = "<key>" DROVER_ENTITLEMENT_DYLD_KEY "</key>";
    static const char kLibValKeyXml[] = "<key>" DROVER_ENTITLEMENT_LIBVAL_KEY "</key>";

    if (buf == NULL || len < 16u) {
        return false;
    }
    for (size_t i = 0; i + 8u <= len; i++) {
        if (buf[i] != 0xFAu || buf[i + 1u] != 0xDEu ||
            buf[i + 2u] != 0x71u || buf[i + 3u] != 0x71u) {
            continue;
        }
        uint32_t blob_len =
            ((uint32_t)buf[i + 4u] << 24) |
            ((uint32_t)buf[i + 5u] << 16) |
            ((uint32_t)buf[i + 6u] << 8) |
            (uint32_t)buf[i + 7u];
        if (blob_len < 16u || blob_len > 256u * 1024u || (size_t)blob_len > len - i) {
            continue;
        }
        const uint8_t *xml = buf + i + 8u;
        size_t xml_len = (size_t)blob_len - 8u;
        if (xml_entitlement_is_true(xml, xml_len, kDyldKeyXml) &&
            xml_entitlement_is_true(xml, xml_len, kLibValKeyXml)) {
            return true;
        }
    }
    return false;
}

static bool env_entry_has_key(const char *entry, const char *key) {
    size_t key_len = strlen(key);
    return strncmp(entry, key, key_len) == 0 && entry[key_len] == '=';
}

static char *make_env_kv(const char *key, const char *val) {
    size_t key_len = strlen(key);
    size_t val_len = strlen(val);
    char *item = (char *)malloc(key_len + 1u + val_len + 1u);
    if (item == NULL) {
        return NULL;
    }
    memcpy(item, key, key_len);
    item[key_len] = '=';
    memcpy(item + key_len + 1u, val, val_len + 1u);
    return item;
}

static void free_envp_array(char **arr) {
    if (arr == NULL) {
        return;
    }
    for (size_t i = 0; arr[i] != NULL; i++) {
        secure_zero(arr[i], strlen(arr[i]));
        free(arr[i]);
    }
    free(arr);
}

static char **build_codesign_clean_envp(void) {
    char ***env_ptr = _NSGetEnviron();
    char *const *src = (env_ptr != NULL && *env_ptr != NULL) ? *env_ptr : NULL;

    size_t count = 0;
    if (src != NULL) {
        while (src[count] != NULL) {
            count++;
        }
    }

    char **out = (char **)calloc(count + 1u, sizeof(char *));
    if (out == NULL) {
        return NULL;
    }

    size_t pos = 0;
    if (src != NULL) {
        for (size_t i = 0; i < count; i++) {
            if (env_entry_has_key(src[i], "DYLD_INSERT_LIBRARIES") ||
                env_entry_has_key(src[i], "DYLD_FORCE_FLAT_NAMESPACE")) {
                continue;
            }
            size_t len = strlen(src[i]);
            char *dup = (char *)malloc(len + 1u);
            if (dup == NULL) {
                free_envp_array(out);
                return NULL;
            }
            memcpy(dup, src[i], len + 1u);
            out[pos++] = dup;
        }
    }
    out[pos] = NULL;
    return out;
}

static void maybe_resign_userdata_binary(const char *target_path) {
    if (target_path == NULL || target_path[0] == '\0' ||
        g_signing_identity[0] == '\0' || g_entitlements_path[0] == '\0') {
        return;
    }

    int saved_errno = errno;

    struct stat ent_st;
    if (stat(g_entitlements_path, &ent_st) != 0 || !S_ISREG(ent_st.st_mode)) {
        errno = saved_errno;
        return;
    }

    pthread_mutex_lock(&g_resign_lock);

    FILE *fp = fopen(target_path, "rb");
    if (fp == NULL) {
        pthread_mutex_unlock(&g_resign_lock);
        errno = saved_errno;
        return;
    }

    struct stat st;
    bool need_resign = false;
    if (fstat(fileno(fp), &st) == 0 && S_ISREG(st.st_mode) && st.st_size >= 4) {
        uint8_t hdr[4];
        if (fread(hdr, 1u, sizeof(hdr), fp) == sizeof(hdr) && is_macho_magic(hdr)) {
            off_t file_size = st.st_size;
            off_t scan_offset = 0;
            size_t scan_len = (size_t)file_size;
            if (file_size > (off_t)DROVER_RESIGN_TAIL_SCAN_MAX) {
                scan_offset = file_size - (off_t)DROVER_RESIGN_TAIL_SCAN_MAX;
                scan_len = DROVER_RESIGN_TAIL_SCAN_MAX;
            }
            if (fseeko(fp, scan_offset, SEEK_SET) == 0) {
                uint8_t *tail = (uint8_t *)malloc(scan_len);
                if (tail != NULL) {
                    size_t nread = fread(tail, 1u, scan_len, fp);
                    need_resign = !macho_has_drover_entitlements(tail, nread);
                    free(tail);
                }
            }
        }
    }
    fclose(fp);

    if (!need_resign) {
        pthread_mutex_unlock(&g_resign_lock);
        errno = saved_errno;
        return;
    }

    char **cs_envp = build_codesign_clean_envp();
    if (cs_envp == NULL) {
        pthread_mutex_unlock(&g_resign_lock);
        errno = saved_errno;
        return;
    }

    char arg_bin[] = "/usr/bin/codesign";
    char arg_force[] = "--force";
    char arg_sign[] = "--sign";
    char arg_ts[] = "--timestamp=none";
    char arg_opts[] = "--options";
    char arg_runtime[] = "runtime";
    char arg_ent[] = "--entitlements";
    char arg_id[sizeof(g_signing_identity)];
    char arg_ent_path[sizeof(g_entitlements_path)];
    char arg_target[PATH_MAX];

    snprintf(arg_id, sizeof(arg_id), "%s", g_signing_identity);
    snprintf(arg_ent_path, sizeof(arg_ent_path), "%s", g_entitlements_path);
    int tn = snprintf(arg_target, sizeof(arg_target), "%s", target_path);
    if (tn <= 0 || (size_t)tn >= sizeof(arg_target)) {
        free_envp_array(cs_envp);
        pthread_mutex_unlock(&g_resign_lock);
        errno = saved_errno;
        return;
    }

    char *cs_argv[12];
    size_t argc = 0;
    cs_argv[argc++] = arg_bin;
    cs_argv[argc++] = arg_force;
    cs_argv[argc++] = arg_sign;
    cs_argv[argc++] = arg_id;
    cs_argv[argc++] = arg_ts;
    if (strcmp(arg_id, "-") != 0) {
        cs_argv[argc++] = arg_opts;
        cs_argv[argc++] = arg_runtime;
    }
    cs_argv[argc++] = arg_ent;
    cs_argv[argc++] = arg_ent_path;
    cs_argv[argc++] = arg_target;
    cs_argv[argc] = NULL;

    posix_spawn_file_actions_t fa;
    bool have_fa = (posix_spawn_file_actions_init(&fa) == 0);
    if (have_fa) {
        if (posix_spawn_file_actions_addopen(
                &fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0) != 0 ||
            posix_spawn_file_actions_addopen(
                &fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) != 0 ||
            posix_spawn_file_actions_addopen(
                &fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0) != 0) {
            posix_spawn_file_actions_destroy(&fa);
            have_fa = false;
        }
    }

    pid_t cs_pid = -1;
    int spawn_rc = posix_spawn(
        &cs_pid, "/usr/bin/codesign", have_fa ? &fa : NULL, NULL, cs_argv, cs_envp
    );
    if (have_fa) {
        posix_spawn_file_actions_destroy(&fa);
    }
    free_envp_array(cs_envp);

    int exit_rc = -1;
    bool timed_out = false;
    if (spawn_rc == 0 && cs_pid > 0) {
        int status = 0;
        int64_t deadline = monotonic_ms() + DROVER_CODESIGN_TIMEOUT_MS;
        for (;;) {
            pid_t waited = waitpid(cs_pid, &status, WNOHANG);
            if (waited == cs_pid) {
                if (WIFEXITED(status)) {
                    exit_rc = WEXITSTATUS(status);
                }
                break;
            }
            if (waited < 0) {
                if (errno == EINTR) {
                    continue;
                }
                break;
            }
            if (monotonic_ms() >= deadline) {
                timed_out = true;
                (void)kill(cs_pid, SIGKILL);
                do {
                    waited = waitpid(cs_pid, &status, 0);
                } while (waited < 0 && errno == EINTR);
                break;
            }
            struct timespec req;
            req.tv_sec = 0;
            req.tv_nsec = DROVER_CODESIGN_POLL_NS;
            struct timespec rem;
            while (nanosleep(&req, &rem) == -1 && errno == EINTR) {
                if (monotonic_ms() >= deadline) {
                    break;
                }
                req = rem;
            }
        }
    }

    if (timed_out) {
        drover_log("[drover] resign timeout pid=%d path=%s\n", (int)cs_pid, target_path);
    }

    pthread_mutex_unlock(&g_resign_lock);

    if (!timed_out) {
        drover_log("[drover] resigned child path=%s rc=%d\n", target_path, exit_rc);
    }
    errno = saved_errno;
}

static bool colon_list_contains(const char *list, const char *needle) {
    size_t needle_len = strlen(needle);
    if (list == NULL || needle_len == 0) {
        return false;
    }
    const char *p = list;
    while (*p != '\0') {
        const char *colon = strchr(p, ':');
        size_t seg_len = (colon != NULL) ? (size_t)(colon - p) : strlen(p);
        if (seg_len == needle_len && memcmp(p, needle, needle_len) == 0) {
            return true;
        }
        if (colon == NULL) {
            break;
        }
        p = colon + 1;
    }
    return false;
}

static size_t percent_encode_userinfo(const char *src, char *dst, size_t dst_cap) {
    static const char kHex[] = "0123456789ABCDEF";
    size_t out = 0;
    for (const uint8_t *p = (const uint8_t *)src; *p != 0; p++) {
        uint8_t b = *p;
        bool unreserved = ascii_isalnum(b) || b == '-' || b == '.' || b == '_' || b == '~';
        if (unreserved) {
            if (out + 1u >= dst_cap) {
                return 0;
            }
            dst[out++] = (char)b;
        } else {
            if (out + 3u >= dst_cap) {
                return 0;
            }
            dst[out++] = '%';
            dst[out++] = kHex[(b >> 4) & 0x0Fu];
            dst[out++] = kHex[b & 0x0Fu];
        }
    }
    dst[out] = '\0';
    return out;
}

static bool format_fallback_http_proxy_env(char *out, size_t out_cap) {
    if (!should_spoof_system_proxy()) {
        return false;
    }
    if (g_proxy.mode == DROVER_PROXY_HTTP && g_proxy.has_auth) {
        char enc_user[1536];
        char enc_pass[1536];
        enc_user[0] = '\0';
        enc_pass[0] = '\0';
        if (percent_encode_userinfo(g_proxy.login, enc_user, sizeof(enc_user)) == 0 ||
            percent_encode_userinfo(g_proxy.password, enc_pass, sizeof(enc_pass)) == 0) {
            secure_zero(enc_user, sizeof(enc_user));
            secure_zero(enc_pass, sizeof(enc_pass));
            return false;
        }
        int n = snprintf(
            out, out_cap, "http://%s:%s@%s:%u",
            enc_user, enc_pass, g_proxy.host, (unsigned)g_proxy.port
        );
        secure_zero(enc_user, sizeof(enc_user));
        secure_zero(enc_pass, sizeof(enc_pass));
        return n > 0 && (size_t)n < out_cap;
    }
    int n = snprintf(out, out_cap, "http://%s:%u", g_proxy.host, (unsigned)g_proxy.port);
    return n > 0 && (size_t)n < out_cap;
}

typedef struct {
    char **items;
    size_t count;
    size_t cap;
} drover_env_vec_t;

static bool env_vec_push_kv(drover_env_vec_t *vec, const char *key, const char *val) {
    if (vec->count + 2u > vec->cap) {
        size_t new_cap = (vec->cap == 0) ? 32u : vec->cap * 2u;
        char **grown = (char **)realloc(vec->items, new_cap * sizeof(char *));
        if (grown == NULL) {
            return false;
        }
        vec->items = grown;
        vec->cap = new_cap;
    }
    char *kv = make_env_kv(key, val);
    if (kv == NULL) {
        return false;
    }
    vec->items[vec->count++] = kv;
    vec->items[vec->count] = NULL;
    return true;
}

static bool env_vec_push_raw(drover_env_vec_t *vec, const char *entry) {
    if (vec->count + 2u > vec->cap) {
        size_t new_cap = (vec->cap == 0) ? 32u : vec->cap * 2u;
        char **grown = (char **)realloc(vec->items, new_cap * sizeof(char *));
        if (grown == NULL) {
            return false;
        }
        vec->items = grown;
        vec->cap = new_cap;
    }
    size_t len = strlen(entry);
    char *dup = (char *)malloc(len + 1u);
    if (dup == NULL) {
        return false;
    }
    memcpy(dup, entry, len + 1u);
    vec->items[vec->count++] = dup;
    vec->items[vec->count] = NULL;
    return true;
}

static char **build_merged_child_envp(char *const envp[]) {
    char ***env_ptr = _NSGetEnviron();
    char *const *src = (envp != NULL) ? envp : ((env_ptr != NULL) ? *env_ptr : NULL);

    bool proxy_active = should_spoof_system_proxy();
    const char *existing_dyld = NULL;

    drover_env_vec_t vec = { NULL, 0, 0 };
    if (src != NULL) {
        for (size_t i = 0; src[i] != NULL; i++) {
            const char *entry = src[i];
            if (env_entry_has_key(entry, "DYLD_INSERT_LIBRARIES")) {
                existing_dyld = entry + sizeof("DYLD_INSERT_LIBRARIES") - 1u + 1u;
                continue;
            }
            if ((g_config_dir_env[0] != '\0' && env_entry_has_key(entry, "DROVER_CONFIG_DIR")) ||
                (g_packet_path_env[0] != '\0' && env_entry_has_key(entry, "DROVER_PACKET_PATH")) ||
                (g_debug_env[0] != '\0' && env_entry_has_key(entry, "DROVER_DEBUG")) ||
                (g_trace_env[0] != '\0' && env_entry_has_key(entry, "DROVER_TRACE")) ||
                (g_udp_strict_env[0] != '\0' && env_entry_has_key(entry, "DROVER_UDP_STRICT")) ||
                (g_user_data_dir_env[0] != '\0' && env_entry_has_key(entry, "DISCORD_USER_DATA_DIR")) ||
                (g_managed_root_env[0] != '\0' && env_entry_has_key(entry, "DROVER_MANAGED_ROOT")) ||
                (g_signing_identity[0] != '\0' && env_entry_has_key(entry, "DROVER_SIGNING_IDENTITY")) ||
                (g_entitlements_path[0] != '\0' && env_entry_has_key(entry, "DROVER_ENTITLEMENTS_PATH")) ||
                (g_log_file_env[0] != '\0' && env_entry_has_key(entry, "DROVER_LOG_FILE"))) {
                continue;
            }
            if (proxy_active &&
                (env_entry_has_key(entry, "http_proxy") ||
                 env_entry_has_key(entry, "https_proxy") ||
                 env_entry_has_key(entry, "HTTP_PROXY") ||
                 env_entry_has_key(entry, "HTTPS_PROXY") ||
                 env_entry_has_key(entry, "no_proxy") ||
                 env_entry_has_key(entry, "NO_PROXY"))) {
                continue;
            }
            if (!env_vec_push_raw(&vec, entry)) {
                free_envp_array(vec.items);
                return NULL;
            }
        }
    }

    if (g_dylib_path[0] != '\0') {
        if (existing_dyld != NULL && existing_dyld[0] != '\0') {
            if (colon_list_contains(existing_dyld, g_dylib_path)) {
                if (!env_vec_push_kv(&vec, "DYLD_INSERT_LIBRARIES", existing_dyld)) {
                    free_envp_array(vec.items);
                    return NULL;
                }
            } else {
                size_t dlen = strlen(g_dylib_path);
                size_t elen = strlen(existing_dyld);
                char *joined = (char *)malloc(dlen + 1u + elen + 1u);
                if (joined == NULL) {
                    free_envp_array(vec.items);
                    return NULL;
                }
                memcpy(joined, g_dylib_path, dlen);
                joined[dlen] = ':';
                memcpy(joined + dlen + 1u, existing_dyld, elen + 1u);
                bool ok = env_vec_push_kv(&vec, "DYLD_INSERT_LIBRARIES", joined);
                free(joined);
                if (!ok) {
                    free_envp_array(vec.items);
                    return NULL;
                }
            }
        } else {
            if (!env_vec_push_kv(&vec, "DYLD_INSERT_LIBRARIES", g_dylib_path)) {
                free_envp_array(vec.items);
                return NULL;
            }
        }
    } else if (existing_dyld != NULL && existing_dyld[0] != '\0') {
        if (!env_vec_push_kv(&vec, "DYLD_INSERT_LIBRARIES", existing_dyld)) {
            free_envp_array(vec.items);
            return NULL;
        }
    }

    if ((g_config_dir_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_CONFIG_DIR", g_config_dir_env)) ||
        (g_packet_path_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_PACKET_PATH", g_packet_path_env)) ||
        (g_debug_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_DEBUG", g_debug_env)) ||
        (g_trace_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_TRACE", g_trace_env)) ||
        (g_udp_strict_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_UDP_STRICT", g_udp_strict_env)) ||
        (g_user_data_dir_env[0] != '\0' && !env_vec_push_kv(&vec, "DISCORD_USER_DATA_DIR", g_user_data_dir_env)) ||
        (g_managed_root_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_MANAGED_ROOT", g_managed_root_env)) ||
        (g_signing_identity[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_SIGNING_IDENTITY", g_signing_identity)) ||
        (g_entitlements_path[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_ENTITLEMENTS_PATH", g_entitlements_path)) ||
        (g_log_file_env[0] != '\0' && !env_vec_push_kv(&vec, "DROVER_LOG_FILE", g_log_file_env))) {
        free_envp_array(vec.items);
        return NULL;
    }

    if (proxy_active) {
        char live_proxy[4096];
        live_proxy[0] = '\0';
        const char *primary = NULL;
        bool have_live = format_fallback_http_proxy_env(live_proxy, sizeof(live_proxy));
        if (have_live) {
            primary = live_proxy;
        } else if (g_http_proxy_env[0] != '\0') {
            primary = g_http_proxy_env;
        } else if (g_https_proxy_env[0] != '\0') {
            primary = g_https_proxy_env;
        } else if (g_HTTP_PROXY_env[0] != '\0') {
            primary = g_HTTP_PROXY_env;
        } else if (g_HTTPS_PROXY_env[0] != '\0') {
            primary = g_HTTPS_PROXY_env;
        }

        const char *v_http = have_live
            ? primary
            : ((g_http_proxy_env[0] != '\0') ? g_http_proxy_env : primary);
        const char *v_https = have_live
            ? primary
            : ((g_https_proxy_env[0] != '\0') ? g_https_proxy_env : primary);
        const char *v_HTTP = have_live
            ? primary
            : ((g_HTTP_PROXY_env[0] != '\0') ? g_HTTP_PROXY_env : primary);
        const char *v_HTTPS = have_live
            ? primary
            : ((g_HTTPS_PROXY_env[0] != '\0') ? g_HTTPS_PROXY_env : primary);

        bool ok = true;
        if (v_http != NULL && ok) {
            ok = env_vec_push_kv(&vec, "http_proxy", v_http);
        }
        if (v_https != NULL && ok) {
            ok = env_vec_push_kv(&vec, "https_proxy", v_https);
        }
        if (v_HTTP != NULL && ok) {
            ok = env_vec_push_kv(&vec, "HTTP_PROXY", v_HTTP);
        }
        if (v_HTTPS != NULL && ok) {
            ok = env_vec_push_kv(&vec, "HTTPS_PROXY", v_HTTPS);
        }
        secure_zero(live_proxy, sizeof(live_proxy));
        if (!ok) {
            free_envp_array(vec.items);
            return NULL;
        }
    }

    if (vec.items == NULL) {
        vec.items = (char **)calloc(1u, sizeof(char *));
    }
    return vec.items;
}

static bool classify_child_target(
    const char *path,
    char resolved_out[PATH_MAX],
    bool *in_managed_out,
    bool *in_userdata_out
) {
    resolved_out[0] = '\0';
    *in_managed_out = false;
    *in_userdata_out = false;

    if (path == NULL || path[0] == '\0') {
        return false;
    }
    if (g_managed_root_raw[0] == '\0' && g_user_data_dir_raw[0] == '\0') {
        return false;
    }

    int saved_errno = errno;
    if (realpath(path, resolved_out) == NULL) {
        resolved_out[0] = '\0';
    }

    *in_managed_out = path_matches_boundary(
        path, resolved_out, g_managed_root_raw, g_managed_root_real
    );
    *in_userdata_out = path_matches_boundary(
        path, resolved_out, g_user_data_dir_raw, g_user_data_dir_real
    );
    errno = saved_errno;
    return *in_managed_out || *in_userdata_out;
}

static int drover_posix_spawn(
    pid_t *pid,
    const char *path,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t *attrp,
    char *const argv[],
    char *const envp[]
) {
    if (in_drover_hook > 0 || path == NULL || path[0] == '\0' ||
        (g_managed_root_raw[0] == '\0' && g_user_data_dir_raw[0] == '\0')) {
        return posix_spawn(pid, path, file_actions, attrp, argv, envp);
    }

    in_drover_hook++;
    char resolved[PATH_MAX];
    bool in_managed = false;
    bool in_userdata = false;
    if (!classify_child_target(path, resolved, &in_managed, &in_userdata)) {
        int rc = posix_spawn(pid, path, file_actions, attrp, argv, envp);
        in_drover_hook--;
        return rc;
    }

    if (in_userdata) {
        maybe_resign_userdata_binary(resolved[0] != '\0' ? resolved : path);
    }

    char **merged_envp = build_merged_child_envp(envp);
    char *const *effective_envp = (merged_envp != NULL) ? merged_envp : envp;
    int rc = posix_spawn(pid, path, file_actions, attrp, argv, effective_envp);
    int saved_errno = errno;
    free_envp_array(merged_envp);
    errno = saved_errno;
    in_drover_hook--;
    return rc;
}

static int drover_posix_spawnp(
    pid_t *pid,
    const char *file,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t *attrp,
    char *const argv[],
    char *const envp[]
) {
    if (in_drover_hook > 0 || file == NULL || file[0] == '\0' ||
        strchr(file, '/') == NULL ||
        (g_managed_root_raw[0] == '\0' && g_user_data_dir_raw[0] == '\0')) {
        return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
    }

    in_drover_hook++;
    char resolved[PATH_MAX];
    bool in_managed = false;
    bool in_userdata = false;
    if (!classify_child_target(file, resolved, &in_managed, &in_userdata)) {
        int rc = posix_spawnp(pid, file, file_actions, attrp, argv, envp);
        in_drover_hook--;
        return rc;
    }

    if (in_userdata) {
        maybe_resign_userdata_binary(resolved[0] != '\0' ? resolved : file);
    }

    char **merged_envp = build_merged_child_envp(envp);
    char *const *effective_envp = (merged_envp != NULL) ? merged_envp : envp;
    int rc = posix_spawnp(pid, file, file_actions, attrp, argv, effective_envp);
    int saved_errno = errno;
    free_envp_array(merged_envp);
    errno = saved_errno;
    in_drover_hook--;
    return rc;
}

static int drover_execve(const char *path, char *const argv[], char *const envp[]) {
    if (in_drover_hook > 0 || path == NULL || path[0] == '\0' ||
        (g_managed_root_raw[0] == '\0' && g_user_data_dir_raw[0] == '\0')) {
        return execve(path, argv, envp);
    }

    in_drover_hook++;
    char resolved[PATH_MAX];
    bool in_managed = false;
    bool in_userdata = false;
    if (!classify_child_target(path, resolved, &in_managed, &in_userdata)) {
        int rc = execve(path, argv, envp);
        in_drover_hook--;
        return rc;
    }

    if (in_userdata) {
        maybe_resign_userdata_binary(resolved[0] != '\0' ? resolved : path);
    }

    char **merged_envp = build_merged_child_envp(envp);
    char *const *effective_envp = (merged_envp != NULL) ? merged_envp : envp;
    int rc = execve(path, argv, effective_envp);
    int saved_errno = errno;
    free_envp_array(merged_envp);
    errno = saved_errno;
    in_drover_hook--;
    return rc;
}

/* ------------------------------------------------------------------------- */
/* Constructor Initialization                                                */
/* ------------------------------------------------------------------------- */

static const char *proxy_mode_name(drover_proxy_mode_t mode) {
    switch (mode) {
        case DROVER_PROXY_HTTP:
            return "http";
        case DROVER_PROXY_SOCKS5:
            return "socks5";
        case DROVER_PROXY_DIRECT:
        default:
            return "direct";
    }
}

__attribute__((constructor))
static void drover_init(void) {
    in_drover_hook++;
    (void)pthread_atfork(atfork_prepare, atfork_parent, atfork_child);

    g_debug_enabled = env_is_truthy("DROVER_DEBUG") || env_is_truthy("DROVER_TRACE");
    memset(&g_proxy, 0, sizeof(g_proxy));
    g_proxy.mode = DROVER_PROXY_DIRECT;
    g_config_dir[0] = '\0';
    g_dylib_path[0] = '\0';

    /* Capture our own dylib path via dladdr (fallback to DYLD_INSERT_LIBRARIES). */
    Dl_info self_info;
    memset(&self_info, 0, sizeof(self_info));
    if (dladdr((const void *)(uintptr_t)&drover_init, &self_info) != 0 &&
        self_info.dli_fname != NULL && self_info.dli_fname[0] != '\0') {
        char self_real[PATH_MAX];
        const char *chosen = (realpath(self_info.dli_fname, self_real) != NULL)
                                 ? self_real
                                 : self_info.dli_fname;
        int n = snprintf(g_dylib_path, sizeof(g_dylib_path), "%s", chosen);
        if (n < 0 || (size_t)n >= sizeof(g_dylib_path)) {
            g_dylib_path[0] = '\0';
        }
    }
    if (g_dylib_path[0] == '\0') {
        const char *env_dyld = getenv("DYLD_INSERT_LIBRARIES");
        if (env_dyld != NULL && env_dyld[0] != '\0') {
            const char *colon = strchr(env_dyld, ':');
            size_t len = (colon != NULL) ? (size_t)(colon - env_dyld) : strlen(env_dyld);
            if (len > 0 && len < sizeof(g_dylib_path)) {
                memcpy(g_dylib_path, env_dyld, len);
                g_dylib_path[len] = '\0';
            }
        }
    }

    copy_env_if_present("DROVER_CONFIG_DIR", g_config_dir_env, sizeof(g_config_dir_env));
    normalize_dir_path(g_config_dir_env, g_config_dir, sizeof(g_config_dir));

    copy_env_if_present("DROVER_PACKET_PATH", g_packet_path_env, sizeof(g_packet_path_env));
    copy_env_if_present("DROVER_DEBUG", g_debug_env, sizeof(g_debug_env));
    copy_env_if_present("DROVER_TRACE", g_trace_env, sizeof(g_trace_env));
    copy_env_if_present("DROVER_UDP_STRICT", g_udp_strict_env, sizeof(g_udp_strict_env));

    copy_env_if_present("DROVER_MANAGED_ROOT", g_managed_root_env, sizeof(g_managed_root_env));
    normalize_dir_path(g_managed_root_env, g_managed_root_raw, sizeof(g_managed_root_raw));
    g_managed_root_real[0] = '\0';
    if (g_managed_root_raw[0] != '\0') {
        char tmp_real[PATH_MAX];
        if (realpath(g_managed_root_raw, tmp_real) != NULL) {
            normalize_dir_path(tmp_real, g_managed_root_real, sizeof(g_managed_root_real));
        }
    }

    copy_env_if_present("DISCORD_USER_DATA_DIR", g_user_data_dir_env, sizeof(g_user_data_dir_env));
    normalize_dir_path(g_user_data_dir_env, g_user_data_dir_raw, sizeof(g_user_data_dir_raw));
    g_user_data_dir_real[0] = '\0';
    if (g_user_data_dir_raw[0] != '\0') {
        char tmp_real[PATH_MAX];
        if (realpath(g_user_data_dir_raw, tmp_real) != NULL) {
            normalize_dir_path(tmp_real, g_user_data_dir_real, sizeof(g_user_data_dir_real));
        }
    }

    copy_env_if_present("DROVER_SIGNING_IDENTITY", g_signing_identity, sizeof(g_signing_identity));
    copy_env_if_present("DROVER_ENTITLEMENTS_PATH", g_entitlements_path, sizeof(g_entitlements_path));
    copy_env_if_present("DROVER_LOG_FILE", g_log_file_env, sizeof(g_log_file_env));
    copy_env_if_present("http_proxy", g_http_proxy_env, sizeof(g_http_proxy_env));
    copy_env_if_present("https_proxy", g_https_proxy_env, sizeof(g_https_proxy_env));
    copy_env_if_present("HTTP_PROXY", g_HTTP_PROXY_env, sizeof(g_HTTP_PROXY_env));
    copy_env_if_present("HTTPS_PROXY", g_HTTPS_PROXY_env, sizeof(g_HTTPS_PROXY_env));

    /* Only open optional DROVER_LOG_FILE when debug logging is explicitly enabled. */
    if (g_debug_enabled && g_log_file_env[0] != '\0') {
        int lfd = open(g_log_file_env, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
        if (lfd >= 0) {
            int high_fd = fcntl(lfd, F_DUPFD_CLOEXEC, 128);
            if (high_fd >= 0) {
                close(lfd);
                lfd = high_fd;
            }
            fd_state_set_new(lfd, FD_KIND_IGNORED);
            atomic_store_explicit(&g_log_fd, lfd, memory_order_relaxed);
        }
    }

    if (g_config_dir[0] != '\0') {
        char ini_path[PATH_MAX];
        int n = snprintf(ini_path, sizeof(ini_path), "%s/drover.ini", g_config_dir);
        if (n > 0 && (size_t)n < sizeof(ini_path)) {
            FILE *fp = fopen(ini_path, "rb");
            if (fp != NULL) {
                char *buf = (char *)malloc(DROVER_MAX_INI_BYTES + 1u);
                if (buf != NULL) {
                    size_t nread = fread(buf, 1u, DROVER_MAX_INI_BYTES, fp);
                    buf[nread] = '\0';
                    drover_parse_ini_buffer(buf, &g_proxy);
                    secure_zero(buf, nread);
                    free(buf);
                }
                fclose(fp);
            }
        }
    }

    g_needs_tcp_proxy = g_proxy.is_specified &&
                        (g_proxy.mode == DROVER_PROXY_SOCKS5 ||
                         (g_proxy.mode == DROVER_PROXY_HTTP && g_proxy.has_auth));

    drover_log(
        "[drover] loaded pid=%d mode=%s auth=%d config=%s\n",
        (int)getpid(),
        proxy_mode_name(g_proxy.mode),
        g_proxy.has_auth ? 1 : 0,
        g_config_dir[0] != '\0' ? g_config_dir : "(none)"
    );
    in_drover_hook--;
}

/* ------------------------------------------------------------------------- */
/* macOS dyld Interposition Table (__DATA,__interpose)                       */
/* ------------------------------------------------------------------------- */

/* Match Apple's <mach-o/dyld-interposing.h> layout (non-const static struct in __DATA,__interpose). */
#define DROVER_DYLD_INTERPOSE(replacement, replacee, tag)                     \
    __attribute__((used)) static struct {                                     \
        const void *replacement_fn;                                           \
        const void *replacee_fn;                                              \
    } drover_interpose_##tag __attribute__((section("__DATA,__interpose"))) = \
        { (const void *)(unsigned long)&(replacement),                        \
          (const void *)(unsigned long)&(replacee) }

DROVER_DYLD_INTERPOSE(drover_socket, socket, socket);
DROVER_DYLD_INTERPOSE(drover_close, close, close);
DROVER_DYLD_INTERPOSE(drover_send, send, send);
DROVER_DYLD_INTERPOSE(drover_sendto, sendto, sendto);
DROVER_DYLD_INTERPOSE(drover_sendmsg, sendmsg, sendmsg);
DROVER_DYLD_INTERPOSE(drover_recv, recv, recv);
DROVER_DYLD_INTERPOSE(drover_recvfrom, recvfrom, recvfrom);
DROVER_DYLD_INTERPOSE(drover_recvmsg, recvmsg, recvmsg);
DROVER_DYLD_INTERPOSE(drover_read, read, read);
DROVER_DYLD_INTERPOSE(drover_readv, readv, readv);
DROVER_DYLD_INTERPOSE(drover_write, write, write);
DROVER_DYLD_INTERPOSE(drover_writev, writev, writev);

DROVER_DYLD_INTERPOSE(drover_close_nocancel, drover_sys_close_nocancel, close_nocancel);
DROVER_DYLD_INTERPOSE(drover_sendto_nocancel, drover_sys_sendto_nocancel, sendto_nocancel);
DROVER_DYLD_INTERPOSE(drover_sendmsg_nocancel, drover_sys_sendmsg_nocancel, sendmsg_nocancel);
DROVER_DYLD_INTERPOSE(drover_recvfrom_nocancel, drover_sys_recvfrom_nocancel, recvfrom_nocancel);
DROVER_DYLD_INTERPOSE(drover_recvmsg_nocancel, drover_sys_recvmsg_nocancel, recvmsg_nocancel);
DROVER_DYLD_INTERPOSE(drover_read_nocancel, drover_sys_read_nocancel, read_nocancel);
DROVER_DYLD_INTERPOSE(drover_readv_nocancel, drover_sys_readv_nocancel, readv_nocancel);
DROVER_DYLD_INTERPOSE(drover_write_nocancel, drover_sys_write_nocancel, write_nocancel);
DROVER_DYLD_INTERPOSE(drover_writev_nocancel, drover_sys_writev_nocancel, writev_nocancel);

DROVER_DYLD_INTERPOSE(
    drover_cfnetwork_copy_system_proxy_settings,
    CFNetworkCopySystemProxySettings,
    cfnetwork_copy_system_proxy_settings
);
DROVER_DYLD_INTERPOSE(
    drover_sc_dynamic_store_copy_proxies,
    SCDynamicStoreCopyProxies,
    sc_dynamic_store_copy_proxies
);

DROVER_DYLD_INTERPOSE(drover_posix_spawn, posix_spawn, posix_spawn);
DROVER_DYLD_INTERPOSE(drover_posix_spawnp, posix_spawnp, posix_spawnp);
DROVER_DYLD_INTERPOSE(drover_execve, execve, execve);

#endif /* defined(__APPLE__) && !defined(DROVER_SHIM_TESTING) */
