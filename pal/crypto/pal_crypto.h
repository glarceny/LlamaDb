/*
 * LlamaDB Platform Abstraction Layer — Cryptography & Identifiers
 * Implements:
 *   - FIPS 180-4 SHA-256
 *   - RFC 2104 HMAC-SHA-256
 *   - RFC 2898 PBKDF2-HMAC-SHA-256 (for PostgreSQL 18 SCRAM-SHA-256 SASL)
 *   - RFC 4648 Base64 encode/decode
 *   - RFC 9562 UUIDv7 (PostgreSQL 18 headline feature)
 */
#ifndef LLAMADB_PAL_CRYPTO_H
#define LLAMADB_PAL_CRYPTO_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <time.h>

static uint32_t ldb_rotr32(uint32_t x, int n) {
    return (x >> n) | (x << (32 - n));
}

static void ldb_sha256_raw(const uint8_t *msg, size_t len, uint8_t out[32]) {
    static const uint32_t k[64] = {
        0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
        0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
        0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
        0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
        0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
        0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
        0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
        0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
    };
    uint32_t h[8] = {
        0x6a09e667u,0xbb67ae85u,0x3c6ef372u,0xa54ff53au,
        0x510e527fu,0x9b05688cu,0x1f83d9abu,0x5be0cd19u
    };
    size_t pad_len = len + 1;
    while ((pad_len % 64) != 56) pad_len++;
    size_t total = pad_len + 8;
    uint8_t *buf = (uint8_t *)calloc(total, 1);
    if (!buf) { memset(out, 0, 32); return; }
    if (len > 0) memcpy(buf, msg, len);
    buf[len] = 0x80;
    uint64_t bits = (uint64_t)len * 8ULL;
    for (int i = 0; i < 8; i++) buf[pad_len + i] = (uint8_t)((bits >> (56 - 8 * i)) & 0xFF);
    for (size_t off = 0; off < total; off += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; i++) {
            const uint8_t *p = buf + off + i * 4;
            w[i] = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
        }
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = ldb_rotr32(w[i-15], 7) ^ ldb_rotr32(w[i-15], 18) ^ (w[i-15] >> 3);
            uint32_t s1 = ldb_rotr32(w[i-2], 17) ^ ldb_rotr32(w[i-2], 19) ^ (w[i-2] >> 10);
            w[i] = w[i-16] + s0 + w[i-7] + s1;
        }
        uint32_t a=h[0], b=h[1], c=h[2], d=h[3], e=h[4], f=h[5], g=h[6], hh=h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = ldb_rotr32(e, 6) ^ ldb_rotr32(e, 11) ^ ldb_rotr32(e, 25);
            uint32_t ch = (e & f) ^ ((~e) & g);
            uint32_t t1 = hh + S1 + ch + k[i] + w[i];
            uint32_t S0 = ldb_rotr32(a, 2) ^ ldb_rotr32(a, 13) ^ ldb_rotr32(a, 22);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = S0 + maj;
            hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
        }
        h[0]+=a; h[1]+=b; h[2]+=c; h[3]+=d; h[4]+=e; h[5]+=f; h[6]+=g; h[7]+=hh;
    }
    free(buf);
    for (int i = 0; i < 8; i++) {
        out[i*4+0] = (uint8_t)((h[i] >> 24) & 0xFF);
        out[i*4+1] = (uint8_t)((h[i] >> 16) & 0xFF);
        out[i*4+2] = (uint8_t)((h[i] >> 8) & 0xFF);
        out[i*4+3] = (uint8_t)(h[i] & 0xFF);
    }
}

static void ldb_hmac_sha256_raw(const uint8_t *key, size_t klen, const uint8_t *msg, size_t mlen, uint8_t out[32]) {
    uint8_t kblock[64];
    memset(kblock, 0, sizeof(kblock));
    if (klen > 64) {
        ldb_sha256_raw(key, klen, kblock);
    } else if (klen > 0) {
        memcpy(kblock, key, klen);
    }
    uint8_t *ibuf = (uint8_t *)malloc(64 + mlen);
    if (!ibuf) { memset(out, 0, 32); return; }
    for (int i = 0; i < 64; i++) ibuf[i] = kblock[i] ^ 0x36;
    if (mlen > 0) memcpy(ibuf + 64, msg, mlen);
    uint8_t ihash[32];
    ldb_sha256_raw(ibuf, 64 + mlen, ihash);
    free(ibuf);

    uint8_t obuf[64 + 32];
    for (int i = 0; i < 64; i++) obuf[i] = kblock[i] ^ 0x5c;
    memcpy(obuf + 64, ihash, 32);
    ldb_sha256_raw(obuf, sizeof(obuf), out);
}

static int32_t pal_sha256(sl_u8 msg, sl_u8 out) {
    if (out.len < 32) return -1;
    ldb_sha256_raw(msg.data, (size_t)msg.len, out.data);
    return 32;
}

static int32_t pal_hmac_sha256(sl_u8 key, sl_u8 msg, sl_u8 out) {
    if (out.len < 32) return -1;
    ldb_hmac_sha256_raw(key.data, (size_t)key.len, msg.data, (size_t)msg.len, out.data);
    return 32;
}

