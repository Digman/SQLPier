"""Public CLI contracts. Only temporary profiles, databases and private service sockets."""
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import secrets
from select import select
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import termios
import time
from contextlib import ExitStack, contextmanager, closing
from unicodedata import east_asian_width
from uuid import uuid4

from integration import BIN, ENV, LEASES, LOCAL_BRIDGE, execute, frame, isolated_server, mcp, page, rpc
from mcp_access import set_scope
from transport import stop_fixture


def run(*cmd, data="", success=True):
    result = subprocess.run([BIN, *cmd], env=ENV, input=data, text=True,
                            capture_output=True, timeout=15)
    assert (result.returncode == 0) == success, (cmd[:2], result.returncode, result.stderr[:300])
    return result


def result(*cmd, data=""):
    reply = run(*cmd, data=data)
    assert not reply.stderr
    value = json.loads(reply.stdout)
    assert value["version"] == 1 and "lease" not in value and "workspace" not in value
    return value


def failure(*cmd, data=""):
    reply = run(*cmd, data=data, success=False)
    assert not reply.stdout
    value = json.loads(reply.stderr)
    assert value["version"] == 1 and value["message"]
    return value["code"]


def readable(stream, timeout=6):
    assert select([stream], [], [], timeout)[0], "Missing CLI response"
    return json.loads(stream.readline())


def preflight(root):
    help_text = run("--help").stdout
    assert "agent" not in help_text and "write" in help_text and "Interactive terminal" in help_text
    version = run("--version").stdout
    assert len(version.splitlines()) == 1 and "(CLI protocol 2)" in version
    assert run("-V").stdout == version
    assert run().stdout == run(data="SELECT 1;").stdout == help_text
    assert run("-h").stdout == run("help").stdout == help_text
    assert "EXAMPLES" in help_text and "sqlpier help" in help_text and "\x1b" not in help_text
    for path in ("query", "write", "start", "shell", "copy", "connections", "connections add",
                 "connections import", "connections export", "connections reload", "ls", "dbs",
                 "serve", "ping", "status", "stop", "mcp", "rpc", "list", "audit"):
        words = path.split()
        page = run("help", *words).stdout
        assert page == run(*words, "-h").stdout == run(*words, "--help").stdout, path
        assert "USAGE" in page and "EXAMPLE" in page and page != help_text, path
        if path == "copy":
            assert "copy" in help_text and "--request" in page and "--yes" not in page
            assert '{"sourceConnection":"src"' in page and '"confirmation"' in page
            assert "copyReceipt" in page and "REBUILD N CODE" in page and "130" in page
            assert "8 MiB" in page and "copy_confirmation_too_large" in page
        if path in ("query", "start"):
            example = '{"statements":[{"sql":"SELECT 1"},{"sql":"SELECT 2"}]}'
            assert example in page and f"sqlpier {path} -c demo --request" in page
            for body in ('[{"sql":"SELECT ?","params":["private_fixture"]}]',
                         '{"statements":null}', '{"statements":[]}',
                         '{"statements":[{"sql":"SELECT 1","limit":0}]}',
                         json.dumps({"statements": [{"sql":"SELECT 1"}] * 33}),
                         '{"sql":"SELECT 1","statements":[]}',
                         '{"sql":"SELECT 1","sql":"SELECT 2"}'):
                reply = run(path, "-c", "demo", "--request", data=body, success=False)
                error = json.loads(reply.stderr)
                assert not reply.stdout and error["code"] == "invalid_arguments"
                assert example in error["message"] and "1 to 32" in error["message"]
                assert "private_fixture" not in reply.stderr
    assert run("query", "-c", "demo", "--help").stdout == run("help", "query").stdout
    assert run("connections").stdout == run("connections", "help").stdout == run("help", "connections").stdout
    assert run("stop", "-c", "--help").stdout == run("stop", "--", "-h").stdout == run("help", "stop").stdout
    for action in ("stop", "serve", "status", "mcp", "rpc", "page-batch", "--version"):
        assert "Unexpected argument" in run(action, "--hlep", success=False).stderr
    assert run("connections", "export", "-f", "--help").stdout == run("help", "connections", "export").stdout
    assert "--request" in run("connections", "add", "-h").stdout
    assert "confirmation" in run("write", "--help").stdout.lower()
    assert "sqlpier --help" in run("help", "missing", success=False).stderr
    assert run("connections", "missing", "-h", success=False).returncode == 1
    assert not list(root.iterdir()), "Help touched the private service directory"
    error = run("get", "-c", "demo", "invalid", success=False)
    assert "sqlpier --help" in error.stderr and "tools/list" not in error.stderr
    assert run("agent", "connections", "list", success=False).returncode
    assert run("agent", "write", success=False).returncode
    for args in (["query", "-c", "demo", "-e", " "],
                 ["query", "-c", "demo", "-e", "SELECT 1", "--request"],
                 ["-e", "SELECT 1"], ["get", "invalid", "-c", "demo"], ["kill", "0", "-c", "demo"],
                 ["dbs", "--compact", "-d", "main", "-c", "demo"], ["context", "one", "--include-path", "-c", "demo"],
                 ["tables", "-c", "demo", "--offset", "-1"],
                 ["connections", "search", ""], ["connections", "list", "--limit", "401"],
                 ["query", "-c", "demo", "--request"],
                 ["write", "-c", "demo", "--request"], ["shell", "-c", "demo"]):
        assert failure(*args, data="{}") == "invalid_arguments", args
    for item in ('{"sql":"DELETE FROM sample","sql":"DELETE FROM other"}',
                 '{"sql":"DELETE FROM sample","expectedAffectedRows":null}'):
        assert failure("write", "-c", "demo", "-d", "main", "--request",
                       data='{"statements":[' + item + "]}") == "invalid_arguments"
    for item in ('{"profile":{"readonly":true,"readonly":false}}',
                 '{"profile":{"name":"test"},"profile":{"name":"other"}}',
                 '{"profile":{"databases":[1]}}', '{"profile":{"readonly":"false"}}',
                 '{"profile":{"port":65536}}', '{"profile":{},"password":"a","password":"b"}'):
        assert failure("connections", "add", "--request", data=item) == "invalid_arguments"
    assert failure("connections", "remove", "demo", "--request",
                   data='{"revision":1,"revision":0,"viewRevision":0}') == "invalid_arguments"
    mapping = {"from": "shop", "to": "archive"}
    plan = dict(sourceConnection="source", targetConnection="target", mappings=[mapping])
    assert failure("copy", "--request", data=json.dumps(plan).ljust((8 << 20) + 1)) == "invalid_arguments"
    for flag in ("--tables", "--mode", "--target-connection", "--map", "--except", "-c",
                 "--existing", "--conflict", "--source-connection"):
        assert failure("copy", "--request", flag, "ignored", data=json.dumps(plan)) == "invalid_arguments"
    for flag in ("--yes", "--confirm", "--create", "--request"):
        assert failure("copy", "--request", flag, data=json.dumps(plan)) == "invalid_arguments"
    for patch in (dict(mode="invalid"), dict(confirm=True), dict(mode=None), dict(unknown=True),
                  dict(mappings=[]), dict(mappings=[["shop", "archive"]]), dict(targetConnection="source"),
                  *(dict(mappings=[{**mapping, **options}]) for options in
                    (dict(tables=None), dict(tables=[]), dict(unsupported=[]),
                     {"tables": ["orders"], "except": ["orders"]}))):
        assert failure("copy", "--request", data=json.dumps(dict(plan, **patch))) == "invalid_arguments"
    for body in (json.dumps(["source", "target", "full", "keep", "skip", False, [mapping], False]),
                 json.dumps(plan).replace('"shop"', '"shop", "tables":null, "tables":["orders"]'),
                 json.dumps(plan).replace('"shop"', '"shop", "conflicts":{"t":"stop","t":"update"}'),
                 json.dumps(plan) + " trailing"):
        assert failure("copy", "--request", data=body) == "invalid_arguments"
    for bad in ("", "  ", "a\0b", "a\nb"):
        for key in ("sourceConnection", "targetConnection"):
            assert failure("copy", "--request", data=json.dumps({**plan, key: bad})) == "invalid_arguments"
        for patch in ({"from": bad}, {"to": bad}, {"tables": [bad]}, {"except": [bad]},
                      {"conflicts": {bad: "stop"}}):
            body = json.dumps(dict(plan, mappings=[{**mapping, **patch}]))
            assert failure("copy", "--request", data=body) == "invalid_arguments"
    for change in (dict(mode="data", existing="rebuild"), dict(mode="data", create=True),
                   dict(mappings=[mapping, mapping]), dict(mappings=[dict(mapping, tables=["t", "t"])]),
                   dict(mappings=[dict(mapping, conflicts={"t": "bad"})]),
                   dict(mappings=[dict(mapping, tables=["t"], conflicts={"other": "stop"})]),
                   dict(mappings=[{**mapping, "except": ["t"], "conflicts": {"t": "update"}}])):
        assert failure("copy", "--request", data=json.dumps(dict(plan, **change))) == "invalid_arguments"
    assert not list(root.iterdir()), "Invalid options started a service"


def command_reference():
    reply = rpc("mcp", bridgeProtocol=2, bridge=LOCAL_BRIDGE, request=frame("tools/list"))
    operations = {tool["name"] for tool in reply["result"]["tools"]}
    guide = (Path(__file__).resolve().parents[1] / "docs/CLI.md").read_text()
    table = guide.split("### 命令速查", 1)[1].split("\n## ", 1)[0]
    entries = [row.rsplit("|", 2)[1] for row in table.splitlines() if row.startswith("| ")]
    documented = set(re.findall(r"`([a-z_]+)`", "\n".join(entries)))
    assert operations == documented, operations ^ documented
    print(f"CLI guide covers {len(operations)} registered tools, including aliases", flush=True)


def discovery(root, pid):
    assert json.loads(run("query", "demo", data="SELECT 7").stdout)["rows"] == [["7"]]
    assert result("connections", "test", pid)["rows"] == [[pid, "main", True]]
    assert result("connections", "show", pid)["connections"][0]["id"] == pid
    assert result("connections", "search", "none")["connections"] == []
    page = result("connections", "search", "商城", "--limit", "1")
    assert page["count"] == 1 and page["hasMore"] and page["nextOffset"] == 1
    other = result("connections", "search", "商城", "--offset", "1")
    assert other["count"] == 1 and other["connections"][0]["id"] != page["connections"][0]["id"]
    locked = next(item for item in (other["connections"] + page["connections"]) if item["locked"])
    assert failure("connections", "test", locked["id"])
    assert result("ls") == result("connections", "list")
    assert result("find", "商城")["count"] == 2
    assert result("-c", pid, "-e", "SELECT 2")["rows"] == [["2"]]
    assert result("-c", pid, data="SELECT 3")["rows"] == [["3"]]
    assert failure("query", "-c", locked["id"], "-e", "SELECT 1") == "connection_locked"
    assert mcp("list_connections")["structuredContent"]["connections"] == []
    assert mcp("run_query", connection=pid, sql="SELECT 1")["structuredContent"]["code"] == "not_shared"
    set_scope(rpc, pid, "schema")
    found = result("connections", "search", "商城")
    assert len(found["connections"]) == 2
    assert not any(k in found["connections"][0] for k in ("host", "user", "sqlite", "password"))
    assert str(root) not in str(found)
    assert result("desc", "-c", pid, "sample")["count"] == 2
    assert result("query", "-c", pid, "-e", "SELECT 1")["rows"] == [["1"]]
    assert mcp("run_query", connection=pid, sql="SELECT 1")["structuredContent"]["code"] == "scope_denied"
    set_scope(rpc, pid, "read")
    assert mcp("execute_sql", connection=pid, sql="DELETE FROM sample WHERE id=0")["structuredContent"]["code"] == "write_denied"
    set_scope(rpc, pid, "off")


def reads(pid, database):
    target = ["-c", pid, "-d", database]
    assert any(row[0] == database for row in result("databases", "-c", pid)["rows"])
    tables = result("tables", *target, "--search", "amp")
    assert tables["rows"][0][0] == "sample"
    complete = result("describe", *target, "sample")
    assert complete["count"] == 2
    fields = ["describe", *target, "sample", "--limit", "1"]
    first = result(*fields)
    assert first["hasMore"] and not first["sourceTruncated"] and first["nextOffset"] == 1
    second = result(*fields, "--offset", str(first["nextOffset"]))
    assert not second["truncated"] and second["nextOffset"] is None
    assert first["columns"] == second["columns"] == complete["columns"]
    assert first["rows"] + second["rows"] == complete["rows"]
    stmt = dict(sql="SELECT label FROM sample WHERE id=?", params=[1])
    assert result("explain", *target, "--request", data=json.dumps(stmt))["count"]
    query = ["query", *target]
    assert result(*query, "--request", data=json.dumps(stmt))["rows"] == [["old"]]
    assert result(*query, data="SELECT count(*) FROM sample")["rows"] == [["1"]]
    for sql in ("DELETE FROM sample", "SELECT 1; SELECT 2", "BEGIN"):
        assert failure(*query, "-e", sql)
    assert failure(*query, "--request", data='{"sql":"SELECT 1","connection":"demo"}') == "invalid_arguments"
    assert result("query", "-c", pid, "-d", database, "-e",
                  "SELECT label FROM sample WHERE id=1")["rows"] == [["old"]]


