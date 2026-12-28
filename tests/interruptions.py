"""Drop local client connections and verify the real MCP read timeout.

All writes are to a new throwaway SQLite database in a private directory.
"""
import contextlib
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time
import uuid

from mcp_access import set_scope


def test(home, service):
    sock = home / "pier.sock"

    @contextlib.contextmanager
    def sent(op, **params):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(6)
            s.connect(str(sock))
            s.sendall(json.dumps(dict(op=op, **params)).encode() + b"\n")
            yield s

    def request(op, **params):
        with sent(op, **params) as s, s.makefile("rb") as source:
            return json.loads(source.readline())

    def lose_reply(op, **params):
        with sent(op, **params) as s:
            s.shutdown(socket.SHUT_RDWR)

    def rpc(op, **kwargs):
        result = request(op, **kwargs)
        assert result["ok"], (op, result.get("error"))
        return result["data"]

    def wait(condition, timeout=5):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            data = condition()
            if data:
                return data
            assert service.poll() is None
            time.sleep(.05)
        raise TimeoutError("condition not met")

    def page(job):
        result = rpc("page", job=job)
        return result if result["done"] else None

    wait(sock.is_socket)
    assert rpc("ping")["pid"] == service.pid
    path = home / "standalone.sqlite"
    with contextlib.closing(sqlite3.connect(path, isolation_level=None)) as db:
        db.execute("CREATE TABLE ledger (id INTEGER PRIMARY KEY, label TEXT)")
        profile = rpc("save", profile=dict(sqlite=str(path), name="Local temporary test"))
        scope = dict(id=profile["id"], session="journal")
        start = rpc("start", **scope, sql="SELECT count(*) FROM ledger")
        scope["lease"] = start["lease"]
        assert wait(lambda: page(start["job"]))["rows"] == [["0"]]
        rpc("release", job=start["job"])
        sql = "INSERT INTO ledger(label) VALUES ('receipt-lost')"
        denied = request("start", **scope, sql=sql)
        assert denied["code"] == "read_policy" and denied["reason"] == "statement"
        assert denied["position"] == 1 and "receipt-lost" not in str(denied)
        assert rpc("ping").get("startReceipt")
        existing = dict(scope, requestID=str(uuid.uuid4()))
        lose_reply("start", **existing, confirmed=True, sql=sql)
        wait(lambda: any(a["action"] == "confirmed_sql" for a in rpc("audit")))
        handles = rpc("receipt", **existing)
        assert handles["lease"] == scope["lease"] and wait(lambda: page(handles["job"]))["affected"] == 1
        assert rpc("page", job=handles["job"], typed=True)["transactionActive"] is False
        assert rpc("receipt", **existing) == handles
        assert not request("receipt", **dict(existing, lease=""))["ok"]
        assert not request("start", **existing, confirmed=True, sql=sql)["ok"]
        assert db.execute("SELECT * FROM ledger").fetchall() == [(1, "receipt-lost")]
        check = rpc("start", **scope, sql="SELECT COUNT(*) FROM ledger")
        assert not request("receipt", **existing)["ok"]
        assert wait(lambda: page(check["job"]))["rows"] == [["1"]]
        assert sum(a["action"] == "confirmed_sql" for a in rpc("audit")) == 1
        print("Dropped the write acknowledgement. Persisted once, explicitly read back", flush=True)

        def run(sql, success=True):
            job = rpc("start", **scope, confirmed=True, sql=sql)
            result = wait(lambda: page(job["job"]))
            assert bool(result.get("error")) != success
            rpc("release", job=job["job"])
            return result

        run("BEGIN")
        run("UPDATE ledger SET label = 'pending' WHERE id = 1")
        assert run("SELECT label FROM ledger")["rows"] == [["pending"]]
        assert db.execute("SELECT label FROM ledger").fetchone() == ("receipt-lost",)
        run("ROLLBACK")
        run("ATTACH ':memory:' AS other", success=False)
        assert run("SELECT label FROM ledger")["rows"] == [["receipt-lost"]]
        run("UPDATE ledger SET label = 'saved' WHERE id = 1")
        assert db.execute("SELECT * FROM ledger").fetchall() == [(1, "saved")]
        run("DELETE FROM ledger WHERE id = 1")
        assert db.execute("SELECT count(*) FROM ledger").fetchone() == (0,)
        rpc("close", **scope)
        assert not request("start", **scope, sql="SELECT 1")["ok"]
        print("SQLite file edit, rollback, isolation, no ATTACH and stale lease rejection OK", flush=True)

        first = dict(id=profile["id"], session="first-lost", lease="", requestID=str(uuid.uuid4()))
        assert not request("receipt", **first)["ok"]
        for invalid in ("invalid", str(uuid.uuid1(node=0)), ""):
            assert not request("start", **dict(first, requestID=invalid), sql="SELECT 1")["ok"]
        assert not request("start", **first, transient=True, sql="SELECT 1")["ok"]
        lose_reply("start", **first, confirmed=True,
                   sql="BEGIN; INSERT INTO ledger(label) VALUES ('in-flight')")
        recovered = wait(lambda: request("receipt", **first).get("data"))
        assert recovered["lease"] and recovered["job"]
        assert not wait(lambda: page(recovered["job"]))["error"]
        assert rpc("page", job=recovered["job"], typed=True)["transactionActive"] is True
        assert "transactionActive" not in rpc("page", job=recovered["job"])
        for wrong in (dict(id="demo"), dict(session="other"), dict(lease=recovered["lease"]),
                      dict(requestID=str(uuid.uuid4()))):
            assert not request("receipt", **dict(first, **wrong))["ok"]
        assert not request("close", **first)["ok"]
        assert db.execute("SELECT count(*) FROM ledger").fetchone() == (0,)
        assert rpc("receipt", **first) == recovered
        rpc("release", job=recovered["job"])
        assert rpc("receipt", **first) == recovered
        rpc("close", id=first["id"], session=first["session"], lease=recovered["lease"])
        assert not request("receipt", **first)["ok"]
        db.execute("BEGIN IMMEDIATE")
        assert db.execute("SELECT count(*) FROM ledger").fetchone() == (0,)
        db.execute("ROLLBACK")
        assert all(item["requestID"] not in str(rpc("audit")) for item in (first, existing))
        print("Lost first and subsequent admissions, same handles, stale lookup, rollback and lock release OK", flush=True)

    large = "SELECT count(*) FROM orders a CROSS JOIN orders b CROSS JOIN orders c CROSS JOIN orders d"
    desktop = dict(id="demo", session="slow")
    begin = rpc("start", **desktop, sql=large)
    token = begin["job"]
    desktop["lease"] = begin["lease"]
    assert not rpc("page", job=token)["done"]
    lose_reply("page", job=token)
    assert not request("start", **desktop, sql="SELECT 1")["ok"]
    assert not request("close", **desktop)["ok"]
    assert not request("stop")["ok"]
    rpc("cancel", job=token)
    assert wait(lambda: page(token))["error"]
    rpc("release", job=token)
    assert not request("page", job=token)["ok"]
    rpc("close", **desktop)
    print("Lost a page reply during a live query. Re-read, cancel, release and close OK", flush=True)

    set_scope(rpc, "demo", "read")
    client = str(uuid.uuid4())

    def mcp(name, **params):
        tool = dict(name=name, arguments=dict(connection="demo", **params))
        message = dict(jsonrpc="2.0", id=10, method="tools/call", params=tool)
        return rpc("mcp", bridgeProtocol=2, request=message, bridge=client)["result"]

    t0 = time.monotonic()
    started = mcp("start_query", sql=large)
    assert not started["isError"]
    token = json.loads(started["content"][0]["text"])["task"]
    assert not mcp("get_query", task=token)["isError"]
    wait(lambda: mcp("get_query", task=token)["isError"], 32)
    elapsed = time.monotonic() - t0
    assert 19.8 <= elapsed < 32
    def timed_out():
        history = mcp("get_query_history")["structuredContent"]["queries"]
        return any(r["task"] == token and r["error"] and r["done"] for r in history)

    wait(timed_out)
    assert not mcp("run_query", sql="SELECT 1")["isError"]
    assert rpc("ping")["pid"] == service.pid
    assert "receipt-lost" not in str(rpc("audit"))
    print(f"MCP timeout after {elapsed:.2f}s. No result leaked. Same service handles next read", flush=True)
    assert rpc("stop") and service.wait(timeout=6) == 0
    assert not sock.exists()


if __name__ == "__main__":
    binary = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-interrupt-") as tmp:
        child = subprocess.Popen([binary, "serve"], env=dict(os.environ, SQLPIER_HOME=tmp))
        try:
            test(Path(tmp), child)
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)
