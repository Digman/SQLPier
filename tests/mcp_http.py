"""Local Streamable HTTP regressions. Only disposable service homes and fixtures."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import hashlib
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
import socket
import sqlite3
import subprocess
import tempfile
import time

from integration import BIN, ENV, frame, rejected, rpc
from mcp_access import set_scope
from mcp_compat import INIT, LIST, READY, SERVICE, TOOLS, VERSION, call, handshake, service
from mcp_tools import stdio

HOST = "127.0.0.1"
TOKEN = secrets.token_hex(32)
DIGEST = base64.b64encode(hashlib.sha256(TOKEN.encode()).digest()).decode()


def status():
    return rpc("status")["mcpHttp"]


def configure(enabled):
    extra = dict(tokenHash=DIGEST) if enabled else {}
    return rpc("configureMcpHttp", revision=status()["revision"], enabled=enabled, **extra)


class Client:
    def __init__(self, port):
        self.port = port
        self.session = None

    def send(self, message=None, *, method="POST", path="/mcp", expect=200, headers=None, chunked=False):
        fields = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                  "Authorization": "Bearer " + TOKEN}
        if self.session:
            fields["MCP-Session-Id"] = self.session
            fields["MCP-Protocol-Version"] = VERSION
        fields.update(headers or {})
        body = json.dumps(message).encode() if message is not None else b""
        with closing(HTTPConnection(HOST, self.port, timeout=5)) as conn:
            conn.request(method, path, iter([body]) if chunked else body, fields, encode_chunked=chunked)
            response = conn.getresponse()
            payload = response.read()
            assert response.status == expect, (response.status, expect)
            if expect != 200:
                assert not payload
                return {}
            assert isinstance(message, dict) and response.getheader("Content-Type") == "application/json"
            if message["method"] == "initialize":
                self.session = response.getheader("MCP-Session-Id")
                assert self.session
            reply = json.loads(payload)
            assert reply["jsonrpc"] == "2.0" and reply["id"] == message["id"]
            return reply

    def __call__(self, message):
        return self.send(message, expect=200 if "id" in message else 202)


def check_headers(port):
    client = Client(port)
    client.send(INIT, headers={"Authorization": ""}, expect=401)
    client.send(INIT, headers={"Authorization": "Bearer wrong"}, expect=401)
    client.send(INIT, headers={"Host": "unexpected.invalid"}, expect=403)
    client.send(INIT, headers={"Origin": "https://unexpected.invalid"}, expect=403)
    client.send(INIT, headers={"Origin": "null"}, expect=403)
    client.send(INIT, headers={"MCP-Protocol-Version": "invalid"}, expect=400)
    client.send({**INIT, "id": None}, expect=400)
    client.send(INIT, headers={"Content-Type": "text/plain"}, expect=415)
    client.send(INIT, path="/", expect=404)
    client.send(method="GET", expect=405)
    client.send(method="DELETE", expect=400)
    client.send(TOOLS, expect=400)
    client.send([INIT], expect=400)
    assert status()["sessions"] == 0
    client.send(INIT, headers={"Origin": f"http://{HOST}:{port}"}, chunked=True)
    client(READY)
    client.send(INIT, expect=400)
    client.send(TOOLS, headers={"MCP-Protocol-Version": "2025-03-26"}, expect=400)
    client.send(TOOLS, headers={"MCP-Session-Id": secrets.token_hex(16)}, expect=404)
    client.send(TOOLS, headers={"Authorization": ""}, expect=401)
    client.send(TOOLS, headers={"Origin": "http://localhost"}, expect=403)
    client.send({k: v for k, v in LIST.items() if k != "id"}, expect=400)
    assert client.send(frame("configureMcpHttp", enabled=False))["error"]["code"] == -32601
    assert client(frame("stop"))["error"]["code"] == -32601
    assert client(frame("ping"))["result"] == {}
    client.send(method="DELETE", expect=204)
    client.send(TOOLS, expect=404)
    assert status()["sessions"] == 0
    versions = [VERSION, "2025-06-18"]
    for requested in [*versions, "2025-03-26", "2024-11-05", "future"]:
        negotiated = requested if requested in versions else VERSION
        other = Client(port)
        hello = frame("initialize", protocolVersion=requested, capabilities={})
        initialized = other(hello)["result"]
        assert initialized["protocolVersion"] == negotiated
        assert initialized["_meta"][SERVICE]["protocolVersions"] == versions
        headers = {"MCP-Protocol-Version": negotiated}
        other.send(READY, headers=headers, expect=202)
        listing = other.send(TOOLS, headers=headers)["result"]
        assert listing["tools"] and listing["_meta"][SERVICE]["protocolVersions"] == versions
        other.send(method="DELETE", headers=headers, expect=204)


def check_owners(port):
    first, second = Client(port), Client(port)
    with stdio() as pipe:
        initialized, catalog = handshake(pipe)
        for reply in (initialized, catalog):
            assert reply["_meta"][SERVICE]["protocolVersions"] == [VERSION, "2025-06-18", "2025-03-26", "2024-11-05"]
        for client in (first, second):
            assert handshake(client)[1]["tools"] == catalog["tools"]
        assert first.session != second.session and status()["sessions"] == 2
        assert rpc("status")["stdioBridges"] == 1
        assert first(LIST)["result"]["structuredContent"]["connections"] == []
        assert call(first, "run_query", sql="SELECT 1")["code"] == "not_shared"
        set_scope(rpc, "demo", "read")
        jobs = [(owner, call(owner, "start_query", sql="SELECT 2")["task"])
                for owner in (first, second, pipe)]
        for owner, job in jobs:
            for client in (first, second, pipe):
                if client is owner:
                    assert "code" not in call(client, "get_query", task=job)
                else:
                    for tool in ("get_query", "cancel_query"):
                        assert call(client, tool, task=job)["code"] == "unknown_task"
        set_scope(rpc, "demo", "off")
        for owner, job in jobs:
            assert call(owner, "get_query", task=job)["code"] == "not_shared"
        set_scope(rpc, "demo", "read")
        for owner, job in jobs:
            assert call(owner, "get_query", task=job)["code"] == "unknown_task"
    return first


def check_writes(home, first):
    db = home / "fixture.sqlite"
    with closing(sqlite3.connect(db)) as conn:
        conn.execute("CREATE TABLE changes(n INTEGER)")
        pid = rpc("save", profile=dict(sqlite=str(db), name="HTTP fixture"))["id"]
        set_scope(rpc, pid, "write", confirmWrite=True)
        args = dict(connection=pid, statements=[dict(sql="INSERT INTO changes(n) VALUES (?)",
                                                     params=[7], expectedAffectedRows=1)])
        second = Client(first.port)
        handshake(second)

        def execute(client, **extra):
            msg = frame("tools/call", name="execute_sql", arguments={**args, **extra})
            return client(msg)["result"]["structuredContent"]

        token = execute(first)["confirmation"]
        assert execute(second, confirmation=token)["code"] == "confirmation_invalid"
        assert execute(first, confirmation=token)["transaction"] == "committed"
        assert execute(first, confirmation=token)["code"] == "confirmation_invalid"
        # Hold the writer lock until the service has admitted the request.
        # Simulate a client disconnect *before* it receives a response.
        token = execute(first)["confirmation"]
        msg = frame("tools/call", name="execute_sql", arguments=dict(args, confirmation=token))
        conn.execute("BEGIN IMMEDIATE")
        with closing(HTTPConnection(HOST, first.port, timeout=5)) as http:
            http.request("POST", "/mcp", json.dumps(msg), {
                "Authorization": "Bearer " + TOKEN, "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream", "MCP-Session-Id": str(first.session),
                "MCP-Protocol-Version": VERSION})
            deadline = time.monotonic() + 3
            while not any(t["action"] == "execute_sql" and not t["done"] for t in rpc("activity")):
                assert time.monotonic() < deadline, "writer not admitted"
                time.sleep(0.01)
            active = status()
            rejected("configureMcpHttp", enabled=False, revision=active["revision"])
            assert status()["revision"] == active["revision"]
        conn.rollback()
        deadline = time.monotonic() + 5
        while conn.execute("SELECT count(*) FROM changes").fetchone() != (2,):
            assert time.monotonic() < deadline, "write did not complete after disconnect"
            time.sleep(0.01)
        assert conn.execute("SELECT n FROM changes").fetchall() == [(7,), (7,)]
        assert execute(first, confirmation=token)["code"] == "confirmation_invalid"
        assert conn.execute("SELECT count(*) FROM changes").fetchone() == (2,)
        set_scope(rpc, pid, "off")


def check_delivery(home, action):
    # A long JSON-RPC id forces backpressure after the commit. Read only
    # the headers until the listener has stopped accepting connections.
    db = home / f"receipt-{action}.sqlite"
    with service(home) as info, closing(sqlite3.connect(db)) as conn:
        live = status()
        if not live["running"]:
            live = configure(True)
        port = live["port"]
        client = Client(port)
        handshake(client)
        conn.execute("CREATE TABLE changes(n INTEGER)")
        pid = rpc("save", profile=dict(sqlite=str(db), name=f"Delivery {action}"))["id"]
        set_scope(rpc, pid, "write", confirmWrite=True)
        args = dict(connection=pid, statements=[dict(sql="INSERT INTO changes(n) VALUES (9)",
                                                    expectedAffectedRows=1)])
        msg = frame("tools/call", name="execute_sql", arguments=args)
        args["confirmation"] = client(msg)["result"]["structuredContent"]["confirmation"]
        msg["id"] = "r" * (4 << 20)
        with closing(HTTPConnection(HOST, port, timeout=8)) as http, ThreadPoolExecutor(1) as pool:
            http.connect()
            assert http.sock
            http.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 32 << 10)
            http.request("POST", "/mcp", json.dumps(msg), {
                "Authorization": "Bearer " + TOKEN, "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream", "MCP-Session-Id": str(client.session),
                "MCP-Protocol-Version": VERSION})
            response = http.getresponse()
            assert response.status == 200 and conn.execute("SELECT n FROM changes").fetchall() == [(9,)]
            started = time.monotonic()
            done = None
            if action == "stop":
                assert rpc("stop")
            else:
                done = pool.submit(configure, False)
            while True:
                with socket.socket() as check:
                    check.settimeout(0.2)
                    if check.connect_ex((HOST, port)) != 0:
                        break
                assert time.monotonic() - started < 2
                time.sleep(0.01)
            if action == "stalled":
                # A client that stops reading must not block Unix status,
                # nor let another configuration overlap the pending shutdown.
                current = rpc("status")
                assert current["running"] and current["pid"] == info["pid"]
                disabled = current["mcpHttp"]
                assert not disabled["enabled"] and not disabled["running"] and disabled["sessions"] == 0
                assert disabled["revision"] != live["revision"]
                rejected("configureMcpHttp", enabled=True, revision=disabled["revision"], tokenHash=DIGEST)
                assert done is not None and not done.done()
            else:
                reply = json.loads(response.read())
                assert reply["id"] == msg["id"]
                assert reply["result"]["structuredContent"]["transaction"] == "committed"
            if done is not None:
                assert not done.result(timeout=6)["running"]
                if action == "stalled":
                    assert 2.5 <= time.monotonic() - started < 6
            response.close()
        assert conn.execute("SELECT n FROM changes").fetchall() == [(9,)]
        if action == "stalled":
            assert configure(True)["running"]
            assert not configure(False)["enabled"]


def cli_handoff(home, port):
    saved = (home / "mcp-http.json").read_bytes()
    cli = rpc("ping")
    assert cli["mode"] == "cli"
    paused = cli["mcpHttp"]
    assert paused["enabled"] and not paused["running"] and paused["problem"] is None
    rejected("configureMcpHttp", enabled=False, revision=paused["revision"])
    assert (home / "mcp-http.json").read_bytes() == saved
    with socket.socket() as probe:
        probe.settimeout(2)
        assert probe.connect_ex((HOST, port)) != 0
    with socket.socket(socket.AF_UNIX) as owner:
        owner.settimeout(6)
        owner.connect(str(home / "pier.sock"))
        identity = dict(pid=cli["pid"], instance=cli["instance"], owner=os.getpid())
        owner.sendall((json.dumps(dict(op="desktopAttach", **identity)) + "\n").encode())
        with owner.makefile("rb") as reader:
            assert json.loads(reader.readline())["data"]["mode"] == "cli"
            assert not status()["running"]
            owner.sendall(b"1")
            assert json.loads(reader.readline())["data"]["mode"] == "desktop"
        assert status()["running"] and status()["port"] == port
        handshake(Client(port))
        assert rpc("desktopQuit", **identity, tabs=[])
        assert owner.recv(1) == b"1"
    assert rpc("status") == {"running": False}
    with socket.socket() as probe:
        assert probe.connect_ex((HOST, port)) != 0
    assert (home / "mcp-http.json").read_bytes() == saved
    print("CLI left saved HTTP settings inactive. Desktop adoption restored the listener and quit released it.")


def run(home):
    with service(home) as info:
        initial = info["mcpHttp"]
        assert not initial["enabled"] and not initial["running"] and not initial["sessions"]
        rejected("configureMcpHttp", enabled=True, revision=initial["revision"])
        active = configure(True)
        rejected("configureMcpHttp", enabled=False, revision=initial["revision"])
        assert active["enabled"] and active["running"] and active["port"]
        port = active["port"]
        file = home / "mcp-http.json"
        assert file.stat().st_mode & 0o077 == 0
        assert TOKEN not in file.read_text() and TOKEN not in str(rpc("status"))
        check_headers(port)
        first = check_owners(port)
        assert rpc("status")["stdioBridges"] == 0
        check_writes(home, first)
        job = call(first, "start_query", sql="SELECT 3")["task"]
        with ThreadPoolExecutor(max_workers=8) as pool:
            clients = [Client(port) for _ in range(28)]
            assert all(pool.map(lambda c: handshake(c)[1]["tools"], clients))
            assert len({c.session for c in clients}) == len(clients)
            assert all(pool.map(lambda c: call(c, "run_query", sql="SELECT ? /* ok */", params=[42])["rows"]
                                == [["42"]], clients))
            assert rpc("status")["pid"] == info["pid"]
        assert first.session and TOKEN not in str(rpc("audit")) and first.session not in str(rpc("activity"))
    cli_handoff(home, port)
    with service(home) as restarted:
        assert restarted["mcpHttp"]["port"] == port and status()["sessions"] == 0
        first.send(TOOLS, expect=404)
        first = Client(port)
        handshake(first)
        assert call(first, "get_query", task=job)["code"] == "unknown_task"
        assert not configure(False)["running"]
        with socket.socket() as sock:
            assert sock.connect_ex((HOST, port)) != 0
        with stdio() as pipe:
            handshake(pipe)
            assert call(pipe, "run_query", sql="SELECT 42")["rows"] == [["42"]]
        assert configure(True)["port"] == port
        first.send(TOOLS, expect=404)
    with socket.socket() as occupied:
        occupied.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        occupied.bind((HOST, port))
        occupied.listen()
        with service(home) as blocked:
            info = blocked["mcpHttp"]
            assert info["enabled"] and not info["running"] and info["problem"] == "bind"
            assert not configure(False)["enabled"]
    with service(home) as stopped:
        assert not stopped["mcpHttp"]["enabled"] and not stopped["mcpHttp"]["running"]
    stale = {"op": "configureMcpHttp", "revision": stopped["mcpHttp"]["revision"],
             "enabled": True, "tokenHash": DIGEST}
    subprocess.run([BIN, "rpc"], env=ENV, input=json.dumps(stale), capture_output=True, text=True, timeout=5)
    assert rpc("status") == {"running": False}
    file.write_text("{")
    with service(home) as broken:
        assert broken["mcpHttp"]["problem"] == "settings" and not broken["mcpHttp"]["running"]
        with stdio() as pipe:
            handshake(pipe)
        assert configure(True)["running"]
        assert not configure(False)["running"]
    for action in ("disable", "stop", "stalled"):
        check_delivery(home, action)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-http-") as root:
        ENV.clear()
        ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root, PATH="/usr/bin:/bin", LANG="en_US.UTF-8")
        run(Path(root))
    print("HTTP/stdio isolation, auth, revocation, transactions, restart and opt-out OK")
