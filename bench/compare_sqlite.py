#!/usr/bin/env python3
"""
Honest Head-to-Head Benchmark: LlamaDB (over TCP PG Wire v3) vs SQLite (embedded in-process).
Note: SQLite runs in-process (zero TCP overhead); LlamaDB runs as a separate TCP server.
"""
import os
import socket
import sqlite3
import struct
import subprocess
import time

L_DB = "/tmp/bench_llama.ldb"
L_WAL = L_DB + ".wal"
S_DB = "/tmp/bench_sqlite.db"
PORT = 15441
ROWS = 500


def recv_exact(sock, n):
    b = b""
    while len(b) < n:
        c = sock.recv(n - len(b))
        if not c:
            raise ConnectionError("EOF")
        b += c
    return b


def pg_connect(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(struct.pack("!II", 8, 80877103))
    assert recv_exact(s, 1) == b"N"
    p = b"user\x00bench\x00database\x00bench\x00\x00"
    s.sendall(struct.pack("!II", 8 + len(p), 196608) + p)
    while True:
        t = recv_exact(s, 1)
        l = struct.unpack("!I", recv_exact(s, 4))[0]
        recv_exact(s, l - 4)
        if t == b"Z":
            break
    return s


def pg_query(sock, sql):
    pl = sql.encode("utf-8") + b"\x00"
    sock.sendall(b"Q" + struct.pack("!I", 4 + len(pl)) + pl)
    while True:
        t = recv_exact(s := sock, 1)
        l = struct.unpack("!I", recv_exact(s, 4))[0]
        body = recv_exact(s, l - 4)
        if t == b"E":
            raise RuntimeError(body.decode(errors="replace"))
        if t == b"Z":
            break


def pct(vals, p):
    sv = sorted(vals)
    return sv[min(len(sv) - 1, int(len(sv) * p))]


def bench_sqlite():
    if os.path.exists(S_DB):
        os.remove(S_DB)
    con = sqlite3.connect(S_DB)
    cur = con.cursor()
    cur.execute("CREATE TABLE kv (id INTEGER PRIMARY KEY, val TEXT NOT NULL, score INTEGER);")
    t0 = time.perf_counter()
    cur.execute("BEGIN;")
    for i in range(1, ROWS + 1):
        cur.execute(f"INSERT INTO kv VALUES ({i}, 'payload_{i:04d}', {i * 7});")
    cur.execute("COMMIT;")
    ins_s = time.perf_counter() - t0
    lat = []
    for i in range(1, 201):
        k = (i * 13) % ROWS + 1
        t = time.perf_counter()
        cur.execute(f"SELECT id, val, score FROM kv WHERE id = {k};").fetchall()
        lat.append((time.perf_counter() - t) * 1000.0)
    db_kb = os.path.getsize(S_DB) / 1024.0
    con.close()
    os.remove(S_DB)
    return ROWS / ins_s, pct(lat, 0.50), pct(lat, 0.99), db_kb


def bench_llamadb():
    for p in (L_DB, L_WAL):
        if os.path.exists(p):
            os.remove(p)
    pr = subprocess.Popen(["./build/llamad", L_DB, str(PORT)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(40):
        try:
            x = socket.create_connection(("127.0.0.1", PORT), timeout=0.2)
            x.close()
            break
        except OSError:
            time.sleep(0.05)
    try:
        s = pg_connect(PORT)
        pg_query(s, "CREATE TABLE kv (id INT PRIMARY KEY, val TEXT NOT NULL, score INT);")
        t0 = time.perf_counter()
        pg_query(s, "BEGIN;")
        for i in range(1, ROWS + 1):
            pg_query(s, f"INSERT INTO kv VALUES ({i}, 'payload_{i:04d}', {i * 7});")
        pg_query(s, "COMMIT;")
        ins_s = time.perf_counter() - t0
        lat = []
        for i in range(1, 201):
            k = (i * 13) % ROWS + 1
            t = time.perf_counter()
            pg_query(s, f"SELECT id, val, score FROM kv WHERE id = {k};")
            lat.append((time.perf_counter() - t) * 1000.0)
        db_kb = os.path.getsize(L_DB) / 1024.0
        s.sendall(b"X" + struct.pack("!I", 4))
        s.close()
    finally:
        pr.terminate()
        pr.wait(timeout=5)
        for p in (L_DB, L_WAL):
            if os.path.exists(p):
                os.remove(p)
    return ROWS / ins_s, pct(lat, 0.50), pct(lat, 0.99), db_kb


def main():
    sq_ins, sq_p50, sq_p99, sq_kb = bench_sqlite()
    ll_ins, ll_p50, ll_p99, ll_kb = bench_llamadb()
    print("=== Honest Benchmark: LlamaDB (TCP PG Wire v3) vs SQLite (in-process) ===")
    print(f"{'Metric':<28} {'LlamaDB (TCP)':>16} {'SQLite (embedded)':>20}")
    print("-" * 66)
    print(f"{'INSERT (500 rows, 1 TX)':<28} {ll_ins:>12.0f}/s {sq_ins:>16.0f}/s")
    print(f"{'Point SELECT p50':<28} {ll_p50:>14.2f}ms {sq_p50:>18.2f}ms")
    print(f"{'Point SELECT p99':<28} {ll_p99:>14.2f}ms {sq_p99:>18.2f}ms")
    print(f"{'DB file size (500 rows)':<28} {ll_kb:>14.1f}KB {sq_kb:>18.1f}KB")


if __name__ == "__main__":
    main()
