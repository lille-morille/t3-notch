#!/usr/bin/env python3
"""Writes the made-up ⌘K search cases: cases.json (text) and context.json (with a router prior).

All titles, projects and machines are made up. Run from the repo root:

    python3 -I scripts/search-eval/make-cases.py

A case names the chats it wants by title; a repeated title means its newest chat. Times are
minutes ago. States: needsyou, working, idle, none. Sections: pinned, active, settled.
"""
import json, os

HERE = os.path.dirname(os.path.abspath(__file__))

chats = []
def chat(title, project, ago, section="settled", state=None, machine=None):
    c = {"key": f"s{len(chats) + 1:02d}", "title": title, "project": project, "ago": ago, "section": section}
    if state: c["state"] = state
    if machine: c["machine"] = machine
    chats.append(c)

# The failure that started this eval: many active chats on a linked machine whose project and
# titles hold "app" (in "approval", "apply", "mapping"), and a settled chat called "Garden App"
# from an hour and a half ago. The old search listed every active match first.
waves = [
    "Wave 2 Seam Review (on mule): Approval Triggers, Guards & Contracts",
    "W4.2 Matrix & Lookup UI (on mule): Trigger Browser & Copy",
    "Wave 3a Fixes (on mule): Token Cap, Claim Token & Retries",
    "W2.1 Forms (on mule): Composable Forms & Summary",
    "Wave 1 Diff Review (on mule): Matrix, People, Seats & Grants",
    "W5.5a PDF Viewer (on mule): Wrapper & Highlight Overlays",
    "Wave 4 Seam Fixes (on mule): Auth, Acting Race & Storage",
    "W2.4 Conditions & Activity (on mule): Private Threads & Audit Log",
    "Wave 6 Rebase onto main (on mule): Merge Usertest cleanly",
    "W4.4 People & Roles UI (on mule): Delegates, Away & Access",
    "Wave 2 Integration Base (on mule): Apply W2.1 onto main",
    "W2.2 Matters (on mule): Prep, Submit & Read Capabilities",
    "Wave 7 Review Fixes (on mule): Runbook & Benchmark",
    "W4.3 Matrix Draft Editor UI (on mule): Validation & Publish",
    "Wave 5 Review (on mule): Mapping Machines & PDF Citations",
]
for i, t in enumerate(waves):
    chat(t, "harbor-approval-platform", 2330 + 9 * i, "active", machine="mule")
chat("Approve the harbor deploy", "harbor-approval-platform", 300, "active", "needsyou", "mule")

