"""Run the window tests against a fresh private file and verify from another connection."""
import csv
import os
import sqlite3
import subprocess
import sys
import tempfile
import uuid
from contextlib import closing
from pathlib import Path


def write_transfer_inputs(folder):
    with (folder / "records.csv").open("x", encoding="utf-8", newline="") as out:
        writer = csv.writer(out)
        writer.writerow(("note", "id"))
        for i in range(1, 404):
            writer.writerow((f'{i} "O\'Neil",\n港' if i != 201 else r"\N", i))
    (folder / "records.json").write_text(
        '[{"id":404,"note":"中文 🧭"},{"note":null,"id":405}]', encoding="utf-8")
    (folder / "records.xml").write_text(
        "<data><row><id>406</id><note>A &amp; B</note></row></data>", encoding="utf-8")
    (folder / "fail.sql").write_text(
        "INSERT INTO stream_feed VALUES(407,'one;line');\n"
        "INSERT INTO stream_feed VALUES(405,'duplicate');\n"
        "INSERT INTO stream_feed VALUES(408,'must not run');\n", encoding="utf-8")
    text = "港x" * 3000
    with (folder / "bulk.json").open("x", encoding="utf-8") as out:
        out.write("[" + ",".join(f'{{"id":{i},"note":"{text}"}}' for i in range(1000, 1360)) + "]")
    with (folder / "bulk.xml").open("x", encoding="utf-8") as out:
        out.write("<data>")
        for i in range(2000, 2360):
            out.write(f'<row id="{i}"><note>{text}</note></row>')
        out.write("</data>")
    with (folder / "cancel.csv").open("x", encoding="utf-8") as out:
        out.write("id,note\n")
        for i in range(501, 706):
            out.write(f"{i},before stop\n")


def main():
    home = Path(os.environ["SQLPIER_HOME"])
    assert home.parent == Path("/tmp") and home.name.startswith("sqlpier-visual.")
    assert home.is_dir() and not home.is_symlink() and (home.stat().st_mode & 0o077) == 0
    path = home / (str(uuid.uuid4()) + ".sqlite")
    path.touch(mode=0o600, exist_ok=False)
    identity = path.stat().st_ino
    text = "中文x" * 650_000
    blob = b"\0\x7f\xff" * 1_500_000
    note = "片段" * 25_000
    try:
        with closing(sqlite3.connect(path)) as db:
            db.executescript("""
                CREATE TABLE orders(
                  id INTEGER PRIMARY KEY, customer TEXT NOT NULL UNIQUE, region TEXT DEFAULT 'West',
                  amount INTEGER NOT NULL CHECK(amount>=0), details JSON NOT NULL DEFAULT '{}', attachment BLOB,
                  total INTEGER GENERATED ALWAYS AS (amount * 2) STORED
                );
                CREATE TABLE large_records(id INTEGER PRIMARY KEY, label TEXT, body TEXT, payload BLOB, note TEXT);
                CREATE TABLE stream_feed(id INTEGER PRIMARY KEY, note TEXT);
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
            db.executemany("INSERT INTO large_records(id,label) VALUES(?,?)",
                           ((i, f"short {i}") for i in range(1, 101)))
            db.execute("INSERT INTO large_records VALUES(101,'original',?,?,?)", (text, blob, note))
            db.commit()
        with tempfile.TemporaryDirectory(dir=home, prefix="transfer-") as folder:
            write_transfer_inputs(Path(folder))
            replacement = b"\xff\x7f\0" * 3_000_000
            (Path(folder) / "replacement.bin").write_bytes(replacement)
            env = dict(os.environ, SQLPIER_GRID_FIXTURE=str(path), SQLPIER_TRANSFER_FIXTURE=folder)
            subprocess.run([sys.argv[1]], env=env, check=True, timeout=100)
            assert (Path(folder) / "large-record.bin").read_bytes() == blob
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            assert db.execute("SELECT * FROM large_records WHERE id=101").fetchone() == (
                101, "saved", text, replacement, note)
            print("Grid: independent SQLite readback of unchanged TEXT, replaced BLOB and original saved bytes OK")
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
            imported = db.execute("SELECT id,note FROM stream_feed ORDER BY id").fetchall()
            expected = [(i, f'{i} "O\'Neil",\n港' if i != 201 else None) for i in range(1, 404)]
            expected.extend([(404, "中文 🧭"), (405, None), (406, "A & B"), (407, "one;line")])
            expected.extend((i, "before stop") for i in range(501, 701))
            bulk = "港x" * 3000
            for start in (1000, 2000):
                expected.extend((i, bulk) for i in range(start, start + 360))
            assert imported == expected
            print("Transfer: 1327 rows including >4 MiB JSON and XML, failed SQL tail and cancelled batch absent")
            print("Grid: independent SQLite readback, rollback, generated column and integrity OK")
    finally:
        if not path.is_symlink() and path.is_file() and path.stat().st_ino == identity:
            path.unlink()


if __name__ == "__main__":
    main()
