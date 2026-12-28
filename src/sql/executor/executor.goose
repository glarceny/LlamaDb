// LlamaDB SQL Execution Engine (flat structs + MVCC-ready tuple layout)
// Features:
//   - NULL values (per-column type tag stored on disk)
//   - PRIMARY KEY, UNIQUE, NOT NULL constraints on INSERT & UPDATE
//   - Explicit column-list INSERT INTO t (c1, c2) VALUES (...)
//   - Compound WHERE with AND / OR, IS NULL / IS NOT NULL, LIKE (% / _)
//   - INNER JOIN ... ON a.col = b.col (with table.col resolution)
//   - Aggregates (COUNT(*), COUNT(col), SUM, AVG, MIN, MAX) with optional GROUP BY
//   - Multi-column UPDATE SET a = 1, b = 'x'
//   - Physical VACUUM compaction (rewrites live tuples into fresh heap pages)
//   - Atomic ROLLBACK undo log (INSERT / UPDATE / DELETE)
//   - EXPLAIN query plan
namespace sql_exec;

let TUP_HDR_SIZE: i64 = 25;

struct Database {
    dm: disk::DiskManager,
    bp: buffer::BufferPool,
    wm: wal::WalManager,
    tm: tx::TxManager,
    cat: catalog::Catalog,
    read_snapshot_tx: u64,
    is_open: bool,
}

struct Row {
    row_id: i64,
    values: sql_ast::Value[16],
    val_count: i64,
}

struct JoinSchema {
    col_names: sql_ast::NameBuf[16],
    qual_names: sql_ast::NameBuf[16],
    col_types: u8[16],
    col_count: i64,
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

fn is_uncommitted_tx(wm: const wal::WalManager&, tid: u64) -> bool {
    if tid == 0 { return false; }
    for i in wm.uncommitted_count {
        if wm.uncommitted_tx_ids[i] == tid { return true; }
    }
    return false;
}

// ARIES-style startup recovery: scrubs any dirty evicted tuples written by
// crashed uncommitted transactions (marks uncommitted INSERTs dead and revives
// uncommitted DELETE/UPDATE targets), then records REC_ABORT in the WAL.
fn recover_uncommitted_txs(db: Database&) {
    if db.wm.uncommitted_count == 0 { return; }
    var scrubbed = false;
    for ti in db.cat.table_count {
        if db.cat.tables[ti].dropped { continue; }
        var pid = db.cat.tables[ti].heap_first_page;
        var visited: i64 = 0;
        while pid != 0 && visited < 4096 {
            visited = visited + 1;
            let f, ok = buffer::fetch_page(db.bp, db.dm, pid);
            if !ok { break; }
            var dirty = false;
            let nslots = page::slot_count(buffer::frame_slice(db.bp, f));
            for s in nslots {
                let slot_off = page::HEADER_SIZE + s * page::SLOT_SIZE;
                let off = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off);
                let len = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off + 2);
                if len < TUP_HDR_SIZE || off + len > page::PAGE_SIZE { continue; }
                let alive = buffer::frame_slice(db.bp, f)[off];
                let xmin = codec::get_u64le(buffer::frame_slice(db.bp, f), off + 1);
                let xmax = codec::get_u64le(buffer::frame_slice(db.bp, f), off + 9);
                if alive == 1 && is_uncommitted_tx(db.wm, xmin) {
                    var ps = buffer::frame_slice(db.bp, f);
                    ps[off] = 0;
                    codec::put_u64le(ps, off + 9, xmin);
                    dirty = true;
                    scrubbed = true;
                } else if alive == 0 && is_uncommitted_tx(db.wm, xmax) {
                    var ps = buffer::frame_slice(db.bp, f);
                    ps[off] = 1;
                    codec::put_u64le(ps, off + 9, 0);
                    dirty = true;
                    scrubbed = true;
                }
            }
            buffer::unpin_page(db.bp, f, dirty);
            break; // heap pages currently linked via B+Tree; single-page scan safe
        }
        // Also scan all pages referenced by the table's B+Tree leaf chain.
        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            let slot_off = page::HEADER_SIZE + (slots[i] as i64) * page::SLOT_SIZE;
            let off = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off);
            let len = codec::get_u16le(buffer::frame_slice(db.bp, f), slot_off + 2);
            var dirty = false;
            if len >= TUP_HDR_SIZE && off + len <= page::PAGE_SIZE {
                let alive = buffer::frame_slice(db.bp, f)[off];
                let xmin = codec::get_u64le(buffer::frame_slice(db.bp, f), off + 1);
                let xmax = codec::get_u64le(buffer::frame_slice(db.bp, f), off + 9);
                if alive == 1 && is_uncommitted_tx(db.wm, xmin) {
                    var ps = buffer::frame_slice(db.bp, f);
                    ps[off] = 0;
                    codec::put_u64le(ps, off + 9, xmin);
                    dirty = true;
                    scrubbed = true;
                } else if alive == 0 && is_uncommitted_tx(db.wm, xmax) {
                    var ps = buffer::frame_slice(db.bp, f);
                    ps[off] = 1;
                    codec::put_u64le(ps, off + 9, 0);
                    dirty = true;
                    scrubbed = true;
                }
            }
            buffer::unpin_page(db.bp, f, dirty);
        }
    }
    var empty_p: u8[0] = [];
    for i in db.wm.uncommitted_count {
        wal::append(db.wm, db.wm.uncommitted_tx_ids[i], 0, wal::REC_ABORT, empty_p[0..0]);
    }
    if scrubbed {
        buffer::flush_all(db.bp, db.dm);
    }
    wal::sync(db.wm);
}

