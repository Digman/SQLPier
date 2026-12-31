"""Offline CLI, temporary service restart and local latency measurements."""
import fcntl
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
import uuid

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


def lifetime(request, accepted=True):
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(6)
    sock.connect(str(home / "pier.sock"))
    sock.sendall((json.dumps(request) + "\n").encode())
    with sock.makefile("rb") as stream:
        reply = json.loads(stream.readline())
    assert reply["ok"] is accepted, reply.get("error")
    return sock, reply.get("data")


def adopt(info):
    request = dict(op="desktopAttach", pid=info["pid"], instance=info["instance"], owner=os.getpid())
    for changes in (dict(owner=1), dict(pid=1), dict(instance=str(uuid.uuid4()))):
        lifetime(dict(request, **changes), False)[0].close()
    assert rpc("status")["mode"] == "cli"
    # Receiving the offer alone cannot hand off ownership or trigger cleanup.
    probe, offer = lifetime(request)
    assert offer["mode"] == "cli"
    probe.close()
    owner, offer = lifetime(request)
    assert offer["mode"] == "cli" and rpc("status")["desktopOwner"] is None
    owner.sendall(b"1")
    with owner.makefile("rb") as reader:
        response = json.loads(reader.readline())["data"]
    assert response["desktopOwner"] == os.getpid() and response["mode"] == "desktop"
    assert response["pid"] == info["pid"] and response["instance"] == info["instance"]
    lifetime(request, False)[0].close()
    return owner


def handoff():
    info = rpc("ping")
    assert info["mode"] == "cli" and info["build"] > 0 and info["lifecycleProtocol"] == 1
    assert 295 <= info["idleRemainingSeconds"] <= 300 and not info["mcpHttp"]["running"]
    assert json.loads(cli("status", "--format", "json"))["instance"] == info["instance"]
    assert "Idle exit in (s)" in cli("status", "--format", "table")
    assert "Mode" in cli("status", "--format", "markdown")
    assert json.loads(cli("mcp", data='{"jsonrpc":"2.0","id":1,"method":"ping"}\n'))["error"]["code"] == -32603
    assert not json.loads(cli("rpc", data='{"op":"configureMcpHttp","enabled":false}'))["ok"]
    demo = rpc("list")[0]
    binding, target = lifetime(dict(op="cli.2.open", id="demo", revision=demo["revision"],
                                    viewRevision=demo["viewRevision"]))
    tab = dict(id=target["workspace"], revision=demo["revision"], session="terminal",
               lease="", database="main", confirmed=True)

    def execute(sql):
        query = rpc("cli.2.start", **tab, sql=sql, requestID=str(uuid.uuid4()))
        tab["lease"] = query["lease"]
        completed(query)

    with binding:
        execute("BEGIN")
        active = rpc("status")
        assert active["cliClients"] == 1 and active["sessions"] == 1
        assert active["idleRemainingSeconds"] is None
        retire = dict(op="retireCli", pid=info["pid"], instance=info["instance"], build=info["build"]+1)
        assert not json.loads(cli("rpc", data=json.dumps(retire)))["ok"]
        with adopt(info) as owner:
            quit_request = dict(op="desktopQuit", pid=info["pid"], owner=os.getpid(), tabs=[], instance=info["instance"])
            assert not json.loads(cli("desktop-rpc", data=json.dumps(quit_request)))["ok"]
            assert not json.loads(cli("rpc", data=json.dumps(retire)))["ok"]
            execute("ROLLBACK")
            pending = rpc("cli.2.start", **tab, sql="SELECT 33", requestID=str(uuid.uuid4()))
            assert rpc("page", job=pending["job"], waitMs=1000, observed=0)["done"]
            assert not json.loads(cli("desktop-rpc", data=json.dumps(quit_request)))["ok"]
            assert rpc("page", job=pending["job"])["rows"] == [["33"]]
            rpc("release", job=pending["job"])
            command, hello = lifetime(dict(op="cli.2.channel", build=info["build"]))
            with command:
                assert hello["instance"] == info["instance"]
                assert not json.loads(cli("desktop-rpc", data=json.dumps(quit_request)))["ok"]
            for _ in range(40):
                if rpc("status")["cliClients"] == 1:
                    break
                time.sleep(.02)
            wrong = dict(quit_request, instance=str(uuid.uuid4()))
            assert not json.loads(cli("desktop-rpc", data=json.dumps(wrong)))["ok"]
            assert json.loads(cli("desktop-rpc", data=json.dumps(quit_request)))["data"]
            assert owner.recv(1) == b"1" and binding.recv(1) == b""
    assert rpc("status") == {"running": False}
    print("CLI ownership, transaction refusal, stale identity and idle terminal disconnect OK")


