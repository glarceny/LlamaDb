# Changelog

All notable changes to **LlamaDB** are documented in this file.

## [0.1.5.0] — 2026-12-28
### Fixed
- **Positional `INSERT` with explicit `NULL` on `SERIAL` columns:** Moved `FLAG_SERIAL` sequence auto-assignment outside the `insert_col_count > 0` branch so both named-column and positional `INSERT INTO t VALUES (NULL, ...)` auto-assign `next_row_id`.
### Added
- **`SERIAL` / `BIGSERIAL` / `SMALLSERIAL` auto-incrementing columns (`FLAG_SERIAL`):**
  - Stored directly in `ColumnDef.flags` (zero catalog bloat, persists across restarts).
  - Automatically assigns monotonic `next_row_id` when omitted on `INSERT INTO tbl (cols...) VALUES (...)`; reflected in `DESCRIBE` and `DUMP`.
- **Backup fidelity (`DUMP`):** Now emits stored `DEFAULT <literal>` clauses (with `''` quote escaping) in generated `CREATE TABLE` DDL.
- **Persistent column `DEFAULT` values (`CREATE TABLE ... DEFAULT <literal>`, `"DEF1"` catalog):**
  - Supports `INT64`, `FLOAT64` (incl. `INT→FLOAT` coercion), `TEXT` (up to 64 B), `BOOL`, and `NULL` defaults persisted in backward-compatible `"DEF1"` (`0x31464544`) catalog trailer.
  - Validates default type compatibility at `CREATE TABLE` time and applies defaults automatically to omitted columns in `INSERT INTO tbl (cols...) VALUES (...)`.
- **Observability & Introspection views (`SHOW ROLES;`, `SHOW FOREIGN KEYS;`, `pg_stat_user_tables`, `pg_stat_database`):**
  - `SHOW ROLES;` reports bootstrap & persistent RBAC roles (`superuser`, `can_login`, `global_privs`, `scram_verifier`).
  - `SHOW FOREIGN KEYS;` lists active referential constraints (`child_table`, `child_col`, `parent_table`, `parent_col`, `on_delete`).
  - `pg_stat_user_tables` reports `relname`, `n_live_tup`, `n_dead_tup`, `n_indexes`, and `n_fks`.
  - `pg_stat_database` reports `datname`, `xact_commit`, `xact_rollback`, `wal_records`, and `wal_truncated_bytes`.

## [0.1.4.0] — 2026-12-28
### Added
- **Per-table RBAC ACL (`GRANT/REVOKE <priv> ON <table> TO/FROM <role>`, `"ACL1"` catalog):**
  - Added `table_privs: u8[64]` per role with backward-compatible `"ACL1"` (`0x314C4341`) catalog serialization and active-table remapping across dropped tables.
  - Enforced per-table `SELECT`/`INSERT`/`UPDATE`/`DELETE` checks (including every `JOIN` target table) in `pgwire.goose`, while keeping `GRANT ... ON ALL TABLES` working identically.

### Security
- **Socket & TLS hardening (`pal/net/pal_net.h`, `pgwire.goose`):**
  - Added `SO_SNDTIMEO` (5s) on accepted client sockets to prevent stalled readers from blocking the event loop.
  - Capped per-call OpenSSL `SSL_read`/`SSL_write` chunks to `65536` bytes to prevent `int` length truncation on large payloads.
  - Unified `250 ms` brute-force backoff across all `handle_scram_sha256()` failure paths (GS2 header, unsupported mechanism, nonce mismatch, proof length/base64).
  - Added defensive protocol & parser robustness suite `tests/integration/test_security_fuzz.py` (`make test-fuzz`).
- **SCRAM-SHA-256 verifier storage (`"ROL2"` catalog):** Replaced plaintext role passwords in `RoleDef` with RFC 5802/7677 salted verifiers (`salt[16]`, `stored_key[32]`, `server_key[32]`, `iters: 4096`) and added `handle_scram_sha256_verifier()` in `pgwire.goose` — zero plaintext role passwords stored on disk or in catalog memory.
- **Unknown-username privilege escalation fix:** When RBAC roles exist, `handle_startup()` now rejects unknown usernames (`28000 role does not exist`) instead of falling back to bootstrap superuser.
- **Empty role password rejected:** `CREATE ROLE` / `ALTER ROLE` now reject empty passwords (`PASSWORD ''`).
- **Symlink attack protection:** Added `O_NOFOLLOW | O_CLOEXEC` to `pal_file_open()` in `pal/io/pal_io.h`.
- **RBAC comment-prefix hardening & uniform SCRAM backoff:** `check_role_allowed()` strips leading `--` comments and fails closed on empty/unknown leading tokens; uniform `250 ms` backoff applied on all SCRAM verifier failure paths.
- Expanded `tests/integration/test_rbac.py` to verify zero plaintext passwords on disk, unknown user rejection, empty password rejection, comment bypass blocking, and symlink refusal.

