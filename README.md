# LlamaDB v0.0.1.0

Open-source, modular relational database management system (RDBMS) built from scratch using **Goose** ([`aardappel/goose`](https://github.com/aardappel/goose)).

> Status: **106/106 verified tests passing** — termasuk **`kill -9` durability + WAL torn-tail recovery**, **MD5 auth via `/usr/bin/psql`**, dan **multi-client TCP konkuren (`poll()`)**.

## Arsitektur
- **100% engine internal buatan sendiri di Goose** (flat inline structs, tanpa GC, tanpa heap allocator tradisional).
- **Kapasitas Flat Modern:** 64-frame Clock Buffer Pool (512 KB slab), 64 tabel, 16 kolom/tabel, 256 byte teks/nilai, 64-way B+Tree persisten.
- **Platform Abstraction (`pal/`):** Minimal POSIX C FFI hanya untuk OS I/O (`pal/io`: `open`/`pread`/`pwrite`/`fdatasync`/`ftruncate`), TCP sockets (`pal/net`: `poll()`, `TCP_NODELAY`), dan RFC 1321 MD5 challenge auth.
- **Kompatibel PostgreSQL Wire Protocol v3:** Mendukung Simple Query (`'Q'`), **Extended Query Protocol** (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync` dengan `$1`, `$2`), encoding `NULL` standar (`-1`), **`AuthenticationMD5Password` (code `5`, tanpa kirim plaintext password)**, dan **multi-client `poll()` multiplexing**.

## Fitur Lengkap di `main` (`v0.0.1.0`)
- **Storage & Durability:** 8 KB Slotted Page + CRC32C, Disk Manager `.ldb`, Clock Buffer Pool, Append-only WAL `.wal` dengan CRC32C & LSN recovery, physical **`VACUUM [table]`** compaction.
- **Indexing:** Persistent page-backed **B+Tree** (64-way fanout, multi-level leaf & internal splits, range scan).
- **Transaksi:** `BEGIN`, `COMMIT` (`fdatasync`), dan **atomic `ROLLBACK`** (LIFO undo engine untuk `INSERT`, `UPDATE`, `DELETE`).
- **SQL & Constraints:**
  - `CREATE TABLE` dengan **`PRIMARY KEY`**, **`UNIQUE`**, **`NOT NULL`**
  - `DROP TABLE`, `SHOW TABLES`
  - `INSERT INTO ... VALUES` & **`INSERT INTO t (col1, col2) VALUES (...)`**
  - `NULL`, **`IS NULL`**, **`IS NOT NULL`**
  - `SELECT` dengan qualified `table.col`, **`INNER JOIN ... ON`**, **`WHERE` (`AND`/`OR`, `LIKE` `%`/`_`, `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`)**, **`GROUP BY`**, Aggregates (**`COUNT(*)`, `COUNT(col)`, `SUM`, `AVG`, `MIN`, `MAX`**), **`ORDER BY [ASC|DESC]`**, **`LIMIT`**, **`EXPLAIN SELECT`**
  - Multi-column **`UPDATE t SET a = 1, b = 'x' WHERE ...`** (dengan validasi constraint)
  - `DELETE FROM ... WHERE ...`
  - `SELECT VERSION()`, literal `SELECT`, dan `SET ...`

## Quick Start
```bash
# Typecheck seluruh target Goose
make check

# Build binary native CLI & TCP server
make build-cli
make build-server

# Jalankan seluruh test suite (96 automated tests)
make test

# Jalankan TCP server (opsional dengan --password)
./build/llamad mydb.ldb 5432 --password rahasia
PGPASSWORD=rahasia psql -h 127.0.0.1 -p 5432 -U llamadb -d llamadb

# Atau gunakan CLI lokal
./build/llamasql mydb.ldb
```

## Dokumentasi
- [ARCHITECTURE.md](docs/ARCHITECTURE.md)
- [CONTRIBUTING.md](CONTRIBUTING.md)
