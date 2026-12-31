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
from mcp_access import current_target, set_scope
from transport import Peer, result, send as packet
if TYPE_CHECKING:
    from .catalog import COL, EOF, fixture, released, rows
    from .cli import exit_terminal, terminal
    from .mcp_tools import bridge, operations
else:
    from catalog import COL, EOF, fixture, released, rows
    from cli import exit_terminal, terminal
    from mcp_tools import bridge, operations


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
        elif mode == "packet":
            try:
                result(stream, [b"x" * (13 << 20)])
            except (BrokenPipeError, ConnectionResetError):
                pass
        elif mode == "too_many":
            rows(stream, 2, [(b"orders", b"VIEW")] * 501)
        elif mode == "missing":
            rows(stream, len(values), [])
        else:
            status = {"transaction": 3, "readonly_tx": 0x2002, "manual": 0}.get(mode, 2)
            result(stream, values, status=status)
        return True


def call(send, saved, name, /, *, error=None, **args):
    request = frame("tools/call", name=name, arguments=dict(connection=saved["id"], **args))
    reply = send(request)["result"]
    data = reply["structuredContent"]
    assert reply["isError"] == bool(error) and data.get("code") == error, (name, data.get("code"))
    return data


class Writes:
    """只接受预处理协议中的写入，记录执行次数，不记录实际值。"""
    def __init__(self):
        self.mode = ""
        self.checks = self.prepares = self.writes = self.commits = self.rollbacks = 0
        self.started, self.resume = threading.Event(), threading.Event()
        self.update = "UPDATE orders o JOIN items i ON o.id=i.id SET o.name=? WHERE i.code=?"
        self.ddl = "ALTER TABLE orders ADD COLUMN note TEXT"

    def __call__(self, stream, sql, readonly):
        if sql == b"SELECT DATABASE(), @@SESSION.autocommit":
            self.checks += 1
            result(stream, [b"fixture" if self.mode == "wrong_db" else b"other_fixture", b"1"])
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
        assert not readonly
        packet(stream, 1, b"\0\0\0\x02\0\0\0")
        return True

    def prepared(self, stream, req, readonly):
        assert not readonly
        if req[0] == 0x19:
            return
        if req[0] == 0x16:
            self.prepares += 1
            assert req[1:] in (self.update.encode(), self.ddl.encode(), b"TRUNCATE TABLE orders")
            count = 2 if req[1:] == self.update.encode() else 0
            if self.mode == "preparing":
                self.started.set()
                assert self.resume.wait(5)
            packet(stream, 1, struct.pack("<BIHHBH", 0, 12 if count else 13, 0, count, 0, 0))
            if count:
                for i, data in enumerate([COL,COL,EOF], 2):
                    packet(stream, i, data)
            return
        sid, = struct.unpack("<I",req[1:5])
        if sid == 12:
            assert req[16:] == b"\x08a'\\?;--!\x0242"
        else:
            assert sid == 13
        self.writes += 1
        if self.mode == "hold":
            self.started.set()
            assert self.resume.wait(5)
        if self.mode == "disconnect":
            stream.shutdown(socket.SHUT_RDWR)
        elif self.mode == "denied":
            packet(stream, 1, b"\xff\x76\x04#42000Fixture denied")
        else:
            packet(stream, 1, b"\0\x0a\0\x03\0" + struct.pack("<H", int(self.mode == "warning")))


def write_transactions():
    with fixture(BIN) as (peer, rpc, original, env, restart), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        peer.metadata = driver = Writes()
        peer.prepared = driver.prepared
        saved = rpc("save", profile={**original, "readonly":False}, password="")
        pid = saved["id"]

        def execute(sql, **args):
            return call(client, saved, "execute_sql", sql=sql, database="other_fixture", **args)

        def update(**args):
            return execute(driver.update, params=["a'\\?;--!", "42"], **args)

        set_scope(rpc, pid, "read")
        update(error="write_denied")
        set_scope(rpc, pid, "write", confirmWrite=True)
        restart()
        assert current_target(rpc, pid)["expectedScope"] == "write"
        update(error="connection_locked")
        rpc("unlock", id=pid, password="")
        for sql in ["GRANT SELECT ON test.* TO x", "KILL QUERY 12", "CREATE USER x", "SET NAMES gbk",
                    "INSERT INTO t SELECT * FROM performance_schema.threads", "DROP DATABASE test",
                    "UPDATE mysql.user SET x=1", "INSERT INTO t SELECT LOAD_FILE(?)", "DELETE FROM t; DELETE FROM x",
                    "INSERT INTO t VALUES (`LoAd_FiLe` /* fixture */ (?))", 'INSERT INTO t SELECT "LOAD_FILE"(?)']:
            execute(sql, error="write_rejected")
        assert peer.logins == 0
        assert update() == dict(preview=False,database="other_fixture",affectedRows=10,warnings=0)
        assert driver.writes == driver.commits == peer.logins == len(peer.other_database) == 1
        driver.mode = "wrong_db"
        update(error="write_failed")
        assert driver.checks == 2 and driver.prepares == driver.writes == driver.commits == 1
        driver.mode = "warning"
        assert update()["warnings"] == 1 and driver.commits == 2
        driver.mode = "denied"
        update(error="write_failed")
        assert driver.rollbacks == 1 and driver.commits == 2
        driver.mode = "lost"
        update(error="write_outcome_unknown")
        assert driver.writes == 4 and driver.commits == 3
        driver.mode = ""
        assert not execute(driver.ddl)["preview"]
        before = peer.logins
        plan = execute("TRUNCATE TABLE orders")
        assert plan["preview"] and peer.logins == before
        driver.mode = "disconnect"
        execute("TRUNCATE TABLE orders", confirmation=plan["confirmation"], error="write_outcome_unknown")
        execute("TRUNCATE TABLE orders", confirmation=plan["confirmation"], error="confirmation_invalid")
        assert driver.writes == 6 and driver.commits == 3 and peer.logins == before + 1
        for stage,code in [("preparing","write_denied"), ("hold","write_outcome_unknown")]:
            driver.mode = stage
            driver.started.clear()
            driver.resume.clear()
            pending = pool.submit(update, error=code)
            try:
                assert driver.started.wait(4)
                set_scope(rpc, pid, "read")
                set_scope(rpc, pid, "write", confirmWrite=True)
            finally:
                driver.resume.set()
            pending.result(timeout=5)
            assert driver.writes == (6 if stage=="preparing" else 7) and driver.commits == 3
        assert not peer.resets
        print("MySQL：多行关联更新、绑定、DDL、警告、撤权、断连不重放通过")


