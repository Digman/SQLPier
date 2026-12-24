"""Loopback-only driver checks. No database, configured profiles or trusted roots needed.

A fixed, empty-credential test peer answers only the driver's startup queries
and a few predetermined probes. It never stores or prints client login bytes.
"""
import contextlib
import json
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import time


if not __debug__:
    raise RuntimeError("Transport checks require assertions. Disable Python optimization.")


def stop_fixture(child):
    if child.poll() is not None:
        return
    child.terminate()
    try:
        child.wait(timeout=6)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=6)


def certificates(home):
    def run(*args):
        subprocess.run(["openssl", *args], cwd=home, stdin=subprocess.DEVNULL, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=15)

    run("req", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-subj", "/CN=SQLPier Temporary Test CA", "-out", "ca.pem", "-keyout", "ca.key",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    run("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Local SQLPier Fixture",
        "-out", "server.req", "-keyout", "server.key")
    for name, identity in (("valid", "IP:127.0.0.1"), ("mismatch", "DNS:example.invalid")):
        ext = home / (name + ".ext")
        ext.write_text("basicConstraints=critical,CA:FALSE\n"
                       "extendedKeyUsage=serverAuth\nsubjectAltName=" + identity + "\n")
        run("x509", "-req", "-in", "server.req", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-out", name + ".pem", "-days", "1", "-extfile", ext.name)


def receive(stream):
    def exact(length):
        buf = bytearray()
        while len(buf) < length:
            block = stream.recv(length - len(buf))
            if not block:
                raise EOFError
            buf.extend(block)
        return bytes(buf)

    size = int.from_bytes(exact(3), "little")
    if not 0 < size <= 8192:
        raise ValueError("Invalid fixture packet size")
    return exact(1)[0], exact(size)


def send(stream, n, payload):
    stream.sendall(len(payload).to_bytes(3, "little") + bytes([n]) + payload)


def result(stream, values, interrupt=False, *, extra=(), warnings=0):
    def short(s):
        size = len(s)
        return (bytes([size]) if size < 251 else b"\xfc" + size.to_bytes(2, "little")) + s

    end = b"\xfe\0\0\x02\0"
    seq = 1
    send(stream, seq, bytes([len(values)]))
    for i in range(len(values)):
        seq += 1
        desc = b"\x03def\0\0\0" + short(str(i).encode()) + b"\0"
        send(stream, seq, desc + b"\x0c\x2d\0\xff\0\0\0\xfd\0\0\0\0\0")
    send(stream, seq + 1, end)
    seq += 1
    for current in (values, *extra):
        assert len(current) == len(values)
        row = b"".join(short(v) if v is not None else b"\xfb" for v in current)
        seq += 1
        send(stream, seq, row)
    if not interrupt:
        send(stream, seq + 1, b"\xfe" + struct.pack("<HH", warnings, 2))


class Peer:
    OK = b"\0\0\0\x02\0\0\0"
    SSL = 0x800
    SELECT = b"SELECT 42"
    FETCH = b"SELECT 315"
    CHANGE = b"UPDATE fixture SET note=1 WHERE id=1"

    def __init__(self, home, cert):
        self.tls = None
        if cert:
            self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            self.tls.load_cert_chain(home / (cert + ".pem"), home / "server.key")
        self.connections = 0
        self.logins = 0
        self.fetches = 0
        self.changes = 0
        self.mode_changes = []
        self.commands = []
        self.current_database = None
        self.mode = "normal"
        self.executions = self.estimates = 0
        self.before = self.after = None
        self.previous = None
        self.failures = []
        self.done = threading.Event()
        self.server = socket.socket()
        self.server.bind(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        self.server.listen(3)
        self.server.settimeout(.1)
        self.thread = threading.Thread(target=self.serve, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.done.set()
        self.thread.join(4)
        self.server.close()
        assert not self.thread.is_alive() and not self.failures, self.failures

    def serve(self):
        while not self.done.is_set():
            try:
                client, addr = self.server.accept()
            except TimeoutError:
                continue
            self.connections += 1
            with client:
                try:
                    assert addr[0] == "127.0.0.1"
                    client.settimeout(3)
                    self.exchange(client)
                except (EOFError, ConnectionError, ssl.SSLError):
                    # Expected on untrusted certificates and client-initiated close.
                    pass
                except Exception as error:
                    self.failures.append(type(error).__name__)

    def exchange(self, raw):
        flags = 0x88205 | (self.SSL if self.tls else 0)
        if self.mode == "mcp":
            flags |= 0x8  # CLIENT_CONNECT_WITH_DB
        hello = b"\x0a8.4.0-test\0" + struct.pack("<I", 99) + b"12345678\0"
        hello += struct.pack("<HBHHB", flags & 0xffff, 45, 2, flags >> 16, 21)
        hello += bytes(10) + b"abcdefgh1234\0mysql_native_password\0"
        send(raw, 0, hello)
        with contextlib.ExitStack() as stack:
            if self.tls:
                seq, packet = receive(raw)
                assert seq == 1 and len(packet) == 32 and int.from_bytes(packet[:4], "little") & self.SSL
                stream = stack.enter_context(self.tls.wrap_socket(raw, server_side=True))
            else:
                stream = raw
            if not self.tls:
                # A client rejecting the server may still send COM_QUIT.
                assert receive(stream)[1] == b"\x01"
                return
            if self.mode == "mcp":
                # Test only the presence of our fixed database name in the
                # empty-credential fixture. Never retain or print login bytes.
                login, has_database = (lambda p: (p[0], b"mcp_example\0" in p[1]))(receive(stream))
            else:
                login = receive(stream)[0]
            assert login == 2
            self.logins += 1
            send(stream, login + 1, self.OK)
            readonly = False
            autocommit = b"1"
            while True:
                seq, request = receive(stream)
                if request == b"\x01":
                    return
                assert seq == 0 and request[:1] == b"\x03"
                sql = request[1:].strip().rstrip(b";")
                if sql == b"SELECT @@max_allowed_packet":
                    result(stream, [b"16777216"])
                elif sql == b"SELECT @@hostname, @@port, @@server_id":
                    result(stream, [b"local", str(self.port).encode(), b"1"])
                elif sql == b"SELECT DATABASE(), @@SESSION.autocommit":
                    result(stream, [self.current_database, autocommit])
                elif sql == b"SHOW SESSION VARIABLES WHERE Variable_name IN ('transaction_read_only','tx_read_only')":
                    result(stream, [b"tx_read_only", b"ON" if readonly else b"OFF"])
                elif sql == b"SET NAMES utf8mb4":
                    send(stream, 1, self.OK)
                elif sql in (b"SET SESSION TRANSACTION READ ONLY", b"SET SESSION TRANSACTION READ WRITE"):
                    readonly = sql.endswith(b"ONLY")
                    self.mode_changes.append(readonly)
                    send(stream, 1, self.OK)
                elif sql in (b"SET autocommit=0", b"SET autocommit=1"):
                    autocommit = sql[-1:]
                    send(stream, 1, self.OK)
                elif sql in (b"SET @fixture=1", b"SELECT @fixture", b"SHOW VARIABLES", b"ROLLBACK"):
                    self.commands.append(sql)
                    if sql.startswith(b"SET ") or sql == b"ROLLBACK":
                        send(stream, 1, self.OK)
                    elif sql == b"SHOW VARIABLES":
                        result(stream, [b"tx_read_only", b"ON" if readonly else b"OFF"])
                    else:
                        result(stream, [b"1"])
                elif sql == b"SHOW STATUS":
                    result(stream, [b"Threads_connected", b"2"])
                elif sql.upper() in (b"SHOW PROCESSLIST", b"SHOW FULL PROCESSLIST"):
                    result(stream, [b"123", b"fixture"])
                elif sql == self.SELECT:
                    self.executions += 1
                    result(stream, [b"42"])
                elif sql.startswith(b"SHOW SESSION STATUS WHERE Variable_name IN "):
                    final = b"sqlpier_end" in sql
                    if final:
                        self.after = sql
                    else:
                        self.previous, self.before = self.before, sql
                    if self.mode == "lostBefore" or (final and self.mode == "lostAfter"):
                        return
                    if self.mode == "denied":
                        send(stream, 1, b"\xff\x76\x04#42000Fixture access denied")
                    else:
                        result(stream, [b"Handler_read_key", b"17" if final else b"10"])
                elif b"FROM performance_schema.events_statements_history " in sql:
                    assert b"PROCESSLIST_ID=CONNECTION_ID()" in sql
                    cols = sql.split(b" FROM ",1)[0].split(b",")
                    def event(index, text):
                        return [b"72", index, text, b"1500000", b"0", b"1"] + [b"0"] * (len(cols)-6)
                    marker = self.previous if self.mode == "stale" else self.before
                    result(stream, event(b"15", self.after),
                           extra=[event(b"14", self.SELECT), event(b"13", marker)])
                elif b"FROM performance_schema.events_stages_history " in sql:
                    assert b"THREAD_ID=72 AND NESTING_EVENT_ID=14" in sql
                    if self.mode == "legacy":
                        send(stream, 1, b"\xff\x76\x04#42000No stages")
                    else:
                        result(stream, [b"stage/sql/Opening tables", b"1250000"],
                               extra=[[b"stage/sql/executing", b"250000"]])
                elif sql == b"SHOW PROFILES":
                    if self.mode == "legacy":
                        result(stream, [b"9", b"0.001", self.before],
                               extra=[[b"10", b"0.003", self.SELECT], [b"11", b"0.001", self.after]])
                    else:
                        result(stream, [b"9", b"0.001", b"unrelated fixture statement"])
                elif sql == b"SHOW PROFILE FOR QUERY 10 LIMIT 128":
                    assert self.mode == "legacy"
                    result(stream, [b"Sending data", b"0.003"])
                elif sql == b"EXPLAIN " + self.SELECT:
                    self.estimates += 1
                    if self.mode == "denied":
                        send(stream, 1, b"\xff\x76\x04#42000No estimate")
                    elif self.mode in ("largePlan", "lostPlanTail"):
                        lost = self.mode == "lostPlanTail"
                        result(stream, [b"1", b"SIMPLE"], interrupt=lost,
                               extra=[[b"x"*34000, b"y"*34000], [b"3", b"omitted"]])
                        if lost:
                            return
                    else:
                        result(stream, [b"1", b"SIMPLE"], warnings=1)
                elif sql == b"SHOW WARNINGS LIMIT 16":
                    result(stream, [b"Note", b"1003", b"select 42 AS answer"])
                elif self.mode == "mcp" and sql == b"SELECT DATABASE()":
                    assert readonly
                    result(stream, [b"mcp_example" if has_database else None])
                elif self.mode == "mcp" and sql.startswith(b"SELECT TABLE_NAME,TABLE_TYPE FROM information_schema.TABLES"):
                    assert readonly and has_database
                    assert sql.endswith(b"WHERE TABLE_SCHEMA=DATABASE() ORDER BY TABLE_NAME LIMIT 2 OFFSET 3")
                    result(stream, [b"four", b"BASE TABLE"], extra=[[b"five", b"VIEW"]])
                elif sql == self.FETCH:
                    self.fetches += 1
                    result(stream, [b"315"], interrupt=True)
                    return
                elif sql == self.CHANGE:
                    self.changes += 1
                    return
                else:
                    raise ValueError("Unexpected probe")



def check_capacity(home, service):
    # Reserve every slot on our disposable service before completing a request.
    # A full queue must refuse both short and buffered clients without dispatch.
    assert service.poll() is None
    path = home / "pier.sock"
    env = dict(os.environ, SQLPIER_HOME=str(home))
    with contextlib.ExitStack() as opened:
        held = []
        for _ in range(24):
            channel = opened.enter_context(socket.socket(socket.AF_UNIX))
            channel.settimeout(5)
            channel.connect(str(path))
            held.append(channel)
        for size in (0, 1 << 20):
            data = json.dumps(dict(op="ping", padding="x" * size)).encode()
            reply = json.loads(subprocess.check_output(
                [service.args[0], "rpc"], env=env, input=data, timeout=4))
            assert not reply["ok"] and reply["code"] == "busy"
        for channel in held:
            channel.sendall(b'{"op":"ping"}\n')
        for channel in held:
            with channel.makefile("rb") as stream:
                assert json.loads(stream.readline())["data"]["pid"] == service.pid
    print("RPC capacity: explicit busy replies, 24 outstanding calls completed on original PID")


def check(home, service):
    path = home / "pier.sock"
    for _ in range(200):
        if path.is_socket():
            break
        time.sleep(.02)

    def call(op, *, ok=True, **params):
        assert service.poll() is None and path.is_socket()
        with socket.socket(socket.AF_UNIX) as stream:
            stream.settimeout(10)
            stream.connect(str(path))
            stream.sendall(json.dumps(dict(op=op, **params)).encode() + b"\n")
            with stream.makefile("rb") as data:
                reply = json.loads(data.readline())
        assert reply["ok"] == ok, (op, reply.get("error", "")[:200])
        return reply.get("data")

    assert call("ping")["pid"] == service.pid
    check_capacity(home, service)
    assert call("ping")["pid"] == service.pid
    trusted = str(home / "ca.pem")
    for cert, ca, success in (("valid", trusted, True), ("valid", "", False),
                              ("mismatch", trusted, False), (None, trusted, False)):
        with Peer(home, cert) as peer:
            profile = dict(name="Local transport", host="127.0.0.1", port=peer.port,
                           user="fixture", remember=False, tls=True, ca=ca)
            call("test", profile=profile, password="", ok=success)
        assert peer.connections == 1 and peer.logins == int(success)
        print("TLS", cert or "unsupported", "fixture CA" if ca else "system roots",
              "connected" if success else "rejected before login", flush=True)

    def run(scope, sql, *, confirmed=False, measure=False, editor=False):
        job = call("start", **scope, sql=sql.decode(), confirmed=confirmed, profileQuery=measure,
                   editorRun=editor)
        if "lease" in scope:
            assert job["lease"] == scope["lease"]
        scope["lease"] = job["lease"]
        for _ in range(300):
            page = call("page", job=job["job"], typed=True, includeAnalysis=True)
            if page["done"]:
                call("release", job=job["job"])
                return page
            time.sleep(.01)
        raise TimeoutError("Probe did not finish")

    with Peer(home, "valid") as peer:
        profile = dict(name="Test only", host="127.0.0.1", user="fixture", port=peer.port,
                       tls=True, ca=trusted, readonly=False, remember=False)
        saved = call("save", profile=profile, password="")
        assert not saved.get("remember") and not saved.get("mcp")
        for n, (name, statement) in enumerate((("fetch", Peer.FETCH), ("ack", Peer.CHANGE)), 1):
            source = dict(id=saved["id"], revision=saved["revision"], session=name)
            assert run(source, Peer.SELECT)["rows"] == [["42"]]
            if statement == Peer.CHANGE:
                call("start", ok=False, **source, sql=statement.decode())
                assert peer.changes == 0
            page = run(source, statement, confirmed=statement == Peer.CHANGE, editor=statement == Peer.CHANGE)
            assert page["error"], "Interrupted statement looked successful"
            assert run(source, Peer.SELECT)["error"], "Lost connection silently reopened"
            assert peer.connections == n
            call("close", **source)
            call("start", ok=False, **source, sql=Peer.SELECT.decode())
            print("Database-side loss during", name, "reported, same lease cannot reconnect", flush=True)
        fresh = dict(id=saved["id"], revision=saved["revision"], session="fresh")
        assert run(fresh, Peer.SELECT)["rows"] == [["42"]]
        assert peer.estimates == 0
        for query in (b"show processlist;", b"SHOW FULL PROCESSLIST;"):
            page = run(fresh, query, measure=True)
            assert page["rows"] == [["123", "fixture"]] and "analysis" not in page
        call("start", ok=False, **fresh, sql="SHOW PROCESSLIST; DELETE FROM t", confirmed=False)
        print("Process list: two unconfirmed desktop queries, mixed batch rejected", flush=True)
        def direct(sql):
            return run(fresh, sql, confirmed=True, editor=True, measure=True)
        call("start", ok=False, **fresh, sql="SET @fixture=1", editorRun=True)
        assert not direct(b"SET @fixture=1;")["error"]
        assert direct(b"SELECT @fixture;")["rows"] == [["1"]]
        assert direct(b"SHOW VARIABLES")["rows"] == [["tx_read_only", "OFF"]]
        assert peer.commands == [b"SET @fixture=1",b"SELECT @fixture",b"SHOW VARIABLES"]
        assert peer.mode_changes[-2:] == [True, False]
        assert not direct(b"SET SESSION TRANSACTION READ ONLY")["error"]
        switches = list(peer.mode_changes)
        assert run(fresh, Peer.SELECT)["rows"] == [["42"]]
        assert direct(b"SHOW VARIABLES")["rows"] == [["tx_read_only", "ON"]]
        assert peer.mode_changes == switches
        assert not direct(b"SET SESSION TRANSACTION READ WRITE")["error"]
        assert not direct(b"SET autocommit=0")["error"]
        assert direct(b"SELECT @fixture;")["manualCommit"]
        assert not direct(b"SET autocommit=1")["error"]
        assert "manualCommit" not in direct(b"SELECT @fixture;")
        peer.current_database = b"elsewhere"
        assert direct(b"ROLLBACK; SELECT 1")["error"]
        assert direct(b"ROLLBACK;;")["error"]
        assert not direct(b"ROLLBACK;")["error"]
        peer.current_database = None
        assert peer.commands.count(b"ROLLBACK") == 1
        assert run(fresh,b"SHOW STATUS")["rows"] == [["Threads_connected","2"]]
        assert run(fresh,b"SHOW VARIABLES")["rows"] == [["tx_read_only","ON"]]
        assert direct(b"SHOW FULL PROCESSLIST;")["rows"] == [["123","fixture"]]
        print("Direct execution, manual commit, transaction mode preservation and single rollback OK")
        for index, mode in enumerate(("normal", "stale", "legacy", "denied", "largePlan"), 1):
            peer.mode = mode
            executions = peer.executions
            response = direct(Peer.SELECT) if index == 1 else run(fresh, Peer.SELECT, measure=True)
            assert peer.executions == executions + 1 and peer.estimates == index
            assert response["rows"] == [["42"]] and not response["error"]
            stats = response["analysis"]
            assert stats["engine"] == "mysql" and stats["firstMicros"] <= stats["readMicros"]
            assert "unrelated" not in str(stats) and "sqlpier_" not in str(stats)
            if mode == "denied":
                assert stats["counters"] is None and stats["plan"] is None
                continue
            assert stats["counters"] == {"Handler_read_key": 7}
            assert stats["plan"]["rows"] == [["1", "SIMPLE"]]
            if mode == "largePlan":
                assert stats["plan"]["clipped"] and not response.get("sessionLost")
                assert not stats["interrupted"] and stats["rewritten"] is None
                continue
            assert not stats["plan"]["clipped"]
            assert stats["rewritten"] == "select 42 AS answer"
            if mode == "stale":
                assert stats["stages"] == [] and stats["statement"] is None
            elif mode == "legacy":
                assert stats["stageSource"] == "show_profile"
                assert stats["stages"][0]["micros"] == 3000
            else:
                assert stats["stageSource"] == "performance_schema"
                assert stats["statement"]["ROWS_EXAMINED"] == 1
                assert stats["stages"][0]["micros"] == 1.25
        assert "analysis" not in run(fresh, Peer.SELECT)
        assert peer.estimates == 5
        print("Profiler: loopback wire data, repeated SQL, denied probes, both stage sources, rewrite and clipped plans OK")
        for mode in ("lostAfter", "lostBefore", "lostPlanTail"):
            peer.mode = mode
            attempts = peer.executions
            estimates = peer.estimates
            data = run(fresh, Peer.SELECT, measure=True)
            assert data["sessionLost"]
            if mode != "lostBefore":
                assert not data["error"] and data["rows"] == [["42"]]
                assert data["analysis"]["interrupted"] and peer.executions == attempts + 1
            else:
                assert data["error"] and "analysis" not in data and peer.executions == attempts
            assert peer.estimates == estimates + int(mode == "lostPlanTail")
            current = peer.connections
            assert run(fresh, Peer.SELECT)["error"]
            assert peer.connections == current
            call("close", **fresh)
            fresh.pop("lease")
        print("Disconnect before SELECT, after it or in a clipped EXPLAIN cannot reopen or replay the lease")
    assert peer.connections == 5 and peer.changes == peer.fetches == 1
    with Peer(home, "valid") as peer:
        peer.mode = "mcp"
        profile = dict(name="Test MCP", host="127.0.0.1", user="fixture", port=peer.port,
                       tls=True, ca=trusted, readonly=False, remember=False)
        saved = call("save", profile=profile, password="")
        pid = saved["id"]
        call("permission", id=pid, revision=0, enabled=True)

        def tool(name, **args):
            request = dict(jsonrpc="2.0", id=1, method="tools/call",
                           params=dict(name=name, arguments=dict(connection=pid, **args)))
            return call("mcp", request=request)["result"]["structuredContent"]

        assert tool("list_tables")["code"] == "database_required" and peer.connections == 0
        assert tool("run_query", database="mcp_example", sql="SELECT DATABASE()")["rows"] == [["mcp_example"]]
        page = tool("list_tables", database="mcp_example", offset=3, limit=1)
        assert page["rows"] == [["four", "BASE TABLE"]] and page["nextOffset"] == 4
        assert tool("run_query", sql="SELECT DATABASE()")["rows"] == [[None]]
        assert peer.connections == 3 and all(peer.mode_changes)
        assert next(item for item in call("list") if item["id"] == pid)["database"] == ""
        call("permission", id=pid, enabled=False)
        print("MCP loopback MySQL: isolated database choice, metadata paging and read-only sessions OK")
    assert Peer.CHANGE.decode() not in str(call("audit"))
    assert call("ping")["pid"] == service.pid
    assert call("stop") and service.wait(timeout=6) == 0 and not path.exists()
    print("No replay. Explicit fresh session succeeded. All fixture sockets closed", flush=True)


if __name__ == "__main__":
    binary = Path(os.environ.get("SQLPIER_BIN", "target/release/sqlpier")).resolve()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="sqlpier-transport-") as scratch:
        root = Path(scratch)
        certificates(root)
        child = subprocess.Popen([binary, "serve"], env=dict(os.environ, SQLPIER_HOME=scratch),
                                 stdin=subprocess.DEVNULL)
        try:
            check(root, child)
        finally:
            stop_fixture(child)
