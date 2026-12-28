# LlamaDB — Product Vision & Positioning

**Tagline:** *Built for Efficiency. Engineered for Reliability.*

LlamaDB is an independent, open-source relational database engine written in **[Goose](https://github.com/aardappel/goose)**, focused on memory efficiency, simple deployment, and compatibility with the PostgreSQL wire ecosystem. It is **not** trying to become a second PostgreSQL.

> **Core Principle:** LlamaDB should be a good database because of its engineering quality — not merely because it is written in Goose. Every advantage must be proven through reproducible benchmarks, not marketing claims.

---

## 1. Core Positioning

**Lightweight. Memory-safe. Zero-GC.**

| Principle | Orientation |
|---|---|
| **Lightweight** | Efficient CPU, RAM, and disk footprint |
| **Zero-GC** | No garbage collector overhead or stop-the-world pauses |
| **Memory-safe** | Minimizes memory management bugs via Goose's flat/arena model |
| **PostgreSQL-compatible** | Reuses the PostgreSQL Wire Protocol v3 ecosystem |

*Note: PostgreSQL Wire Protocol compatibility is a target, not a claim of full drop-in PostgreSQL parity.*

---

## 2. Target Markets

1. **Small-to-Medium Infrastructure *(Primary Focus)***
   VPS deployments, backend applications, small/medium SaaS, and self-hosted workloads.
2. **Embedded Database *(Architectural Compatibility)***
   Keeping the core engine decoupled from networking so in-process embedding remains supported.
3. **Enterprise Infrastructure *(Long-Term)***
   Advanced security, concurrency, and high-availability capabilities as the engine matures.

---

## 3. Five-Phase Development Strategy

| Phase | Scope | Current Status |
|---|---|---|
| **Phase 1 — Foundation** | Storage engine, 8 KB slotted pages, Clock buffer pool, persistent disk storage | ✅ Implemented (`crc32c`, `disk`, `page`, `buffer`) |
| **Phase 2 — Relational Engine** | SQL parser, executor, catalog, data types, constraints, B+Tree indexing | 🟡 Core implemented (`INT`/`TEXT`/`BOOL`/`NULL`, `uuidv7()`, joins, `GROUP BY`/`HAVING`, `ALTER TABLE`) |
| **Phase 3 — Reliability** | Transactions, WAL, crash recovery, savepoints, concurrency control | 🟡 Undo `ROLLBACK`, `SAVEPOINT`, `kill -9` auto-commit flush, torn-tail WAL truncation; full ARIES replay & parallel MVCC next |
| **Phase 4 — Compatibility** | PostgreSQL Wire Protocol v3, SCRAM-SHA-256 auth, client & driver compatibility | 🟡 Simple + Extended Query, `SCRAM-SHA-256`, `poll()` multi-client, tested with `psql`; native TLS & RBAC next |
| **Phase 5 — Production** | Benchmarks, monitoring, backup/recovery, replication, docs, stable release | ⏳ Benchmark harness starting in `bench/` |

---

## 4. Competitive Advantages (Must Be Proven by Benchmarks)

1. **Memory Efficiency** — Low resident memory (RSS) on target workloads compared under equivalent settings.
2. **Predictable Performance** — Consistent p50 / p95 / p99 latency without GC pauses.
3. **Developer Compatibility** — Reuse existing PostgreSQL clients/tooling without learning a custom wire protocol.

---

## 5. Technology Stack

| Specification | Technology |
|---|---|
| **Core Language** | Goose (`pal/` uses minimal C FFI for OS I/O, TCP, crypto) |
| **Database Model** | Relational |
| **Query Language** | SQL |
| **Wire Protocol** | PostgreSQL Wire Protocol v3 |
| **Memory Model** | Zero-GC, flat inline / arena-oriented |
| **Storage** | Persistent disk-based (8 KB slotted pages + WAL) |
| **License** | Apache License 2.0 |
