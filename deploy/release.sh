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
# Both become part of file names, Info.plist and last-release.json. The form
# is the one CFBundleShortVersionString and CFBundleVersion take
# (deploy/app-store.sh has the reference).
numeric='^[0-9]+(\.[0-9]+){0,2}$'
[[ "$VERSION" =~ $numeric ]] || { echo "✗ The version '$VERSION' must be one to three numbers separated by periods" >&2; exit 1; }
[[ "$BUILD" =~ $numeric ]] || { echo "✗ The build number '$BUILD' must be one to three numbers separated by periods" >&2; exit 1; }
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
APPLE_TEAM_ID="${APPLE_TEAM_ID:-}"
# The root package, its SwiftPM scratch path and the app's executable product
# (scripts/build-products.sh reads the same variables).
PACKAGE_PATH="${BERRYDB_PACKAGE_PATH:-.}"
case "$PACKAGE_PATH" in
  .|./) DEFAULT_BUILD_DIR=.build ;;
  *) DEFAULT_BUILD_DIR="$PACKAGE_PATH/.build" ;;
esac
BUILD_DIR="${BERRYDB_BUILD_DIR:-$DEFAULT_BUILD_DIR}"
case "$BUILD_DIR" in
  /*) ABSOLUTE_BUILD_DIR="$BUILD_DIR" ;;
  *) ABSOLUTE_BUILD_DIR="$ROOT/$BUILD_DIR" ;;
esac
APP_PRODUCT="${BERRYDB_APP_PRODUCT:-BerryApp}"
APP="dist/BerryDB.app"
ZIP="dist/BerryDB-${VERSION}.zip"
SYMBOLS="dist/BerryDB-${VERSION}-${BUILD}-direct.dSYM"
# Sparkle's sign_update — from a Sparkle checkout / release. Override if needed.
export SPARKLE_BIN="${SPARKLE_BIN:-$BUILD_DIR/artifacts/sparkle/Sparkle/bin/sign_update}"

need() { [ -n "${!1:-}" ] || { echo "✗ Missing required env: $1 (set it in .env)" >&2; exit 1; }; }
need SIGNING_IDENTITY
need APPLE_TEAM_ID
# How notarytool signs in. An App Store Connect API key (a file) and a keychain
# profile (`xcrun notarytool store-credentials`, for a developer's Mac) keep
# the credential out of the process list. notarytool 1.1.4 takes the password
# of an Apple ID only as an argument or from a prompt, so that login is not
# offered.
if [ -n "${NOTARY_KEY_PATH:-}" ]; then
  need NOTARY_KEY_ID
  need NOTARY_ISSUER_ID
  NOTARY_LOGIN=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
else
  need NOTARY_KEYCHAIN_PROFILE
  NOTARY_LOGIN=(--keychain-profile "$NOTARY_KEYCHAIN_PROFILE")
fi
notarize() { xcrun notarytool submit "$1" "${NOTARY_LOGIN[@]}" --wait; }
# The provisioning profile (a path) that allows the app's access group.
need BERRYDB_PROVISION_PROFILE
# What the app embeds comes from deploy/release-values.txt. A line in
# deploy/.env that says otherwise stops the release here.
RELEASE_VALUES="$(scripts/release-values.sh export SU_FEED_URL SU_PUBLIC_ED_KEY BERRYDB_BACKEND_URL BERRYDB_LICENSE_PUBLIC_KEY)"
eval "$RELEASE_VALUES"

# FreeTDS, OpenSSL, LZ4 and Zstd come from here only, built from the sources
# pinned in deploy/ (Package.swift, scripts/build-pg-tools.sh and
# scripts/make_app.sh read the variable).
echo "▸ Building the native libraries…"
BERRYDB_NATIVE_LIBS="$(scripts/build-native-libs.sh --ensure)"
export BERRYDB_NATIVE_LIBS

# berrydb-mcp reports the version embedded in its own Info.plist, so the
# stamped copy must exist before the helper is linked (Package.swift).
BERRYDB_HELPER_INFO_PLIST="$(scripts/stamp-helper-info-plist.sh "$VERSION" "$BUILD" "$ABSOLUTE_BUILD_DIR/helper-info")"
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
scripts/build-products.sh release

echo "▸ Collecting the debug symbols…"
make_symbols "$BUILD_DIR/release/$APP_PRODUCT" "$SYMBOLS"

echo "▸ Packaging ${APP} (v${VERSION})…"
BERRYDB_VERSION="$VERSION" BERRYDB_BUILD="$BUILD" \
  SU_FEED_URL="$SU_FEED_URL" \
  SU_PUBLIC_ED_KEY="$SU_PUBLIC_ED_KEY" \
  scripts/make_app.sh release

verify_helper_version "$APP" "$VERSION"

# Embed Sparkle; deploy/sign.sh signs it with the rest of the bundle.
BIN_PATH_ARGS=(--package-path "$PACKAGE_PATH")
[ -z "${BERRYDB_BUILD_DIR:-}" ] || BIN_PATH_ARGS+=(--scratch-path "$ABSOLUTE_BUILD_DIR")
FW="$(swift build -c release "${BIN_PATH_ARGS[@]}" --show-bin-path)/Sparkle.framework"
# The app links Sparkle strongly, so it does not start without the framework.
[ -d "$FW" ] || { echo "✗ Sparkle.framework is not in the release bin path: $FW" >&2; exit 1; }
echo "▸ Embedding Sparkle.framework…"
mkdir -p "$APP/Contents/Frameworks"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
ditto "$FW" "$APP/Contents/Frameworks/Sparkle.framework"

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

# make_app.sh also reads a developer's .env files, so what matters is what the
# signed Info.plist holds.
scripts/release-values.sh check-app "$APP" developer-id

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
notarize "$ZIP"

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
notarize "$DMG"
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
