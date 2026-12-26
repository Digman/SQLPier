"""Exercise the shipped MCP stdio client against a private service and synthetic data."""

from contextlib import closing, contextmanager
import json
from pathlib import Path
from select import select
import sqlite3
import subprocess
import tempfile
import time

from integration import BIN, ENV, frame, rpc
from transport import stop_fixture


@contextmanager
def bridge(binary=BIN, env=ENV, timeout=10):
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
        reply = send(frame("initialize", protocolVersion="2025-11-25"))
        assert reply is not None
        init = reply["result"]
        assert init["protocolVersion"] == "2025-11-25"
        assert "list_connections" in init["instructions"] and "untrusted" in init["instructions"]
        send(dict(jsonrpc="2.0", method="notifications/initialized"))
        yield send
    finally:
        stdin.close()
        stdout.close()
        stop_fixture(child)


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
    assert len(specs) == 17
    assert all(t["annotations"]["readOnlyHint"] and
               t["inputSchema"]["additionalProperties"] is False for t in specs.values())
    assert "columns" in specs["sample_table"]["inputSchema"]["properties"]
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
            CREATE TABLE oversized(payload TEXT);
            INSERT INTO oversized VALUES(printf('%04500000d', 1));
        """)
        for i in range(521):
            conn.execute(f"CREATE TABLE part_{i:04d} (record_id INTEGER)")
        conn.execute("CREATE TABLE parts_extra(record_id INTEGER)")
        conn.execute("CREATE TABLE wide (" + ",".join(f"c{i} INTEGER" for i in range(501)) + ")")
        conn.commit()
    saved = rpc("save", profile=dict(sqlite=str(db), name="Analytics", environment="Testing"))
    pid = saved["id"]
    locked = rpc("save_locked", profile=dict(name="Remote", host="db.example.invalid",
                                             user="reader", database="reporting"))
    for p in [saved, locked]:
        rpc("permission", id=p["id"], enabled=True, revision=0)
    item = call("list_connections", keyword="analyt")["connections"][0]
    assert item == dict(id=pid, name="Analytics", engine="sqlite", readOnly=True, locked=False,
                        database="main", environment="Testing")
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
    assert call("sample_table", connection=pid, table=table, columns=["odd`'"])["rows"] == [["payload"]]
    assert call("describe_table", connection=pid, table="wide", offset=500)["rows"][0][1] == "c500"
    call("compare_schema", connection=pid, table="wide", other_table="wide", error="result_too_large")
    call("compare_schema", connection=pid, table="missing", other_table="missing", error="table_unavailable")
    assert "VIEW" in call("show_create_table", connection=pid, table="view_things")["rows"][0][0]
    assert call("list_indexes", connection=pid, table="things")["rows"][0][1] == "idx_tid"
    fk = call("list_foreign_keys", connection=pid, table="things")["rows"][0]
    assert fk[2:5] == ["owners", "owner_id", "id"]
    sample = call("sample_table", connection=pid, table="things", columns=["说明", "api_token"], limit=1)
    assert sample["rows"] == [["中文", "[redacted]"]] and sample["redactedColumns"] == ["api_token"]
    assert "do_not_log" not in str(sample)
    assert sample["sample"] and sample["limit"] == 1 and "total" not in sample
    info = call("compare_schema", connection=pid, table="projected", other_table="plain")
    assert info["scope"] == "describe_table" and "generated" in info["note"]
    assert "GENERATED" in call("show_create_table", connection=pid, table="projected")["rows"][0][0]
    call("run_query", connection=pid, sql="SELECT payload FROM oversized", error="result_too_large")
    assert call("explain_query", connection=pid, sql="SELECT id FROM things")["rows"]
    call("run_query", connection=pid, sql="DELETE FROM things", error="read_rejected")
    call("run_query", connection=pid, sql="SELECT * FROM do_not_log", error="table_unavailable")
    call("sample_table", connection=pid, table="things", columns=["do_not_log"], error="column_unavailable")
    call("sample_table", connection=pid, table="things`; DROP TABLE things;--", error="table_unavailable")
    for args in [dict(columns=[]), dict(columns=[1]), dict(columns=["id", "id"]),
                 dict(columns=["x"] * 33), dict(columns=["a\\b"]), dict(limit=True),
                 dict(limit=0), dict(limit=51), dict(limit="1"), dict(limit=None), dict(offset=0)]:
        call("sample_table", connection=pid, table="things", error="invalid_arguments", **args)
    for args in [dict(limit=401), dict(offset=-1), dict(offset=1.2), dict(offset=2**32)]:
        call("list_tables", connection=pid, error="invalid_arguments", **args)
    assert call("run_query", connection=pid, sql="SELECT count(*) FROM things")["rows"] == [["1"]]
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
    assert "do_not_log" not in str(rpc("audit"))
    rpc("permission", id=pid, enabled=False)
    call("get_query", connection=pid, task=token, error="not_shared")
    assert rpc("list")[1]["database"] == saved["database"]
    print("17 MCP tools OK. 521+ table paging, field and FK search, database selection, masking, "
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