fn open_db(path: const u8[:]) -> Database, bool {
    var wal_path: u8[>..] = [];
    for i in path.len { wal_path.push(path[i]); }
    wal_path.append(".wal");

    let dm, dok = disk::open(path);
    var bp = buffer::create();
    var empty_wm = wal::empty_wal();
    if !dok {
        return Database { dm: dm, bp: bp, wm: empty_wm, tm: tx::create(), cat: catalog::create(), read_snapshot_tx: 0, is_open: false }, false;
    }
    let wm, wok = wal::open(wal_path);
    if !wok {
        var dm_tmp = dm;
        disk::close(dm_tmp);
        return Database { dm: dm_tmp, bp: bp, wm: wm, tm: tx::create(), cat: catalog::create(), read_snapshot_tx: 0, is_open: false }, false;
    }
    var dm_mut = dm;
    let cat, cok = catalog::load(bp, dm_mut);
    if !cok {
        var wm_tmp = wm;
        wal::close(wm_tmp);
        disk::close(dm_mut);
        return Database { dm: dm_mut, bp: bp, wm: wm_tmp, tm: tx::create(), cat: cat, read_snapshot_tx: 0, is_open: false }, false;
    }
    var tm = tx::create();
    if wm.max_tx_id >= tm.next_tx_id {
        tm.next_tx_id = wm.max_tx_id + 1;
    }
    var db = Database { dm: dm_mut, bp: bp, wm: wm, tm: tm, cat: cat, read_snapshot_tx: 0, is_open: true };
    recover_uncommitted_txs(db);
    return db, true;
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
        out.push(v.kind); // explicit tag (supports VAL_NULL cleanly)
        if v.kind == sql_ast::VAL_NULL {
            // 0 payload bytes
        } else if v.kind == sql_ast::VAL_INT {
            codec::put_u64le(tmp8[0..8], 0, v.int_val as! u64);
            for k in 8 { out.push(tmp8[k]); }
        } else if v.kind == sql_ast::VAL_FLOAT {
            codec::put_u64le(tmp8[0..8], 0, pal_io::f64_to_u64(v.float_val));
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

// MVCC snapshot visibility decoder:
//   snap_tx == 0: writer/owner view (sees own uncommitted inserts & hides own deletes).
//   snap_tx  > 0: concurrent reader snapshot (hides uncommitted inserts where xmin == snap_tx,
//                 keeps visible uncommitted deletes/updates where xmax == snap_tx).
fn decode_tuple_snap(raw: const u8[:], tbl: catalog::TableDef&, snap_tx: u64) -> Row, bool {
    var row = empty_row(0);
    if raw.len < TUP_HDR_SIZE { return row, false; }
    let alive = raw[0];
    if snap_tx == 0 {
        if alive != 1 { return row, false; }
    } else {
        let xmin = codec::get_u64le(raw, 1);
        let xmax = codec::get_u64le(raw, 9);
        if alive == 1 {
            if xmin == snap_tx { return row, false; }
        } else {
            if !(xmax == snap_tx && xmin != snap_tx) { return row, false; }
        }
    }
    row.row_id = codec::get_u64le(raw, 17) as! i64;
    var pos: i64 = TUP_HDR_SIZE;
    for c in tbl.col_count {
        if pos >= raw.len {
            // Row written before ALTER TABLE ADD COLUMN -> default new column to NULL.
            row.values[c] = sql_ast::null_value();
            row.val_count = c + 1;
            continue;
        }
        let tag = raw[pos];
        pos = pos + 1;
        if tag == sql_ast::VAL_NULL {
            row.values[c] = sql_ast::null_value();
        } else if tag == sql_ast::VAL_INT {
            if pos + 8 > raw.len { return row, false; }
            let iv = codec::get_u64le(raw, pos) as! i64;
            pos = pos + 8;
            row.values[c] = sql_ast::int_value(iv);
        } else if tag == sql_ast::VAL_FLOAT {
            if pos + 8 > raw.len { return row, false; }
            let fv = pal_io::u64_to_f64(codec::get_u64le(raw, pos));
            pos = pos + 8;
            row.values[c] = sql_ast::float_value(fv);
        } else if tag == sql_ast::VAL_BOOL {
            if pos + 1 > raw.len { return row, false; }
            let bv = raw[pos] != 0;
            pos = pos + 1;
            row.values[c] = sql_ast::bool_value(bv);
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

fn decode_tuple(raw: const u8[:], tbl: catalog::TableDef&) -> Row, bool {
    return decode_tuple_snap(raw, tbl, 0);
}

fn compare_values(a: const sql_ast::Value, b: const sql_ast::Value) -> i32 {
    if a.kind == sql_ast::VAL_NULL && b.kind == sql_ast::VAL_NULL { return 0; }
    if a.kind == sql_ast::VAL_NULL { return -1; }
    if b.kind == sql_ast::VAL_NULL { return 1; }
    if a.kind == sql_ast::VAL_INT && b.kind == sql_ast::VAL_INT {
        if a.int_val < b.int_val { return -1; }
        if a.int_val > b.int_val { return 1; }
        return 0;
    }
    if (a.kind == sql_ast::VAL_FLOAT || a.kind == sql_ast::VAL_INT) && (b.kind == sql_ast::VAL_FLOAT || b.kind == sql_ast::VAL_INT) {
        let af = if a.kind == sql_ast::VAL_FLOAT { a.float_val } else { a.int_val as f64 };
        let bf = if b.kind == sql_ast::VAL_FLOAT { b.float_val } else { b.int_val as f64 };
        if af < bf { return -1; }
        if af > bf { return 1; }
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

// SQL LIKE pattern match (% = any sequence, _ = single byte, case-insensitive ASCII).
fn like_match(text: const u8[:], pat: const u8[:]) -> bool {
    var ti: i64 = 0;
    var pi: i64 = 0;
    var star_p: i64 = -1;
    var star_t: i64 = 0;
    while ti < text.len {
        if pi < pat.len && (pat[pi] == '_' || catalog::lower_ascii(pat[pi]) == catalog::lower_ascii(text[ti])) {
            ti = ti + 1;
            pi = pi + 1;
        } else if pi < pat.len && pat[pi] == '%' {
            star_p = pi;
            star_t = ti;
            pi = pi + 1;
        } else if star_p >= 0 {
            pi = star_p + 1;
            star_t = star_t + 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while pi < pat.len && pat[pi] == '%' { pi = pi + 1; }
    return pi == pat.len;
}

fn find_dot(s: const u8[:]) -> i64 {
    for i in s.len {
        if s[i] == '.' { return i; }
    }
    return -1;
}

fn strip_qualifier(s: const u8[:]) -> const u8[:] {
    let d = find_dot(s);
    if d >= 0 && d + 1 < s.len { return s[d + 1..s.len]; }
    return s;
}

fn resolve_col(sch: JoinSchema&, ref_name: const u8[:]) -> i64 {
    // 1. Exact qualified match (table.col)
    for i in sch.col_count {
        if catalog::str_eq_ci(sch.qual_names[i].data[0..sch.qual_names[i].len], ref_name) {
            return i;
        }
    }
    // 2. Unqualified column name match
    let bare = strip_qualifier(ref_name);
    for i in sch.col_count {
        if catalog::str_eq_ci(sch.col_names[i].data[0..sch.col_names[i].len], bare) {
            return i;
        }
    }
    return -1;
}

fn make_qual_name(tname: const u8[:], cname: const u8[:]) -> sql_ast::NameBuf {
    var nb = sql_ast::empty_name();
    var pos: i64 = 0;
    for i in tname.len {
        if pos < 64 { nb.data[pos] = tname[i]; pos = pos + 1; }
    }
    if pos < 64 { nb.data[pos] = '.'; pos = pos + 1; }
    for i in cname.len {
        if pos < 64 { nb.data[pos] = cname[i]; pos = pos + 1; }
    }
    nb.len = pos;
    return nb;
}

fn build_single_schema(tbl: catalog::TableDef&) -> JoinSchema {
    var sch = JoinSchema {
        col_names: [sql_ast::empty_name(); 16],
        qual_names: [sql_ast::empty_name(); 16],
        col_types: [catalog::COL_TEXT; 16],
        col_count: tbl.col_count,
    };
    let tn = tbl.name[0..tbl.name_len];
    for i in tbl.col_count {
        let cn = tbl.columns[i].name[0..tbl.columns[i].name_len];
        sch.col_names[i].len = catalog::copy_name(sch.col_names[i].data[0..64], cn);
        sch.qual_names[i] = make_qual_name(tn, cn);
        sch.col_types[i] = tbl.columns[i].col_type;
    }
    return sch;
}

fn build_join_schema(left: catalog::TableDef&, right: catalog::TableDef&) -> JoinSchema {
    var sch = JoinSchema {
        col_names: [sql_ast::empty_name(); 16],
        qual_names: [sql_ast::empty_name(); 16],
        col_types: [catalog::COL_TEXT; 16],
        col_count: 0,
    };
    let ltn = left.name[0..left.name_len];
    for i in left.col_count {
        if sch.col_count >= 16 { break; }
        let idx = sch.col_count;
        let cn = left.columns[i].name[0..left.columns[i].name_len];
        sch.col_names[idx].len = catalog::copy_name(sch.col_names[idx].data[0..64], cn);
        sch.qual_names[idx] = make_qual_name(ltn, cn);
        sch.col_types[idx] = left.columns[i].col_type;
        sch.col_count = idx + 1;
    }
    let rtn = right.name[0..right.name_len];
    for i in right.col_count {
        if sch.col_count >= 16 { break; }
        let idx = sch.col_count;
        let cn = right.columns[i].name[0..right.columns[i].name_len];
        sch.col_names[idx].len = catalog::copy_name(sch.col_names[idx].data[0..64], cn);
        sch.qual_names[idx] = make_qual_name(rtn, cn);
        sch.col_types[idx] = right.columns[i].col_type;
        sch.col_count = idx + 1;
    }
    return sch;
}

fn match_pred(row: const Row, sch: JoinSchema&, pred: sql_ast::Predicate&) -> bool {
    let ci = resolve_col(sch, pred.col_name[0..pred.col_len]);
    if ci < 0 || ci >= row.val_count { return false; }
    let lv = row.values[ci];
    if pred.op == sql_ast::OP_IS_NULL { return lv.kind == sql_ast::VAL_NULL; }
    if pred.op == sql_ast::OP_IS_NOT_NULL { return lv.kind != sql_ast::VAL_NULL; }
    if lv.kind == sql_ast::VAL_NULL || pred.val.kind == sql_ast::VAL_NULL { return false; }
    if pred.op == sql_ast::OP_LIKE {
        if lv.kind != sql_ast::VAL_TEXT || pred.val.kind != sql_ast::VAL_TEXT { return false; }
        return like_match(lv.text[0..lv.text_len], pred.val.text[0..pred.val.text_len]);
    }
    if pred.op == sql_ast::OP_BETWEEN {
        if pred.val_hi.kind == sql_ast::VAL_NULL { return false; }
        return compare_values(lv, pred.val) >= 0 && compare_values(lv, pred.val_hi) <= 0;
    }
    if pred.op == sql_ast::OP_IN || pred.op == sql_ast::OP_NOT_IN {
        var found = false;
        for i in pred.list_count {
            let item = pred.list_vals[i];
            if item.kind != sql_ast::VAL_NULL && compare_values(lv, item) == 0 {
                found = true;
                break;
            }
        }
        return if pred.op == sql_ast::OP_IN { found } else { !found };
    }
    let cmp = compare_values(lv, pred.val);
    if pred.op == sql_ast::OP_EQ { return cmp == 0; }
    if pred.op == sql_ast::OP_NEQ { return cmp != 0; }
    if pred.op == sql_ast::OP_LT { return cmp < 0; }
    if pred.op == sql_ast::OP_LTE { return cmp <= 0; }
    if pred.op == sql_ast::OP_GT { return cmp > 0; }
    if pred.op == sql_ast::OP_GTE { return cmp >= 0; }
    return false;
}

fn match_where_schema(row: const Row, sch: JoinSchema&, wc: sql_ast::WhereClause&) -> bool {
    if !wc.has_where || wc.pred_count == 0 { return true; }
    var acc = match_pred(row, sch, wc.preds[0]);
    for i in 1..wc.pred_count {
        let cur_b = match_pred(row, sch, wc.preds[i]);
        if wc.logic[i] == sql_ast::LOGIC_OR {
            acc = acc || cur_b;
        } else {
            acc = acc && cur_b;
        }
    }
    return acc;
}

fn insert_row_heap(db: Database&, tbl_idx: i64, tuple: const u8[:]) -> u64, u64, bool {
    let last_pid = db.cat.tables[tbl_idx].heap_last_page;
    if last_pid != 0 {
        let f, ok = buffer::fetch_page(db.bp, db.dm, last_pid);
        if ok {
            let slot, iok = page::insert_tuple_raw(buffer::frame_slice(db.bp, f), tuple);
            if iok {
                buffer::unpin_page(db.bp, f, true);
                return last_pid, slot as u64, true;
            }
            buffer::unpin_page(db.bp, f, false);
        }
    }
    let nf, new_pid, nok = buffer::new_page(db.bp, db.dm, page::TYPE_HEAP);
    if !nok { return 0, 0, false; }
    let slot, iok = page::insert_tuple_raw(buffer::frame_slice(db.bp, nf), tuple);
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
    buffer::unpin_page(db.bp, f, true);
    return true;
}

fn mark_tuple_dead(db: Database&, rpage: u64, rslot: u64, xmax: u64) -> bool {
    return set_tuple_alive(db, rpage, rslot, 0, xmax);
}

fn apply_undo_to(db: Database&, stop_at: i64) -> i64 {
    var undone: i64 = 0;
    var i = db.tm.undo_count - 1;
    while i >= stop_at {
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
    db.tm.undo_count = stop_at;
    return undone;
}

fn apply_undo_stack(db: Database&) -> i64 {
    return apply_undo_to(db, 0);
}

// Validates NOT NULL, PRIMARY KEY, and UNIQUE constraints against live rows.
// Uses O(1) monotonic high-water mark when the ONLY unique column is an INT PK
// and the incoming value is strictly greater than all previously inserted PKs.
fn check_constraints(db: Database&, ti: i64, row_vals: const sql_ast::Value[:], skip_row_id: i64) -> u8[>..], bool {
    var em: u8[>..] = [];
    for c in db.cat.tables[ti].col_count {
        let fl = db.cat.tables[ti].columns[c].flags;
        if (fl & catalog::FLAG_NOT_NULL) != 0 && row_vals[c].kind == sql_ast::VAL_NULL {
            em.append("NOT NULL constraint violation");
            return em, false;
        }
    }
    var unique_count: i64 = 0;
    var sole_pk_col: i64 = -1;
    for c in db.cat.tables[ti].col_count {
        let fl = db.cat.tables[ti].columns[c].flags;
        if (fl & (catalog::FLAG_UNIQUE | catalog::FLAG_PRIMARY_KEY)) != 0 {
            unique_count = unique_count + 1;
            if (fl & catalog::FLAG_PRIMARY_KEY) != 0 && db.cat.tables[ti].columns[c].col_type == catalog::COL_INT {
                sole_pk_col = c;
            }
        }
    }
    if unique_count == 0 { return em, true; }
    // O(1) fast path: ONLY active when has_max_pk is guaranteed accurate (fresh table
    // or all inserts tracked in this session) AND incoming value > max_int_pk.
    if skip_row_id < 0 && unique_count == 1 && sole_pk_col >= 0
        && db.cat.tables[ti].has_max_pk
        && row_vals[sole_pk_col].kind == sql_ast::VAL_INT {
        if row_vals[sole_pk_col].int_val > db.cat.tables[ti].max_int_pk {
            return em, true;
        }
    }

    var keys: i64[>..] = [];
    var pages: u64[>..] = [];
    var slots: u64[>..] = [];
    btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
    for i in keys.len {
        if skip_row_id >= 0 && keys[i] == skip_row_id { continue; }
        let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
        if !ok { continue; }
        let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
        var dup = false;
        var dup_pk = false;
        if tok {
            let existing, dok = decode_tuple(raw, db.cat.tables[ti]);
            if dok {
                for c in db.cat.tables[ti].col_count {
                    let fl = db.cat.tables[ti].columns[c].flags;
                    if (fl & (catalog::FLAG_UNIQUE | catalog::FLAG_PRIMARY_KEY)) != 0 {
                        if row_vals[c].kind != sql_ast::VAL_NULL && existing.values[c].kind != sql_ast::VAL_NULL {
                            if compare_values(row_vals[c], existing.values[c]) == 0 {
                                dup = true;
                                dup_pk = (fl & catalog::FLAG_PRIMARY_KEY) != 0;
                                break;
                            }
                        }
                    }
                }
            }
        }
        buffer::unpin_page(db.bp, f, false);
        if dup {
            if dup_pk { em.append("PRIMARY KEY constraint violation"); }
            else { em.append("UNIQUE constraint violation"); }
            return em, false;
        }
    }
    return em, true;
}

fn load_table_rows(db: Database&, ti: i64) -> Row[>..] {
    var out: Row[>..] = [];
    var keys: i64[>..] = [];
    var pages: u64[>..] = [];
    var slots: u64[>..] = [];
    btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
    for i in keys.len {
        let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
        if !ok { continue; }
        let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
        if tok {
            let row, dok = decode_tuple_snap(raw, db.cat.tables[ti], db.read_snapshot_tx);
            if dok { out.push(row); }
        }
        buffer::unpin_page(db.bp, f, false);
    }
    return out;
}

fn compute_agg_value(rows: const Row[:], agg_kind: u8, agg_idx: i64) -> sql_ast::Value {
    if agg_kind == sql_ast::AGG_COUNT_STAR {
        return sql_ast::int_value(rows.len);
    }
    if agg_kind == sql_ast::AGG_COUNT {
        var cnt: i64 = 0;
        for i in rows.len {
            if rows[i].values[agg_idx].kind != sql_ast::VAL_NULL { cnt = cnt + 1; }
        }
        return sql_ast::int_value(cnt);
    }
    if agg_kind == sql_ast::AGG_SUM {
        var is_f = false;
        var sum: i64 = 0;
        var fsum: f64 = 0.0;
        var seen = false;
        for i in rows.len {
            let v = rows[i].values[agg_idx];
            if v.kind == sql_ast::VAL_FLOAT {
                is_f = true;
                fsum = fsum + v.float_val;
                seen = true;
            } else if v.kind != sql_ast::VAL_NULL {
                sum = sum + v.int_val;
                fsum = fsum + v.int_val;
                seen = true;
            }
        }
        if !seen { return sql_ast::null_value(); }
        if is_f { return sql_ast::float_value(fsum); }
        return sql_ast::int_value(sum);
    }
    if agg_kind == sql_ast::AGG_AVG {
        var is_f = false;
        var sum: i64 = 0;
        var fsum: f64 = 0.0;
        var cnt: i64 = 0;
        for i in rows.len {
            let v = rows[i].values[agg_idx];
            if v.kind == sql_ast::VAL_FLOAT {
                is_f = true;
                fsum = fsum + v.float_val;
                cnt = cnt + 1;
            } else if v.kind != sql_ast::VAL_NULL {
                sum = sum + v.int_val;
                fsum = fsum + v.int_val;
                cnt = cnt + 1;
            }
        }
        if cnt == 0 { return sql_ast::null_value(); }
        if is_f { return sql_ast::float_value(fsum / cnt); }
        return sql_ast::int_value(sum / cnt);
    }
    // MIN / MAX
    var has_best = false;
    var best = sql_ast::null_value();
    for i in rows.len {
        let v = rows[i].values[agg_idx];
        if v.kind == sql_ast::VAL_NULL { continue; }
        if !has_best {
            best = v;
            has_best = true;
        } else {
            let cmp = compare_values(v, best);
            if (agg_kind == sql_ast::AGG_MIN && cmp < 0) || (agg_kind == sql_ast::AGG_MAX && cmp > 0) {
                best = v;
            }
        }
    }
    return best;
}

fn agg_col_label(ak: u8) -> const u8[:] {
    if ak == sql_ast::AGG_COUNT_STAR || ak == sql_ast::AGG_COUNT { return "count"; }
    if ak == sql_ast::AGG_SUM { return "sum"; }
    if ak == sql_ast::AGG_AVG { return "avg"; }
    if ak == sql_ast::AGG_MIN { return "min"; }
    return "max";
}

// Deterministic 64-bit FNV-1a hash folded into positive i64 for TEXT secondary B+Tree keys.
// Always verified against exact string bytes on lookup/uniqueness (100% collision-safe).
fn sec_text_hash(s: const u8[:]) -> i64 {
    var h: u64 = 14695981039346656037;
    for i in s.len {
        h = h ^ s[i];
        h = h * 1099511628211;
    }
    return (h & 0x7FFFFFFFFFFFFFFF) as! i64;
}

fn sec_key_from_val(v: const sql_ast::Value) -> i64, bool {
    if v.kind == sql_ast::VAL_INT { return v.int_val, true; }
    if v.kind == sql_ast::VAL_TEXT { return sec_text_hash(v.text[0..v.text_len]), true; }
    return 0, false;
}

fn sec_vals_match(a: const sql_ast::Value, b: const sql_ast::Value) -> bool {
    if a.kind != b.kind { return false; }
    if a.kind == sql_ast::VAL_INT { return a.int_val == b.int_val; }
    if a.kind == sql_ast::VAL_TEXT { return catalog::str_eq(a.text[0..a.text_len], b.text[0..b.text_len]); }
    return false;
}

fn find_unique_sec_idx(tbl: catalog::TableDef&, col: i64) -> i64 {
    for k in tbl.sec_idx_count {
        if tbl.sec_idxs[k].unique && tbl.sec_idxs[k].root_page != 0 && tbl.sec_idxs[k].col == col {
            return k;
        }
    }
    return -1;
}

fn sec_check_unique(db: Database&, ti: i64, vals: const sql_ast::Value[:], cc: i64, skip_row_id: i64) -> bool {
    for k in db.cat.tables[ti].sec_idx_count {
        let sidx = db.cat.tables[ti].sec_idxs[k];
        if !sidx.unique || sidx.root_page == 0 || sidx.col < 0 || sidx.col >= cc { continue; }
        let sk, sk_ok = sec_key_from_val(vals[sidx.col]);
        if !sk_ok { continue; }
        let srp, srs, sfound = btree::search(db.bp, db.dm, sidx.root_page, sk);
        if !sfound { continue; }
        let sf, sfok = buffer::fetch_page(db.bp, db.dm, srp);
        var dup = false;
        if sfok {
            let sraw, srok = page::get_tuple(buffer::frame_slice(db.bp, sf), srs as i64);
            if srok {
                let srow, sdok = decode_tuple(sraw, db.cat.tables[ti]);
                if sdok && (skip_row_id < 0 || srow.row_id != skip_row_id) && sidx.col < srow.val_count && sec_vals_match(srow.values[sidx.col], vals[sidx.col]) {
                    dup = true;
                }
            }
            buffer::unpin_page(db.bp, sf, false);
        }
        if dup { return false; }
    }
    return true;
}

fn sec_insert_all(db: Database&, ti: i64, vals: const sql_ast::Value[:], cc: i64, rpage: u64, rslot: u64) {
    for k in db.cat.tables[ti].sec_idx_count {
        let sidx = db.cat.tables[ti].sec_idxs[k];
        if sidx.root_page != 0 && sidx.col >= 0 && sidx.col < cc {
            let sk, sok = sec_key_from_val(vals[sidx.col]);
            if sok {
                btree::insert(db.bp, db.dm, db.cat.tables[ti].sec_idxs[k].root_page, sk, rpage, rslot);
            }
        }
    }
}

// --- FOREIGN KEY integrity helpers ---

fn table_has_incoming_fk(db: Database&, parent_ti: i64) -> bool {
    for i in db.cat.table_count {
        if db.cat.tables[i].dropped { continue; }
        for k in db.cat.tables[i].fk_count {
            if db.cat.tables[i].fks[k].ref_tbl_idx == parent_ti {
                return true;
            }
        }
    }
    return false;
}

fn fk_value_exists(db: Database&, ref_ti: i64, ref_ci: i64, v: const sql_ast::Value) -> bool {
    if ref_ti < 0 || ref_ti >= db.cat.table_count || db.cat.tables[ref_ti].dropped {
        return false;
    }
    // O(log N) lookup when referencing an INT PRIMARY KEY or unique secondary index.
    let ref_col = db.cat.tables[ref_ti].columns[ref_ci];
    let is_int_pk = (ref_col.flags & catalog::FLAG_PRIMARY_KEY) != 0 && ref_col.col_type == catalog::COL_INT && v.kind == sql_ast::VAL_INT;
    if is_int_pk {
        let rp, rs, found = btree::search(db.bp, db.dm, db.cat.tables[ref_ti].index_root_page, v.int_val);
        if found {
            let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
            var hit = false;
            if fok {
                let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
                if rok {
                    let row, dok = decode_tuple(raw, db.cat.tables[ref_ti]);
                    if dok && ref_ci < row.val_count && compare_values(row.values[ref_ci], v) == 0 {
                        hit = true;
                    }
                }
                buffer::unpin_page(db.bp, f, false);
            }
            if hit { return true; }
        }
    }
    let u_si = find_unique_sec_idx(db.cat.tables[ref_ti], ref_ci);
    if u_si >= 0 {
        let sk, sok = sec_key_from_val(v);
        if sok {
            let rp, rs, found = btree::search(db.bp, db.dm, db.cat.tables[ref_ti].sec_idxs[u_si].root_page, sk);
            if found {
                let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
                var hit = false;
                if fok {
                    let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
                    if rok {
                        let row, dok = decode_tuple(raw, db.cat.tables[ref_ti]);
                        if dok && ref_ci < row.val_count && compare_values(row.values[ref_ci], v) == 0 {
                            hit = true;
                        }
                    }
                    buffer::unpin_page(db.bp, f, false);
                }
                if hit { return true; }
            }
        }
    }
    // Fallback full live scan (handles row_id != pk_val and non-indexed UNIQUE columns).
    let rows = load_table_rows(db, ref_ti);
    for i in rows.len {
        if ref_ci < rows[i].val_count && rows[i].values[ref_ci].kind != sql_ast::VAL_NULL {
            if compare_values(rows[i].values[ref_ci], v) == 0 {
                return true;
            }
        }
    }
    return false;
}

fn fk_check_row(db: Database&, ti: i64, vals: const sql_ast::Value[:], cc: i64) -> const u8[:], bool {
    for k in db.cat.tables[ti].fk_count {
        let fk = db.cat.tables[ti].fks[k];
        if fk.col_idx < 0 || fk.col_idx >= cc { continue; }
        let v = vals[fk.col_idx];
        if v.kind == sql_ast::VAL_NULL { continue; } // SQL standard: NULL satisfies FK
        if !fk_value_exists(db, fk.ref_tbl_idx, fk.ref_col_idx, v) {
            return "FOREIGN KEY constraint violation", false;
        }
    }
    return "", true;
}

fn fk_has_referencing_child(db: Database&, parent_ti: i64, parent_ci: i64, v: const sql_ast::Value) -> bool {
    if v.kind == sql_ast::VAL_NULL { return false; }
    for ct in db.cat.table_count {
        if db.cat.tables[ct].dropped { continue; }
        for k in db.cat.tables[ct].fk_count {
            let fk = db.cat.tables[ct].fks[k];
            if fk.ref_tbl_idx == parent_ti && fk.ref_col_idx == parent_ci {
                let crows = load_table_rows(db, ct);
                for ri in crows.len {
                    if fk.col_idx < crows[ri].val_count && crows[ri].values[fk.col_idx].kind != sql_ast::VAL_NULL {
                        if compare_values(crows[ri].values[fk.col_idx], v) == 0 {
                            return true;
                        }
                    }
                }
            }
        }
    }
    return false;
}

struct CascadeTarget {
    tbl_idx: i64,
    row_id: i64,
    pg: u64,
    slot: u64,
}

// Iterative two-phase FK RESTRICT check & CASCADE target collector (atomic, no partial deletes).
fn fk_collect_cascade_deletes(
    db: Database&,
    root_ti: i64,
    root_row_id: i64,
    root_row: const Row,
    out_targets: CascadeTarget[>..]&,
) -> const u8[:], bool {
    var q_ti: i64[>..] = [root_ti];
    var q_rid: i64[>..] = [root_row_id];
    var q_rows: Row[>..] = [root_row];
    var head: i64 = 0;
    while head < q_ti.len {
        if head > 4096 {
            return "FOREIGN KEY cascade depth/size limit exceeded", false;
        }
        let pti = q_ti[head];
        let prow = q_rows[head];
        head = head + 1;
        for cti in db.cat.table_count {
            if db.cat.tables[cti].dropped { continue; }
            for k in db.cat.tables[cti].fk_count {
                let fk = db.cat.tables[cti].fks[k];
                if fk.ref_tbl_idx != pti || fk.ref_col_idx < 0 || fk.ref_col_idx >= prow.val_count {
                    continue;
                }
                let pval = prow.values[fk.ref_col_idx];
                if pval.kind == sql_ast::VAL_NULL { continue; }
                var ckeys: i64[>..] = [];
                var cpages: u64[>..] = [];
                var cslots: u64[>..] = [];
                btree::scan_range(db.bp, db.dm, db.cat.tables[cti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, ckeys, cpages, cslots);
                for i in ckeys.len {
                    let cf, cok = buffer::fetch_page(db.bp, db.dm, cpages[i]);
                    if !cok { continue; }
                    var matched_c = false;
                    var crow = empty_row(ckeys[i]);
                    let craw, crok = page::get_tuple(buffer::frame_slice(db.bp, cf), cslots[i] as i64);
                    if crok {
                        var cdok = false;
                        crow, cdok = decode_tuple(craw, db.cat.tables[cti]);
                        if cdok && fk.col_idx < crow.val_count && crow.values[fk.col_idx].kind != sql_ast::VAL_NULL {
                            if compare_values(crow.values[fk.col_idx], pval) == 0 {
                                matched_c = true;
                            }
                        }
                    }
                    buffer::unpin_page(db.bp, cf, false);
                    if !matched_c { continue; }
                    if fk.on_delete == catalog::FK_ON_DELETE_RESTRICT {
                        return "FOREIGN KEY constraint violation (RESTRICT)", false;
                    }
                    // Avoid queueing the same target twice (handles cycles / multiple FKs to same parent).
                    var seen = false;
                    if cti == root_ti && ckeys[i] == root_row_id { seen = true; }
                    for si in out_targets.len {
                        if out_targets[si].tbl_idx == cti && out_targets[si].row_id == ckeys[i] {
                            seen = true;
                        }
                    }
                    if !seen {
                        out_targets.push(CascadeTarget { tbl_idx: cti, row_id: ckeys[i], pg: cpages[i], slot: cslots[i] });
                        q_ti.push(cti);
                        q_rid.push(ckeys[i]);
                        q_rows.push(crow);
                    }
                }
            }
        }
    }
    return "", true;
}

// Physical compaction: rewrites all live tuples of table `ti` into fresh heap pages
// and rebuilds its B+Tree index root.
fn vacuum_table(db: Database&, ti: i64) -> i64, i64, bool {
    var live_rows = load_table_rows(db, ti);
    let total_indexed = {
        var ks: i64[>..] = [];
        var ps: u64[>..] = [];
        var ss: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, ks, ps, ss)
    };
    let dead_count = total_indexed - live_rows.len;
    let new_root, rok = btree::create_tree(db.bp, db.dm);
    if !rok { return 0, 0, false; }

    for k in db.cat.tables[ti].sec_idx_count {
        if db.cat.tables[ti].sec_idxs[k].root_page != 0 && db.cat.tables[ti].sec_idxs[k].col >= 0 {
            let sr, srok = btree::create_tree(db.bp, db.dm);
            if srok { db.cat.tables[ti].sec_idxs[k].root_page = sr; }
        }
    }

    db.cat.tables[ti].heap_first_page = 0;
    db.cat.tables[ti].heap_last_page = 0;
    db.cat.tables[ti].index_root_page = new_root;

    for i in live_rows.len {
        let r = live_rows[i];
        let tup = encode_tuple(0, r.row_id, r.values[0..r.val_count], r.val_count);
        let np, ns, hok = insert_row_heap(db, ti, tup[0..tup.len]);
        if !hok { return 0, 0, false; }
        btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, r.row_id, np, ns);
        sec_insert_all(db, ti, r.values[0..r.val_count], r.val_count, np, ns);
    }
    catalog::save(db.cat, db.bp, db.dm);
    buffer::flush_all(db.bp, db.dm);
    return live_rows.len, dead_count, true;
}

fn push_stat_row(res: QueryResult&, rid: i64, k: const u8[:], v: const u8[:]) {
    var r = empty_row(rid);
    r.values[0].kind = sql_ast::VAL_TEXT;
    r.values[0].text_len = catalog::copy_name(r.values[0].text[0..sql_ast::MAX_TEXT], k);
    r.values[1].kind = sql_ast::VAL_TEXT;
    r.values[1].text_len = catalog::copy_name(r.values[1].text[0..sql_ast::MAX_TEXT], v);
    r.val_count = 2;
    res.rows.push(r);
}

fn push_stat_int(res: QueryResult&, rid: i64, k: const u8[:], iv: i64) {
    var tmp: u8[>..] = [];
    format(tmp, iv);
    push_stat_row(res, rid, k, tmp);
}

fn rows_equal(a: const Row, b: const Row, cols: i64) -> bool {
    for c in cols {
        if compare_values(a.values[c], b.values[c]) != 0 { return false; }
    }
    return true;
}

fn execute_stmt(db: Database&, st: sql_ast::Statement&) -> QueryResult {
    if st.kind == sql_ast::STMT_CHECKPOINT {
        let empty: u8[0] = [];
        let lsn, lok = wal::append(db.wm, 0, db.tm.last_lsn, wal::REC_CHECKPOINT, empty[0..0]);
        if !lok { return err_msg("CHECKPOINT WAL append failed"); }
        wal::sync(db.wm);
        db.dm.last_checkpoint_lsn = lsn;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        disk::flush_header(db.dm);
        disk::sync(db.dm);
        var msg: u8[>..] = [];
        format(msg, "CHECKPOINT (lsn=", lsn, ")");
        return ok_msg(msg, 0);
    }
    if st.kind == sql_ast::STMT_SHOW_STATS {
        var res = ok_msg("OK", 0);
        res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "metric");
        res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "value");
        res.col_types[0] = catalog::COL_TEXT;
        res.col_types[1] = catalog::COL_TEXT;
        res.col_count = 2;
        var active_tables: i64 = 0;
        for i in db.cat.table_count {
            if !db.cat.tables[i].dropped { active_tables = active_tables + 1; }
        }
        push_stat_row(res, 1, "version", "0.1.5.0");
        push_stat_int(res, 2, "page_size", page::PAGE_SIZE);
        push_stat_int(res, 3, "buffer_frames", buffer::MAX_FRAMES);
        push_stat_int(res, 4, "next_page_id", db.dm.next_page_id as! i64);
        push_stat_int(res, 5, "tables", active_tables);
        push_stat_int(res, 6, "wal_next_lsn", db.wm.next_lsn as! i64);
        push_stat_int(res, 7, "wal_records", db.wm.records_written as! i64);
        push_stat_int(res, 8, "wal_bytes", db.wm.write_offset);
        push_stat_int(res, 9, "wal_truncated_bytes", db.wm.truncated_bytes);
        push_stat_int(res, 10, "last_checkpoint_lsn", db.dm.last_checkpoint_lsn as! i64);
        push_stat_int(res, 11, "tx_committed", db.tm.committed_count as! i64);
        push_stat_int(res, 12, "tx_aborted", db.tm.aborted_count as! i64);
        res.affected = res.rows.len;
        return res;
    }
    if st.kind == sql_ast::STMT_ALTER_ADD_COL {
        if db.tm.active {
            return err_msg("ALTER TABLE cannot run inside a transaction block");
        }
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        if db.cat.tables[ti].col_count >= catalog::MAX_COLS {
            return err_msg("maximum column limit reached (16)");
        }
        let spec = st.col_specs[0];
        let cname = spec.name[0..spec.name_len];
        if catalog::find_column(db.cat.tables[ti], cname) >= 0 {
            return err_msg("column already exists");
        }
        let ci = db.cat.tables[ti].col_count;
        db.cat.tables[ti].columns[ci].name_len = catalog::copy_name(db.cat.tables[ti].columns[ci].name[0..catalog::MAX_NAME], cname);
        db.cat.tables[ti].columns[ci].col_type = spec.col_type;
        db.cat.tables[ti].columns[ci].flags = spec.flags;
        db.cat.tables[ti].col_count = ci + 1;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("ALTER TABLE", 0);
    }
    if st.kind == sql_ast::STMT_ALTER_RENAME {
        if db.tm.active {
            return err_msg("ALTER TABLE cannot run inside a transaction block");
        }
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        let nname = st.new_table_name[0..st.new_table_len];
        if catalog::find_table(db.cat, nname) >= 0 {
            return err_msg("target table name already exists");
        }
        db.cat.tables[ti].name_len = catalog::copy_name(db.cat.tables[ti].name[0..catalog::MAX_NAME], nname);
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("ALTER TABLE", 0);
    }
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
    if st.kind == sql_ast::STMT_SAVEPOINT {
        if !tx::add_savepoint(db.tm, st.table_name[0..st.table_len]) {
            return err_msg("SAVEPOINT requires an active transaction (max 16)");
        }
        return ok_msg("SAVEPOINT", 0);
    }
    if st.kind == sql_ast::STMT_ROLLBACK_TO {
        if !db.tm.active { return err_msg("no active transaction"); }
        let idx = tx::find_savepoint(db.tm, st.table_name[0..st.table_len]);
        if idx < 0 { return err_msg("savepoint does not exist"); }
        let stop = db.tm.savepoints[idx].undo_pos;
        let undone = apply_undo_to(db, stop);
        db.tm.savepoint_count = idx + 1; // savepoint stays active per SQL standard
        catalog::save(db.cat, db.bp, db.dm);
        var msg: u8[>..] = [];
        format(msg, "ROLLBACK (reverted ", undone, " op(s) to savepoint)");
        return ok_msg(msg, undone);
    }
    if st.kind == sql_ast::STMT_RELEASE_SP {
        if !tx::release_savepoint(db.tm, st.table_name[0..st.table_len]) {
            return err_msg("savepoint does not exist");
        }
        return ok_msg("RELEASE", 0);
    }
    if st.kind == sql_ast::STMT_TRUNCATE {
        if db.tm.active {
            return err_msg("TRUNCATE cannot run inside a transaction block");
        }
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        if table_has_incoming_fk(db, ti) {
            return err_msg("cannot truncate table referenced by FOREIGN KEY");
        }
        let new_root, rok = btree::create_tree(db.bp, db.dm);
        if !rok { return err_msg("failed to allocate B+Tree root page for TRUNCATE"); }
        db.cat.tables[ti].heap_first_page = 0;
        db.cat.tables[ti].heap_last_page = 0;
        db.cat.tables[ti].index_root_page = new_root;
        for k in db.cat.tables[ti].sec_idx_count {
            if db.cat.tables[ti].sec_idxs[k].root_page != 0 && db.cat.tables[ti].sec_idxs[k].col >= 0 {
                let sr, srok = btree::create_tree(db.bp, db.dm);
                if srok { db.cat.tables[ti].sec_idxs[k].root_page = sr; }
            }
        }
        db.cat.tables[ti].next_row_id = 1;
        db.cat.tables[ti].max_int_pk = 0;
        db.cat.tables[ti].has_max_pk = true; // freshly emptied -> HWM is exact
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("TRUNCATE TABLE", 0);
    }
    if st.kind == sql_ast::STMT_VACUUM {
        if db.tm.active {
            return err_msg("VACUUM cannot run inside a transaction block");
        }
        var total_live: i64 = 0;
        var total_dead: i64 = 0;
        if st.table_len > 0 {
            let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
            if ti < 0 { return err_msg("table not found"); }
            let lv, dd, ok = vacuum_table(db, ti);
            if !ok { return err_msg("VACUUM failed"); }
            total_live = lv; total_dead = dd;
        } else {
            for ti in db.cat.table_count {
                if db.cat.tables[ti].dropped { continue; }
                let lv, dd, ok = vacuum_table(db, ti);
                if ok { total_live = total_live + lv; total_dead = total_dead + dd; }
            }
        }
        var msg: u8[>..] = [];
        format(msg, "VACUUM (live=", total_live, ", reclaimed=", total_dead, ")");
        return ok_msg(msg, total_dead);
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
            v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], "LlamaDB 0.1.5.0 (Goose systems engine, PG wire v3)");
            r.values[0] = v;
        } else if st.expr_is_uuidv7 {
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "uuidv7");
            res.col_types[0] = catalog::COL_TEXT;
            var ubuf: u8[36] = [0; 36];
            pal_crypto::uuidv7(ubuf[0..36]);
            var v = sql_ast::empty_value();
            v.kind = sql_ast::VAL_TEXT;
            v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], ubuf[0..36]);
            r.values[0] = v;
        } else {
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "?column?");
            res.col_types[0] = if st.expr_val.kind == sql_ast::VAL_NULL { catalog::COL_TEXT } else { st.expr_val.kind };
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
        res.col_types[0] = catalog::COL_TEXT;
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
    if st.kind == sql_ast::STMT_DESCRIBE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        var res = ok_msg("OK", 0);
        res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "column");
        res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "type");
        res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "constraints");
        res.col_types[0] = catalog::COL_TEXT;
        res.col_types[1] = catalog::COL_TEXT;
        res.col_types[2] = catalog::COL_TEXT;
        res.col_count = 3;
        for c in db.cat.tables[ti].col_count {
            var r = empty_row(c);
            let col = db.cat.tables[ti].columns[c];
            r.values[0].kind = sql_ast::VAL_TEXT;
            r.values[0].text_len = catalog::copy_name(r.values[0].text[0..sql_ast::MAX_TEXT], col.name[0..col.name_len]);
            r.values[1].kind = sql_ast::VAL_TEXT;
            r.values[1].text_len = catalog::copy_name(r.values[1].text[0..sql_ast::MAX_TEXT], catalog::type_name(col.col_type));
            var cs: u8[>..] = [];
            if (col.flags & catalog::FLAG_PRIMARY_KEY) != 0 { cs.append("PRIMARY KEY"); }
            else {
                if (col.flags & catalog::FLAG_UNIQUE) != 0 { cs.append("UNIQUE"); }
                if (col.flags & catalog::FLAG_NOT_NULL) != 0 {
                    if cs.len > 0 { cs.append(" "); }
                    cs.append("NOT NULL");
                }
            }
            if (col.flags & catalog::FLAG_SERIAL) != 0 {
                if cs.len > 0 { cs.append(" "); }
                cs.append("SERIAL");
            }
            r.values[2].kind = sql_ast::VAL_TEXT;
            r.values[2].text_len = catalog::copy_name(r.values[2].text[0..sql_ast::MAX_TEXT], cs);
            r.val_count = 3;
            res.rows.push(r);
        }
        res.affected = res.rows.len;
        return res;
    }
    if st.kind == sql_ast::STMT_CREATE_TABLE {
        if db.tm.active {
            return err_msg("CREATE TABLE cannot run inside a transaction block");
        }
        let tname = st.table_name[0..st.table_len];
        if catalog::find_table(db.cat, tname) >= 0 {
            if st.if_not_exists { return ok_msg("CREATE TABLE", 0); }
            return err_msg("table already exists");
        }
        if db.cat.table_count >= catalog::MAX_TABLES {
            return err_msg("maximum table limit reached (64)");
        }
        var tbl = catalog::empty_table();
        tbl.name_len = catalog::copy_name(tbl.name[0..catalog::MAX_NAME], tname);
        tbl.col_count = st.col_spec_count;
        for i in st.col_spec_count {
            tbl.columns[i].name_len = catalog::copy_name(tbl.columns[i].name[0..catalog::MAX_NAME], st.col_specs[i].name[0..st.col_specs[i].name_len]);
            tbl.columns[i].col_type = st.col_specs[i].col_type;
            tbl.columns[i].flags = st.col_specs[i].flags;
            if st.col_specs[i].has_default {
                if tbl.default_count >= 4 {
                    return err_msg("too many DEFAULT constraints on table (max 4)");
                }
                var dv = st.col_specs[i].default_val;
                let ct = tbl.columns[i].col_type;
                if ct == catalog::COL_FLOAT && dv.kind == sql_ast::VAL_INT {
                    dv = sql_ast::float_value(dv.int_val);
                }
                let dm = (ct == catalog::COL_INT && dv.kind == sql_ast::VAL_INT)
                    || (ct == catalog::COL_TEXT && dv.kind == sql_ast::VAL_TEXT)
                    || (ct == catalog::COL_BOOL && dv.kind == sql_ast::VAL_BOOL)
                    || (ct == catalog::COL_FLOAT && dv.kind == sql_ast::VAL_FLOAT)
                    || (dv.kind == sql_ast::VAL_NULL);
                if !dm { return err_msg("DEFAULT value type mismatch"); }
                if dv.kind == sql_ast::VAL_TEXT && dv.text_len > 64 {
                    return err_msg("DEFAULT text literal exceeds 64 byte limit");
                }
                var cd = catalog::empty_default();
                cd.col_idx = i;
                cd.kind = dv.kind;
                cd.int_val = dv.int_val;
                cd.float_val = dv.float_val;
                cd.bool_val = dv.bool_val;
                if dv.kind == sql_ast::VAL_TEXT {
                    cd.text_len = catalog::copy_name(cd.text[0..64], dv.text[0..dv.text_len]);
                }
                tbl.defaults[tbl.default_count] = cd;
                tbl.default_count = tbl.default_count + 1;
            }
        }
        // Validate and attach FOREIGN KEY constraints.
        for i in st.col_spec_count {
            if !st.col_specs[i].has_fk { continue; }
            if tbl.fk_count >= catalog::MAX_FKS {
                return err_msg("too many FOREIGN KEY constraints on table (max 4)");
            }
            let rtname = st.col_specs[i].fk_table[0..st.col_specs[i].fk_table_len];
            let rcname = st.col_specs[i].fk_col[0..st.col_specs[i].fk_col_len];
            let ref_ti = catalog::find_table(db.cat, rtname);
            if ref_ti < 0 {
                return err_msg("FOREIGN KEY referenced table not found");
            }
            let ref_ci = catalog::find_column(db.cat.tables[ref_ti], rcname);
            if ref_ci < 0 {
                return err_msg("FOREIGN KEY referenced column not found");
            }
            if db.cat.tables[ref_ti].columns[ref_ci].col_type != tbl.columns[i].col_type {
                return err_msg("FOREIGN KEY column type mismatch");
            }
            if (db.cat.tables[ref_ti].columns[ref_ci].flags & (catalog::FLAG_PRIMARY_KEY | catalog::FLAG_UNIQUE)) == 0 {
                return err_msg("FOREIGN KEY must reference a PRIMARY KEY or UNIQUE column");
            }
            tbl.fks[tbl.fk_count] = catalog::ForeignKeyDef {
                col_idx: i,
                ref_tbl_idx: ref_ti,
                ref_col_idx: ref_ci,
                on_delete: st.col_specs[i].fk_on_delete,
            };
            tbl.fk_count = tbl.fk_count + 1;
        }
        let idx_root, iok = btree::create_tree(db.bp, db.dm);
        if !iok { return err_msg("failed to allocate B+Tree root page"); }
        tbl.index_root_page = idx_root;
        tbl.next_row_id = 1;
        tbl.max_int_pk = 0;
        tbl.has_max_pk = true; // fresh empty table -> HWM is exact
        db.cat.tables[db.cat.table_count] = tbl;
        db.cat.table_count = db.cat.table_count + 1;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("CREATE TABLE", 0);
    }
    if st.kind == sql_ast::STMT_DROP_TABLE {
        if db.tm.active {
            return err_msg("DROP TABLE cannot run inside a transaction block");
        }
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 {
            if st.if_exists { return ok_msg("DROP TABLE", 0); }
            return err_msg("table not found");
        }
        if table_has_incoming_fk(db, ti) {
            return err_msg("cannot drop table referenced by FOREIGN KEY");
        }
        db.cat.tables[ti].dropped = true;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("DROP TABLE", 0);
    }
    if st.kind == sql_ast::STMT_INSERT {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        let cc = db.cat.tables[ti].col_count;
        var row_vals: sql_ast::Value[16] = [sql_ast::null_value(); 16];

        if st.insert_col_count > 0 {
            if st.insert_col_count != st.value_count {
                return err_msg("INSERT column list length does not match VALUES length");
            }
            // Pre-populate omitted columns with stored DEFAULT values ("DEF1").
            for di in db.cat.tables[ti].default_count {
                let d = db.cat.tables[ti].defaults[di];
                if d.col_idx >= 0 && d.col_idx < cc {
                    var dv = sql_ast::null_value();
                    dv.kind = d.kind;
                    dv.int_val = d.int_val;
                    dv.float_val = d.float_val;
                    dv.bool_val = d.bool_val;
                    if d.kind == sql_ast::VAL_TEXT {
                        dv.text_len = catalog::copy_name(dv.text[0..sql_ast::MAX_TEXT], d.text[0..d.text_len]);
                    }
                    row_vals[d.col_idx] = dv;
                }
            }
            for i in st.insert_col_count {
                let ci = catalog::find_column(db.cat.tables[ti], st.insert_cols[i].data[0..st.insert_cols[i].len]);
                if ci < 0 { return err_msg("unknown column in INSERT column list"); }
                var v = st.values[i];
                let ct = db.cat.tables[ti].columns[ci].col_type;
                if ct == catalog::COL_FLOAT && v.kind == sql_ast::VAL_INT {
                    v = sql_ast::float_value(v.int_val);
                }
                let tmatch = (ct == catalog::COL_INT && v.kind == sql_ast::VAL_INT)
                    || (ct == catalog::COL_TEXT && v.kind == sql_ast::VAL_TEXT)
                    || (ct == catalog::COL_BOOL && v.kind == sql_ast::VAL_BOOL)
                    || (ct == catalog::COL_FLOAT && v.kind == sql_ast::VAL_FLOAT);
                if v.kind != sql_ast::VAL_NULL && !tmatch {
                    return err_msg("type mismatch in INSERT VALUES");
                }
                row_vals[ci] = v;
            }
        } else {
            if st.value_count != cc {
                return err_msg("column count does not match value count");
            }
            for c in cc {
                var v = st.values[c];
                let ct = db.cat.tables[ti].columns[c].col_type;
                if ct == catalog::COL_FLOAT && v.kind == sql_ast::VAL_INT {
                    v = sql_ast::float_value(v.int_val);
                }
                let tmatch = (ct == catalog::COL_INT && v.kind == sql_ast::VAL_INT)
                    || (ct == catalog::COL_TEXT && v.kind == sql_ast::VAL_TEXT)
                    || (ct == catalog::COL_BOOL && v.kind == sql_ast::VAL_BOOL)
                    || (ct == catalog::COL_FLOAT && v.kind == sql_ast::VAL_FLOAT);
                if v.kind != sql_ast::VAL_NULL && !tmatch {
                    return err_msg("type mismatch in INSERT VALUES");
                }
                row_vals[c] = v;
            }
        }
        // Auto-assign monotonic sequence value for omitted or explicit-NULL SERIAL columns.
        for c in cc {
            if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_SERIAL) != 0 && row_vals[c].kind == sql_ast::VAL_NULL {
                row_vals[c] = sql_ast::int_value(db.cat.tables[ti].next_row_id);
            }
        }

        // Auto-assign monotonic sequence value for explicit-NULL SERIAL columns.
        for c in cc {
            if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_SERIAL) != 0 && row_vals[c].kind == sql_ast::VAL_NULL {
                row_vals[c] = sql_ast::int_value(db.cat.tables[ti].next_row_id);
            }
        }

        let cerr, cok = check_constraints(db, ti, row_vals[0..cc], -1);
        if !cok {
            if st.on_conflict_nothing {
                return ok_msg("INSERT 0 0", 0);
            }
            return err_msg(cerr);
        }
        if db.cat.tables[ti].fk_count > 0 {
            let fkerr, fkok = fk_check_row(db, ti, row_vals[0..cc], cc);
            if !fkok {
                if st.on_conflict_nothing { return ok_msg("INSERT 0 0", 0); }
                return err_msg(fkerr);
            }
        }

        if !sec_check_unique(db, ti, row_vals[0..cc], cc, -1) {
            if st.on_conflict_nothing { return ok_msg("INSERT 0 0", 0); }
            return err_msg("UNIQUE INDEX constraint violation");
        }
        let rid = db.cat.tables[ti].next_row_id;
        db.cat.tables[ti].next_row_id = rid + 1;
        // Maintain monotonic high-water mark when tracking is active (or on first insert).
        if db.cat.tables[ti].has_max_pk {
            for c in cc {
                if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_PRIMARY_KEY) != 0
                    && db.cat.tables[ti].columns[c].col_type == catalog::COL_INT
                    && row_vals[c].kind == sql_ast::VAL_INT {
                    let pv = row_vals[c].int_val;
                    if pv > db.cat.tables[ti].max_int_pk {
                        db.cat.tables[ti].max_int_pk = pv;
                    }
                }
            }
        }
        let xmin = if db.tm.active { db.tm.current_tx_id } else { 0 };
        let tup = encode_tuple(xmin, rid, row_vals[0..cc], cc);
        let rpage, rslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
        if !hok { return err_msg("failed to insert row into heap page"); }
        let bok = btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, rid, rpage, rslot);
        if !bok { return err_msg("failed to update B+Tree index"); }
        sec_insert_all(db, ti, row_vals[0..cc], cc, rpage, rslot);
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
        // Inside an active transaction, COMMIT persists catalog + flushes all pages once.
        if !db.tm.active {
            catalog::save(db.cat, db.bp, db.dm);
            buffer::flush_all(db.bp, db.dm);
            wal::sync(db.wm);
        }
        return ok_msg("INSERT 0 1", 1);
    }
    if st.kind == sql_ast::STMT_SELECT {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }

        var jti: i64 = -1;
        var sch = build_single_schema(db.cat.tables[ti]);
        if st.has_join {
            jti = catalog::find_table(db.cat, st.join_table[0..st.join_table_len]);
            if jti < 0 { return err_msg("JOIN table not found"); }
            sch = build_join_schema(db.cat.tables[ti], db.cat.tables[jti]);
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
            if st.has_join {
                var jl: u8[>..] = [];
                format(jl, "  -> InnerHashJoin on ", st.join_table[0..st.join_table_len]);
                var rj = empty_row(2);
                rj.values[0].kind = sql_ast::VAL_TEXT;
                rj.values[0].text_len = catalog::copy_name(rj.values[0].text[0..sql_ast::MAX_TEXT], jl);
                rj.val_count = 1;
                plan.rows.push(rj);
            }
            if st.where_clause.has_where {
                var fl: u8[>..] = [];
                format(fl, "  -> Filter (", st.where_clause.pred_count, " predicate(s))");
                var rf = empty_row(3);
                rf.values[0].kind = sql_ast::VAL_TEXT;
                rf.values[0].text_len = catalog::copy_name(rf.values[0].text[0..sql_ast::MAX_TEXT], fl);
                rf.val_count = 1;
                plan.rows.push(rf);
            }
            if st.has_group_by {
                var gl: u8[>..] = [];
                format(gl, "  -> GroupBy ", st.group_col[0..st.group_col_len]);
                var rg = empty_row(4);
                rg.values[0].kind = sql_ast::VAL_TEXT;
                rg.values[0].text_len = catalog::copy_name(rg.values[0].text[0..sql_ast::MAX_TEXT], gl);
                rg.val_count = 1;
                plan.rows.push(rg);
            }
            if st.agg_kind != sql_ast::AGG_NONE {
                var ra = empty_row(5);
                ra.values[0].kind = sql_ast::VAL_TEXT;
                ra.values[0].text_len = catalog::copy_name(ra.values[0].text[0..sql_ast::MAX_TEXT], "  -> Aggregate");
                ra.val_count = 1;
                plan.rows.push(ra);
            }
            if st.has_order_by {
                var sl: u8[>..] = [];
                format(sl, "  -> Sort by ", st.order_col[0..st.order_col_len], if st.order_desc { " DESC" } else { " ASC" });
                var rs = empty_row(6);
                rs.values[0].kind = sql_ast::VAL_TEXT;
                rs.values[0].text_len = catalog::copy_name(rs.values[0].text[0..sql_ast::MAX_TEXT], sl);
                rs.val_count = 1;
                plan.rows.push(rs);
            }
            if st.has_limit {
                var ll: u8[>..] = [];
                format(ll, "  -> Limit ", st.limit_val);
                var rl = empty_row(7);
                rl.values[0].kind = sql_ast::VAL_TEXT;
                rl.values[0].text_len = catalog::copy_name(rl.values[0].text[0..sql_ast::MAX_TEXT], ll);
                rl.val_count = 1;
                plan.rows.push(rl);
            }
            plan.affected = plan.rows.len;
            return plan;
        }

        // Validate WHERE column references upfront
        if st.where_clause.has_where {
            for p in st.where_clause.pred_count {
                if resolve_col(sch, st.where_clause.preds[p].col_name[0..st.where_clause.preds[p].col_len]) < 0 {
                    return err_msg("unknown column in WHERE clause");
                }
            }
        }
        var agg_idx: i64 = -1;
        if st.agg_kind != sql_ast::AGG_NONE && st.agg_kind != sql_ast::AGG_COUNT_STAR {
            agg_idx = resolve_col(sch, st.agg_col[0..st.agg_col_len]);
            if agg_idx < 0 { return err_msg("unknown column in aggregate function"); }
            if (st.agg_kind == sql_ast::AGG_SUM || st.agg_kind == sql_ast::AGG_AVG)
                && sch.col_types[agg_idx] != catalog::COL_INT
                && sch.col_types[agg_idx] != catalog::COL_FLOAT {
                return err_msg("SUM/AVG require an INT or FLOAT column");
            }
        }
        var group_idx: i64 = -1;
        if st.has_group_by {
            group_idx = resolve_col(sch, st.group_col[0..st.group_col_len]);
            if group_idx < 0 { return err_msg("unknown column in GROUP BY clause"); }
        }
        var order_idx: i64 = -1;
        if st.has_order_by {
            order_idx = resolve_col(sch, st.order_col[0..st.order_col_len]);
            if order_idx < 0 && !(st.agg_kind != sql_ast::AGG_NONE && catalog::str_eq_ci(st.order_col[0..st.order_col_len], agg_col_label(st.agg_kind))) {
                return err_msg("unknown column in ORDER BY clause");
            }
        }

        // Scan left table (+ optional O(log N) B+Tree fast path for single PK equality lookup)
        var combined: Row[>..] = [];
        var used_pk_fast_path = false;
        if !st.has_join && st.where_clause.has_where && st.where_clause.pred_count == 1
            && st.where_clause.preds[0].op == sql_ast::OP_EQ
            && st.where_clause.preds[0].val.kind == sql_ast::VAL_INT {
            let p0 = st.where_clause.preds[0];
            let pci = resolve_col(sch, p0.col_name[0..p0.col_len]);
            if pci >= 0 && (db.cat.tables[ti].columns[pci].flags & catalog::FLAG_PRIMARY_KEY) != 0 {
                let rp, rs, found = btree::search(db.bp, db.dm, db.cat.tables[ti].index_root_page, p0.val.int_val);
                if found {
                    let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
                    if fok {
                        let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
                        if tok {
                            let row, dok = decode_tuple_snap(raw, db.cat.tables[ti], db.read_snapshot_tx);
                            if dok && row.values[pci].kind == sql_ast::VAL_INT && row.values[pci].int_val == p0.val.int_val {
                                combined.push(row);
                                used_pk_fast_path = true;
                            }
                        }
                        buffer::unpin_page(db.bp, f, false);
                    }
                }
            }
        }
        var left_rows: Row[>..] = [];
        if !used_pk_fast_path {
            left_rows = load_table_rows(db, ti);
        }
        if !used_pk_fast_path && st.has_join {
            var right_rows = load_table_rows(db, jti);
            let li = resolve_col(sch, st.join_left_col[0..st.join_left_len]);
            let ri_full = resolve_col(sch, st.join_right_col[0..st.join_right_len]);
            let lcc = db.cat.tables[ti].col_count;
            let rcc = db.cat.tables[jti].col_count;
            let ri = ri_full - lcc;
            if li < 0 || li >= lcc || ri < 0 || ri >= rcc {
                return err_msg("unknown column in JOIN ON clause");
            }
            var right_matched: bool[>..] = [];
            for _ in right_rows.len { right_matched.push(false); }
            for a in left_rows.len {
                let lv = left_rows[a].values[li];
                var any_match = false;
                if lv.kind != sql_ast::VAL_NULL {
                    for b in right_rows.len {
                        let rv = right_rows[b].values[ri];
                        if rv.kind == sql_ast::VAL_NULL { continue; }
                        if compare_values(lv, rv) == 0 {
                            any_match = true;
                            right_matched[b] = true;
                            var jr = empty_row(left_rows[a].row_id);
                            var pos: i64 = 0;
                            for c in lcc {
                                if pos < 16 { jr.values[pos] = left_rows[a].values[c]; pos = pos + 1; }
                            }
                            for c in right_rows[b].val_count {
                                if pos < 16 { jr.values[pos] = right_rows[b].values[c]; pos = pos + 1; }
                            }
                            jr.val_count = pos;
                            if match_where_schema(jr, sch, st.where_clause) {
                                combined.push(jr);
                            }
                        }
                    }
                }
                if !any_match && (st.join_type == sql_ast::JOIN_LEFT || st.join_type == sql_ast::JOIN_FULL) {
                    var jr = empty_row(left_rows[a].row_id);
                    var pos: i64 = 0;
                    for c in lcc {
                        if pos < 16 { jr.values[pos] = left_rows[a].values[c]; pos = pos + 1; }
                    }
                    for _ in rcc {
                        if pos < 16 { jr.values[pos] = sql_ast::null_value(); pos = pos + 1; }
                    }
                    jr.val_count = pos;
                    if match_where_schema(jr, sch, st.where_clause) {
                        combined.push(jr);
                    }
                }
            }
            if st.join_type == sql_ast::JOIN_RIGHT || st.join_type == sql_ast::JOIN_FULL {
                for b in right_rows.len {
                    if right_matched[b] { continue; }
                    var jr = empty_row(right_rows[b].row_id);
                    var pos: i64 = 0;
                    for _ in lcc {
                        if pos < 16 { jr.values[pos] = sql_ast::null_value(); pos = pos + 1; }
                    }
                    for c in right_rows[b].val_count {
                        if pos < 16 { jr.values[pos] = right_rows[b].values[c]; pos = pos + 1; }
                    }
                    jr.val_count = pos;
                    if match_where_schema(jr, sch, st.where_clause) {
                        combined.push(jr);
                    }
                }
            }
        } else if !used_pk_fast_path {
            for a in left_rows.len {
                if match_where_schema(left_rows[a], sch, st.where_clause) {
                    combined.push(left_rows[a]);
                }
            }
        }

        var res = ok_msg("OK", 0);

        // GROUP BY + Aggregate
        if st.has_group_by {
            res.col_names[0] = sch.col_names[group_idx];
            res.col_types[0] = sch.col_types[group_idx];
            res.col_count = 1;
            if st.agg_kind != sql_ast::AGG_NONE {
                res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], agg_col_label(st.agg_kind));
                res.col_types[1] = if st.agg_kind == sql_ast::AGG_COUNT_STAR || st.agg_kind == sql_ast::AGG_COUNT {
                    catalog::COL_INT
                } else { sch.col_types[agg_idx] };
                res.col_count = 2;
            }
            var seen_keys: sql_ast::Value[>..] = [];
            for i in combined.len {
                let gv = combined[i].values[group_idx];
                var found = false;
                for s in seen_keys.len {
                    if compare_values(seen_keys[s], gv) == 0 { found = true; break; }
                }
                if !found { seen_keys.push(gv); }
            }
            for s in seen_keys.len {
                var grp_rows: Row[>..] = [];
                for i in combined.len {
                    if compare_values(combined[i].values[group_idx], seen_keys[s]) == 0 {
                        grp_rows.push(combined[i]);
                    }
                }
                var out_r = empty_row(s);
                out_r.values[0] = seen_keys[s];
                out_r.val_count = 1;
                if st.agg_kind != sql_ast::AGG_NONE {
                    out_r.values[1] = compute_agg_value(grp_rows[0..grp_rows.len], st.agg_kind, agg_idx);
                    out_r.val_count = 2;
                }
                if st.has_having {
                    let hv_check = if out_r.val_count >= 2 { out_r.values[1] } else { out_r.values[0] };
                    let hcmp = compare_values(hv_check, st.having_val);
                    var hpass = false;
                    if st.having_op == sql_ast::OP_EQ { hpass = hcmp == 0; }
                    else if st.having_op == sql_ast::OP_NEQ { hpass = hcmp != 0; }
                    else if st.having_op == sql_ast::OP_LT { hpass = hcmp < 0; }
                    else if st.having_op == sql_ast::OP_LTE { hpass = hcmp <= 0; }
                    else if st.having_op == sql_ast::OP_GT { hpass = hcmp > 0; }
                    else if st.having_op == sql_ast::OP_GTE { hpass = hcmp >= 0; }
                    if !hpass { continue; }
                }
                res.rows.push(out_r);
            }
            if st.has_order_by && res.rows.len > 1 {
                let g_sort_idx = if st.agg_kind != sql_ast::AGG_NONE && catalog::str_eq_ci(st.order_col[0..st.order_col_len], agg_col_label(st.agg_kind)) { 1 } else { 0 };
                for i in 1..res.rows.len {
                    var j = i;
                    while j > 0 {
                        let cmp = compare_values(res.rows[j - 1].values[g_sort_idx], res.rows[j].values[g_sort_idx]);
                        let need_swap = if st.order_desc { cmp < 0 } else { cmp > 0 };
                        if !need_swap { break; }
                        let tmp = res.rows[j - 1];
                        res.rows[j - 1] = res.rows[j];
                        res.rows[j] = tmp;
                        j = j - 1;
                    }
                }
            }
            if st.has_offset || st.has_limit {
                var paged: Row[>..] = [];
                var start = if st.has_offset { st.offset_val } else { 0 };
                if start > res.rows.len { start = res.rows.len; }
                var end = res.rows.len;
                if st.has_limit && start + st.limit_val < end { end = start + st.limit_val; }
                for i in start..end { paged.push(res.rows[i]); }
                res.rows.clear();
                for i in paged.len { res.rows.push(paged[i]); }
            }
            res.affected = res.rows.len;
            return res;
        }

        // Single aggregate without GROUP BY
        if st.agg_kind != sql_ast::AGG_NONE {
            res.col_count = 1;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], agg_col_label(st.agg_kind));
            res.col_types[0] = if st.agg_kind == sql_ast::AGG_COUNT_STAR || st.agg_kind == sql_ast::AGG_COUNT {
                catalog::COL_INT
            } else { sch.col_types[agg_idx] };
            var arow = empty_row(1);
            arow.values[0] = compute_agg_value(combined[0..combined.len], st.agg_kind, agg_idx);
            arow.val_count = 1;
            res.rows.push(arow);
            res.affected = 1;
            return res;
        }

        // Standard projection
        var proj_idx: i64[16] = [0; 16];
        if st.select_all {
            for c in sch.col_count {
                proj_idx[c] = c;
                res.col_names[c] = sch.col_names[c];
                res.col_types[c] = sch.col_types[c];
            }
            res.col_count = sch.col_count;
        } else {
            for c in st.select_col_count {
                let ci = resolve_col(sch, st.select_cols[c].data[0..st.select_cols[c].len]);
                if ci < 0 { return err_msg("unknown column in SELECT list"); }
                proj_idx[c] = ci;
                res.col_names[c] = sch.col_names[ci];
                res.col_types[c] = sch.col_types[ci];
            }
            res.col_count = st.select_col_count;
        }

        if st.has_order_by && order_idx >= 0 && combined.len > 1 {
            for i in 1..combined.len {
                var j = i;
                while j > 0 {
                    let cmp = compare_values(combined[j - 1].values[order_idx], combined[j].values[order_idx]);
                    let need_swap = if st.order_desc { cmp < 0 } else { cmp > 0 };
                    if !need_swap { break; }
                    let tmp = combined[j - 1];
                    combined[j - 1] = combined[j];
                    combined[j] = tmp;
                    j = j - 1;
                }
            }
        }
        var start_idx: i64 = if st.has_offset { st.offset_val } else { 0 };
        var projected: Row[>..] = [];
        for i in combined.len {
            var prow = empty_row(combined[i].row_id);
            for p in res.col_count {
                prow.values[p] = combined[i].values[proj_idx[p]];
            }
            prow.val_count = res.col_count;
            if st.select_distinct {
                var dup = false;
                for d in projected.len {
                    if rows_equal(projected[d], prow, res.col_count) { dup = true; break; }
                }
                if dup { continue; }
            }
            projected.push(prow);
        }
        if start_idx > projected.len { start_idx = projected.len; }
        var end_idx = projected.len;
        if st.has_limit && start_idx + st.limit_val < end_idx { end_idx = start_idx + st.limit_val; }
        for i in start_idx..end_idx {
            res.rows.push(projected[i]);
        }
        res.affected = res.rows.len;
        return res;
    }
    if st.kind == sql_ast::STMT_DELETE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        var sch = build_single_schema(db.cat.tables[ti]);
        if st.where_clause.has_where {
            for p in st.where_clause.pred_count {
                if resolve_col(sch, st.where_clause.preds[p].col_name[0..st.where_clause.preds[p].col_len]) < 0 {
                    return err_msg("unknown column in WHERE clause");
                }
            }
        }
        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        let xmax = if db.tm.active { db.tm.current_tx_id } else { 1 };
        let has_in_fk = table_has_incoming_fk(db, ti);
        var del_targets: CascadeTarget[>..] = [];
        var cascade_targets: CascadeTarget[>..] = [];
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            var should_del = false;
            var matched_row = empty_row(keys[i]);
            let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
            if tok {
                var dok = false;
                matched_row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && match_where_schema(matched_row, sch, st.where_clause) {
                    should_del = true;
                }
            }
            buffer::unpin_page(db.bp, f, false);
            if should_del {
                del_targets.push(CascadeTarget { tbl_idx: ti, row_id: keys[i], pg: pages[i], slot: slots[i] });
                if has_in_fk {
                    let fkerr, fkok = fk_collect_cascade_deletes(db, ti, keys[i], matched_row, cascade_targets);
                    if !fkok {
                        return err_msg(fkerr);
                    }
                }
            }
        }
        var deleted: i64 = 0;
        for i in cascade_targets.len {
            let ct = cascade_targets[i];
            if mark_tuple_dead(db, ct.pg, ct.slot, xmax) {
                tx::push_undo(db.tm, tx::UndoEntry {
                    kind: tx::UNDO_DELETE,
                    tbl_idx: ct.tbl_idx,
                    row_id: ct.row_id,
                    new_page: 0,
                    new_slot: 0,
                    old_page: ct.pg,
                    old_slot: ct.slot,
                });
                var cdel_pl: u8[8] = [0; 8];
                codec::put_u64le(cdel_pl[0..8], 0, ct.row_id as! u64);
                tx::log_op(db.tm, db.wm, wal::REC_DELETE, cdel_pl[0..8]);
            }
        }
        for i in del_targets.len {
            let dt = del_targets[i];
            if mark_tuple_dead(db, dt.pg, dt.slot, xmax) {
                tx::push_undo(db.tm, tx::UndoEntry {
                    kind: tx::UNDO_DELETE,
                    tbl_idx: dt.tbl_idx,
                    row_id: dt.row_id,
                    new_page: 0,
                    new_slot: 0,
                    old_page: dt.pg,
                    old_slot: dt.slot,
                });
                var del_pl: u8[8] = [0; 8];
                codec::put_u64le(del_pl[0..8], 0, dt.row_id as! u64);
                tx::log_op(db.tm, db.wm, wal::REC_DELETE, del_pl[0..8]);
                deleted = deleted + 1;
            }
        }
        if !db.tm.active && (deleted > 0 || cascade_targets.len > 0) {
            buffer::flush_all(db.bp, db.dm);
            wal::sync(db.wm);
        }
        var msg: u8[>..] = [];
        format(msg, "DELETE ", deleted);
        return ok_msg(msg, deleted);
    }
    if st.kind == sql_ast::STMT_UPDATE {
        let ti = catalog::find_table(db.cat, st.table_name[0..st.table_len]);
        if ti < 0 { return err_msg("table not found"); }
        var sch = build_single_schema(db.cat.tables[ti]);
        var set_idxs: i64[16] = [0; 16];
        var set_vals: sql_ast::Value[16] = [sql_ast::null_value(); 16];
        var set_arith_ops: u8[16] = [0; 16];
        var set_arith_cols: i64[16] = [-1; 16];
        for s in st.set_count {
            let si = catalog::find_column(db.cat.tables[ti], st.set_assigns[s].col_name[0..st.set_assigns[s].col_len]);
            if si < 0 { return err_msg("unknown column in SET clause"); }
            var sv = st.set_assigns[s].val;
            let ct = db.cat.tables[ti].columns[si].col_type;
            let aop = st.set_assigns[s].arith_op;
            if aop != sql_ast::ARITH_NONE {
                if ct != catalog::COL_INT && ct != catalog::COL_FLOAT {
                    return err_msg("arithmetic SET requires INT or FLOAT target column");
                }
                let aci = catalog::find_column(db.cat.tables[ti], st.set_assigns[s].arith_col[0..st.set_assigns[s].arith_col_len]);
                if aci < 0 { return err_msg("unknown source column in SET expression"); }
                let act = db.cat.tables[ti].columns[aci].col_type;
                if act != catalog::COL_INT && act != catalog::COL_FLOAT {
                    return err_msg("arithmetic SET requires INT or FLOAT source column");
                }
                set_arith_ops[s] = aop;
                set_arith_cols[s] = aci;
            } else {
                if ct == catalog::COL_FLOAT && sv.kind == sql_ast::VAL_INT {
                    sv = sql_ast::float_value(sv.int_val);
                }
                let tmatch = (ct == catalog::COL_INT && sv.kind == sql_ast::VAL_INT)
                    || (ct == catalog::COL_TEXT && sv.kind == sql_ast::VAL_TEXT)
                    || (ct == catalog::COL_BOOL && sv.kind == sql_ast::VAL_BOOL)
                    || (ct == catalog::COL_FLOAT && sv.kind == sql_ast::VAL_FLOAT);
                if sv.kind != sql_ast::VAL_NULL && !tmatch {
                    return err_msg("type mismatch in SET clause");
                }
            }
            set_idxs[s] = si;
            set_vals[s] = sv;
        }
        if st.where_clause.has_where {
            for p in st.where_clause.pred_count {
                if resolve_col(sch, st.where_clause.preds[p].col_name[0..st.where_clause.preds[p].col_len]) < 0 {
                    return err_msg("unknown column in WHERE clause");
                }
            }
        }
        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        let tid = if db.tm.active { db.tm.current_tx_id } else { 1 };
        // Two-phase atomic UPDATE: validate ALL target rows before mutating ANY row.
        var upd_keys: i64[>..] = [];
        var upd_old_pages: u64[>..] = [];
        var upd_old_slots: u64[>..] = [];
        var upd_new_rows: Row[>..] = [];
        for i in keys.len {
            let f, ok = buffer::fetch_page(db.bp, db.dm, pages[i]);
            if !ok { continue; }
            var matched = false;
            var new_row = empty_row(keys[i]);
            let raw, tok = page::get_tuple(buffer::frame_slice(db.bp, f), slots[i] as i64);
            if tok {
                let row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && match_where_schema(row, sch, st.where_clause) {
                    matched = true;
                    new_row = row;
                }
            }
            buffer::unpin_page(db.bp, f, false);
            if matched {
                let old_row = new_row;
                for s in st.set_count {
                    let dst_c = set_idxs[s];
                    let aop = set_arith_ops[s];
                    if aop == sql_ast::ARITH_NONE {
                        new_row.values[dst_c] = set_vals[s];
                    } else {
                        let lhs = old_row.values[set_arith_cols[s]];
                        if lhs.kind == sql_ast::VAL_NULL {
                            new_row.values[dst_c] = sql_ast::null_value();
                        } else {
                            let rhs = set_vals[s];
                            let dst_t = db.cat.tables[ti].columns[dst_c].col_type;
                            if dst_t == catalog::COL_FLOAT || lhs.kind == sql_ast::VAL_FLOAT || rhs.kind == sql_ast::VAL_FLOAT {
                                let lf: f64 = if lhs.kind == sql_ast::VAL_FLOAT { lhs.float_val } else { lhs.int_val };
                                let rf: f64 = if rhs.kind == sql_ast::VAL_FLOAT { rhs.float_val } else { rhs.int_val };
                                if aop == sql_ast::ARITH_DIV && rf == 0.0 {
                                    return err_msg("division by zero");
                                }
                                var out_f: f64 = lf;
                                if aop == sql_ast::ARITH_ADD { out_f = lf + rf; }
                                else if aop == sql_ast::ARITH_SUB { out_f = lf - rf; }
                                else if aop == sql_ast::ARITH_MUL { out_f = lf * rf; }
                                else if aop == sql_ast::ARITH_DIV { out_f = lf / rf; }
                                new_row.values[dst_c] = if dst_t == catalog::COL_FLOAT {
                                    sql_ast::float_value(out_f)
                                } else {
                                    sql_ast::int_value(out_f as i64)
                                };
                            } else {
                                let li = lhs.int_val;
                                let ri = rhs.int_val;
                                if aop == sql_ast::ARITH_DIV && ri == 0 {
                                    return err_msg("division by zero");
                                }
                                var out_i: i64 = li;
                                if aop == sql_ast::ARITH_ADD { out_i = li + ri; }
                                else if aop == sql_ast::ARITH_SUB { out_i = li - ri; }
                                else if aop == sql_ast::ARITH_MUL { out_i = li * ri; }
                                else if aop == sql_ast::ARITH_DIV { out_i = li / ri; }
                                new_row.values[dst_c] = sql_ast::int_value(out_i);
                            }
                        }
                    }
                }
                let cerr, cok = check_constraints(db, ti, new_row.values[0..new_row.val_count], keys[i]);
                if !cok { return err_msg(cerr); }
                if db.cat.tables[ti].fk_count > 0 {
                    let fkerr, fkok = fk_check_row(db, ti, new_row.values[0..new_row.val_count], new_row.val_count);
                    if !fkok { return err_msg(fkerr); }
                }
                // Guard parent key updates that would orphan child FK rows.
                for s in st.set_count {
                    let sci_u = set_idxs[s];
                    if sci_u < old_row.val_count && compare_values(old_row.values[sci_u], new_row.values[sci_u]) != 0 {
                        if fk_has_referencing_child(db, ti, sci_u, old_row.values[sci_u]) {
                            return err_msg("FOREIGN KEY constraint violation (referenced by child rows)");
                        }
                    }
                }
                if !sec_check_unique(db, ti, new_row.values[0..new_row.val_count], new_row.val_count, keys[i]) {
                    return err_msg("UNIQUE INDEX constraint violation");
                }
                upd_keys.push(keys[i]);
                upd_old_pages.push(pages[i]);
                upd_old_slots.push(slots[i]);
                upd_new_rows.push(new_row);
            }
        }
        // Check for intra-batch PK/UNIQUE collisions among updated rows themselves.
        for a in upd_new_rows.len {
            for b in a + 1..upd_new_rows.len {
                for c in db.cat.tables[ti].col_count {
                    let fl = db.cat.tables[ti].columns[c].flags;
                    if (fl & (catalog::FLAG_UNIQUE | catalog::FLAG_PRIMARY_KEY)) != 0 {
                        let va = upd_new_rows[a].values[c];
                        let vb = upd_new_rows[b].values[c];
                        if va.kind != sql_ast::VAL_NULL && vb.kind != sql_ast::VAL_NULL && compare_values(va, vb) == 0 {
                            if (fl & catalog::FLAG_PRIMARY_KEY) != 0 { return err_msg("PRIMARY KEY constraint violation"); }
                            return err_msg("UNIQUE constraint violation");
                        }
                    }
                }
            }
        }
        // Phase 2: apply all validated mutations atomically.
        var updated: i64 = 0;
        for i in upd_keys.len {
            mark_tuple_dead(db, upd_old_pages[i], upd_old_slots[i], tid);
            let nr = upd_new_rows[i];
            let tup = encode_tuple(tid, upd_keys[i], nr.values[0..nr.val_count], nr.val_count);
            let npage, nslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
            if hok {
                btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, upd_keys[i], npage, nslot);
                sec_insert_all(db, ti, nr.values[0..nr.val_count], nr.val_count, npage, nslot);
                if db.cat.tables[ti].has_max_pk {
                    for c in db.cat.tables[ti].col_count {
                        if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_PRIMARY_KEY) != 0
                            && db.cat.tables[ti].columns[c].col_type == catalog::COL_INT
                            && nr.values[c].kind == sql_ast::VAL_INT {
                            let pv = nr.values[c].int_val;
                            if pv > db.cat.tables[ti].max_int_pk {
                                db.cat.tables[ti].max_int_pk = pv;
                            }
                        }
                    }
                }
                tx::push_undo(db.tm, tx::UndoEntry {
                    kind: tx::UNDO_UPDATE,
                    tbl_idx: ti,
                    row_id: upd_keys[i],
                    new_page: npage,
                    new_slot: nslot,
                    old_page: upd_old_pages[i],
                    old_slot: upd_old_slots[i],
                });
                tx::log_op(db.tm, db.wm, wal::REC_UPDATE, tup[0..tup.len]);
                updated = updated + 1;
            }
        }
        catalog::save(db.cat, db.bp, db.dm);
        if !db.tm.active && updated > 0 {
            buffer::flush_all(db.bp, db.dm);
            wal::sync(db.wm);
        }
        var msg: u8[>..] = [];
        format(msg, "UPDATE ", updated);
        return ok_msg(msg, updated);
    }
    return err_msg("unsupported statement");
}

