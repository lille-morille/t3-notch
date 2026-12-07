#!/usr/bin/env python3
"""What the local guess and the skip rule do to a finished run, with no new calls.

    .build/release/T3Notch --route-local-guess CASES > guess.json
    python3 -I scripts/route-eval/speed.py CASES RESULT.json guess.json

The guess comes from the app's own code (`RouteCaseSignals.localGuess`, through
`--route-local-guess`): `first` is the guess the card shows at once (no searches yet), `guess` and
`sure` the one after the searches. A sure guess skips the call; the other cases keep the run's
answers. Times: the local guess takes no network time (0 ms here; the app logs its own). A skipped
case waits for the searches (at most 300 ms; the eval has no search time, so 0 ms here). Otherwise
the first shown chat comes with the early call and the final one with the last call made.
"""
import json
import statistics
import sys


def main():
    cases_path, result_path, guess_path = sys.argv[1:4]
    cases = {c["name"]: c for c in json.load(open(cases_path))["cases"]}
    records = {r["name"]: r for r in json.load(open(result_path))}
    guesses = {g["name"]: g for g in json.load(open(guess_path))}

    def outcome(c, landed):
        expect, last = c["expect"], c["lastOpened"]
        if expect.startswith("not:"):
            return "right" if landed != expect[4:] else "wrong"
        if landed == expect:
            return "right"
        if landed == last:
            return "left alone"
        return "moved off" if expect == last else "wrong"

    before = {"right": 0, "wrong": 0, "left alone": 0, "moved off": 0}
    after = dict(before)
    skipped = skipped_right = hard = 0
    first_ms, final_ms_before, final_ms_after, first_ms_before = [], [], [], []
    moved_wrong = []
    for name, r in records.items():
        c, g = cases[name], guesses.get(name, {})
        stages = r.get("stages", [])
        early = stages[0]["ms"] if stages else 0
        total = sum(s["ms"] for s in stages)
        # The app before: the T3 Code window was already a hard match, with no call.
        window = (c.get("signals") or {}).get("t3window") or []
        is_hard = len(window) == 1
        if is_hard:
            early = total = 0
            r = dict(r, landed=window[0])
        before[outcome(c, r["landed"])] += 1
        first_ms_before.append(early)
        final_ms_before.append(total)
        if g.get("sure"):
            skipped += 1
            hard += bool(is_hard)
            landed = g["guess"]
            skipped_right += landed == c["expect"]
            final_ms_after.append(0)
        else:
            landed = r["landed"]
            final_ms_after.append(total)
        o = outcome(c, landed)
        after[o] += 1
        if o != outcome(c, r["landed"]):
            moved_wrong.append((name[-14:], outcome(c, r["landed"]), o))
        first_ms.append(0 if g.get("first") else early)

    n = len(records)
    med = lambda xs: statistics.median(xs) if xs else 0
    print(f"{n} cases")
    print(f"no call: {hard} ({hard / n:.0%}) before, {skipped} ({skipped / n:.0%}) now; right {skipped_right}/{skipped}"
          f" ({skipped_right / max(skipped, 1):.2f})")
    print("outcome   " + "  ".join(f"{k} {before[k]} -> {after[k]}" for k in before))
    for m in moved_wrong:
        print("  changed:", *m)
    shown = sum(1 for g in guesses.values() if g.get("first"))
    print(f"a guess shows at once in {shown}/{n} cases ({shown / n:.0%})")
    print(f"first shown chat: median {med(first_ms_before):.0f} ms -> {med(first_ms):.0f} ms,"
          f" p90 {sorted(first_ms_before)[int(n * .9)]:.0f} -> {sorted(first_ms)[int(n * .9)]:.0f} ms")
    print(f"final chat (call time): median {med(final_ms_before):.0f} ms -> {med(final_ms_after):.0f} ms,"
          f" p90 {sorted(final_ms_before)[int(n * .9)]:.0f} -> {sorted(final_ms_after)[int(n * .9)]:.0f} ms")


if __name__ == "__main__":
    main()
