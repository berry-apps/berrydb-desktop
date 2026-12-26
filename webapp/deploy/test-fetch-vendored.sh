#!/usr/bin/env bash
# Tests fetch-vendored.sh against copies of webapp/ with the uncommitted
# vendored files removed. Downloads the real tarballs from registry.npmjs.org.
#
# Usage:  webapp/deploy/test-fetch-vendored.sh [path/to/webapp]
set -uo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBAPP="$(cd "${1:-$(dirname "$DEPLOY_DIR")}" && pwd)"

PASS=0; FAIL=0
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
COPY="$SANDBOX/webapp"

ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL %s\n' "$1"; printf '%s\n' "$2" | sed 's/^/       | /'; FAIL=$((FAIL + 1)); }

# A copy without any file git ignores under public/vendor/.
fresh_copy() {
    rm -rf "$COPY"
    rsync -a --exclude node_modules --exclude 'public/vendor/gsap' "$WEBAPP/" "$COPY/"
}

uncommitted() { # every manifest path under public/vendor/ absent from the copy
    awk -F'\t' '$1 ~ /^public\/vendor\// { print $1 }' "$COPY/deploy/third-party-assets.tsv" \
        | while IFS= read -r p; do [ -f "$COPY/$p" ] || printf '%s\n' "$p"; done
}

run() { bash "$COPY/deploy/fetch-vendored.sh" "$COPY" 2>&1; }

expect_refusal() { # description expected-message mutation
    fresh_copy
    "$3"
    local out rc
    out="$(run)"; rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -qF "$2" && [ -z "$(find "$COPY/public/vendor" -name '*.js' 2>/dev/null)" ]; then
        ok "$1"
    else
        bad "$1 (exit $rc, expected a refusal mentioning \"$2\" and no file written)" "$out"
    fi
}

echo "testing fetch-vendored.sh on copies of $WEBAPP"

fresh_copy
MISSING_BEFORE="$(uncommitted)"
if [ -z "$MISSING_BEFORE" ]; then
    bad "the copy is missing the uncommitted vendored files" "every vendored file is present"
else
    ok "the copy is missing the uncommitted vendored files"
fi

OUT="$(run)"; RC=$?
if [ "$RC" -eq 0 ] && [ -z "$(uncommitted)" ]; then ok "fetches every missing vendored file"; else bad "fetches every missing vendored file (exit $RC)" "$OUT"; fi

OUT="$(bash "$DEPLOY_DIR/test-third-party-assets.sh" "$COPY" 2>&1)"; RC=$?
if [ "$RC" -eq 0 ]; then ok "fetched files pass test-third-party-assets.sh"; else bad "fetched files pass test-third-party-assets.sh" "$OUT"; fi

OUT="$(run)"; RC=$?
if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -qF '0 file(s) fetched'; then ok "a second run fetches nothing"; else bad "a second run fetches nothing" "$OUT"; fi

m_wrong_sha() {
    perl -pi -e 's{^(public/vendor/gsap/[^\t]+\t)[0-9a-f]{64}}{$1 . ("0" x 64)}e' "$COPY/deploy/third-party-assets.tsv"
}
m_wrong_integrity() {
    # Every package entry resolved from the GSAP tarball gets a wrong sha512.
    perl -pi -e 's{("integrity": "sha512-)srBfnk4n}{${1}AAAAAAAA}' "$COPY/deploy/package-lock.json"
}
m_traversal() {
    perl -pi -e 's{^public/vendor/gsap/3\.12\.5/gsap\.min\.js\t}{public/vendor/gsap/../../../escape.js\t}' "$COPY/deploy/third-party-assets.tsv"
}
m_other_host() {
    perl -pi -e 's{https://registry\.npmjs\.org/gsap/}{https://registry.example/gsap/}' "$COPY/deploy/third-party-assets.tsv"
}

expect_refusal "refuses a file whose sha256 differs from the record" "third-party-assets.tsv records" m_wrong_sha
expect_refusal "refuses a tarball whose sha512 differs from package-lock.json" "package-lock.json records" m_wrong_integrity
expect_refusal "refuses a path outside public/vendor" "refusing path" m_traversal
expect_refusal "refuses a source outside registry.npmjs.org" "not an npm registry tarball" m_other_host

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