def batch_transactions(timeout=False):
    with fixture(BIN) as (peer, rpc, original, env, _), bridge(BIN, env, 35) as client, ThreadPoolExecutor(1) as pool:
        saved = rpc("save", profile={**original, "readonly":False}, password="")
        pid = saved["id"]
        set_scope(rpc, pid, "write", confirmWrite=True)
        tx = b"\xfe\0\0\x03\0"
        calls = []
        mode = ""
        held, resume = threading.Event(), threading.Event()
        sql = "UPDATE orders SET name=? WHERE id=?"
        items = [dict(sql=sql, params=["a'\\?;--!", "42"], expectedAffectedRows=1),
                 dict(sql="DELETE FROM orders WHERE id=0", expectedAffectedRows=0)]

        def command(stream, query, readonly):
            assert not readonly
            if query == b"SELECT DATABASE(), @@SESSION.autocommit":
                db = b"fixture" if mode == "wrong_db" else b"other_fixture"
                status = {"manual_status": 0, "transaction": 3, "readonly_tx": 0x2002}.get(mode, 2)
                result(stream, [db, b"0" if mode == "manual" else b"1"], status=status)
            elif query == b"START TRANSACTION":
                calls.append("start")
                packet(stream, 1, b"\0\0\0\x03\0\0\0")
            elif query == b"SELECT 1 FROM `orders` LIMIT 0":
                calls.append("lock")
                for i, part in enumerate([b"\x01", COL, tx, tx], 1):
                    packet(stream, i, part)
            elif query == b"SHOW GRANTS":
                grants = [br"GRANT ALL PRIVILEGES ON `other\_fixture`.* TO 'fixture'@'%'"]
                if mode == "other_db":
                    grants = [b"GRANT ALL PRIVILEGES ON `otherXfixture`.* TO 'fixture'@'%'"]
                if mode == "no_trigger_grant":
                    grants = [b"GRANT SELECT, UPDATE ON *.* TO 'fixture'@'%'"]
                if mode == "partial":
                    grants.append(b"REVOKE TRIGGER ON `other_fixture`.* FROM 'fixture'@'%'")
                rows(stream, 1, [(g,) for g in grants])
            elif query in (b"COMMIT AND NO CHAIN NO RELEASE", b"ROLLBACK AND NO CHAIN NO RELEASE"):
                action = query.split()[0].decode().lower()
                calls.append(action)
                if mode == "lost_" + action:
                    stream.shutdown(socket.SHUT_RDWR)
                else:
                    packet(stream, 1, b"\0\0\0\x02\0\0\0")
            else:
                return False
            return True

        def prepared(stream, req, readonly):
            assert not readonly
            if req[0] == 0x19:
                return
            if req[0] == 0x16:
                if req[1:].startswith(b"SELECT TABLE_NAME FROM information_schema.TABLES"):
                    assert b"ENGINE='InnoDB'" in req and b"information_schema.TRIGGERS" in req
                    sid, fields, bindings = 1, 1, 1
                else:
                    sid = 2 if req[1:] == sql.encode() else 3
                    assert req[1:] == items[sid-2]["sql"].encode()
                    calls.append("prepare")
                    fields, bindings = 0, 2 if sid == 2 else 0
                    if sid == 3 and mode == "prepare_error":
                        packet(stream, 1, b"\xff\x28\x04#42000Fixture syntax error")
                        return
                packet(stream, 1, struct.pack("<BIHHBH", 0, sid, fields, bindings, 0, 0))
                parts = ([COL]*bindings + [tx] if bindings else []) + ([COL, tx] if fields else [])
                for i, part in enumerate(parts, 2):
                    packet(stream, i, part)
                return
            sid, = struct.unpack("<I", req[1:5])
            if sid == 1:
                assert req[14:] == b"\x06orders"
                parts = [b"\x01", COL, tx]
                if mode != "invalid_target":
                    parts.append(b"\x00\x00\x06orders")
                for i, part in enumerate([*parts,tx], 1):
                    packet(stream, i, part)
                return
            calls.append("execute")
            if sid == 2:
                assert req[16:] == b"\x08a'\\?;--!\x0242"
                if mode == "timeout":
                    if peer.identity_mode == "hidden":
                        # 让首条写入跨过 20 秒取消期限，再返回正常回执。
                        assert not peer.killed.wait(21)
                    else:
                        assert peer.killed.wait(28)
                elif mode == "hold":
                    held.set()
                    assert resume.wait(6)
                packet(stream, 1, b"\0\x01\0\x03\0\x01\0")
            elif mode in ("deadlock", "lock_wait"):
                packet(stream, 1, b"\xff" + struct.pack("<H", 1213 if mode == "deadlock" else 1205) + b"#40001Fixture")
            else:
                packet(stream, 1, b"\0\0\0\x03\0\0\0")

        peer.metadata, peer.prepared = command, prepared

        def batch(plan, **args):
            return call(client, saved, "execute_sql", statements=plan, database="other_fixture", **args)

        # 预检拒绝必须早于 START，已消费的令牌不能再次使用。
        invalid = [(identity, "") for identity in ("null", "null_port", "hidden_zero", "masked", "invalid_port", "denied")]
        invalid += [("hidden", mode) for mode in ("wrong_db", "manual_status", "transaction", "readonly_tx", "manual")]
        invalid.append(("normal", "manual"))
        for identity, mode in invalid:
            peer.identity_mode = identity
            before = peer.logins
            token = batch(items)["confirmation"]
            wrong_db = mode == "wrong_db"
            response = batch(items, confirmation=token, error="write_failed" if wrong_db else "transaction_unsupported")
            assert response["phase"] == ("validation" if wrong_db else "begin"), (identity, mode)
            assert response["transaction"] == "not_started" and response["executedStatements"] == 0
            batch(items, confirmation=token, error="confirmation_invalid")
            assert not calls and peer.logins == before + 1, (identity, mode)

        cases = [
            ("", None), ("no_trigger_grant", "transaction_unsupported"), ("partial", "transaction_unsupported"),
            ("other_db", "transaction_unsupported"), ("invalid_target", "transaction_unsupported"),
            ("prepare_error", "write_failed"), ("deadlock", "write_failed"), ("lock_wait", "write_failed"),
            ("mismatch", "affected_rows_mismatch"), ("lost_commit", "write_outcome_unknown"),
            ("lost_rollback", "write_outcome_unknown"), ("hold", "write_denied"),
        ]
        if timeout:
            cases.append(("timeout", "interrupted"))
        runs = [(identity, mode, error) for identity in ("normal", "hidden") for mode, error in cases]
        for identity, mode, error in runs:
            peer.identity_mode = identity
            peer.killed.clear()
            held.clear()
            resume.clear()
            calls.clear()
            plan = list(items)
            if mode in ("mismatch", "lost_rollback"):
                plan[0] = dict(plan[0], expectedAffectedRows=2)
            before = peer.logins
            token = batch(plan)["confirmation"]
            assert not calls and peer.logins == before
            future = pool.submit(batch, plan, confirmation=token, error=error)
            if mode == "hold":
                try:
                    assert held.wait(4)
                    set_scope(rpc, pid, "read")
                    set_scope(rpc, pid, "write", confirmWrite=True)
                finally:
                    resume.set()
            response = future.result(timeout=32 if mode == "timeout" else 8)
            if mode in ("hold", "timeout"):
                assert response["executedStatements"] == 1
            if mode == "timeout":
                assert "Allow writes" not in response["hint"]
            assert calls[:2] == ["start", "lock"] and calls.count("start") == 1
            assert response["executedStatements"] == calls.count("execute")
            if calls.count("execute"):
                assert calls[2:4] == ["prepare", "prepare"] and response["results"][0]["warnings"] == 1
            if mode.startswith("lost_"):
                assert response["transaction"] == "unknown" and "committedRows" not in response
                assert not response["retryable"] and response["phase"] == mode[5:]
            elif error:
                assert response["transaction"] == "rolled_back" and response["committedRows"] == 0
            else:
                assert response["transaction"] == "committed" and response["committedRows"] == 1
            assert calls[-1] == ("commit" if mode in ("", "lost_commit") else "rollback")
            assert calls.count("commit") + calls.count("rollback") == 1
            batch(plan, confirmation=token, error="confirmation_invalid")
            if identity == "hidden":
                assert not peer.killed.is_set() and peer.logins == before + 1
            elif mode not in ("hold", "timeout"):
                assert peer.logins == before + 1
        assert not peer.resets
        print("MySQL 事务：完整及隐藏地址、自动提交预检、权限可见性、撤权、死锁、提交与回滚失联不重发通过")


def environment_reads():
    identity = "SELECT @@hostname, @@port, DATABASE(), CURRENT_USER()"
    values = ["fixture-host", "3306", "fixture", "reader@fixture"]
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        sent = []

        def respond(stream, query, readonly):
            if query not in (identity.encode(), ("EXPLAIN " + identity).encode()):
                return False
            assert readonly
            sent.append(query)
            result(stream, [v.encode() for v in values])
            return True

        peer.metadata = respond
        pid = saved["id"]
        set_scope(rpc, pid, "read")
        for tool in ("run_query", "start_query"):
            rejected = call(client, saved, tool, error="read_rejected", statements=[
                dict(sql="SELECT @@innodb_page_size, @@collation_database"),
                dict(sql="/* 文 */ SELECT @@GLOBAL.secure_file_priv, ?", params=["not_for_output"]),
            ])
            assert rejected["failedAt"] == 2 and rejected["reason"] == "variable"
            assert rejected["position"] == len("/* 文 */ SELECT ") + 1
            assert "@@secure_file_priv" in rejected["message"] and "restricted" in rejected["hint"]
            assert "not_for_output" not in str(rejected) and "SELECT" not in str(rejected)
        unknown = call(client, saved, "run_query", sql="SELECT @@private_fixture", error="read_rejected")
        assert "private_fixture" not in str(unknown) and "unsupported" in unknown["hint"]
        for sql in ["SELECT @user", "SELECT @@global.secure_file_priv", "SELECT @@hostname, other()",
                    "SELECT @@port FOR UPDATE", "SELECT @@hostname; DELETE FROM orders"]:
            for tool in ("run_query", "start_query", "explain_query"):
                call(client, saved, tool, sql=sql, error="read_rejected")
            rpc("start", id=pid, session="denied", revision=0, confirmed=True, sql=sql, reject=True)
        assert peer.logins == 0 and not sent
        assert rpc("query", id=pid, revision=0, sql=identity)["rows"] == [values]
        scope = dict(id=pid, session="environment", revision=0)
        job = rpc("start", **scope, confirmed=False, sql=identity + ";")
        page = rpc("page", job=job["job"], observed=0, waitMs=1000)
        deadline = time.monotonic() + 5
        while not page["done"]:
            assert time.monotonic() < deadline
            page = rpc("page", job=job["job"], observed=page["total"], waitMs=1000)
        assert not page["error"] and page["rows"] == [values]
        assert rpc("close", id=pid, session=scope["session"], lease=job["lease"])
        assert call(client, saved, "run_query", sql=identity + ";")["rows"] == [values]
        task = call(client, saved, "start_query", sql=identity)["task"]
        for _ in range(100):
            page = call(client, saved, "get_query", task=task)
            if page["done"]:
                break
            time.sleep(.01)
        assert page["done"] and page["rows"] == [values]
        assert call(client, saved, "explain_query", sql=identity)["rows"] == [values]
        assert sent == [identity.encode()] * 4 + [("EXPLAIN " + identity).encode()]
        writable = rpc("save", profile=dict(saved, readonly=False), password="")
        set_scope(rpc, writable["id"], "write", confirmWrite=True)
        assert call(client, writable, "run_query", sql=identity)["rows"] == [values]
        call(client, writable, "run_query", sql="UPDATE orders SET id=1", error="read_rejected")
        assert len(sent) == 6
        print("Desktop and MCP: same identity query, read-only session, async, plan and pre-login rejection OK")


