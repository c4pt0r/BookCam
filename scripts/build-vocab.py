#!/usr/bin/env python3
"""Rebuild Resources/vocab/{basic,advanced}.json from KyleBing/english-vocabulary (BSD-3-Clause).
basic = 初中 + 高中 + CET-4; advanced = words first seen in CET-6 / 考研 / 托福 / SAT, with a short Chinese gloss."""
import json, os, urllib.parse, urllib.request
BASE = "https://raw.githubusercontent.com/KyleBing/english-vocabulary/master/json/"
LISTS = [("1-初中", None), ("2-高中", None), ("3-CET4", None), ("4-CET6", "六级"), ("5-考研", "考研"), ("6-托福", "托福"), ("7-SAT", "SAT")]
out = os.path.join(os.path.dirname(__file__), "..", "Resources", "vocab")
basic, adv = set(), {}
for f, name in LISTS:
    data = json.load(urllib.request.urlopen(BASE + urllib.parse.quote(f + "-顺序.json")))
    for e in data:
        w = e["word"].strip().lower()
        if not w.isalpha(): continue
        if name is None: basic.add(w); continue
        if w in basic or w in adv: continue
        g = "；".join(f"{t.get('type', '')}. {t['translation']}".lstrip(". ") for t in e.get("translations", [])[:2])
        adv[w] = {"l": name, "g": g}
json.dump(adv, open(os.path.join(out, "advanced.json"), "w"), ensure_ascii=False)
json.dump(sorted(basic), open(os.path.join(out, "basic.json"), "w"))
print(len(basic), "basic,", len(adv), "advanced")
