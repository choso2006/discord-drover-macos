#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <CFNetwork/CFNetwork.h>
#include <SystemConfiguration/SystemConfiguration.h>
#endif

#define FAIL(message)                                                           \
    do {                                                                        \
        fprintf(stderr, "::error title=Shim harness assertion::%s\n", message); \
        return 1;                                                               \
    } while (0)

#define CHECK(condition, message) \
    do {                          \
        if (!(condition)) {       \
            FAIL(message);        \
        }                         \
    } while (0)

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void sleep_ms(int ms) {
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) != 0 && errno == EINTR) {
    }
}

static void set_receive_timeout(int socket_fd, int seconds) {
    struct timeval timeout = { .tv_sec = seconds, .tv_usec = 0 };
    setsockopt(socket_fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
}

static int make_udp_receiver(struct sockaddr_in *address) {
    int receiver = socket(AF_INET, SOCK_DGRAM, 0);
    if (receiver < 0) {
        return -1;
    }
    set_receive_timeout(receiver, 3);
    memset(address, 0, sizeof(*address));
    address->sin_family = AF_INET;
    address->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(receiver, (const struct sockaddr *)address, sizeof(*address)) != 0) {
        close(receiver);
        return -1;
    }
    socklen_t length = sizeof(*address);
    if (getsockname(receiver, (struct sockaddr *)address, &length) != 0) {
        close(receiver);
        return -1;
    }
    return receiver;
}

static int make_tcp_listener(struct sockaddr_in *address) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) {
        return -1;
    }
    int enabled = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled));
    memset(address, 0, sizeof(*address));
    address->sin_family = AF_INET;
    address->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listener, (const struct sockaddr *)address, sizeof(*address)) != 0 ||
        listen(listener, 4) != 0) {
        close(listener);
        return -1;
    }
    socklen_t length = sizeof(*address);
    if (getsockname(listener, (struct sockaddr *)address, &length) != 0) {
        close(listener);
        return -1;
    }
    return listener;
}

static int connect_tcp_client(const struct sockaddr_in *address) {
    int client = socket(AF_INET, SOCK_STREAM, 0);
    if (client < 0) {
        return -1;
    }
    if (connect(client, (const struct sockaddr *)address, sizeof(*address)) != 0) {
        close(client);
        return -1;
    }
    return client;
}

static void fill_discovery_packet(unsigned char out[74], unsigned char fill_byte) {
    memset(out, fill_byte, 74);
    out[0] = 0x00;
    out[1] = 0x01;
    out[2] = 0x00;
    out[3] = 0x46;
}

static bool write_file_bytes(const char *path, const void *data, size_t len) {
    FILE *fp = fopen(path, "wb");
    if (fp == NULL) {
        return false;
    }
    bool ok = (len == 0) || (fwrite(data, 1, len, fp) == len);
    if (fclose(fp) != 0) {
        ok = false;
    }
    return ok;
}

static bool read_exact(int socket_fd, unsigned char *buffer, size_t length) {
    while (length > 0) {
        ssize_t received = recv(socket_fd, buffer, length, 0);
        if (received < 0 && errno == EINTR) {
            continue;
        }
        if (received <= 0) {
            return false;
        }
        buffer += received;
        length -= (size_t)received;
    }
    return true;
}

static bool read_exact_fd(int fd, unsigned char *buffer, size_t length) {
    while (length > 0) {
        ssize_t received = read(fd, buffer, length);
        if (received < 0 && errno == EINTR) {
            continue;
        }
        if (received <= 0) {
            return false;
        }
        buffer += received;
        length -= (size_t)received;
    }
    return true;
}

static bool read_exact_nonblock(int socket_fd, unsigned char *buffer, size_t length) {
    int64_t deadline = monotonic_ms() + 5000;
    while (length > 0) {
        ssize_t received = recv(socket_fd, buffer, length, 0);
        if (received > 0) {
            buffer += received;
            length -= (size_t)received;
            continue;
        }
        if (received == 0) {
            return false;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
            return false;
        }
        int64_t remaining = deadline - monotonic_ms();
        if (remaining <= 0) {
            return false;
        }
        struct pollfd pfd = { .fd = socket_fd, .events = POLLIN };
        int pr = poll(&pfd, 1, (int)remaining);
        if (pr <= 0) {
            if (pr < 0 && errno == EINTR) {
                continue;
            }
            return false;
        }
    }
    return true;
}

static bool send_exact(int socket_fd, const void *data, size_t length) {
    const unsigned char *ptr = (const unsigned char *)data;
    while (length > 0) {
        ssize_t sent = send(socket_fd, ptr, length, 0);
        if (sent < 0 && errno == EINTR) {
            continue;
        }
        if (sent <= 0) {
            return false;
        }
        ptr += sent;
        length -= (size_t)sent;
    }
    return true;
}

