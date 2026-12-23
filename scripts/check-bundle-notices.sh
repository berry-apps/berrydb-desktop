#!/bin/sh
# Fails when a packaged bundle does not carry the third-party notices of the
# repository it was built from.
#
# scripts/make_app.sh has scripts/third-party/generate-notices.py write
# THIRD-PARTY-NOTICES.md into Contents/Resources/Acknowledgements/, every
# licence text it names into licenses/ beside it, and an index of the
# components of the bundle, Acknowledgements.json. MIT, BSD and Apache-2.0
# require those notices in every copy of the software, so a bundle without
# them, or with the notices of an earlier state of the repository, must not
# ship. Checked here:
#
#   THIRD-PARTY-NOTICES.md   present and identical to the repository's file.
#   licenses/<name>          for every deploy/third-party-notices/*.txt,
#                            present and identical to it.
#   licenses/LICENSE-sqlite-vec.txt
#                            identical to the licence beside the vendored
#                            sqlite-vec sources.
#   licenses/NOTICE-FreeTDS.txt
#                            starts with the repository's text. When the
#                            bundle embeds FreeTDS, make_app.sh appends the
#                            embedded version and its source address to the
#                            copy in Contents/Resources, which
#                            scripts/check-size.sh requires; the copy here
#                            must then be that file.
#   Acknowledgements.json    lists every component of this variant and no
#                            other, each with its licence texts in the
#                            folder: generate-notices.py --check-bundle. An
#                            app that links Sparkle is the direct download;
#                            the framework itself is embedded later, by
#                            deploy/release.sh. FreeTDS and OpenSSL are
#                            expected when Contents/Frameworks holds them.
#
# scripts/check-size.sh runs it on the release and App Store bundles, and CI
# runs it on the App Store bundle it builds for every pull request. It reads
# the repository's files under the current directory, as check-size.sh does,
# so it runs from the repository root.
#
# Usage: scripts/check-bundle-notices.sh [path/to/BerryDB.app]
#        (default: dist/BerryDB.app)
set -eu

[ "$#" -le 1 ] || { echo "usage: $0 [path/to/BerryDB.app]" >&2; exit 2; }
APP="${1:-dist/BerryDB.app}"
IN_BUNDLE="Contents/Resources/Acknowledgements"
ACK="$APP/$IN_BUNDLE"
LICENSES_SOURCE="deploy/third-party-notices"
SQLITE_VEC_LICENSE="Packages/BerryStore/Sources/CSQLiteVec/LICENSE"

[ -d "$APP" ] || { echo "FAIL: $APP does not exist" >&2; exit 1; }
[ -f THIRD-PARTY-NOTICES.md ] || {
    echo "FAIL: THIRD-PARTY-NOTICES.md is not in the current directory; run from the repository root" >&2
    exit 1
}

PROBLEMS=""
problem() {
    PROBLEMS="$PROBLEMS
  $1"
}

# identical <repository file> <path under Acknowledgements/>
identical() {
    if [ ! -f "$ACK/$2" ]; then
        problem "missing: $IN_BUNDLE/$2"
    elif ! cmp -s "$1" "$ACK/$2"; then
        problem "$IN_BUNDLE/$2 differs from $1"
    fi
}

identical THIRD-PARTY-NOTICES.md THIRD-PARTY-NOTICES.md

FOUND=0
for source in "$LICENSES_SOURCE"/*.txt; do
    [ -f "$source" ] || continue
    FOUND=1
    name="$(basename "$source")"
    if [ "$name" != NOTICE-FreeTDS.txt ]; then
        identical "$source" "licenses/$name"
        continue
    fi
    bundled="$ACK/licenses/$name"
    stamped="$APP/Contents/Resources/$name"
    if [ ! -f "$bundled" ]; then
        problem "missing: $IN_BUNDLE/licenses/$name"
    elif ! head -c "$(wc -c < "$source" | tr -d '[:space:]')" "$bundled" | cmp -s - "$source"; then
        problem "$IN_BUNDLE/licenses/$name does not start with $source"
    elif [ -f "$stamped" ] && ! cmp -s "$stamped" "$bundled"; then
        problem "$IN_BUNDLE/licenses/$name differs from Contents/Resources/$name, which names the embedded FreeTDS version"
    elif [ ! -f "$stamped" ] && ! cmp -s "$source" "$bundled"; then
        problem "$IN_BUNDLE/licenses/$name differs from $source"
    fi
done
[ "$FOUND" -eq 1 ] || problem "no licence text found in $LICENSES_SOURCE"

if [ -f "$SQLITE_VEC_LICENSE" ]; then
    identical "$SQLITE_VEC_LICENSE" licenses/LICENSE-sqlite-vec.txt
else
    problem "missing in the repository: $SQLITE_VEC_LICENSE"
fi

VARIANT=appstore
if otool -L "$APP/Contents/MacOS/BerryDB" 2>/dev/null | grep -q 'Sparkle\.framework/'; then
    VARIANT=developer-id
fi
EMBEDDED=""
for library in "$APP"/Contents/Frameworks/*.dylib; do
    case "$(basename "$library")" in
        libsybdb*) EMBEDDED="$EMBEDDED,freetds" ;;
        libcrypto*) EMBEDDED="$EMBEDDED,openssl" ;;
    esac
done
INDEX_FAIL=0
python3 -I scripts/third-party/generate-notices.py --check-bundle "$ACK" \
    --variant "$VARIANT" --embedded "$EMBEDDED" || INDEX_FAIL=1

if [ "$INDEX_FAIL" -ne 0 ] && [ -z "$PROBLEMS" ]; then
    problem "$IN_BUNDLE/Acknowledgements.json or a file it names, as listed above"
fi
if [ -n "$PROBLEMS" ]; then
    echo "FAIL: the bundle does not carry the repository's third-party notices:" >&2
    printf '%s\n' "$PROBLEMS" | sed '/^$/d' >&2
    echo "  scripts/make_app.sh writes them; package the bundle again from this checkout." >&2
    exit 1
fi
echo "OK: third-party notices and licence texts in $IN_BUNDLE"
