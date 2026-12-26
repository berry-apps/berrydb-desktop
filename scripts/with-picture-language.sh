#!/bin/sh
# Runs a test command with the app's texts in another language, so that every
# picture test draws its views in that language. For looking at pictures only:
# tests that compare texts expect English and fail under it.
#
# The texts are always looked up in the language of the test process, which is
# English. The accessor that SwiftPM generates for a debug build looks for
# resource bundles in PACKAGE_RESOURCE_BUNDLE_PATH first (seen in the
# generated file on macOS 27.3), so this puts copies there in which the texts
# of the language stand under the name of the English ones. They come from
# the sources, so a change of a text alone needs no build. The format of
# numbers and dates stays that of the Mac.
#
# Usage: BERRYDB_PICTURES=<folder> scripts/with-picture-language.sh vi \
#          swift test --filter <picture suite>
set -eu

[ $# -ge 2 ] || { echo "usage: $0 <language> <command> [argument…]" >&2; exit 2; }
language="$1"
shift

root="$(cd "$(dirname "$0")/.." && pwd)"
bundles="$(mktemp -d "${TMPDIR:-/tmp}/berrydb-texts.XXXXXX")"
trap 'rm -rf "$bundles"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

found=0
for texts in "$root"/Packages/*/Sources/Resources/"$language".lproj; do
    [ -d "$texts" ] || continue
    found=1
    resources="$(dirname "$texts")"
    module="$(basename "$(dirname "$(dirname "$resources")")")"
    copy="$bundles/BerryDB_$module.bundle"
    cp -R "$resources" "$copy"
    cp "$texts"/* "$copy/en.lproj/"
done
[ "$found" -eq 1 ] || { echo "no texts in \"$language\"" >&2; exit 2; }

status=0
PACKAGE_RESOURCE_BUNDLE_PATH="$bundles" "$@" || status=$?
exit "$status"