def query_hints():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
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
        aggregate = ("/*route=fixture*/ WITH p(uid,t) AS (SELECT uid,ts FROM orders FORCE INDEX (idx_ts)) "
                     "SELECT HOUR(FROM_UNIXTIME(t)) AS h, SUM(IF(ok=1,1,0)) AS grants "
                     "FROM p JOIN (SELECT 1 AS ok, 0 AS uid) s USING (uid) GROUP BY h ORDER BY h, grants DESC")
        assert call(client, saved, "run_query", sql=aggregate)["rows"] == [["42"]]
        assert reads.queries[-1] == aggregate.encode()
        # An editor marker never overrides the profile. Plans are reads on either profile.
        run = dict(confirmed=True, editorRun=True)
        read = dict(confirmed=False)
        cases = [(saved, dict(read, editorRun=True), sql), (editor, run, sql),
                 (saved, read, aggregate), (saved, run, aggregate), (editor, run, aggregate),
                 (editor, read, "EXPLAIN " + aggregate),
                 (editor, read, "EXPLAIN EXTENDED " + aggregate)]
        expected = [(statement.encode(), profile is saved or not flags["confirmed"])
                    for profile, flags, statement in cases]
        statements = []
        def editor_query(stream, query, readonly):
            if query == b"SHOW SESSION VARIABLES WHERE Variable_name IN ('transaction_read_only','tx_read_only')":
                result(stream, [b"tx_read_only", b"OFF"])
                return True
            if (query, readonly) not in expected:
                return False
            statements.append((query, readonly))
            result(stream, [b"42"])
            return True
        peer.metadata = editor_query
        for index, (profile, flags, statement) in enumerate(cases):
            scope = dict(id=profile["id"], session=f"editor-{index}")
            job = rpc("start", **scope, sql=statement, revision=0, **flags)
            deadline = time.monotonic() + 5
            page = rpc("page", job=job["job"], observed=0, waitMs=1000)
            while not page.get("done") and not page.get("error"):
                assert time.monotonic() < deadline
                page = rpc("page", job=job["job"], observed=page["total"], waitMs=1000)
            assert not page["error"] and page["rows"] == [["42"]]
            assert rpc("close", **scope, lease=job["lease"])
        assert statements == expected
        print("MCP and desktop: OceanBase hints, comments, aggregate reads, plans, literal search and dialect OK")


def path_boundaries():
    with (fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as first,
          bridge(BIN, env) as second, ThreadPoolExecutor(max_workers=1) as pool):
        peer.metadata = reads = Reads()
        pid = saved["id"]
        set_scope(rpc, pid, "read")
        args = dict(tables=["orders", "groups"], include_path=True)
        reads.key_mode = "hold"
        pending = pool.submit(call, first, saved, "get_table_context", error="not_shared", **args)
        try:
            assert reads.started.wait(4)
            set_scope(rpc, pid, "off")
            call(second, saved, "get_table_context", error="not_shared", **args)
            set_scope(rpc, pid, "read")
        finally:
            reads.resume.set()
        assert pending.result(timeout=5)["code"] == "not_shared" and reads.key_reads == 1
        reads.key_mode = "oversized"
        call(second, saved, "get_table_context", error="result_too_large", **args)
        reads.key_mode = ""
        assert len(call(first, saved, "get_table_context", **args)["path"]) == 2
        assert reads.key_reads == 3
        print("MCP join paths: in-flight revocation, regrant, key budget and independent clients OK")


def compare_reads(previous):
    """相同回环响应和计时器。比较两个本地 helper，不连接用户数据库。"""
    from contextlib import contextmanager
    from statistics import median

    cases = {
        "SELECT id FROM periods WHERE opened=1 ORDER BY id DESC LIMIT 1": [(b"10",)],
        "SELECT COUNT(*), COUNT(DISTINCT uid) FROM entries WHERE period=10": [(b"500", b"401")],
        "SELECT COUNT(*), COUNT(DISTINCT uid) FROM entries WHERE period=11": [(b"62", b"50")],
        "SELECT prize, COUNT(*) FROM winners WHERE period=10 GROUP BY prize": [(b"A", b"15"), (b"B", b"100")],
        "SELECT id,uid,prize FROM winners WHERE period=10 ORDER BY id": [
            (str(i).encode(), str(i * 11).encode(), b"A" if i <= 15 else b"B") for i in range(1, 116)],
    }

    @contextmanager
    def helper(binary, delay):
        with fixture(binary) as (peer, rpc, saved, env, _), bridge(binary, env) as send:
            peer.roundtrip = delay / 1000
            peer.identity_mode, peer.version = "hidden", b"5.6.16-log"
            received = []

            def handle(stream, sql, readonly):
                if sql.decode() not in cases:
                    return False
                assert readonly
                received.append(sql)
                first, *extra = cases[sql.decode()]
                result(stream, first, extra=extra)
                return True

            peer.metadata = handle
            set_scope(rpc, saved["id"], "read")

            def query(sql):
                start = time.perf_counter_ns()
                data = call(send, saved, "run_query", sql=sql)
                elapsed = (time.perf_counter_ns() - start) / 1e6
                assert not data["truncated"] and data["rows"] == [
                    [cell.decode() for cell in row] for row in cases[sql]]
                return elapsed, (data["columns"], data["rows"])

            query(next(iter(cases)))
            yield query, peer
            assert received == [next(iter(cases)).encode()] + [sql.encode() for sql in cases] * 20

    def report(samples):
        # 每组 10 轮，最近秩 p95 是最大值。只报告时间，不用墙钟阈值判定通过。
        return [(round(median(s), 2), round(max(s), 2)) for s in zip(*samples)]

    for delay in (0, 15):
        with helper(str(Path(previous).resolve(strict=True)), delay) as old, helper(BIN, delay) as new:
            sides = (old, new)
            measures = ([], [])
            for _ in range(10):
                current = ([], [])
                for sql in cases:
                    left, right = [query(sql) for query, _ in sides]
                    assert left[1] == right[1]
                    current[0].append(left[0])
                    current[1].append(right[0])
                for batch, readings in zip(measures, current):
                    batch.append([*readings, sum(readings)])
            for name, series, (query, peer) in zip(("before", "after"), measures, sides):
                print(delay, name, "alternating p50/p95 ms per query and sum", report(series))
                bursts = [[sum(query(sql)[0] for sql in cases)] for _ in range(10)]
                print(delay, name, "back-to-back p50/p95 ms per round", report(bursts), "logins", peer.logins)
            assert 1 <= new[1].logins <= 2
            print("50 matching pairs and 50 consecutive reads per helper, including 115 detail rows")


def benchmark(legacy):
    for delay in (0, 30, 100, 200):
        with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as send:
            peer.roundtrip = delay / 1000
            peer.metadata = reads = Reads()
            set_scope(rpc, saved["id"], "read")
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
        peer.version = b"5.5.5-10.11.6-MariaDB-private"
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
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
        # Every user statement consumes an exclusive slot. The next borrower
        # must see a reset and a verified read-only session on this same socket.
        for tool in ("run_query", "explain_query", "start_query"):
            clean = read()
            before = peer.logins
            resets = len(peer.resets)
            reply = call(a, saved, tool, sql="SELECT 1")
            if tool == "start_query":
                task = reply["task"]
                for _ in range(100):
                    reply = call(a, saved, "get_query", task=task)
                    if reply["done"]:
                        break
                    time.sleep(.01)
            assert reply["rows"] and peer.logins == before
            assert read() is clean and peer.logins == before
            assert len(peer.resets) == resets + 1 and peer.setups[-1] is clean
        clean = read()
        resets = len(peer.resets)
        batch = call(a, saved, "run_query", statements=[dict(sql="SELECT 42")]*3)
        assert [r["rows"] for r in batch["results"]] == [[["42"]]]*3 and reads.streams[-3:] == [clean]*3
        assert read() is clean and len(peer.resets) == resets + 1
        before = len(reads.streams)
        failed = call(a, saved, "run_query", statements=[dict(sql="SELECT 42"),dict(sql="SELECT JSON_STORAGE_FREE('{}')")],
                      error="read_rejected")
        assert failed["failedAt"] == 2 and len(reads.streams) == before
        assert failed["results"][0]["status"] == "not_executed"
        released(clean)
        reused = read()
        before = peer.logins
        call(a, saved, "run_query", sql="DELETE FROM orders", error="read_rejected")
        assert peer.logins == before
        request = frame("tools/call", name="list_tables", arguments=dict(connection=saved["id"]))
        for unknown in (None, "invalid", "00000000-0000-0000-0000-000000000000"):
            assert rpc("mcp", bridgeProtocol=2, bridge=unknown, request=request)["error"]["data"]["code"] == "bridge_incompatible"
            assert peer.logins == before
        assert read() is reused
        duplicate = rpc("save", profile=dict(saved, name="Second fixture"), password="")
        set_scope(rpc, duplicate["id"], "read")
        call(a, duplicate, "list_tables")
        distinct = reads.streams[-1]
        assert distinct is not reused and read() is reused
        restart()
        released(reused)
        released(distinct)
        call(a, saved, "list_tables", error="connection_locked")
        print("MCP isolation: clients, databases, profiles, fresh rows, LRU, samples, reset before reuse, exit OK")


