// LlamaDB SQL v2 Test Suite
// Covers: ALTER TABLE ADD COLUMN / RENAME TO, IN / NOT IN, BETWEEN,
//         SELECT DISTINCT, LIMIT + OFFSET pagination, GROUP BY + ORDER BY + LIMIT,
//         CHECKPOINT, SHOW STATS, and full restart persistence.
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
    print("=== LlamaDB SQL v2 Test Suite ===");
    let path = "/tmp/llamadb_sqlv2_test.ldb";
    let wpath = "/tmp/llamadb_sqlv2_test.ldb.wal";
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);

    var db, ok = sql_exec::open_db(path);
    check(ok, "open sqlv2 db");

    check(sql_exec::execute_sql(db, "CREATE TABLE emp (id INT PRIMARY KEY, name TEXT NOT NULL, dept TEXT, pay INT);").ok, "create emp");
    check(sql_exec::execute_sql(db, "INSERT INTO emp VALUES (1, 'Alice', 'Eng', 120);").ok, "insert 1");
    check(sql_exec::execute_sql(db, "INSERT INTO emp VALUES (2, 'Bob', 'Eng', 100);").ok, "insert 2");
    check(sql_exec::execute_sql(db, "INSERT INTO emp VALUES (3, 'Carol', 'Sales', 90);").ok, "insert 3");
    check(sql_exec::execute_sql(db, "INSERT INTO emp VALUES (4, 'Dave', 'Ops', 80);").ok, "insert 4");
    check(sql_exec::execute_sql(db, "INSERT INTO emp VALUES (5, 'Eve', 'Sales', 110);").ok, "insert 5");

    // IN / NOT IN / BETWEEN
    let r_in = sql_exec::execute_sql(db, "SELECT name FROM emp WHERE dept IN ('Eng', 'Ops') ORDER BY id ASC;");
    check(r_in.ok && r_in.rows.len == 3 && txt_eq(r_in.rows[0].values[0], "Alice") && txt_eq(r_in.rows[2].values[0], "Dave"), "WHERE IN (...)");

    let r_nin = sql_exec::execute_sql(db, "SELECT name FROM emp WHERE dept NOT IN ('Eng', 'Ops') ORDER BY id ASC;");
    check(r_nin.ok && r_nin.rows.len == 2 && txt_eq(r_nin.rows[0].values[0], "Carol") && txt_eq(r_nin.rows[1].values[0], "Eve"), "WHERE NOT IN (...)");

    let r_btw = sql_exec::execute_sql(db, "SELECT name FROM emp WHERE pay BETWEEN 90 AND 110 ORDER BY pay ASC;");
    check(r_btw.ok && r_btw.rows.len == 3 && txt_eq(r_btw.rows[0].values[0], "Carol") && txt_eq(r_btw.rows[2].values[0], "Eve"), "WHERE BETWEEN 90 AND 110");

    // DISTINCT
    let r_dist = sql_exec::execute_sql(db, "SELECT DISTINCT dept FROM emp ORDER BY dept ASC;");
    check(r_dist.ok && r_dist.rows.len == 3 && txt_eq(r_dist.rows[0].values[0], "Eng") && txt_eq(r_dist.rows[2].values[0], "Sales"), "SELECT DISTINCT dept");

    // LIMIT + OFFSET pagination
    let r_pg = sql_exec::execute_sql(db, "SELECT name FROM emp ORDER BY id ASC LIMIT 2 OFFSET 2;");
    check(r_pg.ok && r_pg.rows.len == 2 && txt_eq(r_pg.rows[0].values[0], "Carol") && txt_eq(r_pg.rows[1].values[0], "Dave"), "SELECT LIMIT 2 OFFSET 2");

    // GROUP BY + ORDER BY + LIMIT
    let r_gbo = sql_exec::execute_sql(db, "SELECT dept, SUM(pay) FROM emp GROUP BY dept ORDER BY sum DESC LIMIT 2;");
    check(r_gbo.ok && r_gbo.rows.len == 2 && txt_eq(r_gbo.rows[0].values[0], "Eng") && r_gbo.rows[0].values[1].int_val == 220
        && txt_eq(r_gbo.rows[1].values[0], "Sales") && r_gbo.rows[1].values[1].int_val == 200, "GROUP BY ORDER BY sum DESC LIMIT 2");

    // ALTER TABLE ADD COLUMN (old rows default to NULL cleanly!)
    check(sql_exec::execute_sql(db, "ALTER TABLE emp ADD COLUMN city TEXT;").ok, "ALTER TABLE ADD COLUMN city TEXT");
    let r_old = sql_exec::execute_sql(db, "SELECT name, city FROM emp WHERE id = 1;");
    check(r_old.ok && r_old.rows.len == 1 && r_old.rows[0].values[1].kind == sql_ast::VAL_NULL, "existing row returns NULL for new column");
    check(sql_exec::execute_sql(db, "UPDATE emp SET city = 'Jakarta' WHERE id = 1;").ok, "update newly added column");

    // ALTER TABLE RENAME TO
    check(sql_exec::execute_sql(db, "ALTER TABLE emp RENAME TO staff;").ok, "ALTER TABLE RENAME TO staff");
    check(!sql_exec::execute_sql(db, "SELECT * FROM emp;").ok, "old table name no longer exists");
    let r_st = sql_exec::execute_sql(db, "SELECT city FROM staff WHERE id = 1;");
    check(r_st.ok && r_st.rows.len == 1 && txt_eq(r_st.rows[0].values[0], "Jakarta"), "SELECT from renamed table staff");

    // CHECKPOINT & SHOW STATS
    let r_cp = sql_exec::execute_sql(db, "CHECKPOINT;");
    check(r_cp.ok && db.dm.last_checkpoint_lsn > 0, "CHECKPOINT persists checkpoint LSN");
    let r_stats = sql_exec::execute_sql(db, "SHOW STATS;");
    check(r_stats.ok && r_stats.rows.len >= 10, "SHOW STATS returns live telemetry rows");

    let saved_cp_lsn = db.dm.last_checkpoint_lsn;
    sql_exec::close_db(db);

    // Restart and confirm ALTER TABLE + CHECKPOINT LSN survived
    var db2, ok2 = sql_exec::open_db(path);
    check(ok2 && db2.dm.last_checkpoint_lsn == saved_cp_lsn, "CHECKPOINT LSN survives restart");
    let r_fin = sql_exec::execute_sql(db2, "SELECT name, city FROM staff WHERE id = 1;");
    check(r_fin.ok && r_fin.rows.len == 1 && txt_eq(r_fin.rows[0].values[0], "Alice") && txt_eq(r_fin.rows[0].values[1], "Jakarta"),
        "ALTER TABLE ADD COLUMN + RENAME TO survive full restart");

    sql_exec::close_db(db2);
    pal_io::file_remove(path);
    pal_io::file_remove(wpath);
    print("=== Summary: ", passed, " passed, ", failed, " failed ===");
    if failed > 0 { abort("sql v2 tests failed"); }
}
