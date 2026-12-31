"""Exercise desktop catalog RPC against a private, fixed-response MySQL peer.

No database, stored credentials or user profiles. The peer accepts an empty
fixture login on loopback and deliberately withholds the first metadata row.
"""
import base64
import contextlib
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
import uuid
from typing import Any, Callable, Optional

from transport import Peer, receive, result, send, stop_fixture


NAMES = b"SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()"
TYPES = NAMES.replace(b"TABLE_NAME ", b"TABLE_NAME, TABLE_TYPE ")
EXACT = TYPES + b" AND TABLE_NAME = ?"
EOF = b"\xfe\0\0\x02\0"
COL = b"\x03def\0\0\0\x01n\0\x0c\x2d\0\xff\0\0\0\xfd\0\0\0\0\0"
NEEDLE = "order'_%?特殊".encode()


def released(stream, timeout=2):
    deadline = time.monotonic() + timeout
    while stream.fileno() != -1 and time.monotonic() < deadline:
        time.sleep(.02)
    assert stream.fileno() == -1


def rows(stream, size, batch, binary=False, delays=None):
    send(stream, 1, bytes([size]))
    for i in range(size):
        send(stream, 2 + i, COL)
    send(stream, 2 + size, EOF)
    seq = size + 3
    buf = bytearray()
    for index, record in enumerate(batch):
        if delays and index in delays:
            stream.sendall(buf)
            buf.clear()
            time.sleep(delays[index])
        payload = (b"\0\0" if binary else b"") + b"".join(bytes([len(v)]) + v for v in record)
        buf.extend(len(payload).to_bytes(3, "little") + bytes([seq]) + payload)
        seq = (seq + 1) % 256
        if len(buf) >= 65536 or seq in (11, 254):
            stream.sendall(buf)
            buf.clear()
    stream.sendall(buf)
    send(stream, seq, EOF)


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        server = self.server
        assert isinstance(server, CatalogPeer)
        try:
            self.exchange(server)
        except (EOFError, ConnectionError):
            return
        except Exception as error:
            server.failures.append(repr(error))

    def exchange(self, server: "CatalogPeer"):
        stream = self.request
        assert self.client_address[0] == "127.0.0.1"
        stream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        stream.settimeout(75 if server.metadata else 10)
        flags = 0xB820D
        handshake = b"\x0a" + server.version + b"\0" + struct.pack("<I", 99) + b"12345678\0"
        handshake += struct.pack("<HBHHB", flags & 0xffff, 45, 2, flags >> 16, 21)
        send(stream, 0, handshake + bytes(10) + b"abcdefgh1234\0mysql_native_password\0")
        sequence, packet = receive(stream)
        assert sequence == 1
        has_database = bool(int.from_bytes(packet[:4], "little") & 8)
        db = None
        if server.metadata:
            server.default_database.append(has_database)
            # 固定握手使用一字节认证长度。只取其后的库名，用户名也可能叫 fixture。
            if has_database:
                auth = packet.index(b"\0", 32) + 1
                db = packet[auth + 1 + packet[auth]:].partition(b"\0")[0]
            if db == b"other_fixture":
                server.other_database.add(stream)
        if server.deny:
            send(stream, 2, b"\xff\x15\x04#28000Fixture login denied")
            return
        server.logins += 1
        if server.login_hook:
            server.login_hook(stream)
        if server.roundtrip:
            time.sleep(server.roundtrip)
        send(stream, 2, Peer.OK)
        readonly = prepared = False
        initial = True
        while True:
            seq, request = receive(stream, limit=server.packet_limit)
            first, initial = initial, False
            if request == b"\x01":
                return
            assert seq == 0
            if request == b"\x0e":
                assert server.ping and readonly
                server.ping(stream)
                continue
            if request[0] in (0x1F, 0x11):
                assert server.metadata and readonly
                # COM_CHANGE_USER carries authentication data. Record only its command byte.
                server.resets.append((stream, request[0]))
                if server.roundtrip:
                    time.sleep(server.roundtrip)
                mode = server.reset_mode
                if mode == "disconnect":
                    return
                if mode in ("reset_error", "hold_error"):
                    if mode == "hold_error":
                        server.reset_waiting.set()
                        assert server.reset_resume.wait(7)
                    send(stream, 1, b"\xff\x17\x04#HY000Reset unavailable")
                    continue
                readonly = prepared = False
                send(stream, 1, Peer.OK)
                continue
            if server.prepared and request[0] in (0x16, 0x17, 0x18, 0x19):
                server.prepared(stream, request, readonly)
                continue
            if request[0] == 0x16:
                assert readonly and request[1:] == EXACT
                prepared = True
                send(stream, 1, struct.pack("<BIHHBH", 0, 7, 2, 1, 0, 0))
                for i, payload in enumerate((COL, EOF, COL, COL, EOF), 2):
                    send(stream, i, payload)
            elif request[0] == 0x17:
                assert prepared and struct.unpack("<I", request[1:5])[0] == 7
                assert request[14] == len(request) - 15
                name = request[15:]
                server.lookups.append(name)
                found = server.lookup(name)
                if not server.probe.is_set():
                    server.probing.set()
                    assert server.probe.wait(10)
                rows(stream, 2, [(name, found)] if found else [], binary=True)
            elif request[0] == 0x19:
                prepared = False
            else:
                assert request[0] == 3
                sql = request[1:].strip().rstrip(b";")
                if server.roundtrip:
                    time.sleep(server.roundtrip)
                if sql == (b"SET NAMES utf8mb4; SET SESSION TRANSACTION READ ONLY; "
                           b"SELECT DATABASE(), @@hostname, @@port, @@server_id"):
                    assert not readonly
                    if first:
                        server.spares.append(stream)
                        server.spare_waiting.set()
                        assert server.spare_resume.wait(5)
                        mode = server.spare_mode
                    else:
                        assert any(conn is stream for conn, _ in server.resets)
                        server.setups.append(stream)
                        mode = server.reset_mode
                        if mode == "hold":
                            server.reset_waiting.set()
                            assert server.reset_resume.wait(5)
                    more = b"\0\0\0\x0a\0\0\0"
                    send(stream, 1, more)
                    if mode == "denied":
                        send(stream, 2, b"\xff\x76\x04#42000Fixture read-only mode denied")
                        continue
                    readonly = True
                    send(stream, 2, more)
                    host, port = server.host, str(server.server_address[1]).encode()
                    if server.identity_mode == "hidden":
                        host = port = None
                    result(stream, [b"wrong" if mode == "database" else db,
                                    host, port, b"2" if mode == "server" else b"1"],
                           seq=3, status=3 if mode == "transaction" else 2)
                    continue
                if server.metadata and server.metadata(stream, sql, readonly):
                    continue
                if sql == b"SELECT @@max_allowed_packet":
                    result(stream, [b"16777216"])
                elif sql in (b"SELECT @@hostname, @@port, @@server_id",
                             b"SELECT DATABASE(), @@hostname, @@port, @@server_id"):
                    server.identity_reads += 1
                    if server.identity_mode == "wait-null":
                        # A second connection would see a valid identity before the main scan.
                        server.identity_mode = "normal"
                        server.identity_waiting.set()
                        assert server.identity_resume.wait(5)
                        result(stream, [None, str(server.server_address[1]).encode(), b"1"])
                        continue
                    if server.identity_mode == "closed":
                        return
                    if server.identity_mode == "denied":
                        send(stream, 1, b"\xff" + struct.pack("<H", 1227) + b"#42000Variable unavailable")
                    else:
                        port = str(server.server_address[1]).encode()
                        fields: list[Optional[bytes]] = [server.host, port, b"1"]
                        if server.identity_mode == "null":
                            fields[0] = None
                        elif server.identity_mode == "null_port":
                            fields[1] = None
                        elif server.identity_mode == "hidden":
                            fields[:2] = [None, None]
                        elif server.identity_mode == "hidden_zero":
                            fields = [None, None, b"0"]
                        elif server.identity_mode == "masked":
                            fields[2] = b"unavailable"
                        elif server.identity_mode == "invalid_port":
                            fields[1] = b"65536"
                        if sql.startswith(b"SELECT DATABASE()"):
                            fields.insert(0, db)
                        result(stream, fields)
                elif sql == b"SELECT DATABASE()":
                    result(stream, [db])
                elif sql == b"SELECT DATABASE(), @@SESSION.autocommit":
                    result(stream, [b"fixture", b"1"])
                elif sql == b"SET NAMES utf8mb4":
                    send(stream, 1, Peer.OK)
                elif sql == b"SET SESSION TRANSACTION READ ONLY":
                    readonly = True
                    send(stream, 1, Peer.OK)
                elif sql == b"SET SESSION TRANSACTION READ WRITE" and server.packet_limit > 8192:
                    assert readonly
                    readonly = False
                    send(stream, 1, Peer.OK)
                elif sql == b"KILL QUERY 99":
                    server.killed.set()
                    if server.probe.is_set():
                        server.resume()
                    else:
                        server.probe.set()
                    send(stream, 1, Peer.OK)
                else:
                    assert readonly, sql[:90]
                    if sql == b"SELECT 1":
                        result(stream, [b"1"])
                    elif sql == b"SELECT DATABASE(), CURRENT_USER()":
                        result(stream, [b"fixture", server.account])
                    elif sql == b"SHOW GRANTS":
                        rows(stream, 1, [(g,) for g in server.grants])
                    elif sql.startswith(b"SHOW COLUMNS FROM \x60fixture\x60.\x60orders_shard_"):
                        server.columns += 1
                        result(stream, [f"id_{server.columns}".encode(), b"int", b"NO", b"PRI", None, b""])
                    elif sql.startswith(b"SELECT COUNT(*) FROM \x60fixture\x60.\x60orders_shard_"):
                        result(stream, [b"872"])
                    elif sql.startswith(b"SELECT DISTINCT INDEX_NAME FROM information_schema.STATISTICS "):
                        server.indexes += 1
                        result(stream, [f"index_{server.indexes}".encode()])
                    elif sql.startswith(b"SELECT TRIGGER_NAME FROM information_schema.TRIGGERS "):
                        server.triggers += 1
                        result(stream, [f"trigger_{server.triggers}".encode()])
                    elif sql in (NAMES, TYPES):
                        server.scans.append(sql)
                        if sql == NAMES:
                            server.entered.set()
                            assert server.first.wait(15)
                        elif server.fail_types:
                            send(stream, 1, b"\xff\x76\x04#42000Fixture types unavailable")
                            continue
                        rows(stream, 1 if sql == NAMES else 2, server.records(sql == TYPES),
                             delays=server.delays if sql == NAMES else None)
                    else:
                        raise AssertionError(f"Unexpected fixture statement {sql[:90]!r}")


