// LlamaDB System Catalog — Persistent table & schema metadata stored on disk.
// Flat, zero-pointer structs (idiomatic Goose memory model).
// Catalog root page is referenced directly by DiskManager.catalog_root_page.
namespace catalog;

let COL_INT: u8 = 1;
let COL_TEXT: u8 = 2;
let COL_BOOL: u8 = 3;
let COL_FLOAT: u8 = 4;

let MAX_NAME: i64 = 64;
let MAX_COLS: i64 = 16;
let MAX_TABLES: i64 = 64;
let MAX_FKS: i64 = 4;
let MAX_SEC_INDEXES: i64 = 4;
let MAX_ROLES: i64 = 16;

// Role privilege bitmask (table DML)
let PRIV_SELECT: u8 = 1;
let PRIV_INSERT: u8 = 2;
let PRIV_UPDATE: u8 = 4;
let PRIV_DELETE: u8 = 8;
let PRIV_ALL: u8 = 15;

struct RoleDef {
    name: u8[64],
    name_len: i64,
    // RFC 5802 / 7677 SCRAM-SHA-256 verifier (zero plaintext password stored at rest).
    salt: u8[16],
    stored_key: u8[32],
    server_key: u8[32],
    iters: u32,
    has_verifier: bool,
    is_superuser: bool,
    can_login: bool,
    privs: u8,
    // Per-table ACL bitmasks (indexed by Catalog.tables index; persisted in "ACL1" trailer).
    table_privs: u8[64],
}

// Column constraint flags (bitmask)
let FLAG_NOT_NULL: u8 = 1;
let FLAG_UNIQUE: u8 = 2;
let FLAG_PRIMARY_KEY: u8 = 4;
let FLAG_SERIAL: u8 = 8;

// Foreign key ON DELETE actions
let FK_ON_DELETE_RESTRICT: u8 = 0;
let FK_ON_DELETE_CASCADE: u8 = 1;

struct ForeignKeyDef {
    col_idx: i64,      // -1 = unused
    ref_tbl_idx: i64,  // index in Catalog.tables
    ref_col_idx: i64,  // index in parent columns
    on_delete: u8,     // FK_ON_DELETE_RESTRICT / FK_ON_DELETE_CASCADE
}

struct SecondaryIndexDef {
    name: u8[64],
    name_len: i64,
    col: i64,       // -1 = none
    root_page: u64, // 0 = none
    unique: bool,
}

struct ColumnDefault {
    col_idx: i64,     // -1 = unused
    kind: u8,         // 0=none, 1=INT, 2=TEXT, 3=BOOL, 4=NULL, 5=FLOAT
    int_val: i64,
    float_val: f64,
    bool_val: bool,
    text: u8[64],
    text_len: i64,
}

struct ColumnDef {
    name: u8[64],
    name_len: i64,
    col_type: u8,
    flags: u8,
}

struct TableDef {
    name: u8[64],
    name_len: i64,
    columns: ColumnDef[16],
    col_count: i64,
    heap_first_page: u64,
    heap_last_page: u64,
    index_root_page: u64,
    next_row_id: i64,
    max_int_pk: i64,
    has_max_pk: bool,
    dropped: bool,
    // Persistent secondary B+Tree indexes (up to MAX_SEC_INDEXES=4 per table).
    sec_idxs: SecondaryIndexDef[4],
    sec_idx_count: i64,
    // Per-column DEFAULT values (up to 4 per table, persisted in "DEF1" trailer).
    defaults: ColumnDefault[4],
    default_count: i64,
    // Persistent FOREIGN KEY definitions (saved in backward-compatible "FK01" trailer).
    fks: ForeignKeyDef[4],
    fk_count: i64,
}

struct Catalog {
    tables: TableDef[64],
    table_count: i64,
    roles: RoleDef[16],
    role_count: i64,
}

fn empty_role() -> RoleDef {
    return RoleDef {
        name: [0; 64],
        name_len: 0,
        salt: [0; 16],
        stored_key: [0; 32],
        server_key: [0; 32],
        iters: 4096,
        has_verifier: false,
        is_superuser: false,
        can_login: true,
        privs: 0,
        table_privs: [0; 64],
    };
}

