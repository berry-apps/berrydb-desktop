#!/bin/bash
# BerryDB for the Mac App Store: build the App Store variant (no Sparkle) →
# package → embed the Mac App Store profile → sign with the Apple
# Distribution identity → wrap in an installer package signed with the Mac
# installer identity → validate with App Store Connect → upload, only when
# BERRYDB_UPLOAD is 1. Produces dist/BerryDB-<version>.pkg, and beside it the
# debug symbols of that build (deploy/symbols.sh).
#
# Usage: deploy/app-store.sh [--root-package] <version> <build>
#   --root-package   build the package that BERRYDB_PACKAGE_PATH names, with the
#                    app product BERRYDB_APP_PRODUCT and the terms
#                    BERRYDB_PACKAGE_TERMS (deploy/README.md, "Build variables").
#                    BERRYDB_APP_CHECK may name a program that gets the path of
#                    the signed app; when it fails, nothing is sent to Apple.
#                    Without it the variables are ignored: one that is left
#                    over in a shell must not decide what is uploaded, and an
#                    argument cannot be left over.
#
# Required environment:
#   BERRYDB_APPSTORE_PROFILE     path of the Mac App Store provisioning profile
#   APPSTORE_SIGNING_IDENTITY    the "Apple Distribution: …" identity
#   APPSTORE_INSTALLER_IDENTITY  the Mac installer identity
#   APPLE_TEAM_ID, APPLE_ID, APP_SPEC_PASSWORD
# Optional: BERRYDB_UPLOAD (0 or 1, default 0).
#
# The backend's address and the licence key the app embeds come from
# deploy/release-values.txt; the environment may not hold others.
#
# deploy/.env is not read: it holds SU_PUBLIC_ED_KEY for the Developer ID
# build, which this build refuses.
#
# Before the build, scripts/check-resolved-pins.sh resolves the packages and
# fails unless every pin stays as committed in Package.resolved, so the
# build ships only the versions the repository pins. The App Store manifest
# leaves Sparkle out, so resolving rewrites Package.resolved without the
# Sparkle pin (observed with `swift package resolve` and Swift 6.4.4); the
# check allows exactly that removal. This script never commits, and a local
# run is followed by `git checkout Package.resolved`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=deploy/sign.sh
. "$ROOT/deploy/sign.sh"
# shellcheck source=deploy/symbols.sh
. "$ROOT/deploy/symbols.sh"

fail() { echo "✗ $*" >&2; exit 1; }

# Exactly a version and a build number, and no build configuration: the build
# is always `-c release`. A debug build compiles the app's MCP relay to admit
# any local process as a peer, which must never reach the store
# (App/Shell/MCPRelayLaunch.swift).
ROOT_PACKAGE=0
[ "${1:-}" != --root-package ] || { ROOT_PACKAGE=1; shift; }
[ "$#" -eq 2 ] || fail "usage: deploy/app-store.sh [--root-package] <version> <build> (the build is always the release configuration)"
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
if [ "$ROOT_PACKAGE" = 1 ]; then
  need BERRYDB_PACKAGE_PATH
  need BERRYDB_APP_PRODUCT
  [ -f "$BERRYDB_PACKAGE_PATH/Package.swift" ] || fail "there is no package in $BERRYDB_PACKAGE_PATH"
else
  # The checks, the build and the packaging below read these.
  unset BERRYDB_PACKAGE_PATH BERRYDB_APP_PRODUCT BERRYDB_PACKAGE_TERMS BERRYDB_APP_CHECK
fi
need BERRYDB_APPSTORE_PROFILE
need APPSTORE_SIGNING_IDENTITY
need APPSTORE_INSTALLER_IDENTITY
need APPLE_TEAM_ID
need APPLE_ID
need APP_SPEC_PASSWORD
# Manifests and plugins of packages run during the build. Only altool gets it.
export -n APP_SPEC_PASSWORD
[ -f "$BERRYDB_APPSTORE_PROFILE" ] || fail "the provisioning profile $BERRYDB_APPSTORE_PROFILE does not exist"
# scripts/make_app.sh refuses it too, but only after a full build.
[ -z "${SU_PUBLIC_ED_KEY:-}" ] || fail "SU_PUBLIC_ED_KEY is set, but the App Store build has no updater"
RELEASE_VALUES="$(scripts/release-values.sh export BERRYDB_BACKEND_URL BERRYDB_LICENSE_PUBLIC_KEY)"
eval "$RELEASE_VALUES"

