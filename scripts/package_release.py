"""Package a verified macOS app and its licenses, then check the extracted bundle."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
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


def package(app, output, prerelease):
    check_app(app)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    name = release_name(info["CFBundleShortVersionString"], prerelease)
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
        archive = temp / (name + ".zip")
        checksum = temp / (archive.name + ".sha256")
        for path in (archive, checksum):
            if os.path.lexists(output / path.name):
                raise FileExistsError(f"Refusing to replace {output / path.name}")

        with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED) as bundle:
            for rel, source in sorted(inputs.items()):
                bundle.write(source, str(Path(name) / rel))

        unpacked = temp / "unpacked"
        subprocess.run(["ditto", "-x", "-k", "--norsrc", archive, unpacked], check=True)
        folder = unpacked / name
        extracted = {p.relative_to(folder) for p in folder.rglob("*") if p.is_file()}
        if extracted != inputs.keys() or any(p.is_symlink() for p in unpacked.rglob("*")):
            raise ValueError("Archive file list does not match the distribution")
        for rel, source in inputs.items():
            if source.read_bytes() != (folder / rel).read_bytes():
                raise ValueError(f"Archive content differs at {rel}")
        check_app(folder / "SQLPier.app")
        sha = hashlib.sha256(archive.read_bytes()).hexdigest()
        checksum.write_text(f"{sha}  {archive.name}\n", encoding="ascii")
        publish(archive, checksum, output)
        print(f"{sha}  {output / archive.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--output", type=Path, default=Path("dist"))
    parser.add_argument("--prerelease", default="", help="Version suffix, e.g. beta.1")
    args = parser.parse_args()
    try:
        package(args.app, args.output, args.prerelease)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Packaging failed: {error}\n")
