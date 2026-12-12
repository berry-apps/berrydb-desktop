#!/bin/bash
# Tests for scripts/stamp-helper-info-plist.sh, run against the real script
# and the committed MCP/Info.plist, writing into a throwaway directory.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/stamp-helper-info-plist.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }
# Prints the value only when the key exists. On a missing key plutil exits
# non-zero, and some releases print the "Could not extract value" error on
# stdout, where it would read as a value.
key() { local v; v="$(plutil -extract "$2" raw -o - "$1" 2>/dev/null)" && printf '%s' "$v"; }

echo "testing $SCRIPT"
BEFORE="$(shasum "$ROOT/MCP/Info.plist")"
PLIST="$("$SCRIPT" 1.4.0 202612121900 "$TMP/out" 2>"$TMP/err")"
CODE=$?
[ "$CODE" -eq 0 ] && [ -f "$PLIST" ] \
    && pass "stamps a copy and prints its path" \
    || fail "stamps a copy and prints its path" "exit=$CODE path='$PLIST' $(cat "$TMP/err")"
[ "$(key "$PLIST" CFBundleShortVersionString)" = 1.4.0 ] \
    && pass "the copy carries the version" \
    || fail "the copy carries the version" "$(key "$PLIST" CFBundleShortVersionString)"
[ "$(key "$PLIST" CFBundleVersion)" = 202612121900 ] \
    && pass "the copy carries the build number" \
    || fail "the copy carries the build number" "$(key "$PLIST" CFBundleVersion)"
[ "$(key "$PLIST" CFBundleIdentifier)" = dev.berrydb.mcp ] \
    && pass "the copy keeps the identifier" \
    || fail "the copy keeps the identifier" "$(key "$PLIST" CFBundleIdentifier)"
[ "$(shasum "$ROOT/MCP/Info.plist")" = "$BEFORE" ] && [ -z "$(key "$ROOT/MCP/Info.plist" CFBundleShortVersionString)" ] \
    && pass "the committed plist is left without a version" \
    || fail "the committed plist is left without a version" "unchanged=$([ "$(shasum "$ROOT/MCP/Info.plist")" = "$BEFORE" ] && echo yes || echo no) version='$(key "$ROOT/MCP/Info.plist" CFBundleShortVersionString)'"

OTHER="$("$SCRIPT" 1.4.1 202612131000 "$TMP/out" 2>/dev/null)"
[ -n "$OTHER" ] && [ "$OTHER" != "$PLIST" ] \
    && pass "another version gets another path, so the helper is relinked" \
    || fail "another version gets another path, so the helper is relinked" "$PLIST vs $OTHER"

for bad in "../1.0" "1.0/x" "1.0 beta" "" "-1"; do
    if "$SCRIPT" "$bad" 1 "$TMP/bad" >/dev/null 2>&1; then
        fail "refuses the version '$bad'" "exit 0"
    else
        pass "refuses the version '$bad'"
    fi
done
[ ! -e "$TMP/bad" ] || [ -z "$(ls -A "$TMP/bad")" ] \
    && pass "a refused version writes nothing" \
    || fail "a refused version writes nothing" "$(ls -R "$TMP/bad")"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All stamp-helper-info-plist tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
