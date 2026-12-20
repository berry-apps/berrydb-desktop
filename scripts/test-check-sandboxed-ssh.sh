#!/bin/sh
# Tests for scripts/check-sandboxed-ssh.sh. Each case runs the real script on
# a fixture bundle holding the supervisor `swift build` made, signed ad hoc
# with the helpers' entitlements (deploy/pg-tool.entitlements) as
# deploy/sign.sh signs it with the team's identity. The script really starts
# it in the App Sandbox, and ssh -G really reads the configurations below.
#
# Usage: scripts/test-check-sandboxed-ssh.sh [path/to/berrydb-ssh-supervisor]
#        (default: .build/debug/berrydb-ssh-supervisor)
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-sandboxed-ssh.sh"
SUPERVISOR="${1:-$ROOT/.build/debug/berrydb-ssh-supervisor}"
FIXTURES="$ROOT/Packages/BerryTunnel/Tests/Fixtures/SystemSSHConfig"
[ -x "$SUPERVISOR" ] || {
    echo "no supervisor at $SUPERVISOR: run swift build --product berrydb-ssh-supervisor first" >&2
    exit 2
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

APP="$TMP/BerryDB.app"
HELPER="$APP/Contents/Helpers/berrydb-ssh-supervisor"

# $1 = entitlements file to sign the supervisor with, or empty for none.
make_app() {
    rm -rf "$APP"
    mkdir -p "$APP/Contents/Helpers"
    cp "$SUPERVISOR" "$HELPER"
    if [ -n "$1" ]; then
        codesign --force --sign - --options runtime --entitlements "$1" "$HELPER" 2>/dev/null
    else
        codesign --force --sign - --options runtime "$HELPER" 2>/dev/null
    fi
}

# Prints the exit status of the script run with $@.
run_status() {
    status=0
    sh "$SCRIPT" "$@" >"$TMP/out" 2>&1 || status=$?
    echo "$status"
}

make_app "$ROOT/deploy/pg-tool.entitlements"

status=$(run_status "$APP" "$FIXTURES/route.config" hop15 "$FIXTURES/route.expected")
if [ "$status" = 0 ] && grep -q "^ok: the signed supervisor ran /usr/bin/ssh -G in the App Sandbox" "$TMP/out" \
    && grep -q "in the App Sandbox, container .*/Library/Containers/dev.berrydb.sandboxed-ssh-check/" "$TMP/out"; then
    pass "the longest route's configuration resolves as expected inside the App Sandbox"
else
    fail "the longest route's configuration resolves as expected inside the App Sandbox" "status $status: $(cat "$TMP/out")"
fi
if grep -q "OpenSSH_" "$TMP/out"; then
    pass "the log names the ssh version it checked"
else
    fail "the log names the ssh version it checked" "$(cat "$TMP/out")"
fi

# ssh and what it starts run in the sandbox too: a `Match exec` command,
# which ssh -G runs, cannot write outside the container.
OUTSIDE="$(mktemp -d "${TMPDIR:-/tmp}/sandboxed-ssh-outside.XXXXXX")"
printf 'Match exec "touch %s/escaped"\n  User escaped\nHost hop0\n  HostName db.example.com\n' "$OUTSIDE" \
    > "$TMP/escape.config"
printf 'hostname db.example.com\n' > "$TMP/escape.expected"
status=$(run_status "$APP" "$TMP/escape.config" hop0 "$TMP/escape.expected")
if [ "$status" = 0 ] && [ ! -e "$OUTSIDE/escaped" ] && grep -q "Operation not permitted" "$TMP/out"; then
    pass "ssh runs inside the sandbox: its commands cannot write outside the container"
else
    fail "ssh runs inside the sandbox: its commands cannot write outside the container" \
        "status $status, escaped: $(ls "$OUTSIDE"): $(cat "$TMP/out")"
fi
rm -rf "$OUTSIDE"

cp "$FIXTURES/route.expected" "$TMP/more.expected"
echo "hostname elsewhere.example.com" >> "$TMP/more.expected"
status=$(run_status "$APP" "$FIXTURES/route.config" hop15 "$TMP/more.expected")
if [ "$status" = 1 ] && grep -q "missing from ssh -G: hostname elsewhere.example.com" "$TMP/out"; then
    pass "a line ssh does not print fails, named"
else
    fail "a line ssh does not print fails, named" "status $status: $(cat "$TMP/out")"
fi

printf 'Host hop0\n  NoSuchOption yes\n' > "$TMP/bad.config"
status=$(run_status "$APP" "$TMP/bad.config" hop0 "$TMP/escape.expected")
if [ "$status" = 1 ] && grep -qi "bad configuration option: nosuchoption" "$TMP/out" \
    && grep -q "exited with status 255" "$TMP/out"; then
    pass "a configuration ssh rejects fails with ssh's error"
else
    fail "a configuration ssh rejects fails with ssh's error" "status $status: $(cat "$TMP/out")"
fi

status=$(run_status "$APP" "$FIXTURES/route.config" hop16 "$FIXTURES/route.expected")
if [ "$status" = 1 ] && grep -q "exited with status 64" "$TMP/out"; then
    pass "an alias no route has is refused by the supervisor"
else
    fail "an alias no route has is refused by the supervisor" "status $status: $(cat "$TMP/out")"
fi

printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>\n' \
    > "$TMP/own-sandbox.entitlements"
for case in own-sandbox none; do
    if [ "$case" = none ]; then make_app ""; else make_app "$TMP/own-sandbox.entitlements"; fi
    status=$(run_status "$APP" "$FIXTURES/route.config" hop15 "$FIXTURES/route.expected")
    if [ "$status" = 1 ] && grep -q "is not signed with com.apple.security\|carries no entitlements" "$TMP/out" \
        && ! grep -q "sandboxed-ssh-launcher" "$TMP/out"; then
        pass "a supervisor that does not inherit the sandbox ($case) is refused before it runs"
    else
        fail "a supervisor that does not inherit the sandbox ($case) is refused before it runs" \
            "status $status: $(cat "$TMP/out")"
    fi
done

rm -rf "$APP"
status=$(run_status "$APP" "$FIXTURES/route.config" hop15 "$FIXTURES/route.expected")
if [ "$status" = 1 ] && grep -q "no supervisor at $HELPER" "$TMP/out"; then
    pass "a bundle without the supervisor fails"
else
    fail "a bundle without the supervisor fails" "status $status: $(cat "$TMP/out")"
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES failure(s)"
    exit 1
fi
echo "all check-sandboxed-ssh tests passed"
