"""从目标标签对应的更新日志生成 GitHub 正文和各语言的 Sparkle 纯文本。"""
import argparse
from datetime import date
import html
import json
import re
import subprocess
import sys
from pathlib import Path

from package_release import ROOT, release_name, tag_suffix


COMMIT = re.compile(
    r"(?:[0-9a-f]{7,40}\s+)?(?:feat|fix|chore|refactor|perf|build|ci|test|docs|style|revert)"
    r"(?:\([^)]*\))?!?[:：]", re.I,
)
INVALID_XML = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]")

# 只允许生成器添加 Markdown 结构；保留 SELECT *、user_id 和比较运算符等普通文本。
MARKUP = re.compile(
    r"`|\[[^\]]*\]\s*[\[(]|(?:https?://|www\.|mailto:)|</?[a-z][^>]*>|<!--"
    r"|\*\*|\*(?=\S)[^*]+(?<!\s)\*|(?<!\w)_(?=\S).+?_(?!\w)|~(?=\S).+?~"
    r"|^(?:#{1,6}|[-+*>]|[0-9]+[.)]|\[[ x]\])(?:\s|$)", re.I,
)


def plain_text(value: str, tag: str) -> str:
    text = value.strip()
    if (not any(map(str.isalnum, text)) or INVALID_XML.search(value)
            or COMMIT.match(text) or MARKUP.search(text.replace("(*)", "()"))):
        raise ValueError(f"{tag}: use plain text, not Markdown, links or commit subjects")
    return text


def render_notes(changelog: str, tag: str, languages: dict[str, str]) -> tuple[str, dict[str, str]]:
    """只校验目标版本的语言集合，新增语言不要求补译以前的版本。"""
    # 二级标题会终止当前版本。先校验边界，避免把误写的分类当成下一版而漏发。
    body = None
    for section in re.split(r"^## +", changelog, flags=re.MULTILINE)[1:]:
        header, _, content = section.partition("\n")
        version, _, released = header.partition(" - ")
        base = version.partition("-")[0]
        release_name(base, tag_suffix(base, "v" + version))
        if date.fromisoformat(released).isoformat() != released:
            raise ValueError("CHANGELOG.md: expected ## version - YYYY-MM-DD")
        if version == tag[1:]:
            if body is not None:
                raise ValueError(f"CHANGELOG.md: duplicate section for {tag}")
            body = content
    if body is None:
        raise ValueError(f"CHANGELOG.md: missing section for {tag}")

    groups: dict[str, dict[str, list[str]]] = {}
    current = None
    bullets = None
    for line in body.splitlines():
        line = line.rstrip()
        if not line:
            continue
        if line.startswith("### "):
            locale = line[4:]
            if locale not in languages or locale in groups:
                raise ValueError(f"{tag}: unknown or duplicate language: {locale}")
            current = groups[locale] = {}
            bullets = None
        elif line.startswith("#### ") and current is not None:
            title = plain_text(line[5:], tag)
            if title in current:
                raise ValueError(f"{tag}: duplicate category: {title}")
            bullets = current[title] = []
        elif line.startswith("- ") and bullets is not None:
            text = plain_text(line[2:], tag)
            if text in bullets:
                raise ValueError(f"{tag}: duplicate change in the same category")
            bullets.append(text)
        else:
            raise ValueError(f"{tag}: expected ### locale, #### category, or - change")

    if not languages or groups.keys() != languages.keys():
        raise ValueError(f"{tag}: missing languages: {', '.join(sorted(languages.keys() - groups.keys()))}")
    counts = {tuple(map(len, categories.values())) for categories in groups.values()}
    if len(counts) != 1 or any(not row or 0 in row for row in counts):
        raise ValueError(f"{tag}: each language needs matching, non-empty categories and change counts")

    markdown = []
    localized = {}
    for locale, categories in groups.items():
        markdown.append("### " + html.escape(languages[locale], quote=False))
        plain = []
        for title, changes in categories.items():
            markdown.append("#### " + html.escape(title, quote=False) + "\n\n" +
                            "\n".join("- " + html.escape(change, quote=False) for change in changes))
            plain.append(title + "\n" + "\n".join("• " + change for change in changes))
        localized[locale] = "\n\n".join(plain)
    return "\n\n".join(markdown) + "\n", localized


def load_notes(tag: str) -> tuple[str, dict[str, str]]:
    languages = {p.stem: json.loads(p.read_text(encoding="utf-8"))["nativeName"]
                 for p in sorted((ROOT / "locales").glob("*.json"))}
    return render_notes((ROOT / "CHANGELOG.md").read_text(encoding="utf-8"), tag, languages)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    args = parser.parse_args()
    try:
        manifest = ROOT / "Cargo.toml"
        metadata = json.loads(subprocess.check_output([
            "cargo", "metadata", "--manifest-path", str(manifest), "--format-version", "1",
            "--no-deps", "--locked", "--offline",
        ]))
        package, = (p for p in metadata["packages"] if Path(p["manifest_path"]).resolve() == manifest)
        version = package["version"]
        release_name(version, tag_suffix(version, args.tag))
        markdown, _ = load_notes(args.tag)
        sys.stdout.buffer.write(markdown.encode("utf-8"))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
