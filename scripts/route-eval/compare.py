#!/usr/bin/env python3
"""Compares eval variants: one row per results file, by the tune and the held-out half.

    python3 -I scripts/route-eval/compare.py CASES.json RESULTS.json... [--rule t3window,port,file,lastPick]
        [--threshold 0.6] [--suggest [--limits 0.2,0.25,0.3]]

A results file's variant is the part of its name after the time (`20261207T111455Z-v-app.json` is
`v-app`). `--rule` puts a hard match before the model: when a listed signal names exactly one chat,
the selection goes there at once (first listed signal wins). Rules: t3window, port, file, lastPick,
host, served, hostOrServed, projectName, linked, worktree, pullRequest.

Besides the outcomes it prints, per half: `obvious`, how many `class:obvious` cases landed right;
`wrong`, how many cases had the card show a chat that is not the right one (moved there or
suggested: worse than showing none); `tempt`, the same for the `class:tempting` cases. A case whose `expect` is
`new:<project>` wants a new chat in that project; until the router can answer that, it is
tagged `expect-fail` and kept out of the half tables (its outcome shows on the pinned line). `--suggest` prints, per variant, how
often a suggestion between a limit and the move limit points at the right chat. It prints counts,
tags and keys only, never a chat title or a comment.
"""

import argparse
import json
import os
import re
import statistics
import sys
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # `-I` leaves the script's folder out
from score import hold, shows  # noqa: E402

KINDS = ["right", "wrong", "left alone", "moved off", "failed"]


def answer(stage):
    if not stage or stage.get("error") or not stage.get("top"):
        return None
    probs = {k: float(p) for k, p in stage["top"]}
    return stage["pick"], probs.get(stage["pick"], 0.0), probs


def final(rec, has_comment, sure=0.9):
    """The app's flow: the early answer when it was sure or there is no comment, else the comment
    call's held against the early one (`score.hold`)."""
    by = {s["stage"]: s for s in rec["stages"]}
    early = answer(by.get("early"))
    if has_comment and (early is None or early[1] < sure) and answer(by.get("comment")):
        return hold(early, answer(by["comment"]), rec["lastOpened"])
    return early


def outcome(landed, expect, last):
    if landed is None:
        return "failed"
    if landed == expect:
        return "right"
    if landed == last:
        return "left alone"
    return "moved off" if expect == last else "wrong"


def hard(case, names):
    """The one chat a listed signal names, first listed first, or None."""
    sig = case.get("signals") or {}
    for n in names:
        if n == "t3window":
            chats = sig.get("t3window") or []
        elif n == "lastPick":
            chats = (sig.get("lastPick") or {}).get("chats") or []
        elif n in ("port", "file"):
            chats = (sig.get(n) or {}).get("message") or []
        elif n in ("host", "served", "projectName", "linked", "worktree", "pullRequest"):
            chats = sig.get(n) or []
        elif n == "hostOrServed":
            # One chat both named the page's address and ran a command with its port, or only one did either.
            both = set(sig.get("host") or []) & set(sig.get("served") or [])
            either = set(sig.get("host") or []) | set(sig.get("served") or [])
            chats = sorted(both) if len(both) == 1 else sorted(either)
        else:
            chats = []
        if len(chats) == 1:
            return chats[0]
    return None


def landed_of(ans, last, threshold):
    if ans is None:
        return None
    pick, p, _ = ans
    return pick if pick != last and p >= threshold else last


