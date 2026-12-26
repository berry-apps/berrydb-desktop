#!/bin/sh
# Tests for deploy/dmg.sh. Every case uses a stub hdiutil, so nothing here
# creates a disk image; the whole file runs in about a second.
set -eu
LIB="$(cd "$(dirname "$0")" && pwd)/dmg.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# A stub hdiutil: counts its calls in $TMP/count, fails the first $FAIL_BUSY
# calls with the runner's busy error, then fails with $FAIL_OTHER's message
# if set, and otherwise writes the DMG it was asked for.
STUB_DIR="$TMP/bin"; mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/hdiutil" <<'STUB_EOF'
#!/bin/sh
dir="$(dirname "$0")/.."
n=0; [ -f "$dir/count" ] && n="$(cat "$dir/count")"
echo $((n + 1)) > "$dir/count"
for last; do :; done
if [ "$n" -lt "${FAIL_BUSY:-0}" ]; then
  echo "hdiutil: create: returning 49168" >&2
  echo "hdiutil: create failed - Resource busy" >&2
  exit 1
fi
if [ -n "${FAIL_OTHER:-}" ]; then echo "hdiutil: create failed - $FAIL_OTHER" >&2; exit 1; fi
echo dmg > "$last"
STUB_EOF
chmod +x "$STUB_DIR/hdiutil"
export PATH="$STUB_DIR:$PATH" DMG_RETRY_DELAY=0 DMG_ATTEMPTS=4

run_case() { # run_case <busy failures> [other failure] -> $STATUS, $CALLS
  rm -f "$TMP/count" "$TMP/BerryDB.dmg"
  set +e
  (FAIL_BUSY="$1" FAIL_OTHER="${2:-}"; export FAIL_BUSY FAIL_OTHER; . "$LIB"; create_dmg "$TMP" "$TMP/BerryDB.dmg") > "$TMP/out" 2>&1
  STATUS=$?
  set -e
  CALLS="$(cat "$TMP/count" 2> /dev/null || echo 0)"
}

run_case 0
if [ "$STATUS" -eq 0 ] && [ "$CALLS" -eq 1 ] && [ -f "$TMP/BerryDB.dmg" ]; then pass "a clean run creates the DMG once"; else fail "a clean run creates the DMG once" "status=$STATUS calls=$CALLS"; fi

run_case 2
if [ "$STATUS" -eq 0 ] && [ "$CALLS" -eq 3 ] && [ -f "$TMP/BerryDB.dmg" ]; then pass "a busy disk is retried until the DMG is created"; else fail "a busy disk is retried until the DMG is created" "status=$STATUS calls=$CALLS"; fi

run_case 9
if [ "$STATUS" -ne 0 ] && [ "$CALLS" -eq 4 ] && grep -q "busy 4 times" "$TMP/out"; then pass "the release gives up after DMG_ATTEMPTS busy attempts"; else fail "the release gives up after DMG_ATTEMPTS busy attempts" "status=$STATUS calls=$CALLS"; fi

run_case 0 "No space left on device"
if [ "$STATUS" -ne 0 ] && [ "$CALLS" -eq 1 ] && grep -q "No space left on device" "$TMP/out"; then pass "any other failure ends at once and is shown"; else fail "any other failure ends at once and is shown" "status=$STATUS calls=$CALLS"; fi

if [ "$FAILURES" -eq 0 ]; then echo "all dmg tests passed"; else echo "$FAILURES dmg test(s) failed"; exit 1; fi
