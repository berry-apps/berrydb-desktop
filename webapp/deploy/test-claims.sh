#!/usr/bin/env bash
# Tests that the website and README describe only what the app does.
#
# The pages used to advertise a visual EXPLAIN profiler with buffer statistics,
# a foreign-key topology canvas, live Redis TTL countdowns with memory
# estimates, CSV null-string rules and a paid plan, none of which the app had,
# with rendered screens to match. The Help menu opens docs.html, so the app
# itself pointed people at them. Each phrase below names one of those claims;
# a release that ships the feature removes its phrase here in the same change.
#
# "ER diagram" is not on the list: the AI assistant draws Mermaid ER diagrams.
#
# The README's Swift badge is the minimum toolchain, so it must match
# Package.swift's swift-tools-version and not drift from it.
#
# Needs only bash, grep and sed, so it runs on the deploy runner as well.
#
# Usage:  webapp/deploy/test-claims.sh [path/to/repository]
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
FILES=("$ROOT/webapp/index.html" "$ROOT/webapp/docs.html" "$ROOT/README.md")

PASS=0; FAIL=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
    fi
}

for f in "${FILES[@]}"; do
    [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
done

# Phrase, then the reason it is not on the site.
BANNED=(
    "Visual EXPLAIN"            "Explain shows the database's plan text as a tree, nothing more"
    "⇧⌘E"                       "no command is bound to Shift-Command-E"
    "buffer hit"                "Explain adds no buffer statistics"
    "Topology"                  "Graph Explorer is a list, not a canvas"
    "ER Graph"                  "Graph Explorer is a list, not a canvas"
    "Entity Relationship Graph" "Graph Explorer is a list, not a canvas"
    "TTL countdown"             "a key's TTL is a label read when the key opens"
    "memory estimate"           "the key browser reads no memory usage"
    "listpack"                  "the key browser reads no encoding"
    "Idle Time"                 "the key browser reads no idle time"
    "JSON value inspector"      "string values are shown as plain text"
    "null-string"               "CSV import only turns empty cells into NULL"
    "paid plan"                 "cloud AI is prepaid credit, not a subscription"
)

i=0
while [ "$i" -lt "${#BANNED[@]}" ]; do
    phrase="${BANNED[$i]}"; reason="${BANNED[$((i + 1))]}"
    hits=""
    for f in "${FILES[@]}"; do
        lines=$(grep -n -i -F -- "$phrase" "$f" | cut -d: -f1 | tr '\n' ',' | sed 's/,$//')
        [ -n "$lines" ] && hits="$hits ${f#"$ROOT"/}:$lines"
    done
    check "no claim \"$phrase\" ($reason)" "" "${hits# }"
    i=$((i + 2))
done

# swiftBadgeMatchesToolsVersion
TOOLS=$(sed -n '1s#^// swift-tools-version: *\([0-9][0-9.]*\).*#\1#p' "$ROOT/Package.swift")
BADGE=$(grep -o 'img.shields.io/badge/Swift-[0-9][0-9.]*' "$ROOT/README.md" | head -1 | sed 's#.*/Swift-##')
check "README Swift badge matches swift-tools-version" "${TOOLS:-<none>}" "${BADGE:-<none>}"

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
