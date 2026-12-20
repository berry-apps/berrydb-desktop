#!/bin/sh
# Fetch the appcast clients read and verify its signature, and that every
# enclosure carries an edSignature, with SU_PUBLIC_ED_KEY alone.
#
#   scripts/verify-live-appcast.sh <feed-url> [expected-file]
#
# With expected-file (the release workflow, right after publishing), it first
# waits until the URL serves exactly those bytes: the CDN purge is asynchronous,
# and appcast.xml is uploaded with max-age=300, so for a few minutes the URL can
# still serve the previous feed. Without it (the daily check in
# appcast-watch.yml) it verifies whatever is served.
#
# Needs no secret. Retries are tunable for tests with APPCAST_FETCH_ATTEMPTS
# and APPCAST_FETCH_DELAY (seconds).
set -eu

URL="${1:?usage: verify-live-appcast.sh <feed-url> [expected-file]}"
EXPECTED="${2:-}"
ATTEMPTS="${APPCAST_FETCH_ATTEMPTS:-12}"
DELAY="${APPCAST_FETCH_DELAY:-30}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

[ -n "${SU_PUBLIC_ED_KEY:-}" ] || { echo "verify-live-appcast: SU_PUBLIC_ED_KEY is not set" >&2; exit 1; }
if [ -n "$EXPECTED" ] && [ ! -f "$EXPECTED" ]; then
    echo "verify-live-appcast: $EXPECTED not found" >&2
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FETCHED="$TMP/appcast.xml"

attempt=1
while :; do
    # https only and no redirect followed, so the bytes checked are the ones
    # the SUFeedURL the app embeds serves itself.
    if curl -fsS --proto '=https' --max-time 30 -o "$FETCHED" "$URL"; then
        if [ -z "$EXPECTED" ] || cmp -s "$FETCHED" "$EXPECTED"; then
            break
        fi
        reason="it does not serve the published bytes yet"
    else
        reason="the fetch failed"
    fi
    if [ "$attempt" -ge "$ATTEMPTS" ]; then
        echo "verify-live-appcast: $URL: $reason after $ATTEMPTS attempts" >&2
        exit 1
    fi
    echo "• $URL: $reason; retrying in ${DELAY}s ($attempt/$ATTEMPTS)"
    attempt=$((attempt + 1))
    sleep "$DELAY"
done

swift "$ROOT/scripts/sparkle-feed-signature.swift" verify-feed "$FETCHED"
echo "✓ $URL serves a feed signed with SU_PUBLIC_ED_KEY"