static bool read_until_double_crlf(int socket_fd, char *buffer, size_t capacity, size_t *out_len) {
    size_t total = 0;
    while (total + 1 < capacity) {
        ssize_t n = recv(socket_fd, buffer + total, capacity - 1 - total, 0);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            break;
        }
        total += (size_t)n;
        buffer[total] = '\0';
        if (strstr(buffer, "\r\n\r\n") != NULL) {
            if (out_len != NULL) {
                *out_len = total;
            }
            return true;
        }
    }
    if (out_len != NULL) {
        *out_len = total;
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* UDP Tests                                                                  */
/* -------------------------------------------------------------------------- */

static int test_udp_suite(void) {
    const char *config_dir = getenv("DROVER_CONFIG_DIR");
    CHECK(config_dir != NULL && config_dir[0] != '\0', "DROVER_CONFIG_DIR is not set.");

    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "Could not create UDP receiver.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "Could not create UDP sender.");

    unsigned char received[256];
    ssize_t length;

    /* 1. Non-discovery 20-byte UDP datagram FIRST: no prelude, does not burn trigger. */
    const char non_discovery[] = "hello-not-discovery!";
    const size_t non_discovery_len = sizeof(non_discovery) - 1;
    CHECK(non_discovery_len == 20, "Non-discovery test buffer length mismatch.");
    CHECK(sendto(sender, non_discovery, non_discovery_len, 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)non_discovery_len,
          "Non-discovery UDP send failed.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)non_discovery_len &&
              memcmp(received, non_discovery, non_discovery_len) == 0,
          "Non-discovery 20-byte datagram triggered prelude or was corrupted.");

    /* 2. 74-byte UDP datagram with non-Discord header under default strict mode: no prelude, does not burn trigger. */
    unsigned char non_magic_74[74];
    memset(non_magic_74, 0xCC, sizeof(non_magic_74));
    non_magic_74[0] = 0xDE;
    non_magic_74[1] = 0xAD;
    non_magic_74[2] = 0xBE;
    non_magic_74[3] = 0xEF;
    CHECK(sendto(sender, non_magic_74, sizeof(non_magic_74), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(non_magic_74),
          "Non-magic 74-byte UDP send failed.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(non_magic_74) &&
              memcmp(received, non_magic_74, sizeof(non_magic_74)) == 0,
          "Non-magic 74-byte datagram should not trigger prelude under strict mode.");

    /* 3. Real 74-byte Discord IP Discovery datagram triggers prelude + ~50ms pause + original. */
    unsigned char discovery1[74];
    fill_discovery_packet(discovery1, 0x4A);
    int64_t t0 = monotonic_ms();
    CHECK(sendto(sender, discovery1, sizeof(discovery1), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery1),
          "First Discord IP Discovery sendto failed.");
    int64_t elapsed1 = monotonic_ms() - t0;
    CHECK(elapsed1 >= 35, "Expected >=35ms prelude pause (~50ms) during discovery sendto.");

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 11 && memcmp(received, "packet-test", 11) == 0,
          "Optional drover-packet.bin payload was not injected first.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00, "UDP 0x00 prelude byte was not injected.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01, "UDP 0x01 prelude byte was not injected.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery1) &&
              memcmp(received, discovery1, sizeof(discovery1)) == 0,
          "Original 74-byte discovery datagram did not follow the prelude unchanged.");

    /* 4. Second 74-byte discovery datagram on SAME socket does NOT re-trigger prelude. */
    unsigned char discovery2[74];
    fill_discovery_packet(discovery2, 0x77);
    CHECK(sendto(sender, discovery2, sizeof(discovery2), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery2),
          "Second discovery sendto on same socket failed.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery2) &&
              memcmp(received, discovery2, sizeof(discovery2)) == 0,
          "Subsequent discovery datagram on same socket unexpectedly re-triggered prelude.");

    /* 5. Swap drover-packet.bin live on disk, close socket & open new socket (fd reuse!),
          send 74-byte discovery via sendmsg() with scattered iovecs splitting the 4-byte magic. */
    char packet_path[1024];
    int path_len = snprintf(packet_path, sizeof(packet_path), "%s/drover-packet.bin", config_dir);
    CHECK(path_len > 0 && (size_t)path_len < sizeof(packet_path), "Config path too long.");
    const char updated_packet[] = "reloaded-packet-v2";
    CHECK(write_file_bytes(packet_path, updated_packet, sizeof(updated_packet) - 1),
          "Could not hot-swap drover-packet.bin on disk.");

    int old_fd = sender;
    close(sender);
    int sender2 = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender2 >= 0, "Could not create recycled UDP sender.");
    CHECK(sender2 == old_fd, "Expected closed UDP fd to be reused by next socket() call.");

    unsigned char part0[2] = { 0x00, 0x01 };
    unsigned char part1[2] = { 0x00, 0x46 };
    unsigned char part2[70];
    memset(part2, 0x5B, sizeof(part2));

    unsigned char expected_scattered[74];
    memcpy(expected_scattered, part0, 2);
    memcpy(expected_scattered + 2, part1, 2);
    memcpy(expected_scattered + 4, part2, 70);

    struct iovec iov[3];
    iov[0].iov_base = part0;
    iov[0].iov_len = sizeof(part0);
    iov[1].iov_base = part1;
    iov[1].iov_len = sizeof(part1);
    iov[2].iov_base = part2;
    iov[2].iov_len = sizeof(part2);

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_name = &destination;
    msg.msg_namelen = sizeof(destination);
    msg.msg_iov = iov;
    msg.msg_iovlen = 3;

    int64_t t1 = monotonic_ms();
    CHECK(sendmsg(sender2, &msg, 0) == 74, "Scattered sendmsg discovery failed.");
    int64_t elapsed2 = monotonic_ms() - t1;
    CHECK(elapsed2 >= 35, "Expected >=35ms prelude pause on recycled fd sendmsg.");

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)(sizeof(updated_packet) - 1) &&
              memcmp(received, updated_packet, sizeof(updated_packet) - 1) == 0,
          "Live hot-reloaded drover-packet.bin was not sent on recycled fd.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00, "Recycled fd 0x00 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01, "Recycled fd 0x01 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 74 && memcmp(received, expected_scattered, 74) == 0,
          "Original scattered sendmsg discovery packet was corrupted.");

    close(sender2);

    /* 6. Connected UDP socket (connect() + send()) triggers prelude + ~50ms pause + original. */
    int sender3 = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender3 >= 0, "Could not create connected UDP sender.");
    CHECK(connect(sender3, (const struct sockaddr *)&destination, sizeof(destination)) == 0,
          "Could not connect UDP sender to loopback receiver.");
    unsigned char discovery3[74];
    fill_discovery_packet(discovery3, 0x8E);
    int64_t t2 = monotonic_ms();
    CHECK(send(sender3, discovery3, sizeof(discovery3), 0) == (ssize_t)sizeof(discovery3),
          "Connected UDP discovery send() failed.");
    int64_t elapsed3 = monotonic_ms() - t2;
    CHECK(elapsed3 >= 35, "Expected >=35ms prelude pause on connected UDP send().");

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)(sizeof(updated_packet) - 1) &&
              memcmp(received, updated_packet, sizeof(updated_packet) - 1) == 0,
          "Connected UDP send() did not inject drover-packet.bin first.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00, "Connected UDP send() 0x00 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01, "Connected UDP send() 0x01 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery3) &&
              memcmp(received, discovery3, sizeof(discovery3)) == 0,
          "Connected UDP send() original 74-byte discovery packet did not follow.");

    close(sender3);

    /* 7. Connected UDP socket with write() triggers prelude + ~50ms pause + original. */
    int sender4 = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender4 >= 0, "Could not create connected UDP sender for write().");
    CHECK(connect(sender4, (const struct sockaddr *)&destination, sizeof(destination)) == 0,
          "Could not connect UDP sender for write().");
    unsigned char discovery4[74];
    fill_discovery_packet(discovery4, 0x91);
    int64_t t3 = monotonic_ms();
    CHECK(write(sender4, discovery4, sizeof(discovery4)) == (ssize_t)sizeof(discovery4),
          "Connected UDP discovery write() failed.");
    int64_t elapsed4 = monotonic_ms() - t3;
    CHECK(elapsed4 >= 35, "Expected >=35ms prelude pause on connected UDP write().");

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)(sizeof(updated_packet) - 1) &&
              memcmp(received, updated_packet, sizeof(updated_packet) - 1) == 0,
          "Connected UDP write() did not inject drover-packet.bin first.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00, "Connected UDP write() 0x00 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01, "Connected UDP write() 0x01 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery4) &&
              memcmp(received, discovery4, sizeof(discovery4)) == 0,
          "Connected UDP write() original 74-byte discovery packet did not follow.");
    close(sender4);

    /* 8. Connected UDP socket with scattered writev() triggers prelude + ~50ms pause + original. */
    int sender5 = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender5 >= 0, "Could not create connected UDP sender for writev().");
    CHECK(connect(sender5, (const struct sockaddr *)&destination, sizeof(destination)) == 0,
          "Could not connect UDP sender for writev().");
    unsigned char wp0[2] = { 0x00, 0x01 };
    unsigned char wp1[2] = { 0x00, 0x46 };
    unsigned char wp2[70];
    memset(wp2, 0x92, sizeof(wp2));
    unsigned char expected_writev[74];
    memcpy(expected_writev, wp0, 2);
    memcpy(expected_writev + 2, wp1, 2);
    memcpy(expected_writev + 4, wp2, 70);
    struct iovec wiov[3] = {
        { .iov_base = wp0, .iov_len = sizeof(wp0) },
        { .iov_base = wp1, .iov_len = sizeof(wp1) },
        { .iov_base = wp2, .iov_len = sizeof(wp2) }
    };
    int64_t t4 = monotonic_ms();
    CHECK(writev(sender5, wiov, 3) == 74, "Connected UDP discovery writev() failed.");
    int64_t elapsed5 = monotonic_ms() - t4;
    CHECK(elapsed5 >= 35, "Expected >=35ms prelude pause on connected UDP writev().");

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)(sizeof(updated_packet) - 1) &&
              memcmp(received, updated_packet, sizeof(updated_packet) - 1) == 0,
          "Connected UDP writev() did not inject drover-packet.bin first.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00, "Connected UDP writev() 0x00 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01, "Connected UDP writev() 0x01 prelude missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 74 && memcmp(received, expected_writev, 74) == 0,
          "Connected UDP writev() original 74-byte discovery packet did not follow.");
    close(sender5);
    close(receiver);

    /* 9. AF_INET6 loopback (::1) UDP sendto() triggers prelude (gracefully skipped if IPv6 unavailable). */
    bool ipv6_tested = false;
    int rx6 = socket(AF_INET6, SOCK_DGRAM, 0);
    if (rx6 < 0 && (errno == EAFNOSUPPORT || errno == EPROTONOSUPPORT)) {
        puts("UDP AF_INET6 loopback skipped (IPv6 not supported on host).");
    } else {
        CHECK(rx6 >= 0, "Could not create AF_INET6 UDP receiver.");
        set_receive_timeout(rx6, 3);
        struct sockaddr_in6 addr6;
        memset(&addr6, 0, sizeof(addr6));
        addr6.sin6_family = AF_INET6;
        addr6.sin6_addr = in6addr_loopback;
        if (bind(rx6, (const struct sockaddr *)&addr6, sizeof(addr6)) != 0) {
            int bind_err = errno;
            close(rx6);
            if (bind_err == EAFNOSUPPORT || bind_err == EADDRNOTAVAIL) {
                puts("UDP AF_INET6 loopback skipped (::1 not available on host).");
            } else {
                FAIL("Could not bind AF_INET6 UDP receiver on ::1.");
            }
        } else {
            socklen_t addr6_len = sizeof(addr6);
            CHECK(getsockname(rx6, (struct sockaddr *)&addr6, &addr6_len) == 0,
                  "Could not read bound AF_INET6 UDP port.");
            int tx6 = socket(AF_INET6, SOCK_DGRAM, 0);
            CHECK(tx6 >= 0, "Could not create AF_INET6 UDP sender.");
            unsigned char discovery6[74];
            fill_discovery_packet(discovery6, 0x96);
            int64_t t6 = monotonic_ms();
            CHECK(sendto(tx6, discovery6, sizeof(discovery6), 0,
                         (const struct sockaddr *)&addr6, sizeof(addr6)) ==
                      (ssize_t)sizeof(discovery6),
                  "AF_INET6 UDP discovery sendto() failed.");
            int64_t elapsed6 = monotonic_ms() - t6;
            CHECK(elapsed6 >= 35, "Expected >=35ms prelude pause on AF_INET6 UDP sendto().");

            length = recvfrom(rx6, received, sizeof(received), 0, NULL, NULL);
            CHECK(length == (ssize_t)(sizeof(updated_packet) - 1) &&
                      memcmp(received, updated_packet, sizeof(updated_packet) - 1) == 0,
                  "AF_INET6 UDP did not inject drover-packet.bin first.");
            length = recvfrom(rx6, received, sizeof(received), 0, NULL, NULL);
            CHECK(length == 1 && received[0] == 0x00, "AF_INET6 UDP 0x00 prelude missing.");
            length = recvfrom(rx6, received, sizeof(received), 0, NULL, NULL);
            CHECK(length == 1 && received[0] == 0x01, "AF_INET6 UDP 0x01 prelude missing.");
            length = recvfrom(rx6, received, sizeof(received), 0, NULL, NULL);
            CHECK(length == (ssize_t)sizeof(discovery6) &&
                      memcmp(received, discovery6, sizeof(discovery6)) == 0,
                  "AF_INET6 UDP original 74-byte discovery packet did not follow.");
            close(tx6);
            close(rx6);
            ipv6_tested = true;
        }
    }

    /* 10. AF_UNIX SOCK_DGRAM socketpair with 74-byte discovery magic MUST NOT be modified. */
    int sv[2];
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) == 0, "Could not create AF_UNIX socketpair.");
    set_receive_timeout(sv[1], 3);
    unsigned char unix_payload[74];
    fill_discovery_packet(unix_payload, 0x33);
    CHECK(send(sv[0], unix_payload, sizeof(unix_payload), 0) == (ssize_t)sizeof(unix_payload),
          "AF_UNIX socketpair send failed.");
    length = recv(sv[1], received, sizeof(received), 0);
    CHECK(length == (ssize_t)sizeof(unix_payload) &&
              memcmp(received, unix_payload, sizeof(unix_payload)) == 0,
          "AF_UNIX socketpair datagram was modified by UDP shim.");
    close(sv[0]);
    close(sv[1]);

    /* 11. AF_UNIX SOCK_DGRAM created via socket() + sendto() MUST NOT be modified. */
    char dir_tmpl[] = "/tmp/duxXXXXXX";
    char *unix_dir = mkdtemp(dir_tmpl);
    CHECK(unix_dir != NULL, "Could not create temp dir for AF_UNIX socket test.");
    struct sockaddr_un un_addr;
    memset(&un_addr, 0, sizeof(un_addr));
    un_addr.sun_family = AF_UNIX;
    snprintf(un_addr.sun_path, sizeof(un_addr.sun_path), "%s/s.sock", unix_dir);

    int unix_rx = socket(AF_UNIX, SOCK_DGRAM, 0);
    int unix_tx = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (unix_rx < 0 || unix_tx < 0) {
        if (unix_rx >= 0) close(unix_rx);
        if (unix_tx >= 0) close(unix_tx);
        rmdir(unix_dir);
        FAIL("Could not create AF_UNIX sockets.");
    }
    set_receive_timeout(unix_rx, 3);
    int bind_ok = bind(unix_rx, (const struct sockaddr *)&un_addr, (socklen_t)sizeof(un_addr));
    ssize_t unix_sent = -1;
    ssize_t unix_recv = -1;
    if (bind_ok == 0) {
        unix_sent = sendto(unix_tx, unix_payload, sizeof(unix_payload), 0,
                           (const struct sockaddr *)&un_addr, (socklen_t)sizeof(un_addr));
        unix_recv = recvfrom(unix_rx, received, sizeof(received), 0, NULL, NULL);
    }
    close(unix_tx);
    close(unix_rx);
    unlink(un_addr.sun_path);
    rmdir(unix_dir);

    CHECK(bind_ok == 0, "Could not bind AF_UNIX receiver socket.");
    CHECK(unix_sent == (ssize_t)sizeof(unix_payload), "AF_UNIX sendto failed.");
    CHECK(unix_recv == (ssize_t)sizeof(unix_payload) &&
              memcmp(received, unix_payload, sizeof(unix_payload)) == 0,
          "AF_UNIX socket() datagram was modified by UDP shim.");

    printf("UDP suite passed (elapsed1=%lldms, elapsed2=%lldms, elapsed3=%lldms, elapsed4=%lldms, elapsed5=%lldms, ipv6=%d, fd_reused=%d).\n",
           (long long)elapsed1, (long long)elapsed2, (long long)elapsed3,
           (long long)elapsed4, (long long)elapsed5, ipv6_tested ? 1 : 0, old_fd);
    return 0;
}

