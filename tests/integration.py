"""Isolated SQLPier tests. No existing connections, user data or server mounts."""
import base64, concurrent.futures, contextlib, json, os, pathlib, secrets, socket
import subprocess, sys, tempfile, time

from mcp_access import access_target, current_target, set_scope

BIN = str(pathlib.Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve())
ENV = os.environ.copy()


def run(*args, data=None, env=None):
    return subprocess.check_output(args, input=data, text=True, env=env or ENV, timeout=160).strip()


def check_input_limits():
    # An oversized document must not act on a complete-looking JSON prefix.
    frame = 12 << 20
    status = b'{"op":"status"}'
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-input-") as home:
        env = dict(ENV, SQLPIER_HOME=home)
        for mode in ("rpc", "desktop-rpc"):
            valid = subprocess.check_output(
                [BIN, mode], input=status.ljust(frame), env=env, timeout=10)
            assert json.loads(valid)["data"]["running"] is False
            bad = subprocess.run(
                [BIN, mode], input=status.ljust(frame) + b"{}", capture_output=True, env=env, timeout=10)
            assert bad.returncode and not bad.stdout, mode
        try:
            for sql in (" ", "X" * ((8 << 20) + 1), "SELECT 1" + "\n" * (6 << 20)):
                bad = subprocess.run(
                    [BIN, "query", "demo"], input=sql.encode(), capture_output=True, env=env, timeout=10)
                assert bad.returncode and not bad.stdout
            for op in ("query", "start"):
                for sql in (" ", "X" * ((8 << 20) + 1)):
                    request = json.dumps(dict(op=op, id="demo", session="input", sql=sql))
                    reply = json.loads(run(BIN, "rpc", data=request, env=env))
                    assert reply["ok"] is False and reply["code"] == "error"
            assert not list(pathlib.Path(home).iterdir()), "Invalid input started a service"
        finally:
            if (pathlib.Path(home) / "pier.sock").exists():
                run(BIN, "stop", env=env)


def rpc(op, **fields):
    msg = json.loads(run(BIN, "rpc", data=json.dumps(dict(op=op, **fields))))
    assert msg["ok"], (op, msg.get("error"))
    return msg["data"]


def page(job, **options):
    for _ in range(1000):
        result = rpc("page", job=job, **options)
        if result["done"]:
            return result
        time.sleep(0.02)
    raise TimeoutError("SQLPier did not finish")


LEASES={}

def execute(pid, sql, sid="main", confirmed=False):
    key=(pid,sid)
    reply = rpc("start", id=pid, session=sid, sql=sql, confirmed=confirmed,lease=LEASES.get(key,""))
    LEASES[key]=reply["lease"]
    job=reply["job"]
    p = page(job)
    assert not p.get("error"), p.get("error")
    rpc("release",job=job)
    return p


def frame(method, **params):
    return {"jsonrpc":"2.0","id":7,"method":method,"params":params}


LOCAL_BRIDGE = secrets.token_hex(16)


def mcp(name, **args):
    r = frame("tools/call", name=name, arguments=args)
    return rpc("mcp",bridgeProtocol=2,bridge=LOCAL_BRIDGE,request=r)["result"]


def smoke():
    assert len(rpc("list")) == 1
    assert mcp("list_connections")["structuredContent"]["connections"] == []
    assert mcp("run_query",connection="demo",sql="SELECT 1")["isError"]
    set_scope(rpc, "demo", "read")
    requests = [frame("initialize",protocolVersion="2025-11-25"),
                {"jsonrpc":"2.0","method":"notifications/initialized"},
                frame("tools/list"),frame("tools/call", name="run_query",
                       arguments={"connection":"demo","sql":"SELECT count(*) FROM orders"})]
    lines=run(BIN,"mcp",data="".join(json.dumps(x)+"\n" for x in requests)).splitlines()
    assert len(lines)==3
    responses=[json.loads(x)["result"] for x in lines]
    assert responses[0]["serverInfo"]["name"]=="sqlpier"
    assert json.loads(responses[2]["content"][0]["text"])["rows"]==[["1250"]]
    for tool in responses[1]["tools"]:
        args={"connection":"demo","sql":"SELECT id, status FROM orders","table":"orders"}
        if tool["name"] not in ("list_connections","list_databases","list_tables","describe_table","show_create_table","list_indexes","sample_table","run_query","explain_query"):
            continue
        print("testing",tool["name"],flush=True)
        fields = {k:args[k] for k in tool["inputSchema"]["required"]}
        if tool["name"] == "run_query":
            assert mcp("run_query", **fields)["structuredContent"]["code"] == "invalid_arguments"
            fields["sql"] = args["sql"]
        r = mcp(tool["name"], **fields)
        assert not r["isError"],tool["name"]
    for sql in ["DELETE FROM orders","SELECT 1; SELECT 2","SELECT * FROM pragma_table_xinfo('orders')","SELECT load_extension('x')","ATTACH 'x' AS y"]:
        assert mcp("run_query",connection="demo",sql=sql)["isError"]
    for tool in ("run_query", "start_query"):
        for sql in ("SHOW PROCESSLIST", "SHOW FULL PROCESSLIST", "SHOW STATUS", "SHOW VARIABLES"):
            assert mcp(tool, connection="demo", sql=sql)["isError"]
        for kind in ("PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"):
            assert mcp(tool, connection="demo", sql=f"SHOW CREATE {kind} `main`.`test`")["isError"]
    assert json.loads(mcp("run_query",connection="demo",sql="SELECT * FROM orders")["content"][0]["text"])["truncated"]
    extended(responses[1]["tools"])
    set_scope(rpc, "demo", "off")
    assert mcp("list_tables",connection="demo")["isError"]
    print("MCP / stdio, grant, revoke, 31 tools, masking boundary and pagination checked")
    started_job=rpc("start", id="demo",session="sets",confirmed=True,sql="SELECT NULL,'';SELECT '甲;乙';")
    testjob=started_job["job"]
    first=page(testjob)
    assert first["sets"]==2 and first["rows"]==[[None,""]]
    assert page(testjob,set=1)["rows"]==[["甲;乙"]]
    rejected("stop")
    rpc("close",id="demo",session="sets",lease=started_job["lease"])
    assert rpc("query",id="demo",sql="SELECT name FROM pragma_table_info('orders')")["count"]==6
    assert rpc("query",id="demo",sql="SELECT name,hidden FROM pragma_table_xinfo('orders')")["count"]==6
    started_job=rpc("start",id="demo",session="stop",confirmed=True,sql="WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<100000000) SELECT SUM(n) FROM x")
    job=started_job["job"]
    rejected("stop")
    rejected("close",id="demo",session="stop",lease=started_job["lease"])
    rpc("cancel",job=job)
    assert page(job)["error"]
    rpc("close",id="demo",session="stop",lease=started_job["lease"])
    print("SQLite sample / multi-results, NULL, metadata, cancellation OK")


def rejected(op,**args):
    msg=json.loads(run(BIN,"rpc",data=json.dumps(dict(op=op,**args))))
    assert not msg["ok"],op
    return msg["error"]