class CatalogPeer(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, count):
        super().__init__(("127.0.0.1", 0), Handler)
        self.count = count
        self.delays: dict[int, float] = {}
        self.host = b"local"
        self.logins = 0
        self.login_hook: Optional[Callable] = None
        self.ping: Optional[Callable] = None
        self.metadata: Optional[Callable] = None
        self.prepared: Optional[Callable] = None
        self.packet_limit = 8192
        self.default_database: list[bool] = []
        self.other_database: set[socket.socket] = set()
        self.roundtrip = 0.0
        self.version = b"8.4.0-catalog"
        self.resets, self.setups = [], []
        self.spares: list[socket.socket] = []
        self.spare_mode = ""
        self.spare_waiting, self.spare_resume = threading.Event(), threading.Event()
        self.spare_resume.set()
        self.reset_mode = ""
        self.reset_waiting, self.reset_resume = threading.Event(), threading.Event()
        self.identity_reads = 0
        self.identity_waiting, self.identity_resume = threading.Event(), threading.Event()
        self.identity_mode = "normal"
        self.account = b"fixture@localhost"
        self.grants = [b"GRANT SELECT ON \x60fixture\x60.* TO 'fixture'@'localhost'"]
        self.deny = self.fail_types = False
        self.last = NEEDLE
        self.last_kind = b"VIEW"
        self.reclassified = -1
        self.columns = self.indexes = self.triggers = 0
        self.scans, self.lookups, self.failures = [], [], []
        self.entered, self.killed = threading.Event(), threading.Event()
        self.first, self.tail = threading.Event(), threading.Event()
        self.small, self.probe, self.probing = threading.Event(), threading.Event(), threading.Event()
        self.small.set()
        self.probe.set()

    def records(self, typed):
        for i in range(self.count - 1):
            if i == 7 and not typed:
                assert self.small.wait(15)
            if i == 250 and not typed:
                assert self.tail.wait(15)
            name = f"orders_shard_{i:06}".encode()
            kind = b"VIEW" if i == self.reclassified else b"BASE TABLE"
            yield (name, kind) if typed else (name,)
        yield (self.last, self.last_kind) if typed else (self.last,)
        if typed and getattr(self, "pause_refresh", False):
            self.pause_refresh = False
            self.pause()

    def lookup(self, name):
        if name == self.last:
            return self.last_kind
        if name.startswith(b"orders_shard_") and name[13:].isdigit() and int(name[13:]) < self.count-1:
            return b"BASE TABLE"
        return None

    def pause(self):
        self.entered.clear()
        self.first.clear()
        self.tail.clear()

    def resume(self):
        self.first.set()
        self.tail.set()
        self.probe.set()
        self.small.set()


