"""Offline release tests. --signed additionally exercises the pinned Sparkle tools."""
import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / "scripts")]
from scripts import update_feed as feed
from scripts.sparkle import BUNDLE_ID, update_settings, verify_update_settings


class FeedTests(unittest.TestCase):
    notes = {"zh-Hans": "问题修复\n• 修复 <标签> & 工具栏重叠。\n• 恢复窗口大小。",
             "en": "Fixes\n• Fixed overlapping <tabs> & toolbars.\n• Restored window size."}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.public = base64.b64encode(os.urandom(32)).decode()
        self.key = b""

    def build(self, tag, build, previous=None, **settings):
        folder = self.dir / tag
        folder.mkdir(exist_ok=True)
        info = dict(CFBundleIdentifier=BUNDLE_ID, CFBundleVersion=str(build),
                    CFBundleShortVersionString=tag[1:].split("-")[0], LSMinimumSystemVersion="13.0")
        info.update(update_settings(self.public))
        info.update(settings)
        image = folder / f"SQLPier-{tag[1:]}-macOS-arm64.dmg"
        image.write_bytes(os.urandom(512))
        feed.generate(info, image, tag, previous, self.notes, self.key)
        return folder / "appcast.xml"

    def test_security_settings(self):
        settings = update_settings(self.public)
        self.assertTrue(settings["SUFeedURL"].startswith("https://"))
        for key in ("SURequireSignedFeed", "SURequireFeedBundleIdentifier",
                    "SUVerifyUpdateBeforeExtraction", "SUEnableAutomaticChecks"):
            self.assertIs(settings[key], True)
        for key in ("SUAllowsAutomaticUpdates", "SUEnableSystemProfiling"):
            self.assertIs(settings[key], False)
        for key in (None, "not-base64", "", self.public[:-4]):
            with self.subTest(key=key), self.assertRaises(ValueError):
                update_settings(key)

    def test_local_and_distribution_checks_are_distinct(self):
        info = dict(CFBundleIdentifier=BUNDLE_ID, SQLPierLocalBuild=True, **update_settings(self.public))
        verify_update_settings(info, local=True)
        with self.assertRaises(ValueError):
            verify_update_settings(info)
        for change in (dict(SQLPierLocalBuild=False), dict(SURequireSignedFeed=False),
                       dict(SURequireFeedBundleIdentifier=False), dict(SUVerifyUpdateBeforeExtraction=False),
                       dict(SUAllowsAutomaticUpdates=True), dict(SUFeedURL="http://localhost/")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                verify_update_settings(info | change, local=True)

    def test_reject_local_unverified_or_unrelated_bundles(self):
        with patch.object(feed, "signed") as signer:
            for change in (dict(SQLPierLocalBuild=True), dict(SURequireSignedFeed=False),
                           dict(SUAllowsAutomaticUpdates=True), dict(CFBundleIdentifier="other"),
                           dict(CFBundleShortVersionString="1.0.1"),
                           dict(SUFeedURL="http://localhost/")):
                with self.subTest(change=change), self.assertRaises(ValueError):
                    self.build("v1.0.0", 1, **change)
            signer.assert_not_called()

    @patch.object(feed, "signed", return_value="signature")
    @patch.object(feed.subprocess, "run")
    def test_channels_and_progression(self, verify, sign):
        s = feed.S
        stable = self.build("v1.0.0", 1)
        beta = self.build("v1.1.0-beta.1", 2, stable)
        latest = self.build("v1.1.0-beta.2", 3, beta)
        root = ET.parse(latest)
        self.assertEqual(root.findtext("channel/" + s + "bundleIdentifier"), BUNDLE_ID)
        items = root.findall("channel/item")
        self.assertEqual([i.findtext(s + "channel") for i in items], ["beta", None])
        self.assertEqual([i.findtext(s + "version") for i in items], ["3", "1"])
        self.assertEqual(items[0].findtext(s + "shortVersionString"), "1.1.0-beta.2")
        for item in items:
            descriptions = item.findall("description")
            self.assertEqual(len(descriptions), 2)
            self.assertEqual({d.get("{http://www.w3.org/XML/1998/namespace}lang"): d.text
                              for d in descriptions}, self.notes)
            self.assertTrue(all(d.get(s + "format") == "plain-text" for d in descriptions))
        enclosure, = items[0].findall("enclosure")
        self.assertEqual(enclosure.get("url"), feed.RELEASES +
                         "/download/v1.1.0-beta.2/SQLPier-1.1.0-beta.2-macOS-arm64.dmg")
        self.assertEqual(enclosure.get("length"), "512")
        self.assertEqual(enclosure.get(s + "edSignature"), "signature")
        for tag, number in [("v1.1.0", 3), ("v1.2.0", 2), ("v0.9.0", 4), ("v1.0.0-beta.1", 4)]:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                self.build(tag, number, latest)
        release = self.build("v1.1.0", 4, latest)
        self.assertEqual(len(ET.parse(release).findall("channel/item")), 1)
        self.assertIsNone(ET.parse(release).find("channel/item/" + s + "channel"))
        before = release.read_bytes()
        with self.assertRaises(FileExistsError):
            self.build("v1.1.0", 4, latest)
        self.assertEqual(release.read_bytes(), before)

    @patch.object(feed, "signed", return_value="signature")
    @patch.object(feed.subprocess, "run")
    def test_reject_mismatched_notes_before_publishing_feed(self, _run, signer):
        stable = self.build("v1.0.0", 1)
        beta = self.build("v1.1.0-beta.1", 2, stable)
        with self.assertRaises(ValueError):
            feed.verify_notes(beta, "v1.0.0", self.notes)
        for change in ("missing", "duplicate", "text", "format"):
            with self.subTest(change=change):
                tree = ET.parse(beta)
                item, _stable = tree.findall("channel/item")
                first, second = item.findall("description")
                if change == "missing":
                    item.remove(first)
                elif change == "duplicate":
                    item.append(second)
                elif change == "text":
                    first.text = "fix: wrong text"
                else:
                    first.set(feed.S + "format", "html")
                path = self.dir / "changed.xml"
                tree.write(path, encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "descriptions"):
                    feed.verify_notes(path, "v1.1.0-beta.1", self.notes)

        def change_text(_key, *args):
            if len(args) == 1:
                path = args[0]
                path.write_bytes(path.read_bytes().replace(b"Fixes", b"Wrong"))
            return "signature"

        signer.side_effect = change_text
        with self.assertRaisesRegex(ValueError, "descriptions"):
            self.build("v1.1.0", 3)
        self.assertFalse((self.dir / "v1.1.0/appcast.xml").exists())

    def test_signer_errors_do_not_echo_input(self):
        with patch.object(feed.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 1, b"bad fixture secret", b"bad fixture secret")) as run:
            with self.assertRaises(ValueError) as raised:
                feed.signed(b"fixture secret", "-p", "test.dmg")
            self.assertNotIn("fixture secret", str(raised.exception))
            self.assertNotIn("fixture secret", str(run.call_args.args))
            self.assertEqual(run.call_args.kwargs["input"], b"fixture secret")

    def ephemeral_key(self):
        self.key = base64.b64encode(os.urandom(32))
        code = """import Foundation
        import CryptoKit
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation:
          Data(base64Encoded: FileHandle.standardInput.readDataToEndOfFile())!)
        print(key.publicKey.rawRepresentation.base64EncodedString())"""
        self.public = subprocess.check_output(["xcrun", "swift", "-e", code], input=self.key).decode().strip()

    @unittest.skipUnless("--probe" in sys.argv, "Requires Sparkle and a macOS GUI session")
    def test_local_check_only(self):
        self.ephemeral_key()
        app = self.dir / "Probe.app" / "Contents"
        binaries = app / "MacOS"
        binaries.mkdir(parents=True)
        frameworks = feed.SIGN_UPDATE.parents[1] / "Sparkle.xcframework/macos-arm64_x86_64"
        swift = ["xcrun", "swiftc", "-parse-as-library", "-D", "SQLPIER_LOCAL",
                 ROOT / "macOS/Application/SoftwareUpdates.swift", ROOT / "tests/LocalUpdateProbe.swift"]
        subprocess.run([*swift, "-o", binaries / "Offline"], check=True)
        subprocess.run([*swift, "-D", "SQLPIER_UPDATES", "-F", frameworks, "-Xlinker", "-rpath",
                        "-Xlinker", frameworks, "-o", binaries / "Probe"], check=True)

        requests = []

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                self.send_response(200 if body else 404)
                self.send_header("Content-Type", "application/xml")
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                pass

        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            local = f"http://127.0.0.1:{server.server_port}"
            with patch.object(feed, "RELEASES", local):
                stable = self.build("v0.9.0", 30)
                beta = self.build("v0.9.1-beta.1", 31)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                for case, expected in [
                    ("offline", "updates.notConfigured updates.setup"),
                    ("manual", "updates.available 0.9.0 updates.manual updates.releases"),
                    ("automatic", "updates.available 0.9.0 updates.manual updates.releases"),
                    ("same", "updates.title updates.noMatch"),
                    ("older", "updates.title updates.noMatch"),
                    ("beta-off", "updates.title updates.noMatch"),
                    ("beta", "updates.available 0.9.1-beta.1 updates.manual updates.releases"),
                    ("tampered", "updates.title updates.checkFailed"),
                    ("other", "updates.title updates.checkFailed"),
                    ("unavailable", "updates.title updates.checkFailed"),
                ]:
                    with self.subTest(case=case):
                        name = "Offline" if case == "offline" else "Probe"
                        identifier = "app.sqlpier.probe.t" + uuid.uuid4().hex
                        home = self.dir / case
                        home.mkdir()
                        info: dict[str, object] = dict(CFBundleIdentifier=identifier, CFBundleName="Probe",
                                    CFBundleExecutable=name, CFBundlePackageType="APPL", LSUIElement=True,
                                    CFBundleVersion={"same": "30", "older": "31"}.get(case, "29"),
                                    CFBundleShortVersionString="0.8.0", SQLPierLocalBuild=True)
                        if case != "offline":
                            info.update(update_settings(self.public))
                            info.update(SUFeedURL=local + "/appcast.xml", SUEnableAutomaticChecks=case == "automatic",
                                        NSAppTransportSecurity=dict(NSAllowsLocalNetworking=True))
                        (app / "Info.plist").write_bytes(plistlib.dumps(info))
                        tree = ET.parse(beta if case.startswith("beta") else stable)
                        if case != "other":
                            bundle, = tree.findall("channel/" + feed.S + "bundleIdentifier")
                            bundle.text = identifier
                        path = home / "appcast.xml"
                        tree.write(path, encoding="utf-8", xml_declaration=True)
                        feed.signed(self.key, path)
                        body = path.read_bytes() if case != "unavailable" else b""
                        if case == "tampered":
                            body = body.replace(b"0.9.0", b"9.9.9")
                        requests.clear()
                        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
                        output = subprocess.check_output([binaries / name, case], env=env, text=True, timeout=12)
                        self.assertEqual(output.strip(), expected)
                        self.assertEqual(requests, [] if case == "offline" else ["/appcast.xml"])
            finally:
                server.shutdown()
                thread.join()

    @unittest.skipUnless("--signed" in sys.argv, "Requires the distribution build")
    def test_real_signatures_and_rejection(self):
        self.ephemeral_key()
        stable = self.build("v1.0.0", 1)
        beta = self.build("v1.1.0-beta.1", 2, stable)
        feed.signed(self.key, "--verify", beta)
        image, = beta.parent.glob("*.dmg")
        enclosure = ET.parse(beta).findall("channel/item/enclosure")[0]
        signature = enclosure.attrib[feed.S + "edSignature"]
        feed.signed(self.key, "--verify", image, signature)
        image.write_bytes(b"modified")
        with self.assertRaises(ValueError):
            feed.signed(self.key, "--verify", image, signature)
        beta.write_bytes(beta.read_bytes().replace(b"1.1.0", b"9.9.9"))
        with self.assertRaisesRegex(ValueError, "verification failed"):
            self.build("v1.1.0", 3, beta)
        self.public = base64.b64encode(os.urandom(32)).decode()
        with self.assertRaises(subprocess.CalledProcessError):
            self.build("v1.1.0", 3)
        self.assertFalse((self.dir / "v1.1.0/appcast.xml").exists())


if __name__ == "__main__":
    unittest.main(argv=[arg for arg in sys.argv if arg not in ("--signed", "--probe")])