def initial_database():
    """即使代理接受了选库登录，也必须在首条用户 SQL 前核对实际默认库。"""
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        probes = []
        reads = Reads()
        actual = b"fixture"
        mode = "normal"
        combined = b"SELECT DATABASE(), @@hostname, @@port, @@server_id"
        database_only = b"SELECT DATABASE()"
        denied = b"\xff" + struct.pack("<H", 1227) + b"#42000Variable unavailable"

        def respond(stream, sql, readonly):
            if sql == combined:
                probes.append(sql)
                if mode == "denied":
                    packet(stream, 1, denied)
                elif mode == "missing":
                    packet(stream, 1, b"\x00\x00\x00\x02\x00\x00\x00")
                else:
                    row = [actual, b"local", b"3306", b"masked" if mode == "masked" else b"1"]
                    result(stream, row, extra=[row] if mode == "ambiguous" else [], interrupt=mode == "late")
                    if mode == "late":
                        packet(stream, len(row) + 4, denied)
            elif sql == database_only:
                probes.append(sql)
                result(stream, [actual if mode == "denied" else b"fixture"])
            else:
                return reads(stream, sql, readonly)
            return True

        peer.metadata = respond
        set_scope(rpc, saved["id"], "read")
        single = dict(sql="SELECT 42")
        batch = dict(statements=[single, single])
        for args in (single, batch):
            call(client, saved, "run_query", database="other_fixture", error="database_unavailable", **args)
        actual = None
        call(client, saved, "list_tables", error="database_unavailable")
        assert not reads.streams and probes == [combined] * 3 and peer.logins == 3

        # 库名不符或结果不唯一时，不能用再次探测的结果覆盖第一次失败。
        for mode in ("masked", "missing", "ambiguous", "late"):
            probes.clear()
            actual = b"other_fixture" if mode == "masked" else b"fixture"
            error = "read_failed" if mode == "late" else "database_unavailable"
            call(client, saved, "run_query", error=error, **single)
            assert not reads.streams and probes == [combined]

        # 只有明确拒绝身份探测才单查库名。未核实身份的连接不复用。
        probes.clear()
        mode = "denied"
        actual = b"other_fixture"
        call(client, saved, "run_query", error="database_unavailable", **single)
        assert not reads.streams
        actual = b"fixture"
        for mode in ("denied", "masked"):
            assert call(client, saved, "run_query", **single)["rows"] == [["42"]]
            released(reads.streams[-1])
        assert probes == [combined, database_only] * 2 + [combined]

        probes.clear()
        mode = "normal"
        data = call(client, saved, "run_query", **batch)
        assert [entry["rows"] for entry in data["results"]] == [[["42"]]] * 2
        assert probes == [combined] and len(reads.streams) == 4
        print("MCP 首次选库：单查、批查、元数据错库拦截，可选身份受限及正常探测次数通过")


def cli_read(env, saved, action="query", *options, data="", error=False):
    if action == "query" and not options:
        options = ("--timing", "-e", "SELECT 42")
    reply = subprocess.run([BIN, action, "-c", saved["id"], *options], env=env,
                           input=data, text=True, capture_output=True, timeout=10)
    if error:
        assert reply.returncode == 1 and not reply.stdout
        return json.loads(reply.stderr)
    assert reply.returncode == 0 and not reply.stderr, reply.stderr[:200]
    return json.loads(reply.stdout)


def cli_reads():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as remote:
        peer.metadata = reads = Reads()
        pid = saved["id"]
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
        first = reads.streams[-1]
        batch = '{"statements":[{"sql":"SELECT 42"},{"sql":"SELECT 42"}]}'
        page = cli_read(env, saved, "query", "--timing", "--request", data=batch)
        assert page["timing"]["connection"] == "reset" and reads.streams == [first] * 3
        cli_read(env, saved, "tables")
        assert reads.streams[-1] is first and len(peer.resets) == 2
        assert cli_read(env, saved)["timing"]["connection"] == "reused"
        cli_read(env, saved, "explain", "-e", "SELECT 1")
        assert cli_read(env, saved)["timing"]["connection"] == "reset" and peer.logins == 1

        set_scope(rpc, pid, "read")
        call(remote, saved, "list_tables")
        other = reads.streams[-1]
        assert other is not first
        set_scope(rpc, pid, "off")
        released(other)
        cli_read(env, saved, "query", "-d", "other_fixture", "-e", "SELECT 42")
        other = reads.streams[-1]
        assert other in peer.other_database and other is not first
        assert cli_read(env, saved)["timing"]["connection"] == "reset"
        assert reads.streams[-1] is first and not peer.spares
        rpc("unlock", id=pid, password="replacement")
        released(first)
        released(other)
        rpc("unlock", id=pid, password="")
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
        rpc("schemaTrim")
        released(reads.streams[-1])

        for mode in ("disconnect", "reset_error", "database", "server", "transaction"):
            peer.reset_mode = mode
            before = len(reads.streams)
            assert cli_read(env, saved)["rows"] == [["42"]]
            released(reads.streams[-1])
            assert len(reads.streams) == before + 1
        peer.reset_mode = ""
        reads.mode = "disconnect"
        before = len(reads.streams)
        assert cli_read(env, saved, error=True)["code"] == "read_failed"
        assert len(reads.streams) == before + 1
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
    print("CLI private pool: batch, metadata, explain, MCP grants, database, credentials, trim and no replay OK")


def cli_lifetime():
    with fixture(BIN) as (peer, _, saved, env, _):
        peer.metadata = reads = Reads()
        pings = []
        def pong(stream):
            assert stream is first
            pings.append(time.monotonic() - start)
            packet(stream, 1, Peer.OK)

        peer.ping = pong
        start = time.monotonic()
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
        first = reads.streams[-1]
        released(first, 310)
        elapsed = time.monotonic() - start
        assert 299 <= elapsed < 310 and peer.logins == 1, (elapsed, pings)
        assert len(pings) == 4 and all(abs(t - i * 60) < 6 for i, t in enumerate(pings, 1)), pings
        assert cli_read(env, saved)["timing"]["connection"] == "fresh" and peer.logins == 2
        print(f"CLI idle pings at {[round(t, 2) for t in pings]} s, closed at {elapsed:.2f} s")


def cli_invalid_ping(ack):
    with fixture(BIN) as (peer, _, saved, env, _):
        peer.metadata = reads = Reads()
        pings = []

        def ping(stream):
            pings.append(stream)
            packet(stream, 1, ack)

        peer.ping = ping
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
        first = reads.streams[-1]
        released(first, 66)
        assert pings == [first] and peer.logins == 1 and reads.streams == [first]
        assert cli_read(env, saved)["timing"]["connection"] == "fresh"
        assert peer.logins == 2 and len(reads.streams) == 2


def cli_heartbeats():
    with fixture(BIN) as (peer, rpc, saved, env, _), ThreadPoolExecutor(1) as pool:
        reads = Reads()
        waiting, resume, shell_ping = threading.Event(), threading.Event(), threading.Event()

        def metadata(stream, sql, readonly):
            if sql == b"SELECT DATABASE(), @@SESSION.autocommit, CURRENT_USER()":
                result(stream, [b"fixture", b"1", peer.account])
                return True
            return reads(stream, sql, readonly)

        def ping(stream):
            if stream is other:
                stream.shutdown(socket.SHUT_RDWR)
                return
            if stream is shell:
                shell_ping.set()
            else:
                assert stream is first
                waiting.set()
                assert resume.wait(5)
            packet(stream, 1, Peer.OK)

        peer.metadata, peer.ping = metadata, ping
        with terminal("-c", saved["id"], env=env) as (master, child, prompt):
            prompt(marker=b"RO > ")
            prompt(b"SELECT 42;\n", marker=b"RO > ")
            shell = reads.streams[-1]
            cli_read(env, saved, "tables", "-d", "other_fixture")
            other = reads.streams[-1]
            cli_read(env, saved)
            first = reads.streams[-1]
            assert len({first, other, shell}) == 3 and peer.logins == 3
            assert waiting.wait(66)
            try:
                pending = pool.submit(cli_read, env, saved)
                wait_for_checkout(rpc)
            finally:
                resume.set()
            assert pending.result(timeout=5)["timing"]["connection"] == "reset"
            assert reads.streams[-1] is first and shell_ping.wait(2)
            released(other)
            prompt(b"SELECT 42;\n", marker=b"RO > ")
            assert reads.streams[-1] is shell and peer.logins == 3
            exit_terminal(master, child)
            released(shell)
            assert first.fileno() != -1
        print("CLI heartbeats: shell independent, checkout during ping, failed ping without login OK")


