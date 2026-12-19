#!/usr/bin/env bash
# Tests for scripts/fetch-freetds-source.sh. Each case runs a copy of the real
# script in a throwaway repository whose deploy/ pins a fixture FreeTDS
# version, with curl and brew replaced by stubs on PATH: curl serves a small
# real tar.bz2 built here and brew prints a formula description. Nothing here
# reaches the network. Every stub appends its arguments to calls.log.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

VERSION=9.9.9
TARBALL="freetds-$VERSION.tar.bz2"
URL="https://www.freetds.org/files/stable/$TARBALL"

# The fixture source release and a second, different one with the same name.
mkdir -p "$TMP/src/freetds-$VERSION" "$TMP/other/freetds-$VERSION"
echo "fixture source" > "$TMP/src/freetds-$VERSION/README"
echo "tampered source" > "$TMP/other/freetds-$VERSION/README"
tar -cjf "$TMP/good.tar.bz2" -C "$TMP/src" "freetds-$VERSION"
tar -cjf "$TMP/tampered.tar.bz2" -C "$TMP/other" "freetds-$VERSION"
printf 'not an archive\n' > "$TMP/garbage.tar.bz2"
GOOD_SHA="$(shasum -a 256 "$TMP/good.tar.bz2" | awk '{print $1}')"
GARBAGE_SHA="$(shasum -a 256 "$TMP/garbage.tar.bz2" | awk '{print $1}')"

# make_sandbox <dir> — the script, its pins and the stubs.
make_sandbox() {
    local dir="$1"
    rm -rf "$dir"
    mkdir -p "$dir/scripts" "$dir/deploy" "$dir/bin" "$dir/dist"
    cp "$ROOT/scripts/fetch-freetds-source.sh" "$dir/scripts/"
    printf '%s\n' "$VERSION" > "$dir/deploy/freetds-version.txt"
    printf '# fixture digest\n%s  %s\n' "$GOOD_SHA" "$TARBALL" > "$dir/deploy/freetds-source.sha256"
    : > "$dir/calls.log"

    # curl: serves $FAKE_BODY to the -o path, or fails as a 404 would.
    cat > "$dir/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS"
[ -z "${FAKE_CURL_FAIL:-}" ] || exit 22
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; esac
  shift
done
cp "$FAKE_BODY" "$out"
STUB

    # brew info --json=v2 freetds: the formula as Homebrew describes it.
    cat > "$dir/bin/brew" <<'STUB'
#!/bin/bash
echo "brew $*" >> "$CALLS"
[ "$*" = "info --json=v2 freetds" ] || exit 1
if [ -n "${FAKE_BREW_NO_PATCH_KEYS:-}" ]; then
  extra=""
else
  patches="${FAKE_BREW_PATCHES:-[]}"
  local_patches="${FAKE_BREW_LOCAL_PATCHES:-}"
  [ -n "$local_patches" ] || local_patches='{}'
  extra=",\"patches\":$patches,\"local_patch_checksums\":$local_patches"
fi
printf '{"formulae":[{"name":"freetds","versions":{"stable":"%s"},"urls":{"stable":{"url":"%s","checksum":"%s"}},"revision":%s%s}],"casks":[]}\n' \
  "$FAKE_BREW_VERSION" "$FAKE_BREW_URL" "$FAKE_BREW_SHA" "${FAKE_BREW_REVISION:-0}" "$extra"
STUB
    chmod +x "$dir/bin/curl" "$dir/bin/brew"
}

# run_fetch <dir> [env assignments...] — sets OUT and CODE.
run_fetch() {
    local dir="$1"; shift
    set +e
    OUT="$(cd "$dir" && env PATH="$dir/bin:$PATH" CALLS="$dir/calls.log" \
        FAKE_BODY="$TMP/good.tar.bz2" FAKE_BREW_VERSION="$VERSION" FAKE_BREW_URL="$URL" FAKE_BREW_SHA="$GOOD_SHA" \
        "$@" sh scripts/fetch-freetds-source.sh dist 2>&1)"
    CODE=$?
    set -e
}

expect_refused() { # expect_refused <name> <dir> <text the failure must contain>
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$3"* ]]; then
        fail "$1" "exit=$CODE but the output does not name '$3': $OUT"
    elif [ -n "$(ls -A "$2/dist")" ]; then
        fail "$1" "dist/ is not empty: $(ls -A "$2/dist")"
    else
        pass "$1"
    fi
}

echo "testing $ROOT/scripts/fetch-freetds-source.sh"

# --- The repository's own pin -------------------------------------------------

set +e
OUT="$(cd "$ROOT" && sh scripts/fetch-freetds-source.sh --check-pin 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "deploy/freetds-source.sha256 has a digest for the version deploy/freetds-version.txt pins" \
    || fail "deploy/freetds-source.sha256 has a digest for the version deploy/freetds-version.txt pins" "exit=$CODE out: $OUT"

# --- A good download ------------------------------------------------------------

