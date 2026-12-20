#!/bin/sh
# Tests for the bundled-helper guard in scripts/check-size.sh. The real script
# runs with SKIP_BUILD=1 from a throwaway directory holding a fixture
# dist/BerryDB.app, whose Mach-O files are tiny real binaries compiled here, so
# otool reads genuine load commands rather than mocked output. Same approach as
# scripts/test-check-minos.sh.
#
# The helper relays bytes to the app and links system libraries only. The case
# that matters most is a berrydb-mcp that still loads libsybdb from Homebrew:
# it runs on the build machine and on no user's Mac, so only a guard on the
# packaged bundle catches it.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/check-size.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

MINOS=15.0
HOMEBREW_SYBDB=/opt/homebrew/opt/freetds/lib/libsybdb.5.dylib

# A dylib exporting one symbol, recorded under install name $2.
# $1=output path $2=install name
build_dylib() {
    printf 'int sybdb_fixture(void) { return 1; }\n' > "$TMP/dylib.c"
    clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "$2" -o "$1" "$TMP/dylib.c"
}

# The embedded libsybdb carrying the version string FreeTDS compiles in, which
# is what check-size.sh reads. $1=output path $2=version, e.g. 1.6 or 1.5.20
build_versioned_sybdb() {
    printf '__attribute__((used)) static const char v[] = "freetds v%s";\nint sybdb_fixture(void) { return 1; }\n' "$2" > "$TMP/versioned.c"
    clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "@rpath/libsybdb.5.dylib" -o "$1" "$TMP/versioned.c"
}

# An embedded library the way LZ4 and Zstd build it: the release number is
# both the dylib's current version and a string compiled in, which is what
# scripts/check-bundled-library-versions.sh reads.
# $1=output path $2=version, e.g. 1.11.1
build_release_dylib() {
    printf '__attribute__((used)) static const char v[] = "%s";\nint release_fixture(void) { return 1; }\n' "$2" > "$TMP/release.c"
    clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "@rpath/$(basename "$1")" \
        -current_version "$2" -compatibility_version 1.0.0 -o "$1" "$TMP/release.c"
}

# An executable linked against the dylibs given after any linker flags.
# $1=output path, then extra clang arguments (dylib paths, -Wl,... flags).
build_exe() {
    out="$1"; shift
    printf 'int main(void) { return 0; }\n' > "$TMP/main.c"
    clang -mmacosx-version-min="$MINOS" -o "$out" "$TMP/main.c" "$@"
}

# The two libsybdb stand-ins: the embedded copy make_app.sh produces, and the
# Homebrew original whose install name a helper keeps if nothing rewrites it.
mkdir -p "$TMP/libs"
build_dylib "$TMP/libs/embedded-libsybdb.5.dylib" "@rpath/libsybdb.5.dylib"
build_dylib "$TMP/libs/homebrew-libsybdb.5.dylib" "$HOMEBREW_SYBDB"
build_dylib "$TMP/libs/libother.dylib" "@rpath/libother.dylib"

# A fixture repository root holding dist/BerryDB.app as make_app.sh lays it
# out: the main binary linking the embedded libsybdb through its rpath, a
# helper linking only system libraries, and the LGPL texts check-size.sh
# requires whenever libsybdb is linked. Prints the root.
make_repo() {
    root="$TMP/repo"
    rm -rf "$root"
    app="$root/dist/BerryDB.app/Contents"
    mkdir -p "$app/MacOS" "$app/Helpers" "$app/Frameworks" "$app/Resources"
    cp "$TMP/libs/embedded-libsybdb.5.dylib" "$app/Frameworks/libsybdb.5.dylib"
    build_exe "$app/MacOS/BerryDB" "$app/Frameworks/libsybdb.5.dylib" \
        -Wl,-rpath,@loader_path/../Frameworks
    build_exe "$app/Helpers/berrydb-mcp"
    build_exe "$app/Helpers/berrydb-ssh-supervisor"
    build_dylib "$app/Frameworks/libpq.5.dylib" "@rpath/libpq.5.dylib"
    for tool in psql pg_restore; do
        build_exe "$app/Helpers/$tool" "$app/Frameworks/libpq.5.dylib" \
            -Wl,-rpath,@executable_path/../Frameworks
    done
    : > "$app/Resources/LGPL-2.1.txt"
    : > "$app/Resources/NOTICE-FreeTDS.txt"
    echo "$root"
}

# Runs the real check-size.sh against the fixture in $1; sets OUT and CODE.
run_check() {
    set +e
    OUT="$(cd "$1" && SKIP_BUILD=1 sh "$SCRIPT" 2>&1)"
    CODE=$?
    set -e
}

echo "testing $SCRIPT"

# 1. The bundle make_app.sh produces passes. Every failing case below changes
#    one thing about this fixture, so this case is what makes their failures
#    mean something.
ROOT="$(make_repo)"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes a bundle whose helper links only system libraries" \
    || fail "passes a bundle whose helper links only system libraries" "exit=$CODE out: $OUT"

