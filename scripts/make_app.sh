#!/bin/sh
# Package dist/BerryDB.app from the SwiftPM binaries: the app and the
# berrydb-mcp and berrydb-ssh-supervisor helpers.
# Version/build and the Sparkle feed come from the environment so the release
# pipeline (deploy/release.sh) can stamp them; signing + notarization happen in
# deploy/release.sh.
set -eu

CONFIG="${1:-release}"
# SwiftPM scratch path the binaries were built into, by default .build in the
# root package (scripts/build-products.sh). The App Store build needs its own:
# flipping BERRYDB_APP_STORE in an existing .build left BerryApp linked against
# the Sparkle.framework from the earlier build.
case "${BERRYDB_PACKAGE_PATH:-.}" in
    .|./) DEFAULT_BUILD_ROOT=.build ;;
    *) DEFAULT_BUILD_ROOT="${BERRYDB_PACKAGE_PATH}/.build" ;;
esac
BUILD_ROOT="${BERRYDB_BUILD_DIR:-$DEFAULT_BUILD_ROOT}"
APP_PRODUCT="${BERRYDB_APP_PRODUCT:-BerryApp}"
BIN="${BUILD_ROOT}/${CONFIG}/${APP_PRODUCT}"
# The stdio MCP server coding agents launch. The settings pane offers agent
# setup only when it finds this executable at Contents/Helpers/berrydb-mcp, so
# a bundle without it ships a pane that cannot connect any agent; it is
# required for every configuration.
HELPER_BIN="${BUILD_ROOT}/${CONFIG}/berrydb-mcp"
APP="dist/BerryDB.app"
HELPER="$APP/Contents/Helpers/berrydb-mcp"
# Runs /usr/bin/ssh, and ends it with the app, for every tunnel route that
# signs in with an RSA key or reaches a server sharing no algorithm with the
# in-process SwiftNIO SSH client, such as a server with only an RSA host key.
# Without it such a route fails with an error naming the missing helper, so
# it is required for every configuration too.
SSH_SUPERVISOR_BIN="${BUILD_ROOT}/${CONFIG}/berrydb-ssh-supervisor"
SSH_SUPERVISOR="$APP/Contents/Helpers/berrydb-ssh-supervisor"

# Release identity — overridable from .env / the environment.
VERSION="${BERRYDB_VERSION:-0.1.0}"
BUILD="${BERRYDB_BUILD:-1}"
# Written into Info.plist as they are, so nothing but digits and periods.
case "$VERSION$BUILD" in
    *[!0-9.]*) echo "error: the version '$VERSION' and the build number '$BUILD' may hold only digits and periods" >&2; exit 1 ;;
esac
# Sparkle appcast feed. The public EdDSA key is
# embedded only when set, so dev/unsigned bundles don't advertise a feed.
SU_FEED_URL="${SU_FEED_URL:-$(sh "$(dirname "$0")/release-values.sh" get SU_FEED_URL)}"
SU_PUBLIC_ED_KEY="${SU_PUBLIC_ED_KEY:-}"

[ -x "$BIN" ] || { echo "Not built yet: ${BIN} is missing; run scripts/build-products.sh ${CONFIG} first" >&2; exit 1; }
# Checked before the old bundle is removed, so a missing helper fails without
# deleting anything. Only absence is caught: a helper left in .build by an
# earlier build is packaged without complaint, even when a later
# `swift build --product BerryApp` rebuilt only the app. Release packaging is
# not exposed to that: deploy/release.sh builds all three, and the
# release workflow builds on a machine that has built nothing before.
[ -x "$HELPER_BIN" ] || {
    echo "berrydb-mcp not built yet: ${HELPER_BIN} is missing; run scripts/build-products.sh ${CONFIG} first" >&2
    exit 1
}
[ -x "$SSH_SUPERVISOR_BIN" ] || {
    echo "berrydb-ssh-supervisor not built yet: ${SSH_SUPERVISOR_BIN} is missing; run scripts/build-products.sh ${CONFIG} first" >&2
    exit 1
}

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/BerryDB"
cp "$HELPER_BIN" "$HELPER"
cp "$SSH_SUPERVISOR_BIN" "$SSH_SUPERVISOR"

