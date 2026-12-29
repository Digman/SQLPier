"""用独立的版本和语言样例验证发布门槛，不要求手动构建已有对应发布文案。"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / "scripts")]
from scripts import release_notes as notes

LANGUAGES = {"en": "English", "zh-Hans": "简体中文"}
ENTRY = """## 1.2.0 - 2026-12-29

### zh-Hans

#### 体验优化

- 改善窗口布局。
- 移动窗口时保留大小。

#### 修复

- 支持 < 和 & 字符。

### en

#### Improvements

- Improved the window layout.
- Kept the window size when moving it.

#### Fixes

- Support < and & characters.
"""


class ReleaseNotesTests(unittest.TestCase):
    def test_exact_tag_and_formats(self):
        beta = ENTRY.replace("1.2.0", "1.2.0-beta.1").replace("窗口布局", "测试版布局")
        history = "# Changelog\n\n" + ENTRY + beta + "## 1.1.0 - 2026-12-01\n### en\n"
        markdown, localized = notes.render_notes(history, "v1.2.0", LANGUAGES)
        self.assertEqual(markdown, ENTRY.split("\n\n", 1)[1].replace("### zh-Hans", "### 简体中文")
                         .replace("### en", "### English").replace("<", "&lt;").replace("& ", "&amp; "))
        self.assertEqual(localized["zh-Hans"], "体验优化\n• 改善窗口布局。\n• 移动窗口时保留大小。\n\n修复\n• 支持 < 和 & 字符。")
        self.assertIn("• Support < and & characters.", localized["en"])
        prerelease, _ = notes.render_notes(history, "v1.2.0-beta.1", LANGUAGES)
        self.assertIn("测试版布局", prerelease)
        self.assertNotIn("改善窗口布局", prerelease)
        for text, tag in [(beta, "v1.2.0"), (ENTRY, "v1.2.0-beta.1"), (history, "v1.2.0-beta.10"),
                          (ENTRY + ENTRY, "v1.2.0"), ("", "v1.2.0")]:
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                notes.render_notes(text, tag, LANGUAGES)

    def test_reject_invalid_sections(self):
        for before, after in [
            ("2026-12-29", ""), ("### en", "### zh-Hans"), ("### en", "### fr"),
            ("#### 体验优化", ""), ("#### Fixes", "#### Improvements"),
            ("#### Fixes", "#### Fixes\n#### More"), ("- 改善窗口布局。", ""),
            ("- 改善窗口布局。", "-   "), ("- 改善窗口布局。", "- 移动窗口时保留大小。"),
            ("- 改善窗口布局。", "- fix: 修复工具栏"), ("- 改善窗口布局。", "- feat(ui)!: new tabs"),
            ("- Support < and & characters.", "- CI：run tests"),
        ]:
            with self.subTest(before=before, after=after), self.assertRaises(ValueError):
                notes.render_notes(ENTRY.replace(before, after), "v1.2.0", LANGUAGES)
        for content in [ENTRY.split("### en")[0], ENTRY.split("####")[0],
                        ENTRY.split("###")[0] + "fix: last commit", ENTRY + "#### Empty\n"]:
            with self.subTest(content=content), self.assertRaises(ValueError):
                notes.render_notes(content, "v1.2.0", LANGUAGES)

    def test_bad_heading_does_not_silently_truncate_notes(self):
        for header in ("## 未分类", "## 1.2.0  - 2026-12-29", "## 1.2.0  ", "## 1.2.0 - 2026-13-45"):
            extra = f"{header}\n\n- 不应被忽略的修复。\n"
            for content in (ENTRY + extra, extra + ENTRY):
                with self.subTest(header=header, first=content.startswith(extra)), self.assertRaises(ValueError):
                    notes.render_notes(content, "v1.2.0", LANGUAGES)
        with self.assertRaises(ValueError):
            notes.render_notes(ENTRY.replace("2026-12-29", "2026-02-30"), "v1.2.0", LANGUAGES)

    def test_plain_text_required_for_categories_and_changes(self):
        for text in ("[详情](https://example.invalid/change)", "![图片](image.png)",
                     "[说明][ref]", "https://example.invalid", "<b>修复</b>", "`fix: repair toolbar`",
                     "**fix: repair toolbar**", "_feat: new tabs_", "~~旧功能~~", "- 嵌套列表", "# 标题",
                     "[x] 已完成", "[ ] TODO", "21b3151 fix: 修复工具栏", "f12345a feat(ui): new tabs",
                     "修复\x00窗口", "非法字符\uffff", "*「窗口」*", "*text*", "\u200b", "---"):
            for field in ("体验优化", "改善窗口布局。"):
                with self.subTest(text=text, field=field), self.assertRaisesRegex(ValueError, "plain text"):
                    notes.render_notes(ENTRY.replace(field, text), "v1.2.0", LANGUAGES)
        text = "查询 user_id 和 account_id 时支持 SELECT *、COUNT(*)、COUNT(*) 与 <、>、& 运算符。"
        markdown, localized = notes.render_notes(ENTRY.replace("改善窗口布局。", text), "v1.2.0", LANGUAGES)
        self.assertIn(text, localized["zh-Hans"])
        self.assertIn("&lt;、&gt;、&amp;", markdown)

    def test_sql_wildcards_in_plain_text(self):
        for text in ("修复了 SELECT *、SELECT * FROM 语句的补全。", "Support SELECT *, SELECT * FROM."):
            with self.subTest(text=text):
                markdown, localized = notes.render_notes(ENTRY.replace("改善窗口布局。", text), "v1.2.0", LANGUAGES)
                self.assertIn(text, localized["zh-Hans"])
                self.assertIn(text, markdown)

    def test_missing_changelog_and_new_language(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(notes, "ROOT", Path(folder)):
            root = Path(folder)
            (root / "locales").mkdir()
            for locale, name in LANGUAGES.items():
                (root / f"locales/{locale}.json").write_text(json.dumps({"nativeName": name}), encoding="utf-8")
            with self.assertRaises(FileNotFoundError):
                notes.load_notes("v1.2.0")
            (root / "CHANGELOG.md").write_text(ENTRY, encoding="utf-8")
            self.assertEqual(notes.load_notes("v1.2.0"), notes.render_notes(ENTRY, "v1.2.0", LANGUAGES))
            (root / "locales/ja.json").write_text('{"nativeName": "日本語"}', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "missing languages: ja"):
                notes.load_notes("v1.2.0")

    def test_wrong_package_version_has_no_output(self):
        result = subprocess.run([sys.executable, "-B", ROOT / "scripts/release_notes.py", "v0.0.0-wrong"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("tag must match the app version", result.stderr)


if __name__ == "__main__":
    unittest.main()
