#!/bin/bash
# Tests for deploy/app-store.sh. Each case runs the real script, with the real
# deploy/sign.sh and scripts/check-app-store-bundle.sh, in a throwaway copy of
# the repository whose PATH puts stubs in front of swift, codesign, dsymutil,
# size, dwarfdump, security, launchctl, productbuild, pkgutil, xcrun, xcodebuild and sw_vers. scripts/make_app.sh,
# scripts/check-size.sh and scripts/check-resolved-pins.sh, which the script
# runs by path, are stubs in that copy; scripts/build-products.sh is the real one. Nothing here builds, signs, needs a certificate or reaches the
# network. Every stub appends its arguments to calls.log, which the cases
# assert on.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

SECRET="fixture-app-specific-password"
SIGN_ID="Apple Distribution: Fixture (CAJ8TACZKD)"
INSTALLER_ID="3rd Party Mac Developer Installer: Fixture (CAJ8TACZKD)"
LEAF_CERT="fixture leaf certificate"

# A Mac App Store distribution profile as `security cms -D` would print it:
# no device keys, this team and app, the keychain group as the wildcard real
# profiles use, and the leaf certificate the codesign stub reports.
PROFILE="$TMP/store.provisionprofile"
cat > "$PROFILE" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>ExpirationDate</key><date>$(date -u -v+30d +%Y-%m-%dT%H:%M:%SZ)</date>
<key>DeveloperCertificates</key><array><data>$(printf '%s' "$LEAF_CERT" | base64)</data></array>
<key>TeamIdentifier</key><array><string>CAJ8TACZKD</string></array>
<key>Entitlements</key><dict>
<key>com.apple.application-identifier</key><string>CAJ8TACZKD.dev.berrydb.app</string>
<key>com.apple.developer.team-identifier</key><string>CAJ8TACZKD</string>
<key>keychain-access-groups</key><array><string>CAJ8TACZKD.*</string></array>
</dict>
</dict></plist>
PLIST

stub() { # stub <dir> <name> — writes the script read from stdin to <dir>/bin/<name>
  cat > "$1/bin/$2"
  chmod +x "$1/bin/$2"
}

# make_sandbox <dir> — a copy of the files deploy/app-store.sh uses, plus the
# stubs.
make_sandbox() {
  local dir="$1" file
  mkdir -p "$dir/deploy" "$dir/scripts/third-party" "$dir/MCP" "$dir/bin" "$dir/state"
  for file in deploy/app-store.sh deploy/sign.sh deploy/symbols.sh scripts/check-app-store-bundle.sh \
    scripts/stamp-helper-info-plist.sh scripts/build-products.sh scripts/release-values.sh deploy/release-values.txt MCP/Info.plist; do
    [ -f "$ROOT/$file" ] && cp "$ROOT/$file" "$dir/$file"
  done
  cp "$ROOT"/deploy/*.entitlements "$dir/deploy/"
  : > "$dir/calls.log"

  printf '#!/bin/sh\necho "build-native-libs $*" >> "$CALLS"\necho /fixture/native\n' > "$dir/scripts/build-native-libs.sh"
  chmod +x "$dir/scripts/build-native-libs.sh"

  # swift build: records the configuration, scratch path and variant, and
  # writes the product it is asked for. The helper's content stands for its embedded
  # Info.plist: the version from the stamped copy it was linked with, or
  # FAKE_HELPER_VERSION to model a helper left over from another build.
  stub "$dir" swift <<'STUB'
#!/bin/bash
echo "password of the Apple ID: ${APP_SPEC_PASSWORD:-none}" >> "$CALLS"
echo "swift $* [BERRYDB_APP_STORE=${BERRYDB_APP_STORE:-}]" >> "$CALLS"
echo "native libraries: ${BERRYDB_NATIVE_LIBS:-none}" >> "$CALLS"
config=debug scratch=.build product=""
while [ $# -gt 0 ]; do
  case "$1" in -c) config="$2"; shift ;; --scratch-path) scratch="$2"; shift ;; --product) product="$2"; shift ;; esac
  shift
done
mkdir -p "$scratch/$config"
echo "$product" > "$scratch/$config/$product"
chmod +x "$scratch/$config/$product"
[ "$product" = berrydb-mcp ] || exit 0
version="${FAKE_HELPER_VERSION:-$(plutil -extract CFBundleShortVersionString raw -o - "${BERRYDB_HELPER_INFO_PLIST:-/nonexistent}" 2>/dev/null || echo dev)}"
printf '"CFBundleShortVersionString" = "%s";\n' "$version" > "$scratch/$config/berrydb-mcp"
STUB

  # codesign: a signing call remembers which entitlements file each path was
  # signed with, and a later read returns that file, so verify_entitlements
  # compares what sign_app actually passed. Signature details read with -dvv
  # are those of a team-signed, timestamped, hardened binary.
  stub "$dir" codesign <<'STUB'
#!/bin/bash
echo "codesign $*" >> "$CALLS"
target="${*: -1}"
key="$(dirname "$CALLS")/state/$(printf '%s' "$target" | shasum | cut -d' ' -f1)"
ents="" read=0 sign=0 certs=""
while [ $# -gt 0 ]; do
  case "$1" in
    --entitlements) ents="$2"; shift ;;
    --sign) sign=1; shift ;;
    -d) read=1 ;;
    -dvv) read=2 ;;
    --extract-certificates=*) certs="${1#*=}" ;;
    --verify) exit 0 ;;
  esac
  shift
done
if [ "$sign" = 1 ]; then
  if [ -n "$ents" ] && [ "$ents" != - ]; then cp "$ents" "$key"; else rm -f "$key"; fi
  exit 0
fi
if [ -n "$certs" ]; then printf '%s' "fixture leaf certificate" > "${certs}0"; exit 0; fi
if [ "$read" = 2 ]; then
  id=dev.berrydb.app
  case "$target" in */berrydb-mcp) id=dev.berrydb.mcp ;; esac
  printf 'Executable=%s\nIdentifier=%s\nCodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1+0 location=embedded\nTimestamp=13 Dec 2026\nTeamIdentifier=CAJ8TACZKD\n' "$target" "$id" >&2
  exit 0