def schema_document(pid="demo"):
    # Exercise the exact fixed SELECT from the desktop through the read policy
    # and transient page protocol. The helper has no schema-export endpoint.
    source = pathlib.Path(__file__).resolve().parents[1] / "macOS" / "Schema" / "SchemaDocument.swift"
    query = source.read_text().split("private struct Relation", 1)[0].split('"""')[1::2]
    assert len(query) == 2 and all("\\(" not in sql for sql in query)
    demo = pid == "demo"
    reply = rpc("start", id=pid, database="main" if demo else "sqlpier_ci",
                sql=query[0 if demo else 1].strip(), transient=True, confirmed=False)
    assert not reply["lease"]
    token = reply["job"]
    try:
        data = page(token, page=0, take=12)
        assert not data["error"] and not data["truncated"], data["error"]
        assert data["sets"] == 1 and len(data["columns"]) == 13
        assert data["nextPage"] == data["pages"] and data["count"] == len(data["rows"])
        if demo:
            assert data["count"] == 12
            assert {row[0] for row in data["rows"]} == {"customers", "orders", "sales"}
            assert all(row[7] == "NO" for row in data["rows"] if row[5] == "id")
            assert any(row[4] == "view" for row in data["rows"])
    finally:
        rpc("release", job=token)
    print("Schema directory / fixed read, metadata only, count and release OK")
    return data["rows"]


def query_profiler():
    info = rpc("ping")
    assert info.get("queryProfiler") and info.get("editorProfiler")
    scope = dict(id="demo", session="profile")
    def request(sql, **options):
        started = rpc("start", **scope, sql=sql, **options)
        scope["lease"] = started["lease"]
        token = started["job"]
        data = page(token, typed=True, includeAnalysis=True)
        assert "analysis" not in rpc("page", job=token, typed=True)
        assert "analysis" not in rpc("page", job=token, includeAnalysis=True)
        assert "analysis" not in rpc("page", job=token, typed=True, includeAnalysis=True, set=1)
        assert "analysis" not in rpc("page", job=token, typed=True, includeAnalysis=True, page=9999)
        if data.get("analysis") and data.get("rows"):
            for key in ("page", "set"):
                for value in (-1, 1.5, "1", None):
                    rejected("page", job=token, typed=True, includeAnalysis=True, **{key:value})
        again = rpc("page", job=token, typed=True, includeAnalysis=True)
        assert data == again
        rpc("release", job=token)
        rejected("page", job=token, typed=True, includeAnalysis=True)
        return data

    sql = "SELECT id,amount FROM orders ORDER BY amount DESC LIMIT 3"
    ordinary = request(sql)
    assert "analysis" not in ordinary
    for _ in range(2):
        data = request(sql, profileQuery=True)
        assert not data.get("error") and data["rows"] == ordinary["rows"]
        result = data["analysis"]
        assert result["engine"] == "sqlite" and result["firstMicros"] <= result["readMicros"]
        assert result["stages"] == [] and result["statement"] is None
        assert result["counters"]["Run"] == 1 and result["counters"]["Sort"] > 0
        assert result["counters"]["FullscanStep"] > 0 and result["counters"]["VmStep"] > 0
        assert len(result["plan"]["rows"]) >= 1 and not result["plan"]["clipped"]
        assert not result["interrupted"] and not data["transactionActive"]
    empty = request("SELECT id FROM orders WHERE 1=0", profileQuery=True)
    assert empty["rows"] == [] and empty["analysis"]["firstMicros"] is None
    assert "analysis" not in request("EXPLAIN QUERY PLAN SELECT 1", profileQuery=True)
    assert "analysis" not in request("SELECT 1; SELECT 2", confirmed=True, profileQuery=True)
    assert "analysis" not in request("SELECT 1", confirmed=True, profileQuery=True)
    interactive = dict(editorRun=True, confirmed=True, profileQuery=True)
    measured = request(sql, **interactive)
    assert measured["rows"] == ordinary["rows"] and "analysis" in measured
    assert "analysis" not in request("SELECT 1; SELECT 2", **interactive)
    assert "analysis" not in request("SELECT sqlite_version()", **dict(interactive,profileQuery=False))
    rejected("start",id="demo",transient=True,sql="SELECT 1",**interactive)
    rejected("start",**scope,sql="BEGIN",editorRun=True)
    assert request("BEGIN;", **interactive)["transactionActive"]
    assert request("/* batch */ SELECT 1; SELECT 2;", **interactive)["sets"] == 2
    assert not request("ROLLBACK;", **interactive)["transactionActive"]
    assert "analysis" not in request("SELECT * FROM unavailable", profileQuery=True)
    rejected("start", **scope, sql="SELECT 1; DELETE FROM orders", profileQuery=True)
    assert request("SELECT count(*) FROM orders")["rows"] == [["1250"]]
    rpc("close", **scope)
    transient = rpc("start", id="demo", sql="SELECT 1", transient=True, profileQuery=True)
    assert "analysis" not in page(transient["job"], typed=True, includeAnalysis=True)
    rpc("release", job=transient["job"])
    print("Profiler: SQLite counters, stable plan, empty/error, explicit opt-in and expiry OK")


def deferred_cells():
    if not rpc("ping").get("deferredCells"):
        raise RuntimeError("Missing desktop field streaming")
    long_text = "replace(hex(zeroblob(800000)), '00', '中文x')"
    statement = (f"SELECT {long_text} AS note, zeroblob(5300000) AS payload, "
                 "CAST(zeroblob(200000) AS TEXT) AS raw, NULL, '', 'base64:literal'; "
                 "SELECT zeroblob(131072)")
    scope = dict(id="demo", session="deferred")
    rejected("start", **scope, sql="SELECT 1", deferCells=True, transient=True)
    table = dict(id="demo", transient=True, confirmed=False, tableCells=True)
    rejected("start", sql="SELECT 1", **table)
    for invalid in (dict(confirmed=True), dict(lease="another"), dict(deferCells=True),
                    dict(editorRun=True), dict(transient=False, session="not-borrowed")):
        rejected("desktop.1.start", sql="SELECT 1", **{**table, **invalid})
    rejected("desktop.1.start", sql="DELETE FROM orders", **table)
    rejected("desktop.1.start", sql="PRAGMA database_list", **table)
    read = rpc("desktop.1.start", sql="SELECT replace(printf('%0800000d',0),'0','中文x'), "
               "CAST(printf('%05300000d',0) AS BLOB), NULL, ''", **table)
    assert read["lease"] == ""
    preview = page(read["job"], typed=True)
    assert not preview["error"] and preview["rows"] == [["", "", None, ""]]
    text, blob = preview["deferredCells"]
    assert text["kind"] == "text" and text["preview"] == "中文x" * 18 and text["bytes"] == 5600000
    assert blob == dict(row=0, column=1, kind="binary", bytes=5300000)
    cell = dict(job=read["job"], set=0, page=0, row=0, column=1, offset=5299997, length=8)
    assert base64.b64decode(rpc("cell", **cell)["data"]) == b"000"
    rpc("release", job=read["job"])
    rejected("cell", **cell)
    reply = rpc("start", **scope, sql=statement, confirmed=True, deferCells=True)
    scope["lease"] = reply["lease"]
    job = reply["job"]
    first = page(job, typed=True)
    assert first["done"] and not first["error"] and first["sets"] == 2
    assert first["rows"] == [["", "", "", None, "", "base64:literal"]]
    assert first["sqliteTypes"] == ["tbtntt"] and not first["binaryCells"]
    assert first["inlineLimit"] == 131072 and len(json.dumps(first)) < 1024
    expect = [("text", "中文x".encode()*800000), ("binary", bytes(5300000)),
              ("encodedText", bytes(200000))]
    assert len(first["deferredCells"]) == len(expect)
    for column, (kind, content) in enumerate(expect):
        item = first["deferredCells"][column]
        assert item == dict(row=0, column=column, bytes=len(content), kind=kind)
        offset = 0
        while offset < len(content):
            chunk = rpc("cell", job=job, set=0, page=0, row=0, column=column,
                        offset=offset, length=262144)
            data = base64.b64decode(chunk["data"], validate=True)
            assert chunk["offset"] == offset and chunk["bytes"] == len(content)
            assert data and data == content[offset:offset+262144]
            offset += len(data)

    reference = dict(job=job, set=0, page=0, row=0, column=1, offset=0, length=7)
    for key, value in (("set", 2), ("page", 1), ("row", 1), ("column", 3), ("offset", 5300000),
                       ("offset", -1), ("length", 0), ("length", 262145), ("offset", 2**64-1),
                       ("length", True), ("page", "0"), ("column", 1.5)):
        rejected("cell", **{**reference, key:value})
    rejected("cell", **{k:v for k,v in reference.items() if k != "set"})
    rejected("page", job=job)
    rejected("page", job=job, take=2, typed=True)
    second = page(job, set=1, typed=True)
    assert second["deferredCells"] == [dict(row=0,column=0,bytes=131072,kind="binary")]
    last = rpc("cell", **{**reference,"set":1,"column":0,"offset":131071})
    assert base64.b64decode(last["data"]) == bytes(1)
    rpc("release", job=job)
    rejected("cell", **reference)
    legacy = rpc("start", **scope, sql="SELECT zeroblob(3145728)", confirmed=True)
    assert "4 MiB" in page(legacy["job"])["error"]
    rpc("release", job=legacy["job"])
    current = rpc("start", **scope, sql="SELECT zeroblob(131071), zeroblob(131072)", deferCells=True, confirmed=True)
    small = page(current["job"], typed=True)
    assert small["binaryCells"] == [[0,0]] and small["deferredCells"][0]["column"] == 1
    rejected("cell", **{**reference, "job":current["job"], "column":0})
    rpc("close", **scope)
    rejected("cell", **{**reference, "job":current["job"]})
    print("Deferred fields: 11.1 MB, exact UTF-8, NUL text, BLOB, boundaries, release and legacy pages OK")