### Fixed
- **Comment-only Simple Query handling (`pgwire.goose`):** Leading `-- ...\n` comments are now trimmed when splitting `'Q'` messages so comment-only queries return `EmptyQueryResponse ('I')` instead of `42601 unknown SQL statement`.
- **Crash-recovery TxID monotonicity & uncommitted dirty-page scrub:**
  - `wal::open()` now tracks `max_tx_id` and records up to 64 crashed uncommitted `tx_id`s (`REC_BEGIN` without `REC_COMMIT`/`REC_ABORT`).
  - `executor::open_db()` advances `tm.next_tx_id = wm.max_tx_id + 1` (preventing post-restart `tx_id` reuse/collision) and runs `recover_uncommitted_txs()` to mark uncommitted `INSERT`s dead, revive uncommitted `DELETE`/`UPDATE` targets, and append `REC_ABORT` records to `.wal`.

## [0.1.3.0] — 2026-12-28
### Added
- **Persistent Multi-User RBAC (`CREATE/ALTER/DROP ROLE`, `GRANT/REVOKE`, `"ROL1"` catalog):**
  - Supports up to 16 persistent roles (`SUPERUSER`/`NOSUPERUSER`, `LOGIN`/`NOLOGIN`, per-role `PASSWORD`, and `SELECT`/`INSERT`/`UPDATE`/`DELETE`/`ALL` privilege bitmask) saved in backward-compatible `"ROL1"` (`0x314C4F52`) catalog trailer.
  - Per-connection `SCRAM-SHA-256` role authentication in `pgwire.goose`, default-deny privilege enforcement (PG error `42501 permission denied`), live `psql \du` reflection, and `tests/integration/test_rbac.py` (`make test-rbac`).
- **Arithmetic expressions in `UPDATE SET` (`col = <col2> (+ | - | * | /) <number>`):**
  - Added `TOK_PLUS`, `TOK_MINUS`, and `TOK_SLASH` tokens in `lexer.goose`, `ARITH_*` fields on `SetAssign` in `ast.goose`, and parser/evaluator support in `parser.goose` & `executor.goose`.
  - Supports `INT64` and `FLOAT64` promotion, SQL-standard `NULL` propagation, and atomic `"division by zero"` rejection without partial writes.
- **Multi-index per table (up to 4 persistent secondary 300-way B+Tree indexes per table, `"SEC2"` catalog):**
  - Upgraded `TableDef` to `sec_idxs: SecondaryIndexDef[4]` with backward-compatible `"SEC2"` (`0x32434553`) serialization while keeping full read compatibility with `"SEC1"` DB files.
  - All secondary indexes on a table are automatically maintained across `INSERT` (including multi-row fast path), `UPDATE`, `VACUUM` rebuild, `TRUNCATE` reset, `SHOW INDEXES`, and compacted in place on `DROP INDEX`.
  - Refactored executor secondary-index logic into shared helpers (`find_unique_sec_idx`, `sec_check_unique`, `sec_insert_all`).
- **Persistent `FOREIGN KEY` constraints (`REFERENCES parent(col) [ON DELETE RESTRICT | CASCADE | NO ACTION]` & table-level `FOREIGN KEY (col) REFERENCES ...`):**
  - Backward-compatible `"FK01"` catalog serialization (`catalog.goose`) with active-table index remapping across dropped tables (up to 4 FKs per table).
  - Full DDL validation (parent table/column existence, matching type, `PRIMARY KEY`/`UNIQUE` requirement).
  - Referential enforcement on `INSERT`, `UPDATE` (both child invalid ref and parent key mutation that would orphan children), and `ON CONFLICT DO NOTHING`; `NULL` satisfies FK per SQL standard.
  - Atomic two-phase **`ON DELETE RESTRICT`** and iterative multi-level **`ON DELETE CASCADE`** with cycle guard and full transaction `ROLLBACK` support.
  - Blocks `DROP TABLE` and `TRUNCATE` on parent tables referenced by active FKs; emits `REFERENCES` / `ON DELETE CASCADE` in `DUMP`.
  - Added integration suite `tests/integration/test_foreign_keys.py` (`make test-fk`).

## [0.1.2.0] — 2026-12-28
### Added
- **Persistent secondary 300-way B+Tree index (`CREATE [UNIQUE] INDEX [IF NOT EXISTS] ... ON <table> (<int_or_text_col>);` & `DROP INDEX [IF EXISTS]`):**
  - Backward-compatible `"SEC1"` catalog serialization (`catalog.goose`), guarded outside active `BEGIN` transactions.
  - Supports both **`INT64`** keys and **`TEXT`** columns via collision-safe **64-bit FNV-1a hash** keys with exact-byte verification on lookup and uniqueness checks (`unique btree (text hash)` / `btree (text hash)` in `SHOW INDEXES;`).
  - Automatically maintained on `INSERT`, `UPDATE`, `TRUNCATE`, and rebuilt on `VACUUM`; used automatically for O(log N) lookups in `try_fast_pk_select()` (`WHERE <unique_indexed_col> = <int|'str'>`) with full MVCC snapshot visibility.
