"""在临时目录用假编译器和签名工具验证构建分支，不访问用户的钥匙串。"""
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PIN = "A1" * 20


class BuildSigningTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        tools = self.root / "bin"
        tools.mkdir()
        self.script = self.root / "scripts/build.sh"
        self.script.parent.mkdir()
        script = (ROOT / "scripts/build.sh").read_text()
        # 仅在副本中替换系统工具路径；真实脚本不允许 PATH 指向另一个签名程序。
        self.script.write_text(script.replace("/usr/bin/security", "security").replace("/usr/bin/codesign", "codesign"))
        self.pin = self.root / ".config/sqlpier/signing-identity"
        self.pin.parent.mkdir(parents=True, mode=0o700)
        self.pin.write_text(PIN + "\n")
        self.pin.chmod(0o600)
        self.log = self.root / "calls"
        self.env = dict(HOME=str(self.root), TMPDIR=str(self.root), PATH=f"{tools}:/usr/bin:/bin", PIN=PIN)
        commands = {
            "security": 'printf \'  1) %s "Apple Development: Fixture"\\n\' "$PIN"',
            "codesign": '[[ -z ${FAIL:-} || $* != *"$FAIL"* ]]',
            "python3": ":",
            "rustc": "printf 'host: fixture\\n'",
            "cargo": 'mkdir -p target/fixture/release; touch target/fixture/release/sqlpier; '
                     'if [[ -n ${DRIFT:-} ]]; then printf "%s\\n" "$DRIFT" > .config/sqlpier/signing-identity; fi',
            "xcrun": 'case $1 in --sdk) printf "15.0\\n";; vtool) printf "minos 13.0\\nsdk 15.0\\n";; strip) touch "$4";; esac',
            "swift": 'touch SQLPier; chmod +x SQLPier; printf "%s\\n" "$PWD"',
            "sips": 'touch "${!#}"',
            "ditto": 'mkdir -p "$2"',
            "otool": 'echo "@rpath/Sparkle.framework/Versions/B/Sparkle"',
            "iconutil": ":",
            "plutil": ":",
        }
        for name, action in commands.items():
            tool = tools / name
            tool.write_text(f'#!/bin/bash\nset -eu\nprintf "%s\\n" "{name} $*" >> calls\n{action}\n')
            tool.chmod(0o700)

    def build(self, *args, success=True, **env):
        self.log.write_text("")
        result = subprocess.run(["/bin/bash", self.script, *args], cwd=self.root, env={**self.env, **env},
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertEqual("Built " in result.stdout, success)
        return self.log.read_text()

    def test_local_preserves_identity_with_and_without_updates(self):
        for i, (args, key) in enumerate([
            (("--local",), ""),
            (("--local", "--updates"), ""),
            (("--local", "--updates"), "fixture"),
            (("--updates", "--local"), "fixture"),
        ]):
            with self.subTest(args=args, configured=bool(key)):
                app = f"out/Local{i}.app"
                calls = self.build(app, *args, SQLPIER_SPARKLE_PUBLIC_KEY=key)
                self.assertIn("-DSQLPIER_LOCAL", calls)
                self.assertEqual("Sparkle.framework" in calls, bool(key))
                self.assertEqual("--scratch-path target/update-build" in calls, bool(key))
                for script in ("resources.py", "check_package.py"):
                    line, = (s for s in calls.splitlines() if f"scripts/{script}" in s)
                    self.assertIn("--local", line)
                    self.assertEqual("--updates" in line, bool(key))
                self.assert_pin(calls, app)

    def assert_pin(self, calls, app):
        self.assertNotIn("SQLPIER_UI_TESTS", calls)
        self.assertNotIn("--sign -", calls)
        signed = [line for line in calls.splitlines() if line.startswith("codesign --force")]
        self.assertEqual(len(signed), 2)
        self.assertTrue(signed[0].endswith(app + "/Contents/Helpers/sqlpier"))
        self.assertIn("--identifier app.sqlpier.helper", signed[0])
        self.assertTrue(signed[1].endswith(app))
        for line in signed:
            self.assertIn(f"--sign {PIN} ", line)
        for identifier in ("app.sqlpier.helper", "app.sqlpier.desktop"):
            self.assertIn(f'-R=identifier "{identifier}" and anchor apple generic and certificate leaf = H"{PIN}"', calls)

    def test_ordinary_and_ui_builds_never_consult_the_keychain(self):
        self.pin.unlink()
        for args in [(), ("release/Normal.app",), ("target/Test.app", "--ui-tests")]:
            calls = self.build(*args)
            self.assertNotIn("security ", calls)
            self.assertEqual(calls.count("--sign - "), 2)
            self.assertEqual("SQLPIER_UI_TESTS" in calls, "--ui-tests" in args)

    def test_rejects_wrong_mode_and_ci(self):
        for args in [("--local",), ("out.app", "--other"), ("out.app", "--ui-tests"),
                     ("target/Test.app", "--local", "--ui-tests"),
                     ("target/Test.app", "--updates", "--ui-tests"),
                     ("out.app", "--local", "--local"), ("out.app", "--updates", "--updates")]:
            self.assertEqual(self.build(*args, success=False), "")
        for flag in ["CI", "GITHUB_ACTIONS"]:
            self.assertEqual(self.build("out.app", "--local", success=False, **{flag: "true"}), "")
            self.assertEqual(self.build("out.app", "--local", "--updates", success=False, **{flag: "true"}), "")

    def test_only_update_builds_embed_sparkle(self):
        self.assertEqual(self.build("empty.app", "--updates", success=False), "")
        self.env.update(SQLPIER_SPARKLE_PUBLIC_KEY="fixture", SQLPIER_UPDATES="1")
        calls = self.build("release/Update.app", "--updates")
        self.assertIn("--scratch-path target/update-build", calls)
        self.assertIn("Update.app/Contents/Frameworks/Sparkle.framework", calls)
        self.assertNotIn("security ", calls)
        for args in [("plain.app",), ("self.app", "--local"), ("target/UI.app", "--ui-tests")]:
            with self.subTest(args=args):
                calls = self.build(*args)
                self.assertNotIn("Sparkle.framework", calls)
                self.assertNotIn("target/update-build", calls)

    def test_invalid_configuration_stops_before_signing(self):
        def reject():
            self.assertNotIn("codesign ", self.build("out.app", "--local", success=False))
        self.pin.chmod(0o644)
        reject()
        self.pin.chmod(0o600)
        for raw in [b"-", b"$(touch unexpected)", (PIN + "\n" + PIN).encode(), b"B" * 40, b"A" * 40 + b"\0"]:
            self.pin.write_bytes(raw)
            reject()
        self.assertFalse((self.root / "unexpected").exists())
        self.pin.unlink()
        reject()
        target = self.root / "valid"
        target.write_text(PIN)
        target.chmod(0o600)
        self.pin.symlink_to(target)
        reject()

    def test_drift_signature_failure_and_existing_output_do_not_fall_back(self):
        calls = self.build("failed.app", "--local", success=False, FAIL="--force")
        self.assertEqual(calls.count("--sign "), 1)
        self.assertNotIn("--sign -", calls)
        self.assertNotIn("codesign ", self.build("failed.app", "--local", success=False))
        self.assertNotIn("--sign -", self.build("bad.app", "--local", success=False, FAIL="-R="))
        self.assertNotIn("codesign ", self.build("changed.app", "--local", success=False, DRIFT="B" * 40))


if __name__ == "__main__":
    unittest.main()
