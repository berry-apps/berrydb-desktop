#!/bin/sh
# Tests for scripts/release-values.sh. Each case runs the real script in a
# throwaway repository root with its own deploy/release-values.txt, and reads
# the values back from throwaway Info.plist files.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

KEY="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
OTHER="BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA="
mkdir -p "$TMP/scripts" "$TMP/deploy"
cp "$ROOT/scripts/release-values.sh" "$TMP/scripts/"

# values: writes the well-formed file every case starts from.
values() {
    cat > "$TMP/deploy/release-values.txt" <<EOF
# a comment

SU_PUBLIC_ED_KEY=$KEY
SU_PREVIOUS_PUBLIC_ED_KEY=
SU_FEED_URL=https://dl.example.com/appcast.xml
DOWNLOAD_BASE_URL=https://dl.example.com
BERRYDB_BACKEND_URL=https://api.example.com
BERRYDB_LICENSE_PUBLIC_KEY=$KEY
EOF
}

# run <argument...>: the script in a clean environment; sets OUT and CODE.
run() {
    set +e
    OUT="$(env -i PATH="$PATH" ${HELD:+"$HELD"} sh "$TMP/scripts/release-values.sh" "$@" 2>&1)"
    CODE=$?
    set -e
}
expect() { # expect <name> <exit code> <text the output must contain>
    if [ "$CODE" -ne "$2" ]; then fail "$1" "exit=$CODE out: $OUT"; return; fi
    case "$OUT" in *"$3"*) pass "$1" ;; *) fail "$1" "the output does not contain '$3': $OUT" ;; esac
}
HELD=""

# --- The committed file.
OUT="$(sh "$ROOT/scripts/release-values.sh" get SU_FEED_URL 2>&1)" \
    && pass "the committed file is well-formed" || fail "the committed file is well-formed" "$OUT"
BASE="$(sh "$ROOT/scripts/release-values.sh" get DOWNLOAD_BASE_URL 2>&1)"
[ "$OUT" = "$BASE/appcast.xml" ] \
    && pass "the feed is under the download address" || fail "the feed is under the download address" "$OUT, $BASE"

# --- Reading.
values
run get SU_PUBLIC_ED_KEY
expect "get prints a value" 0 "$KEY"
run get SU_PREVIOUS_PUBLIC_ED_KEY
expect "the previous key may be empty" 0 ""
run get R2_BUCKET
expect "get refuses a name the file does not hold" 1 "R2_BUCKET"
run
expect "no command is a usage error" 2 "usage"

HELD="SU_PUBLIC_ED_KEY=$OTHER"
run exec printenv SU_PUBLIC_ED_KEY
expect "exec replaces what the environment held" 0 "$KEY"
run export SU_PUBLIC_ED_KEY
expect "export refuses another value in the environment" 1 "SU_PUBLIC_ED_KEY"
HELD="SU_PUBLIC_ED_KEY=$KEY"
run export SU_PUBLIC_ED_KEY BERRYDB_BACKEND_URL
expect "export accepts the same value in the environment" 0 "export BERRYDB_BACKEND_URL='https://api.example.com'"
HELD=""

# --- A malformed file stops every command.
bad() { # bad <name> <sed expression> <text the failure must contain>
    values
    sed "$2" "$TMP/deploy/release-values.txt" > "$TMP/changed"
    cp "$TMP/changed" "$TMP/deploy/release-values.txt"
    run get DOWNLOAD_BASE_URL
    expect "$1" 1 "$3"
}
bad "a missing value fails" '/^SU_FEED_URL=/d' "SU_FEED_URL"
bad "an empty value fails" 's/^SU_PUBLIC_ED_KEY=.*/SU_PUBLIC_ED_KEY=/' "SU_PUBLIC_ED_KEY"
bad "a key that is not 32 bytes fails" 's/^BERRYDB_LICENSE_PUBLIC_KEY=.*/BERRYDB_LICENSE_PUBLIC_KEY=c2hvcnQ=/' "BERRYDB_LICENSE_PUBLIC_KEY"
bad "an http address fails" 's#^BERRYDB_BACKEND_URL=https#BERRYDB_BACKEND_URL=http#' "BERRYDB_BACKEND_URL"
bad "a quotation mark fails" "s#^SU_FEED_URL=.*#SU_FEED_URL=https://dl.example.com/'x#" "SU_FEED_URL"
bad "a line that is no known value fails" 's/^# a comment$/PATH=somewhere/' "PATH=somewhere"
values
echo "SU_PUBLIC_ED_KEY=$OTHER" >> "$TMP/deploy/release-values.txt"
run get SU_PUBLIC_ED_KEY
expect "a value given twice fails" 1 "exactly once"
values