- **Native IEEE-754 `FLOAT64` data type end-to-end (`FLOAT`, `FLOAT8`, `DOUBLE`, `REAL`, `NUMERIC`, `DECIMAL`):**
  - 8-byte binary IEEE-754 LE encoding on disk (`pal_f64_to_u64`/`pal_u64_to_f64` bitcast helpers in `pal/io`).
  - Lexer `TOK_FLOAT` literals (incl. negative decimals), AST `VAL_FLOAT`, `INT`→`FLOAT` coercion on `INSERT`, cross-type `INT`/`FLOAT` comparison, `SUM`/`AVG`/`MIN`/`MAX` float aggregates, `DUMP;` export, CLI display, Extended Query `Bind` support, and PostgreSQL Wire v3 `OID_FLOAT8` (`701`).
- **`SHOW ALL;`:** Lists runtime server configuration parameters (`server_version`, `block_size`, `shared_buffers`, `wal_buffers`, `max_connections`, `btree_fanout`, `data_checksums`).
- **`ANALYZE;` / `ANALYZE <table>;`:** Reports live storage statistics (`table_name`, `live_rows`, `dead_rows`, `index_root_page`) straight from the B+Tree leaf chain and heap pages.
- **`SECURITY.md`:** Added operator-grade security policy documenting controls, known limitations, hardening checklist, and responsible disclosure.
- **Official `psql \dt`, `\l`, `\du` support:** Handles `pg_catalog.pg_class` + `pg_catalog.pg_namespace`, `pg_catalog.pg_database`, and `pg_catalog.pg_roles` directly from the live catalog.
- **`SHOW INDEXES;`:** Lists active tables with their persistent 300-way B+Tree index name and `root_page`.
- **Built-in logical backup & restore (`DUMP;` / `DUMP <table>;`):** Emits re-runnable `CREATE TABLE` + `INSERT` SQL with `''` quote escaping, `NULL`, `INT`, `TEXT`, and `BOOL`.
- **PostgreSQL ecosystem compatibility:** Added `information_schema.columns`, `information_schema.tables`, `pg_catalog.pg_tables`, `current_database()`, `current_schema()`, `current_user`, `SHOW server_version/server_encoding/client_encoding/transaction_isolation/search_path/standard_conforming_strings`, `RESET ALL`, `DISCARD ALL`, and DDL type aliases (`INT4`, `INT8`, `SMALLINT`, `CHAR`, `UUID`, `TIMESTAMP`, `TIMESTAMPTZ`, `JSON`, `JSONB`).
- **Real-to-real workload suite (`tests/integration/test_real_workload.py`):** Wired into `make test` (`test-real`) running official `/usr/bin/psql` over TLS 1.3 + `SCRAM-SHA-256`.

### Performance
- **O(log N) fast-path PK `UPDATE` & `DELETE`:** Added `try_fast_pk_update()` and `try_fast_pk_delete()` bypassing full-table scans and the 38 KB `Statement` struct, completing the full zero-alloc OLTP CRUD fast-path quad (`INSERT`, `SELECT`, `UPDATE`, `DELETE`, `AGG`).

### Fixed
- **Non-unique secondary index multi-row lookup guard:** Restricted `is_sec` in `try_fast_pk_select()`, `try_fast_pk_delete()`, and `try_fast_pk_update()` to `sec_idx_unique` so non-unique secondary indexes never stop at the first matching row.
- **`UNIQUE INDEX` enforcement on `UPDATE`:** Enforced uniqueness on `STMT_UPDATE`, routed `try_fast_pk_update()` to the full validator for unique secondary-indexed columns, and rejected trailing tokens after `CREATE INDEX (...)`.
- **`UPDATE` on `FLOAT64` columns (slow & fast path):** Fixed type check mismatch (`COL_FLOAT=4` vs `VAL_FLOAT=5`) and added `INT`→`FLOAT` coercion in `STMT_UPDATE` and `try_fast_pk_update()`.
- **`SUM`/`AVG` PG Wire OID for `FLOAT64` columns:** Both ungrouped and `GROUP BY` `SUM`/`AVG` now report `OID_FLOAT8` (`701`) instead of `OID_INT8` (`20`), preventing driver parse crashes.
- **Fast-path `FLOAT64` support:** Added `fp_read_float()` so single/multi-row batch `INSERT` and O(log N) PK `UPDATE` execute on the zero-alloc fast path for `FLOAT` columns.
- **Page 0 overwrite guard:** `disk::open()` rejects corrupted headers with `next_page_id == 0`.

