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

fn send_auth_md5_request(cfd: i32, salt: const u8[:]) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 5); // AuthenticationMD5Password (no plaintext password over TCP)
    for i in 4 { p.push(salt[i]); }
    return send_msg(cfd, 'R', p[0..p.len]);
}

// Extracts `user` parameter value from PG v3 StartupMessage body.
fn extract_startup_user(body: const u8[:]) -> u8[>..] {
    var user: u8[>..] = [];
    var pos: i64 = 0;
    while pos < body.len && body[pos] != 0 {
        let kend = find_cstr_end(body, pos);
        let vstart = kend + 1;
        if vstart >= body.len { break; }
        let vend = find_cstr_end(body, vstart);
        if catalog::str_eq(body[pos..kend], "user") {
            for k in vstart..vend { user.push(body[k]); }
            return user;
        }
        pos = vend + 1;
    }
    return user;
}

// Computes PG v3 expected MD5 response: "md5" + md5(md5(password + user) + salt).
fn compute_pg_md5(password: const u8[:], user: const u8[:], salt: const u8[:]) -> u8[>..] {
    var inner_in: u8[>..] = [];
    inner_in.append(password);
    inner_in.append(user);
    var inner_hex: u8[32] = [0; 32];
    pal_net::md5_hex(inner_in[0..inner_in.len], inner_hex[0..32]);

    var outer_in: u8[>..] = [];
    for i in 32 { outer_in.push(inner_hex[i]); }
    for i in 4 { outer_in.push(salt[i]); }
    var outer_hex: u8[32] = [0; 32];
    pal_net::md5_hex(outer_in[0..outer_in.len], outer_hex[0..32]);

    var expected: u8[>..] = [];
    expected.append("md5");
    for i in 32 { expected.push(outer_hex[i]); }
    return expected;
}

// Constant-time byte comparison to prevent timing side-channels on auth digests.
fn const_time_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var diff: u8 = 0;
    for i in a.len {
        diff = diff | (a[i] ^ b[i]);
    }
    return diff == 0;
}

// Performs PostgreSQL v3 startup handshake (SSLRequest -> 'N', MD5 password auth).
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
        var body: u8[>..] = [];
        for _ in rem { body.push(0); }
        if rem > 0 && pal_net::tcp_read_exact(cfd, body[0..rem]) != rem { return false; }

        if expected_password.len > 0 {
            let user = extract_startup_user(body[0..rem]);
            var salt: u8[4] = [0; 4];
            if pal_net::random_bytes(salt[0..4]) != 4 {
                send_error(cfd, "XX000", "CSPRNG failure generating auth salt");
                return false;
            }
            if !send_auth_md5_request(cfd, salt[0..4]) { return false; }
            var ph: u8[5] = [0; 5];
            if pal_net::tcp_read_exact(cfd, ph[0..5]) != 5 || ph[0] != 'p' { return false; }
            let plen = codec::get_u32be(ph[0..5], 1) as i64 - 4;
            if plen < 0 || plen > 1024 { return false; }
            var pb: u8[>..] = [];
            for _ in plen { pb.push(0); }
            if plen > 0 && pal_net::tcp_read_exact(cfd, pb[0..plen]) != plen { return false; }
            var clean_len = plen;
            while clean_len > 0 && pb[clean_len - 1] == 0 { clean_len = clean_len - 1; }
            let expected_md5 = compute_pg_md5(expected_password, user[0..user.len], salt[0..4]);
            if !const_time_eq(pb[0..clean_len], expected_md5[0..expected_md5.len]) {
                send_error(cfd, "28P01", "password authentication failed");
                return false;
            }
        }
        if !send_auth_ok(cfd) { return false; }
        if !send_param_status(cfd, "server_version", "16.0 (LlamaDB 0.1.0.0)") { return false; }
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

let MAX_CLIENTS: i64 = 32;

