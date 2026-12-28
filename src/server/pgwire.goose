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
let OID_FLOAT8: u32 = 701;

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

fn append_msg(out: u8[>..]&, tag: u8, payload: const u8[:]) {
    out.push(tag);
    push_u32be(out, (payload.len + 4) as u32);
    for i in payload.len { out.push(payload[i]); }
}

fn send_msg(cfd: i32, tag: u8, payload: const u8[:]) -> bool {
    var pkt: u8[>..] = [];
    append_msg(pkt, tag, payload);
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

fn append_error(out: u8[>..]&, code: const u8[:], msg: const u8[:]) {
    var p: u8[>..] = [];
    p.push('S'); push_cstr(p, "ERROR");
    p.push('V'); push_cstr(p, "ERROR");
    p.push('C'); push_cstr(p, code);
    p.push('M'); push_cstr(p, msg);
    p.push(0); // terminator
    append_msg(out, 'E', p[0..p.len]);
}

fn send_error(cfd: i32, code: const u8[:], msg: const u8[:]) -> bool {
    var out: u8[>..] = [];
    append_error(out, code, msg);
    return pal_net::tcp_write_all(cfd, out[0..out.len]) == out.len;
}

fn oid_for_col_type(ct: u8) -> u32, i32 {
    if ct == catalog::COL_INT { return OID_INT8, 8; }
    if ct == catalog::COL_FLOAT { return OID_FLOAT8, 8; }
    if ct == catalog::COL_BOOL { return OID_BOOL, 1; }
    return OID_TEXT, -1;
}

fn append_result(out: u8[>..]&, res: const sql_exec::QueryResult&) {
    if !res.ok {
        append_error(out, "42601", res.message[0..res.msg_len]);
        return;
    }
    if res.col_count == 0 {
        out.push('C');
        push_u32be(out, (res.msg_len + 1 + 4) as u32);
        for i in res.msg_len { out.push(res.message[i]); }
        out.push(0);
        return;
    }

    var rd: u8[>..] = [];
    push_u16be(rd, res.col_count as u16);
    for c in res.col_count {
        push_cstr(rd, res.col_names[c].data[0..res.col_names[c].len]);
        push_u32be(rd, 0);
        push_u16be(rd, 0);
        let oid, typlen = oid_for_col_type(res.col_types[c]);
        push_u32be(rd, oid);
        push_u16be(rd, typlen as! u16);
        push_u32be(rd, 0xFFFFFFFF);
        push_u16be(rd, 0);
    }
    append_msg(out, 'T', rd[0..rd.len]);

    var txt: u8[>..] = [];
    var dr: u8[>..] = [];
    for r in res.rows.len {
        dr.clear();
        push_u16be(dr, res.col_count as u16);
        for c in res.col_count {
            let v = res.rows[r].values[c];
            if v.kind == sql_ast::VAL_NULL {
                push_u32be(dr, 0xFFFFFFFF);
            } else {
                txt.clear();
                if v.kind == sql_ast::VAL_INT {
                    format(txt, v.int_val);
                } else if v.kind == sql_ast::VAL_FLOAT {
                    format(txt, v.float_val);
                } else if v.kind == sql_ast::VAL_BOOL {
                    txt.append(if v.bool_val { "t" } else { "f" });
                } else {
                    txt.append(v.text[0..v.text_len]);
                }
                push_u32be(dr, txt.len as u32);
                for k in txt.len { dr.push(txt[k]); }
            }
        }
        append_msg(out, 'D', dr[0..dr.len]);
    }

    var tag: u8[>..] = [];
    format(tag, "SELECT ", res.rows.len);
    push_cstr(tag, ""); // trailing NUL
    out.push('C');
    push_u32be(out, (tag.len + 4) as u32);
    for i in tag.len { out.push(tag[i]); }
}

fn send_result(cfd: i32, res: const sql_exec::QueryResult&) -> bool {
    var out: u8[>..] = [];
    append_result(out, res);
    return pal_net::tcp_write_all(cfd, out[0..out.len]) == out.len;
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

fn send_auth_sasl_init(cfd: i32) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 10); // AuthenticationSASL
    push_cstr(p, "SCRAM-SHA-256");
    p.push(0); // end of mechanism list
    return send_msg(cfd, 'R', p[0..p.len]);
}

fn send_auth_sasl_continue(cfd: i32, data: const u8[:]) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 11); // AuthenticationSASLContinue
    for i in data.len { p.push(data[i]); }
    return send_msg(cfd, 'R', p[0..p.len]);
}

fn send_auth_sasl_final(cfd: i32, data: const u8[:]) -> bool {
    var p: u8[>..] = [];
    push_u32be(p, 12); // AuthenticationSASLFinal
    for i in data.len { p.push(data[i]); }
    return send_msg(cfd, 'R', p[0..p.len]);
}