def formatting(root, pid):
    sql = "SELECT 9223372036854775807 AS x, '' AS x, NULL AS x, x'0001' AS b"
    path = root / "example.sql"
    path.write_text(sql)
    target = ["query", "-c", pid]
    data = result(*target, "-f", str(path))
    assert isinstance(data["elapsedMs"], int) and data["elapsedMs"] >= 0
    assert data["columns"] == ["x", "x", "x", "b"]
    assert data["rows"] == [["9223372036854775807", "", None, "base64:AAE="]]
    stmt = json.dumps(dict(sql="SELECT ? AS label", params=["中文|a\n<img>\x1b[31m"]))
    args = [*target, "--request", "--format", "json", "--compact"]
    piped = run(*args, data=stmt).stdout
    assert len(piped.splitlines()) == 1
    master, slave = pty.openpty()
    try:
        subprocess.run([BIN, *args], env=ENV, input=stmt, text=True, stdout=slave, check=True, timeout=8)
        pretty = b""
        while select([master], [], [], 0)[0]:
            pretty += os.read(master, 8192)
        assert b'\n  "rows": [' in pretty and b"\x1b" not in pretty
        decoded = json.loads(pretty)
        assert decoded["rows"] == json.loads(piped)["rows"] == [["中文|a\n<img>\x1b[31m"]]
    finally:
        os.close(slave)
        os.close(master)
    md = run(*target, "--request", "--format", "markdown", data=stmt).stdout
    assert "中文\\|a<br>&lt;img&gt;" in md and "\x1b" not in md and len(md.splitlines()) == 3
    timed = run(*target, "--request", "--timing", "--format", "markdown", data=stmt).stdout
    assert timed.startswith(md + "\nTiming "), timed
    table = run(*target, "--request", "--format", "table", data=stmt).stdout
    assert "中文|a\\n<img>" in table and "\x1b" not in table and " sec)" not in table
    assert result(*target, "-e", "SELECT id FROM sample WHERE id=-1")["rows"] == []
    assert failure(*target, "-d", "other", "-e", "SELECT 1") == "database_unavailable"
    assert failure(*target, "--request", data='{"sql":"SELECT ?","params":[9007199254740992]}')
    large = "甲乙丙" * 80000
    data = result(*target, "--request", data=json.dumps(dict(sql="SELECT ?", params=[large])))
    assert data["rows"] == [[large]] and not data["truncated"]
    ordered = result(*target, "-e", "SELECT id FROM numbers ORDER BY id LIMIT 1800")
    assert [int(row[0]) for row in ordered["rows"]] == list(range(1, 1801))
    path.write_text("SELECT 1; SELECT 2;")
    assert failure(*target, "-f", str(path))
    path.write_text(sql)
    masked = result("query", "-c", pid, "-e", "SELECT label AS api_token FROM sample")
    assert masked["rows"] == [["old"]] and not masked["redactedColumns"]
    set_scope(rpc, pid, "read")
    shared = mcp("run_query", connection=pid, sql="SELECT label AS api_token FROM sample")["structuredContent"]
    assert shared["rows"] == [["[redacted]"]] and shared["redactedColumns"] == ["api_token"]
    set_scope(rpc, pid, "off")
    for total in (1401, 50000, 50001):
        sql = "SELECT id FROM numbers WHERE id<=? ORDER BY id"
        before = rpc("auditPage", connection=pid)["rows"][0]["id"]
        data = result("query", "-c", pid, "--request", data=json.dumps(dict(sql=sql, params=[total])))
        assert data["count"] == min(50000, total)
        assert [int(row[0]) for row in data["rows"]] == list(range(1, data["count"]+1))
        assert data["sourceTruncated"] == data["truncated"] == (total > 50000)
        assert data["hasMore"] is False and data["nextOffset"] is None
        if total < 2000:
            events = [row for row in rpc("auditPage", connection=pid)["rows"] if row["id"] > before]
            assert sum(row["action"] == "start_query" for row in events) == 1
            assert all(row["source"] == "cli" for row in events)
            assert rpc("auditPage", connection=pid, search="CLI")["rows"][0]["source"] == "cli"


def catalog(pid, database):
    target = ["-c", pid, "-d", database]
    lite = database == "main"
    assert result("dbs", "-c", pid)["rows"]
    assert result("tables", *target, "--search", "sample amp", "--match", "all")["rows"]
    assert result("columns", *target, "sample label", "--match", "all")["rows"]
    assert result("columns", *target, "does_not_exist")["rows"] == []
    assert bool(result("ddl", *target, "sample")["rows"])
    assert "sample_view" in str(result("views", *target)["rows"])
    assert "sample_trigger" in str(result("triggers", *target)["rows"])
    for kind in ("trigger", "view"):
        assert result("definition", *target, kind, "sample_" + kind)["rows"]
    if lite:
        for cmd in ("functions", "procedures", "sizes", "processes"):
            assert failure(cmd, "-c", pid) == "unsupported_engine"
        assert failure("kill", "-c", pid, "1") == "unsupported_engine"
    else:
        assert result("sizes", *target)["count"] >= 2
        for kind in ("procedure", "function"):
            assert "sample_" + kind in str(result(kind + "s", *target)["rows"])
            assert result("definition", *target, kind, "sample_" + kind)["rows"]
        assert result("processes", "-c", pid)["columns"] == ["ID", "USER", "DB", "COMMAND", "TIME", "STATE"]
        assert result(*target, "-e", "SHOW PROCESSLIST")["count"]
        assert failure("kill", "-c", pid, "4294967295") == "operation_failed"
    assert result("count", *target, "sample")["rows"] == [["1"]]
    assert result("server-info", "-c", pid)["rows"]
    assert result("indexes", *target, "child")["rows"]
    assert result("foreign-keys", *target, "child", "--direction", "outgoing")["count"] == 1
    assert result("foreign-keys", *target, "sample", "--direction", "both")["count"] == 1
    context = ["context", *target, "child", "sample", "--include-path", "--include-ddl", "--compact"]
    ctx = result(*context)
    assert len(ctx["path"]) == 1 and ctx["tables"][0]["ddl"] and ctx["formats"]
    cached = result(*context, "--if-fingerprint", ctx["fingerprint"])
    assert cached["unchanged"] and not cached["tables"]
    assert result("compare", *target, "sample", "sample", "--other-database", database, "--full")["equal"]
    assert not result("compare", *target, "sample", "child")["equal"]
    projection = result("sample", *target, "sample", "--column", "label", "--column", "id")
    assert projection["columns"] == ["label", "id"] and projection["rows"] == [["old", "1"]]
    assert "fingerprint" in run(*context, "--format", "markdown").stdout
    print("CLI metadata, paths, fingerprints, comparison and engine-specific operations passed", flush=True)


def tasks(pid, database):
    target = ["-c", pid]
    query = [*target, "-d", database]
    batch = json.dumps({"statements":[{"sql":"SELECT ? AS api_token", "params":["fixture"]},
                                       {"sql":"SELECT label FROM sample"}]})
    data = result("query", *query, "--request", "--timing", data=batch)
    assert data["done"] and data["statementCount"] == 2 and data["results"][0]["rows"] == [["fixture"]]
    second = result("get", *target, data["task"], "--result-index", "2")
    assert second["rows"] == [["old"]] and second["elapsedMs"] == data["results"][1]["elapsedMs"]
    task = result("start", *query, "--request", data=batch)["task"]
    page = result("get", *target, task, "--result-index", "1", "--timing", "--compact")
    assert page["rows"] == [["fixture"]] and "timing" in page
    assert "fixture" not in str(result("history", *target))
    for sql, reason in [("SELECT * FROM missing_fixture_table", "unavailable"),
                        ("SELECT ?", "Invalid command arguments"),
                        ("SELECT private_fixture(1)", "read-only built-in")]:
        request = json.dumps(dict(statements=[dict(sql="SELECT 1"), dict(sql=sql), dict(sql="SELECT 3")]))
        rejected = run("query", *query, "--request", "--format", "table", data=request, success=False)
        assert rejected.stderr.count("Statement 2.") == 1 and reason in rejected.stderr, rejected.stderr
        assert "private_fixture" not in rejected.stderr and not rejected.stdout
        details = json.loads(run("query", *query, "--request", data=request, success=False).stderr)
        assert details["failedAt"] == 2 and "Statement 2." not in details["message"]
    paged = result("query", *query, "-e", "SELECT 1 AS n UNION ALL SELECT 2", "--limit", "1")
    assert paged["hasMore"] and paged["rows"] == [["1"]]
    md = run("query", *query, "-e", "SELECT 1 AS n UNION ALL SELECT 2", "--limit", "1",
             "--format", "markdown", "--timing").stdout
    table, details = md.split("\n\n", 1)
    assert len(table.splitlines()) == 3 and details.startswith("Task ") and "\nTiming " in details, md
    more = result("get", *target, paged["task"], "--offset", "1", "--compact")
    assert more["rows"] == [["2"]] and more["elapsedMs"] == paged["elapsedMs"]
    task = result("start", *query, "-e", "SELECT 17")["task"]
    missing = json.loads(run("get", "-c", "demo", task, success=False).stderr)
    assert missing["code"] == "unknown_task" and "sqlpier history -c ID" in missing["hint"]
    set_scope(rpc, pid, "read")
    assert mcp("get_query", connection=pid, task=task)["structuredContent"]["code"] == "unknown_task"
    remote = mcp("start_query", connection=pid, sql="SELECT 23")["structuredContent"]["task"]
    assert failure("cancel", *target, remote) == "unknown_task"
    assert all(item.get("task") != remote for item in result("history", *target)["queries"])
    set_scope(rpc, pid, "off")
    assert result("get", *target, task)["rows"] == [["17"]]
    if database == "main":
        task = result("start", *query, "-e", SLOW)["task"]
        assert result("cancel", *target, task)["stopRequested"] is True
        stopped = run("get", *target, task, success=False)
        assert stopped.returncode == 130 and json.loads(stopped.stderr)["code"] == "interrupted"
        example = json.dumps(dict(statements=[dict(sql="SELECT id FROM orders ORDER BY id")]))
        batch = result("query", "-c", "demo", "--request", data=example)
        first = batch["results"][0]
        assert first["count"] == first["nextOffset"] == 500 and first["hasMore"]
        next_page = result("get", "-c", "demo", batch["task"], "--result-index", "1", "--offset", "500")
        assert len(next_page["rows"]) == 500 and next_page["rows"][0] != first["rows"][0]
        assert failure("query", "-c", "demo", "--request", "--limit", "5", data=example) == "invalid_arguments"
    print("CLI async read, paging, history, tasks, ordered batch and MCP isolation passed", flush=True)


def update(label, expected=1):
    return dict(sql="UPDATE sample SET label=? WHERE id=?", params=[label, 1], expectedAffectedRows=expected)


@contextmanager
def preview(pid, database, items):
    with subprocess.Popen([BIN, "write", "-c", pid, "-d", database, "--request"],
                          env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, bufsize=1) as child:
        try:
            assert child.stdin and child.stdout and child.stderr
            child.stdin.write(json.dumps(dict(statements=items)) + "\n")
            data = readable(child.stdout)
            assert data["transaction"] == "not_started" and data["preview"]
            assert data["statementCount"] == len(items) and data["database"] == database
            assert "params" not in str(data) and "sql" not in str(data).lower().replace("sqlpier_ci", "")
            yield child, data["confirmation"]
        finally:
            stop_fixture(child)


def confirm(child, handle, expect_success):
    child.stdin.write(json.dumps({"confirmation": handle}) + "\n")
    receipt = readable(child.stdout if expect_success else child.stderr, 28)
    assert child.wait(timeout=5) == (0 if expect_success else 1)
    assert not child.stdout.read() and not child.stderr.read()
    return receipt


@contextmanager
def operation(*args, request=None):
    with subprocess.Popen([BIN, *args], env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, bufsize=1) as child:
        try:
            assert child.stdin is not None and child.stdout is not None and child.stderr is not None
            if request is not None:
                child.stdin.write(json.dumps(request) + "\n")
            assert select([child.stdout, child.stderr], [], [], 12)[0]
            line = child.stdout.readline()
            assert line, (args[0], child.stderr.read()[:240])
            data = json.loads(line)
            assert data["preview"] is True and data["expiresIn"] == 60 and data["version"] == 1
            assert data["connection"] == args[args.index("-c") + 1]
            yield child, data
        finally:
            stop_fixture(child)


def single_and_export(pid, database):
    target = ["-c", pid, "-d", database]
    cmd = ["write", *target]
    with operation(*cmd, "-e", "CREATE TABLE cli_write (id INT PRIMARY KEY, v VARCHAR(60))") as (child, data):
        assert not result("tables", *target, "--search", "cli_write")["rows"]
        assert confirm(child, data["confirmation"], True)["database"] == database
    with operation(*cmd, "--request", request=dict(sql="INSERT INTO cli_write VALUES (?,?)",
                                                   params=[1, "bound"])) as (child, data):
        assert confirm(child, data["confirmation"], True)["affectedRows"] == 1
    assert result(*target, "-e", "SELECT v FROM cli_write")["rows"] == [["bound"]]
    assert failure(*cmd, "-e", "INSERT INTO cli_write VALUES (2,'two'); DELETE FROM cli_write")
    assert result("count", *target, "cli_write")["rows"] == [["1"]]
    with operation(*cmd, "-e", "DROP TABLE cli_write") as (child, data):
        assert confirm(child, data["confirmation"], True)["preview"] is False
    assert not result("tables", *target, "--search", "cli_write")["rows"]
    exported = Path(ENV["SQLPIER_HOME"]) / "Exports"
    for ext in ("csv", "json"):
        filename = f"{pid}.{ext}"
        path = exported / filename
        export = ["export", *target, "--file-format", ext, "--path", filename, "--request"]
        request = dict(sql="SELECT ? AS api_token", params=["=demo+1"])
        with operation(*export, request=request) as (child, data):
            assert not path.exists()
            receipt = confirm(child, data["confirmation"], True)
            assert receipt["rowsExported"] == 1 and receipt["path"] == "Exports/" + filename
        content = path.read_text()
        assert "=demo+1" in content and path.stat().st_mode & 0o077 == 0
        if ext == "csv":
            assert "'=demo+1" in content
        else:
            assert json.loads(content)["rows"] == [["=demo+1"]]
        with operation(*export, request=request) as (child, data):
            assert confirm(child, data["confirmation"], False)["code"] == "operation_failed"
        assert path.read_text() == content
    assert failure("export", *target, "--path", "../bad.json", "-e", "SELECT 1") == "invalid_arguments"
    print("CLI single-statement DDL, DML, parameter binding and exclusive CSV/JSON exports passed", flush=True)


