#!/usr/bin/env bash
# Tests for scripts/fetch-freetds-source.sh. Each case runs a copy of the real
# script in a throwaway repository whose deploy/ pins a fixture FreeTDS
# version, with curl replaced by a stub on PATH that serves a small real
# tar.bz2 built here and appends its arguments to calls.log. Nothing here
# reaches the network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

VERSION=9.9.9
TARBALL="freetds-$VERSION.tar.bz2"
URL="https://www.freetds.org/files/stable/$TARBALL"

# The fixture source release and a second, different one with the same name.
mkdir -p "$TMP/src/freetds-$VERSION" "$TMP/other/freetds-$VERSION"
echo "fixture source" > "$TMP/src/freetds-$VERSION/README"
echo "tampered source" > "$TMP/other/freetds-$VERSION/README"
tar -cjf "$TMP/good.tar.bz2" -C "$TMP/src" "freetds-$VERSION"
tar -cjf "$TMP/tampered.tar.bz2" -C "$TMP/other" "freetds-$VERSION"
printf 'not an archive\n' > "$TMP/garbage.tar.bz2"
GOOD_SHA="$(shasum -a 256 "$TMP/good.tar.bz2" | awk '{print $1}')"
GARBAGE_SHA="$(shasum -a 256 "$TMP/garbage.tar.bz2" | awk '{print $1}')"

# make_sandbox <dir> — the script, its pins and the stubs.
make_sandbox() {
    local dir="$1"
    rm -rf "$dir"
    mkdir -p "$dir/scripts" "$dir/deploy" "$dir/bin" "$dir/dist"
    cp "$ROOT/scripts/fetch-freetds-source.sh" "$dir/scripts/"
    printf '%s\n' "$VERSION" > "$dir/deploy/freetds-version.txt"
    printf '# fixture digest\n%s  %s\n' "$GOOD_SHA" "$TARBALL" > "$dir/deploy/freetds-source.sha256"
    : > "$dir/calls.log"

    # curl: serves $FAKE_BODY to the -o path, or fails as a 404 would.
    cat > "$dir/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS"
[ -z "${FAKE_CURL_FAIL:-}" ] || exit 22
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; esac
  shift
done
cp "$FAKE_BODY" "$out"
STUB
    chmod +x "$dir/bin/curl"
}

# run_fetch <dir> [env assignments...] — sets OUT and CODE.
run_fetch() {
    local dir="$1"; shift
    set +e
    OUT="$(cd "$dir" && env -u BERRYDB_NATIVE_LIBS PATH="$dir/bin:$PATH" CALLS="$dir/calls.log" \
        FAKE_BODY="$TMP/good.tar.bz2" "$@" sh scripts/fetch-freetds-source.sh dist 2>&1)"
    CODE=$?
    set -e
}

expect_refused() { # expect_refused <name> <dir> <text the failure must contain>
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$3"* ]]; then
        fail "$1" "exit=$CODE but the output does not name '$3': $OUT"
    elif [ -n "$(ls -A "$2/dist")" ]; then
        fail "$1" "dist/ is not empty: $(ls -A "$2/dist")"
    else
        pass "$1"
    fi
}

echo "testing $ROOT/scripts/fetch-freetds-source.sh"

# --- The repository's own pin -------------------------------------------------

set +e
OUT="$(cd "$ROOT" && sh scripts/fetch-freetds-source.sh --check-pin 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "deploy/freetds-source.sha256 has both digests for the version deploy/freetds-version.txt pins" \
    || fail "deploy/freetds-source.sha256 has both digests for the version deploy/freetds-version.txt pins" "exit=$CODE out: $OUT"

# --- A good download ------------------------------------------------------------

D="$TMP/good"; make_sandbox "$D"
run_fetch "$D"
if [ "$CODE" -eq 0 ] && cmp -s "$TMP/good.tar.bz2" "$D/dist/$TARBALL"; then
    pass "a tarball matching the pin is saved to the destination"
else
    fail "a tarball matching the pin is saved to the destination" "exit=$CODE out: $OUT"
fi
[ "$(ls -A "$D/dist")" = "$TARBALL" ] \
    && pass "nothing but the tarball is left in the destination" \
    || fail "nothing but the tarball is left in the destination" "$(ls -A "$D/dist")"
grep -qxF "curl -fsSL --proto =https --proto-redir =https -o dist/$TARBALL.partial $URL" "$D/calls.log" \
    && pass "downloads over HTTPS only, from freetds.org, to a temporary name" \
    || fail "downloads over HTTPS only, from freetds.org, to a temporary name" "$(cat "$D/calls.log")"
[[ "$OUT" == *"$GOOD_SHA"* ]] \
    && pass "the log records the verified digest" || fail "the log records the verified digest" "$OUT"

# --- The archive without the files under the GPL ---------------------------------

