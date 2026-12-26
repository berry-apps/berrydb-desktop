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
# packaged bundle catches it. The later cases cover the checks every Mach-O
# in the bundle is held to, which check-size.sh runs through
# check-bundle-linkage.sh: where its libraries load from, no weak import in
# code built from C sources, and the exact file list of Contents/Frameworks.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/check-size.sh"
LINKAGE="$(cd "$(dirname "$0")" && pwd)/check-bundle-linkage.sh"
NOTICES="$(cd "$(dirname "$0")" && pwd)/check-bundle-notices.sh"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
MAKE_APP="$(cd "$(dirname "$0")" && pwd)/make_app.sh"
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

# An OpenSSL libcrypto the way scripts/check-bundled-library-versions.sh
# reads one: dylib version 4.0.0 and the "OpenSSL <version> <date>" string.
# $1=output path
build_libcrypto() {
    printf '__attribute__((used)) static const char v[] = "OpenSSL 4.1.1 1 Dec 2026";\nint crypto_fixture(void) { return 1; }\n' > "$TMP/crypto.c"
    clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "@rpath/$(basename "$1")" \
        -current_version 4.0.0 -compatibility_version 4.0.0 -o "$1" "$TMP/crypto.c"
}

# Code with one weak import, the way a C library built against a newer SDK
# than its deployment target ends up with one: getpid is weak, while getppid
# stays a strong import from the same library, so libSystem keeps an
# ordinary LC_LOAD_DYLIB and only the symbol is weak.
# $1=output path, then extra clang arguments (-dynamiclib, dylib paths, ...).
build_weak_import() {
    out="$1"; shift
    printf 'extern int getpid(void) __attribute__((weak_import));\nextern int getppid(void);\nint main(void) { return (getpid ? getpid() : 0) + getppid(); }\n' > "$TMP/weak.c"
    clang -mmacosx-version-min="$MINOS" -o "$out" "$TMP/weak.c" "$@"
}

# The two libsybdb stand-ins: the embedded copy make_app.sh produces, and the
# Homebrew original whose install name a helper keeps if nothing rewrites it.
# The other four are the rest of what make_app.sh embeds today.
mkdir -p "$TMP/libs"
FREETDS_PIN="$(cat "$REPO/deploy/freetds-version.txt")"
build_versioned_sybdb "$TMP/libs/embedded-libsybdb.5.dylib" "$FREETDS_PIN"
build_dylib "$TMP/libs/homebrew-libsybdb.5.dylib" "$HOMEBREW_SYBDB"
build_dylib "$TMP/libs/libother.dylib" "@rpath/libother.dylib"
build_libcrypto "$TMP/libs/libcrypto.4.dylib"
printf 'int ssl_fixture(void) { return 1; }\n' > "$TMP/ssl.c"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "@rpath/libssl.4.dylib" \
    -current_version 4.0.0 -compatibility_version 4.0.0 -o "$TMP/libs/libssl.4.dylib" "$TMP/ssl.c" \
    "$TMP/libs/libcrypto.4.dylib"
build_release_dylib "$TMP/libs/liblz4.1.dylib" 1.11.1
build_release_dylib "$TMP/libs/libzstd.1.dylib" 1.6.0

# Sparkle.framework as the Developer ID build embeds it. Sparkle ships
# universal (arm64 and x86_64) binaries, and each of its binaries
# weak-imports libSystem symbols (nm -m on Sparkle 2.11.0), so the stand-in
# does both.
SPARKLE_BIN=Sparkle.framework/Versions/B/Sparkle
mkdir -p "$TMP/libs/Sparkle.framework/Versions/B"
printf 'extern int getpid(void) __attribute__((weak_import));\nextern int getppid(void);\nint sparkle_fixture(void) { return (getpid ? getpid() : 0) + getppid(); }\n' > "$TMP/sparkle.c"
clang -arch arm64 -arch x86_64 -dynamiclib -mmacosx-version-min="$MINOS" \
    -install_name "@rpath/$SPARKLE_BIN" -o "$TMP/libs/$SPARKLE_BIN" "$TMP/sparkle.c"

# The Swift toolchain writes the absolute path of its own runtime directory
# into the executables it links, after /usr/lib/swift. The fixture's Swift
# executables carry the same pair, so every case shows that their rpaths
# stay exempt.
SWIFT_RPATHS="-Wl,-rpath,/usr/lib/swift -Wl,-rpath,$TMP/toolchain/usr/lib/swift/macosx"

# Run the lines of make_app.sh that write the notices, in the root $1.
# $2=1 when the bundle embeds FreeTDS and OpenSSL, 0 when not $3=variant
# $4=the bundle (default: dist/BerryDB.app)
write_notices() {
    store=0; version=""
    [ "$3" != appstore ] || store=1
    [ "$2" -eq 0 ] || version="$FREETDS_PIN"
    (cd "$1" && APP="${4:-dist/BerryDB.app}" EMBEDDED_FREETDS="$2" EMBEDDED_OPENSSL="$2" BERRYDB_APP_STORE="$store" \
        FREETDS_VERSION="$version" sh -eu "$TMP/notices-block.sh") > /dev/null
}

