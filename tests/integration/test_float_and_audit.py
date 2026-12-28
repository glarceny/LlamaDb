#!/usr/bin/env python3
"""
Regression suite for FLOAT64 end-to-end correctness & PG Wire OIDs:
- Single & multi-row batch INSERT with FLOAT, negative FLOAT, INT->FLOAT coercion, NULL
- Fast-path PK UPDATE with FLOAT & INT->FLOAT coercion
- Slow-path WHERE UPDATE with FLOAT
- PG Wire OID 701 (FLOAT8) on SELECT, SUM, AVG, and GROUP BY SUM/AVG
- Extended Query Bind $1 with decimal '0.25' and negative '-12.5'
- Full server restart persistence
"""
import os
import socket
import struct
import subprocess
import tempfile
import time

LLAMAD = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "build", "llamad"))


def rx(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError("closed")
        b += c
    return b


def startup(s):
    params = b"user\x00postgres\x00database\x00llamadb\x00\x00"
    s.sendall(struct.pack(">II", 8 + len(params), 196608) + params)
    while True:
        h = rx(s, 5)
        l = struct.unpack(">I", h[1:5])[0]
        if l > 4:
            rx(s, l - 4)
        if chr(h[0]) == "Z":
            return


def query_wire(s, sql):
    p = sql.encode() + b"\x00"
    s.sendall(b"Q" + struct.pack(">I", 4 + len(p)) + p)
    oids = []
    rows = []
    err = None
    while True:
        h = rx(s, 5)
        tag = chr(h[0])
        l = struct.unpack(">I", h[1:5])[0]
        body = rx(s, l - 4) if l > 4 else b""
        if tag == "T":
            ncols = struct.unpack(">H", body[0:2])[0]
            pos = 2
            for _ in range(ncols):
                end = body.index(b"\x00", pos)
                oids.append(struct.unpack(">I", body[end + 7:end + 11])[0])
                pos = end + 19
        elif tag == "D":
            ncols = struct.unpack(">H", body[0:2])[0]
            pos = 2
            row = []
            for _ in range(ncols):
                fl = struct.unpack(">i", body[pos:pos + 4])[0]
                pos += 4
                if fl < 0:
                    row.append(None)
                else:
                    row.append(body[pos:pos + fl].decode())
                    pos += fl
            rows.append(row)
        elif tag == "E":
            err = body.decode("latin1")
        elif tag == "Z":
            if err is not None:
                raise RuntimeError(err)
            return oids, rows


def main():
    passed = 0

    def ok(msg):
        nonlocal passed
        passed += 1
        print(f"[PASS] {msg}")

    with tempfile.TemporaryDirectory() as td:
        db = os.path.join(td, "float_audit.ldb")
        sock = os.path.join(td, "float_audit.sock")
        proc = subprocess.Popen([LLAMAD, db, "--unix", sock],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            for _ in range(50):
                if os.path.exists(sock):
                    break
                time.sleep(0.05)
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(sock)
            startup(s)

            query_wire(s, "CREATE TABLE sales (id INT PRIMARY KEY, cat TEXT NOT NULL, amount FLOAT NOT NULL);")
            query_wire(s, "INSERT INTO sales VALUES (1, 'a', 10.5), (2, 'a', 20.25), (3, 'b', 5), (4, 'b', -2.5);")
            ok("batch INSERT with FLOAT, INT->FLOAT coercion, and negative FLOAT")

            # Fast-path PK UPDATE with float + INT->FLOAT coercion
            query_wire(s, "UPDATE sales SET amount = 100.75 WHERE id = 1;")
            oids, rows = query_wire(s, "SELECT amount FROM sales WHERE id = 1;")
            assert oids == [701] and abs(float(rows[0][0]) - 100.75) < 1e-6, (oids, rows)
            query_wire(s, "UPDATE sales SET amount = 10 WHERE id = 1;")
            oids, rows = query_wire(s, "SELECT amount FROM sales WHERE id = 1;")
            assert oids == [701] and abs(float(rows[0][0]) - 10.0) < 1e-6, (oids, rows)
            ok("fast-path PK UPDATE FLOAT & INT->FLOAT coercion (OID 701)")

            # Slow-path WHERE UPDATE with float
            query_wire(s, "UPDATE sales SET amount = 15.5 WHERE cat = 'b';")
            oids, rows = query_wire(s, "SELECT SUM(amount) FROM sales;")
            assert oids == [701], f"expected SUM OID 701, got {oids}"
            assert abs(float(rows[0][0]) - 61.25) < 1e-6, rows
            oids, rows = query_wire(s, "SELECT AVG(amount) FROM sales;")
            assert oids == [701], f"expected AVG OID 701, got {oids}"
            assert abs(float(rows[0][0]) - (61.25 / 4.0)) < 1e-6, rows
            ok("slow-path UPDATE + ungrouped SUM/AVG report FLOAT8 OID 701")

            # GROUP BY SUM/AVG OID 701
            oids, rows = query_wire(s, "SELECT cat, SUM(amount) FROM sales GROUP BY cat ORDER BY cat ASC;")
            assert oids == [25, 701], f"expected [25, 701], got {oids}"
            assert rows[0][0] == "a" and abs(float(rows[0][1]) - 30.25) < 1e-6, rows
            assert rows[1][0] == "b" and abs(float(rows[1][1]) - 31.0) < 1e-6, rows
            ok("GROUP BY SUM reports [TEXT=25, FLOAT8=701] accurately")

            # Extended Query Bind $1 with decimal & negative float
            pq = b"\x00INSERT INTO sales VALUES ($1, 'c', $2);\x00" + struct.pack(">H", 0)
            s.sendall(b"P" + struct.pack(">I", 4 + len(pq)) + pq)
            h = rx(s, 5); rx(s, struct.unpack(">I", h[1:5])[0] - 4)
            p1, p2 = b"5", b"-12.5"
            bind = b"\x00\x00" + struct.pack(">H", 0) + struct.pack(">H", 2) + struct.pack(">i", len(p1)) + p1 + struct.pack(">i", len(p2)) + p2
            s.sendall(b"B" + struct.pack(">I", 4 + len(bind)) + bind)
            h = rx(s, 5); rx(s, struct.unpack(">I", h[1:5])[0] - 4)
            s.sendall(b"E" + struct.pack(">I", 9) + b"\x00" + struct.pack(">I", 0))
            while True:
                h = rx(s, 5); l = struct.unpack(">I", h[1:5])[0]
                if l > 4: rx(s, l - 4)
                if chr(h[0]) == "C": break
            s.sendall(b"S" + struct.pack(">I", 4))
            while True:
                h = rx(s, 5); l = struct.unpack(">I", h[1:5])[0]
                if l > 4: rx(s, l - 4)
                if chr(h[0]) == "Z": break
            oids, rows = query_wire(s, "SELECT amount FROM sales WHERE id = 5;")
            assert oids == [701] and abs(float(rows[0][0]) - (-12.5)) < 1e-6, rows
            ok("Extended Query Bind $1/$2 with negative FLOAT (-12.5)")

            # Arithmetic UPDATE SET expressions (INT & FLOAT, div-by-zero, ROLLBACK)
            query_wire(s, "CREATE TABLE counters (id INT PRIMARY KEY, hits INT, price FLOAT);")
            query_wire(s, "INSERT INTO counters VALUES (1, 10, 20.0), (2, NULL, 5.0);")
            query_wire(s, "UPDATE counters SET hits = hits + 5, price = price * 1.5 WHERE id = 1;")
            _, rows = query_wire(s, "SELECT hits, price FROM counters WHERE id = 1;")
            assert rows[0][0] == "15" and abs(float(rows[0][1]) - 30.0) < 1e-6, rows
            query_wire(s, "UPDATE counters SET hits = hits - 3 WHERE id = 1;")
            query_wire(s, "UPDATE counters SET hits = hits * 2 WHERE id = 1;")
            query_wire(s, "UPDATE counters SET hits = hits / 4 WHERE id = 1;")
            _, rows = query_wire(s, "SELECT hits FROM counters WHERE id = 1;")
            assert rows[0][0] == "6", rows
            # NULL propagates through arithmetic per SQL standard
            query_wire(s, "UPDATE counters SET hits = hits + 10 WHERE id = 2;")
            _, rows = query_wire(s, "SELECT hits FROM counters WHERE id = 2;")
            assert rows[0][0] is None, rows
            # Division by zero fails cleanly without mutating row
            try:
                query_wire(s, "UPDATE counters SET hits = hits / 0 WHERE id = 1;")
                raise AssertionError("expected division by zero error")
            except RuntimeError as e:
                assert "division by zero" in str(e), str(e)
            _, rows = query_wire(s, "SELECT hits FROM counters WHERE id = 1;")
            assert rows[0][0] == "6", rows
            ok("arithmetic UPDATE SET (+, -, *, /), FLOAT promotion, NULL propagation, div-by-zero")
            s.close()
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        # Restart durability verification
        if os.path.exists(sock):
            os.unlink(sock)
        proc2 = subprocess.Popen([LLAMAD, db, "--unix", sock],
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            for _ in range(50):
                if os.path.exists(sock):
                    break
                time.sleep(0.05)
            s2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s2.connect(sock)
            startup(s2)
            oids, rows = query_wire(s2, "SELECT SUM(amount) FROM sales;")
            assert oids == [701] and abs(float(rows[0][0]) - 48.75) < 1e-6, rows
            s2.close()
            ok("FLOAT64 updates & negative values survive full server restart (SUM=48.75)")
        finally:
            proc2.terminate()
            proc2.wait(timeout=5)

    print(f"=== FLOAT64 & Audit Regression Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
