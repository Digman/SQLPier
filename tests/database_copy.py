"""Opt-in, private MySQL/MariaDB copy checks. No saved profiles or ports supplied."""
import argparse
import json
from pathlib import Path
import plistlib
import secrets
import subprocess
import tempfile
import time
import uuid

import integration as lab
from engine_tools import private_rpc
from transport import stop_fixture
from workspace_connections import bind


def sql(pid, text):
    return lab.execute(pid, text, confirmed=True)["rows"]


def reject(op, **params):
    try:
        lab.rpc(op, **params)
    except AssertionError as error:
        assert str(error) == f"Isolated {op} failed"
        return
    raise AssertionError(f"{op} should have been rejected")


def wait(job):
    end = time.monotonic() + 60
    while time.monotonic() < end:
        status = lab.rpc("copyStatus", job=job)
        if status["phase"] not in ("planning", "running"):
            return status
        time.sleep(.025)
    raise TimeoutError(job)


def wait_for_rows(job, index):
    end = time.monotonic() + 10
    while time.monotonic() < end:
        page = lab.rpc("copyStatus", job=job)
        assert page["phase"] == "running", page
        if page["stage"] == "rows" and page["current"] == index:
            return page
        time.sleep(.01)
    raise TimeoutError(job)


def plan(spec, expected="ready"):
    job = lab.rpc("copyPlan", spec=spec)["job"]
    page = wait(job)
    assert page["phase"] == expected, page
    if expected != "ready":
        lab.rpc("copyRelease", job=job)
    return job, page


def start(job, *, rebuild=False, expected="finished"):
    fields = dict(job=job, requestID=str(uuid.uuid4()), confirmed=True, rebuild=rebuild)
    reject("copyStart", **dict(fields, confirmed=False))
    if rebuild:
        reject("copyStart", **dict(fields, rebuild=False))
    assert lab.rpc("copyStart", **fields)["job"] == job
    reject("copyStart", **fields)
    reject("copyStart", **dict(fields, requestID=str(uuid.uuid4())))
    reject("copyReceipt", job=job, requestID=str(uuid.uuid4()))
    page = wait(job)
    assert page["phase"] == expected, page
    assert page == lab.rpc("copyReceipt", job=job, requestID=fields["requestID"])
    lab.rpc("copyRelease", job=job)
    reject("copyStatus", job=job)
    return page


def mapping(source="sqlpier_ci", target="sqlpier_ci", **kw):
    return {"from": source, "to": target, **kw}


def batches(a, b, base, second_target):
    sql(a, """CREATE TABLE batch_rows (
        id INT AUTO_INCREMENT PRIMARY KEY, v VARCHAR(50), mask BIT(12), changed TIMESTAMP
        DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
    ) ENGINE=InnoDB""")
    digits = "(SELECT 0 d UNION ALL " + " UNION ALL ".join(f"SELECT {n}" for n in range(1, 10)) + ")"
    sql(a, f"""INSERT INTO batch_rows SELECT n, CONCAT('v', n), n, '2023-01-01 00:00:00'
        FROM (SELECT (x.d*100 + y.d*10 + z.d + 1) AS n FROM {digits} x, {digits} y, {digits} z) AS nums
        WHERE n <= 723""")
    task = dict(base, mappings=[mapping(tables=["batch_rows"])])
    done = start(plan(task)[0])
    assert done["items"][0]["report"]["inserted"] == 723
    sql(b, """ALTER TABLE batch_rows ADD COLUMN extra INT DEFAULT 9,
        ADD COLUMN touched TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP""")
    sql(b, """UPDATE batch_rows SET v='custom', changed='2023-01-01 00:00:00',
        touched='2022-01-01 00:00:00', extra=42 WHERE id=3""")
    merge = dict(task, conflict="update")
    report = start(plan(merge)[0])["items"][0]["report"]
    assert report["unchanged"] == 722 and report["updated"] == 1, report
    assert sql(b, "SELECT v,mask+0,extra,YEAR(touched) FROM batch_rows WHERE id=3") == [
        ["v3", "3", "42", "2022"]]
    check = "SELECT COUNT(*), SUM(mask+0), MIN(changed), MAX(changed) FROM batch_rows"
    assert sql(a, check) == sql(b, check)
    print("Multiple batches, BIT, ON UPDATE timestamp and target-only fields OK", flush=True)

    # A private test transaction holds one target row so the copy can be
    # stopped while the first batch is in flight. No server timer is changed.
    sql(a, "UPDATE batch_rows SET v='source' WHERE id=1")
    job, _ = plan(merge)
    alias, _ = plan(dict(merge, target=second_target))
    sql(b, "START TRANSACTION")
    try:
        sql(b, "SELECT id FROM batch_rows WHERE id=1 FOR UPDATE")
        lab.rpc("copyStart", job=job, requestID=str(uuid.uuid4()), confirmed=True, rebuild=False)
        wait_for_rows(job, 0)
        reject("copyRelease", job=job)
        reject("copyPlan", spec=merge)
        reject("copyStart", job=alias, requestID=str(uuid.uuid4()), confirmed=True, rebuild=False)
        lab.rpc("copyRelease", job=alias)
        lab.rpc("copyCancel", job=job)
    finally:
        sql(b, "ROLLBACK")
    stopped = wait(job)
    assert stopped["phase"] == "cancelled", stopped
    assert not stopped["items"][0]["report"]["updated"]
    lab.rpc("copyRelease", job=job)
    assert sql(b, "SELECT v FROM batch_rows WHERE id=1") == [["v1"]]
    print("In-flight stop, concurrent admission refusal and current batch rollback OK", flush=True)


