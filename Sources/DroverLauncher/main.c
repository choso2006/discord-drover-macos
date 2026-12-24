/*
 * DroverLauncher (Sources/DroverLauncher/main.c)
 *
 * Ultra-fast (<1ms), zero-dependency native C11 in-place launcher for
 * Discord Drover on macOS 13-27 (Universal arm64 + x86_64).
 *
 * Installed at <Discord>.app/Contents/MacOS/<Executable> with the original
 * Discord binary preserved at <Discord>.app/Contents/MacOS/<Executable>_orig.
 * Reads install metadata from Contents/Resources/drover-install.conf and live
 * user settings from <config_dir>/{drover.ini,drover-prefs.conf}, configures
 * DYLD_INSERT_LIBRARIES + Drover/proxy environment variables, appends
 * Chromium flags ONLY for Electron bundles (preserving full Metal GPU), and
 * calls execv() to replace itself in-place with <Executable>_orig.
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

#include <errno.h>
#include <limits.h>
#include <pwd.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <mach-o/dyld.h>
#endif

/* Unstrippable marker used by SigningManager/CLI to distinguish this launcher
 * from stock Discord so <exe>_orig is never overwritten by the launcher. */
__attribute__((used))
static const char DROVER_LAUNCHER_MARKER[] = "discord-drover-macos-launcher-v1";
static const char *volatile g_marker_anchor = DROVER_LAUNCHER_MARKER;

#define DROVER_MAX_CONF_BYTES 65535u
#define DROVER_MAX_LOG_BYTES  (2u * 1024u * 1024u)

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

typedef struct {
    char profile_key[256];
    char signing_identity[256];
    char config_dir[PATH_MAX];
} drover_install_conf_t;

typedef struct {
    bool packet_enabled;
    bool debug_enabled;
} drover_prefs_t;

/* ------------------------------------------------------------------------- */
/* Pure ASCII & Memory Helpers                                               */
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

static void sanitize_profile_key(const char *src, char *dst, size_t dst_size) {
    if (dst == NULL || dst_size < 2u) {
        return;
    }
    char tmp[256];
    size_t out = 0;
    if (src != NULL) {
        for (const unsigned char *p = (const unsigned char *)src;
             *p != '\0' && out + 1u < sizeof(tmp);
             p++) {
            if (*p == ' ') {
                continue;
            }
            if (ascii_isalnum(*p) || *p == '_' || *p == '-') {
                tmp[out++] = (char)*p;
            } else {
                tmp[out++] = '-';
            }
        }
    }
    tmp[out] = '\0';

    const char *b = tmp;
    const char *e = tmp + out;
    while (b < e && (*b == '-' || *b == '.' || *b == '_')) {
        b++;
    }
    while (e > b && (e[-1] == '-' || e[-1] == '.' || e[-1] == '_')) {
        e--;
    }
    size_t clean_len = (size_t)(e - b);
    if (clean_len == 0) {
        snprintf(dst, dst_size, "Discord");
        return;
    }
    if (clean_len >= dst_size) {
        clean_len = dst_size - 1u;
    }
    memcpy(dst, b, clean_len);
    dst[clean_len] = '\0';
}

/* ------------------------------------------------------------------------- */
/* Proxy URL & Config File Parsers (Parity with DroverShim.c / Options.pas)  */
/* ------------------------------------------------------------------------- */