def kill_local_query(pid):
    # Only the temporary engine and this explicitly created SQLPier session are in scope.
    sid = "cli-victim"
    ident = execute(pid, "SELECT CONNECTION_ID()", sid=sid, confirmed=True)["rows"][0][0]
    try:
        active = rpc("start", id=pid, session=sid, lease=LEASES[(pid,sid)], confirmed=True, sql="SELECT SLEEP(18)")
        for _ in range(60):
            found = result("processes", "-c", pid)["rows"]
            if any(row[0] == ident and row[3] in ("Query", "Execute") for row in found):
                break
            time.sleep(.03)
        else:
            raise AssertionError("Fixture statement not active")
        with operation("kill", "-c", pid, ident) as (child, info):
            assert info["process_id"] == int(ident) and info["database"] == "sqlpier_ci"
            assert confirm(child, info["confirmation"], True)["stopRequested"]
        stopped = page(active["job"])
        assert stopped["error"] or stopped["rows"] == [["1"]], stopped
        rpc("release", job=active["job"])
        assert execute(pid, "SELECT CONNECTION_ID()", sid=sid, confirmed=True)["rows"] == [[ident]]
    finally:
        rpc("close", id=pid, session=sid, lease=LEASES.pop((pid, sid)))
    print("CLI KILL QUERY confirmed for the isolated statement only. Session still connected.", flush=True)


def writes(pid, database, label):
    target = ["write", "-c", pid, "-d", database, "--request"]
    for body in (update("invalid"), {"statements":[]}, {"statements":[{"sql":"DROP TABLE sample"}]},
                 {"statements":[update("invalid")], "confirmation":"bad"}):
        assert failure(*target, data=json.dumps(body))
    assert label() == "old"
    with preview(pid, database, [update("discarded")]) as (child, _):
        assert child.stdin and child.stderr
        child.stdin.close()
        assert child.wait(timeout=5) == 1
        assert json.loads(child.stderr.read())["transaction"] == "not_started"
    with preview(pid, database, [update("wrong")]) as (child, _):
        assert confirm(child, "wrong", False)["transaction"] == "not_started"
    with preview(pid, database, [update("cancel")]) as (child, _):
        assert child.stderr
        child.send_signal(signal.SIGINT)
        assert child.wait(timeout=4) == 130
        assert json.loads(child.stderr.read())["transaction"] == "not_started" and label() == "old"
    with preview(pid, database, [update("new")]) as (child, handle):
        assert label() == "old"
        receipt = confirm(child, handle, True)
        assert receipt["transaction"] == "committed" and receipt["committedRows"] == 1
        assert receipt["database"] == database and label() == "new"
    insert = dict(sql="INSERT INTO sample (id,label) VALUES (?,?)", params=[2, "temp"], expectedAffectedRows=1)
    delete = dict(sql="DELETE FROM sample WHERE id=?", params=[2], expectedAffectedRows=1)
    check = ["query", "-c", pid, "-d", database, "-e", "SELECT label FROM sample WHERE id=2"]
    with preview(pid, database, [insert]) as (child, handle):
        assert result(*check)["rows"] == []
        assert confirm(child, handle, True)["committedRows"] == 1
    assert result(*check)["rows"] == [["temp"]]
    with preview(pid, database, [delete, dict(delete, expectedAffectedRows=0)]) as (child, handle):
        receipt = confirm(child, handle, True)
        assert receipt["executedStatements"] == 2 and receipt["committedRows"] == 1
    assert result(*check)["rows"] == []
    with preview(pid, database, [update("intermediate"), update("bad", 2)]) as (child, handle):
        receipt = confirm(child, handle, False)
        assert receipt["code"] == "affected_rows_mismatch" and receipt["transaction"] == "rolled_back"
        assert receipt["failedAt"] == 2 and label() == "new"
    set_scope(rpc, pid, "write", confirmWrite=True)
    with preview(pid, database, [update("still local")]) as (child, handle):
        set_scope(rpc, pid, "off")
        assert confirm(child, handle, True)["transaction"] == "committed"
        assert label() == "still local"
    with preview(pid, database, [update("new")]) as (child, handle):
        assert confirm(child, handle, True)["transaction"] == "committed"
        assert label() == "new"
    assert "intermediate" not in json.dumps(rpc("auditPage", connection=pid))


def expiry(pid, label):
    with preview(pid, "main", [update("too late")]) as (child, _):
        assert child.stdin and child.stderr
        child.stdin.write('{"confirmation":"')
        child.stdin.flush()
        started = time.monotonic()
        assert child.wait(timeout=65) == 1
        assert 58 < time.monotonic() - started < 65
        assert json.loads(child.stderr.read())["transaction"] == "not_started"
        assert label() == "new"
    print("CLI preview expired with incomplete input and no DML", flush=True)


def packet(data):
    return json.dumps(data).encode() + b"\n"


@contextmanager
def channel():
    with socket.socket(socket.AF_UNIX) as sock, sock.makefile("rb") as stream:
        sock.settimeout(8)
        sock.connect(str(Path(ENV["SQLPIER_HOME"]) / "pier.sock"))
        sock.sendall(packet(dict(op="cli.2.channel")))
        hello = json.loads(stream.readline())["data"]
        assert hello["cli"] == 2 and hello["instance"] == rpc("status")["instance"]
        seq = 0

        def call(action, **args):
            nonlocal seq
            seq += 1
            sock.sendall(packet(dict(seq=seq, request=dict(action=action, args=args))))
            reply = json.loads(stream.readline())
            assert reply["seq"] == seq and reply["ok"] is True
            return reply["data"]

        yield call


SLOW = "SELECT sum(a.id * b.id) FROM numbers AS a CROSS JOIN numbers AS b"


def isolation(pid, label):
    with channel() as first:
        target = dict(connection=pid, database="main")
        assert first("stop")["code"] == "invalid_arguments"
        assert first("execute_sql", **target, **update("direct"))["code"] == "invalid_arguments"
        assert first("start_query", **target, sql="SELECT 1", client="other")["code"] == "invalid_arguments"
        query = dict(connection=pid, task=first("read", **target, sql="SELECT 42")["task"])
        retained = dict(connection=pid, task=first("start_query", **target, sql="SELECT 73")["task"])
        with channel() as other:
            def history(connection):
                return {row.get("task") for row in other("get_query_history", connection=connection)["queries"]}

            # Only explicitly retained results follow the profile across CLI commands.
            visible = history(pid)
            assert query["task"] not in visible and retained["task"] in visible
            assert retained["task"] not in history("demo")
            for action in ("get_query", "cancel_query"):
                assert other(action, **query)["code"] == "unknown_task"
                assert other(action, connection="demo", task=retained["task"])["code"] == "unknown_task"
            assert other("get_query", **retained)["rows"] == [["73"]]
            write = dict(**target, statements=[update("changed")])
            token = first("execute_sql", **write)["confirmation"]
            assert other("execute_sql", **write, confirmation=token)["code"] == "confirmation_invalid"
            changed = dict(**target, statements=[update("replaced")])
            assert first("execute_sql", **changed, confirmation=token)["code"] == "confirmation_invalid"
            assert first("execute_sql", **write, confirmation=token)["code"] == "confirmation_invalid"
            assert label() == "new"
            fresh = first("execute_sql", **write)["confirmation"]
            assert first("execute_sql", **write, confirmation=fresh)["transaction"] == "committed"
            assert first("execute_sql", **write, confirmation=fresh)["code"] == "confirmation_invalid"
            assert label() == "changed"
            slow = other("read", **target, sql=SLOW)
            assert slow["task"] != query["task"]
            assert any(not row["done"] for row in rpc("activity") if row["connection"] == pid)
        for _ in range(80):
            if not any(not row["done"] for row in rpc("activity") if row["connection"] == pid):
                break
            time.sleep(.025)
        else:
            raise AssertionError("Orphaned task remained visible")
        assert first("get_query", **query)["rows"] == [["42"]]
        set_scope(rpc, pid, "schema")
        assert first("get_query", **query)["rows"] == [["42"]]
        set_scope(rpc, pid, "off")
        assert first("get_query", **query)["rows"] == [["42"]]


