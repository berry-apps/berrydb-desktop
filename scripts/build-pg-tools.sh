#!/bin/sh
# Build libpq, psql and pg_restore from the PostgreSQL source release pinned
# in deploy/postgresql-version.txt into .build-pg-tools/<version>, the prefix
# make_app.sh copies from.
#
# Built from source rather than taken from Homebrew's libpq because that psql
# links GNU readline (GPL-3.0), which cannot ship inside this app. psql only
# runs non-interactively here (`psql -f <file>`), so line editing is never
# used, and the app's own PostgreSQL driver has no Kerberos support, so the
# tools are configured without readline, ICU and GSSAPI. OpenSSL, lz4 and zstd
# are the only non-system libraries they link; the last two are needed to
# restore archives made with `pg_dump -Z lz4` and `-Z zstd`.
#
# Idempotent: an existing prefix for the pinned version is reused. Override the
# destination with BERRYDB_PG_TOOLS_DIR.
#
# With BERRYDB_NATIVE_LIBS set, as in the release, the App Store build and CI,
# OpenSSL, lz4 and zstd are the ones scripts/build-native-libs.sh built into
# that prefix from the pinned sources. Otherwise they are Homebrew's; OpenSSL
# is then the one FreeTDS's libsybdb links, read from the library itself, so
# the two cannot diverge into two OpenSSL copies in the app. OPENSSL_PREFIX
# names another one. `--inputs` prints the three resolved paths for the CI
# cache key, because the tools' content depends on them; both a prefix of
# build-native-libs.sh and a Homebrew keg change their path with the version.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_FILE="$ROOT/deploy/postgresql-version.txt"
read -r VERSION SHA256 <<EOF_VERSION
$(grep -v '^#' "$VERSION_FILE" | grep -v '^[[:space:]]*$' | head -1)
EOF_VERSION
[ -n "${VERSION:-}" ] && [ -n "${SHA256:-}" ] || { echo "FAIL: $VERSION_FILE needs '<version> <sha256>'" >&2; exit 1; }

# Where lz4 or zstd is, with what decides its content in the path: the prefix
# built from the pinned sources, or the keg a Homebrew formula resolves to.
library_prefix() { realpath "${BERRYDB_NATIVE_LIBS:-$(brew --prefix "$1")}"; }

