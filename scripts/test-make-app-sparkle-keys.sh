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

for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
    [ "$(value "$TMP/release.plist" "$key")" = "true" ] \
        && pass "$key is the boolean true" \
        || fail "$key is the boolean true" "got: $(value "$TMP/release.plist" "$key")"
    [ "$(plutil -type "$key" "$TMP/release.plist" 2>/dev/null || true)" = "bool" ] \
        && pass "$key is stored as a bool, not a string" \
        || fail "$key is stored as a bool, not a string" "type: $(plutil -type "$key" "$TMP/release.plist" 2>&1)"
done
[ "$(value "$TMP/release.plist" SUAllowsPackageUpdates)" = "false" ] \
    && pass "SUAllowsPackageUpdates stays false" \
    || fail "SUAllowsPackageUpdates stays false" "got: $(value "$TMP/release.plist" SUAllowsPackageUpdates)"
[ "$(value "$TMP/release.plist" SUPublicEDKey)" = "dGVzdC1wdWJsaWMta2V5LXRlc3QtcHVibGljLWtleSE=" ] \
    && pass "SUPublicEDKey is the key given" \
    || fail "SUPublicEDKey is the key given" "got: $(value "$TMP/release.plist" SUPublicEDKey)"

# Both are left at Sparkle's defaults: an interval of 0, or no key rotation,
# would leave no way to reach installed copies after the update key is lost.
# make_app.sh has the reasons; a change that sets one changes this test too.
for key in SUSignedFeedFailureExpirationInterval SUAllowsKeyRotationBeforeExtraction; do
    [ "$(value "$TMP/release.plist" "$key")" = "MISSING" ] \
        && pass "$key is not set" \
        || fail "$key is not set" "got: $(value "$TMP/release.plist" "$key")"
done

# The signed feed names the app it is for; the app reads its own identifier.
APP_ID="$(sed -n 's/.*<key>CFBundleIdentifier<\/key><string>\(.*\)<\/string>.*/\1/p' "$SCRIPT")"
FEED_ID="$(sed -n 's/^BUNDLE_ID = "\(.*\)"$/\1/p' "$(dirname "$SCRIPT")/../deploy/upload-release.py")"
[ -n "$APP_ID" ] && [ "$FEED_ID" = "$APP_ID" ] \
    && pass "the feed is written for the app's bundle identifier" \
    || fail "the feed is written for the app's bundle identifier" "app '$APP_ID', feed '$FEED_ID'"

# Without a public key (a development or App Store build) no Sparkle key is
# written: Sparkle refuses SUVerifyUpdateBeforeExtraction without an EdDSA key.
plist_for "" "$TMP/dev.plist"
grep -q '<key>SU' "$TMP/dev.plist" \
    && fail "no public key: no SU key is written" "$(cat "$TMP/dev.plist")" \
    || pass "no public key: no SU key is written"

# The version is written into Info.plist unescaped. The check comes before the
# script looks for binaries, so an empty directory is enough to reach it.
mkdir "$TMP/empty"
out="$(cd "$TMP/empty" && BERRYDB_VERSION='1.4</string>' sh "$SCRIPT" 2>&1)" \
    && fail "a version that is no number is refused" "exit status 0" \
    || case "$out" in
        *"only digits and periods"*) pass "a version that is no number is refused" ;;
        *) fail "a version that is no number is refused" "got: $out" ;;
    esac

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All make_app.sh Sparkle key tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
