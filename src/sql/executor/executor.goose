// LlamaDB SQL Execution Engine (flat structs + MVCC-ready tuple layout)
// Executes parsed SQL statements against Slotted Heap Pages, B+Tree Index,
// System Catalog, Write-Ahead Log (WAL), and Transaction Manager.
//
// Tuple binary layout inside heap slotted page:
//   0..1    alive   (u8: 1 = active, 0 = deleted/superseded)
//   1..9    xmin    (u64: MVCC creating TxID)
//   9..17   xmax    (u64: MVCC deleting TxID, 0 = live)
//   17..25  row_id  (i64 as u64)
//   25..    columns encoded in schema order:
//             INT:  8 bytes (i64 LE)
//             BOOL: 1 byte (0/1)
//             TEXT: 4-byte len (u32 LE) + UTF-8 bytes
namespace sql_exec;

let TUP_HDR_SIZE: i64 = 25;

struct Database {
    dm: disk::DiskManager,
    bp: buffer::BufferPool,
    wm: wal::WalManager,
    tm: tx::TxManager,
    cat: catalog::Catalog,
    is_open: bool,
}

struct Row {
    row_id: i64,
    values: sql_ast::Value[16],
    val_count: i64,
}

struct QueryResult {
    ok: bool,
    message: u8[128],
    msg_len: i64,
    col_names: sql_ast::NameBuf[16],
    col_types: u8[16],
    col_count: i64,
    affected: i64,
    rows: Row[>..],
}

fn empty_row(rid: i64) -> Row {
    return Row { row_id: rid, values: [sql_ast::empty_value(); 16], val_count: 0 };
}

fn ok_msg(msg: const u8[:], affected: i64) -> QueryResult {
    var r = QueryResult {
        ok: true,
        message: [0; 128],
        msg_len: 0,
        col_names: [sql_ast::empty_name(); 16],
        col_types: [catalog::COL_TEXT; 16],
        col_count: 0,
        affected: affected,
        rows: [],
    };
    r.msg_len = catalog::copy_name(r.message[0..128], msg);
    return r;
}

fn err_msg(msg: const u8[:]) -> QueryResult {
    var r = ok_msg(msg, 0);
    r.ok = false;
    return r;
}

fn open_db(path: const u8[:]) -> Database, bool {
    var wal_path: u8[>..] = [];
    for i in path.len { wal_path.push(path[i]); }
    wal_path.append(".wal");

    let dm, dok = disk::open(path);
    var bp = buffer::create();
    var empty_wm = wal::WalManager { fd: -1, next_lsn: 1, write_offset: 0, records_written: 0, is_open: false };
    if !dok {
        return Database { dm: dm, bp: bp, wm: empty_wm, tm: tx::create(), cat: catalog::create(), is_open: false }, false;
    }
    let wm, wok = wal::open(wal_path);
    if !wok {
        var dm_tmp = dm;
        disk::close(dm_tmp);
        return Database { dm: dm_tmp, bp: bp, wm: wm, tm: tx::create(), cat: catalog::create(), is_open: false }, false;
    }
    var dm_mut = dm;
    let cat, cok = catalog::load(bp, dm_mut);
    if !cok {
        var wm_tmp = wm;
        wal::close(wm_tmp);
        disk::close(dm_mut);
        return Database { dm: dm_mut, bp: bp, wm: wm_tmp, tm: tx::create(), cat: cat, is_open: false }, false;
    }
    return Database { dm: dm_mut, bp: bp, wm: wm, tm: tx::create(), cat: cat, is_open: true }, true;
}

fn close_db(db: Database&) {
    if !db.is_open { return; }
    catalog::save(db.cat, db.bp, db.dm);
    buffer::flush_all(db.bp, db.dm);
    disk::close(db.dm);
    wal::close(db.wm);
    db.is_open = false;
}

