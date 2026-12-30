#!/bin/bash
# Tests for deploy/symbols.sh on tiny binaries compiled here, with the real
# dsymutil. They go through the steps between the build and the notary service
# that change the binary: install_name_tool and codesign.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# shellcheck source=deploy/symbols.sh
. "$ROOT/deploy/symbols.sh"

# build_exe <name> <exit code> [clang flags…] — leaves the object file beside
# the binary, as SwiftPM does.
build_exe() {
  local name="$1" code="$2"; shift 2
  printf 'static __attribute__((noinline)) int part(void) { return %s; } int main(void) { return part(); }\n' "$code" > "$TMP/$name.c"
  clang -mmacosx-version-min=15.0 "$@" -c -o "$TMP/$name.o" "$TMP/$name.c"
  clang -mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -o "$TMP/$name" "$TMP/$name.o"
}

# expect_refusal <name> <text of the message> <command…>
expect_refusal() {
  local name="$1" message="$2"; shift 2
  if ("$@") > "$TMP/out" 2>&1; then
    fail "$name" "it passed: $(cat "$TMP/out")"
  elif grep -qF "$message" "$TMP/out"; then
    pass "$name"
  else
    fail "$name" "$(cat "$TMP/out")"
  fi
}

build_exe BerryApp 0 -g
build_exe Other 1 -g
build_exe Plain 2
DSYM="$TMP/dist/BerryDB-1.2.3-42-direct.dSYM"
BUNDLE="$TMP/dist/BerryDB.app"

BEFORE="$(shasum "$TMP/BerryApp")"
make_symbols "$TMP/BerryApp" "$DSYM" > "$TMP/out" 2>&1 && [ -d "$DSYM" ] \
  && pass "makes the symbols, and the folder they go to" \
  || fail "makes the symbols, and the folder they go to" "$(cat "$TMP/out")"

mkdir -p "$BUNDLE/Contents/MacOS"
cp "$TMP/BerryApp" "$BUNDLE/Contents/MacOS/BerryDB"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$BUNDLE/Contents/MacOS/BerryDB" 2>/dev/null

# The lines of scripts/make_app.sh that remove the names of local symbols, cut
# out of it, since it packages a whole build.
awk '/^if \[ "\$CONFIG" = release \] && .*; then$/ { inside = 1 } inside { print } inside && /^fi$/ { exit }' \
  "$ROOT/scripts/make_app.sh" > "$TMP/strip-block.sh"
strip_for() { CONFIG="$1" APP="$2" sh -eu "$TMP/strip-block.sh" > "$TMP/out" 2>&1; }
strip_for_shown() { CONFIG=release APP="$1" sh -eu "$TMP/strip-block.sh"; }
has_local_symbol() { nm "$BUNDLE/Contents/MacOS/BerryDB" | grep ' t _part$' >/dev/null; }
strip_for debug "$BUNDLE" && has_local_symbol \
  && pass "a debug bundle keeps the names of its local symbols" \
  || fail "a debug bundle keeps the names of its local symbols" "$(cat "$TMP/out")"
BERRYDB_KEEP_LOCAL_SYMBOLS=1 strip_for release "$BUNDLE" && has_local_symbol \
  && pass "a bundle for measuring keeps them when asked" \
  || fail "a bundle for measuring keeps them when asked" "$(cat "$TMP/out")"
strip_for release "$BUNDLE" && [ -s "$TMP/strip-block.sh" ] && ! has_local_symbol \
  && pass "a release bundle has no names of local symbols" \
  || fail "a release bundle has no names of local symbols" "$(cat "$TMP/out")"
expect_refusal "packaging stops when they cannot be removed" "could not remove the local symbols" strip_for_shown "$TMP/absent"

codesign --force --options runtime --sign - "$BUNDLE/Contents/MacOS/BerryDB" 2>/dev/null
SHIPPED="$(find "$BUNDLE" -type f -exec shasum {} +)"
keep_symbols "$DSYM" "$BUNDLE/Contents/MacOS/BerryDB" > "$TMP/out" 2>&1 \
  && [ -s "$DSYM.zip" ] && [ ! -e "$DSYM" ] \
  && pass "keeps the symbols of a binary that was changed for the bundle and signed" \
  || fail "keeps the symbols of a binary that was changed for the bundle and signed" "$(cat "$TMP/out")"
[ "$(shasum "$TMP/BerryApp")" = "$BEFORE" ] && [ "$(find "$BUNDLE" -type f -exec shasum {} +)" = "$SHIPPED" ] \
  && codesign --verify --strict "$BUNDLE/Contents/MacOS/BerryDB" \
  && pass "leaves the build, the bundle and its signature as they were" \
  || fail "leaves the build, the bundle and its signature as they were" "a file changed"

mkdir "$TMP/kept"
ditto -x -k "$DSYM.zip" "$TMP/kept"
MAIN="$(nm "$TMP/BerryApp" | awk '$3 == "_main" {print $1}')"
OFFSET="$(printf '0x%x' $((0x$MAIN - 0x100000000)))"
rm "$TMP/BerryApp.o"
PLACE="$(atos -offset -o "$TMP/kept/$(basename "$DSYM")/Contents/Resources/DWARF/BerryApp" "$OFFSET" 2>&1 || true)"
grep -qF "(BerryApp.c:1)" <<<"$PLACE" \
  && pass "the zip gives the file and the line of an offset, without the object files" \
  || fail "the zip gives the file and the line of an offset, without the object files" "$PLACE"

expect_refusal "refuses a build whose object files are gone" "has no debug information" make_symbols "$TMP/BerryApp" "$DSYM"
expect_refusal "refuses a build without debug information" "has no debug information" make_symbols "$TMP/Plain" "$DSYM"
expect_refusal "refuses a binary that is not there" "dsymutil failed" make_symbols "$TMP/absent" "$DSYM"
make_symbols "$TMP/Other" "$DSYM" >/dev/null 2>&1
rm -f "$DSYM.zip"
expect_refusal "refuses the symbols of another build" "the debug symbols are of build" \
  keep_symbols "$DSYM" "$BUNDLE/Contents/MacOS/BerryDB"
expect_refusal "refuses an app without a UUID" "the debug symbols are of build" keep_symbols "$DSYM" "$TMP/Other.c"
[ ! -e "$DSYM.zip" ] \
  && pass "leaves no zip after a refusal" || fail "leaves no zip after a refusal" "$DSYM.zip exists"

if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES test(s) failed"
  exit 1
fi
echo "all tests passed"
