#!/bin/sh
# Builds the three executables scripts/make_app.sh packages: the app and the
# berrydb-mcp and berrydb-ssh-supervisor helpers.
#
# Environment:
#   BERRYDB_PACKAGE_PATH    the root package to build, default this repository.
#   BERRYDB_BUILD_DIR       SwiftPM scratch path, default .build in that package.
#   BERRYDB_APP_PRODUCT     the app's executable product, default BerryApp.
#   BERRYDB_FORCE_RESOLVED  1 passes --force-resolved-versions. Off by default:
#                           Swift 6.1.2 then reports Package.resolved as out of
#                           date (scripts/check-resolved-pins.sh).
#   BERRYDB_BUILD_JOBS      how many build jobs run at once, default SwiftPM's
#                           choice.
# Relative paths start at the root of this repository.
#
# Usage:  scripts/build-products.sh <debug|release>
# Exit:   0 built, 1 a variable is refused or a build failed, 2 usage error.
set -eu

usage() { echo "usage: build-products.sh <debug|release>" >&2; exit 2; }
[ "$#" -eq 1 ] || usage
CONFIG="$1"
case "$CONFIG" in
    debug|release) ;;
    *) usage ;;
esac

PRODUCT="${BERRYDB_APP_PRODUCT:-BerryApp}"
# The name becomes a swift argument and a file name in the build directory.
# Letters are spelled out: what a range matches depends on the locale.
case "$PRODUCT" in
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-]*)
        echo "error: the product name '$PRODUCT' may hold only letters, digits, '_' and '-'" >&2
        exit 1
        ;;
esac

JOBS="${BERRYDB_BUILD_JOBS:-}"
case "$JOBS" in
    *[!0123456789]*|0*)
        echo "error: BERRYDB_BUILD_JOBS is '$JOBS', not a positive number" >&2
        exit 1
        ;;
esac

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

PACKAGE="${BERRYDB_PACKAGE_PATH:-.}"
SCRATCH="${BERRYDB_BUILD_DIR:-}"
# Absolute when the package path is set, so the directory does not depend on
# what SwiftPM resolves a relative one against.
if [ "$PACKAGE" != . ]; then
    case "$SCRATCH" in
        ""|/*) ;;
        *) SCRATCH="$ROOT/$SCRATCH" ;;
    esac
fi

set -- --package-path "$PACKAGE"
[ -z "$SCRATCH" ] || set -- "$@" --scratch-path "$SCRATCH"
[ "${BERRYDB_FORCE_RESOLVED:-}" != 1 ] || set -- "$@" --force-resolved-versions
[ -z "$JOBS" ] || set -- "$@" --jobs "$JOBS"
# The pass compute-escape-effects records that nothing escapes from a struct
# passed by its address, as one with a UUID or a Date is, even when the struct
# holds a closure or an object. Later passes then assume that a call changes
# nothing through it: they keep values from before the call, move reads out of
# loops and leave out copies. Seen with Swift 6.2.3, 6.4.4 and the snapshot of
# 2026-12-11. Every release build has these options, which
# scripts/test-build-products.sh checks. It also says when a compiler does not
# need them. Remove them once every compiler that builds a release has the fix
# for https://github.com/swiftlang/swift/issues/95911.
[ "$CONFIG" != release ] || set -- "$@" -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects

for product in "$PRODUCT" berrydb-mcp berrydb-ssh-supervisor; do
    swift build -c "$CONFIG" "$@" --product "$product"
done
