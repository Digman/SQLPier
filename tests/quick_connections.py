"""Quick Connect uses a dedicated owner socket; all database fixtures are local."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import socket
import sqlite3
import time
from typing import Any, TYPE_CHECKING
import uuid

from desktop_channel import channel, wire

# The script runs from tests/. Resolve our sibling explicitly during static
# analysis so a project-root search cannot select another catalog package.
if TYPE_CHECKING:
    from .catalog import fixture
else:
    from catalog import fixture


@contextmanager
def quick(home, reject=False, **fields):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(8)
        client.connect(str(home / "pier.sock"))
        client.sendall(wire(dict(op="quickOpen", **fields)))
        with client.makefile("rb") as stream:
            reply = json.loads(stream.readline())
            assert reply["ok"] != reject, reply.get("error")
            if reject:
                assert not stream.readline()
                yield {}
                return
            data = reply["data"]
            p = data["profile"]
            assert p["id"].startswith("quick:") and uuid.UUID(p["id"][6:]).version == 4
            assert p["revision"] == p["viewRevision"] == p["accessRevision"] == 0
            assert not p["remember"] and not p["mcp"] and "password" not in p
            yield data


def check(binary):
    with fixture(binary, count=18) as (peer, rpc, saved, env, _):
        home = Path(env["SQLPIER_HOME"])
        path = home / "pier.sock"
        assert rpc("ping")["quickConnect"]
        original = rpc("list")
        library = rpc("connectionLibrary")
        files = {p: p.read_bytes() for p in home.iterdir() if p.is_file()}
        database = home / "quick.sqlite"
        database.touch(exist_ok=False)
        profile = dict(name="session only", sqlite=str(database), remember=True, mcp=True,
                       id="demo", revision=42, readonly=False, environment="Local")
        with channel(path) as (call, _, _, _):
            call("quickOpen", reject=True, profile=profile)
        with quick(home, profile=dict(profile, sqlite=str(home / "absent")), reject=True):
            pass
        with quick(home, profile=profile, reuse=True, reject=True):
            pass
        with quick(home, profile=profile) as opened:
            identifier = opened["profile"]["id"]
            assert opened["profile"]["database"] == "main"
            assert rpc("list") == original and rpc("connectionLibrary") == library
            rpc("permissions", scope="read", targets=[dict(
                id=identifier, revision=0, viewRevision=0, accessRevision=0, expectedScope="off")], reject=True)
            rpc("update", id=identifier, revision=0, profile=profile, reject=True)
            rpc("remove", id=identifier, revision=0, reject=True)
            rpc("stop", reject=True)
            mcp = rpc("mcp", bridgeProtocol=2, bridge=str(uuid.uuid4()), request={"jsonrpc": "2.0", "method": "tools/call", "id": 1,
                      "params": {"name": "run_query", "arguments": {"connection": identifier, "sql": "SELECT 1"}}})
            assert mcp["result"]["isError"]
            scope: dict[str, Any] = dict(id=identifier, revision=0, session="quick-one", lease="")

            def run(sql):
                receipt = dict(scope, requestID=str(uuid.uuid4()))
                admission = rpc("start", **receipt, sql=sql, confirmed=True)
                assert rpc("receipt", **receipt) == admission
                if scope["lease"]:
                    assert scope["lease"] == admission["lease"]
                scope["lease"] = admission["lease"]
                deadline = time.monotonic() + 5
                while True:
                    page = rpc("page", job=admission["job"], waitMs=250, typed=True)
                    if page["done"]:
                        assert page["error"] is None, page["error"]
                        return admission["job"], page["rows"]
                    assert time.monotonic() < deadline

            run("CREATE TABLE q(id INTEGER PRIMARY KEY, name TEXT)")
            run("INSERT INTO q VALUES (1, 'first')")
            run("BEGIN")
            run("UPDATE q SET name = 'pending' WHERE id=1")
            last, data = run("SELECT name FROM q")
            assert data == [["pending"]]
            assert rpc("query", id=identifier, revision=0, sql="SELECT name FROM q")["rows"] == [["first"]]
            rpc("start", id=identifier, session="quick-two", revision=1, sql="SELECT 1", reject=True)
            rpc("start", id=identifier, session="quick-two", lease=scope["lease"], sql="SELECT 1", reject=True)
            with quick(home, profile=dict(name="read", sqlite=str(database), environment="Production")) as ro:
                other = ro["profile"]
                assert other["readonly"] and other["id"] != identifier
                rpc("start", id=other["id"], session="other", sql="DELETE FROM q", confirmed=True, reject=True)
            assert identifier not in json.dumps(rpc("audit"))
        # Losing the owner closes the transaction and invalidates the last result and lease.
        deadline = time.monotonic() + 5
        while True:
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(2)
                probe.connect(str(path))
                probe.sendall(wire(dict(op="page", job=last)))
                with probe.makefile("rb") as stream:
                    if not json.loads(stream.readline())["ok"]:
                        break
            assert time.monotonic() < deadline
            time.sleep(.02)
        rpc("start", **scope, sql="SELECT 1", reject=True)
        rpc("query", id=identifier, revision=0, sql="SELECT 1", reject=True)
        with sqlite3.connect(database, timeout=2) as conn:
            assert conn.execute("SELECT name FROM q").fetchall() == [("first",)]
        conn.close()
        with quick(home, profile=profile) as running:
            job = rpc("start", id=running["profile"]["id"], session="interrupted", confirmed=True,
                      sql="WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<100000000) "
                          "SELECT SUM(n) FROM x")["job"]
            assert not rpc("page", job=job, observed=0, waitMs=80)["done"]
        # A borrowed service outlives the GUI. Its running query must stop on owner EOF.
        deadline = time.monotonic() + 4
        while True:
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(2)
                probe.connect(str(path))
                probe.sendall(wire(dict(op="page", job=job)))
                with probe.makefile("rb") as stream:
                    if not json.loads(stream.readline())["ok"]:
                        break
            assert time.monotonic() < deadline, "Quick query survived owner EOF"
            time.sleep(.02)
        # An edited saved definition uses a new identity. No credential can be
        # borrowed for a different endpoint or to turn a read-only profile writable.
        source: dict[str, Any] = dict(id=saved["id"], revision=0, viewRevision=0, reuse=True)
        for patch in (dict(port=1), dict(user="another"), dict(readonly=False)):
            with quick(home, **source, profile=patch, reject=True):
                pass
        assert peer.logins == 0
        peer.resume()
        with quick(home, **source, profile=dict(name="one time", remember=True), prepareCatalog=True) as live:
            target = live["profile"]
            assert target["id"] != saved["id"] and target["readonly"]
            handle = rpc("catalogOpen", id=target["id"], database="fixture", revision=0,
                         catalogTicket=live["catalogTicket"])
            deadline = time.monotonic() + 6
            while True:
                page = rpc("catalogPage", **handle, limit=20)
                if page["finished"]:
                    break
                assert time.monotonic() < deadline
                rpc("catalogWait", **handle, version=page["version"])
            assert page["verified"] and page["count"] == 18 and not page["cached"]
            assert page["timings"]["reused"] and peer.logins == 1
            assert rpc("catalogComplete", **handle, prefix="orders")
            assert rpc("list") == original
        assert not (home / "catalog-v1.sqlite3").exists()
        assert all(p.read_bytes() == contents for p, contents in files.items())
        assert rpc("connectionLibrary") == library
        print("Quick Connect: isolated SQLite transaction, lost owner, MCP denial, MySQL preflight, no cache or library writes OK")


if __name__ == "__main__":
    check(Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve())
