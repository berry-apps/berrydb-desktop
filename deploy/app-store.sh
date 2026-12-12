#!/bin/bash
# BerryDB for the Mac App Store: build the App Store variant (no Sparkle) →
# package → embed the Mac App Store profile → sign with the Apple
# Distribution identity → wrap in an installer package signed with the Mac
# installer identity → validate with App Store Connect → upload, only when
# BERRYDB_UPLOAD is 1. Produces dist/BerryDB-<version>.pkg.
#
# Usage: deploy/app-store.sh <version> <build>
#
# Required environment:
#   BERRYDB_APPSTORE_PROFILE     path of the Mac App Store provisioning profile
#   APPSTORE_SIGNING_IDENTITY    the "Apple Distribution: …" identity
#   APPSTORE_INSTALLER_IDENTITY  the Mac installer identity
#   APPLE_TEAM_ID, APPLE_ID, APP_SPEC_PASSWORD
# Optional: BERRYDB_UPLOAD (0 or 1, default 0), BERRYDB_BACKEND_URL and
# BERRYDB_LICENSE_PUBLIC_KEY (embedded by scripts/make_app.sh).
#
# deploy/.env is not read: it holds SU_PUBLIC_ED_KEY for the Developer ID
# build, which this build refuses. The build rewrites Package.resolved
# without the Sparkle pin; this script never commits, and a local run is
# followed by `git checkout Package.resolved`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=deploy/sign.sh
. "$ROOT/deploy/sign.sh"

fail() { echo "✗ $*" >&2; exit 1; }

# Exactly a version and a build number, and no build configuration: the build
# is always `-c release`. A debug build compiles the app's MCP relay to admit
# any local process as a peer, which must never reach the store
# (App/Sources/MCPRelayLaunch.swift).
[ "$#" -eq 2 ] || fail "usage: deploy/app-store.sh <version> <build> (the build is always the release configuration)"
VERSION="$1"
BUILD="$2"

# App Store Connect accepts CFBundleShortVersionString and CFBundleVersion
# only as one to three period-separated integers
# (https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleversion).
numeric='^[0-9]+(\.[0-9]+){0,2}$'
[[ "$VERSION" =~ $numeric ]] || fail "version '$VERSION' must be one to three period-separated integers"
[[ "$BUILD" =~ $numeric ]] || fail "build number '$BUILD' must be one to three period-separated integers"

UPLOAD="${BERRYDB_UPLOAD:-0}"
case "$UPLOAD" in
  0|1) ;;
  *) fail "BERRYDB_UPLOAD must be 0 or 1, not '$UPLOAD'" ;;
esac

need() { [ -n "${!1:-}" ] || fail "missing required env: $1"; }
need BERRYDB_APPSTORE_PROFILE
need APPSTORE_SIGNING_IDENTITY
need APPSTORE_INSTALLER_IDENTITY
need APPLE_TEAM_ID
need APPLE_ID
need APP_SPEC_PASSWORD
[ -f "$BERRYDB_APPSTORE_PROFILE" ] || fail "the provisioning profile $BERRYDB_APPSTORE_PROFILE does not exist"
# scripts/make_app.sh refuses it too, but only after a full build.
[ -z "${SU_PUBLIC_ED_KEY:-}" ] || fail "SU_PUBLIC_ED_KEY is set, but the App Store build has no updater"

# Read by Package.swift (no Sparkle), scripts/make_app.sh and deploy/sign.sh
# (the App Store entitlements, and a Mac App Store profile required).
export BERRYDB_APP_STORE=1
# Its own scratch path: switching the variant inside an existing .build left
# BerryApp linked against Sparkle.framework (scripts/make_app.sh).
export BERRYDB_BUILD_DIR=.build-app-store
APP="dist/BerryDB.app"
PKG="dist/BerryDB-${VERSION}.pkg"

# berrydb-mcp reports the version embedded in its own Info.plist, so the
# stamped copy must exist before the helper is linked (Package.swift).
BERRYDB_HELPER_INFO_PLIST="$(scripts/stamp-helper-info-plist.sh "$VERSION" "$BUILD" "$ROOT/$BERRYDB_BUILD_DIR/helper-info")"
export BERRYDB_HELPER_INFO_PLIST

echo "▸ Building the App Store variant (release)…"
swift build -c release --scratch-path "$BERRYDB_BUILD_DIR"

echo "▸ Packaging ${APP} (v${VERSION} build ${BUILD})…"
BERRYDB_VERSION="$VERSION" BERRYDB_BUILD="$BUILD" sh scripts/make_app.sh release
verify_helper_version "$APP" "$VERSION"
# make_app.sh runs this check too; it is repeated here so that no change to
# packaging can let Sparkle reach the signing and upload steps below.
sh scripts/check-app-store-bundle.sh "$APP"

echo "▸ Embedding the Mac App Store provisioning profile…"
embed_profile "$APP" "$BERRYDB_APPSTORE_PROFILE"

echo "▸ Codesigning (hardened runtime, inside-out)…"
sign_app "$APP" "$APPSTORE_SIGNING_IDENTITY"
# The same checks as the Developer ID release (deploy/sign.sh): team,
# hardened runtime and timestamp on every Mach-O, which App Store
# validation accepts; the exact App Store entitlements; and an unexpired
# Mac App Store profile for this team and app that allows them.
verify_app "$APP" "$APPLE_TEAM_ID"
verify_profile "$APP" "$APPLE_TEAM_ID"

# The bundle that is signed and packaged, not a rebuild of it.
SKIP_BUILD=1 sh scripts/check-size.sh

echo "▸ Building the installer package…"
rm -f "$PKG"
productbuild --component "$APP" /Applications --sign "$APPSTORE_INSTALLER_IDENTITY" "$PKG"
# Exits non-zero for a package with no signature or a broken one
# (`man pkgutil`, --check-signature).
pkgutil --check-signature "$PKG"

# The password is read by altool from the environment variable that holds it
# (`xcrun altool --help`, "-p @env:<variable>"), so it never appears in the
# process list.
echo "▸ Validating ${PKG} with App Store Connect…"
xcrun altool --validate-app -f "$PKG" -t macos -u "$APPLE_ID" -p @env:APP_SPEC_PASSWORD

if [ "$UPLOAD" = 1 ]; then
  echo "▸ Uploading ${PKG} to App Store Connect…"
  # 6846260629 is the app's Apple ID in App Store Connect.
  xcrun altool --upload-package "$PKG" -t macos --apple-id 6846260629 \
    --bundle-id dev.berrydb.app --bundle-version "$BUILD" \
    --bundle-short-version-string "$VERSION" \
    -u "$APPLE_ID" -p @env:APP_SPEC_PASSWORD
  echo "✓ Uploaded ${PKG} (v${VERSION} build ${BUILD})"
else
  echo "✓ Validated ${PKG} (v${VERSION} build ${BUILD}); not uploaded (BERRYDB_UPLOAD is not 1)"
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet -- Package.resolved 2>/dev/null; then
  echo "note: the App Store build rewrote Package.resolved; run 'git checkout Package.resolved' before committing" >&2
fi
