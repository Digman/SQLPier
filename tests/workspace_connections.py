"""Saved workspaces keep their original target, access and lifetime across edits."""
from contextlib import closing, contextmanager
import base64
import json
import os
from pathlib import Path
import socket
import sqlite3
import time
from typing import TYPE_CHECKING
import uuid

from desktop_channel import channel, wire
from mcp_access import access_target, set_scope

if TYPE_CHECKING:
    from .catalog import fixture
else:
    from catalog import fixture


@contextmanager
def bind(home, profile, reject=False):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(home / "pier.sock"))
        client.sendall(wire(dict(op="workspaceOpen", id=profile["id"], revision=profile["revision"],
                                 viewRevision=profile["viewRevision"])))
        with client.makefile("rb") as stream:
            reply = json.loads(stream.readline())
            assert reply["ok"] != reject, reply.get("error")
            if reject:
                assert not stream.readline()
                yield ""
                return
            saved = reply["data"]["profile"]
            assert saved["id"] == profile["id"] and "password" not in saved
            handle = reply["data"]["workspace"]
            assert handle.startswith("workspace:") and uuid.UUID(handle[10:]).version == 4
            yield handle
            # Wait for owner cleanup, without retrying a request against the database.
            client.shutdown(socket.SHUT_WR)
            assert not stream.readline()


def databases(home, rpc):
    for name in ("first", "second", "third"):
        db = sqlite3.connect(home / name)
        try:
            db.execute("CREATE TABLE marker(name TEXT)")
            db.execute("INSERT INTO marker VALUES (?)", (name,))
            db.commit()
        finally:
            db.close()
    first = rpc("save", profile=dict(name="A", sqlite=str(home / "first"), environment="Local"))
    pid = first["id"]
    set_scope(rpc, pid, "read")
    with channel(home / "pier.sock") as (call, _, _, _):
        call("workspaceOpen", id=pid, revision=0, viewRevision=0, reject=True)
    with bind(home, first) as old, bind(home, first) as idle:
        assert old != idle
        leases = {}

        def run(handle, revision, session, sql):
            key = handle, session
            job = rpc("start", id=handle, revision=revision, session=session, sql=sql,
                      lease=leases.get(key, ""), confirmed=True, requestID=str(uuid.uuid4()))
            assert leases.setdefault(key, job["lease"]) == job["lease"]
            end = time.monotonic() + 4
            while True:
                page = rpc("page", job=job["job"], observed=0, waitMs=200)
                if page["done"]:
                    assert not page["error"], page["error"]
                    return page["rows"]
                assert time.monotonic() < end

        select = "SELECT name FROM marker"
        run(old, 0, "transaction", "BEGIN")
        run(old, 0, "transaction", "UPDATE marker SET name='uncommitted'")
        lease = leases[old, "transaction"]
        tabs = [dict(id=old, session="transaction", lease=lease)]
        change = dict(id=pid, revision=0, viewRevision=0, expectedMCP=True,
                      profile=dict(sqlite=str(home / "second"), readonly=True))
        rpc("update", **change, accessRevision=0, reject=True)
        second = rpc("update", **change, accessRevision=1)
        assert not second["mcp"] and second["revision"] == 1 and second["readonly"]
        rpc("update", **change, accessRevision=1, reject=True)
        rpc("remove", id=pid, revision=1, reject=True)
        rpc("start", id=pid, session="stale", revision=0, sql=select, reject=True)
        rpc("query", id=old, revision=1, sql=select, reject=True)
        rpc("permissions", scope="read", targets=[dict(access_target(first), id=old)], reject=True)
        with bind(home, first, reject=True):
            pass
        with bind(home, second) as new:
            assert run(new, 1, "transaction", select) == [["second"]]
            rpc("start", id=new, revision=1, session="write", confirmed=True,
                sql="DELETE FROM marker", reject=True)
            rpc("checkReconnect", id=old, target=new, tabs=tabs, reject=True)
            assert run(old, 0, "transaction", select) == [["uncommitted"]]
            assert run(idle, 0, "first-query", select) == [["first"]]
            assert rpc("query", id=old, revision=0, sql=select)["rows"] == [["first"]]
            run(old, 0, "transaction", "ROLLBACK")
            assert rpc("checkReconnect", id=old, target=new, tabs=tabs)
            rpc("checkReconnect", id=old, target=new, tabs=[dict(tabs[0], lease="wrong")], reject=True)
            # A running statement must stay observable under its original receipt.
            read = dict(id=new, revision=1, session="long", lease="", requestID=str(uuid.uuid4()))
            active = rpc("start", **read, sql=(
                "WITH RECURSIVE ns AS (SELECT 1 AS n UNION ALL SELECT n+1 FROM ns WHERE n<75000000) "
                "SELECT SUM(n) FROM ns"))
            assert not rpc("page", job=active["job"], observed=0, waitMs=70)["done"]
            third = rpc("update", id=pid, revision=1, viewRevision=0, expectedMCP=False,
                        accessRevision=2, profile=dict(sqlite=str(home / "third")))
            assert rpc("receipt", **read) == active
            assert not rpc("page", job=active["job"], observed=0, waitMs=40)["done"]
            rpc("cancel", job=active["job"])
            end = time.monotonic() + 4
            while True:
                page = rpc("page", job=active["job"], observed=0, waitMs=200)
                if page["done"]:
                    assert page["error"]
                    break
                assert time.monotonic() < end
            rpc("checkReconnect", id=old, target=new, tabs=tabs, reject=True)
            assert run(old, 0, "transaction", select) == [["first"]]
            assert run(new, 1, "late", select) == [["second"]]
            with bind(home, third) as latest:
                assert run(latest, 2, "fresh", select) == [["third"]]
                assert rpc("checkReconnect", id=old, target=latest, tabs=tabs)
            audit = rpc("audit")
            assert "workspace:" not in json.dumps(audit)
            assert any(row["connection"] == pid and row["action"] == "confirmed_sql" for row in audit)
            assert "workspace:" not in json.dumps(rpc("connectionLibrary"))
        rpc("query", id=new, revision=1, sql=select, reject=True)
        assert run(old, 0, "late", select) == [["first"]]
    rpc("start", id=old, lease=lease, revision=0, session="transaction", sql=select, reject=True)
    rpc("remove", id=pid, revision=2)


