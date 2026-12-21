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
    inside && /^[[:space:]]*sh .*check-embed-source\.sh" "\$EMBED_LEDGER" "\$dep_path"/ { print "check" }
    inside && /^[[:space:]]*cp "\$dep_path" "\$dep_dest"/ { print "copy" }
' "$ROOT/scripts/make_app.sh" | tr '\n' ' ')"
[ "$EMBED_ORDER" = "check copy " ] \
    && pass "make_app.sh checks each embedded dylib before copying it" \
    || fail "make_app.sh checks each embedded dylib before copying it" "order found: '$EMBED_ORDER'"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-embed-source tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