def standalone_reads():
    """只有 serve 和两条 stdio 桥。没有打开的编辑器、桌面进程或预置数据库连接。"""
    for version, command, identity in (
            (b"8.4.0", 0x1F, "normal"), (b"5.6.16-log", 0x11, "hidden"),
            (b"5.5.5-10.11.18-MariaDB", 0x1F, "normal")):
        with fixture(BIN) as (peer, rpc, saved, env, restart), bridge(BIN, env) as a, bridge(BIN, env) as b:
            peer.metadata = reads = Reads()
            peer.version, peer.identity_mode = version, identity
            pid = saved["id"]
            set_scope(rpc, pid, "read")
            assert not peer.logins

            def query(client, **args):
                data = call(client, saved, "run_query", sql="SELECT 42", timing=True, **args)
                assert data["rows"] == [["42"]]
                timing = data["timing"]
                assert 0 <= timing["firstRowUs"] <= timing["driverUs"]
                assert all(timing[k] >= 0 for k in ("setupUs", "dispatchUs", "pageUs"))
                return timing["connection"]

            assert query(a) == "fresh"
            first = reads.streams[-1]
            assert query(a, database="fixture") == "reset" and reads.streams[-1] is first
            assert peer.resets[0] == (first, command) and peer.logins == 1
            assert query(b) == "fresh" and reads.streams[-1] is not first
            assert query(a) == "reset" and reads.streams[-1] is first
            assert query(a, database="other_fixture") == "fresh"
            other = reads.streams[-1]
            assert other in peer.other_database and other is not first
            assert query(a, database="other_fixture") == "reset" and reads.streams[-1] is other
            call(a, saved, "list_tables")
            assert query(a) == "reused" and reads.streams[-1] is first
            assert len(reads.streams) == 8 and peer.logins == 3
            restart()
            released(first)
            released(other)
            call(a, saved, "run_query", sql="SELECT 42", error="connection_locked")
            assert peer.logins == 3
            rpc("unlock", id=pid, password="")
            assert query(a) == "fresh" and peer.logins == 4
    print("Standalone serve: no desktop tab, private stdio sessions, 5.6 proxy, 8.4, MariaDB, restart and unlock OK")


def reset_failures():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
        for mode in ("disconnect", "reset_error", "denied", "database", "server", "transaction"):
            peer.reset_mode = mode
            before = len(reads.streams)
            data = call(client, saved, "run_query", sql="SELECT 42")
            assert data["rows"] == [["42"]]
            old = reads.streams[-1]
            released(old)
            peer.reset_mode = ""
            logins = peer.logins
            call(client, saved, "list_tables")
            assert reads.streams[-1] is not old and peer.logins == logins + 1
            assert len(reads.streams) == before + 2, mode
        for mode in ("manual", "readonly_tx", "transaction", "denied", "disconnect"):
            reads.mode = mode
            before = len(reads.streams)
            error = "read_failed" if mode in ("denied", "disconnect") else None
            call(client, saved, "run_query", sql="SELECT 42", error=error)
            old = reads.streams[-1]
            released(old)
            assert len(reads.streams) == before + 1 and all(s is not old for s, _ in peer.resets)
    print("MySQL cleanup: no SQL replay on failed reset, session mismatch, manual commit or lost response")


def reset_boundaries():
    for operation in ("rotate", "revoke", "stop", "async_stop", "limit", "timeout"):
        with fixture(BIN) as (peer, rpc, saved, env, restart), bridge(BIN, env) as client:
            peer.metadata = reads = Reads()
            set_scope(rpc, saved["id"], "read")
            peer.reset_mode = "hold_error"
            try:
                if operation == "async_stop":
                    token = call(client, saved, "start_query", sql="SELECT 42")["task"]
                    assert peer.reset_waiting.wait(3)
                    assert call(client, saved, "get_query", task=token)["done"]
                else:
                    assert call(client, saved, "run_query", sql="SELECT 42")["rows"] == [["42"]]
                    assert peer.reset_waiting.wait(3)
                old = reads.streams[-1]
                start = time.monotonic()
                if operation in ("stop", "async_stop"):
                    restart()
                elif operation == "rotate":
                    rpc("unlock", id=saved["id"], password="temporary-new")
                elif operation == "revoke":
                    set_scope(rpc, saved["id"], "off")
                elif operation == "limit":
                    # With both cleanups blocked, other reads and settings must remain responsive.
                    peer.reset_waiting.clear()
                    call(client, saved, "run_query", sql="SELECT 42", database="other_fixture")
                    assert peer.reset_waiting.wait(2)
                    for i in range(3):
                        call(client, saved, "run_query", sql="SELECT 42", database=f"fixture_{i}")
                        released(reads.streams[-1])
                    assert len(peer.resets) == 2
                    rpc("schemaTrim")
                else:
                    rpc("ping")
                    peer.reset_mode = ""
                    call(client, saved, "list_tables")
                    assert reads.streams[-1] is not old and peer.logins == 2
                assert time.monotonic() - start < (5 if operation == "timeout" else 2)
            finally:
                peer.reset_resume.set()
            released(old)
            assert all(cmd == 0x1F for _,cmd in peer.resets), operation
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.version = b"unidentified-proxy"
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
        for _ in range(2):
            assert call(client, saved, "run_query", sql="SELECT 42")["rows"] == [["42"]]
            released(reads.streams[-1])
        assert not peer.resets and peer.logins == 2
    print("MCP cleanup: no authentication fallback, bounded cleanup, unrecognized version and exit OK")


def owner_exit_during_reset():
    reader, writer = socket.socketpair()
    with (reader, writer, fixture(BIN, owner=reader) as (peer, rpc, saved, env, _),
          bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool):
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
        peer.reset_mode = "hold_error"
        try:
            call(client, saved, "run_query", sql="SELECT 42")
            assert peer.reset_waiting.wait(3)
            pending = pool.submit(call, client, saved, "run_query", sql="SELECT 42", error="interrupted")
            wait_for_checkout(rpc)
            writer.close()
            pending.result(timeout=2)
        finally:
            peer.reset_resume.set()
        assert len(reads.streams) == peer.logins == 1
    print("Desktop owner EOF during reset: waiting read neither logged in again nor executed SQL")


def wait_for_checkout(rpc):
    deadline = time.monotonic() + 3
    while not any(not t["done"] for t in rpc("activity")):
        assert time.monotonic() < deadline
        time.sleep(.01)


def adaptive_reads(idle=False):
    """Force two real checkout waits, then control the spare login independently."""
    for operation in ("ready", "denied", "rotate", "revoke", "trim", "other", "closed",
                      "database", "transaction", "login"):
        with (fixture(BIN) as (peer, rpc, saved, env, _), socket.socket(socket.AF_UNIX) as opening,
              bridge(BIN, env) as b, ThreadPoolExecutor(1) as pool):
            pid = saved["id"]
            set_scope(rpc, pid, "read")
            peer.version, peer.identity_mode = b"5.6.16-log", "hidden"
            bridge_id = str(uuid4())
            reads = Reads()
            peer.spare_resume.clear()
            spare = peer.spares
            login = []
            authenticating = threading.Event()

            def hold_login(stream):
                login.append(stream)
                authenticating.set()
                assert peer.spare_resume.wait(5)

            def observe(stream, sql, readonly):
                if sql == b"SELECT 42" and peer.reset_mode == "hold":
                    peer.reset_waiting.clear()
                    peer.reset_resume.clear()
                return reads(stream, sql, readonly)

            def a(request):
                return rpc("mcp", bridgeProtocol=2, bridge=bridge_id, request=request)

            def triggering_read(request):
                # The one-shot worker writes the reply before preparation and closes
                # this socket only after publishing or discarding the spare.
                opening.settimeout(4)
                opening.connect(str(Path(env["SQLPIER_HOME"], "pier.sock")))
                opening.sendall(json.dumps(dict(op="mcp", bridgeProtocol=2, bridge=bridge_id, request=request)).encode() + b"\n")
                with opening.makefile("rb") as stream:
                    reply = json.loads(stream.readline())
                assert reply["ok"], reply.get("error")
                return reply["data"]

            def query(via=a):
                data = call(via, saved, "run_query", sql="SELECT 42", timing=True)
                assert data["rows"] == [["42"]]
                t = data["timing"]
                assert t["poolWaitUs"] + t["connectUs"] <= t["setupUs"]
                return t

            peer.metadata = observe
            peer.reset_mode = "hold"
            try:
                cold = query()
                assert cold["connectionState"] == "fresh" and cold["connectUs"] > 0
                assert cold["poolWaitUs"] == cold["resetUs"] == cold["restoreUs"] == 0
                primary = reads.streams[0]
                for via in (a, triggering_read):
                    assert peer.reset_waiting.wait(3) and peer.logins == 1
                    pending = pool.submit(query, via)
                    wait_for_checkout(rpc)
                    time.sleep(.01)  # Deliberately hold restoration beyond the scheduler noise floor.
                    peer.reset_resume.set()
                    waited = pending.result(timeout=3)
                    assert waited["connectionState"] == "resetWait" and waited["connection"] == "reset"
                    assert waited["poolWaitUs"] > 0 and waited["connectUs"] == 0
                    assert waited["resetUs"] > 0 and waited["restoreUs"] > 0
                assert peer.reset_waiting.wait(3) and reads.streams == [primary] * 3
                peer.deny = operation == "denied"
                if operation == "login":
                    peer.login_hook = hold_login
                peer.reset_mode = ""
                peer.reset_resume.set()
                if operation == "login":
                    assert authenticating.wait(3)
                    set_scope(rpc, pid, "off")
                    peer.spare_resume.set()
                    released(login[0])
                    assert not spare and len(reads.streams) == 3
                    continue
                if operation == "denied":
                    deadline = time.monotonic() + 3
                    while len(peer.default_database) < 2:
                        assert time.monotonic() < deadline
                        time.sleep(.01)
                    assert query()["connectionState"] == "resetReady"
                    assert reads.streams == [primary] * 4 and peer.logins == 1
                    continue
                assert peer.spare_waiting.wait(3) and peer.logins == 2
                if operation in ("database", "transaction"):
                    peer.spare_mode = operation
                    peer.spare_resume.set()
                    released(spare[0])
                    assert query()["connectionState"] == "resetReady" and reads.streams == [primary] * 4
                    continue
                if operation in ("ready", "closed"):
                    # The original socket is already clean while the new login is blocked.
                    peer.reset_mode = "hold"
                    ready = query()
                    assert ready["connectionState"] == "resetReady" and ready["poolWaitUs"] == 0
                    assert ready["resetUs"] > 0 and ready["restoreUs"] > 0
                    assert peer.reset_waiting.wait(3) and reads.streams[-1] is primary
                    peer.spare_resume.set()
                    assert opening.recv(1) == b""
                    # Keep the primary blocked. Only the independent, clean spare may run this read.
                    peer.reset_mode = ""
                    if operation == "closed":
                        call(a, saved, "list_tables")
                        assert reads.streams[-1] is spare[0]
                        spare[0].shutdown(socket.SHUT_RDWR)
                        released(spare[0])
                        peer.deny = True
                        peer.reset_resume.set()
                        assert query()["connection"] == "reset" and reads.streams[-1] is primary
                        assert len(peer.default_database) == 2
                        continue
                    warm = pool.submit(query).result(timeout=2)
                    assert warm["connectionState"] == "ready" and warm["connection"] == "reused"
                    assert warm["poolWaitUs"] == warm["connectUs"] == warm["resetUs"] == 0
                    assert reads.streams == [primary] * 4 + spare and peer.logins == 2
                    if idle:
                        peer.reset_resume.set()
                        for _ in range(3):
                            time.sleep(16)
                            call(a, saved, "list_tables")
                            assert reads.streams[-1] is spare[0] and primary.fileno() != -1
                        released(primary, 17)
                        call(a, saved, "list_tables")
                        assert reads.streams[-1] is spare[0] and peer.logins == 2
                        print("MCP cooling: one of two sockets expired, the other stayed ready")
                    set_scope(rpc, pid, "off")
                elif operation == "other":
                    call(b, saved, "list_tables")
                    assert reads.streams[-1] not in [primary, *spare]
                    call(a, saved, "list_tables")
                    assert reads.streams[-1] is primary and peer.logins == 3
                elif operation == "rotate":
                    rpc("unlock", id=pid, password="temporary-replacement")
                    rpc("unlock", id=pid, password="")
                elif operation == "revoke":
                    set_scope(rpc, pid, "off")
                    set_scope(rpc, pid, "read")
                else:
                    rpc("schemaTrim")
            finally:
                peer.spare_resume.set()
                peer.reset_resume.set()
            released(spare[0])
            if operation != "other":
                released(primary)
            if operation in ("revoke", "rotate", "trim"):
                assert query()["connectionState"] == "fresh" and peer.logins == 3
                assert len(reads.streams) == 4 and reads.streams[-1] not in [primary, *spare]
    print("Adaptive MCP: clean-first, no user SQL on standby, denied login, eviction, rotation, revoke and trim OK")


