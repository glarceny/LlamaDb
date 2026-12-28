#!/usr/bin/env python3
"""
Integration tests for FOREIGN KEY referential integrity in LlamaDB:
- Inline REFERENCES parent(col) [ON DELETE RESTRICT | CASCADE | NO ACTION]
- Table-level FOREIGN KEY (col) REFERENCES parent(col)
- DDL validation (missing parent table/column, type mismatch, non-PK/UNIQUE ref)
- INSERT / UPDATE FK enforcement + NULL passes FK (SQL standard)
- Parent key UPDATE guard (no orphan child rows)
- Atomic ON DELETE RESTRICT and multi-level ON DELETE CASCADE (plus ROLLBACK!)
- DROP TABLE / TRUNCATE blocked while referenced by active child FK
- DUMP DDL includes REFERENCES / ON DELETE CASCADE
- Full persistence across server restart ("FK01" catalog trailer)
"""
import os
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
        db = os.path.join(td, "fk.ldb")
        p = subprocess.Popen([LLAMAD, db, "5630"],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn = "host=127.0.0.1 port=5630 user=llamadb dbname=llamadb sslmode=disable"

            def q(sql):
                return subprocess.run(["/usr/bin/psql", dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      capture_output=True, text=True, timeout=10)

            # Parent + child tables (inline RESTRICT, inline CASCADE, table-level CASCADE)
            assert q("CREATE TABLE orgs (id INT PRIMARY KEY, name TEXT, code TEXT UNIQUE);").returncode == 0
            assert q("CREATE TABLE users (id INT PRIMARY KEY, org_id INT REFERENCES orgs(id) ON DELETE RESTRICT, name TEXT);").returncode == 0
            assert q("CREATE TABLE orders (id INT PRIMARY KEY, user_id INT REFERENCES users(id) ON DELETE CASCADE, amount INT);").returncode == 0
            assert q("CREATE TABLE audit_logs (id INT PRIMARY KEY, order_id INT, FOREIGN KEY (order_id) REFERENCES orders(id) ON DELETE CASCADE);").returncode == 0
            ok("CREATE TABLE with inline & table-level FOREIGN KEY (RESTRICT & CASCADE)")

            # Invalid FK DDL rejected
            assert q("CREATE TABLE bad1 (id INT PRIMARY KEY, x INT REFERENCES nope(id));").returncode != 0
            assert q("CREATE TABLE bad2 (id INT PRIMARY KEY, x INT REFERENCES orgs(nope));").returncode != 0
            assert q("CREATE TABLE bad3 (id INT PRIMARY KEY, x TEXT REFERENCES orgs(id));").returncode != 0
            assert q("CREATE TABLE bad4 (id INT PRIMARY KEY, x TEXT REFERENCES orgs(name));").returncode != 0
            ok("invalid FK DDL rejected (missing table/col, type mismatch, non-UNIQUE ref)")

            # INSERT checks + NULL allowed per SQL standard
            assert q("INSERT INTO orgs VALUES (1, 'Acme', 'ACM'), (2, 'Globex', 'GLX');").returncode == 0
            assert q("INSERT INTO users VALUES (10, 1, 'Budi'), (11, NULL, 'Guest');").returncode == 0
            bad_ins = q("INSERT INTO users VALUES (12, 999, 'Ghost');")
            assert bad_ins.returncode != 0 and "FOREIGN KEY" in bad_ins.stderr, bad_ins.stderr
            assert q("INSERT INTO orders VALUES (100, 10, 50), (101, 10, 75);").returncode == 0
            assert q("INSERT INTO audit_logs VALUES (1000, 100), (1001, 101);").returncode == 0
            assert q("INSERT INTO orders VALUES (102, 10, 99) ON CONFLICT DO NOTHING;").returncode == 0
            assert q("INSERT INTO orders VALUES (103, 999, 10) ON CONFLICT DO NOTHING;").returncode == 0
            assert q("SELECT COUNT(*) FROM orders;").stdout.strip() == "3"
            ok("FK enforced on INSERT (NULL allowed, bad ref rejected, ON CONFLICT DO NOTHING)")

            # UPDATE checks on child & parent
            bad_upd_c = q("UPDATE users SET org_id = 999 WHERE id = 10;")
            assert bad_upd_c.returncode != 0 and "FOREIGN KEY" in bad_upd_c.stderr, bad_upd_c.stderr
            bad_upd_p = q("UPDATE orgs SET id = 42 WHERE id = 1;")
            assert bad_upd_p.returncode != 0 and "FOREIGN KEY" in bad_upd_p.stderr, bad_upd_p.stderr
            assert q("UPDATE orgs SET id = 42 WHERE id = 2;").returncode == 0
            ok("FK enforced on UPDATE (child invalid ref & parent referenced key blocked)")

            # DROP TABLE & TRUNCATE blocked while referenced
            assert "FOREIGN KEY" in q("DROP TABLE orgs;").stderr
            assert "FOREIGN KEY" in q("TRUNCATE orgs;").stderr
            assert "FOREIGN KEY" in q("DROP TABLE users;").stderr
            ok("DROP TABLE and TRUNCATE blocked for referenced parent tables")

            # ON DELETE RESTRICT blocks parent delete; unused parent delete succeeds
            del_r = q("DELETE FROM orgs WHERE id = 1;")
            assert del_r.returncode != 0 and "RESTRICT" in del_r.stderr, del_r.stderr
            assert q("DELETE FROM orgs WHERE id = 42;").returncode == 0
            ok("ON DELETE RESTRICT blocks referenced parent, allows unreferenced")

            # Multi-level ON DELETE CASCADE (users -> orders -> audit_logs) inside TX + ROLLBACK
            assert q("BEGIN; DELETE FROM users WHERE id = 10; ROLLBACK;").returncode == 0
            assert q("SELECT COUNT(*) FROM users;").stdout.strip() == "2"
            assert q("SELECT COUNT(*) FROM orders;").stdout.strip() == "3"
            assert q("SELECT COUNT(*) FROM audit_logs;").stdout.strip() == "2"
            assert q("DELETE FROM users WHERE id = 10;").returncode == 0
            assert q("SELECT COUNT(*) FROM users;").stdout.strip() == "1"
            assert q("SELECT COUNT(*) FROM orders;").stdout.strip() == "0"
            assert q("SELECT COUNT(*) FROM audit_logs;").stdout.strip() == "0"
            ok("multi-level ON DELETE CASCADE atomic with ROLLBACK")

            # DUMP includes REFERENCES and ON DELETE CASCADE
            dump_out = q("DUMP orders;").stdout
            assert "REFERENCES users(id) ON DELETE CASCADE" in dump_out, dump_out
            ok("DUMP emits REFERENCES and ON DELETE CASCADE DDL")
        finally:
            p.terminate()
            p.wait(timeout=5)

        # Restart persistence ("FK01" catalog trailer)
        p2 = subprocess.Popen([LLAMAD, db, "5631"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            dsn2 = "host=127.0.0.1 port=5631 user=llamadb dbname=llamadb sslmode=disable"

            def q2(sql):
                return subprocess.run(["/usr/bin/psql", dsn2, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      capture_output=True, text=True, timeout=10)

            bad_after = q2("INSERT INTO users VALUES (20, 777, 'AfterRestart');")
            assert bad_after.returncode != 0 and "FOREIGN KEY" in bad_after.stderr, bad_after.stderr
            assert q2("INSERT INTO users VALUES (20, 1, 'RestoredOk');").returncode == 0
            assert "FOREIGN KEY" in q2("DROP TABLE orgs;").stderr
            ok("FOREIGN KEY constraints persist across server restart (FK01)")
        finally:
            p2.terminate()
            p2.wait(timeout=5)

    print(f"=== Foreign Key Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
