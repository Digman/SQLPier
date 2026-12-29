"""Check files visible to Git before a commit. Never stage or publish files."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
REQUIRED = {
    ".gitignore", "Cargo.toml", "Cargo.lock", "src/main.rs", "Package.swift",
    "macOS/main.swift", "locales/en.json", "locales/zh-Hans.json",
    "README.md", "README.en.md", "docs/connections.example.json",
    "THIRD_PARTY_NOTICES.txt", "docs/DEPENDENCIES.md",
    "scripts/check_batch.sh", "scripts/build.sh", "scripts/sdk.sh", "scripts/check_package.py",
    "tests/ssh/go.mod", "tests/ssh/go.sum",
}
LINK = re.compile(r'\]\(([^()\s]+)\)|<(?:img|source)\b[^>]*?\b(?:src|srcset)="([^"]+)"')


def git_files(*flags):
    output = subprocess.check_output(
        ["git", "--no-optional-locks", "ls-files", "-z", "--exclude-standard", *flags],
        cwd=ROOT,
    )
    return {os.fsdecode(name) for name in output.split(b"\0") if name}


def check_docs(files):
    docs = {f: (ROOT / f).read_text(encoding="utf-8") for f in files if f.endswith(".md")}
    anchors = {}
    for name, body in docs.items():
        if body.count("```") % 2:
            raise ValueError(f"{name}: unclosed code block")
        headings = re.findall(r"^#{1,6} (.+)$", body, re.MULTILINE)
        anchors[name] = {re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings}
    links = 0
    for name, body in sorted(docs.items()):
        for number, line in enumerate(body.splitlines(), 1):
            for markdown, image in LINK.findall(line):
                url = urlsplit(markdown or image)
                if url.scheme in ("https", "http", "mailto"):
                    continue
                path = os.path.normpath(Path(name).parent / unquote(url.path)) if url.path else name
                if (url.scheme or url.netloc or path not in files
                        or (url.fragment and unquote(url.fragment) not in anchors.get(path, set()))):
                    raise ValueError(f"{name}:{number}: unresolved local link")
                links += 1
    inventory = docs["docs/DEPENDENCIES.md"]
    packages = re.findall(r"^\| \[([^\]]+)\]\(https://crates\.io/[^)]+\) \| (\S+) \|", inventory, re.M)
    notices = (ROOT / "THIRD_PARTY_NOTICES.txt").read_text(encoding="utf-8")
    included = set(re.findall(r"^Rust: (\S+) (\S+) \(", notices, re.M))
    if not packages or len(set(packages)) != len(packages) or set(packages) != included:
        raise ValueError("Reconcile the Rust package list with THIRD_PARTY_NOTICES.txt")
    print(f"{len(docs)} Markdown files, {links} local links, {len(included)} Rust package notices")


def check_files():
    files = git_files("--cached", "--others") - git_files("--deleted")
    if REQUIRED - files:
        raise ValueError("Missing source files: " + ", ".join(sorted(REQUIRED - files)))
    if git_files("--cached", "--ignored"):
        raise ValueError("Tracked files match ignore rules. Review git ls-files -ci --exclude-standard")
    if len({f.casefold() for f in files}) != len(files):
        raise ValueError("File names differ only by case")
    for name in sorted(files):
        path = ROOT / name
        if not path.is_file() or path.resolve() != path:
            raise ValueError(f"Missing or non-regular file: {name!r}")
    check_docs(files)
    print(f"{len(files)} working tree files visible to Git", flush=True)
    return files


def verify(files):
    scanner = shutil.which("gitleaks")
    if not scanner:
        raise ValueError("Install Gitleaks to run --verify")
    env = os.environ.copy()
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "CARGO_TARGET_DIR", "CARGO_BUILD_TARGET_DIR"):
        env.pop(key, None)
    with tempfile.TemporaryDirectory(prefix="sqlpier-source-") as folder:
        root = Path(folder)
        for name in sorted(files):
            dest = root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / name, dest)
        subprocess.run([scanner, "dir", ".", "--redact=100", "--ignore-gitleaks-allow"], cwd=root, env=env, check=True)
        subprocess.run(["bash", "scripts/check_batch.sh"], cwd=root, env=env, check=True)
        subprocess.run(["bash", "scripts/build.sh", "dist/SQLPier.app"], cwd=root, env=env, check=True)
        subprocess.run([sys.executable, "scripts/check_package.py", "dist/SQLPier.app"], cwd=root, env=env, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", action="store_true", help="Scan, test and build a disposable copy on macOS")
    args = parser.parse_args()
    try:
        files = check_files()
        if args.verify:
            verify(files)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Source check failed: {exc}")


if __name__ == "__main__":
    main()
