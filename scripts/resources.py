"""Build the app's resource tree and native Apple localization bundles from JSON."""
import json, os, pathlib, plistlib, shutil, subprocess, sys
from check_package import NOTICES, copyright_line, notice_bytes
from sparkle import BUNDLE_ID, update_settings
source=pathlib.Path(__file__).resolve().parents[1]
# Resolve the exact package Cargo used for the bundled helper and MCP server.
manifest = source / "Cargo.toml"
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--manifest-path", str(manifest), "--format-version", "1",
    "--no-deps", "--locked", "--offline",
]))
package, = (p for p in metadata["packages"] if pathlib.Path(p["manifest_path"]).resolve() == manifest)
version = package["version"]
build = package["metadata"]["sqlpier"]["build"]
if type(build) is not int or build < 1:
    raise ValueError("Expected a positive integer for package.metadata.sqlpier.build")

app=pathlib.Path(sys.argv[1])
resources=app/"Contents"/"Resources"
resources.mkdir(parents=True,exist_ok=True)
(resources/"locales").mkdir(exist_ok=True)
locales=[]
for file in sorted((source/"locales").glob("*.json")):
    pack=json.loads(file.read_text())
    lang=pack["locale"]
    locales.append(lang)
    shutil.copy(file,resources/"locales"/file.name)
    path=resources/(lang+".lproj")
    path.mkdir(exist_ok=True)
    (path/"Localizable.strings").write_bytes(plistlib.dumps(pack["strings"],fmt=plistlib.FMT_BINARY))
    (path/"InfoPlist.strings").write_bytes(plistlib.dumps({"CFBundleDisplayName":"SQLPier"},fmt=plistlib.FMT_BINARY))
for name in ("component.json","semantic.json","primitive.json"):
    shutil.copy(source/"design-system"/"tokens"/name,resources/name)
shutil.copyfile(source/"design-system"/"logo"/"icon-ink.svg",resources/"StatusMark.svg")
shutil.copyfile(source/"design-system"/"logo"/"icon-light.svg",resources/"BrandMark.svg")
identifier=BUNDLE_ID + ".uitests" if sys.argv[2:]==["--ui-tests"] else BUNDLE_ID
metadata=dict(CFBundleName="SQLPier",CFBundleDisplayName="SQLPier",CFBundleIdentifier=identifier,
              CFBundleExecutable="SQLPier",CFBundleIconFile="AppIcon.icns",CFBundleInfoDictionaryVersion="6.0",
              CFBundlePackageType="APPL",CFBundleShortVersionString=version,CFBundleVersion=str(build),
              LSMinimumSystemVersion="13.0",NSHighResolutionCapable=True,NSPrincipalClass="NSApplication",
              CFBundleDevelopmentRegion="en",CFBundleLocalizations=locales)
for name, filename in NOTICES.items():
    (resources / filename).write_bytes(notice_bytes(source / name))
metadata["NSHumanReadableCopyright"] = copyright_line()
if "--local" in sys.argv[2:]:
    metadata["SQLPierLocalBuild"] = True
if "--updates" in sys.argv[2:]:
    metadata.update(update_settings(os.environ["SQLPIER_SPARKLE_PUBLIC_KEY"]))
(app/"Contents/Info.plist").write_bytes(plistlib.dumps(metadata))
