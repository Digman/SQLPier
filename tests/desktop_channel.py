"""Exercise pooled desktop framing with an isolated helper and its in-memory demo."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid

from transport import stop_fixture


def wire(obj):
    return json.dumps(obj, separators=(",", ":")).encode() + b"\n"


@contextlib.contextmanager
def channel(path):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(8)
        client.connect(str(path))
        client.sendall(wire({"op": "desktopChannel"}))
        with client.makefile("rb") as stream:
            assert json.loads(stream.readline()) == {"ok": True, "data": {"channel": 1}}
            seq = 0

            def packet(op, **params):
                nonlocal seq
                seq += 1
                client.sendall(wire(dict(seq=seq, request=dict(op=op, **params))))

            def request(op, **params):
                reject = params.pop("reject", False)
                packet(op, **params)
                reply = json.loads(stream.readline())
                assert reply["seq"] == seq and reply["ok"] != reject, (op, reply.get("code"))
                return reply.get("data")

            yield request, packet, client, stream


def exercise(binary, home, env, child):
    path = Path(home, "pier.sock")
    for _ in range(200):
        if path.is_socket():
            break
        assert child.poll() is None
        time.sleep(.025)
    assert path.is_socket()
    with channel(path) as (rpc, _, _, _):
        capabilities = rpc("ping")
        assert capabilities["pid"] == child.pid and capabilities["desktopChannel"] == 1
        assert capabilities["desktopProtocol"] == 1
        assert rpc("desktop.1.query", id="demo", sql="SELECT 42")["rows"] == [["42"]]
        rpc("desktop.2.start", id="demo", session="wrong", sql="SELECT 1", reject=True)
        rpc("desktop.1.start", id="demo", session="wrong", sql=" ", reject=True)
        assert capabilities["resultProjection"] and capabilities["catalogPreflight"]
        assert rpc("notAnOperation", reject=True) is None
        assert rpc("stop", reject=True) is None  # control commands use a one-shot socket

        def independent(_):
            with channel(path) as (call, _, sock, stream):
                for _ in range(15):
                    assert call("ping")["pid"] == child.pid
                sock.sendall(wire({"seq": 15, "request": {"op": "ping"}}))
                assert not stream.readline()  # duplicate sequence rejected before dispatch

        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(independent, range(4)))

        # Report permissions belong only to a fresh read-only desktop job.
        for sql in ("SELECT sqlite_version() AS version", "PRAGMA database_list", "PRAGMA compile_options"):
            report = rpc("start", id="demo", transient=True, confirmed=False, sql=sql)
            assert report["lease"] == ""
            reply = rpc("page", job=report["job"], typed=True)
            deadline = time.monotonic() + 6
            while not reply["done"]:
                assert time.monotonic() < deadline
                reply = rpc("page", job=report["job"], typed=True, waitMs=500, observed=reply["total"])
            assert reply["error"] is None and reply["rows"]
            rpc("release", job=report["job"])
            rpc("start", id="demo", transient=True, sql=sql + "; SELECT 2", reject=True)
            if sql.startswith("PRAGMA"):
                rpc("query", id="demo", sql=sql, reject=True)
                rpc("start", id="demo", session="ordinary", sql=sql, reject=True)
                rpc("start", id="demo", transient=True, confirmed=True, sql=sql, reject=True)
                rpc("start", id="demo", transient=True, lease="existing", sql=sql, reject=True)
        rpc("start", id="demo", transient=True, sql="SHOW GRANTS", reject=True)

        # Lose the response to an admission and recover by receipt only.
        origin = dict(id="demo", session="desktop-fixture", requestID=str(uuid.uuid4()), lease="")
        with channel(path) as (_, emit, sock, _):
            emit("start", **origin, confirmed=False,
                 sql="SELECT id, customer FROM orders ORDER BY id", deferCells=True)
            sock.shutdown(socket.SHUT_RDWR)
        deadline = time.monotonic() + 6
        while True:
            with socket.socket(socket.AF_UNIX) as probe:
                probe.settimeout(2)
                probe.connect(str(path))
                probe.sendall(wire(dict(op="receipt", **origin)))
                with probe.makefile("rb") as reader:
                    admitted = json.loads(reader.readline())
            if admitted["ok"]:
                break
            assert time.monotonic() < deadline, "Missing start receipt"
            time.sleep(.02)
        admission = admitted["data"]
        assert rpc("receipt", **origin) == admission
        job = admission["job"]
        page = rpc("page", job=job, typed=True)
        while not page["done"]:
            assert time.monotonic() < deadline
            page = rpc("page", job=job, typed=True, waitMs=500, observed=page["total"])
        assert page["error"] is None and page["count"] == 1250 and page["pages"] >= 5
        assert page["rows"][0][0] == "10241"
        # Refusing invalid SQL must not replace the most recent admission.
        for invalid in ("  ", "X" * ((8 << 20) + 1)):
            rpc("start", id="demo", session=origin["session"], lease=admission["lease"],
                requestID=str(uuid.uuid4()), confirmed=True, sql=invalid, reject=True)
            assert rpc("receipt", **origin) == admission
        batch = dict(job=job, set=0, pages=[0, page["pages"] - 1])
        expected = rpc("pageBatch", batch=batch)
        assert [p["page"] for p in expected] == batch["pages"]
        raw = subprocess.check_output([binary, "page-batch"], input=wire(batch), env=env, timeout=6)
        assert json.loads(raw)["data"] == expected
        rpc("pageBatch", batch=dict(batch, pages=[1, 0]), reject=True)

        query = dict(set=0, pages=page["pages"], count=1250, lite=True,
                     columns=page["columns"], truncated=False, search="",
                     order=dict(column=0, ascending=False))
        view = rpc("project", job=job, projection=query)
        assert view["matches"] == 1250 and view["displayPages"] == 5
        assert view["rows"][0][0] == "11490"
        source = dict(job=job, set=0, view=view["view"])
        tail = rpc("projectPage", **source, page=4)
        assert tail["rows"][-1][0] == "10241" and tail["origins"][-1] == [0, 0]
        rpc("projectPage", **source, page=5, reject=True)
        condition = dict(column=0, op="ge", kind="number", value="11000")
        filtered = rpc("project", job=job, projection=dict(query, search="miRA", condition=condition))
        assert filtered["matches"] and all(int(n) >= 11000 and s == "Mira"
                                           for n, s in filtered["rows"])
        rpc("projectPage", **source, page=0, reject=True)
        assert rpc("projectRelease", **source)
        current = dict(source, view=filtered["view"])
        assert rpc("projectPage", **current, page=0) == filtered
        assert rpc("projectRelease", **current)
        rpc("projectPage", **current, page=0, reject=True)
        assert rpc("page", job=job, typed=True) == page
        rpc("project", job=job, projection=dict(query, count=1249), reject=True)
        rpc("project", job=job, projection=dict(query, sql="SELECT 1"), reject=True)
        assert rpc("close", id="demo", session=origin["session"], lease=admission["lease"])
        rpc("project", job=job, projection=query, reject=True)
        assert rpc("ping")["pid"] == child.pid

        # Idle persistent channels do not count as running work.
        assert json.loads(subprocess.check_output([binary, "stop"], env=env, timeout=6))
        assert child.wait(timeout=6) == 0
    print("Desktop channel sequencing, concurrency, receipt recovery, immutable projection and release OK")


if __name__ == "__main__":
    executable = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    with tempfile.TemporaryDirectory(prefix="pier-desk-") as directory:
        environment = dict(os.environ, SQLPIER_HOME=directory)
        server = subprocess.Popen([executable, "serve"], env=environment, stdin=subprocess.DEVNULL)
        try:
            exercise(executable, directory, environment, server)
        finally:
            stop_fixture(server)
