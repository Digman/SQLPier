"""Reject unexpected bundle content, including repository documentation."""
from pathlib import Path
import plistlib
import sys


def verify(app: Path, *, testing: bool = False) -> None:
    base = app / "Contents"
    info = plistlib.loads((base / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != ("app.sqlpier.desktop.uitests" if testing else "app.sqlpier.desktop"):
        raise SystemExit("Mismatched test and release application identifiers")
    files = {"Info.plist", "MacOS/SQLPier", "Helpers/sqlpier", "_CodeSignature/CodeResources"}
    resources = {"AppIcon.icns", "StatusMark.svg", "BrandMark.svg", "component.json", "primitive.json", "semantic.json"}
    for locale in info["CFBundleLocalizations"]:
        resources.update({f"locales/{locale}.json", f"{locale}.lproj/InfoPlist.strings",
                          f"{locale}.lproj/Localizable.strings"})
    files.update("Resources/" + f for f in resources)
    expected = {"Contents/" + f for f in files}
    actual = {p.relative_to(app).as_posix() for p in app.rglob("*") if not p.is_dir() or p.is_symlink()}
    if actual != expected or any(p.is_symlink() for p in app.rglob("*")):
        raise SystemExit(f"Bundle content mismatch. Extra={sorted(actual-expected)} missing={sorted(expected-actual)}")
    directories = {parent.as_posix() for path in expected for parent in Path(path).parents if parent != Path(".")}
    if {p.relative_to(app).as_posix() for p in app.rglob("*") if p.is_dir()} != directories:
        raise SystemExit("Unexpected application directories")
    mark = Path(__file__).resolve().parents[1]/"design-system"/"logo"/"icon-ink.svg"
    if (base/"Resources/BrandMark.svg").read_bytes() != (mark.parent/"icon-light.svg").read_bytes():
        raise SystemExit("Invalid welcome logo")
    if (base/"Resources/StatusMark.svg").read_bytes() != mark.read_bytes():
        raise SystemExit("Menu bar template differs from the supplied brand mark")
    binary = (base / "MacOS/SQLPier").read_bytes()
    if any(b"/Users/" in executable for executable in (binary, (base/"Helpers/sqlpier").read_bytes())):
        raise SystemExit("Local home directory path embedded in executable")
    markers = (b"SQLPIER_TEST_PORT", b"/tmp/sqlpier-lab.", b"SQLPIER_LAYOUT_REVIEW")
    if any(testing != (marker in binary) for marker in markers) or b"SQLPIER_TEST_ENGINE" in binary:
        raise SystemExit("Unexpected test entry points or missing UI test build")
    kind = "instrumented" if testing else "release"
    print(f"Package OK: {len(files)} files, {kind}, no external links or repository documents")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), testing=sys.argv[2:] == ["--ui-tests"])
