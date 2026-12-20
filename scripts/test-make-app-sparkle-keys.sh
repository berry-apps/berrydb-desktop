#!/bin/sh
# Tests the Sparkle keys scripts/make_app.sh writes into Info.plist.
#
# make_app.sh itself is not run: it needs built binaries and the PostgreSQL
# tools, and it registers the bundle with LaunchServices, which a test must not
# do to the machine it runs on. Instead the block that builds SPARKLE_KEYS is
# cut out of the real script, from `SPARKLE_KEYS=""` to the `fi` that closes
# it, run with a test key, and the result parsed as a property list with
# plutil. A refactor that moves the keys elsewhere fails here, loudly, rather
# than letting the check pass on nothing.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/make_app.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

awk '
    /^SPARKLE_KEYS=""$/ { inside = 1 }
    inside { print }
    inside && /^fi$/ { exit }
' "$SCRIPT" > "$TMP/block.sh"

if grep -q '^SPARKLE_KEYS=""$' "$TMP/block.sh" && grep -q '^fi$' "$TMP/block.sh"; then
    pass "the SPARKLE_KEYS block is found in make_app.sh"
else
    fail "the SPARKLE_KEYS block is found in make_app.sh" "got: $(cat "$TMP/block.sh")"
fi

# Runs the block with the given public key and wraps its output in a plist.
plist_for() {
    SU_PUBLIC_ED_KEY="$1" SU_FEED_URL="https://updates.example.com/appcast.xml" sh -c '
        set -eu
        . "$1"
        printf "%s\n" "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" "<plist version=\"1.0\">" "<dict>"
        printf "%s\n" "$SPARKLE_KEYS"
        printf "%s\n" "</dict>" "</plist>"
    ' sh "$TMP/block.sh" > "$2"
}

# value <plist> <key>: the key's value as plutil prints it, or MISSING.
# Some plutil versions report a missing key on standard output with exit
# status 0, so the message is matched as well as the status.
value() {
    out=$(plutil -extract "$2" raw -o - "$1" 2>/dev/null) || { echo MISSING; return; }
    case "$out" in
        *"Could not extract value"*) echo MISSING ;;
        *) printf '%s\n' "$out" ;;
    esac
}

plist_for "dGVzdC1wdWJsaWMta2V5LXRlc3QtcHVibGljLWtleSE=" "$TMP/release.plist"
plutil -lint "$TMP/release.plist" >/dev/null \
    && pass "a release build's Sparkle keys are a valid property list" \
    || fail "a release build's Sparkle keys are a valid property list" "$(cat "$TMP/release.plist")"

[ "$(value "$TMP/release.plist" SUVerifyUpdateBeforeExtraction)" = "true" ] \
    && pass "SUVerifyUpdateBeforeExtraction is the boolean true" \
    || fail "SUVerifyUpdateBeforeExtraction is the boolean true" "got: $(value "$TMP/release.plist" SUVerifyUpdateBeforeExtraction)"
[ "$(plutil -type SUVerifyUpdateBeforeExtraction "$TMP/release.plist" 2>/dev/null || true)" = "bool" ] \
    && pass "SUVerifyUpdateBeforeExtraction is stored as a bool, not a string" \
    || fail "SUVerifyUpdateBeforeExtraction is stored as a bool, not a string" "type: $(plutil -type SUVerifyUpdateBeforeExtraction "$TMP/release.plist" 2>&1)"
[ "$(value "$TMP/release.plist" SUAllowsPackageUpdates)" = "false" ] \
    && pass "SUAllowsPackageUpdates stays false" \
    || fail "SUAllowsPackageUpdates stays false" "got: $(value "$TMP/release.plist" SUAllowsPackageUpdates)"
[ "$(value "$TMP/release.plist" SUPublicEDKey)" = "dGVzdC1wdWJsaWMta2V5LXRlc3QtcHVibGljLWtleSE=" ] \
    && pass "SUPublicEDKey is the key given" \
    || fail "SUPublicEDKey is the key given" "got: $(value "$TMP/release.plist" SUPublicEDKey)"

# Signed-feed enforcement is deliberately not configured yet; a change that
# adds it has to change this test too, on purpose.
for key in SURequireSignedFeed SURequireFeedBundleIdentifier SUSignedFeedFailureExpirationInterval; do
    [ "$(value "$TMP/release.plist" "$key")" = "MISSING" ] \
        && pass "$key is not set" \
        || fail "$key is not set" "got: $(value "$TMP/release.plist" "$key")"
done

# Without a public key (a development or App Store build) no Sparkle key is
# written: Sparkle refuses SUVerifyUpdateBeforeExtraction without an EdDSA key.
plist_for "" "$TMP/dev.plist"
grep -q '<key>SU' "$TMP/dev.plist" \
    && fail "no public key: no SU key is written" "$(cat "$TMP/dev.plist")" \
    || pass "no public key: no SU key is written"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All make_app.sh Sparkle key tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