static bool parse_port_span(const char *begin, const char *end, uint16_t *port_out) {
    size_t len = (size_t)(end - begin);
    if (len == 0 || len > 5u) {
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

static bool parse_proxy_url(const char *url, drover_proxy_config_t *out) {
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

    while (end > begin && end[-1] == '/') {
        end--;
    }
    if (begin == end) {
        return false;
    }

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

    const char *host_b = NULL;
    const char *host_e = NULL;
    const char *port_b = NULL;

    if (*hostport_b == '[') {
        const char *close_br = NULL;
        for (const char *p = hostport_b + 1; p < hostport_e; p++) {
            if (*p == ']') {
                close_br = p;
                break;
            }
            if (ascii_isspace((uint8_t)*p) || *p == '/') {
                return false;
            }
        }
        if (close_br == NULL || close_br == hostport_b + 1 ||
            close_br + 2 >= hostport_e || close_br[1] != ':') {
            return false;
        }
        host_b = hostport_b;
        host_e = close_br + 1;
        port_b = close_br + 2;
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

static char *read_text_file(const char *path, size_t *out_len) {
    if (out_len != NULL) {
        *out_len = 0;
    }
    FILE *fp = fopen(path, "rb");
    if (fp == NULL) {
        return NULL;
    }
    char *buf = (char *)malloc(DROVER_MAX_CONF_BYTES + 1u);
    if (buf == NULL) {
        fclose(fp);
        return NULL;
    }
    size_t nread = fread(buf, 1u, DROVER_MAX_CONF_BYTES, fp);
    fclose(fp);
    buf[nread] = '\0';
    if (out_len != NULL) {
        *out_len = nread;
    }
    return buf;
}

static void parse_drover_ini(const char *path, drover_proxy_config_t *out) {
    memset(out, 0, sizeof(*out));
    out->mode = DROVER_PROXY_DIRECT;

    size_t file_len = 0;
    char *text = read_text_file(path, &file_len);
    if (text == NULL) {
        return;
    }

    const char *p = text;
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
        (void)parse_proxy_url(val_copy, out);
        secure_zero(val_copy, sizeof(val_copy));
    }

    secure_zero(text, file_len);
    free(text);
}

static void parse_install_conf(const char *path, drover_install_conf_t *out) {
    memset(out, 0, sizeof(*out));

    char *text = read_text_file(path, NULL);
    if (text == NULL) {
        return;
    }

    const char *p = text;
    if ((uint8_t)p[0] == 0xEFu && (uint8_t)p[1] == 0xBBu && (uint8_t)p[2] == 0xBFu) {
        p += 3;
    }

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
        const char *val_b = eq + 1;
        const char *val_e = line_e;
        trim_span(&val_b, &val_e);

        size_t key_len = (size_t)(key_e - key_b);
        size_t val_len = (size_t)(val_e - val_b);

        if (ascii_eq_ci_mem(key_b, key_len, "profile_key")) {
            if (val_len > 0 && val_len < sizeof(out->profile_key)) {
                memcpy(out->profile_key, val_b, val_len);
                out->profile_key[val_len] = '\0';
            }
        } else if (ascii_eq_ci_mem(key_b, key_len, "signing_identity")) {
            if (val_len > 0 && val_len < sizeof(out->signing_identity)) {
                memcpy(out->signing_identity, val_b, val_len);
                out->signing_identity[val_len] = '\0';
            }
        } else if (ascii_eq_ci_mem(key_b, key_len, "config_dir")) {
            if (val_len > 0 && val_len < sizeof(out->config_dir)) {
                memcpy(out->config_dir, val_b, val_len);
                out->config_dir[val_len] = '\0';
            }
        }
    }

    free(text);
}

static bool parse_bool_span(const char *b, const char *e, bool default_val) {
    size_t len = (size_t)(e - b);
    if (len == 0) {
        return default_val;
    }
    if (ascii_eq_ci_mem(b, len, "0") ||
        ascii_eq_ci_mem(b, len, "false") ||
        ascii_eq_ci_mem(b, len, "no") ||
        ascii_eq_ci_mem(b, len, "off")) {
        return false;
    }
    if (ascii_eq_ci_mem(b, len, "1") ||
        ascii_eq_ci_mem(b, len, "true") ||
        ascii_eq_ci_mem(b, len, "yes") ||
        ascii_eq_ci_mem(b, len, "on")) {
        return true;
    }
    return default_val;
}

static void parse_drover_prefs(const char *path, drover_prefs_t *out) {
    out->packet_enabled = true;
    out->debug_enabled = false;

    char *text = read_text_file(path, NULL);
    if (text == NULL) {
        return;
    }

    const char *p = text;
    if ((uint8_t)p[0] == 0xEFu && (uint8_t)p[1] == 0xBBu && (uint8_t)p[2] == 0xBFu) {
        p += 3;
    }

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
        const char *val_b = eq + 1;
        const char *val_e = line_e;
        trim_span(&val_b, &val_e);

        size_t key_len = (size_t)(key_e - key_b);
        if (ascii_eq_ci_mem(key_b, key_len, "packet_enabled")) {
            out->packet_enabled = parse_bool_span(val_b, val_e, true);
        } else if (ascii_eq_ci_mem(key_b, key_len, "debug")) {
            out->debug_enabled = parse_bool_span(val_b, val_e, false);
        }
    }

    free(text);
}

/* ------------------------------------------------------------------------- */
/* Path, Directory, and Env Helpers                                          */
/* ------------------------------------------------------------------------- */

static bool split_parent_and_base(
    const char *path,
    char *parent_out,
    size_t parent_cap,
    char *base_out,
    size_t base_cap
) {
    const char *slash = strrchr(path, '/');
    if (slash == NULL || slash == path || slash[1] == '\0') {
        return false;
    }
    size_t parent_len = (size_t)(slash - path);
    size_t base_len = strlen(slash + 1);
    if (parent_len >= parent_cap || base_len >= base_cap) {
        return false;
    }
    memcpy(parent_out, path, parent_len);
    parent_out[parent_len] = '\0';
    memcpy(base_out, slash + 1, base_len + 1u);
    return true;
}

static bool get_parent_dir(const char *path, char *parent_out, size_t parent_cap) {
    const char *slash = strrchr(path, '/');
    if (slash == NULL || slash == path) {
        return false;
    }
    size_t parent_len = (size_t)(slash - path);
    if (parent_len >= parent_cap) {
        return false;
    }
    memcpy(parent_out, path, parent_len);
    parent_out[parent_len] = '\0';
    return true;
}

static void mkdir_p(const char *dir_path, mode_t mode) {
    if (dir_path == NULL || dir_path[0] == '\0') {
        return;
    }
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof(tmp), "%s", dir_path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) {
        return;
    }

    size_t len = (size_t)n;
    while (len > 1u && tmp[len - 1u] == '/') {
        tmp[--len] = '\0';
    }

    for (char *p = tmp + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, mode);
            *p = '/';
        }
    }
    (void)mkdir(tmp, mode);
}

