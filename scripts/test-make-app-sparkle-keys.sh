#!/bin/sh
# Tests the Sparkle keys scripts/make_app.sh writes into Info.plist, the
# terms of a root package that it copies into the bundle, and the source of
# FreeTDS that it puts into the App Store variant.
#
# make_app.sh itself is not run: it needs built binaries and the PostgreSQL
# tools, and it registers the bundle with LaunchServices, which a test must not
# do to the machine it runs on. Instead the block that builds SPARKLE_KEYS is
# cut out of the real script, from `SPARKLE_KEYS=""` to the `fi` that closes
# it, run with a test key, and the result parsed as a property list with
# plutil. A refactor that moves the keys elsewhere fails here, loudly, rather
# than letting the check pass on nothing. The blocks of the terms and of the
# source are cut out in the same way.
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

awk '
    /^if \[ -n "\$\{BERRYDB_PACKAGE_TERMS:-\}" \]; then$/ { inside = 1 }
    inside { print }
    inside && /^fi$/ { exit }
' "$SCRIPT" > "$TMP/terms.sh"
RESOURCES="$TMP/BerryDB.app/Contents/Resources"
mkdir -p "$RESOURCES" "$TMP/a package"
echo "Terms of a package." > "$TMP/a package/TERMS.txt"
# package_terms <BERRYDB_PACKAGE_TERMS>: runs the block as make_app.sh does.
package_terms() { BERRYDB_PACKAGE_TERMS="$1" APP="$TMP/BerryDB.app" sh -euc '. "$1"' sh "$TMP/terms.sh" 2>/dev/null; }

package_terms "" && [ -s "$TMP/terms.sh" ] && [ -z "$(ls "$RESOURCES")" ] \
    && pass "a bundle has no terms of a package unless they are named" \
    || fail "a bundle has no terms of a package unless they are named" "$(cat "$TMP/terms.sh"; ls "$RESOURCES")"
package_terms "$TMP/a package/TERMS.txt" && cmp -s "$TMP/a package/TERMS.txt" "$RESOURCES/TERMS.txt" \
    && pass "the terms that are named are in Contents/Resources" \
    || fail "the terms that are named are in Contents/Resources" "$(ls "$RESOURCES")"
package_terms "$TMP/a package/none.txt" \
    && fail "terms that are named but missing stop the packaging" "exit=0" \
    || pass "terms that are named but missing stop the packaging"
awk '
    /^if \[ "\$\{BERRYDB_APP_STORE:-\}" = 1 \] && \[ "\$EMBEDDED_FREETDS" = 1 \]; then$/ { inside = 1 }
    inside { print }
    inside && /^fi$/ { exit }
' "$SCRIPT" > "$TMP/source.sh"
# The block runs from the repository, with a stub in place of the download.
mkdir "$TMP/stubs"
printf '[ -z "${NO_SOURCE:-}" ] || exit 1\n[ "$1" = --library ] && echo archive > "$2/freetds.tar.bz2"\n' > "$TMP/stubs/fetch-freetds-source.sh"
# freetds_source <BERRYDB_APP_STORE> <EMBEDDED_FREETDS>: runs the block, with
# BERRYDB_NATIVE_LIBS unless NO_LIBS is set.
freetds_source() {
    rm -rf "$RESOURCES/FreeTDS-source"
    (cd "$(dirname "$SCRIPT")/.." && BERRYDB_APP_STORE="$1" EMBEDDED_FREETDS="$2" \
        BERRYDB_NATIVE_LIBS="${NO_LIBS-/libraries}" APP="$TMP/BerryDB.app" \
        sh -euc '. "$1"' "$TMP/stubs/make_app.sh" "$TMP/source.sh")
}
freetds_source 1 1 && [ -s "$RESOURCES/FreeTDS-source/freetds.tar.bz2" ] \
    && sh "$RESOURCES/FreeTDS-source/scripts/build-native-libs.sh" --check-pins >/dev/null \
    && pass "the App Store variant carries the source of FreeTDS, with all that its build script reads" \
    || fail "the App Store variant carries the source of FreeTDS, with all that its build script reads" "$(cat "$TMP/source.sh"; ls -R "$RESOURCES")"
freetds_source "" 1 && [ ! -e "$RESOURCES/FreeTDS-source" ] \
    && pass "the download does not carry the source" || fail "the download does not carry the source" "$(ls "$RESOURCES")"
freetds_source 1 0 && [ ! -e "$RESOURCES/FreeTDS-source" ] \
    && pass "a bundle without FreeTDS carries no source" || fail "a bundle without FreeTDS carries no source" "$(ls "$RESOURCES")"
OUT="$( (NO_LIBS=""; freetds_source 1 1) 2>&1)" && CODE=0 || CODE=$?
case "$CODE $OUT" in
    0*) fail "the App Store variant is not packaged with another FreeTDS than the built one" "exit=0" ;;
    *BERRYDB_NATIVE_LIBS*) pass "the App Store variant is not packaged with another FreeTDS than the built one" ;;
    *) fail "the App Store variant is not packaged with another FreeTDS than the built one" "$OUT" ;;
esac
NO_SOURCE=1 freetds_source 1 1 \
    && fail "a source that cannot be fetched stops the packaging" "exit=0" \
    || pass "a source that cannot be fetched stops the packaging"

# What is added after the signature breaks it.
terms_line="$(grep -n 'cp "\$BERRYDB_PACKAGE_TERMS"' "$SCRIPT" | cut -d: -f1)"
sign_line="$(grep -n '^codesign ' "$SCRIPT" | head -1 | cut -d: -f1)"
[ "${terms_line:-0}" -gt 0 ] && [ "$terms_line" -lt "${sign_line:-0}" ] \
    && pass "the terms are in the bundle before it is signed" \
    || fail "the terms are in the bundle before it is signed" "terms: line $terms_line, codesign: line $sign_line"
source_line="$(grep -n 'FreeTDS-source"$' "$SCRIPT" | head -1 | cut -d: -f1)"
[ "${source_line:-0}" -gt 0 ] && [ "$source_line" -lt "${sign_line:-0}" ] \
    && pass "the source is in the bundle before it is signed" \
    || fail "the source is in the bundle before it is signed" "source: line $source_line, codesign: line $sign_line"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All make_app.sh tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
