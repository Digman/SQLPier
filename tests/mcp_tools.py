"""Exercise the shipped MCP stdio client against a private service and synthetic data."""

from contextlib import closing, contextmanager
import csv
import json
from pathlib import Path
from select import select
import sqlite3
import subprocess
import tempfile
import time

from integration import BIN, ENV, frame, rejected, rpc
from mcp_access import current_target, set_scope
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
            return {}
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
    # Leave the full sequence intact for subsequent export and truncation checks.
    with closing(sqlite3.connect(db)) as conn:
        conn.execute("INSERT INTO seq(n) VALUES(502)")
        conn.commit()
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


def target(pid):
    return current_target(rpc, pid)


def change(pid, scope, **confirmation):
    old = set_scope(rpc, pid, scope, **confirmation)
    assert target(pid)["expectedScope"] == scope
    rejected("permissions", scope="read", targets=[old])


def check_connection_writes(call, other, pid, remote, home):
    assert rpc("status")["sqlPermissions"] is True
    a, b = target(pid), target(remote)
    rejected("permissions", scope="write", targets=[a,b])
    for invalid in [target("demo"), dict(b, writeDatabases=["orders"]), dict(b, expectedScope="write"),
                    dict(b, accessRevision=b["accessRevision"] + 1)]:
        rejected("permissions", scope="write", confirmWrite=True, targets=[a, invalid])
        assert target(pid) == a and target(remote) == b
    receipt = rpc("permissions", scope="write", confirmWrite=True, targets=[a,b])
    assert [p["mcpScope"] for p in receipt] == ["write", "write"]
    public = (home / "connections.json").read_text()
    assert "mcpScope" not in public and "mcpSqlWrite" not in public
    assert all("mcpSqlWrite" not in p for p in rpc("list"))
    assert target(pid)["expectedScope"] == target(remote)["expectedScope"] == "write"
    rejected("permissions", scope="read", targets=[dict(target(pid), expectedScope="off")])
    for row in call("list_connections", via=other)["connections"]:
        assert row["scope"] == "write" and not row["readOnly"]
        assert "writeAllDatabases" not in row and "writeDatabases" not in row
    sql = "INSERT INTO parents (a,b) VALUES (?,?)"
    assert call("execute_sql", connection=pid, sql=sql, params=["test",17])["affectedRows"] == 1
    event = rpc("auditPage", connection=pid)["rows"][0]
    assert event["status"] == "success" and event["action"] == "execute_sql" and event["affectedRows"] == 1
    assert call("execute_sql", via=other, connection=pid, sql="DELETE FROM parents WHERE a='test'")["affectedRows"] == 1
    rpc("permissions", scope="read", targets=[target(pid), target(remote)])
    call("execute_sql", connection=pid, sql=sql, params=["test",17], error="write_denied")
    print("SQL 写入授权：整批核对、跨客户端共享、降级和撤权通过")


def check_access(call, pid, token, home):
    change(pid, "schema")
    stored = json.loads((home/"connection-state.json").read_text())
    item = next(p for p in stored["items"] if p["id"] == pid)
    assert not item["mcp"] and item["mcpScope"] == "schema"
    assert call("get_table_context", connection=pid, tables=["things"])["count"] == 1
    assert call("get_table_context", connection=pid, tables=["things", "owners"],
                include_path=True)["path"][0]["columns"] == [["owner_id", "id"]]
    call("get_query", connection=pid, task=token, error="scope_denied")
    call("count_rows", connection=pid, table="things", error="scope_denied")
    call("table_sizes", connection=pid, error="scope_denied")
    call("get_routine_definition", connection=pid, type="view", name="view_things", error="scope_denied")
    call("export_results", connection=pid, sql="SELECT 1", error="scope_denied")
    call("server_info", connection=pid, error="scope_denied")
    assert call("list_views", connection=pid)["rows"] == [["view_things"]]
    call("sample_table", connection=pid, table="things", columns=["id"], error="scope_denied")
    rejected("permissions", scope="read", targets=[dict(target(pid), expectedScope="off")])
    change(pid, "sample")
    for args in [{}, {"columns":["api_token"]}, {"columns":["id"], "limit":6}, {"columns":["id"], "offset":1}]:
        call("sample_table", connection=pid, table="things", error="scope_denied", **args)
    assert call("sample_table", connection=pid, table="things", columns=["说明"])["rows"] == [["中文"]]
    call("count_rows", connection=pid, table="things", error="scope_denied")
    call("get_routine_definition", connection=pid, type="view", name="view_things", error="scope_denied")
    for tool in ["start_query", "run_query", "explain_query"]:
        call(tool, connection=pid, sql="SELECT 1", error="scope_denied")
    change(pid, "read")
    call("get_query", connection=pid, task=token, error="unknown_task")


