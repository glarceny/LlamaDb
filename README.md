# LlamaDB v0.0.1.0

Open-source, modular relational database management system (RDBMS) built from scratch using **Goose** ([`aardappel/goose`](https://github.com/aardappel/goose)).

> Status: **58/58 automated tests passing** — Storage, Clock Buffer Pool, B+Tree Index, WAL, Transaction Manager, System Catalog, SQL Engine (Aggregates + `EXPLAIN`), `llamasql` CLI, dan `llamad` TCP Server (**PostgreSQL Wire Protocol v3**).

## Arsitektur
- **100% engine internal buatan sendiri di Goose** (flat inline structs, tanpa GC, tanpa heap allocator tradisional).
- **Platform Abstraction (`pal/`):** Minimal POSIX C FFI hanya untuk OS I/O (`pal/io`) dan TCP sockets (`pal/net`).
- **Kompatibel Wire Protocol v3:** `llamad` berbicara format pesan TCP PostgreSQL v3 sehingga developer luar bisa langsung connect memakai `psql`, DBeaver, `psycopg`, `pg`, atau `pgx`.

## Quick Start
```bash
# Typecheck semua modul Goose
make check

# Build binary native CLI & TCP server
make build-cli
make build-server

# Jalankan seluruh test suite (58 tests: unit + real TCP PG v3 integration)
make test

# Mode server TCP (PostgreSQL Wire Protocol v3)
./build/llamad mydb.ldb 5432
# Lalu connect pakai client PostgreSQL: psql -h 127.0.0.1 -p 5432

# Mode CLI lokal
./build/llamasql mydb.ldb
```

## Fitur SQL yang Sudah Didukung
- `CREATE TABLE`, `DROP TABLE`, `SHOW TABLES`
- `INSERT INTO ... VALUES` (termasuk multi-statement `;`)
- `SELECT * | cols FROM ... [WHERE col op val] [ORDER BY col [ASC|DESC]] [LIMIT n]`
- `SELECT VERSION()`, `SELECT <literal>`, `SET ...` (kompatibilitas client/ORM)
- Aggregates: `COUNT(*)`, `COUNT(col)`, `SUM(col)`, `AVG(col)`, `MIN(col)`, `MAX(col)`
- `EXPLAIN SELECT ...` (menampilkan rencana eksekusi B+Tree)
- `UPDATE ... SET ... [WHERE ...]` (MVCC copy-on-write `xmin`/`xmax`)
- `DELETE FROM ... [WHERE ...]`
- `BEGIN`, `COMMIT`, `ROLLBACK`

## Dokumentasi
- [ARCHITECTURE.md](docs/ARCHITECTURE.md)
- [CONTRIBUTING.md](CONTRIBUTING.md)
