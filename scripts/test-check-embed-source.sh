#!/usr/bin/env bash
# Tests for scripts/check-embed-source.sh. Each case runs the real script
# against fixture directories laid out like Homebrew's: a versioned keg
# directory per release, reached through an opt/ symlink. The files only
# need to exist and differ; nothing here is loaded or executed.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-embed-source.sh"
# Resolved, so paths in the output compare exactly: /var is a symlink on macOS.
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# Two OpenSSL releases side by side, opt/openssl pointing at the first, and
# two different files that share a name.
CELLAR="$TMP/Cellar"
mkdir -p "$CELLAR/openssl/4.1.1/lib" "$CELLAR/openssl/4.1.0/lib" "$TMP/opt" "$CELLAR/lz4/a/lib" "$CELLAR/lz4/b/lib"
for v in 4.1.1 4.1.0; do
    echo "libssl $v" > "$CELLAR/openssl/$v/lib/libssl.4.dylib"
    echo "libcrypto $v" > "$CELLAR/openssl/$v/lib/libcrypto.4.dylib"
done
ln -s ../Cellar/openssl/4.1.1 "$TMP/opt/openssl"
echo one > "$CELLAR/lz4/a/lib/liblz4.1.dylib"
echo two > "$CELLAR/lz4/b/lib/liblz4.1.dylib"

# run <ledger> <path>; sets OUT and CODE.
run() {
    set +e
    OUT="$(sh "$SCRIPT" "$1" "$2" 2>&1)"
    CODE=$?
    set -e
}
expect_ok() { # expect_ok <name>
    [ "$CODE" -eq 0 ] && pass "$1" || fail "$1" "exit=$CODE out: $OUT"
}
expect_refused() { # expect_refused <name> <text the failure must contain>
    if [ "$CODE" -eq 0 ]; then fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$2"* ]]; then fail "$1" "exit=$CODE but the output does not name '$2': $OUT"
    else pass "$1"; fi
}

echo "testing $SCRIPT"

L="$TMP/ledger-same"; : > "$L"
run "$L" "$TMP/opt/openssl/lib/libssl.4.dylib"
expect_ok "a libssl is recorded"
[[ "$OUT" == *"$CELLAR/openssl/4.1.1/lib/libssl.4.dylib"* ]] \
    && pass "the log names the file the symlinked path resolves to" \
    || fail "the log names the file the symlinked path resolves to" "$OUT"
run "$L" "$CELLAR/openssl/4.1.1/lib/libcrypto.4.dylib"
expect_ok "a libcrypto from the same OpenSSL directory passes"
run "$L" "$TMP/opt/openssl/lib/libcrypto.4.dylib"
expect_ok "the same file reached through another path passes"

L="$TMP/ledger-mixed"; : > "$L"
run "$L" "$TMP/opt/openssl/lib/libssl.4.dylib"
run "$L" "$CELLAR/openssl/4.1.0/lib/libcrypto.4.dylib"
expect_refused "a libcrypto from another OpenSSL directory than libssl fails" "4.1.0"

L="$TMP/ledger-mixed2"; : > "$L"
run "$L" "$CELLAR/openssl/4.1.0/lib/libcrypto.4.dylib"
run "$L" "$TMP/opt/openssl/lib/libssl.4.dylib"
expect_refused "a libssl from another OpenSSL directory than libcrypto fails" "4.1.1"

# Contents/Frameworks keeps one file per name; a second, different file of the
# same name would be dropped without a word.
L="$TMP/ledger-dup"; : > "$L"
run "$L" "$CELLAR/lz4/a/lib/liblz4.1.dylib"
run "$L" "$CELLAR/lz4/b/lib/liblz4.1.dylib"
expect_refused "two different files with the same name fail" "liblz4.1.dylib"

L="$TMP/ledger-missing"; : > "$L"
run "$L" "$TMP/opt/openssl/lib/libnothing.dylib"
expect_refused "a file that does not exist fails" "libnothing.dylib"

# With BERRYDB_NATIVE_LIBS, only the libraries of that prefix, unchanged since
# its build, and the libpq of the PostgreSQL tools.
NATIVE="$TMP/native"; PG="$TMP/pg"
mkdir -p "$NATIVE/lib" "$PG/lib"
echo "lz4 1.12.0" > "$NATIVE/lib/liblz4.1.12.0.dylib"
ln -s liblz4.1.12.0.dylib "$NATIVE/lib/liblz4.1.dylib"
echo "libssl" > "$NATIVE/lib/libssl.4.dylib"
echo "libpq" > "$PG/lib/libpq.5.dylib"
echo "zstd" > "$PG/lib/libzstd.1.dylib"
(cd "$NATIVE/lib" && shasum -a 256 liblz4.1.12.0.dylib libssl.4.dylib) > "$NATIVE/libraries.sha256"
export BERRYDB_NATIVE_LIBS="$NATIVE" PG_TOOLS_PREFIX="$PG"
L="$TMP/ledger-native"; : > "$L"
run "$L" "$NATIVE/lib/liblz4.1.dylib"
expect_ok "a library of the pinned build passes, also through its symbolic link"
run "$L" "$PG/lib/libpq.5.dylib"
expect_ok "the libpq of the PostgreSQL tools passes"
run "$L" "$TMP/opt/openssl/lib/libcrypto.4.dylib"
expect_refused "a library from anywhere else fails" "is not from $NATIVE/lib"
run "$L" "$PG/lib/libzstd.1.dylib"
expect_refused "another library beside libpq fails" "is not from $NATIVE/lib"
echo "changed" >> "$NATIVE/lib/libssl.4.dylib"
run "$L" "$NATIVE/lib/libssl.4.dylib"
expect_refused "a library changed since the build fails" "libraries.sha256"
echo "added" > "$NATIVE/lib/libextra.1.dylib"
run "$L" "$NATIVE/lib/libextra.1.dylib"
expect_refused "a library the build did not list fails" "libraries.sha256"
unset BERRYDB_NATIVE_LIBS PG_TOOLS_PREFIX