# 2. A helper still pointing at Homebrew's libsybdb fails, naming the path.
ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" "$TMP/libs/homebrew-libsybdb.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the helper links libsybdb from Homebrew" \
    || fail "fails when the helper links libsybdb from Homebrew" "exit=$CODE out: $OUT"
case "$OUT" in
    *berrydb-mcp*"$HOMEBREW_SYBDB"*) pass "failure names the helper and the Homebrew path" ;;
    *) fail "failure names the helper and the Homebrew path" "$OUT" ;;
esac

# 3. A bundle without the helper fails: the settings pane would then offer no
#    way to connect an agent.
ROOT="$(make_repo)"
rm "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the helper is missing" \
    || fail "fails when the helper is missing" "exit=$CODE out: $OUT"
case "$OUT" in
    *Contents/Helpers/berrydb-mcp*) pass "failure names the missing helper path" ;;
    *) fail "failure names the missing helper path" "$OUT" ;;
esac

# 3b. A bundle without the ssh supervisor fails: tunnel routes that sign in
#     with an RSA key, or reach a server that shares no algorithm with the
#     in-process client, would then fail with an error naming the helper.
ROOT="$(make_repo)"
rm "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-ssh-supervisor"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the ssh supervisor is missing" \
    || fail "fails when the ssh supervisor is missing" "exit=$CODE out: $OUT"
case "$OUT" in
    *Contents/Helpers/berrydb-ssh-supervisor*) pass "failure names the missing ssh supervisor path" ;;
    *) fail "failure names the missing ssh supervisor path" "$OUT" ;;
esac

# 3c. The ssh supervisor may link system libraries only, like berrydb-mcp.
ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-ssh-supervisor" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib" -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the ssh supervisor links an embedded dylib" \
    || fail "fails when the ssh supervisor links an embedded dylib" "exit=$CODE out: $OUT"
case "$OUT" in
    *berrydb-ssh-supervisor*@rpath/libsybdb.5.dylib*) pass "failure names the ssh supervisor and the dylib" ;;
    *) fail "failure names the ssh supervisor and the dylib" "$OUT" ;;
esac

# 4. The main binary's allowance does not carry over: the helper may link no
#    embedded dylib, libsybdb included, even with an rpath that finds it.
ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the helper links an embedded dylib" \
    || fail "fails when the helper links an embedded dylib" "exit=$CODE out: $OUT"
case "$OUT" in
    *berrydb-mcp*@rpath/libsybdb.5.dylib*) pass "failure names the embedded dylib" ;;
    *) fail "failure names the embedded dylib" "$OUT" ;;
esac

ROOT="$(make_repo)"
cp "$TMP/libs/libother.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the helper links another embedded dylib" \
    || fail "fails when the helper links another embedded dylib" "exit=$CODE out: $OUT"
case "$OUT" in
    *@rpath/libother.dylib*) pass "failure names the unexpected dylib" ;;
    *) fail "failure names the unexpected dylib" "$OUT" ;;
esac

# 4c. The Swift runtime in /usr/lib/swift is part of the OS and allowed. A
#     back-deployment library loaded through @rpath, such as the
#     libswiftCompatibilitySpan newer toolchains link for a macOS 15 target,
#     is not: the helper ships no copy and no rpath that finds one there.
ROOT="$(make_repo)"
build_dylib "$TMP/libs/libswiftFixture.dylib" "/usr/lib/swift/libswiftFixture.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" "$TMP/libs/libswiftFixture.dylib"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when the helper links the Swift runtime in /usr/lib/swift" \
    || fail "passes when the helper links the Swift runtime in /usr/lib/swift" "exit=$CODE out: $OUT"

ROOT="$(make_repo)"
build_dylib "$TMP/libs/libswiftCompatibilitySpan.dylib" "@rpath/libswiftCompatibilitySpan.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" "$TMP/libs/libswiftCompatibilitySpan.dylib" \
    -Wl,-rpath,/usr/lib/swift
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the helper loads a Swift back-deployment library through @rpath" \
    || fail "fails when the helper loads a Swift back-deployment library through @rpath" "exit=$CODE out: $OUT"
case "$OUT" in
    *@rpath/libswiftCompatibilitySpan.dylib*) pass "failure names the back-deployment library" ;;
    *) fail "failure names the back-deployment library" "$OUT" ;;
esac

# 7. to 9. The embedded FreeTDS must be the version deploy/freetds-version.txt
#    pins. FreeTDS 1.6 identifies itself as "freetds v1.6", with no patch
#    number, so two-part versions have to be read as well as three-part ones.
# $1=pinned version $2=version compiled into the embedded libsybdb
make_pinned_repo() {
    root="$(make_repo)"
    mkdir -p "$root/deploy"
    echo "$1" > "$root/deploy/freetds-version.txt"
    build_versioned_sybdb "$root/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib" "$2"
    echo "$root"
}

ROOT="$(make_pinned_repo 1.6 1.6)"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when the embedded two-part FreeTDS version matches the pin" \
    || fail "passes when the embedded two-part FreeTDS version matches the pin" "exit=$CODE out: $OUT"