// --- Zero-allocation OLTP fast paths (bypass 38 KB Statement struct memset/memcpy) ---
// Strictly falls back to full sql_parser::parse() on ANY unsupported token or edge case.

fn fp_skip_ws(s: const u8[:], pos: i64&) {
    while pos < s.len && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\n' || s[pos] == '\r') {
        pos = pos + 1;
    }
}

fn fp_is_ident_ch(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

fn fp_is_ident_start(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

fn fp_eat_kw(s: const u8[:], pos: i64&, kw: const u8[:]) -> bool {
    fp_skip_ws(s, pos);
    if pos + kw.len > s.len { return false; }
    for i in kw.len {
        var a = s[pos + i];
        if a >= 'a' && a <= 'z' { a = a - 32; }
        if a != kw[i] { return false; }
    }
    if pos + kw.len < s.len && fp_is_ident_ch(s[pos + kw.len]) { return false; }
    pos = pos + kw.len;
    return true;
}

fn fp_read_ident(s: const u8[:], pos: i64&) -> i64, i64, bool {
    fp_skip_ws(s, pos);
    if pos >= s.len || !fp_is_ident_start(s[pos]) { return 0, 0, false; }
    let start = pos;
    while pos < s.len && fp_is_ident_ch(s[pos]) { pos = pos + 1; }
    return start, pos, true;
}

fn fp_read_int(s: const u8[:], pos: i64&) -> i64, bool {
    fp_skip_ws(s, pos);
    if pos >= s.len { return 0, false; }
    var neg = false;
    if s[pos] == '-' {
        neg = true;
        pos = pos + 1;
    }
    if pos >= s.len || s[pos] < '0' || s[pos] > '9' { return 0, false; }
    var val: i64 = 0;
    while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
        let d = (s[pos] - '0') as i64;
        if val > (0x7FFFFFFFFFFFFFFF - d) / 10 { return 0, false; }
        val = val * 10 + d;
        pos = pos + 1;
    }
    if pos < s.len && (fp_is_ident_start(s[pos]) || s[pos] == '.') { return 0, false; }
    if neg { val = 0 - val; }
    return val, true;
}

fn fp_read_float(s: const u8[:], pos: i64&) -> f64, bool {
    fp_skip_ws(s, pos);
    if pos >= s.len { return 0.0, false; }
    var neg = false;
    if s[pos] == '-' {
        neg = true;
        pos = pos + 1;
    }
    if pos >= s.len || s[pos] < '0' || s[pos] > '9' { return 0.0, false; }
    var fval: f64 = 0.0;
    while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
        let d: i64 = s[pos] - '0';
        fval = fval * 10.0 + d;
        pos = pos + 1;
    }
    if pos + 1 < s.len && s[pos] == '.' && s[pos + 1] >= '0' && s[pos + 1] <= '9' {
        pos = pos + 1;
        var scale: f64 = 0.1;
        while pos < s.len && s[pos] >= '0' && s[pos] <= '9' {
            let d: i64 = s[pos] - '0';
            fval = fval + d * scale;
            scale = scale * 0.1;
            pos = pos + 1;
        }
    }
    if pos < s.len && (fp_is_ident_start(s[pos]) || s[pos] == '.') { return 0.0, false; }
    if neg { fval = 0.0 - fval; }
    return fval, true;
}