BIN_DIR="$(dirname "$BIN")"

# install_name_tool leaves a fresh ad-hoc signature behind after saving (an
# arm64 Mach-O needs SOME signature to be loadable at all), so stripping a
# file's signature once isn't enough if it gets touched more than once —
# libsybdb/libssl each get an -id plus one or more -change calls below, and
# without re-stripping before every single one, only the FIRST call on a
# given file stays quiet; every call after it re-triggers "changes being
# made to the file will invalidate the code signature". Harmless either way
# — the whole app gets a real signature at the end of this script (dev) or
# in deploy/release.sh (release) regardless — but noisy, hence this
# before-every-call wrapper instead of a single strip per file.
quiet_install_name_tool() {
    # Do NOT strip the signature first. Measured on the CI runner against
    # Homebrew's arm64_sequoia FreeTDS bottle: untouched, install_name_tool
    # succeeds; after codesign --remove-signature it fails with "link edit
    # information does not fill the __LINKEDIT segment"; after an ad-hoc
    # re-sign it succeeds again. __LINKEDIT is internally consistent in all
    # three, so that message names the wrong thing. The arm64_tahoe bottle of
    # the same FreeTDS version does not reproduce it, which is why this only
    # ever failed in CI.
    #
    # Stripping only ever bought a quieter log, since the finished app is
    # signed at the end of this script or by the release pipeline regardless.
    # So keep the file intact and drop the expected warning from stderr
    # instead, preserving install_name_tool's exit status.
    # `|| true` on the filter: when the only output was the expected warning,
    # grep matches nothing and exits 1, which under `set -e` would kill the
    # script that is merely trying to keep its log tidy.
    err="$(install_name_tool "$@" 2>&1 >/dev/null)"
    if [ -n "$err" ]; then
        printf '%s\n' "$err" | grep -v 'invalidate the code signature' >&2 || true
    fi
}

