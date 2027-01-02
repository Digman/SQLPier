"""默认只测只读协议回环。显式 --engines 时用临时 MySQL 和 MariaDB 实测桌面保存。"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
import subprocess
import threading
import time
from typing import Any, TYPE_CHECKING

from desktop_channel import channel
from transport import result, send
if TYPE_CHECKING:
    from .catalog import fixture, released
    from .workspace_connections import bind
    from .quick_connections import quick
else:
    from catalog import fixture, released
    from workspace_connections import bind
    from quick_connections import quick


SQL = {"fields": "SHOW FULL COLUMNS FROM ", "ddl": "SHOW CREATE TABLE ",
       "indexes": "SHOW INDEX FROM ", "columns": "SHOW COLUMNS FROM "}
TARGET = "`fixture`.`orders`"


class Statements:
    def __init__(self, definitions=()):
        self.definitions = iter(definitions)
        self.calls = []
        self.fail = ""
        self.started, self.resume = threading.Event(), threading.Event()

    def __call__(self, stream, sql, readonly):
        name = next((k for k, prefix in SQL.items() if sql == (prefix + TARGET).encode()), None)
        if name is None:
            kinds = {b"SELECT TABLE_COMMENT ": 1, b"SELECT CONSTRAINT_NAME,": 4,
                     b"SELECT k.CONSTRAINT_NAME,": 8, b"SELECT TRIGGER_NAME,": 4,
                     b"SELECT t.ENGINE,": 7, b"SELECT 'encoding',": 4}
            for prefix, width in kinds.items():
                if sql.startswith(prefix):
                    assert readonly and b"'fixture'" in sql
                    assert prefix == b"SELECT 'encoding'," or b"'orders'" in sql
                    result(stream, [b"v"] * width)
                    return True
            if sql == b"SHOW CREATE VIEW `fixture`.`o``r'ders`":
                assert readonly
                result(stream, [b"o`r'ders", b"CREATE VIEW v AS SELECT 1"])
                return True
            return False
        assert readonly
        self.calls.append((name, stream))
        if self.fail == "hold":
            self.started.set()
            assert self.resume.wait(6)
        if self.fail == "disconnect":
            stream.shutdown(socket.SHUT_RDWR)
        elif self.fail == "denied":
            send(stream, 1, b"\xff\x76\x04#42000Fixture access denied")
        else:
            values = {"fields": [b"id", b"int", None, b"NO", b"PRI", None, b"", b"select", b""],
                      "columns": [b"id", b"int", b"NO", b"PRI", None, b""],
                      "indexes": [b"orders", b"0", b"PRIMARY", b"1", b"id"],
                      "ddl": [b"orders", b"CREATE TABLE `orders` (`id` int PRIMARY KEY)"]}
            if name == "ddl":
                values[name][1] = next(self.definitions, values[name][1])
            result(stream, values[name], status=1 if self.fail == "transaction" else 2)
        return True


def request(handle, kind) -> dict[str, Any]:
    return dict(id=handle, revision=0, database="fixture", table="orders", view=False, kind=kind)


def benchmark(binary, legacy):
    for delay in (0, 30, 100, 200):
        with fixture(binary) as (peer, rpc, saved, env, _):
            home = Path(env["SQLPIER_HOME"])
            peer.roundtrip = delay / 1000
            peer.metadata = trace = Statements()
            pid = rpc("ping")["pid"]

            def rss():
                return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], timeout=2))

            start_rss = rss()
            with bind(home, saved) as handle, channel(home / "pier.sock") as (call, *_), \
                    channel(home / "pier.sock") as (other, *_), ThreadPoolExecutor(1) as pool:
                def read(sender, kind):
                    if legacy:
                        data = sender("query", id=handle, revision=0, sql=SQL[kind]+TARGET)
                    else:
                        data = sender("schemaRead", **request(handle, kind))
                    assert data["rows"] and not data.get("truncated")
                    return time.monotonic()

                start = time.monotonic()
                # 旧结构页并发请求，新路径按字段优先串行；两种模式都实际读取四次。
                pending = pool.submit(read, other, "ddl") if legacy else None
                first = read(call, "fields")
                ready = max(first, pending.result() if pending else read(call, "ddl"))
                index = read(call, "indexes")
                repeat = read(call, "fields")
                assert len(trace.calls) == 4 and peer.logins == (4 if legacy else 1)
                samples = [round(1000*t, 2) for t in (first-start, ready-start, index-ready, repeat-index)]
                warm_rss = rss()
            print("legacy" if legacy else "reuse", delay, "ms, first/ready/index/repeat", samples,
                  "logins", peer.logins, "reads", len(trace.calls), "RSS KiB before/warm/closed",
                  start_rss, warm_rss, rss(), flush=True)


def verify(binary, idle):
    with fixture(binary) as (peer, rpc, saved, env, _):
        home = Path(env["SQLPIER_HOME"])
        peer.metadata = trace = Statements()
        with bind(home, saved) as handle, channel(home / "pier.sock") as (call, *_):
            args = request(handle, "fields")
            for invalid in [dict(id=saved["id"]), dict(revision=1), dict(database="other"),
                            dict(sql="SELECT 1"), dict(kind="query"), dict(table="x\0y"), dict(table="a"*65)]:
                call("schemaRead", reject=True, **dict(args, **invalid))
            assert peer.logins == 0
            for kind in SQL:
                call("schemaRead", **request(handle, kind))
            assert peer.logins == 1 and len(trace.calls) == 4
            assert peer.default_database == [False]  # 跨库结构请求不能依赖默认库仍然有权限
            for kind in ("keys", "references", "options", "encodings", "comment", "triggers"):
                assert call("schemaRead", **request(handle, kind))["rows"]
            view = dict(request(handle, "ddl"), table="o`r'ders", view=True)
            assert call("schemaRead", **view)["rows"][0][0] == view["table"]
            assert peer.logins == 1
            first = trace.calls[-1][1]
            # 任意 SQL 以及另一工作区都不能借到这条连接。
            call("query", id=handle, revision=0, sql="SELECT 1")
            with bind(home, saved) as b, bind(home, saved) as c:
                call("schemaRead", **request(b, "fields"))
                call("schemaRead", **request(c, "fields"))
                assert peer.logins == 4
                released(first)
                call("schemaRead", **request(b, "ddl"))
                assert peer.logins == 4
                last = trace.calls[-1][1]
            released(last)
            for error in ("denied", "disconnect", "transaction"):
                trace.fail = error
                before = len(trace.calls)
                call("schemaRead", reject=error != "transaction", **args)
                assert len(trace.calls) == before + 1
                released(trace.calls[-1][1])
                trace.fail = ""
                call("schemaRead", **args)
            call("schemaTrim")
            released(trace.calls[-1][1])
            with ThreadPoolExecutor(1) as pool:
                trace.fail = "hold"
                pending = pool.submit(rpc, "schemaRead", **args)
                assert trace.started.wait(3)
                call("schemaRead", reject=True, **args)
                trace.resume.set()
                assert pending.result()["rows"]
                trace.fail = ""
            last = trace.calls[-1][1]
            if idle:
                # 数据库连接寿命独立于 45 秒的本地通道，不复用已经超时的 socket。
                released(last, 65)
                rpc("schemaRead", **args)
                last = trace.calls[-1][1]
        released(last)
        rpc("schemaRead", **args, reject=True)
        with ThreadPoolExecutor(1) as pool:
            # 持有者在读库期间消失：停止原连接，晚到的结果不可重新入池。
            trace.started.clear()
            trace.resume.clear()
            trace.fail = "hold"
            with bind(home, saved) as busy:
                pending = pool.submit(rpc, "schemaRead", reject=True, **request(busy, "fields"))
                assert trace.started.wait(3)
            assert peer.killed.wait(3)
            trace.resume.set()
            assert pending.result() is None
            released(trace.calls[-1][1])
            trace.fail = ""
        profile = dict(name="Quick", user="fixture", host="127.0.0.1", port=peer.server_address[1],
                       database="fixture", readonly=True, environment="Local")
        with quick(home, profile=profile, password="") as opened:
            assert opened["schemaRead"] == 1
            args = request(opened["profile"]["id"], "ddl")
            rpc("schemaRead", **args)
            last = trace.calls[-1][1]
            rpc("schemaRead", **args)
            assert trace.calls[-1][1] is last
        released(last)
        print("schema safety: scope, read-only, EOF, trim, transaction, disconnect, concurrency, quick OK")


def ui_contents(app):
    import plistlib
    contents = app.resolve() / "Contents"
    if plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleIdentifier"] != "app.sqlpier.desktop.uitests":
        raise ValueError("A private SQLPier UI test bundle is required")
    return contents


def desktop(app):
    contents = ui_contents(app)
    for delay in (0, 30, 100, 200):
        with fixture(contents / "Helpers/sqlpier") as (peer, rpc, profile, env, _):
            # Only the metadata response changes. This peer accepts no writes.
            original = b"CREATE TABLE `orders` (`id` int PRIMARY KEY)"
            peer.metadata = trace = Statements((original, original, original.replace(b" int ", b" bigint ")))
            peer.roundtrip = delay / 1000
            env.update(SQLPIER_RENDER=env["SQLPIER_HOME"], SQLPIER_WINDOW_FIXTURE="schema",
                       SQLPIER_PREVIEW_BACKGROUND="1", SQLPIER_LANGUAGE="zh-Hans", SQLPIER_SCHEMA_FIXTURE=profile["id"])
            helper = rpc("ping")["pid"]
            peak = [0, 0]
            with subprocess.Popen([contents / "MacOS/SQLPier"], env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, text=True) as child:
                try:
                    deadline = time.monotonic()+25
                    while child.poll() is None:
                        assert time.monotonic() < deadline
                        stats = subprocess.check_output(["ps", "-p", f"{child.pid},{helper}", "-o", "pid=,rss="], text=True)
                        for pair in stats.splitlines():
                            pid, rss = map(int, pair.split())
                            i = 1 if pid == helper else 0
                            peak[i] = max(peak[i], rss)
                        time.sleep(.04)
                    output = child.communicate(timeout=2)[0]
                    assert child.returncode == 0, (child.returncode, [kind for kind, _ in trace.calls])
                finally:
                    if child.poll() is None:
                        child.terminate()
                        child.wait(timeout=4)
            calls = [kind for kind, _ in trace.calls]
            assert peer.logins == 1 and calls == ["fields", "ddl", "indexes", "ddl", "ddl"], (peer.logins, calls)
            released(trace.calls[-1][1])
            assert not any(row.get("action") in ("query", "confirmed_sql") for row in rpc("audit"))
            timing = next(x for x in output.splitlines() if x.startswith("Schema loopback"))
            print(delay, timing, "logins", peer.logins, "reads", calls, "peak KiB UI/helper", peak, flush=True)


def engine_save(app, image):
    import json
    import secrets
    import tempfile
    import integration as lab
    from engine_tools import private_rpc
    from transport import stop_fixture

    contents = ui_contents(app)
    lab.BIN = str(contents / "Helpers/sqlpier")
    create = """CREATE TABLE pier_field_save (
  id INT NOT NULL PRIMARY KEY,
  remark VARCHAR(64) DEFAULT NULL COMMENT 'remark',
  marker INT DEFAULT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;"""
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-save-") as home:
        lab.ENV["SQLPIER_HOME"] = home
        child = subprocess.Popen([lab.BIN, "serve"], env=lab.ENV, stdin=subprocess.DEVNULL)
        try:
            with private_rpc(child, home):
                for engine in ([image] if image else ["mysql:8.4", "mariadb:10.11"]):
                    name = "sqlpier-save-" + secrets.token_hex(6)
                    with lab.isolated_server(name, engine) as pid:
                        lab.execute(pid, create, confirmed=True)
                        lab.rpc("close", id=pid, session="main", lease=lab.LEASES.pop((pid, "main")))

                        def confirmations():
                            return sum(r["connection"] == pid and r["action"] == "confirmed_sql" for r in lab.rpc("audit"))

                        before = confirmations()
                        language = "en" if engine.startswith("mariadb:") else "zh-Hans"
                        env = dict(lab.ENV, SQLPIER_RENDER=home, SQLPIER_WINDOW_FIXTURE="schema-save",
                                   SQLPIER_PREVIEW_BACKGROUND="1", SQLPIER_LANGUAGE=language, SQLPIER_SCHEMA_IMAGE=engine,
                                   SQLPIER_SCHEMA_FIXTURE=pid, SQLPIER_SCHEMA_NAME=name, SQLPIER_SCHEMA_PID=str(child.pid))
                        assert lab.rpc("ping")["pid"] == child.pid
                        try:
                            run = subprocess.run([contents / "MacOS/SQLPier"], env=env, text=True, timeout=40,
                                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
                        finally:
                            # Even a failed UI assertion may follow a successful ALTER. Read once, never retry it.
                            assert lab.rpc("ping")["pid"] == child.pid
                            columns = lab.rpc("query", id=pid, sql="SHOW FULL COLUMNS FROM `sqlpier_ci`.`pier_field_save`")["rows"]
                            writes = confirmations() - before
                            print(engine, language, "confirmed submissions", writes, "readback",
                                  [(r[0], r[1]) for r in columns], flush=True)
                        run.check_returncode()
                        assert writes == 1 and [r[0] for r in columns] == ["id", "remark", "marker"]
                        assert columns[1][1:4] == ["varchar(128)", "utf8mb4_unicode_ci", "YES"]
                        assert columns[1][5] in (None, "NULL") and columns[1][8] == "remark"
                        print(next(x for x in run.stdout.splitlines() if x.startswith("Schema save grid/tree")), flush=True)
                    print(engine, "disposable container removed", flush=True)
                assert lab.rpc("ping")["pid"] == child.pid
                stop = json.loads(lab.run(lab.BIN, "desktop-rpc", data='{"op":"stop"}'))
                assert stop.get("ok") and stop.get("data") and child.wait(timeout=8) == 0
        finally:
            stop_fixture(child)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", type=Path)
    parser.add_argument("--legacy", action="store_true")
    parser.add_argument("--bench", action="store_true")
    parser.add_argument("--idle", action="store_true")
    parser.add_argument("--engines", action="store_true", help="Save one column change on disposable engines only")
    parser.add_argument("--image", choices=["mysql:8.4", "mariadb:10.11"])
    options = parser.parse_args()
    if options.engines:
        if not __debug__ or not options.app or options.legacy or options.idle or options.bench:
            parser.error("--engines requires assertions and --app, without loopback options")
        engine_save(options.app, options.image)
        raise SystemExit(0)
    if options.image:
        parser.error("--image requires --engines")
    helper = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    if options.app:
        desktop(options.app)
    if options.bench:
        benchmark(helper, options.legacy)
    if not options.legacy:
        verify(helper, options.idle)
