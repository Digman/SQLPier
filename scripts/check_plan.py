"""Validate coverage and evidence, independently of build and behavior tests."""
import argparse
from collections import Counter
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
BASELINE = {f"{g}{i:02}" for g,n in zip("ABCDEFG",(3,9,6,78,24,6,5)) for i in range(1,n+1)}
STATES = {"待办", "进行中", "待验收", "部分", "阻断", "通过"}
def check(text, evidence):
    tasks, errors = {}, []
    for line in text.splitlines():
        if not re.match(r"^\| [A-Z]\d",line):
            continue
        cells = [c.strip() for c in line.strip("|").split("|")]
        if len(cells)!=6 or any(not c for c in cells):
            errors.append("Malformed row "+line[:20])
            continue
        key,description,deps,state,target,note=cells
        if key in tasks or not re.fullmatch("[A-Z][0-9]{2}",key) or state not in STATES:
            errors.append("Bad ID/status "+key)
        tasks[key]=(state,[] if deps=="-" else deps.split(","),target,note)
    errors += ["Missing "+k for k in sorted(BASELINE-tasks.keys())]
    def visit(k,path):
        if k not in tasks or k in path:
            errors.append("Invalid dependency "+str(path+[k]))
            return
        for dep in tasks[k][1]:
            visit(dep,path+[k])
    for k,(state,deps,target,note) in tasks.items():
        visit(k,[])
        if state!="通过":
            continue
        if not (ROOT/target).is_file() or not (ROOT/target).resolve().is_relative_to(ROOT):
            errors.append(k+" missing implementation")
        if any(tasks.get(dep,("",))[0]!="通过" for dep in deps):
            errors.append(k+" unsatisfied prerequisite")
        record=re.search(r"(?ms)^### "+k+r"\s*\n(.+?)(?=^### |\Z)",evidence)
        if not record or len(record.group(1).strip())<25 or "VERIFICATION.md#"+k.lower() not in note:
            errors.append(k+" missing evidence")
    return tasks,errors

def main():
    ap=argparse.ArgumentParser()
    ap.add_argument("--strict",action="store_true")
    ap.add_argument("--self-test",action="store_true")
    opts=ap.parse_args()
    plan=(ROOT/"docs/PLAN.md").read_text()
    records=(ROOT/"docs/VERIFICATION.md").read_text()
    tasks,errors=check(plan,records)
    if opts.self_test:
        assert check(plan.replace("| B03 |","| REMOVED |",1),records)[1]
        assert check(plan+"\n| Z99 | Fake | - | 通过 | src/main.rs | no |\n",records)[1]
        assert check(plan+"\n| Z98 | Test | Z98 | 待办 | src/main.rs | no |\n",records)[1]
        print("Missing requirement, false pass, cycle detection OK")
    print(len(tasks),"tasks",dict(Counter(t[0] for t in tasks.values())))
    for group in sorted({k[0] for k in tasks}):
        print(" ".join(k+"="+s[0] for k,s in tasks.items() if k[0]==group))
    for err in errors:
        print(err,file=sys.stderr)
    return 1 if errors else 2 if opts.strict and any(t[0]!="通过" for t in tasks.values()) else 0
if __name__=="__main__":
    sys.exit(main())
