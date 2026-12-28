"""Package a verified macOS app and its licenses, then check the extracted bundle."""
import argparse
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile

from check_package import verify

ROOT = Path(__file__).resolve().parents[1]
NOTICES = ("LICENSE", "THIRD_PARTY_NOTICES.txt")


def check_app(app):
    if app.is_symlink() or not app.is_dir():
        raise ValueError("Expected a local application directory")
    info = verify(app)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    for executable in ("MacOS/SQLPier", "Helpers/sqlpier"):
        binary = app / "Contents" / executable
        arch = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).strip()
        if arch != "arm64" or not os.access(binary, os.X_OK):
            raise ValueError(f"{executable} must be an executable for Apple silicon")
    return info


def release_name(version, prerelease):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a three-part application version")
    if prerelease:
        if not re.fullmatch(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*", prerelease):
            raise ValueError("Invalid prerelease identifier")
        version += "-" + prerelease
    return f"SQLPier-{version}-macOS-arm64"


def tag_suffix(version, tag):
    if tag == f"v{version}":
        return ""
    prefix = f"v{version}-"
    if not tag.startswith(prefix) or tag == prefix:
        raise ValueError("The tag must match the app version")
    return tag[len(prefix):]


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


def bundle_files(app):
    # Keep framework aliases as links. check_app validates the complete tree before packing.
    return {Path("SQLPier.app") / p.relative_to(app): p
            for p in app.rglob("*") if p.is_symlink() or p.is_file()}


def verify_tree(folder, inputs, version):
    actual = set(bundle_files(folder / "SQLPier.app"))
    actual.update(Path(p) for p in NOTICES if (folder / p).is_file())
    if actual != inputs.keys():
        raise ValueError("Archive file list does not match the distribution")
    for rel, source in inputs.items():
        target = folder / rel
        if source.is_symlink() or target.is_symlink():
            if not (source.is_symlink() and target.is_symlink() and os.readlink(source) == os.readlink(target)):
                raise ValueError(f"Archive link differs at {rel}")
        elif source.read_bytes() != target.read_bytes():
            raise ValueError(f"Archive content differs at {rel}")
    if check_app(folder / "SQLPier.app")["CFBundleShortVersionString"] != version:
        raise ValueError("Application version changed during packaging")


def make_dmg(temp, inputs, archive, version):
    """Create a read-only drag-install image and verify a private mount."""
    stage = temp / "contents"
    for rel, source in inputs.items():
        dest = stage / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(source, dest, follow_symlinks=False)
    (stage / "Applications").symlink_to("/Applications")
    subprocess.run(["hdiutil", "create", "-quiet", "-fs", "HFS+", "-format", "UDZO",
                    "-volname", "SQLPier", "-srcfolder", stage, archive], check=True)
    with mounted_image(archive) as mount:
        verify_tree(mount, inputs, version)


@contextmanager
def mounted_image(archive):
    """Mount a distribution read-only. Leave a failed detach visible for manual recovery."""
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
        yield mount
    finally:
        if mount.is_mount():
            subprocess.run(["hdiutil", "detach", "-quiet", mount], check=True)
        if mount.exists():
            mount.rmdir()


def make_zip(temp, inputs, archive, name, version):
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as bundle:
        for rel, source in sorted(inputs.items()):
            path = str(Path(name) / rel)
            if source.is_symlink():
                entry = zipfile.ZipInfo(path)
                entry.external_attr = (stat.S_IFLNK | 0o755) << 16
                bundle.writestr(entry, os.readlink(source))
            else:
                bundle.write(source, path)
    unpacked = temp / "unpacked"
    subprocess.run(["ditto", "-x", "-k", "--norsrc", archive, unpacked], check=True)
    folder = unpacked / name
    extracted = {p.relative_to(folder) for p in folder.rglob("*") if p.is_symlink() or p.is_file()}
    if set(unpacked.iterdir()) != {folder} or folder.is_symlink() or extracted != inputs.keys():
        raise ValueError("Archive file list does not match the distribution")
    verify_tree(folder, inputs, version)


def package(app, output, prerelease, kind="zip", tag=None):
    info = check_app(app)
    if info.get("SQLPierLocalBuild"):
        raise ValueError("Cannot distribute a local build. Rebuild without --local.")
    version = info["CFBundleShortVersionString"]
    if kind not in ("zip", "dmg"):
        raise ValueError("Choose zip or dmg")
    if tag is not None:
        if prerelease:
            raise ValueError("The tag replaces --prerelease")
        prerelease = tag_suffix(version, tag)
    name = release_name(version, prerelease)
    if output.resolve().is_relative_to(app.resolve()):
        raise ValueError("The output directory must be outside the app")

    inputs = bundle_files(app)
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
