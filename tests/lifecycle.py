"""Offline CLI, temporary service restart and local latency measurements."""
import json
import os
import pathlib
import secrets
import select
import socket
import statistics
import subprocess
import sys
import tempfile
import time

binary = pathlib.Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()


def cli(*args: str, data: str = ""):
    return subprocess.check_output([binary, *args], env=env, input=data, text=True, timeout=10).strip()


def rpc(op: str, **args):
    response = json.loads(cli("rpc", data=json.dumps(dict(op=op, **args))))
    assert response["ok"], op
    return response["data"]


def stop():
    assert json.loads(cli("stop"))
    for _ in range(150):
        if not (home / "pier.sock").exists():
            return
        time.sleep(.02)
    raise TimeoutError("The private service did not stop")


def latency(operation):
    samples = []
    for _ in range(25):
        start = time.perf_counter()
        operation()
        samples.append((time.perf_counter() - start) * 1000)
    return round(statistics.median(samples), 2)


def idle(pid: int):
    def measure():
        return subprocess.check_output(["ps", "-p", str(pid), "-o", "time=,rss="], text=True).split()
    before = measure()
    time.sleep(30)
    after = measure()
    assert rpc("ping")["pid"] == pid
    print("Idle 30s, cumulative CPU and RSS KiB", before, after)


