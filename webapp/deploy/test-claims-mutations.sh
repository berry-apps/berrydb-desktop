#!/usr/bin/env bash
# Tests test-claims.sh: each case copies the pages, README and Package.swift,
# breaks the copy the way the site has drifted before, and expects
# test-claims.sh to fail on it. The unbroken copy must pass, or every case
# passes trivially.
#
# Usage:  webapp/deploy/test-claims-mutations.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CHECK="$HERE/test-claims.sh"
PASS=0; FAIL=0

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

fresh_copy() {
    MISSED=0
    rm -rf "$SANDBOX/repo"
    mkdir -p "$SANDBOX/repo/webapp/public"
    cp "$REPO/webapp/index.html" "$REPO/webapp/docs.html" "$SANDBOX/repo/webapp/"
    cp -R "$REPO/webapp/public/js" "$SANDBOX/repo/webapp/public/"
    HOME_JS="$(cd "$SANDBOX/repo" && ls webapp/public/js/home.*.js)"
    cp "$REPO/README.md" "$REPO/Package.swift" "$SANDBOX/repo/"
}

expect() { # name want(pass|fail)
    local got=pass
    if [ "$MISSED" -eq 1 ]; then
        printf '  FAIL %s: the mutation changed nothing\n' "$1"; FAIL=$((FAIL + 1)); return
    fi
    bash "$CHECK" "$SANDBOX/repo" >/dev/null 2>&1 || got=fail
    if [ "$got" = "$2" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s: test-claims.sh did %s, expected it to %s\n' "$1" "$got" "$2"; FAIL=$((FAIL + 1))
    fi
}

# Applies a Perl substitution to one file of the copy and fails the case
# when it changed nothing, so a case cannot pass because its edit missed.
mutate() { # file perl-substitution
    cp "$SANDBOX/repo/$1" "$SANDBOX/before"
    perl -0777 -pi -e "$2" "$SANDBOX/repo/$1"
    cmp -s "$SANDBOX/before" "$SANDBOX/repo/$1" && MISSED=1
}

fresh_copy
expect "the committed pages pass" pass

# Every count is one too low: the state of the site while libSQL was missing.
fresh_copy
TOTAL="$(perl -0777 -ne '/const ENGINES = \[(.*?)\];/s; my $n = () = $1 =~ /\{\s*cat:/g; print $n' "$SANDBOX/repo/$HOME_JS")"
mutate README.md "s/<b>$TOTAL database engines<\\/b>/<b>$((TOTAL - 1)) database engines<\\/b>/"
expect "a stale count in the README" fail

fresh_copy
mutate webapp/docs.html "s/\\([0-9]+ Engines\\)/(eleven Engines)/"
expect "a stale count spelled out in words" fail

fresh_copy
mutate webapp/index.html "s/native client for [0-9]+ SQL, NoSQL/native client for $((TOTAL - 1)) SQL, NoSQL/"
expect "a stale count of databases with category words between" fail

fresh_copy
mutate webapp/docs.html 's/(<section id="drivers".*?<tbody[^>]*>\s*)<tr>.*?<\/tr>\s*/$1/s'
expect "an engine missing from the docs table" fail

fresh_copy
mutate README.md 's/^\| \*\*libSQL\*\*.*\n//m'
expect "an engine missing from the README matrix" fail

fresh_copy
mutate webapp/index.html 's/>All \(([0-9]+)\)</">All (" . ($1 + 1) . ")<"/e'
expect "a wrong count on the All filter" fail

fresh_copy
mutate "$HOME_JS" "s/(\\{ cat: )'sql'(, name: 'libSQL')/\${1}'doc'\$2/"
expect "an engine filed under another category than its filter count" fail

# A removed feature named again, in another case than the banned phrase.
fresh_copy
mutate webapp/docs.html "s/(<section id=\"drivers\")/<p>visual explain profiler<\\/p>\$1/"
expect "a removed feature named again" fail

fresh_copy
mutate Package.swift "s/^(\\/\\/ swift-tools-version: *)[0-9][0-9.]*/\${1}9.9/"
expect "a README Swift badge that differs from swift-tools-version" fail

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
