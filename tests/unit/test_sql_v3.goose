// LlamaDB SQL v3 & Bug-Regression Test Suite
// Tests:
//   - CREATE TABLE IF NOT EXISTS / DROP TABLE IF EXISTS
//   - DESCRIBE <table>
//   - LEFT JOIN (unmatched left row padded with NULLs)
//   - GROUP BY ... HAVING
//   - Atomic two-phase UPDATE (zero partial mutation on intra-batch PK/UNIQUE collision)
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
    print("=== LlamaDB SQL v3 & Regression Test Suite ===");
    let path = "/tmp/llamadb_sqlv3_test.ldb";
    let wpath = "/tmp/llamadb_sqlv3_test.ldb.wal";
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);

    var db, ok = sql_exec::open_db(path);
    check(ok, "open sqlv3 db");

    // 1. IF NOT EXISTS / IF EXISTS
    check(sql_exec::execute_sql(db, "CREATE TABLE IF NOT EXISTS users (id INT PRIMARY KEY, name TEXT NOT NULL, dept TEXT, score INT);").ok, "CREATE TABLE IF NOT EXISTS (fresh)");
    check(sql_exec::execute_sql(db, "CREATE TABLE IF NOT EXISTS users (id INT);").ok, "CREATE TABLE IF NOT EXISTS (already exists -> no error)");
    check(sql_exec::execute_sql(db, "DROP TABLE IF EXISTS ghost_table;").ok, "DROP TABLE IF EXISTS (missing -> no error)");

    // 2. DESCRIBE
    let r_desc = sql_exec::execute_sql(db, "DESCRIBE users;");
    check(r_desc.ok && r_desc.rows.len == 4 && txt_eq(r_desc.rows[0].values[0], "id") && txt_eq(r_desc.rows[0].values[2], "PRIMARY KEY"),
        "DESCRIBE users shows columns and PK constraint");

    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'Alice', 'Eng', 120);").ok, "insert Alice");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (2, 'Bob', 'Eng', 100);").ok, "insert Bob");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (3, 'Carol', 'Sales', 90);").ok, "insert Carol");

    // 3. Atomic two-phase UPDATE regression: intra-batch PK collision must mutate 0 rows!
    let r_bad_upd = sql_exec::execute_sql(db, "UPDATE users SET id = 99 WHERE dept = 'Eng';");
    check(!r_bad_upd.ok, "multi-row UPDATE colliding on PK rejected");
    let r_chk = sql_exec::execute_sql(db, "SELECT id FROM users WHERE dept = 'Eng' ORDER BY id ASC;");
    check(r_chk.ok && r_chk.rows.len == 2 && r_chk.rows[0].values[0].int_val == 1 && r_chk.rows[1].values[0].int_val == 2,
        "atomic UPDATE left BOTH Alice(1) and Bob(2) untouched");

    // 4. LEFT JOIN (Alice & Carol have orders; Bob has none -> NULL)
    check(sql_exec::execute_sql(db, "CREATE TABLE orders (oid INT PRIMARY KEY, uid INT NOT NULL, item TEXT);").ok, "create orders");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (10, 1, 'Laptop');").ok, "insert order 10");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (11, 3, 'Book');").ok, "insert order 11");
    let r_lj = sql_exec::execute_sql(db, "SELECT users.name, orders.item FROM users LEFT JOIN orders ON users.id = orders.uid ORDER BY users.id ASC;");
    check(
        r_lj.ok && r_lj.rows.len == 3
        && txt_eq(r_lj.rows[0].values[0], "Alice") && txt_eq(r_lj.rows[0].values[1], "Laptop")
        && txt_eq(r_lj.rows[1].values[0], "Bob") && r_lj.rows[1].values[1].kind == sql_ast::VAL_NULL
        && txt_eq(r_lj.rows[2].values[0], "Carol") && txt_eq(r_lj.rows[2].values[1], "Book"),
        "LEFT JOIN preserves Bob with NULL right column"
    );

    // 5. GROUP BY ... HAVING
    let r_hav = sql_exec::execute_sql(db, "SELECT dept, SUM(score) FROM users GROUP BY dept HAVING sum >= 200;");
    check(r_hav.ok && r_hav.rows.len == 1 && txt_eq(r_hav.rows[0].values[0], "Eng") && r_hav.rows[0].values[1].int_val == 220,
        "GROUP BY ... HAVING sum >= 200 filters out Sales(90)");

    sql_exec::close_db(db);
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("sql v3 regression tests failed"); }
}
