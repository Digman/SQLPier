"""Exercise stdio upgrades and disconnects with disposable service homes only."""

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

from integration import BIN, ENV, frame, rpc
from mcp_access import set_scope
from mcp_tools import stdio
from transport import stop_fixture

SERVICE = "io.github.digman.sqlpier/service"
HELPER = "io.github.digman.sqlpier/bridge"
VERSION = "2025-11-25"
INIT = frame("initialize", protocolVersion=VERSION, capabilities={}, clientInfo={"name": "fixture", "version": "1"})
READY = dict(jsonrpc="2.0", method="notifications/initialized")
TOOLS = frame("tools/list")
LIST = frame("tools/call", name="list_connections", arguments={})
WRITE = frame("tools/call", name="execute_sql", arguments={"connection": "demo"})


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


def check_bridge_counts(home):
    with service(home) as info:
        assert info["stdioBridges"] == 0
        with stdio() as first, stdio() as second:
            assert rpc("status")["stdioBridges"] == 0
            with ThreadPoolExecutor(max_workers=2) as pool:
                assert all(pool.map(handshake, [first, second]))
            assert rpc("ping")["stdioBridges"] == 2
            for _ in range(3):
                first(TOOLS)
            assert rpc("status")["stdioBridges"] == 2
        assert rpc("status")["stdioBridges"] == 0
    print("Stdio bridge count: only observed processes, concurrent launch, deduplication and exit OK")


