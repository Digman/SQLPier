"""Check desktop service ownership, persisted grants and a long-lived MCP client."""
import argparse
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess
import tempfile
import time
from typing import Optional

from mcp_access import access_target

QUIT = """
import AppKit
let pid = Int32(CommandLine.arguments[1])!
// Python 和 Foundation 对 /private/tmp 的规范路径表示不同，两侧统一用文件 URL。
let expected = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
guard let app = NSRunningApplication(processIdentifier:pid),
      app.executableURL?.resolvingSymlinksInPath() == expected,
      app.isFinishedLaunching, app.bundleIdentifier == "app.sqlpier.desktop"
else { exit(2) }
guard app.terminate() else { exit(3) }
"""


def verify(app: Path, home: Path, background=False):
    gui = app / "Contents/MacOS/SQLPier"
    cli = app / "Contents/Helpers/sqlpier"
    env = {k: v for k, v in os.environ.items() if not k.startswith("SQLPIER_")}
    env.update(SQLPIER_HOME=str(home), SQLPIER_LANGUAGE="zh-Hans", CFFIXED_USER_HOME=str(home))
    sock = home / "pier.sock"

    def run(op, data=None):
        return json.loads(subprocess.check_output(
            [cli, op], env=env, text=True, input=data, timeout=10))

    def local_query(server):
        result = subprocess.check_output(
            [cli, "-c", "demo", "-e", "SELECT COUNT(*) FROM orders", "--format", "json"],
            env=env, text=True, timeout=10)
        assert json.loads(result)["rows"] == [["1250"]]
        assert run("status")["pid"] == server

    def change(enable):
        rows = run("list")
        assert len(rows) == 1 and rows[0]["id"] == "demo"
        p = rows[0]
        assert p["mcp"] is not enable
        target = access_target(p)
        scope = "read" if enable else "off"
        response = run("rpc", json.dumps(dict(op="permissions", targets=[target], scope=scope)))
        assert response["ok"] and response["data"] == [
            dict(id="demo", mcp=enable, mcpScope=scope, accessRevision=p["accessRevision"] + 1)]
        assert run("list")[0]["mcp"] is enable

    def launch():
        flags = dict(env)
        if background:
            flags.update(SQLPIER_PREVIEW_BACKGROUND="1", SQLPIER_RENDER=str(home),
                         SQLPIER_LIFECYCLE_TEST="1")
        p = subprocess.Popen([gui, "-openSample", "YES", "-ApplePersistenceIgnoreState", "YES"],
                             env=flags, stdin=subprocess.PIPE, text=True,
                             stdout=subprocess.PIPE if background else subprocess.DEVNULL)
        return p

    def step(action=None, expect: Optional[str] = "ready"):
        if action:
            assert ui.stdin is not None
            ui.stdin.write(action + "\n")
            ui.stdin.flush()
        if expect:
            assert ui.stdout is not None
            deadline = time.monotonic() + 14
            while select.select([ui.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                line = ui.stdout.readline()
                assert line, (action, expect, ui.poll())
                if line.startswith("Connection check"):
                    print(line, flush=True)
                if line.strip() == "lifecycle:" + expect:
                    return
            raise TimeoutError((action, expect))

    def ready():
        if background:
            step()
        else:
            time.sleep(2)
        status = run("status")
        assert ui.poll() is None and status["running"]
        return status

    def quit_gui(p, action="quit", owned=True):
        if background:
            step(action, None)
        else:
            subprocess.run(["xcrun", "swift", "-e", QUIT, str(p.pid), str(gui)], check=True, timeout=22)
        assert p.wait(timeout=20) == 0
        if owned:
            assert not sock.exists() and run("status") == {"running": False}

    def read(client, index, allowed: Optional[bool] = True):
        args = dict(connection="demo", sql="SELECT COUNT(*) FROM orders")
        frame = dict(jsonrpc="2.0", id=index, method="tools/call",
                     params=dict(name="run_query", arguments=args))
        client.stdin.write(json.dumps(frame) + "\n")
        client.stdin.flush()
        assert select.select([client.stdout], [], [], 10)[0]
        reply = json.loads(client.stdout.readline())
        assert reply["id"] == index
        if allowed is None:
            assert reply["error"]["code"] == -32603
            assert run("status") == {"running": False} and not sock.exists()
            return
        data = reply["result"]
        assert data["isError"] is not allowed
        if allowed:
            assert json.loads(data["content"][0]["text"])["rows"] == [["1250"]]

    assert run("status") == {"running": False}
    standalone = None
    client = None
    ui = launch()
    try:
        status = ready()
        assert status["desktopOwner"] == ui.pid
        server = status["pid"]
        assert status["batchPermissions"] and status["sharedCount"] == 0
        client = subprocess.Popen([cli, "mcp"], env=env, text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        read(client, 1, False)
        local_query(server)
        change(True)
        read(client, 2)
        if background:
            outside = dict(id="demo", session="outside")
            start = run("rpc", json.dumps(dict(op="start", **outside, sql="SELECT 71",
                                               confirmed=False)))["data"]
            step("refusedQuit")
            assert run("status")["pid"] == server
            page = run("rpc", json.dumps(dict(op="page", job=start["job"])))["data"]
            assert page["done"] and page["rows"] == [["71"]]
            assert run("rpc", json.dumps(dict(op="close", **outside, lease=start["lease"])))["ok"]
            step("close", "menu")
            assert run("status")["pid"] == server
            read(client, 3)
            step("restore")
            assert run("status")["pid"] == server
            print("Closing the last window retained one service. Restoring it kept its PID.")
        quit_gui(ui)
        read(client, 4, None)
        temporary = run("ping")
        assert temporary["mode"] == "cli" and not temporary["mcpHttp"]["running"]
        local_query(temporary["pid"])
        frame = dict(jsonrpc="2.0", id=40, method="ping")
        assert run("mcp", json.dumps(frame) + "\n")["error"]["code"] == -32603
        ui = launch()
        status = ready()
        assert status["desktopOwner"] == ui.pid and status["pid"] != server
        assert status["pid"] == temporary["pid"] and status["instance"] == temporary["instance"]
        assert status["mode"] == "desktop" and status["idleRemainingSeconds"] is None
        print("The desktop adopted the temporary service in place and restored MCP.")
        assert run("list")[0]["mcp"]
        read(client, 5)
        change(False)
        read(client, 6, False)
        local_query(status["pid"])
        if background:
            step("close", "menu")
            step("restart", "menu")
            for _ in range(125):
                time.sleep(.08)
                current = run("status")
                if current["running"] and current["pid"] != status["pid"]:
                    break
            else:
                raise TimeoutError("Desktop service did not restart")
            assert current["desktopOwner"] == ui.pid and current["pid"] != status["pid"]
            read(client, 61, False)
            print("An unreviewed session blocked quit. In-app restart retained the revocation.")
            # Use an isolated manual-mode profile, never the desktop library.
            local = home / "live-connection.sqlite"
            local.touch(exist_ok=False)
            db = sqlite3.connect(local)
            try:
                db.execute("CREATE TABLE marker(name TEXT)")
                db.execute("INSERT INTO marker VALUES ('old')")
                db.commit()
            finally:
                db.close()
            saved = run("rpc", json.dumps(dict(op="save", profile=dict(
                name="Review", sqlite=str(local), environment="Local", mode="Manual"))))
            assert saved["ok"]
            target = saved["data"]["id"]
            grant = dict(op="permissions", scope="read", targets=[access_target(saved["data"])])
            assert run("rpc", json.dumps(grant))["ok"]
            step("restore", "ready")
            step("connectionEdit", "ready")
            profile = next(row for row in run("list") if row["id"] == target)
            assert profile["environment"] == "Production" and profile["revision"] == 1
            assert profile["viewRevision"] == 2 and profile["readonly"] and not profile["mcp"]
            print("Three windows: old transaction and drafts preserved, new target read-only, selected reconnect isolated.")
        quit_gui(ui, "menuQuit")
        read(client, 7, None)
        print("Quit stopped the owned service. Same client reconnected on relaunch, grants survived.")
        if background:
            ui = launch()
            assert ready()["desktopOwner"] == ui.pid
            read(client, 8, False)
            quit_gui(ui, "closeWithoutMenu")
            read(client, 9, None)
            # Simulate a crashed helper without touching any other process.
            ui = launch()
            info = ready()
            assert info["desktopOwner"] == ui.pid
            assert int(subprocess.check_output(
                ["ps", "-o", "ppid=", "-p", str(info["pid"])], text=True)) == ui.pid
            os.kill(info["pid"], 15)
            for _ in range(125):
                if not run("status")["running"]:
                    break
                time.sleep(.04)
            assert not run("status")["running"]
            quit_gui(ui, "offlineCatalog", owned=False)
            assert run("status") == {"running": False}
            adopt = run("ping")
            ui = launch()
            adopted = ready()
            assert adopted["desktopOwner"] == ui.pid and adopted["pid"] == adopt["pid"]
            ui.terminate()  # Only this freshly spawned fixture.
            ui.wait(timeout=6)
            for _ in range(125):
                if not sock.exists():
                    break
                time.sleep(.04)
            read(client, 10, None)
            print("Closing without a menu and unexpected owner exit both stopped MCP.")
        standalone = subprocess.Popen([cli, "serve"], env=env, stdin=subprocess.DEVNULL)
        for _ in range(125):
            if sock.is_socket() or standalone.poll() is not None:
                break
            time.sleep(.04)
        assert sock.is_socket() and standalone.poll() is None
        ui = launch()
        status = ready()
        assert status["pid"] == standalone.pid and status["desktopOwner"] is None
        quit_gui(ui, owned=False)
        local_query(standalone.pid)
        read(client, 11, False)
        assert run("stop") and standalone.wait(timeout=6) == 0
        print("App released its leases and left a separately launched service alone.")
    finally:
        if ui.poll() is None:
            ui.terminate()
            ui.wait(timeout=5)
        if standalone is not None and standalone.poll() is None:
            standalone.terminate()
            standalone.wait(timeout=5)
        if client:
            assert client.stdin is not None
            client.stdin.close()
            try:
                assert client.wait(timeout=5) == 0
            except subprocess.TimeoutExpired:
                client.terminate()
                client.wait(timeout=5)
                raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("--background", action="store_true", help="Use a --ui-tests bundle")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-gui-") as directory:
        verify(args.app.resolve(), Path(directory), args.background)
