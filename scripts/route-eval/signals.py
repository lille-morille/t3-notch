#!/usr/bin/env python3
"""How often each signal in the cases is present, and how often it points at the right chat.

    python3 -I scripts/route-eval/signals.py [CASES.json]

A signal is a hard match when it names exactly one chat. It prints counts only.
"""

import json
import os
import sys
from collections import Counter

path = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.local/share/t3-notch/route-eval/cases.json")
cases = json.load(open(path))["cases"]


def chats_of(case, name):
    s = (case.get("signals") or {}).get(name)
    if s is None:
        return None
    if name == "port-message":
        return case["signals"].get("port", {}).get("message")
    return s


def views(case):
    sig = case.get("signals") or {}
    out = {}
    if "port" in sig:
        out["port, messages"] = sig["port"]["message"]
        out["port, commands"] = sig["port"]["command"]
        out["port, either"] = sorted(set(sig["port"]["message"]) | set(sig["port"]["command"]))
    if "file" in sig:
        out["file, messages"] = sig["file"]["message"]
        out["file, commands"] = sig["file"]["command"]
    if "t3window" in sig:
        out["T3 window shows"] = sig["t3window"]
    if "lastPick" in sig:
        out[f"last pick, same {sig['lastPick']['kind']}"] = sig["lastPick"]["chats"]
    return out


rows = Counter()
for c in cases:
    for name, chats in views(c).items():
        kind = "move" if "move" in c["tags"] else "stay"
        rows[(name, "present")] += 1
        if chats:
            rows[(name, "names a chat")] += 1
        if len(chats) == 1:
            rows[(name, "hard")] += 1
            rows[(name, "hard right")] += chats[0] == c["expect"]
            rows[(name, f"hard {kind}")] += 1
            rows[(name, f"hard right {kind}")] += chats[0] == c["expect"]
        if c["expect"] in chats:
            rows[(name, "includes right")] += 1

names = sorted({n for n, _ in rows})
print(f"{len(cases)} cases")
print(f"  {'signal':<26}{'present':>8}{'names':>7}{'hard':>6}{'right':>7}{'move h/r':>10}{'stay h/r':>10}{'has right':>10}")
for n in names:
    g = lambda k: rows[(n, k)]
    print(f"  {n:<26}{g('present'):>8}{g('names a chat'):>7}{g('hard'):>6}{g('hard right'):>7}"
          f"{g('hard move'):>6}/{g('hard right move'):<3}{g('hard stay'):>6}/{g('hard right stay'):<3}{g('includes right'):>10}")