set +e
OUT="$(sh "$SCRIPT" "$L" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 2 ] && pass "a missing argument is a usage error" || fail "a missing argument is a usage error" "exit=$CODE out: $OUT"

# The check only guards a bundle if scripts/make_app.sh runs it on every dylib
# it embeds, before the copy that keeps the first file of each name.
EMBED_ORDER="$(awk '
    /^embed_nonsystem_dep\(\) \{/ { inside = 1; next }
    inside && /^\}/ { inside = 0 }
    inside && /^[[:space:]]*PG_TOOLS_PREFIX="\$PG_TOOLS_PREFIX" sh .*check-embed-source\.sh" "\$EMBED_LEDGER" "\$dep_path"/ { print "check" }
    inside && /^[[:space:]]*cp "\$dep_path" "\$dep_dest"/ { print "copy" }
' "$ROOT/scripts/make_app.sh" | tr '\n' ' ')"
[ "$EMBED_ORDER" = "check copy " ] \
    && pass "make_app.sh checks each embedded dylib before copying it" \
    || fail "make_app.sh checks each embedded dylib before copying it" "order found: '$EMBED_ORDER'"

# The embedding step itself, with the functions of make_app.sh and libraries
# linked as scripts/build-native-libs.sh links them: the app links libsybdb,
# and that one links libssl, by their paths in the prefix.
awk '/^(quiet_install_name_tool|to_embed|embed_nonsystem_dep|embed_deps_of)\(\) \{/ { p = 1 } p { print } /^}/ { p = 0 }' \
    "$ROOT/scripts/make_app.sh" > "$TMP/embed-functions.sh"
embed() { # embed <prefix the app is linked with>
    rm -rf "$TMP/app"; mkdir -p "$TMP/app/Contents/Frameworks" "$1/lib"
    echo 'int ssl(void) { return 0; }' > "$TMP/ssl.c"
    echo 'int ssl(void); int dbopen(void) { return ssl(); }' > "$TMP/sybdb.c"
    echo 'int dbopen(void); int main(void) { return dbopen(); }' > "$TMP/main.c"
    clang -dynamiclib -install_name "$1/lib/libssl.4.dylib" -o "$1/lib/libssl.4.dylib" "$TMP/ssl.c"
    clang -dynamiclib -install_name "$1/lib/libsybdb.5.dylib" -o "$1/lib/libsybdb.5.dylib" "$TMP/sybdb.c" "$1/lib/libssl.4.dylib"
    clang -o "$TMP/app/BerryDB" "$TMP/main.c" "$1/lib/libsybdb.5.dylib" -Wl,-headerpad_max_install_names
    (cd "$1/lib" && shasum -a 256 *.dylib) > "$1/libraries.sha256"
    set +e
    OUT="$(cd "$ROOT" && BERRYDB_NATIVE_LIBS="$NATIVE" bash -eu -c '
        APP="$1"; PG_TOOLS_PREFIX="$2"; EMBED_LEDGER="$3"; : > "$EMBED_LEDGER"
        . "$4"
        embed_deps_of "$APP/BerryDB"' scripts/make_app.sh "$TMP/app" "$PG" "$TMP/ledger-app" "$TMP/embed-functions.sh" 2>&1)"
    CODE=$?
    set -e
}
loads() { otool -L "$1" | awk '/^\t/ && $1 !~ /^\/usr\/lib\// { print $1 }' | tr '\n' ' '; }
rm -rf "$NATIVE"
embed "$NATIVE"
F="$TMP/app/Contents/Frameworks"
if [ "$CODE" -eq 0 ] && [ "$(ls "$F" | tr '\n' ' ')" = "libssl.4.dylib libsybdb.5.dylib " ] \
    && [ "$(loads "$TMP/app/BerryDB")" = "@rpath/libsybdb.5.dylib " ] \
    && [ "$(loads "$F/libsybdb.5.dylib")" = "@rpath/libsybdb.5.dylib @rpath/libssl.4.dylib " ]; then
    pass "make_app.sh embeds the libraries of the pinned build and links them inside the app"
else
    fail "make_app.sh embeds the libraries of the pinned build and links them inside the app" "exit=$CODE out: $OUT"
fi
embed "$PG"
expect_refused "make_app.sh refuses an app linked with a library from elsewhere" "is not from $NATIVE/lib"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-embed-source tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