// Extracts attribute value for `<key>=...` from comma-separated SCRAM message.
fn scram_get_attr(msg: const u8[:], key: u8) -> u8[>..], bool {
    var out: u8[>..] = [];
    var i: i64 = 0;
    while i < msg.len {
        if i + 1 < msg.len && msg[i] == key && msg[i + 1] == '=' {
            var j = i + 2;
            while j < msg.len && msg[j] != ',' {
                out.push(msg[j]);
                j = j + 1;
            }
            return out, true;
        }
        while i < msg.len && msg[i] != ',' { i = i + 1; }
        i = i + 1;
    }
    return out, false;
}

// Full RFC 5802 / RFC 7677 SCRAM-SHA-256 (PostgreSQL 18 default auth).
fn handle_scram_sha256(cfd: i32, expected_password: const u8[:]) -> bool {
    if !send_auth_sasl_init(cfd) { return false; }

    // 1. Read SASLInitialResponse ('p')
    var ph1: u8[5] = [0; 5];
    if pal_net::tcp_read_exact(cfd, ph1[0..5]) != 5 || ph1[0] != 'p' { return false; }
    let l1 = codec::get_u32be(ph1[0..5], 1) as i64 - 4;
    if l1 < 18 || l1 > 4096 { return false; }
    var b1: u8[>..] = [];
    for _ in l1 { b1.push(0); }
    if pal_net::tcp_read_exact(cfd, b1[0..l1]) != l1 { return false; }

    let mech_end = find_cstr_end(b1, 0);
    if !catalog::str_eq(b1[0..mech_end], "SCRAM-SHA-256") {
        pal_net::sleep_ms(250);
        send_error(cfd, "28000", "unsupported SASL mechanism");
        return false;
    }
    let pos_len = mech_end + 1;
    if pos_len + 4 > l1 { return false; }
    let cf_len = codec::get_u32be(b1, pos_len) as! i32;
    let cf_start = pos_len + 4;
    if cf_len <= 0 || cf_start + cf_len > l1 { return false; }
    let client_first = b1[cf_start..cf_start + cf_len];

    // Validate RFC 5802 GS2 header: must start with "n,," or "y,,".
    if client_first.len < 5 || !((client_first[0] == 'n' || client_first[0] == 'y') && client_first[1] == ',' && client_first[2] == ',') {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "unsupported SCRAM GS2 header");
        return false;
    }
    let client_first_bare = client_first[3..client_first.len];
    let cnonce, cnok = scram_get_attr(client_first_bare, 'r');
    if !cnok || cnonce.len == 0 { return false; }

    // 2. Generate CSPRNG salt (16 bytes) & server nonce (18 bytes)
    var salt_raw: u8[16] = [0; 16];
    var sn_raw: u8[18] = [0; 18];
    if pal_net::random_bytes(salt_raw[0..16]) != 16 { return false; }
    if pal_net::random_bytes(sn_raw[0..18]) != 18 { return false; }
    var salt_b64: u8[24] = [0; 24];
    var sn_b64: u8[24] = [0; 24];
    let salt_b64_len = pal_crypto::base64_encode(salt_raw[0..16], salt_b64[0..24]);
    let sn_b64_len = pal_crypto::base64_encode(sn_raw[0..18], sn_b64[0..24]);
    if salt_b64_len <= 0 || sn_b64_len <= 0 { return false; }

    var combined_nonce: u8[>..] = [];
    for i in cnonce.len { combined_nonce.push(cnonce[i]); }
    for i in sn_b64_len { combined_nonce.push(sn_b64[i]); }

    let iters: i32 = 4096;
    var server_first: u8[>..] = [];
    server_first.append("r=");
    for i in combined_nonce.len { server_first.push(combined_nonce[i]); }
    server_first.append(",s=");
    for i in salt_b64_len { server_first.push(salt_b64[i]); }
    format(server_first, ",i=", iters);
    if !send_auth_sasl_continue(cfd, server_first[0..server_first.len]) { return false; }

    // 3. Read SASLResponse ('p')
    var ph2: u8[5] = [0; 5];
    if pal_net::tcp_read_exact(cfd, ph2[0..5]) != 5 || ph2[0] != 'p' { return false; }
    let l2 = codec::get_u32be(ph2[0..5], 1) as i64 - 4;
    if l2 <= 0 || l2 > 4096 { return false; }
    var cf2: u8[>..] = [];
    for _ in l2 { cf2.push(0); }
    if pal_net::tcp_read_exact(cfd, cf2[0..l2]) != l2 { return false; }

    // Verify nonce matches to prevent replay.
    let r_got, rok = scram_get_attr(cf2[0..l2], 'r');
    if !rok || !const_time_eq(r_got[0..r_got.len], combined_nonce[0..combined_nonce.len]) {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "SCRAM nonce mismatch");
        return false;
    }

    // Locate ",p=" separator.
    var p_pos: i64 = -1;
    var idx: i64 = 0;
    while idx + 2 < l2 {
        if cf2[idx] == ',' && cf2[idx + 1] == 'p' && cf2[idx + 2] == '=' {
            p_pos = idx;
            break;
        }
        idx = idx + 1;
    }
    if p_pos < 0 { return false; }
    let client_final_wo_proof = cf2[0..p_pos];
    let proof_b64 = cf2[p_pos + 3..l2];
    if proof_b64.len != 44 {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "invalid SCRAM proof length");
        return false;
    }
    var client_proof: u8[32] = [0; 32];
    if pal_crypto::base64_decode(proof_b64, client_proof[0..32]) != 32 {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "invalid SCRAM proof encoding");
        return false;
    }

    // 4. Compute SCRAM-SHA-256 keys & AuthMessage
    var salted_pw: u8[32] = [0; 32];
    var client_key: u8[32] = [0; 32];
    var stored_key: u8[32] = [0; 32];
    var client_sig: u8[32] = [0; 32];
    var expected_proof: u8[32] = [0; 32];
    var server_key: u8[32] = [0; 32];
    var server_sig: u8[32] = [0; 32];

    pal_crypto::pbkdf2_sha256(expected_password, salt_raw[0..16], iters, salted_pw[0..32]);
    pal_crypto::hmac_sha256(salted_pw[0..32], "Client Key", client_key[0..32]);
    pal_crypto::sha256(client_key[0..32], stored_key[0..32]);

    var auth_msg: u8[>..] = [];
    for i in client_first_bare.len { auth_msg.push(client_first_bare[i]); }
    auth_msg.push(',');
    for i in server_first.len { auth_msg.push(server_first[i]); }
    auth_msg.push(',');
    for i in client_final_wo_proof.len { auth_msg.push(client_final_wo_proof[i]); }

    pal_crypto::hmac_sha256(stored_key[0..32], auth_msg[0..auth_msg.len], client_sig[0..32]);
    for i in 32 { expected_proof[i] = client_key[i] ^ client_sig[i]; }

    if !const_time_eq(client_proof[0..32], expected_proof[0..32]) {
        // Rate-limit failed auth attempts to slow online brute-force guessing.
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "password authentication failed");
        return false;
    }

    // 5. Mutual authentication: send ServerSignature (v=<base64>)
    pal_crypto::hmac_sha256(salted_pw[0..32], "Server Key", server_key[0..32]);
    pal_crypto::hmac_sha256(server_key[0..32], auth_msg[0..auth_msg.len], server_sig[0..32]);
    var sig_b64: u8[44] = [0; 44];
    let sig_len = pal_crypto::base64_encode(server_sig[0..32], sig_b64[0..44]);
    var server_final: u8[>..] = [];
    server_final.append("v=");
    for i in sig_len { server_final.push(sig_b64[i]); }
    return send_auth_sasl_final(cfd, server_final[0..server_final.len]);
}