D="$TMP/good"; make_sandbox "$D"
run_fetch "$D"
if [ "$CODE" -eq 0 ] && cmp -s "$TMP/good.tar.bz2" "$D/dist/$TARBALL"; then
    pass "a tarball matching the pin is saved to the destination"
else
    fail "a tarball matching the pin is saved to the destination" "exit=$CODE out: $OUT"
fi
[ "$(ls -A "$D/dist")" = "$TARBALL" ] \
    && pass "nothing but the tarball is left in the destination" \
    || fail "nothing but the tarball is left in the destination" "$(ls -A "$D/dist")"
grep -qxF "curl -fsSL --proto =https --proto-redir =https -o dist/$TARBALL.partial $URL" "$D/calls.log" \
    && pass "downloads over HTTPS only, from freetds.org, to a temporary name" \
    || fail "downloads over HTTPS only, from freetds.org, to a temporary name" "$(cat "$D/calls.log")"
[[ "$OUT" == *"$GOOD_SHA"* ]] \
    && pass "the log records the verified digest" || fail "the log records the verified digest" "$OUT"

# --- Refusals -----------------------------------------------------------------

D="$TMP/tampered"; make_sandbox "$D"
run_fetch "$D" FAKE_BODY="$TMP/tampered.tar.bz2"
expect_refused "a tarball whose digest differs from the pin is refused" "$D" "$GOOD_SHA"

D="$TMP/unpinned"; make_sandbox "$D"
printf '9.9.10\n' > "$D/deploy/freetds-version.txt"
run_fetch "$D" FAKE_BREW_VERSION=9.9.10
expect_refused "a version with no pinned digest is refused" "$D" "freetds-9.9.10.tar.bz2"
[ -z "$(grep '^curl ' "$D/calls.log" || true)" ] \
    && pass "nothing is downloaded without a pinned digest" \
    || fail "nothing is downloaded without a pinned digest" "$(cat "$D/calls.log")"

D="$TMP/badpin"; make_sandbox "$D"
printf 'abc123  %s\n' "$TARBALL" > "$D/deploy/freetds-source.sha256"
run_fetch "$D"
expect_refused "a malformed pinned digest is refused" "$D" "freetds-source.sha256"

D="$TMP/twopins"; make_sandbox "$D"
printf '%s  %s\n' "$(printf '0%.0s' $(seq 64))" "$TARBALL" >> "$D/deploy/freetds-source.sha256"
run_fetch "$D"
expect_refused "two digests for one tarball are refused" "$D" "freetds-source.sha256"

D="$TMP/badversion"; make_sandbox "$D"
printf '1.6;rm\n' > "$D/deploy/freetds-version.txt"
run_fetch "$D"
expect_refused "a version that is not dotted numbers is refused" "$D" "freetds-version.txt"

D="$TMP/brewsha"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_SHA="$(printf 'f%.0s' $(seq 64))"
expect_refused "a Homebrew formula built from another digest is refused" "$D" "Homebrew"

D="$TMP/brewversion"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_VERSION=9.9.8
expect_refused "a Homebrew formula of another version is refused" "$D" "9.9.8"

D="$TMP/brewurl"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_URL="https://mirror.example.org/$TARBALL"
expect_refused "a Homebrew formula built from another URL is refused" "$D" "mirror.example.org"

# Homebrew builds the bottle from the tarball plus any patches the formula
# applies; the published tarball alone would then not be the complete source.
D="$TMP/patched"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_PATCHES='[{"strip":"p1","url":"https://example.org/fix.diff","sha256":"00"}]'
expect_refused "a Homebrew formula that patches the source is refused" "$D" "patch"

D="$TMP/localpatch"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_LOCAL_PATCHES='{"Patches/freetds/fix.diff":"00"}'
expect_refused "a Homebrew formula with a patch kept in Homebrew is refused" "$D" "patch"

D="$TMP/nopatchkeys"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_NO_PATCH_KEYS=1
expect_refused "a formula description that does not say whether it patches is refused" "$D" "patches"

D="$TMP/revision"; make_sandbox "$D"
run_fetch "$D" FAKE_BREW_REVISION=3
[ "$CODE" -eq 0 ] && [[ "$OUT" == *"revision 3"* ]] \
    && pass "the formula revision is recorded in the log" \
    || fail "the formula revision is recorded in the log" "exit=$CODE out: $OUT"

D="$TMP/curlfail"; make_sandbox "$D"
run_fetch "$D" FAKE_CURL_FAIL=1
expect_refused "a failed download is refused" "$D" "$TARBALL"

D="$TMP/garbage"; make_sandbox "$D"
printf '%s  %s\n' "$GARBAGE_SHA" "$TARBALL" > "$D/deploy/freetds-source.sha256"
run_fetch "$D" FAKE_BODY="$TMP/garbage.tar.bz2" FAKE_BREW_SHA="$GARBAGE_SHA"
expect_refused "a file that is not a bzip2 tar archive is refused" "$D" "archive"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All fetch-freetds-source tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
