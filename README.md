# LlamaDB v0.1.0.0

Open-source, modular relational database management system (RDBMS) built from scratch using **Goose** ([`aardappel/goose`](https://github.com/aardappel/goose)).

> Status: **v0.1.0.0 Released** — **142+ verified tests passing** (0 errors, 0 failures) — Storage, B+Tree, WAL (`kill -9` + torn-tail recovery), Atomic Transactions & `SAVEPOINT`, SQL Engine (`INNER`/`LEFT JOIN`, `GROUP BY`/`HAVING`, `ALTER TABLE`, `VACUUM`, `CHECKPOINT`), CSPRNG MD5 Auth, Multi-Client `poll()` Server (**PostgreSQL Wire Protocol v3**), Apache-2.0, and GitHub Actions CI.

## Arsitektur & Standar Keamanan
- **100% engine internal buatan sendiri di Goose** (flat inline structs, tanpa GC, tanpa heap allocator tradisional).
- **Platform Abstraction (`pal/`):** Minimal POSIX C FFI hanya untuk OS I/O (`pal/io`: `open`/`pread`/`pwrite`/`fdatasync`/`ftruncate`), TCP sockets (`pal/net`: `poll()`, `TCP_NODELAY`), dan RFC 1321 MD5 challenge auth.
- **Kapasitas Flat:** 64-frame Clock Buffer Pool (512 KB slab), 64 tabel, 16 kolom/tabel, 256 byte teks/nilai, 64-way B+Tree persisten.
- **Isolasi Multi-Client:** Setiap sesi TCP (`ClientState`, max 32 simultan) punya buffer `prepared_sql` & `bound_sql` terpisah; jika client pemilik transaksi aktif putus mendadak, server **otomatis me-`ROLLBACK` transaksi yatim**.
- **Two-Phase Atomic `UPDATE`:** Validasi seluruh baris & deteksi tabrakan `PRIMARY KEY`/`UNIQUE` intra-batch dilakukan sebelum mutasi heap/B+Tree dimulai.
- **Auto-Commit Durability:** Setiap `INSERT`/`UPDATE`/`DELETE` di luar `BEGIN` langsung mem-flush dirty page + `fdatasync`.
- **PostgreSQL Wire Protocol v3:** Simple Query (`'Q'`), Extended Query (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync` dengan `$1`, `$2`), `NULL` encoding (`-1`), dan **PostgreSQL 18 `SCRAM-SHA-256` (SASL, RFC 5802/7677) mutual authentication** (`--password <secret>`).

## Fitur SQL Lengkap
- **DDL:** `CREATE TABLE [IF NOT EXISTS]` (`PRIMARY KEY`, `UNIQUE`, `NOT NULL`), `ALTER TABLE ... ADD COLUMN`, `ALTER TABLE ... RENAME TO`, `DROP TABLE [IF EXISTS]`, `DESCRIBE <table>`, `SHOW TABLES`
- **DML:** `INSERT INTO ... VALUES` & `INSERT INTO t (col1, col2) VALUES (...)`, multi-column `UPDATE ... SET a = 1, b = 'x'`, `DELETE FROM ...`
- **Query:** `SELECT [DISTINCT] * | cols | table.col`, **`INNER JOIN` & `LEFT JOIN ... ON`**, **`WHERE`** (`AND`/`OR`, `IN`/`NOT IN`, `BETWEEN`, `LIKE` `%`/`_`, `IS NULL`/`IS NOT NULL`, `=`, `!=`, `<>`, `<`, `<=`, `>`, `>=`), **`GROUP BY` + `HAVING`**, Aggregates (`COUNT(*)`, `COUNT(col)`, `SUM`, `AVG`, `MIN`, `MAX`), `ORDER BY [ASC|DESC]`, **`LIMIT n OFFSET m`**, `EXPLAIN SELECT`
- **Admin & TX:** `BEGIN`, `COMMIT`, `ROLLBACK`, `VACUUM [table]`, `CHECKPOINT`, `SHOW STATS`, `SELECT VERSION()`, `SET ...`

## Quick Start
```bash
make check          # Typecheck seluruh 7 target Goose
make build-cli      # Build CLI native build/llamasql
make build-server   # Build TCP server native build/llamad
make test           # Jalankan seluruh 6 test suite (134 tests)

# Jalankan server TCP dengan MD5 password auth
./build/llamad mydb.ldb 5432 --password rahasia
PGPASSWORD=rahasia psql -h 127.0.0.1 -p 5432 -U llamadb -d llamadb

# Atau gunakan CLI lokal
./build/llamasql mydb.ldb
```

## Lisensi & Dokumentasi
- Lisensi: [Apache-2.0](LICENSE)
- Perbandingan PostgreSQL 17/18: [docs/POSTGRESQL_COMPARISON.md](docs/POSTGRESQL_COMPARISON.md)
- Changelog: [CHANGELOG.md](CHANGELOG.md)
- Arsitektur: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Kontribusi: [CONTRIBUTING.md](CONTRIBUTING.md)
