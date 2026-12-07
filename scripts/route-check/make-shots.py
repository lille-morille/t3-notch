#!/usr/bin/env python3
"""Draws the fake screen selections for the route check as SVG and turns them into PNG with
rsvg-convert. Every window, page and log here is made up: nothing comes from a real screen.

Run: python3 -I scripts/route-check/make-shots.py
"""
import os
import subprocess
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "shots")
FONT = "-apple-system, Helvetica Neue, Helvetica, Arial, sans-serif"
MONO = "Menlo, SF Mono, monospace"


def svg(w, h, body, bg="#ffffff"):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">'
            f'<rect width="{w}" height="{h}" fill="{bg}"/>{body}</svg>')


def text(x, y, s, size=14, fill="#111", weight="normal", family=FONT, anchor="start"):
    return (f'<text x="{x}" y="{y}" font-family="{family}" font-size="{size}" fill="{fill}" '
            f'font-weight="{weight}" text-anchor="{anchor}">{escape(s)}</text>')


def rect(x, y, w, h, fill, r=0, stroke=None):
    s = f' stroke="{stroke}"' if stroke else ""
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{fill}"{s}/>'


def browser(w, h, url, tab, content, dark=False):
    bar = "#2b2b2e" if dark else "#ececee"
    field = "#3a3a3d" if dark else "#ffffff"
    ink = "#ddd" if dark else "#333"
    head = (rect(0, 0, w, 74, bar) +
            f'<circle cx="18" cy="18" r="6" fill="#ff5f57"/><circle cx="38" cy="18" r="6" fill="#febc2e"/>'
            f'<circle cx="58" cy="18" r="6" fill="#28c840"/>' +
            rect(80, 6, 220, 26, field, 7) + text(92, 24, tab, 12, ink) +
            rect(16, 40, w - 32, 26, field, 7) + text(30, 58, url, 13, ink))
    return head + f'<g transform="translate(0,74)">{content}</g>'


def terminal(w, h, title, lines):
    body = rect(0, 0, w, 28, "#2d2d2d") + text(w / 2, 19, title, 12, "#bbb", anchor="middle")
    body += ('<circle cx="16" cy="14" r="6" fill="#ff5f57"/><circle cx="36" cy="14" r="6" fill="#febc2e"/>'
             '<circle cx="56" cy="14" r="6" fill="#28c840"/>')
    y = 52
    for line, color in lines:
        body += text(14, y, line, 13, color, family=MONO)
        y += 19
    return svg(w, h, body, "#1e1e1e")


SHOTS = {}

# A. Checkout page with a rounding bug.
checkout = (text(40, 50, "Checkout", 28, weight="bold") +
            rect(40, 80, 520, 1, "#ddd") +
            text(40, 115, "Organic cotton tee  x3", 16) + text(560, 115, "$19.47", 16, anchor="end") +
            text(40, 145, "Canvas tote", 16) + text(560, 145, "$0.52", 16, anchor="end") +
            text(40, 175, "Discount (SPRING10)", 16, "#2a7") + text(560, 175, "-$1.997", 16, "#2a7", anchor="end") +
            rect(40, 195, 520, 1, "#ddd") +
            text(40, 230, "Total", 20, weight="bold") + text(560, 230, "$17.993", 20, "#c22", "bold", anchor="end") +
            rect(40, 260, 520, 48, "#111", 10) + text(300, 290, "Pay now", 17, "#fff", "bold", anchor="middle"))
SHOTS["checkout"] = svg(620, 420, browser(620, 420, "localhost:3000/checkout", "Checkout – Shop", checkout))

# B. Cargo error in a terminal.
SHOTS["cargo"] = terminal(760, 300, "devtool-cli — zsh", [
    ("$ cargo run -- --config examples/devtool.toml", "#ddd"),
    ("   Compiling devtool v0.4.0 (/Users/dev/devtool-cli)", "#7c7"),
    ("    Finished dev profile [unoptimized + debuginfo] in 2.31s", "#7c7"),
    ("     Running `target/debug/devtool --config examples/devtool.toml`", "#7c7"),
    ("Error: failed to parse config", "#f66"),
    ("", "#ddd"),
    ("Caused by:", "#f66"),
    ("    TOML parse error at line 4, column 9", "#f66"),
    ("      |", "#6af"),
    ("    4 | [profile.release", "#ddd"),
    ("      |         ^ expected `]`, found newline", "#f66"),
])