def synchronous_shutdown():
    # A local listener pauses the handshake; no database, password exchange or
    # service hooks are needed to observe the synchronous RPC in progress.
    with socket.socket() as listener, concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(4)
        profile = dict(name="Paused handshake", host="127.0.0.1",
                       port=listener.getsockname()[1], user="fixture")
        saved = rpc("save", profile=profile, password="")
        current = rpc("ping")["pid"]
        for operation in ["query", "test"]:
            options = dict(sql="SELECT 1") if operation == "query" else dict(profile={}, reuse=True)
            pending = pool.submit(rejected, operation, id=saved["id"], revision=0, **options)
            client, _ = listener.accept()
            with client:
                reply = json.loads(run(BIN, "rpc", data=json.dumps(dict(op="stop"))))
                assert not reply["ok"] and "后台仍在处理请求" in reply["error"]
                assert rpc("ping")["pid"] == current
            pending.result(timeout=8)
        rpc("remove", id=saved["id"], revision=0)
    print("Stop refused during synchronous read and connection test, same PID after disconnect OK")


def extended(tools):
    assert len(tools)==31
    def own(bridge,name,**args):
        r=frame("tools/call",name=name,arguments=dict(connection="demo",**args))
        return rpc("mcp",bridgeProtocol=2,bridge=bridge,request=r)["result"]
    def data(response):
        assert not response["isError"],response
        assert response["structuredContent"]==json.loads(response["content"][0]["text"])
        return response["structuredContent"]
    a,b=secrets.token_hex(16),secrets.token_hex(16)
    search=data(own(a,"search_schema",keyword="ord"))
    assert search["rows"]==[["orders","table"]],search
    assert not data(own(a,"compare_schema",table="orders",other_table="customers"))["equal"]
    assert data(own(a,"compare_schema",table="orders",other_table="orders"))["equal"]
    task=data(own(a,"start_query",sql="SELECT 1 AS api_key, 2 AS ok"))["task"]
    assert own(b,"get_query",task=task)["isError"]
    assert own(b,"cancel_query",task=task)["isError"]
    result={}
    for _ in range(60):
        result=data(own(a,"get_query",task=task))
        if result["done"]:break
        time.sleep(.02)
    assert result["rows"]==[["[redacted]","2"]]
    assert data(own(b,"get_query_history"))["queries"]==[]
    assert data(own(a,"get_query_history"))["queries"][0]["task"]==task
    assert "api_key" not in str(rpc("activity")) and task not in str(rpc("activity"))
    for source in ["pragma_table_xinfo", "`pragma_table_xinfo`"]:
        restricted=f"SELECT name FROM {source} WHERE arg='orders'"
        assert own(a,"run_query",sql=restricted)["isError"]
        request=own(a,"start_query",sql=restricted)
        if not request["isError"]:
            denied_task=data(request)["task"]
            for _ in range(60):
                denied=own(a,"get_query",task=denied_task)
                if denied["isError"]:break
                assert not data(denied)["done"]
                time.sleep(.02)
            else:
                raise AssertionError("Expected the denied task to fail")
    slow="SELECT count(*) FROM orders a CROSS JOIN orders b CROSS JOIN orders c"
    task=data(own(a,"start_query",sql=slow))["task"]
    assert data(own(a,"cancel_query",task=task))["stopRequested"]
    assert own(a,"get_query",task=task)["isError"]
    revoked=data(own(a,"start_query",sql=slow))["task"]
    set_scope(rpc, "demo", "off")
    assert own(a,"get_query_history")["isError"]
    current = current_target(rpc, "demo")
    rejected("permissions", scope="read", targets=[dict(current, accessRevision=0)])
    rpc("permissions", scope="read", targets=[current])
    assert own(a,"get_query",task=revoked)["isError"]
    assert data(own(a,"get_query_history"))["queries"]==[]
    request=json.dumps(frame("tools/call",name="run_query",arguments={"connection":"demo","sql":"SELECT 42"}))+"\n"
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        values=list(pool.map(lambda _:run(BIN,"mcp",data=request),range(3)))
        assert all(data(json.loads(v)["result"])["rows"]==[["42"]] for v in values)
    print("MCP asynchronous stop, revocation, task separation, three concurrent clients OK")