def check_transaction(call, pid, rows, other):
    def transaction(items, **args):
        return call("execute_sql", connection=pid, statements=items, **args)

    def submit(items, **args):
        preview = transaction(items)
        assert preview["preview"] and preview["expiresIn"] == 60 and preview["transaction"] == "not_started"
        assert preview["statementCount"] == len(items) and "do_not_log" not in str(preview)
        return transaction(items, confirmation=preview["confirmation"], **args)

    insert = dict(sql="INSERT INTO main.[batch](n,label) VALUES (?,?) /* ? */", params=[81,"do_not_log"], expectedAffectedRows=1)
    update = dict(sql="UPDATE batch SET label=? WHERE n=?", params=["done",81], expectedAffectedRows=1)
    delete = dict(sql="DELETE FROM batch WHERE n=?", params=[81], expectedAffectedRows=1)
    items = [insert,update]
    for bad in ([], [insert]*101, [dict(insert,limit=1)], [dict(update,expectedAffectedRows=-1)],
                [dict(insert,params=[1]*16384)]*2, [dict(insert,expectedAffectedRows=True)]):
        transaction(bad, error="invalid_arguments")
    for sql in ("BEGIN", "COMMIT", "ALTER TABLE batch ADD extra INT", "UPDATE temp.batch SET n=1",
                "UPDATE batch SET label='a'; DELETE FROM batch", "INSERT INTO batch SELECT * FROM batch",
                "DELETE FROM batch WHERE n IN (SELECT n FROM batch)", "UPDATE batch SET n=?2",
                "UPDATE batch SET label='x' WHERE n IN seq", "DELETE FROM batch WHERE n NOT IN main.seq",
                "UPDATE batch SET n=0 WHERE n IN (VALUES (1),(2))", "INSERT INTO batch(n) VALUES ((VALUES (1)))"):
        rejected = transaction([insert,dict(sql=sql)], error="transaction_unsupported")
        assert rejected["transaction"] == "not_started" and rejected["failedAt"] == 2 and "confirmation" not in rejected
    assert transaction([insert,dict(update,params=[])], error="invalid_arguments")["failedAt"] == 2
    for altered in (items[::-1], [insert,dict(update,expectedAffectedRows=0)], [insert,dict(update,params=["other",81])]):
        token = transaction(items)["confirmation"]
        transaction(altered, confirmation=token, error="confirmation_invalid")
        transaction(items, confirmation=token, error="confirmation_invalid")
    preview = transaction(items)
    assert preview["results"][0]["table"] == "batch" and preview["results"][0]["operation"] == "INSERT"
    assert rpc("audit")[0]["action"] == "preview_transaction" and not rows()
    token = preview["confirmation"]
    transaction(items, via=other, confirmation=token, error="confirmation_invalid")
    result = transaction(items, confirmation=token)
    assert result["transaction"] == "committed" and result["committedRows"] == result["executedStatements"] == 2
    assert all(r["status"] == "executed" and r["elapsedMs"] >= 0 and r["warnings"] == 0 for r in result["results"])
    assert rows() == [(81,"done")] and rpc("audit")[0]["action"] == "transaction_committed"
    audit = rpc("auditPage", connection=pid)["rows"][:3]
    assert [(e["status"], e["affectedRows"]) for e in audit] == [("committed", 2), ("rejected", None), ("preview", None)]
    assert token not in str(audit) and "do_not_log" not in str(audit)
    history = call("get_query_history", connection=pid)["queries"][0]
    assert history["transaction"] == "committed" and history["statementCount"] == history["executedStatements"] == 2
    assert "task" not in history and "do_not_log" not in str(history) and token not in str(history)
    transaction(items, confirmation=token, error="confirmation_invalid")
    for second, code, phase in [(dict(update,expectedAffectedRows=1), "affected_rows_mismatch", "execute"),
                                (dict(sql="UPDATE batch SET missing=1 WHERE n=0"), "write_failed", "prepare"),
                                (dict(sql="UPDATE view_things SET id=1 WHERE id=0"), "transaction_unsupported", "target"),
                                (dict(sql="UPDATE plain SET id=1 WHERE id=0"), "transaction_unsupported", "target")]:
        result = submit([delete,second,insert], error=code)
        assert result["failedAt"] == 2 and result["transaction"] == "rolled_back" and result["phase"] == phase
        assert result["executedStatements"] == (2 if phase == "execute" else 0)
        assert result["committedRows"] == 0 and result["results"][2]["status"] == "not_executed"
        assert rows() == [(81,"done")] and rpc("audit")[0]["action"] == "transaction_rolled_back"
        event = rpc("auditPage", connection=pid)["rows"][0]
        assert event["status"] == "rolled_back" and event["affectedRows"] == 0
    failed = submit([dict(update,params=["do_not_log",81]),insert,delete], error="write_failed")
    assert failed["transaction"] == "rolled_back" and rows() == [(81,"done")]
    assert [r["status"] for r in failed["results"]] == ["executed","failed","not_executed"]
    deferred = submit([delete, dict(sql="INSERT INTO deferred_child(parent) VALUES (81)")], error="write_failed")
    assert deferred["phase"] == "commit" and deferred["transaction"] == "rolled_back"
    assert deferred["executedStatements"] == 2 and deferred["committedRows"] == 0 and rows() == [(81,"done")]
    token = transaction([delete])["confirmation"]
    change(pid, "read")
    transaction([delete], confirmation=token, error="write_denied")
    change(pid, "write", confirmWrite=True)
    transaction([delete], confirmation=token, error="confirmation_invalid")
    assert submit([dict(sql="UPDATE batch SET label=? WHERE n IN (?,?)", params=["ok",81,82])])["committedRows"] == 1
    assert rows() == [(81,"ok")]
    qualified = submit([dict(sql='UPDATE "MaIn".batch SET label=? WHERE n=81', params=["qualified"])])
    assert qualified["database"] == "main" and qualified["committedRows"] == 1 and rows() == [(81,"qualified")]
    assert submit([delete])["committedRows"] == 1 and not rows()
    assert submit([dict(delete,expectedAffectedRows=0)]*100)["executedStatements"] == 100
    print("SQLite：整批确认、参数和顺序绑定、唯一冲突、预期行数、预处理失败、撤权及回读通过")


