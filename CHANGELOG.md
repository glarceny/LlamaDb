# Changelog

All notable changes to **LlamaDB** are documented in this file.

## [0.1.0.0] — 2026-12-28
### Added
- **PostgreSQL Wire Protocol v3 Server (`llamad`):**
  - `SSLRequest` negotiation, Simple Query (`'Q'`) with comment-safe multi-statement splitter, and full **Extended Query Protocol** (`Parse`, `Bind` `$1/$2`, `Describe`, `Execute`, `Close`, `Sync`).
  - `poll()`-multiplexed multi-client concurrency (up to 32 simultaneous isolated `ClientState` sessions).
  - `AuthenticationMD5Password` (code `5`) with OS CSPRNG salt (`getentropy`) and constant-time digest comparison.
  - `SO_RCVTIMEO` (5s) slowloris / partial-frame DoS protection on accepted sockets.
- **SQL Engine & Integrity:**
  - `NULL` end-to-end (per-column binary tag on disk, `IS NULL` / `IS NOT NULL`, PG Wire `-1` encoding).
  - Persistent constraints: `PRIMARY KEY`, `UNIQUE` (multiple `NULL`s allowed), `NOT NULL`.
  - `CREATE TABLE [IF NOT EXISTS]`, `DROP TABLE [IF EXISTS]`, `ALTER TABLE ADD COLUMN` / `RENAME TO`, `DESCRIBE <table>`.
  - `INNER JOIN` & `LEFT [OUTER] JOIN ... ON` with qualified `table.col` resolution.
  - `GROUP BY ... HAVING` + Aggregates (`COUNT(*)`, `COUNT(col)`, `SUM`, `AVG`, `MIN`, `MAX`).
  - `WHERE` with `AND`/`OR`, `IN`/`NOT IN`, `BETWEEN`, `LIKE` (`%`/`_`), and all comparison operators.
  - `SELECT DISTINCT`, `ORDER BY [ASC|DESC]`, `LIMIT n OFFSET m`, `EXPLAIN SELECT`, `SELECT VERSION()`, `SET`.
  - Physical `VACUUM [table]` compaction (guarded outside active transactions), `CHECKPOINT`, and `SHOW STATS`.
- **Transactions & Durability:**
  - LIFO undo engine for atomic `ROLLBACK`, plus `SAVEPOINT`, `ROLLBACK TO SAVEPOINT`, and `RELEASE SAVEPOINT`.
  - Auto-rollback of orphan transactions when the owning TCP client disconnects abruptly.
  - Two-phase atomic multi-row `UPDATE` (validates all rows & intra-batch collisions before mutating).
  - Auto-commit durability (`buffer::flush_all` + `wal::sync` on every auto-commit write).
  - Startup WAL torn-tail detection & automatic `ftruncate` recovery.
- **Capacity & Open-Source Infrastructure:**
  - Upgraded flat limits: 64-frame Clock Buffer Pool (512 KB slab), 64 tables, 256-byte text values.
  - Added Apache-2.0 `LICENSE`, GitHub Actions CI (`.github/workflows/ci.yml`), and `docs/POSTGRESQL_COMPARISON.md`.

### Verification
- **142+ passing checks** across storage, B+Tree, WAL/`kill -9`, SQL advanced/v2/v3, TCP PG Wire v3, regression suites, and official `/usr/bin/psql` client verification.

## [0.0.1.0] — 2026-12-28
- Initial Goose storage engine (8 KB Slotted Page + CRC32C, Disk Manager, Clock Buffer Pool, WAL, B+Tree, Catalog, basic SQL, `llamasql` CLI).