def delivery(root, pid, label):
    # The preview fits, but adding a confirmation UUID would exceed 8 MiB.
    args = dict(connection=pid, database="main", statements=[update("")])
    frame = dict(seq=1, request=dict(action="execute_sql", args=args))
    size = len(json.dumps(frame, separators=(",", ":")))
    statement = update("a" * ((8 << 20) - size - 10))
    reply = run("write", "-c", pid, "-d", "main", "--request", success=False,
                data=json.dumps(dict(statements=[statement])))
    assert not reply.stdout and json.loads(reply.stderr)["transaction"] == "not_started"
    assert label() == "changed"

    with preview(pid, "main", [update("no stdout")]) as (child, token):
        assert child.stdin and child.stdout and child.stderr
        child.stdout.close()
        child.stdin.write(json.dumps({"confirmation": token}) + "\n")
        err = readable(child.stderr)
        assert child.wait(timeout=5) == 1 and err["code"] == "receipt_delivery_failed"
        assert err["transaction"] == "committed" and err["committedRows"] == 1
        assert err["retryable"] is False and label() == "no stdout"

    # A private test socket forwards to the disposable service. Lose or corrupt
    # the receipt only after the real SQLite transaction has committed.
    for mode in ("unsupported", "busy", "wrong_seq", "conflicting", "lost", "inconsistent"):
        with tempfile.TemporaryDirectory(dir=root) as temp, socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(Path(temp) / "pier.sock"))
            listener.listen()
            listener.settimeout(5)
            cmd = [BIN, "write", "-c", pid, "-d", "main", "--request"]
            with subprocess.Popen(cmd, env=dict(ENV, SQLPIER_HOME=temp), stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    assert child.stdin and child.stdout and child.stderr
                    previous = label()
                    child.stdin.write(packet(dict(statements=[update(mode)])))
                    child.stdin.flush()
                    with listener.accept()[0] as client, socket.socket(socket.AF_UNIX) as server:
                        client.settimeout(6)
                        server.settimeout(6)
                        server.connect(str(root / "pier.sock"))
                        with client.makefile("rb") as front, server.makefile("rb") as back:
                            handshake = front.readline()
                            assert json.loads(handshake) == {"op": "cli.2.channel", "build": rpc("status")["build"]}
                            if mode == "unsupported":
                                client.sendall(packet(dict(ok=False, code="error")))
                                assert front.readline() == b""
                            else:
                                server.sendall(handshake)
                                client.sendall(back.readline())
                                server.sendall(front.readline())
                                client.sendall(back.readline())
                                plan = readable(child.stdout)
                                assert plan["preview"] and label() == previous
                                child.stdin.write(packet(dict(confirmation=plan["confirmation"])))
                                child.stdin.flush()
                                confirmation = front.readline()
                                if mode in ("busy", "wrong_seq", "conflicting"):
                                    denied: dict[str, object] = dict(
                                        seq=3 if mode == "wrong_seq" else 2, ok=False, code="busy", error="Busy")
                                    if mode == "conflicting":
                                        denied["data"] = dict(transaction="committed")
                                    client.sendall(packet(denied))
                                    assert label() == previous
                                else:
                                    server.sendall(confirmation)
                                    actual = json.loads(back.readline())
                                    assert actual["seq"] == 2 and actual["data"]["transaction"] == "committed"
                                    assert label() == mode
                                    if mode == "inconsistent":
                                        actual["data"]["database"] = "other"
                                        client.sendall(packet(actual))
                                    else:
                                        # Only the deliberately lost response needs EOF.
                                        # A client receiving an error may have closed already.
                                        client.shutdown(socket.SHUT_WR)
                                assert front.readline() == b""
                    assert child.wait(timeout=5) == 1 and not child.stdout.read()
                    err = json.loads(child.stderr.read())
                    if mode == "unsupported":
                        assert err["code"] == "cli_unavailable" and label() == previous
                    elif mode == "busy":
                        assert err["code"] == "busy" and err["transaction"] == "not_started"
                        assert err["executedStatements"] == 0 and err["retryable"] is False
                    else:
                        assert err["code"] == "write_outcome_unknown"
                        assert err["transaction"] == "unknown" and err["retryable"] is False
                    assert not select([listener], [], [], 0)[0], "Client retried a submission"
                finally:
                    stop_fixture(child)


def service_hello():
    # Use the running fixture's protocol and build, including on version bumps.
    return dict(rpc("status"), cli=2)


def version_preflight(root):
    current = service_hello()
    old = dict(current, pid=os.getpid(), build=current["build"]-1, mode="cli",
               instance=str(uuid4()), idleRemainingSeconds=150)
    for mode in ("old", "manual", "busy", "legacy", "newer"):
        with tempfile.TemporaryDirectory(dir=root) as temp, socket.socket(socket.AF_UNIX) as listener:
            path = Path(temp) / "pier.sock"
            listener.bind(str(path))
            listener.listen()
            listener.settimeout(5)
            env = dict(ENV, SQLPIER_HOME=temp)

            def answer(op, data):
                with listener.accept()[0] as client, client.makefile("rb") as stream:
                    client.settimeout(5)
                    request = json.loads(stream.readline())
                    assert request["op"] == op, request["op"]
                    client.sendall(packet(dict(ok=True, data=data)))
                    return request

            if mode != "old":
                info = {"busy": dict(old, idleRemainingSeconds=None), "manual": dict(old, mode="manual"),
                        "newer": dict(old, build=current["build"]+1),
                        "legacy": dict(version=current["version"], pid=old["pid"])}[mode]
                with subprocess.Popen([BIN, "connections", "add", "--request"], env=env,
                                      stdin=subprocess.PIPE, stderr=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    try:
                        assert child.stdin and child.stdout and child.stderr
                        child.stdin.write(packet(dict(profile=dict(name="Test", sqlite="test.db"))))
                        child.stdin.close()
                        answer("ping", info)
                        assert child.wait(timeout=4) == 1 and not child.stdout.read()
                        failure = json.loads(child.stderr.read())
                        assert "Incompatible" in failure["message"] and failure["code"] != "operation_outcome_unknown"
                        assert not select([listener], [], [], 0)[0]
                    finally:
                        stop_fixture(child)
                continue
            with (Path(temp)/"service.lock").open("w") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with subprocess.Popen([BIN, "-c", "demo", "-e", "SELECT 42"], env=env,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                    try:
                        assert answer("cli.2.channel", old)["build"] == current["build"]
                        answer("ping", old)
                        retired = answer("retireCli", True)
                        assert retired["instance"] == old["instance"] and retired["pid"] == old["pid"]
                        listener.close()
                        path.unlink()
                        time.sleep(.15)
                        assert child.poll() is None and not path.exists()
                        fcntl.flock(lock, fcntl.LOCK_UN)
                        result, err = child.communicate(timeout=6)
                        assert child.returncode == 0 and json.loads(result)["rows"] == [["42"]], err
                    finally:
                        stop_fixture(child)
                        if path.is_socket():
                            subprocess.run([BIN, "stop"], env=env, stdout=subprocess.PIPE, check=True, timeout=5)
    print("Service compatibility, idle upgrade, delayed lock release and refusal before mutation passed")


def copy_delivery(root):
    """Drive the real CLI over private lifetime and RPC sockets, without a database."""
    def compact_answer(token, targets):
        return json.dumps(dict(confirmation=token, rebuild=targets),
                          ensure_ascii=False, separators=(",", ":")).encode()

    hello = service_hello()
    source = dict(id="src", revision=5, viewRevision=2)
    target = dict(id="dst", revision=8, viewRevision=3)
    mapping = {"from": "shop", "to": "archive", "tables": ["orders"], "conflicts": {"orders": "stop"}}
    plan = dict(sourceConnection="src", targetConnection="dst", mode="schema",
                existing="rebuild", mappings=[mapping])
    # Keep the pipe open while waiting. An EOF would conceal a blocked second read.
    for partial in (b"{\n", b'{"sourceConnection":"src",\n', b'{"mappings":[\n{\n'):
        reader, writer = os.pipe()
        with os.fdopen(reader, "rb") as incoming, os.fdopen(writer, "wb") as feed, subprocess.Popen(
                [BIN, "copy", "--request"], env=ENV, stdin=incoming,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            try:
                assert child.stdout and child.stderr
                feed.write(partial)
                feed.flush()
                # Wait for the CLI to consume this fragment, even on a cold launch.
                deadline = time.monotonic() + 4
                while select([incoming], [], [], 0)[0]:
                    assert child.poll() is None and time.monotonic() < deadline
                    time.sleep(.01)
                child.send_signal(signal.SIGINT)
                assert child.wait(timeout=2) == 130 and not child.stdout.read()
                assert json.loads(child.stderr.read())["code"] == "interrupted"
            finally:
                stop_fixture(child)
    previous_answer = b""
    invalid_confirm = ("wrong-token", "wrong-rebuild", "array", "duplicate-target",
                       "duplicate-to", "duplicate-table", "wizard-queued", "wizard-stale", "wizard-copy-queued")
    for case in ("finished", "lost", "failed", "unknown", "missing", "stop", "planning", "confirm",
                 "slow-cancel", "busy-release", "cancel-lost", "wrong-target", "old-source", "old-target", "future",
                 "empty", "refused", "stdout", "wizard", *invalid_confirm, "wizard-copy", "wizard-data",
                 "limit-exact", "limit-over", "limit-busy", "limit-lost"):
        with tempfile.TemporaryDirectory(dir=root) as temp, socket.socket(socket.AF_UNIX) as listener, ExitStack() as stack:
            listener.bind(str(Path(temp) / "pier.sock"))
            listener.listen()
            listener.settimeout(5)
            wizard = case.startswith("wizard")
            data_only = case == "wizard-data"
            rebuild = not case.startswith("wizard-copy") and not data_only
            large = case.startswith("limit-")
            to = "archive_v2" if case == "wizard-stale" else "archive"
            if large:
                to = "库" * 64
            master, slave = None, subprocess.PIPE
            if wizard:
                master, slave = pty.openpty()
                stack.callback(os.close, master)
                stack.callback(os.close, slave)
            cmd = [BIN, "copy", *([] if wizard else ["--request"])]
            child = stack.enter_context(subprocess.Popen(
                cmd, env=dict(ENV, SQLPIER_HOME=temp), stdin=slave,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE))
            stack.callback(stop_fixture, child)
            stdout = child.stdout
            assert stdout
            owners = []
            prompt = bytearray()
            job = str(uuid4())

            def send(data):
                if master is not None:
                    os.write(master, data)
                else:
                    assert child.stdin
                    child.stdin.write(data)
                    child.stdin.flush()

            def exchange(op, data=None, *, refuse=""):
                client = stack.enter_context(listener.accept()[0])
                client.settimeout(5)
                with client.makefile("rb") as stream:
                    request = json.loads(stream.readline())
                assert request["op"] == op, (case, op, request["op"])
                if op.startswith("copy") and op != "copyPlan":
                    assert request["job"] == job
                if op == "cli.2.open":
                    owners.append(client)
                if refuse:
                    client.sendall(packet(dict(ok=False, code="error", error=refuse)))
                elif data is not None:
                    client.sendall(packet(dict(ok=True, data=data)))
                if op != "cli.2.open":
                    client.close()
                return request

            def exited(code):
                assert stdout and child.stderr
                assert child.wait(timeout=6) == code, (case, child.returncode)
                assert not select([listener], [], [], 0)[0], case
                assert all(sock.recv(1) == b"" for sock in owners), case
                if not stdout.closed:
                    assert stdout.read() == b"", case
                err = bytes(prompt) + child.stderr.read()
                if wizard:
                    if code:
                        assert b'"code":"confirmation_invalid"' in err
                elif code:
                    return json.loads(err)
                else:
                    assert not err, err
                return {}

            if data_only:
                send(b"no-such-id\nsrc\nsrc\nro\ndst\ndata\nrebuild\nkeep\nskip\nshop\narchive\norders\nn\n")
            elif wizard:
                send(b"src\ndst\nschema\n" + (b"rebuild" if rebuild else b"keep") +
                     b"\nskip\nn\nshop\n" + to.encode() + b"\norders\nn\n")
                if case.endswith("-queued"):
                    send(b"REBUILD 1\n" if rebuild else b"COPY\n")
                if case == "wizard-stale":
                    assert previous_answer
                    send(previous_answer)
            elif large:
                send(packet(dict(plan, mappings=[{"from": "shop", "to": to}])))
            else:
                send(json.dumps(plan, indent=2).encode() + b"\n")
            exchange("ping", hello)
            profiles = [source, target]
            if data_only:
                profiles += [dict(id="demo", name="DemoDB"), dict(id="file", name="SQLiteDB", sqlite="file.db"),
                             dict(id="ro", name="ReadOnlyDB", readonly=True)]
            exchange("list", profiles)
            for profile in (source, target):
                reply = dict(profile, workspace=f"workspace:{profile['id']}")
                legacy = case == ("old-source" if profile is source else "old-target")
                if not legacy:
                    reply["copyProtocol"] = 2 if case == "future" else 1
                if profile is target and case == "wrong-target":
                    reply["viewRevision"] = 4
                assert exchange("cli.2.open", reply) == dict(profile, op="cli.2.open")
                if legacy or case == "future":
                    break
            if case in ("old-source", "old-target", "future"):
                assert exited(1)["code"] == "copy_unavailable"
                continue
            if case == "wrong-target":
                exited(1)
                continue
            spec = exchange("copyPlan", dict(job=job))["spec"]
            assert spec["source"] == dict(id="workspace:src", revision=5)
            assert spec["target"] == dict(id="workspace:dst", revision=8)
            assert spec["mode"] == ("data" if data_only else "schema")
            assert spec["existing"] == ("rebuild" if rebuild else "keep") and not spec["create"]
            if large:
                assert "tables" not in spec["mappings"][0]
            else:
                assert spec["mappings"][0]["tables"] == ["orders"]
            assert spec["mappings"][0]["to"] == to
            if not wizard and not large:
                assert spec["mappings"][0]["conflicts"] == {"orders": "stop"}
            assert not select(owners, [], [], 0)[0]
            exchange("copyStatus", dict(phase="planning"))
            if case == "cancel-lost":
                exchange("copyStatus")
                exchange("copyCancel")
                err = exited(1)
                assert err["code"] == "copy_cleanup_pending" and err["job"] == job
                assert err["started"] is False and err["outcome"] == "unknown"
                assert err["nextAction"] == "status" and err["retryable"] is False
                continue
            if case in ("planning", "slow-cancel", "busy-release"):
                child.send_signal(signal.SIGINT)
                exchange("copyCancel", True)
                if case == "slow-cancel":
                    started = time.monotonic()
                    while child.poll() is None and time.monotonic() - started < 7:
                        if select([listener], [], [], .2)[0]:
                            exchange("copyStatus", dict(phase="planning"))
                    assert 4.8 <= time.monotonic() - started < 7
                else:
                    if case == "busy-release":
                        exchange("copyStatus", dict(phase="planning"))
                    exchange("copyStatus", dict(phase="cancelled"))
                    exchange("copyRelease", True, refuse="copy.busy" if case == "busy-release" else "")
                err = exited(130)
                assert err["code"] == "interrupted"
                if case != "planning":
                    assert err["job"] == job and err["outcome"] == "unknown"
                    assert err["started"] is False and err["phase"] == "unknown"
                    assert err["retryable"] is False and err["nextAction"] == "status"
                continue

            expected = [{"to": to, "table": "orders"}] if rebuild else []
            if large:
                # Realistic identifier lengths. Count UTF-8, escaped quotes, the
                # UUID and the entire ordered list, excluding the line ending.
                extra = int(case != "limit-exact")
                expected = [{"to": to, "table": "表" * 50 + f'"{i:05}'} for i in range(22671)]
                expected.append({"to": to, "table": "x" * (58 + extra)})
                assert len(compact_answer(str(uuid4()), expected)) == (8 << 20) + extra
                rows = [{"from": "shop", "action": "rebuild", **item} for item in expected]
            else:
                row = dict(mapping, to=to, table="orders", action="skip" if case == "empty" else
                           "rebuild" if rebuild else "merge" if data_only else "create")
                rows = [dict(row, table=f"t{i}", action="skip") for i in range(200 if case == "finished" else 0)]
                rows.append(row)
            size = len(rows)
            pages = [rows[i:i + 200] for i in range(0, size, 200)]

            def page(phase, i):
                return dict(phase=phase, total=size, offset=i*200, items=pages[i],
                            destructive=case != "empty" and rebuild, actionable=case != "empty")

            for i in range(len(pages)):
                assert exchange("copyStatus", page("ready", i))["offset"] == i*200
            if large and case != "limit-exact":
                exchange("copyRelease", None if case == "limit-lost" else True,
                         refuse="copy.busy" if case == "limit-busy" else "")
                err = exited(1)
                assert err["code"] == "copy_confirmation_too_large" and "confirmation" not in err
                if case != "limit-over":
                    assert err["job"] == job and err["started"] is False and err["phase"] == "unknown"
                    assert err["outcome"] == "unknown" and err["retryable"] is False
                    assert err["nextAction"] == "status"
                continue
            ready = readable(stdout)
            assert ready["phase"] == "ready" and ready["preview"] and ready["job"] == job
            assert ready["source"] == source and ready["target"] == target
            assert len(ready["items"]) == size and "workspace:" not in json.dumps(ready)
            if case == "confirm":
                child.send_signal(signal.SIGINT)
            elif case == "empty":
                assert ready["nextAction"] == "none" and "confirmation" not in ready
            elif large:
                assert ready["rebuild"] == expected
                send(compact_answer(ready["confirmation"], ready["rebuild"]) + b"\n")
            elif wizard:
                assert child.stderr
                deadline = time.monotonic() + 4
                while b"within 60 seconds: " not in prompt:
                    left = deadline - time.monotonic()
                    assert left > 0 and select([child.stderr], [], [], left)[0], case
                    chunk = os.read(child.stderr.fileno(), 8192)
                    assert chunk, case
                    prompt.extend(chunk)
                assert b"Source connection ID:" in prompt
                if data_only:
                    assert prompt.count(b"Source connection ID:") == 2
                    assert prompt.count(b"Target connection ID:") == 3
                    assert b"DemoDB" not in prompt and b"SQLiteDB" not in prompt
                    assert b"ReadOnlyDB" in prompt and b"source only" in prompt
                    assert b"rebuild" not in prompt and b"Create missing databases" not in prompt
                    assert b'"src"' not in prompt and b'"dst"' not in prompt
                if rebuild:
                    assert b'Rebuild on "dst":' in prompt and f'"{to}"."orders"'.encode() in prompt
                match = re.search(rb"Type ((?:REBUILD 1|COPY) ([a-f0-9]{8})) to execute", prompt)
                assert match and match[2] == ready["confirmation"][:8].encode()
                assert match[1].startswith(b"REBUILD 1 " if rebuild else b"COPY ")
                if case in ("wizard", "wizard-copy", "wizard-data"):
                    previous_answer = match[1] + b"\n"
                    send(previous_answer)
            else:
                assert ready["rebuild"] == expected
                if case == "stdout":
                    stdout.close()
                token = "stale" if case == "wrong-token" else ready["confirmation"]
                targets = [] if case == "wrong-rebuild" else ready["rebuild"]
                if case == "duplicate-target":
                    targets = targets * 2
                answer = packet([token, targets] if case == "array" else dict(confirmation=token, rebuild=targets))
                if case in ("duplicate-to", "duplicate-table"):
                    key = b'"' + case.removeprefix("duplicate-").encode() + b'":'
                    answer = answer.replace(key, key + b'"other",' + key)
                send(answer)
            if case in ("confirm", "empty", *invalid_confirm):
                exchange("copyRelease", True)
                failure = exited(130 if case == "confirm" else 1)
                if not wizard:
                    assert failure["code"] == {"confirm": "interrupted", "empty": "copy_empty"}.get(
                        case, "confirmation_invalid")
                continue
            start = exchange("copyStart", None if case == "lost" else dict(job=job),
                             refuse="copy.changed" if case == "refused" else "")
            assert start["confirmed"] and start["rebuild"] == rebuild
            if case == "refused":
                exchange("copyRelease", True)
                exited(1)
                continue

            def receipt(data, offset=0):
                request = exchange("copyReceipt", data)
                assert request["requestID"] == start["requestID"] and request["offset"] == offset

            if case in ("finished", "stop"):
                receipt(page("running", 0))
            if case == "stop":
                child.send_signal(signal.SIGINT)
                exchange("copyCancel", True)
            phase = {"stop": "cancelled", "unknown": "unknown", "failed": "failed",
                     "missing": "unknown"}.get(case, "finished")
            for i in range(len(pages)):
                receipt(None if case == "missing" else page(phase, i), i*200)
            if case == "stdout":
                failure = exited(1)
                assert failure["code"] == "receipt_delivery_failed" and failure["phase"] == "finished"
                assert failure["requestID"] == start["requestID"] and failure["retryable"] is False
                continue
            done = readable(stdout)
            assert done["phase"] == phase and done["preview"] is False and done["retryable"] is False
            assert done["job"] == job and done["requestID"] == start["requestID"]
            if case != "missing":
                assert len(done["items"]) == size
            if phase == "unknown":
                assert done["nextAction"] == "receipt" and done["outcome"] == "unknown"
            else:
                exchange("copyRelease", True)
            failure = exited({"finished": 0, "cancelled": 130}.get(phase, 1))
            if phase == "unknown":
                assert failure["code"] == "operation_outcome_unknown" and failure["retryable"] is False
    print("CLI copy binding, exact plans, cancellation, pagination and receipt recovery passed", flush=True)


def operation_delivery(root):
    # Only a local response fixture is involved here. No SQL, file export or
    # server thread operation is dispatched to a database.
    cases = [
        (["write", "-d", "main", "-e", "INSERT INTO sample VALUES (5,'v')"],
         dict(database="main"), dict(affectedRows=1, warnings=0), dict(database="other")),
        (["export", "-e", "SELECT 1", "--path", "test.json"],
         dict(format="json", path="Exports/test.json"), dict(rowsExported=1), dict(path="Exports/wrong.json")),
        (["kill", "73"], dict(process_id=73), dict(stopRequested=True), dict(process_id=74)),
    ]
    for args, target, outcome, mismatch in cases:
        for mode in ("lost", "changed", "stdout", "tty"):
            with tempfile.TemporaryDirectory(dir=root) as temp, socket.socket(socket.AF_UNIX) as listener, ExitStack() as stack:
                listener.bind(str(Path(temp) / "pier.sock"))
                listener.listen()
                listener.settimeout(5)
                cmd = [BIN, *args, "-c", "demo"]
                dest, tty_reader = subprocess.PIPE, None
                if mode == "tty":
                    # Only stdout is a TTY. Keep the slave open for the final extra-line check.
                    master, dest = pty.openpty()
                    stack.callback(os.close, dest)
                    tty_reader = stack.enter_context(os.fdopen(master, "rb", buffering=0))
                with subprocess.Popen(cmd, env=dict(ENV, SQLPIER_HOME=temp), stdin=subprocess.PIPE,
                                      stdout=dest, stderr=subprocess.PIPE) as child:
                    try:
                        reader = tty_reader or child.stdout
                        assert child.stdin and child.stderr and reader
                        with listener.accept()[0] as client, client.makefile("rb") as stream:
                            client.settimeout(6)
                            assert json.loads(stream.readline()) == {"op": "cli.2.channel", "build": rpc("status")["build"]}
                            client.sendall(packet(dict(ok=True, data=service_hello())))
                            initial = json.loads(stream.readline())
                            token = str(uuid4())
                            plan = dict(preview=True, expiresIn=60, confirmation=token, connection="demo", **target)
                            client.sendall(packet(dict(seq=1, ok=True, data=plan)))
                            assert readable(reader) == dict(plan, version=1)
                            if mode == "stdout":
                                reader.close()
                            child.stdin.write(packet(dict(confirmation=token)))
                            child.stdin.flush()
                            initial["request"]["args"]["confirmation"] = token
                            initial["seq"] = 2
                            assert json.loads(stream.readline()) == initial
                            if mode == "lost":
                                client.shutdown(socket.SHUT_WR)
                            else:
                                data = dict(preview=False, **target, **outcome)
                                if mode == "changed":
                                    data.update(mismatch)
                                client.sendall(packet(dict(seq=2, ok=True, data=data)))
                            assert stream.readline() == b""
                        assert child.wait(timeout=5) == (0 if mode == "tty" else 1)
                        assert not select([listener], [], [], 0)[0]
                        if mode == "tty":
                            assert readable(reader) == dict(preview=False, version=1, **target, **outcome)
                            assert not child.stderr.read() and not select([reader], [], [], 0)[0]
                            continue
                        failure = json.loads(child.stderr.read())
                        assert failure["retryable"] is False and failure["phase"] == "delivery"
                        if mode == "stdout":
                            assert failure["code"] == "receipt_delivery_failed" and "transaction" not in failure
                            assert all(failure[k] == v for k, v in outcome.items())
                        else:
                            prefix = "write" if args[0] == "write" else "operation"
                            assert failure["code"] == prefix + "_outcome_unknown" and not reader.read()
                    finally:
                        stop_fixture(child)
    print("CLI write/export/kill: single-line TTY previews and receipts, lost replies and closed stdout passed", flush=True)


def page_consistency(root, pid):
    # Hold the number of columns constant. Neither a renamed column nor a
    # smaller cache on the last page may turn a partial result into a success.
    for change in (dict(columns=["other"]), dict(cachedRows=1, rows=[], count=0),
                   dict(redactedColumns=["id"]), dict(sourceTruncated=True)):
        with tempfile.TemporaryDirectory(dir=root) as temp, socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(Path(temp) / "pier.sock"))
            listener.listen()
            listener.settimeout(5)
            cmd = [BIN, "query", "-c", pid, "-e", "SELECT id FROM numbers LIMIT 2"]
            with subprocess.Popen(cmd, env=dict(ENV, SQLPIER_HOME=temp),
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                try:
                    with listener.accept()[0] as client, client.makefile("rb") as front:
                        client.settimeout(4)
                        first = dict(task="t", columns=["id"], rows=[["1"]], offset=0, nextOffset=1,
                                     cachedRows=2, count=1, hasMore=True, done=True, sourceTruncated=False)
                        last = dict(first, offset=1, rows=[["2"]], nextOffset=None, hasMore=False)
                        last.update(change)
                        for seq, data in enumerate((service_hello(), {"task": "t"}, first, last)):
                            assert json.loads(front.readline()).get("seq", 0) == seq
                            client.sendall(packet(dict(seq=seq, ok=True, data=data)))
                    out, err = child.communicate(timeout=4)
                    assert child.returncode == 1 and not out and json.loads(err)["code"] == "cli_error"
                finally:
                    stop_fixture(child)


IDLE = b" > "
UP, DOWN, LEFT, RIGHT = b"\x1b[A", b"\x1b[B", b"\x1b[D", b"\x1b[C"


def terminal_text(data):
    # Ignore cursor movement, redraws and paste toggles. Keep color sequences
    # so NO_COLOR and TERM=dumb are still checked independently.
    data = re.sub(rb"\x1b\[(?:\?(?:2004|2026)[hl]|\d*[ABCDKGJ])", b"", data)
    return re.sub(rb"\r(?!\n)", b"", data)


def terminal_json(data):
    # Ignore command echo and the next prompt, but count compact results and errors too.
    text = terminal_text(data).replace(b"\r\n", b"\n")
    start = re.search(rb"(?m)^\{", text)
    assert start is not None and text.startswith(b"{\n  \"", start.start()), data[-400:]
    end = re.search(rb"(?m)^\}$", text)
    assert end is not None and end.start() > start.start(), data[-400:]
    assert not re.search(rb"(?m)^\{", text[end.end():]), data[-400:]
    return json.loads(text[start.start():end.end()])


def check_terminal_json():
    value = {"rows": [["中文\n{}", None]], "meta": {"ok": True}}
    pretty = json.dumps(value, ensure_ascii=False, indent=2).encode().replace(b"\n", b"\r\n") + b"\r\n"
    assert terminal_json(b"SELECT 1;\r\n" + pretty + b"SQLPier > ") == value
    for extra in (pretty, packet(value), packet({"code": "fixture_error"})):
        for output in (extra + pretty, pretty + extra):
            try:
                terminal_json(output)
            except AssertionError:
                continue
            raise AssertionError("Accepted a second JSON response")


def wait_terminal(master, child):
    # macOS waits for pending echo to drain when restoring the terminal mode.
    end = time.monotonic() + 5
    while child.poll() is None:
        assert time.monotonic() < end, "Shell did not exit"
        if select([master], [], [], .1)[0] and not os.read(master, 8192):
            break
    return child.wait(timeout=2)


def exit_terminal(master, child, keys=b"\\q\n"):
    os.write(master, keys)
    assert wait_terminal(master, child) == 0


@contextmanager
def terminal(*args, implicit=False, env=None, redirect=False):
    master, slave = pty.openpty()
    try:
        original = termios.tcgetattr(slave)
        with subprocess.Popen([BIN, *([] if implicit else ["shell", "--format", "json"]), *args], env=env or ENV,
                              stdin=slave, stdout=subprocess.PIPE if redirect else slave,
                              stderr=slave, start_new_session=True,
                              preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0)) as child:
            try:
                os.close(slave)
                slave = None

                def prompt(data=b"", marker=b"RW > ", *, raw=False):
                    if data:
                        os.write(master, data)
                    received = b""
                    end = time.monotonic() + 6
                    while True:
                        left = end - time.monotonic()
                        assert left > 0 and select([master], [], [], left)[0], received[-400:]
                        chunk = os.read(master, 8192)
                        assert chunk, received[-400:]
                        received += chunk
                        if received.rfind(b"\x1b[?2026h") > received.rfind(b"\x1b[?2026l"):
                            continue
                        text = received if raw else terminal_text(received)
                        if text.endswith(marker):
                            break
                    if marker == IDLE:
                        line = re.sub(rb"\x1b\[[0-9;]*m", b"", text.splitlines()[-1])
                        assert line == b"SQLPier > ", line
                    return text

                yield master, child, prompt
                if child.returncode == 0:
                    assert termios.tcgetattr(master) == original, "Shell did not restore the terminal"
            finally:
                os.close(master)
                stop_fixture(child)
    finally:
        if slave is not None:
            os.close(slave)
            os.close(master)


def terminal_receipt(root, pid):
    # No real database: return an explicit unknown outcome on the second start.
    profile = dict(id=pid, revision=1, viewRevision=1, readonly=False, sqlite="fixture.db")
    for recover in (True, False):
        with tempfile.TemporaryDirectory(dir=root) as tmp, socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(Path(tmp) / "pier.sock"))
            listener.listen()
            listener.settimeout(5)

            def respond(op, data=None):
                with listener.accept()[0] as client, client.makefile("rb") as stream:
                    client.settimeout(5)
                    request = json.loads(stream.readline())
                    assert request["op"] == op
                    reply = dict(ok=True, data=data) if data is not None else dict(
                        ok=False, code="outcome_unknown", error="Unknown outcome")
                    client.sendall(packet(reply))
                    return request

            env = dict(ENV, SQLPIER_HOME=tmp, TERM="dumb")
            with terminal("-c", pid, env=env) as (master, child, prompt):
                respond("ping", service_hello())
                respond("list", [profile])
                with listener.accept()[0] as owner, owner.makefile("rb") as stream:
                    owner.settimeout(5)
                    assert json.loads(stream.readline())["op"] == "cli.2.open"
                    owner.sendall(packet(dict(ok=True, data=dict(profile, workspace="workspace:test"))))
                    start = dict(job="probe", lease="lease")
                    page = dict(done=True, sets=1, pages=1, columns=["1"], count=1, rows=[["1"]])
                    assert respond("cli.2.start", start)["sql"] == "SELECT 1"
                    respond("page", page)
                    respond("release", True)
                    prompt()
                    if recover:
                        # Keep a live transaction while the plain terminal discards an oversized draft.
                        os.write(master, b"BEGIN;\n")
                        respond("cli.2.start", dict(start, job="begin"))
                        respond("page", dict(page, transactionActive=True, columns=[], rows=[], count=0))
                        respond("release", True)
                        prompt(marker=b"RW TX > ")
                        original = termios.tcgetattr(master)
                        flags = original.copy()
                        flags[3] &= ~(termios.ICANON | termios.ECHO)
                        termios.tcsetattr(master, termios.TCSANOW, flags)
                        # Also fill the budget exactly with the second newline. No
                        # bytes are left for the next line, including its terminator.
                        for tail in (b" " * (1 << 20), b" " * ((1 << 20) - 8) + b"\n"):
                            with os.fdopen(os.dup(master), "wb") as writer:
                                writer.write(b"SELECT\n" + tail + b"COMMIT;\n")
                            assert b"Input line too long" in prompt(marker=b"RW TX > ")
                        termios.tcsetattr(master, termios.TCSANOW, original)
                    os.write(master, b"UPDATE sample SET label='new';\n")
                    write = respond("cli.2.start")
                    receipt = respond("receipt", dict(start, job="update") if recover else None)
                    assert write.pop("sql").strip() == "UPDATE sample SET label='new';"
                    assert receipt == dict(write, op="receipt")
                    if recover:
                        result = dict(page, columns=[], rows=[], count=0, affected=1, transactionActive=True)
                        assert respond("page", result)["job"] == "update"
                        respond("release", True)
                        assert terminal_json(prompt(marker=b"RW TX > "))["affectedRows"] == 1
                        os.write(master, b"ROLLBACK;\n")
                        assert respond("cli.2.start", dict(start, job="rollback"))["sql"].strip() == "ROLLBACK;"
                        respond("page", dict(result, transactionActive=False, affected=0))
                        respond("release", True)
                        prompt()
                    else:
                        lost = b"RW disconnected > "
                        assert b"write_outcome_unknown" in prompt(marker=lost)
                        assert b"Session lost" in prompt(b"SELECT 2;\n", lost)
                    exit_terminal(master, child)
                    assert not select([listener], [], [], 0)[0]


def connection_management(db):
    body = json.dumps(dict(profile=dict(name="Offline", sqlite=str(db), readonly=True)))
    created = result("connections", "add", "--request", data=body)["connections"][0]
    cid = created["id"]
    assert created["readOnly"] and created["mcp"] is False
    assert result("connections", "show", cid)["connections"] == [created]
    assert result("query", "-c", cid, "-e", "SELECT label FROM sample")["rows"] == [["old"]]
    assert failure("write", "-c", cid, "-d", "main", "-e", "DELETE FROM sample") == "write_denied"
    assert failure("connections", "add", "--request",
                   data=json.dumps(dict(profile=dict(sqlite=str(db), mcp=True)))) == "invalid_arguments"
    with terminal("-c", cid) as (master, child, prompt):
        prompt(marker=b"RO > ")
        assert b'"code"' in prompt(b"DELETE FROM sample;\n", b"RO > ")
        assert b"old" in prompt(b"SELECT label FROM sample;\n", b"RO > ")
        assert b"sample" in prompt(b"\\dt\n", b"RO > ")
        assert b"label" in prompt(b"\\d sample\n", b"RO > ")
        exit_terminal(master, child, b"exit\n")
    old = dict(revision=created["revision"], viewRevision=created["viewRevision"])
    revision = dict(**old, accessRevision=created["accessRevision"], expectedMCP=created["mcp"])
    update_args = ["connections", "update", cid, "--request"]
    # Even a name-only change via the full update command must acknowledge
    # the current sharing state. It cannot silently keep the previous grant.
    set_scope(rpc, cid, "read")
    assert failure(*update_args, data=json.dumps(dict(**revision, profile=dict(name="Unreviewed"))))
    shared = result("connections", "show", cid)["connections"][0]
    assert shared["mcp"] and shared["name"] == "Offline"
    revision.update(accessRevision=shared["accessRevision"], expectedMCP=True)
    renamed = result(*update_args, data=json.dumps(dict(**revision, profile=dict(name="Reviewed"))))["connections"][0]
    assert not renamed["mcp"] and renamed["readOnly"] and renamed["name"] == "Reviewed"
    revision = dict(revision=renamed["revision"], viewRevision=renamed["viewRevision"],
                    accessRevision=renamed["accessRevision"], expectedMCP=False)
    changed = result(*update_args, data=json.dumps(dict(**revision, profile=dict(name="Edited", readonly=False))))["connections"][0]
    assert changed["name"] == "Edited" and changed["readOnly"] is False
    assert failure(*update_args, data=json.dumps(dict(**revision, profile=dict(name="stale"))))
    assert failure("connections", "remove", cid, "--request", data=json.dumps(old))
    snapshot = dict(revision=changed["revision"], viewRevision=changed["viewRevision"])
    with terminal("-c", "demo") as (master, shell, prompt):
        prompt()
        assert terminal_json(prompt(b"\\l Edited\n"))["connections"][0]["shortcut"] == "#1"
        with preview(cid, "main", [update("wrong version")]) as (child, handle):
            rpc("presentation", id=cid, **snapshot, name="Retitled", mode="Auto")
            assert confirm(child, handle, False)["code"] == "confirmation_invalid"
        assert b"Connection changed" in prompt(b"\\c #1\n")
        assert b"demo/main" in prompt(b"\\s\n")
        assert b"Retitled" in prompt(b"\\l Retitled\n")
        assert b"Retitled/main" in prompt(b"\\c #1\n")
        assert cid.encode() in prompt(b"\\s\n")
        exit_terminal(master, shell, b"quit\n")
    task = result("start", "-c", cid, "-e", "SELECT 1")["task"]
    current = result("connections", "show", cid)["connections"][0]
    snapshot["viewRevision"] = current["viewRevision"]
    new = dict(**snapshot, accessRevision=current["accessRevision"], expectedMCP=current["mcp"])
    with preview(cid, "main", [update("wrong target")]) as (child, handle):
        changed = result(*update_args, data=json.dumps(dict(**new, profile=dict(readonly=True))))["connections"][0]
        assert confirm(child, handle, False)["transaction"] == "not_started"
    assert failure("get", "-c", cid, task) == "unknown_task"
    snapshot["revision"] = changed["revision"]
    assert result("connections", "remove", cid, "--request", data=json.dumps(snapshot))["ok"]
    assert db.exists() and failure("connections", "show", cid) == "connection_not_found"
    lock = next(c for c in result("ls")["connections"] if c["locked"])
    marker = secrets.token_urlsafe(24)
    payload = json.dumps(dict(revision=0,viewRevision=0,password=marker))
    info = result("connections", "unlock", lock["id"], "--request", data=payload)
    assert info["ok"] and marker not in str(info)
    assert result("connections", "show", lock["id"])["connections"][0]["locked"] is False
    assert marker not in str(rpc("auditPage"))
    print("CLI favorite management, read-only editor, stale target and credential handling passed", flush=True)


def terminal_layout(pid):
    def cells(line):
        return sum(2 if east_asian_width(ch) in "WF" else 1 for ch in line)

    for locale in ("C", "zh_CN.UTF-8", "bad_LOCALE"):
        env = dict(ENV, TERM="xterm-256color", NO_COLOR="1", LC_ALL=locale)
        with terminal(implicit=True, env=env) as (master, child, prompt):
            def resize(width):
                fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 32, width, 0, 0))

            resize(80)
            assert b"\x1b" not in prompt(marker=IDLE)
            index = prompt(b"\\help\n", IDLE).decode().splitlines()
            assert all(cells(line) <= 80 and "\x1b" not in line for line in index)
            assert any("RW read/write" in line and "RO read-only" in line and "TX active transaction" in line for line in index)
            commands = [line for line in index if line.startswith("  \\")]
            assert len(commands) == 18 and all(line[30].isalpha() for line in commands)
            demo = prompt(b"\\connections SQLPier\n", IDLE).decode()
            assert "SQLPier · 示例" in demo and "demo" in demo and "#1" in demo
            rows = [line for line in demo.splitlines() if line.startswith(("|", "+"))]
            assert len(rows) == 5 and len(set(map(cells, rows))) == 1 and cells(rows[0]) <= 80, rows
            resize(60)
            narrow = prompt(b"\\?\n", IDLE).decode()
            assert all(cells(line) <= 60 for line in narrow.splitlines())
            assert b"\\connect ID|#N" in prompt(b"\\c\n", IDLE)
            assert b"\\describe TABLE" in prompt(b"\\d\n", IDLE)
            saved = prompt(b"\\l\n", IDLE).decode()
            assert pid in saved and "SQLPier · 示例" in saved and "商城" in saved and "locked" in saved
            assert all(cells(line) <= 60 for line in saved.splitlines()), saved
            assert b"No matching connections" in prompt(b"\\l no_such_profile\n", IDLE)
            connected = prompt(f"\\c {pid}\n".encode()).decode().splitlines()
            assert connected[-1] == "SQLPier  商城/main [Production] RW > ", connected[-1]
            status = prompt(b"\\s\n").decode()
            assert pid in status and "商城" in status and "read-write" in status
            stacked = prompt(b"SELECT id, printf('%095d', id) AS info FROM numbers LIMIT 122;\n")
            assert b"Row 122" in stacked and stacked.count(b" sec)") == 1
            assert re.search(rb"122 rows \(\d+\.\d{3} sec\)", stacked)
            assert re.search(rb"0 rows \(\d+\.\d{3} sec\)", prompt(b"SELECT 1 WHERE 0;\n"))
            prompt(b"CREATE TEMP TABLE row_time(n INTEGER);\n")
            assert re.search(rb"1 row affected \(\d+\.\d{3} sec\)", prompt(b"INSERT INTO row_time VALUES (1);\n"))
            resize(40)
            narrow = prompt(b"\\s\n").decode().splitlines()
            assert narrow[-2:] == ["SQLPier  商城/main", "  [Production] RW > "], narrow[-2:]
            prompt(b"\\disconnect\n", IDLE)
            resize(160)
            wide = prompt(b"\\l\n", IDLE).decode()
            assert pid in wide and "| ID" in wide and "| #" in wide
            assert b"demo/main" in prompt(b"\\c demo\n")
            grid = prompt("SELECT '中文' AS value, 42 AS n;\n".encode()).decode()
            assert re.search(r"1 row \(\d+\.\d{3} sec\)", grid)
            rows = [line for line in grid.splitlines() if line.startswith(("|", "+"))]
            assert len(rows) == 5 and len(set(map(cells, rows))) == 1 and "中文" in rows[3], rows
            grid = prompt("SELECT '中文' AS a, '👩‍💻' AS b, 'e\u0301' AS c;\n".encode()).decode()
            assert "+------+----+---+" in grid and "| 中文 | 👩‍💻 | e\u0301 |" in grid
            resize(60)
            combined = "中" * 26 + "👩‍💻测试中文"
            result = prompt(f"SELECT '{combined}' AS a;\n".encode()).decode()
            body = result.split("Row 1", 1)[1].split("1 row", 1)[0]
            assert "👩‍💻" in body and "".join(body.split()) == "a" + combined
            resize(80)
            for sql, size in [("printf('%065d', 1)", 73), ("'" + "界" * 33 + "'", 74)]:
                grid = prompt(f"SELECT {sql} AS a, 2 AS b;\n".encode()).decode()
                rows = [line for line in grid.splitlines() if line.startswith(("|", "+"))]
                assert list(map(cells, rows)) == [size] * 5, rows
            long_value = "一" * 39 + "ab" + "二" * 35
            result = prompt(f"SELECT '{long_value}' AS a, 2 AS b;\n".encode()).decode()
            body = result.split("Row 1", 1)[1].split("1 row", 1)[0]
            assert all(cells(line) <= 80 for line in body.splitlines())
            assert "".join(body.split()) == "a" + long_value + "b2"
            header = "长" * 48
            result = prompt(f"SELECT 3 AS '{header}', 4 AS b;\n".encode()).decode()
            body = result.split("Columns", 1)[1].split("1 row", 1)[0]
            assert all(cells(line) <= 80 for line in body.splitlines())
            assert header in "".join(body.split()) and "3" in body and "4" in body
            exit_terminal(master, child)
    for term in ("dumb", "xterm-256color"):
        env = dict(ENV, TERM=term)
        env.pop("NO_COLOR", None)
        with terminal(implicit=True, env=env) as (master, child, prompt):
            welcome = prompt(marker=IDLE)
            assert (b"\x1b[" in welcome) == (term != "dumb")
            assert (b"Complete commands" in welcome) == (term != "dumb")
            if term != "dumb":
                assert welcome.endswith(b"\x1b[1;36mSQLPier\x1b[0m > ")
            exit_terminal(master, child)
    print("CLI terminal layout, help, UTF-8 across locales and resizing passed", flush=True)


