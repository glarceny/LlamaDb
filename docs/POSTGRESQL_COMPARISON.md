# LlamaDB vs PostgreSQL 17/18 — Perbandingan Arsitektur & Roadmap

Dokumen ini membandingkan **LlamaDB `v0.1.4.0`** (engine eksperimental baru berbasis **Goose**) secara jujur dan objektif terhadap **PostgreSQL 17/18** pada tiap subsistem utama.

---

## Ringkasan Per Subsistem

| Subsistem | Standar PostgreSQL 17/18 | Status LlamaDB `v0.1.4.0` | Prioritas Menuju `v0.2.0.0+` |
|---|---|---|---|
| **Storage Page** | 8 KB Slotted Page, default data checksum aktif (PG 18), FSM & VM | ✅ **8 KB Slotted Page + CRC32C checksum disegel saat flush (`0600` owner-only)** (`page.goose`, `buffer.goose`) | Tambah FSM & Visibility Map |
| **Buffer Pool** | Shared buffers, Clock-sweep eviction, SLRU cache banks (PG 17) | ✅ **64-frame Clock eviction** (512 KB flat slab, zero-GC) + **O(1) direct-mapped lookup cache** | Perbesar pool & per-page latch |
| **Indexing** | B+Tree, GIN, GiST, BRIN, Hash, B-Tree skip scan (PG 18) | ✅ **Persistent 300-way primary + up to 4 secondary B+Trees per table (`INT64` & FNV-1a `TEXT` hash w/ exact-byte check, `CREATE [UNIQUE] INDEX` / `DROP INDEX`, `"SEC2"` catalog w/ `"SEC1"` read compat, O(log N) lookup, `VACUUM` rebuild)** | Composite multi-column indexes |
| **WAL & Recovery** | Append-only WAL, CRC32C, checkpoint, PITR, WAL summarization (PG 17) | ✅ **Append-only `.wal` (`0600`) + 16 KB write buffer + CRC32C + auto-truncate torn tail + `CHECKPOINT` + `kill -9` durability** | ARIES redo/undo replay otomatis penuh |
| **MVCC & TX** | Row versioning (`xmin`/`xmax`), Snapshot Isolation, `SAVEPOINT` | ✅ **`xmin`/`xmax` MVCC Snapshot Read Visibility** (concurrent readers non-blocking, no dirty reads, `25001` single-writer guard), atomic `ROLLBACK`, `SAVEPOINT`/`ROLLBACK TO`/`RELEASE`, orphan TX auto-rollback | Multi-writer per-row locking |
| **VACUUM** | TidStore (PG 17), AIO `io_uring` (PG 18), eager freezing, autovacuum | ✅ **Physical `VACUUM [table]`** (compaction + guard di luar transaksi aktif) | Autovacuum background |
| **Auth & Security** | **SCRAM-SHA-256 (SASL)** default, **TLS 1.2/1.3**, OAuth 2.0 | ✅ **SCRAM-SHA-256 (SASL, RFC 5802/7677)** mutual auth + **stored SCRAM verifiers (`"ROL2"`, zero plaintext role passwords)** + **native OpenSSL TLS 1.2/1.3** (`--ssl-cert`/`--ssl-key`, 64 KB chunks) + **multi-user RBAC & per-table ACL (`"ACL1"`, incl. `JOIN` targets, `42501`)** + **`0600` + `O_NOFOLLOW`** + fail-closed `--bind-all` + `SO_RCVTIMEO`/`SO_SNDTIMEO` 5s + CSPRNG `BackendKeyData` + uniform 250 ms backoff | Row-Level Security (RLS) & mTLS |
| **Wire Protocol** | PG Wire v3 (TCP, Unix socket, Simple + Extended Query, Binary, Copy) | ✅ **TCP + Unix Domain Socket (`--unix`, atomic `0600`)**, single-`send()` coalesced responses (`T`/`D`/`C`/`Z`), Simple (`'Q'`) + Extended (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync`), `NULL` (`-1`) | Binary format & `COPY` streaming |
| **Concurrency** | Multi-process + parallel query + fine-grained locking | 🟡 **Single-process `poll()` multiplexing** (max 32 koneksi simultan, `ClientState` terisolasi, `SO_RCVTIMEO` 5s, non-blocking MVCC readers) | Worker threads / `io_uring` |
| **SQL Engine** | Full ANSI SQL, CTE, window functions, subquery, CBO, JSONB, `uuidv7()` | ✅ **`INT64`, `FLOAT64` (`OID 701`), `TEXT`, `BOOL`, `NULL`**, `PK`/`UNIQUE`/`NOT NULL`/**`FOREIGN KEY` (`RESTRICT`/`CASCADE`, `"FK01"`)**, `INNER`/`LEFT`/`RIGHT`/`FULL OUTER JOIN`, `GROUP BY`/`HAVING`, `IN`/`NOT IN`/`BETWEEN`/`LIKE`, `AND`/`OR`, `DISTINCT`, `ORDER BY`, `LIMIT`/`OFFSET`, `ALTER TABLE`, `TRUNCATE`, `ON CONFLICT DO NOTHING`, **`DUMP`**, **`ANALYZE`**, **`SHOW ALL`/`SHOW INDEXES`**, **`psql \dt`/`\l`/`\du`**, `DESCRIBE`, `EXPLAIN`, **`uuidv7()` (RFC 9562)** | Subquery, CTE, TOAST, CBO histogram |

---

## Temuan Riset Penting dari PostgreSQL 17/18

1. **Data Checksum Default (PG 18):**
   - PG 18 baru menjadikan data checksum aktif *default* saat `initdb`.
   - **LlamaDB sudah selaras sejak v0.0.1.0** — setiap page 8 KB & WAL record wajib dilindungi **CRC32C Castagnoli**.
2. **SCRAM-SHA-256 (SASL, PG 18 Default):**
   - PostgreSQL 18 resmi mendeprekasi `md5`. **LlamaDB sudah mengimplementasikan penuh `SCRAM-SHA-256` (`AuthenticationSASL` code `10` → `11` → `12` → `0`)** lengkap dengan mutual authentication (`ServerSignature`) dan teruji langsung dengan `/usr/bin/psql`.
3. **TidStore & Single-Pass VACUUM (PG 17):**
   - LlamaDB saat ini sudah memiliki physical compaction (`VACUUM [table]`) dan menolak `VACUUM` di dalam transaksi aktif (sama seperti PostgreSQL).
   - Langkah selanjutnya: Visibility Map agar query scan & `VACUUM` bisa melompati page yang 100% *all-visible*.
4. **Asynchronous I/O (`io_uring`) (PG 18):**
   - Karena LlamaDB sudah memisahkan semua I/O ke `pal/io/`, migrasi ke `io_uring` di Linux dapat dilakukan murni di dalam `pal/io/` tanpa mengubah satu baris pun logika SQL/B+Tree di Goose.
5. **Kelebihan Unik Arsitektur LlamaDB (Goose):**
   - Tanpa Garbage Collector dan tanpa heap allocator tradisional — struktur data *flat/inline* dengan arena/stack yang dikelola compiler Goose.
   - Binary native sangat ringan dan cepat di-compile.

---

## Roadmap Berikutnya (`v0.2.0.0`)
1. **ARIES Redo/Undo Replay** otomatis dari `.wal` untuk transaksi terpotong saat crash.
2. **Multi-writer concurrency** (per-row / per-page locking) di atas MVCC snapshot read yang sudah berjalan.
3. **Tipe data & storage lanjutan:** `TIMESTAMP`, dan overflow/TOAST page untuk teks/JSON panjang (>256 byte).
4. **Multi-index per tabel & Cost-Based Optimizer (CBO)** berbasis statistik tabel.
5. **Subquery, `CTE` (`WITH ... AS`), dan window functions**, serta **RBAC (`CREATE ROLE`, `GRANT`/`REVOKE`)**.