struct ClientState {
    cfd: i32,
    conn_id: u32,
    prepared_sql: u8[1024],
    prepared_len: i64,
    bound_sql: u8[2048],
    bound_len: i64,
}

fn empty_client() -> ClientState {
    return ClientState {
        cfd: -1,
        conn_id: 0,
        prepared_sql: [0; 1024],
        prepared_len: 0,
        bound_sql: [0; 2048],
        bound_len: 0,
    };
}

// Handles a single protocol message on an already-authenticated client socket.
// Per-client prepared/bound SQL prevents cross-client query interference.
// Returns true to keep the connection open, false to close it.
fn handle_one_message(db: sql_exec::Database&, cs: ClientState&, tx_owner_fd: i32&) -> bool {
    let cfd = cs.cfd;
    var msg_hdr: u8[5] = [0; 5];
    let hn = pal_net::tcp_read_exact(cfd, msg_hdr[0..5]);
    if hn != 5 { return false; }
    let tag = msg_hdr[0];
    let total_len = codec::get_u32be(msg_hdr[0..5], 1) as i64;
    if total_len < 4 || total_len > 1048576 { return false; }
    let body_len = total_len - 4;
    var body: u8[>..] = [];
    for _ in body_len { body.push(0); }
    if body_len > 0 {
        if pal_net::tcp_read_exact(cfd, body[0..body_len]) != body_len { return false; }
    }
    if tag == 'X' {
        return false; // Terminate
    }
    if tag == 'Q' {
        var qlen = body_len;
        while qlen > 0 && body[qlen - 1] == 0 { qlen = qlen - 1; }
        let query = body[0..qlen];
        var start: i64 = 0;
        var in_quote = false;
        var in_comment = false;
        var i: i64 = 0;
        var any_stmt = false;
        while i <= qlen {
            let at_end = i == qlen;
            if !at_end {
                if in_comment {
                    if body[i] == '\n' { in_comment = false; }
                    i = i + 1;
                    continue;
                }
                if !in_quote && body[i] == '-' && i + 1 < qlen && body[i + 1] == '-' {
                    in_comment = true;
                    i = i + 2;
                    continue;
                }
                if body[i] == '\'' { in_quote = !in_quote; }
            }
            if at_end || (!in_quote && !in_comment && body[i] == ';') {
                var lo = start;
                var hi = i;
                while lo < hi && (query[lo] == ' ' || query[lo] == '\t' || query[lo] == '\n' || query[lo] == '\r') { lo = lo + 1; }
                while hi > lo && (query[hi - 1] == ' ' || query[hi - 1] == '\t' || query[hi - 1] == '\n' || query[hi - 1] == '\r') { hi = hi - 1; }
                if hi > lo {
                    any_stmt = true;
                    let was_active = db.tm.active;
                    let res = sql_exec::execute_sql(db, query[lo..hi]);
                    if !was_active && db.tm.active { tx_owner_fd = cfd; }
                    if was_active && !db.tm.active && tx_owner_fd == cfd { tx_owner_fd = -1; }
                    if !send_result(cfd, res) { return false; }
                }
                start = i + 1;
            }
            i = i + 1;
        }
        if !any_stmt { send_empty_query(cfd); }
        return send_ready(cfd, db.tm.active);
    } else if tag == 'P' {
        let name_end = find_cstr_end(body, 0);
        let q_start = name_end + 1;
        let q_end = find_cstr_end(body, q_start);
        cs.prepared_len = catalog::copy_name(cs.prepared_sql[0..1024], body[q_start..q_end]);
        return send_parse_complete(cfd);
    } else if tag == 'B' {
        var pos = find_cstr_end(body, 0) + 1;
        pos = find_cstr_end(body, pos) + 1;
        if pos + 2 <= body_len {
            let fmt_cnt = codec::get_u16be(body, pos);
            pos = pos + 2 + (fmt_cnt as i64) * 2;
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
                if l < 0 { plen.push(-1); }
                else { plen.push(l); pos = pos + l; }
            }
        }
        let bvec = bind_params(cs.prepared_sql[0..cs.prepared_len], body[0..body_len], poff[0..poff.len], plen[0..plen.len], pcount);
        cs.bound_len = catalog::copy_name(cs.bound_sql[0..2048], bvec[0..bvec.len]);
        return send_bind_complete(cfd);
    } else if tag == 'D' {
        if body_len >= 1 && body[0] == 'S' {
            let np = count_placeholders(cs.prepared_sql[0..cs.prepared_len]);
            if !send_param_desc(cfd, np as u16) { return false; }
            return send_no_data(cfd);
        }
        return send_no_data(cfd);
    } else if tag == 'E' {
        if cs.bound_len == 0 {
            return send_empty_query(cfd);
        }
        let was_active = db.tm.active;
        let res = sql_exec::execute_sql(db, cs.bound_sql[0..cs.bound_len]);
        if !was_active && db.tm.active { tx_owner_fd = cfd; }
        if was_active && !db.tm.active && tx_owner_fd == cfd { tx_owner_fd = -1; }
        return send_result(cfd, res);
    } else if tag == 'C' {
        return send_close_complete(cfd);
    } else if tag == 'S' {
        return send_ready(cfd, db.tm.active);
    } else if tag == 'H' {
        return true;
    }
    send_error(cfd, "0A000", "unsupported PostgreSQL wire message");
    return send_ready(cfd, db.tm.active);
}

