#!/bin/bash
# Writes a copy of MCP/Info.plist carrying a release's version numbers and
# prints its path, for the BerryDBMCP target to embed (BERRYDB_HELPER_INFO_PLIST
# in Package.swift). The helper reports the version it embeds, so it must be
# stamped before the helper is linked; the committed file carries no version,
# so a plain `swift build` reports "dev".
#
# Usage: scripts/stamp-helper-info-plist.sh <version> <build> <output-dir>
#
# The copy goes to <output-dir>/<version>-<build>/Info.plist. A new version
# gives a new path, which changes the linker flags and so relinks the helper:
# the linker reads the file but SwiftPM does not track it as an input.
set -euo pipefail

[ "$#" -eq 3 ] || { echo "usage: $0 <version> <build> <output-dir>" >&2; exit 2; }
VERSION="$1"
BUILD="$2"
OUT="$3"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# The numbers become a path component and plist strings.
for value in "$VERSION" "$BUILD"; do
    [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9.+-]*$ ]] \
        || { echo "FAIL: version numbers may hold letters, digits, '.', '+' and '-' only: '$value'" >&2; exit 1; }
done

DIR="$OUT/$VERSION-$BUILD"
mkdir -p "$DIR"
cp "$ROOT/MCP/Info.plist" "$DIR/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$DIR/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$DIR/Info.plist"
plutil -lint -s "$DIR/Info.plist"
echo "$DIR/Info.plist"
