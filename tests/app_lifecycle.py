"""Launch a local SQLPier.app twice on one isolated service and one MCP stdio client."""
import argparse
import json
import os
from pathlib import Path
import select
import subprocess
import tempfile
import time

QUIT = """
import AppKit
let pid = Int32(CommandLine.arguments[1])!
guard let app = NSRunningApplication(processIdentifier:pid),
      app.executableURL?.resolvingSymlinksInPath().path == CommandLine.arguments[2],
      app.isFinishedLaunching, app.bundleIdentifier == "app.sqlpier.desktop"
else { exit(2) }
guard app.terminate() else { exit(3) }
"""


def verify(app: Path, home: Path):
    gui = app / "Contents/MacOS/SQLPier"
    cli = app / "Contents/Helpers/sqlpier"
    env = {k: v for k, v in os.environ.items() if not k.startswith("SQLPIER_")}
    env.update(SQLPIER_HOME=str(home), SQLPIER_LANGUAGE="zh-Hans")
    sock = home / "pier.sock"

    def run(op, data=None):
        return json.loads(subprocess.check_output(
            [cli, op], env=env, text=True, input=data, timeout=10))

    def change(enable):
        rows = run("list")
        assert len(rows) == 1 and rows[0]["id"] == "demo"
        p = rows[0]
        assert p["mcp"] is not enable
        target = {k: p[k] for k in ("id", "revision", "viewRevision", "accessRevision")}
        target["expectedMCP"] = p["mcp"]
        response = run("rpc", json.dumps(dict(op="permissions", targets=[target], enabled=enable)))
        assert response["ok"] and response["data"] == [
            dict(id="demo", mcp=enable, accessRevision=p["accessRevision"] + 1)]
        assert run("list")[0]["mcp"] is enable

    def launch():
        p = subprocess.Popen([gui, "-openSample", "YES", "-ApplePersistenceIgnoreState", "YES"],
                             env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return p

    def quit_gui(p):
        subprocess.run(["xcrun", "swift", "-e", QUIT, str(p.pid), str(gui)], check=True, timeout=22)
        assert p.wait(timeout=20) == 0

    def read(client, index, allowed=True):
        args = dict(connection="demo", sql="SELECT COUNT(*) FROM orders")
        frame = dict(jsonrpc="2.0", id=index, method="tools/call",
                     params=dict(name="run_query", arguments=args))
        client.stdin.write(json.dumps(frame) + "\n")
        client.stdin.flush()
        assert select.select([client.stdout], [], [], 10)[0]
        reply = json.loads(client.stdout.readline())
        assert reply["id"] == index
        data = reply["result"]
        assert data["isError"] is not allowed
        if allowed:
            assert json.loads(data["content"][0]["text"])["rows"] == [["1250"]]

    assert run("status") == {"running": False}
    server = None
    client = None
    ui = launch()
    try:
        for _ in range(125):
            if sock.is_socket() or ui.poll() is not None:
                break
            time.sleep(.08)
        assert sock.is_socket() and ui.poll() is None
        status = run("status")
        server = status["pid"]
        assert status["batchPermissions"] and status["sharedCount"] == 0
        client = subprocess.Popen([cli, "mcp"], env=env, text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        read(client, 1, False)
        change(True)
        read(client, 2)
        time.sleep(1.5)
        quit_gui(ui)
        assert run("status")["pid"] == server
        read(client, 3)
        print("Quit UI. Same service and stdio client still read 1250 rows", server, client.pid, flush=True)
        ui = launch()
        time.sleep(2)
        assert ui.poll() is None and run("status")["pid"] == server
        assert run("list")[0]["mcp"]
        read(client, 4)
        change(False)
        read(client, 5, False)
        quit_gui(ui)
        assert run("status")["pid"] == server
        read(client, 6, False)
        print("Relaunch retained access. Explicit revoke survived UI exit, read denied", flush=True)
    finally:
        if client:
            client.stdin.close()
            try:
                assert client.wait(timeout=5) == 0
            except subprocess.TimeoutExpired:
                client.terminate()
                client.wait(timeout=5)
                raise
        if ui.poll() is None:
            ui.terminate()
            ui.wait(timeout=5)
        if sock.is_socket():
            current = run("status")["pid"]
            assert server is None or server == current
            assert run("stop")
            for _ in range(125):
                if not sock.exists():
                    break
                time.sleep(.04)
            assert not sock.exists()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-gui-") as directory:
        verify(args.app.resolve(), Path(directory))
