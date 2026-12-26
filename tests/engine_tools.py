"""Opt-in tool checks against brand-new loopback-only database containers.

The ordinary test batch never starts these. The application consumes an in-memory
copy of the native metadata replies. All writes stay on the identity-checked
connection to the temporary schema. No user connection file is consulted.
"""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import plistlib
import socket
import subprocess
import tempfile
import time

import integration as lab
from transport import stop_fixture


SERVERS = (("sqlpier-tools-maria", "mariadb:10.11"), ("sqlpier-tools-mysql", "mysql:8.4"))
CHANGES = (
    """CREATE TABLE pier_tool (
        id INT NOT NULL PRIMARY KEY, amount INT NULL DEFAULT 7,
        title VARCHAR(40) NULL DEFAULT 'seed', payload VARBINARY(20),
        INDEX ix_tool (title)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci""",
    """ALTER TABLE pier_tool CHANGE COLUMN title note VARCHAR(80) NULL DEFAULT 'seed'
        COMMENT '港 <tag>&' AFTER id, DROP INDEX ix_tool, ADD UNIQUE INDEX uq_tool (note(32), id)""",
    "CREATE TRIGGER pier_trigger BEFORE INSERT ON pier_tool FOR EACH ROW SET NEW.amount=COALESCE(NEW.amount,7)",
    "INSERT INTO pier_tool VALUES (1,'first',1,X'01'),(2,'second',2,X'02'),(3,'third',NULL,X'03')",
    "UPDATE pier_tool SET amount=DEFAULT, note=NULL, payload=X'' WHERE id IN (1,2)",
    "UPDATE pier_tool SET note='' WHERE id=2",
    "CREATE VIEW pier_temp_view AS SELECT id,note FROM pier_tool",
    "RENAME TABLE pier_temp_view TO pier_view",
    "ALTER VIEW pier_view AS SELECT id,note,amount FROM pier_tool",
    "CREATE PROCEDURE pier_procedure() READS SQL DATA SELECT COUNT(*) AS total FROM pier_tool",
    "CREATE FUNCTION pier_function(n INT) RETURNS INT DETERMINISTIC NO SQL RETURN n+1",
    """CREATE EVENT pier_paused ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 3 YEAR
        DISABLE DO SET @pier_fixture = 1""",
    "ALTER EVENT pier_paused RENAME TO pier_event",
)
REPORTS = (
    "SELECT VERSION() AS version, CURRENT_USER() AS account", "SHOW FULL PROCESSLIST",
    "SHOW GLOBAL VARIABLES", "SHOW GLOBAL STATUS", "SHOW GRANTS", "SHOW ENGINES",
    "SHOW CHARACTER SET", "SHOW COLLATION",
)