def reset_in_flight():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        pid = saved["id"]
        set_scope(rpc, pid, "read")
        peer.metadata = reads = Reads()
        for operation in ("rotate", "revoke"):
            peer.reset_mode = "hold"
            peer.reset_waiting.clear()
            peer.reset_resume.clear()
            before = len(reads.streams)
            try:
                assert call(client, saved, "run_query", sql="SELECT 42")["rows"] == [["42"]]
                assert peer.reset_waiting.wait(3)
                logins = peer.logins
                pending = pool.submit(call, client, saved, "run_query", sql="SELECT 42",
                                      error="connection_locked" if operation == "rotate" else "not_shared")
                wait_for_checkout(rpc)
                if operation == "rotate":
                    rpc("unlock", id=pid, password="fixture-replacement")
                else:
                    set_scope(rpc, pid, "off")
                    set_scope(rpc, pid, "read")
            finally:
                peer.reset_resume.set()
            pending.result(timeout=5)
            released(reads.streams[-1])
            assert len(reads.streams) == before + 1 and peer.logins == logins
        print("MCP reset: response before cleanup, credential rotation and revoke/regrant during checkout OK")


def failures():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        set_scope(rpc, saved["id"], "read")
        for mode, error in [("disconnect", "read_failed"), ("denied", "read_failed"),
                            ("transaction", None), ("readonly_tx", None), ("manual", None),
                            ("large", "result_too_large"), ("packet", "result_too_large"),
                            ("too_many", "result_too_large")]:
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


def process_read_boundaries():
    """进程授权只开放固定报表，不能通过自定义查询、采样或导出读取原始进程行。"""
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        pid = saved["id"]
        set_scope(rpc, pid, "read")
        sent = []

        def handle(stream, sql, readonly):
            if sql.startswith((b"SELECT `ID` FROM `PROCESSLIST`", b"SELECT `ID` FROM `threads`")):
                assert readonly
                sent.append(sql)
                result(stream, [b"1"])
                return True
            return False

        peer.metadata = handle
        raw = "SELECT `ID` FROM `InFoRmAtIoN_ScHeMa` /* source */ . `ProcessList`"
        for enabled in (False, True):
            rpc("mcpOperations", **operations(pid, via=rpc, processList=enabled, exportResults=True))
            before = peer.logins
            for tool in ("run_query", "start_query", "explain_query", "export_results"):
                denied = call(client, saved, tool, sql=raw, error="operation_denied")
                assert "process_list" in denied["hint"] and raw not in str(denied)
                for source in ("`threads`", ".`threads`", "user_variables_by_thread"):
                    call(client, saved, tool, sql="SELECT * FROM " + source, database="performance_schema",
                         error="operation_denied")
            for schema, table in [("information_schema", "PROCESSLIST"), ("performance_schema", "threads"),
                                  ("sys", "session"), ("sys", "x$processlist"), ("information_schema", "innodb_trx"),
                                  ("performance_schema", "events_statements_current")]:
                call(client, saved, "sample_table", database=schema, table=table, columns=["ID"],
                     error="operation_denied")
                call(client, saved, "count_rows", database=schema, table=table, error="operation_denied")
            assert peer.logins == before and not (Path(env["SQLPIER_HOME"]) / "Exports").exists()
        for table in ("PROCESSLIST", "threads"):
            assert call(client, saved, "sample_table", table=table, columns=["ID"])["rows"] == [["1"]]
        assert len(sent) == 2
        set_scope(rpc, pid, "sample")
        call(client, saved, "sample_table", database="information_schema", table="PROCESSLIST",
             columns=["ID"], error="operation_denied")
        assert len(sent) == 2
        print("MCP 进程数据：直接读取在建连前拒绝，同名业务表可采样")


def export_in_flight():
    """目录和授权都可能在读取期间改变。无论失败在哪一步，都不能发布或重放。"""
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client, ThreadPoolExecutor(1) as pool:
        pid = saved["id"]
        set_scope(rpc, pid, "read")
        rpc("mcpOperations", **operations(pid, via=rpc, exportResults=True))
        peer.metadata = reads = Reads()
        root = Path(env["SQLPIER_HOME"]) / "Exports"
        moved = root.with_name("previous")
        sql = "/*route=fixture*/ SELECT 42"
        for change in ("rename", "mode", "revoke"):
            args = dict(sql=sql, path="result.json")
            plan = call(client, saved, "export_results", **args)
            args["confirmation"] = plan["confirmation"]
            reads.hold()
            error = "not_shared" if change == "revoke" else "operation_failed"
            pending = pool.submit(call, client, saved, "export_results", error=error, **args)
            try:
                assert reads.started.wait(4)
                if change == "rename":
                    root.rename(moved)
                    root.mkdir(mode=0o700)
                elif change == "mode":
                    root.chmod(0o755)
                else:
                    rpc("mcpOperations", **operations(pid, via=rpc, exportResults=False))
            finally:
                reads.resume.set()
            pending.result(timeout=6)
            assert not any(root.iterdir()) and not any(moved.iterdir())
            root.chmod(0o700)
            if change != "revoke":
                call(client, saved, "export_results", error="confirmation_invalid", **args)
        assert reads.queries == [sql.encode()] * 3
        print("MCP export: directory changes and revocation stop publication without replay")


