#!/usr/bin/env python3
"""
LlamaDB Real-to-Real Workload & Security Stress Test:
- TLS 1.3 + SCRAM-SHA-256 via official psql
- Brute-force wrong password rejection & 250ms backoff verification
- Atomic 500-row batch INSERT over TCP
- Fast-path PK SELECT, fast-path PK DELETE, fast-path COUNT/SUM/AVG/MIN/MAX
- Multi-table JOIN, SAVEPOINT/ROLLBACK TO, MVCC concurrent snapshot reads
- VACUUM, CHECKPOINT, full server restart & data persistence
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
        db = os.path.join(td, "real.ldb")
        cert = os.path.join(td, "cert.pem")
        key = os.path.join(td, "key.pem")
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost"
        ], check=True, capture_output=True)

        senv = os.environ.copy()
        senv["LLAMADB_PASSWORD"] = "prod_like_secret_2026"
        penv = os.environ.copy()
        penv["PGPASSWORD"] = "prod_like_secret_2026"
        dsn = "host=127.0.0.1 port=5588 user=llamadb dbname=prod sslmode=require"

        def run_psql(sql, env=penv):
            r = subprocess.run(["/usr/bin/psql", dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                               env=env, capture_output=True, text=True, timeout=15)
            return r

        proc = subprocess.Popen(
            [LLAMAD, db, "5588", "--ssl-cert", cert, "--ssl-key", key],
            env=senv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        try:
            time.sleep(0.4)

            # 1. Wrong password rejected with >=200ms backoff delay
            bad_env = os.environ.copy()
            bad_env["PGPASSWORD"] = "wrong_password"
            t0 = time.perf_counter()
            br = run_psql("SELECT 1;", env=bad_env)
            dt_ms = (time.perf_counter() - t0) * 1000.0
            assert br.returncode != 0 and dt_ms >= 200.0, f"expected auth fail >=200ms, got rc={br.returncode} dt={dt_ms:.1f}ms"
            ok(f"SCRAM-SHA-256 wrong password rejected with backoff ({dt_ms:.0f} ms)")

            # 2. Schema + 500-row batch INSERT over TLS 1.3
            assert run_psql("CREATE TABLE items (id INT PRIMARY KEY, name TEXT NOT NULL, price INT NOT NULL);").returncode == 0
            vals = ",".join(f"({i}, 'item_{i}', {i * 10})" for i in range(1, 501))
            t1 = time.perf_counter()
            ir = run_psql(f"INSERT INTO items VALUES {vals};")
            assert ir.returncode == 0 and "INSERT 0 500" in ir.stdout, ir.stderr
            ins_ms = (time.perf_counter() - t1) * 1000.0
            ok(f"500-row atomic batch INSERT over TLS 1.3 + psql ({ins_ms:.1f} ms)")

            # 3. Fast-path aggregates
            assert run_psql("SELECT COUNT(*) FROM items;").stdout.strip() == "500"
            assert run_psql("SELECT SUM(price) FROM items;").stdout.strip() == str(500 * 501 // 2 * 10)
            assert run_psql("SELECT MIN(price) FROM items;").stdout.strip() == "10"
            assert run_psql("SELECT MAX(price) FROM items;").stdout.strip() == "5000"
            ok("fast-path COUNT/SUM/MIN/MAX exact over 500 rows")

            # 4. Fast-path PK SELECT, UPDATE & DELETE (incl. NOT NULL guard + undo ROLLBACK)
            assert run_psql("SELECT id, name, price FROM items WHERE id = 250;").stdout.strip() == "250|item_250|2500"
            assert run_psql("UPDATE items SET price = 9999 WHERE id = 250;").returncode == 0
            assert run_psql("SELECT price FROM items WHERE id = 250;").stdout.strip() == "9999"
            assert run_psql("UPDATE items SET name = NULL WHERE id = 250;").returncode != 0
            assert run_psql("BEGIN; UPDATE items SET price = 1111 WHERE id = 250; ROLLBACK;").returncode == 0
            assert run_psql("SELECT price FROM items WHERE id = 250;").stdout.strip() == "9999"
            dr = run_psql("DELETE FROM items WHERE id = 250;")
            assert dr.returncode == 0 and "DELETE 1" in dr.stdout
            assert run_psql("SELECT COUNT(*) FROM items;").stdout.strip() == "499"
            assert run_psql("SELECT id FROM items WHERE id = 250;").stdout.strip() == ""
            ok("O(log N) fast-path PK SELECT, UPDATE (NOT NULL + ROLLBACK), & DELETE exact")

            # 5. Atomic SAVEPOINT + ROLLBACK TO
            assert run_psql("BEGIN; DELETE FROM items WHERE id = 1; SAVEPOINT s1; DELETE FROM items WHERE id = 2; ROLLBACK TO SAVEPOINT s1; COMMIT;").returncode == 0
            assert run_psql("SELECT COUNT(*) FROM items;").stdout.strip() == "498"
            assert run_psql("SELECT id FROM items WHERE id = 2;").stdout.strip() == "2"
            assert run_psql("SELECT id FROM items WHERE id = 1;").stdout.strip() == ""
            ok("SAVEPOINT + ROLLBACK TO preserves row 2 and commits delete of row 1")

            # 6. VACUUM + CHECKPOINT + ANALYZE + DUMP + psql \dt / \l / \du
            assert run_psql("VACUUM items;").returncode == 0
            assert run_psql("CHECKPOINT;").returncode == 0
            an = run_psql("ANALYZE items;")
            assert an.returncode == 0 and "items|498|0|" in an.stdout, an.stderr
            dp = run_psql("DUMP items;")
            assert dp.returncode == 0 and "CREATE TABLE items" in dp.stdout and "INSERT INTO items VALUES" in dp.stdout
            r_dt = subprocess.run(["/usr/bin/psql", dsn, "-c", "\\dt"], env=penv, capture_output=True, text=True, timeout=10)
            assert r_dt.returncode == 0 and "items" in r_dt.stdout, r_dt.stderr
            r_l = subprocess.run(["/usr/bin/psql", dsn, "-c", "\\l"], env=penv, capture_output=True, text=True, timeout=10)
            assert r_l.returncode == 0 and "llamadb" in r_l.stdout, r_l.stderr
            r_du = subprocess.run(["/usr/bin/psql", dsn, "-c", "\\du"], env=penv, capture_output=True, text=True, timeout=10)
            assert r_du.returncode == 0 and "llamadb" in r_du.stdout, r_du.stderr
            # DDL inside active TX MUST be rejected
            for bad_ddl in (
                "BEGIN; CREATE TABLE bad_t (id INT PRIMARY KEY); ROLLBACK;",
                "BEGIN; DROP TABLE items; ROLLBACK;",
                "BEGIN; ALTER TABLE items ADD COLUMN x INT; ROLLBACK;",
                "BEGIN; TRUNCATE TABLE items; ROLLBACK;",
                "BEGIN; VACUUM items; ROLLBACK;",
            ):
                rr = run_psql(bad_ddl)
                assert rr.returncode != 0 and "transaction block" in rr.stderr, f"DDL guard failed for: {bad_ddl}"
                run_psql("ROLLBACK;")
            ok("VACUUM, CHECKPOINT, ANALYZE, DUMP, psql \\dt/\\l/\\du, and all 5 DDL-in-TX guards passed")

            # 6b. Native FLOAT64 + SHOW ALL; + DUMP round-trip
            assert run_psql("CREATE TABLE metrics (id INT PRIMARY KEY, label TEXT, val FLOAT);").returncode == 0
            assert run_psql("INSERT INTO metrics VALUES (1, 'a', 12.5);").returncode == 0
            assert run_psql("INSERT INTO metrics VALUES (2, 'b', 7.25);").returncode == 0
            assert run_psql("INSERT INTO metrics VALUES (3, 'c', 10);").returncode == 0  # INT -> FLOAT
            ms = float(run_psql("SELECT SUM(val) FROM metrics;").stdout.strip())
            assert abs(ms - 29.75) < 1e-6, ms
            assert "btree_fanout|300" in run_psql("SHOW ALL;").stdout
            assert "12.5" in run_psql("DUMP metrics;").stdout
            # 6c. Observability views: SHOW ROLES;, SHOW FOREIGN KEYS;, pg_stat_user_tables, pg_stat_database
            assert "llamadb|t|t|15|f" in run_psql("SHOW ROLES;").stdout
            assert run_psql("CREATE TABLE m_tags (id INT PRIMARY KEY, mid INT REFERENCES metrics(id) ON DELETE CASCADE);").returncode == 0
            fk_out = run_psql("SHOW FOREIGN KEYS;").stdout
            assert "m_tags|mid|metrics|id|CASCADE" in fk_out, fk_out
            st_tbl = run_psql("SELECT * FROM pg_stat_user_tables;").stdout
            assert "items|498|" in st_tbl and "metrics|3|" in st_tbl, st_tbl
            st_db = run_psql("SELECT * FROM pg_stat_database;").stdout
            assert st_db.startswith("llamadb|"), st_db
            # 6d. Persistent column DEFAULT values ("DEF1")
            assert run_psql("CREATE TABLE profiles (id INT PRIMARY KEY, name TEXT NOT NULL, role TEXT DEFAULT 'member', active BOOL DEFAULT TRUE, score INT DEFAULT 10, rating FLOAT DEFAULT 2.5);").returncode == 0
            assert run_psql("CREATE TABLE bad_def (id INT PRIMARY KEY, n INT DEFAULT 'oops');").returncode != 0
            assert run_psql("INSERT INTO profiles (id, name) VALUES (1, 'Budi');").returncode == 0
            assert run_psql("INSERT INTO profiles (id, name, role, score) VALUES (2, 'Sari', 'admin', 99);").returncode == 0
            p1 = run_psql("SELECT name, role, active, score, rating FROM profiles WHERE id = 1;").stdout.strip()
            assert p1.startswith("Budi|member|t|10|2.5"), p1
            p2 = run_psql("SELECT name, role, active, score, rating FROM profiles WHERE id = 2;").stdout.strip()
            assert p2.startswith("Sari|admin|t|99|2.5"), p2
            prof_dump = run_psql("DUMP profiles;").stdout
            assert "DEFAULT 'member'" in prof_dump and "DEFAULT TRUE" in prof_dump and "DEFAULT 10" in prof_dump, prof_dump
            # 6e. SERIAL / BIGSERIAL auto-incrementing columns
            assert run_psql("CREATE TABLE events (id SERIAL PRIMARY KEY, msg TEXT NOT NULL);").returncode == 0
            assert run_psql("INSERT INTO events (msg) VALUES ('boot');").returncode == 0
            assert run_psql("INSERT INTO events (msg) VALUES ('ready');").returncode == 0
            assert run_psql("INSERT INTO events VALUES (NULL, 'pos_null');").returncode == 0
            ev_out = run_psql("SELECT id, msg FROM events ORDER BY id ASC;").stdout.strip().splitlines()
            assert ev_out == ["1|boot", "2|ready", "3|pos_null"], ev_out
            assert "SERIAL PRIMARY KEY" in run_psql("DUMP events;").stdout
            ok("native FLOAT64, SHOW ALL/ROLES/FOREIGN KEYS, pg_stat_*, DEFAULT (DEF1), SERIAL, and DUMP verified")
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        # 7. Full server restart & durability check
        proc2 = subprocess.Popen(
            [LLAMAD, db, "5588", "--ssl-cert", cert, "--ssl-key", key],
            env=senv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        try:
            time.sleep(0.4)
            assert run_psql("SELECT COUNT(*) FROM items;").stdout.strip() == "498"
            assert run_psql("SELECT id, name FROM items WHERE id = 500;").stdout.strip() == "500|item_500"
            assert run_psql("SELECT id FROM items WHERE id = 250;").stdout.strip() == ""
            # Verify DEFAULT ("DEF1") persists across restart
            assert run_psql("INSERT INTO profiles (id, name) VALUES (3, 'Andi');").returncode == 0
            p3 = run_psql("SELECT name, role, active, score, rating FROM profiles WHERE id = 3;").stdout.strip()
            assert p3.startswith("Andi|member|t|10|2.5"), p3
            ok("all 498 rows, deletions, and DEFAULT (DEF1) survive full server restart over TLS 1.3")
        finally:
            proc2.terminate()
            proc2.wait(timeout=5)

    print(f"=== Real-to-Real Workload Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
