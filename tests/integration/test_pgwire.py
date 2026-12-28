#!/usr/bin/env python3
"""
LlamaDB Integration Test — PostgreSQL Wire Protocol v3 over real TCP.
Spawns the native `build/llamad` binary, negotiates SSLRequest + StartupMessage,
executes SQL (DDL, DML, aggregates, EXPLAIN, transactions, errors), restarts the
server, and confirms full disk durability across restarts.
"""
import os
import socket
import struct
import subprocess
import sys
import time

DB_PATH = "/tmp/llamadb_pgwire_test.ldb"
WAL_PATH = DB_PATH + ".wal"
PORT = 15432

passed = 0
failed = 0


def check(cond, name):
    global passed, failed
    if cond:
        passed += 1
        print(f"[PASS] {name}")
    else:
        failed += 1
        print(f"[FAIL] {name}")


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("unexpected EOF from llamad")
        buf += chunk
    return buf


def pg_connect(port):
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    # 1. Send SSLRequest (80877103) -> expect 'N'
    sock.sendall(struct.pack("!II", 8, 80877103))
    ssl_reply = recv_exact(sock, 1)
    assert ssl_reply == b"N", f"expected 'N' for SSLRequest, got {ssl_reply!r}"
    # 2. Send StartupMessage (protocol 3.0 = 196608)
    params = b"user\x00llamadb\x00database\x00llamadb\x00\x00"
    sock.sendall(struct.pack("!II", 8 + len(params), 196608) + params)
    # Read until ReadyForQuery ('Z')
    auth_ok = False
    server_ver = None
    ready = None
    while True:
        tag = recv_exact(sock, 1)
        length = struct.unpack("!I", recv_exact(sock, 4))[0]
        body = recv_exact(sock, length - 4)
        if tag == b"R":
            code = struct.unpack("!I", body)[0]
            auth_ok = (code == 0)
        elif tag == b"S":
            parts = body.split(b"\x00")
            if parts[0] == b"server_version":
                server_ver = parts[1].decode()
        elif tag == b"Z":
            ready = body.decode()
            break
    return sock, auth_ok, server_ver, ready


def pg_query(sock, sql):
    payload = sql.encode("utf-8") + b"\x00"
    sock.sendall(b"Q" + struct.pack("!I", 4 + len(payload)) + payload)
    cols = []
    rows = []
    cmd_tags = []
    errors = []
    ready = None
    while True:
        tag = recv_exact(sock, 1)
        length = struct.unpack("!I", recv_exact(sock, 4))[0]
        body = recv_exact(sock, length - 4)
        if tag == b"T":
            count = struct.unpack("!H", body[:2])[0]
            pos = 2
            cur_cols = []
            for _ in range(count):
                end = body.index(b"\x00", pos)
                name = body[pos:end].decode()
                oid = struct.unpack("!I", body[end + 7:end + 11])[0]
                cur_cols.append((name, oid))
                pos = end + 19
            cols = cur_cols
        elif tag == b"D":
            count = struct.unpack("!H", body[:2])[0]
            pos = 2
            row = []
            for _ in range(count):
                flen = struct.unpack("!i", body[pos:pos + 4])[0]
                pos += 4
                if flen < 0:
                    row.append(None)
                else:
                    row.append(body[pos:pos + flen].decode())
                    pos += flen
            rows.append(row)
        elif tag == b"C":
            cmd_tags.append(body.rstrip(b"\x00").decode())
        elif tag == b"E":
            errors.append(body.decode(errors="replace"))
        elif tag == b"Z":
            ready = body.decode()
            break
    return cols, rows, cmd_tags, errors, ready


def pg_close(sock):
    sock.sendall(b"X" + struct.pack("!I", 4))
    sock.close()