fi
if [ "$read" = 1 ]; then [ -f "$key" ] && cat "$key"; exit 0; fi
exit 0
STUB

  # The debug symbols, which the text files that stand for the products do
  # not have. FAKE_NO_SYMBOLS makes dsymutil fail, and FAKE_OTHER_BUILD gives
  # the binary in the bundle another UUID than the build.
  stub "$dir" dsymutil <<'STUB'
#!/bin/bash
echo "dsymutil $*" >> "$CALLS"
[ -n "${FAKE_NO_SYMBOLS:-}" ] && { echo "error: cannot parse the debug map" >&2; exit 1; }
mkdir -p "$3/Contents/Resources/DWARF"
echo dwarf > "$3/Contents/Resources/DWARF/$(basename "$1")"
STUB
  stub "$dir" size <<'STUB'
#!/bin/bash
[ -f "$2" ] && printf 'Segment __DWARF: 4096\n\tSection __debug_info: 57\n'
STUB
  stub "$dir" dwarfdump <<'STUB'
#!/bin/bash
echo "dwarfdump $*" >> "$CALLS"
uuid=4B59EEAD-CCB2-3106-9551-E341D74E2940
case "$2" in *.app/*) [ -n "${FAKE_OTHER_BUILD:-}" ] && uuid=59196493-390E-371C-AAB2-02A3E56275C2 ;; esac
echo "UUID: $uuid (arm64) $2"
STUB

  stub "$dir" security <<'STUB'
#!/bin/bash
echo "security $*" >> "$CALLS"
[ "$1" = cms ] && [ "$2" = -D ] && [ "$3" = -i ] && exec cat "$4"
exit 1
STUB

  stub "$dir" launchctl <<'STUB'
#!/bin/bash
echo "launchctl $*" >> "$CALLS"
[ "$1" = plist ] && exec cat "$3"
exit 1
STUB

  stub "$dir" productbuild <<'STUB'
#!/bin/bash
echo "productbuild $*" >> "$CALLS"
echo pkg > "${*: -1}"
STUB

  stub "$dir" pkgutil <<'STUB'
#!/bin/bash
echo "pkgutil $*" >> "$CALLS"
printf 'Package "%s":\n   Status: signed by a developer certificate issued by Apple for distribution\n   Certificate Chain:\n    1. 3rd Party Mac Developer Installer: Fixture (CAJ8TACZKD)\n' "${*: -1}"
STUB

  # xcrun altool: records its arguments and whether the password reached it
  # through the environment, and prints JSON with the keys the altool binary
  # of Xcode 27.2 contains. FAKE_VALIDATE_FAILS makes validation exit 1 with
  # nothing on stdout, as altool does when it fails before App Store Connect
  # answers; FAKE_UPLOAD_FAILS does the same for the upload.
  # FAKE_VALIDATE_REJECTED and FAKE_UPLOAD_REJECTED make it exit 0
  # with product-errors, as altool --validate-app from Xcode 26.3 did for a
  # package App Store Connect rejected. FAKE_VALIDATE_OUTPUT and
  # FAKE_UPLOAD_OUTPUT replace the validation and upload output.
  stub "$dir" xcrun <<'STUB'
#!/bin/bash
echo "xcrun $* [password in env: $([ -n "${APP_SPEC_PASSWORD:-}" ] && echo yes || echo no)]" >> "$CALLS"
case "$*" in
  "--sdk macosx --show-sdk-version") echo 26.2; exit 0 ;;
  "--sdk macosx --show-sdk-build-version") echo 25C57; exit 0 ;;
esac
echo "Running altool at path '/fixture/altool'..." >&2
rejected='{"tool-version":"9.9 (1)","os-version":"26.0.0","product-errors":[{"code":409,"message":"Validation failed (409)","user-info":{"NSLocalizedFailureReason":"Missing Bundle Identifier."}}]}'
case " $* " in
  *" --validate-app "*)
    [ -n "${FAKE_VALIDATE_FAILS:-}" ] && exit 1
    [ -n "${FAKE_VALIDATE_REJECTED:-}" ] && { echo "$rejected"; exit 0; }
    [ -n "${FAKE_VALIDATE_OUTPUT+set}" ] && { echo "$FAKE_VALIDATE_OUTPUT"; exit 0; }
    echo '{"tool-version":"9.9 (1)","os-version":"26.0.0","success-message":"No errors validating archive."}'
    ;;
  *" --upload-package "*)
    [ -n "${FAKE_UPLOAD_FAILS:-}" ] && exit 1
    [ -n "${FAKE_UPLOAD_REJECTED:-}" ] && { echo "$rejected"; exit 0; }
    [ -n "${FAKE_UPLOAD_OUTPUT+set}" ] && { echo "$FAKE_UPLOAD_OUTPUT"; exit 0; }
    echo '{"tool-version":"9.9 (1)","os-version":"26.0.0","success-message":"No errors uploading archive."}'
    ;;
esac
exit 0
STUB

  # The toolchain: FAKE_XCODE_VERSION stands for another Xcode release, and
  # FAKE_XCODE_OUTPUT for output in a form the script does not know.
  stub "$dir" xcodebuild <<'STUB'
#!/bin/bash
echo "xcodebuild $*" >> "$CALLS"
[ -n "${FAKE_XCODE_OUTPUT:-}" ] && { echo "$FAKE_XCODE_OUTPUT"; exit 0; }
printf 'Xcode %s\nBuild version 17C52\n' "${FAKE_XCODE_VERSION:-26.3}"
STUB
  stub "$dir" sw_vers <<'STUB'
#!/bin/bash
echo "sw_vers $*" >> "$CALLS"
[ "$*" = -buildVersion ] && echo 24G90
STUB

  # scripts/make_app.sh: records its configuration and environment and lays
  # out a bundle from the build products, as the real script does, with
  # Sparkle.framework copied in when FAKE_SPARKLE is 1.
  cat > "$dir/scripts/make_app.sh" <<'STUB'
#!/bin/sh
set -eu
echo "variables: [${BERRYDB_PACKAGE_PATH:-}] [${BERRYDB_APP_PRODUCT:-}] [${BERRYDB_PACKAGE_TERMS:-}]" >> "$CALLS"
echo "make_app $* [BERRYDB_BUILD_DIR=${BERRYDB_BUILD_DIR:-} BERRYDB_VERSION=${BERRYDB_VERSION:-} BERRYDB_BUILD=${BERRYDB_BUILD:-} BERRYDB_APP_STORE=${BERRYDB_APP_STORE:-}]" >> "$CALLS"
B="${BERRYDB_BUILD_DIR:-.build}/$1"
PRODUCT="${BERRYDB_APP_PRODUCT:-BerryApp}"
[ -x "$B/$PRODUCT" ] || { echo "Not built yet" >&2; exit 1; }
APP=dist/BerryDB.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"
cp "$B/$PRODUCT" "$APP/Contents/MacOS/BerryDB"
cp "$B/berrydb-mcp" "$APP/Contents/Helpers/berrydb-mcp"
cp "$B/berrydb-ssh-supervisor" "$APP/Contents/Helpers/berrydb-ssh-supervisor"
echo tool > "$APP/Contents/Helpers/psql"
echo tool > "$APP/Contents/Helpers/pg_restore"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.berrydb.app</string>
<key>CFBundleShortVersionString</key><string>${BERRYDB_VERSION:-}</string>
<key>CFBundleVersion</key><string>${BERRYDB_BUILD:-}</string>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
<key>BERRYDB_BACKEND_URL</key><string>${FAKE_BACKEND_URL:-${BERRYDB_BACKEND_URL:-}}</string>
<key>BERRYDB_LICENSE_PUBLIC_KEY</key><string>${BERRYDB_LICENSE_PUBLIC_KEY:-}</string>
</dict></plist>
PLIST
[ "${FAKE_SPARKLE:-}" = 1 ] && mkdir -p "$APP/Contents/Frameworks/Sparkle.framework"
exit 0
STUB
  cat > "$dir/scripts/check-size.sh" <<'STUB'
#!/bin/sh
echo "check-size $* [SKIP_BUILD=${SKIP_BUILD:-}]" >> "$CALLS"
STUB
  # scripts/third-party/generate-notices.py: records its arguments, and fails
  # as outdated notices would when FAKE_NOTICES_OUTDATED is 1.
  cat > "$dir/scripts/third-party/generate-notices.py" <<'STUB'
import os, sys
with open(os.environ["CALLS"], "a") as calls:
    calls.write("generate-notices " + " ".join(sys.argv[1:]) + "\n")
    calls.write("variables: [%s] [%s] [%s]\n" % tuple(os.environ.get(name, "") for name in ("BERRYDB_PACKAGE_PATH", "BERRYDB_APP_PRODUCT", "BERRYDB_PACKAGE_TERMS")))
if os.environ.get("FAKE_NOTICES_OUTDATED") == "1":
    sys.exit("FAIL: the notices were written for other versions")
STUB
  # scripts/check-resolved-pins.sh: records its arguments and variant, and
  # fails as a moved pin would when FAKE_PINS_MOVED is 1.
  cat > "$dir/scripts/check-resolved-pins.sh" <<'STUB'
#!/bin/bash
echo "check-resolved-pins $* [BERRYDB_APP_STORE=${BERRYDB_APP_STORE:-}]" >> "$CALLS"
echo "variables: [${BERRYDB_PACKAGE_PATH:-}] [${BERRYDB_APP_PRODUCT:-}] [${BERRYDB_PACKAGE_TERMS:-}]" >> "$CALLS"
[ "${FAKE_PINS_MOVED:-}" = 1 ] && { echo "check-resolved-pins: swift-nio changed" >&2; exit 1; }
exit 0
STUB
}

# run_store <dir> [NAME=value ...] -- [script arguments ...] — runs the script
# in the sandbox with a clean environment holding complete credentials,
# overridden by the assignments given. Output goes to <dir>/out.
run_store() {
  local dir="$1"; shift
  local assignments=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  shift
  (cd "$dir" && env -i HOME="$HOME" PATH="$dir/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    CALLS="$dir/calls.log" \
    APPLE_ID=release@example.com APP_SPEC_PASSWORD="$SECRET" APPLE_TEAM_ID=CAJ8TACZKD \
    APPSTORE_SIGNING_IDENTITY="$SIGN_ID" APPSTORE_INSTALLER_IDENTITY="$INSTALLER_ID" \
    BERRYDB_APPSTORE_PROFILE="$PROFILE" \
    ${assignments[@]+"${assignments[@]}"} bash deploy/app-store.sh "$@") >"$dir/out" 2>&1
}

calls() { grep "^$2 " "$1/calls.log" || true; }

echo "testing $ROOT/deploy/app-store.sh"

# --- A dry run: release build, signed, packaged and validated, never uploaded.
D="$TMP/dry"; make_sandbox "$D"
if run_store "$D" -- 1.2.0 4201; then
  pass "a dry run succeeds"
else
  fail "a dry run succeeds" "$(cat "$D/out")"
fi
V="$TMP/variables"; make_sandbox "$V"
run_store "$V" BERRYDB_PACKAGE_PATH=.. BERRYDB_APP_PRODUCT=Other BERRYDB_PACKAGE_TERMS=../TERMS.txt -- 1.2.0 4201 \
  && [ "$(grep -c '^variables: ' "$V/calls.log")" = 3 ] \
  && [ "$(grep '^variables: ' "$V/calls.log" | sort -u)" = "variables: [] [] []" ] \
  && pass "the checks and the packaging ignore the path, the product and the terms of another package" \
  || fail "the checks and the packaging ignore the path, the product and the terms of another package" "$(cat "$V/calls.log" "$V/out")"
# --root-package takes the package from the same variables. The path is absolute
# or starts at the root of the repository, as for scripts/build-products.sh.
for package in "$TMP/package" ../package; do
  R="$TMP/root-package"; rm -rf "$R"; make_sandbox "$R"
  mkdir -p "$TMP/package"; : > "$TMP/package/Package.swift"
  run_store "$R" BERRYDB_PACKAGE_PATH="$package" BERRYDB_APP_PRODUCT=Other BERRYDB_PACKAGE_TERMS=TERMS.txt \
    BERRYDB_BUILD_DIR=elsewhere -- --root-package 1.2.0 4201 \
    && [ "$(grep '^variables: ' "$R/calls.log" | sort | uniq -c | sed 's/^ *//')" = "3 variables: [$package] [Other] [TERMS.txt]" ] \
    && [ "$(cat "$R/dist/BerryDB.app/Contents/MacOS/BerryDB")" = Other ] \
    && pass "--root-package checks, builds and packages the package $package" \
    || fail "--root-package checks, builds and packages the package $package" "$(cat "$R/calls.log" "$R/out")"
  # build-products.sh makes a relative scratch path absolute.
  SCRATCH="$package/.build-app-store"
  case "$package" in /*) BUILT="$SCRATCH" ;; *) BUILT="$(cd "$R" && pwd -P)/$SCRATCH" ;; esac
  grep -qxF "swift build -c release --package-path $package --scratch-path $BUILT -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects --product Other [BERRYDB_APP_STORE=1]" "$R/calls.log" \
    && grep -qxF "check-resolved-pins --scratch-path $SCRATCH --allow-removed sparkle [BERRYDB_APP_STORE=1]" "$R/calls.log" \
    && grep -qF "make_app release [BERRYDB_BUILD_DIR=$SCRATCH " "$R/calls.log" \
    && grep -qxF "dsymutil $SCRATCH/release/Other -o dist/BerryDB-1.2.0-4201-app-store.dSYM" "$R/calls.log" \
    && [ -f "$TMP/package/.build-app-store/helper-info/1.2.0-4201/Info.plist" ] \
    && pass "the build directory is in the package $package, whatever BERRYDB_BUILD_DIR says" \
    || fail "the build directory is in the package $package, whatever BERRYDB_BUILD_DIR says" "$(cat "$R/calls.log" "$R/out")"
  rm -rf "$TMP/package"
done
# The check of a package sees the signed app, and stops what fails it.
R="$TMP/app-check"; make_sandbox "$R"; : > "$R/Package.swift"
printf '#!/bin/sh\necho "app-check $*" >> "$CALLS"\nexit "${FAKE_CHECK_STATUS:-0}"\n' > "$R/check"; chmod +x "$R/check"
CHECKED="BERRYDB_PACKAGE_PATH=. BERRYDB_APP_PRODUCT=Other BERRYDB_APP_CHECK=$R/check BERRYDB_UPLOAD=1"
# shellcheck disable=SC2086
run_store "$R" $CHECKED -- --root-package 1.2.0 4201 \
  && grep -qxF "app-check dist/BerryDB.app" "$R/calls.log" \
  && [ "$(grep -E '^(app-check|productbuild|codesign .*--sign) ' "$R/calls.log" | cut -d' ' -f1 | uniq)" = "codesign"$'\n'"app-check"$'\n'"productbuild" ] \
  && pass "the check of a package runs between the signing and the installer" \
  || fail "the check of a package runs between the signing and the installer" "$(cat "$R/calls.log" "$R/out")"
: > "$R/calls.log"
# shellcheck disable=SC2086
run_store "$R" $CHECKED FAKE_CHECK_STATUS=1 -- --root-package 1.2.0 4201 \
  && fail "an app that fails it is not sent to Apple" "the run succeeded" \
  || { grep -q '^app-check ' "$R/calls.log" && ! grep -qE '^(productbuild|xcrun altool) ' "$R/calls.log" \
    && pass "an app that fails it is not sent to Apple" \
    || fail "an app that fails it is not sent to Apple" "$(cat "$R/calls.log" "$R/out")"; }
: > "$R/calls.log"
run_store "$R" BERRYDB_APP_CHECK="$R/check" -- 1.2.0 4201 && ! grep -q '^app-check ' "$R/calls.log" \
  && pass "without --root-package the check is ignored" \
  || fail "without --root-package the check is ignored" "$(cat "$R/calls.log" "$R/out")"
# A run that asks for another package never falls back to this repository.
for case in "BERRYDB_PACKAGE_PATH= BERRYDB_APP_PRODUCT=Other" "BERRYDB_PACKAGE_PATH=. BERRYDB_APP_PRODUCT=" \
  "BERRYDB_PACKAGE_PATH=../none BERRYDB_APP_PRODUCT=Other"; do
  R="$TMP/root-package"; rm -rf "$R"; make_sandbox "$R"; : > "$R/Package.swift"
  # shellcheck disable=SC2086
  run_store "$R" $case -- --root-package 1.2.0 4201 \
    && fail "--root-package is refused with $case" "the run succeeded" \
    || { grep -q "BERRYDB_PACKAGE_PATH\|BERRYDB_APP_PRODUCT\|no package in ../none" "$R/out" && [ ! -s "$R/calls.log" ] \
      && pass "--root-package is refused with $case" \
      || fail "--root-package is refused with $case" "$(cat "$R/out" "$R/calls.log")"; }
done
SWIFT="$(calls "$D" swift)"
[ "$SWIFT" = "$(printf 'swift build -c release --package-path . --scratch-path .build-app-store -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects --product %s [BERRYDB_APP_STORE=1]\n' \
  BerryApp berrydb-mcp berrydb-ssh-supervisor)" ] \
  && pass "builds the release configuration of the App Store variant in its own scratch path" \
  || fail "builds the release configuration of the App Store variant in its own scratch path" "swift calls: $SWIFT"
# Package.resolved decides every package version; a build that resolved
# afresh could ship versions no pull request reviewed. The check resolves in
# the build's scratch path and variant, and allows only the Sparkle pin the
# App Store manifest leaves out to go.
[ "$(grep -c '^build-native-libs --ensure$' "$D/calls.log")" = 1 ] \
  && [ "$(grep '^native libraries: ' "$D/calls.log" | sort -u)" = "native libraries: /fixture/native" ] \
  && pass "the build uses the libraries built from the pinned sources" \
  || fail "the build uses the libraries built from the pinned sources" "$(cat "$D/calls.log")"
FIRST="$(grep -E '^(check-resolved-pins|swift) ' "$D/calls.log" | head -1)"
[ "$FIRST" = "check-resolved-pins --scratch-path .build-app-store --allow-removed sparkle [BERRYDB_APP_STORE=1]" ] \
  && pass "checks the package pins in the App Store scratch path before the build" \
  || fail "checks the package pins in the App Store scratch path before the build" "$(cat "$D/calls.log")"
FIRST="$(grep -E '^(generate-notices|check-resolved-pins|swift|codesign .*--sign)' "$D/calls.log" | head -1)"
[ "$FIRST" = "generate-notices --check --variant appstore" ] \
  && pass "checks the third-party notices before building and signing" \
  || fail "checks the third-party notices before building and signing" "$(cat "$D/calls.log")"
grep -qxF "make_app release [BERRYDB_BUILD_DIR=.build-app-store BERRYDB_VERSION=1.2.0 BERRYDB_BUILD=4201 BERRYDB_APP_STORE=1]" <<<"$(calls "$D" make_app)" \
  && pass "packages the release products with the version and build number" \
  || fail "packages the release products with the version and build number" "$(calls "$D" make_app)"
grep -qF "launchctl plist __TEXT,__info_plist dist/BerryDB.app/Contents/Helpers/berrydb-mcp" "$D/calls.log" \
  && pass "checks the version embedded in the packaged helper" \
  || fail "checks the version embedded in the packaged helper" "$(calls "$D" launchctl)"
grep -A2 '^swift build ' "$D/calls.log" | grep -qxF "dsymutil .build-app-store/release/BerryApp -o dist/BerryDB-1.2.0-4201-app-store.dSYM" \
  && pass "collects the debug symbols right after the build" \
  || fail "collects the debug symbols right after the build" "$(cat "$D/calls.log")"
[ -s "$D/dist/BerryDB-1.2.0-4201-app-store.dSYM.zip" ] && [ -z "$(find "$D/dist/BerryDB.app" -name '*dSYM*')" ] \
  && pass "keeps the debug symbols beside the bundle and not in it" \
  || fail "keeps the debug symbols beside the bundle and not in it" "$(find "$D/dist")"
cmp -s "$PROFILE" "$D/dist/BerryDB.app/Contents/embedded.provisionprofile" \
  && pass "embeds the App Store profile" \
  || fail "embeds the App Store profile" "Contents/embedded.provisionprofile differs or is missing"
grep -qF -- "--sign $SIGN_ID --entitlements deploy/BerryDB-AppStore.entitlements dist/BerryDB.app" <<<"$(calls "$D" codesign)" \
  && pass "signs the app with the distribution identity and the App Store entitlements" \
  || fail "signs the app with the distribution identity and the App Store entitlements" "$(calls "$D" codesign | tail -3)"
grep -qF "security cms -D -i dist/BerryDB.app/Contents/embedded.provisionprofile" "$D/calls.log" \
  && pass "checks the embedded profile" \
  || fail "checks the embedded profile" "$(calls "$D" security)"
grep -qxF "check-size  [SKIP_BUILD=1]" <<<"$(calls "$D" check-size)" \
  && pass "checks the size and dependencies of the signed bundle" \
  || fail "checks the size and dependencies of the signed bundle" "$(calls "$D" check-size)"
grep -qxF "productbuild --component dist/BerryDB.app /Applications --sign $INSTALLER_ID dist/BerryDB-1.2.0.pkg" <<<"$(calls "$D" productbuild)" \
  && pass "wraps the app in an installer package signed with the installer identity" \
  || fail "wraps the app in an installer package signed with the installer identity" "$(calls "$D" productbuild)"
LAST_SIGN="$(grep -n '^codesign .*--sign' "$D/calls.log" | tail -1 | cut -d: -f1)"
PRODUCTBUILD="$(grep -n '^productbuild ' "$D/calls.log" | cut -d: -f1)"
PKGUTIL="$(grep -n '^pkgutil --check-signature ' "$D/calls.log" | cut -d: -f1)"
VALIDATE="$(grep -n '^xcrun altool --validate-app ' "$D/calls.log" | cut -d: -f1)"
[ -n "$LAST_SIGN" ] && [ -n "$PRODUCTBUILD" ] && [ -n "$PKGUTIL" ] && [ -n "$VALIDATE" ] \
  && [ "$LAST_SIGN" -lt "$PRODUCTBUILD" ] && [ "$PRODUCTBUILD" -lt "$PKGUTIL" ] && [ "$PKGUTIL" -lt "$VALIDATE" ] \
  && pass "signs, then packages, then checks the package signature, then validates" \
  || fail "signs, then packages, then checks the package signature, then validates" "$(cat "$D/calls.log")"
grep -qF "xcrun altool --validate-app -f dist/BerryDB-1.2.0.pkg -t macos -u release@example.com -p @env:APP_SPEC_PASSWORD --output-format json [password in env: yes]" "$D/calls.log" \
  && pass "validates the package, reading the password from the environment" \
  || fail "validates the package, reading the password from the environment" "$(calls "$D" xcrun)"
[ "$(grep '^password of the Apple ID: ' "$D/calls.log" | sort -u)" = "password of the Apple ID: none" ] \
  && pass "the build does not get the password" \
  || fail "the build does not get the password" "$(cat "$D/calls.log")"
grep -qF "$SECRET" "$D/calls.log" "$D/out" \
  && fail "the password never appears in an argument or the output" "$(grep -F "$SECRET" "$D/calls.log" "$D/out")" \
  || pass "the password never appears in an argument or the output"

# --- toolchainKeysAreRecorded: the build toolchain keys Xcode writes, taken
# from the stubbed toolchain, in the bundle that is signed.
PLIST="$D/dist/BerryDB.app/Contents/Info.plist"
EXPECTED="DTXcode=2630 DTXcodeBuild=17C52 DTSDKName=macosx26.2 DTSDKBuild=25C57 DTPlatformName=macosx DTPlatformVersion=26.2 DTPlatformBuild=25C57 DTCompiler=com.apple.compilers.llvm.clang.1_0 BuildMachineOSBuild=24G90"
ACTUAL=""
for pair in $EXPECTED; do
  ACTUAL+="${pair%%=*}=$(plutil -extract "${pair%%=*}" raw -o - "$PLIST" 2>/dev/null || true) "
done
[ "${ACTUAL% }" = "$EXPECTED" ] \
  && pass "toolchainKeysAreRecorded: the Info.plist carries the toolchain the build used" \
  || fail "toolchainKeysAreRecorded: the Info.plist carries the toolchain the build used" "got: $ACTUAL"
RECORDED="$(grep -n '^sw_vers ' "$D/calls.log" | cut -d: -f1)"
LAST_SIGN="$(grep -n '^codesign .*--sign' "$D/calls.log" | tail -1 | cut -d: -f1)"
[ -n "$RECORDED" ] && [ "$RECORDED" -lt "$LAST_SIGN" ] \
  && pass "toolchainKeysAreRecorded: before the app is signed" \
  || fail "toolchainKeysAreRecorded: before the app is signed" "$(cat "$D/calls.log")"
D="$TMP/notices"; make_sandbox "$D"
run_store "$D" FAKE_NOTICES_OUTDATED=1 -- 1.2.0 4201 \
  && fail "outdated notices stop the release" "$(cat "$D/calls.log")" \
  || { ! grep -qE '^(swift|codesign|productbuild|xcrun altool) ' "$D/calls.log" \
    && pass "outdated notices stop the release before anything is built or signed" \
    || fail "outdated notices stop the release before anything is built or signed" "$(cat "$D/calls.log")"; }
# --- A build without its debug symbols reaches neither Apple nor a tester.
D="$TMP/nosymbols"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=1 FAKE_NO_SYMBOLS=1 -- 1.2.0 4201 \
  && fail "a failed dsymutil stops the run before anything is signed" "the run succeeded" \
  || { grep -q "dsymutil failed" "$D/out" && ! grep -qE '^(make_app|codesign|productbuild|xcrun altool) ' "$D/calls.log" \
    && pass "a failed dsymutil stops the run before anything is signed" \
    || fail "a failed dsymutil stops the run before anything is signed" "$(cat "$D/out" "$D/calls.log")"; }
D="$TMP/otherbuild"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=1 FAKE_OTHER_BUILD=1 -- 1.2.0 4201 \
  && fail "symbols of another build stop the run before the package is made" "the run succeeded" \
  || { grep -q "the debug symbols are of build" "$D/out" && ! grep -qE '^(productbuild|xcrun altool) ' "$D/calls.log" \
    && pass "symbols of another build stop the run before the package is made" \
    || fail "symbols of another build stop the run before the package is made" "$(cat "$D/out" "$D/calls.log")"; }
D="$TMP/xcodepatch"; make_sandbox "$D"
run_store "$D" FAKE_XCODE_VERSION=26.0.1 -- 1.2.0 4201 \
  && [ "$(plutil -extract DTXcode raw -o - "$D/dist/BerryDB.app/Contents/Info.plist" 2>/dev/null || true)" = 2601 ] \
  && pass "toolchainKeysAreRecorded: Xcode 26.0.1 is DTXcode 2601" \
  || fail "toolchainKeysAreRecorded: Xcode 26.0.1 is DTXcode 2601" "$(cat "$D/out")"
D="$TMP/xcodeodd"; make_sandbox "$D"
run_store "$D" FAKE_XCODE_OUTPUT="Xcode twenty-six" -- 1.2.0 4201 \
  && fail "toolchainKeysAreRecorded: unreadable xcodebuild output stops the run" "the run succeeded" \
  || { grep -q "xcodebuild -version" "$D/out" && ! grep -q '^codesign .*--sign' "$D/calls.log" \
    && pass "toolchainKeysAreRecorded: unreadable xcodebuild output stops the run" \
    || fail "toolchainKeysAreRecorded: unreadable xcodebuild output stops the run" "$(cat "$D/out")"; }
# Only the App Store pipeline writes them: deploy/app-store.sh is the one
# path that builds the App Store variant, and neither the Developer ID
# pipeline nor the packaging script it shares writes any of these keys.
grep -lE 'DTXcode|DTSDKName|DTPlatformBuild|BuildMachineOSBuild' "$ROOT/deploy/release.sh" "$ROOT/scripts/make_app.sh" "$ROOT/deploy/sign.sh" >/dev/null \
  && fail "toolchainKeysAreRecorded: only in App Store mode" "$(grep -lE 'DTXcode|DTSDKName|DTPlatformBuild|BuildMachineOSBuild' "$ROOT/deploy/release.sh" "$ROOT/scripts/make_app.sh" "$ROOT/deploy/sign.sh")" \
  || pass "toolchainKeysAreRecorded: only in App Store mode"

# --- uploadOnlyWhenRequested
grep -q -- "--upload-package" "$D/calls.log" \
  && fail "uploadOnlyWhenRequested: a run without BERRYDB_UPLOAD uploads nothing" "$(calls "$D" xcrun)" \
  || pass "uploadOnlyWhenRequested: a run without BERRYDB_UPLOAD uploads nothing"
D="$TMP/zero"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=0 -- 1.2.0 4201 \
  && ! grep -q -- "--upload-package" "$D/calls.log" \
  && grep -q -- "--validate-app" "$D/calls.log" \
  && pass "uploadOnlyWhenRequested: BERRYDB_UPLOAD=0 validates and uploads nothing" \
  || fail "uploadOnlyWhenRequested: BERRYDB_UPLOAD=0 validates and uploads nothing" "$(cat "$D/out")"
D="$TMP/upload"; make_sandbox "$D"
if run_store "$D" BERRYDB_UPLOAD=1 -- 1.2.0 4201; then
  pass "uploadOnlyWhenRequested: an upload run succeeds"
else
  fail "uploadOnlyWhenRequested: an upload run succeeds" "$(cat "$D/out")"
fi
grep -qF "xcrun altool --upload-package dist/BerryDB-1.2.0.pkg -t macos --apple-id 6846260629 --bundle-id dev.berrydb.app --bundle-version 4201 --bundle-short-version-string 1.2.0 -u release@example.com -p @env:APP_SPEC_PASSWORD --output-format json [password in env: yes]" "$D/calls.log" \
  && pass "uploadOnlyWhenRequested: BERRYDB_UPLOAD=1 uploads the package with its version and build number" \
  || fail "uploadOnlyWhenRequested: BERRYDB_UPLOAD=1 uploads the package with its version and build number" "$(calls "$D" xcrun)"
VALIDATE="$(grep -n -- '--validate-app' "$D/calls.log" | cut -d: -f1)"
UPLOAD="$(grep -n -- '--upload-package' "$D/calls.log" | cut -d: -f1)"
[ -n "$VALIDATE" ] && [ -n "$UPLOAD" ] && [ "$VALIDATE" -lt "$UPLOAD" ] \
  && pass "uploadOnlyWhenRequested: validates before uploading" \
  || fail "uploadOnlyWhenRequested: validates before uploading" "$(calls "$D" xcrun)"
D="$TMP/invalid"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=1 FAKE_VALIDATE_FAILS=1 -- 1.2.0 4201 \
  && fail "uploadOnlyWhenRequested: a package that fails validation is not uploaded" "the run succeeded" \
  || { grep -q -- "--upload-package" "$D/calls.log" \
    && fail "uploadOnlyWhenRequested: a package that fails validation is not uploaded" "$(calls "$D" xcrun)" \
    || pass "uploadOnlyWhenRequested: a package that fails validation is not uploaded"; }
# --- rejectedValidationFails: altool exits 0, but its JSON lists product
# errors; the run must fail and upload nothing.
D="$TMP/rejected"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=1 FAKE_VALIDATE_REJECTED=1 -- 1.2.0 4201 \
  && fail "rejectedValidationFails: product errors with exit status 0 stop the run" "the run succeeded" \
  || { grep -q "product error" "$D/out" && grep -qF "Missing Bundle Identifier" "$D/out" \
    && ! grep -q -- "--upload-package" "$D/calls.log" \
    && pass "rejectedValidationFails: product errors with exit status 0 stop the run" \
    || fail "rejectedValidationFails: product errors with exit status 0 stop the run" "$(cat "$D/out"; calls "$D" xcrun)"; }
for fake in FAKE_UPLOAD_REJECTED=1 FAKE_UPLOAD_FAILS=1 "FAKE_UPLOAD_OUTPUT=not json"; do
  D="$TMP/badupload"; rm -rf "$D"; make_sandbox "$D"
  run_store "$D" BERRYDB_UPLOAD=1 "$fake" -- 1.2.0 4201 \
    && fail "rejectedValidationFails: upload with $fake fails and points at App Store Connect" "the run succeeded" \
    || { grep -q "altool --upload-package" "$D/out" && ! grep -q "Uploaded" "$D/out" \
      && grep -qF "check App Store Connect for build 4201" "$D/out" \
      && pass "rejectedValidationFails: upload with $fake fails and points at App Store Connect" \
      || fail "rejectedValidationFails: upload with $fake fails and points at App Store Connect" "$(cat "$D/out")"; }
done
for output in "not json" '["a list"]' '{"tool-version":"9.9 (1)"}' '{"success-message":"ok","product-errors":"x"}'; do
  D="$TMP/unreadable"; rm -rf "$D"; make_sandbox "$D"
  run_store "$D" BERRYDB_UPLOAD=1 FAKE_VALIDATE_OUTPUT="$output" -- 1.2.0 4201 \
    && fail "rejectedValidationFails: validation output '$output' stops the run" "the run succeeded" \
    || { grep -q "altool --validate-app failed" "$D/out" && ! grep -q -- "--upload-package" "$D/calls.log" \
      && pass "rejectedValidationFails: validation output '$output' stops the run" \
      || fail "rejectedValidationFails: validation output '$output' stops the run" "$(cat "$D/out")"; }
done
grep -qF "No errors validating archive." "$TMP/upload/out" \
  && pass "rejectedValidationFails: the altool output is printed" \
  || fail "rejectedValidationFails: the altool output is printed" "$(cat "$TMP/upload/out")"

D="$TMP/true"; make_sandbox "$D"
run_store "$D" BERRYDB_UPLOAD=true -- 1.2.0 4201 \
  && fail "uploadOnlyWhenRequested: BERRYDB_UPLOAD other than 0 or 1 is refused" "the run succeeded" \
  || { grep -q "BERRYDB_UPLOAD" "$D/out" && [ -z "$(calls "$D" swift)" ] \
    && pass "uploadOnlyWhenRequested: BERRYDB_UPLOAD other than 0 or 1 is refused" \
    || fail "uploadOnlyWhenRequested: BERRYDB_UPLOAD other than 0 or 1 is refused" "$(cat "$D/out")"; }

# --- missingProfileFails: before anything is built.
D="$TMP/noprofile"; make_sandbox "$D"
run_store "$D" BERRYDB_APPSTORE_PROFILE= -- 1.2.0 4201 \
  && fail "missingProfileFails: an unset BERRYDB_APPSTORE_PROFILE" "the run succeeded" \
  || { grep -q "BERRYDB_APPSTORE_PROFILE" "$D/out" && [ -z "$(calls "$D" swift)" ] \
    && pass "missingProfileFails: an unset BERRYDB_APPSTORE_PROFILE" \
    || fail "missingProfileFails: an unset BERRYDB_APPSTORE_PROFILE" "$(cat "$D/out"; calls "$D" swift)"; }
D="$TMP/absentprofile"; make_sandbox "$D"
run_store "$D" BERRYDB_APPSTORE_PROFILE="$TMP/absent.provisionprofile" -- 1.2.0 4201 \
  && fail "missingProfileFails: a profile path that does not exist" "the run succeeded" \
  || { grep -q "absent.provisionprofile" "$D/out" && [ -z "$(calls "$D" swift)" ] \
    && pass "missingProfileFails: a profile path that does not exist" \
    || fail "missingProfileFails: a profile path that does not exist" "$(cat "$D/out"; calls "$D" swift)"; }

# --- bundleWithSparkleFails: nothing is signed, packaged or sent to Apple.
D="$TMP/sparkle"; make_sandbox "$D"
run_store "$D" FAKE_SPARKLE=1 BERRYDB_UPLOAD=1 -- 1.2.0 4201 \
  && fail "bundleWithSparkleFails" "the run succeeded" \
  || { grep -q "Sparkle.framework" "$D/out" \
    && [ -z "$(calls "$D" productbuild)$(grep '^xcrun altool ' "$D/calls.log")" ] \
    && ! grep -q '^codesign .*--sign' "$D/calls.log" \
    && pass "bundleWithSparkleFails" \
    || fail "bundleWithSparkleFails" "$(cat "$D/out"; cat "$D/calls.log")"; }

# --- debugConfigurationIsRefused: a debug build lets the app's MCP relay
# admit any local peer, so the script takes no configuration and refuses one.
D="$TMP/debug"; make_sandbox "$D"
run_store "$D" -- 1.2.0 4201 debug \
  && fail "debugConfigurationIsRefused" "the run succeeded" \
  || { [ -z "$(calls "$D" swift)$(calls "$D" make_app)" ] \
    && pass "debugConfigurationIsRefused" \
    || fail "debugConfigurationIsRefused" "$(cat "$D/out"; cat "$D/calls.log")"; }

# --- buildNumberMustBeNumeric: App Store Connect takes CFBundleVersion and
# CFBundleShortVersionString as one to three period-separated integers.
for case in "1.2.0 42a" "1.2.0 1.2.3.4" "1.2.0 ''" "1.2.0-rc1 4201" "v1.2.0 4201"; do
  eval "set -- $case"
  D="$TMP/number"; rm -rf "$D"; make_sandbox "$D"
  run_store "$D" -- "$@" \
    && fail "buildNumberMustBeNumeric: refuses version '$1' build '$2'" "the run succeeded" \
    || { [ -z "$(calls "$D" swift)" ] && grep -q "integers" "$D/out" \
      && pass "buildNumberMustBeNumeric: refuses version '$1' build '$2'" \
      || fail "buildNumberMustBeNumeric: refuses version '$1' build '$2'" "$(cat "$D/out")"; }
done

# --- The packaged helper must report the release's version, not "dev".
D="$TMP/helper"; make_sandbox "$D"
run_store "$D" FAKE_HELPER_VERSION=dev -- 1.2.0 4201 \
  && fail "a helper that does not embed the version stops the run" "the run succeeded" \
  || { grep -q "does not embed version 1.2.0" "$D/out" && [ -z "$(calls "$D" productbuild)" ] \
    && pass "a helper that does not embed the version stops the run" \
    || fail "a helper that does not embed the version stops the run" "$(cat "$D/out")"; }

# --- Every credential is required before anything is built.
for name in APPLE_ID APP_SPEC_PASSWORD APPLE_TEAM_ID APPSTORE_SIGNING_IDENTITY APPSTORE_INSTALLER_IDENTITY; do
  D="$TMP/cred"; rm -rf "$D"; make_sandbox "$D"
  run_store "$D" "$name=" -- 1.2.0 4201 \
    && fail "a missing $name stops the run" "the run succeeded" \
    || { grep -q "$name" "$D/out" && [ -z "$(calls "$D" swift)" ] \
      && pass "a missing $name stops the run" \
      || fail "a missing $name stops the run" "$(cat "$D/out")"; }
done

# --- A moved package pin stops the run before anything is built.
D="$TMP/pins"; make_sandbox "$D"
run_store "$D" FAKE_PINS_MOVED=1 -- 1.2.0 4201 \
  && fail "a moved package pin stops the run before the build" "the run succeeded" \
  || { grep -q "swift-nio changed" "$D/out" && [ -z "$(calls "$D" swift)$(calls "$D" make_app)" ] \
    && pass "a moved package pin stops the run before the build" \
    || fail "a moved package pin stops the run before the build" "$(cat "$D/out"; cat "$D/calls.log")"; }

# --- A Sparkle key in the environment is refused, not packaged.
D="$TMP/sukey"; make_sandbox "$D"
run_store "$D" SU_PUBLIC_ED_KEY=fixture -- 1.2.0 4201 \
  && fail "a Sparkle public key in the environment stops the run" "the run succeeded" \
  || { grep -q "SU_PUBLIC_ED_KEY" "$D/out" && [ -z "$(calls "$D" swift)" ] \
    && pass "a Sparkle public key in the environment stops the run" \
    || fail "a Sparkle public key in the environment stops the run" "$(cat "$D/out")"; }

# --- The app must hold the public values of deploy/release-values.txt.
D="$TMP/other-backend"; make_sandbox "$D"
run_store "$D" FAKE_BACKEND_URL=https://other.example.com -- 1.2.0 4201 \
  && fail "an app with another backend is not packaged" "the run succeeded" \
  || { grep -q "BERRYDB_BACKEND_URL" "$D/out" && [ -z "$(calls "$D" productbuild)" ] \
    && pass "an app with another backend is not packaged" \
    || fail "an app with another backend is not packaged" "$(cat "$D/out")"; }

if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES test(s) failed"
  exit 1
fi
echo "all tests passed"
