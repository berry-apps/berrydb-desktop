#!/bin/sh
# Run Sparkle's BinaryDelta tool to create a patch between two .app bundles.
#
# Extracted so deploy/upload-release.py has one thing to shell out to instead of
# hardcoding where BinaryDelta lives. BinaryDelta ships beside sign_update in
# the Sparkle artifact SwiftPM unpacks, and is looked up at that exact path, as
# scripts/sign-update.sh does for sign_update: a search of .build returns
# whichever match the file system lists first, which need not be the pinned
# release's tool. Signing the patch is not done here: scripts/sign-appcast.sh
# signs every delta, through scripts/sign-update.sh, in the step that holds
# the key.
#
# Exit codes matter to the caller: 2 means "BinaryDelta isn't available at all",
# which deploy/upload-release.py treats as "stop trying every candidate, not just
# this one" (see generate_deltas's _BinaryDeltaUnavailable). Any other non-zero
# exit is a per-pair failure the caller skips and moves on from.
set -eu

OLD_APP="${1:?usage: build-delta.sh <old-app> <new-app> <output-delta>}"
NEW_APP="${2:?usage: build-delta.sh <old-app> <new-app> <output-delta>}"
OUT="${3:?usage: build-delta.sh <old-app> <new-app> <output-delta>}"

BINARY_DELTA_BIN="${BINARY_DELTA_BIN:-.build/artifacts/sparkle/Sparkle/bin/BinaryDelta}"

if [ ! -x "$BINARY_DELTA_BIN" ]; then
    echo "build-delta: BinaryDelta tool not found (set BINARY_DELTA_BIN)" >&2
    exit 2
fi

[ -d "$OLD_APP" ] || { echo "build-delta: old app is not a directory: $OLD_APP" >&2; exit 1; }
[ -d "$NEW_APP" ] || { echo "build-delta: new app is not a directory: $NEW_APP" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
"$BINARY_DELTA_BIN" create "$OLD_APP" "$NEW_APP" "$OUT"
