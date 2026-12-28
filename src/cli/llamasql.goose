// LlamaDB v0.0.1.0 — llamasql Interactive CLI & Batch Runner
//
// Usage:
//   llamasql <db_path>              (interactive REPL)
//   llamasql <db_path> -c "SQL"     (execute single SQL statement)
import std;
import os;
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

fn print_result(res: const sql_exec::QueryResult&) {
    if !res.ok {
        print("ERROR: ", res.message[0..res.msg_len]);
        return;
    }
    if res.col_count == 0 {
        print(res.message[0..res.msg_len]);
        return;
    }
    var hdr: u8[>..] = [];
    for c in res.col_count {
        if c > 0 { hdr.append(" | "); }
        hdr.append(res.col_names[c].data[0..res.col_names[c].len]);
    }
    print(hdr);
    var sep: u8[>..] = [];
    for _ in hdr.len { sep.push('-'); }
    print(sep);
    for r in res.rows.len {
        var line: u8[>..] = [];
        for c in res.rows[r].val_count {
            if c > 0 { line.append(" | "); }
            let v = res.rows[r].values[c];
            if v.kind == sql_ast::VAL_NULL {
                line.append("NULL");
            } else if v.kind == sql_ast::VAL_INT {
                format(line, v.int_val);
            } else if v.kind == sql_ast::VAL_FLOAT {
                format(line, v.float_val);
            } else if v.kind == sql_ast::VAL_BOOL {
                line.append(if v.bool_val { "true" } else { "false" });
            } else {
                line.append(v.text[0..v.text_len]);
            }
        }
        print(line);
    }
    print("(", res.rows.len, " row(s))");
}

fn run_dot_command(db: sql_exec::Database&, cmd: const u8[:]) -> bool {
    if catalog::str_eq(cmd, ".quit") || catalog::str_eq(cmd, ".exit") {
        return false;
    }
    if catalog::str_eq(cmd, ".help") {
        print("Commands: .tables  .schema  .stats  .help  .quit");
        print("SQL: CREATE TABLE, DROP TABLE, SHOW TABLES, INSERT, SELECT (WHERE/ORDER BY/LIMIT), UPDATE, DELETE, BEGIN, COMMIT, ROLLBACK");
        return true;
    }
    if catalog::str_eq(cmd, ".tables") {
        let res = sql_exec::execute_sql(db, "SHOW TABLES");
        print_result(res);
        return true;
    }
    if catalog::str_eq(cmd, ".schema") {
        var any = false;
        for i in db.cat.table_count {
            let t = db.cat.tables[i];
            if t.dropped { continue; }
            any = true;
            var line: u8[>..] = [];
            format(line, "TABLE ", t.name[0..t.name_len], " (");
            for c in t.col_count {
                if c > 0 { line.append(", "); }
                format(line, t.columns[c].name[0..t.columns[c].name_len], " ", catalog::type_name(t.columns[c].col_type));
                if (t.columns[c].flags & catalog::FLAG_PRIMARY_KEY) != 0 { line.append(" PRIMARY KEY"); }
                else {
                    if (t.columns[c].flags & catalog::FLAG_UNIQUE) != 0 { line.append(" UNIQUE"); }
                    if (t.columns[c].flags & catalog::FLAG_NOT_NULL) != 0 { line.append(" NOT NULL"); }
                }
            }
            format(line, ")  [btree_root=", t.index_root_page, ", next_row_id=", t.next_row_id, "]");
            print(line);
        }
        if !any { print("(no tables)"); }
        return true;
    }
    if catalog::str_eq(cmd, ".stats") {
        print("LlamaDB v0.1.2.0");
        print("  page_size:     ", page::PAGE_SIZE, " bytes");
        print("  next_page_id:  ", db.dm.next_page_id);
        print("  catalog_root:  ", db.dm.catalog_root_page);
        print("  wal_next_lsn:  ", db.wm.next_lsn);
        print("  wal_records:   ", db.wm.records_written);
        print("  wal_bytes:     ", db.wm.write_offset);
        print("  tx_committed:  ", db.tm.committed_count);
        print("  tx_aborted:    ", db.tm.aborted_count);
        return true;
    }
    print("Unknown command: ", cmd, " (type .help)");
    return true;
}

fn main() {
    let argv = args();
    if argv.len < 2 {
        print("LlamaDB v0.1.2.0 — llamasql CLI");
        print("Usage: llamasql <db_path> [-c \"SQL\"]");
        return;
    }
    let db_path = argv[1];
    var db, ok = sql_exec::open_db(db_path);
    if !ok {
        abort("failed to open LlamaDB database file");
    }

    // One-shot mode: llamasql mydb.ldb -c "SELECT * FROM users;"
    if argv.len >= 4 && catalog::str_eq(argv[2], "-c") {
        let res = sql_exec::execute_sql(db, argv[3]);
        print_result(res);
        sql_exec::close_db(db);
        return;
    }

    print("LlamaDB v0.1.2.0 (", db_path, ")");
    print("Type .help for commands, .quit to exit.");
    var line: u8[>..] = [];
    while true {
        write_stdout("llamadb> ");
        flush_stdout();
        line.clear();
        if !read_line(line) { break; }
        let cmd = trim(line);
        if cmd.len == 0 { continue; }
        if cmd[0] == '.' {
            if !run_dot_command(db, cmd) { break; }
            continue;
        }
        let res = sql_exec::execute_sql(db, cmd);
        print_result(res);
    }
    sql_exec::close_db(db);
    print("bye.");
}
