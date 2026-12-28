"""Offline release tests. --signed additionally exercises the pinned Sparkle tools."""
import base64
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / "scripts")]
from scripts import update_feed as feed
from scripts.sparkle import BUNDLE_ID, update_settings


class FeedTests(unittest.TestCase):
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
        feed.generate(info, image, tag, previous, "Release <notes> & 改进", self.key)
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
        self.assertEqual(items[0].findtext("description"), "Release <notes> & 改进")
        description, = items[0].findall("description")
        self.assertEqual(description.get(s + "format"), "plain-text")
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

    def test_signer_errors_do_not_echo_input(self):
        with patch.object(feed.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 1, b"bad fixture secret", b"bad fixture secret")) as run:
            with self.assertRaises(ValueError) as raised:
                feed.signed(b"fixture secret", "-p", "test.dmg")
            self.assertNotIn("fixture secret", str(raised.exception))
            self.assertNotIn("fixture secret", str(run.call_args.args))
            self.assertEqual(run.call_args.kwargs["input"], b"fixture secret")

    @unittest.skipUnless("--signed" in sys.argv, "Requires the distribution build")
    def test_real_signatures_and_rejection(self):
        self.key = base64.b64encode(os.urandom(32))
        code = """import Foundation
        import CryptoKit
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation:
          Data(base64Encoded: FileHandle.standardInput.readDataToEndOfFile())!)
        print(key.publicKey.rawRepresentation.base64EncodedString())"""
        self.public = subprocess.check_output(["xcrun", "swift", "-e", code], input=self.key).decode().strip()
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
    unittest.main(argv=[arg for arg in sys.argv if arg != "--signed"])
