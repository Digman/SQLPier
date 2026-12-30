"""Exercise AppKit window commands and connection forms in a private UI test bundle."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time

from transport import stop_fixture


def check(app, language, navigation, output=None):
    contents = app.resolve() / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "app.sqlpier.desktop.uitests":
        raise ValueError("Build a dedicated bundle with scripts/build.sh target/WindowQA.app --ui-tests")
    helper = contents / "Helpers/sqlpier"
    with tempfile.TemporaryDirectory(prefix="pier-window-") as home:
        for name in ("测试 CA.pem", "ca-bundle"):
            Path(home, name).write_text("Path selection fixture only\n")
        env = dict(os.environ, SQLPIER_HOME=home, SQLPIER_RENDER=home,
                   SQLPIER_PREVIEW_BACKGROUND="1", SQLPIER_LANGUAGE=language,
                   SQLPIER_WINDOW_FIXTURE=navigation)
        child = subprocess.Popen([helper, "serve"], env=env, stdin=subprocess.DEVNULL)

        def rpc(op):
            assert child.poll() is None
            raw = subprocess.check_output([helper, "rpc"], input=json.dumps({"op": op}),
                                          env=env, text=True, timeout=6)
            reply = json.loads(raw)
            assert reply["ok"]
            return reply["data"]

        try:
            deadline = time.monotonic() + 6
            while not Path(home, "pier.sock").exists():
                if time.monotonic() > deadline or child.poll() is not None:
                    raise RuntimeError("Private helper did not start")
                time.sleep(.02)
            assert rpc("ping")["pid"] == child.pid
            profiles = rpc("list")
            run = subprocess.run([contents / "MacOS/SQLPier"], env=env, timeout=25,
                                 stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True)
            print(run.stdout, flush=True)
            run.check_returncode()
            assert f"Window inputs OK {language}" in run.stdout
            if navigation == "database-copy":
                assert "Database copy controls OK" in run.stdout
                assert rpc("list") == profiles
                if output:
                    for path in Path(home).glob("*-database-copy-*.png"):
                        with (output / path.name).open("xb") as f:
                            f.write(path.read_bytes())
            elif navigation == "library":
                assert "credential-free import and external edits OK" in run.stdout
                saved = rpc("list")
                assert len(saved) == 3 and all(row["locked"] and not row["mcp"] for row in saved[1:])
                if output:
                    for path in Path(home).glob("*-transfer-*.png"):
                        with (output / path.name).open("xb") as f:
                            f.write(path.read_bytes())
            else:
                assert run.stdout.count("Connection pages and CA input OK") == 3
                assert rpc("list") == profiles
            if navigation == "controls":
                assert "Full keyboard access true" in run.stdout
            assert rpc("ping")["pid"] == child.pid
            assert rpc("stop") and child.wait(timeout=6) == 0
        finally:
            stop_fixture(child)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    selections = parser.add_mutually_exclusive_group()
    selections.add_argument("--library-only", action="store_true")
    selections.add_argument("--copy-only", action="store_true")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.output:
        args.output.mkdir(parents=True, exist_ok=False)
    modes = ["system", "controls", "library", "database-copy"]
    if args.library_only:
        modes = ["library"]
    if args.copy_only:
        modes = ["database-copy"]
    for locale in ("zh-Hans", "en"):
        for mode in modes:
            check(args.app, locale, mode, args.output)
