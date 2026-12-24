"""Exercise macOS release packaging without opening the application."""
import hashlib
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import package_release as release


class PackageReleaseTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.output = self.root / "dist"
        self.output.mkdir()
        self.app = self.root / "Test.app"
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_bytes(
            plistlib.dumps({"CFBundleShortVersionString": "0.5.0"})
        )
        for name in release.NOTICES:
            (self.root / name).write_text("Fixture " + name)
        self.name = "SQLPier-0.5.0-beta.1-macOS-arm64"
        self.archive = self.output / (self.name + ".zip")
        self.checksum = self.output / (self.archive.name + ".sha256")

    def package(self):
        with mock.patch.object(release, "ROOT", self.root), mock.patch.object(release, "check_app") as check:
            release.package(self.app, self.output, "beta.1")
            self.assertEqual(check.call_count, 2)

    def test_contents_and_checksum(self):
        self.package()
        with zipfile.ZipFile(self.archive) as bundle:
            self.assertEqual(
                set(bundle.namelist()),
                {self.name + "/" + path for path in (*release.NOTICES, "SQLPier.app/Contents/Info.plist")},
            )
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.assertEqual(self.checksum.read_text(), f"{digest}  {self.archive.name}\n")
        self.assertEqual(set(self.output.iterdir()), {self.archive, self.checksum})

    def test_invalid_names_and_nested_output(self):
        self.assertEqual(release.release_name("0.5.0", ""), "SQLPier-0.5.0-macOS-arm64")
        for version, suffix in [("../0.5.0", ""), ("0.5.0", "../beta"), ("0.5.0", "rc\n1")]:
            with self.assertRaises(ValueError):
                release.release_name(version, suffix)
        with mock.patch.object(release, "check_app"), self.assertRaises(ValueError):
            release.package(self.app, self.app / "output", "beta.1")
        self.assertFalse((self.app / "output").exists())

    def test_rejects_links_and_empty_notices(self):
        link = self.root / "Nested.app"
        link.symlink_to(self.app)
        with self.assertRaises(ValueError):
            release.check_app(link)
        for name in release.NOTICES:
            path = self.root / name
            path.write_bytes(b"")
            with self.assertRaises(ValueError):
                self.package()
            path.write_text("Restored fixture")
        self.assertEqual(list(self.output.iterdir()), [])

    def test_existing_output_is_not_replaced(self):
        self.checksum.symlink_to(self.root / "absent")
        with self.assertRaises(FileExistsError):
            self.package()
        self.assertTrue(self.checksum.is_symlink())
        self.assertFalse(self.archive.exists())
        self.checksum.unlink()
        self.archive.write_bytes(b"original")
        with self.assertRaises(FileExistsError):
            self.package()
        self.assertEqual(self.archive.read_bytes(), b"original")

    def test_partial_publish_rolls_back_own_file(self):
        archive = self.root / self.archive.name
        checksum = self.root / self.checksum.name
        archive.write_text("archive")
        checksum.write_text("checksum")
        self.checksum.write_text("existing")
        with self.assertRaises(FileExistsError):
            release.publish(archive, checksum, self.output)
        self.assertFalse(self.archive.exists())
        self.assertEqual(self.checksum.read_text(), "existing")

    def test_replaced_destination_survives_rollback(self):
        archive = self.root / self.archive.name
        archive.write_text("archive")
        link = os.link

        def inject_failure(src, dst):
            if dst == self.archive:
                return link(src, dst)
            self.archive.unlink()
            self.archive.write_text("replacement")
            raise FileExistsError

        with mock.patch.object(release.os, "link", side_effect=inject_failure), self.assertRaises(FileExistsError):
            release.publish(archive, self.root / self.checksum.name, self.output)
        self.assertEqual(self.archive.read_text(), "replacement")


if __name__ == "__main__":
    unittest.main()
