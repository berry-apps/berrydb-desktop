#!/bin/sh
# Sign the deltas and the appcast that `upload-release.py prepare` staged, and
# verify both with SU_PUBLIC_ED_KEY before anything can upload them.
#
#   scripts/sign-appcast.sh [staging-dir]     default: dist/appcast
#
# In release.yml this step holds SPARKLE_PRIVATE_ED_KEY and no other secret
# (the build step holds it too, to sign the DMG). It installs nothing and runs
# only sign_update, swift, and python3 -I with the standard library
# (upload-release.py render). The workflow installs Python packages in another
# job, on another machine, and -I keeps PYTHONPATH, the user's site-packages
# and the script's own directory off sys.path, so no module there replaces the
# standard library while the key is in the environment. Locally the key stays
# in the login Keychain, as for release.sh. The interpreter is always python3:
# `make upload PYTHON=<venv>` exports PYTHON to every recipe, and -I does not
# take a venv's own site-packages off sys.path.
#
# On success the staging directory holds appcast.xml, signed and verified, and
# delta-signatures.tsv. On any failure appcast.xml is absent, so publish has
# nothing to upload.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAGING="${1:-dist/appcast}"
VERIFIER="$ROOT/scripts/sparkle-feed-signature.swift"

fail() { echo "sign-appcast: $*" >&2; exit 1; }

[ -n "${SU_PUBLIC_ED_KEY:-}" ] || fail "SU_PUBLIC_ED_KEY is not set; nothing could verify the signatures"
[ -f "$STAGING/plan.json" ] || fail "$STAGING/plan.json not found; run upload-release.py prepare first"

SIGNATURES="$STAGING/delta-signatures.tsv"
SIGNING="$STAGING/appcast.signing.xml"
rm -f "$STAGING/appcast.xml" "$SIGNING" "$SIGNATURES"
trap 'rm -f "$SIGNING"' EXIT
: > "$SIGNATURES"

# A delta prepare built and this step cannot sign fails the step, unlike a
# delta that could not be built. Skipping it is how every release from 1.1.1
# on shipped without deltas: the signing failure was a log line nobody read.
if [ -d "$STAGING/deltas" ]; then
    for delta in "$STAGING"/deltas/*.delta; do
        [ -e "$delta" ] || continue
        name="$(basename "$delta")"
        sig="$(sh "$ROOT/scripts/sign-update.sh" "$delta")"
        [ -n "$sig" ] || fail "no signature for $name"
        swift "$VERIFIER" verify-file "$delta" "$sig" >/dev/null \
            || fail "the signature of $name does not verify with SU_PUBLIC_ED_KEY"
        printf '%s\t%s\n' "$name" "$sig" >> "$SIGNATURES"
        echo "• signed $name"
    done
fi

python3 -I "$ROOT/deploy/upload-release.py" --staging "$STAGING" render "$SIGNING"
sh "$ROOT/scripts/sign-update.sh" "$SIGNING"
# The last change to the feed was the signature. This reads it as the app of
# this release does, so a feed the app would refuse is not handed on.
swift "$VERIFIER" verify-feed "$SIGNING" dev.berrydb.app
mv "$SIGNING" "$STAGING/appcast.xml"
echo "✓ $STAGING/appcast.xml is signed and verifies with SU_PUBLIC_ED_KEY"