def batch_access():
    def read():
        return {p["id"]: p for p in rpc("list")}

    def visible():
        result = mcp("list_connections")
        assert not result["isError"]
        return {p["id"] for p in result["structuredContent"]["connections"]}

    assert rpc("ping")["batchPermissions"]
    assert not visible()
    local = pathlib.Path(ENV["SQLPIER_HOME"]) / "access.sqlite"
    local.touch(exist_ok=False)
    db = rpc("save", profile=dict(name="batch", sqlite=str(local), environment="Local",
                                  accessRevision=1000, mcp=True))
    skipped = rpc("save_locked", profile=dict(name="unrelated", user="offline"))
    assert db["accessRevision"] == 0 and not db["mcp"]
    before = read()
    a, b = access_target(before["demo"]), access_target(before[db["id"]])
    stored = pathlib.Path(ENV["SQLPIER_HOME"]) / "connection-state.json"
    original = stored.read_bytes()
    for bad in [[], [list(a.values())], [a,a], [a, b|{"id":"removed"}], [a, b|{"accessRevision":2}],
                [a,b|{"revision":1}], [a,b|{"viewRevision":1}], [a,b|{"expectedScope":"read"}],
                [a,b|{"name":"unexpected"}], [a,{"id":db["id"]}]]:
        rejected("permissions",scope="read",targets=bad)
    rejected("permissions",scope=1,targets=[a,b])
    assert stored.read_bytes() == original and read() == before and not visible()
    request = json.dumps(dict(op="permissions", scope="read", targets=[a,b]))
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(lambda _:json.loads(run(BIN,"rpc",data=request)),range(2)))
    assert sorted(r["ok"] for r in replies)==[False,True]
    changes = next(r["data"] for r in replies if r["ok"])
    shared = read()
    assert shared[skipped["id"]] == before[skipped["id"]]
    assert changes == [dict(id=p["id"],mcp=True,mcpScope="read",accessRevision=p["accessRevision"]+1) for p in (a,b)]
    assert rpc("ping")["sharedCount"]==2 and visible()=={"demo",db["id"]}
    assert not mcp("run_query",connection=db["id"],sql="SELECT 42")["isError"]
    assert mcp("run_query",connection=db["id"],sql="DELETE FROM anything")["isError"]
    query = "SELECT count(*) FROM orders a CROSS JOIN orders b CROSS JOIN orders c"
    active = mcp("start_query",connection="demo",sql=query)
    task = json.loads(active["content"][0]["text"])["task"]
    revoked = rpc("permissions",scope="off",targets=[access_target(shared[p["id"]]) for p in (a,b)])
    assert all(not item["mcp"] for item in revoked) and not visible()
    assert mcp("get_query",connection="demo",task=task)["isError"]
    rejected("permissions",scope="read",targets=[a,b])
    after = read()
    assert not any(p["mcp"] for p in after.values())
    current = current_target(rpc, "demo")
    rejected("permissions", scope="read", targets=[dict(current, accessRevision=0)])
    rpc("permissions", scope="read", targets=[current])
    assert mcp("get_query",connection="demo",task=task)["isError"]
    set_scope(rpc, "demo", "off")
    assert read()["demo"]["accessRevision"] == a["accessRevision"] + 4
    for p in [db,skipped]:
        rpc("remove", id=p["id"], revision=0)
    print("Batch MCP grant/revoke: all-or-nothing, malformed targets, stale ABA, concurrent change, isolation and task revocation OK")


def catalog_pages():
    # A catalog query must never reuse a transaction, even if the same session
    # string is supplied by an older desktop.
    db=execute("demo","SELECT 1",sid="catalog_admin")
    assert db["rows"]==[["1"]]
    request=dict(id="demo",session="catalog_admin",transient=True,sql="SELECT id FROM orders ORDER BY id")
    rejected("start",**request,lease=LEASES[("demo","catalog_admin")])
    rejected("start",**request,confirmed=True)
    rejected("start",**{**request,"sql":"DELETE FROM orders"})
    rejected("start",**request,revision=87)
    ticket=rpc("start",**request)
    assert ticket["lease"]==""
    job=ticket["job"]
    first=page(job,take=1)
    assert 0<len(first["rows"])<=250 and first["nextPage"]==1
    rejected("page",job=job,take=17)
    rejected("page",job=job,take=-1)
    rows=first["rows"]
    cursor=first["nextPage"]
    while cursor<first["pages"]:
        block=rpc("page",job=job,page=cursor,take=3)
        assert cursor<block["nextPage"]<=cursor+3
        rows+=block["rows"]
        cursor=block["nextPage"]
    assert [int(row[0]) for row in rows]==list(range(10241,11491))
    rpc("release",job=job)
    rejected("page",job=job)
    assert execute("demo","SELECT 2",sid="catalog_admin")["rows"]==[["2"]]
    rpc("close",id="demo",session="catalog_admin",lease=LEASES.pop(("demo","catalog_admin")))
    print("Read-only transient query, multi-page publication, lease isolation, release OK")


def presentation():
    file = pathlib.Path(ENV["SQLPIER_HOME"]) / "rename.sqlite"
    file.touch(exist_ok=False)
    source = dict(name="work",sqlite=str(file),readonly=False,environment="Local")
    saved = rpc("save",profile={**source,"viewRevision":500})
    pid = saved["id"]
    assert saved["viewRevision"] == 0
    set_scope(rpc, pid, "read")
    execute(pid,"BEGIN",confirmed=True)
    assert execute(pid,"SELECT 1")["rows"] == [["1"]]
    lease = LEASES[pid,"main"]
    change = dict(id=pid,name="renamed",revision=0,viewRevision=0,mode="Manual",
                  environment="Production")
    for invalid in [dict(host="elsewhere"),dict(profile=source),dict(readonly=True),
                    dict(mcp=False),dict(password=""),dict(name="  "),dict(mode="Invalid"),
                    dict(id="demo"),dict(revision=42),dict(viewRevision=-1),
                    dict(environment="Production", readonly=False), dict(environment="invalid")]:
        rejected("presentation",**{**change,**invalid})
    def compete():
        return json.loads(run(BIN,"rpc",data=json.dumps(dict(op="presentation",**change))))
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        winners = [r["data"] for r in pool.map(lambda _: compete(),range(2)) if r["ok"]]
    assert len(winners)==1
    shown = winners[0]
    assert (shown["revision"],shown["viewRevision"],shown["mode"],shown["name"])==(0,1,"Manual","renamed")
    assert shown["mcp"] and not shown["locked"] and not shown["readonly"]
    assert shown["environment"] == "Production"
    assert any(p["id"]==pid and p["name"]=="renamed" for p in mcp("list_connections")["structuredContent"]["connections"])
    assert execute(pid,"SELECT 2")["rows"] == [["2"]] and LEASES[pid,"main"] == lease
    rejected("update",id=pid,revision=0,viewRevision=1,expectedMCP=True,profile=source)
    execute(pid,"ROLLBACK",confirmed=True)
    rpc("close",id=pid,session="main",lease=LEASES.pop((pid,"main")))
    rejected("remove",id=pid,revision=0)
    rejected("permissions", scope="off", targets=[dict(access_target(shown), viewRevision=0)])
    set_scope(rpc, pid, "off")
    rejected("test",id=pid,revision=0,viewRevision=0,profile=source)
    rejected("update",id=pid,revision=0,profile=source)
    full = rpc("update",id=pid,revision=0,viewRevision=1,profile={**source,"viewRevision":300})
    assert full["viewRevision"]==1 and full["revision"]==1 and not full["mcp"]
    rpc("remove",id=pid,revision=1,viewRevision=1)
    print("Presentation-only edit preserves open transaction, lease and MCP. Stale and concurrent forms rejected OK")


