#!/bin/sh
# Records which file scripts/make_app.sh copies into Contents/Frameworks under
# each name, and fails before a bundle mixes sources:
#   - Contents/Frameworks holds one file per name, so a second, different file
#     with a name already embedded would be dropped without a word;
#   - libssl and libcrypto must come from the same directory, that is the same
#     OpenSSL installation. libssl carries no version string of its own, so
#     this is what ties it to the release libcrypto's version string names
#     (scripts/check-bundled-library-versions.sh).
#   - with BERRYDB_NATIVE_LIBS set, as in every release, each library must be
#     one that scripts/build-native-libs.sh built into that prefix from the
#     pinned sources, byte for byte: its SHA-256 is compared with the list the
#     build wrote (libraries.sha256). The exception is libpq, which
#     scripts/build-pg-tools.sh builds from its own pinned source into
#     PG_TOOLS_PREFIX.
# Paths are compared after resolving symlinks: Homebrew's opt/<formula> is a
# symlink to the versioned keg in its Cellar.
#
# Usage: scripts/check-embed-source.sh <ledger file> <path of the dylib>
#   The ledger holds one "<name><TAB><resolved path>" line per embedded file;
#   start each bundle with an empty one.
set -eu

[ "$#" -eq 2 ] || { echo "usage: check-embed-source.sh <ledger file> <dylib path>" >&2; exit 2; }
LEDGER="$1"
SOURCE="$2"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$SOURCE" ] || fail "$SOURCE, which a binary in the bundle links, does not exist"
real() { python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"; }
REAL="$(real "$SOURCE")"
NAME="$(basename "$SOURCE")"
TAB="$(printf '\t')"
[ -f "$LEDGER" ] || : > "$LEDGER"

PREVIOUS="$(awk -F "$TAB" -v n="$NAME" '$1 == n { print $2; exit }' "$LEDGER")"
if [ -n "$PREVIOUS" ]; then
    [ "$PREVIOUS" = "$REAL" ] \
        || fail "two different files are both named $NAME: $PREVIOUS and $REAL; Contents/Frameworks can hold only one of them"
    exit 0
fi

if [ -n "${BERRYDB_NATIVE_LIBS:-}" ]; then
    case "$NAME" in
        libpq.*) BUILT="$(real "${PG_TOOLS_PREFIX:?}")/lib" ;;
        *) BUILT="$(real "$BERRYDB_NATIVE_LIBS")/lib" ;;
    esac
    [ "$(dirname "$REAL")" = "$BUILT" ] \
        || fail "$REAL is not from $BUILT; this build embeds only libraries built from the pinned sources"
    case "$NAME" in
        libpq.*) ;;
        *)
            DIGEST="$(shasum -a 256 "$REAL" | cut -d' ' -f1)"
            grep -qxF "$DIGEST  $(basename "$REAL")" "$BERRYDB_NATIVE_LIBS/libraries.sha256" \
                || fail "$REAL has SHA-256 $DIGEST, which is not the one $BERRYDB_NATIVE_LIBS/libraries.sha256 lists for it"
            ;;
    esac
fi

case "$NAME" in
    libssl*|libcrypto*)
        DIR="$(dirname "$REAL")"
        OTHER="$(awk -F "$TAB" -v d="$DIR" '($1 ~ /^libssl/ || $1 ~ /^libcrypto/) { n = split($2, p, "/"); dir = substr($2, 1, length($2) - length(p[n]) - 1); if (dir != d) { print $2; exit } }' "$LEDGER")"
        [ -z "$OTHER" ] \
            || fail "$REAL and $OTHER come from different OpenSSL installations; libssl and libcrypto must be one release"
        ;;
esac

printf '%s\t%s\n' "$NAME" "$REAL" >> "$LEDGER"
echo "embedding $NAME from $REAL"