def check_write(call, pid, db, other):
    def execute(sql, **args):
        return call("execute_sql", connection=pid, sql=sql, **args)

    def rows():
        with closing(sqlite3.connect(db)) as conn:
            return conn.execute("SELECT n, label FROM batch ORDER BY n").fetchall()

    create = "CREATE TABLE batch(n INTEGER UNIQUE, label TEXT)"
    execute(create, error="write_denied")
    change(pid, "write", confirmWrite=True)
    execute(create, database="other", error="database_unavailable")
    for bad in ("SELECT 1", "BEGIN", "PRAGMA foreign_keys=OFF", "ATTACH 'x' AS db", "VACUUM INTO 'x'",
                "DELETE FROM batch; DROP TABLE batch", "CREATE TRIGGER t AFTER DELETE ON batch BEGIN SELECT 1; END",
                "UPDATE batch SET n=0 RETURNING *", "GRANT ALL ON *.* TO test", "KILL QUERY 42"):
        execute(bad, error="write_rejected")
    for params in ([[1]], [2**53], [None]*32767):
        execute(create, params=params, error="invalid_arguments")
    assert execute(create) == dict(preview=False, database="main", affectedRows=0, warnings=0)
    for schema in ("temp", "`temp`", '"TeMp"', "[temp]"):
        execute(f"CREATE TABLE {schema}.copy AS SELECT * FROM main.batch", error="write_rejected")
    with closing(sqlite3.connect(db)) as conn:
        conn.execute("CREATE TRIGGER plain_check AFTER UPDATE ON plain BEGIN SELECT 1; END")
        conn.execute("CREATE TABLE deferred_child(parent INTEGER REFERENCES batch(n) DEFERRABLE INITIALLY DEFERRED)")
    check_transaction(call, pid, rows, other)
    execute("CREATE INDEX batch_label ON batch(label)")
    execute("ALTER TABLE batch ADD COLUMN note TEXT")
    execute("ALTER TABLE batch RENAME COLUMN note TO memo")
    execute("ALTER TABLE batch RENAME COLUMN memo TO note")
    values = [v for n in range(1000) for v in (n,"pending")]
    bulk = "INSERT INTO batch(n,label) VALUES " + ",".join(["(?,?)"]*1000)
    assert execute(bulk, params=values)["affectedRows"] == 1000
    assert execute("UPDATE batch SET label=? WHERE n<?",params=["done",500])["affectedRows"] == 500
    assert rows() == [(n, "done" if n < 500 else "pending") for n in range(1000)]
    assert execute("DELETE FROM batch WHERE n>=0")["affectedRows"] == 1000
    payload = "do_not_log'; DROP TABLE batch; --"
    insert = "INSERT INTO batch(n,label) VALUES (?,?),(?,?),(?,?)"
    execute(insert, params=[0], error="invalid_arguments")
    assert execute(insert, params=[1,payload,2,"ok",3,None])["affectedRows"] == 3
    assert rows() == [(1,payload),(2,"ok"),(3,None)]
    execute("INSERT INTO batch(n) VALUES (4),(1)", error="write_failed")
    assert len(rows()) == 3
    assert execute("UPDATE batch SET label=upper(?) WHERE n IN (?,?)", params=["group",1,2])["affectedRows"] == 2
    assert execute("INSERT INTO batch(n,label) SELECT n+10,label FROM batch")["affectedRows"] == 3
    assert execute("DELETE FROM batch WHERE n>10")["affectedRows"] == 3
    assert execute("INSERT INTO batch(n,label) VALUES(3,'up') ON CONFLICT(n) DO UPDATE SET label='new'")["affectedRows"] == 1
    assert execute("REPLACE INTO batch(n,label) VALUES (1,'one')")["affectedRows"] == 1
    assert execute("WITH ids AS (SELECT 2) UPDATE batch SET label='two' WHERE n IN (SELECT * FROM ids)")["affectedRows"] == 1
    assert rows() == [(1,"one"),(2,"two"),(3,"new")]
    for tool in ("run_query", "start_query"):
        call(tool, connection=pid, sql="DELETE FROM batch", error="read_rejected")
    sql = "UPDATE batch SET label=? /* WHERE */"
    plan = execute(sql, params=[payload])
    assert plan["preview"] and plan["expiresIn"] == 60 and len(rows()) == 3
    assert rpc("audit")[0]["action"] == "preview_execute_sql"
    token = plan["confirmation"]
    execute(sql, params=[payload], confirmation=token, via=other, error="confirmation_invalid")
    execute(sql, params=["different"], confirmation=token, error="confirmation_invalid")
    execute(sql, params=[payload], confirmation=token, error="confirmation_invalid")
    assert rows()[0] == (1,"one")
    token = execute(sql, params=[payload])["confirmation"]
    assert execute(sql, params=[payload], confirmation=token)["affectedRows"] == 3
    execute(sql, params=[payload], confirmation=token, error="confirmation_invalid")
    assert all(v == payload for _,v in rows())
    for ddl in ("DROP INDEX batch_label", "ALTER TABLE batch DROP COLUMN note"):
        plan = execute(ddl)
        assert plan["preview"] and not execute(ddl, confirmation=plan["confirmation"])["preview"]
    token = execute("DELETE FROM batch")["confirmation"]
    change(pid, "read")
    change(pid, "write", confirmWrite=True)
    execute("DELETE FROM batch", confirmation=token, error="confirmation_invalid")
    assert len(rows()) == 3
    plan = execute("DROP TABLE batch")
    assert plan["preview"] and len(rows()) == 3
    assert not execute("DROP TABLE batch", confirmation=plan["confirmation"])["preview"]
    assert "do_not_log" not in str(rpc("activity")) and "do_not_log" not in str(rpc("audit"))
    copy = rpc("save", profile={**rpc("list")[1], "name":"copy"})
    assert copy["mcpScope"] == "off" and not copy["mcp"]
    readonly = rpc("save", profile=dict(sqlite=str(db), name="Readonly", readonly=True))
    rejected("permissions", scope="write", confirmWrite=True, targets=[target(readonly["id"])])
    rpc("presentation", id=pid, revision=0, viewRevision=0, name="Analytics", mode="Auto", environment="Production")
    assert target(pid)["expectedScope"] == "write"
    change(pid, "read")
    execute(create, error="write_denied")
    print("SQLite：批量增删改、绑定、UPSERT、DDL、破坏性确认与权限失效通过")


