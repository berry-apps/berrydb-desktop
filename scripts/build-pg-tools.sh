#!/bin/sh
# Build libpq, psql and pg_restore from the PostgreSQL source release pinned
# in deploy/postgresql-version.txt into .build-pg-tools/<version>, the prefix
# make_app.sh copies from.
#
# Built from source rather than taken from Homebrew's libpq because that psql
# links GNU readline (GPL-3.0), which cannot ship inside this app. psql only
# runs non-interactively here (`psql -f <file>`), so line editing is never
# used, and the app's own PostgreSQL driver has no Kerberos support, so the
# tools are configured without readline, ICU and GSSAPI. That also leaves
# OpenSSL as the only non-system library they link.
#
# Idempotent: an existing prefix for the pinned version is reused. Override the
# destination with BERRYDB_PG_TOOLS_DIR and the OpenSSL location with
# OPENSSL_PREFIX (default: Homebrew's openssl, the one FreeTDS links).
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_FILE="$ROOT/deploy/postgresql-version.txt"
read -r VERSION SHA256 <<EOF_VERSION
$(grep -v '^#' "$VERSION_FILE" | grep -v '^[[:space:]]*$' | head -1)
EOF_VERSION
[ -n "${VERSION:-}" ] && [ -n "${SHA256:-}" ] || { echo "FAIL: $VERSION_FILE needs '<version> <sha256>'" >&2; exit 1; }

BASE="${BERRYDB_PG_TOOLS_DIR:-$ROOT/.build-pg-tools}"
PREFIX="$BASE/$VERSION"
if [ -x "$PREFIX/bin/psql" ] && [ -x "$PREFIX/bin/pg_restore" ] && [ -f "$PREFIX/lib/libpq.5.dylib" ]; then
    echo "note: PostgreSQL tools $VERSION already built in $PREFIX" >&2
    exit 0
fi

OPENSSL_PREFIX="${OPENSSL_PREFIX:-$(brew --prefix openssl)}"
[ -d "$OPENSSL_PREFIX/include/openssl" ] || { echo "FAIL: no OpenSSL headers in $OPENSSL_PREFIX (brew install openssl)" >&2; exit 1; }

# The app's minimum macOS (Package.swift platforms). Without it the tools are
# built for the build machine's own release and scripts/check-minos.sh rejects
# them whenever that is newer than the app's minimum.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/berrydb-pg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

TARBALL="postgresql-$VERSION.tar.bz2"
curl -fsSL -o "$WORK/$TARBALL" "https://ftp.postgresql.org/pub/source/v$VERSION/$TARBALL"
ACTUAL="$(shasum -a 256 "$WORK/$TARBALL" | awk '{print $1}')"
if [ "$ACTUAL" != "$SHA256" ]; then
    echo "FAIL: $TARBALL digest $ACTUAL does not match the pinned $SHA256" >&2
    exit 1
fi

tar -xjf "$WORK/$TARBALL" -C "$WORK"
SRC="$WORK/postgresql-$VERSION"
rm -rf "$PREFIX"
mkdir -p "$PREFIX"

JOBS="$(sysctl -n hw.ncpu)"
cd "$SRC"
./configure --prefix="$PREFIX" \
    --without-readline --without-icu --without-gssapi \
    --with-ssl=openssl \
    CPPFLAGS="-I$OPENSSL_PREFIX/include" LDFLAGS="-L$OPENSSL_PREFIX/lib" >"$WORK/configure.log" 2>&1 \
    || { tail -30 "$WORK/configure.log" >&2; echo "FAIL: configure" >&2; exit 1; }

# Only the client side: libpq, psql and pg_dump (which also builds and
# installs pg_restore). The server is not built.
for dir in src/include src/common src/port src/interfaces/libpq src/fe_utils src/bin/psql src/bin/pg_dump; do
    make -C "$dir" -j "$JOBS" >>"$WORK/build.log" 2>&1 \
        || { tail -30 "$WORK/build.log" >&2; echo "FAIL: building $dir" >&2; exit 1; }
done
for dir in src/include src/interfaces/libpq src/bin/psql src/bin/pg_dump; do
    make -C "$dir" install >>"$WORK/build.log" 2>&1 \
        || { tail -30 "$WORK/build.log" >&2; echo "FAIL: installing $dir" >&2; exit 1; }
done
echo "note: built PostgreSQL tools $VERSION into $PREFIX" >&2