def field_page(rpc, job):
    until = time.monotonic() + 5
    while True:
        page = rpc("page", job=job, typed=True, waitMs=200, observed=0)
        if page["done"]:
            assert not page["error"], page["error"]
            return page
        assert time.monotonic() < until


def text_fields(home, rpc):
    original = "订单A" * 21_000
    value = "香港🌊\0Z"
    binary = b"\xff\0x"
    for encoding in ("UTF-8", "UTF-16le", "UTF-16be"):
        path = home / (encoding + ".sqlite")
        with closing(sqlite3.connect(path)) as db:
            db.execute(f"PRAGMA encoding='{encoding}'")
            db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, note TEXT, payload BLOB)")
            db.execute("INSERT INTO t VALUES (1, ?, NULL)", (original,))
            db.commit()
            saved = rpc("save", profile=dict(name=encoding, sqlite=str(path), environment="Local"))
            with bind(home, saved) as handle:
                scope = dict(id=handle, session="text", revision=0, database="main")
                large = ("(typeof(note) = 'blob' OR (typeof(note) = 'text' AND OCTET_LENGTH('x') = 1)) "
                         "AND OCTET_LENGTH(note) >= 131072")
                sql = (f"SELECT id,CASE WHEN {large} THEN NULL ELSE note END AS __pier_value_1,"
                       f"CASE WHEN {large} THEN 't' || OCTET_LENGTH(note) || ':' || HEX(SUBSTR(CAST(note AS BLOB),1,128)) "
                       "ELSE NULL END AS __pier_1 FROM main.t LIMIT 101")
                page_job = rpc("desktop.1.start", **scope, transient=True, tableCells=True, confirmed=False,
                               sql=sql, tableFields="SELECT id,note FROM main.t LIMIT 101")["job"]
                page = field_page(rpc, page_job)
                prefix = original.encode()[:128]
                cell = dict(job=page_job, set=0, page=0, row=0, column=1, offset=0, length=128)
                if encoding == "UTF-8":
                    assert page["rows"][0][2] == f"t{len(original.encode())}:" + prefix.hex().upper()
                    data = rpc("desktop.1.tableField", **cell, bytes=len(original.encode()), binary=False,
                               prefix=base64.b64encode(prefix).decode(), sql="SELECT note FROM main.t WHERE id=1 LIMIT 2")
                else:
                    assert page["rows"][0][2] is None and page["deferredCells"][0]["kind"] == "text"
                    data = rpc("cell", **cell)
                assert base64.b64decode(data["data"]) == prefix
                rpc("release", job=page_job)
                statement = ("UPDATE main.t SET note = ?, payload = ? WHERE id = 1 AND typeof(note) = 'text' "
                             "AND CAST(note AS BLOB) = CAST(? AS BLOB)")
                lease = ""
                for old, expected in [(original + "!", 0), (original, 1)]:
                    pre = rpc("desktop.1.start", **scope, lease=lease, sql="SELECT 1", confirmed=False,
                              requestID=str(uuid.uuid4()))
                    field_page(rpc, pre["job"])
                    lease = pre["lease"]
                    ticket = str(uuid.uuid4())
                    params = [value.encode(), binary, old.encode()]
                    frame = dict(id=handle, session="text", job=pre["job"], lease=lease, requestID=ticket, offset=0,
                                 data=base64.b64encode(b"".join(params)).decode(), sizes=list(map(len, params)))
                    rpc("desktop.1.fieldUpload", **frame, textParameters=[True], reject=True)
                    rpc("desktop.1.fieldUpload", **frame, textParameters=[True, False, True])
                    accepted = rpc("desktop.1.fieldWrite", **scope, lease=lease, requestID=ticket,
                                   confirmed=True, uploadJob=pre["job"], sql=statement)
                    assert field_page(rpc, accepted["job"])["affected"] == expected
                    assert db.execute("SELECT note,payload FROM t").fetchone() == (
                        (value, binary) if expected else (original, None))
                    for job in (pre["job"], accepted["job"]):
                        rpc("release", job=job)
                rpc("close", id=handle, session="text", lease=lease)
    print("SQLite UTF-8/16LE/16BE: table reads, text and BLOB bindings, conflicts and readback OK")


