#!/usr/bin/env python3
"""
Integration tests for persistent secondary B+Tree indexes (CREATE [UNIQUE] INDEX,
DROP INDEX, O(log N) lookup, UNIQUE enforcement, VACUUM rebuild, SEC1 restart
persistence) and kill -9 mid-transaction + torn WAL tail crash recovery.
"""
import os
import signal
import socket
import struct
import subprocess
import tempfile
import time

LLAMAD = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "build", "llamad"))


def main():
    passed = 0

    def ok(msg):
        nonlocal passed
        passed += 1
        print(f"[PASS] {msg}")

    with tempfile.TemporaryDirectory() as td:
        db = os.path.join(td, "sec_idx.ldb")
        p = subprocess.Popen([LLAMAD, db, "5620"],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn = "host=127.0.0.1 port=5620 user=llamadb dbname=llamadb sslmode=disable"

            def q(sql):
                return subprocess.run(["/usr/bin/psql", dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      capture_output=True, text=True, timeout=10)

            assert q("CREATE TABLE users (id INT PRIMARY KEY, name TEXT, emp_code INT);").returncode == 0
            assert q("INSERT INTO users VALUES (1, 'Budi', 1001), (2, 'Sari', 1002), (3, 'Andi', 1003);").returncode == 0

            assert q("CREATE UNIQUE INDEX idx_emp ON users (emp_code);").returncode == 0
            assert q("CREATE UNIQUE INDEX IF NOT EXISTS idx_emp ON users (emp_code);").returncode == 0
            idx_out = q("SHOW INDEXES;").stdout
            assert "users_pkey" in idx_out and "idx_emp" in idx_out and "unique btree (300-way)" in idx_out
            ok("CREATE UNIQUE INDEX + SHOW INDEXES lists primary & secondary B+Tree")

            # Duplicate emp_code rejected on future INSERT AND UPDATE!
            dup = q("INSERT INTO users VALUES (99, 'Dup', 1002);")
            assert dup.returncode != 0 and "UNIQUE INDEX" in dup.stderr, dup.stderr
            dup_u = q("UPDATE users SET emp_code = 1001 WHERE id = 2;")
            assert dup_u.returncode != 0 and "UNIQUE INDEX" in dup_u.stderr, dup_u.stderr
            ok("UNIQUE INDEX rejects duplicate secondary key on INSERT and UPDATE")

            # O(log N) lookup, UPDATE, INSERT, VACUUM rebuild, TX guard
            assert q("SELECT name FROM users WHERE emp_code = 1002;").stdout.strip() == "Sari"
            assert q("UPDATE users SET emp_code = 2002 WHERE id = 2;").returncode == 0
            assert q("SELECT name FROM users WHERE emp_code = 2002;").stdout.strip() == "Sari"
            assert q("INSERT INTO users VALUES (4, 'Dewi', 1004);").returncode == 0
            assert q("SELECT name FROM users WHERE emp_code = 1004;").stdout.strip() == "Dewi"
            assert q("VACUUM users;").returncode == 0
            assert q("SELECT name FROM users WHERE emp_code = 2002;").stdout.strip() == "Sari"
            assert q("SELECT name FROM users WHERE emp_code = 1004;").stdout.strip() == "Dewi"
            assert "transaction block" in q("BEGIN; DROP INDEX idx_emp; ROLLBACK;").stderr
            ok("secondary index lookup, UPDATE, INSERT, VACUUM rebuild, and TX guard")
        finally:
            p.terminate()
            p.wait(timeout=5)

        p2 = subprocess.Popen([LLAMAD, db, "5621"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn2 = "host=127.0.0.1 port=5621 user=llamadb dbname=llamadb sslmode=disable"

            def q2(sql):
                return subprocess.run(["/usr/bin/psql", dsn2, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      capture_output=True, text=True, timeout=10)

            assert "idx_emp" in q2("SHOW INDEXES;").stdout
            assert q2("SELECT name FROM users WHERE emp_code = 2002;").stdout.strip() == "Sari"
            dup2 = q2("INSERT INTO users VALUES (100, 'DupAfterRestart', 2002);")
            assert dup2.returncode != 0 and "UNIQUE INDEX" in dup2.stderr, dup2.stderr
            assert q2("DROP INDEX idx_emp;").returncode == 0
            assert "idx_emp" not in q2("SHOW INDEXES;").stdout
            assert q2("DROP INDEX IF EXISTS idx_emp;").returncode == 0
            ok("secondary index persisted across restart (SEC1), UNIQUE enforced, DROP INDEX works")

            # TEXT secondary UNIQUE index (64-bit FNV-1a hash + exact byte check)
            assert q2("CREATE TABLE accounts (id INT PRIMARY KEY, email TEXT, dept TEXT);").returncode == 0
            assert q2("INSERT INTO accounts VALUES (1, 'budi@example.com', 'eng'), (2, 'sari@example.com', 'eng'), (3, 'andi@example.com', 'ops');").returncode == 0
            assert q2("CREATE UNIQUE INDEX idx_email ON accounts (email);").returncode == 0
            idx_t = q2("SHOW INDEXES;").stdout
            assert "idx_email" in idx_t and "unique btree (text hash)" in idx_t, idx_t
            assert q2("SELECT id FROM accounts WHERE email = 'sari@example.com';").stdout.strip() == "2"
            dup_t = q2("INSERT INTO accounts VALUES (99, 'budi@example.com', 'sales');")
            assert dup_t.returncode != 0 and "UNIQUE INDEX" in dup_t.stderr, dup_t.stderr
            dup_tu = q2("UPDATE accounts SET email = 'andi@example.com' WHERE id = 2;")
            assert dup_tu.returncode != 0 and "UNIQUE INDEX" in dup_tu.stderr, dup_tu.stderr
            assert q2("UPDATE accounts SET email = 'sari.new@example.com' WHERE id = 2;").returncode == 0
            assert q2("SELECT id FROM accounts WHERE email = 'sari.new@example.com';").stdout.strip() == "2"
            assert q2("SELECT id FROM accounts WHERE email = 'sari@example.com';").stdout.strip() == ""
            assert q2("VACUUM accounts;").returncode == 0
            assert q2("SELECT id FROM accounts WHERE email = 'sari.new@example.com';").stdout.strip() == "2"
            # Multi-index per table: add non-unique dept + UNIQUE INT code simultaneously!
            assert q2("CREATE INDEX idx_dept ON accounts (dept);").returncode == 0
            assert q2("CREATE UNIQUE INDEX idx_acct_id_alias ON accounts (id);").returncode == 0
            idx_m = q2("SHOW INDEXES;").stdout
            assert "idx_email" in idx_m and "idx_dept" in idx_m and "idx_acct_id_alias" in idx_m, idx_m
            eng_rows = [l for l in q2("SELECT id FROM accounts WHERE dept = 'eng';").stdout.strip().splitlines() if l]
            assert len(eng_rows) == 2, eng_rows
            assert q2("VACUUM accounts;").returncode == 0
            assert q2("SELECT id FROM accounts WHERE email = 'sari.new@example.com';").stdout.strip() == "2"
            # Drop middle index and confirm remaining indexes still work
            assert q2("DROP INDEX idx_dept;").returncode == 0
            idx_after = q2("SHOW INDEXES;").stdout
            assert "idx_dept" not in idx_after and "idx_email" in idx_after and "idx_acct_id_alias" in idx_after, idx_after
            assert q2("DROP INDEX idx_email;").returncode == 0
            assert q2("DROP INDEX idx_acct_id_alias;").returncode == 0
            ok("TEXT UNIQUE + multi-index per table (SEC2) + VACUUM rebuild + partial DROP INDEX")
        finally:
            p2.terminate()
            p2.wait(timeout=5)

        # Mid-transaction SIGKILL (kill -9) + torn WAL tail recovery
        db_crash = os.path.join(td, "crash.ldb")
        p3 = subprocess.Popen([LLAMAD, db_crash, "5622"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn3 = "host=127.0.0.1 port=5622 user=llamadb dbname=llamadb sslmode=disable"
            subprocess.run(["/usr/bin/psql", dsn3, "-v", "ON_ERROR_STOP=1", "-c",
                            "CREATE TABLE ledger (id INT PRIMARY KEY, note TEXT);"], check=True, capture_output=True)
            subprocess.run(["/usr/bin/psql", dsn3, "-v", "ON_ERROR_STOP=1", "-c",
                            "INSERT INTO ledger VALUES (1, 'committed_ok');"], check=True, capture_output=True)
            s = socket.create_connection(("127.0.0.1", 5622), timeout=5)
            params = b"user\x00postgres\x00database\x00llamadb\x00\x00"
            s.sendall(struct.pack(">II", 8 + len(params), 196608) + params)
            time.sleep(0.1)
            for st in (b"BEGIN;\x00", b"INSERT INTO ledger VALUES (2, 'uncommitted_lost');\x00"):
                s.sendall(b"Q" + struct.pack(">I", 4 + len(st)) + st)
                time.sleep(0.05)
            os.kill(p3.pid, signal.SIGKILL)
            p3.wait(timeout=5)
            s.close()
        except Exception:
            p3.kill()
            p3.wait(timeout=5)
            raise

        with open(db_crash + ".wal", "ab") as f:
            f.write(b"\xDE\xAD\xBE\xEF\x01")

        p4 = subprocess.Popen([LLAMAD, db_crash, "5623"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn4 = "host=127.0.0.1 port=5623 user=llamadb dbname=llamadb sslmode=disable"
            r = subprocess.run(["/usr/bin/psql", dsn4, "-tAc", "SELECT id, note FROM ledger;"],
                               capture_output=True, text=True, timeout=10)
            assert "1|committed_ok" in r.stdout and "uncommitted_lost" not in r.stdout, r.stdout
            ok("kill -9 mid-TX + torn WAL tail recovery verified")
        finally:
            p4.terminate()
            p4.wait(timeout=5)

    print(f"=== Secondary Index & Crash Recovery Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
