#!/usr/bin/env bash
# Tests that the website and README describe only what the app does, and that
# they agree with themselves. Three groups of checks:
#
# 1. Removed claims. The pages used to advertise a visual EXPLAIN profiler
#    with buffer statistics, a foreign-key topology canvas, live Redis TTL
#    countdowns with memory estimates, CSV null-string rules and a paid plan,
#    none of which the app had, with rendered screens to match. The Help menu
#    opens docs.html, so the app itself pointed people at them. Each phrase
#    below names one of those claims; a release that ships the feature removes
#    its phrase here in the same change. "ER diagram" is not on the list: the
#    AI assistant draws Mermaid ER diagrams.
#
# 2. The README's Swift badge is the minimum toolchain, so it must match
#    Package.swift's swift-tools-version and not drift from it.
#
# 3. Engine counts. The count is written by hand in a dozen places across
#    three files. When libSQL shipped, the tables and every one of those counts
#    kept saying 9, so a released engine was missing from the site. A
#    hand-written count drifts the next time an engine is added, so every
#    "<n> engines" (or drivers) claim is compared with the rows of the engine
#    tables, and the tables with each other.
#
# Bash, grep, sed and Perl without modules, like the other website checks, so
# it runs on the deploy runner as well.
#
# Usage:  webapp/deploy/test-claims.sh [path/to/repository]
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
INDEX="$ROOT/webapp/index.html"
DOCS="$ROOT/webapp/docs.html"
README="$ROOT/README.md"
PACKAGE="$ROOT/Package.swift"
# The pages' own scripts, named after their content by build-assets.mjs.
SCRIPTS=("$ROOT"/webapp/public/js/*.js)
HOME_JS="$(printf '%s\n' "${SCRIPTS[@]}" | grep '/home\.[0-9a-f]*\.js$' | head -n 1)"
FILES=("$INDEX" "$DOCS" "$README" "${SCRIPTS[@]}")
for f in "${FILES[@]}" "$PACKAGE"; do
    [ -f "$f" ] || { echo "no such file: $f" >&2; exit 1; }
done

PASS=0; FAIL=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n       expected %s\n       got      %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
    fi
}

echo "testing $ROOT"

# --- Removed claims -----------------------------------------------------------

# Phrase, then the reason it is not on the site. Matched case-insensitively.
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

# --- Swift badge --------------------------------------------------------------

TOOLS=$(sed -n '1s#^// swift-tools-version: *\([0-9][0-9.]*\).*#\1#p' "$PACKAGE")
BADGE=$(grep -o 'img.shields.io/badge/Swift-[0-9][0-9.]*' "$README" | head -1 | sed 's#.*/Swift-##')
check "README Swift badge matches swift-tools-version" "${TOOLS:-<none>}" "${BADGE:-<none>}"

# --- Engine counts ------------------------------------------------------------

# Rows of the engine matrix on the home page: the entries of its ENGINES array,
# which renders both the cards and the table. With a category, only that one.
index_rows() { # [category]
    CAT="${1:-}" perl -0777 -ne '
        /const ENGINES = \[(.*?)\];/s or exit;
        my $body = $1; my $cat = $ENV{CAT}; my $n = 0;
        while ($body =~ /\{\s*cat:\s*\x27([a-z]+)\x27/g) { $n++ if $cat eq "" || $1 eq $cat }
        print $n;
    ' "$HOME_JS"
}

# Rows of the engine table in the docs page's #drivers section.
docs_rows() {
    perl -0777 -ne '
        /<section id="drivers".*?<tbody[^>]*>(.*?)<\/tbody>/s or exit;
        my $n = () = $1 =~ /<tr>/g; print $n;
    ' "$DOCS"
}

# Rows of the README's compatibility matrix: the lines that start with a bold
# engine name, up to the next rule or heading.
readme_rows() {
    perl -ne '
        $in = 1 if /^## .*Compatibility Matrix/;
        next unless $in;
        last if $seen && /^(---|## )/;
        $seen = 1, $n++ if /^\| \*\*/;
        END { print $n // 0 }
    ' "$README"
}

ROWS="$(index_rows)"
check "the home page lists engines" "yes" "$([ "${ROWS:-0}" -gt 0 ] && echo yes || echo no)"
check "the docs engine table has as many rows as the home page matrix" "$ROWS" "$(docs_rows)"
check "the README matrix has as many rows as the home page matrix" "$ROWS" "$(readme_rows)"

# Every "<n> engines", "<n> drivers" or "<n> ... databases" claim, in digits
# or words, with category words between, as in "9 Production Database
# Engines" or "9 SQL, NoSQL, key-value, and vector databases".
# Case-insensitive, and HTML comments count: a stale count in a comment is
# copied into the next edit.
CLAIMS="$(perl -ne '
    my %w = (one=>1, two=>2, three=>3, four=>4, five=>5, six=>6, seven=>7,
             eight=>8, nine=>9, ten=>10, eleven=>11, twelve=>12);
    my $words = join "|", keys %w;
    while (/\b([0-9]+|$words)\s+(?:(?:production|database|native|sql|nosql|key-value|vector|and),?\s+)*(?:engines|drivers|databases)\b/gi) {
        my $n = $1; $n = $w{lc $n} if $n !~ /^[0-9]+$/;
        print "$ARGV:$.:$n\n";
    }
    close ARGV if eof;
' "${FILES[@]}")"
check "the pages state an engine count" "yes" "$([ -n "$CLAIMS" ] && echo yes || echo no)"
WRONG="$(printf '%s\n' "$CLAIMS" | awk -F: -v want="$ROWS" 'NF && $NF != want' | sed "s|^$ROOT/||" | tr '\n' ' ')"
check "every engine count equals the $ROWS rows of the matrix" "" "$WRONG"

# The filter buttons above the matrix carry their own counts.
button_count() { # category
    CAT="$1" perl -ne '
        my $cat = $ENV{CAT};
        print "$1\n" if /data-click="filterEngineCat" data-arg="\Q$cat\E"[^>]*>[^<]*\(([0-9]+)\)</;
    ' "$INDEX" | head -n 1
}
check "the All filter counts every engine" "$ROWS" "$(button_count all)"
for cat in sql doc vec; do
    check "the $cat filter counts its engines" "$(index_rows "$cat")" "$(button_count "$cat")"
done

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