@contextlib.contextmanager
def fixture(binary, count=2601, *, owner=None):
    with CatalogPeer(count) as peer, tempfile.TemporaryDirectory(prefix="pier-catalog-") as tmp:
        env = dict(os.environ, SQLPIER_HOME=tmp)
        thread = threading.Thread(target=peer.serve_forever, args=(.05,), daemon=True)
        thread.start()
        command = "desktop-serve" if owner is not None else "serve"
        child = subprocess.Popen([binary, command], env=env, stdout=subprocess.DEVNULL,
                                 stdin=owner if owner is not None else subprocess.DEVNULL)

        def rpc(op, reject=False, **fields):
            assert child.poll() is None
            value = subprocess.check_output([binary, "rpc"], env=env, timeout=12,
                                            input=json.dumps(dict(op=op, **fields)), text=True)
            reply = json.loads(value)
            assert reply["ok"] != reject, (op, reply.get("error"))
            return reply.get("data")

        def ready():
            for _ in range(150):
                if Path(tmp, "pier.sock").exists():
                    break
                time.sleep(.02)
            assert Path(tmp, "pier.sock").exists() and rpc("ping")["pid"] == child.pid

        def restart():
            nonlocal child
            assert rpc("stop") and child.wait(timeout=6) == 0
            assert not Path(tmp, "pier.sock").exists()
            child = subprocess.Popen([binary, "serve"], env=env, stdin=subprocess.DEVNULL)
            ready()

        try:
            ready()
            info = dict(name="Catalog Fixture", host="127.0.0.1", port=peer.server_address[1],
                        user="fixture", database="fixture", readonly=True, remember=False)
            profile = rpc("save", profile=info, password="")
            yield peer, rpc, profile, env, restart
            assert not peer.failures, peer.failures
            if owner is None:
                assert rpc("stop")
            assert child.wait(timeout=6) == 0
            assert not Path(tmp, "pier.sock").exists()
        finally:
            peer.resume()
            stop_fixture(child)
            peer.shutdown()
            thread.join(2)
            if peer.failures:
                raise AssertionError(peer.failures)


def check_cancel_on_exit(binary):
    # Keep the original query blocked after a failed control connection. Owner
    # EOF must reuse that result, even if the next identity check would succeed.
    reader, writer = socket.socketpair()
    with reader, writer, fixture(binary, 2, owner=reader) as (peer, rpc, profile, _, _):
        job = rpc("start", id=profile["id"], revision=0, session="held", sql=NAMES.decode())
        assert peer.entered.wait(3)
        peer.identity_mode = "masked"
        rpc("cancel", job=job["job"], reject=True)
        assert peer.logins == 2
        peer.identity_mode = "normal"
        writer.close()
        assert not peer.killed.wait(1)
        peer.resume()
    assert peer.logins == 2
    print("Desktop owner EOF after failed cancellation: no second control connection OK")