# A fixture repository root holding dist/BerryDB.app as make_app.sh lays it
# out for the App Store variant: the main binary linking the embedded
# libsybdb through its rpath, helpers linking only system libraries, the six
# dylibs Contents/Frameworks holds, the LGPL texts check-size.sh requires
# whenever libsybdb is linked, and the OpenSSL, LZ4 and Zstd pins the
# embedded copies match. Built once into $1; make_repo copies it per case.
# shellcheck disable=SC2086 # SWIFT_RPATHS is a list of clang arguments.
build_template() {
    root="$1"
    app="$root/dist/BerryDB.app/Contents"
    mkdir -p "$app/MacOS" "$app/Helpers" "$app/Frameworks" "$app/Resources" "$root/deploy"
    cp "$TMP/libs/embedded-libsybdb.5.dylib" "$app/Frameworks/libsybdb.5.dylib"
    for lib in libcrypto.4.dylib libssl.4.dylib liblz4.1.dylib libzstd.1.dylib; do
        cp "$TMP/libs/$lib" "$app/Frameworks/$lib"
    done
    echo 4.1.1 > "$root/deploy/openssl-version.txt"
    echo 1.11.1 > "$root/deploy/lz4-version.txt"
    echo 1.6.0 > "$root/deploy/zstd-version.txt"
    build_exe "$app/MacOS/BerryDB" "$app/Frameworks/libsybdb.5.dylib" \
        -Wl,-rpath,@loader_path/../Frameworks $SWIFT_RPATHS
    build_exe "$app/Helpers/berrydb-mcp" $SWIFT_RPATHS
    build_exe "$app/Helpers/berrydb-ssh-supervisor" $SWIFT_RPATHS
    build_dylib "$app/Frameworks/libpq.5.dylib" "@rpath/libpq.5.dylib"
    for tool in psql pg_restore; do
        build_exe "$app/Helpers/$tool" "$app/Frameworks/libpq.5.dylib" \
            -Wl,-rpath,@executable_path/../Frameworks
    done
    # The notices of this repository and what they are generated from. The
    # lines of make_app.sh write them into the bundle, and the two FreeTDS
    # texts check-size.sh requires into Contents/Resources.
    for path in THIRD-PARTY-NOTICES.md deploy/third-party deploy/third-party-notices deploy/upstreams.json \
        scripts/third-party/generate-notices.py deploy/freetds-version.txt deploy/postgresql-version.txt \
        Packages/BerryStore/Sources/CSQLiteVec/LICENSE Packages/BerryTunnel/Sources/CBcryptPBKDF/README.md \
        Packages/BerryUI/Sources/Resources/mermaid-version.txt; do
        mkdir -p "$(dirname "$root/$path")"
        cp -R "$REPO/$path" "$root/$path"
    done
    write_notices "$root" 1 appstore
}

# The template plus Sparkle.framework, linked by the main binary: the
# Developer ID variant.
# shellcheck disable=SC2086 # SWIFT_RPATHS is a list of clang arguments.
build_sparkle_template() {
    cp -R "$TMP/template" "$1"
    app="$1/dist/BerryDB.app/Contents"
    cp -R "$TMP/libs/Sparkle.framework" "$app/Frameworks/Sparkle.framework"
    build_exe "$app/MacOS/BerryDB" "$app/Frameworks/libsybdb.5.dylib" "$app/Frameworks/$SPARKLE_BIN" \
        -Wl,-rpath,@loader_path/../Frameworks $SWIFT_RPATHS
    write_notices "$1" 1 developer-id
}

# The lines of the real make_app.sh that write the notices into the bundle,
# from the line that names the folder to the end of the generator's command.
# make_app.sh itself needs built binaries and the PostgreSQL tools, so the
# block is cut out and run on the fixture, as test-make-app-sparkle-keys.sh
# does for the Sparkle keys. Every fixture bundle is therefore laid out by
# the code that lays out a release, and the gate is tested on that layout.
awk '
    /^ACKNOWLEDGEMENTS=/ { inside = 1 }
    inside { print }
    inside && /--freetds-version/ { exit }
' "$MAKE_APP" > "$TMP/notices-block.sh"
if grep -q '^ACKNOWLEDGEMENTS=' "$TMP/notices-block.sh" && grep -q -- '--freetds-version' "$TMP/notices-block.sh"; then
    pass "the block that writes the notices is found in make_app.sh"
else
    fail "the block that writes the notices is found in make_app.sh" "got: $(cat "$TMP/notices-block.sh")"
    echo "1 test(s) failed."
    exit 1
fi

build_template "$TMP/template"
build_sparkle_template "$TMP/sparkle-template"

# A fresh copy of the App Store fixture. Prints the root.
make_repo() {
    rm -rf "$TMP/repo"
    cp -R "$TMP/template" "$TMP/repo"
    echo "$TMP/repo"
}