fn encode_tuple(xmin: u64, row_id: i64, values: const sql_ast::Value[:], val_count: i64) -> u8[>..] {
    var out: u8[>..] = [];
    var tmp4: u8[4] = [0; 4];
    var tmp8: u8[8] = [0; 8];
    out.push(1); // alive = 1
    codec::put_u64le(tmp8[0..8], 0, xmin);
    for k in 8 { out.push(tmp8[k]); }
    codec::put_u64le(tmp8[0..8], 0, 0); // xmax = 0
    for k in 8 { out.push(tmp8[k]); }
    codec::put_u64le(tmp8[0..8], 0, row_id as! u64);
    for k in 8 { out.push(tmp8[k]); }
    for i in val_count {
        let v = values[i];
        if v.kind == sql_ast::VAL_INT {
            codec::put_u64le(tmp8[0..8], 0, v.int_val as! u64);
            for k in 8 { out.push(tmp8[k]); }
        } else if v.kind == sql_ast::VAL_BOOL {
            out.push(if v.bool_val { 1 } else { 0 });
        } else {
            codec::put_u32le(tmp4[0..4], 0, v.text_len as u32);
            for k in 4 { out.push(tmp4[k]); }
            for k in v.text_len { out.push(v.text[k]); }
        }
    }
    return out;
}

fn decode_tuple(raw: const u8[:], tbl: catalog::TableDef&) -> Row, bool {
    var row = empty_row(0);
    if raw.len < TUP_HDR_SIZE { return row, false; }
    if raw[0] != 1 { return row, false; }
    row.row_id = codec::get_u64le(raw, 17) as! i64;
    var pos: i64 = TUP_HDR_SIZE;
    for c in tbl.col_count {
        let ct = tbl.columns[c].col_type;
        if ct == catalog::COL_INT {
            if pos + 8 > raw.len { return row, false; }
            let iv = codec::get_u64le(raw, pos) as! i64;
            pos = pos + 8;
            row.values[c] = sql_ast::Value { kind: sql_ast::VAL_INT, int_val: iv, bool_val: false, text: [0; 128], text_len: 0 };
        } else if ct == catalog::COL_BOOL {
            if pos + 1 > raw.len { return row, false; }
            let bv = raw[pos] != 0;
            pos = pos + 1;
            row.values[c] = sql_ast::Value { kind: sql_ast::VAL_BOOL, int_val: if bv { 1 } else { 0 }, bool_val: bv, text: [0; 128], text_len: 0 };
        } else {
            if pos + 4 > raw.len { return row, false; }
            let slen = codec::get_u32le(raw, pos) as i64;
            pos = pos + 4;
            if pos + slen > raw.len { return row, false; }
            var v = sql_ast::empty_value();
            v.kind = sql_ast::VAL_TEXT;
            v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], raw[pos..pos + slen]);
            pos = pos + slen;
            row.values[c] = v;
        }
        row.val_count = c + 1;
    }
    return row, true;
}

fn compare_values(a: const sql_ast::Value, b: const sql_ast::Value) -> i32 {
    if a.kind == sql_ast::VAL_INT && b.kind == sql_ast::VAL_INT {
        if a.int_val < b.int_val { return -1; }
        if a.int_val > b.int_val { return 1; }
        return 0;
    }
    if a.kind == sql_ast::VAL_BOOL && b.kind == sql_ast::VAL_BOOL {
        let ai = if a.bool_val { 1 } else { 0 };
        let bi = if b.bool_val { 1 } else { 0 };
        if ai < bi { return -1; }
        if ai > bi { return 1; }
        return 0;
    }
    let min_len = if a.text_len < b.text_len { a.text_len } else { b.text_len };
    for i in min_len {
        if a.text[i] < b.text[i] { return -1; }
        if a.text[i] > b.text[i] { return 1; }
    }
    if a.text_len < b.text_len { return -1; }
    if a.text_len > b.text_len { return 1; }
    return 0;
}

fn match_where(row: const Row, tbl: catalog::TableDef&, wc: sql_ast::WhereClause&) -> bool {
    if !wc.has_where { return true; }
    let ci = catalog::find_column(tbl, wc.col_name[0..wc.col_len]);
    if ci < 0 || ci >= row.val_count { return false; }
    let cmp = compare_values(row.values[ci], wc.val);
    if wc.op == sql_ast::OP_EQ { return cmp == 0; }
    if wc.op == sql_ast::OP_NEQ { return cmp != 0; }
    if wc.op == sql_ast::OP_LT { return cmp < 0; }
    if wc.op == sql_ast::OP_LTE { return cmp <= 0; }
    if wc.op == sql_ast::OP_GT { return cmp > 0; }
    if wc.op == sql_ast::OP_GTE { return cmp >= 0; }
    return false;
}