// Authenticates a client against a stored SCRAM-SHA-256 verifier (zero plaintext password).
fn handle_scram_sha256_verifier(cfd: i32, salt_raw: const u8[:], iters: i32, stored_key: const u8[:], server_key: const u8[:]) -> bool {
    if !send_auth_sasl_init(cfd) { return false; }

    var ph1: u8[5] = [0; 5];
    if pal_net::tcp_read_exact(cfd, ph1[0..5]) != 5 || ph1[0] != 'p' { return false; }
    let l1 = codec::get_u32be(ph1[0..5], 1) as i64 - 4;
    if l1 < 18 || l1 > 4096 { return false; }
    var b1: u8[>..] = [];
    for _ in l1 { b1.push(0); }
    if pal_net::tcp_read_exact(cfd, b1[0..l1]) != l1 { return false; }

    let mech_end = find_cstr_end(b1, 0);
    if !catalog::str_eq(b1[0..mech_end], "SCRAM-SHA-256") {
        pal_net::sleep_ms(250);
        send_error(cfd, "28000", "unsupported SASL mechanism");
        return false;
    }
    let pos_len = mech_end + 1;
    if pos_len + 4 > l1 { return false; }
    let cf_len = codec::get_u32be(b1, pos_len) as! i32;
    let cf_start = pos_len + 4;
    if cf_len <= 0 || cf_start + cf_len > l1 { return false; }
    let client_first = b1[cf_start..cf_start + cf_len];
    if client_first.len < 5 || !((client_first[0] == 'n' || client_first[0] == 'y') && client_first[1] == ',' && client_first[2] == ',') {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "unsupported SCRAM GS2 header");
        return false;
    }
    let client_first_bare = client_first[3..client_first.len];
    let cnonce, cnok = scram_get_attr(client_first_bare, 'r');
    if !cnok || cnonce.len == 0 { return false; }

    var sn_raw: u8[18] = [0; 18];
    if pal_net::random_bytes(sn_raw[0..18]) != 18 { return false; }
    var salt_b64: u8[24] = [0; 24];
    var sn_b64: u8[24] = [0; 24];
    let salt_b64_len = pal_crypto::base64_encode(salt_raw[0..16], salt_b64[0..24]);
    let sn_b64_len = pal_crypto::base64_encode(sn_raw[0..18], sn_b64[0..24]);
    if salt_b64_len <= 0 || sn_b64_len <= 0 { return false; }

    var combined_nonce: u8[>..] = [];
    for i in cnonce.len { combined_nonce.push(cnonce[i]); }
    for i in sn_b64_len { combined_nonce.push(sn_b64[i]); }

    var server_first: u8[>..] = [];
    server_first.append("r=");
    for i in combined_nonce.len { server_first.push(combined_nonce[i]); }
    server_first.append(",s=");
    for i in salt_b64_len { server_first.push(salt_b64[i]); }
    format(server_first, ",i=", iters);
    if !send_auth_sasl_continue(cfd, server_first[0..server_first.len]) { return false; }

    var ph2: u8[5] = [0; 5];
    if pal_net::tcp_read_exact(cfd, ph2[0..5]) != 5 || ph2[0] != 'p' { return false; }
    let l2 = codec::get_u32be(ph2[0..5], 1) as i64 - 4;
    if l2 <= 0 || l2 > 4096 { return false; }
    var cf2: u8[>..] = [];
    for _ in l2 { cf2.push(0); }
    if pal_net::tcp_read_exact(cfd, cf2[0..l2]) != l2 { return false; }

    let r_got, rok = scram_get_attr(cf2[0..l2], 'r');
    if !rok || !const_time_eq(r_got[0..r_got.len], combined_nonce[0..combined_nonce.len]) {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "SCRAM nonce mismatch");
        return false;
    }
    var p_pos: i64 = -1;
    var idx: i64 = 0;
    while idx + 2 < l2 {
        if cf2[idx] == ',' && cf2[idx + 1] == 'p' && cf2[idx + 2] == '=' {
            p_pos = idx;
            break;
        }
        idx = idx + 1;
    }
    if p_pos < 0 { return false; }
    let client_final_wo_proof = cf2[0..p_pos];
    let proof_b64 = cf2[p_pos + 3..l2];
    if proof_b64.len != 44 {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "invalid SCRAM proof length");
        return false;
    }
    var client_proof: u8[32] = [0; 32];
    if pal_crypto::base64_decode(proof_b64, client_proof[0..32]) != 32 {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "invalid SCRAM proof encoding");
        return false;
    }

    var auth_msg: u8[>..] = [];
    for i in client_first_bare.len { auth_msg.push(client_first_bare[i]); }
    auth_msg.push(',');
    for i in server_first.len { auth_msg.push(server_first[i]); }
    auth_msg.push(',');
    for i in client_final_wo_proof.len { auth_msg.push(client_final_wo_proof[i]); }

    var client_sig: u8[32] = [0; 32];
    var recovered_key: u8[32] = [0; 32];
    var recovered_stored: u8[32] = [0; 32];
    var server_sig: u8[32] = [0; 32];

    pal_crypto::hmac_sha256(stored_key[0..32], auth_msg[0..auth_msg.len], client_sig[0..32]);
    for i in 32 { recovered_key[i] = client_proof[i] ^ client_sig[i]; }
    pal_crypto::sha256(recovered_key[0..32], recovered_stored[0..32]);

    if !const_time_eq(recovered_stored[0..32], stored_key[0..32]) {
        pal_net::sleep_ms(250);
        send_error(cfd, "28P01", "password authentication failed");
        return false;
    }
    pal_crypto::hmac_sha256(server_key[0..32], auth_msg[0..auth_msg.len], server_sig[0..32]);
    var sig_b64: u8[44] = [0; 44];
    let sig_len = pal_crypto::base64_encode(server_sig[0..32], sig_b64[0..44]);
    var server_final: u8[>..] = [];
    server_final.append("v=");
    for i in sig_len { server_final.push(sig_b64[i]); }
    return send_auth_sasl_final(cfd, server_final[0..server_final.len]);
}