# Read by Package.swift (no Sparkle), scripts/make_app.sh and deploy/sign.sh
# (the App Store entitlements, and a Mac App Store profile required).
export BERRYDB_APP_STORE=1
# Its own scratch path: switching the variant inside an existing .build left
# BerryApp linked against Sparkle.framework (scripts/make_app.sh).
export BERRYDB_BUILD_DIR="${BERRYDB_PACKAGE_PATH:+$BERRYDB_PACKAGE_PATH/}.build-app-store"
case "$BERRYDB_BUILD_DIR" in
  /*) ABSOLUTE_BUILD_DIR="$BERRYDB_BUILD_DIR" ;;
  *) ABSOLUTE_BUILD_DIR="$ROOT/$BERRYDB_BUILD_DIR" ;;
esac
APP_PRODUCT="${BERRYDB_APP_PRODUCT:-BerryApp}"
APP="dist/BerryDB.app"
PKG="dist/BerryDB-${VERSION}.pkg"
SYMBOLS="dist/BerryDB-${VERSION}-${BUILD}-app-store.dSYM"

# FreeTDS, OpenSSL, LZ4 and Zstd, as in deploy/release.sh.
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
python3 -I scripts/third-party/generate-notices.py --check --variant appstore

echo "▸ Checking the package pins…"
bash scripts/check-resolved-pins.sh --scratch-path "$BERRYDB_BUILD_DIR" --allow-removed sparkle

echo "▸ Building the App Store variant (release) of ${APP_PRODUCT} in ${BERRYDB_PACKAGE_PATH:-this repository}…"
scripts/build-products.sh release

echo "▸ Collecting the debug symbols…"
make_symbols "$BERRYDB_BUILD_DIR/release/$APP_PRODUCT" "$SYMBOLS"

echo "▸ Packaging ${APP} (v${VERSION} build ${BUILD})…"
BERRYDB_VERSION="$VERSION" BERRYDB_BUILD="$BUILD" sh scripts/make_app.sh release
verify_helper_version "$APP" "$VERSION"

# record_toolchain <Info.plist> — writes the build toolchain keys Xcode puts
# in every app it builds, from the toolchain this build used.
# scripts/make_app.sh assembles the bundle without Xcode and writes none, so
# without this step the uploaded bundle would not record the Xcode and SDK
# it was built with, which App Store Connect tracks for each build. Names and
# formats as in the Info.plist of a Mac App Store app built by Xcode 27.1:
# DTXcode "2710", DTXcodeBuild "27A9275", DTSDKName "macosx27.0",
# DTPlatformVersion "27.0", DTSDKBuild and DTPlatformBuild "26A425" (an SDK
# build id need not share the SDK's major version: the macOS 27.2 SDK
# reports build 26B118), DTPlatformName "macosx", DTCompiler
# "com.apple.compilers.llvm.clang.1_0", BuildMachineOSBuild the build
# machine's macOS build.
record_toolchain() {
  local plist="$1" xcode xcode_version xcode_build major minor patch sdk sdk_build os_build key value
  xcode="$(xcodebuild -version)" || fail "cannot read the Xcode version (xcodebuild -version)"
  xcode_version="$(sed -n 's/^Xcode \([0-9][0-9.]*\)$/\1/p' <<<"$xcode")"
  xcode_build="$(sed -n 's/^Build version \([0-9A-Za-z]*\)$/\1/p' <<<"$xcode")"
  [[ "$xcode_version" =~ ^[0-9]+(\.[0-9])?(\.[0-9])?$ ]] && [ -n "$xcode_build" ] \
    || fail "cannot parse the output of xcodebuild -version: $xcode"
  # DTXcode is the version as major, minor and patch digits: 26.3 is 2630,
  # 26.0.1 is 2601.
  IFS=. read -r major minor patch <<<"$xcode_version"
  sdk="$(xcrun --sdk macosx --show-sdk-version)" || fail "cannot read the macOS SDK version"
  sdk_build="$(xcrun --sdk macosx --show-sdk-build-version)" || fail "cannot read the macOS SDK build"
  os_build="$(sw_vers -buildVersion)" || fail "cannot read the macOS build (sw_vers -buildVersion)"
  [ -n "$sdk" ] && [ -n "$sdk_build" ] && [ -n "$os_build" ] \
    || fail "the toolchain reported an empty SDK version, SDK build or macOS build"
  while read -r key value; do
    plutil -replace "$key" -string "$value" "$plist"
  done <<KEYS
DTXcode $((major * 100 + ${minor:-0} * 10 + ${patch:-0}))
DTXcodeBuild $xcode_build
DTSDKName macosx$sdk
DTSDKBuild $sdk_build
DTPlatformName macosx
DTPlatformVersion $sdk
DTPlatformBuild $sdk_build
DTCompiler com.apple.compilers.llvm.clang.1_0
BuildMachineOSBuild $os_build
KEYS
}
record_toolchain "$APP/Contents/Info.plist"

# make_app.sh runs this check too; it is repeated here so that no change to
# packaging can let Sparkle reach the signing and upload steps below.
sh scripts/check-app-store-bundle.sh "$APP"

echo "▸ Embedding the Mac App Store provisioning profile…"
embed_profile "$APP" "$BERRYDB_APPSTORE_PROFILE"

echo "▸ Codesigning (hardened runtime, inside-out)…"
sign_app "$APP" "$APPSTORE_SIGNING_IDENTITY"
# make_app.sh also reads a developer's .env files, so what matters is what the
# signed Info.plist holds.
scripts/release-values.sh check-app "$APP" app-store
# The same checks as the Developer ID release (deploy/sign.sh): team,
# hardened runtime and timestamp on every Mach-O, which App Store
# validation accepts; the exact App Store entitlements; and an unexpired
# Mac App Store profile for this team and app that allows them.
verify_app "$APP" "$APPLE_TEAM_ID"
verify_profile "$APP" "$APPLE_TEAM_ID"
keep_symbols "$SYMBOLS" "$APP/Contents/MacOS/BerryDB"

# The bundle that is signed and packaged, not a rebuild of it.
SKIP_BUILD=1 sh scripts/check-size.sh
[ -z "${BERRYDB_APP_CHECK:-}" ] || "$BERRYDB_APP_CHECK" "$APP"

echo "▸ Building the installer package…"
rm -f "$PKG"
productbuild --component "$APP" /Applications --sign "$APPSTORE_INSTALLER_IDENTITY" "$PKG"
# Exits non-zero for a package with no signature or a broken one
# (`man pkgutil`, --check-signature).
pkgutil --check-signature "$PKG"

# run_altool <altool arguments…> runs altool with JSON output and fails
# unless the exit status is 0, stdout is a JSON object and it lists no
# product-errors; a validation must also report a success-message. The exit
# status alone is not enough: `xcrun altool --validate-app` from Xcode 26.3
# exited 0 after reporting five "Validation failed (409) Missing Bundle
# Identifier" errors, and the run went on as if the package were valid. An
# upload is not held to the success-message test: judging a successful
# upload failed costs a red run and, on rerun, a second build (the workflow
# gives each attempt its own build number, run_number * 100 + run_attempt),
# and a local re-run with the same build number is refused by App Store
# Connect as a duplicate version. A failed upload therefore points at App
# Store Connect before any re-run.
#
# The key names are those in the altool binary of Xcode 27.2 (`strings`:
# success-message, product-errors, warnings, tool-version). Failures before
# App Store Connect answers (an unreadable package, a missing password
# variable, refused credentials) were observed to exit 1 with nothing on
# stdout. The JSON of a rejected package was not reproduced locally, so any
# output this cannot read stops the run too, with that output printed.
# stdout holds no secret: altool reads the password from the environment
# variable named after @env: (`xcrun altool --help`), so it appears in
# neither the process list nor the output. stderr goes to the terminal.
run_altool() {
  local action="$1" out status=0 verdict
  out="$(xcrun altool "$@" --output-format json)" || status=$?
  printf '%s\n' "$out"
  if [ "$status" -ne 0 ]; then
    [ "$action" = --upload-package ] && upload_hint
    fail "altool ${action} exited with status ${status}"
  fi
  verdict="$(python3 -I -c '
import json, sys
need_success = sys.argv[1] == "--validate-app"
try:
    result = json.loads(sys.stdin.read())
except ValueError:
    print("its output is not JSON")
    sys.exit(0)
if not isinstance(result, dict):
    print("its output is not a JSON object")
    sys.exit(0)
errors = result.get("product-errors")
if errors not in (None, []):
    if isinstance(errors, list):
        print("App Store Connect reported %d product error(s)" % len(errors))
    else:
        print("its product-errors entry is not a list")
    sys.exit(0)
if need_success and not result.get("success-message"):
    print("its output has no success-message")
    sys.exit(0)
print("ok")
' "$action" <<<"$out")" || verdict="python3 could not read it"
  if [ "$verdict" != ok ]; then
    [ "$action" = --upload-package ] && upload_hint
    fail "altool ${action} failed: ${verdict}"
  fi
}

# Called when an upload fails: the package may have reached App Store Connect
# even so, and re-running with the same build number would be refused.
upload_hint() {
  echo "note: check App Store Connect for build ${BUILD} of v${VERSION} before re-running" >&2
}

export APP_SPEC_PASSWORD
echo "▸ Validating ${PKG} with App Store Connect…"
run_altool --validate-app -f "$PKG" -t macos -u "$APPLE_ID" -p @env:APP_SPEC_PASSWORD

if [ "$UPLOAD" = 1 ]; then
  echo "▸ Uploading ${PKG} to App Store Connect…"
  # 6846260629 is the app's Apple ID in App Store Connect.
  run_altool --upload-package "$PKG" -t macos --apple-id 6846260629 \
    --bundle-id dev.berrydb.app --bundle-version "$BUILD" \
    --bundle-short-version-string "$VERSION" \
    -u "$APPLE_ID" -p @env:APP_SPEC_PASSWORD
  echo "✓ Uploaded ${PKG} (v${VERSION} build ${BUILD})"
else
  echo "✓ Validated ${PKG} (v${VERSION} build ${BUILD}); not uploaded (BERRYDB_UPLOAD is not 1)"
fi

PACKAGE="${BERRYDB_PACKAGE_PATH:-.}"
if git -C "$PACKAGE" rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git -C "$PACKAGE" diff --quiet -- Package.resolved 2>/dev/null; then
  echo "note: the App Store build rewrote ${PACKAGE}/Package.resolved; run 'git checkout Package.resolved' before committing" >&2
fi
