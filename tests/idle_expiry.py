"""Opt-in wall clock regression for the production TTLs. Takes about 62 minutes.

Uses an isolated service, private throwaway SQLite file, and no user profiles.
Reads at 29 minutes refresh only the designated result. No desktop is required.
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


def run(home: Path, service: subprocess.Popen):
    sock = home / "pier.sock"

    def request(op, **args):
        assert service.poll() is None
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(10)
            client.connect(str(sock))
            client.sendall(json.dumps(dict(op=op, **args)).encode() + b"\n")
            with client.makefile("rb") as response:
                return json.loads(response.readline())

    def rpc(op, **args):
        reply = request(op, **args)
        assert reply["ok"], reply.get("error")
        return reply["data"]

    for _ in range(250):
        if sock.is_socket():
            break
        time.sleep(.02)
    assert rpc("ping")["pid"] == service.pid
    file = home / "expiry.sqlite"
    with contextlib.closing(sqlite3.connect(file)) as db:
        db.execute("CREATE TABLE numbers(n INTEGER PRIMARY KEY)")
    profile = rpc("save", profile=dict(name="Expiry", sqlite=str(file), environment="Local"))
    source = dict(id=profile["id"], revision=profile["revision"])
    sessions = {}

    def query(session, sql, confirmed=False):
        job = rpc("start", **source, session=session, lease=sessions.get(session, ""),
                  sql=sql, confirmed=confirmed)
        assert sessions.setdefault(session, job["lease"]) == job["lease"]
        for _ in range(250):
            page = rpc("page", job=job["job"])
            if page["done"]:
                assert not page.get("error"), page["error"]
                return job["job"], page.get("rows")
            time.sleep(.02)
        raise TimeoutError("SQLite query did not complete")

    query("transaction", "BEGIN IMMEDIATE", True)
    query("transaction", "INSERT INTO numbers VALUES(37)", True)
    check = "SELECT COUNT(*) FROM numbers"
    idle, uncommitted = query("transaction", check)
    fresh, outside = query("other", check)
    assert uncommitted == [["1"]] and outside == [["0"]]
    start = time.monotonic()

    def at(seconds):
        timeout = max(0, start + seconds - time.monotonic())
        try:
            service.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            assert rpc("ping")["pid"] == service.pid
            return
        raise RuntimeError("Service exited during soak")

    print("Two isolated views of the same file, transaction open. PID", service.pid, flush=True)
    at(29 * 60)
    assert rpc("page", job=fresh)["rows"] == outside
    print("29 min: refreshed the second result only", flush=True)
    at(32 * 60)
    gone = request("page", job=idle)
    assert not gone["ok"] and "过期" in gone["error"]
    assert rpc("page", job=fresh)["rows"] == outside
    assert not request("stop")["ok"]
    print("32 min: idle result gone, refreshed result available, stop refused", flush=True)
    at(62 * 60)
    for session, lease in sessions.items():
        stale = request("start", **source, session=session, lease=lease, sql=check)
        assert not stale["ok"] and "Session expired." in stale["error"]
    with contextlib.closing(sqlite3.connect(file, timeout=1)) as db:
        db.execute("BEGIN IMMEDIATE")
        assert db.execute(check).fetchone() == (0,)
        db.rollback()
    assert rpc("stop") and service.wait(timeout=6) == 0 and not sock.exists()
    print("62 min: both stale leases refused, transaction rolled back, lock released and service stopped",
          round(time.monotonic() - start, 2), flush=True)


if __name__ == "__main__":
    binary = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    with tempfile.TemporaryDirectory(prefix="pier-idle-", dir="/tmp") as folder:
        env = dict(os.environ, SQLPIER_HOME=folder)
        with subprocess.Popen([binary, "serve"], env=env, stdin=subprocess.DEVNULL) as child:
            try:
                run(Path(folder), child)
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=6)
