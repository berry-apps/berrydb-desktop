#!/bin/bash
# BerryDB release: build → package → codesign (hardened runtime) → notarize →
# staple → zip → Sparkle-sign. Produces dist/BerryDB-<version>.zip and
# deploy/last-release.json (consumed by upload-release.py), and the debug
# symbols of that build (deploy/symbols.sh).
# (hardening) + (distribution).
#
# Secrets come from deploy/.env (gitignored) — never hardcode. Nothing here
# uploads; run `make upload` after this to publish.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=deploy/staple.sh
. "$ROOT/deploy/staple.sh"
# shellcheck source=deploy/dmg.sh
. "$ROOT/deploy/dmg.sh"
# shellcheck source=deploy/sign.sh
. "$ROOT/deploy/sign.sh"
# shellcheck source=deploy/symbols.sh
. "$ROOT/deploy/symbols.sh"

# ---- Config (env / deploy/.env) ---------------------------------------------
[ -f deploy/.env ] && set -a && . ./deploy/.env && set +a

VERSION="${1:-${BERRYDB_VERSION:-0.1.0}}"
BUILD="${BERRYDB_BUILD:-$(date +%Y%m%d%H%M)}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
APPLE_TEAM_ID="${APPLE_TEAM_ID:-}"
APP="dist/BerryDB.app"
ZIP="dist/BerryDB-${VERSION}.zip"
SYMBOLS="dist/BerryDB-${VERSION}-${BUILD}-direct.dSYM"
# Sparkle's sign_update — from a Sparkle checkout / release. Override if needed.
SPARKLE_BIN="${SPARKLE_BIN:-}"

need() { [ -n "${!1:-}" ] || { echo "✗ Missing required env: $1 (set it in .env)" >&2; exit 1; }; }
need APPLE_ID
need APP_SPEC_PASSWORD
need SIGNING_IDENTITY
need APPLE_TEAM_ID
# The provisioning profile (a path) that allows the app's access group.
need BERRYDB_PROVISION_PROFILE
# BerryDB must ship with its own feed and public EdDSA key for Sparkle updates.
need SU_FEED_URL
need SU_PUBLIC_ED_KEY

# berrydb-mcp reports the version embedded in its own Info.plist, so the
# stamped copy must exist before the helper is linked (Package.swift).
BERRYDB_HELPER_INFO_PLIST="$(scripts/stamp-helper-info-plist.sh "$VERSION" "$BUILD" "$ROOT/.build/helper-info")"
export BERRYDB_HELPER_INFO_PLIST

echo "▸ Checking the third-party notices…"
# Fails unless the notices this build packages are complete and are those of
# the committed pins. scripts/check-size.sh checks the packaged copies.
python3 -I scripts/third-party/generate-notices.py --check

echo "▸ Checking the package pins…"
# Fails unless resolving keeps every pin committed in Package.resolved, so the
# build compiles only the versions the repository pins.
bash scripts/check-resolved-pins.sh

echo "▸ Building release binary…"
swift build -c release

echo "▸ Collecting the debug symbols…"
make_symbols .build/release/BerryApp "$SYMBOLS"

echo "▸ Packaging ${APP} (v${VERSION})…"
BERRYDB_VERSION="$VERSION" BERRYDB_BUILD="$BUILD" \
  SU_FEED_URL="$SU_FEED_URL" \
  SU_PUBLIC_ED_KEY="$SU_PUBLIC_ED_KEY" \
  scripts/make_app.sh release

verify_helper_version "$APP" "$VERSION"

# Embed Sparkle; deploy/sign.sh signs it with the rest of the bundle.
FW="$(swift build -c release --show-bin-path)/Sparkle.framework"
if [ -d "$FW" ]; then
  echo "▸ Embedding Sparkle.framework…"
  mkdir -p "$APP/Contents/Frameworks"
  rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
  ditto "$FW" "$APP/Contents/Frameworks/Sparkle.framework"
else
  echo "⚠ Sparkle.framework not found in release bin path — updater will be a no-op." >&2
fi

echo "▸ Embedding the provisioning profile…"
embed_profile "$APP" "$BERRYDB_PROVISION_PROFILE"

echo "▸ Codesigning (hardened runtime, inside-out)…"
sign_app "$APP" "$SIGNING_IDENTITY"

# verify_app checks every Mach-O it finds, so a helper missing from the
# bundle would pass it unnoticed; each one the release ships is required here.
for helper in berrydb-mcp berrydb-ssh-supervisor psql pg_restore; do
  [ -f "$APP/Contents/Helpers/$helper" ] \
    || { echo "✗ Contents/Helpers/$helper is missing from the bundle" >&2; exit 1; }
done

# Every Mach-O must carry the team's signature, the hardened runtime and a
# timestamp, the helper its identifier, and the app, the helper and the tools
# exactly their sandbox entitlements, before the bundle goes to the notary
# service (deploy/sign.sh).
verify_app "$APP" "$APPLE_TEAM_ID"
# The embedded profile must be unexpired, for this team and app, and allow
# the entitlements, or the signed app is killed at launch.
verify_profile "$APP" "$APPLE_TEAM_ID"
keep_symbols "$SYMBOLS" "$APP/Contents/MacOS/BerryDB"

echo "▸ Zipping app for notarization…"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "▸ Submitting app to Apple notary service (this can take a few minutes)…"
xcrun notarytool submit "$ZIP" \
  --apple-id "$APPLE_ID" \
  --password "$APP_SPEC_PASSWORD" \
  --team-id "$APPLE_TEAM_ID" \
  --wait

echo "▸ Stapling the app (offline-safe once dragged out of the DMG)…"
staple_and_validate "$APP"
rm -f "$ZIP"   # the zip was only the notarization vehicle

# ---- Build the drag-to-Applications DMG (the download users get) ------------
DMG="dist/BerryDB-${VERSION}.dmg"
STAGING="dist/dmg_staging"
echo "▸ Building DMG…"
rm -rf "$STAGING"; mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"   # drag target
create_dmg "$STAGING" "$DMG"
rm -rf "$STAGING"
codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$DMG"

echo "▸ Notarizing the DMG…"
xcrun notarytool submit "$DMG" \
  --apple-id "$APPLE_ID" \
  --password "$APP_SPEC_PASSWORD" \
  --team-id "$APPLE_TEAM_ID" \
  --wait
staple_and_validate "$DMG"

# ---- Sparkle EdDSA signature (Sparkle 2 installs from a .dmg) ---------------
ED_SIG=""
LENGTH="$(stat -f%z "$DMG")"
echo "▸ Signing update with Sparkle EdDSA key…"
ED_SIG="$(scripts/sign-update.sh "$DMG")"

# ---- Release manifest for the upload step -----------------------------------
cat > deploy/last-release.json <<JSON
{
  "version": "${VERSION}",
  "build": "${BUILD}",
  "file": "BerryDB-${VERSION}.dmg",
  "path": "${DMG}",
  "length": ${LENGTH},
  "edSignature": "${ED_SIG}",
  "minimumSystemVersion": "15.0",
  "pubDate": "$(date -u +'%a, %d %b %Y %H:%M:%S +0000')"
}
JSON

echo "✓ Release ready: ${DMG}"
echo "  Next: make upload   (signs the appcast, uploads, updates the feed)"