fn insert_row_heap(db: Database&, tbl_idx: i64, tuple: const u8[:]) -> u64, u64, bool {
    let last_pid = db.cat.tables[tbl_idx].heap_last_page;
    if last_pid != 0 {
        let f, ok = buffer::fetch_page(db.bp, db.dm, last_pid);
        if ok {
            let slot, iok = page::insert_tuple(buffer::frame_slice(db.bp, f), tuple);
            if iok {
                buffer::unpin_page(db.bp, f, true);
                return last_pid, slot as u64, true;
            }
            buffer::unpin_page(db.bp, f, false);
        }
    }
    let nf, new_pid, nok = buffer::new_page(db.bp, db.dm, page::TYPE_HEAP);
    if !nok { return 0, 0, false; }
    let slot, iok = page::insert_tuple(buffer::frame_slice(db.bp, nf), tuple);
    buffer::unpin_page(db.bp, nf, iok);
    if !iok { return 0, 0, false; }
    if db.cat.tables[tbl_idx].heap_first_page == 0 {
        db.cat.tables[tbl_idx].heap_first_page = new_pid;
    }
    db.cat.tables[tbl_idx].heap_last_page = new_pid;
    return new_pid, slot as u64, true;
}

fn set_tuple_alive(db: Database&, rpage: u64, rslot: u64, alive: u8, xmax: u64) -> bool {
    let f, ok = buffer::fetch_page(db.bp, db.dm, rpage);
    if !ok { return false; }
    let slot_off = page::HEADER_SIZE + (rslot as i64) * page::SLOT_SIZE;
    let off = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off);
    let len = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off + 2);
    if len < TUP_HDR_SIZE || off + len > page::PAGE_SIZE {
        buffer::unpin_page(db.bp, f, false);
        return false;
    }
    var ps = buffer::frame_slice(db.bp, f);
    ps[off] = alive;
    codec::put_u64le(ps, off + 9, xmax);
    page::seal_checksum(ps);
    buffer::unpin_page(db.bp, f, true);
    return true;
}

fn mark_tuple_dead(db: Database&, rpage: u64, rslot: u64, xmax: u64) -> bool {
    return set_tuple_alive(db, rpage, rslot, 0, xmax);
}

fn apply_undo_stack(db: Database&) -> i64 {
    var undone: i64 = 0;
    var i = db.tm.undo_count - 1;
    while i >= 0 {
        let u = db.tm.undo[i];
        if u.kind == tx::UNDO_INSERT {
            set_tuple_alive(db, u.new_page, u.new_slot, 0, db.tm.current_tx_id);
            undone = undone + 1;
        } else if u.kind == tx::UNDO_DELETE {
            set_tuple_alive(db, u.old_page, u.old_slot, 1, 0);
            undone = undone + 1;
        } else if u.kind == tx::UNDO_UPDATE {
            set_tuple_alive(db, u.new_page, u.new_slot, 0, db.tm.current_tx_id);
            set_tuple_alive(db, u.old_page, u.old_slot, 1, 0);
            if u.tbl_idx >= 0 && u.tbl_idx < db.cat.table_count {
                btree::insert(db.bp, db.dm, db.cat.tables[u.tbl_idx].index_root_page, u.row_id, u.old_page, u.old_slot);
            }
            undone = undone + 1;
        }
        i = i - 1;
    }
    return undone;
}

