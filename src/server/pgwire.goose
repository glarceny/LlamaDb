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
            txt.clear();
            let v = res.rows[r].values[c];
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
        if !send_msg(cfd, 'D', dr[0..dr.len]) { return false; }
    }

    var tag: u8[>..] = [];
    format(tag, "SELECT ", res.rows.len);
    return send_cmd_complete(cfd, tag);
}

// Performs PostgreSQL v3 startup handshake (including SSLRequest -> 'N').
fn handle_startup(cfd: i32, conn_id: u32) -> bool {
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
        if !send_auth_ok(cfd) { return false; }
        if !send_param_status(cfd, "server_version", "16.0 (LlamaDB 0.0.1.0)") { return false; }
        if !send_param_status(cfd, "client_encoding", "UTF8") { return false; }
        if !send_param_status(cfd, "standard_conforming_strings", "on") { return false; }
        if !send_backend_key(cfd, conn_id, 424242) { return false; }
        return send_ready(cfd, false);
    }
    return false;
}

// Serves a single client session until disconnect ('X' or EOF).
fn serve_client(db: sql_exec::Database&, cfd: i32, conn_id: u32) {
    if !handle_startup(cfd, conn_id) {
        pal_net::tcp_close(cfd);
        return;
    }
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
            // Strip trailing NUL byte.
            var qlen = body_len;
            while qlen > 0 && body[qlen - 1] == 0 { qlen = qlen - 1; }
            let query = body[0..qlen];
            // Support semicolon-separated multi-statements cleanly.
            var start: i64 = 0;
            var in_quote = false;
            var i: i64 = 0;
            while i <= qlen {
                let at_end = i == qlen;
                if !at_end && body[i] == '\'' { in_quote = !in_quote; }
                if at_end || (!in_quote && body[i] == ';') {
                    // Trim whitespace
                    var lo = start;
                    var hi = i;
                    while lo < hi && (query[lo] == ' ' || query[lo] == '\t' || query[lo] == '\n' || query[lo] == '\r') { lo = lo + 1; }
                    while hi > lo && (query[hi - 1] == ' ' || query[hi - 1] == '\t' || query[hi - 1] == '\n' || query[hi - 1] == '\r') { hi = hi - 1; }
                    if hi > lo {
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
            if !send_ready(cfd, db.tm.active) { break; }
        } else {
            // Graceful error for extended protocol / unsupported message types.
            send_error(cfd, "0A000", "LlamaDB supports Simple Query protocol ('Q') in current build");
            send_ready(cfd, db.tm.active);
        }
    }
    // Flush dirty pages cleanly on client disconnect.
    buffer::flush_all(db.bp, db.dm);
    pal_net::tcp_close(cfd);
}