static int test_udp_no_packet(void) {
    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "Could not create UDP receiver for no-packet test.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "Could not create UDP sender for no-packet test.");

    unsigned char discovery[74];
    fill_discovery_packet(discovery, 0x61);

    int64_t t0 = monotonic_ms();
    CHECK(sendto(sender, discovery, sizeof(discovery), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery),
          "Discovery sendto failed under DROVER_PACKET_PATH=NONE.");
    int64_t elapsed = monotonic_ms() - t0;
    CHECK(elapsed >= 35, "Expected >=35ms prelude pause under DROVER_PACKET_PATH=NONE.");

    unsigned char received[256];
    ssize_t length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00,
          "DROVER_PACKET_PATH=NONE did not skip packet file (first packet was not 0x00).");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01,
          "DROVER_PACKET_PATH=NONE second packet was not 0x01.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 74 && memcmp(received, discovery, 74) == 0,
          "DROVER_PACKET_PATH=NONE original 74-byte datagram did not follow.");

    close(sender);
    close(receiver);
    printf("UDP DROVER_PACKET_PATH=NONE passed (elapsed=%lldms).\n", (long long)elapsed);
    return 0;
}

static int test_udp_nonstrict(void) {
    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "Could not create UDP receiver for non-strict test.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "Could not create UDP sender for non-strict test.");

    unsigned char payload[74];
    memset(payload, 0x4A, sizeof(payload));

    CHECK(sendto(sender, payload, sizeof(payload), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(payload),
          "Non-strict 74-byte UDP sendto failed.");

    unsigned char received[256];
    ssize_t length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00,
          "DROVER_UDP_STRICT=0 did not trigger 0x00 prelude for non-magic 74-byte datagram.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01,
          "DROVER_UDP_STRICT=0 did not trigger 0x01 prelude.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 74 && memcmp(received, payload, 74) == 0,
          "DROVER_UDP_STRICT=0 original 74-byte datagram did not follow.");

    close(sender);
    close(receiver);
    puts("UDP DROVER_UDP_STRICT=0 passed.");
    return 0;
}

/* -------------------------------------------------------------------------- */
/* HTTP Proxy Auth Tests                                                      */
/* -------------------------------------------------------------------------- */

