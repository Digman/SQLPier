"""Exercise macOS release packaging without opening the application."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / "scripts")]
from scripts import package_release as release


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

    def stub_check(self):
        def info(app):
            return plistlib.loads((app / "Contents/Info.plist").read_bytes())

        return mock.patch.object(release, "check_app", side_effect=info)

    def package(self):
        with mock.patch.object(release, "ROOT", self.root), self.stub_check() as check:
            release.package(self.app, self.output, "beta.1")
            self.assertEqual(check.call_count, 2)

    def fixture_bundle(self):
        subprocess.run([sys.executable, "-B", ROOT / "scripts/resources.py", self.app], check=True)
        base = self.app / "Contents"
        for path in ("MacOS/SQLPier", "Helpers/sqlpier", "_CodeSignature/CodeResources", "Resources/AppIcon.icns"):
            (base / path).parent.mkdir(exist_ok=True)
            (base / path).touch()
        return base

    def test_installed_licenses_and_copyright(self):
        base = self.fixture_bundle()
        info = release.verify(self.app)
        copyright = info["NSHumanReadableCopyright"]
        self.assertIn(copyright.replace("©", "Copyright (c)"), (ROOT / "LICENSE").read_text())
        for source, name in [("LICENSE", "LICENSE.txt"), ("THIRD_PARTY_NOTICES.txt", "THIRD_PARTY_NOTICES.txt")]:
            path = base / "Resources" / name
            original = path.read_bytes()
            self.assertEqual(original, (ROOT / source).read_bytes())
            path.unlink()
            with self.assertRaisesRegex(SystemExit, "Bundle content mismatch"):
                release.verify(self.app)
            path.write_bytes(original + b"changed")
            with self.assertRaisesRegex(SystemExit, "Bundled notice differs"):
                release.verify(self.app)
            path.write_bytes(original)
        info["NSHumanReadableCopyright"] = "Missing credit"
        (base / "Info.plist").write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(SystemExit, "Copyright differs"):
            release.verify(self.app)

    def test_rejects_build_paths_in_both_executables_and_debug_sidecars(self):
        base = self.fixture_bundle()
        env = {key: f"/isolated/{key}" for key in ("HOME", "CARGO_HOME", "RUSTUP_HOME", "CARGO_TARGET_DIR",
                                                    "GITHUB_WORKSPACE", "RUNNER_TEMP", "TMPDIR")}
        with mock.patch.dict(os.environ, env):
            for binary in (base / "MacOS/SQLPier", base / "Helpers/sqlpier"):
                for root in ("/Users/fixture", "/private/var/folders/fixture", str(ROOT), *env.values()):
                    with self.subTest(binary=binary.name, source=Path(root).name):
                        binary.write_bytes(b"\x00" + os.fsencode(root) + b"/src/main.rs\x00")
                        with self.assertRaises(SystemExit) as failure:
                            release.verify(self.app)
                        self.assertEqual(str(failure.exception), "Local build path embedded in executable")
                binary.write_bytes(b"./src/main.rs\0/cargo/registry/fixture/src/lib.rs\0/rustc/fixture/library")
            release.verify(self.app)
        for suffix in (".trim-paths.json", ".dSYM"):
            extra = base / "Helpers" / ("sqlpier" + suffix)
            extra.touch()
            with self.assertRaisesRegex(SystemExit, "Bundle content mismatch"):
                release.verify(self.app)
            extra.unlink()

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

    def test_manual_and_tagged_images(self):
        def fake_dmg(temp, inputs, archive, version):
            self.assertEqual(version, "0.5.0")
            self.assertEqual({str(rel) for rel in inputs}, {*release.NOTICES, "SQLPier.app/Contents/Info.plist"})
            self.assertEqual(archive.parent, temp)
            archive.write_bytes(b"verified image")

        cases = [
            (None, "beta.1", "0.5.0-beta.1"),
            ("v0.5.0-beta.1", "", "0.5.0-beta.1"),
            ("v0.5.0", "", "0.5.0"),
        ]
        with mock.patch.object(release, "ROOT", self.root), self.stub_check(), \
                mock.patch.object(release, "make_dmg", side_effect=fake_dmg):
            for tag, suffix, version in cases:
                with self.subTest(tag=tag):
                    output = self.output / (tag or "manual")
                    release.package(self.app, output, suffix, "dmg", tag)
                    image = output / f"SQLPier-{version}-macOS-arm64.dmg"
                    checksum = image.with_suffix(".dmg.sha256")
                    self.assertEqual(set(output.iterdir()), {image, checksum})
                    self.assertEqual(image.read_bytes(), b"verified image")
                    digest = hashlib.sha256(image.read_bytes()).hexdigest()
                    self.assertEqual(checksum.read_text(), f"{digest}  {image.name}\n")
                    with self.assertRaises(FileExistsError):
                        release.package(self.app, output, suffix, "dmg", tag)

    def test_invalid_tags_stop_before_image_creation(self):
        with self.stub_check(), mock.patch.object(release, "make_dmg") as make_dmg:
            for tag in ["v0.5.1", "v0.5.00", "v0.5.0-", "v0.5.0-../x", "0.5.0", "v0.5.0-beta..1"]:
                with self.subTest(tag=tag), self.assertRaises(ValueError):
                    release.package(self.app, self.output, "", "dmg", tag)
            with self.assertRaises(ValueError):
                release.package(self.app, self.output, "other", "dmg", "v0.5.0")
            make_dmg.assert_not_called()
            self.assertEqual(list(self.output.iterdir()), [])

    def test_failed_image_mount_and_readback_cleanup(self):
        for fails_at in ("attach", "verify", "detach", "partly_attached"):
            with self.subTest(fails_at=fails_at):
                temp = self.root / fails_at
                mount = temp / "mount"
                mount.mkdir(parents=True)
                calls = []

                def simulate(args, check):
                    self.assertTrue(check)
                    calls.append(args[1])
                    if args[1] == "attach":
                        self.assertIn("-readonly", args)
                        self.assertIn("-nobrowse", args)
                        if fails_at in ("attach", "partly_attached"):
                            raise OSError("attach")
                    elif args[1] == "detach":
                        self.assertEqual(args[-1], mount)
                        if fails_at == "detach":
                            raise OSError("detach")
                    elif args[1] == "verify" and fails_at == "verify":
                        raise OSError("verify")

                with mock.patch.object(release.subprocess, "run", side_effect=simulate), \
                        mock.patch.object(release.tempfile, "mkdtemp", return_value=mount), \
                        mock.patch.object(Path, "is_mount", return_value=fails_at in ("partly_attached", "detach")), \
                        self.assertRaises(OSError):
                    release.make_dmg(temp, {Path("LICENSE"): self.root / "LICENSE"}, temp / "test.dmg", "0.5.0")
                self.assertEqual("detach" in calls, fails_at in ("partly_attached", "detach"))
                self.assertEqual(mount.exists(), fails_at in ("verify", "detach"))

    def test_bad_volume_contents_trigger_detach(self):
        mount = self.root / "mount"
        mount.mkdir()
        with mock.patch.object(release.subprocess, "run") as call, \
                mock.patch.object(release.tempfile, "mkdtemp", return_value=mount), \
                mock.patch.object(Path, "is_mount", return_value=True), self.assertRaises(ValueError):
            release.make_dmg(self.root, {Path("LICENSE"): self.root / "LICENSE"}, self.root / "test.dmg", "0.5.0")
        self.assertEqual(call.call_args[0][0][1], "detach")
        self.assertFalse(mount.exists())

    def test_version_drift_is_rejected(self):
        (self.root / "SQLPier.app").mkdir()
        info = self.root / "SQLPier.app" / "Contents" / "Info.plist"
        info.parent.mkdir()
        info.write_bytes((self.app / "Contents/Info.plist").read_bytes())
        files = {Path(name): self.root / name for name in release.NOTICES}
        files[Path("SQLPier.app/Contents/Info.plist")] = info
        with self.stub_check(), self.assertRaisesRegex(ValueError, "version changed"):
            release.verify_tree(self.root, files, "0.4.0")

    def test_local_build_cannot_be_distributed(self):
        info = self.app / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.5.0", "SQLPierLocalBuild": True}))
        for kind in ("dmg", "zip"):
            with self.subTest(kind=kind), self.stub_check(), \
                    mock.patch.object(release, "make_" + kind) as pack:
                with self.assertRaisesRegex(ValueError, "local build"):
                    release.package(self.app, self.output, "", kind)
                pack.assert_not_called()
        self.assertEqual(list(self.output.iterdir()), [])

    def test_interrupted_image_is_never_published(self):
        with mock.patch.object(release, "ROOT", self.root), self.stub_check(), \
                mock.patch.object(release, "make_dmg", side_effect=OSError), self.assertRaises(OSError):
            release.package(self.app, self.output, "", "dmg", "v0.5.0")
        self.assertEqual(list(self.output.iterdir()), [])

    def test_invalid_names_and_nested_output(self):
        self.assertEqual(release.release_name("0.5.0", ""), "SQLPier-0.5.0-macOS-arm64")
        for version, suffix in [("../0.5.0", ""), ("0.5.0", "../beta"), ("0.5.0", "rc\n1")]:
            with self.assertRaises(ValueError):
                release.release_name(version, suffix)
        with self.stub_check(), self.assertRaises(ValueError):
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