# OpenSSL prefix taken from what libsybdb links, e.g. <prefix>/lib/libssl.4.dylib.
resolve_openssl() {
    if [ -n "${BERRYDB_NATIVE_LIBS:-}" ]; then echo "$BERRYDB_NATIVE_LIBS"; return; fi
    if [ -n "${OPENSSL_PREFIX:-}" ]; then echo "$OPENSSL_PREFIX"; return; fi
    sybdb="$(brew --prefix freetds 2>/dev/null)/lib/libsybdb.5.dylib"
    [ -f "$sybdb" ] || { echo "FAIL: cannot find libsybdb ($sybdb) to read its OpenSSL from; brew install freetds or set OPENSSL_PREFIX" >&2; return 1; }
    ssl="$(otool -L "$sybdb" | awk '/libssl[^ ]*\.dylib/ {print $1; exit}')"
    case "$ssl" in
        /*) dirname "$(dirname "$ssl")" ;;
        *) echo "FAIL: $sybdb does not link an absolute libssl path (found '${ssl:-none}'); set OPENSSL_PREFIX" >&2; return 1 ;;
    esac
}

if [ "${1:-}" = "--inputs" ]; then
    resolve_openssl >/dev/null || exit 1
    printf '%s\n%s\n%s\n' "$(realpath "$(resolve_openssl)")" "$(library_prefix lz4)" "$(library_prefix zstd)"
    exit 0
fi

BASE="${BERRYDB_PG_TOOLS_DIR:-$ROOT/.build-pg-tools}"
PREFIX="$BASE/$VERSION"
# What the build depends on besides the pinned source: this script and the
# toolchain inputs. A prefix built from different ones is rebuilt, not reused.
STAMP="$( { cat "$0"; "$0" --inputs; } | shasum -a 256 | awk '{print $1}')"
if [ -x "$PREFIX/bin/psql" ] && [ -x "$PREFIX/bin/pg_restore" ] && [ -f "$PREFIX/lib/libpq.5.dylib" ] \
    && [ "$(cat "$PREFIX/.build-stamp" 2>/dev/null)" = "$STAMP" ]; then
    echo "note: PostgreSQL tools $VERSION already built in $PREFIX" >&2
    exit 0
fi

OPENSSL_PREFIX="$(resolve_openssl)" || exit 1
[ -d "$OPENSSL_PREFIX/include/openssl" ] || { echo "FAIL: no OpenSSL headers in $OPENSSL_PREFIX" >&2; exit 1; }
LZ4_PREFIX="${BERRYDB_NATIVE_LIBS:-$(brew --prefix lz4)}"
ZSTD_PREFIX="${BERRYDB_NATIVE_LIBS:-$(brew --prefix zstd)}"
[ -f "$LZ4_PREFIX/include/lz4.h" ] && [ -f "$ZSTD_PREFIX/include/zstd.h" ] \
    || { echo "FAIL: lz4 and zstd are needed (brew install lz4 zstd)" >&2; exit 1; }

# The app's minimum macOS (Package.swift platforms). Without it the tools are
# built for the build machine's own release and scripts/check-minos.sh rejects
# them whenever that is newer than the app's minimum.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/berrydb-pg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

TARBALL="postgresql-$VERSION.tar.bz2"
curl -fsSL --proto '=https' --proto-redir '=https' -o "$WORK/$TARBALL" "https://ftp.postgresql.org/pub/source/v$VERSION/$TARBALL"
ACTUAL="$(shasum -a 256 "$WORK/$TARBALL" | awk '{print $1}')"
if [ "$ACTUAL" != "$SHA256" ]; then
    echo "FAIL: $TARBALL digest $ACTUAL does not match the pinned $SHA256" >&2
    exit 1
fi

tar -xjf "$WORK/$TARBALL" -C "$WORK"
SRC="$WORK/postgresql-$VERSION"
# Installed under DESTDIR and moved into place at the end, so a failed build
# never leaves a partial prefix that the idempotence check above would trust.
# The configured prefix stays the final one because libpq records it as its
# install name, which make_app.sh rewrites.
STAGE="$WORK/stage"

JOBS="$(sysctl -n hw.ncpu)"
# The LZ4_* and ZSTD_* variables stand in for pkg-config, which configure runs
# to find those two libraries and which a Mac may not have: without them
# configure stopped at "To get pkg-config" on a machine lacking it.
cd "$SRC"
./configure --prefix="$PREFIX" \
    --without-readline --without-icu --without-gssapi \
    --with-ssl=openssl --with-lz4 --with-zstd \
    CPPFLAGS="-I$OPENSSL_PREFIX/include -I$LZ4_PREFIX/include -I$ZSTD_PREFIX/include" \
    LDFLAGS="-L$OPENSSL_PREFIX/lib -L$LZ4_PREFIX/lib -L$ZSTD_PREFIX/lib" \
    LZ4_CFLAGS="-I$LZ4_PREFIX/include" LZ4_LIBS="-L$LZ4_PREFIX/lib -llz4" \
    ZSTD_CFLAGS="-I$ZSTD_PREFIX/include" ZSTD_LIBS="-L$ZSTD_PREFIX/lib -lzstd" >"$WORK/configure.log" 2>&1 \
    || { tail -30 "$WORK/configure.log" >&2; echo "FAIL: configure" >&2; exit 1; }

# Only the client side: libpq, psql and pg_dump (which also builds and
# installs pg_restore). The server is not built.
for dir in src/include src/common src/port src/interfaces/libpq src/fe_utils src/bin/psql src/bin/pg_dump; do
    make -C "$dir" -j "$JOBS" >>"$WORK/build.log" 2>&1 \
        || { tail -30 "$WORK/build.log" >&2; echo "FAIL: building $dir" >&2; exit 1; }
done
for dir in src/include src/interfaces/libpq src/bin/psql src/bin/pg_dump; do
    make -C "$dir" install DESTDIR="$STAGE" >>"$WORK/build.log" 2>&1 \
        || { tail -30 "$WORK/build.log" >&2; echo "FAIL: installing $dir" >&2; exit 1; }
done
rm -rf "$PREFIX"
mkdir -p "$BASE"
mv "$STAGE$PREFIX" "$PREFIX"
printf '%s\n' "$STAMP" > "$PREFIX/.build-stamp"
echo "note: built PostgreSQL tools $VERSION into $PREFIX" >&2
