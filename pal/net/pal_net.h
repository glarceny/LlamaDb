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
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#ifdef LLAMADB_ENABLE_TLS
#include <openssl/err.h>
#include <openssl/ssl.h>

static SSL_CTX *g_tls_ctx = NULL;
static SSL *g_ssl_table[1024];

static int32_t pal_tls_init(sl_u8 cert_path, sl_u8 key_path) {
    char cbuf[512], kbuf[512];
    if (cert_path.len <= 0 || cert_path.len >= (int64_t)sizeof(cbuf)) return -1;
    if (key_path.len <= 0 || key_path.len >= (int64_t)sizeof(kbuf)) return -1;
    memcpy(cbuf, cert_path.data, (size_t)cert_path.len);
    cbuf[cert_path.len] = '\0';
    memcpy(kbuf, key_path.data, (size_t)key_path.len);
    kbuf[key_path.len] = '\0';

    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return -1;
    if (!SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION)) {
        SSL_CTX_free(ctx);
        return -1;
    }
    if (SSL_CTX_use_certificate_chain_file(ctx, cbuf) <= 0) {
        SSL_CTX_free(ctx);
        return -1;
    }
    if (SSL_CTX_use_PrivateKey_file(ctx, kbuf, SSL_FILETYPE_PEM) <= 0) {
        SSL_CTX_free(ctx);
        return -1;
    }
    if (!SSL_CTX_check_private_key(ctx)) {
        SSL_CTX_free(ctx);
        return -1;
    }
    if (g_tls_ctx) SSL_CTX_free(g_tls_ctx);
    g_tls_ctx = ctx;
    /* Prevent abruptly disconnected TLS peers from killing the server via SIGPIPE. */
    signal(SIGPIPE, SIG_IGN);
    return 0;
}

static int32_t pal_tls_enabled(void) {
    return g_tls_ctx ? 1 : 0;
}

static int32_t pal_tls_accept(int32_t fd) {
    if (!g_tls_ctx || fd < 0 || fd >= 1024) return -1;
    SSL *ssl = SSL_new(g_tls_ctx);
    if (!ssl) return -1;
    if (SSL_set_fd(ssl, fd) != 1 || SSL_accept(ssl) != 1) {
        SSL_free(ssl);
        return -1;
    }
    g_ssl_table[fd] = ssl;
    return 0;
}
#else
static int32_t pal_tls_init(sl_u8 cert_path, sl_u8 key_path) {
    (void)cert_path; (void)key_path;
    return -1;
}
static int32_t pal_tls_enabled(void) { return 0; }
static int32_t pal_tls_accept(int32_t fd) { (void)fd; return -1; }
#endif

/* Opens a Unix Domain Socket listener (owner-only 0600, bypasses TCP/IP stack). */
static int32_t pal_unix_listen(sl_u8 path) {
    if (path.len <= 0 || path.len >= (int64_t)sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path.data, (size_t)path.len);
    unlink(addr.sun_path);
    /* Restrict socket creation atomically to owner-only (0600) with zero race window. */
    mode_t old_mask = umask(0177);
    int brc = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
    umask(old_mask);
    if (brc != 0) {
        close(fd);
        return -1;
    }
    chmod(addr.sun_path, 0600);
    if (listen(fd, 32) != 0) {
        unlink(addr.sun_path);
        close(fd);
        return -1;
    }
    return (int32_t)fd;
}

/* Cryptographically secure random bytes (CSPRNG) for auth salts. */
static int32_t pal_random_bytes(sl_u8 out) {
    if (out.len <= 0) return -1;
    int64_t done = 0;
    while (done < out.len) {
        size_t chunk = (size_t)(out.len - done);
        if (chunk > 256) chunk = 256;
        if (getentropy(out.data + done, chunk) != 0) return -1;
        done += (int64_t)chunk;
    }
    return (int32_t)done;
}

/* Returns 1 if fd is readable within timeout_ms, 0 on timeout, -1 on error. */
static int32_t pal_fd_poll_read(int32_t fd, int32_t timeout_ms) {
    if (fd < 0) return -1;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    for (;;) {
        int rc = poll(&pfd, 1, timeout_ms);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        return (rc > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR))) ? 1 : 0;
    }
}

