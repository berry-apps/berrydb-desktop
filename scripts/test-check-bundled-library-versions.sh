#!/usr/bin/env bash
# Tests for scripts/check-bundled-library-versions.sh. Each case runs the real
# script from a throwaway repository root holding deploy/*-version.txt pins
# and a dist/BerryDB.app whose Contents/Frameworks holds tiny dylibs compiled
# here with clang. Each fixture carries what the real library does: libcrypto
# its "OpenSSL <version> <date>" string, liblz4 and libzstd their version in
# the dylib's current version and as a string. otool and strings therefore
# read genuine Mach-O files, as in scripts/test-check-size.sh.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-bundled-library-versions.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# build_lib <path> <current version> [string compiled in]
build_lib() {
    local out="$1" version="$2" string="${3:-}" source="$TMP/lib.c"
    if [ -n "$string" ]; then
        printf '__attribute__((used)) static const char v[] = "%s";\nint fixture(void) { return 1; }\n' "$string" > "$source"
    else
        printf 'int fixture(void) { return 1; }\n' > "$source"
    fi
    clang -dynamiclib -mmacosx-version-min=15.0 -install_name "@rpath/$(basename "$out")" \
        -current_version "$version" -compatibility_version "${version%%.*}.0.0" -o "$out" "$source"
}

# A repository root whose bundle embeds OpenSSL 4.1.1, LZ4 1.11.1 and Zstd
# 1.6.0, pinned to exactly those versions. Prints the root.
make_repo() {
    local root="$TMP/repo" fw
    rm -rf "$root"
    fw="$root/dist/BerryDB.app/Contents/Frameworks"
    mkdir -p "$fw" "$root/deploy"
    build_lib "$fw/libcrypto.4.dylib" 4.0.0 "OpenSSL 4.1.1 1 Dec 2026"
    build_lib "$fw/libssl.4.dylib" 4.0.0
    build_lib "$fw/liblz4.1.dylib" 1.11.1 1.11.1
    build_lib "$fw/libzstd.1.dylib" 1.6.0 1.6.0
    echo 4.1.1 > "$root/deploy/openssl-version.txt"
    echo 1.11.1 > "$root/deploy/lz4-version.txt"
    echo 1.6.0 > "$root/deploy/zstd-version.txt"
    echo "$root"
}

# Runs the real script from the root $1 against its bundle; sets OUT and CODE.
run_check() {
    set +e
    OUT="$(cd "$1" && sh "$SCRIPT" dist/BerryDB.app 2>&1)"
    CODE=$?
    set -e
}

expect_fail() { # expect_fail <name> <root> <text the failure must contain>
    run_check "$2"
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$3"* ]]; then
        fail "$1" "exit=$CODE but the output does not name '$3': $OUT"
    else
        pass "$1"
    fi
}

echo "testing $SCRIPT"

# --- The repository's own pins ------------------------------------------------

for name in openssl lz4 zstd; do
    file="$ROOT/deploy/$name-version.txt"
    if [ -f "$file" ] && [ "$(wc -l < "$file" | tr -d ' ')" = 1 ] && grep -Eqx '[0-9]+(\.[0-9]+)+' "$file"; then
        pass "deploy/$name-version.txt holds one dotted version"
    else
        fail "deploy/$name-version.txt holds one dotted version" "$(cat "$file" 2>&1)"
    fi
done

# --- Matching bundle ----------------------------------------------------------

R="$(make_repo)"
run_check "$R"
[ "$CODE" -eq 0 ] \
    && pass "passes when every embedded version matches its pin" \
    || fail "passes when every embedded version matches its pin" "exit=$CODE out: $OUT"
for expected in "openssl 4.1.1" "lz4 1.11.1" "zstd 1.6.0" "OpenSSL 4.1.1 1 Dec 2026" \
    "@rpath/libssl.4.dylib (compatibility version 4.0.0, current version 4.0.0)" \
    "@rpath/liblz4.1.dylib (compatibility version 1.0.0, current version 1.11.1)"; do
    [[ "$OUT" == *"$expected"* ]] \
        && pass "the log records '$expected'" || fail "the log records '$expected'" "$OUT"
done

# Each embedded file's SHA-256 and LC_UUID go into the log, so a release log
# identifies the exact libssl as well as the libcrypto beside it.
R="$(make_repo)"
run_check "$R"
for lib in libssl.4.dylib libcrypto.4.dylib liblz4.1.dylib libzstd.1.dylib; do
    file="$R/dist/BerryDB.app/Contents/Frameworks/$lib"
    sha="$(shasum -a 256 "$file" | cut -d' ' -f1)"
    uuid="$(otool -l "$file" | awk '/cmd LC_UUID/ { u = 1; next } u && /uuid/ { print $2; exit }')"
    [[ "$OUT" == *"sha256: $sha"* && "$OUT" == *"uuid: $uuid"* ]] \
        && pass "the log records the SHA-256 and LC_UUID of $lib" \
        || fail "the log records the SHA-256 and LC_UUID of $lib" "sha=$sha uuid=$uuid out: $OUT"
done

R="$(make_repo)"
rm "$R"/dist/BerryDB.app/Contents/Frameworks/*.dylib "$R"/deploy/*-version.txt
run_check "$R"
[ "$CODE" -eq 0 ] && [[ "$OUT" == *"not embedded"* ]] \
    && pass "a bundle that embeds none of them passes and says so" \
    || fail "a bundle that embeds none of them passes and says so" "exit=$CODE out: $OUT"

# --- Version drift ------------------------------------------------------------

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libcrypto.4.dylib" 4.0.0 "OpenSSL 4.1.2 3 Feb 2027"
expect_fail "an OpenSSL other than the pinned one fails" "$R" "deploy/openssl-version.txt"
[[ "$OUT" == *4.1.2*4.1.1* ]] \
    && pass "the failure names both OpenSSL versions" || fail "the failure names both OpenSSL versions" "$OUT"

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/liblz4.1.dylib" 1.11.2 1.11.2
expect_fail "an LZ4 other than the pinned one fails" "$R" "deploy/lz4-version.txt"

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib" 1.6.1 1.6.1
expect_fail "a Zstd other than the pinned one fails" "$R" "deploy/zstd-version.txt"

# --- Unreadable or ambiguous bundles ------------------------------------------

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libzstd.1.dylib" 1.6.0 1.5.7
expect_fail "a library whose version string disagrees with its dylib version fails" "$R" "libzstd.1.dylib"

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libcrypto.4.dylib" 4.0.0
expect_fail "a libcrypto with no OpenSSL version string fails" "$R" "libcrypto.4.dylib"

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libcrypto.3.dylib" 3.0.0 "OpenSSL 3.5.4 30 Sep 2025"
expect_fail "two copies of libcrypto fail" "$R" "libcrypto.3.dylib"

R="$(make_repo)"
rm "$R/dist/BerryDB.app/Contents/Frameworks/libcrypto.4.dylib"
expect_fail "libssl without libcrypto fails" "$R" "libcrypto"

R="$(make_repo)"
build_lib "$R/dist/BerryDB.app/Contents/Frameworks/libssl.4.dylib" 3.0.0
expect_fail "a libssl from another OpenSSL major release than libcrypto fails" "$R" "libssl.4.dylib"

R="$(make_repo)"
rm "$R/deploy/lz4-version.txt"
expect_fail "an embedded library with no pin fails" "$R" "deploy/lz4-version.txt"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-bundled-library-versions tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