// Fast zero-alloc INSERT supporting BOTH single-row and multi-row batches:
//   INSERT INTO t VALUES (1, 'a', 10), (2, 'b', NULL), ...;
// Strictly atomic: if a later tuple violates a constraint or syntax fails,
// all earlier tuples from this statement are rolled back cleanly.
fn try_fast_insert(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if !fp_eat_kw(sql, pos, "INSERT") { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "INTO") { return err_msg(""), false; }
    let t0, t1, tok = fp_read_ident(sql, pos);
    if !tok { return err_msg(""), false; }
    let ti = catalog::find_table(db.cat, sql[t0..t1]);
    if ti < 0 { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "VALUES") { return err_msg(""), false; }

    let cc = db.cat.tables[ti].col_count;
    let xmin = if db.tm.active { db.tm.current_tx_id } else { 0 };
    let saved_undo = db.tm.undo_count;
    let saved_next_rid = db.cat.tables[ti].next_row_id;
    let saved_max_pk = db.cat.tables[ti].max_int_pk;
    let saved_has_max_pk = db.cat.tables[ti].has_max_pk;
    var row_vals: sql_ast::Value[16] = [sql_ast::null_value(); 16];

    // Phase 1: parse check on first tuple opening '(' before mutating anything.
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '(' { return err_msg(""), false; }

    // Count tuples quickly by scanning whether a second tuple follows (only 1-pass needed).
    // For single-row INSERT, fast path executes directly; for multi-row INSERT, we track
    // undo/inserted rows so any failure rolls back atomically.
    var inserted: i64 = 0;
    var batch_err: u8[>..] = [];
    var had_err = false;
    var fall_back = false;

    // Temporary undo stack for auto-commit multi-row rollback (when !db.tm.active).
    var local_pages: u64[>..] = [];
    var local_slots: u64[>..] = [];

    while true {
        fp_skip_ws(sql, pos);
        if pos >= sql.len || sql[pos] != '(' {
            fall_back = inserted == 0;
            had_err = inserted > 0;
            if had_err { batch_err.append("syntax error in multi-row VALUES list"); }
            break;
        }
        pos = pos + 1;
        var tuple_ok = true;
        for c in cc {
            fp_skip_ws(sql, pos);
            if pos >= sql.len { tuple_ok = false; break; }
            let ct = db.cat.tables[ti].columns[c].col_type;
            if fp_eat_kw(sql, pos, "NULL") {
                row_vals[c].kind = sql_ast::VAL_NULL;
            } else if ct == catalog::COL_INT {
                let iv, iok = fp_read_int(sql, pos);
                if !iok { tuple_ok = false; break; }
                row_vals[c].kind = sql_ast::VAL_INT;
                row_vals[c].int_val = iv;
            } else if ct == catalog::COL_FLOAT {
                let fv, fok = fp_read_float(sql, pos);
                if !fok { tuple_ok = false; break; }
                row_vals[c].kind = sql_ast::VAL_FLOAT;
                row_vals[c].float_val = fv;
            } else if ct == catalog::COL_TEXT {
                if sql[pos] != '\'' { tuple_ok = false; break; }
                pos = pos + 1;
                let s0 = pos;
                while pos < sql.len && sql[pos] != '\'' { pos = pos + 1; }
                if pos >= sql.len { tuple_ok = false; break; }
                let slen = pos - s0;
                if slen > sql_ast::MAX_TEXT { tuple_ok = false; break; }
                // Fall back on escaped quote ''.
                if pos + 1 < sql.len && sql[pos + 1] == '\'' { tuple_ok = false; break; }
                row_vals[c].kind = sql_ast::VAL_TEXT;
                row_vals[c].text_len = catalog::copy_name(row_vals[c].text[0..sql_ast::MAX_TEXT], sql[s0..pos]);
                pos = pos + 1;
            } else if ct == catalog::COL_BOOL {
                if fp_eat_kw(sql, pos, "TRUE") {
                    row_vals[c].kind = sql_ast::VAL_BOOL;
                    row_vals[c].bool_val = true;
                } else if fp_eat_kw(sql, pos, "FALSE") {
                    row_vals[c].kind = sql_ast::VAL_BOOL;
                    row_vals[c].bool_val = false;
                } else {
                    tuple_ok = false;
                    break;
                }
            } else {
                tuple_ok = false;
                break;
            }
            fp_skip_ws(sql, pos);
            if c + 1 < cc {
                if pos >= sql.len || sql[pos] != ',' { tuple_ok = false; break; }
                pos = pos + 1;
            } else {
                if pos >= sql.len || sql[pos] != ')' { tuple_ok = false; break; }
                pos = pos + 1;
            }
        }
        if !tuple_ok {
            fall_back = inserted == 0;
            had_err = inserted > 0;
            if had_err { batch_err.append("invalid value in multi-row INSERT"); }
            break;
        }

        // Auto-assign monotonic sequence value for explicit-NULL SERIAL columns.
        for c in cc {
            if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_SERIAL) != 0 && row_vals[c].kind == sql_ast::VAL_NULL {
                row_vals[c] = sql_ast::int_value(db.cat.tables[ti].next_row_id);
            }
        }

        let cerr, cok = check_constraints(db, ti, row_vals[0..cc], -1);
        if !cok {
            // Check if trailing ON CONFLICT DO NOTHING follows (single-row fallback).
            if inserted == 0 {
                var peek = pos;
                fp_skip_ws(sql, peek);
                if fp_eat_kw(sql, peek, "ON") {
                    fall_back = true;
                    break;
                }
            }
            had_err = true;
            batch_err.append(cerr);
            break;
        }
        if db.cat.tables[ti].fk_count > 0 {
            let fkerr, fkok = fk_check_row(db, ti, row_vals[0..cc], cc);
            if !fkok {
                if inserted == 0 {
                    var peek = pos;
                    fp_skip_ws(sql, peek);
                    if fp_eat_kw(sql, peek, "ON") {
                        fall_back = true;
                        break;
                    }
                }
                had_err = true;
                batch_err.append(fkerr);
                break;
            }
        }

        if !sec_check_unique(db, ti, row_vals[0..cc], cc, -1) {
            had_err = true;
            batch_err.append("UNIQUE INDEX constraint violation");
            break;
        }
        let rid = db.cat.tables[ti].next_row_id;
        db.cat.tables[ti].next_row_id = rid + 1;
        if db.cat.tables[ti].has_max_pk {
            for c in cc {
                if (db.cat.tables[ti].columns[c].flags & catalog::FLAG_PRIMARY_KEY) != 0
                    && db.cat.tables[ti].columns[c].col_type == catalog::COL_INT
                    && row_vals[c].kind == sql_ast::VAL_INT {
                    if row_vals[c].int_val > db.cat.tables[ti].max_int_pk {
                        db.cat.tables[ti].max_int_pk = row_vals[c].int_val;
                    }
                }
            }
        }
        let tup = encode_tuple(xmin, rid, row_vals[0..cc], cc);
        let rpage, rslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
        if !hok {
            had_err = true;
            batch_err.append("failed to insert row into heap page");
            break;
        }
        let bok = btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, rid, rpage, rslot);
        if !bok {
            had_err = true;
            batch_err.append("failed to update B+Tree index");
            break;
        }
        sec_insert_all(db, ti, row_vals[0..cc], cc, rpage, rslot);
        if db.tm.active {
            tx::push_undo(db.tm, tx::UndoEntry {
                kind: tx::UNDO_INSERT,
                tbl_idx: ti,
                row_id: rid,
                new_page: rpage,
                new_slot: rslot,
                old_page: 0,
                old_slot: 0,
            });
        } else {
            local_pages.push(rpage);
            local_slots.push(rslot);
        }
        tx::log_op(db.tm, db.wm, wal::REC_INSERT, tup[0..tup.len]);
        inserted = inserted + 1;

        fp_skip_ws(sql, pos);
        if pos < sql.len && sql[pos] == ',' {
            pos = pos + 1;
            continue;
        }
        if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
        fp_skip_ws(sql, pos);
        if pos != sql.len {
            if inserted == 1 {
                // e.g. trailing ON CONFLICT DO NOTHING -> undo the 1 row and fall back cleanly.
                had_err = true;
                fall_back = true;
            } else {
                had_err = true;
                batch_err.append("unexpected trailing tokens after multi-row INSERT");
            }
        }
        break;
    }

    if had_err {
        // Atomically revert every row inserted by this failed statement.
        if db.tm.active {
            apply_undo_to(db, saved_undo);
        } else {
            for k in local_pages.len {
                mark_tuple_dead(db, local_pages[k], local_slots[k], 0);
            }
        }
        db.cat.tables[ti].next_row_id = saved_next_rid;
        db.cat.tables[ti].max_int_pk = saved_max_pk;
        db.cat.tables[ti].has_max_pk = saved_has_max_pk;
        if fall_back { return err_msg(""), false; }
        return err_msg(batch_err), true;
    }
    if fall_back {
        return err_msg(""), false;
    }

    if !db.tm.active {
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        wal::sync(db.wm);
    }
    if inserted == 1 {
        return ok_msg("INSERT 0 1", 1), true;
    }
    var msg: u8[>..] = [];
    format(msg, "INSERT 0 ", inserted);
    return ok_msg(msg, inserted), true;
}