def check_batch_reads(call, pid, other, specs):
    def run(**args):
        return call("run_query", connection=pid, **args)

    jobs = [dict(sql="SELECT ? AS token, 'a;?' AS literal", params=["do_not_log"]),
            dict(sql="SELECT n FROM seq WHERE n<=? ORDER BY n", params=[5], limit=2),
            dict(sql="SELECT 7 AS empty WHERE 0")]
    for bad in [dict(), dict(sql="SELECT 1", statements=jobs), dict(params=[], statements=jobs),
                dict(statements=jobs, offset=0), dict(statements=jobs, limit=1), dict(statements=[]),
                dict(statements=jobs*11), dict(statements=[dict(sql="SELECT 1", database="other")]),
                dict(statements=[dict(sql="SELECT 1", expectedAffectedRows=1)]),
                dict(statements=[dict(sql="SELECT ?", params=[1]*1000)]),
                dict(statements=[dict(sql="SELECT 1".ljust(1<<19))]*3)]:
        run(**bad, error="invalid_arguments")
    for name in ("run_query", "start_query"):
        failure = call(name, connection=pid, statements=[jobs[0], dict(sql="DELETE FROM seq")], error="read_rejected")
        assert failure["failedAt"] == 2
        failure = call(name, connection=pid, statements=[jobs[0],dict(sql="SELECT ?")], error="invalid_arguments")
        assert failure["failedAt"] == 2 and "task" not in failure
    def defaults(name):
        return {key:field["default"] for key,field in specs[name]["inputSchema"]["properties"].items() if "default" in field}
    single = run(sql="SELECT 1", **defaults("run_query"))
    assert single["limit"] == 500 and single["offset"] == 0
    assert run(statements=jobs, **defaults("run_query"))["statementCount"] == 3
    response = run(statements=jobs, timing=True)
    assert response["statementCount"] == 3 and response["done"] and response["timing"]["connection"] == "sqlite"
    first, second, empty = response["results"]
    assert first["rows"] == [["[redacted]", "a;?"]] and first["redactedColumns"] == ["token"]
    assert second["rows"] == [["1"],["2"]] and second["cachedRows"] == 5 and second["nextOffset"] == 2
    assert not second["sourceTruncated"] and empty["columns"] == ["empty"] and not empty["rows"]
    task = response["task"]
    assert call("get_query", connection=pid, task=task, **defaults("get_query"))["results"] == response["results"]
    call("get_query", via=other, connection=pid, task=task, resultIndex=2, error="unknown_task")
    for bad in (dict(resultIndex=0), dict(resultIndex=4), dict(offset=1)):
        call("get_query", connection=pid, task=task, error="invalid_arguments", **bad)
    page = call("get_query", connection=pid, task=task, resultIndex=2, offset=2, compact=True)
    assert page["rows"] == [["3"],["4"],["5"]] and page["index"] == 2 and not page["hasMore"]
    token = call("start_query", connection=pid, statements=jobs)["task"]
    for _ in range(200):
        poll = call("get_query", connection=pid, task=token)
        if poll["done"]:
            assert poll["results"][1]["rows"] == second["rows"]
            break
        time.sleep(.01)
    else:
        raise TimeoutError("Batch read did not finish")
    partial = run(statements=[jobs[0],dict(sql="SELECT missing FROM things"),jobs[2]], error="column_unavailable")
    assert partial["failedAt"] == 2 and [r["status"] for r in partial["results"]] == ["success","failed","not_executed"]
    prior = call("get_query", connection=pid, task=partial["task"], resultIndex=1, timing=True)
    assert prior["rows"] == first["rows"] and prior["timing"]["connection"] == "sqlite"
    assert prior["timing"]["driverUs"] >= prior["timing"]["firstRowUs"]
    assert "do_not_log" not in str(partial)
    call("get_query", connection=pid, task=partial["task"], resultIndex=2, error="invalid_arguments")
    failed = run(statements=[jobs[0],dict(sql="SELECT payload FROM oversized")], error="result_too_large")
    assert failed["results"][1]["status"] == "failed"
    wide = run(statements=[dict(sql="SELECT padding FROM big")]*5)
    assert len(json.dumps(wide)) < 4 << 20 and wide["results"][-1]["deferred"]
    assert len(call("get_query", connection=pid, task=wide["task"], resultIndex=5)["rows"][0][0]) == 1000000
    limited = run(statements=[dict(sql="SELECT n FROM seq"),jobs[0]], error="result_too_large")
    assert limited["results"][0]["sourceTruncated"] and limited["results"][1]["status"] == "not_executed"
    assert call("get_query", connection=pid, task=limited["task"], resultIndex=1, offset=49999)["count"] == 1
    print("MCP batch: validation, per-set masking, paging, async ownership, partial error and capture limit OK")


