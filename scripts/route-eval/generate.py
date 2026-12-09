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
SIGNAL_HOURS = 48       # how far back a chat's messages count as naming a port or file
LINKED_MINUTES = 60     # how old a chat's latest message may be to count as linking the page
PICK_DAYS = 7           # how far back an earlier selection counts for the same page or window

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
    # Some stored texts end inside a character; read them anyway.
    db.text_factory = lambda b: b.decode("utf-8", "replace")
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


ELEMENT_CHARS = 200    # Routing.elementChars
PATH_CHARS = 80        # Routing.pathChars
GENERIC_FOLDERS = {"development", "projects", "clients", "playground", "clones", "developer", "code", "src",
                   "repos", "documents", "desktop"}


def element_excerpt(label, components=None, source=None):
    """What the app says of the selected element, as `RouteSelection.element`: its label (kind and
    short words), the nearest three components and the source file without line numbers."""
    parts = [" ".join((label or "").split())]
    if components:
        parts.append("components " + " < ".join(components[:3]))
    if source:
        parts.append("file " + re.sub(r"(:\d+)+$", "", source))
    text = "; ".join(p for p in parts if p)
    return (text[:ELEMENT_CHARS - 1] + "…" if len(text) > ELEMENT_CHARS else text) or None


def path_of(url):
    """The page's path, without its query or fragment, as `RouteSelection.path`; None for "/"."""
    try:
        parts = urlsplit(url or "")
    except ValueError:
        return None
    if parts.scheme not in ("http", "https") or parts.path in ("", "/"):
        return None
    return parts.path[:PATH_CHARS]


def folder_of(path):
    """The chat's folder in short, as `RouteChat.folder`: the last two parts of its worktree or
    project folder, without a generic parent such as `development`."""
    parts = [x for x in (path or "").rstrip("/").split("/") if x]
    if not parts:
        return None
    tail = parts[-2:]
    if len(tail) == 2 and (tail[0].lower() in GENERIC_FOLDERS or "/".join(parts[:-1]) == HOME.strip("/")):
        tail = tail[1:]
    return "/".join(tail)


def port_of(host):
    """The port of a `host:port` page address, or None."""
    m = re.search(r":(\d{2,5})$", host or "")
    return m.group(1) if m else None


def port_pattern(port):
    """A port as a page address names it: `:4366`, `port 4366` or `--port 4366`."""
    return re.compile(rf"(?::|\bport[ =]?){port}(?!\d)", re.I)


def file_key(element):
    """The last two parts of the selected element's source file, or None."""
    m = re.search(r"; file (\S+)$", element or "")
    if not m:
        return None
    parts = [x for x in m.group(1).split("/") if x]
    return "/".join(parts[-2:]) if len(parts) >= 2 else None


def t3_window_chat(app, window):
    """(project, title) of the chat that a T3 Code window shows, from its title `Project / Title`."""
    if not (app or "").startswith("T3 Code") or " / " not in (window or ""):
        return None
    project, title = window.split(" / ", 1)
    return project.strip(), title.strip()