ROOT="$(make_pinned_repo 1.5.20 1.5.20)"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when the embedded three-part FreeTDS version matches the pin" \
    || fail "passes when the embedded three-part FreeTDS version matches the pin" "exit=$CODE out: $OUT"

ROOT="$(make_pinned_repo 1.5.20 1.6)"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the embedded FreeTDS is not the pinned version" \
    || fail "fails when the embedded FreeTDS is not the pinned version" "exit=$CODE out: $OUT"
case "$OUT" in
    *"pinned=1.5.20 embedded=1.6)"*) pass "failure names both the pinned and the embedded version" ;;
    *) fail "failure names both the pinned and the embedded version" "$OUT" ;;
esac

# 10. psql linking GNU readline (as Homebrew's build does) fails, naming it.
ROOT="$(make_repo)"
build_dylib "$TMP/libs/libreadline.8.dylib" "/opt/homebrew/opt/readline/lib/libreadline.8.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/psql" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" "$TMP/libs/libreadline.8.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when psql links libreadline" \
    || fail "fails when psql links libreadline" "exit=$CODE out: $OUT"
case "$OUT" in
    *psql*libreadline*) pass "failure names psql and libreadline" ;;
    *) fail "failure names psql and libreadline" "$OUT" ;;
esac

# 10b. The readline guard on its own: psql links @rpath/libreadline, which is
#      embedded in Frameworks, has the rpath and no Homebrew path. Only the
#      libreadline rule can reject it.
ROOT="$(make_repo)"
build_dylib "$ROOT/dist/BerryDB.app/Contents/Frameworks/libreadline.8.dylib" "@rpath/libreadline.8.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/psql" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libreadline.8.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when psql links an embedded libreadline" \
    || fail "fails when psql links an embedded libreadline" "exit=$CODE out: $OUT"
case "$OUT" in
    *psql*@rpath/libreadline.8.dylib*) pass "failure names psql and the embedded libreadline" ;;
    *) fail "failure names psql and the embedded libreadline" "$OUT" ;;
esac

# 10c. pg_restore may link the embedded lz4 and zstd libraries, when they are
#      the releases deploy/ pins.
# $1=LZ4 version embedded $2=LZ4 version pinned
make_lz4_repo() {
    root="$(make_repo)"
    mkdir -p "$root/deploy"
    echo "$2" > "$root/deploy/lz4-version.txt"
    echo 1.6.0 > "$root/deploy/zstd-version.txt"
    build_release_dylib "$root/dist/BerryDB.app/Contents/Frameworks/liblz4.1.dylib" "$1"
    build_release_dylib "$root/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib" 1.6.0
    build_exe "$root/dist/BerryDB.app/Contents/Helpers/pg_restore" \
        "$root/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" \
        "$root/dist/BerryDB.app/Contents/Frameworks/liblz4.1.dylib" \
        "$root/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib" \
        -Wl,-rpath,@executable_path/../Frameworks
    echo "$root"
}
ROOT="$(make_lz4_repo 1.11.1 1.11.1)"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when pg_restore links embedded liblz4 and libzstd" \
    || fail "passes when pg_restore links embedded liblz4 and libzstd" "exit=$CODE out: $OUT"

# 10d. An embedded library that is not the pinned release fails the bundle.
ROOT="$(make_lz4_repo 1.11.2 1.11.1)"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when the embedded LZ4 is not the pinned release" \
    || fail "fails when the embedded LZ4 is not the pinned release" "exit=$CODE out: $OUT"
case "$OUT" in
    *"deploy/lz4-version.txt"*) pass "failure names the LZ4 pin" ;;
    *) fail "failure names the LZ4 pin" "$OUT" ;;
esac

# 11. pg_restore linking libpq from a Homebrew path fails.
ROOT="$(make_repo)"
build_dylib "$TMP/libs/homebrew-libpq.5.dylib" "/opt/homebrew/opt/libpq/lib/libpq.5.dylib"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/pg_restore" "$TMP/libs/homebrew-libpq.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when pg_restore links libpq from Homebrew" \
    || fail "fails when pg_restore links libpq from Homebrew" "exit=$CODE out: $OUT"
case "$OUT" in
    *pg_restore*/opt/homebrew/opt/libpq/lib/libpq.5.dylib*) pass "failure names pg_restore and the Homebrew path" ;;
    *) fail "failure names pg_restore and the Homebrew path" "$OUT" ;;
esac

# 12. A bundle without pg_restore fails.
ROOT="$(make_repo)"
rm "$ROOT/dist/BerryDB.app/Contents/Helpers/pg_restore"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when pg_restore is missing" \
    || fail "fails when pg_restore is missing" "exit=$CODE out: $OUT"
case "$OUT" in
    *Contents/Helpers/pg_restore*) pass "failure names the missing tool" ;;
    *) fail "failure names the missing tool" "$OUT" ;;
esac

# 13. Without an rpath into Contents/Frameworks, psql cannot find libpq.
ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/psql" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib"
run_check "$ROOT"
[ "$CODE" -ne 0 ] \
    && pass "fails when psql has no rpath into Contents/Frameworks" \
    || fail "fails when psql has no rpath into Contents/Frameworks" "exit=$CODE out: $OUT"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-size tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