def tokens(path):
    log = path[:-5] + ".log"
    if not os.path.exists(log):
        return None
    m = re.search(r"input tokens mean (\d+)", open(log).read())
    return int(m.group(1)) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cases")
    ap.add_argument("results", nargs="+")
    ap.add_argument("--rule", default="")
    ap.add_argument("--threshold", type=float, default=0.6)
    ap.add_argument("--suggest", action="store_true")
    ap.add_argument("--limits", default="0.3,0.35,0.4,0.45,0.5,0.55", help="suggestion limits for --suggest")
    args = ap.parse_args()
    cases = {c["name"]: c for c in json.load(open(args.cases))["cases"]}
    rule = [x for x in args.rule.split(",") if x]

    print(f"move limit {args.threshold}" + (f", hard match first: {','.join(rule)}" if rule else ""))
    head = f"  {'variant':<16}{'half':<6}{'n':>4}" + "".join(f"{k:>11}" for k in KINDS[:4]) + f"{'move ok':>9}{'stay ok':>9}{'obvious':>9}{'wrong':>9}{'tempt':>9}"
    print(head)
    summary = []
    for path in args.results:
        label = re.sub(r"^\d{8}T\d{6}Z-", "", os.path.basename(path))[:-5]
        records = [r for r in json.load(open(path)) if r["name"] in cases]
        rows = {}
        fired = Counter()
        for r in records:
            c = cases[r["name"]]
            ans = final(r, bool(c.get("comment")))
            landed = landed_of(ans, c["lastOpened"], args.threshold)
            h = hard(c, rule) if rule else None
            if h is not None:
                fired["fired"] += 1
                fired["right"] += h == c["expect"]
                landed = h
            # What the card shows: the hard match, else the answer's chat (moved there or suggested).
            card = h if h is not None else shows(ans, c["lastOpened"])
            rows[r["name"]] = (outcome(landed, c["expect"], c["lastOpened"]), ans, card)
        for half in ("tune", "test", "all"):
            sel = [n for n in rows if (half == "all" or f"split:{half}" in cases[n]["tags"])
                   and "expect-fail" not in cases[n]["tags"]]
            cnt = Counter(rows[n][0] for n in sel)
            mv = [n for n in sel if "move" in cases[n]["tags"]]
            st = [n for n in sel if "stay" in cases[n]["tags"]]
            ok = lambda ns: f"{sum(rows[n][0] == 'right' for n in ns)}/{len(ns)}"
            obvious = [n for n in sel if "class:obvious" in cases[n]["tags"]]
            tempting = [n for n in sel if "class:tempting" in cases[n]["tags"]]
            # A wrong suggestion: the card shows a chat that is not the right one.
            wrong_shown = lambda ns: f"{sum(rows[n][2] is not None and rows[n][2] != cases[n]['expect'] for n in ns)}/{len(ns)}"
            print(f"  {label:<16}{half:<6}{len(sel):>4}" + "".join(f"{cnt[k]:>11}" for k in KINDS[:4])
                  + f"{ok(mv):>9}{ok(st):>9}{ok(obvious):>9}{wrong_shown(sel):>9}{wrong_shown(tempting):>9}")
        pins = [f"{n.split('-', 1)[1]}={rows[n][0]}" + (f" ({rows[n][1][1]:.2f})" if rows[n][1] else "")
                for n in rows if "pinned" in cases[n]["tags"]]
        early = [s["ms"] for r in records for s in r["stages"] if s["stage"] == "early" and s.get("ms")]
        comment = [s["ms"] for r in records for s in r["stages"] if s["stage"] == "comment" and s.get("ms")]
        calls = len(early) + len(comment)
        extra = f"    pinned: {', '.join(pins)}; calls {calls}"
        if early:
            extra += f"; early median {statistics.median(early):.0f} ms"
        if comment:
            extra += f", comment median {statistics.median(comment):.0f} ms ({len(comment)} made)"
        t = tokens(path)
        if t:
            extra += f"; input tokens mean {t}"
        if rule:
            extra += f"; hard match fired {fired['fired']}, right {fired['right']}"
        print(extra)
        summary.append((label, rows))

    if args.suggest:
        limits = [float(x) for x in args.limits.split(",")]
        print("\nSuggestion: the top chat is not the last opened one and its p is in [limit, move limit)")
        print(f"  {'variant':<16}" + "".join(f"{l:>12.2f}" for l in limits) + "   lowest >= 80%")
        for label, rows in summary:
            cells, lowest = [], None
            for lim in limits:
                shown = [(n, a) for n, (o, a) in rows.items() if a and a[0] != cases[n]["lastOpened"]
                         and lim <= a[1] < args.threshold]
                good = sum(1 for n, a in shown if a[0] == cases[n]["expect"])
                cells.append(f"{good}/{len(shown)}")
                if shown and lowest is None and good / len(shown) >= 0.8:
                    lowest = lim
            print(f"  {label:<16}" + "".join(f"{x:>12}" for x in cells) + f"   {lowest if lowest is not None else 'none'}")


if __name__ == "__main__":
    main()
