#ifndef DROVER_SHIM_H
#define DROVER_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

#define DROVER_SHIM_VERSION_MAJOR 1
#define DROVER_SHIM_VERSION_MINOR 0
#define DROVER_SHIM_VERSION_PATCH 0

/*
 * libdrover.dylib / libDroverShim.dylib operates via macOS dyld interposition
 * (__DATA,__interpose) when injected with DYLD_INSERT_LIBRARIES and does not
 * require callers to invoke any exported symbols at runtime.
 *
 * Define DROVER_SHIM_TESTING to expose the pure parsing, encoding, and
 * protocol framing helpers for portable unit tests.
 */
#ifdef DROVER_SHIM_TESTING

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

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

bool drover_parse_proxy_url(const char *url, drover_proxy_config_t *out);
void drover_parse_ini_buffer(const char *ini_text, drover_proxy_config_t *out);
char *drover_base64_encode(const uint8_t *data, size_t len, size_t *out_len);
bool drover_has_proxy_auth_header_ci(const uint8_t *buf, size_t len);
uint8_t *drover_build_http_auth_request(
    const drover_proxy_config_t *cfg,
    const uint8_t *request,
    size_t request_len,
    size_t *out_len
);
bool drover_parse_connect_target(
    const uint8_t *buf,
    size_t len,
    char *host_out,
    size_t host_out_size,
    uint16_t *port_out,
    bool *is_ipv6_bracketed_out
);
size_t drover_build_socks5_connect_packet(
    const char *host,
    uint16_t port,
    bool is_ipv6_bracketed,
    uint8_t *out_buf,
    size_t out_cap
);
bool drover_is_udp_discovery_header(
    const uint8_t *prefix,
    size_t prefix_len,
    size_t total_len,
    bool strict
);

#endif /* DROVER_SHIM_TESTING */

#ifdef __cplusplus
}
#endif

#endif /* DROVER_SHIM_H */