def check_optional_identity(binary):
    with fixture(binary, count=18) as (peer, rpc, profile, env, restart):
        scope = dict(id=profile["id"], revision=0)
        name = NEEDLE.decode()
        cache = Path(env["SQLPIER_HOME"], "catalog-v1.sqlite3")

        def start():
            peer.pause()
            ticket = rpc("catalogOpen", **scope, database="fixture")
            assert peer.entered.wait(3)
            return ticket

        def finish(ticket):
            peer.resume()
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                page = rpc("catalogPage", **ticket, limit=20)
                if page["finished"]:
                    return page
                rpc("catalogWait", **ticket, version=page["version"])
            raise TimeoutError("catalog did not finish")

        peer.identity_mode = "closed"
        for _ in range(28):
            assert rpc("test", profile=profile, password="")
        assert rpc("query", **scope, sql="SELECT 1")["rows"] == [["1"]]
        assert peer.identity_reads == 0
        peer.deny = True
        rpc("test", profile=profile, password="", reject=True)
        peer.deny = False
        broken = rpc("catalogOpen", **scope, database="fixture")
        assert finish(broken)["error"]
        assert rpc("catalogRelease", **broken)
        assert peer.identity_reads == 1

        peer.identity_mode = "wait-null"
        waiting = rpc("catalogOpen", **scope, database="fixture")
        try:
            assert peer.identity_waiting.wait(3)
            rpc("catalogExact", **waiting, name=name, reject=True)
            assert peer.identity_reads == 2 and not peer.lookups
        finally:
            peer.identity_resume.set()
        assert finish(waiting)["verified"] and not cache.exists()
        assert rpc("catalogRelease", **waiting)

        # More consecutive partial identities than the service has worker slots.
        for mode in ("null", "masked", "invalid_port", "denied") * 7:
            peer.identity_mode = mode
            handle = start()
            assert not rpc("catalogPage", **handle, limit=20)["cached"]
            if mode == "null":
                rpc("catalogExact", **handle, name=name, reject=True)
                assert not peer.lookups
            complete = finish(handle)
            assert complete["verified"] and not complete["error"] and complete["count"] == peer.count
            assert rpc("catalogExact", **handle, name=name)["kind"] == "view"
            assert rpc("catalogRelease", **handle)
            assert not cache.exists()
        assert rpc("ping")["pid"] > 0

        for first, control in (("null", "normal"), ("normal", "null")):
            peer.identity_mode = first
            handle = start()
            calls = peer.identity_reads
            peer.identity_mode = control
            rpc("catalogCancel", **handle, reject=True)
            assert not peer.killed.is_set()
            assert peer.identity_reads == calls + int(first == "normal")
            assert finish(handle)["error"]
            assert rpc("catalogRelease", **handle)

        peer.identity_mode = "normal"
        handle = start()
        peer.identity_mode = "null"
        rpc("catalogExact", **handle, name=name, reject=True)
        assert not peer.lookups
        assert finish(handle)["verified"] and cache.is_file()
        assert rpc("catalogRelease", **handle)
        peer.identity_mode = "masked"
        handle = start()
        assert not rpc("catalogPage", **handle, limit=20)["cached"]
        assert finish(handle)["verified"]
        assert rpc("catalogRelease", **handle)
        print("Optional server identity: 28 logins, early lookup gate, 28 partial scans, "
              "no unsafe cancel or cache reuse, full scan recovery OK")


def check_delayed_first_row(binary):
    # 同一份小结果仅改变首行等待时间。使用查询分页接口，不走目录索引。
    with fixture(binary, count=21) as (peer, rpc, profile, _, _):
        expected = [[row[0].decode()] for row in peer.records(False)]
        for delay in (0, 160):
            peer.pause()
            session = f"first-row-{delay}"
            job = rpc("start", id=profile["id"], revision=0, session=session,
                      sql=NAMES.decode(), confirmed=False, deferCells=True)
            assert peer.entered.wait(3)
            if delay:
                time.sleep(delay / 1000)
            peer.resume()
            deadline = time.monotonic() + 4
            while True:
                page = rpc("page", job=job["job"], typed=True, observed=0, waitMs=200)
                if page["done"]:
                    break
                assert time.monotonic() < deadline
            assert not page["error"] and page["count"] == len(expected)
            pages = [page] + [rpc("page", job=job["job"], page=i, typed=True)
                              for i in range(1, page["pages"])]
            sizes = [len(p["rows"]) for p in pages]
            assert [row for p in pages for row in p["rows"]] == expected
            assert rpc("close", id=profile["id"], session=session, lease=job["lease"])
            print(f"First row delay {delay} ms: rows per page {sizes}", flush=True)
            assert sizes == [21], (delay, sizes)