# A fresh copy of the Developer ID fixture. Prints the root.
make_sparkle_repo() {
    rm -rf "$TMP/repo"
    cp -R "$TMP/sparkle-template" "$TMP/repo"
    echo "$TMP/repo"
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
#    mean something. Its Swift executables carry absolute rpaths, which pass.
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

# 10b. The readline guard: psql links @rpath/libreadline, which is embedded
#      in Frameworks, has the rpath and no Homebrew path. The Frameworks file
#      list rejects the extra dylib too; the failure must still name psql.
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

# expect_gate <name> <text the failure must contain>: the last run_check
# failed, and its output carries the text, which names the gate and the file.
expect_gate() {
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    else
        case "$OUT" in
            *"$2"*) pass "$1" ;;
            *) fail "$1" "exit=$CODE but the output does not contain '$2': $OUT" ;;
        esac
    fi
}

# 14. The Developer ID shape passes: Sparkle.framework, linked by the main
#     binary, with universal binaries and weak imports of its own.
ROOT="$(make_sparkle_repo)"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes the Developer ID bundle with Sparkle.framework" \
    || fail "passes the Developer ID bundle with Sparkle.framework" "exit=$CODE out: $OUT"

# 15. Weak imports in code built from C sources. A newer SDK than the
#     deployment target turns a call to a newer API into a weak import, which
#     is null on an older macOS and crashes when called.
ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_weak_import "$APPC/Helpers/pg_restore" "$APPC/Frameworks/libpq.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_check "$ROOT"
expect_gate "fails when pg_restore weak-imports a symbol" \
    "Contents/Helpers/pg_restore weak-imports _getpid"

ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_weak_import "$APPC/Frameworks/libpq.5.dylib" -dynamiclib -install_name @rpath/libpq.5.dylib
run_check "$ROOT"
expect_gate "fails when an embedded dylib weak-imports a symbol" \
    "Contents/Frameworks/libpq.5.dylib weak-imports _getpid"

ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
printf 'int sybdb_fixture(void) { return 1; }\n' > "$TMP/sybdb.c"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libsybdb.5.dylib \
    -o "$APPC/Frameworks/libsybdb.5.dylib" "$TMP/sybdb.c" -Wl,-weak_library,"$APPC/Frameworks/libcrypto.4.dylib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib weak-links a library" \
    "Contents/Frameworks/libsybdb.5.dylib weak-links @rpath/libcrypto.4.dylib"

# 15b. The Swift helpers are exempt: the Swift compiler weak-links its
#      overlays and weak-imports newer runtime entry points, which code
#      guarded by #available calls only where they exist.
ROOT="$(make_repo)"
build_weak_import "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when the Swift helper weak-imports a symbol" \
    || fail "passes when the Swift helper weak-imports a symbol" "exit=$CODE out: $OUT"

# 16. Load commands outside /usr/lib, /System/Library, @rpath and
#     @loader_path. A dylib linking OpenSSL by its absolute path in a build
#     prefix that is not Homebrew's: it resolves on the build machine only.
ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
mkdir -p "$TMP/prefix/lib"
build_dylib "$TMP/prefix/lib/libssl.4.dylib" "$TMP/prefix/lib/libssl.4.dylib"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libsybdb.5.dylib \
    -o "$APPC/Frameworks/libsybdb.5.dylib" "$TMP/sybdb.c" "$TMP/prefix/lib/libssl.4.dylib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib links a library by a build-prefix path" \
    "Contents/Frameworks/libsybdb.5.dylib links $TMP/prefix/lib/libssl.4.dylib"

# 16b. The main binary links libsybdb from Homebrew. Its own dependency rule
#      allows any path naming libsybdb, so only this gate rejects it.
ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/MacOS/BerryDB" "$TMP/libs/homebrew-libsybdb.5.dylib" \
    -Wl,-rpath,@loader_path/../Frameworks
run_check "$ROOT"
expect_gate "fails when the main binary links libsybdb from Homebrew" \
    "Contents/MacOS/BerryDB links $HOMEBREW_SYBDB"

# 16c. Inside Sparkle.framework, whose binaries no other rule reads.
ROOT="$(make_sparkle_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_exe "$APPC/Frameworks/Sparkle.framework/Versions/B/Autoupdate" "$TMP/libs/homebrew-libsybdb.5.dylib"
run_check "$ROOT"
expect_gate "fails when a binary inside Sparkle.framework links a Homebrew path" \
    "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate links $HOMEBREW_SYBDB"

# 16d. @executable_path in a dylib's load command: it resolves against
#      whichever executable loads the dylib, the app or a helper, so no
#      embedded library uses it.
ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_dylib "$TMP/libs/exe-libcrypto.4.dylib" "@executable_path/../Frameworks/libcrypto.4.dylib"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libssl.4.dylib \
    -current_version 4.0.0 -compatibility_version 4.0.0 -o "$APPC/Frameworks/libssl.4.dylib" \
    "$TMP/ssl.c" "$TMP/libs/exe-libcrypto.4.dylib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib links through @executable_path" \
    "Contents/Frameworks/libssl.4.dylib links @executable_path/../Frameworks/libcrypto.4.dylib"