def automatic_key(a, b, base):
    sql(a, """CREATE TABLE timed (
        stamp TIMESTAMP PRIMARY KEY DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP, v INT
    ) ENGINE=InnoDB""")
    sql(a, "INSERT INTO timed VALUES ('2020-01-01 00:00:00',42)")
    task = dict(base, conflict="update", mappings=[mapping(tables=["timed"])])
    start(plan(task)[0])
    sql(b, "UPDATE timed SET stamp=stamp, v=1")
    result = start(plan(task)[0])
    assert result["items"][0]["report"]["updated"] == 1
    assert sql(b, "SELECT YEAR(stamp),v FROM timed") == [["2020", "42"]]
    print("Automatic timestamp primary key preserved OK", flush=True)


def constraint_drift(a, b, base):
    # Block the third table on a matching key. A separate session can now
    # alter either participant of the first table's deferred foreign key.
    sql(a, "INSERT INTO sqlpiercopy.users(group_id,id) VALUES(1,2)")
    spec = dict(base, mappings=[
        mapping(target="sqlpiercopy", tables=["detail", "users"]),
        mapping(source="sqlpiercopy", tables=["users"]),
    ])
    for changed in ("detail", "users"):
        job, preview = plan(spec)
        assert [(r["to"], r["table"]) for r in preview["items"]] == [
            ("sqlpiercopy", "detail"), ("sqlpiercopy", "users"), ("sqlpier_ci", "users")]
        assert preview["items"][0]["constraints"] == 1
        sql(b, "START TRANSACTION")
        try:
            sql(b, "SELECT id FROM users WHERE group_id=1 AND id=2 FOR UPDATE")
            lab.rpc("copyStart", job=job, requestID=str(uuid.uuid4()), confirmed=True, rebuild=False)
            page = wait_for_rows(job, 2)
            assert page["items"][0]["report"]["created"] and page["items"][1]["report"]["done"]
            lab.execute(b, f"ALTER TABLE sqlpiercopy.{changed} ADD COLUMN drift INT",
                        sid="drift", confirmed=True)
            lab.rpc("close", id=b, session="drift", lease=lab.LEASES.pop((b, "drift")))
        finally:
            sql(b, "ROLLBACK")
        page = wait(job)
        assert page["phase"] == "failed" and page["error"] == "copy.changed", page
        assert page["current"] == 0 and page["stage"] == "constraints"
        report = page["items"][0]["report"]
        assert report["created"] and report["inserted"] == 2 and report["failed"], report
        assert not report["verified"] and report["constraints"] == 0
        assert "FOREIGN KEY" not in sql(b, "SHOW CREATE TABLE sqlpiercopy.detail")[0][1]
        assert sql(b, "SELECT COUNT(*) FROM sqlpiercopy.detail") == [["2"]]
        lab.rpc("copyRelease", job=job)
        if changed == "detail":
            sql(b, "DROP TABLE sqlpiercopy.detail")
    print("Deferred FK rejected child and parent drift, preserved prior row receipts OK", flush=True)


