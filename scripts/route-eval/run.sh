#!/bin/sh
# Runs the routing eval once and scores it against the previous run.
#
#   scripts/route-eval/run.sh [--route-model id] [--route-detail low|high] [--route-without message]
#
# ROUTE_EVAL_LABEL=name adds the name to the result files, so each variant keeps its own.
# Reads the cases from $T3NOTCH_ROUTE_EVAL_DIR (default ~/.local/share/t3-notch/route-eval), made by
# generate.py, and writes results/<time>.json, .log and .meta beside them. The key comes from
# T3NOTCH_ROUTE_KEY, else from the Keychain, as for --route-check. Extra arguments go to the runner.
# ROUTE_EVAL_CASES=file runs another case file, such as learned/cases.json or one collect.py made.
set -eu
umask 077
dir=${T3NOTCH_ROUTE_EVAL_DIR:-$HOME/.local/share/t3-notch/route-eval}
repo=$(cd "$(dirname "$0")/../.." && pwd)
cases=${ROUTE_EVAL_CASES:-$dir/cases.json}
[ -f "$cases" ] || { echo "no cases at $cases: run scripts/route-eval/generate.py first" >&2; exit 2; }

swift build -c release --package-path "$repo" >/dev/null
mkdir -p "$dir/results"
chmod 700 "$dir/results"
previous=$(ls -1 "$dir"/results/*.json 2>/dev/null | tail -n 1 || true)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
label=${ROUTE_EVAL_LABEL:-}
out="$dir/results/$stamp${label:+-$label}"

{
  echo "commit $(git -C "$repo" rev-parse --short HEAD)$(git -C "$repo" diff --quiet || echo ' (with changes)')"
  echo "cases sha256 $(shasum -a 256 "$cases" | cut -c1-16)"
  echo "args $*"
} > "$out.meta"

"$repo/.build/release/T3Notch" --route-check "$cases" --route-out "$out.json" "$@" > "$out.log"
head -n 1 "$out.log" >> "$out.meta"
cat "$out.meta"
tail -n 4 "$out.log"
if [ -n "$previous" ]; then
  python3 -I "$repo/scripts/route-eval/score.py" "$cases" "$out.json" --previous "$previous"
else
  python3 -I "$repo/scripts/route-eval/score.py" "$cases" "$out.json"
fi
