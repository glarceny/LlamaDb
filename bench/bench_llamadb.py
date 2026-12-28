#!/usr/bin/env python3
"""
LlamaDB Reproducible Benchmark Harness (Phase 5 foundation).
Measures real throughput (ops/sec), latency percentiles (p50/p95/p99), and
resident memory (RSS via /proc/<pid>/status) over real TCP PG Wire v3.
"""
import os
import socket
import struct
import subprocess
import time

DB_PATH = "/tmp/llamadb_bench.ldb"
WAL_PATH = DB_PATH + ".wal"
PORT = 15440
ROWS = 500


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("EOF")
        buf += chunk
    return buf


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
    payload = sql.encode("utf-8") + b"\x00"
    sock.sendall(b"Q" + struct.pack("!I", 4 + len(payload)) + payload)
    while True:
        t = recv_exact(sock, 1)
        l = struct.unpack("!I", recv_exact(sock, 4))[0]
        body = recv_exact(sock, l - 4)
        if t == b"E":
            raise RuntimeError(body.decode(errors="replace"))
        if t == b"Z":
            break


def read_rss_kb(pid):
    try:
        with open(f"/proc/{pid}/status", "r") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
    except Exception:
        pass
    return -1


def pct(vals, p):
    s = sorted(vals)
    idx = min(len(s) - 1, int(len(s) * p))
    return s[idx]


def main():
    for p in (DB_PATH, WAL_PATH):
        if os.path.exists(p):
            os.remove(p)

    proc = subprocess.Popen(
        ["./build/llamad", DB_PATH, str(PORT)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    for _ in range(40):
        try:
            x = socket.create_connection(("127.0.0.1", PORT), timeout=0.2)
            x.close()
            break
        except OSError:
            time.sleep(0.05)

    try:
        sock = pg_connect(PORT)
        pg_query(sock, "CREATE TABLE kv (id INT PRIMARY KEY, val TEXT NOT NULL, score INT);")

        # 1. Batched TX INSERT throughput (single BEGIN..COMMIT)
        t0 = time.perf_counter()
        pg_query(sock, "BEGIN;")
        for i in range(1, ROWS + 1):
            pg_query(sock, f"INSERT INTO kv VALUES ({i}, 'payload_{i:04d}', {i * 7});")
        pg_query(sock, "COMMIT;")
        ins_s = time.perf_counter() - t0

        # 2. Point lookup latency distribution
        lat_ms = []
        for i in range(1, 201):
            k = (i * 13) % ROWS + 1
            t_start = time.perf_counter()
            pg_query(sock, f"SELECT id, val, score FROM kv WHERE id = {k};")
            lat_ms.append((time.perf_counter() - t_start) * 1000.0)

        # 3. Aggregate scan latency
        agg_ms = []
        for _ in range(20):
            t_start = time.perf_counter()
            pg_query(sock, "SELECT SUM(score) FROM kv;")
            agg_ms.append((time.perf_counter() - t_start) * 1000.0)

        rss_kb = read_rss_kb(proc.pid)
        db_kb = os.path.getsize(DB_PATH) / 1024.0
        wal_kb = os.path.getsize(WAL_PATH) / 1024.0

        print("=== LlamaDB Benchmark Results (TCP PG Wire v3) ===")
        print(f"Rows inserted (single TX):   {ROWS} in {ins_s:.3f}s ({ROWS / ins_s:.0f} rows/s)")
        print(f"Point SELECT (200 queries):  p50={pct(lat_ms,0.50):.2f}ms  p95={pct(lat_ms,0.95):.2f}ms  p99={pct(lat_ms,0.99):.2f}ms")
        print(f"Full SUM scan (20 queries):  p50={pct(agg_ms,0.50):.2f}ms  p95={pct(agg_ms,0.95):.2f}ms")
        print(f"Server RSS memory:           {rss_kb / 1024.0:.2f} MB ({rss_kb} KB)")
        print(f"On-disk footprint:           db={db_kb:.1f} KB, wal={wal_kb:.1f} KB")

        sock.sendall(b"X" + struct.pack("!I", 4))
        sock.close()
    finally:
        proc.terminate()
        proc.wait(timeout=5)
        for p in (DB_PATH, WAL_PATH):
            if os.path.exists(p):
                os.remove(p)


if __name__ == "__main__":
    main()