with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-lifecycle-") as temp, socket.socket() as sentinel:
    sentinel.bind(("127.0.0.1",0))
    sentinel.listen()
    home = pathlib.Path(temp)
    env = dict(os.environ, SQLPIER_HOME=str(home))
    try:
        absent = home / "uninitialized"
        silent = subprocess.check_output([binary, "status"], env=dict(env, SQLPIER_HOME=str(absent)),
                                         text=True, timeout=10)
        assert json.loads(silent) == {"running":False} and not absent.exists()
        assert rpc("status") == {"running":False}
        assert json.loads(cli("status")) == {"running":False}
        assert not (home / "pier.sock").exists()
        start = time.perf_counter()
        first = json.loads(cli("ping"))
        print("CLI autostart ms", round((time.perf_counter() - start) * 1000, 2))
        assert first["version"] in cli("help")
        checked = json.loads(cli("status"))
        assert checked["running"] and checked["pid"] == first["pid"] and checked["presentation"]
        assert len(json.loads(cli("list"))) == 1
        assert json.loads(cli("query", "demo", data="SELECT 43"))["rows"] == [["43"]]
        raw = cli("rpc", data='{"op":"invalid-command"}')
        assert not json.loads(raw)["ok"]
        # Synthetic profiles on a private service only. Never attempt a network connection.
        secret = secrets.token_urlsafe(30)
        base = {"name":"local-fixture","user":"test","host":"127.0.0.1","port":sentinel.getsockname()[1],"remember":False}
        assert rpc("ping")["databaseFilter"] and rpc("ping")["transientRead"]
        scoped=rpc("save_locked",profile={**base,"database":"one","databases":["one","two","中文"]})
        assert scoped["database"]=="one" and scoped["databases"]==["one","two","中文"]
        for invalid in [["bad"],["one","one"],["one",""]]:
            result=cli("rpc",data=json.dumps(dict(op="save_locked",profile={**base,"database":"one","databases":invalid})))
            assert not json.loads(result)["ok"]
        rpc("remove",id=scoped["id"],revision=0)
        plain = rpc("save",profile=base,password=secret)
        secure = rpc("save",profile=dict(base,tls=True,readonly=True),password=secret)
        assert not plain["tls"] and not plain["readonly"] and secure["tls"]
        assert not json.loads(cli("rpc",data=json.dumps(dict(op="save",profile=base))))["ok"]
        copy=rpc("save_locked",profile={**base,"name":"Copy","mcp":True})
        assert copy["id"]!=plain["id"] and copy["locked"] and not copy["mcp"]
        listed={p["id"]:p for p in rpc("list")}
        assert listed[copy["id"]]["locked"] and not listed[plain["id"]]["locked"]
        for invalid in [dict(reuse=True),dict(password=""),dict(profile={**base,"remember":True})]:
            args=dict(op="save_locked",profile=base)
            assert not json.loads(cli("rpc",data=json.dumps({**args,**invalid})))["ok"]
        shown = rpc("presentation", id=copy["id"], revision=0, viewRevision=0, name="副本", mode="Auto")
        assert shown["locked"] and shown["viewRevision"] == 1 and not shown["remember"]
        rpc("remove",id=copy["id"],revision=copy["revision"],viewRevision=1)
        for replacement in [{"host":"localhost"},{"port":3321},{"user":"other"},{"tls":True},{"ssh":"alias"}]:
            request=dict(op="update",id=plain["id"],revision=0,reuse=True,profile={**base,**replacement})
            assert not json.loads(cli("rpc",data=json.dumps(request)))["ok"]
        assert not json.loads(cli("rpc",data=json.dumps(dict(op="update",id=plain["id"],revision=0,profile=base))))["ok"]
        updated=rpc("update",id=plain["id"],revision=0,profile=dict(base,name="edited"),reuse=True)
        assert updated["revision"]==1 and updated["id"]==plain["id"]
        secure=rpc("update",id=secure["id"],revision=0,reuse=True,profile={"name":"retained"})
        assert secure["tls"] and secure["host"]=="127.0.0.1" and secure["user"]=="test"
        shown = rpc("presentation",id=plain["id"],revision=1,viewRevision=0,name="Renamed",mode="Manual")
        assert not shown["locked"] and shown["revision"] == 1 and shown["viewRevision"] == 1
        assert secret not in (home / "connections.json").read_text()
        assert secret not in cli("list") + cli("audit")
        def permission_target(p):
            return dict(id=p["id"], revision=p["revision"], viewRevision=p["viewRevision"],
                        accessRevision=p["accessRevision"],expectedMCP=p["mcp"])
        initial = {p["id"]:p for p in rpc("list")}
        changed = rpc("permissions", enabled=True,
                      targets=[permission_target(initial[p]) for p in ("demo", plain["id"])])
        assert len(changed)==2 and rpc("status")["sharedCount"]==2
        assert rpc("status")["lockedSharedCount"] == 0
        stop()
        assert rpc("status") == {"running":False} and not (home / "pier.sock").exists()
        config=home/"connections.json"
        doc = json.loads(config.read_text())
        assert doc["format"] == "sqlpier.connections/1"
        assert all(not {"accessRevision", "mcp", "remember"} & row.keys() for row in doc["connections"])
        assert secret not in (home / "connection-state.json").read_text()
        second = rpc("ping")
        assert first["pid"] != second["pid"]
        records = {p["id"]:p for p in rpc("list")}
        kept = records[plain["id"]]
        assert second["sharedCount"]==2 and second["lockedSharedCount"]==1
        assert records[secure["id"]]["accessRevision"]==0
        assert kept["locked"] and kept["mcp"] and records["demo"]["mcp"]
        def tool(name, **args):
            frame=dict(jsonrpc="2.0",id=1,method="tools/call",params=dict(name=name,arguments=args))
            return json.loads(cli("mcp",data=json.dumps(frame)+"\n"))["result"]
        assert not tool("run_query",connection="demo",sql="SELECT 42")["isError"]
        assert tool("run_query",connection=plain["id"],sql="SELECT 42")["isError"]
        assert not select.select([sentinel], [], [], 0)[0], "Locked profile attempted a connection"
        rpc("permissions", enabled=False, targets=[permission_target(kept),permission_target(records["demo"])])
        assert rpc("status")["sharedCount"] == 0
        assert kept["viewRevision"] == 1 and kept["name"] == "Renamed" and kept["mode"] == "Manual"
        for saved in (plain,secure):
            p = records[saved["id"]]
            assert p["readonly"] == (p["id"]==secure["id"])
            assert p["locked"] and p["tls"] == saved["tls"]
            rpc("unlock",id=p["id"],revision=p["revision"],viewRevision=p["viewRevision"],password=secret)
            assert not next(item for item in rpc("list") if item["id"] == p["id"])["locked"]
            rpc("remove",id=p["id"],revision=p["revision"],viewRevision=p["viewRevision"])
        assert len(rpc("list")) == 1
        stop()
        third = rpc("ping")
        assert third["pid"] != second["pid"] and third["sharedCount"] == 0
        assert not rpc("list")[0]["mcp"] and tool("list_connections")["structuredContent"]["connections"]==[]
        print("CLI / private restarts, grants and revocations persist, locked credentials, TLS defaults, invalid op OK")
        if "--bench" in sys.argv:
            frame = json.dumps(dict(jsonrpc="2.0",id=10,method="ping")) + "\n"
            assert json.loads(cli("mcp",data=frame))["result"] == {}
            print("25 runs, median ms including process startup: CLI",latency(lambda:cli("ping")),
                  "MCP stdio",latency(lambda:cli("mcp",data=frame)))
            idle(third["pid"])
    finally:
        if (home / "pier.sock").exists():
            stop()
