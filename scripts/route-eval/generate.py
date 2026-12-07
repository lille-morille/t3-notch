#!/usr/bin/env python3
"""Builds a routing eval from your own T3 Code chats, in the `--route-check` case format.

Each case is a real message of yours that carried a screen selection (a T3 Notch selection, a T3
snap-shot or a pasted screenshot) into a known chat. That chat is the right answer. The chat list is
rebuilt as it was just before the message, and a different chat is marked LAST OPENED, so the router
must move the selection to be right (`move`). A share of the messages also gets a `stay` case, where
the right chat is the last opened one, so a router that always moves does not score well.

It only reads T3's database (opened read-only) and its attachments. It writes the cases, their
pictures and a summary of what it skipped and dropped to the output folder (mode 700, files 600),
which must be outside the repository: the cases are private.

    python3 scripts/route-eval/generate.py [--out DIR] [--seed N] [--max-cases N] [--stay-share F]
"""

import argparse
import hashlib
import json
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from urllib.parse import urlsplit

HOME = os.path.expanduser("~")
T3 = os.path.join(HOME, ".t3", "userdata")
DEFAULT_OUT = os.path.join(HOME, ".local", "share", "t3-notch", "route-eval")

MAX_CHATS = 30          # Routing.maxChats
IMAGE_SIDE = 768        # Routing.imageSide
LAST_MESSAGE_CHARS = 200
COMMENT_CHARS = 600
RECENT_DELETED_HOURS = 24

# What counts as your employer's work is private, so it is not in the repository: it comes from
# `rules.json` in the output folder (see README). Each value is a regular expression (case ignored):
RULES = {
    # a project's folder, title or git remote that makes it work;
    "workRoot": "", "workTitle": "", "workRemote": "",
    # words in an app, a window title, a page host or a comment that make a case work;
    "workWords": "",
    # project folders that cannot be told apart (no project, other people's mail, temporary folders);
    "unsureRoot": r"/\.t3/scratch$|^/tmp/|^/private/tmp/",
    # personal tools tried out on work apps, whose pictures often show those apps.
    "testsOnWork": "",
}
NEVER = re.compile(r"(?!)")
WORK_ROOT = WORK_TITLE = WORK_REMOTE = WORK_WORDS = UNSURE_ROOT = TESTS_ON_WORK = NEVER


def load_rules(out):
    """Reads rules.json; without one, no case can be shown to be personal."""
    global WORK_ROOT, WORK_TITLE, WORK_REMOTE, WORK_WORDS, UNSURE_ROOT, TESTS_ON_WORK
    path = os.path.join(out, "rules.json")
    if not os.path.exists(path):
        sys.exit(f"generate: write {path} first, with the keys {', '.join(RULES)} (see scripts/route-eval/README.md)")
    rules = dict(RULES, **json.load(open(path)))
    if not (rules["workRoot"] or rules["workRemote"]):
        sys.exit("generate: rules.json needs workRoot or workRemote, else work chats could become cases")

    def rx(key):
        return re.compile(rules[key], re.I) if rules[key] else NEVER
    WORK_ROOT, WORK_TITLE, WORK_REMOTE = rx("workRoot"), rx("workTitle"), rx("workRemote")
    WORK_WORDS, UNSURE_ROOT, TESTS_ON_WORK = rx("workWords"), rx("unsureRoot"), rx("testsOnWork")


# Apps and pages whose pictures never go to the provider.
SENSITIVE = [
    ("password manager", re.compile(r"1password|bitwarden|keychain|\bpasswords\b|lastpass|dashlane|keeper", re.I)),
    ("bank", re.compile(r"\bbank|dnb|revolut|ubs\b|postfinance|sparebank|wise\.com|twint|nordea|handelsbanken|paypal", re.I)),
    ("mail", re.compile(r"\bmail\b|outlook|gmail|mimestream|superhuman|spark|airmail|proton", re.I)),
    ("messaging", re.compile(r"messages|teams|slack|whatsapp|telegram|signal|beeper|discord|messenger|imessage", re.I)),
]


def ms(iso):
    """ISO 8601 text to epoch milliseconds."""
    if iso is None:
        return None
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp() * 1000


def connect():
    path = os.path.join(T3, "statev2.sqlite")
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    return db


