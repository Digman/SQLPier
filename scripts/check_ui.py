"""Check shipping brand assets, localization, accessibility hooks and visual fixtures."""
import json
import plistlib
import struct
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

root = Path(__file__).resolve().parents[1]
design = root / "design-system"
manifest = json.loads((design/"manifest.json").read_text())
for part in manifest["tokens"].values():
    assert (design/part).is_file()
tokens = {k:json.loads((design/v).read_text()) for k,v in manifest["tokens"].items()}
dialog = tokens["component"]["dialog"]
spacing = [dialog[k] for k in ("iconGap", "actionGap", "actionInset")]
assert all(x in tokens["primitive"]["space"] for x in spacing)
assert 0 < spacing[0] < spacing[1] < spacing[2]
typography = tokens["component"]["typography"]
scale = [typography[k] for k in ("caption", "body", "noticeTitle", "panelTitle", "pageTitle")]
assert scale == sorted(set(scale)) and set(scale) <= set(tokens["primitive"]["sizes"])
assert dialog["noticeIcon"] == 40 and dialog["noticeWidth"] >= 340

def luminance(key):
    channels = bytes.fromhex(tokens["primitive"][key][1:])
    def linear(v):
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4
    return sum(w * linear(c/255) for w,c in zip([.2126,.7152,.0722],channels))

for theme,roles in tokens["semantic"]["modes"].items():
    for fg,bg in [("text","canvas"),("muted","tabBand"),("accent","surface"),("text","chrome"),
                  ("text","active"),("text","selectedRow"),("text","surface")]:
        low,high=sorted(luminance(roles[k]) for k in (fg,bg))
        assert (high+.05)/(low+.05)>=4.5,(theme,fg,bg)
assets=list(design.rglob("*.svg"))
for svg in assets:
    assert ET.parse(svg).getroot().get("viewBox")
assert len(assets)>=20 and (design/"art"/"SQLPier.png").is_file()
swift = "\n".join(
    f.read_text() for f in (root / "macOS").rglob("*.swift")
    if "UITests" not in f.relative_to(root).parts
)
for requirement in ["setAccessibilityLabel", "NSToolbarDelegate","NSSecureTextField","keyEquivalent","NSOutlineView","NSMenuItemValidation"]:
    assert requirement in swift
print("Brand:",len(assets),"SVGs, light and dark text contrast, design tokens and accessibility hooks OK")
if len(sys.argv)<3:
    print("Pass app and screenshot folder to verify actual resources and window sizes.")
    sys.exit()
app,shots = Path(sys.argv[1]), Path(sys.argv[2])
info=plistlib.loads((app/"Contents/Info.plist").read_bytes())
resources=app/"Contents/Resources"
for name, values in tokens.items():
    assert json.loads((resources/(name+".json")).read_text()) == values, name
assert (resources/info["CFBundleIconFile"]).read_bytes()[:4]==b"icns"
assert set(info["CFBundleLocalizations"])=={f.stem for f in (root/"locales").glob("*.json")}
count=0
for locale in info["CFBundleLocalizations"]:
    strings=json.loads((resources/"locales"/(locale+".json")).read_text())["strings"]
    assert strings==plistlib.loads((resources/(locale+".lproj")/"Localizable.strings").read_bytes())
    if locale not in ("zh-Hans","en"):
        continue
    menu=(shots/(locale+"-menus.txt")).read_text().splitlines()
    status=(shots/(locale+"-status.txt")).read_text()
    assert "SQLPier" in status and info["CFBundleShortVersionString"] in status
    assert (resources/"StatusMark.svg").read_bytes()==(design/"logo/icon-ink.svg").read_bytes()
    for key in ["settings.title","settings.mcp","menu.table","menu.transactions","menu.power","menu.help"]:
        assert any(strings[key] in line for line in menu),key
    for viewport in manifest["viewports"]:
        w,h=viewport["width"],viewport["height"]
        frames=[]
        for mode in ["light","dark"]:
            data=(shots/f"{locale}-{w}-{mode}.png").read_bytes()
            assert data[:8]==b"\x89PNG\r\n\x1a\n"
            size=struct.unpack(">II",data[16:24])
            assert size in [(w,h),(2*w,2*h)],size
            frames.append(data)
            count += 1
        assert frames[0]!=frames[1]
    for window in ["about-light","about-dark","catalog","split","window-light","window-dark","settings-mcp","mcp-review","mcp-dark","settings-0","settings-1","settings-2","connections","settings-keys","keys-dark","structure","inline-column","default-light","default-dark","ddl","connect-mysql","connect-direct","connect-error","connect-mode","connect-advanced","connections-edit","form-light","form-dark","guide","confirm","confirm-dark","confirm-transaction","disconnect","disconnect-dark","fonts","fonts-dark","font-picker","database-search","folders","index","index-mysql","designer","builder","relationships",
                   "active-metadata","types-dark","types-light","data-compare","data-compare-dark","compare-light","compare-dark","compare-ddl","library","library-history","snippets-light","snippets-dark",
                   "table-options","table-options-dark","row-editor","row-editor-dark","row-batch","export","import","import-data","field-json-light","field-json-dark","field-read","field-image","field-hex","large-field","large-hex"]:
        assert (shots/f"{locale}-{window}.png").stat().st_size>2000,window
        count += 1
print(f"Application icon, menu bar, resource parity, runtime menus, {count} visual fixtures OK")
