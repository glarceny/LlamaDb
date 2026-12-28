// LlamaDB Network — PostgreSQL Wire Protocol v3 Server (pure Goose)
//
// Enables external developers to connect to LlamaDB using standard PostgreSQL
// clients (psql, DBeaver, psycopg, node-postgres, pgx) over TCP.
// Internal storage/execution remains 100% LlamaDB (Goose, flat structs, zero GC).
namespace pgwire;

let SSL_REQUEST_CODE: u32 = 80877103;
let PROTO_V3_CODE: u32 = 196608;

// Standard PostgreSQL type OIDs
let OID_BOOL: u32 = 16;
let OID_INT8: u32 = 20;
let OID_TEXT: u32 = 25;

fn push_u16be(buf: u8[>..]&, val: u16) {
    var b: u8[2] = [0; 2];
    codec::put_u16be(b[0..2], 0, val);
    buf.push(b[0]);
    buf.push(b[1]);
}

fn push_u32be(buf: u8[>..]&, val: u32) {
    var b: u8[4] = [0; 4];
    codec::put_u32be(b[0..4], 0, val);
    for i in 4 { buf.push(b[i]); }
}

fn push_cstr(buf: u8[>..]&, s: const u8[:]) {
    for i in s.len { buf.push(s[i]); }
    buf.push(0);
}

fn send_msg(cfd: i32, tag: u8, payload: const u8[:]) -> bool {
    var pkt: u8[>..] = [];
    pkt.push(tag);
    push_u32be(pkt, (payload.len + 4) as u32);
    for i in payload.len { pkt.push(payload[i]); }
    return pal_net::tcp_write_all(cfd, pkt[0..pkt.len]) == pkt.len;
}

fn send_auth_ok(cfd: i32) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 0); // AuthenticationOk
    return send_msg(cfd, 'R', p[0..p.len]);
}

fn send_param_status(cfd: i32, key: const u8[:], val: const u8[:]) -> bool {
    var p: u8[>..] = [];
    push_cstr(p, key);
    push_cstr(p, val);
    return send_msg(cfd, 'S', p[0..p.len]);
}

fn send_backend_key(cfd: i32, pid: u32, secret: u32) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, pid);
    push_u32be(p, secret);
    return send_msg(cfd, 'K', p[0..p.len]);
}

fn send_ready(cfd: i32, in_tx: bool) -> bool {
    var p: u8[1] = [if in_tx { 'T' } else { 'I' }];
    return send_msg(cfd, 'Z', p[0..1]);
}

fn send_cmd_complete(cfd: i32, tag: const u8[:]) -> bool {
    var p: u8[>..] = [];
    push_cstr(p, tag);
    return send_msg(cfd, 'C', p[0..p.len]);
}

fn send_error(cfd: i32, code: const u8[:], msg: const u8[:]) -> bool {
    var p: u8[>..] = [];
    p.push('S'); push_cstr(p, "ERROR");
    p.push('V'); push_cstr(p, "ERROR");
    p.push('C'); push_cstr(p, code);
    p.push('M'); push_cstr(p, msg);
    p.push(0); // terminator
    return send_msg(cfd, 'E', p[0..p.len]);
}

fn oid_for_col_type(ct: u8) -> u32, i32 {
    if ct == catalog::COL_INT { return OID_INT8, 8; }
    if ct == catalog::COL_BOOL { return OID_BOOL, 1; }
    return OID_TEXT, -1;
}

