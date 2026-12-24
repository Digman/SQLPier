"""Build the app's resource tree and native Apple localization bundles from JSON."""
import json, pathlib, plistlib, shutil, sys
source=pathlib.Path(__file__).resolve().parents[1]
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
identifier="app.sqlpier.desktop.uitests" if sys.argv[2:]==["--ui-tests"] else "app.sqlpier.desktop"
metadata=dict(CFBundleName="SQLPier",CFBundleDisplayName="SQLPier",CFBundleIdentifier=identifier,
              CFBundleExecutable="SQLPier",CFBundleIconFile="AppIcon.icns",CFBundleInfoDictionaryVersion="6.0",
              CFBundlePackageType="APPL",CFBundleShortVersionString="0.5.0",CFBundleVersion="22",
              LSMinimumSystemVersion="13.0",NSHighResolutionCapable=True,NSPrincipalClass="NSApplication",
              CFBundleDevelopmentRegion="en",CFBundleLocalizations=locales)
(app/"Contents/Info.plist").write_bytes(plistlib.dumps(metadata))