def terminal_editor(pid):
    env = dict(ENV, TERM="xterm-ghostty", NO_COLOR="1", LC_ALL="C")
    with terminal(env=env) as (master, child, prompt):
        prompt(marker=IDLE)
        prompt(b"\\s\n", IDLE)
        assert b"SESSION" in prompt(UP + b"\n", IDLE)
        prompt(b"\\c demo\n")
        assert b"SESSION" not in prompt(UP + b"\n")
        prompt(b"SELECT 11;\n")
        prompt(b"SELECT 22;\n")
        assert terminal_json(prompt(UP * 2 + b"\n"))["rows"] == [["11"]]
        assert terminal_json(prompt(UP * 2 + DOWN + b"\n"))["rows"] == [["11"]]
        assert terminal_json(prompt(b"SELECT 93;" + UP + DOWN + b"\n"))["rows"] == [["93"]]
        assert terminal_json(prompt(b"\x12" + b"22;\n"))["rows"] == [["22"]]

        # Move over a wide character and replace the middle of a UTF-8 line.
        keys = "SELECT '中X文';".encode() + LEFT * 3 + b"\x7f" + RIGHT + "测试\n".encode()
        assert terminal_json(prompt(keys))["rows"] == [["中文测试"]]
        prompt(b"partial\x03")
        assert terminal_json(prompt(UP + b"\n"))["rows"] == [["中文测试"]]
        # One left arrow after a joined emoji must move just over the semicolon.
        move = prompt("SELECT '👩‍💻';".encode() + LEFT, b"D", raw=True)
        assert move.endswith(LEFT), move[-40:]
        assert terminal_json(prompt(RIGHT + b"\n"))["rows"] == [["👩‍💻"]]
        prompt(b"SELECT\n", b"    -> ")
        assert terminal_json(prompt(UP + b"61;\n"))["rows"] == [["61"]]
        prompt(b" SELECT 74;\n")
        assert terminal_json(prompt(UP + b"\n"))["rows"] == [["61"]]
        prompt(b"SELECT 73;\n")
        prompt(b"SELECT 73;\n")
        assert terminal_json(prompt(UP * 2 + b"\n"))["rows"] == [["61"]]
        pasted = b"\x1b[200~SELECT\n81;\x1b[201~"
        assert b'"rows"' not in prompt(pasted + b"\x03")
        assert terminal_json(prompt(pasted + b"\r"))["rows"] == [["81"]]

        # Merely browsing a writable statement must not run it again.
        prompt(b"CREATE TEMP TABLE seen (n INTEGER);\n")
        assert terminal_json(prompt(b"INSERT INTO seen VALUES (1);\n"))["affectedRows"] == 1
        recalled = prompt(UP + b"\x03")
        assert b"INSERT INTO seen" in recalled and b"affectedRows" not in recalled
        assert b"affectedRows" not in prompt(b"\x12INSERT\x03")
        stacked = b"\x1b[200~INSERT INTO seen VALUES (2);\nINSERT INTO seen VALUES (3);\x1b[201~"
        assert b'"code"' in prompt(stacked + b"\r")
        assert terminal_json(prompt(b"SELECT COUNT(*) FROM seen;\n"))["rows"] == [["1"]]
        assert b"connection_not_found" in prompt(b"\\c unknown\n")
        assert terminal_json(prompt(UP * 2 + b"\n"))["rows"] == [["1"]]
        prompt(b"SELECT 98;\x01\x0b\x03")
        prompt(f"\\c {pid}\n".encode())
        assert b"SELECT" not in prompt(UP + b"\x19\n")
        prompt(b"SELECT 37;\n")
        prompt(f"\\c {pid}\n".encode())
        assert b"SELECT" not in prompt(UP + b"\n")
        prompt(b"SELECT 38;\n")
        prompt(b"\\disconnect\n", IDLE)
        assert b"SELECT" not in prompt(UP + b"\n", IDLE)
        exit_terminal(master, child)

    with terminal("-c", "demo", env=env, redirect=True) as (master, child, prompt):
        prompt()
        assert b"SELECT" not in prompt(UP + b"\n")
        # Block the first result in the pipe. SIGINT during output belongs to
        # that command even if the following query takes long enough to cancel.
        assert child.stdout is not None
        prompt(b"SELECT hex(zeroblob(110000));\n", b";\r\n")
        assert select([child.stdout], [], [], 5)[0]
        child.send_signal(signal.SIGINT)
        assert len(readable(child.stdout)["rows"][0][0]) == 220000
        prompt()
        sql = b"WITH RECURSIVE x(n) AS (VALUES(0) UNION ALL SELECT n+1 FROM x WHERE n<1000000)"
        assert b'"code"' not in prompt(sql + b" SELECT max(n) FROM x;\n")
        measured = readable(child.stdout)
        assert measured["rows"] == [["1000000"]] and measured["elapsedMs"] > 0
        prompt(b"SELECT 45;\n")
        prompt(UP + b"\n")
        exit_terminal(master, child, b"\x04")
        assert [json.loads(line)["rows"] for line in child.stdout] == [[["45"]], [["45"]]]
    print("CLI arrow keys, CJK edits, draft restore, history scope and clean stdout passed", flush=True)


