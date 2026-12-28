"""Run the fast session-expiry checks, one real heartbeat, or the full soak.

The default suite advances the production reaper's time argument and uses a private
SQLite file. The optional soak checks real deadlines, TLS pings and service shutdown.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time

from typing import TYPE_CHECKING

from transport import Peer, certificates
if TYPE_CHECKING:
    from .workspace_connections import bind
else:
    from workspace_connections import bind


def run(home: Path, service: subprocess.Popen, *, heartbeat_only: bool):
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

    def query(session, sql, confirmed=False, handle=None, *, expect_lost=False):
        target = source if handle is None else dict(id=handle, revision=0)
        job = rpc("start", **target, session=session, lease=sessions.get(session, ""),
                  sql=sql, confirmed=confirmed, editorRun=confirmed)
        assert sessions.setdefault(session, job["lease"]) == job["lease"]
        for _ in range(250):
            page = rpc("page", job=job["job"], typed=handle is not None)
            if page["done"]:
                if expect_lost:
                    assert page.get("sessionLost") and page.get("error") and not page.get("outcomeUnknown"), (session, page)
                else:
                    assert not page.get("error"), page["error"]
                return job["job"], page.get("rows")
            time.sleep(.02)
        raise TimeoutError("Query did not complete")

    query("transaction", "BEGIN IMMEDIATE", True)
    query("transaction", "INSERT INTO numbers VALUES(37)", True)
    check = "SELECT COUNT(*) FROM numbers"
    idle, uncommitted = query("transaction", check)
    fresh, outside = query("other", check)
    assert uncommitted == [["1"]] and outside == [["0"]]
    start = time.monotonic()

    def at(seconds, *, since=start):
        timeout = max(0, since + seconds - time.monotonic())
        try:
            service.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            assert rpc("ping")["pid"] == service.pid
            return
        raise RuntimeError("Service exited during soak")

    certificates(home)
    with Peer(home, "valid") as peer:
        peer.mode = "idle"
        saved = rpc("save", profile=dict(name="Held", host="127.0.0.1", user="fixture",
                    port=peer.port, tls=True, ca=str(home / "ca.pem")), password="")
        with bind(home, saved) as handle:
            sql = Peer.SELECT.decode()
            old, rows = query("bound", sql, True, handle)
            assert rows == [["42"]]
            print("Bound TLS session and two unbound SQLite sessions. PID", service.pid, flush=True)
            # Ping failures must never log in or replay SQL. Only a subsequent safe
            # read on a previously clean session may establish a verified link.
            with contextlib.ExitStack() as stack:
                cases = []
                for index, first in enumerate((sql, "START TRANSACTION", "SET @fixture=1", sql, "START TRANSACTION")):
                    dropped = stack.enter_context(Peer(home, "valid"))
                    dropped.mode = "slowPing" if index == 4 else "dropPing"
                    name = "heartbeat" + str(index)
                    profile = rpc("save", profile=dict(name=name, host="127.0.0.1", user="fixture",
                                  port=dropped.port, tls=True, ca=str(home / "ca.pem")), password="")
                    owner = stack.enter_context(bind(home, profile))
                    target = stack.enter_context(bind(home, profile))
                    query(name, first, True, owner)
                    tabs = [dict(id=owner, session=name, lease=sessions[name])]
                    cases.append((dropped, name, dict(id=owner, target=target, tabs=tabs)))
                # Allow a full idle interval even when setting up TLS peers is slow.
                at(70, since=time.monotonic())
                for index, (dropped, name, args) in enumerate(cases):
                    assert dropped.pings == 1 and dropped.logins == 1
                    check_reply = request("checkReconnect", **args)
                    assert check_reply["ok"] == (index in (0, 3)), check_reply
                    if not check_reply["ok"]:
                        assert "Session lost" in check_reply["error"]
                    if index == 3:
                        dropped.server_id = b"2"
                    dropped.mode = "normal"
                    before = dropped.executions
                    _, values = query(name, sql, True, args["id"], expect_lost=index != 0)
                    assert dropped.executions == before + int(index == 0)
                    assert dropped.logins == 1 + int(index in (0, 3))
                    if index == 0:
                        assert values == rows
            print("70 s: dropped and stalled heartbeats distinguished clean, active, pinned and changed targets", flush=True)
            if heartbeat_only:
                assert peer.pings == 1
                query("transaction", "ROLLBACK", True)
                for session in ("transaction", "other"):
                    rpc("close", id=source["id"], session=session, lease=sessions[session])
            else:
                at(29 * 60)
                assert rpc("page", job=fresh)["rows"] == outside
                print("29 min: refreshed the second result only", flush=True)
                at(32 * 60)
                for token in (idle, old):
                    gone = request("page", job=token)
                    assert not gone["ok"] and "过期" in gone["error"]
                assert rpc("page", job=fresh)["rows"] == outside
                assert not request("stop")["ok"]
                print("32 min: idle results gone, refreshed result available, stop refused", flush=True)
                at(62 * 60)
                for session in ("transaction", "other"):
                    stale = request("start", **source, session=session, lease=sessions[session], sql=check)
                    assert not stale["ok"] and "Session expired." in stale["error"]
                assert 59 <= peer.pings <= 63
            assert query("bound", sql, True, handle)[1] == rows
            assert peer.logins == 1 and peer.executions == 2
            print("Held session reused, native pings:", peer.pings, flush=True)
    with contextlib.closing(sqlite3.connect(file, timeout=1)) as db:
        db.execute("BEGIN IMMEDIATE")
        assert db.execute(check).fetchone() == (0,)
        db.rollback()
    assert rpc("stop") and service.wait(timeout=6) == 0 and not sock.exists()
    print("Transaction rolled back, lock released and service stopped after",
          round(time.monotonic() - start, 2), "s", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--heartbeat", action="store_true", help="Exercise one real TLS heartbeat cycle (~70 s)")
    modes.add_argument("--wall-clock", action="store_true", help="Run the real-time 62-minute soak")
    args = parser.parse_args()
    if not (args.heartbeat or args.wall_clock):
        subprocess.run(["cargo", "test", "--release", "--locked", "service::tests::idle_"],
                       cwd=Path(__file__).resolve().parents[1], check=True)
        raise SystemExit(0)
    binary = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    with tempfile.TemporaryDirectory(prefix="pier-idle-", dir="/tmp") as folder:
        env = dict(os.environ, SQLPIER_HOME=folder)
        with subprocess.Popen([binary, "serve"], env=env, stdin=subprocess.DEVNULL) as child:
            try:
                run(Path(folder), child, heartbeat_only=args.heartbeat)
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=6)
