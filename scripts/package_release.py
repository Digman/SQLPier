"""Package a verified macOS app and its licenses, then check the extracted bundle."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile

from check_package import verify

ROOT = Path(__file__).resolve().parents[1]
NOTICES = ("LICENSE", "THIRD_PARTY_NOTICES.txt")


def check_app(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError("Expected a local application directory")
    verify(app)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    for executable in ("MacOS/SQLPier", "Helpers/sqlpier"):
        binary = app / "Contents" / executable
        arch = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).strip()
        if arch != "arm64" or not os.access(binary, os.X_OK):
            raise ValueError(f"{executable} must be an executable for Apple silicon")


def release_name(version, prerelease):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a three-part application version")
    if prerelease:
        if not re.fullmatch(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*", prerelease):
            raise ValueError("Invalid prerelease identifier")
        version += "-" + prerelease
    return f"SQLPier-{version}-macOS-arm64"


def publish(archive, checksum, output):
    """Publish without replacing existing files, including on concurrent runs."""
    target = output / archive.name
    os.link(archive, target)
    try:
        os.link(checksum, output / checksum.name)
    except OSError:
        try:
            if os.path.samestat(target.lstat(), archive.stat()):
                target.unlink()
        except FileNotFoundError:
            pass
        raise


def verify_tree(folder, inputs, version):
    actual = {p.relative_to(folder) for p in (folder / "SQLPier.app").rglob("*") if p.is_file()}
    actual.update(Path(p) for p in NOTICES if (folder / p).is_file())
    if actual != inputs.keys():
        raise ValueError("Archive file list does not match the distribution")
    for rel, source in inputs.items():
        if (folder / rel).is_symlink() or source.read_bytes() != (folder / rel).read_bytes():
            raise ValueError(f"Archive content differs at {rel}")
    app = folder / "SQLPier.app"
    if plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"] != version:
        raise ValueError("Application version changed during packaging")
    check_app(app)


def make_dmg(temp, inputs, archive, version):
    """Create a read-only drag-install image and verify a private mount."""
    stage = temp / "contents"
    for rel, source in inputs.items():
        dest = stage / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest)
        shutil.copymode(source, dest)
    (stage / "Applications").symlink_to("/Applications")
    subprocess.run(["hdiutil", "create", "-quiet", "-fs", "HFS+", "-format", "UDZO",
                    "-volname", "SQLPier", "-srcfolder", stage, archive], check=True)
    subprocess.run(["hdiutil", "verify", "-quiet", archive], check=True)
    # Keep the mount separate from the packaging temp tree. Never recursively
    # clean a mount point after an interrupted attach or a failed detach.
    mount = Path(tempfile.mkdtemp(prefix="sqlpier-check-"))
    try:
        subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse",
                        "-noautoopen", "-mountpoint", mount, archive], check=True)
        entries = {p.name for p in mount.iterdir() if not p.name.startswith(".")}
        if entries != {"SQLPier.app", "Applications", *NOTICES}:
            raise ValueError("Unexpected volume contents")
        if os.readlink(mount / "Applications") != "/Applications":
            raise ValueError("Invalid Applications shortcut")
        verify_tree(mount, inputs, version)
    finally:
        if mount.is_mount():
            subprocess.run(["hdiutil", "detach", "-quiet", mount], check=True)
        if mount.exists():
            mount.rmdir()


def make_zip(temp, inputs, archive, name, version):
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as bundle:
        for rel, source in sorted(inputs.items()):
            bundle.write(source, str(Path(name) / rel))
    unpacked = temp / "unpacked"
    subprocess.run(["ditto", "-x", "-k", "--norsrc", archive, unpacked], check=True)
    if any(p.is_symlink() for p in unpacked.rglob("*")):
        raise ValueError("Archive has symbolic links")
    folder = unpacked / name
    extracted = {p.relative_to(folder) for p in folder.rglob("*") if p.is_file()}
    if extracted != inputs.keys():
        raise ValueError("Archive file list does not match the distribution")
    verify_tree(folder, inputs, version)


def package(app, output, prerelease, kind="zip", tag=None):
    check_app(app)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("SQLPierLocalBuild"):
        raise ValueError("Cannot distribute a local build. Rebuild without --local.")
    version = info["CFBundleShortVersionString"]
    if kind not in ("zip", "dmg"):
        raise ValueError("Choose zip or dmg")
    if tag is not None:
        if prerelease or not (tag == f"v{version}" or tag.startswith(f"v{version}-")):
            raise ValueError("The tag must match the app version and replaces --prerelease")
        prerelease = tag[len(version) + 2:]
        if tag.endswith("-") and not prerelease:
            raise ValueError("Missing prerelease name")
    name = release_name(version, prerelease)
    if output.resolve().is_relative_to(app.resolve()):
        raise ValueError("The output directory must be outside the app")

    inputs = {Path("SQLPier.app") / p.relative_to(app): p for p in app.rglob("*") if p.is_file()}
    for notice in NOTICES:
        path = ROOT / notice
        if path.is_symlink() or not path.is_file() or not path.read_bytes().strip():
            raise ValueError(f"Missing or empty {notice}")
        inputs[Path(notice)] = path

    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output, prefix=".sqlpier-") as work:
        temp = Path(work)
        archive = temp / (name + "." + kind)
        checksum = temp / (archive.name + ".sha256")
        for path in (archive, checksum):
            if os.path.lexists(output / path.name):
                raise FileExistsError(f"Refusing to replace {output / path.name}")

        if kind == "dmg":
            make_dmg(temp, inputs, archive, version)
        else:
            make_zip(temp, inputs, archive, name, version)
        sha = hashlib.sha256(archive.read_bytes()).hexdigest()
        checksum.write_text(f"{sha}  {archive.name}\n", encoding="ascii")
        publish(archive, checksum, output)
        print(f"{sha}  {output / archive.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--output", type=Path, default=Path("dist"))
    parser.add_argument("--prerelease", default="", help="Version suffix, e.g. beta.1")
    parser.add_argument("--format", choices=["zip", "dmg"], default="zip")
    parser.add_argument("--tag", help="Validate the application version against vX.Y.Z[-suffix]")
    args = parser.parse_args()
    try:
        package(args.app, args.output, args.prerelease, args.format, args.tag)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Packaging failed: {error}\n")