### Security
- **DDL-in-TX integrity guard:** Rejected `CREATE TABLE`, `DROP TABLE`, `ALTER TABLE ADD COLUMN`, `ALTER TABLE RENAME TO`, `TRUNCATE`, and `VACUUM` inside active `BEGIN` transactions so irreversible catalog mutations can never bypass `ROLLBACK`.
- **`SCRAM-SHA-256` brute-force backoff:** Added `pal_sleep_ms()` (`poll(NULL, 0, ms)`) sleeping 250 ms on failed authentication attempts.
- **WAL payload cap & overflow guard:** Added `MAX_WAL_PAYLOAD = 16 MB` and `rec_end < pos` check in `wal::open()`.
- **Strict `catalog::load()` bounds checks:** Validates `tcount`, `nlen`, `ccount`, `clen`, and slice offsets before reading so malformed catalogs fail cleanly instead of crashing.
- **Lexer string truncation fix:** Rejects string literals >256 bytes with `TOK_ERROR` instead of silently truncating user data.

## [0.1.1.0] — 2026-12-28
### Added
- **Multi-row atomic batch `INSERT INTO t VALUES (...), (...), ...;`:** Supports `INT`, `TEXT`, `BOOL`, and `NULL` in a single round-trip with full constraint checking, rollback on failure, and single `flush_all` + `fdatasync`. Measured **32,494 rows/s** (15.39 ms for 500 rows) over **TCP PG Wire v3** (**120.8×** vs initial `269/s`).
- **Native OpenSSL TLS 1.2/1.3 (`--ssl-cert`, `--ssl-key`):** Auto-detected in `Makefile` when `/usr/include/openssl/ssl.h` is present; verified with `/usr/bin/psql sslmode=require` + `SCRAM-SHA-256` negotiating `TLSv1.3` (`TLS_AES_256_GCM_SHA384`).
- **MVCC Snapshot Read Visibility:** Concurrent `SELECT` readers run non-blocking against committed state (`xmin`/`xmax` header checks) while a writer holds an active transaction; concurrent writes fail safely with PG error `25001`.
- **Unix Domain Socket (`--unix <path>`):** Bypasses TCP/IP stack with atomic `umask(0177)` + `0600` owner-only permissions (`0.121 ms` p50 SELECT).
- **Native embedded Goose benchmark:** `bench/bench_embedded.goose` (apples-to-apples vs SQLite).
- **Security/TLS/MVCC integration suite:** `tests/integration/test_security_tls_mvcc.py`.

### Security
- Owner-only `0600` permissions on `.ldb`, `.wal`, and `.sock` files.
- Fail-closed `--bind-all`: rejects starting on `0.0.0.0` without `LLAMADB_PASSWORD` unless `--insecure-trust` is passed explicitly.
- Fixed Extended Query `Bind` out-of-bounds parameter length crash (`08P01`).
- Rejected overlong `Parse`/`Bind` statements (`54000`) instead of silently truncating queries.
- Replaced hardcoded `BackendKeyData` cancel secret with per-connection CSPRNG bytes (`getentropy`).
- Strict RFC 5802 GS2 header check (`n,,`/`y,,`) in `SCRAM-SHA-256`.

### Performance
- Deferred CRC32C checksum sealing to `buffer::flush_frame()` (1× per disk write instead of 2× per INSERT) with `page::insert_tuple_raw()`.
- Raised B+Tree fanout `MAX_KEYS` from `64` → `300` with binary search + O(1) sequential append fast path (DB file size for 500 rows: `176 KB` → `80 KB`).
- Added 128-slot direct-mapped O(1) lookup cache inside `buffer::BufferPool`.
- Coalesced PG Wire v3 `RowDescription` + `DataRow` + `CommandComplete` + `ReadyForQuery` into a single `send()` syscall.
- Measured results (500 rows, 1 TX): embedded INSERT **51,238/s** (9.76 ms, **~2.0× faster than SQLite**), embedded Point SELECT **5.78 µs p50 / 6.01 µs p95 / 14.4 µs p99** (**~5–30× faster than SQLite**), TCP INSERT **6,057/s** (22.5× vs initial `269/s`), TCP Point SELECT **0.15 ms p50**.
- Added zero-allocation OLTP fast paths (`try_fast_insert`, `try_fast_pk_select`, `try_fast_agg`) in `executor.goose` bypassing the ~38 KB `Statement` struct and ~4.5 KB per-row `Row` struct while keeping full constraints, WAL, undo, and MVCC snapshot visibility. Full 500-row `SUM` scan improved **167.3×** (`5.69 ms` → **`33.98 µs`**); embedded Point `SELECT` p50 reached **`4.31 µs`**.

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