fn send_result(cfd: i32, res: const sql_exec::QueryResult&) -> bool {
    if !res.ok {
        return send_error(cfd, "42601", res.message[0..res.msg_len]);
    }
    if res.col_count == 0 {
        return send_cmd_complete(cfd, res.message[0..res.msg_len]);
    }
    // RowDescription ('T')
    var rd: u8[>..] = [];
    push_u16be(rd, res.col_count as u16);
    for c in res.col_count {
        push_cstr(rd, res.col_names[c].data[0..res.col_names[c].len]);
        push_u32be(rd, 0);    // table OID
        push_u16be(rd, 0);    // column attr number
        let oid, typlen = oid_for_col_type(res.col_types[c]);
        push_u32be(rd, oid);
        push_u16be(rd, typlen as! u16);
        push_u32be(rd, 0xFFFFFFFF); // type modifier (-1)
        push_u16be(rd, 0);          // format code: text
    }
    if !send_msg(cfd, 'T', rd[0..rd.len]) { return false; }

    // DataRow ('D')
    var txt: u8[>..] = [];
    for r in res.rows.len {
        var dr: u8[>..] = [];
        push_u16be(dr, res.col_count as u16);
        for c in res.col_count {
            let v = res.rows[r].values[c];
            if v.kind == sql_ast::VAL_NULL {
                push_u32be(dr, 0xFFFFFFFF); // SQL NULL (-1)
            } else {
                txt.clear();
                if v.kind == sql_ast::VAL_INT {
                    format(txt, v.int_val);
                } else if v.kind == sql_ast::VAL_BOOL {
                    txt.append(if v.bool_val { "t" } else { "f" });
                } else {
                    txt.append(v.text[0..v.text_len]);
                }
                push_u32be(dr, txt.len as u32);
                for k in txt.len { dr.push(txt[k]); }
            }
        }
        if !send_msg(cfd, 'D', dr[0..dr.len]) { return false; }
    }

    var tag: u8[>..] = [];
    format(tag, "SELECT ", res.rows.len);
    return send_cmd_complete(cfd, tag);
}

fn send_auth_cleartext_request(cfd: i32) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 3); // AuthenticationCleartextPassword
    return send_msg(cfd, 'R', p[0..p.len]);
}

// Performs PostgreSQL v3 startup handshake (SSLRequest -> 'N', optional password auth).
fn handle_startup(cfd: i32, conn_id: u32, expected_password: const u8[:]) -> bool {
    var hdr8: u8[8] = [0; 8];
    for _ in 4 {
        let n = pal_net::tcp_read_exact(cfd, hdr8[0..8]);
        if n != 8 { return false; }
        let msg_len = codec::get_u32be(hdr8[0..8], 0) as i64;
        let proto = codec::get_u32be(hdr8[0..8], 4);
        if proto == SSL_REQUEST_CODE {
            var no_ssl: u8[1] = ['N'];
            if pal_net::tcp_write_all(cfd, no_ssl[0..1]) != 1 { return false; }
            continue;
        }
        if proto != PROTO_V3_CODE || msg_len < 8 || msg_len > 65536 {
            return false;
        }
        let rem = msg_len - 8;
        if rem > 0 {
            var body: u8[>..] = [];
            for _ in rem { body.push(0); }
            if pal_net::tcp_read_exact(cfd, body[0..rem]) != rem { return false; }
        }
        if expected_password.len > 0 {
            if !send_auth_cleartext_request(cfd) { return false; }
            var ph: u8[5] = [0; 5];
            if pal_net::tcp_read_exact(cfd, ph[0..5]) != 5 || ph[0] != 'p' { return false; }
            let plen = codec::get_u32be(ph[0..5], 1) as i64 - 4;
            if plen < 0 || plen > 1024 { return false; }
            var pb: u8[>..] = [];
            for _ in plen { pb.push(0); }
            if plen > 0 && pal_net::tcp_read_exact(cfd, pb[0..plen]) != plen { return false; }
            var clean_len = plen;
            while clean_len > 0 && pb[clean_len - 1] == 0 { clean_len = clean_len - 1; }
            if !catalog::str_eq(pb[0..clean_len], expected_password) {
                send_error(cfd, "28P01", "password authentication failed");
                return false;
            }
        }
        if !send_auth_ok(cfd) { return false; }
        if !send_param_status(cfd, "server_version", "16.0 (LlamaDB 0.0.1.0)") { return false; }
        if !send_param_status(cfd, "client_encoding", "UTF8") { return false; }
        if !send_param_status(cfd, "standard_conforming_strings", "on") { return false; }
        if !send_backend_key(cfd, conn_id, 424242) { return false; }
        return send_ready(cfd, false);
    }
    return false;
}

fn send_empty_query(cfd: i32) -> bool {
    var empty: u8[0] = [];
    return send_msg(cfd, 'I', empty[0..0]);
}

fn send_parse_complete(cfd: i32) -> bool {
    var empty: u8[0] = [];
    return send_msg(cfd, '1', empty[0..0]);
}

fn send_bind_complete(cfd: i32) -> bool {
    var empty: u8[0] = [];
    return send_msg(cfd, '2', empty[0..0]);
}

fn send_close_complete(cfd: i32) -> bool {
    var empty: u8[0] = [];
    return send_msg(cfd, '3', empty[0..0]);
}

