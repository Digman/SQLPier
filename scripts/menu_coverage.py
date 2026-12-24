"""Check documented SQLPier menu paths and defaults against bilingual UI snapshots."""
import argparse
from pathlib import Path

GUIDE = Path(__file__).resolve().parents[1] / "docs" / "MENUS.md"
HEADERS = {
    "| 中文路径 | English path | 默认快捷键 |": "menus",
    "| 位置 | 中文命令 | English command |": "contexts",
}
LANGUAGES = ("zh-Hans", "en")


def documented(text):
    """Read only the static command tables. Never publish lines from a live capture."""
    entries = {"menus": [], "contexts": []}
    section = None
    for line_no, line in enumerate(text.splitlines(), 1):
        if not line.startswith("|"):
            section = None
            continue
        if line in HEADERS:
            section = HEADERS[line]
            continue
        if line == "| --- | --- | --- |":
            continue
        cells = [cell.strip() for cell in line[1:-1].split("|")]
        if not section or not line.endswith("|") or len(cells) != 3 or not all(cells):
            raise ValueError(f"Invalid guide table at line {line_no}")
        if section == "menus":
            zh, en, shortcut = cells
            if any(" › " not in path for path in (zh, en)):
                raise ValueError(f"Expected full menu paths at line {line_no}")
            entry = (zh, en, "" if shortcut == "—" else shortcut)
        else:
            _, zh, en = cells
            entry = (zh, en, None)
        entries[section].append((line_no, entry))
    for kind, rows in entries.items():
        if not rows:
            raise ValueError(f"Missing {kind} table")
        for index, locale in enumerate(LANGUAGES):
            if len({entry[index] for _, entry in rows}) != len(rows):
                raise ValueError(f"Duplicate {locale} command in {kind}")
    return entries


def check(rows, locale, snapshot):
    # AppKit may add system items, window names and selected values. They are
    # outside the guide. Diagnostics identify the guide row, never the raw value.
    paths = {}
    for line in snapshot.splitlines():
        shortcut, tab, path = line.partition("\t")
        if tab and path:
            paths.setdefault(path, set()).add(shortcut)
    errors = []
    for line_no, entry in rows:
        path = entry[LANGUAGES.index(locale)]
        expected = entry[2]
        if path not in paths:
            errors.append(f"{locale}: missing command at MENUS.md:{line_no}")
        elif expected is not None and paths[path] != {expected}:
            errors.append(f"{locale}: shortcut mismatch at MENUS.md:{line_no}")
    return errors


def self_test():
    rows = [(1, ("查询 › 运行全部", "Query › Run all", "⇧⌘R"))]
    assert not check(rows, "zh-Hans", "⇧⌘R\t查询 › 运行全部")
    assert not check(rows, "en", "\tSystem\n⇧⌘R\tQuery › Run all")
    assert check(rows, "en", "⇧⌘R\tOther › Run all")
    assert check(rows, "en", "⌘R\tQuery › Run all")
    assert check(rows, "en", "⇧⌘R\tQuery › Run all\n⌘R\tQuery › Run all")
    assert check([(2, ("一", "One", ""))], "en", "⌘A\tOne")
    assert not check([(3, ("二", "Two", None))], "en", "\tTwo")
    assert check([(3, ("二", "Two", None))], "en", "Two")
    print("Menu paths, shortcut changes, ambiguous bindings and context checks OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?", help="Output of scripts/visual.sh")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.directory is None and not args.self_test:
        parser.error("Specify a snapshot directory or --self-test")
    try:
        entries = documented(GUIDE.read_text(encoding="utf-8"))
        if args.self_test:
            self_test()
        if args.directory is None:
            return
        errors = []
        for kind, rows in entries.items():
            for locale in LANGUAGES:
                file = args.directory / f"{locale}-{kind}.txt"
                errors.extend(check(rows, locale, file.read_text(encoding="utf-8")))
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    if errors:
        parser.error("\n".join(errors))
    print(f"zh-Hans and en: {len(entries['menus'])} main paths and "
          f"{len(entries['contexts'])} context commands OK")


if __name__ == "__main__":
    main()
