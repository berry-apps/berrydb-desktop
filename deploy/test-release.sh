#!/bin/bash
# Tests for deploy/release.sh. Each case runs the real script in a throwaway
# repository root whose PATH puts stubs in front of swift, codesign, xcrun and
# ditto. The functions of deploy/sign.sh, deploy/dmg.sh, deploy/staple.sh and
# deploy/symbols.sh have tests of their own and are stubs here, as are the
# scripts release.sh runs by path, except scripts/release-values.sh and
# scripts/build-products.sh, which are real. Nothing here builds, signs, reaches the
# network or needs a credential. Every stub appends its arguments to
# calls.log, which the cases read.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

SECRET="fixture-app-specific-password"

# make_sandbox <dir>
make_sandbox() {
  local dir="$1" name
  mkdir -p "$dir/deploy" "$dir/scripts/third-party" "$dir/bin"
  cp "$ROOT/deploy/release.sh" "$ROOT/deploy/release-values.txt" "$dir/deploy/"
  cp "$ROOT/scripts/release-values.sh" "$ROOT/scripts/build-products.sh" "$dir/scripts/"
  : > "$dir/calls.log"
  for name in swift codesign xcrun ditto; do
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\n' "$name" > "$dir/bin/$name"
  done
  echo 'echo "native libraries for swift: ${BERRYDB_NATIVE_LIBS:-none}" >> "$CALLS"' >> "$dir/bin/swift"
  # The bin path holds the framework the app links, unless FAKE_NO_SPARKLE.
  cat >> "$dir/bin/swift" <<'STUB'
case "$*" in
  *--show-bin-path*) [ -n "${FAKE_NO_SPARKLE:-}" ] || mkdir -p bin-path/Sparkle.framework; echo "$PWD/bin-path" ;;
esac
STUB
  cat > "$dir/deploy/sign.sh" <<'STUB'
for name in verify_helper_version embed_profile sign_app verify_app verify_profile; do
  eval "$name() { echo \"$name \$*\" >> \"\$CALLS\"; }"
done
STUB
  echo 'staple_and_validate() { echo "staple $*" >> "$CALLS"; }' > "$dir/deploy/staple.sh"
  echo 'create_dmg() { echo "create_dmg $*" >> "$CALLS"; echo dmg > "$2"; }' > "$dir/deploy/dmg.sh"
  cat > "$dir/deploy/symbols.sh" <<'STUB'
make_symbols() { echo "make_symbols $*" >> "$CALLS"; }
keep_symbols() { echo "keep_symbols $*" >> "$CALLS"; }
STUB
  printf '#!/bin/sh\necho "stamp-helper $*" >> "$CALLS"\necho helper-info.plist\n' > "$dir/scripts/stamp-helper-info-plist.sh"
  printf '#!/bin/sh\necho "check-resolved-pins $*" >> "$CALLS"\n' > "$dir/scripts/check-resolved-pins.sh"
  printf '#!/bin/sh\n[ -z "${FAKE_NO_NATIVE:-}" ] || exit 1\necho "build-native-libs $*" >> "$CALLS"\necho /fixture/native\n' > "$dir/scripts/build-native-libs.sh"
  : > "$dir/scripts/third-party/generate-notices.py"
  printf '#!/bin/sh\necho "sign-update SPARKLE_BIN=${SPARKLE_BIN:-}" >> "$CALLS"\necho fixture-signature\n' > "$dir/scripts/sign-update.sh"
  cat > "$dir/scripts/make_app.sh" <<'STUB'
