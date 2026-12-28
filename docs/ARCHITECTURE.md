# LlamaDB — Arsitektur Sistem

Dokumen ini adalah rancangan awal (brainstorming) untuk **LlamaDB**, sebuah sistem database relasional open-source yang dibangun dari nol dengan bahasa pemrograman **Goose** (`aardappel/goose`).

---

## 1. Prinsip Desain Utama

1. **Zero-GC & Arena-Oriented (Goose-Native)**
   - Memanfaatkan model memori Goose yang *stack/arena-based*, tanpa garbage collector dan tanpa heap fragmentation.
   - Setiap **query** dan **transaksi** memakai arena memori terisolasi yang langsung dibersihkan sekaligus (*bulk reset*) saat selesai.
2. **Modularitas Ketat (Layered Architecture)**
   - Dependensi hanya mengalir satu arah dari atas ke bawah.
   - Storage engine tidak tahu apa-apa tentang SQL; parser tidak tahu apa-apa tentang format byte di disk.
3. **Crash-Safe & ACID Sejak Fondasi**
   - Write-Ahead Log (WAL) ditulis lebih dulu sebelum data page di-flush (*Write-Ahead Rule*).
   - Setiap page dan WAL record dilindungi checksum (**CRC32C**).
4. **Minimal C FFI Boundary**
   - Karena stdlib Goose belum memiliki networking/async OS I/O bawaan, semua interaksi OS level rendah (TCP/Unix socket, `fsync`/`fdatasync`, `mmap`/`pread`/`pwrite`, *threading/sync*) dikumpulkan dalam satu modul tipis `pal/` (*Platform Abstraction Layer*).
   - Inti database (>90% logika engine) tetap ditulis murni dalam **Goose**.
5. **Ekosistem Ramah Developer (PostgreSQL Wire v3)**
   - Di fase server, LlamaDB menargetkan **PostgreSQL Wire Protocol v3**, sehingga client seperti `psql`, DBeaver, serta driver Python/JS/Go/Rust bisa terhubung tanpa harus menulis driver baru dari nol.

---

## 2. Diagram Arsitektur Berlapis

```mermaid
flowchart TD
    subgraph ClientLayer["Client & CLI"]
        CLI["llamasql CLI / Driver PG"]
    end

    subgraph NetworkLayer["Network & Session Layer"]
        PROTO["Wire Protocol (PG v3)"]
        AUTH["Auth (SCRAM-SHA-256) & Roles"]
        SESSION["Session Manager & Pool"]
    end

    subgraph SQLLayer["SQL Engine"]
        LEX["Lexer & Parser"]
        BIND["Binder / Semantic Analyzer"]
        OPT["Query Optimizer (Rule + Cost)"]
        EXEC["Execution Engine (Vectorized / Batch)"]
    end

    subgraph TxLayer["Transaction & Concurrency"]
        TXM["Tx Manager & MVCC"]
        LOCK["Lock Manager"]
        SNAP["Snapshot Visibility"]
    end

    subgraph StorageLayer["Storage & Durability"]
        CAT["System Catalog"]
        IDX["Index Engine (B+Tree)"]
        HEAP["Table Heap & Slotted Pages"]
        BUF["Buffer Pool Manager"]
        WAL["WAL & Crash Recovery (ARIES)"]
    end

    subgraph PlatformLayer["Platform Abstraction (Goose + Minimal C FFI)"]
        PAL["File I/O, fsync, Sockets, epoll/io_uring, Atomics"]
    end

    CLI --> PROTO
    PROTO --> AUTH --> SESSION
    SESSION --> LEX --> BIND --> OPT --> EXEC
    EXEC --> TXM
    EXEC --> CAT
    EXEC --> IDX
    EXEC --> HEAP
    TXM --> LOCK
    TXM --> SNAP
    IDX --> BUF
    HEAP --> BUF
    CAT --> BUF
    TXM --> WAL
    BUF --> WAL
    BUF --> PAL
    WAL --> PAL
    PROTO --> PAL
```

---

## 3. Penjelasan Tiap Modul

