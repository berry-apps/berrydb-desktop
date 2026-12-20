#!/bin/sh
# Runs the app's signed berrydb-ssh-supervisor inside the App Sandbox and has
# it start /usr/bin/ssh -G on a configuration in the sandbox's temporary
# folder, as a tunnel on the system ssh engine starts ssh. Fails when the
# sandbox keeps the supervisor or ssh from starting, ssh cannot read the
# file or rejects it, or ssh does not print every line of the expected file.
# `ssh -G` prints the settings ssh would use and opens no connection.
#
# The supervisor carries com.apple.security.inherit and traps at launch
# unless a sandboxed process starts it, so this builds a sandboxed parent,
# scripts/sandboxed-ssh-launcher.swift, in a bundle of its own with a byte
# for byte copy of the supervisor in Contents/Helpers. The parent is signed
# ad hoc with the app's entitlements less those an ad hoc signature cannot
# hold: the application identifier, the team identifier and the keychain
# group need a provisioning profile, and the application group is the
# team's. Its sandbox is therefore that of the app's other entitlements
# with a container of its own, not the app's own sandbox.
#
# Usage: scripts/check-sandboxed-ssh.sh path/to/BerryDB.app config alias expected
set -eu

[ $# -eq 4 ] || { echo "usage: $0 path/to/BerryDB.app config alias expected" >&2; exit 64; }
APP="$1"
CONFIG="$2"
ALIAS="$3"
EXPECTED="$4"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="$APP/Contents/Helpers/berrydb-ssh-supervisor"

fail() { echo "FAIL: $*" >&2; exit 1; }

[ -x "$HELPER" ] || fail "no supervisor at $HELPER"
[ -r "$CONFIG" ] || fail "cannot read $CONFIG"
[ -s "$EXPECTED" ] || fail "no expected lines in $EXPECTED"

echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(/usr/bin/ssh -V 2>&1)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sandboxed-ssh.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# The supervisor must be the one that runs in its parent's sandbox: one
# that is not sandboxed would show nothing about the sandbox.
codesign -d --entitlements - --xml "$HELPER" > "$WORK/helper.plist" 2>/dev/null \
    || fail "$HELPER carries no entitlements"
for key in com.apple.security.app-sandbox com.apple.security.inherit; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$WORK/helper.plist" 2>/dev/null)" = "true" ] \
        || fail "$HELPER is not signed with $key"
done

BUNDLE="$WORK/SandboxedSSHCheck.app"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Helpers"
cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>dev.berrydb.sandboxed-ssh-check</string>
	<key>CFBundleExecutable</key>
	<string>launcher</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
</dict>
</plist>
PLIST
swiftc -O -o "$BUNDLE/Contents/MacOS/launcher" "$ROOT/scripts/sandboxed-ssh-launcher.swift"
ditto "$HELPER" "$BUNDLE/Contents/Helpers/berrydb-ssh-supervisor"

ENTITLEMENTS="$WORK/launcher.entitlements"
cp "$ROOT/deploy/BerryDB.entitlements" "$ENTITLEMENTS"
for key in com.apple.application-identifier com.apple.developer.team-identifier keychain-access-groups \
    com.apple.security.application-groups; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$ENTITLEMENTS" 2>/dev/null || true
done
[ "$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.app-sandbox" "$ENTITLEMENTS")" = "true" ] \
    || fail "deploy/BerryDB.entitlements does not turn the App Sandbox on"
codesign --force --sign - --options runtime --entitlements "$ENTITLEMENTS" "$BUNDLE" \
    || fail "cannot sign the launcher's bundle"
# Signing the bundle must leave the supervisor's copy as signed: the file
# that runs is the release's own.
cmp -s "$HELPER" "$BUNDLE/Contents/Helpers/berrydb-ssh-supervisor" || fail "the supervisor's copy differs"
codesign --verify --strict "$BUNDLE/Contents/Helpers/berrydb-ssh-supervisor" \
    || fail "the supervisor's copy no longer passes codesign --verify"

STATUS=0
"$BUNDLE/Contents/MacOS/launcher" "$ALIAS" < "$CONFIG" > "$WORK/out" 2> "$WORK/err" || STATUS=$?
cat "$WORK/err" >&2
if [ "$STATUS" -ne 0 ]; then
    case "$STATUS" in
        133) echo "a process trapped at launch (SIGTRAP), as a sandboxed program does outside an inherited sandbox" >&2 ;;
    esac
    fail "the sandboxed check exited with status $STATUS"
fi

MISSING=0
while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if ! grep -qxF -- "$line" "$WORK/out"; then
        echo "missing from ssh -G: $line" >&2
        MISSING=1
    fi
done < "$EXPECTED"
[ "$MISSING" -eq 0 ] || fail "ssh -G in the sandbox did not resolve $ALIAS as expected"

echo "ok: the signed supervisor ran /usr/bin/ssh -G in the App Sandbox and ssh resolved $ALIAS as expected"
