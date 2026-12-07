#!/usr/bin/env python3
"""Merges what the app learned into one case file for run.sh.

    python3 -I scripts/route-eval/collect.py [--only learned|failures] [--kind corrected,accepted,chosen]
        [--out FILE]

Reads, in the private eval folder ($T3NOTCH_ROUTE_EVAL_DIR, default ~/.local/share/t3-notch/route-eval):

- learned/cases.json: each selection that landed (tags corrected, accepted or chosen);
- failures/*.json: each send reported as the wrong chat (`t3notch route wrong` or the sent notice).

Writes collected.json beside them (mode 600), with picture paths relative to that folder. A failure
replaces the learned case of the same selection. A failure with no known right chat expects
`not:<the chat it went to>`. The rules and projects come from the newest file. Sends nothing.

Then:  ROUTE_EVAL_CASES=~/.local/share/t3-notch/route-eval/collected.json scripts/route-eval/run.sh
"""
import argparse
import json
import os
import sys

FOLDER = os.environ.get("T3NOTCH_ROUTE_EVAL_DIR") or os.path.expanduser("~/.local/share/t3-notch/route-eval")
SAME = ("app", "window", "host", "path", "element", "comment", "lastOpened")


def selection(case):
    return tuple(json.dumps(case.get(k), sort_keys=True) for k in SAME)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--only", choices=["learned", "failures"])
    ap.add_argument("--kind", help="learned kinds to keep, comma separated (default: all)")
    ap.add_argument("--out", default=os.path.join(FOLDER, "collected.json"))
    a = ap.parse_args()
    kinds = set(a.kind.split(",")) if a.kind else None

    cases, rules, projects = {}, None, set()
    if a.only != "failures":
        path = os.path.join(FOLDER, "learned", "cases.json")
        if os.path.exists(path):
            spec = json.load(open(path))
            rules = spec.get("rules")
            projects |= set(spec.get("projects") or [])
            for c in spec.get("cases", []):
                if kinds and not kinds & set(c.get("tags", [])):
                    continue
                if c.get("image"):
                    c["image"] = os.path.join("learned", c["image"])
                cases[selection(c)] = c
    if a.only != "learned":
        dir = os.path.join(FOLDER, "failures")
        for name in sorted(os.listdir(dir)) if os.path.isdir(dir) else []:
            if not name.endswith(".json"):
                continue
            o = json.load(open(os.path.join(dir, name)))
            c = o.get("case")
            if not c:
                continue
            if c.get("image"):
                c["image"] = os.path.join("failures", c["image"])
            if o.get("why"):
                c["note"] = o["why"]
            cases[selection(c)] = c
            rules = o.get("rules") or rules
            projects |= set(o.get("projects") or [])

    if not cases:
        print(f"no learned cases or failures in {FOLDER}", file=sys.stderr)
        return 1
    out = {"cases": list(cases.values()), "projects": sorted(projects)}
    if rules:
        out["rules"] = rules
    os.umask(0o077)
    with open(a.out, "w") as f:
        json.dump(out, f, indent=1, sort_keys=True)
    os.chmod(a.out, 0o600)
    n_fail = sum("failure" in c.get("tags", []) for c in out["cases"])
    print(f"{len(out['cases'])} cases ({n_fail} failures) in {a.out}")
    if os.path.dirname(os.path.abspath(a.out)) != os.path.abspath(FOLDER):
        print("note: picture paths are relative to the eval folder; keep the file there", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