def git_remote(root):
    """The origin URL of the folder's repository, or an empty string."""
    if not root or not os.path.isdir(root):
        return ""
    r = subprocess.run(["git", "-C", root, "remote", "get-url", "origin"], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else ""


def strip_chips(text):
    """The message text without T3's context chips and the old `<selected-ui>` block."""
    text = re.sub(r"<selected-ui[^>]*>.*?</selected-ui>", " ", text or "", flags=re.S)
    text = re.sub(r"!?\[[^\]]*\]\(t3-context://[^)]*\)", " ", text)
    # T3 writes this in place of a message that is only pictures; it is not the user's words.
    text = re.sub(r"\[User attached one or more files without additional text\.[^\]]*\]", " ", text)
    return " ".join(text.split())


def host_of(url):
    if not url:
        return None
    try:
        parts = urlsplit(url)
    except ValueError:
        return None
    if not parts.hostname:
        return None
    return f"{parts.hostname}:{parts.port}" if parts.port else parts.hostname


def classify(payload):
    """What kind of selection a user message carried, and what the app knew about it.

    Returns None when it carried no picture, else a dict with the source, the attachment to use,
    the app, window, url, bundle id and comment."""
    attachments = [a for a in payload.get("attachments") or [] if a.get("type") == "image"]
    if not attachments:
        return None
    text = payload.get("text") or ""
    records = (payload.get("context") or {}).get("records") or []
    names = {a.get("name"): a for a in attachments}
    elements = [r for r in records if r.get("kind") == "element"]

    # T3 Notch, current form: selection-N.png plus an element record per selection. The record's
    # pageTitle is "App · Window"; its styles end with the app's own JSON (with the bundle id).
    if "selection-1.png" in names:
        out = {"source": "notch", "attachment": names["selection-1.png"], "app": None, "window": None,
               "url": None, "bundle": None}
        record = next((r for r in elements if r.get("contextId", "").endswith("_1")), elements[0] if elements else None)
        if record:
            title = record.get("pageTitle") or ""
            app, _, window = title.partition(" · ")
            out["app"], out["window"] = app or None, window or None
            out["url"] = record.get("pageUrl") or None
            m = re.search(r'"bundle_id":"([^"]+)"', record.get("styles") or "")
            out["bundle"] = m.group(1) if m else None
        else:
            out["source"] = "notch-bare"
        # The first selection's comment: the quoted words right after its chips.
        first = re.search(r"\(t3-context://v1/(?:image|element)/[^)]*\)\s*(?:\[[^\]]*\]\(t3-context://[^)]*\)\s*)*“([^”]*)”", text)
        out["comment"] = first.group(1).strip() if first else ""
        return out

    # T3 Notch, first form (to 2026-11-26): a `<selected-ui>` block with the app's JSON, a window
    # picture and a close-up. The close-up is the picture routing would get.
    if "selection-1-window.png" in names:
        block = re.search(r"<selected-ui[^>]*>(.*?)</selected-ui>", text, re.S)
        entry = {}
        if block:
            raw = block.group(1)
            try:
                entry = json.loads(raw[raw.index("["):raw.rindex("]") + 1])[0]
            except (ValueError, IndexError):
                entry = {}
        attachment = names.get("selection-1-detail.png") or names["selection-1-window.png"]
        return {"source": "notch-old", "attachment": attachment, "app": entry.get("app"),
                "window": entry.get("window"), "url": entry.get("url"), "bundle": entry.get("bundle_id"),
                "comment": strip_chips(text)}

    # T3's snap-shot: a window picture with the app and window it came from.
    snap = next((a for a in attachments if (a.get("source") or {}).get("kind") == "snap-shot"), None)
    if snap:
        s = snap["source"]
        return {"source": "snapshot", "attachment": snap, "app": s.get("appName"), "window": s.get("windowTitle"),
                "url": None, "bundle": s.get("appIdentifier"), "comment": strip_chips(text)}

    # Anything else: a pasted or dropped picture, with no source.
    return {"source": "paste", "attachment": attachments[0], "app": None, "window": None, "url": None,
            "bundle": None, "comment": strip_chips(text)}


def sensitive_rule(sel):
    """The rule that drops this picture, or None."""
    fields = " ".join(x for x in (sel.get("app"), sel.get("bundle"), host_of(sel.get("url"))) if x)
    for name, rx in SENSITIVE:
        if fields and rx.search(fields):
            return name
    return None


def image_size(path):
    out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True)
    w = re.search(r"pixelWidth: (\d+)", out.stdout)
    h = re.search(r"pixelHeight: (\d+)", out.stdout)
    return (int(w.group(1)), int(h.group(1))) if w and h else (0, 0)