def check_table_cells(binary):
    sql = b"SELECT * FROM `fixture`.`large_records` LIMIT 101"
    text = "中文x".encode() * 650_000
    blob = b"\0\xff\x01" * 1_500_000
    for version in (b"8.4.0-catalog", b"5.5.5-10.11.18-MariaDB"):
        with fixture(binary) as (peer, rpc, profile, env, _):
            reads = []

            def respond(stream, statement, readonly):
                if statement != sql:
                    return False
                assert readonly
                reads.append(statement)
                result(stream, [b"1", text, blob, None, b""], binary=(2,))
                return True

            peer.version = version
            peer.metadata = respond
            start = rpc("desktop.1.start", id=profile["id"], revision=0, database="fixture",
                        sql=sql.decode(), confirmed=False, transient=True, tableCells=True)
            job = start["job"]
            assert not start["lease"]
            deadline = time.monotonic() + 5
            page = rpc("page", job=job, typed=True, observed=0, waitMs=350)
            while not page["done"]:
                assert time.monotonic() < deadline
                page = rpc("page", job=job, typed=True, observed=page["pages"], waitMs=350)
            assert not page["error"] and page["rows"] == [["1", "", "", None, ""]], page["error"]
            assert page["deferredCells"] == [
                dict(row=0, column=1, bytes=len(text), kind="text", preview="中文x" * 18),
                dict(row=0, column=2, bytes=len(blob), kind="binary")]
            for column, data in enumerate((text, blob), 1):
                for offset in range(0, len(data), 262144):
                    chunk = rpc("cell", job=job, set=0, page=0, row=0, column=column,
                                offset=offset, length=262144)
                    assert chunk["offset"] == offset and chunk["bytes"] == len(data)
                    assert base64.b64decode(chunk["data"]) == data[offset:offset + 262144]
            assert rpc("release", job=job) and reads == [sql]
            print("Table cells:", version.decode(), "single read, exact TEXT and BLOB bytes OK")

            from workspace_connections import bind
            summary = (b"SELECT `id`, CASE WHEN OCTET_LENGTH(`payload`) >= 131072 THEN NULL ELSE `payload` "
                       b"END AS `__pier_value_1`, CASE WHEN OCTET_LENGTH(`payload`) >= 131072 THEN "
                       b"CONCAT('b',OCTET_LENGTH(`payload`),':',HEX(SUBSTRING(CAST(`payload` AS BINARY),1,128))) "
                       b"ELSE NULL END AS `__pier_1` FROM `fixture`.`large_records` ORDER BY `id` ASC LIMIT 101 OFFSET 0")
            lookup = (b"SELECT `payload` FROM `fixture`.`large_records` WHERE `id` = 1 "
                      b"AND CAST(`id` AS BINARY) = '1' LIMIT 2")

            def project(stream, statement, readonly):
                if statement == b"SELECT DATABASE(), @@SESSION.autocommit, CURRENT_USER()":
                    result(stream, [b"fixture", b"1", b"fixture@localhost"])
                    return True
                if statement not in (summary, lookup):
                    return False
                assert readonly
                reads.append(statement)
                if statement == summary:
                    result(stream, [b"1", None, f"b{len(blob)}:{blob[:128].hex().upper()}".encode()])
                else:
                    result(stream, [blob], binary=(0,))
                return True

            peer.metadata = project
            reads.clear()
            with bind(Path(env["SQLPIER_HOME"]), profile) as handle:
                job = rpc("desktop.1.start", id=handle, revision=0, database="fixture", sql=summary.decode(),
                          confirmed=False, transient=True, tableCells=True, tableFields=sql.decode())["job"]
                deadline = time.monotonic() + 5
                while True:
                    page = rpc("page", job=job, typed=True, observed=0, waitMs=350)
                    if page["done"]:
                        break
                    assert time.monotonic() < deadline
                assert not page["error"] and reads == [summary] and len(json.dumps(page)) < 1024, page["error"]
                args = dict(job=job, set=0, page=0, row=0, column=1, length=128, offset=0,
                            sql=lookup.decode(), binary=True, bytes=len(blob),
                            prefix=base64.b64encode(blob[:128]).decode())
                rpc("cell", **args, reject=True)
                assert reads == [summary]
                for off in (0, len(blob) - 128):
                    args["offset"] = off
                    chunk = rpc("desktop.1.tableField", **args)
                    assert base64.b64decode(chunk["data"]) == blob[off:off+128]
                assert reads == [summary, lookup] and rpc("release", job=job)
                rpc("desktop.1.tableField", **args, reject=True)
                print("On demand:", version.decode(), "summary only, one lookup, cached last block and expiry OK")