static bool dir_is_writable(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return false;
    }
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) {
        return false;
    }
    return access(path, W_OK | X_OK) == 0;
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

static bool format_http_env_proxy(
    const drover_proxy_config_t *proxy,
    char *out,
    size_t out_cap
) {
    if (!proxy->is_specified || proxy->host[0] == '\0' || proxy->port == 0) {
        return false;
    }
    if (proxy->mode == DROVER_PROXY_HTTP && proxy->has_auth) {
        char enc_user[1536];
        char enc_pass[1536];
        enc_user[0] = '\0';
        enc_pass[0] = '\0';
        if (percent_encode_userinfo(proxy->login, enc_user, sizeof(enc_user)) == 0 ||
            percent_encode_userinfo(proxy->password, enc_pass, sizeof(enc_pass)) == 0) {
            secure_zero(enc_user, sizeof(enc_user));
            secure_zero(enc_pass, sizeof(enc_pass));
            return false;
        }
        int n = snprintf(
            out, out_cap, "http://%s:%s@%s:%u",
            enc_user, enc_pass, proxy->host, (unsigned)proxy->port
        );
        secure_zero(enc_user, sizeof(enc_user));
        secure_zero(enc_pass, sizeof(enc_pass));
        return n > 0 && (size_t)n < out_cap;
    }
    int n = snprintf(out, out_cap, "http://%s:%u", proxy->host, (unsigned)proxy->port);
    return n > 0 && (size_t)n < out_cap;
}

