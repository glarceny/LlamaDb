// LlamaDB SQL v4 Test Suite
// Tests: ON CONFLICT DO NOTHING, RIGHT JOIN, FULL OUTER JOIN, TRUNCATE TABLE
import std;
import llamadb from "../..";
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

fn txt_eq(v: const sql_ast::Value, s: const u8[:]) -> bool {
    return v.kind == sql_ast::VAL_TEXT && catalog::str_eq(v.text[0..v.text_len], s);
}

fn main() {
    print("=== LlamaDB SQL v4 Test Suite ===");
    let path = "/tmp/llamadb_sqlv4_test.ldb";
    let wpath = "/tmp/llamadb_sqlv4_test.ldb.wal";
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);

    var db, ok = sql_exec::open_db(path);
    check(ok, "open sqlv4 db");

    check(sql_exec::execute_sql(db, "CREATE TABLE users (id INT PRIMARY KEY, name TEXT NOT NULL);").ok, "create users");
    check(sql_exec::execute_sql(db, "CREATE TABLE orders (oid INT PRIMARY KEY, uid INT NOT NULL, item TEXT);").ok, "create orders");

    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'Alice');").ok, "insert Alice");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (2, 'Bob');").ok, "insert Bob");

    // ON CONFLICT DO NOTHING (idempotent insert!)
    let r_oc = sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'AliceDup') ON CONFLICT DO NOTHING;");
    check(r_oc.ok && r_oc.affected == 0, "ON CONFLICT DO NOTHING returns INSERT 0 0 without error");
    let r_name = sql_exec::execute_sql(db, "SELECT name FROM users WHERE id = 1;");
    check(r_name.ok && r_name.rows.len == 1 && txt_eq(r_name.rows[0].values[0], "Alice"), "original row untouched after ON CONFLICT DO NOTHING");

    // Orders: 10 belongs to Alice(1), 20 is orphaned (uid=99 not in users)
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (10, 1, 'Laptop');").ok, "insert order 10");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (20, 99, 'GhostItem');").ok, "insert order 20");

    // RIGHT JOIN keeps GhostItem with NULL user
    let r_rj = sql_exec::execute_sql(db, "SELECT users.name, orders.item FROM users RIGHT JOIN orders ON users.id = orders.uid ORDER BY orders.oid ASC;");
    check(
        r_rj.ok && r_rj.rows.len == 2
        && txt_eq(r_rj.rows[0].values[0], "Alice") && txt_eq(r_rj.rows[0].values[1], "Laptop")
        && r_rj.rows[1].values[0].kind == sql_ast::VAL_NULL && txt_eq(r_rj.rows[1].values[1], "GhostItem"),
        "RIGHT JOIN preserves unmatched right row with NULL left column"
    );

    // FULL OUTER JOIN keeps Alice+Laptop, Bob+NULL, AND NULL+GhostItem!
    let r_fj = sql_exec::execute_sql(db, "SELECT users.name, orders.item FROM users FULL OUTER JOIN orders ON users.id = orders.uid;");
    check(r_fj.ok && r_fj.rows.len == 3, "FULL OUTER JOIN returns 3 rows (matched + left unmatched + right unmatched)");

    // TRUNCATE TABLE wipes all rows cleanly while keeping schema
    check(sql_exec::execute_sql(db, "TRUNCATE TABLE orders;").ok, "TRUNCATE TABLE orders");
    let r_cnt = sql_exec::execute_sql(db, "SELECT COUNT(*) FROM orders;");
    check(r_cnt.ok && r_cnt.rows[0].values[0].int_val == 0, "orders empty after TRUNCATE");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (30, 1, 'AfterTrunc');").ok, "INSERT works cleanly after TRUNCATE");

    sql_exec::close_db(db);
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("sql v4 tests failed"); }
}