def pick_key(sel):
    """What makes two selections the same place: the page (host with port, and path), else the
    app and window title."""
    host = host_of(sel.get("url"))
    if host:
        return "page:" + host + (path_of(sel.get("url")) or "")
    if sel.get("app"):
        return "window:" + sel["app"] + "|" + (sel.get("window") or "")
    return None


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
            comps = [c.strip() for c in (record.get("componentName") or "").split("<") if c.strip()]
            source = (record.get("source") or {}).get("fileName")
            out["element"] = element_excerpt(record.get("label"), comps, source)
        else:
            out["source"] = "notch-bare"
        # The first selection's comment: the quoted words right after its chips.
        first = re.search(r"\(t3-context://v1/(?:image|element)/[^)]*\)\s*(?:\[[^\]]*\]\(t3-context://[^)]*\)\s*)*“([^”]*)”", text)
        # Newer form: the comment is plain text before the chips.
        before = re.match(r"\s*([^\[!]*?)\s*!?\[[^\]]*\]\(t3-context://", text)
        out["comment"] = first.group(1).strip() if first else (before.group(1).strip() if before else "")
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
        el = entry.get("element") if isinstance(entry.get("element"), dict) else {}
        role = (el.get("role") or "")
        role = role[2:] if role.startswith("AX") else role
        name = el.get("name") or el.get("text") or ""
        label = f"{role} {name}" if name and len(name) <= 40 else role
        return {"source": "notch-old", "attachment": attachment, "app": entry.get("app"),
                "window": entry.get("window"), "url": entry.get("url"), "bundle": entry.get("bundle_id"),
                "comment": strip_chips(text), "element": element_excerpt(label)}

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
    ap.add_argument("--only-cases", help="keep only the cases named in this cases.json (to add signals to a fixed set)")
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
        projects[p["project_id"]] = {"title": p["title"], "kind": kind, "deleted": ms(p["deleted_at"]), "root": root}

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
            "worktree": p.get("worktreePath"),
            "pulls": [(pr.get("url") or "", ms(pr.get("linkedAt"))) for pr in (p.get("pullRequests") or [])
                      if isinstance(pr, dict)],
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

    # Texts the app can search through T3 (`orchestration.searchThreads` covers user and agent
    # messages), and command inputs, which it cannot search: kept to measure what they would add.
    texts = defaultdict(list)
    for r in db.execute("select thread_id, created_at, json_extract(payload_json,'$.text') as text "
                        "from orchestration_v2_projection_messages where streaming=0 and role in ('user','assistant')"):
        if r["text"]:
            texts[r["thread_id"]].append((ms(r["created_at"]), r["text"]))
    # T3's message search reads a link as its text only (`row.text.replace(MARKDOWN_LINK, "$1")`
    # in ThreadSearch.ts): a port in a link target is not found, as in the app.
    searchable = {t: [(at, re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", x)) for at, x in rows] for t, rows in texts.items()}
    commands = defaultdict(list)
    for r in db.execute("select thread_id, json_extract(payload_json,'$.startedAt') as at, "
                        "json_extract(payload_json,'$.input') as input from orchestration_v2_projection_turn_items "
                        "where type='command_execution'"):
        if r["input"] and isinstance(r["input"], str) and r["at"]:
            commands[r["thread_id"]].append((ms(r["at"]), r["input"]))
    # Every earlier selection with a page or window, work ones too: only their place and chat are
    # kept, to rebuild the map of where the last selection from a place went.
    picks, app_picks = [], []
    for m in db.execute("select thread_id, created_at, payload_json from orchestration_v2_projection_messages "
                        "where role='user' and streaming=0 and json_array_length(json_extract(payload_json,'$.attachments'))>0"):
        sel = classify(json.loads(m["payload_json"]))
        key = sel and pick_key(sel)
        if key:
            picks.append((ms(m["created_at"]), key, m["thread_id"]))
        if sel and sel.get("app"):
            app_picks.append((ms(m["created_at"]), sel["app"], m["thread_id"]))
    picks.sort()
    app_picks.sort()

    def named(thread_id, pattern, at, source, hours=SIGNAL_HOURS):
        lo = at - hours * 3600_000
        rows = searchable if source == "message" else commands
        return any(lo <= t < at and pattern.search(x) for t, x in rows.get(thread_id, []))

    def last_pick(key, at):
        best = None
        for t, k, tid in picks:
            if t >= at:
                break
            if k == key and t >= at - PICK_DAYS * 86400_000 and at - t > 1000:
                best = tid
        return best

    def last_app_pick(app, at):
        """The chat that got the last selection from the same app (any window or page)."""
        best = None
        for t, a, tid in app_picks:
            if t >= at:
                break
            if a == app and t >= at - PICK_DAYS * 86400_000 and at - t > 1000:
                best = tid
        return best

    def latest_text(thread_id, at, minutes=LINKED_MINUTES):
        """The chat's latest message before `at`, as stored (link targets included), when it is at
        most `minutes` old; else ""."""
        best = None
        for t, x in texts.get(thread_id, []):
            if t < at and (best is None or t > best[0]):
                best = (t, x)
        return best[1] if best and at - best[0] <= minutes * 60_000 else ""

    def last_before(times, at):
        best = None
        for x in times:
            if x < at:
                best = x
            else:
                break
        return best

    def last_message(thread_id, at):
        """The chat's latest finished message of the user or the agent before `at`, as the app
        reads it (`RouteMessages.latest`): T3's notifications are not the user's or agent's words."""
        rows = db.execute("select payload_json from orchestration_v2_projection_messages where thread_id=? and "
                          "created_at<? and streaming=0 and role in ('user','assistant') order by created_at desc limit 20",
                          (thread_id, datetime.fromtimestamp(at / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")
                          ).fetchall()
        for row in rows:
            payload = json.loads(row["payload_json"])
            if payload.get("notification"):
                continue
            text = strip_chips(payload.get("text") or "")
            if text:
                return text[:LAST_MESSAGE_CHARS]
        return None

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

    pinned = []
    pin_path = os.path.join(out, "pinned.json")
    if os.path.exists(pin_path):
        pinned = json.load(open(pin_path))

    pinned_ids = {p["message"] for p in pinned}

    def thread_ref(ref, at):
        """A thread by id, or by title among the chats that existed at `at`."""
        if ref in threads:
            return threads[ref]
        alive = [t for t in threads.values() if t["title"] == ref and t["created"] and t["created"] < at
                 and not (t["deleted"] and t["deleted"] <= at)]
        return alive[0] if len(alive) == 1 else None

    def build_pinned(pin):
        """A case you reported: the message's picture and comment, the chat list at `at` (the
        selection's time, else the message's), `expect` and `lastOpened` by thread id or title.
        You chose to send it, so the privacy rules for pictures and comments do not apply."""
        row = db.execute("select message_id, thread_id, created_at, payload_json from orchestration_v2_projection_messages "
                         "where message_id=?", (pin["message"],)).fetchone()
        if not row:
            skipped["pinned: message not found"] += 1
            return None
        sel = classify(json.loads(row["payload_json"]))
        at = ms(pin.get("at") or row["created_at"])
        last = thread_ref(pin["lastOpened"], at)
        # `"expect": "new:<project title>"`: no chat fits, the right answer is a new chat there.
        new_project = pin["expect"][4:] if pin["expect"].startswith("new:") else None
        right = {"id": None, "project": next((k for k, v in projects.items() if v["title"] == new_project
                                               and not v["deleted"]), None), "renamed": False} \
            if new_project else thread_ref(pin["expect"], at)
        src = sel and os.path.join(T3, "attachments", sel["attachment"]["id"] + ".png")
        if not (sel and right and right["project"] and last and os.path.exists(src)):
            skipped["pinned: message, chats or picture not found"] += 1
            return None
        rows, _ = chat_list(at, right["id"])
        if pin.get("crop"):
            # The part routing saw: `crop` is [x, y, width, height] in the picture's pixels, for
            # example the inside of the outline T3 Notch draws on the picture it sends the chat.
            x, y, w, h = pin["crop"]
            cut = os.path.join(shots, f"crop-{hashlib.sha256(src.encode()).hexdigest()[:8]}.png")
            subprocess.run(["sips", "--cropOffset", str(y), str(x), "-c", str(h), str(w), src, "--out", cut],
                           check=True, capture_output=True)
            src = cut
        c = {"message": row["message_id"], "at": at, "sel": sel, "src": src, "rows": rows, "thread": right}
        suffix = pin.get("suffix", "")
        tags = ("pinned",) + ((f"pinned{suffix}",) if suffix else ()) + \
            (("new-chat", "expect-fail") if new_project else ())
        case = build_case(c, "move" if right["id"] != last["id"] else "stay", last["id"], tags, suffix)
        if pin.get("crop"):
            os.remove(src)
        return case

    counts = Counter()
    dropped = Counter()
    skipped = Counter()
    by_source = Counter()
    work_signal = Counter()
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
        if m["message_id"] in pinned_ids:
            skipped["pinned (made as its own case)"] += 1
            continue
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
        # Whether the app, window title or page host alone tells work from personal (counts only):
        # it decides the project of a new chat.
        meta = " ".join(x for x in (sel.get("app"), sel.get("window"), host_of(sel.get("url")), sel.get("bundle")) if x)
        if meta and project["kind"] in ("work", "personal"):
            work_signal[f"{project['kind']} chat, work words {'found' if WORK_WORDS.search(meta) else 'not found'}"] += 1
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
        if WORK_WORDS.search(meta):
            dropped["work app, window or page"] += 1
            continue
        if WORK_WORDS.search(sel.get("comment") or ""):
            dropped["work words in the comment"] += 1
            continue
        port = port_of(host_of(sel.get("url")))
        if port and any(projects.get(t["project"], {}).get("kind") == "work"
                        and named(t["id"], port_pattern(port), ms(m["created_at"]), "message", PICK_DAYS * 24)
                        for t in threads.values()):
            # A dev server that a work chat started or named: the page is a work app.
            dropped["page on a work dev server"] += 1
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

    def build_case(c, kind, last, extra_tags=(), suffix=""):
        """One case from a candidate, with `last` (a thread id) marked LAST OPENED; None to skip."""
        crng = random.Random(int(hashlib.sha256(f"{args.seed}:{c['message']}:{kind}".encode()).hexdigest(), 16))
        right_id = c["thread"]["id"]  # None: the right answer is a new chat in c["thread"]["project"]
        # The list the app would build: the last opened chat, then the most recent ones.
        picked = [r for r in c["rows"] if r["thread"]["id"] == last]
        picked += [r for r in c["rows"] if r["thread"]["id"] != last][:MAX_CHATS - 1]
        if (right_id is not None and right_id not in {r["thread"]["id"] for r in picked}) \
                or not any(r["thread"]["id"] == last for r in picked):
            skipped["right chat beyond the 30 most recent"] += 1
            return None
        # Keys are by place in a shuffled order, so a key says nothing about the answer.
        order = list(range(len(picked)))
        crng.shuffle(order)
        keys = {picked[j]["thread"]["id"]: f"c{n + 1:02d}" for n, j in enumerate(order)}
        chats = []
        for r in picked:
            personal = r["project"]["kind"] == "personal"
            chat = {"key": keys[r["thread"]["id"]], "title": r["thread"]["title"], "project": r["project"]["title"],
                    "branch": r["thread"]["branch"],
                    "folder": folder_of(r["thread"]["worktree"] or r["project"]["root"]),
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
        chats.sort(key=lambda ch: ch["key"])
        sel = c["sel"]
        # Evidence that ties the selection to a chat, from what was true just before it.
        ids = {keys[r["thread"]["id"]]: r["thread"]["id"] for r in picked}
        signals = {}
        port = port_of(host_of(sel.get("url")))
        if port:
            pat = port_pattern(port)
            signals["port"] = {"value": port,
                               "message": sorted(k for k, t in ids.items() if named(t, pat, c["at"], "message")),
                               "command": sorted(k for k, t in ids.items() if named(t, pat, c["at"], "command"))}
        fk = file_key(sel.get("element"))
        if fk:
            pat = re.compile(re.escape(fk))
            signals["file"] = {"value": fk,
                               "message": sorted(k for k, t in ids.items() if named(t, pat, c["at"], "message")),
                               "command": sorted(k for k, t in ids.items() if named(t, pat, c["at"], "command"))}
        shown = t3_window_chat(sel.get("app"), sel.get("window"))
        if shown:
            signals["t3window"] = sorted(k for k, t in ids.items() if threads[t]["title"] == shown[1]
                                         and projects[threads[t]["project"]]["title"] == shown[0])
        pk = pick_key(sel)
        if pk:
            prev = last_pick(pk, c["at"])
            signals["lastPick"] = {"kind": pk.split(":")[0],
                                   "chats": [k for k, t in ids.items() if t == prev] if prev else []}
        # The chat whose latest message links to this page: an agent just showed the user a link.
        host = host_of(sel.get("url"))
        if host and ("." in host or ":" in host):
            pat = port_pattern(port) if port else re.compile(re.escape(host + (path_of(sel.get("url")) or "")), re.I)
            signals["linked"] = sorted(k for k, t in ids.items() if pat.search(latest_text(t, c["at"])))
        if sel.get("app"):
            prev = last_app_pick(sel["app"], c["at"])
            signals["appPick"] = {"kind": "app", "chats": [k for k, t in ids.items() if t == prev] if prev else []}
        # A chat's own branch or worktree folder named by the window title, the page or the element.
        where = " ".join(x for x in (sel.get("window"), sel.get("url"), sel.get("element")) if x)
        if where:
            def names_chat(t):
                th = threads[t]
                b = th["branch"] or ""
                if b and b not in ("main", "master") and len(b) >= 4 and b in where:
                    return True
                wt = os.path.basename((th["worktree"] or "").rstrip("/"))
                return len(wt) >= 6 and wt in where
            signals["worktree"] = sorted(k for k, t in ids.items() if names_chat(t))
        pr = re.search(r"github\.com/([^/]+/[^/]+)/pull/(\d+)", sel.get("url") or "")
        if pr:
            want = f"github.com/{pr.group(1)}/pull/{pr.group(2)}".lower()
            signals["pullRequest"] = sorted(k for k, t in ids.items() if any(
                want in u.lower() and (at_ is None or at_ < c["at"]) for u, at_ in threads[t]["pulls"]))
        last_row = next(r for r in picked if r["thread"]["id"] == last)
        same = last_row["thread"]["project"] == c["thread"]["project"]
        # Named by a hash of the message, so a case keeps its name when the cases are made again.
        digest = hashlib.sha256(c["message"].encode()).hexdigest()
        name = digest[:10] + "-" + kind + suffix
        shot = f"shots/{name}.png"
        if not write_picture(c["src"], os.path.join(out, shot)):
            skipped["picture unreadable"] += 1
            return None
        comment = (sel.get("comment") or "")[:COMMENT_CHARS]
        n = len(chats)
        # A fixed half to tune on and a half to check on, by the message, so a move case and its
        # stay case are in the same half.
        split = "split:tune" if int(digest[:8], 16) % 2 == 0 else "split:test"
        tags = [kind, "comment" if comment else "no-comment",
                "chats<=10" if n <= 10 else ("chats11-20" if n <= 20 else "chats21-30"),
                "same-project" if (kind == "move" and same) else ("other-project" if kind == "move" else "self"),
                f"src:{sel['source']}", "app" if sel.get("app") else "no-app",
                "element" if sel.get("element") else "no-element", split, *extra_tags]
        if c["thread"]["renamed"]:
            tags.append("renamed-title")
        # A tag per signal that names a chat, to run the cases a signal can change.
        for sname, sv in signals.items():
            ks = sv if isinstance(sv, list) else (sv.get("chats") or sv.get("message") or [])
            if ks:
                tags.append(f"sig:{sname}")
        return {"name": name, "image": shot, "comment": comment or None, "app": sel.get("app"),
                "window": sel.get("window"), "host": host_of(sel.get("url")), "path": path_of(sel.get("url")),
                "element": sel.get("element"), "lastOpened": keys[last],
                "expect": keys[right_id] if right_id else "new:" + projects[c["thread"]["project"]]["title"], "tags": tags,
                "project": projects[c["thread"]["project"]]["title"], "signals": signals, "chats": chats}

    cases = []
    # Pinned cases first: ones you reported, with the right chat and the last opened chat named.
    for pin in pinned:
        case = build_pinned(pin)
        if case:
            cases.append(case)

    rng = random.Random(args.seed)
    rng.shuffle(candidates)
    used = 0
    for c in candidates:
        crng = random.Random(int(hashlib.sha256(f"{args.seed}:{c['message']}".encode()).hexdigest(), 16))
        kinds = ["move"] + (["stay"] if crng.random() < args.stay_share else [])
        others = [r for r in c["rows"] if r["thread"]["id"] != c["thread"]["id"]]
        # The wrong chat you were in: one of the five most recent other chats, by a seeded draw.
        wrong = crng.choice(others[:5])["thread"]["id"]
        for kind in kinds:
            if used >= args.max_cases:
                break
            case = build_case(c, kind, wrong if kind == "move" else c["thread"]["id"])
            if case:
                cases.append(case)
                used += 1

    if args.only_cases:
        keep = {c["name"] for c in json.load(open(args.only_cases))["cases"]}
        cases = [c for c in cases if c["name"] in keep]

    summary = {
        "generated": datetime.now(timezone.utc).isoformat(timespec="seconds"), "seed": args.seed,
        "picture messages": counts["picture messages"], "by source": dict(by_source),
        "candidates": len(candidates), "cases": len(cases),
        "move": sum(1 for c in cases if "move" in c["tags"]), "stay": sum(1 for c in cases if "stay" in c["tags"]),
        "dropped (privacy)": dict(dropped), "skipped (cannot rebuild honestly)": dict(skipped),
        "cases by project": dict(Counter(c["project"] for c in cases)),
        "work signal (selections with an app or page)": dict(work_signal),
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