chat("Beam Project Status", "Orchard", 1, "active", "working")
chat("Meld", "Home", 2, "active", "working")
chat("Kite Launch Video - handoff", "Kite", 3, "active", "working")
chat("Continue Ledger Migration", "Ledger", 5, "active", "working")
chat("Island (main)", "Home", 8, "active", "idle")
chat("Dev context tool for apps", "Home", 10, "active", "idle")
chat("Bjørnstad: file the yearly taxes in the background", "Home", 12, "active", "idle")
chat("Jean: check flat ads and draft a reply", "No project", 20)
chat("AI Credit Usage Cost", "Orchard", 60)
chat("Kite Launch Video", "Kite", 70)
chat("Share Review Process Poster", "Orchard", 75)
chat("Garden App", "Orchard", 90)
chat("Default likes and views on", "Home", 720)
chat("Fix Dev Context Tool", "Home", 790)
chat("Ledger Migration", "Ledger", 800)
chat("Orchard Your turn log check", "Board", 960)
chat("Mirror Approval Emails", "Orchard", 1000)
chat("Assess Approval Matrix Editing", "Orchard", 1080)
chat("Correct Lisbon Payroll Leave", "Orchard", 1085)
chat("Fix default save location setting", "Home", 1200)
chat("User test: section toggles apply to all fields", "Orchard", 1260)
chat("User test: Brian Rush", "Orchard", 1300)
chat("Handover app: redesign as an inbox", "Home", 1320)
chat("Parrot Bot for personal life", "Home", 1330)
chat("Handover server: edit and reject drafts", "Home", 1460)
chat("Improve Matrix Editing UX", "Orchard", 2040)
chat("Design Approval Matrix Editing", "Orchard", 2200)
chat("Orchard Your turn log check", "Board", 2400)
chat("Ledger chat", "Ledger talks", 2460)
chat("Ledger 2026-12-08", "Ledger talks", 2520)
chat("Brookline reminder: permit photo to Ana", "Home", 2500)
chat("mule delegate smoke test", "home", 2700, "active", machine="mule")
chat("mule delegate smoke test 2", "home", 2705, machine="mule")
chat("Build a steady piano practice plan", "Home", 2900)
chat("Orchard Your turn log check", "Board", 3800)
chat("Streamline team onboarding setup", "Orchard", 3900)
chat("Resignation notice", "Orchard", 3960)
chat("Approval platform onboarding video", "Orchard", 4020)
chat("Resignation process information", "Orchard", 4080)
chat("Approval Matrix: new matrix view", "Orchard", 4100)
chat("Orchard Your turn log check", "Board", 5200)
chat("Grossmünster sketch in Blender", "Sketches", 7000)
chat("Kort oppsummert om lydbøkene", "No project", 9000)
chat("Choose a cheap VPS for agents", "No project", 11600, machine="lark")
chat("Order train ticket on 12306", "No project", 11640)
chat("Cheap VPS for agent work", "No project", 11700, machine="lark")
chat("Continue Approval Platform Role Management", "Orchard", 12000)
chat("Christmas trip to Tromsø", "Home", 14000)
chat("Remove the temporary 9011 tunnel forwarder", "Orchard", 14000)
chat("Orchard App coordinator", "Orchard", 15000)
chat("HDW-1636 agent test mode", "Orchard", 16000)
chat("Pitch explainer video", "hackday", 16100)
chat("Install tunnel for all agents", "No project", 22000)
chat("Computer use in every session", "Dotrc", 25000)
chat("Exhibit update for the review process", "Pilot", 26000)
chat("HDW-1335 matrix refactor", "Orchard", 29000)
chat("Plan React Native rewrite", "Pebble", 30000)

def key(title):
    found = [c for c in chats if c["title"] == title]
    assert found, title
    return min(found, key=lambda c: c["ago"])["key"]

cases = []
def case(cls, query, *titles):
    cases.append({"class": cls, "query": query, "want": [key(t) for t in titles]})

case("common", "app", "Garden App")
case("common", "user test", "User test: section toggles apply to all fields", "User test: Brian Rush")
case("common", "your turn", "Orchard Your turn log check")
case("common", "approval", "Mirror Approval Emails", "Approve the harbor deploy")
case("common", "matrix", "Assess Approval Matrix Editing")
case("common", "video", "Kite Launch Video - handoff")
case("common", "fix", "Fix Dev Context Tool")
case("prefix", "g", "Garden App")
case("prefix", "m", "Meld", "Mirror Approval Emails")
case("prefix", "ga", "Garden App")
case("prefix", "be", "Beam Project Status")
case("prefix", "led", "Continue Ledger Migration", "Ledger Migration")
case("prefix", "sha", "Share Review Process Poster")
case("prefix", "def", "Default likes and views on")
case("prefix", "han", "Handover app: redesign as an inbox", "Handover server: edit and reject drafts")
case("prefix", "garden a", "Garden App")
case("prefix", "dev c", "Dev context tool for apps")
case("prefix", "resig", "Resignation notice", "Resignation process information")
case("middle", "launch", "Kite Launch Video - handoff", "Kite Launch Video")
case("middle", "migration", "Continue Ledger Migration", "Ledger Migration")
case("middle", "credit", "AI Credit Usage Cost")
case("middle", "poster", "Share Review Process Poster")
case("middle", "payroll", "Correct Lisbon Payroll Leave")
case("middle", "inbox", "Handover app: redesign as an inbox")
case("middle", "piano", "Build a steady piano practice plan")
case("middle", "12306", "Order train ticket on 12306")
case("middle", "deploy", "Approve the harbor deploy")
case("project", "ledger", "Continue Ledger Migration")
case("project", "kite", "Kite Launch Video - handoff")
case("project-only", "dotrc", "Computer use in every session")
case("project-only", "pebble", "Plan React Native rewrite")
case("project-only", "pilot", "Exhibit update for the review process")
case("project-only", "sketches", "Grossmünster sketch in Blender")
case("project-only", "ledger talks", "Ledger chat")
case("order", "app garden", "Garden App")
case("order", "video launch", "Kite Launch Video - handoff", "Kite Launch Video")
case("order", "tool dev", "Dev context tool for apps", "Fix Dev Context Tool")
case("order", "editing matrix", "Assess Approval Matrix Editing")
case("order", "emails mirror", "Mirror Approval Emails")
case("typo", "aproval matrix", "Assess Approval Matrix Editing")
case("typo", "migartion", "Continue Ledger Migration", "Ledger Migration")
case("typo", "launhc", "Kite Launch Video - handoff", "Kite Launch Video")
case("typo", "handvoer", "Handover app: redesign as an inbox", "Handover server: edit and reject drafts")
case("typo", "brookilne", "Brookline reminder: permit photo to Ana")
case("typo", "poser", "Share Review Process Poster")
case("norwegian", "bjørnstad", "Bjørnstad: file the yearly taxes in the background")
case("norwegian", "bjornstad", "Bjørnstad: file the yearly taxes in the background")
case("norwegian", "tromso", "Christmas trip to Tromsø")
case("norwegian", "lydbøkene", "Kort oppsummert om lydbøkene")
case("norwegian", "lydbokene", "Kort oppsummert om lydbøkene")
case("norwegian", "grossmunster", "Grossmünster sketch in Blender")
case("initials", "dct", "Dev context tool for apps")
case("initials", "fdct", "Fix Dev Context Tool")
case("initials", "klv", "Kite Launch Video - handoff", "Kite Launch Video")
case("initials", "mae", "Mirror Approval Emails")
case("initials", "hdw", "HDW-1636 agent test mode")
case("machine", "lark vps", "Choose a cheap VPS for agents", "Cheap VPS for agent work")
case("machine", "mule delegate", "mule delegate smoke test", "mule delegate smoke test 2")
case("long", "correct lisbon payroll leave", "Correct Lisbon Payroll Leave")
case("long", "fix default save location", "Fix default save location setting")
case("long", "approval platform onboarding", "Approval platform onboarding video")