/*
 * Single poll() over listen_fd + up to 32 client fds.
 * Wakes immediately (microseconds) when ANY socket is readable.
 * Returns number of ready descriptors (or -1 on error).
 * Sets ready_mask[0] = 1 if listen_fd is readable; ready_mask[1+i] = 1 (readable) / -1 (err).
 */
static int32_t pal_poll_all(int32_t listen_fd, sl_u8 fds_bytes, int32_t client_count, sl_u8 ready_mask, int32_t timeout_ms) {
    if (client_count < 0 || client_count > 32 || fds_bytes.len < client_count * 4 || ready_mask.len < client_count + 1) {
        return -1;
    }
    struct pollfd pfds[33];
    pfds[0].fd = listen_fd;
    pfds[0].events = POLLIN;
    pfds[0].revents = 0;
    for (int32_t i = 0; i < client_count; i++) {
        int32_t cfd = 0;
        memcpy(&cfd, fds_bytes.data + i * 4, 4);
        pfds[1 + i].fd = cfd;
        pfds[1 + i].events = POLLIN;
        pfds[1 + i].revents = 0;
    }
    memset(ready_mask.data, 0, (size_t)(client_count + 1));
    for (;;) {
        int rc = poll(pfds, (nfds_t)(1 + client_count), timeout_ms);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (rc == 0) return 0;
        if (pfds[0].revents & (POLLIN | POLLERR)) ready_mask.data[0] = 1;
        for (int32_t i = 0; i < client_count; i++) {
            short re = pfds[1 + i].revents;
            if (re & (POLLIN | POLLHUP)) ready_mask.data[1 + i] = 1;
            else if (re & (POLLERR | POLLNVAL)) ready_mask.data[1 + i] = 2;
        }
        return (int32_t)rc;
    }
}

/* Minimal RFC 1321 MD5 for PostgreSQL Wire Protocol v3 AuthenticationMD5Password. */
static void llamadb_md5_raw(const uint8_t *msg, size_t len, uint8_t out[16]) {
    static const uint32_t k[64] = {
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
        0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
        0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
        0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391
    };
    static const uint32_t r[64] = {
        7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
        5, 9,14,20,5, 9,14,20,5, 9,14,20,5, 9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
        6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21
    };
    uint32_t h0 = 0x67452301u, h1 = 0xefcdab89u, h2 = 0x98badcfeu, h3 = 0x10325476u;
    size_t new_len = len + 1;
    while ((new_len % 64) != 56) new_len++;
    size_t total_len = new_len + 8;
    uint8_t *buf = (uint8_t *)calloc(total_len, 1);
    if (!buf) { memset(out, 0, 16); return; }
    if (len > 0) memcpy(buf, msg, len);
    buf[len] = 0x80;
    uint64_t bits = (uint64_t)len * 8ULL;
    for (int i = 0; i < 8; i++) buf[new_len + i] = (uint8_t)((bits >> (8 * i)) & 0xFF);
    for (size_t off = 0; off < total_len; off += 64) {
        uint32_t w[16];
        for (int i = 0; i < 16; i++) {
            const uint8_t *p = buf + off + i * 4;
            w[i] = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
        }
        uint32_t a = h0, b = h1, c = h2, d = h3;
        for (int i = 0; i < 64; i++) {
            uint32_t f, g;
            if (i < 16) { f = (b & c) | ((~b) & d); g = (uint32_t)i; }
            else if (i < 32) { f = (d & b) | ((~d) & c); g = (uint32_t)((5 * i + 1) % 16); }
            else if (i < 48) { f = b ^ c ^ d; g = (uint32_t)((3 * i + 5) % 16); }
            else { f = c ^ (b | (~d)); g = (uint32_t)((7 * i) % 16); }
            uint32_t tmp = d;
            d = c;
            c = b;
            uint32_t x = a + f + k[i] + w[g];
            b = b + ((x << r[i]) | (x >> (32 - r[i])));
            a = tmp;
        }
        h0 += a; h1 += b; h2 += c; h3 += d;
    }
    free(buf);
    uint32_t hs[4] = { h0, h1, h2, h3 };
    for (int i = 0; i < 4; i++) {
        out[i * 4 + 0] = (uint8_t)(hs[i] & 0xFF);
        out[i * 4 + 1] = (uint8_t)((hs[i] >> 8) & 0xFF);
        out[i * 4 + 2] = (uint8_t)((hs[i] >> 16) & 0xFF);
        out[i * 4 + 3] = (uint8_t)((hs[i] >> 24) & 0xFF);
    }
}

