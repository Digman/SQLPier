"""Reject unexpected bundle content, including repository documentation."""
import os
from pathlib import Path
import plistlib
import sys
from sparkle import BUNDLE_ID, FRAMEWORK, FRAMEWORK_SHA256, framework_digest, verify_update_settings

ROOT = Path(__file__).resolve().parents[1]
NOTICES = {"LICENSE": "LICENSE.txt", "THIRD_PARTY_NOTICES.txt": "THIRD_PARTY_NOTICES.txt"}


def notice_bytes(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file() or not (data := path.read_bytes()).strip():
        raise ValueError(f"Missing or empty {path.name}")
    return data


def copyright_line() -> str:
    prefix = "Copyright (c) "
    lines = notice_bytes(ROOT / "LICENSE").decode("utf-8").splitlines()
    author, = (line.removeprefix(prefix) for line in lines if line.startswith(prefix))
    return "© " + author


def check_paths(binary: bytes) -> None:
    # Cargo 路径还原不覆盖原生链接器。检查最终字节，错误消息不回显机器路径。
    prefixes = {b"/Users/", b"/var/folders/"}
    roots = [ROOT, Path.home()]
    for key in ("CARGO_HOME", "RUSTUP_HOME", "CARGO_TARGET_DIR", "GITHUB_WORKSPACE", "RUNNER_TEMP", "TMPDIR"):
        if path := os.environ.get(key):
            roots.append(Path(path).absolute())
    for root in roots:
        for path in (root, root.resolve()):
            if path not in (Path("/"), Path("/tmp"), Path("/private/tmp")):
                prefixes.add(os.fsencode(path) + b"/")
    if any(prefix in binary for prefix in prefixes):
        raise SystemExit("Local build path embedded in executable")


def verify(app: Path, *, testing: bool = False, local: bool = False) -> dict:
    base = app / "Contents"
    info = plistlib.loads((base / "Info.plist").read_bytes())
    if info.get("SQLPierLocalBuild", False) is not local or (local and testing):
        raise ValueError("Unexpected local build marker. A local build cannot be distributed.")
    if info.get("CFBundleIdentifier") != (BUNDLE_ID + ".uitests" if testing else BUNDLE_ID):
        raise SystemExit("Mismatched test and release application identifiers")
    files = {"Info.plist", "MacOS/SQLPier", "Helpers/sqlpier", "_CodeSignature/CodeResources"}
    resources = {"AppIcon.icns", "StatusMark.svg", "BrandMark.svg", "component.json", "primitive.json", "semantic.json"}
    resources.update(NOTICES.values())
    for locale in info["CFBundleLocalizations"]:
        resources.update({f"locales/{locale}.json", f"{locale}.lproj/InfoPlist.strings",
                          f"{locale}.lproj/Localizable.strings"})
    files.update("Resources/" + f for f in resources)
    expected = {"Contents/" + f for f in files}
    updates = any(k.startswith("SU") for k in info)
    if updates:
        verify_update_settings(info, local=local)
        expected.add(FRAMEWORK)
    framework = app / FRAMEWORK
    actual, folders = set(), set()
    for path in app.rglob("*"):
        if framework in path.parents:
            continue
        if path.is_symlink():
            raise SystemExit("Unexpected application link")
        group = folders if path.is_dir() and path != framework else actual
        group.add(path.relative_to(app).as_posix())
    if actual != expected:
        raise SystemExit(f"Bundle content mismatch. Extra={sorted(actual-expected)} missing={sorted(expected-actual)}")
    directories = {parent.as_posix() for path in expected for parent in Path(path).parents if parent != Path(".")}
    if folders != directories:
        raise SystemExit("Unexpected application directories")
    if updates and framework_digest(framework) != FRAMEWORK_SHA256:
        raise SystemExit("Sparkle.framework does not match the pinned distribution")
    for name, filename in NOTICES.items():
        if (base / "Resources" / filename).read_bytes() != notice_bytes(ROOT / name):
            raise SystemExit(f"Bundled notice differs from {name}")
    if info.get("NSHumanReadableCopyright") != copyright_line():
        raise SystemExit("Copyright differs from LICENSE")
    mark = ROOT / "design-system" / "logo" / "icon-ink.svg"
    if (base/"Resources/BrandMark.svg").read_bytes() != (mark.parent/"icon-light.svg").read_bytes():
        raise SystemExit("Invalid welcome logo")
    if (base/"Resources/StatusMark.svg").read_bytes() != mark.read_bytes():
        raise SystemExit("Menu bar template differs from the supplied brand mark")
    binary = (base / "MacOS/SQLPier").read_bytes()
    check_paths(binary)
    check_paths((base / "Helpers/sqlpier").read_bytes())
    markers = (b"SQLPIER_TEST_PORT", b"/tmp/sqlpier-lab.", b"SQLPIER_LAYOUT_REVIEW")
    if any(testing != (marker in binary) for marker in markers) or b"SQLPIER_TEST_ENGINE" in binary:
        raise SystemExit("Unexpected test entry points or missing UI test build")
    kind = "instrumented" if testing else "release"
    print(f"Package OK: {kind}, updates={updates}, licenses and resource allowlist verified")
    return info


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--helper":
        check_paths(Path(sys.argv[2]).read_bytes())
        print("Helper OK: no local build paths detected")
        sys.exit(0)
    modes = sys.argv[2:]
    info = verify(Path(sys.argv[1]), testing="--ui-tests" in modes, local="--local" in modes)
    if modes and ("--updates" in modes) != ("SUFeedURL" in info):
        raise SystemExit("Unexpected update mode")