# C. Grafana-like latency panel with a spike.
pts = [40, 42, 39, 41, 43, 40, 44, 42, 120, 260, 310, 280, 150, 60, 45, 43]
poly = " ".join(f"{60 + i * 40},{300 - p * 0.75}" for i, p in enumerate(pts))
graf = (text(24, 34, "checkout-api / p95 latency (ms)", 16, "#ddd", "bold") +
        text(24, 56, "Last 1 hour   ·   env=prod", 12, "#999") +
        "".join(rect(60, 300 - v * 0.75, 640, 1, "#333") + text(52, 304 - v * 0.75, str(v), 11, "#888", anchor="end")
                for v in (0, 100, 200, 300)) +
        f'<polyline points="{poly}" fill="none" stroke="#f2a33a" stroke-width="2.5"/>' +
        rect(60, 300 - 250 * 0.75, 640, 1, "#e55") + text(700, 300 - 250 * 0.75 - 6, "threshold 250", 11, "#e55", anchor="end") +
        text(24, 340, "No alert rules fired in this range", 12, "#999"))
SHOTS["grafana"] = svg(740, 360, graf, "#181b1f")

# D. CI log with a timed-out login test.
SHOTS["ci"] = svg(820, 320, browser(820, 320, "github.com/acme/shop-api/actions/runs/88412", "CI · acme/shop-api",
    rect(0, 0, 820, 246, "#0d1117") +
    text(20, 30, "test (node 22)   ✕ failed in 4m 12s", 15, "#f85149", "bold") +
    "".join(text(20, 60 + i * 20, s, 12, c, family=MONO) for i, (s, c) in enumerate([
        ("PASS  src/orders/orders.spec.ts", "#3fb950"),
        ("PASS  src/billing/invoice.spec.ts", "#3fb950"),
        ("FAIL  src/auth/login.spec.ts", "#f85149"),
        ("  ● LoginSpec › logs in with a valid password", "#f85149"),
        ("    thrown: Exceeded timeout of 5000 ms for a test.", "#e6edf3"),
        ("    at Object.<anonymous> (src/auth/login.spec.ts:41:3)", "#8b949e"),
        ("Tests: 1 failed, 212 passed, 213 total", "#e6edf3"),
        ("Error: Process completed with exit code 1.", "#f85149"),
    ])), dark=True), "#0d1117")

# E. iOS simulator onboarding screen with a clipped button.
ios = (rect(0, 0, 330, 640, "#fff", 38, "#222") + text(165, 40, "9:41", 14, weight="bold", anchor="middle") +
       '<circle cx="165" cy="200" r="70" fill="#ffe8cc"/>' + text(165, 215, "🛍", 50, anchor="middle") +
       text(165, 330, "Welcome to Shop", 26, weight="bold", anchor="middle") +
       text(165, 362, "Save favourites and check out", 15, "#666", anchor="middle") +
       text(165, 382, "in two taps.", 15, "#666", anchor="middle") +
       '<circle cx="145" cy="430" r="4" fill="#111"/><circle cx="165" cy="430" r="4" fill="#ccc"/>'
       '<circle cx="185" cy="430" r="4" fill="#ccc"/>' +
       rect(30, 610, 270, 54, "#ff7a00", 14) + text(165, 643, "Get started", 18, "#fff", "bold", anchor="middle"))
SHOTS["ios"] = svg(330, 640, ios, "#f3f3f3")

# F. Settings page whose dark toggle is on but the page stays light.
settings = (text(40, 50, "Settings", 28, weight="bold") +
            text(40, 90, "Appearance", 18, weight="bold") +
            rect(40, 105, 520, 60, "#f6f6f6", 10) + text(60, 141, "Theme", 15) +
            rect(380, 120, 160, 30, "#e5e5e5", 15) + rect(462, 122, 76, 26, "#111", 13) +
            text(420, 140, "Light", 13, "#666", anchor="middle") + text(500, 140, "Dark", 13, "#fff", anchor="middle") +
            rect(40, 180, 520, 60, "#f6f6f6", 10) + text(60, 216, "Follow system", 15) +
            rect(500, 198, 40, 24, "#ccc", 12) + '<circle cx="512" cy="210" r="10" fill="#fff"/>' +
            text(40, 280, "Notifications", 18, weight="bold") +
            rect(40, 295, 520, 60, "#f6f6f6", 10) + text(60, 331, "Order updates by email", 15))