// Performs PostgreSQL v3 startup handshake (SSLRequest, SCRAM-SHA-256 auth w/ RBAC role lookup).
fn handle_startup(
    db: sql_exec::Database&,
    cfd: i32,
    conn_id: u32,
    expected_password: const u8[:],
    out_role: u8[64]&,
    out_role_len: i64&,
    out_is_super: bool&,
) -> bool {
    out_role_len = 0;
    out_is_super = true;
    var hdr8: u8[8] = [0; 8];
    for _ in 4 {
        let n = pal_net::tcp_read_exact(cfd, hdr8[0..8]);
        if n != 8 { return false; }
        let msg_len = codec::get_u32be(hdr8[0..8], 0) as i64;
        let proto = codec::get_u32be(hdr8[0..8], 4);
        if proto == SSL_REQUEST_CODE {
            if pal_net::tls_enabled() != 0 {
                var yes_ssl: u8[1] = ['S'];
                if pal_net::tcp_write_all(cfd, yes_ssl[0..1]) != 1 { return false; }
                if pal_net::tls_accept(cfd) != 0 { return false; }
            } else {
                var no_ssl: u8[1] = ['N'];
                if pal_net::tcp_write_all(cfd, no_ssl[0..1]) != 1 { return false; }
            }
            continue;
        }
        if proto != PROTO_V3_CODE || msg_len < 8 || msg_len > 65536 {
            return false;
        }
        let rem = msg_len - 8;
        var body: u8[>..] = [];
        for _ in rem { body.push(0); }
        if rem > 0 && pal_net::tcp_read_exact(cfd, body[0..rem]) != rem { return false; }

        let uname = extract_startup_user(body[0..rem]);
        let ridx = if uname.len > 0 { catalog::find_role(db.cat, uname[0..uname.len]) } else { -1 };
        if ridx >= 0 {
            let rl = db.cat.roles[ridx];
            if !rl.can_login {
                pal_net::sleep_ms(250);
                send_error(cfd, "28000", "role is not permitted to log in");
                return false;
            }
            if rl.has_verifier {
                if !handle_scram_sha256_verifier(cfd, rl.salt[0..16], rl.iters as i32, rl.stored_key[0..32], rl.server_key[0..32]) {
                    return false;
                }
            } else if expected_password.len > 0 {
                if !handle_scram_sha256(cfd, expected_password) { return false; }
            }
            out_role_len = catalog::copy_name(out_role[0..64], rl.name[0..rl.name_len]);
            out_is_super = rl.is_superuser;
        } else {
            // When RBAC roles exist, reject unknown usernames instead of granting superuser.
            let is_bootstrap = uname.len == 0
                || catalog::str_eq_ci(uname[0..uname.len], "llamadb")
                || catalog::str_eq_ci(uname[0..uname.len], "postgres");
            if db.cat.role_count > 0 && !is_bootstrap {
                pal_net::sleep_ms(250);
                send_error(cfd, "28000", "role does not exist");
                return false;
            }
            if expected_password.len > 0 {
                if !handle_scram_sha256(cfd, expected_password) { return false; }
            }
            out_role_len = catalog::copy_name(out_role[0..64], "llamadb");
            out_is_super = true;
        }
        if !send_auth_ok(cfd) { return false; }
        if !send_param_status(cfd, "server_version", "16.0 (LlamaDB 0.1.5.0)") { return false; }
        if !send_param_status(cfd, "client_encoding", "UTF8") { return false; }
        if !send_param_status(cfd, "standard_conforming_strings", "on") { return false; }
        var sec_buf: u8[4] = [0; 4];
        if pal_net::random_bytes(sec_buf[0..4]) != 4 { return false; }
        let cancel_secret = codec::get_u32be(sec_buf[0..4], 0);
        if !send_backend_key(cfd, conn_id, cancel_secret) { return false; }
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
    // Keep leading-zero strings (e.g. '00123', phone numbers) quoted as TEXT,
    // while allowing decimals like '0.5' or '-0.25' as raw FLOAT literals.
    if s.len > 1 && s[0] == '0' && s[1] != '.' { return false; }
    if s.len > 2 && s[0] == '-' && s[1] == '0' && s[2] != '.' { return false; }
    var i: i64 = 0;
    if s[0] == '-' {
        if s.len == 1 { return false; }
        i = 1;
    }
    var seen_dot = false;
    var digits: i64 = 0;
    while i < s.len {
        if s[i] == '.' {
            if seen_dot || digits == 0 || i + 1 >= s.len { return false; }
            seen_dot = true;
        } else if s[i] >= '0' && s[i] <= '9' {
            digits = digits + 1;
        } else {
            return false;
        }
        i = i + 1;
    }
    return digits > 0;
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
                if pl < 0 {
                    out.append("NULL");
                } else {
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
    role_name: u8[64],
    role_len: i64,
    role_is_super: bool,
}

fn empty_client() -> ClientState {
    return ClientState {
        cfd: -1,
        conn_id: 0,
        prepared_sql: [0; 1024],
        prepared_len: 0,
        bound_sql: [0; 2048],
        bound_len: 0,
        role_name: [0; 64],
        role_len: 0,
        role_is_super: true,
    };
}

fn is_ident_char(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

// Finds target table index for a DML statement (SELECT ... FROM t, INSERT INTO t, UPDATE t, DELETE FROM t).
fn find_dml_target_table(db: sql_exec::Database&, q: const u8[:], kw: const u8[:], start: i64) -> i64 {
    var pos = start;
    if catalog::str_eq_ci(kw, "UPDATE") {
        while pos < q.len && (q[pos] == ' ' || q[pos] == '\t' || q[pos] == '\n' || q[pos] == '\r') { pos = pos + 1; }
        let t0 = pos;
        while pos < q.len && is_ident_char(q[pos]) { pos = pos + 1; }
        if pos > t0 { return catalog::find_table(db.cat, q[t0..pos]); }
        return -1;
    }
    let after_kw = if catalog::str_eq_ci(kw, "INSERT") { "INTO" } else { "FROM" };
    var in_q = false;
    while pos < q.len {
        if q[pos] == '\'' { in_q = !in_q; pos = pos + 1; continue; }
        if !in_q && is_ident_char(q[pos]) {
            let w0 = pos;
            while pos < q.len && is_ident_char(q[pos]) { pos = pos + 1; }
            if catalog::str_eq_ci(q[w0..pos], after_kw) {
                while pos < q.len && (q[pos] == ' ' || q[pos] == '\t' || q[pos] == '\n' || q[pos] == '\r') { pos = pos + 1; }
                let t0 = pos;
                while pos < q.len && is_ident_char(q[pos]) { pos = pos + 1; }
                if pos > t0 { return catalog::find_table(db.cat, q[t0..pos]); }
                return -1;
            }
            continue;
        }
        pos = pos + 1;
    }
    return -1;
}

fn check_role_allowed(db: sql_exec::Database&, cs: const ClientState&, q: const u8[:]) -> bool {
    if cs.role_is_super { return true; }
    let ridx = catalog::find_role(db.cat, cs.role_name[0..cs.role_len]);
    if ridx < 0 { return false; }
    if db.cat.roles[ridx].is_superuser { return true; }
    let global_privs = db.cat.roles[ridx].privs;
    // Skip leading whitespace AND `-- ...` line comments before extracting command keyword.
    var lo: i64 = 0;
    while lo < q.len {
        while lo < q.len && (q[lo] == ' ' || q[lo] == '\t' || q[lo] == '\n' || q[lo] == '\r') { lo = lo + 1; }
        if lo + 1 < q.len && q[lo] == '-' && q[lo + 1] == '-' {
            lo = lo + 2;
            while lo < q.len && q[lo] != '\n' { lo = lo + 1; }
            continue;
        }
        break;
    }
    var hi = lo;
    while hi < q.len && ((q[hi] >= 'a' && q[hi] <= 'z') || (q[hi] >= 'A' && q[hi] <= 'Z')) { hi = hi + 1; }
    if hi <= lo { return false; }
    let kw = q[lo..hi];
    // Session / TX control commands are always allowed.
    if catalog::str_eq_ci(kw, "BEGIN") || catalog::str_eq_ci(kw, "COMMIT") || catalog::str_eq_ci(kw, "ROLLBACK") ||
       catalog::str_eq_ci(kw, "SAVEPOINT") || catalog::str_eq_ci(kw, "RELEASE") || catalog::str_eq_ci(kw, "SET") ||
       catalog::str_eq_ci(kw, "RESET") || catalog::str_eq_ci(kw, "SHOW") || catalog::str_eq_ci(kw, "EXPLAIN") ||
       catalog::str_eq_ci(kw, "DESCRIBE") || catalog::str_eq_ci(kw, "DISCARD") {
        return true;
    }
    var needed: u8 = 0;
    if catalog::str_eq_ci(kw, "SELECT") { needed = catalog::PRIV_SELECT; }
    else if catalog::str_eq_ci(kw, "INSERT") { needed = catalog::PRIV_INSERT; }
    else if catalog::str_eq_ci(kw, "UPDATE") { needed = catalog::PRIV_UPDATE; }
    else if catalog::str_eq_ci(kw, "DELETE") { needed = catalog::PRIV_DELETE; }
    else { return false; }
    if (global_privs & needed) != 0 { return true; }
    let ti = find_dml_target_table(db, q, kw, hi);
    if ti < 0 { return false; }
    if (db.cat.roles[ridx].table_privs[ti] & needed) == 0 {
        return false;
    }
    // For SELECT queries, also verify SELECT privilege on every JOIN target table.
    if needed == catalog::PRIV_SELECT {
        var pos = hi;
        var in_q = false;
        while pos < q.len {
            if q[pos] == '\'' { in_q = !in_q; pos = pos + 1; continue; }
            if !in_q && is_ident_char(q[pos]) {
                let w0 = pos;
                while pos < q.len && is_ident_char(q[pos]) { pos = pos + 1; }
                if catalog::str_eq_ci(q[w0..pos], "JOIN") {
                    while pos < q.len && (q[pos] == ' ' || q[pos] == '\t' || q[pos] == '\n' || q[pos] == '\r') { pos = pos + 1; }
                    let jt0 = pos;
                    while pos < q.len && is_ident_char(q[pos]) { pos = pos + 1; }
                    if pos > jt0 {
                        let jti = catalog::find_table(db.cat, q[jt0..pos]);
                        if jti < 0 || (db.cat.roles[ridx].table_privs[jti] & catalog::PRIV_SELECT) == 0 {
                            return false;
                        }
                    } else {
                        return false;
                    }
                }
                continue;
            }
            pos = pos + 1;
        }
    }
    return true;
}

// Handles a single protocol message on an already-authenticated client socket.
// Per-client prepared/bound SQL prevents cross-client query interference.
// Returns true to keep the connection open, false to close it.
fn is_readonly_select(q: const u8[:]) -> bool {
    var lo: i64 = 0;
    var hi: i64 = q.len;
    while lo < hi && (q[lo] == ' ' || q[lo] == '\t' || q[lo] == '\n' || q[lo] == '\r') { lo = lo + 1; }
    while hi > lo && (q[hi - 1] == ' ' || q[hi - 1] == '\t' || q[hi - 1] == '\n' || q[hi - 1] == '\r' || q[hi - 1] == ';') { hi = hi - 1; }
    if hi - lo < 7 { return false; }
    let s = q[lo..hi];
    if !catalog::str_eq_ci(s[0..6], "SELECT") { return false; }
    if s[6] != ' ' && s[6] != '\t' && s[6] != '\n' && s[6] != '*' && s[6] != '(' { return false; }
    // Ensure single statement (no semicolon smuggling outside single quotes).
    var in_q = false;
    for i in s.len {
        if s[i] == '\'' { in_q = !in_q; continue; }
        if !in_q && s[i] == ';' { return false; }
    }
    return true;
}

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
        if db.tm.active && tx_owner_fd >= 0 && tx_owner_fd != cfd {
            if is_readonly_select(body[0..qlen]) {
                // Non-blocking MVCC snapshot read: sees committed state before writer's active TX.
                db.read_snapshot_tx = db.tm.current_tx_id;
                let res = sql_exec::execute_sql(db, body[0..qlen]);
                db.read_snapshot_tx = 0;
                var out_snap: u8[>..] = [];
                append_result(out_snap, res);
                var zb: u8[1] = ['I'];
                append_msg(out_snap, 'Z', zb[0..1]);
                return pal_net::tcp_write_all(cfd, out_snap[0..out_snap.len]) == out_snap.len;
            }
            var out_busy: u8[>..] = [];
            append_error(out_busy, "25001", "another client holds the active transaction");
            var zb: u8[1] = ['T'];
            append_msg(out_busy, 'Z', zb[0..1]);
            return pal_net::tcp_write_all(cfd, out_busy[0..out_busy.len]) == out_busy.len;
        }
        while qlen > 0 && body[qlen - 1] == 0 { qlen = qlen - 1; }
        let query = body[0..qlen];
        var out: u8[>..] = [];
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
                while lo < hi {
                    while lo < hi && (query[lo] == ' ' || query[lo] == '\t' || query[lo] == '\n' || query[lo] == '\r') { lo = lo + 1; }
                    if lo + 1 < hi && query[lo] == '-' && query[lo + 1] == '-' {
                        lo = lo + 2;
                        while lo < hi && query[lo] != '\n' { lo = lo + 1; }
                        continue;
                    }
                    break;
                }
                while hi > lo && (query[hi - 1] == ' ' || query[hi - 1] == '\t' || query[hi - 1] == '\n' || query[hi - 1] == '\r') { hi = hi - 1; }
                if hi > lo {
                    any_stmt = true;
                    if !check_role_allowed(db, cs, query[lo..hi]) {
                        append_error(out, "42501", "permission denied");
                    } else {
                        let was_active = db.tm.active;
                        let res = sql_exec::execute_sql(db, query[lo..hi]);
                        if !was_active && db.tm.active { tx_owner_fd = cfd; }
                        if was_active && !db.tm.active && tx_owner_fd == cfd { tx_owner_fd = -1; }
                        append_result(out, res);
                    }
                }
                start = i + 1;
            }
            i = i + 1;
        }
        if !any_stmt {
            var empty_p: u8[0] = [];
            append_msg(out, 'I', empty_p[0..0]);
        }
        var z_p: u8[1] = [if db.tm.active { 'T' } else { 'I' }];
        append_msg(out, 'Z', z_p[0..1]);
        // Single send() syscall for the entire query response + ReadyForQuery!
        return pal_net::tcp_write_all(cfd, out[0..out.len]) == out.len;
    } else if tag == 'P' {
        let name_end = find_cstr_end(body, 0);
        let q_start = name_end + 1;
        if q_start >= body_len { return send_error(cfd, "08P01", "malformed Parse message"); }
        let q_end = find_cstr_end(body, q_start);
        if q_end - q_start > 1024 {
            cs.prepared_len = 0;
            return send_error(cfd, "54000", "prepared statement exceeds 1024 byte limit");
        }
        cs.prepared_len = catalog::copy_name(cs.prepared_sql[0..1024], body[q_start..q_end]);
        return send_parse_complete(cfd);
    } else if tag == 'B' {
        var pos = find_cstr_end(body, 0) + 1;
        if pos >= body_len { return send_error(cfd, "08P01", "malformed Bind message"); }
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
                if pos + 4 > body_len {
                    return send_error(cfd, "08P01", "truncated Bind parameter length");
                }
                let l = codec::get_u32be(body, pos) as! i32;
                pos = pos + 4;
                if l < 0 {
                    poff.push(pos);
                    plen.push(-1);
                } else {
                    if l > body_len - pos {
                        return send_error(cfd, "08P01", "Bind parameter length exceeds packet body");
                    }
                    poff.push(pos);
                    plen.push(l);
                    pos = pos + l;
                }
            }
        }
        let bvec = bind_params(cs.prepared_sql[0..cs.prepared_len], body[0..body_len], poff[0..poff.len], plen[0..plen.len], pcount);
        if bvec.len > 2048 {
            cs.bound_len = 0;
            return send_error(cfd, "54000", "bound statement exceeds 2048 byte limit");
        }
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
        if db.tm.active && tx_owner_fd >= 0 && tx_owner_fd != cfd {
            if is_readonly_select(cs.bound_sql[0..cs.bound_len]) {
                db.read_snapshot_tx = db.tm.current_tx_id;
                let res = sql_exec::execute_sql(db, cs.bound_sql[0..cs.bound_len]);
                db.read_snapshot_tx = 0;
                return send_result(cfd, res);
            }
            return send_error(cfd, "25001", "another client holds the active transaction");
        }
        if cs.bound_len == 0 {
            return send_empty_query(cfd);
        }
        if !check_role_allowed(db, cs, cs.bound_sql[0..cs.bound_len]) {
            return send_error(cfd, "42501", "permission denied");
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

// Single-threaded true multi-fd poll()-multiplexed server: wakes immediately
// when ANY socket (listener or any of up to 32 clients) becomes readable.
fn serve_forever(db: sql_exec::Database&, listen_fd: i32, expected_password: const u8[:]) {
    var clients: ClientState[32] = [empty_client(); 32];
    var client_count: i64 = 0;
    var conn_id: u32 = 1;
    var tx_owner_fd: i32 = -1;
    var fd_bytes: u8[128] = [0; 128];
    var ready_mask: u8[33] = [0; 33];

    while true {
        for i in client_count {
            codec::put_u32le(fd_bytes[0..128], i * 4, clients[i].cfd as! u32);
        }
        let nready = pal_net::poll_all(listen_fd, fd_bytes[0..128], client_count as i32, ready_mask[0..33], 250);
        if nready <= 0 { continue; }

        if ready_mask[0] != 0 && client_count < MAX_CLIENTS {
            let cfd = pal_net::tcp_accept(listen_fd);
            if cfd >= 0 {
                var rname: u8[64] = [0; 64];
                var rlen: i64 = 0;
                var ris_sup = true;
                if handle_startup(db, cfd, conn_id, expected_password, rname, rlen, ris_sup) {
                    var cs = empty_client();
                    cs.cfd = cfd;
                    cs.conn_id = conn_id;
                    cs.role_len = catalog::copy_name(cs.role_name[0..64], rname[0..rlen]);
                    cs.role_is_super = ris_sup;
                    clients[client_count] = cs;
                    client_count = client_count + 1;
                    conn_id = conn_id + 1;
                } else {
                    pal_net::tcp_close(cfd);
                }
            }
        }
        var idx: i64 = 0;
        var orig_count = client_count;
        while idx < client_count && idx < orig_count {
            let rflag = ready_mask[1 + idx];
            if rflag == 1 {
                let cfd = clients[idx].cfd;
                let keep = handle_one_message(db, clients[idx], tx_owner_fd);
                if !keep {
                    cleanup_client(db, cfd, tx_owner_fd);
                    let last = client_count - 1;
                    clients[idx] = clients[last];
                    clients[last] = empty_client();
                    ready_mask[1 + idx] = ready_mask[1 + last];
                    client_count = last;
                    orig_count = orig_count - 1;
                    continue;
                }
            } else if rflag == 2 {
                cleanup_client(db, clients[idx].cfd, tx_owner_fd);
                let last = client_count - 1;
                clients[idx] = clients[last];
                clients[last] = empty_client();
                ready_mask[1 + idx] = ready_mask[1 + last];
                client_count = last;
                orig_count = orig_count - 1;
                continue;
            }
            idx = idx + 1;
        }
    }
}
