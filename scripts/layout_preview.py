"""Build a portable, offline preview from the dedicated AppKit layout run."""
import argparse
import json
import plistlib
import struct
from html import escape
from pathlib import Path
from typing import Optional

LANGUAGES = ("zh-Hans", "en")
VIEWS = {
    "workspace": ("查询结果", "Query results"),
    "table": ("表数据", "Table data"),
    "table-sort": ("联合排序", "Multi-column sort"),
    "table-filtered": ("全表筛选", "Filtered table"),
    "table-conditions": ("组合条件", "Filter conditions"),
    "single": ("单页表格", "Single page"),
    "table-field": ("字段查看器", "Field viewer"),
    "start": ("开始使用", "Welcome"),
    "connections": ("连接管理", "Connections"),
    "new": ("新建连接", "New connection"),
    "metadata": ("元数据", "Metadata"),
    "advanced": ("高级选项", "Advanced"),
    "certificate": ("CA 证书", "CA certificate"),
    "sqlite": ("SQLite 连接", "SQLite connection"),
    "sqlite-metadata": ("SQLite 元数据", "SQLite metadata"),
    "error": ("连接失败", "Connection error"),
    "labels": ("图标和文字", "Labeled toolbar"),
    "multi": ("多个会话", "Multiple sessions"),
    "disconnected": ("断线恢复", "Connection lost"),
}
DUAL = {"workspace", "table", "table-sort", "table-filtered", "start", "connections", "labels",
        "new", "metadata", "advanced", "certificate", "sqlite", "sqlite-metadata"}
NIGHT = {"disconnected", "table-field"}
PANELS = {
    "disconnect": (("断开连接", "Disconnect"), 368, 114,
                   {"light": "disconnect", "dark": "disconnect-dark"}),
    "field-read": (("只读字段", "Read-only field"), 862, 492, {"light": "field-read"}),
    "field-edit": (("编辑字段", "Edit field"), 880, 616,
                   {"light": "field-json-light", "dark": "field-json-dark"}),
    "field-large": (("大字段", "Large field"), 862, 492, {"light": "large-field"}),
    "suggestions": (("自动补全", "Completion"), 680, 224, {"light": "suggestions"}),
    "function-hint": (("参数提示", "Signature help"), 680, 224, {"light": "function-hint"}),
    "folded-sql": (("代码折叠", "Folded SQL"), 680, 224, {"light": "folded-sql"}),
    "create-table": (("建表", "Create table"), 940, 525,
                     {"light": "table-direct-light", "dark": "table-direct-dark"}),
    "table-page": (("独立表标签", "Table tab"), 1164, None, {"light": "table-browser-page"}),
    "structure": (("表结构", "Structure"), 1164, None, {"light": "structure"}),
    "default": (("字段默认值", "Column default"), 986, 628,
                {"light": "default-light", "dark": "default-dark"}),
    "column-edit": (("行内改列", "Edit column"), 1164, None, {"light": "inline-column"}),
    "relationships": (("关系图", "Relationships"), 1094, None, {"dark": "relationships"}),
    "builder-preview": (("查询构建器", "Query builder"), 825, 558, {"dark": "query-builder-preview"}),
    "compare": (("结构差异", "Compare structure"), 1164, None,
                {"light": "compare-light", "dark": "compare-dark"}),
    "shortcuts": (("快捷键", "Shortcuts"), 886, 544, {"light": "settings-keys"}),
    "record": (("录制快捷键", "Record shortcut"), 840, 504, {"dark": "keys-dark"}),
}