SHOTS["settings"] = svg(620, 460, browser(620, 460, "localhost:3000/settings", "Settings – Shop", settings))

# G. JSON response with page 2 repeating page 1.
items = ['{ "id": 1041, "status": "paid", "total": 52.10 },', '{ "id": 1040, "status": "paid", "total": 18.00 },',
         '{ "id": 1039, "status": "refunded", "total": 7.50 },', '{ "id": 1041, "status": "paid", "total": 52.10 },',
         '{ "id": 1040, "status": "paid", "total": 18.00 },']
js = (text(20, 30, '{ "page": 2, "pageSize": 3, "items": [', 13, family=MONO) +
      "".join(text(40, 52 + i * 20, s, 13, "#a31515" if i >= 3 else "#111", family=MONO) for i, s in enumerate(items)) +
      text(20, 52 + 5 * 20, '], "nextCursor": "MTA0MQ==" }', 13, family=MONO))
SHOTS["orders"] = svg(620, 260, browser(620, 260, "localhost:8080/api/orders?page=2&pageSize=3", "localhost:8080", js))

# H. Stripe-like webhook log.
wh = (text(30, 40, "Webhook attempts", 20, weight="bold") + text(30, 64, "Endpoint: https://api.shop.example/stripe/webhook", 13, "#666") +
      "".join(rect(30, 86 + i * 46, 640, 38, "#fafafa", 8) +
              text(46, 110 + i * 46, ev, 14, family=MONO) + text(360, 110 + i * 46, st, 14, col, "bold") +
              text(650, 110 + i * 46, t, 13, "#666", anchor="end")
              for i, (ev, st, col, t) in enumerate([
                  ("invoice.paid", "Failed · 500", "#d33", "08:12:44"),
                  ("invoice.paid", "Failed · 500", "#d33", "08:13:44 (retry 1)"),
                  ("invoice.paid", "Failed · timeout", "#d33", "08:15:44 (retry 2)"),
                  ("customer.updated", "Succeeded · 200", "#2a7", "08:16:02"),
              ])))
SHOTS["stripe"] = svg(700, 290, browser(700, 290, "dashboard.stripe.com/test/webhooks/we_1Qx", "Webhooks – Stripe", wh))

# I. Marketing landing page hero.
hero = (rect(0, 0, 900, 320, "#0b1020") + text(60, 110, "Build faster with the shop", 44, "#fff", "bold") +
        text(60, 160, "platform that grows with you, from your first", 44, "#fff", "bold") +
        text(60, 210, "order to your millionth customer.", 44, "#fff", "bold") +
        rect(60, 245, 170, 46, "#7c5cff", 10) + text(145, 274, "Start free", 16, "#fff", "bold", anchor="middle"))
SHOTS["hero"] = svg(900, 394, browser(900, 394, "shop.example.com", "Shop – Sell anywhere", hero))

# J. Docs site with a broken sidebar.
docs = (rect(0, 0, 230, 380, "#f7f7f8") + text(20, 34, "API Reference", 14, weight="bold") +
        "".join(text(28, 62 + i * 24, s, 13, "#333") for i, s in enumerate(
            ["Authentication", "Orders", "Orders · List orders", "Orders · Get an order", "Invoices", "Webhooks"])) +
        text(28, 62 + 2 * 24 + 6, "Orders · Create an order", 13, "#333") +
        text(270, 40, "List orders", 26, weight="bold") + text(270, 70, "GET /v1/orders", 14, "#666", family=MONO) +
        text(270, 105, "Returns a page of orders, newest first.", 14))
SHOTS["docs"] = svg(720, 454, browser(720, 454, "localhost:4321/reference/orders", "List orders · Docs", docs))

