"""Reject incomplete translations, duplicate keys and incompatible placeholders."""
import json, re, sys
from collections import Counter
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
def unique(items):
    d={}
    for k,v in items:
        if k in d:raise ValueError(f"Duplicate key {k}")
        d[k]=v
    return d
def load(p):
    data=json.loads(p.read_text(),object_pairs_hook=unique)
    if not (re.fullmatch(r"[a-z]{2,3}(?:-[a-zA-Z0-9]{2,8})*",p.stem) and data["locale"]==p.stem and data["nativeName"].strip() and set(data)=={"locale","nativeName","strings"}):
        raise ValueError(f"Invalid metadata {p}")
    return data["strings"]
def check(d,base):
    if d.keys()!=base.keys():raise ValueError(str(d.keys() ^ base.keys()))
    for k,s in d.items():
        if not isinstance(s,str) or not s.strip(): raise ValueError("Empty: "+k)
        if Counter(re.findall(r"\{[^{}]*\}",s))!=Counter(re.findall(r"\{[^{}]*\}",base[k])):raise ValueError("Tokens: "+k)
base=load(ROOT/"locales/en.json")
files=sorted((ROOT/"locales").glob("*.json"))
for f in files:check(load(f),base)
for p in (ROOT/"macOS").rglob("*.swift"):
    s=p.read_text()
    for k in re.findall(r'\bL\(\s*"([^"]+)"',s):
        if k not in base:raise ValueError(f"Missing key {p.name} {k}")
if "--self-test" in sys.argv:
    for fn in [lambda:check({},base),lambda:check(dict(base,**{"result.summary":"{rows}"}),base),lambda:unique([("k",1),("k",2)])]:
        try:fn()
        except ValueError:continue
        raise AssertionError("Bad language pack accepted")
    print("negative checks: missing, placeholder mismatch, duplicate rejected")
print(len(files),"language packs,",len(base),"keys per pack")