static int test_http_auth_suite(void) {
    struct sockaddr_in address;
    int listener = make_tcp_listener(&address);
    CHECK(listener >= 0, "Could not create HTTP test TCP listener.");

    /* 1. HTTP CONNECT WITHOUT User-Agent gets Proxy-Authorization inserted right after first CRLF. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "HTTP test 1: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "HTTP test 1: accept failed.");
        set_receive_timeout(server, 3);

        const char request[] =
            "CONNECT discord.com:443 HTTP/1.1\r\n"
            "Host: discord.com:443\r\n\r\n";
        const char expected[] =
            "CONNECT discord.com:443 HTTP/1.1\r\n"
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n"
            "Host: discord.com:443\r\n\r\n";

        CHECK(send(client, request, sizeof(request) - 1, 0) == (ssize_t)(sizeof(request) - 1),
              "HTTP test 1: CONNECT send failed.");
        char received[1024] = { 0 };
        CHECK(read_until_double_crlf(server, received, sizeof(received), NULL),
              "HTTP test 1: did not receive complete CONNECT request.");
        CHECK(strcmp(received, expected) == 0,
              "HTTP test 1: Proxy-Authorization was not inserted cleanly right after first CRLF.");

        close(server);
        close(client);
    }

    /* 2. HTTP CONNECT with existing lowercase proxy-authorization: is NOT duplicated. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "HTTP test 2: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "HTTP test 2: accept failed.");
        set_receive_timeout(server, 3);

        const char request[] =
            "CONNECT discord.com:443 HTTP/1.1\r\n"
            "Host: discord.com:443\r\n"
            "proxy-authorization: Basic YWJjOmRlZg==\r\n\r\n";

        CHECK(send(client, request, sizeof(request) - 1, 0) == (ssize_t)(sizeof(request) - 1),
              "HTTP test 2: CONNECT send failed.");
        char received[1024] = { 0 };
        CHECK(read_until_double_crlf(server, received, sizeof(received), NULL),
              "HTTP test 2: did not receive complete CONNECT request.");
        CHECK(strcmp(received, request) == 0,
              "HTTP test 2: existing lowercase proxy-authorization header was duplicated or altered.");

        close(server);
        close(client);
    }

    /* 3. HTTP CONNECT sent via sendmsg() scattered iovecs gets Proxy-Authorization inserted cleanly. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "HTTP test 3: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "HTTP test 3: accept failed.");
        set_receive_timeout(server, 3);

        char part0[] = "CONNECT ";
        char part1[] = "gateway.discord.gg:443 HTTP/1.1\r\n";
        char part2[] = "Host: gateway.discord.gg:443\r\n\r\n";
        size_t total_len = strlen(part0) + strlen(part1) + strlen(part2);

        struct iovec iov[3];
        iov[0].iov_base = part0;
        iov[0].iov_len = strlen(part0);
        iov[1].iov_base = part1;
        iov[1].iov_len = strlen(part1);
        iov[2].iov_base = part2;
        iov[2].iov_len = strlen(part2);

        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = iov;
        msg.msg_iovlen = 3;

        CHECK(sendmsg(client, &msg, 0) == (ssize_t)total_len,
              "HTTP test 3: scattered sendmsg CONNECT failed.");

        const char expected[] =
            "CONNECT gateway.discord.gg:443 HTTP/1.1\r\n"
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n"
            "Host: gateway.discord.gg:443\r\n\r\n";
        char received[1024] = { 0 };
        CHECK(read_until_double_crlf(server, received, sizeof(received), NULL),
              "HTTP test 3: did not receive complete sendmsg CONNECT request.");
        CHECK(strcmp(received, expected) == 0,
              "HTTP test 3: scattered sendmsg CONNECT did not get Proxy-Authorization inserted cleanly.");

        close(server);
        close(client);
    }

    /* 4. HTTP CONNECT sent via write() (Chromium SocketPosix::DoWrite / libuv) gets Proxy-Authorization inserted. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "HTTP test 4 (write): connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "HTTP test 4 (write): accept failed.");
        set_receive_timeout(server, 3);

        const char request[] =
            "CONNECT discord.com:443 HTTP/1.1\r\n"
            "Host: discord.com:443\r\n\r\n";
        const char expected[] =
            "CONNECT discord.com:443 HTTP/1.1\r\n"
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n"
            "Host: discord.com:443\r\n\r\n";

        CHECK(write(client, request, sizeof(request) - 1) == (ssize_t)(sizeof(request) - 1),
              "HTTP test 4 (write): CONNECT write failed.");
        char received[1024] = { 0 };
        CHECK(read_until_double_crlf(server, received, sizeof(received), NULL),
              "HTTP test 4 (write): did not receive complete CONNECT request.");
        CHECK(strcmp(received, expected) == 0,
              "HTTP test 4 (write): Proxy-Authorization was not inserted cleanly.");

        close(server);
        close(client);
    }

    /* 5. HTTP CONNECT sent via scattered writev() (Node/libuv uv__write) gets Proxy-Authorization inserted. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "HTTP test 5 (writev): connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "HTTP test 5 (writev): accept failed.");
        set_receive_timeout(server, 3);

        char part0[] = "CONNECT ";
        char part1[] = "cdn.discordapp.com:443 HTTP/1.1\r\n";
        char part2[] = "Host: cdn.discordapp.com:443\r\n\r\n";
        size_t total_len = strlen(part0) + strlen(part1) + strlen(part2);

        struct iovec iov[3] = {
            { .iov_base = part0, .iov_len = strlen(part0) },
            { .iov_base = part1, .iov_len = strlen(part1) },
            { .iov_base = part2, .iov_len = strlen(part2) }
        };

        CHECK(writev(client, iov, 3) == (ssize_t)total_len,
              "HTTP test 5 (writev): scattered CONNECT writev failed.");

        const char expected[] =
            "CONNECT cdn.discordapp.com:443 HTTP/1.1\r\n"
            "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n"
            "Host: cdn.discordapp.com:443\r\n\r\n";
        char received[1024] = { 0 };
        CHECK(read_until_double_crlf(server, received, sizeof(received), NULL),
              "HTTP test 5 (writev): did not receive complete writev CONNECT request.");
        CHECK(strcmp(received, expected) == 0,
              "HTTP test 5 (writev): Proxy-Authorization was not inserted cleanly.");

        close(server);
        close(client);
    }

    close(listener);
    puts("HTTP proxy authentication suite passed (no User-Agent, lowercase dedup, sendmsg, write, writev).");
    return 0;
}

/* -------------------------------------------------------------------------- */
/* SOCKS5 Tests                                                               */
/* -------------------------------------------------------------------------- */

typedef enum {
    SOCKS_REPLY_IPV4_OK,
    SOCKS_REPLY_DOMAIN_OK,
    SOCKS_REPLY_IPV6_OK,
    SOCKS_REPLY_CONN_REFUSED
} socks_reply_kind_t;

typedef struct {
    int socket;
    bool expect_auth;
    bool expect_ipv6_loopback;
    const char *expected_user;
    const char *expected_pass;
    const char *expected_host;
    uint16_t expected_port;
    socks_reply_kind_t reply_kind;
    const char *trailing_payload;
    int delay_before_greeting_ms;
    int delay_before_reply_ms;
    bool success;
    char error[256];
} socks_server_state_t;

static void set_server_error(socks_server_state_t *state, const char *msg) {
    snprintf(state->error, sizeof(state->error), "%s", msg);
}

static void *serve_socks5(void *context) {
    socks_server_state_t *state = (socks_server_state_t *)context;

    if (state->delay_before_greeting_ms > 0) {
        sleep_ms(state->delay_before_greeting_ms);
    }

    if (!state->expect_auth) {
        unsigned char greeting[3];
        if (!read_exact(state->socket, greeting, sizeof(greeting))) {
            set_server_error(state, "Failed reading 3-byte unauthenticated greeting.");
            return NULL;
        }
        const unsigned char expected_greeting[3] = { 0x05, 0x01, 0x00 };
        if (memcmp(greeting, expected_greeting, sizeof(expected_greeting)) != 0) {
            set_server_error(state, "Unexpected unauthenticated SOCKS5 greeting bytes.");
            return NULL;
        }
        const unsigned char reply[2] = { 0x05, 0x00 };
        if (!send_exact(state->socket, reply, sizeof(reply))) {
            set_server_error(state, "Failed sending SOCKS5 no-auth greeting reply.");
            return NULL;
        }
    } else {
        unsigned char greeting[4];
        if (!read_exact(state->socket, greeting, sizeof(greeting))) {
            set_server_error(state, "Failed reading 4-byte authenticated greeting.");
            return NULL;
        }
        const unsigned char expected_greeting[4] = { 0x05, 0x02, 0x00, 0x02 };
        if (memcmp(greeting, expected_greeting, sizeof(expected_greeting)) != 0) {
            set_server_error(state, "Unexpected authenticated SOCKS5 greeting bytes.");
            return NULL;
        }
        const unsigned char reply[2] = { 0x05, 0x02 };
        if (!send_exact(state->socket, reply, sizeof(reply))) {
            set_server_error(state, "Failed sending SOCKS5 RFC 1929 method selection.");
            return NULL;
        }

        unsigned char auth_hdr[2];
        if (!read_exact(state->socket, auth_hdr, sizeof(auth_hdr)) || auth_hdr[0] != 0x01) {
            set_server_error(state, "Invalid RFC 1929 auth version or short read.");
            return NULL;
        }
        size_t expected_ulen = strlen(state->expected_user);
        size_t expected_plen = strlen(state->expected_pass);
        if ((size_t)auth_hdr[1] != expected_ulen) {
            set_server_error(state, "RFC 1929 username length mismatch.");
            return NULL;
        }
        unsigned char ubuf[256];
        if (!read_exact(state->socket, ubuf, expected_ulen) ||
            memcmp(ubuf, state->expected_user, expected_ulen) != 0) {
            set_server_error(state, "RFC 1929 username bytes mismatch.");
            return NULL;
        }
        unsigned char plen = 0;
        if (!read_exact(state->socket, &plen, 1) || (size_t)plen != expected_plen) {
            set_server_error(state, "RFC 1929 password length mismatch.");
            return NULL;
        }
        unsigned char pbuf[256];
        if (!read_exact(state->socket, pbuf, expected_plen) ||
            memcmp(pbuf, state->expected_pass, expected_plen) != 0) {
            set_server_error(state, "RFC 1929 password bytes mismatch.");
            return NULL;
        }
        const unsigned char auth_ok[2] = { 0x01, 0x00 };
        if (!send_exact(state->socket, auth_ok, sizeof(auth_ok))) {
            set_server_error(state, "Failed sending RFC 1929 auth success.");
            return NULL;
        }
    }

    if (state->expect_ipv6_loopback) {
        unsigned char req_hdr[4];
        if (!read_exact(state->socket, req_hdr, sizeof(req_hdr)) ||
            req_hdr[0] != 0x05 || req_hdr[1] != 0x01 || req_hdr[2] != 0x00 || req_hdr[3] != 0x04) {
            set_server_error(state, "Invalid SOCKS5 IPv6 CONNECT header (expected ATYP=0x04).");
            return NULL;
        }
        unsigned char addr_and_port[18];
        if (!read_exact(state->socket, addr_and_port, sizeof(addr_and_port))) {
            set_server_error(state, "Failed reading SOCKS5 IPv6 address and port.");
            return NULL;
        }
        const unsigned char expected_ipv6[16] = {
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1
        };
        if (memcmp(addr_and_port, expected_ipv6, sizeof(expected_ipv6)) != 0) {
            set_server_error(state, "SOCKS5 CONNECT IPv6 address mismatch (expected ::1).");
            return NULL;
        }
        uint16_t port = (uint16_t)(((uint16_t)addr_and_port[16] << 8) |
                                   (uint16_t)addr_and_port[17]);
        if (port != state->expected_port) {
            set_server_error(state, "SOCKS5 IPv6 CONNECT port mismatch.");
            return NULL;
        }
    } else {
        unsigned char req_hdr[5];
        if (!read_exact(state->socket, req_hdr, sizeof(req_hdr)) ||
            req_hdr[0] != 0x05 || req_hdr[1] != 0x01 || req_hdr[2] != 0x00 || req_hdr[3] != 0x03) {
            set_server_error(state, "Invalid SOCKS5 CONNECT header.");
            return NULL;
        }

        unsigned char host_len = req_hdr[4];
        size_t expected_host_len = strlen(state->expected_host);
        if ((size_t)host_len != expected_host_len) {
            set_server_error(state, "SOCKS5 CONNECT domain length mismatch.");
            return NULL;
        }

        unsigned char host_and_port[257];
        if (!read_exact(state->socket, host_and_port, (size_t)host_len + 2)) {
            set_server_error(state, "Failed reading SOCKS5 CONNECT domain and port.");
            return NULL;
        }
        if (memcmp(host_and_port, state->expected_host, expected_host_len) != 0) {
            set_server_error(state, "SOCKS5 CONNECT domain mismatch.");
            return NULL;
        }
        uint16_t port = (uint16_t)(((uint16_t)host_and_port[host_len] << 8) |
                                   (uint16_t)host_and_port[host_len + 1]);
        if (port != state->expected_port) {
            set_server_error(state, "SOCKS5 CONNECT port mismatch.");
            return NULL;
        }
    }

    if (state->delay_before_reply_ms > 0) {
        sleep_ms(state->delay_before_reply_ms);
    }

    bool sent_reply = false;
    switch (state->reply_kind) {
    case SOCKS_REPLY_IPV4_OK: {
        const unsigned char r[10] = { 0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x10, 0x92 };
        sent_reply = send_exact(state->socket, r, sizeof(r));
        break;
    }
    case SOCKS_REPLY_DOMAIN_OK: {
        const unsigned char r[18] = {
            0x05, 0x00, 0x00, 0x03, 0x0b,
            'e', 'x', 'a', 'm', 'p', 'l', 'e', '.', 'o', 'r', 'g',
            0x20, 0xfb
        };
        sent_reply = send_exact(state->socket, r, sizeof(r));
        break;
    }
    case SOCKS_REPLY_IPV6_OK: {
        const unsigned char r[22] = {
            0x05, 0x00, 0x00, 0x04,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
            0x01, 0xbb
        };
        sent_reply = send_exact(state->socket, r, sizeof(r));
        break;
    }
    case SOCKS_REPLY_CONN_REFUSED: {
        const unsigned char r[10] = { 0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0 };
        sent_reply = send_exact(state->socket, r, sizeof(r));
        break;
    }
    }

    if (!sent_reply) {
        set_server_error(state, "Failed sending SOCKS5 CONNECT reply.");
        return NULL;
    }

    if (state->trailing_payload != NULL && state->trailing_payload[0] != '\0') {
        if (!send_exact(state->socket, state->trailing_payload, strlen(state->trailing_payload))) {
            set_server_error(state, "Failed sending trailing tunnel payload.");
            return NULL;
        }
    }

    state->success = true;
    return NULL;
}

static int test_socks5_suite(void) {
    static const char kHttp200[] = "HTTP/1.1 200 Connection Established\r\n\r\n";
    static const size_t kHttp200Len = sizeof(kHttp200) - 1;
    static const char kHttp502[] = "HTTP/1.1 502 Bad Gateway\r\n\r\n";
    static const size_t kHttp502Len = sizeof(kHttp502) - 1;

    struct sockaddr_in address;
    int listener = make_tcp_listener(&address);
    CHECK(listener >= 0, "Could not create SOCKS5 TCP listener.");

    /* 1. IPv4 reply (10B) + MSG_PEEK + 8-byte partial recv() + exact trailing tunnel payload. */
    {
        const char trailing[] = "TUNNEL-DATA-1234567890";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 IPv4: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 IPv4: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV4_OK,
            .trailing_payload = trailing,
            .delay_before_greeting_ms = 0,
            .delay_before_reply_ms = 0,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 IPv4: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 IPv4: CONNECT send failed.");

        char peek_buf[8] = { 0 };
        ssize_t peek_n = recv(client, peek_buf, sizeof(peek_buf), MSG_PEEK);
        CHECK(peek_n == 8 && memcmp(peek_buf, "HTTP/1.1", 8) == 0,
              "SOCKS5 IPv4: MSG_PEEK did not return first 8 bytes of HTTP 200.");

        char http_reply[64] = { 0 };
        size_t got = 0;
        while (got < kHttp200Len) {
            char chunk[8];
            ssize_t n = recv(client, chunk, sizeof(chunk), 0);
            CHECK(n > 0, "SOCKS5 IPv4: partial recv failed.");
            CHECK(got + (size_t)n <= kHttp200Len,
                  "SOCKS5 IPv4: recv bled trailing tunnel bytes into HTTP 200 reply.");
            memcpy(http_reply + got, chunk, (size_t)n);
            got += (size_t)n;
        }
        CHECK(memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 IPv4: reassembled HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 IPv4: trailing tunnel payload lost or shifted bytes.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 IPv4 server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 IPv4 server validation failed.");
        close(server);
        close(client);
    }

    /* 2. Domain reply (ATYP=0x03, 7+len B) + exact trailing tunnel payload. */
    {
        const char trailing[] = "DOMAIN-OK-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 Domain: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 Domain: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_DOMAIN_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 Domain: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 Domain: CONNECT send failed.");

        unsigned char http_reply[64] = { 0 };
        CHECK(read_exact(client, http_reply, kHttp200Len) &&
                  memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 Domain: HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 Domain: trailing tunnel payload lost or shifted bytes.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 Domain server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 Domain server validation failed.");
        close(server);
        close(client);
    }

    /* 3. IPv6 reply (ATYP=0x04, 22B) received via recvmsg() + trailing payload. */
    {
        const char trailing[] = "IPV6-OK-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 IPv6: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 IPv6: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV6_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 IPv6: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 IPv6: CONNECT send failed.");

        char assembled[64] = { 0 };
        size_t got = 0;
        while (got < kHttp200Len) {
            char p0[16] = { 0 };
            char p1[32] = { 0 };
            struct iovec iov[2] = {
                { .iov_base = p0, .iov_len = sizeof(p0) },
                { .iov_base = p1, .iov_len = sizeof(p1) }
            };
            struct msghdr msg;
            memset(&msg, 0, sizeof(msg));
            msg.msg_iov = iov;
            msg.msg_iovlen = 2;

            ssize_t n = recvmsg(client, &msg, 0);
            CHECK(n > 0, "SOCKS5 IPv6: recvmsg failed.");
            CHECK(got + (size_t)n <= kHttp200Len,
                  "SOCKS5 IPv6: recvmsg bled trailing tunnel bytes into HTTP 200 reply.");
            size_t first_copy = (size_t)n < sizeof(p0) ? (size_t)n : sizeof(p0);
            memcpy(assembled + got, p0, first_copy);
            if ((size_t)n > sizeof(p0)) {
                memcpy(assembled + got + first_copy, p1, (size_t)n - first_copy);
            }
            got += (size_t)n;
        }
        CHECK(memcmp(assembled, kHttp200, kHttp200Len) == 0,
              "SOCKS5 IPv6: recvmsg HTTP 200 mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 IPv6: trailing tunnel payload mismatch.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 IPv6 server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 IPv6 server validation failed.");
        close(server);
        close(client);
    }

    /* 4. SOCKS5 error reply (REP=0x05 connection refused) -> HTTP/1.1 502 Bad Gateway. */
    {
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 error: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 error: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_CONN_REFUSED,
            .trailing_payload = NULL,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 error: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 error: CONNECT send failed.");

        unsigned char http_reply[64] = { 0 };
        CHECK(read_exact(client, http_reply, kHttp502Len) &&
                  memcmp(http_reply, kHttp502, kHttp502Len) == 0,
              "SOCKS5 REP=0x05 did not translate to HTTP/1.1 502 Bad Gateway.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 error server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 error server validation failed.");
        close(server);
        close(client);
    }

    /* 5. Non-blocking TCP socket (O_NONBLOCK) SOCKS5 handshake with delayed server replies. */
    {
        const char trailing[] = "NONBLOCK-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 nonblock: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 nonblock: accept failed.");
        set_receive_timeout(server, 3);

        int flags = fcntl(client, F_GETFL, 0);
        CHECK(flags >= 0 && fcntl(client, F_SETFL, flags | O_NONBLOCK) == 0,
              "SOCKS5 nonblock: could not set O_NONBLOCK.");

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV4_OK,
            .trailing_payload = trailing,
            .delay_before_greeting_ms = 20,
            .delay_before_reply_ms = 25,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 nonblock: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 nonblock: CONNECT send failed.");

        unsigned char http_reply[64] = { 0 };
        CHECK(read_exact_nonblock(client, http_reply, kHttp200Len) &&
                  memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 nonblock: HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact_nonblock(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 nonblock: trailing tunnel payload mismatch.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 nonblock server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 nonblock server validation failed.");
        close(server);
        close(client);
    }

    /* 6. write() + read() (Chromium SocketPosix::DoWrite / DoRead) + exact trailing payload. */
    {
        const char trailing[] = "READ-WRITE-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 read/write: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 read/write: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV4_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 read/write: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(write(client, req, sizeof(req) - 1) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 read/write: CONNECT write() failed.");

        unsigned char http_reply[64] = { 0 };
        CHECK(read_exact_fd(client, http_reply, kHttp200Len) &&
                  memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 read/write: read() HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact_fd(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 read/write: trailing tunnel payload lost or shifted bytes.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 read/write server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 read/write server validation failed.");
        close(server);
        close(client);
    }

    /* 7. Scattered writev() + readv() + exact trailing payload. */
    {
        const char trailing[] = "READV-WRITEV-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 readv/writev: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 readv/writev: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_DOMAIN_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 readv/writev: pthread_create failed.");

        char w0[] = "CONNECT ";
        char w1[] = "voice.example.com:443 HTTP/1.1\r\n";
        char w2[] = "Host: voice.example.com:443\r\n\r\n";
        size_t wlen = strlen(w0) + strlen(w1) + strlen(w2);
        struct iovec wiov[3] = {
            { .iov_base = w0, .iov_len = strlen(w0) },
            { .iov_base = w1, .iov_len = strlen(w1) },
            { .iov_base = w2, .iov_len = strlen(w2) }
        };
        CHECK(writev(client, wiov, 3) == (ssize_t)wlen,
              "SOCKS5 readv/writev: CONNECT writev() failed.");

        char assembled[64] = { 0 };
        size_t got = 0;
        while (got < kHttp200Len) {
            char r0[12] = { 0 };
            char r1[32] = { 0 };
            struct iovec riov[2] = {
                { .iov_base = r0, .iov_len = sizeof(r0) },
                { .iov_base = r1, .iov_len = sizeof(r1) }
            };
            ssize_t n = readv(client, riov, 2);
            CHECK(n > 0, "SOCKS5 readv/writev: readv() failed.");
            CHECK(got + (size_t)n <= kHttp200Len,
                  "SOCKS5 readv/writev: readv() bled trailing tunnel bytes into HTTP 200.");
            size_t first_copy = (size_t)n < sizeof(r0) ? (size_t)n : sizeof(r0);
            memcpy(assembled + got, r0, first_copy);
            if ((size_t)n > sizeof(r0)) {
                memcpy(assembled + got + first_copy, r1, (size_t)n - first_copy);
            }
            got += (size_t)n;
        }
        CHECK(memcmp(assembled, kHttp200, kHttp200Len) == 0,
              "SOCKS5 readv/writev: readv() HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact_fd(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 readv/writev: trailing tunnel payload mismatch.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 readv/writev server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 readv/writev server validation failed.");
        close(server);
        close(client);
    }

    /* 8. recvfrom() translation + exact trailing payload. */
    {
        const char trailing[] = "RECVFROM-PAYLOAD";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 recvfrom: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 recvfrom: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expected_host = "voice.example.com",
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV4_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 recvfrom: pthread_create failed.");

        const char req[] =
            "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 recvfrom: CONNECT send failed.");

        char http_reply[64] = { 0 };
        size_t got = 0;
        while (got < kHttp200Len) {
            struct sockaddr_storage peer;
            socklen_t peer_len = sizeof(peer);
            char chunk[16];
            ssize_t n = recvfrom(client, chunk, sizeof(chunk), 0,
                                 (struct sockaddr *)&peer, &peer_len);
            CHECK(n > 0, "SOCKS5 recvfrom: recvfrom() failed.");
            CHECK(got + (size_t)n <= kHttp200Len,
                  "SOCKS5 recvfrom: recvfrom() bled trailing bytes into HTTP 200.");
            memcpy(http_reply + got, chunk, (size_t)n);
            got += (size_t)n;
        }
        CHECK(memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 recvfrom: HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 recvfrom: trailing tunnel payload mismatch.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 recvfrom server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 recvfrom server validation failed.");
        close(server);
        close(client);
    }

    /* 9. Bracketed IPv6 CONNECT target ([::1]:443) -> SOCKS5 ATYP=0x04 + HTTP 200 + payload. */
    {
        const char trailing[] = "IPV6-TARGET-OK";
        int client = connect_tcp_client(&address);
        CHECK(client >= 0, "SOCKS5 IPv6 target: connect failed.");
        int server = accept(listener, NULL, NULL);
        CHECK(server >= 0, "SOCKS5 IPv6 target: accept failed.");
        set_receive_timeout(client, 3);
        set_receive_timeout(server, 3);

        socks_server_state_t state = {
            .socket = server,
            .expect_auth = false,
            .expect_ipv6_loopback = true,
            .expected_port = 443,
            .reply_kind = SOCKS_REPLY_IPV6_OK,
            .trailing_payload = trailing,
            .success = false
        };
        pthread_t thread;
        CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
              "SOCKS5 IPv6 target: pthread_create failed.");

        const char req[] =
            "CONNECT [::1]:443 HTTP/1.1\r\nHost: [::1]:443\r\n\r\n";
        CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
              "SOCKS5 IPv6 target: CONNECT send failed.");

        unsigned char http_reply[64] = { 0 };
        CHECK(read_exact(client, http_reply, kHttp200Len) &&
                  memcmp(http_reply, kHttp200, kHttp200Len) == 0,
              "SOCKS5 IPv6 target: HTTP 200 reply mismatch.");

        unsigned char tunnel_buf[64] = { 0 };
        CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
                  memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
              "SOCKS5 IPv6 target: trailing tunnel payload mismatch.");

        pthread_join(thread, NULL);
        if (!state.success) {
            fprintf(stderr, "SOCKS5 IPv6 target server error: %s\n", state.error);
        }
        CHECK(state.success, "SOCKS5 IPv6 target server validation failed.");
        close(server);
        close(client);
    }

    close(listener);
    puts("SOCKS5 suite passed (IPv4+PEEK+partial, Domain, IPv6+recvmsg, 502, O_NONBLOCK, read/write, readv/writev, recvfrom, [::1]:443).");
    return 0;
}