fn send_no_data(cfd: i32) -> bool {
    var empty: u8[0] = [];
    return send_msg(cfd, 'n', empty[0..0]);
}

fn send_param_desc(cfd: i32, param_count: u16) -> bool {
    var p: u8[>..] = [];
    push_u16be(p, param_count);
    for _ in param_count {
        push_u32be(p, 0); // unspecified OID, inferred from SQL
    }
    return send_msg(cfd, 't', p[0..p.len]);
}

fn find_cstr_end(buf: const u8[:], start: i64) -> i64 {
    var i = start;
    while i < buf.len && buf[i] != 0 { i = i + 1; }
    return i;
}

// Counts highest $N placeholder (1-based) outside single-quoted literals.
fn count_placeholders(sql: const u8[:]) -> i64 {
    var max_p: i64 = 0;
    var in_q = false;
    var i: i64 = 0;
    while i < sql.len {
        if sql[i] == '\'' { in_q = !in_q; i = i + 1; continue; }
        if !in_q && sql[i] == '$' && i + 1 < sql.len && sql[i + 1] >= '1' && sql[i + 1] <= '9' {
            var n: i64 = 0;
            var j = i + 1;
            while j < sql.len && sql[j] >= '0' && sql[j] <= '9' {
                n = n * 10 + (sql[j] - '0');
                j = j + 1;
            }
            if n > max_p { max_p = n; }
            i = j;
            continue;
        }
        i = i + 1;
    }
    return max_p;
}

fn is_raw_literal(s: const u8[:]) -> bool {
    if s.len == 0 { return false; }
    if catalog::str_eq_ci(s, "TRUE") || catalog::str_eq_ci(s, "FALSE") { return true; }
    var i: i64 = 0;
    if s[0] == '-' {
        if s.len == 1 { return false; }
        i = 1;
    }
    while i < s.len {
        if s[i] < '0' || s[i] > '9' { return false; }
        i = i + 1;
    }
    return true;
}

// Substitutes $1, $2, ... safely into a SQL string using text-format Bind params.
fn bind_params(
    tmpl: const u8[:],
    param_buf: const u8[:],
    param_off: const i64[:],
    param_len: const i64[:],
    param_count: i64
) -> u8[>..] {
    var out: u8[>..] = [];
    var in_q = false;
    var i: i64 = 0;
    while i < tmpl.len {
        if tmpl[i] == '\'' {
            in_q = !in_q;
            out.push(tmpl[i]);
            i = i + 1;
            continue;
        }
        if !in_q && tmpl[i] == '$' && i + 1 < tmpl.len && tmpl[i + 1] >= '1' && tmpl[i + 1] <= '9' {
            var n: i64 = 0;
            var j = i + 1;
            while j < tmpl.len && tmpl[j] >= '0' && tmpl[j] <= '9' {
                n = n * 10 + (tmpl[j] - '0');
                j = j + 1;
            }
            if n >= 1 && n <= param_count {
                let idx = n - 1;
                let pl = param_len[idx];
                if pl >= 0 {
                    let pv = param_buf[param_off[idx]..param_off[idx] + pl];
                    if is_raw_literal(pv) {
                        out.append(pv);
                    } else {
                        out.push('\'');
                        for k in pv.len {
                            if pv[k] == '\'' { out.push('\''); }
                            out.push(pv[k]);
                        }
                        out.push('\'');
                    }
                }
                i = j;
                continue;
            }
        }
        out.push(tmpl[i]);
        i = i + 1;
    }
    return out;
}

