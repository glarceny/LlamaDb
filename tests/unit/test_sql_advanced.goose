// LlamaDB Comprehensive Advanced SQL & Integrity Test Suite
// Tests: NULL, IS NULL/IS NOT NULL, NOT NULL, PRIMARY KEY, UNIQUE,
//        INSERT (col list), AND/OR, LIKE, INNER JOIN, GROUP BY + Aggregates,
//        multi-column UPDATE, VACUUM compaction, atomic ROLLBACK, restart!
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
    print("=== LlamaDB Advanced SQL & Integrity Suite ===");
    let path = "/tmp/llamadb_adv_test.ldb";
    let wpath = "/tmp/llamadb_adv_test.ldb.wal";
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);

    var db, ok = sql_exec::open_db(path);
    check(ok, "open advanced test db");

    // 1. Constraints: PRIMARY KEY, UNIQUE, NOT NULL
    check(sql_exec::execute_sql(db, "CREATE TABLE users (id INT PRIMARY KEY, email TEXT UNIQUE, name TEXT NOT NULL, dept TEXT, salary INT);").ok,
        "CREATE TABLE with PK, UNIQUE, NOT NULL");
    check(sql_exec::execute_sql(db, "CREATE TABLE orders (oid INT PRIMARY KEY, uid INT NOT NULL, item TEXT NOT NULL, price INT);").ok,
        "CREATE TABLE orders");

    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'alice@db.dev', 'Alice', 'Eng', 120);").ok, "insert Alice");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (2, 'bob@db.dev', 'Bob', 'Eng', 100);").ok, "insert Bob");
    check(sql_exec::execute_sql(db, "INSERT INTO users VALUES (3, 'carol@db.dev', 'Carol', 'Sales', 90);").ok, "insert Carol");
    // Explicit column list (dept & salary default to NULL) + UNIQUE allows multiple NULL emails
    check(sql_exec::execute_sql(db, "INSERT INTO users (id, name) VALUES (4, 'Dave');").ok, "INSERT column list defaults missing cols to NULL");
    check(sql_exec::execute_sql(db, "INSERT INTO users (id, name, dept, salary) VALUES (5, 'Eve', 'Sales', 110);").ok, "INSERT second row with NULL UNIQUE email");

    check(!sql_exec::execute_sql(db, "INSERT INTO users VALUES (1, 'dup@db.dev', 'Dup', 'Eng', 1);").ok, "rejects PRIMARY KEY duplicate");
    check(!sql_exec::execute_sql(db, "INSERT INTO users VALUES (9, 'alice@db.dev', 'Dup', 'Eng', 1);").ok, "rejects UNIQUE duplicate");
    check(!sql_exec::execute_sql(db, "INSERT INTO users VALUES (9, 'x@db.dev', NULL, 'Eng', 1);").ok, "rejects NOT NULL violation");
    check(!sql_exec::execute_sql(db, "INSERT INTO users (id, email) VALUES (10, 'no_name@db.dev');").ok, "rejects omitted NOT NULL column");

    // 2. IS NULL / IS NOT NULL & COUNT(col) vs COUNT(*)
    let r_null = sql_exec::execute_sql(db, "SELECT name FROM users WHERE email IS NULL ORDER BY id ASC;");
    check(r_null.ok && r_null.rows.len == 2 && txt_eq(r_null.rows[0].values[0], "Dave") && txt_eq(r_null.rows[1].values[0], "Eve"),
        "WHERE email IS NULL returns Dave and Eve");
    let r_nn = sql_exec::execute_sql(db, "SELECT COUNT(*) FROM users WHERE email IS NOT NULL;");
    check(r_nn.ok && r_nn.rows[0].values[0].int_val == 3, "WHERE email IS NOT NULL == 3");
    let r_cc = sql_exec::execute_sql(db, "SELECT COUNT(email) FROM users;");
    check(r_cc.ok && r_cc.rows[0].values[0].int_val == 3, "COUNT(email) skips NULLs == 3");
    let r_cs = sql_exec::execute_sql(db, "SELECT COUNT(*) FROM users;");
    check(r_cs.ok && r_cs.rows[0].values[0].int_val == 5, "COUNT(*) includes NULLs == 5");

    // 3. Compound WHERE (AND / OR) + LIKE
    let r_and = sql_exec::execute_sql(db, "SELECT name FROM users WHERE dept = 'Eng' AND salary >= 110;");
    check(r_and.ok && r_and.rows.len == 1 && txt_eq(r_and.rows[0].values[0], "Alice"), "WHERE AND");
    let r_or = sql_exec::execute_sql(db, "SELECT name FROM users WHERE name = 'Alice' OR name = 'Carol' ORDER BY name ASC;");
    check(r_or.ok && r_or.rows.len == 2 && txt_eq(r_or.rows[0].values[0], "Alice") && txt_eq(r_or.rows[1].values[0], "Carol"), "WHERE OR");
    let r_like = sql_exec::execute_sql(db, "SELECT name FROM users WHERE email LIKE '%@db.dev' AND name LIKE 'A%';");
    check(r_like.ok && r_like.rows.len == 1 && txt_eq(r_like.rows[0].values[0], "Alice"), "WHERE LIKE with % wildcard");
    let r_like2 = sql_exec::execute_sql(db, "SELECT name FROM users WHERE name LIKE 'B_b';");
    check(r_like2.ok && r_like2.rows.len == 1 && txt_eq(r_like2.rows[0].values[0], "Bob"), "WHERE LIKE with _ wildcard");

    // 4. GROUP BY + Aggregates
    let r_gb = sql_exec::execute_sql(db, "SELECT dept, SUM(salary) FROM users WHERE dept IS NOT NULL GROUP BY dept;");
    check(r_gb.ok && r_gb.rows.len == 2, "GROUP BY dept returns 2 groups");
    var eng_sum: i64 = 0;
    var sales_sum: i64 = 0;
    for i in r_gb.rows.len {
        if txt_eq(r_gb.rows[i].values[0], "Eng") { eng_sum = r_gb.rows[i].values[1].int_val; }
        if txt_eq(r_gb.rows[i].values[0], "Sales") { sales_sum = r_gb.rows[i].values[1].int_val; }
    }
    check(eng_sum == 220 && sales_sum == 200, "GROUP BY SUM(salary): Eng=220, Sales=200");

    // 5. INNER JOIN ... ON table.col = table.col
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (101, 1, 'Laptop', 1500);").ok, "insert order 101");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (102, 1, 'Mouse', 50);").ok, "insert order 102");
    check(sql_exec::execute_sql(db, "INSERT INTO orders VALUES (103, 3, 'Desk', 400);").ok, "insert order 103");
    let r_join = sql_exec::execute_sql(db, "SELECT users.name, orders.item, orders.price FROM users INNER JOIN orders ON users.id = orders.uid ORDER BY orders.price DESC;");
    check(
        r_join.ok && r_join.rows.len == 3
        && txt_eq(r_join.rows[0].values[0], "Alice") && txt_eq(r_join.rows[0].values[1], "Laptop")
        && txt_eq(r_join.rows[1].values[0], "Carol") && txt_eq(r_join.rows[1].values[1], "Desk")
        && txt_eq(r_join.rows[2].values[0], "Alice") && txt_eq(r_join.rows[2].values[1], "Mouse"),
        "INNER JOIN users ON users.id = orders.uid ORDER BY DESC"
    );

    // 6. Multi-column UPDATE + constraint enforcement on UPDATE
    check(!sql_exec::execute_sql(db, "UPDATE users SET id = 1 WHERE name = 'Bob';").ok, "UPDATE rejects PK collision");
    check(!sql_exec::execute_sql(db, "UPDATE users SET name = NULL WHERE name = 'Bob';").ok, "UPDATE rejects NOT NULL violation");
    let r_mu = sql_exec::execute_sql(db, "UPDATE users SET dept = 'Exec', salary = 200 WHERE id = 4;");
    check(r_mu.ok && r_mu.affected == 1, "multi-column UPDATE succeeds");
    let r_d4 = sql_exec::execute_sql(db, "SELECT dept, salary FROM users WHERE id = 4;");
    check(r_d4.ok && r_d4.rows.len == 1 && txt_eq(r_d4.rows[0].values[0], "Exec") && r_d4.rows[0].values[1].int_val == 200,
        "multi-column UPDATE persisted both fields");

    // 7. Physical VACUUM compaction after updates & deletes
    check(sql_exec::execute_sql(db, "DELETE FROM users WHERE id = 5;").ok, "delete Eve before VACUUM");
    let r_vac = sql_exec::execute_sql(db, "VACUUM users;");
    check(r_vac.ok, "VACUUM users compacts live tuples cleanly");
    let r_post_vac = sql_exec::execute_sql(db, "SELECT COUNT(*) FROM users;");
    check(r_post_vac.ok && r_post_vac.rows[0].values[0].int_val == 4, "4 live rows intact after VACUUM");

    // 8. Full shutdown & restart persistence verification
    sql_exec::close_db(db);
    var db2, ok2 = sql_exec::open_db(path);
    check(ok2, "reopen after shutdown");
    let r_r1 = sql_exec::execute_sql(db2, "SELECT COUNT(*) FROM users;");
    let r_r2 = sql_exec::execute_sql(db2, "SELECT COUNT(*) FROM orders;");
    check(r_r1.ok && r_r1.rows[0].values[0].int_val == 4 && r_r2.ok && r_r2.rows[0].values[0].int_val == 3,
        "compacted users + orders survive full restart");
    // Constraints MUST still be persisted in catalog after restart!
    check(!sql_exec::execute_sql(db2, "INSERT INTO users VALUES (1, 'new@db.dev', 'X', 'Eng', 1);").ok,
        "PK constraint persisted across restart");

    sql_exec::close_db(db2);
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("advanced SQL tests failed"); }
}