# 16e. @loader_path is allowed: it resolves against the dylib's own folder.
ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_dylib "$TMP/libs/loader-libcrypto.4.dylib" "@loader_path/libcrypto.4.dylib"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libssl.4.dylib \
    -current_version 4.0.0 -compatibility_version 4.0.0 -o "$APPC/Frameworks/libssl.4.dylib" \
    "$TMP/ssl.c" "$TMP/libs/loader-libcrypto.4.dylib"
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when an embedded dylib links through @loader_path" \
    || fail "passes when an embedded dylib links through @loader_path" "exit=$CODE out: $OUT"

# 17. Contents/Frameworks holds exactly what make_app.sh embeds. An extra
#     dylib nothing links still ships, signed with the release identity.
ROOT="$(make_repo)"
cp "$TMP/libs/libother.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib"
run_check "$ROOT"
expect_gate "fails when Contents/Frameworks holds an unexpected dylib" \
    "unexpected in Contents/Frameworks: libother.dylib"

ROOT="$(make_repo)"
rm "$ROOT/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib"
run_check "$ROOT"
expect_gate "fails when Contents/Frameworks lacks an expected dylib" \
    "missing from Contents/Frameworks: libzstd.1.dylib"

# 17b. A second OpenSSL major beside the expected one.
ROOT="$(make_repo)"
cp "$TMP/libs/libssl.4.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libssl.3.dylib"
run_check "$ROOT"
expect_gate "fails when Contents/Frameworks holds another OpenSSL major" \
    "unexpected in Contents/Frameworks: libssl.3.dylib"

# 17c. Sparkle.framework belongs only beside a main binary that links it:
#      the App Store variant has no updater.
ROOT="$(make_repo)"
cp -R "$TMP/libs/Sparkle.framework" "$ROOT/dist/BerryDB.app/Contents/Frameworks/Sparkle.framework"
run_check "$ROOT"
expect_gate "fails when Sparkle.framework is embedded but not linked" \
    "unexpected in Contents/Frameworks: Sparkle.framework"

ROOT="$(make_sparkle_repo)"
rm -rf "$ROOT/dist/BerryDB.app/Contents/Frameworks/Sparkle.framework"
run_check "$ROOT"
expect_gate "fails when the main binary links Sparkle and Sparkle.framework is missing" \
    "missing from Contents/Frameworks: Sparkle.framework"

# 18. A dylib's own install name is held to the same paths: an embedded
#     libsybdb that kept its Homebrew install name fails, as does a top-level
#     dylib named for another file.
ROOT="$(make_repo)"
cp "$TMP/libs/homebrew-libsybdb.5.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib keeps a Homebrew install name" \
    "Contents/Frameworks/libsybdb.5.dylib has install name $HOMEBREW_SYBDB"

ROOT="$(make_repo)"
build_dylib "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" "@rpath/libother.dylib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib's install name names another file" \
    "Contents/Frameworks/libpq.5.dylib has install name @rpath/libother.dylib, not @rpath/libpq.5.dylib"

# 19. LC_RPATH in code built from C sources. An rpath into a build prefix
#     makes @rpath/libssl.4.dylib load from that prefix on the build machine
#     instead of from the bundle. A relative one, such as the
#     @loader_path/../lib that Homebrew's libzstd carries, passes.
ROOT="$(make_repo)"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libsybdb.5.dylib \
    -o "$ROOT/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib" "$TMP/sybdb.c" \
    -Wl,-rpath,"$TMP/prefix/lib"
run_check "$ROOT"
expect_gate "fails when an embedded dylib has an rpath into a build prefix" \
    "Contents/Frameworks/libsybdb.5.dylib has LC_RPATH $TMP/prefix/lib"

ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/psql" \
    "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks -Wl,-rpath,/usr/local/lib
run_check "$ROOT"
expect_gate "fails when psql has an absolute rpath beside its relative one" \
    "Contents/Helpers/psql has LC_RPATH /usr/local/lib"

ROOT="$(make_repo)"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libzstd.1.dylib \
    -current_version 1.6.0 -compatibility_version 1.0.0 \
    -o "$ROOT/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib" "$TMP/release.c" \
    -Wl,-rpath,@loader_path/../lib
run_check "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "passes when an embedded dylib has an @loader_path rpath" \
    || fail "passes when an embedded dylib has an @loader_path rpath" "exit=$CODE out: $OUT"

# 20. A path on an allowed prefix still fails when it names a Homebrew
#     prefix or climbs out with "..", which the prefix alone would let pass.
ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_dylib "$TMP/libs/dotdot-libcrypto.4.dylib" "/usr/lib/../local/lib/libcrypto.4.dylib"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libssl.4.dylib \
    -current_version 4.0.0 -compatibility_version 4.0.0 -o "$APPC/Frameworks/libssl.4.dylib" \
    "$TMP/ssl.c" "$TMP/libs/dotdot-libcrypto.4.dylib"