def live_connections():
    from workspace_connections import bind

    home = pathlib.Path(ENV["SQLPIER_HOME"])
    first, second = home / "active.sqlite", home / "other.sqlite"
    for f in (first, second):
        f.touch(exist_ok=False)
    profile = dict(name="live", sqlite=str(first), environment="Local", readonly=False)
    saved = rpc("save", profile=profile)
    pid = saved["id"]
    production = dict(profile, environment="Production", readonly=True)
    change = dict(id=pid, revision=0, viewRevision=0, expectedMCP=True, accessRevision=1,
                  profile=production)

    # These requests used to be valid. Neither may change the library or grant/revoke access.
    state = home / "connection-state.json"
    before = state.read_bytes()
    assert rejected("permission", id=pid, revision=0, enabled=True) == "未知动作"
    assert state.read_bytes() == before
    set_scope(rpc, pid, "read")
    before = state.read_bytes()
    assert rejected("permission", id=pid, enabled=False) == "未知动作"
    assert rejected("reconnect", **change, tabs=[]) == "未知动作"
    assert state.read_bytes() == before
    rpc("test", id=pid, revision=0, viewRevision=0, profile=production)
    for bad in (dict(expectedMCP=False), dict(accessRevision=0), dict(viewRevision=1),
                dict(profile=dict(production, readonly="false")),
                dict(profile=dict(production, sqlite=str(home / "missing.sqlite")))):
        rejected("update", **{**change, **bad})
    current = next(row for row in rpc("list") if row["id"] == pid)
    assert current["revision"] == 0 and current["mcp"]

    other = rpc("start", id="demo", session="unrelated", sql="SELECT 6")
    assert page(other["job"])["rows"] == [["6"]]
    with bind(home, saved) as old:
        execute(old, "SELECT 2", "one")
        execute(old, "BEGIN", "two", True)
        tabs = [dict(id=old, session=n, lease=LEASES[old, n]) for n in ("one", "two")]
        updated = rpc("update", **change)
        assert updated["revision"] == 1 and updated["readonly"] and not updated["mcp"]
        assert updated["id"] == pid and updated["environment"] == "Production"
        with bind(home, updated) as new:
            review = dict(id=old, target=new, tabs=tabs)
            rejected("checkReconnect", **review)
            assert rpc("checkReconnect", id=old, target=new, tabs=tabs[:1])
            execute(old, "ROLLBACK", "two", True)
            for bad in (tabs + [tabs[0]], [dict(tabs[0], id=new)],
                        [dict(tabs[0], session="missing")], [dict(tabs[0], lease="stale")]):
                rejected("checkReconnect", id=old, target=new, tabs=bad)
            pending = rpc("start", **tabs[0], sql="WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL "
                          "SELECT n+1 FROM x WHERE n<100000000) SELECT SUM(n) FROM x", confirmed=True)
            rejected("checkReconnect", **review)
            rpc("cancel", job=pending["job"])
            assert page(pending["job"])["error"]
            assert rpc("checkReconnect", **review)
            for tab in tabs:
                rpc("close", **tab)
                LEASES.pop((old, tab["session"]))
                rejected("start", **tab, sql="SELECT 1")
            rejected("page", job=pending["job"])
            rejected("start", id=new, session="fresh", revision=1, confirmed=True, sql="BEGIN")
            live = rpc("start", id=new, session="fresh", revision=1, sql="SELECT 7")
            assert page(live["job"])["rows"] == [["7"]]
    visible = rpc("presentation", id=pid, revision=1, viewRevision=0, name="label",
                  mode="Manual", environment="Development")
    assert visible["readonly"] and visible["viewRevision"] == 1
    visible = rpc("presentation", id=pid, revision=1, viewRevision=1, name="label",
                  mode="Manual", environment="Production")
    assert visible["readonly"] and visible["environment"] == "Production"
    move = dict(change, revision=1, viewRevision=2, expectedMCP=False, accessRevision=updated["accessRevision"],
                profile=dict(profile, sqlite=str(second)))
    reply = rpc("update", **move)
    assert reply["id"] == pid and reply["revision"] == 2 and not reply["readonly"]
    assert pathlib.Path(reply["sqlite"]).samefile(second)
    assert page(other["job"])["rows"] == [["6"]]
    rpc("close", id="demo", session="unrelated", lease=other["lease"])
    rpc("remove", id=pid, revision=2, viewRevision=2)
    print("Live profile reconnect: transaction, running query, stale edit, MCP and target isolation OK")


def local_file():
    catalog_pages()
    presentation()
    live_connections()
    f=pathlib.Path(ENV["SQLPIER_HOME"])/"empty.sqlite"
    f.touch(exist_ok=False)
    p=dict(name="temporary",sqlite=str(f),readonly=True,environment="Local")
    rpc("test",profile=p)
    saved=rpc("save",profile=p)
    pid=saved["id"]
    flow=rpc("start",id=pid,transient=True,revision=0,sql=(
        "WITH RECURSIVE n AS (SELECT 1 AS x UNION ALL SELECT x+1 FROM n WHERE x<90000000) SELECT x FROM n"))
    token=flow["job"]
    for _ in range(100):
        progress=rpc("page",job=token,page=0,take=3)
        if progress.get("rows"):break
        time.sleep(.02)
    else:
        raise AssertionError("The first page did not arrive")
    assert not progress["done"] and progress["rows"][0]==["1"]
    for _ in range(100):
        following=rpc("page",job=token,page=progress["nextPage"],take=2)
        assert not following.get("error")
        if following.get("rows"):break
        assert following["nextPage"]==progress["nextPage"] and not following["done"]
        time.sleep(.02)
    else:
        raise AssertionError("The next page did not arrive")
    assert following["rows"] and int(following["rows"][0][0])==len(progress["rows"])+1
    rejected("update",id=pid,revision=0,profile=p)
    rejected("remove",id=pid,revision=0)
    rpc("cancel",job=token)
    assert page(token)["error"]
    rpc("release",job=token)
    print("Live first page, consecutive cursor, blocked change during read, cancel and release OK")
    assert execute(pid,"SELECT 1, NULL, ''")["rows"]==[["1",None,""]]
    rejected("start",id=pid,session="main",sql="SELECT 2",lease="wrong")
    rejected("remove",id=pid)
    rejected("update",id=pid,revision=0,profile=p)
    rejected("start",id=pid,session="other",confirmed=True,sql="CREATE TABLE blocked(x int)")
    rejected("start",id=pid,session="other",confirmed=True,editorRun=True,profileQuery=True,sql="CREATE TABLE blocked(x int)")
    rejected("start",id=pid,session="other",sql="ATTACH ':memory:' AS blocked")
    rejected("close",id=pid,session="main")
    old=LEASES.pop((pid,"main"))
    rpc("close",id=pid,session="main",lease=old)
    assert execute(pid,"SELECT 42")["rows"]==[["42"]]
    rejected("close",id=pid,session="main",lease=old)
    assert execute(pid,"SELECT 8")["rows"]==[["8"]]
    rpc("close",id=pid,session="main",lease=LEASES[(pid,"main")])
    rejected("start",id=pid,session="main",sql="SELECT 2",lease=LEASES[(pid,"main")])
    set_scope(rpc, pid, "read")
    rejected("update",id=pid,revision=0,profile=p)
    rejected("update",id=pid,revision=0,expectedMCP=False,profile=p)
    assert next(q for q in rpc("list") if q["id"]==pid)["mcp"]
    changed=rpc("update",id=pid,revision=0,expectedMCP=True,profile=dict(p,name="updated"))
    assert changed["id"]==pid and changed["revision"]==1 and not changed["mcp"]
    rejected("update",id=pid,revision=0,profile=p)
    rejected("start",id=pid,session="new",sql="SELECT 1",revision=0)
    rejected("update",id="demo",revision=0,profile=p)
    rejected("test",id=pid,revision=0,profile=p,password="")
    rejected("permissions", scope="read", targets=[dict(access_target(changed), revision=0)])
    rejected("query",id=pid,revision=0,sql="SELECT 1")
    rejected("remove",id=pid,revision=0)
    rpc("remove",id=pid,revision=1)
    assert f.stat().st_size==0
    assert execute("demo","SELECT X'4142',X'00ff','AB'",sid="types",confirmed=True)["rows"]==[["base64:QUI=","base64:AP8=","AB"]]
    typed=rpc("start",id="demo",session="types",lease=LEASES[("demo","types")],
              sql="SELECT X'4142', 'base64:QUI=', NULL, X'' UNION ALL SELECT 'txt', X'0080', 'NULL', ''",confirmed=True)
    token=typed["job"]
    raw = page(token)
    data = page(token,typed=True)
    assert raw["rows"]==data["rows"] and "binaryCells" not in raw
    assert data["rows"][0]==["base64:QUI=","base64:QUI=",None,"base64:"]
    assert data["binaryCells"]==[[0,0],[0,3],[1,1]]
    assert data["sqliteTypes"]==["btnb","tbtt"] and "sqliteTypes" not in raw
    rpc("release",job=token)
    token=rpc("start",id="demo",session="types",lease=LEASES[("demo","types")],
              sql="SELECT 1,'1',1.0,CAST(X'610062' AS TEXT),X'610062',NULL,9223372036854775807",confirmed=True)["job"]
    data=page(token,typed=True)
    assert data["sqliteTypes"]==["itrtbni"] and data["binaryCells"]==[[0,3],[0,4]]
    assert data["rows"]==[["1","1","1","base64:YQBi","base64:YQBi",None,"9223372036854775807"]]
    assert "sqliteTypes" not in page(token,take=2)
    rpc("release",job=token)
    rpc("close",id="demo",session="types",lease=LEASES[("demo","types")])
    rejected("test",profile={"user":"test","name":"test","ssh":"-ignored","tls":False})
    rejected("test",profile={"user":"test","name":"test","ssh":"test","tls":True})
    rejected("test",profile={"user":"test","name":"test","ca":"unused","tls":False})
    production = {**p, "environment": "Production"}
    del production["readonly"]
    ro = rpc("save", profile=production)
    assert ro["readonly"] and not ro["mcp"]
    writable = dict(production, readonly=False)
    rpc("test", profile=writable)
    rw = rpc("update", id=ro["id"], revision=0, profile=writable)
    assert not rw["readonly"] and rw["environment"] == "Production" and not rw["mcp"]
    rpc("remove", id=ro["id"], revision=rw["revision"])
    print("Local SQLite file / no writes, delete while open, stale lease, BLOB round trip, invalid access and TLS/SSH combinations OK")