def write_picture(src, dst):
    """A PNG copy at most IMAGE_SIDE on its longest side, as the app shrinks it."""
    w, h = image_size(src)
    if not w:
        return False
    if max(w, h) > IMAGE_SIDE:
        r = subprocess.run(["sips", "-s", "format", "png", "-Z", str(IMAGE_SIDE), src, "--out", dst],
                           capture_output=True, text=True)
        ok = r.returncode == 0 and os.path.exists(dst)
    else:
        r = subprocess.run(["sips", "-s", "format", "png", src, "--out", dst], capture_output=True, text=True)
        ok = r.returncode == 0 and os.path.exists(dst)
    if ok:
        os.chmod(dst, 0o600)
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=DEFAULT_OUT)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--max-cases", type=int, default=150, help="cap on move plus stay cases")
    ap.add_argument("--stay-share", type=float, default=0.35, help="share of messages that also get a stay case")
    ap.add_argument("--sources", default="notch,notch-old,notch-bare,snapshot,paste")
    args = ap.parse_args()

    out = os.path.realpath(os.path.expanduser(args.out))
    repo = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
    if out == repo or out.startswith(repo + os.sep):
        sys.exit("generate: the output must be outside the repository (the cases are private)")
    os.makedirs(out, mode=0o700, exist_ok=True)
    os.chmod(out, 0o700)
    if os.path.basename(os.path.dirname(out)) == "t3-notch":
        os.chmod(os.path.dirname(out), 0o700)
    shots = os.path.join(out, "shots")
    if os.path.isdir(shots):
        shutil.rmtree(shots)
    os.makedirs(shots, mode=0o700)
    sources = set(args.sources.split(","))
    load_rules(out)

    db = connect()
    projects = {}
    for p in db.execute("select project_id, title, workspace_root, created_at, deleted_at from projection_projects"):
        root = p["workspace_root"] or ""
        remote = git_remote(root)
        if WORK_ROOT.search(root) or WORK_TITLE.search(p["title"] or "") or WORK_REMOTE.search(remote):
            kind = "work"
        elif UNSURE_ROOT.search(root):
            kind = "unsure"
        elif TESTS_ON_WORK.search(root):
            kind = "tests-on-work"
        else:
            kind = "personal"
        projects[p["project_id"]] = {"title": p["title"], "kind": kind, "deleted": ms(p["deleted_at"])}

    # Top-level chats, as T3's sidebar lists them: no subagents, side chats, workflow steps or
    # delegated children.
    threads = {}
    for t in db.execute("select thread_id, project_id, title, created_at, archived_at, deleted_at, payload_json "
                        "from orchestration_v2_projection_threads"):
        p = json.loads(t["payload_json"])
        lineage = p.get("lineage") or {}
        if lineage.get("relationshipToParent") == "subagent" or lineage.get("sideChat") or lineage.get("workflowStep") \
                or isinstance(p.get("delegatedFrom"), dict):
            continue
        threads[t["thread_id"]] = {
            "id": t["thread_id"], "project": t["project_id"], "title": t["title"], "branch": p.get("branch"),
            "created": ms(t["created_at"]), "archived": ms(t["archived_at"]), "deleted": ms(t["deleted_at"]),
            "settled": ms(p.get("settledAt")), "renamed": bool(p.get("titleRenamed")),
        }

    user_times = defaultdict(list)
    for r in db.execute("select thread_id, created_at from orchestration_v2_projection_messages "
                        "where role='user' and coalesce(json_extract(payload_json,'$.createdBy'),'user')='user'"):
        if r["thread_id"] in threads:
            user_times[r["thread_id"]].append(ms(r["created_at"]))
    for v in user_times.values():
        v.sort()
    runs = defaultdict(list)
    for r in db.execute("select thread_id, requested_at, completed_at from orchestration_v2_projection_runs"):
        if r["thread_id"] in threads:
            runs[r["thread_id"]].append((ms(r["requested_at"]), ms(r["completed_at"])))

    def last_before(times, at):
        best = None
        for x in times:
            if x < at:
                best = x
            else:
                break
        return best

    def last_message(thread_id, at):
        row = db.execute("select payload_json from orchestration_v2_projection_messages where thread_id=? and "
                         "created_at<? and streaming=0 and role in ('user','assistant') order by created_at desc limit 1",
                         (thread_id, datetime.fromtimestamp(at / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")
                         ).fetchone()
        if not row:
            return None
        text = strip_chips(json.loads(row["payload_json"]).get("text") or "")
        return text[:LAST_MESSAGE_CHARS] or None

    def chat_list(at, right_id):
        """The chats that existed just before `at`, with what was true of them then, most recent
        first. Returns (chats, recent_deleted)."""
        rows, recent_deleted = [], 0
        for t in threads.values():
            if t["created"] is None or t["created"] >= at:
                continue
            if (t["archived"] and t["archived"] <= at) or (t["deleted"] and t["deleted"] <= at):
                continue
            project = projects.get(t["project"])
            if not project or (project["deleted"] and project["deleted"] <= at):
                continue
            if t["deleted"]:
                # A chat deleted later keeps no messages or runs: its times then are unknown.
                if at - t["created"] < RECENT_DELETED_HOURS * 3600_000:
                    recent_deleted += 1
                continue
            opened = last_before(user_times.get(t["id"], []), at)
            activity = opened
            working = False
            for req, done in runs.get(t["id"], []):
                if req is not None and req < at:
                    activity = max(activity or 0, req)
                    if done is None or done > at:
                        working = True
                if done is not None and done < at:
                    activity = max(activity or 0, done)
            if activity is None:
                activity = t["created"]
            status = "Working" if working else ("settled" if t["settled"] and t["settled"] <= at else None)
            rows.append({"thread": t, "project": project, "opened": opened, "activity": activity, "status": status,
                         "recent": max(opened or 0, activity or 0)})
        rows.sort(key=lambda r: -r["recent"])
        return rows, recent_deleted

    counts = Counter()
    dropped = Counter()
    skipped = Counter()
    by_source = Counter()
    candidates = []

    for m in db.execute("select message_id, thread_id, created_at, payload_json from orchestration_v2_projection_messages "
                        "where role='user' and streaming=0 and json_array_length(json_extract(payload_json,'$.attachments'))>0 "
                        "order by created_at"):
        payload = json.loads(m["payload_json"])
        if (payload.get("createdBy") or "user") != "user":
            continue
        sel = classify(payload)
        if not sel:
            continue
        counts["picture messages"] += 1
        by_source[sel["source"]] += 1
        if sel["source"] not in sources:
            skipped["source left out"] += 1
            continue
        thread = threads.get(m["thread_id"])
        if not thread:
            skipped["not a top-level chat"] += 1
            continue
        project = projects.get(thread["project"])
        if not project:
            skipped["no project"] += 1
            continue
        # Privacy first: the right chat and its picture must be personal.
        if project["kind"] == "work":
            dropped["work project"] += 1
            continue
        if project["kind"] == "unsure":
            dropped["project not clearly personal"] += 1
            continue
        if project["kind"] == "tests-on-work":
            dropped["personal tool tried on work apps"] += 1
            continue
        meta = " ".join(x for x in (sel.get("app"), sel.get("window"), host_of(sel.get("url")), sel.get("bundle")) if x)
        if WORK_WORDS.search(meta):
            dropped["work app, window or page"] += 1
            continue
        if WORK_WORDS.search(sel.get("comment") or ""):
            dropped["work words in the comment"] += 1
            continue
        rule = sensitive_rule(sel)
        if rule:
            dropped[f"sensitive app: {rule}"] += 1
            continue
        src = os.path.join(T3, "attachments", sel["attachment"]["id"] + ".png")
        if not os.path.exists(src):
            alt = [f for f in os.listdir(os.path.join(T3, "attachments")) if f.startswith(sel["attachment"]["id"])]
            src = os.path.join(T3, "attachments", alt[0]) if alt else None
        if not src:
            skipped["picture file missing"] += 1
            continue
        at = ms(m["created_at"])
        earlier = last_before(user_times.get(thread["id"], []), at)
        if earlier is None:
            # The message started the chat: it did not exist to route to, and its title came from it.
            skipped["message started its chat"] += 1
            continue
        rows, recent_deleted = chat_list(at, thread["id"])
        if recent_deleted:
            skipped["a chat alive then was deleted since (its times are lost)"] += 1
            continue
        right = next((i for i, r in enumerate(rows) if r["thread"]["id"] == thread["id"]), None)
        if right is None:
            skipped["right chat not in the list"] += 1
            continue
        if len(rows) < 3:
            skipped["fewer than 3 chats then"] += 1
            continue
        candidates.append({"message": m["message_id"], "at": at, "sel": sel, "src": src, "rows": rows, "thread": thread})

    rng = random.Random(args.seed)
    rng.shuffle(candidates)
    cases = []
    used = 0
    for c in candidates:
        h = int(hashlib.sha256(f"{args.seed}:{c['message']}".encode()).hexdigest(), 16)
        crng = random.Random(h)
        kinds = ["move"] + (["stay"] if crng.random() < args.stay_share else [])
        for kind in kinds:
            if used >= args.max_cases:
                break
            right_id = c["thread"]["id"]
            others = [r for r in c["rows"] if r["thread"]["id"] != right_id]
            if kind == "move":
                # The wrong chat you were in: one of the five most recent other chats, by a seeded draw.
                last = crng.choice(others[:5])["thread"]["id"]
            else:
                last = right_id
            # The list the app would build: the last opened chat, then the most recent ones.
            picked = [r for r in c["rows"] if r["thread"]["id"] == last]
            picked += [r for r in c["rows"] if r["thread"]["id"] != last][:MAX_CHATS - 1]
            if right_id not in {r["thread"]["id"] for r in picked}:
                skipped["right chat beyond the 30 most recent"] += 1
                continue
            keys = {}
            chats = []
            for i, r in enumerate(picked):
                key = f"c{i + 1:02d}"
                keys[r["thread"]["id"]] = key
                personal = r["project"]["kind"] == "personal"
                chat = {"key": key, "title": r["thread"]["title"], "project": r["project"]["title"],
                        "branch": r["thread"]["branch"],
                        "activeMinutesAgo": round((c["at"] - r["activity"]) / 60000, 1)}
                if r["opened"] is not None:
                    chat["openedMinutesAgo"] = round((c["at"] - r["opened"]) / 60000, 1)
                if r["status"]:
                    chat["status"] = r["status"]
                if personal:
                    lm = last_message(r["thread"]["id"], c["at"])
                    if lm:
                        chat["lastMessage"] = lm
                chats.append(chat)
            # Keys are by place in a shuffled order, so a key says nothing about the answer.
            order = list(range(len(chats)))
            crng.shuffle(order)
            remap = {chats[j]["key"]: f"c{n + 1:02d}" for n, j in enumerate(order)}
            for ch in chats:
                ch["key"] = remap[ch["key"]]
            chats.sort(key=lambda ch: ch["key"])
            right_key, last_key = remap[keys[right_id]], remap[keys[last]]
            last_row = next(r for r in picked if r["thread"]["id"] == last)
            same = last_row["thread"]["project"] == c["thread"]["project"]
            sel = c["sel"]
            # Named by a hash of the message, so a case keeps its name when the cases are made again.
            name = hashlib.sha256(c["message"].encode()).hexdigest()[:10] + "-" + kind
            shot = f"shots/{name}.png"
            if not write_picture(c["src"], os.path.join(out, shot)):
                skipped["picture unreadable"] += 1
                continue
            comment = (sel.get("comment") or "")[:COMMENT_CHARS]
            n = len(chats)
            tags = [kind, "comment" if comment else "no-comment",
                    "chats<=10" if n <= 10 else ("chats11-20" if n <= 20 else "chats21-30"),
                    "same-project" if (kind == "move" and same) else ("other-project" if kind == "move" else "self"),
                    f"src:{sel['source']}", "app" if sel.get("app") else "no-app"]
            if c["thread"]["renamed"]:
                tags.append("renamed-title")
            case = {"name": name, "image": shot, "comment": comment or None, "app": sel.get("app"),
                    "window": sel.get("window"), "host": host_of(sel.get("url")), "lastOpened": last_key,
                    "expect": right_key, "tags": tags, "project": projects[c["thread"]["project"]]["title"],
                    "chats": chats}
            cases.append(case)
            used += 1

    summary = {
        "generated": datetime.now(timezone.utc).isoformat(timespec="seconds"), "seed": args.seed,
        "picture messages": counts["picture messages"], "by source": dict(by_source),
        "candidates": len(candidates), "cases": len(cases),
        "move": sum(1 for c in cases if "move" in c["tags"]), "stay": sum(1 for c in cases if "stay" in c["tags"]),
        "dropped (privacy)": dict(dropped), "skipped (cannot rebuild honestly)": dict(skipped),
        "cases by project": dict(Counter(c["project"] for c in cases)),
        "cases by source": dict(Counter(t for c in cases for t in c["tags"] if t.startswith("src:"))),
    }
    path = os.path.join(out, "cases.json")
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump({"cases": cases}, f, ensure_ascii=False, indent=1)
    with open(os.open(os.path.join(out, "summary.json"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(summary, f, ensure_ascii=False, indent=1)
    print(json.dumps(summary, ensure_ascii=False, indent=1))
    print(f"wrote {path}")


if __name__ == "__main__":
    main()