static bool resolve_self_executable(const char *argv0, char out_path[PATH_MAX]) {
    char raw[PATH_MAX];
    raw[0] = '\0';

#if defined(__APPLE__)
    uint32_t size = (uint32_t)sizeof(raw);
    if (_NSGetExecutablePath(raw, &size) == 0) {
        if (realpath(raw, out_path) != NULL) {
            return true;
        }
        int n = snprintf(out_path, PATH_MAX, "%s", raw);
        return n > 0 && (size_t)n < PATH_MAX;
    }
    char *heap_raw = (char *)malloc((size_t)size + 1u);
    if (heap_raw != NULL) {
        bool ok = false;
        if (_NSGetExecutablePath(heap_raw, &size) == 0) {
            if (realpath(heap_raw, out_path) != NULL) {
                ok = true;
            } else {
                int n = snprintf(out_path, PATH_MAX, "%s", heap_raw);
                ok = (n > 0 && (size_t)n < PATH_MAX);
            }
        }
        free(heap_raw);
        if (ok) {
            return true;
        }
    }
#endif

    if (argv0 != NULL && argv0[0] != '\0') {
        if (realpath(argv0, out_path) != NULL) {
            return true;
        }
        int n = snprintf(out_path, PATH_MAX, "%s", argv0);
        return n > 0 && (size_t)n < PATH_MAX;
    }
    return false;
}

static bool resolve_home_dir(char out[PATH_MAX]) {
    const char *env_home = getenv("HOME");
    if (env_home != NULL && env_home[0] != '\0') {
        int n = snprintf(out, PATH_MAX, "%s", env_home);
        return n > 0 && (size_t)n < PATH_MAX;
    }
    struct passwd *pw = getpwuid(getuid());
    if (pw != NULL && pw->pw_dir != NULL && pw->pw_dir[0] != '\0') {
        int n = snprintf(out, PATH_MAX, "%s", pw->pw_dir);
        return n > 0 && (size_t)n < PATH_MAX;
    }
    return false;
}

static bool arg_matches_flag(const char *arg, const char *flag_name) {
    if (arg == NULL) {
        return false;
    }
    size_t len = strlen(flag_name);
    return strncmp(arg, flag_name, len) == 0 && (arg[len] == '\0' || arg[len] == '=');
}

/* ------------------------------------------------------------------------- */
/* Entry Point                                                               */
/* ------------------------------------------------------------------------- */

