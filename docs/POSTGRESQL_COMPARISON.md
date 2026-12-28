# LlamaDB vs PostgreSQL 17/18 — Perbandingan Arsitektur & Roadmap

Dokumen ini membandingkan **LlamaDB `v0.1.0.0`** (engine eksperimental baru berbasis **Goose**) secara jujur dan objektif terhadap **PostgreSQL 17/18** pada tiap subsistem utama.

---

## Ringkasan Per Subsistem

| Subsistem | Standar PostgreSQL 17/18 | Status LlamaDB `v0.1.0.0` | Prioritas Menuju `v0.2.0.0+` |
|---|---|---|---|
| **Storage Page** | 8 KB Slotted Page, default data checksum aktif (PG 18), FSM & VM | ✅ **8 KB Slotted Page + CRC32C checksum aktif default** (`page.goose`) | Tambah FSM & Visibility Map |
| **Buffer Pool** | Shared buffers, Clock-sweep eviction, SLRU cache banks (PG 17) | ✅ **64-frame Clock eviction** (512 KB flat slab, zero-GC) | Perbesar pool & per-page latch |
| **Indexing** | B+Tree, GIN, GiST, BRIN, Hash, B-Tree skip scan (PG 18) | ✅ **Persistent 64-way B+Tree** (multi-level split + leaf sibling scan) | Secondary index multi-kolom |
| **WAL & Recovery** | Append-only WAL, CRC32C, checkpoint, PITR, WAL summarization (PG 17) | ✅ **Append-only `.wal` + CRC32C + auto-truncate torn tail + `CHECKPOINT` + `kill -9` durability** | ARIES redo/undo replay otomatis penuh |
| **MVCC & TX** | Row versioning (`xmin`/`xmax`), Snapshot Isolation, `SAVEPOINT` | ✅ **`xmin`/`xmax` tuple hdr, atomic `ROLLBACK`, `SAVEPOINT`/`ROLLBACK TO`/`RELEASE`, orphan TX auto-rollback** | Concurrent Snapshot Isolation antar TX |
| **VACUUM** | TidStore (PG 17), AIO `io_uring` (PG 18), eager freezing, autovacuum | ✅ **Physical `VACUUM [table]`** (compaction + guard di luar transaksi aktif) | Autovacuum background |
| **Auth & Security** | **SCRAM-SHA-256 (SASL)** default; **MD5 deprecated di PG 18**; OAuth 2.0 | ✅ **SCRAM-SHA-256 (SASL, RFC 5802/7677)** mutual auth default (`PBKDF2 4096`, CSPRNG salt+nonce, constant-time verify, teruji via `/usr/bin/psql`) | TLS / OAuth 2.0 |
| **Wire Protocol** | PG Wire v3 (Simple + Extended Query, Binary format, Copy) | ✅ **Simple (`'Q'`) + Extended (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync`), `NULL` (`-1`), comment-safe splitter** | Binary format & `COPY` streaming |
| **Concurrency** | Multi-process + parallel query + fine-grained locking | 🟡 **Single-process `poll()` multiplexing** (max 32 koneksi simultan, `ClientState` terisolasi, `SO_RCVTIMEO` 5s) | Worker threads / `io_uring` |
| **SQL Engine** | Full ANSI SQL, CTE, window functions, subquery, CBO, JSONB, `uuidv7()` | ✅ `PK`/`UNIQUE`/`NOT NULL`, `NULL`, `INNER`/`LEFT JOIN`, `GROUP BY`/`HAVING`, `IN`/`NOT IN`/`BETWEEN`/`LIKE`, `AND`/`OR`, `DISTINCT`, `ORDER BY`, `LIMIT`/`OFFSET`, `ALTER TABLE`, `DESCRIBE`, `EXPLAIN`, `SHOW STATS`, **`uuidv7()` (RFC 9562)** | Subquery, CTE, `FLOAT`/`TIMESTAMP`, CBO histogram |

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
1. **SCRAM-SHA-256 (SASL)** menggantikan MD5 auth sebagai default.
2. **ARIES Redo/Undo Replay** otomatis dari `.wal` untuk transaksi terpotong saat crash.
3. **Tipe data tambahan:** `FLOAT64`, `TIMESTAMP`, `UUID` (`uuidv7()` ala PG 18), dan overflow/TOAST page untuk teks panjang (>256 byte).
4. **Secondary Index & Cost-Based Optimizer (CBO)** berbasis statistik tabel.
5. **Subquery, `CTE` (`WITH ... AS`), dan `RIGHT`/`FULL JOIN`**.