def check_reads(call, pid):
    def read(tool, **args):
        return call(tool, connection=pid, **args)
    hostile = "O'Neil; -- ? \\ 中文"
    r = read("run_query", sql="SELECT ?,?, ?, ?, ?, '?' /* ? */", params=[hostile, 2, 1.25, False, None])
    assert r["rows"] == [[hostile, "2", "1.25", "0", None, "?"]]
    stats = read("run_query", sql="""
        SELECT strftime('%Y-%m-%d',datetime(?,'unixepoch')) AS day,
               COUNT(DISTINCT n) AS participants, SUM(CASE WHEN n<=? THEN 1 ELSE 0 END) AS grants
        FROM (SELECT n FROM seq WHERE n<=?) s GROUP BY day ORDER BY day, grants DESC""", params=[946684800, 5, 20])
    assert stats["rows"] == [["2000-01-01", "20", "5"]]
    math = read("run_query", sql="""
        SELECT sqrt(?) = 3, floor(3.25) = 3, pi() > 3, acos(1) = 0,
               mod(7, 4) = 3, trunc(-3.5) = -3, pow(2, 3) = 8, sqrt(-1)""", params=[9])
    assert math["rows"] == [["1"] * 7 + [None]]
    doc = read("run_query", sql="SELECT json_group_array(value) FROM json_each(json_set('{}', '$.n', ?))", params=[7])
    assert doc["rows"] == [["[7]"]]
    for sql, reason in [("SELECT @@hostname", "variable"), ("SELECT CURRENT_USER()", "function"),
                        ("SELECT CONNECTION_ID()", "function"), ("SELECT load_extension(?)", "function")]:
        issue = read("run_query", sql=sql, error="read_rejected")
        assert issue["reason"] == reason and issue["position"] == 8
    masked = read("run_query", sql="SELECT ? AS api_token", params=["do_not_log"])
    assert masked["rows"] == [["[redacted]"]] and "do_not_log" not in str(masked)
    read("run_query", sql="SELECT ?", params=[1, 2], error="invalid_arguments")
    denied = read("run_query", sql="SELECT ?; SELECT 2", params=[1], error="read_rejected")
    assert denied["reason"] == "multiple_statements" and denied["position"] == 11
    prefix = "/* 查询 👋 */ SELECT "
    for tool in ("run_query", "start_query", "explain_query"):
        issue = read(tool, sql=prefix + "private_helper(?)", params=["do_not_log"], error="read_rejected")
        assert issue["reason"] == "function" and issue["position"] == len(prefix) + 1
        assert "private_helper" not in str(issue)
    issue = read("explain_query", sql=" /*注释*/ DELETE FROM t", error="read_rejected")
    assert issue["reason"] == "plan" and issue["position"] == len(" /*注释*/ ") + 1
    aggregate = "SELECT COUNT(*) AS events FROM (SELECT ? AS n) HAVING (events > 0); -- 追踪;"
    assert read("run_query", sql=aggregate, params=[1])["rows"] == [["1"]]
    assert read("run_query", sql='WITH "x"("n") AS (SELECT 42) SELECT "n" FROM "x"')["rows"] == [["42"]]
    assert read("run_query", sql='WITH "threads" AS (SELECT 42) SELECT * FROM "threads"')["rows"] == [["42"]]
    for sql in ("WITH [with]([group]) AS (SELECT 42) SELECT [group] FROM [with]",
                "WITH quoted(quoted) AS (SELECT 42) SELECT quoted FROM quoted"):
        assert read("run_query", sql=sql)["rows"] == [["42"]]
    query = ("WITH input(n) AS (SELECT ? UNION ALL SELECT ?), sums(s) AS "
             "(SELECT SUM(n) FILTER (WHERE n > 0) FROM input) SELECT s, 'C:\\tmp' FROM sums")
    assert read("run_query", sql=query, params=[12, 30])["rows"] == [["42", "C:\\tmp"]]
    for invalid in (None, {}, [[1]], [2**53], [{}], [0]*1000):
        read("run_query", sql="SELECT ?", params=invalid, error="invalid_arguments")
    r = read("run_query", sql="SELECT n FROM seq ORDER BY n LIMIT ?", params=[6], offset=2, limit=2)
    assert r["rows"] == [["3"],["4"]] and r["nextOffset"] == 4
    assert "timing" not in r
    page = read("get_query", task=r["task"], offset=4, timing=True)
    assert page["rows"] == [["5"],["6"]] and page["timing"]["connection"] == "sqlite"
    timing = page["timing"]
    assert timing["connectionState"] == "sqlite" and 0 <= timing["connectUs"] <= timing["setupUs"]
    assert timing["poolWaitUs"] == timing["resetUs"] == timing["restoreUs"] == 0
    again = read("get_query", task=r["task"], offset=4, timing=True)["timing"]
    assert all(again[k] == v for k, v in timing.items() if k != "pageUs")
    assert 0 <= page["timing"]["firstRowUs"] <= page["timing"]["driverUs"]
    empty = read("run_query", sql="SELECT 1 WHERE 0", timing=True, compact=True)
    assert "firstRowUs" not in empty["timing"] and "ms" not in empty and not empty["rows"]
    read("run_query", sql="SELECT 1", timing="on", error="invalid_arguments")
    sample = read("sample_table", table="seq", limit=1, offset=1)
    assert sample["rows"] == [["2"]] and sample["offset"] == 1
    assert read("explain_query", sql="SELECT n FROM seq WHERE n=?", params=[2])["rows"]
    full_sql = "SELECT 1".ljust(1 << 20)
    assert read("explain_query", sql=full_sql)["rows"]
    read("explain_query", sql=full_sql + " ", error="invalid_arguments")
    task = read("start_query", sql="SELECT ?", params=[hostile])["task"]
    for _ in range(100):
        result = read("get_query", task=task)
        if result["done"]:
            assert result["rows"] == [[hostile]]
            break
        time.sleep(.01)
    else:
        raise TimeoutError("MCP bound result missing")
    assert read("count_rows",table="seq")["rows"] == [["50001"]]
    assert read("get_table_ddl",table="things")["rows"] == read("show_create_table",table="things")["rows"]
    assert read("server_info")["rows"][0][0]
    assert read("list_triggers")["rows"] == []
    assert "CREATE VIEW" in read("get_routine_definition", type="view", name="view_things")["rows"][0][0]
    read("get_routine_definition",type="view",name="things",error="table_unavailable")
    read("get_routine_definition",type="trigger",name="missing",error="definition_unavailable")
    failed = read("get_query_history")["queries"][0]
    assert failed["done"] and failed["error"] and failed["count"] == 0
    read("get_routine_definition",type="table",name="things",error="invalid_arguments")
    for name in ("list_procedures", "list_functions", "table_sizes", "process_list"):
        read(name,error="unsupported_engine")
    read("kill_query",process_id=1,error="unsupported_engine")
    print("MCP SQLite: positional values, offsets, async reads, DDL, views and exact count OK")


