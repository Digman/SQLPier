"""Opt-in AppKit regression against the existing SQLPier lab on local TCP 3306.

Run with an instrumented app and its matching local release. Pass credentials only
through a protected prompt or stdin. The profile lives in a temporary service.
"""
import argparse
import base64
import getpass
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def execute(app: Path, release: Path, output: Path, user: str, hostname: str):
    check = ROOT / "scripts/check_package.py"
    for bundle, extra in ((release, []), (app, ["--ui-tests"])):
        subprocess.run([sys.executable, check, bundle, *extra], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)
    binary = release / "Contents/Helpers/sqlpier"
    ui_bin = app / "Contents/Helpers/sqlpier"
    if hashlib.sha256(binary.read_bytes()).digest() != hashlib.sha256(ui_bin.read_bytes()).digest():
        raise ValueError("Mismatched helpers")
    output.mkdir(mode=0o700, parents=False, exist_ok=False)
    password = getpass.getpass() if sys.stdin.isatty() else sys.stdin.readline().rstrip("\n")
    if not password:
        raise ValueError("Missing lab credential")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="sqlpier-lab.") as home:
        env = {k: v for k, v in os.environ.items() if not k.startswith("SQLPIER_")}
        env["SQLPIER_HOME"] = home
        sock = Path(home) / "pier.sock"
        server = subprocess.Popen([binary, "serve"], env=env, stdin=subprocess.DEVNULL)

        def rpc(op, **args):
            if server.poll() is not None or not sock.is_socket():
                raise RuntimeError("Isolated service unavailable")
            response = subprocess.run([binary, "rpc"], env=env, capture_output=True,
                                      input=json.dumps(dict(op=op, **args)), text=True,
                                      timeout=30, check=True)
            decoded = json.loads(response.stdout)
            if not decoded["ok"]:
                raise RuntimeError("SQLPier lab RPC failed: " + op)
            return decoded["data"]

        try:
            for _ in range(200):
                if sock.is_socket():
                    break
                time.sleep(.025)
            if not sock.is_socket() or rpc("ping")["pid"] != server.pid:
                raise RuntimeError("Unexpected service")
            profile = dict(name="SQLPier Lab", host="127.0.0.1", port=3306, user=user,
                           database="sqlpier_lab", remember=False, mode="Auto")
            rpc("test", profile=profile, password=password)
            saved = rpc("save", profile=profile, password=password)
            if any(saved.get(k) for k in ("remember", "tls", "readonly", "mcp", "locked")):
                raise RuntimeError("Unexpected profile permissions")
            stored = json.loads((Path(home) / "connections.json").read_text())["connections"]
            if any("password" in p or "secret" in p for p in stored):
                raise RuntimeError("Credential persisted")
            source = dict(id=saved["id"], revision=saved["revision"])
            # Fixed identity SELECT only. System variables require the explicit SQL path.
            job = rpc("start", **source, session="lab-identity", database="sqlpier_lab",
                      sql="SELECT @@hostname,@@port,DATABASE(),CURRENT_USER(),VERSION()",
                      confirmed=True)
            try:
                page = None
                for _ in range(120):
                    page = rpc("page", job=job["job"])
                    if page["done"]:
                        break
                    time.sleep(.05)
                if page is None or not page["done"] or page.get("error") or len(page["rows"]) != 1:
                    raise RuntimeError("Missing lab identity")
                row = page["rows"][0]
                if row[:3] != [hostname, "3306", "sqlpier_lab"] or row[3].split("@")[0] != user:
                    raise RuntimeError("Wrong lab server")
                print("SQLPier release identity OK", row[-1], flush=True)
            finally:
                rpc("close", id=saved["id"], session="lab-identity", lease=job["lease"])
            byte_sql = "SELECT CAST('A' AS BINARY), b'01000001', 'base64:QQ==', 123, X'00ff', NULL"
            ordinary = rpc("query", **source, sql=byte_sql)
            if ordinary["rows"] != [["A", "A", "base64:QQ==", "123", "base64:AP8=", None]]:
                raise RuntimeError("Legacy binary encoding changed")
            read = rpc("start", **source, sql=byte_sql, transient=True)
            for _ in range(100):
                typed = rpc("page", job=read["job"], typed=True)
                if typed["done"]:
                    break
                time.sleep(.05)
            if not typed["done"] or typed.get("error"):
                raise RuntimeError("Typed binary read failed")
            rpc("release", job=read["job"])
            if typed.get("binaryCells") != [[0, 0], [0, 1], [0, 4]] or typed["rows"] != [
                ["base64:QQ=="] * 3 + ["123", "base64:AP8=", None]
            ]:
                raise RuntimeError("Typed binary encoding changed")
            print("Lab: BINARY, bit literal, compatible page, Base64 text, number, invalid bytes and NULL OK", flush=True)
            # Construct values entirely inside one fixed SELECT on the isolated lab.
            # No DDL, table data or side effects are needed to exercise MySQL field types.
            large_sql = (
                "SELECT REPEAT(CONVERT(X'E4B8ADE69687' USING utf8mb4), 60000), "
                "REPEAT(X'00FF41', 60000), REPEAT(CONVERT(X'410042' USING utf8mb4), 60000)"
            )
            large = rpc("start", **source, session="lab-fields", database="sqlpier_lab",
                        sql=large_sql, confirmed=True, deferCells=True)
            try:
                for _ in range(120):
                    page = rpc("page", job=large["job"], typed=True)
                    if page["done"]:
                        break
                    time.sleep(.05)
                if (not page["done"] or page.get("error") or page.get("binaryCells") != []
                        or page["rows"] != [["", "", ""]] or page.get("inlineLimit") != 131072):
                    raise RuntimeError("Missing large lab fields")
                cases = [("text", "中文".encode()), ("binary", bytes([0,255,65])),
                         ("encodedText", bytes([65,0,66]))]
                for column, (kind, pattern) in enumerate(cases):
                    data = pattern * 60000
                    if page["deferredCells"][column] != dict(row=0, column=column, kind=kind, bytes=len(data)):
                        raise RuntimeError("Unexpected MySQL large field type")
                    for offset in range(0, len(data), 131071):
                        response = rpc("cell", job=large["job"], set=0, page=0, row=0, column=column,
                                       offset=offset, length=131071)
                        if (response["bytes"] != len(data) or response["offset"] != offset
                                or base64.b64decode(response["data"], validate=True) != data[offset:offset+131071]):
                            raise RuntimeError("Unexpected MySQL field bytes")
                print("Lab: deferred UTF-8, BLOB and NUL text bytes OK", flush=True)
            finally:
                rpc("close", id=saved["id"], session="lab-fields", lease=large["lease"])
            for sql, expected in [
                ("SELECT COUNT(*) FROM `sqlpier_lab`.`customers`", [["3"]]),
                ("SELECT COUNT(*),SUM(amount) FROM `sqlpier_lab`.`orders`", [["6", "590.90"]]),
                ("SELECT id,c128,c129,c130 FROM `sqlpier_lab`.`wide_metrics`", [["1", "128", "129", "130"]]),
            ]:
                result = rpc("query", **source, sql=sql)
                if result.get("truncated") or result.get("error") or result["rows"] != expected:
                    raise RuntimeError("Unexpected lab data")
            for lang in ["zh-Hans", "en"]:
                test_env = dict(env, SQLPIER_LAB_ID=saved["id"], SQLPIER_RENDER=str(output),
                                SQLPIER_LANGUAGE=lang)
                if rpc("ping")["pid"] != server.pid:
                    raise RuntimeError("Lab service changed")
                subprocess.run([app / "Contents/MacOS/SQLPier", "-ApplePersistenceIgnoreState", "YES"],
                               env=test_env, stdin=subprocess.DEVNULL, timeout=60, check=True)
                for case in ("orders", "columns", "indexes", "wide", "field", "compare", "compare-index", "compare-ddl", "table-options", "table-diff", "table-convert", "edit-column"):
                    path = output / f"{lang}-lab-{case}.png"
                    if path.stat().st_size <= 2000:
                        raise RuntimeError("Invalid screenshot")
            rpc("stop")
            if server.wait(timeout=6) != 0 or sock.exists():
                raise RuntimeError("Service did not stop cleanly")
            print("Lab checks and independent service shutdown OK")
        finally:
            if server.poll() is None:
                server.terminate()
                server.wait(timeout=6)
            if sock.is_socket():
                # A crashed helper can be replaced by the UI. "stop" never auto-starts
                # a service and can only reach this test's private socket.
                result = subprocess.run([binary, "stop"], env=env, capture_output=True, timeout=6)
                if result.returncode == 0:
                    for _ in range(120):
                        if not sock.exists():
                            break
                        time.sleep(.05)
                if sock.exists():
                    import fcntl
                    with (Path(home) / "service.lock").open("rb") as lock:
                        try:
                            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                        except BlockingIOError as error:
                            raise RuntimeError("Replacement service still holds the test lock") from error


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--release", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--user", required=True)
    parser.add_argument("--server-hostname", required=True)
    args = parser.parse_args()
    execute(args.app.resolve(), args.release.resolve(), args.output.resolve(),
            args.user, args.server_hostname)
