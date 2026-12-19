#!/bin/sh
# Downloads the FreeTDS source release that every BerryDB release publishes
# next to the app (LGPL-2.1 sections 6(a) and 6(d)), and refuses it unless it
# is byte-for-byte the release the shipped libsybdb was built from.
#
# The version comes from deploy/freetds-version.txt, which scripts/check-size.sh
# compares with the embedded library. The tarball's SHA-256 is pinned in
# deploy/freetds-source.sha256. Two checks tie the published source to the
# shipped binary:
#   - Homebrew's freetds formula, whose bottle is the libsybdb the app embeds,
#     must build this version from the same freetds.org URL with the same
#     digest (`brew info --json=v2 freetds`), and apply no patch to it: a
#     patched bottle's complete source would be the tarball plus the patch.
#     The formula revision is printed into the log;
#   - the downloaded file must have the pinned digest and be a bzip2 tar.
# The file is written under a temporary name and renamed only after both, so a
# refused download never sits in the release directory.
#
# Usage:  scripts/fetch-freetds-source.sh <directory>
#         scripts/fetch-freetds-source.sh --check-pin
#             only checks that a digest is pinned for the pinned version.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$#" -eq 1 ] || fail "usage: scripts/fetch-freetds-source.sh <directory> | --check-pin"

VERSION="$(tr -d '[:space:]' < "$ROOT/deploy/freetds-version.txt")"
printf '%s\n' "$VERSION" | grep -Eqx '[0-9]+(\.[0-9]+)+' \
    || fail "deploy/freetds-version.txt holds '$VERSION', not a dotted version number"
TARBALL="freetds-$VERSION.tar.bz2"
URL="https://www.freetds.org/files/stable/$TARBALL"

PINNED="$(awk -v f="$TARBALL" '$1 !~ /^#/ && $2 == f {print $1}' "$ROOT/deploy/freetds-source.sha256")"
[ -n "$PINNED" ] || fail "deploy/freetds-source.sha256 has no digest for $TARBALL; add the SHA-256 of $URL, checked against Homebrew's freetds formula"
[ "$(printf '%s\n' "$PINNED" | wc -l | tr -d ' ')" = 1 ] \
    || fail "deploy/freetds-source.sha256 has more than one digest for $TARBALL"
printf '%s\n' "$PINNED" | grep -Eqx '[0-9a-f]{64}' \
    || fail "deploy/freetds-source.sha256 has '$PINNED' for $TARBALL, not a SHA-256 digest"

if [ "$1" = "--check-pin" ]; then
    echo "OK: $TARBALL is pinned to $PINNED"
    exit 0
fi

DEST="$1"
[ -d "$DEST" ] || fail "$DEST is not a directory"

FORMULA="$(brew info --json=v2 freetds)" || fail "cannot read Homebrew's freetds formula (brew info --json=v2 freetds)"
BREW="$(printf '%s' "$FORMULA" | python3 -I -c '
import json, sys
formula = json.load(sys.stdin)["formulae"][0]
stable = formula["urls"]["stable"]
print(formula["versions"]["stable"], stable["url"], stable["checksum"])
')" || fail "cannot parse Homebrew's freetds formula"
[ "$BREW" = "$VERSION $URL $PINNED" ] \
    || fail "Homebrew's freetds formula builds '$BREW', not '$VERSION $URL $PINNED'; the shipped libsybdb would not come from the source this release publishes"
# `patches` lists patches fetched from a URL or inline; `local_patch_checksums`
# those kept in Homebrew's own repository. Both must be present and empty.
PATCHES="$(printf '%s' "$FORMULA" | python3 -I -c '
import json, sys
formula = json.load(sys.stdin)["formulae"][0]
if "patches" not in formula or "local_patch_checksums" not in formula:
    print("unknown: the formula description has no patches or local_patch_checksums field")
elif formula["patches"] or formula["local_patch_checksums"]:
    print(json.dumps({"patches": formula["patches"], "local_patch_checksums": formula["local_patch_checksums"]}))
')" || fail "cannot parse Homebrew's freetds formula"
[ -z "$PATCHES" ] \
    || fail "Homebrew's freetds formula patches the source ($PATCHES); the tarball alone would not be the complete source of the shipped libsybdb, so the patches must be published with it"
REVISION="$(printf '%s' "$FORMULA" | python3 -I -c '
import json, sys
print(json.load(sys.stdin)["formulae"][0].get("revision", "unknown"))
')" || fail "cannot parse Homebrew's freetds formula"

PARTIAL="$DEST/$TARBALL.partial"
trap 'rm -f "$PARTIAL"' EXIT
curl -fsSL --proto '=https' --proto-redir '=https' -o "$PARTIAL" "$URL" \
    || fail "downloading $URL failed"
ACTUAL="$(shasum -a 256 "$PARTIAL" | awk '{print $1}')"
[ "$ACTUAL" = "$PINNED" ] \
    || fail "$TARBALL from $URL has SHA-256 $ACTUAL, not the pinned $PINNED"
tar -tjf "$PARTIAL" >/dev/null 2>&1 || fail "$TARBALL is not a bzip2 tar archive"
mv "$PARTIAL" "$DEST/$TARBALL"
echo "fetched $TARBALL ($(du -h "$DEST/$TARBALL" | cut -f1)), SHA-256 $ACTUAL, the pinned digest and the one Homebrew's formula builds (formula revision $REVISION, no patches)"