# ---- Embed non-system dylib deps (FreeTDS/SQL Server) -------------------------
# The FreeTDS DB-Library driver (LGPL — dynamically linked) pulls in libsybdb +
# OpenSSL via absolute paths: of BERRYDB_NATIVE_LIBS, the libraries a release
# builds from the pinned sources, or else of Homebrew. Those don't exist on an
# end user's Mac, and even if they did, hardened runtime's library validation
# (on by default without entitlement exceptions) refuses to load a dylib not
# signed by our Developer ID. Embed a real copy into Contents/Frameworks and
# repoint references at @rpath. release.sh then signs every dylib found there
# with our identity (sign_app in deploy/sign.sh), satisfying library validation.
# Note: deliberately using `for x in $(cmd)` below, not `cmd | while read`.
# A pipe puts the loop body in a subshell, and EMBEDDED_FREETDS/
# EMBEDDED_OPENSSL are set from inside embed_nonsystem_dep — including when
# it recurses into a NESTED dep (libsybdb -> libssl/libcrypto), several
# calls deep. A subshelled loop would silently lose those assignments the
# moment control returns to the parent shell. Paths here never contain
# spaces (Homebrew's Cellar, and scripts/build-native-libs.sh refuses a prefix
# with one), so plain word-splitting is safe.
#
# Whether a library path is one to embed.
to_embed() {
    case "$1" in
        /opt/homebrew/*|/usr/local/*|"$PG_TOOLS_PREFIX"/*|"${BERRYDB_NATIVE_LIBS:-/opt/homebrew}"/*) ;;
        *) return 1 ;;
    esac
}
embed_nonsystem_dep() {
    # `local` on every one of these — this function recurses (libsybdb ->
    # libssl -> libcrypto), and without `local` a nested call clobbers the
    # caller's own dep_dest/dep_name mid-loop: caught by testing this script
    # for real (libsybdb's own reference to libssl never got repointed —
    # the recursive call had already overwritten dep_dest to libssl's/
    # libcrypto's path by the time the outer frame's install_name_tool ran).
    local dep_path="$1"
    local dep_name dep_dest nested_deps nested
    dep_name="$(basename "$dep_path")"
    dep_dest="$APP/Contents/Frameworks/$dep_name"
    # Fails when a different file of the same name is already embedded, when
    # libssl and libcrypto would come from different OpenSSL directories, or
    # when a release would embed a library it did not build. Runs before the
    # check below, which keeps the first file of each name.
    PG_TOOLS_PREFIX="$PG_TOOLS_PREFIX" sh "$(dirname "$0")/check-embed-source.sh" "$EMBED_LEDGER" "$dep_path"
    if [ -f "$dep_dest" ]; then return; fi   # already embedded (shared dep, e.g. libcrypto)
    cp "$dep_path" "$dep_dest"
    chmod u+w "$dep_dest"
    quiet_install_name_tool -id "@rpath/$dep_name" "$dep_dest"
    case "$dep_name" in libsybdb*) EMBEDDED_FREETDS=1 ;; esac
    case "$dep_name" in libssl*|libcrypto*) EMBEDDED_OPENSSL=1 ;; esac
    # Recurse into this dylib's own non-system deps, then fix up ITS references.
    nested_deps="$(otool -L "$dep_dest" | tail -n +2 | awk '{print $1}')"
    for nested in $nested_deps; do
        to_embed "$nested" || continue
        embed_nonsystem_dep "$nested"
        quiet_install_name_tool -change "$nested" "@rpath/$(basename "$nested")" "$dep_dest"
    done
}

# Embeds the libraries to_embed names that the executable $1 links and repoints
# $1's own references at @rpath. Only the app needs it: the berrydb-mcp helper relays
# bytes to the app and links system libraries only, which check-size.sh
# enforces.
embed_deps_of() {
    local bin="$1"
    local dep deps
    deps="$(otool -L "$bin" | tail -n +2 | awk '{print $1}')"
    for dep in $deps; do
        to_embed "$dep" || continue
        embed_nonsystem_dep "$dep"
        quiet_install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$bin"
    done
}

# psql and pg_restore come from the PostgreSQL build scripts/build-pg-tools.sh
# makes, not from Homebrew: Homebrew's psql links GNU readline (GPL-3.0). The
# restore flow runs them from Contents/Helpers because a sandboxed app cannot
# run anything outside its bundle. libpq's install name is an absolute path
# inside that prefix, which to_embed accepts.
PG_TOOLS_VERSION="$(grep -v '^#' deploy/postgresql-version.txt | awk 'NF {print $1; exit}')"
PG_TOOLS_PREFIX="${BERRYDB_PG_TOOLS_DIR:-.build-pg-tools}/$PG_TOOLS_VERSION"
# Idempotent: builds only when the prefix for the pinned version is absent.
sh "$(dirname "$0")/build-pg-tools.sh"
PG_TOOLS_PREFIX="$(cd "$PG_TOOLS_PREFIX" && pwd)" || {
    echo "error: scripts/build-pg-tools.sh did not produce $PG_TOOLS_PREFIX" >&2
    exit 1
}
for tool in psql pg_restore; do
    [ -x "$PG_TOOLS_PREFIX/bin/$tool" ] || { echo "error: $PG_TOOLS_PREFIX/bin/$tool is missing; run scripts/build-pg-tools.sh" >&2; exit 1; }
    cp "$PG_TOOLS_PREFIX/bin/$tool" "$APP/Contents/Helpers/$tool"
    chmod u+w "$APP/Contents/Helpers/$tool"
done

EMBEDDED_FREETDS=0
EMBEDDED_OPENSSL=0
# Where each file in Contents/Frameworks was copied from, for
# scripts/check-embed-source.sh.
EMBED_LEDGER="$(mktemp)"
embed_deps_of "$APP/Contents/MacOS/BerryDB"
embed_deps_of "$APP/Contents/Helpers/psql"
embed_deps_of "$APP/Contents/Helpers/pg_restore"
rm -f "$EMBED_LEDGER"

# LGPL/attribution NOTICE for whatever got embedded above — only when it
# actually applies to this build (a version without FreeTDS linked ships
# none). Deliberately NOT Homebrew's own freetds COPYING.txt — that file is
# GPLv2, which covers some of FreeTDS's programs (fisql, defncopy, the
# connection pool), not the libsybdb/DB-Library we actually link. The
# library itself is under the GNU Library General Public License, version 2 or
# any later version (the headers of its sources and COPYING_LIB.txt in the FreeTDS
# 1.6.5 tarball), and ships here under version 2.1, whose text is vendored
# verbatim from gnu.org in deploy/third-party-notices/ so packaging doesn't
# depend on Homebrew shipping the right file, or on network access at build
# time.
FREETDS_VERSION=""
if [ "$EMBEDDED_FREETDS" = 1 ]; then
    # LGPL 6(a)/6(d) oblige us to offer the source of the exact library version
    # shipped, so the notice has to name it. Read it out of the binary that is
    # actually in the bundle rather than asking Homebrew, which may have since
    # moved on or have several versions installed.
    FREETDS_VERSION="$(strings "$APP/Contents/Frameworks/libsybdb.5.dylib" 2>/dev/null \
        | grep -oE 'freetds v[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/freetds v//' | sort -u | head -1)"
    [ -n "$FREETDS_VERSION" ] || FREETDS_VERSION="unknown"
    echo "note: embedded FreeTDS $FREETDS_VERSION" >&2
fi

# The notices of every third-party component of this bundle, each with its
# license text, in one folder: THIRD-PARTY-NOTICES.md for people,
# Acknowledgements.json for the app, and licenses/. MIT, BSD, ISC and
# Apache-2.0 require them in every copy: of the embedded libraries and tools,
# of the Swift packages linked into the binary, of the vendored sources and
# of the packages inside mermaid.min.js. The script also leaves the texts of
# the embedded libraries, the tools and Mermaid in Contents/Resources, where
# scripts/check-size.sh reads the two of FreeTDS. Everything comes from the
# repository, without network access. scripts/check-bundle-notices.sh checks
# the result, and scripts/test-check-size.sh runs these lines on its
# fixtures.
ACKNOWLEDGEMENTS="$APP/Contents/Resources/Acknowledgements"
NOTICES_VARIANT=developer-id
[ "${BERRYDB_APP_STORE:-}" != 1 ] || NOTICES_VARIANT=appstore
EMBEDDED_NAMES=""
[ "$EMBEDDED_FREETDS" != 1 ] || EMBEDDED_NAMES="freetds"
[ "$EMBEDDED_OPENSSL" != 1 ] || EMBEDDED_NAMES="$EMBEDDED_NAMES,openssl"
python3 -I scripts/third-party/generate-notices.py --bundle "$ACKNOWLEDGEMENTS" \
    --variant "$NOTICES_VARIANT" --embedded "$EMBEDDED_NAMES" --freetds-version "$FREETDS_VERSION"

# LGPL 6(d) lets a download offer the source of the library beside it. The
# App Store has no place for that, so its variant carries the source (6(a)):
# the release the library is built from, without its files under the GPL, and
# the script, the pins and the change it is built with, laid out as in the
# repository because the script reads them that way.
# deploy/third-party-notices/ names the folder. A library of Homebrew has
# neither the change nor, perhaps, the version, so its source would be another.
if [ "${BERRYDB_APP_STORE:-}" = 1 ] && [ "$EMBEDDED_FREETDS" = 1 ]; then
    if [ -z "${BERRYDB_NATIVE_LIBS:-}" ]; then
        echo "error: the App Store variant embeds only the FreeTDS of scripts/build-native-libs.sh; set BERRYDB_NATIVE_LIBS to the folder that its --ensure prints" >&2
        exit 1
    fi
    FREETDS_SOURCE="$APP/Contents/Resources/FreeTDS-source"
    mkdir -p "$FREETDS_SOURCE/scripts" "$FREETDS_SOURCE/deploy"
    sh "$(dirname "$0")/fetch-freetds-source.sh" --library "$FREETDS_SOURCE"
    cp scripts/build-native-libs.sh "$FREETDS_SOURCE/scripts/"
    cp deploy/freetds-routing.patch "$FREETDS_SOURCE/deploy/"
    for lib in openssl freetds lz4 zstd; do
        cp "deploy/$lib-version.txt" "deploy/$lib-source.sha256" "$FREETDS_SOURCE/deploy/"
    done
    chmod 644 "$FREETDS_SOURCE/scripts/build-native-libs.sh"
fi

# Read by macOS once, when the sandboxed app first launches and its container
# is created: it moves Application Support/BerryDB into the container, where
# DataDirectory.legacy() then finds it
# (https://developer.apple.com/documentation/security/migrating-your-app-s-files-to-its-app-sandbox-container).
cp deploy/container-migration.plist "$APP/Contents/Resources/container-migration.plist"

# A root package (BERRYDB_PACKAGE_PATH) can have terms of its own beside the
# license of this repository. They belong in the bundle before it is signed,
# and a file that is named but missing stops the packaging here.
if [ -n "${BERRYDB_PACKAGE_TERMS:-}" ]; then
    cp "$BERRYDB_PACKAGE_TERMS" "$APP/Contents/Resources/"
fi

# SPM resource bundles (localization etc.) must ship inside the app. The
# generated Bundle.module looks in the .app folder itself
# (Bundle.main.bundleURL), not in Contents/Resources, so the app's own
# packages look their bundles up under Bundle.main.resourceURL instead
# (ResourceBundle.swift in BerryDriverKit).
for bundle in "$BIN_DIR"/*.bundle "${BUILD_ROOT}/${CONFIG}"/*.bundle; do
    [ -d "$bundle" ] && cp -R "$bundle" "$APP/Contents/Resources/" 2>/dev/null || true
done

# App Store Connect rejects a package containing a bundle whose Info.plist has
# no CFBundleIdentifier ("Validation failed (409) Missing Bundle Identifier",
# reported by `xcrun altool --validate-app` from Xcode 26.3 for each of the
# app's resource bundles). The bundle's shape depends on the build system.
# SwiftPM's native build system writes a flat bundle whose root Info.plist has
# only CFBundleDevelopmentRegion, the kind App Store Connect rejected. Swift
# Build, the default of `swift build` in Swift 6.4 (`swift build --help`,
# Xcode 27.2), writes Contents/Info.plist with an identifier, the package type
# and the name, and signs the bundle ad hoc. Both observed with `swift build`
# of this package on Xcode 27.2, the first with `--build-system native`. That
# build also leaves without any Info.plist the bundles whose only resource is
# a privacy manifest, such as those of swift-crypto and swift-nio; GRDB's
# bundle holds one as well but gets an Info.plist. A bundle without an
# identifier, or without an Info.plist, gets those keys here: an identifier
# under the app's own, the bundle package type, the dictionary version and its
# name. A bundle that has an identifier is left untouched, since editing its
# Info.plist would break the signature it carries.
#
# Bundle identifiers allow only A-Z, a-z, 0-9, period and hyphen
# (https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleidentifier),
# so every other character of the name becomes a hyphen, one for one, which
# keeps swift-crypto_Crypto and swift-crypto__CryptoExtras distinct;
# check-app-store-bundle.sh fails on any identifier two bundles share. The
# app finds these bundles by path (Bundle(url:) under Bundle.main.resourceURL,
# see ResourceBundle.swift in BerryDriverKit), never by identifier, so lookup is
# unaffected. This runs before any signing, so the app's signature seals the
# edited files. It can go once the App Store workflow builds with Swift
# Build, which writes the identifier itself; check-app-store-bundle.sh then
# shows whether anything still lacks one.
for bundle in "$APP/Contents/Resources"/*.bundle; do
    [ -d "$bundle" ] || continue
    if [ -f "$bundle/Contents/Info.plist" ]; then
        bundle_plist="$bundle/Contents/Info.plist"
    else
        bundle_plist="$bundle/Info.plist"
    fi
    [ -f "$bundle_plist" ] || plutil -create xml1 "$bundle_plist"
    if plutil -extract CFBundleIdentifier raw -o - "$bundle_plist" >/dev/null 2>&1; then
        continue
    fi
    bundle_name="$(basename "$bundle" .bundle)"
    bundle_id="dev.berrydb.app.resources.$(printf '%s' "$bundle_name" | LC_ALL=C tr -c 'A-Za-z0-9.-' '-')"
    plutil -replace CFBundleIdentifier -string "$bundle_id" "$bundle_plist"
    plutil -replace CFBundleName -string "$bundle_name" "$bundle_plist"
    plutil -replace CFBundlePackageType -string BNDL "$bundle_plist"
    plutil -replace CFBundleInfoDictionaryVersion -string 6.0 "$bundle_plist"
done

# Dynamic frameworks (e.g. Sparkle.framework) must ship inside Contents/Frameworks/
for fw in "$BIN_DIR"/*.framework "${BUILD_ROOT}/${CONFIG}"/*.framework; do
    [ -d "$fw" ] && cp -R "$fw" "$APP/Contents/Frameworks/" 2>/dev/null || true
done

# App icon (optional). Prefer a prebuilt deploy/AppIcon.icns; otherwise render
# one from deploy/icon-1024.png via iconutil, so a release only needs the 1024px
# art dropped in. No icon → the default system icon (fine for dev builds).
ICON_KEY=""
ICNS="deploy/AppIcon.icns"
ICON_PNG="deploy/icon-1024.png"
if [ ! -f "$ICNS" ] && [ -f "$ICON_PNG" ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    gen() { sips -z "$2" "$2" "$ICON_PNG" --out "$ICONSET/$1" >/dev/null; }
    gen icon_16x16.png 16;      gen icon_16x16@2x.png 32
    gen icon_32x32.png 32;      gen icon_32x32@2x.png 64
    gen icon_128x128.png 128;   gen icon_128x128@2x.png 256
    gen icon_256x256.png 256;   gen icon_256x256@2x.png 512
    gen icon_512x512.png 512;   gen icon_512x512@2x.png 1024
    iconutil -c icns "$ICONSET" -o "$ICNS"
fi
if [ -f "$ICNS" ]; then
    cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
    ICON_KEY="    <key>CFBundleIconFile</key><string>AppIcon</string>"
else
    echo "note: no app icon (add deploy/AppIcon.icns or deploy/icon-1024.png)" >&2
fi

# The App Store variant ships no updater: a Sparkle key would only be a
# misconfigured release environment leaking into it, so refuse it, and fail if
# any Sparkle.framework reached the bundle.
if [ "${BERRYDB_APP_STORE:-}" = 1 ]; then
    if [ -n "$SU_PUBLIC_ED_KEY" ]; then
        echo "error: SU_PUBLIC_ED_KEY is set, but the App Store build has no updater" >&2
        exit 1
    fi
    if [ -e "$APP/Contents/Frameworks/Sparkle.framework" ]; then
        echo "error: Sparkle.framework was copied into the App Store bundle; build with BERRYDB_APP_STORE=1 from a clean scratch path" >&2
        exit 1
    fi
fi

# Sparkle keys only when a public key is provided (a real release build).
# SUAllowsPackageUpdates is false because releases ship only an .app inside a
# DMG, never a .pkg. Sparkle defaults it to true, and its package installer
# runs as root with no downgrade check, only an EdDSA check over the file
# bytes (GHSA-gcjm-h3jh-p2vc,
# https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-gcjm-h3jh-p2vc).
# With the key false, Sparkle 2.11.1 rejects a package item in the feed and its
# installer refuses one (SUAppcastDriver.m and AppInstaller.m at that tag;
# https://sparkle-project.org/documentation/customization/).
# SUVerifyUpdateBeforeExtraction makes Sparkle check the download's EdDSA
# signature before it extracts anything from it, so a tampered archive is
# refused before its contents are unpacked. A full update whose EdDSA check
# fails is still accepted when the DMG's Developer ID team matches the
# installed app's, which is how the EdDSA key can be rotated; a delta never
# is (Autoupdate/AppInstaller.m and Sparkle/SUUpdateValidator.m at 2.11.1).
# Every DMG is signed with the EdDSA key after stapling (deploy/release.sh),
# and every delta in the feed is too (scripts/sign-appcast.sh). It is set only beside
# SUPublicEDKey: with no EdDSA public key, Sparkle 2.11.1 refuses to start
# the updater when the key is set (SPUUpdater.m,
# checkIfConfiguredProperlyAndRequireFeedURL:, at that tag).
# SURequireSignedFeed makes Sparkle read the feed only when its signature
# verifies with SUPublicEDKey, so what the update window shows was signed with
# the same key as the DMG. It needs SUVerifyUpdateBeforeExtraction.
# SURequireFeedBundleIdentifier makes it also look for this app's identifier
# in the signed feed (build_appcast in deploy/upload-release.py writes it), so
# the feed of another app signed with the same key is refused.
# SUSignedFeedFailureExpirationInterval is left out on purpose. Its default,
# 20 days, lets an app that could not verify the feed for that long take an
# app update from it, without notes, links or a critical mark, and only when
# the DMG itself is validly signed (Sparkle/SUAppcastDriver.m at 2.11.1).
# That is the only way to reach installed copies after the key is lost.
# scripts/test-make-app-sparkle-keys.sh checks this block.
SPARKLE_KEYS=""
if [ -n "$SU_PUBLIC_ED_KEY" ]; then
    SPARKLE_KEYS="    <key>SUFeedURL</key><string>${SU_FEED_URL}</string>
    <key>SUPublicEDKey</key><string>${SU_PUBLIC_ED_KEY}</string>
    <key>SUEnableInstallerLauncherService</key><true/>
    <key>SUAllowsPackageUpdates</key><false/>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>
    <key>SURequireFeedBundleIdentifier</key><true/>"
fi

# Load local dev env if available (.env.prod as a base, .env wins for
# anything it sets). Deploy secrets in deploy/.env are sourced by release.sh
# before invoking this script.
# Preserve any environment variables already exported by release.sh
# (e.g. production BERRYDB_BACKEND_URL or BERRYDB_LICENSE_PUBLIC_KEY) so that
# a developer's local .env does not overwrite production release settings.
_release_backend_url="${BERRYDB_BACKEND_URL:-}"
_release_license_key="${BERRYDB_LICENSE_PUBLIC_KEY:-}"
[ -f .env.prod ] && set -a && . ./.env.prod && set +a
[ -f .env ] && set -a && . ./.env && set +a
[ -n "$_release_backend_url" ] && BERRYDB_BACKEND_URL="$_release_backend_url"
[ -n "$_release_license_key" ] && BERRYDB_LICENSE_PUBLIC_KEY="$_release_license_key"

BACKEND_URL_KEY=""
if [ -n "${BERRYDB_BACKEND_URL:-}" ]; then
    BACKEND_URL_KEY="    <key>BERRYDB_BACKEND_URL</key><string>${BERRYDB_BACKEND_URL}</string>"
fi

# License signature-verification key (LicenseSupport.publicKeyBase64()) —
# a Finder-launched .app never inherits the shell env a dev sets in
# .env/deploy/.env, so this MUST be embedded into Info.plist (like
# BERRYDB_BACKEND_URL above) for a real release build, or the app silently
# verifies against the built-in dev key instead of production's real one
# and every activation/trial/top-up fails signature verification.
LICENSE_KEY_KEY=""
if [ -n "${BERRYDB_LICENSE_PUBLIC_KEY:-}" ]; then
    LICENSE_KEY_KEY="    <key>BERRYDB_LICENSE_PUBLIC_KEY</key><string>${BERRYDB_LICENSE_PUBLIC_KEY}</string>"
fi

# SQLite keeps <database>-wal, <database>-shm and <database>-journal next to
# a database. The App Sandbox extends access from a chosen database to those
# files only for types the app declares with NSIsRelatedItemType
# (https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox,
# "Use related file access to work with groups of files"); SQLiteRelatedItems
# in BerryDriverSQLite then claims them. One type per side file, with the
# extensions the database panels accept: sqlite, db, sqlite3 and db3. No
# public type exists for them, so they are declared under the app's own
# identifiers as imported types, and with LSHandlerRank None so the Finder
# never offers BerryDB to open one.
#
# macOS shows NSLocalNetworkUsageDescription when the app first connects to a
# server on the local network; the translations are in deploy/info-plist.
cp -R deploy/info-plist/en.lproj deploy/info-plist/vi.lproj "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array>
        <string>en</string>
        <string>vi</string>
    </array>
    <key>CFBundleExecutable</key><string>BerryDB</string>
    <key>CFBundleIdentifier</key><string>dev.berrydb.app</string>
    <key>CFBundleName</key><string>BerryDB</string>
    <key>CFBundleDisplayName</key><string>BerryDB</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD}</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>BerryDB connects to the database servers you add, including those on your local network.</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>SQL Script</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.sql</string>
            </array>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>sql</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>SQLite Side File</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>None</string>
            <key>NSIsRelatedItemType</key>
            <true/>
            <key>LSItemContentTypes</key>
            <array>
                <string>dev.berrydb.sqlite-wal</string>
                <string>dev.berrydb.sqlite-shm</string>
                <string>dev.berrydb.sqlite-journal</string>
            </array>
        </dict>
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>public.sql</string>
            <key>UTTypeDescription</key>
            <string>SQL Script</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.plain-text</string>
                <string>public.data</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>sql</string>
                    <string>SQL</string>
                </array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>dev.berrydb.sqlite-wal</string>
            <key>UTTypeDescription</key>
            <string>SQLite Write-Ahead Log</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.data</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>sqlite-wal</string>
                    <string>db-wal</string>
                    <string>sqlite3-wal</string>
                    <string>db3-wal</string>
                </array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>dev.berrydb.sqlite-shm</string>
            <key>UTTypeDescription</key>
            <string>SQLite Shared-Memory Index</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.data</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>sqlite-shm</string>
                    <string>db-shm</string>
                    <string>sqlite3-shm</string>
                    <string>db3-shm</string>
                </array>
            </dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key>
            <string>dev.berrydb.sqlite-journal</string>
            <key>UTTypeDescription</key>
            <string>SQLite Rollback Journal</string>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.data</string>
            </array>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>sqlite-journal</string>
                    <string>db-journal</string>
                    <string>sqlite3-journal</string>
                    <string>db3-journal</string>
                </array>
            </dict>
        </dict>
    </array>
${ICON_KEY}
${SPARKLE_KEYS}
${BACKEND_URL_KEY}
${LICENSE_KEY_KEY}
</dict>
</plist>
PLIST

# Ensure @loader_path/../Frameworks is in the executable's LC_RPATH so dyld locates embedded frameworks
quiet_install_name_tool -add_rpath "@loader_path/../Frameworks" "$APP/Contents/MacOS/BerryDB" 2>/dev/null || true

# The PostgreSQL tools' @rpath references must resolve to Contents/Frameworks,
# where libpq and OpenSSL are embedded above. Their build leaves no rpath of
# its own, so add it when missing (install_name_tool refuses a duplicate) and
# fail packaging otherwise: without it they do not start. Called directly
# rather than through quiet_install_name_tool, whose failing command
# substitution ends the script under `set -e` before the error is printed.
for tool in psql pg_restore; do
    if ! otool -l "$APP/Contents/Helpers/$tool" | grep -qF 'path @executable_path/../Frameworks '; then
        if ! rpath_output="$(install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/Helpers/$tool" 2>&1)"; then
            printf '%s\n' "$rpath_output" >&2
            echo "FAIL: could not add LC_RPATH @executable_path/../Frameworks to $tool" >&2
            exit 1
        fi
    fi
done

# The names of local symbols are about half of the app's binary (measured on
# 1.4.0). The app does not read them. The release scripts have made the dSYM
# from the build before this, and the UUID stays, so crash reports can be
# resolved with it (deploy/symbols.sh). A debug bundle keeps them, and so does
# `make app`: scripts/measure-performance.sh finds the app's own leaks by them.
# This comes after the last change to the load commands and before the
# signature.
if [ "$CONFIG" = release ] && [ "${BERRYDB_KEEP_LOCAL_SYMBOLS:-}" != 1 ]; then
    if ! strip_output="$(strip -x "$APP/Contents/MacOS/BerryDB" 2>&1)"; then
        printf '%s\n' "$strip_output" >&2
        echo "FAIL: could not remove the local symbols of the app" >&2
        exit 1
    fi
fi

# Re-sign the app bundle ad-hoc so code signature remains valid for local dev
codesign --force --deep -s - "$APP" 2>/dev/null || true

# Register with LaunchServices so Finder recognizes the file association immediately
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

# The checks above look at the build directory; this one looks at what was
# actually assembled, so a binary that still links Sparkle (for example one
# built earlier into a shared .build) cannot reach an App Store submission.
if [ "${BERRYDB_APP_STORE:-}" = 1 ]; then
    sh "$(dirname "$0")/check-app-store-bundle.sh" "$APP"
fi

echo "OK: $APP (v${VERSION} build ${BUILD})"
