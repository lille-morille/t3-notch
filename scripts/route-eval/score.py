#!/usr/bin/env python3
"""Scores one routing eval run (`--route-out` records) and compares it with an earlier run.

    python3 scripts/route-eval/score.py CASES.json RESULTS.json [--previous OLD.json]

It prints counts, tags and keys only, never a chat title or a comment.

Outcomes, for the answer after the app's flow and for the early call alone. The app's flow is the
`final` stage of a run since 2026-12-10 (the router session's own landing: the anchor, unless the
comment's cue or its read changed it). For an older run it is the call with the comment when the
early one was not sure, held against the early one as the card held it (`hold`):
- right: the selection lands in the right chat (moved there, or stayed when the last opened was right);
- wrong: it moved to a chat that is not the right one;
- left alone: it stayed on the last opened chat, but another chat was right;
- moved off: it moved although the last opened chat was right (a wrong move in a `stay` case).
"""

import argparse
import json
import statistics
from collections import Counter, defaultdict

THRESHOLD = 0.6     # Routing.threshold
SUGGEST = 0.3       # a suggestion limit to judge
SURE = 0.9          # Routing.sureAt
HOLD = 0.15         # Routing.holdMargin


def answer(stage):
    """(pick, p of pick, {key: p}) of a stage, or None when it failed."""
    if not stage or stage.get("error") or not stage.get("top"):
        return None
    probs = {k: float(p) for k, p in stage["top"]}
    return stage["pick"], probs.get(stage["pick"], 0.0), probs


def outcome(ans, expect, last, threshold=THRESHOLD):
    if ans is None:
        return "failed"
    pick, p, _ = ans
    moved = pick != last and p >= threshold
    landed = pick if moved else last
    # `not:<key>`: a reported wrong route whose right chat is not known.
    if landed == expect or (expect.startswith("not:") and landed != expect[4:]):
        return "right"
    if not moved:
        return "left alone"
    return "moved off" if expect == last else "wrong"


def shows(ans, last):
    """The chat the card shows for an answer (moved there or suggested), or None."""
    if ans is None:
        return None
    pick, p, _ = ans
    return pick if pick != last and p >= SUGGEST else None


def hold(shown, new, last):
    """`Routing.hold`: the answer the card goes on showing, and where the selection lands, when
    `new` comes while `shown` shows. A shown chat stays until an answer beats it clearly."""
    chat = shows(shown, last)
    if new is None or chat is None:
        return new or shown
    nxt = shows(new, last)
    if nxt == chat:
        return new
    pick, top, probs = new
    p = probs.get(chat, 0.0)
    if nxt is not None:
        return new if top >= p + HOLD else shown
    stays = pick == last and top >= p + HOLD
    return new if stays or p < SUGGEST - HOLD else shown


def final_answer(rec, has_comment=True):
    """The answer the app lands on. A run since the typing rule (2026-12-10) records it as the
    `final` stage (`RouterSession`); an older run made it from the comment call held against the
    early one (`hold`)."""
    by = {s["stage"]: s for s in rec["stages"]}
    if "final" in by:
        return answer(by["final"])
    early = answer(by.get("early"))
    comment = answer(by.get("comment")) if has_comment else None
    return hold(early, comment, rec["lastOpened"]) if comment else early


def final_stage(rec, has_comment=True):
    """The stage the app would act on: the comment call when it answered, else the early one.
    A comment call is ignored when the case has no comment now (made again since the run)."""
    by = {s["stage"]: s for s in rec["stages"]}
    if "final" in by:
        return by["final"]
    if has_comment and answer(by.get("comment")):
        return by["comment"]
    return by.get("early")


KINDS = ["right", "wrong", "left alone", "moved off", "failed"]


def table(rows, title):
    print(f"\n{title}")
    print(f"  {'group':<22}{'n':>5}" + "".join(f"{k:>12}" for k in KINDS) + f"{'right %':>10}")
    for group, counts in rows:
        n = sum(counts.values())
        pct = 100 * counts["right"] / n if n else 0
        print(f"  {group:<22}{n:>5}" + "".join(f"{counts[k]:>12}" for k in KINDS) + f"{pct:>9.0f}%")


def score(records, cases):
    """Outcome per case name, early and final."""
    out = {}
    for r in records:
        by = {s["stage"]: s for s in r["stages"]}
        out[r["name"]] = {
            "early": outcome(answer(by.get("early")), r["expect"], r["lastOpened"]),
            "final": outcome(final_answer(r, has_comment(cases, r)), r["expect"], r["lastOpened"]),
        }
    return out


