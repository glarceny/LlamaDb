# LlamaDB

Open-source, modern relational database management system (RDBMS) built from scratch using **Goose** ([`aardappel/goose`](https://github.com/aardappel/goose)).

> Status: **Architecture & Brainstorming Phase** — belum ada kode implementasi.

## Visi Singkat
- **Flat, predictable memory model:** Memanfaatkan kekuatan Goose (tanpa GC, tanpa heap allocator tradisional, struktur data *flat/inline*) agar *latency* stabil dan *cache-friendly*.
- **Modular & clean layered engine:** Setiap subsistem (storage, WAL, index, SQL, optimizer, executor, protocol) terpisah rapi dengan kontrak yang jelas.
- **Standar modern:** ACID + MVCC, WAL dengan CRC32C checksum, slotted pages, B+Tree, dan target kompatibilitas **PostgreSQL Wire Protocol v3** agar developer bisa langsung memakai driver/client yang sudah ada.
- **Open-source friendly:** Struktur repo mudah dipelajari dan dikontribusikan.

## Dokumentasi
- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — Rancangan arsitektur lengkap, struktur modul, format disk/WAL, strategi Goose + FFI, dan roadmap bertahap.