def exercise(home, a, b):
    table = """CREATE TABLE users (
      group_id INT NOT NULL, id BIGINT UNSIGNED NOT NULL, email VARCHAR(64) UNIQUE,
      note VARCHAR(80) NULL, price DECIMAL(28,8), payload LONGBLOB, updated DATETIME(6),
      twice DECIMAL(30,8) AS (price*2) STORED, PRIMARY KEY(group_id,id)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci"""
    sql(a, table)
    sql(a, """INSERT INTO users(group_id,id,email,note,price,payload,updated) VALUES
        (1,2,'a',NULL,12345678901234567890.12345678,X'00FF','2025-02-01 10:30:11.123456'),
        (2,2,'b','',NULL,X'',NULL),(3,18446744073709551615,'c','测试😃',0,NULL,NULL)""")
    sql(a, "CREATE TABLE detail (g INT, i BIGINT UNSIGNED, CONSTRAINT fk_detail FOREIGN KEY (g,i) REFERENCES users(group_id,id)) ENGINE=InnoDB")
    sql(a, "INSERT INTO detail VALUES (1,2),(2,2)")
    sql(a, "CREATE TABLE `odd``name` (txt VARCHAR(30) COMMENT 'keep, (x);') ENGINE=InnoDB")
    sql(a, "INSERT INTO `odd``name` VALUES ('a'),('a'),(NULL)")
    sql(a, "CREATE VIEW sample_view AS SELECT id FROM users")
    profiles = {p["id"]: p for p in lab.rpc("list")}
    with bind(home, profiles[a]) as src, bind(home, profiles[b]) as dst:
        source = dict(id=src, revision=profiles[a]["revision"])
        target = dict(id=dst, revision=profiles[b]["revision"])
        base = dict(source=source, target=target, mode="full", existing="keep",
                    conflict="skip", create=True, mappings=[mapping()])
        reject("copyPlan", spec=dict(base, source=dict(source, revision=1000)))
        reject("copyPlan", spec=dict(base, target=dict(target, id=b)))
        reject("copyPlan", spec=dict(base, mappings=[]))
        reject("copyPlan", spec=dict(base, mappings=[mapping(target="mysql")]))
        assert plan(dict(base, target=source), "failed")[1]["error"] == "copy.overlap"
        assert plan(dict(base, mappings=[mapping(tables=["detail"])]), "failed")[1]["error"] == "copy.dependencies"
        job, preview = plan(base)
        assert preview["total"] == 3 and not sql(b, "SHOW TABLES")
        assert all(t["table"] != "sample_view" for t in preview["items"])
        done = start(job)
        assert all(t["report"]["verified"] for t in done["items"])
        query = "SELECT group_id,id,email,note,price,HEX(payload),updated,twice FROM users ORDER BY group_id"
        assert sql(a, query) == sql(b, query)
        assert sql(b, "SELECT count(*) FROM `odd``name`") == [["3"]]
        assert "FOREIGN KEY" in sql(b, "SHOW CREATE TABLE detail")[0][1]
        print("Cross-host full copy, generated columns, composite key, NULL/empty, decimal, binary and FK OK", flush=True)

        local = dict(base, target=source, mode="schema", mappings=[mapping(target="sqlpiercopy", tables=["users"])])
        page = start(plan(local)[0])
        assert page["items"][0]["report"]["databaseCreated"]
        assert sql(a, "SELECT count(*) FROM sqlpiercopy.users") == [["0"]]
        sql(a, "INSERT INTO sqlpiercopy.users(group_id,id,email,note) VALUES (7,8,'d','second')")
        both = dict(base, existing="skip", mappings=[
            {**mapping(), "except": ["detail"]}, mapping("sqlpiercopy", "sqlpiercopy")])
        results = start(plan(both)[0])
        assert [x["action"] for x in results["items"]].count("skip") == 2
        assert sql(b, "SELECT note FROM sqlpiercopy.users") == [["second"]]
        print("Same-server schema-only, create database, two mappings and skip-table OK", flush=True)

        data = dict(base, mode="data", create=False, mappings=[mapping(tables=["users"])])
        sql(b, "UPDATE users SET note='target' WHERE group_id=1")
        sql(b, "INSERT INTO users(group_id,id,email,note) VALUES(9,9,'local','target only')")
        sql(a, "INSERT INTO users(group_id,id,email,note) VALUES(4,2,'new','new row')")
        report = start(plan(data)[0])["items"][0]["report"]
        assert (report["skipped"], report["inserted"]) == (3, 1), report
        assert sql(b, "SELECT note FROM users WHERE group_id=1") == [["target"]]
        rolled = start(plan(dict(data, conflict="stop"))[0], expected="failed")
        assert rolled["error"] == "copy.duplicate" and rolled["items"][0]["report"]["inserted"] == 0
        merge = dict(data, mappings=[mapping(tables=["users"], conflicts={"users": "update"})])
        report = start(plan(merge)[0])["items"][0]["report"]
        assert (report["updated"], report["unchanged"]) == (1, 3), report
        assert sql(b, "SELECT note FROM users WHERE group_id=1") == [[None]]
        assert sql(b, "SELECT note FROM users WHERE group_id=9") == [["target only"]]
        sql(a, "INSERT INTO users(group_id,id,email,note) VALUES(6,2,'local','wrong primary')")
        sql(b, "UPDATE users SET note='must survive' WHERE group_id=1")
        duplicate = start(plan(merge)[0], expected="failed")
        assert duplicate["error"] == "copy.server:1062", duplicate
        assert duplicate["items"][0]["report"]["updated"] == 0
        assert sql(b, "SELECT note FROM users WHERE group_id=1") == [["must survive"]]
        assert sql(b, "SELECT note FROM users WHERE group_id=9") == [["target only"]]
        print("Primary-key skip, update, stop, target-only preservation and secondary unique collision OK", flush=True)

        rebuild = dict(base, existing="rebuild", mappings=[mapping(tables=["odd`name"])])
        job, view = plan(rebuild)
        assert view["destructive"]
        assert "DROP TABLE `sqlpier_ci`.`odd``name`" in lab.rpc("copyStatus", job=job, detail=0)["sql"]
        lab.rpc("copyCancel", job=job)
        reject("copyStart", job=job, requestID=str(uuid.uuid4()), confirmed=True, rebuild=True)
        lab.rpc("copyRelease", job=job)
        job, _ = plan(rebuild)
        sql(b, "ALTER TABLE `odd``name` ADD COLUMN extra INT DEFAULT NULL")
        assert start(job, rebuild=True, expected="failed")["error"] == "copy.changed"
        assert len(sql(b, "SHOW COLUMNS FROM `odd``name`")) == 2
        result = start(plan(rebuild)[0], rebuild=True)
        assert result["items"][0]["report"]["dropped"]
        assert len(sql(b, "SHOW COLUMNS FROM `odd``name`")) == 1
        assert sql(b, "SELECT count(*) FROM `odd``name`") == [["3"]]
        print("Destructive consent, cancellation, stale schema, rebuild, single admission and receipts OK", flush=True)

        missing = dict(base, existing="rebuild", mappings=[mapping(tables=["users"])])
        refused = plan(missing, "failed")[1]
        assert refused["error"] == "copy.dependencies", refused
        assert refused["inspecting"] == ["sqlpier_ci", "sqlpier_ci", "users"]
        graph = dict(base, existing="rebuild", mappings=[mapping(tables=["users", "detail"])])
        job, preview = plan(graph)
        assert [item["table"] for item in preview["items"]] == ["detail", "users"]
        assert all(row["report"]["verified"] for row in start(job, rebuild=True)["items"])
        assert sql(a, query) == sql(b, query)
        assert "FOREIGN KEY" in sql(b, "SHOW CREATE TABLE detail")[0][1]
        no_key = dict(base, mappings=[mapping(tables=["odd`name"])])
        assert plan(no_key, "failed")[1]["error"] == "copy.keys"
        sql(b, """CREATE TABLE child_local (
            email VARCHAR(64), CONSTRAINT fk_local FOREIGN KEY (email) REFERENCES users(email)
            ON UPDATE CASCADE) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci""")
        sql(b, "INSERT INTO child_local VALUES('a')")
        sql(a, "UPDATE users SET email='would cascade' WHERE group_id=1")
        assert plan(merge, "failed")[1]["error"] == "copy.cascade"
        assert sql(b, "SELECT email FROM child_local") == [["a"]]
        print("Foreign key rebuild order, out-of-plan references and missing primary key OK", flush=True)
        automatic_key(a, b, base)
        with bind(home, profiles[b]) as other:
            assert other != dst
            batches(a, b, base, dict(id=other, revision=profiles[b]["revision"]))
        constraint_drift(a, b, base)

    for pid in (a, b):
        lab.rpc("close", id=pid, session="main", lease=lab.LEASES.pop((pid, "main")))