# --- The development key signs licences for local builds, and its private half
# is no secret. No release may hold it.
DEV_KEY="QO61pbhIAIDcPXg6qAfoNzLXZWIozEEJ9offnvoc1Xk="
grep -rqF "$DEV_KEY" "$ROOT/Packages/BerryLicense/Sources" \
    && pass "the development key is the one of the app's sources" \
    || fail "the development key is the one of the app's sources" "BerryLicense holds another one; change scripts/release-values.sh and this test with it"
bad "the development key fails" "s#^BERRYDB_LICENSE_PUBLIC_KEY=.*#BERRYDB_LICENSE_PUBLIC_KEY=$DEV_KEY#" "development key"
values

# --- check-app reads the packaged Info.plist back.
app() { # app <key> <value> ...: an app whose Info.plist holds these strings
    rm -rf "$TMP/App.app"
    mkdir -p "$TMP/App.app/Contents"
    plutil -create xml1 "$TMP/App.app/Contents/Info.plist"
    while [ $# -gt 0 ]; do
        case "$2" in true) type=-bool ;; *) type=-string ;; esac
        plutil -insert "$1" "$type" "$2" "$TMP/App.app/Contents/Info.plist"
        shift 2
    done
}
SHARED="BERRYDB_BACKEND_URL https://api.example.com BERRYDB_LICENSE_PUBLIC_KEY $KEY"
SIGNED="SUVerifyUpdateBeforeExtraction true SURequireSignedFeed true SURequireFeedBundleIdentifier true"
UPDATER="SUFeedURL https://dl.example.com/appcast.xml $SIGNED"
app $SHARED $UPDATER SUPublicEDKey "$KEY"
run check-app "$TMP/App.app" developer-id
expect "an app with the file's values passes" 0 "holds the values"
run check-app "$TMP/App.app" app-store
expect "an App Store build with an updater key fails" 1 "updater"
app $SHARED $UPDATER SUPublicEDKey "$OTHER"
run check-app "$TMP/App.app" developer-id
expect "an app with another update key fails" 1 "SUPublicEDKey"
app $SHARED $SIGNED SUFeedURL https://other.example.com/appcast.xml SUPublicEDKey "$KEY"
run check-app "$TMP/App.app" developer-id
expect "an app with another feed fails" 1 "SUFeedURL"
app $SHARED $UPDATER
run check-app "$TMP/App.app" developer-id
expect "an app without the update key fails" 1 "SUPublicEDKey"
for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
    app $SHARED $UPDATER SUPublicEDKey "$KEY"
    plutil -remove "$key" "$TMP/App.app/Contents/Info.plist"
    run check-app "$TMP/App.app" developer-id
    expect "an app without $key fails" 1 "$key"
done
app $SHARED
run check-app "$TMP/App.app" app-store
expect "an App Store build with the file's values passes" 0 "holds the values"
app BERRYDB_BACKEND_URL https://other.example.com BERRYDB_LICENSE_PUBLIC_KEY "$KEY"
run check-app "$TMP/App.app" app-store
expect "an App Store build with another backend fails" 1 "BERRYDB_BACKEND_URL"
for variant in developer-id app-store; do
    case "$variant" in developer-id) COMMON="$SIGNED" ;; *) COMMON="" ;; esac
    app $COMMON BERRYDB_LICENSE_PUBLIC_KEY "$KEY"
    run check-app "$TMP/App.app" "$variant"
    expect "a $variant build without the backend address fails" 1 "BERRYDB_BACKEND_URL 'nothing'"
    app $COMMON BERRYDB_BACKEND_URL https://api.example.com
    run check-app "$TMP/App.app" "$variant"
    expect "a $variant build without the licence key fails" 1 "BERRYDB_LICENSE_PUBLIC_KEY 'nothing'"
    app $COMMON BERRYDB_BACKEND_URL http://api.example.com BERRYDB_LICENSE_PUBLIC_KEY "$KEY"
    run check-app "$TMP/App.app" "$variant"
    expect "a $variant build with an http backend address fails" 1 "BERRYDB_BACKEND_URL 'http://"
    app $COMMON BERRYDB_BACKEND_URL https://api.example.com BERRYDB_LICENSE_PUBLIC_KEY "$DEV_KEY"
    run check-app "$TMP/App.app" "$variant"
    expect "a $variant build with the development key fails" 1 "development key"
done
run check-app "$TMP/None.app" developer-id
expect "a missing Info.plist fails" 1 "missing or unreadable"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All release values tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