def shell_disconnect():
    from cli import terminal, exit_terminal
    with terminal("-c", "demo", env=dict(env, TERM="dumb")) as (master, shell, prompt):
        prompt()
        initial = rpc("status")
        with adopt(initial) as owner:
            assert rpc("desktopQuit", pid=initial["pid"], instance=initial["instance"], owner=os.getpid(), tabs=[])
            assert owner.recv(1) == b"1"
        assert b"disconnected" in prompt(b"\\s\n", b"disconnected > ")
        result = prompt(b"SELECT 1;\n", b"disconnected > ")
        assert b"Session lost" in result and b"outcome_unknown" not in result
        assert rpc("status") == {"running": False}
        assert b"demo/main" in prompt(b"\\c demo\n")
        assert rpc("status")["instance"] != initial["instance"]
        exit_terminal(master, shell)
    stop()
    print("Terminal reported disconnect without dispatching SQL. Explicit reconnect OK")


def startup_contention():
    # The previous listener has closed but its workers are still draining.
    for desktop in (False, True):
        args = ["desktop-serve"] if desktop else ["-c", "demo", "-e", "SELECT 42"]
        with (home / "service.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with subprocess.Popen([binary, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as child:
                time.sleep(.15)
                assert not (home / "pier.sock").exists() and child.poll() is None
                fcntl.flock(lock, fcntl.LOCK_UN)
                if desktop:
                    assert select.select([child.stdout], [], [], 5)[0] and child.stdout.read(1) == b"1"
                    assert rpc("status")["pid"] == child.pid
                    child.stdin.close()
                else:
                    assert json.loads(child.communicate(timeout=5)[0])["rows"] == [["42"]]
                    assert rpc("status")["mode"] == "cli"
                    stop()
                assert child.wait(timeout=5) == 0
            assert rpc("status") == {"running": False}
    print("First CLI and desktop starts both waited for the draining service lock")


def idle_exit():
    info = rpc("ping")
    start = time.monotonic()
    while time.monotonic() - start < 310:
        status = rpc("status")
        if not status["running"]:
            assert 298 <= time.monotonic() - start < 310
            assert not (home / "pier.sock").exists()
            print("Temporary CLI service exited after five minutes despite status and MCP probes")
            return
        assert status["instance"] == info["instance"]
        assert json.loads(cli("mcp", data='{"jsonrpc":"2.0","id":1,"method":"ping"}\n'))["error"]["code"] == -32603
        time.sleep(min(15, max(1, status["idleRemainingSeconds"])))
    raise TimeoutError("Temporary service did not stop")


def check_desktop_service(owner_lost=False):
    path = home / "pier.sock"
    child = subprocess.Popen([binary, "desktop-serve"], env=env,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    assert child.stdin is not None and child.stdout is not None
    try:
        assert select.select([child.stdout], [], [], 5)[0] and child.stdout.read(1) == b"1"
        owner = os.getpid()
        info = rpc("status")
        assert (info["pid"], info["desktopOwner"]) == (child.pid, owner)
        assert subprocess.check_output([binary, "desktop-serve"], input=b"", env=env,
                                       timeout=6) == b"0"
        assert rpc("status")["pid"] == child.pid
        slow_sql = ("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x "
                    "WHERE n<100000000) SELECT SUM(n) FROM x")
        if owner_lost:
            with socket.socket(socket.AF_UNIX) as idle, socket.socket(socket.AF_UNIX) as reader:
                idle.settimeout(5)
                idle.connect(str(path))
                idle.sendall(b'{"op":"desktopChannel"}\n')
                assert json.loads(idle.makefile("rb").readline())["ok"]
                rpc("start", id="demo", session="orphan", confirmed=True, sql=slow_sql)
                reader.connect(str(path))
                # Use a query accepted by the synchronous read-only path.
                read_sql = "SELECT count(*) FROM orders a CROSS JOIN orders b CROSS JOIN orders c"
                reader.sendall((json.dumps(dict(op="query", id="demo", sql=read_sql)) + "\n").encode())
                time.sleep(.1)
                assert not select.select([reader], [], [], 0)[0]
                assert rpc("status")["activeTasks"] >= 2
                child.stdin.close()
                assert child.wait(timeout=5) == 0
                assert not json.loads(reader.makefile("rb").readline())["ok"]
                assert idle.recv(1) == b""
        else:
            def finish(tabs, *, accepted=False, **changes):
                msg = dict(op="desktopQuit", owner=owner, pid=child.pid, tabs=tabs)
                msg.update(changes)
                response = json.loads(cli("desktop-rpc", data=json.dumps(msg)))
                assert response["ok"] is accepted
                if accepted:
                    assert response["data"] is True
                else:
                    assert rpc("status")["pid"] == child.pid

            finish([], owner=1)
            finish([], pid=1)
            tabs = []
            for sid in ("first", "second"):
                current = dict(id="demo", session=sid)
                query = rpc("start", **current, sql="BEGIN; SELECT 123", confirmed=True)
                tabs.append(dict(**current, lease=query["lease"]))
                completed(query)
            finish(tabs[:1])
            finish([tabs[0], dict(tabs[1], lease="stale")])
            finish([*tabs, tabs[0]])
            for tab in tabs:
                # No partial rollbacks after a refusal.
                completed(rpc("start", **tab, sql="ROLLBACK", confirmed=True))
            slow = rpc("start", **tabs[0], confirmed=True, sql=slow_sql)
            finish(tabs)
            rpc("cancel", job=slow["job"])
            completed(slow, cancelled=True)
            with socket.socket(socket.AF_UNIX) as partial:
                partial.connect(str(path))
                partial.sendall(b'{"op":')
                finish(tabs, accepted=True)
                assert child.wait(timeout=5) == 0
        assert child.wait(timeout=5) == 0
        assert not path.exists() and rpc("status") == {"running": False}
    finally:
        child.stdin.close()
        child.stdout.close()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.terminate()
            child.wait(timeout=5)


def completed(query, cancelled=False):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        page = rpc("page", job=query["job"], waitMs=200, observed=0)
        if page["done"]:
            assert bool(page["error"]) is cancelled
            rpc("release", job=query["job"])
            return
    raise TimeoutError("Test query did not finish")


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
        offline = dict(env, SQLPIER_HOME=str(absent))
        ping = dict(jsonrpc="2.0", id=10, method="ping")
        notify = dict(jsonrpc="2.0", method="notifications/initialized")
        frames = "".join(json.dumps(x) + "\n" for x in (notify, ping))
        reply = json.loads(subprocess.check_output(
            [binary, "mcp"], input=frames, text=True, env=offline, timeout=5))
        assert reply["id"] == 10 and reply["error"]["code"] == -32603 and not absent.exists()
        probe = subprocess.run([binary, "desktop-rpc"], input='{"op":"list"}', text=True,
                               capture_output=True, env=offline, timeout=5)
        assert probe.returncode != 0 and not absent.exists()
        handoff()
        shell_disconnect()
        startup_contention()
        if "--cli-idle" in sys.argv:
            idle_exit()
        check_desktop_service()
        check_desktop_service(owner_lost=True)
        print("Owner, pipe EOF, busy refusal, atomic lease validation and offline MCP OK")
        assert rpc("status") == {"running":False}
        assert json.loads(cli("status")) == {"running":False}
        assert not (home / "pier.sock").exists()
        start = time.perf_counter()
        first = json.loads(cli("ping"))
        assert first["desktopOwner"] is None
        borrowed = dict(op="desktopQuit", owner=os.getpid(), pid=first["pid"], tabs=[])
        assert not json.loads(cli("desktop-rpc", data=json.dumps(borrowed)))["ok"]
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
                        accessRevision=p["accessRevision"],expectedScope=p["mcpScope"])
        initial = {p["id"]:p for p in rpc("list")}
        changed = rpc("permissions", scope="read",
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
        owner = adopt(second)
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
        rpc("permissions", scope="off", targets=[permission_target(kept),permission_target(records["demo"])])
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
        owner.close()
        third = rpc("ping")
        owner = adopt(third)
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