/* Computes lowercase hex MD5 digest (32 bytes) into out (must be >= 32 bytes). */
static int32_t pal_md5_hex(sl_u8 input, sl_u8 out) {
    static const char hex[] = "0123456789abcdef";
    if (out.len < 32) return -1;
    uint8_t digest[16];
    llamadb_md5_raw(input.data, (size_t)input.len, digest);
    for (int i = 0; i < 16; i++) {
        out.data[i * 2]     = (uint8_t)hex[(digest[i] >> 4) & 0xF];
        out.data[i * 2 + 1] = (uint8_t)hex[digest[i] & 0xF];
    }
    return 32;
}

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
        /* Guard against slowloris / stalled-reader DoS freezing the event loop. */
        struct timeval tv;
        tv.tv_sec = 5;
        tv.tv_usec = 0;
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        return (int32_t)cfd;
    }
}

/* Reads up to buf.len bytes from socket (or active TLS session). Returns >0, 0 on EOF, or -1 on error. */
static int64_t pal_tcp_read(int32_t fd, sl_u8 buf) {
    if (fd < 0 || buf.len <= 0) return -1;
#ifdef LLAMADB_ENABLE_TLS
    if (fd < 1024 && g_ssl_table[fd]) {
        int chunk = (buf.len > 65536) ? 65536 : (int)buf.len;
        int n = SSL_read(g_ssl_table[fd], buf.data, chunk);
        return (n > 0) ? (int64_t)n : (n == 0 ? 0 : -1);
    }
#endif
    for (;;) {
        ssize_t n = recv(fd, buf.data, (size_t)buf.len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        return (int64_t)n;
    }
}

/* Reads exactly buf.len bytes (or active TLS session). Returns buf.len on success, 0 on EOF, -1 on error. */
static int64_t pal_tcp_read_exact(int32_t fd, sl_u8 buf) {
    if (fd < 0) return -1;
    int64_t total = 0;
#ifdef LLAMADB_ENABLE_TLS
    if (fd < 1024 && g_ssl_table[fd]) {
        while (total < buf.len) {
            int64_t rem = buf.len - total;
            int chunk = (rem > 65536) ? 65536 : (int)rem;
            int n = SSL_read(g_ssl_table[fd], buf.data + total, chunk);
            if (n <= 0) return (n == 0) ? 0 : -1;
            total += (int64_t)n;
        }
        return total;
    }
#endif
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

/* Writes all buf.len bytes to socket (or active TLS session). Returns buf.len on success or -1 on error. */
static int64_t pal_tcp_write_all(int32_t fd, sl_u8 buf) {
    if (fd < 0) return -1;
    int64_t total = 0;
#ifdef LLAMADB_ENABLE_TLS
    if (fd < 1024 && g_ssl_table[fd]) {
        while (total < buf.len) {
            int64_t rem = buf.len - total;
            int chunk = (rem > 65536) ? 65536 : (int)rem;
            int n = SSL_write(g_ssl_table[fd], buf.data + total, chunk);
            if (n <= 0) return -1;
            total += (int64_t)n;
        }
        return total;
    }
#endif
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
#ifdef LLAMADB_ENABLE_TLS
    if (fd < 1024 && g_ssl_table[fd]) {
        SSL_shutdown(g_ssl_table[fd]);
        SSL_free(g_ssl_table[fd]);
        g_ssl_table[fd] = NULL;
    }
#endif
    return (int32_t)close(fd);
}

/* Sleeps for ms milliseconds (used for auth failure backoff against brute-force). */
static void pal_sleep_ms(int32_t ms) {
    if (ms <= 0) return;
    poll(NULL, 0, ms);
}

#endif /* LLAMADB_PAL_NET_H */
