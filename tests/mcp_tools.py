"""Exercise the shipped MCP stdio client against a private service and synthetic data."""

from contextlib import closing, contextmanager
import json
from pathlib import Path
from select import select
import sqlite3
import subprocess
import tempfile
import time

from integration import BIN, ENV, frame, rejected, rpc
from transport import stop_fixture


@contextmanager
def stdio(binary=BIN, env=ENV, timeout=10):
    child = subprocess.Popen([binary, "mcp"], env=env, text=True, bufsize=1,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    stdin, stdout = child.stdin, child.stdout
    assert stdin is not None and stdout is not None

    def send(req):
        stdin.write(json.dumps(req) + "\n")
        if "id" not in req:
            return None
        assert select([stdout], [], [], timeout)[0], req["method"]
        reply = json.loads(stdout.readline())
        assert reply["jsonrpc"] == "2.0" and reply["id"] == req["id"]
        return reply

    try:
        yield send
    finally:
        stdin.close()
        stdout.close()
        stop_fixture(child)


@contextmanager
def bridge(binary=BIN, env=ENV, timeout=10):
    with stdio(binary, env, timeout) as send:
        reply = send(frame("initialize", protocolVersion="2025-11-25"))
        assert reply is not None
        init = reply["result"]
        assert init["protocolVersion"] == "2025-11-25"
        assert "prompts" in init["capabilities"]
        assert "list_connections" in init["instructions"] and "untrusted" in init["instructions"]
        send(dict(jsonrpc="2.0", method="notifications/initialized"))
        yield send


def check_pages(call, pid, db, other):
    query = "/*trace*/ SELECT n FROM seq ORDER BY n; -- 数据"
    start = time.monotonic()
    page = call("run_query", connection=pid, sql=query)
    captured = time.monotonic()
    assert page["count"] == 500 and page["cachedRows"] == 50000 and page["sourceTruncated"]
    token = page["task"]
    call("get_query", connection=pid, task=token, via=other, error="unknown_task")
    with closing(sqlite3.connect(db)) as conn:
        conn.execute("DELETE FROM seq WHERE n=502")
        conn.commit()
    numbers = []
    while True:
        numbers.extend(int(r[0]) for r in page["rows"])
        if not page["hasMore"]:
            break
        assert page["nextOffset"] == len(numbers)
        page = call("get_query", connection=pid, task=token, offset=len(numbers), limit=10000, compact=True)
        assert page["truncated"] and page["sourceTruncated"]
    assert page["nextOffset"] is None and numbers == list(range(1,50001))
    print(f"50k captured in {captured-start:.3f}s and paged in {time.monotonic()-captured:.3f}s")
    # At capacity an abandoned cursor is discarded before the one the client just used.
    for _ in range(31):
        call("run_query", connection=pid, sql="SELECT 1")
    assert call("get_query", connection=pid, task=token, offset=501, limit=1)["rows"] == [["502"]]
    call("run_query", connection=pid, sql="SELECT 1")
    assert call("get_query", connection=pid, task=token, offset=501, limit=1)["rows"] == [["502"]]
    exact = call("run_query", connection=pid, sql="SELECT n FROM seq", limit=10000)
    assert exact["count"] == 10000 and exact["hasMore"] and not exact["sourceTruncated"]
    assert call("sample_table", connection=pid, table="seq", limit=1000)["count"] == 1000
    call("run_query", connection=pid, sql="SELECT 1", limit=10001, error="invalid_arguments")
    wide = call("run_query", connection=pid, sql="SELECT n,padding AS api_token FROM seq CROSS JOIN big LIMIT 75")
    assert 0 < wide["count"] < wide["cachedRows"] < 75 and wide["sourceTruncated"]
    assert all(row[1] == "[redacted]" for row in wide["rows"])
    last = call("get_query", connection=pid, task=wide["task"], offset=wide["cachedRows"]-1)
    assert last["count"] == 1 and not last["hasMore"] and last["truncated"]
    assert int(last["rows"][0][0]) == wide["cachedRows"]
    assert call("run_query", connection=pid, sql="SELECT 1 /*" + "x"*150000 + "*/")["rows"] == [["1"]]
    call("run_query", connection=pid, sql="SELECT 1 /*" + "x"*(1<<20) + "*/", error="invalid_arguments")


def target(pid, *, via=rpc, write=None):
    p = next(p for p in via("list", connectionWritePermissions=True) if p["id"] == pid)
    return dict(id=pid, revision=p["revision"], viewRevision=p["viewRevision"],
                accessRevision=p["accessRevision"], expectedMCP=p["mcp"], expectedScope=p["mcpScope"],
                expectedWriteDatabases=p["mcpWriteDatabases"], writeDatabases=write or [])


def check_batch_writes(first, second):
    # The desktop sends different database lists in one request. The second
    # connection is locked, so this test never opens it or contacts its host.
    a = target(first, write=["main"])
    b = target(second, write=["reporting", "archive"])
    assert not a["expectedWriteDatabases"] and not b["expectedWriteDatabases"]

    def save(*entries, expand=False):
        args = {"confirmWrite": True} if expand else {}
        return rpc("permissionsScoped", scope="read", targets=list(entries), **args)

    rejected("permissionsScoped", scope="read", targets=[a, b])
    rejected("permissionsScoped", scope="read", confirmWrite=True,
             targets=[a, dict(b, accessRevision=b["accessRevision"]+1)])
    assert target(first, write=["main"]) == a and target(second, write=b["writeDatabases"]) == b
    receipt = save(a, b, expand=True)
    assert [(row["id"], row["mcpWriteDatabases"]) for row in receipt] == [
        (first, ["main"]), (second, ["reporting", "archive"])]
    reduced = target(first)
    expanded = target(second, write=["archive", "orders"])
    assert reduced["expectedWriteDatabases"] == ["main"]
    assert expanded["expectedWriteDatabases"] == ["reporting", "archive"]
    rejected("permissionsScoped", scope="read", targets=[reduced, expanded])
    assert target(first) == reduced
    save(reduced, expanded, expand=True)
    assert not target(first)["expectedWriteDatabases"]
    assert target(second)["expectedWriteDatabases"] == ["archive", "orders"]
    rejected("permissionsScoped", scope="read", confirmWrite=True, targets=[a, b])
    save(target(second))
    assert not target(second)["expectedWriteDatabases"]
    print("MCP batch writes: distinct targets, stale batch rejected, mixed changes and removal OK")


def change(pid, scope):
    old = target(pid)
    result = rpc("permissionsScoped", scope=scope, targets=[old])
    assert result == [dict(id=pid, mcp=scope!="off", mcpScope=scope, mcpWriteDatabases=[],
                           accessRevision=old["accessRevision"]+1)]
    assert target(pid)["expectedScope"] == scope
    rejected("permissionsScoped", scope="read", targets=[old])


def check_connection_writes(call, other, pid, remote, home):
    assert rpc("status")["connectionWritePermissions"] is True
    a, b = target(pid), target(remote)
    rejected("permissionsScoped", scope="writeAll", targets=[a, b])
    for invalid in [target("demo"), dict(b, writeDatabases=["orders"]),
                    dict(b, expectedScope="writeAll"), dict(b, accessRevision=b["accessRevision"]+1)]:
        rejected("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[a, invalid])
        assert target(pid) == a and target(remote) == b
    receipt = rpc("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[a, b])
    assert [(p["mcpScope"], p["mcpWriteDatabases"]) for p in receipt] == [("writeAll", [])] * 2
    rejected("list")
    rejected("list", connectionWritePermissions=1)
    profiles = json.loads(subprocess.check_output([BIN, "list"], env=ENV))
    assert [p["mcpScope"] for p in profiles if p["id"] in (pid, remote)] == ["writeAll", "writeAll"]
    assert "mcpWriteAll" not in (home / "connections.json").read_text()
    assert target(pid)["expectedScope"] == target(remote)["expectedScope"] == "writeAll"
    rejected("permissionsScoped", scope="read", targets=[dict(target(pid), expectedScope="read")])
    rejected("permission", id=pid, enabled=True, accessRevision=target(pid)["accessRevision"])
    for row in call("list_connections", via=other)["connections"]:
        if row["id"] in (pid, remote):
            assert row["scope"] == "read" and not row["readOnly"]
            assert row["writeAllDatabases"] and "writeDatabases" not in row
    assert call("run_query", connection=pid, sql="SELECT 1")["rows"] == [["1"]]
    legacy = rpc("mcp", bridge="12208dd1-31f0-4159-8943-8384140460ab",
                 request=frame("tools/call", name="list_connections", arguments={"keyword": "Analytics"}))
    old = legacy["result"]["structuredContent"]["connections"][0]
    assert old["readOnly"] and "writeAllDatabases" not in old and "writeDatabases" not in old
    key = dict(a="test", b=17)
    row = dict(connection=pid, table="parents", operation="insert", values=key)
    call("write_row", **row, database="attached", error="write_denied")
    assert call("write_row", **row, database="main")["committed"]
    assert call("write_row", via=other, connection=pid, table="parents", database="main",
                operation="delete", primaryKey=key)["affectedRows"] == 1
    restricted = target(remote, write=["reporting"])
    rpc("permissionsScoped", scope="read", targets=[target(pid), restricted])
    assert target(remote)["expectedWriteDatabases"] == ["reporting"]
    change(remote, "read")
    assert all(p["mcpScope"] != "writeAll" for p in rpc("list"))
    call("write_row", **row, database="main", error="write_denied")
    print("MCP connection writes: explicit confirmation, atomic batch, old bridge, cross-client use and downgrade OK")


def check_access(call, pid, token, home):
    change(pid, "schema")
    stored = json.loads((home/"connection-state.json").read_text())
    item = next(p for p in stored["items"] if p["id"] == pid)
    assert not item["mcp"] and item["mcpScope"] == "schema"
    assert call("get_table_context", connection=pid, tables=["things"])["count"] == 1
    assert call("get_table_context", connection=pid, tables=["things", "owners"],
                include_path=True)["path"][0]["columns"] == [["owner_id", "id"]]
    call("get_query", connection=pid, task=token, error="scope_denied")
    call("sample_table", connection=pid, table="things", columns=["id"], error="scope_denied")
    rejected("permission", id=pid, enabled=True, accessRevision=target(pid)["accessRevision"])
    change(pid, "sample")
    for args in [{}, {"columns":["api_token"]}, {"columns":["id"], "limit":6}]:
        call("sample_table", connection=pid, table="things", error="scope_denied", **args)
    assert call("sample_table", connection=pid, table="things", columns=["说明"])["rows"] == [["中文"]]
    for tool in ["start_query", "run_query", "explain_query"]:
        call(tool, connection=pid, sql="SELECT 1", error="scope_denied")
    change(pid, "read")
    call("get_query", connection=pid, task=token, error="unknown_task")


def check_write(call, pid, home, db):
    def write(operation, table="parents", database="main", **args):
        return call("write_row", connection=pid, database=database, table=table, operation=operation, **args)

    key = dict(a="x", b=1)
    write("insert", values=key, error="write_denied")
    grant = target(pid, write=["main"])
    rejected("permissionsScoped", scope="read", targets=[grant])
    rejected("permissionsScoped", scope="sample", confirmWrite=True, targets=[grant])
    for wrong in [["other"], ["main","main"], [""]]:
        rejected("permissionsScoped", scope="read", confirmWrite=True, targets=[target(pid, write=wrong)])
    rejected("permissionsScoped", scope="read", confirmWrite=True,
             targets=[grant, target("demo", write=["main"])])
    assert not target(pid)["expectedWriteDatabases"]
    receipt = rpc("permissionsScoped", scope="read", confirmWrite=True, targets=[grant])
    assert receipt[0]["mcpWriteDatabases"] == ["main"] == target(pid)["expectedWriteDatabases"]
    assert "mcpWriteDatabases" not in (home / "connections.json").read_text()
    info = call("list_connections", keyword="Analytics")["connections"][0]
    assert not info["readOnly"] and info["writeDatabases"] == ["main"]
    # A pre-diagnostics bridge cannot preserve lost write acknowledgements.
    # Even a live grant must remain read-only on that transport.
    legacy = "ad0d7d13-56c5-4cc5-9001-822ae5d0b04a"
    request = frame("tools/call", name="list_connections", arguments={"keyword": "Analytics"})
    old = rpc("mcp", bridge=legacy, request=request)["result"]["structuredContent"]["connections"][0]
    assert old["readOnly"] and "writeDatabases" not in old
    request = frame("tools/call", name="write_row", arguments=dict(
        connection=pid, database="main", operation="insert", table="parents", values=key))
    request["bridgeProtocol"] = 1
    assert rpc("mcp", bridge=legacy, request=request)["error"]["data"]["code"] == "bridge_incompatible"
    write("insert", database="other", values=key, error="write_denied")
    write("insert", table="view_things", values=dict(id=10), error="write_target_unavailable")
    write("insert", values=key, primaryKey=key, error="invalid_arguments")
    write("insert", values={"id":{}}, error="invalid_arguments")
    for number in [2**53, -(2**53), 2**80, 123456789.0123456]:
        write("delete", primaryKey=dict(a="x", b=number), error="invalid_arguments")
        write("insert", values=dict(a="x", b=number), error="invalid_arguments")
    large = dict(a=str(2**80), b=1)
    assert write("insert", values=large)["affectedRows"] == 1
    assert write("delete", primaryKey=large)["affectedRows"] == 1
    write("update", values={"a":"y"}, error="invalid_arguments")
    write("delete", primaryKey={"a":None}, error="invalid_arguments")
    write("delete", primaryKey={}, error="invalid_arguments")
    write("delete", table="plain", primaryKey=dict(id=1), error="primary_key_required")
    call("run_query", connection=pid, sql="DELETE FROM parents", error="read_rejected")
    assert write("insert", values=key) == dict(committed=True, affectedRows=1)
    write("insert", values=key, error="write_failed")
    write("delete", primaryKey={"a":"x"}, error="primary_key_required")
    write("update", values={"a":"y"}, primaryKey=dict(**key, extra=0), error="primary_key_required")
    write("update", values={"a` = 'bad' WHERE 1; --":"bad"}, primaryKey=key, error="write_failed")
    payload = "do_not_log'; DROP TABLE parents; --"
    assert write("update", values={"a":payload}, primaryKey=key)["affectedRows"] == 1
    with closing(sqlite3.connect(db)) as conn:
        assert conn.execute("SELECT a,b FROM parents").fetchall() == [(payload,1)]
    assert write("delete", primaryKey=dict(a=payload,b=1))["affectedRows"] == 1
    assert call("run_query", connection=pid, sql="SELECT * FROM parents")["rows"] == []
    assert "do_not_log" not in str(rpc("activity")) and "do_not_log" not in str(rpc("audit"))
    p = rpc("list")[1]
    p["name"] = "copy"
    copy = rpc("save", profile=p)
    assert not copy["mcp"] and not copy["mcpWriteDatabases"]
    assert not target(copy["id"])["expectedWriteDatabases"] and not target(copy["id"])["expectedMCP"]
    readonly = rpc("save", profile=dict(sqlite=str(db), name="Readonly", readonly=True))
    rejected("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[target(readonly["id"])])
    rejected("permissionsScoped",scope="read",confirmWrite=True,targets=[target(readonly["id"],write=["main"])])
    rpc("presentation", id=pid, revision=0, viewRevision=0, name="Analytics", mode="Auto", environment="Production")
    assert target(pid)["expectedWriteDatabases"] == ["main"]
    change(pid, "read")
    write("insert", values=key, error="write_denied")
    print("MCP exact grants, composite keys, parameter binding, read-only queries and revocation OK")


def check_paths(call, pid, db):
    options = dict(connection=pid, include_path=True)
    pair = ["bookings", "guests"]
    for args in [dict(tables=["things"]), dict(tables=["things", "owners", "plain"]),
                 dict(tables=["things", "THINGS"]), dict(tables=pair, limit=1),
                 dict(tables=pair, offset=1)]:
        call("get_table_context", **options, **args, error="invalid_arguments")
    call("get_table_context", connection=pid, tables=pair, include_path=1, error="invalid_arguments")
    call("get_table_context", **options, tables=["things", "absent"], error="table_unavailable")
    assert call("get_table_context", **options, tables=["parents", "owners"])["path"] == []
    page = call("get_table_context", **options, tables=pair)
    assert [(step["from"], step["direction"], step["to"], step["columns"]) for step in page["path"]] == [
        ("bookings", "outgoing", "rooms", [["room", "id"]]),
        ("rooms", "outgoing", "hotels", [["hotel", "id"], ["area", "region"]]),
        ("hotels", "incoming", "guests", [["id", "hotel"], ["region", "zone"]])]
    back = call("get_table_context", **options, tables=["GUESTS", "bookings"], compact=True)
    assert back["path"][1]["columns"] == [["id", "hotel"], ["region", "area"]]
    same = call("get_table_context", **options, tables=pair, compact=True, if_fingerprint=page["fingerprint"])
    assert same["unchanged"] and not same["tables"] and "path" not in same
    with closing(sqlite3.connect(db)) as conn:
        conn.executescript("DROP TABLE rooms; CREATE TABLE rooms(id INTEGER PRIMARY KEY);")
    changed = call("get_table_context", **options, tables=pair, if_fingerprint=page["fingerprint"])
    assert not changed["unchanged"] and not changed["path"] and page["tables"] == changed["tables"]
    for target_name in ("absent", "parents", "parents(missing)"):
        with closing(sqlite3.connect(db)) as conn:
            conn.execute(f"CREATE TABLE dangling(k INTEGER REFERENCES {target_name})")
        call("get_table_context", **options, tables=["dangling", "parents"], error="incomplete_foreign_keys")
        assert "path" not in call("get_table_context", connection=pid, tables=pair)
        with closing(sqlite3.connect(db)) as conn:
            conn.execute("DROP TABLE dangling")


def check(send, other, home):
    def call(name, *, error=None, via=send, **args):
        reply = via(frame("tools/call", name=name, arguments=args))["result"]
        assert reply["isError"] == bool(error), (name, reply)
        data = reply["structuredContent"]
        assert data == json.loads(reply["content"][0]["text"])
        if error:
            assert data["code"] == error and data["hint"], (name, data)
            assert "do_not_log" not in str(reply) and str(home) not in str(reply)
        return data

    specs = {t["name"]: t for t in send(frame("tools/list"))["result"]["tools"]}
    assert len(specs) == 19
    assert [n for n,t in specs.items() if not t["annotations"]["readOnlyHint"]] == ["write_row"]
    assert specs["write_row"]["annotations"]["destructiveHint"]
    assert all(t["outputSchema"]["type"] == "object" and
               t["inputSchema"]["additionalProperties"] is False for t in specs.values())
    prompts = send(frame("prompts/list"))["result"]["prompts"]
    assert {p["name"] for p in prompts} == {"review_sql", "explain_relationships", "review_indexes"}
    for p in prompts:
        msg = send(frame("prompts/get", name=p["name"]))["result"]["messages"][0]
        assert msg["role"] == "user" and "untrusted" in msg["content"]["text"]
    assert send(frame("prompts/get", name="review_sql", arguments={"sql":"SELECT 1"}))["error"]["code"] == -32602
    assert "columns" in specs["sample_table"]["inputSchema"]["properties"]
    assert specs["get_table_context"]["inputSchema"]["properties"]["include_path"]["default"] is False
    assert "path" in specs["get_table_context"]["outputSchema"]["properties"]
    for tool in ("search_schema", "search_columns"):
        mode = specs[tool]["inputSchema"]["properties"]["match"]
        assert mode["default"] == "literal" and mode["enum"] == ["literal", "all"]
    assert "database" in specs["start_query"]["inputSchema"]["properties"]
    assert "connections" in send(frame("tools/call", name="list_connections"))["result"]["structuredContent"]
    for key in ["save", "importConnections", "connectionLibrary", "unlock", "permission"]:
        assert send(frame("tools/call", name=key, arguments={}))["error"]["code"] == -32602
    assert call("list_connections")["connections"] == []
    call("run_query", connection="demo", sql="SELECT 1", error="not_shared")
    call("list_connections", password="do_not_log", error="invalid_arguments")
    db = home / "synthetic.sqlite"
    with closing(sqlite3.connect(db)) as conn:
        conn.executescript("""
            CREATE TABLE owners(id INTEGER PRIMARY KEY);
            CREATE TABLE things(id INTEGER PRIMARY KEY, owner_id INTEGER REFERENCES owners(id),
                api_token TEXT, "10%_!'" TEXT, "说明" TEXT);
            CREATE INDEX idx_tid ON things(owner_id);
            INSERT INTO owners VALUES (1);
            INSERT INTO things VALUES (1, 1, 'do_not_log', 'literal', '中文');
            CREATE TABLE "name`' %_!" ("odd`'" TEXT);
            INSERT INTO "name`' %_!" VALUES ('payload');
            CREATE VIEW view_things AS SELECT id FROM things;
            CREATE TABLE projected(id INT, next_id INT GENERATED ALWAYS AS(id+1));
            CREATE TABLE plain(id INT);
            CREATE TABLE hotels(id INT, region INT, PRIMARY KEY(id,region));
            CREATE TABLE rooms(id INTEGER PRIMARY KEY, hotel INT, area INT,
                FOREIGN KEY(hotel,area) REFERENCES HOTELS);
            CREATE TABLE bookings(room INT REFERENCES rooms(id));
            CREATE TABLE guests(hotel INT, zone INT, FOREIGN KEY(hotel,zone) REFERENCES hotels);
            CREATE TABLE "用户 积分"("变动说明" TEXT);
            CREATE TABLE "用户积分流水"("变动" TEXT);
            CREATE TABLE "历史用户积分"("变动" TEXT);
            CREATE TABLE "用户日志"("积分变动" TEXT);
            CREATE TABLE parents(a TEXT, b INTEGER, PRIMARY KEY(a,b));
            CREATE TABLE children(x TEXT, y INTEGER, FOREIGN KEY(x,y) REFERENCES parents ON DELETE CASCADE);
            CREATE INDEX children_pair ON children(x, y DESC) WHERE y>0;
            CREATE TABLE same_columns(x TEXT, y INTEGER);
            CREATE TABLE seq(n INTEGER PRIMARY KEY);
            WITH RECURSIVE series(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM series WHERE n<50001)
                INSERT INTO seq SELECT n FROM series;
            CREATE TABLE big(padding TEXT);
            INSERT INTO big VALUES(printf('%01000000d',1));
            CREATE TABLE oversized(payload TEXT);
            INSERT INTO oversized VALUES(printf('%04500000d', 1));
        """)
        for i in range(521):
            conn.execute(f"CREATE TABLE part_{i:04d} (record_id INTEGER)")
        conn.execute("CREATE TABLE parts_extra(record_id INTEGER)")
        conn.execute("CREATE TABLE wide (" + ",".join(f"c{i} INTEGER" for i in range(501)) + ")")
        for order, indices in [("up", range(501)), ("down", reversed(range(501)))]:
            conn.execute(f"CREATE INDEX wide_{order} ON wide (" + ",".join(f"c{i}" for i in indices) + ")")
        conn.commit()
    saved = rpc("save", profile=dict(sqlite=str(db), name="Analytics", environment="Testing"))
    pid = saved["id"]
    locked = rpc("save_locked", profile=dict(name="Remote", host="db.example.invalid",
                                             user="reader", database="reporting"))
    for p in [saved, locked]:
        rpc("permission", id=p["id"], enabled=True, revision=0)
    check_batch_writes(pid, locked["id"])
    check_connection_writes(call, other, pid, locked["id"], home)
    item = call("list_connections", keyword="analyt")["connections"][0]
    assert item == dict(id=pid, name="Analytics", engine="sqlite", readOnly=True, locked=False,
                        database="main", environment="Testing", scope="read")
    found = call("list_connections", limit=1)
    assert found["nextOffset"] == 1 and found["hasMore"] and found["count"] == 1
    page = call("list_connections", offset=1, limit=1)
    assert page["nextOffset"] is None and page["connections"][0]["locked"]
    assert "example.invalid" not in str(page) and str(home) not in str(found)
    call("list_tables", connection=locked["id"], error="connection_locked")
    assert call("list_databases", connection=pid)["rows"] == [["main"]]
    call("list_tables", connection=pid, database="other", error="database_unavailable")
    assert call("list_tables", connection=pid, database="main", limit=5)["nextOffset"] == 5
    recent = call("get_query_history", connection=pid)["queries"][0]
    assert recent["action"] == "list_tables" and recent["count"] == 5

    for name, word in [("search_schema", "part_"), ("search_columns", "record_id")]:
        names = []
        while True:
            page = call(name, connection=pid, database="main", keyword=word,
                        offset=len(names), limit=130)
            assert page["offset"] == len(names) and page["count"] == len(page["rows"])
            names.extend(row[0] for row in page["rows"])
            if not page["hasMore"]:
                assert page["nextOffset"] is None and not page["truncated"]
                break
            assert page["truncated"] and page["nextOffset"] == len(names) < 530
        expected = [f"part_{i:04d}" for i in range(521)]
        if name == "search_columns":
            expected.append("parts_extra")
        assert names == expected

    table = "name`' %_!"
    assert call("search_schema", connection=pid, keyword="%_!")["rows"] == [[table, "table"]]
    assert call("search_columns", connection=pid, keyword="%_!'")["rows"] == [["things", "10%_!'", "TEXT"]]
    exact = call("search_schema", connection=pid, keyword="用户 积分")
    assert exact["rows"] == [["用户 积分", "table"]]
    assert call("search_schema", connection=pid, keyword="用户 积分", match="literal")["rows"] == exact["rows"]
    all_words = dict(connection=pid, keyword="  用户　积分  用户 ", match="all", limit=2)
    first_page = call("search_schema", **all_words)
    assert [r[0] for r in first_page["rows"]] == ["用户 积分", "用户积分流水"]
    last_page = call("search_schema", **all_words, offset=first_page["nextOffset"])
    assert last_page["rows"] == [["历史用户积分", "table"]] and not last_page["hasMore"]
    matches = call("search_columns", connection=pid, keyword="用户 积分 变动", match="all")
    assert [r[:2] for r in matches["rows"]] == [
        ["历史用户积分", "变动"], ["用户积分流水", "变动"], ["用户日志", "积分变动"], ["用户 积分", "变动说明"]]
    assert not call("search_columns", connection=pid, keyword="用户 缺失", match="all")["rows"]
    assert call("search_columns", connection=pid, keyword="things %_!'", match="all")["rows"] == [
        ["things", "10%_!'", "TEXT"]]
    for value in ["any", True, None]:
        call("search_columns", connection=pid, keyword="词", match=value, error="invalid_arguments")
    call("list_connections", keyword="词", match="all", error="invalid_arguments")
    assert call("sample_table", connection=pid, table=table, columns=["odd`'"])["rows"] == [["payload"]]
    assert call("describe_table", connection=pid, table="wide", offset=500)["rows"][0][1] == "c500"
    wide = call("compare_schema", connection=pid, table="wide", other_table="wide")
    assert wide["equal"] and len(wide["left"]) == 501
    detail = call("get_table_context", connection=pid, tables=["wide"])["tables"][0]
    assert len(detail["indexes"]["rows"]) == 1002
    call("compare_schema", connection=pid, table="missing", other_table="missing", error="table_unavailable")
    assert "VIEW" in call("show_create_table", connection=pid, table="view_things")["rows"][0][0]
    assert call("list_indexes", connection=pid, table="things")["rows"][0][1] == "idx_tid"
    fk = call("list_foreign_keys", connection=pid, table="things")["rows"][0]
    assert fk[2:5] == ["owners", "owner_id", "id"]
    inbound = call("list_foreign_keys", connection=pid, table="parents", direction="incoming")
    outbound = call("list_foreign_keys", connection=pid, table="children", direction="outgoing")
    assert inbound["rows"] == outbound["rows"]
    assert [r[3:] for r in inbound["rows"]] == [
        ["1", "x", "main", "parents", "a", "NO ACTION", "CASCADE"],
        ["2", "y", "main", "parents", "b", "NO ACTION", "CASCADE"]]
    tables = ["children", "parents", "plain", "projected"] + [f"part_{i:04d}" for i in range(17)]
    context = call("get_table_context", connection=pid, tables=tables, include_ddl=True)
    assert context["dialect"]["family"] == "sqlite" and context["dialect"]["version"]
    assert context["count"] == context["nextOffset"] == 4
    assert [t["table"] for t in context["tables"]] == tables[:4]
    first = context["tables"][0]
    assert "CREATE TABLE" in first["ddl"] and first["foreignKeys"]["rows"] == inbound["rows"]
    assert [r[6:8] for r in first["indexes"]["rows"]] == [["x","0"],["y","1"]]
    same = call("get_table_context", connection=pid, tables=tables, include_ddl=True,
                if_fingerprint=context["fingerprint"])
    assert same["unchanged"] and same["tables"] == [] and same["nextOffset"] == 4
    short = call("get_table_context", connection=pid, tables=tables, compact=True)
    assert "ddl" not in short["tables"][0]
    assert short["formats"]["foreignKeys"] == inbound["columns"]
    assert short["tables"][0]["foreignKeys"] == inbound["rows"]
    assert not call("get_table_context", connection=pid, tables=tables, offset=20)["hasMore"]
    check_paths(call, pid, db)
    call("get_table_context", connection=pid, tables=["missing"], error="table_unavailable")
    diff = call("compare_schema", connection=pid, table="children", other_table="same_columns",
                full=True, compact=True)
    assert set(diff["differences"]) == {"ddl","indexes","foreignKeys"} and "left" not in diff
    assert call("compare_schema", connection=pid, table="children", other_table="children", full=True)["equal"]
    assert call("compare_schema", connection=pid, table="CHILDREN", other_table="children", full=True)["equal"]
    sample = call("sample_table", connection=pid, table="things", columns=["说明", "api_token"], limit=1)
    assert sample["rows"] == [["中文", "[redacted]"]] and sample["redactedColumns"] == ["api_token"]
    assert "do_not_log" not in str(sample)
    assert sample["sample"] and sample["limit"] == 1 and "total" not in sample
    info = call("compare_schema", connection=pid, table="projected", other_table="plain")
    assert info["scope"] == "describe_table" and "generated" in info["note"]
    compact = call("compare_schema", connection=pid, table="projected", other_table="plain", compact=True)
    assert compact["scope"] == info["scope"] and compact["note"] == info["note"]
    assert "GENERATED" in call("show_create_table", connection=pid, table="projected")["rows"][0][0]
    call("run_query", connection=pid, sql="SELECT payload FROM oversized", error="result_too_large")
    assert call("explain_query", connection=pid, sql="SELECT id FROM things")["rows"]
    call("run_query", connection=pid, sql="DELETE FROM things", error="read_rejected")
    call("run_query", connection=pid, sql="SELECT * FROM do_not_log", error="table_unavailable")
    call("sample_table", connection=pid, table="things", columns=["do_not_log"], error="column_unavailable")
    call("sample_table", connection=pid, table="things`; DROP TABLE things;--", error="table_unavailable")
    for args in [dict(columns=[]), dict(columns=[1]), dict(columns=["id", "id"]),
                 dict(columns=["x"] * 33), dict(columns=["a\\b"]), dict(limit=True),
                 dict(limit=0), dict(limit=1001), dict(limit="1"), dict(limit=None), dict(offset=0)]:
        call("sample_table", connection=pid, table="things", error="invalid_arguments", **args)
    for args in [dict(limit=401), dict(offset=-1), dict(offset=1.2), dict(offset=2**32)]:
        call("list_tables", connection=pid, error="invalid_arguments", **args)
    assert call("run_query", connection=pid, sql="SELECT count(*) FROM things")["rows"] == [["1"]]
    check_pages(call, pid, db, other)
    for profile, sql, code in [
        (pid, "SELECT * FROM do_not_log", "table_unavailable"),
        (pid, "SELECT payload FROM oversized", "result_too_large"),
        (locked["id"], "SELECT 1", "connection_locked"),
    ]:
        token = call("start_query", connection=profile, sql=sql)["task"]
        for _ in range(100):
            poll = send(frame("tools/call", name="get_query",
                              arguments=dict(connection=profile, task=token)))["result"]
            if poll["isError"]:
                break
            assert not poll["structuredContent"]["done"]
            time.sleep(.02)
        else:
            raise TimeoutError("MCP error result missing")
        assert poll["isError"] and poll["structuredContent"]["code"] == code, poll
        assert "do_not_log" not in str(poll)
    token = call("start_query", connection=pid, database="main", sql="SELECT api_token FROM things")["task"]
    call("get_query", via=other, connection=pid, task=token, error="unknown_task")
    for _ in range(100):
        rows = call("get_query", connection=pid, task=token)
        if rows["done"]:
            break
        time.sleep(.02)
    else:
        raise TimeoutError("MCP result missing")
    assert rows["done"] and rows["rows"] == [["[redacted]"]]
    assert call("get_query_history", via=other, connection=pid)["queries"] == []
    check_access(call, pid, token, home)
    check_write(call, pid, home, db)
    assert "do_not_log" not in str(rpc("audit"))
    rpc("permission", id=pid, enabled=False)
    call("get_query", connection=pid, task=token, error="not_shared")
    assert rpc("list")[1]["database"] == saved["database"]
    print("19 MCP tools OK. 521+ table paging, field and FK search, database selection, masking, "
          "typed errors, strict arguments, client isolation and revocation checked over stdio.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="pier-tools-", dir="/private/tmp") as root:
        ENV["SQLPIER_HOME"] = root
        home = Path(root)
        server = subprocess.Popen([BIN, "serve"], env=ENV, stdin=subprocess.DEVNULL)
        try:
            for _ in range(100):
                if (home / "pier.sock").exists():
                    break
                time.sleep(.02)
            assert rpc("ping")["pid"] == server.pid
            with bridge() as client, bridge() as second:
                check(client, second, home)
            assert rpc("stop") and server.wait(timeout=6) == 0
        finally:
            stop_fixture(server)
