"""Check the feature index, dependencies and verification links."""

import argparse
from collections import Counter
from graphlib import CycleError, TopologicalSorter
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
LIMITS = dict(A=3, B=10, C=8, D=99, E=26, F=6, G=7, H=12, Q=10, R=18)
BASELINE = {f"{group}{i:02}" for group, n in LIMITS.items() for i in range(1, n + 1)}
STATES = {"待办", "进行中", "待验收", "部分", "阻断", "通过"}
RECORD = re.compile(r"^### ([A-Z]\d\d)[ \t]*(?:\n|\Z)(.*?)(?=^#{1,3} |\Z)", re.M | re.S)


def check(text, evidence):
    tasks, errors = {}, []
    for line in text.splitlines():
        if not re.match(r"^\| [A-Z]\d", line):
            continue
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if len(cells) != 6 or not all(cells):
            errors.append("Malformed row " + line[:20])
            continue
        key, _, deps, state, target, note = cells
        if key in tasks or not re.fullmatch("[A-Z][0-9]{2}", key) or state not in STATES:
            errors.append("Bad ID/status " + key)
            continue
        tasks[key] = (state, [] if deps == "-" else deps.split(","), target, note)

    records = {}
    for key, body in RECORD.findall(evidence):
        if key in records:
            errors.append(key + " duplicate evidence")
        records[key] = body.strip()

    graph = {key: deps for key, (_, deps, _, _) in tasks.items()}
    required = BASELINE.union(records, *graph.values())
    errors.extend("Missing " + key for key in sorted(required - tasks.keys()))
    try:
        TopologicalSorter(graph).prepare()
    except CycleError as exc:
        errors.append("Dependency cycle: " + " -> ".join(exc.args[1]))

    for key, (state, deps, target, note) in tasks.items():
        if state != "通过":
            continue
        path = (ROOT / target).resolve()
        if not path.is_relative_to(ROOT) or not path.is_file():
            errors.append(key + " missing implementation")
        if any(dep not in tasks or tasks[dep][0] != "通过" for dep in deps):
            errors.append(key + " unsatisfied prerequisite")
        if len(records.get(key, "")) < 25 or f"(VERIFICATION.md#{key.lower()})" not in note:
            errors.append(key + " missing evidence")
    return tasks, errors


def self_test(plan, records):
    for key in ("B03", "Q10", "D95", "D99", "E25", "E26", "H08", "H12"):
        missing = re.sub(rf"^\| {key} \|.*$", "", plan, flags=re.M)
        without_record = RECORD.sub(lambda m: "" if m[1] == key else m[0], records)
        assert f"Missing {key}" in check(missing, without_record)[1]
    assert "Missing Z97" in check(plan, records + "\n### Z97\n")[1]
    assert "Missing Z96" in check(plan + "\n| Z95 | Test | Z96 | 待办 | src/main.rs | - |", records)[1]
    extra = "\n| Z99 | Test | - | 通过 | src/main.rs | - |"
    assert "Z99 missing evidence" in check(plan + extra, records)[1]
    assert "Bad ID/status Z99" in check(plan + extra + extra, records)[1]
    cycle = "\n| Z98 | Test | Z98 | 待办 | src/main.rs | - |"
    assert any("Dependency cycle" in error for error in check(plan + cycle, records)[1])
    empty = re.sub(r"(?ms)^### D95\n.*?(?=^### )", "### D95\n\n", records)
    assert "D95 missing evidence" in check(plan, empty)[1]
    for ending in ("", "\n"):
        assert "D95 duplicate evidence" in check(plan, records + "\n### D95" + ending)[1]
    print("Missing IDs, duplicates, false passes, dependencies and evidence checks OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    opts = parser.parse_args()
    plan = (ROOT / "docs/PLAN.md").read_text(encoding="utf-8")
    records = (ROOT / "docs/VERIFICATION.md").read_text(encoding="utf-8")
    tasks, errors = check(plan, records)
    if opts.self_test:
        self_test(plan, records)
    states = Counter(task[0] for task in tasks.values())
    print(f"{len(tasks)} checks", dict(states))
    for error in errors:
        print(error, file=sys.stderr)
    if errors:
        return 1
    if opts.strict and states["通过"] != len(tasks):
        print("Pending:", ", ".join(k for k, t in tasks.items() if t[0] != "通过"))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