run_check "$ROOT"
expect_gate "fails when a library path climbs out of /usr/lib with .." \
    "Contents/Frameworks/libssl.4.dylib links /usr/lib/../local/lib/libcrypto.4.dylib"

ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_dylib "$TMP/libs/rpath-brew-libcrypto.4.dylib" "@rpath/opt/homebrew/lib/libcrypto.4.dylib"
clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name @rpath/libssl.4.dylib \
    -current_version 4.0.0 -compatibility_version 4.0.0 -o "$APPC/Frameworks/libssl.4.dylib" \
    "$TMP/ssl.c" "$TMP/libs/rpath-brew-libcrypto.4.dylib"
run_check "$ROOT"
expect_gate "fails when an @rpath library path names /opt/homebrew" \
    "Contents/Frameworks/libssl.4.dylib links @rpath/opt/homebrew/lib/libcrypto.4.dylib"

# 21. A helper that is a symbolic link to a binary outside the bundle is
#     read like the file it names.
ROOT="$(make_repo)"
build_exe "$TMP/libs/brew-tool" "$TMP/libs/homebrew-libsybdb.5.dylib"
ln -s "$TMP/libs/brew-tool" "$ROOT/dist/BerryDB.app/Contents/Helpers/brew-tool"
run_check "$ROOT"
expect_gate "fails when a symbolic link in Helpers names a binary linking Homebrew" \
    "Contents/Helpers/brew-tool links $HOMEBREW_SYBDB"

# 22. The OpenSSL, LZ4 and Zstd file names follow the major release pinned
#     in deploy/, and a missing pin fails rather than expecting a nameless
#     file.
ROOT="$(make_repo)"
echo 5.0.0 > "$ROOT/deploy/openssl-version.txt"
run_check "$ROOT"
expect_gate "expects the OpenSSL major release the pin names" \
    "missing from Contents/Frameworks: libssl.5.dylib"
expect_gate "refuses the OpenSSL major release the pin no longer names" \
    "unexpected in Contents/Frameworks: libssl.4.dylib"

ROOT="$(make_repo)"
rm "$ROOT/deploy/zstd-version.txt"
run_check "$ROOT"
expect_gate "fails when a pin the file list reads is missing" \
    "deploy/zstd-version.txt is missing or names no major release"

# 23. CI runs check-bundle-linkage.sh on its own, from the repository root,
#     on the App Store bundle it builds.
run_linkage() {
    set +e
    OUT="$(cd "$1" && sh "$LINKAGE" dist/BerryDB.app 2>&1)"
    CODE=$?
    set -e
}
ROOT="$(make_repo)"
run_linkage "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "check-bundle-linkage.sh passes the App Store bundle on its own" \
    || fail "check-bundle-linkage.sh passes the App Store bundle on its own" "exit=$CODE out: $OUT"

ROOT="$(make_sparkle_repo)"
run_linkage "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "check-bundle-linkage.sh passes the Developer ID bundle on its own" \
    || fail "check-bundle-linkage.sh passes the Developer ID bundle on its own" "exit=$CODE out: $OUT"

ROOT="$(make_repo)"
cp "$TMP/libs/libother.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib"
run_linkage "$ROOT"
expect_gate "check-bundle-linkage.sh fails on its own" \
    "unexpected in Contents/Frameworks: libother.dylib"

# 24. --pull-request, which CI passes, only warns when an embedded OpenSSL,
#     LZ4 or Zstd is another major release than its pin: the runner's
#     Homebrew decides that, not the pull request. Without the flag, as for a
#     release, the same bundle fails. Everything else still fails.
run_linkage_pr() {
    set +e
    OUT="$(cd "$1" && GITHUB_ACTIONS= sh "$LINKAGE" --pull-request dist/BerryDB.app 2>&1)"
    CODE=$?
    set -e
}
# expect_warning <name> <text the warning must contain>: the last run
# passed, printed the warning and carries the text.
expect_warning() {
    if [ "$CODE" -ne 0 ]; then
        fail "$1" "exit=$CODE out: $OUT"
    else
        case "$OUT" in
            *"WARNING: an embedded OpenSSL, LZ4 or Zstd"*"$2"*) pass "$1" ;;
            *) fail "$1" "exit=0 but the output has no warning containing '$2': $OUT" ;;
        esac
    fi
}
# A bundle as a Homebrew update to OpenSSL 5 leaves it, with the pin still
# at 4: libssl.5 and libcrypto.5, each named for itself, libssl linking
# libcrypto through @rpath.
# $1=fixture root
openssl_moved_to_5() {
    fw="$1/dist/BerryDB.app/Contents/Frameworks"
    rm "$fw/libssl.4.dylib" "$fw/libcrypto.4.dylib"
    build_libcrypto "$fw/libcrypto.5.dylib"
    clang -dynamiclib -mmacosx-version-min="$MINOS" -install_name "@rpath/libssl.5.dylib" \
        -current_version 5.0.0 -compatibility_version 5.0.0 -o "$fw/libssl.5.dylib" "$TMP/ssl.c" \
        "$fw/libcrypto.5.dylib"
}