def unavailable_completion(env):
    # The server accepts the lookup but never responds. Editing and cancelling
    # must resume without a retry or a normal query-length wait.
    with tempfile.TemporaryDirectory(dir=ENV["SQLPIER_HOME"]) as temp, socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(Path(temp) / "pier.sock"))
        listener.listen()
        listener.settimeout(5)
        with terminal(env=dict(env, SQLPIER_HOME=temp)) as (master, child, prompt):
            prompt(marker=IDLE)
            prompt(b"\\c de", b"\\c de")
            assert not select([listener], [], [], 0)[0]
            os.write(master, b"\t")
            with listener.accept()[0] as client, client.makefile("rb") as stream:
                client.settimeout(5)
                assert json.loads(stream.readline()) == {"op": "list"}
                prompt(b"\x03", IDLE)
                assert stream.read(1) == b"" and not select([listener], [], [], 0)[0]
            assert b"SESSION" in prompt(b"\\s\n", IDLE)
            exit_terminal(master, child)


def terminal_completion(pid, database):
    env = dict(ENV, TERM="xterm-ghostty", NO_COLOR="1", LC_ALL="C")
    if database == "main":
        unavailable_completion(env)
        with terminal(env=env) as (master, child, prompt):
            fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 4, 39, 0, 0))
            prompt(marker=IDLE)
            choices = prompt(b"\\? \t\x03", IDLE)
            assert b"type more" in choices and b"--More--" not in choices
            exit_terminal(master, child)
        with terminal(env=env) as (master, child, prompt):
            prompt(marker=IDLE)
            options = prompt(b"\\con\t\x03", IDLE)
            assert b"\\connect" in options and b"\\connections" in options
            assert b"SELECT 42" in prompt(b"\\? sel\t\n", IDLE)
            assert b"demo/main" in prompt(b"\\c de\t\n")
            assert b"demo/main" in prompt(b"\\c SQLP\t\n")
            assert b"customer" in prompt(b"\\d ord\t\n")
            assert terminal_json(prompt(b"SEL\t COUNT(*) FR\t ord\t;\n"))["rows"]
            assert b"#1" in prompt(b"\\l SQLPier\n")
            prompt(b"\\c de\t\x03")
            assert b"demo/main" in prompt(b"\\c #\t\n")
            # Completing inside a number or UUID must not append its suffix twice.
            for style in (b"circular", b"list"):
                prompt(b"\\completion " + style + b"\n")
                by_id = prompt(b"\\connect " + pid.encode() + LEFT * (len(pid) - 8) + b"\t\n")
                assert b"/main [Production]" in by_id and b'"code"' not in by_id
                by_number = prompt(b"\\c #1" + LEFT + b"\t\n")
                assert b"demo/main" in by_number and b'"code"' not in by_number
            assert b"SESSION" in prompt(b"\\sta\t\n")
            assert b"markdown" in prompt(b"\\f ma\t\n")
            assert b"set to circular" in prompt(b"\\comp\t cir\t\n")
            assert b"set to vi" in prompt(b"\\editm\t v\t\n")
            assert b"demo/main" in prompt(b"\\c demo\n")
            # Both preferences survive a scope change. Vi moves to L and inserts
            # the missing E. Shift+Tab cycles backwards.
            assert b"set to json" in prompt(b"\\f \t\t\x1b[Z\n")
            assert terminal_json(prompt(b"SELCT 42;\x1b0llaE\n"))["rows"] == [["42"]]
            for mode in (b"", b"\x1b0"):
                assert b'"rows"' not in prompt(b"SELECT 428;" + mode + b"\x04")
            assert b"set to emacs" in prompt(b"\\editmode e\t\n")
            assert b"set to list" in prompt(b"\\completion l\t\n")
            assert terminal_json(prompt(b"SELECT 773;\x01x\x1f\n"))["rows"] == [["773"]]
            assert terminal_json(prompt(b"SELECT 331;\x01\x0b\x19\n"))["rows"] == [["331"]]
            exit_terminal(master, child)
        colored = dict(env)
        colored.pop("NO_COLOR")
        with terminal("-c", pid, env=colored) as (master, child, prompt):
            prompt()
            initial = prompt(b"SELECT (288);\n")
            assert b"\x1b[36mSELECT\x1b[0m" in initial and b"\x1b[1;34m(" in initial
            hinted = prompt(b"SEL" + RIGHT + b"\n")
            assert b"\x1b[90mECT (288);" in hinted and terminal_json(hinted)["rows"] == [["288"]]
            assert b"\x1b[90m" not in prompt(b" SEL\x03")
            prompt(b"\\c demo\n")
            assert b"288" not in prompt(b"SEL\x03")
            exit_terminal(master, child)
    with terminal("-c", pid, env=env) as (master, child, prompt):
        prompt()
        assert database.encode() in prompt(b"\\u " + database[:-1].encode() + b"\t\n")
        assert b"parent_id" in prompt(b"\\d chi\t\n")
        assert terminal_json(prompt(b"SELECT 'SEL\t';\n"))["rows"] == [["SEL"]]
        assert terminal_json(prompt(b"SELECT 37 /* SEL\t */;\n"))["rows"] == [["37"]]
        assert terminal_json(prompt(b"SELECT COUNT(*) FR\t chi\t;\n"))["rows"] == [["0"]]
        assert terminal_json(prompt(b"SELECT 1;" + LEFT * 6 + b"\t\n"))["rows"] == [["1"]]
        for suffix in (b" FROM sample AS s;", b"bel FROM sample s;",
                       b" FROM " + database.encode() + b".sample AS `s`;"):
            assert terminal_json(prompt(b"SELECT s.la" + suffix + LEFT * len(suffix) + b"\t\n"))["rows"] == [["old"]]
        prompt(b"SELECT label FROM sample s\n", b"    -> ")
        assert terminal_json(prompt(b"WHERE s.la\t='old';\n"))["rows"] == [["old"]]
        tx = b"RW TX > "
        prompt(b"BEGIN;\n", tx)
        before = rpc("auditPage", connection=pid)["rows"][0]["id"]
        choices = prompt(b"DELETE FROM sam\t\x03", tx)
        assert b"sample_view" in choices and b"affectedRows" not in choices
        prompt(b"\\editmode vi\n", tx)
        for mode in (b"", b"\x1b0"):
            prompt(b"COMMIT;" + mode + b"\x04", tx)
        prompt(b"\\editmode emacs\n", tx)
        assert rpc("auditPage", connection=pid)["rows"][0]["id"] == before
        assert terminal_json(prompt(b"SELECT label FROM sample WHERE la\t='old';\n", tx))["rows"] == [["old"]]
        prompt(b"ROLLBACK;\n")
        audit = rpc("auditPage", connection=pid, search="CLI")["rows"][:3]
        assert len(audit) == 3 and all(row["source"] == "cli" for row in audit)
        assert len({row["client"] for row in audit}) == 1
        exit_terminal(master, child)
    print("CLI Tab, SQL aliases, history hints, editing modes and audit source passed", flush=True)