def start_server():
    proc = subprocess.Popen(
        ["./build/llamad", DB_PATH, str(PORT)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    for _ in range(40):
        try:
            s = socket.create_connection(("127.0.0.1", PORT), timeout=0.2)
            s.close()
            return proc
        except OSError:
            time.sleep(0.05)
    proc.kill()
    raise RuntimeError("llamad did not start in time")


def cleanup_files():
    for p in (DB_PATH, WAL_PATH):
        if os.path.exists(p):
            os.remove(p)


def main():
    print("=== LlamaDB PostgreSQL Wire Protocol v3 Integration Tests ===")
    cleanup_files()

    proc = start_server()
    try:
        sock, auth_ok, server_ver, ready = pg_connect(PORT)
        check(auth_ok and ready == "I" and server_ver and "LlamaDB" in server_ver,
              f"PG v3 SSLRequest + Startup handshake ({server_ver})")

        cols, rows, tags, errs, r = pg_query(sock, "SELECT VERSION();")
        check(not errs and len(rows) == 1 and "LlamaDB" in rows[0][0], "SELECT VERSION()")

        _, _, tags, errs, _ = pg_query(sock, "SET client_encoding = 'UTF8';")
        check(not errs and tags == ["SET"], "SET compatibility for psql/ORMs")

        _, _, tags, errs, r = pg_query(sock, "CREATE TABLE orders (id INT, customer TEXT, amount INT, paid BOOL);")
        check(not errs and tags == ["CREATE TABLE"], "CREATE TABLE orders over TCP")

        _, _, tags, errs, r = pg_query(sock, "BEGIN;")
        check(not errs and r == "T", "BEGIN sets ReadyForQuery='T'")

        multi = (
            "INSERT INTO orders VALUES (1, 'Alice', 100, TRUE);"
            "INSERT INTO orders VALUES (2, 'Bob', 250, TRUE);"
            "INSERT INTO orders VALUES (3, 'Charlie', 50, FALSE);"
            "INSERT INTO orders VALUES (4, 'Diana', 400, TRUE);"
        )
        _, _, tags, errs, r = pg_query(sock, multi)
        check(not errs and len(tags) == 4 and r == "T", "multi-statement INSERT over single 'Q' packet")

        _, _, tags, errs, r = pg_query(sock, "COMMIT;")
        check(not errs and r == "I", "COMMIT resets ReadyForQuery='I'")

        cols, rows, _, errs, _ = pg_query(sock, "SELECT customer, amount FROM orders WHERE paid = TRUE ORDER BY amount DESC LIMIT 2;")
        check(
            not errs
            and cols == [("customer", 25), ("amount", 20)]
            and rows == [["Diana", "400"], ["Bob", "250"]],
            "SELECT WHERE + ORDER BY DESC + LIMIT with PG OIDs (TEXT=25, INT8=20)"
        )

        # Aggregates
        _, r_cnt, _, e1, _ = pg_query(sock, "SELECT COUNT(*) FROM orders;")
        _, r_sum, _, e2, _ = pg_query(sock, "SELECT SUM(amount) FROM orders WHERE paid = TRUE;")
        _, r_avg, _, e3, _ = pg_query(sock, "SELECT AVG(amount) FROM orders;")
        _, r_min, _, e4, _ = pg_query(sock, "SELECT MIN(amount) FROM orders;")
        _, r_max, _, e5, _ = pg_query(sock, "SELECT MAX(amount) FROM orders;")
        check(
            not (e1 or e2 or e3 or e4 or e5)
            and r_cnt == [["4"]]
            and r_sum == [["750"]]
            and r_avg == [["200"]]
            and r_min == [["50"]]
            and r_max == [["400"]],
            "aggregates COUNT(*), SUM, AVG, MIN, MAX"
        )

        # EXPLAIN
        cols, erows, _, errs, _ = pg_query(sock, "EXPLAIN SELECT customer FROM orders WHERE amount > 100 ORDER BY amount DESC LIMIT 1;")
        plan_text = "\n".join(r[0] for r in erows)
        check(
            not errs and "BTreeIndexScan" in plan_text and "Filter" in plan_text and "Sort" in plan_text and "Limit" in plan_text,
            "EXPLAIN returns full query plan"
        )

        # Error response
        _, _, _, errs, r = pg_query(sock, "SELECT * FROM nonexistent_table;")
        check(len(errs) == 1 and "table not found" in errs[0] and r == "I", "ErrorResponse ('E') for missing table")

        # Real atomic ROLLBACK test: INSERT + UPDATE + DELETE all reverted!
        _, _, _, e_b, r_b = pg_query(sock, "BEGIN;")
        _, _, _, e_i, _ = pg_query(sock, "INSERT INTO orders VALUES (99, 'TempUser', 9999, TRUE);")
        _, _, _, e_u, _ = pg_query(sock, "UPDATE orders SET amount = 1 WHERE customer = 'Diana';")
        _, _, _, e_d, _ = pg_query(sock, "DELETE FROM orders WHERE customer = 'Alice';")
        _, _, tags_rb, e_rb, r_rb = pg_query(sock, "ROLLBACK;")
        _, rb_cnt, _, _, _ = pg_query(sock, "SELECT COUNT(*) FROM orders;")
        _, rb_diana, _, _, _ = pg_query(sock, "SELECT amount FROM orders WHERE customer = 'Diana';")
        _, rb_alice, _, _, _ = pg_query(sock, "SELECT amount FROM orders WHERE customer = 'Alice';")
        check(
            not (e_b or e_i or e_u or e_d or e_rb)
            and r_b == "T" and r_rb == "I"
            and rb_cnt == [["4"]]
            and rb_diana == [["400"]]
            and rb_alice == [["100"]],
            "atomic ROLLBACK reverts INSERT, UPDATE, and DELETE"
        )

        # Extended Query Protocol ('P' Parse, 'B' Bind with $1/$2, 'D' Describe, 'E' Execute, 'S' Sync)
        def send_ext(tag, body):
            sock.sendall(tag + struct.pack("!I", 4 + len(body)) + body)

        # Parse: SELECT customer, amount FROM orders WHERE customer = $1
        ext_sql = b"SELECT customer, amount FROM orders WHERE customer = $1"
        send_ext(b"P", b"\x00" + ext_sql + b"\x00" + struct.pack("!H", 0))
        # Describe statement
        send_ext(b"D", b"S\x00")
        # Bind $1 = 'Diana'
        p1 = b"Diana"
        send_ext(b"B", b"\x00\x00" + struct.pack("!HH", 0, 1) + struct.pack("!i", len(p1)) + p1)
        # Execute
        send_ext(b"E", b"\x00" + struct.pack("!I", 0))
        # Sync
        send_ext(b"S", b"")

        got_parse = got_bind = got_param_desc = False
        ext_rows = []
        ext_ready = None
        while True:
            t = recv_exact(sock, 1)
            l = struct.unpack("!I", recv_exact(sock, 4))[0]
            b = recv_exact(sock, l - 4)
            if t == b"1": got_parse = True
            elif t == b"2": got_bind = True
            elif t == b"t": got_param_desc = (struct.unpack("!H", b[:2])[0] == 1)
            elif t == b"D":
                cnt = struct.unpack("!H", b[:2])[0]
                pos = 2; row = []
                for _ in range(cnt):
                    fl = struct.unpack("!i", b[pos:pos+4])[0]; pos += 4
                    row.append(b[pos:pos+fl].decode()); pos += fl
                ext_rows.append(row)
            elif t == b"Z":
                ext_ready = b.decode(); break
        check(
            got_parse and got_bind and got_param_desc and ext_rows == [["Diana", "400"]] and ext_ready == "I",
            "Extended Query Protocol (Parse/Describe/Bind $1/Execute/Sync)"
        )

        pg_close(sock)
    finally:
        proc.terminate()
        proc.wait(timeout=5)

    # Restart server and verify persistence across TCP sessions!
    proc2 = start_server()
    try:
        sock2, ok2, _, _ = pg_connect(PORT)
        check(ok2, "reconnect after full server restart")
        _, rows2, _, errs2, _ = pg_query(sock2, "SELECT COUNT(*) FROM orders;")
        check(not errs2 and rows2 == [["4"]], "all 4 rows survive full server restart")
        pg_close(sock2)
    finally:
        proc2.terminate()
        proc2.wait(timeout=5)
        cleanup_files()

    print(f"=== Summary: {passed} passed, {failed} failed ===")
    sys.exit(1 if failed > 0 else 0)


if __name__ == "__main__":
    main()