static int test_socks5_auth(void) {
    static const char kHttp200[] = "HTTP/1.1 200 Connection Established\r\n\r\n";
    static const size_t kHttp200Len = sizeof(kHttp200) - 1;
    const char trailing[] = "AUTH-TUNNEL-OK";

    struct sockaddr_in address;
    int listener = make_tcp_listener(&address);
    CHECK(listener >= 0, "SOCKS5 auth: could not create TCP listener.");
    int client = connect_tcp_client(&address);
    CHECK(client >= 0, "SOCKS5 auth: connect failed.");
    int server = accept(listener, NULL, NULL);
    CHECK(server >= 0, "SOCKS5 auth: accept failed.");
    set_receive_timeout(client, 3);
    set_receive_timeout(server, 3);

    socks_server_state_t state = {
        .socket = server,
        .expect_auth = true,
        .expected_user = "user",
        .expected_pass = "pass",
        .expected_host = "voice.example.com",
        .expected_port = 443,
        .reply_kind = SOCKS_REPLY_IPV4_OK,
        .trailing_payload = trailing,
        .success = false
    };
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, serve_socks5, &state) == 0,
          "SOCKS5 auth: pthread_create failed.");

    const char req[] =
        "CONNECT voice.example.com:443 HTTP/1.1\r\nHost: voice.example.com:443\r\n\r\n";
    CHECK(send(client, req, sizeof(req) - 1, 0) == (ssize_t)(sizeof(req) - 1),
          "SOCKS5 auth: CONNECT send failed.");

    unsigned char http_reply[64] = { 0 };
    CHECK(read_exact(client, http_reply, kHttp200Len) &&
              memcmp(http_reply, kHttp200, kHttp200Len) == 0,
          "SOCKS5 auth: HTTP 200 reply mismatch.");

    unsigned char tunnel_buf[64] = { 0 };
    CHECK(read_exact(client, tunnel_buf, sizeof(trailing) - 1) &&
              memcmp(tunnel_buf, trailing, sizeof(trailing) - 1) == 0,
          "SOCKS5 auth: trailing tunnel payload mismatch.");

    pthread_join(thread, NULL);
    if (!state.success) {
        fprintf(stderr, "SOCKS5 auth server error: %s\n", state.error);
    }
    CHECK(state.success, "SOCKS5 RFC 1929 auth server validation failed.");

    close(server);
    close(client);
    close(listener);
    puts("SOCKS5 RFC 1929 username/password auth passed.");
    return 0;
}