def table_fields(home, rpc):
    path = home / "large.sqlite"
    original = b"abc\0" * 300_000
    replacement = b"\xff\0\x01" * 1_500_000
    db = sqlite3.connect(path)
    try:
        db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, payload BLOB, note TEXT)")
        db.execute("INSERT INTO t VALUES(1,?, 'original')", (original,))
        db.commit()
        saved = rpc("save", profile=dict(name="Field fixture", sqlite=str(path), environment="Local"))
        with bind(home, saved) as handle:
            scope = dict(id=handle, session="grid", revision=0, database="main", confirmed=False)

            size = "OCTET_LENGTH(`payload`)"
            large = f"typeof(`payload`) IN ('blob','text') AND {size} >= 131072"
            sql = (f"SELECT `id`,CASE WHEN {large} THEN NULL ELSE `payload` END AS `payload`,"
                   f"CASE WHEN {large} THEN 'b' || {size} || ':' || HEX(SUBSTR(CAST(`payload` AS BLOB),1,128)) "
                   "ELSE NULL END AS `__pier_1` FROM `main`.`t` ORDER BY `id` ASC LIMIT 101 OFFSET 0")
            job = rpc("desktop.1.start", **scope, transient=True, tableCells=True, sql=sql,
                      tableFields="SELECT * FROM `main`.`t` LIMIT 101")["job"]
            page = field_page(rpc, job)
            assert len(json.dumps(page)) < 1200 and page["rows"][0][1] is None
            assert page["rows"][0][2] == f"b{len(original)}:" + original[:128].hex().upper()
            lookup = "SELECT `payload` FROM `main`.`t` WHERE `id` = 1 COLLATE BINARY AND typeof(`id`) = 'integer' LIMIT 2"
            args = dict(job=job, set=0, page=0, column=1, row=0, offset=len(original)-3, length=3,
                        bytes=len(original), prefix=base64.b64encode(original[:128]).decode(), binary=True, sql=lookup)
            for invalid in (dict(sql="DELETE FROM t"), dict(column=0), dict(bytes=len(original)+1),
                            dict(prefix=base64.b64encode(bytes(128)).decode()), dict(sql=lookup.replace(" = 1 ", " = 2 "))):
                rpc("desktop.1.tableField", reject=True, **{**args, **invalid})
            db.execute("UPDATE t SET payload=?", (original[:-1]+b"Z",))
            db.commit()
            assert base64.b64decode(rpc("desktop.1.tableField", **args)["data"]) == b"bcZ"
            db.execute("UPDATE t SET payload=?", (original,))
            db.commit()
            assert base64.b64decode(rpc("desktop.1.tableField", **args)["data"]) == b"bcZ"
            rpc("release", job=job)
            rpc("desktop.1.tableField", reject=True, **args)
            session = rpc("desktop.1.start", **scope, sql="SELECT 1", requestID=str(uuid.uuid4()))
            field_page(rpc, session["job"])
            lease = session["lease"]
            rpc("release", job=session["job"])
            statement = ("UPDATE `main`.`t` SET `payload` = ?, `note` = 'done' WHERE `id` = 1 AND "
                         "(SELECT COUNT(*) FROM `main`.`t` WHERE `id` = 1) = 1 AND typeof(`payload`) = 'blob' "
                         "AND CAST(`payload` AS BLOB) = ?;")
            for old, expected in ((original[:-1]+b"Z", 0), (original, 1)):
                pre = rpc("desktop.1.start", **scope, lease=lease, sql="SELECT 1", requestID=str(uuid.uuid4()))["job"]
                field_page(rpc, pre)
                ticket = str(uuid.uuid4())
                upload = dict(id=handle, session="grid", job=pre, lease=lease, requestID=ticket)
                write = dict(**{**scope, "confirmed":True}, lease=lease, uploadJob=pre, requestID=ticket, sql=statement)
                data = replacement + old
                for offset in range(0, len(data), 262144):
                    chunk = data[offset:offset+262144]
                    frame = dict(upload, offset=offset, data=base64.b64encode(chunk).decode())
                    if offset == 0:
                        frame["sizes"] = [len(replacement), len(old)]
                        rpc("desktop.1.fieldUpload", reject=True, **dict(frame, lease="wrong"))
                    result = rpc("desktop.1.fieldUpload", **frame)
                    assert result["next"] == offset + len(chunk)
                    if offset == 0:
                        rpc("desktop.1.fieldUpload", reject=True, **frame)
                        rpc("desktop.1.fieldWrite", reject=True, **write)
                rpc("desktop.1.fieldWrite", reject=True, **dict(write, confirmed=False))
                rpc("desktop.1.fieldWrite", reject=True, **dict(write, requestID=str(uuid.uuid4())))
                accepted = rpc("desktop.1.fieldWrite", **write)
                status = field_page(rpc, accepted["job"])
                assert status["affected"] == expected
                assert rpc("receipt", id=handle, session="grid", lease=lease, requestID=ticket)["job"] == accepted["job"]
                rpc("desktop.1.fieldWrite", reject=True, **write)
                rpc("release", job=pre)
                rpc("release", job=accepted["job"])
                assert db.execute("SELECT payload,note FROM t").fetchone() == (
                    (replacement, "done") if expected else (original, "original"))
            rpc("close", id=handle, session="grid", lease=lease)
        print("SQLite fields: lazy read, drift, cache, partial upload, conflict, single use and exact readback OK")
    finally:
        db.close()


