/*
 * LlamaDB Platform Abstraction Layer — File I/O (POSIX)
 * Minimal C FFI shim for Goose (extern fn).
 *
 * All core database logic stays in pure Goose; only direct OS calls
 * (open, pread, pwrite, fdatasync, fstat, close) live here.
 */
#ifndef LLAMADB_PAL_IO_H
#define LLAMADB_PAL_IO_H

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* Copies a Goose byte slice into a NUL-terminated stack buffer (or heap if long). */
static char *llamadb_cstr_from_slice(sl_u8 s, char *stack_buf, size_t stack_cap) {
    size_t n = (size_t)s.len;
    char *p = (n + 1 <= stack_cap) ? stack_buf : (char *)malloc(n + 1);
    if (!p) return NULL;
    if (n > 0) memcpy(p, s.data, n);
    p[n] = '\0';
    return p;
}

static void llamadb_cstr_free(char *p, char *stack_buf) {
    if (p && p != stack_buf) free(p);
}

/*
 * Opens or creates a database file for read/write.
 * Returns a non-negative file descriptor on success, or -1 on error.
 */
static int32_t pal_file_open(sl_u8 path, int32_t create) {
    char sbuf[512];
    char *cpath = llamadb_cstr_from_slice(path, sbuf, sizeof(sbuf));
    if (!cpath) return -1;
    int flags = O_RDWR | (create ? O_CREAT : 0) | O_NOFOLLOW | O_CLOEXEC;
    /* Owner-only permissions (0600) to protect database and WAL files on shared hosts. */
    int fd = open(cpath, flags, 0600);
    llamadb_cstr_free(cpath, sbuf);
    return (int32_t)fd;
}

/* Closes a file descriptor. Returns 0 on success, -1 on error. */
static int32_t pal_file_close(int32_t fd) {
    if (fd < 0) return -1;
    return (int32_t)close(fd);
}

/*
 * Reads up to buf.len bytes from offset without modifying the file cursor.
 * Handles short reads and EINTR cleanly.
 * Returns number of bytes read, or -1 on error.
 */
static int64_t pal_file_pread(int32_t fd, sl_u8 buf, int64_t offset) {
    if (fd < 0 || offset < 0) return -1;
    int64_t total = 0;
    while (total < buf.len) {
        ssize_t n = pread(fd, buf.data + total, (size_t)(buf.len - total), (off_t)(offset + total));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) break; /* EOF */
        total += (int64_t)n;
    }
    return total;
}

/*
 * Writes all buf.len bytes at offset without modifying the file cursor.
 * Handles short writes and EINTR cleanly.
 * Returns number of bytes written, or -1 on error.
 */
static int64_t pal_file_pwrite(int32_t fd, sl_u8 buf, int64_t offset) {
    if (fd < 0 || offset < 0) return -1;
    int64_t total = 0;
    while (total < buf.len) {
        ssize_t n = pwrite(fd, buf.data + total, (size_t)(buf.len - total), (off_t)(offset + total));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        total += (int64_t)n;
    }
    return total;
}

/* Flushes file data to stable storage (fdatasync on Linux). Returns 0 or -1. */
static int32_t pal_file_sync(int32_t fd) {
    if (fd < 0) return -1;
#ifdef __linux__
    return (int32_t)fdatasync(fd);
#else
    return (int32_t)fsync(fd);
#endif
}

/* Returns current file size in bytes, or -1 on error. */
static int64_t pal_file_size(int32_t fd) {
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0) return -1;
    return (int64_t)st.st_size;
}

/* Truncates a file to `new_size` bytes (used to trim torn WAL tails). Returns 0 or -1. */
static int32_t pal_file_truncate(int32_t fd, int64_t new_size) {
    if (fd < 0 || new_size < 0) return -1;
    return (int32_t)ftruncate(fd, (off_t)new_size);
}

/* Unlinks (deletes) a file path. Returns 0 on success, -1 on error. */
static int32_t pal_file_remove(sl_u8 path) {
    char sbuf[512];
    char *cpath = llamadb_cstr_from_slice(path, sbuf, sizeof(sbuf));
    if (!cpath) return -1;
    int rc = unlink(cpath);
    llamadb_cstr_free(cpath, sbuf);
    return (int32_t)rc;
}

/* Exact IEEE-754 64-bit float <-> u64 bitcast helpers (zero precision loss, zero UB). */
static uint64_t pal_f64_to_u64(double x) {
    uint64_t u = 0;
    memcpy(&u, &x, sizeof(u));
    return u;
}

static double pal_u64_to_f64(uint64_t u) {
    double x = 0.0;
    memcpy(&x, &u, sizeof(x));
    return x;
}

#endif /* LLAMADB_PAL_IO_H */
