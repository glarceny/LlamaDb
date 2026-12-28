/*
 * LlamaDB Platform Abstraction Layer — TCP Networking (POSIX)
 * Minimal C FFI shim for Goose (extern fn).
 *
 * All PostgreSQL Wire Protocol v3 framing and SQL handling stay in pure Goose.
 */
#ifndef LLAMADB_PAL_NET_H
#define LLAMADB_PAL_NET_H

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/*
 * Opens a TCP listening socket on 127.0.0.1 (or 0.0.0.0 if bind_all != 0).
 * Returns listening fd >= 0 on success, or -1 on error.
 */
static int32_t pal_tcp_listen(int32_t port, int32_t bind_all) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = bind_all ? htonl(INADDR_ANY) : htonl(INADDR_LOOPBACK);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 32) != 0) {
        close(fd);
        return -1;
    }
    return (int32_t)fd;
}

/* Accepts a client connection. Returns client fd >= 0 or -1 on error. */
static int32_t pal_tcp_accept(int32_t listen_fd) {
    for (;;) {
        int cfd = accept(listen_fd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        int nodelay = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
        return (int32_t)cfd;
    }
}

/* Reads up to buf.len bytes from socket. Returns >0, 0 on EOF, or -1 on error. */
static int64_t pal_tcp_read(int32_t fd, sl_u8 buf) {
    if (fd < 0 || buf.len <= 0) return -1;
    for (;;) {
        ssize_t n = recv(fd, buf.data, (size_t)buf.len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        return (int64_t)n;
    }
}

/* Reads exactly buf.len bytes. Returns buf.len on success, 0 on EOF, -1 on error. */
static int64_t pal_tcp_read_exact(int32_t fd, sl_u8 buf) {
    if (fd < 0) return -1;
    int64_t total = 0;
    while (total < buf.len) {
        ssize_t n = recv(fd, buf.data + total, (size_t)(buf.len - total), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return 0; /* EOF / disconnected */
        total += (int64_t)n;
    }
    return total;
}

/* Writes all buf.len bytes to socket. Returns buf.len on success or -1 on error. */
static int64_t pal_tcp_write_all(int32_t fd, sl_u8 buf) {
    if (fd < 0) return -1;
    int64_t total = 0;
    while (total < buf.len) {
        ssize_t n = send(fd, buf.data + total, (size_t)(buf.len - total), MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        total += (int64_t)n;
    }
    return total;
}

static int32_t pal_tcp_close(int32_t fd) {
    if (fd < 0) return -1;
    return (int32_t)close(fd);
}

#endif /* LLAMADB_PAL_NET_H */