def admin_and_objects(idle=False):
    """仅连接回环模拟器。比对实际命令，不操作本机或远程数据库。"""
    with fixture(BIN) as (peer, rpc, original, env, restart), bridge(BIN, env) as a, bridge(BIN, env) as b:
        saved = rpc("save", profile={**original, "readonly": False, "databases": ["fixture", "other_fixture"]},
                    password="")
        pid = saved["id"]
        mode = ""
        markers: dict[socket.socket, bytes] = {}
        checks = []
        stops = []
        entered, resume = threading.Event(), threading.Event()

        def handle(stream, sql, readonly):
            if sql.startswith(b"SELECT VERSION(), @@version_comment"):
                assert readonly
                result(stream, [b"8.4", b"fixture", b"utf8mb4", b"fixture_ci", b"151", b"0"])
            elif sql.startswith(b"SELECT ID, USER, DB, COMMAND, TIME, STATE"):
                assert readonly and b"INFO," not in sql and b"HOST" not in sql
                assert sql.endswith(b"ORDER BY ID LIMIT 2 OFFSET 0")
                rows(stream, 6, [(b"52", b"viewer", b"test", b"Query", b"2", b"running"),
                                 (b"53", b"reader", b"test", b"Sleep", b"1", b"idle")])
            elif sql.startswith(b"SET @sqlpier_mcp_control="):
                assert readonly and stream not in markers
                value = sql.partition(b"=")[2]
                assert len(value) == 34 and value[:1] == value[-1:] == b"'"
                assert all(c in b"0123456789abcdef" for c in value[1:-1])
                assert value[1:-1] not in markers.values()
                markers[stream] = value[1:-1]
                packet(stream, 1, b"\0\0\0\x02\0\0\0")
            elif sql.startswith(b"SELECT t.THREAD_ID,s.EVENT_ID"):
                assert readonly and b"s.END_EVENT_ID IS NULL" in sql and b"SQL_TEXT" not in sql
                assert b"@sqlpier_mcp_control,@@hostname,@@port,@@server_id" in sql
                assert stream in markers and b"p.ID=52" in sql
                assert b"FROM information_schema.PROCESSLIST p" in sql and b"t.PROCESSLIST_ID=p.ID" in sql
                checks.append(stream)
                if mode == "waiting":
                    entered.set()
                    assert resume.wait(5)
                if mode == "invisible":
                    rows(stream, 8, [])
                else:
                    marker = {"missing": None, "switched": b"0" * 32}.get(mode, markers[stream])
                    result(stream, [b"224", b"189" if mode == "changed" else b"188", b"viewer", b"test",
                                    marker, peer.host, str(peer.server_address[1]).encode(), b"1"])
            elif sql.startswith(b"KILL"):
                assert sql == b"KILL QUERY 52" and readonly
                assert checks[-2:] == [stream, stream] and checks.count(stream) == 2
                stops.append(sql)
                if mode == "lost":
                    stream.shutdown(socket.SHUT_RDWR)
                else:
                    packet(stream, 1, b"\0\0\0\x02\0\0\0")
            elif sql.startswith(b"SHOW CREATE "):
                assert readonly and sql.endswith(b"`fixture`.`item``name`")
                kind = sql.split()[2]
                column = {b"VIEW": 1, b"TRIGGER": 2, b"FUNCTION": 2, b"PROCEDURE": 2, b"EVENT": 3}[kind]
                result(stream, [b"fixture"] * column + [None if mode == "hidden" else b"CREATE " + kind])
            elif sql.startswith(b"SELECT COUNT(*) AS row_count"):
                assert readonly and sql.endswith(b"FROM `item``name`")
                result(stream, [b"34"])
            elif sql.startswith((b"SELECT TABLE_NAME FROM information_schema.VIEWS", b"SELECT TRIGGER_NAME,",
                                 b"SELECT ROUTINE_NAME,", b"SELECT TABLE_NAME,TABLE_ROWS")):
                assert readonly and b"=DATABASE()" in sql and sql.endswith(b"LIMIT 101 OFFSET 0")
                if b"ROUTINES" in sql:
                    assert b"ROUTINE_TYPE='PROCEDURE'" in sql or b"ROUTINE_TYPE='FUNCTION'" in sql
                result(stream, [b"item"])
            else:
                return False
            return True

        peer.metadata = handle
        set_scope(rpc, original["id"], "read")
        rpc("mcpOperations", reject=True, **operations(original["id"], via=rpc, processList=True, killQuery=True))
        set_scope(rpc, pid, "write", confirmWrite=True)
        call(a, saved, "process_list", error="operation_denied")
        call(a, saved, "kill_query", process_id=52, error="operation_denied")
        call(a, saved, "export_results", sql="SELECT 1", error="operation_denied")
        assert peer.logins == 0
        assert call(a, saved, "server_info")["rows"][0][0] == "8.4"
        assert call(a, saved, "get_query_history")["queries"][0]["count"] == 1
        assert peer.default_database == [False]
        current = next(p for p in rpc("list") if p["id"] == pid)
        assert current["databases"] == ["fixture", "other_fixture"]
        for tool in ("list_views", "list_procedures", "list_functions", "list_triggers", "table_sizes"):
            assert call(a, saved, tool)["rows"] == [["item"]]
        obj = "item`name"
        assert call(a, saved, "count_rows", table=obj)["rows"] == [["34"]]
        for kind in ("procedure", "function", "trigger", "view", "event"):
            data = call(a, saved, "get_routine_definition", name=obj, type=kind)
            assert data["rows"][0][-1] == "CREATE " + kind.upper()
        mode = "hidden"
        call(a, saved, "get_routine_definition", name=obj, type="procedure", error="definition_unavailable")
        failed = call(a, saved, "get_query_history")["queries"][0]
        assert failed["action"] == "get_routine_definition" and failed["done"] and failed["error"]
        assert failed["count"] == 0
        mode = ""
        rpc("mcpOperations", reject=True, **operations(pid, via=rpc, killQuery=True))
        rpc("mcpOperations", **operations(pid, via=rpc, processList=True))
        page = call(a, saved, "process_list", limit=1)
        assert page["columns"] == ["ID", "USER", "DB", "COMMAND", "TIME", "STATE"]
        assert page["count"] == page["nextOffset"] == 1 and page["hasMore"] and page["rows"][0][0] == "52"
        shown = call(a, saved, "get_query_history")["queries"][0]
        assert shown["action"] == "process_list" and shown["count"] == 1 and not shown["error"]
        call(a, saved, "kill_query", process_id=52, error="operation_denied")
        rpc("mcpOperations", **operations(pid, via=rpc, killQuery=True))
        restart()
        call(a, saved, "kill_query", process_id=52, error="connection_locked")
        rpc("unlock", id=pid, password="")
        for bad in (0, -1, True, 2**32, "52; KILL 1"):
            call(a, saved, "kill_query", process_id=bad, error="invalid_arguments")
        call(a, saved, "kill_query", process_id=99, error="operation_failed")

        def preview() -> dict:
            info = call(a, saved, "kill_query", process_id=52)
            assert info["preview"] and info["user"] == "viewer" and info["expiresIn"] == 60
            assert info["database"] == "test" and info["process_id"] == 52
            assert markers[checks[-1]].decode() not in str(info)
            return dict(process_id=52, confirmation=info["confirmation"])

        # 模拟服务端重启：新连接仍会返回完全相同的主机、线程、用户、库和事件编号。
        pending = preview()
        control = checks[-1]
        control.shutdown(socket.SHUT_RDWR)
        released(control)
        before = peer.logins
        call(a, saved, "kill_query", **pending, error="confirmation_invalid")
        assert peer.logins == before and not stops
        for failure in ("changed", "missing", "switched", "invisible"):
            pending = preview()
            control = checks[-1]
            before = peer.logins
            call(b, saved, "kill_query", **pending, error="confirmation_invalid")
            mode = failure
            call(a, saved, "kill_query", **pending, error="confirmation_invalid")
            mode = ""
            call(a, saved, "kill_query", **pending, error="confirmation_invalid")
            assert checks[-2:] == [control, control] and peer.logins == before and not stops
            released(control)
        mode = "invisible"
        call(a, saved, "kill_query", process_id=52, error="operation_failed")
        mode = ""
        pending = preview()
        peer.host = b"replacement"
        call(a, saved, "kill_query", **pending, error="confirmation_invalid")
        peer.identity_mode = "null"
        call(a, saved, "kill_query", process_id=52, error="operation_failed")
        peer.identity_mode = "normal"
        assert not stops
        for failure in ("", "lost"):
            pending = preview()
            control = checks[-1]
            before = peer.logins
            mode = failure
            if failure:
                call(a, saved, "kill_query", **pending, error="operation_outcome_unknown")
            else:
                assert call(a, saved, "kill_query", **pending)["stopRequested"]
            call(a, saved, "kill_query", **pending, error="confirmation_invalid")
            assert peer.logins == before
            released(control)
            mode = ""

        pending = preview()
        control = checks[-1]
        rpc("unlock", id=pid, password="fixture-only")
        released(control)
        rpc("unlock", id=pid, password="")
        call(a, saved, "kill_query", **pending, error="confirmation_invalid")
        pending = preview()
        control = checks[-1]
        for _ in range(31):
            preview()
        assert control.fileno() != -1
        preview()
        released(control)
        call(a, saved, "kill_query", **pending, error="confirmation_invalid")
        assert rpc("schemaTrim")
        for stream in checks[-32:]:
            released(stream)
        if idle:
            pending = preview()
            start = time.monotonic()
            released(checks[-1], 65)
            elapsed = time.monotonic() - start
            assert 59 <= elapsed < 65
            call(a, saved, "kill_query", **pending, error="confirmation_invalid")
            print(f"MCP 终止预览：空闲 {elapsed:.2f}s 释放控制连接")

        abandoned = preview()
        unused = checks[-1]
        pending = preview()
        before = peer.logins
        mode = "waiting"
        with ThreadPoolExecutor(1) as pool:
            future = pool.submit(call, a, saved, "kill_query", **pending, error="not_shared")
            try:
                assert entered.wait(4)
                rpc("mcpOperations", **operations(pid, via=rpc, killQuery=False))
            finally:
                resume.set()
            future.result(timeout=6)
        released(unused)
        released(checks[-1])
        assert peer.logins == before and not peer.killed.is_set()
        assert stops == [b"KILL QUERY 52"] * 2
        mode = ""
        rpc("mcpOperations", **operations(pid, via=rpc, killQuery=True))
        call(a, saved, "kill_query", **abandoned, error="confirmation_invalid")
        history = rpc("audit")
        assert any(entry["action"] == "preview_kill_query" and entry["ok"] for entry in history)
        assert sum(entry["action"] == "kill_query" and entry["ok"] for entry in history) == 1
        audit = str(history)
        assert pending["confirmation"] not in audit and "viewer" not in audit and "KILL QUERY" not in audit
        assert all(value.decode() not in audit for value in markers.values())
        pending = preview()
        control = checks[-1]
        restart()
        released(control)
        rpc("unlock", id=pid, password="")
        call(a, saved, "kill_query", **pending, error="confirmation_invalid")
        assert stops == [b"KILL QUERY 52"] * 2
        print("MCP 回环验证：多库收藏、独立授权、原会话复核、预览回收、撤权与断连不重放通过")