def terminal_shortcuts(pid, database, label):
    before = label()
    with terminal(implicit=True, env=dict(ENV, TERM="xterm-256color")) as (master, child, prompt):
        welcome = prompt(marker=IDLE)
        assert b"SQLPier" in welcome and b"\\help" in welcome and b"\\quit" in welcome
        overview = prompt(b"\\?\n", IDLE)
        assert all(k in overview for k in (b"Shell Commands", b"SQL Syntax", b"Command Line", b"\\connect"))
        assert b"\\describe" in prompt(b"\\help Shell Commands\n", IDLE)
        assert b"\\c #1" in prompt(b"\\? \\c\n", IDLE)
        matches = prompt(b"\\? con*\n", IDLE)
        assert b"\\connect" in matches and b"\\connections" in matches
        assert b"SELECT 42" in prompt(b"\\help se?ect\n", IDLE)
        assert b"--request" in prompt(b"\\? sqlpier query\n", IDLE)
        assert b"No matching" in prompt(b"\\? missing_topic\n", IDLE)
        assert b"UTF-8" in prompt(b"\\status\n", IDLE)
        assert pid.encode() in prompt(b"\\l\n", IDLE)
        found = prompt(b"\\l SQLPier\n", IDLE)
        assert b"demo" in found and b"#1" in found and "SQLPier · 示例".encode() in found
        assert b"Unknown connection number" in prompt(b"\\c #999\n", IDLE)
        assert b"demo/main" in prompt(b"\\c #1\n")
        prompt(b"CREATE TEMP TABLE session_marker AS SELECT 7123 AS answer;\n")
        assert b"demo/main" in prompt(b"\\u main\n")
        assert b"7123" in prompt(b"SELECT answer FROM session_marker;\n")
        assert b"No more list pages" in prompt(b"\\more\n")
        assert database.encode() in prompt(f"\\c {pid}\n".encode())
        assert database.encode() in prompt(b"\\db\n")
        assert b"sample" in prompt(b"\\dt sample\n")
        assert b"label" in prompt(b"\\d sample\n")
        if database == "main":
            first = prompt(b"\\dt cli_page_\n")
            assert b"cli_page_099" in first and b"cli_page_100" not in first and b"\\more" in first
            assert b"\\more" in prompt(b"\\? more\n")
            assert b"UTF-8" in prompt(b"\\s\n")
            assert b"markdown" in prompt(b"\\f markdown\n")
            second = prompt(b"\\more\n")
            assert rb"cli\_page\_100" in second and rb"cli\_page\_099" not in second
            prompt(b"\\f table\n")
            assert b"No more list pages" in prompt(b"\\more\n")
            prompt(b"\\dt cli_page_\n")
            prompt(b"SELECT 1;\n")
            assert b"No more list pages" in prompt(b"\\more\n")
        assert database.encode() in prompt(b"\\s\n")
        prompt(b"\\f json\n")
        transactional = b"RW TX > "
        assert terminal_json(prompt(b"BEGIN;\n", transactional))["transactionActive"] is True
        assert b"ROLLBACK" in prompt(b"\\? COMMIT\n", transactional)
        assert b"active" in prompt(b"\\s\n", transactional)
        assert terminal_json(prompt(b"UPDATE sample SET label='draft' WHERE id=1;\n", transactional))["affectedRows"] == 1
        assert b"draft" in prompt(b"SELECT label FROM sample;\n", transactional)
        audit = rpc("auditPage", connection=pid)["rows"][:3]
        assert len(audit) == 3 and all(row["source"] == "cli" for row in audit)
        assert len({row["client"] for row in audit}) == 1 and len(audit[0]["client"]) == 8
        assert "draft" not in str(audit)
        assert label() == before
        # A statement can fail without ending the transaction.
        assert b"query_failed" in prompt(b"INSERT INTO sample VALUES (1, 'duplicate');\n", transactional)
        if database != "main":
            assert b"Duplicate" in prompt(b"SHOW WARNINGS;\n", transactional)
            assert b"Finish transaction" in prompt(b"/* switch */ USE information_schema;\n", transactional)
            assert terminal_json(prompt(b"SELECT DATABASE();\n", transactional))["rows"] == [[database]]
        assert b"draft" in prompt(b"SELECT label FROM sample;\n", transactional)
        for command in (b"\\c demo\n", b"\\u main\n", b"\\disconnect\n", b"\\q\n"):
            assert b"ROLLBACK" in prompt(command, transactional)
        if database == "main":
            # SQLite also supports rolling back the whole transaction on error.
            assert b"query_failed" in prompt(b"INSERT OR ROLLBACK INTO sample VALUES (1, 'duplicate');\n")
            assert before.encode() in prompt(b"SELECT label FROM sample;\n")
        else:
            assert terminal_json(prompt(b"ROLLBACK;\n"))["transactionActive"] is False
            assert terminal_json(prompt(b"USE information_schema;\n"))["sessionDatabase"] == "information_schema"
            recalled = prompt(UP + b"\n")
            assert b"USE information_schema" not in recalled and b'"rows":' not in recalled
            assert terminal_json(prompt(b"SELECT DATABASE();\n"))["rows"] == [["information_schema"]]
            prompt(f"\\u {database}\n".encode())
            recalled = prompt(UP + b"\n")
            assert b"\\u " not in recalled and b'"rows":' not in recalled
            assert terminal_json(prompt(b"SELECT DATABASE();\n"))["rows"] == [[database]]
            # Failing DDL can still end the preceding transaction.
            prompt(b"BEGIN;\n", transactional)
            prompt(b"UPDATE sample SET label='implicit' WHERE id=1;\n", transactional)
            assert label() == before
            assert b"query_failed" in prompt(b"CREATE TABLE sample (id INT);\n")
            assert label() == "implicit"
            assert terminal_json(prompt(f"UPDATE sample SET label='{before}' WHERE id=1;\n".encode()))["affectedRows"] == 1
        assert label() == before
        prompt(b"BEGIN;\n", transactional)
        prompt(b"UPDATE sample SET label='commit' WHERE id=1;\n", transactional)
        prompt(b"COMMIT;\n")
        assert label() == "commit"
        assert terminal_json(prompt(f"UPDATE sample SET label='{before}' WHERE id=1;\n".encode()))["affectedRows"] == 1
        assert label() == before
        exit_terminal(master, child, b"quit\n")
    with terminal("-c",pid,"-d",database, implicit=True) as (master,child,prompt):
        assert pid.encode() not in prompt().splitlines()[-1]
        assert pid.encode() in prompt(b"\\s\n")
        prompt(b"BEGIN;\n", transactional)
        prompt(b"UPDATE sample SET label='discard' WHERE id=1;\n", transactional)
        exit_terminal(master, child, b"\x04")
    assert label() == before
    print("CLI no-argument shell, shortcut discovery, commit, rollback, EOF and session isolation passed", flush=True)