def local_docker():
    # Pin all calls, including cleanup, to the same local socket. A remote
    # daemon's loopback port would address an unrelated service on this Mac.
    endpoint = ENV.get("DOCKER_HOST")
    if not endpoint or ENV.get("DOCKER_CONTEXT"):
        endpoint = run("docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}")
    if not endpoint.startswith("unix:///") or not pathlib.Path(endpoint[7:]).is_socket():
        raise ValueError("The isolated engine tests require a local Docker socket")
    env = {k:v for k,v in ENV.items() if k not in (
        "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH")}

    def docker(*args, secrets_env=None):
        return run("docker", "--host", endpoint, *args, env=dict(env, **(secrets_env or {})))
    return docker


@contextlib.contextmanager
def isolated_server(name, image, *, object_fixtures=False, copy_fixtures=False, process_fixtures=False):
    if not __debug__:
        raise ValueError("Engine checks require assertions")
    docker = local_docker()
    versions = {"mariadb:10.11": "10.11.", "mysql:8.4": "8.4."}
    version = versions[image]
    token = secrets.token_hex(16)
    secret = secrets.token_urlsafe(32)
    root_secret = secrets.token_urlsafe(36)
    label = "sqlpier.run=" + token
    image_id = docker("image", "inspect", image, "--format", "{{.Id}}")
    assert image_id.startswith("sha256:") and len(image_id) == 71
    def verify(cid):
        assert len(cid) == 64 and all(c in "0123456789abcdef" for c in cid)
        seen = docker("inspect", "--type", "container", "--format",
                      '{{.Id}} {{.Image}} {{.Name}} {{index .Config.Labels "sqlpier.run"}}', cid)
        assert seen == f"{cid} {image_id} /{name} {token}"

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-container-") as temp:
        cidfile = pathlib.Path(temp, "instance")
        try:
            cid = docker("run", "--rm", "-d", "--cidfile", str(cidfile), "--name", name,
                         "--hostname", name, "--label", label, "--tmpfs", "/var/lib/mysql:rw,size=1024m",
                         "-p", "127.0.0.1::3306", "-e", "MYSQL_ROOT_PASSWORD", "-e", "MYSQL_DATABASE=sqlpier_ci",
                         "-e", "MYSQL_USER=pier", "-e", "MYSQL_PASSWORD", image_id,
                         *(["--skip-log-bin"] if object_fixtures else []),
                         *(["--performance-schema=ON"] if process_fixtures else []),
                         secrets_env=dict(MYSQL_ROOT_PASSWORD=root_secret, MYSQL_PASSWORD=secret))
            assert cid == cidfile.read_text().strip()
            verify(cid)
            mapping = docker("port", cid, "3306/tcp")
            assert mapping.startswith("127.0.0.1:") and mapping.count(":") == 1
            port = int(mapping.split(":")[1])
            profile = dict(name=name, host="127.0.0.1", port=port, database="sqlpier_ci", user="pier",
                           tls=False, readonly=False, remember=False)
            for _ in range(90):
                try:
                    rpc("test", profile=profile, password=secret)
                    break
                except AssertionError:
                    time.sleep(1)
            else:
                raise RuntimeError(name+" did not become available")
            verify(cid)
            pid = rpc("save", profile=profile, password=secret)["id"]
            assert secret not in (pathlib.Path(ENV["SQLPIER_HOME"])/"connections.json").read_text()
            ident = execute(pid, "SELECT @@hostname,@@port,DATABASE(),CURRENT_USER(),VERSION()", confirmed=True)["rows"][0]
            assert ident[:3] == [name, "3306", "sqlpier_ci"] and ident[3].split("@")[0] == "pier"
            assert ident[4].startswith(version) and ("mariadb" in ident[4].lower()) == image.startswith("mariadb:")
            print(name, cid[:12], image_id, "127.0.0.1", port, "->", ident, flush=True)
            verify(cid)
            if process_fixtures:
                client = "mariadb" if image.startswith("mariadb:") else "mysql"
                docker("exec", "-e", "MYSQL_PWD", cid, client, "-uroot", "-e",
                       "GRANT SELECT ON performance_schema.threads TO 'pier'@'%';"
                       "GRANT SELECT ON performance_schema.events_statements_current TO 'pier'@'%';"
                       "UPDATE performance_schema.setup_consumers SET ENABLED='YES' "
                       "WHERE NAME IN ('global_instrumentation','thread_instrumentation','events_statements_current');",
                       secrets_env=dict(MYSQL_PWD=root_secret))
            if copy_fixtures:
                # Only inside the identity-checked tmpfs fixture. The desktop
                # continues to use the generated non-root test account.
                client = "mariadb" if image.startswith("mariadb:") else "mysql"
                docker("exec", "-e", "MYSQL_PWD", cid, client, "-uroot", "-e",
                       "GRANT ALL ON sqlpiercopy.* TO 'pier'@'%';",
                       secrets_env=dict(MYSQL_PWD=root_secret))
            yield pid
        finally:
            # A timeout during "run" can still leave a container behind. Only
            # stop this run's exact ID after rechecking the image, name and nonce.
            def remaining():
                return docker("ps", "-aq", "--no-trunc", "--filter", "label="+label).splitlines()
            found = remaining()
            if found:
                assert len(found) == 1
                current = found[0]
                if cidfile.exists():
                    assert cidfile.read_text().strip() in ("", current)
                verify(current)
                state = docker("inspect", "--type", "container", "--format", "{{.State.Status}}", current)
                if state == "created":
                    # Interrupted between create and start. Such a container
                    # never exits and --rm cannot be triggered by docker stop.
                    verify(current)
                    docker("rm", current)
                elif state not in {"removing", "exited"}:
                    docker("stop", "--time", "15", current)
                for _ in range(50):
                    if not remaining():
                        break
                    time.sleep(.1)
                else:
                    raise RuntimeError("Container cleanup incomplete: " + current)
                print(name, current[:12], "reclaimed", flush=True)