def prepared_analytics():
    """Exercise the real binary protocol, including midnight and fractional precision."""
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        value = "probe'\\?;--!"
        sql = "SELECT FROM_UNIXTIME(0), CAST('2001-02-03' AS DATE), ? /* ? */"
        fields = [COL[:-6] + bytes((kind, 0, 0, digits, 0, 0)) for kind, digits in [(12, 3), (10, 0)]] + [COL]
        requests = []

        def prepare(stream, req, readonly):
            assert readonly
            if req[0] == 0x19:
                return
            requests.append(req[0])
            if req[0] == 0x16:
                assert req[1:] == sql.encode()
                packet(stream, 1, struct.pack("<BIHHBH", 0, 7, len(fields), 1, 0, 0))
                for i, field in enumerate([COL, EOF, *fields, EOF], 2):
                    packet(stream, i, field)
                return
            assert req[0] == 0x17 and req[14:] == bytes([len(value)]) + value.encode()
            midnight = struct.pack("<BHBB", 4, 2001, 2, 3)
            row = b"\0\0" + midnight * 2 + b"\x02ok"
            for i, part in enumerate([b"\x03", *fields, EOF, row, EOF], 1):
                packet(stream, i, part)

        peer.metadata = Reads()
        peer.prepared = prepare
        set_scope(rpc, saved["id"], "read")
        data = call(client, saved, "run_query", sql=sql, params=[value])
        assert data["rows"] == [["2001-02-03 00:00:00.000", "2001-02-03", "ok"]], data
        assert call(client, saved, "run_query", sql=sql, params=[value])["rows"] == data["rows"]
        call(client, saved, "list_tables")
        assert peer.logins == 1 and len(peer.resets) == 2
        assert requests == [0x16, 0x17] * 2 and value not in str(rpc("audit"))
        print("MCP MySQL: bound value sent separately, dates and fractional midnight preserved")


def hidden_address():
    """A private authenticated socket can stay warm, a second session cannot infer its peer."""
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as a, bridge(BIN, env) as b:
        reads = Reads()
        peer.identity_mode = "hidden"
        setup = []

        def handle(stream, sql, readonly):
            if sql in (b"SELECT @@max_allowed_packet", b"SET SESSION TRANSACTION READ ONLY"):
                setup.append(sql)
            return reads(stream, sql, readonly)

        peer.metadata = handle
        set_scope(rpc, saved["id"], "read")
        call(a, saved, "list_tables")
        initial = reads.streams[-1]
        reads.table = b"changed"
        assert call(a, saved, "list_tables")["rows"][0][0] == "changed"
        call(a, saved, "describe_table", table="orders")
        assert reads.streams == [initial] * 3 and peer.logins == 1
        assert setup == [b"SET SESSION TRANSACTION READ ONLY"]
        call(b, saved, "list_tables")
        second = reads.streams[-1]
        assert second is not initial
        call(a, saved, "list_tables")
        assert reads.streams[-1] is initial
        reads.hold()
        token = call(a, saved, "start_query", sql="SELECT 42")["task"]
        try:
            assert reads.started.wait(3)
            active = reads.streams[-1]
            assert active is initial and active is not second
            before = peer.logins
            call(b, saved, "cancel_query", task=token, error="unknown_task")
            call(a, saved, "cancel_query", task=token, error="read_failed")
            call(a, saved, "get_query", task=token, error="interrupted")
            assert peer.logins == before and not peer.killed.is_set()
        finally:
            reads.resume.set()
        released(active)
        set_scope(rpc, saved["id"], "off")
        released(initial)
        released(second)
        call(a, saved, "list_tables", error="not_shared")
        print("MCP proxy: private sockets, no cached rows, no remote kill, revoked sessions closed")


def invalidate():
    with fixture(BIN) as (peer, rpc, saved, env, _), bridge(BIN, env) as client:
        peer.metadata = reads = Reads()
        pid = saved["id"]

        def read():
            call(client, saved, "list_tables")
            return reads.streams[-1]

        set_scope(rpc, pid, "read")
        first = read()
        rpc("presentation", id=pid, name="Renamed", mode="Manual", revision=0, viewRevision=0)
        rpc("unlock", id=pid, viewRevision=1, password="")
        assert read() is first
        rpc("unlock", id=pid, viewRevision=1, password="fixture-only")
        released(first)
        second = read()
        set_scope(rpc, pid, "schema")
        released(second)
        set_scope(rpc, pid, "read")
        current = read()
        target = dict(id=pid, revision=0, viewRevision=1, accessRevision=3, expectedScope="read")
        rpc("permissions", reject=True, targets=[dict(target, accessRevision=1)], scope="off")
        assert read() is current
        rpc("permissions", targets=[target], scope="off")
        released(current)
        call(client, saved, "list_tables", error="not_shared")
        set_scope(rpc, pid, "read")
        current = read()
        rpc("update", id=pid, revision=0, viewRevision=1, expectedMCP=True,
            profile=dict(database="other_fixture"), password="")
        released(current)
        call(client, saved, "list_tables", error="not_shared")
        set_scope(rpc, pid, "read")
        current = read()
        assert current in peer.other_database
        path = Path(env["SQLPIER_HOME"], "connections.json")
        document = json.loads(path.read_text())
        document["connections"][0]["database"] = "fixture"
        path.write_text(json.dumps(document))
        assert not rpc("reloadConnections")["profiles"][1]["mcp"]
        released(current)
        set_scope(rpc, pid, "read")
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
        set_scope(rpc, saved["id"], "read")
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
        set_scope(rpc, pid, "read")
        request = frame("tools/call", name="list_tables", arguments=dict(connection=pid))
        bridge_id = str(uuid4())

        def concurrent():
            assert not rpc("mcp", bridgeProtocol=2, bridge=bridge_id, request=request)["result"]["isError"]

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
        previous = len(reads.streams)
        task = call(client, saved, "start_query", statements=[dict(sql="SELECT 42")]*2)["task"]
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

        assert len(reads.streams) == previous + 1
        # 独立客户端在途的固定读取同样受换密影响。
        reads.hold()
        pending = pool.submit(rpc, "mcp", bridgeProtocol=2, bridge=str(uuid4()), request=request)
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
                    set_scope(rpc, locked["id"], "read")
                    other = frame("tools/call", name="list_tables", arguments=dict(connection=locked["id"]))
                    reply = rpc("mcp", bridgeProtocol=2, bridge=bridge_id, request=other)["result"]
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
                    set_scope(rpc, pid, "off")
                    set_scope(rpc, pid, "read")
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
        set_scope(rpc, saved["id"], "read")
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
    parser.add_argument("--compare-reads", metavar="PREVIOUS_SQLPIER",
                        help="compare a trusted previous local helper with SQLPIER_BIN using isolated fixtures")
    parser.add_argument("--legacy", action="store_true")
    parser.add_argument("--bench", action="store_true")
    parser.add_argument("--timeout", action="store_true")
    parser.add_argument("--idle", action="store_true")
    parser.add_argument("--cli-lifetime", action="store_true", help="check the five-minute CLI connection lifetime")
    options = parser.parse_args()
    if options.cli_lifetime:
        cli_lifetime()
        raise SystemExit(0)
    if options.compare_reads:
        compare_reads(options.compare_reads)
        raise SystemExit(0)
    if options.bench or options.legacy:
        benchmark(options.legacy)
    if not options.legacy:
        write_transactions()
        batch_transactions(options.timeout)
        environment_reads()
        query_hints()
        path_boundaries()
        isolation()
        initial_database()
        cli_reads()
        standalone_reads()
        reset_failures()
        reset_boundaries()
        owner_exit_during_reset()
        adaptive_reads(options.idle)
        reset_in_flight()
        failures()
        prepared_analytics()
        process_read_boundaries()
        export_in_flight()
        admin_and_objects(options.idle)
        hidden_address()
        invalidate()
        rotate_during_login()
        in_flight(options.timeout)
        if options.idle:
            idle_expiry()
            # Autocommit off, active transaction and a malformed non-OK packet.
            with ThreadPoolExecutor(3) as pool:
                failures = [pool.submit(cli_invalid_ping, ack) for ack in
                            (b"\0\0\0\0\0\0\0", b"\0\0\0\x03\0\0\0", b"\x01")]
                cli_heartbeats()
                for job in failures:
                    job.result()