def exercise(pid):
    def execute(sql):
        return lab.execute(pid, sql, confirmed=True)

    for sql in CHANGES:
        execute(sql)
    columns = execute("SHOW FULL COLUMNS FROM pier_tool")["rows"]
    assert [row[0] for row in columns] == ["id", "note", "amount", "payload"]
    assert columns[1][1:4] == ["varchar(80)", "utf8mb4_unicode_ci", "YES"]
    assert columns[1][5] == "seed" and columns[1][8] == "港 <tag>&"
    indexes = execute("SHOW INDEX FROM pier_tool")["rows"]
    assert not any(r[2] == "ix_tool" for r in indexes)
    assert [(r[1], r[3], r[4], r[7]) for r in indexes if r[2] == "uq_tool"] == [
        ("0", "1", "note", "32"), ("0", "2", "id", None)]
    assert execute("SELECT id,note,amount,HEX(payload) FROM pier_tool ORDER BY id")["rows"] == [
        ["1", None, "7", ""], ["2", "", "7", ""], ["3", "third", "7", "03"]]
    assert execute("SELECT pier_function(amount) FROM pier_view WHERE id=1")["rows"] == [["8"]]
    assert execute("CALL pier_procedure()")["rows"] == [["3"]]
    assert execute("SELECT STATUS FROM information_schema.EVENTS WHERE EVENT_SCHEMA=DATABASE() "
                   "AND EVENT_NAME='pier_event'")["rows"] == [["DISABLED"]]
    print("Column order, replacement index, NULL, empty text/bytes, DEFAULT, trigger and routines OK")
    def single(sql):
        page = execute(sql)
        assert not page["truncated"] and page["sets"] == 1
        assert page["count"] == len(page["rows"]) == 1
        assert len(page["rows"][0]) == len(page["columns"])
        return {k: page[k] for k in ("columns", "rows", "count", "truncated")}

    proof = {}
    for kind in ("VIEW", "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"):
        proof[kind] = single(f"SHOW CREATE {kind} `sqlpier_ci`.`pier_{kind.lower()}`")
    proof["estimate"] = single(
        "SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'sqlpier_ci'"
        " AND TABLE_NAME = 'pier_tool' AND TABLE_TYPE = 'BASE TABLE'")
    proof["exact"] = single("SELECT COUNT(*) FROM `sqlpier_ci`.`pier_tool`")
    proof["catalog"] = lab.schema_document(pid)
    for sql in REPORTS:
        task = lab.rpc("start", id=pid, database="sqlpier_ci", sql=sql,
                       transient=True, confirmed=False)
        try:
            cursor = total = 0
            assert not task["lease"]
            while True:
                page = lab.page(task["job"], page=cursor, take=3)
                assert not page["error"] and not page["truncated"] and page["sets"] == 1
                assert page["columns"] and all(len(row) == len(page["columns"]) for row in page["rows"])
                total += len(page["rows"])
                assert cursor < page["nextPage"] <= page["pages"]
                cursor = page["nextPage"]
                if cursor == page["pages"]:
                    assert page["count"] == total > 0
                    break
        finally:
            lab.rpc("release", job=task["job"])
    print("Eight transient desktop management reports OK")
    lab.rpc("close", id=pid, session="main", lease=lab.LEASES.pop((pid, "main")))
    return proof


def verify(app, proof, home):
    for language in ("zh-Hans", "en"):
        env = dict(lab.ENV, SQLPIER_HOME=home, SQLPIER_PREVIEW_BACKGROUND="1",
                   SQLPIER_LANGUAGE=language, SQLPIER_RENDER=home,
                   SQLPIER_WINDOW_FIXTURE="engine-metadata")
        run = subprocess.run([app / "Contents/MacOS/SQLPier"], env=env,
                             input=json.dumps(proof), stdout=subprocess.PIPE, text=True,
                             timeout=30, check=True)
        assert f"Desktop metadata OK {language}" in run.stdout
        print("Desktop metadata OK", language, "5 definitions, drafts, counts and dictionary")


@contextmanager
def private_rpc(child, home):
    # Never ask the CLI to auto-launch or replace a failed fixture server.
    endpoint = Path(home, "pier.sock")

    def call(op, **params):
        if child.poll() is not None or not endpoint.is_socket():
            raise RuntimeError("Fixture service unavailable")
        with socket.socket(socket.AF_UNIX) as stream:
            stream.settimeout(30)
            stream.connect(str(endpoint))
            stream.sendall(json.dumps(dict(op=op, **params)).encode() + b"\n")
            with stream.makefile("rb") as reader:
                reply = json.loads(reader.readline())
        if not reply["ok"]:
            raise AssertionError(f"Isolated {op} failed")
        return reply["data"]

    for _ in range(250):
        if child.poll() is not None or endpoint.is_socket():
            break
        time.sleep(.02)
    assert call("ping")["pid"] == child.pid
    original = lab.rpc
    lab.rpc = call
    try:
        yield
    finally:
        lab.rpc = original


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--engines", required=True, action="store_true")
    args = parser.parse_args()
    app = args.app.resolve()
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if not __debug__ or info["CFBundleIdentifier"] != "app.sqlpier.desktop.uitests":
        raise ValueError("Use a dedicated UI test application with assertions enabled")
    lab.BIN = str(app / "Contents/Helpers/sqlpier")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-tools-") as home:
        lab.ENV["SQLPIER_HOME"] = home
        child = subprocess.Popen([lab.BIN, "serve"], env=lab.ENV, stdin=subprocess.DEVNULL)
        proofs = []
        try:
            with private_rpc(child, home):
                for name, image in SERVERS:
                    with lab.isolated_server(name, image, object_fixtures=True) as pid:
                        proofs.append(exercise(pid))
                assert lab.rpc("stop") and child.wait(timeout=8) == 0
        finally:
            stop_fixture(child)
        for proof in proofs:
            verify(app, proof, home)


if __name__ == "__main__":
    main()