def operations(pid, *, via=rpc, **values):
    p = next(p for p in via("list") if p["id"] == pid)
    old = p["mcpOperations"]
    return dict(id=pid,revision=p["revision"],viewRevision=p["viewRevision"],accessRevision=p["accessRevision"],
                expected=old,operations={**old,**values}, confirm=any(v and not old[k] for k,v in values.items()))


def check_exports(call, pid, home, other):
    root = home / "Exports"
    def export(sql="SELECT api_token,id FROM things", **args):
        return call("export_results", connection=pid, sql=sql, **args)
    export(error="operation_denied")
    grant = operations(pid,exportResults=True)
    rejected("mcpOperations",**dict(grant,confirm=False))
    rejected("mcpOperations",**operations(pid,processList=True))
    rpc("mcpOperations",**grant)
    rejected("mcpOperations",**grant)
    assert "mcpOperations" not in (home/"connections.json").read_text()
    for path in ("../leak.json", "a/b.json", "dir\\x.json", "/tmp/bad.json", ".hidden.json", "file.txt"):
        export(path=path,error="invalid_arguments")
    export(sql="DELETE FROM things",error="read_rejected")
    plan = export(path="safe.json")
    assert plan["preview"] and not root.exists()
    assert rpc("audit")[0]["action"] == "preview_export_results"
    export(via=other,path="safe.json",confirmation=plan["confirmation"],error="confirmation_invalid")
    export(path="changed.json",confirmation=plan["confirmation"],error="confirmation_invalid")
    export(path="safe.json",confirmation=plan["confirmation"],error="confirmation_invalid")
    assert not root.exists()
    token = export(path="safe.json")["confirmation"]
    assert export(path="safe.json",confirmation=token)["rowsExported"] == 1
    export(path="safe.json",confirmation=token,error="confirmation_invalid")
    file = root/"safe.json"
    assert file.stat().st_mode & 0o777 == 0o600 and root.stat().st_mode & 0o777 == 0o700
    assert json.loads(file.read_bytes()) == {"columns":["api_token","id"],"rows":[["[redacted]","1"]]}
    token = export(path="safe.json")["confirmation"]
    export(path="safe.json",confirmation=token,error="operation_failed")
    (root/"existing.json").symlink_to(file)
    token = export(path="existing.json")["confirmation"]
    export(path="existing.json",confirmation=token,error="operation_failed")
    (root/"existing.json").unlink()
    csv_sql = "SELECT ? AS `=head`, ? AS value, NULL AS other"
    values = ["=1+2", 'a,\n"b"']
    plan = export(csv_sql, params=values, format="csv")
    export(csv_sql, params=[1,2], format="csv", confirmation=plan["confirmation"], error="confirmation_invalid")
    plan = export(csv_sql, params=values, format="csv")
    done = export(csv_sql, params=values, format="csv", confirmation=plan["confirmation"])
    assert not done["preview"] and done["path"] == plan["path"]
    with (home/done["path"]).open(newline="") as stream:
        assert list(csv.reader(stream)) == [["'=head","value","other"],["'=1+2",'a,\n"b"',""]]
    many = "SELECT n FROM seq ORDER BY n LIMIT 2001"
    plan = export(sql=many)
    done = export(sql=many,confirmation=plan["confirmation"])
    assert done["rowsExported"] == 2001 and json.loads((home/done["path"]).read_bytes())["rows"][-1] == ["2001"]
    too_many = "SELECT n FROM seq"
    plan = export(sql=too_many)
    export(sql=too_many,confirmation=plan["confirmation"],error="result_too_large")
    assert not (home/plan["path"]).exists() and not list(root.glob("*.part"))
    failed = call("get_query_history", connection=pid)["queries"][0]
    assert failed["action"] == "export_results" and failed["done"] and failed["error"]
    empty = "SELECT id, id FROM things WHERE 0"
    plan = export(sql=empty)
    done = export(sql=empty, confirmation=plan["confirmation"])
    assert done["rowsExported"] == 0
    assert json.loads((home/done["path"]).read_bytes()) == {"columns": ["id", "id"], "rows": []}
    success = call("get_query_history", connection=pid)["queries"][0]
    assert success["action"] == "export_results" and success["done"] and not success["error"]
    # 在预览后通过临时目录模拟目标目录被换成软链。不可向链接指向的目录发布。
    plan = export(path="link.json")
    original = home/"original-exports"
    assert not original.exists()
    root.rename(original)
    try:
        root.symlink_to(original, target_is_directory=True)
        export(path="link.json", confirmation=plan["confirmation"], error="operation_failed")
        assert not (original/"link.json").exists()
    finally:
        if root.is_symlink() and root.readlink() == original:
            root.unlink()
        original.rename(root)
    token = export()["confirmation"]
    change(pid,"schema")
    change(pid,"read")
    export(error="operation_denied")
    rpc("mcpOperations",**operations(pid,exportResults=True))
    export(confirmation=token,error="confirmation_invalid")
    rpc("mcpOperations",**operations(pid,exportResults=False))
    assert "do_not_log" not in file.read_text() and "confirmation" not in str(rpc("audit"))
    print("MCP exports: explicit grant, one-use preview, masking, CSV, no clobber, clipping and revocation OK")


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
    def call(name, /, *, error=None, via=send, **args):
        reply = via(frame("tools/call", name=name, arguments=args))["result"]
        assert reply["isError"] == bool(error), (name, reply)
        data = reply["structuredContent"]
        assert data == json.loads(reply["content"][0]["text"])
        if error:
            assert data["code"] == error and data["hint"], (name, data)
            assert "do_not_log" not in str(reply) and str(home) not in str(reply)
        return data

    specs = {t["name"]: t for t in send(frame("tools/list"))["result"]["tools"]}
    assert len(specs) == 31 and "write_row" not in specs
    assert {"get_table_ddl", "count_rows", "table_sizes", "list_views", "list_functions", "list_procedures",
            "list_triggers", "get_routine_definition", "server_info", "process_list", "kill_query", "export_results"} <= specs.keys()
    assert {n for n,t in specs.items() if not t["annotations"]["readOnlyHint"]} == {"execute_sql", "kill_query", "export_results"}
    for name in ("run_query", "start_query", "explain_query", "export_results", "execute_sql"):
        assert specs[name]["inputSchema"]["properties"]["params"]["type"] == "array"
    for name in ("run_query", "start_query", "execute_sql"):
        schema = specs[name]["inputSchema"]
        assert schema["required"] == ["connection"]
        items = schema["properties"]["statements"]
        assert items["maxItems"] == (100 if name == "execute_sql" else 32)
        assert items["items"]["required"] == ["sql"] and not items["items"]["additionalProperties"]
    assert specs["get_query"]["inputSchema"]["properties"]["resultIndex"]["minimum"] == 1
    assert specs["execute_sql"]["annotations"]["destructiveHint"]
    assert specs["execute_sql"]["inputSchema"]["properties"]["params"]["maxItems"] == 32766
    for name in ("run_query", "get_query"):
        timing = specs[name]["outputSchema"]["properties"]["timing"]["properties"]
        assert set(timing["connectionState"]["enum"]) == {
            "sqlite", "fresh", "ready", "resetReady", "resetWait", "resetInline"}
        for key in ("poolWaitUs", "connectUs", "resetUs", "restoreUs"):
            assert timing[key] == {"type": "integer", "minimum": 0}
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
    for key in ["save", "importConnections", "connectionLibrary", "unlock", "permissions"]:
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
        set_scope(rpc, p["id"], "read")
    check_connection_writes(call, other, pid, locked["id"], home)
    item = call("list_connections", keyword="analyt")["connections"][0]
    assert item == dict(id=pid, name="Analytics", engine="sqlite", readOnly=True, locked=False,
                        database="main", environment="Testing", scope="read",
                        operations=dict(processList=False,killQuery=False,exportResults=False))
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
    assert "elapsedMs" not in recent
    desktop = rpc("activity")[0]
    assert desktop["action"] == "list_tables" and desktop["connection"] == pid
    assert desktop["done"] and not desktop["error"] and "task" not in desktop
    assert desktop["age"] >= 0 and desktop["elapsedMs"] >= 0
    assert rpc("activity")[0]["elapsedMs"] == desktop["elapsedMs"]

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
                 dict(limit=0), dict(limit=1001), dict(limit="1"), dict(limit=None), dict(offset=-1)]:
        call("sample_table", connection=pid, table="things", error="invalid_arguments", **args)
    for args in [dict(limit=401), dict(offset=-1), dict(offset=1.2), dict(offset=2**32)]:
        call("list_tables", connection=pid, error="invalid_arguments", **args)
    assert call("run_query", connection=pid, sql="SELECT count(*) FROM things")["rows"] == [["1"]]
    check_reads(call, pid)
    check_batch_reads(call, pid, other, specs)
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
    check_exports(call, pid, home, other)
    check_write(call, pid, db, other)
    assert "do_not_log" not in str(rpc("audit"))
    set_scope(rpc, pid, "off")
    call("get_query", connection=pid, task=token, error="not_shared")
    assert rpc("list")[1]["database"] == saved["database"]
    print("31 MCP tools OK. 521+ table paging, field and FK search, database selection, masking, "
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