with open(os.path.join(HERE, "cases.json"), "w") as f:
    json.dump({"chats": chats, "cases": cases}, f, indent=1, ensure_ascii=False)
    f.write("\n")

# Context cases: the same chats, with the router's scores for a pick (`prior`) and the user's
# earlier choices from the same place (`chosen`). Each runs with no text, then 1, 2 and 3
# letters of `word`. `harm` cases have a prior on a wrong chat.
ctx = []
def context(name, target, word, prior, chosen=()):
    ctx.append({"name": name, "target": key(target), "word": word,
                "prior": {key(t): p for t, p in prior.items()}, "chosen": [key(t) for t in chosen]})

context("sure pick", "Assess Approval Matrix Editing", "assess", {"Assess Approval Matrix Editing": 0.92, "Improve Matrix Editing UX": 0.04})
context("two close", "Garden App", "garden", {"Garden App": 0.48, "Orchard App coordinator": 0.42})
context("second place", "Mirror Approval Emails", "mirror", {"AI Credit Usage Cost": 0.55, "Mirror Approval Emails": 0.35})
context("memory", "Correct Lisbon Payroll Leave", "lisbon", {"Assess Approval Matrix Editing": 0.5, "Correct Lisbon Payroll Leave": 0.3},
        chosen=["Correct Lisbon Payroll Leave"])
context("spread", "Fix default save location setting", "save", {"Fix default save location setting": 0.2, "Fix Dev Context Tool": 0.2, "Meld": 0.2})
context("wrong, typed", "Brookline reminder: permit photo to Ana", "brookline", {"Meld": 0.9})
context("wrong, memory", "Build a steady piano practice plan", "piano", {"Island (main)": 0.85}, chosen=["Island (main)"])
context("old chat", "Remove the temporary 9011 tunnel forwarder", "tunnel", {"Remove the temporary 9011 tunnel forwarder": 0.7})
context("linked machine", "mule delegate smoke test", "delegate", {"mule delegate smoke test": 0.6, "Meld": 0.2})
context("new and old twin", "Kite Launch Video", "launch", {"Kite Launch Video": 0.8, "Kite Launch Video - handoff": 0.1})

with open(os.path.join(HERE, "context.json"), "w") as f:
    json.dump({"chats": chats, "cases": ctx}, f, indent=1, ensure_ascii=False)
    f.write("\n")
print(f"{len(chats)} chats, {len(cases)} text cases, {len(ctx)} context cases")
