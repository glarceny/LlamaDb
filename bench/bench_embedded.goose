// LlamaDB Native In-Process (Embedded) Benchmark — Zero TCP Overhead
// Apples-to-apples comparison against embedded SQLite.
import std;
import os;
import llamadb from "..";
import llamadb.pal.io.io;
import llamadb.pal.net.net;
import llamadb.pal.crypto.crypto;
import llamadb.src.common.crc32c;
import llamadb.src.common.codec;
import llamadb.src.storage.page.page;
import llamadb.src.storage.disk.disk;
import llamadb.src.storage.buffer.buffer;
import llamadb.src.storage.wal.wal;
import llamadb.src.tx.tx;
import llamadb.src.index.btree.btree;
import llamadb.src.catalog.catalog;
import llamadb.src.sql.lexer.lexer;
import llamadb.src.sql.ast.ast;
import llamadb.src.sql.parser.parser;
import llamadb.src.sql.executor.executor;
import llamadb.src.server.pgwire;

fn sort_i64(xs: i64[>..]&) {
    for i in 1..xs.len {
        var j = i;
        while j > 0 && xs[j - 1] > xs[j] {
            let t = xs[j - 1];
            xs[j - 1] = xs[j];
            xs[j] = t;
            j = j - 1;
        }
    }
}

fn main() {
    let db_path = "/tmp/llamadb_emb_bench.ldb";
    let wal_path = "/tmp/llamadb_emb_bench.ldb.wal";
    pal_io::file_remove(db_path);
    pal_io::file_remove(wal_path);

    var db, ok = sql_exec::open_db(db_path);
    if !ok { abort("failed to open bench db"); }

    sql_exec::execute_sql(db, "CREATE TABLE kv (id INT PRIMARY KEY, val TEXT NOT NULL, score INT);");

    let rows: i64 = 500;
    let t0 = clock_ns();
    sql_exec::execute_sql(db, "BEGIN;");
    var sql_buf: u8[>..] = [];
    for i in 1..rows + 1 {
        sql_buf.clear();
        format(sql_buf, "INSERT INTO kv VALUES (", i, ", 'payload_", i, "', ", i * 7, ");");
        sql_exec::execute_sql(db, sql_buf);
    }
    sql_exec::execute_sql(db, "COMMIT;");
    let ins_ns = clock_ns() - t0;
    let ins_ms = (ins_ns as f64) / 1000000.0;
    let ins_rps = (rows as f64) / (ins_ns / 1000000000.0);

    var lats: i64[>..] = [];
    for i in 1..201 {
        let k = ((i * 13) % rows) + 1;
        sql_buf.clear();
        format(sql_buf, "SELECT id, val, score FROM kv WHERE id = ", k, ";");
        let ts = clock_ns();
        let res = sql_exec::execute_sql(db, sql_buf);
        let dt = clock_ns() - ts;
        if !res.ok || res.rows.len != 1 { abort("bench lookup mismatch"); }
        lats.push(dt);
    }
    sort_i64(lats);
    let p50_us = (lats[100] as f64) / 1000.0;
    let p95_us = (lats[190] as f64) / 1000.0;
    let p99_us = (lats[198] as f64) / 1000.0;

    let ts2 = clock_ns();
    let rsum = sql_exec::execute_sql(db, "SELECT SUM(score) FROM kv;");
    let sum_us = ((clock_ns() - ts2) as f64) / 1000.0;
    if !rsum.ok { abort("sum failed"); }

    print("=== LlamaDB Embedded (In-Process, Zero TCP) Benchmark ===");
    print("INSERT (500 rows, 1 TX):   ", ins_ms, " ms (", ins_rps, " rows/s)");
    print("Point SELECT p50:          ", p50_us, " us (", p50_us / 1000.0, " ms)");
    print("Point SELECT p95:          ", p95_us, " us (", p95_us / 1000.0, " ms)");
    print("Point SELECT p99:          ", p99_us, " us (", p99_us / 1000.0, " ms)");
    print("Full SUM scan (500 rows):  ", sum_us, " us (", sum_us / 1000.0, " ms)");

    sql_exec::close_db(db);
    pal_io::file_remove(db_path);
    pal_io::file_remove(wal_path);
}