fn try_fast_pk_select(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if !fp_eat_kw(sql, pos, "SELECT") { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos >= sql.len { return err_msg(""), false; }

    var select_all = false;
    var proj_s: i64[16] = [0; 16];
    var proj_e: i64[16] = [0; 16];
    var proj_cnt: i64 = 0;
    if sql[pos] == '*' {
        select_all = true;
        pos = pos + 1;
    } else {
        while true {
            if proj_cnt >= 16 { return err_msg(""), false; }
            let cs, ce, cok = fp_read_ident(sql, pos);
            if !cok { return err_msg(""), false; }
            proj_s[proj_cnt] = cs;
            proj_e[proj_cnt] = ce;
            proj_cnt = proj_cnt + 1;
            fp_skip_ws(sql, pos);
            if pos < sql.len && sql[pos] == ',' {
                pos = pos + 1;
                continue;
            }
            break;
        }
    }
    if !fp_eat_kw(sql, pos, "FROM") { return err_msg(""), false; }
    let t0, t1, tok = fp_read_ident(sql, pos);
    if !tok { return err_msg(""), false; }
    let ti = catalog::find_table(db.cat, sql[t0..t1]);
    if ti < 0 { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "WHERE") { return err_msg(""), false; }
    let w0, w1, wok = fp_read_ident(sql, pos);
    if !wok { return err_msg(""), false; }
    let pci = catalog::find_column(db.cat.tables[ti], sql[w0..w1]);
    if pci < 0 { return err_msg(""), false; }
    let is_pk = (db.cat.tables[ti].columns[pci].flags & catalog::FLAG_PRIMARY_KEY) != 0;
    let sec_slot = find_unique_sec_idx(db.cat.tables[ti], pci);
    let is_sec = sec_slot >= 0;
    if !is_pk && !is_sec { return err_msg(""), false; }
    let wct = db.cat.tables[ti].columns[pci].col_type;
    if wct != catalog::COL_INT && !(is_sec && wct == catalog::COL_TEXT) { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '=' { return err_msg(""), false; }
    pos = pos + 1;
    var key_val: i64 = 0;
    var key_txt_s: i64 = 0;
    var key_txt_e: i64 = 0;
    if wct == catalog::COL_INT {
        let kv, kok = fp_read_int(sql, pos);
        if !kok { return err_msg(""), false; }
        key_val = kv;
    } else {
        fp_skip_ws(sql, pos);
        if pos >= sql.len || sql[pos] != '\'' { return err_msg(""), false; }
        pos = pos + 1;
        key_txt_s = pos;
        while pos < sql.len && sql[pos] != '\'' { pos = pos + 1; }
        if pos >= sql.len || pos - key_txt_s > sql_ast::MAX_TEXT { return err_msg(""), false; }
        if pos + 1 < sql.len && sql[pos + 1] == '\'' { return err_msg(""), false; }
        key_txt_e = pos;
        pos = pos + 1;
        key_val = sec_text_hash(sql[key_txt_s..key_txt_e]);
    }
    fp_skip_ws(sql, pos);
    if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
    fp_skip_ws(sql, pos);
    if pos != sql.len { return err_msg(""), false; }

    // Resolve projected column indices.
    let cc = db.cat.tables[ti].col_count;
    var proj_idx: i64[16] = [0; 16];
    var out_cnt: i64 = 0;
    if select_all {
        for c in cc { proj_idx[c] = c; }
        out_cnt = cc;
    } else {
        for p in proj_cnt {
            let ci = catalog::find_column(db.cat.tables[ti], sql[proj_s[p]..proj_e[p]]);
            if ci < 0 { return err_msg(""), false; }
            proj_idx[p] = ci;
        }
        out_cnt = proj_cnt;
    }

    var res = ok_msg("SELECT", 0);
    res.col_count = out_cnt;
    for p in out_cnt {
        let col = db.cat.tables[ti].columns[proj_idx[p]];
        res.col_names[p].len = catalog::copy_name(res.col_names[p].data[0..64], col.name[0..col.name_len]);
        res.col_types[p] = col.col_type;
    }

    let idx_root_lookup = if is_pk { db.cat.tables[ti].index_root_page } else { db.cat.tables[ti].sec_idxs[sec_slot].root_page };
    let rp, rs, found = btree::search(db.bp, db.dm, idx_root_lookup, key_val);
    if !found {
        return res, false; // let slow path confirm (in case row_id != pk_val)
    }
    let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
    if !fok { return res, false; }
    let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
    var matched = false;
    var out_row = empty_row(0);
    if rok {
        let row, dok = decode_tuple_snap(raw, db.cat.tables[ti], db.read_snapshot_tx);
        let key_ok = if wct == catalog::COL_INT {
            dok && row.values[pci].kind == sql_ast::VAL_INT && row.values[pci].int_val == key_val
        } else {
            dok && row.values[pci].kind == sql_ast::VAL_TEXT && catalog::str_eq(row.values[pci].text[0..row.values[pci].text_len], sql[key_txt_s..key_txt_e])
        };
        if key_ok {
            out_row.row_id = row.row_id;
            out_row.val_count = out_cnt;
            for p in out_cnt { out_row.values[p] = row.values[proj_idx[p]]; }
            matched = true;
        }
    }
    buffer::unpin_page(db.bp, f, false);
    if !matched {
        // Distinguish MVCC-hidden / deleted PK from row_id != pk_val cleanly.
        return res, false;
    }
    res.rows.push(out_row);
    res.affected = 1;
    return res, true;
}

// Zero-allocation single-table aggregate fast path (no WHERE/GROUP BY/JOIN).
// Reads ONLY the target column bytes directly from the slotted page buffer —
// eliminates ~4.5 KB Row struct allocation per tuple and 38 KB Statement struct.
fn try_fast_agg(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if !fp_eat_kw(sql, pos, "SELECT") { return err_msg(""), false; }

    var agg_kind: u8 = sql_ast::AGG_NONE;
    if fp_eat_kw(sql, pos, "COUNT") { agg_kind = sql_ast::AGG_COUNT_STAR; }
    else if fp_eat_kw(sql, pos, "SUM") { agg_kind = sql_ast::AGG_SUM; }
    else if fp_eat_kw(sql, pos, "AVG") { agg_kind = sql_ast::AGG_AVG; }
    else if fp_eat_kw(sql, pos, "MIN") { agg_kind = sql_ast::AGG_MIN; }
    else if fp_eat_kw(sql, pos, "MAX") { agg_kind = sql_ast::AGG_MAX; }
    else { return err_msg(""), false; }

    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '(' { return err_msg(""), false; }
    pos = pos + 1;
    fp_skip_ws(sql, pos);
    var col_idx: i64 = -1;
    var c0: i64 = 0;
    var c1: i64 = 0;
    if agg_kind == sql_ast::AGG_COUNT_STAR && pos < sql.len && sql[pos] == '*' {
        pos = pos + 1;
    } else if agg_kind == sql_ast::AGG_COUNT_STAR {
        return err_msg(""), false; // COUNT(col) falls back to full path
    } else {
        var cok = false;
        c0, c1, cok = fp_read_ident(sql, pos);
        if !cok { return err_msg(""), false; }
    }
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != ')' { return err_msg(""), false; }
    pos = pos + 1;
    if !fp_eat_kw(sql, pos, "FROM") { return err_msg(""), false; }
    let t0, t1, tok = fp_read_ident(sql, pos);
    if !tok { return err_msg(""), false; }
    let ti = catalog::find_table(db.cat, sql[t0..t1]);
    if ti < 0 { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
    fp_skip_ws(sql, pos);
    if pos != sql.len { return err_msg(""), false; }

    if agg_kind != sql_ast::AGG_COUNT_STAR {
        col_idx = catalog::find_column(db.cat.tables[ti], sql[c0..c1]);
        if col_idx < 0 || db.cat.tables[ti].columns[col_idx].col_type != catalog::COL_INT {
            return err_msg(""), false;
        }
    }

    var cnt: i64 = 0;
    var sum: i64 = 0;
    var mn: i64 = 0;
    var mx: i64 = 0;
    var has_val = false;
    let snap_tx = db.read_snapshot_tx;

    var cur = db.cat.tables[ti].index_root_page;
    // Descend to leftmost B+Tree leaf.
    for _ in 64 {
        if cur == 0 { break; }
        let f, ok = buffer::fetch_page(db.bp, db.dm, cur);
        if !ok { return err_msg(""), false; }
        let leaf = btree::is_leaf(buffer::frame_slice(db.bp, f));
        if leaf {
            buffer::unpin_page(db.bp, f, false);
            break;
        }
        let nxt = btree::get_link(buffer::frame_slice(db.bp, f));
        buffer::unpin_page(db.bp, f, false);
        cur = nxt;
    }

    // Walk leaf sibling chain directly without building keys/pages/slots vectors.
    while cur != 0 {
        let lf, lok = buffer::fetch_page(db.bp, db.dm, cur);
        if !lok { break; }
        let n = btree::get_count(buffer::frame_slice(db.bp, lf));
        for i in n {
            let rp = btree::leaf_page(buffer::frame_slice(db.bp, lf), i);
            let rs = btree::leaf_slot(buffer::frame_slice(db.bp, lf), i);
            let hf, hok = buffer::fetch_page(db.bp, db.dm, rp);
            if !hok { continue; }
            let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, hf), rs as i64);
            if rok && raw.len >= TUP_HDR_SIZE {
                let alive = raw[0];
                var vis = false;
                if snap_tx == 0 {
                    vis = alive == 1;
                } else {
                    let xmin = codec::get_u64le(raw, 1);
                    let xmax = codec::get_u64le(raw, 9);
                    vis = if alive == 1 { xmin != snap_tx } else { xmax == snap_tx && xmin != snap_tx };
                }
                if vis {
                    if agg_kind == sql_ast::AGG_COUNT_STAR {
                        cnt = cnt + 1;
                    } else {
                        // Skip directly to target column without copying any bytes or building Row!
                        var tp: i64 = TUP_HDR_SIZE;
                        var found_col = false;
                        var col_val: i64 = 0;
                        for ci in col_idx + 1 {
                            if tp >= raw.len { break; }
                            let tag = raw[tp];
                            tp = tp + 1;
                            if tag == sql_ast::VAL_NULL {
                                if ci == col_idx { break; }
                            } else if tag == sql_ast::VAL_INT {
                                if tp + 8 > raw.len { break; }
                                if ci == col_idx {
                                    col_val = codec::get_u64le(raw, tp) as! i64;
                                    found_col = true;
                                }
                                tp = tp + 8;
                            } else if tag == sql_ast::VAL_FLOAT {
                                if tp + 8 > raw.len { break; }
                                tp = tp + 8;
                            } else if tag == sql_ast::VAL_BOOL {
                                if tp + 1 > raw.len { break; }
                                tp = tp + 1;
                            } else {
                                if tp + 4 > raw.len { break; }
                                let sl = codec::get_u32le(raw, tp) as i64;
                                tp = tp + 4 + sl;
                            }
                        }
                        if found_col {
                            cnt = cnt + 1;
                            sum = sum + col_val;
                            if !has_val || col_val < mn { mn = col_val; }
                            if !has_val || col_val > mx { mx = col_val; }
                            has_val = true;
                        }
                    }
                }
            }
            buffer::unpin_page(db.bp, hf, false);
        }
        let nxt_leaf = btree::get_link(buffer::frame_slice(db.bp, lf));
        buffer::unpin_page(db.bp, lf, false);
        cur = nxt_leaf;
    }

    var res = ok_msg("SELECT", 1);
    res.col_count = 1;
    res.col_types[0] = catalog::COL_INT;
    let lbl = agg_col_label(agg_kind);
    res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], lbl);
    var out_row = empty_row(0);
    out_row.val_count = 1;
    if agg_kind == sql_ast::AGG_COUNT_STAR {
        out_row.values[0] = sql_ast::int_value(cnt);
    } else if !has_val {
        out_row.values[0] = sql_ast::null_value();
    } else if agg_kind == sql_ast::AGG_SUM {
        out_row.values[0] = sql_ast::int_value(sum);
    } else if agg_kind == sql_ast::AGG_AVG {
        out_row.values[0] = sql_ast::int_value(sum / cnt);
    } else if agg_kind == sql_ast::AGG_MIN {
        out_row.values[0] = sql_ast::int_value(mn);
    } else {
        out_row.values[0] = sql_ast::int_value(mx);
    }
    res.rows.push(out_row);
    return res, true;
}

