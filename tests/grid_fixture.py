"""Run the window tests against a fresh private file and verify from another connection."""
import os
import sqlite3
import subprocess
import sys
import uuid
from contextlib import closing
from pathlib import Path


def main():
    home = Path(os.environ["SQLPIER_HOME"])
    assert home.parent == Path("/tmp") and home.name.startswith("sqlpier-visual.")
    assert home.is_dir() and not home.is_symlink() and (home.stat().st_mode & 0o077) == 0
    path = home / (str(uuid.uuid4()) + ".sqlite")
    path.touch(mode=0o600, exist_ok=False)
    identity = path.stat().st_ino
    try:
        with closing(sqlite3.connect(path)) as db:
            db.executescript("""
                CREATE TABLE orders(
                  id INTEGER PRIMARY KEY, customer TEXT NOT NULL UNIQUE, region TEXT DEFAULT 'West',
                  amount INTEGER NOT NULL CHECK(amount>=0), details JSON NOT NULL DEFAULT '{}', attachment BLOB,
                  total INTEGER GENERATED ALWAYS AS (amount * 2) STORED
                );
                CREATE TABLE no_key(description TEXT);
                CREATE TABLE composite(
                  tenant TEXT NOT NULL, sequence INTEGER NOT NULL, note TEXT DEFAULT 'new',
                  photo BLOB DEFAULT X'00ff', PRIMARY KEY(tenant,sequence)
                );
                INSERT INTO no_key VALUES ('Duplicate'), ('Duplicate');
                CREATE VIEW names AS SELECT id,customer FROM orders;
            """)
            db.executemany(
                "INSERT INTO orders VALUES(?,?,?,?,?,?)",
                ((i, f"Customer {i:03}", "East" if i % 2 else "West", i * 10,
                  '{"active":true}', b"\0\x7f\xff") for i in range(1, 225)),
            )
            db.commit()
        env = dict(os.environ, SQLPIER_GRID_FIXTURE=str(path))
        subprocess.run([sys.argv[1]], env=env, check=True, timeout=100)
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            row = db.execute("SELECT customer,region,amount,total FROM orders WHERE id=1").fetchone()
            assert row == ("Marina 港", None, 42, 84), row
            assert db.execute("SELECT amount FROM orders WHERE id=2").fetchone() == (20,)
            assert db.execute("SELECT amount FROM orders WHERE id=3").fetchone() == (91,)
            assert db.execute("SELECT amount FROM orders WHERE id=4").fetchone() == (45,)
            assert db.execute("SELECT customer FROM orders WHERE id=10").fetchone() == ("Renamed 010",)
            assert db.execute("SELECT customer FROM orders WHERE id=11").fetchone() == ("Customer 011",)
            assert db.execute("SELECT amount FROM orders WHERE id=201").fetchone() == (875,)
            assert db.execute("SELECT count(*) FROM orders").fetchone() == (224,)
            assert db.execute("SELECT count(*) FROM no_key").fetchone() == (2,)
            assert db.execute("SELECT * FROM composite").fetchall() == [
                ("O'Neil", 7, "首行 🧭", b"\x00\x7f\x01")
            ]
            print("Grid: independent SQLite readback, rollback, generated column and integrity OK")
    finally:
        if not path.is_symlink() and path.is_file() and path.stat().st_ino == identity:
            path.unlink()


if __name__ == "__main__":
    main()
