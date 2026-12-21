#!/usr/bin/env bash
# Checks the website and README against themselves: every "<n> engines" (or
# drivers) claim equals the number of rows in the engine tables, and the
# tables agree with each other.
#
# The count is written by hand in a dozen places across three files. When
# libSQL shipped, the tables and every one of those counts kept saying 9, so a
# released engine was missing from the site. A hand-written count drifts the
# next time an engine is added, so this test compares each one with the tables.
#
# Bash and Perl without modules, like the other website checks.
#
# Usage:  webapp/deploy/test-claims.sh [path/to/repository]
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
INDEX="$ROOT/webapp/index.html"
DOCS="$ROOT/webapp/docs.html"
README="$ROOT/README.md"
for f in "$INDEX" "$DOCS" "$README"; do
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

# Rows of the engine matrix on the home page: the entries of its ENGINES array,
# which renders both the cards and the table. With a category, only that one.
index_rows() { # [category]
    CAT="${1:-}" perl -0777 -ne '
        /const ENGINES = \[(.*?)\];/s or exit;
        my $body = $1; my $cat = $ENV{CAT}; my $n = 0;
        while ($body =~ /\{\s*cat:\s*\x27([a-z]+)\x27/g) { $n++ if $cat eq "" || $1 eq $cat }
        print $n;
    ' "$INDEX"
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
' "$INDEX" "$DOCS" "$README")"
check "the pages state an engine count" "yes" "$([ -n "$CLAIMS" ] && echo yes || echo no)"
WRONG="$(printf '%s\n' "$CLAIMS" | awk -F: -v want="$ROWS" 'NF && $NF != want' | sed "s|^$ROOT/||" | tr '\n' ' ')"
check "every engine count equals the $ROWS rows of the matrix" "" "$WRONG"

# The filter buttons above the matrix carry their own counts.
button_count() { # category
    CAT="$1" perl -ne '
        my $cat = $ENV{CAT};
        print "$1\n" if /filterEngineCat\(\x27\Q$cat\E\x27[^>]*>[^<]*\(([0-9]+)\)</;
    ' "$INDEX" | head -n 1
}
check "the All filter counts every engine" "$ROWS" "$(button_count all)"
for cat in sql doc vec; do
    check "the $cat filter counts its engines" "$(index_rows "$cat")" "$(button_count "$cat")"
done

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
