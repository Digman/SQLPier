"""通过真实 stdio 桥和回环 MySQL 协议检查 MCP 登录次数、会话隔离和回收。"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import socket
import struct
import subprocess
import threading
import time
from typing import TYPE_CHECKING
from uuid import uuid4

from integration import BIN, frame
from transport import result, send as packet
if TYPE_CHECKING:
    from .catalog import COL, EOF, fixture, released, rows
    from .mcp_tools import bridge, target
else:
    from catalog import COL, EOF, fixture, released, rows
    from mcp_tools import bridge, target


class Reads:
    def __init__(self):
        self.streams = []
        self.mode = ""
        self.table = b"orders"
        self.queries = []
        self.key_reads = 0
        self.key_mode = ""
        self.started, self.resume = threading.Event(), threading.Event()

    def hold(self):
        self.mode = "hold"
        self.started.clear()
        self.resume.clear()

    def __call__(self, stream, sql, readonly):
        if sql == b"EXPLAIN SELECT 1":
            assert readonly
            result(stream, [b"1", b"SIMPLE"])
            return True
        if b"/*route=fixture*/" in sql:
            self.queries.append(sql)
            values = [b"42"]
        elif sql == b"SELECT VERSION()":
            values = [b"5.5.5-10.11.6-MariaDB-private"]
        elif sql == b"SELECT 42":
            values = [b"42"]
        elif sql.startswith(b"SELECT SCHEMA_NAME AS db FROM information_schema.SCHEMATA "):
            values = [b"fixture"]
        elif b" FROM information_schema." in sql:
            assert b"TABLE_SCHEMA=DATABASE()" in sql
            if sql.startswith(b"SELECT TABLE_NAME,TABLE_TYPE "):
                values = [self.table, b"BASE TABLE"]
            elif sql.startswith(b"SELECT TABLE_NAME,TABLE_TYPE,TABLE_COMMENT"):
                assert b"OR TABLE_COMMENT LIKE" in sql
                if b"ORDER BY CASE" in sql:
                    assert sql.count(b"TABLE_COMMENT LIKE") == 2 and b"TABLE_NAME LIKE '%ord%'" in sql
                values = [self.table, b"BASE TABLE", "订单".encode()]
            elif sql.startswith(b"SELECT TABLE_NAME,COLUMN_NAME,"):
                assert b"OR COLUMN_COMMENT LIKE" in sql
                if b"ORDER BY CASE" in sql:
                    assert sql.count(b"COLUMN_COMMENT LIKE") == 3 and b"OR TABLE_NAME LIKE '%ord%'" in sql
                values = [b"orders", b"id", b"int", "编号".encode()]
            elif sql.startswith(b"SELECT k.TABLE_NAME,k.CONSTRAINT_NAME,k.ORDINAL_POSITION"):
                assert readonly and b"k.REFERENCED_TABLE_SCHEMA=DATABASE()" in sql
                assert b"CAST(k.TABLE_SCHEMA AS BINARY)=CAST(k.REFERENCED_TABLE_SCHEMA AS BINARY)" in sql
                self.key_reads += 1
                if self.key_mode == "hold":
                    self.started.set()
                    assert self.resume.wait(8)
                if self.key_mode == "oversized":
                    rows(stream, 6, [(b"orders", b"fk", str(i + 1).encode(), b"id", b"groups", b"id")
                                     for i in range(10001)])
                    return True
                rows(stream, 6, [(b"orders", b"fk", b"1", b"id", b"owners", b"id"),
                                 (b"owners", b"fk", b"1", b"group_id", b"groups", b"id")])
                return True
            elif sql.startswith(b"SELECT k.TABLE_SCHEMA AS source_schema"):
                assert b"REFERENCED_TABLE_SCHEMA=DATABASE()" in sql or b"k.TABLE_NAME='orders'" in sql
                if b"TABLE_NAME='groups'" in sql:
                    values = [b"fixture", b"owners", b"fk", b"1", b"group_id", b"fixture", b"groups", b"id", b"RESTRICT", b"CASCADE"]
                else:
                    values = [b"fixture", b"orders", b"fk", b"1", b"id", b"fixture", b"owners", b"id", b"RESTRICT", b"CASCADE"]
            else:
                assert b"TABLE_NAME='orders'" in sql or b"TABLE_NAME='groups'" in sql
                if sql.startswith(b"SELECT COLUMN_NAME AS "):
                    values = [b"id", b"int", b"NO", b"PRI", None, b"", None, b""]
                elif sql.startswith(b"SELECT INDEX_NAME,"):
                    values = [b"PRIMARY", b"0", b"1", b"id", None, b"A", b"BTREE"]
                else:
                    assert sql.startswith(b"SELECT CONSTRAINT_NAME,")
                    values = [b"fk", b"1", b"id", b"fixture", b"owners", b"id"]
        elif sql == b"SHOW CREATE TABLE `orders`":
            values = [b"orders", b"CREATE TABLE `orders` (`id` int)"]
        elif sql == b"SELECT * FROM `orders` LIMIT 5":
            values = [b"7"]
        else:
            return False
        assert readonly
        self.streams.append(stream)
        mode, self.mode = self.mode, ""
        if mode == "hold":
            self.started.set()
            assert self.resume.wait(32)
        if mode == "disconnect":
            result(stream, values, interrupt=True)
            stream.shutdown(socket.SHUT_RDWR)
        elif mode == "denied":
            packet(stream, 1, b"\xff\x76\x04#42000Fixture access denied")
        elif mode == "large":
            result(stream, [b"x" * ((4 << 20) + 1)])
        elif mode == "too_many":
            rows(stream, 2, [(b"orders", b"VIEW")] * 501)
        elif mode == "missing":
            rows(stream, len(values), [])
        else:
            status = {"transaction": 3, "readonly_tx": 0x2002, "manual": 0}.get(mode, 2)
            result(stream, values, status=status)
        return True


def call(send, saved, name, *, error=None, **args):
    request = frame("tools/call", name=name, arguments=dict(connection=saved["id"], **args))
    reply = send(request)["result"]
    data = reply["structuredContent"]
    assert reply["isError"] == bool(error) and data.get("code") == error, (name, data.get("code"))
    return data


class Writes:
    """Check COM_STMT_PREPARE vs COM_STMT_EXECUTE, without storing application values."""
    def __init__(self):
        self.mode = ""
        self.writes = self.commits = self.rollbacks = 0
        self.started, self.resume = threading.Event(), threading.Event()

    def __call__(self, stream, sql, readonly):
        if sql == b"SELECT 1 FROM `other_fixture`.`orders` LIMIT 0":
            assert not readonly
            rows(stream, 1, [])
            return True
        if sql == b"COMMIT":
            self.commits += 1
            if self.mode == "lost":
                stream.shutdown(socket.SHUT_RDWR)
                return True
        elif sql == b"ROLLBACK":
            self.rollbacks += 1
        elif sql != b"START TRANSACTION":
            return False
        packet(stream, 1, b"\0\0\0\x02\0\0\0")
        return True

    def prepared(self, stream, req, readonly):
        assert not readonly
        if req[0] == 0x19:
            return
        if req[0] == 0x16:
            if req[1:].startswith(b"SELECT e.TRANSACTIONS,k.COLUMN_NAME"):
                sid, columns = 11, 2
            else:
                assert req[1:] == b"UPDATE `other_fixture`.`orders` SET `name`=? WHERE `id`=?"
                sid, columns = 12, 0
            packet(stream, 1, struct.pack("<BIHHBH", 0, sid, columns, 2, 0, 0))
            for i, data in enumerate([COL,COL,EOF] * (2 if columns else 1), 2):
                packet(stream, i, data)
            return
        sid, = struct.unpack("<I",req[1:5])
        if sid == 11:
            assert req[16:] == b"\rother_fixture\x06orders"
            rows(stream, 2, [(b"NO" if self.mode == "unsafe" else b"YES", b"id")], binary=True)
            return
        assert sid == 12 and req[16:] == b"\x08a'\\?;--!\x0242"
        self.writes += 1
        if self.mode == "hold":
            self.started.set()
            assert self.resume.wait(5)
        packet(stream, 1, b"\0\x01\0\x03\0" + struct.pack("<H", int(self.mode == "warning")))


def write_transactions():
    with fixture(BIN) as (peer, rpc, original, env, restart), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        peer.metadata = driver = Writes()
        peer.prepared = driver.prepared
        saved = rpc("save", profile={**original, "readonly":False}, password="")
        pid = saved["id"]
        def share():
            rpc("permissionsScoped", scope="read", confirmWrite=True,
                targets=[target(pid, via=rpc, write=["other_fixture"])])

        def update(**args):
            return call(client, saved, "write_row", operation="update", table="orders",
                        values=dict(name="a'\\?;--!"), primaryKey={"id":42}, **args)

        share()
        update(database="fixture",error="write_denied")
        assert peer.logins == 0
        assert update(database="other_fixture") == dict(committed=True,affectedRows=1)
        assert driver.writes == driver.commits == 1 and peer.logins == 1
        driver.mode = "unsafe"
        update(database="other_fixture",error="write_target_unavailable")
        assert driver.rollbacks == 1 and driver.writes == 1
        driver.mode = "warning"
        update(database="other_fixture",error="write_warning")
        assert driver.writes == 2 and driver.rollbacks == 2 and driver.commits == 1
        driver.mode = "lost"
        update(database="other_fixture",error="write_outcome_unknown")
        assert driver.writes == 3 and driver.commits == 2
        driver.mode = "hold"
        pending = pool.submit(update, database="other_fixture", error="write_denied")
        try:
            assert driver.started.wait(4)
            rpc("permissionsScoped",scope="read",targets=[target(pid, via=rpc)])
            share()
        finally:
            driver.resume.set()
        pending.result(timeout=5)
        assert driver.writes == 4 and driver.commits == 2 and driver.rollbacks == 3
        restart()
        assert target(pid, via=rpc)["expectedWriteDatabases"] == ["other_fixture"]
        update(database="other_fixture",error="connection_locked")
        print("MySQL row changes: binding, transaction, revocation before commit, lost reply and restart OK")


def connection_writes():
    with fixture(BIN) as (peer, rpc, original, env, restart), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        peer.metadata = driver = Writes()
        peer.prepared = driver.prepared
        saved = rpc("save", profile={**original, "readonly":False}, password="")
        pid = saved["id"]
        rpc("permissionsScoped", scope="writeAll", confirmWrite=True, targets=[target(pid, via=rpc)])
        restart()
        assert target(pid, via=rpc)["expectedScope"] == "writeAll" and peer.logins == 0
        rpc("unlock", id=pid, password="")
        assert peer.logins == 0

        def update(**args):
            return call(client, saved, "write_row", database="other_fixture", table="orders",
                        operation="update", values=dict(name="a'\\?;--!"), primaryKey={"id":42}, **args)

        assert update() == dict(committed=True, affectedRows=1)
        driver.mode = "hold"
        pending = pool.submit(update, error="write_denied")
        try:
            assert driver.started.wait(4)
            rpc("permissionsScoped", scope="read", targets=[target(pid, via=rpc, write=["fixture"])])
        finally:
            driver.resume.set()
        pending.result(timeout=5)
        update(error="write_denied")
        assert driver.writes == 2 and driver.commits == driver.rollbacks == 1
        print("Connection writes: no discovery, restart, non-default database and in-flight narrowing OK")


def query_hints():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        rpc("permission", id=saved["id"], enabled=True)
        sql = "/*route=fixture*/ SELECT /*+ READ_CONSISTENCY(WEAK) QUERY_TIMEOUT(1000000) */ 42 -- 中文"
        assert call(client, saved, "run_query", sql=sql)["rows"] == [["42"]]
        assert call(client, saved, "explain_query", sql=sql)["rows"]
        assert rpc("query", id=saved["id"], revision=0, sql=sql)["rows"] == [["42"]]
        assert reads.queries == [sql.encode(), ("EXPLAIN " + sql).encode(), sql.encode()]
        for suffix in ["\n; SELECT 1", "\n/*! + 1 */", "\n/*M! + 1 */", "\n; DELETE FROM orders"]:
            call(client, saved, "run_query", sql=sql + suffix, error="read_rejected")
        assert len(reads.queries) == 3
        assert call(client, saved, "search_schema", keyword="订单")["rows"][0][2] == "订单"
        assert call(client, saved, "search_columns", keyword="编号")["rows"][0][3] == "编号"
        assert call(client, saved, "search_schema", keyword="ord 订单", match="all")["rows"][0][0] == "orders"
        assert call(client, saved, "search_columns", keyword="ord id 编号", match="all")["rows"][0][1] == "id"
        context = call(client, saved, "get_table_context", tables=["orders"], include_ddl=True)
        assert context["dialect"] == dict(family="mariadb", version="10.11.6")
        assert context["tables"][0]["foreignKeys"]["rows"][0][6] == "owners"
        assert "private" not in str(context) and reads.key_reads == 0
        path = call(client, saved, "get_table_context", tables=["orders", "groups"], include_path=True)["path"]
        assert [step["to"] for step in path] == ["owners", "groups"]
        assert reads.key_reads == 1
        editor = rpc("save", profile={**saved, "readonly": False}, password="")
        statements = []
        def editor_query(stream, query, readonly):
            if query != sql.encode():
                return False
            statements.append((query, readonly))
            result(stream, [b"42"])
            return True
        peer.metadata = editor_query
        for profile, writable in [(saved, False), (editor, True)]:
            scope = dict(id=profile["id"], session=f"hints-{writable}")
            job = rpc("start", **scope, sql=sql, revision=0, editorRun=True, confirmed=writable)
            deadline = time.monotonic() + 5
            page = rpc("page", job=job["job"], observed=0, waitMs=1000)
            while not page.get("done") and not page.get("error"):
                assert time.monotonic() < deadline
                page = rpc("page", job=job["job"], observed=page["total"], waitMs=1000)
            assert not page["error"] and page["rows"] == [["42"]]
            assert rpc("close", **scope, lease=job["lease"])
        assert statements == [(sql.encode(), True), (sql.encode(), False)]
        print("MCP and desktop read-only/writable tabs: OceanBase hints, comments, literal search and dialect OK")


def path_boundaries():
    with (fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as first,
          bridge(BIN, env) as second, ThreadPoolExecutor(max_workers=1) as pool):
        peer.metadata = reads = Reads()
        pid = saved["id"]
        rpc("permission", id=pid, enabled=True)
        args = dict(tables=["orders", "groups"], include_path=True)
        reads.key_mode = "hold"
        pending = pool.submit(call, first, saved, "get_table_context", error="not_shared", **args)
        try:
            assert reads.started.wait(4)
            rpc("permission", id=pid, enabled=False)
            call(second, saved, "get_table_context", error="not_shared", **args)
            rpc("permission", id=pid, enabled=True, accessRevision=2)
        finally:
            reads.resume.set()
        assert pending.result(timeout=5)["code"] == "not_shared" and reads.key_reads == 1
        reads.key_mode = "oversized"
        call(second, saved, "get_table_context", error="result_too_large", **args)
        reads.key_mode = ""
        assert len(call(first, saved, "get_table_context", **args)["path"]) == 2
        assert reads.key_reads == 3
        print("MCP join paths: in-flight revocation, regrant, key budget and independent clients OK")


def benchmark(legacy):
    for delay in (0, 30, 100, 200):
        with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as send:
            peer.roundtrip = delay / 1000
            peer.metadata = reads = Reads()
            rpc("permission", id=saved["id"], revision=0, enabled=True)
            pid = rpc("ping")["pid"]

            def rss():
                return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], timeout=2))

            before = rss()
            assert peer.logins == 0
            table = dict(table="orders")
            elapsed = []
            for name, args in [("list_databases", {}), ("list_tables", {}),
                               ("search_schema", dict(keyword="ord")), ("search_columns", dict(keyword="id")),
                               ("describe_table", table), ("list_indexes", table), ("list_foreign_keys", table),
                               ("show_create_table", table), ("compare_schema", dict(table, other_table="orders")),
                               ("sample_table", table)]:
                start = time.monotonic()
                data = call(send, saved, name, **args)
                elapsed.append((time.monotonic() - start) * 1000)
                assert data["equal"] if name == "compare_schema" else data["rows"]
            assert len(reads.streams) == 11 and peer.logins == (11 if legacy else 2)
            assert peer.default_database == [False] + [True] * (peer.logins - 1)
            warm = rss()
            rpc("schemaTrim")
            print("legacy" if legacy else "reuse", delay, "ms first-db/describe/sample/total",
                  [round(v, 2) for v in (elapsed[1], elapsed[4], elapsed[-1], sum(elapsed))],
                  "logins", peer.logins, "reads", len(reads.streams), "RSS KiB before/warm/trim",
                  before, warm, rss(), flush=True)


def isolation():
    with fixture(BIN) as (peer, rpc, saved, env, restart), bridge(BIN, env) as a, bridge(BIN, env) as b:
        peer.metadata = reads = Reads()
        rpc("permission", id=saved["id"], enabled=True)
        assert peer.logins == 0

        def read(client=a, **args):
            data = call(client, saved, "list_tables", **args)
            assert data["rows"][0][0] == reads.table.decode()
            return reads.streams[-1]

        first = read()
        reads.table = b"changed"
        assert read(database="fixture") is first
        second = read(b)
        assert second is not first and read() is first
        other = read(database="other_fixture")
        assert other in peer.other_database and first not in peer.other_database
        released(second)
        pair = call(a, saved, "compare_schema", table="orders", other_table="orders", other_database="other_fixture")
        assert pair["equal"] and reads.streams[-2:] == [first, other]
        assert rpc("list")[1]["database"] == "fixture" and peer.logins == 3
        call(a, saved, "list_databases")
        dbs = reads.streams[-1]
        assert not peer.default_database[-1]
        call(a, saved, "list_databases")
        assert reads.streams[-1] is dbs
        released(first)
        assert read(database="other_fixture") is other
        assert call(a, saved, "sample_table", database="other_fixture", table="orders")["rows"] == [["7"]]
        assert reads.streams[-1] is other
        released(other)
        reused = read()
        before = peer.logins
        for tool in ("run_query", "explain_query", "start_query"):
            reply = call(a, saved, tool, sql="SELECT 1")
            if tool == "start_query":
                task = reply["task"]
                for _ in range(100):
                    reply = call(a, saved, "get_query", task=task)
                    if reply["done"]:
                        break
                    time.sleep(.01)
            assert reply["rows"]
        assert read() is reused and peer.logins == before + 3
        call(a, saved, "run_query", sql="DELETE FROM orders", error="read_rejected")
        assert peer.logins == before + 3
        request = frame("tools/call", name="list_tables", arguments=dict(connection=saved["id"]))
        for unknown in (None, "invalid", "00000000-0000-0000-0000-000000000000"):
            assert not rpc("mcp", bridge=unknown, request=request)["result"]["isError"]
            released(reads.streams[-1])
        assert read() is reused
        duplicate = rpc("save", profile=dict(saved, name="Second fixture"), password="")
        rpc("permission", id=duplicate["id"], enabled=True)
        call(a, duplicate, "list_tables")
        distinct = reads.streams[-1]
        assert distinct is not reused and read() is reused
        restart()
        released(reused)
        released(distinct)
        call(a, saved, "list_tables", error="connection_locked")
        print("MCP isolation: clients, databases, profiles, fresh rows, LRU, samples, single-use SQL, exit OK")


def failures():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        rpc("permission", id=saved["id"], enabled=True)
        for mode, error in [("disconnect", "read_failed"), ("denied", "read_failed"),
                            ("transaction", None), ("readonly_tx", None), ("manual", None),
                            ("large", "result_too_large"), ("too_many", "result_too_large")]:
            call(client, saved, "list_tables")
            before = reads.streams[-1]
            count = len(reads.streams)
            reads.mode = mode
            call(client, saved, "list_tables", error=error)
            assert len(reads.streams) == count + 1 and reads.streams[-1] is before, mode
            released(before)
        for tool in ("describe_table", "show_create_table", "compare_schema"):
            args = dict(table="orders")
            if tool == "compare_schema":
                args["other_table"] = "orders"
            reads.mode = "missing"
            call(client, saved, tool, error="table_unavailable", **args)
            released(reads.streams[-1])
        call(client, saved, "list_tables")
        old = reads.streams[-1]
        peer.identity_mode = "masked"
        call(client, saved, "list_tables", database="other_fixture")
        released(reads.streams[-1])
        peer.identity_mode = "normal"
        call(client, saved, "list_tables")
        assert reads.streams[-1] is old
        old.shutdown(socket.SHUT_RDWR)
        released(old)
        count = len(reads.streams)
        call(client, saved, "list_tables")
        assert reads.streams[-1] is not old and len(reads.streams) == count + 1
        assert "SELECT" not in str(rpc("audit")) and "orders" not in str(rpc("audit"))
        print("MCP failures: disconnect, no replay, denial, transaction flags, result limits, identity OK")


def invalidate():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        pid = saved["id"]

        def read():
            call(client, saved, "list_tables")
            return reads.streams[-1]

        def share():
            p = rpc("list")[1]
            rpc("permission", id=pid, revision=p["revision"], viewRevision=p["viewRevision"],
                accessRevision=p["accessRevision"], enabled=True)

        share()
        first = read()
        rpc("presentation", id=pid, name="Renamed", mode="Manual", revision=0, viewRevision=0)
        rpc("unlock", id=pid, viewRevision=1, password="")
        assert read() is first
        rpc("unlock", id=pid, viewRevision=1, password="fixture-only")
        released(first)
        second = read()
        share()
        released(second)
        current = read()
        target = dict(id=pid, revision=0, viewRevision=1, accessRevision=2, expectedMCP=True)
        rpc("permissions", reject=True, targets=[dict(target, accessRevision=1)], enabled=False)
        assert read() is current
        rpc("permissions", targets=[target], enabled=False)
        released(current)
        call(client, saved, "list_tables", error="not_shared")
        share()
        current = read()
        rpc("update", id=pid, revision=0, viewRevision=1, expectedMCP=True,
            profile=dict(database="other_fixture"), password="")
        released(current)
        call(client, saved, "list_tables", error="not_shared")
        share()
        current = read()
        assert current in peer.other_database
        path = Path(env["SQLPIER_HOME"], "connections.json")
        document = json.loads(path.read_text())
        document["connections"][0]["database"] = "fixture"
        path.write_text(json.dumps(document))
        assert not rpc("reloadConnections")["profiles"][1]["mcp"]
        released(current)
        share()
        call(client, saved, "list_tables", error="connection_locked")
        rpc("unlock", id=pid, revision=2, viewRevision=1, password="")
        current = read()
        rpc("remove", id=pid, revision=2, viewRevision=1)
        released(current)
        call(client, saved, "list_tables", error="not_shared")
        print("MCP invalidation: presentation, unlock, regrant, batch, edit, external reload, lock, remove OK")


def rotate_during_login():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        reads = Reads()

        def login(stream, sql, readonly):
            if sql == b"SET NAMES utf8mb4" and not reads.started.is_set():
                reads.started.set()
                assert reads.resume.wait(5)
            return reads(stream, sql, readonly)

        peer.metadata = login
        rpc("permission", id=saved["id"], enabled=True)
        pending = pool.submit(call, client, saved, "list_tables", error="interrupted")
        try:
            assert reads.started.wait(3)
            rpc("unlock", id=saved["id"], password="replacement")
        finally:
            reads.resume.set()
        pending.result(timeout=4)
        assert not reads.streams
        call(client, saved, "list_tables")
        assert len(reads.streams) == 1 and peer.logins == 2
        print("MCP credential change during handshake: no stale statement OK")


def in_flight(timeout):
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env, 32) as client, ThreadPoolExecutor(1) as pool:
        peer.metadata = reads = Reads()
        pid = saved["id"]
        rpc("permission", id=pid, enabled=True)
        request = frame("tools/call", name="list_tables", arguments=dict(connection=pid))
        bridge_id = str(uuid4())

        def concurrent():
            assert not rpc("mcp", bridge=bridge_id, request=request)["result"]["isError"]

        # Changing a temporary password preserves completed tasks. A later
        # cancellation must not attempt another login with the old credentials.
        completed = call(client, saved, "start_query", sql="SELECT 42")["task"]
        for _ in range(100):
            if call(client, saved, "get_query", task=completed)["done"]:
                break
            time.sleep(.01)
        else:
            raise AssertionError("background query did not finish")
        reads.hold()
        pending_task = call(client, saved, "start_query", sql="SELECT 42")["task"]
        try:
            assert reads.started.wait(3)
            attempts = len(peer.default_database)
            rpc("unlock", id=pid, password="replacement")
            assert call(client, saved, "cancel_query", task=pending_task)["stopRequested"]
            assert len(peer.default_database) == attempts and not peer.killed.is_set()
            call(client, saved, "get_query", task=pending_task, error="interrupted")
            assert call(client, saved, "get_query", task=completed)["rows"] == [["42"]]
            rpc("unlock", id=pid, password="")
        finally:
            reads.resume.set()
        released(reads.streams[-1])

        # Acknowledging KILL does not mean the original statement has returned.
        reads.hold()
        task = call(client, saved, "start_query", sql="SELECT 42")["task"]
        try:
            assert reads.started.wait(3)
            before = peer.logins
            for _ in range(2):
                assert call(client, saved, "cancel_query", task=task)["stopRequested"]
            assert peer.killed.is_set() and peer.logins == before + 1, (before, peer.logins)
            call(client, saved, "get_query", task=task, error="interrupted")
        finally:
            reads.resume.set()
        released(reads.streams[-1])

        # A local request without a bridge cannot be pooled, but its fixed
        # reads are still subject to the same credential changes.
        reads.hold()
        pending = pool.submit(rpc, "mcp", request=request)
        try:
            assert reads.started.wait(3)
            rpc("unlock", id=pid, password="changed")
            rpc("unlock", id=pid, password="")
        finally:
            reads.resume.set()
        assert pending.result(timeout=4)["result"]["structuredContent"]["code"] == "interrupted"
        released(reads.streams[-1])
        for operation in ("concurrent", "unrelated", "trim", "rotate", "revoke", "timeout", "rotate_timeout"):
            if operation.endswith("timeout") and not timeout:
                continue
            if operation == "concurrent":
                concurrent()
            else:
                call(client, saved, "list_tables")
            old = reads.streams[-1]
            reads.hold()
            peer.killed.clear()
            start = time.monotonic()
            error = {"revoke": "not_shared", "timeout": "interrupted", "rotate": "interrupted",
                     "rotate_timeout": "interrupted"}.get(operation)
            if operation == "concurrent":
                pending = pool.submit(concurrent)
            else:
                pending = pool.submit(call, client, saved, "list_tables", error=error)
            try:
                assert reads.started.wait(3) and reads.streams[-1] is old
                if operation == "concurrent":
                    concurrent()
                    assert reads.streams[-1] is not old
                elif operation == "unrelated":
                    locked = rpc("save_locked", profile=dict(saved, name="Locked fixture"))
                    rpc("permission", id=locked["id"], enabled=True)
                    other = frame("tools/call", name="list_tables", arguments=dict(connection=locked["id"]))
                    reply = rpc("mcp", bridge=bridge_id, request=other)["result"]
                    assert reply["structuredContent"]["code"] == "connection_locked"
                elif operation == "trim":
                    assert rpc("schemaTrim")
                elif operation == "rotate":
                    rpc("unlock", id=pid, password="changed")
                    rpc("unlock", id=pid, password="")
                elif operation == "rotate_timeout":
                    attempts = len(peer.default_database)
                    rpc("unlock", id=pid, password="replacement")
                    # 拒绝登录也计入尝试，不能只凭没有收到 KILL 判断旧凭据未被使用。
                    assert not peer.killed.wait(21)
                    assert len(peer.default_database) == attempts and not pending.done()
                elif operation == "revoke":
                    rpc("permission", id=pid, enabled=False)
                    rpc("permission", id=pid, enabled=True, accessRevision=2)
                    assert peer.killed.wait(3)
                else:
                    assert peer.killed.wait(28) and 19.8 <= time.monotonic() - start < 30
            finally:
                reads.resume.set()
            pending.result(timeout=4)
            if operation == "unrelated":
                call(client, saved, "list_tables")
                assert reads.streams[-1] is old
            else:
                released(old)
        call(client, saved, "list_tables")
        assert rpc("schemaTrim")
        released(reads.streams[-1])
        print("MCP in-flight: no waiting, trim, credential rotation, revoke/regrant, cancellation OK; timeout:", timeout)


def idle_expiry():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        rpc("permission", id=saved["id"], enabled=True)
        call(client, saved, "list_tables")
        start = time.monotonic()
        released(reads.streams[-1], 65)
        elapsed = time.monotonic() - start
        assert 59 <= elapsed < 65
        call(client, saved, "list_tables")
        assert peer.logins == 2
        print(f"MCP idle expiry: {elapsed:.2f}s; new login OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--legacy", action="store_true")
    parser.add_argument("--bench", action="store_true")
    parser.add_argument("--timeout", action="store_true")
    parser.add_argument("--idle", action="store_true")
    options = parser.parse_args()
    if options.bench or options.legacy:
        benchmark(options.legacy)
    if not options.legacy:
        write_transactions()
        connection_writes()
        query_hints()
        path_boundaries()
        isolation()
        failures()
        invalidate()
        rotate_during_login()
        in_flight(options.timeout)
        if options.idle:
            idle_expiry()