/* PBKDF2-HMAC-SHA-256 producing a single 32-byte derived key block (block 1). */
static int32_t pal_pbkdf2_sha256(sl_u8 pass, sl_u8 salt, int32_t iterations, sl_u8 out) {
    if (out.len < 32 || iterations <= 0) return -1;
    uint8_t *sbuf = (uint8_t *)malloc((size_t)salt.len + 4);
    if (!sbuf) return -1;
    if (salt.len > 0) memcpy(sbuf, salt.data, (size_t)salt.len);
    sbuf[salt.len + 0] = 0;
    sbuf[salt.len + 1] = 0;
    sbuf[salt.len + 2] = 0;
    sbuf[salt.len + 3] = 1;
    uint8_t u[32], t[32];
    ldb_hmac_sha256_raw(pass.data, (size_t)pass.len, sbuf, (size_t)salt.len + 4, u);
    free(sbuf);
    memcpy(t, u, 32);
    for (int32_t i = 1; i < iterations; i++) {
        uint8_t next[32];
        ldb_hmac_sha256_raw(pass.data, (size_t)pass.len, u, 32, next);
        memcpy(u, next, 32);
        for (int j = 0; j < 32; j++) t[j] ^= u[j];
    }
    memcpy(out.data, t, 32);
    return 32;
}

static int32_t pal_base64_encode(sl_u8 src, sl_u8 out) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    int64_t olen = ((src.len + 2) / 3) * 4;
    if (out.len < olen) return -1;
    int64_t i = 0, o = 0;
    while (i < src.len) {
        uint32_t a = src.data[i++];
        uint32_t b = (i < src.len) ? src.data[i++] : 0;
        uint32_t c = (i < src.len) ? src.data[i++] : 0;
        uint32_t v = (a << 16) | (b << 8) | c;
        out.data[o++] = (uint8_t)tbl[(v >> 18) & 0x3F];
        out.data[o++] = (uint8_t)tbl[(v >> 12) & 0x3F];
        out.data[o++] = (uint8_t)tbl[(v >> 6) & 0x3F];
        out.data[o++] = (uint8_t)tbl[v & 0x3F];
    }
    int rem = (int)(src.len % 3);
    if (rem == 1) { out.data[o - 1] = '='; out.data[o - 2] = '='; }
    else if (rem == 2) { out.data[o - 1] = '='; }
    return (int32_t)o;
}

static int32_t ldb_b64_val(uint8_t c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static int32_t pal_base64_decode(sl_u8 src, sl_u8 out) {
    int64_t o = 0;
    int64_t i = 0;
    while (i + 3 < src.len) {
        int32_t a = ldb_b64_val(src.data[i]);
        int32_t b = ldb_b64_val(src.data[i + 1]);
        int32_t c = (src.data[i + 2] == '=') ? 0 : ldb_b64_val(src.data[i + 2]);
        int32_t d = (src.data[i + 3] == '=') ? 0 : ldb_b64_val(src.data[i + 3]);
        if (a < 0 || b < 0 || c < 0 || d < 0) return -1;
        uint32_t v = ((uint32_t)a << 18) | ((uint32_t)b << 12) | ((uint32_t)c << 6) | (uint32_t)d;
        if (o >= out.len) return -1;
        out.data[o++] = (uint8_t)((v >> 16) & 0xFF);
        if (src.data[i + 2] != '=') {
            if (o >= out.len) return -1;
            out.data[o++] = (uint8_t)((v >> 8) & 0xFF);
        }
        if (src.data[i + 3] != '=') {
            if (o >= out.len) return -1;
            out.data[o++] = (uint8_t)(v & 0xFF);
        }
        i += 4;
    }
    return (int32_t)o;
}

/* Generates RFC 9562 UUIDv7 (time-ordered, PostgreSQL 18 standard) as 36-byte string. */
static int32_t pal_uuidv7(sl_u8 out) {
    static const char hex[] = "0123456789abcdef";
    if (out.len < 36) return -1;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t ms = (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
    uint8_t b[16];
    if (getentropy(b, sizeof(b)) != 0) return -1;
    b[0] = (uint8_t)((ms >> 40) & 0xFF);
    b[1] = (uint8_t)((ms >> 32) & 0xFF);
    b[2] = (uint8_t)((ms >> 24) & 0xFF);
    b[3] = (uint8_t)((ms >> 16) & 0xFF);
    b[4] = (uint8_t)((ms >> 8) & 0xFF);
    b[5] = (uint8_t)(ms & 0xFF);
    b[6] = (uint8_t)((b[6] & 0x0F) | 0x70); /* version 7 */
    b[8] = (uint8_t)((b[8] & 0x3F) | 0x80); /* variant RFC 4122 */
    int o = 0;
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) out.data[o++] = '-';
        out.data[o++] = (uint8_t)hex[(b[i] >> 4) & 0xF];
        out.data[o++] = (uint8_t)hex[b[i] & 0xF];
    }
    return 36;
}

static int32_t pal_crypto_random_bytes(sl_u8 out) {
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

#endif /* LLAMADB_PAL_CRYPTO_H */