def exercise_schema(pid):
    """Only called with an identity-checked disposable --engines connection."""
    def change(statement):
        return execute(pid, statement, confirmed=True)

    schema = "sqlpier_ci"
    change("""CREATE TABLE pier_region (
                id INT NOT NULL PRIMARY KEY, name VARCHAR(32) NOT NULL
              ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci""")
    change("""CREATE TABLE pier_order (
                id INT NOT NULL AUTO_INCREMENT PRIMARY KEY,
                region_id INT NOT NULL, note VARCHAR(40) NULL,
                CONSTRAINT fk_region FOREIGN KEY (region_id) REFERENCES pier_region(id)
              ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci""")
    change("""ALTER TABLE pier_order MODIFY COLUMN note VARCHAR(96) NOT NULL
              DEFAULT '' COMMENT 'note' AFTER id""")
    change("CREATE UNIQUE INDEX uq_note ON pier_order (region_id, note(24))")
    change("INSERT INTO pier_region VALUES (1,'East')")
    change("INSERT INTO pier_order (region_id,note) VALUES (1,'汉字'),(1,'second')")
    change("CREATE VIEW pier_items AS SELECT id,note FROM pier_order")
    change("CREATE TABLE pier_copy LIKE pier_order")
    change("INSERT INTO pier_copy SELECT * FROM pier_order")
    columns = change("SHOW FULL COLUMNS FROM pier_order")["rows"]
    assert [r[0] for r in columns] == ["id", "note", "region_id"]
    assert columns[1][1:4] == ["varchar(96)", "utf8mb4_unicode_ci", "NO"]
    assert columns[1][5] == "" and columns[1][8] == "note"
    indexes = [row for row in change("SHOW INDEX FROM pier_order")["rows"] if row[2] == "uq_note"]
    assert [(r[1], r[3], r[4], r[7]) for r in indexes] == [
        ("0", "1", "region_id", None), ("0", "2", "note", "24")]
    ddl = change("SHOW CREATE TABLE pier_order")["rows"][0][1]
    assert "FOREIGN KEY" in ddl and "pier_region" in ddl and "utf8mb4" in ddl
    assert change("SELECT * FROM pier_items ORDER BY id")["rows"] == [
        ["1", "汉字"], ["2", "second"]]
    assert change("SELECT COUNT(*) FROM pier_copy")["rows"] == [["2"]]
    assert change("SELECT DATABASE()")["rows"] == [[schema]]
    schema_document(pid)
    print("Table creation, charset, column order, default, comment, index, foreign key, view and copy OK",
          flush=True)


def mcp_analytics(pid):
    """Only exercise the two disposable --engines fixtures, through actual stdio bridges."""
    from mcp_tools import bridge
    sql = ("/*route=fixture*/ WITH by_region(region_id, id) AS "
           "(SELECT region_id,id FROM pier_order FORCE INDEX (uq_note) WHERE region_id=1) "
           "SELECT r.name,HOUR(FROM_UNIXTIME(UNIX_TIMESTAMP('2025-01-01 02:30:00'))) AS h,"
           "COUNT(DISTINCT o.id),SUM(IF(o.id>1,1,0)) AS hits FROM by_region o "
           "JOIN (SELECT id,name FROM pier_region) r ON r.id=o.region_id GROUP BY r.name,h")
    expected = [["East", "2", "2", "1"]]
    assert rpc("query", id=pid, sql=sql)["rows"] == expected
    assert execute(pid, sql, sid="analytics")["rows"] == expected
    rpc("close", id=pid, session="analytics", lease=LEASES.pop((pid, "analytics")))
    with bridge(BIN, ENV) as a, bridge(BIN, ENV) as b:
        def read(client, query, source, **values):
            args = dict(connection=pid, sql=query, timing=True, **values)
            result = client(frame("tools/call", name="run_query", arguments=args))["result"]
            data = result["structuredContent"]
            assert not result["isError"], data.get("code")
            assert data["timing"]["connection"] == source and not data["truncated"]
            return data["rows"]
        info = read(a, "SELECT DATABASE() AS db_name, NOW() AS db_time, UNIX_TIMESTAMP() AS db_epoch", "fresh")
        assert info[0][0] == "sqlpier_ci" and info[0][1] and int(info[0][2]) > 0
        assert read(a, sql, "reset") == read(b, sql, "fresh") == expected
        grouped = ("SELECT /*+ MAX_EXECUTION_TIME(1000) */ COUNT(*) AS events FROM pier_order "
                   "HAVING (events > 0) ORDER BY events; /* route; */ -- 追踪")
        desktop = execute(pid, grouped, sid="grouped")
        assert desktop["sets"] == 1 and desktop["rows"] == read(a, grouped, "reset") == [["2"]]
        rpc("close", id=pid, session="grouped", lease=LEASES.pop((pid, "grouped")))
        assert read(a, "SELECT ? AS n; # trace", "reset", params=[42]) == [["42"]]
        rollup = ("SELECT t.plan, COUNT(*) FROM (SELECT region_id AS plan FROM pier_order) t "
                  "GROUP BY t.plan WITH ROLLUP")
        assert read(a, rollup, "reset") == rpc("query", id=pid, sql=rollup)["rows"] == [["1", "2"], [None, "2"]]
        for value in ["汉字", "O'Neil -- ?"]:
            assert read(a, "SELECT ? AS note, ? AS n, ? AS opt /* ? */", "reset",
                        params=[value, 45, None]) == [[value, "45", None]]
        explain = a(frame("tools/call", name="explain_query", arguments=dict(connection=pid, sql=sql)))
        assert explain["result"]["structuredContent"]["rows"]
        detail = ("WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<115) "
                  "SELECT n, ROW_NUMBER() OVER (ORDER BY n) FROM seq ORDER BY n")
        assert read(a, detail, "reset") == [[str(i), str(i)] for i in range(1,116)]
    print("MCP and desktop: indexed CTE, hourly join, bindings after reset, plan and 115 rows OK", flush=True)


