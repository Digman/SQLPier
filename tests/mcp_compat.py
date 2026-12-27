"""Exercise stdio upgrades and disconnects with disposable service homes only."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
from select import select
import socket
import subprocess
import tempfile
import uuid

from integration import BIN, ENV, frame, rejected, rpc
from mcp_tools import stdio, target
from transport import stop_fixture

SERVICE = "io.github.digman.sqlpier/service"
HELPER = "io.github.digman.sqlpier/bridge"
VERSION = "2025-11-25"
INIT = frame("initialize", protocolVersion=VERSION, capabilities={}, clientInfo={"name": "fixture", "version": "1"})
READY = dict(jsonrpc="2.0", method="notifications/initialized")
TOOLS = frame("tools/list")
LIST = frame("tools/call", name="list_connections", arguments={})
WRITE = frame("tools/call", name="write_row", arguments={"connection": "demo"})


def retired_command(home):
    def cli(*args):
        return subprocess.run([BIN, *args], env=ENV, capture_output=True, timeout=4)
    help_text = cli("--help").stdout
    assert b"mcp" in help_text and b"serve" in help_text and b"http" not in help_text.lower()
    unsupported = cli("unknown-command")
    assert unsupported.returncode != 0
    with socket.socket() as tmp:
        tmp.bind(("127.0.0.1", 0))
        address = tmp.getsockname()
    for args in [("http",), ("http", str(address[1]))]:
        rejected = cli(*args)
        assert rejected.returncode == unsupported.returncode and rejected.stderr == unsupported.stderr
        assert not rejected.stdout and not list(home.iterdir())
    with socket.socket() as check:
        check.bind(address)
    print("Removed command rejected with or without a port, no listener or service created")


@contextmanager
def service(home, binary=BIN):
    child = subprocess.Popen([binary, "desktop-serve"], env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    assert child.stdin is not None and child.stdout is not None
    try:
        assert select([child.stdout], [], [], 8)[0] and child.stdout.read(1) == b"1"
        info = rpc("status")
        assert info["pid"] == child.pid and info["desktopOwner"] == os.getpid()
        yield info
    finally:
        child.stdin.close()
        child.stdout.close()
        try:
            assert child.wait(timeout=8) == 0
        finally:
            stop_fixture(child)
    assert not (home / "pier.sock").exists()


def handshake(send):
    result = send(INIT)["result"]
    assert result["protocolVersion"] == VERSION
    send(READY)
    listing = send(TOOLS)["result"]
    return result, listing


def contracts(listing):
    """Compare schemas and annotations independently of order and descriptive prose."""
    def contract(item):
        if isinstance(item, dict):
            return {k: contract(v) for k, v in item.items() if k != "description" or not isinstance(v, str)}
        if isinstance(item, list):
            return [contract(v) for v in item]
        return item
    return {tool["name"]: contract(tool) for tool in listing["tools"]}


def call(send, name, **args):
    reply = send(frame("tools/call", name=name, arguments=dict(connection="demo", **args)))
    return reply["result"]["structuredContent"]


def check_restarts(home):
    with stdio() as first, stdio() as second:
        first(READY)
        assert first(INIT)["error"]["data"]["code"] == "service_unavailable"
        assert rpc("status") == {"running": False} and not list(home.iterdir())
        with service(home) as info:
            init, listing = handshake(first)
            handshake(second)
            assert init["_meta"][SERVICE] == info["mcp"] == listing["_meta"][SERVICE]
            assert init["_meta"][HELPER] == info["mcpHelper"]
            assert info["mcp"]["toolCount"] == len(listing["tools"])
            assert init["serverInfo"]["version"] == info["version"]
            assert "write_row" in init["instructions"] and "write_row" in contracts(listing)
            assert first(dict(WRITE, id=None))["error"]["code"] == -32600
            assert first(LIST)["result"]["structuredContent"]["connections"] == []
            rpc("permission", id="demo", enabled=True)
            job = call(first, "start_query", sql="SELECT 1")["task"]
            assert call(second, "get_query", task=job)["code"] == "unknown_task"
            assert call(second, "cancel_query", task=job)["code"] == "unknown_task"
            assert "code" not in call(first, "get_query", task=job)
            rpc("permission", id="demo", enabled=False)
            assert call(first, "get_query", task=job)["code"] == "not_shared"
            assert call(second, "run_query", sql="SELECT 1")["code"] == "not_shared"
            revision = rpc("list")[0]["accessRevision"]
            rpc("permission", id="demo", enabled=True, accessRevision=revision)
            assert call(first, "get_query", task=job)["code"] == "unknown_task"
            job = call(first, "start_query", sql="SELECT 2")["task"]
        assert first(LIST)["error"]["data"]["code"] == "service_unavailable"
        assert not (home / "pier.sock").exists()
        with service(home):
            assert call(first, "get_query", task=job)["code"] == "unknown_task"
            assert call(second, "run_query", sql="SELECT 3")["rows"] == [["3"]]
            assert call(first, "get_query_history")["queries"] == []
            # Simulate an old helper and incompatible envelopes on the real socket.
            assert rpc("mcp", request=LIST)["result"]["structuredContent"]["connections"]
            owner = uuid.uuid4().hex
            legacy = rpc("mcp", request=INIT, bridge=owner)["result"]
            read = rpc("mcp", request=TOOLS, bridge=owner)["result"]
            assert "read-only" in legacy["instructions"] and "write_row" not in legacy["instructions"]
            assert "write_row" not in contracts(read)
            assert legacy["_meta"][SERVICE] == read["_meta"][SERVICE]
            assert len(read["tools"]) == legacy["_meta"][SERVICE]["toolCount"] == len(listing["tools"]) - 4
            extras = {"process_list", "kill_query", "export_results"}
            row_only = rpc("mcp", request=TOOLS, bridge=owner, bridgeProtocol=1)["result"]
            assert set(contracts(row_only)) == set(contracts(listing)) - extras
            for name in extras:
                req = frame("tools/call", name=name, arguments={"connection":"demo"})
                for fields in ({}, {"bridgeProtocol":1}):
                    assert rpc("mcp", request=req, bridge=owner, **fields)["error"]["data"]["code"] == "bridge_incompatible"
            assert legacy["_meta"][SERVICE]["toolset"] != info["mcp"]["toolset"]
            for fields in [dict(bridge=owner), dict(bridgeProtocol=1), dict(bridge="bad", bridgeProtocol=1)]:
                reply = rpc("mcp", request=WRITE, **fields)
                assert reply["error"]["data"]["code"] == "bridge_incompatible"
            for fields, code in [({"bridgeProtocol": 99}, "bridge_incompatible"),
                                 ({"negotiatedProtocol": "retired"}, "reinitialize"),
                                 ({"toolset": "old"}, "tools_changed")]:
                stale = dict(WRITE, params=dict(WRITE["params"], _meta=info["mcp"]))
                reply = rpc("mcp", bridge=owner, checkedRequest=stale, **{"bridgeProtocol": 1, **fields})
                assert reply["error"]["data"]["code"] == code and reply["id"] == stale["id"]
                assert rpc("mcp", checkedRequest=READY, **{"bridgeProtocol": 1, **fields}) is None
    print("Stdio ownership, cancellation, revocation, regrant, compatible restart and stale contracts OK")


@contextmanager
def fixture(home, send):
    """Resolve exactly one existing socket exchange per incoming client frame."""
    path = home / "pier.sock"
    with socket.socket(socket.AF_UNIX) as listener, ThreadPoolExecutor(1) as pool:
        listener.bind(str(path))
        path.chmod(0o600)
        listener.listen(2)
        listener.settimeout(5)

        def exchange(message, result, *, checked=False):
            future = pool.submit(send, message)
            with listener.accept()[0] as conn:
                conn.settimeout(5)
                with conn.makefile("rb") as stream:
                    packet = json.loads(stream.readline())
                assert packet["op"] == "mcp" and packet["bridge"]
                assert packet["checkedRequest" if checked else "request"] == message
                if checked:
                    assert "request" not in packet
                if result is not None:
                    data = dict(id=message["id"], jsonrpc="2.0", result=result)
                    conn.sendall((json.dumps(dict(ok=True, data=data)) + "\n").encode())
            reply = future.result(timeout=6)
            assert not select([listener], [], [], 0)[0], "Unexpected extra request or replay"
            return reply

        try:
            yield exchange
        finally:
            path.unlink()


def check_contract_changes(home):
    with service(home) as info, stdio() as reference:
        version = info["version"]
        _, previous = handshake(reference)
        changed = previous["tools"]
        changed[0]["inputSchema"]["properties"]["retired"] = {"type": "string"}
    with stdio() as client:
        # The same release can contain another tool contract. Also exercise
        # a legacy server with no compatibility metadata.
        base = dict(protocolVersion=VERSION, serverInfo=dict(name="sqlpier", version=version), capabilities={})
        with fixture(home, client) as exchange:
            result = exchange(INIT, base)["result"]
            assert SERVICE not in result["_meta"] and HELPER in result["_meta"]
            exchange(TOOLS, {"tools": changed})
        with service(home):
            assert client(WRITE)["error"]["data"]["code"] == "tools_changed"
            assert client(TOOLS)["result"]["_meta"][SERVICE] == info["mcp"]
            assert "connections" in client(LIST)["result"]["structuredContent"]
        with fixture(home, client) as exchange:
            # Lose the reply after receipt. The helper must not repeat the write.
            failed = exchange(WRITE, None, checked=True)["result"]
            assert failed["isError"] and failed["structuredContent"]["code"] == "write_outcome_unknown"
            assert "Do not retry" in failed["structuredContent"]["hint"]
            for name in ["export_results", "kill_query"]:
                preview = frame("tools/call", name=name, arguments={"connection":"demo"})
                assert exchange(preview, None, checked=True)["error"]["data"]["code"] == "service_unavailable"
                packet = frame("tools/call", name=name, arguments={"connection":"demo", "confirmation":str(uuid.uuid4())})
                failed = exchange(packet, None, checked=True)["result"]
                assert failed["isError"] and failed["structuredContent"]["code"] == "operation_outcome_unknown"
            exchange(INIT, dict(base, _meta={SERVICE: dict(info["mcp"], protocolVersions=["retired"])},
                                protocolVersion="retired"))
        with service(home):
            assert client(LIST)["error"]["data"]["code"] == "reinitialize"
            handshake(client)
            assert "connections" in client(LIST)["result"]["structuredContent"]
    print("Same release with changed tools, explicit refresh, reconnect, one socket exchange and lost write reply OK")


def check_scoped_binary(home, previous):
    """An earlier bridge can refresh its tools. Its service cannot grant connection writes."""
    with stdio(previous) as old, stdio() as new:
        with service(home, previous) as old_info:
            assert old_info["scopedPermissions"] and not old_info.get("connectionWritePermissions")
            saved = rpc("save_locked", profile=dict(name="Locked", host="test.invalid", user="test"))
            pid = saved["id"]
            rejected("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[target(pid)])
            rpc("permissionsScoped", scope="read", confirmWrite=True, targets=[target(pid, write=["warehouse"])])
            for client in (old, new):
                handshake(client)
        with service(home) as info:
            assert info["connectionWritePermissions"]
            assert target(pid)["expectedWriteDatabases"] == ["warehouse"]
            for client in (old, new):
                assert client(LIST)["error"]["data"]["code"] == "tools_changed"
                client(TOOLS)
                assert client(LIST)["result"]["structuredContent"]["connections"][0]["writeDatabases"] == ["warehouse"]
            rpc("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[target(pid)])
            unsupported = subprocess.run([previous, "desktop-rpc"], env=ENV, input=b'{"op":"list"}',
                                         capture_output=True, timeout=4, check=True)
            reply = json.loads(unsupported.stdout)
            assert not reply["ok"] and "Update SQLPier" in reply["error"] and "撤销" in reply["error"]
            for client in (old, new):
                row = client(LIST)["result"]["structuredContent"]["connections"][0]
                assert row["writeAllDatabases"] and not row["readOnly"] and "writeDatabases" not in row
        with service(home, previous):
            assert target(pid)["expectedScope"] == "read" and not target(pid)["expectedWriteDatabases"]
            for client in (old, new):
                assert client(LIST)["error"]["data"]["code"] == "tools_changed"
                client(TOOLS)
                row = client(LIST)["result"]["structuredContent"]["connections"][0]
                assert row["readOnly"] and "writeAllDatabases" not in row and "writeDatabases" not in row
    print("Named grants preserved on upgrade, connection writes downgraded to reads, both bridges refreshed OK")


def check_previous_binary(home, previous):
    with stdio(previous) as old, stdio() as new:
        with service(home, previous):
            old_init, old_list = handshake(old)
            assert "_meta" not in old_init
            init, _ = handshake(new)
            assert HELPER in init["_meta"] and SERVICE not in init["_meta"]
            assert "connections" in new(LIST)["result"]["structuredContent"]
        with service(home) as info:
            init, read = handshake(old)
            assert SERVICE in init["_meta"] and HELPER not in init["_meta"]
            assert len(read["tools"]) == init["_meta"][SERVICE]["toolCount"]
            assert read["_meta"][SERVICE] == init["_meta"][SERVICE]
            assert "write_row" not in contracts(read)
            assert old(WRITE)["error"]["data"]["code"] == "bridge_incompatible"
            assert "connections" in old(LIST)["result"]["structuredContent"]
            updated = new(LIST)
            current = new(TOOLS)["result"]
            if contracts(old_list) != contracts(current):
                assert updated["error"]["data"]["code"] == "tools_changed"
            else:
                assert "result" in updated
            assert current["_meta"][SERVICE] == info["mcp"]
            assert "result" in new(LIST)
        with service(home, previous):
            assert new(WRITE)["error"]["data"]["code"] == "bridge_incompatible"
            handshake(new)
            assert "result" in new(LIST)
    print("Legacy and current binaries in both directions, including downgrade before dispatch OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--legacy", type=Path, help="Optional trusted, pre-diagnostics SQLPier helper")
    parser.add_argument("--scoped-only", type=Path, help="Optional trusted helper supporting only named write grants")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-compat-") as root:
        ENV.clear()
        ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root, PATH="/usr/bin:/bin", LANG="en_US.UTF-8")
        home = Path(root)
        retired_command(home)
        check_restarts(home)
        check_contract_changes(home)
    if args.legacy:
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-previous-") as root:
            ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root)
            check_previous_binary(Path(root), str(args.legacy.resolve(strict=True)))
    if args.scoped_only:
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-grant-") as root:
            ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root)
            check_scoped_binary(Path(root), str(args.scoped_only.resolve(strict=True)))