| Modul | Tanggung Jawab | Catatan Desain Modern |
|---|---|---|
| `pal/` | File I/O (`pread`/`pwrite`/`fdatasync`), TCP/Unix sockets, event loop (`epoll`/`io_uring`), atomics/mutex | Tipis, terisolasi; satu-satunya tempat C FFI hidup |
| `common/` | Tipe data inti, error codes, encoding binary (LE), CRC32C, logging terstruktur, config | Dipakai lintas semua layer tanpa circular import |
| `storage/disk` | Manajemen file database, alokasi *page ID*, header file, free space map | Ukuran page standar **8 KB** (dapat dikonfigurasi) |
| `storage/page` | Format *slotted page*, header page, checksum CRC32C, tuple packing | Flat binary struct agar cocok dengan layout Goose |
| `storage/buffer` | Buffer pool di memori, frame pinning/latch, dirty tracking | Eviction modern: **Clock** / **SIEVE** (lebih simpel & efektif dari LRU klasik) |
| `storage/wal` | Append-only WAL, LSN (*Log Sequence Number*), group commit, checkpoint, recovery | Format record biner dengan checksum per record |
| `index/` | B+Tree untuk primary key & secondary index (opsional LSM/GiST/HNSW masa depan) | Mendukung prefix compression & leaf sibling pointers untuk range scan |
| `tx/` | Transaction ID (64-bit, bebas wraparound), MVCC (`xmin`/`xmax`), Snapshot Isolation | Row-level versioning + vacuum/garbage cleanup background |
| `catalog/` | Metadata database, tabel, kolom, tipe data, indeks, constraint | *Dogfooding*: disimpan sebagai tabel internal LlamaDB sendiri |
| `sql/lexer` & `parser` | Tokenisasi & parsing SQL ke AST yang terstruktur | Target awal subset ANSI SQL; error message jelas dengan baris/kolom |
| `sql/binder` | Validasi nama tabel/kolom, resolusi tipe data, *type coercion*, cek constraint | Menolak query ambigu sebelum dieksekusi |
| `sql/optimizer` | Rewrite rule (predicate/projection pushdown, constant folding) & cost-based join/scan | Mulai rule-based dulu, lalu statistik histogram untuk CBO |
| `sql/executor` | Eksekusi plan (SeqScan, IndexScan, Filter, Project, Sort, HashJoin, Aggregate) | *Batch/vectorized* (mis. 1024 row/batch) agar ramah CPU cache & model flat Goose |
| `server/` | Listener TCP/Unix, parser PG Wire v3, session state, graceful shutdown | Terpisah dari core engine agar mode *embedded* tetap bisa dipakai |
| `cli/` | `llamasql` (REPL interaktif) & `llamad` (server daemon) | Memudahkan developer langsung mencoba dan menguji |

---

## 4. Blueprint Format Data di Disk (Minimal Modern Standard)

### A. Database File Header (Page 0)
- `magic` (8 bytes): `"LLAMADB\0"`
- `format_version` (u32)
- `page_size` (u32, default `8192`)
- `next_page_id` (u64)
- `catalog_root_page` (u64)
- `last_checkpoint_lsn` (u64)
- `header_crc32c` (u32)

### B. Slotted Page (8 KB)
```
+------------------------------------------+
| Page Header (page_id, lsn, page_type,    |
|   lower, upper, slot_count, flags, crc)  |
+------------------------------------------+
| Slot Array -> (offset, length) ...       |
|                (tumbuh ke bawah)         |
|                                          |
|              FREE SPACE                  |
|                                          |
|                (tumbuh ke atas)          |
| ... <- Tuple Data (MVCC hdr + bitmap +   |
|   fixed cols + varlen cols)              |
+------------------------------------------+
```

### C. Tuple Header (untuk MVCC)
- `xmin` (u64): TxID pembuat row
- `xmax` (u64): TxID penghapus/pengupdate row (`0` jika masih aktif)
- `cid` (u32): Command ID dalam satu transaksi
- `flags` (u16): status null/toast/locked
- `null_bitmap`: 1 bit per kolom

### D. WAL Record
- `lsn` (u64)
- `prev_lsn` (u64)
- `tx_id` (u64)
- `record_type` (u8): `BEGIN`, `INSERT`, `UPDATE`, `DELETE`, `COMMIT`, `ABORT`, `CLR`, `CHECKPOINT`
- `payload_len` (u32)
- `payload` (bytes)
- `crc32c` (u32)

---