// Serves a single client session until disconnect ('X' or EOF).
// Supports both Simple Query ('Q') and Extended Query ('P','B','D','E','S','C','H').
fn serve_client(db: sql_exec::Database&, cfd: i32, conn_id: u32, expected_password: const u8[:]) {
    if !handle_startup(cfd, conn_id, expected_password) {
        pal_net::tcp_close(cfd);
        return;
    }
    var prepared_sql: u8[>..] = [];
    var bound_sql: u8[>..] = [];
    var msg_hdr: u8[5] = [0; 5];
    while true {
        let hn = pal_net::tcp_read_exact(cfd, msg_hdr[0..5]);
        if hn != 5 { break; }
        let tag = msg_hdr[0];
        let total_len = codec::get_u32be(msg_hdr[0..5], 1) as i64;
        if total_len < 4 || total_len > 1048576 { break; }
        let body_len = total_len - 4;
        var body: u8[>..] = [];
        for _ in body_len { body.push(0); }
        if body_len > 0 {
            if pal_net::tcp_read_exact(cfd, body[0..body_len]) != body_len { break; }
        }
        if tag == 'X' {
            break; // Terminate
        }
        if tag == 'Q' {
            var qlen = body_len;
            while qlen > 0 && body[qlen - 1] == 0 { qlen = qlen - 1; }
            let query = body[0..qlen];
            var start: i64 = 0;
            var in_quote = false;
            var i: i64 = 0;
            var any_stmt = false;
            while i <= qlen {
                let at_end = i == qlen;
                if !at_end && body[i] == '\'' { in_quote = !in_quote; }
                if at_end || (!in_quote && body[i] == ';') {
                    var lo = start;
                    var hi = i;
                    while lo < hi && (query[lo] == ' ' || query[lo] == '\t' || query[lo] == '\n' || query[lo] == '\r') { lo = lo + 1; }
                    while hi > lo && (query[hi - 1] == ' ' || query[hi - 1] == '\t' || query[hi - 1] == '\n' || query[hi - 1] == '\r') { hi = hi - 1; }
                    if hi > lo {
                        any_stmt = true;
                        let res = sql_exec::execute_sql(db, query[lo..hi]);
                        if !send_result(cfd, res) {
                            pal_net::tcp_close(cfd);
                            return;
                        }
                    }
                    start = i + 1;
                }
                i = i + 1;
            }
            if !any_stmt { send_empty_query(cfd); }
            if !send_ready(cfd, db.tm.active) { break; }
        } else if tag == 'P' {
            // Parse: stmt_name\0 query\0 int16 num_param_types [int32 oids...]
            let name_end = find_cstr_end(body, 0);
            let q_start = name_end + 1;
            let q_end = find_cstr_end(body, q_start);
            prepared_sql.clear();
            for k in q_start..q_end { prepared_sql.push(body[k]); }
            if !send_parse_complete(cfd) { break; }
        } else if tag == 'B' {
            // Bind: portal\0 stmt\0 int16 fmt_count [fmt...] int16 param_count [len + bytes...]
            var pos = find_cstr_end(body, 0) + 1; // skip portal
            pos = find_cstr_end(body, pos) + 1;   // skip stmt name
            if pos + 2 <= body_len {
                let fmt_cnt = codec::get_u16be(body, pos) as i64;
                pos = pos + 2 + fmt_cnt * 2;
            }
            var pcount: i64 = 0;
            var poff: i64[>..] = [];
            var plen: i64[>..] = [];
            if pos + 2 <= body_len {
                pcount = codec::get_u16be(body, pos);
                pos = pos + 2;
                for _ in pcount {
                    if pos + 4 > body_len { break; }
                    let l = codec::get_u32be(body, pos) as! i32;
                    pos = pos + 4;
                    poff.push(pos);
                    if l < 0 {
                        plen.push(-1);
                    } else {
                        plen.push(l);
                        pos = pos + l;
                    }
                }
            }
            bound_sql = bind_params(prepared_sql[0..prepared_sql.len], body[0..body_len], poff[0..poff.len], plen[0..plen.len], pcount);
            if !send_bind_complete(cfd) { break; }
        } else if tag == 'D' {
            // Describe: 'S' (statement) or 'P' (portal)
            if body_len >= 1 && body[0] == 'S' {
                let np = count_placeholders(prepared_sql[0..prepared_sql.len]);
                if !send_param_desc(cfd, np as u16) { break; }
                if !send_no_data(cfd) { break; }
            } else {
                if !send_no_data(cfd) { break; }
            }
        } else if tag == 'E' {
            // Execute: portal\0 int32 max_rows
            if bound_sql.len == 0 {
                send_empty_query(cfd);
            } else {
                let res = sql_exec::execute_sql(db, bound_sql[0..bound_sql.len]);
                if !send_result(cfd, res) {
                    pal_net::tcp_close(cfd);
                    return;
                }
            }
        } else if tag == 'C' {
            if !send_close_complete(cfd) { break; }
        } else if tag == 'S' {
            if !send_ready(cfd, db.tm.active) { break; }
        } else if tag == 'H' {
            // Flush: nothing buffered
        } else {
            send_error(cfd, "0A000", "unsupported PostgreSQL wire message");
            send_ready(cfd, db.tm.active);
        }
    }
    buffer::flush_all(db.bp, db.dm);
    pal_net::tcp_close(cfd);
}