#!/bin/sh
set -eu
echo "make_app $* [BERRYDB_VERSION=$BERRYDB_VERSION] [native libraries: ${BERRYDB_NATIVE_LIBS:-none}]" >> "$CALLS"
rm -rf dist/BerryDB.app
mkdir -p dist/BerryDB.app/Contents/Helpers
for helper in berrydb-mcp berrydb-ssh-supervisor psql pg_restore; do : > "dist/BerryDB.app/Contents/Helpers/$helper"; done
plist=dist/BerryDB.app/Contents/Info.plist
plutil -create xml1 "$plist"
plutil -insert SUFeedURL -string "$SU_FEED_URL" "$plist"
plutil -insert SUPublicEDKey -string "$SU_PUBLIC_ED_KEY" "$plist"
for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do plutil -insert "$key" -bool true "$plist"; done
plutil -insert BERRYDB_LICENSE_PUBLIC_KEY -string "$BERRYDB_LICENSE_PUBLIC_KEY" "$plist"
plutil -insert BERRYDB_BACKEND_URL -string "${FAKE_BACKEND_URL:-$BERRYDB_BACKEND_URL}" "$plist"
STUB
  chmod +x "$dir"/bin/* "$dir"/scripts/*.sh
}

# run_release <dir> [NAME=value ...] -- [script arguments ...]: runs the script
# with a clean environment holding complete credentials, overridden by the
# assignments given. Output goes to <dir>/out.
run_release() {
  local dir="$1"; shift
  local assignments=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  shift
  (cd "$dir" && env -i HOME="$HOME" PATH="$dir/bin:/usr/bin:/bin:/usr/sbin:/sbin" CALLS="$dir/calls.log" \
    NOTARY_KEYCHAIN_PROFILE=fixture APPLE_TEAM_ID=TEAM000000 \
    SIGNING_IDENTITY="Developer ID Application: Fixture" BERRYDB_PROVISION_PROFILE=fixture.provisionprofile \
    ${assignments[@]+"${assignments[@]}"} bash deploy/release.sh "$@") >"$dir/out" 2>&1
}

echo "testing $ROOT/deploy/release.sh"

D="$TMP/release"; make_sandbox "$D"
if run_release "$D" BERRYDB_BUILD=202612260800 -- 1.4.0; then
  pass "a release succeeds"
else
  fail "a release succeeds" "$(tail -5 "$D/out")"
fi
[ "$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(r["version"], r["build"], r["file"])' "$D/deploy/last-release.json" 2>&1)" = "1.4.0 202612260800 BerryDB-1.4.0.dmg" ] \
  && pass "the manifest names the version, the build and the DMG" \
  || fail "the manifest names the version, the build and the DMG" "$(cat "$D/deploy/last-release.json" 2>&1)"

# The app is compiled and packaged with the libraries built from the pinned
# sources, whatever the environment names.
[ "$(grep -c '^build-native-libs --ensure$' "$D/calls.log")" = 1 ] \
  && [ "$(grep '^native libraries for swift' "$D/calls.log" | sort -u)" = "native libraries for swift: /fixture/native" ] \
  && grep -q '^make_app .*\[native libraries: /fixture/native\]' "$D/calls.log" \
  && pass "the build and the packaging use the libraries built from the pinned sources" \
  || fail "the build and the packaging use the libraries built from the pinned sources" "$(cat "$D/calls.log")"
D="$TMP/no-native"; make_sandbox "$D"
if ! run_release "$D" FAKE_NO_NATIVE=1 BERRYDB_NATIVE_LIBS=/elsewhere -- 1.4.0 && ! grep -q '^swift\|^make_app' "$D/calls.log"; then
  pass "without those libraries the release stops before it compiles"
else
  fail "without those libraries the release stops before it compiles" "$(cat "$D/calls.log" "$D/out")"
fi
D="$TMP/release"

OPTIONS="-Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects "
# The variables of scripts/build-products.sh decide what is built and where
# the products are read from.
grep -q '^make_symbols \.build/release/BerryApp ' "$D/calls.log" \
  && [ "$(grep -c '^swift build -c release --package-path \. '"$OPTIONS"'--product ' "$D/calls.log")" = 3 ] \
  && pass "the release builds the three products of this package by default" \
  || fail "the release builds the three products of this package by default" "$(cat "$D/calls.log")"
D="$TMP/build-dir"; make_sandbox "$D"
run_release "$D" BERRYDB_BUILD_DIR=scratch -- 1.4.0 \
  && grep -q '^stamp-helper .* /.*/build-dir/scratch/helper-info$' "$D/calls.log" \
  && grep -q '^swift build -c release --package-path \. --scratch-path /.*/build-dir/scratch --show-bin-path$' "$D/calls.log" \
  && grep -qx 'sign-update SPARKLE_BIN=scratch/artifacts/sparkle/Sparkle/bin/sign_update' "$D/calls.log" \
  && pass "the helper's version file, the bin path and sign_update follow BERRYDB_BUILD_DIR" \
  || fail "the helper's version file, the bin path and sign_update follow BERRYDB_BUILD_DIR" "$(cat "$D/calls.log") $(tail -3 "$D/out")"
D="$TMP/package"; make_sandbox "$D"
run_release "$D" BERRYDB_PACKAGE_PATH=.. BERRYDB_APP_PRODUCT=Other -- 1.4.0 \
  && grep -q '^make_symbols \.\./\.build/release/Other ' "$D/calls.log" \
  && grep -q '^swift build -c release --package-path \.\. '"$OPTIONS"'--product Other$' "$D/calls.log" \
  && grep -q '^swift build -c release --package-path \.\. --show-bin-path$' "$D/calls.log" \
  && pass "the release builds and reads the package and app product of the variables" \
  || fail "the release builds and reads the package and app product of the variables" "$(cat "$D/calls.log") $(tail -3 "$D/out")"
D="$TMP/release"