fn empty_sec_idx() -> SecondaryIndexDef {
    return SecondaryIndexDef { name: [0; 64], name_len: 0, col: -1, root_page: 0, unique: false };
}

fn empty_fk() -> ForeignKeyDef {
    return ForeignKeyDef { col_idx: -1, ref_tbl_idx: -1, ref_col_idx: -1, on_delete: FK_ON_DELETE_RESTRICT };
}

fn empty_default() -> ColumnDefault {
    return ColumnDefault { col_idx: -1, kind: 0, int_val: 0, float_val: 0.0, bool_val: false, text: [0; 64], text_len: 0 };
}

fn empty_col() -> ColumnDef {
    return ColumnDef { name: [0; 64], name_len: 0, col_type: COL_INT, flags: 0 };
}

fn empty_table() -> TableDef {
    return TableDef {
        name: [0; 64],
        name_len: 0,
        columns: [empty_col(); 16],
        col_count: 0,
        heap_first_page: 0,
        heap_last_page: 0,
        index_root_page: 0,
        next_row_id: 1,
        max_int_pk: 0,
        has_max_pk: false,
        dropped: false,
        sec_idxs: [empty_sec_idx(); 4],
        sec_idx_count: 0,
        defaults: [empty_default(); 4],
        default_count: 0,
        fks: [empty_fk(); 4],
        fk_count: 0,
    };
}

fn create() -> Catalog {
    return Catalog {
        tables: [empty_table(); 64],
        table_count: 0,
        roles: [empty_role(); 16],
        role_count: 0,
    };
}

fn copy_name(dst: u8[:], src: const u8[:]) -> i64 {
    var n = src.len;
    if n > dst.len { n = dst.len; }
    for i in n { dst[i] = src[i]; }
    return n;
}

fn str_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn lower_ascii(c: u8) -> u8 {
    if c >= 'A' && c <= 'Z' { return c + 32; }
    return c;
}

fn str_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if lower_ascii(a[i]) != lower_ascii(b[i]) { return false; }
    }
    return true;
}

fn find_table(cat: Catalog&, name: const u8[:]) -> i64 {
    for i in cat.table_count {
        if !cat.tables[i].dropped && str_eq_ci(cat.tables[i].name[0..cat.tables[i].name_len], name) {
            return i;
        }
    }
    return -1;
}

fn find_role(cat: Catalog&, name: const u8[:]) -> i64 {
    for i in cat.role_count {
        if str_eq_ci(cat.roles[i].name[0..cat.roles[i].name_len], name) {
            return i;
        }
    }
    return -1;
}

fn find_column(tbl: TableDef&, name: const u8[:]) -> i64 {
    for i in tbl.col_count {
        if str_eq_ci(tbl.columns[i].name[0..tbl.columns[i].name_len], name) {
            return i;
        }
    }
    return -1;
}

fn type_name(t: u8) -> const u8[:] {
    if t == COL_INT { return "INT"; }
    if t == COL_TEXT { return "TEXT"; }
    if t == COL_BOOL { return "BOOL"; }
    if t == COL_FLOAT { return "FLOAT"; }
    return "UNKNOWN";
}