# K. A chat app message with no project context.
chat = (text(24, 40, "#general", 16, weight="bold") +
        '<circle cx="40" cy="86" r="16" fill="#8ab"/>' + text(66, 80, "Sam", 14, weight="bold") +
        text(110, 80, "10:02", 12, "#888") + text(66, 100, "hey, can you take a look when you have a minute?", 14) +
        '<circle cx="40" cy="146" r="16" fill="#c9a"/>' + text(66, 140, "Alex", 14, weight="bold") +
        text(112, 140, "10:05", 12, "#888") + text(66, 160, "sure, after lunch", 14))
SHOTS["chat"] = svg(520, 200, chat)

# L. kubectl output with a TLS secret missing.
SHOTS["kubectl"] = terminal(780, 260, "infra — zsh", [
    ("$ kubectl describe certificate shop-tls -n web", "#ddd"),
    ("Status:", "#ddd"),
    ("  Conditions:", "#ddd"),
    ("    Type:    Ready", "#ddd"),
    ("    Status:  False", "#f66"),
    ("    Reason:  DoesNotExist", "#f66"),
    ("    Message: Issuing certificate as Secret does not exist", "#f66"),
    ("Events:", "#ddd"),
    ("  Warning  Failed  cert-manager  ingress shop-web: TLS secret shop-tls not found", "#fc6"),
])

# M. Postgres migration error.
SHOTS["migration"] = terminal(780, 230, "shop-api — zsh", [
    ("$ pnpm db:migrate", "#ddd"),
    ("> drizzle-kit migrate", "#888"),
    ("Applying 0042_invoice_due_date.sql", "#ddd"),
    ("error: column \"due_date\" of relation \"invoices\" contains null values", "#f66"),
    ("  code: '23502', table: 'invoices', column: 'due_date'", "#f66"),
    ("Migration failed. Rolled back.", "#f66"),
])