ROOT="$(make_repo)"
run_linkage_pr "$ROOT"
if [ "$CODE" -eq 0 ]; then
    case "$OUT" in
        *WARNING*|*warning*) fail "--pull-request passes the App Store bundle without a warning" "$OUT" ;;
        *"OK: library paths, weak imports and Contents/Frameworks") pass "--pull-request passes the App Store bundle without a warning" ;;
        *) fail "--pull-request passes the App Store bundle without a warning" "$OUT" ;;
    esac
else
    fail "--pull-request passes the App Store bundle without a warning" "exit=$CODE out: $OUT"
fi

ROOT="$(make_sparkle_repo)"
run_linkage_pr "$ROOT"
[ "$CODE" -eq 0 ] \
    && pass "--pull-request passes the Developer ID bundle" \
    || fail "--pull-request passes the Developer ID bundle" "exit=$CODE out: $OUT"

ROOT="$(make_repo)"
openssl_moved_to_5 "$ROOT"
run_linkage_pr "$ROOT"
expect_warning "--pull-request only warns when Homebrew moves OpenSSL to another major release" \
    "Contents/Frameworks holds libssl.5.dylib, but deploy/openssl-version.txt pins major release 4 (libssl.4.dylib)"
expect_warning "the warning names libcrypto too" \
    "Contents/Frameworks holds libcrypto.5.dylib, but deploy/openssl-version.txt pins major release 4 (libcrypto.4.dylib)"
case "$OUT" in
    *"apart from the major releases warned about above"*) pass "the OK line under a warning does not claim the names match" ;;
    *) fail "the OK line under a warning does not claim the names match" "$OUT" ;;
esac
case "$OUT" in
    *"::warning"*) fail "the GitHub annotation is printed only on GitHub Actions" "$OUT" ;;
    *) pass "the GitHub annotation is printed only on GitHub Actions" ;;
esac
set +e
OUT="$(cd "$ROOT" && GITHUB_ACTIONS=true sh "$LINKAGE" --pull-request dist/BerryDB.app 2>&1)"
CODE=$?
set -e
case "$CODE:$OUT" in
    "0:"*"::warning title=Embedded library major release::"*) pass "--pull-request annotates the warning on GitHub Actions" ;;
    *) fail "--pull-request annotates the warning on GitHub Actions" "exit=$CODE out: $OUT" ;;
esac
run_linkage "$ROOT"
expect_gate "without --pull-request the same OpenSSL move fails" \
    "missing from Contents/Frameworks: libssl.4.dylib"
run_check "$ROOT"
expect_gate "check-size.sh fails on the same OpenSSL move" \
    "unexpected in Contents/Frameworks: libssl.5.dylib"

ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
rm "$APPC/Frameworks/libzstd.1.dylib"
build_release_dylib "$APPC/Frameworks/libzstd.2.dylib" 2.0.0
run_linkage_pr "$ROOT"
expect_warning "--pull-request only warns when Homebrew moves Zstd to another major release" \
    "Contents/Frameworks holds libzstd.2.dylib, but deploy/zstd-version.txt pins major release 1 (libzstd.1.dylib)"
run_linkage "$ROOT"
expect_gate "without --pull-request the same Zstd move fails" \
    "unexpected in Contents/Frameworks: libzstd.2.dylib"

ROOT="$(make_repo)"
echo 5.0.0 > "$ROOT/deploy/openssl-version.txt"
run_linkage_pr "$ROOT"
expect_warning "--pull-request only warns when the OpenSSL pin moves ahead of the runner" \
    "Contents/Frameworks holds libssl.4.dylib, but deploy/openssl-version.txt pins major release 5 (libssl.5.dylib)"

# What the code and the build scripts decide still fails with the flag.
ROOT="$(make_repo)"
cp "$TMP/libs/libother.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on an unexpected dylib" \
    "unexpected in Contents/Frameworks: libother.dylib"

ROOT="$(make_repo)"
rm "$ROOT/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails when a library is not embedded at all" \
    "missing from Contents/Frameworks: libzstd.1.dylib"

ROOT="$(make_repo)"
cp "$TMP/libs/libssl.4.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libssl.3.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on two OpenSSL majors side by side" \
    "unexpected in Contents/Frameworks: libssl.3.dylib"

ROOT="$(make_repo)"
openssl_moved_to_5 "$ROOT"
cp "$TMP/libs/libssl.4.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libssl.6.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on two OpenSSL majors when neither is the pin" \
    "missing from Contents/Frameworks: libssl.4.dylib"

ROOT="$(make_repo)"
build_exe "$ROOT/dist/BerryDB.app/Contents/Helpers/berrydb-mcp" "$TMP/libs/homebrew-libsybdb.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on a Homebrew load path" \
    "Contents/Helpers/berrydb-mcp links $HOMEBREW_SYBDB"