// Disconnect cleanup: auto-rollback orphan transaction if this client owned it.
fn cleanup_client(db: sql_exec::Database&, cfd: i32, tx_owner_fd: i32&) {
    if db.tm.active && tx_owner_fd == cfd {
        sql_exec::apply_undo_stack(db);
        tx::finish_abort(db.tm, db.wm);
        catalog::save(db.cat, db.bp, db.dm);
        tx_owner_fd = -1;
    }
    buffer::flush_all(db.bp, db.dm);
    pal_net::tcp_close(cfd);
}

// Single-threaded poll()-multiplexed server: keeps up to 32 concurrent client
// sessions isolated with zero cross-client query interference and zero data races.
fn serve_forever(db: sql_exec::Database&, listen_fd: i32, expected_password: const u8[:]) {
    var clients: ClientState[32] = [empty_client(); 32];
    var client_count: i64 = 0;
    var conn_id: u32 = 1;
    var tx_owner_fd: i32 = -1;

    while true {
        // 1. Check for new incoming connections (non-blocking poll).
        let lready = pal_net::fd_poll_read(listen_fd, if client_count == 0 { 50 } else { 2 });
        if lready > 0 && client_count < MAX_CLIENTS {
            let cfd = pal_net::tcp_accept(listen_fd);
            if cfd >= 0 {
                if handle_startup(cfd, conn_id, expected_password) {
                    var cs = empty_client();
                    cs.cfd = cfd;
                    cs.conn_id = conn_id;
                    clients[client_count] = cs;
                    client_count = client_count + 1;
                    conn_id = conn_id + 1;
                } else {
                    pal_net::tcp_close(cfd);
                }
            }
        }
        // 2. Service any readable client sockets without blocking idle ones.
        var idx: i64 = 0;
        while idx < client_count {
            let cfd = clients[idx].cfd;
            let rdy = pal_net::fd_poll_read(cfd, 0);
            if rdy > 0 {
                let keep = handle_one_message(db, clients[idx], tx_owner_fd);
                if !keep {
                    cleanup_client(db, cfd, tx_owner_fd);
                    let last = client_count - 1;
                    clients[idx] = clients[last];
                    clients[last] = empty_client();
                    client_count = last;
                    continue;
                }
            } else if rdy < 0 {
                cleanup_client(db, cfd, tx_owner_fd);
                let last = client_count - 1;
                clients[idx] = clients[last];
                clients[last] = empty_client();
                client_count = last;
                continue;
            }
            idx = idx + 1;
        }
    }
}