def desktop(app, home, child, a, b, image):
    language = "en" if image.startswith("mariadb:") else "zh-Hans"
    env = dict(lab.ENV, SQLPIER_RENDER=home, SQLPIER_PREVIEW_BACKGROUND="1",
               SQLPIER_LANGUAGE=language, SQLPIER_WINDOW_FIXTURE="database-copy-engine",
               SQLPIER_COPY_SOURCE=a, SQLPIER_COPY_TARGET=b, SQLPIER_COPY_PID=str(child.pid))
    assert lab.rpc("ping")["pid"] == child.pid
    run = subprocess.run([app / "Contents/MacOS/SQLPier"], env=env, text=True, timeout=40,
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True)
    assert f"Desktop database copy verified {language}" in run.stdout
    assert lab.rpc("ping")["pid"] == child.pid
    assert sql(b, "SELECT v FROM batch_rows WHERE id=1") == [["source"]]
    lab.rpc("close", id=b, session="main", lease=lab.LEASES.pop((b, "main")))
    print("Desktop to isolated service, direct destination readback OK", language, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engines", action="store_true", required=True)
    parser.add_argument("--image", choices=("mysql:8.4", "mariadb:10.11"))
    parser.add_argument("--app", type=Path)
    args = parser.parse_args()
    if not __debug__:
        raise ValueError("Enable assertions")
    if args.app:
        info = plistlib.loads((args.app / "Contents/Info.plist").read_bytes())
        if info["CFBundleIdentifier"] != "app.sqlpier.desktop.uitests":
            raise ValueError("Only a private UI test bundle can run the desktop checks")
        lab.BIN = str(args.app / "Contents/Helpers/sqlpier")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-copy-") as home:
        lab.ENV["SQLPIER_HOME"] = home
        child = subprocess.Popen([lab.BIN, "serve"], env=lab.ENV, stdin=subprocess.DEVNULL)
        try:
            with private_rpc(child, home):
                assert lab.rpc("ping")["databaseCopy"] == 1
                for image in ([args.image] if args.image else ["mysql:8.4", "mariadb:10.11"]):
                    prefix = "sqlpier-copy-" + secrets.token_hex(5)
                    with lab.isolated_server(prefix + "-a", image, copy_fixtures=True) as a, \
                            lab.isolated_server(prefix + "-b", image, copy_fixtures=True) as b:
                        exercise(Path(home), a, b)
                        if args.app:
                            desktop(args.app, home, child, a, b, image)
                    print(image, "both disposable containers removed", flush=True)
                assert lab.rpc("ping")["pid"] == child.pid
                stop = json.loads(lab.run(lab.BIN, "desktop-rpc", data='{"op":"stop"}'))
                assert stop.get("ok") and stop.get("data") and child.wait(timeout=8) == 0, stop
        finally:
            stop_fixture(child)


if __name__ == "__main__":
    main()