// Fast O(log N) single-row DELETE by INT PRIMARY KEY (bypasses 38 KB Statement & full scan).
fn try_fast_pk_delete(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if !fp_eat_kw(sql, pos, "DELETE") { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "FROM") { return err_msg(""), false; }
    let t0, t1, tok = fp_read_ident(sql, pos);
    if !tok { return err_msg(""), false; }
    let ti = catalog::find_table(db.cat, sql[t0..t1]);
    if ti < 0 { return err_msg(""), false; }
    if table_has_incoming_fk(db, ti) { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "WHERE") { return err_msg(""), false; }
    let w0, w1, wok = fp_read_ident(sql, pos);
    if !wok { return err_msg(""), false; }
    let pci = catalog::find_column(db.cat.tables[ti], sql[w0..w1]);
    if pci < 0 { return err_msg(""), false; }
    let is_pk = (db.cat.tables[ti].columns[pci].flags & catalog::FLAG_PRIMARY_KEY) != 0;
    let sec_slot = find_unique_sec_idx(db.cat.tables[ti], pci);
    let is_sec = sec_slot >= 0;
    if !is_pk && !is_sec { return err_msg(""), false; }
    if db.cat.tables[ti].columns[pci].col_type != catalog::COL_INT { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '=' { return err_msg(""), false; }
    pos = pos + 1;
    let key_val, kok = fp_read_int(sql, pos);
    if !kok { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
    fp_skip_ws(sql, pos);
    if pos != sql.len { return err_msg(""), false; }

    let idx_root_lookup = if is_pk { db.cat.tables[ti].index_root_page } else { db.cat.tables[ti].sec_idxs[sec_slot].root_page };
    let rp, rs, found = btree::search(db.bp, db.dm, idx_root_lookup, key_val);
    if !found { return err_msg(""), false; }
    let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
    if !fok { return err_msg(""), false; }
    let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
    var matched = false;
    var row_id: i64 = 0;
    if rok {
        let row, dok = decode_tuple(raw, db.cat.tables[ti]);
        if dok && row.values[pci].kind == sql_ast::VAL_INT && row.values[pci].int_val == key_val {
            matched = true;
            row_id = row.row_id;
        }
    }
    buffer::unpin_page(db.bp, f, false);
    if !matched { return err_msg(""), false; }

    let tid = if db.tm.active { db.tm.current_tx_id } else { 0 };
    mark_tuple_dead(db, rp, rs, tid);
    tx::push_undo(db.tm, tx::UndoEntry {
        kind: tx::UNDO_DELETE,
        tbl_idx: ti,
        row_id: row_id,
        new_page: 0,
        new_slot: 0,
        old_page: rp,
        old_slot: rs,
    });
    var empty_p: u8[0] = [];
    tx::log_op(db.tm, db.wm, wal::REC_DELETE, empty_p[0..0]);
    if !db.tm.active {
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        wal::sync(db.wm);
    }
    return ok_msg("DELETE 1", 1), true;
}

// Fast O(log N) single-column UPDATE by INT PRIMARY KEY on non-UNIQUE/non-PK column.
// Falls back cleanly to full sql_parser::parse() for PK/UNIQUE mutations or multi-column SET.
fn try_fast_pk_update(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if !fp_eat_kw(sql, pos, "UPDATE") { return err_msg(""), false; }
    let t0, t1, tok = fp_read_ident(sql, pos);
    if !tok { return err_msg(""), false; }
    let ti = catalog::find_table(db.cat, sql[t0..t1]);
    if ti < 0 { return err_msg(""), false; }
    if db.cat.tables[ti].fk_count > 0 || table_has_incoming_fk(db, ti) { return err_msg(""), false; }
    if !fp_eat_kw(sql, pos, "SET") { return err_msg(""), false; }
    let s0, s1, sok = fp_read_ident(sql, pos);
    if !sok { return err_msg(""), false; }
    let sci = catalog::find_column(db.cat.tables[ti], sql[s0..s1]);
    if sci < 0 { return err_msg(""), false; }
    let sflags = db.cat.tables[ti].columns[sci].flags;
    if (sflags & (catalog::FLAG_PRIMARY_KEY | catalog::FLAG_UNIQUE)) != 0 {
        return err_msg(""), false; // let full validator handle PK/UNIQUE checks
    }
    if find_unique_sec_idx(db.cat.tables[ti], sci) >= 0 {
        return err_msg(""), false; // let full validator enforce UNIQUE INDEX checks
    }
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '=' { return err_msg(""), false; }
    pos = pos + 1;
    fp_skip_ws(sql, pos);
    if pos >= sql.len { return err_msg(""), false; }

    var new_val = sql_ast::null_value();
    let ct = db.cat.tables[ti].columns[sci].col_type;
    if fp_eat_kw(sql, pos, "NULL") {
        if (sflags & catalog::FLAG_NOT_NULL) != 0 {
            return err_msg("NOT NULL constraint violation"), true;
        }
        new_val.kind = sql_ast::VAL_NULL;
    } else if ct == catalog::COL_INT {
        let iv, iok = fp_read_int(sql, pos);
        if !iok { return err_msg(""), false; }
        new_val.kind = sql_ast::VAL_INT;
        new_val.int_val = iv;
    } else if ct == catalog::COL_FLOAT {
        let fv, fok = fp_read_float(sql, pos);
        if !fok { return err_msg(""), false; }
        new_val.kind = sql_ast::VAL_FLOAT;
        new_val.float_val = fv;
    } else if ct == catalog::COL_TEXT {
        if sql[pos] != '\'' { return err_msg(""), false; }
        pos = pos + 1;
        let q0 = pos;
        while pos < sql.len && sql[pos] != '\'' { pos = pos + 1; }
        if pos >= sql.len || pos - q0 > sql_ast::MAX_TEXT { return err_msg(""), false; }
        if pos + 1 < sql.len && sql[pos + 1] == '\'' { return err_msg(""), false; }
        new_val.kind = sql_ast::VAL_TEXT;
        new_val.text_len = catalog::copy_name(new_val.text[0..sql_ast::MAX_TEXT], sql[q0..pos]);
        pos = pos + 1;
    } else if ct == catalog::COL_BOOL {
        if fp_eat_kw(sql, pos, "TRUE") {
            new_val.kind = sql_ast::VAL_BOOL;
            new_val.bool_val = true;
        } else if fp_eat_kw(sql, pos, "FALSE") {
            new_val.kind = sql_ast::VAL_BOOL;
            new_val.bool_val = false;
        } else {
            return err_msg(""), false;
        }
    } else {
        return err_msg(""), false;
    }

    if !fp_eat_kw(sql, pos, "WHERE") { return err_msg(""), false; }
    let w0, w1, wok = fp_read_ident(sql, pos);
    if !wok { return err_msg(""), false; }
    let pci = catalog::find_column(db.cat.tables[ti], sql[w0..w1]);
    if pci < 0 { return err_msg(""), false; }
    let is_pk = (db.cat.tables[ti].columns[pci].flags & catalog::FLAG_PRIMARY_KEY) != 0;
    let sec_slot = find_unique_sec_idx(db.cat.tables[ti], pci);
    let is_sec = sec_slot >= 0;
    if !is_pk && !is_sec { return err_msg(""), false; }
    if db.cat.tables[ti].columns[pci].col_type != catalog::COL_INT { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos >= sql.len || sql[pos] != '=' { return err_msg(""), false; }
    pos = pos + 1;
    let key_val, kok = fp_read_int(sql, pos);
    if !kok { return err_msg(""), false; }
    fp_skip_ws(sql, pos);
    if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
    fp_skip_ws(sql, pos);
    if pos != sql.len { return err_msg(""), false; }

    let idx_root_lookup = if is_pk { db.cat.tables[ti].index_root_page } else { db.cat.tables[ti].sec_idxs[sec_slot].root_page };
    let rp, rs, found = btree::search(db.bp, db.dm, idx_root_lookup, key_val);
    if !found { return err_msg(""), false; }
    let f, fok = buffer::fetch_page(db.bp, db.dm, rp);
    if !fok { return err_msg(""), false; }
    let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, f), rs as i64);
    var matched = false;
    var row = empty_row(0);
    if rok {
        var dok = false;
        row, dok = decode_tuple(raw, db.cat.tables[ti]);
        if dok && row.values[pci].kind == sql_ast::VAL_INT && row.values[pci].int_val == key_val {
            matched = true;
        }
    }
    buffer::unpin_page(db.bp, f, false);
    if !matched { return err_msg(""), false; }

    let tid = if db.tm.active { db.tm.current_tx_id } else { 0 };
    row.values[sci] = new_val;
    let tup = encode_tuple(tid, row.row_id, row.values[0..row.val_count], row.val_count);
    mark_tuple_dead(db, rp, rs, tid);
    let npage, nslot, hok = insert_row_heap(db, ti, tup[0..tup.len]);
    if !hok { return err_msg("failed to insert updated tuple"), true; }
    btree::insert(db.bp, db.dm, db.cat.tables[ti].index_root_page, row.row_id, npage, nslot);
    sec_insert_all(db, ti, row.values[0..row.val_count], row.val_count, npage, nslot);
    tx::push_undo(db.tm, tx::UndoEntry {
        kind: tx::UNDO_UPDATE,
        tbl_idx: ti,
        row_id: row.row_id,
        new_page: npage,
        new_slot: nslot,
        old_page: rp,
        old_slot: rs,
    });
    tx::log_op(db.tm, db.wm, wal::REC_UPDATE, tup[0..tup.len]);
    if !db.tm.active {
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        wal::sync(db.wm);
    }
    return ok_msg("UPDATE 1", 1), true;
}

fn fp_contains_ci(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 || needle.len > hay.len { return false; }
    var i: i64 = 0;
    while i + needle.len <= hay.len {
        var ok_m = true;
        for j in needle.len {
            var a = hay[i + j];
            if a >= 'a' && a <= 'z' { a = a - 32; }
            var b = needle[j];
            if b >= 'a' && b <= 'z' { b = b - 32; }
            if a != b { ok_m = false; break; }
        }
        if ok_m { return true; }
        i = i + 1;
    }
    return false;
}

fn single_text_res(col_name: const u8[:], val: const u8[:]) -> QueryResult {
    var res = ok_msg("SELECT 1", 1);
    res.col_count = 1;
    res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], col_name);
    res.col_types[0] = catalog::COL_TEXT;
    var r = empty_row(1);
    var v = sql_ast::empty_value();
    v.kind = sql_ast::VAL_TEXT;
    v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], val);
    r.values[0] = v;
    r.val_count = 1;
    res.rows.push(r);
    return res;
}

