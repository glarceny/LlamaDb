# Security Policy

LlamaDB (`v0.1.3.0`) is an **early-stage / experimental** relational database engine written in Goose. It is **not yet recommended for critical production workloads storing sensitive regulated data**, though it implements strong foundational security controls.

## Implemented Security Controls
- **Transport Encryption:** Native OpenSSL **TLS 1.2/1.3** (`--ssl-cert <pem> --ssl-key <pem>`), minimum TLS 1.2 enforced, `SIGPIPE`-safe abrupt disconnect handling, tested against `/usr/bin/psql sslmode=require` (`TLSv1.3`, `TLS_AES_256_GCM_SHA384`).
- **Authentication:** **`SCRAM-SHA-256` (SASL, RFC 5802/7677)** mutual authentication using PBKDF2-HMAC-SHA-256 (4096 iterations), OS CSPRNG (`getentropy`) salt & server nonce, RFC 5802 GS2 header validation (`n,,`/`y,,`), constant-time digest verification, `LLAMADB_PASSWORD` env var (avoiding `--password` exposure in `ps aux`), **stored SCRAM-SHA-256 verifiers (`salt`, `StoredKey`, `ServerKey` in `"ROL2"` — zero plaintext role passwords at rest)**, and uniform **250 ms brute-force backoff** on failed logins.
- **Fail-Closed Network Defaults:** `llamad` refuses `--bind-all` (`0.0.0.0`) without `LLAMADB_PASSWORD` unless `--insecure-trust` is explicitly passed. Unknown usernames are rejected (`28000`) whenever RBAC roles are configured. Default bind is `127.0.0.1` or owner-only Unix domain socket.
- **File & Socket Permissions:** `.ldb`, `.wal`, and `--unix` socket files are created **owner-only (`0600`)** with **`O_NOFOLLOW | O_CLOEXEC`** (symlink attack guard) and atomic `umask(0177)` around socket `bind()`.
- **Protocol & Memory Bounds Hardening:**
  - `SO_RCVTIMEO` (5s) slowloris / partial-frame DoS guard.
  - Per-connection CSPRNG `BackendKeyData` cancel secret.
  - Strict `Bind` parameter bounds validation (`08P01`).
  - Hard statement length limits (`Parse` >1024B / `Bind` >2048B rejected with `54000`, never silently truncated).
  - Hard lexer string literal cap (`>256B` rejected with `TOK_ERROR`, never silently truncated).
  - Strict `catalog::load()` bounds validation on all lengths & counts.
  - `MAX_WAL_PAYLOAD = 16 MB` and overflow guard in `wal::open()`.
- **Transactional Integrity:**
  - `DROP TABLE`, `TRUNCATE TABLE`, `ALTER TABLE`, and `VACUUM` are rejected inside active transactions to prevent irreversible catalog mutations outside the undo log.
  - MVCC snapshot read isolation prevents dirty reads from concurrent clients while serializing writes (`25001`).
  - Orphan transactions are automatically rolled back on abrupt client disconnect.
- **Data Integrity:** Mandatory Castagnoli **CRC32C** checksums on every 8 KB page (sealed on flush, verified on disk read) and every WAL record.

## Known Security Limitations
- No Row-Level Security (RLS) yet; per-table ACL does not cover JOIN target tables separately.
- No certificate-based client mTLS enforcement yet.
- No automated external security audit or continuous fuzzing campaign completed yet.
- No full ARIES redo/undo replay for mid-transaction crashes.

## Hardening Checklist for Operators
1. Always set `LLAMADB_PASSWORD` via environment variable (never `--password`).
2. Always enable `--ssl-cert` and `--ssl-key` when binding beyond `127.0.0.1` / Unix socket.
3. Prefer `--unix /path/to/llamad.sock` for local co-located services.
4. Run `llamad` under a dedicated low-privilege OS user.

## Reporting a Vulnerability
Please report security issues privately via GitHub Security Advisories on the repository rather than opening a public issue with exploit details.
