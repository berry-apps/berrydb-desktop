#!/usr/bin/env bash
# Tests for where scripts/build-pg-tools.sh takes OpenSSL, LZ4 and Zstd from.
# Each case runs a copy of the real script in a throwaway repository, with
# brew and curl replaced by stubs on PATH. curl serves a source release whose
# configure script records its arguments and stops, so nothing is compiled
# and nothing reaches the network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

mkdir -p "$TMP/scripts" "$TMP/deploy" "$TMP/bin" "$TMP/src/postgresql-9.9"
cp "$ROOT/scripts/build-pg-tools.sh" "$TMP/scripts/"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\nexit 1\n' "$TMP/configure-arguments" > "$TMP/src/postgresql-9.9/configure"
chmod +x "$TMP/src/postgresql-9.9/configure"
tar -cjf "$TMP/source.tar.bz2" -C "$TMP/src" postgresql-9.9
echo "9.9 $(shasum -a 256 "$TMP/source.tar.bz2" | cut -d' ' -f1)" > "$TMP/deploy/postgresql-version.txt"

prefix() { # prefix <dir>: OpenSSL, LZ4 and Zstd headers, as a build or a keg has them
    mkdir -p "$1/lib" "$1/include/openssl"
    touch "$1/include/lz4.h" "$1/include/zstd.h"
}
prefix "$TMP/native"
for keg in openssl/4 freetds/1 lz4/1 zstd/1; do prefix "$TMP/kegs/$keg"; done
# A libsybdb that links the OpenSSL of its keg.
echo 'int ssl(void) { return 0; }' > "$TMP/ssl.c"
echo 'int ssl(void); int dbopen(void) { return ssl(); }' > "$TMP/sybdb.c"
clang -dynamiclib -install_name "$TMP/kegs/openssl/4/lib/libssl.4.dylib" -o "$TMP/kegs/openssl/4/lib/libssl.4.dylib" "$TMP/ssl.c"
clang -dynamiclib -o "$TMP/kegs/freetds/1/lib/libsybdb.5.dylib" "$TMP/sybdb.c" "$TMP/kegs/openssl/4/lib/libssl.4.dylib"
cat > "$TMP/bin/brew" <<STUB
#!/bin/sh
echo "brew \$*" >> "$TMP/calls.log"
[ "\$1" = --prefix ] && echo "$TMP/kegs/\$2/1"
STUB
cat > "$TMP/bin/curl" <<STUB
#!/bin/sh
while [ \$# -gt 0 ]; do case "\$1" in -o) cp "$TMP/source.tar.bz2" "\$2" ;; esac; shift; done
STUB
chmod +x "$TMP/bin/brew" "$TMP/bin/curl"

run() { # run [NAME=value...] -- [arguments...]; sets OUT
    local assignments=()
    while [ "$1" != -- ]; do assignments+=("$1"); shift; done
    shift
    : > "$TMP/calls.log"
    rm -f "$TMP/configure-arguments"
    OUT="$(env -u BERRYDB_NATIVE_LIBS -u OPENSSL_PREFIX -u BERRYDB_PG_TOOLS_DIR PATH="$TMP/bin:$PATH" \
        ${assignments[@]+"${assignments[@]}"} sh "$TMP/scripts/build-pg-tools.sh" "$@" 2>&1)" || true
}
expect() { # expect <name> <condition...>
    local name="$1"; shift
    if "$@"; then pass "$name"; else fail "$name" "out: $OUT; brew: $(cat "$TMP/calls.log"); configure: $(cat "$TMP/configure-arguments" 2>/dev/null)"; fi
}
uses() { grep -qF -- "-I$1/include -I$2/include -I$3/include" "$TMP/configure-arguments"; }

echo "testing $ROOT/scripts/build-pg-tools.sh"

N="$TMP/native"
run BERRYDB_NATIVE_LIBS="$N" OPENSSL_PREFIX=/elsewhere -- --inputs
expect "the pinned libraries are the three inputs" [ "$OUT" = "$N"$'\n'"$N"$'\n'"$N" ]
expect "Homebrew is not asked for them" [ ! -s "$TMP/calls.log" ]
run BERRYDB_NATIVE_LIBS="$N" --
expect "configure gets the pinned libraries" uses "$N" "$N" "$N"
expect "the build does not ask Homebrew either" [ ! -s "$TMP/calls.log" ]

K="$TMP/kegs"
run -- --inputs
expect "without them the inputs are Homebrew's, with the OpenSSL libsybdb links" \
    [ "$OUT" = "$K/openssl/4"$'\n'"$K/lz4/1"$'\n'"$K/zstd/1" ]
run --
expect "configure then gets Homebrew's" uses "$K/openssl/4" "$K/lz4/1" "$K/zstd/1"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All build-pg-tools tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