D="$TMP/no-sparkle"; make_sandbox "$D"
if ! run_release "$D" FAKE_NO_SPARKLE=1 -- 1.4.0 && grep -q "Sparkle.framework" "$D/out" \
  && ! grep -qE '^(sign_app|xcrun notarytool) ' "$D/calls.log"; then
  pass "a release without Sparkle.framework stops before it signs"
else
  fail "a release without Sparkle.framework stops before it signs" "$(cat "$D/calls.log" "$D/out")"
fi
D="$TMP/release"

# How the app is handed to Apple's notary service: twice, the app and the DMG,
# with one login.
submissions() { grep "^xcrun notarytool submit" "$1/calls.log" | sed 's/^xcrun notarytool submit [^ ]* //' | sort -u; }
[ "$(grep -c "^xcrun notarytool submit" "$D/calls.log")" = 2 ] \
  && [ "$(submissions "$D")" = "--keychain-profile fixture --wait" ] \
  && pass "Apple gets the app and the DMG with the keychain profile" \
  || fail "Apple gets the app and the DMG with the keychain profile" "$(submissions "$D")"
D="$TMP/api-key"; make_sandbox "$D"
run_release "$D" NOTARY_KEYCHAIN_PROFILE= NOTARY_KEY_PATH=/fixture/key.p8 NOTARY_KEY_ID=KEY0000000 NOTARY_ISSUER_ID=issuer -- 1.4.0 \
  && [ "$(submissions "$D")" = "--key /fixture/key.p8 --key-id KEY0000000 --issuer issuer --wait" ] \
  && pass "an API key is used by its path" \
  || fail "an API key is used by its path" "$(submissions "$D") $(tail -3 "$D/out")"
# notarytool would take the password of an Apple ID only as an argument, which
# every process on the machine can read.
D="$TMP/apple-id"; make_sandbox "$D"
if ! run_release "$D" NOTARY_KEYCHAIN_PROFILE= APPLE_ID=release@example.com APP_SPEC_PASSWORD="$SECRET" -- 1.4.0 \
  && [ ! -s "$D/calls.log" ] && grep -q NOTARY_KEYCHAIN_PROFILE "$D/out"; then
  pass "an Apple ID and its password alone stop the release before anything runs"
else
  fail "an Apple ID and its password alone stop the release before anything runs" "$(cat "$D/calls.log" "$D/out")"
fi
D="$TMP/half-key"; make_sandbox "$D"
if ! run_release "$D" NOTARY_KEY_PATH=/fixture/key.p8 -- 1.4.0 && [ ! -s "$D/calls.log" ] && grep -q NOTARY_KEY_ID "$D/out"; then
  pass "an API key without its ID stops the release before anything runs"
else
  fail "an API key without its ID stops the release before anything runs" "$(cat "$D/calls.log" "$D/out")"
fi

# The public values come from deploy/release-values.txt alone.
D="$TMP/other-key"; make_sandbox "$D"
echo "SU_PUBLIC_ED_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" > "$D/deploy/.env"
if ! run_release "$D" -- 1.4.0 && [ ! -s "$D/calls.log" ] && grep -q "SU_PUBLIC_ED_KEY" "$D/out"; then
  pass "another update key in deploy/.env stops the release before anything runs"
else
  fail "another update key in deploy/.env stops the release before anything runs" "$(cat "$D/calls.log" "$D/out")"
fi
D="$TMP/other-backend"; make_sandbox "$D"
if ! run_release "$D" FAKE_BACKEND_URL=https://other.example.com -- 1.4.0 \
  && grep -q "BERRYDB_BACKEND_URL" "$D/out" && ! grep -q "notarytool" "$D/calls.log"; then
  pass "an app whose Info.plist differs from the file is never submitted"
else
  fail "an app whose Info.plist differs from the file is never submitted" "$(cat "$D/calls.log" "$D/out")"
fi

# The version becomes part of file names, Info.plist and JSON, so the script
# checks it before it does anything, wherever it came from.
D="$TMP/versions"; make_sandbox "$D"
for version in v1.4.0 1.4.0-beta 1.2.3.4 '1.4.0"' '1.4.0</string>' ../1.4.0 '1.4 0'; do
  if ! run_release "$D" -- "$version" && [ ! -s "$D/calls.log" ] && grep -q "version" "$D/out"; then
    pass "the version '$version' is refused before anything runs"
  else
    fail "the version '$version' is refused before anything runs" "$(cat "$D/calls.log" "$D/out")"
  fi
  : > "$D/calls.log"
done
if ! run_release "$D" 'BERRYDB_BUILD=1"x' -- 1.4.0 && [ ! -s "$D/calls.log" ]; then
  pass "a build number that is no number is refused before anything runs"
else
  fail "a build number that is no number is refused before anything runs" "$(cat "$D/calls.log" "$D/out")"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All release.sh tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
