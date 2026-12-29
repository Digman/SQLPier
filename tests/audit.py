"""仅在一次性服务目录核对桌面审计的持久化、隔离、分页与故障边界。"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
from pathlib import Path
from select import select
import sqlite3
import subprocess
import sys
import tempfile
import time

from integration import BIN, ENV, execute, frame, rejected, rpc
from transport import stop_fixture
from mcp_access import current_target, set_scope
from mcp_compat import LIST, call, handshake, service
from mcp_http import Client, TOKEN, configure
from mcp_tools import stdio


def page(**filters):
    return rpc("auditPage", **filters)


def persistence(home):
    path = home / "audit.sqlite3"
    with service(home) as status, stdio() as pipe:
        assert status["auditPage"] is True
        assert rpc("audit") == [] and page() == {"rows": [], "nextBefore": None, "degraded": False}
        assert not path.exists()
        set_scope(rpc, "demo", "read")
        client = Client(configure(True)["port"])
        for send in (client, pipe):
            handshake(send)
            assert call(send, "run_query", sql="SELECT ? /* private-marker */", params=["not-for-audit"])["done"]
            assert "source" not in call(send, "get_query_history")["queries"][0]
            assert send(frame("auditPage"))["error"]["code"] == -32601
        events = page(connection="demo", search="run_query")["rows"]
        assert [e["source"] for e in events] == ["stdio", "http"]
        assert len({e["client"] for e in events}) == 2
        assert all(len(e["client"]) == 8 and e["elapsedMs"] >= 0 and e["affectedRows"] is None for e in events)
        token = call(client, "start_query", sql="SELECT 1")["task"]
        end = time.monotonic() + 3
        while not page(search="background_read")["rows"]:
            assert time.monotonic() < end
            time.sleep(.01)
        background = page(search="background_read")["rows"][0]
        assert background["source"] == "http" and background["client"] == events[1]["client"]
        assert background["elapsedMs"] >= 0 and background["status"] == "success"
        accepted = page(connection="demo", status="accepted")["rows"]
        assert len(accepted) == 1 and accepted[0]["action"] == "start_query"
        local = page(search="本地", matchLocal=True)["rows"]
        assert local and all(e["source"] == "local" and e["client"] is None for e in local)
        assert not page(search="' OR 1=1 --")["rows"]
        invalid = "2abe4176-9bcb-4612-99bf-423ce8c76285"
        args = dict(connection=invalid, sql="SELECT 1")
        assert pipe(frame("tools/call", name="run_query", arguments=args))["result"]["isError"]
        assert page(status="failed")["rows"][0]["connection"] == "mcp"
        assert page(search="测试", connection="demo", matchingActions=["run_query"])["rows"] == events
        assert page(search="示例", matchingIds=["demo"])["rows"]
        for bad in (dict(before=0), dict(before=-1), dict(since=2, until=1), dict(status="invalid"),
                    dict(search="x" * 1025), dict(matchingIds=[True]), dict(unrecognized=True)):
            rejected("auditPage", **bad)
        with ThreadPoolExecutor(max_workers=4) as pool:
            assert all(pool.map(lambda _: client(LIST)["result"]["isError"] is False, range(55)))
        result = page()
        first = result["rows"]
        assert len(first) == 50 and first[0]["id"] > first[-1]["id"] == result["nextBefore"]
        client(LIST)
        last = page(before=result["nextBefore"])
        assert last["nextBefore"] is None
        older = last["rows"]
        assert older and older[0]["id"] == first[-1]["id"] - 1
        assert not {row["id"] for row in first}.intersection(row["id"] for row in older)
        assert page(since=first[0]["time"] + 10)["rows"] == []
        assert page(until=older[-1]["time"])["rows"] == []
        client.send(method="DELETE", expect=204)
        configure(False)
        saved = page()
        legacy = rpc("audit")
        assert all(set(item) == {"time", "ok", "action", "connection"} for item in legacy)
    assert path.stat().st_mode & 0o077 == 0
    contents = path.read_bytes()
    for secret in [TOKEN, client.session, token, invalid, "private-marker", "not-for-audit", "SELECT ?"]:
        assert secret.encode() not in contents and secret not in json.dumps(saved)
    with service(home):
        assert page() == saved and rpc("audit") == legacy and rpc("activity") == []
        profile = {"name": "Internal", "sqlite": str(path)}
        assert "audit database is private" in rejected("test", profile=profile)
        pid = rpc("save", profile=profile)["id"]
        set_scope(rpc, pid, "read")
        with stdio() as pipe:
            handshake(pipe)
            args = dict(connection=pid, sql="SELECT count(*) FROM events")
            response = pipe(frame("tools/call", name="run_query", arguments=args))["result"]
            assert response["isError"] and "rows" not in response["structuredContent"]
    print("Audit restart, owner/transport, privacy, concurrent inserts, cursor and filters OK")


def retention(home):
    path = home / "audit.sqlite3"
    with closing(sqlite3.connect(path)) as db:
        db.execute("DELETE FROM events")
        db.execute("""WITH RECURSIVE series(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM series WHERE n<100003)
            INSERT INTO events(time, connection, action, ok, status, source)
            SELECT ?, 'demo', 'run_query', 1, 'success', 'local' FROM series""", (int(time.time()),))
        db.execute("UPDATE events SET time=0 WHERE id=(SELECT max(id) FROM events)")
        db.commit()
    with service(home), stdio() as pipe:
        assert len(rpc("audit")) == 250
        first = page()
        assert len(first["rows"]) == 50 and first["nextBefore"] == first["rows"][-1]["id"]
        assert not page(status="failed")["rows"]
        start = time.monotonic()
        assert not page(search="no-such-event", matchingIds=["missing"], matchingActions=["missing"])["rows"]
        print(f"Audit full-history no-match search (100,000 rows, including CLI): {(time.monotonic()-start)*1000:.1f} ms")
        handshake(pipe)
        pipe(LIST)
        data = home / "batch.sqlite"
        with closing(sqlite3.connect(data)) as fixture:
            fixture.execute("CREATE TABLE sample(n INTEGER)")
        ids = [rpc("save", profile=dict(sqlite=str(data), name=name))["id"] for name in ("A", "B")]
        rpc("permissions", scope="read", targets=[current_target(rpc, pid) for pid in ids])
        granted = page()
        assert not granted["degraded"]
        assert [(r["connection"], r["action"]) for r in granted["rows"][:2]] == [
            (pid, "share_read_only") for pid in reversed(ids)]
        with closing(sqlite3.connect(path)) as lock:
            lock.execute("BEGIN IMMEDIATE")
            rpc("permissions", scope="off", targets=[current_target(rpc, pid) for pid in ids])
            temporary = page()
            assert temporary["degraded"]
            assert [(r["connection"], r["action"]) for r in temporary["rows"]] == [
                (pid, "revoke_access") for pid in reversed(ids)]
            assert all(current_target(rpc, pid)["expectedScope"] == "off" for pid in ids)
            lock.rollback()
    with closing(sqlite3.connect(path)) as db:
        assert db.execute("SELECT count(*), min(time)>0 FROM events").fetchone() == (100000, 1)
        assert db.execute("SELECT max(id) FROM events").fetchone()[0] == granted["rows"][0]["id"]
    print("Audit 30-day expiry, 100,000-row cap, permission batch order and whole-batch fallback OK")


def first_write_failure(home):
    # 仅限制一次性服务子进程，模拟首次建表时空间耗尽。父进程和重启的服务不受影响。
    launcher = ("import os,resource,signal,sys; signal.signal(signal.SIGXFSZ,signal.SIG_IGN); "
                "resource.setrlimit(resource.RLIMIT_FSIZE,(8192,8192)); "
                "os.execv(sys.argv[1],sys.argv[1:])")
    child = subprocess.Popen([sys.executable, "-IB", "-c", launcher, BIN, "desktop-serve"],
                             env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    assert child.stdin is not None and child.stdout is not None
    try:
        assert select([child.stdout], [], [], 8)[0] and child.stdout.read(1) == b"1"
        assert rpc("status")["pid"] == child.pid
        with stdio() as pipe:
            handshake(pipe)
            pipe(LIST)
            assert page()["degraded"] and not (home / "audit.sqlite3").exists()
    finally:
        child.stdin.close()
        child.stdout.close()
        try:
            assert child.wait(timeout=8) == 0
        finally:
            stop_fixture(child)
    with service(home):
        for sql, count in [("UPDATE orders SET status='new' WHERE id=10241 RETURNING id", 1),
                           ("DELETE FROM orders WHERE id=0 RETURNING id", 0),
                           ("SELECT id FROM orders WHERE id=0", None),
                           ("EXPLAIN DELETE FROM orders WHERE id=0", None)]:
            execute("demo", sql, confirmed=True)
            result = page()
            assert not result["degraded"] and result["rows"][0]["affectedRows"] == count
    print("Audit interrupted schema creation, clean restart, RETURNING zero vs SELECT and EXPLAIN OK")


def locked(home):
    path = home / "audit.sqlite3"
    data = home / "synthetic.sqlite"
    with closing(sqlite3.connect(data)) as db:
        db.execute("CREATE TABLE sample(n INTEGER)")
    with service(home), stdio() as pipe:
        handshake(pipe)
        pid = rpc("save", profile=dict(sqlite=str(data), name="Synthetic"))["id"]
        set_scope(rpc, pid, "write", confirmWrite=True)
        saved = page()
        assert not saved["degraded"] and saved["rows"]
        with closing(sqlite3.connect(path)) as lock:
            lock.execute("BEGIN IMMEDIATE")
            args = dict(connection=pid, sql="INSERT INTO sample VALUES (?)", params=[7])
            receipt = pipe(frame("tools/call", name="execute_sql", arguments=args))["result"]
            assert not receipt["isError"] and receipt["structuredContent"]["affectedRows"] == 1
            temporary = page()
            assert temporary["degraded"] and len(temporary["rows"]) == 1
            row = temporary["rows"][0]
            assert row["status"] == "success" and row["affectedRows"] == 1 and row["connection"] == pid
            lock.rollback()
    with closing(sqlite3.connect(data)) as db:
        assert db.execute("SELECT n FROM sample").fetchall() == [(7,)]
    with service(home):
        assert page() == saved
    print("Audit write lock: single business write, accurate receipt, visible fallback, disk history preserved OK")


def unavailable(home):
    path = home / "audit.sqlite3"
    original = home / "other.sqlite"
    with closing(sqlite3.connect(original)) as db:
        db.execute("CREATE TABLE keep_me(value TEXT)")
    original.chmod(0o600)
    content = original.read_bytes()
    path.symlink_to(original)
    with service(home), stdio() as pipe:
        handshake(pipe)
        pipe(LIST)
        assert page()["degraded"] and rpc("audit")[0]["action"] == "list_connections"
    assert path.is_symlink() and original.read_bytes() == content
    path.unlink()
    original.rename(path)
    with service(home):
        assert page()["degraded"]
    assert path.read_bytes() == content
    print("Audit unsafe path and foreign database preserved, memory fallback OK")


if __name__ == "__main__":
    for checks in ((persistence, retention), (locked,), (first_write_failure,), (unavailable,)):
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-audit-test-") as folder:
            ENV.clear()
            ENV.update(HOME=folder, TMPDIR=folder, SQLPIER_HOME=folder, PATH="/usr/bin:/bin", LANG="en_US.UTF-8")
            for check in checks:
                check(Path(folder))