## 5. Rencana Struktur Direktori

```text
LlamaDb/
├── README.md
├── docs/
│   ├── ARCHITECTURE.md
│   └── RFC/                  # Catatan keputusan desain (ADR/RFC)
├── pal/                      # Platform Abstraction Layer (minimal C FFI)
│   ├── io/                   # pread/pwrite/fdatasync
│   ├── net/                  # TCP/Unix sockets, non-blocking I/O
│   └── sync/                 # Atomics, mutex, thread hooks
├── src/
│   ├── common/               # Types, errors, crc32c, binary codec, config
│   ├── storage/
│   │   ├── disk/             # File manager & page allocator
│   │   ├── page/             # Slotted page & tuple layout
│   │   ├── buffer/           # Buffer pool manager
│   │   └── wal/              # Write-ahead log & crash recovery
│   ├── index/
│   │   └── btree/            # B+Tree implementation
│   ├── tx/                   # Tx manager, MVCC, lock manager
│   ├── catalog/              # System catalog metadata
│   ├── sql/
│   │   ├── lexer/
│   │   ├── parser/
│   │   ├── ast/
│   │   ├── binder/
│   │   ├── optimizer/
│   │   └── executor/
│   ├── server/               # Wire protocol (PG v3) & session manager
│   └── cli/                  # llamad & llamasql
├── tests/
│   ├── unit/
│   ├── integration/
│   └── sqllogictest/         # Uji kebenaran SQL standar industri
└── bench/                    # Benchmark throughput & latency
```

---

## 6. Strategi Memanfaatkan Goose Secara Optimal

1. **Flat structs & inline arrays:** Hindari struktur pointer-chasing (linked list dalam memori). Gunakan offset/index integer di dalam buffer flat.
2. **Per-query & per-tx arena:** Alokasi sementara untuk AST, plan, dan batch eksekusi ditaruh di stack/arena yang langsung dibuang saat query selesai.
3. **Zero-copy di jalur panas:** Tuple di dalam buffer pool dibaca langsung menggunakan offset/slice tanpa disalin berkali-kali jika memungkinkan.
4. **Cek lebih awal kemampuan compiler Goose:** Sebelum masuk Fase 1, buat *spike/prototype* kecil untuk memverifikasi alur build Goose + C FFI (`extern fn`) untuk file I/O (`fsync`) dan TCP socket di mesin ini.

---

## 7. Roadmap Bertahap (Milestones)

- **M0 — Toolchain & Spike:** Setup compiler Goose, tes build + C FFI minimal (`pal/`), CI dasar.
- **M1 — Storage Engine (Embedded):** Disk manager, slotted page 8KB + CRC32C, buffer pool (Clock/SIEVE), unit test.
- **M2 — Indexing & KV:** Implementasi B+Tree persisten (insert, point lookup, range scan, split).
- **M3 — SQL Vertical Slice:** `CREATE TABLE`, `INSERT`, `SELECT ... WHERE`, `UPDATE`, `DELETE`, system catalog, CLI `llamasql`.
- **M4 — Durability & Transaksi:** WAL + group commit, crash recovery, MVCC (Snapshot Isolation), `BEGIN`/`COMMIT`/`ROLLBACK`.
- **M5 — Server & Ekosistem:** TCP server (`llamad`), **PostgreSQL Wire Protocol v3**, auth SCRAM-SHA-256, `sqllogictest`.
- **M6 — Optimizer & Scale:** Cost-based optimizer, join/aggregation, vacuum/compaction, benchmark & dokumentasi kontributor.

---

## 8. Keputusan Desain yang Perlu Disepakati

1. **Target pertama:** Mulai sebagai **embedded engine + CLI** dulu (seperti SQLite) baru naik ke client-server (M5), atau langsung siapkan skeleton TCP server sejak awal? *(Rekomendasi: embedded dulu supaya storage & SQL cepat jalan.)*
2. **Ukuran page default:** `8 KB` (standar PostgreSQL) atau `16 KB` (standar InnoDB)?
3. **Tipe penyimpanan tabel:** Heap table + secondary B+Tree (ala PostgreSQL) atau clustered index-organized table (ala InnoDB)?
4. **Lisensi open-source:** `Apache-2.0`, `MIT`, atau `PostgreSQL License`?
