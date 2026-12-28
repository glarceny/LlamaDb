# LlamaDB

An experimental, open-source relational database management system (RDBMS) built from scratch in **[Goose](https://github.com/aardappel/goose)** — a memory-safe, zero-GC systems programming language with flat, stack/arena-oriented data structures.

> **Status:** Early-stage / experimental (`v0.1.0.0`). Built for systems research, learning database internals, local prototyping, and testing Goose on real storage/networking workloads. **Not recommended for production internet-facing deployments.**

---

## Why Build LlamaDB?
- **No Garbage Collector, No Traditional Heap Allocator:** Core engine logic is written in Goose using flat inline structs and predictable memory layouts.
- **Small, Hackable Codebase:** Every layer—storage pages, Clock buffer pool, B+Tree, WAL, transactions, SQL parser/executor, and wire protocol—is cleanly separated and small enough for a single developer to read end-to-end.
- **PostgreSQL Wire Protocol v3 Compatible:** Speaks the open PostgreSQL wire protocol so existing clients (like `psql`) can connect directly without custom drivers.
- **Minimal C FFI Boundary (`pal/`):** Only low-level OS calls (`io`, `net`, `crypto`) live in thin C headers; the database engine itself is written in Goose.

---

## Implemented Features (Tested)

| Layer | What Works Today |
|---|---|
| **Storage Engine** | 8 KB slotted pages with mandatory CRC32C (Castagnoli) checksums, `.ldb` disk manager, 64-frame Clock buffer pool (512 KB flat slab). |
| **Indexing** | Persistent page-backed 64-way B+Tree with multi-level leaf/internal splits, point lookups, and leaf-sibling range scans. |
| **Durability & Recovery** | Append-only `.wal` with per-record CRC32C, auto-commit flush + `fdatasync` (tested against `kill -9`), startup torn-tail truncation (`ftruncate`), and `CHECKPOINT`. |
| **Transactions** | `BEGIN`, `COMMIT`, atomic LIFO undo `ROLLBACK`, `SAVEPOINT` / `ROLLBACK TO` / `RELEASE`, orphan transaction auto-rollback on abrupt disconnect, two-phase atomic multi-row `UPDATE`. |
| **SQL & Constraints** | `CREATE TABLE [IF NOT EXISTS]` (`PRIMARY KEY`, `UNIQUE`, `NOT NULL`), `ALTER TABLE` (`ADD COLUMN`, `RENAME TO`), `DROP TABLE [IF EXISTS]`, `TRUNCATE TABLE`, `DESCRIBE`, `SHOW TABLES`, `SHOW STATS`, `VACUUM`, `EXPLAIN`. `INSERT` (explicit column list + `ON CONFLICT DO NOTHING`), `UPDATE` (multi-column), `DELETE`, `SELECT` (`DISTINCT`, `INNER`/`LEFT`/`RIGHT`/`FULL OUTER JOIN`, `WHERE` with `AND`/`OR`/`IN`/`NOT IN`/`BETWEEN`/`LIKE`/`IS [NOT] NULL`, `GROUP BY`/`HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`, `ORDER BY`, `LIMIT`/`OFFSET`, `uuidv7()`, `VERSION()`). |
| **Networking & Auth** | `poll()`-multiplexed TCP server (`llamad`, up to 32 simultaneous isolated sessions), Simple Query (`'Q'`) with comment-safe splitting, Extended Query (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync` with `$1`/`$2`), SQL `NULL` wire encoding (`-1`), **`SCRAM-SHA-256` (SASL, RFC 5802/7677)** mutual auth with CSPRNG salt/nonce, constant-time verify, `LLAMADB_PASSWORD` env var, and 5s `SO_RCVTIMEO` timeout. |

---

## Current Limitations (Honest Scope)
- **No native TLS/SSL yet:** `SSLRequest` returns `'N'`. Use only on `localhost`, private networks, or behind an SSH tunnel / TLS reverse proxy.
- **No multi-user RBAC:** Single shared server password (`LLAMADB_PASSWORD`); no roles, `GRANT`/`REVOKE`, or Row-Level Security.
- **Single-process event loop:** Safe against races across up to 32 concurrent connections, but does not execute parallel CPU queries across multiple cores.
- **Fixed flat limits:** Up to 64 tables, 16 columns/table, 256-byte text values, 64 buffer frames (512 KB).
- **Missing SQL & types:** No `FLOAT`/`NUMERIC`/`TIMESTAMP`/`JSONB`, subqueries, CTEs (`WITH`), window functions, `FOREIGN KEY`, secondary indexes, or cost-based optimizer yet.
- **Recovery scope:** Torn trailing WAL bytes are automatically trimmed and auto-commit writes survive `kill -9`, but full ARIES redo/undo replay for mid-transaction crashes is not implemented yet.

---

## Quick Start

Requires [Goose](https://github.com/aardappel/goose) (`v2026.6`), a C compiler (`gcc`/`cc`), `make`, and `python3`.

```bash
# Typecheck all Goose targets
make check

# Build native binaries: build/llamasql and build/llamad
make build-cli build-server

# Run all 7 unit + TCP integration test suites (148+ checks)
make test
```

### Run the TCP Server (with SCRAM-SHA-256 Auth)
```bash
LLAMADB_PASSWORD="change-me" ./build/llamad mydb.ldb 5432
PGPASSWORD="change-me" psql -h 127.0.0.1 -p 5432 -U llamadb -d llamadb
```

### Run the Local CLI
```bash
./build/llamasql mydb.ldb
./build/llamasql mydb.ldb -c "SELECT uuidv7();"
```

---

## Repository Layout
```text
pal/            Minimal C FFI platform abstraction (io, net, crypto)
src/common/     CRC32C and binary codecs
src/storage/    Slotted pages, disk manager, Clock buffer pool, WAL
src/index/      Persistent B+Tree
src/tx/         Transaction manager, undo stack, savepoints
src/catalog/    Persistent schema catalog
src/sql/        Lexer, AST, parser, executor
src/server/     PostgreSQL Wire Protocol v3 server
src/cli/        llamasql CLI & llamad daemon
tests/          Unit tests & TCP PG Wire v3 integration suite
docs/           Architecture & PostgreSQL 17/18 comparison
```

## Documentation & License
- Product Vision: [docs/VISION.md](docs/VISION.md)
- Architecture: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- PostgreSQL 17/18 Comparison: [docs/POSTGRESQL_COMPARISON.md](docs/POSTGRESQL_COMPARISON.md)
- Benchmarks: `python3 bench/bench_llamadb.py`
- Changelog: [CHANGELOG.md](CHANGELOG.md)
- Contributing: [CONTRIBUTING.md](CONTRIBUTING.md)
- License: [Apache-2.0](LICENSE)