def collect(source: Path, panels: Optional[Path] = None, grid: Optional[Path] = None):
    files, items = {}, []
    views = {key: (labels, source) for key, labels in VIEWS.items()}
    if grid is not None:
        views = {"edit": (("行内编辑", "Inline editing"), grid), **views}
    if panels is not None:
        views.update({key: (spec[0], panels) for key, spec in PANELS.items()})
    for key, (labels, folder) in views.items():
        widths = [1024, 1440] if key in DUAL else [1120]
        modes = ["light", "dark"] if key in DUAL or key == "edit" else ["dark" if key in NIGHT else "light"]
        panel = PANELS.get(key)
        panel_width = {"table-field": 900, "table-conditions": 568}.get(key)
        if panel:
            panel_width = panel[1]
            widths, modes = [panel_width], list(panel[3])
        items.append([key, labels, widths, modes, panel_width])
        for width in widths:
            for mode in modes:
                for lang in LANGUAGES:
                    name = f"{lang}-layout-{key}-{width}-{mode}.png"
                    path = folder / (f"{lang}-{panel[3][mode]}.png" if panel else name)
                    if path.is_symlink() or not path.is_file():
                        raise ValueError(f"Missing or invalid screenshot {name}")
                    data = path.read_bytes()
                    if data[:8] != b"\x89PNG\r\n\x1a\n" or not data.endswith(b"IEND\xaeB\x60\x82"):
                        raise ValueError(f"Invalid PNG {name}")
                    size = struct.unpack(">II", data[16:24])
                    height = panel[2] if panel else {1024: 680, 1120: 700, 1440: 900}[width]
                    if key == "table-field":
                        if min(size) < 360:
                            raise ValueError(f"Invalid field viewer size {size}")
                    elif key == "table-conditions":
                        if size[0] < 500 or size[1] < 220:
                            raise ValueError(f"Invalid filter panel size {size}")
                    elif height is None:
                        # Embedded pages follow the window split. The divider
                        # can land halfway across a point on Retina displays.
                        if not any(920 * scale <= size[0] <= 1440 * scale
                                   and 580 * scale <= size[1] <= 900 * scale for scale in (1, 2)):
                            raise ValueError(f"Unexpected workspace pane size {size} for {name}")
                    elif size not in [(width, height), (2 * width, 2 * height)]:
                        raise ValueError(f"Unexpected window size {size} for {name}")
                    if mode == "dark" and len(modes) == 2:
                        if data == files[name.replace("-dark.png", "-light.png")].read_bytes():
                            raise ValueError(f"Identical appearances for {name}")
                    files[name] = path
    return files, items


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--panels", type=Path, help="Full AppKit fixture directory from the same build")
    parser.add_argument("--grid", type=Path, help="Isolated grid editing run from the same build")
    args = parser.parse_args()
    app = args.destination / "SQLPier.app"
    version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
    files, items = collect(args.source, args.panels, args.grid)
    page = args.destination / "Preview.html"
    shots = args.destination / "Screenshots"
    if page.exists() or page.is_symlink() or shots.exists() or shots.is_symlink():
        raise SystemExit("A preview already exists. Choose a new output directory.")
    html = TEMPLATE.replace("@VERSION@", escape(version)).replace("@VIEWS@", json.dumps(items))
    shots.mkdir()
    for name, path in files.items():
        with (shots / name).open("xb") as out:
            out.write(path.read_bytes())
    with page.open("x", encoding="utf-8") as out:
        out.write(html)
    print(f"AppKit preview {version} · {len(items)} views · {len(files)} screenshots")


