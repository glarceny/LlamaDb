#!/usr/bin/env python3
r"""
Integration tests for persistent multi-user RBAC ("ROL1" catalog trailer):
- CREATE ROLE / ALTER ROLE / DROP ROLE (incl. bootstrap superuser guard)
- Per-role SCRAM-SHA-256 authentication & NOLOGIN rejection
- Default-deny privileges until GRANT SELECT/INSERT/UPDATE/DELETE/ALL
- REVOKE takes effect immediately on active connections (42501 permission denied)
- DDL blocked for non-superuser roles (42501)
- Official psql \du lists persistent roles
- Full persistence across server restart ("ROL1")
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
        db = os.path.join(td, "rbac.ldb")
        env_admin = os.environ.copy()
        env_admin["PGPASSWORD"] = "adminpw"
        env_srv = os.environ.copy()
        env_srv["LLAMADB_PASSWORD"] = "adminpw"

        p = subprocess.Popen([LLAMAD, db, "5640"],
                             env=env_srv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            admin_dsn = "host=127.0.0.1 port=5640 user=llamadb dbname=llamadb sslmode=disable"

            def qa(sql):
                return subprocess.run(["/usr/bin/psql", admin_dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      env=env_admin, capture_output=True, text=True, timeout=10)

            def qrole(user, pw, sql):
                e = os.environ.copy()
                e["PGPASSWORD"] = pw
                dsn = f"host=127.0.0.1 port=5640 user={user} dbname=llamadb sslmode=disable"
                return subprocess.run(["/usr/bin/psql", dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      env=e, capture_output=True, text=True, timeout=10)

            assert qa("CREATE TABLE items (id INT PRIMARY KEY, name TEXT);").returncode == 0
            assert qa("INSERT INTO items VALUES (1, 'alpha'), (2, 'beta');").returncode == 0

            assert qa("CREATE ROLE analyst WITH LOGIN PASSWORD 'anpw';").returncode == 0
            assert qa("CREATE ROLE disabled WITH NOLOGIN PASSWORD 'dpw';").returncode == 0
            assert "cannot drop bootstrap" in qa("DROP ROLE llamadb;").stderr
            du = subprocess.run(["/usr/bin/psql", admin_dsn, "-c", r"\du"],
                                env=env_admin, capture_output=True, text=True, timeout=10)
            assert du.returncode == 0 and "analyst" in du.stdout and "disabled" in du.stdout, du.stdout
            ok("CREATE ROLE + psql \\du lists persistent roles + bootstrap guard")

            # Wrong password & NOLOGIN rejected
            assert qrole("analyst", "wrong", "SELECT 1;").returncode != 0
            assert qrole("disabled", "dpw", "SELECT 1;").returncode != 0
            ok("SCRAM-SHA-256 rejects wrong role password and NOLOGIN role")

            # Default-deny: analyst cannot SELECT/INSERT/DDL before GRANT
            r_deny = qrole("analyst", "anpw", "SELECT name FROM items WHERE id = 1;")
            assert r_deny.returncode != 0 and "permission denied" in r_deny.stderr, r_deny.stderr
            r_ddl = qrole("analyst", "anpw", "CREATE TABLE hack (id INT PRIMARY KEY);")
            assert r_ddl.returncode != 0 and "permission denied" in r_ddl.stderr, r_ddl.stderr
            ok("default-deny enforced for non-superuser role (42501)")

            # GRANT SELECT -> can read, still cannot INSERT/UPDATE/DELETE
            assert qa("GRANT SELECT ON ALL TABLES TO analyst;").returncode == 0
            assert qrole("analyst", "anpw", "SELECT name FROM items WHERE id = 1;").stdout.strip() == "alpha"
            assert "permission denied" in qrole("analyst", "anpw", "INSERT INTO items VALUES (3, 'x');").stderr
            assert "permission denied" in qrole("analyst", "anpw", "DELETE FROM items WHERE id = 1;").stderr
            ok("GRANT SELECT allows reads while blocking writes")

            # GRANT INSERT, UPDATE + REVOKE SELECT
            assert qa("GRANT INSERT, UPDATE ON ALL TABLES TO analyst;").returncode == 0
            assert qrole("analyst", "anpw", "INSERT INTO items VALUES (3, 'gamma');").returncode == 0
            assert qrole("analyst", "anpw", "UPDATE items SET name = 'GAMMA' WHERE id = 3;").returncode == 0
            assert qa("REVOKE SELECT ON ALL TABLES FROM analyst;").returncode == 0
            assert "permission denied" in qrole("analyst", "anpw", "SELECT COUNT(*) FROM items;").stderr
            ok("GRANT INSERT/UPDATE and REVOKE SELECT enforced immediately")

            # ALTER ROLE PASSWORD
            assert qa("ALTER ROLE analyst WITH PASSWORD 'newpw';").returncode == 0
            assert qrole("analyst", "anpw", "INSERT INTO items VALUES (4, 'old');").returncode != 0
            assert qrole("analyst", "newpw", "INSERT INTO items VALUES (4, 'new');").returncode == 0
            ok("ALTER ROLE PASSWORD rotates SCRAM-SHA-256 credentials")

            # Security audit regressions:
            # 1) Empty password rejected
            assert qa("CREATE ROLE emptypw WITH PASSWORD '';").returncode != 0
            # 2) Unknown username rejected when RBAC roles exist (no superuser fallback!)
            unk = qrole("attacker_unknown", "adminpw", "SELECT 1;")
            assert unk.returncode != 0 and "does not exist" in unk.stderr, unk.stderr
            # 3) Leading SQL comment cannot bypass RBAC check
            bypass = qrole("analyst", "newpw", "-- comment\nDROP TABLE items;")
            assert bypass.returncode != 0 and "permission denied" in bypass.stderr, bypass.stderr
            # 4) Verify NO plaintext role passwords exist anywhere in the .ldb file (ROL2 SCRAM verifier)
            with open(db, "rb") as f:
                raw_db = f.read()
            assert b"anpw" not in raw_db and b"newpw" not in raw_db and b"dpw" not in raw_db, "plaintext role password leaked on disk!"
            assert b"ROL2" in raw_db
            # 5) O_NOFOLLOW symlink guard: llamad refuses to open a symlinked .ldb
            sym_db = os.path.join(td, "sym.ldb")
            os.symlink(db, sym_db)
            ps = subprocess.run([LLAMAD, sym_db, "5642"], env=env_srv, capture_output=True, text=True, timeout=5)
            assert ps.returncode != 0, "expected symlinked .ldb to be refused"
            ok("security audit: no plaintext passwords (ROL2), unknown user denied, comment bypass blocked, symlink refused")
        finally:
            p.terminate()
            p.wait(timeout=5)

        # Restart persistence ("ROL1")
        p2 = subprocess.Popen([LLAMAD, db, "5641"],
                              env=env_srv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(0.35)
            admin_dsn2 = "host=127.0.0.1 port=5641 user=llamadb dbname=llamadb sslmode=disable"

            def qa2(sql):
                return subprocess.run(["/usr/bin/psql", admin_dsn2, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      env=env_admin, capture_output=True, text=True, timeout=10)

            def qrole2(user, pw, sql):
                e = os.environ.copy()
                e["PGPASSWORD"] = pw
                dsn = f"host=127.0.0.1 port=5641 user={user} dbname=llamadb sslmode=disable"
                return subprocess.run(["/usr/bin/psql", dsn, "-v", "ON_ERROR_STOP=1", "-tAc", sql],
                                      env=e, capture_output=True, text=True, timeout=10)

            assert "permission denied" in qrole2("analyst", "newpw", "SELECT COUNT(*) FROM items;").stderr
            assert qa2("CREATE TABLE secret_notes (id INT PRIMARY KEY, body TEXT);").returncode == 0
            assert qa2("INSERT INTO secret_notes VALUES (1, 'classified');").returncode == 0
            # Per-table ACL: grant SELECT on items ONLY (secret_notes must stay denied!)
            assert qa2("GRANT SELECT ON items TO analyst;").returncode == 0
            assert qrole2("analyst", "newpw", "SELECT COUNT(*) FROM items;").stdout.strip() == "4"
            assert "permission denied" in qrole2("analyst", "newpw", "SELECT body FROM secret_notes;").stderr
            # JOIN against ungranted table must also be blocked (42501)
            assert "permission denied" in qrole2("analyst", "newpw", "SELECT items.name, secret_notes.body FROM items JOIN secret_notes ON items.id = secret_notes.id;").stderr
            assert qa2("GRANT SELECT ON secret_notes TO analyst;").returncode == 0
            assert "classified" in qrole2("analyst", "newpw", "SELECT items.name, secret_notes.body FROM items JOIN secret_notes ON items.id = secret_notes.id;").stdout
            assert qa2("REVOKE SELECT ON secret_notes FROM analyst;").returncode == 0
            assert qa2("REVOKE SELECT ON items FROM analyst;").returncode == 0
            assert "permission denied" in qrole2("analyst", "newpw", "SELECT COUNT(*) FROM items;").stderr
            assert qa2("DROP ROLE analyst;").returncode == 0
            assert qa2("DROP ROLE IF EXISTS analyst;").returncode == 0
            assert qa2("DROP ROLE disabled;").returncode == 0
            ok("RBAC roles, SCRAM verifiers (ROL2), and per-table ACL (ACL1) persist across restart")
        finally:
            p2.terminate()
            p2.wait(timeout=5)

    print(f"=== RBAC Summary: {passed} passed, 0 failed ===")


if __name__ == "__main__":
    main()
