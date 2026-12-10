#!/usr/bin/env python3
"""Turns routing misses from the app's route log into eval cases.

    log show --style compact --info --predicate 'category == "route"' --last 7d > route.log
    python3 -I scripts/route-eval/misses.py --log route.log [--out DIR]
    python3 -I scripts/route-eval/generate.py --out DIR/eval --pins DIR/misses.json --only-pins \\
        [--footprints FOOTPRINTS.json]

A miss is a send where routing's chat was not the one the user wanted, as the log shows it:
- `corrected`: routing showed a chat, and the user chose another one by hand before the send
  (`landed corrected`);
- `away`: routing showed no answer yet, and the user chose by hand a chat that is not the anchor
  (the last opened chat: `landed chosen ... lastOpened=false`).
The log has ids and counts only. Each miss is joined to its T3 message (the user's message with a
picture in the chat it landed in, sent within a minute of the log line), and written to
`misses.json` in DIR (private, mode 700 and 600; default ~/.local/share/t3-notch/route-misses) as
a pinned case for generate.py: the message, the right chat (`expect`), the anchor (`lastOpened`)
and `miss` = {kind, chosen (the chat routing showed), user_error, why}.

`user_error` is your review of each miss: `yes` (the user chose wrong, routing was right), `maybe`
or `no` (routing was wrong), with one line of why. A new miss starts as `maybe`, "not reviewed";
edit misses.json to review it, and a later run keeps the review. score.py leaves `yes` cases out
of the headline and reports `maybe` cases on their own; generate.py gives `yes` cases no split, so
they tune nothing.

The cases hold real screen content: they stay in the private folder. Run them on the local guess
(`T3Notch --route-local-guess DIR/eval/cases.json`) or the model only when that content may go to
the provider.
"""

import argparse
import json
import os
import re
import sqlite3
import sys
from datetime import datetime, timedelta, timezone

T3 = os.path.expanduser("~/.t3/userdata")
DEFAULT_OUT = "~/.local/share/t3-notch/route-misses"
STAMP = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d+)?)\s")
SESSION = re.compile(r"\bsession lastOpened=(\S+)")
CHOSEN = re.compile(r"\bchosen by hand: (\S+) chat=(\S+) lastOpened=(true|false) shown=(\S+)")
LANDED = re.compile(r"\blanded (accepted|chosen|corrected) at=(\S+)(?: routed=(\S+))? lastOpened=(true|false) modelPick=(\S+)")


def parse(lines, tz):
    """The misses in a route log, oldest first: dicts with the log time (UTC), kind, and the short
    ids of the right chat, the chat routing showed, and the anchor."""
    out = []
    anchor = chosen = None
    for line in lines:
        m = STAMP.match(line)
        if not m:
            continue
        when = datetime.fromisoformat(m.group(1)).replace(tzinfo=tz).astimezone(timezone.utc)
        if s := SESSION.search(line):
            anchor, chosen = s.group(1), None
        elif c := CHOSEN.search(line):
            chosen = {"how": c.group(1), "chat": c.group(2), "shown": c.group(4), "when": when}
        elif lnd := LANDED.search(line):
            kind, at, routed, last, pick = lnd.groups()
            hand = chosen if chosen and chosen["chat"] == at and when - chosen["when"] < timedelta(seconds=10) else None
            chosen = None
            if kind == "corrected":
                shown = next((x for x in (hand and hand["shown"], routed, pick) if x and x != "none"), None)
                out.append({"when": when, "kind": "corrected", "right": at, "chosen": shown, "anchor": anchor})
            elif kind == "chosen" and last == "false":
                out.append({"when": when, "kind": "away", "right": at, "chosen": anchor, "anchor": anchor})
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--log", required=True, help="the route log (`log show --style compact ...`), - for stdin")
    ap.add_argument("--out", default=DEFAULT_OUT)
    ap.add_argument("--tz", help="the time zone of the log's times (default: this Mac's)")
    args = ap.parse_args()
    out = os.path.realpath(os.path.expanduser(args.out))
    repo = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
    if out == repo or out.startswith(repo + os.sep):
        sys.exit("misses: the output must be outside the repository (the cases are private)")
    os.makedirs(out, mode=0o700, exist_ok=True)
    os.chmod(out, 0o700)
    if args.tz:
        from zoneinfo import ZoneInfo
        tz = ZoneInfo(args.tz)
    else:
        tz = datetime.now().astimezone().tzinfo
    lines = sys.stdin if args.log == "-" else open(args.log, encoding="utf-8", errors="replace")
    found = parse(lines, tz)

    db = sqlite3.connect(f"file:{T3}/statev2.sqlite?mode=ro", uri=True)
    ids = [r[0] for r in db.execute("select thread_id from orchestration_v2_projection_threads")]

    def thread(short, when):
        """The thread id with this short id (`Router.short`: the first 8 characters, after the
        kind since 2026-12-10). An older short id of a kind (`mcp:ba4a`) can fit several chats:
        then the one with the latest message before `when`, as the last opened chat is."""
        if not short or short == "none":
            return None
        if short.startswith("new:"):
            return "new"
        hits = [t for t in ids if t.startswith(short)]
        if len(hits) <= 1:
            return hits[0] if hits else None
        stamp = when.strftime("%Y-%m-%dT%H:%M:%S")
        latest = {t: db.execute("select max(created_at) from orchestration_v2_projection_messages where thread_id=? "
                                "and created_at<?", (t, stamp)).fetchone()[0] or "" for t in hits}
        return max(hits, key=lambda t: latest[t])

    path = os.path.join(out, "misses.json")
    old = {p["message"]: p for p in json.load(open(path))} if os.path.exists(path) else {}
    pins, unjoined, new_chat = dict(old), 0, 0
    for f in found:
        right = thread(f["right"], f["when"])
        lo = (f["when"] - timedelta(seconds=5)).strftime("%Y-%m-%dT%H:%M:%S")
        hi = (f["when"] + timedelta(seconds=60)).strftime("%Y-%m-%dT%H:%M:%S")
        row = right and right != "new" and db.execute(
            "select message_id from orchestration_v2_projection_messages where thread_id=? and role='user' "
            "and created_at>=? and created_at<=? and json_array_length(json_extract(payload_json,'$.attachments'))>0 "
            "order by created_at limit 1", (right, lo, hi)).fetchone()
        anchor = thread(f["anchor"], f["when"])
        if right == "new":
            new_chat += 1
            continue
        if not row or not anchor:
            unjoined += 1
            continue
        pin = {"message": row[0], "expect": right, "lastOpened": anchor, "logged": f["when"].isoformat(timespec="seconds"),
               "miss": {"kind": f["kind"], "chosen": thread(f["chosen"], f["when"]), "user_error": "maybe", "why": "not reviewed"}}
        if row[0] in old:
            pin["miss"].update({k: old[row[0]]["miss"][k] for k in ("user_error", "why")})
        pins[row[0]] = pin
    rows = sorted(pins.values(), key=lambda p: p["logged"])
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as fh:
        json.dump(rows, fh, ensure_ascii=False, indent=1)
    print(f"misses in the log: {len(found)} ({sum(f['kind'] == 'corrected' for f in found)} corrected, "
          f"{sum(f['kind'] == 'away' for f in found)} away); right chat a new chat (no case): {new_chat}; "
          f"not joined to a message: {unjoined}")
    for p in rows:
        m = p["miss"]
        print(f"  {p['logged']} {m['kind']:<9} right={p['expect'][:8]} shown={(m['chosen'] or 'none')[:8]} "
              f"user_error={m['user_error']}")
    print(f"wrote {path}")


if __name__ == "__main__":
    main()