def check_field_upload(binary, size, *, interrupt=None):
    from workspace_connections import bind, field_page
    parts = [b"\xff\0x" * (size // 3), b"", "原值\0".encode()]
    value = b"".join(parts)
    sizes = list(map(len, parts))
    sql = "UPDATE `fixture`.`t` SET `payload` = ?, `extra` = ? WHERE `id` = 1 AND `note` = ?"
    for version in (b"8.4.0-catalog", b"5.5.5-10.11.18-MariaDB"):
        with fixture(binary) as (peer, rpc, _, env, _):
            peer.version = version
            peer.packet_limit = 262144 + 7
            commands = []
            sent = [0] * len(parts)
            entered = threading.Event()
            resume = threading.Event()
            closed = threading.Event()

            def prepare(stream, req, readonly):
                assert not readonly
                if req[0] == 0x19:
                    closed.set()
                    return
                commands.append(req[0])
                if req[0] == 0x16:
                    assert req[1:] == sql.encode()
                    send(stream, 1, struct.pack("<BIHHBH", 0, 9, 0, len(parts), 0, 0))
                    for seq in range(2, 2 + len(parts)):
                        send(stream, seq, COL)
                    send(stream, len(parts) + 2, EOF)
                elif req[0] == 0x18:
                    statement, index = struct.unpack("<IH", req[1:7])
                    assert statement == 9 and index < len(parts)
                    start = sent[index]
                    sent[index] += len(req) - 7
                    assert parts[index][start:sent[index]] == req[7:]
                    if interrupt and not entered.is_set():
                        entered.set()
                        if interrupt == "disconnect":
                            stream.shutdown(socket.SHUT_RDWR)
                        else:
                            assert resume.wait(8)
                else:
                    assert req == struct.pack("<BIBIBB", 0x17, 9, 0, 1, 0, 1) + b"\xfd\0" * len(parts)
                    assert sent == sizes
                    if interrupt == "lost":
                        stream.shutdown(socket.SHUT_RDWR)
                        return
                    send(stream, 1, b"\0\x01\0\x02\0\0\0")

            def setup(stream, statement, readonly):
                if statement == b"SELECT @@max_allowed_packet":
                    result(stream, [b"67108864"])
                elif statement == b"SELECT DATABASE(), @@SESSION.autocommit, CURRENT_USER()":
                    result(stream, [b"fixture", b"1", peer.account])
                elif statement == b"SHOW SESSION VARIABLES WHERE Variable_name IN ('transaction_read_only','tx_read_only')":
                    result(stream, [b"transaction_read_only", b"OFF"])
                else:
                    return False
                return True

            peer.prepared, peer.metadata = prepare, setup
            profile = rpc("save", profile=dict(name="Upload fixture", host="127.0.0.1", port=peer.server_address[1],
                          user="fixture", database="fixture", readonly=False, remember=False), password="")
            with bind(Path(env["SQLPIER_HOME"]), profile) as handle:
                scope: dict[str, Any] = dict(id=handle, session="file", revision=0, database="fixture")
                pre = rpc("desktop.1.start", **scope, sql="SELECT 1", confirmed=False, requestID=str(uuid.uuid4()))
                field_page(rpc, pre["job"])
                ticket = str(uuid.uuid4())
                for start in range(0, len(value), 262144):
                    block = value[start:start + 262144]
                    ack = rpc("desktop.1.fieldUpload", **scope, job=pre["job"], lease=pre["lease"], requestID=ticket,
                              offset=start, sizes=sizes, data=base64.b64encode(block).decode())
                    assert ack["next"] == start + len(block)
                assert not commands
                write = rpc("desktop.1.fieldWrite", **scope, lease=pre["lease"], requestID=ticket,
                            confirmed=True, uploadJob=pre["job"], sql=sql)
                if interrupt:
                    try:
                        assert entered.wait(3)
                        if interrupt == "cancel":
                            assert rpc("cancel", job=write["job"])
                    finally:
                        resume.set()
                    deadline = time.monotonic() + 7
                    while True:
                        status = rpc("page", job=write["job"], typed=True, observed=0, waitMs=200)
                        if status["done"]:
                            break
                        assert time.monotonic() < deadline
                    assert status["error"] and bool(status.get("outcomeUnknown")) == (interrupt == "lost")
                    assert commands.count(0x17) == int(interrupt == "lost")
                    assert bool(status.get("sessionLost")) == (interrupt != "cancel")
                    if interrupt == "cancel":
                        assert closed.wait(5)
                else:
                    status = field_page(rpc, write["job"])
                    assert status["affected"] == 1 and not status["transactionActive"]
                    blocks = sum(max(1, (length + 262143) // 262144) for length in sizes)
                    assert commands == [0x16] + [0x18] * blocks + [0x17]
                assert rpc("close", id=handle, session="file", lease=pre["lease"])
            print("Bound file:", version.decode(), len(value), interrupt or "exact bytes, one prepare and one execute OK")


def check(binary, count):
    for size in (9_000_000, 18_000_000):
        check_field_upload(binary, size)
    for mode in ("cancel", "disconnect", "lost"):
        check_field_upload(binary, 9_000_000, interrupt=mode)
    check_table_cells(binary)
    check_delayed_first_row(binary)
    check_cancel_on_exit(binary)
    check_optional_identity(binary)
    with fixture(binary, count) as (peer, rpc, profile, env, restart):
        assert profile["mode"] == "Auto" and rpc("ping")["objectCatalog"]
        request = dict(id=profile["id"], revision=0, database="fixture")
        for bad in (dict(revision=1), dict(database="other"), dict(id="demo")):
            rpc("catalogOpen", reject=True, **dict(request, **bad))

        def start(refresh=False):
            return rpc("catalogOpen", **request, refresh=refresh)

        def page(handle, query="", **fields):
            return rpc("catalogPage", query=query, limit=250, **handle, **fields)

        def until(handle, key="finished"):
            deadline = time.monotonic() + 12
            p = page(handle)
            while not p[key]:
                assert time.monotonic() < deadline and not p["finished"], p.get("error")
                rpc("catalogWait", version=p["version"], **handle)
                p = page(handle)
            return p

        def close(handle):
            assert rpc("catalogRelease", **handle)
            rpc("catalogPage", **handle, limit=1, reject=True)

        start_at = time.perf_counter()
        probe = rpc("test", id=profile["id"], revision=0, viewRevision=0, profile={}, reuse=True,
                    includeVersion=True, prepareCatalog=True)
        assert probe["serverVersion"] == "8.4.0" and probe["connectMs"] >= 0
        assert peer.logins == 1 and peer.identity_reads == 0
        assert all("catalogTicket" not in p and "serverVersion" not in p for p in rpc("list"))
        a = rpc("catalogOpen", **request, catalogTicket=probe["catalogTicket"])
        assert peer.entered.wait(3)
        assert peer.logins == 1 and peer.identity_reads == 1
        b = start()
        rpc("stop", reject=True)
        cold = page(a, "order")
        assert cold["count"] == 0 and not cold["namesReady"] and not cold["finished"]
        t = time.perf_counter()
        name = NEEDLE.decode()
        assert rpc("catalogExact", **a, name=name) == {"kind": "view", "name": name}
        exact = time.perf_counter() - t
        assert rpc("catalogExact", **a, name="orders_shard") is None
        rpc("catalogExact", **a, name="x"*65, reject=True)
        assert len(peer.lookups) == 2 and peer.scans == [NAMES]
        close(b)
        assert not peer.killed.is_set()
        b = start()
        peer.probe.clear()
        with ThreadPoolExecutor(max_workers=1) as pool:
            blocked = pool.submit(rpc, "catalogExact", reject=True, **b, name=name)
            assert peer.probing.wait(3)
            rpc("catalogExact", reject=True, **b, name="second")
            assert rpc("ping")["objectCatalog"]
            close(b)
            assert peer.killed.wait(3) and blocked.result(4) is None
            peer.killed.clear()
        assert not peer.first.is_set()
        peer.small.clear()
        peer.first.set()
        assert rpc("catalogWait", **a, version=0)["version"] >= 1
        assert rpc("catalogWait", **a, version=1)["version"] >= 2
        burst = page(a, "SHARD_000006")
        assert burst["count"] == 7 and burst["groups"][2]["names"] == ["orders_shard_000006"]
        peer.small.set()
        assert rpc("catalogWait", **a, version=burst["version"])["version"] > burst["version"]
        head = page(a, "SHARD_000249")
        assert head["count"] == 250 and not head["namesReady"]
        assert head["groups"][2]["names"] == ["orders_shard_000249"]
        assert page(a, "特殊")["groups"][2]["total"] == 0
        peer.tail.set()
        done = until(a)
        assert done["count"] == count and done["verified"] and not done["error"]
        times = done["timings"]
        assert times["reused"] and times["cacheMs"] is None
        assert times["identityMs"] <= times["firstExactMs"] <= times["firstNameMs"]
        assert times["firstNameMs"] <= times["namesMs"] <= times["completeMs"]
        assert peer.scans == [NAMES, TYPES]
        print("cold catalog stages (ms, includes fixture waits)", times, flush=True)
        assert page(a, "特殊")["groups"][1]["names"] == [name]
        last = f"orders_shard_{count-2:06}"
        assert page(a, starts=[count, 0, 0])["groups"][0]["names"][-1] == last
        assert page(a, anchor=last)["groups"][0]["names"][-1] == last
        fixed = page(a, anchor="orders_shard_000614", selected="orders_shard_000000",
                     starts=[500, 0, 0])["groups"][0]
        assert fixed["start"] == 500 and fixed["pin"] == {"name": "orders_shard_000000", "row": 0}
        assert "pin" not in page(a, selected="gone")["groups"][0]
        assert (rpc("catalogComplete", prefix=last.upper(), **a)) == [last]
        assert len(rpc("catalogComplete", prefix="", **a)) == 100
        print("cold lookup before first row %.2f ms, partial search, %d names, %.2f s with gates" %
              (exact*1000, count, time.perf_counter()-start_at), flush=True)
        if count > 100000 and os.uname().sysname == "Darwin":
            pid = str(rpc("ping")["pid"])

            def usage():
                return subprocess.check_output(
                    ["/bin/ps", "-p", pid, "-o", "rss=,time="], text=True).split()

            rss, before = usage()
            time.sleep(1)
            _, after = usage()
            print(f"helper RSS {int(rss)/1024:.1f} MiB, CPU time across 1 s idle {before} to {after}")
        close(a)
        assert Path(env["SQLPIER_HOME"], "catalog-v1.sqlite3").is_file()

        peer.pause()
        restart()
        assert next(item for item in rpc("list") if item["id"] == profile["id"])["locked"]
        rpc("catalogOpen", reject=True, **request)
        rpc("catalogPage", **a, limit=1, reject=True)
        assert not peer.entered.is_set()
        rpc("unlock", id=profile["id"], revision=0, viewRevision=0, password="")
        t = time.perf_counter()
        h = rpc("catalogOpen", **request, catalogTicket=probe["catalogTicket"])
        cached = until(h, "cached")
        assert cached["count"] == count and not cached["namesReady"] and not cached["verified"]
        assert not cached["timings"]["reused"] and cached["timings"]["cacheMs"] >= 0
        print("warm snapshot after helper restart and unlock %.2f ms" %
              ((time.perf_counter()-t)*1000), flush=True)
        peer.resume()
        assert until(h)["namesReady"] and peer.scans == [NAMES, TYPES, NAMES]
        close(h)

        peer.pause()
        h = start()
        assert until(h, "cached")["groups"][1]["total"] == 1
        peer.last_kind = b"BASE TABLE"
        b = start(refresh=True)
        peer.resume()
        assert until(h)["verified"] and until(b)["groups"][0]["total"] == count
        assert peer.scans == [NAMES, TYPES, NAMES, NAMES, TYPES]
        assert rpc("catalogExact", **h, name=name)["kind"] == "table"
        assert len(peer.lookups) == 3
        close(b)
        close(h)
        peer.last = b"replacement"
        h = start()
        assert until(h)["verified"] and page(h, "replacement")["groups"][0]["total"] == 1
        assert page(h, name)["groups"][0]["total"] == 0
        close(h)
        peer.fail_types = True
        peer.last = b"added"
        h = start()
        partial = until(h)
        assert partial["error"] and partial["namesReady"] and not partial["verified"]
        assert partial["groups"][2]["total"] == count
        close(h)
        peer.fail_types = False
        peer.pause()
        h = start()
        assert until(h, "cached")["groups"][2]["total"] == count
        assert peer.entered.wait(3)
        assert rpc("catalogCancel", **h) and peer.killed.wait(3)
        assert until(h)["error"]
        close(h)
        print("cache refresh, changed type, add/remove, incomplete types and cancellation OK")

        peer.deny = True
        h = start()
        denied = until(h)
        assert denied["count"] == 0 and denied["error"] and not denied["cached"]
        close(h)
        peer.deny = False
        for key, restricted in (
                ("account", b"new@localhost"),
                ("host", b"replacement-host"),
                ("grants", [b"GRANT SELECT ON \x60fixture\x60.\x60owned\x60 TO 'fixture'@'localhost'"]),
                ("grants", peer.grants + [b"REVOKE SELECT ON \x60fixture\x60.* FROM 'fixture'@'localhost'"])):
            original = getattr(peer, key)
            setattr(peer, key, restricted)
            peer.pause()
            h = start()
            assert peer.entered.wait(3)
            unseen = page(h)
            assert unseen["count"] == 0 and not unseen["cached"]
            assert rpc("catalogCancel", **h)
            assert until(h)["error"]
            close(h)
            setattr(peer, key, original)
        peer.resume()
        h = start()
        assert until(h)["verified"]
        rpc("unlock", id=profile["id"], revision=0, viewRevision=0, password="fixture-only")
        rpc("catalogPage", **h, limit=1, reject=True)
        rpc("unlock", id=profile["id"], revision=0, viewRevision=0, password="")
        peer.pause()
        h = start()
        assert peer.entered.wait(3) and not page(h)["cached"]
        peer.resume()
        assert until(h)["verified"]
        rpc("remove", id=profile["id"], revision=0, viewRevision=0)
        rpc("catalogPage", **h, limit=1, reject=True)
        assert name not in json.dumps(rpc("audit"), ensure_ascii=False)
        print("account, endpoint, partial grants, profile invalidation and cleanup OK")


def check_app(app, output, count):
    for lang in ("zh-Hans", "en"):
        with fixture(app / "Contents/Helpers/sqlpier", count) as (peer, rpc, profile, env, _restart):
            server_pid = rpc("ping")["pid"]
            peer.pause_refresh = True
            settings = dict(env, SQLPIER_PREVIEW_BACKGROUND="1", SQLPIER_LANGUAGE=lang,
                            SQLPIER_RENDER=str(output), SQLPIER_CATALOG_FIXTURE=profile["id"],
                            SQLPIER_FIXTURE_COUNT=str(count))
            child = subprocess.Popen([app / "Contents/MacOS/SQLPier"], env=settings,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
            try:
                progress = []
                assert child.stdout is not None
                for line in child.stdout:
                    print(line.strip(), flush=True)
                    if line.startswith("GATE "):
                        gate = line.split()[1]
                        progress.append(gate)
                        metrics = subprocess.check_output(
                            ["/bin/ps", "-p", f"{child.pid},{server_pid}", "-o", "pid=,rss=,time="],
                            text=True).splitlines()
                        readings = {int(pid): (int(rss), cpu) for pid, rss, cpu in
                                    (row.split() for row in metrics)}
                        for label, pid in (("AppKit", child.pid), ("helper", server_pid)):
                            rss, cpu = readings[pid]
                            print(f"{gate} {label} RSS {rss / 1024:.1f} MiB CPU {cpu}", flush=True)
                        if gate == "first":
                            peer.first.set()
                        elif gate == "tail":
                            peer.reclassified = 179
                            peer.tail.set()
                        elif gate == "refresh":
                            peer.resume()
                assert child.wait(timeout=5) == 0
                assert progress == ["first", "tail", "refresh", "idle-start", "idle-end"]
                assert peer.scans == [NAMES, TYPES] * 3
                assert len(peer.lookups) <= 7
                assert peer.indexes >= 2 and peer.triggers >= 2
            finally:
                stop_fixture(child)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--large", action="store_true")
    parser.add_argument("--app", type=Path, help="Dedicated --ui-tests bundle")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    n = 382635 if args.large else 2601
    if args.app:
        import plistlib
        with (args.app / "Contents/Info.plist").open("rb") as info:
            assert plistlib.load(info)["CFBundleIdentifier"] == "app.sqlpier.desktop.uitests"
        args.output.mkdir()
        check_app(args.app.resolve(), args.output.resolve(), n)
    else:
        check(Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve(), n)
