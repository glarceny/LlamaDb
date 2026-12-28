// LlamaDB v0.0.1.0 — Comprehensive End-to-End Test Suite
// Covers:
//   1. B+Tree persistent index: 200 keys, multi-level splits, lookup, range scan, restart
//   2. WAL: append, CRC32C recovery, BEGIN/COMMIT/ROLLBACK
//   3. Full SQL lifecycle: CREATE TABLE, SHOW TABLES, INSERT, SELECT (WHERE/ORDER BY/LIMIT),
//      UPDATE (MVCC copy-on-write), DELETE, DROP TABLE, full disk restart persistence!
import std;
import llamadb from "../..";
import llamadb.pal.io.io;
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

var passed: i32 = 0;
var failed: i32 = 0;

fn check(cond: bool, name: const u8[:]) {
    if cond {
        passed = passed + 1;
        print("[PASS] ", name);
    } else {
        failed = failed + 1;
        print("[FAIL] ", name);
    }
}

fn test_btree_splits_and_restart() {
    let path = "/tmp/llamadb_btree_test.ldb";
    pal_io::file_remove(path);

    var dm, ok = disk::open(path);
    check(ok, "btree open db");
    var bp = buffer::create();
    var root: u64 = 0;
    var cok = false;
    root, cok = btree::create_tree(bp, dm);
    check(cok && root != 0, "btree create root page");

    // Insert 400 keys out of order (MAX_KEYS=300 -> triggers leaf split + root promotion!).
    var all_ins = true;
    for i in 400 {
        let k = ((i * 37) % 400) + 1;
        if !btree::insert(bp, dm, root, k, (100 + k) as u64, (k % 10) as u64) {
            all_ins = false;
        }
    }
    check(all_ins, "btree insert 400 keys with leaf split and root promotion");
    buffer::flush_all(bp, dm);
    disk::close(dm);

    // Reopen and verify all 400 keys + range scan [50..75].
    var dm2, ok2 = disk::open(path);
    check(ok2, "btree reopen db");
    var bp2 = buffer::create();
    var all_found = true;
    for k in 1..401 {
        let rp, rs, found = btree::search(bp2, dm2, root, k);
        if !found || rp != (100 + k) as u64 || rs != (k % 10) as u64 {
            all_found = false;
        }
    }
    check(all_found, "btree lookup all 400 keys after restart");

    var _, _, miss = btree::search(bp2, dm2, root, 999);
    check(!miss, "btree missing key returns false");

    var rkeys: i64[>..] = [];
    var rpages: u64[>..] = [];
    var rslots: u64[>..] = [];
    let cnt = btree::scan_range(bp2, dm2, root, 50, 75, rkeys, rpages, rslots);
    check(cnt == 26 && rkeys[0] == 50 && rkeys[25] == 75, "btree range scan [50..75] == 26 sorted keys");

    disk::close(dm2);
    pal_io::file_remove(path);
}

fn test_sql_and_wal_end_to_end() {
    let path = "/tmp/llamadb_sql_test.ldb";
    let wpath = "/tmp/llamadb_sql_test.ldb.wal";
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);

    var db, ok = sql_exec::open_db(path);
    check(ok, "sql open_db creates .ldb and .wal");

    let r_ct = sql_exec::execute_sql(db, "CREATE TABLE users (id INT, name TEXT, score INT, active BOOL);");
    check(r_ct.ok, "sql CREATE TABLE users");

    let r_dup = sql_exec::execute_sql(db, "CREATE TABLE users (id INT);");
    check(!r_dup.ok, "sql rejects duplicate table name");

    let r_bg = sql_exec::execute_sql(db, "BEGIN;");
    check(r_bg.ok, "sql BEGIN transaction");

    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'Alice', 95, TRUE);").ok, "sql INSERT row 1");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (2, 'Bob', 80, TRUE);").ok, "sql INSERT row 2");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (3, 'Charlie', 70, FALSE);").ok, "sql INSERT row 3");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (4, 'Diana', 99, TRUE);").ok, "sql INSERT row 4");

    let r_cm = sql_exec::execute_sql(db, "COMMIT;");
    check(r_cm.ok, "sql COMMIT transaction + WAL sync");

    let r_sel = sql_exec::execute_sql(db, "SELECT name, score FROM users WHERE score >= 80 ORDER BY score DESC LIMIT 2;");
    check(
        r_sel.ok && r_sel.rows.len == 2
        && catalog::str_eq(r_sel.rows[0].values[0].text[0..r_sel.rows[0].values[0].text_len], "Diana")
        && r_sel.rows[0].values[1].int_val == 99
        && catalog::str_eq(r_sel.rows[1].values[0].text[0..r_sel.rows[1].values[0].text_len], "Alice"),
        "sql SELECT WHERE >= 80 ORDER BY score DESC LIMIT 2"
    );

    let r_upd = sql_exec::execute_sql(db, "UPDATE users SET score = 100 WHERE name = 'Bob';");
    check(r_upd.ok && r_upd.affected == 1, "sql UPDATE Bob score = 100");

    let r_del = sql_exec::execute_sql(db, "DELETE FROM users WHERE active = FALSE;");
    check(r_del.ok && r_del.affected == 1, "sql DELETE active = FALSE (Charlie)");

    let wal_recs_before = db.wm.records_written;
    check(wal_recs_before >= 8, "wal recorded BEGIN + INSERTs + COMMIT + UPDATE + DELETE");

    sql_exec::close_db(db);

    // Restart completely from disk and verify catalog, B+Tree, MVCC rows, and WAL recovery!
    var db2, ok2 = sql_exec::open_db(path);
    check(ok2, "sql reopen_db after full shutdown");
    check(db2.wm.records_written == wal_recs_before, "wal recovered exact record count with valid CRC32C");

    let r_tabs = sql_exec::execute_sql(db2, "SHOW TABLES;");
    check(r_tabs.ok && r_tabs.rows.len == 1 && catalog::str_eq(r_tabs.rows[0].values[0].text[0..r_tabs.rows[0].values[0].text_len], "users"), "sql SHOW TABLES after restart");

    let r_all = sql_exec::execute_sql(db2, "SELECT name, score FROM users ORDER BY score DESC;");
    check(
        r_all.ok && r_all.rows.len == 3
        && catalog::str_eq(r_all.rows[0].values[0].text[0..r_all.rows[0].values[0].text_len], "Bob")
        && r_all.rows[0].values[1].int_val == 100
        && catalog::str_eq(r_all.rows[1].values[0].text[0..r_all.rows[1].values[0].text_len], "Diana")
        && catalog::str_eq(r_all.rows[2].values[0].text[0..r_all.rows[2].values[0].text_len], "Alice"),
        "sql persisted UPDATE + DELETE survive full restart"
    );

    let r_drop = sql_exec::execute_sql(db2, "DROP TABLE users;");
    check(r_drop.ok, "sql DROP TABLE users");
    let r_tabs2 = sql_exec::execute_sql(db2, "SHOW TABLES;");
    check(r_tabs2.ok && r_tabs2.rows.len == 0, "sql SHOW TABLES empty after DROP");

    sql_exec::close_db(db2);
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);
}

fn main() {
    print("=== LlamaDB v0.0.1.0 End-to-End Test Suite ===");
    test_btree_splits_and_restart();
    test_sql_and_wal_end_to_end();
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("v0.0.1.0 tests failed"); }
}