LIBRARY="freetds-$VERSION-library.tar.bz2"
LEFT_OUT="$(sed -n '/^LEFT_OUT = """$/,/^"""/p' "$ROOT/scripts/fetch-freetds-source.sh" | sed '1d;$d')"
GPL_HEADER='under the terms of the GNU General Public License'
SOURCE="$TMP/release/freetds-$VERSION"
mkdir -p "$SOURCE/doc/reference" "$SOURCE/src/dblib"
for path in $LEFT_OUT; do
    mkdir -p "$SOURCE/$(dirname "$path")"
    [ -d "$SOURCE/$path" ] || echo "/* $GPL_HEADER */" > "$SOURCE/$path"
done
echo "$GPL_HEADER" > "$SOURCE/doc/reference/pool.html"
echo 'all:' > "$SOURCE/src/pool/Makefile.in"
printf '%s\n' '#!/bin/sh' "# $GPL_HEADER" '# As a special exception to it' \
    'ac_config_files="$ac_config_files src/pool/Makefile"' > "$SOURCE/configure"
chmod +x "$SOURCE/configure"
printf '%s\n' '/* under the terms of the GNU Library' ' * General Public License (LGPL) */' > "$SOURCE/src/dblib/dblib.c"

# run_library <change to the release, a command run in it>: --library in a new
# sandbox $D, with the pin $LIBRARY_SHA.
LIBRARY_SHA="$(printf '0%.0s' $(seq 64))"
run_library() {
    D="$TMP/library"; make_sandbox "$D"
    cp -Rp "$TMP/release" "$D/release"
    (cd "$D/release/freetds-$VERSION" && eval "$1")
    # Without the ._ entries that macOS's tar adds for extended attributes.
    COPYFILE_DISABLE=1 tar -cjf "$D/release.tar.bz2" -C "$D/release" "freetds-$VERSION"
    printf '%s  %s\n' "$(shasum -a 256 "$D/release.tar.bz2" | awk '{print $1}')" "$TARBALL" "$LIBRARY_SHA" "$LIBRARY" \
        > "$D/deploy/freetds-source.sha256"
    set +e
    OUT="$(cd "$D" && env -u BERRYDB_NATIVE_LIBS PATH="$D/bin:$PATH" CALLS="$D/calls.log" \
        FAKE_BODY="$D/release.tar.bz2" sh scripts/fetch-freetds-source.sh --library dist 2>&1)"
    CODE=$?
    set -e
}

run_library :
expect_refused "an archive made with another digest than the pin is refused" "$D" "not the pinned $LIBRARY_SHA"
LIBRARY_SHA="$(printf '%s\n' "$OUT" | sed -n 's/.* has SHA-256 \([0-9a-f]\{64\}\), not .*/\1/p')"
# The copy has the same files in a tar of its own, so this also shows that the
# result has the same bytes when it is made again.
run_library :
[ "$CODE" -eq 0 ] && [ "$(ls -A "$D/dist")" = "$LIBRARY" ] \
    && pass "--library leaves the archive with the pinned digest and nothing else" \
    || fail "--library leaves the archive with the pinned digest and nothing else" "exit=$CODE out: $OUT"
mkdir "$D/unpacked"
tar -xjf "$D/dist/$LIBRARY" -C "$D/unpacked"
left="$(cd "$D/unpacked/freetds-$VERSION" && find . -type f | sort | tr '\n' ' ')"
[ "$left" = "./configure ./src/dblib/dblib.c ./src/pool/Makefile.in " ] && [ -x "$D/unpacked/freetds-$VERSION/configure" ] \
    && pass "it has every file but those of the list, and configure can be run" \
    || fail "it has every file but those of the list, and configure can be run" "$left"

check_library() { OUT="$(cd "$D" && PATH="$D/bin:$PATH" CALLS="$D/calls.log" sh scripts/fetch-freetds-source.sh --check-library dist 2>&1)"; }
refuses_library() { # refuses_library <name> <text the failure must contain>
    check_library && fail "$1" "$OUT" || { [[ "$OUT" == *"$2"* ]] && pass "$1" || fail "$1" "$OUT"; }
}
: > "$D/calls.log"
check_library && pass "--check-library takes a directory with the archive" \
    || fail "--check-library takes a directory with the archive" "$OUT"
cp "$D/release.tar.bz2" "$D/dist/$TARBALL"
refuses_library "--check-library refuses the whole release" "files under the GPL"
rm "$D/dist/$TARBALL"
echo more >> "$D/dist/$LIBRARY"
refuses_library "--check-library refuses a changed archive" "$LIBRARY_SHA"
rm "$D/dist/$LIBRARY"
refuses_library "--check-library refuses a directory without the archive" "$LIBRARY is not in dist"
[ ! -s "$D/calls.log" ] && pass "--check-library downloads nothing" || fail "--check-library downloads nothing" "$(cat "$D/calls.log")"

PIN="$LIBRARY_SHA"; LIBRARY_SHA="# none"
run_library :
expect_refused "a new version without a pin is refused, with the digest to add" "$D" "add the SHA-256 of the archive made from $URL: $PIN"
LIBRARY_SHA="$PIN"

run_library 'rm src/pool/pool.h'
expect_refused "a release without a file of the list is refused" "$D" "src/pool/pool.h is not in the release"
run_library 'rm src/pool/Makefile.in'
expect_refused "a release without a file that configure reads is refused" "$D" "configure needs src/pool/Makefile.in"
run_library 'echo "/* SPDX-License-Identifier: GPL-2.0-or-later */" > src/dblib/new.c'
expect_refused "a file with a GPL tag that is not in the list is refused" "$D" "src/dblib/new.c names the GPL"
run_library 'echo "/* GNU General Public License. It uses a library under the GNU Library General Public License. */" > src/dblib/new.c'
expect_refused "a GPL header that also names the LGPL is refused" "$D" "src/dblib/new.c names the GPL"
run_library 'grep -v exception configure > new && cat new > configure && rm new'
expect_refused "a file of the build system without its exception is refused" "$D" "configure names the GPL"
run_library 'ln -s configure link'
expect_refused "a release with a link is refused" "$D" "is a link"

# --- The tarball that the build of the libraries kept -----------------------------

D="$TMP/kept"; make_sandbox "$D"; mkdir "$D/native"
kept_case() { # kept_case <name> <downloads expected>
    rm -f "$D/dist/$TARBALL"; : > "$D/calls.log"
    run_fetch "$D" BERRYDB_NATIVE_LIBS="$D/native" ${3:+"$3"}
    if [ "$CODE" -eq 0 ] && cmp -s "$TMP/good.tar.bz2" "$D/dist/$TARBALL" \
        && [ "$(grep -c '^curl ' "$D/calls.log" || true)" = "$2" ]; then
        pass "$1"
    else
        fail "$1" "exit=$CODE out: $OUT calls: $(cat "$D/calls.log")"
    fi
}
cp "$TMP/good.tar.bz2" "$D/native/$TARBALL"
kept_case "the kept tarball is taken without a network" 0 FAKE_CURL_FAIL=1
cp "$TMP/tampered.tar.bz2" "$D/native/$TARBALL"
kept_case "a kept tarball with another digest is not taken, and one is downloaded" 1
rm "$D/native/$TARBALL"
kept_case "without a kept tarball one is downloaded" 1

# --- Refusals -----------------------------------------------------------------

D="$TMP/tampered"; make_sandbox "$D"
run_fetch "$D" FAKE_BODY="$TMP/tampered.tar.bz2"
expect_refused "a tarball whose digest differs from the pin is refused" "$D" "$GOOD_SHA"

D="$TMP/unpinned"; make_sandbox "$D"
printf '9.9.10\n' > "$D/deploy/freetds-version.txt"
run_fetch "$D"
expect_refused "a version with no pinned digest is refused" "$D" "freetds-9.9.10.tar.bz2"
[ -z "$(grep '^curl ' "$D/calls.log" || true)" ] \
    && pass "nothing is downloaded without a pinned digest" \
    || fail "nothing is downloaded without a pinned digest" "$(cat "$D/calls.log")"

D="$TMP/badpin"; make_sandbox "$D"
printf 'abc123  %s\n' "$TARBALL" > "$D/deploy/freetds-source.sha256"
run_fetch "$D"
expect_refused "a malformed pinned digest is refused" "$D" "freetds-source.sha256"

D="$TMP/twopins"; make_sandbox "$D"
printf '%s  %s\n' "$(printf '0%.0s' $(seq 64))" "$TARBALL" >> "$D/deploy/freetds-source.sha256"
run_fetch "$D"
expect_refused "two digests for one tarball are refused" "$D" "freetds-source.sha256"

D="$TMP/badversion"; make_sandbox "$D"
printf '1.6;rm\n' > "$D/deploy/freetds-version.txt"
run_fetch "$D"
expect_refused "a version that is not dotted numbers is refused" "$D" "freetds-version.txt"

D="$TMP/curlfail"; make_sandbox "$D"
run_fetch "$D" FAKE_CURL_FAIL=1
expect_refused "a failed download is refused" "$D" "$TARBALL"

D="$TMP/garbage"; make_sandbox "$D"
printf '%s  %s\n' "$GARBAGE_SHA" "$TARBALL" > "$D/deploy/freetds-source.sha256"
run_fetch "$D" FAKE_BODY="$TMP/garbage.tar.bz2"
expect_refused "a file that is not a bzip2 tar archive is refused" "$D" "archive"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All fetch-freetds-source tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