def catalog(home, peer, rpc, profile):
    peer.pause()
    scope = dict(id=profile["id"], revision=0, viewRevision=0)
    probe = rpc("test", **scope, reuse=True, profile={}, includeVersion=True, prepareCatalog=True)
    with bind(home, profile) as current:
        handle = rpc("catalogOpen", id=current, database="fixture", revision=0,
                     catalogTicket=probe["catalogTicket"])
        assert peer.entered.wait(4) and peer.logins == 1
        # Do not redirect the first login, pending directory or future reads to the new endpoint.
        rpc("update", **scope, profile=dict(port=1), reuse=True, reject=True)
        rpc("update", **scope, profile=dict(port=1), password="", expectedMCP=False, accessRevision=0)
        peer.resume()
        for opened in (handle, rpc("catalogOpen", id=current, revision=0, database="fixture", refresh=True)):
            end = time.monotonic() + 5
            while True:
                page = rpc("catalogPage", **opened, limit=20)
                if page["finished"]:
                    break
                assert time.monotonic() < end
                rpc("catalogWait", **opened, version=page["version"])
            assert page["verified"] and page["count"] == 18 and not page["cached"]
            assert rpc("catalogComplete", **opened, prefix="orders")
        assert rpc("query", id=current, revision=0, sql="SELECT 1")["rows"] == [["1"]]
        assert not (home / "catalog-v1.sqlite3").exists()
    rpc("catalogPage", **handle, limit=20, reject=True)
    rpc("query", id=current, revision=0, sql="SELECT 1", reject=True)


def check(binary):
    with fixture(binary, count=18) as (peer, rpc, saved, env, _):
        home = Path(env["SQLPIER_HOME"])
        assert rpc("ping")["workspaceBindings"]
        databases(home, rpc)
        table_fields(home, rpc)
        text_fields(home, rpc)
        catalog(home, peer, rpc, saved)
        for name in ("connections.json", "connection-state.json"):
            assert b"workspace:" not in (home / name).read_bytes()
        print("Saved workspaces: transactions, unexecuted tabs, 3 versions, grants, catalog and EOF OK")


if __name__ == "__main__":
    check(Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve())