/* -------------------------------------------------------------------------- */
/* macOS System Proxy API Spoofing Tests (CFNetwork + SCDynamicStore)         */
/* -------------------------------------------------------------------------- */

#if defined(__APPLE__)
static bool cf_dict_int_equals(CFDictionaryRef dict, CFStringRef key, int expected) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (value == NULL || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return false;
    }
    int actual = -1;
    if (!CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &actual)) {
        return false;
    }
    return actual == expected;
}

static bool cf_dict_str_equals(CFDictionaryRef dict, CFStringRef key, const char *expected) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (value == NULL || CFGetTypeID(value) != CFStringGetTypeID()) {
        return false;
    }
    char buf[256];
    memset(buf, 0, sizeof(buf));
    if (!CFStringGetCString((CFStringRef)value, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        return false;
    }
    return strcmp(buf, expected) == 0;
}

static bool cf_dict_has_empty_exceptions(CFDictionaryRef dict) {
    CFTypeRef value = CFDictionaryGetValue(dict, CFSTR("ExceptionsList"));
    if (value == NULL || CFGetTypeID(value) != CFArrayGetTypeID()) {
        return false;
    }
    return CFArrayGetCount((CFArrayRef)value) == 0;
}

static int verify_spoofed_proxy_dict(
    CFDictionaryRef dict,
    const char *expected_host,
    int expected_port,
    const char *api_name
) {
    if (dict == NULL) {
        fprintf(stderr, "::error title=Shim harness assertion::%s returned NULL.\n", api_name);
        return 1;
    }
    bool ok =
        cf_dict_int_equals(dict, CFSTR("HTTPEnable"), 1) &&
        cf_dict_str_equals(dict, CFSTR("HTTPProxy"), expected_host) &&
        cf_dict_int_equals(dict, CFSTR("HTTPPort"), expected_port) &&
        cf_dict_int_equals(dict, CFSTR("HTTPSEnable"), 1) &&
        cf_dict_str_equals(dict, CFSTR("HTTPSProxy"), expected_host) &&
        cf_dict_int_equals(dict, CFSTR("HTTPSPort"), expected_port) &&
        cf_dict_int_equals(dict, CFSTR("SOCKSEnable"), 0) &&
        cf_dict_int_equals(dict, CFSTR("ProxyAutoConfigEnable"), 0) &&
        cf_dict_int_equals(dict, CFSTR("ProxyAutoDiscoveryEnable"), 0) &&
        cf_dict_has_empty_exceptions(dict);
    if (!ok) {
        fprintf(stderr,
                "::error title=Shim harness assertion::%s did not match expected spoofed proxy %s:%d.\n",
                api_name, expected_host, expected_port);
        return 1;
    }
    return 0;
}

static int verify_direct_proxy_dict(CFDictionaryRef dict, const char *api_name) {
    if (dict == NULL) {
        return 0;
    }
    bool has_fake =
        cf_dict_int_equals(dict, CFSTR("HTTPEnable"), 1) &&
        cf_dict_str_equals(dict, CFSTR("HTTPProxy"), "127.0.0.1") &&
        cf_dict_int_equals(dict, CFSTR("HTTPPort"), 8080);
    if (has_fake) {
        fprintf(stderr,
                "::error title=Shim harness assertion::%s unexpectedly returned spoofed 127.0.0.1:8080 in Direct mode.\n",
                api_name);
        return 1;
    }
    return 0;
}

static int test_sysproxy_direct(void) {
    CFDictionaryRef cf_dict = CFNetworkCopySystemProxySettings();
    int rc1 = verify_direct_proxy_dict(cf_dict, "CFNetworkCopySystemProxySettings");
    if (cf_dict != NULL) {
        CFRelease(cf_dict);
    }
    if (rc1 != 0) {
        return rc1;
    }

    CFDictionaryRef sc_dict = SCDynamicStoreCopyProxies(NULL);
    int rc2 = verify_direct_proxy_dict(sc_dict, "SCDynamicStoreCopyProxies");
    if (sc_dict != NULL) {
        CFRelease(sc_dict);
    }
    if (rc2 != 0) {
        return rc2;
    }

    puts("macOS system proxy API Direct-mode passthrough passed.");
    return 0;
}

static int test_sysproxy_spoofed(const char *expected_host, int expected_port) {
    CFDictionaryRef cf_dict = CFNetworkCopySystemProxySettings();
    int rc1 = verify_spoofed_proxy_dict(cf_dict, expected_host, expected_port,
                                        "CFNetworkCopySystemProxySettings");
    if (cf_dict != NULL) {
        CFRelease(cf_dict);
    }
    if (rc1 != 0) {
        return rc1;
    }

    CFDictionaryRef sc_dict = SCDynamicStoreCopyProxies(NULL);
    int rc2 = verify_spoofed_proxy_dict(sc_dict, expected_host, expected_port,
                                        "SCDynamicStoreCopyProxies");
    if (sc_dict != NULL) {
        CFRelease(sc_dict);
    }
    if (rc2 != 0) {
        return rc2;
    }

    printf("macOS system proxy API spoofing passed (%s:%d via CFNetwork and SCDynamicStore).\n",
           expected_host, expected_port);
    return 0;
}
#else
static int test_sysproxy_direct(void) {
    FAIL("sysproxy tests require macOS.");
}

static int test_sysproxy_spoofed(const char *expected_host, int expected_port) {
    (void)expected_host;
    (void)expected_port;
    FAIL("sysproxy tests require macOS.");
}
#endif

/* -------------------------------------------------------------------------- */
/* Phoenix Child Propagation & Runtime Re-Signing Tests                       */
/* -------------------------------------------------------------------------- */