def has_comment(cases, r):
    c = cases.get(r["name"])
    return bool((c or {}).get("comment")) if c else r.get("hasComment", True)


def pct(n, d):
    return f"{n}/{d} ({100 * n / d:.0f}%)" if d else f"{n}/0"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cases")
    ap.add_argument("results")
    ap.add_argument("--previous")
    args = ap.parse_args()
    cases = {c["name"]: c for c in json.load(open(args.cases))["cases"]}
    records = json.load(open(args.results))
    # Tags come from the cases as they are now, so a fixed tag counts in an old run too.
    for r in records:
        if r["name"] in cases:
            r["tags"] = cases[r["name"]]["tags"]
    scored = score(records, cases)
    # Misses the user reviewed (scripts/route-eval/misses.py): a user error (`yes`) or an unsure
    # one (`maybe`) is left out of the headline and reported on its own at the end.
    apart = {k: [r for r in records if f"user-error:{k}" in r["tags"]] for k in ("maybe", "yes")}
    records = [r for r in records if not any(f"user-error:{k}" in r["tags"] for k in apart)]

    # Outcomes, overall and by tag.
    for which, label in (("early", "Early call only (no comment)"), ("final", "App flow (early, then with the comment when not sure)")):
        overall = Counter(scored[r["name"]][which] for r in records)
        by_tag = defaultdict(Counter)
        for r in records:
            for t in r["tags"]:
                by_tag[t][scored[r["name"]][which]] += 1
        order = ["move", "stay", "comment", "no-comment", "same-project", "other-project", "app", "no-app",
                 "chats<=10", "chats11-20", "chats21-30", "renamed-title"]
        order += sorted(t for t in by_tag if t not in order)
        table([("all", overall)] + [(t, by_tag[t]) for t in order if t in by_tag], label)

    # The two classes the eval guards, each on its own line, per split.
    def answers(which, r):
        by = {s["stage"]: s for s in r["stages"]}
        return answer(by.get("early")) if which == "early" else final_answer(r, has_comment(cases, r))

    def wrong_shown(which, rs):
        """Cases whose card shows a chat that is not the right one (moved there or suggested)."""
        bad = 0
        for r in rs:
            chat = shows(answers(which, r), r["lastOpened"])
            bad += chat is not None and chat != r["expect"] and not (r["expect"].startswith("not:") and chat != r["expect"][4:])
        return pct(bad, len(rs))

    print("\nClasses (class:obvious: a right chat that is plain to see; class:tempting: a chat that looks right but is not)")
    halves = ["tune", "test"] + (["fresh"] if any("split:fresh" in r["tags"] for r in records) else [])
    for half in halves + [None]:
        rs = [r for r in records if half is None or f"split:{half}" in r["tags"]]
        obvious = [r for r in rs if "class:obvious" in r["tags"]]
        tempting = [r for r in rs if "class:tempting" in r["tags"]]
        for which in ("early", "final"):
            landed = sum(scored[r["name"]][which] == "right" for r in obvious)
            shown = sum(shows(answers(which, r), r["lastOpened"]) == r["expect"] for r in obvious)
            print(f"  {half or 'all':<5}{which:<6} obvious landed right {pct(landed, len(obvious))}, shown right {pct(shown, len(obvious))}")
            print(f"  {'':<11} wrong suggestion rate {wrong_shown(which, rs)}; tempting {wrong_shown(which, tempting)}")

    # How sure the model was, for the final answer.
    finals = [(r, final_answer(r, has_comment(cases, r))) for r in records]
    finals = [(r, a) for r, a in finals if a]
    print("\nTop probability of the final answer (count, by whether the top guess was the right chat)")
    bins = [0, 0.3, 0.45, 0.6, 0.75, 0.9, 1.01]
    print(f"  {'p of top':<12}{'top right':>10}{'top wrong':>10}")
    for lo, hi in zip(bins, bins[1:]):
        good = sum(1 for r, a in finals if lo <= a[1] < hi and a[0] == r["expect"])
        bad = sum(1 for r, a in finals if lo <= a[1] < hi and a[0] != r["expect"])
        print(f"  {lo:.2f}-{min(hi, 1):.2f}   {good:>10}{bad:>10}")

    # The 0.6 limit and a 0.3 suggestion limit.
    missed = [(r, a) for r, a in finals if scored[r["name"]]["final"] in ("wrong", "left alone")]
    near = [(r, a) for r, a in missed if a[0] == r["expect"] and SUGGEST <= a[1] < THRESHOLD]
    print(f"\nMove limit {THRESHOLD} and suggestion limit {SUGGEST}")
    print(f"  wrong or left alone, with the right chat as top guess between {SUGGEST} and {THRESHOLD}: {pct(len(near), len(missed))}")
    right_p = defaultdict(int)
    for r, a in missed:
        p = a[2].get(r["expect"])
        right_p["right chat not in the top 5" if p is None else ("right chat p >= 0.3" if p >= SUGGEST else "right chat p < 0.3")] += 1
    for k, v in sorted(right_p.items()):
        print(f"    {k}: {v}")
    suggestions = [(r, a) for r, a in finals if a[0] != r["lastOpened"] and SUGGEST <= a[1] < THRESHOLD]
    bad = [(r, a) for r, a in suggestions if a[0] != r["expect"]]
    print(f"  a suggestion (top guess not the last opened chat, p in [{SUGGEST}, {THRESHOLD})) would show in {pct(len(suggestions), len(finals))} cases;"
          f" it would point at a wrong chat in {pct(len(bad), len(suggestions))}")
    stay_bad = sum(1 for r, a in bad if "stay" in r["tags"])
    print(f"    of those wrong suggestions, {stay_bad} are in stay cases (the last opened chat was right)")

    # The move limit, swept over the final answers.
    print("\nMove limit sweep (final answers)")
    print(f"  {'limit':<8}" + "".join(f"{k:>12}" for k in KINDS[:4]))
    for th in (0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9):
        c = Counter(outcome(a, r["expect"], r["lastOpened"], th) for r, a in finals)
        print(f"  {th:<8}" + "".join(f"{c[k]:>12}" for k in KINDS[:4]))

    # Calls and time.
    # `final` is the answer the app landed on, not a call; `note` is a read of the comment (since 2026-12-10).
    calls = [s for r in records for s in r["stages"] if s.get("ms") is not None and s["stage"] != "final"]
    failures = [s for r in records for s in r["stages"] if s.get("error")]
    ms_ = sorted(s["ms"] for s in calls)
    early_ms = sorted(s["ms"] for r in records for s in r["stages"] if s["stage"] == "early" and s.get("ms"))
    second_call = ("comment", "note")
    comment_ms = sorted(s["ms"] for r in records for s in r["stages"] if s["stage"] in second_call and s.get("ms"))
    second = sum(1 for r in records if any(s["stage"] in second_call for s in r["stages"]))
    stale = sum(1 for r in records if not has_comment(cases, r) and any(s["stage"] in second_call for s in r["stages"]))

    def q(v, f):
        return v[min(len(v) - 1, int(f * len(v)))] if v else 0

    print(f"\nCalls: {len(calls)} answered, {len(failures)} failed; {second} cases made the second call (with the comment)")
    if stale:
        print(f"  {stale} of those second calls are ignored: the case has no comment now")
    for name, v in (("all calls", ms_), ("early", early_ms), ("comment", comment_ms)):
        if v:
            print(f"  {name:<10} median {statistics.median(v):.0f} ms, p90 {q(v, 0.9):.0f} ms, worst {v[-1]:.0f} ms, best {v[0]:.0f} ms")
    if failures:
        print("  failures: " + ", ".join(f"{k} x{n}" for k, n in Counter(s["error"][:40] for s in failures).items()))

    # Compared with the previous run.
    if args.previous:
        old = score(json.load(open(args.previous)), cases)
        common = [n for n in scored if n in old]
        print(f"\nCompared with {args.previous} ({len(common)} cases in both, {len(scored) - len(common)} new, "
              f"{len(old) - len(common)} gone)")
        for which in ("early", "final"):
            now_c = Counter(scored[n][which] for n in common)
            was_c = Counter(old[n][which] for n in common)
            print(f"  {which:<6}" + "  ".join(f"{k} {was_c[k]} -> {now_c[k]}" for k in KINDS if was_c[k] or now_c[k]))
            flips = Counter((old[n][which], scored[n][which]) for n in common if old[n][which] != scored[n][which])
            for (a, b), n in flips.most_common():
                print(f"         {a} -> {b}: {n}")
    if any(apart.values()):
        print("\nMisses left out of the headline (user_error in the case's miss)")
        for k, rs in apart.items():
            if rs:
                c = Counter(scored[r["name"]]["final"] for r in rs)
                print(f"  user_error {k:<6} {len(rs)} cases: " + ", ".join(f"{o} {c[o]}" for o in KINDS if c[o]))
    missing = [n for n in cases if n not in scored]
    if missing:
        print(f"\n{len(missing)} cases have no record (the run stopped early?)")


if __name__ == "__main__":
    main()