TEMPLATE = """<!doctype html>
<html lang="zh-Hans"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>SQLPier @VERSION@</title>
<style>
:root{--bg:#edf1f6;--ink:#14253d;--hint:#52647c;--line:#d1dbe6;--plate:white;--tint:#365778}
:root.night{--bg:#101929;--ink:#f4f7fc;--hint:#b3c0d4;--line:#364159;--plate:#202b3e;--tint:#b7d6ff;color-scheme:dark}
*{box-sizing:border-box}body{font:13px -apple-system,BlinkMacSystemFont,sans-serif;color:var(--ink);
margin:0 auto;background:var(--bg);max-width:1700px;padding:20px clamp(15px,4vw,58px) 30px}
header,nav,footer,main{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
header{justify-content:space-between}strong{font-size:20px;letter-spacing:-.5px}small,footer{font-size:12px;color:var(--hint)}
small{margin-left:8px}nav{gap:4px;padding:12px 0 17px;border-top:1px solid var(--line);margin-top:14px}
button,select,a{font:inherit;color:inherit}button,select{border:none;border-radius:7px;padding:7px 10px;cursor:pointer}
button{color:var(--hint);background:transparent}button:hover{background:var(--line)}
button[aria-pressed=true],select{background:var(--plate);color:var(--tint);box-shadow:0 1px 3px #081f3917}
button[aria-pressed=true]{font-weight:600}button:focus-visible,select:focus-visible,a:focus-visible{outline:2px solid var(--tint)}
figure{margin:0;text-align:center}img{display:block;max-width:100%;height:auto;margin:0 auto;
border-radius:15px;box-shadow:0 0 0 1px #72839740,0 14px 42px -13px #071a3a33}
footer{justify-content:space-between;margin-top:18px}footer a{color:var(--tint)}select:disabled{opacity:.68;cursor:default}
@media(max-width:800px){body{padding-top:14px}nav{flex-wrap:nowrap;overflow:auto}button{white-space:nowrap}img{border-radius:8px}}
</style>
<header><div><strong>SQLPier</strong><small>@VERSION@ · macOS 27</small></div>
<main><select id="lang" aria-label="语言 / Language"><option>简体中文</option><option>English</option></select>
<select id="mode"></select><select id="size"></select></main></header>
<nav id="tabs"></nav>
<figure><a id="open" target="_blank" rel="noopener"><img id="screen" alt=""></a></figure>
<footer><span id="description"></span><a id="full" target="_blank" rel="noopener"></a></footer>
<script>
const views=@VIEWS@;
const node=id=>document.getElementById(id), lang=node('lang'),mode=node('mode'),size=node('size'),screenImage=node('screen');
let index=Math.max(0,views.findIndex(x=>x[0]===location.hash.slice(1))),night=false,width=1440;
function words(zh,en){return lang.selectedIndex?en:zh}
function options(select,values,current,label){
  select.replaceChildren(...values.map(v=>new Option(label(v),v,false,v===current)));
  select.disabled=values.length<2;
}
function show(){
  const [key,labels,widths,modes,panelWidth]=views[index], title=labels[lang.selectedIndex], language=words('zh-Hans','en');
  document.documentElement.lang=language;
  options(mode,modes,night?'dark':'light',v=>v==='dark'?words('深色','Dark'):words('浅色','Light'));
  options(size,widths,width,v=>panelWidth?words('面板','Panel'):v+' × '+({1024:680,1120:700,1440:900}[v]));
  document.documentElement.classList.toggle('night',mode.value==='dark');
  mode.setAttribute('aria-label',words('外观','Appearance'));
  size.setAttribute('aria-label',words('窗口尺寸','Window size'));
  node('tabs').setAttribute('aria-label',words('选择界面','Choose a view'));
  Array.from(node('tabs').children).forEach((button,i)=>{
    button.textContent=views[i][1][lang.selectedIndex];button.setAttribute('aria-pressed',String(i===index));
  });
  const url='Screenshots/'+language+'-layout-'+key+'-'+size.value+'-'+mode.value+'.png';
  node('open').href=node('full').href=screenImage.src=url;
  screenImage.alt=title;screenImage.style.width=(panelWidth||size.value)+'px';
  node('description').textContent=title+' · '+words('本地示例数据','Local sample data');
  node('full').textContent=words('查看原图 ↗','Open full image ↗');
}
views.forEach(([key],i)=>{
  const button=document.createElement('button');
  button.onclick=()=>{index=i;location.hash=key;show()};
  node('tabs').append(button);
});
window.onhashchange=()=>{index=Math.max(0,views.findIndex(x=>x[0]===location.hash.slice(1)));show()};
lang.onchange=show;
mode.onchange=()=>{night=mode.value==='dark';show()};
size.onchange=()=>{width=Number(size.value);show()};
show();
</script></html>
"""


if __name__ == "__main__":
    main()