// Lightweight compatibility handler for standard PostgreSQL drivers, ORMs,
// connection pools (PgBouncer/psycopg/pgx/Prisma/DBeaver), and psql introspection.
fn try_pg_compat(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if fp_eat_kw(sql, pos, "RESET") {
        return ok_msg("RESET", 0), true;
    }
    if fp_eat_kw(sql, pos, "ANALYZE") {
        var target_ti: i64 = -1;
        fp_skip_ws(sql, pos);
        if pos < sql.len && sql[pos] != ';' {
            let t0, t1, tok = fp_read_ident(sql, pos);
            if !tok { return err_msg("expected table name or ';' after ANALYZE"), true; }
            target_ti = catalog::find_table(db.cat, sql[t0..t1]);
            if target_ti < 0 { return err_msg("table not found"), true; }
        }
        var res = ok_msg("ANALYZE", 0);
        res.col_count = 4;
        res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "table_name");
        res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "live_rows");
        res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "dead_rows");
        res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "index_root_page");
        res.col_types[0] = catalog::COL_TEXT;
        res.col_types[1] = catalog::COL_INT;
        res.col_types[2] = catalog::COL_INT;
        res.col_types[3] = catalog::COL_INT;
        for ti in db.cat.table_count {
            if db.cat.tables[ti].dropped { continue; }
            if target_ti >= 0 && ti != target_ti { continue; }
            var live_cnt: i64 = 0;
            var dead_cnt: i64 = 0;
            var cur = db.cat.tables[ti].index_root_page;
            for _ in 64 {
                if cur == 0 { break; }
                let f, ok = buffer::fetch_page(db.bp, db.dm, cur);
                if !ok { break; }
                let leaf = btree::is_leaf(buffer::frame_slice(db.bp, f));
                if leaf { buffer::unpin_page(db.bp, f, false); break; }
                let nxt = btree::get_link(buffer::frame_slice(db.bp, f));
                buffer::unpin_page(db.bp, f, false);
                cur = nxt;
            }
            while cur != 0 {
                let lf, lok = buffer::fetch_page(db.bp, db.dm, cur);
                if !lok { break; }
                let n = btree::get_count(buffer::frame_slice(db.bp, lf));
                for i in n {
                    let rp = btree::leaf_page(buffer::frame_slice(db.bp, lf), i);
                    let rs = btree::leaf_slot(buffer::frame_slice(db.bp, lf), i);
                    let hf, hok = buffer::fetch_page(db.bp, db.dm, rp);
                    if !hok { continue; }
                    let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, hf), rs as i64);
                    if rok && raw.len >= TUP_HDR_SIZE {
                        if raw[0] == 1 { live_cnt = live_cnt + 1; }
                        else { dead_cnt = dead_cnt + 1; }
                    }
                    buffer::unpin_page(db.bp, hf, false);
                }
                let nxt_leaf = btree::get_link(buffer::frame_slice(db.bp, lf));
                buffer::unpin_page(db.bp, lf, false);
                cur = nxt_leaf;
            }
            var r = empty_row(ti);
            var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
            v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], db.cat.tables[ti].name[0..db.cat.tables[ti].name_len]);
            var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_INT; v1.int_val = live_cnt;
            var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_INT; v2.int_val = dead_cnt;
            var v3 = sql_ast::empty_value(); v3.kind = sql_ast::VAL_INT; v3.int_val = db.cat.tables[ti].index_root_page as! i64;
            r.values[0] = v0; r.values[1] = v1; r.values[2] = v2; r.values[3] = v3;
            r.val_count = 4;
            res.rows.push(r);
        }
        res.affected = res.rows.len;
        return res, true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "DISCARD") {
        return ok_msg("DISCARD ALL", 0), true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "DUMP") {
        // Logical SQL backup: emits re-runnable CREATE TABLE + INSERT statements.
        var target_ti: i64 = -1;
        fp_skip_ws(sql, pos);
        if pos < sql.len && sql[pos] != ';' {
            let t0, t1, tok = fp_read_ident(sql, pos);
            if !tok { return err_msg("expected table name or ';' after DUMP"), true; }
            target_ti = catalog::find_table(db.cat, sql[t0..t1]);
            if target_ti < 0 { return err_msg("table not found"), true; }
        }
        var res = ok_msg("DUMP", 0);
        res.col_count = 1;
        res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "sql");
        res.col_types[0] = catalog::COL_TEXT;
        for ti in db.cat.table_count {
            if db.cat.tables[ti].dropped { continue; }
            if target_ti >= 0 && ti != target_ti { continue; }
            var ddl: u8[>..] = [];
            ddl.append("CREATE TABLE ");
            ddl.append(db.cat.tables[ti].name[0..db.cat.tables[ti].name_len]);
            ddl.append(" (");
            for c in db.cat.tables[ti].col_count {
                if c > 0 { ddl.append(", "); }
                let col = db.cat.tables[ti].columns[c];
                ddl.append(col.name[0..col.name_len]);
                ddl.push(' ');
                if (col.flags & catalog::FLAG_SERIAL) != 0 {
                    ddl.append("SERIAL");
                } else {
                    ddl.append(catalog::type_name(col.col_type));
                }
                if (col.flags & catalog::FLAG_PRIMARY_KEY) != 0 { ddl.append(" PRIMARY KEY"); }
                else {
                    if (col.flags & catalog::FLAG_UNIQUE) != 0 { ddl.append(" UNIQUE"); }
                    if (col.flags & catalog::FLAG_NOT_NULL) != 0 { ddl.append(" NOT NULL"); }
                }
                for di in db.cat.tables[ti].default_count {
                    let df = db.cat.tables[ti].defaults[di];
                    if df.col_idx == c {
                        ddl.append(" DEFAULT ");
                        if df.kind == sql_ast::VAL_INT { format(ddl, df.int_val); }
                        else if df.kind == sql_ast::VAL_FLOAT { format(ddl, df.float_val); }
                        else if df.kind == sql_ast::VAL_BOOL { ddl.append(if df.bool_val { "TRUE" } else { "FALSE" }); }
                        else if df.kind == sql_ast::VAL_NULL { ddl.append("NULL"); }
                        else if df.kind == sql_ast::VAL_TEXT {
                            ddl.push('\'');
                            for k in df.text_len {
                                if df.text[k] == '\'' { ddl.push('\''); }
                                ddl.push(df.text[k]);
                            }
                            ddl.push('\'');
                        }
                    }
                }
                for fk_i in db.cat.tables[ti].fk_count {
                    let fk = db.cat.tables[ti].fks[fk_i];
                    if fk.col_idx == c && fk.ref_tbl_idx >= 0 && fk.ref_tbl_idx < db.cat.table_count && !db.cat.tables[fk.ref_tbl_idx].dropped {
                        ddl.append(" REFERENCES ");
                        ddl.append(db.cat.tables[fk.ref_tbl_idx].name[0..db.cat.tables[fk.ref_tbl_idx].name_len]);
                        ddl.push('(');
                        let rc = db.cat.tables[fk.ref_tbl_idx].columns[fk.ref_col_idx];
                        ddl.append(rc.name[0..rc.name_len]);
                        ddl.push(')');
                        if fk.on_delete == catalog::FK_ON_DELETE_CASCADE {
                            ddl.append(" ON DELETE CASCADE");
                        }
                    }
                }
            }
            ddl.append(");");
            var dr = empty_row(0);
            dr.values[0].kind = sql_ast::VAL_TEXT;
            dr.values[0].text_len = catalog::copy_name(dr.values[0].text[0..sql_ast::MAX_TEXT], ddl[0..ddl.len]);
            dr.val_count = 1;
            res.rows.push(dr);

            let rows = load_table_rows(db, ti);
            for ri in rows.len {
                var ins: u8[>..] = [];
                ins.append("INSERT INTO ");
                ins.append(db.cat.tables[ti].name[0..db.cat.tables[ti].name_len]);
                ins.append(" VALUES (");
                for c in db.cat.tables[ti].col_count {
                    if c > 0 { ins.append(", "); }
                    let v = rows[ri].values[c];
                    if v.kind == sql_ast::VAL_NULL {
                        ins.append("NULL");
                    } else if v.kind == sql_ast::VAL_INT {
                        format(ins, v.int_val);
                    } else if v.kind == sql_ast::VAL_FLOAT {
                        format(ins, v.float_val);
                    } else if v.kind == sql_ast::VAL_BOOL {
                        ins.append(if v.bool_val { "TRUE" } else { "FALSE" });
                    } else {
                        ins.push('\'');
                        for k in v.text_len {
                            if v.text[k] == '\'' { ins.push('\''); }
                            ins.push(v.text[k]);
                        }
                        ins.push('\'');
                    }
                }
                ins.append(");");
                var ir = empty_row(rows[ri].row_id);
                ir.values[0].kind = sql_ast::VAL_TEXT;
                ir.values[0].text_len = catalog::copy_name(ir.values[0].text[0..sql_ast::MAX_TEXT], ins[0..ins.len]);
                ir.val_count = 1;
                res.rows.push(ir);
            }
        }
        res.affected = res.rows.len;
        return res, true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "SHOW") {
        if fp_eat_kw(sql, pos, "SERVER_VERSION") {
            return single_text_res("server_version", "16.0 (LlamaDB 0.1.5.0)"), true;
        }
        if fp_eat_kw(sql, pos, "SERVER_ENCODING") {
            return single_text_res("server_encoding", "UTF8"), true;
        }
        if fp_eat_kw(sql, pos, "CLIENT_ENCODING") {
            return single_text_res("client_encoding", "UTF8"), true;
        }
        if fp_eat_kw(sql, pos, "TRANSACTION_ISOLATION") {
            return single_text_res("transaction_isolation", "read committed"), true;
        }
        if fp_eat_kw(sql, pos, "SEARCH_PATH") {
            return single_text_res("search_path", "public"), true;
        }
        if fp_eat_kw(sql, pos, "STANDARD_CONFORMING_STRINGS") {
            return single_text_res("standard_conforming_strings", "on"), true;
        }
        if fp_eat_kw(sql, pos, "ALL") {
            var res = ok_msg("SHOW ALL", 0);
            res.col_count = 2;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "name");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "setting");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            push_stat_row(res, 0, "server_version", "16.0 (LlamaDB 0.1.5.0)");
            push_stat_row(res, 1, "server_encoding", "UTF8");
            push_stat_row(res, 2, "client_encoding", "UTF8");
            push_stat_row(res, 3, "transaction_isolation", "read committed");
            push_stat_row(res, 4, "data_checksums", "on (CRC32C Castagnoli)");
            push_stat_row(res, 5, "block_size", "8192");
            push_stat_row(res, 6, "shared_buffers", "512kB (64 frames)");
            push_stat_row(res, 7, "wal_buffers", "16kB");
            push_stat_row(res, 8, "max_connections", "32");
            push_stat_row(res, 9, "btree_fanout", "300");
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_eat_kw(sql, pos, "INDEXES") {
            var res = ok_msg("SHOW INDEXES", 0);
            res.col_count = 4;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "table_name");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "index_name");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "index_type");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "root_page");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            res.col_types[2] = catalog::COL_TEXT;
            res.col_types[3] = catalog::COL_INT;
            for i in db.cat.table_count {
                if db.cat.tables[i].dropped { continue; }
                var r = empty_row(i);
                var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                var iname: u8[>..] = [];
                iname.append(db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                iname.append("_pkey");
                var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
                v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], iname[0..iname.len]);
                var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
                v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], "btree (300-way)");
                var v3 = sql_ast::empty_value(); v3.kind = sql_ast::VAL_INT;
                v3.int_val = db.cat.tables[i].index_root_page as! i64;
                r.values[0] = v0; r.values[1] = v1; r.values[2] = v2; r.values[3] = v3;
                r.val_count = 4;
                res.rows.push(r);
                for si in db.cat.tables[i].sec_idx_count {
                    let sidx = db.cat.tables[i].sec_idxs[si];
                    if sidx.root_page != 0 && sidx.col >= 0 {
                        var sr = empty_row(i);
                        var sv0 = sql_ast::empty_value(); sv0.kind = sql_ast::VAL_TEXT;
                        sv0.text_len = catalog::copy_name(sv0.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                        var sv1 = sql_ast::empty_value(); sv1.kind = sql_ast::VAL_TEXT;
                        sv1.text_len = catalog::copy_name(sv1.text[0..sql_ast::MAX_TEXT], sidx.name[0..sidx.name_len]);
                        var sv2 = sql_ast::empty_value(); sv2.kind = sql_ast::VAL_TEXT;
                        let is_txt_idx = db.cat.tables[i].columns[sidx.col].col_type == catalog::COL_TEXT;
                        let lbl = if sidx.unique {
                            if is_txt_idx { "unique btree (text hash)" } else { "unique btree (300-way)" }
                        } else {
                            if is_txt_idx { "btree (text hash)" } else { "btree (300-way)" }
                        };
                        sv2.text_len = catalog::copy_name(sv2.text[0..sql_ast::MAX_TEXT], lbl);
                        var sv3 = sql_ast::int_value(sidx.root_page as! i64);
                        sr.values[0] = sv0; sr.values[1] = sv1; sr.values[2] = sv2; sr.values[3] = sv3;
                        sr.val_count = 4;
                        res.rows.push(sr);
                    }
                }
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_eat_kw(sql, pos, "ROLES") {
            var res = ok_msg("SHOW ROLES", 0);
            res.col_count = 5;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "role_name");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "superuser");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "can_login");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "global_privs");
            res.col_names[4].len = catalog::copy_name(res.col_names[4].data[0..64], "scram_verifier");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_BOOL;
            res.col_types[2] = catalog::COL_BOOL;
            res.col_types[3] = catalog::COL_INT;
            res.col_types[4] = catalog::COL_BOOL;
            var br = empty_row(0);
            br.values[0] = sql_ast::empty_value(); br.values[0].kind = sql_ast::VAL_TEXT;
            br.values[0].text_len = catalog::copy_name(br.values[0].text[0..sql_ast::MAX_TEXT], "llamadb");
            br.values[1] = sql_ast::bool_value(true);
            br.values[2] = sql_ast::bool_value(true);
            br.values[3] = sql_ast::int_value(catalog::PRIV_ALL);
            br.values[4] = sql_ast::bool_value(false);
            br.val_count = 5;
            res.rows.push(br);
            for ri in db.cat.role_count {
                let rl = db.cat.roles[ri];
                var rr = empty_row(ri + 1);
                rr.values[0] = sql_ast::empty_value(); rr.values[0].kind = sql_ast::VAL_TEXT;
                rr.values[0].text_len = catalog::copy_name(rr.values[0].text[0..sql_ast::MAX_TEXT], rl.name[0..rl.name_len]);
                rr.values[1] = sql_ast::bool_value(rl.is_superuser);
                rr.values[2] = sql_ast::bool_value(rl.can_login);
                rr.values[3] = sql_ast::int_value(rl.privs);
                rr.values[4] = sql_ast::bool_value(rl.has_verifier);
                rr.val_count = 5;
                res.rows.push(rr);
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_eat_kw(sql, pos, "FOREIGN") && fp_eat_kw(sql, pos, "KEYS") {
            var res = ok_msg("SHOW FOREIGN KEYS", 0);
            res.col_count = 5;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "child_table");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "child_col");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "parent_table");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "parent_col");
            res.col_names[4].len = catalog::copy_name(res.col_names[4].data[0..64], "on_delete");
            for c in 5 { res.col_types[c] = catalog::COL_TEXT; }
            for ti in db.cat.table_count {
                if db.cat.tables[ti].dropped { continue; }
                for k in db.cat.tables[ti].fk_count {
                    let fk = db.cat.tables[ti].fks[k];
                    if fk.ref_tbl_idx < 0 || fk.ref_tbl_idx >= db.cat.table_count || db.cat.tables[fk.ref_tbl_idx].dropped { continue; }
                    var fr = empty_row(res.rows.len);
                    var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                    v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], db.cat.tables[ti].name[0..db.cat.tables[ti].name_len]);
                    var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
                    let cc_def = db.cat.tables[ti].columns[fk.col_idx];
                    v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], cc_def.name[0..cc_def.name_len]);
                    var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
                    v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], db.cat.tables[fk.ref_tbl_idx].name[0..db.cat.tables[fk.ref_tbl_idx].name_len]);
                    var v3 = sql_ast::empty_value(); v3.kind = sql_ast::VAL_TEXT;
                    let pc_def = db.cat.tables[fk.ref_tbl_idx].columns[fk.ref_col_idx];
                    v3.text_len = catalog::copy_name(v3.text[0..sql_ast::MAX_TEXT], pc_def.name[0..pc_def.name_len]);
                    var v4 = sql_ast::empty_value(); v4.kind = sql_ast::VAL_TEXT;
                    let act = if fk.on_delete == catalog::FK_ON_DELETE_CASCADE { "CASCADE" } else { "RESTRICT" };
                    v4.text_len = catalog::copy_name(v4.text[0..sql_ast::MAX_TEXT], act);
                    fr.values[0] = v0; fr.values[1] = v1; fr.values[2] = v2; fr.values[3] = v3; fr.values[4] = v4;
                    fr.val_count = 5;
                    res.rows.push(fr);
                }
            }
            res.affected = res.rows.len;
            return res, true;
        }
        return err_msg(""), false;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "SELECT") {
        if fp_eat_kw(sql, pos, "CURRENT_DATABASE") {
            fp_skip_ws(sql, pos);
            if pos + 2 <= sql.len && sql[pos] == '(' && sql[pos + 1] == ')' {
                return single_text_res("current_database", "llamadb"), true;
            }
        }
        pos = 0;
        fp_eat_kw(sql, pos, "SELECT");
        if fp_eat_kw(sql, pos, "CURRENT_SCHEMA") {
            fp_skip_ws(sql, pos);
            if pos + 2 <= sql.len && sql[pos] == '(' && sql[pos + 1] == ')' {
                return single_text_res("current_schema", "public"), true;
            }
        }
        pos = 0;
        fp_eat_kw(sql, pos, "SELECT");
        if fp_eat_kw(sql, pos, "CURRENT_USER") {
            return single_text_res("current_user", "llamadb"), true;
        }
        if fp_contains_ci(sql, "PG_STAT_USER_TABLES") {
            var res = ok_msg("SELECT", 0);
            res.col_count = 5;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "relname");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "n_live_tup");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "n_dead_tup");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "n_indexes");
            res.col_names[4].len = catalog::copy_name(res.col_names[4].data[0..64], "n_fks");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_INT;
            res.col_types[2] = catalog::COL_INT;
            res.col_types[3] = catalog::COL_INT;
            res.col_types[4] = catalog::COL_INT;
            for ti in db.cat.table_count {
                if db.cat.tables[ti].dropped { continue; }
                var ks: i64[>..] = [];
                var ps: u64[>..] = [];
                var ss: u64[>..] = [];
                btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, ks, ps, ss);
                let live_rows = load_table_rows(db, ti);
                let dead_n = if ks.len > live_rows.len { ks.len - live_rows.len } else { 0 };
                var sr = empty_row(ti);
                var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], db.cat.tables[ti].name[0..db.cat.tables[ti].name_len]);
                sr.values[0] = v0;
                sr.values[1] = sql_ast::int_value(live_rows.len);
                sr.values[2] = sql_ast::int_value(dead_n);
                sr.values[3] = sql_ast::int_value(1 + db.cat.tables[ti].sec_idx_count);
                sr.values[4] = sql_ast::int_value(db.cat.tables[ti].fk_count);
                sr.val_count = 5;
                res.rows.push(sr);
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_contains_ci(sql, "PG_STAT_DATABASE") {
            var res = ok_msg("SELECT", 0);
            res.col_count = 5;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "datname");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "xact_commit");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "xact_rollback");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "wal_records");
            res.col_names[4].len = catalog::copy_name(res.col_names[4].data[0..64], "wal_truncated_bytes");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_INT;
            res.col_types[2] = catalog::COL_INT;
            res.col_types[3] = catalog::COL_INT;
            res.col_types[4] = catalog::COL_INT;
            var dr = empty_row(0);
            var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
            v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], "llamadb");
            dr.values[0] = v0;
            dr.values[1] = sql_ast::int_value(db.tm.committed_count as! i64);
            dr.values[2] = sql_ast::int_value(db.tm.aborted_count as! i64);
            dr.values[3] = sql_ast::int_value(db.wm.records_written as! i64);
            dr.values[4] = sql_ast::int_value(db.wm.truncated_bytes);
            dr.val_count = 5;
            res.rows.push(dr);
            res.affected = 1;
            return res, true;
        }
        if fp_contains_ci(sql, "PG_CATALOG.PG_DATABASE") {
            // Native support for official psql `\l` command.
            var res = ok_msg("SELECT", 0);
            res.col_count = 3;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "Name");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "Owner");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "Encoding");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            res.col_types[2] = catalog::COL_TEXT;
            var r = empty_row(0);
            var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
            v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], "llamadb");
            var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
            v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], "llamadb");
            var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
            v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], "UTF8");
            r.values[0] = v0; r.values[1] = v1; r.values[2] = v2;
            r.val_count = 3;
            res.rows.push(r);
            res.affected = 1;
            return res, true;
        }
        if fp_contains_ci(sql, "PG_CATALOG.PG_ROLES") {
            // Native support for official psql `\du` (expects 10 columns matching PG 16).
            var res = ok_msg("SELECT", 0);
            res.col_count = 10;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "rolname");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "rolsuper");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "rolinherit");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "rolcreaterole");
            res.col_names[4].len = catalog::copy_name(res.col_names[4].data[0..64], "rolcreatedb");
            res.col_names[5].len = catalog::copy_name(res.col_names[5].data[0..64], "rolcanlogin");
            res.col_names[6].len = catalog::copy_name(res.col_names[6].data[0..64], "rolconnlimit");
            res.col_names[7].len = catalog::copy_name(res.col_names[7].data[0..64], "rolvaliduntil");
            res.col_names[8].len = catalog::copy_name(res.col_names[8].data[0..64], "rolreplication");
            res.col_names[9].len = catalog::copy_name(res.col_names[9].data[0..64], "rolbypassrls");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_BOOL;
            res.col_types[2] = catalog::COL_BOOL;
            res.col_types[3] = catalog::COL_BOOL;
            res.col_types[4] = catalog::COL_BOOL;
            res.col_types[5] = catalog::COL_BOOL;
            res.col_types[6] = catalog::COL_INT;
            res.col_types[7] = catalog::COL_TEXT;
            res.col_types[8] = catalog::COL_BOOL;
            res.col_types[9] = catalog::COL_BOOL;
            var r = empty_row(0);
            r.values[0] = sql_ast::empty_value(); r.values[0].kind = sql_ast::VAL_TEXT;
            r.values[0].text_len = catalog::copy_name(r.values[0].text[0..sql_ast::MAX_TEXT], "llamadb");
            r.values[1] = sql_ast::bool_value(true);
            r.values[2] = sql_ast::bool_value(true);
            r.values[3] = sql_ast::bool_value(true);
            r.values[4] = sql_ast::bool_value(true);
            r.values[5] = sql_ast::bool_value(true);
            r.values[6] = sql_ast::int_value(32);
            r.values[7] = sql_ast::null_value();
            r.values[8] = sql_ast::bool_value(false);
            r.values[9] = sql_ast::bool_value(false);
            r.val_count = 10;
            res.rows.push(r);
            for ri in db.cat.role_count {
                let rl = db.cat.roles[ri];
                var rr = empty_row(ri + 1);
                rr.values[0] = sql_ast::empty_value(); rr.values[0].kind = sql_ast::VAL_TEXT;
                rr.values[0].text_len = catalog::copy_name(rr.values[0].text[0..sql_ast::MAX_TEXT], rl.name[0..rl.name_len]);
                rr.values[1] = sql_ast::bool_value(rl.is_superuser);
                rr.values[2] = sql_ast::bool_value(true);
                rr.values[3] = sql_ast::bool_value(rl.is_superuser);
                rr.values[4] = sql_ast::bool_value(rl.is_superuser);
                rr.values[5] = sql_ast::bool_value(rl.can_login);
                rr.values[6] = sql_ast::int_value(32);
                rr.values[7] = sql_ast::null_value();
                rr.values[8] = sql_ast::bool_value(false);
                rr.values[9] = sql_ast::bool_value(false);
                rr.val_count = 10;
                res.rows.push(rr);
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_contains_ci(sql, "PG_CATALOG.PG_CLASS") && fp_contains_ci(sql, "PG_NAMESPACE") {
            // Native support for official psql `\dt` command!
            var res = ok_msg("SELECT", 0);
            res.col_count = 4;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "Schema");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "Name");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "Type");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "Owner");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            res.col_types[2] = catalog::COL_TEXT;
            res.col_types[3] = catalog::COL_TEXT;
            for i in db.cat.table_count {
                if db.cat.tables[i].dropped { continue; }
                var r = empty_row(i);
                var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], "public");
                var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
                v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
                v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], "table");
                var v3 = sql_ast::empty_value(); v3.kind = sql_ast::VAL_TEXT;
                v3.text_len = catalog::copy_name(v3.text[0..sql_ast::MAX_TEXT], "llamadb");
                r.values[0] = v0; r.values[1] = v1; r.values[2] = v2; r.values[3] = v3;
                r.val_count = 4;
                res.rows.push(r);
                for si in db.cat.tables[i].sec_idx_count {
                    let sidx = db.cat.tables[i].sec_idxs[si];
                    if sidx.root_page != 0 && sidx.col >= 0 {
                        var sr = empty_row(i);
                        var sv0 = sql_ast::empty_value(); sv0.kind = sql_ast::VAL_TEXT;
                        sv0.text_len = catalog::copy_name(sv0.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                        var sv1 = sql_ast::empty_value(); sv1.kind = sql_ast::VAL_TEXT;
                        sv1.text_len = catalog::copy_name(sv1.text[0..sql_ast::MAX_TEXT], sidx.name[0..sidx.name_len]);
                        var sv2 = sql_ast::empty_value(); sv2.kind = sql_ast::VAL_TEXT;
                        let is_txt_idx = db.cat.tables[i].columns[sidx.col].col_type == catalog::COL_TEXT;
                        let lbl = if sidx.unique {
                            if is_txt_idx { "unique btree (text hash)" } else { "unique btree (300-way)" }
                        } else {
                            if is_txt_idx { "btree (text hash)" } else { "btree (300-way)" }
                        };
                        sv2.text_len = catalog::copy_name(sv2.text[0..sql_ast::MAX_TEXT], lbl);
                        var sv3 = sql_ast::int_value(sidx.root_page as! i64);
                        sr.values[0] = sv0; sr.values[1] = sv1; sr.values[2] = sv2; sr.values[3] = sv3;
                        sr.val_count = 4;
                        res.rows.push(sr);
                    }
                }
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_contains_ci(sql, "INFORMATION_SCHEMA.COLUMNS") {
            var res = ok_msg("SELECT", 0);
            res.col_count = 4;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "table_name");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "column_name");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "data_type");
            res.col_names[3].len = catalog::copy_name(res.col_names[3].data[0..64], "is_nullable");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            res.col_types[2] = catalog::COL_TEXT;
            res.col_types[3] = catalog::COL_TEXT;
            for i in db.cat.table_count {
                if db.cat.tables[i].dropped { continue; }
                for c in db.cat.tables[i].col_count {
                    let col = db.cat.tables[i].columns[c];
                    var r = empty_row(c);
                    var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                    v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                    var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
                    v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], col.name[0..col.name_len]);
                    var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
                    v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], catalog::type_name(col.col_type));
                    var v3 = sql_ast::empty_value(); v3.kind = sql_ast::VAL_TEXT;
                    let is_nn = (col.flags & (catalog::FLAG_NOT_NULL | catalog::FLAG_PRIMARY_KEY)) != 0;
                    v3.text_len = catalog::copy_name(v3.text[0..sql_ast::MAX_TEXT], if is_nn { "NO" } else { "YES" });
                    r.values[0] = v0; r.values[1] = v1; r.values[2] = v2; r.values[3] = v3;
                    r.val_count = 4;
                    res.rows.push(r);
                }
            }
            res.affected = res.rows.len;
            return res, true;
        }
        if fp_contains_ci(sql, "PG_CATALOG.PG_TABLES") || fp_contains_ci(sql, "INFORMATION_SCHEMA.TABLES") {
            var res = ok_msg("SELECT", 0);
            res.col_count = 3;
            res.col_names[0].len = catalog::copy_name(res.col_names[0].data[0..64], "schemaname");
            res.col_names[1].len = catalog::copy_name(res.col_names[1].data[0..64], "tablename");
            res.col_names[2].len = catalog::copy_name(res.col_names[2].data[0..64], "tableowner");
            res.col_types[0] = catalog::COL_TEXT;
            res.col_types[1] = catalog::COL_TEXT;
            res.col_types[2] = catalog::COL_TEXT;
            for i in db.cat.table_count {
                if db.cat.tables[i].dropped { continue; }
                var r = empty_row(i);
                var v0 = sql_ast::empty_value(); v0.kind = sql_ast::VAL_TEXT;
                v0.text_len = catalog::copy_name(v0.text[0..sql_ast::MAX_TEXT], "public");
                var v1 = sql_ast::empty_value(); v1.kind = sql_ast::VAL_TEXT;
                v1.text_len = catalog::copy_name(v1.text[0..sql_ast::MAX_TEXT], db.cat.tables[i].name[0..db.cat.tables[i].name_len]);
                var v2 = sql_ast::empty_value(); v2.kind = sql_ast::VAL_TEXT;
                v2.text_len = catalog::copy_name(v2.text[0..sql_ast::MAX_TEXT], "llamadb");
                r.values[0] = v0; r.values[1] = v1; r.values[2] = v2;
                r.val_count = 3;
                res.rows.push(r);
            }
            res.affected = res.rows.len;
            return res, true;
        }
    }
    return err_msg(""), false;
}