# N. The shop's home page: it fits several shop-web chats equally.
grid = text(40, 50, "New in", 26, weight="bold") + "".join(
    rect(40 + (i % 3) * 180, 80 + (i // 3) * 200, 160, 130, "#eee", 10) +
    text(40 + (i % 3) * 180, 235 + (i // 3) * 200, name, 14) +
    text(40 + (i % 3) * 180, 255 + (i // 3) * 200, price, 14, "#666")
    for i, (name, price) in enumerate([("Organic cotton tee", "$6.49"), ("Canvas tote", "$0.52"), ("Wool beanie", "$12.00"),
                                       ("Linen shirt", "$24.00"), ("Rain jacket", "$58.00"), ("Socks, 3 pairs", "$9.00")]))
SHOTS["home"] = svg(620, 560, browser(620, 560, "localhost:3000/", "Shop", grid))

# O. A code editor on a README with nothing project specific.
SHOTS["readme"] = terminal(720, 220, "README.md — Visual Studio Code", [
    ("1  # Notes", "#9cdcfe"),
    ("2", "#ddd"),
    ("3  - follow up on this", "#ddd"),
    ("4  - check with the team on Monday", "#ddd"),
    ("5  - TODO: tidy up", "#ddd"),
])

# P. A field picked on a dev server page, cut to the outline as routing gets it: one label, one
# value and an edit pencil, nothing that names a project. The twin of a real miss.
field = (text(0, 9, "Title", 8, "#777") + rect(0, 12, 406, 11, "#f1f1f2") +
         text(0, 21, "Ship weekly digest", 10, "#111", "bold") +
         '<path d="M395 20 l2 -1 l6 -6 l-1 -1 l-6 6 z" fill="none" stroke="#888" stroke-width="0.8"/>')
SHOTS["boardfield"] = svg(406, 23, field, "#fafafa")

# Q. A chat app message that asks for a meeting: no chat fits, the answer is a new chat in the
# work project. R. The same kind of ask from a friend: a new chat in the personal project.
def bubble(who, lines, bg="#ffffff", ink="#1d1c1d"):
    body = rect(16, 14, 36, 36, "#c9a7e8", 6) + text(64, 28, who, 14, ink, "bold") + text(64 + 9 * len(who), 28, "11:52", 11, "#888")
    return body + "".join(text(64, 50 + i * 20, line, 14, ink) for i, line in enumerate(lines))
SHOTS["meetingwork"] = svg(560, 110, bubble("Dana Reyes", ["Hi! Could you set up a meeting with Priya and Tom on",
                                                           "Wednesday or Thursday about the Q3 roadmap? 45 min is fine."]))
SHOTS["dinnerfriend"] = svg(520, 110, bubble("Ola", ["Can you book us a table for six on Friday?",
                                                     "Somewhere near the station, around 19:00."]), "#f5f5f7")

# S. A personal page with no chat to fit: booking a passport renewal.
slots = "".join(rect(40 + (i % 4) * 130, 150 + (i // 4) * 50, 118, 38, "#e8f0fe" if i != 5 else "#1a56db", 8) +
                text(99 + (i % 4) * 130, 174 + (i // 4) * 50, t, 14, "#1a56db" if i != 5 else "#fff", anchor="middle")
                for i, t in enumerate(["Mon 09:00", "Mon 10:30", "Tue 08:15", "Tue 14:00", "Wed 11:45", "Thu 09:30",
                                       "Thu 16:00", "Fri 10:00"]))
passport = (text(40, 50, "Renew your passport", 26, weight="bold") +
            text(40, 82, "Your passport expires on 14 March 2027.", 15, "#444") +
            text(40, 128, "Choose an appointment at the passport office", 15, weight="bold") + slots +
            rect(40, 270, 200, 44, "#1a56db", 10) + text(140, 298, "Book appointment", 15, "#fff", "bold", anchor="middle"))
SHOTS["passport"] = svg(620, 420, browser(620, 420, "passport.gov.example/renew/appointment", "Passport renewal", passport))

# T. A personal page: a gym class booking.
gym = (text(40, 50, "Spin class · Saturday", 24, weight="bold") +
       text(40, 80, "Studio 2 · 45 min · 3 places left", 15, "#555") +
       "".join(rect(40, 110 + i * 56, 540, 46, "#f4f4f5", 10) + text(60, 139 + i * 56, t, 15) +
               text(560, 139 + i * 56, b, 14, "#16a34a", "bold", anchor="end")
               for i, (t, b) in enumerate([("08:00  Spin with Lea", "Book"), ("09:30  Yoga flow", "Full"),
                                           ("11:00  Strength basics", "Book")])))
SHOTS["gym"] = svg(620, 330, browser(620, 330, "fitpass.example/classes", "Classes · FitPass", gym))

# U. A work mail that fits no chat: a contract review at the company.
mail = (rect(0, 0, 760, 50, "#0f6cbd") + text(20, 32, "Outlook · Acme", 16, "#fff", "bold") +
        text(30, 92, "Re: Q3 vendor contract renewal", 20, weight="bold") +
        text(30, 120, "From: Procurement team <procurement@acme.example>", 13, "#555") +
        text(30, 160, "Hi all, legal flagged clause 7 (termination notice) in the renewal.", 14) +
        text(30, 184, "Please review the redlines and send comments by Friday.", 14) +
        text(30, 224, "Attachment: Vendor_Agreement_Q3_redline.docx", 13, "#0f6cbd"))
SHOTS["vendormail"] = svg(760, 260, mail, "#fafafa")

# V. A work chat that fits no chat: planning an office move.
teams = (rect(0, 0, 760, 46, "#464775") + text(20, 29, "Microsoft Teams · Facilities", 15, "#fff", "bold") +
         "".join(text(30, 86 + i * 46, who, 13, "#464775", "bold") + text(30, 104 + i * 46, msg, 14)
                 for i, (who, msg) in enumerate([
                     ("Marta (Facilities, Acme)", "The office move to floor 3 is on 12 January."),
                     ("Marta (Facilities, Acme)", "Can each team send its desk plan and a list of monitors?"),
                     ("Jonas", "We need two extra standing desks for our team."),
                 ])))
SHOTS["officemove"] = svg(760, 250, teams, "#f5f5f5")

for name, content in SHOTS.items():
    os.makedirs(OUT, exist_ok=True)
    src = os.path.join(OUT, name + ".svg")
    with open(src, "w") as f:
        f.write(content)
    subprocess.run(["rsvg-convert", "-z", "2", "-o", os.path.join(OUT, name + ".png"), src], check=True)
    os.remove(src)
print("made", len(SHOTS), "shots in", OUT)