static int test_phoenix_spawn(const char *child_path) {
    CHECK(child_path != NULL && child_path[0] != '\0',
          "phoenix-spawn: missing child executable path.");

    char path_buf[2048];
    int path_len = snprintf(path_buf, sizeof(path_buf), "%s", child_path);
    CHECK(path_len > 0 && (size_t)path_len < sizeof(path_buf),
          "phoenix-spawn: child path too long.");

    char mode_arg[] = "udp-child";
    char *child_argv[] = { path_buf, mode_arg, NULL };

    /* Intentionally strip DYLD_INSERT_LIBRARIES, DROVER_CONFIG_DIR, and all Drover vars
       to prove drover_posix_spawn restores them and auto-resigns the UserData binary. */
    char env_path[] = "PATH=/usr/bin:/bin";
    char env_home[1024];
    const char *home = getenv("HOME");
    int home_len = snprintf(env_home, sizeof(env_home), "HOME=%s",
                            (home != NULL && home[0] != '\0') ? home : "/tmp");
    CHECK(home_len > 0 && (size_t)home_len < sizeof(env_home),
          "phoenix-spawn: HOME path too long.");
    char *stripped_envp[] = { env_path, env_home, NULL };

    pid_t pid = 0;
    int rc = posix_spawn(&pid, child_path, NULL, NULL, child_argv, stripped_envp);
    if (rc != 0) {
        fprintf(stderr, "phoenix-spawn: posix_spawn returned %d (%s)\n", rc, strerror(rc));
    }
    CHECK(rc == 0, "phoenix-spawn: posix_spawn failed.");

    int status = 0;
    pid_t waited;
    do {
        waited = waitpid(pid, &status, 0);
    } while (waited < 0 && errno == EINTR);
    CHECK(waited == pid, "phoenix-spawn: waitpid failed.");
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "phoenix-spawn: child status=0x%x exited=%d code=%d signaled=%d sig=%d\n",
                status, WIFEXITED(status) ? 1 : 0,
                WIFEXITED(status) ? WEXITSTATUS(status) : -1,
                WIFSIGNALED(status) ? 1 : 0,
                WIFSIGNALED(status) ? WTERMSIG(status) : 0);
    }
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "phoenix-spawn: spawned Phoenix child udp-child did not exit with status 0.");

    puts("Phoenix child spawn propagation + auto-resign passed.");
    return 0;
}

static int test_udp_child(void) {
    const char *inserted = getenv("DYLD_INSERT_LIBRARIES");
    const char *config_dir = getenv("DROVER_CONFIG_DIR");
    CHECK(inserted != NULL && inserted[0] != '\0',
          "udp-child: DYLD_INSERT_LIBRARIES was not restored by drover_posix_spawn.");
    CHECK(config_dir != NULL && config_dir[0] != '\0',
          "udp-child: DROVER_CONFIG_DIR was not restored by drover_posix_spawn.");

    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "udp-child: could not create UDP receiver.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "udp-child: could not create UDP sender.");

    unsigned char discovery[74];
    fill_discovery_packet(discovery, 0x9D);
    int64_t t0 = monotonic_ms();
    CHECK(sendto(sender, discovery, sizeof(discovery), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery),
          "udp-child: discovery sendto failed.");
    int64_t elapsed = monotonic_ms() - t0;
    CHECK(elapsed >= 35, "udp-child: expected >=35ms prelude pause (~50ms).");

    const char expected_pkt[] = "phoenix-packet-ok";
    const size_t expected_pkt_len = sizeof(expected_pkt) - 1;
    unsigned char received[256];
    ssize_t length;

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)expected_pkt_len &&
              memcmp(received, expected_pkt, expected_pkt_len) == 0,
          "udp-child: drover-packet.bin payload was not injected in spawned Phoenix child.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00,
          "udp-child: 0x00 prelude byte was not injected.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01,
          "udp-child: 0x01 prelude byte was not injected.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery) &&
              memcmp(received, discovery, sizeof(discovery)) == 0,
          "udp-child: original 74-byte discovery datagram did not follow.");

    close(sender);
    close(receiver);
    printf("Phoenix child UDP injection verified (elapsed=%lldms).\n", (long long)elapsed);
    return 0;
}

/* -------------------------------------------------------------------------- */
/* In-Place DroverLauncher End-to-End Probe (Electron & Phoenix)              */
/* -------------------------------------------------------------------------- */

static bool str_ends_with(const char *str, const char *suffix) {
    if (str == NULL || suffix == NULL) {
        return false;
    }
    size_t str_len = strlen(str);
    size_t suffix_len = strlen(suffix);
    if (suffix_len > str_len) {
        return false;
    }
    return memcmp(str + (str_len - suffix_len), suffix, suffix_len) == 0;
}

static bool file_contains_substr(const char *path, const char *needle) {
    if (path == NULL || needle == NULL) {
        return false;
    }
    FILE *fp = fopen(path, "rb");
    if (fp == NULL) {
        return false;
    }
    char *buf = (char *)malloc(65536u);
    if (buf == NULL) {
        fclose(fp);
        return false;
    }
    size_t n = fread(buf, 1u, 65535u, fp);
    fclose(fp);
    buf[n] = '\0';
    bool found = strstr(buf, needle) != NULL;
    free(buf);
    return found;
}

static int check_launcher_debug_log_if_enabled(void) {
    const char *dbg = getenv("DROVER_DEBUG");
    if (dbg != NULL && strcmp(dbg, "1") == 0) {
        const char *log_file = getenv("DROVER_LOG_FILE");
        CHECK(log_file != NULL && str_ends_with(log_file, "/drover-shim.log"),
              "launcher-probe: DROVER_LOG_FILE missing or does not end with /drover-shim.log when debug=1.");
        CHECK(file_contains_substr(log_file, "[drover] loaded"),
              "launcher-probe: drover-shim.log missing '[drover] loaded'.");
    }
    return 0;
}

static int test_launcher_probe(int argc, char **argv, bool is_phoenix) {
    const char *inserted = getenv("DYLD_INSERT_LIBRARIES");
    const char *config_dir = getenv("DROVER_CONFIG_DIR");
    const char *user_data = getenv("DISCORD_USER_DATA_DIR");
    const char *managed_root = getenv("DROVER_MANAGED_ROOT");
    const char *http_proxy = getenv("http_proxy");
    const char *https_proxy = getenv("https_proxy");
    const char *upper_http_proxy = getenv("HTTP_PROXY");
    const char *upper_https_proxy = getenv("HTTPS_PROXY");

    CHECK(inserted != NULL && strstr(inserted, "Contents/Frameworks/libdrover.dylib") != NULL,
          "launcher-probe: DYLD_INSERT_LIBRARIES missing Contents/Frameworks/libdrover.dylib.");
    CHECK(config_dir != NULL && config_dir[0] != '\0',
          "launcher-probe: DROVER_CONFIG_DIR was not set by drover-launcher.");
    CHECK(managed_root != NULL && managed_root[0] != '\0',
          "launcher-probe: DROVER_MANAGED_ROOT was not set by drover-launcher.");
    if (check_launcher_debug_log_if_enabled() != 0) {
        return 1;
    }

    const char *expected_ud_suffix = is_phoenix ? "/UserData/MockPhoenix" : "/UserData/MockElectron";
    CHECK(user_data != NULL && str_ends_with(user_data, expected_ud_suffix),
          "launcher-probe: DISCORD_USER_DATA_DIR did not match expected profile_key path.");

    const char *expected_env_proxy = "http://user:pass@127.0.0.1:8080";
    CHECK(http_proxy != NULL && strcmp(http_proxy, expected_env_proxy) == 0,
          "launcher-probe: http_proxy mismatch.");
    CHECK(https_proxy != NULL && strcmp(https_proxy, expected_env_proxy) == 0,
          "launcher-probe: https_proxy mismatch.");
    CHECK(upper_http_proxy != NULL && strcmp(upper_http_proxy, expected_env_proxy) == 0,
          "launcher-probe: HTTP_PROXY mismatch.");
    CHECK(upper_https_proxy != NULL && strcmp(upper_https_proxy, expected_env_proxy) == 0,
          "launcher-probe: HTTPS_PROXY mismatch.");
    CHECK(getenv("no_proxy") == NULL && getenv("NO_PROXY") == NULL,
          "launcher-probe: no_proxy / NO_PROXY was not unset in proxy mode.");

    bool saw_user_data_dir = false;
    bool saw_proxy_server = false;
    for (int i = 1; i < argc; i++) {
        CHECK(strcmp(argv[i], "--disable-gpu") != 0,
              "launcher-probe: --disable-gpu must NEVER be passed.");
        if (strncmp(argv[i], "--user-data-dir=", 16) == 0 &&
            str_ends_with(argv[i] + 16, expected_ud_suffix)) {
            saw_user_data_dir = true;
        }
        if (strcmp(argv[i], "--proxy-server=http://127.0.0.1:8080") == 0) {
            saw_proxy_server = true;
        }
    }

    if (!is_phoenix) {
        CHECK(saw_user_data_dir,
              "launcher-probe (Electron): missing --user-data-dir=.../UserData/MockElectron.");
        CHECK(saw_proxy_server,
              "launcher-probe (Electron): missing --proxy-server=http://127.0.0.1:8080.");
    } else {
        CHECK(!saw_user_data_dir,
              "launcher-probe (Phoenix): must NOT receive Chromium --user-data-dir flag.");
        CHECK(!saw_proxy_server,
              "launcher-probe (Phoenix): must NOT receive Chromium --proxy-server flag.");
#if defined(__APPLE__)
        if (test_sysproxy_spoofed("127.0.0.1", 8080) != 0) {
            return 1;
        }
#endif
    }

    /* Verify live UDP prelude actually fires inside the exec'd Discord_orig process! */
    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "launcher-probe: could not create UDP receiver.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "launcher-probe: could not create UDP sender.");

    unsigned char discovery[74];
    fill_discovery_packet(discovery, is_phoenix ? 0xA2 : 0xA1);
    int64_t t0 = monotonic_ms();
    CHECK(sendto(sender, discovery, sizeof(discovery), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery),
          "launcher-probe: discovery sendto failed.");
    int64_t elapsed = monotonic_ms() - t0;
    CHECK(elapsed >= 35, "launcher-probe: expected >=35ms prelude pause (~50ms).");

    const char expected_pkt[] = "launcher-pkt-ok";
    const size_t expected_pkt_len = sizeof(expected_pkt) - 1;
    unsigned char received[256];
    ssize_t length;

    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)expected_pkt_len &&
              memcmp(received, expected_pkt, expected_pkt_len) == 0,
          "launcher-probe: drover-packet.bin was not injected by libdrover.dylib.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00,
          "launcher-probe: 0x00 prelude byte missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01,
          "launcher-probe: 0x01 prelude byte missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery) &&
              memcmp(received, discovery, sizeof(discovery)) == 0,
          "launcher-probe: original 74-byte discovery datagram did not follow.");

    close(sender);
    close(receiver);
    printf("DroverLauncher end-to-end probe passed (%s, elapsed=%lldms).\n",
           is_phoenix ? "Phoenix/Native" : "Electron", (long long)elapsed);
    return 0;
}