// Persistent secondary B+Tree index DDL:
//   CREATE [UNIQUE] INDEX [IF NOT EXISTS] <idx_name> ON <table> (<int_col>);
//   DROP INDEX [IF EXISTS] <idx_name>;
fn try_exec_index_ddl(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if fp_eat_kw(sql, pos, "CREATE") {
        var is_unique = false;
        if fp_eat_kw(sql, pos, "UNIQUE") { is_unique = true; }
        if !fp_eat_kw(sql, pos, "INDEX") { return err_msg(""), false; }
        if db.tm.active {
            return err_msg("CREATE INDEX cannot run inside a transaction block"), true;
        }
        var if_ne = false;
        if fp_eat_kw(sql, pos, "IF") {
            if !fp_eat_kw(sql, pos, "NOT") || !fp_eat_kw(sql, pos, "EXISTS") {
                return err_msg("expected NOT EXISTS after IF"), true;
            }
            if_ne = true;
        }
        let i0, i1, iok = fp_read_ident(sql, pos);
        if !iok { return err_msg("expected index name"), true; }
        let idx_name = sql[i0..i1];
        if !fp_eat_kw(sql, pos, "ON") { return err_msg("expected ON after index name"), true; }
        let t0, t1, tok = fp_read_ident(sql, pos);
        if !tok { return err_msg("expected table name after ON"), true; }
        let ti = catalog::find_table(db.cat, sql[t0..t1]);
        if ti < 0 { return err_msg("table not found"), true; }
        fp_skip_ws(sql, pos);
        if pos >= sql.len || sql[pos] != '(' { return err_msg("expected '(' before indexed column"), true; }
        pos = pos + 1;
        let c0, c1, cok = fp_read_ident(sql, pos);
        if !cok { return err_msg("expected column name inside index definition"), true; }
        let ci = catalog::find_column(db.cat.tables[ti], sql[c0..c1]);
        if ci < 0 { return err_msg("column not found"), true; }
        let idx_ct = db.cat.tables[ti].columns[ci].col_type;
        if idx_ct != catalog::COL_INT && idx_ct != catalog::COL_TEXT {
            return err_msg("secondary B+Tree index currently requires an INT or TEXT column"), true;
        }
        fp_skip_ws(sql, pos);
        if pos >= sql.len || sql[pos] != ')' { return err_msg("expected ')' after indexed column"), true; }
        pos = pos + 1;
        fp_skip_ws(sql, pos);
        if pos < sql.len && sql[pos] == ';' { pos = pos + 1; }
        fp_skip_ws(sql, pos);
        if pos != sql.len { return err_msg("unexpected trailing tokens after CREATE INDEX"), true; }

        for si in db.cat.tables[ti].sec_idx_count {
            let ex = db.cat.tables[ti].sec_idxs[si];
            if ex.root_page != 0 && catalog::str_eq(ex.name[0..ex.name_len], idx_name) {
                if if_ne { return ok_msg("CREATE INDEX", 0), true; }
                return err_msg("index already exists"), true;
            }
        }
        if db.cat.tables[ti].sec_idx_count >= catalog::MAX_SEC_INDEXES {
            return err_msg("maximum secondary indexes per table reached (4)"), true;
        }

        let live_rows = load_table_rows(db, ti);
        if is_unique {
            for a in live_rows.len {
                if live_rows[a].values[ci].kind == sql_ast::VAL_NULL { continue; }
                for b in a + 1..live_rows.len {
                    if sec_vals_match(live_rows[a].values[ci], live_rows[b].values[ci]) {
                        return err_msg("cannot create UNIQUE INDEX: duplicate values exist"), true;
                    }
                }
            }
        }
        let sec_root, srok = btree::create_tree(db.bp, db.dm);
        if !srok { return err_msg("failed to allocate secondary B+Tree root page"), true; }

        var keys: i64[>..] = [];
        var pages: u64[>..] = [];
        var slots: u64[>..] = [];
        btree::scan_range(db.bp, db.dm, db.cat.tables[ti].index_root_page, 0, 0x7FFFFFFFFFFFFFFF, keys, pages, slots);
        var built = sec_root;
        for k in keys.len {
            let hf, hok = buffer::fetch_page(db.bp, db.dm, pages[k]);
            if !hok { continue; }
            let raw, rok = page::get_tuple(buffer::frame_slice(db.bp, hf), slots[k] as i64);
            var ins_ok = false;
            var iv: i64 = 0;
            if rok {
                let row, dok = decode_tuple(raw, db.cat.tables[ti]);
                if dok && ci < row.val_count {
                    iv, ins_ok = sec_key_from_val(row.values[ci]);
                }
            }
            buffer::unpin_page(db.bp, hf, false);
            if ins_ok {
                btree::insert(db.bp, db.dm, built, iv, pages[k], slots[k]);
            }
        }
        let slot_n = db.cat.tables[ti].sec_idx_count;
        var snew = catalog::empty_sec_idx();
        snew.name_len = catalog::copy_name(snew.name[0..64], idx_name);
        snew.col = ci;
        snew.root_page = built;
        snew.unique = is_unique;
        db.cat.tables[ti].sec_idxs[slot_n] = snew;
        db.cat.tables[ti].sec_idx_count = slot_n + 1;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("CREATE INDEX", 0), true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "DROP") {
        if !fp_eat_kw(sql, pos, "INDEX") { return err_msg(""), false; }
        if db.tm.active {
            return err_msg("DROP INDEX cannot run inside a transaction block"), true;
        }
        var if_ex = false;
        if fp_eat_kw(sql, pos, "IF") {
            if !fp_eat_kw(sql, pos, "EXISTS") { return err_msg("expected EXISTS after IF"), true; }
            if_ex = true;
        }
        let i0, i1, iok = fp_read_ident(sql, pos);
        if !iok { return err_msg("expected index name"), true; }
        let idx_name = sql[i0..i1];
        for ti in db.cat.table_count {
            if db.cat.tables[ti].dropped { continue; }
            for si in db.cat.tables[ti].sec_idx_count {
                let sidx = db.cat.tables[ti].sec_idxs[si];
                if sidx.root_page != 0 && catalog::str_eq(sidx.name[0..sidx.name_len], idx_name) {
                    // Compact remaining secondary indexes in place.
                    var w = si;
                    while w + 1 < db.cat.tables[ti].sec_idx_count {
                        db.cat.tables[ti].sec_idxs[w] = db.cat.tables[ti].sec_idxs[w + 1];
                        w = w + 1;
                    }
                    db.cat.tables[ti].sec_idx_count = db.cat.tables[ti].sec_idx_count - 1;
                    db.cat.tables[ti].sec_idxs[db.cat.tables[ti].sec_idx_count] = catalog::empty_sec_idx();
                    catalog::save(db.cat, db.bp, db.dm);
                    buffer::flush_all(db.bp, db.dm);
                    return ok_msg("DROP INDEX", 0), true;
                }
            }
        }
        if if_ex { return ok_msg("DROP INDEX", 0), true; }
        return err_msg("index not found"), true;
    }
    return err_msg(""), false;
}

// Persistent RBAC DDL: CREATE/ALTER/DROP ROLE, GRANT/REVOKE.
fn parse_priv_mask(sql: const u8[:], pos: i64&) -> u8, bool {
    var mask: u8 = 0;
    while true {
        if fp_eat_kw(sql, pos, "ALL") {
            let _ = fp_eat_kw(sql, pos, "PRIVILEGES");
            mask = catalog::PRIV_ALL;
        } else if fp_eat_kw(sql, pos, "SELECT") {
            mask = mask | catalog::PRIV_SELECT;
        } else if fp_eat_kw(sql, pos, "INSERT") {
            mask = mask | catalog::PRIV_INSERT;
        } else if fp_eat_kw(sql, pos, "UPDATE") {
            mask = mask | catalog::PRIV_UPDATE;
        } else if fp_eat_kw(sql, pos, "DELETE") {
            mask = mask | catalog::PRIV_DELETE;
        } else {
            return 0, false;
        }
        fp_skip_ws(sql, pos);
        if pos < sql.len && sql[pos] == ',' {
            pos = pos + 1;
            continue;
        }
        break;
    }
    return mask, true;
}

fn set_role_scram_verifier(rl: catalog::RoleDef&, pw: const u8[:]) -> bool {
    if pw.len == 0 || pw.len > 64 { return false; }
    if pal_crypto::random_bytes(rl.salt[0..16]) != 16 { return false; }
    let iters: i32 = 4096;
    var salted: u8[32] = [0; 32];
    var client_key: u8[32] = [0; 32];
    if pal_crypto::pbkdf2_sha256(pw, rl.salt[0..16], iters, salted[0..32]) != 32 { return false; }
    if pal_crypto::hmac_sha256(salted[0..32], "Client Key", client_key[0..32]) != 32 { return false; }
    if pal_crypto::sha256(client_key[0..32], rl.stored_key[0..32]) != 32 { return false; }
    if pal_crypto::hmac_sha256(salted[0..32], "Server Key", rl.server_key[0..32]) != 32 { return false; }
    rl.iters = iters as u32;
    rl.has_verifier = true;
    return true;
}

fn try_exec_rbac_ddl(db: Database&, sql: const u8[:]) -> QueryResult, bool {
    var pos: i64 = 0;
    if fp_eat_kw(sql, pos, "CREATE") {
        if !fp_eat_kw(sql, pos, "ROLE") && !fp_eat_kw(sql, pos, "USER") {
            return err_msg(""), false;
        }
        if db.tm.active { return err_msg("CREATE ROLE cannot run inside a transaction block"), true; }
        let r0, r1, rok = fp_read_ident(sql, pos);
        if !rok { return err_msg("expected role name"), true; }
        let rname = sql[r0..r1];
        if catalog::str_eq_ci(rname, "llamadb") || catalog::find_role(db.cat, rname) >= 0 {
            return err_msg("role already exists"), true;
        }
        if db.cat.role_count >= catalog::MAX_ROLES {
            return err_msg("maximum role limit reached (16)"), true;
        }
        var rl = catalog::empty_role();
        rl.name_len = catalog::copy_name(rl.name[0..64], rname);
        rl.can_login = true;
        let _ = fp_eat_kw(sql, pos, "WITH");
        while true {
            fp_skip_ws(sql, pos);
            if pos >= sql.len || sql[pos] == ';' { break; }
            if fp_eat_kw(sql, pos, "SUPERUSER") { rl.is_superuser = true; rl.privs = catalog::PRIV_ALL; }
            else if fp_eat_kw(sql, pos, "NOSUPERUSER") { rl.is_superuser = false; }
            else if fp_eat_kw(sql, pos, "LOGIN") { rl.can_login = true; }
            else if fp_eat_kw(sql, pos, "NOLOGIN") { rl.can_login = false; }
            else if fp_eat_kw(sql, pos, "PASSWORD") {
                fp_skip_ws(sql, pos);
                if pos >= sql.len || sql[pos] != '\'' { return err_msg("expected quoted password"), true; }
                pos = pos + 1;
                let p0 = pos;
                while pos < sql.len && sql[pos] != '\'' { pos = pos + 1; }
                if pos >= sql.len || pos - p0 == 0 || pos - p0 > 64 { return err_msg("invalid password literal (must be 1..64 bytes)"), true; }
                if !set_role_scram_verifier(rl, sql[p0..pos]) { return err_msg("failed to derive SCRAM-SHA-256 verifier"), true; }
                pos = pos + 1;
            } else {
                return err_msg("unexpected option in CREATE ROLE"), true;
            }
        }
        db.cat.roles[db.cat.role_count] = rl;
        db.cat.role_count = db.cat.role_count + 1;
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("CREATE ROLE", 0), true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "ALTER") {
        if !fp_eat_kw(sql, pos, "ROLE") && !fp_eat_kw(sql, pos, "USER") {
            return err_msg(""), false;
        }
        if db.tm.active { return err_msg("ALTER ROLE cannot run inside a transaction block"), true; }
        let r0, r1, rok = fp_read_ident(sql, pos);
        if !rok { return err_msg("expected role name"), true; }
        let ridx = catalog::find_role(db.cat, sql[r0..r1]);
        if ridx < 0 { return err_msg("role does not exist"), true; }
        let _ = fp_eat_kw(sql, pos, "WITH");
        while true {
            fp_skip_ws(sql, pos);
            if pos >= sql.len || sql[pos] == ';' { break; }
            if fp_eat_kw(sql, pos, "SUPERUSER") { db.cat.roles[ridx].is_superuser = true; db.cat.roles[ridx].privs = catalog::PRIV_ALL; }
            else if fp_eat_kw(sql, pos, "NOSUPERUSER") { db.cat.roles[ridx].is_superuser = false; }
            else if fp_eat_kw(sql, pos, "LOGIN") { db.cat.roles[ridx].can_login = true; }
            else if fp_eat_kw(sql, pos, "NOLOGIN") { db.cat.roles[ridx].can_login = false; }
            else if fp_eat_kw(sql, pos, "PASSWORD") {
                fp_skip_ws(sql, pos);
                if pos >= sql.len || sql[pos] != '\'' { return err_msg("expected quoted password"), true; }
                pos = pos + 1;
                let p0 = pos;
                while pos < sql.len && sql[pos] != '\'' { pos = pos + 1; }
                if pos >= sql.len || pos - p0 == 0 || pos - p0 > 64 { return err_msg("invalid password literal (must be 1..64 bytes)"), true; }
                if !set_role_scram_verifier(db.cat.roles[ridx], sql[p0..pos]) { return err_msg("failed to derive SCRAM-SHA-256 verifier"), true; }
                pos = pos + 1;
            } else {
                return err_msg("unexpected option in ALTER ROLE"), true;
            }
        }
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("ALTER ROLE", 0), true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "DROP") {
        if !fp_eat_kw(sql, pos, "ROLE") && !fp_eat_kw(sql, pos, "USER") {
            return err_msg(""), false;
        }
        if db.tm.active { return err_msg("DROP ROLE cannot run inside a transaction block"), true; }
        var if_ex = false;
        if fp_eat_kw(sql, pos, "IF") {
            if !fp_eat_kw(sql, pos, "EXISTS") { return err_msg("expected EXISTS after IF"), true; }
            if_ex = true;
        }
        let r0, r1, rok = fp_read_ident(sql, pos);
        if !rok { return err_msg("expected role name"), true; }
        let rname = sql[r0..r1];
        if catalog::str_eq_ci(rname, "llamadb") {
            return err_msg("cannot drop bootstrap superuser role llamadb"), true;
        }
        let ridx = catalog::find_role(db.cat, rname);
        if ridx < 0 {
            if if_ex { return ok_msg("DROP ROLE", 0), true; }
            return err_msg("role does not exist"), true;
        }
        var w = ridx;
        while w + 1 < db.cat.role_count {
            db.cat.roles[w] = db.cat.roles[w + 1];
            w = w + 1;
        }
        db.cat.role_count = db.cat.role_count - 1;
        db.cat.roles[db.cat.role_count] = catalog::empty_role();
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg("DROP ROLE", 0), true;
    }
    pos = 0;
    if fp_eat_kw(sql, pos, "GRANT") || fp_eat_kw(sql, pos, "REVOKE") {
        let is_grant = sql[0] == 'G' || sql[0] == 'g';
        let mask, mok = parse_priv_mask(sql, pos);
        if !mok { return err_msg("expected SELECT, INSERT, UPDATE, DELETE, or ALL"), true; }
        if !fp_eat_kw(sql, pos, "ON") { return err_msg("expected ON"), true; }
        var target_ti: i64 = -1;
        if fp_eat_kw(sql, pos, "ALL") {
            if !fp_eat_kw(sql, pos, "TABLES") { return err_msg("expected TABLES after ON ALL"), true; }
            if fp_eat_kw(sql, pos, "IN") {
                if !fp_eat_kw(sql, pos, "SCHEMA") { return err_msg("expected SCHEMA"), true; }
                let _, _, sok = fp_read_ident(sql, pos);
                if !sok { return err_msg("expected schema name"), true; }
            }
        } else {
            let _ = fp_eat_kw(sql, pos, "TABLE");
            let t0, t1, tok = fp_read_ident(sql, pos);
            if !tok { return err_msg("expected table name"), true; }
            target_ti = catalog::find_table(db.cat, sql[t0..t1]);
            if target_ti < 0 { return err_msg("table not found"), true; }
        }
        let prep_kw = if is_grant { "TO" } else { "FROM" };
        if !fp_eat_kw(sql, pos, prep_kw) {
            return err_msg("expected TO/FROM role"), true;
        }
        let r0, r1, rok = fp_read_ident(sql, pos);
        if !rok { return err_msg("expected role name"), true; }
        let ridx = catalog::find_role(db.cat, sql[r0..r1]);
        if ridx < 0 { return err_msg("role does not exist"), true; }
        if target_ti >= 0 {
            if is_grant {
                db.cat.roles[ridx].table_privs[target_ti] = db.cat.roles[ridx].table_privs[target_ti] | mask;
            } else {
                db.cat.roles[ridx].table_privs[target_ti] = db.cat.roles[ridx].table_privs[target_ti] & (mask ^ 0xFF);
            }
        } else {
            if is_grant {
                db.cat.roles[ridx].privs = db.cat.roles[ridx].privs | mask;
            } else {
                db.cat.roles[ridx].privs = db.cat.roles[ridx].privs & (mask ^ 0xFF);
            }
        }
        catalog::save(db.cat, db.bp, db.dm);
        buffer::flush_all(db.bp, db.dm);
        return ok_msg(if is_grant { "GRANT" } else { "REVOKE" }, 0), true;
    }
    return err_msg(""), false;
}

fn execute_sql(db: Database&, sql: const u8[:]) -> QueryResult {
    if sql.len >= 4 {
        let c0 = sql[0];
        if c0 == 'C' || c0 == 'c' || c0 == 'A' || c0 == 'a' || c0 == 'D' || c0 == 'd' || c0 == 'G' || c0 == 'g' || c0 == 'R' || c0 == 'r' {
            let rres, rhit = try_exec_rbac_ddl(db, sql);
            if rhit { return rres; }
        }
        if c0 == 'S' || c0 == 's' {
            let r, hit = try_fast_pk_select(db, sql);
            if hit { return r; }
            let ra, ahit = try_fast_agg(db, sql);
            if ahit { return ra; }
            let rc, chit = try_pg_compat(db, sql);
            if chit { return rc; }
        } else if c0 == 'C' || c0 == 'c' {
            let rx, xhit = try_exec_index_ddl(db, sql);
            if xhit { return rx; }
        } else if c0 == 'I' || c0 == 'i' {
            let r, hit = try_fast_insert(db, sql);
            if hit { return r; }
        } else if c0 == 'U' || c0 == 'u' {
            let r, hit = try_fast_pk_update(db, sql);
            if hit { return r; }
        } else if c0 == 'D' || c0 == 'd' {
            let rx, xhit = try_exec_index_ddl(db, sql);
            if xhit { return rx; }
            let rc, chit = try_pg_compat(db, sql);
            if chit { return rc; }
            let r, hit = try_fast_pk_delete(db, sql);
            if hit { return r; }
        } else if c0 == 'R' || c0 == 'r' || c0 == 'A' || c0 == 'a' {
            let rc, chit = try_pg_compat(db, sql);
            if chit { return rc; }
        }
    }
    let st, err, ok = sql_parser::parse(sql);
    if !ok { return err_msg(err); }
    return execute_stmt(db, st);
}
