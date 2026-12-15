#!/bin/sh
# Tests for scripts/launch-smoke.sh. Each case runs the real script against a
# fixture bundle whose executable is a small shell script, with HOME pointed at
# a temp folder so no real data folder or crash report is read.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/launch-smoke.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# $1 = body of the fixture executable (sh)
make_bundle() {
    rm -rf "$TMP/Fixture.app" "$TMP/home"
    mkdir -p "$TMP/Fixture.app/Contents/MacOS" "$TMP/home"
    cat > "$TMP/Fixture.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>SmokeFixture</string>
</dict>
</plist>
PLIST
    printf '#!/bin/sh\n%s\n' "$1" > "$TMP/Fixture.app/Contents/MacOS/SmokeFixture"
    chmod +x "$TMP/Fixture.app/Contents/MacOS/SmokeFixture"
}

# Prints the exit status of the script run with $@ as extra environment.
run_status() {
    status=0
    env HOME="$TMP/home" "$@" sh "$SCRIPT" "$TMP/Fixture.app" 2 >"$TMP/out" 2>&1 || status=$?
    echo "$status"
}

make_bundle 'echo started; exec sleep 30'
status=$(run_status CI=1)
if [ "$status" = 0 ] && grep -q "still running" "$TMP/out"; then
    pass "an app still running after the wait passes"
else
    fail "an app still running after the wait passes" "status $status: $(cat "$TMP/out")"
fi
if grep -q "started" "$TMP/out"; then
    pass "the app's output is printed"
else
    fail "the app's output is printed" "$(cat "$TMP/out")"
fi

make_bundle 'echo boom; exit 3'
status=$(run_status CI=1)
if [ "$status" = 1 ] && grep -q "exited during the wait (status 3)" "$TMP/out"; then
    pass "an app that exits during the wait fails"
else
    fail "an app that exits during the wait fails" "status $status: $(cat "$TMP/out")"
fi

make_bundle 'sleep 1; mkdir -p "$HOME/Library/Logs/DiagnosticReports"; echo report-body > "$HOME/Library/Logs/DiagnosticReports/SmokeFixture-2026.ips"; echo still-logging; exec sleep 30'
status=$(run_status CI=1)
if [ "$status" = 1 ] && grep -q "crash report was written" "$TMP/out" && grep -q "report-body" "$TMP/out"; then
    pass "a new crash report fails the run and is printed"
else
    fail "a new crash report fails the run and is printed" "status $status: $(cat "$TMP/out")"
fi

make_bundle 'echo should-not-start; exec sleep 30'
mkdir -p "$TMP/home/Library/Application Support/BerryDB"
status=0
env -u CI HOME="$TMP/home" sh "$SCRIPT" "$TMP/Fixture.app" 2 >"$TMP/out" 2>&1 || status=$?
if [ "$status" = 2 ] && ! grep -q "should-not-start" "$TMP/out"; then
    pass "a machine with a BerryDB data folder is refused outside CI"
else
    fail "a machine with a BerryDB data folder is refused outside CI" "status $status: $(cat "$TMP/out")"
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES failure(s)"
    exit 1
fi
echo "all launch-smoke tests passed"