fn execute_stmt(db: Database&, st: sql_ast::Statement&) -> QueryResult {
    if st.kind == sql_ast::STMT_BEGIN {
        let tid, ok = tx::begin(db.tm, db.wm);
        if !ok { return err_msg("transaction already active or WAL error"); }
        var msg: u8[>..] = [];
        format(msg, "BEGIN (tx_id=", tid, ")");
        return ok_msg(msg, 0);
    }
    if st.kind == sql_ast::STMT_COMMIT {
        if !tx::commit(db.tm, db.wm) { return err_msg("no active transaction"); }
        buffer::flush_all(db.bp, db.dm);
        catalog::save(db.cat, db.bp, db.dm);
        return ok_msg("COMMIT", 0);
    }
    if st.kind == sql_ast::STMT_ROLLBACK {
        if !db.tm.active { return err_msg("no active transaction"); }
        let undone = apply_undo_stack(db);
        if !tx::finish_abort(db.tm, db.wm) { return err_msg("WAL abort write failed"); }
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        var msg: u8[>..] = [];
        format(msg, "ROLLBACK (reverted ", undone, " op(s))");
        return ok_msg(msg, undone);
    }
    if st.kind == sql_ast::STMT_SET {
        return ok_msg("SET", 0);
    }
    if st.kind == sql_ast::STMT_SELECT_EXPR {
        var res = ok_msg("SELECT 1", 1);
        var r = empty_row(1);
        if st.expr_is_version {
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "version");
            res.col_types[0] = catalog::COL_TEXT;
            var v = sql_ast::empty_value();
            v.kind = sql_ast::VAL_TEXT;
            v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], "LlamaDB 0.0.1.0 (Goose systems engine, PG wire v3)");
            r.values[0] = v;
        } else {
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "?column?");
            res.col_types[0] = st.expr_val.kind;
            r.values[0] = st.expr_val;
        }
        res.col_count = 1;
        r.val_count = 1;
        res.rows.push(r);
        return res;
    }
    if st.kind == sql_ast::STMT_SHOW_TABLES {
        var res = ok_msg("OK", 0);
        res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "table_name");
        res.col_count = 1;
        for i in db.cat.table_count {
            if !db.cat.tables[i].dropped {
                var r = empty_row(i);
                var v = sql_ast::empty_value();
                v.kind = sql_ast::VAL_TEXT;
                v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                r.values[0] = v;
                r.val_count = 1;
                res.rows.push(r);
            }
        }
        res.affected = res.rows.len;
        return res;
    }
    if st.kind == sql_ast::STMT_CREATE_TABLE {
        let tname = st.table_name[0..st.table_len];
        if catalog::find_table(db.cat, tname) >= 0 {
            return err_msg("table already exists");
        }
        if db.cat.table_count >= catalog::MAX_TABLES {
            return err_msg("maximum table limit reached (32)");
        }
        let idx_root, iok = btree::create_tree(db.bp, db.dm);
        if !iok { return err_msg("failed to allocate B+Tree root page"); }
        var tbl = catalog::empty_table();
        tbl.name_len = catalog::copy_name(tbl.name[0..catalog::MAX_NAME], tname);
        tbl.col_count = st.col_spec_count;
        for i in st.col_spec_count {
            tbl.columns[i].name_len = catalog::copy_name(tbl.columns[i].name[0..catalog::MAX_NAME], st.col_specs[i].name[0..st.col_specs[i].name_len]);
            tbl.columns[i].col_type = st.col_specs[i].col_type;
        }
        tbl.index_root_page = idx_root;
        tbl.next_row_id = 1;
        db.cat.tables[db.cat.table_count] = tbl;
        db.cat.table_count = db.cat.table_count + 1;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("CREATE TABLE", 0);
    }
    if st.kind == sql_ast::STMT_DROP_TABLE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        db.cat.tables[ti].dropped = true;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("DROP TABLE", 0);
    }
    if st.kind == sql_ast::STMT_INSERT {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        if st.value_count != db.cat.tables[ti].col_count {
            return err_msg("column count does not match value count");
        }
        for c in st.value_count {
            if db.cat.tables[ti].columns[c].col_type != st.values[c].kind {
                return err_msg("type mismatch in INSERT VALUES");
            }
        }
        let rid = db.cat.tables[ti].next_row_id;
        db.cat.tables[ti].next_row_id = rid + 1;
        let xmin = if db.tm.active { db.tm.current_tx_id } else { 0 };
        let tup = encode_tuple(xmin, rid, st.values[0..st.value_count], st.value_count);
        let rpage, rslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
        if !hok { return err_msg("failed to insert row into heap page"); }
        let bok = btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, rid, rpage, rslot);
        if !bok { return err_msg("failed to update B+Tree index"); }
        tx::push_undo(db.tm, tx::UndoEntry {
            kind: tx::UNDO_INSERT,
            tbl_idx: ti,
            row_id: rid,
            new_page: rpage,
            new_slot: rslot,
            old_page: 0,
            old_slot: 0,
        });
        tx::log_op(db.tm, db.wm, wal::REC_INSERT, tup[0..tup.len]);
        catalog::save(db.cat, db.bp, db.dm);
        return ok_msg("INSERT 1", 1);
    }
    if st.kind == sql_ast::STMT_SELECT {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        if st.where_clause.has_where && catalog::find_column(db.cat.tables[ti], st.where_clause.col_name[0..st.where_clause.col_len]) < 0 {
            return err_msg("unknown column in WHERE clause");
        }
        var order_idx: i64 = -1;
        if st.has_order_by {
            order_idx = catalog::find_column(db.cat.tables[ti], st.order_col[0..st.order_col_len]);
            if order_idx < 0 { return err_msg("unknown column in ORDER BY clause"); }
        }
        if st.is_explain {
            var plan = ok_msg("EXPLAIN", 0);
            plan.col_names[0].len = catalog::copy_name(plan.col_names[0].data[0..64], "QUERY PLAN");
            plan.col_types[0] = catalog::COL_TEXT;
            plan.col_count = 1;
            var line: u8[>..] = [];
            format(line, "BTreeIndexScan on ", st.table_name[0..st.table_len], " (root_page=", db.cat.tables[ti].index_root_page, ")");
            var r0 = empty_row(1);
            r0.values[0].kind = sql_ast::VAL_TEXT;
            r0.values[0].text_len = catalog::copy_name(r0.values[0].text[0..sql_ast::MAX_TEXT], line);
            r0.val_count = 1;
            plan.rows.push(r0);
            if st.where_clause.has_where {
                var fl: u8[>..] = [];
                format(fl, "  -> Filter on ", st.where_clause.col_name[0..st.where_clause.col_len]);
                var rf = empty_row(2);
                rf.values[0].kind = sql_ast::VAL_TEXT;
                rf.values[0].text_len = catalog::copy_name(rf.values[0].text[0..sql_ast::MAX_TEXT], fl);
                rf.val_count = 1;
                plan.rows.push(rf);
            }
            if st.agg_kind != sql_ast::AGG_NONE {
                var ra = empty_row(3);
                ra.values[0].kind = sql_ast::VAL_TEXT;
                ra.values[0].text_len = catalog::copy_name(ra.values[0].text[0..sql_ast::MAX_TEXT], "  -> Aggregate");
                ra.val_count = 1;
                plan.rows.push(ra);
            }
            if st.has_order_by {
                var sl: u8[>..] = [];
                format(sl, "  -> Sort by ", st.order_col[0..st.order_col_len], if st.order_desc { " DESC" } else { " ASC" });
                var rs = empty_row(4);
                rs.values[0].kind = sql_ast::VAL_TEXT;
                rs.values[0].text_len = catalog::copy_name(rs.values[0].text[0..sql_ast::MAX_TEXT], sl);
                rs.val_count = 1;
                plan.rows.push(rs);
            }
            if st.has_limit {
                var ll: u8[>..] = [];
                format(ll, "  -> Limit ", st.limit_val);
                var rl = empty_row(5);
                rl.values[0].kind = sql_ast::VAL_TEXT;
                rl.values[0].text_len = catalog::copy_name(rl.values[0].text[0..sql_ast::MAX_TEXT], ll);
                rl.val_count = 1;
                plan.rows.push(rl);
            }
            plan.affected = plan.rows.len;
            return plan;
        }
        var agg_idx: i64 = -1;
        if st.agg_kind != sql_ast::AGG_NONE && st.agg_kind != sql_ast::AGG_COUNT_STAR {
            agg_idx = catalog::find_column(db.cat.tables[ti], st.agg_col[0..st.agg_col_len]);
            if agg_idx < 0 { return err_msg("unknown column in aggregate function"); }
            if (st.agg_kind == sql_ast::AGG_SUM || st.agg_kind == sql_ast::AGG_AVG)
                && db.cat.tables[ti].columns[agg_idx].col_type != catalog::COL_INT {
                return err_msg("SUM/AVG require an INT column");
            }
        }
        var proj_idx: i64[16] = [0; 16];
        var res = ok_msg("OK", 0);
        if st.agg_kind != sql_ast::AGG_NONE {
            res.col_count = 1;
            res.col_types[0] = catalog::COL_INT;
            var cname: u8[>..] = [];
            if st.agg_kind == sql_ast::AGG_COUNT_STAR { cname.append("count"); }
            else if st.agg_kind == sql_ast::AGG_COUNT { cname.append("count"); }
            else if st.agg_kind == sql_ast::AGG_SUM { cname.append("sum"); }
            else if st.agg_kind == sql_ast::AGG_AVG { cname.append("avg"); }
            else if st.agg_kind == sql_ast::AGG_MIN { cname.append("min"); res.col_types[0] = db.cat.tables[ti].columns[agg_idx].col_type; }
            else { cname.append("max"); res.col_types[0] = db.cat.tables[ti].columns[agg_idx].col_type; }
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], cname);
        } else if st.select_all {
            let cc = db.cat.tables[ti].col_count;
            for c in cc {
                proj_idx[c] = c;
                res.col_names[c].len = catalog::copy_name(res.col_names[c].data[0..64], db.cat.tables[ti].columns[c].name[0..db.cat.tables[ti].columns[c].name_len]);
                res.col_types[c] = db.cat.tables[ti].columns[c].col_type;
            }
            res.col_count = cc;
        } else {
            for c in st.select_col_count {
                let ci = catalog::find_column(db.cat.tables[ti], st.select_cols[c].data[0..st.select_cols[c].len]);
                if ci < 0 { return err_msg("unknown column in SELECT list"); }
                proj_idx[c] = ci;
                res.col_names[c].len = catalog::copy_name(res.col_names[c].data[0..64], db.cat.tables[ti].columns[ci].name[0..db.cat.tables[ti].columns[ci].name_len]);
                res.col_types[c] = db.cat.tables[ti].columns[ci].col_type;
            }
            res.col_count = st.select_col_count;
        }

        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);

        var matched: Row[>..] = [];
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
            if tok {
                let row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && match_where(row, db.cat.tables[ti], st.where_clause) {
                    matched.push(row);
                }
            }
            buffer::unpin_page(db.bp, f, false);
        }
        if st.agg_kind != sql_ast::AGG_NONE {
            var arow = empty_row(1);
            arow.val_count = 1;
            if st.agg_kind == sql_ast::AGG_COUNT_STAR || st.agg_kind == sql_ast::AGG_COUNT {
                arow.values[0] = sql_ast::Value { kind: sql_ast::VAL_INT, int_val: matched.len, bool_val: false, text: [0; 128], text_len: 0 };
            } else if st.agg_kind == sql_ast::AGG_SUM {
                var sum: i64 = 0;
                for i in matched.len { sum = sum + matched[i].values[agg_idx].int_val; }
                arow.values[0] = sql_ast::Value { kind: sql_ast::VAL_INT, int_val: sum, bool_val: false, text: [0; 128], text_len: 0 };
            } else if st.agg_kind == sql_ast::AGG_AVG {
                var sum: i64 = 0;
                for i in matched.len { sum = sum + matched[i].values[agg_idx].int_val; }
                let avg = if matched.len > 0 { sum / matched.len } else { 0 };
                arow.values[0] = sql_ast::Value { kind: sql_ast::VAL_INT, int_val: avg, bool_val: false, text: [0; 128], text_len: 0 };
            } else if matched.len > 0 {
                var best = matched[0].values[agg_idx];
                for i in 1..matched.len {
                    let cmp = compare_values(matched[i].values[agg_idx], best);
                    if (st.agg_kind == sql_ast::AGG_MIN && cmp < 0) || (st.agg_kind == sql_ast::AGG_MAX && cmp > 0) {
                        best = matched[i].values[agg_idx];
                    }
                }
                arow.values[0] = best;
            }
            res.rows.push(arow);
            res.affected = 1;
            return res;
        }
        if st.has_order_by && matched.len > 1 {
            for i in 1..matched.len {
                var j = i;
                while j > 0 {
                    let cmp = compare_values(matched[j - 1].values[order_idx], matched[j].values[order_idx]);
                    let need_swap = if st.order_desc { cmp < 0 } else { cmp > 0 };
                    if !need_swap { break; }
                    let tmp = matched[j - 1];
                    matched[j - 1] = matched[j];
                    matched[j] = tmp;
                    j = j - 1;
                }
            }
        }
        var take = matched.len;
        if st.has_limit && st.limit_val < take { take = st.limit_val; }
        for i in take {
            var prow = empty_row(matched[i].row_id);
            for p in res.col_count {
                prow.values[p] = matched[i].values[proj_idx[p]];
            }
            prow.val_count = res.col_count;
            res.rows.push(prow);
        }
        res.affected = res.rows.len;
        return res;
    }
    if st.kind == sql_ast::STMT_DELETE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        if st.where_clause.has_where && catalog::find_column(db.cat.tables[ti], st.where_clause.col_name[0..st.where_clause.col_len]) < 0 {
            return err_msg("unknown column in WHERE clause");
        }
        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        let xmax = if db.tm.active { db.tm.current_tx_id } else { 1 };
        var deleted: i64 = 0;
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            var should_del = false;
            let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
            if tok {
                let row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && match_where(row, db.cat.tables[ti], st.where_clause) {
                    should_del = true;
                }
            }
            buffer::unpin_page(db.bp, f, false);
            if should_del {
                if mark_tuple_dead(db, pages[i], slots[i], xmax) {
                    tx::push_undo(db.tm, tx::UndoEntry {
                        kind: tx::UNDO_DELETE,
                        tbl_idx: ti,
                        row_id: keys[i],
                        new_page: 0,
                        new_slot: 0,
                        old_page: pages[i],
                        old_slot: slots[i],
                    });
                    var del_pl: u8[8] = [0; 8];
                    codec::put_u64le(del_pl[0..8], 0, keys[i] as! u64);
                    tx::log_op(db.tm, db.wm, wal::REC_DELETE, del_pl[0..8]);
                    deleted = deleted + 1;
                }
            }
        }
        var msg: u8[>..] = [];
        format(msg, "DELETE ", deleted);
        return ok_msg(msg, deleted);
    }
    if st.kind == sql_ast::STMT_UPDATE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        let set_idx = catalog::find_column(db.cat.tables[ti], st.set_col[0..st.set_col_len]);
        if set_idx < 0 { return err_msg("unknown column in SET clause"); }
        if st.set_val.kind != db.cat.tables[ti].columns[set_idx].col_type {
            return err_msg("type mismatch in SET clause");
        }
        if st.where_clause.has_where && catalog::find_column(db.cat.tables[ti], st.where_clause.col_name[0..st.where_clause.col_len]) < 0 {
            return err_msg("unknown column in WHERE clause");
        }
        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        let tid = if db.tm.active { db.tm.current_tx_id } else { 1 };
        var updated: i64 = 0;
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            var matched = false;
            var new_row = empty_row(keys[i]);
            let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
            if tok {
                let row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && match_where(row, db.cat.tables[ti], st.where_clause) {
                    matched = true;
                    new_row = row;
                }
            }
            buffer::unpin_page(db.bp, f, false);
            if matched {
                mark_tuple_dead(db, pages[i], slots[i], tid);
                new_row.values[set_idx] = st.set_val;
                let tup = encode_tuple(tid, keys[i], new_row.values[0..new_row.val_count], new_row.val_count);
                let npage, nslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
                if hok {
                    btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, keys[i], npage, nslot);
                    tx::push_undo(db.tm, tx::UndoEntry {
                        kind: tx::UNDO_UPDATE,
                        tbl_idx: ti,
                        row_id: keys[i],
                        new_page: npage,
                        new_slot: nslot,
                        old_page: pages[i],
                        old_slot: slots[i],
                    });
                    tx::log_op(db.tm, db.wm, wal::REC_UPDATE, tup[0..tup.len]);
                    updated = updated + 1;
                }
            }
        }
        catalog::save(db.cat, db.bp, db.dm);
        var msg: u8[>..] = [];
        format(msg, "UPDATE ", updated);
        return ok_msg(msg, updated);
    }
    return err_msg("unsupported statement");
}

fn execute_sql(db: Database&, sql: const u8[:]) -> QueryResult {
    let st, err, ok = sql_parser::parse(sql);
    if !ok { return err_msg(err); }
    return execute_stmt(db, st);
}