ROOT="$(make_repo)"
build_dylib "$ROOT/dist/BerryDB.app/Contents/Frameworks/libpq.5.dylib" "@rpath/libother.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on a wrong install name" \
    "Contents/Frameworks/libpq.5.dylib has install name @rpath/libother.dylib, not @rpath/libpq.5.dylib"

ROOT="$(make_repo)"
APPC="$ROOT/dist/BerryDB.app/Contents"
build_weak_import "$APPC/Helpers/pg_restore" "$APPC/Frameworks/libpq.5.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails on a weak import" \
    "Contents/Helpers/pg_restore weak-imports _getpid"

ROOT="$(make_repo)"
rm "$ROOT/deploy/zstd-version.txt"
run_linkage_pr "$ROOT"
expect_gate "--pull-request still fails when a pin is missing" \
    "deploy/zstd-version.txt is missing or names no major release"

ROOT="$(make_repo)"
openssl_moved_to_5 "$ROOT"
cp "$TMP/libs/libother.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libother.dylib"
run_linkage_pr "$ROOT"
expect_gate "--pull-request fails on a hard failure beside a warning" \
    "unexpected in Contents/Frameworks: libother.dylib"
case "$OUT" in
    *"Contents/Frameworks holds libssl.5.dylib"*) pass "--pull-request still prints the warning beside a hard failure" ;;
    *) fail "--pull-request still prints the warning beside a hard failure" "$OUT" ;;
esac
case "$OUT" in
    *"OK: "*) fail "no OK line beside a hard failure" "$OUT" ;;
    *) pass "no OK line beside a hard failure" ;;
esac

ROOT="$(make_repo)"
set +e
OUT="$(cd "$ROOT" && sh "$LINKAGE" --pull dist/BerryDB.app 2>&1)"
CODE=$?
set -e
case "$CODE:$OUT" in
    "2:"*usage:*) pass "an unknown flag is refused" ;;
    *) fail "an unknown flag is refused" "exit=$CODE out: $OUT" ;;
esac

# --- Third-party notices in the bundle (scripts/check-bundle-notices.sh) ---
ACK=dist/BerryDB.app/Contents/Resources/Acknowledgements

ROOT="$(make_repo)"
rm "$ROOT/$ACK/THIRD-PARTY-NOTICES.md"
run_check "$ROOT"
expect_gate "fails when the bundle has no third-party notices" \
    "missing: Contents/Resources/Acknowledgements/THIRD-PARTY-NOTICES.md"

ROOT="$(make_repo)"
: > "$ROOT/$ACK/THIRD-PARTY-NOTICES.md"
run_check "$ROOT"
expect_gate "fails when the bundled notices are empty" \
    "Contents/Resources/Acknowledgements/THIRD-PARTY-NOTICES.md differs from THIRD-PARTY-NOTICES.md"

ROOT="$(make_repo)"
echo "A component added after the bundle was packaged." >> "$ROOT/THIRD-PARTY-NOTICES.md"
run_check "$ROOT"
expect_gate "fails when the bundled notices are not the repository's" \
    "Contents/Resources/Acknowledgements/THIRD-PARTY-NOTICES.md differs from THIRD-PARTY-NOTICES.md"

ROOT="$(make_repo)"
rm "$ROOT/$ACK/licenses/NOTICE-SwiftPackages.txt"
run_check "$ROOT"
expect_gate "fails when a licence text is not in the bundle" \
    "missing: Contents/Resources/Acknowledgements/licenses/NOTICE-SwiftPackages.txt"

ROOT="$(make_repo)"
echo "Another licence." > "$ROOT/$ACK/licenses/LGPL-2.1.txt"
run_check "$ROOT"
expect_gate "fails when a bundled licence text is not the repository's" \
    "Contents/Resources/Acknowledgements/licenses/LGPL-2.1.txt differs from deploy/third-party-notices/LGPL-2.1.txt"

ROOT="$(make_repo)"
rm "$ROOT/$ACK/licenses/LICENSE-sqlite-vec.txt"
run_check "$ROOT"
expect_gate "fails when the sqlite-vec licence is not in the bundle" \
    "missing: Contents/Resources/Acknowledgements/licenses/LICENSE-sqlite-vec.txt"

# The FreeTDS notice beside the other licence texts has to carry the source
# offer for the embedded version, as the copy in Contents/Resources does.
ROOT="$(make_repo)"
cp "$ROOT/deploy/third-party-notices/NOTICE-FreeTDS.txt" "$ROOT/$ACK/licenses/NOTICE-FreeTDS.txt"
run_check "$ROOT"
expect_gate "fails when the FreeTDS notice among the licence texts lacks the embedded version" \
    "Contents/Resources/Acknowledgements/licenses/NOTICE-FreeTDS.txt differs from Contents/Resources/NOTICE-FreeTDS.txt"

