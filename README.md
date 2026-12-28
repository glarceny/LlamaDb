# LlamaDB

An experimental, open-source relational database management system (RDBMS) built from scratch in **[Goose](https://github.com/aardappel/goose)** — a memory-safe, zero-GC systems programming language with flat, stack/arena-oriented data structures.

> **Status:** Early-stage / experimental (`v0.1.5.0`). Built for systems research, learning database internals, local prototyping, and testing Goose on real storage/networking workloads. **Not recommended for production internet-facing deployments.**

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
| **Storage Engine** | 8 KB slotted pages with CRC32C (Castagnoli) checksums sealed on flush, `.ldb` disk manager (`0600`), 64-frame Clock buffer pool (512 KB flat slab) with O(1) direct-mapped lookup cache. |
| **Indexing** | Persistent page-backed 300-way B+Tree with binary search, O(1) sequential append fast path, multi-level leaf/internal splits, point lookups, and leaf-sibling range scans. |
| **Durability & Recovery** | Append-only `.wal` (`0600`) with 16 KB flat write buffer and per-record CRC32C, auto-commit flush + `fdatasync` (tested against `kill -9`), startup torn-tail truncation (`ftruncate`), and `CHECKPOINT`. |
| **Transactions & MVCC** | `BEGIN`, `COMMIT`, atomic LIFO undo `ROLLBACK`, `SAVEPOINT` / `ROLLBACK TO` / `RELEASE`, orphan transaction auto-rollback on abrupt disconnect, two-phase atomic multi-row `UPDATE`, and **MVCC snapshot read visibility** (non-blocking concurrent readers with zero dirty reads; single-writer guard returns `25001`). |
| **SQL & Constraints** | `CREATE TABLE [IF NOT EXISTS]` (`PRIMARY KEY`, `UNIQUE`, `NOT NULL`), `ALTER TABLE` (`ADD COLUMN`, `RENAME TO`), `DROP TABLE [IF EXISTS]`, `TRUNCATE TABLE`, `DESCRIBE`, `SHOW TABLES`, `SHOW STATS`, `VACUUM`, `EXPLAIN`. `INSERT` (explicit column list + `ON CONFLICT DO NOTHING`), `UPDATE` (multi-column), `DELETE`, `SELECT` (`DISTINCT`, `INNER`/`LEFT`/`RIGHT`/`FULL OUTER JOIN`, `WHERE` with `AND`/`OR`/`IN`/`NOT IN`/`BETWEEN`/`LIKE`/`IS [NOT] NULL`, `GROUP BY`/`HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`, `ORDER BY`, `LIMIT`/`OFFSET`, `uuidv7()`, `VERSION()`). |
| **Networking, TLS & Auth** | `poll()`-multiplexed server (`llamad`, up to 32 isolated sessions) over **TCP, Unix Domain Socket (`--unix`, atomic `0600`)**, and **native OpenSSL TLS 1.2/1.3 (`--ssl-cert` / `--ssl-key`)**. Single-`send()` coalesced PG Wire v3 responses (`T`/`D`/`C`/`Z`), Simple Query (`'Q'`), Extended Query (`Parse`/`Bind`/`Describe`/`Execute`/`Close`/`Sync` with `$1`/`$2`), **`SCRAM-SHA-256` (RFC 5802/7677)** mutual auth, CSPRNG `BackendKeyData`, fail-closed `--bind-all`, strict Bind OOB (`08P01`) & statement-length (`54000`) guards, and 5s `SO_RCVTIMEO`. |

---

## Measured Benchmarks (Honest, Same Machine)
500 rows (`id INT PRIMARY KEY, val TEXT, score INT`), 1 transaction, `-O2`:

| Mode | INSERT (500 rows, 1 TX) | Point SELECT p50 | Point SELECT p99 | Full `SUM` Scan (500 rows) | DB File Size |
|---|---:|---:|---:|---:|---:|
| **LlamaDB (embedded Goose)** | **51,238/s** (9.76 ms) | **0.0043 ms** (4.31 µs) | **0.014–0.019 ms** | **0.034 ms** (33.98 µs) | 80.0 KB |
| **LlamaDB (`--unix` socket)** | 4,906/s | 0.121 ms | — | — | 80.0 KB |
| **LlamaDB (TCP batch `VALUES`)** | **32,494/s** (15.39 ms, w/ `fdatasync`) | 0.15 ms | 1.59 ms | — | 80.0 KB |
| **LlamaDB (TCP PG Wire v3)** | 6,057/s *(22.5× vs initial 269/s)* | 0.15 ms | 1.59 ms | — | 80.0 KB |
| **SQLite (embedded ref)** | 24,596–28,817/s | 0.03–0.037 ms | 0.37–3.70 ms | — | 20–32 KB |

Server RSS memory: **~8.8 MB**. Reproduce with `python3 bench/compare_sqlite.py` and `./build/bench_embedded`.

---

## Current Limitations (Honest Scope)
- **Single-writer concurrency:** Concurrent `SELECT` readers run non-blocking via MVCC snapshots, but concurrent writes remain serialized (returns PG error `25001` while another client holds an active transaction).
- **No multi-user RBAC:** Single shared server password (`LLAMADB_PASSWORD`); no roles, `GRANT`/`REVOKE`, or Row-Level Security.
- **Single-process event loop:** Safe across up to 32 concurrent connections, without parallel multi-core query execution.
- **Fixed flat limits:** Up to 64 tables, 16 columns/table, 256-byte text values, 64 buffer frames (512 KB).
- **Missing SQL & types:** No `TIMESTAMP`/`JSONB` native types yet (currently aliased to `TEXT`), no subqueries, CTEs (`WITH`), window functions, `FOREIGN KEY`, secondary indexes, or cost-based optimizer yet.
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

### Run the Server (TLS 1.3 + SCRAM-SHA-256 Auth, or Local Unix Socket)
```bash
# TCP with SCRAM-SHA-256
LLAMADB_PASSWORD="change-me" ./build/llamad mydb.ldb 5432
PGPASSWORD="change-me" psql -h 127.0.0.1 -p 5432 -U llamadb -d llamadb

# TCP with native TLS 1.2/1.3 (auto-enabled when libssl-dev is installed)
LLAMADB_PASSWORD="change-me" ./build/llamad mydb.ldb 5432 --bind-all --ssl-cert fullchain.pem --ssl-key privkey.pem
PGPASSWORD="change-me" psql "host=127.0.0.1 port=5432 user=llamadb dbname=llamadb sslmode=require"

# Local Unix Domain Socket (owner-only 0600, ~0.12 ms p50 SELECT)
./build/llamad mydb.ldb --unix /tmp/llamad.sock
```

### Run Security, TLS & MVCC Verification
```bash
python3 tests/integration/test_security_tls_mvcc.py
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