def check_restarts(home):
    with stdio() as first, stdio() as second:
        first(READY)
        assert first(INIT)["error"]["data"]["code"] == "service_unavailable"
        assert rpc("status") == {"running": False} and not list(home.iterdir())
        with service(home) as info:
            assert info["stdioBridges"] == 0
            init, listing = handshake(first)
            assert rpc("status")["stdioBridges"] == 1
            handshake(second)
            assert rpc("status")["stdioBridges"] == 2
            assert "stdioBridges" not in init["_meta"][SERVICE]
            assert init["_meta"][SERVICE] == info["mcp"] == listing["_meta"][SERVICE]
            assert init["_meta"][HELPER] == info["mcpHelper"]
            assert info["mcp"]["toolCount"] == len(listing["tools"])
            assert init["serverInfo"]["version"] == info["version"]
            assert "execute_sql" in init["instructions"] and "execute_sql" in contracts(listing)
            assert first(dict(WRITE, id=None))["error"]["code"] == -32600
            assert first(LIST)["result"]["structuredContent"]["connections"] == []
            set_scope(rpc, "demo", "read")
            job = call(first, "start_query", statements=[dict(sql="SELECT 1"),dict(sql="SELECT 2")])["task"]
            assert call(second, "get_query", task=job)["code"] == "unknown_task"
            assert call(second, "cancel_query", task=job)["code"] == "unknown_task"
            assert "code" not in call(first, "get_query", task=job)
            set_scope(rpc, "demo", "off")
            assert call(first, "get_query", task=job)["code"] == "not_shared"
            assert call(second, "run_query", sql="SELECT 1")["code"] == "not_shared"
            set_scope(rpc, "demo", "read")
            assert call(first, "get_query", task=job)["code"] == "unknown_task"
            job = call(first, "start_query", sql="SELECT 2")["task"]
        assert first(LIST)["error"]["data"]["code"] == "service_unavailable"
        assert not (home / "pier.sock").exists()
        with service(home) as restarted:
            assert restarted["stdioBridges"] == 0
            assert call(first, "get_query", task=job)["code"] == "unknown_task"
            assert rpc("status")["stdioBridges"] == 1
            assert call(second, "run_query", sql="SELECT 3")["rows"] == [["3"]]
            assert rpc("status")["stdioBridges"] == 2
            with stdio() as third:
                handshake(third)
                assert rpc("status")["stdioBridges"] == 3
            assert rpc("status")["stdioBridges"] == 2
            assert call(first, "get_query_history")["queries"] == []
            # Only the current envelope and a real bridge ID may call the service.
            owner = uuid.uuid4().hex
            for fields in [dict(bridge=owner), dict(bridgeProtocol=2), dict(bridge="bad", bridgeProtocol=2),
                           dict(bridge=owner, bridgeProtocol=1, operationOutcomes=True)]:
                reply = rpc("mcp", request=WRITE, **fields)
                assert reply["error"]["data"]["code"] == "bridge_incompatible"
            legacy = dict(bridge=owner, bridgeProtocol=1, operationOutcomes=True)
            reply = rpc("mcp", checkedRequest=dict(WRITE, id="legacy"), **legacy)
            assert reply["id"] == "legacy" and reply["error"]["data"]["code"] == "bridge_incompatible"
            assert rpc("mcp", checkedRequest=READY, **legacy) is None
            assert first(frame("tools/call", name="write_row", arguments={}))["error"]["code"] == -32602
            for fields, code in [({"bridgeProtocol": 99}, "bridge_incompatible"),
                                 ({"negotiatedProtocol": "retired"}, "reinitialize"),
                                 ({"toolset": "old"}, "tools_changed")]:
                stale = dict(WRITE, params=dict(WRITE["params"], _meta=info["mcp"]))
                reply = rpc("mcp", bridge=owner, request=stale, **{"bridgeProtocol": 2, **fields})
                assert reply["error"]["data"]["code"] == code and reply["id"] == stale["id"]
                assert rpc("mcp", bridge=owner, request=READY, **{"bridgeProtocol": 2, **fields}) is None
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

        def exchange(message, result=None, *, reply=None):
            future = pool.submit(send, message)
            with listener.accept()[0] as conn:
                conn.settimeout(5)
                with conn.makefile("rb") as stream:
                    packet = json.loads(stream.readline())
                assert packet["op"] == "mcp" and packet["bridge"]
                assert packet["bridgeProtocol"] == 2
                if message["method"] == "initialize":
                    assert packet["request"] == message
                else:
                    assert "request" not in packet and packet["checkedRequest"] == message
                if result is not None:
                    reply = dict(id=message["id"], jsonrpc="2.0", result=result)
                if reply is not None:
                    conn.sendall((json.dumps(dict(ok=True, data=reply)) + "\n").encode())
            response = future.result(timeout=6)
            assert not select([listener], [], [], 0)[0], "Unexpected extra request or replay"
            return response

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
        base = dict(protocolVersion=VERSION, serverInfo=dict(name="sqlpier", version=version), capabilities={})
        with fixture(home, client) as exchange:
            assert exchange(INIT, base)["error"]["data"]["code"] == "bridge_incompatible"
            missing = dict(base, _meta={SERVICE: {"bridgeProtocol": 2}})
            assert exchange(INIT, missing)["error"]["data"]["code"] == "bridge_incompatible"
            stale = {SERVICE: dict(info["mcp"], toolset="old")}
            exchange(INIT, dict(base, _meta=stale))
            exchange(TOOLS, {"tools": changed, "_meta": stale})
        with service(home):
            assert client(WRITE)["error"]["data"]["code"] == "tools_changed"
            assert client(TOOLS)["result"]["_meta"][SERVICE] == info["mcp"]
            assert "connections" in client(LIST)["result"]["structuredContent"]
        with fixture(home, client) as exchange:
            # Lose the reply after receipt. The helper must not repeat the write.
            legacy = dict(jsonrpc="2.0", id=None, error={"code": -32600, "message": "Invalid request"})
            assert exchange(WRITE, reply=legacy)["error"]["data"]["code"] == "bridge_incompatible"
            for response in [None, dict(jsonrpc="2.0", id="wrong", result={}),
                             dict(jsonrpc="2.0", id=WRITE["id"])]:
                failed = exchange(WRITE, reply=response)["result"]
                assert failed["isError"] and failed["structuredContent"]["code"] == "write_outcome_unknown"
                assert "Do not retry" in failed["structuredContent"]["hint"]
            args = dict(connection="demo", database="main", statements=[dict(sql="UPDATE orders SET amount=0 WHERE id=1")])
            preview = frame("tools/call", name="execute_sql", arguments=args)
            assert exchange(preview, None)["error"]["data"]["code"] == "service_unavailable"
            batch = frame("tools/call", name="execute_sql", arguments=dict(args, confirmation=str(uuid.uuid4())))
            item = dict(index=1, status="executed", affectedRows=1, elapsedMs=1, warnings=0)
            committed = dict(transaction="committed", phase="commit", preview=False, database="main", elapsedMs=1,
                             statementCount=1, executedStatements=1, committedRows=1, results=[item])
            rolled = dict(transaction="rolled_back", code="write_failed", message="Failed", hint="Verify",
                          phase="execute", committedRows=0, preview=False, statementCount=1, executedStatements=1)

            def success(**changes):
                return dict(isError=False, structuredContent=dict(committed, **changes))

            def failure(data):
                return dict(isError=True, structuredContent=data)

            failed_item = dict(index=1, status="failed", code="write_failed")
            skipped = dict(index=1, status="not_executed")
            rejected = dict(transaction="not_started", phase="begin", code="write_failed",
                            message="Failed", hint="Verify", executedStatements=0, results=[skipped])
            for normal in (success(), failure(rejected), failure(rolled),
                           failure(dict(rolled, failedAt=1, results=[failed_item])),
                           failure(dict(rolled, phase="commit", results=[item]))):
                assert exchange(batch, normal)["result"] == normal
            changed = dict(jsonrpc="2.0", id=batch["id"], error=dict(code=-32003, message="Refresh", data=dict(code="tools_changed")))
            assert exchange(batch, reply=changed) == changed
            missing_target = success()
            content = missing_target["structuredContent"]
            assert isinstance(content, dict)
            del content["database"]
            for lost in (None, {}, dict(isError=False, structuredContent=dict(preview=False)),
                         missing_target, success(database=""), success(database="other"), failure(dict(rolled, database="other")),
                         success(failedAt=1), success(phase="rollback"), success(results=[failed_item]),
                         success(results=[dict(item, status="failed")]), success(results=[dict(item, status="not_executed")]),
                         success(results=[dict(item, code="write_failed")]), success(results=[dict(item, index=2)]),
                         success(results=[]), success(committedRows=2), success(executedStatements=0),
                         success(results=[dict(item, expectedAffectedRows=0)]), failure(dict(rolled, executedStatements=2)),
                         failure(dict(rejected, phase="commit")), failure(dict(rejected, results=[item])),
                         failure(dict(rolled, phase="rollback")), failure(dict(rolled, results=[skipped])),
                         failure(dict(rolled, phase="target", executedStatements=0, results=[item])),
                         failure(dict(code="write_failed")), failure(dict(rolled, committedRows=2)),
                         failure(dict(rolled, transaction="unknown")), failure(dict(rolled, transaction="committed")),
                         failure(dict(rolled, transaction="not_started")), failure(dict(rolled, code="write_outcome_unknown")),
                         dict(isError=False, structuredContent=dict(rolled, transaction="committed"))):
                failed = exchange(batch, lost)["result"]
                data = failed["structuredContent"]
                assert failed["isError"] and data["code"] == "write_outcome_unknown" and not data["retryable"]
                assert data["transaction"] == "unknown" and data["phase"] == "delivery" and "committedRows" not in data
            for malformed in ({}, dict(code=-32603, message="Unavailable"), dict(code=-32003, data=dict(code="wrong"))):
                failed = exchange(batch, reply=dict(changed, error=malformed))["result"]
                assert failed["isError"] and failed["structuredContent"]["phase"] == "delivery"
                assert failed["structuredContent"]["transaction"] == "unknown"
            for name in ["export_results", "kill_query"]:
                preview = frame("tools/call", name=name, arguments={"connection":"demo"})
                assert exchange(preview, None)["error"]["data"]["code"] == "service_unavailable"
                packet = frame("tools/call", name=name, arguments={"connection":"demo", "confirmation":str(uuid.uuid4())})
                failed = exchange(packet, None)["result"]
                assert failed["isError"] and failed["structuredContent"]["code"] == "operation_outcome_unknown"
            exchange(INIT, dict(base, _meta={SERVICE: dict(info["mcp"], protocolVersions=["retired"])},
                                protocolVersion="retired"))
        with service(home):
            assert client(LIST)["error"]["data"]["code"] == "reinitialize"
            handshake(client)
            assert "connections" in client(LIST)["result"]["structuredContent"]
    print("Same release with changed tools, explicit refresh, reconnect, one socket exchange and lost write reply OK")


