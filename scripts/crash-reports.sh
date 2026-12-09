#!/usr/bin/env bash
# Lists T3 Notch's crash reports on a Mac and prints the crashing thread of each, newest first.
# Usage: scripts/crash-reports.sh [host] [count]
#   host   a Mac to read over ssh (such as leela); this Mac when left out
#   count  how many reports to print (default 5)
# It only reads ~/Library/Logs/DiagnosticReports (and its Retired folder). Nothing is sent to
# any service. The remote shell may be fish, so the command runs in `bash -lc`.
set -euo pipefail

host="${1:-}"
count="${2:-5}"
[[ "$count" =~ ^[0-9]+$ ]] || { echo "count must be a number: $count" >&2; exit 2; }

read -r -d '' reader <<'PY' || true
import glob, json, os, sys

count = int(sys.argv[1])
home = os.path.expanduser("~/Library/Logs/DiagnosticReports")
files = glob.glob(os.path.join(home, "T3Notch-*.ips")) + glob.glob(os.path.join(home, "Retired", "T3Notch-*.ips"))
files.sort(key=os.path.getmtime, reverse=True)
print(f"{len(files)} T3Notch crash reports in {home}")
for path in files[:count]:
    with open(path, encoding="utf-8", errors="replace") as f:
        head_line, _, rest = f.read().partition("\n")
    try:
        head, body = json.loads(head_line), json.loads(rest)
    except ValueError:
        print(f"\n== {os.path.basename(path)}: not a JSON report")
        continue
    exc = body.get("exception", {})
    images = body.get("usedImages", [])
    threads = body.get("threads", [])
    crashed = body.get("faultingThread")
    print(f"\n== {os.path.basename(path)}")
    print(f"   {head.get('timestamp', '?')}  {head.get('bundleID', '?')} {head.get('app_version', '?')}  {head.get('os_version', '?')}")
    print(f"   {exc.get('type', '?')} {exc.get('signal', '')}  {body.get('termination', {}).get('indicator', '')}")
    if crashed is None or crashed >= len(threads):
        print("   no crashed thread")
        continue
    thread = threads[crashed]
    print(f"   thread {crashed} {thread.get('name') or ''} {thread.get('queue') or ''}".rstrip())
    for frame in thread.get("frames", [])[:40]:
        index = frame.get("imageIndex", -1)
        image = images[index].get("name", "?") if 0 <= index < len(images) else "?"
        print(f"     {image:<28} {frame.get('symbol', hex(frame.get('imageOffset', 0)))}")
PY

if [[ -z "$host" ]]; then
  python3 - "$count" <<<"$reader"
else
  ssh "$host" "bash -lc 'python3 - $count'" <<<"$reader"
fi