ROOT="$(make_repo)"
echo "Another notice." > "$ROOT/dist/BerryDB.app/Contents/Resources/NOTICE-FreeTDS.txt"
cp "$ROOT/dist/BerryDB.app/Contents/Resources/NOTICE-FreeTDS.txt" "$ROOT/$ACK/licenses/NOTICE-FreeTDS.txt"
run_check "$ROOT"
expect_gate "fails when the bundled FreeTDS notice does not start with the repository's" \
    "Contents/Resources/Acknowledgements/licenses/NOTICE-FreeTDS.txt does not start with deploy/third-party-notices/NOTICE-FreeTDS.txt"

# A bundle without FreeTDS has no notice in Contents/Resources to compare
# with; the copy among the licence texts is then the committed text.
ROOT="$(make_repo)"
rm -rf "$ROOT/$ACK" "$ROOT/dist/BerryDB.app/Contents/Resources/NOTICE-FreeTDS.txt"
rm "$ROOT/dist/BerryDB.app/Contents/Frameworks/libsybdb.5.dylib" "$ROOT/dist/BerryDB.app/Contents/Frameworks/libcrypto.4.dylib"
write_notices "$ROOT" 0 appstore
set +e
OUT="$(cd "$ROOT" && sh "$NOTICES" dist/BerryDB.app 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "check-bundle-notices.sh passes a bundle packaged without FreeTDS" \
    || fail "check-bundle-notices.sh passes a bundle packaged without FreeTDS" "exit=$CODE out: $OUT"

ROOT="$(make_sparkle_repo)"
set +e
OUT="$(cd "$ROOT" && sh "$NOTICES" dist/BerryDB.app 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "check-bundle-notices.sh passes the Developer ID bundle on its own" \
    || fail "check-bundle-notices.sh passes the Developer ID bundle on its own" "exit=$CODE out: $OUT"

ROOT="$(make_repo)"
rm "$ROOT/THIRD-PARTY-NOTICES.md"
set +e
OUT="$(cd "$ROOT" && sh "$NOTICES" dist/BerryDB.app 2>&1)"
CODE=$?
set -e
case "$CODE:$OUT" in
    "1:"*"THIRD-PARTY-NOTICES.md is not in the current directory"*) pass "check-bundle-notices.sh fails outside a repository root" ;;
    *) fail "check-bundle-notices.sh fails outside a repository root" "exit=$CODE out: $OUT" ;;
esac

# The index of components, which the app reads.
ROOT="$(make_repo)"
rm "$ROOT/$ACK/Acknowledgements.json"
run_check "$ROOT"
expect_gate "fails when the bundle has no index of components" "Acknowledgements.json: missing or not readable"

ROOT="$(make_repo)"
python3 -I - "$ROOT/$ACK/Acknowledgements.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    index = json.load(handle)
index["components"] = [item for item in index["components"] if item["id"] != "swift-nio-ssh"]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(index, handle)
PY
run_check "$ROOT"
expect_gate "fails when the index leaves out a linked package" \
    "Acknowledgements.json does not list swift-nio-ssh, which is in the appstore build"

ROOT="$(make_repo)"
rm "$ROOT/$ACK/licenses/swift-asn1-NOTICE.txt"
run_check "$ROOT"
expect_gate "fails when a license text the index names is missing" "missing: licenses/swift-asn1-NOTICE.txt"

ROOT="$(make_sparkle_repo)"
write_notices "$ROOT" 1 appstore
run_check "$ROOT"
expect_gate "fails when the direct download carries the App Store index" \
    "Acknowledgements.json does not list sparkle, which is in the developer-id build"

# `make size` packages the direct download without Sparkle.framework, which
# deploy/release.sh embeds after make_app.sh, so the variant is read from what
# the app links.
ROOT="$(make_sparkle_repo)"
rm -rf "$ROOT/dist/BerryDB.app/Contents/Frameworks/Sparkle.framework"
set +e
OUT="$(cd "$ROOT" && sh "$NOTICES" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "accepts the direct download before Sparkle.framework is embedded" \
    || fail "accepts the direct download before Sparkle.framework is embedded" "exit=$CODE out: $OUT"

# The block run on the real repository, into a throwaway bundle: every
# committed licence text is copied, and the gate accepts the result.
mkdir -p "$TMP/real/BerryDB.app/Contents/Resources"
write_notices "$REPO" 0 appstore "$TMP/real/BerryDB.app"
set +e
OUT="$(cd "$REPO" && sh "$NOTICES" "$TMP/real/BerryDB.app" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] \
    && pass "the notices make_app.sh copies from this repository pass the gate" \
    || fail "the notices make_app.sh copies from this repository pass the gate" "exit=$CODE out: $OUT"
for name in THIRD-PARTY-NOTICES.md Acknowledgements.json licenses/NOTICE-Mermaid.txt licenses/NOTICE-SwiftPackages.txt licenses/LICENSE-sqlite-vec.txt; do
    [ -s "$TMP/real/BerryDB.app/Contents/Resources/Acknowledgements/$name" ] \
        && pass "the bundle of this repository holds Acknowledgements/$name" \
        || fail "the bundle of this repository holds Acknowledgements/$name" "$(ls -R "$TMP/real")"
done

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-size tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