def exercise(pid):
    exercise_schema(pid)
    def send(q):return execute(pid,q,confirmed=True)
    send("CREATE TEMPORARY TABLE pier_check (id INT PRIMARY KEY, title VARCHAR(80));")
    test_sql="SELECT CAST('A' AS BINARY), b'01000001', 'base64:QQ==', 123, X'00ff', NULL"
    token=rpc("start",id=pid,session="main",lease=LEASES[(pid,"main")],confirmed=True,sql=test_sql)["job"]
    ordinary=page(token)
    tagged=page(token,typed=True)
    assert ordinary["rows"]==[["A","A","base64:QQ==","123","base64:AP8=",None]]
    assert page(token,take=2)["rows"]==ordinary["rows"]
    assert tagged["binaryCells"]==[[0,0],[0,1],[0,4]] and tagged["rows"]==[["base64:QQ=="]*3+["123","base64:AP8=",None]]
    rpc("release",job=token)
    assert rpc("query",id=pid,sql=test_sql)["rows"]==ordinary["rows"]
    assert send("SHOW FULL COLUMNS FROM pier_check")["rows"][1][0]=="title"
    send("INSERT INTO pier_check VALUES (1,'码头'),(2,NULL);")
    check="SELECT id,title FROM pier_check ORDER BY id"
    expected=[["1","码头"],["2",None]]
    assert send(check)["rows"]==expected
    send("START TRANSACTION;")
    send("UPDATE pier_check SET title='SQLPier' WHERE id=1;")
    assert send(check)["rows"][0][1]=="SQLPier"
    send("ROLLBACK;")
    assert send(check)["rows"]==expected
    assert send("SELECT 1; SELECT 2;")["sets"]==2
    assert send("SELECT CONNECTION_ID()")["rows"]!=execute(pid,"SELECT CONNECTION_ID()","second",True)["rows"]
    set_scope(rpc, pid, "read")
    assert not mcp("run_query",connection=pid,sql="SELECT 1")["isError"]
    assert mcp("run_query",connection=pid,sql=check)["isError"]
    mcp_analytics(pid)
    set_scope(rpc, pid, "off")
    for sid in ["main","second"]:rpc("close",id=pid,session=sid,lease=LEASES[(pid,sid)])
    print(pid[:8],"DDL, DML, rollback, multi-result, session and MCP isolation OK",flush=True)


def cached_page_batches():
    """The desktop paging client cannot run SQL, cancel a query or start a daemon."""
    def call(request, *, reject=False, env=None):
        p = subprocess.run([BIN, "page-batch"], input=json.dumps(request), capture_output=True,
                           text=True, env=env or ENV, timeout=20)
        if reject:
            assert p.returncode != 0 and not p.stdout, p.returncode
            return {}
        else:
            assert p.returncode == 0, p.stderr
            return json.loads(p.stdout)

    result = rpc("start", id="demo", session="page-batches", deferCells=True, confirmed=True,
                 sql="""SELECT 'original'; WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL
                        SELECT x+1 FROM seq WHERE x<3500) SELECT x,printf('%s',x),x'00FF' FROM seq""")
    job = result["job"]
    original = page(job, set=1, typed=True)
    last = original["pages"] - 1
    assert original["count"] == 3500 and last >= 13
    request = {"job":job,"set":1,"pages":[0,6,last]}
    for change in [{"pages":[]},{"pages":[last,0]},{"pages":[0,0]},{"pages":[-1]},
                   {"pages":list(range(251))},{"op":"release"},{"sql":"SELECT 1"},
                   {"set":-1},{"job":""},{"set":0,"pages":[0,1]}]:
        call(request | change, reject=True)
    with tempfile.TemporaryDirectory(dir="/tmp",prefix="pier-nostart-") as home:
        call(request, reject=True, env=dict(ENV,SQLPIER_HOME=home))
        assert not list(pathlib.Path(home).iterdir())
    batch=call(request)
    assert batch["ok"] and [v["page"] for v in batch["data"]] == [0,6,last]
    assert batch["data"] == [rpc("page",job=job,set=1,page=i,typed=True) for i in (0,6,last)]
    assert batch["data"][2]["rows"][-1]==["3500","3500","base64:AP8="]
    assert page(job)["rows"]==[["original"]]
    rpc("release",job=job)
    expired=call(request)
    assert expired["ok"] is False and "data" not in expired
    rpc("close",id="demo",session="page-batches",lease=result["lease"])
    wide=rpc("start",id="demo",session="wide-pages",deferCells=True,confirmed=True,
             sql="""WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM seq WHERE x<60)
                    SELECT x, printf('%080000d',x), CASE WHEN x=59 THEN zeroblob(150000) ELSE x'00' END FROM seq""")
    data=page(wide["job"],typed=True)
    remaining=list(range(data["pages"]))
    found=[]
    requests=0
    while remaining:
        reply=call({"job":wide["job"],"set":0,"pages":remaining})
        chunks=reply["data"]
        requests+=1
        assert chunks and [r["page"] for r in chunks] == remaining[:len(chunks)]
        remaining=remaining[len(chunks):]
        for chunk in chunks:
            for ref in chunk.get("deferredCells",[]):
                assert chunk["rows"][ref["row"]][0] == "59"
                part=rpc("cell",job=wide["job"],set=0,page=chunk["page"],row=ref["row"],
                         column=ref["column"],offset=0,length=8)
                assert base64.b64decode(part["data"])==bytes(8)
                found.append(chunk["page"])
    assert requests>=2 and len(found)==1 and found[0]>0
    rpc("close",id="demo",session="wide-pages",lease=wide["lease"])
    print("Sparse page batches, byte-bound continuation, deferred origin, strict inputs, expiry and no service start OK")


def perf():
    started=time.perf_counter()
    started_job=rpc("start",id="demo",session="perf",deferCells=True,confirmed=True,sql="WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<1000000) SELECT n, 'SQLPier' FROM x")
    job=started_job["job"]
    first=None
    while True:
        v=rpc("page",job=job,typed=True)
        if v.get("count") and first is None:first=time.perf_counter()-started
        if v["done"]:break
        time.sleep(0.015)
    assert not v["error"] and v["count"]==1000000 and v["rows"][0][0]=="1"
    last=rpc("page",job=job,page=v["pages"]-1,typed=True)
    assert last["rows"][-1][0]=="1000000"
    rss=run("ps","-p",str(rpc("ping")["pid"]),"-o","rss=")
    assert first is not None
    print("1M rows",v["pages"],"pages",v["ms"],"ms; first page observed",round(first*1000,2),"ms; service RSS",rss,"KiB")
    rpc("close",id="demo",session="perf",lease=started_job["lease"])


if __name__=="__main__":
    if not __debug__:
        raise RuntimeError("Integration checks require assertions")
    with tempfile.TemporaryDirectory(dir="/tmp",prefix="pier-") as temp:
        ENV["SQLPIER_HOME"]=temp
        check_input_limits()
        server=subprocess.Popen([BIN, "serve"],env=dict(ENV,RUST_BACKTRACE="1"))
        for _ in range(100):
            if pathlib.Path(temp,"pier.sock").exists():break
            time.sleep(.02)
        try:
            smoke()
            schema_document()
            query_profiler()
            cached_page_batches()
            synchronous_shutdown()
            batch_access()
            local_file()
            if "--performance" in sys.argv:perf()
            deferred_cells()
            if "--engines" in sys.argv:
                with isolated_server("sqlpier-ci-maria","mariadb:10.11") as m, isolated_server("sqlpier-ci-mysql","mysql:8.4") as y:
                    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
                        list(executor.map(exercise,[m,y]))
            assert "SELECT" not in json.dumps(rpc("audit"))
        finally:
            failed=sys.exc_info()[0] is not None
            try:
                if server.poll() is None and pathlib.Path(temp,"pier.sock").exists():
                    rpc("stop")
                assert server.wait(timeout=10)==0
                assert not pathlib.Path(temp,"pier.sock").exists()
            except Exception:
                if not failed:
                    raise
            finally:
                if server.poll() is None:
                    server.terminate()
                    try:
                        server.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        server.kill()
                        server.wait(timeout=5)
