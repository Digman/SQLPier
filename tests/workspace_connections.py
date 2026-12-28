"""Saved workspaces keep their original target, access and lifetime across edits."""
from contextlib import contextmanager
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
        catalog(home, peer, rpc, saved)
        for name in ("connections.json", "connection-state.json"):
            assert b"workspace:" not in (home / name).read_bytes()
        print("Saved workspaces: transactions, unexecuted tabs, 3 versions, grants, catalog and EOF OK")


if __name__ == "__main__":
    check(Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve())