// Serializes the catalog into catalog_root_page (8 KB META page).
fn save(cat: Catalog&, bp: buffer::BufferPool&, dm: disk::DiskManager&) -> bool {
    var payload: u8[>..] = [];
    var active_count: u32 = 0;
    for i in cat.table_count {
        if !cat.tables[i].dropped { active_count = active_count + 1; }
    }
    var tmp4: u8[4] = [0; 4];
    var tmp8: u8[8] = [0; 8];
    codec::put_u32le(tmp4[0..4], 0, active_count);
    for k in 4 { payload.push(tmp4[k]); }

    for i in cat.table_count {
        if cat.tables[i].dropped { continue; }
        let nlen = cat.tables[i].name_len;
        codec::put_u32le(tmp4[0..4], 0, nlen as u32);
        for k in 4 { payload.push(tmp4[k]); }
        for k in nlen { payload.push(cat.tables[i].name[k]); }

        codec::put_u64le(tmp8[0..8], 0, cat.tables[i].heap_first_page);
        for k in 8 { payload.push(tmp8[k]); }
        codec::put_u64le(tmp8[0..8], 0, cat.tables[i].heap_last_page);
        for k in 8 { payload.push(tmp8[k]); }
        codec::put_u64le(tmp8[0..8], 0, cat.tables[i].index_root_page);
        for k in 8 { payload.push(tmp8[k]); }
        codec::put_u64le(tmp8[0..8], 0, cat.tables[i].next_row_id as! u64);
        for k in 8 { payload.push(tmp8[k]); }

        let ccount = cat.tables[i].col_count;
        codec::put_u32le(tmp4[0..4], 0, ccount as u32);
        for k in 4 { payload.push(tmp4[k]); }
        for c in ccount {
            let clen = cat.tables[i].columns[c].name_len;
            codec::put_u32le(tmp4[0..4], 0, clen as u32);
            for k in 4 { payload.push(tmp4[k]); }
            for k in clen { payload.push(cat.tables[i].columns[c].name[k]); }
            payload.push(cat.tables[i].columns[c].col_type);
            payload.push(cat.tables[i].columns[c].flags);
        }
    }

    // Backward-compatible multi-index section tagged with magic "SEC2" (0x32434553).
    var sec_cnt: u32 = 0;
    for i in cat.table_count {
        if cat.tables[i].dropped { continue; }
        for k in cat.tables[i].sec_idx_count {
            if cat.tables[i].sec_idxs[k].root_page != 0 && cat.tables[i].sec_idxs[k].col >= 0 {
                sec_cnt = sec_cnt + 1;
            }
        }
    }
    if sec_cnt > 0 {
        codec::put_u32le(tmp4[0..4], 0, 0x32434553);
        for k in 4 { payload.push(tmp4[k]); }
        codec::put_u32le(tmp4[0..4], 0, sec_cnt);
        for k in 4 { payload.push(tmp4[k]); }
        var active_i: u32 = 0;
        for i in cat.table_count {
            if cat.tables[i].dropped { continue; }
            for k in cat.tables[i].sec_idx_count {
                let sidx = cat.tables[i].sec_idxs[k];
                if sidx.root_page != 0 && sidx.col >= 0 {
                    codec::put_u32le(tmp4[0..4], 0, active_i);
                    for b in 4 { payload.push(tmp4[b]); }
                    let ilen = sidx.name_len;
                    codec::put_u32le(tmp4[0..4], 0, ilen as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    for b in ilen { payload.push(sidx.name[b]); }
                    codec::put_u32le(tmp4[0..4], 0, sidx.col as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    codec::put_u64le(tmp8[0..8], 0, sidx.root_page);
                    for b in 8 { payload.push(tmp8[b]); }
                    payload.push(if sidx.unique { 1 } else { 0 });
                }
            }
            active_i = active_i + 1;
        }
    }

    // Backward-compatible foreign key section tagged with magic "FK01" (0x31304B46).
    var remap: i64[64] = [-1; 64];
    var fk_total: u32 = 0;
    var r_active: i64 = 0;
    for i in cat.table_count {
        if cat.tables[i].dropped { continue; }
        remap[i] = r_active;
        r_active = r_active + 1;
    }
    for i in cat.table_count {
        if cat.tables[i].dropped { continue; }
        for k in cat.tables[i].fk_count {
            let rti = cat.tables[i].fks[k].ref_tbl_idx;
            if rti >= 0 && rti < cat.table_count && !cat.tables[rti].dropped {
                fk_total = fk_total + 1;
            }
        }
    }
    if fk_total > 0 {
        codec::put_u32le(tmp4[0..4], 0, 0x31304B46);
        for k in 4 { payload.push(tmp4[k]); }
        codec::put_u32le(tmp4[0..4], 0, fk_total);
        for k in 4 { payload.push(tmp4[k]); }
        for i in cat.table_count {
            if cat.tables[i].dropped { continue; }
            let src_idx = remap[i] as u32;
            for k in cat.tables[i].fk_count {
                let fk = cat.tables[i].fks[k];
                if fk.ref_tbl_idx >= 0 && fk.ref_tbl_idx < cat.table_count && !cat.tables[fk.ref_tbl_idx].dropped {
                    codec::put_u32le(tmp4[0..4], 0, src_idx);
                    for b in 4 { payload.push(tmp4[b]); }
                    codec::put_u32le(tmp4[0..4], 0, fk.col_idx as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    codec::put_u32le(tmp4[0..4], 0, remap[fk.ref_tbl_idx] as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    codec::put_u32le(tmp4[0..4], 0, fk.ref_col_idx as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    payload.push(fk.on_delete);
                }
            }
        }
    }

    // Backward-compatible RBAC roles section with SCRAM-SHA-256 verifiers ("ROL2" = 0x324C4F52).
    if cat.role_count > 0 {
        codec::put_u32le(tmp4[0..4], 0, 0x324C4F52);
        for k in 4 { payload.push(tmp4[k]); }
        codec::put_u32le(tmp4[0..4], 0, cat.role_count as u32);
        for k in 4 { payload.push(tmp4[k]); }
        for i in cat.role_count {
            let rl = cat.roles[i];
            codec::put_u32le(tmp4[0..4], 0, rl.name_len as u32);
            for b in 4 { payload.push(tmp4[b]); }
            for b in rl.name_len { payload.push(rl.name[b]); }
            codec::put_u32le(tmp4[0..4], 0, rl.iters);
            for b in 4 { payload.push(tmp4[b]); }
            for b in 16 { payload.push(rl.salt[b]); }
            for b in 32 { payload.push(rl.stored_key[b]); }
            for b in 32 { payload.push(rl.server_key[b]); }
            var rflags: u8 = 0;
            if rl.is_superuser { rflags = rflags | 1; }
            if rl.can_login { rflags = rflags | 2; }
            if rl.has_verifier { rflags = rflags | 4; }
            payload.push(rflags);
            payload.push(rl.privs);
        }
    }

    // Backward-compatible per-table ACL section ("ACL1" = 0x314C4341).
    var acl_cnt: u32 = 0;
    for r in cat.role_count {
        for t in cat.table_count {
            if !cat.tables[t].dropped && cat.roles[r].table_privs[t] != 0 {
                acl_cnt = acl_cnt + 1;
            }
        }
    }
    if acl_cnt > 0 {
        codec::put_u32le(tmp4[0..4], 0, 0x314C4341);
        for b in 4 { payload.push(tmp4[b]); }
        codec::put_u32le(tmp4[0..4], 0, acl_cnt);
        for b in 4 { payload.push(tmp4[b]); }
        for r in cat.role_count {
            for t in cat.table_count {
                if !cat.tables[t].dropped && cat.roles[r].table_privs[t] != 0 {
                    codec::put_u32le(tmp4[0..4], 0, r as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    codec::put_u32le(tmp4[0..4], 0, remap[t] as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    payload.push(cat.roles[r].table_privs[t]);
                }
            }
        }
    }

    // Backward-compatible per-column DEFAULT values section ("DEF1" = 0x31464544).
    var def_cnt: u32 = 0;
    for t in cat.table_count {
        if !cat.tables[t].dropped {
            def_cnt = def_cnt + (cat.tables[t].default_count as u32);
        }
    }
    if def_cnt > 0 {
        codec::put_u32le(tmp4[0..4], 0, 0x31464544);
        for b in 4 { payload.push(tmp4[b]); }
        codec::put_u32le(tmp4[0..4], 0, def_cnt);
        for b in 4 { payload.push(tmp4[b]); }
        for t in cat.table_count {
            if cat.tables[t].dropped { continue; }
            for k in cat.tables[t].default_count {
                let d = cat.tables[t].defaults[k];
                codec::put_u32le(tmp4[0..4], 0, remap[t] as u32);
                for b in 4 { payload.push(tmp4[b]); }
                codec::put_u32le(tmp4[0..4], 0, d.col_idx as u32);
                for b in 4 { payload.push(tmp4[b]); }
                payload.push(d.kind);
                if d.kind == 1 {
                    codec::put_u64le(tmp8[0..8], 0, d.int_val as! u64);
                    for b in 8 { payload.push(tmp8[b]); }
                } else if d.kind == 5 {
                    codec::put_u64le(tmp8[0..8], 0, pal_io::f64_to_u64(d.float_val));
                    for b in 8 { payload.push(tmp8[b]); }
                } else if d.kind == 3 {
                    payload.push(if d.bool_val { 1 } else { 0 });
                } else if d.kind == 2 {
                    codec::put_u32le(tmp4[0..4], 0, d.text_len as u32);
                    for b in 4 { payload.push(tmp4[b]); }
                    for b in d.text_len { payload.push(d.text[b]); }
                }
            }
        }
    }

    if dm.catalog_root_page == 0 {
        let f, pid, ok = buffer::new_page(bp, dm, page::TYPE_META);
        if !ok { return false; }
        dm.catalog_root_page = pid;
        buffer::unpin_page(bp, f, true);
        disk::flush_header(dm);
    }

    let f, ok = buffer::fetch_page(bp, dm, dm.catalog_root_page);
    if !ok { return false; }
    page::init(buffer::frame_slice(bp, f), dm.catalog_root_page, page::TYPE_META);
    let _, iok = page::insert_tuple(buffer::frame_slice(bp, f), payload[0..payload.len]);
    buffer::unpin_page(bp, f, true);
    return iok;
}

fn load(bp: buffer::BufferPool&, dm: disk::DiskManager&) -> Catalog, bool {
    var cat = create();
    if dm.catalog_root_page == 0 {
        return cat, true;
    }
    let f, ok = buffer::fetch_page(bp, dm, dm.catalog_root_page);
    if !ok { return cat, false; }
    let raw, tok = page::get_tuple(buffer::frame_slice(bp, f), 0);
    if !tok || raw.len < 4 {
        buffer::unpin_page(bp, f, false);
        return cat, true;
    }
    var pos: i64 = 0;
    let tcount = codec::get_u32le(raw, pos) as i64;
    if tcount < 0 || tcount > MAX_TABLES {
        buffer::unpin_page(bp, f, false);
        return cat, false;
    }
    pos = pos + 4;
    for _ in tcount {
        if pos + 4 > raw.len || cat.table_count >= MAX_TABLES {
            buffer::unpin_page(bp, f, false);
            return cat, false;
        }
        let ti = cat.table_count;
        let nlen = codec::get_u32le(raw, pos) as i64;
        pos = pos + 4;
        if nlen < 0 || nlen > MAX_NAME || pos + nlen + 36 > raw.len {
            buffer::unpin_page(bp, f, false);
            return cat, false;
        }
        var tbl = empty_table();
        tbl.name_len = copy_name(tbl.name[0..MAX_NAME], raw[pos..pos + nlen]);
        pos = pos + nlen;
        tbl.heap_first_page = codec::get_u64le(raw, pos); pos = pos + 8;
        tbl.heap_last_page = codec::get_u64le(raw, pos); pos = pos + 8;
        tbl.index_root_page = codec::get_u64le(raw, pos); pos = pos + 8;
        tbl.next_row_id = codec::get_u64le(raw, pos) as! i64; pos = pos + 8;
        let ccount = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
        if ccount < 0 || ccount > MAX_COLS {
            buffer::unpin_page(bp, f, false);
            return cat, false;
        }
        for c in ccount {
            if pos + 4 > raw.len {
                buffer::unpin_page(bp, f, false);
                return cat, false;
            }
            let clen = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
            if clen < 0 || clen > MAX_NAME || pos + clen + 2 > raw.len {
                buffer::unpin_page(bp, f, false);
                return cat, false;
            }
            tbl.columns[c].name_len = copy_name(tbl.columns[c].name[0..MAX_NAME], raw[pos..pos + clen]);
            tbl.columns[c].col_type = raw[pos + clen];
            tbl.columns[c].flags = raw[pos + clen + 1];
            tbl.col_count = c + 1;
            pos = pos + clen + 2;
        }
        cat.tables[ti] = tbl;
        cat.table_count = ti + 1;
    }
    // Optional backward-compatible secondary index section ("SEC1" or multi-index "SEC2").
    if pos + 8 <= raw.len {
        let smagic = codec::get_u32le(raw, pos);
        if smagic == 0x31434553 || smagic == 0x32434553 {
            pos = pos + 4;
            let scnt = codec::get_u32le(raw, pos) as i64;
            pos = pos + 4;
            if scnt >= 0 && scnt <= MAX_TABLES * MAX_SEC_INDEXES {
                for _ in scnt {
                    if pos + 8 > raw.len { break; }
                    let tidx = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                    let ilen = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                    if ilen < 0 || ilen > MAX_NAME || pos + ilen + 13 > raw.len {
                        buffer::unpin_page(bp, f, false);
                        return cat, false;
                    }
                    if tidx >= 0 && tidx < cat.table_count {
                        let sn = cat.tables[tidx].sec_idx_count;
                        var si = empty_sec_idx();
                        si.name_len = copy_name(si.name[0..MAX_NAME], raw[pos..pos + ilen]);
                        pos = pos + ilen;
                        let scol = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                        let sroot = codec::get_u64le(raw, pos); pos = pos + 8;
                        let suniq = raw[pos] != 0; pos = pos + 1;
                        if sn < MAX_SEC_INDEXES && scol >= 0 && scol < cat.tables[tidx].col_count && sroot != 0 {
                            si.col = scol;
                            si.root_page = sroot;
                            si.unique = suniq;
                            cat.tables[tidx].sec_idxs[sn] = si;
                            cat.tables[tidx].sec_idx_count = sn + 1;
                        }
                    } else {
                        pos = pos + ilen + 13;
                    }
                }
            }
        }
    }
    // Optional backward-compatible foreign key section ("FK01").
    if pos + 8 <= raw.len && codec::get_u32le(raw, pos) == 0x31304B46 {
        pos = pos + 4;
        let fcnt = codec::get_u32le(raw, pos) as i64;
        pos = pos + 4;
        if fcnt >= 0 && fcnt <= MAX_TABLES * MAX_FKS {
            for _ in fcnt {
                if pos + 17 > raw.len {
                    buffer::unpin_page(bp, f, false);
                    return cat, false;
                }
                let src_ti = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let src_ci = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let ref_ti = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let ref_ci = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let on_del = raw[pos]; pos = pos + 1;
                if src_ti >= 0 && src_ti < cat.table_count && ref_ti >= 0 && ref_ti < cat.table_count {
                    let fk_n = cat.tables[src_ti].fk_count;
                    if fk_n < MAX_FKS && src_ci >= 0 && src_ci < cat.tables[src_ti].col_count && ref_ci >= 0 && ref_ci < cat.tables[ref_ti].col_count {
                        cat.tables[src_ti].fks[fk_n] = ForeignKeyDef {
                            col_idx: src_ci,
                            ref_tbl_idx: ref_ti,
                            ref_col_idx: ref_ci,
                            on_delete: on_del,
                        };
                        cat.tables[src_ti].fk_count = fk_n + 1;
                    }
                }
            }
        }
    }
    // Optional RBAC roles section ("ROL2" with SCRAM-SHA-256 verifiers).
    if pos + 8 <= raw.len && codec::get_u32le(raw, pos) == 0x324C4F52 {
        pos = pos + 4;
        let rcnt = codec::get_u32le(raw, pos) as i64;
        pos = pos + 4;
        if rcnt >= 0 && rcnt <= MAX_ROLES {
            for _ in rcnt {
                if pos + 4 > raw.len { break; }
                let rnlen = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                if rnlen < 0 || rnlen > MAX_NAME || pos + rnlen + 86 > raw.len {
                    buffer::unpin_page(bp, f, false);
                    return cat, false;
                }
                var rl = empty_role();
                rl.name_len = copy_name(rl.name[0..MAX_NAME], raw[pos..pos + rnlen]);
                pos = pos + rnlen;
                rl.iters = codec::get_u32le(raw, pos); pos = pos + 4;
                if rl.iters < 4096 || rl.iters > 1000000 {
                    buffer::unpin_page(bp, f, false);
                    return cat, false;
                }
                for b in 16 { rl.salt[b] = raw[pos + b]; } pos = pos + 16;
                for b in 32 { rl.stored_key[b] = raw[pos + b]; } pos = pos + 32;
                for b in 32 { rl.server_key[b] = raw[pos + b]; } pos = pos + 32;
                let rflags = raw[pos]; pos = pos + 1;
                rl.is_superuser = (rflags & 1) != 0;
                rl.can_login = (rflags & 2) != 0;
                rl.has_verifier = (rflags & 4) != 0;
                rl.privs = raw[pos]; pos = pos + 1;
                if cat.role_count < MAX_ROLES {
                    cat.roles[cat.role_count] = rl;
                    cat.role_count = cat.role_count + 1;
                }
            }
        }
    }
    // Optional per-table ACL section ("ACL1").
    if pos + 8 <= raw.len && codec::get_u32le(raw, pos) == 0x314C4341 {
        pos = pos + 4;
        let acnt = codec::get_u32le(raw, pos) as i64;
        pos = pos + 4;
        if acnt >= 0 && acnt <= MAX_ROLES * MAX_TABLES {
            for _ in acnt {
                if pos + 9 > raw.len {
                    buffer::unpin_page(bp, f, false);
                    return cat, false;
                }
                let r_i = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let t_i = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let pmask = raw[pos]; pos = pos + 1;
                if r_i >= 0 && r_i < cat.role_count && t_i >= 0 && t_i < cat.table_count {
                    cat.roles[r_i].table_privs[t_i] = pmask;
                }
            }
        }
    }
    // Optional per-column DEFAULT values section ("DEF1").
    if pos + 8 <= raw.len && codec::get_u32le(raw, pos) == 0x31464544 {
        pos = pos + 4;
        let dcnt = codec::get_u32le(raw, pos) as i64;
        pos = pos + 4;
        if dcnt >= 0 && dcnt <= MAX_TABLES * 4 {
            for _ in dcnt {
                if pos + 9 > raw.len {
                    buffer::unpin_page(bp, f, false);
                    return cat, false;
                }
                let t_i = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let c_i = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                let dkind = raw[pos]; pos = pos + 1;
                var d = empty_default();
                d.col_idx = c_i;
                d.kind = dkind;
                if dkind == 1 {
                    if pos + 8 > raw.len { buffer::unpin_page(bp, f, false); return cat, false; }
                    d.int_val = codec::get_u64le(raw, pos) as! i64; pos = pos + 8;
                } else if dkind == 5 {
                    if pos + 8 > raw.len { buffer::unpin_page(bp, f, false); return cat, false; }
                    d.float_val = pal_io::u64_to_f64(codec::get_u64le(raw, pos)); pos = pos + 8;
                } else if dkind == 3 {
                    if pos + 1 > raw.len { buffer::unpin_page(bp, f, false); return cat, false; }
                    d.bool_val = raw[pos] != 0; pos = pos + 1;
                } else if dkind == 2 {
                    if pos + 4 > raw.len { buffer::unpin_page(bp, f, false); return cat, false; }
                    let tlen = codec::get_u32le(raw, pos) as i64; pos = pos + 4;
                    if tlen < 0 || tlen > 64 || pos + tlen > raw.len { buffer::unpin_page(bp, f, false); return cat, false; }
                    d.text_len = copy_name(d.text[0..64], raw[pos..pos + tlen]); pos = pos + tlen;
                }
                if t_i >= 0 && t_i < cat.table_count && c_i >= 0 && c_i < cat.tables[t_i].col_count && cat.tables[t_i].default_count < 4 {
                    cat.tables[t_i].defaults[cat.tables[t_i].default_count] = d;
                    cat.tables[t_i].default_count = cat.tables[t_i].default_count + 1;
                }
            }
        }
    }
    buffer::unpin_page(bp, f, false);
    return cat, true;
}
