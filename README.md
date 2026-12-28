# LlamaDB v0.0.1.0

Open-source, modular relational database management system (RDBMS) built from scratch using **Goose** ([`aardappel/goose`](https://github.com/aardappel/goose)).

> Status: **v0.0.1.0 Released** — 45/45 automated tests passing across Storage, Clock Buffer Pool, B+Tree Index, WAL, Transaction Manager, System Catalog, SQL Engine, and `llamasql` native CLI.

## Fitur di v0.0.1.0
- **Platform Abstraction (`pal/io`):** Minimal POSIX C FFI (`open`, `pread`, `pwrite`, `fdatasync`, `fstat`, `close`, `unlink`). Inti database >90% pure **Goose** dengan struktur data *flat/inline* tanpa GC.
- **Storage Engine (`src/storage/`):**
  - 8 KB **Slotted Page** + **CRC32C (Castagnoli)** checksum & deteksi korupsi 1 byte.
  - **Disk Manager** file `.ldb` dengan Page 0 header (`magic = "LLAMADB\0"`).
  - **Buffer Pool Manager** (flat slab, pin count, dirty tracking, **Clock eviction**).
  - **Write-Ahead Log (WAL)** append-only `.wal` dengan LSN, `prev_lsn`, `tx_id`, dan CRC32C per record + recovery saat reopen.
- **B+Tree Index (`src/index/btree/`):** Page-backed persistent B+Tree (64-way fanout), point lookup, leaf sibling range scan, multi-level leaf & internal splits.
- **System Catalog (`src/catalog/`):** Metadata tabel & kolom (`INT`, `TEXT`, `BOOL`) tersimpan persisten di dalam file `.ldb`.
- **SQL Engine (`src/sql/`):** Lexer, flat AST, recursive-descent parser, dan execution engine dengan dukungan:
  - `CREATE TABLE`, `DROP TABLE`, `SHOW TABLES`
  - `INSERT INTO ... VALUES`
  - `SELECT * | cols FROM ... [WHERE col op val] [ORDER BY col [ASC|DESC]] [LIMIT n]`
  - `UPDATE ... SET ... [WHERE ...]` (MVCC copy-on-write header `xmin`/`xmax`)
  - `DELETE FROM ... [WHERE ...]`
  - `BEGIN`, `COMMIT`, `ROLLBACK`
- **CLI (`src/cli/llamasql.goose`):** Binary native `build/llamasql` dengan mode REPL interaktif (`.tables`, `.schema`, `.stats`, `.help`, `.quit`) dan mode `-c "SQL"`.

## Quick Start
```bash
# Typecheck semua modul Goose
make check

# Build binary native CLI build/llamasql
make build-cli

# Jalankan seluruh test suite (45 tests)
make test

# Coba langsung lewat CLI
./build/llamasql mydb.ldb -c "CREATE TABLE users (id INT, name TEXT, score INT);"
./build/llamasql mydb.ldb -c "INSERT INTO users VALUES (1, 'Alice', 95);"
./build/llamasql mydb.ldb -c "SELECT * FROM users WHERE score >= 90;"
./build/llamasql mydb.ldb   # masuk mode REPL interaktif
```

## Dokumentasi
- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — Rancangan arsitektur lengkap & roadmap jangka panjang menuju protokol PostgreSQL Wire v3.
- [CONTRIBUTING.md](CONTRIBUTING.md) — Panduan kontribusi open-source.