static int test_launcher_probe_ipv6_proxy(
    int argc,
    char **argv,
    const char *expected_env_proxy,
    const char *expected_proxy_flag,
    int expected_port,
    const char *label
) {
    const char *http_proxy = getenv("http_proxy");
    const char *https_proxy = getenv("https_proxy");
    const char *upper_http_proxy = getenv("HTTP_PROXY");
    const char *upper_https_proxy = getenv("HTTPS_PROXY");

    CHECK(http_proxy != NULL && strcmp(http_proxy, expected_env_proxy) == 0,
          "launcher-probe (IPv6 proxy): http_proxy mismatch.");
    CHECK(https_proxy != NULL && strcmp(https_proxy, expected_env_proxy) == 0,
          "launcher-probe (IPv6 proxy): https_proxy mismatch.");
    CHECK(upper_http_proxy != NULL && strcmp(upper_http_proxy, expected_env_proxy) == 0,
          "launcher-probe (IPv6 proxy): HTTP_PROXY mismatch.");
    CHECK(upper_https_proxy != NULL && strcmp(upper_https_proxy, expected_env_proxy) == 0,
          "launcher-probe (IPv6 proxy): HTTPS_PROXY mismatch.");
    CHECK(getenv("no_proxy") == NULL && getenv("NO_PROXY") == NULL,
          "launcher-probe (IPv6 proxy): no_proxy / NO_PROXY was not unset.");

    bool saw_proxy_server = false;
    bool saw_user_data_dir = false;
    for (int i = 1; i < argc; i++) {
        CHECK(strcmp(argv[i], "--disable-gpu") != 0,
              "launcher-probe (IPv6 proxy): --disable-gpu must NEVER be passed.");
        if (strcmp(argv[i], expected_proxy_flag) == 0) {
            saw_proxy_server = true;
        }
        if (strncmp(argv[i], "--user-data-dir=", 16) == 0 &&
            str_ends_with(argv[i] + 16, "/UserData/MockElectron")) {
            saw_user_data_dir = true;
        }
    }
    CHECK(saw_proxy_server, "launcher-probe (IPv6 proxy): --proxy-server flag mismatch.");
    CHECK(saw_user_data_dir, "launcher-probe (IPv6 proxy): missing --user-data-dir flag.");

#if defined(__APPLE__)
    /* CFNetwork and SCDynamicStore must expose unbracketed ::1 */
    if (test_sysproxy_spoofed("::1", expected_port) != 0) {
        return 1;
    }
#else
    (void)expected_port;
#endif

    printf("DroverLauncher IPv6/special-char proxy probe passed (%s).\n", label);
    return 0;
}

static int test_launcher_probe_missing_config(int argc, char **argv) {
    const char *inserted = getenv("DYLD_INSERT_LIBRARIES");
    const char *user_data = getenv("DISCORD_USER_DATA_DIR");
    CHECK(inserted != NULL && strstr(inserted, "Contents/Frameworks/libdrover.dylib") != NULL,
          "launcher-probe (missing config): DYLD_INSERT_LIBRARIES missing.");
    CHECK(user_data != NULL && str_ends_with(user_data, "/UserData/MockMissingCfg"),
          "launcher-probe (missing config): DISCORD_USER_DATA_DIR suffix mismatch.");

    struct stat st;
    CHECK(stat(user_data, &st) == 0 && S_ISDIR(st.st_mode),
          "launcher-probe (missing config): DroverLauncher did not recreate UserData/<profile_key>.");

    CHECK(getenv("http_proxy") == NULL && getenv("https_proxy") == NULL &&
              getenv("HTTP_PROXY") == NULL && getenv("HTTPS_PROXY") == NULL,
          "launcher-probe (missing config): expected Direct mode with proxy env vars unset.");

    bool saw_user_data_dir = false;
    for (int i = 1; i < argc; i++) {
        CHECK(strcmp(argv[i], "--disable-gpu") != 0,
              "launcher-probe (missing config): --disable-gpu must NEVER be passed.");
        CHECK(strncmp(argv[i], "--proxy-server=", 15) != 0,
              "launcher-probe (missing config): Direct mode must not pass --proxy-server.");
        if (strncmp(argv[i], "--user-data-dir=", 16) == 0 &&
            str_ends_with(argv[i] + 16, "/UserData/MockMissingCfg")) {
            saw_user_data_dir = true;
        }
    }
    CHECK(saw_user_data_dir, "launcher-probe (missing config): missing --user-data-dir flag.");

    /* Verify Direct-mode UDP prelude still fires cleanly with built-in 0x00, 0x01 only */
    struct sockaddr_in destination;
    int receiver = make_udp_receiver(&destination);
    CHECK(receiver >= 0, "launcher-probe (missing config): could not create UDP receiver.");
    int sender = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(sender >= 0, "launcher-probe (missing config): could not create UDP sender.");

    unsigned char discovery[74];
    fill_discovery_packet(discovery, 0xA9);
    CHECK(sendto(sender, discovery, sizeof(discovery), 0,
                 (const struct sockaddr *)&destination, sizeof(destination)) ==
              (ssize_t)sizeof(discovery),
          "launcher-probe (missing config): discovery sendto failed.");

    unsigned char received[256];
    ssize_t length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x00,
          "launcher-probe (missing config): 0x00 prelude byte missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == 1 && received[0] == 0x01,
          "launcher-probe (missing config): 0x01 prelude byte missing.");
    length = recvfrom(receiver, received, sizeof(received), 0, NULL, NULL);
    CHECK(length == (ssize_t)sizeof(discovery) &&
              memcmp(received, discovery, sizeof(discovery)) == 0,
          "launcher-probe (missing config): original 74-byte discovery datagram did not follow.");

    close(sender);
    close(receiver);
    puts("DroverLauncher missing config_dir recovery probe passed (recreated UserData + Direct mode).");
    return 0;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);
    if (argc < 2) {
        fprintf(stderr,
                "Usage: %s udp|udp-no-packet|udp-nonstrict|http|socks5|socks5-auth|"
                "sysproxy <direct|host port>|phoenix-spawn <child_path>|udp-child|"
                "launcher-probe|launcher-probe-phoenix|launcher-probe-socks5-ipv6|"
                "launcher-probe-http-ipv6|launcher-probe-missing-config\n",
                argv[0]);
        return 2;
    }

    /* Check launcher-probe modes across all argv positions because drover-launcher
       may prepend or append Chromium flags relative to caller arguments. */
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "launcher-probe-phoenix") == 0) {
            return test_launcher_probe(argc, argv, true);
        }
        if (strcmp(argv[i], "launcher-probe-socks5-ipv6") == 0) {
            return test_launcher_probe_ipv6_proxy(
                argc, argv,
                "http://[::1]:1080",
                "--proxy-server=http://[::1]:1080",
                1080,
                "SOCKS5 IPv6 + special-char password"
            );
        }
        if (strcmp(argv[i], "launcher-probe-http-ipv6") == 0) {
            return test_launcher_probe_ipv6_proxy(
                argc, argv,
                "http://u%40c:p%40ss%3Aw%25%201%2F2@[::1]:8080",
                "--proxy-server=http://[::1]:8080",
                8080,
                "HTTP IPv6 + percent-encoded special-char credentials"
            );
        }
        if (strcmp(argv[i], "launcher-probe-missing-config") == 0) {
            return test_launcher_probe_missing_config(argc, argv);
        }
        if (strcmp(argv[i], "launcher-probe") == 0) {
            return test_launcher_probe(argc, argv, false);
        }
    }

    if (argc == 2 && strcmp(argv[1], "udp") == 0) return test_udp_suite();
    if (argc == 2 && strcmp(argv[1], "udp-no-packet") == 0) return test_udp_no_packet();
    if (argc == 2 && strcmp(argv[1], "udp-nonstrict") == 0) return test_udp_nonstrict();
    if (argc == 2 && strcmp(argv[1], "http") == 0) return test_http_auth_suite();
    if (argc == 2 && strcmp(argv[1], "socks5") == 0) return test_socks5_suite();
    if (argc == 2 && strcmp(argv[1], "socks5-auth") == 0) return test_socks5_auth();
    if (argc == 2 && strcmp(argv[1], "udp-child") == 0) return test_udp_child();
    if (strcmp(argv[1], "sysproxy") == 0) {
        if (argc == 3 && strcmp(argv[2], "direct") == 0) {
            return test_sysproxy_direct();
        }
        if (argc == 4) {
            char *end = NULL;
            long port = strtol(argv[3], &end, 10);
            CHECK(end != argv[3] && *end == '\0' && port >= 1 && port <= 65535,
                  "sysproxy: invalid expected port.");
            return test_sysproxy_spoofed(argv[2], (int)port);
        }
        FAIL("sysproxy requires 'direct' or '<host> <port>'.");
    }
    if (argc == 3 && strcmp(argv[1], "phoenix-spawn") == 0) {
        return test_phoenix_spawn(argv[2]);
    }
    FAIL("Unknown test mode or invalid arguments.");
}