int main(int argc, char **argv) {
    if (g_marker_anchor == NULL || g_marker_anchor[0] == '\0') {
        return 1;
    }

    char self_path[PATH_MAX];
    if (!resolve_self_executable((argc > 0) ? argv[0] : NULL, self_path)) {
        fprintf(stderr, "Discord Drover launcher: failed to resolve executable path.\n");
        return 1;
    }

    char macos_dir[PATH_MAX];
    char exe_name[256];
    char contents_dir[PATH_MAX];
    char app_dir[PATH_MAX];

    if (!split_parent_and_base(
            self_path, macos_dir, sizeof(macos_dir), exe_name, sizeof(exe_name)) ||
        !get_parent_dir(macos_dir, contents_dir, sizeof(contents_dir)) ||
        !get_parent_dir(contents_dir, app_dir, sizeof(app_dir))) {
        fprintf(
            stderr,
            "Discord Drover launcher: unexpected bundle layout for %s.\n",
            self_path
        );
        return 1;
    }

    char orig_path[PATH_MAX];
    char dylib_path[PATH_MAX];
    char install_conf_path[PATH_MAX];
    char electron_fw_path[PATH_MAX];

    int n1 = snprintf(orig_path, sizeof(orig_path), "%s/%s_orig", macos_dir, exe_name);
    int n2 = snprintf(
        dylib_path, sizeof(dylib_path), "%s/Frameworks/libdrover.dylib", contents_dir
    );
    int n3 = snprintf(
        install_conf_path, sizeof(install_conf_path),
        "%s/Resources/drover-install.conf", contents_dir
    );
    int n4 = snprintf(
        electron_fw_path, sizeof(electron_fw_path),
        "%s/Frameworks/Electron Framework.framework", contents_dir
    );
    if (n1 <= 0 || (size_t)n1 >= sizeof(orig_path) ||
        n2 <= 0 || (size_t)n2 >= sizeof(dylib_path) ||
        n3 <= 0 || (size_t)n3 >= sizeof(install_conf_path) ||
        n4 <= 0 || (size_t)n4 >= sizeof(electron_fw_path)) {
        fprintf(stderr, "Discord Drover launcher: bundle path exceeds PATH_MAX.\n");
        return 1;
    }

    if (access(orig_path, X_OK) != 0) {
        fprintf(
            stderr,
            "Discord Drover launcher: original executable not found or not executable: %s (%s)\n",
            orig_path,
            strerror(errno)
        );
        return 1;
    }

    drover_install_conf_t install_conf;
    parse_install_conf(install_conf_path, &install_conf);

    char profile_key[256];
    if (install_conf.profile_key[0] != '\0') {
        sanitize_profile_key(install_conf.profile_key, profile_key, sizeof(profile_key));
    } else {
        sanitize_profile_key(exe_name, profile_key, sizeof(profile_key));
    }

    char config_dir[PATH_MAX];
    config_dir[0] = '\0';
    const char *env_config_dir = getenv("DROVER_CONFIG_DIR");
    if (env_config_dir != NULL && env_config_dir[0] != '\0') {
        normalize_dir_path(env_config_dir, config_dir, sizeof(config_dir));
    } else if (install_conf.config_dir[0] != '\0') {
        normalize_dir_path(install_conf.config_dir, config_dir, sizeof(config_dir));
        if (config_dir[0] != '\0' && !dir_is_writable(config_dir)) {
            mkdir_p(config_dir, 0700);
            if (!dir_is_writable(config_dir)) {
                config_dir[0] = '\0';
            }
        }
    }
    if (config_dir[0] == '\0') {
        char home_dir[PATH_MAX];
        if (resolve_home_dir(home_dir)) {
            char default_cfg[PATH_MAX];
            int cn = snprintf(
                default_cfg, sizeof(default_cfg),
                "%s/Library/Application Support/Discord Drover",
                home_dir
            );
            if (cn > 0 && (size_t)cn < sizeof(default_cfg)) {
                normalize_dir_path(default_cfg, config_dir, sizeof(config_dir));
            }
        }
    }

    drover_proxy_config_t proxy;
    memset(&proxy, 0, sizeof(proxy));
    proxy.mode = DROVER_PROXY_DIRECT;

    drover_prefs_t prefs;
    prefs.packet_enabled = true;
    prefs.debug_enabled = false;

    char user_data_dir[PATH_MAX];
    user_data_dir[0] = '\0';
    const char *existing_user_data = getenv("DISCORD_USER_DATA_DIR");
    bool has_existing_user_data = (existing_user_data != NULL && existing_user_data[0] != '\0');
    if (has_existing_user_data) {
        normalize_dir_path(existing_user_data, user_data_dir, sizeof(user_data_dir));
    }

    if (config_dir[0] != '\0') {
        char ini_path[PATH_MAX];
        int in = snprintf(ini_path, sizeof(ini_path), "%s/drover.ini", config_dir);
        if (in > 0 && (size_t)in < sizeof(ini_path)) {
            parse_drover_ini(ini_path, &proxy);
        }

        char prefs_path[PATH_MAX];
        int pn = snprintf(prefs_path, sizeof(prefs_path), "%s/drover-prefs.conf", config_dir);
        if (pn > 0 && (size_t)pn < sizeof(prefs_path)) {
            parse_drover_prefs(prefs_path, &prefs);
        }

        if (user_data_dir[0] == '\0') {
            int un = snprintf(
                user_data_dir, sizeof(user_data_dir),
                "%s/UserData/%s", config_dir, profile_key
            );
            if (un <= 0 || (size_t)un >= sizeof(user_data_dir)) {
                user_data_dir[0] = '\0';
            }
        }

        char ent_path[PATH_MAX];
        int en = snprintf(
            ent_path, sizeof(ent_path),
            "%s/Entitlements/drover-full.plist", config_dir
        );
        if (en > 0 && (size_t)en < sizeof(ent_path) && access(ent_path, R_OK) == 0) {
            (void)setenv("DROVER_ENTITLEMENTS_PATH", ent_path, 1);
        }

        (void)setenv("DROVER_CONFIG_DIR", config_dir, 1);
    }

    if (user_data_dir[0] != '\0') {
        mkdir_p(user_data_dir, 0700);
        if (!has_existing_user_data) {
            if (dir_is_writable(user_data_dir)) {
                (void)setenv("DISCORD_USER_DATA_DIR", user_data_dir, 1);
            } else {
                user_data_dir[0] = '\0';
            }
        }
    }

    /* Configure DYLD_INSERT_LIBRARIES without duplicating dylib_path. */
    bool shim_available = (access(dylib_path, R_OK) == 0);
    if (shim_available) {
        const char *existing_dyld = getenv("DYLD_INSERT_LIBRARIES");
        if (existing_dyld == NULL || existing_dyld[0] == '\0') {
            (void)setenv("DYLD_INSERT_LIBRARIES", dylib_path, 1);
        } else if (!colon_list_contains(existing_dyld, dylib_path)) {
            size_t dlen = strlen(dylib_path);
            size_t elen = strlen(existing_dyld);
            char *joined = (char *)malloc(dlen + 1u + elen + 1u);
            if (joined != NULL) {
                memcpy(joined, dylib_path, dlen);
                joined[dlen] = ':';
                memcpy(joined + dlen + 1u, existing_dyld, elen + 1u);
                (void)setenv("DYLD_INSERT_LIBRARIES", joined, 1);
                free(joined);
            }
        }
    } else if (proxy.is_specified && proxy.mode == DROVER_PROXY_SOCKS5) {
        fprintf(
            stderr,
            "Discord Drover launcher: %s is missing; falling back from SOCKS5 to Direct mode.\n",
            dylib_path
        );
        proxy.is_specified = false;
        proxy.mode = DROVER_PROXY_DIRECT;
    }

    (void)setenv("DROVER_MANAGED_ROOT", app_dir, 1);
    if (install_conf.signing_identity[0] != '\0') {
        (void)setenv("DROVER_SIGNING_IDENTITY", install_conf.signing_identity, 1);
    }

    if (!prefs.packet_enabled) {
        const char *existing_pkt = getenv("DROVER_PACKET_PATH");
        if (existing_pkt == NULL || existing_pkt[0] == '\0') {
            (void)setenv("DROVER_PACKET_PATH", "NONE", 1);
        }
    }
    if (prefs.debug_enabled) {
        const char *existing_dbg = getenv("DROVER_DEBUG");
        bool dbg_empty = (existing_dbg == NULL || existing_dbg[0] == '\0');
        bool dbg_disabled = (existing_dbg != NULL && strcmp(existing_dbg, "0") == 0);
        if (dbg_empty) {
            (void)setenv("DROVER_DEBUG", "1", 1);
        }
        if (!dbg_disabled && config_dir[0] != '\0') {
            const char *existing_log = getenv("DROVER_LOG_FILE");
            if (existing_log == NULL || existing_log[0] == '\0') {
                mkdir_p(config_dir, 0700);
                char log_path[PATH_MAX];
                int ln = snprintf(
                    log_path, sizeof(log_path),
                    "%s/drover-shim.log", config_dir
                );
                if (ln > 0 && (size_t)ln < sizeof(log_path)) {
                    struct stat lst;
                    if (lstat(log_path, &lst) == 0 &&
                        S_ISREG(lst.st_mode) &&
                        lst.st_size > (off_t)DROVER_MAX_LOG_BYTES) {
                        (void)truncate(log_path, 0);
                    }
                    (void)setenv("DROVER_LOG_FILE", log_path, 1);
                }
            }
        }
    }

    if (proxy.is_specified &&
        (proxy.mode == DROVER_PROXY_HTTP || proxy.mode == DROVER_PROXY_SOCKS5)) {
        char env_proxy[4096];
        if (format_http_env_proxy(&proxy, env_proxy, sizeof(env_proxy))) {
            (void)setenv("http_proxy", env_proxy, 1);
            (void)setenv("https_proxy", env_proxy, 1);
            (void)setenv("HTTP_PROXY", env_proxy, 1);
            (void)setenv("HTTPS_PROXY", env_proxy, 1);
            secure_zero(env_proxy, sizeof(env_proxy));
        }
        (void)unsetenv("no_proxy");
        (void)unsetenv("NO_PROXY");
    } else {
        (void)unsetenv("http_proxy");
        (void)unsetenv("https_proxy");
        (void)unsetenv("HTTP_PROXY");
        (void)unsetenv("HTTPS_PROXY");
    }

    /* Detect Electron vs Phoenix/Native via Electron Framework.framework. */
    struct stat fw_st;
    bool is_electron = (stat(electron_fw_path, &fw_st) == 0 && S_ISDIR(fw_st.st_mode));

    /* Find optional "--" separator and check for existing Chromium flags. */
    int dashdash_idx = argc;
    bool has_user_data_arg = false;
    bool has_proxy_arg = false;
    for (int i = 1; i < argc; i++) {
        if (argv[i] == NULL) {
            continue;
        }
        if (strcmp(argv[i], "--") == 0) {
            dashdash_idx = i;
            break;
        }
        if (arg_matches_flag(argv[i], "--user-data-dir")) {
            has_user_data_arg = true;
        } else if (arg_matches_flag(argv[i], "--proxy-server")) {
            has_proxy_arg = true;
        }
    }

    char arg_user_data[PATH_MAX + 32];
    char arg_proxy_server[768];
    arg_user_data[0] = '\0';
    arg_proxy_server[0] = '\0';

    if (is_electron) {
        if (!has_user_data_arg && user_data_dir[0] != '\0') {
            int un = snprintf(
                arg_user_data, sizeof(arg_user_data),
                "--user-data-dir=%s", user_data_dir
            );
            if (un <= 0 || (size_t)un >= sizeof(arg_user_data)) {
                arg_user_data[0] = '\0';
            }
        }
        if (!has_proxy_arg && proxy.is_specified &&
            (proxy.mode == DROVER_PROXY_HTTP || proxy.mode == DROVER_PROXY_SOCKS5)) {
            /* Always pass http:// to Chromium for both HTTP and SOCKS5 so Chromium emits
             * HTTP CONNECT and DroverShim translates it (enabling RFC 1929 SOCKS5 auth
             * and remote DNS, which Chromium's native SOCKS5 client does not support). */
            int pn = snprintf(
                arg_proxy_server, sizeof(arg_proxy_server),
                "--proxy-server=http://%s:%u",
                proxy.host, (unsigned)proxy.port
            );
            if (pn <= 0 || (size_t)pn >= sizeof(arg_proxy_server)) {
                arg_proxy_server[0] = '\0';
            }
        }
    }

    secure_zero(&proxy, sizeof(proxy));

    size_t max_argv = (argc > 0 ? (size_t)argc : 1u) + 4u;
    char **new_argv = (char **)calloc(max_argv, sizeof(char *));
    if (new_argv == NULL) {
        fprintf(stderr, "Discord Drover launcher: out of memory.\n");
        return 1;
    }

    size_t out_idx = 0;
    new_argv[out_idx++] = (argc > 0 && argv[0] != NULL) ? argv[0] : orig_path;
    for (int i = 1; i < dashdash_idx; i++) {
        new_argv[out_idx++] = argv[i];
    }
    if (arg_user_data[0] != '\0') {
        new_argv[out_idx++] = arg_user_data;
    }
    if (arg_proxy_server[0] != '\0') {
        new_argv[out_idx++] = arg_proxy_server;
    }
    for (int i = dashdash_idx; i < argc; i++) {
        new_argv[out_idx++] = argv[i];
    }
    new_argv[out_idx] = NULL;

    execv(orig_path, new_argv);

    int exec_err = errno;
    free(new_argv);
    fprintf(
        stderr,
        "Discord Drover launcher: execv(%s) failed: %s\n",
        orig_path,
        strerror(exec_err)
    );
    return 1;
}