def interactive(pid, label):
    before = label()
    execute(pid, "BEGIN", confirmed=True)
    execute(pid, "UPDATE sample SET label='desktop' WHERE id=1", confirmed=True)
    try:
        with terminal("-c", pid) as (master, child, prompt):
            assert pid.encode() not in prompt().splitlines()[-1]
            assert b"database_unavailable" in prompt(b"\\use other\n")
            assert b"connection_not_found" in prompt(b"\\connect missing\n")
            assert pid.encode() in prompt(b"\\status\n")
            prompt(b"-- ;\n", b"    -> ")
            prompt(b"/* ; */\n", b"    -> ")
            prompt(b"SELECT ';' AS a /* ; */\n", b"    -> ")
            assert terminal_json(prompt(b"; -- trailing\n"))["rows"] == [[";"]]
            assert b'"code"' in prompt(b"SELECT 1; SELECT 2;\n")
            assert b'"code"' in prompt(b"SELECT 1; DELETE FROM sample;\n")
            assert before.encode() in prompt(b"SELECT label FROM sample;\n")
            prompt(b"SELECT\n", b"    -> ")
            prompt(b"\x03")
            assert terminal_json(prompt(b"SELECT 1;\n"))["rows"] == [["1"]]
            # Drain the redraw so Ctrl+C is delivered to the query, not the editor.
            prompt((SLOW + ";\n").encode(), b";\r\n")
            time.sleep(.2)
            assert b"interrupted" in prompt(b"\x03")
            assert terminal_json(prompt(b"SELECT 2;\n"))["rows"] == [["2"]]
            assert b"demo/main" in prompt(b"\\connect demo\n")
            prompt(b"\\use main\n")
            prompt(b"\\format markdown\n")
            assert b"| 42 |" in prompt(b"SELECT 42;\n")
            prompt(b"\\disconnect\n", IDLE)
            assert b"Use \\connect" in prompt(b"SELECT 1;\n", IDLE)
            # Drain the echo before waiting for the foreground process to exit.
            prompt(b"\\quit\n", b"\\quit\r\n")
            assert child.wait(timeout=4) == 0
        with terminal("-c", pid) as (master, child, prompt):
            prompt()
            exit_terminal(master, child, b"\x04")
        with terminal("-c", "demo") as (master, child, prompt):
            prompt()
            child.kill()
            assert wait_terminal(master, child) == -signal.SIGKILL
        # The service must reclaim even the killed demo, or stop below will fail.
        assert execute(pid, "SELECT label FROM sample")["rows"] == [["desktop"]]
    finally:
        execute(pid, "ROLLBACK", confirmed=True)
        rpc("close", id=pid, session="main", lease=LEASES.pop((pid, "main")))
    assert label() == before
    print("CLI terminal switching, Ctrl+C, EOF and separate transaction passed", flush=True)


def cli_reuse(pid):
    # Each invocation starts a new OS process. Compare the server's connection ID
    # as well as the timing report, with MCP sharing disabled and then enabled.
    target = ["-c", pid]
    sql = "SELECT CONNECTION_ID()"
    first = result("query", *target, "--timing", "-e", sql)
    assert first["timing"]["connection"] == "fresh"
    identity = first["rows"]
    assert identity != execute(pid, sql, confirmed=True)["rows"]

    def check(page, source="reset"):
        assert page["rows"] == identity and page["timing"]["connection"] == source
        assert page["timing"]["connectUs"] == 0

    for _ in range(4):
        check(result("query", *target, "--timing", "-e", sql))
    task = result("start", *target, "-e", sql)["task"]
    check(result("get", *target, task, "--timing"))
    assert result("explain", *target, "-e", "SELECT * FROM sample")["count"]
    check(result("query", *target, "--timing", "-e", sql))
    assert result("indexes", *target, "sample")["count"]
    check(result("query", *target, "--timing", "-e", sql), "reused")
    set_scope(rpc, pid, "read")
    remote = mcp("run_query", connection=pid, sql=sql)["structuredContent"]
    assert remote["rows"] != identity
    set_scope(rpc, pid, "off")
    check(result("query", *target, "--timing", "-e", sql))
    print("CLI physical connection shared across processes, isolated from desktop and MCP", flush=True)


def engine(image):
    with isolated_server("cli-" + secrets.token_hex(5), image, object_fixtures=True, process_fixtures=True) as pid:
        try:
            execute(pid, "CREATE TABLE sample (id INT PRIMARY KEY, label VARCHAR(80)) ENGINE=InnoDB", confirmed=True)
            execute(pid, "INSERT INTO sample VALUES (1,'old')", confirmed=True)
            for sql in [
                "CREATE TABLE child (id INT PRIMARY KEY, parent_id INT, FOREIGN KEY(parent_id) REFERENCES sample(id)) ENGINE=InnoDB",
                "CREATE VIEW sample_view AS SELECT id FROM sample",
                "CREATE TRIGGER sample_trigger BEFORE INSERT ON child FOR EACH ROW SET NEW.id=NEW.id",
                "CREATE PROCEDURE sample_procedure() SELECT 1",
                "CREATE FUNCTION sample_function() RETURNS INTEGER DETERMINISTIC RETURN 1",
            ]:
                execute(pid, sql, confirmed=True)
            cli_reuse(pid)
            terminal_completion(pid, "sqlpier_ci")
            diagnostics = result("query", "-c", pid, "--compact", "-e",
                                 "SELECT @@innodb_page_size, @@collation_database")
            assert int(diagnostics["rows"][0][0]) > 0 and diagnostics["rows"][0][1]
            assert diagnostics["elapsedMs"] >= 0
            invalid = json.dumps({"statements": [{"sql": "SELECT 1"}, {"sql": "SELECT @@session.innodb_page_size"}]})
            rejected = run("query", "-c", pid, "--format", "table", "--request", data=invalid, success=False)
            assert rejected.stderr.count("Statement 2.") == 1 and "@@innodb_page_size" in rejected.stderr
            assert rejected.stderr.count("Invalid scope") == 1
            reads(pid, "sqlpier_ci")
            catalog(pid, "sqlpier_ci")
            tasks(pid, "sqlpier_ci")
            single_and_export(pid, "sqlpier_ci")
            kill_local_query(pid)
            def label():
                return execute(pid, "SELECT label FROM sample")["rows"][0][0]

            terminal_shortcuts(pid, "sqlpier_ci", label)
            writes(pid, "sqlpier_ci", label)
        finally:
            rpc("close", id=pid, session="main", lease=LEASES.pop((pid, "main")))


def main():
    with tempfile.TemporaryDirectory(prefix="pier-cli-", dir="/private/tmp") as tmp:
        ENV["SQLPIER_HOME"] = tmp
        root = Path(tmp)
        check_terminal_json()
        preflight(root)
        server = subprocess.Popen([BIN, "serve"], env=ENV, stdin=subprocess.DEVNULL)
        try:
            for _ in range(100):
                if (root / "pier.sock").exists():
                    break
                time.sleep(.025)
            assert rpc("ping")["pid"] == server.pid
            assert "USAGE" in run("stop", "--help").stdout
            assert rpc("ping")["pid"] == server.pid
            db = root / "orders.db"
            with closing(sqlite3.connect(db)) as handle:
                handle.executescript("""
                    CREATE TABLE sample (id INTEGER PRIMARY KEY, label TEXT);
                    INSERT INTO sample VALUES (1, 'old');
                    CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES sample(id));
                    CREATE INDEX child_parent ON child(parent_id);
                    CREATE VIEW sample_view AS SELECT id FROM sample;
                    CREATE TRIGGER sample_trigger AFTER INSERT ON child BEGIN SELECT 1; END;
                    CREATE TABLE numbers (id INTEGER PRIMARY KEY);
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<50001)
                    INSERT INTO numbers SELECT i FROM n;
                """)
                pid = rpc("save", profile=dict(name="商城", sqlite=str(db), environment="Production", readonly=False))["id"]
                rpc("save_locked", profile=dict(name="商城", host="127.0.0.1", user="locked", remember=False))
                terminal_layout(pid)
                terminal_editor(pid)
                terminal_completion(pid, "main")
                command_reference()
                discovery(root, pid)
                connection_management(db)
                reads(pid, "main")
                catalog(pid, "main")
                tasks(pid, "main")
                single_and_export(pid, "main")
                formatting(root, pid)
                def label():
                    return handle.execute("SELECT label FROM sample").fetchone()[0]

                for index in range(102):
                    handle.execute(f"CREATE VIEW cli_page_{index:03} AS SELECT 1 AS n")
                terminal_shortcuts(pid, "main", label)
                writes(pid, "main", label)
                if "--expiry" in sys.argv:
                    expiry(pid, label)
                isolation(pid, label)
                delivery(root, pid, label)
                version_preflight(root)
                copy_delivery(root)
                operation_delivery(root)
                page_consistency(root, pid)
                terminal_receipt(root, pid)
                interactive(pid, label)
                print("CLI discovery, SQLite, formats, cached pages and managed writes passed", flush=True)
            if "--engines" in sys.argv:
                for image in ("mysql:8.4", "mariadb:10.11"):
                    engine(image)
            assert rpc("stop") and server.wait(timeout=5) == 0
        finally:
            stop_fixture(server)


if __name__ == "__main__":
    main()
