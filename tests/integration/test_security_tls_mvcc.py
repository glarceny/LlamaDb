#!/usr/bin/env python3
"""
LlamaDB Integration Tests: Security Hardening, Native TLS 1.2/1.3, Unix Socket & MVCC Snapshots.
"""
import os
import shutil
import socket
import ssl
import stat
import struct
import subprocess
import tempfile
import time

LLAMAD = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "build", "llamad"))


def read_exact(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError("connection closed")
        b += c
    return b


def startup(s):
    params = b"user\x00postgres\x00database\x00llamadb\x00\x00"
    s.sendall(struct.pack(">II", 8 + len(params), 196608) + params)
    secret = None
    while True:
        hdr = read_exact(s, 5)
        tag = chr(hdr[0])
        ln = struct.unpack(">I", hdr[1:5])[0]
        body = read_exact(s, ln - 4) if ln > 4 else b""
        if tag == "K":
            _, secret = struct.unpack(">II", body)
        elif tag == "Z":
            return secret


def send_q(s, sql):
    p = sql.encode() + b"\x00"
    s.sendall(b"Q" + struct.pack(">I", 4 + len(p)) + p)
    msgs = []
    while True:
        hdr = read_exact(s, 5)
        ln = struct.unpack(">I", hdr[1:5])[0]
        body = read_exact(s, ln - 4) if ln > 4 else b""
        msgs.append((chr(hdr[0]), body))
        if chr(hdr[0]) == "Z":
            return msgs


def wait_for_file(path, timeout_s=3.0):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if os.path.exists(path):
            return True
        time.sleep(0.05)
    return False


def main():
    passed = 0

    def ok(msg):
        nonlocal passed
        passed += 1
        print(f"[PASS] {msg}")

    with tempfile.TemporaryDirectory() as td:
        # 1. Fail-closed: --bind-all without password MUST be refused
        db = os.path.join(td, "sec.ldb")
        r = subprocess.run([LLAMAD, db, "5998", "--bind-all"], capture_output=True, text=True)
        assert r.returncode != 0, "expected --bind-all without password to fail"
        ok("--bind-all without password refused (fail-closed)")

        # 2. Unix socket permissions (0600), DB/WAL permissions (0600), CSPRNG secrets,
        #    protocol bounds, and MVCC snapshot isolation
        sock_path = os.path.join(td, "sec.sock")
        proc = subprocess.Popen([LLAMAD, db, "--unix", sock_path],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            assert wait_for_file(sock_path), "unix socket not created"
            assert stat.S_IMODE(os.stat(db).st_mode) == 0o600
            assert stat.S_IMODE(os.stat(db + ".wal").st_mode) == 0o600
            assert stat.S_IMODE(os.stat(sock_path).st_mode) == 0o600
            ok("owner-only 0600 permissions on .ldb, .wal, and .sock")

            c1 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c1.connect(sock_path)
            c2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c2.connect(sock_path)
            s1, s2 = startup(c1), startup(c2)
            assert s1 != s2 and s1 != 424242 and s2 != 424242
            ok(f"CSPRNG BackendKeyData secrets unique ({s1} != {s2})")

            send_q(c1, "CREATE TABLE t (id INT PRIMARY KEY, v TEXT);")
            send_q(c1, "INSERT INTO t VALUES (1, 'alpha_row');")

            # Overlong Parse statement rejected cleanly (54000)
            big_q = b"\x00" + (b"SELECT " + b"a" * 1100) + b"\x00" + struct.pack(">H", 0)
            c1.sendall(b"P" + struct.pack(">I", 4 + len(big_q)) + big_q)
            hdr = read_exact(c1, 5)
            body = read_exact(c1, struct.unpack(">I", hdr[1:5])[0] - 4)
            assert chr(hdr[0]) == "E" and b"54000" in body
            ok("overlong Parse rejected cleanly (54000)")

            # Malformed Bind OOB packet rejected cleanly (08P01), server stays alive
            pq = b"\x00SELECT $1;\x00" + struct.pack(">H", 0)
            c1.sendall(b"P" + struct.pack(">I", 4 + len(pq)) + pq)
            hdr = read_exact(c1, 5); read_exact(c1, struct.unpack(">I", hdr[1:5])[0] - 4)
            bad_bind = b"\x00\x00" + struct.pack(">H", 0) + struct.pack(">H", 1) + struct.pack(">i", 999999) + b"abc"
            c1.sendall(b"B" + struct.pack(">I", 4 + len(bad_bind)) + bad_bind)
            hdr = read_exact(c1, 5)
            body = read_exact(c1, struct.unpack(">I", hdr[1:5])[0] - 4)
            assert chr(hdr[0]) == "E" and b"08P01" in body
            ok("malformed Bind OOB packet rejected cleanly (08P01)")

            # MVCC Snapshot Read Isolation
            send_q(c1, "BEGIN;")
            send_q(c1, "INSERT INTO t VALUES (2, 'beta_row');")
            send_q(c1, "DELETE FROM t WHERE id = 1;")

            ma = send_q(c1, "SELECT id, v FROM t;")
            assert any(t == "D" and b"beta_row" in b for t, b in ma)
            assert not any(t == "D" and b"alpha_row" in b for t, b in ma)
            ok("MVCC writer view sees own uncommitted INSERT & DELETE")

            mb = send_q(c2, "SELECT id, v FROM t;")
            assert any(t == "D" and b"alpha_row" in b for t, b in mb)
            assert not any(t == "D" and b"beta_row" in b for t, b in mb)
            ok("MVCC concurrent reader sees committed snapshot (no dirty reads)")

            mb_pk1 = send_q(c2, "SELECT id, v FROM t WHERE id = 1;")
            mb_pk2 = send_q(c2, "SELECT id, v FROM t WHERE id = 2;")
            assert any(t == "D" and b"alpha_row" in b for t, b in mb_pk1)
            assert not any(t == "D" for t, b in mb_pk2)
            ok("MVCC PK fast path respects snapshot isolation")

            mw = send_q(c2, "INSERT INTO t VALUES (3, 'hijack');")
            assert any(t == "E" and b"25001" in b for t, b in mw)
            ok("concurrent write blocked safely (25001)")

            send_q(c1, "COMMIT;")
            mb2 = send_q(c2, "SELECT id, v FROM t;")
            assert any(t == "D" and b"beta_row" in b for t, b in mb2)
            assert not any(t == "D" and b"alpha_row" in b for t, b in mb2)
            ok("post-COMMIT reader immediately sees committed changes")

            c1.close()
            c2.close()
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        # 3. Native TLS 1.2/1.3 (when openssl CLI + libssl build are available)
        if shutil.which("openssl"):
            cert = os.path.join(td, "cert.pem")
            key = os.path.join(td, "key.pem")
            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost"
            ], check=True, capture_output=True)
            db_tls = os.path.join(td, "tls.ldb")
            env = os.environ.copy()
            env["LLAMADB_PASSWORD"] = "s3cr3t_test_pw"
            p_tls = subprocess.Popen(
                [LLAMAD, db_tls, "5549", "--ssl-cert", cert, "--ssl-key", key],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
            )
            try:
                time.sleep(0.4)
                raw_s = socket.create_connection(("127.0.0.1", 5549), timeout=5)
                raw_s.sendall(struct.pack(">II", 8, 80877103))
                assert raw_s.recv(1) == b"S"
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
                tls_s = ctx.wrap_socket(raw_s, server_hostname="localhost")
                ver = tls_s.version()
                assert ver in ("TLSv1.2", "TLSv1.3"), f"unexpected TLS version {ver}"
                tls_s.close()
                ok(f"native OpenSSL TLS handshake ({ver})")
                time.sleep(0.2)

                if shutil.which("psql"):
                    penv = os.environ.copy()
                    penv["PGPASSWORD"] = "s3cr3t_test_pw"
                    pr = subprocess.run([
                        "psql",
                        "host=127.0.0.1 port=5549 user=postgres dbname=llamadb sslmode=require",
                        "-tAc", "SELECT VERSION();"
                    ], env=penv, capture_output=True, text=True, timeout=10)
                    assert pr.returncode == 0 and "LlamaDB" in pr.stdout, f"psql failed: {pr.stdout} {pr.stderr}"
                    ok("psql sslmode=require + SCRAM-SHA-256 over TLS")
            finally:
                p_tls.terminate()
                p_tls.wait(timeout=5)

    print(f"=== Security / TLS / MVCC Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