def check_old_grants(home):
    with service(home):
        for name in ["all", "named"]:
            p = rpc("save_locked", profile=dict(name=name, host="test.invalid", user="fixture"))
            set_scope(rpc, p["id"], "read")
    snapshot = home / "connection-state.json"
    stored = json.loads(snapshot.read_text())
    stored["items"][1]["mcpWriteAll"] = True
    stored["items"][2]["mcpWriteDatabases"] = ["fixture"]
    snapshot.write_text(json.dumps(stored))
    with service(home), stdio() as client:
        handshake(client)
        rows = client(LIST)["result"]["structuredContent"]["connections"]
        assert len(rows) == 2 and all(r["scope"] == "read" and r["readOnly"] for r in rows)
        assert all(p["mcpScope"] == "read" for p in rpc("list")[1:])
    print("旧全库和指定库写入授权仅保留读取能力，未自动扩权")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-compat-") as root:
        ENV.clear()
        ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root, PATH="/usr/bin:/bin", LANG="en_US.UTF-8")
        home = Path(root)
        retired_command(home)
        check_restarts(home)
        check_bridge_counts(home)
        check_contract_changes(home)
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-grants-") as root:
        ENV.update(HOME=root, SQLPIER_HOME=root, TMPDIR=root)
        check_old_grants(Path(root))
