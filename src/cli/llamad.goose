// LlamaDB Server Daemon — llamad (PostgreSQL Wire Protocol v3 over TCP)
//
// Usage:
//   llamad <db_path> [port] [--bind-all] [--unix <socket_path>] [--ssl-cert <pem> --ssl-key <pem>] [--password <secret>]
import std;
import os;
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

fn parse_port(s: const u8[:]) -> i32, bool {
    if s.len == 0 { return 0, false; }
    var p: i32 = 0;
    for i in s.len {
        if s[i] < '0' || s[i] > '9' { return 0, false; }
        p = p * 10 + (s[i] - '0');
    }
    if p <= 0 || p > 65535 { return 0, false; }
    return p, true;
}

fn main() {
    let argv = args();
    if argv.len < 2 {
        print("LlamaDB v0.1.5.0 — llamad server (PostgreSQL Wire Protocol v3, TCP/TLS or Unix socket)");
        print("Usage: llamad <db_path> [port] [--bind-all] [--unix <socket_path>] [--ssl-cert <pem> --ssl-key <pem>] [--password <secret>]");
        return;
    }
    let db_path = argv[1];
    var port: i32 = 5432;
    var bind_all: i32 = 0;
    var insecure_trust: bool = false;
    var unix_path: u8[>..] = [];
    var ssl_cert: u8[>..] = [];
    var ssl_key: u8[>..] = [];
    var password: u8[>..] = [];
    // Prefer LLAMADB_PASSWORD env var so secrets never appear in `ps aux`.
    env("LLAMADB_PASSWORD", password);
    var ai: i64 = 2;
    while ai < argv.len {
        if catalog::str_eq(argv[ai], "--bind-all") {
            bind_all = 1;
        } else if catalog::str_eq(argv[ai], "--insecure-trust") {
            insecure_trust = true;
        } else if catalog::str_eq(argv[ai], "--unix") && ai + 1 < argv.len {
            ai = ai + 1;
            unix_path.clear();
            unix_path.append(argv[ai]);
        } else if catalog::str_eq(argv[ai], "--ssl-cert") && ai + 1 < argv.len {
            ai = ai + 1;
            ssl_cert.clear();
            ssl_cert.append(argv[ai]);
        } else if catalog::str_eq(argv[ai], "--ssl-key") && ai + 1 < argv.len {
            ai = ai + 1;
            ssl_key.clear();
            ssl_key.append(argv[ai]);
        } else if catalog::str_eq(argv[ai], "--password") && ai + 1 < argv.len {
            ai = ai + 1;
            password.clear();
            password.append(argv[ai]);
            print("WARNING: --password is visible in process listings; prefer LLAMADB_PASSWORD env var.");
        } else {
            let p, pok = parse_port(argv[ai]);
            if !pok { abort("invalid port number or unknown flag"); }
            port = p;
        }
        ai = ai + 1;
    }

    // Initialize native TLS 1.2/1.3 when --ssl-cert and --ssl-key are provided.
    if ssl_cert.len > 0 || ssl_key.len > 0 {
        if ssl_cert.len == 0 || ssl_key.len == 0 {
            abort("both --ssl-cert and --ssl-key are required for TLS");
        }
        if pal_net::tls_init(ssl_cert[0..ssl_cert.len], ssl_key[0..ssl_key.len]) != 0 {
            abort("failed to initialize TLS certificate/key (check PEM files and OpenSSL build)");
        }
    }

    // Fail-closed security default: refuse exposing unauthenticated trust auth on 0.0.0.0.
    if bind_all != 0 && unix_path.len == 0 && password.len == 0 && !insecure_trust {
        print("ERROR: refusing --bind-all without authentication.");
        print("Set LLAMADB_PASSWORD env var for SCRAM-SHA-256 auth, or pass --insecure-trust explicitly.");
        abort("insecure network configuration rejected");
    }

    var db, ok = sql_exec::open_db(db_path);
    if !ok { abort("failed to open LlamaDB database file"); }

    let use_unix = unix_path.len > 0;
    let lfd = if use_unix {
        pal_net::unix_listen(unix_path[0..unix_path.len])
    } else {
        pal_net::tcp_listen(port, bind_all)
    };
    if lfd < 0 {
        sql_exec::close_db(db);
        if use_unix { abort("failed to bind Unix domain socket"); }
        abort("failed to bind TCP listening socket");
    }

    let auth_mode = if password.len > 0 { "scram-sha-256" } else { "trust" };
    let tls_mode = if pal_net::tls_enabled() != 0 { "tls-1.2+" } else { "off" };
    if use_unix {
        print("LlamaDB v0.1.5.0 server listening on unix:", unix_path, " (PG Wire v3, auth=", auth_mode, ", tls=", tls_mode, ")");
    } else {
        let host = if bind_all != 0 { "0.0.0.0" } else { "127.0.0.1" };
        print("LlamaDB v0.1.5.0 server listening on ", host, ":", port, " (PG Wire v3, auth=", auth_mode, ", tls=", tls_mode, ")");
    }
    print("Database file: ", db_path);
    if db.wm.truncated_bytes > 0 {
        print("WAL recovery: trimmed ", db.wm.truncated_bytes, " torn/corrupt trailing byte(s)");
    }
    if db.wm.uncommitted_txs > 0 {
        print("WAL recovery: detected ", db.wm.uncommitted_txs, " uncommitted transaction(s)");
    }
    flush_stdout();

    pgwire::serve_forever(db, lfd, password[0..password.len]);

    pal_net::tcp_close(lfd);
    sql_exec::close_db(db);
}
